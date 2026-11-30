#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
OUTPUT_DIR="${1:-$SCRIPT_DIR/build}"
APP_NAME="Claude 启动助手.app"
APP_DIR="$OUTPUT_DIR/$APP_NAME"
MODULE_CACHE="$SCRIPT_DIR/.module-cache"
ICONSET_DIR="$SCRIPT_DIR/build-assets/AppIcon.iconset"

# Replace the previous bundle so an older icon cannot stay behind in Resources.
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$MODULE_CACHE"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

# Command Line Tools do not ship the SwiftUI macro plugin. @State and
# @Observable fail to compile there; the rest of this app does not use them.
if grep -nE '@State([^A-Za-z]|$)|@Observable([^A-Za-z]|$)|@StateObject([^A-Za-z]|$)|@Bindable([^A-Za-z]|$)' \
  "$SCRIPT_DIR"/Sources/ClaudeLauncher/*.swift; then
  echo "error: SwiftUI macros are unavailable with Command Line Tools only" >&2
  exit 1
fi

# Build the macOS multi-resolution icon from the generated 1254 px master.
sips -z 16 16 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
sips -z 32 32 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
sips -z 64 64 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
sips -z 256 256 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
sips -z 512 512 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
sips -z 1024 1024 "$SCRIPT_DIR/Resources/AppIcon-master.png" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null

# Prefer iconutil. When it is missing or rejects the iconset, write an ICNS
# with a TOC chunk and the standard PNG type codes, then refuse a file Dock
# would not accept.
CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
SWIFT_MODULE_CACHE_PATH="$MODULE_CACHE" \
xcrun swiftc -swift-version 5 -O \
  "$SCRIPT_DIR/Tools/make_icns.swift" \
  -o "$SCRIPT_DIR/build-assets/make_icns"
ICNS_OUT="$APP_DIR/Contents/Resources/AppIcon.icns"
if ! iconutil -c icns "$ICONSET_DIR" -o "$ICNS_OUT" \
  || ! "$SCRIPT_DIR/build-assets/make_icns" --verify "$ICNS_OUT"; then
  echo "iconutil unavailable or its ICNS failed verification; writing one with a TOC" >&2
  "$SCRIPT_DIR/build-assets/make_icns" "$ICONSET_DIR" "$ICNS_OUT"
  "$SCRIPT_DIR/build-assets/make_icns" --verify "$ICNS_OUT"
fi

cp "$SCRIPT_DIR/Resources/FloatIcon.png" "$APP_DIR/Contents/Resources/FloatIcon.png"
cp "$SCRIPT_DIR/Resources/HeaderIcon.png" "$APP_DIR/Contents/Resources/HeaderIcon.png"

CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
SWIFT_MODULE_CACHE_PATH="$MODULE_CACHE" \
xcrun swiftc \
  -swift-version 5 \
  -O \
  -framework CoreFoundation \
  -framework AppKit \
  -framework SwiftUI \
  "$SCRIPT_DIR/Sources/ClaudeLauncher/Logic.swift" \
  "$SCRIPT_DIR/Sources/ClaudeLauncher/main.swift" \
  -o "$APP_DIR/Contents/MacOS/ClaudeLauncher"

cp "$SCRIPT_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
codesign --force --deep --sign - "$APP_DIR"

echo "$APP_DIR"

