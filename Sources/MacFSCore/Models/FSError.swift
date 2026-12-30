import Foundation

/// Errors thrown by the filesystem layer. `posixCode` carries an errno value
/// that is mapped onto NFS status codes by the server.
public struct FSError: Error, CustomStringConvertible, Sendable {
    public let posixCode: Int32
    public let message: String

    public init(_ posixCode: Int32, _ message: String) {
        self.posixCode = posixCode
        self.message = message
    }

    public var description: String { "FSError(\(posixCode)): \(message)" }

    public static func io(_ message: String) -> FSError { FSError(EIO, message) }
    public static let noEnt = FSError(ENOENT, "No such file or directory")
    public static let notDir = FSError(ENOTDIR, "Not a directory")
    public static let isDir = FSError(EISDIR, "Is a directory")
    public static let notEmpty = FSError(ENOTEMPTY, "Directory not empty")
    public static let exists = FSError(EEXIST, "File exists")
    public static let notSupported = FSError(ENOTSUP, "Operation not supported")
    public static let readOnly = FSError(EROFS, "Read-only file system")
    public static let invalidName = FSError(EINVAL, "Invalid name")
    public static let tooLong = FSError(ENAMETOOLONG, "Name too long")
    public static let noSpace = FSError(ENOSPC, "No space left on device")
    public static let invalid = FSError(EINVAL, "Invalid argument")
    public static let stale = FSError(ESTALE, "Stale file handle")
    public static let access = FSError(EACCES, "Permission denied")
    public static let notEmptyDir = FSError(ENOTEMPTY, "Directory not empty")
    public static let loop = FSError(ELOOP, "Too many levels of symbolic links")
}

/// Small helpers for decoding little-endian integers out of byte buffers.
public extension Data {
    func u8(at offset: Int) -> UInt8 {
        return self[self.index(self.startIndex, offsetBy: offset)]
    }

    func u16(at offset: Int) -> UInt16 {
        let base = self.index(self.startIndex, offsetBy: offset)
        return UInt16(self[base]) | (UInt16(self[self.index(base, offsetBy: 1)]) << 8)
    }

    func u32(at offset: Int) -> UInt32 {
        let base = self.index(self.startIndex, offsetBy: offset)
        var v: UInt32 = 0
        for i in 0..<4 {
            v |= UInt32(self[self.index(base, offsetBy: i)]) << UInt32(i * 8)
        }
        return v
    }

    func u64(at offset: Int) -> UInt64 {
        let lo = UInt64(u32(at: offset))
        let hi = UInt64(u32(at: offset + 4))
        return lo | (hi << 32)
    }

    func bytes(at offset: Int, count: Int) -> Data {
        let start = self.index(self.startIndex, offsetBy: offset)
        let end = self.index(start, offsetBy: count)
        return self[start..<end]
    }
}

public extension Data {
    mutating func putLE16(_ offset: Int, _ value: UInt16) {
        let base = self.index(self.startIndex, offsetBy: offset)
        self[base] = UInt8(value & 0xFF)
        self[self.index(base, offsetBy: 1)] = UInt8((value >> 8) & 0xFF)
    }

    mutating func putLE32(_ offset: Int, _ value: UInt32) {
        let base = self.index(self.startIndex, offsetBy: offset)
        for i in 0..<4 {
            self[self.index(base, offsetBy: i)] = UInt8((value >> UInt32(i * 8)) & 0xFF)
        }
    }

    mutating func putLE64(_ offset: Int, _ value: UInt64) {
        putLE32(offset, UInt32(value & 0xFFFF_FFFF))
        putLE32(offset + 4, UInt32((value >> 32) & 0xFFFF_FFFF))
    }
}
