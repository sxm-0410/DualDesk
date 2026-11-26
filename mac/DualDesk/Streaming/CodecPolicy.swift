import Foundation

// Codec choices for the host's single sendonly video track. Pure functions, unit tested.

/// Name and fmtp parameters of one codec capability (RTCRtpCodecCapability, RTCVideoCodecInfo).
struct CodecDescriptor: Equatable, Sendable {
    var name: String
    var parameters: [String: String] = [:]
}

enum CodecPreference {
    /// Order for `RTCRtpTransceiver.setCodecPreferences`:
    /// 1. H.264 (VideoToolbox hardware encoder): Constrained High, High, Main, Constrained
    ///    Baseline, then any other H.264 profile; packetization-mode=1 before 0. The viewer keeps
    ///    this order, so it picks the most efficient profile it can decode (Chrome: Main;
    ///    Safari: Constrained High; Firefox: Constrained Baseline).
    /// 2. VP8, the fallback when the viewer has no H.264 decoder (software libvpx).
    /// 3. rtx, red, ulpfec (retransmission and FEC for the codecs above).
    /// Dropped: VP9, AV1, H265 (software encoders here, or no use) and flexfec.
    /// The viewer answers in this order, so H.264 is negotiated whenever it supports H.264.
    static func ordered<T>(_ codecs: [T], descriptor: (T) -> CodecDescriptor) -> [T] {
        codecs.enumerated()
            .compactMap { index, codec in rank(descriptor(codec)).map { (rank: $0, index: index, codec: codec) } }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.codec)
    }

    static func ordered(_ codecs: [CodecDescriptor]) -> [CodecDescriptor] {
        ordered(codecs) { $0 }
    }

    /// Lower is preferred; nil means "do not offer".
    static func rank(_ codec: CodecDescriptor) -> Int? {
        switch codec.name.uppercased() {
        case "H264":
            let profile = String((codec.parameters["profile-level-id"] ?? "").lowercased().prefix(4))
            let profileRank: Int
            switch profile {
            case "640c": profileRank = 0 // Constrained High
            case "6400": profileRank = 1 // High (no B-frames from WebRTC's encoder)
            case "4d00": profileRank = 2 // Main
            case "42e0": profileRank = 3 // Constrained Baseline
            default: profileRank = 4
            }
            let modeRank = codec.parameters["packetization-mode"] == "1" ? 0 : 1
            return profileRank * 2 + modeRank
        case "VP8": return 10
        case "RTX": return 20
        case "RED": return 21
        case "ULPFEC": return 22
        default: return nil
        }
    }

    static func isResilience(_ name: String) -> Bool {
        ["RTX", "RED", "ULPFEC", "FLEXFEC-03"].contains(name.uppercased())
    }
}

/// H.264 `profile-level-id` handling for the VideoToolbox encoder.
///
/// Browsers answer H.264 with level 3.1 (`...1f`), the level of 1280x720@30. WebRTC's
/// RTCVideoEncoderH264 derives its frame-rate ceiling from the negotiated level
/// (max luma samples per second / frame size), which is 13 fps at 1920x1080. The SDP stays as
/// negotiated (`level-asymmetry-allowed=1`); only the encoder DualDesk creates is told level
/// 5.1, which covers 2560x1440 at 60 fps. Decoders do not enforce the level, Chrome included.
enum H264ProfileLevel {
    /// Level 5.1 (level_idc 51 = 0x33).
    static let streamLevel: UInt8 = 0x33

    /// H.264 profiles DualDesk offers on top of WebRTC's (Constrained High 640c1f, Constrained
    /// Baseline 42e01f): High and Main, both encoded by VideoToolbox in hardware.
    static let additionalProfiles = ["64001f", "4d001f"]

    /// `profileLevelId` with its level byte raised to at least `level`. Anything that is not
    /// six hex digits comes back unchanged.
    static func raisingLevel(of profileLevelId: String, toAtLeast level: UInt8 = streamLevel) -> String {
        guard profileLevelId.count == 6, profileLevelId.allSatisfy(\.isHexDigit),
              let current = UInt8(profileLevelId.suffix(2), radix: 16) else { return profileLevelId }
        guard current < level else { return profileLevelId }
        let hex = String(level, radix: 16)
        return String(profileLevelId.prefix(4)) + (hex.count == 1 ? "0" + hex : hex)
    }

    /// The codec parameters to build the H.264 encoder with.
    static func encoderParameters(_ parameters: [String: String]) -> [String: String] {
        var p = parameters
        if let id = p["profile-level-id"] { p["profile-level-id"] = raisingLevel(of: id) }
        return p
    }
}

/// Reads an encoded H.264 access unit (Annex B, as WebRTC's VideoToolbox encoder emits it).
enum H264Bitstream {
    /// `profile-level-id` (profile_idc, constraint flags, level_idc as six hex digits) of the
    /// first SPS (NAL type 7) in `annexB`, e.g. "42e033" or "4d0033"; nil without an SPS.
    static func profileLevelId(inAnnexB annexB: Data) -> String? {
        let bytes = [UInt8](annexB.prefix(4096))
        var i = 0
        while i + 3 < bytes.count {
            // Start code 00 00 01 (a 4-byte 00 00 00 01 ends with the same three bytes).
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let header = i + 3
                if header + 3 < bytes.count, bytes[header] & 0x1F == 7 {
                    return bytes[(header + 1)...(header + 3)].map { String(format: "%02x", $0) }.joined()
                }
                i = header
            } else {
                i += 1
            }
        }
        return nil
    }
}

/// Just enough SDP reading to report what was negotiated and to test what is offered.
enum SDPInspector {
    struct Codec: Equatable, Sendable {
        var payloadType: Int
        var name: String
        var fmtp: String?
    }

    /// `m=` media kinds in order ("video", "audio", "application").
    static func mediaKinds(in sdp: String) -> [String] {
        lines(sdp).compactMap { line in
            guard line.hasPrefix("m=") else { return nil }
            return line.dropFirst(2).split(separator: " ").first.map(String.init)
        }
    }

    /// The video section's codecs, in the section's payload order.
    static func videoCodecs(in sdp: String) -> [Codec] {
        let section = videoSection(sdp)
        guard let mline = section.first else { return [] }
        let payloads = mline.split(separator: " ").dropFirst(3).compactMap { Int($0) }
        var names: [Int: String] = [:]
        var fmtps: [Int: String] = [:]
        for line in section {
            if let (pt, rest) = attribute("a=rtpmap:", line) {
                names[pt] = rest.split(separator: "/").first.map(String.init)
            } else if let (pt, rest) = attribute("a=fmtp:", line) {
                fmtps[pt] = rest
            }
        }
        return payloads.map { Codec(payloadType: $0, name: names[$0] ?? "?", fmtp: fmtps[$0]) }
    }

    /// The codec the host will send with: the first media codec of the answer's video section.
    static func primaryVideoCodec(in sdp: String) -> Codec? {
        videoCodecs(in: sdp).first { !CodecPreference.isResilience($0.name) }
    }

    /// `sendonly` / `recvonly` / `sendrecv` / `inactive` of the video section.
    static func videoDirection(in sdp: String) -> String? {
        let directions: Set<String> = ["a=sendonly", "a=recvonly", "a=sendrecv", "a=inactive"]
        return videoSection(sdp).first(where: directions.contains).map { String($0.dropFirst(2)) }
    }

    private static func lines(_ sdp: String) -> [String] {
        sdp.split(whereSeparator: \.isNewline).map(String.init)
    }

    private static func videoSection(_ sdp: String) -> [String] {
        var out: [String] = []
        var inVideo = false
        for line in lines(sdp) {
            if line.hasPrefix("m=") { inVideo = line.hasPrefix("m=video ") }
            if inVideo { out.append(line) }
        }
        return out
    }

    private static func attribute(_ prefix: String, _ line: String) -> (Int, String)? {
        guard line.hasPrefix(prefix) else { return nil }
        let body = line.dropFirst(prefix.count)
        guard let space = body.firstIndex(of: " "), let pt = Int(body[..<space]) else { return nil }
        return (pt, String(body[body.index(after: space)...]))
    }
}
