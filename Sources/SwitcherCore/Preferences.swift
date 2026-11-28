import Foundation

public struct Preferences: Codable, Equatable {
    public var allWindows = true
    public var currentApp = true
    public var delay = 80
    public var placement = ScreenPlacement.active
    public var otherScreens = false
    // Optional on disk so settings from before Space support still decode unchanged.
    private var includesOtherSpaces: Bool?
    public var otherSpaces: Bool {
        get { includesOtherSpaces ?? false }
        set { includesOtherSpaces = newValue ? true : nil }
    }
    public var reverseWithShift = false
    public var appearance = "system"
    public var thumbnailWidth = 176.0
    public var highQuality = true
    public var largeIcons = true
    public var fadeOut = true
    public var dockIcon = false
    public var login = true

    public init() {}

    private static let key = "preferences.v1"

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), let stored = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
        return stored
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? PropertyListEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
