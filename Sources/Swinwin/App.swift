import AppKit
import SwiftUI

@MainActor
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleCloseShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // The menu-bar-only app can receive key events without an active app menu.
        if !handleCloseShortcut(event) { super.sendEvent(event) }
    }

    private func handleCloseShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        if !event.isARepeat { performClose(nil) }
        return true
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings()
    private lazy var switcher = Switcher(settings: settings)
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var permissionTimer: Timer?
    private var requestsAccessibility: Bool { CommandLine.arguments.contains("--request-accessibility") }
    private var requestsScreenRecording: Bool { CommandLine.arguments.contains("--request-screen-recording") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        settings.applyDockPreference()
        // Register on first run; respect any subsequent removal via System Settings.
        if !UserDefaults.standard.bool(forKey: "completedFirstLaunch") {
            UserDefaults.standard.set(true, forKey: "completedFirstLaunch")
            settings.applyLoginPreference()
            openSettings()
        }
        settings.refreshLoginStatus()
        createMenu()
        switcher.refresh()
        let needsAccessibility = requestsAccessibility && !settings.accessibility
        let needsScreenRecording = requestsScreenRecording && !settings.screenRecording
        if needsAccessibility || needsScreenRecording {
            openSettings()
            // If both were reset, leave the second request to the buttons in the Permissions tab.
            if needsAccessibility { settings.requestAccessibility() }
            else if needsScreenRecording { settings.requestScreenRecording() }
        }
        permissionTimer = Timer(timeInterval: 1, target: self, selector: #selector(refreshPermissions), userInfo: nil, repeats: true)
        if let permissionTimer { RunLoop.main.add(permissionTimer, forMode: .common) }
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
                                                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--smoke-test-same-app"), args.count == index + 3 {
            let bundle = args[index + 1]
            let resultURL = URL(fileURLWithPath: args[index + 2])
            Task { [weak self] in
                guard let self else { return }
                let result = await self.switcher.smokeTestSameApp(bundleIdentifier: bundle)
                try? result.write(to: resultURL, atomically: true, encoding: .utf8)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        switcher.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    private func createMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "swinwin")
        if item.button?.image == nil { item.button?.title = "SW" }
        item.button?.toolTip = "swinwin"
        let menu = NSMenu()
        let preferences = menu.addItem(withTitle: "swinwin の設定…", action: #selector(openSettings), keyEquivalent: ",")
        preferences.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "swinwin を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let window = SettingsWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 500),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "swinwin の設定"
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SettingsView(settings: settings,
                                                                                       showPermissions: requestsAccessibility || requestsScreenRecording))
            window.center()
            settingsWindow = window
        }
        settings.refreshLoginStatus()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func refreshPermissions() { switcher.refresh() }
    @objc private func displaysChanged() { switcher.displaysChanged() }
    @objc private func activeSpaceChanged() { switcher.activeSpaceChanged() }
}

@main
struct SwinwinApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
