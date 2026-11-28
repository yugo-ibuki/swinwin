import AppKit
import ScreenCaptureKit
import SwiftUI

@MainActor
final class OverlayModel: ObservableObject {
    let windows: [WindowInfo]
    let cardWidth: CGFloat
    let showIcons: Bool
    let highQuality: Bool
    var onClick: ((CGWindowID) -> Void)?
    @Published var selected: CGWindowID
    @Published private(set) var previews: [CGWindowID: NSImage] = [:]
    private var captureTask: Task<Void, Never>?

    init(windows: [WindowInfo], selected: CGWindowID, cardWidth: CGFloat, showIcons: Bool, highQuality: Bool) {
        self.windows = windows
        self.selected = selected
        self.cardWidth = cardWidth
        self.showIcons = showIcons
        self.highQuality = highQuality
    }

    func loadPreviews(visibleCount: Int, scale: CGFloat) {
        guard captureTask == nil else { return }
        captureTask = Task { [weak self] in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  !Task.isCancelled else { return }
            let sources = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            var attempted = Set<CGWindowID>()
            while !Task.isCancelled, let model = self {
                guard let center = model.windows.firstIndex(where: { $0.id == model.selected }) else { return }
                let lower = max(0, center - visibleCount), upper = min(model.windows.count - 1, center + visibleCount)
                let nearby = (lower...upper).sorted { abs($0 - center) < abs($1 - center) }
                guard let next = nearby.first(where: { !attempted.contains(model.windows[$0].id) }) else {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let window = model.windows[next]
                let id = window.id
                attempted.insert(id)
                // Keep only the nearby previews so long sessions don't accumulate full-window images.
                for id in Array(model.previews.keys) where !nearby.contains(where: { model.windows[$0].id == id }) {
                    model.previews[id] = nil
                    attempted.remove(id)
                }
                guard let source = sources[id], source.owningApplication?.processID == window.pid,
                      source.frame.width > 0, source.frame.height > 0 else { continue }
                let configuration = SCStreamConfiguration()
                let factor: CGFloat = model.highQuality ? max(1, scale) : 1
                let ratio = min((model.cardWidth - 16) * factor / source.frame.width,
                                model.cardWidth * 0.62 * factor / source.frame.height)
                configuration.width = max(2, Int(source.frame.width * ratio))
                configuration.height = max(2, Int(source.frame.height * ratio))
                configuration.showsCursor = false
                let filter = SCContentFilter(desktopIndependentWindow: source)
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration), !Task.isCancelled {
                    model.previews[id] = NSImage(cgImage: image, size: .zero)
                }
            }
        }
    }

    func stop() { captureTask?.cancel(); captureTask = nil; onClick = nil }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @Environment(\.colorScheme) private var colorScheme
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(model.windows) { window in
                        Button { model.onClick?(window.id) } label: { card(window) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(window.label)
                            .id(window.id)
                    }
                }.padding(10)
            }
            .onAppear { proxy.scrollTo(model.selected, anchor: .center) }
            .onChange(of: model.selected) { _, id in proxy.scrollTo(id, anchor: .center) }
        }
        .frame(width: width, height: height)
        .background((colorScheme == .dark ? Color(white: 0.13) : Color(white: 0.25)).opacity(0.96))
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.18)) }
        .foregroundStyle(.white)
    }

    private func card(_ window: WindowInfo) -> some View {
        let selected = model.selected == window.id
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.27))
                if let preview = model.previews[window.id] {
                    Image(nsImage: preview).resizable().interpolation(model.highQuality ? .high : .medium).scaledToFit()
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

@MainActor
final class Overlay {
    private var panel: NSPanel?

    func show(_ model: OverlayModel, on screen: NSScreen, appearance: String, capture: Bool) {
        let available = screen.visibleFrame
        let desired = CGFloat(model.windows.count) * (model.cardWidth + 8) + 12
        let width = min(max(model.cardWidth + 20, available.width - 28), desired)
        let height = ceil(model.cardWidth * 0.62 + 60)
        let frame = CGRect(x: available.midX - width / 2, y: available.midY - height / 2, width: width, height: height).integral
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.appearance = appearance == "system" ? nil : NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        panel.contentView = OverlayHostingView(rootView: OverlayView(model: model, width: frame.width, height: frame.height))
        panel.orderFrontRegardless()
        self.panel = panel
        if capture { model.loadPreviews(visibleCount: Int(ceil(width / (model.cardWidth + 8))), scale: screen.backingScaleFactor) }
    }

    func hide(fade: Bool) {
        guard let panel else { return }
        self.panel = nil
        panel.ignoresMouseEvents = true
        if fade {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                panel.animator().alphaValue = 0
            } completionHandler: { panel.orderOut(nil) }
        } else {
            panel.orderOut(nil)
        }
    }
}
