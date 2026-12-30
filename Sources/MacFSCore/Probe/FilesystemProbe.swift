import Foundation

/// Result of probing the on-disk filesystem of a block device or partition.
public struct ProbeResult: Codable, Sendable, Equatable {
    public var kind: FSKind
    public var label: String?
    public var uuid: String?
    public var blockSize: Int
    public var totalBlocks: UInt64
    public var freeBlocks: UInt64
    public var totalInodes: UInt64?
    public var freeInodes: UInt64?
    public var features: [String]
    public var isClean: Bool
    public var needsRecovery: Bool
    /// True when MacFS can mount this filesystem read-write safely.
    public var canWrite: Bool
    /// Explains why read-write mounting is not allowed (read-only fallback).
    public var readOnlyReason: String?
    /// Explains why the volume cannot be mounted at all.
    public var unsupportedReason: String?
    public var details: [String: String]

    public init(kind: FSKind,
                label: String? = nil,
                uuid: String? = nil,
                blockSize: Int = 512,
                totalBlocks: UInt64 = 0,
                freeBlocks: UInt64 = 0,
                totalInodes: UInt64? = nil,
                freeInodes: UInt64? = nil,
                features: [String] = [],
                isClean: Bool = true,
                needsRecovery: Bool = false,
                canWrite: Bool = false,
                readOnlyReason: String? = nil,
                unsupportedReason: String? = nil,
                details: [String: String] = [:]) {
        self.kind = kind
        self.label = label
        self.uuid = uuid
        self.blockSize = blockSize
        self.totalBlocks = totalBlocks
        self.freeBlocks = freeBlocks
        self.totalInodes = totalInodes
        self.freeInodes = freeInodes
        self.features = features
        self.isClean = isClean
        self.needsRecovery = needsRecovery
        self.canWrite = canWrite
        self.readOnlyReason = readOnlyReason
        self.unsupportedReason = unsupportedReason
        self.details = details
    }

    public var byteSize: UInt64 {
        UInt64(blockSize) * totalBlocks
    }
}

public enum FilesystemProbe {
    /// Probes the filesystem on `device`.
    ///
    /// Only the first few kilobytes are read, so probing is cheap even for huge
    /// partitions. Returns `nil` when the content is not a known filesystem.
    public static func probe(device: BlockDevice, contentHint: String? = nil) -> ProbeResult? {
        guard device.byteSize >= 1024 else { return nil }
        guard let head = try? device.read(offset: 0, length: min(Int(device.byteSize), 4096)) else {
            return nil
        }
        if let r = probeFAT(head) { return r }
        if let r = probeExFAT(head) { return r }
        if let r = probeNTFS(head) { return r }
        if let r = probeExt(device: device, head: head) { return r }
        return nil
    }

    // MARK: - FAT

    private static func probeFAT(_ d: Data) -> ProbeResult? {
        guard d.count >= 512 else { return nil }
        let sig = d.u16(at: 510)
        guard sig == 0xAA55 else { return nil }
        let jump = d.u8(at: 0)
        guard jump == 0xEB || jump == 0xE9 else { return nil }

        let bytesPerSector = Int(d.u16(at: 11))
        let sectorsPerCluster = Int(d.u8(at: 13))
        let reserved = Int(d.u16(at: 14))
        let numFATs = Int(d.u8(at: 16))
        let rootEnts = Int(d.u16(at: 17))
        let total16 = Int(d.u16(at: 19))
        let fatSize16 = Int(d.u16(at: 22))
        let total32 = Int(d.u32(at: 32))
        let fatSize32 = Int(d.u32(at: 36))

        guard [512, 1024, 2048, 4096].contains(bytesPerSector),
              sectorsPerCluster > 0, sectorsPerCluster & (sectorsPerCluster - 1) == 0,
              reserved > 0, numFATs >= 1 && numFATs <= 4 else { return nil }

        let totalSectors = total16 != 0 ? total16 : total32
        let fatSize = fatSize16 != 0 ? fatSize16 : fatSize32
        guard totalSectors > 0, fatSize > 0 else { return nil }

        let rootDirSectors = ((rootEnts * 32) + (bytesPerSector - 1)) / bytesPerSector
        let fatSectors = numFATs * fatSize
        let dataSectors = totalSectors - (reserved + fatSectors + rootDirSectors)
        guard dataSectors > 0 else { return nil }
        let clusters = dataSectors / sectorsPerCluster
        guard clusters > 0 else { return nil }

        let kind: FSKind
        if clusters < 4085 {
            kind = .fat12
        } else if clusters < 65525 {
            kind = .fat16
        } else {
            kind = .fat32
        }
        let typeString32 = String(decoding: d.bytes(at: 82, count: 8), as: UTF8.self)
        let typeString16 = String(decoding: d.bytes(at: 54, count: 8), as: UTF8.self)
        // FAT32 must use BPB_FATSz32 (fatSize16 == 0); FAT12/16 must use
        // BPB_FATSz16. This rejects random boot sectors that happen to match
        // the signature.
        if kind == .fat32 && fatSize16 != 0 { return nil }
        if kind != .fat32 && fatSize16 == 0 { return nil }
        if kind == .fat32 && !typeString32.hasPrefix("FAT32") { return nil }
        if kind != .fat32 && !typeString16.hasPrefix("FAT") { return nil }

        let labelOffset = (kind == .fat32) ? 71 : 43
        let volumeIDOffset = (kind == .fat32) ? 67 : 39
        let rawLabel = String(decoding: d.bytes(at: labelOffset, count: 11), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        let label = (rawLabel.isEmpty || rawLabel == "NO NAME") ? nil : rawLabel
        let serial = d.u32(at: volumeIDOffset)

        return ProbeResult(
            kind: kind,
            label: label,
            uuid: String(format: "%04X-%04X", (serial >> 16) & 0xFFFF, serial & 0xFFFF),
            blockSize: bytesPerSector,
            totalBlocks: UInt64(totalSectors),
            freeBlocks: 0,
            canWrite: true,
            details: [
                "sectorsPerCluster": String(sectorsPerCluster),
                "clusterCount": String(clusters),
                "fatCount": String(numFATs),
            ]
        )
    }

    // MARK: - exFAT

    private static func probeExFAT(_ d: Data) -> ProbeResult? {
        guard d.count >= 512 else { return nil }
        guard String(decoding: d.bytes(at: 3, count: 5), as: UTF8.self) == "EXFAT" else { return nil }
        guard d.u16(at: 510) == 0xAA55 else { return nil }

        let sectorShift = Int(d.u8(at: 108))
        let clusterShift = Int(d.u8(at: 109))
        guard sectorShift >= 9 && sectorShift <= 12, clusterShift <= 25 - sectorShift else { return nil }
        let bytesPerSector = 1 << sectorShift
        let sectorsPerCluster = 1 << clusterShift
        let fatOffset = d.u32(at: 80)
        let fatLength = d.u32(at: 84)
        let clusterHeapOffset = d.u32(at: 88)
        let clusterCount = d.u32(at: 92)
        let volumeLength = d.u64(at: 72)
        guard fatOffset > 0, fatLength > 0, clusterCount > 0, volumeLength > 0 else { return nil }

        // Volume label is stored as an 11 character UTF-16 string at 0x70.
        var labelUnits: [UInt16] = []
        for i in 0..<11 {
            let u = d.u16(at: 112 + i * 2)
            if u == 0 { break }
            labelUnits.append(u)
        }
        let label = labelUnits.isEmpty ? nil : String(utf16CodeUnits: labelUnits, count: labelUnits.count)
        let serial = d.u32(at: 100)

        return ProbeResult(
            kind: .exfat,
            label: label,
            uuid: String(format: "%04X-%04X", (serial >> 16) & 0xFFFF, serial & 0xFFFF),
            blockSize: bytesPerSector,
            totalBlocks: volumeLength,
            freeBlocks: 0,
            canWrite: true,
            details: [
                "sectorsPerCluster": String(sectorsPerCluster),
                "clusterCount": String(clusterCount),
                "clusterHeapOffset": String(clusterHeapOffset),
            ]
        )
    }

    // MARK: - NTFS

    private static func probeNTFS(_ d: Data) -> ProbeResult? {
        guard d.count >= 512 else { return nil }
        guard String(decoding: d.bytes(at: 3, count: 4), as: UTF8.self) == "NTFS" else { return nil }
        let bytesPerSector = Int(d.u16(at: 11))
        let sectorsPerCluster = Int(d.u8(at: 13))
        let totalSectors = d.u64(at: 40)
        guard [512, 1024, 2048, 4096].contains(bytesPerSector),
              sectorsPerCluster > 0 && sectorsPerCluster & (sectorsPerCluster - 1) == 0,
              totalSectors > 0 else { return nil }
        let serial = d.u64(at: 72)
        let uuid = String(format: "%016llX", serial)
        return ProbeResult(
            kind: .ntfs,
            label: nil,
            uuid: uuid,
            blockSize: bytesPerSector,
            totalBlocks: totalSectors,
            freeBlocks: 0,
            canWrite: false,
            readOnlyReason: "macOS provides no built-in NTFS writer",
            details: [
                "sectorsPerCluster": String(sectorsPerCluster),
                "mftCluster": String(d.u64(at: 48)),
            ]
        )
    }

    // MARK: - ext2/3/4

    public static func extFeatures(sb: ExtSuperblock) -> [String] {
        var f: [String] = []
        if sb.featureCompat & ExtFeature.compatHasJournal != 0 { f.append("has_journal") }
        if sb.featureCompat & ExtFeature.compatDirIndex != 0 { f.append("dir_index") }
        if sb.featureCompat & ExtFeature.compatExtAttr != 0 { f.append("ext_attr") }
        if sb.featureCompat & ExtFeature.compatResizeInode != 0 { f.append("resize_inode") }
        if sb.featureCompat & ExtFeature.compatOrphanFile != 0 { f.append("orphan_file") }
        if sb.featureIncompat & ExtFeature.incompatFileType != 0 { f.append("filetype") }
        if sb.featureIncompat & ExtFeature.incompatExtents != 0 { f.append("extent") }
        if sb.featureIncompat & ExtFeature.incompat64Bit != 0 { f.append("64bit") }
        if sb.featureIncompat & ExtFeature.incompatFlexBG != 0 { f.append("flex_bg") }
        if sb.featureIncompat & ExtFeature.incompatCsumSeed != 0 { f.append("metadata_csum_seed") }
        if sb.featureIncompat & ExtFeature.incompatRecover != 0 { f.append("needs_recovery") }
        if sb.featureIncompat & ExtFeature.incompatMMP != 0 { f.append("mmp") }
        if sb.featureIncompat & ExtFeature.incompatLargeDir != 0 { f.append("largedir") }
        if sb.featureIncompat & ExtFeature.incompatCasefold != 0 { f.append("casefold") }
        if sb.featureRoCompat & ExtFeature.roSparseSuper != 0 { f.append("sparse_super") }
        if sb.featureRoCompat & ExtFeature.roLargeFile != 0 { f.append("large_file") }
        if sb.featureRoCompat & ExtFeature.roHugeFile != 0 { f.append("huge_file") }
        if sb.featureRoCompat & ExtFeature.roDirNlink != 0 { f.append("dir_nlink") }
        if sb.featureRoCompat & ExtFeature.roExtraIsize != 0 { f.append("extra_isize") }
        if sb.featureRoCompat & ExtFeature.roMetadataCsum != 0 { f.append("metadata_csum") }
        if sb.featureRoCompat & ExtFeature.roGdtCsum != 0 { f.append("uninit_bg") }
        if sb.featureRoCompat & ExtFeature.roQuota != 0 { f.append("quota") }
        if sb.featureRoCompat & ExtFeature.roOrphanPresent != 0 { f.append("orphan_present") }
        return f
    }

    /// Classifies an ext superblock as ext2/ext3/ext4 following the same rules
    /// as e2fsprogs / the Linux kernel.
    public static func classifyExt(sb: ExtSuperblock) -> FSKind {
        let ext4Compat: UInt32 = ExtFeature.compatOrphanFile | ExtFeature.compatFastCommit | ExtFeature.compatStableInodes
        let ext4Incompat: UInt32 = ExtFeature.incompatExtents | ExtFeature.incompat64Bit |
            ExtFeature.incompatFlexBG | ExtFeature.incompatMMP | ExtFeature.incompatEAInode |
            ExtFeature.incompatDirData | ExtFeature.incompatCsumSeed | ExtFeature.incompatLargeDir |
            ExtFeature.incompatInlineData | ExtFeature.incompatEncrypt | ExtFeature.incompatCasefold
        let ext4RoCompat: UInt32 = ExtFeature.roHugeFile | ExtFeature.roGdtCsum | ExtFeature.roDirNlink |
            ExtFeature.roExtraIsize | ExtFeature.roQuota | ExtFeature.roBigalloc | ExtFeature.roMetadataCsum |
            ExtFeature.roReplica | ExtFeature.roReadonly | ExtFeature.roProject | ExtFeature.roSharedBlocks |
            ExtFeature.roVerity | ExtFeature.roOrphanPresent
        if sb.featureCompat & ext4Compat != 0 || sb.featureIncompat & ext4Incompat != 0 || sb.featureRoCompat & ext4RoCompat != 0 {
            return .ext4
        }
        if sb.hasJournal { return .ext3 }
        return .ext2
    }

    private static func probeExt(device: BlockDevice, head: Data) -> ProbeResult? {
        guard device.byteSize >= 2048 else { return nil }
        guard let sbData = try? device.read(offset: 1024, length: 1024) else { return nil }
        guard let sb = ExtSuperblock(data: sbData) else { return nil }

        let blockSize = sb.blockSize
        guard blockSize >= 1024, blockSize <= 65536 else { return nil }
        guard sb.blocksPerGroup > 0, sb.inodesPerGroup > 0, sb.blocksCount > 0 else { return nil }
        let inodeSize = Int(sb.inodeSize)
        guard inodeSize >= 128, inodeSize <= 2048, inodeSize & (inodeSize - 1) == 0 else { return nil }
        guard sb.firstDataBlock <= 1024, sb.logBlockSize <= 6 else { return nil }

        let kind = classifyExt(sb: sb)
        var features = extFeatures(sb: sb)
        let csumValid = sb.verifyChecksum(raw: sbData)
        if sb.hasMetadataCsum {
            features.append(csumValid ? "csum_ok" : "csum_bad")
        }

        var unsupported: String?
        let badIncompat = sb.featureIncompat & ExtFeature.unsupportedIncompatMask
        if badIncompat & ExtFeature.incompatCompression != 0 { unsupported = "ext4 compression is not supported" }
        if badIncompat & ExtFeature.incompatJournalDev != 0 { unsupported = "external journal device is not supported" }
        if badIncompat & ExtFeature.incompatMetaBG != 0 { unsupported = "meta_bg layout is not supported" }
        if badIncompat & ExtFeature.incompatEAInode != 0 { unsupported = "ext4 ea_inode extended attributes are not supported" }
        if badIncompat & ExtFeature.incompatDirData != 0 { unsupported = "ext4 data-in-directory is not supported" }
        if badIncompat & ExtFeature.incompatInlineData != 0 { unsupported = "ext4 inline_data is not supported" }
        if badIncompat & ExtFeature.incompatEncrypt != 0 { unsupported = "encrypted ext4 volumes are not supported" }
        if sb.featureRoCompat & ExtFeature.roBigalloc != 0 { unsupported = "bigalloc clusters are not supported" }
        if sb.featureRoCompat & ExtFeature.roSharedBlocks != 0 { unsupported = "shared_blocks images are not supported" }

        // Read-write safety: a dirty internal JBD/JBD2 journal is replayed on
        // read-write mount, so only filesystems whose journal cannot be
        // replayed (or that are otherwise unclean) are restricted to RO.
        var roReason: String?
        if unsupported == nil {
            let internalJournal = sb.hasJournal && sb.journalInum != 0 && sb.journalDev == 0
            let fastCommit = sb.featureCompat & ExtFeature.compatFastCommit != 0
            if sb.needsRecovery {
                if !internalJournal {
                    roReason = "journal needs recovery but no internal journal is present — mount read-only"
                } else if fastCommit {
                    roReason = "fast_commit journal needs recovery — mount read-only"
                }
            } else if !sb.isClean {
                roReason = "filesystem is not marked clean — mount read-only"
            } else if sb.featureRoCompat & ExtFeature.roReadonly != 0 {
                roReason = "filesystem was marked read-only"
            }
        }

        var details: [String: String] = [
            "inodeSize": String(inodeSize),
            "descSize": String(sb.effectiveDescSize),
            "groups": String(sb.groupCount),
            "firstDataBlock": String(sb.firstDataBlock),
            "journalInode": String(sb.journalInum),
            "checksumType": sb.hasMetadataCsum ? "crc32c" : (sb.hasGdtCsum ? "crc16" : "none"),
        ]
        details["lastMounted"] = String(decoding: sb.lastMounted.prefix { $0 != 0 }, as: UTF8.self)

        return ProbeResult(
            kind: kind,
            label: sb.label.isEmpty ? nil : sb.label,
            uuid: sb.uuidString,
            blockSize: blockSize,
            totalBlocks: sb.blocksCount,
            freeBlocks: sb.freeBlocksCount,
            totalInodes: UInt64(sb.inodesCount),
            freeInodes: UInt64(sb.freeInodesCount),
            features: features,
            isClean: sb.isClean,
            needsRecovery: sb.needsRecovery,
            canWrite: unsupported == nil && roReason == nil,
            readOnlyReason: roReason,
            unsupportedReason: unsupported,
            details: details
        )
    }
}
