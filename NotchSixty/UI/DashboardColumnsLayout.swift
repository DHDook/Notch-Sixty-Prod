import SwiftUI

/// E38 S56: equal-width columns with every cell the same height. The column count is the first of `choices` whose columns
/// are at least `minColumnWidth` wide, so six items reflow to 3 x 2 and never to 5 + 1. Each subview is placed once,
/// whatever the width, so a tile has one body to redraw (E23 G127).
struct DashboardColumnsLayout: Layout {
    var choices: [Int]
    var minColumnWidth: CGFloat
    var spacing: CGFloat

    func columns(width: CGFloat) -> Int {
        choices.first { CGFloat($0) * minColumnWidth + CGFloat($0 - 1) * spacing <= width } ?? choices.last ?? 1
    }

    private func cell(width: CGFloat, subviews: Subviews) -> (columns: Int, size: CGSize) {
        let count = columns(width: width)
        let columnWidth = max(0, (width - CGFloat(count - 1) * spacing) / CGFloat(count))
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height }.max() ?? 0
        return (count, CGSize(width: columnWidth, height: height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let preferred = choices.first ?? 1
        var width = proposal.width ?? CGFloat(preferred) * minColumnWidth + CGFloat(preferred - 1) * spacing
        if !width.isFinite { width = CGFloat(preferred) * minColumnWidth + CGFloat(preferred - 1) * spacing }
        let grid = cell(width: width, subviews: subviews)
        let rows = (subviews.count + grid.columns - 1) / grid.columns
        return CGSize(width: width, height: CGFloat(rows) * grid.size.height + CGFloat(max(0, rows - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = cell(width: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(index % grid.columns) * (grid.size.width + spacing),
                    y: bounds.minY + CGFloat(index / grid.columns) * (grid.size.height + spacing)),
                proposal: ProposedViewSize(grid.size))
        }
    }

    /// Hairlines down the middle of the gaps, for a grid of `count` cells drawn over this layout.
    func dividers(count: Int) -> some View {
        Canvas { context, size in
            let columns = columns(width: size.width)
            let rows = (count + columns - 1) / columns
            let columnWidth = (size.width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
            let rowHeight = (size.height - CGFloat(rows - 1) * spacing) / CGFloat(rows)
            var path = Path()
            for column in 1..<max(columns, 1) {
                let x = CGFloat(column) * (columnWidth + spacing) - spacing / 2
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            for row in 1..<max(rows, 1) {
                let y = CGFloat(row) * (rowHeight + spacing) - spacing / 2
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(path, with: .color(Color(nsColor: .separatorColor)), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

/// Test seam (E38 S56): where the parts of a page that are no AppKit control landed, by name. Nil in production.
enum LayoutFrameProbe {
    #if DEBUG
    @MainActor static var frames: [String: CGRect]?
    @MainActor static func record(_ name: String, _ frame: CGRect) { frames?[name] = frame }
    #else
    @MainActor static func record(_ name: String, _ frame: CGRect) {}
    #endif
}

extension View {
    func layoutProbe(_ name: String) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { LayoutFrameProbe.record(name, $0) }
    }
}
