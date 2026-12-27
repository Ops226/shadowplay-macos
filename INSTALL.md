# Install ShadowPlay

## Download
Pick the release for the branch you want:
- Main (Apple Silicon only): https://github.com/Ops226/shadowplay-macos/releases/download/v1.0-main/ShadowPlay-main.zip
- AMD Hackintosh (universal arm64 + x86_64): https://github.com/Ops226/shadowplay-macos/releases/download/v1.0-amd-hackintosh/ShadowPlay-amd-hackintosh.zip

## Install
1. Unzip the downloaded file.
2. Drag `ShadowPlay.app` into `/Applications`.
3. First launch: right-click `ShadowPlay.app` → **Open** (the app is ad-hoc signed, so Gatekeeper asks once).
4. Grant **Screen Recording** in System Settings → Privacy & Security → Screen Recording.
5. Launch again / it starts capture automatically.

The app is a menu-bar app (no Dock icon). Settings and keybinds are saved automatically and restored on reopen.

## Build from source
```sh
./build.sh          # host architecture
SHADOWPLAY_UNIVERSAL=1 ./build.sh   # universal arm64 + x86_64
```
