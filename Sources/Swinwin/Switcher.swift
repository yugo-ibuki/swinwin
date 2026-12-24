import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog
import SwitcherCore

@MainActor
final class Switcher {
    private enum PageID: Hashable {
        case current
        case visibleDisplay(CGDirectDisplayID)
        case offSpace(UInt64, CGDirectDisplayID)

        var isOffSpace: Bool {
            if case .offSpace = self { return true }
            return false
        }
    }

    private struct Page {
        let id: PageID
        let title: String
        let windows: [WindowInfo]
        var spaceLabel: String? = nil
    }

    private enum Navigation {
        case window(Int)
        case page(Int)
        case overview(OverviewMode)
    }

    private final class Session {
        let modifier: CGEventFlags
        let currentAppOnly: Bool
        let usePages: Bool
        let display: Display
        let baseDisplay: CGDirectDisplayID?
        let displayNames: [CGDirectDisplayID: String]
        let model: OverlayModel
        /// Bounds of the windows nothing covered when the switcher opened.
        let uncoveredBounds: [CGWindowID: CGRect]
        var pager: SpacePager<PageID, CGWindowID>
        var pages: [Page]
        var loadingSpaces: Bool
        var queuedNavigation: [Navigation] = []

        init(modifier: CGEventFlags, currentAppOnly: Bool, usePages: Bool, display: Display, baseDisplay: CGDirectDisplayID?,
             displayNames: [CGDirectDisplayID: String], model: OverlayModel, uncoveredBounds: [CGWindowID: CGRect],
             current: Page, front: CGWindowID?, direction: Int, loadingSpaces: Bool) {
            self.modifier = modifier
            self.currentAppOnly = currentAppOnly
            self.usePages = usePages
            self.display = display
            self.baseDisplay = baseDisplay
            self.displayNames = displayNames
            self.model = model
            self.uncoveredBounds = uncoveredBounds
            self.pages = [current]
            self.pager = SpacePager(currentPage: current.id, windows: current.windows.map(\.id), currentWindow: front, direction: direction)
            self.loadingSpaces = loadingSpaces
        }
    }

    private let settings: Settings
    private struct WindowIdentity: Hashable {
        let pid: pid_t
        let id: CGWindowID
    }

    private struct DisplayAnchor {
        let window: WindowIdentity
        let previousDisplay: CGDirectDisplayID?
    }

    private let overlay = Overlay()
    private var displayAnchor: DisplayAnchor?
    private var pendingWindowClick: CGPoint?
    private var windowOrder = StableWindowOrder<WindowIdentity>()
    private var preferWindowID = Set<WindowIdentity>()
    private var unsupportedRaise = RecentFocusRoute<WindowIdentity>()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var session: Session?
    private var showTask: Task<Void, Never>?
    private var swallowedKeys = Set<Int64>()
    private let focusQueue = DispatchQueue(label: "swinwin.resolve-focus", qos: .userInitiated)
    private let spacesQueue = DispatchQueue(label: "swinwin.spaces", qos: .userInitiated)
    private let focusVerificationQueue = DispatchQueue(label: "swinwin.verify-focus", qos: .userInitiated)
    private var focusVerification: Task<Void, Never>?
    private let spaceLog = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "spaces")
    private let performanceLog = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "performance")
    private let inputLog = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "input")
    private var spaceTransitions = SpaceTransitionHistory<UInt64>()
    private var pendingFocus: UUID?
    private var movingBetweenSpaces = false

    init(settings: Settings) { self.settings = settings }

    func refresh() {
        let previouslyRecording = settings.screenRecording
        settings.refreshPermissions()
        if previouslyRecording && !settings.screenRecording { finish(commit: false, reason: "screen recording revoked", fade: false) }
        guard settings.accessibility else { stop(); return }
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
        } else {
            stop()
            let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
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
        overlay.configurePreviews(includeOtherSpaces: settings.screenRecording && settings.keyboardActive
                                  ? settings.preferences.otherSpaces && SpaceAccess.isAvailable : nil)
    }

    func stop() {
        cancel(reason: "switcher stopped")
        overlay.configurePreviews(includeOtherSpaces: nil)
        swallowedKeys.removeAll()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        settings.setKeyboardActive(false)
    }

    func cancel(reason: String, preserveDisplayAnchor: Bool = false) {
        invalidateFocusVerification()
        if !preserveDisplayAnchor {
            displayAnchor = nil
            pendingWindowClick = nil
        }
        if pendingFocus != nil { inputLog.info("Pending focus canceled: \(reason, privacy: .public)") }
        pendingFocus = nil
        movingBetweenSpaces = false
        finish(commit: false, reason: reason, fade: false)
    }

    func displaysChanged() {
        cancel(reason: "display configuration changed")
        // Windows and Spaces can move even when their IDs stay the same. Start the next
        // switch from a fresh inventory rather than reusing the previous layout's state.
        windowOrder = StableWindowOrder()
        preferWindowID.removeAll()
        unsupportedRaise = RecentFocusRoute()
        spaceTransitions = SpaceTransitionHistory()
        overlay.resetForDisplayChange()
        // Keep swallowed key-downs paired with their key-ups; the event tap stays installed.
        spaceLog.info("Display configuration changed; reset order, focus routes, and previews")
    }

    func activeSpaceChanged() {
        // A Space change initiated by an accepted selection should not cancel its final focus step.
        if !movingBetweenSpaces { cancel(reason: "active Space changed", preserveDisplayAnchor: true) }
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason = type == .tapDisabledByTimeout ? "event tap timeout" : "event tap disabled by user input"
            inputLog.notice("Recovering keyboard input: \(reason, privacy: .public)")
            cancel(reason: reason)
            swallowedKeys.removeAll()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            // Record the Quartz point now, but inspect the window list only after the click was delivered.
            if session == nil {
                invalidateFocusVerification()
                displayAnchor = nil
                pendingWindowClick = type == .leftMouseDown ? event.location : nil
            }
            return false
        }
        if type == .flagsChanged {
            if let session, !event.flags.contains(session.modifier) { finish(commit: true, reason: "modifier release") }
            return false
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            let wasSwallowed = swallowedKeys.remove(key) != nil
            // If the modifier event was missed, an intercepted Tab release can still confirm it is up.
            if wasSwallowed, key == Int64(kVK_Tab), let session, !event.flags.contains(session.modifier) {
                finish(commit: true, reason: "modifier already up on Tab release")
            }
            return wasSwallowed
        }
        guard type == .keyDown else { return false }
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !repeating { swallowedKeys.remove(key) }
        // Recover if macOS did not deliver the release event (for example after a system modal).
        if let session, !event.flags.contains(session.modifier) { cancel(reason: "modifier release was missed") }
        let direction = settings.preferences.reverseWithShift && event.flags.contains(.maskShift) ? -1 : 1
        if let session {
            switch Int(key) {
            case kVK_Tab: advance(session, direction: direction)
            // Like the system switcher. Avoid keys such as Q, whose shortcut is destructive if pressed just outside a session.
            case kVK_LeftArrow, kVK_ANSI_Grave: advance(session, direction: -1)
            case kVK_RightArrow: advance(session, direction: 1)
            case kVK_UpArrow, kVK_DownArrow:
                guard session.usePages else { return false }
                changePage(session, direction: key == Int64(kVK_UpArrow) ? -1 : 1)
            case kVK_ANSI_W:
                // Only consume W during the switcher; Command-W works normally everywhere else.
                if !repeating { toggleOverview(session, mode: .spaces) }
            case kVK_ANSI_A:
                // Only consume A during the switcher; Command-A works normally everywhere else.
                if !repeating { toggleOverview(session, mode: .apps) }
            case kVK_ANSI_Q:
                // Q is next to Tab. Swallow it so a slip does not quit the frontmost app.
                break
            case kVK_Escape: finish(commit: false, reason: "Escape")
            default: return false
            }
        } else {
            if repeating && swallowedKeys.contains(key) { return true }
            guard !repeating, key == Int64(kVK_Tab) else { return false }
            let modifiers = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl])
            let all = modifiers == .maskCommand && settings.preferences.allWindows
            let current = modifiers == .maskAlternate && settings.preferences.currentApp
            guard all || current else { return false }
            inputLog.info("Switch shortcut received; current app only=\(current)")
            guard begin(modifier: modifiers, currentAppOnly: current, direction: direction) else {
                inputLog.info("Switch shortcut passed through: no eligible initial page")
                return false
            }
        }
        swallowedKeys.insert(key)
        return true
    }

    private func begin(modifier: CGEventFlags, currentAppOnly: Bool, direction: Int) -> Bool {
        invalidateFocusVerification()
        let clock = ContinuousClock()
        let started = clock.now
        let preferences = settings.preferences
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if currentAppOnly && (frontPID == nil || frontPID == ProcessInfo.processInfo.processIdentifier) { return false }
        let displays = NSScreen.screens.map { Display(screen: $0) }
        let screens = displays.map { (id: $0.id, bounds: $0.bounds) }
        let visibleWindows = WindowAccess.windows(from: WindowAccess.records(screens: screens))
        let identity: (WindowInfo) -> WindowIdentity = { WindowIdentity(pid: $0.pid, id: $0.id) }
        // The selected window can be key even when a sibling on another display is above it in the global z-order.
        let focusedBySwitcher = displayAnchor.flatMap { anchor in
            visibleWindows.first { $0.pid == frontPID && identity($0) == anchor.window }
        }
        let clicked = pendingWindowClick.flatMap { point in
            frontPID.flatMap { pid in
                windowAfterClick(at: point, among: visibleWindows, frontApp: pid, appOf: \.pid, boundsOf: \.bounds)
            }
        }
        pendingWindowClick = nil
        let observed = visibleWindows.first { $0.pid == frontPID }
        let front = windowOrder.reconcileFront(observed: observed, confirmed: focusedBySwitcher, clicked: clicked, id: identity)
        if front.map(identity) != displayAnchor?.window { displayAnchor = nil }
        if let clicked { performanceLog.info("Mouse click promoted window \(clicked.id) (pid \(clicked.pid))") }
        let windows = windowOrder.sort(visibleWindows, id: identity)
        let location = NSEvent.mouseLocation
        let pointer = displays.first { $0.screen.frame.contains(location) }?.id
        let primary = displays.first { $0.id == CGMainDisplayID() }?.id ?? displays.first?.id
        let base = ScreenPlacement.active.resolve(active: front?.displayID, pointer: pointer, primary: primary)
        guard let destination = preferences.placement.resolve(active: front?.displayID, pointer: pointer, primary: primary),
              let display = displays.first(where: { $0.id == destination }) else { return false }
        let includeSpaces = preferences.otherSpaces && SpaceAccess.isAvailable
        let includeDisplays = preferences.otherScreens && displays.count > 1
        let usePages = includeSpaces || includeDisplays
        let application = currentAppOnly ? frontPID : nil
        let candidates = eligibleWindows(windows, application: application, baseScreen: base,
                                         includeOtherScreens: false,
                                         appOf: { $0.pid }, screenOf: { $0.displayID })
        guard usePages || !candidates.isEmpty else { return false }
        let displayName = includeDisplays ? displays.first { $0.id == base }?.screen.localizedName : nil
        let current = Page(id: .current, title: displayName.map { "\($0)（現在）" } ?? "現在の Space", windows: candidates)
        let cardWidth = min(max(120, preferences.thumbnailWidth), 280, max(72, display.screen.visibleFrame.width - 48))
        let model = OverlayModel(windows: candidates, selected: nil, pageTitle: usePages ? current.title : nil,
                                 showsPageControls: usePages, cardWidth: cardWidth, showIcons: preferences.largeIcons,
                                 highQuality: preferences.highQuality)
        let displayNames = Dictionary(displays.map { ($0.id, $0.screen.localizedName) }, uniquingKeysWith: { first, _ in first })
        let uncovered = uncoveredWindows(visibleWindows, boundsOf: \.bounds)
        let uncoveredBounds = Dictionary(uncovered.map { ($0.id, $0.bounds) }, uniquingKeysWith: { first, _ in first })
        let newSession = Session(modifier: modifier, currentAppOnly: currentAppOnly, usePages: usePages, display: display,
                                 baseDisplay: base, displayNames: displayNames, model: model,
                                 uncoveredBounds: uncoveredBounds, current: current, front: front?.id, direction: direction, loadingSpaces: usePages)
        model.selected = newSession.pager.selected
        model.onPageChange = { [weak self, weak newSession] direction in
            guard let self, let newSession, self.session === newSession else { return }
            self.changePage(newSession, direction: direction)
        }
        model.onClick = { [weak self, weak newSession] id in
            guard let self, let newSession, self.session === newSession else { return }
            self.finish(commit: true, reason: "candidate click", chosen: id)
        }
        pendingFocus = nil
        movingBetweenSpaces = false
        session = newSession
        if usePages {
            let previousDisplay = displayAnchor?.previousDisplay
            Task { [weak self, weak newSession] in
                guard let self, let newSession, self.session === newSession else { return }
                let (snapshot, records) = includeSpaces ? await self.readSpaces(screens: screens, visible: Set(windows.map(\.id))) : (nil, [])
                guard self.session === newSession else { return }
                newSession.loadingSpaces = false
                self.installPages(snapshot, offSpace: WindowAccess.windows(from: records), into: newSession, displays: displays, base: base,
                                  previousDisplay: previousDisplay, application: application, otherScreens: includeDisplays,
                                  otherSpaces: includeSpaces, visible: windows)
            }
        }
        let delay = min(max(preferences.delay, 0), 1000)
        let deadline = started + .milliseconds(delay)
        performanceLog.info("Candidates prepared in \(started.duration(to: clock.now), privacy: .public); windows=\(visibleWindows.count)")
        showTask = Task { [weak self, weak newSession] in
            // Count candidate preparation toward the configured delay, rather than adding them together.
            if clock.now < deadline { try? await clock.sleep(until: deadline, tolerance: .zero) }
            guard !Task.isCancelled, let self, let newSession, self.session === newSession else { return }
            let showing = clock.now
            self.overlay.show(newSession.model, on: newSession.display.screen, appearance: preferences.appearance,
                              capture: self.settings.screenRecording, includeOtherSpaces: includeSpaces)
            self.highlightSelection(newSession)
            let ordered = clock.now
            self.performanceLog.info("Panel ordered in \(showing.duration(to: ordered), privacy: .public); since Tab=\(started.duration(to: ordered), privacy: .public); configured delay=\(delay) ms")
        }
        return true
    }

    private func readSpaces(screens: [(id: CGDirectDisplayID, bounds: CGRect)], visible: Set<CGWindowID>) async -> (SpaceAccess.Snapshot?, [WindowAccess.WindowRecord]) {
        await withCheckedContinuation { continuation in
            spacesQueue.async {
                let snapshot = SpaceAccess.snapshot()
                let ids = Set(snapshot?.windows.values.flatMap { $0 } ?? []).subtracting(visible)
                // The full WindowServer inventory may be slow. Never block the initial panel's deadline on it.
                continuation.resume(returning: (snapshot, WindowAccess.records(screens: screens, offSpaceIDs: ids)))
            }
        }
    }

    private func installPages(_ snapshot: SpaceAccess.Snapshot?, offSpace: [WindowInfo], into session: Session, displays: [Display],
                              base: CGDirectDisplayID?, previousDisplay: CGDirectDisplayID?, application: pid_t?,
                              otherScreens: Bool, otherSpaces: Bool, visible: [WindowInfo]) {
        let eligibleDisplays = displays.filter { otherScreens || $0.id == base }
        let displayOrder = displayPageOrder(eligibleDisplays.map(\.id), current: base, previous: previousDisplay)
            .compactMap { id in eligibleDisplays.first { $0.id == id } }
        let desktops = snapshot?.desktops ?? []
        let membership = snapshot?.windows ?? [:]
        let ordered = windowOrder.sort(offSpace) { WindowIdentity(pid: $0.pid, id: $0.id) }
        let liveGroups = windowsByScreen(visible, application: application, appOf: { $0.pid }, screenOf: { $0.displayID })
        let offGroups = windowsByScreen(ordered, application: application, appOf: { $0.pid }, screenOf: { $0.displayID })
        let sharedDesktops = desktops.filter { $0.display == "Main" }
        guard let initialPage = session.pages.first else { return }
        var assigned = Set<CGWindowID>()
        var pages: [Page] = []
        for display in displayOrder {
            let isBase = display.id == base
            let uuid = SpaceAccess.displayUUID(display.id)
            let matching = desktops.filter { $0.display == uuid }
            let spaces = matching.isEmpty ? sharedDesktops : matching
            let suffix = eligibleDisplays.count > 1 ? " · \(display.screen.localizedName)" : ""
            let liveWindows = isBase ? initialPage.windows : liveGroups[display.id] ?? []
            let liveTitle = spaces.first(where: \.current)?.number.map { "デスクトップ \($0)" } ?? "表示中の Space"
            let title = otherSpaces ? liveTitle + (isBase ? "（現在）" : "（表示中）") + suffix
                : display.screen.localizedName + (isBase ? "（現在）" : "")
            let live = Page(id: isBase ? .current : .visibleDisplay(display.id), title: title, windows: liveWindows,
                            spaceLabel: otherSpaces ? liveTitle : nil)
            if !spaces.contains(where: \.current), isBase || !liveWindows.isEmpty { pages.append(live) }
            for space in spaces {
                if space.current {
                    if isBase || !liveWindows.isEmpty { pages.append(live) }
                } else if let number = space.number, let ids = membership[space.id] {
                    let windows = (offGroups[display.id] ?? []).filter { ids.contains($0.id) && assigned.insert($0.id).inserted }
                    if !windows.isEmpty {
                        let label = "デスクトップ \(number)"
                        pages.append(Page(id: .offSpace(space.id, display.id), title: label + suffix, windows: windows, spaceLabel: label))
                    }
                }
            }
        }
        if !pages.contains(where: { $0.id == .current }) { pages.insert(initialPage, at: 0) }
        if otherScreens {
            // On multiple displays, a single down arrow revisits the previous live display, before hidden Spaces.
            pages = pages.filter { !$0.id.isOffSpace } + pages.filter { $0.id.isOffSpace }
        }
        session.pages = pages
        session.pager.setPages(pages.map { ($0.id, $0.windows.map(\.id)) })
        for action in session.queuedNavigation {
            switch action {
            case let .window(direction): session.pager.advanceWindow(direction)
            case let .page(direction): session.pager.changePage(direction)
            case let .overview(mode): toggleOverviewSelection(session, mode: mode)
            }
        }
        session.queuedNavigation.removeAll()
        showPage(session)
    }

    private func changePage(_ session: Session, direction: Int) {
        if session.loadingSpaces { session.queuedNavigation.append(.page(direction)); return }
        guard session.pager.canChangePage else { return }
        session.pager.changePage(direction)
        showPage(session)
    }

    private func toggleOverview(_ session: Session, mode: OverviewMode) {
        if mode == .apps, session.currentAppOnly { return }
        if session.loadingSpaces { session.queuedNavigation.append(.overview(mode)); return }
        if mode == .spaces, !session.pager.canChangePage { return }
        toggleOverviewSelection(session, mode: mode)
        showPage(session)
    }

    private func toggleOverviewSelection(_ session: Session, mode: OverviewMode) {
        switch mode {
        case .spaces:
            let displays = Dictionary(session.pages.flatMap { $0.windows.map { ($0.id, $0.displayID) } },
                                      uniquingKeysWith: { first, _ in first })
            session.pager.toggleOverview(mode: .spaces, groupedBy: { displays[$0] })
        case .apps:
            guard !session.currentAppOnly else { return }
            let apps = Dictionary(session.pages.flatMap { $0.windows.map { ($0.id, $0.pid) } },
                                  uniquingKeysWith: { first, _ in first })
            session.pager.toggleOverview(mode: .apps, groupedBy: { apps[$0] })
        }
    }

    private func showPage(_ session: Session) {
        if let overview = session.pager.overviewCandidates, let mode = session.pager.overviewMode {
            let entries = session.pages.flatMap { page in
                page.windows.map { ($0.id, (window: $0, page: page.id, label: page.spaceLabel, pageTitle: page.title)) }
            }
            let byID = Dictionary(entries, uniquingKeysWith: { first, _ in first })
            let ordered = overview.compactMap { byID[$0] }
            session.model.windows = ordered.map(\.window)
            switch mode {
            case .spaces:
                session.model.blocks = blocksInFirstSeenOrder(ordered, by: \.window.displayID).map { display in
                    let spaces = blocksInFirstSeenOrder(display.items, by: \.page).compactMap { space -> OverlaySectionBlock? in
                        guard let first = space.items.first else { return nil }
                        return OverlaySectionBlock(id: first.window.id, title: first.label, windows: space.items.map(\.window))
                    }
                    return OverlayGroupBlock(id: .display(display.key),
                                             title: session.displayNames[display.key] ?? "ディスプレイ",
                                             icon: .display,
                                             sections: spaces)
                }
                session.model.pageTitle = "すべての候補（W で戻る）"
            case .apps:
                // Similar-looking windows of one app are told apart by their page, unless there is only one.
                let showsPageTitles = Set(ordered.map(\.page)).count > 1
                session.model.blocks = blocksInFirstSeenOrder(ordered, by: \.window.pid).compactMap { app in
                    guard let first = app.items.first else { return nil }
                    let sections = blocksInFirstSeenOrder(app.items, by: \.page).compactMap { page -> OverlaySectionBlock? in
                        guard let first = page.items.first else { return nil }
                        let title = showsPageTitles ? first.pageTitle : nil
                        return OverlaySectionBlock(id: first.window.id, title: title, windows: page.items.map(\.window))
                    }
                    let title = first.window.appName.isEmpty ? "アプリケーション" : first.window.appName
                    return OverlayGroupBlock(id: .app(app.key),
                                             title: title,
                                             icon: .app(first.window.owner.icon),
                                             sections: sections)
                }
                session.model.pageTitle = "アプリ別（A で戻る）"
            }
        } else {
            guard let page = session.pages.first(where: { $0.id == session.pager.page }) else { return }
            session.model.windows = page.windows
            session.model.blocks = []
            session.model.pageTitle = session.usePages ? page.title : nil
        }
        session.model.selected = session.pager.selected
        session.model.canChangePage = session.pager.canChangePage
        overlay.updatePage(session.model, on: session.display.screen)
        highlightSelection(session)
    }

    private func highlightSelection(_ session: Session) {
        let bounds = session.pager.selected.flatMap { session.uncoveredBounds[$0] }
        overlay.highlightWindow(at: bounds)
    }

    private func advance(_ session: Session, direction: Int) {
        if session.loadingSpaces, !session.queuedNavigation.isEmpty {
            session.queuedNavigation.append(.window(direction))
            return
        }
        session.pager.advanceWindow(direction)
        session.model.selected = session.pager.selected
        highlightSelection(session)
    }

    private func finish(commit: Bool, reason: String, chosen: CGWindowID? = nil, fade: Bool = true) {
        guard let session else { return }
        self.session = nil
        showTask?.cancel()
        showTask = nil
        session.model.stop()
        overlay.hide(fade: fade && settings.preferences.fadeOut)
        guard commit else {
            inputLog.info("Switch canceled: \(reason, privacy: .public)")
            return
        }
        // Never commit a window on the current page if the requested page didn't load in time.
        guard !session.loadingSpaces || session.queuedNavigation.isEmpty || chosen != nil else {
            inputLog.info("Switch not committed: requested page still loading")
            return
        }
        guard let id = chosen ?? session.pager.selected,
              let origin = session.pager.pageContaining(id),
              let window = session.model.windows.first(where: { $0.id == id }) else {
            inputLog.info("Switch not committed: no selected candidate")
            return
        }
        inputLog.info("Switch committed to window \(id) (pid \(window.pid)): \(reason, privacy: .public)")
        let ticket = UUID()
        pendingFocus = ticket
        if case let .offSpace(space, displayID) = origin {
            spaceLog.info("Selection routes window \(id) to Space \(space) on display \(displayID)")
            focusAcrossSpaces(window, space: space, displayID: displayID, from: session.baseDisplay, ticket: ticket)
        } else if settings.preferences.otherSpaces && SpaceAccess.isAvailable {
            resolveSpaceAndFocus(window, from: session.baseDisplay, ticket: ticket)
        } else {
            resolveAndFocus(window, from: session.baseDisplay, ticket: ticket)
        }
    }

    private func resolveSpaceAndFocus(_ window: WindowInfo, from sourceDisplay: CGDirectDisplayID?, ticket: UUID) {
        let id = window.id
        // Do not wait for the full page inventory, which may still be running on spacesQueue.
        focusQueue.async { [weak self] in
            let desktop = SpaceAccess.inactiveDesktop(containing: id)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingFocus == ticket else { return }
                if let desktop {
                    let displayID = desktop.display == "Main" ? CGMainDisplayID() : NSScreen.screens.map { Display(screen: $0).id }
                        .first { SpaceAccess.displayUUID($0) == desktop.display }
                    if let displayID {
                        self.spaceLog.info("Corrected visible selection for window \(id) to Space \(desktop.id) on display \(displayID)")
                        self.focusAcrossSpaces(window, space: desktop.id, displayID: displayID, from: sourceDisplay, ticket: ticket)
                        return
                    }
                }
                self.resolveAndFocus(window, from: sourceDisplay, ticket: ticket)
            }
        }
    }

    private func focusAcrossSpaces(_ window: WindowInfo, space: UInt64, displayID: CGDirectDisplayID,
                                   from sourceDisplay: CGDirectDisplayID?, ticket: UUID) {
        Task { [weak self] in
            guard let self, self.pendingFocus == ticket else { return }
            var delegated = false
            defer {
                if !delegated, self.pendingFocus == ticket {
                    self.pendingFocus = nil
                    self.movingBetweenSpaces = false
                    self.spaceLog.info("Could not confirm the selected window on Space \(space)")
                }
            }
            guard AXIsProcessTrusted() else { return }
            self.movingBetweenSpaces = true
            let origin = SpaceAccess.currentSpace(onDisplayOf: space)
            let skipDirect = origin.map { self.spaceTransitions.prefersAlternate(from: $0, to: space) } ?? false
            var usedAlternate = false
            if skipDirect {
                self.spaceLog.info("Using the previously successful alternate route to Space \(space)")
            } else if SpaceAccess.requestFocus(window, in: space) {
                _ = await self.waitForSpace(ticket: ticket, checks: 9) { SpaceAccess.isCurrent(space) }
            }
            guard self.pendingFocus == ticket else { return }
            if !SpaceAccess.isCurrent(space) {
                usedAlternate = await self.navigateToSpace(window, space: space, displayID: displayID, ticket: ticket)
                guard self.pendingFocus == ticket else { return }
                if !usedAlternate && !SpaceAccess.isCurrent(space) {
                    guard skipDirect else { return }
                    if let origin { self.spaceTransitions.recordAlternate(from: origin, to: space, worked: false) }
                    guard SpaceAccess.requestFocus(window, in: space) else { return }
                }
            }
            guard await self.waitForSpace(ticket: ticket, checks: 20, condition: {
                SpaceAccess.isCurrent(space) && WindowAccess.isLive(window, onScreenOnly: true)
            }) else {
                if let origin, self.pendingFocus == ticket { self.spaceTransitions.recordAlternate(from: origin, to: space, worked: false) }
                return
            }
            if usedAlternate, let origin { self.spaceTransitions.recordAlternate(from: origin, to: space, worked: true) }
            delegated = true
            self.resolveAndFocus(window, from: sourceDisplay, ticket: ticket)
        }
    }

    private func navigateToSpace(_ window: WindowInfo, space: UInt64, displayID: CGDirectDisplayID, ticket: UUID) async -> Bool {
        for _ in 0..<24 {
            guard pendingFocus == ticket else { return false }
            if SpaceAccess.isCurrent(space) { return true }
            guard let next = SpaceAccess.requestStep(window, desktop: space, displayID: displayID),
                  await waitForSpace(ticket: ticket, checks: 20, condition: { SpaceAccess.isCurrent(next) }) else { break }
        }
        guard pendingFocus == ticket else { return false }
        if SpaceAccess.isCurrent(space) { return true }
        return await MissionControlAccess.select(window, desktop: space, displayID: displayID, stillRequested: {
            self.pendingFocus == ticket
        })
    }

    private func waitForSpace(ticket: UUID, checks: Int, condition: () -> Bool) async -> Bool {
        for _ in 0..<checks {
            guard pendingFocus == ticket else { return false }
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return pendingFocus == ticket && condition()
    }

    private func resolveAndFocus(_ window: WindowInfo, from sourceDisplay: CGDirectDisplayID?, ticket: UUID) {
        // Even the short WindowServer path must not run inside the keyboard event tap.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingFocus == ticket else { return }
            let identity = WindowIdentity(pid: window.pid, id: window.id)
            let sameApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
            if !sameApp, self.unsupportedRaise.contains(identity, now: ProcessInfo.processInfo.systemUptime) {
                if WindowAccess.activateSingleWindow(window, reason: "recent unsupported AXRaise") {
                    self.completeFocus(window, from: sourceDisplay, requested: true)
                    return
                }
                self.unsupportedRaise.forget(identity)
            }
            guard sameApp || self.preferWindowID.contains(identity) else {
                self.resolveAndFocusUsingAX(window, from: sourceDisplay, ticket: ticket)
                return
            }
            // AXRaise can reorder two siblings without making the selected sibling key.
            let route = sameApp ? "Same-app" : "Cached"
            let clock = ContinuousClock(), started = clock.now
            let requested = WindowAccess.requestFocusByID(window)
            self.performanceLog.info("\(route, privacy: .public) window ID focus (window \(window.id), pid \(window.pid)): request=\(started.duration(to: clock.now), privacy: .public); accepted=\(requested)")
            if requested {
                self.completeFocus(window, from: sourceDisplay, requested: true, repairWithAXRaise: sameApp)
            } else {
                self.preferWindowID.remove(identity)
                self.resolveAndFocusUsingAX(window, from: sourceDisplay, ticket: ticket)
            }
        }
    }

    private func resolveAndFocusUsingAX(_ window: WindowInfo, from sourceDisplay: CGDirectDisplayID?, ticket: UUID) {
        let pid = window.pid, id = window.id
        let clock = ContinuousClock(), started = clock.now
        // AX lookups can block on an unresponsive app. Never perform them inside the event tap.
        focusQueue.async { [weak self] in
            let resolved = WindowAccess.resolveFocus(id: id, pid: pid)
            let resolvedAt = clock.now
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingFocus == ticket else { return }
                let focusing = clock.now
                let result = WindowAccess.focus(window, resolved: resolved)
                let requestedAt = clock.now
                let requested = result != .rejected
                self.performanceLog.info("Focus (window \(id), pid \(pid)): lookup=\(started.duration(to: resolvedAt), privacy: .public); main queue=\(resolvedAt.duration(to: focusing), privacy: .public); request=\(focusing.duration(to: requestedAt), privacy: .public); accepted=\(requested)")
                if result == .activatedAfterUnsupportedRaise {
                    self.unsupportedRaise.record(WindowIdentity(pid: pid, id: id), now: ProcessInfo.processInfo.systemUptime)
                }
                if result == .requestedByIDAfterAXFailure {
                    if self.preferWindowID.count >= 128 { self.preferWindowID.removeAll(keepingCapacity: true) }
                    self.preferWindowID.insert(WindowIdentity(pid: pid, id: id))
                }
                self.completeFocus(window, from: sourceDisplay, requested: requested)
            }
        }
    }

    private func invalidateFocusVerification() {
        focusVerification?.cancel()
        focusVerification = nil
    }

    private func completeFocus(_ window: WindowInfo, from sourceDisplay: CGDirectDisplayID?, requested: Bool,
                               repairWithAXRaise: Bool = false) {
        pendingFocus = nil
        movingBetweenSpaces = false
        guard requested else { return }
        invalidateFocusVerification()
        let pid = window.pid, id = window.id, destination = window.displayID
        // An accepted request is not proof that the selected window is key. Read at most
        // twice, off the event tap and off the queue that handles new focus requests.
        focusVerification = Task { [weak self] in
            var verification = FocusVerification(selected: id, canRepair: repairWithAXRaise)
            for delay in [30, 60] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                var focused: CGWindowID?
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    focused = await withCheckedContinuation { continuation in
                        self.focusVerificationQueue.async {
                            continuation.resume(returning: WindowAccess.focusedWindowID(pid: pid))
                        }
                    }
                }
                let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                switch verification.observe(focused, isCurrent: !Task.isCancelled, isAppFrontmost: isFrontmost) {
                case .discard: return
                case .retry: continue
                case .repair: await self.raiseForFocusVerification(window)
                case .unconfirmed:
                    self.focusVerification = nil
                    self.performanceLog.info("Keyboard focus not confirmed (window \(id), pid \(pid)); last AX ID=\(focused.map(String.init) ?? "unknown", privacy: .public)")
                case .confirm:
                    let identity = WindowIdentity(pid: pid, id: id)
                    self.windowOrder.promote(identity)
                    let previous = sourceDisplay == destination ? self.displayAnchor?.previousDisplay : sourceDisplay
                    self.displayAnchor = DisplayAnchor(window: identity, previousDisplay: previous)
                    self.performanceLog.info("Confirmed keyboard focus (window \(id), pid \(pid))")
                    await self.verifyFrontOrder(window)
                    if !Task.isCancelled { self.focusVerification = nil }
                    return
                }
            }
        }
    }

    /// The OS can confirm the right key window while another application's window
    /// still covers it. Check after settling, never while the user is browsing.
    private func verifyFrontOrder(_ window: WindowInfo) async {
        let id = window.id, pid = window.pid
        func stillCurrent() -> Bool {
            !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        func coverage() async -> WindowCoverage {
            await withCheckedContinuation { continuation in
                focusVerificationQueue.async { continuation.resume(returning: WindowAccess.coverage(id: id, pid: pid)) }
            }
        }
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard stillCurrent(), case let .covered(cover) = await coverage(), stillCurrent() else { return }
        let result = await withCheckedContinuation { continuation in
            focusVerificationQueue.async {
                let exact = WindowAccess.resolveFocus(id: id, pid: pid, allowGeometryFallback: false)
                // Resolution can take time: don't repair a window which already rose,
                // or one which has since lost keyboard focus to a sibling.
                let needed = WindowAccess.focusedWindowID(pid: pid) == id && WindowAccess.coverage(id: id, pid: pid) == .covered(cover)
                continuation.resume(returning: (exact, needed))
            }
        }
        guard stillCurrent(), result.1 else { return }
        preferWindowID.remove(WindowIdentity(pid: pid, id: id))
        unsupportedRaise.forget(WindowIdentity(pid: pid, id: id))
        performanceLog.info("Confirmed key window \(id) still covered by \(cover); attempting one targeted repair")
        WindowAccess.repairCoveredWindow(window, resolved: result.0)
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard stillCurrent() else { return }
        let outcome = await coverage()
        guard stillCurrent() else { return }
        performanceLog.info("Coverage after repair for window \(id): \(String(describing: outcome), privacy: .public)")
    }

    /// Opt-in integration smoke test for the real selection/focus pipeline, not the event tap.
    func smokeTestSameApp(bundleIdentifier: String) async -> String {
        guard AXIsProcessTrusted() else { return "SKIP: swinwin does not have Accessibility permission" }
        guard let owner = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return "SKIP: \(bundleIdentifier) is not running"
        }
        let pid = owner.processIdentifier
        if !owner.isActive { _ = owner.activate() }
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return "SKIP: \(bundleIdentifier) could not be activated"
        }

        func readFocusedID() async -> CGWindowID? {
            await withCheckedContinuation { continuation in
                focusVerificationQueue.async {
                    continuation.resume(returning: WindowAccess.focusedWindowID(pid: pid))
                }
            }
        }

        guard let initial = await readFocusedID() else { return "FAIL: cannot read the initial focused window" }
        var current = initial
        var route = [initial]
        for step in 1...2 {
            guard session == nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return "FAIL: another interaction interrupted step \(step)"
            }
            guard begin(modifier: .maskAlternate, currentAppOnly: true, direction: 1), let session else {
                return "FAIL: unable to start selection at step \(step)"
            }
            let candidates = session.model.windows.map(\.id)
            guard candidates.count == 2, candidates.contains(current), let selected = session.pager.selected else {
                cancel(reason: "smoke test precondition")
                return "SKIP: expected exactly two selectable windows on this desktop, including focused ID \(current); found \(candidates)"
            }
            guard selected != current else {
                cancel(reason: "smoke test picked current window")
                return "FAIL: step \(step) picked the already focused window \(current)"
            }
            finish(commit: true, reason: "same-app smoke test")
            for _ in 0..<30 where pendingFocus != nil || focusVerification != nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let actual = await readFocusedID()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, actual == selected else {
                return "FAIL: step \(step) selected \(selected), but focused window is \(actual.map(String.init) ?? "unknown")"
            }
            current = selected
            route.append(current)
        }
        guard current == initial else { return "FAIL: did not return to starting window; route \(route)" }
        return "PASS: \(bundleIdentifier) focus verified at each step: \(route)"
    }

    private func raiseForFocusVerification(_ window: WindowInfo) async {
        let id = window.id, pid = window.pid
        let resolved = await withCheckedContinuation { continuation in
            focusVerificationQueue.async {
                continuation.resume(returning: WindowAccess.resolveFocus(id: id, pid: pid, allowGeometryFallback: false))
            }
        }
        // The verification task owns the repair. A newer switch or click cancels it
        // while AX resolution is in flight; never send the old raise in that case.
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        guard let resolved else {
            performanceLog.info("Same-app AXRaise repair skipped (window \(id), pid \(pid)): exact AX window unavailable")
            return
        }
        WindowAccess.raiseExactVisibleWindow(window, resolved: resolved)
    }
}
