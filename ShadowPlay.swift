// ShadowPlay for macOS — menu-bar instant-replay / record / screenshot app.
// Modeled on the NVIDIA App 11.0.9.603 ShadowPlay feature surface.
// Capture: ScreenCaptureKit -> segmented AVAssetWriter ring buffer -> AVMutableComposition passthrough export.

import AppKit
import AVFoundation
import CoreImage
import Carbon.HIToolbox
import CoreMedia
import ScreenCaptureKit
import VideoToolbox
import UniformTypeIdentifiers

// MARK: - Constants & helpers

let kBufferKey = "bufferSeconds"
let kShowIndicatorKey = "showIndicator"
let kReplayEnabledKey = "instantReplayEnabled"
let kOutputDirKey = "outputDir"
let kKeybindsKey = "keybinds"
let kSegmentSeconds: Double = 3.0

// NVIDIA Overlay (OSC) visual tokens recovered from NvApp/osc/styles.718f5dcc7a2febe1.css
let nvGreen = NSColor(srgbRed: 0x76 / 255.0, green: 0xB9 / 255.0, blue: 0.0, alpha: 1)      // --accent-500: #76b900
let nvWarn = NSColor(srgbRed: 0xFF / 255.0, green: 0xB4 / 255.0, blue: 0x3E / 255.0, alpha: 1) // --warn-500: #ffb43e
let nvError = NSColor(srgbRed: 0xE0 / 255.0, green: 0x28 / 255.0, blue: 0x28 / 255.0, alpha: 1) // --warn-100: #e02828
let nvNotifierBG = NSColor(calibratedWhite: 0, alpha: 0.85)                                // --osc-notifier-bg-color
let nvPanelBG = NSColor(srgbRed: 0x39 / 255.0, green: 0x39 / 255.0, blue: 0x39 / 255.0, alpha: 1) // --nv-app-bar-default-bg-color / --hud-window-bg-color
let nvTextPrimary = NSColor(calibratedWhite: 1, alpha: 0.9)                                // --osc-notifier-text-color
let nvTextSecondary = NSColor(calibratedWhite: 1, alpha: 0.6)                              // --main-menu-item-subtitle-carousal-color

/// Loads an official NVIDIA Overlay glyph copied from NvApp/osc <symbol> icons (Icons/*.svg).
func nvIcon(_ name: String, size: CGFloat) -> NSImage? {
    for sub in ["Icons/png", "Icons"] {
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: sub),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: size, height: size)
            return image
        }
    }
    // Development fallback: look for an Icons/png directory beside the executable's project root
    // (never a hard-coded user path, so a copied/shared build still runs).
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    for base in [exe.deletingLastPathComponent(), exe.deletingLastPathComponent().deletingLastPathComponent(),
                 exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()] {
        let candidate = base.appendingPathComponent("Icons/png/\(name).png")
        if let image = NSImage(contentsOf: candidate) {
            image.size = NSSize(width: size, height: size)
            return image
        }
    }
    return nil
}

enum ShadowError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

func outputRoot() -> URL {
    if let s = UserDefaults.standard.string(forKey: kOutputDirKey) {
        return URL(fileURLWithPath: s)
    }
    return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShadowPlay", isDirectory: true)
}

func stamp(_ date: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return f.string(from: date)
}

func clockLabel(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}


/// True when any attached display advertises EDR/HDR capability (SDR Hackintosh panels return false;
/// NVIDIA/AMD setups with HDR monitors still get HDR when the GPU/encoder supports it).
func displaySupportsHDR() -> Bool {
    for screen in NSScreen.screens {
        if screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 { return true }
        if #available(macOS 14.0, *), screen.maximumExtendedDynamicRangeColorComponentValue > 1.0 { return true }
    }
    return false
}

// MARK: - Recorder (circular segment buffer)

struct Segment {
    let index: Int
    let url: URL
    let start: CMTime
    let end: CMTime
}

final class Recorder: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "com.shadowplay.macos.capture")
    private let exportQueue = DispatchQueue(label: "com.shadowplay.macos.export")
    private let tempDir: URL

    // Encoder configuration, applied when the next segment writer starts.
    private(set) var fps: Int
    private var codec: CaptureCodec = .h264
    private var manualBitrate: Int?
    private var quality: VideoQualityPreset = .high
    private var hdr = false
    private var audioMode: AudioMode = .system
    private var audioTracks: AudioTracksMode = .single
    private var systemVolume: Float = 1
    private var micVolume: Float = 1

    // Module state.
    private let mixer: AudioMixerOutput
    private let systemLevel = AudioLevelTracker()
    private let micLevel = AudioLevelTracker()
    private let systemConverter = AudioSampleConverter()
    private let micConverter = AudioSampleConverter()
    private var micInput: AVAssetWriterInput?
    private var webcamFrame: CVPixelBuffer?
    private var webcamSize = CGSize.zero
    private var webcamPosition = CGPoint.zero   // normalized top-left origin in output pixels

    // All mutable state below is confined to `queue`.
    private var width = 1920
    private var height = 1080
    private var bufferSeconds: Double
    private var writer: AVAssetWriter?
    private var vInput: AVAssetWriterInput?
    private var aInput: AVAssetWriterInput?
    private var segStart: CMTime = .invalid
    private var segIndex = 0
    private var activeIndex = -1
    private var activeURL: URL?
    private var lastPTS: CMTime = .invalid
    private var manualStartPTS: CMTime?
    private var pendingFinishes = 0
    private var flushWaiters: [() -> Void] = []
    private var exporting = 0
    private var completed: [Segment] = []
    private var loggedNotReady = false

    init(fps: Int = 60, bufferSeconds: Double = 300) {
        self.fps = fps
        self.bufferSeconds = bufferSeconds
        // Mixer runs on its own serial queue: recorder sample callbacks already run on `queue`,
        // and the mixer's queue.sync + callbacks must not re-enter it.
        self.mixer = AudioMixerOutput(queue: DispatchQueue(label: "com.shadowplay.macos.audio-mixer"))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shadowplay-segments", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.tempDir = root
        super.init()
        mixer.onMixed = { [weak self] pts, left, right in
            self?.queue.async { self?.appendMixedAudio(pts: pts, left, right) }
        }
        mixer.onSystem = { [weak self] pts, left, right in
            self?.queue.async { self?.appendSystemTrack(pts, left, right) }
        }
        mixer.onMic = { [weak self] pts, left, right in
            self?.queue.async { self?.appendMicTrack(pts, left, right) }
        }
    }

    func configure(width: Int, height: Int, fps: Int? = nil, codec: CaptureCodec? = nil, quality: VideoQualityPreset? = nil,
                   bitrateMbps: Int? = nil, hdr: Bool? = nil, audioMode: AudioMode? = nil, audioTracks: AudioTracksMode? = nil,
                   systemVolume: Double? = nil, micVolume: Double? = nil) {
        queue.sync {
            self.width = max(2, width)
            self.height = max(2, height)
            if let fps { self.fps = max(1, fps) }
            if let codec { self.codec = codec }
            if let quality { self.quality = quality }
            if let bitrateMbps { self.manualBitrate = bitrateMbps * 1_000_000 }
            if let hdr { self.hdr = hdr }
            if let audioMode { self.audioMode = audioMode }
            if let audioTracks { self.audioTracks = audioTracks }
            if let systemVolume { self.systemVolume = Float(systemVolume) }
            if let micVolume { self.micVolume = Float(micVolume) }
        }
        mixer.setVolumes(system: systemVolume.map { Float($0) } ?? systemVolumeValue(), mic: micVolume.map { Float($0) } ?? micVolumeValue())
    }

    private func systemVolumeValue() -> Float { queue.sync { systemVolume } }
    private func micVolumeValue() -> Float { queue.sync { micVolume } }

    /// Audio peak/rms levels for the overlay HUD meters.
    func audioLevels() -> (system: Float, mic: Float) {
        queue.sync { (systemLevel.rms, micLevel.rms) }
    }

    /// Webcam frame for PIP compositing: caller supplies a frame, the normalized origin (top-left 0..1)
    /// and the box width as a fraction of output width (16:9 box, height derived).
    func setWebcamFrame(_ pb: CVPixelBuffer?, originNormalized: CGPoint, widthFraction: CGFloat) {
        queue.async {
            self.webcamFrame = pb
            self.webcamPosition = originNormalized
            self.webcamSize = CGSize(width: widthFraction, height: widthFraction)
        }
    }

    var bufferLength: Double { queue.sync { bufferSeconds } }
    var segmentDir: URL { tempDir }

    func waitReadyForTest() {
        while true {
            let ready = queue.sync { (writer == nil || vInput?.isReadyForMoreMediaData == true) && (aInput == nil || aInput?.isReadyForMoreMediaData == true) }
            if ready { return }
            usleep(1000)
        }
    }

    func setBuffer(seconds: Double) {
        queue.async {
            self.bufferSeconds = seconds
            self.prune()
        }
    }

    // Called by SCStream on `queue` (sampleHandlerQueue).
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        ingest(sampleBuffer, type: type)
    }

    func ingest(_ sb: CMSampleBuffer, type: SCStreamOutputType) {
        switch type {
        case .screen: ingestVideo(sb)
        case .audio: ingestSystemAudio(sb)
        default:
            if #available(macOS 15.0, *), type == .microphone { ingestMicrophoneAudio(sb) }
        }
    }

    /// System audio enters the mixer (volume applied); mic audio enters separately so the mixer can
    /// either sum both into one track or emit two tracks.
    private func ingestSystemAudio(_ sb: CMSampleBuffer) {
        systemLevel.ingest(sb)
        guard audioMode.capturesSystem else { return }
        if audioTracks == .single {
            mixer.ingestSystem(sb)
        } else {
            let (l, r) = systemConverter.convert(sb)
            appendSystemTrack(CMSampleBufferGetPresentationTimeStamp(sb), l, r)
        }
    }

    private func ingestMicrophoneAudio(_ sb: CMSampleBuffer) {
        micLevel.ingest(sb)
        guard audioMode.capturesMic else { return }
        if audioTracks == .single {
            mixer.ingestMic(sb)
        } else {
            let (l, r) = micConverter.convert(sb)
            appendMicTrack(CMSampleBufferGetPresentationTimeStamp(sb), l, r)
        }
    }

    private func appendMixedAudio(pts: CMTime, _ left: [Float], _ right: [Float]) {
        guard writer != nil, let a = aInput, a.isReadyForMoreMediaData else { return }
        let at = pts.isValid ? pts : (lastPTS.isValid ? lastPTS : .zero)
        guard let sb = makeAudioSampleBuffer(left: left, right: right, at: at) else { return }
        _ = a.append(sb)
    }

    private func appendSystemTrack(_ pts: CMTime, _ left: [Float], _ right: [Float]) {
        guard writer != nil, let a = aInput, a.isReadyForMoreMediaData else { return }
        guard let sb = makeAudioSampleBuffer(left: left.map { $0 * systemVolume },
                                             right: right.map { $0 * systemVolume }, at: pts) else { return }
        _ = a.append(sb)
    }

    private func appendMicTrack(_ pts: CMTime, _ left: [Float], _ right: [Float]) {
        guard writer != nil, let m = micInput, m.isReadyForMoreMediaData else { return }
        guard let sb = makeAudioSampleBuffer(left: left.map { $0 * micVolume },
                                             right: right.map { $0 * micVolume }, at: pts) else { return }
        _ = m.append(sb)
    }

    private func ingestVideo(_ sb: CMSampleBuffer) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sb) else { return }
        // Real ScreenCaptureKit frames carry a frame status; skip blank/started/suspended, keep complete and idle.
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[String: Any]],
           let raw = atts.first?[SCStreamFrameInfo.status.rawValue] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete, status != .idle {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        guard pts.isValid else { return }
        lastPTS = pts
        if writer != nil, segStart.isValid, CMTimeGetSeconds(CMTimeSubtract(pts, segStart)) >= kSegmentSeconds {
            rotate(endPTS: pts)
        }
        if writer == nil { startWriter(at: pts) }
        guard let v = vInput, writer != nil else { return }
        if !v.isReadyForMoreMediaData {
            // Encoder startup can take a few ms; spin briefly so a segment's first (key)frame isn't lost.
            var spins = 0
            while !v.isReadyForMoreMediaData && spins < 50 {
                usleep(1000)
                spins += 1
            }
        }
        guard v.isReadyForMoreMediaData else {
            if !loggedNotReady { loggedNotReady = true; NSLog("ShadowPlay: video input not ready") }
            return
        }
        if let webcam = webcamFrame, let composited = composeWebcam(webcam, onto: imageBuffer) {
            if !v.append(composited) { NSLog("ShadowPlay: video append failed: %@", String(describing: writer?.error)) }
        } else if !v.append(sb) {
            NSLog("ShadowPlay: video append failed: %@", String(describing: writer?.error))
        }
    }

    /// Composites the webcam frame into a corner of the screen frame (NVIDIA webcam overlay) and wraps
    /// the result in a CMSampleBuffer. Timestamps come from the screen frame's presentation time.
    private func composeWebcam(_ webcam: CVPixelBuffer, onto screen: CVPixelBuffer) -> CMSampleBuffer? {
        let boxW = max(2, Int((CGFloat(width) * webcamSize.width).rounded()))
        let boxH = max(2, Int((CGFloat(boxW) * 9 / 16).rounded()))
        let originX = Int((CGFloat(width) * webcamPosition.x).rounded())
        let originY = Int((CGFloat(height) * webcamPosition.y).rounded())

        guard let background = CIImage(cvPixelBuffer: screen).copy() as? CIImage,
              let foreground = CIImage(cvPixelBuffer: webcam).copy() as? CIImage else { return nil }
        let scaled = foreground.transformed(by: CGAffineTransform(scaleX: CGFloat(boxW) / foreground.extent.width,
                                                                  y: CGFloat(boxH) / foreground.extent.height))
        let origin = CGPoint(x: originX, y: height - originY - boxH)
        let positioned = scaled.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
        let composited = positioned.composited(over: background)
        let ctx = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
        let extent = CGRect(x: 0, y: 0, width: width, height: height)

        var out: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &out) == kCVReturnSuccess,
              let out else { return nil }
        ctx.render(composited, to: out, bounds: extent, colorSpace: CGColorSpaceCreateDeviceRGB())
        return makeImageSampleBuffer(out, pts: lastPTS)
    }

    private func ingestAudio(_ sb: CMSampleBuffer) {
        ingestSystemAudio(sb)
    }

    private func startWriter(at pts: CMTime) {
        let idx = segIndex
        segIndex += 1
        let url = tempDir.appendingPathComponent(String(format: "seg-%06d.mp4", idx))
        let autoBitrate = self.quality == .custom
            ? (manualBitrate ?? 50_000_000)
            : max(4_000_000, min(100_000_000, Int(Double(width * height) * Double(fps) * self.quality.bitsPerPixel)))
        let bitRate = max(1_000_000, autoBitrate)

        // Codec availability: probe VideoToolbox at runtime; AMD Hackintosh may lack HEVC,
        // AV1 has no AVAssetWriter encoder on macOS. Fall back to the best available codec.
        let activeCodec: CaptureCodec = CaptureCodec.effective(codec)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
        ]
        switch activeCodec {
        case .h264:
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        case .hevc:
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel
            compression[AVVideoMaxKeyFrameIntervalDurationKey] = 2.0
        case .av1:
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel
        }

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: activeCodec.avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // HDR: tag output with HDR10/HLG color properties so players treat it as HDR. HEVC required.
        // Only tag when HEVC is actually being used (codec fallback above covers AMD GPUs without HEVC).
        if hdr && activeCodec == .hevc {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]

        do {
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            v.expectsMediaDataInRealTime = true
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            a.expectsMediaDataInRealTime = true

            // One-track: single mixed audio input. Two-track: system + microphone tracks.
            let wantsTwo = audioTracks == .separate && audioMode.capturesMic
            guard w.canAdd(v), w.canAdd(a) else {
                NSLog("ShadowPlay: writer cannot add inputs")
                return
            }
            w.add(v)
            w.add(a)

            var mic: AVAssetWriterInput?
            if wantsTwo {
                let m = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                m.expectsMediaDataInRealTime = true
                if w.canAdd(m) { w.add(m); mic = m }
            }

            guard w.startWriting() else {
                NSLog("ShadowPlay: startWriting failed: %@", String(describing: w.error))
                return
            }
            w.startSession(atSourceTime: pts)
            writer = w
            vInput = v
            aInput = a
            micInput = mic
            segStart = pts
            activeIndex = idx
            activeURL = url
        } catch {
            NSLog("ShadowPlay: writer creation failed: %@", String(describing: error))
        }
    }

    private func rotate(endPTS: CMTime) {
        guard let w = writer, let v = vInput, let a = aInput, let url = activeURL else { return }
        let start = segStart
        let idx = activeIndex
        let mic = micInput
        writer = nil; vInput = nil; aInput = nil; micInput = nil; activeURL = nil; segStart = .invalid
        v.markAsFinished()
        a.markAsFinished()
        mic?.markAsFinished()
        pendingFinishes += 1
        w.finishWriting { [weak self] in
            guard let self else { return }
            let ok = w.status == .completed
            self.queue.async {
                if ok {
                    self.completed.append(Segment(index: idx, url: url, start: start, end: endPTS))
                    self.completed.sort { $0.index < $1.index }
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
                self.pendingFinishes -= 1
                self.prune()
                if self.pendingFinishes == 0 { self.fireWaiters() }
            }
        }
    }

    /// Close the active segment without waiting for the next frame (flush / stream stop).
    private func finishActiveSegment() {
        guard writer != nil else { return }
        let end: CMTime
        if lastPTS.isValid {
            end = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: CMTimeScale(max(1, fps))))
        } else {
            end = segStart
        }
        rotate(endPTS: end)
    }

    private func afterFlush(_ body: @escaping () -> Void) {
        queue.async {
            self.finishActiveSegment()
            if self.pendingFinishes == 0 {
                body()
            } else {
                self.flushWaiters.append(body)
            }
        }
    }

    private func fireWaiters() {
        let waiters = flushWaiters
        flushWaiters = []
        waiters.forEach { $0() }
    }

    func flushForStop() {
        queue.async { self.finishActiveSegment() }
    }

    func debugSnapshot() -> String {
        queue.sync {
            var out = "writer=\(writer != nil) pending=\(pendingFinishes) lastPTS=\(CMTimeGetSeconds(lastPTS)) activeIdx=\(activeIndex)\n"
            for s in completed {
                let size = (try? FileManager.default.attributesOfItem(atPath: s.url.path)[.size] as? Int) ?? 0
                out += "  seg \(s.index) \(s.url.lastPathComponent) start=\(CMTimeGetSeconds(s.start)) end=\(CMTimeGetSeconds(s.end)) bytes=\(size)\n"
            }
            return out
        }
    }

    private func prune() {
        guard exporting == 0, lastPTS.isValid else { return }
        var cutoff = CMTimeSubtract(lastPTS, CMTime(seconds: bufferSeconds + 8, preferredTimescale: 600))
        if let ms = manualStartPTS {
            cutoff = CMTimeMinimum(cutoff, CMTimeSubtract(ms, CMTime(seconds: 2, preferredTimescale: 600)))
        }
        while completed.count > 1, let first = completed.first, CMTimeCompare(first.end, cutoff) < 0 {
            completed.removeFirst()
            try? FileManager.default.removeItem(at: first.url)
        }
    }

    // MARK: Public operations

    func beginManual() -> Bool {
        queue.sync {
            guard lastPTS.isValid else { return false }
            manualStartPTS = lastPTS
            return true
        }
    }

    func saveReplay(completion: @escaping (Result<URL, Error>) -> Void) {
        afterFlush {
            guard let first = self.completed.first, let last = self.completed.last else {
                completion(.failure(ShadowError.message("Nothing recorded yet")))
                return
            }
            let window = CMTime(seconds: self.bufferSeconds, preferredTimescale: 600)
            let range = CMTimeRange(start: CMTimeMaximum(first.start, CMTimeSubtract(last.end, window)), end: last.end)
            self.exporting += 1
            self.runExport(range: range, prefix: "InstantReplay") { result in
                self.queue.async { self.exporting -= 1; self.prune() }
                completion(result)
            }
        }
    }

    func endManual(completion: @escaping (Result<URL, Error>) -> Void) {
        afterFlush {
            guard let first = self.completed.first, let last = self.completed.last else {
                self.manualStartPTS = nil
                completion(.failure(ShadowError.message("Nothing recorded yet")))
                return
            }
            let start = self.manualStartPTS ?? first.start
            self.manualStartPTS = nil
            let range = CMTimeRange(start: CMTimeMaximum(start, first.start), end: last.end)
            self.exporting += 1
            self.runExport(range: range, prefix: "Recording") { result in
                self.queue.async { self.exporting -= 1; self.prune() }
                completion(result)
            }
        }
    }

    /// Snapshot of completed segments must be taken on `queue` (callers run inside afterFlush body).
    private func runExport(range: CMTimeRange, prefix: String, completion: @escaping (Result<URL, Error>) -> Void) {
        let segs = completed
        let dir = outputRoot()
        let url = dir.appendingPathComponent("\(prefix)-\(stamp()).mp4")
        Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let comp = AVMutableComposition()
                let vDst = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                var aDsts: [AVMutableCompositionTrack] = []
                var vCursor = CMTime.zero
                var aCursors: [CMTime] = []
                let rangeEnd = CMTimeRangeGetEnd(range)
                for seg in segs {
                    // AVAssetWriter normalizes each segment to start at 0; convert the absolute window to segment-local time.
                    let localStart = CMTimeSubtract(range.start, seg.start)
                    let localEnd = CMTimeSubtract(rangeEnd, seg.start)
                    let asset = AVURLAsset(url: seg.url)
                    let vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                    let aTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                    for t in vTracks {
                        let tr = (try? await t.load(.timeRange)) ?? .zero
                        let s = CMTimeMaximum(localStart, tr.start)
                        let e = CMTimeMinimum(localEnd, CMTimeRangeGetEnd(tr))
                        guard CMTimeCompare(e, s) > 0, let vDst else { continue }
                        let d = CMTimeSubtract(e, s)
                        try vDst.insertTimeRange(CMTimeRange(start: s, duration: d), of: t, at: vCursor)
                        vCursor = CMTimeAdd(vCursor, d)
                    }
                    // Copy each source audio track into its own composition track (one mixed track, or
                    // system + microphone as two tracks when "Two tracks" is selected).
                    for (idx, t) in aTracks.enumerated() {
                        while aDsts.count <= idx {
                            if let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                                aDsts.append(dst)
                                aCursors.append(.zero)
                            } else { break }
                        }
                        guard idx < aDsts.count else { continue }
                        let tr = (try? await t.load(.timeRange)) ?? .zero
                        let s = CMTimeMaximum(localStart, tr.start)
                        let e = CMTimeMinimum(localEnd, CMTimeRangeGetEnd(tr))
                        guard CMTimeCompare(e, s) > 0 else { continue }
                        let d = CMTimeSubtract(e, s)
                        try aDsts[idx].insertTimeRange(CMTimeRange(start: s, duration: d), of: t, at: aCursors[idx])
                        aCursors[idx] = CMTimeAdd(aCursors[idx], d)
                    }
                }
                guard CMTimeCompare(vCursor, .zero) > 0 else { throw ShadowError.message("Nothing recorded in range") }
                guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
                    throw ShadowError.message("Cannot create exporter")
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                if #available(macOS 15.0, *) {
                    try await session.export(to: url, as: .mp4)
                } else {
                    session.outputURL = url
                    session.outputFileType = .mp4
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        session.exportAsynchronously { cont.resume() }
                    }
                    if session.status != .completed {
                        throw session.error ?? ShadowError.message("Export failed")
                    }
                }
                completion(.success(url))
            } catch {
                completion(.failure(error))
            }
        }
    }
}

// MARK: - Capture service (ScreenCaptureKit)

final class CaptureService: NSObject, SCStreamDelegate {
    let recorder: Recorder
    private(set) var stream: SCStream?
    private(set) var filter: SCContentFilter?
    private(set) var config: SCStreamConfiguration?
    private var starting = false
    var onStop: ((Error?) -> Void)?
    private(set) var activeDisplayID: CGDirectDisplayID?
    private(set) var activeAppPID: pid_t?
    private(set) var microphoneAvailable = false
    private(set) var hdrActive = false
    private(set) var activeCodec: CaptureCodec = .h264

    init(recorder: Recorder) {
        self.recorder = recorder
        super.init()
    }

    var isRunning: Bool { stream != nil }

    /// Resolves the configured display + content filter. `app` mode captures only the chosen
    /// application's windows (NVIDIA game capture); `display` mode captures the whole display.
    private func makeFilter(content: SCShareableContent, settings: ShadowPlaySettings) throws -> (display: SCDisplay, filter: SCContentFilter, appPID: pid_t?) {
        let wantedDisplay = settings.captureDisplayID
        let display = content.displays.first(where: { $0.displayID == wantedDisplay })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first
        guard let display else { throw ShadowError.message("No display available") }

        let ownWindows = content.windows.filter { $0.owningApplication?.processID == getpid() }

        if settings.captureSourceMode == "app", let pid = settings.captureAppPID,
           let app = content.applications.first(where: { $0.processID == pid }) {
            let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            return (display, filter, pid)
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        return (display, filter, nil)
    }

    func start(completion: @escaping (Error?) -> Void) {
        if stream != nil || starting {
            completion(nil)
            return
        }
        starting = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let settings = ShadowPlaySettings.shared
                let resolved = try self.makeFilter(content: content, settings: settings)
                let display = resolved.display
                let filter = resolved.filter
                let target = settings.targetSize(nativeWidth: display.width, nativeHeight: display.height)
                let fps = settings.fps

                // Audio config: system capture only when the mode includes system sound; microphone
                // added as a second SCStream output when the mode includes mic and permission is granted.
                let wantsSystem = settings.audioMode.capturesSystem
                let wantsMic = settings.audioMode.capturesMic && settings.microphoneEnabled
                if wantsMic && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        AVCaptureDevice.requestAccess(for: .audio) { cont.resume(returning: $0) }
                    }
                }
                let micAllowed = wantsMic && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

                self.recorder.configure(width: target.width, height: target.height, fps: fps,
                                        codec: settings.codec, quality: settings.quality, bitrateMbps: settings.bitrateMbps,
                                        hdr: settings.hdrEnabled, audioMode: settings.audioMode, audioTracks: settings.audioTracksMode,
                                        systemVolume: settings.systemAudioVolume, micVolume: settings.micAudioVolume)

                let cfg = SCStreamConfiguration()
                // HDR: use the system HDR stream preset when enabled (Apple Silicon, macOS 15+).
                // HDR stream preset requires macOS 15+, an HEVC encoder, and an EDR-capable display.
                // Disable HDR gracefully (SDR stream) on SDR Hackintosh setups instead of failing capture.
                let hdrWanted = settings.hdrEnabled && CaptureCodec.hevc.isAvailable && displaySupportsHDR()
                if hdrWanted, #available(macOS 15.0, *) {
                    let hdrCfg = SCStreamConfiguration(preset: .captureHDRStreamCanonicalDisplay)
                    cfg.pixelFormat = hdrCfg.pixelFormat
                    cfg.colorSpaceName = hdrCfg.colorSpaceName
                    cfg.colorMatrix = hdrCfg.colorMatrix
                    cfg.captureDynamicRange = hdrCfg.captureDynamicRange
                } else {
                    cfg.pixelFormat = kCVPixelFormatType_32BGRA
                }
                cfg.width = target.width
                cfg.height = target.height
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
                cfg.queueDepth = 6
                cfg.showsCursor = true
                cfg.capturesAudio = wantsSystem
                cfg.sampleRate = 48000
                cfg.channelCount = 2
                cfg.excludesCurrentProcessAudio = true
                if #available(macOS 14.0, *) { cfg.captureResolution = .best }
                if micAllowed, #available(macOS 15.0, *) {
                    cfg.captureMicrophone = true
                    cfg.microphoneCaptureDeviceID = settings.microphoneDeviceID
                }

                let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
                try stream.addStreamOutput(self.recorder, type: .screen, sampleHandlerQueue: self.recorder.queue)
                if wantsSystem {
                    try stream.addStreamOutput(self.recorder, type: .audio, sampleHandlerQueue: self.recorder.queue)
                }
                if micAllowed, #available(macOS 15.0, *) {
                    try stream.addStreamOutput(self.recorder, type: .microphone, sampleHandlerQueue: self.recorder.queue)
                }
                try await stream.startCapture()
                self.stream = stream
                self.filter = filter
                self.config = cfg
                self.activeDisplayID = display.displayID
                self.activeAppPID = resolved.appPID
                self.microphoneAvailable = micAllowed
                self.hdrActive = hdrWanted
                self.activeCodec = CaptureCodec.effective(settings.codec)
                self.starting = false
                completion(nil)
            } catch {
                self.starting = false
                completion(error)
            }
        }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        filter = nil
        config = nil
        recorder.flushForStop()
        s.stopCapture { _ in }
    }

    func screenshot(completion: @escaping (Result<URL, Error>) -> Void) {
        guard let filter, let config else {
            completion(.failure(ShadowError.message("Capture is not running")))
            return
        }
        let sc = SCStreamConfiguration()
        sc.width = config.width
        sc.height = config.height
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: sc) { image, error in
            guard let image else {
                DispatchQueue.main.async { completion(.failure(error ?? ShadowError.message("Screenshot failed"))) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = outputRoot().appendingPathComponent("Screenshots", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent("Screenshot-\(stamp()).png")
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    DispatchQueue.main.async { completion(.failure(ShadowError.message("PNG encoding failed"))) }
                    return
                }
                do {
                    try data.write(to: url, options: .atomic)
                    DispatchQueue.main.async { completion(.success(url)) }
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            if self.stream === stream {
                self.stream = nil
                self.filter = nil
                self.config = nil
            }
            self.onStop?(error)
        }
    }
}

// MARK: - Overlay (NVIDIA OSC-style notifier banner + status HUD + main menu)

// Geometry/metrics mirror the NVIDIA Overlay web UI (NvOscNotifierComponent / app-main-menu):
//   .notifier-black 300x90, top 105, background rgba(0,0,0,.85), 5px #76b900 left accent,
//   slides in from the right over .25s; icon 48px (70px container), body2 14/20 text.
//   .notifier-open / .notifier-open-rtl carry the slide state.
let kNVNotifierWidth: CGFloat = 300
let kNVNotifierHeight: CGFloat = 90
let kNVNotifierRightOffset: CGFloat = 24
let kNVNotifierTopOffset: CGFloat = 24
let kNVMenuWidth: CGFloat = 320

enum NotifierStyle {
    case highlighted   // icon-highlighted: #76b900  (InstantReplay*, RecordStarted)
    case normal        // icon-normal: rgba(255,255,255,.7)
    case warning       // icon-warning: #ffb43e

    var color: NSColor {
        switch self {
        case .highlighted: return nvGreen
        case .normal: return NSColor(calibratedWhite: 1, alpha: 0.7)
        case .warning: return nvWarn
        }
    }
}

/// Data for one NVIDIA Overlay notification (message + icon + color semantics).
struct NotifierItem {
    let message: String
    let icon: String
    let style: NotifierStyle
    let largeIcon: Bool

    init(_ message: String, icon: String, style: NotifierStyle = .normal, largeIcon: Bool = false) {
        self.message = message
        self.icon = icon
        self.style = style
        self.largeIcon = largeIcon
    }
}

final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Draws the NVIDIA notifier-black card: 5px accent bar, 70x70 icon container, body2 text.
final class NotifierView: NSView {
    var item: NotifierItem? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        // card background: rgba(0,0,0,.85), sharp corners like the NVIDIA OSC notifier.
        nvNotifierBG.setFill()
        NSBezierPath(rect: bounds).fill()

        // 5px left accent bar (#76b900) — `.notifier-open > .notifier-black { border-left-width: 5px }`
        nvGreen.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 5, height: bounds.height)).fill()

        guard let item else { return }
        // icon container: margin 10px 16px, 70x70; icon 48x48 (large 60x60)
        let container = NSRect(x: 16, y: (bounds.height - 70) / 2, width: 70, height: 70)
        let iconSize: CGFloat = item.largeIcon ? 60 : 48
        let iconRect = NSRect(x: container.midX - iconSize / 2,
                              y: container.midY - iconSize / 2,
                              width: iconSize, height: iconSize)
        if let image = nvIcon(item.icon, size: iconSize) {
            tinted(image, color: item.style.color).draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
        } else {
            item.style.color.setFill()
            NSBezierPath(ovalIn: iconRect).fill()
        }

        // text: width calc(100% - 102px), right padding 16, body2 14/20, color rgba(255,255,255,.9)
        let textRect = NSRect(x: container.maxX + 10,
                              y: 0,
                              width: bounds.width - (container.maxX + 10) - 16,
                              height: bounds.height)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.alignment = .left
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: nvTextPrimary,
            .paragraphStyle: style,
        ]
        let text = NSAttributedString(string: item.message, attributes: attrs)
        let size = text.boundingRect(with: NSSize(width: textRect.width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        text.draw(in: NSRect(x: textRect.minX,
                             y: textRect.midY - ceil(size.height) / 2,
                             width: textRect.width,
                             height: ceil(size.height) + 2))
    }

    private func tinted(_ image: NSImage, color: NSColor) -> NSImage {
        let out = NSImage(size: image.size)
        out.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: image.size))
        color.set()
        NSRect(origin: .zero, size: image.size).fill(using: .sourceAtop)
        out.unlockFocus()
        return out
    }
}

/// Queue + slide-in controller for the NVIDIA-style notifications. Mirrors
/// BannerNotificationService (queue, priority order) + NvOscNotifierComponent (open/flip/close).
final class NotifierController {
    let window: OverlayWindow
    let view: NotifierView
    private var queue: [NotifierItem] = []
    private var current: NotifierItem?
    private var hideTimer: Timer?
    private var dismissAt = Date.distantPast
    var onDismiss: (() -> Void)?

    init() {
        view = NotifierView(frame: NSRect(x: 0, y: 0, width: kNVNotifierWidth, height: kNVNotifierHeight))
        window = OverlayWindow(contentRect: NSRect(x: 0, y: 0, width: kNVNotifierWidth, height: kNVNotifierHeight),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.contentView = view
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    /// Show a notification; queue it behind the current one. Notifications stay ~2.5s.
    func show(_ item: NotifierItem, seconds: Double = 2.5) {
        queue.append(item)
        if current == nil { presentNext(seconds: seconds) }
    }

    private func presentNext(seconds: Double) {
        guard !queue.isEmpty else {
            current = nil
            hideTimer?.invalidate()
            hideTimer = nil
            // slide out, then tell the controller the overlay can hide
            slideOut { [weak self] in self?.onDismiss?() }
            return
        }
        let item = queue.removeFirst()
        current = item
        view.item = item
        slideIn()
        dismissAt = Date().addingTimeInterval(seconds)
        hideTimer?.invalidate()
        hideTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let t = self.hideTimer else { return }
            if Date() >= self.dismissAt {
                t.invalidate()
                self.hideTimer = nil
                self.presentNext(seconds: seconds)
            }
        }
        if let hideTimer { RunLoop.main.add(hideTimer, forMode: .common) }
    }

    /// `.notifier-open > .notifier-black`: slide in from right over .25s.
    private func slideIn() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: vf.maxX - kNVNotifierWidth - kNVNotifierRightOffset,
                           y: vf.maxY - kNVNotifierHeight - kNVNotifierTopOffset,
                           width: kNVNotifierWidth, height: kNVNotifierHeight)
        window.setFrame(frame, display: true)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0, 0, 0.2, 1)
            window.animator().alphaValue = 1
        }
    }

    private func slideOut(_ done: @escaping () -> Void) {
        guard window.isVisible else { done(); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.window.orderOut(nil)
            self?.view.item = nil
            done()
        })
    }

    var isBusy: Bool { current != nil || !queue.isEmpty }
}

import AppKit

// MARK: - Overlay canvas (NVIDIA OSC style: 512px panel, dark sidebar, menu rows, settings rotaries)

/// Colours from the NVIDIA Overlay CSS (NvApp/osc/styles.*.css, dark theme).
enum NVColor {
    static let sidebar = NSColor(srgbRed: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255, alpha: 1)      // --sidebar-content-bg-color #191919
    static let panel = NSColor(srgbRed: 0x39 / 255, green: 0x39 / 255, blue: 0x39 / 255, alpha: 1)        // #393939
    static let appBar = NSColor(srgbRed: 0x39 / 255, green: 0x39 / 255, blue: 0x39 / 255, alpha: 1)
    static let input = NSColor(srgbRed: 0x39 / 255, green: 0x39 / 255, blue: 0x39 / 255, alpha: 1)
    static let divider = NSColor(calibratedWhite: 1, alpha: 0.24)                                         // --nv-divider-bg-color
    static let hover = NSColor(calibratedWhite: 1, alpha: 0.08)                                           // --filter-section-hover-bg
    static let active = NSColor(calibratedWhite: 1, alpha: 0.16)
    static let text = NSColor(calibratedWhite: 1, alpha: 0.9)                                             // --hig-ui-text-primary-color
    static let secondary = NSColor(calibratedWhite: 1, alpha: 0.7)                                        // --hig-ui-text-secondary-color
    static let tertiary = NSColor(calibratedWhite: 1, alpha: 0.6)                                         // --hig-ui-text-tertiary-color
    static let iconNormal = NSColor(calibratedWhite: 1, alpha: 0.7)                                       // --nv-igo-item-icon-color
    static let green = NSColor(srgbRed: 0x76 / 255, green: 0xB9 / 255, blue: 0, alpha: 1)                 // --accent-500
    static let warn = NSColor(srgbRed: 0xFF / 255, green: 0xB4 / 255, blue: 0x3E / 255, alpha: 1)         // --warn-500
}

private let kNVGeometryRadius: CGFloat = 4   // --geometry-border-radius-md
private let kNVListRowPaddingX: CGFloat = 16
private let kNVRowHeight: CGFloat = 56

/// One interactive menu row (nv-main-menu-item): 36x36 icon well, 24px glyph, title + subtitle, chevron.
struct NVOverlayRow {
    let icon: String
    let title: String
    var subtitle: String = ""
    var trailing: String = ""
    var enabled: Bool = true
    var isToggle: Bool?
    var onToggle: ((Bool) -> Void)?
    var action: (() -> Void)?
}

/// One rotary control (nv-hig-rotary): label, chevron buttons, centered value text.
struct NVRotaryRow {
    let title: String
    var subtitle: String = ""
    var options: [String] = []
    var selected: Int = 0
    var enabled: Bool = true
    var onChanged: ((Int) -> Void)?

    var value: String { options.isEmpty ? "" : options[min(max(selected, 0), options.count - 1)] }
}

/// Delegate callbacks for the overlay canvas.
protocol NVOverlayCanvasDelegate: AnyObject {
    func overlayRowClicked(_ index: Int, _ row: NVOverlayRow)
    func overlayRotaryChanged(_ index: Int, _ selection: Int)
    func overlayBack()
    func overlayHotkeyCaptureChanged(_ capturing: Bool)
    func overlayKeybindCaptured(_ combo: KeyCombo, for action: HotkeyAction)
    func overlayClose()
}

/// Root overlay view: draws the NVIDIA sidebar layout (header app bar + content pages) and
/// handles hit-testing for menu rows, rotaries, keybind capture and the back button.
final class NVOverlayCanvas: NSView {
    weak var delegate: NVOverlayCanvasDelegate?

    enum Page { case mainMenu, settings, hotkeys, extras, audio, source, webcam, broadcast }
    var page: Page = .mainMenu
    var title: String = ""
    var subtitle: String = ""
    var statusText: String = ""
    var rows: [NVOverlayRow] = []
    var rotaries: [NVRotaryRow] = []
    var hotkeyRows: [(HotkeyAction, String)] = []
    var capturingAction: HotkeyAction?
    var captureHint: String = "Press a key combination…"

    private var rowRects: [NSRect] = []
    private var rotaryRects: [NSRect] = []
    private var rotaryButtonRects: [(NSRect, NSRect)] = []
    private var hotkeyRects: [(NSRect, HotkeyAction)] = []
    private var backRect: NSRect = .zero
    private var closeRect: NSRect = .zero
    private var hoverIndex: Int = -1
    private var trackingArea: NSTrackingArea?

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        var newHover = -1
        for (i, r) in rowRects.enumerated() where r.contains(p) { newHover = i }
        for (i, pair) in hotkeyRects.enumerated() where pair.0.contains(p) { newHover = 1000 + i }
        if newHover != hoverIndex {
            hoverIndex = newHover
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverIndex != -1 { hoverIndex = -1; needsDisplay = true }
    }

    // MARK: Layout

    private func computeLayout() {
        rowRects = []
        rotaryRects = []
        rotaryButtonRects = []
        hotkeyRects = []
        let pad: CGFloat = 16
        let w = bounds.width
        var y = bounds.height - 56 - 16   // below app bar
        if page == .mainMenu {
            y -= 66                        // "General" + status block
            for _ in rows {
                let rect = NSRect(x: 0, y: y - kNVRowHeight, width: w, height: kNVRowHeight)
                rowRects.append(rect)
                y -= kNVRowHeight
            }
        } else if page != .hotkeys {
            // header block (title + subtitle)
            y -= 78
            if !rotaries.isEmpty {
                for r in rotaries {
                    let h: CGFloat = r.subtitle.isEmpty ? 40 : 86
                    let rect = NSRect(x: 0, y: y - h, width: w, height: h)
                    rotaryRects.append(rect)
                    // left/right chevron hit areas: 40x40 aligned with the title/value line
                    let btnY = rect.maxY - 40
                    let right = NSRect(x: w - pad - 40, y: btnY, width: 40, height: 40)
                    let left = NSRect(x: w - pad - 84, y: btnY, width: 40, height: 40)
                    rotaryButtonRects.append((left, right))
                    y -= h
                }
            }
            for _ in rows {
                let rect = NSRect(x: 0, y: y - kNVRowHeight, width: w, height: kNVRowHeight)
                rowRects.append(rect)
                y -= kNVRowHeight
            }
        } else {
            y -= 170
            for (_, _) in hotkeyRows {
                let rect = NSRect(x: 0, y: y - 56, width: w, height: 56)
                hotkeyRects.append((rect, hotkeyRows[hotkeyRects.count].0))
                y -= 56
            }
        }
        // back button: top-left of app bar
        backRect = page == .mainMenu ? .zero : NSRect(x: 8, y: bounds.height - 48, width: 40, height: 40)
        closeRect = NSRect(x: w - 44, y: bounds.height - 48, width: 36, height: 36)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        computeLayout()
        // sidebar background #191919
        NVColor.sidebar.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        // app bar
        let bar = NSRect(x: 0, y: bounds.height - 56, width: bounds.width, height: 56)
        NVColor.appBar.setFill()
        NSBezierPath(rect: bar).fill()
        NVColor.divider.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: bounds.height - 57, width: bounds.width, height: 1)).fill()

        drawAppBar()
        switch page {
        case .mainMenu: drawMainMenu()
        case .hotkeys: drawHotkeys()
        default: drawSettings()
        }
        if capturingAction != nil {
            drawCaptureOverlay()
        }
    }

    private func drawAppBar() {
        let top = bounds.height
        if page != .mainMenu {
            if let img = nvIcon("arrow_left", size: 24) {
                let tinted = tintedImage(img, color: NVColor.secondary)
                tinted.draw(in: NSRect(x: 16, y: top - 40, width: 24, height: 24))
            }
        } else if let logo = nvIcon("nvidia_symbol", size: 28) {
            tintedImage(logo, color: NVColor.green).draw(in: NSRect(x: 14, y: top - 42, width: 28, height: 28))
        }
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: nvFont(20, weight: .medium),
            .foregroundColor: NVColor.text,
        ]
        let title: String
        switch page {
        case .mainMenu: title = "NVIDIA Overlay"
        case .settings: title = "Video capture"
        case .hotkeys: title = "Shortcuts"
        case .extras: title = "More settings"
        case .audio: title = "Audio"
        case .source: title = "Capture source"
        case .webcam: title = "Webcam"
        case .broadcast: title = "Broadcast"
        }
        (title as NSString).draw(at: NSPoint(x: page == .mainMenu ? 52 : 60, y: top - 37), withAttributes: titleAttrs)
        // close X
        if let img = nvIcon("close", size: 20) {
            tintedImage(img, color: NVColor.secondary).draw(in: NSRect(x: bounds.width - 36, y: top - 36, width: 20, height: 20))
        }
    }

    static func iconExists(_ name: String) -> Bool {
        nvIcon(name, size: 24) != nil
    }

    private func drawMainMenu() {
        let pad: CGFloat = 16
        var y = bounds.height - 56 - 16
        // header block: "General" section label (font-sub2 primary) + status line (font-body2 secondary)
        drawText("General", font: nvFont(16, weight: .medium), color: NVColor.text,
                 point: NSPoint(x: pad, y: y - 22))
        y -= 30
        drawText(statusText, font: nvFont(14), color: NVColor.secondary, point: NSPoint(x: pad, y: y - 18))
        y -= 36
        for (i, r) in rows.enumerated() where i < rowRects.count {
            drawRow(r, rect: rowRects[i], hovered: hoverIndex == i)
        }
    }

    private func drawSettings() {
        let pad: CGFloat = 16
        var y = bounds.height - 56 - 20
        let heading: String
        let blurb: String
        switch page {
        case .extras: heading = "More settings"; blurb = "Highlights and extra capture modules."
        case .audio: heading = "Audio"; blurb = "System and microphone sources, tracks, and levels."
        case .source: heading = "Capture source"; blurb = "Choose a display or a single application."
        case .webcam: heading = "Webcam"; blurb = "Picture-in-picture camera overlay size and position."
        case .broadcast: heading = "Broadcast"; blurb = "Stream the latest saved clip to an RTMP server."
        default: heading = "Output format"; blurb = "Adjusts how highlights, Instant Replay, and record create videos."
        }
        drawText(heading, font: nvFont(20, weight: .medium), color: NVColor.text, point: NSPoint(x: pad, y: y - 28))
        y -= 36
        drawText(blurb, font: nvFont(14), color: NVColor.tertiary, point: NSPoint(x: pad, y: y - 20))
        y -= 42
        // rotaries (Quality / Resolution / Frame rate / Codec / Bit rate)
        for (i, r) in rotaries.enumerated() where i < rotaryRects.count {
            let rect = rotaryRects[i]
            // label (font-sub2 tertiary 14/20)
            drawText(r.title, font: nvFont(14, weight: .medium), color: NVColor.tertiary,
                     point: NSPoint(x: pad, y: rect.maxY - 20))
            if !r.subtitle.isEmpty {
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: nvFont(12),
                    .foregroundColor: NVColor.tertiary,
                ]
                let subRect = NSRect(x: pad, y: rect.minY + 4, width: rect.width - pad * 2, height: 30)
                (r.subtitle as NSString).draw(with: subRect,
                                              options: [.usesLineFragmentOrigin, .usesFontLeading],
                                              attributes: subAttrs)
            }
            if i < rotaryButtonRects.count {
                let (left, right) = rotaryButtonRects[i]
                let valueAttrs: [NSAttributedString.Key: Any] = [
                    .font: nvFont(16, weight: .medium),
                    .foregroundColor: r.enabled ? NVColor.text : NVColor.text.withAlphaComponent(0.38),
                ]
                let v = r.value as NSString
                let vs = v.size(withAttributes: valueAttrs)
                // value sits to the left of the left chevron (OSC rotary: [<] value [>])
                let valueRight = left.minX - 8
                let valueX = valueRight - vs.width
                let valueY: CGFloat = r.subtitle.isEmpty ? (right.midY - vs.height / 2) : (rect.maxY - 20)
                v.draw(at: NSPoint(x: valueX, y: valueY), withAttributes: valueAttrs)
                if let l = nvIcon("chevron_left", size: 24) {
                    tintedImage(l, color: r.enabled ? NVColor.secondary : NVColor.secondary.withAlphaComponent(0.38))
                        .draw(in: NSRect(x: left.midX - 12, y: left.midY - 12, width: 24, height: 24))
                }
                if let ri = nvIcon("chevron_right", size: 24) {
                    tintedImage(ri, color: r.enabled ? NVColor.secondary : NVColor.secondary.withAlphaComponent(0.38))
                        .draw(in: NSRect(x: right.midX - 12, y: right.midY - 12, width: 24, height: 24))
                }
            }
        }
        // rows: shortcuts link + back
        for (i, r) in rows.enumerated() where i < rowRects.count {
            drawRow(r, rect: rowRects[i], hovered: hoverIndex == i)
        }
    }

    private func drawHotkeys() {
        let pad: CGFloat = 16
        var y = bounds.height - 56 - 20
        drawText("Keyboard shortcuts", font: nvFont(20, weight: .medium), color: NVColor.text, point: NSPoint(x: pad, y: y - 28))
        y -= 36
        drawText("Click a shortcut to record a new key combination.",
                 font: nvFont(14), color: NVColor.tertiary, point: NSPoint(x: pad, y: y - 20))
        for (i, pair) in hotkeyRows.enumerated() where i < hotkeyRects.count {
            let rect = hotkeyRects[i].0
            let hovered = hoverIndex == 1000 + i
            if hovered {
                NVColor.hover.setFill()
                NSBezierPath(rect: rect).fill()
            }
            drawText(pair.1, font: nvFont(16, weight: .medium), color: NVColor.text,
                     point: NSPoint(x: pad, y: rect.midY - 2))
            // combo box: hotkey-border 1px white, padding 4x8
            let combo = KeybindStore.shared.combo(for: pair.0).display
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nvFont(14, weight: .medium),
                .foregroundColor: NVColor.text,
            ]
            let cs = (combo as NSString).size(withAttributes: attrs)
            let box = NSRect(x: bounds.width - pad - cs.width - 16, y: rect.midY - 14, width: cs.width + 16, height: 28)
            NSColor.clear.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            NVColor.divider.setStroke()
            let border = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
            border.lineWidth = 1
            border.stroke()
            (combo as NSString).draw(at: NSPoint(x: box.minX + 8, y: box.midY - cs.height / 2), withAttributes: attrs)
            // separator
            NVColor.divider.withAlphaComponent(0.12).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: rect.minY, width: bounds.width, height: 1)).fill()
            if pair.0 == capturingAction {
                NVColor.green.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: rect.minY, width: 4, height: rect.height)).fill()
            }
        }
    }

    private func drawRow(_ r: NVOverlayRow, rect: NSRect, hovered: Bool) {
        if hovered && r.enabled {
            NVColor.hover.setFill()
            NSBezierPath(rect: rect).fill()
        }
        let alpha: CGFloat = r.enabled ? 1 : 0.38
        // icon well: 36x36, glyph 24
        let iconRect = NSRect(x: kNVListRowPaddingX, y: rect.midY - 12, width: 24, height: 24)
        if let img = nvIcon(r.icon, size: 24) {
            tintedImage(img, color: NVColor.iconNormal.withAlphaComponent(alpha))
                .draw(in: iconRect)
        }
        let tx = kNVListRowPaddingX + 36
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: nvFont(16, weight: .medium),
            .foregroundColor: NVColor.text.withAlphaComponent(alpha),
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: nvFont(14),
            .foregroundColor: NVColor.secondary.withAlphaComponent(alpha),
        ]
        if r.subtitle.isEmpty {
            (r.title as NSString).draw(at: NSPoint(x: tx, y: rect.midY - 10), withAttributes: titleAttrs)
        } else {
            (r.title as NSString).draw(at: NSPoint(x: tx, y: rect.midY + 2), withAttributes: titleAttrs)
            (r.subtitle as NSString).draw(at: NSPoint(x: tx, y: rect.midY - 18), withAttributes: subAttrs)
        }
        // trailing text (e.g. toggle state) or chevron
        if let toggle = r.isToggle {
            let label = toggle ? "On" : "Off"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nvFont(14),
                .foregroundColor: NVColor.secondary,
            ]
            let s = (label as NSString).size(withAttributes: attrs)
            (label as NSString).draw(at: NSPoint(x: rect.maxX - 16 - s.width, y: rect.midY - s.height / 2), withAttributes: attrs)
        } else if !r.trailing.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nvFont(14),
                .foregroundColor: NVColor.secondary,
            ]
            let s = (r.trailing as NSString).size(withAttributes: attrs)
            (r.trailing as NSString).draw(at: NSPoint(x: rect.maxX - 16 - s.width, y: rect.midY - s.height / 2), withAttributes: attrs)
        } else if r.action != nil {
            if let img = nvIcon("chevron_right", size: 20) {
                tintedImage(img, color: NVColor.secondary.withAlphaComponent(alpha))
                    .draw(in: NSRect(x: rect.maxX - 36, y: rect.midY - 10, width: 20, height: 20))
            }
        }
        NVColor.divider.withAlphaComponent(0.12).setFill()
        NSBezierPath(rect: NSRect(x: 0, y: rect.minY, width: bounds.width, height: 1)).fill()
    }

    private func drawCaptureOverlay() {
        NSColor(calibratedWhite: 0, alpha: 0.7).setFill()
        NSBezierPath(rect: bounds).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: nvFont(18, weight: .medium),
            .foregroundColor: NVColor.text,
        ]
        let s = (captureHint as NSString).size(withAttributes: attrs)
        (captureHint as NSString).draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2), withAttributes: attrs)
    }

    private func drawText(_ text: String, font: NSFont, color: NSColor, point: NSPoint) {
        (text as NSString).draw(at: point, withAttributes: [
            .font: font,
            .foregroundColor: color,
        ])
    }

    private func tintedImage(_ image: NSImage, color: NSColor) -> NSImage {
        let out = NSImage(size: image.size)
        out.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: image.size))
        color.set()
        NSRect(origin: .zero, size: image.size).fill(using: .sourceAtop)
        out.unlockFocus()
        return out
    }

    // MARK: Hit testing

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if capturingAction != nil { return }

        if closeRect.contains(p) {
            delegate?.overlayClose()
            return
        }
        if page != .mainMenu && backRect.contains(p) {
            delegate?.overlayBack()
            return
        }

        switch page {
        case .mainMenu:
            for (i, r) in rowRects.enumerated() where r.contains(p) {
                if i < rows.count, rows[i].enabled { delegate?.overlayRowClicked(i, rows[i]) }
                return
            }
        case .settings, .extras, .audio, .source, .webcam, .broadcast:
            for (i, pair) in rotaryButtonRects.enumerated() where i < rotaries.count {
                guard rotaries[i].enabled else { continue }
                if pair.0.contains(p) {
                    let cur = rotaries[i].selected
                    let new = max(0, cur - 1)
                    if new != cur { delegate?.overlayRotaryChanged(i, new) }
                    return
                }
                if pair.1.contains(p) {
                    let cur = rotaries[i].selected
                    let new = min(max(0, rotaries[i].options.count - 1), cur + 1)
                    if new != cur { delegate?.overlayRotaryChanged(i, new) }
                    return
                }
            }
            for (i, r) in rowRects.enumerated() where r.contains(p) {
                if i < rows.count, rows[i].enabled { delegate?.overlayRowClicked(i, rows[i]) }
                return
            }
        case .hotkeys:
            for pair in hotkeyRects where pair.0.contains(p) {
                capturingAction = pair.1
                delegate?.overlayHotkeyCaptureChanged(true)
                needsDisplay = true
                window?.makeFirstResponder(self)
                return
            }
        }
    }

    // MARK: Key capture

    override func keyDown(with event: NSEvent) {
        guard let action = capturingAction else {
            if event.keyCode == 53 { delegate?.overlayClose() }
            return
        }
        if event.keyCode == 53 && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            // Escape cancels capture
            capturingAction = nil
            delegate?.overlayHotkeyCaptureChanged(false)
            needsDisplay = true
            return
        }
        let mods = carbonModifiers(from: event.modifierFlags)
        let combo = KeyCombo(keyCode: UInt32(event.keyCode), modifiers: mods)
        capturingAction = nil
        delegate?.overlayKeybindCaptured(combo, for: action)
        needsDisplay = true
    }

    override func flagsChanged(with event: NSEvent) {
        // ignore modifier-only presses while capturing
    }
}


// MARK: - Overlay window controller (sidebar 512px, NVIDIA OSC geometry)

final class NVOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class OverlayMenuController: NSObject, NVOverlayCanvasDelegate {
    let window: NVOverlayWindow
    let view: NVOverlayCanvas
    var appDelegate: AppDelegate?
    private var globalClickMonitor: Any?
    private var keyMonitor: Any?
    private let settings = ShadowPlaySettings.shared
    private let binds = KeybindStore.shared

    override init() {
        let size = NSSize(width: 512, height: 620)   // NVIDIA OSC sidebar width 512 (sidebar CSS)
        view = NVOverlayCanvas(frame: NSRect(origin: .zero, size: size))
        window = NVOverlayWindow(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        super.init()
        view.delegate = self
        window.contentView = view
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.becomesKeyOnlyIfNeeded = false
    }

    var isOpen: Bool { window.isVisible }

    func toggle() { isOpen ? close() : open() }

    func open() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let size = view.bounds.size
        let origin = NSPoint(x: vf.maxX - size.width - 24, y: vf.midY - size.height / 2)
        window.setFrameOrigin(origin)
        view.page = .mainMenu
        refresh()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.view.capturingAction == nil else { return }
            self.close()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 && self.view.capturingAction == nil { self.close(); return nil }
            return event
        }
    }

    func close() {
        window.orderOut(nil)
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    func refresh() {
        switch view.page {
        case .mainMenu: populateMainMenu()
        case .settings: populateSettings()
        case .hotkeys: populateHotkeys()
        case .extras: populateExtras()
        case .audio: populateAudio()
        case .source: populateSource()
        case .webcam: populateWebcam()
        case .broadcast: populateBroadcast()
        }
        view.needsDisplay = true
    }

    // MARK: Pages

    private func populateMainMenu() {
        let recording = appDelegate?.isRecordingNow ?? false
        let replayOn = appDelegate?.replayEnabledNow ?? true
        let buffer = appDelegate?.bufferLengthNow ?? 300
        view.statusText = recording ? "Recording" : (replayOn ? "Instant Replay is on" : "Instant Replay is off")
        view.rows = [
            NVOverlayRow(icon: recording ? "stop" : "record",
                         title: recording ? "Stop and save" : "Record",
                         subtitle: recording ? "Stop and save the current recording" : "Start a recording",
                         trailing: KeybindStore.shared.combo(for: .toggleRecord).display,
                         action: { [weak self] in
                             self?.appDelegate?.toggleRecordFromOverlay()
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "replay",
                         title: "Instant Replay",
                         subtitle: "Save last \(bufferTitle(buffer))",
                         trailing: KeybindStore.shared.combo(for: .saveReplay).display,
                         enabled: replayOn && !recording,
                         action: { [weak self] in
                             self?.appDelegate?.saveReplayFromOverlay()
                             self?.close()
                         }),
            NVOverlayRow(icon: "photo_camera",
                         title: "Screenshot",
                         subtitle: "Save a screenshot",
                         trailing: KeybindStore.shared.combo(for: .screenshot).display,
                         action: { [weak self] in
                             self?.appDelegate?.screenshotFromOverlay()
                             self?.close()
                         }),
            NVOverlayRow(icon: "settings",
                         title: "Video capture settings",
                         subtitle: "Instant Replay length, output format",
                         action: { [weak self] in
                             self?.view.page = .settings
                             self?.refresh()
                         }),
        ]
        view.rotaries = []
        view.hotkeyRows = []
    }

    private func populateSettings() {
        view.rows = [
            NVOverlayRow(icon: "keyboard",
                         title: "Shortcuts",
                         subtitle: "Keyboard shortcuts",
                         action: { [weak self] in
                             self?.view.page = .hotkeys
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "audio",
                         title: "Audio",
                         subtitle: audioSummary(),
                         action: { [weak self] in
                             self?.view.page = .audio
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "desktop",
                         title: "Capture source",
                         subtitle: sourceSummary(),
                         action: { [weak self] in
                             self?.view.page = .source
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "videocam",
                         title: "Webcam",
                         subtitle: settings.webcamEnabled ? "On · \(WebcamOverlayController.Size.allCases[settings.webcamSizeIndex].title), \(WebcamOverlayController.Position.allCases[settings.webcamPositionIndex].title)" : "Off",
                         action: { [weak self] in
                             self?.view.page = .webcam
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "network_signal",
                         title: "Broadcast",
                         subtitle: settings.broadcastIngestURL.isEmpty ? "Not configured" : (appDelegate?.isBroadcasting ?? false ? "Broadcasting" : "Ready"),
                         action: { [weak self] in
                             self?.view.page = .broadcast
                             self?.refresh()
                         }),
        ]
        let resOptions = kResolutionOptions.map { $0.title }
        let fpsOptions = kFrameRateOptions.map { $0.title }
        let codecOptions = CaptureCodec.allCases.map { $0.title }
        let bitrateOptions = kBitrateOptions.map { "\($0) Mbps" }
        let qualityOptions = VideoQualityPreset.allCases.map { $0.title }
        let bufferOptions = kBufferSecondsOptions.map { bufferSecondsTitle($0) }
        let bufferIndex = kBufferSecondsOptions.firstIndex(where: { $0 == Int(appDelegate?.bufferLengthNow ?? 300) }) ?? 4
        let currentQuality = settings.quality
        let custom = currentQuality == .custom
        let codecHelp: String
        if !settings.codec.isAvailable {
            codecHelp = settings.codec == .av1 ? "AV1 is not available on macOS" : "\(settings.codec.title) encoder not available on this GPU"
        } else if !CaptureCodec.hevc.isAvailable {
            codecHelp = "HEVC encoder not available on this GPU; H.264 will be used"
        } else {
            codecHelp = settings.codec == .hevc ? "HEVC is used for HDR, 4K+ resolutions" : ""
        }
        let bitrateHelp = custom ? "Custom bitrate applied to recordings"
            : "Bitrate is set automatically from resolution. Set Quality to Custom to change it."

        view.rotaries = [
            NVRotaryRow(title: "Instant Replay length", subtitle: "Records up to \(bufferTitle(appDelegate?.bufferLengthNow ?? 300))",
                        options: bufferOptions, selected: bufferIndex, onChanged: { [weak self] i in
                            self?.appDelegate?.setBufferSeconds(kBufferSecondsOptions[i])
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Quality", options: qualityOptions,
                        selected: VideoQualityPreset.allCases.firstIndex(of: currentQuality) ?? 2,
                        onChanged: { [weak self] i in
                            self?.settings.quality = VideoQualityPreset.allCases[i]
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Resolution", options: resOptions, selected: settings.resolutionIndex,
                        onChanged: { [weak self] i in
                            self?.settings.resolutionIndex = i
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Frame rate", options: fpsOptions, selected: settings.frameRateIndex,
                        onChanged: { [weak self] i in
                            self?.settings.frameRateIndex = i
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Codec", subtitle: codecHelp,
                        options: codecOptions,
                        selected: CaptureCodec.allCases.firstIndex(of: settings.codec) ?? 0,
                        onChanged: { [weak self] i in
                            let codec = CaptureCodec.allCases[i]
                            if codec.isAvailable {
                                self?.settings.codec = codec
                            } else {
                                self?.appDelegate?.hud.toast("\(codec.title) encoder is not available on this GPU")
                            }
                            self?.refresh()
                        }),
            NVRotaryRow(title: "HDR",
                        subtitle: hdrSubtitle(),
                        options: ["Off", "On"], selected: settings.hdrEnabled ? 1 : 0,
                        enabled: CaptureCodec.hevc.isAvailable && displaySupportsHDR(),
                        onChanged: { [weak self] i in
                            let on = i == 1
                            if on && self?.settings.codec != .hevc {
                                self?.appDelegate?.hud.toast("HDR requires HEVC codec")
                                return
                            }
                            self?.settings.hdrEnabled = on
                            self?.appDelegate?.hud.toast(on ? "HDR on" : "HDR off")
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Bit rate (Mbps)",
                        subtitle: bitrateHelp,
                        options: bitrateOptions,
                        selected: kBitrateOptions.firstIndex(of: settings.bitrateMbps) ?? 4,
                        enabled: custom,
                        onChanged: { [weak self] i in
                            self?.settings.bitrateMbps = kBitrateOptions[i]
                            self?.refresh()
                        }),
        ]
        view.hotkeyRows = []
    }

    private func populateHotkeys() {
        view.rows = []
        view.rotaries = []
        view.hotkeyRows = HotkeyAction.allCases.map { ($0, $0.title) }
    }

    // MARK: Module pages

    private func audioSummary() -> String {
        let mode = settings.audioMode
        guard mode != .off else { return "Off" }
        let parts = [
            mode.capturesSystem ? "System" : nil,
            mode.capturesMic ? "Microphone" : nil,
        ].compactMap { $0 }
        let tracks = settings.audioTracksMode == .separate ? "two tracks" : "one track"
        return "\(parts.joined(separator: " + ")) · \(tracks)"
    }

    private func sourceSummary() -> String {
        if settings.captureSourceMode == "app" {
            return settings.captureAppName.isEmpty ? "Application" : settings.captureAppName
        }
        let displays = availableDisplays()
        let id = settings.captureDisplayID ?? CGMainDisplayID()
        if let d = displays.first(where: { $0.id == id }) {
            return "Display \(d.main ? "(main)" : "\(d.id)") · \(d.width)×\(d.height)"
        }
        return "Main display"
    }

    private func populateExtras() {
        view.rotaries = []
        view.rows = [
            NVOverlayRow(icon: "highlights", title: "Highlights",
                         subtitle: settings.highlightsEnabled ? "Mark moments as they happen" : "Off",
                         isToggle: settings.highlightsEnabled,
                         onToggle: { [weak self] on in
                             self?.settings.highlightsEnabled = on
                             self?.appDelegate?.hud.toast(on ? "Highlights on" : "Highlights off")
                         }),
            NVOverlayRow(icon: "photo_camera", title: "Clear highlights",
                         subtitle: "\(HighlightStore.shared.markers.count) marker\(HighlightStore.shared.markers.count == 1 ? "" : "s")",
                         enabled: !HighlightStore.shared.markers.isEmpty,
                         action: { [weak self] in
                             HighlightStore.shared.clear()
                             self?.refresh()
                         }),
        ]
    }

    private func populateAudio() {
        let modes = AudioMode.allCases.map { $0.title }
        let trackModes = AudioTracksMode.allCases.map { $0.title }
        let micDevices = MicrophoneCapture.devices()
        let micNames = micDevices.map { $0.localizedName }
        let selectedMic = micDevices.firstIndex(where: { $0.uniqueID == settings.microphoneDeviceID }) ?? 0
        let vols = (0...20).map { String(format: "%.0f%%", Double($0) * 5) }
        view.rotaries = [
            NVRotaryRow(title: "Audio mode", options: modes,
                        selected: AudioMode.allCases.firstIndex(of: settings.audioMode) ?? 1,
                        onChanged: { [weak self] i in
                            self?.settings.audioMode = AudioMode.allCases[i]
                            self?.appDelegate?.restartCaptureForSettings()
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Audio tracks", options: trackModes,
                        selected: AudioTracksMode.allCases.firstIndex(of: settings.audioTracksMode) ?? 0,
                        onChanged: { [weak self] i in
                            self?.settings.audioTracksMode = AudioTracksMode.allCases[i]
                            self?.appDelegate?.restartCaptureForSettings()
                            self?.refresh()
                        }),
            NVRotaryRow(title: "System volume", options: vols,
                        selected: min(20, Int((settings.systemAudioVolume * 100 / 5).rounded())),
                        onChanged: { [weak self] i in
                            self?.settings.systemAudioVolume = Double(i) * 0.05
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Microphone volume", options: vols,
                        selected: min(20, Int((settings.micAudioVolume * 100 / 5).rounded())),
                        onChanged: { [weak self] i in
                            self?.settings.micAudioVolume = Double(i) * 0.05
                            self?.refresh()
                        }),
        ]
        if !micNames.isEmpty {
            view.rotaries.append(NVRotaryRow(title: "Microphone", options: micNames, selected: min(selectedMic, micNames.count - 1),
                                             onChanged: { [weak self] i in
                                                 self?.settings.microphoneDeviceID = micDevices[i].uniqueID
                                                 self?.appDelegate?.restartCaptureForSettings()
                                                 self?.refresh()
                                             }))
        }
        view.rows = [
            NVOverlayRow(icon: settings.microphoneEnabled ? "mic" : "mic_off",
                         title: "Microphone",
                         subtitle: settings.microphoneEnabled ? "Enabled" : "Disabled",
                         isToggle: settings.microphoneEnabled,
                         onToggle: { [weak self] on in
                             self?.settings.microphoneEnabled = on
                             self?.appDelegate?.restartCaptureForSettings()
                         }),
        ]
        view.hotkeyRows = []
    }

    private func populateSource() {
        let displays = availableDisplays()
        let apps = availableApps()
        let displayOptions = displays.map { "\($0.main ? "Main display" : "Display \($0.id)") · \($0.width)×\($0.height)" }
        let currentDisplay = settings.captureDisplayID ?? CGMainDisplayID()
        let displayIndex = displays.firstIndex(where: { $0.id == currentDisplay }) ?? 0

        var rotaries: [NVRotaryRow] = [
            NVRotaryRow(title: "Capture mode", options: ["Desktop (display)", "Application (game)"],
                        selected: settings.captureSourceMode == "app" ? 1 : 0,
                        onChanged: { [weak self] i in
                            self?.settings.captureSourceMode = i == 1 ? "app" : "display"
                            self?.appDelegate?.restartCaptureForSettings()
                            self?.refresh()
                        }),
        ]
        if !displayOptions.isEmpty {
            rotaries.append(NVRotaryRow(title: "Display", options: displayOptions, selected: min(displayIndex, displayOptions.count - 1),
                                        enabled: settings.captureSourceMode != "app",
                                        onChanged: { [weak self] i in
                                            self?.settings.captureDisplayID = displays[i].id
                                            self?.appDelegate?.restartCaptureForSettings()
                                            self?.refresh()
                                        }))
        }
        if !apps.isEmpty {
            let appIndex = apps.firstIndex(where: { $0.pid == settings.captureAppPID }) ?? 0
            rotaries.append(NVRotaryRow(title: "Application", options: apps.map { $0.displayName }, selected: min(appIndex, apps.count - 1),
                                        enabled: settings.captureSourceMode == "app",
                                        onChanged: { [weak self] i in
                                            self?.settings.captureAppPID = apps[i].pid
                                            self?.settings.captureAppName = apps[i].name
                                            self?.appDelegate?.restartCaptureForSettings()
                                            self?.refresh()
                                        }))
        }
        view.rotaries = rotaries
        view.rows = []
        view.hotkeyRows = []
    }

    private func populateWebcam() {
        let sizes = WebcamOverlayController.Size.allCases.map { $0.title }
        let positions = WebcamOverlayController.Position.allCases.map { $0.title }
        view.rotaries = [
            NVRotaryRow(title: "Webcam overlay", options: ["Off", "On"], selected: settings.webcamEnabled ? 1 : 0,
                        onChanged: { [weak self] i in
                            self?.settings.webcamEnabled = i == 1
                            self?.appDelegate?.applyWebcamSettings()
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Size", options: sizes, selected: settings.webcamSizeIndex,
                        enabled: settings.webcamEnabled,
                        onChanged: { [weak self] i in
                            self?.settings.webcamSizeIndex = i
                            self?.appDelegate?.applyWebcamSettings()
                            self?.refresh()
                        }),
            NVRotaryRow(title: "Position", options: positions, selected: settings.webcamPositionIndex,
                        enabled: settings.webcamEnabled,
                        onChanged: { [weak self] i in
                            self?.settings.webcamPositionIndex = i
                            self?.appDelegate?.applyWebcamSettings()
                            self?.refresh()
                        }),
        ]
        view.rows = []
        view.hotkeyRows = []
    }

    private func populateBroadcast() {
        view.rotaries = []
        view.rows = [
            NVOverlayRow(icon: "network_signal",
                         title: appDelegate?.isBroadcasting ?? false ? "Stop broadcast" : "Start broadcast",
                         subtitle: BroadcastService.isAvailable ? "Streams the latest saved clip via RTMP" : "ffmpeg is required for broadcast",
                         enabled: BroadcastService.isAvailable && !settings.broadcastIngestURL.isEmpty,
                         action: { [weak self] in
                             self?.appDelegate?.toggleBroadcastAction()
                             self?.refresh()
                         }),
            NVOverlayRow(icon: "edit_settings",
                         title: "Ingest server",
                         subtitle: settings.broadcastIngestURL.isEmpty ? "Not set" : settings.broadcastIngestURL,
                         action: { [weak self] in
                             self?.promptForText(title: "Broadcast ingest server", message: "RTMP/RTMPS URL",
                                                 initial: ShadowPlaySettings.shared.broadcastIngestURL) { text in
                                 ShadowPlaySettings.shared.broadcastIngestURL = text
                                 self?.refresh()
                             }
                         }),
            NVOverlayRow(icon: "keyboard",
                         title: "Stream key",
                         subtitle: settings.broadcastStreamKey.isEmpty ? "Not set" : "Stored (hidden)",
                         action: { [weak self] in
                             self?.promptForText(title: "Broadcast stream key", message: "Stream key",
                                                 initial: ShadowPlaySettings.shared.broadcastStreamKey) { text in
                                 ShadowPlaySettings.shared.broadcastStreamKey = text
                                 self?.refresh()
                             }
                         }),
        ]
        view.hotkeyRows = []
    }

    private func promptForText(title: String, message: String, initial: String, onSave: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            onSave(field.stringValue)
        }
    }

    private func hdrSubtitle() -> String {
        if !CaptureCodec.hevc.isAvailable { return "Requires an HEVC encoder (not available on this GPU)" }
        if !displaySupportsHDR() { return "Requires an HDR display (none detected)" }
        return settings.hdrEnabled ? "Requires HEVC; screenshots turn off HDR" : "Off (SDR)"
    }

    private func bufferTitle(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s) secs" }
        let m = s / 60
        let rem = s % 60
        return rem == 0 ? "\(m) min" : "\(m) min \(rem) secs"
    }

    // MARK: NVOverlayCanvasDelegate

    func overlayRowClicked(_ index: Int, _ row: NVOverlayRow) {
        if let toggle = row.isToggle, let onToggle = row.onToggle {
            onToggle(!toggle)
            refresh()
        } else {
            row.action?()
        }
    }

    func overlayRotaryChanged(_ index: Int, _ selection: Int) {
        guard index < view.rotaries.count else { return }
        view.rotaries[index].onChanged?(selection)
    }

    func overlayBack() {
        switch view.page {
        case .settings: view.page = .mainMenu
        case .hotkeys: view.page = .settings
        case .mainMenu: break
        case .extras, .audio, .source, .webcam, .broadcast: view.page = .settings
        }
        refresh()
    }

    func overlayHotkeyCaptureChanged(_ capturing: Bool) {
        view.needsDisplay = true
    }

    func overlayKeybindCaptured(_ combo: KeyCombo, for action: HotkeyAction) {
        if !binds.set(combo, for: action) {
            if let owner = binds.conflict(combo, excluding: action) {
                appDelegate?.hud.toast("Hotkey already in use: \(owner.title)")
            }
        }
        appDelegate?.registerHotkeys()
        refresh()
    }

    func overlayClose() {
        close()
    }
}


/// HUDController is now a thin compatibility wrapper around the NVIDIA-style notifier + status pill.
/// Kept so existing call sites (`hud.toast(...)`, `hud.refresh()`, `hud.setVisible(...)`) keep working.
final class HUDController {
    let notifier = NotifierController()
    var statusProvider: (() -> (String, NSColor))?
    var visible = true
    var replayEnabled = true
    private var toastText: String?
    private var toastUntil = Date.distantPast
    private var timer: Timer?

    /// Legacy indicator pill is suppressed; the NVIDIA notifier carries all messages.
    func toast(_ text: String, seconds: Double = 2.5) {
        toastText = text
        toastUntil = Date().addingTimeInterval(seconds)
        notifier.show(NotifierItem(text, icon: iconForMessage(text), style: styleForMessage(text)))
    }

    func refresh() {
        // Only used for live timers; nothing to draw for the status pill.
    }

    func setVisible(_ value: Bool) {
        visible = value
    }

    private func iconForMessage(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("screenshot") { return "gallery" }
        if lower.contains("instant replay") || lower.contains("replay") { return "replay" }
        if lower.contains("record") { return "record" }
        if lower.contains("permission") || lower.contains("error") || lower.contains("failed") || lower.contains("stopped") { return "alert_circle" }
        if lower.contains("overlay") { return "nvidia_symbol" }
        return "info"
    }

    private func styleForMessage(_ text: String) -> NotifierStyle {
        let lower = text.lowercased()
        if lower.contains("error") || lower.contains("failed") || lower.contains("permission") || lower.contains("stopped") { return .warning }
        if lower.contains("saved") || lower.contains("started") || lower.contains("ready") || lower.contains("on") { return .highlighted }
        return .normal
    }
}

// MARK: - Global hotkeys (Carbon)

final class HotKeys {
    private var refs: [EventHotKeyRef?] = []
    private var handlerRef: EventHandlerRef?
    private var actions: [UInt32: () -> Void] = [:]

    private static let callback: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var hkid = EventHotKeyID()
        let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hkid)
        guard err == noErr else { return err }
        let me = Unmanaged<HotKeys>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async { me.actions[hkid.id]?() }
        return noErr
    }

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), HotKeys.callback, 1, &spec,
                            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }

    @discardableResult
    func register(id: UInt32, keyCode: Int, modifiers: Int, action: @escaping () -> Void) -> OSStatus {
        actions[id] = action
        let hkID = EventHotKeyID(signature: OSType(0x53504D43), id: id) // 'SPMC'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hkID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr {
            refs.append(ref)
        } else {
            NSLog("ShadowPlay: hotkey %u registration failed: %d", id, status)
        }
        return status
    }

    func unregisterAll() {
        for ref in refs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        refs.removeAll()
        actions.removeAll()
    }

    deinit {
        unregisterAll()
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var recorder: Recorder!
    private var capture: CaptureService!
    private var hotkeys: HotKeys!
    var hud: HUDController!
    private var overlayMenu: OverlayMenuController!
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var captureError: Error?
    private var recordStartWall: Date?
    private var permissionAlertShown = false
    private var permissionPrompted = false
    private var liveTest = false
    private var demoOverlay = false
    private var hotkeyRegistration: [OSStatus] = []
    private var webcamOverlay: WebcamOverlayController?
    private let broadcast = BroadcastService()
    private var lastRecordingURL: URL?
    private var restartingCapture = false

    // State read by the overlay pages.
    var isRecordingNow: Bool { recordStartWall != nil }
    var replayEnabledNow: Bool { hud.replayEnabled }
    var bufferLengthNow: Double { recorder.bufferLength }

    func applicationDidFinishLaunching(_ notification: Notification) {
        liveTest = CommandLine.arguments.contains("--live-test")
        demoOverlay = CommandLine.arguments.contains("--demo-overlay")
        registerNVFonts()
        UserDefaults.standard.register(defaults: [kBufferKey: 300, kShowIndicatorKey: true])
        let buffer = Double(max(30, UserDefaults.standard.integer(forKey: kBufferKey)))
        recorder = Recorder(fps: ShadowPlaySettings.shared.fps, bufferSeconds: buffer)
        capture = CaptureService(recorder: recorder)

        hud = HUDController()
        hud.visible = UserDefaults.standard.bool(forKey: kShowIndicatorKey)
        hud.replayEnabled = UserDefaults.standard.object(forKey: kReplayEnabledKey) as? Bool ?? true
        hud.statusProvider = { [weak self] in self?.statusSnapshot() ?? ("", .white) }

        setupStatusItem()
        setupHotKeys()
        setupOverlayMenu()

        capture.onStop = { [weak self] error in
            guard let self else { return }
            if self.restartingCapture { return }
            self.captureError = error ?? ShadowError.message("Capture stopped")
            self.recordStartWall = nil
            self.hud.toast("Capture stopped: \(error?.localizedDescription ?? "unknown")")
            self.startCapture(after: 1.5)
        }

        // Retry when the user comes back from System Settings after granting Screen Recording.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.captureError != nil, !self.capture.isRunning else { return }
            self.startCapture(after: 0.3)
        }

        if !demoOverlay { startCapture(after: 0); applyWebcamSettings() }
        hud.refresh()

        // Visual smoke: --demo-overlay / --demo-settings / --demo-hotkeys for screenshots.
        if demoOverlay {
            let args = CommandLine.arguments
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                self.hud.toast("Instant Replay saved")
                self.overlayMenu.open()
                if args.contains("--demo-settings") { self.openOverlay(page: .settings) }
                if args.contains("--demo-hotkeys") { self.openOverlay(page: .hotkeys) }
                if args.contains("--demo-extras") { self.openOverlay(page: .extras) }
                if args.contains("--demo-audio") { self.openOverlay(page: .audio) }
                if args.contains("--demo-source") { self.openOverlay(page: .source) }
                if args.contains("--demo-webcam") { self.openOverlay(page: .webcam) }
                if args.contains("--demo-broadcast") { self.openOverlay(page: .broadcast) }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        capture?.stop()
        // Persist all UserDefaults-backed settings (video, audio, capture source, webcam, broadcast,
        // highlights, keybinds) before exit so closing and reopening restores them.
        UserDefaults.standard.synchronize()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "ShadowPlay")
            button.image?.isTemplate = true
            button.toolTip = "ShadowPlay"
        }
        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func setupHotKeys() {
        registerHotkeys()
    }

    func registerHotkeys() {
        if hotkeys == nil { hotkeys = HotKeys() } else { hotkeys.unregisterAll() }
        let binds = KeybindStore.shared
        var actions: [(HotkeyAction, () -> Void)] = [
            (.toggleOverlay, { [weak self] in self?.toggleOverlayAction() }),
            (.toggleRecord, { [weak self] in self?.toggleRecordAction() }),
            (.toggleInstantReplay, { [weak self] in self?.toggleInstantReplayAction() }),
            (.saveReplay, { [weak self] in self?.saveReplayAction() }),
            (.screenshot, { [weak self] in self?.screenshotAction() }),
            (.saveHighlight, { [weak self] in self?.saveHighlightAction() }),
        ]
        hotkeyRegistration = []
        for (index, item) in actions.enumerated() {
            let combo = binds.combo(for: item.0)
            let status = hotkeys.register(id: UInt32(index + 1), keyCode: Int(combo.keyCode), modifiers: Int(combo.modifiers), action: item.1)
            hotkeyRegistration.append(status)
        }
        actions.removeAll()
        NSLog("ShadowPlay: hotkey registration statuses %@", hotkeyRegistration.map { String($0) }.joined(separator: ","))
    }

    private func toggleInstantReplayAction() {
        let newValue = !hud.replayEnabled
        hud.replayEnabled = newValue
        UserDefaults.standard.set(newValue, forKey: kReplayEnabledKey)
        UserDefaults.standard.synchronize()
        hud.toast(newValue ? "Instant Replay is on" : "Instant Replay is off")
    }

    private func setupOverlayMenu() {
        overlayMenu = OverlayMenuController()
        overlayMenu.appDelegate = self
    }

    func toggleRecordFromOverlay() { toggleRecordAction() }
    func saveReplayFromOverlay() { saveReplayAction() }
    func screenshotFromOverlay() { screenshotAction() }

    func setBufferSeconds(_ seconds: Int) {
        UserDefaults.standard.set(seconds, forKey: kBufferKey)
        UserDefaults.standard.synchronize()
        recorder.setBuffer(seconds: Double(seconds))
        hud.toast("Instant Replay buffer: \(bufferSecondsTitle(seconds))")
    }

    private func replayLengthText() -> String {
        let s = Int(recorder.bufferLength.rounded())
        if s < 60 { return "\(s) secs" }
        let m = s / 60
        let rem = s % 60
        return rem == 0 ? "\(m) min" : "\(m) min \(rem) secs"
    }

    private func statusSnapshot() -> (String, NSColor) {
        if captureError != nil { return ("SCREEN RECORDING PERMISSION NEEDED", .systemOrange) }
        if !capture.isRunning { return ("STARTING CAPTURE…", .systemYellow) }
        if let start = recordStartWall {
            let elapsed = Int(Date().timeIntervalSince(start))
            return (String(format: "● REC %02d:%02d", elapsed / 60, elapsed % 60), .systemRed)
        }
        return ("⟳ INSTANT REPLAY · \(clockLabel(recorder.bufferLength))", .systemGreen)
    }

    private func statusPlainText() -> String {
        let (text, _) = statusSnapshot()
        return text
    }

    private func startCapture(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.capture.isRunning else { return }
            if !CGPreflightScreenCaptureAccess() {
                if !self.permissionPrompted {
                    self.permissionPrompted = true
                    _ = CGRequestScreenCaptureAccess()
                }
                self.captureError = ShadowError.message("Screen Recording permission not granted")
                self.hud.toast("Screen Recording permission needed")
                self.hud.refresh()
                if self.liveTest {
                    self.liveTestFail("Screen Recording permission not granted")
                } else {
                    self.presentPermissionAlert(self.captureError!)
                }
                return
            }
            self.capture.start { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        NSLog("ShadowPlay: capture start failed: %@", error.localizedDescription)
                        self.captureError = error
                        self.hud.toast("Screen Recording permission needed")
                        self.presentPermissionAlert(error)
                    } else {
                        NSLog("ShadowPlay: capture started")
                        self.captureError = nil
                        self.hud.toast("Instant Replay ready")
                        if self.liveTest { self.runLiveTestChecks() }
                    }
                    self.hud.refresh()
                }
            }
        }
    }

    // MARK: Live test (launched as the bundle with --live-test so it runs under the app's TCC identity)

    private func writeLiveTestResult(_ text: String) {
        let dir = outputRoot()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: dir.appendingPathComponent("live-test-result.txt"), atomically: true, encoding: .utf8)
    }

    private func liveTestFail(_ message: String) {
        writeLiveTestResult("LIVE-TEST FAILED: \(message)\n")
        NSLog("ShadowPlay: live-test failed: %@", message)
        NSApp.terminate(nil)
    }

    private func runLiveTestChecks() {
        var lines: [String] = []
        lines.append("hotkeys: " + hotkeyRegistration.map { String($0) }.joined(separator: ","))
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) { [weak self] in
            guard let self else { return }
            self.recorder.saveReplay { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success(let url):
                        let info = assetInfo(url)
                        lines.append(String(format: "replay: OK %@ duration=%.2f video=%d audio=%d", url.path, info.duration, info.videoTracks, info.audioTracks))
                    case .failure(let error):
                        lines.append("replay: FAILED \(error.localizedDescription)")
                    }
                    self.capture.screenshot { sres in
                        switch sres {
                        case .success(let url): lines.append("screenshot: OK \(url.path)")
                        case .failure(let error): lines.append("screenshot: FAILED \(error.localizedDescription)")
                        }
                        let text = lines.joined(separator: "\n") + "\nLIVE-TEST DONE\n"
                        self.writeLiveTestResult(text)
                        NSLog("ShadowPlay: live-test result: %@", text.replacingOccurrences(of: "\n", with: " | "))
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    // MARK: Module settings actions (used by the overlay pages)

    /// Restart ScreenCaptureKit so display/app/audio/HDR settings take effect on the live stream.
    func restartCaptureForSettings() {
        guard capture.isRunning else { return }
        restartingCapture = true
        capture.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.restartingCapture = false
            self.startCapture(after: 0)
        }
    }

    /// Start/stop the on-screen webcam PIP and feed camera frames to the recorder for compositing.
    func applyWebcamSettings() {
        let s = ShadowPlaySettings.shared
        guard s.webcamEnabled else {
            webcamOverlay?.stop()
            webcamOverlay = nil
            recorder.setWebcamFrame(nil, originNormalized: .zero, widthFraction: 0)
            return
        }
        let size = WebcamOverlayController.Size.allCases[s.webcamSizeIndex]
        let position = WebcamOverlayController.Position.allCases[s.webcamPositionIndex]
        let widthFraction = WebcamOverlayController.widthFraction(for: size)
        let origin = WebcamOverlayController.normalizedOrigin(for: position, widthFraction: widthFraction)
        if webcamOverlay == nil { webcamOverlay = WebcamOverlayController() }
        webcamOverlay?.onFrame = { [weak self] pb in
            self?.recorder.setWebcamFrame(pb, originNormalized: origin, widthFraction: widthFraction)
        }
        webcamOverlay?.start(size: size, position: position)
    }

    var isBroadcasting: Bool { broadcast.isStreaming }

    /// Starts broadcasting the latest saved recording (or stops an active broadcast).
    func toggleBroadcastAction() {
        if broadcast.isStreaming {
            broadcast.stop()
            hud.toast("Broadcast stopped")
            return
        }
        let s = ShadowPlaySettings.shared
        guard let url = lastRecordingURL ?? latestRecordingURL() else {
            hud.toast("Record or save a clip first")
            return
        }
        hud.toast("Starting broadcast")
        broadcast.onStateChange = { [weak self] active, error in
            guard let self else { return }
            if let error { self.hud.toast(error) }
            else if active { self.hud.toast("Broadcasting") }
            else { self.hud.toast("Broadcast ended") }
        }
        broadcast.start(fileURL: url, ingestURL: s.broadcastIngestURL, streamKey: s.broadcastStreamKey) { [weak self] error in
            DispatchQueue.main.async {
                if let error { self?.hud.toast("Broadcast failed: \(error.localizedDescription)") }
            }
        }
    }

    private func latestRecordingURL() -> URL? {
        let dir = outputRoot()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "mp4" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
            .first
    }

    /// Marks the current moment as a highlight and saves the Instant Replay clip for it.
    private func saveHighlightAction() {
        guard capture.isRunning else { notRunningToast(); return }
        guard ShadowPlaySettings.shared.highlightsEnabled else {
            hud.toast("Highlights are off")
            return
        }
        let marker = HighlightStore.shared.add(label: "Highlight \(stamp())")
        hud.toast("Saving highlight")
        recorder.saveReplay { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let url):
                    HighlightStore.shared.setFilePath(url.path, for: marker.id)
                    self?.lastRecordingURL = url
                    self?.hud.toast("Highlight saved")
                case .failure(let error):
                    self?.hud.toast("Highlight failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func presentPermissionAlert(_ error: Error) {
        guard !permissionAlertShown else { return }
        permissionAlertShown = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "ShadowPlay needs Screen Recording permission"
        alert.informativeText = "Enable ShadowPlay in System Settings → Privacy & Security → Screen Recording, then come back here and capture starts automatically.\n\n(\(error.localizedDescription))"
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: statusPlainText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let binds = KeybindStore.shared
        let save = NSMenuItem(title: "Instant Replay  \(binds.combo(for: .saveReplay).display)  Save last \(replayLengthText())", action: #selector(saveReplaySelector), keyEquivalent: "")
        save.target = self
        save.isEnabled = capture.isRunning
        menu.addItem(save)

        let recordTitle = recordStartWall != nil ? "Record  \(binds.combo(for: .toggleRecord).display)  Stop and save" : "Record  \(binds.combo(for: .toggleRecord).display)  Start"
        let record = NSMenuItem(title: recordTitle, action: #selector(toggleRecordSelector), keyEquivalent: "")
        record.target = self
        record.isEnabled = capture.isRunning
        menu.addItem(record)

        let shot = NSMenuItem(title: "Screenshot  \(binds.combo(for: .screenshot).display)  Save a screenshot", action: #selector(screenshotSelector), keyEquivalent: "")
        shot.target = self
        shot.isEnabled = capture.isRunning
        menu.addItem(shot)

        menu.addItem(.separator())

        let overlay = NSMenuItem(title: "Open NVIDIA Overlay  \(binds.combo(for: .toggleOverlay).display)", action: #selector(toggleOverlaySelector), keyEquivalent: "")
        overlay.target = self
        menu.addItem(overlay)

        let settingsItem = NSMenuItem(title: "Video Capture Settings…", action: #selector(openSettingsSelector), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let shortcutsItem = NSMenuItem(title: "Keyboard Shortcuts…", action: #selector(openShortcutsSelector), keyEquivalent: "")
        shortcutsItem.target = self
        menu.addItem(shortcutsItem)

        // Modules menu: audio, capture source, webcam, broadcast, highlights.
        let modulesMenu = NSMenu()
        for (title, sel) in [("Audio…", #selector(openAudioSelector)), ("Capture Source…", #selector(openSourceSelector)),
                             ("Webcam…", #selector(openWebcamSelector)), ("Broadcast…", #selector(openBroadcastSelector))] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            modulesMenu.addItem(item)
        }
        modulesMenu.addItem(.separator())
        let highlightItem = NSMenuItem(title: "Save Highlight  \(binds.combo(for: .saveHighlight).display)", action: #selector(saveHighlightSelector), keyEquivalent: "")
        highlightItem.target = self
        highlightItem.isEnabled = capture.isRunning
        modulesMenu.addItem(highlightItem)
        let highlightToggle = NSMenuItem(title: "Highlights", action: #selector(toggleHighlightsSelector), keyEquivalent: "")
        highlightToggle.target = self
        highlightToggle.state = ShadowPlaySettings.shared.highlightsEnabled ? .on : .off
        modulesMenu.addItem(highlightToggle)
        let modulesItem = NSMenuItem(title: "Modules", action: nil, keyEquivalent: "")
        modulesItem.submenu = modulesMenu
        menu.addItem(modulesItem)

        let bufferItem = NSMenuItem(title: "Instant Replay Buffer", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let current = Int(recorder.bufferLength)
        for seconds in [60, 120, 180, 300, 600, 1200] {
            let item = NSMenuItem(title: "\(seconds / 60) minute\(seconds == 60 ? "" : "s")", action: #selector(setBufferSelector(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            item.state = seconds == current ? .on : .off
            submenu.addItem(item)
        }
        bufferItem.submenu = submenu
        menu.addItem(bufferItem)

        let open = NSMenuItem(title: "Open Recordings Folder", action: #selector(openFolderSelector), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit ShadowPlay", action: #selector(quitSelector), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func saveReplaySelector() { saveReplayAction() }
    @objc private func toggleRecordSelector() { toggleRecordAction() }
    @objc private func screenshotSelector() { screenshotAction() }
    @objc private func toggleOverlaySelector() { toggleOverlayAction() }
    @objc private func openSettingsSelector() { openOverlay(page: .settings) }
    @objc private func openShortcutsSelector() { openOverlay(page: .hotkeys) }
    @objc private func openAudioSelector() { openOverlay(page: .audio) }
    @objc private func openSourceSelector() { openOverlay(page: .source) }
    @objc private func openWebcamSelector() { openOverlay(page: .webcam) }
    @objc private func openBroadcastSelector() { openOverlay(page: .broadcast) }
    @objc private func saveHighlightSelector() { saveHighlightAction() }
    @objc private func toggleHighlightsSelector() {
        let s = ShadowPlaySettings.shared
        s.highlightsEnabled.toggle()
        hud.toast(s.highlightsEnabled ? "Highlights on" : "Highlights off")
    }

    private func openOverlay(page: NVOverlayCanvas.Page) {
        overlayMenu.open()
        overlayMenu.view.page = page
        overlayMenu.refresh()
    }

    @objc private func setBufferSelector(_ sender: NSMenuItem) {
        setBufferSeconds(sender.tag)
        overlayMenu.refresh()
    }

    @objc private func openFolderSelector() {
        let dir = outputRoot()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func quitSelector() {
        NSApp.terminate(nil)
    }

    // MARK: Actions

    private func notRunningToast() {
        hud.toast(captureError != nil ? "Grant Screen Recording permission first" : "Capture is still starting…")
    }

    private func saveReplayAction() {
        guard capture.isRunning else { notRunningToast(); return }
        hud.toast("Saving Instant Replay")
        recorder.saveReplay { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let url):
                    self?.lastRecordingURL = url
                    self?.hud.toast("Instant Replay saved")
                case .failure(let error): self?.hud.toast("Replay failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func toggleRecordAction() {
        guard capture.isRunning else { notRunningToast(); return }
        if recordStartWall != nil {
            recordStartWall = nil
            hud.toast("Saving recording")
            recorder.endManual { [weak self] result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let url):
                        self?.lastRecordingURL = url
                        self?.hud.toast("Recording saved")
                    case .failure(let error): self?.hud.toast("Recording failed: \(error.localizedDescription)")
                    }
                }
            }
        } else {
            guard recorder.beginManual() else {
                hud.toast("Nothing captured yet")
                return
            }
            recordStartWall = Date()
            hud.toast("Recording has started")
        }
        hud.refresh()
    }

    private func screenshotAction() {
        guard capture.isRunning else { notRunningToast(); return }
        capture.screenshot { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success: self?.hud.toast("Screenshot saved")
                case .failure(let error): self?.hud.toast("Screenshot failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func toggleOverlayAction() {
        overlayMenu.toggle()
    }
}

// MARK: - Self test (synthetic frames; no Screen Recording permission required)

func makeTestFrame(width: Int, height: Int, seed: UInt8) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
    guard status == kCVReturnSuccess, let pb else { return nil }
    CVPixelBufferLockBaseAddress(pb, [])
    if let base = CVPixelBufferGetBaseAddress(pb) {
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = ptr + y * bpr
            for x in 0..<width {
                let o = x * 4
                row[o] = seed &+ UInt8(truncatingIfNeeded: x)
                row[o + 1] = seed &+ UInt8(truncatingIfNeeded: y)
                row[o + 2] = seed
                row[o + 3] = 255
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    return pb
}

func makeImageSampleBuffer(_ pb: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
    var fmt: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt)
    guard let fmt else { return nil }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                             formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb)
    return sb
}

func makeTestSample(_ pb: CVPixelBuffer, pts: CMTime, timescale: CMTimeScale) -> CMSampleBuffer? {
    var fmt: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt)
    guard let fmt else { return nil }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: timescale),
                                    presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                             formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb)
    return sb
}

func assetInfo(_ url: URL) -> (duration: Double, videoTracks: Int, audioTracks: Int) {
    let asset = AVURLAsset(url: url)
    let sem = DispatchSemaphore(value: 0)
    var out = (0.0, 0, 0)
    Task {
        let d = (try? await asset.load(.duration)) ?? .zero
        let v = (try? await asset.loadTracks(withMediaType: .video))?.count ?? 0
        let a = (try? await asset.loadTracks(withMediaType: .audio))?.count ?? 0
        out = (CMTimeGetSeconds(d), v, a)
        sem.signal()
    }
    sem.wait()
    return out
}

func dumpTrackRanges(_ url: URL) {
    let asset = AVURLAsset(url: url)
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let vt = try await asset.loadTracks(withMediaType: .video)
            let at = try await asset.loadTracks(withMediaType: .audio)
            var line = "  tracks \(url.lastPathComponent): video=\(vt.count) audio=\(at.count)"
            for t in vt { let tr = try await t.load(.timeRange); line += " v[\(CMTimeGetSeconds(tr.start)) +\(CMTimeGetSeconds(tr.duration))]" }
            for t in at { let tr = try await t.load(.timeRange); line += " a[\(CMTimeGetSeconds(tr.start)) +\(CMTimeGetSeconds(tr.duration))]" }
            print(line)
        } catch { print("  tracks \(url.lastPathComponent): error \(error)") }
        sem.signal()
    }
    sem.wait()
}

func runSelfTest() -> Int32 {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shadowplay-selftest-\(UUID().uuidString)")
    let previousOut = UserDefaults.standard.string(forKey: kOutputDirKey)
    UserDefaults.standard.set(tmp.path, forKey: kOutputDirKey)
    defer {
        if let previousOut { UserDefaults.standard.set(previousOut, forKey: kOutputDirKey) }
        else { UserDefaults.standard.removeObject(forKey: kOutputDirKey) }
        try? FileManager.default.removeItem(at: tmp)
    }

    var failures: [String] = []
    func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS  " : "FAIL  ") + message)
        if !condition { failures.append(message) }
    }

    let rec = Recorder(fps: 10, bufferSeconds: 2.5)
    rec.configure(width: 320, height: 180)
    var frameIndex = 0
    func feed(_ count: Int) {
        for _ in 0..<count {
            rec.waitReadyForTest()
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: 10)
            if let pb = makeTestFrame(width: 320, height: 180, seed: UInt8(frameIndex % 251)),
               let sb = makeTestSample(pb, pts: pts, timescale: 10) {
                rec.queue.sync { rec.ingest(sb, type: .screen) }
            }
            frameIndex += 1
        }
    }

    // 6 seconds at 10 fps -> segments [0,3) and [3,6)
    feed(60)

    var replayURL: URL?
    var replayError: Error?
    let replaySem = DispatchSemaphore(value: 0)
    rec.saveReplay { result in
        switch result {
        case .success(let u): replayURL = u
        case .failure(let e): replayError = e
        }
        replaySem.signal()
    }
    replaySem.wait()

    if let replayURL {
        let info = assetInfo(replayURL)
        print(String(format: "instant replay clip: %.2fs, video tracks %d, audio tracks %d", info.duration, info.videoTracks, info.audioTracks))
        check(info.videoTracks == 1, "instant replay has 1 video track")
        check(info.duration >= 2.0 && info.duration <= 3.0, "instant replay duration ≈ 2.5s (buffer window)")
        check(FileManager.default.fileExists(atPath: replayURL.path), "instant replay file written")
    } else {
        print(rec.debugSnapshot())
        for f in (try? FileManager.default.contentsOfDirectory(at: rec.segmentDir, includingPropertiesForKeys: nil)) ?? [] {
            dumpTrackRanges(f)
        }
        check(false, "instant replay export failed: \(replayError?.localizedDescription ?? "unknown")")
    }

    // Manual recording: 2 seconds
    check(rec.beginManual(), "beginManual accepted")
    feed(20)
    var manualURL: URL?
    var manualError: Error?
    let manualSem = DispatchSemaphore(value: 0)
    rec.endManual { result in
        switch result {
        case .success(let u): manualURL = u
        case .failure(let e): manualError = e
        }
        manualSem.signal()
    }
    manualSem.wait()
    if let manualURL {
        let info = assetInfo(manualURL)
        print(String(format: "manual recording clip: %.2fs, video tracks %d", info.duration, info.videoTracks))
        check(info.videoTracks == 1, "manual recording has 1 video track")
        check(info.duration >= 1.5 && info.duration <= 2.6, "manual recording duration ≈ 2s")
    } else {
        check(false, "manual recording export failed: \(manualError?.localizedDescription ?? "unknown")")
    }

    // Settings round-trip (resolution/fps/codec/quality/bitrate)
    let settings = ShadowPlaySettings.shared
    let savedQuality = settings.quality
    let savedRes = settings.resolutionIndex
    let savedFps = settings.frameRateIndex
    let savedCodec = settings.codec
    let savedBitrate = settings.bitrateMbps
    defer {
        settings.quality = savedQuality
        settings.resolutionIndex = savedRes
        settings.frameRateIndex = savedFps
        settings.codec = savedCodec
        settings.bitrateMbps = savedBitrate
    }
    settings.quality = .custom
    settings.resolutionIndex = 2 // 1920 x 1080
    settings.frameRateIndex = 0 // 30 FPS
    settings.codec = .hevc
    settings.bitrateMbps = 40
    let reloaded = ShadowPlaySettings.shared
    check(reloaded.quality == .custom && reloaded.resolutionIndex == 2 && reloaded.frameRateIndex == 0 &&
          reloaded.codec == .hevc && reloaded.bitrateMbps == 40, "video settings persist")
    let target = reloaded.targetSize(nativeWidth: 3024, nativeHeight: 1964)
    check(target.width == 1920 && target.height % 2 == 0, "resolution preset keeps aspect and even height")
    check(reloaded.fps == 30, "frame rate option maps to fps")
    check(reloaded.effectiveBitrate(width: 1920, height: 1080, fps: 30) == 40_000_000, "custom bitrate applied")

    // Module settings round-trip (audio, HDR, source, webcam, broadcast, highlights); restore after.
    let savedHDR = settings.hdrEnabled
    let savedAudioMode = settings.audioMode
    let savedTracks = settings.audioTracksMode
    let savedSysVol = settings.systemAudioVolume
    let savedMicVol = settings.micAudioVolume
    let savedMicEnabled = settings.microphoneEnabled
    let savedSource = settings.captureSourceMode
    let savedDisplay = settings.captureDisplayID
    let savedAppPID = settings.captureAppPID
    let savedAppName = settings.captureAppName
    let savedWebcam = settings.webcamEnabled
    let savedWebcamSize = settings.webcamSizeIndex
    let savedWebcamPos = settings.webcamPositionIndex
    let savedIngest = settings.broadcastIngestURL
    let savedKey = settings.broadcastStreamKey
    let savedHighlights = settings.highlightsEnabled
    defer {
        settings.hdrEnabled = savedHDR
        settings.audioMode = savedAudioMode
        settings.audioTracksMode = savedTracks
        settings.systemAudioVolume = savedSysVol
        settings.micAudioVolume = savedMicVol
        settings.microphoneEnabled = savedMicEnabled
        settings.captureSourceMode = savedSource
        settings.captureDisplayID = savedDisplay
        settings.captureAppPID = savedAppPID
        settings.captureAppName = savedAppName
        settings.webcamEnabled = savedWebcam
        settings.webcamSizeIndex = savedWebcamSize
        settings.webcamPositionIndex = savedWebcamPos
        settings.broadcastIngestURL = savedIngest
        settings.broadcastStreamKey = savedKey
        settings.highlightsEnabled = savedHighlights
    }
    settings.hdrEnabled = true
    settings.audioMode = .both
    settings.audioTracksMode = .separate
    settings.systemAudioVolume = 0.6
    settings.micAudioVolume = 0.9
    settings.microphoneEnabled = true
    settings.captureSourceMode = "app"
    settings.captureDisplayID = 42
    settings.captureAppPID = 1234
    settings.captureAppName = "Test App"
    settings.webcamEnabled = true
    settings.webcamSizeIndex = 2
    settings.webcamPositionIndex = 3
    settings.broadcastIngestURL = "rtmp://localhost/live"
    settings.broadcastStreamKey = "secret"
    settings.highlightsEnabled = true
    let m = ShadowPlaySettings.shared
    check(m.hdrEnabled && m.audioMode == .both && m.audioTracksMode == .separate, "audio + HDR settings persist")
    check(abs(m.systemAudioVolume - 0.6) < 0.001 && abs(m.micAudioVolume - 0.9) < 0.001, "audio volumes persist")
    check(m.microphoneEnabled, "microphone toggle persists")
    check(m.captureSourceMode == "app" && m.captureDisplayID == 42 && m.captureAppPID == 1234 && m.captureAppName == "Test App", "capture source selection persists")
    check(m.webcamEnabled && m.webcamSizeIndex == 2 && m.webcamPositionIndex == 3, "webcam settings persist")
    check(m.broadcastIngestURL == "rtmp://localhost/live" && m.broadcastStreamKey == "secret", "broadcast settings persist")
    check(m.highlightsEnabled, "highlights toggle persists")
    check(AudioMode.off == AudioMode(rawValue: "off") && AudioMode.mic.capturesMic && !AudioMode.mic.capturesSystem, "mic-only audio mode mapping")

    // Keybind round-trip + conflict detection
    let binds = KeybindStore.shared
    let savedRecord = binds.combo(for: .toggleRecord)
    let savedShot = binds.combo(for: .screenshot)
    defer {
        binds.set(savedRecord, for: .toggleRecord)
        binds.set(savedShot, for: .screenshot)
    }
    let custom = KeyCombo(keyCode: UInt32(kVK_F8), modifiers: UInt32(optionKey | shiftKey))
    check(binds.set(custom, for: .toggleRecord), "custom keybind accepted")
    check(binds.combo(for: .toggleRecord) == custom, "custom keybind persists")
    check(!binds.set(custom, for: .screenshot), "duplicate keybind rejected")
    check(binds.conflict(custom, excluding: .screenshot) == .toggleRecord, "conflict reports owning action")
    check(binds.combo(for: .screenshot) == savedShot, "rejected keybind leaves other binding untouched")
    check(custom.display.contains("F8"), "keybind display string renders")

    // Audio mixing: system + mic sources produce 1024-frame mixed chunks, and makeAudioSampleBuffer wraps them.
    let mixer = AudioMixerOutput(queue: DispatchQueue(label: "selftest.audio"))
    var mixedChunks = 0
    var lastChunk: [Float] = []
    var lastChunkPTS = CMTime.invalid
    mixer.onMixed = { pts, l, _ in mixedChunks += 1; lastChunk = l; lastChunkPTS = pts }
    func makePCMBuffer(frames: Int, freq: Float) -> CMSampleBuffer? {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            let v = sin(Float(i) * 2 * .pi * freq / 48000) * 0.5
            pcm.floatChannelData![0][i] = v
            pcm.floatChannelData![1][i] = v
        }
        var fmtDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmtDesc)
        guard let fmtDesc else { return nil }
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: CMTime(value: 0, timescale: 48000), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil, formatDescription: fmtDesc, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr,
              let sb else { return nil }
        CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList)
        return sb
    }
    if let sys = makePCMBuffer(frames: 2048, freq: 440) { mixer.ingestSystem(sys) }
    if let mic = makePCMBuffer(frames: 1024, freq: 880) { mixer.ingestMic(mic) }
    check(mixedChunks >= 3, "system + mic audio mixed into 1024-frame chunks")
    if let wrapped = makeAudioSampleBuffer(left: lastChunk, right: lastChunk, at: lastChunkPTS) {
        check(CMSampleBufferGetNumSamples(wrapped) == 1024, "mixed audio wraps into CMSampleBuffer")
    } else {
        check(false, "mixed audio wraps into CMSampleBuffer")
    }

    // Audio mode mapping.
    check(AudioMode.both.capturesSystem && AudioMode.both.capturesMic && !AudioMode.off.capturesSystem, "audio mode source mapping")
    check(AudioMode.system.capturesSystem && !AudioMode.system.capturesMic, "system-only mode excludes mic")

    // Codec availability is probed at runtime (Apple Silicon has H.264+HEVC; AMD Hackintosh may lack HEVC).
    check(CaptureCodec.h264.isAvailable || CaptureCodec.hevc.isAvailable, "H.264 or HEVC encoder available")
    check(CaptureCodec.effective(.av1).isAvailable, "requested unavailable codec falls back to an encodable one")
    if !CaptureCodec.hevc.isAvailable { check(CaptureCodec.effective(.hevc) == .h264, "HEVC fallback resolves to H.264") }
    if !CaptureCodec.av1.isAvailable {
        check(!CaptureCodec.selectable.contains(.av1), "AV1 encoder unavailable is reported disabled")
    }
    // HDR is only active when the display actually supports EDR (SDR Hackintosh panels stay SDR).
    check(displaySupportsHDR() == NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 }, "HDR display capability detected")

    // Highlights markers round-trip (clean up persisted entries after test).
    let highlights = HighlightStore.shared
    let previousCount = highlights.markers.count
    let marker = highlights.add(label: "Selftest highlight")
    check(highlights.markers.contains(where: { $0.id == marker.id }), "highlight marker recorded")
    highlights.clear()
    check(highlights.markers.isEmpty, "highlight markers cleared")
    // Restore previous count semantics only if a non-test list existed (test runs clean room).
    _ = previousCount

    // Broadcast service reports ffmpeg availability; webcam/device enumeration non-throwing.
    check(BroadcastService.isAvailable == (BroadcastService.ffmpegPath != nil), "broadcast ffmpeg availability matches")
    let bcast = BroadcastService()
    let missingSem = DispatchSemaphore(value: 0)
    var bcastError: Error?
    bcast.start(fileURL: tmp.appendingPathComponent("missing.mp4"), ingestURL: "rtmp://127.0.0.1/live", streamKey: "k") { err in
        bcastError = err
        missingSem.signal()
    }
    missingSem.wait()
    check(bcastError != nil && !bcast.isStreaming, "broadcast rejects missing recording")
    _ = availableApps()
    _ = availableDisplays()
    _ = WebcamCapture.devices()
    _ = MicrophoneCapture.devices()

    let passed = failures.isEmpty
    print(passed ? "SELFTEST PASS" : "SELFTEST FAIL (\(failures.count))")
    print("note: live ScreenCaptureKit capture, system audio and screenshot need Screen Recording permission")
    return passed ? 0 : 1
}

