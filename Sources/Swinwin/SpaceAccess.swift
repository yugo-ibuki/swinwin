import AppKit
import Carbon
import OSLog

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
    private typealias ProcessNumber = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias FrontWindow = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError

    private struct API {
        let connection: Connection
        let copyDisplays: CopyDisplays
        let copyWindows: CopyWindows
        let processNumber: ProcessNumber
        let frontWindow: FrontWindow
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
                   processNumber: unsafeBitCast(processNumber, to: ProcessNumber.self),
                   frontWindow: unsafeBitCast(frontWindow, to: FrontWindow.self))
    }()

    static var isAvailable: Bool { api != nil }

    static func snapshot() -> Snapshot? {
        guard let api, let displays = api.copyDisplays(api.connection())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let desktops: [Desktop] = displays.flatMap { display -> [Desktop] in
            guard let name = display["Display Identifier"] as? String,
                  let active = (display["Current Space"] as? [String: Any])?["id64"] as? NSNumber,
                  let spaces = display["Spaces"] as? [[String: Any]] else { return [] }
            var number = 0
            return spaces.compactMap { space in
                guard let id = (space["id64"] as? NSNumber)?.uint64Value else { return nil }
                let isDesktop = (space["type"] as? NSNumber)?.intValue == 0
                let current = active.uint64Value == id
                if isDesktop { number += 1 }
                // Allow the active full-screen Space as the starting page, but don't offer inactive full-screen ones yet.
                guard isDesktop || current else { return nil }
                return Desktop(id: id, display: name, number: isDesktop ? number : nil, current: current)
            }
        }
        guard desktops.contains(where: \.current) else { return nil }
        var windows: [UInt64: Set<CGWindowID>] = [:]
        for desktop in desktops where !desktop.current {
            windows[desktop.id] = windowIDs(in: desktop.id, api: api)
        }
        return Snapshot(desktops: desktops, windows: windows)
    }

    static func displayUUID(_ displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String
    }

    @MainActor
    static func requestFocus(_ window: WindowInfo, in desktop: UInt64) -> Bool {
        guard let api, !window.owner.isTerminated, WindowAccess.isLive(window, onScreenOnly: false),
              windowIDs(in: desktop, api: api).contains(window.id) else { return false }
        var number = ProcessSerialNumber()
        guard api.processNumber(window.pid, &number) == 0 else { return false }
        // A user-initiated foreground request for a specific window lets macOS switch to its Space.
        let result = api.frontWindow(&number, window.id, 0x200)
        if result != .success { logger.info("Cross-Space foreground request returned \(result.rawValue)") }
        return result == .success
    }

    private static func windowIDs(in desktop: UInt64, api: API) -> Set<CGWindowID> {
        var setTags = 0, clearTags = 0
        // Default options omit minimized and other hidden WindowServer surfaces.
        let raw = api.copyWindows(api.connection(), 0, [NSNumber(value: desktop)] as CFArray, 0, &setTags, &clearTags)
        return Set(raw?.takeRetainedValue() as? [CGWindowID] ?? [])
    }
}
