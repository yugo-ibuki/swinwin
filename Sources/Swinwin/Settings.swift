import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI
import SwitcherCore

@MainActor
final class Settings: ObservableObject {
    @Published var preferences = Preferences.load() {
        didSet {
            preferences.save()
            if oldValue.login != preferences.login { applyLoginPreference() }
            if oldValue.dockIcon != preferences.dockIcon { applyDockPreference() }
        }
    }

    @Published private(set) var accessibility = false
    @Published private(set) var screenRecording = false
    @Published private(set) var loginMessage = ""
    @Published private(set) var keyboardActive = false

    func refreshPermissions() {
        let ax = AXIsProcessTrusted(), recording = CGPreflightScreenCaptureAccess()
        if accessibility != ax { accessibility = ax }
        if screenRecording != recording { screenRecording = recording }
    }

    func setKeyboardActive(_ value: Bool) {
        if keyboardActive != value { keyboardActive = value }
    }

    func requestAccessibility() {
        if #available(macOS 27, *) {
            openAccessibilitySettings()
        } else {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        refreshPermissions()
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
        if #available(macOS 27, *), !screenRecording {
            openScreenRecordingSettings()
        }
    }

    func openAccessibilitySettings() {
        openSystemSettings("com.apple.preference.security?Privacy_Accessibility")
    }

    func openScreenRecordingSettings() {
        openSystemSettings("com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openSystemSettings(_ section: String) {
        if let url = URL(string: "x-apple.systempreferences:\(section)") { NSWorkspace.shared.open(url) }
    }

    func applyLoginPreference() {
        let service = SMAppService.mainApp
        do {
            if preferences.login && (service.status == .notRegistered || service.status == .notFound) { try service.register() }
            if !preferences.login && (service.status == .enabled || service.status == .requiresApproval) { try service.unregister() }
            refreshLoginStatus()
        } catch {
            loginMessage = "ログイン項目を変更できませんでした。アプリを「アプリケーション」に置いて再度お試しください。"
        }
    }

    func refreshLoginStatus() {
        let service = SMAppService.mainApp
        let message: String
        if preferences.login && service.status == .requiresApproval {
            message = "システム設定の「ログイン項目と機能拡張」で許可してください。"
        } else if preferences.login && service.status != .enabled {
            message = "ログイン項目が有効になっていません。アプリを「アプリケーション」に置き、設定を入れ直してください。"
        } else {
            message = ""
        }
        if loginMessage != message { loginMessage = message }
    }

    func applyDockPreference() { NSApp.setActivationPolicy(preferences.dockIcon ? .regular : .accessory) }

    func reset() {
        let wasOn = preferences.login
        preferences = Preferences()
        if wasOn { applyLoginPreference() }
    }
}

@MainActor
struct SettingsView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case general = "一般"
        case appSwitcher = "App Switcher"
        case appearance = "外観"
        case permissions = "権限"
        case about = "情報"

        var id: Self { self }
    }

    @ObservedObject var settings: Settings
    @State private var tab: Tab
    @State private var confirmReset = false

    init(settings: Settings, showPermissions: Bool = false) {
        self.settings = settings
        _tab = State(initialValue: showPermissions ? .permissions : .general)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("設定タブ", selection: $tab) {
                ForEach(Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            Group {
                switch tab {
                case .general: general
                case .appSwitcher: appSwitcher
                case .appearance: appearance
                case .permissions: permissions
                case .about: about
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 560, height: 500)
    }

    private var appSwitcher: some View {
        Form {
            Text("macOS 標準のアプリ切り替え画面にプレビューを追加する機能は未実装です。⌘ Tab は「一般」の全ウィンドウ切り替えで使います。")
                .foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }

    private var general: some View {
        Form {
            Section("ショートカット") {
                Toggle("全ウィンドウ切り替え（⌘ Tab）", isOn: $settings.preferences.allWindows)
                Toggle("現在のアプリ内で切り替え（⌥ Tab）", isOn: $settings.preferences.currentApp)
                Stepper("表示遅延: \(settings.preferences.delay) ms", value: $settings.preferences.delay, in: 0...1000, step: 10)
                Toggle("Shift で逆順に移動", isOn: $settings.preferences.reverseWithShift)
                Text("切り替え中は `（US 配列で Tab の上）または ← でも 1 つ前に戻れます。")
                    .font(.footnote).foregroundStyle(.secondary)
                if settings.preferences.allWindows {
                    Text("全ウィンドウ切り替え中は A で候補をアプリごとにまとめて表示できます。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("ディスプレイと Space") {
                Picker("切り替え画面の表示先", selection: $settings.preferences.placement) {
                    Text("Active Screen（前面ウィンドウの画面）").tag(ScreenPlacement.active)
                    Text("ポインターの画面").tag(ScreenPlacement.pointer)
                    Text("メインディスプレイ").tag(ScreenPlacement.primary)
                }
                Toggle("他のディスプレイのウィンドウを含める", isOn: $settings.preferences.otherScreens)
                Toggle("他の Space のウィンドウを含める（試験的）", isOn: $settings.preferences.otherSpaces)
                    .disabled(!SpaceAccess.isAvailable)
                if settings.preferences.otherScreens || (settings.preferences.otherSpaces && SpaceAccess.isAvailable) {
                    Text("切り替え中は ↑ / ↓ でページを移り、W でディスプレイ・Space 別、A でアプリ別にすべての候補をまとめて表示できます。Tab でウィンドウを選びます。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("バックグラウンド") {
                Toggle("ログイン時に起動", isOn: $settings.preferences.login)
                if !settings.loginMessage.isEmpty { Text(settings.loginMessage).foregroundStyle(.secondary) }
            }
        }.formStyle(.grouped)
    }

    private var appearance: some View {
        Form {
            Picker("外観", selection: $settings.preferences.appearance) {
                Text("システム設定に従う").tag("system")
                Text("ライト").tag("light")
                Text("ダーク").tag("dark")
            }
            Slider(value: $settings.preferences.thumbnailWidth, in: 120...280, step: 1) { Text("サムネイルサイズ") }
            Toggle("高品質のサムネイル", isOn: $settings.preferences.highQuality)
            Toggle("大きなアプリアイコンを表示", isOn: $settings.preferences.largeIcons)
            Toggle("閉じるときにフェードアウト", isOn: $settings.preferences.fadeOut)
            Toggle("Dock に表示", isOn: $settings.preferences.dockIcon)
            LabeledContent("メニューバーに表示", value: "オン（常時）")
        }.formStyle(.grouped)
    }

    private var accessibilityPermissionName: String {
        if #available(macOS 27, *) { return "システムとアプリの保護の上書き" }
        return "アクセシビリティ"
    }

    private var screenRecordingPermissionName: String {
        if #available(macOS 27, *) { return "画面収録とシステムオーディオ録音" }
        return "画面収録"
    }

    private var permissionRequestTitle: String {
        if #available(macOS 27, *) { return "設定で許可する" }
        return "許可をリクエスト"
    }

    private var permissions: some View {
        Form {
            Section(accessibilityPermissionName) {
                LabeledContent("状態", value: settings.accessibility ? "許可済み" : "未許可")
                Text("ショートカットの置き換えと対象ウィンドウの前面化に必要です。未許可のときは標準のショートカットを横取りしません。")
                Button(permissionRequestTitle) { settings.requestAccessibility() }.disabled(settings.accessibility)
                Button("\(accessibilityPermissionName)設定を開く") { settings.openAccessibilitySettings() }
                if #available(macOS 27, *), !settings.accessibility {
                    Text("一覧に swinwin がない場合は、＋から「アプリケーション」の swinwin.app を手動で追加し、許可してください。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if settings.accessibility && !settings.keyboardActive {
                    Text("キー入力を受信できません。入力監視の設定を確認し、swinwin を再起動してください。")
                    Button("入力監視設定を開く") { settings.openSystemSettings("com.apple.preference.security?Privacy_ListenEvent") }
                }
            }
            Section(screenRecordingPermissionName) {
                LabeledContent("状態", value: settings.screenRecording ? "許可済み" : "未許可")
                Text("プレビューに使用します。未許可でも切り替えは可能です。許可を変更したあと、再起動が必要な場合があります。")
                Button(permissionRequestTitle) { settings.requestScreenRecording() }.disabled(settings.screenRecording)
                Button("\(screenRecordingPermissionName)設定を開く") { settings.openScreenRecordingSettings() }
                if #available(macOS 27, *), !settings.screenRecording {
                    Text("一覧に swinwin がない場合は、＋から「アプリケーション」の swinwin.app を手動で追加し、許可してください。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }.formStyle(.grouped)
    }

    private var about: some View {
        Form {
            LabeledContent("swinwin", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "開発ビルド")
            Link("GitHub", destination: URL(string: "https://github.com/yugo-ibuki/swinwin")!)
            Button("初期設定に戻す…") { confirmReset = true }
                .confirmationDialog("設定を初期値に戻しますか？", isPresented: $confirmReset) {
                    Button("初期設定に戻す", role: .destructive) { settings.reset() }
                }
        }.formStyle(.grouped)
    }
}
