import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

// MARK: - Shared model helpers

/// Formats an arbitrary MediaTime for display.
func formatDuration(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// A running app that can be chosen as capture target (NVIDIA "desktop capture" / game capture toggle).
struct CaptureTargetApp: Equatable {
    let pid: pid_t
    let name: String
    let bundleID: String

    var displayName: String { name.isEmpty ? "pid \(pid)" : name }
}

/// Enumerates visible displays (ScreenCaptureKit) — used by the Display selector.
func availableDisplays() -> [(id: CGDirectDisplayID, width: Int, height: Int, main: Bool)] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 8)
    CGGetActiveDisplayList(8, &ids, &count)
    return ids.prefix(Int(count)).map { id in
        (id, Int(CGDisplayPixelsWide(id)), Int(CGDisplayPixelsHigh(id)), CGDisplayIsMain(id) != 0)
    }
}

/// Enumerates apps with a regular UI (for game/window capture selection).
func availableApps() -> [CaptureTargetApp] {
    NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
        .map { CaptureTargetApp(pid: $0.processIdentifier, name: $0.localizedName ?? $0.bundleIdentifier ?? "pid \($0.processIdentifier)", bundleID: $0.bundleIdentifier ?? "") }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

// MARK: - Microphone capture + mixing (SCStreamOutputType.microphone)

/// Captures the system microphone via ScreenCaptureKit (macOS 15+). Produces PCM samples that go
/// into the recorder's audio mixer. Mirrors NVIDIA's `captureMicrophone` / mic audio path.
final class MicrophoneCapture: NSObject, SCStreamOutput {
    private(set) var stream: SCStream?
    private(set) var deviceID: String?
    var onSample: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    static func devices() -> [AVCaptureDevice] {
        if #available(macOS 15.0, *) {
            return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        }
        return AVCaptureDevice.devices(for: .audio)
    }

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission(_ completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    func start(deviceID: String?, configuration: SCStreamConfiguration, filter: SCContentFilter, queue: DispatchQueue, completion: @escaping (Error?) -> Void) {
        if stream != nil { completion(nil); return }
        guard #available(macOS 15.0, *) else {
            completion(ShadowError.message("Microphone capture requires macOS 15+"))
            return
        }
        let cfg = configuration
        cfg.captureMicrophone = true
        cfg.microphoneCaptureDeviceID = deviceID
        let s = SCStream(filter: filter, configuration: cfg, delegate: nil)
        do {
            try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        } catch {
            completion(error)
            return
        }
        self.deviceID = deviceID
        self.stream = s
        Task {
            do {
                try await s.startCapture()
                completion(nil)
            } catch {
                self.stream = nil
                completion(error)
            }
        }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        s.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if #available(macOS 15.0, *), type == .microphone {
            onSample?(sampleBuffer)
        }
    }
}

// MARK: - Audio levels

/// Tracks RMS level (dBFS) for system + microphone streams so the HUD/overlay can show levels and
/// the user can toggle sources (NVIDIA shows mic/system meters in the overlay).
final class AudioLevelTracker {
    private(set) var peak: Float = 0
    private(set) var rms: Float = 0
    private var smoothed: Float = 0

    func reset() { peak = 0; rms = 0; smoothed = 0 }

    func ingest(_ sampleBuffer: CMSampleBuffer) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard status == kCMBlockBufferNoErr, let dataPointer else { return }

        // ScreenCaptureKit audio is float32 (or 16-bit) interleaved/stereo; read as Float32 when aligned.
        let format = CMSampleBufferGetFormatDescription(sampleBuffer)
        let asbd = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let isFloat = (asbd?.mFormatFlags ?? 0) & kAudioFormatFlagIsFloat != 0
        let byteCount = min(totalLength, lengthAtOffset > 0 ? lengthAtOffset : totalLength)
        guard byteCount > 0 else { return }

        var sum: Float = 0
        var maxAbs: Float = 0
        var count = 0
        if isFloat {
            let samples = byteCount / MemoryLayout<Float>.size
            dataPointer.withMemoryRebound(to: Float.self, capacity: samples) { ptr in
                for i in 0..<samples {
                    let v = abs(ptr[i])
                    sum += ptr[i] * ptr[i]
                    maxAbs = max(maxAbs, v)
                }
                count = samples
            }
        } else {
            let samples = byteCount / MemoryLayout<Int16>.size
            dataPointer.withMemoryRebound(to: Int16.self, capacity: samples) { ptr in
                for i in 0..<samples {
                    let f = Float(ptr[i]) / Float(Int16.max)
                    sum += f * f
                    maxAbs = max(maxAbs, abs(f))
                }
                count = samples
            }
        }
        guard count > 0 else { return }
        let r = sqrt(sum / Float(count))
        smoothed = smoothed * 0.85 + r * 0.15
        rms = smoothed
        peak = max(maxAbs, peak * 0.92)
    }
}

// MARK: - Highlight markers (manual key moments, mirrors NVIDIA Highlights)

struct HighlightMarker: Codable, Equatable {
    let id: UUID
    let timestamp: Date
    let label: String
    var filePath: String?
}

final class HighlightStore {
    static let shared = HighlightStore()
    private let defaults = UserDefaults.standard
    private let key = "highlightMarkers"
    private(set) var markers: [HighlightMarker] = []

    private init() {
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([HighlightMarker].self, from: data) {
            markers = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(markers) {
            defaults.set(data, forKey: key)
            defaults.synchronize()
        }
    }

    @discardableResult
    func add(label: String) -> HighlightMarker {
        let marker = HighlightMarker(id: UUID(), timestamp: Date(), label: label, filePath: nil)
        markers.append(marker)
        persist()
        return marker
    }

    func setFilePath(_ path: String, for id: UUID) {
        guard let idx = markers.firstIndex(where: { $0.id == id }) else { return }
        markers[idx].filePath = path
        persist()
    }

    func clear() {
        markers.removeAll()
        persist()
    }

    deinit {}
}

// MARK: - Broadcast (RTMP via ffmpeg)

/// Broadcasts a capture recording to an RTMP/RTMPS URL by piping the finished MP4 through the
/// local ffmpeg binary. Mirrors NVIDIA's broadcast module (ingest server + stream key).
final class BroadcastService {
    private var process: Process?
    private(set) var isStreaming = false
    var onStateChange: ((Bool, String?) -> Void)?

    static var ffmpegPath: String? {
        // Search PATH first (works for any install location), then common package-manager prefixes.
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = pathDirs.map { $0 + "/ffmpeg" } + [
            "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { ffmpegPath != nil }

    func start(fileURL: URL, ingestURL: String, streamKey: String, completion: @escaping (Error?) -> Void) {
        guard let ffmpeg = Self.ffmpegPath else {
            completion(ShadowError.message("Broadcast requires ffmpeg (brew install ffmpeg)"))
            return
        }
        guard !ingestURL.isEmpty else {
            completion(ShadowError.message("Ingest server is empty"))
            return
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            completion(ShadowError.message("Recording file not found"))
            return
        }
        let target = streamKey.isEmpty ? ingestURL : ingestURL.hasSuffix("/") ? ingestURL + streamKey : ingestURL + "/" + streamKey
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-re", "-i", fileURL.path, "-c", "copy", "-f", "flv", target]
        let pipe = Pipe()
        p.standardError = pipe
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                self?.process = nil
                self?.isStreaming = false
                self?.onStateChange?(false, proc.terminationStatus == 0 ? nil : "Broadcast ended (ffmpeg exit \(proc.terminationStatus))")
            }
        }
        do {
            try p.run()
            self.process = p
            isStreaming = true
            onStateChange?(true, nil)
            completion(nil)
        } catch {
            completion(error)
        }
    }

    func stop() {
        process?.terminate()
        process = nil
        isStreaming = false
        onStateChange?(false, nil)
    }
}

// MARK: - Webcam overlay (AVCaptureSession → camera preview frames + picture-in-picture overlay)

/// Captures the default camera and exposes frames for the on-screen webcam preview / PIP compositing.
final class WebcamCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "com.shadowplay.macos.webcam")
    private(set) var isRunning = false
    var onFrame: ((CVPixelBuffer) -> Void)?

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .externalUnknown], mediaType: .video, position: .unspecified).devices
    }

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    static func requestPermission(_ completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    func start(deviceID: String? = nil, completion: @escaping (Error?) -> Void) {
        guard !isRunning else { completion(nil); return }
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        let proceed: () -> Void = { [weak self] in
            guard let self else { return }
            let device = deviceID.flatMap { id in Self.devices().first { $0.uniqueID == id } }
                ?? Self.devices().first(where: { $0.deviceType == .builtInWideAngleCamera })
                ?? AVCaptureDevice.default(for: .video)
            guard let device else {
                completion(ShadowError.message("No camera available"))
                return
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                self.session.beginConfiguration()
                if self.session.canSetSessionPreset(.medium) { self.session.sessionPreset = .medium }
                for old in self.session.inputs { self.session.removeInput(old) }
                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    completion(ShadowError.message("Cannot add camera input"))
                    return
                }
                self.session.addInput(input)
                self.output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
                self.output.alwaysDiscardsLateVideoFrames = true
                self.output.setSampleBufferDelegate(self, queue: self.queue)
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                self.session.commitConfiguration()
                self.session.startRunning()
                self.isRunning = true
                completion(nil)
            } catch {
                completion(error)
            }
        }
        if auth == .authorized {
            proceed()
        } else if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { proceed() } else { completion(ShadowError.message("Camera access denied")) }
                }
            }
        } else {
            completion(ShadowError.message("Camera access denied (enable in System Settings or use OBS Virtual Camera)"))
        }
    }

    func stop() {
        guard isRunning else { return }
        session.stopRunning()
        isRunning = false
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(pixelBuffer)
    }
}

/// Picture-in-picture webcam panel: shows the camera feed at one of NVIDIA's positions/sizes.
final class WebcamOverlayController {
    let webcam = WebcamCapture()
    private var window: NSPanel?
    private var imageView: NSImageView?
    /// Optional tap for PIP compositing: receives every camera frame.
    var onFrame: ((CVPixelBuffer) -> Void)?

    /// Size presets from NVIDIA's webcam settings (Small / Medium / Large).
    enum Size: String, CaseIterable {
        case small, medium, large
        var title: String { rawValue.capitalized }
        var width: CGFloat {
            switch self { case .small: return 200; case .medium: return 300; case .large: return 420 }
        }
    }

    enum Position: String, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var title: String {
            switch self {
            case .topLeft: return "Upper left"
            case .topRight: return "Upper right"
            case .bottomLeft: return "Lower left"
            case .bottomRight: return "Lower right"
            }
        }
    }

    /// Box width as a fraction of capture width (small/medium/large).
    static func widthFraction(for size: Size) -> CGFloat {
        switch size {
        case .small: return 0.18
        case .medium: return 0.25
        case .large: return 0.35
        }
    }

    /// Normalized top-left origin for the PIP box inside the capture frame.
    static func normalizedOrigin(for position: Position, widthFraction: CGFloat) -> CGPoint {
        let margin: CGFloat = 0.03
        let h = widthFraction * 9 / 16
        switch position {
        case .topLeft: return CGPoint(x: margin, y: margin)
        case .topRight: return CGPoint(x: 1 - widthFraction - margin, y: margin)
        case .bottomLeft: return CGPoint(x: margin, y: 1 - h - margin)
        case .bottomRight: return CGPoint(x: 1 - widthFraction - margin, y: 1 - h - margin)
        }
    }

    func start(size: Size, position: Position) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let w = size.width
        let h = size.width * 9 / 16
        let vf = screen.visibleFrame
        let inset: CGFloat = 24
        let x: CGFloat
        let y: CGFloat
        switch position {
        case .topLeft: x = vf.minX + inset; y = vf.maxY - h - inset
        case .topRight: x = vf.maxX - w - inset; y = vf.maxY - h - inset
        case .bottomLeft: x = vf.minX + inset; y = vf.minY + inset
        case .bottomRight: x = vf.maxX - w - inset; y = vf.minY + inset
        }
        let panel: NSPanel
        let view: NSImageView
        if let existing = window, let existingView = imageView {
            panel = existing; view = existingView
        } else {
            panel = NSPanel(contentRect: NSRect(x: x, y: y, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .black
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            view = NSImageView(frame: NSRect(x: 0, y: 0, width: w, height: h))
            view.imageScaling = .scaleAxesIndependently
            view.wantsLayer = true
            view.layer?.cornerRadius = 8
            view.layer?.masksToBounds = true
            panel.contentView = view
            window = panel
            imageView = view
        }
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        panel.orderFrontRegardless()
        webcam.onFrame = { [weak self, weak view] pb in
            let image = NSImage(cgImage: pb.toCGImage(), size: NSSize(width: w, height: h))
            DispatchQueue.main.async { view?.image = image }
            self?.onFrame?(pb)
        }
        webcam.start { _ in }
    }

    func stop() {
        webcam.stop()
        webcam.onFrame = nil
        window?.orderOut(nil)
    }

    var isActive: Bool { webcam.isRunning }
}

private extension CVPixelBuffer {
    func toCGImage() -> CGImage {
        let ci = CIImage(cvPixelBuffer: self)
        let ctx = CIContext()
        return ctx.createCGImage(ci, from: ci.extent)!
    }
}

// MARK: - Window/display capture selection

/// Sources the capture can bind to. Mirrors NVIDIA's desktop capture / game capture (WGC PID capture).
enum CaptureSource: Equatable {
    case display(CGDirectDisplayID)
    case app(pid_t, String)

    var title: String {
        switch self {
        case .display(let id): return "Display \(id)"
        case .app(_, let name): return name
        }
    }
}

// MARK: - Audio sample conversion + mixing (system audio + microphone → recorder tracks)

/// Converts arbitrary PCM CMSampleBuffers (system audio is Float32 48k stereo; microphone is the
/// device's native format) to a common Float32 48 kHz stereo format using AVAudioConverter, so the
/// recorder can mix them or write separate audio tracks.
final class AudioSampleConverter {
    private let format: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    init(sampleRate: Double = 48000, channels: UInt32 = 2) {
        self.format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false)!
    }

    /// Returns stereo Float32 channel arrays, or empty on failure.
    func convert(_ sampleBuffer: CMSampleBuffer) -> (left: [Float], right: [Float]) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return ([], []) }
        let asbd = asbdPtr.pointee
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { return ([], []) }
        guard let inputFormat = AVAudioFormat(streamDescription: asbdPtr) else { return ([], []) }

        if sourceFormat != inputFormat || converter == nil {
            converter = AVAudioConverter(from: inputFormat, to: format)
            sourceFormat = inputFormat
        }
        guard let converter else { return ([], []) }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount)) else { return ([], []) }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frameCount), into: pcm.mutableAudioBufferList)
        guard copyStatus == noErr else { return ([], []) }

        let ratio = format.sampleRate / inputFormat.sampleRate
        let outputFrames = AVAudioFrameCount(Double(frameCount) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outputFrames) else { return ([], []) }

        var err: NSError?
        var blockUsed = false
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            if !blockUsed {
                blockUsed = true
                outStatus.pointee = .haveData
                return pcm
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        // `.inputRanDry` is the normal success status for a one-shot conversion (all input consumed).
        guard status != .error, status != .endOfStream, out.frameLength > 0, let channels = out.floatChannelData else { return ([], []) }
        let count = Int(out.frameLength)
        let channelCount = Int(format.channelCount)
        let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
        let right = channelCount > 1 ? Array(UnsafeBufferPointer(start: channels[1], count: count)) : left
        return (left, right)
    }
}

/// Mixes 48 kHz stereo Float32 sources and emits CMSampleBuffers for AVAssetWriter audio inputs.
/// Supports one mixed track (NVIDIA "One track") or separate system + mic tracks ("Two tracks").
final class AudioMixerOutput {
    let queue: DispatchQueue
    let format: AVAudioFormat
    private var systemConverter = AudioSampleConverter()
    private var micConverter = AudioSampleConverter()
    private var pendingSystem: [(Float, Float)] = []
    private var pendingMic: [(Float, Float)] = []
    private var lastPTS: CMTime = .invalid
    private var systemVolume: Float = 1
    private var micVolume: Float = 1

    /// One-track mode: mixed stereo frames + start timestamp.
    var onMixed: ((CMTime, [Float], [Float]) -> Void)?
    /// Two-track mode: raw per-source frames.
    var onSystem: ((CMTime, [Float], [Float]) -> Void)?
    var onMic: ((CMTime, [Float], [Float]) -> Void)?

    init(queue: DispatchQueue, sampleRate: Double = 48000) {
        self.queue = queue
        self.format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
    }

    func setVolumes(system: Float, mic: Float) {
        queue.sync { systemVolume = system; micVolume = mic }
    }

    func reset() {
        queue.sync {
            pendingSystem.removeAll(); pendingMic.removeAll()
            lastPTS = .invalid
        }
    }

    func ingestSystem(_ sb: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let (l, r) = systemConverter.convert(sb)
        ingest(left: l, right: r, pts: pts, mic: false)
    }

    func ingestMic(_ sb: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let (l, r) = micConverter.convert(sb)
        ingest(left: l, right: r, pts: pts, mic: true)
    }

    private func ingest(left: [Float], right: [Float], pts: CMTime, mic: Bool) {
        guard !left.isEmpty else { return }
        queue.sync {
            if mic {
                for i in 0..<left.count { pendingMic.append((left[i] * micVolume, right[i] * micVolume)) }
            } else {
                for i in 0..<left.count { pendingSystem.append((left[i] * systemVolume, right[i] * systemVolume)) }
            }
            drain(pts: pts)
        }
        if mic {
            onMic?(pts, left, right)
        } else {
            onSystem?(pts, left, right)
        }
    }

    private func drain(pts: CMTime) {
        let chunk = 1024
        let total = max(pendingSystem.count, pendingMic.count)
        var consumed = 0
        while total - consumed >= chunk {
            var l = [Float](repeating: 0, count: chunk)
            var r = [Float](repeating: 0, count: chunk)
            for i in 0..<chunk {
                let idx = consumed + i
                let s = idx < pendingSystem.count ? pendingSystem[idx] : (0, 0)
                let m = idx < pendingMic.count ? pendingMic[idx] : (0, 0)
                l[i] = s.0 + m.0
                r[i] = s.1 + m.1
            }
            let t = lastPTS.isValid ? lastPTS : (pts.isValid ? pts : .zero)
            onMixed?(t, l, r)
            let dt = CMTime(value: CMTimeValue(chunk), timescale: CMTimeScale(format.sampleRate))
            lastPTS = CMTimeAdd(t, dt)
            consumed += chunk
        }
        if consumed > 0 {
            pendingSystem.removeFirst(min(consumed, pendingSystem.count))
            pendingMic.removeFirst(min(consumed, pendingMic.count))
        }
    }
}

/// Wraps deinterleaved Float32 stereo frames into a CMSampleBuffer suitable for AVAssetWriterInput audio append.
func makeAudioSampleBuffer(left: [Float], right: [Float], at pts: CMTime, sampleRate: Double = 48000) -> CMSampleBuffer? {
    let frames = left.count
    guard frames > 0, right.count >= frames else { return nil }
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
    pcm.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames {
        pcm.floatChannelData![0][i] = left[i]
        pcm.floatChannelData![1][i] = right[i]
    }
    var fmt: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr,
          let fmt else { return nil }
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil, formatDescription: fmt, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
          let sample else { return nil }
    let status = CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList)
    return status == noErr ? sample : nil
}
