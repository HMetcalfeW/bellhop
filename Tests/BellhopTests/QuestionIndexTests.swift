import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct QuestionIndexTests {
    init() { _ = TestEnv.support }

    private func ask(_ id: String, _ text: [String]) -> [String: Any] {
        ["tool_name": "AskUserQuestion", "tool_use_id": id,
         "tool_input": ["questions": text.map { ["question": $0] }]]
    }

    private let permission: [String: Any] = ["tool_name": "Bash", "tool_use_id": "permission"]

    private func store() -> SessionStore {
        SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    }

    @Test func aWorkerAndABatchShareOneIndexAndResolveIndependently() throws {
        let live = store()
        var workerAsk = ask("same-tool-id", ["Check the worker output?"])
        workerAsk["agent_id"] = "builder"
        let rootAsk = ask("same-tool-id", ["Which cache?", "Which database?"])
        live.ingest(agentEnvelope("PreToolUse", session: "worker-host", ts: 1, extra: workerAsk))
        live.ingest(agentEnvelope("PreToolUse", session: "main", ts: 2, extra: rootAsk))
        live.ingest(agentEnvelope("PermissionRequest", session: "main", ts: 3, extra: rootAsk))
        live.ingest(agentEnvelope("PermissionRequest", session: "main", ts: 4, extra: permission))

        let index = live.questionIndex
        #expect(index.count == 3)
        #expect(index.sessionCount == 2)
        #expect(index.entries.map(\.text) == ["Check the worker output?", "Which cache?", "Which database?"])
        #expect(index.entries.map(\.workerID) == ["builder", nil, nil])
        #expect(index.entries.map(\.id.position) == [0, 0, 1])
        #expect(index.entries.map(\.receiptOrder) == [1, 2, 2])
        #expect(live.sessions["main"]?.openQuestions?.count == 2)

        let removed = try #require(index.entries.last)
        #expect(live.session(forQuestion: removed.id)?.id == "main")
        live.ingest(agentEnvelope("PostToolUse", session: "main", ts: 5, extra: rootAsk))
        #expect(live.session(forQuestion: removed.id) == nil)
        #expect(live.questionIndex.entries == Array(index.entries.prefix(1)))
        #expect(live.sessions["main"]?.attention?.kind == .permission)
        live.ingest(agentEnvelope("SubagentStop", session: "worker-host", ts: 6, extra: ["agent_id": "builder"]))
        #expect(live.questionIndex.entries.isEmpty)
    }

    @Test func tiedTimestampsUseFirstReceiptAndReplaysKeepIdentity() {
        let live = store()
        let first = agentEnvelope("PreToolUse", session: "z-first", ts: 1, extra: ask("first", ["First?"]))
        let second = agentEnvelope("PreToolUse", session: "a-second", ts: 1, extra: ask("second", ["Second?"]))
        live.ingest(first)
        live.ingest(second)
        let entries = live.questionIndex.entries
        #expect(entries.map(\.sessionID) == ["z-first", "a-second"])
        #expect(entries.map(\.receiptOrder) == [1, 2])
        live.ingest(first, replay: true)
        live.ingest(second)
        #expect(live.questionIndex.entries == entries)
    }

    @Test func tiedCodexWorkerQuestionsUseReceiptOrderInTheIndexAndPreview() {
        let live = store()
        live.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: 0))
        var first = ask("first", ["First from the worker?", "Still first?"])
        first["agent_id"] = "z-worker"
        var second = ask("second", ["Second from the worker?"])
        second["agent_id"] = "a-worker"

        let firstEvent = agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: 1, extra: first)
        live.ingest(firstEvent)
        live.ingest(agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: 1, extra: second))
        live.ingest(firstEvent, replay: true)

        let entries = live.questionIndex.entries
        #expect(entries.map(\.workerID) == ["z-worker", "z-worker", "a-worker"])
        #expect(entries.map(\.receiptOrder) == [2, 2, 3])
        #expect(entries.map(\.text) == ["First from the worker?", "Still first?", "Second from the worker?"])
        #expect(live.sessions["root"]?.openQuestions?.count == 3)
        #expect(live.sessions["root"]?.openQuestions?.since == at(1))
        #expect(live.sessions["root"]?.openQuestions?.preview == entries.first?.text)

        live.ingest(agentEnvelope("PostToolUse", session: "root", agent: "codex", ts: 2, extra: first))
        #expect(live.questionIndex.entries == Array(entries.suffix(1)))
        #expect(live.sessions["root"]?.openQuestions?.preview == "Second from the worker?")
    }

    @Test func anEndedQuestionDoesNotRetargetToAReusedSessionAndToolID() throws {
        let live = store()
        let question = ask("reused", ["Use this fixture?"])
        live.ingest(agentEnvelope("PreToolUse", session: "reused", ts: 1, extra: question))
        let first = try #require(live.questionIndex.entries.first?.id)
        live.ingest(agentEnvelope("SessionEnd", session: "reused", ts: 3))
        live.ingest(agentEnvelope("SessionStart", session: "reused", ts: 4, extra: ["source": "resume"]))
        live.ingest(agentEnvelope("PreToolUse", session: "reused", ts: 2, extra: question))
        #expect(live.questionIndex.entries.isEmpty)
        live.ingest(agentEnvelope("PreToolUse", session: "reused", ts: 5, extra: question))
        let replacement = try #require(live.questionIndex.entries.first?.id)
        #expect(replacement.context != first.context)
        #expect(live.session(forQuestion: first) == nil)
        #expect(live.session(forQuestion: replacement)?.id == "reused")
    }

    @Test func aDelayedSessionStartKeepsTheIdentityOfAnOpenQuestion() throws {
        let live = store()
        let question = ask("question", ["Use this fixture?"])
        live.ingest(agentEnvelope("PreToolUse", session: "restored", ts: 2, extra: question))
        let entry = try #require(live.questionIndex.entries.first)

        live.ingest(agentEnvelope("SessionStart", session: "restored", ts: 1, extra: ["source": "resume"]))

        #expect(live.sessions["restored"]?.lastSessionStartAt == at(1))
        #expect(live.questionIndex.entries == [entry])
        #expect(live.session(forQuestion: entry.id)?.id == "restored")
    }

    @Test func questionWordingIsSanitizedBoundedAndNeverSplitOnNewlines() throws {
        let longText = String(repeating: "detail ", count: 100)
        var row = session()
        row.apply("PreToolUse", ask("words", ["Use\u{202e}  ~/.ssh/fixture?\nRecheck the settings?", longText]), at: at(1))
        let entries = QuestionIndex(sessions: [row]).entries
        #expect(entries.count == 2)
        #expect(entries.first?.text == "Use [path]? Recheck the settings?")
        #expect(entries.first?.isClipped == false)
        let clipped = try #require(entries.last)
        #expect(clipped.text?.count == 320)
        #expect(clipped.isClipped)
        #expect(row.attention?.fullText?.contains("\n") == true)
    }

    @Test func aSpaceAtTheClipBoundaryDoesNotHideTheTruncation() {
        let exact = String(repeating: "test ", count: 63) + "word?"
        var row = session()
        row.apply("PreToolUse", ask("words", [exact, exact + " followed by more wording?"]), at: at(1))
        let entries = QuestionIndex(sessions: [row]).entries
        #expect(entries.map(\.text) == [exact, exact])
        #expect(entries.map(\.isClipped) == [false, true])
        #expect(QuestionIndex.Wording(exact + " --password fixture-value") == nil)
    }

    @Test func aGenuineEllipsisKeepsTheWholeBatchWording() throws {
        let input = ask("words", ["Keep the old cache, or…", "Continue…\u{202e}", "Which cache?"])
        let event = try #require(HookDialect.claudeV1.event(from: input))
        var row = session()
        row.apply("PreToolUse", event, at: at(1))
        let entries = QuestionIndex(sessions: [row]).entries
        #expect(entries.map(\.text) == ["Keep the old cache, or…", "Continue…", "Which cache?"])
        #expect(entries.map(\.isClipped) == [false, false, false])
    }

    @Test func anEllipsisAtTheHookLimitIsWordingButTheHooksOwnMarkIsACut() throws {
        let start = "Choose the"
        let end = "target\u{202e}"
        let prefix = start + String(repeating: " ", count: 1_500 - start.count - end.count) + end
        let whole = String(prefix.dropLast()) + "…"
        let event = try #require(HookDialect.claudeV1.event(from: ask("words", [whole, prefix + "ing details?"])))
        var row = session()
        row.apply("PreToolUse", event, at: at(1))
        let entries = QuestionIndex(sessions: [row]).entries
        #expect(entries.map(\.text) == ["Choose the target…", "Choose the"])
        #expect(entries.map(\.isClipped) == [false, true])
    }

    @Test func aQuestionOneCharacterOverTheHookLimitIsNotMarkedWhole() throws {
        let question = String(repeating: "a", count: 1_500) + "…"
        let hook = try #require(HookDialect.claudeV1.eventWithQuestionEllipses(from: ask("words", [question])))
        #expect(hook.wholeEllipses == 0)
    }

    @Test(arguments: [("\u{0600}", ""), ("\u{0d4e}", "\u{0d4e}")])
    func hookEvidencePreservesWholeWordingWhenItsGraphemeMatchesACut(prepend: String, displayed: String) throws {
        let start = "Choose the"
        let end = "target" + prepend
        let prefix = start + String(repeating: " ", count: 1_500 - start.count - end.count) + end
        let whole = prefix + "…"
        #expect(whole.count == 1_500)

        let key = HookDialect.wholeQuestionEllipsesKey
        var payload = ask("words", [prefix + "\nmore wording?", whole])
        payload[key] = 1
        let hook = try #require(HookDialect.claudeV1.eventWithQuestionEllipses(from: payload))
        let toolInput = try #require(hook.event["tool_input"] as? [String: Any])
        let items = try #require(toolInput["questions"] as? [[String: Any]])
        #expect(items.compactMap { $0["question"] as? String } == [whole, whole])
        #expect(hook.wholeEllipses == 2)
        #expect(hook.event[key] == nil)

        var freshEnvelope = agentEnvelope("PreToolUse", session: "fresh", extra: hook.event)
        freshEnvelope[key] = hook.wholeEllipses
        let data = try JSONSerialization.data(withJSONObject: freshEnvelope)
        let received = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let live = store()
        live.ingest(received)
        #expect(live.questionIndex.entries.map(\.text) == ["Choose the", "Choose the target\(displayed)…"])
        #expect(live.questionIndex.entries.map(\.isClipped) == [true, false])

        var legacyEvent = hook.event
        legacyEvent[key] = 3
        let legacy = store()
        legacy.ingest(agentEnvelope("PreToolUse", session: "legacy", extra: legacyEvent), replay: true)
        #expect(legacy.questionIndex.entries.map(\.text) == ["Choose the", "Choose the"])
        #expect(legacy.questionIndex.entries.map(\.isClipped) == [true, true])

        let invalid = store()
        var invalidEnvelope = agentEnvelope("PreToolUse", session: "invalid", extra: legacyEvent)
        invalidEnvelope[key] = "2"
        invalid.ingest(invalidEnvelope)
        #expect(invalid.questionIndex.entries.map(\.text) == ["Choose the", "Choose the"])
        #expect(invalid.questionIndex.entries.map(\.isClipped) == [true, true])
    }

    @Test func aGenuineEllipsisStillGoesThroughSecretChecks() {
        #expect(QuestionIndex.Wording("Use --pass\u{202e}word fixture-value…") == nil)
    }

    @Test(arguments: [
        ("Use ./.npmrc…", "Use [path]…"),
        ("Use ./team/.npmrc…?", "Use [path]…?"),
        ("Use ./team/.npmrc… or cancel?", "Use [path]… or cancel?"),
    ])
    func anEllipsisAfterAProtectedPathStaysOutsideItsMask(raw: String, expected: String) {
        let wording = QuestionIndex.Wording(raw)
        #expect(wording?.text == expected)
        #expect(wording?.isClipped == false)
    }

    @Test func missingWordingKeepsTheGroupCountAndDoesNotUseSummaryText() {
        var row = session()
        let questions: [Any] = [["question": "Safe to display alone?"], "missing structured fields", ["header": "Fixture"]]
        row.apply("PreToolUse", ["tool_name": "AskUserQuestion", "tool_use_id": "missing",
                                 "tool_input": ["questions": questions]], at: at(1))
        row.apply("PreToolUse", ask("large", Array(repeating: "Oversized batch?", count: 9)), at: at(2))
        let index = QuestionIndex(sessions: [row])
        #expect(index.count == 12)
        #expect(index.entries.map(\.count) == [3, 9])
        #expect(index.entries.allSatisfy { $0.text == nil })
        #expect(row.openQuestions?.preview == "Question for you")
        #expect(row.attention?.fullText?.contains("Oversized batch?") == true)
    }

    @Test func permissionPlanAndGenericInputDoNotBecomeQuestions() {
        var row = session()
        row.apply("PermissionRequest", permission, at: at(1))
        row.apply("PreToolUse", ["tool_name": "ExitPlanMode", "tool_input": ["plan": "Plan?"]], at: at(2))
        row.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Enter the details?"], at: at(3))
        #expect(row.attention?.kind == .input)
        #expect(QuestionIndex(sessions: [row]).count == 0)
        #expect(row.openQuestions == nil)
    }

    @Test func multipleCodexWorkerQuestionsSurviveANewerSameWorkerPermissionAndExpire() throws {
        let live = store()
        func workerEvent(_ name: String, _ time: Double, _ tool: [String: Any]) {
            var fields = tool
            fields["agent_id"] = "worker"
            fields["turn_id"] = "worker-turn"
            live.ingest(agentEnvelope(name, session: "root", agent: "codex", ts: time, extra: fields))
        }
        live.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: 0))
        let first = ask("first", ["First from the worker?"])
        let second = ask("second", ["Second from the worker?"])
        workerEvent("PermissionRequest", 1, first)
        workerEvent("PermissionRequest", 2, second)
        workerEvent("PermissionRequest", 3, permission)
        let index = live.questionIndex
        #expect(index.entries.map(\.text) == ["First from the worker?", "Second from the worker?"])
        #expect(index.entries.map(\.workerID) == ["worker", "worker"])
        #expect(index.entries.allSatisfy { !$0.possiblyStale })
        #expect(index.entries.map(\.receiptOrder) == [2, 3])
        #expect(live.sessions["root"]?.attention?.kind == .permission)
        #expect(live.sessions["root"]?.openQuestions?.count == 2)

        workerEvent("SubagentStop", 0.5, [:])
        #expect(live.questionIndex.entries == index.entries)

        workerEvent("PostToolUse", 4, first)
        let remaining = try #require(index.entries.last)
        #expect(live.questionIndex.entries == [remaining])
        live.prune(now: at(4 + AgentSession.subagentExpiry + 1), alive: { _ in true }, descendants: { _ in [] })
        #expect(live.questionIndex.entries.isEmpty)
        #expect(live.session(forQuestion: remaining.id) == nil)
    }
}
