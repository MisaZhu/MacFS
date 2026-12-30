import Foundation
import Darwin

/// Mount engine and unix-socket server used by the privileged helper daemon.
///
/// It probes block devices, mounts ext2/3/4 volumes by exporting them through
/// the in-process loopback NFSv3 server and calling `mount_nfs`, and mounts
/// native FAT/exFAT volumes with `diskutil`. All state is kept in memory and
/// guarded by locks; the daemon is expected to run as root.
public final class HelperService: @unchecked Sendable {

    public struct Options {
        public var socketPath: String
        public var socketMode: mode_t
        public var volumeRoot: String
        public var watcherInterval: TimeInterval

        public init(socketPath: String = HelperConstants.socketPath,
                    socketMode: mode_t = 0o666,
                    volumeRoot: String = "/Volumes",
                    watcherInterval: TimeInterval = 2.0) {
            self.socketPath = socketPath
            self.socketMode = socketMode
            self.volumeRoot = volumeRoot
            self.watcherInterval = watcherInterval
        }
    }

    private final class ActiveMount {
        let info: MountRecordInfo
        let server: NFSServer?
        let volume: ExtVolume?
        let createdMountPoint: Bool

        init(info: MountRecordInfo, server: NFSServer?, volume: ExtVolume?, createdMountPoint: Bool) {
            self.info = info
            self.server = server
            self.volume = volume
            self.createdMountPoint = createdMountPoint
        }
    }

    public let options: Options
    private let stateLock = NSLock()
    private let opLock = NSLock()
    private var records: [String: ActiveMount] = [:] // keyed by device path
    private var listenFD: Int32 = -1
    private var connectionFDs: Set<Int32> = []
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.misa.MacFS.helper.accept")
    private let workQueue = DispatchQueue(label: "com.misa.MacFS.helper.work", attributes: .concurrent)
    private let timerQueue = DispatchQueue(label: "com.misa.MacFS.helper.timer")
    private var timer: DispatchSourceTimer?

    public init(options: Options = Options()) {
        self.options = options
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    /// Starts the socket server and the mount watcher. Returns immediately.
    public func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let dir = (options.socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        unlink(options.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FSError(errno, "socket() failed") }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(options.socketPath.utf8)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPath - 1 else {
            Darwin.close(fd)
            throw FSError(ENAMETOOLONG, "socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in pathBytes.enumerated() { dst[i] = b }
            dst[pathBytes.count] = 0
        }
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw FSError(err, "bind(\(options.socketPath)) failed: \(String(cString: strerror(err)))")
        }
        chmod(options.socketPath, options.socketMode)
        guard listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(options.socketPath)
            throw FSError(err, "listen() failed")
        }

        stateLock.lock()
        listenFD = fd
        running = true
        stateLock.unlock()

        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + options.watcherInterval, repeating: options.watcherInterval)
        t.setEventHandler { [weak self] in self?.checkMounts() }
        timer = t
        t.resume()

        acceptQueue.async { [weak self] in self?.acceptLoop(fd) }
    }

    /// Stops the socket server. When `unmountAll` is true active mounts are
    /// released as well.
    public func stop(unmountAll: Bool = false) {
        stateLock.lock()
        let wasRunning = running
        running = false
        let fd = listenFD
        listenFD = -1
        let timerToCancel = timer
        timer = nil
        stateLock.unlock()

        timerToCancel?.cancel()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if FileManager.default.fileExists(atPath: options.socketPath) {
            unlink(options.socketPath)
        }
        if unmountAll {
            let devices = listMounts().map { $0.device }
            for dev in devices {
                try? unmount(device: dev, mountPoint: nil)
            }
        }
        _ = wasRunning
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func acceptLoop(_ fd: Int32) {
        while isRunning {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let client = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            stateLock.lock()
            if !running {
                stateLock.unlock()
                Darwin.close(client)
                break
            }
            connectionFDs.insert(client)
            stateLock.unlock()
            workQueue.async { [weak self] in self?.serveConnection(client) }
        }
    }

    private func serveConnection(_ fd: Int32) {
        defer {
            stateLock.lock()
            connectionFDs.remove(fd)
            stateLock.unlock()
            Darwin.close(fd)
        }
        var tv = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var requestData = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 { break }
            if let nl = buffer[0..<n].firstIndex(of: 0x0A) {
                requestData.append(contentsOf: buffer[0..<nl])
                break
            }
            requestData.append(contentsOf: buffer[0..<n])
            if requestData.count > 1024 * 1024 { return }
        }
        guard !requestData.isEmpty else { return }

        let response: HelperResponse
        do {
            let request = try JSONDecoder().decode(HelperRequest.self, from: requestData)
            response = handle(request)
        } catch {
            response = HelperResponse(id: nil, ok: false, error: "malformed request", errorCode: EINVAL)
        }
        guard var payload = try? JSONEncoder().encode(response) else { return }
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                done += n
            }
        }
    }

    // MARK: - Request handling

    public func handle(_ request: HelperRequest) -> HelperResponse {
        let id = request.id
        do {
            switch request.command {
            case "ping":
                return HelperResponse(id: id, ok: true, message: HelperConstants.label)
            case "probe":
                guard let device = request.device, !device.isEmpty else {
                    throw FSError(EINVAL, "missing device")
                }
                let probe = try probeDevice(device)
                var resp = HelperResponse(id: id, ok: true, probe: probe)
                resp.message = "ok"
                return resp
            case "mount":
                guard let device = request.device, !device.isEmpty else {
                    throw FSError(EINVAL, "missing device")
                }
                let mount = try mount(device: device, readOnly: request.readOnly ?? false,
                                      volumeName: request.volumeName)
                return HelperResponse(id: id, ok: true, mount: mount)
            case "unmount":
                try unmount(device: request.device, mountPoint: request.mountPoint)
                return HelperResponse(id: id, ok: true)
            case "list":
                return HelperResponse(id: id, ok: true, mounts: listMounts())
            case "unmountAll":
                let mounts = listMounts()
                var failed: [String] = []
                for m in mounts {
                    do { try unmount(device: m.device, mountPoint: m.mountPoint) } catch {
                        failed.append("\(m.device): \(error)")
                    }
                }
                if !failed.isEmpty {
                    return HelperResponse(id: id, ok: false, error: failed.joined(separator: "; "), errorCode: EIO)
                }
                return HelperResponse(id: id, ok: true)
            default:
                throw FSError(EINVAL, "unknown command \(request.command)")
            }
        } catch {
            return HelperResponse.failure(id: id, error)
        }
    }

    // MARK: - Probing

    public func probeDevice(_ path: String) throws -> ProbeResult {
        let dev = try FileBlockDevice(path: path, writable: false)
        defer { dev.close() }
        guard let result = FilesystemProbe.probe(device: dev) else {
            throw FSError(ENODEV, "No recognized filesystem on \(path)")
        }
        return result
    }

    // MARK: - Mounting

    public func listMounts() -> [MountRecordInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return records.values.map { $0.info }.sorted { $0.mountPoint < $1.mountPoint }
    }

    public func mount(device: String, readOnly: Bool, volumeName: String?) throws -> MountRecordInfo {
        opLock.lock()
        defer { opLock.unlock() }

        // Reuse an existing live mount.
        stateLock.lock()
        if let existing = records[device] {
            stateLock.unlock()
            if Self.mountTable().contains(where: { $0.on == existing.info.mountPoint }) {
                return existing.info
            }
            stateLock.lock()
            records.removeValue(forKey: device)
            stateLock.unlock()
        } else {
            stateLock.unlock()
        }

        let probe = try probeDevice(device)
        switch probe.kind {
        case .ext2, .ext3, .ext4:
            // Let ExtVolume attempt journal recovery; mountExt falls back to
            // read-only when it throws EROFS.
            return try mountExt(device: device, probe: probe, readOnly: readOnly,
                                volumeName: volumeName)
        case .fat12, .fat16, .fat32, .exfat, .ntfs:
            let effectiveReadOnly = readOnly || !probe.canWrite
            return try mountNative(device: device, probe: probe, readOnly: effectiveReadOnly)
        default:
            throw FSError(ENOTSUP, "\(probe.kind.displayName) volumes cannot be mounted by MacFS")
        }
    }

    private func mountNative(device: String, probe: ProbeResult, readOnly: Bool) throws -> MountRecordInfo {
        var args = ["mount"]
        if readOnly { args.append("readOnly") }
        args.append(device)
        let res = try Self.runProcess("/usr/sbin/diskutil", args)
        guard res.status == 0 else {
            let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
            let reason: String
            if probe.kind == .ntfs {
                reason = "NTFS cannot be mounted: macOS has no NTFS driver"
            } else {
                reason = msg.isEmpty ? "diskutil mount failed" : msg
            }
            throw FSError(EIO, reason)
        }
        guard let mp = Self.mountPoint(forDevice: device) else {
            throw FSError(EIO, "diskutil reported success but no mount point was found")
        }
        let name = (mp as NSString).lastPathComponent
        let info = MountRecordInfo(device: device, mountPoint: mp, volumeName: name,
                                   kind: probe.kind, readOnly: readOnly, loopback: false,
                                   label: probe.label, uuid: probe.uuid)
        let rec = ActiveMount(info: info, server: nil, volume: nil, createdMountPoint: false)
        stateLock.lock()
        records[device] = rec
        stateLock.unlock()
        return info
    }

    private func mountExt(device: String, probe: ProbeResult, readOnly: Bool,
                          volumeName: String?) throws -> MountRecordInfo {
        var effectiveReadOnly = readOnly
        let dev = try FileBlockDevice(path: device, writable: !effectiveReadOnly)
        var volume: ExtVolume
        do {
            volume = try ExtVolume(device: dev, readOnly: effectiveReadOnly)
        } catch let fe as FSError where fe.posixCode == EROFS && !effectiveReadOnly {
            // Volume needs recovery or is inconsistent: fall back to read-only.
            do {
                volume = try ExtVolume(device: dev, readOnly: true)
                effectiveReadOnly = true
            } catch {
                dev.close()
                throw error
            }
        } catch {
            dev.close()
            throw error
        }

        let desiredName = Self.sanitizeVolumeName(volumeName ?? probe.label)
        guard let allocated = allocateMountPoint(desiredName, root: options.volumeRoot) else {
            volume.device.close()
            throw FSError(EIO, "Could not create a mount point in \(options.volumeRoot)")
        }

        let server = NFSServer(backend: volume)
        do {
            try server.start()
        } catch {
            volume.device.close()
            if allocated.created { rmdir(allocated.path) }
            throw error
        }

        let opts = "vers=3,tcp,port=\(server.nfsPort),mountport=\(server.mountPort)," +
            "resvport,nolocks,noatime,noowners,rsize=65536,wsize=65536,retrycnt=1"
        let res = try Self.runProcess("/sbin/mount_nfs", ["-o", opts, "127.0.0.1:/", allocated.path])
        guard res.status == 0, Self.mountTable().contains(where: { $0.on == allocated.path }) else {
            server.stop()
            volume.device.close()
            if allocated.created { rmdir(allocated.path) }
            let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw FSError(EIO, msg.isEmpty ? "mount_nfs failed" : "mount_nfs failed: \(msg)")
        }

        let info = MountRecordInfo(device: device, mountPoint: allocated.path,
                                   volumeName: allocated.name, kind: probe.kind,
                                   readOnly: effectiveReadOnly, loopback: true,
                                   label: probe.label, uuid: probe.uuid)
        let rec = ActiveMount(info: info, server: server, volume: volume,
                              createdMountPoint: allocated.created)
        stateLock.lock()
        records[device] = rec
        stateLock.unlock()
        return info
    }

    /// Picks a unique mount directory under `root` for the given volume name.
    private func allocateMountPoint(_ name: String, root: String) -> (name: String, path: String, created: Bool)? {
        let fm = FileManager.default
        for index in 0..<100 {
            let candidate = index == 0 ? name : "\(name) \(index)"
            let path = (root as NSString).appendingPathComponent(candidate)
            if fm.fileExists(atPath: path) { continue }
            if mkdir(path, 0o755) == 0 {
                return (candidate, path, true)
            }
            if errno == EEXIST { continue }
            return nil
        }
        return nil
    }

    public static func sanitizeVolumeName(_ raw: String?) -> String {
        var name = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "Untitled" }
        let bad = CharacterSet(charactersIn: "/:\\\n\r\t\0")
        name = name.components(separatedBy: bad).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name.isEmpty { name = "Untitled" }
        if name.utf8.count > 100 {
            name = String(decoding: Array(name.utf8.prefix(100)), as: UTF8.self)
        }
        return name
    }

    // MARK: - Unmounting

    public func unmount(device: String?, mountPoint: String?) throws {
        opLock.lock()
        defer { opLock.unlock() }

        var key: String?
        stateLock.lock()
        if let device = device, let rec = records[device] {
            key = device
            _ = rec
        } else if let mp = mountPoint, let found = records.first(where: { $0.value.info.mountPoint == mp }) {
            key = found.key
        }
        stateLock.unlock()

        guard let foundKey = key else {
            // Maybe it is a native mount that was created outside of MacFS.
            if let device = device, let mp = Self.mountPoint(forDevice: device) {
                let res = try Self.runProcess("/usr/sbin/diskutil", ["unmount", device])
                if res.status != 0, Self.mountTable().contains(where: { $0.on == mp }) {
                    let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw FSError(EIO, msg.isEmpty ? "Failed to unmount \(device)" : msg)
                }
                return
            }
            if let mp = mountPoint {
                if Self.mountTable().contains(where: { $0.on == mp }) {
                    let res = try Self.runProcess("/sbin/umount", [mp])
                    if res.status != 0 {
                        let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
                        throw FSError(EIO, msg.isEmpty ? "Failed to unmount \(mp)" : msg)
                    }
                    return
                }
            }
            throw FSError(ENOENT, "No MacFS mount found for \(device ?? mountPoint ?? "?")")
        }

        stateLock.lock()
        let rec = records[foundKey]
        stateLock.unlock()
        guard let rec = rec else { return }

        if let server = rec.server, let volume = rec.volume {
            // Loopback NFS mount: unmount first, then stop the server.
            let mp = rec.info.mountPoint
            if Self.mountTable().contains(where: { $0.on == mp }) {
                var res = try Self.runProcess("/sbin/umount", [mp])
                if res.status != 0 {
                    res = try Self.runProcess("/sbin/umount", ["-f", mp])
                }
                if res.status != 0, Self.mountTable().contains(where: { $0.on == mp }) {
                    let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw FSError(EIO, msg.isEmpty ? "Failed to unmount \(mp)" : msg)
                }
            }
            try? volume.sync()
            server.stop()
            volume.device.close()
            stateLock.lock()
            records.removeValue(forKey: foundKey)
            stateLock.unlock()
            if rec.createdMountPoint {
                rmdir(rec.info.mountPoint)
            }
        } else {
            // Native mount: use diskutil.
            let mp = rec.info.mountPoint
            if Self.mountTable().contains(where: { $0.on == mp }) {
                var res = try Self.runProcess("/usr/sbin/diskutil", ["unmount", rec.info.device])
                if res.status != 0, Self.mountTable().contains(where: { $0.on == mp }) {
                    res = try Self.runProcess("/usr/sbin/diskutil", ["unmount", "force", rec.info.device])
                }
                if res.status != 0, Self.mountTable().contains(where: { $0.on == mp }) {
                    let msg = (res.err.isEmpty ? res.out : res.err).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw FSError(EIO, msg.isEmpty ? "Failed to unmount \(mp)" : msg)
                }
            }
            stateLock.lock()
            records.removeValue(forKey: foundKey)
            stateLock.unlock()
        }
    }

    /// Periodically drops records whose mount point disappeared (user ran
    /// `umount`/`diskutil unmount`, or the device was unplugged).
    public func checkMounts() {
        guard opLock.try() else { return }
        defer { opLock.unlock() }
        let table = Self.mountTable()
        let mountedPoints = Set(table.map { $0.on })

        stateLock.lock()
        let snapshot = records
        stateLock.unlock()

        for (key, rec) in snapshot where !mountedPoints.contains(rec.info.mountPoint) {
            if let server = rec.server, let volume = rec.volume {
                try? volume.sync()
                server.stop()
                volume.device.close()
                if rec.createdMountPoint {
                    rmdir(rec.info.mountPoint)
                }
            }
            stateLock.lock()
            records.removeValue(forKey: key)
            stateLock.unlock()
        }
    }

    // MARK: - System helpers

    public struct MountEntry {
        public let from: String
        public let on: String
        public let type: String
    }

    public static func mountTable() -> [MountEntry] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let mounts = buf else { return [] }
        var result: [MountEntry] = []
        result.reserveCapacity(Int(n))
        for i in 0..<Int(n) {
            var m = mounts[i]
            let from = cString(&m.f_mntfromname)
            let on = cString(&m.f_mntonname)
            let type = cString(&m.f_fstypename)
            result.append(MountEntry(from: from, on: on, type: type))
        }
        return result
    }

    private static func cString<T>(_ value: inout T) -> String {
        let capacity = MemoryLayout<T>.size
        return withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
    }

    public static func mountPoint(forDevice device: String) -> String? {
        if let entry = mountTable().first(where: { $0.from == device }) {
            return entry.on
        }
        // Some tools report the raw device as /dev/rdiskN; accept that too.
        if device.hasPrefix("/dev/disk") || device.hasPrefix("/dev/rdisk") {
            return nil
        }
        return nil
    }

    @discardableResult
    public static func runProcess(_ path: String, _ args: [String], timeout: TimeInterval = 120) throws -> (status: Int32, out: String, err: String) {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw FSError(ENOENT, "\(path) not found")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice
        try proc.run()

        // Read both pipes concurrently to avoid pipe-buffer deadlocks.
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if proc.isRunning {
            proc.terminate()
            usleep(200_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        proc.waitUntilExit()
        group.wait()
        let out = String(decoding: outData, as: UTF8.self)
        let err = String(decoding: errData, as: UTF8.self)
        return (proc.terminationStatus, out, err)
    }
}
