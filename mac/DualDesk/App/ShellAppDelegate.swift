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
        model.start()
    }

    /// The window can close while sharing runs; the menu bar item keeps control (F13).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.prepareForTermination()
    }
}
