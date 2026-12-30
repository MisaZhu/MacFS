import Foundation
import MacFSCore

/// Headless command line modes for testing and automation.
struct HeadlessCLI {
    let args: [String]

    private static let knownFlags: Set<String> = [
        "--scan", "--automount-once", "--mount", "--unmount", "--list-mounts",
        "--helper-status", "--help",
    ]

    static func parse(_ args: [String]) -> HeadlessCLI? {
        guard let first = args.first else { return nil }
        // If launched by Finder/LaunchServices, args may contain -psn_* etc.
        if first.hasPrefix("-psn_") || first.hasPrefix("-NS") || first.hasPrefix("-Apple") {
            return nil
        }
        if knownFlags.contains(first) {
            return HeadlessCLI(args: args)
        }
        return nil
    }

    private func printErr(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private func printJSON<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) {
            print(s)
        }
    }

    func run() -> Int32 {
        guard let command = args.first else { return 64 }
        let rest = Array(args.dropFirst())
        switch command {
        case "--help":
            print("""
            Usage: MacFS <command>

              (no arguments)         Launch the MacFS menu bar app
              --scan                 Print detected volumes and filesystem probes as JSON
              --automount-once       Mount all eligible unmounted volumes via the helper
              --mount <device>       Mount a device via the helper (add --read-only)
              --unmount <device|mp>  Unmount a volume via the helper
              --list-mounts          Print volumes currently mounted by the helper
              --helper-status        Report whether the helper daemon is reachable
            """)
            return 0

        case "--scan":
            let summaries = AppModel.scanSummaries()
            printJSON(summaries)
            return 0

        case "--helper-status":
            if HelperClient.isDaemonRunning() {
                print("running")
                return 0
            }
            print("not installed")
            return 1

        case "--list-mounts":
            do {
                let mounts = try HelperClient(timeout: 15).listMounts()
                printJSON(mounts)
                return 0
            } catch {
                printErr("error: \(error)")
                return 1
            }

        case "--mount":
            guard let device = rest.first(where: { !$0.hasPrefix("--") }) else {
                printErr("usage: MacFS --mount <device> [--read-only] [--name NAME]")
                return 64
            }
            var readOnly = false
            var name: String?
            var i = 0
            while i < rest.count {
                let a = rest[i]
                if a == "--read-only" { readOnly = true }
                if a == "--name", i + 1 < rest.count { name = rest[i + 1]; i += 1 }
                i += 1
            }
            do {
                let rec = try HelperClient(timeout: 120).mount(device: device, readOnly: readOnly, volumeName: name)
                printJSON(rec)
                return 0
            } catch {
                printErr("mount failed: \(error)")
                return 1
            }

        case "--unmount":
            guard let target = rest.first else {
                printErr("usage: MacFS --unmount <device|mountpoint>")
                return 64
            }
            do {
                try HelperClient(timeout: 60).unmount(device: target, mountPoint: target)
                print("Unmounted \(target)")
                return 0
            } catch {
                printErr("unmount failed: \(error)")
                return 1
            }

        case "--automount-once":
            let readOnly = rest.contains("--read-only")
            let client = HelperClient(timeout: 120)
            guard HelperClient.isDaemonRunning() else {
                printErr("error: MacFS helper is not running")
                return 1
            }
            let candidates = DiskScanner.candidates()
            let table = HelperService.mountTable()
            let existing = Set(((try? client.listMounts()) ?? []).map { $0.device })
            for c in candidates {
                if existing.contains(c.device) { continue }
                if table.contains(where: { $0.from == c.device }) { continue }
                guard let probe = try? client.probe(device: c.device) else { continue }
                if probe.unsupportedReason != nil { continue }
                let eligible = probe.kind.isExt || probe.kind.isFAT || probe.kind == .exfat
                if !eligible { continue }
                do {
                    let rec = try client.mount(device: c.device, readOnly: readOnly)
                    print("Mounted \(c.device) (\(probe.kind.rawValue)) at \(rec.mountPoint)")
                } catch {
                    printErr("Failed to mount \(c.device): \(error)")
                }
            }
            let mounts = (try? client.listMounts()) ?? []
            printJSON(mounts)
            return 0

        default:
            printErr("Unknown command \(command)")
            return 64
        }
    }
}
