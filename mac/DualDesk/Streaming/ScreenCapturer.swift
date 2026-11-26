import CoreGraphics
import CoreMedia
import CoreVideo
import os
import ScreenCaptureKit
import WebRTC

/// ScreenCaptureKit capture of one display into WebRTC (F5 Mirror, and Extend's virtual display).
///
/// Frames are NV12 (`420v`) IOSurface-backed pixel buffers sized by `CaptureGeometry.captureSize`:
/// the display's NATIVE pixels (a HiDPI display's 2x backing store, `captureResolution = .best`)
/// fitted into the viewer's pixel box, never upscaled, at most 2560x1440. ScreenCaptureKit does
/// the scaling on the GPU. The buffers go to WebRTC untouched and reach the VideoToolbox encoder
/// without a copy.
///
/// `retarget(to:)` restarts only the SCStream; the frame sink (the peer connection's video source)
/// stays, so the viewer keeps its connection while capture switches displays.
final class ScreenCapturer: RTCVideoCapturer, VideoCapturing, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// SCK only delivers frames when the screen changes. After this long without one, the last
    /// frame is sent again (about 2 fps while idle), so a viewer that lost a packet or asked for
    /// a keyframe is not left on a frozen or black picture until something moves.
    static let idleRepeatInterval: TimeInterval = 0.5
    /// Surfaces in SCK's pool. Small (latency comes from the handler, not the pool), with room
    /// for the one buffer kept for idle repeats and the frames VideoToolbox has in flight.
    static let queueDepth = 4

    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "capture")

    /// One successful capture start, for diagnostics.
    struct StartReport: Sendable, CustomStringConvertible {
        let displayID: CGDirectDisplayID
        /// The display's native pixels and the frame size asked of ScreenCaptureKit.
        let nativePixels: PixelSize
        let frameSize: PixelSize
        /// SCShareableContent queries until the display was listed (1 = at once) and the time they took.
        let lookups: Int
        let lookupMs: Int
        let startMs: Int

        var description: String {
            "display(\(displayID)) native=\(nativePixels) frame=\(frameSize) lookups=\(lookups) lookupMs=\(lookupMs) startMs=\(startMs)"
        }
    }

    /// Called after every successful `start` (any thread). The headless harness prints it as `CAPTURE=`.
    static var onStart: (@Sendable (StartReport) -> Void)? {
        get { hookLock.withLock { _onStart } }
        set { hookLock.withLock { _onStart = newValue } }
    }
    private static let hookLock = NSLock()
    private nonisolated(unsafe) static var _onStart: (@Sendable (StartReport) -> Void)?

    /// Waits between SCShareableContent queries for a display that is not listed yet. A display
    /// DualDesk has just created (Extend) can take a moment to show up there; about 3.5 s in all.
    static let lookupBackoffMs = [50, 100, 200, 400, 800, 1000, 1000]

    private let sampleQueue = DispatchQueue(label: "com.sxm.dualdesk.screen-capture", qos: .userInteractive)
    private let lock = NSLock()
    // Guarded by `lock` (read on the sample queue).
    private var _stream: SCStream?
    private var _lastBuffer: CVPixelBuffer?
    private var _lastDeliveryNs: Int64 = 0
    private var _outputSize: CGSize?
    private var _viewerBox: PixelSize?
    // Touched only by control calls, which StreamEngine serialises.
    private(set) var displayID: CGDirectDisplayID
    private var frameRate = StreamSettings.defaultFrameRate
    private var configuration: SCStreamConfiguration?
    private var repeatTimer: DispatchSourceTimer?

    var onStop: ((Error) -> Void)?

    var frameSink: RTCVideoCapturerDelegate? {
        get { delegate }
        set { delegate = newValue }
    }

    var outputSize: CGSize? { lock.withLock { _outputSize } }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init()
    }

    func supports(_ source: StreamSource) -> Bool {
        if case .display = source { return true }
        return false
    }

    func setViewerPixelBox(_ box: PixelSize?) {
        lock.withLock { _viewerBox = box }
    }

    func start(frameRate fps: Int) async throws {
        await stop()
        frameRate = StreamSettings.snapFrameRate(fps)
        // SCShareableContent shows the system prompt when access is missing: never reach it then.
        guard ScreenRecordingPermission.isGranted else { throw CaptureError.permissionDenied }
        let began = Date()
        let (display, lookups) = try await findDisplay(displayID)
        let lookupMs = Int(Date().timeIntervalSince(began) * 1000)
        // SCDisplay width/height are points; the display mode knows the backing pixels.
        let points = PixelSize(width: display.width, height: display.height)
        let native = CaptureGeometry.nativePixels(ofDisplay: displayID) ?? points
        let size = CaptureGeometry.captureSize(sourcePixels: native, viewerPixels: lock.withLock { _viewerBox })
        let config = Self.makeConfiguration(width: size.width, height: size.height, fps: frameRate)
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        lock.withLock {
            _stream = stream
            _lastBuffer = nil
            _outputSize = CGSize(width: size.width, height: size.height)
        }
        configuration = config
        do {
            try await stream.startCapture()
        } catch {
            lock.withLock { if _stream === stream { _stream = nil } }
            throw error
        }
        startRepeatTimer()
        Self.log.info("capturing display \(self.displayID) (\(native.description, privacy: .public) px) at \(size.width)x\(size.height) px, \(self.frameRate) fps")
        let report = StartReport(displayID: displayID, nativePixels: native, frameSize: size, lookups: lookups,
                                 lookupMs: lookupMs, startMs: Int(Date().timeIntervalSince(began) * 1000))
        Self.onStart?(report)
    }

    /// A display DualDesk just created (Extend) can take a moment to appear in SCShareableContent:
    /// query again with growing waits (`lookupBackoffMs`). Returns the display and the query count.
    private func findDisplay(_ id: CGDirectDisplayID) async throws -> (SCDisplay, Int) {
        var lookups = 0
        for wait in Self.lookupBackoffMs + [0] {
            lookups += 1
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == id }) { return (display, lookups) }
            // Gone for good (removed meanwhile): no point waiting.
            guard wait > 0, DisplayList.activeIDs().contains(id) else { break }
            try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
        }
        throw CaptureError.displayNotFound(id)
    }

    func setFrameRate(_ fps: Int) async throws {
        frameRate = StreamSettings.snapFrameRate(fps)
        guard let stream = lock.withLock({ _stream }), let config = configuration else { return }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        try await stream.updateConfiguration(config)
    }

    func retarget(to source: StreamSource) async throws {
        guard case .display(let id) = source else { throw CaptureError.unsupportedSource(source.description) }
        displayID = id
        try await start(frameRate: frameRate)
    }

    func stop() async {
        repeatTimer?.cancel()
        repeatTimer = nil
        let stream: SCStream? = lock.withLock {
            let s = _stream
            _stream = nil
            _lastBuffer = nil
            return s
        }
        guard let stream else { return }
        try? await stream.stopCapture()
        try? stream.removeStreamOutput(self, type: .screen)
    }

    static func makeConfiguration(width: Int, height: Int, fps: Int) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.queueDepth = queueDepth
        c.showsCursor = true
        c.capturesAudio = false
        // Render from the backing store (2x on HiDPI), not the 1x point grid, then scale to
        // width x height: a 1662x1080 frame of a 3024x1964 display carries real detail.
        c.captureResolution = .best
        return c
    }

    // MARK: SCStreamOutput / SCStreamDelegate (sample queue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer), Self.isComplete(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ts = CapturedFrame.timeNs(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let current: Bool = lock.withLock {
            guard _stream === stream else { return false }
            _lastBuffer = pixelBuffer
            _lastDeliveryNs = ts
            return true
        }
        if current { CapturedFrame.deliver(pixelBuffer, timeStampNs: ts, from: self) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let current: Bool = lock.withLock {
            guard _stream === stream else { return false }
            _stream = nil
            _lastBuffer = nil
            return true
        }
        guard current else { return }
        Self.log.error("capture of display \(self.displayID) stopped: \(error.localizedDescription)")
        DispatchQueue.main.async { self.onStop?(error) }
    }

    /// Only `.complete` frames carry new pixels (`.idle` means unchanged, `.blank`/`.suspended` none).
    private static func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    private func startRepeatTimer() {
        repeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        let interval = Self.idleRepeatInterval
        timer.schedule(deadline: .now() + interval, repeating: interval / 2, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.repeatIfIdle() }
        timer.resume()
        repeatTimer = timer
    }

    private func repeatIfIdle() {
        let now = CapturedFrame.hostTimeNs()
        let idleNs = Int64(Self.idleRepeatInterval * 1_000_000_000)
        let buffer: CVPixelBuffer? = lock.withLock {
            guard _stream != nil, let b = _lastBuffer, now - _lastDeliveryNs >= idleNs else { return nil }
            _lastDeliveryNs = now
            return b
        }
        if let buffer { CapturedFrame.deliver(buffer, timeStampNs: now, from: self) }
    }
}
