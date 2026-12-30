import Foundation
import Testing
@testable import MacFSCore

/// Minimal RPC/NFS client used to exercise `NFSServer` in-process.
final class TestRPCClient {
    let fd: Int32
    private var nextXid: UInt32 = 1

    struct Reply {
        let xid: UInt32
        let acceptStat: UInt32
        let body: Data
    }

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SkipTest("socket() failed") }
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw SkipTest("connect() failed: \(err)")
        }
    }

    deinit {
        Darwin.close(fd)
    }

    func call(prog: UInt32, vers: UInt32, proc: UInt32, args: Data = Data()) throws -> Reply {
        let xid = nextXid
        nextXid += 1
        let msg = TestRPCClient.buildCall(xid: xid, prog: prog, vers: vers, proc: proc, args: args)
        try sendRecord(msg)
        let raw = try readRecord()
        return try TestRPCClient.parseReply(raw)
    }

    func callMount(proc: UInt32, args: Data = Data(), vers: UInt32 = Mount3.version) throws -> Reply {
        return try call(prog: Mount3.program, vers: vers, proc: proc, args: args)
    }

    func callNFS(proc: UInt32, args: Data = Data(), vers: UInt32 = NFS3.version) throws -> Reply {
        return try call(prog: NFS3.program, vers: vers, proc: proc, args: args)
    }

    static func buildCall(xid: UInt32, prog: UInt32, vers: UInt32, proc: UInt32, args: Data) -> Data {
        var w = XDRWriter()
        w.putUInt32(xid)
        w.putUInt32(RPCProtocol.call)
        w.putUInt32(RPCProtocol.version)
        w.putUInt32(prog)
        w.putUInt32(vers)
        w.putUInt32(proc)
        var cred = XDRWriter()
        cred.putUInt32(0)            // stamp
        cred.putString("macfs-test") // machinename
        cred.putUInt32(501)          // uid
        cred.putUInt32(20)           // gid
        cred.putUInt32(0)            // gids count
        w.putUInt32(RPCProtocol.authUnix)
        w.putOpaque(cred.data)
        w.putUInt32(RPCProtocol.authNone)
        w.putUInt32(0)
        w.append(args)
        return w.data
    }

    static func parseReply(_ data: Data) throws -> Reply {
        var r = XDRReader(data)
        let xid = try r.getUInt32()
        let msgType = try r.getUInt32()
        #expect(msgType == RPCProtocol.reply)
        let replyStat = try r.getUInt32()
        #expect(replyStat == RPCProtocol.msgAccepted)
        _ = try r.getUInt32() // verf flavor
        let verfLen = Int(try r.getUInt32())
        try r.skip(verfLen)
        let acceptStat = try r.getUInt32()
        let offset = data.count - r.remaining
        return Reply(xid: xid, acceptStat: acceptStat, body: Data(data[offset...]))
    }

    private func sendRecord(_ message: Data) throws {
        var header = UInt32(0x8000_0000 | UInt32(message.count)).bigEndian
        var out = Data(bytes: &header, count: 4)
        out.append(message)
        try out.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n <= 0 { throw SkipTest("write failed") }
                done += n
            }
        }
    }

    private func readRecord() throws -> Data {
        var message = Data()
        while true {
            var raw: UInt32 = 0
            guard readExact(&raw, 4) else { throw SkipTest("read header failed") }
            let header = UInt32(bigEndian: raw)
            let isLast = header & 0x8000_0000 != 0
            let length = Int(header & 0x7FFF_FFFF)
            if length > 0 {
                var fragment = [UInt8](repeating: 0, count: length)
                guard readExact(&fragment, length) else { throw SkipTest("read body failed") }
                message.append(contentsOf: fragment)
            }
            if isLast { return message }
        }
    }

    private func readExact(_ buffer: UnsafeMutableRawPointer, _ length: Int) -> Bool {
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

    static func udpCall(port: UInt16, message: Data) throws -> Data {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw SkipTest("udp socket() failed") }
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let sent = message.withUnsafeBytes { raw -> Int in
            withUnsafePointer(to: &addr) { ap in
                ap.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == message.count else { throw SkipTest("udp sendto failed: \(errno)") }
        var buf = [UInt8](repeating: 0, count: 65536)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bufSize = buf.count
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            withUnsafeMutablePointer(to: &from) { fp in
                fp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, raw.baseAddress, bufSize, 0, $0, &len)
                }
            }
        }
        guard n > 0 else { throw SkipTest("udp recvfrom failed: \(errno)") }
        return Data(buf[0..<n])
    }
}

// MARK: - Wire decoding helpers

struct DecodedAttr {
    var type: UInt32
    var mode: UInt32
    var nlink: UInt32
    var uid: UInt32
    var gid: UInt32
    var size: UInt64
    var used: UInt64
    var fsid: UInt64
    var fileid: UInt64
    var mtimeSec: UInt32
    var ctimeSec: UInt32
}

enum NFSWire {
    static func decodeAttr(_ r: inout XDRReader) throws -> DecodedAttr {
        let type = try r.getUInt32()
        let mode = try r.getUInt32()
        let nlink = try r.getUInt32()
        let uid = try r.getUInt32()
        let gid = try r.getUInt32()
        let size = try r.getUInt64()
        let used = try r.getUInt64()
        _ = try r.getUInt32()
        _ = try r.getUInt32()
        let fsid = try r.getUInt64()
        let fileid = try r.getUInt64()
        let atimeSec = try r.getUInt32()
        _ = try r.getUInt32()
        let mtimeSec = try r.getUInt32()
        _ = try r.getUInt32()
        let ctimeSec = try r.getUInt32()
        _ = try r.getUInt32()
        _ = atimeSec
        return DecodedAttr(type: type, mode: mode, nlink: nlink, uid: uid, gid: gid, size: size,
                          used: used, fsid: fsid, fileid: fileid, mtimeSec: mtimeSec, ctimeSec: ctimeSec)
    }

    @discardableResult
    static func skipPostOpAttr(_ r: inout XDRReader) throws -> Bool {
        let has = try r.getBool()
        if has { _ = try r.getFixedOpaque(84) }
        return has
    }

    /// pre_op_attr: bool + (size, mtime, ctime) = 24 bytes when present.
    @discardableResult
    static func skipPreOpAttr(_ r: inout XDRReader) throws -> Bool {
        let has = try r.getBool()
        if has { _ = try r.getFixedOpaque(24) }
        return has
    }

    /// wcc_data: pre_op_attr + post_op_attr.
    static func skipWcc(_ r: inout XDRReader) throws {
        _ = try skipPreOpAttr(&r)
        _ = try skipPostOpAttr(&r)
    }

    /// Optional attributes sent in sattr3, mirroring RFC 1813 unions: a value
    /// is only encoded when the corresponding option is non-nil.
    struct SattrSpec {
        var mode: UInt16? = nil
        var uid: UInt32? = nil
        var gid: UInt32? = nil
        var size: UInt64? = nil
        var atime: (sec: UInt32, nsec: UInt32)? = nil
        var mtime: (sec: UInt32, nsec: UInt32)? = nil
        var setAtimeNow = false
        var setMtimeNow = false
    }

    static func putSattr(_ w: inout XDRWriter, _ s: SattrSpec = SattrSpec()) {
        if let m = s.mode { w.putBool(true); w.putUInt32(UInt32(m)) } else { w.putBool(false) }
        if let u = s.uid { w.putBool(true); w.putUInt32(u) } else { w.putBool(false) }
        if let g = s.gid { w.putBool(true); w.putUInt32(g) } else { w.putBool(false) }
        if let sz = s.size { w.putBool(true); w.putUInt64(sz) } else { w.putBool(false) }
        if let a = s.atime {
            w.putUInt32(NFS3.timeSetToClient); w.putUInt32(a.sec); w.putUInt32(a.nsec)
        } else if s.setAtimeNow {
            w.putUInt32(NFS3.timeSetToServer)
        } else {
            w.putUInt32(NFS3.timeDontChange)
        }
        if let m = s.mtime {
            w.putUInt32(NFS3.timeSetToClient); w.putUInt32(m.sec); w.putUInt32(m.nsec)
        } else if s.setMtimeNow {
            w.putUInt32(NFS3.timeSetToServer)
        } else {
            w.putUInt32(NFS3.timeDontChange)
        }
    }

    static func status(_ body: Data) throws -> NFS3.Status {
        var r = XDRReader(body)
        let raw = try r.getUInt32()
        return NFS3.Status(rawValue: raw) ?? .serverFault
    }

    static func mntArgs(path: String) -> Data {
        var w = XDRWriter()
        w.putString(path)
        return w.data
    }

    static func fhArgs(_ fh: Data) -> Data {
        var w = XDRWriter()
        w.putOpaque(fh)
        return w.data
    }

    /// Performs MOUNT MNT and returns the file handle, failing the test otherwise.
    static func mount(_ client: TestRPCClient, path: String = "/") throws -> Data {
        let reply = try client.callMount(proc: Mount3.procMnt, args: mntArgs(path: path))
        #expect(reply.acceptStat == RPCProtocol.success)
        var r = XDRReader(reply.body)
        let status = try r.getUInt32()
        #expect(status == Mount3.Status.ok.rawValue)
        let fh = try r.getOpaque()
        let count = try r.getUInt32()
        var flavors: [UInt32] = []
        for _ in 0..<count { flavors.append(try r.getUInt32()) }
        #expect(flavors.contains(RPCProtocol.authUnix))
        return fh
    }

    static func getattr(_ client: TestRPCClient, fh: Data) throws -> (NFS3.Status, DecodedAttr?) {
        let reply = try client.callNFS(proc: NFS3.procGetattr, args: fhArgs(fh))
        var r = XDRReader(reply.body)
        let st = NFS3.Status(rawValue: try r.getUInt32()) ?? .serverFault
        if st != .ok { return (st, nil) }
        return (st, try decodeAttr(&r))
    }

    static func lookup(_ client: TestRPCClient, dir fh: Data, name: String) throws
        -> (NFS3.Status, Data?, DecodedAttr?) {
        var w = XDRWriter()
        w.putOpaque(fh)
        w.putString(name)
        let reply = try client.callNFS(proc: NFS3.procLookup, args: w.data)
        var r = XDRReader(reply.body)
        let st = NFS3.Status(rawValue: try r.getUInt32()) ?? .serverFault
        if st != .ok {
            _ = try skipPostOpAttr(&r) // dir attributes
            #expect(r.remaining == 0)
            return (st, nil, nil)
        }
        let childFH = try r.getOpaque()
        let childHasAttr = try r.getBool()
        var childAttr: DecodedAttr?
        if childHasAttr { childAttr = try decodeAttr(&r) }
        _ = try skipPostOpAttr(&r)
        #expect(r.remaining == 0)
        return (st, childFH, childAttr)
    }

    static func read(_ client: TestRPCClient, fh: Data, offset: UInt64, count: UInt32) throws
        -> (NFS3.Status, Data, Bool) {
        var w = XDRWriter()
        w.putOpaque(fh)
        w.putUInt64(offset)
        w.putUInt32(count)
        let reply = try client.callNFS(proc: NFS3.procRead, args: w.data)
        var r = XDRReader(reply.body)
        let st = NFS3.Status(rawValue: try r.getUInt32()) ?? .serverFault
        if st != .ok {
            _ = try skipPostOpAttr(&r)
            #expect(r.remaining == 0)
            return (st, Data(), false)
        }
        _ = try skipPostOpAttr(&r)
        let dataLen = Int(try r.getUInt32())
        let eof = try r.getBool()
        let data = try r.getOpaque()
        #expect(data.count == dataLen)
        #expect(r.remaining == 0)
        return (st, data, eof)
    }

    static func readlink(_ client: TestRPCClient, fh: Data) throws -> (NFS3.Status, String?) {
        let reply = try client.callNFS(proc: NFS3.procReadlink, args: fhArgs(fh))
        var r = XDRReader(reply.body)
        let st = NFS3.Status(rawValue: try r.getUInt32()) ?? .serverFault
        _ = try skipPostOpAttr(&r)
        if st != .ok {
            #expect(r.remaining == 0)
            return (st, nil)
        }
        let target = try r.getString()
        #expect(r.remaining == 0)
        return (st, target)
    }

    struct REntry {
        let name: String
        let ino: UInt64
        let cookie: UInt64
        let attr: DecodedAttr?
        let fh: Data?
    }

    static func readdir(_ client: TestRPCClient, fh: Data, cookie: UInt64,
                        maxcount: UInt32, plus: Bool) throws -> ([REntry], Bool, NFS3.Status) {
        var w = XDRWriter()
        w.putOpaque(fh)
        w.putUInt64(cookie)
        w.putFixedOpaque(Data(count: 8))
        if plus {
            w.putUInt32(maxcount)
            w.putUInt32(maxcount)
        } else {
            w.putUInt32(maxcount)
        }
        let reply = try client.callNFS(proc: plus ? NFS3.procReaddirplus : NFS3.procReaddir, args: w.data)
        var r = XDRReader(reply.body)
        let st = NFS3.Status(rawValue: try r.getUInt32()) ?? .serverFault
        _ = try skipPostOpAttr(&r)
        if st != .ok {
            return ([], true, st)
        }
        _ = try r.getFixedOpaque(8) // cookieverf
        var entries: [REntry] = []
        while try r.getBool() {
            let ino = try r.getUInt64()
            let name = try r.getString()
            let c = try r.getUInt64()
            var attr: DecodedAttr?
            var entryFH: Data?
            if plus {
                if try r.getBool() { attr = try decodeAttr(&r) }
                if try r.getBool() { entryFH = try r.getOpaque() }
            }
            entries.append(REntry(name: name, ino: ino, cookie: c, attr: attr, fh: entryFH))
        }
        let eof = try r.getBool()
        #expect(r.remaining == 0)
        return (entries, eof, st)
    }
}

// MARK: - Test fixture

private struct NFSFixture {
    let dir: URL
    let image: URL
    let dataBin: Data
    let volume: ExtVolume
    let server: NFSServer
    let mountClient: TestRPCClient
    let nfsClient: TestRPCClient
    let rootFH: Data

    static func make(readOnly: Bool = false) throws -> NFSFixture {
        let fm = FileManager.default
        let root = try TestFS.makeTempDir("nfsroot")
        try Data("Hello NFS!\n".utf8).write(to: root.appendingPathComponent("hello.txt"))
        var data = Data(count: 200_000)
        var x: UInt32 = 0xCAFE_BABE
        for i in 0..<data.count {
            x = x &* 1664525 &+ 1013904223
            data[i] = UInt8((x >> 16) & 0xFF)
        }
        try data.write(to: root.appendingPathComponent("data.bin"))
        let sub = root.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: sub.appendingPathComponent("nested.txt"))
        let many = root.appendingPathComponent("many")
        try fm.createDirectory(at: many, withIntermediateDirectories: true)
        for i in 0..<40 {
            try Data("file \(i)\n".utf8).write(to: many.appendingPathComponent(String(format: "f%02d.txt", i)))
        }
        try Data("unicode".utf8).write(to: root.appendingPathComponent("测试.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path,
                                  withDestinationPath: "hello.txt")

        let dir = try TestFS.makeTempDir("nfsimg")
        let img = try TestFS.makeExtImage(dir: dir, name: "nfs.img", type: "ext4", sizeMB: 32,
                                          blockSize: 1024, label: "NFS_TEST", rootDir: root)
        let vol = try ExtVolume(path: img.path, readOnly: readOnly)
        let server = NFSServer(backend: vol)
        try server.start()
        do {
            let mountClient = try TestRPCClient(port: server.mountPort)
            let nfsClient = try TestRPCClient(port: server.nfsPort)
            let rootFH = try NFSWire.mount(mountClient)
            return NFSFixture(dir: dir, image: img, dataBin: data, volume: vol, server: server,
                              mountClient: mountClient, nfsClient: nfsClient, rootFH: rootFH)
        } catch {
            server.stop()
            vol.device.close()
            throw error
        }
    }

    func cleanup() {
        server.stop()
        volume.device.close()
    }
}

@Suite("NFSv3 loopback server", .serialized)
struct NFSServerTests {

    @Test func mountProtocol() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        // MOUNT NULL
        let nullReply = try f.mountClient.callMount(proc: Mount3.procNull)
        #expect(nullReply.acceptStat == RPCProtocol.success)
        #expect(nullReply.body.isEmpty)

        // Root handle is 16 bytes and points at inode 2.
        #expect(f.rootFH.count == 16)
        var fhReader = XDRReader(f.rootFH)
        #expect(try fhReader.getUInt64() == 2)

        // MNT of another path also succeeds (single export).
        let fh2 = try NFSWire.mount(f.mountClient, path: "/whatever")
        #expect(fh2 == f.rootFH)

        // EXPORT lists "/".
        let exportReply = try f.mountClient.callMount(proc: Mount3.procExport)
        #expect(exportReply.acceptStat == RPCProtocol.success)
        var er = XDRReader(exportReply.body)
        #expect(try er.getBool() == true)
        #expect(try er.getString() == "/")
        #expect(try er.getBool() == false) // no groups
        #expect(try er.getBool() == false) // end of list

        // DUMP returns an empty list.
        let dumpReply = try f.mountClient.callMount(proc: Mount3.procDump)
        #expect(dumpReply.acceptStat == RPCProtocol.success)
        var dr = XDRReader(dumpReply.body)
        #expect(try dr.getBool() == false)

        // UMNT succeeds.
        let umntReply = try f.mountClient.callMount(proc: Mount3.procUmnt, args: NFSWire.mntArgs(path: "/"))
        #expect(umntReply.acceptStat == RPCProtocol.success)
        var umntR = XDRReader(umntReply.body)
        #expect(try umntR.getUInt32() == Mount3.Status.ok.rawValue)
    }

    @Test func readOperations() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        // NFS NULL
        let nullReply = try f.nfsClient.callNFS(proc: NFS3.procNull)
        #expect(nullReply.acceptStat == RPCProtocol.success)
        #expect(nullReply.body.isEmpty)

        // GETATTR root
        let (rootSt, rootAttr) = try NFSWire.getattr(f.nfsClient, fh: f.rootFH)
        #expect(rootSt == .ok)
        let root = try #require(rootAttr)
        #expect(root.type == NFS3.typeDir)
        #expect(root.mode & 0o170000 == UInt32(S_IFDIR))
        #expect(root.nlink >= 2)
        #expect(root.fileid == 2)

        // LOOKUP hello.txt
        let (ls, helloFHMaybe, helloAttrMaybe) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "hello.txt")
        #expect(ls == .ok)
        let helloFH = try #require(helloFHMaybe)
        let helloAttr = try #require(helloAttrMaybe)
        #expect(helloAttr.type == NFS3.typeReg)
        #expect(helloAttr.size == 11)
        #expect(helloAttr.mode & 0o170000 == UInt32(S_IFREG))

        // GETATTR through returned handle matches LOOKUP attributes.
        let (hs, hAttr) = try NFSWire.getattr(f.nfsClient, fh: helloFH)
        #expect(hs == .ok)
        #expect(hAttr?.size == 11)
        #expect(hAttr?.fileid == helloAttr.fileid)

        // READ hello.txt: whole, partial, past EOF.
        let (rs, helloData, helloEOF) = try NFSWire.read(f.nfsClient, fh: helloFH, offset: 0, count: 1000)
        #expect(rs == .ok)
        #expect(helloData == Data("Hello NFS!\n".utf8))
        #expect(helloEOF)
        let (rs2, part, eof2) = try NFSWire.read(f.nfsClient, fh: helloFH, offset: 6, count: 3)
        #expect(rs2 == .ok)
        #expect(part == Data("NFS".utf8))
        #expect(!eof2)
        let (rs3, emptyRead, eof3) = try NFSWire.read(f.nfsClient, fh: helloFH, offset: 11, count: 10)
        #expect(rs3 == .ok)
        #expect(emptyRead.isEmpty)
        #expect(eof3)

        // READ data.bin in 64KB chunks, matching the local fixture bytes.
        let (ds, dataFHMaybe, dataAttrMaybe) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "data.bin")
        #expect(ds == .ok)
        let dataFH = try #require(dataFHMaybe)
        #expect(dataAttrMaybe?.size == UInt64(f.dataBin.count))
        var rebuilt = Data()
        var offset: UInt64 = 0
        var sawEOF = false
        while offset < UInt64(f.dataBin.count) {
            let (st, chunk, eof) = try NFSWire.read(f.nfsClient, fh: dataFH, offset: offset, count: 65536)
            #expect(st == .ok)
            if chunk.isEmpty { break }
            rebuilt.append(chunk)
            offset += UInt64(chunk.count)
            if eof { sawEOF = true; break }
        }
        #expect(rebuilt == f.dataBin)
        #expect(sawEOF)

        // READ with count larger than the server's IO cap is clamped.
        let (bigSt, bigChunk, bigEOF) = try NFSWire.read(f.nfsClient, fh: dataFH, offset: 0, count: 4 * 1024 * 1024)
        #expect(bigSt == .ok)
        #expect(bigChunk.count == f.dataBin.count)
        #expect(bigEOF)

        // READLINK
        let (linkSt, linkFHMaybe, linkAttrMaybe) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "link")
        #expect(linkSt == .ok)
        #expect(linkAttrMaybe?.type == NFS3.typeLnk)
        let (rlSt, target) = try NFSWire.readlink(f.nfsClient, fh: try #require(linkFHMaybe))
        #expect(rlSt == .ok)
        #expect(target == "hello.txt")

        // READDIR paginated with a small maxcount.
        var names = Set<String>()
        var cookie: UInt64 = 0
        var pages = 0
        var prevCookie: UInt64 = 0
        while true {
            let (entries, eof, st) = try NFSWire.readdir(f.nfsClient, fh: f.rootFH, cookie: cookie,
                                                         maxcount: 180, plus: false)
            #expect(st == .ok)
            pages += 1
            for e in entries {
                #expect(e.attr == nil)
                #expect(e.fh == nil)
                #expect(e.cookie > prevCookie)
                prevCookie = e.cookie
                names.insert(e.name)
            }
            if let last = entries.last { cookie = last.cookie }
            if eof { break }
            #expect(pages < 200)
        }
        for expected in [".", "..", "hello.txt", "data.bin", "sub", "many", "link", "测试.txt", "lost+found"] {
            #expect(names.contains(expected), "missing \(expected): \(names.sorted())")
        }
        #expect(names.count == 9)

        // READDIRPLUS on subdirectory, checking attributes and handles.
        let (subSt, subFHMaybe, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "sub")
        #expect(subSt == .ok)
        let subFH = try #require(subFHMaybe)
        let (plusEntries, plusEOF, plusSt) = try NFSWire.readdir(f.nfsClient, fh: subFH, cookie: 0,
                                                                 maxcount: 4096, plus: true)
        #expect(plusSt == .ok)
        #expect(plusEOF)
        let nested = try #require(plusEntries.first(where: { $0.name == "nested.txt" }))
        #expect(nested.attr?.type == NFS3.typeReg)
        #expect(nested.attr?.size == 6)
        let nestedFH = try #require(nested.fh)
        let (rsNested, nestedData, _) = try NFSWire.read(f.nfsClient, fh: nestedFH, offset: 0, count: 100)
        #expect(rsNested == .ok)
        #expect(nestedData == Data("nested".utf8))

        // READDIRPLUS on "many" with tiny budget still completes over multiple pages.
        let (manySt, manyFHMaybe, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "many")
        #expect(manySt == .ok)
        let manyFH = try #require(manyFHMaybe)
        var manyNames = Set<String>()
        var manyCookie: UInt64 = 0
        var manyPages = 0
        while true {
            let (entries, eof, st) = try NFSWire.readdir(f.nfsClient, fh: manyFH, cookie: manyCookie,
                                                         maxcount: 512, plus: true)
            #expect(st == .ok)
            manyPages += 1
            for e in entries { manyNames.insert(e.name) }
            if let last = entries.last { manyCookie = last.cookie }
            if eof { break }
            #expect(manyPages < 200)
        }
        #expect(manyNames.count == 42)
        #expect(manyNames.contains("f00.txt") && manyNames.contains("f39.txt"))
        #expect(manyPages > 1)

        // ACCESS: read operation allowed on readable file.
        var accW = XDRWriter()
        accW.putOpaque(helloFH)
        accW.putUInt32(NFS3.accessRead | NFS3.accessModify)
        let accReply = try f.nfsClient.callNFS(proc: NFS3.procAccess, args: accW.data)
        var accR = XDRReader(accReply.body)
        #expect(try accR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&accR)
        let supported = try accR.getUInt32()
        #expect(supported & NFS3.accessRead != 0)
        #expect(accR.remaining == 0)

        // FSSTAT
        let fsstatReply = try f.nfsClient.callNFS(proc: NFS3.procFsstat, args: NFSWire.fhArgs(f.rootFH))
        var fsR = XDRReader(fsstatReply.body)
        #expect(try fsR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&fsR)
        let tbytes = try fsR.getUInt64()
        let fbytes = try fsR.getUInt64()
        let abytes = try fsR.getUInt64()
        let tfiles = try fsR.getUInt64()
        let ffiles = try fsR.getUInt64()
        _ = try fsR.getUInt64()
        _ = try fsR.getUInt32()
        #expect(tbytes == 32 * 1024 * 1024)
        #expect(fbytes > 0 && fbytes < tbytes)
        #expect(abytes > 0 && abytes <= fbytes)
        #expect(tfiles > 0 && ffiles > 0 && ffiles < tfiles)
        #expect(fsR.remaining == 0)

        // FSINFO
        let fsinfoReply = try f.nfsClient.callNFS(proc: NFS3.procFsinfo, args: NFSWire.fhArgs(f.rootFH))
        var fiR = XDRReader(fsinfoReply.body)
        #expect(try fiR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&fiR)
        let rtmax = try fiR.getUInt32()
        let rtpref = try fiR.getUInt32()
        _ = try fiR.getUInt32()
        let wtmax = try fiR.getUInt32()
        let wtpref = try fiR.getUInt32()
        _ = try fiR.getUInt32()
        _ = try fiR.getUInt32()
        let maxFileSize = try fiR.getUInt64()
        _ = try fiR.getUInt32()
        let deltaNs = try fiR.getUInt32()
        let props = try fiR.getUInt32()
        #expect(rtmax == 65536 && rtpref == 65536 && wtmax == 65536 && wtpref == 65536)
        #expect(maxFileSize > 0x0000_0000_FFFF_FFFF)
        #expect(deltaNs == 1)
        #expect(props & NFS3.fsfLink != 0)
        #expect(props & NFS3.fsfSymlink != 0)
        #expect(props & NFS3.fsfHomogeneous != 0)
        #expect(props & NFS3.fsfCanSetTime != 0)
        #expect(fiR.remaining == 0)

        // PATHCONF
        let pcReply = try f.nfsClient.callNFS(proc: NFS3.procPathconf, args: NFSWire.fhArgs(f.rootFH))
        var pcR = XDRReader(pcReply.body)
        #expect(try pcR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&pcR)
        let linkmax = try pcR.getUInt32()
        let nameMax = try pcR.getUInt32()
        let noTrunc = try pcR.getBool()
        let chownRestricted = try pcR.getBool()
        let caseInsensitive = try pcR.getBool()
        let casePreserving = try pcR.getBool()
        #expect(linkmax == 32000)
        #expect(nameMax == 255)
        #expect(!noTrunc)
        #expect(!chownRestricted)
        #expect(!caseInsensitive)
        #expect(casePreserving)
        #expect(pcR.remaining == 0)

        // COMMIT
        var commitW = XDRWriter()
        commitW.putOpaque(dataFH)
        commitW.putUInt64(0)
        commitW.putUInt32(0)
        let commitReply = try f.nfsClient.callNFS(proc: NFS3.procCommit, args: commitW.data)
        var cR = XDRReader(commitReply.body)
        #expect(try cR.getUInt32() == NFS3.Status.ok.rawValue)
        #expect(try cR.getBool() == true)  // pre_op_attr present
        _ = try cR.getFixedOpaque(24)
        #expect(try cR.getBool() == true)  // post_op_attr present
        _ = try cR.getFixedOpaque(84)
        let verf = try cR.getFixedOpaque(8)
        #expect(verf == NFS3.writeVerf)
        #expect(cR.remaining == 0)
    }

    @Test func errorReplies() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        // LOOKUP of missing name => NOENT with post_op_attr(dir) present.
        let (st, fh, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "does-not-exist")
        #expect(st == .noent)
        #expect(fh == nil)

        // LOOKUP with garbage handle => BADHANDLE.
        let badReply = try f.nfsClient.callNFS(proc: NFS3.procLookup,
                                               args: { () -> Data in
            var w = XDRWriter()
            w.putOpaque(Data(repeating: 0xAA, count: 16))
            w.putString("hello.txt")
            return w.data
        }())
        #expect(try NFSWire.status(badReply.body) == .badHandle)

        // GETATTR with wrong handle length => BADHANDLE (no attr fields).
        let shortFHReply = try f.nfsClient.callNFS(proc: NFS3.procGetattr, args: NFSWire.fhArgs(Data([1, 2, 3])))
        #expect(shortFHReply.body.count == 4)
        #expect(try NFSWire.status(shortFHReply.body) == .badHandle)

        // Stale handle: same inode, wrong generation.
        var staleW = XDRWriter()
        staleW.putUInt64(2)
        staleW.putUInt32(0xDEAD_BEEF)
        staleW.putUInt32(0x4D41_4346)
        let staleReply = try f.nfsClient.callNFS(proc: NFS3.procGetattr, args: NFSWire.fhArgs(staleW.data))
        #expect(try NFSWire.status(staleReply.body) == .stale)

        // READ a directory => ISDIR (with post_op_attr).
        let (rdSt, _, _) = try NFSWire.read(f.nfsClient, fh: f.rootFH, offset: 0, count: 10)
        #expect(rdSt == .isdir)

        // READLINK on a regular file => INVAL.
        let (_, helloFH, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "hello.txt")
        let (rlSt, rlTarget) = try NFSWire.readlink(f.nfsClient, fh: try #require(helloFH))
        #expect(rlSt == .invalid)
        #expect(rlTarget == nil)

        // MKNOD / LINK are unsupported.
        let mknodReply = try f.nfsClient.callNFS(proc: NFS3.procMknod, args: NFSWire.fhArgs(f.rootFH))
        #expect(try NFSWire.status(mknodReply.body) == .notSupp)
        let linkReply = try f.nfsClient.callNFS(proc: NFS3.procLink, args: NFSWire.fhArgs(f.rootFH))
        #expect(try NFSWire.status(linkReply.body) == .notSupp)

        // Unknown procedure => RPC PROC_UNAVAIL.
        let unknownProc = try f.nfsClient.callNFS(proc: 99)
        #expect(unknownProc.acceptStat == RPCProtocol.procUnavail)

        // Version mismatch => PROG_MISMATCH with low/high version.
        let mismatch = try f.nfsClient.callNFS(proc: NFS3.procNull, vers: 2)
        #expect(mismatch.acceptStat == RPCProtocol.progMismatch)
        var mr = XDRReader(mismatch.body)
        #expect(try mr.getUInt32() == 3)
        #expect(try mr.getUInt32() == 3)

        // Unknown program => RPC PROG_UNAVAIL.
        let unknownProg = try f.nfsClient.call(prog: 123456, vers: 1, proc: 0)
        #expect(unknownProg.acceptStat == RPCProtocol.progUnavail)
    }

    @Test func readOnlyRejectsWrites() throws {
        let f = try NFSFixture.make(readOnly: true)
        defer { f.cleanup() }

        // FSINFO should not advertise canSetTime on a read-only export.
        let fiReply = try f.nfsClient.callNFS(proc: NFS3.procFsinfo, args: NFSWire.fhArgs(f.rootFH))
        var fiR = XDRReader(fiReply.body)
        #expect(try fiR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&fiR)
        _ = try fiR.getFixedOpaque(7 * 4)
        _ = try fiR.getUInt64()
        _ = try fiR.getFixedOpaque(8)
        let props = try fiR.getUInt32()
        #expect(props & NFS3.fsfCanSetTime == 0)

        // ACCESS should not report modify/extend.
        var accW = XDRWriter()
        accW.putOpaque(f.rootFH)
        accW.putUInt32(NFS3.accessRead | NFS3.accessModify | NFS3.accessExtend | NFS3.accessDelete)
        let accReply = try f.nfsClient.callNFS(proc: NFS3.procAccess, args: accW.data)
        var accR = XDRReader(accReply.body)
        #expect(try accR.getUInt32() == NFS3.Status.ok.rawValue)
        _ = try NFSWire.skipPostOpAttr(&accR)
        let supported = try accR.getUInt32()
        #expect(supported & NFS3.accessRead != 0)
        #expect(supported & NFS3.accessModify == 0)
        #expect(supported & NFS3.accessExtend == 0)

        // CREATE => ROFS with wcc_data (both attrs absent).
        var createW = XDRWriter()
        createW.putOpaque(f.rootFH)
        createW.putString("new.txt")
        createW.putUInt32(NFS3.createGuarded)
        NFSWire.putSattr(&createW)
        let createReply = try f.nfsClient.callNFS(proc: NFS3.procCreate, args: createW.data)
        var cr = XDRReader(createReply.body)
        #expect(try cr.getUInt32() == NFS3.Status.rofs.rawValue)
        #expect(try cr.getBool() == false) // pre_op_attr
        #expect(try cr.getBool() == false) // post_op_attr
        #expect(cr.remaining == 0)

        // MKDIR => ROFS with wcc_data.
        var mkdirW = XDRWriter()
        mkdirW.putOpaque(f.rootFH)
        mkdirW.putString("newdir")
        NFSWire.putSattr(&mkdirW)
        let mkdirReply = try f.nfsClient.callNFS(proc: NFS3.procMkdir, args: mkdirW.data)
        var mr = XDRReader(mkdirReply.body)
        #expect(try mr.getUInt32() == NFS3.Status.rofs.rawValue)
        #expect(try mr.getBool() == false)
        #expect(try mr.getBool() == false)
        #expect(mr.remaining == 0)

        // WRITE => ROFS with wcc_data containing the pre-op attr of the file.
        let (_, helloFH, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "hello.txt")
        let hello = try #require(helloFH)
        var writeW = XDRWriter()
        writeW.putOpaque(hello)
        writeW.putUInt64(0)
        writeW.putUInt32(5)
        writeW.putUInt32(NFS3.fileSync)
        writeW.putOpaque(Data("abcde".utf8))
        let writeReply = try f.nfsClient.callNFS(proc: NFS3.procWrite, args: writeW.data)
        var wr = XDRReader(writeReply.body)
        #expect(try wr.getUInt32() == NFS3.Status.rofs.rawValue)
        #expect(try wr.getBool() == true)  // pre_op_attr present from resolve
        _ = try wr.getFixedOpaque(24)
        #expect(try wr.getBool() == false) // post_op_attr absent
        #expect(wr.remaining == 0)

        // REMOVE => ROFS with wcc_data.
        var rmW = XDRWriter()
        rmW.putOpaque(f.rootFH)
        rmW.putString("hello.txt")
        let rmReply = try f.nfsClient.callNFS(proc: NFS3.procRemove, args: rmW.data)
        var rr = XDRReader(rmReply.body)
        #expect(try rr.getUInt32() == NFS3.Status.rofs.rawValue)
        #expect(try rr.getBool() == false)
        #expect(try rr.getBool() == false)

        // SETATTR => ROFS with wcc_data.
        var setW = XDRWriter()
        setW.putOpaque(hello)
        NFSWire.putSattr(&setW, NFSWire.SattrSpec(mode: 0o600))
        setW.putBool(false) // guard false: no guard time on the wire
        let setReply = try f.nfsClient.callNFS(proc: NFS3.procSetattr, args: setW.data)
        var sr = XDRReader(setReply.body)
        #expect(try sr.getUInt32() == NFS3.Status.rofs.rawValue)
        #expect(try sr.getBool() == false)
        #expect(try sr.getBool() == false)
        #expect(sr.remaining == 0)

        // RENAME => ROFS with two wcc_data fields.
        var rnW = XDRWriter()
        rnW.putOpaque(f.rootFH); rnW.putString("hello.txt")
        rnW.putOpaque(f.rootFH); rnW.putString("renamed.txt")
        let rnReply = try f.nfsClient.callNFS(proc: NFS3.procRename, args: rnW.data)
        var rnR = XDRReader(rnReply.body)
        #expect(try rnR.getUInt32() == NFS3.Status.rofs.rawValue)
        for _ in 0..<4 { #expect(try rnR.getBool() == false) }
        #expect(rnR.remaining == 0)
    }

    @Test func mutationOperations() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        // CREATE with an RFC 1813 sattr3: unset attributes carry no value on
        // the wire (the macOS client sends exactly this shape).
        var createW = XDRWriter()
        createW.putOpaque(f.rootFH)
        createW.putString("created.txt")
        createW.putUInt32(NFS3.createGuarded)
        NFSWire.putSattr(&createW, NFSWire.SattrSpec(mode: 0o644, uid: 501, gid: 20))
        let createReply = try f.nfsClient.callNFS(proc: NFS3.procCreate, args: createW.data)
        var cr = XDRReader(createReply.body)
        #expect(try cr.getUInt32() == NFS3.Status.ok.rawValue)
        #expect(try cr.getBool() == true)
        let createdFH = try cr.getOpaque()
        #expect(createdFH.count == 16)
        #expect(try cr.getBool() == true)
        let createdAttr = try NFSWire.decodeAttr(&cr)
        #expect(createdAttr.type == NFS3.typeReg)
        #expect(createdAttr.mode & 0o777 == 0o644)
        #expect(createdAttr.uid == 501)
        #expect(createdAttr.gid == 20)
        try NFSWire.skipWcc(&cr)
        #expect(cr.remaining == 0)

        // WRITE data through the new handle.
        var writeW = XDRWriter()
        writeW.putOpaque(createdFH)
        writeW.putUInt64(0)
        writeW.putUInt32(12)
        writeW.putUInt32(NFS3.fileSync)
        writeW.putOpaque(Data("hello world\n".utf8))
        let writeReply = try f.nfsClient.callNFS(proc: NFS3.procWrite, args: writeW.data)
        var wr = XDRReader(writeReply.body)
        #expect(try wr.getUInt32() == NFS3.Status.ok.rawValue)
        try NFSWire.skipWcc(&wr)
        #expect(try wr.getUInt32() == 12)
        #expect(try wr.getUInt32() == NFS3.fileSync)
        _ = try wr.getFixedOpaque(8)
        #expect(wr.remaining == 0)
        #expect(try f.volume.read(ino: createdAttr.fileid, offset: 0, count: 64) == Data("hello world\n".utf8))

        // SETATTR with only size set and no guard time (touch/truncate path).
        var setW = XDRWriter()
        setW.putOpaque(createdFH)
        NFSWire.putSattr(&setW, NFSWire.SattrSpec(size: 5))
        setW.putBool(false)
        let setReply = try f.nfsClient.callNFS(proc: NFS3.procSetattr, args: setW.data)
        var sr = XDRReader(setReply.body)
        #expect(try sr.getUInt32() == NFS3.Status.ok.rawValue)
        try NFSWire.skipWcc(&sr)
        #expect(sr.remaining == 0)
        let (_, afterSet) = try NFSWire.getattr(f.nfsClient, fh: createdFH)
        #expect(afterSet?.size == 5)

        // SETATTR with only mtime = server time (touch existing file).
        var touchW = XDRWriter()
        touchW.putOpaque(createdFH)
        NFSWire.putSattr(&touchW, NFSWire.SattrSpec(setMtimeNow: true))
        touchW.putBool(false)
        let touchReply = try f.nfsClient.callNFS(proc: NFS3.procSetattr, args: touchW.data)
        var tr = XDRReader(touchReply.body)
        #expect(try tr.getUInt32() == NFS3.Status.ok.rawValue)
        try NFSWire.skipWcc(&tr)
        #expect(tr.remaining == 0)

        // MKDIR with mode only.
        var mkdirW = XDRWriter()
        mkdirW.putOpaque(f.rootFH)
        mkdirW.putString("created-dir")
        NFSWire.putSattr(&mkdirW, NFSWire.SattrSpec(mode: 0o755, uid: 501, gid: 20))
        let mkdirReply = try f.nfsClient.callNFS(proc: NFS3.procMkdir, args: mkdirW.data)
        var mr = XDRReader(mkdirReply.body)
        #expect(try mr.getUInt32() == NFS3.Status.ok.rawValue)
        #expect(try mr.getBool() == true)
        _ = try mr.getOpaque()
        #expect(try mr.getBool() == true)
        let dirAttr = try NFSWire.decodeAttr(&mr)
        #expect(dirAttr.type == NFS3.typeDir)
        #expect(dirAttr.mode & 0o777 == 0o755)
        try NFSWire.skipWcc(&mr)
        #expect(mr.remaining == 0)

        // SYMLINK + READLINK.
        var symW = XDRWriter()
        symW.putOpaque(f.rootFH)
        symW.putString("created-link")
        NFSWire.putSattr(&symW, NFSWire.SattrSpec(mode: 0o777))
        symW.putString("created.txt")
        let symReply = try f.nfsClient.callNFS(proc: NFS3.procSymlink, args: symW.data)
        var lr = XDRReader(symReply.body)
        #expect(try lr.getUInt32() == NFS3.Status.ok.rawValue)
        #expect(try lr.getBool() == true)
        let linkFH = try lr.getOpaque()
        #expect(try lr.getBool() == true)
        let linkAttr = try NFSWire.decodeAttr(&lr)
        #expect(linkAttr.type == NFS3.typeLnk)
        try NFSWire.skipWcc(&lr)
        #expect(lr.remaining == 0)
        let (rs, target) = try NFSWire.readlink(f.nfsClient, fh: linkFH)
        #expect(rs == .ok)
        #expect(target == "created.txt")

        // RENAME.
        var rnW = XDRWriter()
        rnW.putOpaque(f.rootFH); rnW.putString("created.txt")
        rnW.putOpaque(f.rootFH); rnW.putString("renamed.txt")
        let rnReply = try f.nfsClient.callNFS(proc: NFS3.procRename, args: rnW.data)
        var rnR = XDRReader(rnReply.body)
        #expect(try rnR.getUInt32() == NFS3.Status.ok.rawValue)
        try NFSWire.skipWcc(&rnR)
        try NFSWire.skipWcc(&rnR)
        #expect(rnR.remaining == 0)
        let renamed = try f.volume.lookup(dir: ExtVolume.rootInode, name: "renamed.txt")
        #expect(renamed.ino == createdAttr.fileid)

        // REMOVE file, REMOVE symlink, RMDIR directory.
        for (proc, name) in [(NFS3.procRemove, "renamed.txt"), (NFS3.procRemove, "created-link"),
                             (NFS3.procRmdir, "created-dir")] {
            var w = XDRWriter()
            w.putOpaque(f.rootFH)
            w.putString(name)
            let reply = try f.nfsClient.callNFS(proc: proc, args: w.data)
            var r = XDRReader(reply.body)
            #expect(try r.getUInt32() == NFS3.Status.ok.rawValue)
            try NFSWire.skipWcc(&r)
            #expect(r.remaining == 0)
        }
        #expect(throws: FSError.self) {
            _ = try f.volume.lookup(dir: ExtVolume.rootInode, name: "renamed.txt")
        }
        #expect(try TestFS.e2fsckClean(f.image))
    }

    @Test func udpTransport() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        // NFS NULL over UDP.
        let nullMsg = TestRPCClient.buildCall(xid: 42, prog: NFS3.program, vers: NFS3.version,
                                              proc: NFS3.procNull, args: Data())
        let nullRaw = try TestRPCClient.udpCall(port: f.server.nfsUDPPort, message: nullMsg)
        let nullReply = try TestRPCClient.parseReply(nullRaw)
        #expect(nullReply.xid == 42)
        #expect(nullReply.acceptStat == RPCProtocol.success)

        // MOUNT MNT over UDP then GETATTR over UDP.
        let mntMsg = TestRPCClient.buildCall(xid: 43, prog: Mount3.program, vers: Mount3.version,
                                             proc: Mount3.procMnt, args: NFSWire.mntArgs(path: "/"))
        let mntRaw = try TestRPCClient.udpCall(port: f.server.mountUDPPort, message: mntMsg)
        let mntReply = try TestRPCClient.parseReply(mntRaw)
        #expect(mntReply.acceptStat == RPCProtocol.success)
        var mr = XDRReader(mntReply.body)
        #expect(try mr.getUInt32() == Mount3.Status.ok.rawValue)
        let rootFH = try mr.getOpaque()

        let getattrMsg = TestRPCClient.buildCall(xid: 44, prog: NFS3.program, vers: NFS3.version,
                                                 proc: NFS3.procGetattr, args: NFSWire.fhArgs(rootFH))
        let gaRaw = try TestRPCClient.udpCall(port: f.server.nfsUDPPort, message: getattrMsg)
        let gaReply = try TestRPCClient.parseReply(gaRaw)
        #expect(gaReply.acceptStat == RPCProtocol.success)
        var gr = XDRReader(gaReply.body)
        #expect(try gr.getUInt32() == NFS3.Status.ok.rawValue)
        let attr = try NFSWire.decodeAttr(&gr)
        #expect(attr.type == NFS3.typeDir)
        #expect(gr.remaining == 0)
    }

    @Test func multipleConcurrentClients() throws {
        let f = try NFSFixture.make()
        defer { f.cleanup() }

        let (_, helloFHMaybe, _) = try NFSWire.lookup(f.nfsClient, dir: f.rootFH, name: "hello.txt")
        let helloFH = try #require(helloFHMaybe)

        // Open several separate NFS connections and read concurrently.
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [Data] = []
        for _ in 0..<6 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                guard let client = try? TestRPCClient(port: f.server.nfsPort) else { return }
                for _ in 0..<20 {
                    if let (st, data, _) = try? NFSWire.read(client, fh: helloFH, offset: 0, count: 100) {
                        if st == .ok {
                            lock.lock()
                            results.append(data)
                            lock.unlock()
                        }
                    }
                }
            }
        }
        group.wait()
        #expect(results.count == 120)
        #expect(results.allSatisfy { $0 == Data("Hello NFS!\n".utf8) })
    }
}
