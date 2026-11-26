import AppKit
import OSLog
import SwiftUI

/// Brings up the one main window from anywhere (launch, Dock click, menu bar, Cmd-,).
///
/// SwiftUI only opens a closed `Window` scene through an `OpenWindowAction`, which exists only
/// inside views. Every shell view that has one registers it here: the main window's content (it
/// is created at launch), the Settings window and the optional menu bar item. The action is kept
/// after its view goes away, so the opener does not depend on the menu bar item being shown.
/// Closing the main window only orders it out (SwiftUI keeps the NSWindow of a `Window` scene),
/// so `show()` normally just fronts it; the action is the route for when SwiftUI has no NSWindow
/// (e.g. not created yet). `show()` un-hides, un-minimizes, moves the window to the current Space
/// and activates the app so the window is in front.
@MainActor
enum MainWindow {
    private static var openAction: OpenWindowAction?

    /// Posted (distributed, same user) to ask a running normal instance to show its main window;
    /// used by a `--stream-test` process that received the user's `open` / reopen request.
    static let showRequest = Notification.Name("com.sxm.dualdesk.showMainWindow")

    static func postShowRequest() {
        DistributedNotificationCenter.default().postNotificationName(
            showRequest, object: nil, userInfo: nil, deliverImmediately: true)
    }

    /// Normal instances call this once at launch.
    static func observeShowRequests() {
        DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { show() }
        }
    }

    #if DEBUG
    /// Debug builds only: closes the main window like the close button, for scripted reopen
    /// checks (`--settings-suite` launches). Never posted by the app itself.
    static let debugCloseRequest = Notification.Name("com.sxm.dualdesk.debug.closeMainWindow")

    static func observeDebugCloseRequests() {
        DistributedNotificationCenter.default().addObserver(
            forName: debugCloseRequest, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { window?.performClose(nil) }
        }
    }
    #endif

    static func register(_ action: OpenWindowAction) {
        openAction = action
    }

    /// True for the main window's NSWindow (SwiftUI gives it the scene id as identifier).
    static func isMain(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue == MainView.windowID
    }

    /// The main NSWindow, if SwiftUI currently has it (visible, minimized or merely ordered out).
    static var window: NSWindow? {
        NSApp.windows.first(where: isMain)
    }

    /// True when the main window is on screen (not minimized, not closed).
    static var isVisible: Bool {
        window.map { $0.isVisible && !$0.isMiniaturized } ?? false
    }

    /// How `show()` can bring up the main window, in the order it tries them.
    enum OpenRoute: Equatable {
        /// The NSWindow exists (visible, minimized or ordered out after a close): front it.
        case frontExistingWindow
        /// A registered SwiftUI `OpenWindowAction` (main window, Settings or menu bar item).
        case openWindowAction
    }

    /// The routes to try, best first; empty when nothing can open the window (pure, unit tested).
    nonisolated static func routes(hasWindow: Bool, hasOpenAction: Bool) -> [OpenRoute] {
        var routes: [OpenRoute] = []
        if hasWindow { routes.append(.frontExistingWindow) }
        if hasOpenAction { routes.append(.openWindowAction) }
        return routes
    }

    /// True when `show()` has some way to bring up the main window.
    static var canOpen: Bool {
        !routes(hasWindow: window != nil, hasOpenAction: openAction != nil).isEmpty
    }

    /// Shows the main window in front of other apps, opening it if it was closed.
    static func show() {
        NSApp.unhide(nil)
        attempt(routes(hasWindow: window != nil, hasOpenAction: openAction != nil)[...])
        activate()
    }

    /// Opens the scene with the registered action only (test seam); false without an action.
    @discardableResult
    static func openWithRegisteredAction() -> Bool {
        guard let openAction else { return false }
        openAction(id: MainView.windowID)
        return true
    }

    /// Tries the first route. openWindow creates the NSWindow on a later run loop turn, so the
    /// window is fronted (or the next route tried) once that turn has run.
    private static func attempt(_ plan: ArraySlice<OpenRoute>) {
        guard let route = plan.first else {
            log.error("No way to open the main window (no window, no registered opener)")
            return
        }
        switch route {
        case .frontExistingWindow:
            if let window { bringToFront(window) }
        case .openWindowAction:
            openWithRegisteredAction()
        }
        DispatchQueue.main.async {
            if let window, route == .openWindowAction || window.isVisible {
                log.debug("Main window shown via \(String(describing: route), privacy: .public)")
                bringToFront(window)
                activate()
            } else {
                attempt(plan.dropFirst())
            }
        }
    }

    private static let log = Logger(subsystem: "com.sxm.dualdesk", category: "window")

    private static func bringToFront(_ window: NSWindow) {
        // Show on the Space the user is looking at, not on the one the window was last on.
        // Not over another app's full-screen Space: macOS switches a regular (Dock) app's
        // activation to a desktop Space; only an accessory app can show a window there.
        window.collectionBehavior.insert(.moveToActiveSpace)
        if window.isMiniaturized { window.deminiaturize(nil) }
        // A saved frame can point at a display that is gone (e.g. the Extend virtual display).
        if window.screen == nil { window.center() }
        fitToScreen(window)
        window.makeKeyAndOrderFront(nil)
    }

    /// Never taller or wider than the screen's usable area (a restored frame can be from a larger
    /// display); the form scrolls instead.
    static func fitToScreen(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let fitted = fittedFrame(window.frame, in: visible)
        if fitted != window.frame { window.setFrame(fitted, display: true) }
    }

    /// `frame` shrunk to fit `visible` and moved inside it (pure, unit tested).
    nonisolated static func fittedFrame(_ frame: CGRect, in visible: CGRect) -> CGRect {
        var f = frame
        f.size.width = min(f.width, visible.width)
        f.size.height = min(f.height, visible.height)
        f.origin.x = min(max(f.minX, visible.minX), visible.maxX - f.width)
        f.origin.y = min(max(f.minY, visible.minY), visible.maxY - f.height)
        return f
    }

    private static func activate() {
        // Launched apps are not always activated (macOS 14 cooperative activation): ask explicitly.
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Registers the surrounding view's `openWindow` action with `MainWindow`.
private struct RegistersMainWindowOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onAppear { MainWindow.register(openWindow) }
            .task { MainWindow.register(openWindow) }
    }
}

extension View {
    func registersMainWindowOpener() -> some View {
        modifier(RegistersMainWindowOpener())
    }
}
