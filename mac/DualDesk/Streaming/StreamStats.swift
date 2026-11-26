import Foundation

/// One snapshot of the outgoing video, taken once per second while streaming.
struct StreamStats: Equatable, Sendable, Encodable {
    /// Negotiated codec, e.g. "H264" or "VP8" (from the `codec` stats of the outbound stream).
    var codec: String?
    /// Its fmtp line, e.g. "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f".
    var codecParameters: String?
    /// WebRTC's encoder name: "VideoToolbox" for the H.264 hardware path, "libvpx" for VP8.
    var encoderImplementation: String?
    /// VideoToolbox's own report for the current compression session ("Compression session
    /// created with hw accl enabled/disabled"); nil until an H.264 session was created.
    var hardwareAccelerated: Bool?
    var powerEfficientEncoder: Bool?
    var frameWidth: Int?
    var frameHeight: Int?
    /// Frames per second leaving the encoder.
    var framesPerSecond: Double?
    /// Frames per second the capturer delivered to WebRTC.
    var captureFramesPerSecond: Double?
    /// Measured from `bytesSent` between this snapshot and the previous one.
    var bitrateBps: Int?
    var targetBitrateBps: Int?
    var availableOutgoingBitrateBps: Int?
    var roundTripTimeMs: Double?
    var framesEncoded: Int?
    var keyFramesEncoded: Int?
    var qualityLimitationReason: String?
    var nackCount: Int?
    var pliCount: Int?
    /// Mean H.264/VP8 quantizer of the frames encoded since the previous snapshot (lower is sharper;
    /// H.264 QP runs 0...51). From `qpSum` / `framesEncoded`.
    var averageQp: Double?
    /// `profile-level-id` of the H.264 bitstream actually produced (read from the encoder's SPS),
    /// e.g. "4d0033" for Main 5.1. The negotiated one is in `codecParameters`.
    var bitstreamProfileLevelId: String?
}

/// A Sendable copy of one RTCStatistics value.
enum StatsValue: Equatable, Sendable {
    case number(Double)
    case bool(Bool)
    case string(String)

    var double: Double? { if case .number(let d) = self { return d } else { return nil } }
    var int: Int? { double.flatMap { $0.isFinite ? Int($0) : nil } }
    var string: String? { if case .string(let s) = self { return s } else { return nil } }
    var bool: Bool? {
        switch self {
        case .bool(let b): return b
        case .number(let d): return d != 0
        case .string: return nil
        }
    }
}

/// A Sendable copy of one RTCStatistics object.
struct StatsEntry: Equatable, Sendable {
    var id: String
    var type: String
    var timestampUs: Double
    var values: [String: StatsValue]
}

/// What the next parse needs from the previous one (bytes and time, for the bitrate).
struct StatsSample: Equatable, Sendable {
    var bytesSent: Double
    var timestampUs: Double
    var qpSum: Double? = nil
    var framesEncoded: Double? = nil
}

enum StreamStatsParser {
    /// Reads the video `outbound-rtp`, its `codec`, the `media-source` and the selected
    /// `candidate-pair`. Returns nil stats when there is no outbound video stream yet.
    static func parse(_ entries: [StatsEntry], previous: StatsSample?) -> (stats: StreamStats?, sample: StatsSample?) {
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let outbound = entries
            .filter { $0.type == "outbound-rtp" && ($0.values["kind"]?.string ?? $0.values["mediaType"]?.string) == "video" }
            .max { ($0.values["bytesSent"]?.double ?? 0) < ($1.values["bytesSent"]?.double ?? 0) }
        guard let out = outbound else { return (nil, previous) }
        let v = out.values

        var s = StreamStats()
        if let codecId = v["codecId"]?.string, let codec = byId[codecId] {
            let mime = codec.values["mimeType"]?.string ?? ""
            s.codec = mime.split(separator: "/").last.map(String.init) ?? mime
            s.codecParameters = codec.values["sdpFmtpLine"]?.string
        }
        s.encoderImplementation = v["encoderImplementation"]?.string
        s.powerEfficientEncoder = v["powerEfficientEncoder"]?.bool
        s.frameWidth = v["frameWidth"]?.int
        s.frameHeight = v["frameHeight"]?.int
        s.framesPerSecond = v["framesPerSecond"]?.double
        s.framesEncoded = v["framesEncoded"]?.int
        s.keyFramesEncoded = v["keyFramesEncoded"]?.int
        s.targetBitrateBps = v["targetBitrate"]?.int
        s.qualityLimitationReason = v["qualityLimitationReason"]?.string
        s.nackCount = v["nackCount"]?.int
        s.pliCount = v["pliCount"]?.int

        if let sourceId = v["mediaSourceId"]?.string, let source = byId[sourceId] {
            s.captureFramesPerSecond = source.values["framesPerSecond"]?.double
        }
        let pair = entries.first { $0.type == "candidate-pair" && $0.values["nominated"]?.bool == true && $0.values["state"]?.string == "succeeded" }
        if let pair {
            s.availableOutgoingBitrateBps = pair.values["availableOutgoingBitrate"]?.int
            s.roundTripTimeMs = pair.values["currentRoundTripTime"]?.double.map { ($0 * 1000 * 10).rounded() / 10 }
        }

        let qpSum = v["qpSum"]?.double
        let sample = v["bytesSent"]?.double.map {
            StatsSample(bytesSent: $0, timestampUs: out.timestampUs, qpSum: qpSum,
                        framesEncoded: qpSum == nil ? nil : v["framesEncoded"]?.double)
        }
        if let sample, let previous, sample.timestampUs > previous.timestampUs, sample.bytesSent >= previous.bytesSent {
            let seconds = (sample.timestampUs - previous.timestampUs) / 1_000_000
            s.bitrateBps = Int(((sample.bytesSent - previous.bytesSent) * 8 / seconds).rounded())
        }
        if let qp = sample?.qpSum, let frames = sample?.framesEncoded,
           let qp0 = previous?.qpSum, let frames0 = previous?.framesEncoded, frames > frames0, qp >= qp0 {
            s.averageQp = ((qp - qp0) / (frames - frames0) * 10).rounded() / 10
        }
        return (s, sample ?? previous)
    }
}
