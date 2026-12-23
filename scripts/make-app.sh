#!/bin/sh
# Assembles a runnable iShare.app from the SwiftPM debug build.
# Usage: scripts/make-app.sh [output-app-path]   (default /tmp/iShare.app)
# Phase 6 will extend this with vendored dylibs + Developer ID signing.
set -e
cd "$(dirname "$0")/.."
APP="${1:-/tmp/iShare.app}"
BIN="Packages/IDeviceCore/.build/debug/iShareApp"
ICON="App/Assets/AppIcon.jpg"

[ -f "$BIN" ] || { echo "build first: swift build (in Packages/IDeviceCore)"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/iShare"

# Icon: JPEG -> iconset (all required sizes) -> icns
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" "$ICON" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -s format png -z "$double" "$double" "$ICON" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>iShare</string>
    <key>CFBundleDisplayName</key><string>iShare</string>
    <key>CFBundleIdentifier</key><string>dev.ishare.app</string>
    <key>CFBundleExecutable</key><string>iShare</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><string>true</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "$APP"

# Keep the MCP stdio bridge next to the repo (stable path for o2ctl mounts).
mkdir -p bin
cp Packages/IDeviceCore/.build/debug/iShareMCPBridge bin/iShareMCPBridge
