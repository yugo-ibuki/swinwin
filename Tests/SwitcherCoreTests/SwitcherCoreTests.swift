import CoreGraphics
import XCTest
import SwitcherCore

final class SwitcherCoreTests: XCTestCase {
    func testSelectionStartsAfterCurrentAndWrapsBothWays() throws {
        var selection = try XCTUnwrap(Selection(candidates: [11, 22, 33], current: 11, direction: 1))
        XCTAssertEqual(selection.selected, 22)
        selection.advance(1)
        XCTAssertEqual(selection.selected, 33)
        selection.advance(1)
        XCTAssertEqual(selection.selected, 11)
        selection.advance(-1)
        XCTAssertEqual(selection.selected, 33)
        XCTAssertEqual(Selection(candidates: [11, 22, 33], current: 11, direction: -1)?.selected, 33)
    }

    func testSelectionWithoutCurrentAndWithOneOrZeroWindows() throws {
        XCTAssertEqual(Selection(candidates: [11, 22], current: 99, direction: 1)?.selected, 11)
        XCTAssertEqual(Selection(candidates: [11, 22], current: nil, direction: -1)?.selected, 22)
        var selection = try XCTUnwrap(Selection(candidates: [11], current: 11, direction: 1))
        selection.advance(-1)
        XCTAssertEqual(selection.selected, 11)
        XCTAssertNil(Selection<Int>(candidates: [], current: nil, direction: 1))
    }

    func testWindowOrderDoesNotChangeWhenAnAppRaisesItsWindows() {
        var order = StableWindowOrder<Int>()
        XCTAssertEqual(order.sort([1, 2, 3, 4], id: { $0 }), [1, 2, 3, 4])
        // Suppose selecting 4 brings both windows 4 and 2 forward (same app).
        let next = order.sort([4, 2, 1, 3], id: { $0 })
        XCTAssertEqual(next, [1, 2, 3, 4])
        XCTAssertEqual(Selection(candidates: next, current: 4, direction: 1)?.selected, 1)
        XCTAssertEqual(order.sort([5, 4, 2, 1], id: { $0 }), [1, 2, 4, 5])
        XCTAssertEqual(order.sort([5, 3, 4, 1], id: { $0 }), [1, 3, 4, 5])
    }

    func testDisplayScopeAndOverlayDestinationAreIndependent() {
        struct Window { let id: Int; let pid: Int; let display: Int }
        let windows = [Window(id: 1, pid: 100, display: 10), Window(id: 2, pid: 100, display: 20),
                       Window(id: 3, pid: 200, display: 10), Window(id: 4, pid: 200, display: 20)]
        func ids(_ pid: Int?, _ includeOtherScreens: Bool) -> [Int] {
            eligibleWindows(windows, application: pid, baseScreen: 10, includeOtherScreens: includeOtherScreens,
                            appOf: { $0.pid }, screenOf: { $0.display }).map(\.id)
        }
        XCTAssertEqual(ScreenPlacement.pointer.resolve(active: 10, pointer: 20, primary: 10), 20)
        XCTAssertEqual(ScreenPlacement.active.resolve(active: 10, pointer: 20, primary: 10), 10)
        XCTAssertEqual(ScreenPlacement.active.resolve(active: nil, pointer: 20, primary: 10), 20)
        XCTAssertEqual(ids(nil, false), [1, 3])
        XCTAssertEqual(ids(nil, true), [1, 2, 3, 4])
        XCTAssertEqual(ids(100, false), [1])
        XCTAssertEqual(ids(100, true), [1, 2])
    }

    func testStraddlingWindowUsesLargestOverlapAndThenCenter() {
        let screens = [(id: 1, bounds: CGRect(x: -1200, y: 0, width: 1200, height: 900)),
                       (id: 2, bounds: CGRect(x: 0, y: 0, width: 1600, height: 900))]
        XCTAssertEqual(screenContaining(CGRect(x: -700, y: 50, width: 800, height: 600), in: screens), 1)
        XCTAssertEqual(screenContaining(CGRect(x: -400, y: 50, width: 800, height: 600), in: screens), 2)
        XCTAssertNil(screenContaining(CGRect(x: 2000, y: 0, width: 800, height: 600), in: screens))
    }

    func testPreferencesPersistAndResetInAnIsolatedStore() throws {
        let name = "swinwin.tests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        var preferences = Preferences.load(from: store)
        XCTAssertEqual(preferences.delay, 80)
        XCTAssertTrue(preferences.allWindows && preferences.currentApp && preferences.login)
        XCTAssertFalse(preferences.otherScreens || preferences.reverseWithShift || preferences.dockIcon)
        preferences.otherScreens = true
        preferences.placement = .pointer
        preferences.delay = 100
        preferences.login = false
        preferences.save(to: store)
        XCTAssertEqual(Preferences.load(from: try XCTUnwrap(UserDefaults(suiteName: name))), preferences)
        Preferences().save(to: store)
        XCTAssertEqual(Preferences.load(from: store), Preferences())
    }

    func testFallbackActivatesOnlyAnExistingSingleVisibleWindow() {
        let bounds = CGRect(x: 0, y: 40, width: 1800, height: 1076)
        let window = (id: 1, bounds: bounds, onScreen: true, hasTitle: false)
        let offScreenTitleBar = (id: 2, bounds: CGRect(x: 0, y: 0, width: 1800, height: 39), onScreen: false, hasTitle: false)
        XCTAssertTrue(canActivateSingleWindow(1, among: [offScreenTitleBar, window]))
        XCTAssertFalse(canActivateSingleWindow(2, among: [offScreenTitleBar, window]))
        XCTAssertFalse(canActivateSingleWindow(1, among: [offScreenTitleBar]))
        XCTAssertFalse(canActivateSingleWindow(1, among: [(1, bounds, false, true)]))
        XCTAssertFalse(canActivateSingleWindow(1, among: [window, (3, bounds, true, false)]))
        XCTAssertFalse(canActivateSingleWindow(1, among: [window, (3, bounds, false, false)]))
    }

    func testWindowMatchRejectsMissingAmbiguousAndStaleTitles() {
        let bounds = CGRect(x: -20, y: 5, width: 500, height: 360)
        let candidates = [(bounds: bounds, title: "One"), (bounds: bounds, title: "Two")]
        XCTAssertEqual(matchingWindowIndex(bounds: bounds.offsetBy(dx: 1, dy: 0), title: "One", candidates: candidates), 0)
        XCTAssertNil(matchingWindowIndex(bounds: bounds, title: "", candidates: candidates))
        XCTAssertNil(matchingWindowIndex(bounds: bounds, title: "Closed", candidates: candidates))
        XCTAssertNil(matchingWindowIndex(bounds: bounds, title: "One", candidates: candidates + [candidates[0]]))
        XCTAssertNil(matchingWindowIndex(bounds: bounds.offsetBy(dx: 20, dy: 0), title: "One", candidates: candidates))
        XCTAssertEqual(matchingWindowIndex(bounds: bounds, title: "", candidates: [candidates[1]]), 0)
    }
}
