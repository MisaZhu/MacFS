import Foundation
import Testing
@testable import MacFSCore

@Suite("ext2/3/4 read engine")
struct ExtReadTests {

    private struct Fixture {
        let dir: URL
        let image: URL
        let bigData: Data
        let files: [String: Data]
    }

    private func makeBigData(_ size: Int) -> Data {
        var d = Data(count: size)
        var x: UInt32 = 0x1234_5678
        for i in 0..<size {
            x = x &* 1664525 &+ 1013904223
            d[i] = UInt8((x >> 16) & 0xFF)
        }
        return d
    }

    private func buildTree() throws -> (root: URL, bigData: Data) {
        let fm = FileManager.default
        let root = try TestFS.makeTempDir("extroot")
        let bigData = makeBigData(3 * 1024 * 1024 + 4321)
        try bigData.write(to: root.appendingPathComponent("big.bin"))
        try Data("Hello, MacFS!\n".utf8).write(to: root.appendingPathComponent("hello.txt"))
        try Data().write(to: root.appendingPathComponent("empty.bin"))
        try Data("root-readme".utf8).write(to: root.appendingPathComponent("README"))

        let sub = root.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: sub.appendingPathComponent("nested.txt"))
        let deep = sub.appendingPathComponent("deep/deeper")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("deep leaf content".utf8).write(to: deep.appendingPathComponent("leaf.txt"))

        // A directory with many entries to force htree (dir_index) layout.
        let bigdir = root.appendingPathComponent("bigdir")
        try fm.createDirectory(at: bigdir, withIntermediateDirectories: true)
        for i in 0..<320 {
            let name = String(format: "file%03d.txt", i)
            try Data("content of \(name)\n".utf8).write(to: bigdir.appendingPathComponent(name))
        }

        // Unicode and space containing names.
        try Data("unicode".utf8).write(to: root.appendingPathComponent("测试 文件.txt"))
        try Data("accented".utf8).write(to: root.appendingPathComponent("café.txt"))

        // Symlinks: one short (fast symlink) and one long (needs data blocks).
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-rel").path,
                                  withDestinationPath: "hello.txt")
        let longTarget = String(repeating: "abcdefghij", count: 20)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-long").path,
                                  withDestinationPath: longTarget)

        // Executable file with distinctive mode.
        let script = root.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: script.path)
        let secret = root.appendingPathComponent("secret.key")
        try Data("top".utf8).write(to: secret)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path)
        return (root, bigData)
    }

    private func fixture(type: String, blockSize: Int?) throws -> Fixture {
        let (root, bigData) = try buildTree()
        let dir = try TestFS.makeTempDir("extimg-\(type)")
        let img = try TestFS.makeExtImage(dir: dir, name: "\(type).img", type: type, sizeMB: 64,
                                          blockSize: blockSize, label: "LABEL_\(type)", rootDir: root)
        var files: [String: Data] = [:]
        for name in ["hello.txt", "big.bin", "README", "测试 文件.txt", "café.txt"] {
            files[name] = try Data(contentsOf: root.appendingPathComponent(name))
        }
        return Fixture(dir: dir, image: img, bigData: bigData, files: files)
    }

    private func openVolume(_ img: URL, readOnly: Bool = false) throws -> ExtVolume {
        return try ExtVolume(path: img.path, readOnly: readOnly)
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

    // MARK: - Tests

    @Test func probeExtFamily() throws {
        for (type, blockSize) in [("ext2", 1024), ("ext3", 1024), ("ext4", 1024), ("ext4", 4096)] {
            let f = try fixture(type: type, blockSize: blockSize)
            let dev = try FileBlockDevice(path: f.image.path, writable: false)
            defer { dev.close() }
            let probe = try #require(FilesystemProbe.probe(device: dev), "probe failed for \(type)")
            #expect(probe.kind.rawValue == type)
            #expect(probe.label == "LABEL_\(type)")
            #expect(probe.blockSize == blockSize)
            #expect(probe.canWrite, "fresh \(type) image should be writable: \(probe.readOnlyReason ?? "")")
            #expect(probe.unsupportedReason == nil)
            #expect(!(probe.uuid?.isEmpty ?? true))
            #expect(probe.details["checksumType"] != nil)
            if type == "ext4" {
                #expect(probe.features.contains("metadata_csum"))
                #expect(probe.features.contains("csum_ok"), "superblock checksum mismatch: \(probe.features)")
                #expect(probe.features.contains("extent"))
            }
            if type == "ext3" || type == "ext4" {
                #expect(probe.features.contains("has_journal"))
            }
        }
    }

    @Test func readExt4WithRootdirPopulation() throws {
        try runReadSuite(type: "ext4", blockSize: 4096)
    }

    @Test func readExt4OneKBlocks() throws {
        try runReadSuite(type: "ext4", blockSize: 1024)
    }

    @Test func readExt3() throws {
        try runReadSuite(type: "ext3", blockSize: 1024)
    }

    @Test func readExt2IndirectBlocks() throws {
        try runReadSuite(type: "ext2", blockSize: 1024)
    }

    private func runReadSuite(type: String, blockSize: Int) throws {
        let f = try fixture(type: type, blockSize: blockSize)
        let vol = try openVolume(f.image)
        defer { vol.device.close() }
        #expect(!vol.isReadOnly)
        #expect(vol.volumeName == "LABEL_\(type)")
        #expect(vol.verifyInodeChecksum(try vol.readInode(2)), "root inode checksum")

        let root = ExtVolume.rootInode
        // Root listing contains expected entries.
        let rootEntries = try listAll(vol, root)
        let rootNames = Set(rootEntries.map { $0.name })
        for expected in [".", "..", "lost+found", "big.bin", "hello.txt", "sub", "bigdir", "link-rel", "link-long", "测试 文件.txt", "café.txt"] {
            #expect(rootNames.contains(expected), "missing \(expected) in root: \(rootNames.sorted())")
        }
        #expect(rootEntries.count == rootNames.count, "duplicate names in root listing")

        // Small file content.
        let hello = try vol.lookup(dir: root, name: "hello.txt")
        #expect(hello.size == UInt64(f.files["hello.txt"]!.count))
        let helloData = try vol.read(ino: hello.ino, offset: 0, count: 1000)
        #expect(helloData == f.files["hello.txt"])

        // UTF-8 name.
        let uni = try vol.lookup(dir: root, name: "测试 文件.txt")
        #expect(try vol.read(ino: uni.ino, offset: 0, count: 100) == Data("unicode".utf8))

        // Deep nested path.
        var dirIno = root
        for component in ["sub", "deep", "deeper"] {
            dirIno = try vol.lookup(dir: dirIno, name: component).ino
        }
        let leaf = try vol.lookup(dir: dirIno, name: "leaf.txt")
        #expect(try vol.read(ino: leaf.ino, offset: 0, count: 100) == Data("deep leaf content".utf8))

        // Missing name.
        #expect(throws: (any Error).self) { try vol.lookup(dir: root, name: "no-such-file") }
        #expect(throws: (any Error).self) { try vol.lookup(dir: root, name: "hello.TXT") }

        // Big file: whole, partial and odd offsets.
        let big = try vol.lookup(dir: root, name: "big.bin")
        #expect(big.size == UInt64(f.bigData.count))
        let bigAll = try vol.read(ino: big.ino, offset: 0, count: f.bigData.count + 100)
        #expect(bigAll.count == f.bigData.count)
        #expect(bigAll == f.bigData, "big.bin content mismatch")

        for (off, len) in [(0, 1), (1, 4095), (4095, 2), (blockSize - 1, 3), (12345, 77777),
                           (f.bigData.count - 10, 100), (f.bigData.count, 10),
                           (f.bigData.count + 50, 10)] {
            let got = try vol.read(ino: big.ino, offset: UInt64(off), count: len)
            let start = min(off, f.bigData.count)
            let end = min(off + len, f.bigData.count)
            let expected = f.bigData.subdata(in: start..<end)
            #expect(got == expected, "read mismatch at offset \(off) length \(len)")
        }
        // Reading the file in 64KB chunks (like the NFS client would).
        var rebuilt = Data()
        var off: UInt64 = 0
        while off < big.size {
            let chunk = try vol.read(ino: big.ino, offset: off, count: 65536)
            rebuilt.append(chunk)
            off += UInt64(chunk.count)
        }
        #expect(rebuilt == f.bigData)

        // Empty file.
        let empty = try vol.lookup(dir: root, name: "empty.bin")
        #expect(empty.size == 0)
        #expect(try vol.read(ino: empty.ino, offset: 0, count: 10) == Data())

        // Attributes.
        let run = try vol.lookup(dir: root, name: "run.sh")
        #expect(Int(run.mode & 0o777) == 0o750)
        #expect(run.isRegular)
        #expect(run.nlink == 1)
        #expect(run.mtime.sec > 1_600_000_000)
        let secret = try vol.lookup(dir: root, name: "secret.key")
        #expect(Int(secret.mode & 0o777) == 0o600)
        let subAttr = try vol.lookup(dir: root, name: "sub")
        #expect(subAttr.isDirectory)
        #expect(subAttr.nlink >= 2)

        // Symlinks.
        let linkRel = try vol.lookup(dir: root, name: "link-rel")
        #expect(linkRel.isSymlink)
        #expect(try vol.readlink(ino: linkRel.ino) == "hello.txt")
        let linkLong = try vol.lookup(dir: root, name: "link-long")
        #expect(linkLong.isSymlink)
        #expect(try vol.readlink(ino: linkLong.ino) == String(repeating: "abcdefghij", count: 20))

        // htree directory: all 320 files, paginated with small page sizes.
        let bigdir = try vol.lookup(dir: root, name: "bigdir")
        #expect(bigdir.isDirectory)
        var seen = Set<String>()
        var cookie: UInt64 = 0
        var pages = 0
        while true {
            let (entries, eof) = try vol.readdir(ino: bigdir.ino, after: cookie, maxEntries: 7, maxBytes: 200)
            pages += 1
            if entries.isEmpty {
                #expect(eof, "empty page without eof")
                break
            }
            for e in entries {
                #expect(e.cookie > cookie, "cookie must advance")
                #expect(seen.insert(e.name).inserted, "duplicate entry \(e.name)")
            }
            cookie = entries.last!.cookie
            if eof { break }
            #expect(pages < 500)
        }
        for i in 0..<320 {
            let name = String(format: "file%03d.txt", i)
            #expect(seen.contains(name), "missing \(name)")
        }
        #expect(seen.contains("."))
        #expect(seen.contains(".."))
        #expect(seen.count == 322)

        // Lookup inside htree dir.
        for i in stride(from: 0, to: 320, by: 37) {
            let name = String(format: "file%03d.txt", i)
            let a = try vol.lookup(dir: bigdir.ino, name: name)
            #expect(try vol.read(ino: a.ino, offset: 0, count: 200) == Data("content of \(name)\n".utf8))
        }

        // statfs sanity.
        let stats = try vol.statfs()
        #expect(stats.blockSize == UInt64(blockSize))
        #expect(stats.totalBlocks == vol.sb.blocksCount)
        #expect(stats.freeBlocks < stats.totalBlocks)
        #expect(stats.freeFiles > 0)

        // Original image must remain untouched.
        #expect(try E2Tools.run("e2fsck", ["-fn", f.image.path]).status == 0)
    }

    @Test func sparseAndPunchedExtents() throws {
        guard E2Tools.available("debugfs"), E2Tools.available("mke2fs") else { return }
        let dir = try TestFS.makeTempDir("sparse")
        let root = try TestFS.makeTempDir("sparseroot")
        let bigData = makeBigData(2 * 1024 * 1024)
        try bigData.write(to: root.appendingPathComponent("data.bin"))
        let img = try TestFS.makeExtImage(dir: dir, name: "sparse.img", type: "ext4", sizeMB: 32,
                                          blockSize: 4096, rootDir: root)

        let stat = try E2Tools.run("debugfs", ["-R", "stat /data.bin", img.path])
        #expect(stat.stdout.contains("EXTENTS"), "expected extent mapped file: \(stat.stdout)")
        // Punch several separated holes to create multiple extents (and holes).
        for (start, end) in [("2", "3"), ("20", "22"), ("100", "140")] {
            let r = try E2Tools.run("debugfs", ["-w", "-R", "punch /data.bin \(start) \(end)", img.path])
            #expect(r.status == 0, "punch failed: \(r.stderr)")
        }
        let after = try E2Tools.run("debugfs", ["-R", "stat /data.bin", img.path])
        #expect(after.stdout.contains("EXTENTS"), "\(after.stdout)")

        let vol = try openVolume(img, readOnly: true)
        defer { vol.device.close() }
        let attr = try vol.lookup(dir: ExtVolume.rootInode, name: "data.bin")
        let content = try vol.read(ino: attr.ino, offset: 0, count: bigData.count)
        #expect(content.count == bigData.count)

        // Compare against debugfs's own dump for ground truth.
        let dump = try E2Tools.run("debugfs", ["-R", "dump /data.bin \(dir.path)/dumped.bin", img.path])
        #expect(dump.status == 0, "\(dump.stderr)")
        let expected = try Data(contentsOf: dir.appendingPathComponent("dumped.bin"))
        #expect(expected.count == bigData.count)
        #expect(content == expected, "reader output differs from debugfs dump")
        let hole = content.bytes(at: 100 * 4096, count: 40 * 4096)
        #expect(hole == Data(count: 40 * 4096), "punched region should be zero")
        #expect(content.bytes(at: 0, count: 4096) == bigData.bytes(at: 0, count: 4096))
        #expect(content.bytes(at: 141 * 4096, count: 4096) == bigData.bytes(at: 141 * 4096, count: 4096))
    }

    @Test func deviceErrors() throws {
        #expect(throws: (any Error).self) { _ = try ExtVolume(path: "/nonexistent/macfs.img", readOnly: true) }
        let dir = try TestFS.makeTempDir("notext")
        let bogus = dir.appendingPathComponent("bogus.img")
        try Data(count: 8192).write(to: bogus)
        let dev = try FileBlockDevice(path: bogus.path, writable: false)
        defer { dev.close() }
        #expect(FilesystemProbe.probe(device: dev) == nil)
        #expect(throws: (any Error).self) { _ = try ExtVolume(device: dev, readOnly: true) }
    }
}
