import Foundation
import Testing
@testable import Bellhop

/// Title and meta: the title wins its line; the meta sits beside it, shrinks, then drops to its
/// own line. Fake measures (7 pt a character for the title, 5 for the meta) keep the numbers plain.
private func plan(title: String = "Landing page hero animation", model: String? = "Sonnet 5.5",
                  folder: String? = "site", branch: String? = "hero-motion", pullRequest: String? = nil,
                  keepsFolder: Bool = false, compactFolder: String? = nil, width: CGFloat) -> RowText.MetaPlan {
    RowText.metaPlan(title: title, harness: "Claude Code", model: model, folder: folder, branch: branch,
                     pullRequest: pullRequest, keepsFolder: keepsFolder, compactFolder: compactFolder, width: width,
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

    @Test func theModelGoesBeforeTheBranchAndTheFolderStays() {
        let noModel = ["Claude Code", "site", "hero-motion"]
        let w1 = titleWidth + RowText.metaGap + metaWidth(full)
        #expect(plan(width: w1) == RowText.MetaPlan(parts: full, placement: .inline))
        #expect(plan(width: w1 - 1) == RowText.MetaPlan(parts: noModel, placement: .inline))
        let w2 = titleWidth + RowText.metaGap + metaWidth(noModel)
        #expect(plan(width: w2) == RowText.MetaPlan(parts: noModel, placement: .inline))
        // Under the title the line keeps the folder and the branch; there is nothing left to give up.
        let below = plan(width: w2 - 1)
        #expect(below.placement == .below)
        #expect(below.parts == full || below.parts == noModel)
        #expect(below.parts.suffix(2) == ["site", "hero-motion"])
    }

    @Test func withNoBranchTheBranchlessRulesAreUnchanged() {
        let noBranch = Array(full.prefix(3)), essential = Array(full.prefix(2))
        let w1 = titleWidth + RowText.metaGap + metaWidth(noBranch)
        #expect(plan(branch: nil, width: w1) == RowText.MetaPlan(parts: noBranch, placement: .inline))
        #expect(plan(branch: nil, width: w1 - 1) == RowText.MetaPlan(parts: essential, placement: .inline))
        #expect(plan(branch: "", width: w1 - 1) == RowText.MetaPlan(parts: essential, placement: .inline), "an empty branch is no branch")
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
        let p = plan(folder: folder, branch: nil, keepsFolder: true, compactFolder: compact, width: narrow)
        #expect(p == RowText.MetaPlan(parts: parts, placement: .below, fullFolder: folder))
        #expect(p.text == "Claude Code · Sonnet 5.5 · customer-portal/…/src")
        // Wide enough for the whole folder on its own line, the whole folder is drawn.
        let roomy = plan(folder: folder, branch: nil, keepsFolder: true, compactFolder: compact,
                         width: metaWidth(["Claude Code", "Sonnet 5.5", folder]))
        #expect(roomy.parts.contains(folder))
        #expect(plan(folder: folder, branch: nil, keepsFolder: true, width: narrow).parts.contains(folder), "no compact form, no change")
        #expect(plan(folder: folder, branch: nil, compactFolder: compact, width: narrow).fullFolder == nil, "a folder that need not stay is dropped")
    }

    @Test func whenHarnessAndModelStillDoNotFitBesideTheTitleTheMetaGetsItsOwnLine() {
        let essential = Array(full.prefix(2))
        let w = titleWidth + RowText.metaGap + metaWidth(essential) - 1
        let p = plan(branch: nil, width: w)
        #expect(p.placement == .below)
        #expect(p.parts.prefix(2) == essential[...], "harness and model are still shown")
    }

    @Test func onItsOwnLineTheMetaKeepsFolderAndBranchWhenTheyFit() {
        let long = String(repeating: "x", count: 80)
        let p = plan(title: long, width: metaWidth(full) + 1)
        #expect(p == RowText.MetaPlan(parts: full, placement: .below))
        let noModel = ["Claude Code", "site", "hero-motion"]
        #expect(plan(title: long, width: metaWidth(noModel) + 1) == RowText.MetaPlan(parts: noModel, placement: .below))
        // With no branch it is the branch's old slot that gives way, not the model.
        let tight = plan(title: long, branch: nil, width: metaWidth(Array(full.prefix(3))) + 1)
        #expect(tight == RowText.MetaPlan(parts: Array(full.prefix(3)), placement: .below))
    }

    @Test func aTitleWiderThanTheColumnMovesTheMetaAwayAndKeepsAllOfIt() {
        let p = plan(title: String(repeating: "x", count: 100), width: 400)
        #expect(p.placement == .below)
        #expect(p.parts == full)
    }

    @Test func harnessAndModelAreNeverDroppedAtAnyWidthWhenThereIsNoBranchToProtect() {
        for model in ["Sonnet 5.5", nil] as [String?] {
            for width in stride(from: CGFloat(0), through: 700, by: 5) {
                let p = plan(model: model, branch: nil, width: width)
                #expect(p.parts.first == "Claude Code", "width \(width)")
                if let model { #expect(p.parts.dropFirst().first == model, "width \(width)") }
            }
        }
    }

    @Test func theHarnessIsAlwaysFirstEvenWhenABranchTakesTheModelsPlace() {
        for width in stride(from: CGFloat(0), through: 700, by: 5) {
            #expect(plan(width: width).parts.first == "Claude Code", "width \(width)")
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

    /// Three live sessions in long, similar folders. What is drawn is `plan.text` in the 11 pt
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

    @Test func liveListHeightCountsTheChildLineAtTheDensitiesThatShowIt() {
        var longTitle = long()
        longTitle.title = "Confirm how Workflow Monitoring displays Warnings for Multiple Workers in Finder"
        var shortTitle = longTitle
        shortTitle.title = "Fix the parser"
        var withChild = shortTitle
        withChild.shells = [BackgroundShell(id: "shell", command: "swift build", startedAt: t0)]

        for density in AppearancePreferences.Detail.allCases {
            let base = Metrics.contentHeight([shortTitle], [], detail: density)
            #expect(Metrics.contentHeight([longTitle], [], detail: density) == base + SessionRowLayout.line)
            let withChildHeight = Metrics.contentHeight([withChild], [], detail: density)
            #expect(withChildHeight == base)
            #expect(SessionReadout.detailLines(for: withChild).map(\.text) == ["swift build"])
        }
    }

    @Test func aRowWithoutChildrenDrawsNoChildLine() {
        #expect(!Metrics.hasChildren(session()))
    }
}

// MARK: - Git context

/// A row with a branch or pull request protects them: the model goes first, then the branch is cut
/// in its middle, then the folder compacts. Fake measures: 7 pt a title character, 5 a meta one.
@Suite struct GitContextPlanTests {
    private let branch = "feat/session-finder-keyboard"          // 28 characters
    private let pull = "#27 draft"
    private let folder = "a/very-long-folder-name/finder-keys"   // 35
    private let compact = "a/…/finder-keys"                       // 15
    private let longTitle = String(repeating: "x", count: 100)    // never fits beside the meta

    private func plan(title: String? = nil, model: String? = "Sonnet 5.5", folder: String? = "finder-keys",
                      branch: String? = "feat/session-finder-keyboard", pull: String? = "#27 draft",
                      keepsFolder: Bool = true, compact: String? = nil, width: CGFloat) -> RowText.MetaPlan {
        RowText.metaPlan(title: title ?? longTitle, harness: "Claude Code", model: model, folder: folder, branch: branch,
                         pullRequest: pull, keepsFolder: keepsFolder, compactFolder: compact, width: width,
                         measureTitle: { CGFloat($0.count) * 7 }, measureMeta: { CGFloat($0.count) * 5 })
    }

    private func width(_ text: String) -> CGFloat { CGFloat(text.count) * 5 }

    private let whole = "Claude Code · Sonnet 5.5 · finder-keys · feat/session-finder-keyboard #27 draft"
    private let noModel = "Claude Code · finder-keys · feat/session-finder-keyboard #27 draft"

    @Test func step1TheWholeLineBesideTheTitle() {
        let w = 7 + RowText.metaGap + width(whole)
        let p = plan(title: "t", width: w)
        #expect(p.text == whole)
        #expect(p.placement == .inline)
        #expect(p.fullBranch == nil)
        #expect(plan(title: "t", width: w - 1).text != whole, "one point narrower, step 1 no longer applies")
    }

    private func checked(title: String = "t", width: CGFloat) -> RowText.MetaPlan {
        RowText.metaPlan(title: title, harness: "Claude Code", model: "Sonnet 5.5", folder: "finder-keys",
                         branch: branch, pullRequest: pull, checkedPullRequest: "\(pull) · Checks failed",
                         keepsFolder: true, width: width,
                         measureTitle: { CGFloat($0.count) * 7 }, measureMeta: { CGFloat($0.count) * 5 })
    }

    @Test func aVerdictJoinsTheLineBesideTheTitleOnlyWhereItFits() {
        let w = 7 + RowText.metaGap + width(whole + " · Checks failed")
        let fits = checked(width: w)
        #expect(fits.text == whole + " · Checks failed")
        #expect(fits.spokenText == fits.text)
        #expect(fits.placement == .inline)
        let narrower = checked(width: w - 1)
        #expect(narrower == plan(title: "t", width: w - 1), "dropped, and nothing else gives way to it")
        #expect(narrower.text == whole)
        #expect(narrower.placement == .inline, "it does not move to a line of its own")
        #expect(!narrower.spokenText.contains("Checks"))
    }

    @Test func aVerdictJoinsTheLineUnderTheTitleOnlyWhereItFits() {
        let w = width(whole + " · Checks failed")
        #expect(checked(title: longTitle, width: w).text == whole + " · Checks failed")
        #expect(checked(title: longTitle, width: w).placement == .below)
        #expect(checked(title: longTitle, width: w - 1) == plan(width: w - 1))
    }

    @Test func aLineWithACutBranchNeverGainsAVerdict() {
        let cut = width(noModel) - 1
        #expect(plan(width: cut).fullBranch != nil)
        #expect(checked(title: longTitle, width: cut) == plan(width: cut))
    }

    @Test func step2TheModelGoesAndTheLineStaysBesideTheTitle() {
        let w = 7 + RowText.metaGap + width(noModel)
        let p = plan(title: "t", width: w)
        #expect(p.text == noModel)
        #expect(p.placement == .inline)
        let narrower = plan(title: "t", width: w - 1)
        #expect(narrower.placement == .below, "one point narrower, it leaves the title's line")
    }

    @Test func step3TheWholeLineUnderTheTitleWhenItFits() {
        let p = plan(width: width(whole))
        #expect(p.text == whole)
        #expect(p.placement == .below)
        #expect(plan(width: width(whole) - 1).text == noModel, "one point narrower, the model goes")
    }

    @Test func step4TheModelGoesFromTheLineUnderTheTitle() {
        let p = plan(width: width(noModel))
        #expect(p.text == noModel)
        #expect(p.placement == .below)
        #expect(p.fullBranch == nil)
        #expect(plan(width: width(noModel) - 1).fullBranch != nil, "one point narrower, the branch is cut")
    }

    @Test func step5TheBranchIsCutInItsMiddleToTheLongestLengthThatFits() {
        let w = width(noModel) - 1       // 329: 65 characters; the line is 38 + the branch's length
        let p = plan(width: w)
        let cut = RowText.truncateMiddle(branch, limit: 27)
        #expect(p.text == "Claude Code · finder-keys · \(cut) \(pull)")
        #expect(p.fullBranch == "\(branch) \(pull)")
        #expect(p.spokenText == noModel, "VoiceOver gets the whole branch back")
        #expect(p.parts.last?.hasSuffix(" " + pull) == true, "the pull request is whole")
        // One longer would not have fitted.
        let longer = "Claude Code · finder-keys · \(RowText.truncateMiddle(branch, limit: 28)) \(pull)"
        #expect(width(longer) > w)
        // At the floor and one point narrower, the floor no longer fits and step 6 or 7 takes over.
        let floor = "Claude Code · finder-keys · \(RowText.truncateMiddle(branch, limit: RowText.branchFloor)) \(pull)"
        #expect(plan(width: width(floor)).text == floor)
        #expect(plan(width: width(floor) - 1).text == floor, "nothing shorter exists: step 7 holds the floor")
    }

    @Test func step6TheCompactFolderReplacesTheFolderAndTheBranchIsWholeIfItFits() {
        let cutAtFloor = "Claude Code · \(folder) · \(RowText.truncateMiddle(branch, limit: RowText.branchFloor)) \(pull)"
        let withCompact = "Claude Code · \(compact) · \(branch) \(pull)"
        #expect(width(withCompact) < width(cutAtFloor), "the fixture: compact + whole fits where the full folder cannot")
        let atFloor = plan(folder: folder, compact: compact, width: width(cutAtFloor))
        #expect(atFloor.text == cutAtFloor, "step 5 still comes first")
        let p = plan(folder: folder, compact: compact, width: width(cutAtFloor) - 1)
        #expect(p.text == withCompact)
        #expect(p.fullFolder == folder)
        #expect(p.fullBranch == nil)
        // One point narrower, the branch is cut beside the compact folder.
        let narrower = plan(folder: folder, compact: compact, width: width(withCompact) - 1)
        #expect(narrower.text.contains(compact))
        #expect(narrower.fullBranch == "\(branch) \(pull)")
        #expect(narrower.parts.last?.hasSuffix(" " + pull) == true)
    }

    @Test func step7TheCompactFolderAndTheBranchAtItsFloorWhateverTheWidth() {
        let floored = "Claude Code · \(compact) · \(RowText.truncateMiddle(branch, limit: RowText.branchFloor)) \(pull)"
        for w in [width(floored), width(floored) - 1, 100, 0] as [CGFloat] {
            let p = plan(folder: folder, compact: compact, width: w)
            #expect(p.text == floored, "width \(w)")
            #expect(p.placement == .below)
            #expect(p.fullFolder == folder)
            #expect(p.fullBranch == "\(branch) \(pull)")
        }
        // With no compact form the whole folder stays and the view's middle truncation takes the rest.
        let bare = plan(folder: folder, width: 0)
        #expect(bare.parts.contains(folder))
    }

    @Test func aBranchAtOrUnderTheFloorIsNeverCut() {
        for branch in ["hero-motion", String(repeating: "b", count: RowText.branchFloor)] {
            for width in stride(from: CGFloat(0), through: 700, by: 1) {
                let p = plan(branch: branch, width: width)
                #expect(p.fullBranch == nil, "\(branch) at \(width)")
                #expect(p.parts.last == "\(branch) \(pull)", "\(branch) at \(width)")
            }
        }
    }

    @Test func aDetachedLabelIsNeverCutAtAnyWidth() {
        let label = "detached 7d7d3fe"
        #expect(label.count == RowText.branchFloor)
        for width in stride(from: CGFloat(0), through: 700, by: 1) {
            let p = plan(branch: label, pull: nil, width: width)
            #expect(p.parts.last == label, "width \(width)")
            #expect(p.fullBranch == nil)
        }
    }

    @Test func aPullRequestWithNoBranchIsStillProtected() {
        for width in stride(from: CGFloat(0), through: 400, by: 5) {
            let p = plan(branch: nil, width: width)
            #expect(p.parts.last == pull, "width \(width)")
            #expect(p.fullBranch == nil)
        }
        #expect(plan(branch: nil, width: 1000).text == "Claude Code · Sonnet 5.5 · finder-keys · #27 draft")
    }

    @Test func theModelIsKeptWhenThereIsNothingAfterItToProtect() {
        for width in stride(from: CGFloat(0), through: 700, by: 5) {
            let p = plan(branch: nil, pull: nil, width: width)
            #expect(p.parts.dropFirst().first == "Sonnet 5.5", "width \(width)")
            #expect(p.fullBranch == nil)
        }
    }

    @Test func propertiesAtEveryWidthFromZeroTo700() {
        let variants: [(folder: String, compact: String?)] = [(folder, compact), (folder, nil), ("finder-keys", nil)]
        for (folder, compact) in variants {
            var seenInline = false
            for width in stride(from: CGFloat(0), through: 700, by: 1) {
                let p = plan(title: "A title of some length", folder: folder, compact: compact, width: width)
                let note = "\(folder) \(compact ?? "-") width \(width)"
                #expect(p.parts.first == "Claude Code", Comment(rawValue: note))
                #expect(p.parts.contains(folder) || p.parts.contains(compact ?? folder), Comment(rawValue: note))
                guard let last = p.parts.last else { continue }
                #expect(last.hasSuffix(" " + pull), Comment(rawValue: note))
                let drawn = String(last.dropLast(pull.count + 1))
                #expect(p.fullBranch == nil ? drawn == branch : drawn.count >= RowText.branchFloor && drawn.contains("…"),
                        Comment(rawValue: note))
                #expect((p.fullBranch != nil) == (drawn != branch), Comment(rawValue: note))
                #expect(p.fullBranch == nil || p.spokenText.contains(branch), Comment(rawValue: note))
                if p.placement == .inline { seenInline = true }
                if seenInline { #expect(p.placement == .inline, Comment(rawValue: note)) }
            }
            #expect(seenInline)
        }
    }

    @Test func aTightFolderIsNeverDroppedForTheBranch() {
        let p = plan(folder: "finder-keys", keepsFolder: false, width: 0)
        #expect(p.parts.contains("finder-keys"), "even when it does not distinguish anything, a branch row keeps it")
    }
}

// MARK: - Git context in the row's real font

@MainActor
@Suite struct GitContextRowTests {
    private let store = Snapshot.demoGitContextStore()

    private func plan(_ id: String, peek: Bool = false) throws -> RowText.MetaPlan {
        let sessions = store.ordered
        let s = try #require(sessions.first { $0.id == id })
        return RowMeasure.plan(s, labels: RowLabels(sessions), peek: peek)
    }

    @Test func liveReadoutsRetainOpenPullRequestLabelsUntilTheStoreClearsThem() throws {
        let rows = SessionReadout.make(store.ordered, now: at(10), home: "/")
        let draft = try #require(rows.first { $0.id == "g1" })
        let open = try #require(rows.first { $0.id == "g4" })
        let detached = try #require(rows.first { $0.id == "g2" })
        #expect(draft.pullRequest == "#27 draft")
        #expect(open.pullRequest == "#131")
        #expect(detached.pullRequest == nil)
        #expect(RowText.sessionContext(draft)?.hasSuffix(" · #27 draft") == true)
        #expect(RowText.sessionContext(draft, includesPullRequest: false)?.contains("#27") == false)
        #expect(RowText.sessionContext(open)?.hasSuffix(" · #131") == true)

        let repository = try #require(store.sessions[draft.id]?.checkout?.repository)
        store.setPullRequests(nil, forRepository: repository)
        let cleared = SessionReadout.make(store.ordered, now: at(10), home: "/")
        #expect(cleared.allSatisfy { $0.pullRequest == nil })
    }

    private func setChecks(_ status: PullRequest.CheckStatus, for id: String) throws {
        let session = try #require(store.sessions[id])
        let checkout = try #require(session.checkout)
        var pull = try #require(session.pullRequest)
        pull.checkStatus = status
        store.setPullRequests([try #require(checkout.branch): pull], forRepository: checkout.repository)
    }

    @Test func readoutAndDetailsSayTheVerdictAndANarrowLineKeepsTheNumber() throws {
        try setChecks(.failure, for: "g4")
        let readout = try #require(SessionReadout.make(store.ordered, now: at(10), home: "/").first { $0.id == "g4" })
        #expect(readout.pullRequest == "#131 · Checks failed")
        let measure: (String) -> CGFloat = { CGFloat($0.count) }
        let whole = try #require(RowText.sessionContext(readout, width: 1000, measure: measure))
        #expect(whole.hasSuffix(" · #131 · Checks failed"))
        #expect(RowText.sessionContext(readout, width: measure(whole), measure: measure) == whole)
        let narrow = try #require(RowText.sessionContext(readout, width: measure(whole) - 1, measure: measure))
        #expect(narrow + " · Checks failed" == whole, "only the verdict goes")
        #expect(RowText.sessionContext(readout, includesPullRequest: false, width: 1000, measure: measure)?
            .contains("#131") == false)
    }

    @Test func aRowWithNoRoomForTheVerdictKeepsItsLineAndAShorterOneSaysIt() throws {
        let fullLine = try plan("g4", peek: true)
        try setChecks(.pending, for: "g4")
        #expect(try plan("g4", peek: true) == fullLine)

        let labels = RowLabels(store.ordered)
        #expect(labels.trailing("g4") == "#131")
        #expect(labels.trailing("g4", includesChecks: true) == "#131 · Checks pending")
        var session = try #require(store.sessions["g4"])
        session.title = "Short"
        session.pullRequest?.checkStatus = .success
        session.checkout = Git.Checkout(path: "/work/site", repository: "/work/site", head: .branch("hero"))
        session.branch = "hero"
        session.cwd = "/work/site"
        let short = RowLabels([session])
        let peek = RowMeasure.plan(session, labels: short, peek: true)
        #expect(peek.text.hasSuffix("hero #131 · Checks passed"))
        #expect(peek.spokenText == peek.text)
        #expect(RowMeasure.meta(peek.text) <= Metrics.peekTextColumn)
        let header = RowMeasure.plan(session, labels: short, peek: false)
        #expect(header.text.hasSuffix("hero #131"), "the narrower approval header says no verdict")
    }

    @Test func theDemoStoreCarriesTheCheckoutsBranchesAndPullRequestsTheShotsNeed() throws {
        let g = ["g1", "g2", "g3", "g4"].map { store.sessions[$0] }
        let g1 = try #require(g[0]), g2 = try #require(g[1]), g3 = try #require(g[2]), g4 = try #require(g[3])
        #expect(g1.checkout?.isLinked == true)
        #expect(g1.checkout?.head == .branch("feat/codex-picker-resume"))
        #expect(g1.pullRequest?.label == "#27 draft")
        #expect(g2.checkout?.head == .detached("7d7d3fe"))
        #expect(g2.branch == nil)
        #expect(g2.pullRequest == nil)
        #expect(g3.checkout?.isLinked == false)
        #expect(g3.branch == "main")
        #expect(g3.pullRequest == nil)
        #expect(g4.checkout?.isLinked == true)
        #expect(g4.checkout?.repository == g1.checkout?.repository)
        #expect(g4.pullRequest?.label == "#131")
        #expect(g4.cwd.hasSuffix("/finder-keys/Sources"), "a session nested in its worktree is named for the worktree")
    }

    @Test func g1DropsItsModelAndReadsWorktreeBranchAndDraftPullRequest() throws {
        let p = try plan("g1")
        #expect(p.text == "Claude Code · codex-picker-resume · feat/codex-picker-resume #27 draft")
        #expect(p.fullBranch == nil)
        #expect(RowMeasure.meta(p.text) <= Metrics.textColumn)
        #expect(RowMeasure.meta("Claude Code · Opus 5.5 · codex-picker-resume · feat/codex-picker-resume #27 draft") > Metrics.textColumn,
                "with the model it would not have fitted")
        let peek = try plan("g1", peek: true)
        #expect(peek.text == p.text)
        #expect(RowMeasure.meta(peek.text) <= Metrics.peekTextColumn)
    }

    @Test func g2KeepsItsModelAndSaysDetachedWithTheShortCommit() throws {
        let p = try plan("g2")
        #expect(p.text == "Codex CLI · gpt-6.2-sol · install-main · detached 7d7d3fe")
        #expect(p.placement == .below)
        #expect(RowMeasure.meta(p.text) <= Metrics.textColumn)
        #expect(RowMeasure.meta(try plan("g2", peek: true).text) <= Metrics.peekTextColumn)
    }

    @Test func g3SitsOnMainAndShowsNoBranch() throws {
        let p = try plan("g3")
        #expect(!p.text.contains("main"))
        #expect(p.text == "Claude Code · Opus 5.5 · bellhop")
        #expect(RowLabels(store.ordered).metas["g3"]?.branch == nil)
    }

    @Test func g4CutsItsBranchInTheMiddleAndKeepsItsPullRequestWhole() throws {
        let branch = "feat/session-finder-keyboard-reach-and-usage-strip"
        let expanded = try plan("g4")
        #expect(expanded.text == "Claude Code · finder-keys · \(RowText.truncateMiddle(branch, limit: 40)) #131")
        #expect(expanded.text == "Claude Code · finder-keys · feat/session-finder-…ach-and-usage-strip #131")
        #expect(expanded.fullBranch == "\(branch) #131")
        #expect(RowMeasure.meta(expanded.text) <= Metrics.textColumn)
        let peek = try plan("g4", peek: true)
        #expect(peek.text == "Claude Code · finder-keys · \(RowText.truncateMiddle(branch, limit: 39)) #131")
        #expect(peek.fullBranch == "\(branch) #131")
        #expect(RowMeasure.meta(peek.text) <= Metrics.peekTextColumn)
        #expect(expanded.spokenText == "Claude Code · finder-keys · \(branch) #131")
    }

    @Test func theColumnsAreTheOnesTheRowsDrawIn() {
        #expect(Metrics.textColumn == 400)
        #expect(Metrics.peekTextColumn == 396)
    }
}
