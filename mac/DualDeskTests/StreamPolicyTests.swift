import CoreGraphics
import XCTest
@testable import DualDesk

/// Pure streaming policy: settings mapping, capture sizes, codec order, H.264 level, SDP and stats parsing.
final class StreamPolicyTests: XCTestCase {

    // MARK: Bitrate / frame-rate mapping (F9)

    func testBitrateIsClampedToQualityRange() {
        XCTAssertEqual(StreamSettings(bitrateMbps: 3).bitrateMbps, 4)
        XCTAssertEqual(StreamSettings(bitrateMbps: 30).bitrateMbps, 25)
        XCTAssertEqual(StreamSettings(bitrateMbps: 12.5).bitrateMbps, 12.5)
        XCTAssertEqual(StreamSettings(bitrateMbps: .nan).bitrateMbps, StreamSettings.defaultBitrateMbps)
        var s = StreamSettings()
        s.setBitrate(mbps: -1)
        XCTAssertEqual(s.bitrateMbps, 4)
    }

    func testFrameRateSnapsToThirtyOrSixty() {
        XCTAssertEqual(StreamSettings(frameRate: 30).frameRate, 30)
        XCTAssertEqual(StreamSettings(frameRate: 60).frameRate, 60)
        XCTAssertEqual(StreamSettings(frameRate: 24).frameRate, 30)
        XCTAssertEqual(StreamSettings(frameRate: 45).frameRate, 30)
        XCTAssertEqual(StreamSettings(frameRate: 46).frameRate, 60)
        XCTAssertEqual(StreamSettings(frameRate: 120).frameRate, 60)
        XCTAssertEqual(StreamSettings().frameRate, 60)
    }

    func testEncodingPlanMapsToSenderParameters() {
        let plan = StreamSettings(bitrateMbps: 8, frameRate: 30).encodingPlan
        XCTAssertEqual(plan.maxBitrateBps, 8_000_000)
        XCTAssertEqual(plan.maxFramerate, 30)
        XCTAssertEqual(plan.startBitrateBps, 8_000_000, "BWE starts at the cap")
        XCTAssertEqual(plan.minBitrateBps, 2_000_000, "floor: a quarter of the cap")
        XCTAssertTrue(plan.maintainResolution)
        XCTAssertEqual(plan.scaleResolutionDownBy, 1)
        let low = StreamSettings(bitrateMbps: 4, frameRate: 60).encodingPlan
        XCTAssertEqual(low.startBitrateBps, 4_000_000)
        XCTAssertEqual(low.minBitrateBps, 1_000_000)
        let high = StreamSettings(bitrateMbps: 25).encodingPlan
        XCTAssertEqual(high.startBitrateBps, 25_000_000)
        XCTAssertEqual(high.minBitrateBps, 3_000_000, "floor capped at 3 Mbps")
        XCTAssertEqual(StreamSettings(bitrateMbps: 12.5).encodingPlan.maxBitrateBps, 12_500_000)
    }

    func testStateDescriptions() {
        XCTAssertEqual(StreamState.streaming(codec: "H264", fps: 60, bitrateMbps: 12).description,
                       "streaming(codec=H264,fps=60,bitrateMbps=12)")
        XCTAssertEqual(StreamState.streaming(codec: "VP8", fps: 30, bitrateMbps: 12.5).description,
                       "streaming(codec=VP8,fps=30,bitrateMbps=12.5)")
        XCTAssertEqual(StreamState.needsScreenRecordingPermission.description, "needsScreenRecordingPermission")
    }

    // MARK: Capture geometry (points in, pixels out, 1x, <= 2560x1440)

    func testCaptureIsOnePixelPerPointCappedAt1440p() {
        func size(_ w: CGFloat, _ h: CGFloat) -> [Int] {
            let s = CaptureGeometry.outputSize(forPoints: CGSize(width: w, height: h))
            return [s.width, s.height]
        }
        XCTAssertEqual(size(1920, 1080), [1920, 1080])
        XCTAssertEqual(size(2560, 1440), [2560, 1440])
        XCTAssertEqual(size(1512, 982), [1512, 982], "MacBook Pro 14\" default: points, not its 3024x1964 pixels")
        XCTAssertEqual(size(1800, 1169), [1800, 1168], "even for 4:2:0")
        XCTAssertEqual(size(3008, 1692), [2560, 1440], "larger desktops scale down to fit")
        XCTAssertEqual(size(3440, 1440), [2560, 1070], "ultrawide keeps its aspect ratio")
        XCTAssertEqual(size(1440, 2560), [1440, 2560], "portrait: long side 2560, short side 1440")
        XCTAssertEqual(size(0, 0), [2, 2])
        let synthetic = CaptureGeometry.syntheticSize(width: 3840, height: 2160)
        XCTAssertEqual([synthetic.width, synthetic.height], [2560, 1440])
    }

    // MARK: Codec preference

    func testCodecOrderPrefersH264ThenVP8AndDropsTheRest() {
        let caps: [CodecDescriptor] = [
            .init(name: "VP8"),
            .init(name: "rtx"),
            .init(name: "VP9", parameters: ["profile-id": "0"]),
            .init(name: "H264", parameters: ["profile-level-id": "42e01f", "packetization-mode": "0"]),
            .init(name: "H264", parameters: ["profile-level-id": "42e01f", "packetization-mode": "1"]),
            .init(name: "H264", parameters: ["profile-level-id": "640c1f", "packetization-mode": "1"]),
            .init(name: "AV1"),
            .init(name: "H265"),
            .init(name: "red"),
            .init(name: "ulpfec"),
            .init(name: "flexfec-03"),
        ]
        let ordered = CodecPreference.ordered(caps)
        XCTAssertEqual(ordered.map { $0.name + ($0.parameters["profile-level-id"].map { "/" + $0 } ?? "")
                           + ($0.parameters["packetization-mode"].map { "/pm" + $0 } ?? "") },
                       ["H264/640c1f/pm1", "H264/42e01f/pm1", "H264/42e01f/pm0", "VP8", "rtx", "red", "ulpfec"])
    }

    func testCodecOrderWithoutH264FallsBackToVP8() {
        let ordered = CodecPreference.ordered([.init(name: "VP9"), .init(name: "VP8"), .init(name: "rtx")])
        XCTAssertEqual(ordered.map(\.name), ["VP8", "rtx"])
    }

    func testH264LevelIsRaisedForTheEncoderOnly() {
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "42e01f"), "42e033")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "640c1f"), "640c33")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "640c34"), "640c34", "5.2 is already enough")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "42e00a"), "42e033")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "xyz"), "xyz")
        XCTAssertEqual(H264ProfileLevel.raisingLevel(of: "42e01"), "42e01")
        let p = H264ProfileLevel.encoderParameters(["profile-level-id": "42e01f", "packetization-mode": "1"])
        XCTAssertEqual(p, ["profile-level-id": "42e033", "packetization-mode": "1"])
        XCTAssertEqual(H264ProfileLevel.encoderParameters([:]), [:])
    }

    // MARK: SDP inspection

    static let answer = """
    v=0\r
    o=- 1 2 IN IP4 127.0.0.1\r
    s=-\r
    t=0 0\r
    a=group:BUNDLE 0\r
    m=video 9 UDP/TLS/RTP/SAVPF 102 103 96 97\r
    c=IN IP4 0.0.0.0\r
    a=mid:0\r
    a=recvonly\r
    a=rtpmap:102 H264/90000\r
    a=fmtp:102 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r
    a=rtpmap:103 rtx/90000\r
    a=fmtp:103 apt=102\r
    a=rtpmap:96 VP8/90000\r
    a=rtpmap:97 rtx/90000\r
    a=fmtp:97 apt=96\r

    """

    func testSDPInspectorReadsNegotiatedCodec() {
        XCTAssertEqual(SDPInspector.mediaKinds(in: Self.answer), ["video"])
        XCTAssertEqual(SDPInspector.videoDirection(in: Self.answer), "recvonly")
        XCTAssertEqual(SDPInspector.videoCodecs(in: Self.answer).map(\.name), ["H264", "rtx", "VP8", "rtx"])
        let primary = SDPInspector.primaryVideoCodec(in: Self.answer)
        XCTAssertEqual(primary?.name, "H264")
        XCTAssertEqual(primary?.payloadType, 102)
        XCTAssertEqual(primary?.fmtp, "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f")
        let vp8Only = Self.answer.replacingOccurrences(of: "102 103 96 97", with: "96 97")
        XCTAssertEqual(SDPInspector.primaryVideoCodec(in: vp8Only)?.name, "VP8")
        XCTAssertNil(SDPInspector.primaryVideoCodec(in: "v=0\r\n"))
    }

    // MARK: Stats

    private func entries(bytes: Double, ts: Double) -> [StatsEntry] {
        [
            StatsEntry(id: "OT1", type: "outbound-rtp", timestampUs: ts, values: [
                "kind": .string("video"), "codecId": .string("C1"), "mediaSourceId": .string("S1"),
                "bytesSent": .number(bytes), "framesPerSecond": .number(59.5), "frameWidth": .number(1920),
                "frameHeight": .number(1080), "encoderImplementation": .string("VideoToolbox"),
                "powerEfficientEncoder": .bool(true), "framesEncoded": .number(600),
                "qualityLimitationReason": .string("none"), "targetBitrate": .number(12_000_000),
            ]),
            StatsEntry(id: "C1", type: "codec", timestampUs: ts, values: [
                "mimeType": .string("video/H264"), "sdpFmtpLine": .string("packetization-mode=1;profile-level-id=42e01f"),
            ]),
            StatsEntry(id: "S1", type: "media-source", timestampUs: ts, values: ["framesPerSecond": .number(60)]),
            StatsEntry(id: "P1", type: "candidate-pair", timestampUs: ts, values: [
                "nominated": .bool(true), "state": .string("succeeded"),
                "currentRoundTripTime": .number(0.0012), "availableOutgoingBitrate": .number(30_000_000),
            ]),
            StatsEntry(id: "IA", type: "inbound-rtp", timestampUs: ts, values: ["kind": .string("video")]),
        ]
    }

    func testStatsParserReadsOutboundVideoAndComputesBitrate() {
        let first = StreamStatsParser.parse(entries(bytes: 1_000_000, ts: 1_000_000), previous: nil)
        XCTAssertNil(first.stats?.bitrateBps, "no bitrate without a previous sample")
        XCTAssertEqual(first.stats?.codec, "H264")
        XCTAssertEqual(first.stats?.encoderImplementation, "VideoToolbox")
        XCTAssertEqual(first.stats?.frameWidth, 1920)
        XCTAssertEqual(first.stats?.frameHeight, 1080)
        XCTAssertEqual(first.stats?.framesPerSecond, 59.5)
        XCTAssertEqual(first.stats?.captureFramesPerSecond, 60)
        XCTAssertEqual(first.stats?.powerEfficientEncoder, true)
        XCTAssertEqual(first.stats?.roundTripTimeMs, 1.2)
        XCTAssertEqual(first.stats?.availableOutgoingBitrateBps, 30_000_000)

        let second = StreamStatsParser.parse(entries(bytes: 2_500_000, ts: 2_000_000), previous: first.sample)
        XCTAssertEqual(second.stats?.bitrateBps, 12_000_000) // 1.5 MB in 1 s
        XCTAssertEqual(second.sample, StatsSample(bytesSent: 2_500_000, timestampUs: 2_000_000))
    }

    func testStatsParserWithoutOutboundVideo() {
        let r = StreamStatsParser.parse([StatsEntry(id: "x", type: "transport", timestampUs: 1, values: [:])], previous: nil)
        XCTAssertNil(r.stats)
        XCTAssertNil(r.sample)
    }

    // MARK: Test harness arguments

    func testHarnessArguments() throws {
        let o = try StreamTestHarness.parse(["DualDesk", "--stream-test", "--service", "http://127.0.0.1:8787",
                                             "--synthetic", "1920x1080", "--fps", "60", "-NSDocumentRevisionsDebugMode", "YES"])
        XCTAssertEqual(o.service.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(o.synthetic?.width, 1920)
        XCTAssertEqual(o.synthetic?.height, 1080)
        XCTAssertEqual(o.fps, 60)
        XCTAssertNil(o.display)
        XCTAssertTrue(StreamTestHarness.isRequested(["x", "--stream-test"]))
        XCTAssertFalse(StreamTestHarness.isRequested(["x"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(["x", "--stream-test"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(["x", "--stream-test", "--service", "ftp://a"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(["x", "--stream-test", "--service", "http://a", "--fps", "45"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(["x", "--stream-test", "--service", "http://a", "--synthetic", "big"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(["x", "--stream-test", "--service", "http://a", "--bogus"]))
        let real = try StreamTestHarness.parse(["x", "--stream-test", "--service", "https://a.example", "--display", "5"])
        XCTAssertNil(real.synthetic)
        XCTAssertEqual(real.display, 5)
        XCTAssertFalse(real.requestScreenRecording)
        XCTAssertTrue(try StreamTestHarness.parse(["x", "--stream-test", "--request-screen-recording"]).requestScreenRecording)
    }

    func testHarnessExtendArguments() throws {
        let base = ["x", "--stream-test", "--service", "http://127.0.0.1:8787"]
        let d = try StreamTestHarness.parse(base + ["--extend"])
        XCTAssertTrue(d.extend)
        XCTAssertEqual(d.resolution, .matchViewer)
        XCTAssertEqual(d.placement, .right)
        XCTAssertEqual(d.alignment, .center)
        XCTAssertFalse(d.hiDPI)
        XCTAssertNil(d.controlFile)
        XCTAssertFalse(try StreamTestHarness.parse(base).extend)

        let o = try StreamTestHarness.parse(base + ["--extend", "--size", "1600x900", "--placement", "Left",
                                                   "--alignment", "end", "--hidpi", "--control-file", "/tmp/ctl"])
        XCTAssertEqual(o.resolution, .preset(.p900))
        XCTAssertEqual(o.placement, .left)
        XCTAssertEqual(o.alignment, .end)
        XCTAssertTrue(o.hiDPI)
        XCTAssertEqual(o.controlFile, "/tmp/ctl")
        XCTAssertEqual(try StreamTestHarness.parse(base + ["--extend", "--size", "1280x720", "--match-viewer"]).resolution,
                       .matchViewer, "the last resolution flag wins")

        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--placement", "left"]), "display flags need --extend")
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--hidpi"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--extend", "--size", "1366x768"]), "presets only")
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--extend", "--placement", "diagonal"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--extend", "--alignment", "middle"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--extend", "--synthetic", "1920x1080"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--extend", "--display", "1"]))
        XCTAssertThrowsError(try StreamTestHarness.parse(base + ["--control-file"]))
    }
}
