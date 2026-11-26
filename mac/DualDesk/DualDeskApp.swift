import SwiftUI

@main
enum DualDeskMain {
    static func main() {
        // Headless end-to-end test mode (see Streaming/StreamTestHarness.swift); never returns.
        if StreamTestHarness.isRequested(CommandLine.arguments) {
            MainActor.assumeIsolated { StreamTestHarness.run(arguments: CommandLine.arguments) }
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
