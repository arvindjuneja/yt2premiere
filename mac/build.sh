#!/bin/bash
# Build YT2Premiere.app (native macOS menu bar app) into mac/dist/.
set -euo pipefail
cd "$(dirname "$0")"

# The glass UI needs the macOS 26 SDK, which ships with Xcode rather than the
# Command Line Tools on some setups.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

swift build -c release

APP="dist/YT2Premiere.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/YT2Premiere" "$APP/Contents/MacOS/YT2Premiere"
cp Info.plist "$APP/Contents/Info.plist"

# App icon: render one PNG, scale it into an .icns.
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
swift scripts/make_icon.swift "$ICONSET/base.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$ICONSET/base.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$ICONSET/base.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
rm "$ICONSET/base.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP"
echo "Built $PWD/$APP"
