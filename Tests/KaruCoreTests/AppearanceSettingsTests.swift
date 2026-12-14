import AppKit
import Testing
@testable import KaruCore

/// The appearance setting's pure layer: parsing, persistence and the
/// `NSAppearance` mapping, all against isolated defaults.
@Suite("Appearance settings")
@MainActor
struct AppearanceSettingsTests {
    private func makeDefaults(_ tag: String) -> UserDefaults {
        let name = "AppearanceSettingsTests-\(tag)-\(UUID().uuidString)"
        let defaults = TestDefaults.make(name)
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func absentKeyMeansSystem() {
        let defaults = makeDefaults("absent")
        #expect(defaults.object(forKey: AppAppearance.defaultsKey) == nil)
        #expect(AppAppearance.stored(in: defaults) == .system)
    }

    @Test func lightAndDarkParse() {
        let defaults = makeDefaults("parse")
        defaults.set("light", forKey: AppAppearance.defaultsKey)
        #expect(AppAppearance.stored(in: defaults) == .light)
        defaults.set("dark", forKey: AppAppearance.defaultsKey)
        #expect(AppAppearance.stored(in: defaults) == .dark)
    }

    @Test func unknownValuesMeanSystem() {
        let defaults = makeDefaults("unknown")
        for value: Any in ["Dark", "sepia", "", "system", 1, true, ["dark"]] {
            defaults.set(value, forKey: AppAppearance.defaultsKey)
            #expect(AppAppearance.stored(in: defaults) == .system, "\(value)")
        }
    }

    @Test func persistingSystemRemovesTheKeyAndOthersStoreTheirRawValue() {
        let defaults = makeDefaults("persist")
        AppAppearance.persist(.dark, in: defaults)
        #expect(defaults.string(forKey: AppAppearance.defaultsKey) == "dark")
        AppAppearance.persist(.light, in: defaults)
        #expect(defaults.string(forKey: AppAppearance.defaultsKey) == "light")
        AppAppearance.persist(.system, in: defaults)
        #expect(defaults.object(forKey: AppAppearance.defaultsKey) == nil)
    }

    @Test func nsAppearanceMapping() {
        #expect(AppAppearance.system.nsAppearance == nil)
        #expect(AppAppearance.light.nsAppearance?.name == .aqua)
        #expect(AppAppearance.dark.nsAppearance?.name == .darkAqua)
    }

    /// `set` persists then applies app-wide; the app's appearance is restored
    /// before returning so no other test sees the forced one.
    @Test func setPersistsAndApplies() {
        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }
        let defaults = makeDefaults("set")

        AppAppearance.set(.dark, in: defaults)
        #expect(defaults.string(forKey: AppAppearance.defaultsKey) == "dark")
        #expect(app.appearance?.name == .darkAqua)

        AppAppearance.set(.system, in: defaults)
        #expect(defaults.object(forKey: AppAppearance.defaultsKey) == nil)
        #expect(app.appearance == nil)

        defaults.set("light", forKey: AppAppearance.defaultsKey)
        AppAppearance.applyStored(in: defaults)
        #expect(app.appearance?.name == .aqua)
    }

    /// Export / import carry the choice; unknown stored values are dropped on
    /// export, and an import rejects anything but `light` / `dark`.
    @Test func settingsArchiveCarriesTheAppearance() throws {
        #expect(SettingsArchive.keys.contains(AppAppearance.defaultsKey))
        let source = makeDefaults("export")
        source.set("dark", forKey: AppAppearance.defaultsKey)
        let data = try SettingsArchive.export(defaults: source, commands: [])
        let document = try SettingsArchive.decode(data, commands: [])
        #expect(document.preferences[AppAppearance.defaultsKey] == .string("dark"))

        source.set("sepia", forKey: AppAppearance.defaultsKey)
        let dropped = try SettingsArchive.decode(try SettingsArchive.export(defaults: source, commands: []), commands: [])
        #expect(dropped.preferences[AppAppearance.defaultsKey] == nil)

        for bad in ["system", "sepia", "Dark"] {
            var invalid = document
            invalid.preferences[AppAppearance.defaultsKey] = .string(bad)
            #expect(throws: SettingsArchive.Failure.self) { try SettingsArchive.validate(invalid, commands: []) }
        }
        var wrongType = document
        wrongType.preferences[AppAppearance.defaultsKey] = .bool(true)
        #expect(throws: SettingsArchive.Failure.self) { try SettingsArchive.validate(wrongType, commands: []) }
    }
}
