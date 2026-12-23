import AppKit
import BellhopSupport
import Foundation
import Observation
import Testing
@testable import Bellhop

private func link(_ number: Int, _ repository: String = "o/r") -> String {
    "https://github.com/\(repository)/pull/\(number)"
}

private func opened(_ links: [Any], at ts: Double, session: String = "a", name: String = "PostToolUse",
                    agent: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
    var event = extra
    event[HookDialect.openedPullRequestsKey] = links
    if let agent { return agentEnvelope(name, session: session, agent: agent, ts: ts, extra: event) }
    return envelope(name, session: session, ts: ts, extra: event)
}

/// A repository's list as gh printed it, asked `seconds` after the events' epoch.
private func list(_ entries: [(number: Int, branch: String)], at seconds: Double, repository: String = "o/r",
                  extra: String = "") -> PullRequestList {
    let items = entries.map { entry in
        #"{"number":\#(entry.number),"headRefName":"\#(entry.branch)","isDraft":false,"#
            + #""url":"\#(link(entry.number, repository))","isCrossRepository":false\#(extra)}"#
    }
    return PullRequestList(Data("[\(items.joined(separator: ","))]".utf8), started: t0 + seconds)
}

private func pull(_ number: Int, _ status: PullRequest.CheckStatus? = nil, draft: Bool = false,
                  repository: String = "o/r") -> PullRequest {
    PullRequest(number: number, isDraft: draft, url: URL(string: link(number, repository))!, checkStatus: status)
}

private func syncStore() -> SessionStore {
    _ = TestEnv.support
    return SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
}

private extension SessionStore {
    func opened(_ id: String = "a") -> [Int] { sessions[id]?.openedPullRequests.map(\.number) ?? [] }
    func recorded(_ id: String = "a") -> [Int] { sessions[id]?.openedLinks.map(\.number) ?? [] }
}

@MainActor
@Suite struct OpenedPullRequestRecordingTests {
    private let store = syncStore()

    @Test func onlyPublicPullRequestLinksAreKept() {
        store.ingest(opened([link(1), "http://github.com/o/r/pull/2", "https://github.com/o/r/issues/3",
                             "https://example.com/o/r/pull/4", "text", link(5) + "?x=1", link(6)], at: 1))
        #expect(store.recorded() == [6, 1])
        #expect(store.opened() == [], "nothing is shown before the watcher says the switch is on")
        store.setShowsOpenedPullRequests(true)
        #expect(store.sessions["a"]?.openedPullRequests == [pull(6), pull(1)])
    }

    @Test func aValueThatIsNotAnArrayOfStringsIsIgnored() {
        store.ingest(envelope("SessionStart", session: "a", ts: 0))
        for value: Any in [link(1), [link(2), 3] as [Any], ["url": link(4)], 5] {
            store.ingest(envelope("PostToolUse", session: "a", ts: 1,
                                  extra: [HookDialect.openedPullRequestsKey: value]))
        }
        #expect(store.recorded() == [])
    }

    @Test func linksAreDistinctIgnoringCaseAndNewestFirst() {
        store.ingest(opened([link(1), link(2)], at: 1))
        store.ingest(opened([link(3)], at: 2))
        #expect(store.recorded() == [3, 2, 1])
        store.ingest(opened([link(1, "O/R")], at: 3))
        #expect(store.recorded() == [1, 3, 2])
        // The same number elsewhere is another pull request.
        store.ingest(opened([link(1, "o/other")], at: 4))
        #expect(store.recorded() == [1, 1, 3, 2])
    }

    @Test func aSessionKeepsTheTwentyNewest() {
        for number in 1...25 { store.ingest(opened([link(number)], at: Double(number))) }
        #expect(store.recorded() == Array((6...25).reversed()))
        // A late event's older link does not push a newer one out.
        store.ingest(opened([link(99)], at: 2))
        #expect(store.recorded() == Array((6...25).reversed()))
    }

    @Test func aLinkInALateEventIsKeptWithoutChangingThePhase() {
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1, extra: ["prompt": "open one"]))
        store.ingest(envelope("Stop", session: "a", ts: 10))
        store.ingest(opened([link(7)], at: 5))
        #expect(store.recorded() == [7])
        #expect(store.sessions["a"]?.phase == .yourTurn)
    }

    @Test func aReplayedEventsLinkIsKept() {
        store.ingest(opened([link(7)], at: 1), replay: true)
        #expect(store.recorded() == [7])
    }

    @Test func aSubagentsEventCountsForItsSession() {
        store.ingest(envelope("SessionStart", session: "a", ts: 0))
        store.ingest(envelope("SubagentStart", session: "a", ts: 1, extra: ["agent_id": "helper"]))
        store.ingest(opened([link(7)], at: 2, extra: ["agent_id": "helper", "tool_name": "Bash"]))
        #expect(store.recorded() == [7])
        #expect(Set(store.sessions.keys) == ["a"])
    }

    @Test func linksOutliveAChangedDirectoryAndANewProcessAndGoWithTheSession() {
        store.ingest(envelope("SessionStart", session: "a", ts: 0, pid: 10, cwd: "/tmp/one"))
        store.ingest(opened([link(7)], at: 1))
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 2, cwd: "/tmp/two"))
        store.ingest(envelope("SessionStart", session: "a", ts: 3, pid: 11, cwd: "/tmp/two",
                              extra: ["source": "resume"]))
        #expect(store.recorded() == [7])
        store.ingest(envelope("SessionEnd", session: "a", ts: 4))
        #expect(store.sessions["a"] == nil)
        // Delivered late, from the life that ended.
        store.ingest(opened([link(8)], at: 3))
        store.ingest(envelope("SessionStart", session: "a", ts: 5))
        #expect(store.recorded() == [])
    }
}

@MainActor
@Suite struct OpenedPullRequestCodexWorkerTests {
    private struct Harness {
        let home: URL
        let store = syncStore()

        init() throws {
            home = TestEnv.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("bellhop-opened-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"),
                                                    withIntermediateDirectories: true)
            store.codexHome = home
            store.codexSpoolDirectory = home.appendingPathComponent("spool", isDirectory: true)
        }

        func clean() { try? FileManager.default.removeItem(at: home) }

        private func file(_ id: String) -> URL { home.appendingPathComponent("sessions/rollout-\(id).jsonl") }

        func rollout(_ id: String, parent: String) throws {
            let spawn: [String: Any] = ["parent_thread_id": parent, "depth": 1]
            let payload: [String: Any] = ["id": id, "source": ["subagent": ["thread_spawn": spawn]]]
            var data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": payload])
            data.append(UInt8(ascii: "\n"))
            try data.write(to: file(id))
        }

        /// An event a worker's own process sends, under its session ID `session`.
        func worker(_ child: String, session: String, at ts: Double, links: [String], rollout: Bool = true) {
            var extra: [String: Any] = ["agent_id": child, "tool_name": "Bash"]
            if rollout { extra["transcript_path"] = file(child).path }
            store.ingest(opened(links, at: ts, session: session, agent: "codex", extra: extra))
        }

        func root(at ts: Double) {
            store.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: ts))
        }
    }

    @Test(arguments: ["root", "leaf"])
    func aHostedWorkersLinkIsTheRootsUnderEitherSessionID(session: String) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("leaf", parent: "root")
        h.root(at: 0)
        h.worker("leaf", session: session, at: 1, links: [link(7)])
        #expect(h.store.recorded("root") == [7])
        #expect(Set(h.store.sessions.keys) == ["root"])
    }

    @Test(arguments: ["root", "leaf"])
    func aLinkSentBeforeTheRootAppearedMovesToIt(session: String) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("leaf", parent: "root")
        h.worker("leaf", session: session, at: 1, links: [link(7)])
        #expect(h.store.sessions.isEmpty)
        h.root(at: 2)
        #expect(h.store.recorded("root") == [7])
    }

    @Test func aWorkerFirstShownAsItsOwnRowLeavesItsLinkToTheRoot() throws {
        let h = try Harness()
        defer { h.clean() }
        h.root(at: 0)
        h.store.ingest(opened([link(7)], at: 1, session: "legacy", agent: "codex"))
        #expect(h.store.recorded("legacy") == [7])
        h.worker("legacy", session: "root", at: 2, links: [link(8)], rollout: false)
        #expect(Set(h.store.sessions.keys) == ["root"])
        #expect(h.store.recorded("root") == [8, 7])
    }

    @Test func aLinkProvenClosedStaysSoOnTheRootItMovesTo() throws {
        let h = try Harness()
        defer { h.clean() }
        h.store.setShowsOpenedPullRequests(true)
        h.root(at: 0)
        h.store.ingest(opened([link(7)], at: 1, session: "legacy", agent: "codex"))
        h.store.setPullRequestList(list([(8, "other")], at: 2), forRepository: "/work/repo")
        #expect(h.store.opened("legacy") == [])
        h.store.setPullRequestList(nil, forRepository: "/work/repo")
        h.worker("legacy", session: "root", at: 3, links: [link(9)], rollout: false)
        #expect(h.store.recorded("root") == [9, 7])
        #expect(h.store.opened("root") == [9])
    }

    @Test func twoSightingsOfOnePullRequestKeepOnlyAProofMadeAfterBoth() throws {
        func sighting(_ observed: Double, closed: Double? = nil) throws -> OpenedPullRequestLink {
            var sighting = try #require(OpenedPullRequestLink(link(7), observed: t0 + observed))
            sighting.closed = closed.map { t0 + $0 }
            return sighting
        }
        var session = AgentSession(id: "a", at: t0)
        session.noteOpened(try sighting(3))
        session.noteOpened(try sighting(1, closed: 5))
        #expect(session.openedLinks == [try sighting(3, closed: 5)])
        session.noteOpened(try sighting(4))
        #expect(session.openedLinks == [try sighting(4, closed: 5)])
        session.noteOpened(try sighting(6))
        #expect(session.openedLinks == [try sighting(6)])
        session.noteOpened(try sighting(2, closed: 5))
        #expect(session.openedLinks == [try sighting(6)])
    }
}

@MainActor
@Suite struct OpenedPullRequestDerivationTests {
    private let store = syncStore()
    private let repository = "/work/repo"

    /// Session `a` opened #7 one second after the epoch.
    init() {
        store.setShowsOpenedPullRequests(true)
        store.ingest(opened([link(7)], at: 1))
    }

    private func set(_ list: PullRequestList?, _ repository: String? = nil) {
        store.setPullRequestList(list, forRepository: repository ?? self.repository)
    }

    @Test func aListedLinkTakesTheListsDraftAndChecks() {
        let check = #","statusCheckRollup":[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"FAILURE"}]"#
        set(list([(7, "feat/x")], at: 2, extra: check))
        #expect(store.sessions["a"]?.openedPullRequests == [pull(7, .failure)])
        #expect(store.sessions["a"]?.pullRequestSummary?.labelWithChecks == "#7 · Checks failed")
    }

    @Test func aLinkACompleteLaterListLacksIsClosedAndComesBackIfListedAgain() {
        set(list([(8, "other")], at: 2))
        #expect(store.opened() == [])
        #expect(store.recorded() == [7])
        set(list([(8, "other"), (7, "feat/x")], at: 3))
        #expect(store.opened() == [7])
    }

    @Test func anEmptyListClosesItOnceAnEarlierListNamedTheRepository() {
        set(list([(8, "other")], at: 0))
        #expect(store.opened() == [7], "the list began before the link was seen")
        set(list([], at: 2))
        #expect(store.opened() == [])
    }

    @Test func aListThatNeverNamedTheRepositoryProvesNothing() {
        set(list([], at: 2))
        #expect(store.opened() == [7])
        set(list([(8, "other")], at: 3, repository: "o/elsewhere"))
        #expect(store.opened() == [7])
        // The repository a list is for does not take its name from another's.
        set(list([(9, "main")], at: 3), "/work/second")
        set(list([], at: 4))
        #expect(store.opened() == [])
    }

    @Test func aListAskedForBeforeTheLinkWasSeenProvesNothing() {
        set(list([(8, "other")], at: 0.5))
        #expect(store.opened() == [7])
        set(list([(8, "other")], at: 1))
        #expect(store.opened() == [7])
    }

    @Test func aListAsLongAsTheLimitProvesNothing() {
        set(list((100..<200).map { (number: $0, branch: "b\($0)") }, at: 2))
        #expect(store.opened() == [7])
        set(list((100..<199).map { (number: $0, branch: "b\($0)") }, at: 2))
        #expect(store.opened() == [])
    }

    @Test(arguments: [#"[{"number":8,"url":"https://github.com/o/r/pull/8"},{}]"#,
                      #"[{"number":8,"url":"https://github.com/o/r/pull/8"},5]"#])
    func aListWithAnUnreadableEntryProvesNothing(json: String) {
        set(PullRequestList(Data(json.utf8), started: t0 + 2))
        #expect(store.opened() == [7])
    }

    @Test func anAnswerThatIsNotAListProvesNothing() {
        set(list([(8, "other")], at: 0))
        set(PullRequestList(Data("{}".utf8), started: t0 + 2))
        #expect(store.opened() == [7])
    }

    @Test func aDroppedListTakesNoProofWithIt() {
        set(list([(8, "other")], at: 2))
        #expect(store.opened() == [])
        set(nil)
        #expect(store.opened() == [])
        #expect(store.recorded() == [7])
    }

    @Test func onlyAListAskedForAfterTheProofBringsItBack() {
        set(list([(8, "other")], at: 4))
        set(nil)
        let containing = [(number: 7, branch: "feat/x"), (number: 8, branch: "other")]
        set(list(containing, at: 3))
        #expect(store.opened() == [])
        set(list(containing, at: 4))
        #expect(store.opened() == [])
        set(list(containing, at: 5))
        #expect(store.opened() == [7])
    }

    @Test(arguments: [true, false], [true, false])
    func theNewerOfTwoClonesListsDecides(newerHasIt: Bool, newerFirst: Bool) {
        let without = [(number: 8, branch: "other")], with = [(number: 7, branch: "feat/x")] + without
        let newer = (path: repository, list: list(newerHasIt ? with : without, at: 3))
        let older = (path: "/work/second", list: list(newerHasIt ? without : with, at: 2))
        for clone in newerFirst ? [newer, older] : [older, newer] { set(clone.list, clone.path) }
        #expect(store.opened() == (newerHasIt ? [7] : []))
        if !newerHasIt {
            set(nil)
            #expect(store.opened() == [], "the older list was asked for before the proof")
        }
    }

    @Test func aSightingLaterThanTheProofStartsFresh() {
        set(list([(8, "other")], at: 2))
        store.ingest(opened([link(7)], at: 1.5))
        #expect(store.opened() == [])
        store.ingest(opened([link(7)], at: 3))
        #expect(store.opened() == [7])
    }

    @Test func aProofIsMadeWhetherOrNotNumbersShow() {
        store.setShowsOpenedPullRequests(false)
        set(list([(8, "other")], at: 2))
        set(nil)
        store.setShowsOpenedPullRequests(true)
        #expect(store.opened() == [])
    }

    @Test func agingVerdictsKeepWhatTheListProved() {
        set(list([(8, "other")], at: 2))
        store.clearPullRequestChecks(forRepository: repository)
        #expect(store.opened() == [])
    }

    @Test(arguments: [#""isCrossRepository":true"#, #""isCrossRepository":false"#])
    func aForksOrASecondPullRequestOfOneBranchIsStillOpen(cross: String) {
        let json = #"[{"number":9,"headRefName":"feat/x","isDraft":false,"url":"https://github.com/o/r/pull/9"},"#
            + #"{"number":7,"headRefName":"feat/x","isDraft":true,"url":"https://github.com/o/r/pull/7",\#(cross)}]"#
        let parsed = PullRequestList(Data(json.utf8), started: t0 + 2)
        #expect(parsed.byBranch["feat/x"]?.number == 9)
        set(parsed)
        #expect(store.sessions["a"]?.openedPullRequests == [pull(7, draft: true)])
    }

    @Test func theSwitchHidesEveryOpenedNumberAndShowsThemAgain() {
        store.ingest(opened([link(3, "o/other")], at: 2, session: "b"))
        store.setShowsOpenedPullRequests(false)
        #expect(store.opened("a") == [] && store.opened("b") == [])
        store.ingest(opened([link(4)], at: 3, session: "b"))
        #expect(store.opened("b") == [])
        store.setShowsOpenedPullRequests(true)
        #expect(store.opened("a") == [7])
        #expect(store.opened("b") == [4, 3])
    }

    @Test func anUnchangedListWritesNoSession() {
        final class Flag: @unchecked Sendable { var changed = false }
        set(list([(7, "feat/x")], at: 2))
        let flag = Flag()
        withObservationTracking { _ = store.sessions } onChange: { flag.changed = true }
        set(list([(7, "feat/x")], at: 3))
        store.setShowsOpenedPullRequests(true)
        #expect(!flag.changed)
        set(list([(8, "other")], at: 4))
        #expect(flag.changed)
        flag.changed = false
        withObservationTracking { _ = store.sessions } onChange: { flag.changed = true }
        set(list([(8, "other")], at: 5))
        #expect(!flag.changed)
    }

    @Test func theBranchsOwnIsListedOnceAndFirst() {
        let fixture = GitFixture()
        let repo = fixture.repo("repo", head: "ref: refs/heads/feat/x\n")
        store.ingest(envelope("SessionStart", session: "own", ts: 2, cwd: repo.path))
        store.ingest(opened([link(7, "O/R"), link(9)], at: 3, session: "own", extra: ["cwd": repo.path]))
        set(list([(7, "feat/x")], at: 4), repo.path)
        #expect(store.sessions["own"]?.pullRequest?.number == 7)
        #expect(store.opened("own") == [], "#9 is not in the list, and #7 is the branch's own")
        store.ingest(opened([link(10)], at: 5, session: "own", extra: ["cwd": repo.path]))
        #expect(store.sessions["own"]?.listedPullRequests.map(\.number) == [7, 10])
        let meta = SessionLabels.meta(Array(store.sessions.values))["own"]
        #expect(meta?.pullRequest == "#7, #10")
        #expect(meta?.pullRequestNumber == "#7, #10")
    }

    @Test(arguments: [true, false])
    func theWatcherShowsOpenedNumbersOnlyWithGhInstalledAndTheSwitchOn(installed: Bool) {
        let store = syncStore()
        store.ingest(opened([link(7)], at: 1))
        let watcher = PullRequestWatcher(store: store, cli: GitHubCLI(isInstalled: { installed }, list: { _, _ in }))
        watcher.enabled = false
        watcher.refresh()
        #expect(store.opened() == [])
        watcher.enabled = true
        #expect(store.opened() == (installed ? [7] : []))
        watcher.enabled = false
        #expect(store.opened() == [])
    }

}

/// A session that opened #7 in a repository the watcher looks at, with gh's answers given by hand.
@MainActor
@Suite struct OpenedPullRequestProofTests {
    private final class GH {
        var pending: [(Data?) -> Void] = []
        let clock = WatcherClock(from: t0 + 2)
    }

    private let gh = GH()
    private let store = syncStore()
    private let fixture = GitFixture()
    private let repo: String
    private let watcher: PullRequestWatcher

    init() {
        let gh = gh
        repo = fixture.repo("repo", head: "ref: refs/heads/main\n").path
        store.ingest(opened([link(7)], at: 1, extra: ["cwd": repo]))
        let cli = GitHubCLI(isInstalled: { true }, list: { _, done in gh.pending.append(done) })
        watcher = PullRequestWatcher(store: store, cli: cli, now: { gh.clock.now }, uptime: { gh.clock.uptime })
        watcher.refresh()
    }

    /// Answers the run in flight with these open pull requests, #8 being `main`'s; nil fails it.
    private func answer(_ numbers: [Int]?) throws {
        let done = try #require(gh.pending.last)
        gh.pending.removeLast()
        done(numbers.map { ghJSON($0.map { (number: $0, branch: $0 == 8 ? "main" : "b\($0)", draft: false) }) })
    }

    /// The next look, an hour on.
    private func look() {
        gh.clock.elapsed += 3600
        watcher.expanded = false
        watcher.expanded = true
    }

    private var branchNumber: Int? { store.sessions["a"]?.pullRequest?.number }

    @Test func aFailedLookAfterAProofKeepsItHiddenAndSoDoesTheOneThatDropsTheList() throws {
        try answer([8])
        #expect(store.opened() == [])
        look()
        try answer(nil)
        #expect(branchNumber == 8, "the first failure keeps the list")
        #expect(store.opened() == [])
        look()
        try answer(nil)
        #expect(branchNumber == nil, "the second drops it")
        #expect(store.opened() == [])
    }

    @Test func itStaysHiddenWhenTheLastSessionLeavesTheRepository() throws {
        try answer([8])
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 3, cwd: "/tmp/elsewhere"))
        look()
        #expect(branchNumber == nil && gh.pending.isEmpty)
        #expect(store.opened() == [])
    }

    @Test func itStaysHiddenThroughTheSwitchOffAndOn() throws {
        store.ingest(opened([link(9)], at: 1.5, extra: ["cwd": repo]))
        try answer([8, 9])
        #expect(store.opened() == [9])
        watcher.enabled = false
        #expect(store.opened() == [])
        watcher.enabled = true
        #expect(store.opened() == [9])
    }

    @Test func aLaterListThatContainsItBringsItBack() throws {
        try answer([8])
        for _ in 1...2 {
            look()
            try answer(nil)
        }
        look()
        try answer([8, 7])
        #expect(store.opened() == [7])
    }

    @Test func aLinkOpenedAfterTheLastGoodListStaysABareNumberThroughAFailedLook() throws {
        try answer([8])
        store.ingest(opened([link(10)], at: 100, extra: ["cwd": repo]))
        #expect(store.opened() == [10])
        for _ in 1...2 {
            look()
            try answer(nil)
            #expect(store.sessions["a"]?.openedPullRequests == [pull(10)])
        }
    }
}

@Suite struct PullRequestSummaryTests {
    @Test func oneIsWrittenAsItIs() {
        #expect(PullRequestSummary([]) == nil)
        #expect(PullRequestSummary([pull(27, .success, draft: true)])?.labelWithChecks == "#27 draft · Checks passed")
    }

    @Test func severalAreNumbersOnlyAndThreeAtMost() {
        #expect(PullRequestSummary([pull(27, draft: true), pull(211)])?.label == "#27, #211")
        #expect(PullRequestSummary([27, 211, 210].map { pull($0) })?.label == "#27, #211, #210")
        #expect(PullRequestSummary([27, 211, 210, 90, 85].map { pull($0) })?.label == "#27, #211, #210 +2")
    }

    @Test(arguments: [
        ([PullRequest.CheckStatus.success, .pending, .failure], PullRequest.CheckStatus.failure as PullRequest.CheckStatus?),
        ([.success, nil, .failure], .failure),
        ([.success, .pending, nil], .pending),
        ([.success, .success, .success], .success),
        ([.success, .success, nil], nil),
        ([nil, nil], nil),
    ])
    func theVerdictCoversAll(statuses: [PullRequest.CheckStatus?], verdict: PullRequest.CheckStatus?) {
        #expect(PullRequestSummary(statuses.enumerated().map { pull($0.offset + 1, $0.element) })?.checkStatus == verdict)
    }

    @Test func aCountedPullRequestStillDecidesTheVerdict() {
        let pulls = [pull(1, .success), pull(2, .success), pull(3, .success), pull(4, .failure)]
        #expect(PullRequestSummary(pulls)?.labelWithChecks == "#1, #2, #3 +1 · Checks failed")
    }
}

@Suite struct OpenedPullRequestFinderTests {
    private func opener(_ numbers: [Int]) -> AgentSession {
        var session = AgentSession(id: "opener", at: t0)
        session.title = "Wire the finder"
        session.cwd = "/work/wt/finder"
        session.openedPullRequests = numbers.map { pull($0) }
        return session
    }

    @Test(arguments: ["#211", "211", "#85"])
    func aSessionIsFoundByANumberItOpened(query: String) {
        let found = SessionMatch.find(query, live: [opener([27, 211, 210, 90, 85])], history: [])
        #expect(found.map(\.target) == [.jump("opener")])
        #expect(found.first?.context.contains("#27, #211, #210 +2") == true)
    }

    @Test func aNumberTheLineOnlyCountsIsShownWhenSearched() throws {
        let session = opener([27, 211, 210, 90, 85])
        let match = try #require(SessionMatch.find("85", live: [session], history: []).first)
        #expect(match.matchedContext?.match == "85")
        #expect(match.matchedContext?.text.hasPrefix("#90, #85") == true)
        #expect(SessionMatch.find("#86", live: [session], history: []).isEmpty)
    }
}
