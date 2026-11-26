import Combine
import CoreGraphics
import XCTest
@testable import DualDesk

// App shell (AppModel and its pure helpers), with fakes for the engine, the virtual display and
// the login item. No network, no virtual display, no permission prompt.

@MainActor
final class FakeShellEngine: StreamControlling {
    var granted = true
    var log: [String] = []
    let state = CurrentValueSubject<StreamState, Never>(.idle)
    let viewer = CurrentValueSubject<ViewerInfo?, Never>(nil)
    let stats = CurrentValueSubject<StreamStats?, Never>(nil)
    let captureError = CurrentValueSubject<String?, Never>(nil)
    let pairingState = CurrentValueSubject<PairingClient.State, Never>(.idle)
    let code = CurrentValueSubject<String?, Never>(nil)
    private(set) var running = false

    var hasScreenRecordingPermission: Bool { granted }
    var statePublisher: AnyPublisher<StreamState, Never> { state.eraseToAnyPublisher() }
    var viewerPublisher: AnyPublisher<ViewerInfo?, Never> { viewer.eraseToAnyPublisher() }
    var statsPublisher: AnyPublisher<StreamStats?, Never> { stats.eraseToAnyPublisher() }
    var captureErrorPublisher: AnyPublisher<String?, Never> { captureError.eraseToAnyPublisher() }
    var pairingStatePublisher: AnyPublisher<PairingClient.State, Never> { pairingState.eraseToAnyPublisher() }
    var codePublisher: AnyPublisher<String?, Never> { code.eraseToAnyPublisher() }

    func start(source: StreamSource) {
        log.append("start(\(source))")
        if source.needsScreenRecording && !granted {
            running = false
            state.send(.needsScreenRecordingPermission)
            return
        }
        if !running {
            running = true
            state.send(.waitingForViewer)
        }
    }
    func retarget(_ displayID: CGDirectDisplayID) { log.append("retarget(\(displayID))") }
    func restartCapture() { log.append("restartCapture") }
    func setBitrate(mbps: Double) { log.append("bitrate(\(mbps))") }
    func setFrameRate(_ fps: Int) { log.append("fps(\(fps))") }
    func setPreset(_ preset: QualityPreset) { log.append("preset(\(preset.rawValue))") }
    func stop() {
        log.append("stop")
        running = false
        viewer.send(nil)
        state.send(.idle)
    }
    func requestPermission() -> Bool { log.append("requestPermission"); return granted }

    func join(_ info: ViewerInfo) { viewer.send(info) }
    func leave() { viewer.send(nil); if running { state.send(.waitingForViewer) } }
}

@MainActor
final class FakeVirtualDisplay: VirtualDisplayControlling {
    var onRemoved: ((CGDirectDisplayID) -> Void)?
    var log: [String] = []
    var creates = 0, changes = 0, destroys = 0, destroyNows = 0
    var arrangements: [DisplayArrangement] = []
    var current: CGDirectDisplayID?
    var nextID: CGDirectDisplayID = 100
    /// When true, changeResolution keeps the display ID (in-place change); else it re-creates.
    var changeInPlace = true
    var createError: Error?
    let mirrorID: CGDirectDisplayID = 1

    func create(_ request: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        await Task.yield()
        if let createError { throw createError }
        try request.validate()
        creates += 1
        nextID += 1
        current = nextID
        log.append("create(\(request.width)x\(request.height),hiDPI=\(request.hiDPI))")
        return nextID
    }
    func changeResolution(_ request: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        await Task.yield()
        try request.validate()
        changes += 1
        log.append("change(\(request.width)x\(request.height),hiDPI=\(request.hiDPI))")
        if !changeInPlace {
            if let old = current { onRemoved?(old) }
            nextID += 1
            current = nextID
        }
        return current!
    }
    func arrange(_ arrangement: DisplayArrangement) async throws {
        await Task.yield()
        arrangements.append(arrangement)
        log.append("arrange(\(arrangement.placement.rawValue),\(arrangement.alignment.rawValue))")
    }
    func destroy() async {
        await Task.yield()
        destroys += 1
        log.append("destroy")
        if let old = current { current = nil; onRemoved?(old) }
    }
    func destroyNow() {
        destroyNows += 1
        current = nil
    }
    func mirrorSource() -> CGDirectDisplayID { mirrorID }
    func anchorDisplaySize() -> CGSize { CGSize(width: 1512, height: 982) }
}

@MainActor
final class FakeLoginItem: LoginItemControlling {
    var isEnabled = false
    var statusNote: String?
    var error: Error?
    func setEnabled(_ enabled: Bool) throws {
        if let error { throw error }
        isEnabled = enabled
    }
}

/// A SettingsStore that keeps its values in memory. (A throwaway UserDefaults suite left a
/// DualDeskTests.<uuid>.plist in ~/Library/Preferences for every test, even after
/// removePersistentDomain: cfprefsd writes the emptied domain back.)
private func freshStore() -> SettingsStore {
    SettingsStore(defaults: InMemoryDefaults())
}

private let laptop = ViewerInfo(width: 1920, height: 1080, dpr: 1, name: "Windows laptop")
private let retinaLaptop = ViewerInfo(width: 1440, height: 900, dpr: 2, name: "MacBook")

@MainActor
final class AppModelTests: XCTestCase {
    var engine: FakeShellEngine!
    var display: FakeVirtualDisplay!
    var login: FakeLoginItem!
    var store: SettingsStore!

    override func setUp() async throws {
        engine = FakeShellEngine()
        display = FakeVirtualDisplay()
        login = FakeLoginItem()
        store = freshStore()
    }

    /// `leaveGrace` 0 (the default here) removes the display the moment its viewer goes.
    private func makeModel(leaveGrace: TimeInterval = 0, _ configure: (inout AppSettings) -> Void = { _ in }) -> AppModel {
        var s = AppSettings()
        configure(&s)
        store.save(s)
        return AppModel(engine: engine, display: display, loginItem: login, store: store, viewerLeaveGrace: leaveGrace)
    }

    func testMenuBarIconToggleSavesAndIgnoresNoOpWrites() {
        let model = makeModel()
        var publishes = 0
        let sub = model.objectWillChange.sink { publishes += 1 }
        model.setShowMenuBarIcon(true) // MenuBarExtra writes the current value back on updates
        XCTAssertEqual(publishes, 0, "writing the current value must not republish (recursed before)")
        model.setShowMenuBarIcon(false)
        XCTAssertEqual(publishes, 1)
        XCTAssertFalse(store.load().showMenuBarIcon, "hidden icon is remembered")
        model.setShowMenuBarIcon(true)
        XCTAssertTrue(store.load().showMenuBarIcon)
        sub.cancel()
        XCTAssertTrue(engine.log.isEmpty, "the icon setting does not touch sharing")
    }

    func testExtendCreatesDisplayOnViewerJoinAndRemovesItOnLeave() async {
        let model = makeModel()
        model.start()
        await model.waitForIdle()
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(engine.log, ["start(\(AppModel.extendPlaceholder))"])
        XCTAssertEqual(display.creates, 0, "no viewer yet: no virtual display")

        engine.join(laptop)
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.log.first, "create(1920x1080,hiDPI=false)")
        XCTAssertEqual(display.arrangements, [DisplayArrangement(placement: .right, alignment: .center)])
        XCTAssertEqual(model.virtualDisplayID, 101)
        XCTAssertEqual(engine.log.last, "retarget(101)")

        engine.join(laptop) // same viewer info again: nothing changes
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.changes, 0)

        engine.leave()
        await model.waitForIdle()
        XCTAssertEqual(display.destroys, 1)
        XCTAssertNil(model.virtualDisplayID)
        XCTAssertEqual(engine.log.last, "start(\(AppModel.extendPlaceholder))", "engine back on the placeholder before the display goes")
        XCTAssertNil(model.displayError, "our own removal is not reported as an error")
    }

    func testMirrorNeverCreatesADisplay() async {
        let model = makeModel { $0.mode = .mirror }
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        XCTAssertEqual(engine.log, ["start(display(1))"])
        XCTAssertEqual(display.creates, 0)
        engine.leave()
        await model.waitForIdle()
        XCTAssertEqual(display.destroys, 0)
    }

    func testModeSwitchesWhileConnected() async {
        let model = makeModel { $0.mode = .mirror }
        model.start()
        engine.join(laptop)
        await model.waitForIdle()

        model.settings.mode = .extend
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(engine.log.last, "retarget(101)")

        model.settings.mode = .mirror
        await model.waitForIdle()
        XCTAssertEqual(display.destroys, 1)
        XCTAssertEqual(engine.log.last, "retarget(1)", "retargets to the built-in display")
        XCTAssertFalse(engine.log.contains("stop"), "a mode switch never re-pairs")
        XCTAssertEqual(display.creates, 1)
    }

    func testStopRemovesDisplayOnceAndStartPairsAgain() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        model.stop()
        await model.waitForIdle()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.destroys, 1)
        XCTAssertTrue(engine.log.contains("stop"))

        model.stop() // again: nothing more to remove
        await model.waitForIdle()
        XCTAssertEqual(display.destroys, 1)

        model.start()
        await model.waitForIdle()
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(display.creates, 1)
    }

    func testDisconnectViewerKeepsSharing() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        model.disconnectViewer()
        await model.waitForIdle()
        XCTAssertTrue(model.isRunning)
        XCTAssertNil(model.viewer)
        XCTAssertEqual(display.destroys, 1)
        XCTAssertEqual(Array(engine.log.suffix(2)), ["stop", "start(\(AppModel.extendPlaceholder))"])
    }

    func testJoinAndLeaveBeforeWorkRunsCoalesces() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        engine.leave()
        engine.join(retinaLaptop)
        engine.leave()
        await model.waitForIdle()
        XCTAssertEqual(display.creates, display.destroys)
        XCTAssertNil(model.virtualDisplayID)
        XCTAssertLessThanOrEqual(display.creates, 1)
    }

    func testStopDuringCreationStillRemovesDisplay() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await Task.yield() // reconcile has started and is awaiting create
        model.stop()
        await model.waitForIdle()
        XCTAssertEqual(display.creates, display.destroys)
        XCTAssertNil(display.current)
        XCTAssertNil(model.virtualDisplayID)
    }

    func testReplacementViewerResizesInsteadOfRecreating() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        engine.join(retinaLaptop) // F10: a new viewer replaces the old one
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.changes, 1)
        XCTAssertEqual(display.log.last, "change(2304x1440,hiDPI=false)")
        // Same ID after an in-place change: capture of that display restarts in place (no detour
        // through the placeholder, no renegotiation).
        XCTAssertEqual(Array(engine.log.suffix(2)), ["retarget(101)", "restartCapture"])
        XCTAssertEqual(engine.log.filter { $0 == "start(\(AppModel.extendPlaceholder))" }.count, 1,
                       "only the initial start used the placeholder")
    }

    /// What the engine really publishes when a viewer replaces another (F10): the old viewer's end
    /// (nil) first, then the new one. The display is kept and resized, never removed and re-created.
    func testReplacingViewerWithinTheGraceKeepsTheDisplay() async {
        let model = makeModel(leaveGrace: 0.3)
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        XCTAssertEqual(model.virtualDisplayID, 101)

        engine.leave()
        await Task.yield()
        XCTAssertEqual(model.virtualDisplayID, 101, "kept during the grace period")
        engine.join(retinaLaptop)
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.destroys, 0)
        XCTAssertEqual(display.changes, 1)
        XCTAssertEqual(display.log.last(where: { $0.hasPrefix("change") }), "change(2304x1440,hiDPI=false)")
        XCTAssertEqual(model.virtualDisplayID, 101)
        XCTAssertEqual(engine.log.filter { $0 == "start(\(AppModel.extendPlaceholder))" }.count, 1,
                       "the engine stayed on the display (only the initial start used the placeholder)")
        XCTAssertEqual(engine.log.last, "restartCapture")

        // A viewer that leaves for good: the display goes once the grace period is over.
        engine.leave()
        await Task.yield()
        XCTAssertNotNil(model.virtualDisplayID)
        await model.waitForIdle()
        XCTAssertNil(model.virtualDisplayID)
        XCTAssertEqual(display.destroys, 1)
        XCTAssertEqual(engine.log.last, "start(\(AppModel.extendPlaceholder))")
        XCTAssertNil(model.displayError)
    }

    func testStopAndModeSwitchDuringTheGraceRemoveTheDisplayAtOnce() async {
        let model = makeModel(leaveGrace: 30)
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        engine.leave()
        model.settings.mode = .mirror
        await model.waitForIdle() // would take 30 s if the grace were still running
        XCTAssertEqual(display.destroys, 1)
        XCTAssertEqual(engine.log.last, "retarget(1)")

        model.settings.mode = .extend
        engine.join(laptop)
        await model.waitForIdle()
        XCTAssertEqual(display.creates, 2)
        engine.leave()
        model.stop()
        await model.waitForIdle()
        XCTAssertEqual(display.destroys, 2)
        XCTAssertNil(model.displayError)
    }

    func testOwnRemovalOnTheWayOutIsNotAnError() async {
        for grace in [0, 30.0] {
            display = FakeVirtualDisplay()
            let model = makeModel(leaveGrace: grace)
            model.start()
            engine.join(laptop)
            await model.waitForIdle()
            model.stop() // the engine reports the viewer gone: no grace period while stopping
            display.onRemoved?(101) // e.g. DisplayManager's signal hook removed it first
            XCTAssertNil(model.displayError, "grace \(grace)")
            await model.waitForIdle() // returns at once: nothing is held for a next viewer
            XCTAssertNil(model.virtualDisplayID)
        }
    }

    func testResolutionAndHiDPIApplyLive() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()

        display.changeInPlace = false
        model.settings.resolution = .preset(.p1440)
        await model.waitForIdle()
        XCTAssertEqual(display.log.suffix(2), ["change(2560x1440,hiDPI=false)", "arrange(right,center)"])
        XCTAssertEqual(model.virtualDisplayID, 102)
        XCTAssertEqual(engine.log.last, "retarget(102)")
        XCTAssertNil(model.displayError, "a re-create's removal of the old display is not an error")

        display.changeInPlace = true
        model.settings.hiDPI = true
        await model.waitForIdle()
        XCTAssertEqual(display.log.last, "change(2560x1440,hiDPI=true)")
        XCTAssertEqual(model.virtualDisplayRequest?.pixelWidth, 5120)
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(engine.log.last, "restartCapture", "in-place change: same display, capture restarted")
    }

    func testArrangementAppliesLive() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        model.settings.placement = .above
        model.settings.alignment = .start
        await model.waitForIdle()
        XCTAssertEqual(display.arrangements.last, DisplayArrangement(placement: .above, alignment: .start))
        XCTAssertEqual(display.creates, 1)
        XCTAssertEqual(display.changes, 0)
    }

    func testCreateFailureIsShownAndNotRetriedInALoop() async {
        display.createError = DisplayError.privateAPIUnavailable("test")
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        XCTAssertNotNil(model.displayError)
        XCTAssertNil(model.virtualDisplayID)
        XCTAssertTrue(model.statusLine.contains("Virtual display"))
    }

    func testDisplayRemovedByMacOSIsReported() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        display.onRemoved?(101)
        XCTAssertNil(model.virtualDisplayID)
        XCTAssertNotNil(model.displayError)
    }

    func testNoPermissionStartsNothing() async {
        engine.granted = false
        let model = makeModel()
        model.start()
        await model.waitForIdle()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.streamState, .needsScreenRecordingPermission)
        XCTAssertFalse(model.screenRecordingGranted)
        XCTAssertFalse(engine.log.contains("requestPermission"), "never prompts on its own")
        XCTAssertTrue(model.statusLine.contains("Screen Recording"))

        model.requestScreenRecording()
        XCTAssertEqual(engine.log.last, "requestPermission")
    }

    func testEngineLosingPermissionWhileRunningRemovesDisplay() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        engine.state.send(.needsScreenRecordingPermission)
        await model.waitForIdle()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(display.destroys, 1)
    }

    func testBitrateAndFrameRateApplyLiveAndPersist() async {
        let model = makeModel()
        model.settings.bitrateMbps = 18
        model.settings.frameRate = 30
        XCTAssertEqual(engine.log, ["bitrate(18.0)", "fps(30)"])
        XCTAssertEqual(store.load().bitrateMbps, 18)
        XCTAssertEqual(store.load().frameRate, 30)
    }

    func testPresetAppliesLiveAsOneCallAndPersists() {
        let model = makeModel()
        XCTAssertEqual(model.settings.quality, .balanced, "default")
        model.setQuality(.sharp)
        XCTAssertEqual(engine.log, ["preset(sharp)"], "both values in one engine call, no separate setters")
        XCTAssertEqual(model.settings.frameRate, 30)
        XCTAssertEqual(model.settings.bitrateMbps, 25)
        XCTAssertEqual(store.load().quality, .sharp)
        model.setQuality(.sharp)
        XCTAssertEqual(engine.log, ["preset(sharp)"], "re-selecting the current preset is a no-op")
        model.setQuality(.smooth)
        XCTAssertEqual(engine.log, ["preset(sharp)", "preset(smooth)"])
        XCTAssertEqual(store.load().frameRate, 60)
        XCTAssertEqual(store.load().bitrateMbps, 20)
        XCTAssertEqual(store.load().quality, .smooth)
    }

    func testManualChangeSwitchesToCustom() {
        let model = makeModel { $0.applyQuality(.sharp) }
        XCTAssertEqual(model.settings.quality, .sharp)
        model.settings.bitrateMbps = 18
        XCTAssertEqual(model.settings.quality, .custom, "slider moved: no silent drift from Sharp")
        XCTAssertEqual(engine.log, ["bitrate(18.0)"])
        XCTAssertEqual(store.load().quality, .custom)
        XCTAssertEqual(store.load().bitrateMbps, 18)

        model.setQuality(.balanced)
        XCTAssertEqual(model.settings.quality, .balanced)
        model.settings.frameRate = 30
        XCTAssertEqual(model.settings.quality, .custom, "frame rate changed by hand")
        XCTAssertEqual(engine.log, ["bitrate(18.0)", "preset(balanced)", "fps(30)"])

        // Writing back the current value (SwiftUI does this) keeps the preset.
        model.setQuality(.sharp)
        model.settings.frameRate = 30
        model.settings.bitrateMbps = 25
        XCTAssertEqual(model.settings.quality, .sharp)
    }

    func testLeavingSmoothForCustomRestoresKeepResolution() {
        let model = makeModel { $0.applyQuality(.smooth) }
        model.settings.frameRate = 30
        XCTAssertEqual(model.settings.quality, .custom)
        XCTAssertEqual(engine.log, ["preset(balanced)", "fps(30)", "bitrate(20.0)"])
        XCTAssertTrue(model.settings.streamSettings.keepsResolution)

        engine.log = []
        model.setQuality(.smooth)
        model.setQuality(.custom) // picked Custom directly: values kept
        XCTAssertEqual(engine.log, ["preset(smooth)", "preset(balanced)", "fps(60)", "bitrate(20.0)"])
        XCTAssertEqual(model.settings.frameRate, 60)
        XCTAssertEqual(model.settings.bitrateMbps, 20)
    }

    func testTerminationRemovesDisplaySynchronously() async {
        let model = makeModel()
        model.start()
        engine.join(laptop)
        await model.waitForIdle()
        model.prepareForTermination()
        XCTAssertEqual(display.destroyNows, 1)
        XCTAssertTrue(engine.log.contains("stop"))
        XCTAssertNil(model.virtualDisplayID)
    }

    func testPublishesPairingCodeAndQRPayload() {
        let model = makeModel()
        engine.code.send("123456")
        engine.pairingState.send(.waiting)
        XCTAssertEqual(model.code, "123456")
        XCTAssertEqual(model.qrPayload, "https://dualdesk.sxm-labs.workers.dev/?code=123456")
    }

    func testStartAtLogin() {
        let model = makeModel()
        model.setStartAtLogin(true)
        XCTAssertTrue(model.startAtLogin)
        login.error = NSError(domain: "test", code: 1)
        model.setStartAtLogin(false)
        XCTAssertTrue(model.startAtLogin)
        XCTAssertNotNil(model.loginItemMessage)
    }
}

final class ResolutionPlannerTests: XCTestCase {
    private func plan(_ w: Int, _ h: Int, dpr: Double, hiDPI: Bool = false) -> ResolutionPlan {
        ResolutionPlanner.plan(choice: .matchViewer, hiDPI: hiDPI, viewer: ViewerInfo(width: w, height: h, dpr: dpr, name: "v"))
    }

    func testExactViewerSize() {
        let p = plan(1920, 1080, dpr: 1)
        XCTAssertEqual([p.width, p.height], [1920, 1080])
        XCTAssertNil(p.note)
        XCTAssertFalse(p.hiDPI)
    }

    func testDevicePixelsAreUsed() {
        let p = plan(1280, 720, dpr: 1.5)
        XCTAssertEqual([p.width, p.height], [1920, 1080])
    }

    func testTooLargeShrinksKeepingAspect() {
        let p = plan(1440, 900, dpr: 2) // 2880x1800
        XCTAssertEqual([p.width, p.height], [2304, 1440])
        XCTAssertNotNil(p.note)
    }

    func testTooSmallGrows() {
        let p = plan(800, 600, dpr: 1)
        XCTAssertEqual([p.width, p.height], [1280, 960])
        XCTAssertNotNil(p.note)
    }

    func testPortraitIsClampedAndExplained() {
        let p = plan(390, 844, dpr: 3) // 1170x2532
        XCTAssertEqual([p.width, p.height], [1280, 1440])
        XCTAssertTrue(p.note?.contains("portrait") == true)
    }

    func testOddSizesBecomeEven() {
        let p = plan(1365, 767, dpr: 1)
        XCTAssertEqual([p.width, p.height], [1366, 768])
        XCTAssertEqual(p.width % 2, 0)
    }

    func testPresetIgnoresViewerAndHiDPIIsPassedThrough() {
        let p = ResolutionPlanner.plan(choice: .preset(.p900), hiDPI: true, viewer: ViewerInfo(width: 390, height: 844, dpr: 3, name: "v"))
        XCTAssertEqual([p.width, p.height], [1600, 900])
        XCTAssertEqual(p.request.pixelWidth, 3200)
        XCTAssertNil(p.note)
    }

    func testNoViewerFallsBackTo1080p() {
        let p = ResolutionPlanner.plan(choice: .matchViewer, hiDPI: false, viewer: nil)
        XCTAssertEqual([p.width, p.height], [1920, 1080])
    }

    func testEveryPlanIsAcceptedByDisplayManager() throws {
        let sizes = [(1, 1), (320, 568), (768, 1024), (1024, 768), (1366, 768), (1536, 864), (2560, 1080),
                     (3440, 1440), (5120, 1440), (1920, 1200), (3840, 2160), (100_000, 10)]
        for (w, h) in sizes {
            for dpr in [1.0, 1.25, 2, 3] {
                let p = plan(w, h, dpr: dpr)
                XCTAssertNoThrow(try p.request.validate(), "\(w)x\(h)@\(dpr) gave \(p.width)x\(p.height)")
                XCTAssertEqual(p.width % 2, 0)
                XCTAssertEqual(p.height % 2, 0)
            }
        }
    }

    func testBadDprIsTreatedAsOne() {
        XCTAssertEqual(ResolutionPlanner.nativePixels(width: 1920, height: 1080, dpr: .nan).width, 1920)
        XCTAssertEqual(ResolutionPlanner.nativePixels(width: 1920, height: 1080, dpr: 0).height, 1080)
    }
}

final class AppSettingsTests: XCTestCase {
    func testDefaults() {
        let s = AppSettings()
        XCTAssertEqual(s.mode, .extend)
        XCTAssertEqual(s.resolution, .matchViewer)
        XCTAssertFalse(s.hiDPI)
        XCTAssertEqual(s.placement, .right)
        XCTAssertEqual(s.alignment, .center)
        XCTAssertTrue(s.showMenuBarIcon, "menu bar icon shown by default")
    }

    func testMenuBarIconRoundTripAndOldStoreWithoutTheKey() {
        let store = freshStore()
        var s = AppSettings()
        s.showMenuBarIcon = false
        s.mode = .mirror
        store.save(s)
        XCTAssertEqual(store.load(), s)
        XCTAssertFalse(store.load().showMenuBarIcon)

        // A store written before the setting existed: icon shown, other values kept.
        let old = #"{"mode":"mirror","placement":"left","alignment":"end","resolution":{"matchViewer":{}},"hiDPI":true,"frameRate":30,"bitrateMbps":12}"#
        store.defaults.set(Data(old.utf8), forKey: SettingsStore.key)
        let loaded = store.load()
        XCTAssertTrue(loaded.showMenuBarIcon)
        XCTAssertEqual(loaded.mode, .mirror)
        XCTAssertEqual(loaded.placement, .left)
        XCTAssertEqual(loaded.alignment, .end)
        XCTAssertTrue(loaded.hiDPI)
        XCTAssertEqual(loaded.frameRate, 30)

        // A wrong type falls back to the default too.
        store.defaults.set(Data(#"{"showMenuBarIcon":"no"}"#.utf8), forKey: SettingsStore.key)
        XCTAssertTrue(store.load().showMenuBarIcon)
    }

    func testSettingsSuiteOverrideArgument() {
        XCTAssertNil(SettingsStore.overrideSuiteName(arguments: ["DualDesk"]))
        XCTAssertEqual(SettingsStore.overrideSuiteName(arguments: ["DualDesk", "--settings-suite", "x.test"]), "x.test")
        XCTAssertNil(SettingsStore.overrideSuiteName(arguments: ["DualDesk", "--settings-suite"]), "missing value")
        XCTAssertNil(SettingsStore.overrideSuiteName(arguments: ["DualDesk", "--settings-suite", "--other"]))
        XCTAssertNil(SettingsStore.overrideSuiteName(arguments: ["DualDesk", "--settings-suite", ""]))
    }

    func testRoundTrip() {
        let store = freshStore()
        XCTAssertEqual(store.load(), AppSettings(), "empty store gives defaults")
        var s = AppSettings()
        s.mode = .mirror
        s.placement = .below
        s.alignment = .end
        s.resolution = .preset(.p1440)
        s.hiDPI = true
        s.frameRate = 30
        s.bitrateMbps = 7
        store.save(s)
        XCTAssertEqual(store.load(), s)
    }

    func testQualityChoiceMapping() {
        XCTAssertEqual(QualityChoice.allCases.map(\.preset), [.sharp, .balanced, .smooth, nil])
        for preset in QualityPreset.allCases { XCTAssertEqual(QualityChoice(preset).preset, preset) }
        XCTAssertEqual(QualityChoice(nil), .custom)
        for choice in QualityChoice.allCases { XCTAssertFalse(choice.hint.isEmpty) }

        var s = AppSettings()
        XCTAssertEqual(s.quality, .balanced)
        XCTAssertEqual(s.streamSettings, StreamSettings(preset: .balanced))
        s.applyQuality(.sharp)
        XCTAssertEqual(s.frameRate, 30)
        XCTAssertEqual(s.bitrateMbps, 25)
        XCTAssertEqual(s.streamSettings, StreamSettings(preset: .sharp))
        s.applyQuality(.smooth)
        XCTAssertEqual(s.frameRate, 60)
        XCTAssertEqual(s.bitrateMbps, 20)
        XCTAssertFalse(s.streamSettings.keepsResolution, "Smooth keeps its congestion behaviour")
        s.applyQuality(.custom)
        XCTAssertEqual(s.frameRate, 60, "Custom keeps the values")
        XCTAssertEqual(s.streamSettings, StreamSettings(bitrateMbps: 20, frameRate: 60))
        s.applyQuality(.balanced)
        s.bitrateMbps = 12
        XCTAssertEqual(s.quality, .custom)
        XCTAssertEqual(s.streamSettings, StreamSettings(bitrateMbps: 12, frameRate: 60))
    }

    func testQualityRoundTripAndOldStores() {
        let store = freshStore()
        for choice in QualityChoice.allCases {
            var s = AppSettings()
            s.applyQuality(choice)
            if choice == .custom { s.bitrateMbps = 9; s.frameRate = 30 }
            store.save(s)
            XCTAssertEqual(store.load(), s, "\(choice)")
            XCTAssertEqual(store.load().quality, choice)
        }

        // Stores from before the picker: the matching preset, else Custom.
        let cases: [(String, QualityChoice)] = [
            (#"{"mode":"mirror","frameRate":60,"bitrateMbps":20}"#, .balanced),
            (#"{"frameRate":30,"bitrateMbps":25}"#, .sharp),
            (#"{"frameRate":30,"bitrateMbps":12}"#, .custom),
            (#"{"mode":"mirror"}"#, .balanced),
            (#"{"frameRate":60,"bitrateMbps":20,"quality":"ultra"}"#, .balanced),
            (#"{"frameRate":30,"bitrateMbps":12,"quality":"sharp"}"#, .custom), // values win
            (#"{"frameRate":60,"bitrateMbps":20,"quality":"smooth"}"#, .smooth),
        ]
        for (json, expected) in cases {
            store.defaults.set(Data(json.utf8), forKey: SettingsStore.key)
            XCTAssertEqual(store.load().quality, expected, json)
        }
        store.defaults.set(Data(#"{"frameRate":30,"bitrateMbps":12,"quality":"sharp"}"#.utf8), forKey: SettingsStore.key)
        XCTAssertEqual(store.load().bitrateMbps, 12)
        XCTAssertEqual(store.load().frameRate, 30)
    }

    func testPartialOrCorruptStoredValuesFallBack() throws {
        let store = freshStore()
        let json = #"{"mode":"mirror","placement":"diagonal","frameRate":144,"bitrateMbps":99}"#
        store.defaults.set(Data(json.utf8), forKey: SettingsStore.key)
        let s = store.load()
        XCTAssertEqual(s.mode, .mirror)
        XCTAssertEqual(s.placement, .right, "unknown value falls back to the default")
        XCTAssertEqual(s.frameRate, 60)
        XCTAssertEqual(s.bitrateMbps, 25)

        store.defaults.set(Data("not json".utf8), forKey: SettingsStore.key)
        XCTAssertEqual(store.load(), AppSettings())
    }
}

final class ShellHelpersTests: XCTestCase {
    func testQRPayload() {
        XCTAssertEqual(ViewerLink.qrPayload(code: "042917"), "https://dualdesk.sxm-labs.workers.dev/?code=042917")
        XCTAssertEqual(ViewerLink.qrPayload(address: "https://example.test//", code: "111111"), "https://example.test/?code=111111")
        XCTAssertEqual(ViewerLink.displayAddress("https://dualdesk.sxm-labs.workers.dev/"), "dualdesk.sxm-labs.workers.dev")
    }

    func testQRImageRenders() throws {
        let image = try XCTUnwrap(QRCode.image(for: ViewerLink.qrPayload(code: "123456"), scale: 4))
        XCTAssertGreaterThan(image.width, 80)
        XCTAssertEqual(image.width, image.height)
    }

    func testArrangementPreviewUsesDisplayLayout() {
        let box = CGSize(width: 300, height: 100)
        let right = ArrangementPreview.layout(anchor: CGSize(width: 1500, height: 1000), display: CGSize(width: 1920, height: 1080),
                                              arrangement: DisplayArrangement(placement: .right, alignment: .start), in: box)
        XCTAssertEqual(right.display.minX, right.anchor.maxX, accuracy: 0.001)
        XCTAssertEqual(right.display.minY, right.anchor.minY, accuracy: 0.001)
        let below = ArrangementPreview.layout(anchor: CGSize(width: 1500, height: 1000), display: CGSize(width: 1920, height: 1080),
                                              arrangement: DisplayArrangement(placement: .below, alignment: .end), in: box)
        XCTAssertEqual(below.display.minY, below.anchor.maxY, accuracy: 0.001)
        XCTAssertEqual(below.display.maxX, below.anchor.maxX, accuracy: 0.001)
        for r in [right.anchor, right.display, below.anchor, below.display] {
            XCTAssertGreaterThanOrEqual(r.minX, 0)
            XCTAssertLessThanOrEqual(r.maxX, box.width + 0.001)
            XCTAssertGreaterThanOrEqual(r.minY, 0)
            XCTAssertLessThanOrEqual(r.maxY, box.height + 0.001)
        }
    }

    func testStatusLines() {
        let now = Date(timeIntervalSince1970: 1000)
        func line(running: Bool = true, stream: StreamState = .waitingForViewer, pairing: PairingClient.State = .waiting,
                  viewer: ViewerInfo? = nil, displayError: String? = nil) -> String {
            StatusText.line(isRunning: running, stream: stream, pairing: pairing, viewer: viewer, mode: .extend,
                            displayError: displayError, captureError: nil, now: now)
        }
        XCTAssertTrue(line(running: false, stream: .idle).hasPrefix("Stopped"))
        XCTAssertTrue(line().hasPrefix("Waiting for a viewer"))
        XCTAssertEqual(line(stream: .streaming(codec: "H264", fps: 60, bitrateMbps: 12), viewer: laptop),
                       "Connected: Windows laptop, 1920 x 1080")
        XCTAssertTrue(line(stream: .connecting, viewer: retinaLaptop).hasPrefix("Connecting to MacBook, 2880 x 1800"))
        XCTAssertTrue(line(pairing: .error(.connectionFailed(retryAt: now.addingTimeInterval(4)))).contains("in 4 s"))
        XCTAssertTrue(line(stream: .needsScreenRecordingPermission).contains("Screen Recording"))
        XCTAssertTrue(line(viewer: laptop, displayError: "Virtual display: boom").contains("boom"))
    }

    func testStatsLines() {
        XCTAssertEqual(StatsText.lines(nil), [])
        var s = StreamStats()
        s.codec = "H264"; s.encoderImplementation = "VideoToolbox"; s.hardwareAccelerated = true
        s.frameWidth = 1920; s.frameHeight = 1080; s.framesPerSecond = 59.6; s.bitrateBps = 11_500_000; s.roundTripTimeMs = 3.2
        XCTAssertEqual(StatsText.lines(s), ["Codec: H264 (VideoToolbox, hardware)", "Frame: 1920 x 1080",
                                            "Frame rate: 60 fps", "Bitrate: 11.5 Mbps", "Round trip: 3 ms"])
    }
}
