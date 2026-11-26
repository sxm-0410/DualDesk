import Foundation
import os
import WebRTC

/// Connection state of one viewer's peer connection (RTCPeerConnectionState).
enum PeerConnectionState: String, Sendable {
    case new, connecting, connected, disconnected, failed, closed
}

struct StreamSessionConfiguration: Equatable, Sendable {
    /// docs/protocol.md: host candidates on the LAN first; a public STUN server only so browsers
    /// that hide host candidates behind mDNS still resolve.
    static let defaultIceServers = ["stun:stun.cloudflare.com:3478"]

    var iceServers = defaultIceServers
    var plan: VideoEncodingPlan
}

/// One viewer's WebRTC connection: the host offers a single sendonly video track (no audio, no
/// data channel). The real one is `WebRTCStreamSession`; unit tests use a fake.
@MainActor
protocol StreamSession: AnyObject {
    /// Where capturers deliver frames (the session's RTCVideoSource). Nil for fakes.
    var frameSink: RTCVideoCapturerDelegate? { get }
    /// Local ICE candidates, on main. Candidates without an sdpMid are not reported (the
    /// service drops them; docs/protocol.md).
    var onLocalCandidate: ((IceCandidate) -> Void)? { get set }
    var onConnectionState: ((PeerConnectionState) -> Void)? { get set }

    /// Creates the offer and sets it as the local description. Returns its SDP.
    func makeOffer() async throws -> String
    func applyAnswer(_ sdp: String) async throws
    func addRemoteCandidate(_ candidate: IceCandidate) async throws
    /// Bitrate cap, frame-rate cap and degradation preference, applied live.
    func apply(_ plan: VideoEncodingPlan)
    func collectStats() async -> StreamStats?
    func close()
}

enum StreamSessionError: Error, CustomStringConvertible {
    case peerConnectionUnavailable
    case transceiverUnavailable
    case webrtc(String)

    var description: String {
        switch self {
        case .peerConnectionUnavailable: return "WebRTC could not create a peer connection"
        case .transceiverUnavailable: return "WebRTC could not add the video transceiver"
        case .webrtc(let m): return m
        }
    }
}

// MARK: - Process-wide WebRTC objects

/// One RTCPeerConnectionFactory for every session (it owns WebRTC's threads), with DualDesk's
/// encoder factory and the VideoToolbox diagnostics logger.
final class WebRTCRuntime: @unchecked Sendable {
    static let shared = WebRTCRuntime()

    let factory: RTCPeerConnectionFactory
    let diagnostics = EncoderDiagnostics()

    private init() {
        RTCInitializeSSL()
        diagnostics.start()
        factory = RTCPeerConnectionFactory(encoderFactory: DualDeskVideoEncoderFactory(diagnostics: diagnostics),
                                           decoderFactory: RTCDefaultVideoDecoderFactory())
    }
}

/// Reads WebRTC's own log for what its VideoToolbox H.264 encoder reports about each compression
/// session: "Compression session created with hw accl enabled" (hardware) or "... disabled".
final class EncoderDiagnostics: @unchecked Sendable {
    private let logger = RTCCallbackLogger()
    private let lock = NSLock()
    private var _hardwareAccelerated: Bool?
    private var _warnings: [String] = []
    private var _bitstreamProfileLevelId: String?
    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "webrtc")

    /// From the most recently created H.264 compression session; nil before the first one.
    var hardwareAccelerated: Bool? { lock.withLock { _hardwareAccelerated } }
    /// `profile-level-id` read from the SPS of the most recent H.264 key frame (what the viewer
    /// actually decodes, which may differ from what the SDP says; see `H264ProfileLevel`).
    var bitstreamProfileLevelId: String? { lock.withLock { _bitstreamProfileLevelId } }

    func recordBitstream(profileLevelId: String) {
        lock.withLock { _bitstreamProfileLevelId = profileLevelId }
    }
    /// Encoder warnings seen so far (for example a frame rate above the H.264 level's limit).
    var warnings: [String] { lock.withLock { _warnings } }

    func start() {
        logger.severity = .info
        logger.start { [weak self] message in self?.consume(message) }
    }

    func consume(_ message: String) {
        if message.contains("Compression session created with hw accl enabled") {
            lock.withLock { _hardwareAccelerated = true }
        } else if message.contains("Compression session created with hw accl disabled") {
            lock.withLock { _hardwareAccelerated = false }
            Self.log.error("VideoToolbox created a SOFTWARE H.264 session")
        } else if message.contains("maximal allowed frame rate") {
            let line = message.trimmingCharacters(in: .whitespacesAndNewlines)
            lock.withLock { if _warnings.count < 20 { _warnings.append(line) } }
            Self.log.error("\(line, privacy: .public)")
        }
    }
}

/// WebRTC's default encoders (VideoToolbox H.264 on macOS, libvpx VP8), except that the H.264
/// encoder is built for level 5.1 instead of the negotiated level (see `H264ProfileLevel`).
final class DualDeskVideoEncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let base = RTCDefaultVideoEncoderFactory()
    private let diagnostics: EncoderDiagnostics?

    init(diagnostics: EncoderDiagnostics? = nil) {
        self.diagnostics = diagnostics
        super.init()
    }

    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        guard info.name == kRTCVideoCodecH264Name else { return base.createEncoder(info) }
        let adjusted = RTCVideoCodecInfo(name: info.name, parameters: H264ProfileLevel.encoderParameters(info.parameters))
        return DiagnosticH264Encoder(codecInfo: adjusted, diagnostics: diagnostics)
    }

    /// WebRTC's list (H.264 Constrained High and Constrained Baseline, VP8, ...) plus H.264 High
    /// and Main, which VideoToolbox encodes in hardware too. Chrome's receiver lists Main
    /// (4d001f) but not Constrained High, so Chrome negotiates Main (CABAC entropy coding) instead
    /// of Constrained Baseline. WebRTC's encoder never uses B-frames (`AllowFrameReordering` off),
    /// whatever the profile.
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var codecs = base.supportedCodecs()
        let extra = H264ProfileLevel.additionalProfiles.map {
            RTCVideoCodecInfo(name: kRTCVideoCodecH264Name, parameters: [
                "profile-level-id": $0, "packetization-mode": "1", "level-asymmetry-allowed": "1",
            ])
        }
        let firstH264 = codecs.firstIndex { $0.name == kRTCVideoCodecH264Name } ?? 0
        codecs.insert(contentsOf: extra, at: min(codecs.count, firstH264 + 1))
        return codecs
    }
}

/// WebRTC's VideoToolbox H.264 encoder, unchanged, plus one observation: the SPS of each key
/// frame is read so `EncoderDiagnostics.bitstreamProfileLevelId` reports the profile and level the
/// viewer really decodes. Every call is forwarded as is.
final class DiagnosticH264Encoder: NSObject, RTCVideoEncoder {
    private let inner: RTCVideoEncoderH264
    private let diagnostics: EncoderDiagnostics?

    init(codecInfo: RTCVideoCodecInfo, diagnostics: EncoderDiagnostics?) {
        inner = RTCVideoEncoderH264(codecInfo: codecInfo)
        self.diagnostics = diagnostics
        super.init()
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        guard let callback, let diagnostics else { inner.setCallback(callback); return }
        inner.setCallback { image, info in
            if image.frameType == .videoFrameKey, let id = H264Bitstream.profileLevelId(inAnnexB: image.buffer) {
                diagnostics.recordBitstream(profileLevelId: id)
            }
            return callback(image, info)
        }
    }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        inner.startEncode(with: settings, numberOfCores: numberOfCores)
    }

    func release() -> Int { inner.release() }

    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: RTCCodecSpecificInfo?, frameTypes: [NSNumber]) -> Int {
        inner.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        inner.setBitrate(bitrateKbit, framerate: framerate)
    }

    func implementationName() -> String { inner.implementationName() }
    func scalingSettings() -> RTCVideoEncoderQpThresholds? { inner.scalingSettings() }
    var resolutionAlignment: Int { inner.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { inner.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { inner.supportsNativeHandle }
}

// MARK: - The real session

@MainActor
final class WebRTCStreamSession: StreamSession {
    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "webrtc")

    var onLocalCandidate: ((IceCandidate) -> Void)?
    var onConnectionState: ((PeerConnectionState) -> Void)?
    var frameSink: RTCVideoCapturerDelegate? { videoSource }

    /// Which capability list `setCodecPreferences` accepted, or why it failed (for diagnostics).
    private(set) var codecPreferenceNote = ""

    private let pc: RTCPeerConnection
    private let runtime: WebRTCRuntime
    private let videoSource: RTCVideoSource
    private let track: RTCVideoTrack
    private let transceiver: RTCRtpTransceiver
    private let observer = PeerObserver()
    private var plan: VideoEncodingPlan
    private var lastSample: StatsSample?
    private var closed = false
    /// The remote answer is applied (the bandwidth estimator's settings only apply from then on).
    private var answered = false

    init(configuration: StreamSessionConfiguration, runtime: WebRTCRuntime = .shared) throws {
        let factory = runtime.factory
        self.runtime = runtime
        plan = configuration.plan

        let rtc = RTCConfiguration()
        rtc.sdpSemantics = .unifiedPlan
        rtc.iceServers = [RTCIceServer(urlStrings: configuration.iceServers)]
        rtc.bundlePolicy = .maxBundle
        rtc.rtcpMuxPolicy = .require
        rtc.continualGatheringPolicy = .gatherOnce
        rtc.keyType = .ECDSA
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: rtc, constraints: constraints, delegate: observer) else {
            throw StreamSessionError.peerConnectionUnavailable
        }
        self.pc = pc

        // A screencast source: WebRTC treats the content as screen share (no denoising, text-friendly).
        videoSource = factory.videoSource(forScreenCast: true)
        track = factory.videoTrack(with: videoSource, trackId: "dualdesk-screen")

        let encoding = RTCRtpEncodingParameters()
        encoding.isActive = true
        encoding.maxBitrateBps = NSNumber(value: plan.maxBitrateBps)
        encoding.maxFramerate = NSNumber(value: plan.maxFramerate)
        encoding.scaleResolutionDownBy = NSNumber(value: plan.scaleResolutionDownBy)
        let initParams = RTCRtpTransceiverInit()
        initParams.direction = .sendOnly
        initParams.streamIds = ["dualdesk"]
        initParams.sendEncodings = [encoding]
        guard let transceiver = pc.addTransceiver(with: track, init: initParams) else {
            pc.close()
            throw StreamSessionError.transceiverUnavailable
        }
        self.transceiver = transceiver

        codecPreferenceNote = Self.preferCodecs(on: transceiver, factory: factory)
        apply(plan)

        observer.onCandidate = { [weak self] candidate in
            Task { @MainActor in self?.onLocalCandidate?(candidate) }
        }
        observer.onConnectionState = { [weak self] state in
            Task { @MainActor in
                if state == .connected { self?.scheduleStartRateReassert() }
                self?.onConnectionState?(state)
            }
        }
    }

    /// WebRTC probes the link right after it connects. With a video-only stream the probes cannot
    /// be filled at that moment (the encoder has produced little), so they measure a few Mbps, and
    /// GoogCC lowers its estimate to about what has been sent so far, then climbs back additively
    /// (measured: 20 -> 5.6 Mbps at 0.5 s, back to 18 Mbps only after ~16 s). Setting the start
    /// rate once more after the probes have reported keeps the session at its cap from the
    /// start; real congestion still lowers the estimate afterwards as usual.
    static let startRateReassertDelay: TimeInterval = 1.0
    private var startRateReasserted = false

    private func scheduleStartRateReassert() {
        guard !startRateReasserted else { return }
        startRateReasserted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startRateReassertDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                _ = self.pc.setBweMinBitrateBps(self.bweFloor(self.plan), currentBitrateBps: NSNumber(value: self.plan.startBitrateBps),
                                                maxBitrateBps: nil)
            }
        }
    }

    /// H.264 first, VP8 as the fallback, nothing else (CodecPreference). The sender capabilities
    /// come first: only they list the H.264 profiles DualDesk's encoder factory adds (Main, High);
    /// the receiver list (Constrained High and Baseline only) is the fallback for builds that
    /// accept only receiver capabilities.
    private static func preferCodecs(on transceiver: RTCRtpTransceiver, factory: RTCPeerConnectionFactory) -> String {
        let kind = kRTCMediaStreamTrackKindVideo
        let lists: [(String, [RTCRtpCodecCapability])] = [
            ("sender", factory.rtpSenderCapabilities(forKind: kind).codecs),
            ("receiver", factory.rtpReceiverCapabilities(forKind: kind).codecs),
        ]
        var errors: [String] = []
        for (name, codecs) in lists {
            let ordered = CodecPreference.ordered(codecs) { CodecDescriptor(name: $0.name, parameters: $0.parameters) }
            guard !ordered.isEmpty else { errors.append("\(name): no usable codecs"); continue }
            do {
                try transceiver.setCodecPreferences(ordered, error: ())
                let summary = ordered.map { c in c.name + (c.parameters["profile-level-id"].map { "/" + $0 } ?? "") }
                return "\(name) capabilities: \(summary.joined(separator: ", "))"
            } catch {
                errors.append("\(name): \(error.localizedDescription)")
            }
        }
        log.error("setCodecPreferences failed (\(errors.joined(separator: "; "), privacy: .public)); using WebRTC's default order")
        return "default order (\(errors.joined(separator: "; ")))"
    }

    func makeOffer() async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { c in
            pc.offer(for: constraints) { sdp, error in
                if let sdp { c.resume(returning: sdp) } else {
                    c.resume(throwing: StreamSessionError.webrtc("createOffer: \(error?.localizedDescription ?? "no SDP")"))
                }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offer) { error in
                if let error { c.resume(throwing: StreamSessionError.webrtc("setLocalDescription: \(error.localizedDescription)")) }
                else { c.resume() }
            }
        }
        return offer.sdp
    }

    func applyAnswer(_ sdp: String) async throws {
        let answer = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(answer) { error in
                if let error { c.resume(throwing: StreamSessionError.webrtc("setRemoteDescription: \(error.localizedDescription)")) }
                else { c.resume() }
            }
        }
        answered = true
        apply(plan)
        // Start the bandwidth estimate at the plan's start rate (the cap) instead of WebRTC's
        // 300 kbps guess, and never let it fall below the floor.
        _ = pc.setBweMinBitrateBps(bweFloor(plan), currentBitrateBps: NSNumber(value: plan.startBitrateBps), maxBitrateBps: nil)
    }

    private func bweFloor(_ plan: VideoEncodingPlan) -> NSNumber? {
        plan.minBitrateBps > 0 ? NSNumber(value: plan.minBitrateBps) : nil
    }

    func addRemoteCandidate(_ candidate: IceCandidate) async throws {
        let c = RTCIceCandidate(sdp: candidate.candidate, sdpMLineIndex: Int32(candidate.sdpMLineIndex), sdpMid: candidate.sdpMid)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            pc.add(c) { error in
                if let error { k.resume(throwing: StreamSessionError.webrtc("addIceCandidate: \(error.localizedDescription)")) }
                else { k.resume() }
            }
        }
    }

    func apply(_ plan: VideoEncodingPlan) {
        let previous = self.plan
        self.plan = plan
        let sender = transceiver.sender
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.isActive = true
            encoding.maxBitrateBps = NSNumber(value: plan.maxBitrateBps)
            encoding.minBitrateBps = plan.minBitrateBps > 0 ? NSNumber(value: plan.minBitrateBps) : nil
            encoding.maxFramerate = NSNumber(value: plan.maxFramerate)
            encoding.scaleResolutionDownBy = NSNumber(value: plan.scaleResolutionDownBy)
        }
        let preference: RTCDegradationPreference = plan.maintainResolution ? .maintainResolution : .maintainFramerate
        parameters.degradationPreference = NSNumber(value: preference.rawValue)
        sender.parameters = parameters
        guard answered else { return }
        // A live change of the cap moves the floor; a higher cap also jumps the estimate up to it
        // (otherwise WebRTC climbs there over many seconds).
        if plan.startBitrateBps > previous.startBitrateBps {
            _ = pc.setBweMinBitrateBps(bweFloor(plan), currentBitrateBps: NSNumber(value: plan.startBitrateBps), maxBitrateBps: nil)
        } else if plan.minBitrateBps != previous.minBitrateBps {
            _ = pc.setBweMinBitrateBps(bweFloor(plan) ?? NSNumber(value: 0), currentBitrateBps: nil, maxBitrateBps: nil)
        }
    }

    func collectStats() async -> StreamStats? {
        guard !closed else { return nil }
        let entries: [StatsEntry] = await withCheckedContinuation { c in
            pc.statistics { report in c.resume(returning: Self.entries(from: report)) }
        }
        var (stats, sample) = StreamStatsParser.parse(entries, previous: lastSample)
        lastSample = sample
        if stats?.codec?.uppercased() == "H264" {
            stats?.bitstreamProfileLevelId = runtime.diagnostics.bitstreamProfileLevelId
        }
        return stats
    }

    func close() {
        guard !closed else { return }
        closed = true
        observer.onCandidate = nil
        observer.onConnectionState = nil
        onLocalCandidate = nil
        onConnectionState = nil
        pc.close()
    }

    nonisolated static func entries(from report: RTCStatisticsReport) -> [StatsEntry] {
        report.statistics.values.map { stat in
            var values: [String: StatsValue] = [:]
            for (key, value) in stat.values {
                if let n = value as? NSNumber {
                    values[key] = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
                } else if let s = value as? String {
                    values[key] = .string(s)
                }
            }
            return StatsEntry(id: stat.id, type: stat.type, timestampUs: stat.timestamp_us, values: values)
        }
    }
}

/// RTCPeerConnectionDelegate (called on WebRTC's signaling thread); forwards what the session needs.
private final class PeerObserver: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    var onCandidate: ((IceCandidate) -> Void)?
    var onConnectionState: ((PeerConnectionState) -> Void)?

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let mid = candidate.sdpMid else { return } // a null sdpMid is dropped by the service anyway
        onCandidate?(IceCandidate(candidate: candidate.sdp, sdpMid: mid, sdpMLineIndex: Int(candidate.sdpMLineIndex)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let mapped: PeerConnectionState
        switch newState {
        case .new: mapped = .new
        case .connecting: mapped = .connecting
        case .connected: mapped = .connected
        case .disconnected: mapped = .disconnected
        case .failed: mapped = .failed
        case .closed: mapped = .closed
        @unknown default: return
        }
        onConnectionState?(mapped)
    }

    // Required by the protocol; nothing to do for a sendonly host.
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    /// The viewer is view-only and the host offers no data channel; anything opened is closed.
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannel.close()
    }
}
