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
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
