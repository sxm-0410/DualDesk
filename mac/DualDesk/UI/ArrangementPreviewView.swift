import SwiftUI

/// Schematic of the main display and the virtual display (F7).
struct ArrangementPreviewView: View {
    var anchor: CGSize
    var display: CGSize
    var arrangement: DisplayArrangement

    var body: some View {
        GeometryReader { geo in
            let layout = ArrangementPreview.layout(anchor: anchor, display: display, arrangement: arrangement, in: geo.size)
            ZStack(alignment: .topLeading) {
                box(layout.anchor, label: "Mac", fill: Color.gray.opacity(0.3))
                box(layout.display, label: "DualDesk", fill: Color.accentColor.opacity(0.3))
            }
        }
    }

    private func box(_ rect: CGRect, label: String, fill: Color) -> some View {
        Rectangle()
            .fill(fill)
            .overlay(Rectangle().stroke(Color.primary.opacity(0.6), lineWidth: 1))
            .overlay(Text(label).font(.caption2))
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
    }
}
