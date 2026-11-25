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

/// F9: 30 or 60 fps, quality about 4 to 25 Mbps.
struct StreamSettings: Equatable, Sendable {
    static let bitrateRangeMbps: ClosedRange<Double> = 4...25
    static let supportedFrameRates = [30, 60]
    static let defaultBitrateMbps: Double = 12
    static let defaultFrameRate = 60
    /// WebRTC's bandwidth estimate starts here instead of its 300 kbps default, so a LAN
    /// stream is sharp within a second or two. Never above the configured cap.
    static let startBitrateCapBps = 4_000_000

    private(set) var bitrateMbps: Double
    private(set) var frameRate: Int

    init(bitrateMbps: Double = defaultBitrateMbps, frameRate: Int = defaultFrameRate) {
        self.bitrateMbps = Self.clampBitrate(bitrateMbps)
        self.frameRate = Self.snapFrameRate(frameRate)
    }

    mutating func setBitrate(mbps: Double) { bitrateMbps = Self.clampBitrate(mbps) }
    mutating func setFrameRate(_ fps: Int) { frameRate = Self.snapFrameRate(fps) }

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

    var encodingPlan: VideoEncodingPlan {
        VideoEncodingPlan(maxBitrateBps: maxBitrateBps, maxFramerate: frameRate, startBitrateBps: startBitrateBps)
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
    /// lowering the resolution (RTCDegradationPreferenceMaintainResolution).
    var maintainResolution = true
    /// Never let WebRTC scale the captured frame down on its own.
    var scaleResolutionDownBy: Double = 1
}

/// Output frame sizes. Display width/height are POINTS. DualDesk captures one pixel per point
/// (1x) even on a HiDPI display, so ScreenCaptureKit downscales the 2x framebuffer, and never
/// encodes more than 2560x1440 pixels (H.264 level 5.1 at 60 fps; any receiver decodes it).
enum CaptureGeometry {
    static let maxLongSide = 2560
    static let maxShortSide = 1440

    /// Pixel size to request from ScreenCaptureKit for a display that is `points` big.
    static func outputSize(forPoints points: CGSize) -> (width: Int, height: Int) {
        fit(width: Double(points.width), height: Double(points.height))
    }

    /// The synthetic source gets the same limits as a display.
    static func syntheticSize(width: Int, height: Int) -> (width: Int, height: Int) {
        fit(width: Double(width), height: Double(height))
    }

    private static func fit(width: Double, height: Double) -> (width: Int, height: Int) {
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return (2, 2) }
        let landscape = width >= height
        let maxW = Double(landscape ? maxLongSide : maxShortSide)
        let maxH = Double(landscape ? maxShortSide : maxLongSide)
        let scale = min(1, maxW / width, maxH / height)
        // NV12 (4:2:0) needs even dimensions.
        func even(_ v: Double) -> Int { max(2, Int((v * scale).rounded(.down)) & ~1) }
        return (even(width), even(height))
    }
}
