import Foundation

/// WindowServer rows arrive front to back. Ignore panels, transparent surfaces,
/// same-app siblings and windows on disjoint displays. Missing target is unknown.
public struct CoverageWindow {
    public let id: UInt32, pid: Int32, layer: Int, alpha: Double, bounds: CGRect
    public init(id: UInt32, pid: Int32, layer: Int, alpha: Double, bounds: CGRect) {
        (self.id, self.pid, self.layer, self.alpha, self.bounds) = (id, pid, layer, alpha, bounds)
    }
}

public enum WindowCoverage: Equatable {
    case unknown, clear, covered(UInt32)
}

public func windowCoverage(of id: UInt32, pid: Int32, in rows: [CoverageWindow]) -> WindowCoverage {
    guard let index = rows.firstIndex(where: { $0.id == id && $0.pid == pid }) else { return .unknown }
    let target = rows[index].bounds
    for row in rows[..<index] where row.pid != pid && row.layer == 0 && row.alpha > 0 && row.bounds.width >= 48 && row.bounds.height >= 36 {
        let overlap = row.bounds.intersection(target)
        if overlap.width >= 16 && overlap.height >= 16 { return .covered(row.id) }
    }
    return .clear
}
