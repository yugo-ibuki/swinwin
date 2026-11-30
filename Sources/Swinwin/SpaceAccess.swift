import AppKit
import Carbon
import OSLog
import SwitcherCore

/// macOS has no public API for enumerating Mission Control desktops or targeting an off-Space window.
/// Load only the functions needed for the opt-in feature; do not change Space or window membership.
struct SpaceAccess {
    struct Desktop: Sendable {
        let id: UInt64
        let display: String
        let number: Int?
        let current: Bool
    }

    struct Snapshot: Sendable {
        let desktops: [Desktop]
        let windows: [UInt64: Set<CGWindowID>]
    }

    private typealias Connection = @convention(c) () -> UInt32
    private typealias CopyDisplays = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias CopyWindows = @convention(c) (UInt32, Int, CFArray, Int, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>) -> Unmanaged<CFArray>?
    private typealias CopyWindowSpaces = @convention(c) (UInt32, Int, CFArray) -> Unmanaged<CFArray>?
    private typealias ProcessNumber = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias FrontWindow = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias PostEventRecord = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError

    private struct API {
        let connection: Connection
        let copyDisplays: CopyDisplays
        let copyWindows: CopyWindows
        let copyWindowSpaces: CopyWindowSpaces?
        let processNumber: ProcessNumber
        let frontWindow: FrontWindow
        let postEventRecord: PostEventRecord?
    }

    private static let logger = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "spaces")
    private static let api: API? = {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL),
              let hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY | RTLD_LOCAL),
              let connection = dlsym(sky, "SLSMainConnectionID"),
              let copyDisplays = dlsym(sky, "SLSCopyManagedDisplaySpaces"),
              let copyWindows = dlsym(sky, "SLSCopyWindowsWithOptionsAndTags"),
              let processNumber = dlsym(hi, "GetProcessForPID"),
              let frontWindow = dlsym(sky, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return API(connection: unsafeBitCast(connection, to: Connection.self),
                   copyDisplays: unsafeBitCast(copyDisplays, to: CopyDisplays.self),
                   copyWindows: unsafeBitCast(copyWindows, to: CopyWindows.self),
                   copyWindowSpaces: dlsym(sky, "CGSCopySpacesForWindows").map { unsafeBitCast($0, to: CopyWindowSpaces.self) },
                   processNumber: unsafeBitCast(processNumber, to: ProcessNumber.self),
                   frontWindow: unsafeBitCast(frontWindow, to: FrontWindow.self),
                   postEventRecord: dlsym(sky, "SLPSPostEventRecordTo").map { unsafeBitCast($0, to: PostEventRecord.self) })
    }()

    static var isAvailable: Bool { api != nil }

    private static func readDesktops() -> [Desktop] {
        guard let api, let displays = api.copyDisplays(api.connection())?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return displays.flatMap { display -> [Desktop] in
            guard let name = display["Display Identifier"] as? String,
                  let active = (display["Current Space"] as? [String: Any])?["id64"] as? NSNumber,
                  let spaces = display["Spaces"] as? [[String: Any]] else { return [] }
            var number = 0
            return spaces.compactMap { space in
                guard let id = (space["id64"] as? NSNumber)?.uint64Value else { return nil }
                let isDesktop = (space["type"] as? NSNumber)?.intValue == 0
                let current = active.uint64Value == id
                if isDesktop { number += 1 }
                return Desktop(id: id, display: name, number: isDesktop ? number : nil, current: current)
            }
        }
    }

    static func snapshot() -> Snapshot? {
        guard let api else { return nil }
        // Inactive full-screen Spaces are only used for routing through Mission Control's real order.
        let desktops = readDesktops().filter { $0.number != nil || $0.current }
        guard desktops.contains(where: \.current) else { return nil }
        var windows: [UInt64: Set<CGWindowID>] = [:]
        for desktop in desktops where !desktop.current {
            windows[desktop.id] = windowIDs(in: desktop.id, api: api)
        }
        return Snapshot(desktops: desktops, windows: windows)
    }

    /// The on-screen window list may not reflect Space placement after a display change.
    /// Ask SkyLight about just the committed ID, not every candidate.
    static func inactiveDesktop(containing id: CGWindowID) -> Desktop? {
        guard let api, let copy = api.copyWindowSpaces,
              let membership = copy(api.connection(), 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [UInt64],
              !membership.isEmpty else { return nil }
        let topology = readDesktops()
        guard let space = inactiveDesktopForWindow(in: Set(membership),
                                                  desktops: Set(topology.filter { $0.number != nil }.map(\.id)),
                                                  current: Set(topology.filter(\.current).map(\.id))) else { return nil }
        return topology.first { $0.id == space }
    }

    static func displayUUID(_ displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String
    }

    @MainActor
    static func requestFocus(_ window: WindowInfo, in desktop: UInt64) -> Bool {
        guard let api, !window.owner.isTerminated, WindowAccess.isLive(window, onScreenOnly: false),
              windowIDs(in: desktop, api: api).contains(window.id) else { return false }
        return frontWindow(window, api: api, route: "Cross-Space")
    }

    @MainActor
    static func requestVisibleFocus(_ window: WindowInfo) -> Bool {
        guard let api, !window.owner.isTerminated, WindowAccess.isLive(window, onScreenOnly: true) else { return false }
        return frontWindow(window, api: api, route: "Visible window", makeKey: true)
    }

    private static func frontWindow(_ window: WindowInfo, api: API, route: String, makeKey: Bool = false) -> Bool {
        var number = ProcessSerialNumber()
        guard api.processNumber(window.pid, &number) == 0 else { return false }
        // Request foregrounding for this window ID, not all of the application's windows.
        let result = api.frontWindow(&number, window.id, 0x200)
        logger.info("\(route, privacy: .public) foreground request returned \(result.rawValue)")
        guard result == .success else { return false }
        if makeKey, let post = api.postEventRecord { requestKeyWindow(window.id, process: &number, post: post) }
        return true
    }

    /// Foregrounding by ID does not necessarily make the window key. Send a balanced pair
    /// directly to the selected process/window, outside its content and without moving the pointer.
    /// Record layout: https://github.com/lwouis/alt-tab-macos/blob/master/src/macos/api-wrappers/WindowFocusEventSpecs.md
    private static func requestKeyWindow(_ id: CGWindowID, process: inout ProcessSerialNumber, post: PostEventRecord) {
        var record = [UInt8](repeating: 0, count: 256)
        record.withUnsafeMutableBytes { bytes in
            bytes[4] = 248 // Declared length; the backing buffer includes read padding.
            bytes[58] = 16
            let outside = CGPoint(x: 300_000, y: 300_000)
            bytes.storeBytes(of: outside, toByteOffset: 16, as: CGPoint.self)
            bytes.storeBytes(of: outside, toByteOffset: 32, as: CGPoint.self)
            bytes.storeBytes(of: id, toByteOffset: 60, as: CGWindowID.self)
            let payload = bytes.bindMemory(to: UInt8.self).baseAddress!
            bytes[8] = 1
            let down = post(&process, payload)
            bytes[8] = 2
            let up = post(&process, payload)
            logger.info("Key-window request for \(id): down=\(down.rawValue) up=\(up.rawValue)")
        }
    }

    static func isCurrent(_ space: UInt64) -> Bool {
        readDesktops().contains { $0.id == space && $0.current }
    }

    static func currentSpace(onDisplayOf space: UInt64) -> UInt64? {
        let desktops = readDesktops()
        guard let display = desktops.first(where: { $0.id == space })?.display else { return nil }
        return desktops.first(where: { $0.display == display && $0.current })?.id
    }

    @MainActor
    static func missionControlRoute(_ window: WindowInfo, desktop: UInt64, displayID: CGDirectDisplayID) -> (display: CGDirectDisplayID, spaces: [UInt64])? {
        let desktops = readDesktops()
        guard let api, !window.owner.isTerminated, WindowAccess.isLive(window, onScreenOnly: false),
              let target = desktops.first(where: { $0.id == desktop }), !target.current,
              windowIDs(in: desktop, api: api).contains(window.id) else { return nil }
        let screen = target.display == "Main" ? CGMainDisplayID() : displayID
        guard target.display == "Main" || displayUUID(screen) == target.display else { return nil }
        return (screen, desktops.filter { $0.display == target.display }.map(\.id))
    }

    /// If merely foregrounding the window did not switch Spaces, ask Dock to advance one Space.
    /// Do not warp the pointer; on a split setup, confirm it is on the display Dock will navigate.
    @MainActor
    static func requestStep(_ window: WindowInfo, desktop: UInt64, displayID: CGDirectDisplayID) -> UInt64? {
        let desktops = readDesktops()
        guard let api, !window.owner.isTerminated, WindowAccess.isLive(window, onScreenOnly: false),
              let target = desktops.first(where: { $0.id == desktop }), !target.current,
              let current = desktops.first(where: { $0.display == target.display && $0.current }),
              let step = nextSpaceStep(from: current.id, toward: target.id, in: desktops.filter { $0.display == target.display }.map(\.id)),
              windowIDs(in: desktop, api: api).contains(window.id) else { return nil }
        if Set(desktops.map(\.display)).count > 1 {
            let pointer = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            guard pointer.map({ Display(screen: $0).id }) == displayID else {
                logger.info("Dock swipe skipped because the pointer is not on the destination display")
                return nil
            }
        }
        guard CGPreflightPostEventAccess(), let event = CGEvent(source: nil) else {
            logger.info("Dock swipe unavailable: no permission to post events")
            return nil
        }
        // Dock's horizontal swipe uses these undocumented CGEvent fields. Send one complete
        // gesture and wait for Mission Control to report the expected Space before sending another.
        guard let eventType = CGEventField(rawValue: 55), let hidType = CGEventField(rawValue: 110),
              let axis = CGEventField(rawValue: 123), let progress = CGEventField(rawValue: 124),
              let velocity = CGEventField(rawValue: 129), let phase = CGEventField(rawValue: 132) else { return nil }
        let sign = Double(step.direction)
        let bounds = CGDisplayBounds(displayID)
        event.location = CGPoint(x: bounds.midX, y: bounds.midY)
        event.setIntegerValueField(eventType, value: 30) // Dock gesture
        event.setIntegerValueField(hidType, value: 23) // Desktop swipe
        event.setIntegerValueField(axis, value: 1) // Horizontal
        event.setDoubleValueField(progress, value: sign)
        event.setDoubleValueField(velocity, value: 9_999 * sign)
        event.setIntegerValueField(phase, value: 1)
        event.post(tap: .cgSessionEventTap)
        event.setIntegerValueField(phase, value: 4)
        event.post(tap: .cgSessionEventTap)
        logger.info("Posted Dock swipe from Space \(current.id) toward \(step.space)")
        return step.space
    }

    static func desktopWindowIDs() -> Set<CGWindowID>? {
        guard let api else { return nil }
        let desktops = readDesktops().map(\.id)
        guard !desktops.isEmpty else { return nil }
        return windowIDs(in: desktops, api: api)
    }

    private static func windowIDs(in desktop: UInt64, api: API) -> Set<CGWindowID> {
        windowIDs(in: [desktop], api: api) ?? []
    }

    private static func windowIDs(in desktops: [UInt64], api: API) -> Set<CGWindowID>? {
        var setTags = 0, clearTags = 0
        // Default options omit minimized and other hidden WindowServer surfaces.
        let ids = desktops.map { NSNumber(value: $0) }
        guard let raw = api.copyWindows(api.connection(), 0, ids as CFArray, 0, &setTags, &clearTags),
              let windows = raw.takeRetainedValue() as? [CGWindowID] else { return nil }
        return Set(windows)
    }
}
