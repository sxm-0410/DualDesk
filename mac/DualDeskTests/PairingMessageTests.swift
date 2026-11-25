import XCTest
@testable import DualDesk

final class PairingMessageTests: XCTestCase {
    private func decode(_ s: String) -> HostInboundMessage? { HostInboundMessage.decode(s) }

    func testDecodeRegistered() {
        XCTAssertEqual(decode(#"{"type":"registered","code":"012345","expiresAt":1700000000000}"#),
                       .registered(code: "012345", expiresAt: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertNil(decode(#"{"type":"registered","code":"12345","expiresAt":1}"#))
        XCTAssertNil(decode(#"{"type":"registered","code":"123456","expiresAt":"soon"}"#))
        XCTAssertNil(decode(#"{"type":"registered","code":123456,"expiresAt":1}"#))
    }

    func testDecodeViewerJoined() {
        XCTAssertEqual(decode(#"{"type":"viewer-joined","viewer":{"width":1366,"height":768,"dpr":2,"name":"iPad"}}"#),
                       .viewerJoined(ViewerInfo(width: 1366, height: 768, dpr: 2, name: "iPad")))
        XCTAssertEqual(decode(#"{"type":"viewer-joined","viewer":{"width":1920.4,"height":1080,"dpr":1.5}}"#),
                       .viewerJoined(ViewerInfo(width: 1920, height: 1080, dpr: 1.5, name: "Viewer")))
        // Out-of-range or wrong types never crash (Int(1e300) would trap without the range check).
        XCTAssertNil(decode(#"{"type":"viewer-joined","viewer":{"width":1e300,"height":1080,"dpr":1}}"#))
        XCTAssertNil(decode(#"{"type":"viewer-joined","viewer":{"width":true,"height":1080,"dpr":1}}"#))
        XCTAssertNil(decode(#"{"type":"viewer-joined","viewer":{"width":0,"height":1080,"dpr":1}}"#))
        XCTAssertNil(decode(#"{"type":"viewer-joined","viewer":"x"}"#))
        XCTAssertNil(decode(#"{"type":"viewer-joined"}"#))
    }

    func testDecodeSimpleAndErrors() {
        XCTAssertEqual(decode(#"{"type":"code-expired"}"#), .codeExpired)
        XCTAssertEqual(decode(#"{"type":"peer-left"}"#), .peerLeft)
        XCTAssertEqual(decode(#"{"type":"error","reason":"code_in_use"}"#), .error(reason: .codeInUse, retryAfter: nil))
        XCTAssertEqual(decode(#"{"type":"error","reason":"bad_code"}"#), .error(reason: .badCode, retryAfter: nil))
        XCTAssertEqual(decode(#"{"type":"error","reason":"locked","retryAfter":42}"#), .error(reason: .locked, retryAfter: 42))
        XCTAssertEqual(decode(#"{"type":"error","reason":"locked","retryAfter":1.2}"#), .error(reason: .locked, retryAfter: 2))
        XCTAssertEqual(decode(#"{"type":"error","reason":"new_thing"}"#), .error(reason: .other("new_thing"), retryAfter: nil))
        XCTAssertNil(decode(#"{"type":"error"}"#))
    }

    func testDecodeRelayed() {
        XCTAssertEqual(decode(#"{"type":"answer","sdp":"v=0\r\n"}"#), .answer(sdp: "v=0\r\n"))
        XCTAssertEqual(decode(#"{"type":"candidate","candidate":"candidate:1 1 udp 1 1.2.3.4 5 typ host","sdpMid":"0","sdpMLineIndex":0}"#),
                       .candidate(IceCandidate(candidate: "candidate:1 1 udp 1 1.2.3.4 5 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        XCTAssertNil(decode(#"{"type":"answer"}"#))
        XCTAssertNil(decode(#"{"type":"candidate","candidate":"c","sdpMid":null,"sdpMLineIndex":0}"#))
        XCTAssertNil(decode(#"{"type":"candidate","candidate":"c","sdpMid":"0","sdpMLineIndex":0.5}"#))
    }

    func testMalformedAndUnknownFramesAreDropped() {
        for s in ["", "null", "[]", "42", "\"x\"", "{", "{}", #"{"type":7}"#, #"{"type":"offer","sdp":"x"}"#,
                  #"{"type":"hello","width":1}"#, #"{"type":"joined"}"#, "\u{0}", String(repeating: "a", count: 100_000),
                  #"{"type":"answer","sdp":""# + String(repeating: "a", count: 17_000) + #""}"#] {
            XCTAssertNil(decode(s), String(s.prefix(40)))
        }
    }

    func testEncodeExactShapes() throws {
        XCTAssertEqual(try HostOutboundMessage.offer(sdp: "v=0\r\na=x/y").encode(), #"{"sdp":"v=0\r\na=x/y","type":"offer"}"#)
        let c = try HostOutboundMessage.candidate(IceCandidate(candidate: "candidate:1", sdpMid: "0", sdpMLineIndex: 1)).encode()
        XCTAssertEqual(c, #"{"candidate":"candidate:1","sdpMLineIndex":1,"sdpMid":"0","type":"candidate"}"#)

        // Round trip through JSONSerialization to check field types, not just text.
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(c.utf8)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["type", "candidate", "sdpMid", "sdpMLineIndex"])
        XCTAssertEqual(obj["sdpMLineIndex"] as? Int, 1)
    }

    func testEncodeEnforcesServiceLimits() {
        XCTAssertNoThrow(try HostOutboundMessage.offer(sdp: String(repeating: "a", count: 12 * 1024)).encode())
        XCTAssertThrowsError(try HostOutboundMessage.offer(sdp: String(repeating: "a", count: 12 * 1024 + 1)).encode()) {
            XCTAssertEqual($0 as? SignalingSendError, .messageTooLarge)
        }
        // 12 KiB of UTF-16 units but escaped control characters push the frame over 16 KiB.
        XCTAssertThrowsError(try HostOutboundMessage.offer(sdp: String(repeating: "\u{1}", count: 12 * 1024)).encode())
        XCTAssertThrowsError(try HostOutboundMessage.candidate(IceCandidate(candidate: String(repeating: "c", count: 2049), sdpMid: "0", sdpMLineIndex: 0)).encode())
        XCTAssertThrowsError(try HostOutboundMessage.candidate(IceCandidate(candidate: "c", sdpMid: String(repeating: "m", count: 65), sdpMLineIndex: 0)).encode())
    }

    func testHostSocketURL() {
        func u(_ base: String) -> String? {
            PairingClient.hostSocketURL(baseURL: URL(string: base)!, code: "012345")?.absoluteString
        }
        XCTAssertEqual(u("https://dualdesk.sxm-labs.workers.dev"), "wss://dualdesk.sxm-labs.workers.dev/ws/host?code=012345")
        XCTAssertEqual(u("https://example.com/"), "wss://example.com/ws/host?code=012345")
        XCTAssertEqual(u("http://localhost:8799"), "ws://localhost:8799/ws/host?code=012345")
        XCTAssertEqual(u("ws://127.0.0.1:8799/"), "ws://127.0.0.1:8799/ws/host?code=012345")
        XCTAssertEqual(u("wss://example.com/prefix/"), "wss://example.com/prefix/ws/host?code=012345")
        XCTAssertNil(u("ftp://example.com"))
    }
}
