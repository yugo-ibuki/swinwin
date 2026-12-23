import AppKit
import OSLog
import ScreenCaptureKit
import SwiftUI

enum OverlayBlockIcon {
    case display
    case app(NSImage?)
}

struct OverlayGroupBlock: Identifiable {
    enum ID: Hashable {
        case display(CGDirectDisplayID)
        case app(pid_t)
    }

    let id: ID
    let title: String
    let icon: OverlayBlockIcon
    let sections: [OverlaySectionBlock]
}

struct OverlaySectionBlock: Identifiable {
    let id: CGWindowID
    let title: String?
    let windows: [WindowInfo]
}

private enum BlockLayout {
    static let gap: CGFloat = 12
    static let padding: CGFloat = 8
    static let titleGap: CGFloat = 5
    static let titleHeight: CGFloat = 15
    static let cardGap: CGFloat = 8
    static let spaceGap: CGFloat = 8
    static let spacePadding: CGFloat = 6
    static let spaceTitleHeight: CGFloat = 14
    static var extraHeight: CGFloat { padding * 2 + titleGap + titleHeight }
    static var extraSpaceHeight: CGFloat { spacePadding * 2 + titleGap + spaceTitleHeight }

    static func cardsWidth(count: Int, cardWidth: CGFloat) -> CGFloat {
        CGFloat(count) * cardWidth + CGFloat(max(count - 1, 0)) * cardGap
    }

    static func innerWidth(_ block: OverlayGroupBlock, cardWidth: CGFloat) -> CGFloat {
        block.sections.reduce(CGFloat(max(block.sections.count - 1, 0)) * spaceGap) { width, section in
            width + cardsWidth(count: section.windows.count, cardWidth: cardWidth) + (section.title == nil ? 0 : 2 * spacePadding)
        }
    }
}

@MainActor
final class PreviewCache {
    struct ImageKey: Hashable {
        let id: CGWindowID
        let pid: pid_t
        let pixelBudget: Int
        let windowWidth: Int
        let windowHeight: Int
    }

    private struct Snapshot {
        let windows: [CGWindowID: SCWindow]
        let expires: ContinuousClock.Instant
    }
    private var includeOtherSpaces: Bool?
    private var snapshot: Snapshot?
    private var loading: Task<[CGWindowID: SCWindow], any Error>?
    private var images: [ImageKey: CGImage] = [:]
    private var expiresImages: Task<Void, Never>?
    private let log = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "previews")

    func configure(includeOtherSpaces: Bool?) {
        guard self.includeOtherSpaces != includeOtherSpaces else { return }
        self.includeOtherSpaces = includeOtherSpaces
        loading?.cancel()
        loading = nil
        snapshot = nil
        expiresImages?.cancel()
        expiresImages = nil
        images.removeAll()
        // Prepare metadata once after permission is granted. No screenshots are taken here.
        if let includeOtherSpaces { _ = loadSources(includeOtherSpaces: includeOtherSpaces) }
    }

    func sources(includeOtherSpaces: Bool, selected: CGWindowID?) async throws -> [CGWindowID: SCWindow] {
        guard self.includeOtherSpaces == includeOtherSpaces else { throw CancellationError() }
        if let snapshot, ContinuousClock.now < snapshot.expires, let selected, snapshot.windows[selected] != nil {
            return snapshot.windows
        }
        let windows = try await loadSources(includeOtherSpaces: includeOtherSpaces).value
        try Task.checkCancellation()
        return windows
    }

    private func loadSources(includeOtherSpaces: Bool) -> Task<[CGWindowID: SCWindow], any Error> {
        if let loading { return loading }
        let task = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.loading = nil } }
            try Task.checkCancellation()
            let started = ContinuousClock.now
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: !includeOtherSpaces)
            try Task.checkCancellation()
            let windows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let now = ContinuousClock.now
            self?.snapshot = Snapshot(windows: windows, expires: now + .seconds(60))
            self?.log.info("Capture sources: \(windows.count) in \(started.duration(to: now), privacy: .public)")
            return windows
        }
        loading = task
        return task
    }

    func image(for key: ImageKey) -> CGImage? { images[key] }

    func store(_ image: CGImage, for key: ImageKey) {
        guard includeOtherSpaces != nil else { return }
        if images[key] == nil, images.count >= 24, let first = images.keys.first { images[first] = nil }
        images[key] = image
        guard expiresImages == nil else { return }
        expiresImages = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.images.removeAll()
            self?.expiresImages = nil
        }
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    @Published var windows: [WindowInfo] { didSet { schedulePreviews() } }
    @Published var pageTitle: String?
    @Published var blocks: [OverlayGroupBlock] = []
    @Published var canChangePage = false
    let showsPageControls: Bool
    let cardWidth: CGFloat
    let showIcons: Bool
    let highQuality: Bool
    var onClick: ((CGWindowID) -> Void)?
    var onPageChange: ((Int) -> Void)?
    @Published var selected: CGWindowID? { didSet { schedulePreviews() } }
    @Published private(set) var previews: [CGWindowID: CGImage] = [:]
    private let previewLog = Logger(subsystem: "com.yugo-ibuki.swinwin", category: "previews")

    private struct CaptureOptions {
        let visibleCount: Int
        let scale: CGFloat
        let includeOtherSpaces: Bool
        let cache: PreviewCache
    }
    private var captureOptions: CaptureOptions?
    private var sources: [CGWindowID: SCWindow]?
    private var attempted = Set<CGWindowID>()
    private var captureTask: Task<Void, Never>?

    init(windows: [WindowInfo], selected: CGWindowID?, pageTitle: String?, showsPageControls: Bool, cardWidth: CGFloat, showIcons: Bool, highQuality: Bool) {
        self.windows = windows
        self.selected = selected
        self.pageTitle = pageTitle
        self.showsPageControls = showsPageControls
        self.cardWidth = cardWidth
        self.showIcons = showIcons
        self.highQuality = highQuality
    }

    func loadPreviews(visibleCount: Int, scale: CGFloat, includeOtherSpaces: Bool, cache: PreviewCache) {
        captureOptions = CaptureOptions(visibleCount: visibleCount, scale: scale, includeOtherSpaces: includeOtherSpaces, cache: cache)
        schedulePreviews()
    }

    private func nearbyWindows(count: Int) -> [WindowInfo] {
        guard let center = windows.firstIndex(where: { $0.id == selected }) else { return [] }
        let lower = max(0, center - count), upper = min(windows.count - 1, center + count)
        return (lower...upper).sorted { abs($0 - center) < abs($1 - center) }.map { windows[$0] }
    }

    private func imageKey(_ window: WindowInfo, scale: CGFloat) -> PreviewCache.ImageKey {
        let factor = highQuality ? max(1, scale) : 1
        return PreviewCache.ImageKey(id: window.id, pid: window.pid, pixelBudget: Int((cardWidth - 16) * factor),
                                     windowWidth: Int(window.bounds.width), windowHeight: Int(window.bounds.height))
    }

    private func schedulePreviews() {
        guard selected != nil, let options = captureOptions else { return }
        let cached = nearbyWindows(count: options.visibleCount).compactMap { window in
            previews[window.id] == nil ? options.cache.image(for: imageKey(window, scale: options.scale)).map { (window.id, $0) } : nil
        }
        if !cached.isEmpty { previews.merge(Dictionary(uniqueKeysWithValues: cached)) { current, _ in current } }
        guard captureTask == nil else { return }
        captureTask = Task { [weak self] in
            await self?.capturePreviews(options)
        }
    }

    private func capturePreviews(_ options: CaptureOptions) async {
        defer { captureTask = nil }
        guard !Task.isCancelled else { return }
        if sources == nil {
            do {
                sources = try await options.cache.sources(includeOtherSpaces: options.includeOtherSpaces, selected: selected)
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as NSError
                previewLog.info("Capture source list failed: \(failure.domain, privacy: .public) \(failure.code)")
                sources = [:]
            }
        }
        guard let sources, !sources.isEmpty else { return }
        while !Task.isCancelled {
            let nearby = nearbyWindows(count: options.visibleCount)
            let nearbyIDs = Set(nearby.map(\.id))
            let evicted = previews.keys.filter { !nearbyIDs.contains($0) }
            if !evicted.isEmpty {
                previews = previews.filter { nearbyIDs.contains($0.key) }
                attempted.subtract(evicted)
            }
            // Idle until selection or page changes rather than polling on a timer.
            guard let window = nearby.first(where: { !attempted.contains($0.id) }) else { return }
            let id = window.id
            attempted.insert(id)
            guard let source = sources[id], source.owningApplication?.processID == window.pid,
                  source.frame.width > 0, source.frame.height > 0 else {
                previewLog.info("No usable capture source for window \(id)")
                continue
            }
            let configuration = SCStreamConfiguration()
            let factor: CGFloat = highQuality ? max(1, options.scale) : 1
            let ratio = min((cardWidth - 16) * factor / source.frame.width, cardWidth * 0.62 * factor / source.frame.height)
            configuration.width = max(2, Int(source.frame.width * ratio))
            configuration.height = max(2, Int(source.frame.height * ratio))
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let filter = SCContentFilter(desktopIndependentWindow: source)
            let clock = ContinuousClock(), started = clock.now
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                guard !Task.isCancelled else { return }
                previews[id] = image
                options.cache.store(image, for: imageKey(window, scale: options.scale))
                previewLog.info("Thumbnail published for window \(id): \(image.width)x\(image.height), capture=\(started.duration(to: clock.now), privacy: .public)")
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as NSError
                previewLog.info("Thumbnail failed for window \(id): \(failure.domain, privacy: .public) \(failure.code)")
            }
        }
    }

    func stop() {
        captureOptions = nil
        captureTask?.cancel()
        captureTask = nil
        onClick = nil
        onPageChange = nil
    }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if let title = model.pageTitle {
                HStack(spacing: 12) {
                    if model.showsPageControls {
                        spaceButton(-1, icon: "chevron.up", label: "前のページ（↑）")
                    }
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if model.showsPageControls {
                        spaceButton(1, icon: "chevron.down", label: "次のページ（↓）")
                    }
                }
                .frame(height: 36)
            }
            if model.windows.isEmpty {
                Text("この Space に候補はありません")
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                cards
            }
        }
        .frame(width: width, height: height)
        .background {
            if reduceTransparency {
                colorScheme == .dark ? Color(white: 0.13) : Color(white: 0.25)
            } else {
                Color.black.opacity(colorScheme == .dark ? 0.12 : 0.36)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.18)) }
        .foregroundStyle(.white)
    }

    private func spaceButton(_ direction: Int, icon: String, label: String) -> some View {
        Button { model.onPageChange?(direction) } label: {
            Image(systemName: icon).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
        .disabled(!model.canChangePage)
        .opacity(model.canChangePage ? 1 : 0.35)
    }

    private var cards: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if model.blocks.isEmpty {
                        LazyHStack(spacing: BlockLayout.cardGap) {
                            ForEach(model.windows, content: cardButton)
                        }
                    } else {
                        HStack(spacing: BlockLayout.gap) {
                            ForEach(model.blocks, content: groupBlock)
                        }
                    }
                }.padding(10)
            }
            .onAppear { if let id = model.selected { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: model.selected) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: model.blocks.map(\.id)) { _, _ in
                if let id = model.selected { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func groupBlock(_ block: OverlayGroupBlock) -> some View {
        VStack(alignment: .leading, spacing: BlockLayout.titleGap) {
            Group {
                switch block.icon {
                case .display:
                    Label(block.title, systemImage: "display")
                case let .app(icon):
                    HStack(spacing: 5) {
                        if let icon {
                            Image(nsImage: icon).resizable().scaledToFit().frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "app")
                        }
                        Text(block.title)
                    }
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .frame(maxWidth: BlockLayout.innerWidth(block, cardWidth: model.cardWidth), alignment: .leading)
            .frame(height: BlockLayout.titleHeight)
            HStack(alignment: .bottom, spacing: BlockLayout.spaceGap) {
                ForEach(block.sections, content: sectionBlock)
            }
        }
        .padding(BlockLayout.padding)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.18)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(block.title)
    }

    private func sectionBlock(_ block: OverlaySectionBlock) -> some View {
        let row = HStack(spacing: BlockLayout.cardGap) {
            ForEach(block.windows, content: cardButton)
        }
        return Group {
            if let title = block.title {
                VStack(alignment: .leading, spacing: BlockLayout.titleGap) {
                    Text(title)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .frame(width: BlockLayout.cardsWidth(count: block.windows.count, cardWidth: model.cardWidth),
                               height: BlockLayout.spaceTitleHeight, alignment: .leading)
                    row
                }
                .padding(BlockLayout.spacePadding)
                .background(.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.16)) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(title)
            } else {
                row
            }
        }
    }

    private func cardButton(_ window: WindowInfo) -> some View {
        Button { model.onClick?(window.id) } label: { card(window) }
            .buttonStyle(.plain)
            .accessibilityLabel(window.label)
            .id(window.id)
    }

    private func card(_ window: WindowInfo) -> some View {
        let selected = model.selected == window.id
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.27))
                if let preview = model.previews[window.id] {
                    Image(decorative: preview, scale: 1).resizable()
                        .interpolation(model.highQuality ? .high : .medium).scaledToFit()
                }
                if model.showIcons || model.previews[window.id] == nil, let icon = window.owner.icon {
                    let size = model.showIcons ? min(68, model.cardWidth * 0.38) : 28
                    Image(nsImage: icon).resizable().scaledToFit().frame(width: size, height: size)
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                }
            }
            .frame(width: model.cardWidth - 16, height: model.cardWidth * 0.62)
            .clipped()
            Text(window.label).font(.system(size: 12, weight: selected ? .semibold : .regular))
                .lineLimit(1).truncationMode(.middle).frame(width: model.cardWidth - 16, height: 18)
        }
        .padding(8)
        .background(selected ? Color.white.opacity(0.29) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
    }
}

private final class OverlayHostingView: NSHostingView<OverlayView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class OverlayBackdrop: NSVisualEffectView {
    private static let roundedMask: NSImage = {
        let radius: CGFloat = 15
        let side = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        return mask
    }()

    let hostingView: OverlayHostingView

    init(rootView: OverlayView) {
        hostingView = OverlayHostingView(rootView: rootView)
        let frame = CGRect(x: 0, y: 0, width: rootView.width, height: rootView.height)
        super.init(frame: frame)
        // Let AppKit composite the material directly behind the panel, outside SwiftUI's clipping.
        blendingMode = .behindWindow
        material = .popover
        state = .active // The switcher deliberately does not become key.
        maskImage = Self.roundedMask
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A click-through frame drawn over the real window that is currently selected.
@MainActor
private final class WindowHighlight {
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .floating // Above normal windows, below the switcher.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        let border = NSView()
        border.wantsLayer = true
        border.layer?.borderColor = NSColor.systemRed.cgColor
        border.layer?.borderWidth = 5
        border.layer?.cornerRadius = 10
        panel.contentView = border
        return panel
    }()

    /// `bounds` uses WindowServer coordinates, whose origin is the top left of the main display.
    func show(around bounds: CGRect) {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = CGRect(x: bounds.minX, y: mainHeight - bounds.maxY, width: bounds.width, height: bounds.height)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
}

@MainActor
final class Overlay {
    private let windowHighlight = WindowHighlight()
    private var panel: NSPanel?
    private var reusablePanel: NSPanel?
    private var fadingPanels: [ObjectIdentifier: NSPanel] = [:]
    private let previewCache = PreviewCache()

    func configurePreviews(includeOtherSpaces: Bool?) {
        previewCache.configure(includeOtherSpaces: includeOtherSpaces)
    }

    func resetForDisplayChange() {
        // The caller has already canceled the session, but a completed session may still be fading.
        for panel in fadingPanels.values { discard(panel) }
        fadingPanels.removeAll()
        reusablePanel = nil
        previewCache.configure(includeOtherSpaces: nil)
    }

    private func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        return panel
    }

    func show(_ model: OverlayModel, on screen: NSScreen, appearance: String, capture: Bool, includeOtherSpaces: Bool) {
        let frame = frame(for: model, on: screen)
        configurePreviews(includeOtherSpaces: capture ? includeOtherSpaces : nil)
        if capture {
            model.loadPreviews(visibleCount: Int(ceil(screen.visibleFrame.width / (model.cardWidth + 8))),
                               scale: screen.backingScaleFactor, includeOtherSpaces: includeOtherSpaces, cache: previewCache)
        }
        let panel = reusablePanel ?? makePanel(frame: frame)
        reusablePanel = nil
        panel.appearance = appearance == "system" ? nil : NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        panel.contentView = OverlayBackdrop(rootView: OverlayView(model: model, width: frame.width, height: frame.height))
        panel.setFrame(frame, display: false)
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func updatePage(_ model: OverlayModel, on screen: NSScreen) {
        guard let panel else { return }
        let frame = frame(for: model, on: screen)
        (panel.contentView as? OverlayBackdrop)?.hostingView.rootView = OverlayView(model: model, width: frame.width, height: frame.height)
        panel.setFrame(frame, display: true)
    }

    private func frame(for model: OverlayModel, on screen: NSScreen) -> CGRect {
        let available = screen.visibleFrame
        let grouped = !model.blocks.isEmpty
        let desired = grouped ? model.blocks.reduce(20 + CGFloat(model.blocks.count - 1) * BlockLayout.gap) {
            $0 + BlockLayout.innerWidth($1, cardWidth: model.cardWidth) + 2 * BlockLayout.padding
        } : CGFloat(model.windows.count) * (model.cardWidth + BlockLayout.cardGap) + 12
        let hasHeader = model.pageTitle != nil
        let hasSections = model.blocks.contains { $0.sections.contains { $0.title != nil } }
        let minHeaderWidth: CGFloat = model.showsPageControls ? 300 : 220
        let width = min(max(72, available.width - 28), max(hasHeader ? minHeaderWidth : 0, desired))
        let height = ceil(model.cardWidth * 0.62 + 60 + (hasHeader ? 36 : 0) + (grouped ? BlockLayout.extraHeight : 0)
                          + (hasSections ? BlockLayout.extraSpaceHeight : 0))
        return CGRect(x: available.midX - width / 2, y: available.midY - height / 2, width: width, height: height).integral
    }

    /// Highlights only while the switcher is visible, so a quick switch does not flash a frame.
    func highlightWindow(at bounds: CGRect?) {
        guard panel != nil, let bounds else {
            windowHighlight.hide()
            return
        }
        windowHighlight.show(around: bounds)
    }

    func hide(fade: Bool) {
        windowHighlight.hide()
        guard let panel else { return }
        self.panel = nil
        panel.ignoresMouseEvents = true
        if fade {
            let id = ObjectIdentifier(panel)
            fadingPanels[id] = panel
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    if let self {
                        if let fading = self.fadingPanels.removeValue(forKey: id) { self.recycle(fading) }
                    } else {
                        panel.orderOut(nil)
                    }
                }
            }
        } else {
            recycle(panel)
        }
    }

    private func recycle(_ panel: NSPanel) {
        discard(panel)
        if reusablePanel == nil { reusablePanel = panel }
    }

    private func discard(_ panel: NSPanel) {
        panel.orderOut(nil)
        panel.contentView = nil // Do not retain the previous session or its previews.
    }
}
