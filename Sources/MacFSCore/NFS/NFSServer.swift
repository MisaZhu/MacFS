import Foundation
import Darwin

/// Minimal NFSv3 / MOUNTv3 server over loopback TCP and UDP.
///
/// It exports a single `FileSystemBackend` at `/`. The server is used to
/// surface filesystems that macOS has no native driver for (ext2/3/4): the
/// privileged helper runs it in-process and mounts the loopback export with
/// `mount_nfs`.
public final class NFSServer: @unchecked Sendable {
    public let backend: FileSystemBackend
    public let exportPath: String

    public private(set) var nfsPort: UInt16 = 0
    public private(set) var mountPort: UInt16 = 0
    public private(set) var nfsUDPPort: UInt16 = 0
    public private(set) var mountUDPPort: UInt16 = 0

    private let stateLock = NSLock()
    private var running = false
    private var listenFDs: [Int32] = []
    private var clientFDs: Set<Int32> = []
    private var fsID: UInt64 = 0
    private let queue = DispatchQueue(label: "com.misa.MacFS.nfs", attributes: .concurrent)

    private static let fhMagic: UInt32 = 0x4D41_4346 // "MACF"
    private static let maxRecordBytes = 8 * 1024 * 1024
    private static let maxIOBytes = 1024 * 1024

    public init(backend: FileSystemBackend, exportPath: String = "/") {
        self.backend = backend
        self.exportPath = exportPath
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    public func start() throws {
        stateLock.lock()
        guard !running else { stateLock.unlock(); return }
        stateLock.unlock()

        fsID = (try? backend.statfs().fsid) ?? 0

        do {
            let tcpNFS = try Self.bindSocket(type: SOCK_STREAM, port: 0)
            let udpNFS: (fd: Int32, port: UInt16)
            if let samePort = try? Self.bindSocket(type: SOCK_DGRAM, port: tcpNFS.port) {
                udpNFS = samePort
            } else {
                udpNFS = try Self.bindSocket(type: SOCK_DGRAM, port: 0)
            }
            let tcpMount = try Self.bindSocket(type: SOCK_STREAM, port: 0)
            let udpMount: (fd: Int32, port: UInt16)
            if let samePort = try? Self.bindSocket(type: SOCK_DGRAM, port: tcpMount.port) {
                udpMount = samePort
            } else {
                udpMount = try Self.bindSocket(type: SOCK_DGRAM, port: 0)
            }
            nfsPort = tcpNFS.port
            nfsUDPPort = udpNFS.port
            mountPort = tcpMount.port
            mountUDPPort = udpMount.port

            stateLock.lock()
            running = true
            listenFDs = [tcpNFS.fd, udpNFS.fd, tcpMount.fd, udpMount.fd]
            stateLock.unlock()

            queue.async { [weak self] in self?.acceptLoop(fd: tcpNFS.fd) }
            queue.async { [weak self] in self?.udpLoop(fd: udpNFS.fd) }
            queue.async { [weak self] in self?.acceptLoop(fd: tcpMount.fd) }
            queue.async { [weak self] in self?.udpLoop(fd: udpMount.fd) }
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        let fds = listenFDs
        listenFDs = []
        let clients = Array(clientFDs)
        clientFDs.removeAll()
        stateLock.unlock()
        guard wasRunning || !fds.isEmpty else { return }
        for fd in fds { Darwin.close(fd) }
        for fd in clients {
            shutdown(fd, SHUT_RDWR)
        }
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private static func bindSocket(type: Int32, port: UInt16) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else {
            throw FSError(errno, "socket() failed")
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if type == SOCK_STREAM {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw FSError(err, "bind() failed on loopback")
        }
        if type == SOCK_STREAM {
            guard listen(fd, 64) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw FSError(err, "listen() failed")
            }
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw FSError(err, "getsockname() failed")
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    // MARK: - Transport loops

    private func acceptLoop(fd: Int32) {
        while isRunning {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            var one: Int32 = 1
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            stateLock.lock()
            if !running {
                stateLock.unlock()
                Darwin.close(client)
                break
            }
            clientFDs.insert(client)
            stateLock.unlock()
            queue.async { [weak self] in
                self?.serveConnection(client)
            }
        }
    }

    private func serveConnection(_ fd: Int32) {
        defer {
            stateLock.lock()
            clientFDs.remove(fd)
            stateLock.unlock()
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        while isRunning {
            guard let record = Self.readRecord(fd) else { break }
            if let reply = handleMessage(record) {
                if !Self.writeRecord(fd, reply) { break }
            }
        }
    }

    private func udpLoop(fd: Int32) {
        let bufferSize = 65536
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while isRunning {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                withUnsafeMutablePointer(to: &addr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, raw.baseAddress, bufferSize, 0, sa, &len)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            let message = Data(buffer[0..<n])
            guard let reply = handleMessage(message) else { continue }
            _ = reply.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &addr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, raw.baseAddress, raw.count, 0, sa, len)
                    }
                }
            }
        }
    }

    /// Reads one RPC record (RFC 5531 record marking) from a TCP stream.
    private static func readRecord(_ fd: Int32) -> Data? {
        var message = Data()
        while true {
            var raw: UInt32 = 0
            guard readExact(fd, &raw, 4) else { return nil }
            let header = UInt32(bigEndian: raw)
            let isLast = header & 0x8000_0000 != 0
            let length = Int(header & 0x7FFF_FFFF)
            guard length >= 0, message.count + length <= maxRecordBytes else { return nil }
            if length > 0 {
                var fragment = [UInt8](repeating: 0, count: length)
                guard readExact(fd, &fragment, length) else { return nil }
                message.append(contentsOf: fragment)
            }
            if isLast { return message }
        }
    }

    private static func writeRecord(_ fd: Int32, _ message: Data) -> Bool {
        var header = UInt32(0x8000_0000 | UInt32(message.count)).bigEndian
        if !writeExact(fd, &header, 4) { return false }
        if message.isEmpty { return true }
        return message.withUnsafeBytes { raw in
            writeExact(fd, raw.baseAddress!, raw.count)
        }
    }

    private static func readExact(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ length: Int) -> Bool {
        var done = 0
        while done < length {
            let n = read(fd, buffer + done, length - done)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            done += n
        }
        return true
    }

    private static func writeExact(_ fd: Int32, _ buffer: UnsafeRawPointer, _ length: Int) -> Bool {
        var done = 0
        while done < length {
            let n = write(fd, buffer + done, length - done)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            done += n
        }
        return true
    }

    // MARK: - RPC dispatch

    func handleMessage(_ message: Data) -> Data? {
        guard let call = try? RPCProtocol.parseCall(message) else { return nil }
        let args = message.suffix(from: call.argOffset)
        switch call.prog {
        case NFS3.program:
            guard call.vers == NFS3.version else {
                return progMismatchReply(xid: call.xid, low: NFS3.version, high: NFS3.version)
            }
            if call.proc == NFS3.procNull { return acceptedReply(xid: call.xid, Data()) }
            if call.proc > NFS3.procCommit { return procUnavailReply(xid: call.xid) }
            let results = handleNFS(proc: call.proc, args: Data(args), creds: call.creds)
            return acceptedReply(xid: call.xid, results)
        case Mount3.program:
            guard call.vers == Mount3.version else {
                return progMismatchReply(xid: call.xid, low: Mount3.version, high: Mount3.version)
            }
            if call.proc == Mount3.procNull { return acceptedReply(xid: call.xid, Data()) }
            if call.proc > Mount3.procExport { return procUnavailReply(xid: call.xid) }
            let results = handleMount(proc: call.proc, args: Data(args))
            return acceptedReply(xid: call.xid, results)
        default:
            return progUnavailReply(xid: call.xid)
        }
    }

    private func acceptedReply(xid: UInt32, _ results: Data) -> Data {
        return RPCProtocol.acceptedReply(xid: xid, results: results)
    }

    private func progUnavailReply(xid: UInt32) -> Data {
        return RPCProtocol.acceptedReply(xid: xid, results: Data(), acceptStat: RPCProtocol.progUnavail)
    }

    private func procUnavailReply(xid: UInt32) -> Data {
        return RPCProtocol.acceptedReply(xid: xid, results: Data(), acceptStat: RPCProtocol.procUnavail)
    }

    private func progMismatchReply(xid: UInt32, low: UInt32, high: UInt32) -> Data {
        var w = XDRWriter()
        w.putUInt32(low)
        w.putUInt32(high)
        return RPCProtocol.acceptedReply(xid: xid, results: Data(), acceptStat: RPCProtocol.progMismatch, extra: w.data)
    }

    private func garbageReply(xid: UInt32) -> Data {
        return RPCProtocol.acceptedReply(xid: xid, results: Data(), acceptStat: RPCProtocol.garbageArgs)
    }

    // MARK: - File handles

    private func makeFH(_ attr: FileAttr) -> Data {
        var w = XDRWriter()
        w.putUInt64(attr.ino)
        w.putUInt32(attr.generation)
        w.putUInt32(Self.fhMagic)
        return w.data
    }

    private func makeFH(ino: UInt64, generation: UInt32) -> Data {
        var w = XDRWriter()
        w.putUInt64(ino)
        w.putUInt32(generation)
        w.putUInt32(Self.fhMagic)
        return w.data
    }

    private func parseFH(_ data: Data) -> (ino: UInt64, generation: UInt32)? {
        guard data.count == 16 else { return nil }
        var r = XDRReader(data)
        guard let ino = try? r.getUInt64(), let gen = try? r.getUInt32(),
              let magic = try? r.getUInt32(), magic == Self.fhMagic else { return nil }
        return (ino, gen)
    }

    /// Resolves a file handle to current attributes, validating the generation.
    private func resolve(_ fh: (ino: UInt64, generation: UInt32)) throws -> FileAttr {
        let attr = try backend.getattr(ino: fh.ino)
        if attr.generation != fh.generation {
            throw FSError(ESTALE, "stale file handle")
        }
        return attr
    }

    private func statusFromError(_ error: Error) -> NFS3.Status {
        return NFSCodec.status(for: error)
    }

    // MARK: - NFSv3 procedures

    private func handleNFS(proc: UInt32, args: Data, creds: RPCCredentials) -> Data {
        var r = XDRReader(args)
        do {
            switch proc {
            case NFS3.procGetattr:
                let fhData = try r.getOpaque()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodeAttr(attr, fsid: fsID, into: &w)
                return w.data

            case NFS3.procSetattr:
                return try handleSetattr(&r, creds: creds)

            case NFS3.procLookup:
                let fhData = try r.getOpaque()
                let name = try r.getString()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let dirAttr = try resolve(fh)
                let child = try backend.lookup(dir: dirAttr.ino, name: name)
                let dirAfter = try? backend.getattr(ino: dirAttr.ino)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                w.putOpaque(makeFH(child))
                NFSCodec.encodePostOpAttr(child, fsid: fsID, into: &w)
                NFSCodec.encodePostOpAttr(dirAfter, fsid: fsID, into: &w)
                return w.data

            case NFS3.procAccess:
                let fhData = try r.getOpaque()
                let requested = try r.getUInt32()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                return accessReply(attr: attr, requested: requested)

            case NFS3.procReadlink:
                let fhData = try r.getOpaque()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                let target = try backend.readlink(ino: fh.ino)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
                w.putString(target)
                return w.data

            case NFS3.procRead:
                let fhData = try r.getOpaque()
                let offset = try r.getUInt64()
                let count = Int(try r.getUInt32())
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                let clamped = min(count, Self.maxIOBytes)
                let data = try backend.read(ino: fh.ino, offset: offset, count: clamped)
                let after = (try? backend.getattr(ino: fh.ino)) ?? attr
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodePostOpAttr(after, fsid: fsID, into: &w)
                w.putUInt32(UInt32(data.count))
                let eof = offset + UInt64(data.count) >= after.size
                w.putBool(eof)
                w.putOpaque(data)
                return w.data

            case NFS3.procWrite:
                return try handleWrite(&r)

            case NFS3.procCreate:
                return try handleCreate(&r, creds: creds)

            case NFS3.procMkdir:
                return try handleMkdir(&r, creds: creds)

            case NFS3.procSymlink:
                return try handleSymlink(&r, creds: creds)

            case NFS3.procMknod:
                return failureReply(proc: proc, status: .notSupp)

            case NFS3.procRemove, NFS3.procRmdir:
                let fhData = try r.getOpaque()
                let name = try r.getString()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let dirAttr = try resolve(fh)
                let before = try? backend.getattr(ino: dirAttr.ino)
                let after = try backend.remove(dir: dirAttr.ino, name: name, isDirectory: proc == NFS3.procRmdir)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodeWcc(pre: before, post: after, fsid: fsID, into: &w)
                return w.data

            case NFS3.procRename:
                let fromFhData = try r.getOpaque()
                let fromName = try r.getString()
                let toFhData = try r.getOpaque()
                let toName = try r.getString()
                guard let fromFh = parseFH(fromFhData), let toFh = parseFH(toFhData) else {
                    return failureReply(proc: proc, status: .badHandle)
                }
                let fromDir = try resolve(fromFh)
                let toDir = try resolve(toFh)
                let fromBefore = try? backend.getattr(ino: fromDir.ino)
                let toBefore = try? backend.getattr(ino: toDir.ino)
                let (fromAfter, toAfter) = try backend.rename(fromDir: fromDir.ino, fromName: fromName,
                                                              toDir: toDir.ino, toName: toName)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodeWcc(pre: fromBefore, post: fromAfter, fsid: fsID, into: &w)
                NFSCodec.encodeWcc(pre: toBefore, post: toAfter, fsid: fsID, into: &w)
                return w.data

            case NFS3.procLink:
                return failureReply(proc: proc, status: .notSupp)

            case NFS3.procReaddir:
                return try handleReaddir(&r, plus: false, proc: proc)

            case NFS3.procReaddirplus:
                return try handleReaddir(&r, plus: true, proc: proc)

            case NFS3.procFsstat:
                let fhData = try r.getOpaque()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                let st = try backend.statfs()
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
                w.putUInt64(st.blockSize * st.totalBlocks)
                w.putUInt64(st.blockSize * st.freeBlocks)
                w.putUInt64(st.blockSize * st.availableBlocks)
                w.putUInt64(st.totalFiles)
                w.putUInt64(st.freeFiles)
                w.putUInt64(st.availableFiles)
                w.putUInt32(0) // invarsec
                return w.data

            case NFS3.procFsinfo:
                let fhData = try r.getOpaque()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
                w.putUInt32(65536)   // rtmax
                w.putUInt32(65536)   // rtpref
                w.putUInt32(4096)    // rtmult
                w.putUInt32(65536)   // wtmax
                w.putUInt32(65536)   // wtpref
                w.putUInt32(4096)    // wtmult
                w.putUInt32(4096)    // dtpref
                w.putUInt64(0x0000_7FFF_FFFF_FFFF) // maxfilesize
                w.putUInt32(0)       // time_delta.seconds
                w.putUInt32(1)       // time_delta.nseconds
                var props = NFS3.fsfLink | NFS3.fsfSymlink | NFS3.fsfHomogeneous
                if !backend.isReadOnly { props |= NFS3.fsfCanSetTime }
                w.putUInt32(props)
                return w.data

            case NFS3.procPathconf:
                let fhData = try r.getOpaque()
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                let st = try backend.statfs()
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
                w.putUInt32(32000)              // linkmax
                w.putUInt32(st.maxNameLength)   // name_max
                w.putBool(false)                // no_trunc
                w.putBool(false)                // chown_restricted
                w.putBool(false)                // case_insensitive
                w.putBool(true)                 // case_preserving
                return w.data

            case NFS3.procCommit:
                let fhData = try r.getOpaque()
                _ = try r.getUInt64()  // offset
                _ = try r.getUInt32()  // count
                guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
                let attr = try resolve(fh)
                try? backend.sync()
                var w = XDRWriter()
                w.putUInt32(NFS3.Status.ok.rawValue)
                NFSCodec.encodeWcc(pre: attr, post: try? backend.getattr(ino: fh.ino), fsid: fsID, into: &w)
                w.putFixedOpaque(NFS3.writeVerf)
                return w.data

            default:
                return failureReply(proc: proc, status: .notSupp)
            }
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    /// Encodes a failure reply including the trailing fields required by the
    /// procedure's `*3resfail` definition (wcc_data, post_op_attr, ...).
    private func failureReply(proc: UInt32, status: NFS3.Status, preDir: FileAttr? = nil) -> Data {
        var w = XDRWriter()
        w.putUInt32(status.rawValue)
        switch proc {
        case NFS3.procSetattr, NFS3.procWrite, NFS3.procCreate, NFS3.procMkdir, NFS3.procSymlink,
             NFS3.procMknod, NFS3.procRemove, NFS3.procRmdir:
            NFSCodec.encodeWcc(pre: preDir, post: nil, fsid: fsID, into: &w)
        case NFS3.procRename:
            NFSCodec.encodeWcc(pre: preDir, post: nil, fsid: fsID, into: &w)
            NFSCodec.encodeWcc(pre: nil, post: nil, fsid: fsID, into: &w)
        case NFS3.procLink:
            NFSCodec.encodePostOpAttr(nil, fsid: fsID, into: &w)
            NFSCodec.encodeWcc(pre: preDir, post: nil, fsid: fsID, into: &w)
        case NFS3.procCommit:
            NFSCodec.encodeWcc(pre: preDir, post: nil, fsid: fsID, into: &w)
        case NFS3.procRead, NFS3.procReadlink, NFS3.procAccess, NFS3.procReaddir, NFS3.procReaddirplus,
             NFS3.procFsstat, NFS3.procFsinfo, NFS3.procPathconf, NFS3.procLookup:
            NFSCodec.encodePostOpAttr(nil, fsid: fsID, into: &w)
        default:
            break
        }
        return w.data
    }

    private func accessReply(attr: FileAttr, requested: UInt32) -> Data {
        var allowed: UInt32 = 0
        if attr.isDirectory {
            allowed = NFS3.accessRead | NFS3.accessLookup | NFS3.accessExecute | NFS3.accessDelete
            if !backend.isReadOnly {
                allowed |= NFS3.accessModify | NFS3.accessExtend
            }
        } else if attr.isSymlink {
            allowed = NFS3.accessRead
        } else {
            allowed = NFS3.accessRead | NFS3.accessExecute
            if !backend.isReadOnly {
                allowed |= NFS3.accessModify | NFS3.accessExtend
            }
        }
        var w = XDRWriter()
        w.putUInt32(NFS3.Status.ok.rawValue)
        NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
        w.putUInt32(requested & allowed)
        return w.data
    }

    private struct Sattr3 {
        var mode: UInt16?
        var uid: UInt32?
        var gid: UInt32?
        var size: UInt64?
        var atime: FSTime?
        var mtime: FSTime?
        var setAtimeNow = false
        var setMtimeNow = false
    }

    private func parseSattr3(_ r: inout XDRReader) throws -> Sattr3 {
        var s = Sattr3()
        // Each optional attribute is an XDR discriminated union: the value is
        // only present on the wire when the preceding boolean is true.
        let hasMode = try r.getBool()
        let modeVal = hasMode ? try r.getUInt32() : 0
        let hasUID = try r.getBool()
        let uidVal = hasUID ? try r.getUInt32() : 0
        let hasGID = try r.getBool()
        let gidVal = hasGID ? try r.getUInt32() : 0
        let hasSize = try r.getBool()
        let sizeVal = hasSize ? try r.getUInt64() : 0
        let atimeHow = try r.getUInt32()
        if atimeHow == NFS3.timeSetToClient {
            let sec = try r.getUInt32()
            let nsec = try r.getUInt32()
            s.atime = FSTime(sec: Int64(sec), nsec: nsec)
        } else if atimeHow == NFS3.timeSetToServer {
            s.setAtimeNow = true
        }
        let mtimeHow = try r.getUInt32()
        if mtimeHow == NFS3.timeSetToClient {
            let sec = try r.getUInt32()
            let nsec = try r.getUInt32()
            s.mtime = FSTime(sec: Int64(sec), nsec: nsec)
        } else if mtimeHow == NFS3.timeSetToServer {
            s.setMtimeNow = true
        }
        if hasMode { s.mode = UInt16(modeVal & 0o7777) }
        if hasUID { s.uid = uidVal }
        if hasGID { s.gid = gidVal }
        if hasSize { s.size = sizeVal }
        return s
    }

    private func handleSetattr(_ r: inout XDRReader, creds: RPCCredentials) throws -> Data {
        let proc = NFS3.procSetattr
        let fhData = try r.getOpaque()
        let sattr = try parseSattr3(&r)
        let hasGuard = try r.getBool()
        let guardSec: UInt32 = hasGuard ? try r.getUInt32() : 0
        let guardNsec: UInt32 = hasGuard ? try r.getUInt32() : 0
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let before = try resolve(fh)
            if hasGuard {
                let g = FSTime(sec: Int64(guardSec), nsec: guardNsec)
                if g.sec != before.ctime.sec || g.nsec != before.ctime.nsec {
                    return failureReply(proc: proc, status: .notSupp, preDir: before)
                }
            }
            var changes = SetAttr()
            changes.mode = sattr.mode
            changes.uid = sattr.uid
            changes.gid = sattr.gid
            changes.size = sattr.size
            changes.atime = sattr.atime
            changes.mtime = sattr.mtime
            changes.setAtimeNow = sattr.setAtimeNow
            changes.setMtimeNow = sattr.setMtimeNow
            let attr = try backend.setattr(ino: fh.ino, changes: changes)
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            NFSCodec.encodeWcc(pre: before, post: attr, fsid: fsID, into: &w)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    private func handleWrite(_ r: inout XDRReader) throws -> Data {
        let proc = NFS3.procWrite
        let fhData = try r.getOpaque()
        let offset = try r.getUInt64()
        let count = Int(try r.getUInt32())
        let stable = try r.getUInt32()
        let data = try r.getOpaque()
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let before = try resolve(fh)
            if backend.isReadOnly {
                return failureReply(proc: proc, status: .rofs, preDir: before)
            }
            let payload = count < data.count ? data.prefix(count) : data
            let (written, attr) = try backend.write(ino: fh.ino, offset: offset, data: Data(payload))
            var committed = stable
            if stable != NFS3.unstable {
                try backend.sync()
            } else {
                committed = NFS3.unstable
            }
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            NFSCodec.encodeWcc(pre: before, post: attr, fsid: fsID, into: &w)
            w.putUInt32(UInt32(written))
            w.putUInt32(committed)
            w.putFixedOpaque(NFS3.writeVerf)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    private func handleCreate(_ r: inout XDRReader, creds: RPCCredentials) throws -> Data {
        let proc = NFS3.procCreate
        let fhData = try r.getOpaque()
        let name = try r.getString()
        let how = try r.getUInt32()
        var sattr = Sattr3()
        if how == NFS3.createUnchecked || how == NFS3.createGuarded {
            sattr = try parseSattr3(&r)
        } else if how == NFS3.createExclusive {
            _ = try r.getFixedOpaque(8)
        } else {
            return failureReply(proc: proc, status: .invalid)
        }
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let dirAttr = try resolve(fh)
            let before = try? backend.getattr(ino: dirAttr.ino)
            let mode: UInt16 = 0o644
            let attr = try backend.create(dir: dirAttr.ino, name: name,
                                          mode: (sattr.mode ?? mode),
                                          uid: sattr.uid ?? creds.uid,
                                          gid: sattr.gid ?? creds.gid,
                                          exclusive: how != NFS3.createUnchecked)
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            w.putBool(true)
            w.putOpaque(makeFH(attr))
            NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
            NFSCodec.encodeWcc(pre: before, post: try? backend.getattr(ino: dirAttr.ino), fsid: fsID, into: &w)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    private func handleMkdir(_ r: inout XDRReader, creds: RPCCredentials) throws -> Data {
        let proc = NFS3.procMkdir
        let fhData = try r.getOpaque()
        let name = try r.getString()
        let sattr = try parseSattr3(&r)
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let dirAttr = try resolve(fh)
            let before = try? backend.getattr(ino: dirAttr.ino)
            let mode: UInt16 = sattr.mode ?? 0o755
            let attr = try backend.mkdir(dir: dirAttr.ino, name: name, mode: mode,
                                         uid: sattr.uid ?? creds.uid, gid: sattr.gid ?? creds.gid)
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            w.putBool(true)
            w.putOpaque(makeFH(attr))
            NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
            NFSCodec.encodeWcc(pre: before, post: try? backend.getattr(ino: dirAttr.ino), fsid: fsID, into: &w)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    private func handleSymlink(_ r: inout XDRReader, creds: RPCCredentials) throws -> Data {
        let proc = NFS3.procSymlink
        let fhData = try r.getOpaque()
        let name = try r.getString()
        let sattr = try parseSattr3(&r)
        let target = try r.getString()
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let dirAttr = try resolve(fh)
            let before = try? backend.getattr(ino: dirAttr.ino)
            let attr = try backend.symlink(dir: dirAttr.ino, name: name, target: target,
                                           uid: sattr.uid ?? creds.uid, gid: sattr.gid ?? creds.gid)
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            w.putBool(true)
            w.putOpaque(makeFH(attr))
            NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
            NFSCodec.encodeWcc(pre: before, post: try? backend.getattr(ino: dirAttr.ino), fsid: fsID, into: &w)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    private func handleReaddir(_ r: inout XDRReader, plus: Bool, proc: UInt32) throws -> Data {
        let fhData = try r.getOpaque()
        let cookie = try r.getUInt64()
        _ = try r.getFixedOpaque(8) // cookieverf
        let dircount: UInt32
        let maxcount: UInt32
        if plus {
            dircount = try r.getUInt32()
            maxcount = try r.getUInt32()
        } else {
            maxcount = try r.getUInt32()
            dircount = maxcount
        }
        guard let fh = parseFH(fhData) else { return failureReply(proc: proc, status: .badHandle) }
        do {
            let dirAttr = try resolve(fh)
            let budget = Int(min(max(maxcount, dircount), 512 * 1024))
            let (entries, backendEOF) = try backend.readdir(ino: fh.ino, after: cookie,
                                                            maxEntries: 1024, maxBytes: budget)
            var w = XDRWriter()
            w.putUInt32(NFS3.Status.ok.rawValue)
            NFSCodec.encodePostOpAttr(dirAttr, fsid: fsID, into: &w)
            w.putFixedOpaque(Data(count: 8)) // cookieverf
            var used = 0
            var truncated = false
            for e in entries {
                let nameLen = e.name.utf8.count
                let paddedName = (nameLen + 3) & ~3
                var entrySize = 4 + 8 + 4 + paddedName + 8
                var attr: FileAttr?
                if plus {
                    attr = try? backend.getattr(ino: e.ino)
                    entrySize += 4 + (attr != nil ? 84 : 0) + 4 + 4 + 16
                }
                if used + entrySize > budget && used > 0 {
                    truncated = true
                    break
                }
                w.putBool(true)
                w.putUInt64(e.ino)
                w.putString(e.name)
                w.putUInt64(e.cookie)
                if plus {
                    NFSCodec.encodePostOpAttr(attr, fsid: fsID, into: &w)
                    if let attr = attr {
                        w.putBool(true)
                        w.putOpaque(makeFH(attr))
                    } else {
                        w.putBool(false)
                    }
                }
                used += entrySize
            }
            w.putBool(false) // end of entry list
            w.putBool(backendEOF && !truncated)
            return w.data
        } catch {
            return failureReply(proc: proc, status: statusFromError(error))
        }
    }

    // MARK: - MOUNTv3 procedures

    private func handleMount(proc: UInt32, args: Data) -> Data {
        var r = XDRReader(args)
        do {
            switch proc {
            case Mount3.procMnt:
                _ = try r.getString()
                let root = try backend.getattr(ino: 2)
                var w = XDRWriter()
                w.putUInt32(Mount3.Status.ok.rawValue)
                w.putOpaque(makeFH(root))
                w.putUInt32(2)
                w.putUInt32(RPCProtocol.authUnix)
                w.putUInt32(RPCProtocol.authNone)
                return w.data

            case Mount3.procDump:
                var w = XDRWriter()
                w.putBool(false)
                return w.data

            case Mount3.procUmnt:
                _ = try r.getString()
                var w = XDRWriter()
                w.putUInt32(Mount3.Status.ok.rawValue)
                return w.data

            case Mount3.procUmntall:
                return Data()

            case Mount3.procExport:
                var w = XDRWriter()
                w.putBool(true)
                w.putString(exportPath)
                w.putBool(false) // empty groups list
                w.putBool(false) // end of export list
                return w.data

            default:
                var w = XDRWriter()
                w.putUInt32(Mount3.Status.notSupp.rawValue)
                return w.data
            }
        } catch {
            var w = XDRWriter()
            w.putUInt32(Mount3.Status.serverFault.rawValue)
            return w.data
        }
    }
}
