import Foundation
import Darwin

public enum NFS3 {
    public static let program: UInt32 = 100003
    public static let version: UInt32 = 3

    // Procedures
    public static let procNull: UInt32 = 0
    public static let procGetattr: UInt32 = 1
    public static let procSetattr: UInt32 = 2
    public static let procLookup: UInt32 = 3
    public static let procAccess: UInt32 = 4
    public static let procReadlink: UInt32 = 5
    public static let procRead: UInt32 = 6
    public static let procWrite: UInt32 = 7
    public static let procCreate: UInt32 = 8
    public static let procMkdir: UInt32 = 9
    public static let procSymlink: UInt32 = 10
    public static let procMknod: UInt32 = 11
    public static let procRemove: UInt32 = 12
    public static let procRmdir: UInt32 = 13
    public static let procRename: UInt32 = 14
    public static let procLink: UInt32 = 15
    public static let procReaddir: UInt32 = 16
    public static let procReaddirplus: UInt32 = 17
    public static let procFsstat: UInt32 = 18
    public static let procFsinfo: UInt32 = 19
    public static let procPathconf: UInt32 = 20
    public static let procCommit: UInt32 = 21

    // Status codes
    public enum Status: UInt32 {
        case ok = 0
        case perm = 1
        case noent = 2
        case io = 5
        case nxio = 6
        case access = 13
        case exist = 17
        case xdev = 18
        case nodev = 19
        case notdir = 20
        case isdir = 21
        case invalid = 22
        case fbig = 27
        case nospc = 28
        case rofs = 30
        case mlink = 31
        case nametoolong = 63
        case notempty = 66
        case dquot = 69
        case stale = 70
        case remote = 71
        case badHandle = 10004
        case notSupp = 10006
        case tooSmall = 10008
        case serverFault = 10020
        case badType = 10021
    }

    // ftype3
    public static let typeReg: UInt32 = 1
    public static let typeDir: UInt32 = 2
    public static let typeBlk: UInt32 = 3
    public static let typeChr: UInt32 = 4
    public static let typeLnk: UInt32 = 5
    public static let typeSock: UInt32 = 6
    public static let typeFifo: UInt32 = 7

    // stable_how
    public static let unstable: UInt32 = 0
    public static let dataSync: UInt32 = 1
    public static let fileSync: UInt32 = 2

    // ACCESS bits
    public static let accessRead: UInt32 = 0x01
    public static let accessLookup: UInt32 = 0x02
    public static let accessModify: UInt32 = 0x04
    public static let accessExtend: UInt32 = 0x08
    public static let accessDelete: UInt32 = 0x10
    public static let accessExecute: UInt32 = 0x20

    // FSINFO properties
    public static let fsfLink: UInt32 = 0x0001
    public static let fsfSymlink: UInt32 = 0x0002
    public static let fsfHomogeneous: UInt32 = 0x0008
    public static let fsfCanSetTime: UInt32 = 0x0010

    // createhow3
    public static let createUnchecked: UInt32 = 0
    public static let createGuarded: UInt32 = 1
    public static let createExclusive: UInt32 = 2

    // time_how
    public static let timeDontChange: UInt32 = 0
    public static let timeSetToServer: UInt32 = 1
    public static let timeSetToClient: UInt32 = 2

    public static let writeVerf: Data = Data([0x4D, 0x41, 0x43, 0x46, 0x53, 0x4E, 0x46, 0x53]) // "MACFSNFS"
}

public enum Mount3 {
    public static let program: UInt32 = 100005
    public static let version: UInt32 = 3
    public static let procNull: UInt32 = 0
    public static let procMnt: UInt32 = 1
    public static let procDump: UInt32 = 2
    public static let procUmnt: UInt32 = 3
    public static let procUmntall: UInt32 = 4
    public static let procExport: UInt32 = 5

    public enum Status: UInt32 {
        case ok = 0
        case perm = 1
        case noent = 2
        case io = 5
        case access = 13
        case notdir = 20
        case invalid = 22
        case nameTooLong = 63
        case notSupp = 10004
        case serverFault = 10006
    }
}

/// Helpers for encoding NFSv3 wire types.
public enum NFSCodec {
    public static func ftype(fromMode mode: UInt16) -> UInt32 {
        switch mode & 0xF000 {
        case UInt16(S_IFREG): return NFS3.typeReg
        case UInt16(S_IFDIR): return NFS3.typeDir
        case UInt16(S_IFBLK): return NFS3.typeBlk
        case UInt16(S_IFCHR): return NFS3.typeChr
        case UInt16(S_IFLNK): return NFS3.typeLnk
        case UInt16(S_IFSOCK): return NFS3.typeSock
        case UInt16(S_IFIFO): return NFS3.typeFifo
        default: return NFS3.typeReg
        }
    }

    public static func ftype(fromDirEntryType t: UInt16) -> UInt32 {
        switch t {
        case 1: return NFS3.typeReg
        case 2: return NFS3.typeDir
        case 3: return NFS3.typeBlk
        case 4: return NFS3.typeChr
        case 5: return NFS3.typeLnk
        case 6: return NFS3.typeSock
        case 7: return NFS3.typeFifo
        default: return NFS3.typeReg
        }
    }

    public static func encodeAttr(_ attr: FileAttr, fsid: UInt64, into w: inout XDRWriter) {
        w.putUInt32(ftype(fromMode: attr.mode))
        w.putUInt32(UInt32(attr.mode))
        w.putUInt32(attr.nlink)
        w.putUInt32(attr.uid)
        w.putUInt32(attr.gid)
        w.putUInt64(attr.size)
        w.putUInt64(attr.allocatedSize)
        w.putUInt32(attr.rdevMajor)
        w.putUInt32(attr.rdevMinor)
        w.putUInt64(fsid)
        w.putUInt64(attr.ino)
        w.putUInt32(UInt32(truncatingIfNeeded: attr.atime.sec))
        w.putUInt32(attr.atime.nsec)
        w.putUInt32(UInt32(truncatingIfNeeded: attr.mtime.sec))
        w.putUInt32(attr.mtime.nsec)
        w.putUInt32(UInt32(truncatingIfNeeded: attr.ctime.sec))
        w.putUInt32(attr.ctime.nsec)
    }

    /// post_op_attr
    public static func encodePostOpAttr(_ attr: FileAttr?, fsid: UInt64, into w: inout XDRWriter) {
        guard let attr = attr else {
            w.putBool(false)
            return
        }
        w.putBool(true)
        encodeAttr(attr, fsid: fsid, into: &w)
    }

    /// pre_op_attr
    public static func encodePreOpAttr(_ attr: FileAttr?, into w: inout XDRWriter) {
        guard let attr = attr else {
            w.putBool(false)
            return
        }
        w.putBool(true)
        w.putUInt64(attr.size)
        w.putUInt32(UInt32(truncatingIfNeeded: attr.mtime.sec))
        w.putUInt32(attr.mtime.nsec)
        w.putUInt32(UInt32(truncatingIfNeeded: attr.ctime.sec))
        w.putUInt32(attr.ctime.nsec)
    }

    /// wcc_data: pre_op_attr dir + post_op_attr dir
    public static func encodeWcc(pre: FileAttr?, post: FileAttr?, fsid: UInt64, into w: inout XDRWriter) {
        encodePreOpAttr(pre, into: &w)
        encodePostOpAttr(post, fsid: fsid, into: &w)
    }

    /// Maps an error to an NFS status code.
    public static func status(for error: Error) -> NFS3.Status {
        if let fe = error as? FSError {
            switch fe.posixCode {
            case 0: return .ok
            case EPERM: return .perm
            case ENOENT: return .noent
            case EIO: return .io
            case ENXIO: return .nxio
            case EACCES: return .access
            case EEXIST: return .exist
            case EXDEV: return .xdev
            case ENODEV: return .nodev
            case ENOTDIR: return .notdir
            case EISDIR: return .isdir
            case EINVAL: return .invalid
            case EFBIG: return .fbig
            case ENOSPC: return .nospc
            case EROFS: return .rofs
            case EMLINK: return .mlink
            case ENAMETOOLONG: return .nametoolong
            case ENOTEMPTY: return .notempty
            case EDQUOT: return .dquot
            case ESTALE: return .stale
            case EREMOTE: return .remote
            case ENOTSUP, EOPNOTSUPP: return .notSupp
            default: return .io
            }
        }
        return .io
    }
}
