#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/BeamDesk Host.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[1/4] Building BeamHost & BeamRelay (Release)..."
cd "$ROOT_DIR"
BUILD_FLAGS=(${=SWIFT_BUILD_FLAGS:-})
swift build "${BUILD_FLAGS[@]}" -c release --product BeamHost
swift build "${BUILD_FLAGS[@]}" -c release --product BeamRelay

echo "[2/4] Assembling BeamDesk Host.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$ROOT_DIR/.build/release/BeamHost" "$MACOS_DIR/BeamHost"
chmod +x "$MACOS_DIR/BeamHost"

echo "[3/4] Generating crisp macOS app icon (.icns)..."
ICON_OUT="$RESOURCES_DIR/AppIcon.icns"

swift - "$ICON_OUT" << 'SWIFT_EOF'
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Foundation

let outPath = CommandLine.arguments[1]

func renderIconPNG(px: Int) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let s = CGFloat(px)
    let inset = s * 0.08
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.22
    let rounded = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(rounded)
    ctx.clip()
    let colors = [
        CGColor(red: 0.10, green: 0.44, blue: 0.98, alpha: 1.0),
        CGColor(red: 0.30, green: 0.16, blue: 0.86, alpha: 1.0)
    ] as CFArray
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    ctx.restoreGState()

    ctx.addPath(rounded)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.strokePath()

    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: s * 0.56, y: s * 0.78))
    bolt.addLine(to: CGPoint(x: s * 0.30, y: s * 0.46))
    bolt.addLine(to: CGPoint(x: s * 0.49, y: s * 0.46))
    bolt.addLine(to: CGPoint(x: s * 0.44, y: s * 0.22))
    bolt.addLine(to: CGPoint(x: s * 0.70, y: s * 0.54))
    bolt.addLine(to: CGPoint(x: s * 0.51, y: s * 0.54))
    bolt.closeSubpath()
    ctx.addPath(bolt)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1.0))
    ctx.fillPath()

    let image = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

// Standard Apple ICNS PNG chunks (16@2x through 512@2x Retina)
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
]

var body = Data()
for (fourCC, size) in entries {
    let png = renderIconPNG(px: size)
    body.append(Data(fourCC.utf8))
    var len = UInt32(8 + png.count).bigEndian
    withUnsafeBytes(of: &len) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outPath))
SWIFT_EOF

cat > "$CONTENTS_DIR/Info.plist" << 'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleDisplayName</key>
    <string>BeamDesk Host</string>
    <key>CFBundleExecutable</key>
    <string>BeamHost</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.beamdesk.machost</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BeamDesk Host</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>iPad BeamDesk 클라이언트와 초저지연 원격 접속 스트리밍 연결을 수립합니다.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>iPad로 맥북 화면과 시스템 사운드를 실시간 저지연 전송합니다.</string>
</dict>
</plist>
PLIST_EOF

echo "[4/4] Ad-hoc code signing bundle..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "Done! Packaged: $APP_BUNDLE"
