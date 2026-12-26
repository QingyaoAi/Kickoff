#!/bin/bash
# Build an unsigned macOS Installer package (build/Kickoff.pkg) that installs
# Kickoff.app to /Applications and configures all Kickoff features.
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="Kickoff"
BUNDLE_ID="dev.kickoff.launcher"
BUILD_APP="build/$APP_NAME.app"
PKG_DIR="build/pkg"
OUTPUT_PKG="build/$APP_NAME.pkg"

./install.sh --build-only

VERSION="$(plutil -extract CFBundleShortVersionString raw "$BUILD_APP/Contents/Info.plist")"
echo "==> Verifying $BUILD_APP (v$VERSION)"
codesign --verify --deep --strict "$BUILD_APP"
ARCHS="$(lipo -info "$BUILD_APP/Contents/MacOS/$APP_NAME")"
echo "    $ARCHS"
case "$ARCHS" in
    *arm64*x86_64*|*x86_64*arm64*) ;;
    *) echo "Expected a universal arm64 + x86_64 binary." >&2; exit 1 ;;
esac

echo "==> Packaging $OUTPUT_PKG"
rm -rf "$PKG_DIR" "$OUTPUT_PKG"
mkdir -p "$PKG_DIR/root" "$PKG_DIR/scripts" "$PKG_DIR/resources"
ditto "$BUILD_APP" "$PKG_DIR/root/$APP_NAME.app"

cat > "$PKG_DIR/component.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>BundleHasStrictIdentifier</key><true/>
        <key>BundleIsRelocatable</key><false/>
        <key>BundleIsVersionChecked</key><false/>
        <key>BundleOverwriteAction</key><string>upgrade</string>
        <key>RootRelativeBundlePath</key><string>$APP_NAME.app</string>
    </dict>
</array>
</plist>
EOF

cat > "$PKG_DIR/scripts/preinstall" <<'EOF'
#!/bin/bash
pkill -x Kickoff 2>/dev/null || true
exit 0
EOF
chmod +x "$PKG_DIR/scripts/preinstall"

cat > "$PKG_DIR/scripts/postinstall" <<'EOF'
#!/bin/bash
set -euo pipefail

APP="/Applications/Kickoff.app"
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

CONSOLE_USER="$(stat -f "%Su" /dev/console 2>/dev/null || true)"
if [ -z "$CONSOLE_USER" ] || [ "$CONSOLE_USER" = "root" ] || [ "$CONSOLE_USER" = "loginwindow" ]; then
    exit 0
fi

USER_UID="$(id -u "$CONSOLE_USER")"
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')"

run_as_user() {
    launchctl asuser "$USER_UID" sudo -u "$CONSOLE_USER" -H "$@"
}

run_as_user "$APP/Contents/MacOS/Kickoff" --setup

LEGACY_APP="$USER_HOME/Applications/Kickoff.app"
if [ -d "$LEGACY_APP" ] && [ "$LEGACY_APP" != "$APP" ]; then
    rm -rf "$LEGACY_APP"
fi

run_as_user open -a "$APP" || true
exit 0
EOF
chmod +x "$PKG_DIR/scripts/postinstall"

pkgbuild \
    --root "$PKG_DIR/root" \
    --component-plist "$PKG_DIR/component.plist" \
    --scripts "$PKG_DIR/scripts" \
    --identifier "$BUNDLE_ID" \
    --version "$VERSION" \
    --install-location /Applications \
    "$PKG_DIR/Kickoff-component.pkg"

cat > "$PKG_DIR/resources/welcome.html" <<EOF
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><style>
body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; font-size: 13px; line-height: 1.5; }
h1 { font-size: 18px; margin-bottom: 8px; }
ul { padding-left: 18px; }
</style></head>
<body>
<h1>Install Kickoff $VERSION</h1>
<p>This installer sets up everything Kickoff needs:</p>
<ul>
  <li><strong>Kickoff.app</strong> in <code>/Applications</code> (universal binary for Apple Silicon and Intel, macOS 13+)</li>
  <li><strong>Finder Quick Actions</strong>: <em>Open in VS Code</em>, <em>Open in DeepSeek App</em>, <em>Open in ChatGPT (Codex)</em>, and <em>Open in Antigravity</em>, registered and enabled in Finder</li>
  <li><strong>Daily 05:00 temp folder cleanup</strong> LaunchAgent</li>
  <li><strong>DeepSeek Harness Desktop plugin</strong> (<code>dsh-kickoff</code>), installed automatically if DeepSeek Harness has been opened once</li>
</ul>
<p>Kickoff will launch automatically when installation completes.</p>
</body>
</html>
EOF

cat > "$PKG_DIR/resources/conclusion.html" <<EOF
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><style>
body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; font-size: 13px; line-height: 1.5; }
h1 { font-size: 18px; margin-bottom: 8px; }
ul { padding-left: 18px; }
code { background: rgba(127,127,127,0.12); padding: 1px 4px; border-radius: 3px; }
</style></head>
<body>
<h1>Kickoff $VERSION is installed</h1>
<p>Look for the folder icon in your menu bar. Default shortcuts:</p>
<ul>
  <li><strong>⌃⌥⌘T</strong> — New Task in VS Code</li>
  <li><strong>⌥D</strong> — New Task in DeepSeek Harness</li>
  <li><strong>⌥C</strong> — New Task in Codex</li>
  <li><strong>⌥A</strong> — New Task in Antigravity</li>
</ul>
<p>Right-click any folder in Finder and open <strong>Quick Actions</strong> to launch it directly in those apps.</p>
<p>If you install or initialize DeepSeek Harness Desktop later, choose <strong>Install DeepSeek Harness Plugin</strong> from Kickoff's menu.</p>
<p>To uninstall everything later, run <code>/Applications/Kickoff.app/Contents/Resources/uninstall.sh</code>.</p>
</body>
</html>
EOF

cat > "$PKG_DIR/Distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Kickoff $VERSION</title>
    <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false" />
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64" />
    <welcome file="welcome.html" />
    <conclusion file="conclusion.html" />
    <choices-outline>
        <line choice="default">
            <line choice="$BUNDLE_ID" />
        </line>
    </choices-outline>
    <choice id="default" />
    <choice id="$BUNDLE_ID" visible="false">
        <pkg-ref id="$BUNDLE_ID" />
    </choice>
    <pkg-ref id="$BUNDLE_ID" version="$VERSION" onConclusion="none">Kickoff-component.pkg</pkg-ref>
</installer-gui-script>
EOF

productbuild \
    --distribution "$PKG_DIR/Distribution.xml" \
    --resources "$PKG_DIR/resources" \
    --package-path "$PKG_DIR" \
    "$OUTPUT_PKG"

ls -lh "$OUTPUT_PKG"
