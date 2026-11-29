import CoreGraphics

public enum ScreenPlacement: String, CaseIterable, Identifiable, Codable {
    case active, pointer, primary
    public var id: Self { self }

    public func resolve<ID>(active: ID?, pointer: ID?, primary: ID?) -> ID? {
        switch self {
        case .active: return active ?? pointer ?? primary
        case .pointer: return pointer ?? active ?? primary
        case .primary: return primary ?? active ?? pointer
        }
    }
}

public func screenContaining<ID>(_ window: CGRect, in screens: [(id: ID, bounds: CGRect)]) -> ID? {
    var best: (id: ID, area: CGFloat, containsCenter: Bool)?
    let center = CGPoint(x: window.midX, y: window.midY)
    for (id, bounds) in screens {
        let intersection = window.intersection(bounds)
        guard !intersection.isEmpty else { continue }
        let area = intersection.width * intersection.height
        let containsCenter = bounds.contains(center)
        if let best, area < best.area || (area == best.area && (!containsCenter || best.containsCenter)) {
            continue
        }
        best = (id, area, containsCenter)
    }
    return best?.id
}

public func eligibleWindows<Window, App: Equatable, Screen: Equatable>(
    _ windows: [Window], application: App?, baseScreen: Screen?, includeOtherScreens: Bool,
    appOf: (Window) -> App, screenOf: (Window) -> Screen
) -> [Window] {
    windows.filter { window in
        (application.map { appOf(window) == $0 } ?? true) &&
        (includeOtherScreens || baseScreen == screenOf(window))
    }
}

/// The list is front-to-back. A hit on a different app is not evidence that our front app changed windows.
public func windowAfterClick<Window, App: Equatable>(
    at point: CGPoint, among windows: [Window], frontApp: App,
    appOf: (Window) -> App, boundsOf: (Window) -> CGRect
) -> Window? {
    guard let hit = windows.first(where: { boundsOf($0).contains(point) }), appOf(hit) == frontApp else { return nil }
    return hit
}

/// Remember window order without treating app-wide z-order changes as individual selections.
public struct StableWindowOrder<ID: Hashable> {
    private var rank: [ID: Int] = [:]
    private var nextRank = 0
    private var frontRank = 0

    public init() {}

    public mutating func promote(_ id: ID) {
        guard rank[id] != frontRank else { return }
        frontRank -= 1
        rank[id] = frontRank
    }

    public mutating func reconcileFront<Window>(observed: Window?, confirmed: Window?, clicked: Window?,
                                                 id: (Window) -> ID) -> Window? {
        // A new topmost window of the active app can supersede the last confirmed window,
        // but a known sibling may appear above it merely because of app-wide z-order.
        let newFront = observed.flatMap { rank[id($0)] == nil ? $0 : nil }
        let front = clicked ?? newFront ?? confirmed ?? observed
        if let front { promote(id(front)) }
        return front
    }

    public mutating func sort<Window>(_ windows: [Window], id: (Window) -> ID) -> [Window] {
        let entries = windows.map { window -> (id: ID, rank: Int, window: Window) in
            let key = id(window)
            if let existing = rank[key] { return (key, existing, window) }
            let assigned = nextRank
            nextRank += 1
            rank[key] = assigned
            return (key, assigned, window)
        }.sorted { $0.rank < $1.rank }

        // Bound the remembered IDs. When the cache fills, keep the visible windows and their order.
        if rank.count > max(2048, entries.count * 2) {
            rank.removeAll(keepingCapacity: true)
            for (index, entry) in entries.enumerated() { rank[entry.id] = index }
            nextRank = entries.count
            frontRank = 0
        }
        return entries.map(\.window)
    }
}

public struct Selection<ID: Equatable> {
    public let candidates: [ID]
    public private(set) var index: Int
    public var selected: ID { candidates[index] }

    public init?(candidates: [ID], current: ID? = nil, direction: Int = 1) {
        guard !candidates.isEmpty else { return nil }
        self.candidates = candidates
        index = 0
        if let current, let currentIndex = candidates.firstIndex(of: current) {
            index = currentIndex
            advance(direction)
        }
    }

    public mutating func advance(_ direction: Int) {
        index = (index + (direction < 0 ? -1 : 1) + candidates.count) % candidates.count
    }

    public mutating func select(_ candidate: ID) {
        if let match = candidates.firstIndex(of: candidate) { index = match }
    }
}

/// App activation is a safe fallback only if it cannot choose a different normal window.
public func canActivateSingleWindow<ID: Hashable>(
    _ target: ID, among windows: [(id: ID, bounds: CGRect, onScreen: Bool, hasTitle: Bool)],
    desktopWindows: Set<ID>? = nil
) -> Bool {
    // Only use the Space inventory if it independently contains the selected window.
    let knownDesktopWindows = desktopWindows.flatMap { $0.contains(target) ? $0 : nil }
    let candidates = windows.filter { window in
        guard window.bounds.width >= 48, window.bounds.height >= 36 else { return false }
        if window.onScreen { return true }
        if let knownDesktopWindows { return knownDesktopWindows.contains(window.id) }
        // Full-screen apps can retain off-screen, untitled title-bar surfaces at layer zero.
        return window.hasTitle || window.bounds.height > 40
    }
    return candidates.count == 1 && candidates[0].id == target && candidates[0].onScreen
}

public func matchingWindowIndex(bounds: CGRect, title: String, candidates: [(bounds: CGRect, title: String)], tolerance: CGFloat = 3) -> Int? {
    let matches = candidates.indices.filter { index in
        let other = candidates[index].bounds
        return abs(bounds.minX - other.minX) <= tolerance && abs(bounds.minY - other.minY) <= tolerance &&
            abs(bounds.width - other.width) <= tolerance && abs(bounds.height - other.height) <= tolerance
    }
    let exactTitles = matches.filter { candidates[$0].title == title }
    if !title.isEmpty { return exactTitles.count == 1 ? exactTitles.first : nil }
    return matches.count == 1 ? matches.first : nil
}
