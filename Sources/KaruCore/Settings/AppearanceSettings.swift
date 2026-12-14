import AppKit

/// Settings › General › Appearance: follow the system (default), or force the
/// light / dark appearance app-wide.
///
/// Stored under `app.appearance` as `light` / `dark`; "system" removes the
/// key, and an absent or unknown value means system. Applying sets
/// `NSApp.appearance`, which every open window (editors, settings, panels)
/// follows at once. Parsing, mapping and persistence take an injectable
/// `UserDefaults` and never touch `NSApp`, so tests can use an isolated suite.
public enum AppAppearance: String, CaseIterable {
    case system, light, dark

    public static let defaultsKey = "app.appearance"

    /// The stored choice; absent or unreadable values mean `.system`.
    public static func stored(in defaults: UserDefaults = .standard) -> AppAppearance {
        parse(defaults.object(forKey: defaultsKey))
    }

    /// Only the persisted raw values (`light` / `dark`) select a fixed
    /// appearance; anything else (including the literal "system") is `.system`.
    public static func parse(_ value: Any?) -> AppAppearance {
        guard let raw = value as? String, let appearance = AppAppearance(rawValue: raw),
              appearance != .system else { return .system }
        return appearance
    }

    /// The value assigned to `NSApp.appearance`; nil follows the system.
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// Writes the choice without applying it: `.system` removes the key.
    public static func persist(_ appearance: AppAppearance, in defaults: UserDefaults = .standard) {
        if appearance == .system {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(appearance.rawValue, forKey: defaultsKey)
        }
    }

    /// Persists, then applies app-wide.
    @MainActor
    public static func set(_ appearance: AppAppearance, in defaults: UserDefaults = .standard) {
        persist(appearance, in: defaults)
        appearance.apply()
    }

    /// Applies the stored choice (launch, after a settings import). The
    /// diagnostic hooks in `AppDelegate` that force an appearance run after
    /// the launch call and so still win.
    @MainActor
    public static func applyStored(in defaults: UserDefaults = .standard) {
        stored(in: defaults).apply()
    }

    @MainActor
    func apply() {
        NSApp.appearance = nsAppearance
    }
}
