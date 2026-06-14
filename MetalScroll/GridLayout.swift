import CoreGraphics

/// The geometry of the grid — the one piece of vocabulary shared by the
/// scroll view (which needs `contentHeight`) and the renderer (which needs
/// the cell size). Cells are always square.
struct GridLayout {
    var itemCount = 19_995 // divisible by every zoom tier (31, 15, 5, 3, 1)
    var columns = 5

    /// The gap between cells: one device pixel, set by the view from its
    /// display scale. A hairline this thin keeps the zoom crossfade clean.
    var spacing: CGFloat = 0.5

    func cellSide(forWidth width: CGFloat) -> CGFloat {
        (width - spacing * CGFloat(columns + 1)) / CGFloat(columns)
    }

    /// Distance between neighbouring cells (one cell plus one gap).
    func pitch(forWidth width: CGFloat) -> CGFloat {
        cellSide(forWidth: width) + spacing
    }

    func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let rows = (itemCount + columns - 1) / columns
        return spacing + CGFloat(rows) * pitch(forWidth: width)
    }

    /// Centre of an item, in content coordinates.
    func itemCenter(_ item: Int, forWidth width: CGFloat) -> CGPoint {
        let pitch = pitch(forWidth: width)
        let half = cellSide(forWidth: width) / 2
        return CGPoint(x: spacing + CGFloat(item % columns) * pitch + half,
                       y: spacing + CGFloat(item / columns) * pitch + half)
    }

    /// The item whose cell contains a point in content coordinates.
    func item(at point: CGPoint, forWidth width: CGFloat) -> Int {
        let pitch = pitch(forWidth: width)
        let column = min(max(Int(point.x / pitch), 0), columns - 1)
        let row = min(max(Int(point.y / pitch), 0), (itemCount - 1) / columns)
        return min(row * columns + column, itemCount - 1)
    }
}
