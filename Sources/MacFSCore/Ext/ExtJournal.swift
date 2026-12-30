import Foundation
import Darwin

/// JBD/JBD2 journal recovery for ext3/ext4 volumes.
///
/// MacFS writes filesystem metadata directly instead of running a live
/// journal, so before a read-write mount it replays any committed
/// transactions left in an internal journal (the same recovery the Linux
/// kernel performs) and clears `needs_recovery`. Anything the replayer does
/// not understand fails with `EROFS` so the helper falls back to a read-only
/// mount instead of risking corruption.

private let jbd2Magic: UInt32 = 0xC03B_3998
private let jbd2DescriptorBlock: UInt32 = 1
private let jbd2CommitBlock: UInt32 = 2
private let jbd2SuperblockV1: UInt32 = 3
private let jbd2SuperblockV2: UInt32 = 4
private let jbd2RevokeBlock: UInt32 = 5

private let jbd2FlagEscape: UInt32 = 1
private let jbd2FlagSameUUID: UInt32 = 2
private let jbd2FlagLastTag: UInt32 = 8

private let jbd2CompatChecksum: UInt32 = 0x1
private let jbd2IncompatCsumV2: UInt32 = 0x8
private let jbd2IncompatCsumV3: UInt32 = 0x10
private let jbd2IncompatFastCommit: UInt32 = 0x20
private let jbd2Incompat64Bit: UInt32 = 0x2
private let jbd2KnownIncompat: UInt32 = 0x3F
private let jbd2ChecksumTypeCRC32C: UInt8 = 4
private let jbd2SuperblockSize = 1024

private func jbdFail(_ reason: String) -> FSError {
    return FSError(EROFS, "journal recovery failed: \(reason)")
}

// MARK: - Big-endian helpers

private func be16(_ d: Data, _ offset: Int) -> UInt16 {
    let base = d.index(d.startIndex, offsetBy: offset)
    return (UInt16(d[base]) << 8) | UInt16(d[d.index(base, offsetBy: 1)])
}

private func be32(_ d: Data, _ offset: Int) -> UInt32 {
    let base = d.index(d.startIndex, offsetBy: offset)
    var v: UInt32 = 0
    for i in 0..<4 {
        v |= UInt32(d[d.index(base, offsetBy: i)]) << UInt32((3 - i) * 8)
    }
    return v
}

private func be64(_ d: Data, _ offset: Int) -> UInt64 {
    let hi = UInt64(be32(d, offset))
    let lo = UInt64(be32(d, offset + 4))
    return (hi << 32) | lo
}

private func putBE32(_ d: inout Data, _ offset: Int, _ value: UInt32) {
    let base = d.index(d.startIndex, offsetBy: offset)
    for i in 0..<4 {
        d[d.index(base, offsetBy: i)] = UInt8((value >> UInt32((3 - i) * 8)) & 0xFF)
    }
}

/// CRC32 (big-endian / MSB-first, polynomial 0x04C11DB7) used by the legacy
/// JBD2_FEATURE_COMPAT_CHECKSUM journal feature.
private enum JbdCrc32BE {
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        let poly: UInt32 = 0x04C1_1DB7
        for i in 0..<256 {
            var crc = UInt32(i) << 24
            for _ in 0..<8 {
                if crc & 0x8000_0000 != 0 {
                    crc = (crc << 1) ^ poly
                } else {
                    crc <<= 1
                }
            }
            t[i] = crc
        }
        return t
    }()

    static func compute(_ seed: UInt32, _ data: Data) -> UInt32 {
        var crc = seed
        data.withUnsafeBytes { buf in
            for b in buf {
                crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(b)) & 0xFF]
            }
        }
        return crc
    }
}

private func tidGT(_ a: UInt32, _ b: UInt32) -> Bool {
    return Int32(bitPattern: a &- b) > 0
}

private func tidGEQ(_ a: UInt32, _ b: UInt32) -> Bool {
    return Int32(bitPattern: a &- b) >= 0
}

// MARK: - Journal superblock

private struct JournalSuperblock {
    let blockType: UInt32
    let blockSize: Int
    let maxLen: UInt32
    let first: UInt32
    let sequence: UInt32
    let start: UInt32
    let errno: UInt32
    let featureCompat: UInt32
    let featureIncompat: UInt32
    let featureRoCompat: UInt32
    let uuid: [UInt8]
    let nrUsers: UInt32
    let checksumType: UInt8
    let checksum: UInt32

    var hasCsumV2: Bool { featureIncompat & jbd2IncompatCsumV2 != 0 }
    var hasCsumV3: Bool { featureIncompat & jbd2IncompatCsumV3 != 0 }
    var hasCsum: Bool { hasCsumV2 || hasCsumV3 }
    var has64Bit: Bool { featureIncompat & jbd2Incompat64Bit != 0 }
    var hasCompatChecksum: Bool { featureCompat & jbd2CompatChecksum != 0 }
    var csumSeed: UInt32 { ExtCrc32c.compute(0xFFFF_FFFF, Data(uuid)) }

    static func parse(_ rawBlock: Data, expectedBlockSize: Int) throws -> JournalSuperblock {
        guard expectedBlockSize >= jbd2SuperblockSize, rawBlock.count >= expectedBlockSize else {
            throw jbdFail("journal block is too small")
        }
        guard be32(rawBlock, 0) == jbd2Magic else {
            throw jbdFail("bad journal superblock magic")
        }
        let type = be32(rawBlock, 4)
        guard type == jbd2SuperblockV1 || type == jbd2SuperblockV2 else {
            throw jbdFail("unsupported journal superblock type \(type)")
        }
        let bs = Int(be32(rawBlock, 12))
        let maxLen = be32(rawBlock, 16)
        let first = be32(rawBlock, 20)
        let sequence = be32(rawBlock, 24)
        let start = be32(rawBlock, 28)
        let errno = be32(rawBlock, 32)
        guard bs == expectedBlockSize else {
            throw jbdFail("journal block size \(bs) does not match filesystem block size \(expectedBlockSize)")
        }

        var compat: UInt32 = 0
        var incompat: UInt32 = 0
        var roCompat: UInt32 = 0
        var uuid = [UInt8](repeating: 0, count: 16)
        var nrUsers: UInt32 = 0
        var checksumType: UInt8 = 0
        var checksum: UInt32 = 0

        if type == jbd2SuperblockV2 {
            compat = be32(rawBlock, 36)
            incompat = be32(rawBlock, 40)
            roCompat = be32(rawBlock, 44)
            uuid = [UInt8](rawBlock.bytes(at: 48, count: 16))
            nrUsers = be32(rawBlock, 64)
            checksumType = rawBlock.u8(at: 80)
            checksum = be32(rawBlock, 0xFC)

            guard incompat & ~jbd2KnownIncompat == 0 else {
                throw jbdFail("unsupported journal incompat features 0x\(String(incompat & ~jbd2KnownIncompat, radix: 16))")
            }
            guard incompat & jbd2IncompatFastCommit == 0 else {
                throw jbdFail("fast_commit journal recovery is not supported")
            }
            guard roCompat == 0 else {
                throw jbdFail("unsupported journal ro_compat features 0x\(String(roCompat, radix: 16))")
            }
            let csumV2 = incompat & jbd2IncompatCsumV2 != 0
            let csumV3 = incompat & jbd2IncompatCsumV3 != 0
            guard !(csumV2 && csumV3) else {
                throw jbdFail("conflicting journal checksum features")
            }
            guard !((csumV2 || csumV3) && compat & jbd2CompatChecksum != 0) else {
                throw jbdFail("conflicting journal checksum features")
            }
            guard nrUsers <= 1 else {
                throw jbdFail("journal is shared by multiple filesystems")
            }
            if csumV2 || csumV3 {
                guard checksumType == jbd2ChecksumTypeCRC32C else {
                    throw jbdFail("unsupported journal checksum type \(checksumType)")
                }
                var copy = Data(rawBlock.bytes(at: 0, count: jbd2SuperblockSize))
                putBE32(&copy, 0xFC, 0)
                let calc = ExtCrc32c.compute(0xFFFF_FFFF, copy)
                guard calc == checksum else {
                    throw jbdFail("journal superblock checksum mismatch")
                }
            }
        }

        return JournalSuperblock(blockType: type, blockSize: bs, maxLen: maxLen,
                                 first: first, sequence: sequence, start: start,
                                 errno: errno, featureCompat: compat,
                                 featureIncompat: incompat, featureRoCompat: roCompat,
                                 uuid: uuid, nrUsers: nrUsers,
                                 checksumType: checksumType, checksum: checksum)
    }
}

// MARK: - Recovery passes

private struct JournalScanResult {
    let endTransaction: UInt32
    let failedCommit: UInt32?
}

private final class JournalReplayer {
    let volume: ExtVolume
    let jsb: JournalSuperblock
    let mapper: ExtVolume.BlockMapper
    let blockSize: Int
    let tagBytes: Int
    let csumSeed: UInt32
    let first: UInt32
    let maxLen: UInt32
    let logBlockCount: UInt32
    let totalBlocks: UInt64
    var revokes: [UInt64: UInt32] = [:]

    init(volume: ExtVolume, jsb: JournalSuperblock, mapper: ExtVolume.BlockMapper) {
        self.volume = volume
        self.jsb = jsb
        self.mapper = mapper
        self.blockSize = volume.blockSize
        self.csumSeed = jsb.csumSeed
        self.first = jsb.first
        self.maxLen = jsb.maxLen
        self.logBlockCount = jsb.maxLen - jsb.first
        self.totalBlocks = volume.totalBlocks
        if jsb.hasCsumV3 {
            self.tagBytes = 16
        } else {
            var sz = 12
            if jsb.hasCsumV2 { sz += 2 }
            self.tagBytes = jsb.has64Bit ? sz : sz - 4
        }
    }

    // MARK: Log block I/O

    func readLogBlock(_ logical: UInt32) throws -> Data {
        guard logical < maxLen else {
            throw jbdFail("journal block \(logical) is out of range")
        }
        let mapped: (block: UInt64, unwritten: Bool)?
        do {
            mapped = try mapper.map(lblock: UInt64(logical))
        } catch {
            throw jbdFail("cannot map journal block \(logical): \(error)")
        }
        guard let m = mapped, !m.unwritten else {
            throw jbdFail("journal block \(logical) is not mapped")
        }
        guard m.block < totalBlocks else {
            throw jbdFail("journal block \(logical) maps outside the filesystem")
        }
        do {
            return try volume.readBlock(m.block)
        } catch {
            throw jbdFail("cannot read journal block \(logical): \(error)")
        }
    }

    /// Advances a log block number inside `[first, maxLen)` with wraparound.
    func advance(_ block: UInt32, by count: Int) -> UInt32 {
        let v = UInt64(block) + UInt64(count)
        let len = UInt64(logBlockCount)
        let f = UInt64(first)
        return UInt32(f + (v - f) % len)
    }

    func header(_ block: Data) -> (type: UInt32, sequence: UInt32)? {
        guard block.count >= 12, be32(block, 0) == jbd2Magic else { return nil }
        return (be32(block, 4), be32(block, 8))
    }

    // MARK: Checksums and tags

    func verifyBlockChecksum(_ block: Data) -> Bool {
        guard jsb.hasCsum else { return true }
        let tail = blockSize - 4
        guard block.count >= blockSize, tail >= 12 else { return false }
        let provided = be32(block, tail)
        var copy = Data(block)
        putBE32(&copy, tail, 0)
        return ExtCrc32c.compute(csumSeed, copy) == provided
    }

    func verifyCommitChecksum(_ block: Data) -> Bool {
        guard jsb.hasCsum else { return true }
        guard block.count >= blockSize else { return false }
        let provided = be32(block, 16)
        var copy = Data(block)
        putBE32(&copy, 16, 0)
        return ExtCrc32c.compute(csumSeed, copy) == provided
    }

    func verifyDataChecksum(_ desc: Data, tagOffset: Int, data: Data, sequence: UInt32) -> Bool {
        guard jsb.hasCsum else { return true }
        var seqBE = sequence.bigEndian
        var crc = csumSeed
        withUnsafeBytes(of: &seqBE) { crc = ExtCrc32c.compute(crc, $0) }
        crc = ExtCrc32c.compute(crc, data)
        if jsb.hasCsumV3 {
            return be32(desc, tagOffset + 12) == crc
        }
        return be16(desc, tagOffset + 4) == UInt16(crc & 0xFFFF)
    }

    func countTags(_ block: Data) -> Int {
        let limit = blockSize - (jsb.hasCsum ? 4 : 0)
        var tagp = 12
        var nr = 0
        while tagp + tagBytes <= limit {
            nr += 1
            let flags = UInt32(be16(block, tagp + 6))
            tagp += tagBytes
            if flags & jbd2FlagSameUUID == 0 { tagp += 16 }
            if flags & jbd2FlagLastTag != 0 { break }
        }
        return nr
    }

    func readTagBlock(_ desc: Data, tagOffset: Int) -> UInt64 {
        let lo = UInt64(be32(desc, tagOffset))
        guard jsb.has64Bit else { return lo }
        let hi = UInt64(be32(desc, tagOffset + 8))
        return (hi << 32) | lo
    }

    func isRevoked(_ blocknr: UInt64, sequence: UInt32) -> Bool {
        guard let record = revokes[blocknr] else { return false }
        // A revoke in transaction R cancels writes from transactions <= R.
        return !tidGT(sequence, record)
    }

    func validateRevokeBlock(_ block: Data) throws {
        guard block.count >= 16 else { throw jbdFail("short journal revoke block") }
        let rcount = be32(block, 12)
        let csumSize: UInt32 = jsb.hasCsum ? 4 : 0
        guard rcount <= UInt32(blockSize) - csumSize else {
            throw jbdFail("invalid journal revoke block size")
        }
    }

    func recordRevokes(_ block: Data, sequence: UInt32) throws {
        try validateRevokeBlock(block)
        let rcount = Int(be32(block, 12))
        let recordLen = jsb.has64Bit ? 8 : 4
        var offset = 16
        while offset + recordLen <= rcount {
            let blocknr: UInt64
            if recordLen == 8 {
                blocknr = be64(block, offset)
            } else {
                blocknr = UInt64(be32(block, offset))
            }
            offset += recordLen
            if let existing = revokes[blocknr] {
                if tidGT(sequence, existing) { revokes[blocknr] = sequence }
            } else {
                revokes[blocknr] = sequence
            }
        }
    }

    // MARK: Pass 1: scan

    func scanPass() throws -> JournalScanResult {
        var nextCommit = jsb.sequence
        var nextLog = jsb.start
        var endTransaction: UInt32 = 0
        var failedCommit: UInt32?
        var lastCommitTime: UInt64 = 0
        var needCheckCommitTime = false
        var crc32Sum: UInt32 = 0xFFFF_FFFF
        let maxSteps = Int(logBlockCount) * 4 + 1024
        var steps = 0

        scanLoop: while true {
            steps += 1
            if steps > maxSteps { throw jbdFail("journal scan did not terminate") }
            let current = nextLog
            let block = try readLogBlock(current)
            nextLog = advance(nextLog, by: 1)
            guard let hdr = header(block), hdr.sequence == nextCommit else { break scanLoop }

            switch hdr.type {
            case jbd2DescriptorBlock:
                if jsb.hasCsum && !verifyBlockChecksum(block) {
                    needCheckCommitTime = true
                }
                if jsb.hasCompatChecksum && endTransaction == 0 {
                    let n = countTags(block)
                    guard n < Int(logBlockCount) else { throw jbdFail("too many tags in descriptor block") }
                    crc32Sum = JbdCrc32BE.compute(crc32Sum, block)
                    for _ in 0..<n {
                        let dataBlock = try readLogBlock(nextLog)
                        nextLog = advance(nextLog, by: 1)
                        crc32Sum = JbdCrc32BE.compute(crc32Sum, dataBlock)
                    }
                } else {
                    let n = countTags(block)
                    guard n < Int(logBlockCount) else { throw jbdFail("too many tags in descriptor block") }
                    nextLog = advance(nextLog, by: n)
                }

            case jbd2CommitBlock:
                let commitTime = be64(block, 48)
                if needCheckCommitTime {
                    if commitTime >= lastCommitTime {
                        throw jbdFail("journal metadata checksum verification failed")
                    }
                    break scanLoop
                }
                if jsb.hasCompatChecksum {
                    let found = be32(block, 16)
                    let hType = block.u8(at: 12)
                    let hSize = block.u8(at: 13)
                    let valid = (crc32Sum == found && hType == 1 && hSize == 4) ||
                                (hType == 0 && hSize == 0 && found == 0)
                    if !valid {
                        if commitTime < lastCommitTime { break scanLoop }
                        endTransaction = nextCommit
                        failedCommit = nextCommit
                        break scanLoop
                    }
                    crc32Sum = 0xFFFF_FFFF
                } else if jsb.hasCsum {
                    if !verifyCommitChecksum(block) {
                        if commitTime < lastCommitTime { break scanLoop }
                        endTransaction = nextCommit
                        failedCommit = nextCommit
                        break scanLoop
                    }
                }
                lastCommitTime = commitTime
                nextCommit = nextCommit &+ 1

            case jbd2RevokeBlock:
                if jsb.hasCsum && !verifyBlockChecksum(block) {
                    needCheckCommitTime = true
                }
                try validateRevokeBlock(block)

            default:
                break scanLoop
            }
        }
        if endTransaction == 0 { endTransaction = nextCommit }
        return JournalScanResult(endTransaction: endTransaction, failedCommit: failedCommit)
    }

    // MARK: Pass 2: revoke

    func revokePass(endTransaction: UInt32) throws {
        var nextCommit = jsb.sequence
        var nextLog = jsb.start
        let maxSteps = Int(logBlockCount) * 4 + 1024
        var steps = 0
        while true {
            if tidGEQ(nextCommit, endTransaction) { break }
            steps += 1
            if steps > maxSteps { throw jbdFail("journal revoke pass did not terminate") }
            let current = nextLog
            let block = try readLogBlock(current)
            nextLog = advance(nextLog, by: 1)
            guard let hdr = header(block), hdr.sequence == nextCommit else {
                throw jbdFail("journal changed during revoke pass")
            }
            switch hdr.type {
            case jbd2DescriptorBlock:
                guard verifyBlockChecksum(block) else {
                    throw jbdFail("invalid descriptor block checksum")
                }
                let n = countTags(block)
                guard n < Int(logBlockCount) else { throw jbdFail("too many tags in descriptor block") }
                nextLog = advance(nextLog, by: n)
            case jbd2RevokeBlock:
                guard verifyBlockChecksum(block) else {
                    throw jbdFail("invalid revoke block checksum")
                }
                try recordRevokes(block, sequence: nextCommit)
            case jbd2CommitBlock:
                nextCommit = nextCommit &+ 1
            default:
                throw jbdFail("unexpected journal block type \(hdr.type)")
            }
        }
        guard nextCommit == endTransaction else {
            throw jbdFail("revoke pass ended at transaction \(nextCommit), expected \(endTransaction)")
        }
    }

    // MARK: Pass 3: replay

    func replayPass(endTransaction: UInt32) throws {
        var nextCommit = jsb.sequence
        var nextLog = jsb.start
        let maxSteps = Int(logBlockCount) * 4 + 1024
        var steps = 0
        while true {
            if tidGEQ(nextCommit, endTransaction) { break }
            steps += 1
            if steps > maxSteps { throw jbdFail("journal replay did not terminate") }
            let current = nextLog
            let block = try readLogBlock(current)
            nextLog = advance(nextLog, by: 1)
            guard let hdr = header(block), hdr.sequence == nextCommit else {
                throw jbdFail("journal changed during replay")
            }
            switch hdr.type {
            case jbd2DescriptorBlock:
                guard verifyBlockChecksum(block) else {
                    throw jbdFail("invalid descriptor block checksum")
                }
                try replayDescriptor(block, sequence: nextCommit, nextLog: &nextLog)
            case jbd2RevokeBlock:
                guard verifyBlockChecksum(block) else {
                    throw jbdFail("invalid revoke block checksum")
                }
                try validateRevokeBlock(block)
            case jbd2CommitBlock:
                guard verifyCommitChecksum(block) else {
                    throw jbdFail("invalid commit block checksum")
                }
                nextCommit = nextCommit &+ 1
            default:
                throw jbdFail("unexpected journal block type \(hdr.type)")
            }
        }
        guard nextCommit == endTransaction else {
            throw jbdFail("replay ended at transaction \(nextCommit), expected \(endTransaction)")
        }
    }

    private func replayDescriptor(_ desc: Data, sequence: UInt32, nextLog: inout UInt32) throws {
        let declared = countTags(desc)
        guard declared < Int(logBlockCount) else { throw jbdFail("too many tags in descriptor block") }
        let limit = blockSize - (jsb.hasCsum ? 4 : 0)
        var tagp = 12
        var consumed = 0
        while tagp + tagBytes <= limit {
            consumed += 1
            let flags = UInt32(be16(desc, tagp + 6))
            let blocknr = readTagBlock(desc, tagOffset: tagp)
            let ioBlock = nextLog
            nextLog = advance(nextLog, by: 1)
            let data = try readLogBlock(ioBlock)
            if !isRevoked(blocknr, sequence: sequence) {
                guard verifyDataChecksum(desc, tagOffset: tagp, data: data, sequence: sequence) else {
                    throw jbdFail("data block checksum mismatch for block \(blocknr)")
                }
                guard blocknr < totalBlocks else {
                    throw jbdFail("journal target block \(blocknr) is out of range")
                }
                var out = data
                if flags & jbd2FlagEscape != 0 {
                    putBE32(&out, 0, jbd2Magic)
                }
                do {
                    try volume.device.write(offset: blocknr * UInt64(blockSize), data: out)
                } catch {
                    throw jbdFail("cannot replay block \(blocknr): \(error)")
                }
            }
            tagp += tagBytes
            if flags & jbd2FlagSameUUID == 0 { tagp += 16 }
            if flags & jbd2FlagLastTag != 0 { break }
            if consumed >= declared { break }
        }
    }
}

// MARK: - ExtVolume integration

extension ExtVolume {
    /// Replays the internal JBD/JBD2 journal before a read-write mount and
    /// clears `needs_recovery` in the filesystem superblock.
    func recoverJournalForWritableMount() throws {
        do {
            try performJournalRecovery()
        } catch let fe as FSError where fe.posixCode == EROFS {
            throw fe
        } catch {
            throw FSError(EROFS, "journal recovery failed: \(error)")
        }
    }

    private func performJournalRecovery() throws {
        guard sb.hasJournal, sb.journalInum != 0 else {
            throw jbdFail("filesystem has no internal journal")
        }
        guard sb.journalDev == 0 else {
            throw jbdFail("external journal devices are not supported")
        }
        let journalIno = UInt64(sb.journalInum)
        guard journalIno >= 1, journalIno <= UInt64(sb.inodesCount) else {
            throw jbdFail("invalid journal inode number \(journalIno)")
        }
        let journalInode = try readInode(journalIno)
        guard journalInode.mode != 0, journalInode.isRegular else {
            throw jbdFail("journal inode is not a regular file")
        }
        let journalSize = journalInode.size
        guard journalSize > 0 else {
            throw jbdFail("journal inode is empty")
        }
        let journalInodeBlocks = (journalSize + blockSizeU64 - 1) / blockSizeU64
        let mapper = BlockMapper(volume: self, inode: journalInode)
        let mappedSB: (block: UInt64, unwritten: Bool)?
        do {
            mappedSB = try mapper.map(lblock: 0)
        } catch {
            throw jbdFail("cannot map journal superblock: \(error)")
        }
        guard let sbBlock = mappedSB, !sbBlock.unwritten, sbBlock.block < totalBlocks else {
            throw jbdFail("journal superblock is not mapped")
        }
        let rawJSB = try readBlock(sbBlock.block)
        let jsb = try JournalSuperblock.parse(rawJSB, expectedBlockSize: blockSize)

        guard jsb.first >= 1, jsb.maxLen > jsb.first, jsb.maxLen >= 2 else {
            throw jbdFail("invalid journal geometry")
        }
        guard UInt64(jsb.maxLen) <= journalInodeBlocks else {
            throw jbdFail("journal is larger than its inode")
        }
        guard jsb.start == 0 || (jsb.start >= jsb.first && jsb.start < jsb.maxLen) else {
            throw jbdFail("invalid journal start block \(jsb.start)")
        }
        guard jsb.errno == 0 else {
            throw jbdFail("journal is marked with an error; run fsck")
        }

        var newSequence: UInt32
        if jsb.start == 0 {
            newSequence = jsb.sequence &+ 1
        } else {
            let replayer = JournalReplayer(volume: self, jsb: jsb, mapper: mapper)
            let scan = try replayer.scanPass()
            if let failed = scan.failedCommit {
                throw jbdFail("invalid commit block checksum in transaction \(failed)")
            }
            try replayer.revokePass(endTransaction: scan.endTransaction)
            try replayer.replayPass(endTransaction: scan.endTransaction)
            try device.sync()
            newSequence = scan.endTransaction &+ 1
        }

        // Mark the journal empty and advance its sequence past the replayed log.
        var updatedJSB = rawJSB
        putBE32(&updatedJSB, 24, newSequence)
        putBE32(&updatedJSB, 28, 0)
        if jsb.hasCsum {
            var header = Data(updatedJSB.bytes(at: 0, count: jbd2SuperblockSize))
            putBE32(&header, 0xFC, 0)
            let crc = ExtCrc32c.compute(0xFFFF_FFFF, header)
            putBE32(&updatedJSB, 0xFC, crc)
        }
        do {
            try device.write(offset: sbBlock.block * blockSizeU64, data: updatedJSB)
            try device.sync()
        } catch {
            throw jbdFail("cannot write journal superblock: \(error)")
        }

        // Journal replay may have rewritten the superblock or group descriptors,
        // so reload them from disk before updating the recovery flags.
        let freshData = try device.read(offset: 1024, length: 1024)
        guard var fresh = ExtSuperblock(data: freshData) else {
            throw jbdFail("filesystem superblock is corrupt after replay")
        }
        fresh.featureIncompat &= ~ExtFeature.incompatRecover
        if fresh.state & ExtFeature.systemStateError != 0 {
            fresh.state |= ExtFeature.systemStateError
            fresh.state &= ~ExtFeature.systemStateClean
        } else {
            fresh.state |= ExtFeature.systemStateClean
        }
        sb = fresh
        try writeSuperblock()
        try device.sync()

        let gdtLength = groupCount * descSize
        guard gdtOffset + UInt64(gdtLength) <= device.byteSize else {
            throw jbdFail("group descriptor table is out of range")
        }
        let gdtData = try device.read(offset: gdtOffset, length: gdtLength)
        var newGroups: [ExtGroupDesc] = []
        newGroups.reserveCapacity(groupCount)
        var newItable: [UInt64] = []
        newItable.reserveCapacity(groupCount)
        for i in 0..<groupCount {
            let raw = gdtData.bytes(at: i * descSize, count: descSize)
            let g = ExtGroupDesc(raw: raw, descSize: descSize, has64Bit: fresh.has64Bit)
            guard g.inodeTable > 0, g.inodeTable < fresh.blocksCount else {
                throw jbdFail("corrupt group descriptor \(i) after replay")
            }
            newGroups.append(g)
            newItable.append(g.inodeTable)
        }
        groups = newGroups
        inodeTableBlock = newItable
    }
}
