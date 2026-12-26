#!/bin/bash
# Build Kickoff.app, install it to /Applications, and configure all Kickoff components.
# Pass --build-only to stop after building and signing build/Kickoff.app.
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="Kickoff"
BUNDLE_ID="dev.kickoff.launcher"
APP="/Applications/$APP_NAME.app"
LEGACY_APP="$HOME/Applications/$APP_NAME.app"
BUILD_ONLY=false
if [ "${1:-}" = "--build-only" ]; then
    BUILD_ONLY=true
fi

echo "==> Building"
BUILD="build/$APP_NAME.app"
rm -rf build
mkdir -p "$BUILD/Contents/MacOS"
for ARCH in arm64 x86_64; do   # universal binary: Apple Silicon + Intel
    swiftc -O -swift-version 5 -target "$ARCH-apple-macos13.0" \
        -framework Cocoa -framework Carbon -framework ServiceManagement \
        Sources/*.swift -o "build/$APP_NAME-$ARCH"
done
lipo -create "build/$APP_NAME-arm64" "build/$APP_NAME-x86_64" -output "$BUILD/Contents/MacOS/$APP_NAME"

ICONSET="build/AppIcon.iconset"   # every size iconutil expects, scaled from the 1024px master
mkdir -p "$ICONSET" "$BUILD/Contents/Resources"
for SIZE in 16 32 128 256 512; do
    sips -z "$SIZE" "$SIZE" Resources/AppIcon.png --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
    sips -z "$((SIZE * 2))" "$((SIZE * 2))" Resources/AppIcon.png --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$BUILD/Contents/Resources/AppIcon.icns"
cp -R dsh-plugin "$BUILD/Contents/Resources/dsh-kickoff"
cp Resources/FinderQuickAction.wflow "$BUILD/Contents/Resources/"
cp uninstall.sh "$BUILD/Contents/Resources/uninstall.sh"
chmod +x "$BUILD/Contents/Resources/uninstall.sh"

cat > "$BUILD/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.6</string>
    <key>CFBundleVersion</key><string>7</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - "$BUILD"

if [ "$BUILD_ONLY" = true ]; then
    echo "Built $BUILD"
    exit 0
fi

if [ ! -w "/Applications" ]; then
    echo "Cannot write to /Applications. Install with Kickoff.pkg or run with sudo." >&2
    exit 1
fi

echo "==> Installing to $APP"
pkill -x "$APP_NAME" 2>/dev/null || true
rm -rf "$APP"
ditto "$BUILD" "$APP"
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

echo "==> Setting up Finder Quick Actions, daily cleanup, and DeepSeek Harness plugin"
"$APP/Contents/MacOS/$APP_NAME" --setup

if [ -d "$LEGACY_APP" ] && [ "$LEGACY_APP" != "$APP" ]; then
    echo "==> Removing legacy app at $LEGACY_APP"
    rm -rf "$LEGACY_APP"
fi

echo "==> Launching"
open "$APP"
echo "Done. Default shortcuts are ⌃⌥⌘T for VS Code, ⌥D for DeepSeek Harness, ⌥C for Codex, and ⌥A for Antigravity."
