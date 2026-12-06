import XCTest
import SwitcherCore

final class RecentFocusRouteTests: XCTestCase {
    func testOnlySelectedWindowUsesRouteUntilExpiry() {
        var route = RecentFocusRoute<String>(lifetime: 30)
        route.record("pid1:42", now: 1)
        XCTAssertFalse(route.contains("pid2:42", now: 2))
        XCTAssertFalse(route.contains("pid1:43", now: 2))
        XCTAssertTrue(route.contains("pid1:42", now: 30))
        XCTAssertFalse(route.contains("pid1:42", now: 31))
    }
    func testFailedRouteCanBeForgottenImmediately() {
        var route = RecentFocusRoute<Int>()
        route.record(7, now: 0)
        route.forget(7)
        XCTAssertFalse(route.contains(7, now: 1))
    }
}
