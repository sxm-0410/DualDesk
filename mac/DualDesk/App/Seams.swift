import AppKit
import Combine
import CoreGraphics
import Foundation
import ServiceManagement

// Protocol seams so AppModel's state machine can be unit tested with fakes. The live
// implementations only forward to StreamEngine / PairingClient / DisplayManager / SMAppService.

/// The part of StreamEngine (and its PairingClient) that AppModel drives and observes.
@MainActor
protocol StreamControlling: AnyObject {
    var hasScreenRecordingPermission: Bool { get }
    var statePublisher: AnyPublisher<StreamState, Never> { get }
    var viewerPublisher: AnyPublisher<ViewerInfo?, Never> { get }
    var statsPublisher: AnyPublisher<StreamStats?, Never> { get }
    var captureErrorPublisher: AnyPublisher<String?, Never> { get }
    var pairingStatePublisher: AnyPublisher<PairingClient.State, Never> { get }
    var codePublisher: AnyPublisher<String?, Never> { get }

    func start(source: StreamSource)
    func retarget(_ displayID: CGDirectDisplayID)
    /// Restarts capture of the current source in place (same display ID, new mode).
    func restartCapture()
    func setBitrate(mbps: Double)
    func setFrameRate(_ fps: Int)
    /// Frame rate, bitrate and congestion behaviour of `preset` at once, live.
    func setPreset(_ preset: QualityPreset)
    func stop()
    @discardableResult func requestPermission() -> Bool
}

extension StreamEngine: StreamControlling {
    var statePublisher: AnyPublisher<StreamState, Never> { $state.eraseToAnyPublisher() }
    var viewerPublisher: AnyPublisher<ViewerInfo?, Never> { $viewer.eraseToAnyPublisher() }
    var statsPublisher: AnyPublisher<StreamStats?, Never> { $stats.eraseToAnyPublisher() }
    var captureErrorPublisher: AnyPublisher<String?, Never> { $captureError.eraseToAnyPublisher() }
    var pairingStatePublisher: AnyPublisher<PairingClient.State, Never> { pairing.$state.eraseToAnyPublisher() }
    var codePublisher: AnyPublisher<String?, Never> { pairing.$code.eraseToAnyPublisher() }
}

/// The part of DisplayManager that AppModel drives.
@MainActor
protocol VirtualDisplayControlling: AnyObject {
    /// Called on main after the display is removed (by DualDesk or by the window server).
    var onRemoved: ((CGDirectDisplayID) -> Void)? { get set }
    func create(_ request: VirtualDisplayRequest) async throws -> CGDirectDisplayID
    func changeResolution(_ request: VirtualDisplayRequest) async throws -> CGDirectDisplayID
    func arrange(_ arrangement: DisplayArrangement) async throws
    func destroy() async
    /// Synchronous removal for app termination.
    func destroyNow()
    func mirrorSource() -> CGDirectDisplayID
    /// Size in points of the display the virtual one is arranged against (for the preview).
    func anchorDisplaySize() -> CGSize
}

/// Forwards to DisplayManager.shared.
@MainActor
final class LiveVirtualDisplay: VirtualDisplayControlling {
    private let manager: DisplayManager
    var onRemoved: ((CGDirectDisplayID) -> Void)? {
        didSet { manager.displayRemoved = onRemoved }
    }

    init(manager: DisplayManager = .shared) {
        self.manager = manager
    }

    func create(_ r: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        try await manager.createExtendedDisplay(width: r.width, height: r.height, hiDPI: r.hiDPI, refreshRate: r.refreshRate)
    }

    func changeResolution(_ r: VirtualDisplayRequest) async throws -> CGDirectDisplayID {
        try await manager.changeResolution(width: r.width, height: r.height, hiDPI: r.hiDPI, refreshRate: r.refreshRate)
    }

    func arrange(_ arrangement: DisplayArrangement) async throws {
        _ = try await manager.arrange(arrangement.placement, alignment: arrangement.alignment)
    }

    func destroy() async {
        _ = await manager.destroy()
    }

    func destroyNow() {
        manager.destroyNow()
    }

    func mirrorSource() -> CGDirectDisplayID {
        manager.mirrorSource()
    }

    func anchorDisplaySize() -> CGSize {
        let virtualID = manager.displayID
        let main = CGMainDisplayID()
        let anchor = main != virtualID ? main : (DisplayList.activeIDs().first { $0 != virtualID } ?? main)
        return CGDisplayBounds(anchor).size
    }
}

/// System Settings deep links. Screen Recording status itself comes from the engine (never prompts).
enum SystemSettingsLink {
    static let screenRecording = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let loginItems = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

    static func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}

/// "Start at login" (F14) via SMAppService.mainApp.
@MainActor
protocol LoginItemControlling: AnyObject {
    var isEnabled: Bool { get }
    /// Human-readable status when it is not simply on or off (e.g. needs approval).
    var statusNote: String? { get }
    func setEnabled(_ enabled: Bool) throws
}

/// Never enabled and never changed: headless runs (`--stream-test --extend`) leave the user's
/// login items alone.
@MainActor
final class DisabledLoginItem: LoginItemControlling {
    var isEnabled: Bool { false }
    var statusNote: String? { nil }
    func setEnabled(_ enabled: Bool) throws {}
}

@MainActor
final class LiveLoginItem: LoginItemControlling {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    var statusNote: String? {
        switch SMAppService.mainApp.status {
        case .requiresApproval: return "Waiting for approval in System Settings > General > Login Items."
        case .notFound, .enabled, .notRegistered: return nil
        @unknown default: return nil
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
