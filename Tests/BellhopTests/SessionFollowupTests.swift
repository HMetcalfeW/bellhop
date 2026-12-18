import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

private func row(_ id: String, cwd: String = "/Users/h/Projects/atlas", branch: String? = nil,
                 agent: String = "claude") -> AgentSession {
    var s = AgentSession(id: id, at: t0)
    s.cwd = cwd
    s.branch = branch
    s.agent = agent
    return s
}

private func bash(_ command: String, id: String = "toolu_1") -> [String: Any] {
    ["tool_name": "Bash", "tool_input": ["command": command, "run_in_background": true], "tool_use_id": id]
}

// MARK: - Titles

@Suite struct HeadlineTests {
    @Test func stripsLeadingPoliteness() {
        #expect(Headline.make("please fix the login") == "Fix the login")
        #expect(Headline.make("Can you fix the login") == "Fix the login")
        #expect(Headline.make("could you, rename the foo helper") == "Rename the foo helper")
        #expect(Headline.make("PLEASE   add   tests") == "Add tests")
        #expect(Headline.make("Could you please fix it") == "Fix it")
    }

    @Test func keepsWordsThatMerelyStartLikeAnOpener() {
        #expect(Headline.make("Please") == nil)
        #expect(Headline.make("pleased to meet you") == "Pleased to meet you")
        #expect(Headline.make("canyon renderer is slow") == "Canyon renderer is slow")
    }

    @Test func keepsAPromptThatContainsPleaseLater() {
        #expect(Headline.make("Fix the login, please") == "Fix the login, please")
        #expect(Headline.make("Why can you not do this") == "Why can you not do this")
    }

    @Test func cutsALongPromptAtAWordBoundary() throws {
        let long = String(repeating: "alpha beta gamma ", count: 12)  // 204 characters
        let out = try #require(Headline.make(long))
        #expect(out.count <= 60)
        #expect(out.hasSuffix("…"))
        let body = String(out.dropLast())
        #expect(["alpha", "beta", "gamma"].contains(String(body.split(separator: " ").last ?? "")))
        #expect(out.first == "A")
    }

    @Test func aSingleHugeWordIsHardCut() throws {
        let out = try #require(Headline.make(String(repeating: "x", count: 200)))
        #expect(out.count == 60)
        #expect(out.hasSuffix("…"))
    }

    @Test func aPromptAtTheLimitIsLeftWhole() {
        let exact = String(repeating: "A", count: 60)
        #expect(Headline.make(exact) == exact)
        #expect(Headline.make(exact + "b")?.hasSuffix("…") == true)
    }

    @Test func leavesAShortPromptWholeAndCapitalises() {
        #expect(Headline.make("refactor the parser") == "Refactor the parser")
        #expect(Headline.make("Already Fine") == "Already Fine")
        #expect(Headline.make("  spaced\n out\tprompt ") == "Spaced out prompt")
    }

    @Test func emptyInputIsNil() {
        #expect(Headline.make(nil) == nil)
        #expect(Headline.make("") == nil)
        #expect(Headline.make("   \n\t ") == nil)
    }
}

@Suite struct TitleOrderTests {
    private func full() -> AgentSession {
        var s = row("a")
        s.title = "Session"
        s.foundTitle = "Found"
        s.firstPrompt = "please do the thing"
        return s
    }

    @Test func eachStepWinsInOrderAndIsSkippedWhenEmpty() {
        var s = full()
        #expect(s.displayTitle == "Session")
        s.title = ""
        #expect(s.displayTitle == "Found")
        s.foundTitle = "  "
        #expect(s.displayTitle == "Do the thing")
        s.firstPrompt = ""
        #expect(s.displayTitle == nil)
    }

    @Test func theSmartAndGeneratedTitlesSitBetweenTheFoundTitleAndTheHeadline() {
        var s = full()
        s.smartTitle = "Smart"
        s.generatedTitle = "Generated"
        #expect(s.displayTitle == "Session")
        s.title = nil
        #expect(s.displayTitle == "Found", "the agent's own name beats Bellhop's")
        s.foundTitle = nil
        #expect(s.displayTitle == "Smart")
        s.smartTitle = " "
        #expect(s.displayTitle == "Generated")
        s.generatedTitle = nil
        #expect(s.displayTitle == "Do the thing")
    }

    @Test func lastPromptAndFolderNeverTitleARow() {
        var s = row("a", cwd: "/Users/h/Projects/atlas")
        s.lastPrompt = "something"
        #expect(s.displayTitle == nil)
    }

    @Test func collisionSuffixCoversTitledAndUntitledRows() {
        var a = row("aaaa-1"), b = row("bbbb-2"), c = row("cccc-3"), d = row("dddd-4")
        a.title = "Same"; b.title = "Same"
        a.tty = "ttys001"
        let l = SessionLabels.titles([a, b, c, d])
        #expect(l["aaaa-1"] == "Same · ttys001")
        #expect(l["bbbb-2"] == "Same · bbbb")
        #expect(l["cccc-3"] == "New session · cccc")
        #expect(l["dddd-4"] == "New session · dddd")
    }

    @Test func distinctHeadlinesAreNotSuffixed() {
        var a = row("a"), b = row("b")
        a.firstPrompt = "Fix login"; b.firstPrompt = "Add search"
        #expect(SessionLabels.titles([a, b]) == ["a": "Fix login", "b": "Add search"])
    }

    @Test func lookupRunsOnUserPromptSubmitButNotOnToolEvents() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var calls: [String] = []
        store.titleLookup = { _, _, _ in calls.append("x"); return "Found" }
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 1))
        store.ingest(agentEnvelope("PostToolUse", session: "a", ts: 2))
        #expect(calls.isEmpty)
        store.ingest(agentEnvelope("UserPromptSubmit", session: "a", ts: 3, extra: ["prompt": "go"]))
        #expect(calls.count == 1)
        #expect(store.sessions["a"]?.foundTitle == "Found")
    }

    @Test func theGeneratedLookupRunsBesideTheTitleLookupAndFillsItsOwnField() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var calls: [String] = []
        store.titleLookup = { _, _, _ in nil }
        store.generatedTitleLookup = { agent, id, _ in calls.append("\(agent) \(id)"); return "Generated" }
        store.ingest(agentEnvelope("PreToolUse", session: "a", agent: "codex", ts: 1))
        #expect(calls.isEmpty)
        store.ingest(agentEnvelope("UserPromptSubmit", session: "a", agent: "codex", ts: 2, extra: ["prompt": "go"]))
        #expect(calls == ["codex a"])
        #expect(store.sessions["a"]?.generatedTitle == "Generated")
        #expect(store.sessions["a"]?.foundTitle == nil)
        // A later empty or missing answer leaves what was found.
        store.generatedTitleLookup = { _, _, _ in nil }
        store.ingest(agentEnvelope("Stop", session: "a", agent: "codex", ts: 3))
        #expect(store.sessions["a"]?.generatedTitle == "Generated")
    }

    @Test func aGeneratedTitleAloneStillAppliesWhenThereIsNoTitleLookup() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.generatedTitleLookup = { _, _, _ in "Generated" }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "a", agent: "codex", ts: 1, extra: ["prompt": "go"]))
        #expect(store.sessions["a"]?.generatedTitle == "Generated")
    }

    @Test func theTwoLookupsAnswerTogetherAndNeitherHidesTheOther() {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.titleLookup = { _, _, _ in "Found" }
        store.generatedTitleLookup = { _, _, _ in "Generated" }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "a", agent: "codex", ts: 1, extra: ["prompt": "go"]))
        #expect(store.sessions["a"]?.foundTitle == "Found")
        #expect(store.sessions["a"]?.generatedTitle == "Generated")
        #expect(store.sessions["a"]?.displayTitle == "Found")
    }
}

// MARK: - Meta rule

@Suite struct MetaTests {
    private let home = "/Users/h"

    private func meta(_ rows: [AgentSession]) -> [String: SessionLabels.Meta] {
        SessionLabels.meta(rows, home: home)
    }

    @Test func aSingleRowShowsItsFolder() {
        #expect(meta([row("a")])["a"]?.folder == "atlas")
    }

    @Test func aSharedFolderIsHiddenAndOutliersShowTheirOwn() {
        let rows = [row("a"), row("b"), row("c"), row("d", cwd: "/Users/h/Projects/zeta")]
        let m = meta(rows)
        #expect(m["a"]?.folder == nil)
        #expect(m["b"]?.folder == nil)
        #expect(m["c"]?.folder == nil)
        #expect(m["d"]?.folder == "zeta")
    }

    @Test func aTwoTwoTieShowsEveryFolder() {
        let rows = [row("a"), row("b"), row("c", cwd: "/x/zeta"), row("d", cwd: "/x/zeta")]
        let m = meta(rows)
        #expect(m.values.allSatisfy { $0.folder != nil })
        #expect(SessionLabels.commonFolder(["atlas", "atlas", "zeta", "zeta"]) == nil)
    }

    @Test func allDistinctFoldersAreShown() {
        let m = meta([row("a", cwd: "/x/one"), row("b", cwd: "/x/two"), row("c", cwd: "/x/three")])
        #expect(m.values.compactMap(\.folder).sorted() == ["one", "three", "two"])
    }

    @Test func distinctPathsWithTheSameBasenameShowTheirShortestSuffixes() {
        let m = meta([row("a", cwd: "/work/api/src"), row("b", cwd: "/work/web/src"),
                      row("c", cwd: "/work/docs")])
        #expect(m["a"]?.folder == "api/src")
        #expect(m["b"]?.folder == "web/src")
        #expect(m["c"]?.folder == "docs")
    }

    @Test func aCommonPathStillShowsWhenAnotherPathHasTheSameBasename() {
        let m = meta([row("a", cwd: "/one/api/src"), row("b", cwd: "/one/api/src/"),
                      row("c", cwd: "/two/api/src"), row("d", cwd: "/work/src"), row("e", cwd: "")])
        #expect(m["a"]?.folder == "one/api/src")
        #expect(m["b"]?.folder == "one/api/src")
        #expect(m["c"]?.folder == "two/api/src")
        #expect(m["d"]?.folder == "work/src")
        #expect(m["e"]?.folder == nil)
    }

    @Test func aShorterPathKeepsItsLeadingSlashWhenAllItsComponentsMatch() {
        let m = meta([row("a", cwd: "/src"), row("b", cwd: "/work/src")])
        #expect(m["a"]?.folder == "/src")
        #expect(m["b"]?.folder == "work/src")
    }

    @Test func aTrailingSlashDoesNotCreateAnotherFolder() {
        let m = meta([row("a", cwd: "/work/src"), row("b", cwd: "/work/src/"), row("c", cwd: "/work/docs")])
        #expect(m["a"]?.folder == nil)
        #expect(m["b"]?.folder == nil)
        #expect(m["c"]?.folder == "docs")
    }

    @Test func homeAndProjectsFoldersUseTheTildeForm() {
        let m = meta([row("a", cwd: "/Users/h"), row("b", cwd: "/Users/h/Projects")])
        #expect(m["a"]?.folder == "~")
        #expect(m["b"]?.folder == "~/Projects")
    }

    // The compact form keeps the distinguishing first component and the basename.
    @Test func longSuffixesGetACompactFormThatKeepsTheFirstComponentAndTheBasename() {
        let m = meta([row("a", cwd: "/w/customer-portal/service-platform-integration-production/src"),
                      row("b", cwd: "/w/customer-admin/service-platform-integration-production/src"),
                      row("c", cwd: "/w/tools/service-platform-integration-production/src")])
        #expect(m["a"]?.folder == "customer-portal/service-platform-integration-production/src")
        #expect(m["a"]?.compactFolder == "customer-portal/…/src")
        #expect(m["b"]?.compactFolder == "customer-admin/…/src")
        #expect(m["c"]?.compactFolder == "tools/…/src")
    }

    @Test func shortSuffixesNeedNoCompactForm() {
        let m = meta([row("a", cwd: "/work/api/src"), row("b", cwd: "/work/web/src")])
        #expect(m["a"]?.compactFolder == nil)
        #expect(m["b"]?.compactFolder == nil)
        #expect(meta([row("a")])["a"]?.compactFolder == nil)
    }

    @Test func aCompactFormThatWouldRepeatAnotherRowsIsDropped() {
        // x/m/s and x/n/s both compact to x/…/s, so neither may use it.
        let m = meta([row("a", cwd: "/p/x/m/s"), row("b", cwd: "/q/y/m/s"),
                      row("c", cwd: "/p/x/n/s"), row("d", cwd: "/q/z/n/s")])
        #expect(m["a"]?.folder == "x/m/s")
        #expect(m["c"]?.folder == "x/n/s")
        #expect(m["a"]?.compactFolder == nil)
        #expect(m["c"]?.compactFolder == nil)
        #expect(m["b"]?.compactFolder == "y/…/s")
        let drawn = m.values.compactMap { $0.compactFolder ?? $0.folder }
        #expect(Set(drawn).count == drawn.count)
    }

    // Three or more rows sharing a name, and collisions under home.
    @Test func threeCollidingPathsEachGetTheirOwnShortestSuffix() {
        let m = meta([row("a", cwd: "/one/api/src"), row("b", cwd: "/two/api/src"),
                      row("c", cwd: "/three/web/src"), row("d", cwd: "/four/docs")])
        #expect(m["a"]?.folder == "one/api/src")
        #expect(m["b"]?.folder == "two/api/src")
        #expect(m["c"]?.folder == "web/src")
        #expect(m["d"]?.folder == "docs")
        let four = meta([row("a", cwd: "/a/x/src"), row("b", cwd: "/b/x/src"),
                         row("c", cwd: "/c/y/src"), row("d", cwd: "/d/z/src")])
        #expect(four.values.compactMap(\.folder).sorted() == ["a/x/src", "b/x/src", "y/src", "z/src"])
        #expect(Set(four.values.compactMap(\.folder)).count == 4)
    }

    @Test func collisionsUnderHomeStayDistinctAndKeepTheTildeForms() {
        let m = meta([row("a", cwd: "/Users/h/Projects/api/src"), row("b", cwd: "/Users/h/Work/api/src"),
                      row("c", cwd: "/Users/h/api"), row("d", cwd: "/Users/h"), row("e", cwd: "/Users/h/Projects")])
        #expect(m["a"]?.folder == "Projects/api/src")
        #expect(m["b"]?.folder == "Work/api/src")
        #expect(m["c"]?.folder == "~/api")
        #expect(m["d"]?.folder == "~")
        #expect(m["e"]?.folder == "~/Projects")
    }

    @Test func aFolderLiterallyNamedTildeNeverTakesHomesLabel() {
        let m = meta([row("a", cwd: "/tmp/~"), row("b", cwd: "/Users/h")])
        #expect(m["a"]?.folder == "/tmp/~")
        #expect(m["b"]?.folder == "~")
    }

    @Test func homeChildrenWithTheSameNameAsAnotherRowKeepTheirTildeLabel() {
        let m = meta([row("a", cwd: "/Users/h/app"), row("b", cwd: "/srv/app"), row("c", cwd: "/opt/app")])
        #expect(m["a"]?.folder == "~/app")
        #expect(m["a"]?.distinguishesFolder == false)
        #expect(m["b"]?.folder == "srv/app")
        #expect(m["c"]?.folder == "opt/app")
    }

    // The fallback label abbreviates home with a tilde, and never names the real home.
    @Test func aPathThatIsAFullSuffixOfAnotherAbbreviatesHome() {
        let m = meta([row("a", cwd: "/Users/h/x/app"), row("b", cwd: "/mnt/Users/h/x/app")])
        #expect(m["a"]?.folder == "~/x/app")
        #expect(m["b"]?.folder == "mnt/Users/h/x/app")
        #expect(m["a"]?.compactFolder == "~/…/app")
        #expect(m.values.compactMap(\.folder).allSatisfy { !$0.hasPrefix("/Users/h") })
    }

    @Test func aFallbackOutsideHomeKeepsItsAbsolutePath() {
        let m = meta([row("a", cwd: "/x/app"), row("b", cwd: "/y/x/app")])
        #expect(m["a"]?.folder == "/x/app")
        let sibling = meta([row("a", cwd: "/Users/hh/x/app"), row("b", cwd: "/m/Users/hh/x/app")])
        #expect(sibling["a"]?.folder == "/Users/hh/x/app", "a sibling prefix is not home")
    }

    @Test func aRowWithoutACwdShowsNoFolder() {
        let m = meta([row("a", cwd: ""), row("b")])
        #expect(m["a"]?.folder == nil)
        #expect(m["b"]?.folder == "atlas")
    }

    @Test func mainAndMasterAreHiddenOtherBranchesShown() {
        let m = meta([row("a", branch: "main"), row("b", branch: "master"), row("c", branch: "feature/x"),
                      row("d", branch: nil), row("e", branch: "")])
        #expect(m["a"]?.branch == nil)
        #expect(m["b"]?.branch == nil)
        #expect(m["c"]?.branch == "feature/x")
        #expect(m["d"]?.branch == nil)
        #expect(m["e"]?.branch == nil)
    }

    @Test func theAgentShowsOnlyWithMixedAgents() {
        let one = meta([row("a"), row("b")])
        #expect(one.values.allSatisfy { $0.agent == nil })
        let two = meta([row("a"), row("b", agent: "codex")])
        #expect(two["a"]?.agent == "claude")
        #expect(two["b"]?.agent == "codex")
    }

    @Test func partsListFolderBranchAgentInOrder() {
        let m = meta([row("a", branch: "dev"), row("b", cwd: "/x/zeta", agent: "codex")])
        #expect(m["a"]?.parts == ["atlas", "dev", "claude"])
        #expect(m["b"]?.parts == ["zeta", "codex"])
        #expect(meta([]).isEmpty)
    }

    // MARK: Git context

    private func pull(_ number: Int, draft: Bool = false) -> PullRequest {
        PullRequest(number: number, isDraft: draft, url: URL(string: "https://github.com/o/r/pull/\(number)")!)
    }

    /// A row in a checkout: `path` is the working tree's root, `repository` the main one.
    private func gitRow(_ id: String, cwd: String, path: String, repository: String = "/repos/app",
                        head: Git.Head = .branch("feat/x"), pullRequest: PullRequest? = nil) -> AgentSession {
        var s = row(id, cwd: cwd, branch: head.branch)
        s.checkout = Git.Checkout(path: path, repository: repository, head: head)
        s.pullRequest = pullRequest
        return s
    }

    @Test func aSessionDeepInsideALinkedWorktreeIsLabelledWithTheWorktreeRootsName() {
        let m = meta([gitRow("a", cwd: "/w/trees/fix-login/Sources/App/Views", path: "/w/trees/fix-login")])
        #expect(m["a"]?.folder == "fix-login")
        #expect(m["a"]?.distinguishesFolder == true)
    }

    @Test func twoWorktreesWithOneNameGetTheShortestDistinctSuffixesAndCompactForms() {
        let m = meta([gitRow("a", cwd: "/x/one/trees/fix/src", path: "/x/one/trees/fix"),
                      gitRow("b", cwd: "/x/two/trees/fix", path: "/x/two/trees/fix"),
                      row("c", cwd: "/x/zeta")])
        #expect(m["a"]?.folder == "one/trees/fix")
        #expect(m["b"]?.folder == "two/trees/fix")
        #expect(m["a"]?.compactFolder == "one/…/fix")
        #expect(m["b"]?.compactFolder == "two/…/fix")
        #expect(m["a"]?.distinguishesFolder == true)
        #expect(m["c"]?.folder == "zeta")
    }

    @Test func twoSessionsInOneWorktreeBothKeepItsNameWhileAThirdRowSitsElsewhere() {
        let m = meta([gitRow("a", cwd: "/w/trees/fix", path: "/w/trees/fix"),
                      gitRow("b", cwd: "/w/trees/fix/src", path: "/w/trees/fix"),
                      row("c", cwd: "/Users/h/Projects/atlas")])
        #expect(m["a"]?.folder == "fix")
        #expect(m["b"]?.folder == "fix")
        #expect(m["a"]?.distinguishesFolder == true)
        #expect(m["b"]?.distinguishesFolder == true)
        #expect(m["c"]?.folder == "atlas")
        // The same two rows in a plain folder would have hidden it as the common one.
        let plain = meta([row("a", cwd: "/w/trees/fix"), row("b", cwd: "/w/trees/fix"), row("c", cwd: "/Users/h/Projects/atlas")])
        #expect(plain["a"]?.folder == nil)
    }

    @Test func aLinkedWorktreeDoesNotCountTowardTheCommonFolderOfTheOthers() {
        let m = meta([gitRow("a", cwd: "/w/trees/fix", path: "/w/trees/fix"),
                      row("b"), row("c")])
        #expect(m["a"]?.folder == "fix")
        #expect(m["b"]?.folder == nil)
        #expect(m["c"]?.folder == nil)
    }

    @Test func aMainCheckoutAndASubmoduleKeepTodaysCwdBasedLabel() {
        let main = gitRow("a", cwd: "/Users/h/Projects/atlas/Sources", path: "/Users/h/Projects/atlas",
                          repository: "/Users/h/Projects/atlas", head: .branch("dev"))
        let sub = gitRow("b", cwd: "/Users/h/Projects/atlas/vendor/lib/src", path: "/Users/h/Projects/atlas/vendor/lib",
                         repository: "/Users/h/Projects/atlas/vendor/lib", head: .branch("dev"))
        let m = meta([main, sub, row("c", cwd: "/Users/h/Projects/zeta")])
        #expect(m["a"]?.folder == "Sources")
        #expect(m["b"]?.folder == "src")
        #expect(m["a"]?.distinguishesFolder == false)
        #expect(m["b"]?.distinguishesFolder == false)
    }

    @Test func aDetachedCheckoutReadsDetachedWithItsShortCommit() {
        let m = meta([gitRow("a", cwd: "/w/trees/fix", path: "/w/trees/fix", head: .detached("1a2b3c4"))])
        #expect(m["a"]?.branch == "detached 1a2b3c4")
        #expect(m["a"]?.pullRequest == nil)
    }

    @Test func aPullRequestReadsNumberOrNumberAndDraft() {
        let m = meta([gitRow("a", cwd: "/w/trees/a", path: "/w/trees/a", pullRequest: pull(27)),
                      gitRow("b", cwd: "/w/trees/b", path: "/w/trees/b", pullRequest: pull(28, draft: true)),
                      gitRow("c", cwd: "/w/trees/c", path: "/w/trees/c")])
        #expect(m["a"]?.pullRequest == "#27")
        #expect(m["b"]?.pullRequest == "#28 draft")
        #expect(m["c"]?.pullRequest == nil)
        #expect(m["a"]?.parts == ["a", "feat/x", "#27"])
    }

    @Test func mainAndMasterShowOnlyWhenTheyHaveAPullRequest() {
        for name in ["main", "master"] {
            let without = meta([gitRow("a", cwd: "/w/trees/a", path: "/w/trees/a", head: .branch(name))])
            #expect(without["a"]?.branch == nil, "\(name) without a pull request")
            let with = meta([gitRow("a", cwd: "/w/trees/a", path: "/w/trees/a", head: .branch(name), pullRequest: pull(5))])
            #expect(with["a"]?.branch == name, "\(name) with one")
            #expect(with["a"]?.pullRequest == "#5")
        }
    }

    @Test func aSessionWithNoCheckoutAndNoRecordedBranchHasNeitherBranchNorPullRequest() {
        let m = meta([row("a")])
        #expect(m["a"]?.branch == nil)
        #expect(m["a"]?.pullRequest == nil)
        var recorded = row("b", branch: "feat/recorded")
        recorded.recordedBranch = "feat/recorded"
        #expect(meta([recorded])["b"]?.branch == "feat/recorded", "a recorded branch is shown when there is no checkout")
        #expect(meta([recorded])["b"]?.pullRequest == nil)
    }

    @Test func commonFolderNeedsTwoAndAStrictWinner() {
        #expect(SessionLabels.commonFolder([]) == nil)
        #expect(SessionLabels.commonFolder(["a"]) == nil)
        #expect(SessionLabels.commonFolder(["a", "b"]) == nil)
        #expect(SessionLabels.commonFolder(["a", "a"]) == "a")
        #expect(SessionLabels.commonFolder(["a", "a", "b", "b", "b"]) == "b")
    }
}

// MARK: - Child timing

@Suite struct ChildTimingTests {
    @Test func subagentStartedAtIsTheEventTime() {
        var s = session()
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: at(5))
        #expect(s.subagents.first?.startedAt == at(5))
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: at(9))  // a repeat
        #expect(s.subagents.first?.startedAt == at(5))
    }

    @Test func aSubagentCreatedByItsFirstToolUsesThatEventTime() {
        var s = session()
        s.apply("PreToolUse", ["agent_id": "a9", "agent_type": "Plan", "tool_name": "Grep",
                               "tool_input": ["pattern": "x"]], at: at(7))
        #expect(s.subagents.first?.startedAt == at(7))
    }

    @Test func shellStartedAtIsTheEventTime() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev"), at: at(3))
        #expect(s.shells.first?.startedAt == at(3))
    }

    @Test func aSnapshotKeepsAnEarlierTimeWhenIdsMatch() {
        var s = session()
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: at(2))
        s.apply("Stop", ["background_tasks": [
            ["id": "sh1", "type": "shell", "command": "npm run dev"],
            ["id": "a1", "type": "subagent", "agent_type": "Explore"],
        ]], at: at(10))
        #expect(s.subagents.first?.startedAt == at(2))
        #expect(s.shells.first?.startedAt == at(10))  // new id: the snapshot time
        s.apply("Stop", ["background_tasks": [["id": "sh1", "type": "shell", "command": "npm run dev"]]], at: at(20))
        #expect(s.shells.first?.startedAt == at(10))  // same id again: kept
    }

    @Test func aSnapshotKeepsTheTimeOfAShellWithTheSameId() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev", id: "same"), at: at(4))
        s.apply("Stop", ["background_tasks": [["id": "same", "type": "shell", "command": "npm run dev"]]], at: at(30))
        #expect(s.shells.first?.startedAt == at(4))
    }

    @Test func aSnapshotMatchesAShellByCommandWhenIdsDiffer() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev", id: "toolu_1"), at: at(0))
        s.apply("Stop", ["background_tasks": [["id": "task9", "type": "shell", "command": "npm run dev"]]], at: at(40))
        #expect(s.shells.map(\.id) == ["task9"])
        #expect(s.shells.first?.startedAt == at(0))
    }

    @Test func twoShellsWithOneCommandEachClaimOneEarlierEntry() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev", id: "t1"), at: at(1))
        s.apply("PreToolUse", bash("npm run dev", id: "t2"), at: at(2))
        s.apply("Stop", ["background_tasks": [
            ["id": "x1", "type": "shell", "command": "npm run dev"],
            ["id": "x2", "type": "shell", "command": "npm run dev"],
        ]], at: at(40))
        #expect(s.shells.map(\.startedAt) == [at(1), at(2)])
    }

    @Test func aDifferentCommandGetsTheSnapshotTime() {
        var s = session()
        s.apply("PreToolUse", bash("npm run dev", id: "t1"), at: at(1))
        s.apply("Stop", ["background_tasks": [["id": "x1", "type": "shell", "command": "make watch"]]], at: at(40))
        #expect(s.shells.first?.startedAt == at(40))
    }

    @Test func aSnapshotNeverMovesATimeLater() {
        var s = session()
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: at(8))
        s.apply("Stop", ["background_tasks": [["id": "a1", "type": "subagent", "agent_type": "Explore"]]], at: at(3))
        #expect(s.subagents.first?.startedAt == at(3))
    }
}

// MARK: - Shell liveness

@Suite struct ShellProbeTests {
    @Test func plainCommandsAreTheirOwnProbe() {
        #expect(ShellLiveness.probe("npm run dev") == "npm run dev")
        #expect(ShellLiveness.probe("tail -f log.txt") == "tail -f log.txt")
    }

    @Test func stopsAtAQuoteBackslashDollarOrBacktick() {
        #expect(ShellLiveness.probe(#"echo "a" && b"#) == "echo ")
        #expect(ShellLiveness.probe("make 'all' now") == "make ")
        #expect(ShellLiveness.probe(#"npm run a\ b"#) == "npm run a")
        #expect(ShellLiveness.probe("echo $HOME") == "echo ")
        #expect(ShellLiveness.probe("watch `date`") == "watch ")
    }

    @Test func usesOnlyTheFirstLine() {
        #expect(ShellLiveness.probe("npm run dev\nsecond line") == "npm run dev")
    }

    @Test func shortProbesAreNil() {
        #expect(ShellLiveness.probe("ls") == nil)
        #expect(ShellLiveness.probe("top") == nil)
        #expect(ShellLiveness.probe("") == nil)
        #expect(ShellLiveness.probe("   ") == nil)
        #expect(ShellLiveness.probe(#"a "quoted" start"#) == nil)
        #expect(ShellLiveness.probe(#""quoted first""#) == nil)
        #expect(ShellLiveness.probe("ls -l") == "ls -l")
    }
}

@Suite struct ShellStepTests {
    private let dev = BackgroundShell(id: "a", command: "npm run dev", startedAt: t0)
    private let short = BackgroundShell(id: "b", command: "ls", startedAt: t0)
    private let wrapped = ["/bin/zsh -c source snap.sh && eval 'npm run dev' < /dev/null && pwd -P"]

    @Test func aShellInTheDescendantsStays() {
        let r = ShellLiveness.step(shells: [dev], misses: ["a": 1], commands: wrapped)
        #expect(r.shells == [dev])
        #expect(r.misses.isEmpty)  // a sighting resets the count
    }

    @Test func absentOnceStaysAndIsCounted() {
        let r = ShellLiveness.step(shells: [dev], misses: [:], commands: ["/usr/bin/vim"])
        #expect(r.shells == [dev])
        #expect(r.misses == ["a": 1])
    }

    @Test func absentTwiceGoes() {
        let one = ShellLiveness.step(shells: [dev], misses: [:], commands: [])
        let two = ShellLiveness.step(shells: one.shells, misses: one.misses, commands: [])
        #expect(two.shells.isEmpty)
        #expect(two.misses.isEmpty)
    }

    @Test func aSightingBetweenMissesStartsTheCountOver() {
        let one = ShellLiveness.step(shells: [dev], misses: [:], commands: [])
        let seen = ShellLiveness.step(shells: one.shells, misses: one.misses, commands: wrapped)
        let again = ShellLiveness.step(shells: seen.shells, misses: seen.misses, commands: [])
        #expect(again.shells == [dev])
    }

    @Test func aShellWithoutAProbeIsTrackedByItsExactText() {
        let quoted = BackgroundShell(id: "q", command: #"cd "/w/repo" && go test ./..."#, startedAt: t0)
        #expect(ShellLiveness.probe(quoted.command) == nil)
        let claude = ["/bin/zsh -c source /u/.claude/shell-snapshots/snapshot-zsh-1.sh && eval "
                      + #"'cd "/w/repo" && go test ./...' < /dev/null && pwd -P >| /tmp/claude-1-cwd"#]
        #expect(ShellLiveness.step(shells: [quoted], misses: ["q": 1], commands: claude).shells == [quoted])
        let one = ShellLiveness.step(shells: [short, quoted], misses: [:], commands: [])
        let two = ShellLiveness.step(shells: one.shells, misses: one.misses, commands: [])
        #expect(one.shells.count == 2)
        #expect(two.shells.isEmpty, "absence now ends every shell, probe or not")
    }

    @Test func shellsAreJudgedIndependently() {
        let r = ShellLiveness.step(shells: [dev, short], misses: ["a": 1, "b": 1], commands: wrapped)
        #expect(r.shells == [dev])
    }
}

@Suite struct ShellPruneTests {
    init() { _ = TestEnv.support }

    private func store(pid: Int? = 700, agent: String = "claude") -> SessionStore {
        let st = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        st.ingest(agentEnvelope("SessionStart", session: "a", agent: agent, ts: 1, pid: pid))
        st.ingest(agentEnvelope("PreToolUse", session: "a", agent: agent, ts: 2, pid: pid, extra: bash("npm run dev")))
        return st
    }

    private func prune(_ st: SessionStore, _ commands: [String], times: Int = 1) {
        let processes = commands.map { ProcessTree.Descendant(command: $0) }
        for _ in 0..<times { st.prune(now: at(10), alive: { _ in true }, descendants: { _ in processes }) }
    }

    @Test func aShellInTheDescendantListStays() {
        let st = store()
        prune(st, ["zsh -c eval 'npm run dev'"], times: 3)
        #expect(st.sessions["a"]?.shells.count == 1)
    }

    @Test func absentOnceStaysAbsentTwiceGoes() {
        let st = store()
        prune(st, [])
        #expect(st.sessions["a"]?.shells.count == 1)
        prune(st, [])
        #expect(st.sessions["a"]?.shells.isEmpty == true)
    }

    @Test func theProbeAsksAboutTheSessionsOwnPid() {
        let st = store(pid: 4242)
        var asked: [Int32] = []
        st.prune(now: at(10), alive: { _ in true }, descendants: { asked.append($0); return [] })
        #expect(asked == [4242])
    }

    @Test func aRemovedSessionLeavesNoMissesBehind() {
        let st = store()
        prune(st, [])
        st.remove("a")
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 20, pid: 700))
        st.ingest(agentEnvelope("PreToolUse", session: "a", ts: 21, pid: 700, extra: bash("npm run dev")))
        prune(st, [])
        #expect(st.sessions["a"]?.shells.count == 1)  // the first miss of the new life, not the second
    }

    @Test func codexSessionsAreSkipped() {
        let st = store(agent: "codex")
        var asked = 0
        for _ in 0..<3 { st.prune(now: at(10), alive: { _ in true }, descendants: { _ in asked += 1; return [] }) }
        #expect(asked == 0)
        #expect(st.sessions["a"]?.shells.count == 1)
    }

    @Test func sessionsWithoutAPidAreSkipped() {
        let st = store(pid: nil)
        var asked = 0
        for _ in 0..<3 { st.prune(now: at(10), alive: { _ in true }, descendants: { _ in asked += 1; return [] }) }
        #expect(asked == 0)
        #expect(st.sessions["a"]?.shells.count == 1)
    }

    @Test func sessionsWithoutShellsAreNotProbed() {
        let st = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, pid: 700))
        var asked = 0
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in asked += 1; return [] })
        #expect(asked == 0)
    }

    @Test func droppingAMainThreadShellChangesNoPhase() {
        let st = store()
        var moves = 0
        st.onTransition = { _, _ in moves += 1 }
        st.ingest(agentEnvelope("Notification", session: "a", ts: 3, pid: 700, extra: ["notification_type": "idle_prompt"]))
        #expect(st.sessions["a"]?.phase == .yourTurn)  // a main-thread shell does not hold the row
        moves = 0
        let before = st.sessions["a"]
        prune(st, [], times: 2)
        let after = st.sessions["a"]
        #expect(after?.shells.isEmpty == true)
        #expect(after?.phase == before?.phase)
        #expect(after?.phaseSince == before?.phaseSince)
        #expect(after?.attention == before?.attention)
        #expect(after?.updatedAt == before?.updatedAt)
        #expect(moves == 0)
    }

    @Test func aShellQueuedBehindAPermissionPromptIsNotDropped() {
        let st = store()
        st.ingest(agentEnvelope("PermissionRequest", session: "a", ts: 3, pid: 700, extra: bash("npm run dev")))
        #expect(st.sessions["a"]?.phase == .attention)
        prune(st, [], times: 5)  // well past two ticks, no process yet
        #expect(st.sessions["a"]?.shells.count == 1)
        // Approved: the command starts and its process appears.
        st.ingest(agentEnvelope("PostToolUse", session: "a", ts: 4, pid: 700))
        #expect(st.sessions["a"]?.phase == .working)
        prune(st, ["zsh -c eval 'npm run dev'"], times: 3)
        #expect(st.sessions["a"]?.shells.count == 1)
        // It ends: two empty ticks after leaving attention drop it.
        prune(st, [])
        #expect(st.sessions["a"]?.shells.count == 1)
        prune(st, [])
        #expect(st.sessions["a"]?.shells.isEmpty == true)
    }

    @Test func missesBeforeAttentionDoNotCarryOver() {
        let st = store()
        prune(st, [])  // one miss
        st.ingest(agentEnvelope("PermissionRequest", session: "a", ts: 3, pid: 700, extra: bash("other")))
        prune(st, [])  // held
        st.ingest(agentEnvelope("PostToolUse", session: "a", ts: 4, pid: 700))
        prune(st, [])  // first miss after attention
        #expect(st.sessions["a"]?.shells.count == 1)
        prune(st, [])
        #expect(st.sessions["a"]?.shells.isEmpty == true)
    }

    @Test func aShellWithAShortCommandIsTrackedByItsExactText() {
        let st = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, pid: 700))
        st.ingest(agentEnvelope("PreToolUse", session: "a", ts: 2, pid: 700, extra: bash("ls")))
        prune(st, ["/bin/zsh -c source /u/.claude/shell-snapshots/snapshot-zsh-1.sh && eval 'ls' < /dev/null"], times: 4)
        #expect(st.sessions["a"]?.shells.count == 1)
        prune(st, [], times: 2)
        #expect(st.sessions["a"]?.shells.isEmpty == true)
    }

    @Test func aDeadSessionIsStillRemovedByTheSamePass() {
        let st = store()
        st.prune(now: at(10), alive: { _ in false }, descendants: { _ in [] })
        #expect(st.sessions["a"] == nil)
    }
}

// MARK: - Process table

@Suite struct ProcessTreeTests {
    @Test func descendantsFollowTheParentTableTransitively() {
        let parents: [Int32: Int32] = [10: 1, 11: 10, 12: 11, 13: 10, 20: 1, 21: 20]
        #expect(Set(ProcessTree.descendants(of: 10, parents: parents)) == [11, 12, 13])
        #expect(ProcessTree.descendants(of: 21, parents: parents).isEmpty)
        #expect(ProcessTree.descendants(of: 99, parents: parents).isEmpty)
    }

    @Test func aCycleInTheTableTerminates() {
        let parents: [Int32: Int32] = [2: 1, 1: 2, 3: 2]
        #expect(Set(ProcessTree.descendants(of: 1, parents: parents)) == [2, 3])
    }

    /// Reads the process table until one command contains `marker` or `maxReads` reads have missed it,
    /// calling `sleep(pause)` between reads and never after the last. A read can miss a live process, so a
    /// miss is retried; only the count ends the wait. It reads at least once and returns the last table it saw.
    static func waitForCommand(
        containing marker: String, maxReads: Int, pause: Duration,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        read: () -> [ProcessTree.Descendant]
    ) async throws -> (processes: [ProcessTree.Descendant], found: Bool) {
        var processes: [ProcessTree.Descendant] = []
        var reads = 0
        repeat {
            if reads > 0 { try await sleep(pause) }
            processes = read()
            reads += 1
            if processes.contains(where: { $0.command.contains(marker) }) { return (processes, true) }
        } while reads < maxReads
        return (processes, false)
    }

    @Test(arguments: [(1, 10), (2, 10), (7, 10), (10, 10), (11, 10)])
    func theWaitRetriesAMissedReadUntilTheMarkerShows(foundOnCall: Int, maxReads: Int) async throws {
        var calls = 0
        let seen = try await Self.waitForCommand(containing: "probe-marker", maxReads: maxReads, pause: .zero) {
            calls += 1
            return calls >= foundOnCall ? [ProcessTree.Descendant(pid: 7, command: "sh -c probe-marker")] : []
        }
        let shouldFind = foundOnCall <= maxReads
        #expect(seen.found == shouldFind)
        #expect(calls == min(foundOnCall, maxReads))
        #expect(seen.processes.map(\.pid) == (shouldFind ? [7] : []))
    }

    @Test func theWaitGivesUpAfterMaxReadsWhenTheMarkerNeverShows() async throws {
        var calls = 0
        // The marker would show on the read after the last one allowed, so a missing bound fails here.
        let seen = try await Self.waitForCommand(containing: "probe-marker", maxReads: 3, pause: .zero) {
            calls += 1
            let command = calls > 3 ? "probe-marker" : "sh -c something else"
            return [ProcessTree.Descendant(pid: Int32(calls), command: command)]
        }
        #expect(!seen.found)
        #expect(calls == 3)
        // The last table seen comes back, so a failure can say what was there.
        #expect(seen.processes.map(\.pid) == [3])
    }

    @Test(arguments: [1, 0, -1])
    func theWaitReadsExactlyOnceWhenMaxReadsAllowsOneOrLess(maxReads: Int) async throws {
        var calls = 0
        let seen = try await Self.waitForCommand(containing: "probe-marker", maxReads: maxReads, pause: .zero) {
            calls += 1
            let command = calls > 1 ? "probe-marker" : "something else"
            return [ProcessTree.Descendant(pid: Int32(calls), command: command)]
        }
        #expect(!seen.found)
        #expect(calls == 1)
        #expect(seen.processes.map(\.pid) == [1])
    }

    // The pause is the only thing that spaces the reads, so it is recorded: one between each pair of reads,
    // none after the last and none before the first.
    @Test(arguments: [(6, 5, 4), (3, 5, 2), (5, 5, 4), (1, 5, 0)])
    func theWaitSleepsBetweenReadsAndNeverAfterTheLast(foundOnCall: Int, maxReads: Int, sleeps: Int) async throws {
        var calls = 0
        var slept: [Duration] = []
        let pause = Duration.milliseconds(7)
        let seen = try await Self.waitForCommand(
            containing: "probe-marker", maxReads: maxReads, pause: pause,
            sleep: { slept.append($0) },
            read: {
                calls += 1
                let command = calls >= foundOnCall ? "probe-marker" : "something else"
                return [ProcessTree.Descendant(pid: Int32(calls), command: command)]
            })
        #expect(seen.found == (foundOnCall <= maxReads))
        #expect(slept == Array(repeating: pause, count: sleeps))
        #expect(slept.count == calls - 1)
    }

    @Test func aCancelledTaskEndsTheWaitInsteadOfLooping() async {
        // The reader cancels its own task on the first read, so the cancellation has landed by the first sleep.
        let waiting = Task {
            var calls = 0
            return try await Self.waitForCommand(
                containing: "probe-marker", maxReads: 5, pause: .zero,
                sleep: { _ in try Task.checkCancellation() },
                read: {
                    calls += 1
                    if calls == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                    return []
                })
        }
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }

    private func buffer(argc: Int32, path: String, argv: [String], env: [String] = ["A=1"], pad: Int = 3) -> [UInt8] {
        var raw = withUnsafeBytes(of: argc) { Array($0) }
        raw += Array(path.utf8) + [0] + [UInt8](repeating: 0, count: pad)
        for a in argv { raw += Array(a.utf8) + [0] }
        for e in env { raw += Array(e.utf8) + [0] }
        return raw
    }

    @Test func parsesArgvAndIgnoresPathPaddingAndEnvironment() {
        let raw = buffer(argc: 3, path: "/bin/zsh", argv: ["zsh", "-c", "eval 'npm run dev'"])
        #expect(ProcessTree.parseArguments(raw) == ["zsh", "-c", "eval 'npm run dev'"])
    }

    @Test func aShortOrEmptyBufferIsNil() {
        #expect(ProcessTree.parseArguments([]) == nil)
        #expect(ProcessTree.parseArguments([1, 0, 0]) == nil)
        #expect(ProcessTree.parseArguments(buffer(argc: 0, path: "/bin/sh", argv: [])) == nil)
    }

    @Test func aTruncatedBufferReturnsWhatIsThere() {
        let raw = buffer(argc: 5, path: "/bin/sh", argv: ["sh", "-c"], env: [])
        #expect(ProcessTree.parseArguments(raw) == ["sh", "-c"])
    }

    @Test func readsOwnArgumentsAndRejectsAMissingPid() {
        #expect(ProcessTree.arguments(of: getpid())?.isEmpty == false)
        #expect(ProcessTree.arguments(of: Int32.max) == nil)
        #expect(ProcessTree.parentTable()[getpid()] != nil)
    }

    @Test func seesARealChildWrapperCommandLine() async throws {
        // The shell blocks on its stdin, so it is alive however slow the machine is; closing the
        // pipe in the defer lets it finish on its own. Nothing is signalled.
        let marker = "read line; echo bellhop-wp7-probe"
        let testStart = Date()
        let child = Process()
        let stdin = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", marker]
        child.standardInput = stdin
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer {
            try? stdin.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        // One read of the process table can miss a live child: the kernel refuses `KERN_PROCARGS2` now
        // and then while many processes start and exit. A miss is a missed read, not a verdict, so the
        // read is repeated until the child shows.
        // The wait is bounded by a count of reads, not a deadline, because the repo does not use deadlines
        // in tests. If it fails, the defer still closes the pipe.
        let maxReads = 4000
        let seen = try await Self.waitForCommand(
            containing: marker, maxReads: maxReads, pause: .milliseconds(5)
        ) { ProcessTree.descendantProcesses(of: getpid()) }
        let processes = seen.processes
        let commands = processes.map(\.command)
        try #require(seen.found, "\"\(marker)\" not seen in \(maxReads) reads; last table: \(processes.count) processes, pids \(processes.map(\.pid))")
        #expect(commands.contains { $0.contains(marker) })
        // The start time is the kernel's: after this test began, not in the future.
        let started = try #require(processes.first { $0.command.contains(marker) }?.started)
        #expect(started <= Date() && started > testStart.addingTimeInterval(-1))
        let probe = try #require(ShellLiveness.probe(marker))
        #expect(ShellLiveness.step(shells: [BackgroundShell(id: "x", command: marker)], misses: [:], commands: commands)
            .misses.isEmpty)
        #expect(commands.contains { $0.contains(probe) })
        #expect(ProcessTree.descendantProcesses(of: Int32.max).isEmpty)
    }
}
