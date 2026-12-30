import Foundation
import Testing
import Darwin
@testable import MacFSCore

@Suite("ext journal recovery")
struct ExtJournalTests {

    private let jbdMagic: UInt32 = 0xC03B_3998

    // MARK: - Big-endian helpers

    private func putBE16(_ d: inout Data, _ off: Int, _ v: UInt16) {
        d[off] = UInt8((v >> 8) & 0xFF)
        d[off + 1] = UInt8(v & 0xFF)
    }

    private func putBE32(_ d: inout Data, _ off: Int, _ v: UInt32) {
        for i in 0..<4 {
            d[off + i] = UInt8((v >> UInt32((3 - i) * 8)) & 0xFF)
        }
    }

    private func putBE64(_ d: inout Data, _ off: Int, _ v: UInt64) {
        putBE32(&d, off, UInt32(v >> 32))
        putBE32(&d, off + 4, UInt32(v & 0xFFFF_FFFF))
    }

    private func getBE32(_ d: Data, _ off: Int) -> UInt32 {
        let base = d.index(d.startIndex, offsetBy: off)
        var v: UInt32 = 0
        for i in 0..<4 {
            v = (v << 8) | UInt32(d[d.index(base, offsetBy: i)])
        }
        return v
    }

    // MARK: - Volume helpers

    private func readAll(_ vol: ExtVolume, _ ino: UInt64) throws -> Data {
        let size = try vol.getattr(ino: ino).size
        var out = Data()
        var off: UInt64 = 0
        while off < size {
            let chunk = try vol.read(ino: ino, offset: off, count: 65536)
            if chunk.isEmpty { break }
            out.append(chunk)
            off += UInt64(chunk.count)
        }
        return out
    }

    private func dataBlock(_ vol: ExtVolume, _ name: String) throws -> UInt64 {
        let attr = try vol.lookup(dir: ExtVolume.rootInode, name: name)
        let inode = try vol.readInode(attr.ino)
        let mapper = ExtVolume.BlockMapper(volume: vol, inode: inode)
        guard let m = try mapper.map(lblock: 0), !m.unwritten else {
            throw SkipTest("\(name) has no data block")
        }
        return m.block
    }

    private struct JournalLayout {
        let blocks: [UInt64]   // physical block for logical journal block 0...
        let maxLen: UInt32
        let uuid: [UInt8]
    }

    private func inspectJournal(_ vol: ExtVolume, logicalCount: Int) throws -> JournalLayout {
        let jinum = vol.sb.journalInum
        guard jinum != 0 else { throw SkipTest("filesystem has no journal inode") }
        let jinode = try vol.readInode(UInt64(jinum))
        let mapper = ExtVolume.BlockMapper(volume: vol, inode: jinode)
        guard let m0 = try mapper.map(lblock: 0), !m0.unwritten else {
            throw SkipTest("journal superblock is unmapped")
        }
        let rawJSB = try vol.readBlock(m0.block)
        let maxLen = getBE32(rawJSB, 16)
        guard maxLen >= UInt32(logicalCount) else {
            throw SkipTest("journal too small (maxLen \(maxLen))")
        }
        var blocks: [UInt64] = [m0.block]
        for l in 1..<logicalCount {
            guard let m = try mapper.map(lblock: UInt64(l)), !m.unwritten else {
                throw SkipTest("journal block \(l) is unmapped")
            }
            blocks.append(m.block)
        }
        return JournalLayout(blocks: blocks, maxLen: maxLen, uuid: vol.sb.uuid)
    }

    // MARK: - Image I/O helpers

    private func readRaw(_ img: URL, offset: UInt64, length: Int) throws -> Data {
        let dev = try FileBlockDevice(path: img.path, writable: false)
        defer { dev.close() }
        return try dev.read(offset: offset, length: length)
    }

    private func readRawBlock(_ img: URL, block: UInt64, blockSize: Int) throws -> Data {
        try readRaw(img, offset: block * UInt64(blockSize), length: blockSize)
    }

    private func writeBlocks(_ img: URL, physical: [UInt64], data: [Data]) throws {
        precondition(physical.count == data.count)
        let dev = try FileBlockDevice(path: img.path, writable: true)
        defer { dev.close() }
        for (block, payload) in zip(physical, data) {
            try dev.write(offset: block * UInt64(payload.count), data: payload)
        }
    }

    private func mutateSuperblock(_ img: URL, _ body: (inout ExtSuperblock) -> Void) throws {
        let dev = try FileBlockDevice(path: img.path, writable: true)
        defer { dev.close() }
        let raw = try dev.read(offset: 1024, length: 1024)
        guard var sb = ExtSuperblock(data: raw) else { throw SkipTest("no ext superblock") }
        body(&sb)
        try dev.write(offset: 1024, data: sb.serialized())
    }

    private func markDirty(_ img: URL) throws {
        try mutateSuperblock(img) { sb in
            sb.featureIncompat |= ExtFeature.incompatRecover
            sb.state &= ~ExtFeature.systemStateClean
        }
    }

    private func checkClean(_ img: URL, _ stage: String) throws {
        guard E2Tools.available("e2fsck") else { throw SkipTest("e2fsck not available") }
        let res = try E2Tools.run("e2fsck", ["-fn", img.path])
        #expect(res.status == 0, "e2fsck failed after \(stage):\n\(res.stdout)\n\(res.stderr)")
    }

    private func expectEROFS(_ label: String, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("\(label): expected EROFS but operation succeeded")
        } catch let e as FSError {
            #expect(e.posixCode == EROFS, "\(label): expected EROFS, got \(e)")
        } catch {
            Issue.record("\(label): unexpected error \(error)")
        }
    }

    // MARK: - Journal block builders

    private struct JTag {
        var block: UInt64
        var flags: UInt16
        var checksum: UInt32 = 0
    }

    private func blockWith(_ payload: Data, blockSize: Int) -> Data {
        var d = Data(count: blockSize)
        let n = min(payload.count, blockSize)
        if n > 0 {
            d.replaceSubrange(0..<n, with: payload.prefix(n))
        }
        return d
    }

    private func journalHeader(blockSize: Int, type: UInt32, sequence: UInt32) -> Data {
        var d = Data(count: blockSize)
        putBE32(&d, 0, jbdMagic)
        putBE32(&d, 4, type)
        putBE32(&d, 8, sequence)
        return d
    }

    private func makeJSB(blockSize: Int, type: UInt32, maxLen: UInt32, first: UInt32,
                         sequence: UInt32, start: UInt32, uuid: [UInt8],
                         incompat: UInt32 = 0, compat: UInt32 = 0,
                         csumV3: Bool = false) -> Data {
        var d = Data(count: blockSize)
        putBE32(&d, 0, jbdMagic)
        putBE32(&d, 4, type)
        putBE32(&d, 12, UInt32(blockSize))
        putBE32(&d, 16, maxLen)
        putBE32(&d, 20, first)
        putBE32(&d, 24, sequence)
        putBE32(&d, 28, start)
        putBE32(&d, 32, 0)
        if type == 4 {
            putBE32(&d, 36, compat)
            putBE32(&d, 40, incompat)
            putBE32(&d, 44, 0)
            for i in 0..<16 { d[48 + i] = uuid[i] }
            putBE32(&d, 64, 1)
            if csumV3 {
                d[80] = 4
                putBE32(&d, 0xFC, 0)
                let head = d.subdata(in: 0..<1024)
                putBE32(&d, 0xFC, ExtCrc32c.compute(0xFFFF_FFFF, head))
            }
        }
        return d
    }

    private func dataChecksum(seed: UInt32, sequence: UInt32, data: Data) -> UInt32 {
        var seq = sequence.bigEndian
        var crc = seed
        withUnsafeBytes(of: &seq) { crc = ExtCrc32c.compute(crc, $0) }
        return ExtCrc32c.compute(crc, data)
    }

    private func descriptorBlock(blockSize: Int, sequence: UInt32, tags: [JTag], uuid: [UInt8],
                                 tagBytes: Int, csumV3: Bool, seed: UInt32?) -> Data {
        var d = journalHeader(blockSize: blockSize, type: 1, sequence: sequence)
        var tagp = 12
        for tag in tags {
            putBE32(&d, tagp, UInt32(tag.block & 0xFFFF_FFFF))
            if csumV3 {
                putBE32(&d, tagp + 4, UInt32(tag.flags))
                putBE32(&d, tagp + 8, UInt32((tag.block >> 32) & 0xFFFF_FFFF))
                putBE32(&d, tagp + 12, tag.checksum)
            } else {
                putBE16(&d, tagp + 4, UInt16(tag.checksum & 0xFFFF))
                putBE16(&d, tagp + 6, tag.flags)
                if tagBytes >= 12 {
                    putBE32(&d, tagp + 8, UInt32((tag.block >> 32) & 0xFFFF_FFFF))
                }
            }
            tagp += tagBytes
            if tag.flags & 0x2 == 0 {
                for i in 0..<16 { d[tagp + i] = uuid[i] }
                tagp += 16
            }
        }
        if let seed {
            let tail = blockSize - 4
            putBE32(&d, tail, 0)
            let crc = ExtCrc32c.compute(seed, d)
            putBE32(&d, tail, crc)
        }
        return d
    }

    private func revokeBlock(blockSize: Int, sequence: UInt32, revoking blocks: [UInt64],
                             wide: Bool = false, seed: UInt32? = nil) -> Data {
        var d = journalHeader(blockSize: blockSize, type: 5, sequence: sequence)
        let recordLen = wide ? 8 : 4
        for (i, b) in blocks.enumerated() {
            if wide {
                putBE64(&d, 16 + i * recordLen, b)
            } else {
                putBE32(&d, 16 + i * recordLen, UInt32(b))
            }
        }
        putBE32(&d, 12, UInt32(16 + blocks.count * recordLen))
        if let seed {
            let tail = blockSize - 4
            putBE32(&d, tail, 0)
            let crc = ExtCrc32c.compute(seed, d)
            putBE32(&d, tail, crc)
        }
        return d
    }

    private func commitBlock(blockSize: Int, sequence: UInt32, time: UInt64,
                             seed: UInt32? = nil) -> Data {
        var d = journalHeader(blockSize: blockSize, type: 2, sequence: sequence)
        putBE32(&d, 12, 0)
        putBE32(&d, 16, 0)
        putBE64(&d, 48, time)
        putBE32(&d, 56, 0)
        if let seed {
            let crc = ExtCrc32c.compute(seed, d)
            putBE32(&d, 16, crc)
        }
        return d
    }

    // MARK: - Tests

    @Test func replaysPlainJournalAndClearsRecovery() throws {
        for (jsbType, blockSize) in [(UInt32(3), 1024), (UInt32(4), 4096)] {
            try runPlainReplay(jsbType: jsbType, blockSize: blockSize)
        }
    }

    private func runPlainReplay(jsbType: UInt32, blockSize bs: Int) throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck") else { return }
        let base = try TestFS.makeTempDir("jbd-plain")
        defer { try? FileManager.default.removeItem(at: base) }
        let rootTree = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootTree, withIntermediateDirectories: true)
        let oldContent = Data("old content\n".utf8)
        // Same length as oldContent: the synthetic journal only rewrites the
        // data block, not the inode size.
        let newContent = Data("new content\n".utf8)
        try oldContent.write(to: rootTree.appendingPathComponent("hello.txt"))
        let img = try TestFS.makeExtImage(dir: base, name: "plain-\(jsbType)-\(bs).img", type: "ext3",
                                          sizeMB: 64, blockSize: bs, label: "JBD_PLAIN", rootDir: rootTree)

        var helloBlock: UInt64
        var layout: JournalLayout
        do {
            let ro = try ExtVolume(path: img.path, readOnly: true)
            defer { ro.device.close() }
            helloBlock = try dataBlock(ro, "hello.txt")
            layout = try inspectJournal(ro, logicalCount: 4)
        }
        let uuid = layout.uuid
        guard uuid.count == 16, uuid.contains(where: { $0 != 0 }) else { throw SkipTest("missing fs uuid") }

        let jsb = makeJSB(blockSize: bs, type: jsbType, maxLen: layout.maxLen, first: 1,
                          sequence: 1, start: 1, uuid: uuid)
        let desc = descriptorBlock(blockSize: bs, sequence: 1,
                                   tags: [JTag(block: helloBlock, flags: 0x8)],
                                   uuid: uuid, tagBytes: 8, csumV3: false, seed: nil)
        let data = blockWith(newContent, blockSize: bs)
        let commit = commitBlock(blockSize: bs, sequence: 1, time: 1000)
        try writeBlocks(img, physical: Array(layout.blocks[0..<4]), data: [jsb, desc, data, commit])
        try markDirty(img)

        // Probe reports the dirty volume as writable because the internal
        // journal can be replayed.
        let pdev = try FileBlockDevice(path: img.path, writable: false)
        defer { pdev.close() }
        let probe = try #require(FilesystemProbe.probe(device: pdev))
        #expect(probe.needsRecovery)
        #expect(probe.canWrite, "dirty ext3 with replayable journal should be writable: \(probe.readOnlyReason ?? "nil")")
        #expect(probe.readOnlyReason == nil)

        let vol = try ExtVolume(path: img.path, readOnly: false)
        #expect(!vol.isReadOnly)
        #expect(!vol.sb.needsRecovery)
        #expect(vol.sb.isClean)
        let hello = try vol.lookup(dir: ExtVolume.rootInode, name: "hello.txt")
        #expect(try readAll(vol, hello.ino) == newContent)

        // Journal is reset: empty and sequence advanced past the replayed tx.
        let jsbRaw = try readRawBlock(img, block: layout.blocks[0], blockSize: bs)
        #expect(getBE32(jsbRaw, 24) == 3, "journal sequence should advance to 3")
        #expect(getBE32(jsbRaw, 28) == 0, "journal start should be cleared")

        // The recovered volume accepts further writes.
        let created = try vol.create(dir: ExtVolume.rootInode, name: "after.txt", mode: 0o644,
                                     uid: 501, gid: 20, exclusive: true)
        let payload = Data("written after replay\n".utf8)
        let (n, _) = try vol.write(ino: created.ino, offset: 0, data: payload)
        #expect(n == payload.count)
        try vol.sync()
        #expect(try readAll(vol, created.ino) == payload)
        vol.device.close()

        let re = try ExtVolume(path: img.path, readOnly: true)
        defer { re.device.close() }
        let hello2 = try re.lookup(dir: ExtVolume.rootInode, name: "hello.txt")
        #expect(try readAll(re, hello2.ino) == newContent)
        let after2 = try re.lookup(dir: ExtVolume.rootInode, name: "after.txt")
        #expect(try readAll(re, after2.ino) == payload)
        try checkClean(img, "plain JBD type \(jsbType) bs \(bs)")
    }

    @Test func replaysMultipleTransactionsRevokeAndEscape() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck") else { return }
        let bs = 4096
        let base = try TestFS.makeTempDir("jbd-multi")
        defer { try? FileManager.default.removeItem(at: base) }
        let rootTree = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootTree, withIntermediateDirectories: true)
        let helloOld = Data("old content\n".utf8)
        let targetOld = Data("target old\n".utf8)
        let targetNew = Data("target new\n".utf8)
        let magicOld = Data("AAAAAAAAAAAAAAAAAAAA".utf8)
        let magicNew = Data([0xC0, 0x3B, 0x39, 0x98]) + Data("escaped payload\n".utf8)
        try helloOld.write(to: rootTree.appendingPathComponent("hello.txt"))
        try targetOld.write(to: rootTree.appendingPathComponent("target.txt"))
        try magicOld.write(to: rootTree.appendingPathComponent("magic.bin"))
        let img = try TestFS.makeExtImage(dir: base, name: "multi.img", type: "ext3",
                                          sizeMB: 64, blockSize: bs, label: "JBD_MULTI", rootDir: rootTree)

        var helloBlock: UInt64
        var targetBlock: UInt64
        var magicBlock: UInt64
        var layout: JournalLayout
        do {
            let ro = try ExtVolume(path: img.path, readOnly: true)
            defer { ro.device.close() }
            helloBlock = try dataBlock(ro, "hello.txt")
            targetBlock = try dataBlock(ro, "target.txt")
            magicBlock = try dataBlock(ro, "magic.bin")
            layout = try inspectJournal(ro, logicalCount: 10)
        }
        let uuid = layout.uuid

        // Tx 5: rewrite hello.txt (later revoked) and target.txt.
        let jsb = makeJSB(blockSize: bs, type: 4, maxLen: layout.maxLen, first: 1,
                          sequence: 5, start: 1, uuid: uuid)
        let desc5 = descriptorBlock(blockSize: bs, sequence: 5,
                                    tags: [JTag(block: helloBlock, flags: 0x0),
                                           JTag(block: targetBlock, flags: 0xA)],
                                    uuid: uuid, tagBytes: 8, csumV3: false, seed: nil)
        let dataHello = blockWith(Data("tx5 revoked write\n".utf8), blockSize: bs)
        let dataTarget = blockWith(targetNew, blockSize: bs)
        let commit5 = commitBlock(blockSize: bs, sequence: 5, time: 100)

        // Tx 6: revoke the write to hello.txt.
        let revoke6 = revokeBlock(blockSize: bs, sequence: 6, revoking: [helloBlock])
        let commit6 = commitBlock(blockSize: bs, sequence: 6, time: 200)

        // Tx 7: rewrite magic.bin whose block starts with the JBD magic, so it
        // is stored zeroed with the ESCAPE flag set.
        let desc7 = descriptorBlock(blockSize: bs, sequence: 7,
                                    tags: [JTag(block: magicBlock, flags: 0x9)],
                                    uuid: uuid, tagBytes: 8, csumV3: false, seed: nil)
        var dataMagic = blockWith(magicNew, blockSize: bs)
        putBE32(&dataMagic, 0, 0)
        let commit7 = commitBlock(blockSize: bs, sequence: 7, time: 300)

        let log = [jsb, desc5, dataHello, dataTarget, commit5, revoke6, commit6,
                   desc7, dataMagic, commit7]
        try writeBlocks(img, physical: Array(layout.blocks[0..<log.count]), data: log)
        try markDirty(img)

        let vol = try ExtVolume(path: img.path, readOnly: false)
        #expect(!vol.isReadOnly)
        #expect(!vol.sb.needsRecovery)
        #expect(vol.sb.isClean)

        let root = ExtVolume.rootInode
        let hello = try vol.lookup(dir: root, name: "hello.txt")
        #expect(try readAll(vol, hello.ino) == helloOld, "tx revoked by tx 6 must not be replayed")
        let target = try vol.lookup(dir: root, name: "target.txt")
        #expect(try readAll(vol, target.ino) == targetNew)
        let magic = try vol.lookup(dir: root, name: "magic.bin")
        #expect(try readAll(vol, magic.ino) == magicNew, "ESCAPE block should restore the leading magic")

        let jsbRaw = try readRawBlock(img, block: layout.blocks[0], blockSize: bs)
        #expect(getBE32(jsbRaw, 24) == 9, "journal sequence should advance past tx 7")
        #expect(getBE32(jsbRaw, 28) == 0)

        let created = try vol.create(dir: root, name: "post.txt", mode: 0o644, uid: 501, gid: 20, exclusive: true)
        let payload = Data("post replay\n".utf8)
        _ = try vol.write(ino: created.ino, offset: 0, data: payload)
        try vol.sync()
        #expect(try readAll(vol, created.ino) == payload)
        vol.device.close()

        let re = try ExtVolume(path: img.path, readOnly: true)
        defer { re.device.close() }
        let targetRe = try re.lookup(dir: root, name: "target.txt")
        #expect(try readAll(re, targetRe.ino) == targetNew)
        let magicRe = try re.lookup(dir: root, name: "magic.bin")
        #expect(try readAll(re, magicRe.ino) == magicNew)
        try checkClean(img, "multi-tx revoke/escape")
    }

    private func makeCsumFixture(base: URL, old: Data, fresh: Data) throws
        -> (img: URL, bs: Int, helloBlock: UInt64, layout: JournalLayout, seed: UInt32) {
        let bs = 4096
        let rootTree = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootTree, withIntermediateDirectories: true)
        try old.write(to: rootTree.appendingPathComponent("hello.txt"))
        let img = try TestFS.makeExtImage(dir: base, name: "csum3.img", type: "ext4",
                                          sizeMB: 64, blockSize: bs, label: "JBD_CSUM3", rootDir: rootTree)
        let ro = try ExtVolume(path: img.path, readOnly: true)
        defer { ro.device.close() }
        guard ro.csumEnabled else { throw SkipTest("ext4 image lacks metadata_csum") }
        let helloBlock = try dataBlock(ro, "hello.txt")
        let layout = try inspectJournal(ro, logicalCount: 4)
        guard layout.uuid.count == 16, layout.uuid.contains(where: { $0 != 0 }) else {
            throw SkipTest("missing fs uuid")
        }
        let seed = ExtCrc32c.compute(0xFFFF_FFFF, Data(layout.uuid))
        return (img, bs, helloBlock, layout, seed)
    }

    @Test func replaysExt4CsumV3Journal() throws {
        guard E2Tools.available("mke2fs"), E2Tools.available("e2fsck") else { return }
        let base = try TestFS.makeTempDir("jbd-csum3")
        defer { try? FileManager.default.removeItem(at: base) }
        let old = Data("old content\n".utf8)
        // Same length as old: only the data block is replayed, not inode.size.
        let fresh = Data("replayed v3\n".utf8)
        let f = try makeCsumFixture(base: base, old: old, fresh: fresh)
        let bs = f.bs
        let uuid = f.layout.uuid
        let seed = f.seed

        let data = blockWith(fresh, blockSize: bs)
        let tagCsum = dataChecksum(seed: seed, sequence: 1, data: data)
        let desc = descriptorBlock(blockSize: bs, sequence: 1,
                                   tags: [JTag(block: f.helloBlock, flags: 0xA, checksum: tagCsum)],
                                   uuid: uuid, tagBytes: 16, csumV3: true, seed: seed)
        let commit = commitBlock(blockSize: bs, sequence: 1, time: 500, seed: seed)
        let jsb = makeJSB(blockSize: bs, type: 4, maxLen: f.layout.maxLen, first: 1,
                          sequence: 1, start: 1, uuid: uuid, incompat: 0x12, csumV3: true)
        try writeBlocks(f.img, physical: Array(f.layout.blocks[0..<4]), data: [jsb, desc, data, commit])
        try markDirty(f.img)

        let pdev = try FileBlockDevice(path: f.img.path, writable: false)
        defer { pdev.close() }
        let probe = try #require(FilesystemProbe.probe(device: pdev))
        #expect(probe.needsRecovery)
        #expect(probe.canWrite, "csum v3 journal should be replayable: \(probe.readOnlyReason ?? "nil")")

        let vol = try ExtVolume(path: f.img.path, readOnly: false)
        #expect(!vol.isReadOnly)
        #expect(!vol.sb.needsRecovery)
        #expect(vol.sb.isClean)
        let hello = try vol.lookup(dir: ExtVolume.rootInode, name: "hello.txt")
        #expect(try readAll(vol, hello.ino) == fresh)

        let jsbRaw = try readRawBlock(f.img, block: f.layout.blocks[0], blockSize: bs)
        #expect(getBE32(jsbRaw, 24) == 3)
        #expect(getBE32(jsbRaw, 28) == 0)
        // The rewritten journal superblock carries a valid checksum.
        var head = jsbRaw.subdata(in: 0..<1024)
        let stored = getBE32(jsbRaw, 0xFC)
        putBE32(&head, 0xFC, 0)
        #expect(ExtCrc32c.compute(0xFFFF_FFFF, head) == stored)

        let created = try vol.create(dir: ExtVolume.rootInode, name: "post.txt", mode: 0o644,
                                     uid: 501, gid: 20, exclusive: true)
        let payload = Data("post replay write\n".utf8)
        _ = try vol.write(ino: created.ino, offset: 0, data: payload)
        try vol.sync()
        vol.device.close()

        let re = try ExtVolume(path: f.img.path, readOnly: true)
        defer { re.device.close() }
        let helloRe = try re.lookup(dir: ExtVolume.rootInode, name: "hello.txt")
        #expect(try readAll(re, helloRe.ino) == fresh)
        try checkClean(f.img, "csum v3 replayed")
    }

    @Test func rejectsCorruptChecksummedJournal() throws {
        guard E2Tools.available("mke2fs") else { return }
        let base = try TestFS.makeTempDir("jbd-corrupt")
        defer { try? FileManager.default.removeItem(at: base) }
        let old = Data("old content\n".utf8)
        let fresh = Data("corrupt v3\n".utf8)
        let f = try makeCsumFixture(base: base, old: old, fresh: fresh)
        let bs = f.bs
        let uuid = f.layout.uuid
        let seed = f.seed
        let data = blockWith(fresh, blockSize: bs)

        for kind in ["dataTag", "descriptor", "commit"] {
            let goodTag = dataChecksum(seed: seed, sequence: 1, data: data)
            var tag = JTag(block: f.helloBlock, flags: 0xA, checksum: goodTag)
            if kind == "dataTag" { tag.checksum = goodTag ^ 0x1 }
            var desc = descriptorBlock(blockSize: bs, sequence: 1, tags: [tag], uuid: uuid,
                                       tagBytes: 16, csumV3: true, seed: seed)
            var commit = commitBlock(blockSize: bs, sequence: 1, time: 500, seed: seed)
            if kind == "descriptor" {
                let tail = bs - 4
                putBE32(&desc, tail, getBE32(desc, tail) ^ 0x1)
            }
            if kind == "commit" {
                putBE32(&commit, 16, getBE32(commit, 16) ^ 0x1)
            }
            let jsb = makeJSB(blockSize: bs, type: 4, maxLen: f.layout.maxLen, first: 1,
                              sequence: 1, start: 1, uuid: uuid, incompat: 0x12, csumV3: true)
            try writeBlocks(f.img, physical: Array(f.layout.blocks[0..<4]),
                            data: [jsb, desc, data, commit])
            try markDirty(f.img)

            let before = try readRawBlock(f.img, block: f.helloBlock, blockSize: bs)
            expectEROFS("corrupt \(kind)") {
                _ = try ExtVolume(path: f.img.path, readOnly: false)
            }
            let after = try readRawBlock(f.img, block: f.helloBlock, blockSize: bs)
            #expect(after == before, "corrupt \(kind): target block was modified")

            let jsbRaw = try readRawBlock(f.img, block: f.layout.blocks[0], blockSize: bs)
            #expect(getBE32(jsbRaw, 24) == 1 && getBE32(jsbRaw, 28) == 1,
                    "corrupt \(kind): journal was reset despite failure")
            let sbRaw = try readRaw(f.img, offset: 1024, length: 1024)
            let sb = try #require(ExtSuperblock(data: sbRaw))
            #expect(sb.needsRecovery, "corrupt \(kind): needs_recovery was cleared despite failure")
            #expect(!sb.isClean, "corrupt \(kind): superblock was marked clean despite failure")

            // The probe still allows a read-write attempt; the mount itself
            // falls back to read-only.
            let pdev = try FileBlockDevice(path: f.img.path, writable: false)
            let probe = try #require(FilesystemProbe.probe(device: pdev))
            pdev.close()
            #expect(probe.canWrite, "corrupt \(kind): probe should not preemptively refuse")
        }

        let ro = try ExtVolume(path: f.img.path, readOnly: true)
        defer { ro.device.close() }
        #expect(ro.isReadOnly)
        let hello = try ro.lookup(dir: ExtVolume.rootInode, name: "hello.txt")
        #expect(try readAll(ro, hello.ino) == old, "failed recovery must leave data intact for RO mount")
    }

    @Test func probeRestrictsUnreplayableDirtyJournals() throws {
        guard E2Tools.available("mke2fs") else { return }
        let base = try TestFS.makeTempDir("jbd-probe")
        defer { try? FileManager.default.removeItem(at: base) }

        // fast_commit dirty ext4 cannot be replayed by MacFS.
        let fcImg = try TestFS.makeExtImage(dir: base, name: "fastcommit.img", type: "ext4",
                                            sizeMB: 32, blockSize: 4096, label: "FC")
        try mutateSuperblock(fcImg) { sb in
            sb.featureCompat |= ExtFeature.compatFastCommit
            sb.featureIncompat |= ExtFeature.incompatRecover
            sb.state &= ~ExtFeature.systemStateClean
        }
        let fcDev = try FileBlockDevice(path: fcImg.path, writable: false)
        let fcProbe = try #require(FilesystemProbe.probe(device: fcDev))
        fcDev.close()
        #expect(fcProbe.needsRecovery)
        #expect(!fcProbe.canWrite)
        #expect(fcProbe.readOnlyReason?.contains("fast_commit") == true,
                "unexpected reason: \(fcProbe.readOnlyReason ?? "nil")")

        // Dirty volume without a journal has nothing to replay.
        let noJImg = try TestFS.makeExtImage(dir: base, name: "nojournal.img", type: "ext3",
                                             sizeMB: 32, blockSize: 4096, label: "NOJ")
        try mutateSuperblock(noJImg) { sb in
            sb.featureCompat &= ~ExtFeature.compatHasJournal
            sb.featureIncompat |= ExtFeature.incompatRecover
            sb.state &= ~ExtFeature.systemStateClean
        }
        let noJDev = try FileBlockDevice(path: noJImg.path, writable: false)
        let noJProbe = try #require(FilesystemProbe.probe(device: noJDev))
        noJDev.close()
        #expect(noJProbe.needsRecovery)
        #expect(!noJProbe.canWrite)
        #expect(noJProbe.unsupportedReason == nil)
        #expect(noJProbe.readOnlyReason?.contains("internal journal") == true,
                "unexpected reason: \(noJProbe.readOnlyReason ?? "nil")")

        // A dirty ext3 with an internal journal is mounted read-write after replay.
        let okImg = try TestFS.makeExtImage(dir: base, name: "ok.img", type: "ext3",
                                            sizeMB: 32, blockSize: 4096, label: "OK")
        try markDirty(okImg)
        let okDev = try FileBlockDevice(path: okImg.path, writable: false)
        let okProbe = try #require(FilesystemProbe.probe(device: okDev))
        okDev.close()
        #expect(okProbe.needsRecovery)
        #expect(okProbe.canWrite, "dirty ext3 with internal journal should be writable: \(okProbe.readOnlyReason ?? "nil")")
        #expect(okProbe.readOnlyReason == nil)
    }
}
