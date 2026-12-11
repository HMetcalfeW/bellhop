import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum.

@Suite struct HarnessCatalogUnsetTextTests {
    /// What a row says when nothing sets it (5.2, 5.3, mock-up A). A row not named here says "Default",
    /// and a list "None".
    private static let unsetText: [String: String] = [
        "claude.effortCap": "None", "claude.fast": "Off", "claude.compactOn": "On", "claude.idleCompact": "On",
        "claude.memory": "On", "claude.subagentModel": "Same as session", "claude.blockBypass": "Off",
        "claude.statusLine": "None", "claude.commitTrailer": "On", "claude.prLine": "On",
        "claude.retention": "30 days",
        "codex.reviewModel": "Same as session", "codex.subagentModel": "Same as session",
        "codex.subagentEffort": "Same as session", "codex.maxThreads": "Codex decides", "codex.agentsOn": "On",
        "codex.notifications": "On", "codex.provider": "OpenAI",
    ]

    @Test func theCatalogHoldsTheUnsetTextOfEachRowThatIsNotDefault() {
        for setting in HarnessCatalog.all {
            #expect(setting.unsetText == Self.unsetText[setting.id], "\(setting.id)")
        }
    }

    @Test func aToggleReadsItsDefaultStateWhenUnsetNeverDefault() {
        let toggles = HarnessCatalog.all.filter { $0.kind == .toggle && !$0.path.contains(.each) }
        #expect(toggles.count == 9)
        for setting in toggles {
            #expect(["On", "Off"].contains(setting.unsetText ?? "Default"), "\(setting.id)")
        }
    }
}
