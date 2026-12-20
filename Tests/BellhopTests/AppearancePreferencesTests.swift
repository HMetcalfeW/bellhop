import Foundation
import Testing
@testable import Bellhop

@Suite struct AppearancePreferencesTests {
    private typealias Store = AppearancePreferences.Store
    private typealias Stops = AppearancePreferences.GradientStops

    private final class Defaults: AppearanceDefaults {
        var values: [String: Any] = [:]
        private(set) var writes = 0

        func object(forKey key: String) -> Any? { values[key] }

        func set(_ value: Any?, forKey key: String) {
            writes += 1
            values[key] = value
        }

        func removeObject(forKey key: String) {
            writes += 1
            values.removeValue(forKey: key)
        }
    }

    @Test func missingPreferencesUseClassicWithoutWriting() {
        let defaults = Defaults()
        let preferences = Store(defaults: defaults).load()

        #expect(preferences == .classic)
        #expect(preferences.palette == .classic)
        #expect(preferences.usesFullStateColors)
        #expect(preferences.gradientStops == nil)
        #expect(preferences.detail == .standard)
        #expect(Theme.surface == .black)
        #expect(Theme.decisionBell == Phase.attention.tint)
        #expect(defaults.values.isEmpty)
        #expect(defaults.writes == 0)
    }

    @Test func choosingFocusKeepsBlackAndQuietsRoutineMarks() throws {
        let defaults = Defaults()
        try Store(defaults: defaults).save(AppearancePreferences(palette: .focus))
        let preferences = Store(defaults: defaults).load()

        #expect(preferences.palette == .focus)
        #expect(!preferences.usesFullStateColors)
        #expect(preferences.gradientStops == nil)
        #expect(preferences.detail == .standard)
    }

    @Test(arguments: [
        (AppearancePreferences.Palette.glacier, "2975FF", "1AE7EC", "7842FC"),
        (.iris, "9053FF", "EF74ED", "495DFF"),
        (.ember, "E23468", "FFB455", "8B3FFF"),
        (.jade, "10977A", "B9FC75", "1381E3"),
        (.pearl, "8595BC", "FFE6CF", "C79AB9"),
        (.dune, "D0A878", "FFE3BC", "725A50"),
        (.custom, "566AFF", "F7A1BC", "A42ADE"),
    ])
    func palettesUseTheSpecifiedSRGBStops(
        palette: AppearancePreferences.Palette, base: String, light: String, shadow: String
    ) throws {
        let preferences = AppearancePreferences(palette: palette)
        let stops = try #require(preferences.gradientStops)

        #expect(stops.base == base)
        #expect(stops.light == light)
        #expect(stops.shadow == shadow)
        #expect(!preferences.usesFullStateColors)
    }

    @Test func previewUsesTheReferenceAppearance() {
        let preferences = AppearancePreferences.preview

        #expect(preferences.palette == .glacier)
        #expect(preferences.finish == .silk)
        #expect(preferences.light.rawValue == 80)
        #expect(preferences.detail == .standard)
    }

    @Test func lightAcceptsOnlyTheFivePointStepsFromTenToOneHundred() {
        let accepted = (-5...105).compactMap(AppearancePreferences.Light.init(rawValue:)).map(\.rawValue)

        #expect(accepted == Array(stride(from: 10, through: 100, by: 5)))
    }

    @Test func stopsAcceptOpaqueSRGBAndRejectOtherForms() throws {
        let stops = try #require(Stops(base: "000000", light: "ffffff", shadow: "1a2B3c"))

        #expect(stops.base == "000000")
        #expect(stops.light == "FFFFFF")
        #expect(stops.shadow == "1A2B3C")
        for invalid in ["FFF", "#FFFFFF", "FFFFFFFF", "+12345", "Ａ０００００", "12345G"] {
            #expect(Stops(base: "000000", light: invalid, shadow: "000000") == nil)
        }
    }

    @Test func retainingCustomStopsAndFinishAllowsIndependentDetailAndPaletteChanges() throws {
        let defaults = Defaults()
        let custom = try #require(Stops(base: "112233", light: "EEFFAA", shadow: "102030"))
        let light = try #require(AppearancePreferences.Light(rawValue: 25))
        var expected = AppearancePreferences(palette: .custom, finish: .rim, light: light, detail: .brief, customStops: custom)
        var store = Store(defaults: defaults)
        try store.save(expected)

        store = Store(defaults: defaults)
        #expect(store.load() == expected)
        #expect(store.load().gradientStops == custom)

        var edited = store.load()
        edited.detail = .detailed
        expected.detail = .detailed
        try store.save(edited)
        #expect(Store(defaults: defaults).load() == expected)

        edited = store.load()
        edited.palette = .focus
        expected.palette = .focus
        try store.save(edited)
        #expect(Store(defaults: defaults).load() == expected)
        #expect(store.load().gradientStops == nil)
    }

    @Test func savedCustomPaletteKeepsItsIdentityEvenWithDuneStops() throws {
        let defaults = Defaults()
        defaults.values[Store.key] = Data("""
            {"palette":"custom","finish":"silk","light":80,"detail":"standard",
             "customStops":{"base":"D0A878","light":"FFE3BC","shadow":"725A50"}}
            """.utf8)

        let preferences = Store(defaults: defaults).load()
        let duneStops = try #require(AppearancePreferences(palette: .dune).gradientStops)
        #expect(preferences.palette == .custom)
        #expect(preferences.gradientStops == duneStops)
        #expect(defaults.writes == 0)
    }

    @Test func resetClearsOnlyAppearanceAndReturnsToClassic() throws {
        let defaults = Defaults()
        defaults.values["unrelated"] = true
        let store = Store(defaults: defaults)
        try store.save(AppearancePreferences(palette: .dune, finish: .mist, detail: .detailed))
        #expect(store.load().palette == .dune)
        #expect(store.load().finish == .mist)

        store.reset()

        #expect(Store(defaults: defaults).load() == .classic)
        #expect(defaults.values[Store.key] == nil)
        #expect(defaults.values["unrelated"] as? Bool == true)
    }

    @Test func malformedPreferencesFallBackToClassicWithoutRepairWrites() throws {
        let defaults = Defaults()
        let store = Store(defaults: defaults)
        let invalidValues: [Any] = [true, "focus", Data(), Data("{bad JSON".utf8), Data("{}".utf8)]
        for value in invalidValues {
            defaults.values[Store.key] = value
            #expect(store.load() == .classic)
        }

        let validFixture: [String: Any] = [
            "palette": "ember", "finish": "silk", "detail": "brief", "light": 80,
            "customStops": ["base": "112233", "light": "FFFFFF", "shadow": "123456"],
        ]
        defaults.values[Store.key] = try JSONSerialization.data(withJSONObject: validFixture)
        #expect(store.load().palette == .ember)

        let invalidFields: [(String, Any?)] = [
            ("palette", "unknown"), ("finish", "unknown"), ("detail", "unknown"),
            ("light", 5), ("light", 12), ("light", 105), ("light", true), ("light", "80"), ("light", 82.5),
            ("customStops", ["base": "123456", "light": "FFFFFF", "shadow": "oops"]),
            ("customStops", nil), ("detail", nil),
        ]
        for (key, value) in invalidFields {
            var fixture = validFixture
            fixture[key] = value
            defaults.values[Store.key] = try JSONSerialization.data(withJSONObject: fixture)
            #expect(store.load() == .classic, "invalid \(key): \(String(describing: value))")
        }
        #expect(defaults.writes == 0)
    }
}
