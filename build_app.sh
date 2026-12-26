#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="SDR++"
BUNDLE_ID="org.sdrpp.macos.swiftui"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "==> Building SDRPlusPlus (release)..."
cd "$PROJECT_DIR"
SWIFT_FLAGS=(${=SWIFT_EXTRA_FLAGS:-})
swift build -c release "${SWIFT_FLAGS[@]}"

BIN_DIR="$(swift build -c release "${SWIFT_FLAGS[@]}" --show-bin-path)"
EXEC_PATH="$BIN_DIR/SDRPlusPlus"

echo "==> Assembling macOS .app bundle at $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$EXEC_PATH" "$MACOS_DIR/SDRPlusPlus"
chmod +x "$MACOS_DIR/SDRPlusPlus"

# Copy SwiftPM resource bundle(s) into Contents/Resources
for bundle in "$BIN_DIR"/*.bundle; do
    if [ -d "$bundle" ]; then
        cp -R "$bundle" "$RES_DIR/"
    fi
done

# Generate native macOS AppIcon.icns from SDR++ macOS icon if available
SRC_ICON="$PROJECT_DIR/Sources/SDRPlusPlusCore/Resources/icons/sdrpp.macos.png"
if [ -f "$SRC_ICON" ]; then
    python3 - "$SRC_ICON" "$RES_DIR/AppIcon.icns" <<'PYEOF'
import struct, sys
png = open(sys.argv[1], "rb").read()
# Standard macOS ICNS container with ic10 (1024x1024 PNG) entry
entry = b"ic10" + struct.pack(">I", len(png) + 8) + png
icns = b"icns" + struct.pack(">I", len(entry) + 8) + entry
open(sys.argv[2], "wb").write(icns)
PYEOF
fi

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>SDRPlusPlus</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SDR++</string>
    <key>CFBundleDisplayName</key>
    <string>SDR++</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.2.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>SDR++ uses audio input when the Audio Input (I/Q) source is selected.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>SDR++ connects to RTL-TCP / Network IQ servers and hosts the Hamlib RigCtl TCP server.</string>
</dict>
</plist>
EOF

echo -n "APPL????" > "$CONTENTS/PkgInfo"

# Ad-hoc sign so macOS Gatekeeper / local launch runs smoothly
codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true

echo "==> Done! App bundle ready at: $APP_BUNDLE"
