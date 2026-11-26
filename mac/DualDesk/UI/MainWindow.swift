import AppKit
import SwiftUI

/// Brings up the one main window from anywhere (launch, Dock click, menu bar, Cmd-,).
///
/// SwiftUI only opens a closed `Window` scene through an `OpenWindowAction`, which exists only
/// inside views. Every shell view that has one registers it here (the menu bar label is created at
/// launch, so an action is available even while the main window is closed). `show()` then reuses
/// the live window when it exists, opens the scene otherwise, un-hides, un-minimizes, moves the
/// window to the current Space and activates the app so the window is in front.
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

    /// Shows the main window in front of other apps, opening it if it was closed.
    static func show() {
        NSApp.unhide(nil)
        if let window {
            bringToFront(window)
        } else {
            openAction?(id: MainView.windowID)
        }
        activate()
        // openWindow creates the NSWindow on a later run loop turn; front it once it exists.
        DispatchQueue.main.async {
            if let window { bringToFront(window) }
            activate()
        }
    }

    private static func bringToFront(_ window: NSWindow) {
        // Show on the Space the user is looking at, not on the one the window was last on.
        window.collectionBehavior.insert(.moveToActiveSpace)
        if window.isMiniaturized { window.deminiaturize(nil) }
        // A saved frame can point at a display that is gone (e.g. the Extend virtual display).
        if window.screen == nil { window.center() }
        window.makeKeyAndOrderFront(nil)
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
