import Foundation
import Testing
@testable import Bellhop

private func titled(_ id: String = "s1", cwd: String = "/Users/h/Projects/atlas", title: String? = nil,
                    found: String? = nil, first: String? = nil, last: String? = nil, tty: String? = nil) -> AgentSession {
    var s = AgentSession(id: id, at: t0)
    s.cwd = cwd
    s.title = title
    s.foundTitle = found
    s.firstPrompt = first
    s.lastPrompt = last
    s.tty = tty
    return s
}

@Suite struct DisplayTitleTests {
    @Test func resolutionOrder() {
        #expect(titled(title: "T", found: "F", first: "P1", last: "P2").displayTitle == "T")
        #expect(titled(found: "F", first: "P1", last: "P2").displayTitle == "F")
        #expect(titled(first: "P1", last: "P2").displayTitle == "P1")
        #expect(titled(last: "P2").displayTitle == nil)  // the last prompt never titles a row
        #expect(titled().displayTitle == nil)  // nor does the folder
    }

    @Test func emptyStepsAreSkipped() {
        #expect(titled(title: "", found: "F").displayTitle == "F")
        #expect(titled(title: "  ", found: "", first: "P1").displayTitle == "P1")
        #expect(titled(title: "", found: "", first: "", last: "P2").displayTitle == nil)
        #expect(titled(title: "", found: "", first: "  ", last: "").displayTitle == nil)
    }

    @Test func firstPromptBecomesAHeadline() {
        let long = String(repeating: "abcdefghij ", count: 12)
        #expect((titled(first: long).displayTitle?.count ?? 0) <= 60)
        #expect(titled(first: long).displayTitle?.hasSuffix("…") == true)
        #expect(titled(first: "please fix the login").displayTitle == "Fix the login")
        #expect(titled(first: "short prompt").displayTitle == "Short prompt")
    }

    @Test func titlesAtOrBelowTheLimitKeepEveryCharacter() {
        let exact = String(repeating: "abcdefghij", count: 8)
        let shorter = String(exact.dropLast())
        #expect(titled(title: exact).displayTitle == exact)
        #expect(titled(found: shorter).displayTitle == shorter)
    }

    @Test func projectedTitleDistinguishesSourcePunctuationFromAnAddedEllipsis() {
        let title = String(repeating: "a", count: 79)
        #expect(titled(title: title + "…").projectedTitle == SessionTitle(text: title + "…", isShortened: false))
        #expect(titled(title: title + "bc").projectedTitle == SessionTitle(text: title + "…", isShortened: true))
        #expect(titled(first: "Please check this…").projectedTitle?.isShortened == false)
        #expect(titled(first: String(repeating: "word ", count: 18)).projectedTitle?.isShortened == true)
    }

    @Test func longTitlesEndAtANearbyWordBoundary() {
        let heading = "Refactor the Codex hook installer to preserve user hooks and back up config in"
        let long = heading + " the web app"
        #expect(titled(title: long).displayTitle == heading + "…")
        #expect(titled(found: long).displayTitle == heading + "…")

        let fullBeforeSpace = String(repeating: "123456789 ", count: 7) + "123456789"
        #expect(titled(title: fullBeforeSpace + " then stop").displayTitle == fullBeforeSpace + "…")
    }

    @Test func longWordsKeepAsMuchOfTheTitleAsFitsWithoutSplittingAGrapheme() {
        let grapheme = "👩🏽‍💻"
        let longWord = String(repeating: grapheme, count: 100)
        let titleWithLongWord = "Review " + longWord
        #expect(titled(title: longWord).displayTitle == String(repeating: grapheme, count: 79) + "…")
        #expect(titled(found: titleWithLongWord).displayTitle == "Review " + String(repeating: grapheme, count: 72) + "…")
    }

    @Test func titleWithNewlinesIsFlattened() {
        #expect(titled(title: "Fix\nthe   bug").displayTitle == "Fix the bug")
    }

    @Test func firstPromptIsSetOnceByTheReducer() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "  Refactor   the parser "], at: at(1))
        s.apply("UserPromptSubmit", ["prompt": "now add tests"], at: at(2))
        #expect(s.firstPrompt == "Refactor the parser")
        #expect(s.lastPrompt == "now add tests")
        #expect(s.displayTitle == "Refactor the parser")  // the headline, not the last prompt
    }

    @Test func blankFirstPromptDoesNotLockTheSlot() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "   "], at: at(1))
        #expect(s.firstPrompt == nil)
        s.apply("UserPromptSubmit", ["prompt": "real one"], at: at(2))
        #expect(s.firstPrompt == "real one")
    }

    @Test func sessionTitleComesFromSessionStart() {
        var s = session()
        s.apply("SessionStart", ["session_title": "My   session"], at: at(1))
        #expect(s.title == "My session")
        #expect(s.displayTitle == "My session")
    }

    @Test func projectStillWorksForTheViews() {
        #expect(titled(cwd: "/a/b/atlas").project == "atlas")
        #expect(titled(cwd: "").project == "session")
    }
}

@Suite struct LocationTests {
    private let home = "/Users/h"

    @Test func homeIsTilde() {
        #expect(titled(cwd: "/Users/h").location(home: home) == "~")
        #expect(titled(cwd: "/Users/h/").location(home: home) == "~")
        #expect(titled(cwd: "/Users/h").location(home: "/Users/h/") == "~")
    }

    @Test func directChildOfHomeKeepsTheTildePrefix() {
        #expect(titled(cwd: "/Users/h/Projects").location(home: home) == "~/Projects")
        #expect(titled(cwd: "/Users/h/Projects/").location(home: home) == "~/Projects")
    }

    @Test func deeperPathsShowTheLastComponent() {
        #expect(titled(cwd: "/Users/h/Projects/atlas").location(home: home) == "atlas")
        #expect(titled(cwd: "/tmp/x/y").location(home: home) == "y")
        #expect(titled(cwd: "/Users/hh").location(home: home) == "hh")  // a sibling prefix is not home
        #expect(titled(cwd: "/tmp/~").location(home: home) == "/tmp/~")  // a folder named ~ is not home
        #expect(titled(cwd: "/Users/h/~").location(home: home) == "~/~")
    }

    @Test func emptyCwdIsSession() {
        #expect(titled(cwd: "").location(home: home) == "session")
    }

    @Test func titleNeverFallsBackToTheLocation() {
        #expect(titled(cwd: NSHomeDirectory() + "/Projects").displayTitle == nil)
    }
}

@Suite struct LabelTests {
    @Test func uniqueTitlesAreUntouched() {
        let l = SessionLabels.titles([titled("a", title: "One"), titled("b", title: "Two")])
        #expect(l == ["a": "One", "b": "Two"])
    }

    @Test func emptyListGivesEmptyMap() {
        #expect(SessionLabels.titles([]).isEmpty)
    }

    @Test func collidingTitlesGetTheTty() {
        let l = SessionLabels.titles([
            titled("aaaa1111", title: "Same", tty: "ttys001"),
            titled("bbbb2222", title: "Same", tty: "ttys002"),
            titled("cccc3333", title: "Other"),
        ])
        #expect(l["aaaa1111"] == "Same · ttys001")
        #expect(l["bbbb2222"] == "Same · ttys002")
        #expect(l["cccc3333"] == "Other")
    }

    @Test func titlesThatCollideAfterTruncationKeepTheirTerminalSuffixes() {
        let heading = "Refactor the Codex hook installer to preserve user hooks and back up config in"
        let labels = SessionLabels.titles([
            titled("aaaa", title: heading + " Settings", tty: "ttys001"),
            titled("bbbb", title: heading + " Finder", tty: "ttys002"),
        ])
        #expect(labels == ["aaaa": heading + "… · ttys001", "bbbb": heading + "… · ttys002"])
    }

    @Test func missingTtyFallsBackToTheIdPrefix() {
        let l = SessionLabels.titles([titled("abcd-1111", title: "Same"), titled("wxyz-2222", title: "Same")])
        #expect(l["abcd-1111"] == "Same · abcd")
        #expect(l["wxyz-2222"] == "Same · wxyz")
    }

    @Test func unknownTtyMarkersAreNotUsed() {
        let l = SessionLabels.titles([titled("abcd", title: "Same", tty: "??"), titled("wxyz", title: "Same", tty: "")])
        #expect(l["abcd"] == "Same · abcd")
        #expect(l["wxyz"] == "Same · wxyz")
    }

    @Test func threeWayCollisionGivesDistinctSuffixes() {
        let l = SessionLabels.titles([
            titled("aaaa-1", title: "Same", tty: "ttys001"),
            titled("bbbb-2", title: "Same"),
            titled("cccc-3", title: "Same", tty: "ttys003"),
        ])
        #expect(Set(l.values).count == 3)
        #expect(l["aaaa-1"] == "Same · ttys001")
        #expect(l["bbbb-2"] == "Same · bbbb")
        #expect(l["cccc-3"] == "Same · ttys003")
    }

    @Test func sharedTtyOrSharedIdPrefixStillDifferentiates() {
        let sameTty = SessionLabels.titles([
            titled("aaaa-1", title: "Same", tty: "ttys001"), titled("bbbb-2", title: "Same", tty: "ttys001"),
        ])
        #expect(Set(sameTty.values).count == 2)
        let samePrefix = SessionLabels.titles([titled("abcd-1", title: "Same"), titled("abcd-2", title: "Same")])
        #expect(Set(samePrefix.values).count == 2)
    }

    @Test func sessionsSharingAFolderButNotATitleStayClean() {
        let l = SessionLabels.titles([titled("a", cwd: "/Users/h/Projects", first: "Fix login"),
                                      titled("b", cwd: "/Users/h/Projects", first: "Add search")])
        #expect(l == ["a": "Fix login", "b": "Add search"])
    }

    @Test func untitledRowsCollideAndGetASuffix() {
        let l = SessionLabels.titles([titled("abcd", cwd: "/x/atlas"), titled("wxyz", cwd: "/x/atlas")])
        #expect(l["abcd"] == "New session · abcd")
        #expect(l["wxyz"] == "New session · wxyz")
    }

    @Test func aSingleUntitledRowHasNoEntry() {
        let l = SessionLabels.titles([titled("a"), titled("b", title: "Named")])
        #expect(l == ["b": "Named"])  // the view shows "New session" for the missing one
    }
}

@Suite struct TitleLookupTests {
    init() { _ = TestEnv.support }

    private func store(_ results: [String?] = ["Found"]) -> (SessionStore, () -> [(String, String, String?)]) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var calls: [(String, String, String?)] = []
        var n = 0
        store.titleLookup = { agent, id, path in
            calls.append((agent, id, path))
            defer { n += 1 }
            return results[min(n, results.count - 1)]
        }
        return (store, { calls })
    }

    @Test func calledOnSessionStartPromptAndStopOnly() {
        let (st, calls) = store()
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["transcript_path": "/t/a.jsonl"]))
        #expect(calls().count == 1)
        #expect(calls()[0].0 == "claude")
        #expect(calls()[0].1 == "a")
        #expect(calls()[0].2 == "/t/a.jsonl")
        #expect(st.sessions["a"]?.foundTitle == "Found")
        for (i, name) in ["PreToolUse", "PostToolUse", "PermissionRequest", "Notification",
                          "SubagentStart", "SubagentStop", "PostToolUseFailure", "Interrupt"].enumerated() {
            st.ingest(agentEnvelope(name, session: "a", ts: Double(i + 2)))
        }
        #expect(calls().count == 1)
        st.ingest(agentEnvelope("UserPromptSubmit", session: "a", ts: 15))
        #expect(calls().count == 2)
        st.ingest(agentEnvelope("Stop", session: "a", ts: 20))
        #expect(calls().count == 3)
    }

    @Test func calledOnEveryReplayedEvent() {
        let (st, calls) = store()
        st.ingest(agentEnvelope("PreToolUse", session: "a", agent: "codex", ts: 1), replay: true)
        st.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 1), replay: true)
        #expect(calls().map(\.1) == ["a", "b"])
        #expect(calls().allSatisfy { $0.0 == "codex" })
        #expect(st.sessions["a"]?.foundTitle == "Found")
    }

    @Test func aDismissedClaudeSessionReturningOnAToolCallDoesNotLookUpItsTitle() {
        let (st, calls) = store()
        let id = "claude-tool-revival"
        st.ingest(agentEnvelope("SessionStart", session: id, ts: 1))
        st.dismiss(id)
        st.ingest(agentEnvelope("PreToolUse", session: id, ts: 2))
        #expect(st.sessions[id]?.agent == "claude")
        #expect(calls().count == 1)
    }

    @Test func aNewCodexThreadOnAToolCallDoesNotLookUpItsTitle() {
        let (st, calls) = store()
        st.ingest(agentEnvelope("PreToolUse", session: "a", agent: "codex"))
        #expect(st.sessions["a"]?.agent == "codex")
        #expect(calls().isEmpty)
    }

    enum CodexTitle: CaseIterable {
        case named, generated, unnamed
    }

    @Test(arguments: CodexTitle.allCases)
    func aCodexThreadReturningOnAToolCallLooksUpItsTitleBeforeStop(source: CodexTitle) throws {
        let id = UUID().uuidString.lowercased()
        let title = source == .unnamed ? nil : "Repair file indexing"
        let fixture = CodexFixture()
        fixture.thread(id, name: source == .named ? title : nil, title: source == .generated ? title : nil,
                       cwd: "", ms: 1_000_001_000)
        fixture.close()
        let db = fixture.db
        let home = fixture.dir
        let rollout = home.appendingPathComponent("sessions/rollout-\(id).jsonl")
        let spool = home.appendingPathComponent("spool")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(id)","source":"cli"}}"#
        try Data((header + "\n").utf8).write(to: rollout)

        var jobs: [() -> Void] = []
        let st = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() },
                              scheduleRolloutFallback: { _ in })
        st.clock = { at(2) }
        st.codexHome = home
        st.codexSpoolDirectory = spool
        var titleReads = 0
        var generatedReads = 0
        var detailsReads = 0
        st.titleLookup = { agent, thread, path in
            #expect(agent == "codex")
            #expect(thread == id)
            #expect(path == rollout.path)
            titleReads += 1
            return TitleLookup.resolve(agent: agent, id: thread, transcriptPath: path, db: db)
        }
        st.generatedTitleLookup = { agent, thread, path in
            generatedReads += 1
            return TitleLookup.generated(agent: agent, id: thread, transcriptPath: path, db: db)
        }
        st.detailsLookup = { _, _, _ in
            detailsReads += 1
            return nil
        }
        let history = CodexHistory.load(db: db)

        func ingest(_ event: String, at time: Double) {
            st.ingest(agentEnvelope(event, session: id, agent: "codex", ts: time,
                                    extra: ["transcript_path": rollout.path, "tool_name": "Read"]))
        }
        ingest("SessionStart", at: 1)
        while !jobs.isEmpty { jobs.removeFirst()() }
        #expect(st.sessions[id]?.displayTitle == title)
        #expect(titleReads == 1)
        #expect(generatedReads == 1)
        #expect(detailsReads == 1)
        st.dismiss(id)
        #expect(st.sessions[id] == nil)
        if let title {
            #expect(SessionMatch.find(title, live: st.ordered, history: history).map(\.target) == [.resume(id)])
        }

        ingest("PreToolUse", at: 3)
        try #require(jobs.count == 1)
        jobs.removeFirst()()  // Classify the rollout while holding any metadata work it schedules.
        #expect(st.sessions[id]?.displayTitle == nil)
        #expect(titleReads == 1)
        #expect(generatedReads == 1)
        #expect(jobs.count == 1)
        ingest("PostToolUse", at: 4)
        ingest("PreToolUse", at: 5)
        #expect(jobs.count == 1)
        while !jobs.isEmpty { jobs.removeFirst()() }

        #expect(titleReads == 2)
        #expect(generatedReads == 2)
        #expect(detailsReads == 1)
        #expect(st.sessions[id]?.foundTitle == (source == .named ? title : nil))
        #expect(st.sessions[id]?.generatedTitle == (source == .generated ? title : nil))
        #expect(st.sessions[id]?.displayTitle == title)
        let matches = SessionMatch.find(title ?? "", live: st.ordered, history: history)
        #expect(matches.map(\.target) == [.jump(id)])
        #expect(matches.map(\.title) == [title ?? "New session"])
    }

    @Test func nilResultKeepsThePreviousTitle() {
        let (st, calls) = store(["First", nil, ""])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        st.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        #expect(st.sessions["a"]?.foundTitle == "First")
        st.ingest(agentEnvelope("Stop", session: "a", ts: 3))  // empty string counts as no result
        #expect(st.sessions["a"]?.foundTitle == "First")
        #expect(calls().count == 3)
    }

    @Test func newResultReplacesTheOldOne() {
        let (st, _) = store(["First", "Second"])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        st.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        #expect(st.sessions["a"]?.foundTitle == "Second")
        #expect(st.sessions["a"]?.displayTitle == "Second")
    }

    @Test func staleEventsDoNotLookUp() {
        let (st, calls) = store()
        st.ingest(agentEnvelope("Stop", session: "a", ts: 10))
        st.ingest(agentEnvelope("Stop", session: "a", ts: 5))
        #expect(calls().count == 1)
    }

    @Test func noLookupInstalledIsFine() {
        let st = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        st.ingest(agentEnvelope("SessionStart", session: "a"))
        #expect(st.sessions["a"]?.foundTitle == nil)
    }

    @Test func sessionTitleBeatsFoundTitle() {
        let (st, _) = store()
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["session_title": "Mine"]))
        #expect(st.sessions["a"]?.foundTitle == "Found")
        #expect(st.sessions["a"]?.displayTitle == "Mine")
    }
}
