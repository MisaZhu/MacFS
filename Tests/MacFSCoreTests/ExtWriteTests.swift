import Foundation
import Testing
import Darwin
@testable import MacFSCore

@Suite("ext2/3/4 write engine")
struct ExtWriteTests {

    // MARK: - Helpers

    private func makePattern(_ size: Int, seed: UInt32 = 0x1234_5678) -> Data {
        var d = Data(count: size)
        var x = seed
        for i in 0..<size {
            x = x &* 1664525 &+ 1013904223
            d[i] = UInt8((x >> 16) & 0xFF)
        }
        return d
    }

    private func listAll(_ vol: ExtVolume, _ dir: UInt64) throws -> [DirEntry] {
        var all: [DirEntry] = []
        var cookie: UInt64 = 0
        for _ in 0..<10000 {
            let (entries, eof) = try vol.readdir(ino: dir, after: cookie, maxEntries: 1000, maxBytes: 1 << 20)
            all.append(contentsOf: entries)
            if eof { break }
            guard let last = entries.last else { break }
            cookie = last.cookie
        }
        return all
    }

    private func names(_ vol: ExtVolume, _ dir: UInt64) throws -> Set<String> {
        Set(try listAll(vol, dir).map { $0.name })
    }

    private func readAll(_ vol: ExtVolume, _ ino: UInt64) throws -> Data {
        let size = try vol.getattr(ino: ino).size
        var out = Data()
        out.reserveCapacity(Int(min(size, 32 << 20)))
        var off: UInt64 = 0
        while off < size {
            let chunk = try vol.read(ino: ino, offset: off, count: 65536)
            if chunk.isEmpty { break }
            out.append(chunk)
            off += UInt64(chunk.count)
        }
        return out
    }

    private func writeChunked(_ vol: ExtVolume, ino: UInt64, data: Data, chunk: Int) throws {
        var off = 0
        while off < data.count {
            let n = min(chunk, data.count - off)
            let slice = data.subdata(in: off..<(off + n))
            let res = try vol.write(ino: ino, offset: UInt64(off), data: slice)
            #expect(res.written == n)
            off += n
        }
    }

    private func checkClean(_ img: URL, _ stage: String) throws {
        guard E2Tools.available("e2fsck") else { throw SkipTest("e2fsck not available") }
        let res = try E2Tools.run("e2fsck", ["-fn", img.path])
        #expect(res.status == 0, "e2fsck failed after \(stage):\n\(res.stdout)\n\(res.stderr)")
    }

    private func expectError(_ code: Int32? = nil, _ label: String, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("\(label): expected an error but operation succeeded")
        } catch let e as FSError {
            if let code {
                #expect(e.posixCode == code, "\(label): expected errno \(code), got \(e)")
            }
        } catch {
            Issue.record("\(label): unexpected error \(error)")
        }
    }

    /// Creates a fresh image, optionally populated with a small tree.
    private func makeImage(type: String, blockSize: Int, sizeMB: Int, populate: Bool) throws -> (base: URL, img: URL) {
        let base = try TestFS.makeTempDir("extw-\(type)")
        var rootURL: URL? = nil
        if populate {
            let r = base.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
            try Data("Hello, MacFS!\n".utf8).write(to: r.appendingPathComponent("hello.txt"))
            try makePattern(300_000, seed: 0x5566_7788).write(to: r.appendingPathComponent("big.bin"))
            try Data().write(to: r.appendingPathComponent("empty.bin"))
            try Data("keep".utf8).write(to: r.appendingPathComponent("keep.txt"))
            let sub = r.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data("nested content\n".utf8).write(to: sub.appendingPathComponent("nested.txt"))
            rootURL = r
        }
        let img = try TestFS.makeExtImage(dir: base, name: "\(type)-\(blockSize).img", type: type,
                                          sizeMB: sizeMB, blockSize: blockSize, label: "W_\(type)",
                                          rootDir: rootURL)
        return (base, img)
    }

    // MARK: - Regular file writes

    @Test func writeFilesExt4OneK() throws {
        try runFileWriteSuite(blockSize: 1024)
    }

    @Test func writeFilesExt4FourK() throws {
        try runFileWriteSuite(blockSize: 4096)
    }

    private func runFileWriteSuite(blockSize bs: Int) throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let (base, img) = try makeImage(type: "ext4", blockSize: bs, sizeMB: 64, populate: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vol = try ExtVolume(path: img.path, readOnly: false)
        defer { vol.device.close() }
        let root = ExtVolume.rootInode
        #expect(!vol.isReadOnly)
        #expect(vol.csumEnabled)
        let baseline = try vol.statfs()

        // Create + redundant create + invalid names.
        let created = try vol.create(dir: root, name: "new.txt", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        #expect(created.isRegular)
        #expect(created.size == 0)
        #expect(created.nlink == 1)
        #expect(created.uid == 501 && created.gid == 20)
        #expect(Int(created.mode & 0o7777) == 0o644)
        let again = try vol.create(dir: root, name: "new.txt", mode: 0o600, uid: 0, gid: 0, exclusive: false)
        #expect(again.ino == created.ino)
        expectError(EEXIST, "exclusive create existing") {
            _ = try vol.create(dir: root, name: "new.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        }
        expectError(EINVAL, "create invalid name") {
            _ = try vol.create(dir: root, name: "bad/name", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        }
        expectError(ENAMETOOLONG, "create name too long") {
            _ = try vol.create(dir: root, name: String(repeating: "x", count: 256), mode: 0o644, uid: 0, gid: 0, exclusive: true)
        }
        #expect(try vol.lookup(dir: root, name: "new.txt").ino == created.ino)

        // Write, append, and cross-block partial overwrite.
        var content = Data("Hello from MacFS\n".utf8)
        let (n1, a1) = try vol.write(ino: created.ino, offset: 0, data: content)
        #expect(n1 == content.count)
        #expect(a1.size == UInt64(content.count))
        let appended = Data("second line\n".utf8)
        _ = try vol.write(ino: created.ino, offset: UInt64(content.count), data: appended)
        content.append(appended)
        #expect(try readAll(vol, created.ino) == content)

        let cross = Data("ABCDE".utf8)
        let crossOff = bs - 2
        _ = try vol.write(ino: created.ino, offset: UInt64(crossOff), data: cross)
        if content.count < crossOff + cross.count {
            content.append(Data(count: crossOff + cross.count - content.count))
        }
        content.replaceSubrange(crossOff..<(crossOff + cross.count), with: cross)
        #expect(try readAll(vol, created.ino) == content)

        // setattr mode / ownership / timestamps.
        var ch = SetAttr()
        ch.mode = 0o600
        ch.uid = 1234
        ch.gid = 5678
        let mt = FSTime(sec: 1_700_000_000, nsec: 123_456_789)
        ch.atime = FSTime(sec: 1_700_000_001, nsec: 5)
        ch.mtime = mt
        ch.ctime = FSTime(sec: 1_700_000_002, nsec: 7)
        let a2 = try vol.setattr(ino: created.ino, changes: ch)
        #expect(a2.mode == (UInt16(S_IFREG) | 0o600))
        #expect(a2.uid == 1234 && a2.gid == 5678)
        #expect(a2.mtime == mt)
        #expect(a2.atime.sec == 1_700_000_001)
        #expect(a2.ctime.sec == 1_700_000_002)
        try checkClean(img, "bs=\(bs) basic create/write/setattr")

        // Multi-block 3MB file written in NFS-like chunks.
        let multiData = makePattern(3 * 1024 * 1024 + 777, seed: 0x1122_3344)
        let multi = try vol.create(dir: root, name: "multi.bin", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        try writeChunked(vol, ino: multi.ino, data: multiData, chunk: 65536)
        #expect(try readAll(vol, multi.ino) == multiData)
        #expect(try vol.getattr(ino: multi.ino).size == UInt64(multiData.count))
        try checkClean(img, "bs=\(bs) multi.bin written")

        let stat = try E2Tools.run("debugfs", ["-R", "stat /multi.bin", img.path])
        #expect(stat.status == 0, "debugfs stat failed: \(stat.stderr)")
        #expect(stat.stdout.contains("EXTENTS"), "expected extent mapped file: \(stat.stdout)")
        #expect(stat.stdout.contains("Size: \(multiData.count)"), "unexpected size in stat: \(stat.stdout)")
        let dumpPath = base.appendingPathComponent("dump.bin").path
        let dump = try E2Tools.run("debugfs", ["-R", "dump /multi.bin \(dumpPath)", img.path])
        #expect(dump.status == 0, "debugfs dump failed: \(dump.stderr)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: dumpPath)) == multiData)

        // Sparse file with holes.
        let sp = try vol.create(dir: root, name: "sparse.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        let head = Data("head".utf8)
        let tail = Data("tail!".utf8)
        let tailOff = 5 * bs + 17
        _ = try vol.write(ino: sp.ino, offset: 0, data: head)
        _ = try vol.write(ino: sp.ino, offset: UInt64(tailOff), data: tail)
        var spExpected = Data(count: tailOff + tail.count)
        spExpected.replaceSubrange(0..<head.count, with: head)
        spExpected.replaceSubrange(tailOff..<(tailOff + tail.count), with: tail)
        #expect(try readAll(vol, sp.ino) == spExpected)
        try checkClean(img, "bs=\(bs) sparse.bin")

        // Overwrite an existing (tool-created) file in the middle, then shrink it.
        let big = try vol.lookup(dir: root, name: "big.bin")
        let bigOrig = makePattern(300_000, seed: 0x5566_7788)
        #expect(try readAll(vol, big.ino) == bigOrig)
        let patchOff = 100_000
        let patch = makePattern(50_000, seed: 0xAABB_CCDD)
        _ = try vol.write(ino: big.ino, offset: UInt64(patchOff), data: patch)
        var bigModified = bigOrig
        bigModified.replaceSubrange(patchOff..<(patchOff + patch.count), with: patch)
        #expect(try readAll(vol, big.ino) == bigModified)
        let beforeShrink = try vol.getattr(ino: big.ino)
        var sc = SetAttr()
        sc.size = 1234
        let shrunk = try vol.setattr(ino: big.ino, changes: sc)
        #expect(shrunk.size == 1234)
        #expect(shrunk.allocatedSize < beforeShrink.allocatedSize)
        #expect(try readAll(vol, big.ino) == Data(bigModified.prefix(1234)))
        try checkClean(img, "bs=\(bs) big.bin overwrite+shrink")

        // Grow with setattr (tail zero-filled), then write into the hole.
        let grow = try vol.create(dir: root, name: "grow.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: grow.ino, offset: 0, data: Data("abc".utf8))
        let grownSize = 3 * bs + 5
        var gc = SetAttr()
        gc.size = UInt64(grownSize)
        let grown = try vol.setattr(ino: grow.ino, changes: gc)
        #expect(grown.size == UInt64(grownSize))
        var growExpected = Data("abc".utf8)
        growExpected.append(Data(count: grownSize - 3))
        #expect(try readAll(vol, grow.ino) == growExpected)
        let zz = Data("ZZ".utf8)
        _ = try vol.write(ino: grow.ino, offset: UInt64(2 * bs + 1), data: zz)
        growExpected.replaceSubrange((2 * bs + 1)..<(2 * bs + 3), with: zz)
        #expect(try readAll(vol, grow.ino) == growExpected)
        try checkClean(img, "bs=\(bs) grow.bin")

        // Shrink then re-extend must zero the truncated tail.
        let zero = try vol.create(dir: root, name: "zero.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: zero.ino, offset: 0, data: Data("abcdefghij".utf8))
        var zc = SetAttr()
        zc.size = 4
        _ = try vol.setattr(ino: zero.ino, changes: zc)
        zc.size = 10
        _ = try vol.setattr(ino: zero.ino, changes: zc)
        var zExpected = Data("abcd".utf8)
        zExpected.append(Data(count: 6))
        #expect(try readAll(vol, zero.ino) == zExpected)
        try checkClean(img, "bs=\(bs) shrink/re-extend zeroing")

        let after = try vol.statfs()
        #expect(after.freeBlocks < baseline.freeBlocks)
        #expect(after.freeFiles < baseline.freeFiles)
        #expect(after.freeFiles == baseline.freeFiles - 5)

        // Reopen read-only and verify everything persisted.
        vol.device.close()
        let ro = try ExtVolume(path: img.path, readOnly: true)
        defer { ro.device.close() }
        #expect(try readAll(ro, newInode(ro, root, "new.txt")) == content)
        #expect(try readAll(ro, multi.ino) == multiData)
        #expect(try readAll(ro, sp.ino) == spExpected)
        #expect(try readAll(ro, big.ino) == Data(bigModified.prefix(1234)))
        #expect(try readAll(ro, grow.ino) == growExpected)
        try checkClean(img, "bs=\(bs) final")
    }

    private func newInode(_ vol: ExtVolume, _ dir: UInt64, _ name: String) throws -> UInt64 {
        try vol.lookup(dir: dir, name: name).ino
    }

    // MARK: - Namespace operations

    @Test func namespaceOperationsExt4() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let (base, img) = try makeImage(type: "ext4", blockSize: 1024, sizeMB: 64, populate: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vol = try ExtVolume(path: img.path, readOnly: false)
        let root = ExtVolume.rootInode
        let baseline = try vol.statfs()
        let rootNlink0 = try vol.getattr(ino: root).nlink

        // mkdir and dot entries.
        let dirA = try vol.mkdir(dir: root, name: "dirA", mode: 0o755, uid: 501, gid: 20)
        #expect(dirA.isDirectory)
        #expect(dirA.nlink == 2)
        #expect(try vol.getattr(ino: root).nlink == rootNlink0 + 1)
        #expect(try names(vol, dirA.ino) == Set([".", ".."]))
        #expect(try vol.lookup(dir: dirA.ino, name: "..").ino == root)
        expectError(EEXIST, "mkdir existing") {
            _ = try vol.mkdir(dir: root, name: "dirA", mode: 0o755, uid: 0, gid: 0)
        }
        let child = try vol.mkdir(dir: dirA.ino, name: "child", mode: 0o700, uid: 501, gid: 20)
        #expect(try vol.getattr(ino: dirA.ino).nlink == 3)
        #expect(try vol.lookup(dir: child.ino, name: "..").ino == dirA.ino)

        // Files inside nested dirs.
        let f1 = try vol.create(dir: dirA.ino, name: "f1.txt", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        _ = try vol.write(ino: f1.ino, offset: 0, data: Data("one".utf8))
        let f2 = try vol.create(dir: dirA.ino, name: "f2.txt", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        _ = try vol.write(ino: f2.ino, offset: 0, data: Data("two".utf8))
        let leaf = try vol.create(dir: child.ino, name: "leaf.txt", mode: 0o600, uid: 501, gid: 20, exclusive: true)
        _ = try vol.write(ino: leaf.ino, offset: 0, data: Data("leaf".utf8))
        #expect(try readAll(vol, f1.ino) == Data("one".utf8))
        #expect(try readAll(vol, f2.ino) == Data("two".utf8))
        #expect(try readAll(vol, leaf.ino) == Data("leaf".utf8))

        // Symlinks: fast (inline) and long (data blocks).
        let shortTarget = "f1.txt"
        let s1 = try vol.symlink(dir: dirA.ino, name: "s1", target: shortTarget, uid: 501, gid: 20)
        #expect(s1.isSymlink)
        #expect(s1.size == UInt64(shortTarget.utf8.count))
        #expect(s1.allocatedSize == 0)
        #expect(try vol.readlink(ino: s1.ino) == shortTarget)
        let longTarget = String(repeating: "abcdefghij", count: 30)
        let s2 = try vol.symlink(dir: dirA.ino, name: "s2-long", target: longTarget, uid: 0, gid: 0)
        #expect(s2.isSymlink)
        #expect(s2.size == UInt64(longTarget.utf8.count))
        #expect(s2.allocatedSize > 0)
        #expect(try vol.readlink(ino: s2.ino) == longTarget)
        expectError(EEXIST, "symlink existing") {
            _ = try vol.symlink(dir: dirA.ino, name: "s1", target: "x", uid: 0, gid: 0)
        }
        try checkClean(img, "namespace: create/mkdir/symlink")

        // Remove files, symlinks, and dirs.
        for n in ["f2.txt", "f1.txt", "s1", "s2-long"] {
            _ = try vol.remove(dir: dirA.ino, name: n, isDirectory: false)
        }
        #expect(throws: (any Error).self) { _ = try vol.lookup(dir: dirA.ino, name: "f1.txt") }
        expectError(ENOTEMPTY, "rmdir non-empty") {
            _ = try vol.remove(dir: dirA.ino, name: "child", isDirectory: true)
        }
        expectError(EISDIR, "unlink dir") {
            _ = try vol.remove(dir: dirA.ino, name: "child", isDirectory: false)
        }
        expectError(ENOTDIR, "rmdir file") {
            _ = try vol.remove(dir: child.ino, name: "leaf.txt", isDirectory: true)
        }
        expectError(ENOENT, "remove missing") {
            _ = try vol.remove(dir: dirA.ino, name: "nope", isDirectory: false)
        }
        _ = try vol.remove(dir: child.ino, name: "leaf.txt", isDirectory: false)
        _ = try vol.remove(dir: dirA.ino, name: "child", isDirectory: true)
        #expect(try vol.getattr(ino: dirA.ino).nlink == 2)
        #expect(try vol.lookup(dir: dirA.ino, name: "..").ino == root)
        try checkClean(img, "namespace: remove")

        // Rename file within the same directory.
        let ra = try vol.create(dir: dirA.ino, name: "a.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: ra.ino, offset: 0, data: Data("AAA".utf8))
        _ = try vol.rename(fromDir: dirA.ino, fromName: "a.txt", toDir: dirA.ino, toName: "b.txt")
        #expect(throws: (any Error).self) { _ = try vol.lookup(dir: dirA.ino, name: "a.txt") }
        #expect(try vol.lookup(dir: dirA.ino, name: "b.txt").ino == ra.ino)
        _ = try vol.rename(fromDir: dirA.ino, fromName: "b.txt", toDir: dirA.ino, toName: "b.txt")

        // Rename across directories; overwrite existing file.
        let src = try vol.mkdir(dir: root, name: "src", mode: 0o755, uid: 0, gid: 0)
        let dst = try vol.mkdir(dir: root, name: "dst", mode: 0o755, uid: 0, gid: 0)
        let m = try vol.create(dir: src.ino, name: "m.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: m.ino, offset: 0, data: Data("MOVED".utf8))
        _ = try vol.rename(fromDir: src.ino, fromName: "m.txt", toDir: dst.ino, toName: "m2.txt")
        #expect(throws: (any Error).self) { _ = try vol.lookup(dir: src.ino, name: "m.txt") }
        #expect(try readAll(vol, m.ino) == Data("MOVED".utf8))

        let x = try vol.create(dir: dst.ino, name: "x.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: x.ino, offset: 0, data: Data("X".utf8))
        let y = try vol.create(dir: dst.ino, name: "y.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: y.ino, offset: 0, data: Data("YYY".utf8))
        let xIno = x.ino, yIno = y.ino
        _ = try vol.rename(fromDir: dst.ino, fromName: "x.txt", toDir: dst.ino, toName: "y.txt")
        #expect(try vol.lookup(dir: dst.ino, name: "y.txt").ino == xIno)
        #expect(try readAll(vol, xIno) == Data("X".utf8))
        #expect(throws: (any Error).self) { _ = try vol.lookup(dir: dst.ino, name: "x.txt") }
        expectError(ESTALE, "overwritten inode freed") { _ = try vol.getattr(ino: yIno) }

        // Rename directory across parents updates ".." and link counts.
        let moved = try vol.mkdir(dir: src.ino, name: "moved", mode: 0o755, uid: 0, gid: 0)
        let inner = try vol.create(dir: moved.ino, name: "inner.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: inner.ino, offset: 0, data: Data("INNER".utf8))
        #expect(try vol.getattr(ino: src.ino).nlink == 3)
        #expect(try vol.getattr(ino: dst.ino).nlink == 2)
        _ = try vol.rename(fromDir: src.ino, fromName: "moved", toDir: dst.ino, toName: "moved")
        #expect(try vol.getattr(ino: src.ino).nlink == 2)
        #expect(try vol.getattr(ino: dst.ino).nlink == 3)
        #expect(try vol.lookup(dir: dst.ino, name: "moved").ino == moved.ino)
        #expect(try vol.lookup(dir: moved.ino, name: "..").ino == dst.ino)
        #expect(try names(vol, moved.ino) == Set([".", "..", "inner.txt"]))
        #expect(try readAll(vol, inner.ino) == Data("INNER".utf8))
        expectError(EINVAL, "move dir into own subtree") {
            _ = try vol.rename(fromDir: dst.ino, fromName: "moved", toDir: moved.ino, toName: "loop")
        }
        try checkClean(img, "namespace: rename")

        // Nested subtree move.
        let sub = try vol.mkdir(dir: src.ino, name: "sub", mode: 0o755, uid: 0, gid: 0)
        let subInner = try vol.mkdir(dir: sub.ino, name: "inner", mode: 0o755, uid: 0, gid: 0)
        let deep = try vol.create(dir: subInner.ino, name: "deep.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: deep.ino, offset: 0, data: Data("deep".utf8))
        _ = try vol.rename(fromDir: src.ino, fromName: "sub", toDir: dst.ino, toName: "sub2")
        #expect(try vol.lookup(dir: dst.ino, name: "sub2").ino == sub.ino)
        #expect(try vol.lookup(dir: sub.ino, name: "..").ino == dst.ino)
        #expect(try vol.lookup(dir: subInner.ino, name: "..").ino == sub.ino)
        #expect(try readAll(vol, deep.ino) == Data("deep".utf8))
        #expect(try vol.getattr(ino: src.ino).nlink == 2)
        #expect(try vol.getattr(ino: dst.ino).nlink == 4)

        // Rename over an empty directory.
        let d1 = try vol.mkdir(dir: dst.ino, name: "d1", mode: 0o755, uid: 0, gid: 0)
        let d2 = try vol.mkdir(dir: dst.ino, name: "d2", mode: 0o755, uid: 0, gid: 0)
        let dstNlink = try vol.getattr(ino: dst.ino).nlink
        _ = try vol.rename(fromDir: dst.ino, fromName: "d1", toDir: dst.ino, toName: "d2")
        #expect(try vol.lookup(dir: dst.ino, name: "d2").ino == d1.ino)
        #expect(try vol.getattr(ino: dst.ino).nlink == dstNlink - 1)
        expectError(ESTALE, "replaced dir inode freed") { _ = try vol.getattr(ino: d2.ino) }
        expectError(ENOTEMPTY, "rename dir over non-empty dir") {
            _ = try vol.rename(fromDir: dst.ino, fromName: "d2", toDir: dst.ino, toName: "moved")
        }
        expectError(EISDIR, "rename file over dir") {
            _ = try vol.rename(fromDir: dst.ino, fromName: "m2.txt", toDir: dst.ino, toName: "d2")
        }
        expectError(ENOTDIR, "rename dir over file") {
            _ = try vol.rename(fromDir: dst.ino, fromName: "d2", toDir: dst.ino, toName: "m2.txt")
        }
        expectError(ENOENT, "rename missing source") {
            _ = try vol.rename(fromDir: dst.ino, fromName: "missing", toDir: dst.ino, toName: "zz")
        }
        #expect(try readAll(vol, m.ino) == Data("MOVED".utf8))
        try checkClean(img, "namespace: overwrite + errors")

        // A directory with many long names spans several blocks.
        let many = try vol.mkdir(dir: root, name: "many", mode: 0o755, uid: 0, gid: 0)
        var longNames: [String] = []
        for i in 0..<60 {
            let nm = String(format: "f%03d", i) + String(repeating: "n", count: 76)
            longNames.append(nm)
            let a = try vol.create(dir: many.ino, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
            _ = try vol.write(ino: a.ino, offset: 0, data: Data("content \(i)".utf8))
        }
        #expect(try vol.getattr(ino: many.ino).size > UInt64(vol.blockSize))
        var manyNames = try names(vol, many.ino)
        #expect(manyNames.count == 62)
        for (i, nm) in longNames.enumerated() {
            let a = try vol.lookup(dir: many.ino, name: nm)
            #expect(try readAll(vol, a.ino) == Data("content \(i)".utf8))
        }
        // Delete every other entry, then add new ones to reuse freed slots.
        for i in stride(from: 0, to: 60, by: 2) {
            _ = try vol.remove(dir: many.ino, name: longNames[i], isDirectory: false)
        }
        for i in stride(from: 0, to: 60, by: 2) {
            let nm = String(format: "g%03d", i) + String(repeating: "m", count: 76)
            _ = try vol.create(dir: many.ino, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
        }
        manyNames = try names(vol, many.ino)
        #expect(manyNames.count == 62)
        for i in stride(from: 0, to: 60, by: 2) {
            #expect(!manyNames.contains(longNames[i]))
            #expect(manyNames.contains(String(format: "g%03d", i) + String(repeating: "m", count: 76)))
        }
        try checkClean(img, "namespace: many entries")

        // Clean everything back out; inodes must be fully returned.
        for i in stride(from: 0, to: 60, by: 2) {
            _ = try vol.remove(dir: many.ino, name: String(format: "g%03d", i) + String(repeating: "m", count: 76), isDirectory: false)
        }
        for i in stride(from: 1, to: 60, by: 2) {
            _ = try vol.remove(dir: many.ino, name: longNames[i], isDirectory: false)
        }
        #expect(try names(vol, many.ino) == Set([".", ".."]))
        _ = try vol.remove(dir: root, name: "many", isDirectory: true)
        // Remove remaining tree: dirA, src, dst (recursively).
        _ = try vol.remove(dir: dirA.ino, name: "b.txt", isDirectory: false)
        _ = try vol.remove(dir: root, name: "dirA", isDirectory: true)

        _ = try vol.remove(dir: dst.ino, name: "m2.txt", isDirectory: false)
        _ = try vol.remove(dir: dst.ino, name: "y.txt", isDirectory: false)
        _ = try vol.remove(dir: moved.ino, name: "inner.txt", isDirectory: false)
        _ = try vol.remove(dir: subInner.ino, name: "deep.txt", isDirectory: false)
        _ = try vol.remove(dir: sub.ino, name: "inner", isDirectory: true)
        _ = try vol.remove(dir: dst.ino, name: "sub2", isDirectory: true)
        _ = try vol.remove(dir: dst.ino, name: "moved", isDirectory: true)
        _ = try vol.remove(dir: dst.ino, name: "d2", isDirectory: true)
        _ = try vol.remove(dir: root, name: "dst", isDirectory: true)
        _ = try vol.remove(dir: root, name: "src", isDirectory: true)
        #expect(try vol.getattr(ino: root).nlink == rootNlink0)
        let end = try vol.statfs()
        #expect(end.freeFiles == baseline.freeFiles, "inode leak: \(end.freeFiles) vs \(baseline.freeFiles)")
        #expect(end.freeBlocks == baseline.freeBlocks, "block leak: \(end.freeBlocks) vs \(baseline.freeBlocks)")
        try checkClean(img, "namespace: cleanup")
        vol.device.close()
        let ro = try ExtVolume(path: img.path, readOnly: true)
        defer { ro.device.close() }
        #expect(try names(ro, root).isSuperset(of: ["hello.txt", "big.bin", "keep.txt", "sub"]))
        #expect(try readAll(ro, newInode(ro, root, "keep.txt")) == Data("keep".utf8))
    }

    // MARK: - Classic indirect blocks (ext2/ext3)

    @Test func classicIndirectExt2() throws {
        try runClassicSuite(type: "ext2")
    }

    @Test func classicIndirectExt3() throws {
        try runClassicSuite(type: "ext3")
    }

    private func runClassicSuite(type: String) throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let (base, img) = try makeImage(type: type, blockSize: 1024, sizeMB: 64, populate: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let vol = try ExtVolume(path: img.path, readOnly: false)
        defer { vol.device.close() }
        let root = ExtVolume.rootInode
        let baseline = try vol.statfs()

        // 2MB+ file requires direct + single + double indirect blocks.
        let ind = try vol.create(dir: root, name: "indirect.bin", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        let data = makePattern(2 * 1024 * 1024 + 123, seed: 0xCAFE_BABE)
        try writeChunked(vol, ino: ind.ino, data: data, chunk: 65536)
        #expect(try readAll(vol, ind.ino) == data)
        let afterWrite = try vol.statfs()
        #expect(afterWrite.freeBlocks < baseline.freeBlocks - 2000)
        let stat = try E2Tools.run("debugfs", ["-R", "stat /indirect.bin", img.path])
        #expect(stat.status == 0, "debugfs stat: \(stat.stderr)")
        #expect(!stat.stdout.contains("EXTENTS"), "\(type) should use classic block map: \(stat.stdout)")
        try checkClean(img, "\(type) indirect written")

        let dumpPath = base.appendingPathComponent("dump.bin").path
        let dump = try E2Tools.run("debugfs", ["-R", "dump /indirect.bin \(dumpPath)", img.path])
        #expect(dump.status == 0, "debugfs dump: \(dump.stderr)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: dumpPath)) == data)

        // Truncate into the double-indirect range (300 blocks), then to direct only.
        var sc = SetAttr()
        sc.size = 300 * 1024
        let shr = try vol.setattr(ino: ind.ino, changes: sc)
        #expect(shr.size == 300 * 1024)
        let afterTrunc = try vol.statfs()
        #expect(afterTrunc.freeBlocks > afterWrite.freeBlocks)
        #expect(try readAll(vol, ind.ino) == Data(data.prefix(300 * 1024)))
        try checkClean(img, "\(type) truncate to 300K")

        sc.size = 5 * 1024
        _ = try vol.setattr(ino: ind.ino, changes: sc)
        #expect(try readAll(vol, ind.ino) == Data(data.prefix(5 * 1024)))
        try checkClean(img, "\(type) truncate to 5K")

        // Write at an offset in single-indirect range, crossing into double-indirect.
        let rewrite = makePattern(100_000, seed: 0x0BAD_F00D)
        let rwOff = 250 * 1024
        _ = try vol.write(ino: ind.ino, offset: UInt64(rwOff), data: rewrite)
        var expected = Data(count: rwOff + rewrite.count)
        expected.replaceSubrange(0..<(5 * 1024), with: data.prefix(5 * 1024))
        expected.replaceSubrange(rwOff..<(rwOff + rewrite.count), with: rewrite)
        #expect(try readAll(vol, ind.ino) == expected)
        try checkClean(img, "\(type) rewrite across indirect levels")

        // Single-indirect-only file.
        let single = try vol.create(dir: root, name: "single.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        let sd = makePattern(200 * 1024, seed: 0x1357_9BDF)
        try writeChunked(vol, ino: single.ino, data: sd, chunk: 32768)
        #expect(try readAll(vol, single.ino) == sd)
        try checkClean(img, "\(type) single indirect")

        // Removing everything must return all blocks and inodes.
        _ = try vol.remove(dir: root, name: "single.bin", isDirectory: false)
        _ = try vol.remove(dir: root, name: "indirect.bin", isDirectory: false)
        try checkClean(img, "\(type) after remove")
        let end = try vol.statfs()
        #expect(end.freeBlocks == baseline.freeBlocks, "\(type): block leak \(end.freeBlocks) vs \(baseline.freeBlocks)")
        #expect(end.freeFiles == baseline.freeFiles, "\(type): inode leak \(end.freeFiles) vs \(baseline.freeFiles)")
    }

    // MARK: - htree directories

    @Test func htreeDirectoryEdits() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let base = try TestFS.makeTempDir("extw-htree")
        defer { try? FileManager.default.removeItem(at: base) }
        let rootTree = base.appendingPathComponent("root")
        let bigdir = rootTree.appendingPathComponent("bigdir")
        try FileManager.default.createDirectory(at: bigdir, withIntermediateDirectories: true)
        for i in 0..<320 {
            let name = String(format: "file%03d.txt", i)
            try Data("content of \(name)\n".utf8).write(to: bigdir.appendingPathComponent(name))
        }
        let img = try TestFS.makeExtImage(dir: base, name: "htree.img", type: "ext4", sizeMB: 64,
                                          blockSize: 4096, label: "HTREE", rootDir: rootTree)
        // Force the indexed (htree) directory layout.
        let optimize = try E2Tools.run("e2fsck", ["-fD", "-y", img.path])
        #expect(optimize.status == 0 || optimize.status == 1, "e2fsck -fD failed: \(optimize.stdout)\(optimize.stderr)")
        try checkClean(img, "htree prepared")

        let vol = try ExtVolume(path: img.path, readOnly: false)
        let root = ExtVolume.rootInode
        let big = try vol.lookup(dir: root, name: "bigdir")
        let before = try vol.readInode(big.ino)
        #expect(before.flags & ExtInodeFlag.index != 0, "expected htree INDEX flag, flags=0x\(String(before.flags, radix: 16))")

        // Mutate inside the indexed directory: create, remove, create, rename.
        let added = try vol.create(dir: big.ino, name: "zz-new.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: added.ino, offset: 0, data: Data("new file in htree dir\n".utf8))
        _ = try vol.remove(dir: big.ino, name: "file000.txt", isDirectory: false)
        _ = try vol.remove(dir: big.ino, name: "file123.txt", isDirectory: false)
        let another = try vol.create(dir: big.ino, name: "another.txt", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        _ = try vol.write(ino: another.ino, offset: 0, data: Data("another".utf8))
        _ = try vol.rename(fromDir: big.ino, fromName: "file001.txt", toDir: big.ino, toName: "renamed-001.txt")

        let after = try vol.readInode(big.ino)
        #expect(after.flags & ExtInodeFlag.index == 0, "directory should be linearized after edits")
        var expected = Set<String>([".", "..", "zz-new.txt", "another.txt", "renamed-001.txt"])
        for i in 0..<320 where i != 0 && i != 1 && i != 123 {
            expected.insert(String(format: "file%03d.txt", i))
        }
        #expect(expected.count == 322)
        let actual = try names(vol, big.ino)
        #expect(actual == expected, "missing=\(expected.subtracting(actual).sorted()) extra=\(actual.subtracting(expected).sorted())")
        #expect(try readAll(vol, added.ino) == Data("new file in htree dir\n".utf8))
        #expect(try readAll(vol, another.ino) == Data("another".utf8))
        let renamed = try vol.lookup(dir: big.ino, name: "renamed-001.txt")
        #expect(try readAll(vol, renamed.ino) == Data("content of file001.txt\n".utf8))
        #expect(throws: (any Error).self) { _ = try vol.lookup(dir: big.ino, name: "file000.txt") }
        try checkClean(img, "htree edits")

        // Directory that grows over several blocks with long names.
        let many = try vol.mkdir(dir: root, name: "many", mode: 0o755, uid: 0, gid: 0)
        var longNames: [String] = []
        for i in 0..<100 {
            let nm = String(format: "m%04d", i) + String(repeating: "x", count: 54)
            longNames.append(nm)
            let a = try vol.create(dir: many.ino, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
            _ = try vol.write(ino: a.ino, offset: 0, data: Data("n\(i)".utf8))
        }
        #expect(try vol.getattr(ino: many.ino).size >= UInt64(2 * vol.blockSize))
        #expect(try names(vol, many.ino).count == 102)
        for i in stride(from: 0, to: 100, by: 9) {
            let a = try vol.lookup(dir: many.ino, name: longNames[i])
            #expect(try readAll(vol, a.ino) == Data("n\(i)".utf8))
        }
        for i in stride(from: 0, to: 50, by: 2) {
            _ = try vol.remove(dir: many.ino, name: longNames[i], isDirectory: false)
        }
        for i in stride(from: 0, to: 50, by: 2) {
            let nm = String(format: "p%04d", i) + String(repeating: "y", count: 54)
            _ = try vol.create(dir: many.ino, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
        }
        #expect(try names(vol, many.ino).count == 102)
        try checkClean(img, "htree multi-block dir")
        for i in 50..<100 {
            _ = try vol.remove(dir: many.ino, name: longNames[i], isDirectory: false)
        }
        for i in stride(from: 1, to: 50, by: 2) {
            _ = try vol.remove(dir: many.ino, name: longNames[i], isDirectory: false)
        }
        for i in stride(from: 0, to: 50, by: 2) {
            _ = try vol.remove(dir: many.ino, name: String(format: "p%04d", i) + String(repeating: "y", count: 54), isDirectory: false)
        }
        #expect(try names(vol, many.ino) == Set([".", ".."]))
        _ = try vol.remove(dir: root, name: "many", isDirectory: true)
        try checkClean(img, "htree cleanup")

        vol.device.close()
        let ro = try ExtVolume(path: img.path, readOnly: true)
        defer { ro.device.close() }
        let bigRo = try ro.lookup(dir: root, name: "bigdir")
        let roNames = try names(ro, bigRo.ino)
        #expect(roNames == expected)
    }

    // MARK: - Uninit groups, deep extent trees, large files

    @Test func uninitGroupsExtentTreeAndLargeFile() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let base = try TestFS.makeTempDir("extw-depth")
        defer { try? FileManager.default.removeItem(at: base) }
        let img = try TestFS.makeExtImage(dir: base, name: "depth.img", type: "ext4", sizeMB: 64,
                                          blockSize: 1024, label: "DEPTH")
        let vol = try ExtVolume(path: img.path, readOnly: false)
        defer { vol.device.close() }
        let root = ExtVolume.rootInode
        let bs = vol.blockSize
        let baseline = try vol.statfs()
        let uninitInodes = vol.groups.filter { $0.flags & ExtGroupFlag.inodeUninit != 0 }.count
        let uninitBlocks = vol.groups.filter { $0.flags & ExtGroupFlag.blockUninit != 0 }.count
        #expect(uninitInodes > 0, "expected INODE_UNINIT groups, flags=\(vol.groups.map { $0.flags })")

        // Mass create crosses inode group boundaries and exercises inode-table init.
        var expectedNames = Set<String>([".", "..", "lost+found"])
        for i in 0..<150 {
            let nm = String(format: "f%03d.txt", i)
            expectedNames.insert(nm)
            let a = try vol.create(dir: root, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
            _ = try vol.write(ino: a.ino, offset: 0, data: Data("file \(i)\n".utf8))
            if i % 25 == 0 {
                #expect(try readAll(vol, a.ino) == Data("file \(i)\n".utf8))
            }
        }
        #expect(try names(vol, root) == expectedNames)
        for i in stride(from: 0, to: 150, by: 17) {
            let a = try vol.lookup(dir: root, name: String(format: "f%03d.txt", i))
            #expect(try readAll(vol, a.ino) == Data("file \(i)\n".utf8))
        }
        #expect(try vol.getattr(ino: root).size > UInt64(2 * bs), "root dir should span multiple blocks")
        let afterMass = try vol.statfs()
        #expect(afterMass.freeFiles == baseline.freeFiles - 150)
        try checkClean(img, "mass create")
        let beforeDepth2 = afterMass

        // Sparse file with 400 separate single-block extents: forces a depth-2 extent tree at 1K blocks.
        let d2 = try vol.create(dir: root, name: "depth2.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        let count = 400
        let strideBytes = 2 * bs
        let pieceLen = 100
        var d2Expected = Data(count: (count - 1) * strideBytes + pieceLen)
        for i in 0..<count {
            var piece = Data(count: pieceLen)
            for j in 0..<pieceLen { piece[j] = UInt8((i &* 31 &+ j &* 7 &+ 1) & 0xFF) }
            let off = i * strideBytes
            _ = try vol.write(ino: d2.ino, offset: UInt64(off), data: piece)
            d2Expected.replaceSubrange(off..<(off + pieceLen), with: piece)
        }
        let d2Inode = try vol.readInode(d2.ino)
        #expect(d2Inode.flags & ExtInodeFlag.extents != 0)
        #expect(d2Inode.iBlock.u16(at: 0) == 0xF30A)
        #expect(d2Inode.iBlock.u16(at: 6) == 2, "expected depth-2 extent tree, header=\(d2Inode.iBlock.bytes(at: 0, count: 12) as NSData)")
        #expect(try readAll(vol, d2.ino) == d2Expected)
        try checkClean(img, "depth-2 extent tree")

        // Overwrite one block of the depth-2 file.
        let updOff = 250 * strideBytes + 10
        let upd = Data("UPDATED-BLOCK".utf8)
        _ = try vol.write(ino: d2.ino, offset: UInt64(updOff), data: upd)
        d2Expected.replaceSubrange(updOff..<(updOff + upd.count), with: upd)
        #expect(try readAll(vol, d2.ino) == d2Expected)
        try checkClean(img, "depth-2 overwrite")

        _ = try vol.remove(dir: root, name: "depth2.bin", isDirectory: false)
        let afterRemove = try vol.statfs()
        #expect(afterRemove.freeBlocks == beforeDepth2.freeBlocks, "block leak after depth2 remove: \(afterRemove.freeBlocks) vs \(beforeDepth2.freeBlocks)")
        #expect(afterRemove.freeFiles == beforeDepth2.freeFiles)
        try checkClean(img, "depth-2 removed")

        // Large file spanning multiple block groups (touches BLOCK_UNINIT groups).
        let hugeData = makePattern(10 * 1024 * 1024 + 5, seed: 0xDEAD_BEEF)
        let huge = try vol.create(dir: root, name: "huge.bin", mode: 0o644, uid: 0, gid: 0, exclusive: true)
        try writeChunked(vol, ino: huge.ino, data: hugeData, chunk: 65536)
        #expect(try vol.getattr(ino: huge.ino).size == UInt64(hugeData.count))
        #expect(try readAll(vol, huge.ino) == hugeData)
        try checkClean(img, "huge 10MB file")

        let dumpPath = base.appendingPathComponent("huge.dump").path
        let dump = try E2Tools.run("debugfs", ["-R", "dump /huge.bin \(dumpPath)", img.path])
        #expect(dump.status == 0, "debugfs dump: \(dump.stderr)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: dumpPath)) == hugeData)

        // After huge write, any remaining groups should still be usable for small files.
        for i in 0..<20 {
            let nm = "post\(i).txt"
            let a = try vol.create(dir: root, name: nm, mode: 0o644, uid: 0, gid: 0, exclusive: true)
            _ = try vol.write(ino: a.ino, offset: 0, data: Data("post \(i)".utf8))
            #expect(try readAll(vol, a.ino) == Data("post \(i)".utf8))
        }
        try checkClean(img, "post-huge small files")
        #expect(vol.groups.reduce(UInt64(0)) { $0 + UInt64($1.freeBlocks) } == vol.sb.freeBlocksCount)
        #expect(vol.groups.reduce(UInt64(0)) { $0 + UInt64($1.freeInodes) } == vol.sb.freeInodesCount)
        _ = uninitBlocks

        vol.device.close()
        let ro = try ExtVolume(path: img.path, readOnly: true)
        defer { ro.device.close() }
        #expect(try readAll(ro, huge.ino) == hugeData)
    }

    // MARK: - Unwritten extents

    @Test func unwrittenExtentsPunch() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck"), E2Tools.available("debugfs") else { return }
        let base = try TestFS.makeTempDir("extw-punch")
        defer { try? FileManager.default.removeItem(at: base) }
        let rootTree = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootTree, withIntermediateDirectories: true)
        let data = makePattern(2 * 1024 * 1024, seed: 0x2468_ACE0)
        try data.write(to: rootTree.appendingPathComponent("data.bin"))
        try Data().write(to: rootTree.appendingPathComponent("unwrit.bin"))
        let img = try TestFS.makeExtImage(dir: base, name: "punch.img", type: "ext4", sizeMB: 32,
                                          blockSize: 4096, label: "PUNCH", rootDir: rootTree)
        let bs = 4096
        // debugfs punch takes an inclusive block range.
        for (start, end) in [("10", "19"), ("100", "139")] {
            let r = try E2Tools.run("debugfs", ["-w", "-R", "punch /data.bin \(start) \(end)", img.path])
            #expect(r.status == 0, "punch failed: \(r.stderr)")
        }
        // Allocate an uninitialized (unwritten) extent in unwrit.bin.
        let falloc = try E2Tools.run("debugfs", ["-w", "-R", "fallocate /unwrit.bin 0 15", img.path])
        #expect(falloc.status == 0, "fallocate failed: \(falloc.stderr)")
        let exts = try E2Tools.run("debugfs", ["-R", "dump_extents -l /unwrit.bin", img.path])
        #expect(exts.stdout.contains("Uninit"), "expected unwritten extent: \(exts.stdout)")

        let vol = try ExtVolume(path: img.path, readOnly: false)
        defer { vol.device.close() }
        let root = ExtVolume.rootInode
        let attr = try vol.lookup(dir: root, name: "data.bin")
        let baseline = try vol.statfs()

        // Reader sees zeros in punched ranges.
        let orig = try readAll(vol, attr.ino)
        var expected = data
        for (s, e) in [(10, 20), (100, 140)] {
            expected.replaceSubrange((s * bs)..<(e * bs), with: Data(count: (e - s) * bs))
        }
        #expect(orig == expected)

        // Writing into holes materializes only the touched blocks.
        let wOff = 12 * bs + 100
        let wData = Data("HELLO-HOLE".utf8)
        _ = try vol.write(ino: attr.ino, offset: UInt64(wOff), data: wData)
        expected.replaceSubrange(wOff..<(wOff + wData.count), with: wData)
        #expect(try readAll(vol, attr.ino) == expected)
        let wOff2 = 18 * bs + 7
        let wData2 = makePattern(500, seed: 0x7777)
        _ = try vol.write(ino: attr.ino, offset: UInt64(wOff2), data: wData2)
        expected.replaceSubrange(wOff2..<(wOff2 + wData2.count), with: wData2)
        #expect(try readAll(vol, attr.ino) == expected)
        try checkClean(img, "write into punched holes")

        let dumpPath = base.appendingPathComponent("dump.bin").path
        let dump = try E2Tools.run("debugfs", ["-R", "dump /data.bin \(dumpPath)", img.path])
        #expect(dump.status == 0, "debugfs dump: \(dump.stderr)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: dumpPath)) == expected)

        // Extend the unwritten-extent inode to its allocated size, then write into it.
        let un = try vol.lookup(dir: root, name: "unwrit.bin")
        var sc = SetAttr()
        sc.size = UInt64(16 * bs)
        let grown = try vol.setattr(ino: un.ino, changes: sc)
        #expect(grown.size == UInt64(16 * bs))
        #expect(grown.allocatedSize == UInt64(16 * bs))
        #expect(try readAll(vol, un.ino) == Data(count: 16 * bs))
        var unExpected = Data(count: 16 * bs)
        for (block, payload) in [(0, Data("EDGE-START".utf8)),
                                 (5, Data("MIDDLE-UNWRITTEN".utf8)),
                                 (15, Data("EDGE-END".utf8))] {
            let off = block * bs + 33
            _ = try vol.write(ino: un.ino, offset: UInt64(off), data: payload)
            unExpected.replaceSubrange(off..<(off + payload.count), with: payload)
            #expect(try readAll(vol, un.ino) == unExpected)
        }
        // Five runs (written/unwritten alternating) exceed the 4-entry root,
        // so exactly one extent tree block is added but no new data blocks.
        let unAlloc = try vol.getattr(ino: un.ino).allocatedSize
        #expect(unAlloc == UInt64(17 * bs), "expected 16 data blocks + 1 extent node, got \(unAlloc)")
        try checkClean(img, "write into unwritten extents")
        let unDumpPath = base.appendingPathComponent("unwrit.dump").path
        let unDump = try E2Tools.run("debugfs", ["-R", "dump /unwrit.bin \(unDumpPath)", img.path])
        #expect(unDump.status == 0, "debugfs dump: \(unDump.stderr)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: unDumpPath)) == unExpected)

        // Removing the files frees every block and inode.
        _ = try vol.remove(dir: root, name: "data.bin", isDirectory: false)
        _ = try vol.remove(dir: root, name: "unwrit.bin", isDirectory: false)
        try checkClean(img, "punched/unwritten files removed")
        let end = try vol.statfs()
        #expect(end.freeBlocks > baseline.freeBlocks)
        #expect(end.freeFiles == baseline.freeFiles + 2)
    }

    // MARK: - Read-only backend rejection

    @Test func readOnlyBackendRejectsMutation() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck") else { return }
        let (base, img) = try makeImage(type: "ext4", blockSize: 4096, sizeMB: 32, populate: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vol = try ExtVolume(path: img.path, readOnly: true)
        defer { vol.device.close() }
        #expect(vol.isReadOnly)
        let root = ExtVolume.rootInode
        let hello = try vol.lookup(dir: root, name: "hello.txt")
        let sub = try vol.lookup(dir: root, name: "sub")
        expectError(EROFS, "write") { _ = try vol.write(ino: hello.ino, offset: 0, data: Data("x".utf8)) }
        expectError(EROFS, "create") { _ = try vol.create(dir: root, name: "n", mode: 0o644, uid: 0, gid: 0, exclusive: true) }
        expectError(EROFS, "mkdir") { _ = try vol.mkdir(dir: root, name: "n", mode: 0o755, uid: 0, gid: 0) }
        expectError(EROFS, "symlink") { _ = try vol.symlink(dir: root, name: "n", target: "t", uid: 0, gid: 0) }
        expectError(EROFS, "remove") { _ = try vol.remove(dir: root, name: "hello.txt", isDirectory: false) }
        expectError(EROFS, "rename") { _ = try vol.rename(fromDir: root, fromName: "hello.txt", toDir: root, toName: "h2") }
        var sc = SetAttr()
        sc.size = 1
        expectError(EROFS, "setattr") { _ = try vol.setattr(ino: hello.ino, changes: sc) }
        try vol.sync()
        #expect(try names(vol, root).contains("hello.txt"))
        #expect(try names(vol, sub.ino).contains("nested.txt"))
        try checkClean(img, "read-only rejections")
    }
}
