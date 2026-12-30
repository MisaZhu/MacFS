import Foundation
import Darwin

// Directory editing and namespace operations (create/mkdir/symlink/remove/rename).

extension ExtVolume {
    func validateName(_ name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\0") {
            throw FSError.invalidName
        }
        if name.utf8.count > 255 { throw FSError.tooLong }
    }

    func dirFileType(forMode mode: UInt16) -> UInt8 {
        switch mode & 0xF000 {
        case UInt16(S_IFREG): return 1
        case UInt16(S_IFDIR): return 2
        case UInt16(S_IFCHR): return 3
        case UInt16(S_IFBLK): return 4
        case UInt16(S_IFIFO): return 5
        case UInt16(S_IFSOCK): return 6
        case UInt16(S_IFLNK): return 7
        default: return 0
        }
    }

    /// Writes the ext4 `metadata_csum` directory tail and checksum into a block.
    func finalizeDirBlock(ino: UInt64, generation: UInt32, block: inout Data) {
        guard csumEnabled else { return }
        let tail = blockSize - 12
        block.putLE32(tail, 0)
        block.putLE16(tail + 4, 12)
        setDataByte(&block, tail + 6, 0)
        setDataByte(&block, tail + 7, 0xDE)
        block.putLE32(tail + 8, 0)
        var crc = csumSeed
        var inoLE = UInt32(truncatingIfNeeded: ino).littleEndian
        var genLE = generation.littleEndian
        withUnsafeBytes(of: &inoLE) { crc = ExtCrc32c.compute(crc, $0) }
        withUnsafeBytes(of: &genLE) { crc = ExtCrc32c.compute(crc, $0) }
        crc = ExtCrc32c.compute(crc, block.bytes(at: 0, count: blockSize - 12))
        block.putLE32(tail + 8, crc)
    }

    func collectDirEntriesLocked(_ inode: ExtInode) throws -> [(name: String, ino: UInt32, fileType: UInt8)] {
        var result: [(name: String, ino: UInt32, fileType: UInt8)] = []
        let bsU = blockSizeU64
        let dirSize = inode.size
        // Parse up to the full block: csum tails and htree root blocks (whose
        // ".." entry spans to the end of the block) are skipped as inode 0.
        let usableMax = blockSize
        let blockCount = (dirSize + bsU - 1) / bsU
        var idx: UInt64 = 0
        while idx < blockCount {
            let data = try readFileDataLocked(inode: inode, offset: idx * bsU, count: blockSize)
            let usable = min(usableMax, data.count)
            var off = 0
            while off + 8 <= usable {
                let recLen = Int(data.u16(at: off + 4))
                guard recLen >= 8, recLen % 4 == 0, off + recLen <= usable else { break }
                let entryIno = data.u32(at: off)
                let nl = sb.hasFileType ? Int(data.u8(at: off + 6)) : Int(data.u16(at: off + 6))
                let ft = data.u8(at: off + 7)
                if entryIno != 0 && nl > 0 && nl <= recLen - 8 {
                    let name = String(decoding: data.bytes(at: off + 8, count: nl), as: UTF8.self)
                    var t = ft
                    if t == 0 || !sb.hasFileType {
                        if let target = try? readInode(UInt64(entryIno)), target.mode != 0 {
                            t = dirFileType(forMode: target.mode)
                        }
                    }
                    result.append((name, entryIno, t))
                }
                off += recLen
            }
            idx += 1
        }
        return result
    }

    /// Replaces an indexed (htree) directory with an equivalent linear directory.
    func linearizeDirectoryLocked(_ dirIno: UInt64, _ inode: inout ExtInode) throws {
        guard inode.flags & ExtInodeFlag.index != 0 else { return }
        let entries = try collectDirEntriesLocked(inode)
        try rewriteDirectoryLocked(dirIno: dirIno, inode: &inode, entries: entries)
    }

    /// Rebuilds a directory's data blocks from a list of entries.
    func rewriteDirectoryLocked(dirIno: UInt64, inode: inout ExtInode, entries: [(name: String, ino: UInt32, fileType: UInt8)]) throws {
        let bsLocal = blockSize
        let tail = csumEnabled ? 12 : 0
        let usableEnd = bsLocal - tail
        let hasFileType = sb.hasFileType
        var blocks: [Data] = []
        var cur = Data(count: bsLocal)
        var off = 0
        var lastEntryOff = -1

        func writeEntryLocal(into b: inout Data, at offset: Int, recLen: Int, ino: UInt32, name: String, fileType: UInt8) {
            let bytes = Array(name.utf8)
            b.putLE32(offset, ino)
            b.putLE16(offset + 4, UInt16(recLen))
            if hasFileType {
                setDataByte(&b, offset + 6, UInt8(bytes.count))
                setDataByte(&b, offset + 7, fileType)
            } else {
                b.putLE16(offset + 6, UInt16(bytes.count))
                setDataByte(&b, offset + 7, 0)
            }
            let pad = recLen - 8
            for i in 0..<pad {
                setDataByte(&b, offset + 8 + i, i < bytes.count ? bytes[i] : 0)
            }
        }
        func closeBlock() {
            if lastEntryOff >= 0 {
                let prev = Int(cur.u16(at: lastEntryOff + 4))
                let extra = usableEnd - (lastEntryOff + prev)
                if extra > 0 {
                    cur.putLE16(lastEntryOff + 4, UInt16(prev + extra))
                }
                blocks.append(cur)
            }
            cur = Data(count: bsLocal)
            off = 0
            lastEntryOff = -1
        }
        for e in entries {
            let nb = Array(e.name.utf8)
            let needed = (8 + nb.count + 3) & ~3
            if off + needed > usableEnd { closeBlock() }
            writeEntryLocal(into: &cur, at: off, recLen: needed, ino: e.ino, name: e.name, fileType: e.fileType)
            lastEntryOff = off
            off += needed
        }
        closeBlock()

        let map = try InodeBlockMap(volume: self, inode: inode)
        try map.truncateBlocks(to: 0)
        for (i, var b) in blocks.enumerated() {
            finalizeDirBlock(ino: dirIno, generation: inode.generation, block: &b)
            let phys = try map.ensureBlock(UInt32(i))
            try writeBlock(phys, b)
        }
        let now = FSTime.now()
        map.inode.flags &= ~ExtInodeFlag.index
        map.inode.size = UInt64(blocks.count) * UInt64(blockSize)
        map.inode.mtime = now
        map.inode.ctime = now
        try map.flush()
        inode = map.inode
        try writeInode(inode)
    }

    func openDirEditorLocked(dirIno: UInt64, inode: inout ExtInode) throws -> DirEditor {
        guard inode.isDirectory else { throw FSError.notDir }
        if inode.flags & ExtInodeFlag.index != 0 {
            try linearizeDirectoryLocked(dirIno, &inode)
        }
        return try DirEditor(volume: self, inode: inode)
    }

    func makeNewInodeLocked(isDir: Bool, mode: UInt16, uid: UInt32, gid: UInt32) throws -> ExtInode {
        var inode = try allocateInodeLocked(isDir: isDir)
        inode.mode = mode
        inode.uid = uid
        inode.gid = gid
        inode.linksCount = isDir ? 2 : 1
        let now = FSTime.now()
        inode.atime = now
        inode.mtime = now
        inode.ctime = now
        inode.crtime = now
        inode.dtime = 0
        inode.size = 0
        inode.blocksCount = 0
        if sb.hasExtents {
            inode.flags = ExtInodeFlag.extents
            inode.iBlock = emptyExtentRoot()
        } else {
            inode.flags = 0
            inode.iBlock = Data(count: 60)
        }
        return inode
    }

    /// Frees all blocks of an inode, marks it deleted and releases its inode number.
    func destroyInodeLocked(_ inode: inout ExtInode) throws {
        let wasDir = inode.isDirectory
        // Fast symlinks store the target inside i_block, not in data blocks.
        if inode.isSymlink && inode.blocksCount == 0 && !inode.hasExtents && inode.size <= 60 {
            let now = FSTime.now()
            inode.linksCount = 0
            inode.size = 0
            inode.ctime = now
            inode.dtime = UInt32(truncatingIfNeeded: max(0, now.sec))
            inode.iBlock = Data(count: 60)
            try writeInode(inode)
            try freeInodeLocked(inode.ino, isDir: false)
            return
        }
        let map = try InodeBlockMap(volume: self, inode: inode)
        try map.truncateBlocks(to: 0)
        try map.flush()
        map.inode.linksCount = 0
        map.inode.size = 0
        map.inode.ctime = FSTime.now()
        map.inode.dtime = UInt32(truncatingIfNeeded: max(0, FSTime.now().sec))
        try writeInode(map.inode)
        try freeInodeLocked(map.inode.ino, isDir: wasDir)
        inode = map.inode
    }

    // MARK: - Namespace operations

    public func create(dir: UInt64, name: String, mode: UInt16, uid: UInt32, gid: UInt32, exclusive: Bool) throws -> FileAttr {
        try ensureWritable()
        try validateName(name)
        return try withLock {
            var dirInode = try readInode(dir)
            guard dirInode.mode != 0, dirInode.linksCount != 0, dirInode.isDirectory else {
                throw FSError.notDir
            }
            if let existing = try findEntryLocked(inDir: dirInode, name: name) {
                if exclusive { throw FSError.exists }
                let child = try readInode(UInt64(existing))
                if child.isRegular, child.linksCount != 0 {
                    return attrLocked(from: child)
                }
                throw FSError.exists
            }
            let editor = try openDirEditorLocked(dirIno: dir, inode: &dirInode)
            var inode = try makeNewInodeLocked(isDir: false, mode: UInt16(S_IFREG) | (mode & 0o7777),
                                               uid: uid, gid: gid)
            try writeInode(inode)
            do {
                try editor.insert(name: name, ino: UInt32(inode.ino),
                                  fileType: dirFileType(forMode: inode.mode))
                try editor.commit()
            } catch {
                try? destroyInodeLocked(&inode)
                try? commitMetadataLocked()
                throw error
            }
            try commitMetadataLocked()
            return attrLocked(from: inode)
        }
    }

    public func mkdir(dir: UInt64, name: String, mode: UInt16, uid: UInt32, gid: UInt32) throws -> FileAttr {
        try ensureWritable()
        try validateName(name)
        return try withLock {
            var parentInode = try readInode(dir)
            guard parentInode.mode != 0, parentInode.linksCount != 0, parentInode.isDirectory else {
                throw FSError.notDir
            }
            if try findEntryLocked(inDir: parentInode, name: name) != nil { throw FSError.exists }
            let parentEditor = try openDirEditorLocked(dirIno: dir, inode: &parentInode)
            var child = try makeNewInodeLocked(isDir: true, mode: UInt16(S_IFDIR) | (mode & 0o7777),
                                               uid: uid, gid: gid)
            let childEditor = try DirEditor(volume: self, inode: child)
            try childEditor.insert(name: ".", ino: UInt32(child.ino), fileType: 2)
            try childEditor.insert(name: "..", ino: UInt32(dir), fileType: 2)
            let now = FSTime.now()
            childEditor.inode.atime = now
            childEditor.inode.mtime = now
            childEditor.inode.ctime = now
            try childEditor.commit(touch: false)
            child = childEditor.inode
            do {
                try parentEditor.insert(name: name, ino: UInt32(child.ino), fileType: 2)
                if parentEditor.inode.linksCount < UInt16.max {
                    parentEditor.inode.linksCount += 1
                }
                try parentEditor.commit()
            } catch {
                try? destroyInodeLocked(&child)
                try? commitMetadataLocked()
                throw error
            }
            try commitMetadataLocked()
            return attrLocked(from: child)
        }
    }

    public func symlink(dir: UInt64, name: String, target: String, uid: UInt32, gid: UInt32) throws -> FileAttr {
        try ensureWritable()
        try validateName(name)
        let targetBytes = Array(target.utf8)
        guard !targetBytes.isEmpty else { throw FSError.invalid }
        guard targetBytes.count <= 4096 else { throw FSError.tooLong }
        return try withLock {
            var dirInode = try readInode(dir)
            guard dirInode.mode != 0, dirInode.linksCount != 0, dirInode.isDirectory else {
                throw FSError.notDir
            }
            if try findEntryLocked(inDir: dirInode, name: name) != nil { throw FSError.exists }
            let editor = try openDirEditorLocked(dirIno: dir, inode: &dirInode)
            var inode = try makeNewInodeLocked(isDir: false, mode: UInt16(S_IFLNK) | 0o777,
                                               uid: uid, gid: gid)
            inode.size = UInt64(targetBytes.count)
            let now = FSTime.now()
            if targetBytes.count <= 60 {
                inode.flags = 0
                var ib = Data(count: 60)
                for (i, b) in targetBytes.enumerated() {
                    setDataByte(&ib, i, b)
                }
                inode.iBlock = ib
                inode.blocksCount = 0
                try writeInode(inode)
            } else {
                if sb.hasExtents {
                    inode.flags = ExtInodeFlag.extents
                    inode.iBlock = emptyExtentRoot()
                } else {
                    inode.flags = 0
                    inode.iBlock = Data(count: 60)
                }
                let map = try InodeBlockMap(volume: self, inode: inode)
                var pos = 0
                var l: UInt32 = 0
                while pos < targetBytes.count {
                    let chunk = min(blockSize, targetBytes.count - pos)
                    var b = Data(count: blockSize)
                    for i in 0..<chunk {
                        setDataByte(&b, i, targetBytes[pos + i])
                    }
                    let phys = try map.ensureBlock(l)
                    try writeBlock(phys, b)
                    pos += chunk
                    l += 1
                }
                map.inode.size = UInt64(targetBytes.count)
                map.inode.mtime = now
                map.inode.ctime = now
                try map.flush()
                inode = map.inode
                try writeInode(inode)
            }
            do {
                try editor.insert(name: name, ino: UInt32(inode.ino), fileType: 7)
                try editor.commit()
            } catch {
                try? destroyInodeLocked(&inode)
                try? commitMetadataLocked()
                throw error
            }
            try commitMetadataLocked()
            return attrLocked(from: inode)
        }
    }

    public func remove(dir: UInt64, name: String, isDirectory: Bool) throws -> FileAttr {
        try ensureWritable()
        try validateName(name)
        return try withLock {
            var dirInode = try readInode(dir)
            guard dirInode.mode != 0, dirInode.linksCount != 0, dirInode.isDirectory else {
                throw FSError.notDir
            }
            guard let rawChild = try findEntryLocked(inDir: dirInode, name: name) else {
                throw FSError.noEnt
            }
            let childIno = UInt64(rawChild)
            var child = try readInode(childIno)
            if isDirectory {
                guard child.isDirectory else { throw FSError.notDir }
                let entries = try collectDirEntriesLocked(child)
                for e in entries where e.name != "." && e.name != ".." {
                    throw FSError.notEmpty
                }
            } else if child.isDirectory {
                throw FSError.isDir
            }
            let editor = try openDirEditorLocked(dirIno: dir, inode: &dirInode)
            guard try editor.remove(name: name) != nil else { throw FSError.noEnt }
            if isDirectory && editor.inode.linksCount > 0 {
                editor.inode.linksCount -= 1
            }
            if child.isDirectory {
                child.linksCount = 0
                try destroyInodeLocked(&child)
            } else if child.linksCount > 1 {
                child.linksCount -= 1
                child.ctime = FSTime.now()
                try writeInode(child)
            } else {
                child.linksCount = 0
                try destroyInodeLocked(&child)
            }
            try editor.commit()
            try commitMetadataLocked()
            return attrLocked(from: editor.inode)
        }
    }

    public func rename(fromDir: UInt64, fromName: String, toDir: UInt64, toName: String) throws -> (fromDirAttr: FileAttr, toDirAttr: FileAttr) {
        try ensureWritable()
        try validateName(fromName)
        try validateName(toName)
        return try withLock {
            var fromInode = try readInode(fromDir)
            var toInode = try readInode(toDir)
            guard fromInode.mode != 0, fromInode.linksCount != 0, fromInode.isDirectory else {
                throw FSError.notDir
            }
            guard toInode.mode != 0, toInode.linksCount != 0, toInode.isDirectory else {
                throw FSError.notDir
            }
            guard let srcRaw = try findEntryLocked(inDir: fromInode, name: fromName) else {
                throw FSError.noEnt
            }
            let srcIno = UInt64(srcRaw)
            let src = try readInode(srcIno)
            let sameDir = fromDir == toDir
            if sameDir && fromName == toName {
                let a = try getattr(ino: fromDir)
                return (a, a)
            }
            var targetIno: UInt64? = nil
            if let t = try findEntryLocked(inDir: toInode, name: toName) {
                targetIno = UInt64(t)
            }
            if let tino = targetIno {
                if tino == srcIno {
                    return (try getattr(ino: fromDir), try getattr(ino: toDir))
                }
                let target = try readInode(tino)
                if src.isDirectory {
                    guard target.isDirectory else { throw FSError.notDir }
                    let entries = try collectDirEntriesLocked(target)
                    for e in entries where e.name != "." && e.name != ".." {
                        throw FSError.notEmpty
                    }
                } else if target.isDirectory {
                    throw FSError.isDir
                }
            }
            if src.isDirectory {
                var cur = toDir
                for _ in 0..<256 {
                    if cur == srcIno { throw FSError.invalid }
                    if cur == ExtVolume.rootInode { break }
                    let cin = try readInode(cur)
                    guard let dd = try findEntryLocked(inDir: cin, name: "..") else { break }
                    let parent = UInt64(dd)
                    if parent == cur { break }
                    cur = parent
                }
            }
            let fromEd = try openDirEditorLocked(dirIno: fromDir, inode: &fromInode)
            let toEd: DirEditor = sameDir ? fromEd : try openDirEditorLocked(dirIno: toDir, inode: &toInode)
            let now = FSTime.now()
            // Remove / overwrite the destination entry if present.
            if let tino = targetIno {
                guard try toEd.remove(name: toName) != nil else { throw FSError.noEnt }
                var target = try readInode(tino)
                if target.isDirectory {
                    if toEd.inode.linksCount > 0 { toEd.inode.linksCount -= 1 }
                    target.linksCount = 0
                    try destroyInodeLocked(&target)
                } else if target.linksCount > 1 {
                    target.linksCount -= 1
                    target.ctime = now
                    try writeInode(target)
                } else {
                    target.linksCount = 0
                    try destroyInodeLocked(&target)
                }
            }
            // Remove the source entry.
            guard try fromEd.remove(name: fromName) != nil else { throw FSError.noEnt }
            if src.isDirectory && fromEd.inode.linksCount > 0 {
                fromEd.inode.linksCount -= 1
            }
            // Insert at the destination.
            let ft: UInt8 = sb.hasFileType ? dirFileType(forMode: src.mode) : 0
            try toEd.insert(name: toName, ino: UInt32(srcIno), fileType: ft)
            if src.isDirectory {
                toEd.inode.linksCount += 1
            }
            // Update ".." of a moved directory.
            if src.isDirectory && !sameDir {
                var srcDirInode = try readInode(srcIno)
                let srcEd = try openDirEditorLocked(dirIno: srcIno, inode: &srcDirInode)
                if srcEd.setDotDot(ino: UInt32(toDir)) {
                    try srcEd.commit(touch: false)
                }
            }
            var srcNow = try readInode(srcIno)
            srcNow.ctime = now
            try writeInode(srcNow)
            if sameDir {
                try fromEd.commit()
            } else {
                try fromEd.commit()
                try toEd.commit()
            }
            try commitMetadataLocked()
            return (try getattr(ino: fromDir), try getattr(ino: toDir))
        }
    }
}

/// In-memory linear directory editor layered on `InodeBlockMap`.
final class DirEditor {
    let vol: ExtVolume
    let map: InodeBlockMap
    var blocks: [Data]
    var dirty: Set<Int> = []
    let tailSize: Int
    let usableEnd: Int
    let bs: Int

    var inode: ExtInode {
        get { map.inode }
        set { map.inode = newValue }
    }

    init(volume: ExtVolume, inode: ExtInode) throws {
        self.vol = volume
        self.bs = volume.blockSize
        let tail = volume.csumEnabled ? 12 : 0
        self.tailSize = tail
        self.usableEnd = volume.blockSize - tail
        let m = try InodeBlockMap(volume: volume, inode: inode)
        self.map = m
        let count = max(0, Int(inode.size) / volume.blockSize)
        var arr: [Data] = []
        arr.reserveCapacity(count)
        for i in 0..<count {
            if let r = m.run(for: UInt32(i)) {
                arr.append(try volume.readBlock(r.phys))
            } else {
                arr.append(Data(count: volume.blockSize))
            }
        }
        self.blocks = arr
    }

    private func nameLen(in b: Data, at off: Int) -> Int {
        if vol.sb.hasFileType { return Int(b.u8(at: off + 6)) }
        return Int(b.u16(at: off + 6))
    }

    private func writeEntry(into b: inout Data, at off: Int, recLen: Int, ino: UInt32, name: String, fileType: UInt8) {
        let bytes = Array(name.utf8)
        b.putLE32(off, ino)
        b.putLE16(off + 4, UInt16(recLen))
        if vol.sb.hasFileType {
            setDataByte(&b, off + 6, UInt8(bytes.count))
            setDataByte(&b, off + 7, fileType)
        } else {
            b.putLE16(off + 6, UInt16(bytes.count))
            setDataByte(&b, off + 7, 0)
        }
        let pad = recLen - 8
        for i in 0..<pad {
            setDataByte(&b, off + 8 + i, i < bytes.count ? bytes[i] : 0)
        }
    }

    func insert(name: String, ino: UInt32, fileType: UInt8) throws {
        let nameBytes = Array(name.utf8)
        guard !nameBytes.isEmpty, nameBytes.count <= 255 else { throw FSError.invalidName }
        let needed = (8 + nameBytes.count + 3) & ~3
        for bi in 0..<blocks.count {
            var b = blocks[bi]
            var off = 0
            while off + 8 <= usableEnd {
                let recLen = Int(b.u16(at: off + 4))
                guard recLen >= 8, recLen % 4 == 0, off + recLen <= usableEnd else { break }
                let entryIno = b.u32(at: off)
                if entryIno == 0 {
                    if recLen >= needed {
                        writeEntry(into: &b, at: off, recLen: recLen, ino: ino, name: name, fileType: fileType)
                        blocks[bi] = b
                        dirty.insert(bi)
                        return
                    }
                } else {
                    let nl = nameLen(in: b, at: off)
                    let actual = (8 + nl + 3) & ~3
                    if actual <= recLen && recLen - actual >= needed {
                        b.putLE16(off + 4, UInt16(actual))
                        writeEntry(into: &b, at: off + actual, recLen: recLen - actual,
                                   ino: ino, name: name, fileType: fileType)
                        blocks[bi] = b
                        dirty.insert(bi)
                        return
                    }
                }
                off += recLen
            }
        }
        var nb = Data(count: bs)
        writeEntry(into: &nb, at: 0, recLen: usableEnd, ino: ino, name: name, fileType: fileType)
        blocks.append(nb)
        dirty.insert(blocks.count - 1)
    }

    @discardableResult
    func remove(name: String) throws -> UInt32? {
        let target = Array(name.utf8)
        for bi in 0..<blocks.count {
            var b = blocks[bi]
            var off = 0
            var prevOff = -1
            while off + 8 <= usableEnd {
                let recLen = Int(b.u16(at: off + 4))
                guard recLen >= 8, recLen % 4 == 0, off + recLen <= usableEnd else { break }
                let entryIno = b.u32(at: off)
                let nl = nameLen(in: b, at: off)
                if entryIno != 0 && nl == target.count && nl <= recLen - 8 {
                    let nameBytes = b.bytes(at: off + 8, count: nl)
                    if nameBytes.elementsEqual(target) {
                        if prevOff >= 0 {
                            let prevLen = Int(b.u16(at: prevOff + 4))
                            b.putLE16(prevOff + 4, UInt16(prevLen + recLen))
                        } else {
                            b.putLE32(off, 0)
                            b.putLE16(off + 6, 0)
                            setDataByte(&b, off + 7, 0)
                        }
                        blocks[bi] = b
                        dirty.insert(bi)
                        return entryIno
                    }
                }
                prevOff = off
                off += recLen
            }
        }
        return nil
    }

    @discardableResult
    func setDotDot(ino newIno: UInt32) -> Bool {
        let target = Array("..".utf8)
        for bi in 0..<blocks.count {
            var b = blocks[bi]
            var off = 0
            while off + 8 <= usableEnd {
                let recLen = Int(b.u16(at: off + 4))
                guard recLen >= 8, recLen % 4 == 0, off + recLen <= usableEnd else { break }
                let entryIno = b.u32(at: off)
                let nl = nameLen(in: b, at: off)
                if entryIno != 0 && nl == 2 && nl <= recLen - 8 {
                    let nm = b.bytes(at: off + 8, count: 2)
                    if nm.elementsEqual(target) {
                        b.putLE32(off, newIno)
                        blocks[bi] = b
                        dirty.insert(bi)
                        return true
                    }
                }
                off += recLen
            }
        }
        return false
    }

    func commit(touch: Bool = true) throws {
        let now = FSTime.now()
        let bsU = UInt64(bs)
        let count = UInt64(blocks.count)
        let gen = inode.generation
        for i in dirty.sorted() where i >= 0 && i < blocks.count {
            var b = blocks[i]
            vol.finalizeDirBlock(ino: inode.ino, generation: gen, block: &b)
            let phys = try map.ensureBlock(UInt32(i))
            try vol.writeBlock(phys, b)
        }
        inode.size = count * bsU
        if touch {
            inode.mtime = now
            inode.ctime = now
        }
        try map.flush()
        try vol.writeInode(inode)
        dirty.removeAll()
    }
}
