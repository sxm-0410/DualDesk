import AppKit
import Combine
import CoreGraphics
import Foundation

/// Headless driver for automated end-to-end tests (viewer-test/tests/native-host.spec.ts) and for
/// the manual real-capture check in mac/README.md. Only active with `--stream-test`:
///
///     DualDesk --stream-test --service <baseURL> [--synthetic WxH] [--fps 30|60]
///              [--bitrate Mbps] [--display <CGDirectDisplayID>]
///     DualDesk --stream-test --request-screen-recording
///
/// Starts PairingClient + StreamEngine with the synthetic source, or (without --synthetic) real
/// ScreenCaptureKit capture of the main display (or --display). Prints, one per line on stdout:
///   CODE=<6 digits>   each time a code is registered
///   STATE=<state>     on every engine state change (StreamState.description)
///   PAIRING=<state>   on every pairing state change
///   STATS=<json>      once per second while streaming (StreamStats)
/// Exits 0 on SIGTERM/SIGINT after stopping the engine (sockets closed, session removed).
/// Runs a real NSApplication event loop (CoreGraphics needs it) with no Dock icon or window.
/// Never creates a virtual display and never asks for any permission; without Screen Recording
/// access a display source prints STATE=needsScreenRecordingPermission. The one exception is the
/// separate, explicit `--request-screen-recording` (manual use only, see mac/README.md): it calls
/// `ScreenRecordingPermission.request()` once, prints PERMISSION=..., and exits after a minute.
@MainActor
final class StreamTestHarness: NSObject, NSApplicationDelegate {
    nonisolated static let flag = "--stream-test"

    struct Options {
        var service: URL
        var synthetic: (width: Int, height: Int)?
        var fps = StreamSettings.defaultFrameRate
        var bitrateMbps: Double?
        var display: CGDirectDisplayID?
        var requestScreenRecording = false
    }

    struct UsageError: Error, CustomStringConvertible {
        let description: String
    }

    nonisolated static func isRequested(_ arguments: [String]) -> Bool {
        arguments.contains(flag)
    }

    nonisolated static func parse(_ arguments: [String]) throws -> Options {
        var service: URL?
        var options = Options(service: URL(string: "about:blank")!)
        var it = arguments.dropFirst().makeIterator()
        func value(_ name: String) throws -> String {
            guard let v = it.next() else { throw UsageError(description: "\(name) needs a value") }
            return v
        }
        while let arg = it.next() {
            switch arg {
            case flag: break
            case "--service":
                let raw = try value(arg)
                guard let url = URL(string: raw), ["http", "https", "ws", "wss"].contains(url.scheme?.lowercased() ?? "") else {
                    throw UsageError(description: "--service must be an http(s) URL, got \(raw)")
                }
                service = url
            case "--synthetic":
                let raw = try value(arg)
                let parts = raw.lowercased().split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2, parts.allSatisfy({ $0 >= 16 && $0 <= 8192 }) else {
                    throw UsageError(description: "--synthetic must be WxH, got \(raw)")
                }
                options.synthetic = (parts[0], parts[1])
            case "--fps":
                let raw = try value(arg)
                guard let fps = Int(raw), StreamSettings.supportedFrameRates.contains(fps) else {
                    throw UsageError(description: "--fps must be 30 or 60, got \(raw)")
                }
                options.fps = fps
            case "--bitrate":
                let raw = try value(arg)
                guard let mbps = Double(raw), mbps > 0 else { throw UsageError(description: "--bitrate must be Mbps, got \(raw)") }
                options.bitrateMbps = mbps
            case "--request-screen-recording":
                options.requestScreenRecording = true
            case "--display":
                let raw = try value(arg)
                guard let id = UInt32(raw) else { throw UsageError(description: "--display must be a display ID, got \(raw)") }
                options.display = id
            default:
                // Xcode adds its own "-Key value" arguments (-NSDocumentRevisionsDebugMode YES).
                if arg.hasPrefix("--") { throw UsageError(description: "unknown option \(arg)") }
                if arg.hasPrefix("-") { _ = it.next() }
            }
        }
        if options.requestScreenRecording { return options }
        guard let service else { throw UsageError(description: "--service <baseURL> is required") }
        options.service = service
        return options
    }

    /// Runs the harness on the main thread's NSApplication loop. Never returns.
    static func run(arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let options: Options
        do {
            options = try parse(arguments)
        } catch {
            emit("STATE=failed(usage: \(error))")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let harness = StreamTestHarness(options: options)
        retained = harness
        app.delegate = harness
        app.run()
        exit(0)
    }

    private static var retained: StreamTestHarness?

    private let options: Options
    private var pairing: PairingClient?
    private var engine: StreamEngine?
    private var subscriptions: Set<AnyCancellable> = []
    private var signalSources: [DispatchSourceSignal] = []
    private var stopping = false

    init(options: Options) {
        self.options = options
    }

    nonisolated static func emit(_ line: String) {
        let text = line.replacingOccurrences(of: "\n", with: " ") + "\n"
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        if options.requestScreenRecording {
            requestScreenRecordingOnce()
            return
        }
        let pairing = PairingClient(configuration: PairingClient.Configuration(baseURL: options.service))
        var settings = StreamSettings(frameRate: options.fps)
        if let mbps = options.bitrateMbps { settings.setBitrate(mbps: mbps) }
        let engine = StreamEngine(pairing: pairing, settings: settings)
        self.pairing = pairing
        self.engine = engine

        pairing.$code.removeDuplicates().compactMap { $0 }
            .sink { Self.emit("CODE=\($0)") }.store(in: &subscriptions)
        pairing.$state.removeDuplicates()
            .sink { Self.emit("PAIRING=\(Self.describe($0))") }.store(in: &subscriptions)
        engine.$state.removeDuplicates()
            .sink { Self.emit("STATE=\($0)") }.store(in: &subscriptions)
        engine.$stats.compactMap { $0 }
            .sink { stats in
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let data = try? encoder.encode(stats) { Self.emit("STATS=" + String(decoding: data, as: UTF8.self)) }
            }.store(in: &subscriptions)
        engine.$captureError.compactMap { $0 }
            .sink { Self.emit("CAPTURE_ERROR=\($0)") }.store(in: &subscriptions)

        let source: StreamSource
        if let s = options.synthetic {
            source = .synthetic(width: s.width, height: s.height)
        } else {
            source = .display(options.display ?? CGMainDisplayID())
        }
        Self.emit("SOURCE=\(source)")
        engine.start(source: source)
    }

    /// Explicit, user-invoked only. Launch the app through `open` so the grant is for DualDesk
    /// itself, not for the terminal that started it.
    private func requestScreenRecordingOnce() {
        if ScreenRecordingPermission.isGranted {
            Self.emit("PERMISSION=granted")
            exit(0)
        }
        let granted = ScreenRecordingPermission.request()
        Self.emit("PERMISSION=\(granted ? "granted" : "requested") (allow DualDesk in System Settings > Privacy & Security > Screen & System Audio Recording, then relaunch)")
        // Stay alive a minute so the system prompt can be answered.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(0) }
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.shutdown(signal: sig) }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func shutdown(signal sig: Int32) {
        guard !stopping else { return }
        stopping = true
        Self.emit("SIGNAL=\(sig)")
        engine?.stop()
        let engine = self.engine
        Task { @MainActor in
            await engine?.waitForPendingWork()
            // Let the WebSocket close frames leave before the process ends.
            try? await Task.sleep(nanoseconds: 300_000_000)
            Self.emit("EXIT=0")
            exit(0)
        }
    }

    private static func describe(_ s: PairingClient.State) -> String {
        switch s {
        case .idle: return "idle"
        case .registering: return "registering"
        case .waiting: return "waiting"
        case .paired(let v): return "paired(\(v.name),\(v.width)x\(v.height))"
        case .error(let f): return "error(\(f))"
        }
    }
}
