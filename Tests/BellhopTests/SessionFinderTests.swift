import AppKit
import Foundation
import Testing
@testable import Bellhop

@Suite struct SessionFinderTests {
    @Test func matchesTitlePathRepositoryBranchAndHarnessTogether() {
        var current = session("current")
        current.title = "Café page"
        current.cwd = "/work/checkouts/hotfix/Sources"
        current.checkout = Git.Checkout(path: "/work/checkouts/hotfix", repository: "/repos/website", head: .branch("fix/unicode"))
        let recent = HistoryEntry(id: "recent", agent: "codex", cwd: "/old/checkouts/review", title: "Café page", lastActive: t0,
                                  branch: "fix/historical")
        let live = [current]
        let history = [recent]
        #expect(SessionMatch.find("CAFE website hotfix fix/unicode claude", live: live, history: history).map(\.target)
                == [.jump("current")])
        #expect(SessionMatch.find("codex historical /old/checkouts", live: live, history: history).map(\.target)
                == [.resume("recent")])
        #expect(SessionMatch.find("codex website", live: live, history: history).isEmpty)
        #expect(SessionMatch.find("claude imaginary", live: live, history: history).isEmpty)
    }

    @Test func findsNoCwdNonGitAndDeletedCwdAndDeduplicatesLiveSessionsBeforeFiltering() {
        var live = session("duplicate")
        live.title = "Current title"
        let history = [
            HistoryEntry(id: live.id, cwd: "/where/duplicate", title: "Stale title", lastActive: t0),
            HistoryEntry(id: "plain", cwd: "/folder/notes", title: "One note", lastActive: t0),
            HistoryEntry(id: "deleted", cwd: "/gone/archive", title: "Deleted checkout", lastActive: t0),
        ]
        let all = SessionMatch.find("", live: [live], history: history)
        #expect(all.map(\.target) == [.jump("duplicate"), .resume("plain"), .resume("deleted")])
        #expect(all[0].context.contains("No working directory"))
        #expect(SessionMatch.find("stale title", live: [live], history: history).isEmpty)
        #expect(SessionMatch.find("folder/notes", live: [live], history: history).map(\.target) == [.resume("plain")])
        #expect(SessionMatch.find("gone archive", live: [live], history: history).map(\.target) == [.resume("deleted")])
    }

    @Test func sameTitleAndLeafShowTheShortestDistinguishingPath() {
        let entries = ["/a/shared/site", "/b/shared/site", "/x/build/site", "/x/build/style"].enumerated().map {
            HistoryEntry(id: "\($0.offset)", cwd: $0.element, title: "Same title", lastActive: t0)
        }
        #expect(SessionMatch.find("", live: [], history: entries).map(\.location)
                == ["a/shared/site", "b/shared/site", "build/site", "style"])
    }

    @Test func revealsAHiddenPathMatchWithoutLosingTheFolderContext() throws {
        let entry = HistoryEntry(id: "one", cwd: "/work/Café-lab/archive/releases/Bellhop",
                                 title: "Check the install", lastActive: t0)
        let result = try #require(SessionMatch.find("CAFE-LAB", live: [], history: [entry]).first)
        #expect(result.location == "Bellhop")
        #expect(result.matchedContext?.match == "Café-lab")
        #expect(result.matchedContext?.text.hasSuffix(" · \(result.context)") == true)

        let titleMatch = try #require(SessionMatch.find("install", live: [], history: [entry]).first)
        #expect(titleMatch.matchedContext == nil)
        #expect(SessionMatch.find("other-lab", live: [], history: [entry]).isEmpty)
    }

    @Test func generatedTitleSuffixFindsTheLiveSessionWithoutAlsoShowingHistory() throws {
        var live = session("one")
        live.agent = "codex"
        live.generatedTitle = String(repeating: "Check the native screenshots. ", count: 4) + "notch geometry"
        let history = HistoryEntry(id: live.id, agent: "codex", cwd: "/work/Bellhop",
                                   title: "Earlier notch geometry", lastActive: t0)
        let matches = SessionMatch.find("geometry", live: [live], history: [history])
        #expect(matches.map(\.target) == [.jump(live.id)])
        let result = try #require(matches.first)
        #expect(!result.title.contains("geometry"))
        #expect(result.matchedContext?.match == "geometry")
    }

    @Test(arguments: ["", "/work/same-folder"])
    func disambiguatesSameFolderOrUnknownCwdSessionsWithAnIDHint(cwd: String) {
        let entries = ["abc-123456", "def-123456"].map {
            HistoryEntry(id: $0, cwd: cwd, title: "Same title", lastActive: t0)
        }
        let matches = SessionMatch.find("same title", live: [], history: entries)
        #expect(matches[0].context.hasSuffix("c-123456"))
        #expect(matches[1].context.hasSuffix("f-123456"))
        #expect(!SessionMatch.find("same title", live: [], history: [entries[0]])[0].context.contains("123456"))
    }

    @Test func recordedHistoryBranchWinsOverCurrentCheckoutBranch() {
        let checkout = Git.Checkout(path: "/work/reused", repository: "/repos/project", head: .branch("now"))
        let entry = HistoryEntry(id: "old", cwd: checkout.path, title: "Old work", lastActive: t0,
                                 branch: "back-then", checkout: checkout)
        #expect(SessionMatch.find("back-then project", live: [], history: [entry]).map(\.target) == [.resume("old")])
        #expect(SessionMatch.find("now", live: [], history: [entry]).isEmpty)
    }

    @Test func followUpFilterCombinesWithQuestionsAndWords() {
        var marked = session("marked")
        marked.title = "Café portal"
        marked.markedForFollowUp = true
        marked.apply("PreToolUse", askQuestion, at: at(1))
        var unmarked = session("unmarked")
        unmarked.title = "Café portal"
        unmarked.apply("PreToolUse", askQuestion, at: at(1))
        var quiet = session("quiet")
        quiet.title = "Café portal"
        quiet.markedForFollowUp = true
        let live = [quiet, unmarked, marked]
        let history = [HistoryEntry(id: "past", cwd: "/past", title: "Café portal", lastActive: t0)]

        let results = SessionMatch.find("IS:FOLLOW-UP cafe", live: live, history: history)
        #expect(results.map(\.target) == [.jump("quiet"), .jump("marked")])
        #expect(results.allSatisfy { $0.markedForFollowUp })
        #expect(results.allSatisfy { $0.openQuestions == nil })

        let questions = SessionMatch.find("cafe is:question IS:FOLLOW-UP database", live: live, history: history)
        #expect(questions.map(\.target) == [.jump("marked")])
        #expect(questions.first?.openQuestions != nil)
        #expect(SessionMatch.find("is:follow-up absent", live: live, history: history).isEmpty)

        let ordinary = SessionMatch.find("cafe", live: live, history: history)
        #expect(ordinary.map(\.target) == [.jump("quiet"), .jump("unmarked"), .jump("marked"), .resume("past")])
        #expect(ordinary.map(\.markedForFollowUp) == [true, false, true, false])
    }

    @MainActor @Test func followUpHighlightKeepsItsInitialTargetAcrossResultChanges() {
        var first = session("first")
        first.markedForFollowUp = true
        var second = session("second")
        second.markedForFollowUp = true
        let ui = IslandUI()
        ui.finderQuery = "is:follow-up"

        let reordered = SessionMatch.find(ui.finderQuery, live: [second, first], history: [])
        let finder = SessionFinderView(ui: ui, results: reordered, now: t0)
        #expect(finder.selection == .jump("second"))

        ui.finderInitialSelection = .jump("first")
        #expect(finder.selection == .jump("first"))
        let remaining = SessionMatch.find(ui.finderQuery, live: [second], history: [])
        #expect(SessionFinderView(ui: ui, results: remaining, now: t0).selection == nil)
    }

    // MARK: Pull requests and detached heads

    private func livePullRequest(draft: Bool = true) -> AgentSession {
        var live = session("pr")
        live.title = "Wire the finder"
        live.cwd = "/work/wt/finder"
        live.checkout = Git.Checkout(path: "/work/wt/finder", repository: "/work/repo", head: .branch("feat/x"))
        live.branch = "feat/x"
        live.pullRequest = PullRequest(number: 27, isDraft: draft, url: URL(string: "https://github.com/o/r/pull/27")!)
        return live
    }

    @Test(arguments: ["#27", "27", "feat/x", "#27 feat/x"])
    func aLiveSessionIsFoundByItsPullRequestNumberAndBranch(query: String) {
        #expect(SessionMatch.find(query, live: [livePullRequest()], history: []).map(\.target) == [.jump("pr")])
    }

    @Test func aDifferentNumberFindsNothingAndAHistoryEntryHasNoNumber() {
        let entry = HistoryEntry(id: "old", cwd: "/work/wt/finder", title: "Old", lastActive: t0, branch: "feat/x")
        #expect(SessionMatch.find("#28", live: [livePullRequest()], history: [entry]).isEmpty)
        #expect(SessionMatch.find("#27", live: [], history: [entry]).isEmpty)
        #expect(SessionMatch.find("27", live: [livePullRequest()], history: [entry]).map(\.target) == [.jump("pr")],
                "the live session's number never finds the history entry")
    }

    @Test func theContextNamesTheBranchThenThePullRequest() throws {
        let draft = try #require(SessionMatch.find("", live: [livePullRequest()], history: []).first)
        #expect(draft.context.contains(" · feat/x #27 draft · "))
        let ready = try #require(SessionMatch.find("", live: [livePullRequest(draft: false)], history: []).first)
        #expect(ready.context.contains(" · feat/x #27 · "))
        #expect(!ready.context.contains("draft"))
    }

    @Test(arguments: PullRequest.CheckStatus.allCases)
    func theContextSaysTheVerdictAndSearchFindsIt(status: PullRequest.CheckStatus) throws {
        var live = livePullRequest(draft: false)
        live.pullRequest?.checkStatus = status
        let match = try #require(SessionMatch.find(status.label.lowercased(), live: [live], history: []).first)
        #expect(match.target == .jump("pr"))
        #expect(match.context.contains(" · feat/x #27 · \(status.label) · "))
        for other in PullRequest.CheckStatus.allCases where other != status {
            #expect(SessionMatch.find(other.label, live: [live], history: []).isEmpty)
        }
    }

    @Test func aPullRequestWithNoVerdictIsNotFoundByOne() throws {
        for status in PullRequest.CheckStatus.allCases {
            #expect(SessionMatch.find(status.label, live: [livePullRequest()], history: []).isEmpty)
        }
        let match = try #require(SessionMatch.find("", live: [livePullRequest()], history: []).first)
        #expect(!match.context.contains("Checks"))
    }

    @Test func aContextTooLongForTheVerdictLeavesItOutAndShowsItWhenSearched() throws {
        var live = livePullRequest(draft: false)
        let branch = "feat/a-branch-name-that-leaves-no-room-for-a-verdict-on-this-line"
        live.checkout = Git.Checkout(path: "/work/wt/finder", repository: "/work/repo", head: .branch(branch))
        live.branch = branch
        live.pullRequest?.checkStatus = .failure
        let unsearched = try #require(SessionMatch.find("", live: [live], history: []).first)
        #expect(unsearched.context.contains(" · \(branch) #27 · "))
        #expect(!unsearched.context.contains("Checks"))
        let searched = try #require(SessionMatch.find("failed", live: [live], history: []).first)
        #expect(searched.matchedContext?.match == "failed")
        #expect(searched.matchedContext?.prefix.hasSuffix("Checks ") == true)
    }

    private func checkedSession(branch: String, marked: Bool = false, cwd: String = "/work/wt/finder",
                                status: PullRequest.CheckStatus = .failure) -> AgentSession {
        var live = livePullRequest(draft: false)
        live.cwd = cwd
        live.checkout = Git.Checkout(path: cwd, repository: "/work/repo", head: .branch(branch))
        live.branch = branch
        live.pullRequest?.checkStatus = status
        live.markedForFollowUp = marked
        return live
    }

    private func line(_ branch: String, verdict: String? = " · Checks failed", folder: String = "finder") -> String {
        "\(folder) · repo · \(branch) #27\(verdict ?? "") · Claude Code"
    }

    /// The room a result's line has: the panel less the list's and row's padding, the gaps beside
    /// "Jump" and, on a marked row, the bookmark.
    private func room(marked: Bool) -> CGFloat {
        Metrics.expandedWidth - 40 - 24 - RowMeasure.meta("Jump") - (marked ? 18 : 0)
    }

    /// A branch whose line measures exactly `target`.
    private func branch(measuring target: CGFloat, _ measure: (String) -> CGFloat) throws -> String {
        var stem = "feat/"
        while measure(stem) < target - 40 { stem += "m" }
        for wide in 0...5 {
            for narrow in 0...12 {
                for dots in 0...6 {
                    let candidate = stem + String(repeating: "m", count: wide) + String(repeating: "i", count: narrow)
                        + String(repeating: ".", count: dots)
                    if measure(candidate) == target { return candidate }
                }
            }
        }
        return try #require(nil as String?, "no branch measures \(target)")
    }

    @Test(arguments: [false, true])
    func theVerdictStaysAtExactlyTheRoomOfTheLineAndGoesOnePointPast(marked: Bool) throws {
        let whole = room(marked: marked)
        for (width, fits) in [(whole, true), (whole + 1, false)] {
            let name = try branch(measuring: width) { RowMeasure.meta(line($0)) }
            let match = try #require(SessionMatch.find("", live: [checkedSession(branch: name, marked: marked)],
                                                       history: []).first)
            #expect(match.context == line(name, verdict: fits ? " · Checks failed" : nil),
                    "\(width) of \(whole), marked: \(marked)")
        }
    }

    private func drawn(_ text: String, semibold match: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        return RowMeasure.meta(text) + RowMeasure.width(match, font) - RowMeasure.meta(match)
    }

    @Test(arguments: [false, true])
    func aHighlightedLineIsMeasuredWithItsSemiboldMatch(marked: Bool) throws {
        let whole = room(marked: marked)
        for (width, fits) in [(whole, true), (whole + 1, false)] {
            let name = try branch(measuring: width) { drawn(line($0), semibold: "Claude") }
            #expect(RowMeasure.meta(line(name)) <= whole, "it fits when nothing is highlighted")
            let match = try #require(SessionMatch.find("claude", live: [checkedSession(branch: name, marked: marked)],
                                                       history: []).first)
            #expect(match.matchedContext?.match == "Claude")
            #expect(match.matchedContext?.text == line(name, verdict: fits ? " · Checks failed" : nil),
                    "\(width) of \(whole), marked: \(marked)")
            #expect(match.context == line(name), "without the highlight the line keeps its verdict")
        }
    }

    @Test(arguments: PullRequest.CheckStatus.allCases)
    func aVerdictThatFitsOnlyUnhighlightedIsStillShownWhenSearched(status: PullRequest.CheckStatus) throws {
        let verdict = " · \(status.label)"
        let name = try branch(measuring: room(marked: false)) { RowMeasure.meta(line($0, verdict: verdict)) }
        let live = checkedSession(branch: name, status: status)
        #expect(SessionMatch.find("", live: [live], history: []).first?.context == line(name, verdict: verdict))
        for query in [status.label.lowercased(), "checks"] {
            let match = try #require(SessionMatch.find(query, live: [live], history: []).first)
            let excerpt = try #require(match.matchedContext)
            #expect(excerpt.match == "Checks")
            #expect(excerpt.text == "\(status.label) · \(line(name, verdict: nil))")
        }
    }

    @Test func anExcerptInFrontOfTheLineLeavesTheVerdictOffIt() throws {
        let live = checkedSession(branch: "feat/x", cwd: "/work/Café-lab/finder")
        let plain = try #require(SessionMatch.find("", live: [live], history: []).first)
        #expect(plain.context == line("feat/x"), "the line alone has room for the verdict")
        let searched = try #require(SessionMatch.find("cafe-lab", live: [live], history: []).first)
        let excerpt = try #require(searched.matchedContext)
        #expect(excerpt.match == "Café-lab")
        #expect(excerpt.text.hasSuffix(" · \(line("feat/x", verdict: nil))"))
        #expect(!excerpt.text.contains("Checks"))
    }

    @Test func aDetachedSessionIsFoundByItsShortCommitAndReadsDetached() throws {
        var live = session("detached")
        live.title = "Look around"
        live.cwd = "/work/wt/install"
        live.checkout = Git.Checkout(path: "/work/wt/install", repository: "/work/repo", head: .detached("1a2b3c4"))
        #expect(SessionMatch.find("1a2b3c4", live: [live], history: []).map(\.target) == [.jump("detached")])
        #expect(SessionMatch.find("1a2b3c5", live: [live], history: []).isEmpty)
        let match = try #require(SessionMatch.find("", live: [live], history: []).first)
        #expect(match.context.contains(" · detached 1a2b3c4 · "))
        #expect(match.branch == nil)
    }

    @Test func aSessionWithNoBranchOrPullRequestAddsNothingToItsContext() throws {
        var live = session("plain")
        live.title = "Plain"
        live.cwd = "/work/plain"
        let match = try #require(SessionMatch.find("", live: [live], history: []).first)
        #expect(match.context == "plain · Claude Code")
        #expect(SessionMatch.find("#", live: [live], history: []).isEmpty)
    }

    @Test func gitMetadataFollowsAnOutOfTreeWorktreeAndItsOwnHead() throws {
        let base = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appendingPathComponent("named-repository")
        let git = project.appendingPathComponent(".git")
        let metadata = git.appendingPathComponent("worktrees/local-name")
        let checkout = base.appendingPathComponent("elsewhere/local-name")
        let cwd = checkout.appendingPathComponent("nested/folder")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        try "gitdir: ../../named-repository/.git/worktrees/local-name\n".write(to: checkout.appendingPathComponent(".git"),
                                                                            atomically: true, encoding: .utf8)
        try "../..\n".write(to: metadata.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feature/the-branch\n".write(to: metadata.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        #expect(Git.checkout(for: cwd.path) == Git.Checkout(path: checkout.path, repository: project.path, head: .branch("feature/the-branch")))
        #expect(Git.checkout(for: project.path) == Git.Checkout(path: project.path, repository: project.path, head: .branch("main")))
        #expect(Git.checkout(for: checkout.appendingPathComponent("deleted").path) == nil)
        #expect(Git.checkout(for: base.path) == nil)
        #expect(Git.checkout(for: "") == nil)

        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", cwd: cwd.path))
        #expect(SessionMatch.find("named-repository feature/the-branch", live: store.ordered, history: []).map(\.target)
                == [.jump("s1")])

        let movedProject = base.appendingPathComponent("moved-repository")
        let movedGit = movedProject.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: movedGit, withIntermediateDirectories: true)
        try movedGit.path.write(to: metadata.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        store.ingest(envelope("Stop", cwd: cwd.path))
        #expect(store.sessions["s1"]?.branch == "feature/the-branch")
        #expect(store.sessions["s1"]?.checkout?.repository == movedProject.path)

        store.ingest(envelope("Stop", cwd: base.path))
        #expect(SessionMatch.find("moved-repository", live: store.ordered, history: []).isEmpty)
    }
}
