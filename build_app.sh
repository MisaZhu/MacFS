#!/bin/bash
# Builds dist/MacFS.app from the SwiftPM package.
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="dist/MacFS.app"

echo "==> Building MacFS ($CONFIG)"
swift build -c "$CONFIG" --product MacFS
swift build -c "$CONFIG" --product macfs-helper

BIN=".build/$CONFIG"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

cp "$BIN/MacFS" "$APP/Contents/MacOS/MacFS"
chmod 755 "$APP/Contents/MacOS/MacFS"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Ship the helper as a tiny app bundle; macOS's Full Disk Access picker
# rejects plain command-line binaries.
HELPER_APP="$APP/Contents/Helpers/MacFS Helper.app"
mkdir -p "$HELPER_APP/Contents/MacOS"
cp "$BIN/macfs-helper" "$HELPER_APP/Contents/MacOS/macfs-helper"
cp Resources/HelperInfo.plist "$HELPER_APP/Contents/Info.plist"
chmod 755 "$HELPER_APP/Contents/MacOS/macfs-helper"
printf 'APPL????' > "$HELPER_APP/Contents/PkgInfo"

if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Signing (ad-hoc)"
codesign --force --sign - --timestamp=none --identifier com.misa.MacFS.helper "$HELPER_APP"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP" || true

echo "==> Done: $APP"
du -sh "$APP"
