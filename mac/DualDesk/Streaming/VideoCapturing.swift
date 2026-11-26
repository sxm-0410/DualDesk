import CoreGraphics
import CoreMedia
import CoreVideo
import WebRTC

/// Screen Recording (TCC) permission. Checking never prompts; only `request()` can, and DualDesk
/// calls it solely from an explicit user action (`StreamEngine.requestPermission()`), never on its
/// own and never in automated tests.
enum ScreenRecordingPermission {
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt the first time; afterwards macOS only lists the app in System
    /// Settings > Privacy & Security > Screen & System Audio Recording. A grant takes effect after
    /// the app is relaunched. Returns whether access is granted right now.
    @discardableResult
    static func request() -> Bool { CGRequestScreenCaptureAccess() }
}

enum CaptureError: Error, Equatable, CustomStringConvertible {
    case permissionDenied
    case displayNotFound(CGDirectDisplayID)
    case unsupportedSource(String)
    case pixelBufferPool(Int32)
    case notRunning

    var description: String {
        switch self {
        case .permissionDenied: return "Screen Recording permission is not granted"
        case .displayNotFound(let id): return "display \(id) is not available for capture"
        case .unsupportedSource(let s): return "this capturer cannot switch to \(s)"
        case .pixelBufferPool(let status): return "could not create a pixel buffer pool (CVReturn \(status))"
        case .notRunning: return "capture is not running"
        }
    }
}

/// A frame source feeding one WebRTC video source (`RTCVideoSource`, set as `frameSink`).
///
/// Control calls (start, stop, retarget, setFrameRate) must not overlap; StreamEngine runs them
/// one at a time. Frames are delivered on the capturer's own serial queue as `RTCVideoFrame`s
/// wrapping NV12 (`420v`) IOSurface-backed `CVPixelBuffer`s, timestamped on the host clock
/// (mach absolute time, the clock WebRTC uses).
protocol VideoCapturing: AnyObject {
    /// Where frames go. Held weakly (it is `RTCVideoCapturer.delegate`).
    var frameSink: RTCVideoCapturerDelegate? { get set }
    /// Called on the main queue when capture stops by itself after a successful start
    /// (for example the display was removed).
    var onStop: ((Error) -> Void)? { get set }
    /// Pixel size of the frames being delivered, once known.
    var outputSize: CGSize? { get }

    func start(frameRate: Int) async throws
    func setFrameRate(_ fps: Int) async throws
    /// True when `retarget(to:)` can switch to `source` without replacing this capturer.
    func supports(_ source: StreamSource) -> Bool
    /// Switch what is captured, keeping the frame sink (the peer connection is untouched).
    func retarget(to source: StreamSource) async throws
    func stop() async
    /// The viewer's screen in device pixels (`CaptureGeometry.viewerPixelBox`). A display source
    /// is then captured at `CaptureGeometry.captureSize(sourcePixels:viewerPixels:)`. Set before
    /// `start`; it also applies to later `retarget(to:)` calls. Default: ignored.
    func setViewerPixelBox(_ box: PixelSize?)
}

extension VideoCapturing {
    func setViewerPixelBox(_ box: PixelSize?) {}
}

/// Shared frame hand-off for both capturers.
enum CapturedFrame {
    /// Host-clock time in nanoseconds (same clock as `CMClockGetHostTimeClock` and SCK's PTS).
    static func hostTimeNs() -> Int64 {
        Int64(CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) * 1_000_000_000)
    }

    static func timeNs(_ time: CMTime) -> Int64 {
        Int64(CMTimeGetSeconds(time) * 1_000_000_000)
    }

    static func deliver(_ pixelBuffer: CVPixelBuffer, timeStampNs: Int64, from capturer: RTCVideoCapturer) {
        let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: timeStampNs)
        capturer.delegate?.capturer(capturer, didCapture: frame)
    }
}
