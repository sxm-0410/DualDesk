// DisplayProbe: proves DisplayManager on a real Mac. It briefly adds a virtual display,
// moves it around the main display, resizes it and removes it again (a few seconds).
//
//   DisplayProbe            full run (exit 0 = every check passed)
//   DisplayProbe --list     print the active displays only (changes nothing)
//   DisplayProbe --hold N   create a 1920x1080 display and keep it N seconds (1-10), to test
//                           removal on SIGINT/SIGTERM/SIGKILL sent from another shell
//
// Like the app, it runs an NSApplication event loop on the main thread (no Dock icon):
// CoreGraphics only refreshes a process's view of the displays while that loop runs.
// Safety: the display is always removed before exit (defer, atexit, signal handlers and a
// 25 s watchdog), and macOS also removes it if this process dies.

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)

let manager = DisplayManager.shared
var failures: [String] = []

func say(_ line: String) { print(line) }

func check(_ ok: Bool, _ what: String) {
    say("  \(ok ? "OK  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

@discardableResult
func printDisplays(_ title: String) -> [DisplaySnapshot] {
    let displays = DisplayManager.activeDisplays()
    say("\(title): CGGetActiveDisplayList -> \(displays.count) display(s), online \(DisplayList.onlineIDs().count)")
    for d in displays { say("    \(d)") }
    return displays
}

func point(_ p: CGPoint) -> String { "(\(Int(p.x)),\(Int(p.y)))" }

func expectedOrigin(_ p: DisplayPlacement, _ a: DisplayAlignment, _ id: CGDirectDisplayID) -> CGPoint {
    DisplayLayout.origin(for: .init(placement: p, alignment: a), anchor: CGDisplayBounds(CGMainDisplayID()),
                         size: CGDisplayBounds(id).size)
}

func checkScreenCaptureKit(_ id: CGDirectDisplayID) async {
    guard CGPreflightScreenCaptureAccess() else {
        say("ScreenCaptureKit: UNTESTED (no Screen Recording permission; not requesting it to avoid a system prompt)")
        return
    }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ids = content.displays.map(\.displayID)
        say("ScreenCaptureKit: SCShareableContent.displays = \(ids)")
        check(ids.contains(id), "virtual display \(id) is listed in SCShareableContent")
    } catch {
        say("ScreenCaptureKit: SCShareableContent error: \(error.localizedDescription)")
    }
}

func fullRun() async {
    let before = printDisplays("BEFORE")
    let original = Set(before.map(\.id))
    say("mirrorSource() = \(manager.mirrorSource()) (the built-in display Mirror mode captures)")

    do {
        try DisplayManager.checkPrivateAPI()
        say("private API: CGVirtualDisplay, CGVirtualDisplayDescriptor, CGVirtualDisplaySettings, CGVirtualDisplayMode present")

        say("\ncreateExtendedDisplay(width: 1920, height: 1080, hiDPI: false, refreshRate: 60)")
        let start = Date()
        let id = try await manager.createExtendedDisplay(width: 1920, height: 1080, hiDPI: false, refreshRate: 60)
        say(String(format: "  -> display ID %u in %.2f s", id, Date().timeIntervalSince(start)))
        let after = printDisplays("AFTER CREATE")
        let virtual = after.first(where: { $0.id == id })
        check(after.count == before.count + 1, "a second active display appeared")
        check(virtual?.isDualDeskVirtual == true, "it carries DualDesk's vendor/model IDs")
        check(virtual?.bounds.size == CGSize(width: 1920, height: 1080), "it is 1920x1080 points")
        check(virtual.map { $0.pixelWidth == 1920 && $0.pixelHeight == 1080 && Int($0.refreshRate) == 60 } == true,
              "its mode is 1920x1080 pixels @60 Hz")
        check(NSScreen.screens.contains { $0.localizedName == DisplayManager.displayName },
              "AppKit sees an NSScreen named \"\(DisplayManager.displayName)\"")
        check(manager.mirrorSource() != id, "mirrorSource() still returns the physical display")

        say("\narrange(): every placement x alignment, relative to main display \(CGMainDisplayID()) \(CGDisplayBounds(CGMainDisplayID()))")
        for placement in DisplayPlacement.allCases {
            for alignment in DisplayAlignment.allCases {
                let result = try await manager.arrange(placement, alignment: alignment)
                let origin = CGDisplayBounds(id).origin
                let expected = expectedOrigin(placement, alignment, id)
                let label = "\(placement.rawValue)/\(alignment.rawValue)".padding(toLength: 13, withPad: " ", startingAt: 0)
                say("  \(label) CGDisplayBounds origin \(point(origin)), expected \(point(expected))")
                check(origin == expected && result.origin == expected, "\(placement.rawValue)/\(alignment.rawValue) placed as expected")
            }
        }
        let again = try await manager.arrange(.below, alignment: .end)
        check(!again.didReconfigure, "arrange(.below, .end) a second time changes nothing (idempotent)")

        try await manager.arrange(.right, alignment: .center)
        say("\nchangeResolution(1280x720 @30 Hz) in place; arrangement right/center")
        let id720 = try await manager.changeResolution(width: 1280, height: 720, hiDPI: false, refreshRate: 30)
        let d720 = DisplaySnapshot(id: id720)
        say("    \(d720)")
        check(id720 == id, "same display ID after the in-place resize")
        check(d720.bounds.size == CGSize(width: 1280, height: 720) && d720.pixelWidth == 1280 && Int(d720.refreshRate) == 30,
              "now 1280x720 @30 Hz")
        check(d720.bounds.origin == expectedOrigin(.right, .center, id720), "re-centred on the right edge after the resize")

        say("\nchangeResolution(2560x1440 @60 Hz) in place")
        let id1440 = try await manager.changeResolution(width: 2560, height: 1440, hiDPI: false, refreshRate: 60)
        let d1440 = DisplaySnapshot(id: id1440)
        say("    \(d1440)")
        check(d1440.bounds.size == CGSize(width: 2560, height: 1440) && d1440.pixelWidth == 2560 && Int(d1440.refreshRate) == 60,
              "now 2560x1440 @60 Hz")
        check(d1440.bounds.origin == expectedOrigin(.right, .center, id1440), "still right/center")

        say("\nchangeResolution(1920x1080 HiDPI @60 Hz) in place")
        let idHi = try await manager.changeResolution(width: 1920, height: 1080, hiDPI: true, refreshRate: 60)
        let dHi = DisplaySnapshot(id: idHi)
        say("    \(dHi)")
        check(dHi.bounds.size == CGSize(width: 1920, height: 1080) && dHi.pixelWidth == 3840 && dHi.pixelHeight == 2160,
              "HiDPI: 1920x1080 points backed by 3840x2160 pixels")

        await checkScreenCaptureKit(idHi)

        say("\nchangeResolution(1920x1080 @60 Hz, recreate: true)")
        let idNew = try await manager.changeResolution(width: 1920, height: 1080, hiDPI: false, refreshRate: 60, recreate: true)
        let afterRecreate = printDisplays("AFTER RECREATE")
        check(idNew != idHi && !afterRecreate.contains(where: { $0.id == idHi }), "old display \(idHi) is gone (no leak)")
        check(afterRecreate.count == before.count + 1, "exactly one virtual display (new ID \(idNew))")
        check(CGDisplayBounds(idNew).origin == expectedOrigin(.right, .center, idNew), "arrangement re-applied to the new display")

        say("\ndestroy()")
        let gone = await manager.destroy()
        check(gone, "destroy() reports the display gone")
    } catch {
        say("ERROR: \(error.localizedDescription)\n       \(error)")
        failures.append("error: \(error)")
        await manager.destroy()
    }

    let end = printDisplays("AFTER DESTROY")
    check(Set(end.map(\.id)) == original, "only the original display(s) remain")
    let restored = before.allSatisfy { b in end.first(where: { $0.id == b.id })?.bounds == b.bounds }
    check(restored, "original display bounds unchanged (arrangement restored)")
}

func hold(seconds: Double) async {
    let seconds = min(max(seconds, 1), 10)
    do {
        let id = try await manager.createExtendedDisplay(width: 1920, height: 1080, hiDPI: false, refreshRate: 60)
        try await manager.arrange(.right, alignment: .center)
        say("HOLDING virtual display \(id) for \(Int(seconds)) s (pid \(getpid()))")
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        say("hold finished, destroying")
        await manager.destroy()
    } catch {
        say("ERROR: \(error.localizedDescription)")
        failures.append("\(error)")
    }
}

say("DisplayProbe on macOS \(ProcessInfo.processInfo.operatingSystemVersionString), pid \(getpid())")
let args = CommandLine.arguments
if args.contains("--list") {
    printDisplays("ACTIVE")
    exit(0)
}

// Watchdog: never leave a display behind, whatever happens.
DispatchQueue.global().asyncAfter(deadline: .now() + 25) {
    print("WATCHDOG: probe ran too long; removing the virtual display and exiting")
    DisplayManager.destroyAll()
    exit(3)
}

Task.detached {
    defer { manager.destroyNow() }
    if let i = args.firstIndex(of: "--hold") {
        await hold(seconds: args.indices.contains(i + 1) ? Double(args[i + 1]) ?? 5 : 5)
    } else {
        await fullRun()
    }
    say(failures.isEmpty ? "\nRESULT: PASS" : "\nRESULT: FAIL (\(failures.count)): \(failures.joined(separator: "; "))")
    let code: Int32 = failures.isEmpty ? 0 : 1
    DispatchQueue.main.async {
        manager.destroyNow()
        exit(code)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.run()
