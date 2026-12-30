import Foundation
import Testing
@testable import MacFSCore

@Suite("helper service and socket protocol")
struct HelperServiceTests {

   private func startService() throws -> (service: HelperService, socket: String, dir: URL) {
        // Keep the socket path short: sockaddr_un.sun_path is limited to 104 bytes.
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".scratch/h-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let socket = base.appendingPathComponent("s.sock").path
        let volRoot = base.appendingPathComponent("Volumes").path
        try FileManager.default.createDirectory(atPath: volRoot, withIntermediateDirectories: true)
        let options = HelperService.Options(socketPath: socket, socketMode: 0o600,
                                            volumeRoot: volRoot, watcherInterval: 0.2)
        let service = HelperService(options: options)
        try service.start()
        return (service, socket, base)
    }

    @Test func sanitizeVolumeName() {
        #expect(HelperService.sanitizeVolumeName(nil) == "Untitled")
        #expect(HelperService.sanitizeVolumeName("") == "Untitled")
        #expect(HelperService.sanitizeVolumeName("   ") == "Untitled")
        #expect(HelperService.sanitizeVolumeName("My Disk") == "My Disk")
        #expect(HelperService.sanitizeVolumeName("a/b:c") == "a-b-c")
        #expect(HelperService.sanitizeVolumeName("../etc") == "-etc" || HelperService.sanitizeVolumeName("../etc") == "etc")
        #expect(!HelperService.sanitizeVolumeName("../etc").contains("/"))
        #expect(HelperService.sanitizeVolumeName("..") == "Untitled")
        #expect(HelperService.sanitizeVolumeName("...") == "Untitled")
        let long = String(repeating: "x", count: 300)
        #expect(HelperService.sanitizeVolumeName(long).utf8.count <= 100)
        let unicode = "测试 卷"
        #expect(HelperService.sanitizeVolumeName(unicode) == unicode)
    }

    @Test func socketPingAndProbe() throws {
        let (service, socket, dir) = try startService()
        defer {
            service.stop()
            try? FileManager.default.removeItem(at: dir)
        }

        let client = HelperClient(socketPath: socket)
        #expect(try client.ping())
        #expect(HelperClient.isDaemonRunning(socketPath: socket))

        // Probe an ext4 image through the daemon.
        let root = try TestFS.makeTempDir("helperroot")
        try Data("hello".utf8).write(to: root.appendingPathComponent("hello.txt"))
        let imgDir = try TestFS.makeTempDir("helperimg")
        let img = try TestFS.makeExtImage(dir: imgDir, name: "h.img", type: "ext4", sizeMB: 16,
                                          blockSize: 1024, label: "HELPER_VOL", rootDir: root)
        let probe = try client.probe(device: img.path)
        #expect(probe.kind == .ext4)
        #expect(probe.label == "HELPER_VOL")
        #expect(probe.canWrite)
        #expect(probe.blockSize == 1024)

        // Probe of a missing device produces an error response, not a crash.
        #expect(throws: (any Error).self) { _ = try client.probe(device: "/nonexistent/device") }

        // Probe of a non-filesystem file.
        let junk = imgDir.appendingPathComponent("junk.bin")
        try Data(count: 8192).write(to: junk)
        do {
            _ = try client.probe(device: junk.path)
            Issue.record("probe of junk file should fail")
        } catch let fe as FSError {
            #expect(fe.posixCode == ENODEV)
        }

        // List is initially empty.
        #expect(try client.listMounts().isEmpty)

        // Unknown command maps to a failure response with EINVAL.
        let resp = try client.send(HelperRequest(command: "frobnicate"))
        #expect(!resp.ok)
        #expect(resp.errorCode == EINVAL)

        // Direct handle() with missing device argument.
        let missing = service.handle(HelperRequest(command: "probe"))
        #expect(!missing.ok)
        #expect(missing.errorCode == EINVAL)
    }

    @Test func mountFailureCleansUp() throws {
        // Only meaningful without root; as root mount_nfs would actually mount.
        guard geteuid() != 0 else { return }
        guard E2Tools.available("mke2fs") else { return }
        let (service, socket, dir) = try startService()
        defer {
            service.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        let imgDir = try TestFS.makeTempDir("helpermount")
        let img = try TestFS.makeExtImage(dir: imgDir, name: "m.img", type: "ext4", sizeMB: 16,
                                          blockSize: 1024, label: "MNT_FAIL")
        let client = HelperClient(socketPath: socket)
        do {
            _ = try client.mount(device: img.path)
            Issue.record("mount should fail when not running as root")
        } catch let fe as FSError {
            #expect(fe.posixCode == EIO)
            #expect(fe.message.contains("mount_nfs failed"), "\(fe.message)")
        }
        // No record left behind and no dangling mount directory.
        #expect(try client.listMounts().isEmpty)
        let volRoot = dir.appendingPathComponent("Volumes")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: volRoot.path)
        #expect(leftovers.isEmpty, "mount point was not cleaned up: \(leftovers)")
        // Volume image should still be consistent (no writes were made).
        #expect(try E2Tools.run("e2fsck", ["-fn", img.path]).status == 0)

        // Unmount of unknown target reports ENOENT.
        do {
            try client.unmount(mountPoint: "/Volumes/DoesNotExist")
            Issue.record("unmount should fail")
        } catch let fe as FSError {
            #expect(fe.posixCode == ENOENT)
        }
    }

    @Test func stopsCleanly() throws {
        let (service, socket, dir) = try startService()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(service.isRunning)
        #expect(FileManager.default.fileExists(atPath: socket))
        service.stop()
        #expect(!service.isRunning)
        #expect(!FileManager.default.fileExists(atPath: socket))
        #expect(!HelperClient.isDaemonRunning(socketPath: socket))
        // Connecting to a dead socket fails cleanly.
        let client = HelperClient(socketPath: socket, timeout: 1)
        #expect(throws: (any Error).self) { _ = try client.ping() }
    }

    @Test func concurrentClients() throws {
        let (service, socket, dir) = try startService()
        defer {
            service.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        let client = HelperClient(socketPath: socket)
        let group = DispatchGroup()
        let lock = NSLock()
        var pings = 0
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                let c = HelperClient(socketPath: socket)
                for _ in 0..<10 {
                    if let r = try? c.send(HelperRequest(command: "ping")), r.ok {
                        lock.lock()
                        pings += 1
                        lock.unlock()
                    }
                }
            }
        }
        group.wait()
        #expect(pings == 80)
        #expect(try client.ping())
    }
}
