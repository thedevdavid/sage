#!/bin/bash
# Build scripts/capture-window.swift as a minimal .app bundle.
#
# It must be an .app (not a bare binary launched from a shell) so macOS TCC
# attributes Screen Recording / Accessibility permission to this tool itself.
# Otherwise the permission would attach to the host terminal and require
# restarting it.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/capture-window.app
BINARY="$APP/Contents/MacOS/capture-window"

mkdir -p "$APP/Contents/MacOS"
swiftc -O scripts/capture-window.swift -o "$BINARY"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>capture-window</string>
    <key>CFBundleIdentifier</key>
    <string>com.thedevdavid.capture-window</string>
    <key>CFBundleName</key>
    <string>capture-window</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc sign so the bundle has a stable code identity for TCC.
codesign --force --sign - "$APP"

echo "Built $APP"
