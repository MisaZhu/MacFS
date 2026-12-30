import Foundation
import Darwin
import AppKit
import SwiftUI
import DiskArbitration
import MacFSCore

// MARK: - Disk enumeration

struct DiskCandidate: Codable, Hashable {
    let bsdName: String
    let content: String
    let size: UInt64
    let volumeName: String?
    let wholeDisk: Bool

    var device: String { "/dev/\(bsdName)" }
}

enum DiskScanner {
    /// Content types that can never hold one of our supported filesystems.
    private static let skipContents: Set<String> = [
        "Microsoft Reserved", "BIOS Boot", "Linux Swap", "Linux LVM", "Linux RAID",
    ]
    private static let skipContentPrefixes = ["Apple_", "Linux_raid", "Linux_LVM", "Linux_swap"]

    static func shouldConsider(content: String) -> Bool {
        if content.isEmpty { return false }
        if content.contains("partition_scheme") { return false }
        if content.hasPrefix("Apple_") { return false }
        for p in skipContentPrefixes where content.hasPrefix(p) { return false }
        if skipContents.contains(content) { return false }
        return true
    }

    static func candidates() -> [DiskCandidate] {
        let res = try? HelperService.runProcess("/usr/sbin/diskutil", ["list", "-plist"], timeout: 15)
        guard let out = res?.out, let data = out.data(using: .utf8) else { return [] }
        return candidates(fromPlist: data)
    }

    static func candidates(fromPlist data: Data) -> [DiskCandidate] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any],
              let entries = dict["AllDisksAndPartitions"] as? [[String: Any]] else {
            return []
        }
        var result: [DiskCandidate] = []
        var seen = Set<String>()

        func add(_ dict: [String: Any], wholeDisk: Bool) {
            guard let id = dict["DeviceIdentifier"] as? String, !id.isEmpty else { return }
            let content = dict["Content"] as? String ?? ""
            guard shouldConsider(content: content) else { return }
            guard seen.insert(id).inserted else { return }
            let size = (dict["Size"] as? NSNumber)?.uint64Value ?? 0
            let name = dict["VolumeName"] as? String
            result.append(DiskCandidate(bsdName: id, content: content, size: size,
                                        volumeName: name, wholeDisk: wholeDisk))
        }

        for entry in entries {
            if let parts = entry["Partitions"] as? [[String: Any]], !parts.isEmpty {
                for p in parts { add(p, wholeDisk: false) }
            }
            // APFS volumes live under "Volumes"; they are Apple filesystems we skip.
            if let volumes = entry["Volumes"] as? [[String: Any]] {
                _ = volumes
            }
            if entry["Partitions"] == nil {
                add(entry, wholeDisk: true)
            } else if let parts = entry["Partitions"] as? [[String: Any]], parts.isEmpty {
                add(entry, wholeDisk: true)
            }
        }
        return result
    }
}

// MARK: - Volume model

struct VolumeItem: Identifiable, Equatable {
    let device: String
    let bsdName: String
    let contentHint: String
    let size: UInt64
    let volumeName: String?
    let probe: ProbeResult?
    let probeError: String?
    let probePermissionDenied: Bool
    let mountPoint: String?
    let mountedByMacFS: Bool
    let readOnlyMount: Bool
    let isBusy: Bool
    let canUseHelper: Bool

    var id: String { device }

    var kind: FSKind { probe?.kind ?? .unknown }

    var displayName: String {
        if let label = probe?.label, !label.isEmpty { return label }
        if let vn = volumeName, !vn.isEmpty { return vn }
        if let mp = mountPoint { return (mp as NSString).lastPathComponent }
        return bsdName
    }

    var isMounted: Bool { mountPoint != nil }

    var sizeText: String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        fmt.allowedUnits = [.useMB, .useGB, .useTB]
        return fmt.string(fromByteCount: Int64(size))
    }

    var subtitle: String {
        var parts = [bsdName]
        let kindText: String
        if kind != .unknown {
            kindText = kind.displayName
        } else if probePermissionDenied && !isMounted {
            kindText = "No access"
        } else {
            kindText = "Unrecognized"
        }
        parts.append(kindText)
        if size > 0 { parts.append(sizeText) }
        return parts.joined(separator: "  •  ")
    }

    var statusText: String {
        if isMounted {
            if let mp = mountPoint { return "Mounted at \(mp)" + (readOnlyMount ? " (read-only)" : "") }
        }
        if let unsupported = probe?.unsupportedReason {
            return "Unsupported: \(unsupported)"
        }
        if probe == nil {
            if probePermissionDenied {
                return "Access denied by macOS — grant the MacFS helper Full Disk Access"
            }
            if let err = probeError {
                return "Cannot read device: \(err)"
            }
        }
        if !canUseHelper && kind.isExt {
            return "Requires the MacFS helper"
        }
        if kind == .ntfs {
            return "NTFS is read-only/unsupported on this macOS"
        }
        return "Not mounted"
    }

    var canMount: Bool {
        guard let probe = probe else { return false }
        if probe.unsupportedReason != nil { return false }
        switch probe.kind {
        case .ext2, .ext3, .ext4:
            return canUseHelper
        case .fat12, .fat16, .fat32, .exfat:
            return true
        case .ntfs:
            return false // no built-in NTFS writer/mounter on this macOS
        default:
            return false
        }
    }

    var canUnmount: Bool { isMounted }
}

/// A summary row used by the headless CLI.
struct ScanSummary: Codable {
    let device: String
    let bsdName: String
    let content: String
    let size: UInt64
    let kind: String
    let label: String?
    let canWrite: Bool?
    let readOnlyReason: String?
    let unsupportedReason: String?
    let probeError: String?
    let mountPoint: String?
    let mountedByMacFS: Bool
}

// MARK: - DiskArbitration monitor

final class DiskEventMonitor {
    private var session: DASession?
    private let queue = DispatchQueue(label: "com.misa.MacFS.disk-events")
    private let onChange: () -> Void

    init?(onChange: @escaping () -> Void) {
        self.onChange = onChange
        guard let s = DASessionCreate(kCFAllocatorDefault) else { return nil }
        session = s
        DASessionSetDispatchQueue(s, queue)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(s, nil, diskAppearedCallback, ctx)
        DARegisterDiskDisappearedCallback(s, nil, diskDisappearedCallback, ctx)
        DARegisterDiskDescriptionChangedCallback(s, nil, nil, diskDescriptionChangedCallback, ctx)
    }

    fileprivate func fire() {
        onChange()
    }

    deinit {
        if let s = session {
            DASessionSetDispatchQueue(s, nil)
        }
    }
}

private func diskAppearedCallback(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskEventMonitor>.fromOpaque(context).takeUnretainedValue().fire()
}

private func diskDisappearedCallback(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskEventMonitor>.fromOpaque(context).takeUnretainedValue().fire()
}

private func diskDescriptionChangedCallback(_ disk: DADisk, _ keys: CFArray, _ context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<DiskEventMonitor>.fromOpaque(context).takeUnretainedValue().fire()
}

// MARK: - App model

final class AppModel: ObservableObject {
    @Published var volumes: [VolumeItem] = []
    @Published var helperRunning = false
    @Published var helperOutdated = false
    @Published var isInstallingHelper = false
    /// True when the helper is running but macOS denied raw device access
    /// (Full Disk Access / Removable Volumes TCC consent is missing).
    @Published var needsFullDiskAccess = false
    @Published var autoMount: Bool {
        didSet {
            UserDefaults.standard.set(autoMount, forKey: Keys.autoMount)
            if autoMount && !oldValue { refresh(force: true) }
        }
    }
    @Published var readOnlyMounts: Bool {
        didSet { UserDefaults.standard.set(readOnlyMounts, forKey: Keys.readOnly) }
    }
    @Published var lastError: String?

    private enum Keys {
        static let autoMount = "autoMountEnabled"
        static let readOnly = "mountReadOnly"
    }

    private var monitor: DiskEventMonitor?
    private var timer: Timer?
    private var started = false
    private var isRefreshing = false
    private var needsRefresh = false
    private var attempted = Set<String>()
    private var ignored = Set<String>()

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.autoMount) == nil {
            autoMount = true
        } else {
            autoMount = defaults.bool(forKey: Keys.autoMount)
        }
        readOnlyMounts = defaults.bool(forKey: Keys.readOnly)
    }

    deinit {
        timer?.invalidate()
    }

    func start() {
        guard !started else { return }
        started = true
        monitor = DiskEventMonitor { [weak self] in
            DispatchQueue.main.async { self?.refresh(force: false) }
        }
        let t = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh(force: true)
    }

    // MARK: Refresh pipeline

    func refresh(force: Bool) {
        if isRefreshing {
            needsRefresh = true
            return
        }
        isRefreshing = true
        let helperUp = HelperClient.isDaemonRunning()
        if helperUp && !helperRunning {
            // The helper just came up (for example after a reinstall); allow
            // auto-mount to retry devices attempted while it was unavailable.
            attempted.removeAll()
        }
        helperRunning = helperUp

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let candidates = DiskScanner.candidates()
            let mountTable = HelperService.mountTable()
            let mountPoints = Set(mountTable.map { $0.on })

            var helperMounts: [MountRecordInfo] = []
            let client = HelperClient(timeout: 15)
            if helperUp {
                helperMounts = (try? client.listMounts()) ?? []
            }
            let outdated = helperUp && Self.isInstalledHelperOutdated()
            let liveHelperMounts = helperMounts.filter { mountPoints.contains($0.mountPoint) }

            // Probe every candidate on each refresh so capability changes
            // (for example after a helper reinstall or journal recovery) show up
            // without restarting the app.
            var probes: [String: ProbeResult] = [:]
            var probeErrors: [String: String] = [:]
            var deniedDevices = Set<String>()
            for c in candidates {
                let outcome = Self.probeDevice(c.device, helper: helperUp ? client : nil)
                if let p = outcome.probe {
                    probes[c.device] = p
                } else if let e = outcome.error {
                    probeErrors[c.device] = e
                    if helperUp && outcome.permissionDenied {
                        deniedDevices.insert(c.device)
                    }
                }
            }

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.helperOutdated = outdated
                self.needsFullDiskAccess = !deniedDevices.isEmpty
                self.apply(candidates: candidates, probes: probes, probeErrors: probeErrors,
                           deniedDevices: deniedDevices, helperMounts: liveHelperMounts,
                           mountTable: mountTable, helperUp: helperUp)
                self.isRefreshing = false
                if self.needsRefresh {
                    self.needsRefresh = false
                    self.refresh(force: force)
                }
            }
        }
    }

    /// Whether the root-installed helper binary differs from the copy bundled in
    /// this app. A stale helper caused by an app update needs a reinstall.
    static func isInstalledHelperOutdated() -> Bool {
        let fm = FileManager.default
        let installed = HelperConstants.installedExecutablePath
        if !fm.fileExists(atPath: installed) {
            return fm.fileExists(atPath: HelperConstants.legacyInstalledPath)
        }
        guard let bundled = helperExecutablePath() else { return false }
        guard let installedAttrs = try? fm.attributesOfItem(atPath: installed),
              let bundledAttrs = try? FileManager.default.attributesOfItem(atPath: bundled),
              let installedSize = installedAttrs[.size] as? NSNumber,
              let bundledSize = bundledAttrs[.size] as? NSNumber else { return false }
        if installedSize != bundledSize { return true }
        guard let a = try? Data(contentsOf: URL(fileURLWithPath: installed)),
              let b = try? Data(contentsOf: URL(fileURLWithPath: bundled)) else { return false }
        return a != b
    }

    private struct ProbeOutcome {
        let probe: ProbeResult?
        let error: String?
        let permissionDenied: Bool
    }

    private static func probeDevice(_ device: String, helper: HelperClient?) -> ProbeOutcome {
        var helperError: String?
        var permissionDenied = false
        if let helper = helper {
            do {
                return ProbeOutcome(probe: try helper.probe(device: device), error: nil, permissionDenied: false)
            } catch let fe as FSError {
                helperError = fe.message
                if fe.posixCode == EPERM || fe.posixCode == EACCES {
                    permissionDenied = true
                }
            } catch {
                helperError = "\(error)"
            }
        }
        // Fall back to direct probing for paths the user can open (disk images, etc.).
        do {
            let dev = try FileBlockDevice(path: device, writable: false)
            defer { dev.close() }
            if let p = FilesystemProbe.probe(device: dev) {
                return ProbeOutcome(probe: p, error: nil, permissionDenied: false)
            }
            return ProbeOutcome(probe: nil,
                                error: helperError ?? "unrecognized filesystem",
                                permissionDenied: permissionDenied)
        } catch let fe as FSError {
            return ProbeOutcome(probe: nil, error: helperError ?? fe.message,
                                permissionDenied: permissionDenied)
        } catch {
            return ProbeOutcome(probe: nil, error: helperError ?? "\(error)",
                                permissionDenied: permissionDenied)
        }
    }

    private func apply(candidates: [DiskCandidate], probes: [String: ProbeResult],
                       probeErrors: [String: String], deniedDevices: Set<String>,
                       helperMounts: [MountRecordInfo], mountTable: [HelperService.MountEntry],
                       helperUp: Bool) {
        let liveDevices = Set(candidates.map { $0.device })
        for key in Array(attempted) where !liveDevices.contains(key) { attempted.remove(key) }
        for key in Array(ignored) where !liveDevices.contains(key) { ignored.remove(key) }

        var items: [VolumeItem] = []
        for c in candidates {
            let probe = probes[c.device]
            let helperRecord = helperMounts.first(where: { $0.device == c.device })
            let nativeMount = mountTable.first(where: { $0.from == c.device })
            let mountPoint = helperRecord?.mountPoint ?? nativeMount?.on
            let readOnly = helperRecord?.readOnly ?? (probe.map { !$0.canWrite && $0.kind.isExt } ?? false)
            items.append(VolumeItem(
                device: c.device,
                bsdName: c.bsdName,
                contentHint: c.content,
                size: c.size,
                volumeName: c.volumeName,
                probe: probe,
                probeError: probe == nil ? probeErrors[c.device] : nil,
                probePermissionDenied: deniedDevices.contains(c.device),
                mountPoint: mountPoint,
                mountedByMacFS: helperRecord != nil,
                readOnlyMount: readOnly,
                isBusy: busyDevices.contains(c.device),
                canUseHelper: helperUp
            ))
        }
        items.sort { a, b in
            if a.isMounted != b.isMounted { return a.isMounted }
            return a.bsdName.localizedStandardCompare(b.bsdName) == .orderedAscending
        }
        volumes = items

        guard helperUp, autoMount else { return }
        for item in items {
            guard !item.isMounted, !item.isBusy else { continue }
            guard !attempted.contains(item.device), !ignored.contains(item.device) else { continue }
            guard let probe = item.probe else { continue }
            if probe.unsupportedReason != nil { continue }
            let shouldAuto = probe.kind.isExt || probe.kind.isFAT || probe.kind == .exfat
            guard shouldAuto else { continue }
            attempted.insert(item.device)
            mount(item.device)
        }
    }

    @Published private(set) var busyDevices: Set<String> = [] {
        didSet {
            // Keep the volume rows in sync without a full rescan.
            for i in volumes.indices {
                let busy = busyDevices.contains(volumes[i].device)
                if volumes[i].isBusy != busy {
                    let v = volumes[i]
                    volumes[i] = VolumeItem(device: v.device, bsdName: v.bsdName, contentHint: v.contentHint,
                                            size: v.size, volumeName: v.volumeName, probe: v.probe,
                                            probeError: v.probeError, probePermissionDenied: v.probePermissionDenied,
                                            mountPoint: v.mountPoint, mountedByMacFS: v.mountedByMacFS,
                                            readOnlyMount: v.readOnlyMount, isBusy: busy,
                                            canUseHelper: v.canUseHelper)
                }
            }
        }
    }

    // MARK: Actions

    func mount(_ device: String, readOnly: Bool? = nil) {
        guard !busyDevices.contains(device) else { return }
        let targetReadOnly = readOnly ?? readOnlyMounts
        let helperUp = HelperClient.isDaemonRunning()
        let item = volumes.first(where: { $0.device == device })
        if item?.kind.isExt == true && !helperUp {
            lastError = "The MacFS helper is required to mount Linux volumes. Click “Install Helper” first."
            return
        }
        lastError = nil
        busyDevices.insert(device)
        let client = HelperClient(timeout: 60)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errorMessage: String?
            do {
                if helperUp {
                    _ = try client.mount(device: device, readOnly: targetReadOnly)
                } else {
                    // Native fallback without the helper.
                    var args = ["mount"]
                    if targetReadOnly { args.append("readOnly") }
                    args.append(device)
                    let res = try HelperService.runProcess("/usr/sbin/diskutil", args, timeout: 60)
                    if res.status != 0 {
                        let msg = (res.err.isEmpty ? res.out : res.err)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        throw FSError(EIO, msg.isEmpty ? "diskutil mount failed" : msg)
                    }
                }
            } catch {
                errorMessage = Self.describe(error)
            }
            DispatchQueue.main.async {
                self?.busyDevices.remove(device)
                if let msg = errorMessage {
                    self?.lastError = "Mount failed for \(device): \(msg)"
                } else {
                    self?.ignored.remove(device)
                }
                self?.refresh(force: true)
            }
        }
    }

    func unmount(_ device: String) {
        guard !busyDevices.contains(device) else { return }
        lastError = nil
        busyDevices.insert(device)
        let helperUp = HelperClient.isDaemonRunning()
        let client = HelperClient(timeout: 60)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errorMessage: String?
            do {
                if helperUp {
                    try client.unmount(device: device)
                } else {
                    let res = try HelperService.runProcess("/usr/sbin/diskutil", ["unmount", device], timeout: 60)
                    if res.status != 0 {
                        let msg = (res.err.isEmpty ? res.out : res.err)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        throw FSError(EIO, msg.isEmpty ? "diskutil unmount failed" : msg)
                    }
                }
            } catch {
                errorMessage = Self.describe(error)
            }
            DispatchQueue.main.async {
                self?.busyDevices.remove(device)
                if let msg = errorMessage {
                    self?.lastError = "Unmount failed for \(device): \(msg)"
                } else {
                    self?.ignored.insert(device)
                }
                self?.refresh(force: true)
            }
        }
    }

    func installHelper() {
        guard !isInstallingHelper else { return }
        guard let helperPath = Self.helperExecutablePath() else {
            lastError = "macfs-helper executable not found inside the app bundle."
            return
        }
        lastError = nil
        isInstallingHelper = true
        let escaped = helperPath.replacingOccurrences(of: "'", with: "'\\''")
        let script = "do shell script \"'\(escaped)' install\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errorMessage: String?
            do {
                let res = try HelperService.runProcess("/usr/bin/osascript", ["-e", script], timeout: 180)
                if res.status != 0 {
                    let msg = (res.err.isEmpty ? res.out : res.err)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    errorMessage = msg.isEmpty ? "Helper installation failed" : msg
                }
            } catch {
                errorMessage = Self.describe(error)
            }
            DispatchQueue.main.async {
                self?.isInstallingHelper = false
                if let msg = errorMessage {
                    self?.lastError = msg
                } else {
                    self?.helperRunning = HelperClient.isDaemonRunning()
                    self?.helperOutdated = Self.isInstalledHelperOutdated()
                    // A reinstall unmounted existing MacFS volumes and updated the
                    // helper binary; retry auto-mount with the new helper.
                    self?.attempted.removeAll()
                }
                self?.refresh(force: true)
            }
        }
    }

    func uninstallHelper() {
        guard let helperPath = Self.helperExecutablePath() else { return }
        let escaped = helperPath.replacingOccurrences(of: "'", with: "'\\''")
        let script = "do shell script \"'\(escaped)' uninstall\" with administrator privileges"
        isInstallingHelper = true
        lastError = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = try? HelperService.runProcess("/usr/bin/osascript", ["-e", script], timeout: 120)
            DispatchQueue.main.async {
                self?.isInstallingHelper = false
                self?.refresh(force: true)
            }
        }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func revealHelper() {
        let fm = FileManager.default
        let path: String
        if fm.fileExists(atPath: HelperConstants.installedBundlePath) {
            path = HelperConstants.installedBundlePath
        } else if fm.fileExists(atPath: HelperConstants.legacyInstalledPath) {
            path = HelperConstants.legacyInstalledPath
        } else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private static func describe(_ error: Error) -> String {
        if let fe = error as? FSError { return fe.message }
        return "\(error)"
    }

    static func helperExecutablePath() -> String? {
        let fm = FileManager.default
        let candidates: [String] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MacFS Helper.app/Contents/MacOS/macfs-helper").path,
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/macfs-helper").path,
            Bundle.main.executablePath.map { ($0 as NSString).deletingLastPathComponent + "/macfs-helper" } ?? "",
            fm.currentDirectoryPath + "/.build/release/macfs-helper",
            fm.currentDirectoryPath + "/.build/debug/macfs-helper",
        ]
        for path in candidates where !path.isEmpty {
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    // MARK: Headless helpers

    static func scanSummaries() -> [ScanSummary] {
        let helperUp = HelperClient.isDaemonRunning()
        let client = HelperClient(timeout: 10)
        let candidates = DiskScanner.candidates()
        let mounts = helperUp ? ((try? client.listMounts()) ?? []) : []
        let table = HelperService.mountTable()
        var result: [ScanSummary] = []
        for c in candidates {
            let outcome = probeDevice(c.device, helper: helperUp ? client : nil)
            let rec = mounts.first(where: { $0.device == c.device })
            let native = table.first(where: { $0.from == c.device })
            result.append(ScanSummary(
                device: c.device, bsdName: c.bsdName, content: c.content, size: c.size,
                kind: outcome.probe?.kind.rawValue ?? "unknown", label: outcome.probe?.label,
                canWrite: outcome.probe?.canWrite, readOnlyReason: outcome.probe?.readOnlyReason,
                unsupportedReason: outcome.probe?.unsupportedReason,
                probeError: outcome.probe == nil ? outcome.error : nil,
                mountPoint: rec?.mountPoint ?? native?.on,
                mountedByMacFS: rec != nil
            ))
        }
        return result
    }
}
