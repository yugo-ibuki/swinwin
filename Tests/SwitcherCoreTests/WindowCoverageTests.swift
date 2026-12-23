import XCTest
import SwitcherCore

final class WindowCoverageTests: XCTestCase {
    private func row(_ id: UInt32, _ pid: Int32, x: CGFloat = 0, layer: Int = 0, alpha: Double = 1) -> CoverageWindow {
        CoverageWindow(id: id, pid: pid, layer: layer, alpha: alpha, bounds: CGRect(x: x, y: -1000, width: 400, height: 300))
    }
    func testOnlyForeignWindowAboveTargetCounts() {
        let target = row(1, 10), other = row(2, 20, x: 140)
        XCTAssertEqual(windowCoverage(of: 1, pid: 10, in: [target, other]), .clear)
        XCTAssertEqual(windowCoverage(of: 1, pid: 10, in: [other, target]), .covered(2))
        XCTAssertEqual(windowCoverage(of: 1, pid: 20, in: [other, target]), .unknown)
    }
    func testUncoveredWindowsCountSameAppSiblingsAsCovers() {
        let front = row(1, 10), sibling = row(2, 10, x: 140), otherDisplay = row(3, 20, x: -800)
        let barelyTouching = row(4, 30, x: 530), behindSibling = row(5, 30, x: 500)
        let windows = [front, sibling, otherDisplay, barelyTouching, behindSibling]
        let uncovered = uncoveredWindows(windows, boundsOf: \.bounds)
        XCTAssertEqual(uncovered.map(\.id), [1, 3, 4])
    }
    func testIgnorePanelsTransparentSiblingsAndOtherDisplay() {
        let rows = [row(2, 20, layer: 3), row(3, 30, alpha: 0), row(4, 10), row(5, 40, x: -800), row(6, 20, x: 399), row(1, 10)]
        XCTAssertEqual(windowCoverage(of: 1, pid: 10, in: rows), .clear)
    }
}
