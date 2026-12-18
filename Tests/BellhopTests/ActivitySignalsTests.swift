import Foundation
import Testing
@testable import Bellhop

// MARK: - Plan steps

@Suite struct ActivityPlanTests {
    private func todo(_ content: String, _ form: String?, _ status: String) -> [String: Any] {
        var item: [String: Any] = ["content": content, "status": status]
        if let form { item["activeForm"] = form }
        return item
    }

    private func claude(_ todos: [[String: Any]], agentID: String? = nil, at time: Date = at(10)) -> PlanSnapshot? {
        PlanSnapshot(tool: "TodoWrite", input: ["todos": todos], agentID: agentID, at: time)
    }

    private func codex(_ steps: [(String, String)], agentID: String? = nil, at time: Date = at(10)) -> PlanSnapshot? {
        let plan = steps.map { ["step": $0.0, "status": $0.1] }
        return PlanSnapshot(tool: "update_plan", input: ["plan": plan], agentID: agentID, at: time)
    }

    @Test func claudeInProgressTodoReadsAsItsActiveForm() {
        let plan = claude([
            todo("Write tests", "Writing tests", "completed"),
            todo("Fix the parser", "Fixing the parser", "in_progress"),
            todo("Ship", "Shipping", "pending"),
        ])
        #expect(plan?.activeStep(since: nil)?.rowText == "Fixing the parser")
    }

    @Test func aTodoWithoutAnActiveFormReadsAsItsContent() {
        let plan = claude([todo("Fix the parser", nil, "in_progress")])
        #expect(plan?.activeStep(since: nil)?.rowText == "Fix the parser")
    }

    @Test func codexInProgressStepReadsAsItsText() {
        let plan = codex([("Read the config", "completed"), ("Patch the loader", "in_progress")])
        #expect(plan?.activeStep(since: nil)?.rowText == "Patch the loader")
    }

    @Test func aPlanWithNothingInProgressHasNoActiveStep() {
        #expect(claude([todo("A", "Doing A", "completed"), todo("B", "Doing B", "pending")])?.activeStep(since: nil) == nil)
    }

    @Test func eachTodoKeepsItsFullHookText() {
        let long = String(repeating: "word ", count: 290) + "end"   // 1,453 characters
        let plan = claude([todo(long, long, "in_progress")])
        #expect(plan?.steps.first?.content == long)
        #expect(plan?.steps.first?.activeForm == long)
    }

    @Test func aTodoPastTheHookLimitIsCutAtIt() {
        let plan = claude([todo(String(repeating: "x", count: 2_000), nil, "pending")])
        #expect(plan?.steps.first?.content.count == PlanStep.maxLength)
    }

    @Test func onlyTheFirstTwentyStepsAreKept() {
        let todos = (1...25).map { todo("Step \($0)", nil, "pending") }
        let plan = claude(todos)
        #expect(plan?.steps.count == PlanStep.maxSteps)
        #expect(plan?.steps.last?.content == "Step 20")
    }

    @Test func emptyStepsAreDropped() {
        let plan = claude([todo("   ", nil, "in_progress"), todo("Real", nil, "pending")])
        #expect(plan?.steps.map(\.content) == ["Real"])
    }

    @Test func aPlanFromTheCurrentTurnIsActive() {
        let plan = claude([todo("A", "Doing A", "in_progress")], at: at(10))
        #expect(plan?.activeStep(since: at(10))?.rowText == "Doing A")
        #expect(plan?.activeStep(since: at(5))?.rowText == "Doing A")
    }

    @Test func aPlanFromAnEarlierTurnIsNotActive() {
        let plan = claude([todo("A", "Doing A", "in_progress")], at: at(10))
        #expect(plan?.activeStep(since: at(11)) == nil)
    }

    @Test func aSubagentsPlanIsNotTheSessions() {
        #expect(claude([todo("A", "Doing A", "in_progress")], agentID: "agent-1") == nil)
        #expect(codex([("Patch", "in_progress")], agentID: "worker-1") == nil)
    }

    @Test func aBlankAgentIDIsTheMainThread() {
        #expect(claude([todo("A", "Doing A", "in_progress")], agentID: "") != nil)
    }

    @Test func otherToolsAndUnreadableInputsGiveNoPlan() {
        #expect(PlanSnapshot(tool: "Bash", input: ["todos": [todo("A", nil, "pending")]], agentID: nil, at: at(0)) == nil)
        #expect(PlanSnapshot(tool: "TodoWrite", input: [:], agentID: nil, at: at(0)) == nil)
        #expect(PlanSnapshot(tool: "TodoWrite", input: ["todos": "nope"], agentID: nil, at: at(0)) == nil)
        #expect(PlanSnapshot(tool: "update_plan", input: ["todos": [todo("A", nil, "pending")]], agentID: nil, at: at(0)) == nil)
    }
}

// MARK: - Tool ledger

@Suite struct ActivityToolTests {
    @Test func aToolRunsFromItsStartToItsFinish() {
        var ledger = ToolLedger()
        #expect(!ledger.isRunning)
        ledger.start(id: "a", label: "Reading", at: at(1))
        #expect(ledger.isRunning)
        ledger.finish(id: "a", at: at(2))
        #expect(!ledger.isRunning)
    }

    @Test func aFinishBeforeItsStartNeverOpensTheTool() {
        var ledger = ToolLedger()
        ledger.finish(id: "a", at: at(2))
        ledger.start(id: "a", label: "Reading", at: at(1))
        #expect(!ledger.isRunning)
    }

    @Test func aFinishBeforeItsStartDoesNotCloseAnotherTool() {
        var ledger = ToolLedger()
        ledger.start(id: "b", label: "Editing", at: at(1))
        ledger.finish(id: "a", at: at(2))
        #expect(ledger.isRunning)
        ledger.start(id: "a", label: "Reading", at: at(1))
        #expect(ledger.isRunning)
        ledger.finish(id: "b", at: at(3))
        #expect(!ledger.isRunning)
    }

    @Test func aStartedToolStaysOpenUntilItsOwnFinish() {
        var ledger = ToolLedger()
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.start(id: "b", label: "Editing", at: at(2))
        ledger.finish(id: "b", at: at(3))
        #expect(ledger.isRunning)
        ledger.finish(id: "a", at: at(4))
        #expect(!ledger.isRunning)
    }

    @Test func aStartRepeatedForTheSameIdOpensOneTool() {
        var ledger = ToolLedger()
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.finish(id: "a", at: at(2))
        #expect(!ledger.isRunning)
    }

    @Test func anEventWithoutAnIdOpensAToolTheNextFinishCloses() {
        var ledger = ToolLedger()
        ledger.start(id: nil, label: "Searching", at: at(1))
        #expect(ledger.isRunning)
        ledger.finish(id: nil, at: at(2))
        #expect(!ledger.isRunning)
    }

    @Test func aFinishWithoutAnIdAndNothingOpenChangesNothing() {
        var ledger = ToolLedger()
        ledger.finish(id: nil, at: at(1))
        ledger.start(id: "a", label: "Reading", at: at(2))
        #expect(ledger.isRunning)
    }

    @Test func aFinishWithoutAnIdLeavesAToolWithAnIdOpen() {
        var ledger = ToolLedger()
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.finish(id: nil, at: at(2))
        #expect(ledger.isRunning)
    }

    @Test func theNewestLabelByEventTimeIsKept() {
        var ledger = ToolLedger()
        ledger.start(id: "b", label: "Editing", at: at(5))
        ledger.start(id: "a", label: "Reading", at: at(3))   // overtaken: older than the label held
        #expect(ledger.latest == ToolLedger.Label(text: "Editing", at: at(5)))
    }

    @Test func theLabelOutlivesItsTool() {
        var ledger = ToolLedger()
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.finish(id: "a", at: at(2))
        #expect(ledger.latest?.text == "Reading")
    }

    @Test func aTemporaryFinishMemoryIsBounded() {
        var ledger = ToolLedger()
        for n in 0...ToolLedger.rememberedFinishes { ledger.finish(id: "early-\(n)", at: at(1)) }
        ledger.start(id: "early-0", label: "Reading", at: at(1))   // the oldest was forgotten
        #expect(ledger.isRunning)
        ledger.finish(id: "early-0", at: at(2))
        ledger.start(id: "early-\(ToolLedger.rememberedFinishes)", label: "Reading", at: at(1))   // the newest is not
        #expect(!ledger.isRunning)
    }

    @Test func clearingDropsEveryToolLabelAndMemory() {
        var ledger = ToolLedger()
        ledger.start(id: "a", label: "Reading", at: at(1))
        ledger.start(id: nil, label: "Searching", at: at(1))
        ledger.finish(id: "z", at: at(1))
        ledger.clear(at: at(2))
        #expect(!ledger.isRunning)
        #expect(ledger.latest == nil)
        ledger.start(id: "z", label: "Editing", at: at(3))   // the remembered finish is gone
        #expect(ledger.isRunning)
    }

    @Test func eventsFromBeforeTheClearAreIgnored() {
        var ledger = ToolLedger()
        ledger.clear(at: at(10))
        ledger.start(id: "a", label: "Reading", at: at(9))
        #expect(!ledger.isRunning)
        #expect(ledger.latest == nil)
        ledger.finish(id: "b", at: at(9))
        ledger.start(id: "b", label: "Editing", at: at(11))
        #expect(ledger.isRunning)
    }
}

// MARK: - Hold, newer-of and dim

@Suite struct ActivityHoldTests {
    private func choose(
        _ previous: ActivityHold?, _ text: String, rung: Int, now: TimeInterval, turn: Int = 1,
        toolRunning: Bool = false, lastEvent: TimeInterval = 0
    ) -> ActivityHold {
        ActivityHold.choose(
            previous: previous, candidate: .init(text: text, turn: turn), now: at(now),
            toolRunning: toolRunning, lastEventAt: at(lastEvent), rung: rung)
    }

    @Test(arguments: [0, 1, 2, 3, 4])
    func eachRungShowsItsTextAtOnceWhenNothingIsHeld(rung: Int) {
        let line = choose(nil, "text for \(rung)", rung: rung, now: 50)
        #expect(line.text == "text for \(rung)")
        #expect(line.rung == rung)
        #expect(line.changedAt == at(50))
        #expect(!line.dim)
    }

    @Test func aHeldRungKeepsItsTextForFifteenSeconds() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100)
        let early = choose(first, "Running tests", rung: 3, now: 114.9)
        #expect(early.text == "Fixing the parser")
        #expect(early.rung == 1)
        #expect(early.changedAt == at(100))
    }

    @Test func aHeldRungChangesOnceFifteenSecondsHavePassed() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100)
        let later = choose(first, "Running tests", rung: 3, now: 115)
        #expect(later.text == "Running tests")
        #expect(later.rung == 3)
        #expect(later.changedAt == at(115))
    }

    @Test func aHeldRungKeepsItsOwnTextWhenTheCandidateRepeats() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100)
        let again = choose(first, "Fixing the parser", rung: 1, now: 140)
        #expect(again.changedAt == at(100))
    }

    @Test func aNewTurnAppliesAtOnce() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100, turn: 1)
        let next = choose(first, "Reading the config", rung: 3, now: 101, turn: 2)
        #expect(next.text == "Reading the config")
        #expect(next.turn == 2)
        #expect(next.changedAt == at(101))
    }

    @Test func theHoldDoesNotCarryOverANewTurnEvenWithTheSameText() {
        let first = choose(nil, "Thinking", rung: 4, now: 100, turn: 1)
        let next = choose(first, "Thinking", rung: 4, now: 101, turn: 2)
        #expect(next.changedAt == at(101))
    }

    @Test func aPhaseChangeAppliesAtOnceWhenTheCallerDropsThePrevious() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100)
        #expect(first.text == "Fixing the parser")
        let afterPhaseChange = choose(nil, "Reading the config", rung: 3, now: 101)
        #expect(afterPhaseChange.text == "Reading the config")
    }

    @Test(arguments: [0, 4])
    func aLiveRungReplacesAHeldOneAtOnce(rung: Int) {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100)
        let live = choose(first, "live text", rung: rung, now: 101)
        #expect(live.text == "live text")
        #expect(live.rung == rung)
    }

    @Test(arguments: [0, 4])
    func aLiveRungIsNeverHeld(rung: Int) {
        let first = choose(nil, "one", rung: rung, now: 100)
        let second = choose(first, "two", rung: rung, now: 101)
        #expect(second.text == "two")
    }

    @Test func aHeldRungReplacesALiveOneAtOnce() {
        let first = choose(nil, "Thinking", rung: 4, now: 100)
        let held = choose(first, "Fixing the parser", rung: 1, now: 101)
        #expect(held.text == "Fixing the parser")
    }

    // MARK: newer-of

    @Test func aToolLabelNewerThanTheSentenceWins() {
        let sentence = ActivityHold.Signal(text: "I'll check the tests.", at: at(10))
        let tool = ActivityHold.Signal(text: "Running swift test", at: at(12))
        #expect(ActivityHold.newer(sentence: sentence, tool: tool) == tool)
    }

    @Test func aSentenceNewerThanTheToolLabelWins() {
        let sentence = ActivityHold.Signal(text: "I'll check the tests.", at: at(14))
        let tool = ActivityHold.Signal(text: "Running swift test", at: at(12))
        #expect(ActivityHold.newer(sentence: sentence, tool: tool) == sentence)
    }

    @Test func aTieGoesToTheSentence() {
        let sentence = ActivityHold.Signal(text: "I'll check the tests.", at: at(12))
        let tool = ActivityHold.Signal(text: "Running swift test", at: at(12))
        #expect(ActivityHold.newer(sentence: sentence, tool: tool) == sentence)
    }

    @Test func aLoneSignalWinsAndNoneGivesNone() {
        let signal = ActivityHold.Signal(text: "Running swift test", at: at(12))
        #expect(ActivityHold.newer(sentence: nil, tool: signal) == signal)
        #expect(ActivityHold.newer(sentence: signal, tool: nil) == signal)
        #expect(ActivityHold.newer(sentence: nil, tool: nil) == nil)
    }

    // MARK: dim

    @Test(arguments: [1, 2, 3])
    func aHeldRungDimsAfterTwoMinutesWithoutActivity(rung: Int) {
        #expect(!choose(nil, "x", rung: rung, now: 119.9).dim)
        #expect(choose(nil, "x", rung: rung, now: 120).dim)
    }

    @Test func theNextToolOrSubagentEventClearsTheDim() {
        let dimmed = choose(nil, "Fixing the parser", rung: 1, now: 130)
        #expect(dimmed.dim)
        let cleared = choose(dimmed, "Fixing the parser", rung: 1, now: 131, lastEvent: 130.5)
        #expect(!cleared.dim)
        let dimmedAgain = choose(cleared, "Fixing the parser", rung: 1, now: 251, lastEvent: 130.5)
        #expect(dimmedAgain.dim)
    }

    @Test func aHeldTextStillDimsWhileItIsHeld() {
        let first = choose(nil, "Fixing the parser", rung: 1, now: 100, lastEvent: -50)
        let held = choose(first, "Running tests", rung: 3, now: 114, lastEvent: -50)
        #expect(held.text == "Fixing the parser")
        #expect(held.dim)
    }

    @Test(arguments: [0, 4])
    func aLiveRungNeverDims(rung: Int) {
        #expect(!choose(nil, "x", rung: rung, now: 10_000).dim)
    }

    @Test func aRunningToolNeverDims() {
        #expect(!choose(nil, "x", rung: 3, now: 10_000, toolRunning: true).dim)
        #expect(choose(nil, "x", rung: 3, now: 10_000, toolRunning: false).dim)
    }

    @Test func aDimmedHeldLineIsNotDimOnceALiveRungTakesOver() {
        let dimmed = choose(nil, "Fixing the parser", rung: 1, now: 200)
        #expect(dimmed.dim)
        let live = choose(dimmed, "2 agents working", rung: 0, now: 201)
        #expect(!live.dim)
    }
}

// MARK: - Sentences and the closing question

@Suite struct ActivityQuestionTests {
    private func sentence(_ text: String) -> String? { ActivitySignals.lastSentence(text) }
    private func question(_ text: String) -> String? { ActivitySignals.closingQuestion(text) }

    /// A message of well over 600 characters, ending with `closing`.
    private func longMessage(ending closing: String) -> String {
        let body = (1...14).map { "Step \($0) is done and the notes for it are written down." }.joined(separator: " ")
        #expect(body.count > 600)
        return body + "\n\n" + closing
    }

    // MARK: last sentence

    @Test(arguments: [
        ("Done. Running the tests next.", "Running the tests next."),
        ("Looking at the store", "Looking at the store"),
        ("First part! Second part?", "Second part?"),
        ("Plan:\nRead the config\nPatch the loader", "Patch the loader"),
        ("**Patching the loader**", "Patching the loader"),
        ("## Result\n- All tests pass", "All tests pass"),
        ("Done.\n\n1. Rebuild the app", "Rebuild the app"),
        ("Edited `Session.swift` and `Store.swift`.", "Edited Session.swift and Store.swift."),
        ("Use `a. b` to split.", "Use a. b to split."),
        ("It is v2.3 now.", "It is v2.3 now."),
        ("  Trailing space and newline  \n\n", "Trailing space and newline"),
    ])
    func lastSentenceIsTheFinalSentenceWithoutMarkdown(message: String, expected: String) {
        #expect(sentence(message) == expected)
    }

    @Test func aFencedBlockIsNotASentence() {
        #expect(sentence("I'll run the check.\n```sh\nswift test.\n```") == "I'll run the check.")
        #expect(sentence("I'll run the check.\n~~~\nswift test.\n~~~\n") == "I'll run the check.")
        #expect(sentence("I'll run it.\n```\nunclosed block. still code") == "I'll run it.")
    }

    @Test func aMessageWithNoProseHasNoSentence() {
        #expect(sentence("") == nil)
        #expect(sentence("   \n  ") == nil)
        #expect(sentence("```\ncode only\n```") == nil)
        #expect(sentence("**") == nil)
        #expect(sentence("?") == nil)
    }

    @Test func aLongSentenceIsCutWithinTheLimitAtAWordBoundary() throws {
        let words = (1...60).map { "word\($0)" }.joined(separator: " ")
        let result = try #require(sentence(words))
        #expect(result.count <= ActivitySignals.sentenceLimit)
        #expect(result.hasSuffix("…"))
        let kept = String(result.dropLast())
        #expect(words.hasPrefix(kept))
        #expect(words.split(separator: " ").contains { $0 == kept.split(separator: " ").last })
    }

    @Test func aSentenceAtTheLimitIsNotCut() {
        let exact = String(repeating: "a", count: ActivitySignals.sentenceLimit)
        #expect(sentence(exact) == exact)
        let over = String(repeating: "a", count: ActivitySignals.sentenceLimit + 1)
        #expect(sentence(over)?.count == ActivitySignals.sentenceLimit)
    }

    @Test func aMessageOverSixHundredCharactersGivesItsLastSentence() {
        #expect(sentence(longMessage(ending: "Next I will rebuild the app.")) == "Next I will rebuild the app.")
    }

    // MARK: sentence for a turn

    @Test func aSentenceFromTheCurrentTurnIsKept() {
        let message = (text: "Patching the loader.", at: at(10))
        #expect(ActivitySignals.sentence(from: message, since: at(10))?.text == "Patching the loader.")
        #expect(ActivitySignals.sentence(from: message, since: at(10))?.at == at(10))
        #expect(ActivitySignals.sentence(from: message, since: at(3))?.text == "Patching the loader.")
    }

    @Test func aSentenceOlderThanTheTurnIsDropped() {
        let message = (text: "Patching the loader.", at: at(10))
        #expect(ActivitySignals.sentence(from: message, since: at(10.5)) == nil)
    }

    @Test func anUnknownTurnStartAcceptsAnySentence() {
        let message = (text: "Patching the loader.", at: at(10))
        #expect(ActivitySignals.sentence(from: message, since: nil)?.text == "Patching the loader.")
    }

    @Test func noMessageOrNoProseGivesNoSentence() {
        #expect(ActivitySignals.sentence(from: nil, since: nil) == nil)
        #expect(ActivitySignals.sentence(from: (text: "```\ncode\n```", at: at(10)), since: nil) == nil)
    }

    // MARK: closing question

    @Test func aMessageEndingWithAQuestionGivesItWordForWord() {
        #expect(question("All done. Want me to open the PR?") == "Want me to open the PR?")
        #expect(question("Which branch should I use, `main` or `dev`?") == "Which branch should I use, `main` or `dev`?")
    }

    @Test func theQuestionOfALongMessageWithTrailingMarkdownIsFound() {
        let message = longMessage(ending: "**Do you want me to open the PR now?**")
        #expect(question(message) == "Do you want me to open the PR now?")
        #expect(question(longMessage(ending: "_Shall I continue?_  \n")) == "Shall I continue?")
        #expect(question(longMessage(ending: "(Should I also update the docs?)")) == "Should I also update the docs?")
        #expect(question(longMessage(ending: "- Want me to rebuild?")) == "Want me to rebuild?")
    }

    @Test func aQuestionIsNotShortenedToTheSentenceLimit() {
        let long = "Do you want me to " + (1...40).map { "step\($0)" }.joined(separator: " ") + "?"
        #expect(long.count > ActivitySignals.sentenceLimit)
        #expect(question(long) == long)
    }

    @Test func aQuestionMarkInsideACodeSpanIsNotAQuestion() {
        #expect(question("The regex to use is `a?`") == nil)
        #expect(question("Use the optional chain `value?`") == nil)
        #expect(question("Does it match `^a+?` and `b?`") == nil)
        #expect(question("The pattern is ``x`?``") == nil)
    }

    @Test func aQuestionMarkInsideAFencedBlockIsNotAQuestion() {
        #expect(question("Here is the call:\n```swift\nlet x = value?\n```") == nil)
        #expect(question("Here is the call:\n```\nIs this a question?\n```\n") == nil)
        #expect(question("Try this:\n```\nIs this a question?") == nil)   // a block still open at the end
    }

    @Test func aMessageNotEndingInAQuestionGivesNone() {
        #expect(question("Want me to open the PR? I'll do it now.") == nil)
        #expect(question("All tests pass.") == nil)
        #expect(question("") == nil)
        #expect(question("?") == nil)
        #expect(question("Which one?\nI picked the first.") == nil)
    }

    @Test func aQuestionMarkFollowedBySpaceInsideACodeSpanDoesNotSplitTheSentence() {
        #expect(question("Why does `x? y` fail?") == "Why does `x? y` fail?")
    }

    @Test func aQuestionAfterACodeSpanSentenceIsStillFound() {
        #expect(question("Edited `a?.b`. Want me to run the tests?") == "Want me to run the tests?")
    }

    @Test func anUnpairedBacktickDoesNotHideAQuestion() {
        #expect(question("The tick ` is stray. Want me to go on?") == "Want me to go on?")
    }
}
