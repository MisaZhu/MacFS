import Foundation

/// Filesystem families MacFS knows how to identify. The raw value is the
/// short identifier stored in helper protocol messages and used in logs.
public enum FSKind: String, Codable, CaseIterable, Sendable {
    case fat12 = "fat12"
    case fat16 = "fat16"
    case fat32 = "fat32"
    case exfat = "exfat"
    case ntfs = "ntfs"
    case ext2 = "ext2"
    case ext3 = "ext3"
    case ext4 = "ext4"
    case apfs = "apfs"
    case hfs = "hfs"
    case unknown = "unknown"

    /// Human readable name shown in the UI.
    public var displayName: String {
        switch self {
        case .fat12: return "MS-DOS (FAT12)"
        case .fat16: return "MS-DOS (FAT16)"
        case .fat32: return "MS-DOS (FAT32)"
        case .exfat: return "ExFAT"
        case .ntfs: return "Windows NTFS"
        case .ext2: return "Linux ext2"
        case .ext3: return "Linux ext3"
        case .ext4: return "Linux ext4"
        case .apfs: return "APFS"
        case .hfs: return "HFS+"
        case .unknown: return "Unknown"
        }
    }

    /// Compact badge text.
    public var badge: String {
        switch self {
        case .fat12: return "FAT12"
        case .fat16: return "FAT16"
        case .fat32: return "FAT32"
        case .exfat: return "exFAT"
        case .ntfs: return "NTFS"
        case .ext2: return "ext2"
        case .ext3: return "ext3"
        case .ext4: return "ext4"
        case .apfs: return "APFS"
        case .hfs: return "HFS+"
        case .unknown: return "?"
        }
    }

    public var isFAT: Bool {
        self == .fat12 || self == .fat16 || self == .fat32
    }

    /// Filesystems handled natively by macOS.
    public var isNative: Bool {
        isFAT || self == .exfat || self == .ntfs
    }

    public var isExt: Bool {
        self == .ext2 || self == .ext3 || self == .ext4
    }

    /// Filesystems MacFS is able to mount.
    public var isSupported: Bool {
        isNative || isExt
    }
}
