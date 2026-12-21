import Foundation
import Testing
@testable import Bellhop

@Suite struct OpenQuestionsTests {
    init() { _ = TestEnv.support }

    private func ask(_ id: String, _ questions: [String], agent: String? = nil) -> [String: Any] {
        var event: [String: Any] = [
            "tool_name": "AskUserQuestion", "tool_use_id": id,
            "tool_input": ["questions": questions.map { ["question": $0] }],
        ]
        event["agent_id"] = agent
        return event
    }

    private let permission: [String: Any] = [
        "tool_name": "Bash", "tool_use_id": "permission", "tool_input": ["command": "make"],
    ]

    @Test func theOldestQuestionSurvivesANewerPermissionAndCountsAllPendingBatches() throws {
        var s = session("waiting")
        let first = ask("first", ["Select the cache?", "Select the database?"])
        let second = ask("second", ["Keep the logs?"], agent: "builder")
        s.apply("PreToolUse", first, at: at(1))
        s.apply("PermissionRequest", first, at: at(2))  // The two hooks carry the same request ID.
        s.apply("PreToolUse", second, at: at(3))
        s.apply("PermissionRequest", permission, at: at(4))
        #expect(s.attention?.kind == .permission)
        let questions = try #require(s.openQuestions)
        #expect(questions.count == 3)
        #expect(questions.preview == "Select the cache?")
        #expect(questions.since == at(1))
        #expect(!questions.previewPossiblyStale)
        #expect(questions.otherPossiblyStaleCount == 0)

        s.apply("PostToolUse", first, at: at(5))
        #expect(s.openQuestions?.count == 1)
        #expect(s.openQuestions?.preview == "Keep the logs?")
        #expect(s.openQuestions?.since == at(3))
        s.apply("SubagentStop", ["agent_id": "builder"], at: at(6))
        #expect(s.openQuestions == nil)
        #expect(s.attention?.kind == .permission)
    }

    @Test func aDetachedGroupCountsEveryPossiblyStaleQuestionWithMissingWording() throws {
        var s = session("detached")
        s.apply("PreToolUse", ask("oversize", Array(repeating: "Use this fixture?", count: 9)), at: at(1))
        s.possiblyStaleDetachedApproval = true
        let questions = try #require(s.openQuestions)
        #expect(questions.preview == "Question for you")
        #expect(questions.previewPossiblyStale)
        #expect(questions.count == 9)
        #expect(questions.otherPossiblyStaleCount == 8)
    }

    @Test func finderKeepsQuestionResultsLiveAndPreservesTheRemainingSearchTerms() {
        var portal = session("portal")
        portal.title = "Café portal"
        portal.apply("PreToolUse", ask("portal", ["Select the cache?"]), at: at(1))
        var web = session("web")
        web.apply("PreToolUse", ask("web", ["Pick a browser?"]), at: at(2))
        var waitingForPermission = session("permission")
        waitingForPermission.apply("PermissionRequest", permission, at: at(3))
        var prose = session("prose")
        prose.apply("Stop", ["last_assistant_message": "Use the current cache?"], at: at(4))
        var codex = session("codex")
        codex.agent = "codex"
        codex.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Choose a cache?"], at: at(5))
        let live = [portal, web, waitingForPermission, prose, codex]
        let history = [HistoryEntry(id: "past", cwd: "/past", title: "Café portal", lastActive: t0)]

        #expect(SessionMatch.find("is:question ", live: live, history: history).map(\.target) == [.jump("portal"), .jump("web")])
        let results = SessionMatch.find("cafe IS:QUESTION cache", live: live, history: history)
        #expect(results.map(\.target) == [.jump("portal")])
        #expect(results.first?.openQuestions?.preview == "Select the cache?")
        #expect(SessionMatch.find("is:question unrelated", live: live, history: history).isEmpty)
        #expect(SessionMatch.find("cache", live: live, history: history).isEmpty)
        let regular = SessionMatch.find("cafe", live: live, history: history)
        #expect(regular.map(\.target) == [.jump("portal"), .resume("past")])
        #expect(regular.allSatisfy { $0.openQuestions == nil })
    }

    @MainActor @Test func aStaleHighlightedQuestionDoesNotHighlightAnotherSession() {
        var waiting = session("remaining")
        waiting.apply("PreToolUse", ask("ask", ["Which cache?"]), at: at(1))
        let ui = IslandUI()
        ui.finderQuery = "IS:QUESTION "
        let questions = SessionMatch.find(ui.finderQuery, live: [waiting], history: [])
        let finder = SessionFinderView(ui: ui, results: questions, now: at(2))
        #expect(finder.selection == .jump("remaining"))
        ui.hovered = .jump("resolved")
        #expect(finder.selection == nil)
        ui.hovered = .jump("remaining")
        #expect(finder.selection == .jump("remaining"))

        ui.finderQuery = ""
        ui.hovered = .jump("resolved")
        let regular = SessionMatch.find(ui.finderQuery, live: [waiting], history: [])
        #expect(SessionFinderView(ui: ui, results: regular, now: at(2)).selection == .jump("remaining"))
    }

    @Test func previewsSanitizeControlCharactersAndConstrainLength() throws {
        var s = session()
        s.apply("PreToolUse", ask("first", ["  Choose\u{202e}   the\nproject?  "]), at: at(1))
        #expect(s.openQuestions?.preview == "Choose the project?")
        s.apply("Interrupt", [:], at: at(2))
        #expect(s.openQuestions == nil)
        s.apply("PreToolUse", ask("long", [String(repeating: "another detail ", count: 50) + "now?"]), at: at(3))
        let preview = try #require(s.openQuestions?.preview)
        #expect(preview.hasPrefix("another detail"))
        #expect(preview.count <= 160)
    }

    @Test func endingTheSessionAndDelayedHooksLeaveNoStaleFinderEntry() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "waiting"
        let question = ask("old", ["Select the cache?"])
        func matches() -> [IslandTarget] { SessionMatch.find("is:question ", live: store.ordered, history: []).map(\.target) }

        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 1, extra: question))
        #expect(matches() == [.jump(id)])
        store.ingest(agentEnvelope("SessionEnd", session: id, ts: 3))
        #expect(matches().isEmpty)
        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 2, extra: question))
        #expect(matches().isEmpty)
        store.ingest(agentEnvelope("SessionStart", session: id, ts: 4, extra: ["source": "resume"]))
        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 2, extra: question))
        #expect(matches().isEmpty)
    }

    @Test func aFrozenNeedsYouHeadingCountsQuestionsInOtherFrozenSections() {
        var reviewing = session("reviewing")
        reviewing.apply("PermissionRequest", permission, at: at(1))
        var working = session("working")
        let frozen = FrozenOrder(Metrics.groups([reviewing, working]))
        working.apply("PreToolUse", ask("ask", ["Select the cache?", "Select the database?"]), at: at(2))
        let live = [working, reviewing]

        let groups = Metrics.groups(live, frozen: frozen)
        #expect(groups.map(\.title) == ["Needs you", "Your turn"])
        #expect(groups.map { $0.sessions.map(\.id) } == [["reviewing"], ["working"]])
        let control = Metrics.questionControl(in: groups, live: live)
        #expect(control?.sectionID == "Needs you")
        #expect(control?.count == 2)
        let matches = SessionMatch.find("is:question ", live: live, history: [])
        #expect(matches.map(\.target) == [.jump("working")])
        #expect(matches.first?.openQuestions?.count == 2)
    }

    @Test func aQuestionCanUseTheFirstFrozenHeadingUntilTheListResorts() {
        var working = session("working")
        working.apply("UserPromptSubmit", ["prompt": "Start."], at: at(1))
        let frozen = FrozenOrder(Metrics.groups([working]))
        let before = Metrics.contentHeight([working], [], historyOpen: false, frozen: frozen)
        #expect(Metrics.questionControl(in: Metrics.groups([working]), live: [working]) == nil)

        working.apply("PreToolUse", ask("ask", ["Which cache?"]), at: at(2))
        let held = Metrics.groups([working], frozen: frozen)
        let control = Metrics.questionControl(in: held, live: [working])
        #expect(held.map(\.title) == ["Working"])
        #expect(control?.sectionID == "Working")
        #expect(control?.count == 1)
        #expect(Metrics.contentHeight([working], [], historyOpen: false, frozen: frozen) == before)
        #expect(Metrics.questionControl(in: Metrics.groups([working]), live: [working])?.sectionID == "Needs you")
    }
}
