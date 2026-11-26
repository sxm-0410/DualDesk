import Foundation

/// The virtual display size DualDesk will use, and why it differs from the viewer if it does (F8).
struct ResolutionPlan: Equatable {
    /// Desktop size in points (what DisplayManager takes). With HiDPI the framebuffer is 2x.
    var width: Int
    var height: Int
    var hiDPI: Bool
    /// Shown in the UI when the size is not the viewer's exact pixel size (portrait, too small, too large).
    var note: String?

    var request: VirtualDisplayRequest {
        VirtualDisplayRequest(width: width, height: height, hiDPI: hiDPI, refreshRate: ResolutionPlanner.refreshRate)
    }
}

enum ResolutionPlanner {
    static let minWidth = VirtualDisplayRequest.minWidth    // 1280
    static let minHeight = VirtualDisplayRequest.minHeight  // 720
    static let maxWidth = VirtualDisplayRequest.maxWidth    // 2560
    static let maxHeight = VirtualDisplayRequest.maxHeight  // 1440
    /// The virtual display always runs at 60 Hz; the stream's 30/60 fps is set on the engine, so a
    /// frame-rate change never touches the display.
    static let refreshRate: Double = 60
    /// Used for "Match viewer screen" before any viewer has connected (e.g. for the preview).
    static let fallback = ResolutionPreset.p1080

    /// The viewer's screen in device pixels: CSS size times dpr, rounded to even numbers.
    static func nativePixels(width: Int, height: Int, dpr: Double) -> (width: Int, height: Int) {
        let scale = dpr.isFinite && dpr > 0 ? dpr : 1
        return (even(Double(max(0, width)) * scale), even(Double(max(0, height)) * scale))
    }

    /// The nearest size DisplayManager accepts (1280x720 ... 2560x1440, even). The aspect ratio is
    /// kept where the range allows: too large shrinks to fit, too small grows to the minimum; what
    /// still falls outside (portrait or very wide screens) is clamped per side.
    static func nearestSupported(width: Int, height: Int) -> (width: Int, height: Int) {
        var w = Double(width), h = Double(height)
        guard w > 0, h > 0 else { return (fallback.width, fallback.height) }
        let down = min(1, Double(maxWidth) / w, Double(maxHeight) / h)
        w *= down; h *= down
        let up = max(1, Double(minWidth) / w, Double(minHeight) / h)
        w *= up; h *= up
        return (min(maxWidth, max(minWidth, even(w))), min(maxHeight, max(minHeight, even(h))))
    }

    /// The display size for the current settings and viewer.
    static func plan(choice: ResolutionChoice, hiDPI: Bool, viewer: ViewerInfo?) -> ResolutionPlan {
        switch choice {
        case .preset(let p):
            return ResolutionPlan(width: p.width, height: p.height, hiDPI: hiDPI, note: nil)
        case .matchViewer:
            guard let viewer else {
                return ResolutionPlan(width: fallback.width, height: fallback.height, hiDPI: hiDPI, note: nil)
            }
            let native = nativePixels(width: viewer.width, height: viewer.height, dpr: viewer.dpr)
            let fit = nearestSupported(width: native.width, height: native.height)
            var note: String?
            if native.width < native.height {
                note = "The viewer is portrait (\(native.width) x \(native.height) pixels). The virtual display "
                    + "supports 1280 x 720 to 2560 x 1440 only, so DualDesk uses \(fit.width) x \(fit.height). "
                    + "Turn the device sideways for a full-screen picture."
            } else if fit.width != native.width || fit.height != native.height {
                note = "The viewer's screen is \(native.width) x \(native.height) pixels. The virtual display "
                    + "supports 1280 x 720 to 2560 x 1440 only, so DualDesk uses \(fit.width) x \(fit.height)."
            }
            return ResolutionPlan(width: fit.width, height: fit.height, hiDPI: hiDPI, note: note)
        }
    }

    /// Nearest even integer (0 for non-positive or non-finite input).
    static func even(_ v: Double) -> Int {
        guard v.isFinite, v > 0 else { return 0 }
        return Int((v / 2).rounded()) * 2
    }
}
