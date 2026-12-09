import AppKit
import Common

struct Rect: Withable, AeroAny {
    var topLeftX: CGFloat
    var topLeftY: CGFloat

    private var _width: CGFloat
    var width: CGFloat {
        get { max(_width, 0) }
        set(newValue) { _width = newValue }
    }

    private var _height: CGFloat
    var height: CGFloat {
        get { max(_height, 0) }
        set(newValue) { _height = newValue }
    }

    init(topLeftX: CGFloat, topLeftY: CGFloat, width: CGFloat, height: CGFloat) {
        self.topLeftX = topLeftX
        self.topLeftY = topLeftY
        self._width = width
        self._height = height
    }
}

extension CGRect {
    func toRect() -> Rect {
        Rect(topLeftX: minX, topLeftY: maxY, width: width, height: height)
    }
}

extension Rect {
    func contains(_ point: Point) -> Bool {
        minX.until(excl: maxX)?.contains(point.x) == true && minY.until(excl: maxY)?.contains(point.y) == true
    }

    var center: Point {
        Point(x: topLeftX + width / 2, y: topLeftY + height / 2)
    }

    var topLeftCorner: Point { Point(x: topLeftX, y: topLeftY) }
    // periphery:ignore
    var topRightCorner: Point { Point(x: maxX, y: minY) }
    var bottomRightCorner: Point { Point(x: maxX, y: maxY) }
    var bottomLeftCorner: Point { Point(x: minX, y: maxY) }

    var minY: CGFloat { topLeftY }
    var maxY: CGFloat { topLeftY + height }
    var minX: CGFloat { topLeftX }
    var maxX: CGFloat { topLeftX + width }

    var size: CGSize { CGSize(width: width, height: height) }

    func getDimension(_ orientation: Orientation) -> CGFloat { orientation == .h ? width : height }
}

extension Rect {
    init(topLeft: Point, size: CGSize) {
        self.init(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
    }

    var area: CGFloat { width * height }

    func intersection(_ other: Rect) -> Rect {
        let minX = max(self.minX, other.minX)
        let minY = max(self.minY, other.minY)
        // Width and height are clamped to 0 if the rects don't intersect
        return Rect(topLeftX: minX, topLeftY: minY, width: min(maxX, other.maxX) - minX, height: min(maxY, other.maxY) - minY)
    }

    /// Where the window is in the free space of this rect: 0 at the left (top) edge, 0.5 centered, 1 at the right
    /// (bottom) edge. A window that doesn't fit counts as aligned to the left (top) edge
    func relativePosition(of window: Rect) -> Point {
        Point(
            x: relativeOffset(window.minX - minX, freeSpace: width - window.width),
            y: relativeOffset(window.minY - minY, freeSpace: height - window.height),
        )
    }

    /// The inverse of relativePosition. A window that moves to a monitor of another size stays centered if it was
    /// centered, and stays at an edge if it was at that edge
    func topLeftCorner(ofWindowSized size: CGSize, atRelativePosition position: Point) -> Point {
        Point(
            x: minX + position.x * max(width - size.width, 0),
            y: minY + position.y * max(height - size.height, 0),
        )
    }
}

private func relativeOffset(_ offset: CGFloat, freeSpace: CGFloat) -> CGFloat {
    freeSpace > 0 ? (offset / freeSpace).coerce(in: 0 ... 1) : 0
}
