import XCTest
import SwitcherCore

final class SpacePagerTests: XCTestCase {
    func testOnlyUnambiguousInactiveDesktopOverridesVisibleRoute() {
        let desktops: Set = [1, 2, 3, 4]
        let current: Set = [1, 3] // A current Space on each display.
        XCTAssertEqual(inactiveDesktopForWindow(in: [2], desktops: desktops, current: current), 2)
        for membership: Set<Int> in [[], [1], [3], [1, 2], [2, 4], [99]] {
            XCTAssertNil(inactiveDesktopForWindow(in: membership, desktops: desktops, current: current))
        }
        XCTAssertNil(inactiveDesktopForWindow(in: [2], desktops: desktops, current: []))
    }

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

    func testOverviewPreservesSelectionAndCommitsToOwningPage() {
        var pager = SpacePager(currentPage: 2, windows: [21, 22], currentWindow: 21, direction: 1)
        pager.setPages([(1, [11, 21]), (2, [21, 22]), (3, [31])])
        pager.toggleOverview()
        XCTAssertEqual(pager.overviewCandidates, [21, 22, 31, 11])
        XCTAssertEqual(pager.selected, 22)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 31)
        XCTAssertEqual(pager.pageContaining(31), 3)
        XCTAssertEqual(pager.pageContaining(11), 1)
        pager.toggleOverview()
        XCTAssertNil(pager.overviewCandidates)
        XCTAssertEqual(pager.page, 3)
        XCTAssertEqual(pager.selected, 31)
    }

    func testOverviewKeepsEachDisplaysWindowsInOneBlock() {
        let displays = [11: "内蔵", 12: "内蔵", 13: "内蔵", 21: "外部", 22: "外部"]
        var pager = SpacePager(currentPage: 0, windows: [11, 12], currentWindow: 11, direction: 1)
        pager.setPages([(0, [11, 12]), (1, [21]), (2, [13]), (3, [22])])
        pager.toggleOverview(groupedBy: { displays[$0] })
        XCTAssertEqual(pager.overviewCandidates, [11, 12, 13, 21, 22])
        XCTAssertEqual(pager.selected, 12)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 13)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 21)
        XCTAssertEqual(pager.pageContaining(21), 1)
    }

    func testOverviewDesktopBlocksFollowTabOrderEvenWhenPagesInterleaveDisplays() throws {
        let displays = [11: 1, 12: 1, 13: 1, 14: 1, 21: 2, 22: 2]
        var pager = SpacePager(currentPage: 0, windows: [11, 12], currentWindow: 11, direction: 1)
        pager.setPages([(0, [11, 12]), (1, [21]), (2, [13, 14]), (3, [22])])
        pager.toggleOverview(groupedBy: { displays[$0] })
        let candidates = try XCTUnwrap(pager.overviewCandidates)
        let blocks = blocksInFirstSeenOrder(candidates, by: { displays[$0] }).map { display in
            blocksInFirstSeenOrder(display.items, by: { pager.pageContaining($0) }).map(\.items)
        }
        XCTAssertEqual(blocks, [[[11, 12], [13, 14]], [[21], [22]]])
        XCTAssertEqual(blocks.flatMap { $0 }.flatMap { $0 }, candidates)
        pager.advanceWindow(1)
        pager.toggleOverview()
        XCTAssertEqual(pager.page, 2)
        XCTAssertEqual(pager.selected, 13)
    }

    func testOverviewCanStartOnAnEmptyPageAndPageKeysLeaveIt() {
        var pager = SpacePager(currentPage: 0, windows: [], currentWindow: Optional<Int>.none, direction: 1)
        pager.toggleOverview()
        XCTAssertNil(pager.overviewCandidates)
        pager.toggleOverview(mode: .apps)
        XCTAssertNil(pager.overviewCandidates)
        pager.setPages([(0, []), (1, [11]), (2, [21])])
        pager.toggleOverview()
        XCTAssertEqual(pager.overviewMode, .spaces)
        XCTAssertEqual(pager.selected, 11)
        pager.changePage(1)
        XCTAssertNil(pager.overviewCandidates)
        XCTAssertEqual(pager.page, 2)
        XCTAssertEqual(pager.selected, 21)
    }

    func testAppOverviewWorksOnSinglePageAndRestoresFlatSelection() {
        let apps = [11: "Chrome", 12: "Chrome", 21: "Terminal", 22: "Terminal", 31: "Finder"]
        var pager = SpacePager(currentPage: 0, windows: [11, 21, 12, 31, 22], currentWindow: 11, direction: 1)
        XCTAssertFalse(pager.canChangePage)
        XCTAssertEqual(pager.selected, 21)
        pager.toggleOverview(mode: .apps, groupedBy: { apps[$0] })
        XCTAssertEqual(pager.overviewMode, .apps)
        XCTAssertEqual(pager.overviewCandidates, [11, 12, 21, 22, 31])
        XCTAssertEqual(pager.selected, 21)
        // Pressing W when only one page exists must not disturb app grouping.
        pager.toggleOverview(mode: .spaces)
        XCTAssertEqual(pager.overviewMode, .apps)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 22)
        pager.toggleOverview(mode: .apps, groupedBy: { apps[$0] })
        XCTAssertNil(pager.overviewMode)
        XCTAssertNil(pager.overviewCandidates)
        XCTAssertEqual(pager.selected, 22)
        pager.advanceWindow(-1)
        XCTAssertEqual(pager.selected, 31)
    }

    func testAppOverviewAggregatesAcrossPagesAndSwitchesCleanlyWithSpaceOverview() {
        let apps = [11: 100, 12: 100, 21: 200, 22: 200, 31: 300]
        let displays = [11: 1, 21: 1, 12: 2, 31: 2, 22: 1]
        var pager = SpacePager(currentPage: 0, windows: [11, 21], currentWindow: 11, direction: 1)
        pager.setPages([(0, [11, 21]), (1, [12, 31]), (2, [22])])
        pager.toggleOverview(mode: .apps, groupedBy: { apps[$0] })
        XCTAssertEqual(pager.overviewMode, .apps)
        XCTAssertEqual(pager.overviewCandidates, [11, 12, 21, 22, 31])
        XCTAssertEqual(pager.selected, 21)
        pager.advanceWindow(1)
        XCTAssertEqual(pager.selected, 22)
        XCTAssertEqual(pager.pageContaining(22), 2)
        // Switching directly from Q (.apps) to W (.spaces) keeps the selected window.
        pager.toggleOverview(mode: .spaces, groupedBy: { displays[$0] })
        XCTAssertEqual(pager.overviewMode, .spaces)
        XCTAssertEqual(pager.selected, 22)
        XCTAssertEqual(pager.overviewCandidates, [22, 11, 21, 12, 31])
        // Returning from W lands on the selected window's owning page.
        pager.toggleOverview(mode: .spaces, groupedBy: { displays[$0] })
        XCTAssertNil(pager.overviewMode)
        XCTAssertEqual(pager.page, 2)
        XCTAssertEqual(pager.selected, 22)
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

    func testNextSessionStartsOnDestinationAndDownRevisitsSource() {
        let displays = [1, 2, 3]
        let windows = [1: [11, 12], 2: [21], 3: [31, 32]]
        let order = displayPageOrder(displays, current: 3, previous: 1)
        XCTAssertEqual(order, [3, 1, 2])
        var session = SpacePager(currentPage: 3, windows: [31, 32], currentWindow: 31, direction: 1)
        session.setPages(order.map { ($0, windows[$0] ?? []) })
        XCTAssertEqual(session.page, 3)
        XCTAssertEqual(session.selected, 32)
        session.changePage(1)
        XCTAssertEqual(session.page, 1)
        XCTAssertEqual(session.selected, 11)
        XCTAssertEqual(displayPageOrder([2, 3], current: 3, previous: 1), [3, 2])
    }

    func testWindowMovedToAnotherDisplayOnlyAppearsOnItsNewPage() {
        let before = [(id: 1, app: 10, display: 1), (id: 2, app: 20, display: 1), (id: 3, app: 20, display: 2)]
        var after = before
        after[0].display = 2
        let initial = windowsByScreen(before, application: nil, appOf: { $0.app }, screenOf: { $0.display })
        let moved = windowsByScreen(after, application: nil, appOf: { $0.app }, screenOf: { $0.display })
        XCTAssertEqual(initial[1]?.map(\.id), [1, 2])
        XCTAssertEqual(moved[1]?.map(\.id), [2])
        XCTAssertEqual(moved[2]?.map(\.id), [1, 3])
        let scoped = windowsByScreen(after, application: 10, appOf: { $0.app }, screenOf: { $0.display })
        XCTAssertNil(scoped[1])
        XCTAssertEqual(scoped[2]?.map(\.id), [1])
    }

    func testMissionControlSelectsTheExactThumbnailOrAborts() {
        let spaces = [13, 56, 4]
        XCTAssertEqual(missionControlIndex(for: 4, spaces: spaces, thumbnailCount: 3), 2)
        XCTAssertEqual(missionControlIndex(for: 56, spaces: spaces, thumbnailCount: 3), 1)
        XCTAssertNil(missionControlIndex(for: 4, spaces: spaces, thumbnailCount: 2))
        XCTAssertNil(missionControlIndex(for: 4, spaces: spaces, thumbnailCount: 4))
        XCTAssertNil(missionControlIndex(for: 11, spaces: spaces, thumbnailCount: 3))
    }

    func testSpaceHistorySkipsTheDelayOnlyForAConfirmedRoute() {
        var history = SpaceTransitionHistory<Int>()
        XCTAssertFalse(history.prefersAlternate(from: 3, to: 4))
        history.recordAlternate(from: 3, to: 4, worked: true)
        XCTAssertTrue(history.prefersAlternate(from: 3, to: 4))
        XCTAssertFalse(history.prefersAlternate(from: 4, to: 3))
        XCTAssertFalse(history.prefersAlternate(from: 7, to: 4))
        history.recordAlternate(from: 3, to: 4, worked: false)
        XCTAssertFalse(history.prefersAlternate(from: 3, to: 4))
    }

    func testFallbackSpaceStepsUseMissionControlOrderWithoutWrapping() {
        let order = [15, 20, 90]
        let right = nextSpaceStep(from: 15, toward: 90, in: order)
        XCTAssertEqual(right?.space, 20)
        XCTAssertEqual(right?.direction, 1)
        let left = nextSpaceStep(from: 90, toward: 15, in: order)
        XCTAssertEqual(left?.space, 20)
        XCTAssertEqual(left?.direction, -1)
        XCTAssertNil(nextSpaceStep(from: 15, toward: 15, in: order))
        XCTAssertNil(nextSpaceStep(from: 15, toward: 99, in: order))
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
