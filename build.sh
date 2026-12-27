#!/bin/bash
# Build ShadowPlay.app (menu-bar app) in ./build
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ShadowPlay.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources/Icons/png" "$APP/Contents/Resources/Fonts"
cp Icons/png/*.png "$APP/Contents/Resources/Icons/png/"
cp Fonts/*.ttf "$APP/Contents/Resources/Fonts/"

# Build for the host architecture by default. Set SHADOWPLAY_UNIVERSAL=1 to build arm64 + x86_64
# (needed when sharing the app between Apple Silicon and Intel/Hackintosh machines).
SWIFT_FLAGS=(-O -swift-version 5)
FRAMEWORKS=(-framework AppKit -framework AVFoundation -framework Carbon -framework CoreMedia \
  -framework ScreenCaptureKit -framework VideoToolbox -framework CoreImage -framework UniformTypeIdentifiers)
BIN="$APP/Contents/MacOS/ShadowPlay"

if [[ "${SHADOWPLAY_UNIVERSAL:-0}" == "1" ]]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  swiftc "${SWIFT_FLAGS[@]}" ShadowPlay.swift Settings.swift Modules.swift main.swift \
    -o "$TMP/arm64" "${FRAMEWORKS[@]}"
  swiftc "${SWIFT_FLAGS[@]}" -target x86_64-apple-macos14.0 ShadowPlay.swift Settings.swift Modules.swift main.swift \
    -o "$TMP/x86_64" "${FRAMEWORKS[@]}"
  lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$BIN"
else
  swiftc "${SWIFT_FLAGS[@]}" ShadowPlay.swift Settings.swift Modules.swift main.swift \
    -o "$BIN" "${FRAMEWORKS[@]}"
fi

# Stable designated requirement: TCC stores identifier+cdhash by default, so every rebuild
# (new cdhash) invalidates Screen Recording permission. Pin requirement to bundle id instead.
codesign --force --sign - -i com.shadowplay.macos \
  -r='designated => identifier "com.shadowplay.macos"' "$APP" >/dev/null
echo "built $APP"
