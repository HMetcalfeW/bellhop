import AppKit
import BellhopSupport

@main
enum BellhopMain {
    static let delegate = AppDelegate()

    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot") {
            _ = NSApplication.shared
            Snapshot.run(dir: i + 1 < args.count ? args[i + 1] : "snapshots")
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // no Dock icon, no menu bar
        app.delegate = delegate
        app.run()
    }
}

/// The phone-approval path: the socket the waiting hook connects to, and the coordinator behind it.
@MainActor
struct ApprovalPath {
    let server: DecisionServer
    let coordinator: ApprovalCoordinator
}

/// Builds the server and the coordinator from their edges and starts the coordinator. The socket
/// listens only while the coordinator says approval is armed (QR-paired, not paused, on for an
/// agent), so a default install never listens. A failed `start()` is logged and leaves approval
/// unavailable; the hook then falls back to the normal prompt. `limits` is for tests of the flow,
/// which give the hook more than the product's 2 s to write its request on a loaded machine.
@MainActor
func makeApprovalPath(
    notifications: PhoneNotifications, presence: PresenceSource, clock: RelayClock, socketPath: String,
    sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
    randomBytes: @escaping (Int) -> Data = ApprovalCoordinator.systemRandom,
    limits: DecisionServer.Limits = DecisionServer.Limits(),
    title: @escaping (String) -> String, audit: @escaping (RelayAuditEntry) -> Void
) -> ApprovalPath {
    // The handler needs the coordinator and the coordinator needs the server. Both references
    // are weak so that `ApprovalPath` is the only owner.
    final class Link { weak var coordinator: ApprovalCoordinator? }
    let link = Link()
    let server = DecisionServer(path: socketPath, limits: limits) { line, connection in
        MainActor.assumeIsolated {
            guard let coordinator = link.coordinator else { return connection.finish(nil) }
            connection.onGone = coordinator.receive(line, finish: connection.finish)
        }
    }
    let coordinator = ApprovalCoordinator(
        notifications: notifications, presence: presence, clock: clock, sleep: sleep, randomBytes: randomBytes,
        title: title, audit: audit,
        setListening: { [weak server] listen in
            guard let server else { return }
            if !listen { return server.stop() }
            do {
                try server.start()
            } catch {
                NSLog("Bellhop: could not listen on \(socketPath): \(error)")
            }
        })
    link.coordinator = coordinator
    coordinator.start()
    return ApprovalPath(server: server, coordinator: coordinator)
}

extension NewTaskSources {
    /// Runs the hook binary for `codex-models`. Stdout only: the helper prints a note on stderr when
    /// the account's list did not answer, and that note must not land in front of the JSON.
    static let hookRunner: CodexModelCatalog.Runner = { executable, args, completion in
        Run.detached(executable, args, discardStderr: true, completion: completion)
    }

    /// What the running app gives the New Task form: Claude's settings files, the hook binary's
    /// `codex-models`, and the remembered choice in Bellhop's support folder. Only `BELLHOP_HOME` is
    /// read from the environment.
    static func live() -> NewTaskSources {
        let override = ProcessInfo.processInfo.environment["BELLHOP_HOME"] ?? ""
        let home = FileManager.default.homeDirectoryForCurrentUser
        return NewTaskSources(
            claudeSettings: { folder in
                ClaudeModelSettings.read(ClaudeModelCatalog.settingsFiles(
                    folder: folder, environment: ["BELLHOP_HOME": override], home: home))
            },
            // The child inherits the environment: bellhop-hook builds its own allow-listed one for Codex
            // and needs PATH and CODEX_HOME to find it.
            codex: CodexModelCatalog(binary: Paths.hookBinary.path, runner: hookRunner),
            memory: TaskChoiceMemory(file: Paths.support.appendingPathComponent("new-task.json")))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = SessionStore()
    let history = HistoryStore()
    private let externalStore = ExternalNoticeStore()
    private let usage = TaskUsage(showCodex: Prefs.showCodexUsage)
    private var server: EventServer?
    private var externalServer: ExternalEventServer?
    private var approval: ApprovalPath?
    private var island: IslandController?
    private var hotKey: HotKey?
    private var pullRequests: PullRequestWatcher?
    private var smartText: SmartTextService?
    private var updateTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           LaunchGuard.isDuplicate(
               otherCopies: { NSRunningApplication.runningApplications(withBundleIdentifier: id).count - 1 },
               relaunchedFrom: LaunchGuard.relaunchedFrom(CommandLine.arguments),
               isAlive: LaunchGuard.processIsAlive,
               sleep: { Thread.sleep(forTimeInterval: $0) }) {
            NSApp.terminate(nil)
            return
        }
        UserDefaults.standard.register(defaults: ["hoverOpen": true])

        Paths.ensure()
        let launchDirectory = TaskLauncher.directory
        DispatchQueue.global(qos: .utility).async { TaskLaunch.removeExpired(in: launchDirectory) }
        store.titleLookup = TitleLookup.resolve
        store.generatedTitleLookup = TitleLookup.generated
        store.detailsLookup = TitleLookup.details
        store.codexThreads = .live
        store.loadSpool()

        let server = EventServer(path: Paths.socket) { [weak self] envelope in
            guard EventServer.acceptsHookEnvelope(envelope) else { return }
            self?.usage.receive(envelope)
            self?.store.ingest(envelope)
        }
        self.server = server
        // Bound before anything else, as it always was; a failure is said in the island once it exists.
        let socketFailure = EventSocket.bind(server.start, replaying: store)

        let smartText = makeSmartText()
        self.smartText = smartText
        history.start()
        history.hide(whileRunningIn: store)
        store.onRemove = { [weak self] id in
            self?.smartText?.sessionEnded(id)
            self?.history.refresh(touched: id)
            self?.island?.sessionRemoved(id)
        }

        let clock = SystemRelayClock()
        let audit = RelayAudit(clock: clock)
        let phoneNotifications = PhoneNotifications(secrets: KeychainSecretStore(), presence: SystemPresence(),
                                                    clock: clock, makeTransport: { try NtfyTransport(server: $0, token: $1) },
                                                    audit: { audit.log($0) })
        approval = makeApprovalPath(
            notifications: phoneNotifications, presence: SystemPresence(), clock: clock,
            socketPath: DecisionServer.socketPath,
            title: { [weak store] id in
                MainActor.assumeIsolated { store?.sessions[id].flatMap(PhoneNotifications.alertTitle) ?? "" }
            },
            audit: { audit.log($0) })

        let island = IslandController(store: store, history: history, taskUsage: usage,
                                      phoneNotifications: phoneNotifications)
        island.harnessStore = .live()
        island.smartText = smartText
        let pullRequests = PullRequestWatcher(store: store)
        pullRequests.enabled = Prefs.showPullRequests
        island.pullRequests = pullRequests
        self.pullRequests = pullRequests

        let hotKey = HotKey(open: { [weak island] in island?.hotKeyPressed() },
                            jump: { [weak island] in island?.jumpToNextWaitingSession() })
        hotKey.start()
        island.general.shortcuts = { hotKey.settings }
        island.general.setWaitingShortcut = hotKey.setWaiting
        island.general.retryShortcuts = {
            hotKey.registerSavedShortcuts()
            return hotKey.settings
        }
        self.hotKey = hotKey

        island.newTaskModel.use(.live())
        island.show()
        self.island = island

        // The island exists now, so a failure here can be said in it.
        island.retryEventSocket = { [weak self] in self?.retryEventServer() }
        island.eventSocketResult(socketFailure)
        island.retryExternalSocket = { [weak self] in self?.retryExternalServer() }
        applyExternalSignalsPreference()
        island.restartApp = { AppRelauncher.live().restart() }
        island.updateWatch = UpdateWatch.live()
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateWatch.pollInterval, repeats: true) { [weak island] _ in
            island?.checkForUpdate()
        }
        island.checkForUpdate()

        store.startHousekeeping()
    }

    /// Smart titles and summaries: Off until the user picks a provider in Settings. Its key is Bellhop's own
    /// Keychain item, pasted by the user; the only calls are `POST /v1/messages` and `GET /v1/models`, and
    /// only while the Claude API source is on.
    @MainActor private func makeSmartText() -> SmartTextService {
        let service = SmartTextService(
            store: store, prefs: SmartPrefs(defaults: .standard),
            secrets: KeychainSecretStore(service: "dev.bellhop.app.smart", account: "anthropic-api-key"),
            http: LiveSmartHTTP(), cacheURL: Paths.support.appendingPathComponent("smart-titles.json"),
            clock: Date.init,
            schedule: { seconds, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { work() } }
            })
        service.restoreTitles()
        store.onLiveEvent = { [weak service] session, event in
            MainActor.assumeIsolated { service?.sessionEvent(session, event) }
        }
        history.titleOverride = { [weak service] id in
            MainActor.assumeIsolated { service?.cachedTitle(for: id) }
        }
        service.onCleared = { [weak history] in history?.refresh() }
        return service
    }

    /// Finder, Spotlight or `open -a Bellhop` while Bellhop is running: show the island.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        island?.reopened()
        return true
    }

    /// The notice's Try Again.
    private func retryEventServer() {
        guard let server else { return }
        island?.attemptEventSocket(server.start)
    }

    /// Starts or stops the dedicated external signals listener according to `Prefs.showExternalSignals`.
    private func applyExternalSignalsPreference() {
        guard Prefs.showExternalSignals else {
            externalStore.stopHousekeeping()
            externalServer?.stop()
            externalServer = nil
            island?.externalSocketResult(nil)
            return
        }
        let path = SocketPaths.externalSocket(in: Paths.support).path
        let server = externalServer ?? ExternalEventServer(path: path, store: externalStore)
        externalServer = server
        do {
            try server.start()
            externalStore.startHousekeeping()
            island?.externalSocketResult(nil)
        } catch {
            externalStore.stopHousekeeping()
            island?.externalSocketResult(error)
        }
    }

    /// The external socket notice's Try Again.
    private func retryExternalServer() {
        applyExternalSignalsPreference()
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        externalStore.stopHousekeeping()
        externalServer?.stop()
        approval?.server.stop()
    }
}

extension HarnessSettingsStore {
    /// The app's runner: `bellhop-hook harness-config read` runs detached, with a 25 s timeout, and its stderr
    /// never reaches the output the store decodes. The reader accepts a snapshot of at most 1 MB, so more output
    /// than that ends as `Run.outputTooLarge` at the source and is never held in memory. The child inherits
    /// the app's environment on purpose, for the reason `Hooks.run` gives: the hook finds ~/.claude and Codex
    /// through HOME, PATH and CODEX_HOME, and reads nothing else from it.
    static let liveRunner: Runner = runner(schedule: nil)

    /// The app's runner with the deadline armed by `schedule`; nil arms the real timer. A test passes its own
    /// to decide when the 25 s deadline fires.
    static func runner(schedule: Run.Schedule?) -> Runner {
        { executable, args, completion in
            Run.detached(executable, args, timeout: 25, discardStderr: true,
                         outputLimit: HarnessContract.maxSnapshotBytes, schedule: schedule, completion: completion)
        }
    }

    /// The app's store. A hook that is missing, too old to know the subcommand or slow ends as a failed
    /// read, which the Agents page shows with Try Again; nothing here can crash.
    static func live(binary: String = Paths.hookBinary.path, schedule: Run.Schedule? = nil) -> HarnessSettingsStore {
        HarnessSettingsStore(binary: binary, runner: runner(schedule: schedule))
    }
}
