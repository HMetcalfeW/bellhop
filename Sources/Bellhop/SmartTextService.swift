import AppKit
import Foundation

// The smart text service: it watches live session events, decides when a title or a finished-turn
// line is worth a request, runs the request through the chosen provider under the limits, and
// writes the result back to the store. It owns the cache, the daily counter, the breaker and the
// hard stops.
//
// Nothing here reads the clock, the Keychain or the network directly: the clock, the secret store,
// the transport, the classifier factory, the system model, the clipboard and the delayed call are
// all injected, so a test drives every rule without waiting. Nothing here logs or stores a prompt, a reply or a key.

/// What the live classifier is built from, read from the preferences at the moment a request starts.
struct SmartClassifierConfig {
    let provider: SmartProvider
    let model: String
    let commandPath: String?
    let commandModel: String
    let key: String?
    let http: SmartHTTP
    let onDeviceModel: OnDeviceModel
}

/// The clipboard, as far as "Paste Key" needs it: read once on the click, then cleared if it still
/// holds the same text.
struct SmartClipboard {
    var read: () -> String?
    var clearIfHolding: (String) -> Void

    static let live = SmartClipboard(
        read: { NSPasteboard.general.string(forType: .string) },
        clearIfHolding: { text in
            guard NSPasteboard.general.string(forType: .string) == text else { return }
            NSPasteboard.general.clearContents()
        })
}

/// The newest `capacity` results, keyed by a request's cache key. Held in memory only.
struct SmartTextCache {
    let capacity: Int
    private var values: [String: String] = [:]
    private var order: [String] = []

    init(capacity: Int) { self.capacity = capacity }

    var count: Int { values.count }

    func value(for key: String) -> String? { values[key] }

    mutating func store(_ text: String, for key: String) {
        if values[key] != nil { order.removeAll { $0 == key } }
        values[key] = text
        order.append(key)
        while order.count > capacity { values.removeValue(forKey: order.removeFirst()) }
    }

    mutating func removeAll() {
        values = [:]
        order = []
    }
}

/// `smart-titles.json`: titles and counters, never prompts. Written atomically with mode 0600.
struct SmartTitleFile: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var title: String
        /// Seconds since 1970 when the title was written or last re-checked.
        var at: Double
        /// Prompts that have arrived since `at`.
        var prompts: Int
    }

    struct Usage: Codable, Equatable {
        var day: String
        var count: Int
    }

    static let version = 1

    var version = SmartTitleFile.version
    var titles: [String: Entry] = [:]
    var usage = Usage(day: "", count: 0)
}

@MainActor
final class SmartTextService {
    // MARK: Limits

    static let maxConcurrent = 2
    /// The system model answers one request at a time; a second is a rate-limit error.
    static let onDeviceConcurrent = 1
    static let maxWaiting = 8
    static let dailyCap = SmartSettingsState.dailyCap
    static let breakerFailures = 3
    static let breakerPause: TimeInterval = 300
    static let maxTitleAttempts = 3
    static let retitlePrompts = 5
    static let retitleInterval: TimeInterval = 600
    /// A last message is summarised only when it is longer than this.
    static let summaryMinimum = 64
    static let cacheCapacity = 200
    static let storedTitles = 300
    static let titleLifetime: TimeInterval = 14 * 86_400
    static let modelListInterval: TimeInterval = 600
    /// How long "No key on the clipboard" stays on the page.
    static let noticeSeconds: TimeInterval = 4

    // MARK: Seams

    private let store: SessionStore
    private let prefs: SmartPrefs
    private let secrets: SecretStore
    private let http: SmartHTTP
    private let cacheURL: URL
    private let clock: () -> Date
    private let calendar: Calendar
    private let clipboard: SmartClipboard
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let makeClassifier: (SmartClassifierConfig) -> SmartClassifier?
    private let onDeviceModel: OnDeviceModel

    /// Called after anything the settings pages draw changed.
    var onChange: (() -> Void)?
    /// Called after the smart text was cleared (the provider went Off), so Recents can drop smart titles.
    var onCleared: (() -> Void)?

    // MARK: State

    private var titles: [String: SmartTitleFile.Entry] = [:]
    private var cache = SmartTextCache(capacity: SmartTextService.cacheCapacity)
    private var usageDay = ""
    private var usageCount = 0

    private var titleAttempts: [String: Int] = [:]
    /// Per session, the newest `userPromptSerial` a prompt trigger has seen.
    private var promptsSeen: [String: Int] = [:]
    private var turnAsked: [String: LastMessageTail] = [:]

    private struct Job {
        let id = UUID()
        let key: String
        let request: SmartRequest
        let epoch: Int
        /// The session whose title attempt is taken when this job is sent.
        let attempt: String?
        let complete: (String) -> Void
    }

    private var waiting: [Job] = []
    private(set) var runningCount = 0
    private var inFlight: [UUID: Task<Void, Never>] = [:]
    /// Bumped by every settings change: a reply to a request from an older setting is dropped.
    private var epoch = 0

    private var hardStop: SmartFailure?
    private var consecutiveFailures = 0
    private var pausedUntil: Date?
    /// What the pause is reported as: the failure that tripped the breaker names it.
    private var pausedProblem = SmartProblem.notResponding

    /// A Custom Command that keeps failing one task while it answers the other: that task stops and the
    /// other goes on. It ends when the file at the same path changes, when a setting changes, or at a restart.
    private struct Refusal {
        let task: SmartTask
        let command: CommandStamp
    }

    /// Where the command is and when it last changed. A symlinked command carries the link's own stamp and
    /// its target's, so editing the file behind a link counts as a change too.
    private struct CommandStamp: Equatable {
        let path: String?
        let modified: Date?
        let target: String?
        let targetModified: Date?
    }

    /// One task's run of command failures, and whether a request of the other task has worked since the first.
    /// The run belongs to one version of the command: a different stamp starts it over.
    private struct TaskRun {
        let command: CommandStamp
        var failures = 0
        var otherSucceeded = false
    }

    /// A Send Test Request that waits for the one slot a provider that answers one request at a time has.
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []

    /// A Send Test Request is parked until the provider's slot frees.
    var testWaitsForSlot: Bool { !slotWaiters.isEmpty }

    private var refusal: Refusal?
    private var taskRuns: [SmartTask: TaskRun] = [:]
    private var onDeviceStatus: OnDeviceStatus = .available

    private(set) var test: SmartTestState = .idle
    private(set) var modelList: SmartModelListState = .notLoaded
    private var modelListAskedAt: Date?
    private var clipboardHadNoKey = false
    private var keySaveFailed = false
    private var commandStatus: SmartCommandStatus = .none
    private var pendingCommandStatus: SmartCommandStatus?
    private var commandSetupFailure: SmartCommandStatus?

    init(store: SessionStore, prefs: SmartPrefs, secrets: SecretStore, http: SmartHTTP, cacheURL: URL,
         clock: @escaping () -> Date, calendar: Calendar = .current, clipboard: SmartClipboard = .live,
         schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { _, _ in },
         makeClassifier: @escaping (SmartClassifierConfig) -> SmartClassifier? = SmartTextService.liveClassifier,
         onDeviceModel: OnDeviceModel = OnDeviceModels.live()) {
        self.store = store
        self.prefs = prefs
        self.secrets = secrets
        self.http = http
        self.cacheURL = cacheURL
        self.clock = clock
        self.calendar = calendar
        self.clipboard = clipboard
        self.schedule = schedule
        self.makeClassifier = makeClassifier
        self.onDeviceModel = onDeviceModel
        refreshCommandStatus()
        if prefs.provider == .onDevice { onDeviceStatus = onDeviceModel.status() }
        usageDay = dayString()
        if prefs.provider != .off { loadFile() }
    }

    /// The live providers. Off builds nothing, so nothing can be sent.
    nonisolated static func liveClassifier(_ config: SmartClassifierConfig) -> SmartClassifier? {
        switch config.provider {
        case .off:
            return nil
        case .claudeAPI:
            return ClaudeClassifier(model: config.model, key: config.key, http: config.http)
        case .onDevice:
            // `classify` reads the model's status itself, so nothing is guarded here.
            return OnDeviceClassifier(model: config.onDeviceModel)
        case .command:
            guard let path = config.commandPath else { return nil }
            return CommandClassifier(executable: URL(fileURLWithPath: path),
                                     model: config.commandModel.isEmpty ? nil : config.commandModel)
        }
    }

    // MARK: What the settings pages read

    var settingsState: SmartSettingsState {
        var state = SmartSettingsState(prefs: prefs, commandStatus: { [commandStatus] _ in commandStatus })
        state.problem = problem
        state.test = test
        state.requestsToday = requestsToday
        state.modelList = modelList
        state.clipboardHadNoKey = clipboardHadNoKey
        state.keySaveFailed = keySaveFailed
        state.pendingCommandStatus = pendingCommandStatus
        state.commandSetupFailure = commandSetupFailure
        state.onDeviceStatus = onDeviceStatus
        state.refusedTask = refusal?.task
        return state
    }

    /// The Settings root row's value.
    var status: SmartLine { SmartCopy.rootValue(settingsState) }

    /// Requests sent today, tests included.
    var requestsToday: Int { dayString() == usageDay ? usageCount : 0 }

    /// Requests waiting for a free slot.
    var waitingCount: Int { waiting.count }

    var cachedResults: Int { cache.count }

    /// The title written for a session, for Recents. Nil while the provider is Off.
    func cachedTitle(for id: String) -> String? {
        guard prefs.provider != .off else { return nil }
        return titles[id]?.title
    }

    private var problem: SmartProblem? {
        if let hardStop { return Self.problem(for: hardStop) }
        if let pausedUntil, clock() < pausedUntil { return pausedProblem }
        return nil
    }

    private static func problem(for failure: SmartFailure) -> SmartProblem {
        switch failure {
        case .keyRejected: .keyRejected
        case .modelNotFound: .modelNotFound
        case .modelRejected: .modelRejected
        case .keyUnreadable: .keyUnreadable
        case .keyAccessDenied: .keyAccessDenied
        default: .notResponding
        }
    }

    /// The time a request to the chosen provider may take, for the Test row's message.
    private var timeoutSeconds: Int {
        switch prefs.provider {
        case .command: Int(CommandClassifier.timeout)
        case .onDevice: Int(OnDeviceClassifier.timeout)
        case .off, .claudeAPI: Int(ClaudeAPI.requestTimeout)
        }
    }

    /// Resolves once every request, test and list call started so far has finished.
    func settled() async {
        while true {
            let tasks = Array(inFlight.values)
            if tasks.isEmpty { return }
            for task in tasks { await task.value }
        }
    }

    // MARK: Settings changes

    func select(_ provider: SmartProvider) {
        if provider == .onDevice { refreshOnDevice() }
        if provider == .command {
            refreshCommandStatus()
            onChange?()
        }
        guard settingsState.canSelect(provider) else { return }
        if provider == .claudeAPI { prefs.keyUse = .allowed }
        if provider == .command, let pending = prefs.pendingCommandPath {
            prefs.commandPath = pending
            prefs.pendingCommandPath = nil
        }
        prefs.provider = provider
        settingsChanged()
    }

    func setModel(_ id: String) {
        guard SmartModels.isValidID(id), id != prefs.model else { return }
        prefs.model = id
        if prefs.provider == .claudeAPI { settingsChanged() } else { onChange?() }
    }

    func setCommandModel(_ text: String) {
        let before = prefs.commandModel
        prefs.commandModel = text
        guard prefs.commandModel != before else { return }
        if prefs.provider == .command { settingsChanged() } else { onChange?() }
    }

    /// Replacing an active program keeps the current one running until the replacement is activated.
    @discardableResult
    func setCommand(_ url: URL?) -> Bool {
        guard let url else { return false }
        let status = SmartSettingsState.checkCommand(url.path)
        guard case .chosen = status else {
            commandSetupFailure = status
            onChange?()
            return false
        }
        commandSetupFailure = nil
        if prefs.provider == .command {
            prefs.pendingCommandPath = url.path
        } else {
            prefs.commandPath = url.path
            prefs.pendingCommandPath = nil
        }
        refreshCommandStatus()
        onChange?()
        return true
    }

    /// Re-reads the preferences after any of them changed: a new key, model, command or provider
    /// clears every stop and every in-flight request. Off also clears the smart text.
    private func settingsChanged() {
        epoch += 1
        hardStop = nil
        consecutiveFailures = 0
        pausedUntil = nil
        refusal = nil
        taskRuns = [:]
        waiting.removeAll()
        test = .idle
        if modelList == .keyUnavailable { modelList = .notLoaded }
        if modelList == .notLoaded { modelListAskedAt = nil }
        refreshCommandStatus()
        if prefs.provider == .off { clearEverything() }
        onChange?()
    }

    /// The Settings page opened: the command file may have changed on disk, and the system model may have
    /// finished downloading or been switched on.
    func settingsOpened() {
        refreshCommandStatus()
        releaseRefusalIfCommandChanged()
        onDeviceStatus = onDeviceModel.status()
        onChange?()
    }

    /// Reads the system model's status. A change reaches the page at once, so a row that said
    /// "Model not ready" does not outlive the download.
    private func refreshOnDevice() {
        let status = onDeviceModel.status()
        guard status != onDeviceStatus else { return }
        onDeviceStatus = status
        onChange?()
    }

    private func refreshCommandStatus() {
        commandStatus = prefs.commandPath.map(SmartSettingsState.checkCommand) ?? .none
        pendingCommandStatus = prefs.pendingCommandPath.map(SmartSettingsState.checkCommand)
    }

    private func clearEverything() {
        store.clearSmartText()
        titles = [:]
        cache.removeAll()
        titleAttempts = [:]
        promptsSeen = [:]
        turnAsked = [:]
        modelList = .notLoaded
        modelListAskedAt = nil
        try? FileManager.default.removeItem(at: cacheURL)
        onCleared?()
    }

    // MARK: The key

    /// "Paste Key": reads the clipboard once, stores a key-shaped text in the Keychain item, keeps
    /// only its last four characters in the preferences and clears the clipboard if it still holds it.
    @discardableResult
    func pasteKey() -> Bool {
        guard prefs.keyUse != .removalFailed else { return false }
        let raw = clipboard.read() ?? ""
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SmartKey.isPlausible(key), ClaudeAPI.isHeaderSafe(key) else {
            showKeySetupFailure(saveFailed: false)
            return false
        }
        let previous = prefs.keyUse
        if prefs.provider == .claudeAPI { prefs.keyUse = .pendingActivation }
        do {
            try secrets.save(Data(key.utf8))
        } catch {
            prefs.keyUse = previous
            showKeySetupFailure(saveFailed: true)
            return false
        }
        prefs.keyHint = key
        clipboard.clearIfHolding(raw)
        clipboardHadNoKey = false
        keySaveFailed = false
        modelList = .notLoaded
        modelListAskedAt = nil
        if prefs.provider == .claudeAPI { settingsChanged() } else { onChange?() }
        return true
    }

    private func showKeySetupFailure(saveFailed: Bool) {
        clipboardHadNoKey = !saveFailed
        keySaveFailed = saveFailed
        onChange?()
        schedule(Self.noticeSeconds) { [weak self] in
            guard let self, self.clipboardHadNoKey || self.keySaveFailed else { return }
            self.clipboardHadNoKey = false
            self.keySaveFailed = false
            self.onChange?()
        }
    }

    func removeKey() {
        do {
            try secrets.delete()
            prefs.keyHint = nil
            prefs.keyUse = .allowed
        } catch {
            prefs.keyUse = .removalFailed
        }
        modelList = .notLoaded
        modelListAskedAt = nil
        if prefs.provider == .claudeAPI { settingsChanged() } else { onChange?() }
    }

    /// The one Keychain read; nil is no key. After a refusal only a click reads again, so macOS's prompt
    /// never comes back by itself.
    private func readKey(byClick: Bool = false) -> Result<String?, SmartFailure> {
        if !byClick, hardStop == .keyAccessDenied { return .failure(.keyAccessDenied) }
        do {
            let data = try secrets.load()
            // The Keychain answers, so what an earlier failed read left no longer holds.
            if hardStop == .keyAccessDenied { hardStop = nil }
            if pausedProblem == .keyUnreadable { pausedUntil = nil }
            if modelList == .keyUnavailable { modelList = .notLoaded }
            onChange?()
            return .success(data.flatMap { String(data: $0, encoding: .utf8) })
        } catch {
            let failure = SmartFailure.keyRead(error)
            // A refusal stops requests here, before anything else can read.
            if failure.isHardStop { record(failure) }
            return .failure(failure)
        }
    }

    // MARK: Live events

    /// A live hook event reached the store. Replay at launch never comes here. A session Bellhop's own
    /// classifier command started is nobody's work to name or sum up.
    func sessionEvent(_ session: AgentSession, _ event: String) {
        guard !session.classifierRun, prefs.provider != .off else { return }
        dropTitleOvertakenByAuthored(session)
        restoreTitle(for: session)
        if event == "UserPromptSubmit" { promptArrived(session) }
        if event == "Stop" { turnEnded(session) }
    }

    /// A session left the store: what was kept for its triggers goes; its cached title stays for Recents.
    func sessionEnded(_ id: String) {
        titleAttempts[id] = nil
        promptsSeen[id] = nil
        turnAsked[id] = nil
    }

    /// After a restart the store replays only each session's last event: titles come back from the file.
    func restoreTitles() {
        guard prefs.provider != .off else { return }
        for session in store.sessions.values {
            dropTitleOvertakenByAuthored(session)
            restoreTitle(for: session)
        }
    }

    /// The user renamed the session, or the agent named it (a Claude `ai-title`, a Codex thread name), after
    /// a smart title was written: that title wins for good, so the cached one must not come back through
    /// Recents.
    private func dropTitleOvertakenByAuthored(_ session: AgentSession) {
        guard !Self.isUntitled(session), titles[session.id] != nil else { return }
        titles[session.id] = nil
        persist()
    }

    private func restoreTitle(for session: AgentSession) {
        guard session.smartTitle == nil, Self.isUntitled(session), let entry = titles[session.id] else { return }
        store.setSmartTitle(entry.title, for: session.id)
    }

    /// No title of the user's or the agent's own: the harness's `session_title`, a transcript `ai-title` and a
    /// thread name always win.
    private static func isUntitled(_ session: AgentSession) -> Bool {
        [session.title, session.foundTitle].allSatisfy { ($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    // MARK: Titles

    /// Only Codex threads are named here (a Claude session names itself), and only for a prompt the user typed:
    /// the serial moves for no other.
    private func promptArrived(_ session: AgentSession) {
        let id = session.id
        guard session.agent == CodexHistory.agent, session.userPromptSerial > promptsSeen[id, default: 0] else { return }
        promptsSeen[id] = session.userPromptSerial
        guard Self.isUntitled(session) else { return }
        guard var entry = titles[id] else {
            firstTitle(session)
            return
        }
        entry.prompts += 1
        let due = entry.prompts >= Self.retitlePrompts && clock().timeIntervalSince1970 - entry.at >= Self.retitleInterval
        // Not ready or paused: the counters keep their place and the next prompt checks again.
        guard due, canSend(.title) else {
            titles[id] = entry
            persist()
            return
        }
        // Whatever the answer, the next check waits for five more prompts and ten more minutes.
        entry.prompts = 0
        entry.at = clock().timeIntervalSince1970
        titles[id] = entry
        persist()
        if let request = titleRequest(session, current: entry.title) { askTitle(request, for: id) }
    }

    private func firstTitle(_ session: AgentSession) {
        // A provider that is not ready sends nothing, so it does not use up an attempt; nor does a skip.
        guard canSend(.title), canTitle(session.id),
              let request = titleRequest(session, current: nil) else { return }
        askTitle(request, for: session.id, attempt: session.id)
    }

    /// A title can only be shown on a session still in the store, and each one gets a few tries at it.
    private func canTitle(_ id: String) -> Bool {
        store.sessions[id] != nil && titleAttempts[id, default: 0] < Self.maxTitleAttempts
    }

    private func titleRequest(_ session: AgentSession, current: String?) -> SmartRequest? {
        SmartText.titleRequest(agent: session.agent, firstPrompt: session.firstPrompt,
                               latestPrompt: session.lastPrompt, currentTitle: current)
    }

    private func askTitle(_ request: SmartRequest, for id: String, attempt: String? = nil) {
        ask(request, key: "\(id)|title", attempt: attempt) { [weak self] text in self?.applyTitle(text, to: id) }
    }

    private func applyTitle(_ text: String, to id: String) {
        guard let session = store.sessions[id], Self.isUntitled(session) else { return }
        store.setSmartTitle(text, for: id)
        titles[id] = SmartTitleFile.Entry(title: text, at: clock().timeIntervalSince1970, prompts: 0)
        persist()
        onChange?()
    }

    // MARK: Finished turns

    /// A turn is summarised only when the user typed a prompt in this session, and not when the newest prompt
    /// looked like it held a secret: the agent may echo the value without the word that gives it away.
    private func turnEnded(_ session: AgentSession) {
        let id = session.id
        guard session.userPromptSerial > 0, !session.lastPromptHadSecret,
              let tail = session.lastMessageTail, tail.text.count > Self.summaryMinimum, turnAsked[id] != tail else { return }
        turnAsked[id] = tail
        guard let request = SmartText.turnSummaryRequest(
            agent: session.agent, lastMessageTail: tail.text, tailStartsMidMessage: tail.startsMidMessage,
            fullMessageHadSecret: tail.fullMessageHadSecret) else { return }
        ask(request, key: "\(id)|turn") { [weak self] summary in
            self?.store.setTurnSummary(summary, for: id, matching: tail)
        }
    }

    // MARK: Asking

    /// A cached result is applied at once; anything else waits for a free slot.
    private func ask(_ request: SmartRequest, key: String, attempt: String? = nil,
                     complete: @escaping (String) -> Void) {
        // Before the cache: a line another provider wrote must not appear under one that does not write them.
        guard Self.handles(prefs.provider, request.task) else { return }
        if let cached = cache.value(for: request.cacheKey) {
            complete(cached)
            return
        }
        guard canSend(request.task) else { return }
        waiting.removeAll { $0.key == key }
        if waiting.count >= Self.maxWaiting { waiting.removeFirst() }
        waiting.append(Job(key: key, request: request, epoch: epoch, attempt: attempt, complete: complete))
        pump()
    }

    /// On-Device writes titles only: a wrong status line on a row is worse than the agent's own words.
    private static func handles(_ provider: SmartProvider, _ task: SmartTask) -> Bool {
        provider != .onDevice || task == .title
    }

    static func concurrency(for provider: SmartProvider) -> Int {
        provider == .onDevice ? onDeviceConcurrent : maxConcurrent
    }

    /// The provider is chosen and ready, nothing is stopped for good, the breaker is closed and the task
    /// has not been refused. The system model's status and the command file are looked at again here.
    private func canSend(_ task: SmartTask) -> Bool {
        if prefs.provider == .onDevice { refreshOnDevice() }
        guard hardStop == nil, settingsState.isReady else { return false }
        if let pausedUntil {
            guard clock() >= pausedUntil else { return false }
            self.pausedUntil = nil
        }
        releaseRefusalIfCommandChanged()
        return refusal?.task != task
    }

    private func pump() {
        while runningCount < Self.concurrency(for: prefs.provider), !waiting.isEmpty {
            let job = waiting.removeFirst()
            guard job.epoch == epoch, canSend(job.request.task), requestsToday < Self.dailyCap else { continue }
            runningCount += 1
            // The version of the command this request runs: a file edited meanwhile makes its result stale.
            let command = commandStamp()
            track { [self] in
                defer { releaseSlot() }
                // Requests that ended since this one was started may have stopped the Claude API, so it is
                // looked at again before the key is read. A job started but not sent has taken no attempt yet.
                guard job.epoch == epoch,
                      prefs.provider != .claudeAPI || canSend(job.request.task) && requestsToday < Self.dailyCap,
                      job.attempt.map(canTitle) ?? true,
                      let result = await send(job.request, attempt: job.attempt) else { return }
                finish(job, result, command: command)
            }
        }
    }

    /// Reads the key, counts, then sends, with nothing awaited between the read and the send, so a key that
    /// is missing, cannot go in a header or cannot be read costs nothing. Nil when nothing was sent and
    /// there is nothing to record.
    private func send(_ request: SmartRequest, attempt: String? = nil, byClick: Bool = false) async
        -> Result<String, SmartFailure>? {
        var key: String?
        if prefs.provider == .claudeAPI {
            switch readKey(byClick: byClick) {
            case .success(let stored):
                guard let stored, ClaudeAPI.isHeaderSafe(stored) else { return .failure(.keyRejected) }
                key = stored
            case .failure(let failure): return .failure(failure)
            }
        }
        guard let classifier = makeClassifier(classifierConfig(key: key)), countRequest() else { return nil }
        if let attempt { titleAttempts[attempt, default: 0] += 1 }
        return await classifier.classify(request)
    }

    /// Takes one request from today's allowance; false at the cap, where the request is skipped.
    private func countRequest() -> Bool {
        rollDay()
        guard usageCount < Self.dailyCap else { return false }
        usageCount += 1
        persist()
        onChange?()
        return true
    }

    private func finish(_ job: Job, _ result: Result<String, SmartFailure>, command: CommandStamp) {
        guard job.epoch == epoch else { return }
        let task = job.request.task
        switch result {
        case .failure(let failure):
            record(failure, for: task, command: command)
        case .success(let raw):
            succeeded(task, command: command)
            // An empty or invalid reply is "no result", not a failure.
            guard let text = SmartText.accept(raw, for: task) else { return }
            cache.store(text, for: job.request.cacheKey)
            job.complete(text)
        }
        onChange?()
    }

    private static func other(than task: SmartTask) -> SmartTask { task == .title ? .turnSummary : .title }

    /// A request answered, even with nothing: the run of failures ends, and a task that is failing
    /// has proof that the command itself works.
    private func succeeded(_ task: SmartTask, command: CommandStamp) {
        consecutiveFailures = 0
        taskRuns[task] = nil
        let other = Self.other(than: task)
        if taskRuns[other]?.command == command { taskRuns[other]?.otherSucceeded = true }
    }

    /// A hard stop holds until the key, model or command changes or a test passes. Anything else
    /// counts toward the breaker, which pauses requests for five minutes after three in a row. A
    /// command that fails one task three times while the other task has worked loses only that task.
    /// A failed test has no task: it counts toward the run and nothing else. A pause or a hard stop ends the
    /// per-task counts too: they must not outlive the failures that made them.
    private func record(_ failure: SmartFailure, for task: SmartTask? = nil, command: CommandStamp? = nil) {
        if failure.isHardStop {
            setHardStop(failure)
            return
        }
        consecutiveFailures += 1
        if let task, let command { countCommandFailure(failure, task, command: command) }
        guard consecutiveFailures >= Self.breakerFailures else { return }
        pausedUntil = clock().addingTimeInterval(Self.breakerPause)
        pausedProblem = Self.problem(for: failure)
        consecutiveFailures = 0
        taskRuns = [:]
        waiting.removeAll()
    }

    /// A refusal is not replaced by the reply to a request already sent: the key would be read again, and
    /// macOS would ask again.
    private func setHardStop(_ failure: SmartFailure) {
        guard hardStop != .keyAccessDenied else { return }
        hardStop = failure
        taskRuns = [:]
        waiting.removeAll()
        if failure == .commandMissing { refreshCommandStatus() }
    }

    /// Counts a failure of the command against its task. A failure from a version of the command that is no
    /// longer the one on disk says nothing about the current one: it counts for nothing and ends the runs.
    private func countCommandFailure(_ failure: SmartFailure, _ task: SmartTask, command: CommandStamp) {
        guard prefs.provider == .command, failure.isCommandFailure, refusal == nil else { return }
        guard command == commandStamp() else {
            taskRuns = [:]
            return
        }
        var run = taskRuns[task] ?? TaskRun(command: command)
        if run.command != command { run = TaskRun(command: command) }
        run.failures += 1
        taskRuns[task] = run
        guard run.failures >= Self.breakerFailures, run.otherSucceeded else { return }
        refusal = Refusal(task: task, command: command)
        taskRuns = [:]
        waiting.removeAll { $0.request.task == task }
    }

    private func commandStamp() -> CommandStamp {
        guard let path = prefs.commandPath else { return CommandStamp(path: nil, modified: nil, target: nil, targetModified: nil) }
        func modified(_ path: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return CommandStamp(path: path, modified: modified(path), target: target, targetModified: modified(target))
    }

    /// A command that is another file, or the same one edited, gets another chance. The page hears of it.
    private func releaseRefusalIfCommandChanged() {
        let stamp = commandStamp()
        taskRuns = taskRuns.filter { $0.value.command == stamp }
        guard let current = refusal, current.command != stamp else { return }
        refusal = nil
        onChange?()
    }

    // MARK: The one slot

    /// A provider that answers one request at a time has one slot, and Send Test Request takes it like any
    /// other request: a test beside a title would make the second one a rate-limit failure.
    private func takeSlot() async {
        if runningCount < Self.concurrency(for: prefs.provider) {
            runningCount += 1
            return
        }
        await withCheckedContinuation { slotWaiters.append($0) }
    }

    /// Hands the slot to a waiting test, or frees it and starts the next waiting request.
    private func releaseSlot() {
        if !slotWaiters.isEmpty {
            slotWaiters.removeFirst().resume()
            return
        }
        runningCount -= 1
        pump()
    }

    private func classifierConfig(key: String?) -> SmartClassifierConfig {
        SmartClassifierConfig(
            provider: prefs.provider, model: prefs.model, commandPath: prefs.commandPath, commandModel: prefs.commandModel,
            key: key, http: http, onDeviceModel: onDeviceModel)
    }

    private func track(_ body: @escaping @MainActor () async -> Void) {
        let id = UUID()
        inFlight[id] = Task { @MainActor [weak self] in
            await body()
            self?.inFlight[id] = nil
        }
    }

    // MARK: Send Test Request

    /// Runs the canned title request through the chosen provider. It counts toward today, and a
    /// pass clears the breaker and any hard stop but a Keychain refusal.
    @discardableResult
    func sendTest() async -> SmartTestState {
        if prefs.provider == .onDevice { refreshOnDevice() }
        releaseRefusalIfCommandChanged()
        guard test != .running, settingsState.isReady else { return test }
        test = .running
        onChange?()
        let before = epoch
        await takeSlot()
        defer { releaseSlot() }
        // A test that a settings change voided while it waited was never sent, so it uses none of today's cap.
        guard before == epoch else { return test }
        let started = clock()
        // The cap first: at the cap the key is not read.
        guard requestsToday < Self.dailyCap,
              let result = await send(SmartText.testRequest, byClick: true) else {
            test = .failed(reason: SmartCopy.problemText(.dailyLimit))
            onChange?()
            return test
        }
        guard before == epoch else { return test }
        switch result {
        case .failure(let failure):
            record(failure)
            test = .failed(reason: SmartCopy.reason(for: failure, timeout: timeoutSeconds, provider: prefs.provider))
        case .success(let raw):
            switch SmartText.check(raw, for: .title) {
            case .success(let title):
                // This test's own read cleared any earlier refusal, so one here is newer: only a click may read again.
                if hardStop != .keyAccessDenied { hardStop = nil }
                consecutiveFailures = 0
                pausedUntil = nil
                taskRuns = [:]
                test = .passed(title: title, seconds: max(0, clock().timeIntervalSince(started)))
            case .failure(let problem):
                test = .failed(reason: SmartCopy.reason(for: problem))
            }
        }
        onChange?()
        return test
    }

    /// Starts the test and returns at once; the page watches `test`.
    func startTest() {
        let before = epoch
        track { [self] in
            guard before == epoch else { return }
            await sendTest()
        }
    }

    // MARK: The model list

    /// `GET /v1/models` with the user's key, only while Claude API is the source and not more than
    /// once in ten minutes unless `force`. It sends no session data and does not count toward today.
    func loadModels(force: Bool = false) async {
        guard prefs.provider == .claudeAPI, settingsState.isReady else { return }
        if !force, let asked = modelListAskedAt, clock().timeIntervalSince(asked) < Self.modelListInterval { return }
        let key: String
        switch readKey() {
        case .success(let stored?): key = stored
        case .success(nil): return
        case .failure:
            // Nothing was asked of the API, so the ten-minute wait does not start.
            modelList = .keyUnavailable
            onChange?()
            return
        }
        modelListAskedAt = clock()
        let before = epoch
        let result = await ClaudeModels.list(key: key, http: http)
        guard before == epoch else { return }
        switch result {
        case .success(let models):
            modelList = .loaded(models)
        case .failure(let failure):
            modelList = .failed
            if failure == .keyRejected { setHardStop(failure) }
        }
        onChange?()
    }

    func startLoadingModels() {
        let before = epoch
        track { [self] in
            guard before == epoch else { return }
            await loadModels()
        }
    }

    // MARK: The day

    private func dayString() -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: clock())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func rollDay() {
        let today = dayString()
        guard today != usageDay else { return }
        usageDay = today
        usageCount = 0
    }

    // MARK: The file

    private func loadFile() {
        guard let data = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(SmartTitleFile.self, from: data),
              file.version == SmartTitleFile.version else { return }
        let cutoff = clock().timeIntervalSince1970 - Self.titleLifetime
        // A title in the file is checked for shape and secrets, not for chatter: the file is the user's to edit.
        let live = file.titles.filter { $0.value.at >= cutoff && SmartText.acceptStored($0.value.title) == $0.value.title }
        titles = Self.newest(live)
        if file.usage.day == dayString() {
            usageDay = file.usage.day
            usageCount = max(0, file.usage.count)
        }
    }

    private static func newest(_ entries: [String: SmartTitleFile.Entry]) -> [String: SmartTitleFile.Entry] {
        guard entries.count > storedTitles else { return entries }
        let keep = entries.sorted { $0.value.at > $1.value.at }.prefix(storedTitles)
        return Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    /// Titles and today's counter only. Nothing is written while the provider is Off.
    private func persist() {
        guard prefs.provider != .off else { return }
        titles = Self.newest(titles)
        let file = SmartTitleFile(titles: titles, usage: .init(day: usageDay, count: usageCount))
        guard let data = try? JSONEncoder().encode(file) else { return }
        let directory = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".smart-titles-\(UUID().uuidString).tmp")
        // Created private from the first byte, then renamed over the old file in one step.
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return
        }
        if rename(temporary.path, cacheURL.path) != 0 { try? FileManager.default.removeItem(at: temporary) }
    }
}

private extension SmartFailure {
    /// The command ran and said no: a nonzero exit, or its own `error` text. A timeout or a
    /// missing file is about the moment or the file, not about a task the command does not handle.
    var isCommandFailure: Bool {
        switch self {
        case .commandFailed, .commandError: return true
        default: return false
        }
    }
}
