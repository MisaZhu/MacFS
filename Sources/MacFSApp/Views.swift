import SwiftUI
import AppKit
import MacFSCore

struct MacFSApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("MacFS", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 780, height: 560)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarContent()
                .environmentObject(model)
        } label: {
            Image(systemName: "externaldrive.fill")
        }
        .menuBarExtraStyle(.menu)
    }
}

extension FSKind {
    var tint: Color {
        switch self {
        case .ext2, .ext3, .ext4: return .purple
        case .fat12, .fat16, .fat32: return .blue
        case .exfat: return .teal
        case .ntfs: return .indigo
        case .apfs: return .gray
        case .hfs: return .gray
        case .unknown: return .secondary
        }
    }
}

struct KindBadge: View {
    let kind: FSKind
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(kind.tint.opacity(0.18))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(kind.tint.opacity(0.35), lineWidth: 1)
            Text(kind.badge)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(kind.tint)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 3)
        }
        .frame(width: 42, height: 30)
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let error = model.lastError {
                errorBanner(error)
            }
            if !model.helperRunning {
                installBanner
            } else if model.helperOutdated {
                updateBanner
            }
            if model.helperRunning && model.needsFullDiskAccess {
                fullDiskAccessBanner
            }
            if model.volumes.isEmpty {
                emptyState
            } else {
                volumeList
            }
            Divider()
            footer
        }
        .frame(minWidth: 680, minHeight: 420)
        .onAppear { model.start() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 26))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("MacFS")
                    .font(.system(size: 20, weight: .semibold))
                Text("Mount MS-DOS, Windows and Linux ext2/3/4 volumes on macOS")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            helperStatusView
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var helperStatusView: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.helperRunning ? (model.helperOutdated ? Color.orange : Color.green) : Color.orange)
                .frame(width: 8, height: 8)
            Text(helperStatusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.isInstallingHelper {
                ProgressView().controlSize(.small)
            } else {
                Button(helperButtonLabel) {
                    model.installHelper()
                }
                .controlSize(.small)
            }
        }
    }

    private var helperStatusText: String {
        if !model.helperRunning { return "Helper not installed" }
        return model.helperOutdated ? "Helper update needed" : "Helper running"
    }

    private var helperButtonLabel: String {
        if !model.helperRunning { return "Install Helper…" }
        return model.helperOutdated ? "Update Helper…" : "Reinstall…"
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .textSelection(.enabled)
            Spacer()
            Button("Dismiss") { model.lastError = nil }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }

    private var installBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("A privileged helper is needed for Linux ext2/3/4 volumes")
                    .font(.callout.weight(.medium))
                Text("MacFS runs a loopback NFS server in a small root daemon and mounts it under /Volumes. Click “Install Helper…” and enter your administrator password. FAT and exFAT volumes are handled by macOS's built-in drivers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    private var updateBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("The installed helper is out of date")
                    .font(.callout.weight(.medium))
                Text("MacFS.app has been updated, but the root helper still runs an older build. Click “Update Helper…” and enter your administrator password. Any volumes mounted by the old helper will be unmounted and re-mounted by the new one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    private var fullDiskAccessBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("The helper needs Full Disk Access to read SD cards and USB drives")
                    .font(.callout.weight(.medium))
                Text("macOS blocks the root helper from opening removable devices until it is allowed. Open System Settings › Privacy & Security › Full Disk Access, add /Library/PrivilegedHelperTools/MacFS Helper.app and turn it on, then click Recheck.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Button("Open Full Disk Access…") { model.openFullDiskAccessSettings() }
                        .controlSize(.small)
                    Button("Show Helper") { model.revealHelper() }
                        .controlSize(.small)
                    Button("Recheck") { model.refresh(force: true) }
                        .controlSize(.small)
                }
                .padding(.top, 2)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No eligible volumes detected")
                .font(.headline)
            Text("Connect a USB drive or a disk with a FAT, exFAT, NTFS or Linux ext2/3/4 partition.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var volumeList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.volumes) { item in
                    VolumeRow(item: item)
                    Divider().padding(.leading, 70)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 18) {
            Toggle("Auto-mount new volumes", isOn: $model.autoMount)
                .toggleStyle(.switch)
                .controlSize(.small)
            Toggle("Mount read-only when possible", isOn: $model.readOnlyMounts)
                .toggleStyle(.switch)
                .controlSize(.small)
            Spacer()
            Text("\(model.volumes.count) volume\(model.volumes.count == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}

struct VolumeRow: View {
    @EnvironmentObject var model: AppModel
    let item: VolumeItem

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            KindBadge(kind: item.kind)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(item.statusText)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let reason = probeDetail {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private var statusColor: Color {
        if item.isMounted { return .green }
        if item.probe?.unsupportedReason != nil { return .orange }
        return .secondary
    }

    private var probeDetail: String? {
        guard let probe = item.probe else {
            if let err = item.probeError, !item.isMounted { return err }
            return nil
        }
        if let unsupported = probe.unsupportedReason {
            return "Unsupported features: \(unsupported)"
        }
        if let ro = probe.readOnlyReason, probe.kind.isExt {
            return "Read-only: \(ro)"
        }
        return nil
    }

    @ViewBuilder
    private var controls: some View {
        if item.isBusy {
            ProgressView().controlSize(.small).frame(width: 84)
        } else if item.isMounted {
            HStack(spacing: 6) {
                if let mp = item.mountPoint {
                    Button("Reveal") { model.reveal(mp) }
                        .controlSize(.small)
                }
                Button("Unmount") { model.unmount(item.device) }
                    .controlSize(.small)
            }
        } else if item.canMount {
            Button("Mount") { model.mount(item.device) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
        } else {
            Text("—")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: 84)
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            let mounted = model.volumes.filter { $0.isMounted }
            if mounted.isEmpty {
                Text("No mounted volumes")
            } else {
                ForEach(mounted) { item in
                    Menu("\(item.displayName) — \(item.mountPoint ?? "")") {
                        Button("Reveal in Finder") {
                            if let mp = item.mountPoint { model.reveal(mp) }
                        }
                        Button("Unmount") { model.unmount(item.device) }
                    }
                }
            }
            Divider()
            let mountable = model.volumes.filter { !$0.isMounted && $0.canMount }
            if !mountable.isEmpty {
                ForEach(mountable) { item in
                    Button("Mount \(item.displayName) (\(item.kind.badge))") {
                        model.mount(item.device)
                    }
                }
                Divider()
            }
            if !model.helperRunning {
                Button("Install Helper…") { model.installHelper() }
            }
            Toggle("Auto-mount volumes", isOn: $model.autoMount)
            Divider()
            Button("Open MacFS") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("Quit MacFS") {
                NSApp.terminate(nil)
            }
        }
        .onAppear { model.start() }
    }
}
