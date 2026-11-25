import Foundation

/// A text-frame WebSocket. Abstracted so PairingClient's state machine can be unit tested without a network.
protocol SignalingTransport: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// Next text frame. Throws once the socket is closed or fails.
    func receive() async throws -> String
    func close()
}

typealias SignalingTransportFactory = @Sendable (URL) -> SignalingTransport

/// URLSessionWebSocketTask-backed transport. No Origin header is sent, which the service accepts.
final class URLSessionSignalingTransport: SignalingTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(url: URL, session: URLSession = .shared) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024
        task.resume()
    }

    static let factory: SignalingTransportFactory = { URLSessionSignalingTransport(url: $0) }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String {
        while true {
            switch try await task.receive() {
            case .string(let s): return s
            case .data: continue // the protocol uses text frames only
            @unknown default: continue
            }
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
