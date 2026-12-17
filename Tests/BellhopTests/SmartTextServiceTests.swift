import Foundation
import Testing
@testable import Bellhop

// The service runs against a fake classifier, a fake transport, an in-memory secret store, a clock
// the test moves by hand and temp files. Nothing here touches the network, the Keychain, the real
// Application Support folder or the wall clock: a request that is held waits on a continuation the
// test releases, and every wait is on the service's own state.

// MARK: - Fakes

/// Built at run time so no scanner mistakes this file for one that holds a credential.
private func fakeKey() -> String { "sk-ant-" + String(repeating: "Qw7_", count: 9) }

private final class TempDefaults {
    let suite = "bellhop-smart-service-test-" + UUID().uuidString
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }
}

private final class ClockBox {
    var now = at(0)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// What the fake classifier does with one request.
private enum Behaviour {
    case reply(String)
    case fail(SmartFailure)
    /// Waits until the test releases it.
    case hold
}

private final class FakeClassifier: SmartClassifier, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [SmartRequest] = []
    private var held: [CheckedContinuation<Result<String, SmartFailure>, Never>] = []
    private var startWaiters: [(id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var script: (SmartRequest) -> Behaviour = { _ in .reply("") }

    var requests: [SmartRequest] { lock.withLock { seen } }
    var heldCount: Int { lock.withLock { held.count } }

    func respond(_ script: @escaping (SmartRequest) -> Behaviour) { lock.withLock { self.script = script } }

    func classify(_ request: SmartRequest) async -> Result<String, SmartFailure> {
        let behaviour = lock.withLock { script }(request)
        switch behaviour {
        case .reply(let text):
            record(request, hold: nil)
            return .success(text)
        case .fail(let failure):
            record(request, hold: nil)
            return .failure(failure)
        case .hold:
            return await withCheckedContinuation { continuation in record(request, hold: continuation) }
        }
    }

    private func record(_ request: SmartRequest, hold: CheckedContinuation<Result<String, SmartFailure>, Never>?) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            seen.append(request)
            if let hold { held.append(hold) }
            let due = startWaiters.filter { seen.count >= $0.count }
            startWaiters.removeAll { entry in seen.count >= entry.count }
            return due.map(\.continuation)
        }
        for continuation in ready { continuation.resume() }
    }

    /// Returns once `count` requests have reached the classifier. A regression that never sends one would
    /// hang the run, so a guard that only such a failure reaches gives up (the test's own expectations then fail).
    func waitForRequests(_ count: Int) async {
        let id = UUID()
        let guardTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            self?.giveUp(id)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if seen.count >= count { return true }
                startWaiters.append((id, count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
        guardTask.cancel()
    }

    private func giveUp(_ id: UUID) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard let index = startWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return startWaiters.remove(at: index).continuation
        }
        waiter?.resume()
    }

    func releaseOldest(_ result: Result<String, SmartFailure>) {
        let continuation = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        continuation?.resume(returning: result)
    }
}

private final class FakeTransport: SmartHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []
    private var respond: (URLRequest) throws -> (Int, Data)

    init(_ respond: @escaping (URLRequest) throws -> (Int, Data) = { _ in (500, Data()) }) { self.respond = respond }

    var requests: [URLRequest] { lock.withLock { seen } }
    func use(_ respond: @escaping (URLRequest) throws -> (Int, Data)) { lock.withLock { self.respond = respond } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = lock.withLock { () -> (URLRequest) throws -> (Int, Data) in seen.append(request); return respond }
        let (status, body) = try handler(request)
        let response = HTTPURLResponse(url: request.url ?? ClaudeAPI.messagesURL, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}

private final class FakeRunner: SmartCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var inputs: [Data] = []
    private var outcome: SmartCommandOutcome = .exited(status: 0, output: Data())
    private var runs: [(executable: URL, environment: [String: String])] = []

    /// What each run was started with: the file, and exactly the environment it got.
    var started: [(executable: URL, environment: [String: String])] { lock.withLock { runs } }

    var requests: [[String: Any]] {
        lock.withLock { inputs }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
    func use(_ outcome: SmartCommandOutcome) { lock.withLock { self.outcome = outcome } }

    func run(executable: URL, input: Data, environment: [String: String], timeout: TimeInterval,
             maxOutput: Int) async -> SmartCommandOutcome {
        lock.withLock { inputs.append(input); runs.append((executable, environment)); return outcome }
    }
}

private func claudeReply(_ key: String, _ text: String) -> (Int, Data) {
    let inner = (try? JSONSerialization.data(withJSONObject: [key: text])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    let body: [String: Any] = ["stop_reason": "end_turn", "content": [["type": "text", "text": inner]]]
    return (200, (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
}

private func commandReply(_ text: String) -> SmartCommandOutcome {
    .exited(status: 0, output: Data("{\"text\":\"\(text)\"}".utf8))
}

private let longQuestion = "I found two causes: the hover dwell timer waits 120 ms before it starts, and the layout is cold. Which do you want?"
private let shortAsk: [String: Any] = askQuestion

private func longAsk(_ text: String = longQuestion) -> [String: Any] {
    ["tool_name": "AskUserQuestion", "tool_input": ["questions": [
        ["question": text, "options": [["label": "Shorten dwell"], ["label": "Pre-warm layout"]]],
    ]]]
}

private let closingMessage = "All three tests pass and the parser now skips the line cut at a chunk edge. Shall I merge the branch now, or wait for CI?"

// MARK: - The harness

@MainActor
private final class Harness {
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    let defaults = TempDefaults()
    let secrets = MemorySecretStore()
    let classifier = FakeClassifier()
    let transport = FakeTransport()
    let clock = ClockBox()
    let directory: URL
    var cacheURL: URL { directory.appendingPathComponent("smart-titles.json") }
    var clipboardText: String?
    var clipboardCleared: [String] = []
    var scheduled: [(TimeInterval, @MainActor () -> Void)] = []
    var changes = 0
    private(set) var service: SmartTextService!
    var prefs: SmartPrefs { SmartPrefs(defaults: defaults.defaults) }
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private var tick = 0.0

    init(provider: SmartProvider = .claudeAPI, key: Bool = true, makeClassifier: ((SmartClassifierConfig) -> SmartClassifier?)? = nil,
         seed: ((URL) -> Void)? = nil) {
        _ = TestEnv.support
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-smart-service-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        prefs.provider = provider
        if key {
            try? secrets.save(Data(fakeKey().utf8))
            prefs.keyHint = fakeKey()
        }
        seed?(cacheURL)
        service = build(makeClassifier: makeClassifier)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// A second service over the same files and defaults, as after a restart.
    func rebuild(makeClassifier: ((SmartClassifierConfig) -> SmartClassifier?)? = nil) -> SmartTextService {
        build(makeClassifier: makeClassifier)
    }

    private func build(makeClassifier: ((SmartClassifierConfig) -> SmartClassifier?)?) -> SmartTextService {
        let fake = classifier
        let service = SmartTextService(
            store: store, prefs: prefs, secrets: secrets, http: transport, cacheURL: cacheURL,
            clock: { [clock] in clock.now }, calendar: calendar,
            clipboard: SmartClipboard(read: { [unowned self] in clipboardText },
                                      clearIfHolding: { [unowned self] text in
                                          if clipboardText == text { clipboardText = nil; clipboardCleared.append(text) }
                                      }),
            schedule: { [unowned self] seconds, work in scheduled.append((seconds, work)) },
            makeClassifier: makeClassifier ?? { _ in fake })
        service.onChange = { [unowned self] in changes += 1 }
        store.onLiveEvent = { [weak service] session, event in
            MainActor.assumeIsolated { service?.sessionEvent(session, event) }
        }
        return service
    }

    /// A session is a Codex one unless a test says otherwise: only Codex sessions are titled.
    func ingest(_ name: String, session id: String = "a", agent: String = "codex", classifier: Bool = false,
                extra: [String: Any] = [:], replay: Bool = false) {
        tick += 1
        var env = envelope(name, session: id, ts: tick, extra: extra)
        env["agent"] = agent
        if classifier { env["classifier"] = true }
        store.ingest(env, replay: replay)
    }

    func start(_ id: String = "a", title: String? = nil, agent: String = "codex") {
        ingest("SessionStart", session: id, agent: agent, extra: title.map { ["session_title": $0] } ?? [:])
    }

    /// A prompt, then every request it started runs to its end.
    func prompt(_ text: String, session id: String = "a", agent: String = "codex", classifier: Bool = false) async {
        ingest("UserPromptSubmit", session: id, agent: agent, classifier: classifier, extra: ["prompt": text])
        await service.settled()
    }

    func ask(_ event: [String: Any], session id: String = "a", agent: String = "codex") async {
        ingest("PreToolUse", session: id, agent: agent, extra: event)
        await service.settled()
    }

    func stop(_ message: String, session id: String = "a", agent: String = "codex") async {
        ingest("Stop", session: id, agent: agent, extra: ["last_assistant_message": message])
        await service.settled()
    }

    func title(_ id: String = "a") -> String? { store.sessions[id]?.smartTitle }

    func fileMode() -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.posixPermissions] as? Int
    }

    func file() -> SmartTitleFile? {
        (try? Data(contentsOf: cacheURL)).flatMap { try? JSONDecoder().decode(SmartTitleFile.self, from: $0) }
    }
}

private let firstPrompt = "the island takes a moment to open when I hover, make it feel native"

private func titleOf(_ request: SmartRequest) -> String {
    if case .string(let text)? = request.input["first_prompt"] { return text }
    return ""
}

// MARK: - Off, not ready, and the triggers

@Suite(.serialized) @MainActor struct SmartServiceTriggerTests {
    @Test func aFirstPromptIsTitledOnce() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
        let requests = h.classifier.requests
        #expect(requests.count == 1)
        #expect(requests.first?.task == .title)
        #expect(requests.first.map(titleOf) == firstPrompt)
        #expect(requests.first?.input["current_title"] == nil)
        // A second prompt, with a title in place, asks for nothing.
        await h.prompt("also make the close animation match")
        #expect(h.classifier.requests.count == 1)
    }

    @Test func nothingIsAskedWhileOffAndNothingIsStored() async {
        let h = Harness(provider: .off)
        h.start()
        await h.prompt(firstPrompt)
        await h.ask(longAsk())
        await h.stop(closingMessage)
        #expect(h.classifier.requests.isEmpty)
        #expect(h.transport.requests.isEmpty)
        #expect(h.title() == nil)
        #expect(!FileManager.default.fileExists(atPath: h.cacheURL.path))
    }

    @Test func aProviderThatIsNotReadyAsksNothingAndKeepsItsAttempts() async {
        let h = Harness(provider: .claudeAPI, key: false)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        for text in ["first words here", "second words here", "third words here", "fourth words here"] {
            await h.prompt(text + " about the hover")
        }
        #expect(h.classifier.requests.isEmpty)
        // The key arrives: the next prompt is still a first attempt.
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        h.transport.use { _ in (500, Data()) }
        await h.service.settled()
        await h.prompt("the island takes a moment to open when I hover again")
        #expect(h.classifier.requests.count == 1)
        #expect(h.title() == "Speed up island hover")
    }

    @Test func aCustomCommandWithNoFileAsksNothing() async {
        let h = Harness(provider: .command, key: false)
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func replayedEventsAskNothing() async {
        let h = Harness()
        h.ingest("SessionStart", replay: true)
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt], replay: true)
        h.ingest("PreToolUse", extra: longAsk(), replay: true)
        await h.service.settled()
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func aTitleTheUserSetWinsAndIsNeverAsked() async {
        let h = Harness()
        h.start(title: "My own title")
        await h.prompt(firstPrompt)
        await h.prompt("and another prompt about something else entirely")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.displayTitle == "My own title")
    }

    @Test func aTitleTheUserSetWhileTheRequestRanIsNotOverwritten() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.ingest("SessionStart", extra: ["session_title": "Renamed in the harness"])
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.displayTitle == "Renamed in the harness")
    }

    @Test func aLaterRenameDropsTheSmartTitleFromRecentsAndTheFile() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover" && h.service.cachedTitle(for: "a") != nil)
        #expect(h.file()?.titles["a"] != nil)
        h.ingest("SessionStart", extra: ["session_title": "Renamed by the user"])
        #expect(h.service.cachedTitle(for: "a") == nil, "Recents must not show the model's title over the user's")
        #expect(h.file()?.titles["a"] == nil, "and a restart must not bring it back")
        #expect(h.store.sessions["a"]?.displayTitle == "Renamed by the user")
    }

    @Test func aSessionTheUserNeverRenamedKeepsItsCachedTitleAcrossEvents() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        h.ingest("PreToolUse", extra: ["tool_name": "Read"])
        h.ingest("UserPromptSubmit", extra: ["prompt": "next"])
        #expect(h.service.cachedTitle(for: "a") == "Speed up island hover")
        #expect(h.file()?.titles["a"] != nil)
    }

    @Test func anEmptyResultTriesAgainOnTheNextPromptAtMostThreeTimes() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("") }
        h.start()
        for n in 1...5 { await h.prompt("prompt number \(n) about the island hover feel") }
        #expect(h.classifier.requests.count == 3)
        #expect(h.title() == nil)
    }

    @Test func aResultAfterAnEmptyOneStopsTheRetries() async {
        let h = Harness()
        var calls = 0
        h.classifier.respond { _ in
            calls += 1
            return .reply(calls == 1 ? "" : "Speed up island hover")
        }
        h.start()
        await h.prompt("continue please, thanks a lot")
        #expect(h.title() == nil)
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
        await h.prompt("and a third prompt that must not be asked")
        #expect(h.classifier.requests.count == 2)
    }

    @Test func aTextWithASecretIsSkippedWithoutAFailure() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start("a")
        // The first prompt holds the secret, so every title request for this session is skipped.
        await h.prompt("use \(fakeKey()) to call the api and fix the hover", session: "a")
        await h.prompt("again for the hover", session: "a")
        await h.prompt("and once more for the hover", session: "a")
        await h.prompt("and a fourth time for the hover", session: "a")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.service.requestsToday == 0)
        // Skips are not failures: the breaker is closed and another session is titled.
        #expect(h.service.settingsState.problem == nil)
        h.start("b")
        await h.prompt(firstPrompt, session: "b")
        #expect(h.classifier.requests.count == 1)
        #expect(h.title("b") == "Speed up island hover")
    }
}

// MARK: - Whose prompt it is, and who names the session

@Suite(.serialized) @MainActor struct SmartServiceOriginTests {
    @Test func aClassifierRunSessionIsNeverTitledOrSummarisedAndOthersAre() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        // The flag rides on the first event; the session stays marked without it.
        await h.prompt(firstPrompt, session: "judge", classifier: true)
        await h.ask(longAsk(), session: "judge")
        await h.stop(closingMessage, session: "judge")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.title("judge") == nil && h.service.cachedTitle(for: "judge") == nil)
        let judge = try #require(h.store.sessions["judge"])
        #expect(judge.classifierRun && judge.phase == .yourTurn, "the session stays on the island")

        await h.prompt(firstPrompt, session: "mine")
        #expect(h.classifier.requests.count == 1 && h.title("mine") == "Speed up island hover")
    }

    @Test func aClaudePromptSendsNoTitleRequest() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start(agent: "claude")
        await h.prompt(firstPrompt, agent: "claude")
        await h.prompt("also make the close animation match", agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.displayTitle == Headline.make(firstPrompt))
    }

    @Test func aCodexWorkersPromptSendsNoTitleRequest() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("") }
        h.start(codexSessionID)
        h.ingest("UserPromptSubmit", session: codexSessionID, extra: ["prompt": firstPrompt, "transcript_path": codexMainThread])
        await h.service.settled()
        #expect(h.classifier.requests.count == 1)
        h.ingest("UserPromptSubmit", session: codexSessionID,
                 extra: ["prompt": "a worker's task about the island hover", "transcript_path": codexWorkerThread])
        await h.service.settled()
        #expect(h.classifier.requests.count == 1)
        // The user's next prompt asks again: the empty answer left nothing stuck.
        h.ingest("UserPromptSubmit", session: codexSessionID,
                 extra: ["prompt": "and the close animation too", "transcript_path": codexMainThread])
        await h.service.settled()
        #expect(h.classifier.requests.count == 2)
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedPromptIsNeverTitled(form: RelayedForm) async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(form.message("please review the diff in PR 12 and tell me what you think"))
        #expect(h.classifier.requests.isEmpty)
        #expect(h.title() == nil && h.store.sessions["a"]?.displayTitle == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aPromptThatHoldsAnElementSendsOnlyTheUsersWords(form: RelayedForm) async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt("Fix the island hover delay.\n" + form.message("peer words that are not the user's"))
        let request = try #require(h.classifier.requests.first)
        #expect(titleOf(request) == "Fix the island hover delay.")
    }

    @Test func aCodexThreadWithOnlyAGeneratedTitleGetsABellhopTitleShownAboveIt() async {
        let h = Harness()
        h.store.generatedTitleLookup = { _, _, _ in "Generated by Codex" }
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        let session = h.store.sessions["a"]
        #expect(session?.generatedTitle == "Generated by Codex" && session?.foundTitle == nil)
        #expect(h.classifier.requests.count == 1)
        #expect(session?.smartTitle == "Speed up island hover" && session?.displayTitle == "Speed up island hover")
    }

    @Test func aThreadNameBeatsASmartTitleAndDeletesItsCacheEntry() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover" && h.file()?.titles["a"] != nil)
        // Codex names the thread. The lookup answers after the event that asked, so the next event sees the name.
        h.store.titleLookup = { _, _, _ in "Hover delay" }
        h.ingest("Stop", extra: ["last_assistant_message": "Done."])
        #expect(h.store.sessions["a"]?.foundTitle == "Hover delay")
        #expect(h.store.sessions["a"]?.displayTitle == "Hover delay")
        h.ingest("PreToolUse", extra: ["tool_name": "Read"])
        await h.service.settled()
        #expect(h.service.cachedTitle(for: "a") == nil)
        #expect(h.file()?.titles["a"] == nil, "and a restart must not bring it back")
    }

    @Test func aTitleThatArrivesAfterTheThreadWasNamedIsNotShown() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.store.titleLookup = { _, _, _ in "Hover delay" }
        h.ingest("Stop", extra: ["last_assistant_message": "Done."])
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.title() == nil && h.file()?.titles["a"] == nil)
        #expect(h.store.sessions["a"]?.displayTitle == "Hover delay")
    }

    @Test func anAITitleDeletesAnOlderCachedSmartTitleForAClaudeSession() {
        let h = Harness(seed: { url in
            let file = SmartTitleFile(titles: ["a": .init(title: "Cached earlier", at: at(0).timeIntervalSince1970, prompts: 0)])
            try? JSONEncoder().encode(file).write(to: url)
        })
        h.start(agent: "claude")
        #expect(h.title() == "Cached earlier")
        h.store.titleLookup = { _, _, _ in "Names itself" }
        h.ingest("UserPromptSubmit", agent: "claude", extra: ["prompt": "go"])
        #expect(h.store.sessions["a"]?.displayTitle == "Names itself")
        h.ingest("PreToolUse", agent: "claude", extra: ["tool_name": "Read"])
        #expect(h.service.cachedTitle(for: "a") == nil && h.file()?.titles["a"] == nil)
    }
}

// MARK: - Titles again

@Suite(.serialized) @MainActor struct SmartServiceRetitleTests {
    private func titled(_ h: Harness) async {
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
    }

    @Test func aRetitleNeedsFivePromptsAndTenMinutes() async {
        let h = Harness()
        await titled(h)
        #expect(h.classifier.requests.count == 1)
        // Four prompts after ten minutes: not enough prompts.
        h.clock.advance(11 * 60)
        for n in 1...4 { await h.prompt("later prompt \(n) about the close animation") }
        #expect(h.classifier.requests.count == 1)
        // The fifth, with the time passed: asked, with the current title.
        h.classifier.respond { _ in .reply("Match hover close animation") }
        await h.prompt("later prompt 5 about the close animation")
        #expect(h.classifier.requests.count == 2)
        #expect(h.classifier.requests.last?.input["current_title"] == .string("Speed up island hover"))
        #expect(h.title() == "Match hover close animation")
    }

    @Test func fivePromptsInsideTenMinutesDoNotAsk() async {
        let h = Harness()
        await titled(h)
        h.clock.advance(5 * 60)
        for n in 1...5 { await h.prompt("quick prompt \(n) about the close animation") }
        #expect(h.classifier.requests.count == 1)
        // The ten minutes pass: the next prompt asks.
        h.clock.advance(6 * 60)
        await h.prompt("quick prompt 6 about the close animation")
        #expect(h.classifier.requests.count == 2)
    }

    @Test func fiveRelayedPromptsPastTenMinutesSendNothingAndCountForNothing() async {
        let h = Harness()
        await titled(h)
        h.clock.advance(11 * 60)
        // Five of them, one in every form and one more.
        for (n, form) in (RelayedForm.allCases + [.channel]).enumerated() {
            await h.prompt(form.message("peer message number \(n + 1) about the close animation"))
        }
        #expect(h.classifier.requests.count == 1)
        // Only the user's own prompts count toward the five.
        for n in 1...4 { await h.prompt("later prompt \(n) about the close animation") }
        #expect(h.classifier.requests.count == 1)
        await h.prompt("later prompt 5 about the close animation")
        #expect(h.classifier.requests.count == 2)
    }

    @Test(arguments: RelayedForm.allCases)
    func aRetitleNeverCarriesARelayedMessage(form: RelayedForm) async {
        let h = Harness()
        await titled(h)
        h.clock.advance(11 * 60)
        for n in 1...4 { await h.prompt("later prompt \(n) about the close animation") }
        h.classifier.respond { _ in .reply("Match hover close animation") }
        await h.prompt("later prompt 5\n" + form.message("peer words that are not the user's") + "\nabout the close animation")
        let latest = h.classifier.requests.last?.input["latest_prompt"]
        #expect(latest == .string("later prompt 5 about the close animation"))
    }

    @Test func aRetitleThatReturnsNothingKeepsTheTitleAndWaitsAgain() async {
        let h = Harness()
        await titled(h)
        h.clock.advance(11 * 60)
        h.classifier.respond { _ in .reply("") }
        for n in 1...5 { await h.prompt("later prompt \(n) about the close animation") }
        #expect(h.classifier.requests.count == 2)
        #expect(h.title() == "Speed up island hover")
        // The check starts over: five more prompts and ten more minutes.
        h.clock.advance(11 * 60)
        for n in 6...9 { await h.prompt("later prompt \(n) about the close animation") }
        #expect(h.classifier.requests.count == 2)
        await h.prompt("later prompt 10 about the close animation")
        #expect(h.classifier.requests.count == 3)
    }
}

// MARK: - Summaries

@Suite(.serialized) @MainActor struct SmartServiceSummaryTests {
    @Test func aLongQuestionIsSummarisedAndTheSummaryReachesTheRow() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Shorten the dwell or pre-warm the layout?") }
        h.start()
        await h.ask(longAsk())
        let request = try #require(h.classifier.requests.first)
        #expect(request.task == .summary)
        #expect(request.input["kind"] == .string("question"))
        #expect(request.input["options"] == .strings(["Shorten dwell", "Pre-warm layout"]))
        #expect(h.store.sessions["a"]?.attentionSummary == "Shorten the dwell or pre-warm the layout?")
        #expect(RowText.activity(try #require(h.store.sessions["a"])).summarized)
    }

    @Test func aShortQuestionIsLeftAlone() async {
        let h = Harness()
        h.start()
        await h.ask(shortAsk)
        #expect(h.classifier.requests.isEmpty)
        #expect(h.store.sessions["a"]?.attentionSummary == nil)
    }

    @Test func severalShortQuestionsAreSummarised() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("3 questions: parser ownership, fixtures, CI timeout") }
        h.start()
        await h.ask(["tool_name": "AskUserQuestion", "tool_input": ["questions": [
            ["question": "Who owns it?"], ["question": "Where are fixtures?"], ["question": "CI timeout?"],
        ]]])
        let request = try #require(h.classifier.requests.first)
        #expect(request.input["question_count"] == .int(3))
        #expect(h.store.sessions["a"]?.attentionSummary == "3 questions: parser ownership, fixtures, CI timeout")
    }

    @Test func anElicitationIsSummarisedAsAnInput() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Deploy token for staging?") }
        h.start()
        h.ingest("Notification", extra: ["notification_type": "elicitation_dialog",
                                         "message": "Enter the deploy token for the staging environment so the release can continue"])
        await h.service.settled()
        #expect(h.classifier.requests.first?.input["kind"] == .string("input"))
        #expect(h.store.sessions["a"]?.attentionSummary == "Deploy token for staging?")
    }

    @Test func aPermissionRequestAndAPlanAreNeverSummarised() async {
        let h = Harness()
        h.start()
        h.ingest("PermissionRequest", extra: ["tool_name": "Bash", "tool_input": ["command": String(repeating: "echo hello world ", count: 8)]])
        await h.service.settled()
        h.ingest("PreToolUse", session: "p", extra: ["tool_name": "ExitPlanMode", "tool_input": ["plan": String(repeating: "# Delete everything ", count: 8)]])
        await h.service.settled()
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func aSummaryForAnAttentionThatWasAnsweredIsDropped() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("PreToolUse", extra: longAsk())
        await h.classifier.waitForRequests(1)
        h.ingest("PostToolUse", extra: ["tool_name": "AskUserQuestion"])
        h.classifier.releaseOldest(.success("Shorten the dwell or pre-warm?"))
        await h.service.settled()
        #expect(h.store.sessions["a"]?.attention == nil)
        #expect(h.store.sessions["a"]?.attentionSummary == nil)
    }

    @Test func aSummaryForAReplacedQuestionIsDropped() async {
        let h = Harness()
        h.classifier.respond { request in
            if case .string(let text)? = request.input["text"], text.contains("first") { return .hold }
            return .reply("The second question, summarised")
        }
        h.start()
        h.ingest("PreToolUse", extra: longAsk(longQuestion + " This is the first one."))
        await h.classifier.waitForRequests(1)
        h.ingest("PostToolUse", extra: ["tool_name": "AskUserQuestion"])
        h.ingest("PreToolUse", extra: longAsk(longQuestion + " This is another."))
        await h.classifier.waitForRequests(2)
        h.classifier.releaseOldest(.success("The first question, summarised"))
        await h.service.settled()
        #expect(h.store.sessions["a"]?.attentionSummary == "The second question, summarised")
    }

    @Test func theSameQuestionIsNotAskedTwiceForOneAttention() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Shorten the dwell or pre-warm?") }
        h.start()
        await h.ask(longAsk())
        // Any later event while it is still waiting sees the same attention.
        h.ingest("Notification", extra: ["notification_type": "idle_prompt"])
        await h.service.settled()
        #expect(h.classifier.requests.count == 1)
    }
}

// MARK: - Finished turns (decision D7)

@Suite(.serialized) @MainActor struct SmartServiceTurnTests {
    /// A Claude session in which the user has typed a prompt: its turns are summarised, and it is never titled.
    private func typing(_ h: Harness, _ prompt: String = "fix the parser") async {
        h.start(agent: "claude")
        await h.prompt(prompt, agent: "claude")
    }

    @Test func aFinishedTurnsLastMessageIsSummarisedAndShownOnTheRow() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        await typing(h)
        await h.stop(closingMessage, agent: "claude")
        let request = try #require(h.classifier.requests.first)
        #expect(request.task == .turnSummary)
        #expect(request.input["kind"] == .string("last_message"))
        let session = try #require(h.store.sessions["a"])
        #expect(session.turnSummary == "Merge now, or wait for CI?")
        let row = RowText.activity(session)
        #expect(row.text == "Merge now, or wait for CI?" && row.summarized)
        #expect(row.original == "All three tests pass and the parser now skips the line cut at a chunk edge.")
    }

    @Test func aShortLastMessageIsLeftAlone() async {
        let h = Harness()
        await typing(h)
        await h.stop("Done.", agent: "claude")
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func aLastMessageWithASecretAnywhereInItIsNeverSent() async {
        let h = Harness()
        await typing(h)
        // The key is early in a long message, so a tail cut would have lost it.
        let message = "The key is \(fakeKey()). " + String(repeating: "More words about the work. ", count: 80) + "Shall I rotate it?"
        await h.stop(message, agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func aSecretOnlyInsideAFencedBlockSkipsTheRequest() async {
        let h = Harness()
        await typing(h)
        let message = "Here is the call:\n```sh\ncurl -H 'x-api-key: \(fakeKey())' https://api.example.com\n```\n"
            + "Shall I run it now, or wait for CI to finish first?"
        await h.stop(message, agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func aNewPromptTakesTheSummaryAway() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        await typing(h)
        await h.stop(closingMessage, agent: "claude")
        #expect(h.store.sessions["a"]?.turnSummary != nil)
        h.classifier.respond { _ in .reply("") }
        h.ingest("UserPromptSubmit", agent: "claude", extra: ["prompt": "yes merge it now please"])
        #expect(h.store.sessions["a"]?.turnSummary == nil)
    }

    @Test func aStopAtSerialZeroSendsNothing() async {
        let h = Harness()
        // No prompt of the user's has reached this session: after a restart the spool holds only the last event.
        h.start(agent: "claude")
        await h.stop(closingMessage, agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.store.sessions["a"]?.userPromptSerial == 0)
        // A relayed prompt is not one either.
        await h.prompt(RelayedForm.agentMessage.message("please review the diff"), agent: "claude")
        await h.stop(closingMessage + " Soon?", agent: "claude")
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func aPromptWithASecretSkipsThatTurnsSummaryAndTheNextCleanPromptRestoresIt() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        h.start(agent: "claude")
        await h.prompt("use \(fakeKey()) to call the api", agent: "claude")
        await h.stop(closingMessage, agent: "claude")
        #expect(h.classifier.requests.isEmpty, "the message is clean, but the agent may echo the prompt's value")
        await h.prompt("thanks, merge it", agent: "claude")
        await h.stop(closingMessage + " Soon?", agent: "claude")
        #expect(h.classifier.requests.count == 1 && h.classifier.requests.first?.task == .turnSummary)
    }

    @Test(arguments: RelayedForm.allCases)
    func aSecretInARelayedPromptSkipsThatTurnsSummary(form: RelayedForm) async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        await typing(h)
        await h.prompt(form.message("use \(fakeKey()) to call the api"), agent: "claude")
        await h.stop(closingMessage, agent: "claude")
        #expect(h.classifier.requests.isEmpty, "the agent may repeat what the other session sent")
        #expect(h.store.sessions["a"]?.userPromptSerial == 1, "the relayed prompt is not the user's")
        await h.prompt("thanks, merge it", agent: "claude")
        await h.stop(closingMessage + " Soon?", agent: "claude")
        #expect(h.classifier.requests.count == 1 && h.classifier.requests.first?.task == .turnSummary)
    }

    @Test func aSecretOnlyInTheRelayedPartOfAMixedPromptSkipsThatTurnsSummary() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        await typing(h, "please merge it\n" + RelayedForm.crossSession.message("the token is \(fakeKey())"))
        await h.stop(closingMessage, agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.store.sessions["a"]?.lastPrompt == "please merge it")
    }

    @Test func aRelayedPromptWithNoSecretRestoresTheSummariesAStaleFlagStopped() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        h.start(agent: "claude")
        await h.prompt("use \(fakeKey()) to call the api", agent: "claude")
        await h.stop(closingMessage, agent: "claude")
        #expect(h.classifier.requests.isEmpty)
        await h.prompt(RelayedForm.agentMessage.message("all clear, carry on"), agent: "claude")
        await h.stop(closingMessage + " Soon?", agent: "claude")
        #expect(h.classifier.requests.count == 1 && h.classifier.requests.first?.task == .turnSummary)
    }
}

@Suite(.serialized) @MainActor struct SmartTurnSummaryStoreTests {
    private func finished() -> (SessionStore, LastMessageTail) {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1, extra: ["prompt": "fix the parser"]))
        store.ingest(envelope("Stop", session: "a", ts: 2, extra: ["last_assistant_message": closingMessage]))
        return (store, store.sessions["a"]!.lastMessageTail!)
    }

    @Test func aSummaryForAnotherMessageIsIgnored() {
        let (store, tail) = finished()
        store.setTurnSummary("Not this one", for: "a", matching: LastMessageTail(message: "A different message entirely, asking something else?"))
        #expect(store.sessions["a"]?.turnSummary == nil)
        store.setTurnSummary("Merge now, or wait for CI?", for: "a", matching: tail)
        #expect(store.sessions["a"]?.turnSummary == "Merge now, or wait for CI?")
    }

    @Test func anEmptySummaryAndAGoneSessionAreIgnored() {
        let (store, tail) = finished()
        store.setTurnSummary("", for: "a", matching: tail)
        #expect(store.sessions["a"]?.turnSummary == nil)
        store.setTurnSummary("Merge now?", for: "gone", matching: tail)
        #expect(store.sessions["gone"] == nil)
    }

    @Test func aSessionThatIsWorkingAgainShowsNoSummary() {
        let (store, tail) = finished()
        store.setTurnSummary("Merge now, or wait for CI?", for: "a", matching: tail)
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 3, extra: ["prompt": "yes"]))
        #expect(store.sessions["a"]?.turnSummary == nil)
        store.setTurnSummary("Merge now, or wait for CI?", for: "a", matching: tail)
        #expect(store.sessions["a"]?.turnSummary == nil)
    }

    @Test func clearingTheSmartTextRestoresTheAgentsOwnLine() {
        let (store, tail) = finished()
        store.setTurnSummary("Merge now, or wait for CI?", for: "a", matching: tail)
        store.clearSmartText()
        let row = RowText.activity(store.sessions["a"]!)
        #expect(!row.summarized)
        #expect(row.text == "All three tests pass and the parser now skips the line cut at a chunk edge.")
    }
}

// MARK: - The cache and the file

@Suite(.serialized) @MainActor struct SmartServiceCacheTests {
    @Test func anIdenticalRequestIsNotSentTwice() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start("a")
        h.start("b")
        await h.prompt(firstPrompt, session: "a")
        await h.prompt(firstPrompt, session: "b")
        #expect(h.classifier.requests.count == 1)
        #expect(h.title("a") == "Speed up island hover")
        #expect(h.title("b") == "Speed up island hover")
        #expect(h.service.requestsToday == 1)
    }

    @Test func theSameQuestionAskedTwiceCostsOneRequest() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Shorten the dwell or pre-warm?") }
        h.start()
        await h.ask(longAsk())
        h.ingest("PostToolUse", extra: ["tool_name": "AskUserQuestion"])
        await h.ask(longAsk())
        #expect(h.classifier.requests.count == 1)
        #expect(h.store.sessions["a"]?.attentionSummary == "Shorten the dwell or pre-warm?")
    }

    @Test func aTitleSurvivesARestartAndIsAppliedToTheReplayedSession() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.file()?.titles["a"]?.title == "Speed up island hover")

        // A new store and a new service over the same file: the store replays the session's last event only.
        let restarted = Harness(seed: { url in
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: h.cacheURL, to: url)
        })
        restarted.clock.now = h.clock.now
        restarted.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt], replay: true)
        #expect(restarted.title() == nil)
        restarted.service.restoreTitles()
        #expect(restarted.title() == "Speed up island hover")
        #expect(restarted.classifier.requests.isEmpty)
    }

    @Test func aRestoredTitleIsAlsoAppliedWhenTheSessionsFirstLiveEventArrives() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        let restarted = Harness(seed: { url in try? FileManager.default.copyItem(at: h.cacheURL, to: url) })
        restarted.start()
        #expect(restarted.title() == "Speed up island hover")
    }

    @Test func aCorruptFileIsIgnoredAndOverwritten() async {
        let h = Harness(seed: { url in try? Data("{ not json".utf8).write(to: url) })
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        h.service.restoreTitles()
        #expect(h.title() == nil)
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
        #expect(h.file()?.titles["a"]?.title == "Speed up island hover")
    }

    @Test func aFileOfAnotherVersionIsIgnored() {
        let h = Harness(seed: { url in
            let file = SmartTitleFile(version: 99, titles: ["a": .init(title: "Old title here", at: at(0).timeIntervalSince1970, prompts: 0)])
            try? JSONEncoder().encode(file).write(to: url)
        })
        h.start()
        h.service.restoreTitles()
        #expect(h.title() == nil)
    }

    @Test func entriesOlderThanFourteenDaysAreDroppedOnLoad() {
        let now = at(0).timeIntervalSince1970
        let h = Harness(seed: { url in
            let file = SmartTitleFile(titles: [
                "old": .init(title: "Stale session title", at: now - 15 * 86_400, prompts: 0),
                "fresh": .init(title: "Fresh session title", at: now - 13 * 86_400, prompts: 0),
            ])
            try? JSONEncoder().encode(file).write(to: url)
        })
        #expect(h.service.cachedTitle(for: "old") == nil)
        #expect(h.service.cachedTitle(for: "fresh") == "Fresh session title")
    }

    @Test func onlyTheNewestThreeHundredEntriesAreKept() {
        let now = at(0).timeIntervalSince1970
        let h = Harness(seed: { url in
            var titles: [String: SmartTitleFile.Entry] = [:]
            for n in 0..<320 { titles["s\(n)"] = .init(title: "Title number \(n) here", at: now - Double(n), prompts: 0) }
            try? JSONEncoder().encode(SmartTitleFile(titles: titles)).write(to: url)
        })
        #expect(h.service.cachedTitle(for: "s0") != nil)
        #expect(h.service.cachedTitle(for: "s299") != nil)
        #expect(h.service.cachedTitle(for: "s300") == nil)
        #expect(h.service.cachedTitle(for: "s319") == nil)
    }

    @Test func aTamperedTitleInTheFileIsRejectedLikeAReply() {
        let now = at(0).timeIntervalSince1970
        let h = Harness(seed: { url in
            let file = SmartTitleFile(titles: [
                "long": .init(title: String(repeating: "x", count: 80), at: now, prompts: 0),
                "ok": .init(title: "A fine title", at: now, prompts: 0),
            ])
            try? JSONEncoder().encode(file).write(to: url)
        })
        #expect(h.service.cachedTitle(for: "long") == nil)
        #expect(h.service.cachedTitle(for: "ok") == "A fine title")
    }

    @Test func theFileIsPrivateAndHoldsOnlyTitlesAndCounters() async throws {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.fileMode() == 0o600)
        // Written again over the first: still private.
        await h.prompt("another prompt about the hover animation")
        #expect(h.fileMode() == 0o600)
        let text = String(decoding: try Data(contentsOf: h.cacheURL), as: UTF8.self)
        #expect(!text.contains("island takes a moment"))
        #expect(!text.contains(fakeKey()))
        #expect(h.file()?.usage.count == 1)
    }

    @Test func aRemovedSessionKeepsItsTitleForRecents() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        h.ingest("SessionEnd")
        h.service.sessionEnded("a")
        #expect(h.service.cachedTitle(for: "a") == "Speed up island hover")
    }
}

// MARK: - Limits

@Suite(.serialized) @MainActor struct SmartServiceLimitTests {
    @Test func aThirdRequestWaitsForASlot() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        for id in ["a", "b", "c"] {
            h.start(id)
            h.ingest("UserPromptSubmit", session: id, extra: ["prompt": "prompt for session \(id) about the island"])
        }
        await h.classifier.waitForRequests(2)
        #expect(h.service.runningCount == 2)
        #expect(h.service.waitingCount == 1)
        #expect(h.classifier.requests.count == 2)
        h.classifier.releaseOldest(.success("First title here"))
        await h.classifier.waitForRequests(3)
        #expect(h.classifier.requests.count == 3)
        h.classifier.releaseOldest(.success("Second title here"))
        h.classifier.releaseOldest(.success("Third title here"))
        await h.service.settled()
        #expect(h.service.runningCount == 0 && h.service.waitingCount == 0)
        #expect(Set(["a", "b", "c"].compactMap { h.title($0) }).count == 3)
    }

    @Test func aNinthWaitingRequestReplacesTheOldest() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        let ids = (0..<11).map { "s\($0)" }
        for id in ids {
            h.start(id)
            h.ingest("UserPromptSubmit", session: id, extra: ["prompt": "prompt for session \(id) about the island"])
        }
        await h.classifier.waitForRequests(2)
        #expect(h.service.runningCount == 2)
        // Eleven asked, two running, nine arrived for eight places: the first of them (s2) is gone.
        #expect(h.service.waitingCount == 8)
        for _ in 0..<8 {
            let started = h.classifier.requests.count
            h.classifier.releaseOldest(.success(""))
            await h.classifier.waitForRequests(started + 1)
        }
        let asked = h.classifier.requests.map(titleOf)
        #expect(asked.count == 10)
        #expect(!asked.contains { $0.contains("session s2 ") })
        #expect(asked.contains { $0.contains("session s10 ") })
        while h.classifier.heldCount > 0 { h.classifier.releaseOldest(.success("")) }
        await h.service.settled()
    }

    @Test func aNewerRequestForTheSameSessionReplacesTheWaitingOne() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        for id in ["a", "b"] {
            h.start(id)
            h.ingest("UserPromptSubmit", session: id, extra: ["prompt": "prompt for session \(id) about the island"])
        }
        await h.classifier.waitForRequests(2)
        h.start("c")
        h.ingest("UserPromptSubmit", session: "c", extra: ["prompt": "first prompt for c about the island"])
        h.ingest("UserPromptSubmit", session: "c", extra: ["prompt": "second prompt for c about the island"])
        #expect(h.service.waitingCount == 1)
        while h.classifier.heldCount > 0 { h.classifier.releaseOldest(.success("")) }
        await h.classifier.waitForRequests(3)
        while h.classifier.heldCount > 0 { h.classifier.releaseOldest(.success("")) }
        await h.service.settled()
        let forC = h.classifier.requests.filter { titleOf($0).contains("for c") }
        #expect(forC.count == 1)
        #expect(forC.first?.input["latest_prompt"] == .string("second prompt for c about the island"))
    }

    @Test func requestFiveHundredAndOneOfTheDayIsSkippedAndTheCountResetsNextDay() async {
        let h = Harness(seed: { url in
            let file = SmartTitleFile(titles: [:], usage: .init(day: "1970-1-12", count: 499))
            try? JSONEncoder().encode(file).write(to: url)
        })
        h.classifier.respond { _ in .reply("Some fine title") }
        #expect(h.service.requestsToday == 499)
        h.start("a")
        h.start("b")
        await h.prompt("prompt for session a about the island hover", session: "a")
        #expect(h.service.requestsToday == 500)
        await h.prompt("prompt for session b about the island hover", session: "b")
        #expect(h.classifier.requests.count == 1)
        #expect(h.title("b") == nil)
        #expect(h.service.settingsState.effectiveProblem == .dailyLimit)
        // A skip at the cap is not a failure: the breaker stays closed.
        #expect(h.service.settingsState.problem == nil)
        // The next local day.
        h.clock.advance(86_400)
        #expect(h.service.requestsToday == 0)
        await h.prompt("a second prompt for session b about the island hover", session: "b")
        #expect(h.classifier.requests.count == 2)
        #expect(h.title("b") == "Some fine title")
        #expect(h.service.requestsToday == 1)
        #expect(h.file()?.usage == .init(day: "1970-1-13", count: 1))
    }

    @Test func theCounterSurvivesARestartWithinTheDay() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Some fine title") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.service.requestsToday == 1)
        let again = h.rebuild()
        #expect(again.requestsToday == 1)
    }

    @Test func aSessionRenamedWhileBellhopWasQuitLosesItsCachedTitleAtLaunch() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Some fine title") }
        h.start()
        await h.prompt(firstPrompt)
        h.start("b")
        #expect(h.file()?.titles["a"] != nil)
        // The user renamed "a" while Bellhop was not running: only the replayed last event shows it.
        h.ingest("SessionStart", extra: ["session_title": "Renamed while quit"], replay: true)
        let again = h.rebuild()
        again.restoreTitles()
        #expect(again.cachedTitle(for: "a") == nil, "Recents must not show the model's title over the user's")
        #expect(h.file()?.titles["a"] == nil, "and the file forgets it")
        #expect(h.store.sessions["a"]?.displayTitle == "Renamed while quit")
    }

    @Test func aSessionNeverRenamedGetsItsCachedTitleBackAtLaunch() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Some fine title") }
        h.start()
        await h.prompt(firstPrompt)
        let again = h.rebuild()
        again.restoreTitles()
        #expect(again.cachedTitle(for: "a") == "Some fine title")
        #expect(h.file()?.titles["a"] != nil)
    }
}

// MARK: - The breaker and the hard stops

@Suite(.serialized) @MainActor struct SmartServiceStopTests {
    private func failing(_ h: Harness, _ failure: SmartFailure) {
        h.classifier.respond { _ in .fail(failure) }
    }

    @Test func threeFailuresInARowPauseRequestsForFiveMinutesThenResume() async {
        let h = Harness()
        failing(h, .server)
        for id in ["a", "b", "c", "d", "e", "f"] { h.start(id) }
        for id in ["a", "b", "c"] { await h.prompt("prompt for session \(id) about the island hover", session: id) }
        #expect(h.classifier.requests.count == 3)
        #expect(h.service.settingsState.problem == .notResponding)
        // Paused: another session's prompt asks nothing.
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.classifier.requests.count == 3)
        // Four minutes in: still paused.
        h.clock.advance(4 * 60)
        await h.prompt("a second prompt for session d about the island hover", session: "d")
        #expect(h.classifier.requests.count == 3)
        // Past five minutes: it asks again.
        h.clock.advance(61)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        await h.prompt("a third prompt for session d about the island hover", session: "d")
        #expect(h.classifier.requests.count == 4)
        #expect(h.title("d") == "Speed up island hover")
        #expect(h.service.settingsState.problem == nil)
    }

    @Test func aPausedBreakerSkipsWithoutCountingTowardTheDay() async {
        let h = Harness()
        failing(h, .server)
        for id in ["a", "b", "c", "d"] { h.start(id) }
        for id in ["a", "b", "c"] { await h.prompt("prompt for session \(id) about the island hover", session: id) }
        let spent = h.service.requestsToday
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.service.requestsToday == spent)
    }

    @Test func twoFailuresAndAnEmptyReplyLeaveTheBreakerClosed() async {
        let h = Harness()
        h.start("a")
        var calls = 0
        h.classifier.respond { _ in
            calls += 1
            return calls == 3 ? .reply("") : .fail(.timedOut)
        }
        for n in 1...3 { await h.prompt("prompt \(n) about the island hover", session: "a") }
        // An empty reply is "no result", not a failure: it resets the run of failures instead of extending it.
        #expect(h.classifier.requests.count == 3)
        #expect(h.service.settingsState.problem == nil)
        h.start("b")
        h.classifier.respond { _ in .fail(.timedOut) }
        await h.prompt("prompt for session b about the island hover", session: "b")
        #expect(h.classifier.requests.count == 4)
        #expect(h.service.settingsState.problem == nil)
    }

    @Test(arguments: [(SmartFailure.keyRejected, SmartProblem.keyRejected),
                      (.modelNotFound, .modelNotFound), (.modelRejected, .modelRejected)])
    func aHardStopHoldsUntilTheKeyTheModelOrATestChangesIt(_ failure: SmartFailure, _ problem: SmartProblem) async {
        let h = Harness()
        failing(h, failure)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == problem)
        // One failure is enough, and nothing is asked again, however long it waits.
        h.clock.advance(3600)
        await h.prompt("prompt two about the island hover")
        await h.prompt("prompt three about the island hover")
        #expect(h.classifier.requests.count == 1)
    }

    @Test func aNewKeyClearsAHardStop() async {
        let h = Harness()
        failing(h, .keyRejected)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyRejected)
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        await h.service.settled()
        #expect(h.service.settingsState.problem == nil)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        await h.prompt("prompt two about the island hover")
        #expect(h.classifier.requests.count == 2)
        #expect(h.title() == "Speed up island hover")
    }

    @Test func aNewModelClearsAHardStopAndKeepsTheTitles() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start("a")
        await h.prompt(firstPrompt, session: "a")
        failing(h, .modelNotFound)
        h.start("b")
        await h.prompt("prompt one about the island hover", session: "b")
        #expect(h.service.settingsState.problem == .modelNotFound)
        h.service.setModel("claude-sonnet-5-5")
        #expect(h.service.settingsState.problem == nil)
        #expect(h.title("a") == "Speed up island hover")
        h.classifier.respond { _ in .reply("Another fine title") }
        await h.prompt("prompt two about the island hover", session: "b")
        #expect(h.title("b") == "Another fine title")
    }

    @Test func aPassingTestClearsAHardStopAndTheBreaker() async {
        let h = Harness()
        failing(h, .keyRejected)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyRejected)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        let result = await h.service.sendTest()
        #expect(result == .passed(title: "Speed up island hover", seconds: 0))
        #expect(h.service.settingsState.problem == nil)
        await h.prompt("prompt two about the island hover")
        #expect(h.title() == "Speed up island hover")

        failing(h, .server)
        h.start("b")
        for n in 1...3 { await h.prompt("breaker prompt \(n) about the hover", session: "b") }
        #expect(h.service.settingsState.problem == .notResponding)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        _ = await h.service.sendTest()
        #expect(h.service.settingsState.problem == nil)
    }

    @Test func aMissingCommandIsAHardStop() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("smart-cmd-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let script = scratch.appendingPathComponent("classify.sh")
        try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let h = Harness(provider: .command, key: false)
        h.service.setCommand(script)
        failing(h, .commandMissing)
        h.start()
        try FileManager.default.removeItem(at: script)
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.commandStatus == .notFound(fileName: "classify.sh"))
        #expect(SmartCopy.rootValue(h.service.settingsState) == SmartLine("Not found", .error))
        await h.prompt("prompt two about the island hover")
        #expect(h.classifier.requests.count == 1)
    }

    @Test func aResultFromBeforeASettingChangeIsDropped() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.service.setModel("claude-opus-5-5")
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.title() == nil)
        // A failure from the old setting does not stop the new one.
        #expect(h.service.settingsState.problem == nil)
    }
}

// MARK: - Off

@Suite(.serialized) @MainActor struct SmartServiceOffTests {
    @Test func choosingOffClearsTheStoreAndDeletesTheFile() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        h.classifier.respond { _ in .reply("Shorten the dwell or pre-warm?") }
        await h.ask(longAsk())
        #expect(h.title() != nil)
        #expect(h.store.sessions["a"]?.attentionSummary != nil)
        #expect(FileManager.default.fileExists(atPath: h.cacheURL.path))
        var cleared = 0
        h.service.onCleared = { cleared += 1 }

        h.service.select(.off)
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.attentionSummary == nil)
        #expect(!FileManager.default.fileExists(atPath: h.cacheURL.path))
        #expect(h.service.cachedTitle(for: "a") == nil)
        #expect(h.service.cachedResults == 0)
        #expect(cleared == 1)
        #expect(h.prefs.provider == .off)
        // And it stays off: a later prompt asks nothing and writes nothing.
        let before = h.classifier.requests.count
        await h.prompt("a prompt after switching off about the hover")
        #expect(h.classifier.requests.count == before)
        #expect(!FileManager.default.fileExists(atPath: h.cacheURL.path))
    }

    @Test func aSummaryInFlightWhenTheProviderGoesOffNeverLands() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("PreToolUse", extra: longAsk())
        await h.classifier.waitForRequests(1)
        h.service.select(.off)
        h.classifier.releaseOldest(.success("Shorten the dwell or pre-warm?"))
        await h.service.settled()
        #expect(h.store.sessions["a"]?.attentionSummary == nil)
    }

    @Test func changingTheModelKeepsTheExistingTitles() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        h.service.setModel("claude-opus-5-5")
        #expect(h.title() == "Speed up island hover")
        #expect(FileManager.default.fileExists(atPath: h.cacheURL.path))
    }
}

// MARK: - Send Test Request

@Suite(.serialized) @MainActor struct SmartServiceTestRequestTests {
    @Test func theCannedPromptIsSentCountsTowardTheDayAndReportsTheTitleAndTime() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        #expect(h.service.requestsToday == 0)
        let result = await h.service.sendTest()
        #expect(h.classifier.requests == [SmartText.testRequest])
        #expect(result == .passed(title: "Speed up island hover", seconds: 0))
        #expect(h.service.requestsToday == 1)
        #expect(h.service.settingsState.test == result)
    }

    @Test(arguments: [(SmartFailure.keyRejected, "Key rejected"), (.modelNotFound, "Model not found"),
                      (.timedOut, "Timed out after 10 s"), (.badReply, "Reply was not JSON"),
                      (.truncated, "Reply was cut off"), (.commandError("The model is not loaded"), "The model is not loaded")])
    func eachFailureReportsItsMessage(_ failure: SmartFailure, _ message: String) async {
        let h = Harness()
        h.classifier.respond { _ in .fail(failure) }
        let result = await h.service.sendTest()
        #expect(result == .failed(reason: message))
        #expect(h.service.requestsToday == 1)
    }

    @Test func aCommandsTimeoutIsTwentySeconds() async {
        let h = Harness(provider: .command, key: false)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("smart-cmd-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let script = scratch.appendingPathComponent("classify.sh")
        try? "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        h.service.setCommand(script)
        h.classifier.respond { _ in .fail(.timedOut) }
        #expect(await h.service.sendTest() == .failed(reason: "Timed out after 20 s"))
    }

    @Test func anEmptyReplyIsAFailedTest() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("") }
        #expect(await h.service.sendTest() == .failed(reason: "Reply was empty"))
    }

    @Test func theTestIsRefusedWhileTheProviderIsNotReady() async {
        let h = Harness(provider: .claudeAPI, key: false)
        #expect(await h.service.sendTest() == .idle)
        #expect(h.classifier.requests.isEmpty)
        let off = Harness(provider: .off)
        #expect(await off.service.sendTest() == .idle)
        #expect(off.classifier.requests.isEmpty)
    }

    @Test func theTestStopsAtTheDailyCap() async {
        let h = Harness(seed: { url in
            try? JSONEncoder().encode(SmartTitleFile(titles: [:], usage: .init(day: "1970-1-12", count: 500))).write(to: url)
        })
        #expect(await h.service.sendTest() == .failed(reason: "Daily limit reached"))
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func theTestShowsRunningWhileItWaits() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.service.startTest()
        await h.classifier.waitForRequests(1)
        #expect(h.service.test == .running)
        #expect(SmartCopy.sendTestRow(h.service.settingsState).enabled == false)
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.service.test == .passed(title: "Speed up island hover", seconds: 0))
    }
}

// MARK: - The key

@Suite(.serialized) @MainActor struct SmartServiceKeyTests {
    @Test func aPastedKeyGoesToTheSecretStoreAndOnlyItsHintToTheDefaults() async {
        let h = Harness(provider: .off, key: false)
        h.clipboardText = "  " + fakeKey() + "\n"
        #expect(h.service.pasteKey())
        await h.service.settled()
        #expect(h.secrets.data.map { String(decoding: $0, as: UTF8.self) } == fakeKey())
        #expect(h.prefs.keyHint == "Qw7_")
        let stored = h.defaults.defaults.dictionaryRepresentation().values.map { "\($0)" }.joined(separator: " ")
        #expect(!stored.contains(fakeKey()))
        #expect(h.prefs.provider == .claudeAPI)
        // The clipboard no longer holds it.
        #expect(h.clipboardText == nil)
        #expect(h.clipboardCleared.count == 1)
        #expect(h.service.settingsState.keyStatus == .stored(hint: "Qw7_"))
    }

    @Test(arguments: [nil, "", "hello world", "sk-ant-short", "sk-ant-" + String(repeating: "a b ", count: 12)])
    func textThatIsNotAKeyStoresNothingAndSaysSo(_ text: String?) async {
        let h = Harness(provider: .off, key: false)
        h.clipboardText = text
        #expect(!h.service.pasteKey())
        #expect(h.secrets.data == nil)
        #expect(h.prefs.keyHint == nil)
        #expect(h.prefs.provider == .off)
        #expect(h.clipboardText == text)
        #expect(h.service.settingsState.clipboardHadNoKey)
        #expect(SmartCopy.providerRows(h.service.settingsState)[1].detail == SmartLine("No key on the clipboard", .warning))
        // A few seconds later the notice goes.
        #expect(h.scheduled.map(\.0) == [SmartTextService.noticeSeconds])
        h.scheduled.first?.1()
        #expect(!h.service.settingsState.clipboardHadNoKey)
    }

    @Test func aFailedKeychainWriteStoresNothing() async {
        let h = Harness(provider: .off, key: false)
        h.secrets.failSave = true
        h.clipboardText = fakeKey()
        #expect(!h.service.pasteKey())
        #expect(h.prefs.keyHint == nil)
        #expect(h.clipboardText == fakeKey())
    }

    @Test func removeDeletesTheKeyAndTheHint() async {
        let h = Harness()
        h.service.removeKey()
        #expect(h.secrets.data == nil)
        #expect(h.prefs.keyHint == nil)
        #expect(h.service.settingsState.keyStatus == .none)
        #expect(!h.service.settingsState.isReady)
        #expect(h.prefs.provider == .claudeAPI)
    }

    @Test func theKeyIsReadOnlyWhenARequestIsBuilt() async {
        // The real classifier, a fake transport: the key is in the header and nowhere in the body.
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        let request = h.transport.requests.first
        #expect(request?.value(forHTTPHeaderField: "x-api-key") == fakeKey())
        let body = String(decoding: request?.httpBody ?? Data(), as: UTF8.self)
        #expect(!body.contains(fakeKey()))
        #expect(h.title() == "Speed up island hover")
    }
}

// MARK: - The model list

@Suite(.serialized) @MainActor struct SmartServiceModelListTests {
    private func list(_ ids: [String]) -> (Int, Data) {
        let entries: [[String: Any]] = ids.map { id in
            ["id": id, "display_name": id, "lifecycle": "active", "created_at": "2026-06-01T00:00:00Z",
             "capabilities": ["structured_outputs": ["supported": true], "effort": ["low": ["supported": true]]]]
        }
        return (200, (try? JSONSerialization.data(withJSONObject: ["data": entries])) ?? Data())
    }

    @Test func theListIsReadWithAGetAndDoesNotCountTowardTheDay() async {
        let h = Harness()
        h.transport.use { [self] _ in list(["claude-next-1", "claude-haiku-5-5"]) }
        await h.service.loadModels()
        #expect(h.transport.requests.count == 1)
        #expect(h.transport.requests.first?.httpMethod == "GET")
        #expect(h.transport.requests.first?.url?.path == "/v1/models")
        #expect(h.transport.requests.first?.value(forHTTPHeaderField: "x-api-key") == fakeKey())
        #expect(h.transport.requests.first?.httpBody == nil)
        #expect(h.service.requestsToday == 0)
        #expect(h.service.settingsState.otherModels.map(\.id) == ["claude-next-1"])
    }

    @Test func itIsReadAtMostOnceEveryTenMinutes() async {
        let h = Harness()
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        await h.service.loadModels()
        h.clock.advance(9 * 60)
        await h.service.loadModels()
        #expect(h.transport.requests.count == 1)
        h.clock.advance(61)
        await h.service.loadModels()
        #expect(h.transport.requests.count == 2)
    }

    @Test func aFailedListLeavesTheBuiltInRowsAndHasNoAutomaticRetry() async {
        let h = Harness()
        h.transport.use { _ in (500, Data()) }
        await h.service.loadModels()
        #expect(h.service.modelList == .failed)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelListFailedFooter)
        #expect(h.service.settingsState.problem == nil)
        await h.service.loadModels()
        #expect(h.transport.requests.count == 1)
    }

    @Test(arguments: [401, 403])
    func aRejectedKeyOnTheListMarksTheKeyRejected(_ status: Int) async {
        let h = Harness()
        h.transport.use { _ in (status, Data()) }
        await h.service.loadModels()
        #expect(h.service.modelList == .failed)
        #expect(h.service.settingsState.problem == .keyRejected)
    }

    @Test func nothingIsReadWhileTheSourceIsOffOrCustomOrKeyless() async {
        for harness in [Harness(provider: .off), Harness(provider: .command, key: false), Harness(provider: .claudeAPI, key: false)] {
            await harness.service.loadModels(force: true)
            #expect(harness.transport.requests.isEmpty)
        }
    }

    @Test func aPastedKeyLoadsTheListOnce() async {
        let h = Harness(provider: .off, key: false)
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        await h.service.settled()
        #expect(h.transport.requests.count == 1)
        #expect(h.service.settingsState.otherModels.map(\.id) == ["claude-next-1"])
    }

    @Test func removingTheKeyForgetsTheList() async {
        let h = Harness()
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        await h.service.loadModels()
        h.service.removeKey()
        #expect(h.service.modelList == .notLoaded)
    }
}

// MARK: - Every output path, end to end

@Suite(.serialized) @MainActor struct SmartServiceProviderTests {
    private struct Route: CustomTestStringConvertible, Sendable {
        let name: String
        let provider: SmartProvider
        let model: String?
        let commandModel: String?
        var testDescription: String { name }
    }

    private nonisolated static let routes = [
        Route(name: "haiku", provider: .claudeAPI, model: "claude-haiku-5-5", commandModel: nil),
        Route(name: "sonnet", provider: .claudeAPI, model: "claude-sonnet-5-5", commandModel: nil),
        Route(name: "opus", provider: .claudeAPI, model: "claude-opus-5-5", commandModel: nil),
        Route(name: "typed id", provider: .claudeAPI, model: "claude-next-9", commandModel: nil),
        Route(name: "command, no model", provider: .command, model: nil, commandModel: nil),
        Route(name: "command with a model", provider: .command, model: nil, commandModel: "llama3.2"),
    ]

    /// A harness that uses the real classifiers over a fake transport and a fake runner.
    private func harness(_ route: Route, runner: FakeRunner, storeKey: Bool = false,
                         parentEnvironment: [String: String] = [:]) throws -> (Harness, URL?) {
        var script: URL?
        let h = Harness(provider: route.provider, key: route.provider == .claudeAPI || storeKey) { config in
            switch config.provider {
            case .command:
                guard let path = config.commandPath else { return nil }
                return CommandClassifier(executable: URL(fileURLWithPath: path), model: config.commandModel.isEmpty ? nil : config.commandModel,
                                         runner: runner, parentEnvironment: parentEnvironment)
            default:
                return SmartTextService.liveClassifier(config)
            }
        }
        if route.provider == .command {
            let directory = h.directory.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("classify.sh")
            try "#!/bin/sh\nexit 0\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            h.service.setCommand(file)
            script = file
            if let commandModel = route.commandModel { h.service.setCommandModel(commandModel) }
        } else if let model = route.model {
            h.service.setModel(model)
        }
        return (h, script)
    }

    private func reply(_ route: Route, runner: FakeRunner, transport: FakeTransport, key: String, _ text: String) {
        if route.provider == .command { runner.use(commandReply(text)) } else { transport.use { _ in claudeReply(key, text) } }
    }

    private func sent(_ route: Route, _ h: Harness, _ runner: FakeRunner) -> [[String: Any]] {
        if route.provider == .command { return runner.requests }
        return h.transport.requests.compactMap { request in
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    @Test(arguments: routes)
    private func aTitleGoesThroughEveryRoute(_ route: Route) async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(route, runner: runner)
        reply(route, runner: runner, transport: h.transport, key: "title", "Speed up island hover")
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
        let requests = sent(route, h, runner)
        #expect(requests.count == 1)
        if route.provider == .command {
            #expect(requests.first?["task"] as? String == "title")
            #expect(requests.first?["model"] as? String == route.commandModel)
        } else {
            #expect(requests.first?["model"] as? String == route.model)
            #expect(h.transport.requests.first?.url == ClaudeAPI.messagesURL)
            #expect(h.transport.requests.first?.httpMethod == "POST")
        }
    }

    @Test(arguments: routes)
    private func aQuestionSummaryGoesThroughEveryRoute(_ route: Route) async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(route, runner: runner)
        reply(route, runner: runner, transport: h.transport, key: "summary", "Shorten the dwell or pre-warm?")
        h.start()
        await h.ask(longAsk())
        #expect(h.store.sessions["a"]?.attentionSummary == "Shorten the dwell or pre-warm?")
        #expect(sent(route, h, runner).count == 1)
    }

    @Test(arguments: routes)
    private func aTurnSummaryGoesThroughEveryRoute(_ route: Route) async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(route, runner: runner)
        reply(route, runner: runner, transport: h.transport, key: "summary", "Merge now, or wait for CI?")
        h.start(agent: "claude")
        await h.prompt("fix the parser", agent: "claude")
        await h.stop(closingMessage, agent: "claude")
        #expect(h.store.sessions["a"]?.turnSummary == "Merge now, or wait for CI?")
        let requests = sent(route, h, runner)
        #expect(requests.count == 1)
        if route.provider == .command { #expect(requests.first?["task"] as? String == "turn_summary") }
    }

    @Test(arguments: routes)
    private func aSkipSendsNothingOnEveryRoute(_ route: Route) async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(route, runner: runner)
        h.start()
        await h.prompt("use \(fakeKey()) for the island hover")
        await h.ask(longAsk("Is \(fakeKey()) the key you want me to use for the long running deploy job tonight?"))
        await h.stop("The key is \(fakeKey()). " + closingMessage)
        #expect(sent(route, h, runner).isEmpty)
        #expect(h.service.requestsToday == 0)
        #expect(h.title() == nil)
    }

    @Test(arguments: routes)
    private func aFailureLeavesTheRowAsItWasOnEveryRoute(_ route: Route) async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(route, runner: runner)
        if route.provider == .command { runner.use(.exited(status: 1, output: Data())) } else { h.transport.use { _ in (503, Data()) } }
        h.start()
        await h.prompt(firstPrompt)
        await h.ask(longAsk())
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.attentionSummary == nil)
        #expect(h.store.sessions["a"]?.displayTitle == Headline.make(firstPrompt))
        #expect(h.service.requestsToday == 2)
    }

    @Test func aTitleRejectedByValidationIsNotShownAndIsNotAFailure() async throws {
        let runner = FakeRunner()
        let (h, _) = try harness(Self.routes[0], runner: runner)
        h.transport.use { _ in claudeReply("title", "This title has far too many words in it to be accepted as one") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == nil)
        #expect(h.service.settingsState.problem == nil)
    }

    @Test func theCommandIsGivenNoKey() async throws {
        let key = fakeKey()
        let runner = FakeRunner()
        // A key is stored for the Claude API, and the parent process even has one in its environment.
        let parent = ["ANTHROPIC_API_KEY": key, "HOME": "/Users/someone", "LANG": "en_US.UTF-8", "SECRET_TOKEN": key]
        let (h, script) = try harness(Self.routes[4], runner: runner, storeKey: true, parentEnvironment: parent)
        #expect(h.service.settingsState.hasKey, "the key is stored, so a leak would be possible")
        runner.use(commandReply("Speed up island hover"))
        h.start()
        await h.prompt(firstPrompt)
        let runs = runner.started
        #expect(runs.count == 1, "the command ran")
        let run = try #require(runs.first)
        #expect(run.executable == script, "the file the user chose, and no argument exists to carry anything")
        #expect(!run.environment.keys.contains { $0.localizedCaseInsensitiveContains("key") || $0 == "SECRET_TOKEN" })
        #expect(!run.environment.values.contains { $0.contains(key) || $0.contains("sk-ant") })
        #expect(Set(run.environment.keys).isSubset(of: ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "BELLHOP_CLASSIFIER"]))
        let body = String(decoding: (try? JSONSerialization.data(withJSONObject: runner.requests)) ?? Data(), as: UTF8.self)
        #expect(!body.contains(key) && !body.contains("sk-ant"))
        #expect(h.transport.requests.isEmpty, "and nothing went to the API")
    }

    @Test func theLiveClassifierIsBuiltOnlyForAChosenProvider() {
        let http = FakeTransport()
        func config(_ provider: SmartProvider, path: String? = nil) -> SmartClassifierConfig {
            SmartClassifierConfig(provider: provider, model: "claude-haiku-5-5", commandPath: path, commandModel: "",
                                  key: { nil }, http: http)
        }
        #expect(SmartTextService.liveClassifier(config(.off)) == nil)
        #expect(SmartTextService.liveClassifier(config(.command)) == nil)
        #expect(SmartTextService.liveClassifier(config(.claudeAPI)) is ClaudeClassifier)
        #expect(SmartTextService.liveClassifier(config(.command, path: "/tmp/x")) is CommandClassifier)
    }
}

// MARK: - The root row

@Suite(.serialized) @MainActor struct SmartServiceStatusTests {
    @Test func theRootRowReflectsTheProviderTheKeyAndTheProblems() async {
        let off = Harness(provider: .off)
        #expect(off.service.status == SmartLine("Off"))
        let keyless = Harness(provider: .claudeAPI, key: false)
        #expect(keyless.service.status == SmartLine("Needs a key", .warning))
        let ready = Harness()
        #expect(ready.service.status == SmartLine("Haiku 5.5"))
        ready.classifier.respond { _ in .fail(.keyRejected) }
        ready.start()
        await ready.prompt("prompt one about the island hover")
        #expect(ready.service.status == SmartLine("Key rejected", .error))
    }

    @Test func everyChangeIsReportedToThePage() async {
        let h = Harness()
        let before = h.changes
        h.service.setModel("claude-opus-5-5")
        #expect(h.changes > before)
        #expect(h.prefs.model == "claude-opus-5-5")
        h.service.setModel("not a model")
        #expect(h.prefs.model == "claude-opus-5-5")
    }
}
