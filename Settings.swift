import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreText
import VideoToolbox
import CoreMedia

// MARK: - NVIDIA Sans fonts (bundled from NVIDIA App osc/*.woff2, converted to ttf)

func registerNVFonts() {
    for name in ["NVIDIASans-Regular", "NVIDIASans-Medium", "NVIDIASans-Bold"] {
        if let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

func nvFont(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
    let name: String
    switch weight {
    case .bold, .semibold: name = "NVIDIASans-Bold"
    case .medium: name = "NVIDIASans-Medium"
    default: name = "NVIDIASans-Regular"
    }
    return NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size, weight: weight)
}

// MARK: - Video settings (persisted; applied when capture starts/restarts)

let kQualityKey = "videoQuality"
let kResolutionIndexKey = "captureResolutionIndex"
let kFrameRateIndexKey = "captureFrameRateIndex"
let kCodecKey = "captureCodec"
let kBitrateMbpsKey = "captureBitrateMbps"
let kHDRKey = "captureHDR"
let kAudioModeKey = "audioMode"
let kAudioTracksKey = "audioTracks"
let kSystemAudioVolumeKey = "systemAudioVolume"
let kMicAudioVolumeKey = "micAudioVolume"
let kMicrophoneEnabledKey = "microphoneEnabled"
let kMicrophoneDeviceKey = "microphoneDeviceID"
let kCaptureSourceKey = "captureSource"
let kCaptureDisplayIDKey = "captureDisplayID"
let kCaptureAppPIDKey = "captureAppPID"
let kCaptureAppNameKey = "captureAppName"
let kWebcamEnabledKey = "webcamEnabled"
let kWebcamSizeKey = "webcamSize"
let kWebcamPositionKey = "webcamPosition"
let kBroadcastIngestKey = "broadcastIngestURL"
let kBroadcastKeyKey = "broadcastStreamKey"
let kHighlightsEnabledKey = "highlightsEnabled"

enum VideoQualityPreset: String, CaseIterable {
    case low, medium, high, ultra, custom

    var title: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .ultra: return "Ultra"
        case .custom: return "Custom"
        }
    }

    /// Bits per pixel per frame for automatic bitrate (higher = better quality).
    var bitsPerPixel: Double {
        switch self {
        case .low: return 0.03
        case .medium: return 0.05
        case .high: return 0.08
        case .ultra: return 0.12
        case .custom: return 0
        }
    }
}

struct ResolutionOption {
    let title: String
    let width: Int? // nil = native display pixels
}

let kResolutionOptions: [ResolutionOption] = [
    .init(title: "Native", width: nil),
    .init(title: "1280 x 720", width: 1280),
    .init(title: "1920 x 1080", width: 1920),
    .init(title: "2560 x 1440", width: 2560),
    .init(title: "3840 x 2160", width: 3840),
]

let kFrameRateOptions: [(title: String, fps: Int)] = [
    ("30 FPS", 30),
    ("60 FPS", 60),
    ("120 FPS", 120),
]

enum CaptureCodec: String, CaseIterable {
    case h264, hevc, av1

    var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .av1: return "AV1"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        case .av1: return AVVideoCodecType(rawValue: "av01")
        }
    }

    /// Hardware capability probe: tries a small compression session and caches the result.
    /// AMD GPUs on Hackintosh may lack HEVC encode; Intel Quick Sync, Apple Silicon and supported
    /// AMD cards expose H.264/HEVC. AV1 encode is absent on macOS regardless of GPU.
    var isAvailable: Bool {
        switch self {
        case .h264: return CaptureCodec.canEncode(kCMVideoCodecType_H264)
        case .hevc: return CaptureCodec.canEncode(kCMVideoCodecType_HEVC)
        case .av1: return CaptureCodec.hasAV1Encoder
        }
    }

    static func canEncode(_ codec: FourCharCode) -> Bool {
        let key = "vt.canEncode.\(codec)"
        if let cached = canEncodeCache[key] { return cached }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: 1280, height: 720,
                                                codecType: codec, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        let ok = status == noErr && session != nil
        canEncodeCache[key] = ok
        return ok
    }
    private static var canEncodeCache: [String: Bool] = [:]

    static var hasAV1Encoder: Bool {
        canEncode(kCMVideoCodecType_AV1)
    }

    /// Codec to actually use: requested codec when encodable, else HEVC when available, else H.264.
    static func effective(_ requested: CaptureCodec) -> CaptureCodec {
        if requested.isAvailable { return requested }
        if CaptureCodec.hevc.isAvailable { return .hevc }
        return .h264
    }

    /// Codecs available for selection (unavailable ones stay listed but disabled with a hint).
    static var selectable: [CaptureCodec] { allCases.filter { $0.isAvailable } }
}

enum AudioMode: String, CaseIterable {
    case off, system, mic, both

    var title: String {
        switch self {
        case .off: return "Off"
        case .system: return "System sounds"
        case .mic: return "Microphone"
        case .both: return "Both"
        }
    }

    var capturesSystem: Bool { self == .system || self == .both }
    var capturesMic: Bool { self == .mic || self == .both }
}

enum AudioTracksMode: String, CaseIterable {
    case single, separate

    var title: String {
        switch self {
        case .single: return "One track"
        case .separate: return "Two tracks"
        }
    }
}

let kBitrateOptions: [Int] = [10, 20, 30, 40, 50, 60, 80, 100]

let kBufferSecondsOptions: [Int] = [30, 60, 120, 180, 300, 600, 1200]

func bufferSecondsTitle(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) secs" }
    let m = seconds / 60
    return m == 1 ? "1 min" : "\(m) mins"
}

final class ShadowPlaySettings {
    static let shared = ShadowPlaySettings()
    private let defaults = UserDefaults.standard

    private init() {}

    /// Writes go through cfprefsd; flush immediately so settings survive closing/reopening and abrupt quits.
    private func flush() { defaults.synchronize() }

    var quality: VideoQualityPreset {
        get { VideoQualityPreset(rawValue: defaults.string(forKey: kQualityKey) ?? "") ?? .high }
        set { defaults.set(newValue.rawValue, forKey: kQualityKey); flush() }
    }

    var resolutionIndex: Int {
        get {
            let i = defaults.object(forKey: kResolutionIndexKey) as? Int ?? 0
            return min(max(i, 0), kResolutionOptions.count - 1)
        }
        set {
            defaults.set(min(max(newValue, 0), kResolutionOptions.count - 1), forKey: kResolutionIndexKey)
            flush()
        }
    }

    var frameRateIndex: Int {
        get {
            let i = defaults.object(forKey: kFrameRateIndexKey) as? Int ?? 1
            return min(max(i, 0), kFrameRateOptions.count - 1)
        }
        set {
            defaults.set(min(max(newValue, 0), kFrameRateOptions.count - 1), forKey: kFrameRateIndexKey)
            flush()
        }
    }

    var codec: CaptureCodec {
        get { CaptureCodec(rawValue: defaults.string(forKey: kCodecKey) ?? "") ?? .h264 }
        set { defaults.set(newValue.rawValue, forKey: kCodecKey); flush() }
    }

    var bitrateMbps: Int {
        get {
            let v = defaults.object(forKey: kBitrateMbpsKey) as? Int ?? 50
            return min(max(v, kBitrateOptions.first ?? 10), kBitrateOptions.last ?? 100)
        }
        set { defaults.set(newValue, forKey: kBitrateMbpsKey); flush() }
    }

    var hdrEnabled: Bool {
        get { defaults.bool(forKey: kHDRKey) }
        set { defaults.set(newValue, forKey: kHDRKey); flush() }
    }

    var audioMode: AudioMode {
        get { AudioMode(rawValue: defaults.string(forKey: kAudioModeKey) ?? "") ?? .system }
        set { defaults.set(newValue.rawValue, forKey: kAudioModeKey); flush() }
    }

    var audioTracksMode: AudioTracksMode {
        get { AudioTracksMode(rawValue: defaults.string(forKey: kAudioTracksKey) ?? "") ?? .single }
        set { defaults.set(newValue.rawValue, forKey: kAudioTracksKey); flush() }
    }

    var systemAudioVolume: Double {
        get { defaults.object(forKey: kSystemAudioVolumeKey) as? Double ?? 1.0 }
        set { defaults.set(min(max(newValue, 0), 2), forKey: kSystemAudioVolumeKey); flush() }
    }

    var micAudioVolume: Double {
        get { defaults.object(forKey: kMicAudioVolumeKey) as? Double ?? 1.0 }
        set { defaults.set(min(max(newValue, 0), 2), forKey: kMicAudioVolumeKey); flush() }
    }

    var microphoneEnabled: Bool {
        get { defaults.bool(forKey: kMicrophoneEnabledKey) }
        set { defaults.set(newValue, forKey: kMicrophoneEnabledKey); flush() }
    }

    var microphoneDeviceID: String? {
        get { defaults.string(forKey: kMicrophoneDeviceKey) }
        set { defaults.set(newValue, forKey: kMicrophoneDeviceKey); flush() }
    }

    /// "display" or "app" — desktop capture vs a specific running app (NVIDIA game capture).
    var captureSourceMode: String {
        get { defaults.string(forKey: kCaptureSourceKey) ?? "display" }
        set { defaults.set(newValue, forKey: kCaptureSourceKey); flush() }
    }

    var captureDisplayID: CGDirectDisplayID? {
        get {
            let v = defaults.object(forKey: kCaptureDisplayIDKey) as? Int
            return v.map { CGDirectDisplayID($0) }
        }
        set { defaults.set(newValue.map { Int($0) }, forKey: kCaptureDisplayIDKey); flush() }
    }

    var captureAppPID: pid_t? {
        get {
            let v = defaults.object(forKey: kCaptureAppPIDKey) as? Int
            return v.map { pid_t($0) }
        }
        set { defaults.set(newValue.map { Int($0) }, forKey: kCaptureAppPIDKey); flush() }
    }

    var captureAppName: String {
        get { defaults.string(forKey: kCaptureAppNameKey) ?? "" }
        set { defaults.set(newValue, forKey: kCaptureAppNameKey); flush() }
    }

    var webcamEnabled: Bool {
        get { defaults.bool(forKey: kWebcamEnabledKey) }
        set { defaults.set(newValue, forKey: kWebcamEnabledKey); flush() }
    }

    var webcamSizeIndex: Int {
        get { min(max(defaults.object(forKey: kWebcamSizeKey) as? Int ?? 1, 0), WebcamOverlayController.Size.allCases.count - 1) }
        set { defaults.set(newValue, forKey: kWebcamSizeKey); flush() }
    }

    var webcamPositionIndex: Int {
        get { min(max(defaults.object(forKey: kWebcamPositionKey) as? Int ?? 1, 0), WebcamOverlayController.Position.allCases.count - 1) }
        set { defaults.set(newValue, forKey: kWebcamPositionKey); flush() }
    }

    var broadcastIngestURL: String {
        get { defaults.string(forKey: kBroadcastIngestKey) ?? "" }
        set { defaults.set(newValue, forKey: kBroadcastIngestKey); flush() }
    }

    var broadcastStreamKey: String {
        get { defaults.string(forKey: kBroadcastKeyKey) ?? "" }
        set { defaults.set(newValue, forKey: kBroadcastKeyKey); flush() }
    }

    var highlightsEnabled: Bool {
        get { defaults.bool(forKey: kHighlightsEnabledKey) }
        set { defaults.set(newValue, forKey: kHighlightsEnabledKey); flush() }
    }

    var fps: Int { kFrameRateOptions[frameRateIndex].fps }

    /// Output size for the configured resolution, preserving the display aspect ratio (even height).
    func targetSize(nativeWidth: Int, nativeHeight: Int) -> (width: Int, height: Int) {
        guard let targetWidth = kResolutionOptions[resolutionIndex].width else {
            return (nativeWidth, nativeHeight)
        }
        let raw = Double(targetWidth) * Double(nativeHeight) / Double(max(1, nativeWidth))
        let evenHeight = max(2, Int(raw.rounded()) & ~1)
        return (targetWidth, evenHeight)
    }

    /// Encoder bitrate in bits/sec. Presets derive from pixels*fps*bpp; Custom uses the Mbps setting.
    func effectiveBitrate(width: Int, height: Int, fps: Int) -> Int {
        let preset = quality
        if preset == .custom {
            return bitrateMbps * 1_000_000
        }
        let raw = Double(width) * Double(height) * Double(fps) * preset.bitsPerPixel
        let clamped = min(100_000_000, max(4_000_000, Int(raw)))
        return clamped
    }
}

// MARK: - Key binds (persisted; Carbon global hotkeys)

struct KeyCombo: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32 // Carbon modifier mask: cmdKey/optionKey/controlKey/shiftKey

    var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        s += keyName(keyCode)
        return s
    }

    private func keyName(_ code: UInt32) -> String {
        switch Int(code) {
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Delete: return "Delete"
        case kVK_Escape: return "Esc"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        default: return "Key\(code)"
        }
    }
}

enum HotkeyAction: String, CaseIterable {
    case toggleOverlay
    case toggleRecord
    case toggleInstantReplay
    case saveReplay
    case screenshot
    case saveHighlight

    var title: String {
        switch self {
        case .toggleOverlay: return "Open/close the overlay"
        case .toggleRecord: return "Toggle record on/off"
        case .toggleInstantReplay: return "Toggle Instant Replay on/off"
        case .saveReplay: return "Save last Instant Replay"
        case .screenshot: return "Save a screenshot"
        case .saveHighlight: return "Save a highlight"
        }
    }

    var subtitle: String {
        switch self {
        case .toggleOverlay: return "Open/close the in-game overlay"
        case .toggleRecord: return "Start or stop and save a recording"
        case .toggleInstantReplay: return "Turn Instant Replay on/off"
        case .saveReplay: return "Save the last minutes recorded"
        case .screenshot: return "Capture a screenshot"
        case .saveHighlight: return "Mark the current moment as a highlight"
        }
    }

    /// Defaults mirror NVIDIA's Windows defaults (Alt+F9 record, Alt+F10 save, Alt+Shift+F10 IR, Alt+F1 screenshot, Alt+Z overlay).
    var defaultCombo: KeyCombo {
        switch self {
        case .toggleOverlay: return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(optionKey))
        case .toggleRecord: return KeyCombo(keyCode: UInt32(kVK_F9), modifiers: UInt32(optionKey))
        case .toggleInstantReplay: return KeyCombo(keyCode: UInt32(kVK_F10), modifiers: UInt32(optionKey | shiftKey))
        case .saveReplay: return KeyCombo(keyCode: UInt32(kVK_F10), modifiers: UInt32(optionKey))
        case .screenshot: return KeyCombo(keyCode: UInt32(kVK_F1), modifiers: UInt32(optionKey))
        case .saveHighlight: return KeyCombo(keyCode: UInt32(kVK_F2), modifiers: UInt32(optionKey))
        }
    }
}

final class KeybindStore {
    static let shared = KeybindStore()
    private let defaults = UserDefaults.standard
    private var combos: [HotkeyAction: KeyCombo] = [:]

    private init() {
        load()
    }

    private func load() {
        let raw = defaults.dictionary(forKey: kKeybindsKey) as? [String: [Int]] ?? [:]
        for action in HotkeyAction.allCases {
            if let arr = raw[action.rawValue], arr.count == 2 {
                combos[action] = KeyCombo(keyCode: UInt32(arr[0]), modifiers: UInt32(arr[1]))
            } else {
                combos[action] = action.defaultCombo
            }
        }
    }

    private func save() {
        var raw: [String: [Int]] = [:]
        for (action, combo) in combos {
            raw[action.rawValue] = [Int(combo.keyCode), Int(combo.modifiers)]
        }
        defaults.set(raw, forKey: kKeybindsKey)
        // Flush immediately: hotkey changes must survive closing/reopening even if the process is
        // quit abruptly right after the key is captured.
        defaults.synchronize()
    }

    func combo(for action: HotkeyAction) -> KeyCombo {
        combos[action] ?? action.defaultCombo
    }

    func conflict(_ combo: KeyCombo, excluding action: HotkeyAction) -> HotkeyAction? {
        for other in HotkeyAction.allCases where other != action {
            if self.combo(for: other) == combo { return other }
        }
        return nil
    }

    /// Returns false when the combo is already bound to another action.
    @discardableResult
    func set(_ combo: KeyCombo, for action: HotkeyAction) -> Bool {
        if conflict(combo, excluding: action) != nil { return false }
        combos[action] = combo
        save()
        return true
    }

    func resetDefaults() {
        for action in HotkeyAction.allCases { combos[action] = action.defaultCombo }
        save()
    }
}

/// Converts AppKit modifier flags to the Carbon hotkey modifier mask.
func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var out: UInt32 = 0
    if flags.contains(.command) { out |= UInt32(cmdKey) }
    if flags.contains(.shift) { out |= UInt32(shiftKey) }
    if flags.contains(.option) { out |= UInt32(optionKey) }
    if flags.contains(.control) { out |= UInt32(controlKey) }
    return out
}
