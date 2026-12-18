import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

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
    private func titled(authored: String? = nil, smart: String? = nil, found: String? = nil, generated: String? = nil,
                        prompt: String? = nil) -> AgentSession {
        var s = session()
        s.title = authored
        s.smartTitle = smart
        s.foundTitle = found
        s.generatedTitle = generated
        s.firstPrompt = prompt
        return s
    }

    @Test func authoredBeatsFoundBeatsSmartBeatsGeneratedBeatsHeadline() {
        #expect(titled(authored: "Mine", smart: "Smart", found: "Found", generated: "Generated", prompt: "fix the thing").displayTitle == "Mine")
        #expect(titled(smart: "Smart", found: "Found", generated: "Generated", prompt: "fix the thing").displayTitle == "Found")
        #expect(titled(smart: "Smart", generated: "Generated", prompt: "fix the thing").displayTitle == "Smart")
        #expect(titled(generated: "Generated", prompt: "fix the thing").displayTitle == "Generated")
        #expect(titled(prompt: "fix the thing").displayTitle == "Fix the thing")
        #expect(titled().displayTitle == nil)
    }

    @Test func everyPairKeepsItsOrder() {
        #expect(titled(authored: "Mine", smart: "Smart").displayTitle == "Mine")
        #expect(titled(authored: "Mine", found: "Found").displayTitle == "Mine")
        #expect(titled(authored: "Mine", generated: "Generated").displayTitle == "Mine")
        #expect(titled(smart: "Smart", found: "Found").displayTitle == "Found")
        #expect(titled(found: "Found", generated: "Generated").displayTitle == "Found")
        #expect(titled(smart: "Smart", generated: "Generated").displayTitle == "Smart")
        #expect(titled(smart: "Smart", prompt: "fix the thing").displayTitle == "Smart")
        #expect(titled(found: "Found", prompt: "fix the thing").displayTitle == "Found")
        #expect(titled(generated: "Generated", prompt: "fix the thing").displayTitle == "Generated")
    }

    @Test func aBlankTitleFallsThrough() {
        #expect(titled(smart: "   ", found: "Found").displayTitle == "Found")
        #expect(titled(smart: "", found: nil, prompt: "fix the thing").displayTitle == "Fix the thing")
        #expect(titled(smart: " ", generated: "Generated").displayTitle == "Generated")
        #expect(titled(generated: "  ", prompt: "fix the thing").displayTitle == "Fix the thing")
    }

    @Test func aSmartTitleIsCutToTheTitleLimit() {
        #expect((titled(smart: String(repeating: "a", count: 200)).displayTitle ?? "").count == AgentSession.titleLimit)
        #expect((titled(generated: String(repeating: "a", count: 200)).displayTitle ?? "").count == AgentSession.titleLimit)
    }

    @Test func aSmartOrGeneratedTitleAloneSendsNoPhoneTitleAndDoesNotReplaceTheResolvedOne() {
        #expect(PhoneNotifications.alertTitle(titled(smart: "Speed up island hover")) == nil)
        #expect(PhoneNotifications.alertTitle(titled(smart: "Speed up island hover", prompt: "fix the thing")) == nil)
        #expect(PhoneNotifications.alertTitle(titled(generated: "Fix the thing", prompt: "fix the thing")) == nil)
        #expect(PhoneNotifications.alertTitle(titled(smart: "Smart", found: "Found", generated: "Generated")) == "Found")
        #expect(PhoneNotifications.alertTitle(titled(authored: "Mine", smart: "Smart", generated: "Generated")) == "Mine")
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

/// Code text of exactly `count` characters, line by line, ending with a line break (an empty count gives none).
private func codeFill(_ count: Int) -> String {
    let rest = count % 10
    return String(repeating: "let a = 1\n", count: count / 10) + (rest > 0 ? String(repeating: "x", count: rest - 1) + "\n" : "")
}

/// The first 1,500 characters of a long message: `opening`, code, then `closing`.
private func head1500(_ opening: String, closing: String = "") -> String {
    opening + codeFill(1_500 - opening.count - closing.count) + closing
}

/// The last 2,500 characters of a long message: `start` (whose first line is a piece of a line), code, then `end`.
private func tail2500(start: String, end: String) -> String {
    start + codeFill(2_500 - start.count - end.count) + end
}

/// A message as the hook leaves it when it was over 4,000 characters.
private func hookJoined(_ head: String, _ tail: String) -> String { head + " … " + tail }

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

    @Test func theHooksVerdictOnTheWholeMessageSkipsTheRequest() throws {
        let message = "All three tests pass. Shall I merge the branch now, or wait for CI?"
        func request(_ flag: Bool?) throws -> SmartRequest? {
            var s = session()
            s.apply("UserPromptSubmit", [:], at: at(1))
            var event: [String: Any] = ["last_assistant_message": message]
            if let flag { event[HookDialect.hadSecretKey] = flag }
            s.apply("Stop", event, at: at(2))
            let tail = try #require(s.lastMessageTail)
            return SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: tail.text,
                                                tailStartsMidMessage: tail.startsMidMessage,
                                                fullMessageHadSecret: tail.fullMessageHadSecret)
        }
        #expect(try request(true) == nil)
        #expect(try request(nil)?.task == .turnSummary)
        #expect(try request(false)?.task == .turnSummary)
    }

    @Test(arguments: ["a JSON true", "the number 1", "the number 1.0", "the string true", "a JSON false"])
    func onlyAJSONTrueIsTheHooksVerdict(_ kind: String) throws {
        let value: Any = switch kind {
        case "a JSON true": true
        case "the number 1": 1
        case "the number 1.0": 1.0
        case "the string true": "true"
        default: false
        }
        let expected = kind == "a JSON true"
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Stop", ["last_assistant_message": "Shall I merge the branch now?", HookDialect.hadSecretKey: value], at: at(2))
        #expect(try #require(s.lastMessageTail).fullMessageHadSecret == expected, "\(kind)")
        // The same value after the wire decoder.
        let wire = try JSONSerialization.data(withJSONObject: [HookDialect.hadSecretKey: value])
        let decoded = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(AgentSession.isJSONTrue(decoded[HookDialect.hadSecretKey]) == expected, "\(kind)")
    }

    @Test func aSecretOnlyInTheMiddleTheHookDroppedSkipsTheRequest() throws {
        func wire(middle: String) -> [String: Any] {
            let words = "plain words go here. "
            let head = String((String(repeating: words, count: 100)).prefix(1_500))
            let tail = String((String(repeating: words, count: 200) + "Shall I merge?").suffix(2_500))
            let long = head + middle + String(repeating: "x", count: 200) + tail
            return HookDialect.claudeV1.event(from: ["session_id": "s1", "hook_event_name": "Stop",
                                                     "last_assistant_message": long]) ?? [:]
        }
        func tail(of event: [String: Any]) throws -> LastMessageTail {
            var s = session()
            s.apply("UserPromptSubmit", [:], at: at(1))
            s.apply("Stop", event, at: at(2))
            return try #require(s.lastMessageTail)
        }
        let leaky = wire(middle: " The key is \(fakeKey()) for now. ")
        let kept = try tail(of: leaky)
        // What the app received has no secret in it, so only the hook's verdict can say there was one.
        #expect(!SmartText.hasSecret(leaky["last_assistant_message"] as? String ?? ""))
        #expect(kept.fullMessageHadSecret)
        #expect(SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: kept.text,
                                             tailStartsMidMessage: kept.startsMidMessage,
                                             fullMessageHadSecret: kept.fullMessageHadSecret) == nil)
        let clean = try tail(of: wire(middle: " Plain middle words. "))
        #expect(!clean.fullMessageHadSecret)
        #expect(SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: clean.text,
                                             tailStartsMidMessage: clean.startsMidMessage,
                                             fullMessageHadSecret: clean.fullMessageHadSecret) != nil)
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

    // MARK: Code blocks

    @Test func aBalancedBlockIsRemovedAndTheProseAroundItStays() throws {
        let tail = try #require(stopped("Here is the fix:\n```swift\nlet x = 1\n```\nShall I merge it?").lastMessageTail)
        #expect(tail.text == "Here is the fix: Shall I merge it?")
        #expect(!tail.startsMidMessage)
    }

    @Test(arguments: [
        ("Before.\n~~~\nlet x = 1\n~~~\nAfter.", "Before. After."),
        ("Before.\n```\ncode\n`````\nAfter.", "Before. After."),
        ("Before.\n````\n```\nnested\n```\nstill code\n````\nAfter.", "Before. After."),
        ("Before.\n```\ncode\n```swift\nstill code\n```\nAfter.", "Before. After."),
        ("Before.\n```\ncode\n~~~\nstill code\n```\nAfter.", "Before. After."),
        ("Before.\n```swift title=\"a\"\ncode\n```\nAfter.", "Before. After."),
        ("Before.\n   ```\ncode\n   ```\nAfter.", "Before. After."),
        ("Before.\r\n```\r\ncode\r\n```\r\nAfter.", "Before. After."),
        ("Before.\n    ```\ncode\n    ```\nAfter.", "Before. After."),
        ("Before.\n\t```\ncode\n\t```\nAfter.", "Before. After."),
        ("Before.\n        ~~~sh\ncode\n```\n~~~\nAfter.", "Before. After."),
        ("1. Run it:\n     ```sh\n     make\n     ```\n2. Shall I merge?", "1. Run it: 2. Shall I merge?"),
        ("Before.\n    ```\ncode and no closer\nAfter?", "Before."),
        ("Before.\n``\nnot a fence\n``\nAfter.", "Before. `` not a fence `` After."),
        ("Before.\n    ``\nnot a fence\nAfter.", "Before. `` not a fence After."),
        ("Run `swift build` and then ask me, shall I merge?", "Run `swift build` and then ask me, shall I merge?"),
        ("```\nonly code\n```", ""),
    ])
    func aFenceNeedsItsShapeToOpenOrCloseABlock(message: String, expected: String) throws {
        #expect(try #require(stopped(message).lastMessageTail).text == expected)
    }

    @Test func aMessageWithAnOddFenceCountLosesEverythingInsideTheOpenBlock() throws {
        let tail = try #require(stopped("Here is the change.\n```swift\nlet x = 1\nShall I merge it?").lastMessageTail)
        #expect(tail.text == "Here is the change.")
        #expect(!tail.fullMessageHadSecret)
    }

    @Test func aSecretOnlyInsideAFencedBlockIsNotInTheTailAndSkipsTheRequest() throws {
        let message = "Here is the call:\n```sh\ncurl -H 'x-api-key: \(fakeKey())' https://api.example.com\n```\n"
            + "Shall I run it now, or wait for CI to finish first?"
        let tail = try #require(stopped(message).lastMessageTail)
        #expect(tail.text == "Here is the call: Shall I run it now, or wait for CI to finish first?")
        #expect(tail.fullMessageHadSecret)
        #expect(SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: tail.text,
                                             tailStartsMidMessage: tail.startsMidMessage,
                                             fullMessageHadSecret: tail.fullMessageHadSecret) == nil)
    }

    // MARK: A message the hook cut

    @Test func aCutMessageWhoseTailStartsInsideABlockKeepsTheHeadsProseAndDropsTheLeadingCode() throws {
        let head = head1500("I changed the parser.\n```swift\nlet x = 1\n```\nNow the second part:\n```swift\n")
        let tail = tail2500(start: "ode();\nlet more = 2\n", end: "```\nShall I merge it?")
        let message = hookJoined(head, tail)
        #expect(message.count == 4_003)
        let kept = try #require(stopped(message).lastMessageTail)
        #expect(kept.text == "I changed the parser. Now the second part: … Shall I merge it?")
        #expect(!kept.startsMidMessage)
    }

    @Test func theWordsTouchingTheJoinAreDroppedAndTheJoinStays() throws {
        let head = head1500("Intro line one.\n```\n", closing: "```\nThe migration is unfinis")
        let tail = tail2500(start: "hed work. Shall I merge?\n```\n", end: "```")
        let message = hookJoined(head, tail)
        #expect(message.count == 4_003)
        let kept = try #require(stopped(message).lastMessageTail)
        #expect(kept.text == "Intro line one. The migration is … work. Shall I merge?")
        #expect(!kept.startsMidMessage)
    }

    @Test func theTailsFirstPartialLineIsNeverAFence() throws {
        let head = head1500("Intro.\n```\n", closing: "```\nThe end is clo")
        let tail = tail2500(start: "``` and then prose that matters.\nShall I merge it?\n```\n", end: "```")
        let message = hookJoined(head, tail)
        #expect(message.count == 4_003)
        let kept = try #require(stopped(message).lastMessageTail)
        #expect(kept.text == "Intro. The end is … and then prose that matters. Shall I merge it?")
    }

    @Test func aFenceAtTheEndOfTheHeadWithNoCloserDropsOnlyTheHead() throws {
        let head = head1500("Intro prose.\n```\n")
        let tail = tail2500(start: "ode();\n", end: "```\nShall I merge it?")
        let kept = try #require(stopped(hookJoined(head, tail)).lastMessageTail)
        #expect(kept.text == "Intro prose. … Shall I merge it?")
    }

    @Test func aTailThatStartsInProseAndEndsInsideABlockWithAnInfoStringDropsTheCode() throws {
        let head = head1500("Intro line one.\n```\n", closing: "```\nThe migration is unfinis")
        // The only fence names a language, so it opens a block: the tail began in prose.
        let tail = tail2500(start: "hed work. Shall I merge?\n```swift\n", end: "")
        let message = hookJoined(head, tail)
        #expect(message.count == 4_003)
        let kept = try #require(stopped(message).lastMessageTail)
        #expect(kept.text == "Intro line one. The migration is … work. Shall I merge?")
        #expect(!kept.text.contains("let a"))
    }

    @Test func aTailWithSeveralBlocksTakesItsFirstFenceWithNoInfoStringAsTheCloser() throws {
        let head = head1500("Intro line one.\n```\n", closing: "```\nThe migration is unfinis")
        // Three fences, so an odd count: the first two are a block with a language and the third opens one
        // that is never closed. The block with a language is code, and so is what comes after the third fence.
        let tail = tail2500(start: "hed work.\n```swift\nlet first = 1\n```\nAfter the first block.\n```python\n", end: "")
        let kept = try #require(stopped(hookJoined(head, tail)).lastMessageTail)
        #expect(kept.text == "Intro line one. The migration is … After the first block.")
        #expect(!kept.text.contains("let first") && !kept.text.contains("let a"))
    }

    // MARK: A secret and the join

    @Test func aSecretCutInTwoByTheJoinLeavesNoPieceOfItInTheTail() throws {
        let key = fakeKey()
        let inHead = String(key.prefix(20)), inTail = String(key.dropFirst(20))
        #expect(SmartText.hasSecret(key))
        let head = head1500("Intro.\n```\n", closing: "```\nThe key is " + inHead)
        let tail = tail2500(start: inTail + " and that is all.\nShall I merge it?\n```\n", end: "```")
        let message = hookJoined(head, tail)
        #expect(message.count == 4_003 && message.contains(inHead + " … " + inTail))
        let kept = try #require(stopped(message).lastMessageTail)
        #expect(kept.text == "Intro. The key is … and that is all. Shall I merge it?")
        #expect(!kept.text.contains(inHead) && !kept.text.contains(inTail))
        #expect(!kept.text.contains("sk-") && !kept.text.contains("Qw7"))
    }

    @Test func aKeywordAtTheEndOfTheHeadAndItsValueAtTheStartOfTheTailAreBothDropped() throws {
        let keyword = "pass" + "word:", value = "hunter2abc"
        #expect(SmartText.hasSecret(keyword + " " + value))
        let head = head1500("Intro.\n```\n", closing: "```\nPlease note the " + keyword)
        let tail = tail2500(start: value + " is the value.\nShall I merge it?\n```\n", end: "```")
        let kept = try #require(stopped(hookJoined(head, tail)).lastMessageTail)
        #expect(kept.text == "Intro. Please note the … is the value. Shall I merge it?")
        #expect(!kept.text.contains(value) && !kept.text.lowercased().contains("pass" + "word"))
    }

    @Test(arguments: [true, false])
    func aSecretOnlyInTheKeptHeadOrOnlyInTheKeptTailStillSetsTheFlag(inHead: Bool) throws {
        let token = inHead ? fakeKey() : "AK" + "IA" + String(repeating: "7Q", count: 8)
        let headText = inHead ? "Intro. The key is \(token) for now.\n```\n" : "Intro prose.\n```\n"
        let tailText = inHead ? "hed work. Shall I merge?\n```\n" : "hed work. The key is \(token) for now.\nShall I merge?\n```\n"
        let head = head1500(headText, closing: "```\nThe migration is unfinis")
        let tail = tail2500(start: tailText, end: "```")
        #expect(SmartText.hasSecret(token))
        let kept = try #require(stopped(hookJoined(head, tail)).lastMessageTail)
        #expect(kept.fullMessageHadSecret)
        #expect(SmartText.turnSummaryRequest(agent: "claude", lastMessageTail: kept.text,
                                             tailStartsMidMessage: kept.startsMidMessage,
                                             fullMessageHadSecret: kept.fullMessageHadSecret) == nil)
        // The same message without the token is clean.
        let clean = hookJoined(head1500("Intro prose.\n```\n", closing: "```\nThe migration is unfinis"),
                               tail2500(start: "hed work. Shall I merge?\n```\n", end: "```"))
        #expect(try #require(stopped(clean).lastMessageTail).fullMessageHadSecret == false)
    }

    @Test func aLookAlikeJoinAtAnotherOffsetOrLengthIsPlainText() throws {
        func message(joinAt offset: Int) -> String {
            let opening = "Intro prose.\n```\n", ending = "```\nShall I merge it?"
            return opening + codeFill(offset - opening.count) + " … " + codeFill(4_003 - offset - 3 - ending.count) + ending
        }
        let real = message(joinAt: 1_500), lookAlike = message(joinAt: 1_499)
        #expect(real.count == 4_003 && lookAlike.count == 4_003)
        #expect(try #require(stopped(real).lastMessageTail).text == "Intro prose. … Shall I merge it?")
        // One block, closed at the end: the same message with its join anywhere else is one whole message.
        #expect(try #require(stopped(lookAlike).lastMessageTail).text == "Intro prose. Shall I merge it?")
        // And at another length the offset alone says nothing.
        #expect(try #require(stopped(real + "!").lastMessageTail).text == "Intro prose. Shall I merge it?!")
    }

    @Test func anEllipsisTypedInAnUncutMessageIsNotAJoin() throws {
        let before = String(repeating: "x", count: 1_495) + "alpha"
        let message = before + " … " + "omega" + String(repeating: "y", count: 195)
        #expect(message.count == 1_703)
        let tail = try #require(stopped(message).lastMessageTail)
        #expect(tail.text.contains("alpha … omega"))
        let short = try #require(stopped("Hold on … what is that?").lastMessageTail)
        #expect(short.text == "Hold on … what is that?" && !short.startsMidMessage)
    }

    @Test func aThreeThousandCharacterMessageIsOnlyFlattenedAndCutToItsEnd() throws {
        let words = String(String(repeating: "word ", count: 600).prefix(2_480)) + " … "
            + String(String(repeating: "term ", count: 110).prefix(517))
        #expect(words.count == 3_000)
        let flat = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let tail = try #require(stopped(words).lastMessageTail)
        #expect(tail.text == String(flat.suffix(LastMessageTail.limit)) && tail.startsMidMessage)
        #expect(tail.text.contains(" … "))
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
