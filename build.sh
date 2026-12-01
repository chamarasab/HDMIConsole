#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="HDMIConsole.app"
BUILD_DIR="build"
CONTENTS_DIR="$BUILD_DIR/$APP_NAME/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "Compiling HDMIConsole..."
swiftc -O -target arm64-apple-macosx14.0 \
  -framework Cocoa \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework Metal \
  -framework QuartzCore \
  -framework IOKit \
  Sources/main.swift \
  -o "$MACOS_DIR/HDMIConsole"

cp Info.plist "$CONTENTS_DIR/Info.plist"

echo "Generating app icon..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift -e '
import Cocoa
let size = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size)
let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: 40, dy: 40), xRadius: 210, yRadius: 210)
let grad = NSGradient(starting: NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.18, alpha: 1),
                      ending: NSColor(calibratedRed: 0.14, green: 0.28, blue: 0.45, alpha: 1))!
grad.draw(in: bgPath, angle: -45)

// Screen bezel
let screenRect = NSRect(x: 190, y: 270, width: 644, height: 420)
let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 36, yRadius: 36)
NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.11, alpha: 1).setFill()
screenPath.fill()
NSColor(calibratedRed: 0.30, green: 0.78, blue: 0.96, alpha: 0.9).setStroke()
screenPath.lineWidth = 18
screenPath.stroke()

// Play triangle inside screen
let tri = NSBezierPath()
tri.move(to: NSPoint(x: 455, y: 400))
tri.line(to: NSPoint(x: 455, y: 560))
tri.line(to: NSPoint(x: 595, y: 480))
tri.close()
NSColor(calibratedRed: 0.30, green: 0.85, blue: 0.65, alpha: 1).setFill()
tri.fill()

// Stand
let stand = NSBezierPath(roundedRect: NSRect(x: 430, y: 210, width: 164, height: 28), xRadius: 14, yRadius: 14)
NSColor.white.withAlphaComponent(0.75).setFill()
stand.fill()

image.unlockFocus()
if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
   let png = rep.representation(using: .png, properties: [:]) {
    try png.write(to: URL(fileURLWithPath: "'"$BUILD_DIR"'/icon_1024.png"))
}
'
for s in 16 32 128 256 512; do
  sips -z $s $s "$BUILD_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${s}x${s}.png" >/dev/null
  s2=$((s * 2))
  sips -z $s2 $s2 "$BUILD_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

echo "Code signing (ad-hoc)..."
codesign --force --deep --sign - "$BUILD_DIR/$APP_NAME"

echo "Installing to /Applications/$APP_NAME..."
rm -rf "/Applications/$APP_NAME"
mv "$BUILD_DIR/$APP_NAME" "/Applications/$APP_NAME"
rm -rf "$BUILD_DIR"

echo "Done! Installed at /Applications/$APP_NAME"
