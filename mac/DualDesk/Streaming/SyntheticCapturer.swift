import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import WebRTC

/// What the synthetic source draws.
enum SyntheticPattern: String, Sendable, CaseIterable {
    /// Moving colour bars, a frame counter and a noise strip (`TestPattern`).
    case bars
    /// Deterministic text-heavy grayscale screen for quality measurement (`TextTestPattern`).
    case text
}

/// Animated test pattern with the same interface and frame format as ScreenCapturer: NV12 (`420v`)
/// IOSurface-backed buffers from a pool, host-clock timestamps, at the requested size and fps.
/// Eight colour bars scroll sideways (so every frame differs) over a band showing the frame
/// counter next to a strip of per-frame noise (keeps the encoder at its bitrate cap). Needs no
/// Screen Recording permission, so the whole pipeline can be tested headless.
final class SyntheticCapturer: RTCVideoCapturer, VideoCapturing, @unchecked Sendable {
    let pattern: SyntheticPattern
    /// When true the source behaves like a display whose native pixels are width x height: frames
    /// are sized by `CaptureGeometry.captureSize` for the viewer's pixel box, exactly as
    /// ScreenCapturer sizes a real display. When false (default) the requested size is kept (capped).
    let fitsViewer: Bool
    private let queue = DispatchQueue(label: "com.sxm.dualdesk.synthetic-capture", qos: .userInteractive)
    private let lock = NSLock()
    // Guarded by `lock`.
    private var _sourceSize: PixelSize
    private var _viewerBox: PixelSize?
    private var _size: (width: Int, height: Int)
    private var _pool: CVPixelBufferPool?
    private var _timer: DispatchSourceTimer?
    private var _frameRate = StreamSettings.defaultFrameRate
    private var _frameIndex: UInt64 = 0
    private var _text: TextTestPattern?

    var onStop: ((Error) -> Void)?

    var frameSink: RTCVideoCapturerDelegate? {
        get { delegate }
        set { delegate = newValue }
    }

    var outputSize: CGSize? {
        lock.withLock { CGSize(width: _size.width, height: _size.height) }
    }

    /// Frames generated so far.
    var framesGenerated: UInt64 { lock.withLock { _frameIndex } }

    init(width: Int, height: Int, pattern: SyntheticPattern = .bars, fitsViewer: Bool = false) {
        self.pattern = pattern
        self.fitsViewer = fitsViewer
        _sourceSize = PixelSize(width: width, height: height)
        _size = CaptureGeometry.syntheticSize(width: width, height: height)
        super.init()
    }

    func supports(_ source: StreamSource) -> Bool {
        if case .synthetic = source { return true }
        return false
    }

    func setViewerPixelBox(_ box: PixelSize?) {
        lock.withLock { _viewerBox = box }
    }

    func start(frameRate fps: Int) async throws {
        await stop()
        let size: (width: Int, height: Int) = lock.withLock {
            let s = CaptureGeometry.captureSize(sourcePixels: _sourceSize, viewerPixels: fitsViewer ? _viewerBox : nil)
            _size = (s.width, s.height)
            return _size
        }
        let pool = try Self.makePool(width: size.width, height: size.height)
        let text = pattern == .text ? TextTestPattern.shared(width: size.width, height: size.height) : nil
        lock.withLock {
            _pool = pool
            _text = text
            _frameRate = StreamSettings.snapFrameRate(fps)
        }
        startTimer()
    }

    func setFrameRate(_ fps: Int) async throws {
        let running: Bool = lock.withLock {
            _frameRate = StreamSettings.snapFrameRate(fps)
            return _timer != nil
        }
        if running { startTimer() }
    }

    func retarget(to source: StreamSource) async throws {
        guard case let .synthetic(w, h) = source else { throw CaptureError.unsupportedSource(source.description) }
        let fps = lock.withLock { () -> Int in
            _sourceSize = PixelSize(width: w, height: h)
            return _frameRate
        }
        try await start(frameRate: fps)
    }

    func stop() async {
        let timer: DispatchSourceTimer? = lock.withLock {
            let t = _timer
            _timer = nil
            _pool = nil
            return t
        }
        timer?.cancel()
    }

    // MARK: Frame generation (on `queue`)

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let fps = lock.withLock { _frameRate }
        let interval = DispatchTimeInterval.nanoseconds(Int(1_000_000_000 / fps))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.renderAndDeliver() }
        let old: DispatchSourceTimer? = lock.withLock {
            let o = _timer
            _timer = timer
            return o
        }
        old?.cancel()
        timer.resume()
    }

    private func renderAndDeliver() {
        let next: (CVPixelBufferPool, UInt64, TextTestPattern?)? = lock.withLock {
            guard let pool = _pool, _timer != nil else { return nil }
            _frameIndex += 1
            return (pool, _frameIndex, _text)
        }
        guard let (pool, index, text) = next else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let pb = out else { return }
        if let text {
            text.draw(into: pb, frame: index)
        } else {
            TestPattern.draw(into: pb, frame: index)
        }
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CapturedFrame.deliver(pb, timeStampNs: CapturedFrame.hostTimeNs(), from: self)
    }

    private static func makePool(width: Int, height: Int) throws -> CVPixelBufferPool {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 6]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw CaptureError.pixelBufferPool(status) }
        return pool
    }
}

/// Draws the test pattern straight into an NV12 buffer (BT.709, video range). Each frame costs a
/// few row copies: one luma row and one chroma row are built, then copied down the bars area.
enum TestPattern {
    // White, yellow, cyan, green, magenta, red, blue, black (BT.709 video range Y, Cb, Cr).
    static let bars: [(y: UInt8, cb: UInt8, cr: UInt8)] = [
        (235, 128, 128), (219, 16, 138), (188, 154, 16), (173, 42, 26),
        (78, 214, 230), (63, 102, 240), (32, 240, 118), (16, 128, 128),
    ]
    static let bandLuma: UInt8 = 40
    static let textLuma: UInt8 = 235
    /// Pixels the bars move per frame, as a fraction of the width (a full cycle every 240 frames).
    static let cycleFrames = 240

    // 3x5 digit glyphs, rows top to bottom, 3 bits per row (bit 2 = left column).
    static let glyphs: [[UInt8]] = [
        [7, 5, 5, 5, 7], [2, 6, 2, 2, 7], [7, 1, 7, 4, 7], [7, 1, 7, 1, 7], [5, 5, 7, 1, 1],
        [7, 4, 7, 1, 7], [7, 4, 7, 5, 7], [7, 1, 1, 1, 1], [7, 5, 7, 5, 7], [7, 5, 7, 1, 7],
    ]

    static func draw(into pb: CVPixelBuffer, frame: UInt64) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let width = CVPixelBufferGetWidthOfPlane(pb, 0)
        let height = CVPixelBufferGetHeightOfPlane(pb, 0)
        guard width >= 16, height >= 16,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cHeight = CVPixelBufferGetHeightOfPlane(pb, 1)

        let barsHeight = (height * 3 / 4) & ~1
        let barWidth = max(1, width / bars.count)
        let offset = Int(frame % UInt64(cycleFrames)) * width / cycleFrames

        // One luma row and one interleaved CbCr row for the bars, copied down.
        var yRow = [UInt8](repeating: 0, count: width)
        var cRow = [UInt8](repeating: 128, count: width & ~1)
        for x in 0..<width {
            let bar = bars[((x + offset) / barWidth) % bars.count]
            yRow[x] = bar.y
            if x & 1 == 0, x + 1 < cRow.count {
                cRow[x] = bar.cb
                cRow[x + 1] = bar.cr
            }
        }
        yRow.withUnsafeBufferPointer { row in
            for y in 0..<barsHeight { (yBase + y * yStride).update(from: row.baseAddress!, count: width) }
        }
        cRow.withUnsafeBufferPointer { row in
            for y in 0..<(barsHeight / 2) { (cBase + y * cStride).update(from: row.baseAddress!, count: row.count) }
        }
        // Dark neutral band with the frame counter.
        for y in barsHeight..<height { memset(yBase + y * yStride, Int32(bandLuma), width) }
        for y in (barsHeight / 2)..<cHeight { memset(cBase + y * cStride, 128, width & ~1) }

        // Right half of the band: fresh noise every frame, worst-case detail like scrolling text,
        // so the encoder runs at its bitrate cap instead of idling on flat bars.
        var seed = frame &* 0x9E37_79B9_7F4A_7C15 | 1
        let noiseX = (width / 2) & ~7
        for y in barsHeight..<height {
            let row = UnsafeMutableRawPointer(yBase + y * yStride + noiseX)
            var x = 0
            while x + 8 <= width - noiseX {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                row.storeBytes(of: seed, toByteOffset: x, as: UInt64.self)
                x += 8
            }
        }

        let digits = Array(String(frame)).compactMap { $0.wholeNumberValue }
        let bandHeight = height - barsHeight
        let scale = max(1, bandHeight / 8)
        var x0 = scale * 2
        let y0 = barsHeight + (bandHeight - 5 * scale) / 2
        for d in digits {
            for (row, bits) in glyphs[d].enumerated() {
                for col in 0..<3 where bits & (4 >> UInt8(col)) != 0 {
                    let px = x0 + col * scale, py = y0 + row * scale
                    guard px + scale <= width, py + scale <= height else { continue }
                    for yy in py..<(py + scale) { memset(yBase + yy * yStride + px, Int32(textLuma), scale) }
                }
            }
            x0 += scale * 4
        }
    }
}
