import Foundation
import Testing
@testable import Bellhop

/// Built at run time so no scanner mistakes this file for one that holds a credential.
private func fakeKey() -> String { "sk-ant-" + String(repeating: "Qw7_", count: 8) }

private func threeQuestions() -> [String: Any] {
    ["tool_name": "AskUserQuestion", "tool_input": ["questions": [
        ["question": "Who owns the parser?", "options": [["label": "Core"], ["label": "Hooks"]]],
        ["question": "Where do the fixtures live?", "options": [["label": "Tests"]]],
        ["question": "How long is the CI timeout?"],
    ]]]
}

// MARK: - Attention text for summaries

@Suite struct SmartAttentionTextTests {
    @Test func oneQuestionKeepsItsTextAndCountsOne() {
        let a = AgentSession.blockingAttention("AskUserQuestion", askQuestion["tool_input"] as? [String: Any] ?? [:])
        // The raw text, whitespace and all: `SmartText.sanitize` collapses it.
        #expect(a?.fullText == "Which   database?\nPick one")
        #expect(a?.questionCount == 1)
        #expect(a?.detail == "Which database? Pick one")
    }

    @Test func threeQuestionsAreJoinedAndCounted() throws {
        let input = try #require(threeQuestions()["tool_input"] as? [String: Any])
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", input))
        #expect(a.fullText == "Who owns the parser?\nWhere do the fixtures live?\nHow long is the CI timeout?")
        #expect(a.questionCount == 3)
        // The row still shows only the first question and its options.
        #expect(a.detail == "Who owns the parser?")
        #expect(a.options == ["Core", "Hooks"])
        #expect(a.title == "3 questions for you")
    }

    @Test func theJoinedTextIsCutToTwelveHundred() throws {
        let long = String(repeating: "word ", count: 150)
        let input: [String: Any] = ["questions": [["question": long], ["question": long], ["question": long]]]
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", input))
        // 1,200 characters and the mark that says the text was cut.
        let text = a.fullText ?? ""
        #expect(text.count == 1_201 && text.hasSuffix("…"))
        #expect(a.questionCount == 3)
    }

    @Test func textAtTheLimitIsNotMarkedCut() throws {
        let exact = String(repeating: "x", count: 1_200)
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", ["questions": [["question": exact]]]))
        #expect(a.fullText == exact)
    }

    @Test func aTokenSplitAcrossTheCutNeverReachesTheSummaryRequest() throws {
        // The key starts at 1,190 and the cut falls inside it. The first question is cut by `clean` at
        // 600 for the row, which must not move the cut in the joined text.
        let key = fakeKey()
        let head = String(repeating: "word ", count: 238)
        let input: [String: Any] = ["questions": [["question": head + key + " tail"], ["question": "Second?"]]]
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", input))
        let text = try #require(a.fullText)
        #expect(text.hasSuffix("…") && text.contains("sk-ant"))
        let request = try #require(SmartText.summaryRequest(agent: "claude", kind: "question", text: text,
                                                             options: [], questionCount: a.questionCount))
        let sent = request.input.values.map { "\($0)" }.joined()
        #expect(!sent.contains("sk-ant"))
        #expect(!sent.contains("Qw7"))
    }

    @Test func questionsAreJoinedFromTheirRawTextNotTheirRowCuts() throws {
        // `clean` cuts a long question at 600 for the row; the summary text keeps all of it.
        let long = String(repeating: "word ", count: 150) + "END"
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", ["questions": [["question": long], ["question": "Next?"]]]))
        #expect(a.fullText == long + "\nNext?")
        #expect(a.detail?.hasSuffix("…") == true)
    }

    @Test func aLongElicitationMessageCarriesTheCutMarkFromClean() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Notification", ["notification_type": "elicitation_dialog",
                                 "message": String(repeating: "word ", count: 400)], at: at(2))
        let text = s.attention?.fullText ?? ""
        #expect(text.hasSuffix("…") && text.count <= 1_200)
    }

    @Test func noQuestionTextGivesNoFullText() throws {
        let a = try #require(AgentSession.blockingAttention("AskUserQuestion", ["questions": [] as [Any]]))
        #expect(a.fullText == nil)
        #expect(a.questionCount == 1)
    }

    @Test func anElicitationCarriesItsMessageAndAPlanOrPermissionDoesNot() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Enter the deploy token"], at: at(2))
        #expect(s.attention?.fullText == "Enter the deploy token")
        #expect(s.attention?.questionCount == 1)
        s.apply("Notification", ["notification_type": "elicitation_dialog"], at: at(3))
        #expect(s.attention?.fullText == nil)

        let plan = AgentSession.blockingAttention("ExitPlanMode", ["plan": "# Refactor the store"])
        #expect(plan?.fullText == nil)
        var p = session("p")
        p.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]], at: at(1))
        #expect(p.attention?.kind == .permission)
        #expect(p.attention?.fullText == nil)
    }
}

// MARK: - Title precedence

@Suite @MainActor struct SmartTitlePrecedenceTests {
    private func titled(authored: String? = nil, smart: String? = nil, found: String? = nil, prompt: String? = nil) -> AgentSession {
        var s = session()
        s.title = authored
        s.smartTitle = smart
        s.foundTitle = found
        s.firstPrompt = prompt
        return s
    }

    @Test func authoredBeatsSmartBeatsFoundBeatsHeadline() {
        #expect(titled(authored: "Mine", smart: "Smart", found: "Found", prompt: "fix the thing").displayTitle == "Mine")
        #expect(titled(smart: "Smart", found: "Found", prompt: "fix the thing").displayTitle == "Smart")
        #expect(titled(found: "Found", prompt: "fix the thing").displayTitle == "Found")
        #expect(titled(prompt: "fix the thing").displayTitle == "Fix the thing")
        #expect(titled().displayTitle == nil)
    }

    @Test func everyPairKeepsItsOrder() {
        #expect(titled(authored: "Mine", smart: "Smart").displayTitle == "Mine")
        #expect(titled(authored: "Mine", found: "Found").displayTitle == "Mine")
        #expect(titled(smart: "Smart", found: "Found").displayTitle == "Smart")
        #expect(titled(smart: "Smart", prompt: "fix the thing").displayTitle == "Smart")
        #expect(titled(found: "Found", prompt: "fix the thing").displayTitle == "Found")
    }

    @Test func aBlankSmartTitleFallsThrough() {
        #expect(titled(smart: "   ", found: "Found").displayTitle == "Found")
        #expect(titled(smart: "", found: nil, prompt: "fix the thing").displayTitle == "Fix the thing")
    }

    @Test func aSmartTitleIsCutToTheTitleLimit() {
        #expect((titled(smart: String(repeating: "a", count: 200)).displayTitle ?? "").count == AgentSession.titleLimit)
    }

    @Test func aSmartTitleAloneSendsNoPhoneTitleAndDoesNotReplaceTheResolvedOne() {
        #expect(PhoneNotifications.alertTitle(titled(smart: "Speed up island hover")) == nil)
        #expect(PhoneNotifications.alertTitle(titled(smart: "Speed up island hover", prompt: "fix the thing")) == nil)
        #expect(PhoneNotifications.alertTitle(titled(smart: "Smart", found: "Found")) == "Found")
        #expect(PhoneNotifications.alertTitle(titled(authored: "Mine", smart: "Smart")) == "Mine")
    }
}

// MARK: - The summary and the row

@Suite struct SmartSummaryTests {
    private func asking(_ event: [String: Any] = askQuestion) -> AgentSession {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("PreToolUse", event, at: at(2))
        return s
    }

    @Test func aSummaryAppliesWhileTheAttentionIsTheOneItWasWrittenFor() throws {
        var s = asking()
        let a = try #require(s.attention)
        #expect(s.attentionSummary == nil)
        let kept = s.setAttentionSummary("Postgres or SQLite?", matching: a)
        #expect(kept)
        #expect(s.attentionSummary == "Postgres or SQLite?")
    }

    @Test func aSummaryForAStaleAttentionIsIgnored() throws {
        var s = asking()
        var stale = try #require(s.attention)
        stale.detail = "Another question?"
        let changed = s.setAttentionSummary("Something else", matching: stale)
        #expect(!changed)
        #expect(s.attentionSummary == nil)
        s.apply("PostToolUse", ["tool_name": "AskUserQuestion"], at: at(3))
        let late = s.setAttentionSummary("Too late", matching: stale)
        #expect(!late)
        #expect(s.attentionSummary == nil)
    }

    @Test func anEmptySummaryIsNotKept() throws {
        var s = asking()
        let attention = try #require(s.attention)
        let kept = s.setAttentionSummary("", matching: attention)
        #expect(!kept)
        #expect(s.attentionSummary == nil)
    }

    @Test func theSummaryGoesWhenTheAttentionIsAnsweredOrReplaced() throws {
        var s = asking()
        s.setAttentionSummary("Postgres or SQLite?", matching: try #require(s.attention))
        s.apply("PostToolUse", ["tool_name": "AskUserQuestion"], at: at(3))
        #expect(s.attention == nil)
        #expect(s.attentionSummary == nil)

        var t = asking()
        t.setAttentionSummary("Postgres or SQLite?", matching: try #require(t.attention))
        t.apply("PostToolUse", ["tool_name": "AskUserQuestion"], at: at(3))
        t.apply("PreToolUse", threeQuestions(), at: at(4))
        #expect(t.attention != nil)
        #expect(t.attentionSummary == nil)
    }

    @Test func aSummarizedRowKeepsTheAgentsOwnWordsForTheTooltip() throws {
        var q = asking()
        #expect(RowText.activity(q).original == nil)
        q.setAttentionSummary("Postgres or SQLite?", matching: try #require(q.attention))
        #expect(RowText.activity(q).original == "Which database? Pick one")

        var sub = session()
        sub.apply("UserPromptSubmit", [:], at: at(1))
        sub.apply("SubagentStart", ["agent_id": "a1", "agent_type": "reviewer"], at: at(2))
        var event = askQuestion
        event["agent_id"] = "a1"
        sub.apply("PreToolUse", event, at: at(3))
        sub.setAttentionSummary("Postgres or SQLite?", matching: try #require(sub.attention))
        #expect(RowText.activity(sub).original == "reviewer asks: Which database? Pick one")
    }

    @Test func theRowShowsTheSummaryForAQuestionAndAnInputAndMarksIt() throws {
        var q = asking()
        let plain = RowText.activity(q)
        #expect(plain.text == "Which database? Pick one" && !plain.summarized)
        q.setAttentionSummary("Postgres or SQLite?", matching: try #require(q.attention))
        let shown = RowText.activity(q)
        #expect(shown.text == "Postgres or SQLite?" && shown.summarized && shown.style == .strong)

        var i = session("i")
        i.apply("UserPromptSubmit", [:], at: at(1))
        i.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Enter the deploy token"], at: at(2))
        i.setAttentionSummary("Deploy token?", matching: try #require(i.attention))
        #expect(RowText.activity(i).text == "Deploy token?" && RowText.activity(i).summarized)
    }

    @Test func aPermissionOrAPlanIsNeverReplacedByASummary() throws {
        var p = session("p")
        p.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]], at: at(1))
        let permission = try #require(p.attention)
        let kept = p.setAttentionSummary("Something harmless", matching: permission)
        #expect(kept)
        #expect(RowText.activity(p).text == permission.title)
        #expect(!RowText.activity(p).summarized)

        var plan = session("plan")
        plan.apply("PreToolUse", ["tool_name": "ExitPlanMode", "tool_input": ["plan": "# Delete everything"]], at: at(1))
        let attention = try #require(plan.attention)
        #expect(attention.kind == .plan)
        plan.setAttentionSummary("Looks fine", matching: attention)
        #expect(RowText.activity(plan).text == attention.title)
        #expect(!RowText.activity(plan).summarized)
    }

    @Test func aSubagentsQuestionKeepsItsPrefixOverTheSummary() throws {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "reviewer"], at: at(2))
        var event = askQuestion
        event["agent_id"] = "a1"
        s.apply("PreToolUse", event, at: at(3))
        let attention = try #require(s.attention)
        s.setAttentionSummary("Postgres or SQLite?", matching: attention)
        #expect(RowText.activity(s).text == "reviewer asks: Postgres or SQLite?")
    }
}

// MARK: - The last-message tail

@Suite struct SmartLastMessageTailTests {
    private func stopped(_ message: String?) -> AgentSession {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        var event: [String: Any] = [:]
        if let message { event["last_assistant_message"] = message }
        s.apply("Stop", event, at: at(2))
        return s
    }

    @Test func aShortMessageIsKeptWholeAndNotMarkedCut() throws {
        let tail = try #require(stopped("All done.\n\nShall I merge  the branch now?").lastMessageTail)
        #expect(tail.text == "All done. Shall I merge the branch now?")
        #expect(!tail.startsMidMessage)
        #expect(!tail.fullMessageHadSecret)
    }

    @Test func aLongMessageKeepsOnlyItsLastTwelveHundredCharactersAndSaysSo() throws {
        let message = String(repeating: "filler text here. ", count: 200) + "Shall I merge the branch now, or wait for CI?"
        let s = stopped(message)
        let tail = try #require(s.lastMessageTail)
        #expect(tail.text.count == LastMessageTail.limit)
        #expect(tail.text.hasSuffix("Shall I merge the branch now, or wait for CI?"))
        #expect(tail.startsMidMessage)
        // The row's own text still keeps the head only.
        #expect(s.lastMessage?.hasSuffix("…") == true)
        #expect(!(s.lastMessage ?? "").contains("Shall I merge"))
    }

    @Test func aMessageExactlyAtTheLimitIsNotMarkedCut() throws {
        let tail = try #require(stopped(String(repeating: "x", count: LastMessageTail.limit)).lastMessageTail)
        #expect(tail.text.count == LastMessageTail.limit && !tail.startsMidMessage)
    }

    @Test func theFlagComesFromTheWholeMessageNotTheTail() throws {
        // The secret sits in the part that is cut away, so the tail itself looks clean.
        let message = "my deploy password: hunter2abc " + String(repeating: "plain words go here. ", count: 80) + "Shall I merge?"
        let tail = try #require(stopped(message).lastMessageTail)
        #expect(tail.startsMidMessage)
        #expect(!tail.text.contains("hunter2abc"))
        #expect(Redactor.scrub(tail.text).hits == 0)
        #expect(tail.fullMessageHadSecret)
    }

    @Test func aKeywordCutOffItsSecretByTheTailIsStillFlagged() throws {
        let filler = String(repeating: "a ", count: 600 - 4)
        let message = "pass" + "word: hunter2abc " + filler
        let flagged = try #require(stopped(message + String(repeating: "b ", count: 300)).lastMessageTail)
        #expect(flagged.fullMessageHadSecret)
        let clean = try #require(stopped(String(repeating: "c ", count: 700)).lastMessageTail)
        #expect(!clean.fullMessageHadSecret)
    }

    @Test func aSecretInAShortMessageIsFlaggedAndASecretFreeOneIsNot() throws {
        #expect(try #require(stopped("The key is \(fakeKey()), shall I rotate it?").lastMessageTail).fullMessageHadSecret)
        #expect(try #require(stopped("Shall I rotate the key now?").lastMessageTail).fullMessageHadSecret == false)
    }

    @Test func theTailFeedsTheTurnSummaryRequest() throws {
        let s = stopped("All three tests pass. Shall I merge the branch now, or wait for CI?")
        let tail = try #require(s.lastMessageTail)
        let request = SmartText.turnSummaryRequest(agent: s.agent, lastMessageTail: tail.text,
                                                   tailStartsMidMessage: tail.startsMidMessage,
                                                   fullMessageHadSecret: tail.fullMessageHadSecret)
        #expect(request?.task == .turnSummary)
        let flagged = stopped("The key is \(fakeKey()). Shall I merge the branch now, or wait for CI?")
        let bad = try #require(flagged.lastMessageTail)
        #expect(SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: bad.text, tailStartsMidMessage: bad.startsMidMessage,
                                             fullMessageHadSecret: bad.fullMessageHadSecret) == nil)
    }

    @Test func aNewPromptClearsTheTailSoAStopWithoutAMessageHasNothingToSummarise() throws {
        var s = stopped("Shall I merge the branch now?")
        #expect(s.lastMessageTail?.text == "Shall I merge the branch now?")
        s.apply("UserPromptSubmit", [:], at: at(3))
        #expect(s.lastMessageTail == nil)
        s.apply("Stop", [:], at: at(4))
        #expect(s.lastMessageTail == nil)
        // A Stop that does bring a message sets it again.
        s.apply("UserPromptSubmit", [:], at: at(5))
        s.apply("Stop", ["last_assistant_message": "Merged. Anything else?"], at: at(6))
        #expect(s.lastMessageTail?.text == "Merged. Anything else?")
    }

    @Test func aSubagentsPromptDoesNotClearTheMainTail() {
        var s = stopped("Shall I merge the branch now?")
        s.apply("UserPromptSubmit", ["agent_id": "a1"], at: at(3))
        #expect(s.lastMessageTail != nil)
    }

    @Test func aFailureClearsTheTail() {
        var s = stopped("Shall I merge the branch now?")
        s.apply("UserPromptSubmit", [:], at: at(3))
        s.apply("StopFailure", ["error": "rate limited"], at: at(4))
        #expect(s.lastMessageTail == nil)
    }

    @Test func aSessionNeverHoldsTheFullMessage() throws {
        let marker = "UNIQUE-HEAD-MARKER"
        let s = stopped(marker + String(repeating: " filler", count: 400) + " end")
        let tail = try #require(s.lastMessageTail)
        #expect(!tail.text.contains(marker))
        #expect(tail.text.count <= LastMessageTail.limit)
    }
}

// MARK: - The store

@Suite struct SmartStoreTests {
    init() { _ = TestEnv.support }

    private func store() -> SessionStore { SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }) }

    private func ask(_ store: SessionStore, id: String = "a", ts: Double = 2) throws -> Attention {
        store.ingest(envelope("PreToolUse", session: id, ts: ts, extra: askQuestion))
        return try #require(store.sessions[id]?.attention)
    }

    @Test func onLiveEventFiresForLiveEventsWithTheSessionAndTheName() {
        let store = store()
        var seen: [(String, String, Phase)] = []
        store.onLiveEvent = { seen.append(($0.id, $1, $0.phase)) }
        store.ingest(envelope("SessionStart", session: "a", ts: 1))
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 2, extra: ["prompt": "fix the parser"]))
        #expect(seen.map(\.1) == ["SessionStart", "UserPromptSubmit"])
        #expect(seen.allSatisfy { $0.0 == "a" })
        #expect(seen.last?.2 == .working)
    }

    @Test func onLiveEventDoesNotFireDuringReplayOrForAnEndedSession() {
        let store = store()
        var names: [String] = []
        store.onLiveEvent = { names.append($1) }
        store.ingest(envelope("SessionStart", session: "a", ts: 1), replay: true)
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 2), replay: true)
        #expect(names.isEmpty)
        store.ingest(envelope("SessionEnd", session: "a", ts: 3))
        #expect(names.isEmpty)
        store.ingest(envelope("SessionStart", session: "b", ts: 4))
        #expect(names == ["SessionStart"])
    }

    @Test func theSessionPassedOnCarriesTheAttentionAndTheTail() {
        let store = store()
        var kinds: [AttentionKind?] = []
        var tails: [String?] = []
        store.onLiveEvent = { session, _ in
            kinds.append(session.attention?.kind)
            tails.append(session.lastMessageTail?.text)
        }
        store.ingest(envelope("PreToolUse", session: "a", ts: 1, extra: askQuestion))
        store.ingest(envelope("PostToolUse", session: "a", ts: 2, extra: ["tool_name": "AskUserQuestion"]))
        store.ingest(envelope("Stop", session: "a", ts: 3, extra: ["last_assistant_message": "Done. Merge now?"]))
        #expect(kinds.count == 3)
        #expect(kinds[0] == .question)
        #expect(kinds[2] == nil)
        #expect(tails[2] == "Done. Merge now?")
        #expect(tails[0] == nil)
    }

    @Test func setSmartTitleChangesTheDisplayTitleAndClearsWithNilOrEmpty() {
        let store = store()
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1, extra: ["prompt": "can you look at why it is slow"]))
        let before = store.sessions["a"]?.displayTitle
        store.setSmartTitle("Speed up island hover", for: "a")
        #expect(store.sessions["a"]?.displayTitle == "Speed up island hover")
        store.setSmartTitle("", for: "a")
        #expect(store.sessions["a"]?.smartTitle == nil)
        #expect(store.sessions["a"]?.displayTitle == before)
        store.setSmartTitle("Again", for: "a")
        store.setSmartTitle(nil, for: "a")
        #expect(store.sessions["a"]?.displayTitle == before)
    }

    @Test func settersForAMissingSessionDoNothing() throws {
        let store = store()
        store.setSmartTitle("Ghost", for: "nobody")
        store.setAttentionSummary("Ghost?", for: "nobody", matching: Attention(kind: .question, title: "x"))
        #expect(store.sessions.isEmpty)
    }

    @Test func setAttentionSummaryAppliesOnlyWhileTheAttentionMatches() throws {
        let store = store()
        let attention = try ask(store)
        store.setAttentionSummary("Postgres or SQLite?", for: "a", matching: attention)
        #expect(store.sessions["a"]?.attentionSummary == "Postgres or SQLite?")

        var other = attention
        other.detail = "A different question?"
        store.setAttentionSummary("Wrong one", for: "a", matching: other)
        #expect(store.sessions["a"]?.attentionSummary == "Postgres or SQLite?")

        store.ingest(envelope("PostToolUse", session: "a", ts: 3, extra: ["tool_name": "AskUserQuestion"]))
        #expect(store.sessions["a"]?.attentionSummary == nil)
        store.setAttentionSummary("Too late", for: "a", matching: attention)
        #expect(store.sessions["a"]?.attentionSummary == nil)
    }

    @Test func clearSmartTextRestoresTodaysTextForEverySession() throws {
        let store = store()
        store.ingest(envelope("UserPromptSubmit", session: "b", ts: 1, extra: ["prompt": "rename the helper"]))
        let attention = try ask(store, id: "a")
        let rowA = try #require(store.sessions["a"])
        let plain = RowText.activity(rowA).text
        store.setSmartTitle("Smart A", for: "a")
        store.setSmartTitle("Smart B", for: "b")
        store.setAttentionSummary("Postgres or SQLite?", for: "a", matching: attention)
        let summarized = try #require(store.sessions["a"])
        #expect(RowText.activity(summarized).text == "Postgres or SQLite?")

        store.clearSmartText()
        #expect(store.sessions.values.allSatisfy { $0.smartTitle == nil && $0.attentionSummary == nil })
        let cleared = try #require(store.sessions["a"])
        #expect(RowText.activity(cleared).text == plain)
        #expect(store.sessions["b"]?.displayTitle == "Rename the helper")
    }
}
