import AppKit
import CoreGraphics
import ObjectiveC
import os

/// Owns DualDesk's virtual "Extend" display (F6, F7, F8, F12) and picks the Mirror source (F5).
///
/// This file is the ONLY place that uses Apple's private CGVirtualDisplay API (declared in
/// DualDesk-Bridging-Header.h, weak-imported). Everything else in the app talks to this class,
/// so the private API can be swapped for another backend (e.g. a display driver) in one place.
///
/// Lifetime: the virtual display exists exactly as long as this object holds its
/// CGVirtualDisplay. Releasing it removes the display and macOS moves its windows back. The
/// window server also removes it when this process dies for any reason (crash, SIGKILL).
/// `destroyNow()` additionally runs on app termination, exit(), SIGINT, SIGTERM and SIGHUP.
///
/// Threading: the operations are `async` and run one at a time on a private queue, because
/// CoreGraphics only refreshes this process's view of displays (modes, bounds, the active list)
/// while the main thread runs its AppKit event loop. Blocking the main thread while waiting for
/// macOS to apply a change would therefore never see the change. The host process must run an
/// NSApplication event loop (the app does; DisplayProbe starts one). Callbacks arrive on main.
final class DisplayManager {

    struct VirtualDisplayInfo: Equatable {
        let displayID: CGDirectDisplayID
        let request: VirtualDisplayRequest
        /// Desktop size in points (also its size in the global display space).
        var pointSize: CGSize { request.pointSize }
        /// Framebuffer size: what ScreenCaptureKit delivers at native resolution.
        var pixelSize: CGSize { request.pixelSize }
    }

    struct ArrangeResult: Equatable {
        /// Where the display is now (macOS may nudge it if a third display is in the way).
        let origin: CGPoint
        /// Where DualDesk asked for it to go.
        let expected: CGPoint
        /// False when the display was already in place and nothing was reconfigured.
        let didReconfigure: Bool
    }

    static let shared = DisplayManager()
    static let displayName = DualDeskDisplayIdentity.name

    /// Called on the main queue after the display is created or changes size. The display ID
    /// changes when it had to be re-created; the capture step should retarget its stream here.
    var resolutionChanged: ((VirtualDisplayInfo) -> Void)?
    /// Called on the main queue after the display is removed, by DualDesk or by the window server.
    var displayRemoved: ((CGDirectDisplayID) -> Void)?

    var info: VirtualDisplayInfo? { stateLock.withLock { _info } }
    var displayID: CGDirectDisplayID? { info?.displayID }
    /// The last arrangement asked for; it is re-applied after every create or resize.
    var arrangement: DisplayArrangement? { stateLock.withLock { _arrangement } }

    /// Serialises operations. Waiting for macOS happens here, never on main and never under stateLock.
    private let workQueue = DispatchQueue(label: "com.sxm.dualdesk.display-work")
    /// Queue the private API uses for its own callbacks.
    private let displayQueue = DispatchQueue(label: "com.sxm.dualdesk.virtual-display")
    /// Guards the three fields below; held only for quick reads and writes.
    private let stateLock = NSLock()
    /// The only strong reference to the private object. Dropping it removes the display.
    private var display: CGVirtualDisplay?
    private var _info: VirtualDisplayInfo?
    private var _arrangement: DisplayArrangement?

    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "display")

    init() {
        Self.register(self)
    }

    deinit {
        destroyNow()
    }

    // MARK: - Extend

    /// Creates the "DualDesk Display" virtual monitor and returns its CGDirectDisplayID.
    /// `width` x `height` is the desktop size in points (1280x720 ... 2560x1440); with `hiDPI`
    /// the framebuffer is twice that in each direction. An existing virtual display is removed
    /// first, so calling this again never leaks a display.
    @discardableResult
    func createExtendedDisplay(width: Int, height: Int, hiDPI: Bool, refreshRate: Double = 60) async throws -> CGDirectDisplayID {
        let request = VirtualDisplayRequest(width: width, height: height, hiDPI: hiDPI, refreshRate: refreshRate)
        return try await perform { try self.create(request) }
    }

    /// Changes the size, HiDPI or refresh rate live. By default the display is updated in place
    /// (same display ID, its windows stay); if macOS refuses, or `recreate` is true, the old
    /// display is removed and a new one created. Returns the (possibly new) display ID.
    @discardableResult
    func changeResolution(width: Int, height: Int, hiDPI: Bool, refreshRate: Double = 60,
                          recreate: Bool = false) async throws -> CGDirectDisplayID {
        let request = VirtualDisplayRequest(width: width, height: height, hiDPI: hiDPI, refreshRate: refreshRate)
        return try await perform { try self.change(to: request, recreate: recreate) }
    }

    /// Removes the virtual display (F12) and waits until macOS no longer lists it. Windows on it
    /// move back to the remaining displays. Returns false if it was still listed after `timeout`.
    @discardableResult
    func destroy(timeout: TimeInterval = 2) async -> Bool {
        (try? await perform { self.remove(timeout: timeout) }) ?? false
    }

    /// Removes the virtual display immediately, from any thread, without waiting. Used on exit.
    func destroyNow() {
        guard let removed = take() else { return }
        Self.log.info("released virtual display \(removed)")
        notifyRemoved(removed)
    }

    /// Moves the virtual display next to the main display (F7). Applied live; calling it again
    /// with the same arguments changes nothing. The choice is re-applied after every resize.
    @discardableResult
    func arrange(_ placement: DisplayPlacement, alignment: DisplayAlignment = .center) async throws -> ArrangeResult {
        let arrangement = DisplayArrangement(placement: placement, alignment: alignment)
        return try await perform {
            let id: CGDirectDisplayID? = self.stateLock.withLock {
                self._arrangement = arrangement
                return self._info?.displayID
            }
            guard let id else { throw DisplayError.noVirtualDisplay }
            return try Self.applyArrangement(arrangement, to: id)
        }
    }

    // MARK: - Mirror and enumeration

    /// The display Mirror mode captures: the built-in display (no virtual display needed).
    func mirrorSource() -> CGDirectDisplayID {
        DisplayList.mirrorSourceID()
    }

    /// All active displays, including the virtual one while it exists.
    static func activeDisplays() -> [DisplaySnapshot] {
        DisplayList.active()
    }

    // MARK: - Operations (run on workQueue)

    private func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            workQueue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private func create(_ request: VirtualDisplayRequest) throws -> CGDirectDisplayID {
        try request.validate()
        try Self.checkPrivateAPI()
        Self.installTerminationCleanup()
        _ = remove(timeout: 2)

        let display = try makeDisplay(for: request)
        let id = display.displayID
        stateLock.withLock { self.display = display }   // stored at once so exit hooks can release it
        do {
            guard Self.waitUntil(timeout: 3, { DisplayList.activeIDs().contains(id) }) else {
                throw DisplayError.timedOut("display \(id) to become active")
            }
            try Self.selectMode(request, on: id)
        } catch {
            _ = take()
            throw error
        }
        let info = VirtualDisplayInfo(displayID: id, request: request)
        stateLock.withLock { _info = info }
        reapplyArrangement()
        Self.log.info("created virtual display \(id) \(request.width)x\(request.height) hiDPI=\(request.hiDPI) @\(request.refreshRate)Hz")
        notifyChanged(info)
        return id
    }

    private func change(to request: VirtualDisplayRequest, recreate: Bool) throws -> CGDirectDisplayID {
        try request.validate()
        guard let current = stateLock.withLock({ _info }) else { throw DisplayError.noVirtualDisplay }
        if current.request == request, !recreate { return current.displayID }
        // create() must be the only owner of the old display when it releases it: macOS refuses a
        // second display with the same identity while the old one is alive (spawnProxy kr=0x5).
        guard !recreate, applyInPlace(request) else { return try create(request) }
        do {
            try Self.selectMode(request, on: current.displayID)
        } catch {
            Self.log.error("in-place mode change failed (\(error.localizedDescription)); re-creating")
            return try create(request)
        }
        let info = VirtualDisplayInfo(displayID: current.displayID, request: request)
        stateLock.withLock { _info = info }
        reapplyArrangement()
        notifyChanged(info)
        return info.displayID
    }

    /// applySettings on the live display. The strong reference ends with this function.
    private func applyInPlace(_ request: VirtualDisplayRequest) -> Bool {
        guard let display = stateLock.withLock({ self.display }) else { return false }
        return Self.apply(request, to: display)
    }

    private func remove(timeout: TimeInterval) -> Bool {
        guard let removed = take() else { return true }
        let gone = Self.waitUntil(timeout: timeout) { !DisplayList.activeIDs().contains(removed) }
        if gone {
            Self.log.info("destroyed virtual display \(removed)")
        } else {
            Self.log.error("virtual display \(removed) still listed \(timeout)s after release")
        }
        notifyRemoved(removed)
        return gone
    }

    /// Takes the private object out of the state and releases it outside the lock (releasing it
    /// is what removes the display; CoreGraphics sends the removal synchronously).
    private func take() -> CGDirectDisplayID? {
        let (released, id) = stateLock.withLock { () -> (CGVirtualDisplay?, CGDirectDisplayID?) in
            let taken = (display, _info?.displayID ?? display?.displayID)
            display = nil
            _info = nil
            return taken
        }
        _ = released // last reference, dropped here outside the lock: this removes the display
        return id
    }

    private func reapplyArrangement() {
        let (arrangement, id) = stateLock.withLock { (_arrangement, _info?.displayID) }
        guard let arrangement, let id else { return }
        do {
            _ = try Self.applyArrangement(arrangement, to: id)
        } catch {
            Self.log.error("re-applying arrangement failed: \(error.localizedDescription)")
        }
    }

    private func notifyChanged(_ info: VirtualDisplayInfo) {
        DispatchQueue.main.async { self.resolutionChanged?(info) }
    }

    private func notifyRemoved(_ id: CGDirectDisplayID) {
        DispatchQueue.main.async { self.displayRemoved?(id) }
    }

    /// The window server ended the display on its own (e.g. WindowServer restart).
    private func handleTermination(of id: CGDirectDisplayID?) {
        let current = stateLock.withLock { _info?.displayID ?? display?.displayID }
        guard let current, id == nil || id == current else { return }
        Self.log.error("window server terminated virtual display \(current)")
        destroyNow()
    }

    // MARK: - Private API

    private static let requiredPrivateAPI: [(className: String, selectors: [String])] = [
        ("CGVirtualDisplayDescriptor", ["init", "setDispatchQueue:", "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:",
                                        "setSizeInMillimeters:", "setVendorID:", "setProductID:", "setSerialNum:",
                                        "setTerminationHandler:"]),
        ("CGVirtualDisplaySettings", ["init", "setModes:", "setHiDPI:"]),
        ("CGVirtualDisplayMode", ["initWithWidth:height:refreshRate:"]),
        ("CGVirtualDisplay", ["initWithDescriptor:", "applySettings:", "displayID"]),
    ]

    /// Throws `.privateAPIUnavailable` naming the first missing class or selector. The classes are
    /// weak-imported, so on a macOS without them the app still launches and Mirror keeps working.
    static func checkPrivateAPI() throws {
        for (className, selectors) in requiredPrivateAPI {
            guard let cls = NSClassFromString(className) else {
                throw DisplayError.privateAPIUnavailable("class \(className) not found")
            }
            for name in selectors where class_getInstanceMethod(cls, NSSelectorFromString(name)) == nil {
                throw DisplayError.privateAPIUnavailable("-[\(className) \(name)] not found")
            }
        }
    }

    private func makeDisplay(for request: VirtualDisplayRequest) throws -> CGVirtualDisplay {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(displayQueue)
        descriptor.name = Self.displayName
        descriptor.maxPixelsWide = UInt32(VirtualDisplayRequest.maxPixelWidth)
        descriptor.maxPixelsHigh = UInt32(VirtualDisplayRequest.maxPixelHeight)
        descriptor.sizeInMillimeters = request.physicalSizeMillimeters
        descriptor.vendorID = DualDeskDisplayIdentity.vendorID
        descriptor.productID = DualDeskDisplayIdentity.productID
        descriptor.serialNum = DualDeskDisplayIdentity.serialNumber
        descriptor.terminationHandler = { [weak self] _, terminated in
            self?.handleTermination(of: terminated?.displayID)
        }
        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            throw DisplayError.creationFailed("-[CGVirtualDisplay initWithDescriptor:] returned nil")
        }
        guard display.displayID != kCGNullDirectDisplay else {
            throw DisplayError.creationFailed("-[CGVirtualDisplay initWithDescriptor:] gave display ID 0")
        }
        guard Self.apply(request, to: display) else {
            throw DisplayError.applySettingsFailed(request)
        }
        return display
    }

    private static func apply(_ request: VirtualDisplayRequest, to display: CGVirtualDisplay) -> Bool {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = request.hiDPI ? 1 : 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(request.width), height: UInt32(request.height),
                                               refreshRate: request.refreshRate)]
        return display.apply(settings)
    }

    // MARK: - Public CoreGraphics configuration

    private static func applyArrangement(_ arrangement: DisplayArrangement, to id: CGDirectDisplayID) throws -> ArrangeResult {
        let anchor = CGDisplayBounds(anchorDisplay(excluding: id))
        let bounds = CGDisplayBounds(id)
        let target = DisplayLayout.origin(for: arrangement, anchor: anchor, size: bounds.size)
        if bounds.origin == target {
            return ArrangeResult(origin: target, expected: target, didReconfigure: false)
        }
        try configure("CGConfigureDisplayOrigin") { config in
            CGConfigureDisplayOrigin(config, id, Int32(target.x), Int32(target.y))
        }
        _ = waitUntil(timeout: 2) { CGDisplayBounds(id).origin == target }
        let actual = CGDisplayBounds(id).origin
        if actual != target {
            log.error("asked for origin \(target.debugDescription), macOS placed display at \(actual.debugDescription)")
        }
        return ArrangeResult(origin: actual, expected: target, didReconfigure: true)
    }

    /// The display the virtual one is arranged against: the main display, unless the user made
    /// the virtual display main, then the first other display.
    private static func anchorDisplay(excluding id: CGDirectDisplayID) -> CGDirectDisplayID {
        let main = CGMainDisplayID()
        if main != id { return main }
        return DisplayList.activeIDs().first(where: { $0 != id }) ?? main
    }

    /// Makes sure the current mode is exactly the requested one (macOS adds its own extra modes
    /// for the display); switches to it with CGConfigureDisplayWithDisplayMode if not.
    private static func selectMode(_ request: VirtualDisplayRequest, on id: CGDirectDisplayID) throws {
        func isCurrent() -> Bool {
            guard let mode = CGDisplayCopyDisplayMode(id) else { return false }
            return matches(mode, request)
        }
        // macOS usually switches to the one mode it was given by itself; with HiDPI it often stays
        // on the 1x duplicate of it. Give it a moment, then switch explicitly as soon as the mode
        // is offered. (Waiting the whole timeout first made every HiDPI change take over 3 s.)
        if waitUntil(timeout: 0.25, isCurrent) { return }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var offered: CGDisplayMode?
        _ = waitUntil(timeout: 2.75) {
            if isCurrent() { return true }
            offered = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])?.first { matches($0, request) }
            return offered != nil
        }
        if isCurrent() { return }
        guard let mode = offered else {
            let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
            func text(_ m: CGDisplayMode?) -> String {
                guard let m else { return "none" }
                return "\(m.width)x\(m.height)pt/\(m.pixelWidth)x\(m.pixelHeight)px@\(m.refreshRate)"
            }
            let offered = "current \(text(CGDisplayCopyDisplayMode(id))); offered \(modes.map { text($0) }.joined(separator: " ")); "
                + "an empty list means this process gets no display updates (is an NSApplication event loop running?)"
            throw DisplayError.modeUnavailable(request, offered: offered)
        }
        try configure("CGConfigureDisplayWithDisplayMode") { config in
            CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        }
        guard waitUntil(timeout: 2, isCurrent) else { throw DisplayError.timedOut("mode switch on display \(id)") }
    }

    private static func matches(_ mode: CGDisplayMode, _ request: VirtualDisplayRequest) -> Bool {
        request.matches(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                        pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate)
    }

    /// One display-configuration transaction, scoped to this login session (nothing is written to
    /// the user's permanent display preferences).
    private static func configure(_ step: String, _ body: (CGDisplayConfigRef) -> CGError) throws {
        var config: CGDisplayConfigRef?
        var err = CGBeginDisplayConfiguration(&config)
        guard err == .success, let config else {
            throw DisplayError.configurationFailed(step: "CGBeginDisplayConfiguration", cgError: err.rawValue)
        }
        err = body(config)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            throw DisplayError.configurationFailed(step: step, cgError: err.rawValue)
        }
        err = CGCompleteDisplayConfiguration(config, .forSession)
        guard err == .success else {
            throw DisplayError.configurationFailed(step: "CGCompleteDisplayConfiguration", cgError: err.rawValue)
        }
    }

    private static func waitUntil(timeout: TimeInterval, poll: TimeInterval = 0.02, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: poll)
        }
        return true
    }

    // MARK: - Cleanup on exit (F12)

    private static let registryLock = NSLock()
    private static let registry = NSHashTable<DisplayManager>.weakObjects()
    private static var cleanupInstalled = false
    private static var signalSources: [DispatchSourceSignal] = []
    private static var terminationObserver: NSObjectProtocol?
    private static let signalQueue = DispatchQueue(label: "com.sxm.dualdesk.display-signals")

    private static func register(_ manager: DisplayManager) {
        registryLock.withLock { registry.add(manager) }
    }

    /// Removes every DualDesk virtual display owned by this process, immediately, from any thread.
    static func destroyAll() {
        let managers = registryLock.withLock { registry.allObjects }
        for manager in managers { manager.destroyNow() }
    }

    /// Installs remove-on-exit hooks: app termination, exit() / return from main, SIGINT, SIGTERM
    /// and SIGHUP. Called automatically on the first create; safe to call again. A crash or
    /// SIGKILL cannot run code, but the window server removes the display when the process dies.
    static func installTerminationCleanup() {
        installTerminationCleanup(exitOnSignal: true)
    }

    /// `exitOnSignal: false` is for a host that handles SIGINT/SIGTERM/SIGHUP itself (the headless
    /// `--stream-test --extend` harness stops sharing and exits 0): the virtual display is still
    /// removed the moment the signal arrives, but the process is not killed. The first call wins.
    static func installTerminationCleanup(exitOnSignal: Bool) {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard !cleanupInstalled else { return }
        cleanupInstalled = true

        atexit { DisplayManager.destroyAll() }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in DisplayManager.destroyAll() }

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler {
                log.info("signal \(sig): removing virtual display before exiting")
                DisplayManager.destroyAll()
                guard exitOnSignal else { return }
                // Re-deliver with the default action so the exit status still says "killed by sig".
                // Process-directed: this dispatch thread blocks signals, so raise() would not land.
                signal(sig, SIG_DFL)
                kill(getpid(), sig)
                usleep(500_000)
                _exit(128 + sig)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
