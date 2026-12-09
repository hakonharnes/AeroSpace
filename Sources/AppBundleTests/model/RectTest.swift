@testable import AppBundle
import Common
import Testing

/// A floating window that AeroSpace moves to a monitor of another size keeps its place relative to the monitor
@MainActor
@Suite
struct RectTest {
    // A wide monitor and a laptop display to the right of it
    let wide = Rect(topLeftX: 0, topLeftY: 0, width: 2752, height: 1152)
    let laptop = Rect(topLeftX: 2752, topLeftY: 631, width: 1440, height: 900)

    private func move(_ window: Rect, from: Rect, to: Rect) -> Point {
        to.topLeftCorner(ofWindowSized: window.size, atRelativePosition: from.relativePosition(of: window))
    }

    @Test func testCenteredWindowStaysCentered() {
        let window = Rect(topLeftX: 1001, topLeftY: 276, width: 750, height: 600)
        assertEquals(wide.relativePosition(of: window), Point(x: 0.5, y: 0.5))
        let moved = move(window, from: wide, to: laptop)
        assertEquals(moved, Point(x: 2752 + 345, y: 631 + 150))
    }

    @Test func testWindowAtEdgesStaysAtEdges() {
        let topLeft = Rect(topLeftX: 0, topLeftY: 0, width: 750, height: 600)
        assertEquals(move(topLeft, from: wide, to: laptop), laptop.topLeftCorner)
        let bottomRight = Rect(topLeftX: 2752 - 750, topLeftY: 1152 - 600, width: 750, height: 600)
        assertEquals(move(bottomRight, from: wide, to: laptop), Point(x: laptop.maxX - 750, y: laptop.maxY - 600))
    }

    @Test func testPositionOnTheSameMonitorIsKept() {
        let window = Rect(topLeftX: 2752 + 172.5, topLeftY: 631 + 75, width: 750, height: 600)
        assertEquals(laptop.relativePosition(of: window), Point(x: 0.25, y: 0.25))
        assertEquals(move(window, from: laptop, to: laptop), window.topLeftCorner)
    }

    /// Partly off the monitor: moved back onto it, like before
    @Test func testWindowPartlyOffTheMonitorIsMovedOntoIt() {
        let window = Rect(topLeftX: -100, topLeftY: 1000, width: 750, height: 600)
        assertEquals(wide.relativePosition(of: window), Point(x: 0, y: 1))
        assertEquals(move(window, from: wide, to: wide), Point(x: 0, y: 1152 - 600))
    }

    /// Too big for the monitor: aligned to its top left corner, like before
    @Test func testWindowThatDoesNotFitIsAlignedToTheTopLeftCorner() {
        let window = Rect(topLeftX: 371, topLeftY: 109, width: 2010, height: 933)
        assertEquals(move(window, from: wide, to: laptop), laptop.topLeftCorner)
        let huge = Rect(topLeftX: 2800, topLeftY: 600, width: 2010, height: 933)
        assertEquals(laptop.relativePosition(of: huge), Point(x: 0, y: 0))
    }
}
