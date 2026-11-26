import AppKit
import Combine
import CoreGraphics
import Foundation

/// Headless driver for automated end-to-end tests (viewer-test/tests/native-host.spec.ts) and for
/// the manual real-capture check in mac/README.md. Only active with `--stream-test`:
///
///     DualDesk --stream-test --service <baseURL> [--synthetic WxH] [--fps 30|60]
///              [--bitrate Mbps] [--display <CGDirectDisplayID>] [--preset sharp|balanced|smooth]
///              [--pattern bars|text] [--pattern-dump DIR] [--fit-viewer]
///              [--control-stdin] [--control-file PATH] [--stats-interval seconds]
///     DualDesk --stream-test --service <baseURL> --extend [--match-viewer | --size WxH]
///              [--placement left|right|above|below] [--alignment start|center|end] [--hidpi] ...
///     DualDesk --stream-test --request-screen-recording
///
/// `--extend` runs the real app model in Extend mode (AppModel + DisplayManager + StreamEngine, the
/// UI's own code paths) and creates the virtual display while a viewer is connected; see
/// StreamTestHarness+Extend.swift for its output and control lines.
///
/// Starts PairingClient + StreamEngine with the synthetic source, or (without --synthetic) real
/// ScreenCaptureKit capture of the main display (or --display). `--pattern text` draws the
/// measurable text pattern (TextTestPattern), `--fit-viewer` sizes synthetic frames for the viewer
/// like a real display, `--control-stdin` accepts `bitrate <Mbps>`, `fps <n>` and `preset <name>`
/// lines on stdin. Prints, one per line on stdout:
///   CODE=<6 digits>   each time a code is registered
///   STATE=<state>     on every engine state change (StreamState.description)
///   PAIRING=<state>   on every pairing state change
///   STATS=<json>      once per second while streaming (StreamStats)
///   CAPTURE=...       each time ScreenCaptureKit capture of a display starts (size, lookups, timing)
///   PATTERN=...       with --pattern text: size and frame checksums
///   CONTROL=...       after each stdin command
/// Exits 0 on SIGTERM/SIGINT after stopping the engine (sockets closed, session removed).
/// Runs a real NSApplication event loop (CoreGraphics needs it) with no Dock icon or window.
/// Prints PID=<pid> first (a harness launched with `open` has no child PID for the caller).
/// Without --extend it never creates a virtual display; it never asks for any permission; without Screen Recording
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
        /// `--pattern bars|text`: what the synthetic source draws (default bars).
        var pattern: SyntheticPattern = .bars
        /// `--pattern-dump DIR`: write the text pattern's planes there (quality.spec.ts rebuilds frames from them).
        var patternDump: String?
        /// `--control-stdin`: read `bitrate <Mbps>` / `fps <n>` lines from stdin and apply them live.
        var controlStdin = false
        /// `--stats-interval <s>`: STATS= period (default 1 s).
        var statsInterval: TimeInterval?
        /// `--fit-viewer`: the synthetic WxH is a display's native pixels; frames are sized for the
        /// viewer exactly as a real display's (`CaptureGeometry.captureSize`).
        var fitViewer = false
        /// `--preset sharp|balanced|smooth` (applied after --fps / --bitrate).
        var preset: QualityPreset?
        /// `--control-file PATH`: like `--control-stdin`, but lines appended to a file (for a harness
        /// launched with `open`, which cannot be given a live stdin).
        var controlFile: String?
        /// `--extend`: run the real app model (AppModel + DisplayManager + StreamEngine) in Extend
        /// mode; see StreamTestHarness+Extend.swift. The options below need it.
        var extend = false
        /// `--size WxH` (one of the presets) or `--match-viewer` (default).
        var resolution: ResolutionChoice = .matchViewer
        /// `--placement left|right|above|below` (default right).
        var placement: DisplayPlacement = .right
        /// `--alignment start|center|end` (default center).
        var alignment: DisplayAlignment = .center
        /// `--hidpi`: 2x backing store.
        var hiDPI = false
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
        var extendOnly: [String] = []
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
            case "--pattern":
                let raw = try value(arg)
                guard let p = SyntheticPattern(rawValue: raw.lowercased()) else {
                    throw UsageError(description: "--pattern must be bars or text, got \(raw)")
                }
                options.pattern = p
            case "--pattern-dump":
                options.patternDump = try value(arg)
            case "--control-stdin":
                options.controlStdin = true
            case "--stats-interval":
                let raw = try value(arg)
                guard let s = TimeInterval(raw), s >= 0.1, s <= 10 else {
                    throw UsageError(description: "--stats-interval must be 0.1...10 seconds, got \(raw)")
                }
                options.statsInterval = s
            case "--fit-viewer":
                options.fitViewer = true
            case "--preset":
                let raw = try value(arg)
                guard let p = QualityPreset(rawValue: raw.lowercased()) else {
                    throw UsageError(description: "--preset must be sharp, balanced or smooth, got \(raw)")
                }
                options.preset = p
            case "--display":
                let raw = try value(arg)
                guard let id = UInt32(raw) else { throw UsageError(description: "--display must be a display ID, got \(raw)") }
                options.display = id
            case "--control-file":
                options.controlFile = try value(arg)
            case "--extend":
                options.extend = true
            case "--size":
                let raw = try value(arg)
                guard let preset = ResolutionPreset(rawValue: raw.lowercased()) else {
                    let sizes = ResolutionPreset.allCases.map(\.rawValue).joined(separator: ", ")
                    throw UsageError(description: "--size must be one of \(sizes), got \(raw)")
                }
                options.resolution = .preset(preset)
                extendOnly.append(arg)
            case "--match-viewer":
                options.resolution = .matchViewer
                extendOnly.append(arg)
            case "--placement":
                let raw = try value(arg)
                guard let p = DisplayPlacement(rawValue: raw.lowercased()) else {
                    throw UsageError(description: "--placement must be left, right, above or below, got \(raw)")
                }
                options.placement = p
                extendOnly.append(arg)
            case "--alignment":
                let raw = try value(arg)
                guard let a = DisplayAlignment(rawValue: raw.lowercased()) else {
                    throw UsageError(description: "--alignment must be start, center or end, got \(raw)")
                }
                options.alignment = a
                extendOnly.append(arg)
            case "--hidpi":
                options.hiDPI = true
                extendOnly.append(arg)
            default:
                // Xcode adds its own "-Key value" arguments (-NSDocumentRevisionsDebugMode YES).
                if arg.hasPrefix("--") { throw UsageError(description: "unknown option \(arg)") }
                if arg.hasPrefix("-") { _ = it.next() }
            }
        }
        if options.requestScreenRecording { return options }
        guard let service else { throw UsageError(description: "--service <baseURL> is required") }
        options.service = service
        if let first = extendOnly.first, !options.extend {
            throw UsageError(description: "\(first) needs --extend")
        }
        if options.extend, options.synthetic != nil || options.display != nil {
            throw UsageError(description: "--extend captures the virtual display; it cannot be combined with --synthetic or --display")
        }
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
    /// Set with `--extend`.
    private var extendDriver: ExtendTestDriver?

    init(options: Options) {
        self.options = options
    }

    nonisolated static func emit(_ line: String) {
        let text = line.replacingOccurrences(of: "\n", with: " ") + "\n"
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.emit("PID=\(getpid())")
        installSignalHandlers()
        if options.requestScreenRecording {
            requestScreenRecordingOnce()
            return
        }
        let pairing = PairingClient(configuration: PairingClient.Configuration(baseURL: options.service))
        var settings = StreamSettings(frameRate: options.fps)
        if let mbps = options.bitrateMbps { settings.setBitrate(mbps: mbps) }
        if let preset = options.preset { settings.apply(preset) }
        var deps = StreamEngine.Dependencies.live
        if let interval = options.statsInterval { deps.statsInterval = interval }
        let pattern = options.pattern, fit = options.fitViewer
        deps.makeCapturer = { source in
            switch source {
            case .display(let id): return ScreenCapturer(displayID: id)
            case let .synthetic(w, h): return SyntheticCapturer(width: w, height: h, pattern: pattern, fitsViewer: fit)
            }
        }
        let engine = StreamEngine(pairing: pairing, settings: settings, dependencies: deps)
        self.pairing = pairing
        self.engine = engine
        if let s = options.synthetic, pattern == .text { preparePattern(width: s.width, height: s.height) }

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
        // CAPTURE=display(<id>) native=WxH frame=WxH lookups=<SCShareableContent queries> lookupMs= startMs=
        ScreenCapturer.onStart = { Self.emit("CAPTURE=\($0)") }

        if options.extend {
            // The real app model drives the engine and the virtual display (Extend).
            let driver = ExtendTestDriver(options: options, engine: engine)
            extendDriver = driver
            driver.start()
        } else {
            let source: StreamSource
            if let s = options.synthetic {
                source = .synthetic(width: s.width, height: s.height)
            } else {
                source = .display(options.display ?? CGMainDisplayID())
            }
            Self.emit("SOURCE=\(source)")
            engine.start(source: source)
        }
        if options.controlStdin { startStdinControl() }
        if let path = options.controlFile { startFileControl(path: path) }
    }

    /// Renders the text pattern for the size the capturer will use, optionally writes its planes,
    /// and prints `PATTERN=text size=WxH checksum1=<hex> checksum4321=<hex>` (FNV-1a of those frames' luma).
    private func preparePattern(width: Int, height: Int) {
        let size = CaptureGeometry.syntheticSize(width: width, height: height)
        let pattern = TextTestPattern.shared(width: size.width, height: size.height)
        var line = "PATTERN=text size=\(pattern.layout.width)x\(pattern.layout.height)"
        line += " checksum1=" + String(format: "%08x", pattern.checksum(frame: 1))
        line += " checksum4321=" + String(format: "%08x", pattern.checksum(frame: 4321))
        if let dir = options.patternDump {
            do {
                try pattern.dump(to: URL(fileURLWithPath: dir, isDirectory: true))
                line += " dump=\(dir)"
            } catch {
                line += " dumpError=\(error.localizedDescription)"
            }
        }
        Self.emit(line)
    }

    /// `bitrate <Mbps>` and `fps <30|60>` lines on stdin, applied live; each answered with CONTROL=.
    private func startStdinControl() {
        let thread = Thread { [weak self] in
            while let raw = readLine() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.control(line) } }
            }
        }
        thread.name = "dualdesk-stdin-control"
        thread.start()
    }

    /// Lines appended to `path` (which must exist), applied like `--control-stdin` lines.
    private func startFileControl(path: String) {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            Self.emit("CONTROL=error(cannot read control file \(path))")
            return
        }
        let thread = Thread { [weak self] in
            var pending: [UInt8] = []
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                pending.append(contentsOf: chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(...newline)
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.control(line) } }
                }
            }
        }
        thread.name = "dualdesk-file-control"
        thread.start()
    }

    private func control(_ line: String) {
        if let extendDriver {
            extendDriver.control(line)
            return
        }
        guard let engine, !line.isEmpty else { return }
        let parts = line.split(separator: " ").map(String.init)
        switch (parts.first?.lowercased(), parts.count) {
        case ("bitrate", 2):
            guard let mbps = Double(parts[1]) else { return Self.emit("CONTROL=error(\(line))") }
            engine.setBitrate(mbps: mbps)
        case ("fps", 2):
            guard let fps = Int(parts[1]) else { return Self.emit("CONTROL=error(\(line))") }
            engine.setFrameRate(fps)
        case ("preset", 2):
            guard let preset = QualityPreset(rawValue: parts[1].lowercased()) else { return Self.emit("CONTROL=error(\(line))") }
            engine.setPreset(preset)
        default:
            return Self.emit("CONTROL=error(\(line))")
        }
        Self.emit("CONTROL=bitrateMbps=\(StreamSettings.format(engine.settings.bitrateMbps)),fps=\(engine.settings.frameRate)")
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
        // With --extend DisplayManager removes the display on these signals without exiting
        // (installTerminationCleanup(exitOnSignal: false)); this handler then stops sharing and exits.
        for sig in options.extend ? [SIGTERM, SIGINT, SIGHUP] : [SIGTERM, SIGINT] {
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
        let engine = self.engine
        let driver = extendDriver
        if let driver {
            driver.beginShutdown()
            // Never hang around with a virtual display: hard stop if the clean one stalls.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                DisplayManager.destroyAll()
                Self.emit("EXIT=1")
                exit(1)
            }
        } else {
            engine?.stop()
        }
        Task { @MainActor in
            if let driver { await driver.finishShutdown() }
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
