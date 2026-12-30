import Foundation
import Darwin

/// Constants shared between the app and the privileged helper.
public enum HelperConstants {
    public static let socketPath = "/var/run/com.misa.MacFS.helper.sock"
    public static let label = "com.misa.MacFS.helper"
    /// Installed as an app bundle so macOS lets the user add it to Full Disk
    /// Access (plain helper binaries are greyed out in the picker).
    public static let installedBundlePath = "/Library/PrivilegedHelperTools/MacFS Helper.app"
    public static let installedExecutablePath = installedBundlePath + "/Contents/MacOS/macfs-helper"
    /// Pre-bundle install location, removed during upgrade/uninstall.
    public static let legacyInstalledPath = "/Library/PrivilegedHelperTools/com.misa.MacFS.helper"
    public static let bundleIdentifier = "com.misa.MacFS.helper"
    public static let plistPath = "/Library/LaunchDaemons/com.misa.MacFS.helper.plist"
    public static let logPath = "/Library/Logs/MacFS-helper.log"
}

/// Information about an active (or probeable) mount managed by the helper.
public struct MountRecordInfo: Codable, Equatable, Sendable {
    public var device: String
    public var mountPoint: String
    public var volumeName: String
    public var kind: FSKind
    public var readOnly: Bool
    public var loopback: Bool
    public var label: String?
    public var uuid: String?

    public init(device: String, mountPoint: String, volumeName: String, kind: FSKind,
                readOnly: Bool, loopback: Bool, label: String? = nil, uuid: String? = nil) {
        self.device = device
        self.mountPoint = mountPoint
        self.volumeName = volumeName
        self.kind = kind
        self.readOnly = readOnly
        self.loopback = loopback
        self.label = label
        self.uuid = uuid
    }
}

public struct HelperRequest: Codable, Sendable {
    public var id: String?
    public var command: String
    public var device: String?
    public var mountPoint: String?
    public var readOnly: Bool?
    public var volumeName: String?

    public init(id: String? = nil, command: String, device: String? = nil,
                mountPoint: String? = nil, readOnly: Bool? = nil, volumeName: String? = nil) {
        self.id = id
        self.command = command
        self.device = device
        self.mountPoint = mountPoint
        self.readOnly = readOnly
        self.volumeName = volumeName
    }
}

public struct HelperResponse: Codable, Sendable {
    public var id: String?
    public var ok: Bool
    public var error: String?
    public var errorCode: Int32?
    public var probe: ProbeResult?
    public var mount: MountRecordInfo?
    public var mounts: [MountRecordInfo]?
    public var message: String?

    public init(id: String? = nil, ok: Bool, error: String? = nil, errorCode: Int32? = nil,
                probe: ProbeResult? = nil, mount: MountRecordInfo? = nil,
                mounts: [MountRecordInfo]? = nil, message: String? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
        self.errorCode = errorCode
        self.probe = probe
        self.mount = mount
        self.mounts = mounts
        self.message = message
    }

    public static func failure(id: String?, _ error: Error) -> HelperResponse {
        if let fe = error as? FSError {
            return HelperResponse(id: id, ok: false, error: fe.message, errorCode: fe.posixCode)
        }
        return HelperResponse(id: id, ok: false, error: "\(error)", errorCode: EIO)
    }

    public static func ok(id: String?, message: String? = nil) -> HelperResponse {
        return HelperResponse(id: id, ok: true, message: message)
    }
}

/// Client side of the unix-socket JSON-line protocol.
public final class HelperClient {
    public let socketPath: String
    public let timeout: TimeInterval

    public init(socketPath: String = HelperConstants.socketPath, timeout: TimeInterval = 30) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    /// Returns true when the helper daemon accepts connections.
    public static func isDaemonRunning(socketPath: String = HelperConstants.socketPath) -> Bool {
        let client = HelperClient(socketPath: socketPath, timeout: 2)
        guard let resp = try? client.send(HelperRequest(command: "ping")) else { return false }
        return resp.ok
    }

    public func send(_ request: HelperRequest) throws -> HelperResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FSError(errno, "socket() failed") }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPath - 1 else {
            throw FSError(ENAMETOOLONG, "socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in pathBytes.enumerated() { dst[i] = b }
            dst[pathBytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            throw FSError(err, err == ENOENT || err == ECONNREFUSED
                          ? "MacFS helper is not running (install it from the app)"
                          : "Cannot connect to helper: \(String(cString: strerror(err)))")
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try payload.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FSError(errno, "Helper write failed")
                }
                done += n
            }
        }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw FSError(ETIMEDOUT, "Timed out waiting for the MacFS helper")
                }
                throw FSError(errno, "Helper read failed")
            }
            if n == 0 { break }
            if let nl = buffer[0..<n].firstIndex(of: 0x0A) {
                response.append(contentsOf: buffer[0..<nl])
                break
            }
            response.append(contentsOf: buffer[0..<n])
        }
        guard !response.isEmpty else {
            throw FSError(EIO, "Helper closed the connection")
        }
        do {
            return try JSONDecoder().decode(HelperResponse.self, from: response)
        } catch {
            throw FSError(EIO, "Invalid helper response")
        }
    }

    public func ping() throws -> Bool {
        return try send(HelperRequest(command: "ping")).ok
    }

    public func probe(device: String) throws -> ProbeResult {
        let resp = try send(HelperRequest(command: "probe", device: device))
        if !resp.ok { throw FSError(resp.errorCode ?? EIO, resp.error ?? "probe failed") }
        guard let probe = resp.probe else { throw FSError(EIO, "probe returned no data") }
        return probe
    }

    public func mount(device: String, readOnly: Bool = false, volumeName: String? = nil) throws -> MountRecordInfo {
        let resp = try send(HelperRequest(command: "mount", device: device,
                                          readOnly: readOnly, volumeName: volumeName))
        if !resp.ok { throw FSError(resp.errorCode ?? EIO, resp.error ?? "mount failed") }
        guard let mount = resp.mount else { throw FSError(EIO, "mount returned no record") }
        return mount
    }

    public func unmount(device: String? = nil, mountPoint: String? = nil) throws {
        let resp = try send(HelperRequest(command: "unmount", device: device, mountPoint: mountPoint))
        if !resp.ok { throw FSError(resp.errorCode ?? EIO, resp.error ?? "unmount failed") }
    }

    public func listMounts() throws -> [MountRecordInfo] {
        let resp = try send(HelperRequest(command: "list"))
        if !resp.ok { throw FSError(resp.errorCode ?? EIO, resp.error ?? "list failed") }
        return resp.mounts ?? []
    }
}
