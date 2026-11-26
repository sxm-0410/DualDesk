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

    func testOpenRoutesPreferTheLiveWindowThenTheRegisteredAction() {
        XCTAssertEqual(MainWindow.routes(hasWindow: true, hasOpenAction: true),
                       [.frontExistingWindow, .openWindowAction])
        XCTAssertEqual(MainWindow.routes(hasWindow: true, hasOpenAction: false), [.frontExistingWindow])
        // Menu bar icon hidden, no NSWindow yet: an action registered by another view.
        XCTAssertEqual(MainWindow.routes(hasWindow: false, hasOpenAction: true), [.openWindowAction])
        XCTAssertEqual(MainWindow.routes(hasWindow: false, hasOpenAction: false), [])
    }

    func testClosedWindowIsKeptAndTheOpenerIsRegisteredWithoutTheMenuBar() async throws {
        let window = try await liveMainWindow()
        XCTAssertTrue(MainWindow.canOpen)
        window.performClose(nil) // the close button
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(MainWindow.isVisible)
        XCTAssertNotNil(MainWindow.window, "SwiftUI keeps the closed Window scene's NSWindow")
        XCTAssertTrue(MainWindow.openWithRegisteredAction(), "the main window's content registered an opener")
        for _ in 0..<30 where !MainWindow.isVisible {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(MainWindow.isVisible, "the registered action reopens the closed window")
        window.performClose(nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        MainWindow.show()
        XCTAssertTrue(MainWindow.isVisible, "show() brings it back after a close")
    }

    func testLastWindowCloseKeepsTheAppRunning() {
        let delegate = (NSApp.delegate as? ShellAppDelegate) ?? ShellAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
    }

    func testFittedFrameShrinksAndMovesIntoTheVisibleArea() {
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 850) // 13" MacBook Air, menu bar + Dock
        let fits = CGRect(x: 100, y: 100, width: 480, height: 640)
        XCTAssertEqual(MainWindow.fittedFrame(fits, in: visible), fits)
        let tall = CGRect(x: 100, y: -200, width: 480, height: 1300)
        XCTAssertEqual(MainWindow.fittedFrame(tall, in: visible), CGRect(x: 100, y: 25, width: 480, height: 850))
        let off = CGRect(x: 1300, y: 600, width: 480, height: 640)
        XCTAssertEqual(MainWindow.fittedFrame(off, in: visible), CGRect(x: 960, y: 235, width: 480, height: 640))
    }

    func testDefaultAndMinimumSizesFitA13InchScreen() {
        XCTAssertLessThanOrEqual(MainView.defaultSize.height, 850)
        XCTAssertLessThanOrEqual(MainView.minSize.height, MainView.defaultSize.height)
        XCTAssertLessThanOrEqual(MainView.minSize.width, MainView.defaultSize.width)
    }

    func testLiveMainWindowIsResizableAndFitsTheScreen() async throws {
        let window = try await liveMainWindow()
        XCTAssertTrue(window.styleMask.contains(.resizable))
        MainWindow.show()
        if let visible = window.screen?.visibleFrame {
            XCTAssertLessThanOrEqual(window.frame.height, visible.height)
        }
    }

    func testMenuBarTitleIsShortAndEmptyWhileStopped() {
        let viewer = ViewerInfo(width: 1920, height: 1080, dpr: 1, name: "Windows")
        XCTAssertNil(MenuBarTitle.text(isRunning: false, stream: .idle, viewer: nil, code: nil))
        XCTAssertNil(MenuBarTitle.text(isRunning: true, stream: .waitingForViewer, viewer: nil, code: nil))
        XCTAssertEqual(MenuBarTitle.text(isRunning: true, stream: .waitingForViewer, viewer: nil, code: "123456"), "123456")
        XCTAssertEqual(MenuBarTitle.text(isRunning: true, stream: .connecting, viewer: viewer, code: "123456"), "Connecting")
        XCTAssertEqual(MenuBarTitle.text(isRunning: true, stream: .streaming(codec: "H264", fps: 60, bitrateMbps: 20),
                                         viewer: viewer, code: "123456"), "Live")
        XCTAssertEqual(MenuBarTitle.text(isRunning: false, stream: .needsScreenRecordingPermission, viewer: nil, code: nil),
                       "Permission")
    }
}
