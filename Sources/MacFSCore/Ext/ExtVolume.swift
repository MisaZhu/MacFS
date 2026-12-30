import Foundation
import Darwin

/// Read/write ext2/ext3/ext4 volume backed by a `BlockDevice`.
///
/// All public methods are thread-safe (serialized through `lock`).
public final class ExtVolume: FileSystemBackend, @unchecked Sendable {
    public let device: BlockDevice
    /// True when the volume is mounted read-only (either requested or because
    /// the filesystem is not safe for writing).
    public let isReadOnly: Bool

    public internal(set) var sb: ExtSuperblock
    public internal(set) var groups: [ExtGroupDesc]

    public let blockSize: Int
    public let inodeSize: Int
    public let descSize: Int
    public let blockSizeU64: UInt64
    public let csumEnabled: Bool
    public let gdtCsum: Bool
    public let csumSeed: UInt32
    public let volumeName: String
    public let volumeUUID: String
    public let fsid: UInt64

    let gdtOffset: UInt64
    var inodeTableBlock: [UInt64]
    let totalBlocks: UInt64
    let groupCount: Int
    let blocksPerGroup: UInt64
    let inodesPerGroup: UInt64
    let firstDataBlock: UInt64
    let lock = NSRecursiveLock()

    // Write-side cached bitmaps per group (loaded lazily when writing).
    var blockBitmaps: [Int: Data] = [:]
    var inodeBitmaps: [Int: Data] = [:]
    // Write-side dirty tracking, guarded by `lock`.
    var dirtyBlockBitmapGroups: Set<Int> = []
    var dirtyInodeBitmapGroups: Set<Int> = []
    var dirtyGroupDescs: Set<Int> = []
    var sbDirty = false
    var blockAllocHint = 0
    var inodeAllocHint = 0

    public static let rootInode: UInt64 = 2

    public init(device: BlockDevice, readOnly: Bool) throws {
        self.device = device
        guard device.byteSize >= 2048 else {
            throw FSError(EINVAL, "device is too small to hold an ext filesystem")
        }
        let sbData = try device.read(offset: 1024, length: 1024)
        guard let parsed = ExtSuperblock(data: sbData) else {
            throw FSError(EINVAL, "not an ext2/ext3/ext4 filesystem (bad magic)")
        }
        let blockSize = parsed.blockSize
        guard blockSize >= 1024, blockSize <= 65536, parsed.logBlockSize <= 6 else {
            throw FSError(EINVAL, "invalid ext block size")
        }
        let inodeSize = parsed.revLevel == 0 ? 128 : Int(parsed.inodeSize)
        guard inodeSize >= 128, inodeSize <= 2048, inodeSize & (inodeSize - 1) == 0 else {
            throw FSError(EINVAL, "invalid ext inode size")
        }
        guard parsed.blocksPerGroup > 0, parsed.inodesPerGroup > 0, parsed.blocksCount > 0, parsed.inodesCount > 0 else {
            throw FSError(EINVAL, "invalid ext geometry")
        }
        guard parsed.firstDataBlock <= 1024 else {
            throw FSError(EINVAL, "invalid first data block")
        }
        let badIncompat = parsed.featureIncompat & ExtFeature.unsupportedIncompatMask
        if badIncompat != 0 {
            throw FSError(ENOTSUP, "unsupported ext feature flags (0x\(String(badIncompat, radix: 16)))")
        }
        if parsed.featureRoCompat & (ExtFeature.roBigalloc | ExtFeature.roSharedBlocks) != 0 {
            throw FSError(ENOTSUP, "bigalloc / shared_blocks volumes are not supported")
        }
        let descSize = parsed.effectiveDescSize
        guard descSize >= 32, descSize <= 1024, descSize % 8 == 0 else {
            throw FSError(EINVAL, "invalid group descriptor size")
        }
        let groupCount = Int(parsed.groupCount)
        guard groupCount > 0, groupCount < 1 << 20 else {
            throw FSError(EINVAL, "invalid block group count")
        }
        let bpg = UInt64(parsed.blocksPerGroup)
        let neededBytes = parsed.blocksCount * UInt64(blockSize)
        guard neededBytes <= device.byteSize + UInt64(blockSize) else {
            throw FSError(EINVAL, "device is smaller than the filesystem")
        }

        let hasMetadataCsum = parsed.hasMetadataCsum && parsed.checksumType == 1
        let effectiveReadOnly = readOnly || !device.isWritable
        if !effectiveReadOnly {
            if parsed.featureRoCompat & ExtFeature.roReadonly != 0 {
                throw FSError(EROFS, "filesystem was marked read-only")
            }
            if parsed.hasGdtCsum && !hasMetadataCsum {
                throw FSError(EROFS, "uninit_bg without metadata_csum is not supported for writing")
            }
            if parsed.hasMetadataCsum && parsed.checksumType != 1 {
                throw FSError(EROFS, "unsupported metadata checksum type")
            }
        }

        let gdtBlock = UInt64(parsed.firstDataBlock) + 1
        let gdtOffset = gdtBlock * UInt64(blockSize)
        let gdtLength = groupCount * descSize
        guard gdtOffset + UInt64(gdtLength) <= device.byteSize else {
            throw FSError(EINVAL, "group descriptor table is out of range")
        }
        let gdtData = try device.read(offset: gdtOffset, length: gdtLength)
        var groups: [ExtGroupDesc] = []
        groups.reserveCapacity(groupCount)
        var itable: [UInt64] = []
        itable.reserveCapacity(groupCount)
        for i in 0..<groupCount {
            let raw = gdtData.bytes(at: i * descSize, count: descSize)
            let g = ExtGroupDesc(raw: raw, descSize: descSize, has64Bit: parsed.has64Bit)
            guard g.inodeTable > 0, g.inodeTable < parsed.blocksCount else {
                throw FSError(EINVAL, "corrupt group descriptor \(i)")
            }
            groups.append(g)
            itable.append(g.inodeTable)
        }

        self.sb = parsed
        self.groups = groups
        self.isReadOnly = effectiveReadOnly
        self.blockSize = blockSize
        self.inodeSize = inodeSize
        self.descSize = descSize
        self.blockSizeU64 = UInt64(blockSize)
        self.csumEnabled = hasMetadataCsum
        self.gdtCsum = !hasMetadataCsum && parsed.hasGdtCsum
        self.csumSeed = parsed.csumSeed
        self.volumeUUID = parsed.uuidString
        self.volumeName = parsed.label.isEmpty ? "Ext Volume" : parsed.label
        self.fsid = parsed.uuid.prefix(8).enumerated().reduce(UInt64(0)) { acc, pair in
            acc | (UInt64(pair.element) << UInt64(pair.offset * 8))
        }
        self.gdtOffset = gdtOffset
        self.inodeTableBlock = itable
        self.totalBlocks = parsed.blocksCount
        self.groupCount = groupCount
        self.blocksPerGroup = bpg
        self.inodesPerGroup = UInt64(parsed.inodesPerGroup)
        self.firstDataBlock = UInt64(parsed.firstDataBlock)
        _ = neededBytes
        if !effectiveReadOnly && parsed.needsRecovery {
            try recoverJournalForWritableMount()
        }
        if !effectiveReadOnly && !sb.isClean {
            throw FSError(EROFS, "filesystem is not marked clean; mount read-only instead")
        }
    }

    public convenience init(path: String, readOnly: Bool) throws {
        let dev = try FileBlockDevice(path: path, writable: !readOnly)
        do {
            try self.init(device: dev, readOnly: readOnly)
        } catch {
            dev.close()
            throw error
        }
    }

    // MARK: - Low level block I/O

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func readBlocks(start: UInt64, count: Int) throws -> Data {
        guard count >= 0 else { throw FSError.invalid }
        guard start <= totalBlocks, UInt64(count) <= totalBlocks - start else {
            throw FSError.io("block read out of range (start \(start), count \(count), total \(totalBlocks))")
        }
        return try device.read(offset: start * blockSizeU64, length: count * blockSize)
    }

    func writeBlocks(start: UInt64, data: Data) throws {
        guard !isReadOnly else { throw FSError.readOnly }
        guard data.count % blockSize == 0 else { throw FSError.io("unaligned block write") }
        let count = UInt64(data.count / blockSize)
        guard start <= totalBlocks, count <= totalBlocks - start else {
            throw FSError.io("block write out of range (start \(start), count \(count))")
        }
        try device.write(offset: start * blockSizeU64, data: data)
    }

    func readBlock(_ block: UInt64) throws -> Data {
        return try readBlocks(start: block, count: 1)
    }

    func writeBlock(_ block: UInt64, _ data: Data) throws {
        guard data.count == blockSize else { throw FSError.io("block size mismatch") }
        try writeBlocks(start: block, data: data)
    }

    func writeSuperblock() throws {
        guard !isReadOnly else { throw FSError.readOnly }
        try device.write(offset: 1024, data: sb.serialized())
    }

    func writeGroupDesc(_ index: Int) throws {
        guard !isReadOnly else { throw FSError.readOnly }
        guard index >= 0, index < groups.count else { throw FSError.invalid }
        let data = groups[index].serialized(descSize: descSize, has64Bit: sb.has64Bit,
                                            group: UInt32(index), csumEnabled: csumEnabled,
                                            gdtCsum: gdtCsum, seed: csumSeed, uuid: sb.uuid)
        try device.write(offset: gdtOffset + UInt64(index * descSize), data: data)
    }

    // MARK: - Inodes

    func inodeLocation(_ ino: UInt64) throws -> (group: Int, offset: UInt64) {
        guard ino >= 1, ino <= UInt64(sb.inodesCount) else { throw FSError.noEnt }
        let idx = ino - 1
        let g = Int(idx / inodesPerGroup)
        let i = idx % inodesPerGroup
        guard g < groups.count else { throw FSError.noEnt }
        let off = inodeTableBlock[g] * blockSizeU64 + i * UInt64(inodeSize)
        return (g, off)
    }

    func readInode(_ ino: UInt64) throws -> ExtInode {
        let (g, off) = try inodeLocation(ino)
        if groups[g].flags & ExtGroupFlag.inodeUninit != 0 {
            // Uninitialized inode table: every inode in the group reads as zero.
            return ExtInode(raw: Data(count: inodeSize), ino: ino, inodeSize: inodeSize)
        }
        let raw = try device.read(offset: off, length: inodeSize)
        return ExtInode(raw: raw, ino: ino, inodeSize: inodeSize)
    }

    func writeInode(_ inode: ExtInode, updateChecksum: Bool = true) throws {
        guard !isReadOnly else { throw FSError.readOnly }
        let (_, off) = try inodeLocation(inode.ino)
        var inode = inode
        if csumEnabled && updateChecksum {
            let csum = computeInodeChecksum(inode.ino, generation: inode.generation, raw: inode.raw,
                                        inodeSize: inodeSize, extraIsize: inode.extraIsize)
            inode.checksumLo = UInt16(csum & 0xFFFF)
            if inode.hasChecksumHi { inode.checksumHi = UInt16((csum >> 16) & 0xFFFF) }
        }
        try device.write(offset: off, data: inode.raw)
    }

    func computeInodeChecksum(_ ino: UInt64, generation: UInt32, raw: Data, inodeSize: Int, extraIsize: UInt16) -> UInt32 {
        var crc = csumSeed
        var inoLE = UInt32(truncatingIfNeeded: ino).littleEndian
        var genLE = generation.littleEndian
        withUnsafeBytes(of: &inoLE) { crc = ExtCrc32c.compute(crc, $0) }
        withUnsafeBytes(of: &genLE) { crc = ExtCrc32c.compute(crc, $0) }
        var copy = raw
        // Zero out the checksum fields before hashing.
        copy.putLE16(0x7C, 0)
        if inodeSize > 128 && extraIsize >= 4 { copy.putLE16(0x82, 0) }
        crc = ExtCrc32c.compute(crc, copy)
        return crc
    }

    func verifyInodeChecksum(_ inode: ExtInode) -> Bool {
        guard csumEnabled else { return true }
        let c = computeInodeChecksum(inode.ino, generation: inode.generation, raw: inode.raw,
                                     inodeSize: inodeSize, extraIsize: inode.extraIsize)
        let lo = UInt16(c & 0xFFFF)
        let hi = UInt16((c >> 16) & 0xFFFF)
        if inode.checksumLo != lo { return false }
        if inode.hasChecksumHi && inode.checksumHi != hi { return false }
        return true
    }

    // MARK: - Block mapping

    /// Maps a logical block of a file to its physical block. Returns nil for
    /// holes; `unwritten == true` for preallocated-but-unwritten extents.
    final class BlockMapper {
        let volume: ExtVolume
        var nodeCache: [UInt64: Data] = [:]
        let useExtents: Bool
        let root: Data

        init(volume: ExtVolume, inode: ExtInode) {
            self.volume = volume
            self.useExtents = inode.hasExtents
            self.root = inode.iBlock
        }

        func map(lblock: UInt64) throws -> (block: UInt64, unwritten: Bool)? {
            if useExtents {
                return try lookupExtentNode(node: root, lblock: lblock)
            } else {
                guard let p = try lookupClassic(lblock: lblock) else { return nil }
                return (p, false)
            }
        }

        // MARK: extents

        private func lookupExtentNode(node: Data, lblock: UInt64) throws -> (block: UInt64, unwritten: Bool)? {
            guard node.count >= 12 else { throw FSError.io("short extent node") }
            let magic = node.u16(at: 0)
            guard magic == 0xF30A else { throw FSError.io("bad extent header magic") }
            let entries = Int(node.u16(at: 2))
            let maxEntries = Int(node.u16(at: 4))
            let depth = Int(node.u16(at: 6))
            guard entries <= maxEntries, 12 + entries * 12 <= node.count else {
                throw FSError.io("corrupt extent header")
            }
            guard depth <= 6 else { throw FSError.io("extent tree too deep") }
            if entries == 0 { return nil }
            if depth == 0 {
                // Leaf: binary search for the extent containing lblock.
                var lo = 0
                var hi = entries - 1
                var found = -1
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let base = 12 + mid * 12
                    let eeBlock = UInt64(node.u32(at: base))
                    if eeBlock <= lblock {
                        found = mid
                        lo = mid + 1
                    } else {
                        hi = mid - 1
                    }
                }
                guard found >= 0 else { return nil }
                let base = 12 + found * 12
                let eeBlock = UInt64(node.u32(at: base))
                let rawLen = node.u16(at: base + 4)
                let startHi = UInt64(node.u16(at: base + 6))
                let startLo = UInt64(node.u32(at: base + 8))
                let physStart = (startHi << 32) | startLo
                let unwritten = rawLen > 32768
                let length = unwritten ? UInt64(rawLen - 32768) : UInt64(rawLen)
                guard length > 0, lblock < eeBlock + length else { return nil }
                return (physStart + (lblock - eeBlock), unwritten)
            } else {
                // Index node: find last entry with ei_block <= lblock.
                var lo = 0
                var hi = entries - 1
                var found = -1
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let base = 12 + mid * 12
                    let eiBlock = UInt64(node.u32(at: base))
                    if eiBlock <= lblock {
                        found = mid
                        lo = mid + 1
                    } else {
                        hi = mid - 1
                    }
                }
                guard found >= 0 else { return nil }
                let base = 12 + found * 12
                let leafLo = UInt64(node.u32(at: base + 4))
                let leafHi = UInt64(node.u16(at: base + 8))
                let child = (leafHi << 32) | leafLo
                let childData = try loadNode(child)
                return try lookupExtentNode(node: childData, lblock: lblock)
            }
        }

        private func loadNode(_ block: UInt64) throws -> Data {
            if let cached = nodeCache[block] { return cached }
            let data = try volume.readBlocks(start: block, count: 1)
            nodeCache[block] = data
            return data
        }

        // MARK: classic (ext2/ext3 indirect blocks)

        private func lookupClassic(lblock: UInt64) throws -> UInt64? {
            var ptrs = [UInt64](repeating: 0, count: 15)
            for i in 0..<15 {
                ptrs[i] = UInt64(root.u32(at: i * 4))
            }
            let perBlock = UInt64(volume.blockSize / 4)
            if lblock < 12 {
                return ptrs[Int(lblock)] == 0 ? nil : ptrs[Int(lblock)]
            }
            var idx = lblock - 12
            if idx < perBlock {
                let t = try indirectEntry(block: ptrs[12], index: idx)
                return t == 0 ? nil : t
            }
            idx -= perBlock
            if idx < perBlock * perBlock {
                let l1 = idx / perBlock
                let l2 = idx % perBlock
                let first = try indirectEntry(block: ptrs[13], index: l1)
                if first == 0 { return nil }
                let second = try indirectEntry(block: first, index: l2)
                return second == 0 ? nil : second
            }
            idx -= perBlock * perBlock
            if idx < perBlock * perBlock * perBlock {
                let l1 = idx / (perBlock * perBlock)
                let rem = idx % (perBlock * perBlock)
                let l2 = rem / perBlock
                let l3 = rem % perBlock
                let b1 = try indirectEntry(block: ptrs[14], index: l1)
                if b1 == 0 { return nil }
                let b2 = try indirectEntry(block: b1, index: l2)
                if b2 == 0 { return nil }
                let b3 = try indirectEntry(block: b2, index: l3)
                return b3 == 0 ? nil : b3
            }
            return nil
        }

        private func indirectEntry(block: UInt64, index: UInt64) throws -> UInt64 {
            if block == 0 { return 0 }
            let data = try loadNode(block)
            let off = Int(index) * 4
            guard off + 4 <= data.count else { throw FSError.io("indirect index out of range") }
            return UInt64(data.u32(at: off))
        }
    }

    /// Reads file data through the block mapper, coalescing contiguous runs and
    /// zero-filling holes / unwritten extents. Caller must hold `lock`.
    func readFileDataLocked(inode: ExtInode, offset: UInt64, count: Int) throws -> Data {
        let size = inode.size
        if count <= 0 || offset >= size { return Data() }
        let end = min(size, offset + UInt64(count))
        guard end > offset else { return Data() }
        let mapper = BlockMapper(volume: self, inode: inode)
        let bs = blockSizeU64
        var out = Data()
        out.reserveCapacity(Int(end - offset))
        var pos = offset
        while pos < end {
            let lblock = pos / bs
            let inBlock = Int(pos % bs)
            let mapped = try mapper.map(lblock: lblock)
            if mapped == nil || mapped!.unwritten {
                let want = min(UInt64(bs - UInt64(inBlock)), end - pos)
                out.append(Data(count: Int(want)))
                pos += want
                continue
            }
            let phys = mapped!.block
            // Coalesce consecutive physical blocks.
            var runLen = 1
            let maxRun = min(128, Int((end - pos + bs - 1) / bs))
            while runLen < maxRun {
                guard let next = try mapper.map(lblock: lblock + UInt64(runLen)),
                      !next.unwritten,
                      next.block == phys + UInt64(runLen) else { break }
                runLen += 1
            }
            let runData = try readBlocks(start: phys, count: runLen)
            let available = runData.count - inBlock
            let take = Int(min(UInt64(available), end - pos))
            let startIdx = runData.index(runData.startIndex, offsetBy: inBlock)
            out.append(runData[startIdx..<runData.index(startIdx, offsetBy: take)])
            pos += UInt64(take)
        }
        return out
    }

    // MARK: - Attributes

    func attrLocked(from inode: ExtInode) -> FileAttr {
        var a = FileAttr()
        a.ino = inode.ino
        a.generation = inode.generation
        a.mode = inode.mode
        a.nlink = UInt32(inode.linksCount)
        a.uid = inode.uid
        a.gid = inode.gid
        a.size = inode.size
        if inode.flags & ExtInodeFlag.hugeFile != 0 && sb.featureRoCompat & ExtFeature.roHugeFile != 0 {
            a.allocatedSize = inode.blocksCount * blockSizeU64
        } else {
            a.allocatedSize = inode.blocksCount * 512
        }
        if (inode.mode & 0xF000) == UInt16(S_IFCHR) || (inode.mode & 0xF000) == UInt16(S_IFBLK) {
            let old = inode.iBlock.u32(at: 0)
            a.rdevMajor = UInt32((old >> 8) & 0xFF)
            a.rdevMinor = UInt32(old & 0xFF)
        }
        a.atime = inode.atime
        a.mtime = inode.mtime
        a.ctime = inode.ctime
        return a
    }

    public func getattr(ino: UInt64) throws -> FileAttr {
        return try withLock {
            let inode = try readInode(ino)
            guard inode.mode != 0, inode.linksCount != 0 else {
                throw FSError(ESTALE, "inode \(ino) is not in use")
            }
            return attrLocked(from: inode)
        }
    }

    // MARK: - Lookup / read / readlink

    func findEntryLocked(inDir inode: ExtInode, name: String) throws -> UInt32? {
        guard inode.isDirectory else { throw FSError.notDir }
        let target = Array(name.utf8)
        guard target.count <= 255 else { throw FSError.tooLong }
        let dirSize = inode.size
        let bs = blockSizeU64
        var blockIdx: UInt64 = 0
        while blockIdx * bs < dirSize {
            let blockData = try readFileDataLocked(inode: inode, offset: blockIdx * bs, count: blockSize)
            guard blockData.count >= 8 else { break }
            var off = 0
            while off + 8 <= blockData.count {
                let recLen = Int(blockData.u16(at: off + 4))
                let nameLen = Int(blockData.u8(at: off + 6))
                guard recLen >= 8, recLen % 4 == 0, off + recLen <= blockData.count else { break }
                let entryIno = blockData.u32(at: off)
                if entryIno != 0 && nameLen > 0 && nameLen <= recLen - 8 && nameLen == target.count {
                    let nameStart = blockData.index(blockData.startIndex, offsetBy: off + 8)
                    let nameBytes = blockData[nameStart..<blockData.index(nameStart, offsetBy: nameLen)]
                    if nameBytes.elementsEqual(target) {
                        return entryIno
                    }
                }
                off += recLen
            }
            blockIdx += 1
        }
        return nil
    }

    public func lookup(dir: UInt64, name: String) throws -> FileAttr {
        return try withLock {
            guard !name.isEmpty, !name.contains("/") else { throw FSError.invalid }
            let dirInode = try readInode(dir)
            guard dirInode.isDirectory, dirInode.mode != 0 else { throw FSError.notDir }
            // Fast path for "." and "..".
            if name == "." { return try getattr(ino: dir) }
            guard let child = try findEntryLocked(inDir: dirInode, name: name) else {
                throw FSError.noEnt
            }
            return try getattr(ino: UInt64(child))
        }
    }

    public func readlink(ino: UInt64) throws -> String {
        return try withLock {
            let inode = try readInode(ino)
            guard inode.isSymlink else { throw FSError.invalid }
            let size = inode.size
            var data: Data
            if inode.blocksCount == 0 && size <= 60 && !inode.hasExtents {
                data = inode.iBlock.bytes(at: 0, count: Int(size))
            } else {
                data = try readFileDataLocked(inode: inode, offset: 0, count: Int(size))
            }
            if let s = String(data: data, encoding: .utf8) { return s }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public func read(ino: UInt64, offset: UInt64, count: Int) throws -> Data {
        return try withLock {
            guard count >= 0 else { throw FSError.invalid }
            let inode = try readInode(ino)
            guard inode.mode != 0, inode.linksCount != 0 else { throw FSError.stale }
            guard inode.isRegular || inode.isSymlink else { throw FSError.isDir }
            return try readFileDataLocked(inode: inode, offset: offset, count: count)
        }
    }

    // MARK: - Directory iteration

    public func readdir(ino: UInt64, after: UInt64, maxEntries: Int, maxBytes: Int) throws -> (entries: [DirEntry], eof: Bool) {
        return try withLock {
            let inode = try readInode(ino)
            guard inode.mode != 0, inode.linksCount != 0 else { throw FSError.stale }
            guard inode.isDirectory else { throw FSError.notDir }
            let dirSize = inode.size
            let bs = blockSizeU64
            var entries: [DirEntry] = []
            var pos = after
            var bytes = 0
            if maxEntries <= 0 || maxBytes <= 0 { return ([], pos >= dirSize) }

            while pos < dirSize {
                if entries.count >= maxEntries || bytes >= maxBytes { break }
                let blockIdx = pos / bs
                let blockStart = blockIdx * bs
                let blockData = try readFileDataLocked(inode: inode, offset: blockStart, count: blockSize)
                if blockData.count < blockSize { break }
                var off = Int(pos - blockStart)
                var stop = false
                while off + 8 <= blockSize {
                    if entries.count >= maxEntries || bytes >= maxBytes {
                        stop = true
                        break
                    }
                    let recLen = Int(blockData.u16(at: off + 4))
                    let nameLen = Int(blockData.u8(at: off + 6))
                    let fileType = blockData.u8(at: off + 7)
                    guard recLen >= 8, recLen % 4 == 0, off + recLen <= blockSize else {
                        // Corrupt block: skip the rest of it.
                        off = blockSize
                        break
                    }
                    let entryIno = blockData.u32(at: off)
                    if entryIno != 0 && nameLen > 0 && nameLen <= recLen - 8 {
                        let nameBytes = blockData.bytes(at: off + 8, count: nameLen)
                        let name = String(decoding: nameBytes, as: UTF8.self)
                        let cookie = blockStart + UInt64(off) + UInt64(recLen)
                        entries.append(DirEntry(name: name, ino: UInt64(entryIno), cookie: cookie, fileType: UInt16(fileType)))
                        bytes += 8 + nameLen
                    }
                    off += recLen
                }
                if stop {
                    pos = blockStart + UInt64(off)
                    break
                }
                pos = blockStart + UInt64(blockSize)
            }
            let eof = pos >= dirSize
            return (entries, eof)
        }
    }

    // MARK: - statfs

    public func statfs() throws -> FSStats {
        let free = sb.freeBlocksCount
        return FSStats(
            blockSize: UInt64(blockSize),
            totalBlocks: sb.blocksCount,
            freeBlocks: free,
            availableBlocks: free,
            totalFiles: UInt64(sb.inodesCount),
            freeFiles: UInt64(sb.freeInodesCount),
            availableFiles: UInt64(sb.freeInodesCount),
            maxNameLength: 255,
            fsid: fsid
        )
    }

    public func sync() throws {
        try withLock {
            guard !isReadOnly else { return }
            try device.sync()
        }
    }
}
