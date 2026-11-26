import AppKit
import Combine
import CoreGraphics
import Foundation

/// `--stream-test --extend`: the real Extend flow, headless. It builds the app's own `AppModel`
/// (with `LiveVirtualDisplay` over `DisplayManager.shared` and the harness's `StreamEngine`) and
/// drives it exactly as the UI does: `start()`, then `settings` changes and `disconnectViewer()` /
/// `stop()` for the control lines below. Nothing here creates displays or points the engine at
/// sources on its own; AppModel's reconcile loop does all of that.
///
///     DualDesk --stream-test --service <baseURL> --extend [--match-viewer | --size WxH]
///              [--placement left|right|above|below] [--alignment start|center|end] [--hidpi]
///              [--fps 30|60] [--bitrate Mbps] [--preset name] [--control-file PATH | --control-stdin]
///
/// The virtual display appears when a viewer joins (sized for it) and goes when it leaves, on
/// `stop` and on exit (SIGTERM/SIGINT/SIGHUP: removed at once, then a clean stop and exit 0).
/// Settings live in memory only: the user's saved DualDesk settings and login items are untouched.
///
/// Extra output lines (besides PID=, CODE=, PAIRING=, STATE=, STATS=, CAPTURE_ERROR=):
///   APP=extend ...             the settings it started with
///   SOURCE=<source>            each time AppModel points the engine somewhere else
///   VIEWER=<name> WxH dpr=     the connected viewer (VIEWER=none when it leaves)
///   PLAN=WxH hiDPI= note=      the virtual display size AppModel plans for that viewer
///   DISPLAY=id=<id> origin=(x,y) size=WxHpt pixels=WxH @60Hz ... hiDPI=<bool>   or DISPLAY=none
///   DISPLAYS=<n> <id>(built-in|virtual|other)@x,y,WxH ...   every active display (CGGetActiveDisplayList)
///   DISPLAY_ERROR=<text>       AppModel's display error, when set
///   CONTROL=ok(<line>) ... / CONTROL=error(<line>)   after a control line has been fully applied
/// Control lines: mode mirror|extend, placement <p>, alignment <a>, size WxH|match, hidpi on|off,
/// bitrate <Mbps>, fps <30|60>, preset <name>, disconnect, stop, start, report.
@MainActor
final class ExtendTestDriver {
    let model: AppModel
    let engine: StreamEngine
    private var subscriptions: Set<AnyCancellable> = []
    private var lastDisplay: String?
    private var lastDisplays: String?
    private var reportScheduled = false

    init(options: StreamTestHarness.Options, engine: StreamEngine) {
        self.engine = engine
        var settings = AppSettings()
        settings.mode = .extend
        settings.resolution = options.resolution
        settings.placement = options.placement
        settings.alignment = options.alignment
        settings.hiDPI = options.hiDPI
        settings.frameRate = engine.settings.frameRate
        settings.bitrateMbps = engine.settings.bitrateMbps
        let store = SettingsStore(defaults: InMemoryDefaults())
        store.save(settings)
        model = AppModel.live(engine: engine, store: store, loginItem: DisabledLoginItem())
    }

    func start() {
        // Remove the display the moment a signal arrives, but let the harness stop cleanly and exit 0.
        DisplayManager.installTerminationCleanup(exitOnSignal: false)
        let s = model.settings
        StreamTestHarness.emit("APP=extend placement=\(s.placement.rawValue) alignment=\(s.alignment.rawValue) "
            + "resolution=\(Self.describe(s.resolution)) hiDPI=\(s.hiDPI) fps=\(s.frameRate) bitrateMbps=\(StreamSettings.format(s.bitrateMbps))")
        engine.$source.removeDuplicates().compactMap { $0 }
            .sink { StreamTestHarness.emit("SOURCE=\($0)") }.store(in: &subscriptions)
        model.$viewer.removeDuplicates().dropFirst()
            .sink { [weak self] viewer in
                guard let self else { return }
                guard let viewer else { return StreamTestHarness.emit("VIEWER=none") }
                StreamTestHarness.emit("VIEWER=\(viewer.name) \(viewer.width)x\(viewer.height) dpr=\(viewer.dpr)")
                self.emitPlan(for: viewer) // @Published emits before the property changes
            }.store(in: &subscriptions)
        model.$displayError.removeDuplicates().compactMap { $0 }
            .sink { StreamTestHarness.emit("DISPLAY_ERROR=\($0)") }.store(in: &subscriptions)
        model.objectWillChange
            .sink { [weak self] _ in self?.scheduleReport() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.scheduleReport() }.store(in: &subscriptions)
        model.start()
        scheduleReport()
    }

    /// Clean stop for the signal handler (call it synchronously from the handler, then await
    /// `finishShutdown()`): the viewer is told, every socket closes and the virtual display is
    /// removed (it already is if DisplayManager's own signal hook ran first).
    func beginShutdown() {
        model.stop()
    }

    func finishShutdown() async {
        await model.waitForIdle()
        await engine.waitForPendingWork()
        model.prepareForTermination()
        report()
    }

    // MARK: Control lines

    func control(_ line: String) {
        guard !line.isEmpty else { return }
        let applied = apply(line)
        Task { @MainActor in
            // Answer once AppModel's display work and the engine's capture restart are done.
            await self.model.waitForIdle()
            await self.engine.waitForPendingWork()
            self.report()
            guard applied else { return StreamTestHarness.emit("CONTROL=error(\(line))") }
            let s = self.model.settings
            StreamTestHarness.emit("CONTROL=ok(\(line)) mode=\(s.mode.rawValue) placement=\(s.placement.rawValue) "
                + "alignment=\(s.alignment.rawValue) resolution=\(Self.describe(s.resolution)) hiDPI=\(s.hiDPI) "
                + "fps=\(self.engine.settings.frameRate) bitrateMbps=\(StreamSettings.format(self.engine.settings.bitrateMbps))")
        }
    }

    /// Applies one control line through AppModel (as the UI would); false if it is not understood.
    private func apply(_ line: String) -> Bool {
        let parts = line.split(separator: " ").map { String($0).lowercased() }
        guard let command = parts.first else { return false }
        let arg = parts.count == 2 ? parts[1] : nil
        switch (command, arg) {
        case ("mode", let raw?):
            guard let mode = ShareMode(rawValue: raw) else { return false }
            model.settings.mode = mode
        case ("placement", let raw?):
            guard let p = DisplayPlacement(rawValue: raw) else { return false }
            model.settings.placement = p
        case ("alignment", let raw?):
            guard let a = DisplayAlignment(rawValue: raw) else { return false }
            model.settings.alignment = a
        case ("size", let raw?):
            if raw == "match" {
                model.settings.resolution = .matchViewer
            } else {
                guard let preset = ResolutionPreset(rawValue: raw) else { return false }
                model.settings.resolution = .preset(preset)
            }
        case ("hidpi", let raw?):
            guard raw == "on" || raw == "off" else { return false }
            model.settings.hiDPI = raw == "on"
        case ("bitrate", let raw?):
            guard let mbps = Double(raw) else { return false }
            model.settings.bitrateMbps = StreamSettings.clampBitrate(mbps)
        case ("fps", let raw?):
            guard let fps = Int(raw) else { return false }
            model.settings.frameRate = StreamSettings.snapFrameRate(fps)
        case ("preset", let raw?):
            guard let preset = QualityPreset(rawValue: raw) else { return false }
            engine.setPreset(preset) // AppModel has no preset setting yet; the engine applies it live
        case ("disconnect", nil): model.disconnectViewer()
        case ("stop", nil): model.stop()
        case ("start", nil): model.start()
        case ("report", nil):
            lastDisplay = nil
            lastDisplays = nil
        default:
            return false
        }
        if command == "size" || command == "hidpi" { emitPlan(for: model.viewer) }
        return true
    }

    // MARK: Output

    private func emitPlan(for viewer: ViewerInfo?) {
        let plan = ResolutionPlanner.plan(choice: model.settings.resolution, hiDPI: model.settings.hiDPI, viewer: viewer)
        var line = "PLAN=\(plan.width)x\(plan.height) hiDPI=\(plan.hiDPI)"
        if let note = plan.note { line += " note=\(note)" }
        StreamTestHarness.emit(line)
    }

    /// Prints DISPLAY= / DISPLAYS= once queued display work is done, if they changed.
    private func scheduleReport() {
        guard !reportScheduled else { return }
        reportScheduled = true
        Task { @MainActor in
            await Task.yield()
            await self.model.waitForIdle()
            self.reportScheduled = false
            self.report()
        }
    }

    private func report() {
        let all = DisplayList.active()
        let displays = "DISPLAYS=\(all.count) " + all.map(Self.short).joined(separator: " ")
        let display: String
        if let id = model.virtualDisplayID {
            if let snapshot = all.first(where: { $0.id == id }) {
                display = "DISPLAY=\(snapshot) hiDPI=\(model.virtualDisplayRequest?.hiDPI ?? false)"
            } else {
                display = "DISPLAY=missing(\(id))"
            }
        } else {
            display = "DISPLAY=none"
        }
        if display != lastDisplay {
            lastDisplay = display
            StreamTestHarness.emit(display)
        }
        if displays != lastDisplays {
            lastDisplays = displays
            StreamTestHarness.emit(displays)
        }
    }

    private static func short(_ d: DisplaySnapshot) -> String {
        let kind = d.isDualDeskVirtual ? "virtual" : d.isBuiltin ? "built-in" : "other"
        let b = d.bounds
        return "\(d.id)(\(kind))@\(Int(b.minX)),\(Int(b.minY)),\(Int(b.width))x\(Int(b.height))"
    }

    static func describe(_ choice: ResolutionChoice) -> String {
        switch choice {
        case .matchViewer: return "match"
        case .preset(let p): return p.rawValue
        }
    }
}

/// UserDefaults that keeps everything in memory, so a headless run never reads or writes the
/// user's saved DualDesk settings.
final class InMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}
