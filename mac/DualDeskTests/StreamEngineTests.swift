import CoreGraphics
import CoreVideo
import XCTest
import WebRTC
@testable import DualDesk

/// Stand-in for WebRTCStreamSession: records what the engine asks of it.
@MainActor
final class FakeStreamSession: StreamSession {
    let configuration: StreamSessionConfiguration
    var frameSink: RTCVideoCapturerDelegate? { nil }
    var onLocalCandidate: ((IceCandidate) -> Void)?
    var onConnectionState: ((PeerConnectionState) -> Void)?

    var offers = 0
    var answers: [String] = []
    var remoteCandidates: [IceCandidate] = []
    var plans: [VideoEncodingPlan] = []
    var closed = false
    var offerSDP = "v=0 fake-offer"
    /// Candidates fired from inside makeOffer, before the offer is returned (as WebRTC can).
    var candidatesDuringOffer: [IceCandidate] = []
    var nextStats: StreamStats?

    init(configuration: StreamSessionConfiguration) { self.configuration = configuration }

    func makeOffer() async throws -> String {
        offers += 1
        for c in candidatesDuringOffer { onLocalCandidate?(c) }
        return offerSDP
    }
    func applyAnswer(_ sdp: String) async throws { answers.append(sdp) }
    func addRemoteCandidate(_ candidate: IceCandidate) async throws { remoteCandidates.append(candidate) }
    func apply(_ plan: VideoEncodingPlan) { plans.append(plan) }
    func collectStats() async -> StreamStats? { nextStats }
    func close() { closed = true }
}

final class FakeCapturer: VideoCapturing {
    let source: StreamSource
    weak var frameSink: RTCVideoCapturerDelegate?
    var onStop: ((Error) -> Void)?
    var outputSize: CGSize? { nil }
    var log: [String] = []
    var viewerBoxes: [PixelSize?] = []
    var startError: Error?

    func setViewerPixelBox(_ box: PixelSize?) { viewerBoxes.append(box) }

    init(source: StreamSource) { self.source = source }
    func start(frameRate: Int) async throws {
        log.append("start(\(frameRate))")
        if let startError { throw startError }
    }
    func setFrameRate(_ fps: Int) async throws { log.append("fps(\(fps))") }
    func supports(_ source: StreamSource) -> Bool {
        switch (self.source, source) {
        case (.display, .display), (.synthetic, .synthetic): return true
        default: return false
        }
    }
    func retarget(to source: StreamSource) async throws { log.append("retarget(\(source))") }
    func stop() async { log.append("stop") }
}

@MainActor
final class StreamEngineTests: XCTestCase {
    private var svc: FakeService!
    private var pairing: PairingClient!
    private var sessions: [FakeStreamSession] = []
    private var capturers: [FakeCapturer] = []
    private var permission = true
    private var permissionRequests = 0

    override func setUp() async throws {
        svc = FakeService()
        var cfg = PairingClient.Configuration(baseURL: URL(string: "http://localhost:1")!)
        cfg.registrationTimeout = 5000
        var codes = ["111111", "222222", "333333", "444444"]
        pairing = PairingClient(configuration: cfg, transportFactory: svc.factory,
                                codeGenerator: { codes.isEmpty ? PairingCode.generate() : codes.removeFirst() },
                                now: { [svc] in svc!.now }, sleep: svc.sleep)
        sessions = []
        capturers = []
        permission = true
        permissionRequests = 0
    }

    private func makeEngine(settings: StreamSettings = StreamSettings()) -> StreamEngine {
        let deps = StreamEngine.Dependencies(
            screenRecordingGranted: { [unowned self] in self.permission },
            requestScreenRecording: { [unowned self] in self.permissionRequests += 1; return false },
            makeSession: { [unowned self] cfg in
                let s = FakeStreamSession(configuration: cfg)
                self.sessions.append(s)
                return s
            },
            makeCapturer: { [unowned self] source in
                let c = FakeCapturer(source: source)
                self.capturers.append(c)
                return c
            },
            hardwareAccelerated: { true },
            statsInterval: 0.05)
        return StreamEngine(pairing: pairing, settings: settings, dependencies: deps)
    }

    private func until(_ what: String, timeout: TimeInterval = 2, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private let viewerJoined = #"{"type":"viewer-joined","viewer":{"width":1920,"height":1080,"dpr":1,"name":"Windows"}}"#
    private let answer = StreamPolicyTests.answer.replacingOccurrences(of: "\r\n", with: "\\r\\n")
    private var answerJSON: String { #"{"type":"answer","sdp":""# + answer + #""}"# }
    private func candidateJSON(_ n: Int) -> String {
        #"{"type":"candidate","candidate":"candidate:\#(n) 1 udp 1 192.168.1.\#(n) 5000 typ host","sdpMid":"0","sdpMLineIndex":0}"#
    }
    private func local(_ n: Int) -> IceCandidate {
        IceCandidate(candidate: "candidate:\(n) 1 udp 1 10.0.0.\(n) 6000 typ host", sdpMid: "0", sdpMLineIndex: 0)
    }

    /// Engine started on a synthetic source, a viewer joined, offer sent.
    private func connect(_ engine: StreamEngine, source: StreamSource = .synthetic(width: 1920, height: 1080)) async {
        engine.start(source: source)
        await until("waiting") { pairing.state == .waiting }
        svc.opened[0].push(viewerJoined)
        await until("offer sent") { svc.opened[0].sent.count >= 1 }
    }

    func testStartWithSyntheticSourceStartsPairingWithoutPermission() async {
        permission = false
        let engine = makeEngine()
        XCTAssertEqual(engine.state, .idle)
        engine.start(source: .synthetic(width: 1920, height: 1080))
        XCTAssertEqual(engine.state, .waitingForViewer)
        await until("registered") { pairing.state == .waiting && pairing.code == "111111" }
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertTrue(sessions.isEmpty, "no peer connection before a viewer joins")
        XCTAssertTrue(capturers.isEmpty, "no capture before a viewer joins")
        engine.stop()
    }

    func testDisplaySourceWithoutPermissionReportsStateAndNeverPrompts() async {
        permission = false
        let engine = makeEngine()
        engine.start(source: .display(1))
        XCTAssertEqual(engine.state, .needsScreenRecordingPermission)
        XCTAssertEqual(engine.source, .display(1))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(svc.opened.isEmpty, "pairing is not started without permission")
        XCTAssertEqual(permissionRequests, 0, "the engine never prompts by itself")
        XCTAssertFalse(engine.hasScreenRecordingPermission)
        XCTAssertFalse(engine.requestPermission())
        XCTAssertEqual(permissionRequests, 1, "only an explicit requestPermission() prompts")

        permission = true
        engine.start(source: .display(1))
        XCTAssertEqual(engine.state, .waitingForViewer)
        engine.stop()
    }

    func testViewerJoinedSendsOfferBeforeCandidatesAndStartsCapture() async throws {
        let engine = makeEngine(settings: StreamSettings(bitrateMbps: 10, frameRate: 60))
        engine.start(source: .synthetic(width: 1920, height: 1080))
        await until("waiting") { pairing.state == .waiting }
        svc.opened[0].push(viewerJoined)
        await until("offer") { svc.opened[0].sent.count >= 1 }
        XCTAssertEqual(engine.state, .connecting)
        XCTAssertEqual(engine.viewer?.name, "Windows")
        XCTAssertEqual(sessions[0].configuration.plan.maxBitrateBps, 10_000_000)
        XCTAssertEqual(sessions[0].configuration.plan.maxFramerate, 60)
        XCTAssertEqual(sessions[0].configuration.iceServers, ["stun:stun.cloudflare.com:3478"])
        XCTAssertEqual(svc.opened[0].sent.first, #"{"sdp":"v=0 fake-offer","type":"offer"}"#)

        sessions[0].onLocalCandidate?(local(3))
        await until("candidate after offer") { svc.opened[0].sent.count >= 2 }
        XCTAssertTrue(svc.opened[0].sent[1].contains(#""type":"candidate""#))
        XCTAssertTrue(svc.opened[0].sent[1].contains("10.0.0.3"))

        await engine.waitForPendingWork()
        XCTAssertEqual(capturers.count, 1)
        XCTAssertEqual(capturers[0].source, .synthetic(width: 1920, height: 1080))
        XCTAssertEqual(capturers[0].log, ["start(60)"])
        engine.stop()
    }

    func testCandidatesFiredDuringOfferAreSentAfterIt() async {
        // A session factory that fires candidates from inside makeOffer.
        let deps = StreamEngine.Dependencies(
            screenRecordingGranted: { true }, requestScreenRecording: { false },
            makeSession: { [unowned self] cfg in
                let s = FakeStreamSession(configuration: cfg)
                s.candidatesDuringOffer = [self.local(1), self.local(2)]
                self.sessions.append(s)
                return s
            },
            makeCapturer: { FakeCapturer(source: $0) }, hardwareAccelerated: { nil }, statsInterval: 1)
        let e2 = StreamEngine(pairing: pairing, dependencies: deps)
        e2.start(source: .synthetic(width: 640, height: 360))
        await until("waiting") { pairing.state == .waiting }
        svc.opened[0].push(viewerJoined)
        await until("offer + 2 candidates") { svc.opened[0].sent.count >= 3 }
        let sent = svc.opened[0].sent
        XCTAssertTrue(sent[0].contains(#""type":"offer""#), "offer first: \(sent)")
        XCTAssertTrue(sent[1].contains("10.0.0.1"))
        XCTAssertTrue(sent[2].contains("10.0.0.2"))
        e2.stop()
    }

    func testAnswerThenBufferedCandidatesThenStreaming() async {
        let engine = makeEngine(settings: StreamSettings(bitrateMbps: 12, frameRate: 60))
        await connect(engine)
        let s = sessions[0]
        // A candidate that arrives before the answer is held until the answer is applied.
        svc.opened[0].push(candidateJSON(7))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(s.remoteCandidates.isEmpty)
        svc.opened[0].push(answerJSON)
        await until("answer applied") { s.answers.count == 1 && s.remoteCandidates.count == 1 }
        XCTAssertTrue(s.answers[0].contains("a=rtpmap:102 H264/90000"))
        XCTAssertTrue(s.remoteCandidates[0].candidate.contains("192.168.1.7"))
        svc.opened[0].push(candidateJSON(8))
        await until("second candidate") { s.remoteCandidates.count == 2 }
        XCTAssertEqual(engine.state, .connecting, "not streaming before ICE connects")

        s.nextStats = StreamStats(codec: "H264", encoderImplementation: "VideoToolbox", frameWidth: 1920, frameHeight: 1080)
        s.onConnectionState?(.connected)
        await until("streaming") { engine.state == .streaming(codec: "H264", fps: 60, bitrateMbps: 12) }
        await until("stats") { engine.stats != nil }
        XCTAssertEqual(engine.stats?.hardwareAccelerated, true)
        XCTAssertEqual(engine.stats?.frameWidth, 1920)

        // A second answer is ignored.
        svc.opened[0].push(answerJSON)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(s.answers.count, 1)
        engine.stop()
    }

    func testStatsCodecOverridesSDPGuess() async {
        let engine = makeEngine()
        await connect(engine)
        let s = sessions[0]
        svc.opened[0].push(answerJSON)
        await until("answer") { s.answers.count == 1 }
        s.nextStats = StreamStats(codec: "VP8", encoderImplementation: "libvpx")
        s.onConnectionState?(.connected)
        await until("VP8 from stats") { engine.state == .streaming(codec: "VP8", fps: 60, bitrateMbps: StreamSettings.defaultBitrateMbps) }
        XCTAssertNil(engine.stats?.hardwareAccelerated, "hardware flag only for VideoToolbox")
        engine.stop()
    }

    func testPeerLeftTearsDownAndWaitsForNextViewer() async {
        let engine = makeEngine()
        await connect(engine)
        svc.opened[0].push(answerJSON)
        sessions[0].onConnectionState?(.connected)
        await until("streaming") { if case .streaming = engine.state { return true } else { return false } }
        svc.opened[0].push(#"{"type":"peer-left"}"#)
        await until("waiting again") { engine.state == .waitingForViewer }
        XCTAssertTrue(sessions[0].closed)
        XCTAssertNil(engine.viewer)
        XCTAssertNil(engine.stats)
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)", "stop"])

        // The next code is already registered; the next viewer gets a fresh session.
        await until("second code") { pairing.code == "222222" }
        svc.opened[1].push(viewerJoined)
        await until("second session") { sessions.count == 2 && engine.state == .connecting }
        XCTAssertEqual(svc.opened[1].sent.first, #"{"sdp":"v=0 fake-offer","type":"offer"}"#)
        engine.stop()
    }

    func testIceFailureTearsDownAndIgnoresLateMessages() async {
        let engine = makeEngine()
        await connect(engine)
        await until("second code") { pairing.code == "222222" }
        sessions[0].onConnectionState?(.failed)
        XCTAssertEqual(engine.state, .waitingForViewer)
        XCTAssertTrue(sessions[0].closed)
        // The viewer's signaling socket is closed too; the next code stays registered.
        XCTAssertTrue(svc.opened[0].isClosed)
        XCTAssertNil(pairing.viewer)
        XCTAssertEqual(pairing.state, .waiting)
        XCTAssertEqual(pairing.code, "222222")
        XCTAssertFalse(svc.opened[1].isClosed)
        XCTAssertEqual(svc.opened.count, 2)
        svc.opened[0].push(answerJSON)
        svc.opened[0].push(candidateJSON(1))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(sessions[0].answers.isEmpty)
        XCTAssertEqual(engine.state, .waitingForViewer)
        sessions[0].onConnectionState?(.connected) // stale session: ignored
        XCTAssertEqual(engine.state, .waitingForViewer)
        engine.stop()
    }

    func testIceFailureOfAReplacedSessionLeavesTheNewViewersSocketOpen() async {
        let engine = makeEngine()
        await connect(engine)
        await until("second code") { pairing.code == "222222" }
        let oldSession = sessions[0]
        svc.opened[1].push(viewerJoined)
        // PairingClient already switched to the new viewer; the stale session's failure must not
        // close the new viewer's socket, whether or not the engine has handled the join yet.
        await until("pairing switched") { pairing.sessionGeneration == 2 }
        oldSession.onConnectionState?(.failed)
        XCTAssertFalse(svc.opened[1].isClosed)
        await until("new session") { sessions.count == 2 && engine.state == .connecting }
        XCTAssertFalse(svc.opened[1].isClosed)
        XCTAssertNotNil(pairing.viewer)

        // The new session's own failure closes its socket and keeps the next code.
        await until("third code") { pairing.code == "333333" }
        sessions[1].onConnectionState?(.failed)
        XCTAssertTrue(svc.opened[1].isClosed)
        XCTAssertEqual(engine.state, .waitingForViewer)
        XCTAssertEqual(pairing.code, "333333")
        XCTAssertFalse(svc.opened[2].isClosed)
        engine.stop()
    }

    func testNewViewerReplacesOldSession() async {
        let engine = makeEngine()
        await connect(engine)
        await until("second code") { pairing.code == "222222" }
        svc.opened[1].push(#"{"type":"viewer-joined","viewer":{"width":2560,"height":1600,"dpr":2,"name":"iPad"}}"#)
        await until("replaced") { sessions.count == 2 && engine.viewer?.name == "iPad" }
        XCTAssertTrue(sessions[0].closed)
        XCTAssertFalse(sessions[1].closed)
        XCTAssertEqual(engine.state, .connecting)
        await until("offer on the new socket") { svc.opened[1].sent.count >= 1 }
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)", "stop"])
        XCTAssertEqual(capturers[1].log, ["start(60)"])
        engine.stop()
    }

    func testBitrateAndFrameRateApplyLive() async {
        let engine = makeEngine()
        await connect(engine)
        svc.opened[0].push(answerJSON)
        sessions[0].onConnectionState?(.connected)
        await until("streaming") { engine.state == .streaming(codec: "H264", fps: 60, bitrateMbps: StreamSettings.defaultBitrateMbps) }

        engine.setBitrate(mbps: 30)
        XCTAssertEqual(engine.settings.bitrateMbps, 25)
        XCTAssertEqual(sessions[0].plans.last?.maxBitrateBps, 25_000_000)
        XCTAssertEqual(engine.state, .streaming(codec: "H264", fps: 60, bitrateMbps: 25))

        engine.setFrameRate(30)
        XCTAssertEqual(sessions[0].plans.last?.maxFramerate, 30)
        XCTAssertEqual(engine.state, .streaming(codec: "H264", fps: 30, bitrateMbps: 25))
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)", "fps(30)"])
        XCTAssertEqual(sessions.count, 1, "no renegotiation")
        engine.stop()
    }

    func testRetargetRestartsCaptureOnly() async {
        let engine = makeEngine()
        await connect(engine, source: .display(1))
        svc.opened[0].push(answerJSON)
        sessions[0].onConnectionState?(.connected)
        await until("streaming") { if case .streaming = engine.state { return true } else { return false } }

        engine.retarget(2)
        await engine.waitForPendingWork()
        XCTAssertEqual(engine.source, .display(2))
        XCTAssertEqual(capturers.count, 1)
        XCTAssertEqual(capturers[0].log, ["start(60)", "retarget(display(2))"])
        XCTAssertFalse(sessions[0].closed, "the peer connection survives a retarget")
        XCTAssertEqual(sessions[0].offers, 1)

        // Switching from a display to the synthetic source replaces the capturer, still on the same session.
        engine.start(source: .synthetic(width: 1280, height: 720))
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers.count, 2)
        XCTAssertEqual(capturers[0].log.last, "stop")
        XCTAssertEqual(capturers[1].log, ["start(60)"])
        XCTAssertFalse(sessions[0].closed)
        engine.stop()
    }

    func testRestartCaptureRestartsTheSameSourceInPlace() async {
        let engine = makeEngine()
        engine.restartCapture() // stopped: nothing to do
        XCTAssertEqual(engine.state, .idle)
        engine.start(source: .display(7))
        engine.restartCapture() // running, but no viewer session: nothing to restart
        await engine.waitForPendingWork()
        XCTAssertTrue(capturers.isEmpty)

        await until("waiting") { pairing.state == .waiting }
        svc.opened[0].push(viewerJoined)
        await until("offer sent") { svc.opened[0].sent.count >= 1 }
        svc.opened[0].push(answerJSON)
        sessions[0].onConnectionState?(.connected)
        await until("streaming") { if case .streaming = engine.state { return true } else { return false } }

        engine.retarget(7) // same display: retarget is a no-op...
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)"])
        engine.restartCapture() // ...restartCapture rebuilds capture of it
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers.count, 1, "the same capturer restarts; nothing is replaced")
        XCTAssertEqual(capturers[0].log, ["start(60)", "retarget(display(7))"])
        XCTAssertEqual(engine.source, .display(7))
        XCTAssertFalse(sessions[0].closed)
        XCTAssertEqual(sessions[0].offers, 1, "no renegotiation")
        XCTAssertEqual(sessions.count, 1)

        permission = false // revoked meanwhile: reported, never prompted
        engine.restartCapture()
        XCTAssertEqual(engine.state, .needsScreenRecordingPermission)
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertTrue(sessions[0].closed)
    }

    func testCaptureStartFailureFailsSessionButKeepsPairing() async {
        let engine = StreamEngine(pairing: pairing, dependencies: StreamEngine.Dependencies(
            screenRecordingGranted: { true }, requestScreenRecording: { false },
            makeSession: { [unowned self] cfg in let s = FakeStreamSession(configuration: cfg); self.sessions.append(s); return s },
            makeCapturer: { source in let c = FakeCapturer(source: source); c.startError = CaptureError.displayNotFound(9); return c },
            hardwareAccelerated: { nil }, statsInterval: 1))
        await connect(engine, source: .display(9))
        await until("failed") { if case .failed = engine.state { return true } else { return false } }
        XCTAssertEqual(engine.state, .failed("capture: display 9 is not available for capture"))
        XCTAssertTrue(sessions[0].closed)
        await until("pairing keeps the next code registered") { pairing.code == "222222" }
        engine.stop()
    }

    func testStopClosesSessionCaptureAndSockets() async {
        let engine = makeEngine()
        await connect(engine)
        engine.stop()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertTrue(sessions[0].closed)
        XCTAssertEqual(pairing.state, .idle)
        XCTAssertTrue(svc.opened.allSatisfy(\.isClosed))
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)", "stop"])
    }

    func testCapturerGetsTheViewersPixelBoxBeforeStarting() async {
        let engine = makeEngine()
        await connect(engine, source: .display(1)) // viewer 1920x1080 at dpr 1
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].viewerBoxes, [PixelSize(width: 1920, height: 1080)])

        // A HiDPI viewer replaces it: CSS size x dpr.
        await until("second code") { pairing.code == "222222" }
        svc.opened[1].push(#"{"type":"viewer-joined","viewer":{"width":1280,"height":800,"dpr":2,"name":"Mac"}}"#)
        await until("second session") { sessions.count == 2 && capturers.count == 2 }
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[1].viewerBoxes, [PixelSize(width: 2560, height: 1600)])

        // A capturer replaced mid-session (display -> synthetic) keeps the box.
        engine.start(source: .synthetic(width: 3024, height: 1964))
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers.count, 3)
        XCTAssertEqual(capturers[2].viewerBoxes, [PixelSize(width: 2560, height: 1600)])
        engine.stop()
    }

    func testPresetsApplyLiveAndAreAdditive() async {
        let engine = makeEngine()
        XCTAssertEqual(engine.preset, .balanced, "the defaults are the balanced preset")
        await connect(engine)
        svc.opened[0].push(answerJSON)
        sessions[0].onConnectionState?(.connected)
        await until("streaming") { engine.state == .streaming(codec: "H264", fps: 60, bitrateMbps: 20) }

        engine.setPreset(.sharp)
        XCTAssertEqual(engine.preset, .sharp)
        XCTAssertEqual(sessions[0].plans.last?.maxBitrateBps, 25_000_000)
        XCTAssertEqual(sessions[0].plans.last?.maxFramerate, 30)
        XCTAssertEqual(sessions[0].plans.last?.maintainResolution, true)
        XCTAssertEqual(engine.state, .streaming(codec: "H264", fps: 30, bitrateMbps: 25))

        engine.setPreset(.smooth)
        XCTAssertEqual(sessions[0].plans.last?.maxFramerate, 60)
        XCTAssertEqual(sessions[0].plans.last?.maintainResolution, false, "smooth keeps the frame rate")
        XCTAssertEqual(engine.state, .streaming(codec: "H264", fps: 60, bitrateMbps: 20))

        engine.setBitrate(mbps: 10)
        XCTAssertNil(engine.preset, "a custom bitrate is no preset")
        await engine.waitForPendingWork()
        XCTAssertEqual(capturers[0].log, ["start(60)", "fps(30)", "fps(60)"])
        XCTAssertEqual(sessions.count, 1, "no renegotiation")
        engine.stop()
    }
}

/// The real WebRTC session, offline: what the host offers.
@MainActor
final class WebRTCStreamSessionTests: XCTestCase {
    func testOfferIsOneSendonlyVideoTrackWithH264First() async throws {
        let session = try WebRTCStreamSession(configuration: StreamSessionConfiguration(plan: StreamSettings().encodingPlan))
        defer { session.close() }
        let sdp = try await session.makeOffer()
        XCTAssertEqual(SDPInspector.mediaKinds(in: sdp), ["video"], "no audio, no data channel")
        XCTAssertEqual(SDPInspector.videoDirection(in: sdp), "sendonly")
        let codecs = SDPInspector.videoCodecs(in: sdp)
        let media = codecs.filter { !CodecPreference.isResilience($0.name) }
        XCTAssertEqual(media.first?.name, "H264", "offer: \(codecs)")
        XCTAssertTrue(media.contains { $0.name == "VP8" }, "VP8 stays as the fallback")
        XCTAssertFalse(media.contains { ["VP9", "AV1", "H265"].contains($0.name) }, "offer: \(codecs)")
        let firstVP8 = media.firstIndex { $0.name == "VP8" }!
        XCTAssertTrue(media[..<firstVP8].allSatisfy { $0.name == "H264" })
        XCTAssertTrue(media.contains { $0.fmtp?.contains("profile-level-id=42e01f") == true },
                      "Constrained Baseline, which every browser decodes")
        XCTAssertLessThanOrEqual(sdp.utf16.count, HostOutboundMessage.maxSdpLength, "fits the service's 12 KiB limit")
        XCTAssertTrue(session.codecPreferenceNote.contains("capabilities"), session.codecPreferenceNote)
    }

    func testOfferListsH264ProfilesMostEfficientFirst() async throws {
        let session = try WebRTCStreamSession(configuration: StreamSessionConfiguration(plan: StreamSettings().encodingPlan))
        defer { session.close() }
        let sdp = try await session.makeOffer()
        let profiles = SDPInspector.videoCodecs(in: sdp)
            .filter { $0.name == "H264" }
            .compactMap { c in c.fmtp?.split(separator: ";").first { $0.hasPrefix("profile-level-id=") }.map { String($0.dropFirst(17)) } }
        XCTAssertEqual(profiles, ["640c1f", "64001f", "4d001f", "42e01f"],
                       "Constrained High, High, Main (what Chrome picks), Constrained Baseline: \(session.codecPreferenceNote)")
    }

    func testEncoderFactoryOffersMainAndHigh() {
        let factory = DualDeskVideoEncoderFactory()
        let h264 = factory.supportedCodecs().filter { $0.name == "H264" }.compactMap { $0.parameters["profile-level-id"] }
        XCTAssertEqual(h264, ["640c1f", "64001f", "4d001f", "42e01f"])
        let main = factory.createEncoder(RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": "4d001f", "packetization-mode": "1", "level-asymmetry-allowed": "1",
        ]))
        XCTAssertEqual(main?.implementationName(), "VideoToolbox")
    }

    /// Encodes one frame with the real VideoToolbox encoder (no permission needed) and reads the
    /// SPS: Main is really produced, at level 5.1, when Main is negotiated at 3.1.
    func testVideoToolboxEncodesTheNegotiatedProfileAtLevel51() throws {
        let diagnostics = EncoderDiagnostics()
        let factory = DualDeskVideoEncoderFactory(diagnostics: diagnostics)
        for (negotiated, expectedProfile) in [("4d001f", "4d"), ("42e01f", "42")] {
            let encoder = try XCTUnwrap(factory.createEncoder(RTCVideoCodecInfo(name: "H264", parameters: [
                "profile-level-id": negotiated, "packetization-mode": "1", "level-asymmetry-allowed": "1",
            ])))
            let gotKeyFrame = expectation(description: "key frame for \(negotiated)")
            gotKeyFrame.assertForOverFulfill = false
            encoder.setCallback { image, _ in
                if image.frameType == .videoFrameKey { gotKeyFrame.fulfill() }
                return true
            }
            let settings = RTCVideoEncoderSettings()
            settings.name = "H264"
            settings.width = 1920
            settings.height = 1080
            settings.startBitrate = 8000
            settings.maxBitrate = 20000
            settings.maxFramerate = 60
            settings.mode = .screensharing
            XCTAssertEqual(encoder.startEncode(with: settings, numberOfCores: 4), 0)
            let pattern = TextTestPattern.shared(width: 1920, height: 1080)
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            pattern.draw(into: try XCTUnwrap(pb), frame: 1)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb!), rotation: ._0, timeStampNs: 1_000_000)
            XCTAssertEqual(encoder.encode(frame, codecSpecificInfo: nil,
                                          frameTypes: [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)]), 0)
            wait(for: [gotKeyFrame], timeout: 5)
            let id = try XCTUnwrap(diagnostics.bitstreamProfileLevelId)
            XCTAssertEqual(String(id.prefix(2)), expectedProfile, "SPS \(id) for negotiated \(negotiated)")
            XCTAssertEqual(String(id.suffix(2)), "33", "level 5.1 in the SPS (\(id))")
            _ = encoder.release()
        }
    }

    func testEncoderFactoryBuildsH264AtLevel51() {
        let factory = DualDeskVideoEncoderFactory()
        let names = factory.supportedCodecs().map(\.name)
        XCTAssertTrue(names.contains("H264"))
        XCTAssertTrue(names.contains("VP8"))
        let h264 = factory.createEncoder(RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": "42e01f", "packetization-mode": "1", "level-asymmetry-allowed": "1",
        ]))
        XCTAssertEqual(h264?.implementationName(), "VideoToolbox")
        XCTAssertNotNil(factory.createEncoder(RTCVideoCodecInfo(name: "VP8")))
    }
}
