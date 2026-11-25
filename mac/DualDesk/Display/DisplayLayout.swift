import CoreGraphics
import Foundation

// Pure value types and math for the display engine. Nothing in this file talks to
// the window server, so it is safe to unit test.

/// Where the virtual display sits relative to the main display (F7).
enum DisplayPlacement: String, CaseIterable, Codable {
    case left, right, above, below
}

/// How the virtual display lines up along the edge it shares with the main display.
/// Left/right: `start` aligns top edges, `end` aligns bottom edges.
/// Above/below: `start` aligns left edges, `end` aligns right edges.
enum DisplayAlignment: String, CaseIterable, Codable {
    case start, center, end
}

struct DisplayArrangement: Equatable, Codable {
    var placement: DisplayPlacement
    var alignment: DisplayAlignment
}

enum DisplayLayout {
    /// Origin, in the global display space (points, y grows downward, main display at 0,0),
    /// for a display of `size` placed next to `anchor`. Results are whole points because
    /// CGConfigureDisplayOrigin takes integers; centring rounds down.
    static func origin(for arrangement: DisplayArrangement, anchor: CGRect, size: CGSize) -> CGPoint {
        func along(_ start: CGFloat, _ anchorLength: CGFloat, _ length: CGFloat) -> CGFloat {
            switch arrangement.alignment {
            case .start: return start
            case .center: return start + ((anchorLength - length) / 2).rounded(.down)
            case .end: return start + anchorLength - length
            }
        }
        switch arrangement.placement {
        case .right:
            return CGPoint(x: anchor.maxX, y: along(anchor.minY, anchor.height, size.height))
        case .left:
            return CGPoint(x: anchor.minX - size.width, y: along(anchor.minY, anchor.height, size.height))
        case .above:
            return CGPoint(x: along(anchor.minX, anchor.width, size.width), y: anchor.minY - size.height)
        case .below:
            return CGPoint(x: along(anchor.minX, anchor.width, size.width), y: anchor.maxY)
        }
    }
}

/// A requested virtual display mode. `width` x `height` is the desktop size in points
/// (what macOS lays windows out in). With `hiDPI` on, macOS renders it at 2x, so the
/// framebuffer (and anything captured at native size) is `pixelWidth` x `pixelHeight`.
struct VirtualDisplayRequest: Equatable, Codable {
    var width: Int
    var height: Int
    var hiDPI: Bool
    var refreshRate: Double

    static let minWidth = 1280, minHeight = 720
    static let maxWidth = 2560, maxHeight = 1440
    static let refreshRates: [Double] = [30, 60]
    /// Largest framebuffer any supported request needs (2560x1440 at 2x).
    static let maxPixelWidth = maxWidth * 2, maxPixelHeight = maxHeight * 2

    var scale: Int { hiDPI ? 2 : 1 }
    var pixelWidth: Int { width * scale }
    var pixelHeight: Int { height * scale }
    var pointSize: CGSize { CGSize(width: width, height: height) }
    var pixelSize: CGSize { CGSize(width: pixelWidth, height: pixelHeight) }

    /// Physical size reported to macOS: one point = 1/96 inch (a ~23" panel at 1920x1080).
    var physicalSizeMillimeters: CGSize {
        CGSize(width: (Double(width) * 25.4 / 96).rounded(), height: (Double(height) * 25.4 / 96).rounded())
    }

    func validate() throws {
        guard (Self.minWidth...Self.maxWidth).contains(width),
              (Self.minHeight...Self.maxHeight).contains(height) else {
            throw DisplayError.unsupportedSize(width: width, height: height)
        }
        guard Self.refreshRates.contains(where: { abs($0 - refreshRate) < 0.01 }) else {
            throw DisplayError.unsupportedRefreshRate(refreshRate)
        }
    }

    /// True when a CGDisplayMode with these properties is the mode this request asks for.
    func matches(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) -> Bool {
        width == self.width && height == self.height
            && pixelWidth == self.pixelWidth && pixelHeight == self.pixelHeight
            && abs(refreshRate - self.refreshRate) < 0.5
    }
}

enum DisplayError: Error, Equatable, LocalizedError {
    case unsupportedSize(width: Int, height: Int)
    case unsupportedRefreshRate(Double)
    /// The private CGVirtualDisplay class or selector is missing on this macOS.
    case privateAPIUnavailable(String)
    case creationFailed(String)
    case applySettingsFailed(VirtualDisplayRequest)
    /// `offered` describes the current mode and the modes macOS listed, for diagnosis.
    case modeUnavailable(VirtualDisplayRequest, offered: String)
    case timedOut(String)
    case noVirtualDisplay
    case configurationFailed(step: String, cgError: Int32)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSize(w, h):
            return "Unsupported size \(w)x\(h); supported is \(VirtualDisplayRequest.minWidth)x\(VirtualDisplayRequest.minHeight) to \(VirtualDisplayRequest.maxWidth)x\(VirtualDisplayRequest.maxHeight)."
        case let .unsupportedRefreshRate(hz):
            return "Unsupported refresh rate \(hz) Hz; supported are 30 and 60 Hz."
        case let .privateAPIUnavailable(detail):
            return "The virtual display API is not available on this macOS (\(detail))."
        case let .creationFailed(detail):
            return "Could not create the virtual display: \(detail)."
        case let .applySettingsFailed(r):
            return "macOS rejected the display mode \(r.width)x\(r.height) @\(Int(r.refreshRate)) Hz hiDPI=\(r.hiDPI)."
        case let .modeUnavailable(r, offered):
            return "macOS does not offer the mode \(r.width)x\(r.height) @\(Int(r.refreshRate)) Hz hiDPI=\(r.hiDPI) (\(offered))."
        case let .timedOut(what):
            return "Timed out waiting for \(what)."
        case .noVirtualDisplay:
            return "There is no virtual display."
        case let .configurationFailed(step, err):
            return "\(step) failed with CGError \(err)."
        }
    }
}
