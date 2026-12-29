#!/bin/bash
# Build YT2Premiere.app (native macOS menu bar app) into mac/dist/.
#
#   ./build.sh                    this Mac's architecture, uses installed tools
#   ./build.sh --universal        arm64 + x86_64
#   ./build.sh --zip              also write a zip of the app next to it
#   ./build.sh --binaries DIR     put ffmpeg, ffprobe and deno from DIR in the app
#
# A ready-to-download build (packaging/fetch_binaries.py fills the folder):
#   python3 packaging/fetch_binaries.py --platform macos --dest packaging/bin
#   mac/build.sh --universal --zip --binaries packaging/bin
#
# APP_VERSION=1.2.3 sets the version; YT2P_DIST=DIR writes somewhere else.
set -euo pipefail

usage() { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; }

UNIVERSAL=""
ZIP=""
BINARIES=""
while [ $# -gt 0 ]; do
    case "$1" in
        --universal) UNIVERSAL=1 ;;
        --zip) ZIP=1 ;;
        --binaries)
            [ $# -ge 2 ] || { echo "--binaries needs a folder" >&2; exit 2; }
            BINARIES="$(cd "$2" && pwd)"
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

cd "$(dirname "$0")"

# The glass UI needs the macOS 26 SDK, which ships with Xcode rather than the
# Command Line Tools on some setups.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

SWIFT_FLAGS=(-c release)
if [ -n "$UNIVERSAL" ]; then
    SWIFT_FLAGS+=(--arch arm64 --arch x86_64)
fi
swift build "${SWIFT_FLAGS[@]}"

DIST="${YT2P_DIST:-dist}"
mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"
APP="$DIST/YT2Premiere.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)/YT2Premiere" "$APP/Contents/MacOS/YT2Premiere"
cp Info.plist "$APP/Contents/Info.plist"
if [ -n "${APP_VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" \
        -c "Set :CFBundleVersion $APP_VERSION" "$APP/Contents/Info.plist"
fi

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

# Bundled tools: the app looks in Contents/Resources before anything installed.
if [ -n "$BINARIES" ]; then
    for tool in ffmpeg ffprobe deno; do
        [ -f "$BINARIES/$tool" ] || { echo "Missing $BINARIES/$tool" >&2; exit 1; }
        if [ -n "$UNIVERSAL" ]; then
            lipo "$BINARIES/$tool" -verify_arch arm64 x86_64 ||
                { echo "$tool is not universal" >&2; exit 1; }
        fi
        cp "$BINARIES/$tool" "$APP/Contents/Resources/$tool"
        chmod 755 "$APP/Contents/Resources/$tool"
        # Nested code is signed before the bundle that contains it.
        codesign --force --sign - "$APP/Contents/Resources/$tool"
    done
    # Their licences have to be distributed with them.
    [ -d "$BINARIES/licenses" ] || { echo "Missing $BINARIES/licenses" >&2; exit 1; }
    cp -R "$BINARIES/licenses" "$APP/Contents/Resources/licenses"
fi

codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"

if [ -n "$ZIP" ]; then
    ARCHIVE="$DIST/YT2Premiere-macos${UNIVERSAL:+-universal}.zip"
    rm -f "$ARCHIVE"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
    echo "Zipped $ARCHIVE"
fi
