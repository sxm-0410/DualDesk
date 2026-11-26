import Combine
import XCTest
@testable import DualDesk

/// In-memory transport: the test plays the service by pushing frames.
final class FakeTransport: SignalingTransport, @unchecked Sendable {
    let url: URL
    let code: String
    private let lock = NSLock()
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var _closed = false
    private var _sent: [String] = []

    struct Closed: Error {}

    init(url: URL) {
        self.url = url
        code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code" }?.value ?? ""
    }

    var sent: [String] { lock.withLock { _sent } }
    var isClosed: Bool { lock.withLock { _closed } }

    func push(_ text: String) {
        lock.lock()
        if let w = waiter { waiter = nil; lock.unlock(); w.resume(returning: text) } else { inbox.append(text); lock.unlock() }
    }

    /// Simulate the server closing the socket.
    func drop() { close() }

    func send(_ text: String) async throws {
        try lock.withLock {
            if _closed { throw Closed() }
            _sent.append(text)
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            lock.lock()
            if !inbox.isEmpty { let t = inbox.removeFirst(); lock.unlock(); c.resume(returning: t) }
            else if _closed { lock.unlock(); c.resume(throwing: Closed()) }
            else { waiter = c; lock.unlock() }
        }
    }

    func close() {
        lock.lock()
        _closed = true
        let w = waiter; waiter = nil
        lock.unlock()
        w?.resume(throwing: Closed())
    }
}

/// Records opened sockets; `onOpen` scripts the service's reply. Clock and sleeps are virtual.
final class FakeService: @unchecked Sendable {
    private let lock = NSLock()
    private var _opened: [FakeTransport] = []
    private var _sleeps: [TimeInterval] = []
    private var _now = Date(timeIntervalSince1970: 1_000_000)
    var onOpen: (FakeTransport) -> Void = { t in
        t.push(#"{"type":"registered","code":"\#(t.code)","expiresAt":1700000000000}"#)
    }

    var opened: [FakeTransport] { lock.withLock { _opened } }
    var sleeps: [TimeInterval] { lock.withLock { _sleeps } }
    var now: Date { lock.withLock { _now } }

    var factory: SignalingTransportFactory {
        { [self] url in
            let t = FakeTransport(url: url)
            lock.withLock { _opened.append(t) }
            onOpen(t)
            return t
        }
    }

    /// Virtual sleep: advances the clock and yields. Watchdog-length sleeps (>= 1000 s) never return,
    /// so the registration timeout does not fire in these tests.
    var sleep: @Sendable (TimeInterval) async throws -> Void {
        { [self] d in
            if d >= 1000 { try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000); return }
            lock.withLock { _sleeps.append(d); _now = _now.addingTimeInterval(d) }
            await Task.yield()
            try Task.checkCancellation()
        }
    }
}

@MainActor
final class PairingClientTests: XCTestCase {
    private func makeClient(_ svc: FakeService, codes: [String]? = nil, maxPerMinute: Int = 15) -> PairingClient {
        var cfg = PairingClient.Configuration(baseURL: URL(string: "http://localhost:1")!)
        cfg.maxRegistrationsPerMinute = maxPerMinute
        cfg.registrationTimeout = 5000
        var queue = codes ?? []
        let gen: () -> String = { queue.isEmpty ? PairingCode.generate() : queue.removeFirst() }
        return PairingClient(configuration: cfg, transportFactory: svc.factory, codeGenerator: gen,
                             now: { svc.now }, sleep: svc.sleep)
    }

    private func until(_ what: String = "condition", timeout: TimeInterval = 2, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func collect(_ client: PairingClient) -> EventBox {
        let box = EventBox()
        Task { for await e in client.events { box.append(e) } }
        return box
    }

    func testRegistersAndPublishesCode() async {
        let svc = FakeService()
        let client = makeClient(svc, codes: ["111111"])
        XCTAssertEqual(client.state, .idle)
        client.start()
        await until("waiting") { client.state == .waiting }
        XCTAssertEqual(client.code, "111111")
        XCTAssertEqual(client.expiresAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(svc.opened.first?.url.absoluteString, "ws://localhost:1/ws/host?code=111111")
        client.stop()
        XCTAssertEqual(client.state, .idle)
        XCTAssertNil(client.code)
        XCTAssertTrue(svc.opened[0].isClosed)
    }

    func testCodeInUseSilentlyRetriesWithNewCode() async {
        let svc = FakeService()
        svc.onOpen = { t in
            if t.code == "111111" { t.push(#"{"type":"error","reason":"code_in_use"}"#); t.drop() }
            else { t.push(#"{"type":"registered","code":"\#(t.code)","expiresAt":1700000000000}"#) }
        }
        let client = makeClient(svc, codes: ["111111", "222222"])
        var states: [PairingClient.State] = []
        let sub = client.$state.sink { states.append($0) }
        client.start()
        await until("waiting") { client.state == .waiting }
        XCTAssertEqual(client.code, "222222")
        XCTAssertEqual(svc.opened.map(\.code), ["111111", "222222"])
        XCTAssertTrue(svc.sleeps.isEmpty, "no backoff for code_in_use")
        XCTAssertFalse(states.contains { if case .error = $0 { return true } else { return false } })
        sub.cancel()
        client.stop()
    }

    func testLockedBacksOffForRetryAfter() async {
        let svc = FakeService()
        svc.onOpen = { t in
            if t.code == "111111" { t.push(#"{"type":"error","reason":"locked","retryAfter":37}"#); t.drop() }
            else { t.push(#"{"type":"registered","code":"\#(t.code)","expiresAt":1700000000000}"#) }
        }
        let client = makeClient(svc, codes: ["111111", "222222"])
        client.start()
        await until("waiting") { client.state == .waiting }
        XCTAssertEqual(svc.sleeps, [37])
        XCTAssertEqual(svc.opened.count, 2)
        client.stop()
    }

    func testDropsBackOffExponentiallyCappedAt30() async {
        let svc = FakeService()
        svc.onOpen = { t in t.drop() } // service unreachable
        let client = makeClient(svc, maxPerMinute: 1000)
        client.start()
        await until("8 attempts") { svc.opened.count >= 8 }
        client.stop()
        XCTAssertEqual(Array(svc.sleeps.prefix(7)), [1, 2, 4, 8, 16, 30, 30])
    }

    func testRateGateNeverExceedsBudget() async {
        let svc = FakeService()
        svc.onOpen = { t in t.push(#"{"type":"error","reason":"code_in_use"}"#); t.drop() }
        let client = makeClient(svc, maxPerMinute: 15)
        client.start()
        await until("20 attempts") { svc.opened.count >= 20 }
        client.stop()
        // 15 immediate attempts, then the gate waits for the 60 s window to roll before the 16th.
        XCTAssertEqual(svc.sleeps.first, 60)
        XCTAssertGreaterThanOrEqual(svc.now.timeIntervalSince(Date(timeIntervalSince1970: 1_000_000)), 60)
    }

    func testViewerJoinedPairsAndRegistersFreshCode() async throws {
        let svc = FakeService()
        let client = makeClient(svc, codes: ["111111", "222222", "333333"])
        let events = collect(client)
        client.start()
        await until("waiting") { client.state == .waiting }
        let first = svc.opened[0]
        first.push(#"{"type":"viewer-joined","viewer":{"width":1366,"height":768,"dpr":2,"name":"iPad"}}"#)
        let info = ViewerInfo(width: 1366, height: 768, dpr: 2, name: "iPad")
        await until("paired + new code") { client.state == .paired(info) && client.code == "222222" }
        XCTAssertEqual(events.items.first, .viewerJoined(info))
        XCTAssertFalse(first.isClosed, "old socket stays as the signaling channel")

        // Relay both ways on the first socket only.
        try await client.send(offer: "OFFER")
        try await client.send(candidate: "cand", sdpMid: "0", sdpMLineIndex: 0)
        XCTAssertEqual(first.sent, [#"{"sdp":"OFFER","type":"offer"}"#,
                                    #"{"candidate":"cand","sdpMLineIndex":0,"sdpMid":"0","type":"candidate"}"#])
        XCTAssertTrue(svc.opened[1].sent.isEmpty)
        first.push(#"{"type":"answer","sdp":"ANSWER"}"#)
        first.push("not json")
        first.push(#"{"type":"brand-new"}"#)
        first.push(#"{"type":"candidate","candidate":"vc","sdpMid":"0","sdpMLineIndex":0}"#)
        first.push(#"{"type":"peer-left"}"#)
        await until("peer-left") { events.items.count == 4 }
        XCTAssertEqual(events.items, [.viewerJoined(info), .answer(sdp: "ANSWER"),
                                      .candidate(IceCandidate(candidate: "vc", sdpMid: "0", sdpMLineIndex: 0)), .peerLeft])
        XCTAssertEqual(client.state, .waiting)
        XCTAssertEqual(client.code, "222222")
        XCTAssertTrue(first.isClosed)
        do { try await client.send(offer: "x"); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? SignalingSendError, .notPaired)
        }
        client.stop()
    }

    func testSecondViewerReplacesFirst() async {
        let svc = FakeService()
        let client = makeClient(svc, codes: ["111111", "222222", "333333"])
        let events = collect(client)
        client.start()
        await until("waiting") { client.state == .waiting }
        svc.opened[0].push(#"{"type":"viewer-joined","viewer":{"width":1,"height":1,"dpr":1,"name":"A"}}"#)
        await until("second code") { client.code == "222222" }
        svc.opened[1].push(#"{"type":"viewer-joined","viewer":{"width":2,"height":2,"dpr":1,"name":"B"}}"#)
        await until("third code") { client.code == "333333" }
        XCTAssertTrue(svc.opened[0].isClosed)
        XCTAssertEqual(client.viewer?.name, "B")
        XCTAssertEqual(events.items.count, 3)
        XCTAssertEqual(events.items[1], .peerLeft)
        client.stop()
        await until("stop peer-left") { events.items.count == 4 }
        XCTAssertEqual(events.items.last, .peerLeft)
        XCTAssertTrue(svc.opened.allSatisfy(\.isClosed))
    }

    func testCloseViewerSessionClosesOnlyTheSessionSocketAndKeepsTheNextCode() async {
        let svc = FakeService()
        let client = makeClient(svc, codes: ["111111", "222222", "333333"])
        let events = collect(client)
        client.start()
        await until("waiting") { client.state == .waiting }
        client.closeViewerSession() // no session: no-op
        XCTAssertFalse(svc.opened[0].isClosed)
        XCTAssertEqual(client.sessionGeneration, 0)

        svc.opened[0].push(#"{"type":"viewer-joined","viewer":{"width":1,"height":1,"dpr":1,"name":"A"}}"#)
        await until("second code") { client.code == "222222" && client.state == .paired(ViewerInfo(width: 1, height: 1, dpr: 1, name: "A")) }
        XCTAssertEqual(client.sessionGeneration, 1)

        client.closeViewerSession(generation: 2) // not the active session: ignored
        XCTAssertFalse(svc.opened[0].isClosed)
        XCTAssertNotNil(client.viewer)

        client.closeViewerSession(generation: 1)
        XCTAssertTrue(svc.opened[0].isClosed)
        XCTAssertNil(client.viewer)
        XCTAssertEqual(client.state, .waiting)
        XCTAssertEqual(client.code, "222222", "the next code stays registered")
        XCTAssertFalse(svc.opened[1].isClosed)
        await until("peer-left") { events.items.count == 2 }
        XCTAssertEqual(events.items.last, .peerLeft)
        do { try await client.send(offer: "x"); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? SignalingSendError, .notPaired)
        }

        // The pairing machine carries on: the next viewer pairs on the next code.
        svc.opened[1].push(#"{"type":"viewer-joined","viewer":{"width":2,"height":2,"dpr":1,"name":"B"}}"#)
        await until("third code") { client.code == "333333" && client.viewer?.name == "B" }
        XCTAssertEqual(client.sessionGeneration, 2)
        XCTAssertEqual(svc.opened.count, 3)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(events.items.count, 3, "closing emits exactly one peer-left")
        client.stop()
    }

    func testCodeExpiredReRegisters() async {
        let svc = FakeService()
        let client = makeClient(svc, codes: ["111111", "222222"])
        client.start()
        await until("waiting") { client.state == .waiting }
        svc.opened[0].push(#"{"type":"code-expired"}"#)
        svc.opened[0].drop()
        await until("new code") { client.code == "222222" && client.state == .waiting }
        XCTAssertEqual(svc.opened.count, 2)
        client.stop()
    }
}

final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [SignalingEvent] = []
    var items: [SignalingEvent] { lock.withLock { _items } }
    func append(_ e: SignalingEvent) { lock.withLock { _items.append(e) } }
}
