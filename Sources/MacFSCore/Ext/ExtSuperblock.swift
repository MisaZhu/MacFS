import Foundation

/// CRC32C (Castagnoli) as used by ext4 metadata checksums. The update function
/// matches the Linux kernel `crc32c()` convention: no implicit pre/post
/// inversion, callers pass the initial seed (`~0` for fresh checksums).
public enum ExtCrc32c {
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        let poly: UInt32 = 0x82F6_3B78
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ poly
                } else {
                    crc >>= 1
                }
            }
            t[i] = crc
        }
        return t
    }()

    @inline(__always)
    public static func update(_ seed: UInt32, byte: UInt8) -> UInt32 {
        return table[Int((seed ^ UInt32(byte)) & 0xFF)] ^ (seed >> 8)
    }

    public static func compute(_ seed: UInt32, _ data: Data) -> UInt32 {
        return data.withUnsafeBytes { buf -> UInt32 in
            var crc = seed
            for b in buf {
                crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
            }
            return crc
        }
    }

    public static func compute(_ seed: UInt32, _ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var crc = seed
        for b in bytes {
            crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}

/// EXT4 feature flags (subset that MacFS understands / reports).
public enum ExtFeature {
    // compat
    public static let compatDirPrealloc: UInt32 = 0x0001
    public static let compatHasJournal: UInt32 = 0x0004
    public static let compatExtAttr: UInt32 = 0x0008
    public static let compatResizeInode: UInt32 = 0x0010
    public static let compatDirIndex: UInt32 = 0x0020
    public static let compatSparseSuper2: UInt32 = 0x0200
    public static let compatFastCommit: UInt32 = 0x0400
    public static let compatStableInodes: UInt32 = 0x0800
    public static let compatOrphanFile: UInt32 = 0x1000

    // incompat
    public static let incompatCompression: UInt32 = 0x0001
    public static let incompatFileType: UInt32 = 0x0002
    public static let incompatRecover: UInt32 = 0x0004
    public static let incompatJournalDev: UInt32 = 0x0008
    public static let incompatMetaBG: UInt32 = 0x0010
    public static let incompatExtents: UInt32 = 0x0040
    public static let incompat64Bit: UInt32 = 0x0080
    public static let incompatMMP: UInt32 = 0x0100
    public static let incompatFlexBG: UInt32 = 0x0200
    public static let incompatEAInode: UInt32 = 0x0400
    public static let incompatDirData: UInt32 = 0x1000
    public static let incompatCsumSeed: UInt32 = 0x2000
    public static let incompatLargeDir: UInt32 = 0x4000
    public static let incompatInlineData: UInt32 = 0x8000
    public static let incompatEncrypt: UInt32 = 0x1_0000
    public static let incompatCasefold: UInt32 = 0x2_0000

    // ro_compat
    public static let roSparseSuper: UInt32 = 0x0001
    public static let roLargeFile: UInt32 = 0x0002
    public static let roBtreeDir: UInt32 = 0x0004
    public static let roHugeFile: UInt32 = 0x0008
    public static let roGdtCsum: UInt32 = 0x0010
    public static let roDirNlink: UInt32 = 0x0020
    public static let roExtraIsize: UInt32 = 0x0040
    public static let roHasSnapshot: UInt32 = 0x0080
    public static let roQuota: UInt32 = 0x0100
    public static let roBigalloc: UInt32 = 0x0200
    public static let roMetadataCsum: UInt32 = 0x0400
    public static let roReplica: UInt32 = 0x0800
    public static let roReadonly: UInt32 = 0x1000
    public static let roProject: UInt32 = 0x2000
    public static let roSharedBlocks: UInt32 = 0x4000
    public static let roVerity: UInt32 = 0x8000
    public static let roOrphanPresent: UInt32 = 0x1_0000

    public static let systemStateClean: UInt16 = 0x0001
    public static let systemStateError: UInt16 = 0x0002

    /// Incompatible features that prevent a safe read-only mount with MacFS.
    public static let unsupportedIncompatMask: UInt32 =
        incompatCompression | incompatJournalDev | incompatMetaBG |
        incompatEAInode | incompatDirData | incompatInlineData |
        incompatEncrypt
}

/// Parsed ext2/3/4 superblock.
public struct ExtSuperblock: Equatable {
    public var inodesCount: UInt32 = 0
    public var blocksCount: UInt64 = 0
    public var reservedBlocksCount: UInt64 = 0
    public var freeBlocksCount: UInt64 = 0
    public var freeInodesCount: UInt32 = 0
    public var firstDataBlock: UInt32 = 0
    public var logBlockSize: UInt32 = 0
    public var logClusterSize: UInt32 = 0
    public var blocksPerGroup: UInt32 = 0
    public var clustersPerGroup: UInt32 = 0
    public var inodesPerGroup: UInt32 = 0
    public var mountTime: UInt32 = 0
    public var writeTime: UInt32 = 0
    public var mountCount: UInt16 = 0
    public var maxMountCount: Int16 = 0
    public var magic: UInt16 = 0
    public var state: UInt16 = 0
    public var errors: UInt16 = 0
    public var minorRevLevel: UInt16 = 0
    public var lastCheck: UInt32 = 0
    public var checkInterval: UInt32 = 0
    public var creatorOS: UInt32 = 0
    public var revLevel: UInt32 = 0
    public var defResuid: UInt16 = 0
    public var defResgid: UInt16 = 0
    public var firstIno: UInt32 = 0
    public var inodeSize: UInt16 = 128
    public var blockGroupNr: UInt16 = 0
    public var featureCompat: UInt32 = 0
    public var featureIncompat: UInt32 = 0
    public var featureRoCompat: UInt32 = 0
    public var uuid: [UInt8] = [UInt8](repeating: 0, count: 16)
    public var volumeName: [UInt8] = [UInt8](repeating: 0, count: 16)
    public var lastMounted: [UInt8] = [UInt8](repeating: 0, count: 64)
    public var journalInum: UInt32 = 0
    public var journalDev: UInt32 = 0
    public var lastOrphan: UInt32 = 0
    public var hashSeed: [UInt32] = [0, 0, 0, 0]
    public var defHashVersion: UInt8 = 0
    public var jnlBackupType: UInt8 = 0
    public var descSize: UInt16 = 0
    public var reservedGDTBlocks: UInt16 = 0
    public var defaultMountOpts: UInt32 = 0
    public var firstMetaBG: UInt32 = 0
    public var mkfsTime: UInt32 = 0
    public var minExtraIsize: UInt16 = 0
    public var wantExtraIsize: UInt16 = 0
    public var flags: UInt32 = 0
    public var mmpUpdateInterval: UInt16 = 0
    public var mmpBlock: UInt64 = 0
    public var logGroupsPerFlex: UInt8 = 0
    public var checksumType: UInt8 = 0
    public var kbytesWritten: UInt64 = 0
    public var checksumSeed: UInt32 = 0
    public var orphanFileInum: UInt32 = 0
    public var checksum: UInt32 = 0

    public init() {}

    /// Parses a 1024 byte superblock image.
    public init?(data: Data) {
        guard data.count >= 1024 else { return nil }
        magic = data.u16(at: 0x38)
        guard magic == 0xEF53 else { return nil }

        inodesCount = data.u32(at: 0x00)
        let blocksLo = UInt64(data.u32(at: 0x04))
        let rBlocksLo = UInt64(data.u32(at: 0x08))
        let freeBlocksLo = UInt64(data.u32(at: 0x0C))
        freeInodesCount = data.u32(at: 0x10)
        firstDataBlock = data.u32(at: 0x14)
        logBlockSize = data.u32(at: 0x18)
        logClusterSize = data.u32(at: 0x1C)
        blocksPerGroup = data.u32(at: 0x20)
        clustersPerGroup = data.u32(at: 0x24)
        inodesPerGroup = data.u32(at: 0x28)
        mountTime = data.u32(at: 0x2C)
        writeTime = data.u32(at: 0x30)
        mountCount = data.u16(at: 0x34)
        maxMountCount = Int16(bitPattern: data.u16(at: 0x36))
        state = data.u16(at: 0x3A)
        errors = data.u16(at: 0x3C)
        minorRevLevel = data.u16(at: 0x3E)
        lastCheck = data.u32(at: 0x40)
        checkInterval = data.u32(at: 0x44)
        creatorOS = data.u32(at: 0x48)
        revLevel = data.u32(at: 0x4C)
        defResuid = data.u16(at: 0x50)
        defResgid = data.u16(at: 0x52)
        firstIno = data.u32(at: 0x54)
        inodeSize = data.u16(at: 0x58)
        blockGroupNr = data.u16(at: 0x5A)
        featureCompat = data.u32(at: 0x5C)
        featureIncompat = data.u32(at: 0x60)
        featureRoCompat = data.u32(at: 0x64)
        uuid = [UInt8](data.bytes(at: 0x68, count: 16))
        volumeName = [UInt8](data.bytes(at: 0x78, count: 16))
        lastMounted = [UInt8](data.bytes(at: 0x88, count: 64))
        journalInum = data.u32(at: 0xE0)
        journalDev = data.u32(at: 0xE4)
        lastOrphan = data.u32(at: 0xE8)
        for i in 0..<4 { hashSeed[i] = data.u32(at: 0xEC + i * 4) }
        defHashVersion = data.u8(at: 0xFC)
        jnlBackupType = data.u8(at: 0xFD)
        descSize = data.u16(at: 0xFE)
        reservedGDTBlocks = data.u16(at: 0xCE)
        defaultMountOpts = data.u32(at: 0x100)
        firstMetaBG = data.u32(at: 0x104)
        mkfsTime = data.u32(at: 0x108)
        let blocksHi = UInt64(data.u32(at: 0x150))
        let rBlocksHi = UInt64(data.u32(at: 0x154))
        let freeBlocksHi = UInt64(data.u32(at: 0x158))
        blocksCount = blocksLo | (blocksHi << 32)
        reservedBlocksCount = rBlocksLo | (rBlocksHi << 32)
        freeBlocksCount = freeBlocksLo | (freeBlocksHi << 32)
        minExtraIsize = data.u16(at: 0x15C)
        wantExtraIsize = data.u16(at: 0x15E)
        flags = data.u32(at: 0x160)
        mmpUpdateInterval = data.u16(at: 0x166)
        mmpBlock = data.u64(at: 0x168)
        logGroupsPerFlex = data.u8(at: 0x174)
        checksumType = data.u8(at: 0x175)
        kbytesWritten = data.u64(at: 0x178)
        orphanFileInum = data.u32(at: 0x280)
        // s_checksum_seed (0x270) only meaningful with metadata_csum
        checksumSeed = data.u32(at: 0x270)
        checksum = data.u32(at: 0x3FC)

        if revLevel == 0 {
            inodeSize = 128
            firstIno = 11
        }
    }

    public var blockSize: Int {
        let bs = 1024 << Int(logBlockSize)
        return bs > 0 && bs <= 65536 ? bs : 1024
    }

    public var has64Bit: Bool { featureIncompat & ExtFeature.incompat64Bit != 0 }
    public var hasExtents: Bool { featureIncompat & ExtFeature.incompatExtents != 0 }
    public var hasJournal: Bool { featureCompat & ExtFeature.compatHasJournal != 0 }
    public var hasMetadataCsum: Bool { featureRoCompat & ExtFeature.roMetadataCsum != 0 }
    public var hasGdtCsum: Bool {
        !hasMetadataCsum && (featureRoCompat & ExtFeature.roGdtCsum != 0)
    }
    public var hasCsumSeed: Bool { featureIncompat & ExtFeature.incompatCsumSeed != 0 }
    public var hasFileType: Bool { featureIncompat & ExtFeature.incompatFileType != 0 }
    public var hasDirIndex: Bool { featureCompat & ExtFeature.compatDirIndex != 0 }
    public var needsRecovery: Bool { featureIncompat & ExtFeature.incompatRecover != 0 }
    public var isClean: Bool { state & ExtFeature.systemStateClean != 0 && !(state & ExtFeature.systemStateError != 0) }

    /// Effective size of a group descriptor (32 or 64, or larger when 64bit).
    public var effectiveDescSize: Int {
        if has64Bit {
            return Int(descSize) >= 64 ? Int(descSize) : 64
        }
        return Int(descSize) >= 32 ? min(Int(descSize), 64) : 32
    }

    public var groupCount: UInt64 {
        let blocks = blocksCount - UInt64(firstDataBlock)
        guard blocksPerGroup > 0 else { return 0 }
        return (blocks + UInt64(blocksPerGroup) - 1) / UInt64(blocksPerGroup)
    }

    public var uuidString: String {
        let b = uuid
        return String(format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
                      b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                      b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }

    public var label: String {
        let bytes = volumeName.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Seed for metadata checksums (`metadata_csum` / `metadata_csum_seed`).
    public var csumSeed: UInt32 {
        if hasCsumSeed {
            return checksumSeed
        }
        return ExtCrc32c.compute(0xFFFF_FFFF, Data(uuid))
    }

    /// Verifies the superblock checksum stored at 0x3FC.
    public func verifyChecksum(raw: Data) -> Bool {
        guard hasMetadataCsum, checksumType == 1, raw.count >= 1024 else { return true }
        let computed = ExtCrc32c.compute(0xFFFF_FFFF, raw.bytes(at: 0, count: 0x3FC))
        return computed == checksum
    }

    /// Serializes the superblock, updating the checksum when metadata_csum is on.
    public func serialized() -> Data {
        var d = Data(count: 1024)
        d.putLE32(0x00, inodesCount)
        d.putLE32(0x04, UInt32(blocksCount & 0xFFFF_FFFF))
        d.putLE32(0x08, UInt32(reservedBlocksCount & 0xFFFF_FFFF))
        d.putLE32(0x0C, UInt32(freeBlocksCount & 0xFFFF_FFFF))
        d.putLE32(0x10, freeInodesCount)
        d.putLE32(0x14, firstDataBlock)
        d.putLE32(0x18, logBlockSize)
        d.putLE32(0x1C, logClusterSize)
        d.putLE32(0x20, blocksPerGroup)
        d.putLE32(0x24, clustersPerGroup)
        d.putLE32(0x28, inodesPerGroup)
        d.putLE32(0x2C, mountTime)
        d.putLE32(0x30, writeTime)
        d.putLE16(0x34, mountCount)
        d.putLE16(0x36, UInt16(bitPattern: maxMountCount))
        d.putLE16(0x38, magic)
        d.putLE16(0x3A, state)
        d.putLE16(0x3C, errors)
        d.putLE16(0x3E, minorRevLevel)
        d.putLE32(0x40, lastCheck)
        d.putLE32(0x44, checkInterval)
        d.putLE32(0x48, creatorOS)
        d.putLE32(0x4C, revLevel)
        d.putLE16(0x50, defResuid)
        d.putLE16(0x52, defResgid)
        d.putLE32(0x54, firstIno)
        d.putLE16(0x58, inodeSize)
        d.putLE16(0x5A, blockGroupNr)
        d.putLE32(0x5C, featureCompat)
        d.putLE32(0x60, featureIncompat)
        d.putLE32(0x64, featureRoCompat)
        replaceBytes(&d, 0x68, uuid)
        replaceBytes(&d, 0x78, volumeName)
        replaceBytes(&d, 0x88, lastMounted)
        d.putLE32(0xE0, journalInum)
        d.putLE32(0xE4, journalDev)
        d.putLE32(0xE8, lastOrphan)
        for i in 0..<4 { d.putLE32(0xEC + i * 4, hashSeed[i]) }
        d[0xFC] = defHashVersion
        d[0xFD] = jnlBackupType
        d.putLE16(0xFE, descSize)
        d.putLE16(0xCE, reservedGDTBlocks)
        d.putLE32(0x100, defaultMountOpts)
        d.putLE32(0x104, firstMetaBG)
        d.putLE32(0x108, mkfsTime)
        d.putLE32(0x150, UInt32((blocksCount >> 32) & 0xFFFF_FFFF))
        d.putLE32(0x154, UInt32((reservedBlocksCount >> 32) & 0xFFFF_FFFF))
        d.putLE32(0x158, UInt32((freeBlocksCount >> 32) & 0xFFFF_FFFF))
        d.putLE16(0x15C, minExtraIsize)
        d.putLE16(0x15E, wantExtraIsize)
        d.putLE32(0x160, flags)
        d.putLE16(0x166, mmpUpdateInterval)
        d.putLE64(0x168, mmpBlock)
        d[0x174] = logGroupsPerFlex
        d[0x175] = checksumType
        d.putLE64(0x178, kbytesWritten)
        d.putLE32(0x270, checksumSeed)
        d.putLE32(0x280, orphanFileInum)
        if hasMetadataCsum && checksumType == 1 {
            d.putLE32(0x3FC, 0)
            d.putLE32(0x3FC, ExtCrc32c.compute(0xFFFF_FFFF, d.bytes(at: 0, count: 0x3FC)))
        } else {
            d.putLE32(0x3FC, checksum)
        }
        return d
    }

    private func replaceBytes(_ target: inout Data, _ offset: Int, _ bytes: [UInt8]) {
        let base = target.index(target.startIndex, offsetBy: offset)
        for (i, b) in bytes.enumerated() where i < 64 {
            target[target.index(base, offsetBy: i)] = b
        }
    }
}
