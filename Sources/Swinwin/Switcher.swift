import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwitcherCore

@MainActor
final class Switcher {
    private final class Session {
        let modifier: CGEventFlags
        let display: Display
        let model: OverlayModel
        var selection: Selection<CGWindowID>

        init(modifier: CGEventFlags, display: Display, model: OverlayModel, selection: Selection<CGWindowID>) {
            self.modifier = modifier
            self.display = display
            self.model = model
            self.selection = selection
        }
    }

    private let settings: Settings
    private struct WindowIdentity: Hashable {
        let pid: pid_t
        let id: CGWindowID
    }

    private let overlay = Overlay()
    private var windowOrder = StableWindowOrder<WindowIdentity>()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var session: Session?
    private var showTask: Task<Void, Never>?
    private var swallowedKeys = Set<Int64>()
    private let focusQueue = DispatchQueue(label: "swinwin.resolve-focus", qos: .userInitiated)
    private var pendingFocus: UUID?

    init(settings: Settings) { self.settings = settings }

    func refresh() {
        settings.refreshPermissions()
        guard settings.accessibility else { stop(); return }
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
        } else {
            stop()
            let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let switcher = Unmanaged<Switcher>.fromOpaque(context).takeUnretainedValue()
                // This event tap is installed only on the main run loop.
                return MainActor.assumeIsolated {
                    switcher.handle(type, event: event) ? nil : Unmanaged.passUnretained(event)
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
            tap = newTap
            source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
            if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
            CGEvent.tapEnable(tap: newTap, enable: true)
        }
        settings.setKeyboardActive(tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false)
    }

    func stop() {
        cancel()
        swallowedKeys.removeAll()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        settings.setKeyboardActive(false)
    }

    func cancel() {
        pendingFocus = nil
        finish(commit: false, fade: false)
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            cancel()
            swallowedKeys.removeAll()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .flagsChanged {
            if let session, !event.flags.contains(session.modifier) { finish(commit: true) }
            return false
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp { return swallowedKeys.remove(key) != nil }
        guard type == .keyDown else { return false }
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !repeating { swallowedKeys.remove(key) }
        // Recover if macOS did not deliver the release event (for example after a system modal).
        if let session, !event.flags.contains(session.modifier) { cancel() }
        let direction = settings.preferences.reverseWithShift && event.flags.contains(.maskShift) ? -1 : 1
        if let session {
            switch Int(key) {
            case kVK_Tab: advance(session, direction: direction)
            case kVK_LeftArrow: advance(session, direction: -1)
            case kVK_RightArrow: advance(session, direction: 1)
            case kVK_Escape: finish(commit: false)
            default: return false
            }
        } else {
            if repeating && swallowedKeys.contains(key) { return true }
            guard !repeating, key == Int64(kVK_Tab) else { return false }
            let modifiers = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl])
            let all = modifiers == .maskCommand && settings.preferences.allWindows
            let current = modifiers == .maskAlternate && settings.preferences.currentApp
            guard all || current, begin(modifier: modifiers, currentAppOnly: current, direction: direction) else { return false }
        }
        swallowedKeys.insert(key)
        return true
    }

    private func begin(modifier: CGEventFlags, currentAppOnly: Bool, direction: Int) -> Bool {
        let preferences = settings.preferences
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if currentAppOnly && (frontPID == nil || frontPID == ProcessInfo.processInfo.processIdentifier) { return false }
        let displays = NSScreen.screens.map { Display(screen: $0) }
        let visibleWindows = WindowAccess.windows(displays: displays)
        // Use the live z-order only to identify the front window, never to reorder known cards.
        let front = visibleWindows.first { $0.pid == frontPID }
        let windows = windowOrder.sort(visibleWindows) { WindowIdentity(pid: $0.pid, id: $0.id) }
        let location = NSEvent.mouseLocation
        let pointer = displays.first { $0.screen.frame.contains(location) }?.id
        let primary = displays.first { $0.id == CGMainDisplayID() }?.id ?? displays.first?.id
        let base = ScreenPlacement.active.resolve(active: front?.displayID, pointer: pointer, primary: primary)
        guard let destination = preferences.placement.resolve(active: front?.displayID, pointer: pointer, primary: primary),
              let display = displays.first(where: { $0.id == destination }) else { return false }
        let candidates = eligibleWindows(windows, application: currentAppOnly ? frontPID : nil, baseScreen: base,
                                         includeOtherScreens: preferences.otherScreens, appOf: { $0.pid }, screenOf: { $0.displayID })
        guard let selection = Selection(candidates: candidates.map(\.id), current: front?.id, direction: direction) else { return false }
        let cardWidth = min(max(120, preferences.thumbnailWidth), 280, max(72, display.screen.visibleFrame.width - 48))
        let model = OverlayModel(windows: candidates, selected: selection.selected, cardWidth: cardWidth,
                                 showIcons: preferences.largeIcons, highQuality: preferences.highQuality)
        let newSession = Session(modifier: modifier, display: display, model: model, selection: selection)
        model.onClick = { [weak self, weak newSession] id in
            guard let self, let newSession, self.session === newSession else { return }
            self.finish(commit: true, chosen: id)
        }
        pendingFocus = nil
        session = newSession
        let delay = min(max(preferences.delay, 0), 1000)
        showTask = Task { [weak self, weak newSession] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled, let self, let newSession, self.session === newSession else { return }
            self.overlay.show(newSession.model, on: newSession.display.screen, appearance: preferences.appearance,
                              capture: self.settings.screenRecording)
        }
        return true
    }

    private func advance(_ session: Session, direction: Int) {
        session.selection.advance(direction)
        session.model.selected = session.selection.selected
    }

    private func finish(commit: Bool, chosen: CGWindowID? = nil, fade: Bool = true) {
        guard let session else { return }
        self.session = nil
        showTask?.cancel()
        showTask = nil
        session.model.stop()
        overlay.hide(fade: fade && settings.preferences.fadeOut)
        let id = chosen ?? session.selection.selected
        guard commit, let window = session.model.windows.first(where: { $0.id == id }) else { return }
        let ticket = UUID()
        pendingFocus = ticket
        let pid = window.pid
        // AX lookups can block on an unresponsive app. Never perform them inside the event tap.
        focusQueue.async { [weak self] in
            let resolved = WindowAccess.resolveFocus(id: id, pid: pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingFocus == ticket else { return }
                self.pendingFocus = nil
                if WindowAccess.focus(window, resolved: resolved) {
                    self.windowOrder.promote(WindowIdentity(pid: pid, id: id))
                }
            }
        }
    }
}
