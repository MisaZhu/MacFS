import Foundation
import Darwin
import MacFSCore

let helperVersion = "1.0.0"

func printErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}

func runAsRootCheck() -> Bool {
    if geteuid() != 0 {
        printErr("macfs-helper: this command must be run as root")
        return false
    }
    return true
}

// MARK: - Install / uninstall

func helperPlist() -> String {
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t<string>\(HelperConstants.label)</string>
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t<string>\(HelperConstants.installedExecutablePath)</string>
    \t\t<string>--daemon</string>
    \t</array>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>KeepAlive</key>
    \t<true/>
    \t<key>StandardOutPath</key>
    \t<string>\(HelperConstants.logPath)</string>
    \t<key>StandardErrorPath</key>
    \t<string>\(HelperConstants.logPath)</string>
    \t<key>ProcessType</key>
    \t<string>Interactive</string>
    </dict>
    </plist>

    """
}

func currentExecutablePath() -> String {
    let raw = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let url = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
    return url.path
}

/// Returns the enclosing `.app` bundle when `path` is an executable inside
/// `Foo.app/Contents/MacOS/`. Release builds ship the helper as a tiny app
/// bundle so macOS allows adding it to Full Disk Access.
func enclosingAppBundle(forExecutable path: String) -> String? {
    let url = URL(fileURLWithPath: path)
    let macOSDir = url.deletingLastPathComponent()
    guard macOSDir.lastPathComponent == "MacOS" else { return nil }
    let contentsDir = macOSDir.deletingLastPathComponent()
    guard contentsDir.lastPathComponent == "Contents" else { return nil }
    let bundle = contentsDir.deletingLastPathComponent()
    guard bundle.pathExtension == "app" else { return nil }
    return bundle.path
}

func helperAppInfoPlist() -> String {
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>CFBundleDevelopmentRegion</key>
    \t<string>en</string>
    \t<key>CFBundleExecutable</key>
    \t<string>macfs-helper</string>
    \t<key>CFBundleIdentifier</key>
    \t<string>\(HelperConstants.bundleIdentifier)</string>
    \t<key>CFBundleInfoDictionaryVersion</key>
    \t<string>6.0</string>
    \t<key>CFBundleName</key>
    \t<string>MacFS Helper</string>
    \t<key>CFBundleDisplayName</key>
    \t<string>MacFS Helper</string>
    \t<key>CFBundlePackageType</key>
    \t<string>APPL</string>
    \t<key>CFBundleShortVersionString</key>
    \t<string>\(helperVersion)</string>
    \t<key>CFBundleVersion</key>
    \t<string>1</string>
    \t<key>LSBackgroundOnly</key>
    \t<true/>
    \t<key>LSUIElement</key>
    \t<true/>
    \t<key>NSRemovableVolumesUsageDescription</key>
    \t<string>MacFS reads Linux ext2/3/4 volumes on SD cards and USB drives.</string>
    </dict>
    </plist>

    """
}

func chownRecursive(_ path: String, uid: uid_t, gid: gid_t) {
    Darwin.chown(path, uid, gid)
    guard let enumerator = FileManager.default.enumerator(atPath: path) else { return }
    for case let rel as String in enumerator {
        Darwin.chown((path as NSString).appendingPathComponent(rel), uid, gid)
    }
}

func installDaemon() -> Int32 {
    guard runAsRootCheck() else { return 1 }
    let fm = FileManager.default
    let src = currentExecutablePath()
    guard fm.isExecutableFile(atPath: src) else {
        printErr("macfs-helper: cannot locate own executable at \(src)")
        return 1
    }
    let installedBundle = HelperConstants.installedBundlePath
    let installedExe = HelperConstants.installedExecutablePath
    do {
        let privDir = (installedBundle as NSString).deletingLastPathComponent
        if !fm.fileExists(atPath: privDir) {
            try fm.createDirectory(atPath: privDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o755])
        }

        // Release active mounts and stop the previous daemon before replacing
        // its files.
        if HelperClient.isDaemonRunning() {
            if let resp = try? HelperClient().send(HelperRequest(command: "unmountAll")), !resp.ok {
                printErr("macfs-helper: warning: could not unmount all: \(resp.error ?? "")")
            }
        }
        _ = try? HelperService.runProcess("/bin/launchctl", ["bootout", "system/\(HelperConstants.label)"])
        usleep(300_000)

        // Remove previous installs: both the app-bundle layout and the old
        // plain-binary layout.
        if fm.fileExists(atPath: installedBundle) {
            try fm.removeItem(atPath: installedBundle)
        }
        if fm.fileExists(atPath: HelperConstants.legacyInstalledPath) {
            unlink(HelperConstants.legacyInstalledPath)
        }

        if let srcBundle = enclosingAppBundle(forExecutable: src) {
            // Installed from MacFS.app: copy the pre-signed helper app bundle
            // verbatim so the bundled and installed executables stay identical.
            try fm.copyItem(atPath: srcBundle, toPath: installedBundle)
        } else {
            // Running from a raw build product (swift build): assemble and
            // ad-hoc sign a minimal app bundle.
            let contents = (installedBundle as NSString).appendingPathComponent("Contents")
            let macOS = (contents as NSString).appendingPathComponent("MacOS")
            try fm.createDirectory(atPath: macOS, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o755])
            let destExe = (macOS as NSString).appendingPathComponent("macfs-helper")
            try fm.copyItem(atPath: src, toPath: destExe)
            chmod(destExe, 0o755)
            try helperAppInfoPlist().write(toFile: (contents as NSString).appendingPathComponent("Info.plist"),
                                           atomically: true, encoding: .utf8)
            let sign = try HelperService.runProcess("/usr/bin/codesign", [
                "--force", "--sign", "-", "--timestamp=none",
                "--identifier", HelperConstants.bundleIdentifier, installedBundle,
            ])
            if sign.status != 0 {
                let msg = (sign.err.isEmpty ? sign.out : sign.err).trimmingCharacters(in: .whitespacesAndNewlines)
                printErr("macfs-helper: codesign failed: \(msg)")
                return 1
            }
        }

        guard fm.isExecutableFile(atPath: installedExe) else {
            printErr("macfs-helper: installed executable missing at \(installedExe)")
            return 1
        }
        chownRecursive(installedBundle, uid: 0, gid: 0)
        chmod(installedBundle, 0o755)
        _ = try? HelperService.runProcess("/bin/chmod", ["-R", "a+rX,go-w", installedBundle])
        chmod(installedExe, 0o755)

        let plistDir = (HelperConstants.plistPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: plistDir, withIntermediateDirectories: true)
        try helperPlist().write(toFile: HelperConstants.plistPath, atomically: true, encoding: .utf8)
        chmod(HelperConstants.plistPath, 0o644)
        chown(HelperConstants.plistPath, 0, 0)

        var started = false
        if let res = try? HelperService.runProcess("/bin/launchctl", ["bootstrap", "system", HelperConstants.plistPath]),
           res.status == 0 {
            started = true
        } else if let res = try? HelperService.runProcess("/bin/launchctl", ["load", "-w", HelperConstants.plistPath]),
                  res.status == 0 {
            started = true
        }
        if !started {
            printErr("macfs-helper: failed to load launchd daemon")
            return 1
        }

        for _ in 0..<60 {
            if HelperClient.isDaemonRunning() {
                print("MacFS helper installed and running.")
                return 0
            }
            usleep(100_000)
        }
        printErr("macfs-helper: daemon started but the helper socket did not respond (see \(HelperConstants.logPath))")
        return 1
    } catch {
        printErr("macfs-helper: install failed: \(error)")
        return 1
    }
}

func uninstallDaemon() -> Int32 {
    guard runAsRootCheck() else { return 1 }
    let fm = FileManager.default
    if HelperClient.isDaemonRunning() {
        if let resp = try? HelperClient().send(HelperRequest(command: "unmountAll")), !resp.ok {
            printErr("macfs-helper: warning: could not unmount all: \(resp.error ?? "")")
        }
    }
    _ = try? HelperService.runProcess("/bin/launchctl", ["bootout", "system/\(HelperConstants.label)"])
    usleep(300_000)
    _ = try? HelperService.runProcess("/bin/launchctl", ["unload", "-w", HelperConstants.plistPath])
    unlink(HelperConstants.socketPath)
    if fm.fileExists(atPath: HelperConstants.plistPath) {
        try? fm.removeItem(atPath: HelperConstants.plistPath)
    }
    if fm.fileExists(atPath: HelperConstants.installedBundlePath) {
        try? fm.removeItem(atPath: HelperConstants.installedBundlePath)
    }
    if fm.fileExists(atPath: HelperConstants.legacyInstalledPath) {
        unlink(HelperConstants.legacyInstalledPath)
    }
    print("MacFS helper uninstalled.")
    return 0
}

// MARK: - Daemon

func runDaemon(socketPath: String, volumeRoot: String) -> Never {
    var options = HelperService.Options(socketPath: socketPath)
    options.volumeRoot = volumeRoot
    let service = HelperService(options: options)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sigQueue = DispatchQueue(label: "com.misa.MacFS.helper.signals")
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: sigQueue)
        src.setEventHandler {
            service.stop()
            exit(0)
        }
        src.resume()
        sources.append(src)
    }
    do {
        try service.start()
    } catch {
        printErr("macfs-helper: failed to start: \(error)")
        exit(1)
    }
    print("macfs-helper \(helperVersion) listening on \(socketPath)")
    fflush(stdout)
    dispatchMain()
}

// MARK: - CLI

func usage() -> Never {
    print("""
    Usage: macfs-helper <command> [options]

      --daemon [--socket PATH]
      status | ping
      probe <device>
      mount <device> [--read-only] [--name NAME]
      unmount <device|mountpoint>
      unmount-all
      list
      install
      uninstall
      --version | --help
    """)
    exit(0)
}

func sendRequest(_ request: HelperRequest, socketPath: String) throws -> HelperResponse {
    let client = HelperClient(socketPath: socketPath)
    if client.isRunningDaemon() {
        return try client.send(request)
    }
    if geteuid() == 0 && request.command == "probe" {
        // Probe directly without a daemon (handy for diagnostics).
        let svc = HelperService(options: .init(socketPath: "/nonexistent/macfs-helper-\(getpid()).sock"))
        return svc.handle(request)
    }
    throw FSError(ENOENT, "MacFS helper is not running. Install it from the MacFS app or run 'macfs-helper install' as root.")
}

extension HelperClient {
    func isRunningDaemon() -> Bool {
        guard let resp = try? send(HelperRequest(command: "ping")) else { return false }
        return resp.ok
    }
}

let args = Array(CommandLine.arguments.dropFirst())

if args.isEmpty || args.contains("--help") || args.contains("-h") {
    usage()
}

if args.contains("--version") {
    print("macfs-helper \(helperVersion)")
    exit(0)
}

// Extract --socket option.
var socketPath = HelperConstants.socketPath
var volumeRoot = "/Volumes"
var positional: [String] = []
var readOnly = false
var volumeName: String?
var i = 0
while i < args.count {
    let a = args[i]
    switch a {
    case "--socket":
        if i + 1 < args.count { socketPath = args[i + 1]; i += 1 }
    case "--volume-root":
        if i + 1 < args.count { volumeRoot = args[i + 1]; i += 1 }
    case "--read-only", "--readonly", "-r":
        readOnly = true
    case "--name":
        if i + 1 < args.count { volumeName = args[i + 1]; i += 1 }
    case "--daemon", "--version", "--help", "-h":
        break
    default:
        if a.hasPrefix("--socket=") {
            socketPath = String(a.dropFirst("--socket=".count))
        } else if a.hasPrefix("--name=") {
            volumeName = String(a.dropFirst("--name=".count))
        } else {
            positional.append(a)
        }
    }
    i += 1
}

let command = positional.first ?? (args.contains("--daemon") ? "daemon" : "")

switch command {
case "daemon":
    runDaemon(socketPath: socketPath, volumeRoot: volumeRoot)
case "install":
    exit(installDaemon())
case "uninstall":
    exit(uninstallDaemon())
case "status", "ping":
    if HelperClient.isDaemonRunning(socketPath: socketPath) {
        print("running")
        exit(0)
    } else {
        printErr("not running")
        exit(1)
    }
case "probe":
    guard positional.count >= 2 else { printErr("usage: macfs-helper probe <device>"); exit(64) }
    do {
        let resp = try sendRequest(HelperRequest(command: "probe", device: positional[1]), socketPath: socketPath)
        if !resp.ok {
            printErr("probe failed: \(resp.error ?? "unknown error")")
            exit(1)
        }
        if let probe = resp.probe { printJSON(probe); exit(0) }
    } catch {
        printErr("probe failed: \(error)")
        exit(1)
    }
case "mount":
    guard positional.count >= 2 else { printErr("usage: macfs-helper mount <device> [--read-only] [--name NAME]"); exit(64) }
    do {
        let resp = try sendRequest(HelperRequest(command: "mount", device: positional[1],
                                                 readOnly: readOnly, volumeName: volumeName),
                                   socketPath: socketPath)
        if !resp.ok {
            printErr("mount failed: \(resp.error ?? "unknown error")")
            exit(1)
        }
        if let m = resp.mount {
            printJSON(m)
            exit(0)
        }
    } catch {
        printErr("mount failed: \(error)")
        exit(1)
    }
case "unmount", "umount":
    guard positional.count >= 2 else { printErr("usage: macfs-helper unmount <device|mountpoint>"); exit(64) }
    do {
        let resp = try sendRequest(HelperRequest(command: "unmount", device: positional[1], mountPoint: positional[1]),
                                   socketPath: socketPath)
        if !resp.ok {
            printErr("unmount failed: \(resp.error ?? "unknown error")")
            exit(1)
        }
        print("Unmounted \(positional[1])")
        exit(0)
    } catch {
        printErr("unmount failed: \(error)")
        exit(1)
    }
case "unmount-all":
    do {
        let resp = try sendRequest(HelperRequest(command: "unmountAll"), socketPath: socketPath)
        if !resp.ok {
            printErr("unmount-all failed: \(resp.error ?? "unknown error")")
            exit(1)
        }
        print("All MacFS mounts released.")
        exit(0)
    } catch {
        printErr("unmount-all failed: \(error)")
        exit(1)
    }
case "list":
    do {
        let resp = try sendRequest(HelperRequest(command: "list"), socketPath: socketPath)
        if !resp.ok {
            printErr("list failed: \(resp.error ?? "unknown error")")
            exit(1)
        }
        printJSON(resp.mounts ?? [])
        exit(0)
    } catch {
        printErr("list failed: \(error)")
        exit(1)
    }
default:
    printErr("macfs-helper: unknown command '\(command)'")
    usage()
}
