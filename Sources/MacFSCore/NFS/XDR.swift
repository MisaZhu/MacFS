import Foundation

/// XDR (RFC 4506) encoder.
public struct XDRWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func putUInt32(_ v: UInt32) {
        var le = v.bigEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func putInt32(_ v: Int32) {
        putUInt32(UInt32(bitPattern: v))
    }

    public mutating func putUInt64(_ v: UInt64) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public mutating func putBool(_ v: Bool) {
        putUInt32(v ? 1 : 0)
    }

    /// Fixed-size opaque data, padded to a 4 byte boundary.
    public mutating func putFixedOpaque(_ bytes: Data) {
        data.append(bytes)
        let pad = (4 - (bytes.count % 4)) % 4
        if pad > 0 { data.append(Data(count: pad)) }
    }

    /// Variable-size opaque data: length prefix + data + padding.
    public mutating func putOpaque(_ bytes: Data) {
        putUInt32(UInt32(bytes.count))
        putFixedOpaque(bytes)
    }

    public mutating func putString(_ s: String) {
        putOpaque(Data(s.utf8))
    }

    public mutating func append(_ other: XDRWriter) {
        data.append(other.data)
    }

    public mutating func append(_ other: Data) {
        data.append(other)
    }
}

/// XDR decoder. Throws `XDRDecodeError` on malformed input.
public struct XDRReader {
    private let bytes: Data
    private var offset: Int

    public init(_ data: Data) {
        self.bytes = data
        self.offset = 0
    }

    public init(_ data: Data, start: Int) {
        self.bytes = data
        self.offset = start
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func getUInt32() throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw XDRDecodeError.truncated }
        let base = bytes.index(bytes.startIndex, offsetBy: offset)
        let v = UInt32(bytes[base]) << 24 | UInt32(bytes[bytes.index(base, offsetBy: 1)]) << 16 |
            UInt32(bytes[bytes.index(base, offsetBy: 2)]) << 8 | UInt32(bytes[bytes.index(base, offsetBy: 3)])
        offset += 4
        return v
    }

    public mutating func getInt32() throws -> Int32 {
        return Int32(bitPattern: try getUInt32())
    }

    public mutating func getUInt64() throws -> UInt64 {
        let hi = UInt64(try getUInt32())
        let lo = UInt64(try getUInt32())
        return (hi << 32) | lo
    }

    public mutating func getBool() throws -> Bool {
        return try getUInt32() != 0
    }

    public mutating func getFixedOpaque(_ length: Int) throws -> Data {
        let padded = (length + 3) & ~3
        guard offset + padded <= bytes.count, length >= 0 else { throw XDRDecodeError.truncated }
        let start = bytes.index(bytes.startIndex, offsetBy: offset)
        let result = Data(bytes[start..<bytes.index(start, offsetBy: length)])
        offset += padded
        return result
    }

    public mutating func getOpaque() throws -> Data {
        let len = Int(try getUInt32())
        guard len >= 0, len <= remaining else { throw XDRDecodeError.truncated }
        return try getFixedOpaque(len)
    }

    public mutating func getString() throws -> String {
        let d = try getOpaque()
        guard let s = String(data: d, encoding: .utf8) else {
            return String(decoding: d, as: UTF8.self)
        }
        return s
    }

    public mutating func skip(_ n: Int) throws {
        let padded = (n + 3) & ~3
        guard offset + padded <= bytes.count else { throw XDRDecodeError.truncated }
        offset += padded
    }
}

public enum XDRDecodeError: Error {
    case truncated
    case invalid
}

/// RPC credential extracted from an AUTH_UNIX (or AUTH_NONE) auth block.
public struct RPCCredentials {
    public var flavor: UInt32 = 0
    public var uid: UInt32 = 0
    public var gid: UInt32 = 0
    public var gids: [UInt32] = []
}

public enum RPCProtocol {
    public static let version: UInt32 = 2
    public static let call: UInt32 = 0
    public static let reply: UInt32 = 1

    public static let msgAccepted: UInt32 = 0
    public static let msgDenied: UInt32 = 1

    public static let success: UInt32 = 0
    public static let progUnavail: UInt32 = 1
    public static let progMismatch: UInt32 = 2
    public static let procUnavail: UInt32 = 3
    public static let garbageArgs: UInt32 = 4
    public static let systemErr: UInt32 = 5

    public static let authNone: UInt32 = 0
    public static let authUnix: UInt32 = 1

    /// Parses the RPC call header, returning (xid, prog, vers, proc, creds, argsOffset).
    public static func parseCall(_ message: Data) throws -> (xid: UInt32, prog: UInt32, vers: UInt32,
                                                             proc: UInt32, creds: RPCCredentials, argOffset: Int) {
        var r = XDRReader(message)
        let xid = try r.getUInt32()
        let msgType = try r.getUInt32()
        guard msgType == call else { throw XDRDecodeError.invalid }
        let rpcvers = try r.getUInt32()
        guard rpcvers == version else { throw XDRDecodeError.invalid }
        let prog = try r.getUInt32()
        let vers = try r.getUInt32()
        let proc = try r.getUInt32()

        // cred: opaque_auth
        let credFlavor = try r.getUInt32()
        let credLen = Int(try r.getUInt32())
        let credBody = try r.getFixedOpaque(credLen)
        // verifier: opaque_auth (ignored)
        _ = try r.getUInt32()
        let verfLen = Int(try r.getUInt32())
        try r.skip(verfLen)

        var creds = RPCCredentials()
        creds.flavor = credFlavor
        if credFlavor == authUnix, credBody.count >= 12 {
            var cr = XDRReader(credBody)
            _ = try? cr.getUInt32()            // stamp
            _ = try? cr.getString()            // machinename
            if let uid = try? cr.getUInt32() { creds.uid = uid }
            if let gid = try? cr.getUInt32() { creds.gid = gid }
            if let n = try? cr.getUInt32(), n <= 64 {
                var gids: [UInt32] = []
                for _ in 0..<n {
                    if let g = try? cr.getUInt32() { gids.append(g) } else { break }
                }
                creds.gids = gids
            }
        }
        return (xid, prog, vers, proc, creds, message.count - r.remaining)
    }

    /// Builds a standard accepted reply envelope around `results`.
    public static func acceptedReply(xid: UInt32, results: Data, acceptStat: UInt32 = success,
                                     extra: Data = Data()) -> Data {
        var w = XDRWriter()
        w.putUInt32(xid)
        w.putUInt32(reply)
        w.putUInt32(msgAccepted)
        w.putUInt32(0)  // verifier flavor AUTH_NONE
        w.putUInt32(0)  // verifier length
        w.putUInt32(acceptStat)
        if acceptStat == progMismatch {
            w.append(extra)
        }
        if acceptStat == success {
            w.append(results)
        }
        return w.data
    }
}
