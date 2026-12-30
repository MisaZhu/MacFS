import Foundation
import Darwin

// Write engine for ExtVolume: metadata allocation (bitmaps, group
// descriptors, superblock counters + checksums) and regular file writes.

extension ExtVolume {
    func ensureWritable() throws {
        if isReadOnly { throw FSError.readOnly }
    }

    // MARK: - Bitmap / group metadata helpers

    var inodeTableBlocksCount: Int {
        (Int(inodesPerGroup) * inodeSize + blockSize - 1) / blockSize
    }

    static func isPower(_ n: Int, _ base: Int) -> Bool {
        if n < 1 { return false }
        var v = 1
        while v < n { v *= base }
        return v == n
    }

    /// Whether the block group starts with a superblock + GDT backup.
    func groupHasSuper(_ g: Int) -> Bool {
        if g == 0 { return true }
        if sb.featureRoCompat & ExtFeature.roSparseSuper == 0 { return true }
        if g == 1 { return true }
        return ExtVolume.isPower(g, 3) || ExtVolume.isPower(g, 5) || ExtVolume.isPower(g, 7)
    }

    /// Builds a fresh block bitmap for a group flagged BLOCK_UNINIT.
    func buildInitialBlockBitmap(group g: Int) throws -> Data {
        var bm = Data(count: blockSize)
        let first = firstDataBlock + UInt64(g) * blocksPerGroup
        let valid = Int(min(blocksPerGroup, totalBlocks - first))
        func setBit(_ bit: Int) {
            guard bit >= 0, bit < blockSize * 8 else { return }
            let idx = bm.index(bm.startIndex, offsetBy: bit / 8)
            bm[idx] |= UInt8(1 << (bit % 8))
        }
        func mark(_ block: UInt64) {
            guard block >= first else { return }
            let rel = block - first
            guard rel < UInt64(valid) else { return }
            setBit(Int(rel))
        }
        // All metadata belonging to any group that physically lives in this group
        // (this also covers flex_bg layouts and the group's own metadata).
        let itBlocks = inodeTableBlocksCount
        for g2 in 0..<groupCount {
            mark(groups[g2].blockBitmap)
            mark(groups[g2].inodeBitmap)
            for i in 0..<itBlocks {
                mark(groups[g2].inodeTable + UInt64(i))
            }
        }
        if groupHasSuper(g) {
            mark(first)
            let gdtBlocks = (groupCount * descSize + blockSize - 1) / blockSize
            for i in 0..<gdtBlocks {
                mark(first + 1 + UInt64(i))
            }
            let reserved = Int(sb.reservedGDTBlocks)
            for i in 0..<reserved {
                mark(first + 1 + UInt64(gdtBlocks) + UInt64(i))
            }
        }
        // Mark padding bits (beyond the last valid block) as used.
        if valid < blockSize * 8 {
            for bit in valid..<(blockSize * 8) {
                setBit(bit)
            }
        }
        return bm
    }

    func blockBitmapLocked(group g: Int) throws -> Data {
        if let cached = blockBitmaps[g] { return cached }
        if groups[g].flags & ExtGroupFlag.blockUninit != 0 {
            let bm = try buildInitialBlockBitmap(group: g)
            blockBitmaps[g] = bm
            groups[g].flags &= ~ExtGroupFlag.blockUninit
            let first = firstDataBlock + UInt64(g) * blocksPerGroup
            let valid = Int(min(blocksPerGroup, totalBlocks - first))
            var free = 0
            for bit in 0..<valid where (bm.u8(at: bit / 8) & UInt8(1 << (bit % 8))) == 0 {
                free += 1
            }
            let old = UInt64(groups[g].freeBlocks)
            groups[g].freeBlocks = UInt32(free)
            if old != UInt64(free) {
                if sb.freeBlocksCount >= old { sb.freeBlocksCount -= old } else { sb.freeBlocksCount = 0 }
                sb.freeBlocksCount += UInt64(free)
                sbDirty = true
            }
            dirtyBlockBitmapGroups.insert(g)
            dirtyGroupDescs.insert(g)
            return bm
        }
        let data = try readBlock(groups[g].blockBitmap)
        blockBitmaps[g] = data
        return data
    }

    func inodeBitmapLocked(group g: Int) throws -> Data {
        if let cached = inodeBitmaps[g] { return cached }
        if groups[g].flags & ExtGroupFlag.inodeUninit != 0 {
            var bm = Data(count: blockSize)
            let ipg = Int(inodesPerGroup)
            if ipg < blockSize * 8 {
                for bit in ipg..<(blockSize * 8) {
                    let idx = bm.index(bm.startIndex, offsetBy: bit / 8)
                    bm[idx] |= UInt8(1 << (bit % 8))
                }
            }
            inodeBitmaps[g] = bm
            return bm
        }
        let data = try readBlock(groups[g].inodeBitmap)
        inodeBitmaps[g] = data
        return data
    }

    func ensureInodeTableInitializedLocked(group g: Int) throws {
        guard groups[g].flags & ExtGroupFlag.inodeUninit != 0 else { return }
        let blocks = inodeTableBlocksCount
        let zero = Data(count: blockSize)
        let start = groups[g].inodeTable
        for i in 0..<blocks {
            try writeBlock(start + UInt64(i), zero)
        }
        groups[g].flags &= ~ExtGroupFlag.inodeUninit
        groups[g].flags |= ExtGroupFlag.inodeZeroed
        groups[g].itableUnused = UInt32(inodesPerGroup)
        dirtyInodeBitmapGroups.insert(g)
        dirtyGroupDescs.insert(g)
    }

    func recomputeItableUnused(group g: Int, bitmap: Data) -> UInt32 {
        let ipg = Int(inodesPerGroup)
        var highest = -1
        var i = ipg - 1
        while i >= 0 {
            if bitmap.u8(at: i / 8) & UInt8(1 << (i % 8)) != 0 {
                highest = i
                break
            }
            i -= 1
        }
        return UInt32(ipg - (highest + 1))
    }

    // MARK: - Block allocation

    func allocateBlockLocked() throws -> UInt64 {
        let n = groupCount
        guard n > 0 else { throw FSError.noSpace }
        let start = blockAllocHint % n
        for attempt in 0..<n {
            let g = (start + attempt) % n
            if groups[g].freeBlocks == 0 { continue }
            var bm = try blockBitmapLocked(group: g)
            let first = firstDataBlock + UInt64(g) * blocksPerGroup
            let valid = Int(min(blocksPerGroup, totalBlocks - first))
            let maxBytes = min((valid + 7) / 8, bm.count)
            var found = -1
            for bi in 0..<maxBytes {
                let byte = bm.u8(at: bi)
                if byte != 0xFF {
                    for b in 0..<8 {
                        if byte & UInt8(1 << b) == 0 {
                            let bit = bi * 8 + b
                            if bit < valid { found = bit }
                            break
                        }
                    }
                    if found >= 0 { break }
                }
            }
            guard found >= 0 else { continue }
            let idx = bm.index(bm.startIndex, offsetBy: found / 8)
            bm[idx] |= UInt8(1 << (found % 8))
            blockBitmaps[g] = bm
            dirtyBlockBitmapGroups.insert(g)
            groups[g].freeBlocks -= 1
            if sb.freeBlocksCount > 0 { sb.freeBlocksCount -= 1 }
            dirtyGroupDescs.insert(g)
            sbDirty = true
            blockAllocHint = g
            return first + UInt64(found)
        }
        throw FSError.noSpace
    }

    func freeBlockLocked(_ block: UInt64) throws {
        guard block >= firstDataBlock, block < totalBlocks else {
            throw FSError.io("attempt to free invalid block \(block)")
        }
        let rel = block - firstDataBlock
        let g = Int(rel / blocksPerGroup)
        let bit = Int(rel % blocksPerGroup)
        var bm = try blockBitmapLocked(group: g)
        let byteIdx = bit / 8
        let idx = bm.index(bm.startIndex, offsetBy: byteIdx)
        let mask = UInt8(1 << (bit % 8))
        if bm[idx] & mask == 0 { return }
        bm[idx] &= ~mask
        blockBitmaps[g] = bm
        dirtyBlockBitmapGroups.insert(g)
        groups[g].freeBlocks += 1
        sb.freeBlocksCount += 1
        dirtyGroupDescs.insert(g)
        sbDirty = true
    }

    // MARK: - Inode allocation

    func allocateInodeLocked(isDir: Bool) throws -> ExtInode {
        let n = groupCount
        let ipg = Int(inodesPerGroup)
        let start = inodeAllocHint % n
        for attempt in 0..<n {
            let g = (start + attempt) % n
            if groups[g].freeInodes == 0 { continue }
            try ensureInodeTableInitializedLocked(group: g)
            var bm = try inodeBitmapLocked(group: g)
            let maxBytes = min((ipg + 7) / 8, bm.count)
            var found = -1
            for bi in 0..<maxBytes {
                let byte = bm.u8(at: bi)
                if byte != 0xFF {
                    for b in 0..<8 {
                        if byte & UInt8(1 << b) == 0 {
                            let bit = bi * 8 + b
                            if bit < ipg { found = bit }
                            break
                        }
                    }
                    if found >= 0 { break }
                }
            }
            guard found >= 0 else { continue }
            let idx = bm.index(bm.startIndex, offsetBy: found / 8)
            bm[idx] |= UInt8(1 << (found % 8))
            inodeBitmaps[g] = bm
            dirtyInodeBitmapGroups.insert(g)
            groups[g].freeInodes -= 1
            if sb.freeInodesCount > 0 { sb.freeInodesCount -= 1 }
            if isDir { groups[g].usedDirs += 1 }
            groups[g].itableUnused = recomputeItableUnused(group: g, bitmap: bm)
            dirtyGroupDescs.insert(g)
            sbDirty = true
            inodeAllocHint = g

            let ino = UInt64(g) * inodesPerGroup + UInt64(found) + 1
            var inode = ExtInode(raw: Data(count: inodeSize), ino: ino, inodeSize: inodeSize)
            inode.generation = UInt32.random(in: 1...UInt32.max)
            if inodeSize > 128 {
                let desired = max(Int(sb.wantExtraIsize), Int(sb.minExtraIsize))
                let extra = min(max(desired, inodeSize >= 256 ? 32 : 0), inodeSize - 128)
                if extra > 0 { inode.extraIsize = UInt16(extra) }
            }
            return inode
        }
        throw FSError.noSpace
    }

    func freeInodeLocked(_ ino: UInt64, isDir: Bool) throws {
        guard ino >= 1, ino <= UInt64(sb.inodesCount) else { return }
        let idx = ino - 1
        let g = Int(idx / inodesPerGroup)
        let bit = Int(idx % inodesPerGroup)
        var bm = try inodeBitmapLocked(group: g)
        let byteIdx = bit / 8
        let i = bm.index(bm.startIndex, offsetBy: byteIdx)
        let mask = UInt8(1 << (bit % 8))
        guard bm[i] & mask != 0 else { return }
        bm[i] &= ~mask
        inodeBitmaps[g] = bm
        dirtyInodeBitmapGroups.insert(g)
        groups[g].freeInodes += 1
        sb.freeInodesCount += 1
        if isDir && groups[g].usedDirs > 0 { groups[g].usedDirs -= 1 }
        groups[g].itableUnused = recomputeItableUnused(group: g, bitmap: bm)
        dirtyGroupDescs.insert(g)
        sbDirty = true
    }

    func commitMetadataLocked() throws {
        let now = UInt32(truncatingIfNeeded: max(0, FSTime.now().sec))
        for g in dirtyBlockBitmapGroups {
            guard let bm = blockBitmaps[g] else { continue }
            if csumEnabled {
                groups[g].blockBitmapChecksum = ExtCrc32c.compute(csumSeed, bm)
            }
            try writeBlock(groups[g].blockBitmap, bm)
            dirtyGroupDescs.insert(g)
        }
        for g in dirtyInodeBitmapGroups {
            guard let bm = inodeBitmaps[g] else { continue }
            if csumEnabled {
                let size = min((Int(inodesPerGroup) + 7) / 8, bm.count)
                groups[g].inodeBitmapChecksum = ExtCrc32c.compute(csumSeed, bm.bytes(at: 0, count: size))
            }
            try writeBlock(groups[g].inodeBitmap, bm)
            dirtyGroupDescs.insert(g)
        }
        for g in dirtyGroupDescs {
            guard g >= 0, g < groups.count else { continue }
            try writeGroupDesc(g)
        }
        if sbDirty {
            sb.writeTime = now
            try writeSuperblock()
        }
        dirtyBlockBitmapGroups.removeAll()
        dirtyInodeBitmapGroups.removeAll()
        dirtyGroupDescs.removeAll()
        sbDirty = false
    }

    /// Empty extent tree root stored in `i_block` for new extent-mapped inodes.
    func emptyExtentRoot() -> Data {
        var d = Data(count: 60)
        d.putLE16(0, 0xF30A)
        d.putLE16(2, 0)
        d.putLE16(4, 4)
        d.putLE16(6, 0)
        d.putLE32(8, 0)
        return d
    }

    // MARK: - Regular file write

    public func write(ino: UInt64, offset: UInt64, data: Data) throws -> (written: Int, attr: FileAttr) {
        try ensureWritable()
        return try withLock {
            let inode = try readInode(ino)
            guard inode.mode != 0, inode.linksCount != 0 else { throw FSError.stale }
            if inode.isDirectory { throw FSError.isDir }
            guard inode.isRegular else { throw FSError.invalid }
            if data.isEmpty { return (0, attrLocked(from: inode)) }
            let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
            guard !overflow else { throw FSError(EFBIG, "file too large") }
            let bsU = blockSizeU64
            let lastL = (end - 1) / bsU
            let map = try InodeBlockMap(volume: self, inode: inode)
            if map.useExtents {
                guard lastL <= UInt64(UInt32.max) else { throw FSError(EFBIG, "file too large") }
            } else {
                let per = UInt64(blockSize / 4)
                let maxBlocks = 12 + per + per * per + per * per * per
                guard lastL < maxBlocks else { throw FSError(EFBIG, "file too large") }
            }
            var pos = 0
            let total = data.count
            while pos < total {
                let abs = offset + UInt64(pos)
                let lblock = UInt32(abs / bsU)
                let within = Int(abs % bsU)
                let chunk = min(blockSize - within, total - pos)
                let phys = try map.ensureBlock(lblock)
                let start = data.index(data.startIndex, offsetBy: pos)
                let slice = Data(data[start..<data.index(start, offsetBy: chunk)])
                if within == 0 && chunk == blockSize {
                    try writeBlock(phys, slice)
                } else {
                    var block = try readBlock(phys)
                    for i in 0..<chunk {
                        setDataByte(&block, within + i, slice.u8(at: i))
                    }
                    try writeBlock(phys, block)
                }
                pos += chunk
            }
            let now = FSTime.now()
            if end > map.inode.size { map.inode.size = end }
            map.inode.mtime = now
            map.inode.ctime = now
            try map.flush()
            let updated = map.inode
            try writeInode(updated)
            try commitMetadataLocked()
            return (total, attrLocked(from: updated))
        }
    }

    // MARK: - setattr / truncate

    func resizeFileLocked(_ inode: inout ExtInode, newSize: UInt64) throws {
        let old = inode.size
        if newSize == old { return }
        let bsU = blockSizeU64
        let map = try InodeBlockMap(volume: self, inode: inode)
        if newSize < old {
            let keepBlocks = (newSize + bsU - 1) / bsU
            let oldBlocks = (old + bsU - 1) / bsU
            if keepBlocks < oldBlocks {
                try map.truncateBlocks(to: UInt32(clamping: keepBlocks))
            }
            if newSize % bsU != 0 {
                let lb = UInt32(newSize / bsU)
                if let m = map.run(for: lb), !m.unwritten {
                    var b = try readBlock(m.phys)
                    let start = Int(newSize % bsU)
                    for i in start..<blockSize {
                        setDataByte(&b, i, 0)
                    }
                    try writeBlock(m.phys, b)
                }
            }
        } else if old % bsU != 0 {
            let lb = UInt32(old / bsU)
            if let m = map.run(for: lb), !m.unwritten {
                let start = Int(old % bsU)
                let endOff = Int(min(bsU, newSize - UInt64(lb) * bsU))
                if start < endOff {
                    var b = try readBlock(m.phys)
                    for i in start..<endOff {
                        setDataByte(&b, i, 0)
                    }
                    try writeBlock(m.phys, b)
                }
            }
        }
        map.inode.size = newSize
        map.inode.ctime = FSTime.now()
        try map.flush()
        inode = map.inode
    }

    public func setattr(ino: UInt64, changes: SetAttr) throws -> FileAttr {
        try ensureWritable()
        return try withLock {
            var inode = try readInode(ino)
            guard inode.mode != 0, inode.linksCount != 0 else { throw FSError.stale }
            let now = FSTime.now()
            if let m = changes.mode {
                inode.mode = (inode.mode & 0xF000) | (m & 0o7777)
            }
            if let u = changes.uid { inode.uid = u }
            if let g = changes.gid { inode.gid = g }
            var sizeChanged = false
            if let newSize = changes.size, inode.isRegular, newSize != inode.size {
                try resizeFileLocked(&inode, newSize: newSize)
                sizeChanged = true
            }
            if changes.setAtimeNow {
                inode.atime = now
            } else if let a = changes.atime {
                inode.atime = a
            }
            if changes.setMtimeNow {
                inode.mtime = now
            } else if let m = changes.mtime {
                inode.mtime = m
            } else if sizeChanged {
                inode.mtime = now
            }
            if let c = changes.ctime {
                inode.ctime = c
            } else {
                inode.ctime = now
            }
            try writeInode(inode)
            try commitMetadataLocked()
            return attrLocked(from: inode)
        }
    }
}
