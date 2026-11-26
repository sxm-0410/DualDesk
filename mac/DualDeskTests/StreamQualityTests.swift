import CoreGraphics
import XCTest
@testable import DualDesk

/// The quality pass: capture geometry, bitrate policy, presets, H.264 profiles, diagnostics.
final class StreamQualityTests: XCTestCase {

    // MARK: Capture geometry: native pixels fitted into the viewer's pixel box

    private func size(_ w: Int, _ h: Int, viewer: (Int, Int)?) -> String {
        CaptureGeometry.captureSize(sourcePixels: PixelSize(width: w, height: h),
                                    viewerPixels: viewer.map { PixelSize(width: $0.0, height: $0.1) }).description
    }

    func testHiDPIMacBookIntoA1080pViewer() {
        // 14" MacBook Pro panel (3024x1964 px, 1512x982 pt) on a 1920x1080 dpr 1 screen: the
        // height limits, 3024 * 1080 / 1964 = 1662.9. Before: 1512x982 points, upscaled by the browser.
        XCTAssertEqual(size(3024, 1964, viewer: (1920, 1080)), "1662x1080")
        // The same viewer reported as 1536x864 CSS at dpr 1.25 (Windows at 125%).
        let box = CaptureGeometry.viewerPixelBox(ViewerInfo(width: 1536, height: 864, dpr: 1.25, name: "Windows"))
        XCTAssertEqual(box, PixelSize(width: 1920, height: 1080))
        XCTAssertEqual(CaptureGeometry.captureSize(sourcePixels: PixelSize(width: 3024, height: 1964), viewerPixels: box).description, "1662x1080")
    }

    func testOneToOneWhenTheDisplayMatchesTheViewer() {
        XCTAssertEqual(size(1920, 1080, viewer: (1920, 1080)), "1920x1080", "Extend with Match viewer screen")
        XCTAssertEqual(size(2560, 1440, viewer: (2560, 1440)), "2560x1440")
        XCTAssertEqual(size(1280, 720, viewer: (1280, 720)), "1280x720")
    }

    func testNeverUpscales() {
        XCTAssertEqual(size(1280, 720, viewer: (2560, 1440)), "1280x720")
        XCTAssertEqual(size(1512, 982, viewer: (3840, 2160)), "1512x982")
    }

    func testCappedAt2560x1440KeepingAspect() {
        XCTAssertEqual(size(3840, 2160, viewer: (3840, 2160)), "2560x1440")
        XCTAssertEqual(size(3024, 1964, viewer: (2560, 1600)), "2216x1440", "1440 rows decide: 3024 * 1440 / 1964")
        XCTAssertEqual(size(3024, 1964, viewer: nil), "2216x1440", "unknown viewer: only the cap")
        XCTAssertEqual(size(5120, 2160, viewer: nil), "2560x1080", "ultrawide: 2560 columns decide")
        XCTAssertEqual(size(2160, 3840, viewer: nil), "1440x2560", "portrait source: portrait cap")
    }

    func testOtherViewerShapes() {
        XCTAssertEqual(size(1920, 1080, viewer: (1366, 768)), "1364x768", "768 rows decide, 1365.3 -> even 1364")
        XCTAssertEqual(size(3024, 1964, viewer: (1170, 2532)), "1170x758", "portrait phone: width decides")
        XCTAssertEqual(size(3024, 1964, viewer: (2732, 2048)), "2216x1440", "iPad Pro: cap decides")
    }

    func testEvenSizesAndDegenerateInput() {
        XCTAssertEqual(size(1919, 1079, viewer: nil), "1918x1078")
        XCTAssertEqual(size(1, 1, viewer: nil), "2x2")
        XCTAssertEqual(size(0, 1080, viewer: (1920, 1080)), "2x2")
        XCTAssertEqual(size(1920, 1080, viewer: (0, 0)), "1920x1080", "an unusable box is ignored")
    }

    func testAspectRatioIsKept() {
        let sources = [(3024, 1964), (3456, 2234), (2880, 1864), (1920, 1200), (5120, 2880), (1440, 900)]
        let viewers = [(1920, 1080), (1366, 768), (2560, 1600), (1280, 800), (3840, 2160), (1170, 2532)]
        for (w, h) in sources {
            for (vw, vh) in viewers {
                let s = CaptureGeometry.captureSize(sourcePixels: PixelSize(width: w, height: h), viewerPixels: PixelSize(width: vw, height: vh))
                XCTAssertLessThanOrEqual(s.width, min(w, max(vw, 2), 2560))
                XCTAssertLessThanOrEqual(s.height, min(h, max(vh, 2), 1440))
                XCTAssertEqual(s.width % 2, 0)
                XCTAssertEqual(s.height % 2, 0)
                // Within the 2 px the even rounding may cost on each side.
                XCTAssertEqual(Double(s.width) / Double(s.height), Double(w) / Double(h),
                               accuracy: 3.0 / Double(s.height) * Double(w) / Double(h), "\(w)x\(h) -> \(s) for \(vw)x\(vh)")
            }
        }
    }

    func testViewerPixelBox() {
        func box(_ w: Int, _ h: Int, _ dpr: Double) -> PixelSize? {
            CaptureGeometry.viewerPixelBox(ViewerInfo(width: w, height: h, dpr: dpr, name: "x"))
        }
        XCTAssertEqual(box(1920, 1080, 1), PixelSize(width: 1920, height: 1080))
        XCTAssertEqual(box(1280, 800, 2), PixelSize(width: 2560, height: 1600))
        XCTAssertEqual(box(1440, 900, 1.5), PixelSize(width: 2160, height: 1350))
        XCTAssertEqual(box(1920, 1080, .nan), PixelSize(width: 1920, height: 1080), "bad dpr counts as 1")
        XCTAssertEqual(box(1920, 1080, 0), PixelSize(width: 1920, height: 1080))
        XCTAssertNil(box(0, 1080, 1))
    }

    func testSyntheticDisplaySourceIsSizedLikeADisplay() async throws {
        let fitted = SyntheticCapturer(width: 3024, height: 1964, fitsViewer: true)
        fitted.setViewerPixelBox(PixelSize(width: 1920, height: 1080))
        try await fitted.start(frameRate: 30)
        XCTAssertEqual(fitted.outputSize, CGSize(width: 1662, height: 1080))
        await fitted.stop()

        // Without --fit-viewer the synthetic source keeps its own size (cap only), as before.
        let plain = SyntheticCapturer(width: 3024, height: 1964)
        plain.setViewerPixelBox(PixelSize(width: 1920, height: 1080))
        try await plain.start(frameRate: 30)
        XCTAssertEqual(plain.outputSize, CGSize(width: 2216, height: 1440))
        await plain.stop()
    }

    // MARK: Bitrate policy and presets

    func testDefaultsAreTwentyMbpsAtSixtyFps() {
        let s = StreamSettings()
        XCTAssertEqual(s.bitrateMbps, 20)
        XCTAssertEqual(s.frameRate, 60)
        XCTAssertEqual(s.preset, .balanced)
        let plan = s.encodingPlan
        XCTAssertEqual(plan.maxBitrateBps, 20_000_000)
        XCTAssertEqual(plan.startBitrateBps, 20_000_000)
        XCTAssertEqual(plan.minBitrateBps, 3_000_000)
        XCTAssertTrue(plan.maintainResolution, "drop frames before resolution")
    }

    func testPresets() {
        let sharp = StreamSettings(preset: .sharp)
        XCTAssertEqual([sharp.bitrateMbps, Double(sharp.frameRate)], [25, 30])
        XCTAssertTrue(sharp.encodingPlan.maintainResolution)
        let balanced = StreamSettings(preset: .balanced)
        XCTAssertEqual(balanced, StreamSettings())
        let smooth = StreamSettings(preset: .smooth)
        XCTAssertEqual([smooth.bitrateMbps, Double(smooth.frameRate)], [20, 60])
        XCTAssertFalse(smooth.encodingPlan.maintainResolution, "smooth keeps the frame rate")
        XCTAssertEqual(QualityPreset.allCases.map { StreamSettings(preset: $0).preset }, [.sharp, .balanced, .smooth])

        var s = StreamSettings(preset: .smooth)
        s.setBitrate(mbps: 12)
        XCTAssertNil(s.preset)
        s.apply(.sharp)
        XCTAssertEqual(s, StreamSettings(preset: .sharp))
    }

    // MARK: H.264 profiles

    func testCodecOrderRanksMainAndHighBetweenConstrainedHighAndBaseline() {
        let caps: [CodecDescriptor] = [
            .init(name: "H264", parameters: ["profile-level-id": "42e01f", "packetization-mode": "1"]),
            .init(name: "H264", parameters: ["profile-level-id": "4d001f", "packetization-mode": "1"]),
            .init(name: "VP8"),
            .init(name: "H264", parameters: ["profile-level-id": "64001f", "packetization-mode": "1"]),
            .init(name: "H264", parameters: ["profile-level-id": "640c1f", "packetization-mode": "1"]),
            .init(name: "H264", parameters: ["profile-level-id": "f4001f", "packetization-mode": "1"]),
        ]
        XCTAssertEqual(CodecPreference.ordered(caps).map { $0.parameters["profile-level-id"] ?? $0.name },
                       ["640c1f", "64001f", "4d001f", "42e01f", "f4001f", "VP8"])
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "4d001f"), "4d0033")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "64001f"), "640033")
    }

    func testSPSProfileLevelIdIsReadFromAnnexB() {
        let mainSPS = Data([0, 0, 0, 1, 0x67, 0x4D, 0x40, 0x33, 0xAC, 0x34, 0, 0, 0, 1, 0x68, 0xEE])
        XCTAssertEqual(H264Bitstream.profileLevelId(inAnnexB: mainSPS), "4d4033")
        let withAUD = Data([0, 0, 0, 1, 0x09, 0xF0, 0, 0, 1, 0x67, 0x42, 0x00, 0x33, 0x99])
        XCTAssertEqual(H264Bitstream.profileLevelId(inAnnexB: withAUD), "420033", "3-byte start code after an AUD")
        let sliceOnly = Data([0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00])
        XCTAssertNil(H264Bitstream.profileLevelId(inAnnexB: sliceOnly))
        XCTAssertNil(H264Bitstream.profileLevelId(inAnnexB: Data([0, 0, 1, 0x67, 0x4D])), "truncated")
    }

    // MARK: Stats

    func testAverageQpFromQpSumDeltas() {
        func entries(qp: Double, frames: Double, ts: Double) -> [StatsEntry] {
            [StatsEntry(id: "OT", type: "outbound-rtp", timestampUs: ts, values: [
                "kind": .string("video"), "bytesSent": .number(ts), "qpSum": .number(qp), "framesEncoded": .number(frames),
            ])]
        }
        let a = StreamStatsParser.parse(entries(qp: 12_000, frames: 600, ts: 1_000_000), previous: nil)
        XCTAssertNil(a.stats?.averageQp)
        let b = StreamStatsParser.parse(entries(qp: 13_230, frames: 660, ts: 2_000_000), previous: a.sample)
        XCTAssertEqual(b.stats?.averageQp, 20.5)
    }

    // MARK: Test pattern

    func testTextPatternIsDeterministicAndPeriodic() {
        let a = TextTestPattern(width: 1280, height: 720)
        let b = TextTestPattern(width: 1280, height: 720)
        XCTAssertEqual(a.layout, b.layout)
        XCTAssertEqual(a.checksum(frame: 7), b.checksum(frame: 7), "same pixels from two renders")
        XCTAssertNotEqual(a.checksum(frame: 7), a.checksum(frame: 8), "every frame differs")
        XCTAssertEqual(a.checksum(frame: 7), a.checksum(frame: 7 + 65_536), "16-bit barcode, offsets periodic in 65536")
        XCTAssertTrue(a.staticPlane.allSatisfy { $0 >= 16 && $0 <= 235 }, "video range")
        XCTAssertEqual(a.layout.patchLevels.first, 16)
        XCTAssertEqual(a.layout.patchLevels.last, 235)
    }
}
