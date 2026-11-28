import AppKit
import ApplicationServices
import SwitcherCore

struct Display {
    let screen: NSScreen
    var id: CGDirectDisplayID { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID() }
    var bounds: CGRect { CGDisplayBounds(id) }
}

struct WindowInfo: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let title: String
    let appName: String
    let displayID: CGDirectDisplayID
    let owner: NSRunningApplication

    var label: String { title.isEmpty ? appName : title }
}

struct WindowAccess {
    struct FocusTarget {
        let app: AXUIElement
        let window: AXUIElement
        let bounds: CGRect
        let title: String
    }

    @MainActor
    static func windows(displays: [Display]) -> [WindowInfo] {
        let screens = displays.map { (id: $0.id, bounds: $0.bounds) }
        var apps: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited {
            apps[app.processIdentifier] = app
        }
        return windowRows().compactMap { row in
            guard let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ProcessInfo.processInfo.processIdentifier, let app = apps[pid], !app.isHidden,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let bounds = bounds(of: row), bounds.width >= 48, bounds.height >= 36,
                  let displayID = screenContaining(bounds, in: screens) else { return nil }
            return WindowInfo(id: id, pid: pid, bounds: bounds, title: row[kCGWindowName as String] as? String ?? "",
                              appName: app.localizedName ?? "Window", displayID: displayID, owner: app)
        }
    }

    static func resolveFocus(id: CGWindowID, pid: pid_t) -> FocusTarget? {
        guard AXIsProcessTrusted() else { return nil }
        let rows = windowRows().filter { (row: [String: Any]) in
            (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
            (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
        }
        guard let live = rows.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
              let liveBounds = bounds(of: live) else { return nil }
        let liveTitle = live[kCGWindowName as String] as? String ?? ""
        let siblings = rows.compactMap { row -> (bounds: CGRect, title: String)? in
            guard let bounds = bounds(of: row) else { return nil }
            return (bounds, row[kCGWindowName as String] as? String ?? "")
        }
        guard matchingWindowIndex(bounds: liveBounds, title: liveTitle, candidates: siblings) != nil else { return nil }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute] as CFArray
        let windows = (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap { window -> (AXUIElement, CGRect, String)? in
            AXUIElementSetMessagingTimeout(window, 0.15)
            var rawValues: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(window, names, [], &rawValues)
            guard result == .success, let values = rawValues as? [CFTypeRef], values.count == 3,
                  let position: CGPoint = value(values[0], .cgPoint, initial: .zero),
                  let size: CGSize = value(values[1], .cgSize, initial: .zero) else { return nil }
            return (window, CGRect(origin: position, size: size), values[2] as? String ?? "")
        }
        guard let index = matchingWindowIndex(bounds: liveBounds, title: liveTitle,
                                              candidates: windows.map { (bounds: $0.1, title: $0.2) }) else { return nil }
        return FocusTarget(app: app, window: windows[index].0, bounds: liveBounds, title: liveTitle)
    }

    @MainActor
    static func focus(_ target: WindowInfo, resolved: FocusTarget) {
        guard !target.owner.isTerminated, windowRows().contains(where: { row in
            (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == target.id &&
            (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid &&
            bounds(of: row) == resolved.bounds && (row[kCGWindowName as String] as? String ?? "") == resolved.title
        }) else { return }
        let window = resolved.window
        // Don't activate the app when the target disappeared or did not accept a raise.
        guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else { return }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        if !target.owner.isActive {
            if AXUIElementSetAttributeValue(resolved.app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
                target.owner.activate()
            }
        }
        AXUIElementSetAttributeValue(resolved.app, kAXFocusedWindowAttribute as CFString, window)
    }

    private static func windowRows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private static func bounds(of row: [String: Any]) -> CGRect? {
        guard let value = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: value as CFDictionary)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func value<T>(_ result: CFTypeRef, _ type: AXValueType, initial: T) -> T? {
        guard CFGetTypeID(result) == AXValueGetTypeID() else { return nil }
        var value = initial
        let axValue = unsafeDowncast(result, to: AXValue.self)
        return withUnsafeMutablePointer(to: &value) { AXValueGetValue(axValue, type, $0) } ? value : nil
    }
}
