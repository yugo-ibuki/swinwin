import XCTest
import SwitcherCore

final class SpacePagerTests: XCTestCase {
    func testTabCyclesWithinPageAndArrowsVisitSpaces() {
        var pager = SpacePager<Int?, Int>(currentPage: nil, windows: [1, 2], currentWindow: 1, direction: 1)
        pager.setPages([(3, [30]), (nil, [1, 2]), (4, [40, 41])])
        XCTAssertNil(pager.page)
        XCTAssertEqual(pager.selected, 2)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 1)
        XCTAssertNil(pager.page)
        pager.changePage(1)
        XCTAssertEqual(pager.page, 4)
        XCTAssertEqual(pager.selected, 40)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 41)
        pager.changePage(1)
        XCTAssertEqual(pager.page, 3)
        pager.changePage(-1)
        XCTAssertEqual(pager.selected, 41)
        pager.changePage(-1)
        XCTAssertNil(pager.page)
        XCTAssertEqual(pager.selected, 1)
    }

    func testEmptyCurrentSpaceDoesNotSelectARemoteWindowUntilNavigation() {
        var pager = SpacePager(currentPage: 0, windows: [], currentWindow: Optional<Int>.none, direction: 1)
        XCTAssertFalse(pager.canChangePage)
        pager.setPages([(0, []), (1, [10])])
        pager.advanceWindow(1)
        XCTAssertNil(pager.selected)
        XCTAssertTrue(pager.canChangePage)
        pager.changePage(1)
        XCTAssertEqual(pager.selected, 10)
    }

    func testOlderPreferencesKeepOtherSpacesOff() throws {
        let name = "swinwin.space-tests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        var preferences = Preferences()
        preferences.otherScreens = true
        preferences.delay = 120
        preferences.save(to: store)
        let data = try XCTUnwrap(store.data(forKey: "preferences.v1"))
        let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNil(fields["includesOtherSpaces"])
        XCTAssertEqual(Preferences.load(from: store), preferences)
        XCTAssertFalse(Preferences.load(from: store).otherSpaces)
        preferences.otherSpaces = true
        preferences.save(to: store)
        XCTAssertEqual(Preferences.load(from: store), preferences)
        XCTAssertTrue(Preferences.load(from: store).otherSpaces)
    }
}
