import AppKit

// MARK: - Entry point

if CommandLine.arguments.contains("--selftest") {
    exit(runSelfTest())
}

if CommandLine.arguments.contains("--print-settings") {
    let s = ShadowPlaySettings.shared
    let target = s.targetSize(nativeWidth: 3024, nativeHeight: 1964)
    let bitrate = s.effectiveBitrate(width: target.width, height: target.height, fps: s.fps)
    print("quality=\(s.quality.rawValue) resolution=\(kResolutionOptions[s.resolutionIndex].title) fps=\(s.fps) codec=\(s.codec.rawValue) bitrate=\(bitrate) size=\(target.width)x\(target.height)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
