import Foundation
import Security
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
    private var startWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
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

    /// Returns once `count` requests have reached the classifier. A request that never arrives leaves
    /// the caller waiting.
    func waitForRequests(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if seen.count >= count { return true }
                startWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func releaseOldest(_ result: Result<String, SmartFailure>) {
        let continuation = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        continuation?.resume(returning: result)
    }
}

/// The system model: its status is whatever the test sets, `respond` records and answers from `reply`,
/// and `statusReads` shows how often the service asked.
private final class FakeSystemModel: OnDeviceModel, @unchecked Sendable {
    private let lock = NSLock()
    private var current: OnDeviceStatus
    private var response: OnDeviceReply
    private var reads = 0
    private var asked: [(instructions: String, prompt: String)] = []

    init(status: OnDeviceStatus = .available, reply: OnDeviceReply = .text("Speed up island hover")) {
        current = status
        response = reply
    }

    var statusReads: Int { lock.withLock { reads } }
    var calls: [(instructions: String, prompt: String)] { lock.withLock { asked } }
    func set(_ status: OnDeviceStatus) { lock.withLock { current = status } }
    func answer(_ reply: OnDeviceReply) { lock.withLock { response = reply } }

    func status() -> OnDeviceStatus {
        lock.withLock {
            reads += 1
            return current
        }
    }

    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply {
        lock.withLock {
            asked.append((instructions, prompt))
            return response
        }
    }
}

private final class FakeTransport: SmartHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []
    private var respond: (URLRequest) throws -> (Int, Data)
    private var meanwhile: (@MainActor () async -> Void)?

    init(_ respond: @escaping (URLRequest) throws -> (Int, Data) = { _ in (500, Data()) }) { self.respond = respond }

    var requests: [URLRequest] { lock.withLock { seen } }
    func use(_ respond: @escaping (URLRequest) throws -> (Int, Data)) { lock.withLock { self.respond = respond } }
    /// Runs once, while the next request is out and before it is answered.
    func whileOut(_ action: @escaping @MainActor () async -> Void) { lock.withLock { meanwhile = action } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (handler, action) = lock.withLock {
            () -> ((URLRequest) throws -> (Int, Data), (@MainActor () async -> Void)?) in
            seen.append(request)
            defer { meanwhile = nil }
            return (respond, meanwhile)
        }
        await action?()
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

/// The test store behind a lock: while locked a read throws `error`, as a locked Keychain's does.
private final class LockableSecretStore: SecretStore {
    private let store: MemorySecretStore
    var locked = false
    var error: Error = FixtureFailure.refused
    private(set) var reads = 0
    init(_ store: MemorySecretStore) { self.store = store }
    func load() throws -> Data? {
        reads += 1
        if locked { throw error }
        return try store.load()
    }
    func save(_ data: Data) throws { try store.save(data) }
    func delete() throws { try store.delete() }
}

private func commandReply(_ text: String) -> SmartCommandOutcome {
    .exited(status: 0, output: Data("{\"text\":\"\(text)\"}".utf8))
}

private let longQuestion = "I found two causes: the hover dwell timer waits 120 ms before it starts, and the layout is cold. Which do you want?"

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
    private(set) lazy var keychain = LockableSecretStore(secrets)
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
    let systemModel: FakeSystemModel
    private var tick = 0.0

    init(provider: SmartProvider = .claudeAPI, key: Bool = true, makeClassifier: ((SmartClassifierConfig) -> SmartClassifier?)? = nil,
         systemModel: FakeSystemModel = FakeSystemModel(), seed: ((URL) -> Void)? = nil) {
        self.systemModel = systemModel
        _ = TestEnv.support
        directory = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-smart-service-" + UUID().uuidString, isDirectory: true)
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
            store: store, prefs: prefs, secrets: keychain, http: transport, cacheURL: cacheURL,
            clock: { [clock] in clock.now }, calendar: calendar,
            clipboard: SmartClipboard(read: { [unowned self] in clipboardText },
                                      clearIfHolding: { [unowned self] text in
                                          if clipboardText == text { clipboardText = nil; clipboardCleared.append(text) }
                                      }),
            schedule: { [unowned self] seconds, work in scheduled.append((seconds, work)) },
            makeClassifier: makeClassifier ?? { _ in fake }, onDeviceModel: systemModel)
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
        h.service.select(.claudeAPI)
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

    @Test func anAttentionQuestionSendsNothing() async {
        let h = Harness()
        h.start()
        h.ingest("PreToolUse", extra: longAsk())
        h.ingest("Notification", extra: ["notification_type": "elicitation_dialog",
                                         "message": "Enter the deploy token for the staging environment so the release can continue"])
        await h.service.settled()
        #expect(h.classifier.requests.isEmpty)
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.requestsToday == 0)
    }

    @Test func replayedEventsAskNothing() async {
        let h = Harness()
        h.ingest("SessionStart", replay: true)
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt], replay: true)
        h.ingest("Stop", extra: ["last_assistant_message": closingMessage], replay: true)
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

// MARK: - Finished turns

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

    @Test func aStoredTitleThatBeginsLikeChatterStillLoads() {
        let now = at(0).timeIntervalSince1970
        let titles = ["No results page layout", "Here docs parser fix", "As const assertions", "OK button style fix",
                      "OK: keymap cleanup", "Here are the hook installer notes"]
        let h = Harness(seed: { url in
            var entries = Dictionary(uniqueKeysWithValues: titles.enumerated().map {
                ("s\($0.offset)", SmartTitleFile.Entry(title: $0.element, at: now, prompts: 0))
            })
            entries["secret"] = .init(title: "Use " + fakeKey(), at: now, prompts: 0)
            try? JSONEncoder().encode(SmartTitleFile(titles: entries)).write(to: url)
        })
        for (index, title) in titles.enumerated() { #expect(h.service.cachedTitle(for: "s\(index)") == title, "\(title)") }
        #expect(h.service.cachedTitle(for: "secret") == nil, "shape and secret rules still apply to the file")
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

// MARK: - A key that cannot be read

@Suite(.serialized) @MainActor struct SmartServiceKeyReadTests {
    private func liveHarness(refusing status: OSStatus? = nil) -> Harness {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.keychain.locked = true
        if let status { h.keychain.error = KeychainError.status(status) }
        return h
    }

    private func submit(_ h: Harness, _ id: String) {
        h.ingest("UserPromptSubmit", session: id, extra: ["prompt": "prompt for session \(id) about the island hover"])
    }

    private func requests(_ h: Harness, from id: String) -> Int {
        h.classifier.requests.filter { titleOf($0).contains("session \(id)") }.count
    }

    /// Three prompts that each reach the classifier and get no title back.
    private func spendAttempts(_ h: Harness, _ id: String) async {
        for n in 1...3 { await h.prompt("prompt \(n) for session \(id) about the island hover", session: id) }
    }

    @Test func aSessionKeepsItsAttemptsAndTheDayItsCountThroughUnreadableReads() async {
        let h = liveHarness(refusing: errSecInteractionNotAllowed)
        h.start()
        for n in 1...3 { await h.prompt("prompt \(n) about the island hover") }
        #expect(h.keychain.reads == 3, "one read a request")
        #expect(h.service.settingsState.problem == .keyUnreadable)
        #expect(h.service.requestsToday == 0)
        #expect(h.file() == nil, "nothing was counted, so nothing was written")
        h.keychain.locked = false
        h.clock.advance(5 * 60 + 1)
        await h.prompt("prompt four about the island hover")
        #expect(h.title() == "Speed up island hover")
        #expect(h.transport.requests.count == 1)
        #expect(h.service.requestsToday == 1)
    }

    @Test(arguments: [SmartFailure.transport, .server, .badReply])
    func aRequestThatWasSentStillUsesUpItsAttemptAndCounts(_ failure: SmartFailure) async {
        let h = Harness()
        h.classifier.respond { _ in .fail(failure) }
        h.start()
        for n in 1...3 { await h.prompt("prompt \(n) about the island hover") }
        #expect(h.service.requestsToday == 3)
        h.clock.advance(5 * 60 + 1)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        await h.prompt("prompt four about the island hover")
        #expect(h.classifier.requests.count == 3, "its three attempts are spent")
        #expect(h.title() == nil)
    }

    @Test(arguments: [(errSecInteractionNotAllowed, "Couldn’t read Keychain key"),
                      (errSecUserCanceled, "Keychain access denied"), (errSecAuthFailed, "Keychain access denied")])
    func aTestThatCannotReadTheKeyCostsNothing(_ status: OSStatus, _ reason: String) async {
        let h = liveHarness(refusing: status)
        #expect(await h.service.sendTest() == .failed(reason: reason))
        #expect(h.keychain.reads == 1)
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.requestsToday == 0)
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func aRefusedReadIsNotAskedAgain(_ status: OSStatus) async {
        let h = liveHarness(refusing: status)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        h.clock.advance(3600)
        await h.prompt("prompt two about the island hover")
        await h.prompt("prompt three about the island hover")
        #expect(h.keychain.reads == 1)
        #expect(h.service.requestsToday == 0)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func aLockedKeychainIsAskedAgain() async {
        let h = liveHarness(refusing: errSecInteractionNotAllowed)
        h.start()
        await h.prompt("prompt one about the island hover")
        await h.prompt("prompt two about the island hover")
        #expect(h.keychain.reads == 2)
        #expect(h.service.settingsState.problem == nil)
    }

    @Test(arguments: ["a new key", "another model", "another source", "a passing test"])
    func aRefusalClearsLikeTheOtherStops(_ change: String) async {
        let h = liveHarness(refusing: errSecUserCanceled)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        h.keychain.locked = false
        switch change {
        case "a new key":
            h.clipboardText = fakeKey()
            #expect(h.service.pasteKey())
            h.service.select(.claudeAPI)
        case "another model":
            h.service.setModel("claude-sonnet-5-5")
        case "another source":
            h.service.select(.onDevice)
            h.service.select(.claudeAPI)
        default:
            #expect(await h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        }
        await h.service.settled()
        #expect(h.service.settingsState.problem == nil)
        await h.prompt("prompt two about the island hover")
        #expect(h.title() == "Speed up island hover")
    }

    @Test(arguments: ["two titles", "two titles, then the Model page", "the Model page, then two titles"])
    func aRefusalIsMetByOneReadHoweverManyWereAboutToRead(_ order: String) async {
        let h = liveHarness(refusing: errSecUserCanceled)
        h.start("a")
        h.start("b")
        if order.hasPrefix("the Model page") { h.service.startLoadingModels() }
        submit(h, "a")
        submit(h, "b")
        if order.hasSuffix("the Model page") { h.service.startLoadingModels() }
        await h.service.settled()
        #expect(h.keychain.reads == 1)
        #expect(h.service.requestsToday == 0)
        #expect(h.transport.requests.isEmpty)
        #expect(await h.service.sendTest() == .failed(reason: "Keychain access denied"))
        #expect(h.keychain.reads == 2, "a click asks once more")
    }

    @Test func aKeyAllowedDuringATestThatFailsEndsTheStopAndTheFooter() async {
        let h = liveHarness(refusing: errSecUserCanceled)
        h.transport.use { _ in (500, Data()) }
        await h.service.loadModels()
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelKeyDeniedFooter)
        h.keychain.locked = false
        #expect(await h.service.sendTest() == .failed(reason: "Server error"))
        #expect(h.service.settingsState.problem == nil)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelFooter)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
    }

    @Test func aPassingTestKeepsARefusalMetWhileItWasOut() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start()
        h.transport.whileOut {
            h.keychain.locked = true
            h.keychain.error = KeychainError.status(errSecUserCanceled)
            await h.prompt("prompt one about the island hover")
        }
        #expect(await h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        #expect(h.keychain.reads == 2, "the test's read and the title's")
        await h.prompt("prompt two about the island hover")
        #expect(h.keychain.reads == 2, "only a click reads again")
        #expect(h.transport.requests.count == 1)
    }

    @Test func aPassingTestClearsAnotherStopMetWhileItWasOut() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start()
        h.transport.whileOut {
            h.transport.use { _ in (404, Data()) }
            await h.prompt("prompt one about the island hover")
            #expect(h.service.settingsState.problem == .modelNotFound)
        }
        #expect(await h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(h.service.settingsState.problem == nil)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        await h.prompt("prompt two about the island hover")
        #expect(h.title() == "Speed up island hover")
    }

    @Test func waitingPromptsAndARefusedReadTakeNoAttempt() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        for id in ["a", "b"] {
            h.start(id)
            submit(h, id)
        }
        await h.classifier.waitForRequests(2)
        h.start("c")
        for n in 1...3 {
            h.ingest("UserPromptSubmit", session: "c", extra: ["prompt": "waiting prompt \(n) for session c about the hover"])
        }
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(errSecUserCanceled)
        h.classifier.releaseOldest(.success(""))
        h.classifier.releaseOldest(.success(""))
        await h.service.settled()
        #expect(h.keychain.reads == 3)
        #expect(requests(h, from: "c") == 0)
        #expect(h.service.requestsToday == 2)
        h.keychain.locked = false
        h.classifier.respond { _ in .reply("") }
        h.service.setModel("claude-sonnet-5-5")
        await spendAttempts(h, "c")
        await h.prompt("prompt 4 for session c about the island hover", session: "c")
        #expect(requests(h, from: "c") == 3)
    }

    @Test func threeUnreadableReadsPauseAndTheJobsNeverSentKeepTheirAttempts() async {
        let h = Harness()
        h.keychain.locked = true
        let ids = ["a", "b", "c", "d", "e"]
        for id in ids { h.start(id) }
        for id in ids { submit(h, id) }
        await h.service.settled()
        #expect(h.keychain.reads == 3, "the pause stops a job already started as well as one still waiting")
        #expect(h.classifier.requests.isEmpty)
        #expect(h.service.requestsToday == 0)
        #expect(h.service.settingsState.problem == .keyUnreadable)
        h.keychain.locked = false
        h.clock.advance(5 * 60 + 1)
        h.classifier.respond { _ in .reply("") }
        for id in ["d", "e"] {
            await spendAttempts(h, id)
            #expect(requests(h, from: id) == 3, "\(id)")
        }
    }

    @Test func aJobThePauseDroppedTookNoAttempt() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        for id in ["a", "b", "c", "d", "e"] {
            h.start(id)
            submit(h, id)
        }
        // Each failure lets the next one out; the third pauses while e still waits.
        for sent in 2...4 {
            await h.classifier.waitForRequests(sent)
            h.classifier.releaseOldest(.failure(.transport))
        }
        h.classifier.releaseOldest(.failure(.transport))
        await h.service.settled()
        #expect(requests(h, from: "e") == 0)
        h.clock.advance(5 * 60 + 1)
        h.classifier.respond { _ in .reply("") }
        await spendAttempts(h, "e")
        #expect(requests(h, from: "e") == 3)
    }

    @Test func requestsStartedTogetherDoNotTakeAFourthAttempt() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("") }
        h.start()
        for n in 1...2 { await h.prompt("prompt \(n) about the island hover") }
        // Both of these are started before either has been sent.
        for n in 3...4 { h.ingest("UserPromptSubmit", extra: ["prompt": "prompt \(n) about the island hover"]) }
        await h.service.settled()
        #expect(h.classifier.requests.count == 3)
        #expect(h.service.requestsToday == 3)
    }

    @Test(arguments: [SmartFailure.keyRejected, .modelNotFound])
    func aReplyToATitleAlreadySentDoesNotReplaceARefusal(_ late: SmartFailure) async throws {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start("a")
        h.start("b")
        submit(h, "a")
        await h.classifier.waitForRequests(1)
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(errSecUserCanceled)
        submit(h, "b")
        try await mainActorWait { h.service.runningCount == 1 }
        h.classifier.releaseOldest(.failure(late))
        await h.service.settled()
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        let reads = h.keychain.reads
        await h.service.loadModels()
        #expect(h.keychain.reads == reads)
    }

    @Test func aRejectedListAlreadyAskedForDoesNotReplaceARefusal() async {
        let h = Harness()
        h.transport.use { _ in (401, Data()) }
        h.start()
        h.transport.whileOut {
            h.keychain.locked = true
            h.keychain.error = KeychainError.status(errSecUserCanceled)
            submit(h, "a")
            await h.service.settled()
        }
        await h.service.loadModels()
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        let reads = h.keychain.reads
        h.clock.advance(3600)
        await h.service.loadModels()
        #expect(h.keychain.reads == reads)
    }

    @Test func aSessionThatEndedWhileItsTitleWaitedSendsNothing() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        for id in ["a", "b", "c"] {
            h.start(id)
            submit(h, id)
        }
        await h.classifier.waitForRequests(2)
        #expect(h.service.waitingCount == 1)
        h.ingest("SessionEnd", session: "c")
        h.service.sessionEnded("c")
        h.classifier.respond { _ in .reply("") }
        h.classifier.releaseOldest(.success(""))
        h.classifier.releaseOldest(.success(""))
        await h.service.settled()
        #expect(requests(h, from: "c") == 0)
        #expect(h.service.requestsToday == 2)
        h.start("c")
        await spendAttempts(h, "c")
        await h.prompt("prompt 4 for session c about the island hover", session: "c")
        #expect(requests(h, from: "c") == 3)
    }

    @Test func aGoodReadLeavesARejectedKeyStopped() async {
        let h = Harness()
        h.classifier.respond { _ in .fail(.keyRejected) }
        h.start()
        await h.prompt("prompt one about the island hover")
        h.classifier.respond { _ in .fail(.server) }
        #expect(await h.service.sendTest() == .failed(reason: "Server error"))
        #expect(h.keychain.reads == 2)
        #expect(h.service.settingsState.problem == .keyRejected)
    }

    @Test func aGoodReadDoesNotEndAPause() async {
        let h = Harness()
        h.classifier.respond { _ in .fail(.server) }
        h.transport.use { _ in (200, Data(#"{"data":[]}"#.utf8)) }
        for id in ["a", "b", "c", "d"] { h.start(id) }
        for id in ["a", "b", "c"] { await h.prompt("prompt for session \(id) about the island hover", session: id) }
        await h.service.loadModels()
        #expect(h.keychain.reads == 4)
        #expect(h.service.settingsState.problem == .notResponding)
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.classifier.requests.count == 3)
    }

    /// Three prompts in a row that cannot read the key start the pause.
    private func pauseOnAnUnreadableKey(_ h: Harness) async {
        h.keychain.locked = true
        for id in ["a", "b", "c"] {
            h.start(id)
            await h.prompt("prompt for session \(id) about the island hover", session: id)
        }
        #expect(h.service.settingsState.problem == .keyUnreadable)
    }

    @Test func aModelListReadEndsThePauseOfAnUnreadableKey() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in (200, Data(#"{"data":[]}"#.utf8)) }
        await pauseOnAnUnreadableKey(h)
        h.keychain.locked = false
        await h.service.loadModels()
        #expect(h.service.settingsState.problem == nil)
        #expect(h.transport.requests.count == 1, "the list only: no earlier prompt is sent again")
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start("d")
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.transport.requests.count == 2)
        #expect(h.title("d") == "Speed up island hover")
    }

    @Test func aFailedTestThatReadTheKeyEndsThePauseOfAnUnreadableKey() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        await pauseOnAnUnreadableKey(h)
        h.keychain.locked = false
        #expect(await h.service.sendTest() == .failed(reason: "Server error"))
        #expect(h.service.settingsState.problem == nil)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start("d")
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.transport.requests.count == 2, "the test and the new prompt")
        #expect(h.title("d") == "Speed up island hover")
    }

    @Test(arguments: ["a model list load", "a test"])
    func aReadThatStillFailsLeavesThePauseOfAnUnreadableKey(_ reader: String) async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        await pauseOnAnUnreadableKey(h)
        let reads = h.keychain.reads
        if reader == "a test" {
            #expect(await h.service.sendTest() == .failed(reason: "Couldn’t read Keychain key"))
        } else {
            await h.service.loadModels()
        }
        #expect(h.keychain.reads == reads + 1)
        #expect(h.service.settingsState.problem == .keyUnreadable)
        // A prompt reads nothing while paused, so a key that has become readable goes unnoticed.
        h.keychain.locked = false
        h.start("d")
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.settingsState.problem == .keyUnreadable)
    }

    @Test func atTheDailyCapTheKeyIsNotRead() async {
        let h = Harness(seed: { url in
            let file = SmartTitleFile(titles: [:], usage: .init(day: "1970-1-12", count: 499))
            try? JSONEncoder().encode(file).write(to: url)
        })
        h.classifier.respond { _ in .reply("") }
        h.start("a")
        h.start("b")
        submit(h, "a")
        submit(h, "b")
        await h.service.settled()
        #expect(h.keychain.reads == 1)
        #expect(h.service.requestsToday == 500)
        #expect(await h.service.sendTest() == .failed(reason: "Daily limit reached"))
        #expect(h.keychain.reads == 1)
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

    @Test func aKeyThatCannotBeReadPausesForFiveMinutesRatherThanStopping() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.keychain.locked = true
        for id in ["a", "b", "c", "d"] { h.start(id) }
        for id in ["a", "b"] { await h.prompt("prompt for session \(id) about the island hover", session: id) }
        #expect(h.service.settingsState.problem == nil, "two failures do not pause")
        await h.prompt("prompt for session c about the island hover", session: "c")
        #expect(h.service.settingsState.problem == .keyUnreadable)
        #expect(h.transport.requests.isEmpty)
        h.keychain.locked = false
        h.clock.advance(4 * 60)
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.transport.requests.isEmpty, "still paused")
        h.clock.advance(61)
        await h.prompt("a second prompt for session d about the island hover", session: "d")
        #expect(h.transport.requests.count == 1)
        #expect(h.title("d") == "Speed up island hover")
        #expect(h.service.settingsState.problem == nil)
    }

    @Test func aKeyThatIsGoneIsStillRejectedAndStays() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.secrets.data = nil
        h.start("a")
        await h.prompt("prompt one about the island hover", session: "a")
        #expect(h.service.settingsState.problem == .keyRejected)
        #expect(h.service.requestsToday == 0, "a missing key is not counted")
        #expect(h.transport.requests.isEmpty)
        #expect(h.file() == nil, "nothing was counted, so nothing was written")
        h.clock.advance(3600)
        #expect(h.service.settingsState.problem == .keyRejected)
    }

    @Test(arguments: [nil, "", "two words", "line\r\nbreak"])
    func aKeyThatCannotBeSentCostsNoAttempt(_ stored: String?) async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "") }
        h.secrets.data = stored.map { Data($0.utf8) }
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyRejected)
        #expect(h.service.requestsToday == 0)
        #expect(h.transport.requests.isEmpty)
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        h.service.select(.claudeAPI)
        for n in 2...5 { await h.prompt("prompt \(n) about the island hover") }
        #expect(h.transport.requests.count == 3, "all three attempts were still there")
        #expect(h.service.requestsToday == 3)
    }

    @Test(arguments: [nil, "", "two words", "line\r\nbreak"])
    func aTestWithAKeyThatCannotBeSentSaysSoAndCostsNothing(_ stored: String?) async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.secrets.data = stored.map { Data($0.utf8) }
        #expect(await h.service.sendTest() == .failed(reason: "Key rejected"))
        #expect(h.service.settingsState.problem == .keyRejected)
        #expect(h.service.requestsToday == 0)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func theTestRowSaysTheKeyCouldNotBeRead() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.keychain.locked = true
        #expect(await h.service.sendTest() == .failed(reason: "Couldn’t read Keychain key"))
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.settingsState.problem == nil, "one failure is not a stop")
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

    @Test func activatingANewKeyClearsAHardStop() async {
        let h = Harness()
        failing(h, .keyRejected)
        h.start()
        await h.prompt("prompt one about the island hover")
        #expect(h.service.settingsState.problem == .keyRejected)
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        h.service.select(.claudeAPI)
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
        let scratch = TestEnv.temporaryDirectory.appendingPathComponent("smart-cmd-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let script = scratch.appendingPathComponent("classify.sh")
        try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let h = Harness(provider: .command, key: false)
        h.service.setCommand(script)
        h.service.select(.command)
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
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        await h.stop(closingMessage)
        #expect(h.title() != nil)
        #expect(h.store.sessions["a"]?.turnSummary != nil)
        #expect(FileManager.default.fileExists(atPath: h.cacheURL.path))
        var cleared = 0
        h.service.onCleared = { cleared += 1 }

        h.service.select(.off)
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.turnSummary == nil)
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

    @Test func aTurnLineInFlightWhenTheProviderGoesOffNeverLands() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        h.ingest("Stop", extra: ["last_assistant_message": closingMessage])
        await h.classifier.waitForRequests(2)
        h.service.select(.off)
        h.classifier.releaseOldest(.success("Speed up island hover"))
        h.classifier.releaseOldest(.success("Merge now, or wait for CI?"))
        await h.service.settled()
        #expect(h.store.sessions["a"]?.turnSummary == nil)
        #expect(h.title() == nil)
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
        let scratch = TestEnv.temporaryDirectory.appendingPathComponent("smart-cmd-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let script = scratch.appendingPathComponent("classify.sh")
        try? "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        h.service.setCommand(script)
        h.service.select(.command)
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
        #expect(h.prefs.provider == .off)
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
        #expect(h.service.settingsState.keySaveFailed)
        #expect(h.transport.requests.isEmpty && h.classifier.requests.isEmpty)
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

    @Test func aFailedKeyRemovalPausesTheAPIAndCanBeRetriedAfterRestart() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.secrets.failDelete = true
        h.service.removeKey()
        let service = h.rebuild(makeClassifier: SmartTextService.liveClassifier)
        let state = service.settingsState
        let row = SmartCopy.providerRows(state).first { $0.provider == .claudeAPI }
        #expect(state.hasKey && !state.isReady)
        #expect(row?.detail == SmartLine("Key still saved", .error))
        #expect(row?.setup?.action == .removeKey && row?.activation == nil)
        #expect(h.secrets.data != nil)
        service.select(.claudeAPI)
        await service.sendTest()
        await service.loadModels()
        #expect(h.transport.requests.isEmpty)

        h.secrets.failDelete = false
        service.removeKey()
        #expect(h.secrets.data == nil)
        #expect(!service.settingsState.hasKey && service.settingsState.keyUse == .allowed)
        #expect(h.prefs.provider == .claudeAPI)
    }

    @Test func aReplacementKeyStaysPausedAcrossRestartUntilExplicitlyActivated() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.service.removeKey()
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        #expect(h.prefs.provider == .claudeAPI)
        let service = h.rebuild(makeClassifier: SmartTextService.liveClassifier)
        #expect(service.settingsState.hasKey && !service.settingsState.isReady)
        service.startTest()
        await service.loadModels()
        await service.settled()
        #expect(h.transport.requests.isEmpty)

        service.select(.claudeAPI)
        #expect(service.settingsState.isReady)
        #expect(h.transport.requests.isEmpty)
        await service.sendTest()
        #expect(h.transport.requests.map(\.httpMethod) == ["POST"])
    }

    @Test func aRequestOvertakenByANewKeyReadsNothingAndIsNotSent() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        var readsOnMainThread: [Bool] = []
        h.secrets.onLoad = { readsOnMainThread.append(Thread.isMainThread) }
        h.transport.use { _ in claudeReply("title", "Speed up island hover") }
        h.start()
        // Started, not yet run: the key is replaced first.
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        let replacement = fakeKey() + "x"
        h.clipboardText = replacement
        #expect(h.service.pasteKey())
        h.service.select(.claudeAPI)
        await h.service.settled()
        #expect(readsOnMainThread.isEmpty)
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.requestsToday == 0)

        #expect(await h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(readsOnMainThread == [true])
        #expect(h.transport.requests.count == 1)
        #expect(h.transport.requests.first?.value(forHTTPHeaderField: "x-api-key") == replacement)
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
        #expect(h.service.status == SmartLine("Key rejected", .error))
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.classifier.requests.isEmpty)
    }

    @Test func aKeyThatCannotBeReadFailsTheListWithoutRejectingTheKey() async {
        let h = Harness()
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(errSecInteractionNotAllowed)
        let changes = h.changes
        await h.service.loadModels()
        #expect(h.service.modelList == .keyUnavailable)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelKeyUnavailableFooter)
        #expect(h.changes > changes, "the page hears of it")
        #expect(h.service.settingsState.problem == nil)
        #expect(h.transport.requests.isEmpty)
        // Nothing reached the API, so the next visit asks without waiting ten minutes.
        h.keychain.locked = false
        await h.service.loadModels()
        #expect(h.transport.requests.count == 1)
        #expect(h.service.settingsState.otherModels.map(\.id) == ["claude-next-1"])
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed])
    func aRefusedReadOfTheListStopsUntilTheUserAsks(_ status: OSStatus) async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(status)
        await h.service.loadModels()
        #expect(h.service.modelList == .keyUnavailable)
        #expect(h.service.settingsState.problem == .keyAccessDenied)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelKeyDeniedFooter)
        // Later visits to the page read nothing, however long it has been.
        let reads = h.keychain.reads
        h.clock.advance(3600)
        await h.service.loadModels()
        await h.service.loadModels()
        #expect(h.keychain.reads == reads)
        // Only the click asks: a forced load reads nothing either.
        await h.service.loadModels(force: true)
        #expect(h.keychain.reads == reads)
        #expect(await h.service.sendTest() == .failed(reason: "Keychain access denied"))
        #expect(h.keychain.reads == reads + 1)
        #expect(h.transport.requests.isEmpty)
        #expect(h.service.requestsToday == 0)
    }

    @Test func aRefusalMetByARequestKeepsTheListFromAsking() async {
        let h = Harness(makeClassifier: SmartTextService.liveClassifier)
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(errSecUserCanceled)
        h.start()
        await h.prompt("prompt one about the island hover")
        let reads = h.keychain.reads
        await h.service.loadModels()
        #expect(h.keychain.reads == reads)
        #expect(h.transport.requests.isEmpty)
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelKeyDeniedFooter)
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecUserCanceled])
    func aChangedModelDropsTheKeyFooter(_ status: OSStatus) async {
        let h = Harness()
        h.keychain.locked = true
        h.keychain.error = KeychainError.status(status)
        await h.service.loadModels()
        #expect(SmartCopy.modelFooter(h.service.settingsState) != SmartCopy.modelFooter)
        h.service.setModel("claude-sonnet-5-5")
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelFooter)
        #expect(h.keychain.reads == 1)
    }

    @Test func aModelChosenWhileTheListLoadsAfterAnUnreadableReadAsksForItAgain() async {
        let h = Harness()
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        h.keychain.locked = true
        await h.service.loadModels()
        h.keychain.locked = false
        h.transport.whileOut { h.service.setModel("claude-sonnet-5-5") }
        await h.service.loadModels()
        #expect(SmartCopy.modelFooter(h.service.settingsState) == SmartCopy.modelFooter)
        await h.service.loadModels()
        #expect(h.transport.requests.count == 2)
        #expect(h.service.settingsState.otherModels.map(\.id) == ["claude-next-1"])
    }

    @Test func aKeyThatIsGoneLeavesTheListUnasked() async {
        let h = Harness()
        h.secrets.data = nil
        await h.service.loadModels()
        #expect(h.service.modelList == .notLoaded)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func nothingIsReadWhileTheSourceIsOffOrCustomOrKeyless() async {
        for harness in [Harness(provider: .off), Harness(provider: .command, key: false), Harness(provider: .claudeAPI, key: false)] {
            await harness.service.loadModels(force: true)
            #expect(harness.transport.requests.isEmpty)
        }
    }

    @Test func theModelListRequiresActivationAndAnExplicitLoad() async {
        let h = Harness(provider: .off, key: false)
        h.transport.use { [self] _ in list(["claude-next-1"]) }
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        await h.service.settled()
        await h.service.loadModels()
        #expect(h.transport.requests.isEmpty)
        h.service.select(.claudeAPI)
        await h.service.settled()
        #expect(h.transport.requests.isEmpty)
        await h.service.loadModels()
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
    private func executable(in directory: URL, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func savingACommandNeverStartsItAndAReplacementNeedsItsOwnActivation() async throws {
        let runner = FakeRunner()
        runner.use(commandReply("Speed up island hover"))
        let classifier: (SmartClassifierConfig) -> SmartClassifier? = { config in
            guard config.provider == .command, let file = config.commandPath else { return nil }
            return CommandClassifier(executable: URL(fileURLWithPath: file), model: nil, runner: runner, parentEnvironment: [:])
        }
        let h = Harness(provider: .off, key: false, makeClassifier: classifier)
        let original = try executable(in: h.directory, named: "original")
        let replacement = try executable(in: h.directory, named: "replacement")
        #expect(!h.service.setCommand(nil))
        #expect(h.prefs.commandPath == nil)
        #expect(h.service.setCommand(original))
        h.start()
        await h.prompt(firstPrompt)
        await h.service.sendTest()
        #expect(h.prefs.provider == .off && runner.started.isEmpty)
        let missing = h.directory.appendingPathComponent("missing")
        #expect(!h.service.setCommand(missing))
        h.service.select(.command)
        #expect(h.prefs.provider == .off && h.prefs.commandPath == original.path)
        #expect(h.service.setCommand(original))

        h.service.select(.command)
        #expect(runner.started.isEmpty)
        #expect(h.service.setCommand(replacement))
        #expect(h.prefs.provider == .command && runner.started.isEmpty)
        #expect(h.service.settingsState.pendingCommandStatus == .chosen(fileName: "replacement"))
        #expect(!h.service.setCommand(missing))
        #expect(h.service.settingsState.commandSetupFailure == .notFound(fileName: "missing"))
        h.service.select(.command)
        #expect(h.prefs.commandPath == original.path && h.prefs.pendingCommandPath == replacement.path)
        #expect(h.service.setCommand(replacement))
        let restarted = h.rebuild(makeClassifier: classifier)
        await restarted.sendTest()
        #expect(runner.started.map(\.executable) == [original])
        restarted.select(.command)
        #expect(runner.started.count == 1)
        await restarted.sendTest()
        #expect(runner.started.map(\.executable) == [original, replacement])
        #expect(restarted.settingsState.pendingCommandStatus == nil)
    }

    @Test func aSourceSwitchDropsOldResultsAndUnstartedTests() async {
        let h = Harness()
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.service.startTest()
        h.service.startLoadingModels()
        h.service.select(.onDevice)
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.prefs.provider == .onDevice)
        #expect(h.title() == nil && h.service.test == .idle)
        #expect(h.classifier.requests.count == 1 && h.transport.requests.isEmpty)
    }

    @Test func savingClaudeSetupKeepsAnActiveOnDeviceRequest() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.service.setModel("claude-opus-5-5")
        h.clipboardText = fakeKey()
        #expect(h.service.pasteKey())
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.prefs.provider == .onDevice)
        #expect(h.title() == "Speed up island hover")
        #expect(h.classifier.requests.count == 1 && h.transport.requests.isEmpty)
    }

    @Test(arguments: [OnDeviceStatus.notEligible, .needsMacOS26, .notInBuild])
    func anUnsupportedDeviceCannotActivateOnDevice(_ status: OnDeviceStatus) async {
        let model = FakeSystemModel(status: status)
        let h = Harness(provider: .off, key: false, makeClassifier: SmartTextService.liveClassifier, systemModel: model)
        h.service.select(.onDevice)
        h.start()
        await h.prompt(firstPrompt)
        await h.service.sendTest()
        #expect(h.prefs.provider == .off && model.calls.isEmpty)
        #expect(h.service.settingsState.onDeviceStatus == status)
    }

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
            h.service.select(.command)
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
        await h.stop(closingMessage)
        #expect(h.title() == nil)
        #expect(h.store.sessions["a"]?.turnSummary == nil)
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
                                  key: nil, http: http, onDeviceModel: FakeSystemModel())
        }
        #expect(SmartTextService.liveClassifier(config(.off)) == nil)
        #expect(SmartTextService.liveClassifier(config(.onDevice)) is OnDeviceClassifier)
        #expect(SmartTextService.liveClassifier(config(.command)) == nil)
        #expect(SmartTextService.liveClassifier(config(.claudeAPI)) is ClaudeClassifier)
        #expect(SmartTextService.liveClassifier(config(.command, path: "/tmp/x")) is CommandClassifier)
    }
}

// MARK: - On-Device

@Suite(.serialized) @MainActor struct SmartServiceOnDeviceTests {
    /// The real On-Device classifier over the fake system model: what the app builds, minus the live model.
    private func live(_ model: FakeSystemModel, provider: SmartProvider = .onDevice) -> Harness {
        Harness(provider: provider, key: false, makeClassifier: { SmartTextService.liveClassifier($0) }, systemModel: model)
    }

    @Test func aTitleIsWrittenByTheSystemModelAndNothingGoesToTheNetwork() async {
        let model = FakeSystemModel(reply: .text("Speed up island hover"))
        let h = live(model)
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == "Speed up island hover")
        #expect(model.calls.count == 1)
        #expect(model.calls.first?.instructions == OnDeviceClassifier.instructions)
        #expect(model.calls.first?.prompt.contains(firstPrompt) == true)
        #expect(h.service.requestsToday == 1)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func aReplyThatChattersInsteadOfNamingIsNotShownAndIsNotAFailure() async {
        let model = FakeSystemModel(reply: .text("Sure! Here's a title: Fix hover"))
        let h = live(model)
        h.start()
        await h.prompt(firstPrompt)
        #expect(h.title() == nil)
        #expect(model.calls.count == 1)
        #expect(h.service.settingsState.problem == nil)
    }

    @Test func aTurnLineIsNeverRequestedFromOnDevice() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        h.start("a")
        await h.prompt(firstPrompt, session: "a")
        h.start("c", agent: "claude")
        await h.prompt("fix the parser", session: "c", agent: "claude")
        await h.stop(closingMessage, session: "a")
        await h.stop(closingMessage, session: "c", agent: "claude")
        #expect(h.classifier.requests.map(\.task) == [.title], "only the title was asked")
        #expect(h.store.sessions["a"]?.turnSummary == nil && h.store.sessions["c"]?.turnSummary == nil)
        #expect(h.service.requestsToday == 1)
    }

    @Test func theSystemModelIsNeverGivenATurnLine() async {
        let model = FakeSystemModel(reply: .text("Merge now, or wait for CI?"))
        let h = live(model)
        h.start("c", agent: "claude")
        await h.prompt("fix the parser", session: "c", agent: "claude")
        await h.stop(closingMessage, session: "c", agent: "claude")
        #expect(model.calls.isEmpty)
        #expect(h.store.sessions["c"]?.turnSummary == nil)
    }

    @Test func aLineAnotherProviderCachedDoesNotAppearUnderOnDevice() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Merge now, or wait for CI?") }
        h.start("a", agent: "claude")
        await h.prompt("fix the parser", session: "a", agent: "claude")
        await h.stop(closingMessage, session: "a", agent: "claude")
        #expect(h.store.sessions["a"]?.turnSummary == "Merge now, or wait for CI?")
        h.service.select(.onDevice)
        h.start("b", agent: "claude")
        await h.prompt("fix the parser", session: "b", agent: "claude")
        await h.stop(closingMessage, session: "b", agent: "claude")
        #expect(h.store.sessions["b"]?.turnSummary == nil, "the same text would be a cache hit under the other provider")
        #expect(h.classifier.requests.count == 1)
    }

    @Test func theStatusTurningAvailableLetsTheNextPromptSendWithNoUserAction() async {
        let model = FakeSystemModel(status: .notReady)
        let h = live(model)
        h.start()
        await h.prompt("first words here about the hover feel")
        await h.prompt("second words here about the hover feel")
        #expect(model.calls.isEmpty && h.title() == nil)
        #expect(h.service.settingsState.onDeviceStatus == .notReady)
        let changes = h.changes
        model.set(.available)
        await h.prompt("third words here about the hover feel")
        #expect(model.calls.count == 1, "the waiting prompts used up no attempt")
        #expect(h.title() == "Speed up island hover")
        #expect(h.service.settingsState.onDeviceStatus == .available)
        #expect(h.changes > changes, "the page hears about it")
    }

    @Test func theStatusIsReadAtEverySendAndAtSettingsOpened() async {
        let model = FakeSystemModel(status: .appleIntelligenceOff)
        let h = live(model)
        h.start()
        var reads = model.statusReads
        for n in 1...3 {
            await h.prompt("prompt \(n) about the island hover feel")
            #expect(model.statusReads > reads, "prompt \(n)")
            reads = model.statusReads
        }
        model.set(.available)
        h.service.settingsOpened()
        #expect(h.service.settingsState.onDeviceStatus == .available)
        #expect(h.service.settingsState.isReady)
    }

    @Test(arguments: OnDeviceStatus.allCases)
    func aTitleIsSentOnlyWhileTheModelIsAvailable(_ status: OnDeviceStatus) async {
        let model = FakeSystemModel(status: status)
        let h = live(model)
        h.start()
        await h.prompt(firstPrompt)
        let ready = status == .available
        #expect(h.service.settingsState.isReady == ready)
        #expect(model.calls.count == (ready ? 1 : 0))
        #expect(h.service.requestsToday == (ready ? 1 : 0))
        #expect(h.title() == (ready ? "Speed up island hover" : nil))
    }

    @Test func offBuildsNothingAndNeverAsksTheSystemModel() async {
        let model = FakeSystemModel()
        var built = 0
        let h = Harness(provider: .off, key: false, makeClassifier: { _ in built += 1; return nil }, systemModel: model)
        h.start()
        await h.prompt(firstPrompt)
        await h.stop(closingMessage)
        #expect(built == 0 && model.statusReads == 0 && model.calls.isEmpty)
        #expect(h.service.settingsState.onDeviceStatus == .available, "the stored default, not a reading")
    }

    @Test func theTestRequestGoesThroughTheModelAndCountsTowardToday() async {
        let model = FakeSystemModel(reply: .text("Speed up island hover"))
        let h = live(model)
        let result = await h.service.sendTest()
        #expect(result == .passed(title: "Speed up island hover", seconds: 0))
        #expect(model.calls.count == 1)
        #expect(model.calls.first?.prompt.hasPrefix("First request: can you look at why the island takes a moment") == true)
        #expect(h.service.requestsToday == 1)
    }

    @Test(arguments: [
        (OnDeviceReply.text("Sure! Here's a title: Fix hover"), "Answer wasn't a title"),
        (.text("Fix the hover delay and close animation timing very much"), "Answer over 60 characters or 8 words"),
        (.text(""), "Reply was empty"),
        (.failed(.guardrail), "Reply was empty"),
        (.failed(.rateLimited), "Rate limited"),
        (.failed(.assetsUnavailable), "Model assets unavailable"),
    ])
    func aTestThatDoesNotProduceATitleSaysWhy(_ reply: OnDeviceReply, _ reason: String) async {
        let h = live(FakeSystemModel(reply: reply))
        #expect(await h.service.sendTest() == .failed(reason: reason))
    }

    @Test func aTestIsRefusedUntilTheModelIsAvailableAndTimesOutAfterTenSeconds() async {
        let model = FakeSystemModel(status: .notReady)
        let h = live(model)
        #expect(await h.service.sendTest() == .idle)
        #expect(model.calls.isEmpty && h.service.requestsToday == 0)
        let fake = Harness(provider: .onDevice, key: false)
        fake.classifier.respond { _ in .fail(.timedOut) }
        #expect(await fake.service.sendTest() == .failed(reason: "Timed out after 10 s"))
    }

    @Test func theSystemModelAnswersOneRequestAtATime() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .hold }
        for id in ["a", "b"] {
            h.start(id)
            h.ingest("UserPromptSubmit", session: id, extra: ["prompt": "prompt for session \(id) about the island"])
        }
        await h.classifier.waitForRequests(1)
        #expect(h.service.runningCount == 1 && h.service.waitingCount == 1)
        h.classifier.releaseOldest(.success("First title here"))
        await h.classifier.waitForRequests(2)
        #expect(h.classifier.requests.count == 2)
        h.classifier.releaseOldest(.success("Second title here"))
        await h.service.settled()
        #expect(h.service.runningCount == 0 && h.service.waitingCount == 0)
    }

    @Test func aRateLimitedModelMeetsTheBreakerAndRecovers() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .fail(.rateLimited) }
        for id in ["a", "b", "c"] {
            h.start(id)
            await h.prompt("prompt for session \(id) about the island hover", session: id)
        }
        #expect(h.classifier.requests.count == 3)
        #expect(h.service.status == SmartLine("Not responding", .error))
        #expect(SmartCopy.activeSource(h.service.settingsState) == "On-Device is paused · Not responding")
        h.start("d")
        await h.prompt("prompt for session d about the island hover", session: "d")
        #expect(h.classifier.requests.count == 3, "paused")
        h.clock.advance(301)
        h.classifier.respond { _ in .reply("Speed up island hover") }
        await h.prompt("a second prompt for session d about the island hover", session: "d")
        #expect(h.title("d") == "Speed up island hover")
        #expect(h.service.status == SmartLine("On-Device"))
    }

    @Test func aTestWaitsForTheModelsOneSlotInsteadOfCollidingWithATitle() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        h.service.startTest()
        // `.running` is set just before the test asks for the slot, in the same step: once it shows, the
        // test is parked on the slot, or it is not waiting at all.
        while h.service.test != .running { await Task.yield() }
        #expect(h.service.testWaitsForSlot, "the model is busy with the title, so the test waits")
        #expect(h.classifier.requests.count == 1)
        #expect(h.service.test == .running && h.service.runningCount == 1)
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.classifier.waitForRequests(2)
        h.classifier.releaseOldest(.success("Speed up hover"))
        await h.service.settled()
        #expect(h.service.test == .passed(title: "Speed up hover", seconds: 0))
        #expect(h.service.runningCount == 0)
        #expect(h.service.settingsState.problem == nil, "no rate-limit failure was provoked")
    }

    @Test func aTestVoidedWhileItWaitsForTheSlotUsesNoneOfToday() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .hold }
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        await h.classifier.waitForRequests(1)
        #expect(h.service.requestsToday == 1)
        h.service.startTest()
        while h.service.test != .running { await Task.yield() }
        #expect(h.service.testWaitsForSlot)
        h.service.select(.off)
        #expect(h.service.test == .idle, "switching the source voids the test")
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.classifier.requests.count == 1, "the test was never sent")
        #expect(h.service.requestsToday == 1, "so it was never counted")
        #expect(h.service.test == .idle && h.service.runningCount == 0)
    }

    @Test func aTitleWaitsWhileATestHoldsTheSlot() async {
        let h = Harness(provider: .onDevice, key: false)
        h.classifier.respond { _ in .hold }
        h.service.startTest()
        await h.classifier.waitForRequests(1)
        h.start()
        h.ingest("UserPromptSubmit", extra: ["prompt": firstPrompt])
        #expect(h.service.runningCount == 1 && h.service.waitingCount == 1 && h.classifier.requests.count == 1)
        h.classifier.releaseOldest(.success("Speed up hover"))
        await h.classifier.waitForRequests(2)
        h.classifier.releaseOldest(.success("Speed up island hover"))
        await h.service.settled()
        #expect(h.title() == "Speed up island hover" && h.service.runningCount == 0)
    }

    @Test func aTestForAnotherProviderNeverAsksTheSystemModel() async {
        let h = Harness()
        h.classifier.respond { _ in .reply("Speed up island hover") }
        #expect(await h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(h.systemModel.statusReads == 0)
    }

    @Test func theStatusIsReadWhenTheServiceStarts() {
        let model = FakeSystemModel(status: .notReady)
        let h = Harness(provider: .onDevice, key: false, systemModel: model)
        #expect(h.service.status == SmartLine("Model not ready", .warning))
        model.set(.available)
        let again = h.rebuild()
        #expect(again.status == SmartLine("On-Device"))
    }
}

// MARK: - The breaker for a Custom Command

@Suite(.serialized) @MainActor struct SmartServiceBreakerTests {
    private final class Script {
        var title: Behaviour = .reply("Speed up island hover")
        var turn: Behaviour = .reply("Merge now, or wait for CI?")
    }

    @MainActor private struct Rig {
        let h: Harness
        /// The path the user chose: the file, or a link to `target`.
        let file: URL
        let target: URL
        let script: Script

        var refused: SmartTask? { h.service.settingsState.refusedTask }
        var turnRequests: Int { h.classifier.requests.filter { $0.task == .turnSummary }.count }
        var titleRequests: Int { h.classifier.requests.filter { $0.task == .title }.count }
        var commandDetail: SmartLine? {
            SmartCopy.providerRows(h.service.settingsState).first { $0.provider == .command }?.detail
        }

        /// A new Codex session's first prompt: one title request.
        func title(_ n: Int) async {
            let id = "t\(n)"
            h.start(id)
            await h.prompt("prompt \(n) about the island hover feel", session: id)
        }

        /// A Claude session's finished turn: one turn-line request (a Claude session is never titled).
        func turn(_ n: Int) async {
            let id = "c\(n)"
            h.start(id, agent: "claude")
            await h.prompt("fix the parser \(n)", session: id, agent: "claude")
            await h.stop("\(closingMessage) Variant \(n).", session: id, agent: "claude")
        }
    }

    private func rig(provider: SmartProvider = .command, symlink: Bool = false) throws -> Rig {
        let h = Harness(provider: provider, key: provider == .claudeAPI)
        let script = Script()
        h.classifier.respond { [script] request in request.task == .title ? script.title : script.turn }
        let directory = h.directory.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("classify.sh")
        try "#!/bin/sh\nexit 0\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        var file = target
        if symlink {
            file = directory.appendingPathComponent("classify-link")
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        }
        if provider == .command {
            h.service.setCommand(file)
            h.service.select(.command)
        }
        return Rig(h: h, file: file, target: target, script: script)
    }

    private func touch(_ url: URL, day: Double = 1) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: day * 86_400)], ofItemAtPath: url.path)
    }

    /// A Claude session's turn whose request is held; returns once the classifier has it.
    private func holdTurn(_ r: Rig, _ n: Int) async {
        let before = r.h.classifier.requests.count
        let id = "c\(n)"
        r.h.start(id, agent: "claude")
        r.h.ingest("UserPromptSubmit", session: id, agent: "claude", extra: ["prompt": "fix the parser \(n)"])
        r.h.ingest("Stop", session: id, agent: "claude", extra: ["last_assistant_message": "\(closingMessage) Variant \(n)."])
        await r.h.classifier.waitForRequests(before + 1)
    }

    /// Three turn failures with a title request that worked in between.
    private func refuseTurnLines(_ r: Rig) async {
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        await r.title(2)
        await r.turn(3)
    }

    @Test func threeFailuresOnTurnLinesWithATitleWorkingBetweenStopTurnLinesOnly() async throws {
        let r = try rig()
        await refuseTurnLines(r)
        #expect(r.turnRequests == 3 && r.refused == .turnSummary)
        #expect(r.commandDetail == SmartLine("classify.sh · titles only"))
        #expect(r.h.service.status == SmartLine("Custom"), "no dot, no problem")
        #expect(r.h.service.settingsState.problem == nil, "the run of failures was broken by the titles")
        let spent = r.h.service.requestsToday
        await r.turn(4)
        #expect(r.turnRequests == 3, "a stopped turn line is not sent")
        #expect(r.h.service.requestsToday == spent, "and uses none of the daily cap")
        let titles = r.titleRequests
        await r.title(3)
        #expect(r.titleRequests == titles + 1 && r.h.title("t3") == "Speed up island hover", "titles go on")
    }

    @Test func aTouchedCommandFileGivesTurnLinesAnotherChance() async throws {
        let r = try rig()
        await refuseTurnLines(r)
        await r.turn(4)
        #expect(r.turnRequests == 3 && r.refused == .turnSummary, "an untouched file stays refused")
        try touch(r.file)
        r.script.turn = .reply("Merge now, or wait for CI?")
        await r.turn(5)
        #expect(r.turnRequests == 4, "the next send looks at the file")
        #expect(r.refused == nil && r.commandDetail == SmartLine("classify.sh"))
        #expect(r.h.store.sessions["c5"]?.turnSummary == "Merge now, or wait for CI?")
    }

    @Test func aNewServiceStartsWithNothingRefused() async throws {
        let r = try rig()
        await refuseTurnLines(r)
        let again = r.h.rebuild()
        #expect(again.settingsState.refusedTask == nil)
        r.script.turn = .reply("Merge now, or wait for CI?")
        r.h.start("c9", agent: "claude")
        r.h.ingest("UserPromptSubmit", session: "c9", agent: "claude", extra: ["prompt": "fix the parser 9"])
        r.h.ingest("Stop", session: "c9", agent: "claude", extra: ["last_assistant_message": closingMessage + " Nine."])
        await again.settled()
        #expect(r.turnRequests == 4)
    }

    @Test(arguments: ["a round trip through another provider", "the command's model text", "choosing the same file again"])
    func aChangeOfProviderOrOfSettingsGivesTurnLinesAnotherChance(_ change: String) async throws {
        let r = try rig()
        await refuseTurnLines(r)
        switch change {
        case "the command's model text": r.h.service.setCommandModel("llama3.2")
        case "choosing the same file again":
            r.h.service.setCommand(r.file)
            r.h.service.select(.command)
        default:
            r.h.service.select(.off)
            r.h.service.select(.command)
        }
        #expect(r.refused == nil, "\(change)")
        r.script.turn = .reply("Merge now, or wait for CI?")
        await r.turn(4)
        #expect(r.turnRequests == 4)
    }

    @Test func aPauseEndsThePartialRunOfEachTask() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        r.script.title = .fail(.timedOut)
        await r.title(2)
        await r.title(3)
        #expect(r.h.service.status == SmartLine("Not responding", .error))
        r.h.clock.advance(301)
        r.script.title = .reply("Speed up island hover")
        await r.turn(3)
        #expect(r.refused == nil, "the two failures before the pause are not the third failure")
        #expect(r.turnRequests == 3)
    }

    @Test func aPassingTestEndsThePartialRunOfEachTask() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        #expect(await r.h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        await r.turn(3)
        #expect(r.refused == nil)
    }

    @Test func aFileEditedBetweenTwoFailuresStartsTheRunOver() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        try touch(r.file)
        await r.turn(3)
        #expect(r.refused == nil)
        await r.turn(4)
        await r.turn(5)
        #expect(r.refused == nil, "three failures need a title that worked since the first one, on this version")
    }

    @Test func aFileEditedWhileARequestRunsMakesItsFailureCountForNothing() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        r.script.turn = .hold
        await holdTurn(r, 3)
        try touch(r.file)
        r.h.classifier.releaseOldest(.failure(.commandFailed))
        await r.h.service.settled()
        #expect(r.refused == nil, "the failure came from the old file")
    }

    @Test func aRefusalIsLiftedForAnOpenPageAndAPassingTest() async throws {
        let r = try rig()
        await refuseTurnLines(r)
        try touch(r.file)
        let changes = r.h.changes
        r.h.service.settingsOpened()
        #expect(r.refused == nil && r.h.changes > changes)

        let again = try rig()
        await refuseTurnLines(again)
        try touch(again.file)
        #expect(await again.h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(again.refused == nil, "the test looked at the file")
    }

    @Test func editingTheFileBehindALinkLiftsTheRefusal() async throws {
        let r = try rig(symlink: true)
        await refuseTurnLines(r)
        await r.turn(4)
        #expect(r.refused == .turnSummary && r.turnRequests == 3)
        try touch(r.target)
        r.script.turn = .reply("Merge now, or wait for CI?")
        await r.turn(5)
        #expect(r.refused == nil && r.turnRequests == 4, "a link's own date never changes when its file does")
    }

    @Test func pointingTheLinkAtAnotherFileLiftsTheRefusal() async throws {
        let r = try rig(symlink: true)
        await refuseTurnLines(r)
        let other = r.target.deletingLastPathComponent().appendingPathComponent("other.sh")
        try "#!/bin/sh\nexit 0\n".write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.path)
        try FileManager.default.removeItem(at: r.file)
        try FileManager.default.createSymbolicLink(at: r.file, withDestinationURL: other)
        r.script.turn = .reply("Merge now, or wait for CI?")
        await r.turn(4)
        #expect(r.refused == nil && r.turnRequests == 4)
    }

    @Test func aPassingTestIsNotATitleSuccessAndClearsNoRefusal() async throws {
        let r = try rig()
        // Turn failures with only a passing test between: nothing is refused.
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        #expect(await r.h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        await r.turn(2)
        await r.turn(3)
        #expect(r.refused == nil, "a test is not a request of the other task")
        // And once a real refusal stands, a passing test does not lift it.
        let again = try rig()
        await refuseTurnLines(again)
        #expect(await again.h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        #expect(again.refused == .turnSummary)
        await again.turn(4)
        #expect(again.turnRequests == 3)
    }

    @Test func titleOkTurnFailTitleFailTurnFailBothRefusesAndPauses() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        r.script.title = .fail(.commandFailed)
        await r.title(2)
        await r.turn(3)
        #expect(r.refused == .turnSummary)
        #expect(r.h.service.settingsState.problem == .notResponding)
        #expect(r.h.service.status == SmartLine("Not responding", .error), "the root shows the pause")
        r.h.clock.advance(301)
        r.script.title = .reply("Speed up island hover")
        await r.title(3)
        #expect(r.h.title("t3") == "Speed up island hover", "the pause ended")
        await r.turn(4)
        #expect(r.turnRequests == 3, "the refusal did not")
        #expect(r.h.service.status == SmartLine("Custom"))
    }

    @Test func aCommandFailingBothTasksPausesAndIsNeverRefused() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandFailed)
        r.script.title = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        #expect(r.h.service.status == SmartLine("Not responding", .error))
        #expect(r.refused == nil)
        r.h.clock.advance(301)
        await r.title(2)
        await r.turn(3)
        await r.title(3)
        #expect(r.h.service.status == SmartLine("Not responding", .error), "paused again")
        #expect(r.refused == nil && r.commandDetail == SmartLine("classify.sh"))
    }

    @Test func failuresThatAreNotTheCommandSayingNoNeverRefuseATask() async throws {
        let r = try rig()
        r.script.turn = .fail(.timedOut)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        await r.title(2)
        await r.turn(3)
        #expect(r.refused == nil && r.turnRequests == 3)
        await r.turn(4)
        #expect(r.turnRequests == 4)
    }

    @Test func aCommandsErrorTextCountsLikeAFailedRun() async throws {
        let r = try rig()
        r.script.turn = .fail(.commandError("no such task"))
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        await r.turn(3)
        #expect(r.refused == .turnSummary)
    }

    @Test func aCommandThatKeepsFailingTitlesIsAskedForTurnLinesOnly() async throws {
        let r = try rig()
        r.script.title = .fail(.commandFailed)
        await r.title(1)
        await r.turn(1)
        await r.title(2)
        await r.turn(2)
        await r.title(3)
        #expect(r.refused == .title)
        #expect(r.commandDetail == SmartLine("classify.sh · turn lines only"))
        let titles = r.titleRequests
        await r.title(4)
        #expect(r.titleRequests == titles, "no title is asked")
        await r.turn(5)
        #expect(r.turnRequests == 3 && r.h.store.sessions["c5"]?.turnSummary == "Merge now, or wait for CI?")
    }

    @Test func theRefusalBelongsToTheCustomCommandAlone() async throws {
        let r = try rig(provider: .claudeAPI)
        r.script.turn = .fail(.commandFailed)
        await r.turn(1)
        await r.title(1)
        await r.turn(2)
        await r.title(2)
        await r.turn(3)
        #expect(r.refused == nil)
    }

    @Test func threeTimeoutsPauseForFiveMinutesThenResume() async throws {
        let r = try rig()
        r.script.title = .fail(.timedOut)
        for n in 1...3 { await r.title(n) }
        #expect(r.h.service.status == SmartLine("Not responding", .error))
        await r.title(4)
        #expect(r.titleRequests == 3)
        r.h.clock.advance(4 * 60)
        await r.title(5)
        #expect(r.titleRequests == 3, "still paused")
        r.h.clock.advance(61)
        r.script.title = .reply("Speed up island hover")
        await r.title(6)
        #expect(r.titleRequests == 4 && r.h.title("t6") == "Speed up island hover")
        #expect(r.h.service.status == SmartLine("Custom"))
    }

    @Test func aFailedTestCountsTowardTheRunAndAPassResetsIt() async throws {
        let r = try rig()
        r.script.title = .fail(.timedOut)
        await r.title(1)
        await r.title(2)
        #expect(r.h.service.settingsState.problem == nil)
        #expect(await r.h.service.sendTest() == .failed(reason: "Timed out after 20 s"))
        #expect(r.h.service.status == SmartLine("Not responding", .error), "two failures and a failed test make three")

        let clean = try rig()
        clean.script.title = .fail(.timedOut)
        await clean.title(1)
        await clean.title(2)
        clean.script.title = .reply("Speed up island hover")
        #expect(await clean.h.service.sendTest() == .passed(title: "Speed up island hover", seconds: 0))
        clean.script.title = .fail(.timedOut)
        await clean.title(3)
        #expect(clean.h.service.settingsState.problem == nil, "the pass began a new run")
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
