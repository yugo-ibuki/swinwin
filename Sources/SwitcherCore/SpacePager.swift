/// Assign each window from the latest snapshot to exactly one physical display, preserving order.
public func windowsByScreen<Window, App: Equatable, Screen: Hashable>(
    _ windows: [Window], application: App?, appOf: (Window) -> App, screenOf: (Window) -> Screen
) -> [Screen: [Window]] {
    Dictionary(grouping: windows.filter { window in application.map { appOf(window) == $0 } ?? true }, by: screenOf)
}

/// Group adjacent or interleaved items into blocks, in order of first appearance.
public func blocksInFirstSeenOrder<Item, Key: Hashable>(_ items: [Item], by keyOf: (Item) -> Key) -> [(key: Key, items: [Item])] {
    var positions: [Key: Int] = [:]
    var blocks: [(key: Key, items: [Item])] = []
    for item in items {
        let key = keyOf(item)
        if let index = positions[key] {
            blocks[index].items.append(item)
        } else {
            positions[key] = blocks.count
            blocks.append((key, [item]))
        }
    }
    return blocks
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

/// Only override a visible-window route when membership points to one known, inactive desktop.
public func inactiveDesktopForWindow<ID: Hashable>(in membership: Set<ID>, desktops: Set<ID>, current: Set<ID>) -> ID? {
    guard !current.isEmpty, membership.count == 1, let id = membership.first,
          desktops.contains(id), !current.contains(id) else { return nil }
    return id
}

/// Remember routes where the normal foreground request did not switch Spaces, but the alternate did.
public struct SpaceTransitionHistory<Space: Hashable> {
    private struct Route: Hashable { let from: Space; let to: Space }
    private var routes: Set<Route> = []

    public init() {}

    public func prefersAlternate(from: Space, to: Space) -> Bool {
        routes.contains(Route(from: from, to: to))
    }

    public mutating func recordAlternate(from: Space, to: Space, worked: Bool) {
        let route = Route(from: from, to: to)
        if worked {
            if routes.count >= 64 { routes.removeAll(keepingCapacity: true) }
            routes.insert(route)
        } else {
            routes.remove(route)
        }
    }
}

public enum OverviewMode: Equatable, Sendable {
    case spaces
    case apps
}

/// Navigation among Space pages and within a page are separate operations.
public struct SpacePager<Page: Hashable, Window: Hashable> {
    public private(set) var page: Page
    private var order: [Page]
    private var selections: [Page: Selection<Window>] = [:]
    private var overview: (mode: OverviewMode, selection: Selection<Window>)?

    public init(currentPage: Page, windows: [Window], currentWindow: Window?, direction: Int) {
        page = currentPage
        order = [currentPage]
        selections[currentPage] = Selection(candidates: windows, current: currentWindow, direction: direction)
    }

    public var selected: Window? { overview?.selection.selected ?? selections[page]?.selected }
    public var canChangePage: Bool { order.count > 1 }
    public var overviewMode: OverviewMode? { overview?.mode }
    public var overviewCandidates: [Window]? { overview?.selection.candidates }

    public func pageContaining(_ window: Window) -> Page? {
        if selections[page]?.candidates.contains(window) == true { return page }
        return order.first { selections[$0]?.candidates.contains(window) == true }
    }

    public mutating func toggleOverview(mode: OverviewMode = .spaces) {
        toggleOverview(mode: mode, groupedBy: { $0 })
    }

    public mutating func toggleOverview<Group: Hashable>(mode: OverviewMode = .spaces, groupedBy group: (Window) -> Group) {
        if overview?.mode == mode { leaveOverview(); return }
        if mode == .spaces, !canChangePage { return }
        if overview != nil { leaveOverview() }
        guard let index = order.firstIndex(of: page) else { return }
        let pages = order[index...] + order[..<index]
        var seen = Set<Window>()
        let windows = pages.flatMap { selections[$0]?.candidates ?? [] }.filter { seen.insert($0).inserted }
        let ordered = blocksInFirstSeenOrder(windows, by: group).flatMap(\.items)
        guard var selection = Selection(candidates: ordered) else { return }
        if let selected { selection.select(selected) }
        overview = (mode, selection)
    }

    private mutating func leaveOverview() {
        guard let selected = overview?.selection.selected else { return }
        overview = nil
        if let origin = pageContaining(selected) {
            page = origin
            selections[origin]?.select(selected)
        }
    }

    public mutating func setPages(_ pages: [(Page, [Window])]) {
        guard pages.contains(where: { $0.0 == page }) else { return }
        order = pages.map(\.0)
        for (id, windows) in pages where selections[id] == nil {
            selections[id] = Selection(candidates: windows)
        }
    }

    public mutating func changePage(_ direction: Int) {
        leaveOverview()
        guard let index = order.firstIndex(of: page) else { return }
        page = order[(index + (direction < 0 ? -1 : 1) + order.count) % order.count]
    }

    public mutating func advanceWindow(_ direction: Int) {
        if overview != nil { overview?.selection.advance(direction) }
        else { selections[page]?.advance(direction) }
    }
}
