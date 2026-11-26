import CoreGraphics
import Foundation

// Pure value types for the capture + streaming engine. Nothing here touches WebRTC,
// ScreenCaptureKit or the window server, so all of it is unit tested.

/// What the engine streams.
enum StreamSource: Equatable, Sendable, CustomStringConvertible {
    /// Live ScreenCaptureKit capture of a display: the built-in display for Mirror (F5),
    /// DualDesk's virtual display for Extend. Needs Screen Recording permission.
    case display(CGDirectDisplayID)
    /// Animated test pattern (moving bars + frame counter) of this pixel size. Needs no permission.
    case synthetic(width: Int, height: Int)

    var needsScreenRecording: Bool {
        if case .display = self { return true }
        return false
    }

    var description: String {
        switch self {
        case .display(let id): return "display(\(id))"
        case let .synthetic(w, h): return "synthetic(\(w)x\(h))"
        }
    }
}

/// The engine's published state.
enum StreamState: Equatable, Sendable, CustomStringConvertible {
    case idle
    /// Pairing is running; no viewer is connected (or the last one left / its ICE failed).
    case waitingForViewer
    /// A viewer joined; the offer/answer/ICE exchange is in progress.
    case connecting
    /// Media is flowing. `codec` is the negotiated video codec ("H264", "VP8"); `fps` and
    /// `bitrateMbps` are the configured caps. Measured values are in `StreamEngine.stats`.
    case streaming(codec: String, fps: Int, bitrateMbps: Double)
    /// A display source was requested but Screen Recording is not granted. Nothing was started
    /// and no system prompt was shown; call `StreamEngine.requestPermission()` explicitly.
    case needsScreenRecordingPermission
    /// The current session could not be set up. Pairing keeps running, so the next viewer retries.
    case failed(String)

    var description: String {
        switch self {
        case .idle: return "idle"
        case .waitingForViewer: return "waitingForViewer"
        case .connecting: return "connecting"
        case let .streaming(codec, fps, mbps):
            return "streaming(codec=\(codec),fps=\(fps),bitrateMbps=\(StreamSettings.format(mbps)))"
        case .needsScreenRecordingPermission: return "needsScreenRecordingPermission"
        case .failed(let reason): return "failed(\(reason))"
        }
    }
}

/// Named quality trade-offs (additive to the bitrate and frame-rate setters).
enum QualityPreset: String, CaseIterable, Sendable {
    /// Text first: 30 fps at 25 Mbps, so each frame gets about 2.5x the bits of `.balanced`.
    /// Under congestion frames are dropped, never pixels.
    case sharp
    /// The default: 60 fps at 20 Mbps. Under congestion frames are dropped, never pixels.
    case balanced
    /// Motion first: 60 fps at 20 Mbps. Under congestion WebRTC may lower the resolution to keep
    /// the frame rate (text gets softer while it lasts).
    case smooth

    var bitrateMbps: Double {
        switch self {
        case .sharp: return 25
        case .balanced, .smooth: return StreamSettings.defaultBitrateMbps
        }
    }

    var frameRate: Int { self == .sharp ? 30 : 60 }

    /// Under congestion: true drops frames and keeps the resolution, false keeps the frame rate.
    var keepsResolution: Bool { self != .smooth }
}

/// F9: 30 or 60 fps, quality about 4 to 25 Mbps.
struct StreamSettings: Equatable, Sendable {
    static let bitrateRangeMbps: ClosedRange<Double> = 4...25
    static let supportedFrameRates = [30, 60]
    /// Measured (viewer-test/tests/quality.spec.ts): at 12 Mbps 1080p60 text sits at QP ~25; at 20
    /// it is ~20 and static text gains about 4 dB PSNR. VideoToolbox rarely needs more than this.
    static let defaultBitrateMbps: Double = 20
    static let defaultFrameRate = 60
    /// WebRTC's bandwidth estimate is forced to this at the start of a session (and when the cap is
    /// raised live) instead of ramping up from a low guess: from 4 Mbps it took about 15 s to reach
    /// 12 Mbps and more than 20 s to reach 20 Mbps. Never above the configured cap, so in practice
    /// the session starts at the cap; on a link that cannot carry it WebRTC backs off within a second.
    static let startBitrateCapBps = 25_000_000
    /// Floor for the bandwidth estimate and the encoder: a quarter of the cap, at most 3 Mbps.
    /// A transient loss then cannot drop the stream to a few hundred kbps (unreadable text and a
    /// slow climb back), while 3 Mbps still fits any working Wi-Fi.
    static let minBitrateCapBps = 3_000_000

    private(set) var bitrateMbps: Double
    private(set) var frameRate: Int
    /// Under congestion: true drops frames before resolution (screen text), false keeps the frame rate.
    private(set) var keepsResolution = true

    init(bitrateMbps: Double = defaultBitrateMbps, frameRate: Int = defaultFrameRate) {
        self.bitrateMbps = Self.clampBitrate(bitrateMbps)
        self.frameRate = Self.snapFrameRate(frameRate)
    }

    init(preset: QualityPreset) {
        self.init(bitrateMbps: preset.bitrateMbps, frameRate: preset.frameRate)
        keepsResolution = preset.keepsResolution
    }

    mutating func setBitrate(mbps: Double) { bitrateMbps = Self.clampBitrate(mbps) }
    mutating func setFrameRate(_ fps: Int) { frameRate = Self.snapFrameRate(fps) }
    mutating func apply(_ preset: QualityPreset) { self = StreamSettings(preset: preset) }

    /// The preset these settings equal, or nil after a custom bitrate or frame rate.
    var preset: QualityPreset? { QualityPreset.allCases.first { StreamSettings(preset: $0) == self } }

    /// Clamped to 4...25 Mbps; NaN falls back to the default.
    static func clampBitrate(_ mbps: Double) -> Double {
        guard mbps.isFinite else { return defaultBitrateMbps }
        return min(bitrateRangeMbps.upperBound, max(bitrateRangeMbps.lowerBound, mbps))
    }

    /// The nearest supported rate: 30 for anything up to 45, else 60.
    static func snapFrameRate(_ fps: Int) -> Int {
        fps <= 45 ? 30 : 60
    }

    var maxBitrateBps: Int { Int((bitrateMbps * 1_000_000).rounded()) }
    var startBitrateBps: Int { min(maxBitrateBps, Self.startBitrateCapBps) }
    var minBitrateBps: Int { min(maxBitrateBps / 4, Self.minBitrateCapBps) }

    var encodingPlan: VideoEncodingPlan {
        VideoEncodingPlan(maxBitrateBps: maxBitrateBps, maxFramerate: frameRate, startBitrateBps: startBitrateBps,
                          maintainResolution: keepsResolution, minBitrateBps: minBitrateBps)
    }

    static func format(_ mbps: Double) -> String {
        mbps == mbps.rounded() ? String(Int(mbps)) : String(format: "%.1f", mbps)
    }
}

/// What the WebRTC sender is told (RTCRtpEncodingParameters + RTCRtpParameters).
struct VideoEncodingPlan: Equatable, Sendable {
    var maxBitrateBps: Int
    var maxFramerate: Int
    var startBitrateBps: Int
    /// Screen content: keep every pixel sharp and drop frames under pressure instead of
    /// lowering the resolution (RTCDegradationPreferenceMaintainResolution). False (`.smooth`)
    /// keeps the frame rate instead (RTCDegradationPreferenceMaintainFramerate).
    var maintainResolution = true
    /// Never let WebRTC scale the captured frame down on its own.
    var scaleResolutionDownBy: Double = 1
    /// Floor for the encoder and the bandwidth estimate; 0 means WebRTC's default.
    var minBitrateBps: Int = 0
}

/// A size in device pixels.
struct PixelSize: Equatable, Sendable, CustomStringConvertible {
    var width: Int
    var height: Int

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    var description: String { "\(width)x\(height)" }
}

/// Output frame sizes: what ScreenCaptureKit (or the synthetic source) is asked to deliver.
///
/// The rule (`captureSize`): take the source's NATIVE pixels (a HiDPI display's 2x backing
/// store, not its points) and fit them into the viewer's native pixel box (CSS screen size x
/// devicePixelRatio, from its `hello`), keeping the aspect ratio. Never upscale, even sizes for
/// 4:2:0, and never more than 2560x1440 (1440x2560 portrait): H.264 level 5.1 at 60 fps, which any
/// receiver decodes. When the source already equals the viewer's pixel size (Extend with "Match
/// viewer screen") the capture is 1:1. Each viewer pixel then shows exactly one encoded pixel, so
/// the browser never rescales the picture, which is what keeps text sharp.
enum CaptureGeometry {
    static let maxLongSide = 2560
    static let maxShortSide = 1440

    /// The capture size for a source of `sourcePixels` native pixels shown on a viewer whose screen
    /// is `viewerPixels` device pixels (nil when unknown: only the 2560x1440 cap applies).
    static func captureSize(sourcePixels: PixelSize, viewerPixels: PixelSize?) -> PixelSize {
        let w = sourcePixels.width, h = sourcePixels.height
        guard w >= 2, h >= 2 else { return PixelSize(width: 2, height: 2) }
        let landscape = w >= h
        // Candidate scale factors as exact fractions num/den; the smallest one wins (max 1/1).
        var best = (num: 1, den: 1)
        func consider(_ num: Int, _ den: Int) {
            if num * best.den < best.num * den { best = (num, den) }
        }
        consider(landscape ? maxLongSide : maxShortSide, w)
        consider(landscape ? maxShortSide : maxLongSide, h)
        if let box = viewerPixels, box.width >= 2, box.height >= 2 {
            consider(box.width, w)
            consider(box.height, h)
        }
        // Integer arithmetic, so the constraining side lands exactly on its limit.
        func even(_ v: Int) -> Int { max(2, (v * best.num / best.den) & ~1) }
        return PixelSize(width: even(w), height: even(h))
    }

    /// The viewer's screen in device pixels (CSS size x dpr, rounded); nil when `hello` carried
    /// nothing usable.
    static func viewerPixelBox(_ viewer: ViewerInfo) -> PixelSize? {
        let dpr = viewer.dpr.isFinite && viewer.dpr > 0 ? min(viewer.dpr, 8) : 1
        guard viewer.width > 0, viewer.height > 0 else { return nil }
        let w = Int((Double(viewer.width) * dpr).rounded()), h = Int((Double(viewer.height) * dpr).rounded())
        guard w >= 2, h >= 2 else { return nil }
        return PixelSize(width: w, height: h)
    }

    /// Native pixel size of a display: its current mode's pixel size (2x its points on HiDPI).
    /// Never touches ScreenCaptureKit, so it cannot show the Screen Recording prompt.
    static func nativePixels(ofDisplay id: CGDirectDisplayID) -> PixelSize? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let size = PixelSize(width: mode.pixelWidth, height: mode.pixelHeight)
        return size.width >= 2 && size.height >= 2 ? size : nil
    }

    /// Legacy (one pixel per point, no viewer): the 2560x1440 cap applied to a point size.
    /// Kept for API compatibility; capture now uses `captureSize(sourcePixels:viewerPixels:)`.
    static func outputSize(forPoints points: CGSize) -> (width: Int, height: Int) {
        guard points.width.isFinite, points.height.isFinite else { return (2, 2) }
        let s = captureSize(sourcePixels: PixelSize(width: Int(points.width), height: Int(points.height)), viewerPixels: nil)
        return (s.width, s.height)
    }

    /// The synthetic source without a viewer box: its pixel size under the same cap.
    static func syntheticSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let s = captureSize(sourcePixels: PixelSize(width: width, height: height), viewerPixels: nil)
        return (s.width, s.height)
    }
}
