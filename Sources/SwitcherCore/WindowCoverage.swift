import Foundation

/// WindowServer rows arrive front to back. Ignore panels, transparent surfaces,
/// same-app siblings and windows on disjoint displays. Missing target is unknown.
public struct CoverageWindow {
    public let id: UInt32, pid: Int32, layer: Int, alpha: Double, bounds: CGRect
    public init(id: UInt32, pid: Int32, layer: Int, alpha: Double, bounds: CGRect) {
        (self.id, self.pid, self.layer, self.alpha, self.bounds) = (id, pid, layer, alpha, bounds)
    }
}

/// Windows that no other window covers, given front-to-back order. Same-app siblings count as covers here.
public func uncoveredWindows<Window>(_ windows: [Window], boundsOf: (Window) -> CGRect) -> [Window] {
    var above: [CGRect] = []
    var uncovered: [Window] = []
    for window in windows {
        let bounds = boundsOf(window)
        let isCovered = above.contains { coversVisibly($0, bounds) }
        if !isCovered { uncovered.append(window) }
        above.append(bounds)
    }
    return uncovered
}

private func coversVisibly(_ cover: CGRect, _ target: CGRect) -> Bool {
    let overlap = cover.intersection(target)
    return overlap.width >= 16 && overlap.height >= 16
}

public enum WindowCoverage: Equatable {
    case unknown, clear, covered(UInt32)
}

public func windowCoverage(of id: UInt32, pid: Int32, in rows: [CoverageWindow]) -> WindowCoverage {
    guard let index = rows.firstIndex(where: { $0.id == id && $0.pid == pid }) else { return .unknown }
    let target = rows[index].bounds
    for row in rows[..<index] where row.pid != pid && row.layer == 0 && row.alpha > 0 && row.bounds.width >= 48 && row.bounds.height >= 36 {
        if coversVisibly(row.bounds, target) { return .covered(row.id) }
    }
    return .clear
}
