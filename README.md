<p align="center">
  <img src="Resources/AppIcon.png" alt="MacFS app icon" width="128" height="128">
</p>

# MacFS

A macOS menu bar app that mounts MS-DOS (FAT12/16/32), exFAT, and Linux ext2/ext3/ext4 volumes — including internal partitions and external drives — with full read/write access.

MacFS is a native Swift implementation inspired by Paragon extFS for Mac. It does not require third-party kernel extensions or FUSE: Linux ext volumes are served by a built-in userspace NFSv3 server running inside a small privileged helper daemon, and mounted through macOS's own NFS client.

## Features

- **Linux ext2 / ext3 / ext4** — read/write support implemented in pure Swift, including:
  - ext2, ext3, and ext4 (extents, 64-bit, metadata checksums, flex_bg, huge files, dir_index/htree)
  - ext3/ext4 journal replay on mount (JBD2 recovery, including CRC32C checksums and revoke blocks)
  - directory operations, symlinks, file creation/deletion/rename, attribute updates
  - automatic read-only fallback with a clear reason when a volume needs `fsck` or uses unsupported features
- **MS-DOS (FAT12/16/32) and exFAT** — mounted through macOS's built-in drivers and DiskArbitration.
- **Automatic mounting** — watches disk events; eligible volumes are mounted and named under `/Volumes` automatically.
- **Menu bar UI** — shows every candidate partition with filesystem kind, label, size, mount state, and read-only reasons; per-volume Mount / Unmount buttons; global read-only and auto-mount toggles.
- **Privileged helper with update detection** — the app compares the installed root helper with its bundled copy and prompts to install/update it when needed.
- **Headless CLI** — `--scan`, `--mount`, `--unmount`, `--list-mounts`, `--automount-once`, `--helper-status` for scripting.

## Architecture

| Component | Path | Responsibility |
| --- | --- | --- |
| `MacFSCore` | `Sources/MacFSCore` | Block devices, ext2/3/4 reader + writer, journal replayer, filesystem probe, NFSv3 loopback server, helper service |
| `macfs-helper` | `Sources/macfs-helper` | Root daemon; owns the ext volume and exports it over loopback NFSv3 |
| `MacFS` | `Sources/MacFSApp` | Menu bar SwiftUI app, DiskArbitration monitor, volume scanning, CLI |

How mounting works:

1. `MacFS` probes candidate devices (directly for user-accessible devices, via the helper otherwise).
2. On mount, the helper opens the block device, replays the ext journal if needed, and starts an NFSv3 server bound to `127.0.0.1`.
3. The helper calls `mount_nfs` to mount the loopback export at `/Volumes/<label>`.
4. On unmount, the export is unmounted, the NFS server stops, and metadata caches are flushed.

## Requirements

- macOS 14 (Sonoma) or later
- Swift 5.9+ toolchain (Xcode or Command Line Tools)
- Administrator password to install the privileged helper

## Building

```sh
./build_app.sh release
```

This produces `dist/MacFS.app`. Copy it to `/Applications`:

```sh
ditto dist/MacFS.app /Applications/MacFS.app
```

Run the test suite with:

```sh
swift test
```

## Usage

Launch `MacFS.app`. On first run, click **Install Helper…** and enter your administrator password. The helper is installed as `/Library/PrivilegedHelperTools/MacFS Helper.app` and started via `launchd`.

- **Mount** a volume with the row's button (or enable auto-mount to mount eligible volumes as they appear).
- **Eject** by unmounting from the row before unplugging external drives.
- If a volume is mounted read-only, the row shows the reason (for example journal recovery required, unsupported feature, or errors needing `fsck`).

### Full Disk Access for removable volumes

macOS privacy controls block raw access to SD cards and USB drives until the process has consent. The GUI app can show and accept a “Removable Volumes” prompt, but the root helper is a separate process without a prompt, so it needs **Full Disk Access**:

1. Open **System Settings › Privacy & Security › Full Disk Access**.
2. Click **+** and add `/Library/PrivilegedHelperTools/MacFS Helper.app` (the app ships the helper as an app bundle because the picker greys out plain CLI binaries). “Show Helper” in the app's banner reveals it in Finder.
3. Turn its switch on, then click **Recheck** in MacFS (or relaunch).

Without this grant, removable devices show up as “No access” with a `Operation not permitted` probe error in `MacFS --scan`. Because the helper is ad-hoc signed during local builds, reinstalling or rebuilding it changes its code hash — re-add it to Full Disk Access after a helper reinstall.

### CLI

```text
MacFS --scan                 Print detected volumes and filesystem probes as JSON
MacFS --automount-once       Mount all eligible unmounted volumes via the helper
MacFS --mount <device>       Mount a device via the helper (add --read-only)
MacFS --unmount <device|mp>  Unmount a volume via the helper
MacFS --list-mounts          Print volumes currently mounted by the helper
MacFS --helper-status        Report whether the helper daemon is reachable
```

## Limitations

- NTFS is detected but not mounted (macOS has no built-in writer).
- Linux swap, LVM, and RAID partitions are skipped.
- External ext journals are not supported.
- The app is ad-hoc signed; it is not notarized with an Apple Developer ID.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
