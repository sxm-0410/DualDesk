// Test helper for tests/native-extend.spec.ts: covers DualDesk's virtual display, and ONLY that
// display, with a known picture, so the viewer can prove it receives the virtual display's content.
//
//   paint-display [--name "DualDesk Display"] [--animate] [--max-seconds 120]
//
// The picture (fractions of the display, y from the top):
//   0.00-0.40  left half red (230,40,40)      right half green (40,190,70)
//   0.40-0.80  left half blue (40,70,230)     right half yellow (235,215,30)
//   0.80-1.00  dark grey (40,40,40) strip; with --animate a white bar crosses it once a second
//              (Core Animation, so the display changes every refresh and capture runs at 60 fps)
//   a 128x128-pixel grating of 1-pixel black/white columns centred at (0.25, 0.20), in pixels of
//   the display's backing store: it survives only if the stream is 1:1.
// The window is borderless, above everything (also the display's menu bar), ignores the mouse,
// and follows the display when it moves, resizes or is re-created. While the display is gone the
// window is hidden, so it never covers another screen. Prints one line per change:
//   READY id=<CGDirectDisplayID> frame=x,y,WxH scale=<backing scale>
//   GONE
// Exits when stdin closes (the test runner died), on SIGTERM/SIGINT, or after --max-seconds.

import AppKit
import QuartzCore

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
    return args[i + 1]
}
let screenName = value("--name") ?? "DualDesk Display"
let animate = args.contains("--animate")
/// `--probe-window`: instead of the picture, a small ordinary window in the middle of the display.
/// When the display goes away it reports where macOS moved that window, then exits:
///   MOVED bounds=x,y,WxH onScreen=<name>   (bounds: CGWindowList, global display space, y down)
let probeWindow = args.contains("--probe-window")
let maxSeconds = Double(value("--max-seconds") ?? "120") ?? 120

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
}

/// 1-pixel black/white columns, `size` x `size` pixels.
func grating(size: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for x in 0..<size {
        ctx.setFillColor(x % 2 == 0 ? srgb(255, 255, 255) : srgb(0, 0, 0))
        ctx.fill(CGRect(x: x, y: 0, width: 1, height: size))
    }
    return ctx.makeImage()!
}

final class Painter: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var shownFor: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Screen lists can settle a moment after the notification; re-check periodically too.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.screensChanged() }
        screensChanged()
    }

    @objc func screensChanged() {
        guard let screen = NSScreen.screens.first(where: { $0.localizedName == screenName }) else {
            if probeWindow, let window, shownFor != nil {
                reportMove(of: window)
                return
            }
            if let window, window.isVisible {
                window.orderOut(nil)
                shownFor = nil
                print("GONE")
            }
            return
        }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let f = screen.frame
        let key = "id=\(id) frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)) scale=\(screen.backingScaleFactor)"
        if key == shownFor, window?.isVisible == true { return }
        show(on: screen)
        shownFor = key
        print("READY \(key)")
    }

    /// The window server's idea of where our window is, once it is on a remaining screen.
    private func reportMove(of window: NSWindow) {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]])?.first
        let b = (info?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
        let on = NSScreen.screens.first { s in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return CGDisplayBounds(id).contains(CGPoint(x: b.midX, y: b.midY))
        }
        guard let on else { return } // not relocated yet: the 0.25 s timer asks again
        print("MOVED bounds=\(Int(b.minX)),\(Int(b.minY)),\(Int(b.width))x\(Int(b.height)) onScreen=\(on.localizedName)")
        window.orderOut(nil)
        exit(0)
    }

    private func show(on screen: NSScreen) {
        if probeWindow {
            let w = self.window ?? makeWindow()
            self.window = w
            w.level = .normal
            w.collectionBehavior = []
            w.backgroundColor = NSColor(srgbRed: 0.9, green: 0.1, blue: 0.8, alpha: 1)
            let f = screen.frame
            w.setFrame(CGRect(x: f.midX - 120, y: f.midY - 80, width: 240, height: 160), display: true)
            w.orderFrontRegardless()
            return
        }
        let window = self.window ?? makeWindow()
        self.window = window
        window.setFrame(screen.frame, display: false)
        layout(window.contentView!.layer!, size: screen.frame.size, scale: screen.backingScaleFactor)
        window.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.isOpaque = true
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.colorSpace = .sRGB
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.backgroundColor = .black
        let view = NSView()
        view.wantsLayer = true
        w.contentView = view
        return w
    }

    /// Rebuilds the picture for a display of `size` points (in a flipped container: y 0 is the top).
    private func layout(_ host: CALayer, size: CGSize, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.sublayers?.forEach { $0.removeFromSuperlayer() }
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.isGeometryFlipped = true
        root.backgroundColor = srgb(0, 0, 0)
        host.addSublayer(root)
        let W = size.width, H = size.height
        func rect(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ color: CGColor) {
            let l = CALayer()
            l.frame = CGRect(x: (x0 * W).rounded(), y: (y0 * H).rounded(),
                             width: ((x1 - x0) * W).rounded(), height: ((y1 - y0) * H).rounded())
            l.backgroundColor = color
            root.addSublayer(l)
        }
        rect(0, 0, 0.5, 0.4, srgb(230, 40, 40))
        rect(0.5, 0, 1, 0.4, srgb(40, 190, 70))
        rect(0, 0.4, 0.5, 0.8, srgb(40, 70, 230))
        rect(0.5, 0.4, 1, 0.8, srgb(235, 215, 30))
        rect(0, 0.8, 1, 1, srgb(40, 40, 40))

        // The grating: 128 pixels, whatever the backing scale.
        let px = 128
        let g = CALayer()
        g.contents = grating(size: px)
        g.contentsScale = scale
        g.magnificationFilter = .nearest
        g.minificationFilter = .nearest
        let pts = CGFloat(px) / scale
        let cx = (0.25 * W * scale).rounded() / scale, cy = (0.2 * H * scale).rounded() / scale
        g.frame = CGRect(x: cx - pts / 2, y: cy - pts / 2, width: pts, height: pts)
        root.addSublayer(g)

        if animate {
            let bar = CALayer()
            bar.backgroundColor = srgb(255, 255, 255)
            bar.frame = CGRect(x: 0, y: (0.82 * H).rounded(), width: (0.08 * W).rounded(), height: (0.16 * H).rounded())
            root.addSublayer(bar)
            let move = CABasicAnimation(keyPath: "position.x")
            move.fromValue = bar.frame.width / 2
            move.toValue = W - bar.frame.width / 2
            move.duration = 1
            move.repeatCount = .infinity
            move.autoreverses = true
            bar.add(move, forKey: "move")
        }
        CATransaction.commit()
    }
}

// Never outlive the test: stdin EOF, signals, or the time limit end the process (the window goes with it).
Thread.detachNewThread {
    while readLine() != nil {}
    exit(0)
}
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_DFL)
}
DispatchQueue.main.asyncAfter(deadline: .now() + maxSeconds) { exit(0) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let painter = Painter()
app.delegate = painter
app.run()
