# ShadowPlay for macOS

Menu-bar recreation of NVIDIA ShadowPlay (instant replay circular buffer, manual recording,
screenshots, floating indicator overlay, global hotkeys) modeled on the NVIDIA App 11.0.9.603
ShadowPlay feature surface.

## Build

```sh
./build.sh                              # -> build/ShadowPlay.app (ad-hoc signed)
./build.sh && ./build/ShadowPlay.app/Contents/MacOS/ShadowPlay --selftest
```

Requires Xcode Command Line Tools (`swiftc`) on macOS 14+ (uses macOS 15 `export(to:as:)` when available).
The app is LSUIElement (menu-bar only, no Dock icon).

## Run

```sh
open build/ShadowPlay.app
```

First launch asks for **Screen Recording** permission (System Settings → Privacy & Security →
Screen Recording → enable *ShadowPlay*). Capture starts automatically when you return to the app;
if capture still refuses, relaunch the app once after granting.

## Usage

Status item (record.circle) menu:

| Action | Hotkey |
|---|---|
| Save Instant Replay (last N minutes) | ⌥F10 |
| Start / Stop Recording | ⌥F9 |
| Save Screenshot | ⌥F1 |
| Save Highlight | ⌥F2 |
| Show / Hide Overlay | ⌥Z |

- Buffer length: 1/2/3/5/10/20 min (default 5 min), remembered in `UserDefaults`.
- Output: `~/Movies/ShadowPlay/` (`InstantReplay-*.mp4`, `Recording-*.mp4`, `Screenshots/*.png`).
- Overlay: small pill top-right of the main display; shows `⟳ INSTANT REPLAY · 5:00`
  or `● REC mm:ss` plus save toasts. The overlay window is excluded from the capture.
  Overlay pages (⌥Z) cover output format (quality/resolution/fps/codec/bitrate/HDR), audio,
  capture source (display or app), webcam, broadcast, highlights, and shortcuts.
- Captures the selected display or application, 30/60/120 fps, H.264 or HEVC, bitrate from
  resolution/quality (or custom), SDR/HDR, system and/or microphone audio (one mixed track or two
  tracks), optional webcam PIP overlay, RTMP broadcast via ffmpeg, manual highlight markers.

## Modules

- **Audio**: `SCStreamConfiguration.capturesAudio` (system) and `captureMicrophone` (mic, macOS 15+),
  mixed in 1024-frame chunks or written as separate tracks; per-source volume; microphone device picker.
- **Capture source**: desktop display selection (`SCContentFilter(display:excludingWindows:)`) or a
  single application (`SCContentFilter(display:including:exceptingWindows:)`); HDR via the ScreenCaptureKit
  HDR stream preset, tagged HLG/BT.2020 on HEVC.
- **Webcam**: AVFoundation camera capture, PIP panel and CoreImage compositing into recorded frames.
- **Broadcast**: `BroadcastService` pipes the latest saved MP4 through local `ffmpeg` (`-c copy -f flv`).
- **Highlights**: manual markers (`HighlightStore`, ⌥F2) save the Instant Replay clip alongside the marker.
- **Codecs**: runtime VideoToolbox probe (`CaptureCodec.canEncode`) so only encoders the current GPU
  actually exposes are selectable; requested codec falls back to HEVC then H.264. AV1 remains unavailable
  (no AVAssetWriter/VideoToolbox AV1 encoder on macOS).

## AMD Hackintosh / Intel notes

- No vendor-specific code paths: everything uses ScreenCaptureKit, VideoToolbox, CoreImage and
  AVFoundation. Supported AMD dGPUs (Metal active) and Intel iGPUs (Quick Sync) run the app unchanged.
- Codec/HDR support is probed at runtime: if HEVC encoding is missing (some AMD cards/kexts) the app
  falls back to H.264; HDR is disabled when no EDR display or HEVC encoder is present instead of failing.
- Build a universal binary for sharing with Intel/Hackintosh machines:
  `SHADOWPLAY_UNIVERSAL=1 ./build.sh` (needs the x86_64 SDK slice).
- NVIDIA GPUs are not viable: macOS 14+ dropped support (web drivers stop at 10.13 for Maxwell/Pascal,
  Turing+ never supported), and the app requires macOS 14 APIs.
- `ffmpeg` for broadcast is found via `PATH` then common Homebrew/MacPorts locations.

## Settings

All video, audio, capture-source, webcam, broadcast, highlight, buffer, and keybind settings persist in
`UserDefaults` (`com.shadowplay.macos` domain) and are flushed on change and quit, so closing and
reopening the app (or the overlay) restores them. No user-specific paths, preferences, or identifiers
are baked in; the project builds and runs from any checkout.

## Known limits

- No game-engine hooks; highlights are manual markers, not automatic game events.
- AV1 encoding is unavailable; selecting AV1 falls back to the "not available" hint.
- Single display/application per capture; display hot-plug/reconfigure while running needs a restart.
- Broadcast streams a finished recording (not the live buffer).
- macOS will show the Screen Recording permission state; microphone/camera prompts appear on first use.
