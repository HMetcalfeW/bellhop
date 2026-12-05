import Foundation
import Testing
@testable import Bellhop

/// Title and meta: the title wins its line; the meta sits beside it, shrinks, then drops to its
/// own line. Fake measures (7 pt a character for the title, 5 for the meta) keep the numbers plain.
private func plan(title: String = "Landing page hero animation", model: String? = "Sonnet 5.5",
                  folder: String? = "site", branch: String? = "hero-motion", width: CGFloat) -> RowText.MetaPlan {
    RowText.metaPlan(title: title, harness: "Claude Code", model: model, folder: folder, branch: branch, width: width,
                     measureTitle: { CGFloat($0.count) * 7 }, measureMeta: { CGFloat($0.count) * 5 })
}

private let titleWidth = CGFloat("Landing page hero animation".count) * 7  // 189
private func metaWidth(_ parts: [String]) -> CGFloat { CGFloat(parts.joined(separator: " · ").count) * 5 }

@Suite struct MetaPlanTests {
    private let full = ["Claude Code", "Sonnet 5.5", "site", "hero-motion"]

    @Test func everythingFitsBesideTheTitleOnOneLine() {
        let p = plan(width: titleWidth + RowText.metaGap + metaWidth(full))
        #expect(p.parts == full)
        #expect(p.placement == .inline)
    }

    @Test func theBranchGoesFirstThenTheFolder() {
        let noBranch = Array(full.prefix(3)), essential = Array(full.prefix(2))
        let w1 = titleWidth + RowText.metaGap + metaWidth(noBranch)
        #expect(plan(width: w1) == RowText.MetaPlan(parts: noBranch, placement: .inline))
        #expect(plan(width: w1 - 1) == RowText.MetaPlan(parts: essential, placement: .inline))
        let w2 = titleWidth + RowText.metaGap + metaWidth(essential)
        #expect(plan(width: w2) == RowText.MetaPlan(parts: essential, placement: .inline))
    }

    @Test func whenHarnessAndModelStillDoNotFitBesideTheTitleTheMetaGetsItsOwnLine() {
        let essential = Array(full.prefix(2))
        let w = titleWidth + RowText.metaGap + metaWidth(essential) - 1
        let p = plan(width: w)
        #expect(p.placement == .below)
        #expect(p.parts.prefix(2) == essential[...], "harness and model are still shown")
    }

    @Test func onItsOwnLineTheMetaKeepsFolderAndBranchWhenTheyFit() {
        let p = plan(title: String(repeating: "x", count: 80), width: metaWidth(full) + 1)
        #expect(p == RowText.MetaPlan(parts: full, placement: .below))
        let tight = plan(title: String(repeating: "x", count: 80), width: metaWidth(Array(full.prefix(3))) + 1)
        #expect(tight == RowText.MetaPlan(parts: Array(full.prefix(3)), placement: .below))
    }

    @Test func aTitleWiderThanTheColumnMovesTheMetaAwayAndKeepsAllOfIt() {
        let p = plan(title: String(repeating: "x", count: 100), width: 400)
        #expect(p.placement == .below)
        #expect(p.parts == full)
    }

    @Test func harnessAndModelAreNeverDroppedAtAnyWidth() {
        for model in ["Sonnet 5.5", nil] as [String?] {
            for width in stride(from: CGFloat(0), through: 700, by: 5) {
                let p = plan(model: model, width: width)
                #expect(p.parts.first == "Claude Code", "width \(width)")
                if let model { #expect(p.parts.dropFirst().first == model, "width \(width)") }
            }
        }
    }

    @Test func aWiderColumnNeverMovesTheMetaBackBelow() {
        var seenInline = false
        for width in stride(from: CGFloat(0), through: 700, by: 1) {
            let p = plan(width: width)
            if p.placement == .inline { seenInline = true }
            if seenInline { #expect(p.placement == .inline, "width \(width)") }
        }
        #expect(seenInline)
    }

    @Test func everyPartIsSeparatedByADot() {
        let p = plan(width: 700)
        #expect(p.text == "Claude Code · Sonnet 5.5 · site · hero-motion")
        #expect(p.text.contains("Sonnet 5.5 · site"), "not \"Sonnet 5.5 site\"")
        for n in 1...4 {
            let parts = Array(full.prefix(n))
            #expect(RowText.MetaPlan(parts: parts, placement: .inline).text.components(separatedBy: " · ").count == n)
        }
    }

    @Test func aLongModelIdIsCutInTheMiddleButStaysAPart() {
        let parts = RowText.metaParts(harness: "Codex CLI", model: "gpt-6.2-sol-experimental-preview", folder: nil, branch: nil)
        #expect(parts.count == 2)
        #expect(parts[1].count == RowText.modelLimit)
        #expect(parts[1].contains("…"))
    }

    @Test func missingPartsAreSkippedNotBlank() {
        #expect(RowText.metaParts(harness: "Claude Code", model: nil, folder: "", branch: nil) == ["Claude Code"])
        #expect(RowText.metaParts(harness: "Claude Code", model: "", folder: nil, branch: "x") == ["Claude Code", "x"])
    }
}

@Suite struct HistoryMetaFitTests {
    @Test func theFolderGoesWhenTheTitleNeedsTheRoom() {
        let fit = RowText.historyMetaText(title: "short", full: "Claude Code · site · 3h ago", short: "Claude Code · 3h ago",
                                          width: 300, measureTitle: { CGFloat($0.count) * 7 }, measureMeta: { CGFloat($0.count) * 5 })
        #expect(fit == "Claude Code · site · 3h ago")
        let tight = RowText.historyMetaText(title: String(repeating: "x", count: 40), full: "Claude Code · site · 3h ago",
                                            short: "Claude Code · 3h ago", width: 300,
                                            measureTitle: { CGFloat($0.count) * 7 }, measureMeta: { CGFloat($0.count) * 5 })
        #expect(tight == "Claude Code · 3h ago")
    }

    @Test func theShortFormKeepsHarnessModelAndAge() {
        let e = HistoryEntry(id: "h", agent: "claude", cwd: "/x/site", title: "t", lastActive: t0, origin: .unknown, originator: nil)
        let short = RowText.historyMetaShort(e, relative: "3h ago")
        #expect(short.hasPrefix(RowText.harnessText(harness: e.harnessLabel, model: e.modelLabel)))
        #expect(short.hasSuffix(" · 3h ago"))
        #expect(!short.contains("site"))
    }
}

@MainActor
@Suite struct RowMeasureTests {
    private func long() -> AgentSession {
        var s = session("l1")
        s.cwd = "/Users/h/Projects/site"
        s.model = "claude-sonnet-5-5"
        s.title = "Refactor the Codex hook installer to preserve user hooks and back up config"
        s.branch = "hero-motion"
        return s
    }

    @Test func aLongTitleSendsTheMetaToItsOwnLineAndMakesTheRowTaller() {
        let s = long()
        let labels = RowLabels([s])
        let p = RowMeasure.plan(s, labels: labels, peek: false)
        #expect(p.placement == .below)
        #expect(p.parts.prefix(2).joined(separator: " · ") == RowText.harnessText(s), "harness and model are kept")
        #expect(Metrics.rowHeight(s, labels: labels) == Metrics.rowBase + Metrics.metaLine)
        #expect(Metrics.rowHeight(s, peek: true, labels: labels) == Metrics.rowBase + Metrics.metaLine)
    }

    @Test func aShortTitleKeepsTheMetaBesideItAndTheRowAtItsUsualHeight() {
        var s = long()
        s.title = "Fix the parser"
        let labels = RowLabels([s])
        #expect(RowMeasure.plan(s, labels: labels, peek: false).placement == .inline)
        #expect(Metrics.rowHeight(s, labels: labels) == Metrics.rowBase)
        #expect(Metrics.rowHeight(s) == Metrics.rowBase, "without labels the height is the old one")
    }

    @Test func theListHeightCountsTheExtraLine() {
        let s = long()
        var quiet = long()
        quiet.title = "Fix the parser"
        let tall = Metrics.contentHeight([s], [], hooksInstalled: true)
        let flat = Metrics.contentHeight([quiet], [], hooksInstalled: true)
        #expect(tall - flat == Metrics.metaLine)
    }

    @Test func aRowWithoutChildrenDrawsNoChildLine() {
        #expect(!Metrics.hasChildren(session()))
    }
}
