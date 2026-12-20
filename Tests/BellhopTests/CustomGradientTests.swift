import Foundation
import Testing
@testable import Bellhop

@Suite struct CustomGradientTests {
    private final class Defaults: AppearanceDefaults {
        var value: Any?
        var writes = 0

        func object(forKey key: String) -> Any? { value }
        func set(_ value: Any?, forKey key: String) { self.value = value; writes += 1 }
        func removeObject(forKey key: String) { value = nil }
    }

    @Test func wholeIslandAndSamplePreviewChangesUntilApplySavesOnce() {
        let defaults = Defaults()
        let appearance = SettingsServices.appearance(defaults: defaults)
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        let ui = IslandUI(appearance: appearance)
        ui.settingsOpen = true
        ui.settingsModel = model
        model.perform(.appearance(.palette(.custom)))
        #expect(model.appearancePreview.customStops == Theme.initialCustomStops)
        #expect(model.appearancePreview.palette == .custom)
        #expect(model.appearance.preferences == .classic && defaults.writes == 0)

        model.editCustomGradientColor(.base, "#f10acc")
        model.editCustomGradientColor(.light, "ff7700")
        model.editCustomGradientColor(.shadow, "#001100")
        model.perform(.appearance(.finish(.rim)))
        model.dragAppearanceLight(.began, 0.7)
        #expect(model.holdsOpen && model.appearancePreview.light.rawValue == 75)
        model.dragAppearanceLight(.ended, 1)
        let expected = AppearancePreferences(palette: .custom, finish: .rim, light: .init(rawValue: 100)!,
                                             customStops: .init(base: "F10ACC", light: "FF7700", shadow: "001100")!)
        #expect(model.appearancePreview == expected && ui.surfaceAppearance == expected)
        #expect(!model.holdsOpen && appearance.preferences == .classic && defaults.writes == 0)
        ui.settingsOpen = false
        #expect(ui.surfaceAppearance == .classic)
        ui.settingsOpen = true

        model.perform(.appearance(.applyCustom))
        model.perform(.appearance(.applyCustom))
        #expect(model.customGradientDraft == nil && defaults.writes == 1)
        #expect(appearance.preferences == expected && ui.surfaceAppearance == expected)
        let reopened = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        reopened.perform(.appearance(.palette(.custom)))
        #expect(reopened.customGradientDraft?.input(.base) == "#F10ACC")
        #expect(reopened.appearancePreview == expected && defaults.writes == 1)
    }

    @Test(arguments: ["", "#123", "1234567", "#AABBCC80", "AABBCCFF", "ＡＢＣＤＥＦ",
                      "#12X456", "#123456\n", " #123456", "#1️⃣3456"])
    func invalidInputKeepsLastValidSwatchAndPreventsAnyWrite(_ input: String) {
        let defaults = Defaults()
        let model = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.base, "#AA1122")
        model.editCustomGradientColor(.base, input)
        model.editCustomGradientColor(.shadow, "#BBCCDD")
        #expect(model.customGradientDraft?.input(.base) == input)
        #expect(model.appearancePreview.customStops.base == "AA1122")
        #expect(model.appearancePreview.customStops.shadow == "BBCCDD")
        #expect(!model.keyRows.contains(.appearance(.applyCustom)))
        model.perform(.appearance(.applyCustom))
        #expect(model.appearance.preferences == .classic && defaults.writes == 0)
        model.editCustomGradientColor(.base, "#ffeeaa")
        #expect(model.keyRows.contains(.appearance(.applyCustom)))
        model.perform(.appearance(.applyCustom))
        #expect(model.appearance.preferences.customStops.base == "FFEEAA" && defaults.writes == 1)
    }

    @Test func cancelBackAndCloseDiscardDraftAndIgnoreStaleEdits() {
        let saved = AppearancePreferences(palette: .iris, finish: .mist)
        let model = SettingsModel.demo(route: .appearance, appearance: IslandAppearance(saved))
        for action in [SettingsAction.appearance(.cancelCustom), .back] {
            model.perform(.appearance(.palette(.custom)))
            model.editCustomGradientColor(.shadow, "#112233")
            model.perform(.appearance(.customColor(.shadow)))
            model.focusCustomGradientColor(.shadow, focused: true)
            #expect(model.customFieldFocus == .shadow && model.holdsOpen)
            model.perform(action)
            model.editCustomGradientColor(.shadow, "#EEEEEE")
            #expect(model.customGradientDraft == nil && model.appearancePreview == saved)
            #expect(model.customFieldFocus == nil && !model.holdsOpen)
        }
        model.perform(.openPage(.appearance))
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.base, "000000")
        model.islandClosed()
        #expect(model.customGradientDraft == nil && model.appearancePreview == saved)
    }

    @Test func resettingColorsPreviewsDefaultsAndPageResetRestoresClassic() throws {
        let defaults = Defaults()
        let saved = AppearancePreferences(palette: .custom, finish: .mist, light: .init(rawValue: 55)!,
                                          customStops: .init(base: "1100FF", light: "FF1100", shadow: "11FF00")!)
        try AppearancePreferences.Store(defaults: defaults).save(saved)
        let model = SettingsModel.demo(route: .appearance, appearance: SettingsServices.appearance(defaults: defaults))
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.shadow, "#")
        model.perform(.appearance(.resetCustomColors))
        #expect(model.appearancePreview.customStops == Theme.initialCustomStops)
        #expect(model.appearancePreview.finish == .mist && model.appearancePreview.light.rawValue == 55)
        #expect(model.customGradientDraft?.canApply == true && defaults.writes == 1)
        model.perform(.appearance(.cancelCustom))
        #expect(model.appearancePreview == saved && defaults.writes == 1)
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.shadow, "#")
        model.perform(.appearance(.reset))
        #expect(model.customGradientDraft == nil && defaults.writes == 2)
        #expect(model.appearancePreview == .classic && model.appearance.preferences.usesFullStateColors)
    }

    @Test func failedApplyKeepsDraftAndCanRetry() {
        var fail = true
        var saved: [AppearancePreferences] = []
        let appearance = IslandAppearance(.preview) {
            if fail { throw CocoaError(.fileWriteUnknown) }
            saved.append($0)
        }
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        model.perform(.appearance(.palette(.custom)))
        model.editCustomGradientColor(.base, "#112233")
        model.perform(.appearance(.applyCustom))
        #expect(model.status.isError && appearance.preferences == .preview)
        #expect(model.customGradientDraft?.input(.base) == "#112233" && saved.isEmpty)
        fail = false
        model.perform(.appearance(.applyCustom))
        #expect(model.status.text.isEmpty && saved == [appearance.preferences])
        #expect(model.customGradientDraft == nil && appearance.preferences.customStops.base == "112233")
    }

    @Test(arguments: ["FFFFFF", "000000", "FF00FF"])
    func equalColorExtremesRenderWithTextProtectionAndContrastCanKeepBlack(_ hex: String) throws {
        let appearance = IslandAppearance()
        let model = SettingsModel.demo(route: .appearance, appearance: appearance)
        model.perform(.appearance(.palette(.custom)))
        for stop in CustomGradientStop.allCases { model.editCustomGradientColor(stop, hex) }
        let size = CGSize(width: 384, height: 160)
        let request = try #require(IslandSurface.request(size: size, mode: .expanded, housing: .zero,
                                                        preferences: model.appearancePreview, scale: 1,
                                                        increasedContrast: false))
        let unprotected = try #require(IslandGradient.Request(appearance: model.appearancePreview, size: size, scale: 1,
                                                             kind: .list, bottomRadius: Metrics.bottomRadius(.expanded),
                                                             cameraHalfWidth: 0))
        #expect(request != unprotected)
        #expect(IslandGradient.render(request) != nil)
        #expect(IslandSurface.request(size: size, mode: .expanded, housing: .zero,
                                      preferences: model.appearancePreview, scale: 1, increasedContrast: true) == nil)
        model.perform(.appearance(.applyCustom))
        let stops = try #require(AppearancePreferences.GradientStops(base: hex, light: hex, shadow: hex))
        #expect(appearance.preferences.customStops == stops)
    }
}
