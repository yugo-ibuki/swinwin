import CoreGraphics
import XCTest
import SwitcherCore

final class SwitcherCoreTests: XCTestCase {
    func testScopedActivationInventoryPreservesSiblingDecision() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 400)
        typealias Row = (id: Int, bounds: CGRect, onScreen: Bool, hasTitle: Bool)
        for mask in 0..<16 {
            let rows: [Row] = [(1, bounds, true, true), (2, bounds, mask & 1 != 0, false),
                               (3, bounds, mask & 2 != 0, true)]
            var desktops: Set<Int> = [1]
            if mask & 4 != 0 { desktops.insert(2) }
            if mask & 8 != 0 { desktops.insert(3) }
            let scoped = rows.filter { $0.onScreen || desktops.contains($0.id) }
            XCTAssertEqual(canActivateSingleWindow(1, among: scoped, desktopWindows: desktops),
                           canActivateSingleWindow(1, among: rows, desktopWindows: desktops))
            XCTAssertEqual(canActivateSingleWindow(1, among: scoped, desktopWindows: desktops), mask == 0)
        }
    }

    func testFirstPressAdvancesFromTheActiveWindowAndWraps() throws {
        let candidates = [11, 22, 33]
        var selection = try XCTUnwrap(Selection(candidates: candidates, current: 11))
        XCTAssertEqual(selection.selected, 22)
        selection.advance(1)
        XCTAssertEqual(selection.selected, 33)
        selection.advance(1)
        XCTAssertEqual(selection.selected, 11)
        XCTAssertEqual(Selection(candidates: candidates, current: 11, direction: -1)?.selected, 33)
        XCTAssertEqual(Selection(candidates: candidates, current: 22)?.selected, 33)
        XCTAssertEqual(Selection(candidates: candidates, current: 99)?.selected, 11)
    }

    func testSelectionWithOneOrZeroWindows() throws {
        var selection = try XCTUnwrap(Selection(candidates: [11], current: 11))
        selection.advance(-1)
        XCTAssertEqual(selection.selected, 11)
        XCTAssertNil(Selection<Int>(candidates: []))
    }

    func testMouseClickPromotesOnlyTheHitWindowAndTabSelectsThePreviousOne() {
        struct Window { let id: Int; let app: Int; let bounds: CGRect }
        let left = CGRect(x: 0, y: 0, width: 100, height: 100)
        let right = CGRect(x: 100, y: 0, width: 100, height: 100)
        let sibling = Window(id: 1, app: 1, bounds: left)
        let previous = Window(id: 2, app: 2, bounds: right)
        let clicked = Window(id: 3, app: 1, bounds: right)
        let point = CGPoint(x: 150, y: 50)
        var order = StableWindowOrder<Int>()
        XCTAssertEqual(order.sort([previous, sibling], id: \.id).map(\.id), [2, 1])

        // The clicked window is new, and the same app has a sibling higher in global z-order.
        let visible = [sibling, clicked, previous]
        let hit = windowAfterClick(at: point, among: visible, frontApp: 1, appOf: \.app, boundsOf: \.bounds)
        XCTAssertEqual(hit?.id, 3)
        if let hit { order.promote(hit.id) }
        let candidates = order.sort(visible, id: \.id).map(\.id)
        XCTAssertEqual(candidates, [3, 2, 1])
        XCTAssertEqual(Selection(candidates: candidates, current: hit?.id)?.selected, 2)
        XCTAssertNil(windowAfterClick(at: point, among: [sibling, previous, clicked], frontApp: 1,
                                      appOf: \.app, boundsOf: \.bounds))
    }

    func testOnlySelectedWindowGoesFirstWhenAnAppRaisesItsWindows() {
        var order = StableWindowOrder<Int>()
        XCTAssertEqual(order.sort([1, 2, 3, 4], id: { $0 }), [1, 2, 3, 4])
        // Choosing 4 makes macOS raise another window (2) from the same app.
        order.promote(4)
        let next = order.sort([4, 2, 1, 3], id: { $0 })
        XCTAssertEqual(next, [4, 1, 2, 3])
        // The selected window stays at the head, but one press picks the next window.
        XCTAssertEqual(Selection(candidates: next, current: 4)?.selected, 1)
        order.promote(2)
        XCTAssertEqual(order.sort([5, 4, 2, 1], id: { $0 }), [2, 4, 1, 5])
        XCTAssertEqual(order.sort([5, 3, 4, 1], id: { $0 }), [4, 1, 3, 5])
    }

    func testNewForegroundWindowSupersedesConfirmedWindowWithoutPromotingBackgroundWindows() {
        var order = StableWindowOrder<Int>()
        XCTAssertEqual(order.sort([1, 2, 3], id: { $0 }), [1, 2, 3])
        order.promote(2)

        let front = order.reconcileFront(observed: 4, confirmed: 2, clicked: nil, id: { $0 })
        let candidates = order.sort([4, 3, 5, 2, 1], id: { $0 })
        XCTAssertEqual(front, 4)
        XCTAssertEqual(candidates, [4, 2, 1, 3, 5])
        XCTAssertEqual(Selection(candidates: candidates, current: front)?.selected, 2)
    }

    func testReconciliationPreservesConfirmedWindowAgainstKnownSiblingButPrefersClick() {
        var order = StableWindowOrder<Int>()
        _ = order.sort([1, 2, 3], id: { $0 })
        order.promote(2)

        XCTAssertEqual(order.reconcileFront(observed: 3, confirmed: 2, clicked: nil, id: { $0 }), 2)
        XCTAssertEqual(order.sort([3, 2, 1], id: { $0 }), [2, 1, 3])
        XCTAssertEqual(order.reconcileFront(observed: 4, confirmed: 2, clicked: 3, id: { $0 }), 3)
        XCTAssertEqual(order.sort([4, 3, 2, 1], id: { $0 }), [3, 2, 1, 4])
        XCTAssertEqual(order.reconcileFront(observed: 1, confirmed: nil, clicked: nil, id: { $0 }), 1)
        XCTAssertEqual(order.sort([2, 1, 3, 4], id: { $0 }), [1, 3, 2, 4])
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

    func testHiddenAuxiliarySurfaceDoesNotBlockSingleWindowActivation() {
        let main = (id: 21749, bounds: CGRect(x: 632, y: -1522, width: 2779, height: 1370), onScreen: true, hasTitle: true)
        let auxiliary = (id: 26256, bounds: CGRect(x: 1856, y: -1446, width: 330, height: 500), onScreen: false, hasTitle: false)
        let rows = [main, auxiliary]
        XCTAssertFalse(canActivateSingleWindow(main.id, among: rows))
        XCTAssertTrue(canActivateSingleWindow(main.id, among: rows, desktopWindows: [main.id]))
        XCTAssertFalse(canActivateSingleWindow(main.id, among: rows, desktopWindows: [main.id, auxiliary.id]))
        XCTAssertFalse(canActivateSingleWindow(main.id, among: rows, desktopWindows: [999]))
        var visibleAuxiliary = auxiliary
        visibleAuxiliary.onScreen = true
        XCTAssertFalse(canActivateSingleWindow(main.id, among: [main, visibleAuxiliary], desktopWindows: [main.id]))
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
