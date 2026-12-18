import Foundation
import Testing
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import Bellhop

// No test here calls the system model. The classifier runs against a fake that records its calls,
// and its timeout against an injected `sleep`, so nothing waits on a clock.

// MARK: - Helpers

private struct ModelCall: Equatable {
    let instructions: String
    let prompt: String
    let maxTokens: Int
}

/// Records every call. `statusReads` counts `status()` so a test can show it was never asked.
private final class FakeOnDeviceModel: OnDeviceModel, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ModelCall] = []
    private var reads = 0
    private let current: OnDeviceStatus
    private let reply: OnDeviceReply

    init(status: OnDeviceStatus = .available, reply: OnDeviceReply = .text("Fix hover delay")) {
        current = status
        self.reply = reply
    }

    var calls: [ModelCall] { lock.withLock { recorded } }
    var statusReads: Int { lock.withLock { reads } }

    func status() -> OnDeviceStatus {
        lock.withLock { reads += 1 }
        return current
    }

    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply {
        lock.withLock { recorded.append(ModelCall(instructions: instructions, prompt: prompt, maxTokens: maxTokens)) }
        return reply
    }
}

/// Returns only when the calling task is cancelled; it never reads a clock.
private func parkUntilCancelled() async {
    let never = AsyncStream<Void> { _ in }
    for await _ in never {}
}

/// Waits inside `respond` until its task is cancelled, then reports the cancel through `cancelled`.
private final class HangingOnDeviceModel: OnDeviceModel, @unchecked Sendable {
    let cancelled: AsyncStream<Void>
    /// Yields once per `respond` call, as it begins.
    let began: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let beganSignal: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var started = 0

    init() {
        (cancelled, signal) = AsyncStream.makeStream(of: Void.self)
        (began, beganSignal) = AsyncStream.makeStream(of: Void.self)
    }

    var respondCalls: Int { lock.withLock { started } }

    func status() -> OnDeviceStatus { .available }

    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply {
        lock.withLock { started += 1 }
        beganSignal.yield()
        await withTaskCancellationHandler {
            await parkUntilCancelled()
        } onCancel: {
            signal.yield()
            signal.finish()
        }
        return .failed(.other)
    }
}

/// A sleep that returns only when its task is cancelled. It records what it was asked to wait for and
/// signals when it has begun and when it was cancelled, so a test waits on those and never on a clock.
private final class NeverSleeps: @unchecked Sendable {
    let begun: AsyncStream<Void>
    let cancelled: AsyncStream<Void>
    private let begunSignal: AsyncStream<Void>.Continuation
    private let cancelledSignal: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var asked: [TimeInterval] = []

    init() {
        (begun, begunSignal) = AsyncStream.makeStream(of: Void.self)
        (cancelled, cancelledSignal) = AsyncStream.makeStream(of: Void.self)
    }

    var requested: [TimeInterval] { lock.withLock { asked } }

    var sleep: @Sendable (TimeInterval) async -> Void {
        { [self] seconds in
            lock.withLock { asked.append(seconds) }
            begunSignal.yield()
            await withTaskCancellationHandler {
                await parkUntilCancelled()
            } onCancel: {
                cancelledSignal.yield()
            }
        }
    }
}

private func titleRequest(first: String = "can you look at why the island takes a moment to open when I hover",
                          latest: String? = "also make the close animation match") -> SmartRequest {
    var input: [String: SmartValue] = ["first_prompt": .string(first)]
    if let latest { input["latest_prompt"] = .string(latest) }
    return SmartRequest(task: .title, agent: "claude", input: input)
}

private let turnRequest = SmartRequest(task: .turnSummary, agent: "codex", input: [
    "kind": .string("last_message"), "text": .string("All three tests pass. Shall I merge the branch now, or wait for CI?"),
])
/// Title-shaped input under another task: only the task itself can stop these.
private let turnWithTitleInput = SmartRequest(task: .turnSummary, agent: "codex", input: [
    "first_prompt": .string("can you look at why the island takes a moment to open when I hover"),
])

private func classifier(_ model: OnDeviceModel, sleeps: NeverSleeps = NeverSleeps()) -> OnDeviceClassifier {
    OnDeviceClassifier(model: model, sleep: sleeps.sleep)
}

// MARK: - Classifier

struct SmartOnDeviceClassifierTests {
    @Test func aOneLineReplyIsUnchangedAndQuotesAndPunctuationAreLeftToTheCaller() async {
        let model = FakeOnDeviceModel(reply: .text("\"Fix hover delay.\""))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success("\"Fix hover delay.\""))
    }

    @Test func aStraySecondLineIsDropped() async {
        let model = FakeOnDeviceModel(reply: .text("Island hover issue\n\nTask: Fix hover animation"))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success("Island hover issue"))
    }

    @Test(arguments: [
        "\n\n  Fix hover delay  \nSecond line",
        "   Fix hover delay\t",
        "\r\n \t \r\nFix hover delay\r\nmore",
    ])
    func theFirstNonEmptyLineIsReturnedTrimmed(reply: String) async {
        let model = FakeOnDeviceModel(reply: .text(reply))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success("Fix hover delay"))
    }

    @Test(arguments: ["", "   ", "\n\n", " \n\t\n  "])
    func aReplyWithNoNonEmptyLineIsANoResult(reply: String) async {
        let model = FakeOnDeviceModel(reply: .text(reply))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success(""))
    }

    @Test func aLabelledFirstLineIsKeptSoTheCallerCanRejectIt() async {
        let model = FakeOnDeviceModel(reply: .text("Task: Fix hover animation\nFix hover animation\nTitle: Fix hover"))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success("Task: Fix hover animation"))
    }

    @Test func aTitleRequestCallsTheModelOnceWithTheInstructions() async {
        let model = FakeOnDeviceModel()
        _ = await classifier(model).classify(titleRequest())
        #expect(model.calls == [ModelCall(
            instructions: OnDeviceClassifier.instructions,
            prompt: "First request: can you look at why the island takes a moment to open when I hover\n"
                + "Latest request: also make the close animation match",
            maxTokens: 120)])
        #expect(OnDeviceClassifier.instructions.hasPrefix("You name coding-agent sessions."))
    }

    @Test func aTitleWithoutALatestRequestSendsOnlyTheFirst() async {
        let model = FakeOnDeviceModel()
        _ = await classifier(model).classify(titleRequest(latest: nil))
        #expect(model.calls.map(\.prompt) == ["First request: can you look at why the island takes a moment to open when I hover"])
    }

    @Test(arguments: [turnRequest, turnWithTitleInput])
    func anyOtherTaskIsANoResultWithoutTouchingTheModel(request: SmartRequest) async {
        let model = FakeOnDeviceModel()
        let result = await classifier(model).classify(request)
        #expect(result == .success(""))
        #expect(model.calls.isEmpty)
        #expect(model.statusReads == 0)
    }

    @Test(arguments: [nil, ""] as [String?])
    func aTitleRequestWithNoFirstPromptIsANoResult(first: String?) async {
        let model = FakeOnDeviceModel()
        var input: [String: SmartValue] = ["latest_prompt": .string("hello there")]
        if let first { input["first_prompt"] = .string(first) }
        let request = SmartRequest(task: .title, agent: "claude", input: input)
        #expect(await classifier(model).classify(request) == .success(""))
        #expect(model.calls.isEmpty)
    }

    @Test func theDefaultsAreTenSecondsAndTheRealSleep() async {
        let plain = OnDeviceClassifier(model: FakeOnDeviceModel())
        #expect(plain.timeout == 10)
        // The real sleep is cancelled once the reply wins, so this does not wait ten seconds.
        #expect(await plain.classify(titleRequest()) == .success("Fix hover delay"))
    }

    @Test func aTimeoutIsAFailureAndCancelsTheModelCall() async {
        let model = HangingOnDeviceModel()
        // A sleep that returns at once is a deadline that has already passed.
        let expired = OnDeviceClassifier(model: model, sleep: { _ in })
        let result = await expired.classify(titleRequest())
        #expect(result == .failure(.timedOut))
        // Returns only when the model's task saw the cancel; no clock is involved.
        var iterator = model.cancelled.makeAsyncIterator()
        await iterator.next()
        #expect(model.respondCalls == 1)
    }

    @Test func aCallerCancelledInFlightGetsNoResultNotATimeout() async {
        let model = HangingOnDeviceModel()
        let caller = Task { await classifier(model).classify(titleRequest()) }
        // Cancel only once the model has the request: the cancel must reach `respond`, not stop it from starting.
        var began = model.began.makeAsyncIterator()
        await began.next()
        caller.cancel()
        #expect(await caller.value == .success(""))
        var iterator = model.cancelled.makeAsyncIterator()
        await iterator.next()
        #expect(model.respondCalls == 1)
    }

    @Test func aCallerThatIsAlreadyCancelledNeverStartsTheModel() async {
        let model = FakeOnDeviceModel()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let caller = Task { () -> Result<String, SmartFailure> in
            for await _ in gate {}
            return await classifier(model).classify(titleRequest())
        }
        caller.cancel()
        open.finish()
        #expect(await caller.value == .success(""))
        #expect(model.calls.isEmpty)
    }

    @Test func theTimerIsGivenTheTimeoutAndIsCancelledWhenTheReplyWins() async {
        let sleeps = NeverSleeps()
        var custom = classifier(FakeOnDeviceModel(), sleeps: sleeps)
        custom.timeout = 7
        #expect(await custom.classify(titleRequest()) == .success("Fix hover delay"))
        // The timer task may not have begun when the reply wins: wait for it, then for its cancel.
        var begun = sleeps.begun.makeAsyncIterator()
        await begun.next()
        #expect(sleeps.requested == [7])
        var cancelled = sleeps.cancelled.makeAsyncIterator()
        await cancelled.next()
    }
}

// MARK: - Budget

struct SmartOnDeviceBudgetTests {
    private static let label = "First request: ".count
    private static let latestLabel = "\nLatest request: ".count

    @Test func theInstructionsFitTheirLimitAndNameNoRealData() {
        let text = OnDeviceClassifier.instructions
        #expect(text.count <= 1_000)
        #expect(text.count > 100)
        #expect(!text.lowercased().contains("bellhop"))
    }

    @Test func theInstructionsAskForOneLineAfterTheExamples() throws {
        let lines = OnDeviceClassifier.instructions.split(separator: "\n").map(String.init)
        let sentence = "Reply with the title only, on a single line."
        #expect(lines.filter { $0 == sentence }.count == 1)
        #expect(lines.last == sentence)
        let lastExample = try #require(lines.lastIndex { $0.hasPrefix("Example reply:") })
        #expect(lastExample == lines.count - 2)
    }

    @Test func aPromptWithinTheLimitIsUnchanged() {
        let prompt = OnDeviceClassifier.prompt(first: "fix the hover", latest: "and the close")
        #expect(prompt == "First request: fix the hover\nLatest request: and the close")
    }

    @Test func anASCIIPromptAtTheLimitIsKeptAndOneOverIsTrimmed() throws {
        let first = String(repeating: "a", count: 600)
        let fitting = String(repeating: "b", count: 2_800 - Self.label - Self.latestLabel - 600)
        let kept = try #require(OnDeviceClassifier.prompt(first: first, latest: fitting))
        #expect(kept.count == 2_800)
        #expect(kept.hasSuffix(fitting))

        let over = try #require(OnDeviceClassifier.prompt(first: first, latest: fitting + "c"))
        #expect(over.count == 2_800)
        #expect(over.contains(first))
        #expect(!over.hasSuffix(fitting + "c"))
        #expect(over.hasSuffix(String(fitting.dropFirst()) + "c"))
    }

    @Test func overBudgetTheLatestRequestLosesItsStartAndTheFirstIsKept() throws {
        let first = "first request text"
        let latest = String(repeating: "x", count: 3_000) + "TAIL"
        let prompt = try #require(OnDeviceClassifier.prompt(first: first, latest: latest))
        #expect(prompt.count <= 2_800)
        #expect(prompt.hasPrefix("First request: first request text\nLatest request: "))
        #expect(prompt.hasSuffix("xxTAIL"))
    }

    @Test func whenTheLatestRequestIsGoneTheFirstLosesItsStart() throws {
        let first = String(repeating: "y", count: 3_000) + "END"
        let prompt = try #require(OnDeviceClassifier.prompt(first: first, latest: "short"))
        #expect(prompt.count <= 2_800)
        #expect(!prompt.contains("Latest request"))
        #expect(prompt.hasPrefix("First request: y"))
        #expect(prompt.hasSuffix("yyEND"))
    }

    @Test func aCJKPromptFitsFourteenHundred() throws {
        let first = String(repeating: "全", count: 1_000)
        let latest = String(repeating: "部", count: 1_000) + "終"
        let prompt = try #require(OnDeviceClassifier.prompt(first: first, latest: latest))
        #expect(prompt.count <= 1_400)
        #expect(prompt.hasSuffix("部終"))
        #expect(prompt.contains(first))
    }

    @Test func aCJKFirstRequestAloneIsTrimmedToFourteenHundred() throws {
        let prompt = try #require(OnDeviceClassifier.prompt(first: String(repeating: "全", count: 2_000), latest: ""))
        #expect(prompt.count == 1_400)
    }

    @Test func moreThanAFifthOutsideASCIIHalvesTheLimitAndExactlyAFifthDoesNot() {
        let ascii = { (n: Int) in String(repeating: "a", count: n) }
        let wide = { (n: Int) in String(repeating: "é", count: n) }
        #expect(OnDeviceClassifier.limit(for: ascii(80) + wide(20)) == 2_800)
        #expect(OnDeviceClassifier.limit(for: ascii(79) + wide(21)) == 1_400)
        #expect(OnDeviceClassifier.limit(for: ascii(100)) == 2_800)
        #expect(OnDeviceClassifier.limit(for: "") == 2_800)
    }

    @Test func aMostlyASCIIPromptWithEmojiGetsTheSmallLimit() throws {
        let latest = String(repeating: "ab😀", count: 700)
        let prompt = try #require(OnDeviceClassifier.prompt(first: "fix it", latest: latest))
        #expect(prompt.count <= 1_400)
    }

    @Test func theModelNeverSeesAPromptOverBudget() async {
        let model = FakeOnDeviceModel()
        let request = titleRequest(first: String(repeating: "a", count: 4_000),
                                   latest: String(repeating: "全", count: 4_000))
        _ = await classifier(model).classify(request)
        #expect(model.calls.count == 1)
        #expect(model.calls.allSatisfy { $0.prompt.count <= OnDeviceClassifier.limit(for: $0.prompt) })
    }
}

// MARK: - Status

struct SmartOnDeviceStatusTests {
    @Test(arguments: OnDeviceStatus.allCases.filter { $0 != .available })
    func aStatusOtherThanAvailableNeverCallsRespond(status: OnDeviceStatus) async {
        let model = FakeOnDeviceModel(status: status)
        let result = await classifier(model).classify(titleRequest())
        #expect(result == .success(""))
        #expect(model.calls.isEmpty)
        #expect(model.statusReads == 1)
    }

    @Test func availableCallsRespondAfterReadingTheStatusOnce() async {
        let model = FakeOnDeviceModel(status: .available)
        _ = await classifier(model).classify(titleRequest())
        #expect(model.statusReads == 1)
        #expect(model.calls.count == 1)
    }

    @Test(arguments: [OnDeviceStatus.needsMacOS26, .notInBuild])
    func theStubReportsItsReasonAndFailsEveryRequest(reason: OnDeviceStatus) async {
        let stub = UnavailableOnDeviceModel(reason: reason)
        #expect(stub.status() == reason)
        #expect(await stub.respond(instructions: "i", prompt: "p", maxTokens: 1) == .failed(.other))
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    @Test func everyAvailabilityMapsToItsStatus() {
        #expect(OnDeviceModels.onDeviceStatus(.available) == .available)
        #expect(OnDeviceModels.onDeviceStatus(.unavailable(.deviceNotEligible)) == .notEligible)
        #expect(OnDeviceModels.onDeviceStatus(.unavailable(.appleIntelligenceNotEnabled)) == .appleIntelligenceOff)
        #expect(OnDeviceModels.onDeviceStatus(.unavailable(.modelNotReady)) == .notReady)
    }
    #endif
}

// MARK: - Errors

private let errorTable: [(OnDeviceError, Result<String, SmartFailure>)] = [
    (.contextTooLong, .success("")),
    (.guardrail, .success("")),
    (.refusal, .success("")),
    (.language, .success("")),
    (.decoding, .success("")),
    (.other, .success("")),
    (.rateLimited, .failure(.rateLimited)),
    (.concurrent, .failure(.rateLimited)),
    (.assetsUnavailable, .failure(.server)),
]

struct SmartOnDeviceErrorTests {
    @Test func theTableNamesEveryCase() {
        #expect(errorTable.count == OnDeviceError.allCases.count)
        #expect(Set(errorTable.map(\.0)) == Set(OnDeviceError.allCases))
    }

    @Test(arguments: errorTable.map(\.0))
    func resultForEachError(error: OnDeviceError) throws {
        let expected = try #require(errorTable.first { $0.0 == error }).1
        #expect(OnDeviceClassifier.result(for: error) == expected)
    }

    @Test(arguments: errorTable.map(\.0))
    func aFailedReplyReachesTheCallerAsItsResult(error: OnDeviceError) async {
        let model = FakeOnDeviceModel(reply: .failed(error))
        let result = await classifier(model).classify(titleRequest())
        #expect(result == OnDeviceClassifier.result(for: error))
    }

    @Test func onlyTheTransientErrorsAreFailures() {
        let failures = OnDeviceError.allCases.filter {
            if case .failure = OnDeviceClassifier.result(for: $0) { return true }
            return false
        }
        #expect(Set(failures) == [.rateLimited, .concurrent, .assetsUnavailable])
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    private static var generationErrors: [(LanguageModelSession.GenerationError, OnDeviceError)] {
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        let refusal = LanguageModelSession.GenerationError.Refusal(transcriptEntries: [])
        return [
            (.exceededContextWindowSize(context), .contextTooLong),
            (.assetsUnavailable(context), .assetsUnavailable),
            (.guardrailViolation(context), .guardrail),
            (.unsupportedGuide(context), .other),
            (.unsupportedLanguageOrLocale(context), .language),
            (.decodingFailure(context), .decoding),
            (.rateLimited(context), .rateLimited),
            (.concurrentRequests(context), .concurrent),
            (.refusal(refusal, context), .refusal),
        ]
    }

    @available(macOS 26, *)
    @Test func everyGenerationErrorMapsToItsCase() {
        for (error, expected) in Self.generationErrors {
            #expect(OnDeviceModels.onDeviceError(error) == expected, "\(error)")
        }
    }

    @available(macOS 26, *)
    @Test func theGenerationErrorsReachEveryOnDeviceError() {
        #expect(Set(Self.generationErrors.map(\.1)) == Set(OnDeviceError.allCases))
    }
    #endif
}
