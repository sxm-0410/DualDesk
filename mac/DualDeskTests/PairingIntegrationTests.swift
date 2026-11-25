import XCTest
@testable import DualDesk

/// Pairs a real PairingClient against a running service with a Node fake viewer (support/fake-viewer.mjs).
/// Skipped unless DUALDESK_TEST_URL is set, e.g. http://localhost:8799 for `wrangler dev --port 8799`.
/// With xcodebuild, pass it as TEST_RUNNER_DUALDESK_TEST_URL=... (xcodebuild strips the prefix for the test process).
@MainActor
final class PairingIntegrationTests: XCTestCase {
    func testPairTwoViewersEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["DUALDESK_TEST_URL"] ?? env["TEST_RUNNER_DUALDESK_TEST_URL"], let base = URL(string: raw) else {
            throw XCTSkip("set DUALDESK_TEST_URL to run against a live service")
        }
        let client = PairingClient(configuration: .init(baseURL: base))
        let events = EventBox()
        let consumer = Task { for await e in client.events { events.append(e) } }
        defer { client.stop(); consumer.cancel() }

        client.start()
        try await until("first registration") { client.state == .waiting && client.code != nil }
        let code1 = try XCTUnwrap(client.code)
        print("[it] registered code1=\(code1) expiresAt=\(String(describing: client.expiresAt))")

        // Viewer 1
        let v1 = try FakeViewer(base: raw, code: code1, width: 1366, height: 768, name: "viewer-one")
        let info1 = ViewerInfo(width: 1366, height: 768, dpr: 2, name: "viewer-one")
        do {
            try await until("viewer 1 joined") { events.items.contains(.viewerJoined(info1)) }
        } catch {
            print("[it] events so far: \(events.items); state=\(client.state)")
            print("[it] viewer 1 output:\n\(try await v1.finish(timeout: 0))")
            throw error
        }
        XCTAssertEqual(client.state, .paired(info1))
        try await until("fresh code after viewer 1") { client.code != nil && client.code != code1 }
        let code2 = try XCTUnwrap(client.code)
        print("[it] viewer-joined \(info1); new code2=\(code2) already registered")

        try await relay(client, events, tag: "one", viewerCode: code1)
        try await until("peer-left 1") { events.items.last == .peerLeft }
        let v1Out = try await v1.finish()
        print("[it] viewer 1 output:\n\(v1Out)")
        XCTAssertEqual(client.state, .waiting)
        XCTAssertEqual(client.code, code2)

        // Viewer 2 with the new code
        let start = events.items.count
        let v2 = try FakeViewer(base: raw, code: code2, width: 2560, height: 1600, name: "viewer-two")
        let info2 = ViewerInfo(width: 2560, height: 1600, dpr: 2, name: "viewer-two")
        try await until("viewer 2 joined") { events.items.dropFirst(start).contains(.viewerJoined(info2)) }
        try await until("fresh code after viewer 2") { client.code != nil && client.code != code2 }
        print("[it] viewer 2 paired; code3=\(client.code!)")
        try await relay(client, events, tag: "two", viewerCode: code2)
        try await until("peer-left 2") { events.items.last == .peerLeft }
        let v2Out = try await v2.finish()
        print("[it] viewer 2 output:\n\(v2Out)")

        client.stop()
        XCTAssertEqual(client.state, .idle)
        print("[it] events: \(events.items)")
    }

    private func relay(_ client: PairingClient, _ events: EventBox, tag: String, viewerCode: String) async throws {
        try await client.send(offer: "offer-\(tag)")
        try await until("answer \(tag)") { events.items.contains(.answer(sdp: "answer-for:offer-\(tag)")) }
        let vc = IceCandidate(candidate: "viewer-candidate:\(viewerCode)", sdpMid: "0", sdpMLineIndex: 0)
        try await until("viewer candidate \(tag)") { events.items.contains(.candidate(vc)) }
        try await client.send(candidate: "host-candidate-\(tag)", sdpMid: "0", sdpMLineIndex: 0)
        print("[it] relay \(tag): offer->answer and candidates both ways OK")
    }

    private func until(_ what: String, timeout: TimeInterval = 15, _ cond: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > deadline { throw Failure(what: what) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    struct Failure: Error, CustomStringConvertible {
        let what: String
        var description: String { "timed out waiting for \(what)" }
    }
}

/// Runs support/fake-viewer.mjs with node.
final class FakeViewer {
    private let process = Process()
    private let out = Pipe()

    init(base: String, code: String, width: Int, height: Int, name: String) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("support/fake-viewer.mjs").path
        // Minimal environment: the test host's DYLD_* / XCTest injection variables must not leak into node.
        let parent = ProcessInfo.processInfo.environment
        var env = ["HOME": parent["HOME"] ?? NSHomeDirectory(), "TMPDIR": parent["TMPDIR"] ?? NSTemporaryDirectory()]
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", parent["PATH"] ?? ""].joined(separator: ":")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", script, base, code, String(width), String(height), name]
        process.environment = env
        process.standardOutput = out
        process.standardError = out
        try process.run()
    }

    /// Waits for the script to exit; throws if it failed.
    func finish(timeout: TimeInterval = 20) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline { process.terminate(); break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if process.terminationStatus != 0 {
            XCTFail("fake viewer exited \(process.terminationStatus):\n\(text)")
        }
        return text
    }
}
