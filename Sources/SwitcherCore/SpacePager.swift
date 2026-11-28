/// Assign each window from the latest snapshot to exactly one physical display, preserving order.
public func windowsByScreen<Window, App: Equatable, Screen: Hashable>(
    _ windows: [Window], application: App?, appOf: (Window) -> App, screenOf: (Window) -> Screen
) -> [Screen: [Window]] {
    Dictionary(grouping: windows.filter { window in application.map { appOf(window) == $0 } ?? true }, by: screenOf)
}

/// Navigation among Space pages and within a page are separate operations.
public struct SpacePager<Page: Hashable, Window: Equatable> {
    public private(set) var page: Page
    private var order: [Page]
    private var selections: [Page: Selection<Window>] = [:]

    public init(currentPage: Page, windows: [Window], currentWindow: Window?, direction: Int) {
        page = currentPage
        order = [currentPage]
        selections[currentPage] = Selection(candidates: windows, current: currentWindow, direction: direction)
    }

    public var selected: Window? { selections[page]?.selected }
    public var canChangePage: Bool { order.count > 1 }

    public mutating func setPages(_ pages: [(Page, [Window])]) {
        guard pages.contains(where: { $0.0 == page }) else { return }
        order = pages.map(\.0)
        for (id, windows) in pages where selections[id] == nil {
            selections[id] = Selection(candidates: windows)
        }
    }

    public mutating func changePage(_ direction: Int) {
        guard let index = order.firstIndex(of: page) else { return }
        page = order[(index + (direction < 0 ? -1 : 1) + order.count) % order.count]
    }

    public mutating func advanceWindow(_ direction: Int) { selections[page]?.advance(direction) }
}
