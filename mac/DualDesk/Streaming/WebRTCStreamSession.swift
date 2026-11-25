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
        factory = RTCPeerConnectionFactory(encoderFactory: DualDeskVideoEncoderFactory(),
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
    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "webrtc")

    /// From the most recently created H.264 compression session; nil before the first one.
    var hardwareAccelerated: Bool? { lock.withLock { _hardwareAccelerated } }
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

    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        guard info.name == kRTCVideoCodecH264Name else { return base.createEncoder(info) }
        let adjusted = RTCVideoCodecInfo(name: info.name, parameters: H264ProfileLevel.encoderParameters(info.parameters))
        return RTCVideoEncoderH264(codecInfo: adjusted)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        base.supportedCodecs()
    }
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
    private let videoSource: RTCVideoSource
    private let track: RTCVideoTrack
    private let transceiver: RTCRtpTransceiver
    private let observer = PeerObserver()
    private var plan: VideoEncodingPlan
    private var lastSample: StatsSample?
    private var closed = false

    init(configuration: StreamSessionConfiguration, runtime: WebRTCRuntime = .shared) throws {
        let factory = runtime.factory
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
            Task { @MainActor in self?.onConnectionState?(state) }
        }
    }

    /// H.264 first, VP8 as the fallback, nothing else (CodecPreference). The spec takes the list
    /// from the receiver capabilities; the sender list is tried if this WebRTC build insists.
    private static func preferCodecs(on transceiver: RTCRtpTransceiver, factory: RTCPeerConnectionFactory) -> String {
        let kind = kRTCMediaStreamTrackKindVideo
        let lists: [(String, [RTCRtpCodecCapability])] = [
            ("receiver", factory.rtpReceiverCapabilities(forKind: kind).codecs),
            ("sender", factory.rtpSenderCapabilities(forKind: kind).codecs),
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
        apply(plan)
        // Start the bandwidth estimate near a LAN-friendly rate instead of 300 kbps.
        _ = pc.setBweMinBitrateBps(nil, currentBitrateBps: NSNumber(value: plan.startBitrateBps), maxBitrateBps: nil)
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
        self.plan = plan
        let sender = transceiver.sender
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.isActive = true
            encoding.maxBitrateBps = NSNumber(value: plan.maxBitrateBps)
            encoding.maxFramerate = NSNumber(value: plan.maxFramerate)
            encoding.scaleResolutionDownBy = NSNumber(value: plan.scaleResolutionDownBy)
        }
        if plan.maintainResolution {
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        }
        sender.parameters = parameters
    }

    func collectStats() async -> StreamStats? {
        guard !closed else { return nil }
        let entries: [StatsEntry] = await withCheckedContinuation { c in
            pc.statistics { report in c.resume(returning: Self.entries(from: report)) }
        }
        let (stats, sample) = StreamStatsParser.parse(entries, previous: lastSample)
        lastSample = sample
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
