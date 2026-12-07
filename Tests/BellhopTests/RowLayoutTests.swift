import Foundation
import Testing
@testable import Bellhop

/// Title and meta: the title wins its line; the meta sits beside it, shrinks, then drops to its
/// own line. Fake measures (7 pt a character for the title, 5 for the meta) keep the numbers plain.
private func plan(title: String = "Landing page hero animation", model: String? = "Sonnet 5.5",
                  folder: String? = "site", branch: String? = "hero-motion",
                  keepsFolder: Bool = false, compactFolder: String? = nil, width: CGFloat) -> RowText.MetaPlan {
    RowText.metaPlan(title: title, harness: "Claude Code", model: model, folder: folder, branch: branch,
                     keepsFolder: keepsFolder, compactFolder: compactFolder, width: width,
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

    @Test func theDistinguishingFolderMovesBelowInsteadOfDisappearing() {
        let width = titleWidth + RowText.metaGap + metaWidth(Array(full.prefix(2)))
        #expect(plan(keepsFolder: true, width: width) == RowText.MetaPlan(parts: full, placement: .below, fullFolder: "site"))
    }

    @Test(arguments: ["service-platform-integration-production-east/src", "service-platform-integration-production-west/src"])
    func longDistinguishingFoldersKeepFullTextAtAnyWidth(folder: String) {
        for width: CGFloat in [100, 700] {
            let result = plan(folder: folder, keepsFolder: true, width: width)
            #expect(result.placement == (width == 100 ? .below : .inline))
            #expect(result.fullFolder == folder)
            #expect(result.text.contains(folder))
            #expect(plan(folder: folder, width: width).fullFolder == nil)
        }
    }

    @Test func aFolderTooLongForItsOwnLineUsesTheCompactFormInsteadOfBeingCutAcrossTheLine() {
        let folder = "customer-portal/service-platform-integration-production/src", compact = "customer-portal/…/src"
        let parts = ["Claude Code", "Sonnet 5.5", compact]
        let narrow = metaWidth(parts) + 1
        let p = plan(folder: folder, keepsFolder: true, compactFolder: compact, width: narrow)
        #expect(p == RowText.MetaPlan(parts: parts, placement: .below, fullFolder: folder))
        #expect(p.text == "Claude Code · Sonnet 5.5 · customer-portal/…/src")
        // Wide enough for the whole folder on its own line, the whole folder is drawn.
        let roomy = plan(folder: folder, keepsFolder: true, compactFolder: compact, width: metaWidth(["Claude Code", "Sonnet 5.5", folder]))
        #expect(roomy.parts.contains(folder))
        #expect(plan(folder: folder, keepsFolder: true, width: narrow).parts.contains(folder), "no compact form, no change")
        #expect(plan(folder: folder, compactFolder: compact, width: narrow).fullFolder == nil, "a folder that need not stay is dropped")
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

    @Test func equalTitlesKeepDistinguishingFoldersInLiveRowsAndInPeek() {
        var api = long()
        api.cwd = "/work/api/src"
        var web = AgentSession(id: "l2", at: t0)
        web.cwd = "/work/web/src"
        web.title = api.title
        web.model = api.model
        let labels = RowLabels([api, web])
        for peek in [false, true] {
            let apiPlan = RowMeasure.plan(api, labels: labels, peek: peek)
            let webPlan = RowMeasure.plan(web, labels: labels, peek: peek)
            #expect(apiPlan.parts.contains("api/src"))
            #expect(webPlan.parts.contains("web/src"))
        }
        let frozen = FrozenOrder(Metrics.groups([api]))
        let frozenPlan = RowMeasure.plan(api, labels: labels, peek: false, frozen: frozen)
        #expect(frozenPlan.parts.contains("api/src"))
        #expect(frozenPlan.placement == frozen.placements[api.id])
    }

    /// F1: three live sessions in long, similar folders. What is drawn is `plan.text` in the 11 pt
    /// meta font at the row's text column, so its measured width is the test.
    @Test func longSimilarFoldersDrawDistinctLabelsThatFitTheColumn() {
        let tails = ["customer-portal", "customer-admin", "tools"]
        let rows = tails.enumerated().map { i, dir -> AgentSession in
            var s = AgentSession(id: "f\(i)", at: t0)
            s.cwd = "/Users/h/work/\(dir)/service-platform-integration-production/src"
            s.model = "claude-sonnet-5-5"
            s.title = "Fix the parser"
            return s
        }
        let labels = RowLabels(rows)
        var drawn: [String] = []
        for peek in [false, true] {
            let column = peek ? Metrics.peekTextColumn : Metrics.textColumn
            drawn = []
            for (row, dir) in zip(rows, tails) {
                let p = RowMeasure.plan(row, labels: labels, peek: peek)
                drawn.append(p.text)
                #expect(RowMeasure.meta(p.text) <= column, "\(p.text) is wider than \(column)")
                #expect(p.text.contains("\(dir)/"), "the distinguishing first component survives: \(p.text)")
                #expect(p.text.hasSuffix("/src"), "the basename survives: \(p.text)")
                #expect(p.text.contains("Claude Code · Sonnet 5.5"), "harness and model survive: \(p.text)")
                #expect(p.fullFolder == "\(dir)/service-platform-integration-production/src")
            }
            #expect(Set(drawn).count == drawn.count, "every row draws its own label: \(drawn)")
        }
        #expect(drawn.contains { $0.contains("customer-portal/…/src") })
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
