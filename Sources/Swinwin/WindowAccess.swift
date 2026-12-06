import AppKit
import ApplicationServices
import OSLog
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
    private static let logger = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "focus")

    struct FocusTarget {
        let app: AXUIElement
        let window: AXUIElement
        // Only a match made without a window ID needs its geometry and title revalidated.
        let fingerprint: (bounds: CGRect, title: String)?
    }

    private typealias GetWindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    // AX has no public API to map an AX window to its WindowServer ID. Resolve this optional
    // symbol at runtime so the conservative public-API fallback still works if it is unavailable.
    private static let getWindowID: GetWindowID? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowID.self)
    }()

    struct WindowRecord: Sendable {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
        let title: String
        let displayID: CGDirectDisplayID
    }

    static func records(screens: [(id: CGDirectDisplayID, bounds: CGRect)], offSpaceIDs: Set<CGWindowID>? = nil) -> [WindowRecord] {
        if offSpaceIDs?.isEmpty == true { return [] }
        return windowRows(scope: offSpaceIDs == nil ? .optionOnScreenOnly : .optionAll).compactMap { row in
            guard let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  offSpaceIDs?.contains(id) ?? true,
                  let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let bounds = bounds(of: row), bounds.width >= 48, bounds.height >= 36,
                  let displayID = screenContaining(bounds, in: screens) else { return nil }
            return WindowRecord(id: id, pid: pid, bounds: bounds, title: row[kCGWindowName as String] as? String ?? "", displayID: displayID)
        }
    }

    @MainActor
    static func windows(from records: [WindowRecord]) -> [WindowInfo] {
        var owners: [pid_t: NSRunningApplication] = [:]
        for pid in Set(records.map(\.pid)) {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited, !app.isHidden {
                owners[pid] = app
            }
        }
        return records.compactMap { row in
            guard let owner = owners[row.pid] else { return nil }
            return WindowInfo(id: row.id, pid: row.pid, bounds: row.bounds, title: row.title,
                              appName: owner.localizedName ?? "Window", displayID: row.displayID, owner: owner)
        }
    }

    static func isLive(_ target: WindowInfo, onScreenOnly: Bool) -> Bool {
        let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, target.id) as? [[String: Any]] ?? []
        return rows.contains { row in
            (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == target.id &&
            (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid &&
            (!onScreenOnly || ((row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false))
        }
    }

    static func focusedWindowID(pid: pid_t) -> CGWindowID? {
        guard AXIsProcessTrusted(), let getWindowID else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.10)
        guard let focused = attribute(app, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let window = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.10)
        var id = kCGNullWindowID
        return getWindowID(window, &id) == .success && id != kCGNullWindowID ? id : nil
    }

    static func resolveFocus(id: CGWindowID, pid: pid_t, allowGeometryFallback: Bool = true) -> FocusTarget? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let axWindows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var unidentified: [AXUIElement] = []
        for window in axWindows {
            AXUIElementSetMessagingTimeout(window, 0.15)
            var windowID = kCGNullWindowID
            if let getWindowID, getWindowID(window, &windowID) == .success, windowID != kCGNullWindowID {
                if windowID == id { return FocusTarget(app: app, window: window, fingerprint: nil) }
            } else {
                unidentified.append(window)
            }
        }

        // ID matches are checked for visibility at focus time. Only the geometry fallback
        // needs an additional inventory during resolution to rule out ambiguous siblings.
        guard allowGeometryFallback, !unidentified.isEmpty else { return nil }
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

        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute] as CFArray
        let windows = unidentified.compactMap { window -> (AXUIElement, CGRect, String)? in
            var rawValues: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(window, names, [], &rawValues)
            guard result == .success, let values = rawValues as? [CFTypeRef], values.count == 3,
                  let position: CGPoint = value(values[0], .cgPoint, initial: .zero),
                  let size: CGSize = value(values[1], .cgSize, initial: .zero) else { return nil }
            return (window, CGRect(origin: position, size: size), values[2] as? String ?? "")
        }
        guard let index = matchingWindowIndex(bounds: liveBounds, title: liveTitle,
                                              candidates: windows.map { (bounds: $0.1, title: $0.2) }) else { return nil }
        return FocusTarget(app: app, window: windows[index].0, fingerprint: (liveBounds, liveTitle))
    }

    static func coverage(id: CGWindowID, pid: pid_t) -> WindowCoverage {
        let rows = windowRows().compactMap { row -> CoverageWindow? in
            guard let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let bounds = bounds(of: row) else { return nil }
            return CoverageWindow(id: id, pid: pid, layer: layer, alpha: (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1, bounds: bounds)
        }
        return windowCoverage(of: id, pid: pid, in: rows)
    }

    @MainActor
    static func repairCoveredWindow(_ target: WindowInfo, resolved: FocusTarget?) {
        if let resolved, raiseExactVisibleWindow(target, resolved: resolved) { return }
        // Rex and other apps may not implement AXRaise. Only activate the app if
        // the existing all-Space check proves there is no other eligible window.
        _ = activateSingleWindow(target, reason: "focused window remained covered")
    }

    @discardableResult
    @MainActor
    static func raiseExactVisibleWindow(_ target: WindowInfo, resolved: FocusTarget) -> Bool {
        // Never repair via a geometry/title guess or activate the app as a whole.
        guard resolved.fingerprint == nil, !target.owner.isTerminated, isLive(target, onScreenOnly: true) else { return false }
        AXUIElementSetMessagingTimeout(resolved.window, 0.05)
        let result = AXUIElementPerformAction(resolved.window, kAXRaiseAction as CFString)
        logger.info("Targeted AXRaise repair (window \(target.id), pid \(target.pid)): result=\(result.rawValue)")
        return result == .success
    }

    enum FocusRequestResult: Equatable {
        case rejected
        case requested
        case requestedByIDAfterAXFailure
        case activatedAfterUnsupportedRaise
    }

    @MainActor
    static func requestFocusByID(_ target: WindowInfo) -> Bool {
        AXIsProcessTrusted() && SpaceAccess.requestVisibleFocus(target)
    }

    @MainActor
    static func focus(_ target: WindowInfo, resolved: FocusTarget?) -> FocusRequestResult {
        guard AXIsProcessTrusted(), !target.owner.isTerminated else { return .rejected }
        let rows = windowRows()
        guard let live = rows.first(where: { row in
            (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == target.id &&
            (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid
        }) else { return .rejected }
        let validated: FocusTarget?
        if let fingerprint = resolved?.fingerprint,
           bounds(of: live) != fingerprint.bounds || (live[kCGWindowName as String] as? String ?? "") != fingerprint.title {
            validated = nil
        } else {
            validated = resolved
        }
        // AXFrontmost and app activation can also bring sibling windows forward on other displays.
        // When that is possible, use the exact window ID and never fall back to app-wide activation.
        if hasSiblingOnAnotherDisplay(target, live: live, rows: rows) {
            return focusByWindowID(target, resolved: validated) ? .requested : .rejected
        }
        guard let resolved = validated else {
            return focusFallback(target, resolved: nil, reason: resolved == nil ? "AX window not found" : "AX window changed")
        }
        let window = resolved.window
        let clock = ContinuousClock(), raisedAt = clock.now
        let raise = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard raise == .success else {
            logger.info("AXRaise for window \(target.id) returned \(raise.rawValue) after \(raisedAt.duration(to: clock.now), privacy: .public)")
            if raise == .attributeUnsupported || raise == .actionUnsupported {
                if activateSingleWindow(target, reason: "AXRaise unsupported") { return .activatedAfterUnsupportedRaise }
                return focusByWindowID(target, resolved: resolved) ? .requestedByIDAfterAXFailure : .rejected
            }
            return focusFallback(target, resolved: resolved, reason: "AXRaise returned \(raise.rawValue)")
        }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        if !target.owner.isActive {
            if AXUIElementSetAttributeValue(resolved.app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
                guard target.owner.activate() else { return .rejected }
            }
        }
        AXUIElementSetAttributeValue(resolved.app, kAXFocusedWindowAttribute as CFString, window)
        return .requested
    }

    @MainActor
    private static func hasSiblingOnAnotherDisplay(_ target: WindowInfo, live: [String: Any], rows: [[String: Any]]) -> Bool {
        let screens = NSScreen.screens.map { Display(screen: $0) }.map { (id: $0.id, bounds: $0.bounds) }
        guard screens.count > 1 else { return false }
        let display = bounds(of: live).flatMap { screenContaining($0, in: screens) } ?? target.displayID
        return rows.contains { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid,
                  (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value != target.id,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let frame = bounds(of: row), frame.width >= 48, frame.height >= 36,
                  let siblingDisplay = screenContaining(frame, in: screens) else { return false }
            return siblingDisplay != display
        }
    }

    @MainActor
    private static func focusFallback(_ target: WindowInfo, resolved: FocusTarget?, reason: String) -> FocusRequestResult {
        if activateSingleWindow(target, reason: reason) { return .requested }
        return focusByWindowID(target, resolved: resolved) ? .requestedByIDAfterAXFailure : .rejected
    }

    @MainActor
    private static func focusByWindowID(_ target: WindowInfo, resolved: FocusTarget?) -> Bool {
        guard SpaceAccess.requestVisibleFocus(target) else { return false }
        if let resolved {
            AXUIElementSetAttributeValue(resolved.window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(resolved.app, kAXFocusedWindowAttribute as CFString, resolved.window)
        }
        return true
    }

    /// Some apps expose a normal WindowServer window but no usable AXRaise action. Do not
    /// activate the entire app if doing so might pick another window (including another Space).
    @MainActor
    static func activateSingleWindow(_ target: WindowInfo, reason: String) -> Bool {
        guard AXIsProcessTrusted(), !target.owner.isTerminated else { return false }
        let clock = ContinuousClock(), started = clock.now
        let desktopIDs = SpaceAccess.desktopWindowIDs()
        let scoped = desktopIDs.flatMap { scopedActivationRows(for: target.id, desktopIDs: $0) }
        let rows = scoped ?? windowRows(scope: .optionAll)
        let windows = rows.compactMap { row -> (id: CGWindowID, bounds: CGRect, onScreen: Bool, hasTitle: Bool)? in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = bounds(of: row) else { return nil }
            let onScreen = (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let hasTitle = !(row[kCGWindowName as String] as? String ?? "").isEmpty
            return (id, bounds, onScreen, hasTitle)
        }
        let collected = clock.now
        let bundle = target.owner.bundleIdentifier ?? "unknown"
        let isUnique = canActivateSingleWindow(target.id, among: windows, desktopWindows: desktopIDs)
        guard isUnique, !target.owner.isTerminated, isLive(target, onScreenOnly: true) else {
            logger.info("App activation unavailable for \(bundle, privacy: .public): \(reason, privacy: .public); no unique visible window")
            return false
        }
        let validated = clock.now
        let activated = target.owner.activate(options: [])
        logger.info("Single-window activation for \(bundle, privacy: .public): \(reason, privacy: .public); scoped=\(scoped != nil); inventory=\(started.duration(to: collected), privacy: .public); checks=\(collected.duration(to: validated), privacy: .public); activate=\(validated.duration(to: clock.now), privacy: .public); requested=\(activated)")
        return activated
    }

    // With corroborated desktop membership, canActivateSingleWindow considers every
    // on-screen row plus off-screen members of that set; other surfaces cannot count.
    // Fetch exactly that union without requesting metadata for thousands of hidden surfaces.
    private static func scopedActivationRows(for target: CGWindowID, desktopIDs: Set<CGWindowID>) -> [[String: Any]]? {
        guard desktopIDs.contains(target),
              let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] else { return nil }
        let key = kCGWindowNumber as String
        let visibleIDs = Set(visible.compactMap { $0[key] as? CGWindowID })
        guard visibleIDs.count == visible.count, visibleIDs.contains(target) else { return nil }
        let remaining = desktopIDs.subtracting(visibleIDs)
        guard !remaining.isEmpty else { return visible }
        // CGWindowListCreateDescriptionFromArray expects raw CGWindowID values, not CFNumbers.
        guard let rawIDs = CFArrayCreateMutable(nil, remaining.count, nil) else { return nil }
        for id in remaining { CFArrayAppendValue(rawIDs, UnsafeRawPointer(bitPattern: UInt(id))) }
        guard let off = CGWindowListCreateDescriptionFromArray(rawIDs) as? [[String: Any]],
              Set(off.compactMap { $0[key] as? CGWindowID }) == remaining else { return nil }
        return visible + off
    }

    private static func windowRows(scope: CGWindowListOption = .optionOnScreenOnly) -> [[String: Any]] {
        CGWindowListCopyWindowInfo([scope, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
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
