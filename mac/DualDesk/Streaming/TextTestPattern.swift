import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// Deterministic, text-heavy, grayscale test pattern for measuring picture quality end to end
/// (viewer-test/tests/quality.spec.ts). Selected with `--pattern text` in the headless harness.
///
/// Layout for a W x H frame (all rows and columns in pixels, top-left origin):
/// - Rows 0..<32, the strip: a 16-bit frame-index barcode (two guard blocks, then MSB first) and
///   16 flat calibration patches (luma 16...235). The viewer reads the frame index from the
///   barcode and maps luma to display values through the patches. Not part of any metric.
/// - Left half below the strip: a static document (black text in three sizes on white, a
///   low-contrast paragraph, a table of 1-px rules).
/// - Right half, upper 60%: a code editor (light-on-dark monospaced text) scrolling up by
///   `scrollSpeed` rows per frame.
/// - Right half, lower 40%: "churn", the same code text jumping `churnStep` rows per frame, so its
///   content changes completely every frame (keeps the encoder busy, like a fast log).
///
/// Everything is luma only (chroma is a flat 128), so the comparison does not depend on the
/// receiver's YCbCr matrix. Every frame is composed from two pre-rendered planes (`staticPlane`,
/// `stripPlane`) plus the barcode; `compose` is the only place that defines a frame, and the test
/// rebuilds the same frames from the planes written by `dump(to:)`. `checksum(frame:)` (FNV-1a of
/// the luma plane) lets the test prove its rebuild is bit-exact before it measures anything.
final class TextTestPattern: @unchecked Sendable {
    struct Layout: Codable, Equatable, Sendable {
        var width: Int
        var height: Int
        var stripHeight: Int
        var barcodeX: Int
        var barcodeY: Int
        var blockSize: Int
        var barcodeBits: Int
        var patchX: Int
        var patchLevels: [Int]
        /// Left edge of the right-hand (scroll + churn) column; it spans `stripWidth` columns.
        var rightX: Int
        var stripWidth: Int
        /// Rows in the periodic strip plane.
        var stripPeriod: Int
        var scrollTop: Int
        var scrollBottom: Int
        var churnBottom: Int
        var scrollSpeed: Int
        var churnStep: Int
        /// Columns 0..<documentRight of rows stripHeight..<height hold the static document.
        var documentRight: Int
    }

    let layout: Layout
    /// Video-range luma (16...235) of the parts that never change, W x H.
    let staticPlane: [UInt8]
    /// Video-range luma of the code text, `stripWidth` x `stripPeriod`, periodic vertically.
    let stripPlane: [UInt8]

    static let white: UInt8 = 235
    static let black: UInt8 = 16

    private static let cacheLock = NSLock()
    private static var cache: [String: TextTestPattern] = [:]

    /// One renderer per size, shared by the harness (which dumps it) and the capturer (which streams it).
    static func shared(width: Int, height: Int) -> TextTestPattern {
        let key = "\(width)x\(height)"
        return cacheLock.withLock {
            if let p = cache[key] { return p }
            let p = TextTestPattern(width: width, height: height)
            cache[key] = p
            return p
        }
    }

    init(width: Int, height: Int) {
        let w = max(64, width), h = max(64, height)
        let stripHeight = 32
        let mainHeight = h - stripHeight
        let rightX = (w / 2) & ~1
        let scrollRows = (mainHeight * 3 / 5) & ~1
        let block = 24
        let patchCount = 16
        let levels = (0..<patchCount).map { 16 + ($0 * 219 + 7) / 15 }
        layout = Layout(
            width: w, height: h, stripHeight: stripHeight,
            barcodeX: 8, barcodeY: 4, blockSize: block, barcodeBits: 16,
            patchX: 8 + 18 * block + 16, patchLevels: levels,
            rightX: rightX, stripWidth: w - rightX, stripPeriod: 2048,
            scrollTop: stripHeight, scrollBottom: stripHeight + scrollRows, churnBottom: h,
            scrollSpeed: 2, churnStep: 977, documentRight: rightX)
        staticPlane = Self.renderStatic(layout)
        stripPlane = Self.renderStrip(layout)
    }

    // MARK: Frames

    func scrollOffset(frame: UInt64) -> Int { Int((frame &* UInt64(layout.scrollSpeed)) % UInt64(layout.stripPeriod)) }
    func churnOffset(frame: UInt64) -> Int { Int((frame &* UInt64(layout.churnStep)) % UInt64(layout.stripPeriod)) }

    /// Writes frame `frame`'s luma into `y` (rows `stride` bytes apart).
    func compose(frame: UInt64, into y: UnsafeMutablePointer<UInt8>, stride: Int) {
        let L = layout
        let scroll = scrollOffset(frame: frame), churn = churnOffset(frame: frame)
        staticPlane.withUnsafeBufferPointer { st in
            stripPlane.withUnsafeBufferPointer { sp in
                for row in 0..<L.height {
                    let dst = y + row * stride
                    dst.update(from: st.baseAddress! + row * L.width, count: L.width)
                    guard row >= L.scrollTop else { continue }
                    let src: Int
                    if row < L.scrollBottom {
                        src = (row - L.scrollTop + scroll) % L.stripPeriod
                    } else {
                        src = (row - L.scrollBottom + churn) % L.stripPeriod
                    }
                    (dst + L.rightX).update(from: sp.baseAddress! + src * L.stripWidth, count: L.stripWidth)
                }
            }
        }
        // Barcode: white guard, black guard, then the 16 frame-index bits MSB first.
        let value = UInt16(truncatingIfNeeded: frame)
        for k in 0..<(L.barcodeBits + 2) {
            let on: Bool
            switch k {
            case 0: on = true
            case 1: on = false
            default: on = (value >> UInt16(L.barcodeBits - 1 - (k - 2))) & 1 == 1
            }
            let x0 = L.barcodeX + k * L.blockSize
            guard x0 + L.blockSize <= L.width else { break }
            for row in L.barcodeY..<min(L.height, L.barcodeY + L.blockSize) {
                memset(y + row * stride + x0, Int32(on ? Self.white : Self.black), L.blockSize)
            }
        }
    }

    /// Fills an NV12 (`420v`) buffer of exactly this pattern's size.
    func draw(into pb: CVPixelBuffer, frame: UInt64) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard CVPixelBufferGetWidthOfPlane(pb, 0) == layout.width, CVPixelBufferGetHeightOfPlane(pb, 0) == layout.height,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        compose(frame: frame, into: yBase, stride: CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cHeight = CVPixelBufferGetHeightOfPlane(pb, 1)
        memset(cBase, 128, cStride * cHeight)
    }

    /// FNV-1a (32-bit) of frame `frame`'s luma plane, W*H bytes row by row. The test computes the
    /// same over its rebuilt frame.
    func checksum(frame: UInt64) -> UInt32 {
        var plane = [UInt8](repeating: 0, count: layout.width * layout.height)
        plane.withUnsafeMutableBufferPointer { compose(frame: frame, into: $0.baseAddress!, stride: layout.width) }
        return Self.fnv1a(plane)
    }

    static func fnv1a(_ bytes: [UInt8]) -> UInt32 {
        var h: UInt32 = 0x811C_9DC5
        for b in bytes { h = (h ^ UInt32(b)) &* 0x0100_0193 }
        return h
    }

    /// Writes `layout.json`, `static.y` (W x H) and `strip.y` (stripWidth x stripPeriod) into `dir`.
    func dump(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(layout).write(to: dir.appendingPathComponent("layout.json"))
        try Data(staticPlane).write(to: dir.appendingPathComponent("static.y"))
        try Data(stripPlane).write(to: dir.appendingPathComponent("strip.y"))
    }

    // MARK: Rendering (once per size)

    /// Full-range gray (0...255) to video-range luma (16...235).
    static func videoRange(_ g: UInt8) -> UInt8 { UInt8(16 + (Int(g) * 219 + 127) / 255) }

    /// A gray bitmap context whose row 0 in memory is the TOP row; `draw` uses top-left coordinates.
    private final class Canvas {
        let width: Int, height: Int
        let context: CGContext
        init(width: Int, height: Int, fill: UInt8) {
            self.width = width
            self.height = height
            context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
            context.setAllowsFontSubpixelPositioning(false)
            context.setShouldSubpixelPositionFonts(false)
            context.setAllowsFontSubpixelQuantization(true)
            context.setShouldSubpixelQuantizeFonts(true)
            rect(x: 0, y: 0, w: width, h: height, gray: fill)
        }
        func rect(x: Int, y: Int, w: Int, h: Int, gray: UInt8) {
            context.setFillColor(gray: CGFloat(gray) / 255, alpha: 1)
            context.fill(CGRect(x: x, y: height - y - h, width: w, height: h))
        }
        /// Draws `text` with its baseline `baseline` rows from the top; returns its advance width.
        @discardableResult
        func text(_ text: String, x: Int, baseline: Int, font: CTFont, gray: UInt8) -> Int {
            let line = Self.line(text, font: font, gray: gray)
            context.textPosition = CGPoint(x: x, y: height - baseline)
            CTLineDraw(line, context)
            return Int(CTLineGetTypographicBounds(line, nil, nil, nil).rounded(.up))
        }
        static func line(_ text: String, font: CTFont, gray: UInt8) -> CTLine {
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: CGFloat(gray) / 255, alpha: 1),
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        }
        static func width(_ text: String, font: CTFont) -> Int {
            Int(CTLineGetTypographicBounds(line(text, font: font, gray: 0), nil, nil, nil).rounded(.up))
        }
        func lumaRows() -> [UInt8] {
            let base = context.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<(width * height)).map { TextTestPattern.videoRange(base[$0]) }
        }
    }

    /// Deterministic text source (xorshift32), so the pattern needs no fixtures and no prose.
    private struct Words {
        var state: UInt32
        init(seed: UInt32) { state = seed | 1 }
        mutating func next() -> UInt32 {
            state ^= state << 13; state ^= state >> 17; state ^= state << 5
            return state
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt32(n)) }
        mutating func word(capitalized: Bool = false) -> String {
            let letters = Array("etaoinshrdlcumwfgypbvkjxqz")
            let len = 1 + below(9)
            var s = ""
            for i in 0..<len {
                let c = letters[min(letters.count - 1, below(letters.count) * below(letters.count) / letters.count)]
                s.append(i == 0 && capitalized ? Character(c.uppercased()) : c)
            }
            if below(14) == 0 { s += String(below(2025)) }
            return s
        }
        /// Words up to `maxWidth` pixels in `font`.
        mutating func sentence(maxWidth: Int, font: CTFont) -> String {
            var line = word(capitalized: true)
            while true {
                var next = word(capitalized: below(9) == 0)
                switch below(12) { case 0: next += ","; case 1: next += "."; case 2: next += ";"; default: break }
                let candidate = line + " " + next
                if Canvas.width(candidate, font: font) > maxWidth { return line }
                line = candidate
            }
        }
        mutating func codeLine(maxChars: Int) -> String {
            let indent = String(repeating: " ", count: 4 * below(4))
            let keywords = ["let", "var", "func", "if", "guard", "return", "for", "case", "while", "struct", "else"]
            var s = indent
            switch below(6) {
            case 0: s += "// " + word() + " " + word() + " " + word() + " " + word()
            case 1: s += keywords[below(keywords.count)] + " " + word() + "_" + word() + " = " + word() + "(" + String(below(4096)) + ", \"" + word() + "\")"
            case 2: s += word() + "." + word() + "(" + word() + ": " + word() + ") { $0." + word() + " }"
            case 3: s += keywords[below(keywords.count)] + " " + word() + " " + ["==", "!=", "<=", ">="][below(4)] + " 0x" + String(next() & 0xFFFF, radix: 16) + " {"
            case 4: s += "}"
            default: s += word() + "[" + String(below(64)) + "] += " + word() + " * " + String(below(100)) + "; " + word() + "()"
            }
            return String(s.prefix(maxChars))
        }
    }

    private static func renderStatic(_ L: Layout) -> [UInt8] {
        let c = Canvas(width: L.width, height: L.height, fill: 255)
        // Strip: mid-gray, calibration patches (the barcode is drawn per frame).
        c.rect(x: 0, y: 0, w: L.width, h: L.stripHeight, gray: 128)
        var luma = c.lumaRows()
        for (i, level) in L.patchLevels.enumerated() {
            let x0 = L.patchX + i * L.blockSize
            guard x0 + L.blockSize <= L.width else { break }
            for row in L.barcodeY..<(L.barcodeY + L.blockSize) {
                for col in x0..<(x0 + L.blockSize) { luma[row * L.width + col] = UInt8(level) }
            }
        }
        // Document: render into its own canvas, then copy below the strip.
        let docW = L.documentRight, docH = L.height - L.stripHeight
        let doc = Canvas(width: docW, height: docH, fill: 255)
        var words = Words(seed: 0xD0C5_EED1)
        let body = CTFontCreateUIFontForLanguage(.system, 13, nil)!
        let heading = CTFontCreateUIFontForLanguage(.emphasizedSystem, 18, nil)!
        let small = CTFontCreateUIFontForLanguage(.system, 10, nil)!
        let margin = 24
        let maxW = max(32, docW - 2 * margin)
        var y = 12
        func line(_ font: CTFont, pitch: Int, gray: UInt8) {
            y += pitch
            guard y + 4 < docH else { return }
            doc.text(words.sentence(maxWidth: maxW, font: font), x: margin, baseline: y, font: font, gray: gray)
        }
        // Body text, a heading, small print, a low-contrast block and a ruled table, repeated.
        var section = 0
        while y + 40 < docH {
            line(heading, pitch: 28, gray: 0)
            for _ in 0..<6 { line(body, pitch: 18, gray: 0) }
            y += 6
            for _ in 0..<3 { line(small, pitch: 13, gray: 70) }
            if section % 2 == 0, y + 70 < docH {
                let top = y + 8
                doc.rect(x: margin - 6, y: top, w: maxW + 12, h: 58, gray: 225)
                y = top
                for _ in 0..<3 { line(body, pitch: 18, gray: 140) }
                y += 10
            } else if y + 90 < docH {
                let top = y + 10, rows = 4, rowH = 18
                let cols = max(2, maxW / 140)
                for r in 0...rows { doc.rect(x: margin, y: top + r * rowH, w: maxW, h: 1, gray: 110) }
                for k in 0...cols { doc.rect(x: margin + k * (maxW - 1) / cols, y: top, w: 1, h: rows * rowH, gray: 110) }
                for r in 0..<rows {
                    for k in 0..<cols {
                        doc.text(words.word() + " " + String(words.below(1000)), x: margin + k * (maxW - 1) / cols + 5,
                                 baseline: top + r * rowH + 13, font: small, gray: 0)
                    }
                }
                y = top + rows * rowH + 4
            }
            section += 1
        }
        let docLuma = doc.lumaRows()
        for row in 0..<docH {
            let dst = (row + L.stripHeight) * L.width
            for col in 0..<docW { luma[dst + col] = docLuma[row * docW + col] }
        }
        return luma
    }

    private static func renderStrip(_ L: Layout) -> [UInt8] {
        let bg: UInt8 = 30
        let c = Canvas(width: L.stripWidth, height: L.stripPeriod, fill: bg)
        let mono = CTFontCreateWithName("Menlo" as CFString, 12, nil)
        let advance = max(1, Canvas.width("0000000000", font: mono) / 10)
        let gutter = Canvas.width("0000 ", font: mono)
        let maxChars = max(4, (L.stripWidth - gutter - 16) / advance)
        var words = Words(seed: 0xC0DE_5EED)
        let pitch = 16
        for i in 0..<(L.stripPeriod / pitch) {
            let baseline = i * pitch + 12
            c.text(String(format: "%4d", i + 1), x: 6, baseline: baseline, font: mono, gray: 110)
            let code = words.codeLine(maxChars: maxChars)
            let gray: UInt8 = code.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? 130 : (i % 7 == 3 ? 180 : 215)
            c.text(code, x: 6 + gutter, baseline: baseline, font: mono, gray: gray)
        }
        return c.lumaRows()
    }
}
