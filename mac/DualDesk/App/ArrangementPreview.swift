import CoreGraphics

/// Geometry for the small arrangement schematic (F7): the main display and the virtual display,
/// placed with the same math DisplayManager uses, scaled to fit a box (pure, unit tested).
enum ArrangementPreview {
    struct Layout: Equatable {
        var anchor: CGRect
        var display: CGRect
    }

    static func layout(anchor anchorSize: CGSize, display displaySize: CGSize, arrangement: DisplayArrangement,
                       in box: CGSize, padding: CGFloat = 4) -> Layout {
        guard anchorSize.width > 0, anchorSize.height > 0, displaySize.width > 0, displaySize.height > 0 else {
            return Layout(anchor: .zero, display: .zero)
        }
        let anchor = CGRect(origin: .zero, size: anchorSize)
        let origin = DisplayLayout.origin(for: arrangement, anchor: anchor, size: displaySize)
        let display = CGRect(origin: origin, size: displaySize)
        let union = anchor.union(display)
        let availW = max(1, box.width - 2 * padding), availH = max(1, box.height - 2 * padding)
        let scale = min(availW / union.width, availH / union.height)
        let offsetX = (box.width - union.width * scale) / 2
        let offsetY = (box.height - union.height * scale) / 2
        func map(_ r: CGRect) -> CGRect {
            CGRect(x: offsetX + (r.minX - union.minX) * scale, y: offsetY + (r.minY - union.minY) * scale,
                   width: r.width * scale, height: r.height * scale)
        }
        return Layout(anchor: map(anchor), display: map(display))
    }
}
