import Foundation
import Darwin

/// Inode flag constants used by the ext family.
public enum ExtInodeFlag {
    public static let sync: UInt32 = 0x0000_0008
    public static let immutable: UInt32 = 0x0000_0010
    public static let append: UInt32 = 0x0000_0020
    public static let nodump: UInt32 = 0x0000_0040
    public static let index: UInt32 = 0x0000_1000        // dir_index (htree)
    public static let hugeFile: UInt32 = 0x0004_0000
    public static let extents: UInt32 = 0x0008_0000
    public static let inlineData: UInt32 = 0x1000_0000
}

public enum ExtGroupFlag {
    public static let inodeUninit: UInt16 = 0x0001
    public static let blockUninit: UInt16 = 0x0002
    public static let inodeZeroed: UInt16 = 0x0004
}

/// Group descriptor (32 or 64 byte form, up to `descSize` bytes).
public struct ExtGroupDesc: Equatable, Sendable {
    public var blockBitmap: UInt64 = 0
    public var inodeBitmap: UInt64 = 0
    public var inodeTable: UInt64 = 0
    public var freeBlocks: UInt32 = 0
    public var freeInodes: UInt32 = 0
    public var usedDirs: UInt32 = 0
    public var flags: UInt16 = 0
    public var excludeBitmap: UInt64 = 0
    public var blockBitmapChecksum: UInt32 = 0
    public var inodeBitmapChecksum: UInt32 = 0
    public var itableUnused: UInt32 = 0
    public var checksum: UInt16 = 0
    public var extra: Data = Data()

    public init() {}

    public init(raw: Data, descSize: Int, has64Bit: Bool) {
        func u16(_ o: Int) -> UInt16 { o + 2 <= raw.count ? raw.u16(at: o) : 0 }
        func u32(_ o: Int) -> UInt32 { o + 4 <= raw.count ? raw.u32(at: o) : 0 }

        blockBitmap = UInt64(u32(0x00))
        inodeBitmap = UInt64(u32(0x04))
        inodeTable = UInt64(u32(0x08))
        freeBlocks = UInt32(u16(0x0C))
        freeInodes = UInt32(u16(0x0E))
        usedDirs = UInt32(u16(0x10))
        flags = u16(0x12)
        excludeBitmap = UInt64(u32(0x14))
        blockBitmapChecksum = UInt32(u16(0x18))
        inodeBitmapChecksum = UInt32(u16(0x1A))
        itableUnused = UInt32(u16(0x1C))
        checksum = u16(0x1E)
        if descSize >= 64 {
            blockBitmap |= UInt64(u32(0x20)) << 32
            inodeBitmap |= UInt64(u32(0x24)) << 32
            inodeTable |= UInt64(u32(0x28)) << 32
            freeBlocks |= UInt32(u16(0x2C)) << 16
            freeInodes |= UInt32(u16(0x2E)) << 16
            usedDirs |= UInt32(u16(0x30)) << 16
            itableUnused |= UInt32(u16(0x32)) << 16
            excludeBitmap |= UInt64(u32(0x34)) << 32
            blockBitmapChecksum |= UInt32(u16(0x38)) << 16
            inodeBitmapChecksum |= UInt32(u16(0x3A)) << 16
        }
        if raw.count > 64 {
            extra = raw.bytes(at: 64, count: raw.count - 64)
        }
    }

    /// Serializes the descriptor, computing the metadata_csum checksum when
    /// `csumEnabled` is true (or the crc16 gdt_csum when `gdtCsum` is true).
    public func serialized(descSize: Int, has64Bit: Bool, group: UInt32, csumEnabled: Bool,
                           gdtCsum: Bool, seed: UInt32, uuid: [UInt8]) -> Data {
        var d = Data(count: descSize)
        d.putLE32(0x00, UInt32(blockBitmap & 0xFFFF_FFFF))
        d.putLE32(0x04, UInt32(inodeBitmap & 0xFFFF_FFFF))
        d.putLE32(0x08, UInt32(inodeTable & 0xFFFF_FFFF))
        d.putLE16(0x0C, UInt16(freeBlocks & 0xFFFF))
        d.putLE16(0x0E, UInt16(freeInodes & 0xFFFF))
        d.putLE16(0x10, UInt16(usedDirs & 0xFFFF))
        d.putLE16(0x12, flags)
        d.putLE32(0x14, UInt32(excludeBitmap & 0xFFFF_FFFF))
        d.putLE16(0x18, UInt16(blockBitmapChecksum & 0xFFFF))
        d.putLE16(0x1A, UInt16(inodeBitmapChecksum & 0xFFFF))
        d.putLE16(0x1C, UInt16(itableUnused & 0xFFFF))
        d.putLE16(0x1E, 0)
        if descSize >= 64 {
            d.putLE32(0x20, UInt32((blockBitmap >> 32) & 0xFFFF_FFFF))
            d.putLE32(0x24, UInt32((inodeBitmap >> 32) & 0xFFFF_FFFF))
            d.putLE32(0x28, UInt32((inodeTable >> 32) & 0xFFFF_FFFF))
            d.putLE16(0x2C, UInt16((freeBlocks >> 16) & 0xFFFF))
            d.putLE16(0x2E, UInt16((freeInodes >> 16) & 0xFFFF))
            d.putLE16(0x30, UInt16((usedDirs >> 16) & 0xFFFF))
            d.putLE16(0x32, UInt16((itableUnused >> 16) & 0xFFFF))
            d.putLE32(0x34, UInt32((excludeBitmap >> 32) & 0xFFFF_FFFF))
            d.putLE16(0x38, UInt16((blockBitmapChecksum >> 16) & 0xFFFF))
            d.putLE16(0x3A, UInt16((inodeBitmapChecksum >> 16) & 0xFFFF))
            d.putLE32(0x3C, 0)
        }
        if descSize > 64 {
            let base = d.index(d.startIndex, offsetBy: 64)
            for (i, b) in extra.enumerated() where i < descSize - 64 {
                d[d.index(base, offsetBy: i)] = b
            }
        }
        if csumEnabled {
            let c = ExtGroupDesc.groupDescriptorChecksum(desc: d, group: group, seed: seed)
            d.putLE16(0x1E, UInt16(c & 0xFFFF))
        } else if gdtCsum {
            let c = ExtGroupDesc.crc16GroupChecksum(desc: d, group: group, uuid: uuid)
            d.putLE16(0x1E, c)
        }
        _ = has64Bit
        return d
    }

    /// metadata_csum group descriptor checksum (crc32c; only low 16 bits used).
    public static func groupDescriptorChecksum(desc: Data, group: UInt32, seed: UInt32) -> UInt32 {
        var crc = seed
        let g = Data([
            UInt8(group & 0xFF), UInt8((group >> 8) & 0xFF),
            UInt8((group >> 16) & 0xFF), UInt8((group >> 24) & 0xFF),
        ])
        crc = ExtCrc32c.compute(crc, g)
        // bytes before bg_checksum
        crc = ExtCrc32c.compute(crc, desc.bytes(at: 0, count: 0x1E))
        // bg_checksum treated as zero
        crc = ExtCrc32c.compute(crc, Data([0, 0]))
        if desc.count > 0x20 {
            crc = ExtCrc32c.compute(crc, desc.bytes(at: 0x20, count: desc.count - 0x20))
        }
        return crc
    }

    /// crc16 checksum used by the uninit_bg (gdt_csum) feature.
    public static func crc16(_ seed: UInt16, _ data: Data) -> UInt16 {
        var crc = seed
        for b in data {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    public static func crc16GroupChecksum(desc: Data, group: UInt32, uuid: [UInt8]) -> UInt16 {
        var crc = crc16(0xFFFF, Data(uuid))
        let g = Data([
            UInt8(group & 0xFF), UInt8((group >> 8) & 0xFF),
            UInt8((group >> 16) & 0xFF), UInt8((group >> 24) & 0xFF),
        ])
        crc = crc16(crc, g)
        crc = crc16(crc, desc.bytes(at: 0, count: 0x1E))
        if desc.count > 0x20 {
            crc = crc16(crc, desc.bytes(at: 0x20, count: desc.count - 0x20))
        }
        return crc
    }
}

/// Parsed ext inode, keeping the raw bytes so it can be written back.
public struct ExtInode {
    public var raw: Data
    public var ino: UInt64
    public var inodeSize: Int

    public init(raw: Data, ino: UInt64, inodeSize: Int) {
        self.raw = raw
        self.ino = ino
        self.inodeSize = inodeSize
    }

    public var mode: UInt16 {
        get { raw.u16(at: 0x00) }
        set { raw.putLE16(0x00, newValue) }
    }

    public var uid: UInt32 {
        get {
            let lo = UInt32(raw.u16(at: 0x02))
            let hi = inodeSize > 128 ? UInt32(raw.u16(at: 0x78)) : 0
            return lo | (hi << 16)
        }
        set {
            raw.putLE16(0x02, UInt16(newValue & 0xFFFF))
            if inodeSize > 128 { raw.putLE16(0x78, UInt16((newValue >> 16) & 0xFFFF)) }
        }
    }

    public var gid: UInt32 {
        get {
            let lo = UInt32(raw.u16(at: 0x18))
            let hi = inodeSize > 128 ? UInt32(raw.u16(at: 0x7A)) : 0
            return lo | (hi << 16)
        }
        set {
            raw.putLE16(0x18, UInt16(newValue & 0xFFFF))
            if inodeSize > 128 { raw.putLE16(0x7A, UInt16((newValue >> 16) & 0xFFFF)) }
        }
    }

    public var sizeLo: UInt32 {
        get { raw.u32(at: 0x04) }
        set { raw.putLE32(0x04, newValue) }
    }

    public var sizeHigh: UInt32 {
        get { raw.u32(at: 0x6C) }
        set { raw.putLE32(0x6C, newValue) }
    }

    public var size: UInt64 {
        get {
            if (mode & 0xF000) == UInt16(S_IFREG) {
                return UInt64(sizeLo) | (UInt64(sizeHigh) << 32)
            }
            return UInt64(sizeLo)
        }
        set {
            sizeLo = UInt32(newValue & 0xFFFF_FFFF)
            if (mode & 0xF000) == UInt16(S_IFREG) {
                sizeHigh = UInt32((newValue >> 32) & 0xFFFF_FFFF)
            } else {
                sizeHigh = 0
            }
        }
    }

    public var atimeRaw: UInt32 {
        get { raw.u32(at: 0x08) }
        set { raw.putLE32(0x08, newValue) }
    }

    public var ctimeRaw: UInt32 {
        get { raw.u32(at: 0x0C) }
        set { raw.putLE32(0x0C, newValue) }
    }

    public var mtimeRaw: UInt32 {
        get { raw.u32(at: 0x10) }
        set { raw.putLE32(0x10, newValue) }
    }

    public var dtime: UInt32 {
        get { raw.u32(at: 0x14) }
        set { raw.putLE32(0x14, newValue) }
    }

    public var linksCount: UInt16 {
        get { raw.u16(at: 0x1A) }
        set { raw.putLE16(0x1A, newValue) }
    }

    public var blocks512Lo: UInt32 {
        get { raw.u32(at: 0x1C) }
        set { raw.putLE32(0x1C, newValue) }
    }

    public var blocksHigh: UInt16 {
        get { inodeSize > 128 ? raw.u16(at: 0x74) : 0 }
        set { if inodeSize > 128 { raw.putLE16(0x74, newValue) } }
    }

    /// Raw i_blocks count (512-byte sectors, or filesystem blocks if huge_file).
    public var blocksCount: UInt64 {
        get { UInt64(blocks512Lo) | (UInt64(blocksHigh) << 32) }
        set {
            blocks512Lo = UInt32(newValue & 0xFFFF_FFFF)
            if inodeSize > 128 { blocksHigh = UInt16((newValue >> 32) & 0xFFFF) }
        }
    }

    public var flags: UInt32 {
        get { raw.u32(at: 0x20) }
        set { raw.putLE32(0x20, newValue) }
    }

    /// The 60-byte block map area (i_block[15]).
    public var iBlock: Data {
        get { raw.bytes(at: 0x28, count: 60) }
        set {
            let base = raw.index(raw.startIndex, offsetBy: 0x28)
            for (i, b) in newValue.enumerated() where i < 60 {
                raw[raw.index(base, offsetBy: i)] = b
            }
        }
    }

    public var generation: UInt32 {
        get { raw.u32(at: 0x64) }
        set { raw.putLE32(0x64, newValue) }
    }

    public var fileACL: UInt64 {
        get {
            let lo = UInt64(raw.u32(at: 0x68))
            let hi = inodeSize > 128 ? UInt64(raw.u16(at: 0x76)) : 0
            return lo | (hi << 32)
        }
        set {
            raw.putLE32(0x68, UInt32(newValue & 0xFFFF_FFFF))
            if inodeSize > 128 { raw.putLE16(0x76, UInt16((newValue >> 32) & 0xFFFF)) }
        }
    }

    /// Extra inode size field (bytes beyond the 128-byte legacy inode used).
    public var extraIsize: UInt16 {
        get { inodeSize > 128 ? raw.u16(at: 0x80) : 0 }
        set { if inodeSize > 128 { raw.putLE16(0x80, newValue) } }
    }

    public var checksumLo: UInt16 {
        get { raw.u16(at: 0x7C) }
        set { raw.putLE16(0x7C, newValue) }
    }

    public var checksumHi: UInt16 {
        get { (inodeSize > 128 && extraIsize >= 4) ? raw.u16(at: 0x82) : 0 }
        set { if inodeSize > 128 && extraIsize >= 4 { raw.putLE16(0x82, newValue) } }
    }

    public var hasChecksumHi: Bool {
        inodeSize > 128 && extraIsize >= 4
    }

    func extraField(_ offset: Int, requiredExtra: UInt16) -> UInt32 {
        guard inodeSize > 128, extraIsize >= requiredExtra, offset + 4 <= raw.count else { return 0 }
        return raw.u32(at: offset)
    }

    mutating func setExtraField(_ offset: Int, requiredExtra: UInt16, _ value: UInt32) {
        guard inodeSize > 128, extraIsize >= requiredExtra, offset + 4 <= raw.count else { return }
        raw.putLE32(offset, value)
    }

    private static func decodeTime(sec: UInt32, extra: UInt32) -> FSTime {
        let fullSec = Int64(sec) | (Int64(extra & 0x3) << 32)
        return FSTime(sec: fullSec, nsec: extra >> 2)
    }

    private static func encodeTime(_ t: FSTime) -> (UInt32, UInt32) {
        let sec = UInt64(bitPattern: t.sec)
        let lo = UInt32(sec & 0xFFFF_FFFF)
        let hi = UInt32((sec >> 32) & 0x3)
        let nsec = t.nsec & 0x3FFF_FFFF
        return (lo, (nsec << 2) | hi)
    }

    public var atime: FSTime {
        get { ExtInode.decodeTime(sec: atimeRaw, extra: extraField(0x8C, requiredExtra: 16)) }
        set {
            let (lo, extra) = ExtInode.encodeTime(newValue)
            atimeRaw = lo
            setExtraField(0x8C, requiredExtra: 16, extra)
        }
    }

    public var mtime: FSTime {
        get { ExtInode.decodeTime(sec: mtimeRaw, extra: extraField(0x88, requiredExtra: 12)) }
        set {
            let (lo, extra) = ExtInode.encodeTime(newValue)
            mtimeRaw = lo
            setExtraField(0x88, requiredExtra: 12, extra)
        }
    }

    public var ctime: FSTime {
        get { ExtInode.decodeTime(sec: ctimeRaw, extra: extraField(0x84, requiredExtra: 8)) }
        set {
            let (lo, extra) = ExtInode.encodeTime(newValue)
            ctimeRaw = lo
            setExtraField(0x84, requiredExtra: 8, extra)
        }
    }

    public var crtime: FSTime {
        get { ExtInode.decodeTime(sec: extraField(0x90, requiredExtra: 20), extra: extraField(0x94, requiredExtra: 24)) }
        set {
            let (lo, extra) = ExtInode.encodeTime(newValue)
            setExtraField(0x90, requiredExtra: 20, lo)
            setExtraField(0x94, requiredExtra: 24, extra)
        }
    }

    public var isDirectory: Bool { (mode & 0xF000) == UInt16(S_IFDIR) }
    public var isRegular: Bool { (mode & 0xF000) == UInt16(S_IFREG) }
    public var isSymlink: Bool { (mode & 0xF000) == UInt16(S_IFLNK) }
    public var hasExtents: Bool { flags & ExtInodeFlag.extents != 0 }
}
