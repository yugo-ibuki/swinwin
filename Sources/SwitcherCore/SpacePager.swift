/// Assign each window from the latest snapshot to exactly one physical display, preserving order.
public func windowsByScreen<Window, App: Equatable, Screen: Hashable>(
    _ windows: [Window], application: App?, appOf: (Window) -> App, screenOf: (Window) -> Screen
) -> [Screen: [Window]] {
    Dictionary(grouping: windows.filter { window in application.map { appOf(window) == $0 } ?? true }, by: screenOf)
}

/// When switching displays, show the destination first and keep the source one step away.
public func displayPageOrder<ID: Equatable>(_ displays: [ID], current: ID?, previous: ID?) -> [ID] {
    let preferred = [current, previous].compactMap { $0 }
    var ordered: [ID] = []
    for id in preferred + displays where displays.contains(id) && !ordered.contains(id) {
        ordered.append(id)
    }
    return ordered
}

/// Mission Control lists thumbnails in managed Space order. If the lists disagree,
/// don't guess: pressing the wrong thumbnail would move to an unrelated Space.
public func missionControlIndex<ID: Equatable>(for target: ID, spaces: [ID], thumbnailCount: Int) -> Int? {
    guard spaces.count == thumbnailCount else { return nil }
    return spaces.firstIndex(of: target)
}

/// A Dock swipe moves one slot in actual Mission Control order, even past a Space we do not list.
public func nextSpaceStep<ID: Equatable>(from current: ID, toward target: ID, in order: [ID]) -> (space: ID, direction: Int)? {
    guard let start = order.firstIndex(of: current), let end = order.firstIndex(of: target), start != end else { return nil }
    let direction = start < end ? 1 : -1
    return (order[start + direction], direction)
}

/// Navigation among Space pages and within a page are separate operations.
public struct SpacePager<Page: Hashable, Window: Hashable> {
    public private(set) var page: Page
    private var order: [Page]
    private var selections: [Page: Selection<Window>] = [:]
    private var overview: Selection<Window>?

    public init(currentPage: Page, windows: [Window], currentWindow: Window?, direction: Int) {
        page = currentPage
        order = [currentPage]
        selections[currentPage] = Selection(candidates: windows, current: currentWindow, direction: direction)
    }

    public var selected: Window? { overview?.selected ?? selections[page]?.selected }
    public var canChangePage: Bool { order.count > 1 }
    public var overviewCandidates: [Window]? { overview?.candidates }

    public func pageContaining(_ window: Window) -> Page? {
        if selections[page]?.candidates.contains(window) == true { return page }
        return order.first { selections[$0]?.candidates.contains(window) == true }
    }

    public mutating func toggleOverview() {
        if let overview {
            self.overview = nil
            if let origin = pageContaining(overview.selected) {
                page = origin
                selections[origin]?.select(overview.selected)
            }
            return
        }
        guard canChangePage, let index = order.firstIndex(of: page) else { return }
        let pages = order[index...] + order[..<index]
        var seen = Set<Window>()
        let windows = pages.flatMap { selections[$0]?.candidates ?? [] }.filter { seen.insert($0).inserted }
        var selection = Selection(candidates: windows)
        if let selected { selection?.select(selected) }
        overview = selection
    }

    public mutating func setPages(_ pages: [(Page, [Window])]) {
        guard pages.contains(where: { $0.0 == page }) else { return }
        order = pages.map(\.0)
        for (id, windows) in pages where selections[id] == nil {
            selections[id] = Selection(candidates: windows)
        }
    }

    public mutating func changePage(_ direction: Int) {
        if overview != nil { toggleOverview() }
        guard let index = order.firstIndex(of: page) else { return }
        page = order[(index + (direction < 0 ? -1 : 1) + order.count) % order.count]
    }

    public mutating func advanceWindow(_ direction: Int) {
        if overview != nil { overview?.advance(direction) }
        else { selections[page]?.advance(direction) }
    }
}
