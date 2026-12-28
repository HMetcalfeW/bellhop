import AppKit
import BellhopSupport

@main
enum BellhopMain {
    static let delegate = AppDelegate()

    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot") {
            _ = NSApplication.shared
            do {
                try Snapshot.run(dir: i + 1 < args.count ? args[i + 1] : "snapshots")
            } catch {
                NSLog("Bellhop: could not render snapshots: \(error)")
                exit(EXIT_FAILURE)
            }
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
/// agent, or Allow and Deny on for an agent), so a default install never listens. A failed `start()`
/// is logged and recorded in `socketStatus`, and leaves approval unavailable; the hook then falls
/// back to the normal prompt.
/// `limits` is for tests of the flow, which give the hook more than the product's 2 s to write its
/// request on a loaded machine. The four local seams default to "off, nothing known", which is
/// the phone-only behaviour.
@MainActor
func makeApprovalPath(
    notifications: PhoneNotifications, presence: PresenceSource, clock: RelayClock, socketPath: String,
    sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
    randomBytes: @escaping (Int) -> Data = ApprovalCoordinator.systemRandom,
    limits: DecisionServer.Limits = DecisionServer.Limits(),
    title: @escaping (String) -> String, audit: @escaping (RelayAuditEntry) -> Void,
    local: @escaping (String) -> Bool = { _ in false },
    sessionKnown: @escaping (String, String) -> Bool = { _, _ in false },
    onLocalChange: @escaping ([LocalRequest]) -> Void = { _ in },
    onLocalDecision: @escaping (LocalRequest, ReplyDecision) -> Void = { _, _ in },
    socketStatus: ApprovalSocketStatus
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
            guard let server else { return false }
            guard listen else {
                server.stop()
                return true
            }
            do {
                try server.start()
                return true
            } catch {
                NSLog("Bellhop: could not listen on \(socketPath): \(error)")
                return false
            }
        },
        socketStatus: socketStatus,
        local: local, sessionKnown: sessionKnown, onLocalChange: onLocalChange, onLocalDecision: onLocalDecision)
    link.coordinator = coordinator
    coordinator.start()
    return ApprovalPath(server: server, coordinator: coordinator)
}

/// Joins the approval path to the rest of the app: the saved switch, the session store, the island and
/// the event socket. The app and the end-to-end tests both build it, so a dropped connection fails a test.
@MainActor
final class ApprovalWiring {
    /// What the callbacks reach once the island exists, and what a test watches them do.
    private final class Link {
        weak var island: IslandController?
        var changed: (([LocalRequest]) -> Void)?
        var decided: ((LocalRequest, ReplyDecision) -> Void)?
    }

    let path: ApprovalPath
    var coordinator: ApprovalCoordinator { path.coordinator }
    /// The switch the island holds: the saved setting, with the coordinator told after every write.
    let localApproval: LocalApprovalControls
    private let store: SessionStore
    private let link = Link()

    /// Chains onto `store.onRemove`, so set that first.
    init(
        store: SessionStore, controls: LocalApprovalControls,
        notifications: PhoneNotifications, presence: PresenceSource, clock: RelayClock, socketPath: String,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        randomBytes: @escaping (Int) -> Data = ApprovalCoordinator.systemRandom,
        limits: DecisionServer.Limits = DecisionServer.Limits(),
        audit: @escaping (RelayAuditEntry) -> Void,
        socketStatus: ApprovalSocketStatus
    ) {
        self.store = store
        let link = self.link
        let path = makeApprovalPath(
            notifications: notifications, presence: presence, clock: clock, socketPath: socketPath,
            sleep: sleep, randomBytes: randomBytes, limits: limits,
            title: { [weak store] id in
                MainActor.assumeIsolated { store?.sessions[id].flatMap(PhoneNotifications.alertTitle) ?? "" }
            },
            audit: audit,
            local: { controls.bucketIsOn($0) },
            sessionKnown: { [weak store] agent, id in
                MainActor.assumeIsolated { store?.shows(agent: agent, sessionID: id) ?? false }
            },
            onLocalChange: { [link] requests in
                MainActor.assumeIsolated {
                    link.island?.approvalsChanged()
                    link.changed?(requests)
                }
            },
            onLocalDecision: { [weak store, link] request, decision in
                MainActor.assumeIsolated {
                    store?.answeredLocally(request)
                    link.decided?(request, decision)
                }
            },
            socketStatus: socketStatus)
        self.path = path
        localApproval = controls.notifying(path.coordinator)
        // A row that goes (Remove session, /clear, the session ending) takes its requests with it.
        let previous = store.onRemove
        store.onRemove = { [weak coordinator = path.coordinator] id in
            previous?(id)
            MainActor.assumeIsolated { coordinator?.handBack(sessionID: id) }
        }
    }

    func attach(to island: IslandController) {
        link.island = island
        island.approvals = path.localApprovals
        island.localApproval = localApproval
    }

    /// A hook event from the event socket. A request the event ends is ended before the store reacts,
    /// so the audit names the event and not the row's removal.
    func ingest(_ envelope: [String: Any]) {
        coordinator.sessionMoved(envelope: envelope)
        store.ingest(envelope)
    }

    /// Tests watch what the callbacks were handed; the app watches nothing.
    func observe(changed: (([LocalRequest]) -> Void)? = nil, decided: ((LocalRequest, ReplyDecision) -> Void)? = nil) {
        link.changed = changed
        link.decided = decided
    }
}

extension ApprovalPath {
    /// What the island holds to show, answer and hand back the requests the coordinator lists.
    var localApprovals: LocalApprovals {
        LocalApprovals(
            requests: { [coordinator] in MainActor.assumeIsolated { coordinator.localRequests } },
            decide: { [coordinator] id, decision in
                MainActor.assumeIsolated { coordinator.decideLocally(id, decision) }
            },
            handBack: { [coordinator] sessionID in
                MainActor.assumeIsolated { coordinator.handBack(sessionID: sessionID) }
            })
    }
}

extension LocalApprovalControls {
    /// The same setting, with the coordinator told after every write (the user's, and the one that
    /// puts a switch back off after a failed change), so a switch turned off closes its cards at once.
    func notifying(_ coordinator: ApprovalCoordinator) -> LocalApprovalControls {
        LocalApprovalControls(isOn: isOn, set: { [set, weak coordinator] on, agent in
            set(on, agent)
            MainActor.assumeIsolated { coordinator?.localSettingChanged() }
        })
    }

    /// The coordinator asks with the agent's name ("claude", "codex"), which may be one nothing knows;
    /// `isOn` is false for any agent without a switch.
    func bucketIsOn(_ bucket: String) -> Bool { isOn(AgentID(rawValue: bucket)) }
}

extension SessionStore {
    /// A request is offered only for a session of that agent that the store already shows.
    func shows(agent: String, sessionID: String) -> Bool {
        sessions[sessionID].map { $0.agent == agent } ?? false
    }

    /// The request was answered in Bellhop: its row stops asking.
    func answeredLocally(_ request: LocalRequest) {
        permissionAnswered(sessionID: request.sessionID, agentID: request.agentID,
                           transcriptPath: request.transcriptPath, tool: request.tool)
    }
}

extension ApprovalCoordinator {
    /// A hook event the event socket received: what the coordinator needs to end a request that the
    /// event shows was answered in the terminal or abandoned.
    func sessionMoved(envelope: [String: Any]) {
        guard let event = envelope["event"] as? [String: Any],
              let sessionID = event["session_id"] as? String, let name = event["hook_event_name"] as? String
        else { return }
        sessionMoved(agent: envelope["agent"] as? String ?? AgentID.claude.rawValue, sessionID: sessionID,
                     agentID: AgentSession.agentID(event), event: name, tool: event["tool_name"] as? String,
                     input: event["tool_input"] as? [String: Any], transcriptPath: CodexRollout.transcriptPath(in: event))
    }
}

extension NewTaskSources {
    /// Runs the hook binary for `codex-models`. Stdout only: the helper prints a note on stderr when
    /// the account's list did not answer, and that note must not land in front of the JSON.
    static let hookRunner: CodexModelCatalog.Runner = { executable, args, completion in
        Run.detached(executable, args, discardStderr: true, completion: completion)
    }

    /// Claude's settings files, Codex's model list and folder settings, and Bellhop's last choices.
    /// Only `BELLHOP_HOME` is read from the environment here.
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
            memory: TaskChoiceMemory(file: Paths.support.appendingPathComponent("new-task.json")),
            codexSettings: HarnessSettingsStore.live(),
            terminal: .live(profileWindowsVerified: true))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = SessionStore()
    let history = HistoryStore()
    private let externalStore = ExternalNoticeStore()
    private let usage = TaskUsage(showCodex: Prefs.showCodexUsage, refreshUsageWhileIdle: Prefs.refreshUsageWhileIdle,
                                  idleIO: IdleUsageIO(query: IdleUsageReader.read))
    private var usageMonitoring: MacUsageMonitoring?
    private var server: EventServer?
    private var externalServer: ExternalEventServer?
    private var approval: ApprovalWiring?
    private var island: IslandController?
    private var hotKey: HotKey?
    private var pullRequests: PullRequestWatcher?
    private var smartText: SmartTextService?
    private var updateTimer: Timer?
    @MainActor private var showingStorageQuitAlert = false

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
        store.subagentMetaLookup = ClaudeSubagentMeta.read
        store.codexThreads = .live
        store.loadSpool()

        let server = EventServer(path: Paths.socket) { [weak self] envelope in
            guard EventServer.acceptsHookEnvelope(envelope) else { return }
            self?.usage.receive(envelope)
            guard envelope["kind"] as? String != AgyPlanReading.kind else { return }
            if let approval = self?.approval { approval.ingest(envelope) } else { self?.store.ingest(envelope) }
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
                                                    externalAlertsEnabled: { Prefs.externalPhoneAlerts },
                                                    audit: { audit.log($0) })
        let approval = ApprovalWiring(
            store: store, controls: .live, notifications: phoneNotifications, presence: SystemPresence(),
            clock: clock, socketPath: DecisionServer.socketPath, audit: { audit.log($0) }, socketStatus: .app)
        self.approval = approval

        let usageMonitoring = MainActor.assumeIsolated {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return MacUsageMonitoring(storage: StorageWatch(support: Paths.support, home: home),
                                      resources: ResourceWatch(),
                                      caches: home.appendingPathComponent("Library/Caches", isDirectory: true))
        }
        self.usageMonitoring = usageMonitoring
        let island = IslandController(store: store, history: history, externalStore: externalStore,
                                      taskUsage: usage, phoneNotifications: phoneNotifications,
                                      appearance: SettingsServices.appearance(), privacyDefaults: .standard,
                                      makeResourceSample: {
                                          let sampler = MacResourceSampler()
                                          return { await sampler.sample() }
                                      }, usageMonitoring: usageMonitoring)
        island.externalPeekViewReady = false
        island.harnessStore = .live()
        approval.attach(to: island)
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
        startIdleUsageMonitoring()

        // The island exists now, so a failure here can be said in it.
        island.retryEventSocket = { [weak self] in self?.retryEventServer() }
        island.eventSocketResult(socketFailure)
        island.retryExternalSocket = { [weak self] in self?.retryExternalServer() }
        applyExternalSignalsPreference()
        island.restartApp = { AppRelauncher.live().restart() }
        island.updateWatch = UpdateWatch.live()
        // Nil in a source build: the island then has no updater at all, and `--snapshot` never gets here.
        island.updates = MainActor.assumeIsolated { Updates.live() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateWatch.pollInterval, repeats: true) { [weak island] _ in
            island?.checkForUpdate()
        }
        island.checkForUpdate()

        store.startHousekeeping()
    }

    private func startIdleUsageMonitoring() {
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(usageWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        notifications.addObserver(self, selector: #selector(usageDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        usage.startIdleUsageMonitoring()
        MainActor.assumeIsolated { usageMonitoring?.start() }
    }

    @objc private func usageWillSleep() {
        usage.setIdleUsageSleeping(true)
        MainActor.assumeIsolated { usageMonitoring?.setSleeping(true) }
    }

    @objc private func usageDidWake() {
        usage.setIdleUsageSleeping(false)
        MainActor.assumeIsolated { usageMonitoring?.setSleeping(false) }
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

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.storageTerminationReply(monitoring: usageMonitoring, reply: sender.reply(toApplicationShouldTerminate:),
                                     showBlockedQuit: { [weak self] message in
            self?.showStorageQuitAlert(message, in: sender)
        })
    }

    @MainActor static func storageTerminationReply(
        monitoring: MacUsageMonitoring?,
        reply: @escaping @MainActor (Bool) -> Void,
        showBlockedQuit: @escaping @MainActor (String) -> Void
    ) -> NSApplication.TerminateReply {
        let waiting = monitoring?.deferQuitForConsent { allow in
            reply(allow)
            guard !allow else { return }
            if monitoring?.content.needsClearRetry == true {
                showBlockedQuit("Bellhop couldn’t confirm that your saved monitoring settings were cleared. "
                                + "Open This Mac, expand Storage, and choose Try Again.")
            } else {
                showBlockedQuit("Bellhop is still saving your Storage settings. "
                                + "Wait a moment, then try quitting again.")
            }
        }
        return waiting == true ? .terminateLater : .terminateNow
    }

    @MainActor private func showStorageQuitAlert(_ message: String, in app: NSApplication) {
        // Let AppKit return to its normal event loop before entering the alert’s modal loop.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.showingStorageQuitAlert else { return }
            self.showingStorageQuitAlert = true
            defer { self.showingStorageQuitAlert = false }
            let alert = NSAlert()
            alert.messageText = "Bellhop couldn’t quit"
            alert.informativeText = message
            app.activate()
            alert.runModal()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        usage.stopIdleUsageMonitoring()
        MainActor.assumeIsolated { usageMonitoring?.stop() }
        server?.stop()
        externalStore.stopHousekeeping()
        externalServer?.stop()
        approval?.path.server.stop()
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
