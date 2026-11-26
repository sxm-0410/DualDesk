import Combine
import CoreGraphics
import Foundation
import os
import WebRTC

/// Joins pairing, capture and WebRTC (work stream A5): streams one source to one viewer at a time.
///
/// Wiring (docs/protocol.md): the engine is the only consumer of `PairingClient.events`.
/// - `.viewerJoined`: a new peer connection with one sendonly video track (no audio, no data
///   channel), capture starts, the offer is sent. A viewer that joins while another is connected
///   replaces it (F10: PairingClient reports `.peerLeft` for the old one first).
/// - `.answer`: set as the remote description; candidates that arrived earlier are applied after it.
/// - `.candidate`: added (PairingClient already drops candidates with a null sdpMid).
/// - `.peerLeft`, or ICE failure: the session is torn down; pairing keeps its next code registered,
///   so the engine is immediately ready for the next viewer. On ICE failure the engine also closes
///   the viewer's signaling socket (`PairingClient.closeViewerSession`), so the viewer is told.
/// Anything else the viewer might send never reaches the engine: PairingClient only decodes
/// answer and candidate messages on the session socket.
///
/// Capture runs only while a viewer session exists. Changes to the source, bitrate and frame rate
/// apply live, without re-pairing or renegotiating.
@MainActor
final class StreamEngine: ObservableObject {
    typealias Source = StreamSource
    typealias State = StreamState

    struct Dependencies {
        var screenRecordingGranted: () -> Bool
        var requestScreenRecording: () -> Bool
        var makeSession: @MainActor (StreamSessionConfiguration) throws -> StreamSession
        var makeCapturer: @MainActor (StreamSource) -> VideoCapturing
        var hardwareAccelerated: () -> Bool?
        var statsInterval: TimeInterval

        static var live: Dependencies {
            Dependencies(
                screenRecordingGranted: { ScreenRecordingPermission.isGranted },
                requestScreenRecording: { ScreenRecordingPermission.request() },
                makeSession: { try WebRTCStreamSession(configuration: $0) },
                makeCapturer: { source in
                    switch source {
                    case .display(let id): return ScreenCapturer(displayID: id)
                    case let .synthetic(w, h): return SyntheticCapturer(width: w, height: h)
                    }
                },
                hardwareAccelerated: { WebRTCRuntime.shared.diagnostics.hardwareAccelerated },
                statsInterval: 1)
        }
    }

    @Published private(set) var state: State = .idle
    /// Measured values for the current session, refreshed every `statsInterval` while connected.
    @Published private(set) var stats: StreamStats?
    @Published private(set) var settings: StreamSettings
    @Published private(set) var source: Source?
    /// The connected viewer (from its `hello`).
    @Published private(set) var viewer: ViewerInfo?
    /// A capture problem that did not end the session (for example the captured display went
    /// away); cleared when capture starts again, e.g. after `retarget(_:)`.
    @Published private(set) var captureError: String?

    let pairing: PairingClient

    private let deps: Dependencies
    private var running = false
    private var active: ActiveSession?
    private var nextSessionID = 0
    /// `.viewerJoined` events received so far; equals `PairingClient.sessionGeneration` of the
    /// session each event opened.
    private var viewersJoined = 0
    private var eventTask: Task<Void, Never>?
    private let captureOps = SerialTaskQueue()
    private let outbox = SerialTaskQueue()
    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "stream")

    private final class ActiveSession {
        let id: Int
        let session: StreamSession
        /// The PairingClient session (generation) this peer connection belongs to.
        var pairingGeneration = 0
        var capturer: VideoCapturing?
        /// The viewer's screen in device pixels; display capture is fitted into it.
        var viewerBox: PixelSize?
        var offerSent = false
        var localCandidates: [IceCandidate] = []
        var answerApplied = false
        var remoteCandidates: [IceCandidate] = []
        var connected = false
        var codec: String?
        var statsTask: Task<Void, Never>?
        init(id: Int, session: StreamSession) { self.id = id; self.session = session }
    }

    init(pairing: PairingClient, settings: StreamSettings = StreamSettings(), dependencies: Dependencies = .live) {
        self.pairing = pairing
        self.settings = settings
        self.deps = dependencies
        let events = pairing.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    deinit {
        eventTask?.cancel()
    }

    // MARK: - Public API

    /// Whether Screen Recording is granted (never prompts).
    var hasScreenRecordingPermission: Bool { deps.screenRecordingGranted() }

    /// Shows the system Screen Recording prompt. Call only from an explicit user action; the engine
    /// never calls it itself. macOS applies a new grant after the app is relaunched.
    @discardableResult
    func requestPermission() -> Bool {
        deps.requestScreenRecording()
    }

    /// Starts pairing and streams `source` to each viewer that joins. While running, a different
    /// source is switched to live (like `retarget`). A display source without Screen Recording
    /// permission stops the engine in `.needsScreenRecordingPermission`.
    func start(source: Source) {
        guard !source.needsScreenRecording || deps.screenRecordingGranted() else {
            needPermission(for: source)
            return
        }
        if running {
            switchSource(to: source)
            return
        }
        running = true
        self.source = source
        captureError = nil
        state = .waitingForViewer
        pairing.start()
    }

    /// Captures another display from now on, without touching the peer connection: only the
    /// SCStream restarts (about a second of no new frames), and the viewer stays connected.
    func retarget(_ displayID: CGDirectDisplayID) {
        let target = Source.display(displayID)
        guard running else {
            source = target
            return
        }
        guard deps.screenRecordingGranted() else {
            needPermission(for: target)
            return
        }
        switchSource(to: target)
    }

    /// Restarts capture of the CURRENT source in place, keeping the peer connection (the viewer
    /// stays connected, nothing is renegotiated). Use it when the captured display changed its mode
    /// but kept its display ID (Extend resized in place): `retarget(_:)` to the same ID is a no-op,
    /// while this rebuilds the SCStream so the new pixel size is picked up. Without a viewer
    /// session there is nothing to restart (the next session starts fresh); while stopped it does
    /// nothing.
    func restartCapture() {
        guard running, let source else { return }
        guard !source.needsScreenRecording || deps.screenRecordingGranted() else {
            needPermission(for: source)
            return
        }
        guard let a = active, let capturer = a.capturer else { return }
        let id = a.id
        captureError = nil
        captureOps.enqueue { [weak self] in
            do { try await capturer.retarget(to: source) } catch {
                guard let self, self.isCurrent(id) else { return }
                self.captureError = "restart capture of \(source): \(error)"
            }
        }
    }

    /// Quality, 4...25 Mbps (clamped). Applied live.
    func setBitrate(mbps: Double) {
        settings.setBitrate(mbps: mbps)
        applySettings()
    }

    /// 30 or 60 fps (other values snap to the nearer one). Applied live to the capturer and encoder.
    func setFrameRate(_ fps: Int) {
        settings.setFrameRate(fps)
        applyFrameRateToCapturer()
        applySettings()
    }

    /// Bitrate, frame rate and congestion behaviour of `preset` at once, applied live.
    func setPreset(_ preset: QualityPreset) {
        let fpsChanged = settings.frameRate != preset.frameRate
        settings.apply(preset)
        if fpsChanged { applyFrameRateToCapturer() }
        applySettings()
    }

    /// The preset the current settings equal; nil after a custom bitrate or frame rate.
    var preset: QualityPreset? { settings.preset }

    private func applyFrameRateToCapturer() {
        let rate = settings.frameRate
        if let capturer = active?.capturer {
            captureOps.enqueue { try? await capturer.setFrameRate(rate) }
        }
    }

    /// Ends the session, stops capture and pairing (all sockets close), and returns to `.idle`.
    func stop() {
        running = false
        endSession()
        pairing.stop()
        state = .idle
    }

    /// Resolves once queued capture start/stop/retarget work has finished (tests, clean exit).
    func waitForPendingWork() async {
        await captureOps.drain()
        await outbox.drain()
    }

    // MARK: - Signaling events

    private func handle(_ event: SignalingEvent) async {
        if case .viewerJoined = event { viewersJoined += 1 } // counted even while stopped
        guard running else { return }
        switch event {
        case .viewerJoined(let info): await beginSession(for: info, generation: viewersJoined)
        case .answer(let sdp): await applyAnswer(sdp)
        case .candidate(let candidate): await addRemoteCandidate(candidate)
        case .peerLeft:
            guard active != nil || state != .waitingForViewer else { return }
            endSession()
            if running { state = .waitingForViewer }
        }
    }

    private func beginSession(for info: ViewerInfo, generation: Int) async {
        endSession() // F10: one viewer at a time
        guard let source else { return }
        if source.needsScreenRecording, !deps.screenRecordingGranted() {
            needPermission(for: source)
            return
        }
        nextSessionID += 1
        let id = nextSessionID
        let session: StreamSession
        do {
            session = try deps.makeSession(StreamSessionConfiguration(plan: settings.encodingPlan))
        } catch {
            state = .failed("peer connection: \(error)")
            return
        }
        let a = ActiveSession(id: id, session: session)
        a.pairingGeneration = generation
        a.viewerBox = CaptureGeometry.viewerPixelBox(info)
        active = a
        viewer = info
        stats = nil
        state = .connecting
        Self.log.info("viewer \(info.name, privacy: .public) \(info.width)x\(info.height) joined; session \(id)")

        session.onLocalCandidate = { [weak self] c in self?.localCandidate(c, session: id) }
        session.onConnectionState = { [weak self] s in self?.connectionChanged(s, session: id) }
        startCapture(for: a, source: source)

        let offer: String
        do {
            offer = try await session.makeOffer()
        } catch {
            guard isCurrent(id) else { return }
            failSession("offer: \(error)")
            return
        }
        guard isCurrent(id) else { return }
        a.offerSent = true
        let queued = a.localCandidates
        a.localCandidates = []
        send(.offer(offer), session: id)
        for c in queued { send(.candidate(c), session: id) }
    }

    private func applyAnswer(_ sdp: String) async {
        guard let a = active, !a.answerApplied else { return } // a second answer is ignored
        do {
            try await a.session.applyAnswer(sdp)
        } catch {
            guard isCurrent(a.id) else { return }
            failSession("answer: \(error)")
            return
        }
        guard isCurrent(a.id) else { return }
        a.answerApplied = true
        a.codec = SDPInspector.primaryVideoCodec(in: sdp)?.name
        Self.log.info("negotiated \(a.codec ?? "?", privacy: .public)")
        let pending = a.remoteCandidates
        a.remoteCandidates = []
        for c in pending { try? await a.session.addRemoteCandidate(c) }
        refreshStreamingState()
    }

    private func addRemoteCandidate(_ candidate: IceCandidate) async {
        guard let a = active else { return }
        guard a.answerApplied else {
            a.remoteCandidates.append(candidate)
            return
        }
        do {
            try await a.session.addRemoteCandidate(candidate)
        } catch {
            Self.log.debug("remote candidate rejected: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Session callbacks

    private func localCandidate(_ c: IceCandidate, session id: Int) {
        guard let a = active, a.id == id else { return }
        if a.offerSent { send(.candidate(c), session: id) } else { a.localCandidates.append(c) }
    }

    private func connectionChanged(_ s: PeerConnectionState, session id: Int) {
        guard let a = active, a.id == id else { return }
        switch s {
        case .connected:
            a.connected = true
            startStats(for: a)
            refreshStreamingState()
        case .failed:
            Self.log.error("ICE failed for session \(id); waiting for the next viewer")
            let generation = a.pairingGeneration
            endSession()
            // Close the viewer's signaling socket too (it would otherwise stay open); the next code
            // stays registered. The resulting .peerLeft finds no session and is ignored.
            pairing.closeViewerSession(generation: generation)
            if running { state = .waitingForViewer }
        case .new, .connecting, .disconnected, .closed:
            break // disconnected is transient: WebRTC moves to failed if it does not recover
        }
    }

    private enum Outgoing {
        case offer(String)
        case candidate(IceCandidate)
    }

    /// Signaling messages go out strictly in order (offer before candidates).
    private func send(_ message: Outgoing, session id: Int) {
        outbox.enqueue { [weak self] in
            guard let self, self.isCurrent(id) else { return }
            do {
                switch message {
                case .offer(let sdp): try await self.pairing.send(offer: sdp)
                case .candidate(let c): try await self.pairing.send(candidate: c)
                }
            } catch SignalingSendError.notPaired, SignalingSendError.transportClosed {
                // The viewer is gone; PairingClient reports .peerLeft.
            } catch {
                guard self.isCurrent(id) else { return }
                if case .offer = message { self.failSession("sending the offer: \(error)") }
            }
        }
    }

    // MARK: - Capture

    private func startCapture(for a: ActiveSession, source: Source) {
        let capturer = deps.makeCapturer(source)
        capturer.frameSink = a.session.frameSink
        capturer.setViewerPixelBox(a.viewerBox)
        installStopHandler(on: capturer, session: a.id)
        a.capturer = capturer
        let fps = settings.frameRate
        let id = a.id
        captureError = nil
        captureOps.enqueue { [weak self] in
            do {
                try await capturer.start(frameRate: fps)
            } catch {
                guard let self, self.isCurrent(id) else { return }
                if case CaptureError.permissionDenied = error {
                    self.needPermission(for: source)
                } else {
                    self.failSession("capture: \(error)")
                }
            }
        }
    }

    private func switchSource(to newSource: Source) {
        guard newSource != source else { return }
        source = newSource
        guard let a = active, let current = a.capturer else { return } // the next session uses it
        let fps = settings.frameRate
        let id = a.id
        captureError = nil
        if current.supports(newSource) {
            captureOps.enqueue { [weak self] in
                do { try await current.retarget(to: newSource) } catch {
                    guard let self, self.isCurrent(id) else { return }
                    self.captureError = "retarget to \(newSource): \(error)"
                }
            }
        } else {
            let replacement = deps.makeCapturer(newSource)
            replacement.frameSink = a.session.frameSink
            replacement.setViewerPixelBox(a.viewerBox)
            installStopHandler(on: replacement, session: id)
            a.capturer = replacement
            captureOps.enqueue { [weak self] in
                await current.stop()
                do { try await replacement.start(frameRate: fps) } catch {
                    guard let self, self.isCurrent(id) else { return }
                    self.captureError = "switch to \(newSource): \(error)"
                }
            }
        }
    }

    private func installStopHandler(on capturer: VideoCapturing, session id: Int) {
        capturer.onStop = { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.isCurrent(id) else { return }
                self.captureError = "capture stopped: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Settings and stats

    private func applySettings() {
        active?.session.apply(settings.encodingPlan)
        refreshStreamingState()
    }

    private func refreshStreamingState() {
        guard let a = active, a.connected, a.answerApplied else { return }
        let next = State.streaming(codec: a.codec ?? "unknown", fps: settings.frameRate, bitrateMbps: settings.bitrateMbps)
        if state != next { state = next }
    }

    private func startStats(for a: ActiveSession) {
        guard a.statsTask == nil else { return }
        let interval = deps.statsInterval
        let id = a.id
        a.statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let session = self.active?.session, self.isCurrent(id) else { return }
                if var s = await session.collectStats(), self.isCurrent(id) {
                    if s.encoderImplementation?.contains("VideoToolbox") == true {
                        s.hardwareAccelerated = self.deps.hardwareAccelerated()
                    }
                    self.stats = s
                    if let codec = s.codec, codec != self.active?.codec {
                        self.active?.codec = codec
                        self.refreshStreamingState()
                    }
                }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    // MARK: - Teardown

    private func isCurrent(_ id: Int) -> Bool {
        running && active?.id == id
    }

    private func failSession(_ reason: String) {
        Self.log.error("session failed: \(reason, privacy: .public)")
        endSession()
        state = .failed(reason)
    }

    private func needPermission(for source: Source) {
        if running {
            running = false
            endSession()
            pairing.stop()
        }
        self.source = source
        state = .needsScreenRecordingPermission
    }

    private func endSession() {
        guard let a = active else { return }
        active = nil
        viewer = nil
        stats = nil
        a.statsTask?.cancel()
        a.session.onLocalCandidate = nil
        a.session.onConnectionState = nil
        a.session.close()
        if let capturer = a.capturer {
            capturer.onStop = nil
            captureOps.enqueue { await capturer.stop() }
        }
    }
}

/// Runs async operations one after another, in the order they were enqueued.
@MainActor
final class SerialTaskQueue {
    private var tail: Task<Void, Never>?

    func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = tail
        tail = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    func drain() async {
        while let t = tail {
            await t.value
            if tail == t { return }
        }
    }
}
