#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="ScreenShield"
VERSION="2.1.1"
BUNDLE_ID="com.screenshield.app"

echo "=== 1. Running Swift XCTest suite ==="
cd "$ROOT_DIR"
swift test --verbose

echo "=== 2. Building Universal (arm64 + x86_64) Release binary ==="
swift build -c release --arch arm64 --arch x86_64
BIN_PATH="$ROOT_DIR/.build/apple/Products/Release/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: Expected universal binary not found at $BIN_PATH"
  exit 1
fi

echo "=== Verifying Universal architectures (lipo -info) ==="
LIPO_OUT="$(lipo -info "$BIN_PATH")"
echo "$LIPO_OUT"
if [[ "$LIPO_OUT" != *"arm64"* || "$LIPO_OUT" != *"x86_64"* ]]; then
  echo "ERROR: Binary is not universal (missing arm64 or x86_64)"
  exit 1
fi

echo "=== 3. Generating native ScreenShield.icns icon ==="
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
ICONSET_DIR="$DIST_DIR/ScreenShield.iconset"
mkdir -p "$ICONSET_DIR"

BASE_PNG="$DIST_DIR/icon_1024.png"
swift - "$BASE_PNG" <<'SWIFT'
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]
let size = NSSize(width: 1024, height: 1024)
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: 1024,
    pixelsHigh: 1024,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let rect = NSRect(origin: .zero, size: size)
let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: 76, dy: 76), xRadius: 210, yRadius: 210)
let bgGrad = NSGradient(
    starting: NSColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1.0),
    ending: NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 1.0)
)!
bgGrad.draw(in: bgPath, angle: -90)

// Shield polygon
let shield = NSBezierPath()
shield.move(to: NSPoint(x: 512, y: 850))
shield.line(to: NSPoint(x: 785, y: 740))
shield.curve(to: NSPoint(x: 512, y: 185), controlPoint1: NSPoint(x: 785, y: 460), controlPoint2: NSPoint(x: 660, y: 270))
shield.curve(to: NSPoint(x: 239, y: 740), controlPoint1: NSPoint(x: 364, y: 270), controlPoint2: NSPoint(x: 239, y: 460))
shield.close()

let shieldGrad = NSGradient(
    starting: NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0),
    ending: NSColor(srgbRed: 0.06, green: 0.72, blue: 0.51, alpha: 1.0)
)!
shieldGrad.draw(in: shield, angle: -45)

// Crisp white checkmark
let check = NSBezierPath()
check.move(to: NSPoint(x: 376, y: 525))
check.line(to: NSPoint(x: 472, y: 428))
check.line(to: NSPoint(x: 654, y: 618))
check.lineWidth = 62
check.lineCapStyle = .round
check.lineJoinStyle = .round
NSColor.white.setStroke()
check.stroke()

NSGraphicsContext.restoreGraphicsState()

let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath))
SWIFT

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z "$dbl" "$dbl" "$BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$DIST_DIR/ScreenShield.icns"
rm -rf "$ICONSET_DIR" "$BASE_PNG"

echo "=== 4. Assembling ScreenShield.app bundle ==="
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$DIST_DIR/ScreenShield.icns" "$APP_BUNDLE/Contents/Resources/ScreenShield.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>ScreenShield</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>211</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>ScreenShield can optionally read active browser tab domains to detect blocked websites while Upwork Time Tracker is running.</string>
</dict>
</plist>
PLIST

echo "=== 5. Ad-hoc code signing & verification ==="
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "=== 6. Running live macOS --smoke-test & --self-test on bundled app ==="
APP_SUPPORT_DIR="$HOME/Library/Application Support/ScreenShield"
HAD_SUPPORT_BEFORE=0
if [[ -d "$APP_SUPPORT_DIR" ]]; then HAD_SUPPORT_BEFORE=1; fi

SMOKE_OUT="$("$APP_BUNDLE/Contents/MacOS/$APP_NAME" --smoke-test)"
echo "SMOKE_OUT=$SMOKE_OUT"
if [[ "$SMOKE_OUT" != "SMOKE_TEST_OK" ]]; then
  echo "ERROR: --smoke-test did not return SMOKE_TEST_OK"
  exit 1
fi

set +e
SELF_OUT="$("$APP_BUNDLE/Contents/MacOS/$APP_NAME" --self-test)"
SELF_EXIT=$?
set -e
echo "SELF_EXIT=$SELF_EXIT"
echo "$SELF_OUT"
if [[ "$SELF_EXIT" -ne 0 && "$SELF_EXIT" -ne 2 ]]; then
  echo "ERROR: --self-test failed with exit code $SELF_EXIT"
  exit 1
fi
if [[ "$SELF_OUT" != *'"sharingTypeVerified" : true'* ]]; then
  echo "ERROR: --self-test did not verify NSWindow.sharingType == .none"
  exit 1
fi

if [[ "$HAD_SUPPORT_BEFORE" -eq 0 && -d "$APP_SUPPORT_DIR" ]]; then
  echo "ERROR: --smoke-test or --self-test created live Application Support files!"
  exit 1
fi

echo "=== 7. Packaging ScreenShield-macOS.zip and ScreenShield-macOS.dmg ==="
ZIP_PATH="$DIST_DIR/ScreenShield-macOS.zip"
DMG_PATH="$DIST_DIR/ScreenShield-macOS.dmg"
DMG_STAGING="$DIST_DIR/dmg-staging"

ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/$APP_NAME.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create -volname "ScreenShield" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH"
rm -rf "$DMG_STAGING" "$DIST_DIR/ScreenShield.icns"

echo "=== 8. Mounting ScreenShield-macOS.dmg & running live macOS E2E verification ==="
MOUNT_DIR="$DIST_DIR/dmg-mount"
EXTRACT_DIR="$DIST_DIR/dmg-extracted"
E2E_DIR="$DIST_DIR/e2e-proof"
mkdir -p "$MOUNT_DIR" "$EXTRACT_DIR" "$E2E_DIR"

hdiutil attach "$DMG_PATH" -mountpoint "$MOUNT_DIR" -nobrowse -readonly
trap 'hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true' EXIT

if [[ ! -L "$MOUNT_DIR/Applications" ]]; then
  echo "ERROR: DMG is missing /Applications symlink"
  exit 1
fi

cp -R "$MOUNT_DIR/$APP_NAME.app" "$EXTRACT_DIR/$APP_NAME.app"
hdiutil detach "$MOUNT_DIR" -force
trap - EXIT

codesign --verify --deep --strict --verbose=2 "$EXTRACT_DIR/$APP_NAME.app"
"$EXTRACT_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" --e2e-verify "$E2E_DIR"

if [[ "$HAD_SUPPORT_BEFORE" -eq 0 && -d "$APP_SUPPORT_DIR" ]]; then
  echo "ERROR: --e2e-verify created live Application Support files!"
  exit 1
fi
rm -rf "$MOUNT_DIR" "$EXTRACT_DIR"

echo "=== 9. Final macOS artifacts & SHA-256 ==="
ls -lh "$ZIP_PATH" "$DMG_PATH" "$E2E_DIR"
shasum -a 256 "$ZIP_PATH" "$DMG_PATH"
