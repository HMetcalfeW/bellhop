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

    @Test func bothHarnessesAreCoveredInFull() {
        let explained = HarnessCatalog.all.filter { !$0.explanation.isEmpty }
        #expect(explained.filter { $0.harness == .claude }.count == 64)
        #expect(explained.filter { $0.harness == .codex }.count == 52)
    }

    @Test(arguments: ["", "No stop", "Two. Sentences.", " Leading.", "Trailing. ", "Two\nlines."])
    func theSentenceRuleRejects(_ text: String) {
        #expect(!Self.isOneSentence(text))
    }

    @Test func aSettingBuiltWithoutAnExplanationHasNone() {
        let setting = HarnessSetting(id: "claude.model", harness: .claude, group: .model, label: "Model",
                                     path: [.key("model")], kind: .choice, tier: .edit, read: .scalar)
        #expect(setting.explanation == "")
    }
}
