import Foundation

/// Viewer description carried by `viewer-joined` (the viewer's `hello`, sanitized by the service).
struct ViewerInfo: Equatable, Sendable {
    var width: Int
    var height: Int
    var dpr: Double
    var name: String
}

/// One ICE candidate, in the exact shape the service relays: `{type:"candidate", candidate, sdpMid, sdpMLineIndex}`.
struct IceCandidate: Equatable, Sendable {
    var candidate: String
    var sdpMid: String
    var sdpMLineIndex: Int
}

/// `error.reason` values the service sends to a host.
enum HostErrorReason: Equatable, Sendable {
    case codeInUse
    case badCode
    case locked
    case other(String)

    init(_ raw: String) {
        switch raw {
        case "code_in_use": self = .codeInUse
        case "bad_code": self = .badCode
        case "locked": self = .locked
        default: self = .other(raw)
        }
    }
}

/// Messages a host socket can receive. Anything else (unknown `type`, malformed JSON, wrong field types) decodes to nil.
enum HostInboundMessage: Equatable, Sendable {
    case registered(code: String, expiresAt: Date)
    case viewerJoined(ViewerInfo)
    case codeExpired
    case peerLeft
    case error(reason: HostErrorReason, retryAfter: Int?)
    case answer(sdp: String)
    case candidate(IceCandidate)

    /// Mirrors the service's MAX_MSG_BYTES; larger frames are never legitimate.
    static let maxFrameBytes = 16 * 1024

    static func decode(_ text: String) -> HostInboundMessage? {
        guard text.utf8.count <= maxFrameBytes, let data = text.data(using: .utf8) else { return nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "registered":
            guard let code = obj["code"] as? String, PairingCode.isValid(code),
                  let ms = number(obj["expiresAt"]), ms > 0, ms < 1e15 else { return nil }
            return .registered(code: code, expiresAt: Date(timeIntervalSince1970: ms / 1000))
        case "viewer-joined":
            guard let v = obj["viewer"] as? [String: Any],
                  let w = number(v["width"]), let h = number(v["height"]), let d = number(v["dpr"]),
                  w >= 1, w <= 100_000, h >= 1, h <= 100_000, d > 0, d <= 100 else { return nil }
            let name = (v["name"] as? String).map { String($0.prefix(64)) } ?? ""
            return .viewerJoined(ViewerInfo(width: Int(w.rounded()), height: Int(h.rounded()), dpr: d,
                                            name: name.isEmpty ? "Viewer" : name))
        case "code-expired":
            return .codeExpired
        case "peer-left":
            return .peerLeft
        case "error":
            guard let reason = obj["reason"] as? String else { return nil }
            var retryAfter: Int?
            if let r = number(obj["retryAfter"]), r >= 0, r <= 86_400 { retryAfter = Int(r.rounded(.up)) }
            return .error(reason: HostErrorReason(reason), retryAfter: retryAfter)
        case "answer":
            guard let sdp = obj["sdp"] as? String else { return nil }
            return .answer(sdp: sdp)
        case "candidate":
            guard let c = obj["candidate"] as? String, let mid = obj["sdpMid"] as? String,
                  let idx = number(obj["sdpMLineIndex"]), idx >= 0, idx <= 65_535, idx == idx.rounded() else { return nil }
            return .candidate(IceCandidate(candidate: c, sdpMid: mid, sdpMLineIndex: Int(idx)))
        default:
            return nil
        }
    }

    /// A finite JSON number (booleans, which JSONSerialization also bridges to NSNumber, are rejected).
    private static func number(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
}

enum SignalingSendError: Error, Equatable {
    /// No viewer is paired, so there is no signaling channel to send on.
    case notPaired
    /// The message would exceed a service limit (sdp 12 KiB, candidate 2048, sdpMid 64, frame 16 KiB) and be dropped.
    case messageTooLarge
    /// The socket is closed or the write failed.
    case transportClosed
}

/// Messages the host sends after pairing, encoded exactly as docs/protocol.md specifies.
enum HostOutboundMessage: Equatable, Sendable {
    case offer(sdp: String)
    case candidate(IceCandidate)

    // Service limits (server/src/logic.ts sanitizeRelay). JS string length counts UTF-16 code units.
    static let maxSdpLength = 12 * 1024
    static let maxCandidateLength = 2048
    static let maxSdpMidLength = 64

    private struct Offer: Encodable { let type = "offer"; let sdp: String }
    private struct Candidate: Encodable {
        let type = "candidate"; let candidate: String; let sdpMid: String; let sdpMLineIndex: Int
    }

    func encode() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        switch self {
        case .offer(let sdp):
            guard sdp.utf16.count <= Self.maxSdpLength else { throw SignalingSendError.messageTooLarge }
            data = try encoder.encode(Offer(sdp: sdp))
        case .candidate(let c):
            guard c.candidate.utf16.count <= Self.maxCandidateLength, c.sdpMid.utf16.count <= Self.maxSdpMidLength
            else { throw SignalingSendError.messageTooLarge }
            data = try encoder.encode(Candidate(candidate: c.candidate, sdpMid: c.sdpMid, sdpMLineIndex: c.sdpMLineIndex))
        }
        guard data.count <= HostInboundMessage.maxFrameBytes else { throw SignalingSendError.messageTooLarge }
        return String(decoding: data, as: UTF8.self)
    }
}
