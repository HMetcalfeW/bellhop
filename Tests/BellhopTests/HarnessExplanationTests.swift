import Testing

@testable import BellhopSupport

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum.

@Suite struct HarnessExplanationTests {
    private static func isOneSentence(_ text: String) -> Bool {
        !text.isEmpty && text.first?.isWhitespace == false && text.hasSuffix(".")
            && !text.contains(". ") && !text.contains(where: \.isNewline)
    }

    @Test func everyCatalogSettingCarriesItsOwnSentence() {
        for setting in HarnessCatalog.all {
            #expect(Self.isOneSentence(setting.explanation), "\(setting.id): \(setting.explanation)")
            #expect(setting.explanation == HarnessExplanation.byID[setting.id], "\(setting.id)")
        }
    }

    @Test func everyExplanationBelongsToACatalogSetting() {
        let ids = Set(HarnessCatalog.all.map(\.id))
        #expect(HarnessExplanation.byID.keys.filter { !ids.contains($0) }.sorted() == [])
    }
}
