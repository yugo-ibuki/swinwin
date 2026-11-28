import AppKit
import ApplicationServices
import OSLog
import SwitcherCore

/// Pointer-independent Space selection through the Dock's Mission Control accessibility tree.
@MainActor
struct MissionControlAccess {
    private typealias DockNotification = @convention(c) (CFString, Int32) -> CGError
    private static let notify: DockNotification? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(symbol, to: DockNotification.self)
    }()
    private static let logger = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "spaces")

    static func select(_ window: WindowInfo, desktop: UInt64, displayID: CGDirectDisplayID,
                       stillRequested: () -> Bool) async -> Bool {
        guard stillRequested(), let notify, SpaceAccess.missionControlRoute(window, desktop: desktop, displayID: displayID) != nil,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return false }
        let dockAX = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockAX, 0.12)
        let wasOpen = group("mc", under: dockAX) != nil
        let toggle = "com.apple.expose.awake" as CFString
        if !wasOpen, notify(toggle, 0) != .success { return false }
        var pressed = false
        defer {
            // Close only Mission Control opened by this request, and never on top of a newer action.
            if !wasOpen, !pressed, stillRequested(), group("mc", under: dockAX) != nil { _ = notify(toggle, 0) }
        }

        if !wasOpen { try? await Task.sleep(for: .milliseconds(300)) }
        for _ in 0..<14 {
            guard stillRequested() else { return false }
            if SpaceAccess.isCurrent(desktop) { return true }
            guard let route = SpaceAccess.missionControlRoute(window, desktop: desktop, displayID: displayID) else { return false }
            if let root = group("mc", under: dockAX),
               let display = children(of: root).first(where: { element in
                   identifier(of: element) == "mc.display" && (attribute("AXDisplayID", of: element) as? NSNumber)?.uint32Value == route.display
               }),
               let spaces = group("mc.spaces", under: display), let list = group("mc.spaces.list", under: spaces) {
                let thumbnails = children(of: list)
                if let index = missionControlIndex(for: desktop, spaces: route.spaces, thumbnailCount: thumbnails.count) {
                    let thumbnail = thumbnails[index]
                    var actions: CFArray?
                    if AXUIElementCopyActionNames(thumbnail, &actions) == .success,
                       (actions as? [String])?.contains(kAXPressAction) == true {
                        let result = AXUIElementPerformAction(thumbnail, kAXPressAction as CFString)
                        logger.info("Mission Control selection on display \(route.display), Space \(desktop): \(result.rawValue)")
                        pressed = result == .success
                        if pressed { return true }
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(65))
        }
        logger.info("Mission Control did not expose a matching thumbnail for Space \(desktop)")
        return false
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
    }

    private static func identifier(of element: AXUIElement) -> String? {
        attribute(kAXIdentifierAttribute, of: element) as? String
    }

    private static func group(_ id: String, under element: AXUIElement) -> AXUIElement? {
        children(of: element).first { identifier(of: $0) == id }
    }
}
