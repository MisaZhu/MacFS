import Foundation
import Darwin

@inline(__always)
func setDataByte(_ d: inout Data, _ offset: Int, _ value: UInt8) {
    d[d.index(d.startIndex, offsetBy: offset)] = value
}

/// A contiguous run of logical blocks mapped to contiguous physical blocks.
struct BlockRun {
    var logical: UInt32
    var length: UInt32
    var phys: UInt64
    var unwritten: Bool
}

/// In-memory view of an inode's block mapping (extent tree or classic indirect
/// pointers) used by the write engine. Data blocks are written directly; tree
/// metadata (extent index blocks / indirect blocks) is rewritten on `flush()`.
final class InodeBlockMap {
    let vol: ExtVolume
    var inode: ExtInode
    let useExtents: Bool
    var runs: [BlockRun] = []
    var oldMetaBlocks: [UInt64] = []
    var metaDirty = false
    let countUnit: UInt64
    let bs: Int

    init(volume: ExtVolume, inode: ExtInode) throws {
        self.vol = volume
        self.inode = inode
        self.bs = volume.blockSize
        let huge = (inode.flags & ExtInodeFlag.hugeFile) != 0
            && (volume.sb.featureRoCompat & ExtFeature.roHugeFile) != 0
        self.countUnit = huge ? 1 : UInt64(volume.blockSize / 512)
        self.useExtents = inode.hasExtents
        if useExtents {
            let (r, meta) = try volume.loadExtentRuns(inode)
            self.runs = r
            self.oldMetaBlocks = meta
        } else {
            let (r, meta) = try volume.loadClassicRuns(inode)
            self.runs = r
            self.oldMetaBlocks = meta
        }
    }

    private func runIndex(for lblock: UInt32) -> Int? {
        var lo = 0
        var hi = runs.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = runs[mid]
            if lblock < r.logical {
                hi = mid - 1
            } else if UInt64(lblock) >= UInt64(r.logical) + UInt64(r.length) {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    func run(for lblock: UInt32) -> (phys: UInt64, unwritten: Bool)? {
        guard let i = runIndex(for: lblock) else { return nil }
        let r = runs[i]
        return (r.phys + UInt64(lblock - r.logical), r.unwritten)
    }

    private func subtractBlocks(_ amount: UInt64) {
        if inode.blocksCount >= amount {
            inode.blocksCount -= amount
        } else {
            inode.blocksCount = 0
        }
    }

    private func insertRun(_ nr: BlockRun) {
        var lo = 0
        var hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].logical < nr.logical {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var newRun = nr
        var idx = lo
        if idx > 0 {
            let p = runs[idx - 1]
            let pEnd = UInt64(p.logical) + UInt64(p.length)
            if p.unwritten == newRun.unwritten && pEnd == UInt64(newRun.logical)
                && p.phys + UInt64(p.length) == newRun.phys
                && UInt64(p.length) + UInt64(newRun.length) <= 32768 {
                newRun = BlockRun(logical: p.logical, length: p.length + newRun.length,
                                  phys: p.phys, unwritten: p.unwritten)
                runs.remove(at: idx - 1)
                idx -= 1
            }
        }
        if idx < runs.count {
            let n = runs[idx]
            let end = UInt64(newRun.logical) + UInt64(newRun.length)
            if n.unwritten == newRun.unwritten && end == UInt64(n.logical)
                && newRun.phys + UInt64(newRun.length) == n.phys
                && UInt64(newRun.length) + UInt64(n.length) <= 32768 {
                newRun.length += n.length
                runs.remove(at: idx)
            }
        }
        runs.insert(newRun, at: idx)
    }

    /// Makes sure `lblock` is backed by a written data block, allocating and
    /// zeroing storage when it was a hole or an unwritten extent.
    func ensureBlock(_ lblock: UInt32) throws -> UInt64 {
        if let idx = runIndex(for: lblock) {
            let orig = runs[idx]
            if !orig.unwritten {
                return orig.phys + UInt64(lblock - orig.logical)
            }
            let off = lblock - orig.logical
            let phys = orig.phys + UInt64(off)
            var pieces: [BlockRun] = []
            if off > 0 {
                pieces.append(BlockRun(logical: orig.logical, length: off,
                                       phys: orig.phys, unwritten: true))
            }
            pieces.append(BlockRun(logical: lblock, length: 1, phys: phys, unwritten: false))
            let after = off + 1
            if after < orig.length {
                pieces.append(BlockRun(logical: orig.logical + after, length: orig.length - after,
                                       phys: orig.phys + UInt64(after), unwritten: true))
            }
            runs.replaceSubrange(idx...idx, with: pieces)
            try vol.writeBlock(phys, Data(count: bs))
            metaDirty = true
            return phys
        }
        let blk = try vol.allocateBlockLocked()
        try vol.writeBlock(blk, Data(count: bs))
        inode.blocksCount += countUnit
        insertRun(BlockRun(logical: lblock, length: 1, phys: blk, unwritten: false))
        metaDirty = true
        return blk
    }

    /// Frees all mapped blocks at logical offset >= `newCount`.
    func truncateBlocks(to newCount: UInt32) throws {
        var changed = false
        var kept: [BlockRun] = []
        for r in runs {
            if r.logical >= newCount {
                for k in 0..<Int(r.length) {
                    try vol.freeBlockLocked(r.phys + UInt64(k))
                }
                subtractBlocks(UInt64(r.length) * countUnit)
                changed = true
            } else if UInt64(r.logical) + UInt64(r.length) > UInt64(newCount) {
                let keep = newCount - r.logical
                let drop = r.length - keep
                for k in 0..<Int(drop) {
                    try vol.freeBlockLocked(r.phys + UInt64(keep) + UInt64(k))
                }
                subtractBlocks(UInt64(drop) * countUnit)
                kept.append(BlockRun(logical: r.logical, length: keep, phys: r.phys, unwritten: r.unwritten))
                changed = true
            } else {
                kept.append(r)
            }
        }
        runs = kept
        if changed || !oldMetaBlocks.isEmpty {
            metaDirty = true
        }
    }

    /// Writes changed mapping metadata back into the inode and frees old tree blocks.
    func flush() throws {
        guard metaDirty else { return }
        if useExtents {
            try vol.writeExtentTree(runs: runs, inode: &inode, oldNodes: oldMetaBlocks, countUnit: countUnit)
        } else {
            try vol.writeClassicTree(runs: runs, inode: &inode, oldMeta: oldMetaBlocks, countUnit: countUnit)
        }
        oldMetaBlocks = []
        metaDirty = false
    }
}

// MARK: - Extent tree load / store

extension ExtVolume {
    func loadExtentRuns(_ inode: ExtInode) throws -> (runs: [BlockRun], nodes: [UInt64]) {
        var runs: [BlockRun] = []
        var nodes: [UInt64] = []

        func walk(_ node: Data) throws {
            guard node.count >= 12 else { throw FSError.io("short extent node") }
            guard node.u16(at: 0) == 0xF30A else { throw FSError.io("bad extent header magic") }
            let entries = Int(node.u16(at: 2))
            let depth = Int(node.u16(at: 6))
            guard depth <= 6, 12 + entries * 12 <= node.count else {
                throw FSError.io("corrupt extent header")
            }
            if depth == 0 {
                for i in 0..<entries {
                    let base = 12 + i * 12
                    let eb = UInt64(node.u32(at: base))
                    let rawLen = node.u16(at: base + 4)
                    let startHi = UInt64(node.u16(at: base + 6))
                    let startLo = UInt64(node.u32(at: base + 8))
                    let unwritten = rawLen > 32768
                    let len = UInt64(unwritten ? rawLen - 32768 : rawLen)
                    if len == 0 { continue }
                    runs.append(BlockRun(logical: UInt32(truncatingIfNeeded: eb),
                                         length: UInt32(truncatingIfNeeded: len),
                                         phys: (startHi << 32) | startLo,
                                         unwritten: unwritten))
                }
            } else {
                for i in 0..<entries {
                    let base = 12 + i * 12
                    let leafLo = UInt64(node.u32(at: base + 4))
                    let leafHi = UInt64(node.u16(at: base + 8))
                    let child = (leafHi << 32) | leafLo
                    guard child < totalBlocks else {
                        throw FSError.io("extent index points out of range")
                    }
                    nodes.append(child)
                    let childData = try readBlock(child)
                    try walk(childData)
                }
            }
        }

        try walk(inode.iBlock)
        runs.sort { $0.logical < $1.logical }
        return (runs, nodes)
    }

    private func extentHeader(entries: Int, maxEntries: Int, depth: Int) -> Data {
        var d = Data(count: 12)
        d.putLE16(0, 0xF30A)
        d.putLE16(2, UInt16(entries))
        d.putLE16(4, UInt16(maxEntries))
        d.putLE16(6, UInt16(depth))
        d.putLE32(8, 0)
        return d
    }

    private func encodeExtentLeaf(_ e: BlockRun, into d: inout Data, at base: Int) {
        d.putLE32(base, e.logical)
        let rawLen: UInt16 = e.unwritten ? UInt16(e.length + 32768) : UInt16(e.length)
        d.putLE16(base + 4, rawLen)
        d.putLE16(base + 6, UInt16((e.phys >> 32) & 0xFFFF))
        d.putLE32(base + 8, UInt32(e.phys & 0xFFFF_FFFF))
    }

    private func encodeExtentIndex(firstLogical: UInt32, child: UInt64, into d: inout Data, at base: Int) {
        d.putLE32(base, firstLogical)
        d.putLE32(base + 4, UInt32(child & 0xFFFF_FFFF))
        d.putLE16(base + 8, UInt16((child >> 32) & 0xFFFF))
        d.putLE16(base + 10, 0)
    }

    /// Writes the ext4 `metadata_csum` checksum (4-byte tail) of an extent tree node block.
    func finalizeExtentBlock(_ node: inout Data, inode: ExtInode) {
        guard csumEnabled else { return }
        let tail = blockSize - 4
        node.putLE32(tail, 0)
        var crc = csumSeed
        var inoLE = UInt32(truncatingIfNeeded: inode.ino).littleEndian
        var genLE = inode.generation.littleEndian
        withUnsafeBytes(of: &inoLE) { crc = ExtCrc32c.compute(crc, $0) }
        withUnsafeBytes(of: &genLE) { crc = ExtCrc32c.compute(crc, $0) }
        crc = ExtCrc32c.compute(crc, node.bytes(at: 0, count: tail))
        node.putLE32(tail, crc)
    }

    func writeExtentTree(runs: [BlockRun], inode: inout ExtInode, oldNodes: [UInt64], countUnit: UInt64) throws {
        for n in oldNodes {
            try freeBlockLocked(n)
            if inode.blocksCount >= countUnit { inode.blocksCount -= countUnit } else { inode.blocksCount = 0 }
        }
        // Split runs into on-disk extents (length limits: 32768 written, 32767 unwritten).
        var extents: [BlockRun] = []
        for r in runs {
            var remaining = r.length
            var off: UInt32 = 0
            while remaining > 0 {
                let maxLen: UInt32 = r.unwritten ? 32767 : 32768
                let take = min(remaining, maxLen)
                extents.append(BlockRun(logical: r.logical &+ off, length: take,
                                        phys: r.phys + UInt64(off), unwritten: r.unwritten))
                remaining -= take
                off &+= take
            }
        }
        let maxEntries = (blockSize - 12) / 12
        let rootMax = 4
        var rootData = Data(count: 60)

        if extents.count <= rootMax {
            let h = extentHeader(entries: extents.count, maxEntries: rootMax, depth: 0)
            for i in 0..<12 { setDataByte(&rootData, i, h.u8(at: i)) }
            for (i, e) in extents.enumerated() {
                encodeExtentLeaf(e, into: &rootData, at: 12 + i * 12)
            }
        } else {
            var childItems: [(logical: UInt32, block: UInt64)] = []
            var idx = 0
            while idx < extents.count {
                let end = min(idx + maxEntries, extents.count)
                let slice = Array(extents[idx..<end])
                let blk = try allocateBlockLocked()
                inode.blocksCount += countUnit
                var node = Data(count: blockSize)
                let h = extentHeader(entries: slice.count, maxEntries: maxEntries, depth: 0)
                for i in 0..<12 { setDataByte(&node, i, h.u8(at: i)) }
                for (i, e) in slice.enumerated() {
                    encodeExtentLeaf(e, into: &node, at: 12 + i * 12)
                }
                finalizeExtentBlock(&node, inode: inode)
                try writeBlock(blk, node)
                childItems.append((slice[0].logical, blk))
                idx = end
            }
            var childDepth = 0
            while childItems.count > rootMax {
                if childDepth >= 5 { throw FSError.io("extent tree too deep") }
                let nodeDepth = childDepth + 1
                var parents: [(logical: UInt32, block: UInt64)] = []
                var j = 0
                while j < childItems.count {
                    let end = min(j + maxEntries, childItems.count)
                    let slice = Array(childItems[j..<end])
                    let blk = try allocateBlockLocked()
                    inode.blocksCount += countUnit
                    var node = Data(count: blockSize)
                    let h = extentHeader(entries: slice.count, maxEntries: maxEntries, depth: nodeDepth)
                    for i in 0..<12 { setDataByte(&node, i, h.u8(at: i)) }
                    for (i, item) in slice.enumerated() {
                        encodeExtentIndex(firstLogical: item.logical, child: item.block,
                                          into: &node, at: 12 + i * 12)
                    }
                    finalizeExtentBlock(&node, inode: inode)
                    try writeBlock(blk, node)
                    parents.append((slice[0].logical, blk))
                    j = end
                }
                childItems = parents
                childDepth = nodeDepth
            }
            let rootDepth = childDepth + 1
            rootData = Data(count: 60)
            let h = extentHeader(entries: childItems.count, maxEntries: rootMax, depth: rootDepth)
            for i in 0..<12 { setDataByte(&rootData, i, h.u8(at: i)) }
            for (i, item) in childItems.enumerated() {
                encodeExtentIndex(firstLogical: item.logical, child: item.block,
                                  into: &rootData, at: 12 + i * 12)
            }
        }
        inode.iBlock = rootData
        inode.flags |= ExtInodeFlag.extents
    }

    // MARK: Classic indirect blocks

    func loadClassicRuns(_ inode: ExtInode) throws -> (runs: [BlockRun], meta: [UInt64]) {
        var root = [UInt64](repeating: 0, count: 15)
        for i in 0..<15 {
            root[i] = UInt64(inode.iBlock.u32(at: i * 4))
        }
        let per = blockSize / 4
        var pairs: [(UInt32, UInt64)] = []
        var meta: [UInt64] = []

        for i in 0..<12 where root[i] != 0 {
            pairs.append((UInt32(i), root[i]))
        }
        if root[12] != 0 {
            meta.append(root[12])
            let d = try readBlock(root[12])
            for j in 0..<per {
                let p = UInt64(d.u32(at: j * 4))
                if p != 0 { pairs.append((UInt32(12 + j), p)) }
            }
        }
        if root[13] != 0 {
            meta.append(root[13])
            let d1 = try readBlock(root[13])
            let base = 12 + per
            for l1 in 0..<per {
                let p1 = UInt64(d1.u32(at: l1 * 4))
                if p1 == 0 { continue }
                meta.append(p1)
                let d2 = try readBlock(p1)
                for l2 in 0..<per {
                    let p2 = UInt64(d2.u32(at: l2 * 4))
                    if p2 != 0 {
                        pairs.append((UInt32(base + l1 * per + l2), p2))
                    }
                }
            }
        }
        if root[14] != 0 {
            meta.append(root[14])
            let d1 = try readBlock(root[14])
            let base = 12 + per + per * per
            for l1 in 0..<per {
                let p1 = UInt64(d1.u32(at: l1 * 4))
                if p1 == 0 { continue }
                meta.append(p1)
                let d2 = try readBlock(p1)
                for l2 in 0..<per {
                    let p2 = UInt64(d2.u32(at: l2 * 4))
                    if p2 == 0 { continue }
                    meta.append(p2)
                    let d3 = try readBlock(p2)
                    for l3 in 0..<per {
                        let p3 = UInt64(d3.u32(at: l3 * 4))
                        if p3 != 0 {
                            pairs.append((UInt32(base + l1 * per * per + l2 * per + l3), p3))
                        }
                    }
                }
            }
        }
        pairs.sort { $0.0 < $1.0 }
        var runs: [BlockRun] = []
        for (lb, phys) in pairs {
            if let last = runs.last {
                if UInt64(last.logical) + UInt64(last.length) == UInt64(lb)
                    && last.phys + UInt64(last.length) == phys
                    && last.length < 32768 {
                    runs[runs.count - 1].length += 1
                    continue
                }
            }
            runs.append(BlockRun(logical: lb, length: 1, phys: phys, unwritten: false))
        }
        return (runs, meta)
    }

    func writeClassicTree(runs: [BlockRun], inode: inout ExtInode, oldMeta: [UInt64], countUnit: UInt64) throws {
        for m in oldMeta {
            try freeBlockLocked(m)
            if inode.blocksCount >= countUnit { inode.blocksCount -= countUnit } else { inode.blocksCount = 0 }
        }
        let per = blockSize / 4
        let perU = UInt64(per)
        var cache: [UInt64: Data] = [:]

        func newMeta() throws -> UInt64 {
            let b = try allocateBlockLocked()
            inode.blocksCount += countUnit
            cache[b] = Data(count: blockSize)
            return b
        }
        func getPtr(_ blk: UInt64, _ idx: Int) -> UInt64 {
            guard let d = cache[blk] else { return 0 }
            return UInt64(d.u32(at: idx * 4))
        }
        func setPtr(_ blk: UInt64, _ idx: Int, _ value: UInt64) {
            var d = cache[blk] ?? Data(count: blockSize)
            d.putLE32(idx * 4, UInt32(truncatingIfNeeded: value))
            cache[blk] = d
        }

        var root = [UInt64](repeating: 0, count: 15)
        for r in runs {
            let len = Int(r.length)
            for k in 0..<len {
                let lblock = UInt64(r.logical) + UInt64(k)
                let phys = r.phys + UInt64(k)
                guard phys <= UInt64(UInt32.max) else {
                    throw FSError(EFBIG, "block address exceeds classic ext limit")
                }
                if lblock < 12 {
                    root[Int(lblock)] = phys
                    continue
                }
                var idx = lblock - 12
                if idx < perU {
                    if root[12] == 0 { root[12] = try newMeta() }
                    setPtr(root[12], Int(idx), phys)
                } else if idx < perU + perU * perU {
                    idx -= perU
                    let l1 = Int(idx / perU)
                    let l2 = Int(idx % perU)
                    if root[13] == 0 { root[13] = try newMeta() }
                    var child = getPtr(root[13], l1)
                    if child == 0 {
                        let nb = try newMeta()
                        setPtr(root[13], l1, nb)
                        child = nb
                    }
                    setPtr(child, l2, phys)
                } else if idx < perU + perU * perU + perU * perU * perU {
                    idx -= perU + perU * perU
                    let l1 = Int(idx / (perU * perU))
                    let rem = idx % (perU * perU)
                    let l2 = Int(rem / perU)
                    let l3 = Int(rem % perU)
                    if root[14] == 0 { root[14] = try newMeta() }
                    var c1 = getPtr(root[14], l1)
                    if c1 == 0 {
                        let nb = try newMeta()
                        setPtr(root[14], l1, nb)
                        c1 = nb
                    }
                    var c2 = getPtr(c1, l2)
                    if c2 == 0 {
                        let nb = try newMeta()
                        setPtr(c1, l2, nb)
                        c2 = nb
                    }
                    setPtr(c2, l3, phys)
                } else {
                    throw FSError(EFBIG, "file exceeds classic ext block limit")
                }
            }
        }
        for (blk, data) in cache {
            try writeBlock(blk, data)
        }
        var ib = Data(count: 60)
        for i in 0..<15 {
            ib.putLE32(i * 4, UInt32(truncatingIfNeeded: root[i]))
        }
        inode.iBlock = ib
        inode.flags &= ~ExtInodeFlag.extents
    }
}
