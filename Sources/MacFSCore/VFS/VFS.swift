import Foundation
import Darwin

public struct FSTime: Equatable, Codable, Sendable {
    public var sec: Int64
    public var nsec: UInt32

    public init(sec: Int64, nsec: UInt32 = 0) {
        self.sec = sec
        self.nsec = nsec
    }

    public static let epoch = FSTime(sec: 0, nsec: 0)

    public static func now() -> FSTime {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return FSTime(sec: Int64(ts.tv_sec), nsec: UInt32(ts.tv_nsec))
    }
}

public struct FileAttr: Equatable, Sendable {
    public var ino: UInt64 = 0
    public var generation: UInt32 = 0
    /// Full POSIX st_mode, including the S_IFMT file type bits.
    public var mode: UInt16 = 0
    public var nlink: UInt32 = 1
    public var uid: UInt32 = 0
    public var gid: UInt32 = 0
    public var size: UInt64 = 0
    /// Allocated size in bytes (used by NFS `used`).
    public var allocatedSize: UInt64 = 0
    public var rdevMajor: UInt32 = 0
    public var rdevMinor: UInt32 = 0
    public var atime: FSTime = .epoch
    public var mtime: FSTime = .epoch
    public var ctime: FSTime = .epoch

    public init() {}

    public var fileTypeBits: UInt16 { mode & 0xF000 }
    public var isDirectory: Bool { fileTypeBits == UInt16(S_IFDIR) }
    public var isRegular: Bool { fileTypeBits == UInt16(S_IFREG) }
    public var isSymlink: Bool { fileTypeBits == UInt16(S_IFLNK) }
}

public struct FSStats: Equatable, Sendable {
    public var blockSize: UInt64
    public var totalBlocks: UInt64
    public var freeBlocks: UInt64
    public var availableBlocks: UInt64
    public var totalFiles: UInt64
    public var freeFiles: UInt64
    public var availableFiles: UInt64
    public var maxNameLength: UInt32
    public var fsid: UInt64

    public init(blockSize: UInt64, totalBlocks: UInt64, freeBlocks: UInt64, availableBlocks: UInt64,
                totalFiles: UInt64, freeFiles: UInt64, availableFiles: UInt64,
                maxNameLength: UInt32 = 255, fsid: UInt64 = 0) {
        self.blockSize = blockSize
        self.totalBlocks = totalBlocks
        self.freeBlocks = freeBlocks
        self.availableBlocks = availableBlocks
        self.totalFiles = totalFiles
        self.freeFiles = freeFiles
        self.availableFiles = availableFiles
        self.maxNameLength = maxNameLength
        self.fsid = fsid
    }
}

public struct DirEntry: Equatable, Sendable {
    public var name: String
    public var ino: UInt64
    public var cookie: UInt64
    public var fileType: UInt16

    public init(name: String, ino: UInt64, cookie: UInt64, fileType: UInt16) {
        self.name = name
        self.ino = ino
        self.cookie = cookie
        self.fileType = fileType
    }
}

public struct SetAttr: Sendable {
    public var mode: UInt16?
    public var uid: UInt32?
    public var gid: UInt32?
    public var size: UInt64?
    public var atime: FSTime?
    public var mtime: FSTime?
    public var setAtimeNow: Bool = false
    public var setMtimeNow: Bool = false
    public var ctime: FSTime?

    public init() {}
}

/// Filesystem operations required by the NFS front end. Implemented by
/// `ExtVolume` (ext2/3/4) and by any future backends.
public protocol FileSystemBackend: AnyObject {
    var isReadOnly: Bool { get }
    var volumeName: String { get }
    var volumeUUID: String { get }

    func statfs() throws -> FSStats
    func getattr(ino: UInt64) throws -> FileAttr
    func lookup(dir: UInt64, name: String) throws -> FileAttr
    func readlink(ino: UInt64) throws -> String
    func read(ino: UInt64, offset: UInt64, count: Int) throws -> Data
    /// Returns entries strictly after `after` (0 = from the beginning).
    func readdir(ino: UInt64, after: UInt64, maxEntries: Int, maxBytes: Int) throws -> (entries: [DirEntry], eof: Bool)

    func write(ino: UInt64, offset: UInt64, data: Data) throws -> (written: Int, attr: FileAttr)
    func create(dir: UInt64, name: String, mode: UInt16, uid: UInt32, gid: UInt32, exclusive: Bool) throws -> FileAttr
    func mkdir(dir: UInt64, name: String, mode: UInt16, uid: UInt32, gid: UInt32) throws -> FileAttr
    func symlink(dir: UInt64, name: String, target: String, uid: UInt32, gid: UInt32) throws -> FileAttr
    /// `isDirectory == true` → rmdir, otherwise unlink.
    func remove(dir: UInt64, name: String, isDirectory: Bool) throws -> FileAttr
    func rename(fromDir: UInt64, fromName: String, toDir: UInt64, toName: String) throws -> (fromDirAttr: FileAttr, toDirAttr: FileAttr)
    func setattr(ino: UInt64, changes: SetAttr) throws -> FileAttr
    func sync() throws
}
