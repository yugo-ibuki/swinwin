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
    func testIgnorePanelsTransparentSiblingsAndOtherDisplay() {
        let rows = [row(2, 20, layer: 3), row(3, 30, alpha: 0), row(4, 10), row(5, 40, x: -800), row(6, 20, x: 399), row(1, 10)]
        XCTAssertEqual(windowCoverage(of: 1, pid: 10, in: rows), .clear)
    }
}
