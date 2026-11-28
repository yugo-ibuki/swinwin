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

public struct Selection<ID: Equatable> {
    public let candidates: [ID]
    public private(set) var index: Int
    public var selected: ID { candidates[index] }

    public init?(candidates: [ID], current: ID?, direction: Int) {
        guard !candidates.isEmpty else { return nil }
        self.candidates = candidates
        if let current, let start = candidates.firstIndex(of: current) {
            index = (start + (direction < 0 ? -1 : 1) + candidates.count) % candidates.count
        } else {
            index = direction < 0 ? candidates.count - 1 : 0
        }
    }

    public mutating func advance(_ direction: Int) {
        index = (index + (direction < 0 ? -1 : 1) + candidates.count) % candidates.count
    }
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
