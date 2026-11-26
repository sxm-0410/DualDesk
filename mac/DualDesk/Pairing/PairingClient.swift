import Foundation

/// Signaling events for the WebRTC module, in arrival order.
enum SignalingEvent: Equatable, Sendable {
    /// A viewer sent `hello`; the host should now create and send its offer.
    case viewerJoined(ViewerInfo)
    case answer(sdp: String)
    case candidate(IceCandidate)
    /// The active viewer is gone (viewer disconnected, the session socket dropped, a newer viewer replaced it, or stop()).
    case peerLeft
}

/// Why the client is not currently offering a code. The client keeps retrying on its own; `retryAt` is when.
enum PairingFailure: Equatable, Sendable {
    /// The service rate-limited this IP (`error: locked`).
    case locked(retryAt: Date)
    /// The socket could not be opened, dropped, or timed out before `registered`.
    case connectionFailed(retryAt: Date)
    /// The service refused the registration for another reason (`bad_code` or an unknown error reason).
    case rejected(reason: String, retryAt: Date)
}

/// Host side of docs/protocol.md: registers one-time codes and relays signaling for the active viewer.
///
/// `@MainActor ObservableObject` rather than an actor: its main consumer is SwiftUI, which needs `@Published`
/// state on the main thread, and every piece of work here is a tiny state transition between socket awaits,
/// so main-actor isolation costs nothing and avoids hopping for every UI read. Socket I/O itself suspends off-main.
@MainActor
final class PairingClient: ObservableObject {
    enum State: Equatable, Sendable {
        case idle
        /// Opening a host socket / waiting for `registered`.
        case registering
        /// `code` is registered and waiting for a viewer.
        case waiting
        /// A viewer is connected. A fresh `code` for the next pairing may also be available.
        case paired(ViewerInfo)
        /// Registration is failing; the client retries automatically at the given time.
        case error(PairingFailure)
    }

    struct Configuration: Sendable {
        static let defaultBaseURL = URL(string: "https://dualdesk.sxm-labs.workers.dev")!

        /// http(s) or ws(s) base URL of the service; the WebSocket scheme is derived from it.
        var baseURL: URL = Configuration.defaultBaseURL
        /// The service allows 20 host registrations per IP per 60 s; stay well under it (rolling window).
        var maxRegistrationsPerMinute = 15
        /// Give up on a socket that has not said `registered` (or an error) within this time.
        var registrationTimeout: TimeInterval = 15
        /// Exponential backoff after failures: 1, 2, 4, ... seconds, capped here.
        var maxBackoff: TimeInterval = 30
    }

    // MARK: Published UI state

    @Published private(set) var state: State = .idle
    /// The current unused registered code (what the UI shows), or nil while none is registered.
    @Published private(set) var code: String?
    /// When `code` expires if unused.
    @Published private(set) var expiresAt: Date?
    /// The connected viewer, if any.
    @Published private(set) var viewer: ViewerInfo?
    /// How many viewers have joined so far: incremented for each viewer-joined, just before its
    /// `.viewerJoined` event is emitted. The N-th `.viewerJoined` event belongs to generation N, so a
    /// consumer can tell whether the active session is still the one it is handling.
    private(set) var sessionGeneration = 0

    /// Incoming signaling events. Single consumer; lives as long as the client (stop() does not finish it).
    nonisolated let events: AsyncStream<SignalingEvent>

    // MARK: Internals

    let configuration: Configuration
    private let continuation: AsyncStream<SignalingEvent>.Continuation
    private let makeTransport: SignalingTransportFactory
    private let generateCode: () -> String
    private let now: () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private final class Connection {
        let code: String
        let transport: SignalingTransport
        var registeredAt: Date?
        var tasks: [Task<Void, Never>] = []
        init(code: String, transport: SignalingTransport) { self.code = code; self.transport = transport }
        func close() { tasks.forEach { $0.cancel() }; transport.close() }
    }

    private var running = false
    private var pending: Connection?
    private var session: Connection?
    private var registrationTask: Task<Void, Never>?
    /// Registration-side status, shown whenever no viewer is paired.
    private var registrationState: State = .idle
    private var failures = 0
    private var attemptTimes: [Date] = []

    init(configuration: Configuration = Configuration(),
         transportFactory: @escaping SignalingTransportFactory = URLSessionSignalingTransport.factory,
         codeGenerator: @escaping () -> String = PairingCode.generate,
         now: @escaping () -> Date = Date.init,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1e9)) }) {
        self.configuration = configuration
        self.makeTransport = transportFactory
        self.generateCode = codeGenerator
        self.now = now
        self.sleep = sleep
        (events, continuation) = AsyncStream.makeStream(of: SignalingEvent.self)
    }

    deinit {
        continuation.finish()
    }

    // MARK: Public API

    /// Start registering codes. No-op if already running.
    func start() {
        guard !running else { return }
        running = true
        failures = 0
        setRegistration(.registering)
        scheduleRegistration(after: 0)
    }

    /// Close every socket and cancel all retries. Emits `.peerLeft` if a viewer was paired. `start()` may be called again.
    func stop() {
        guard running else { return }
        running = false
        registrationTask?.cancel()
        registrationTask = nil
        pending?.close()
        pending = nil
        if let s = session {
            s.close()
            session = nil
            viewer = nil
            continuation.yield(.peerLeft)
        }
        code = nil
        expiresAt = nil
        setRegistration(.idle)
    }

    /// Close the active viewer session's socket (the service then tells the viewer `peer-left`),
    /// for example after the peer connection failed. Emits `.peerLeft` like any session end. The
    /// registered next code, its socket and the registration loop are untouched, so the next viewer
    /// can pair right away. With `generation`, only closes if the active session is still that one
    /// (a newer viewer that already replaced it is left alone). No-op without an active session.
    func closeViewerSession(generation: Int? = nil) {
        guard let s = session, generation == nil || generation == sessionGeneration else { return }
        endSession(s)
    }

    /// Send the host's SDP offer to the paired viewer.
    func send(offer sdp: String) async throws {
        try await sendOnSession(.offer(sdp: sdp))
    }

    /// Send a local ICE candidate to the paired viewer.
    func send(candidate: String, sdpMid: String, sdpMLineIndex: Int) async throws {
        try await sendOnSession(.candidate(IceCandidate(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)))
    }

    func send(candidate: IceCandidate) async throws {
        try await sendOnSession(.candidate(candidate))
    }

    /// `wss://host/ws/host?code=NNNNNN` from an http(s)/ws(s) base URL; nil for other schemes.
    nonisolated static func hostSocketURL(baseURL: URL, code: String) -> URL? {
        guard var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        switch c.scheme?.lowercased() {
        case "https", "wss": c.scheme = "wss"
        case "http", "ws": c.scheme = "ws"
        default: return nil
        }
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        c.path = path + "/ws/host"
        c.queryItems = [URLQueryItem(name: "code", value: code)]
        c.fragment = nil
        return c.url
    }

    // MARK: Sending

    private func sendOnSession(_ message: HostOutboundMessage) async throws {
        guard let s = session else { throw SignalingSendError.notPaired }
        let text = try message.encode()
        do {
            try await s.transport.send(text)
        } catch {
            throw SignalingSendError.transportClosed
        }
    }

    // MARK: Registration loop

    private func setRegistration(_ s: State) {
        registrationState = s
        refreshState()
    }

    private func refreshState() {
        let next: State = viewer.map { .paired($0) } ?? registrationState
        if state != next { state = next }
    }

    private func scheduleRegistration(after delay: TimeInterval) {
        registrationTask?.cancel()
        registrationTask = Task { [weak self] in
            do {
                if delay > 0 { try await self?.sleep(delay) }
                try await self?.waitForRateBudget()
            } catch {
                return // cancelled
            }
            guard let self, !Task.isCancelled else { return }
            self.openRegistration()
        }
    }

    /// Rolling-window gate so this client never exceeds `maxRegistrationsPerMinute` socket opens.
    private func waitForRateBudget() async throws {
        let limit = max(1, configuration.maxRegistrationsPerMinute)
        while true {
            let t = now()
            attemptTimes.removeAll { t.timeIntervalSince($0) >= 60 }
            if attemptTimes.count < limit {
                attemptTimes.append(t)
                return
            }
            try await sleep(max(0.05, attemptTimes[0].addingTimeInterval(60).timeIntervalSince(t)))
            try Task.checkCancellation()
        }
    }

    private func openRegistration() {
        guard running, pending == nil else { return }
        let newCode = generateCode()
        guard let url = Self.hostSocketURL(baseURL: configuration.baseURL, code: newCode) else {
            registrationFailed(.rejected(reason: "invalid_base_url", retryAt: .distantFuture), retryAfter: nil)
            return
        }
        let conn = Connection(code: newCode, transport: makeTransport(url))
        pending = conn
        setRegistration(.registering)

        conn.tasks.append(Task { [weak self, weak conn] in
            guard let transport = conn?.transport else { return }
            do {
                while !Task.isCancelled {
                    let text = try await transport.receive()
                    guard let self, let conn else { return }
                    if let msg = HostInboundMessage.decode(text) { self.handle(msg, on: conn) } // malformed/unknown: dropped
                }
            } catch {
                guard let self, let conn else { return }
                self.socketClosed(conn)
            }
        })
        let timeout = configuration.registrationTimeout
        conn.tasks.append(Task { [weak self, weak conn] in
            try? await self?.sleep(timeout)
            guard !Task.isCancelled, let self, let conn, self.pending === conn, conn.registeredAt == nil else { return }
            self.endPending(conn)
            self.registrationFailed(.connectionFailed(retryAt: .distantFuture), retryAfter: nil)
        })
    }

    private func handle(_ msg: HostInboundMessage, on conn: Connection) {
        if conn === pending {
            handlePending(msg, conn)
        } else if conn === session {
            handleSession(msg, conn)
        }
        // Otherwise a stale socket: ignore.
    }

    private func handlePending(_ msg: HostInboundMessage, _ conn: Connection) {
        switch msg {
        case let .registered(registeredCode, expiry):
            guard registeredCode == conn.code else { return }
            conn.registeredAt = now()
            code = registeredCode
            expiresAt = expiry
            setRegistration(.waiting)

        case .viewerJoined(let info):
            // F4: this code is spent; its socket becomes the signaling channel for the session.
            pending = nil
            conn.tasks.last?.cancel() // registration watchdog; the receive loop (first task) keeps running
            if let old = session {
                // One viewer at a time (F10): a newer viewer replaces the current one.
                old.close()
                session = nil
                viewer = nil
                continuation.yield(.peerLeft)
            }
            session = conn
            viewer = info
            code = nil
            expiresAt = nil
            failures = 0
            sessionGeneration += 1
            continuation.yield(.viewerJoined(info))
            setRegistration(.registering)
            scheduleRegistration(after: 0) // open the next code right away

        case .codeExpired:
            endPending(conn)
            registrationFailed(nil, retryAfter: nil)

        case let .error(reason, retryAfter):
            endPending(conn)
            switch reason {
            case .codeInUse:
                // Collision with a live code: silently pick another one. The rate gate bounds this loop.
                setRegistration(.registering)
                scheduleRegistration(after: 0)
            case .locked:
                let wait = TimeInterval(max(1, retryAfter ?? 60))
                registrationFailed(.locked(retryAt: now().addingTimeInterval(wait)), retryAfter: wait)
            case .badCode:
                registrationFailed(.rejected(reason: "bad_code", retryAt: .distantFuture), retryAfter: nil)
            case .other(let r):
                registrationFailed(.rejected(reason: r, retryAt: .distantFuture), retryAfter: nil)
            }

        case .peerLeft, .answer, .candidate:
            break // not meaningful before viewer-joined
        }
    }

    private func handleSession(_ msg: HostInboundMessage, _ conn: Connection) {
        switch msg {
        case .answer(let sdp): continuation.yield(.answer(sdp: sdp))
        case .candidate(let c): continuation.yield(.candidate(c))
        case .peerLeft, .codeExpired: endSession(conn)
        case .registered, .viewerJoined, .error: break
        }
    }

    private func socketClosed(_ conn: Connection) {
        if conn === pending {
            endPending(conn)
            registrationFailed(.connectionFailed(retryAt: .distantFuture), retryAfter: nil)
        } else if conn === session {
            endSession(conn)
        }
    }

    private func endPending(_ conn: Connection) {
        guard pending === conn else { return }
        pending = nil
        conn.close()
        // A registration that lived a while was healthy; don't let an old failure streak inflate the next delay.
        if let at = conn.registeredAt, now().timeIntervalSince(at) >= 30 { failures = 0 }
        code = nil
        expiresAt = nil
    }

    private func endSession(_ conn: Connection) {
        guard session === conn else { return }
        session = nil
        conn.close()
        viewer = nil
        continuation.yield(.peerLeft)
        refreshState()
    }

    /// Schedule the next registration with exponential backoff (or the server's retryAfter).
    /// `failure` nil means a routine re-register (e.g. code-expired): state goes to `.registering`.
    private func registrationFailed(_ failure: PairingFailure?, retryAfter: TimeInterval?) {
        guard running else { return }
        failures += 1
        let delay = retryAfter ?? min(configuration.maxBackoff, pow(2, Double(failures - 1)))
        let retryAt = now().addingTimeInterval(delay)
        switch failure {
        case nil: setRegistration(.registering)
        case .locked: setRegistration(.error(.locked(retryAt: retryAt)))
        case .connectionFailed: setRegistration(.error(.connectionFailed(retryAt: retryAt)))
        case let .rejected(reason, _): setRegistration(.error(.rejected(reason: reason, retryAt: retryAt)))
        }
        scheduleRegistration(after: delay)
    }
}
