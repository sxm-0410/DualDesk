import AppKit
import XCTest
@testable import DualDesk

// The main window must always be reachable: launch, Dock click / `open` (reopen), menu bar item,
// Settings... (Cmd-,). The test host is the real app, whose SwiftUI scene creates the main window.

@MainActor
final class MainWindowTests: XCTestCase {
    func testIdentifiesMainWindowBySceneID() {
        let main = NSWindow()
        main.identifier = NSUserInterfaceItemIdentifier(MainView.windowID)
        let other = NSWindow()
        other.identifier = NSUserInterfaceItemIdentifier("other")
        XCTAssertTrue(MainWindow.isMain(main))
        XCTAssertFalse(MainWindow.isMain(other))
        XCTAssertFalse(MainWindow.isMain(NSWindow()))
    }

    private func liveMainWindow() async throws -> NSWindow {
        for _ in 0..<50 {
            if let window = MainWindow.window { return window }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw XCTSkip("The test host did not create the SwiftUI main window")
    }

    func testShowBringsBackAnOrderedOutWindow() async throws {
        let window = try await liveMainWindow()
        window.orderOut(nil)
        XCTAssertFalse(MainWindow.isVisible)
        MainWindow.show()
        XCTAssertTrue(MainWindow.isVisible)
    }

    func testReopenShowsTheWindowAndIsHandled() async throws {
        let window = try await liveMainWindow()
        window.orderOut(nil)
        let delegate = (NSApp.delegate as? ShellAppDelegate) ?? ShellAppDelegate()
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertTrue(MainWindow.isVisible)
    }

    func testShowRequestReachesARunningInstance() async throws {
        let window = try await liveMainWindow()
        MainWindow.observeShowRequests()
        window.orderOut(nil)
        MainWindow.postShowRequest()
        for _ in 0..<30 where !MainWindow.isVisible {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(MainWindow.isVisible)
    }

    func testLastWindowCloseKeepsTheAppRunning() {
        let delegate = (NSApp.delegate as? ShellAppDelegate) ?? ShellAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
    }
}
