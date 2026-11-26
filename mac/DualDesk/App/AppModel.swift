import AppKit
import Combine
import CoreGraphics
import Foundation
import os

/// The app shell's single source of truth (work stream A6). Owns the pairing client and stream
/// engine (through `StreamControlling`), the virtual display (through `VirtualDisplayControlling`)
/// and the persisted settings, and keeps them in step:
///
/// - Mirror: the engine captures the built-in display; no virtual display exists.
/// - Extend: the virtual display exists while sharing is running AND a viewer is connected.
///   It is created when the viewer joins (sized for that viewer), resized live when the resolution
///   settings or the viewer change (a replacing viewer resizes it, F10), arranged live, and removed
///   when the viewer leaves (after `defaultViewerLeaveGrace`, 1 s, so a replacing viewer can take
///   it over), and at once on Stop, on a mode switch to Mirror and on quit (F12). While no viewer is connected the engine's source
///   is a small synthetic placeholder, so the first frames of a new session are never the
///   built-in screen.
///
/// Display work is asynchronous; it runs in one serial reconcile loop that always works towards the
/// latest wanted state, so rapid changes coalesce and the display is created and removed once.
@MainActor
final class AppModel: ObservableObject {
    /// Placeholder source in Extend mode until the virtual display exists.
    static let extendPlaceholder = StreamSource.synthetic(width: 1280, height: 720)

    // MARK: Published state

    /// The user's settings; every change is saved and applied live.
    @Published var settings: AppSettings {
        didSet { settingsChanged(from: oldValue) }
    }
    /// True between Start and Stop (pairing + engine running).
    @Published private(set) var isRunning = false
    @Published private(set) var code: String?
    @Published private(set) var pairingState: PairingClient.State = .idle
    @Published private(set) var streamState: StreamState = .idle
    @Published private(set) var viewer: ViewerInfo?
    @Published private(set) var stats: StreamStats?
    @Published private(set) var captureError: String?
    /// The live virtual display (Extend), if any.
    @Published private(set) var virtualDisplayID: CGDirectDisplayID?
    @Published private(set) var virtualDisplayRequest: VirtualDisplayRequest?
    /// The last virtual display problem (create, resize, arrange, or removed by macOS).
    @Published private(set) var displayError: String?
    @Published private(set) var screenRecordingGranted: Bool
    @Published private(set) var startAtLogin: Bool
    @Published private(set) var loginItemMessage: String?

    // MARK: Derived

    /// The virtual display size for the current settings and viewer (also shown when not in Extend).
    var resolutionPlan: ResolutionPlan {
        ResolutionPlanner.plan(choice: settings.resolution, hiDPI: settings.hiDPI, viewer: viewer)
    }

    var qrPayload: String? { code.map { ViewerLink.qrPayload(code: $0) } }
    var viewerAddress: String { ViewerLink.address }

    var statusLine: String {
        StatusText.line(isRunning: isRunning, stream: streamState, pairing: pairingState, viewer: viewer,
                        mode: settings.mode, displayError: displayError, captureError: captureError)
    }

    /// Size in points of the display the virtual one sits next to (for the arrangement preview).
    var anchorDisplaySize: CGSize { display.anchorDisplaySize() }

    // MARK: Dependencies and internals

    private let engine: StreamControlling
    private let display: VirtualDisplayControlling
    private let loginItem: LoginItemControlling
    private let store: SettingsStore
    private var cancellables: Set<AnyCancellable> = []

    /// What AppModel last pointed the engine at.
    private var currentSource: StreamSource?
    private var appliedArrangement: DisplayArrangement?
    /// True while a create/resize/destroy is awaited; removal callbacks are then ignored because
    /// the operation's own result is authoritative (a re-create removes the old display first).
    private var displayOperationInFlight = false
    private var reconcileTask: Task<Void, Never>?
    private var reconcileRequested = false
    /// Runs while the virtual display is kept for a moment after its viewer left (see
    /// `viewerLeaveGrace`); the display is removed when it ends without a new viewer.
    private var leaveGraceTask: Task<Void, Never>?
    private let viewerLeaveGrace: TimeInterval

    /// How long the virtual display outlives its viewer. A viewer that replaces another (F10)
    /// arrives a few milliseconds after the old one is reported gone (the engine publishes the
    /// old viewer's end first); without this the display, and the windows the user put on it,
    /// would be removed and re-created (with a new display ID) instead of simply resized.
    /// `nonisolated`: it is the default argument of the (main-actor) initializer, and default
    /// arguments are evaluated in a nonisolated context. An immutable `TimeInterval` is safe to share.
    nonisolated static let defaultViewerLeaveGrace: TimeInterval = 1.0

    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "app")

    init(engine: StreamControlling, display: VirtualDisplayControlling, loginItem: LoginItemControlling,
         store: SettingsStore, viewerLeaveGrace: TimeInterval = AppModel.defaultViewerLeaveGrace) {
        self.engine = engine
        self.display = display
        self.loginItem = loginItem
        self.store = store
        self.viewerLeaveGrace = viewerLeaveGrace
        self.settings = store.load()
        self.screenRecordingGranted = engine.hasScreenRecordingPermission
        self.startAtLogin = loginItem.isEnabled
        self.loginItemMessage = loginItem.statusNote

        engine.statePublisher.sink { [weak self] in self?.streamStateChanged($0) }.store(in: &cancellables)
        engine.viewerPublisher.sink { [weak self] in self?.viewerChanged($0) }.store(in: &cancellables)
        engine.statsPublisher.sink { [weak self] in self?.stats = $0 }.store(in: &cancellables)
        engine.captureErrorPublisher.sink { [weak self] in self?.captureError = $0 }.store(in: &cancellables)
        engine.pairingStatePublisher.sink { [weak self] in self?.pairingState = $0 }.store(in: &cancellables)
        engine.codePublisher.sink { [weak self] in self?.code = $0 }.store(in: &cancellables)
        display.onRemoved = { [weak self] id in self?.displayRemoved(id) }
    }

    /// The real app: PairingClient against the hosted service, StreamEngine, DisplayManager.shared.
    static func live(store: SettingsStore = .forLaunch()) -> AppModel {
        let settings = store.load()
        let pairing = PairingClient()
        let engine = StreamEngine(pairing: pairing, settings: settings.streamSettings)
        return live(engine: engine, store: store, loginItem: LiveLoginItem())
    }

    /// The real model (DisplayManager.shared, live system status) around an engine the caller
    /// built. The headless `--stream-test --extend` harness uses it with its own pairing service
    /// and capturer factory, so it runs exactly the code paths the UI drives.
    static func live(engine: StreamEngine, store: SettingsStore, loginItem: LoginItemControlling) -> AppModel {
        let model = AppModel(engine: engine, display: LiveVirtualDisplay(), loginItem: loginItem, store: store)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak model] _ in model?.refreshSystemStatus() }
            .store(in: &model.cancellables)
        return model
    }

    // MARK: - Actions

    /// Shows or hides the menu bar item; a write of the current value is ignored (no publish).
    func setShowMenuBarIcon(_ show: Bool) {
        guard settings.showMenuBarIcon != show else { return }
        settings.showMenuBarIcon = show
    }

    /// The quality picker: a preset sets the frame rate and bitrate too; applied live and saved.
    func setQuality(_ choice: QualityChoice) {
        guard settings.quality != choice else { return }
        settings.applyQuality(choice)
    }

    /// Starts pairing and sharing. Without Screen Recording permission nothing starts and the
    /// engine reports `.needsScreenRecordingPermission` (no system prompt is shown).
    func start() {
        guard !isRunning else { return }
        refreshSystemStatus()
        guard engine.hasScreenRecordingPermission else {
            engine.start(source: .display(display.mirrorSource())) // sets .needsScreenRecordingPermission only
            return
        }
        isRunning = true
        let initial = idleSource()
        engine.start(source: initial)
        currentSource = initial
        scheduleReconcile()
    }

    /// Stops sharing: the viewer is disconnected, every pairing socket closes and the virtual
    /// display is removed. `start()` pairs again with a fresh code.
    func stop() {
        // Not running first: the engine's "viewer gone" must not start a grace period.
        isRunning = false
        endLeaveGrace()
        engine.stop()
        currentSource = nil
        scheduleReconcile()
    }

    /// Ends the current viewer's session (and removes the virtual display) but keeps sharing on:
    /// pairing restarts at once with a fresh code.
    func disconnectViewer() {
        guard isRunning else { return }
        stop()
        start()
    }

    func toggleRunning() {
        isRunning ? stop() : start()
    }

    /// Shows the system Screen Recording prompt. Only ever called from a button.
    func requestScreenRecording() {
        engine.requestPermission()
        refreshSystemStatus()
    }

    func openScreenRecordingSettings() {
        SystemSettingsLink.open(SystemSettingsLink.screenRecording)
    }

    /// macOS applies a new Screen Recording grant only to a freshly launched process.
    func relaunch() {
        prepareForTermination()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func setStartAtLogin(_ enabled: Bool) {
        do {
            try loginItem.setEnabled(enabled)
            loginItemMessage = loginItem.statusNote
        } catch {
            loginItemMessage = "Could not change Start at login: \(error.localizedDescription)"
        }
        startAtLogin = loginItem.isEnabled
    }

    func refreshSystemStatus() {
        screenRecordingGranted = engine.hasScreenRecordingPermission
        startAtLogin = loginItem.isEnabled
        if loginItemMessage == nil || loginItemMessage == loginItem.statusNote { loginItemMessage = loginItem.statusNote }
    }

    /// App quit: stop the engine and remove the virtual display synchronously (F12).
    func prepareForTermination() {
        reconcileTask?.cancel()
        isRunning = false
        endLeaveGrace()
        engine.stop()
        display.destroyNow()
        virtualDisplayID = nil
        virtualDisplayRequest = nil
    }

    /// Resolves once queued display work has finished, including a pending removal after a
    /// viewer left (tests, the headless harness).
    func waitForIdle() async {
        while let task = leaveGraceTask ?? reconcileTask { await task.value }
    }

    // MARK: - Observed changes

    private func settingsChanged(from old: AppSettings) {
        let new = settings
        store.save(new)
        applyStreamSettings(new, from: old)
        if new.mode != old.mode || new.arrangement != old.arrangement
            || new.resolution != old.resolution || new.hiDPI != old.hiDPI {
            scheduleReconcile()
        }
    }

    /// Live quality changes: a preset goes to the engine in one call (frame rate, bitrate and
    /// congestion behaviour); manual values go one by one.
    private func applyStreamSettings(_ new: AppSettings, from old: AppSettings) {
        if new.quality != old.quality, let preset = new.quality.preset {
            engine.setPreset(preset)
            return
        }
        if new.quality != old.quality, old.quality.preset?.keepsResolution == false {
            // Leaving Smooth for Custom: back to dropping frames before resolution (what Custom
            // starts with after a relaunch), then the manual values.
            engine.setPreset(.balanced)
            engine.setFrameRate(new.frameRate)
            engine.setBitrate(mbps: new.bitrateMbps)
            return
        }
        if new.bitrateMbps != old.bitrateMbps { engine.setBitrate(mbps: new.bitrateMbps) }
        if new.frameRate != old.frameRate { engine.setFrameRate(new.frameRate) }
    }

    private func streamStateChanged(_ state: StreamState) {
        streamState = state
        if state == .needsScreenRecordingPermission {
            screenRecordingGranted = false
            if isRunning {
                // The engine stopped itself (and pairing); follow it and remove the display.
                endLeaveGrace()
                isRunning = false
                currentSource = nil
                scheduleReconcile()
            }
        }
    }

    private func viewerChanged(_ newViewer: ViewerInfo?) {
        guard newViewer != viewer else { return }
        viewer = newViewer
        if newViewer == nil, isRunning, settings.mode == .extend, virtualDisplayID != nil, viewerLeaveGrace > 0 {
            // Keep the display for a moment: a replacing viewer resizes it instead (F10).
            startLeaveGrace()
            return
        }
        endLeaveGrace()
        scheduleReconcile()
    }

    private func startLeaveGrace() {
        leaveGraceTask?.cancel()
        let delay = UInt64(viewerLeaveGrace * 1_000_000_000)
        leaveGraceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            self.leaveGraceTask = nil
            self.scheduleReconcile()
        }
    }

    private func endLeaveGrace() {
        leaveGraceTask?.cancel()
        leaveGraceTask = nil
    }

    private func displayRemoved(_ id: CGDirectDisplayID) {
        guard !displayOperationInFlight, id == virtualDisplayID else { return }
        virtualDisplayID = nil
        virtualDisplayRequest = nil
        appliedArrangement = nil
        // Removed while DualDesk is on its way out anyway (Stop, quit, a signal, a mode switch):
        // that is not a failure worth reporting.
        guard wantsVirtualDisplay || leaveGraceTask != nil else { return }
        Self.log.error("virtual display \(id) was removed by macOS")
        displayError = "macOS removed the virtual display. Stop and start sharing to create it again."
    }

    // MARK: - Reconcile loop

    private var wantsVirtualDisplay: Bool {
        isRunning && settings.mode == .extend && viewer != nil
    }

    private func idleSource() -> StreamSource {
        settings.mode == .mirror ? .display(display.mirrorSource()) : Self.extendPlaceholder
    }

    private func scheduleReconcile() {
        reconcileRequested = true
        guard reconcileTask == nil else { return }
        reconcileTask = Task { [weak self] in
            while true {
                guard let self, self.reconcileRequested, !Task.isCancelled else { break }
                self.reconcileRequested = false
                await self.reconcile()
            }
            self?.reconcileTask = nil
        }
    }

    private func reconcile() async {
        if wantsVirtualDisplay {
            await ensureVirtualDisplay()
        } else if leaveGraceTask != nil, isRunning, settings.mode == .extend {
            // The viewer just left: keep the display (and the engine on it) until the grace
            // period ends or the next viewer arrives.
        } else {
            endLeaveGrace() // removing anyway (Stop, Mirror, permission lost): nothing to wait for
            if isRunning { point(at: idleSource()) }
            await removeVirtualDisplay()
        }
    }

    private func ensureVirtualDisplay() async {
        let request = resolutionPlan.request
        var forceRestart = false
        displayOperationInFlight = true
        defer { displayOperationInFlight = false }
        do {
            if let currentID = virtualDisplayID, let currentRequest = virtualDisplayRequest {
                if currentRequest != request {
                    let id = try await display.changeResolution(request)
                    virtualDisplayID = id
                    virtualDisplayRequest = request
                    // Same ID: the engine's retarget would be a no-op, so restart capture explicitly
                    // to pick up the new size.
                    forceRestart = id == currentID
                    if id != currentID { appliedArrangement = nil }
                }
            } else {
                let id = try await display.create(request)
                virtualDisplayID = id
                virtualDisplayRequest = request
                appliedArrangement = nil
            }
            displayError = nil
        } catch {
            Self.log.error("virtual display: \(error.localizedDescription, privacy: .public)")
            displayError = "Virtual display: \(error.localizedDescription)"
        }
        if virtualDisplayID != nil, appliedArrangement != settings.arrangement {
            let arrangement = settings.arrangement
            do {
                try await display.arrange(arrangement)
                appliedArrangement = arrangement
            } catch {
                displayError = "Arrangement: \(error.localizedDescription)"
            }
        }
        if let id = virtualDisplayID { point(at: .display(id), forceRestart: forceRestart) }
    }

    private func removeVirtualDisplay() async {
        guard virtualDisplayID != nil else { return }
        virtualDisplayID = nil
        virtualDisplayRequest = nil
        appliedArrangement = nil
        displayOperationInFlight = true
        await display.destroy()
        displayOperationInFlight = false
    }

    /// Points the engine at `source` (live while running). `forceRestart` restarts capture of the
    /// same display in place (`restartCapture`), so a new display size is picked up.
    private func point(at source: StreamSource, forceRestart: Bool = false) {
        guard isRunning else { return }
        if source == currentSource {
            if forceRestart, case .display = source { engine.restartCapture() }
            return
        }
        switch source {
        case .display(let id): engine.retarget(id)
        case .synthetic: engine.start(source: source) // while running: switches the source live
        }
        currentSource = source
    }
}

/// The one-line status under the code (pure, unit tested).
enum StatusText {
    static func line(isRunning: Bool, stream: StreamState, pairing: PairingClient.State, viewer: ViewerInfo?,
                     mode: ShareMode, displayError: String?, captureError: String?, now: Date = Date()) -> String {
        if stream == .needsScreenRecordingPermission {
            return "Screen Recording permission is needed before DualDesk can share."
        }
        guard isRunning else { return "Stopped. Press Start to share." }
        if let viewer {
            let px = ResolutionPlanner.nativePixels(width: viewer.width, height: viewer.height, dpr: viewer.dpr)
            let who = "\(viewer.name), \(px.width) x \(px.height)"
            if let displayError, mode == .extend { return "Connected: \(who). \(displayError)" }
            if let captureError { return "Connected: \(who). Capture problem: \(captureError)" }
            switch stream {
            case .streaming: return "Connected: \(who)"
            case .failed(let reason): return "Connection to \(viewer.name) failed: \(reason)"
            default: return "Connecting to \(who)..."
            }
        }
        if case .failed(let reason) = stream {
            return "The last connection failed (\(reason)). Waiting for the next viewer."
        }
        switch pairing {
        case .idle, .registering: return "Getting a pairing code..."
        case .waiting: return "Waiting for a viewer. Open the address on any device and type the code."
        case .paired: return "Connecting..."
        case .error(let failure):
            switch failure {
            case .locked(let at):
                return "The pairing service is rate limiting this network; retrying \(relative(at, now))."
            case .connectionFailed(let at):
                return "Cannot reach the pairing service (is the Mac online?); retrying \(relative(at, now))."
            case let .rejected(reason, at):
                return "The pairing service refused the code (\(reason)); retrying \(relative(at, now))."
            }
        }
    }

    private static func relative(_ date: Date, _ now: Date) -> String {
        let s = Int(date.timeIntervalSince(now).rounded(.up))
        return s <= 0 ? "now" : "in \(s) s"
    }
}

/// Live stats as short lines for the UI (pure).
enum StatsText {
    static func lines(_ s: StreamStats?) -> [String] {
        guard let s else { return [] }
        var out: [String] = []
        var codec = s.codec ?? "?"
        if let impl = s.encoderImplementation { codec += " (\(impl)\(s.hardwareAccelerated == true ? ", hardware" : ""))" }
        out.append("Codec: \(codec)")
        if let w = s.frameWidth, let h = s.frameHeight { out.append("Frame: \(w) x \(h)") }
        if let fps = s.framesPerSecond { out.append(String(format: "Frame rate: %.0f fps", fps)) }
        if let bps = s.bitrateBps { out.append(String(format: "Bitrate: %.1f Mbps", Double(bps) / 1_000_000)) }
        if let rtt = s.roundTripTimeMs { out.append(String(format: "Round trip: %.0f ms", rtt)) }
        if let reason = s.qualityLimitationReason, reason != "none" { out.append("Limited by: \(reason)") }
        return out
    }
}
