import Foundation

/// Remember a capability, never the set of windows on a desktop. The caller must
/// recheck uniqueness before using the route and forget it if the request fails.
public struct RecentFocusRoute<Key: Hashable> {
    private var learned: [Key: TimeInterval] = [:]
    private let lifetime: TimeInterval
    public init(lifetime: TimeInterval = 30) { self.lifetime = lifetime }
    public mutating func record(_ key: Key, now: TimeInterval) {
        if learned.count >= 128 { learned.removeAll(keepingCapacity: true) }
        learned[key] = now
    }
    public mutating func contains(_ key: Key, now: TimeInterval) -> Bool {
        guard let start = learned[key] else { return false }
        guard now >= start && now - start < lifetime else { learned[key] = nil; return false }
        return true
    }
    public mutating func forget(_ key: Key) { learned[key] = nil }
}
