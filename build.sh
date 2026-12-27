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

swiftc -O -swift-version 5 ShadowPlay.swift Settings.swift Modules.swift main.swift \
  -o "$APP/Contents/MacOS/ShadowPlay" \
  -framework AppKit \
  -framework AVFoundation \
  -framework Carbon \
  -framework CoreMedia \
  -framework ScreenCaptureKit \
  -framework VideoToolbox \
  -framework CoreImage \
  -framework UniformTypeIdentifiers

# Stable designated requirement: TCC stores identifier+cdhash by default, so every rebuild
# (new cdhash) invalidates Screen Recording permission. Pin requirement to bundle id instead.
codesign --force --sign - -i com.shadowplay.macos \
  -r='designated => identifier "com.shadowplay.macos"' "$APP" >/dev/null
echo "built $APP"
