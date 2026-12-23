import Foundation
import Testing
@testable import Bellhop

@Suite struct AppearancePageTests {
    private final class Defaults: AppearanceDefaults {
        var value: Any?
        var writes = 0

        func object(forKey key: String) -> Any? { value }
        func set(_ value: Any?, forKey key: String) { self.value = value; writes += 1 }
        func removeObject(forKey key: String) { value = nil; writes += 1 }
    }

    @Test func openingAndBackDoNotWriteAndKeepTheRootKeyboardPosition() {
        let defaults = Defaults()
        let model = SettingsModel.demo(route: .root, appearance: SettingsServices.appearance(defaults: defaults))
        let row = SettingsAction.openPage(.appearance)
        model.highlight(row)
        model.perform(model.activation(of: row))
        #expect(model.route == .appearance && model.keyFocus == nil)
        #expect(model.pageTitle == "Appearance")
        model.perform(model.keyBack()!)
        #expect(model.route == .root && model.keyFocus == row && model.reveal == row)
        #expect(model.returnedRootRow == .appearance)
        model.clearKeyFocus()
        model.perform(row)
        model.perform(.back)
        #expect(model.keyFocus == nil && model.reveal == row)
        #expect(defaults.writes == 0)
    }

    @Test func paletteFinishAndLightPreserveDetailAndCustomColorsUntilReset() throws {
        let defaults = Defaults()
        let store = AppearancePreferences.Store(defaults: defaults)
        let stops = try #require(AppearancePreferences.GradientStops(base: "001122", light: "CCDDEE", shadow: "554433"))
        let original = AppearancePreferences(palette: .custom, finish: .mist, detail: .detailed, customStops: stops)
        try store.save(original)
        let appearance = SettingsServices.appearance(defaults: defaults)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        #expect(appearance.preferences == original)
        let dune = SettingsAction.appearance(.palette(.dune))
        #expect(Array(model.keyRows.dropFirst(8).prefix(3)) == [
            .appearance(.palette(.pearl)), dune, .appearance(.palette(.custom)),
        ])
        model.highlight(dune)
        model.perform(model.activation(of: dune))
        model.perform(.appearance(.finish(.rim)))
        model.perform(.appearance(.dim))
        let saved = AppearancePreferences(palette: .dune, finish: .rim, light: .init(rawValue: 75)!,
                                          detail: .detailed, customStops: stops)
        #expect(appearance.preferences == saved && model.appearancePreview == saved)
        #expect(SettingsServices.appearance(defaults: defaults).preferences == saved)
        #expect(defaults.writes == 4)

        model.perform(.appearance(.palette(.focus)))
        #expect(appearance.preferences.gradientStops == nil && !appearance.preferences.usesFullStateColors)
        model.perform(.appearance(.reset))
        #expect(appearance.preferences.usesFullStateColors)
        #expect(SettingsServices.appearance(defaults: defaults).preferences == .classic)
        #expect(model.keyRows.contains(.appearance(.palette(.custom))))
    }

    @Test func previewSizeUsesTheKeyboardAndLeavesSavedAppearanceAndSoundAlone() {
        let defaults = Defaults()
        let model = SettingsModel.demo(route: .root, appearance: SettingsServices.appearance(defaults: defaults))
        let peek = SettingsAction.appearance(.preview(.peek))
        let expanded = SettingsAction.appearance(.preview(.expanded))
        let sound = model.settings
        model.perform(peek)
        #expect(model.appearancePreviewMode == .expanded)

        model.perform(.openPage(.appearance))
        #expect(Array(model.keyRows.prefix(2)) == [expanded, peek])
        model.highlight(peek)
        model.perform(model.activation(of: peek))
        #expect(model.appearancePreviewMode == .peek)
        #expect(model.keyFocus == peek && model.reveal == peek)
        model.perform(.back)
        model.perform(.openPage(.appearance))
        #expect(model.appearancePreviewMode == .peek)
        model.perform(expanded)
        #expect(model.appearancePreviewMode == .expanded)
        #expect(model.appearance.preferences == .classic && defaults.writes == 0)
        #expect(model.settings == sound)
    }

    @Test func detailIsAKeyboardChoiceThatReopensWithOtherAppearanceValuesIntact() throws {
        let defaults = Defaults()
        let store = AppearancePreferences.Store(defaults: defaults)
        var expected = AppearancePreferences(palette: .iris, finish: .rim, light: .init(rawValue: 40)!)
        try store.save(expected)
        let model = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        let action = SettingsAction.appearance(.detail(.brief))
        model.highlight(action)
        #expect(model.reveal == action)
        model.perform(model.activation(of: action))
        expected.detail = .brief
        #expect(model.appearancePreview == expected)
        #expect(model.keyFocus == action)
        #expect(SettingsServices.appearance(defaults: defaults).preferences == expected)
        model.perform(.back)
        model.perform(.openPage(.appearance))
        #expect(model.appearancePreview.detail == .brief)
    }

    @Test func blackPalettesSkipGradientControlsAndIgnoreStaleActions() {
        let defaults = Defaults()
        let model = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        let offered: [AppearancePreferences.Palette] = [.classic, .focus, .glacier, .iris, .ember, .jade, .pearl, .dune]
        let palettes = offered.map { SettingsAction.appearance(.palette($0)) }
        let details = AppearancePreferences.Detail.allCases.map { SettingsAction.appearance(.detail($0)) }
        let sizes = AppearancePreviewMode.allCases.map { SettingsAction.appearance(.preview($0)) }
        let palettesWithCustom = sizes + palettes + [.appearance(.palette(.custom))]
        #expect(model.keyRows == palettesWithCustom + details + [.appearance(.reset)])
        model.perform(.appearance(.finish(.rim)))
        model.perform(.appearance(.brighten))
        model.dragAppearanceLight(.began, 0)
        model.dragAppearanceLight(.ended, 0)
        #expect(defaults.writes == 0 && !model.holdsOpen)
        model.perform(.appearance(.palette(.glacier)))
        #expect(model.keyRows == palettesWithCustom + [.appearance(.finish(.silk)), .appearance(.finish(.mist)),
                                                        .appearance(.finish(.rim)), .appearance(.dim), .appearance(.brighten)]
                    + details + [.appearance(.reset)])
        model.perform(.back)
        model.perform(.appearance(.palette(.classic)))
        #expect(defaults.writes == 1 && model.appearance.preferences.palette == .glacier)
    }

    @Test func customIsAvailableWithTheInitialStopsFromAnyPalette() {
        let appearance = IslandAppearance(AppearancePreferences(palette: .custom))
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        #expect(model.keyRows.contains(.appearance(.palette(.custom))))
        model.perform(.appearance(.palette(.iris)))
        #expect(model.keyRows.contains(.appearance(.palette(.custom))))
        #expect(appearance.preferences.customStops == Theme.initialCustomStops)
    }

    @Test func lightDragPreviewsSteppedValuesAndSavesOnceOnRelease() {
        let defaults = Defaults()
        let model = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        model.perform(.appearance(.palette(.glacier)))
        model.dragAppearanceLight(.began, 0.25)
        #expect(model.holdsOpen && model.appearancePreview.light.rawValue == 35)
        model.dragAppearanceLight(.changed, 0.5)
        #expect(model.appearancePreview.light.rawValue == 55)
        #expect(defaults.writes == 1 && model.appearance.preferences.light == .reference)
        model.dragAppearanceLight(.ended, 1)
        #expect(!model.holdsOpen && defaults.writes == 2)
        #expect(model.appearance.preferences.light.rawValue == 100)
        model.perform(.appearance(.brighten))
        #expect(defaults.writes == 2)
        model.dragAppearanceLight(.began, 0)
        model.perform(.back)
        model.dragAppearanceLight(.ended, 0)
        #expect(!model.holdsOpen && defaults.writes == 2)
        #expect(model.appearancePreview.light.rawValue == 100)
    }

    @Test func closingTheIslandDiscardsTheUnfinishedLightDrag() {
        let appearance = IslandAppearance(.preview)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        model.dragAppearanceLight(.began, 0)
        #expect(model.appearancePreview.light.rawValue == 10)
        model.islandClosed()
        model.perform(.open)
        model.perform(.openPage(.appearance))
        model.dragAppearanceLight(.ended, 0)
        #expect(model.appearancePreview.light == .reference && !model.holdsOpen)
    }

    @Test func aFailedSaveKeepsTheLastSavedAppearanceAndARepeatCanRecover() {
        enum Failure: Error { case writing }
        var shouldFail = true
        let appearance = IslandAppearance(.preview) { _ in
            if shouldFail { throw Failure.writing }
        }
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        model.perform(.appearance(.palette(.pearl)))
        #expect(model.status.isError && !model.status.text.isEmpty)
        #expect(model.appearancePreview == .preview && appearance.preferences == .preview)
        shouldFail = false
        model.perform(.appearance(.palette(.pearl)))
        #expect(model.status.text.isEmpty && appearance.preferences.palette == .pearl)
    }

    @Test func invalidSavedPreferencesFallBackWithoutOverwritingTheStoredValue() {
        let defaults = Defaults()
        let malformed = Data("bad".utf8)
        defaults.value = malformed
        let appearance = SettingsServices.appearance(defaults: defaults)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        #expect(model.appearancePreview == .classic)
        #expect(defaults.writes == 0 && defaults.value as? Data == malformed)
        model.perform(.appearance(.palette(.jade)))
        #expect(defaults.writes == 1 && SettingsServices.appearance(defaults: defaults).preferences.palette == .jade)
    }
}
