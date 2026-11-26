import AppKit
import SwiftUI

@main
enum DualDeskMain {
    static func main() {
        // Headless end-to-end test mode (see Streaming/StreamTestHarness.swift); never returns.
        if StreamTestHarness.isRequested(CommandLine.arguments) {
            MainActor.assumeIsolated {
                StreamTestReopenForwarder.install()
                StreamTestHarness.run(arguments: CommandLine.arguments)
            }
        }
        DualDeskApp.main()
    }
}

struct DualDeskApp: App {
    @NSApplicationDelegateAdaptor(ShellAppDelegate.self) private var delegate

    var body: some Scene {
        ShellScenes(model: delegate.model) // App shell: App/ and UI/
    }
}

/// A `--stream-test` process is windowless but is still "the running DualDesk" to LaunchServices,
/// so a plain `open DualDesk.app`, a Finder double-click or a Dock click is delivered to it and
/// nothing appears. LaunchServices keeps choosing the harness even after a normal instance runs.
/// This forwards the reopen request (`open` of the running app sends one) to a normal DualDesk:
/// it asks a running normal instance to show its main window, or starts one (no arguments, so the
/// full app with its window). The harness itself is unchanged (no window, no Dock icon, same
/// stdout); automated tests never send a reopen event.
@MainActor
final class StreamTestReopenForwarder: NSObject {
    private static let shared = StreamTestReopenForwarder()
    private var observer: NSObjectProtocol?

    static func install() {
        // NSApplication installs its own Apple event handlers while launching; replace the
        // reopen one afterwards.
        shared.observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                NSAppleEventManager.shared().setEventHandler(
                    shared, andSelector: #selector(handleReopen(_:withReply:)),
                    forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEReopenApplication))
            }
        }
    }

    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        Self.forward()
    }

    static func forward() {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me && $0.activationPolicy == .regular && !$0.isTerminated }
        if !others.isEmpty {
            MainWindow.postShowRequest()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = []
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
    }
}
