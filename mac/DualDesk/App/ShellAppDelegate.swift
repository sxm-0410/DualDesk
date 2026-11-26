import AppKit

/// Owns the one AppModel for the app's lifetime; starts sharing on launch and cleans up on quit.
@MainActor
final class ShellAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel.live()

    /// XCTest loads the app as its test host: never start pairing (or touch the network) then.
    static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isTestHost else { return }
        // A `--stream-test` process that receives the user's `open` forwards it here.
        MainWindow.observeShowRequests()
        #if DEBUG
        MainWindow.observeDebugCloseRequests()
        #endif
        model.start()
        // Always show the window on launch, also when state restoration remembered it as closed,
        // and bring it to the front (a launched app is not always activated). Deferred one run
        // loop turn so SwiftUI has created its scenes (and registered the window opener) first.
        DispatchQueue.main.async { MainWindow.show() }
    }

    /// Dock click or `open` of the running app: bring the main window back if it is not showing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !MainWindow.isVisible { MainWindow.show() }
        return false
    }

    /// The window can close while sharing runs; the Dock icon (and the optional menu bar item) keep control (F13).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.prepareForTermination()
    }
}
