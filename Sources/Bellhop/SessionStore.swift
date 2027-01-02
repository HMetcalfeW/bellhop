import BellhopSupport
import Darwin
import Foundation
import Observation

enum Paths {
    /// Bellhop's support folder. Tests must set it (`TestEnv.support`) before anything reads it: under a
    /// test run, reading the real folder stops the run, so no test can write a spool file into the owner's.
    static var support: URL {
        get {
            if let override { return override }
            if runningUnderTests { preconditionFailure("tests must set TestEnv.support") }
            return realSupport
        }
        set { override = newValue }
    }
    private static var override: URL?
    private static let realSupport = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
    /// True only in a test process: XCTest loaded, or the runner (xctest, or SwiftPM's Swift Testing helper) is the
    /// process. The app is neither, so the guard above cannot fire in it.
    private static let runningUnderTests: Bool = {
        let name = ProcessInfo.processInfo.processName
        return NSClassFromString("XCTestCase") != nil || name.hasPrefix("xctest") || name.contains("testing-helper")
            || Bundle.main.bundlePath.hasSuffix(".xctest")
    }()
    static var socket: String { SocketPaths.eventSocket(in: support).path }
    static var spool: URL { support.appendingPathComponent("sessions", isDirectory: true) }
    static var hookBinary: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bellhop-hook") }

    static func spoolFile(_ id: String) -> URL? {
        let safe = !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return safe ? spool.appendingPathComponent("\(id).json") : nil
    }

    static func ensure() {
        try? FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
    }
}

@Observable
final class SessionStore {
    private(set) var sessions: [String: AgentSession] = [:]
    private(set) var liveHookAgents: Set<AgentID> = []
    /// Incremented whenever a live session is added, removed, or reset to a new session lifetime.
    private(set) var lifecycleGeneration: UInt64 = 0
    /// Incremented whenever any live session's terminal routing evidence, directory, origin, or pin changes.
    private(set) var routingRevision: UInt64 = 0
    @ObservationIgnored private var sessionRoutingRevisions: [String: UInt64] = [:]
    @ObservationIgnored private(set) var liveSessionHookAgents: Set<AgentID> = []
    @ObservationIgnored private var hookReceiptRevisions: [AgentID: Int] = [:]

    /// Called after a live event moves a session to a new phase, or gives one that stays in Failed a failure to
    /// announce, which is passed as coming from `.working`.
    @ObservationIgnored var onTransition: ((AgentSession, Phase) -> Void)?
    /// A transition uncovered on another row by a worker's hook, for the Mac only.
    @ObservationIgnored var onLocalTransition: ((AgentSession, Phase) -> Void)?
    /// A live worker event ended another row's wait for phone notifications.
    @ObservationIgnored var onIndirectWorkerAttentionEnded: ((String) -> Void)?
    /// A live Mac alert while the phase stays `.attention`: a pending worker review gives way to a prompt or a
    /// failure, a failure over worker permissions gives way to a prompt, or a question over such a failure goes.
    @ObservationIgnored var onWorkerReviewEscalation: ((AgentSession) -> Void)?
    /// A live Mac sound when a replayed wait already holds the row in attention.
    @ObservationIgnored var onLiveAttentionSound: ((AgentSession, AgentSession.AttentionSound) -> Void)?
    @ObservationIgnored private var queuedAttentionWaits: [UUID: AgentSession.AttentionSound.WorkerWait] = [:]
    /// Called at the end of a live event (never during replay) with the session as it now stands and the
    /// hook event's name. Smart text is the only user.
    @ObservationIgnored var onLiveEvent: ((AgentSession, _ hookEvent: String) -> Void)?
    private(set) var briefActivity: [String: BriefActivity] = [:]
    @ObservationIgnored private(set) var briefReceiptOrder: UInt64 = 0

    struct BriefReceipt {
        let order: UInt64
        let at: Date
    }

    struct BriefActivity: Equatable {
        struct Event: Equatable {
            let receiptOrder: UInt64
            let at: Date
        }

        struct Outcome: Equatable {
            let event: Event
            let failed: Bool
            var awaitingClassification: Bool
        }

        var requests: [UUID: Event] = [:]
        var outcome: Outcome?
    }
    /// Called when a live (not replayed) event stores a session the store did not have. The first-run
    /// guide uses it to know a first session arrived.
    @ObservationIgnored var onAdd: ((AgentSession) -> Void)?
    /// Called after an agent's first live event or first session receipt, following `onAdd` if it adds a session.
    @ObservationIgnored var onReceipt: (() -> Void)?
    @ObservationIgnored private var receiptArrived = false
    /// Called after a session is dropped (SessionEnd, /clear, or its process vanished).
    @ObservationIgnored var onRemove: ((String) -> Void)?
    /// Finds a title outside the hook stream: (agent, session id, transcript path) -> title.
    @ObservationIgnored var titleLookup: ((_ agent: String, _ id: String, _ transcriptPath: String?) -> String?)?
    /// Finds the title the agent generated for a thread, same arguments as `titleLookup`. Nil (the default, so
    /// tests never read the real `~/.codex`) turns it off.
    @ObservationIgnored var generatedTitleLookup: ((_ agent: String, _ id: String, _ transcriptPath: String?) -> String?)?
    /// Finds a model and a Codex originator outside the hook stream, same arguments as `titleLookup`.
    @ObservationIgnored var detailsLookup: ((_ agent: String, _ id: String, _ transcriptPath: String?) -> TitleLookup.Details?)?
    /// Finds a Claude subagent's model and effort from the session transcript's path and its agent id.
    /// Nil (the default, so tests and snapshots never read a real home) turns it off.
    @ObservationIgnored var subagentMetaLookup: ((_ transcriptPath: String, _ agentID: String) -> ClaudeSubagentMeta.Info?)?
    @ObservationIgnored private var timer: Timer?
    /// Replayed from the spool and not yet confirmed by a live event.
    @ObservationIgnored private var restored: Set<String> = []
    /// Rows that have used spool history, even if a live hook opened or later confirmed them.
    @ObservationIgnored private var replayedRows: Set<String> = []
    /// When the spool was first read: what is older was there before Bellhop was watching, which no
    /// session's own times can tell.
    @ObservationIgnored private var watchingSince: Date?
    /// Per session, per background shell: consecutive prune ticks its process was not found.
    @ObservationIgnored private var shellMisses: [String: [String: Int]] = [:]
    /// Removed by the user. Hidden until a prompt, a session start or a tool call says it is in use again.
    @ObservationIgnored private var dismissed: Set<String> = []
    /// A delayed hook from the previous lifetime must not recreate an explicitly ended session.
    @ObservationIgnored private var endedSessions: [String: EndedSession] = [:]
    /// Per Codex session, the exact TUI process (pid and start time) a sweep first matched to it.
    /// From then on that process is the only evidence of the session being alive.
    @ObservationIgnored private var tuiPins: [String: CodexTerminals.Identity] = [:]
    /// When a sweep last guessed an unpinned session's TUI to be there; restarts its grace.
    @ObservationIgnored private var tuiSeenAt: [String: Date] = [:]
    /// Per Codex thread, the one TUI that could have created it, found when a sweep first saw the
    /// thread fresh. In memory only: a restart forgets it, and supersession falls back to ambiguity.
    @ObservationIgnored private var tuiCreators: [String: CodexTerminals.Identity] = [:]
    /// Threads a sweep has looked at once: the creator is only ever decided on the first look.
    @ObservationIgnored private var tuiSwept: Set<String> = []
    /// Per pinned session: consecutive sweeps that found its process gone.
    @ObservationIgnored private var tuiMisses: [String: Int] = [:]
    /// Per unpinned Codex session, the one TUI that was alone in its directory the first time a
    /// sweep looked. Only that TUI may later stand in for it by the lone-TUI guess (`jumpHints`).
    @ObservationIgnored private var tuiLone: [String: CodexTerminals.Identity] = [:]
    /// Per Codex thread, the TUI its own evidence named at the last sweep (`Sweep.supersessionTUI`).
    @ObservationIgnored private var tuiEvidence: [String: CodexTerminals.Identity] = [:]
    /// Per Claude session, when its pid's process started, as the hook reported it. A pid alone is
    /// reused; a live pid with another start time is another process (`Liveness.isGone`).
    @ObservationIgnored private var pidStarts: [String: Double] = [:]
    /// Claude sessions the user removed whose process was still running at the time. Recent must not
    /// offer them: resuming would start a second `claude --resume` on a session that is open.
    /// Observed, because the history list reads it (`HistoryStore.hide`).
    private(set) var runningDismissed: Set<String> = []
    @ObservationIgnored private var dismissedProcess: [String: (pid: Int32, started: Double?)] = [:]
    @ObservationIgnored private var sweeping = false
    /// What the Codex TUI check reads; tests replace it.
    @ObservationIgnored var codexSources: CodexTerminals.Sources = .live
    /// Codex's thread records, for rows made from a running TUI that has sent no hook. Nil (the
    /// default, so tests never read the real `~/.codex`) turns that discovery off.
    @ObservationIgnored var codexThreads: CodexDiscovery.Threads?
    /// TUI processes that already made a row. One process makes at most one, so a row removed while
    /// its process runs (superseded by `/new`, say) is not made again at the next sweep.
    @ObservationIgnored private var discovered: Set<CodexTerminals.Identity> = []

    // Store access, scheduling, and result delivery share the caller's UI thread. Workers
    // receive value snapshots only; never read observable state from the utility queue.
    @ObservationIgnored private static let metadataQueue = DispatchQueue(label: "bellhop.metadata", qos: .utility)
    @ObservationIgnored private let metadataWork: (@escaping () -> Void) -> Void
    @ObservationIgnored private let metadataDelivery: (@escaping () -> Void) -> Void
    @ObservationIgnored private let metadataRetry: (@escaping () -> Void) -> Void
    @ObservationIgnored private let scheduleRolloutFallback: (@escaping () -> Void) -> Void
    @ObservationIgnored var branchLookup: ((String) -> String?)?
    /// Called after each checkout sweep has been applied; the pull request watcher decides what to do.
    @ObservationIgnored var onCheckoutSweep: (() -> Void)?
    @ObservationIgnored private var headCache = Git.HeadCache()
    @ObservationIgnored private var checkoutSweeping = false
    /// Open pull requests, per repository (`Git.Checkout.repository`).
    @ObservationIgnored private var pullRequests: [String: PullRequestList] = [:]
    /// Per repository, the `owner/repo` names its last list with any link used: an empty list names none.
    @ObservationIgnored private var pullRequestRepositories: [String: Set<String>] = [:]
    /// The pull request switch is on and gh is installed; the watcher says so.
    @ObservationIgnored private var showsOpenedPullRequests = false
    @ObservationIgnored private var branchRequests: [String: UUID] = [:]
    /// Identifies a live row even when its session ID is reused.
    @ObservationIgnored private var sessionContexts: [String: UUID] = [:]
    @ObservationIgnored private var titleApplied: [String: Int] = [:]
    @ObservationIgnored private var metadataRevision = 0
    @ObservationIgnored private var modelRevision: [String: Int] = [:]
    @ObservationIgnored private var originatorRevision: [String: Int] = [:]
    @ObservationIgnored private var pendingDetails: [String: Int] = [:]
    @ObservationIgnored private var codexSubagents = CodexSubagents()
    @ObservationIgnored private var codexMetadataRequests: [String: UUID] = [:]
    /// Reads of a subagent's model so far: per Claude session then agent id, and per Codex worker id.
    /// The counts stay until the session (Claude) or worker (Codex) is removed, so a subagent that
    /// leaves the list and comes back does not get a fresh allowance.
    @ObservationIgnored private var claudeSubagentReads: [String: [String: SubagentModelRead]] = [:]
    @ObservationIgnored private var codexModelReads: [String: SubagentModelRead] = [:]
    private static let subagentModelReadLimit = 3
    /// Codex writes a worker's thread row some moments after its first event.
    private static let codexModelReadSpacing: TimeInterval = 2

    private struct SubagentModelRead {
        var attempts = 0
        var inFlight: UUID?
        var lastStartedAt: Date?
    }
    @ObservationIgnored private var codexRequestCutoffs: [String: Date] = [:]
    @ObservationIgnored private var codexWorkerCutoffs: [String: Date] = [:]
    @ObservationIgnored private var codexRolloutBatches: [String: CodexRolloutBatch] = [:]
    @ObservationIgnored private var codexRolloutJobs: [String: Set<UUID>] = [:]
    @ObservationIgnored private var codexOwnRolloutChecks: Set<String> = []
    /// Rollout paths already read as one of the session's workers, so their later events are placed
    /// at once rather than holding the session behind another read.
    @ObservationIgnored private var codexWorkerRollouts: [String: [String: CodexRollout.SubagentMeta]] = [:]
    @ObservationIgnored private var codexProvisionalWorkers: [String: ProvisionalCodexWorker] = [:]
    @ObservationIgnored private var approvalObservedAt = Date.distantPast
    @ObservationIgnored private var pruneAfterSpoolReplay = false
    @ObservationIgnored private var recoveringSpool = false
    @ObservationIgnored private var spoolReload: URL?
    @ObservationIgnored private var liveEndsDuringSpoolRecovery: [String: [String: Date]] = [:]
    @ObservationIgnored var codexHome = CodexHistory.defaultDB.deletingLastPathComponent()
    /// Where the hook spools Codex callbacks, when not the app's own; a test points it at its own directory.
    @ObservationIgnored var codexSpoolDirectory: URL?
    private var codexSpool: URL { codexSpoolDirectory ?? Paths.spool }

    /// Wall time for session lifetimes and spool housekeeping; tests can replace it.
    @ObservationIgnored var clock: () -> Date = Date.init
    /// Exact kernel start-time reader for a live non-zombie process; tests replace it for fake PIDs.
    @ObservationIgnored var exactProcessStartLookup: (Int32) -> ProcessTree.KernelStartTime? = {
        ProcessTree.startTime(of: $0)
    }

    private struct RouteSnapshot: Equatable {
        let agent: String
        let pid: Int32
        let tty: String?
        let tuiBound: Bool
        let env: [String: String]
        let routeEvidence: TerminalRouteEvidence?
        let cwd: String
        let launchCwd: String?
        let origin: CodexOrigin
        let checkoutPath: String?
        let pin: CodexTerminals.Identity?

        init(_ s: AgentSession, pin: CodexTerminals.Identity?) {
            agent = s.agent
            pid = s.pid
            tty = s.tty
            tuiBound = s.tuiBound
            env = s.env
            routeEvidence = s.routeEvidence
            cwd = s.cwd
            launchCwd = s.launchCwd
            origin = s.origin
            checkoutPath = s.checkout?.path
            self.pin = pin
        }
    }

    private struct EndedSession {
        static let attentionLifetime: TimeInterval = 15
        let at: Date
        var suspended: AgentSession.SuspendedAttention?
        let suspendedUntil: Date
    }

    init(metadataWork: @escaping (@escaping () -> Void) -> Void = { SessionStore.metadataQueue.async(execute: $0) },
         metadataDelivery: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         metadataRetry: @escaping (@escaping () -> Void) -> Void = {
             SessionStore.metadataQueue.asyncAfter(deadline: .now() + 0.5, execute: $0)
         },
         scheduleRolloutFallback: @escaping (@escaping () -> Void) -> Void = {
             DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: $0)
         }) {
        self.metadataWork = metadataWork
        self.metadataDelivery = metadataDelivery
        self.metadataRetry = metadataRetry
        self.scheduleRolloutFallback = scheduleRolloutFallback
    }

    /// Subagents running across all live sessions.
    var runningSubagentTotal: Int {
        sessions.values.reduce(0) { $0 + $1.runningSubagentCount }
    }

    var ordered: [AgentSession] { ordered(localWaiting: []) }

    /// Most urgent first. A live approval card in `localWaiting` makes its session a real request.
    func ordered(localWaiting: Set<String>) -> [AgentSession] {
        sessions.values.sorted {
            ($0.urgency(localWaiting: localWaiting), $0.startedAt, $0.id)
                < ($1.urgency(localWaiting: localWaiting), $1.startedAt, $1.id)
        }
    }

    var questionIndex: QuestionIndex {
        QuestionIndex(sessions: ordered, context: sessionContext(for:))
    }

    func prepareAttentionSound(_ proposed: AgentSession.AttentionSound?, in session: AgentSession,
                               allowReplacement: Bool)
        -> AgentSession.AttentionSound? {
        // A replayed Claude request can keep the row in attention across gaps between live waits.
        let tracksLiveWait = allowReplacement && session.agent == "claude"
        guard let sound = proposed ?? (tracksLiveWait ? liveHumanAttentionSound(for: session) : session.attentionSound)
        else { return nil }
        let humanOnly = sound.wait?.humanOnly == true
        let live = liveAttentionSoundIDs(in: session, humanOnly: humanOnly)
        let alternatives = allowReplacement ? session.trackedBriefRequests
            .filter { $0.id != sound.requestID && live.contains($0.id) }
            .sorted { $0.at > $1.at }.map(\.id) : []
        let ranked = [sound.requestID] + alternatives
        let candidates = allowReplacement ? ranked + Array(live.subtracting(ranked)) : ranked
        for requestID in candidates where live.contains(requestID) {
            let worker = attentionSoundWorker(requestID, in: session)
            guard queueAttentionSound(requestID, in: session, worker: worker, claim: requestID) else { continue }
            var wait = sound.wait
            if session.agent == "codex", wait == nil {
                // A replayed request can keep this row in attention after its last live request clears.
                let carried = allowReplacement ? live : liveWorkerPermissionSoundIDs(in: session)
                let initialWait = AgentSession.AttentionSound.WorkerWait(
                    carried: carried, eligible: carried, workerPermissionOnly: !allowReplacement,
                    requiresSurvivor: !allowReplacement)
                sound.episode.track([initialWait])
                wait = initialWait
            }
            if allowReplacement, session.agent == "codex" {
                // A chime covers the live human prompts sharing this wait.
                for prompt in liveAttentionSoundIDs(in: session, humanOnly: true) where prompt != requestID {
                    let owner = attentionSoundWorker(prompt, in: session)
                    _ = queueAttentionSound(prompt, in: session, worker: owner, claim: requestID)
                }
                queuedAttentionWaits[requestID] = wait
            }
            return .init(episode: sound.episode, requestID: requestID, wait: wait, hostedWorker: worker)
        }
        return nil
    }

    private func attentionSoundWorker(_ request: UUID, in session: AgentSession) -> String? {
        session.waitingSubagentIDs.first {
            liveWorkerAttentionSoundIDs($0, root: session.id).contains(request)
        }
    }

    private func queueAttentionSound(_ request: UUID, in session: AgentSession, worker: String?, claim: UUID) -> Bool {
        if let worker { return codexSubagents.queueAttentionSound(request, for: worker, claim: claim) }
        if codexProvisionalWorkers[session.id]?.detached == true {
            return codexProvisionalWorkers[session.id]?.worker.queueAttentionSound(request, for: session.id,
                                                                                  claim: claim) == true
        }
        return session.agent != "codex" || sessions[session.id]?.queueAttentionSound(request, claim: claim) == true
    }

    private func attentionSoundClaim(in session: AgentSession, among requests: Set<UUID>) -> UUID? {
        guard !requests.isEmpty else { return nil }
        func matching(_ claims: [UUID: UUID]) -> UUID? {
            claims.first(where: { requests.contains($0.key) })?.value
        }
        if let claim = matching(session.attentionSoundClaims) { return claim }
        if let provisional = codexProvisionalWorkers[session.id], provisional.detached,
           let claim = matching(provisional.worker.attentionSoundClaims(for: session.id)) { return claim }
        return session.waitingSubagentIDs.lazy.compactMap { matching(self.codexSubagents.attentionSoundClaims(for: $0)) }.first
    }

    func soundMomentForQueuedFailureRepeat(_ sound: AgentSession.AttentionSound, in sessionID: String,
                                           since alertSince: Date) -> SoundMoment? {
        if let row = sessions[sessionID], row.attentionSound?.episode === sound.episode {
            let moment: SoundMoment? = if row.isFailedBehindWorkerPermission, row.hasKnownFailure,
                                          row.peekAlertSince == alertSince {
                .error
            } else if row.hasOnlyCodexWorkerPermissions {
                .attention
            } else {
                nil
            }
            if let moment {
                let carried = sound.wait?.requests ?? [sound.requestID]
                var pending = false
                for worker in row.permissionOnlyCodexWorkerIDs {
                    for request in liveWorkerAttentionSoundIDs(worker, root: sessionID) where carried.contains(request) {
                        _ = codexSubagents.queueAttentionSound(request, for: worker, claim: sound.requestID)
                        pending = true
                    }
                }
                if pending { return moment }
            }
        }
        return movedWorkerPermissionSoundMoment(sound, from: sessionID)
    }

    func soundMomentForQueuedAttention(_ sound: AgentSession.AttentionSound, in sessionID: String) -> SoundMoment? {
        queuedAttentionWaits[sound.requestID] = nil
        if isAttentionSoundPending(sound, in: sessionID) { return .attention }
        return movedWorkerPermissionSoundMoment(sound, from: sessionID)
    }

    private func movedWorkerPermissionSoundMoment(_ sound: AgentSession.AttentionSound, from sessionID: String)
        -> SoundMoment? {
        // The permission keeps its claim when the worker moves to a different host.
        let roots = codexRoots
        if let worker = sound.hostedWorker, let host = codexSubagents.root(for: worker, among: roots),
           host != sessionID, let row = sessions[host], row.permissionOnlyCodexWorkerIDs.contains(worker),
           codexSubagents.attentionSoundClaims(for: worker)[sound.requestID] == sound.requestID {
            if row.hasOnlyCodexWorkerPermissions,
               liveWorkerAttentionSoundIDs(worker, root: host).contains(sound.requestID) { return .attention }
            if row.isFailedBehindWorkerPermission, row.hasKnownFailure, let failure = row.failedAt,
               liveWorkerAttentionSoundIDs(worker, root: host, after: failure).contains(sound.requestID) { return .error }
        }
        // Promotion can rebuild the request ID while leaving the original chime's claim intact.
        guard sound.wait?.humanOnly != true, sound.episode.host != nil else { return nil }
        for (worker, requests) in codexSubagents.requestsClaimedByAttentionSound(sound.requestID) {
            guard let host = codexSubagents.root(for: worker, among: roots), host != sessionID,
                  let row = sessions[host], row.permissionOnlyCodexWorkerIDs.contains(worker),
                  row.isFailedBehindWorkerPermission, row.hasKnownFailure, let failure = row.failedAt
            else { continue }
            let live = liveWorkerAttentionSoundIDs(worker, root: host, after: failure)
            if !live.isDisjoint(with: requests) { return .error }
        }
        return nil
    }

    private func isAttentionSoundPending(_ sound: AgentSession.AttentionSound, in sessionID: String) -> Bool {
        var target = (id: sessionID, episode: sound.episode)
        var allowed = sound.wait?.requests
        // Promotion removes the source row, so an alert can follow successive hosts.
        while let host = target.episode.host {
            if let wait = host.wait {
                let requests = wait.requests
                allowed = allowed?.intersection(requests) ?? requests
            }
            target = (host.id, host.episode)
        }
        if let provisional = codexProvisionalWorkers[target.id], let held = provisional.heldAttentionSound,
           held.episode === target.episode {
            let live = survivingAttentionSoundRequests(held, root: target.id, after: provisional.ancestryCutoff)
            if live.values.contains(where: { !(allowed?.intersection($0) ?? $0).isEmpty }) { return true }
        }
        let session = sessions[target.id]
        let promotedWait = sound.wait?.humanOnly != true && target.episode !== sound.episode
        if promotedWait, let session, session.phaseForDisplay == .attention,
           session.attentionSound?.episode === target.episode {
            let pending = (allowed ?? liveAttentionSoundIDs(in: session)).contains { request in
                // The other row's chime may have played already or lost its request in the move.
                let competingWait = attentionSoundClaim(in: session, among: [request]).flatMap { queuedAttentionWaits[$0] }
                return competingWait?.requests.contains(request) != true
                    && hasAttentionSound(request, in: session, allowLive: false)
            }
            if pending {
                carryWorkerPermissionSoundClaim(sound.requestID, in: session, allowed: allowed)
                return true
            }
        } else if !promotedWait, let session, session.phaseForDisplay == .attention {
            let current = session.attentionSound
            let sameEpisode = current?.episode === sound.episode
            let pending: Bool
            if let allowed {
                pending = hasCarriedAttentionSound(allowed, in: session, claim: sound.requestID)
            } else if let current {
                // The original request can survive a reordered lifecycle. A replacement must stay in the same wait.
                pending = current.requestID == sound.requestID ||
                    hasAttentionSound(sound.requestID, in: session, allowLive: sameEpisode)
            } else {
                pending = false
            }
            if pending {
                if sameEpisode { carryWorkerPermissionSoundClaim(sound.requestID, in: session, allowed: allowed) }
                return true
            }
        }
        // A worker's claim follows its live request, even back to a row whose wait ended during the move.
        let roots = codexRoots
        for (worker, requests) in codexSubagents.requestsClaimedByAttentionSound(sound.requestID) {
            guard let host = codexSubagents.root(for: worker, among: roots),
                  let row = sessions[host], row.phaseForDisplay == .attention, row.waitingSubagentIDs.contains(worker)
            else { continue }
            let live = liveWorkerAttentionSoundIDs(worker, root: host, humanOnly: sound.wait?.humanOnly == true)
            if !live.isDisjoint(with: requests) { return true }
        }
        if sound.wait?.workerPermissionOnly != true, roots.contains(where: { host in
            guard host != target.id, let row = sessions[host], row.phaseForDisplay == .attention else { return false }
            let live = row.liveHumanAttentionSoundIDs
            return row.attentionSoundClaims.contains { live.contains($0.key) && $0.value == sound.requestID }
        }) {
            return true
        }
        // Replay can rebuild the row before a late start recovers its suspended requests.
        guard !promotedWait, let ended = endedSessions[target.id], clock() < ended.suspendedUntil else { return false }
        return ended.suspended?.containsAttentionSound(sound, in: target.episode, restrictedTo: allowed,
                                                       given: session) == true
    }

    private func carryWorkerPermissionSoundClaim(_ claim: UUID, in session: AgentSession, allowed: Set<UUID>?) {
        // The workers still waiting on this chime carry its claim to any later host.
        if session.hasOnlyPermissionAttention, let detached = codexProvisionalWorkers[session.id], detached.detached {
            let live = detached.liveAttentionSoundIDs(for: session.id)
            let prompts = detached.liveAttentionSoundIDs(for: session.id, humanOnly: true)
            for request in live.subtracting(prompts) where allowed?.contains(request) ?? true {
                _ = queueAttentionSound(request, in: session, worker: nil, claim: claim)
            }
            return
        }
        guard session.hasOnlyCodexWorkerPermissions else { return }
        for worker in session.permissionOnlyCodexWorkerIDs {
            for request in liveWorkerAttentionSoundIDs(worker, root: session.id)
                where allowed?.contains(request) ?? true {
                _ = codexSubagents.queueAttentionSound(request, for: worker, claim: claim)
            }
        }
    }

    private func hasAttentionSound(_ requestID: UUID?, in session: AgentSession, allowLive: Bool) -> Bool {
        if session.hasPendingAttentionSound(requestID, allowLive: allowLive) { return true }
        if let detached = codexProvisionalWorkers[session.id], detached.detached {
            return detached.worker.hasPendingAttentionSound(requestID, for: session.id, allowLive: allowLive,
                                                            after: detached.ancestryCutoff)
        }
        guard session.agent == "codex" else { return false }
        return session.waitingSubagentIDs.contains { worker in
            hasHostedAttentionSound(requestID, worker: worker, root: session.id, allowLive: allowLive)
        }
    }

    private func hasCarriedAttentionSound(_ requests: Set<UUID>, in session: AgentSession, claim: UUID) -> Bool {
        requests.contains { request in
            // Escalating from a worker review can already have queued this prompt's own sound.
            let owner = attentionSoundClaim(in: session, among: [request])
            return (owner == nil || owner == claim) && hasAttentionSound(request, in: session, allowLive: false)
        }
    }

    private func hasHostedAttentionSound(_ requestID: UUID?, worker: String, root: String, allowLive: Bool) -> Bool {
        codexSubagents.hasPendingAttentionSound(requestID, for: worker, allowLive: allowLive,
                                               since: codexRequestCutoffs[root] ?? .distantPast,
                                               after: codexWorkerCutoffs[root] ?? .distantPast)
    }

    private func liveWorkerAttentionSoundIDs(_ worker: String, root: String, after cutoff: Date = .distantPast,
                                            humanOnly: Bool = false) -> Set<UUID> {
        codexSubagents.liveAttentionSoundIDs(for: worker, since: codexRequestCutoffs[root] ?? .distantPast,
                                            after: max(cutoff, codexWorkerCutoffs[root] ?? .distantPast),
                                            humanOnly: humanOnly)
    }

    private func liveWorkerPermissionSoundIDs(in session: AgentSession) -> Set<UUID> {
        // A prompt may briefly cover a permission on the same worker without answering it.
        session.waitingSubagentIDs.reduce(into: []) { requests, worker in
            let live = liveWorkerAttentionSoundIDs(worker, root: session.id)
            let prompts = liveWorkerAttentionSoundIDs(worker, root: session.id, humanOnly: true)
            requests.formUnion(live.subtracting(prompts))
        }
    }

    func liveHumanAttentionSound(for session: AgentSession) -> AgentSession.AttentionSound? {
        session.liveHumanAttentionSound(eligible: liveAttentionSoundIDs(in: session, humanOnly: true))
    }

    private func liveAttentionSoundIDs(in session: AgentSession, humanOnly: Bool = false) -> Set<UUID> {
        let local = humanOnly ? session.liveHumanAttentionSoundIDs
            : session.liveAttentionSoundIDs(since: .distantPast, after: .distantPast)
        if let detached = codexProvisionalWorkers[session.id], detached.detached {
            return local.union(detached.liveAttentionSoundIDs(for: session.id, humanOnly: humanOnly))
        }
        return session.waitingSubagentIDs.reduce(into: local) { requests, worker in
            requests.formUnion(liveWorkerAttentionSoundIDs(worker, root: session.id, humanOnly: humanOnly))
        }
    }

    /// A provisional row and its promoted worker record the same live hook in separate reducers.
    private func rebuiltAttentionSoundIDs(from row: AgentSession, provisional: ProvisionalCodexWorker,
                                          to rebuilt: Set<UUID>, events: [UUID: BriefActivity.Event]) -> [UUID: UUID] {
        let source = provisional.detached ? provisional.briefRequests : (briefActivity[row.id]?.requests ?? [:])
        let local = provisional.detached ? provisional.liveAttentionSoundIDs(for: row.id)
            : row.liveAttentionSoundIDs(since: .distantPast, after: .distantPast)
        let originalIDs = Dictionary(grouping: local) { source[$0]?.receiptOrder }
        let rebuiltIDs = Dictionary(grouping: rebuilt) { events[$0]?.receiptOrder }
        return originalIDs.reduce(into: [:]) { aliases, pair in
            guard let order = pair.key, pair.value.count == 1, let before = pair.value.first,
                  let matches = rebuiltIDs[order], matches.count == 1, let after = matches.first,
                  before != after, source[before] == events[after] else { return }
            aliases[before] = after
        }
    }

    private func survivingAttentionSoundRequests(_ held: ProvisionalCodexWorker.HeldAttentionSound, root: String,
                                                 after cutoff: Date, humanOnly: Bool = false) -> [String: Set<UUID>] {
        held.workerRequests.reduce(into: [:]) { requests, worker in
            let live = worker.value.intersection(liveWorkerAttentionSoundIDs(
                worker.key, root: root, after: cutoff, humanOnly: humanOnly))
            if !live.isEmpty { requests[worker.key] = live }
        }
    }

    func session(forQuestion id: QuestionIndex.Entry.ID) -> AgentSession? {
        guard let context = id.context, sessionContexts[id.sessionID] == context,
              let session = sessionForJump(id.sessionID),
              let request = session.questionRequests.first(where: { $0.id == id.requestID }),
              (0..<(request.wording?.count ?? 1)).contains(id.position) else { return nil }
        return session
    }

    private func updateDetachedAttentionSound(_ episode: AgentSession.AttentionSound.Episode,
                                              in worker: ProvisionalCodexWorker, id: String, opening: Bool,
                                              remapping: () -> [UUID: UUID] = { [:] }) {
        episode.updateWorkerWaits(eligible: { humanOnly in
            var live = worker.liveAttentionSoundIDs(for: id, humanOnly: humanOnly)
            if let held = worker.heldAttentionSound, held.episode === episode {
                live.formUnion(survivingAttentionSoundRequests(
                    held, root: id, after: worker.ancestryCutoff, humanOnly: humanOnly).values.joined())
            }
            return live
        }, opening: opening, remapping: remapping)
    }

    private struct QueuedCodexEvent {
        let envelope: [String: Any]
        let source: EnvelopeSource

        /// Raises a prompt the user has to answer, so it must never be silently dropped.
        var carriesAttention: Bool {
            guard let fields = envelope["event"] as? [String: Any] else { return false }
            switch fields["hook_event_name"] as? String {
            case "PermissionRequest":
                return true
            case "PreToolUse":
                return AgentSession.blockingAttention(fields["tool_name"] as? String ?? "",
                                                      fields["tool_input"] as? [String: Any] ?? [:]) != nil
            case "Notification":
                return ["permission_prompt", "elicitation_dialog"].contains(fields["notification_type"] as? String ?? "")
            default:
                return false
            }
        }
    }

    private enum EnvelopeSource {
        case live(BriefReceipt?), replay, spool

        var isReplay: Bool {
            if case .live = self { return false }
            return true
        }

        var briefReceipt: BriefReceipt? {
            if case .live(let receipt) = self { return receipt }
            return nil
        }
    }

    private struct CodexRolloutBatch {
        static let eventLimit = 64
        let token: UUID
        let path: String
        let ownID: Bool
        var started = false
        // Nil after fallback. Own-ID activity is then recorded on the provisional worker.
        var pending: [QueuedCodexEvent]?
        /// Worker events that arrived after the fallback and could not be placed without the read.
        /// They are applied when the read lands, or by path alone once the read is given up on.
        var deferred: [QueuedCodexEvent] = []
        /// The read was given up on: later events no longer wait for it.
        var released = false

        /// Holds `event`. When the list is full, activity goes first; a prompt is never dropped, so the
        /// oldest one is returned for the caller to show now.
        mutating func hold(_ event: QueuedCodexEvent) -> QueuedCodexEvent? {
            deferred.append(event)
            guard deferred.count > Self.eventLimit else { return nil }
            if let index = deferred.firstIndex(where: { !$0.carriesAttention }) {
                deferred.remove(at: index)
                return nil
            }
            return deferred.removeFirst()
        }
    }

    private struct ProvisionalCodexWorker {
        struct Ancestry {
            let sessionHint: String?
            let rollout: CodexRollout.SubagentMeta?
        }

        struct HeldAttentionSound {
            let episode: AgentSession.AttentionSound.Episode
            var workerRequests: [String: Set<UUID>]
        }

        struct Activity {
            let name: String
            let fields: [String: Any]
            let time: Date
            let snapshot: CodexWorkerRun.Snapshot?
            let replay: Bool
            let openedLive: Bool
            let receipt: BriefReceipt?

            func openedRequests(_ current: [AgentSession.BriefRequest], replacing previous: [AgentSession.BriefRequest])
                -> [(id: UUID, event: BriefActivity.Event)] {
                guard let receipt, time.timeIntervalSince1970.isFinite else { return [] }
                let prior = Set(previous.map(\.id))
                let event = BriefActivity.Event(receiptOrder: receipt.order, at: time)
                return current.filter { $0.at == time && !prior.contains($0.id) }.map { ($0.id, event) }
            }
        }

        let context: UUID
        var activities: [Activity] = []
        var recentRequestEvents: [UUID: BriefActivity.Event] = [:]
        // An unanswered question may outlive the bounded activity and request histories.
        var openQuestionEvents: [UUID: BriefActivity.Event] = [:]
        var truncated = false
        var earliestActivity = Date.distantFuture
        var latestActivity = Date.distantPast
        var announceAdd = false
        var liveReceipt = false
        var detachedSession: AgentSession?
        var hasOnlySocketActivity = true
        var heldAttentionSound: HeldAttentionSound?
        var ancestry: Ancestry?
        var ancestryCutoff = Date.distantPast
        var retriedMetadata = false
        var worker = CodexSubagents()

        var awaitingAnnouncement: Bool { announceAdd || liveReceipt }
        var detached: Bool { detachedSession != nil }
        var briefRequests: [UUID: BriefActivity.Event] {
            recentRequestEvents.merging(openQuestionEvents) { recent, _ in recent }
        }

        func liveAttentionSoundIDs(for id: String, humanOnly: Bool = false) -> Set<UUID> {
            worker.liveAttentionSoundIDs(for: id, since: .distantPast, after: ancestryCutoff, humanOnly: humanOnly)
        }

        func pendingApproval(for id: String) -> CodexSubagents.Request? {
            guard let request = worker.request(for: id), request.time > ancestryCutoff else { return nil }
            return request
        }

        @discardableResult
        mutating func record(_ activity: Activity, id: String, after cutoff: Date = .distantPast) -> Bool {
            if activity.receipt == nil { hasOnlySocketActivity = false }
            earliestActivity = min(earliestActivity, activity.time)
            latestActivity = max(latestActivity, activity.time)
            if activities.count == CodexRolloutBatch.eventLimit {
                activities.removeFirst()
                truncated = true
            }
            activities.append(activity)
            let previous = worker.trackedBriefRequests(for: id)
            let accepted = worker.record(activity.name, id: id, sessionID: id, event: activity.fields, meta: nil,
                                         at: activity.time, snapshot: activity.snapshot, after: cutoff,
                                         openedLive: activity.openedLive)
            if accepted {
                let questions = Set(worker.questions(for: id).map(\.id))
                openQuestionEvents = openQuestionEvents.filter { questions.contains($0.key) }
                for request in activity.openedRequests(worker.trackedBriefRequests(for: id), replacing: previous) {
                    recentRequestEvents[request.id] = request.event
                }
                let excess = recentRequestEvents.count - CodexRolloutBatch.eventLimit
                if excess > 0 {
                    let oldest = recentRequestEvents.sorted { $0.value.receiptOrder < $1.value.receiptOrder }
                    for (id, event) in oldest.prefix(excess) {
                        if questions.contains(id) { openQuestionEvents[id] = event }
                        recentRequestEvents[id] = nil
                    }
                }
            }
            return accepted
        }
    }

    var followUpCount: Int { sessions.values.count(where: \.markedForFollowUp) }

    func sessionContext(for id: String) -> UUID? { sessionContexts[id] }

    @discardableResult
    func setFollowUp(_ marked: Bool, for id: String, context: UUID) -> Bool {
        guard sessionContexts[id] == context, var session = sessions[id], session.markedForFollowUp != marked else { return false }
        session.markedForFollowUp = marked
        sessions[id] = session
        return true
    }

    func ingest(_ envelope: [String: Any], replay: Bool = false) {
        if replay {
            ingest(envelope, source: .replay)
        } else if envelope["synthetic"] as? Bool == true || envelope["event"] == nil {
            ingest(envelope, source: .live(nil))
        } else {
            briefReceiptOrder &+= 1
            ingest(envelope, source: .live(BriefReceipt(order: briefReceiptOrder, at: clock())))
            if envelope["agent"] as? String == "codex" { sweepDeferredSpool() }
        }
    }

    private func ingest(_ envelope: [String: Any], source: EnvelopeSource) {
        guard envelope["agent"] as? String == "codex",
              let event = envelope["event"] as? [String: Any],
              let id = event["session_id"] as? String, !id.isEmpty else {
            applyEnvelope(envelope, source: source)
            return
        }
        let incoming = QueuedCodexEvent(envelope: envelope, source: source)
        if let token = codexRolloutBatches[id]?.token {
            if let count = codexRolloutBatches[id]?.pending?.count {
                codexRolloutBatches[id]?.pending?.append(incoming)
                if count + 1 == CodexRolloutBatch.eventLimit { fallBackCodexRollout(id, token: token) }
            } else {
                applyProvisionalCodexEvent(incoming, id: id, fallbackToken: token)
            }
            return
        }
        guard AgentSession.agentID(event) == nil, let path = CodexRollout.transcriptPath(in: event),
              let impliedID = CodexRollout.rolloutThreadID(path) else {
            applyProvisionalCodexEvent(incoming, id: id)
            return
        }
        if isCodexMainThread(event, of: id) {
            applyEnvelope(envelope, source: source, mainThread: true)
            return
        }
        if let worker = codexWorkerRollouts[id]?[path] {
            applyEnvelope(envelope, source: source, inferred: worker)
            return
        }
        let ownID = impliedID.caseInsensitiveCompare(id) == .orderedSame
        if ownID {
            guard !codexSubagents.knows(id), codexProvisionalWorkers[id]?.detached != true,
                  codexOwnRolloutChecks.insert(id).inserted else {
                applyProvisionalCodexEvent(incoming, id: id)
                return
            }
        }

        // Older hook binaries forward an untagged worker under the root ID. Keep later callbacks
        // for that session behind classification so root phase changes and teardown stay ordered.
        let token = UUID()
        codexRolloutBatches[id] = CodexRolloutBatch(token: token, path: path, ownID: ownID, pending: [incoming])
        startCodexRolloutLookup(id)
        if codexRolloutBatches[id]?.token == token {
            // The metadata queue can be stuck in I/O. Run the deadline independently on the UI queue.
            scheduleRolloutFallback { [weak self] in self?.fallBackCodexRollout(id, token: token) }
        }
    }

    private func startCodexRolloutLookup(_ id: String) {
        // A replacement can queue behind one stalled read. Keep only the latest batch if the ID
        // keeps being reused while both jobs are outstanding.
        guard let batch = codexRolloutBatches[id], !batch.started,
              (codexRolloutJobs[id]?.count ?? 0) < 2 else { return }
        codexRolloutBatches[id]?.started = true
        codexRolloutJobs[id, default: []].insert(batch.token)
        let token = batch.token
        let path = batch.path
        let home = codexHome
        let deliver = metadataDelivery
        metadataWork { [weak self] in
            let found = CodexRollout.classify(path: path, home: home)
            deliver { [weak self] in
                self?.finishCodexRollout(id, token: token, observed: found)
            }
        }
    }

    private func finishCodexRollout(_ id: String, token: UUID, observed: CodexRollout.Classification) {
        codexRolloutJobs[id]?.remove(token)
        if codexRolloutJobs[id]?.isEmpty == true { codexRolloutJobs[id] = nil }
        defer {
            startCodexRolloutLookup(id)
            if sessions[id] == nil, codexRolloutBatches[id] == nil { codexOwnRolloutChecks.remove(id) }
            finishSpoolReplayIfReady()
        }
        guard let batch = codexRolloutBatches[id], batch.token == token else { return }
        let inferred = observed.subagent.flatMap { $0.belongs(to: id) ? $0 : nil }
        if let inferred, !batch.ownID { noteCodexWorkerRollout(batch.path, worker: inferred, of: id) }
        guard let first = batch.pending?.first else {
            codexRolloutBatches[id] = nil
            let provisional = codexProvisionalWorkers[id]
            if let inferred, inferred.id == id, let provisional {
                promoteCodexWorker(id, sessionID: id, inferred: inferred, provisional: provisional)
            } else {
                if observed.isMainThread, briefActivity[id]?.outcome?.awaitingClassification == true {
                    briefActivity[id]?.outcome?.awaitingClassification = false
                }
                announceProvisionalCodexSession(id)
            }
            replayDeferredCodexEvents(batch, id: id, observed: observed, inferred: inferred)
            return
        }
        applyClassifiedCodexEvent(first, id: id, observed: observed, inferred: inferred, ownID: batch.ownID)
        guard codexRolloutBatches[id]?.token == token,
              let pending = codexRolloutBatches.removeValue(forKey: id)?.pending else { return }
        for event in pending.dropFirst() { ingest(event.envelope, source: event.source) }
    }

    /// Applies an event from the batch's rollout once the read has said what that thread is.
    private func applyClassifiedCodexEvent(_ event: QueuedCodexEvent, id: String, observed: CodexRollout.Classification,
                                           inferred: CodexRollout.SubagentMeta?, ownID: Bool) {
        if let inferred {
            applyEnvelope(event.envelope, source: event.source, inferred: inferred)
            return
        }
        let mainThread = !ownID && observed.isMainThread
        guard observed.subagent != nil || mainThread, var fields = event.envelope["event"] as? [String: Any] else {
            applyProvisionalCodexEvent(event, id: id, beginOwnID: ownID)
            return
        }
        // A main thread under another UUID (a resumed or forked thread) is this session's own, so its
        // end and interrupt apply, and it keeps its path as its thread.
        if mainThread {
            applyEnvelope(event.envelope, source: event.source, mainThread: true)
            return
        }
        // Another host's worker never ends this one.
        if CodexRollout.blocksUnclassifiedRootEvent(fields, sessionID: id) { return }
        fields["transcript_path"] = nil
        fields["agent_transcript_path"] = nil
        var envelope = event.envelope
        envelope["event"] = fields
        applyEnvelope(envelope, source: event.source)
    }

    private func noteCodexWorkerRollout(_ path: String, worker: CodexRollout.SubagentMeta, of id: String) {
        // A bound, not an eviction policy: a session with this many worker threads just reads again.
        if codexWorkerRollouts[id]?.count ?? 0 >= 256 { codexWorkerRollouts[id] = nil }
        codexWorkerRollouts[id, default: [:]][path] = worker
    }

    /// The worker a rollout already read as one of this session's workers belongs to.
    private func knownCodexWorker(_ event: [String: Any], of id: String) -> CodexRollout.SubagentMeta? {
        guard AgentSession.agentID(event) == nil, let path = CodexRollout.transcriptPath(in: event) else { return nil }
        return codexWorkerRollouts[id]?[path]
    }

    /// The Codex worker the request's own thread names, when the store holds it as one of this session's
    /// workers: by the `agent_id` the hook sent, else by the rollout its events were read from.
    private func classifiedCodexWorker(of sessionID: String, agentID: String?, transcriptPath: String?) -> String? {
        let worker = agentID ?? transcriptPath.flatMap { codexWorkerRollouts[sessionID]?[$0]?.id }
        guard let worker, codexSubagents.knows(worker),
              codexSubagents.root(for: worker, among: codexRoots) == sessionID else { return nil }
        return worker
    }

    /// The event comes from a rollout already read as this session's main thread.
    private func isCodexMainThread(_ event: [String: Any], of id: String) -> Bool {
        guard AgentSession.agentID(event) == nil, let path = CodexRollout.transcriptPath(in: event) else { return false }
        return sessions[id]?.isCodexMainThread(path) == true
    }

    /// The read landed after the fallback: place the worker events held back meanwhile. Events from
    /// another thread take their own read.
    private func replayDeferredCodexEvents(_ batch: CodexRolloutBatch, id: String,
                                           observed: CodexRollout.Classification, inferred: CodexRollout.SubagentMeta?) {
        let thread = CodexRollout.rolloutThreadID(batch.path)
        for event in batch.deferred {
            let fields = event.envelope["event"] as? [String: Any] ?? [:]
            let eventThread = CodexRollout.rolloutThreadID(CodexRollout.transcriptPath(in: fields))
            if let thread, eventThread?.caseInsensitiveCompare(thread) == .orderedSame {
                applyClassifiedCodexEvent(event, id: id, observed: observed, inferred: inferred, ownID: false)
            } else {
                ingest(event.envelope, source: event.source)
            }
        }
    }

    private func fallBackCodexRollout(_ id: String, token: UUID) {
        defer { finishSpoolReplayIfReady() }
        guard let batch = codexRolloutBatches[id], batch.token == token, let pending = batch.pending else { return }
        codexRolloutBatches[id]?.pending = nil
        for (index, event) in pending.enumerated() {
            applyProvisionalCodexEvent(event, id: id, beginOwnID: index == 0 && batch.ownID, fallbackToken: token)
            guard codexRolloutBatches[id]?.token != token else { continue }
            // A queued SessionEnd can leave later events for the replacement lifetime. Removal
            // from a transition callback cancels the batch and discards its remaining events.
            guard let fields = event.envelope["event"] as? [String: Any],
                  fields["hook_event_name"] as? String == "SessionEnd" else { return }
            for event in pending.dropFirst(index + 1) { ingest(event.envelope, source: event.source) }
            return
        }
    }

    /// The read is still stalled a deadline after the first event was held: place what waited by its
    /// path, so a worker's prompt is shown rather than lost. An end or interrupt from another thread
    /// cannot be placed by its path, so it stays held for the read: the thread may yet prove to be
    /// this session's own.
    private func releaseHeldCodexEvents(_ id: String, token: UUID) {
        defer { finishSpoolReplayIfReady() }
        guard let batch = codexRolloutBatches[id], batch.token == token, batch.pending == nil, !batch.released else { return }
        codexRolloutBatches[id]?.released = true
        let waitsForRead = batch.deferred.filter { Self.waitsForRolloutRead($0, of: id) }
        codexRolloutBatches[id]?.deferred = waitsForRead
        for event in batch.deferred where !Self.waitsForRolloutRead(event, of: id) {
            applyEnvelope(event.envelope, source: event.source)
        }
    }

    private static func waitsForRolloutRead(_ event: QueuedCodexEvent, of id: String) -> Bool {
        guard let fields = event.envelope["event"] as? [String: Any] else { return false }
        return CodexRollout.blocksUnclassifiedRootEvent(fields, sessionID: id)
    }

    private func applyProvisionalCodexEvent(_ event: QueuedCodexEvent, id: String, beginOwnID: Bool = false,
                                            fallbackToken: UUID? = nil) {
        let rolloutUnclassified = fallbackToken != nil
        let provisionalRoot = rolloutUnclassified && codexRolloutBatches[id]?.ownID == true
        if let fields = event.envelope["event"] as? [String: Any], isCodexMainThread(fields, of: id) {
            applyEnvelope(event.envelope, source: event.source, mainThread: true)
            return
        }
        if let fields = event.envelope["event"] as? [String: Any], let worker = knownCodexWorker(fields, of: id) {
            applyEnvelope(event.envelope, source: event.source, inferred: worker)
            return
        }
        if let fallbackToken, let batch = codexRolloutBatches[id], batch.token == fallbackToken,
           let fields = event.envelope["event"] as? [String: Any], AgentSession.agentID(fields) == nil,
           !codexSubagents.knows(id), codexProvisionalWorkers[id]?.detached != true,
           CodexRollout.blocksUnclassifiedRootEvent(fields, sessionID: id, lookupPending: true) {
            // Another thread's event, unplaceable until the read lands. Once the read is given up on,
            // the path alone places it.
            if batch.released, !Self.waitsForRolloutRead(event, of: id) {
                applyEnvelope(event.envelope, source: event.source)
                return
            }
            if batch.deferred.isEmpty, !batch.released {
                scheduleRolloutFallback { [weak self] in self?.releaseHeldCodexEvents(id, token: fallbackToken) }
            }
            if let overflow = codexRolloutBatches[id]?.hold(event) {
                applyEnvelope(overflow.envelope, source: overflow.source)
            }
            return
        }
        guard beginOwnID || codexProvisionalWorkers[id] != nil else {
            applyEnvelope(event.envelope, source: event.source, rolloutUnclassified: rolloutUnclassified)
            return
        }
        let time = Self.envelopeTime(event.envelope, fallback: event.source.briefReceipt?.at ?? Date())
        let fields = event.envelope["event"] as? [String: Any] ?? [:]
        let name = fields["hook_event_name"] as? String ?? ""
        let isNew = sessions[id] == nil
        let receipts = hookReceiptRevision(for: .codex)
        applyEnvelope(event.envelope, source: event.source, rolloutUnclassified: rolloutUnclassified,
                      provisionalRoot: provisionalRoot, at: time)
        if let fallbackToken, codexRolloutBatches[id]?.token != fallbackToken { return }
        guard let context = sessionContexts[id], sessions[id]?.agent == "codex",
              time > (endedSessions[id]?.at ?? .distantPast),
              !name.isEmpty, AgentSession.agentID(fields) == nil,
              !CodexRollout.blocksUnclassifiedRootEvent(fields, sessionID: id, lookupPending: true) else { return }
        if beginOwnID, codexProvisionalWorkers[id] == nil {
            codexProvisionalWorkers[id] = ProvisionalCodexWorker(context: context)
        }
        guard var provisional = codexProvisionalWorkers[id], !provisional.detached,
              provisional.context == context else { return }
        let replay = event.source.isReplay
        let wasAwaiting = provisional.awaitingAnnouncement
        if provisionalRoot {
            if !replay, isNew, onAdd != nil { provisional.announceAdd = true }
            if receipts != hookReceiptRevision(for: .codex), !liveSessionHookAgents.contains(.codex) {
                provisional.liveReceipt = true
            }
        }
        let snapshot = replay ? CodexWorkerRun.snapshot(in: event.envelope) : nil
        let activity = ProvisionalCodexWorker.Activity(name: name, fields: fields, time: time, snapshot: snapshot,
                                                       replay: replay, openedLive: isLiveAttentionSound(at: time, replay: replay),
                                                       receipt: event.source.briefReceipt)
        provisional.record(activity, id: id)
        codexProvisionalWorkers[id] = provisional
        if let fallbackToken, !wasAwaiting, provisional.awaitingAnnouncement {
            // Give ancestry another chance to arrive before onboarding uses this row. If the
            // metadata queue stays stalled, an ordinary root can still finish onboarding.
            scheduleRolloutFallback { [weak self] in
                guard let self, self.codexRolloutBatches[id]?.token == fallbackToken else { return }
                self.announceProvisionalCodexSession(id)
            }
        }
    }

    private func announceProvisionalCodexSession(_ id: String) {
        guard let provisional = codexProvisionalWorkers[id], sessionContexts[id] == provisional.context,
              !provisional.detached, let row = sessions[id] else { return }
        codexProvisionalWorkers[id]?.announceAdd = false
        codexProvisionalWorkers[id]?.liveReceipt = false
        if provisional.announceAdd { onAdd?(row) }
        if provisional.liveReceipt, liveSessionHookAgents.insert(.codex).inserted { onReceipt?() }
    }

    private func promoteCodexWorker(_ id: String, sessionID: String, inferred: CodexRollout.SubagentMeta?,
                                    provisional: ProvisionalCodexWorker) {
        let row = sessions[id]
        let visible = row?.agent == "codex" && sessionContexts[id] == provisional.context
        let detached = row == nil && provisional.detached && codexProvisionalWorkers[id]?.context == provisional.context
        guard visible || detached, !codexSubagents.knows(id) else { return }
        let roots = codexRootsWithCutoffs.subtracting([id])
        let sessionHint = sessionID == id ? provisional.ancestry?.sessionHint : sessionID
        let ancestry = ProvisionalCodexWorker.Ancestry(sessionHint: sessionHint, rollout: inferred)
        let recognizedRoot = codexRoot(for: ancestry, among: roots)
        let boundary = max(provisional.ancestryCutoff, codexWorkerCutoffs[id] ?? .distantPast,
                           recognizedRoot.flatMap { codexWorkerCutoffs[$0] } ?? .distantPast)
        guard let root = recognizedRoot, var host = sessions[root] else {
            var waiting = provisional
            waiting.ancestry = ancestry
            waiting.ancestryCutoff = max(waiting.ancestryCutoff, boundary)
            if let row = row ?? waiting.detachedSession {
                showDetachedCodexApproval(&waiting, id: id, row: row, notify: false)
            }
            return
        }
        if let legacy = host.takeLegacyCodexWorker(id) {
            codexSubagents.adoptLegacyWorker(legacy, id: id, host: root, after: boundary)
        }
        let replayRoot = inferred?.rootID ?? root
        let replayEnd = liveEndsDuringSpoolRecovery["codex"]?[replayRoot] ?? .distantPast
        var requestEvents = provisional.briefRequests
        // Build worker state from the bounded history against its real root's cutoff. Only the initial
        // fallback delivered hook receipts and transition notifications.
        for activity in provisional.activities where activity.time > boundary {
            if activity.replay && (dismissed.contains(replayRoot) || activity.time <= replayEnd) { continue }
            let previous = codexSubagents.trackedBriefRequests(for: id)
            let accepted = codexSubagents.record(activity.name, id: id, sessionID: sessionHint ?? id,
                                                 event: activity.fields, meta: inferred, at: activity.time,
                                                 snapshot: activity.snapshot, after: boundary, openedLive: activity.openedLive)
            if accepted {
                for request in activity.openedRequests(codexSubagents.trackedBriefRequests(for: id), replacing: previous) {
                    requestEvents[request.id] = request.event
                }
            }
        }
        if provisional.truncated, !dismissed.contains(replayRoot) {
            let cutoff = max(boundary, replayEnd)
            codexSubagents.restoreProvisionalState(from: provisional.worker, id: id, sessionHint: sessionHint,
                                                   inferred: inferred, after: cutoff,
                                                   wholeHistory: provisional.earliestActivity > cutoff)
        }
        if let inferred { codexSubagents.remember(inferred, at: provisional.latestActivity) }
        if provisional.detached {
            codexSubagents.keepTransferredApprovals(id, since: codexRequestCutoffs[root] ?? .distantPast,
                                                    after: max(boundary, replayEnd))
        }
        codexWorkerCutoffs[id] = nil
        let wasWaiting = host.phase == .attention
        updateCodexSubagents(&host, among: roots, at: provisional.latestActivity)
        let held = provisional.heldAttentionSound
        let heldLive = held.map { Set(survivingAttentionSoundRequests($0, root: root, after: boundary).values.joined()) } ?? []
        let visibleEpisode = visible ? row?.attentionSound?.episode : nil
        let remapping = row.map {
            rebuiltAttentionSoundIDs(from: $0, provisional: provisional,
                                     to: liveWorkerAttentionSoundIDs(id, root: root), events: requestEvents)
        } ?? [:]
        let claims = provisional.detached ? provisional.worker.attentionSoundClaims(for: id)
            : row?.attentionSoundClaims ?? [:]
        for (request, claim) in claims {
            _ = codexSubagents.queueAttentionSound(remapping[request] ?? request, for: id, claim: claim)
        }
        if let row, let episode = visibleEpisode {
            let promoted = row.waitingSubagentIDs.union([id]).intersection(host.waitingSubagentIDs)
            var live = held?.episode === episode ? heldLive : []
            for worker in promoted {
                live.formUnion(liveWorkerAttentionSoundIDs(worker, root: root))
            }
            if !live.isEmpty {
                // An established host wait must not inherit a separate worker's chime.
                host.receiveAttentionSound(from: episode, requests: wasWaiting ? live : nil, remapping: remapping,
                                           eligible: { liveAttentionSoundIDs(in: host, humanOnly: $0) })
            }
        }
        if let held, held.episode !== visibleEpisode, !heldLive.isEmpty {
            host.receiveAttentionSound(from: held.episode, requests: wasWaiting ? heldLive : nil, remapping: remapping,
                                       eligible: { liveAttentionSoundIDs(in: host, humanOnly: $0) })
        }
        carryOpenedPullRequests(of: row ?? provisional.detachedSession, to: &host)
        sessions[root] = host
        mergeBriefRequests(requestEvents, for: host)
        codexProvisionalWorkers[id] = nil
        if visible { removeSession(id, deleteSpool: false) }
    }

    private static func envelopeTime(_ envelope: [String: Any], fallback: @autoclosure () -> Date = Date()) -> Date {
        (envelope["ts"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? fallback()
    }

    private func applyEnvelope(_ envelope: [String: Any], source: EnvelopeSource,
                               inferred: CodexRollout.SubagentMeta? = nil, rolloutUnclassified: Bool = false,
                               provisionalRoot: Bool = false, mainThread: Bool = false,
                               at time: Date? = nil) {
        defer {
            if receiptArrived {
                receiptArrived = false
                onReceipt?()
            }
        }
        guard var ev = envelope["event"] as? [String: Any],
              let id = ev["session_id"] as? String, !id.isEmpty,
              let name = ev["hook_event_name"] as? String, !name.isEmpty
        else { return }
        if ev["tool_name"] as? String == "AskUserQuestion" {
            // The event came from the harness. Only the hook-created envelope supplies evidence.
            let key = HookDialect.wholeQuestionEllipsesKey
            let mask = HookDialect.wholeQuestionEllipsisMask(envelope[key])
            ev[key] = mask == 0 ? nil : mask
        }
        let replay = source.isReplay
        let receipt = source.briefReceipt
        let ts = time ?? Self.envelopeTime(envelope, fallback: receipt?.at ?? Date())
        let workerRun = replay ? CodexWorkerRun.snapshot(in: envelope) : nil
        let provider = envelope["agent"] as? String ?? "claude"
        let canOpenAttention = Self.opensAttention(name, ev)
        let confirmedOpening = receipt != nil && !provisionalRoot && canOpenAttention
        let openedLive = isLiveAttentionSound(at: ts, replay: replay)
        let openingAttention = openedLive && canOpenAttention
        // A pull request was opened whether or not the event still says anything about the session's
        // state, so its link is kept however this returns, late and worker events included.
        defer { noteOpenedPullRequests(ev, from: id, agent: provider, inferred: inferred, at: ts) }
        let mainThreadPath = mainThread ? CodexRollout.transcriptPath(in: ev) : nil
        if let mainThreadPath, sessions[id]?.isCodexMainThread(mainThreadPath) == false {
            sessions[id]?.noteCodexMainThread(mainThreadPath)
        }
        if replay {
            let root = inferred?.rootID ?? workerRun?.sessionHint ?? id
            guard ts > (liveEndsDuringSpoolRecovery[provider]?[root] ?? .distantPast),
                  !dismissed.contains(root) else { return }
        }
        if provider == "codex" {
            if let accepted = ingestCodexSubagent(name, id: id, ev, at: ts, replay: replay,
                                                  inferred: inferred, snapshot: workerRun, envelope: envelope,
                                                  receipt: receipt) {
                if !replay, accepted { recordHookReceipt(envelope, fromWorker: true) }
                return
            }
            let legacyOpenedLive = isLiveAttentionSound(at: ts, replay: replay, openingIn: confirmedOpening ? id : nil)
            if !rolloutUnclassified, var session = sessions[id],
               let accepted = session.applyLegacyCodexWorker(name, ev, at: ts, openedLive: legacyOpenedLive) {
                guard ts > (codexWorkerCutoffs[id] ?? .distantPast) else { return }
                let previous = sessions[id]
                session.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: session, humanOnly: $0) },
                                                   opening: legacyOpenedLive && canOpenAttention && accepted,
                                                   workerPermissions: { liveWorkerPermissionSoundIDs(in: session) })
                sessions[id] = session
                if replay, accepted {
                    replayedRows.insert(id)
                } else if accepted {
                    recordBriefActivity(for: session, replacing: previous, at: ts, receipt: receipt)
                    recordHookReceipt(envelope, fromWorker: true)
                    if !report(id, replacing: previous ?? session, at: ts) {
                        reportLiveLocalAttentionSound(replacing: previous, at: ts)
                    }
                }
                return
            }
            if mainThreadPath == nil,
               CodexRollout.blocksUnclassifiedRootEvent(ev, sessionID: id, lookupPending: rolloutUnclassified) { return }
        }

        if let ended = endedSessions[id], ts < ended.at { return }
        // The event socket may replay the spool while the store is running. A root envelope
        // already overtaken by the row can still carry a cutoff from a missed prompt. Workers
        // were handled above because their clocks are independent of the root's.
        if case .spool = source, envelope["ts"] is NSNumber, let session = sessions[id], ts <= session.updatedAt {
            if advanceCodexCutoffs(envelope, id: id) { syncCodexSubagents(at: session.updatedAt) }
            return
        }
        if name == "SessionEnd" {
            if let session = sessions[id] {
                guard ts >= session.lastSessionStartAt else { return }
                if provider == "codex", ts < session.updatedAt { return }
            }
            let suspended = replay || restored.contains(id) ? nil : sessions[id]?.suspendAttention(after: ts)
            endedSessions[id] = EndedSession(at: ts, suspended: suspended,
                                            suspendedUntil: clock().addingTimeInterval(EndedSession.attentionLifetime))
            if provider == "codex" { codexWorkerCutoffs[id] = max(ts, codexWorkerCutoffs[id] ?? .distantPast) }
            if recoveringSpool && !replay {
                let previous = liveEndsDuringSpoolRecovery[provider]?[id] ?? .distantPast
                liveEndsDuringSpoolRecovery[provider, default: [:]][id] = max(ts, previous)
            }
            dismissed.remove(id)
            runningDismissed.remove(id)
            dismissedProcess[id] = nil
            removeInOrder(id)
            if !replay { recordHookReceipt(envelope, fromWorker: provisionalRoot) }
            return
        }
        let wasDismissed = dismissed.contains(id)
        if wasDismissed {
            guard !replay else { return }
            guard Self.reviving.contains(name) else {
                // The hook spools every event; keep a restart from bringing the session back.
                if envelope["agent"] as? String == "codex" {
                    try? CodexSpool.discard(id, worker: false, in: codexSpool, home: codexHome, at: ts)
                } else if let file = Paths.spoolFile(id) {
                    try? FileManager.default.removeItem(at: file)
                }
                return
            }
            dismissed.remove(id)
            runningDismissed.remove(id)
            dismissedProcess[id] = nil
        }

        let previous = sessions[id]
        let isNew = previous == nil
        let advancedCodexCutoff = advanceCodexCutoffs(envelope, id: id)
        var s = previous ?? AgentSession(id: id, at: ts, followingEnd: endedSessions[id]?.at)
        let oldSessionStartAt = s.lastSessionStartAt
        let oldRouteSnapshot = isNew ? nil : RouteSnapshot(s, pin: tuiPins[id])
        if let mainThreadPath { s.noteCodexMainThread(mainThreadPath) }
        // Sticky: a session the classifier command started stays one, whichever event says so first.
        if envelope["classifier"] as? Bool == true { s.classifierRun = true }
        let suspended = replay ? nil : attentionAtResume(id: id, event: name, fields: ev, at: ts,
                                                         session: s, openedLive: openedLive,
                                                         openingAttention: openingAttention)
        s.trackNotificationSoundClears(suspended != nil || endedSessions[id]?.suspended != nil)
        let opensLiveWait = isLiveAttentionSound(at: ts, replay: replay, openingIn: confirmedOpening ? id : nil)
        let opensLocalAttention = opensLiveWait && canOpenAttention
        // Only the live event for this main-thread failure can announce a spooled copy.
        let liveFailure = !replay && name == "StopFailure" && AgentSession.agentID(ev) == nil ? ts : nil
        if ts < s.updatedAt {
            let applied = s.applyOvertakenAttention(name, ev, at: ts, openedLive: opensLiveWait)
            if name == "UserPromptSubmit" { s.noteLatePrompt(ev, at: ts) }
            let recoveredAttention = suspended.map { s.restoreAttention($0, after: ts) } ?? false
            if !replay, applied == .applied || recoveredAttention {
                recordHookReceipt(envelope, fromWorker: provisionalRoot)
            }
            if applied != .ignored || recoveredAttention {
                if isNew || s.lastSessionStartAt != oldSessionStartAt {
                    lifecycleGeneration &+= 1
                    bumpRoutingRevision(for: id)
                } else if RouteSnapshot(s, pin: tuiPins[id]) != oldRouteSnapshot {
                    bumpRoutingRevision(for: id)
                }
                s.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: s, humanOnly: $0) },
                                             opening: opensLocalAttention && applied == .applied,
                                             workerPermissions: { liveWorkerPermissionSoundIDs(in: s) })
                sessions[id] = s
            }
            var joined: Set<String> = []
            if advancedCodexCutoff {
                joined = syncCodexSubagents(at: s.updatedAt)
                s = sessions[id] ?? s
            }
            if applied == .applied {
                recordBriefActivity(for: s, replacing: previous, at: ts, receipt: receipt)
            }
            if recoveredAttention, let suspended {
                reportRecoveredAttentionSound(s, replacing: previous, suspended: suspended)
            } else if !replay {
                let reported = report(id, replacing: previous ?? s, at: ts, liveFailure: liveFailure, joined: joined)
                if !reported, applied == .applied {
                    reportLiveLocalAttentionSound(replacing: previous, at: ts)
                }
            }
            return
        }
        metadataRevision += 1
        let revision = metadataRevision
        let old = s.phase
        let oldCwd = s.cwd
        let oldProcessStart = pidStarts[id]

        if Self.applyHookIdentity(envelope, to: &s) { pidStarts[id] = Self.pidStart(envelope) }

        s.apply(name, ev, at: ts, openedLive: opensLiveWait)
        // A failure spooled after the first read found no socket, and has not been heard.
        if replay, s.failedAt != previous?.failedAt, let failedAt = s.failedAt,
           failedAt <= watchingSince ?? .distantFuture {
            s.noteFailureReplayed()
        }
        if replay, name == "Stop", AgentSession.agentID(ev) == nil { s.holdRestoredMainShells(stoppedAt: ts, now: clock()) }
        let recoveredAttention = suspended.map { s.restoreAttention($0, after: ts) } ?? false
        if s.agent == "codex" {
            updateCodexSubagents(&s, among: codexRoots.union([id]), at: ts, openingAttention: opensLocalAttention)
        } else {
            s.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: s, humanOnly: $0) },
                                         opening: opensLocalAttention)
        }

        if s.cwd != oldCwd {
            s.branch = nil
            s.checkout = nil
            derivePullRequests(&s)
        }
        let refreshBranch = s.cwd != oldCwd || name == "SessionStart" || name == "Stop"
        let refreshTitleAndDetails = replay || ["SessionStart", "UserPromptSubmit", "Stop"].contains(name)
        let refreshRevivedTitle = wasDismissed && isNew && provider == CodexHistory.agent && name == "PreToolUse"
        let processReplaced = (name == "SessionStart" || name == "UserPromptSubmit") && AgentSession.agentID(ev) == nil &&
            replacesClaudeProcess(previous, with: s, event: name, previousStart: oldProcessStart)
        if previous?.agent != s.agent || sessionContexts[id] == nil || processReplaced {
            s.markedForFollowUp = false
            s.questionReceiptOrders = [:]
            if briefActivity[id] != nil { briefActivity[id] = nil }
            sessionContexts[id] = UUID()
            titleApplied[id] = nil
            modelRevision[id] = nil
            originatorRevision[id] = nil
            pendingDetails[id] = nil
        }
        // Even a repeated hook model on a non-refresh event supersedes older work.
        if let model = ev["model"] as? String, !model.isEmpty { modelRevision[id] = revision }
        if refreshBranch { branchRequests[id] = UUID() }

        // Claude's /clear starts a new session id in the same process; drop the old one. A Codex
        // host process serves many threads, so a shared pid says nothing there.
        if name == "SessionStart", s.pid > 0, s.agent == "claude" {
            for (otherID, other) in sessions where otherID != id && other.pid == s.pid && other.agent == "claude" {
                remove(otherID)
            }
        }

        if isNew || s.lastSessionStartAt != oldSessionStartAt {
            lifecycleGeneration &+= 1
            bumpRoutingRevision(for: id)
        } else if RouteSnapshot(s, pin: tuiPins[id]) != oldRouteSnapshot {
            bumpRoutingRevision(for: id)
        }
        let addedCodexRoot = s.agent == "codex" && sessions[id]?.agent != "codex"
        let escalated = !replay && !recoveredAttention && s.noteWorkerReviewEscalation(from: previous, at: ts)
        sessions[id] = s
        if addedCodexRoot { syncCodexSubagents(at: ts) }
        let outcome: Bool? = switch (name, s.basePhase) {
        case ("Stop", .yourTurn): false
        case ("StopFailure", .error): true
        default: nil
        }
        let isNewMainEvent = AgentSession.agentID(ev) == nil &&
            s.updatedAt == ts && previous != s
        let supersededOutcome = s.basePhase == .working || name == "SessionStart" || name == "Interrupt" ||
            (name == "PostToolUseFailure" && ev["is_interrupt"] as? Bool == true)
        if isNewMainEvent, supersededOutcome,
           briefActivity[id]?.outcome != nil {
            briefActivity[id]?.outcome = nil
        }
        recordBriefActivity(for: sessions[id] ?? s, replacing: previous, at: ts, receipt: receipt,
                            failed: isNewMainEvent ? outcome : nil, awaitingClassification: provisionalRoot)
        if replay {
            restored.insert(id)
            replayedRows.insert(id)
        } else {
            restored.remove(id)
            recordHookReceipt(envelope, fromWorker: provisionalRoot)
        }
        refreshMetadata(s, revision: revision, branch: refreshBranch, title: refreshTitleAndDetails || refreshRevivedTitle,
                        includeDetails: refreshTitleAndDetails, transcriptPath: ev["transcript_path"] as? String)
        readClaudeSubagentMeta(session: id, event: ev, retry: name == "SubagentStart" && !replay)
        let from = previous.map { s.reportedPhase(replacing: $0, liveFailure: liveFailure) } ?? old
        if recoveredAttention, let suspended {
            reportRecoveredAttentionSound(s, replacing: previous, suspended: suspended)
        } else if !replay, from != s.phase {
            onTransition?(s, from)
        }
        if escalated { onWorkerReviewEscalation?(s) }
        if !replay, !recoveredAttention, from == s.phase, !escalated {
            reportLiveLocalAttentionSound(replacing: previous, at: ts)
        }
        // Process the phase change before onboarding presents its first-session peek.
        if !replay, isNew, !provisionalRoot { onAdd?(s) }
        if !replay { onLiveEvent?(s, name) }
    }

    private static func opensAttention(_ name: String, _ event: [String: Any]) -> Bool {
        if name == "PermissionRequest" || name == "PreToolUse" { return true }
        return name == "Notification" &&
            ["permission_prompt", "elicitation_dialog"].contains(event["notification_type"] as? String ?? "")
    }

    private func isLiveAttentionSound(at time: Date, replay: Bool, openingIn row: String? = nil,
                                      allowsDetachedWorker: Bool = false) -> Bool {
        guard !replay else { return false }
        if time > (watchingSince ?? .distantPast) { return true }
        // A delayed socket opening can sound on a row that has no spool or suspended history.
        guard let row, isLiveOnlyRow(row) else { return false }
        guard let provisional = codexProvisionalWorkers[row] else { return true }
        return allowsDetachedWorker && provisional.detached && provisional.hasOnlySocketActivity
    }

    private func isLiveOnlyRow(_ row: String) -> Bool {
        return !replayedRows.contains(row) && endedSessions[row] == nil
    }

    private func reportRecoveredAttentionSound(_ session: AgentSession, replacing previous: AgentSession?,
                                               suspended: AgentSession.SuspendedAttention) {
        guard session.agent == "claude", session.phaseForDisplay == .attention,
              !suspended.continuesLiveWait, previous?.liveHumanAttentionSoundIDs.isEmpty != false,
              let sound = liveHumanAttentionSound(for: session)
        else { return }
        // A new live request only the suspended row saw has not had a chance to sound yet.
        onLiveAttentionSound?(session, sound)
    }

    private func reportLiveLocalAttentionSound(replacing previous: AgentSession?, at time: Date) {
        guard let previous, let current = sessions[previous.id] else { return }
        let added = current.liveHumanAttentionSoundIDs.subtracting(previous.liveHumanAttentionSoundIDs)
        guard !added.isEmpty else { return }
        let live = liveAttentionSoundIDs(in: previous, humanOnly: true)
        if live.isEmpty {
            reportLiveAttentionSound(current, replacing: previous, at: time)
        } else if current.agent == "codex", let claim = attentionSoundClaim(in: previous, among: live) {
            for prompt in added { _ = queueAttentionSound(prompt, in: current, worker: nil, claim: claim) }
        }
    }

    private func reportLiveAttentionSound(_ current: AgentSession, replacing previous: AgentSession, at time: Date) {
        guard !restored.contains(previous.id) || time > (watchingSince ?? .distantPast),
              current.phaseForDisplay == .attention,
              previous.phaseForDisplay == .attention, !previous.hasOnlyCodexWorkerPermissions,
              let sound = liveHumanAttentionSound(for: current)
        else { return }
        onLiveAttentionSound?(current, sound)
    }

    private func recordBriefActivity(for session: AgentSession, replacing previous: AgentSession?,
                                     at time: Date, receipt: BriefReceipt?, failed: Bool? = nil,
                                     awaitingClassification: Bool = false) {
        guard let receipt, time.timeIntervalSince1970.isFinite else { return }
        let old = briefActivity[session.id]
        var activity = old ?? BriefActivity()
        let current = session.trackedBriefRequests
        if !activity.requests.isEmpty {
            let live = Set(current.map(\.id))
            activity.requests = activity.requests.filter { live.contains($0.key) }
        }
        let opened = current.filter { $0.at == time && activity.requests[$0.id] == nil }
        let event = BriefActivity.Event(receiptOrder: receipt.order, at: time)
        if !opened.isEmpty {
            let prior = Set(previous?.trackedBriefRequests.map(\.id) ?? [])
            for request in opened where !prior.contains(request.id) { activity.requests[request.id] = event }
        }
        if let failed {
            activity.outcome = .init(event: event, failed: failed, awaitingClassification: awaitingClassification)
        }
        let updated = activity.requests.isEmpty && activity.outcome == nil ? nil : activity
        if old != updated { setBriefActivity(updated, for: session.id) }
    }

    private func mergeBriefRequests(_ events: [UUID: BriefActivity.Event], for session: AgentSession) {
        let old = briefActivity[session.id]
        var activity = old ?? BriefActivity()
        for request in session.trackedBriefRequests {
            if let event = events[request.id] { activity.requests[request.id] = event }
        }
        guard !activity.requests.isEmpty, old != activity else { return }
        setBriefActivity(activity, for: session.id)
    }

    private func setBriefActivity(_ activity: BriefActivity?, for id: String) {
        briefActivity[id] = activity
        // The index and standalone row previews need the same receipt order, including transferred requests.
        let orders = activity?.requests.mapValues(\.receiptOrder) ?? [:]
        if let session = sessions[id], session.questionReceiptOrders != orders {
            sessions[id]?.questionReceiptOrders = orders
        }
    }

    private func replacesClaudeProcess(_ previous: AgentSession?, with session: AgentSession,
                                       event: String, previousStart: Double?) -> Bool {
        guard let previous, previous.agent == "claude", session.agent == "claude",
              previous.pid > 0, session.pid > 0 else { return false }
        let newSessionStart = event == "SessionStart" && session.lastSessionStartAt > previous.lastSessionStartAt
        if newSessionStart, session.pid != previous.pid { return true }
        guard let previousStart, let currentStart = pidStarts[session.id] else { return false }
        if newSessionStart { return abs(currentStart - previousStart) > Liveness.startTolerance }
        // The first main prompt can arrive before SessionStart. A newer recorded process start
        // distinguishes that case from an ordinary update from the same Claude process.
        guard event == "UserPromptSubmit", currentStart > previousStart else { return false }
        return session.pid != previous.pid || currentStart - previousStart > Liveness.startTolerance
    }

    /// A permission was answered in Bellhop: the row stops asking now, not at the session's next event.
    /// `agentID` and `transcriptPath` are the request's own, so a Codex worker's request is found by
    /// the thread it came from. If the harness did not take the answer its own prompt is still up, and
    /// its `permission_prompt` notification raises the row again. What changes is reported so the phone
    /// and peek follow it; leaving attention for working is no moment that sounds or peeks.
    func permissionAnswered(sessionID: String, agentID: String?, transcriptPath: String?, tool: String) {
        guard sessions[sessionID] != nil else { return }
        if let worker = classifiedCodexWorker(of: sessionID, agentID: agentID, transcriptPath: transcriptPath) {
            // The worker's request lives in its own entry and reaches the row only through the sync,
            // so a worker that is known never falls back to the row's own requests.
            guard codexSubagents.dropAnsweredPermission(worker, tool: tool, at: clock()) else { return }
            syncCodexSubagents(at: clock(), notifying: sessions[sessionID])
            return
        }
        guard var s = sessions[sessionID] else { return }
        let previous = s
        guard let answered = s.dropAnsweredPermission(from: agentID, transcriptPath: transcriptPath, tool: tool,
                                                       at: clock())
        else { return }
        endedSessions[sessionID]?.suspended?.suppressSound(forAnswered: answered)
        s.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: s, humanOnly: $0) },
                                     opening: false,
                                     workerPermissions: { liveWorkerPermissionSoundIDs(in: s) })
        sessions[sessionID] = s
        report(sessionID, replacing: previous, at: clock())
    }

    // MARK: Smart text

    /// An empty title means none. Ignored for a session that is gone.
    func setSmartTitle(_ title: String?, for id: String) {
        guard var s = sessions[id] else { return }
        let new = title.flatMap { $0.isEmpty ? nil : $0 }
        guard s.smartTitle != new else { return }
        s.smartTitle = new
        sessions[id] = s
    }

    /// Applies only while the session's attention still equals `matching`.
    func setAttentionSummary(_ text: String, for id: String, matching: Attention) {
        guard var s = sessions[id], s.setAttentionSummary(text, matching: matching) else { return }
        sessions[id] = s
    }

    /// Applies only while the session is finished and its last message still equals `matching`.
    func setTurnSummary(_ text: String, for id: String, matching: LastMessageTail) {
        guard var s = sessions[id], s.setTurnSummary(text, matching: matching) else { return }
        sessions[id] = s
    }

    /// Every session goes back to the agent's own text.
    func clearSmartText() {
        for (id, var s) in sessions {
            s.clearSmartText()
            sessions[id] = s
        }
    }

    /// Returns whether the session took the hook's pid, whose start time (`pidStart`) then goes with it.
    @discardableResult
    private static func applyHookIdentity(_ envelope: [String: Any], to session: inout AgentSession,
                                          preserveTerminal: Bool = false) -> Bool {
        var tookPID = false
        // The shared Codex daemon reports its own pid and no tty; that never replaces a TUI a sweep bound.
        let tty = envelope["tty"] as? String ?? ""
        let realTTY = !tty.isEmpty && !tty.allSatisfy { $0 == "?" }
        if let agent = envelope["agent"] as? String { session.agent = agent }
        if !preserveTerminal || !session.hasTerminal || realTTY {
            if !tty.isEmpty, realTTY || !session.tuiBound { session.tty = tty }
            if realTTY { session.tuiBound = false }
            if !session.tuiBound {
                if let pid = (envelope["pid"] as? NSNumber)?.int32Value, pid > 0 {
                    session.pid = pid
                    tookPID = true
                }
                session.routeEvidence = directRouteEvidence(from: envelope, agent: session.agent)
            }
        }
        if let env = envelope["env"] as? [String: String], !env.isEmpty { session.env = env }
        return tookPID
    }

    /// When the hook's process started. Older hooks send no start time; such a pid is judged by
    /// existing alone, as before.
    private static func pidStart(_ envelope: [String: Any]) -> Double? {
        (envelope["pid_started"] as? NSNumber)?.doubleValue
    }

    private func advanceCodexCutoffs(_ envelope: [String: Any], id: String) -> Bool {
        var changed = false
        if let cutoff = CodexRootSpool.requestCutoff(in: envelope),
           cutoff > (codexRequestCutoffs[id] ?? .distantPast) {
            codexRequestCutoffs[id] = cutoff
            changed = true
        }
        if let interrupt = CodexRootSpool.interruptCutoff(in: envelope),
           interrupt > (codexWorkerCutoffs[id] ?? .distantPast) {
            codexWorkerCutoffs[id] = interrupt
            changed = true
        }
        return changed
    }

    /// Keep following live hooks while a newer lifetime's SessionStart is still in flight.
    private func attentionAtResume(id: String, event: String, fields: [String: Any], at ts: Date,
                                   session: AgentSession, openedLive: Bool, openingAttention: Bool)
        -> AgentSession.SuspendedAttention? {
        guard var ended = endedSessions[id] else { return nil }
        if clock() >= ended.suspendedUntil { ended.suspended = nil }
        // Replay only updates the replacement. Its receipts can end a queued wait before the next live hook.
        ended.suspended?.reconcileSound(with: session)
        if event == "SessionStart", fields["source"] as? String != "compact", ts >= session.lastSessionStartAt {
            endedSessions[id] = nil
            return ended.suspended
        }
        ended.suspended?.observe(event, fields, at: ts, openedLive: openedLive, openingAttention: openingAttention)
        endedSessions[id] = ended
        return nil
    }

    private func recordHookReceipt(_ envelope: [String: Any], fromWorker: Bool = false) {
        guard envelope["synthetic"] as? Bool != true,
              let name = envelope["agent"] as? String else { return }
        let agent = AgentID(rawValue: name)
        guard agent.support(.hookInstall).isAvailable else { return }
        hookReceiptRevisions[agent, default: 0] += 1
        if !fromWorker, !liveSessionHookAgents.contains(agent) {
            liveSessionHookAgents.insert(agent)
            receiptArrived = true
        }
        if !liveHookAgents.contains(agent) {
            liveHookAgents.insert(agent)
            receiptArrived = true
        }
    }

    func hookReceiptRevision(for agent: AgentID) -> Int { hookReceiptRevisions[agent] ?? 0 }

    /// Keep an event that arrived while the hook command was running.
    func resetHookReceipt(for agent: AgentID, ifUnchangedSince revision: Int) {
        guard hookReceiptRevision(for: agent) == revision, liveHookAgents.contains(agent) else { return }
        liveHookAgents.remove(agent)
        liveSessionHookAgents.remove(agent)
    }

    private func ingestCodexSubagent(_ name: String, id: String, _ ev: [String: Any],
                                     at time: Date, replay: Bool, inferred meta: CodexRollout.SubagentMeta?,
                                     snapshot: CodexWorkerRun.Snapshot?, envelope: [String: Any],
                                     receipt: BriefReceipt?) -> Bool? {
        let explicitID = AgentSession.agentID(ev)
        let path = CodexRollout.transcriptPath(in: ev)
        let seenChild = codexSubagents.knows(id) || codexProvisionalWorkers[id]?.detached == true
        guard let childID = explicitID ?? meta?.id ?? (seenChild ? id : nil) else { return nil }
        if time <= (endedSessions[childID]?.at ?? .distantPast) { return false }
        let localCutoff = codexWorkerCutoffs[childID] ?? .distantPast
        if dismissed.contains(childID) {
            guard !replay, Self.reviving.contains(name), time > localCutoff else { return false }
            dismissed.remove(childID)
        }
        if let row = sessions[childID] {
            if let cutoff = codexWorkerCutoffs[childID], time <= cutoff || time < row.lastSessionStartAt { return false }
            if explicitID == id, time < row.lastSessionStartAt { return false }
        }
        let roots = codexRootsWithCutoffs.subtracting([childID])
        let snapshotHost = snapshot?.sessionHint
        let snapshotRoot = snapshotHost.flatMap { codexSubagents.root(for: $0, among: roots) }
        let provisional = codexProvisionalWorkers[childID]
        let knownAncestry = provisional?.ancestry
        let root = meta.flatMap { codexRoot(for: $0, among: roots) }
            ?? codexSubagents.root(for: childID, among: roots)
            ?? (childID == id ? nil : codexSubagents.root(for: id, among: roots))
            ?? snapshotRoot
            ?? knownAncestry.flatMap { codexRoot(for: $0, among: roots) }
        let boundary = max(provisional?.ancestryCutoff ?? .distantPast, localCutoff,
                           root.flatMap { codexWorkerCutoffs[$0] } ?? .distantPast)
        let visibleHost = root.flatMap { sessions[$0] }
        let detaches = visibleHost == nil && (provisional != nil || !codexSubagents.knows(childID))
        let socketHost = childID == id ? root : codexSubagents.root(for: id, among: roots)
        let opensAttention = Self.opensAttention(name, ev)
        let confirmedOpening = receipt != nil && (provisional == nil || detaches) && socketHost == root && opensAttention
        let openingRow = visibleHost?.id ?? (detaches ? childID : nil)
        let openedLive = isLiveAttentionSound(at: time, replay: replay,
                                              openingIn: confirmedOpening ? openingRow : nil,
                                              allowsDetachedWorker: detaches)

        if detaches {
            guard time > boundary,
                  childID != id || !CodexRollout.blocksUnclassifiedRootEvent(ev, sessionID: id, lookupPending: true)
            else { return false }
            var candidate = provisional ?? ProvisionalCodexWorker(context: sessionContexts[childID] ?? UUID())
            let hint = childID == id ? snapshotHost : id
            if meta != nil || hint != nil, candidate.ancestry?.rollout == nil || meta != nil {
                candidate.ancestry = ProvisionalCodexWorker.Ancestry(sessionHint: hint, rollout: meta)
            }
            candidate.ancestryCutoff = max(candidate.ancestryCutoff, boundary)
            let activity = ProvisionalCodexWorker.Activity(name: name, fields: ev, time: time, snapshot: snapshot,
                                                           replay: replay, openedLive: openedLive, receipt: receipt)
            let previous = sessions[childID]
            let accepted = recordDetachedCodexWorker(candidate, activity: activity, id: childID,
                                                     envelope: envelope, after: boundary)
            if accepted, let session = sessions[childID] {
                recordBriefActivity(for: session, replacing: previous, at: time, receipt: receipt)
            }
            return accepted
        }
        if let provisional, meta?.id == childID || (explicitID == childID && childID != id) {
            promoteCodexWorker(childID, sessionID: id, inferred: meta, provisional: provisional)
        } else if let provisional, let snapshotHost, snapshotRoot != nil {
            promoteCodexWorker(childID, sessionID: snapshotHost, inferred: meta, provisional: provisional)
        } else if let provisional, let knownAncestry {
            promoteCodexWorker(childID, sessionID: knownAncestry.sessionHint ?? childID, inferred: knownAncestry.rollout,
                               provisional: provisional)
        }
        guard time > boundary else { return false }
        // The rows before a path-only worker is adopted, so that adopting it and recording the event are
        // reported as one change to the session it ends up on. Taken after promotion: what a detached
        // worker asked was announced on its own row.
        let rows = sessions
        if let root { adoptLegacyCodexWorker(childID, under: root, after: boundary) }
        // A legacy hook may have surfaced this worker as a session before its first child event.
        if sessions[childID]?.agent == "codex", meta != nil || explicitID == childID {
            if let root, var host = sessions[root] {
                carryOpenedPullRequests(of: sessions[childID], to: &host)
                sessions[root] = host
            }
            removeSession(childID, deleteSpool: false)
        }
        let delayedDestination: String?
        if !openedLive, opensAttention, receipt != nil, provisional == nil,
           let socketHost, socketHost != root, rows[socketHost] != nil,
           isLiveAttentionSound(at: time, replay: replay, openingIn: socketHost) {
            delayedDestination = socketHost
        } else {
            delayedDestination = nil
        }
        let checkingOpening = opensAttention && (openedLive || delayedDestination != nil)
        let previousWorkerHuman = checkingOpening ? codexSubagents.liveAttentionSoundIDs(
            for: childID, since: .distantPast, after: .distantPast, humanOnly: true) : []
        let originalHostHuman = checkingOpening ? root.flatMap { rows[$0] }.map {
            liveAttentionSoundIDs(in: $0, humanOnly: true)
        } ?? [] : []
        func record(_ workers: inout CodexSubagents, openedLive: Bool) -> Bool {
            workers.record(name, id: childID, sessionID: id, event: ev, meta: meta,
                           at: time, snapshot: snapshot, after: boundary, openedLive: openedLive)
        }
        var openedAfterMove = false
        if let delayedDestination {
            // Rollout ancestry and older events can keep the worker on its prior host.
            var moved = codexSubagents
            if record(&moved, openedLive: true), moved.root(for: childID, among: codexRoots) == delayedDestination {
                codexSubagents = moved
                openedAfterMove = true
            }
        }
        let accepted = openedAfterMove || record(&codexSubagents, openedLive: openedLive)
        let opening = opensAttention && (openedLive || openedAfterMove)
        if accepted, opening, visibleHost == nil { extendHeldWorkerAttentionSound(childID) }
        let rootID = codexSubagents.root(for: childID, among: codexRoots)
        if accepted, replay, let rootID { replayedRows.insert(rootID) }
        let before = rootID.flatMap { rows[$0] }
        var hasNewHuman = false
        if accepted, opening, let rootID, let before {
            // A hook can put the worker on another row that was already waiting.
            let previousHuman = rootID == root ? originalHostHuman : liveAttentionSoundIDs(in: before, humanOnly: true)
            let added = liveWorkerAttentionSoundIDs(childID, root: rootID, humanOnly: true).subtracting(previousWorkerHuman)
            hasNewHuman = previousHuman.isEmpty && !added.isEmpty
            if !added.isEmpty, let claim = attentionSoundClaim(in: before, among: previousHuman) {
                for prompt in added { _ = codexSubagents.queueAttentionSound(prompt, for: childID, claim: claim) }
            }
        }
        syncCodexSubagents(at: time, notifying: replay ? nil : before,
                           openingWorkerAttention: accepted && opening, soundNewHumanRequest: hasNewHuman,
                           reportIndirectChanges: !replay)
        if accepted, let rootID, let session = sessions[rootID] {
            recordBriefActivity(for: session, replacing: visibleHost, at: time, receipt: receipt)
        }
        if let path, meta == nil {
            readCodexChildMetadata(childID, path: path, at: time, retry: name == "SubagentStart" && !replay)
        }
        readCodexChildModel(childID, at: time)
        return accepted
    }

    private func extendHeldWorkerAttentionSound(_ child: String) {
        let holdingParents = Set(codexProvisionalWorkers.compactMap { id, worker in
            worker.heldAttentionSound == nil ? nil : id
        })
        guard !holdingParents.isEmpty, let id = codexSubagents.root(for: child, among: holdingParents),
              var parent = codexProvisionalWorkers[id], var held = parent.heldAttentionSound else { return }
        let live = liveWorkerAttentionSoundIDs(child, root: id, after: parent.ancestryCutoff)
        // A newly opened request can carry the chime only while a held request is still pending.
        let surviving = survivingAttentionSoundRequests(held, root: id, after: parent.ancestryCutoff)
        guard !live.isEmpty, !surviving.isEmpty else { return }
        held.workerRequests = surviving
        held.workerRequests[child] = live
        parent.heldAttentionSound = held
        updateDetachedAttentionSound(held.episode, in: parent, id: id, opening: true)
        codexProvisionalWorkers[id] = parent
    }

    private func adoptLegacyCodexWorker(_ id: String, under root: String, after cutoff: Date) {
        guard var host = sessions[root], let legacy = host.takeLegacyCodexWorker(id) else { return }
        sessions[root] = host
        codexSubagents.adoptLegacyWorker(legacy, id: id, host: root, after: cutoff)
    }

    private func recordDetachedCodexWorker(_ provisional: ProvisionalCodexWorker, activity: ProvisionalCodexWorker.Activity,
                                           id: String, envelope: [String: Any], after cutoff: Date) -> Bool {
        var detached = provisional
        let accepted = detached.record(activity, id: id, after: cutoff)
        if accepted, activity.name == "SessionEnd" {
            retireDetachedCodexWorker(id, at: activity.time)
            return true
        }
        let previous = sessions[id]
        var row = previous ?? detached.detachedSession ?? AgentSession(id: id, at: activity.time)
        if activity.time >= row.updatedAt {
            if Self.applyHookIdentity(envelope, to: &row, preserveTerminal: true) { pidStarts[id] = Self.pidStart(envelope) }
            if let cwd = activity.fields["cwd"] as? String, !cwd.isEmpty { row.cwd = cwd }
            if let model = activity.fields["model"] as? String, !model.isEmpty { row.model = model }
            row.updatedAt = activity.time
        }
        let opening = accepted && activity.openedLive && Self.opensAttention(activity.name, activity.fields)
        let previousHuman = opening ? previous.map { liveAttentionSoundIDs(in: $0, humanOnly: true) } ?? [] : []
        showDetachedCodexApproval(&detached, id: id, row: row, notify: !activity.replay, openingAttention: opening)
        if provisional.detached, accepted,
           let episode = detached.heldAttentionSound?.episode ?? detached.detachedSession?.attentionSound?.episode {
            updateDetachedAttentionSound(episode, in: detached, id: id, opening: opening)
        }
        if opening, let previous, let current = sessions[id] {
            if previousHuman.isEmpty {
                reportLiveAttentionSound(current, replacing: previous, at: activity.time)
            } else if let claim = attentionSoundClaim(in: previous, among: previousHuman) {
                for prompt in liveAttentionSoundIDs(in: current, humanOnly: true).subtracting(previousHuman) {
                    let owner = attentionSoundWorker(prompt, in: current)
                    _ = queueAttentionSound(prompt, in: current, worker: owner, claim: claim)
                }
            }
        }
        if codexRolloutBatches[id] == nil, !detached.retriedMetadata,
           let path = CodexRollout.transcriptPath(in: activity.fields) {
            readCodexChildMetadata(id, path: path, at: activity.time,
                                   retry: activity.name == "SubagentStart" && !activity.replay)
        }
        return accepted
    }

    private func noteCodexWorkerEnd(_ id: String, at time: Date) {
        endedSessions[id] = EndedSession(at: time, suspended: nil, suspendedUntil: time)
        codexWorkerCutoffs[id] = max(time, codexWorkerCutoffs[id] ?? .distantPast)
    }

    private func retireDetachedCodexWorker(_ id: String, at time: Date) {
        noteCodexWorkerEnd(id, at: time)
        codexProvisionalWorkers[id] = nil
        codexRolloutBatches[id] = nil
        codexMetadataRequests[id] = nil
        if sessions[id] != nil { removeSession(id, deleteSpool: false) }
    }

    private func showDetachedCodexApproval(_ worker: inout ProvisionalCodexWorker, id: String,
                                           row session: AgentSession, notify: Bool, openingAttention: Bool = false) {
        let previous = sessions[id]
        if !isLiveOnlyRow(id) { worker.hasOnlySocketActivity = false }
        // A nested request can outlive its visible provisional row until the real root appears.
        if sessionContexts[id] == worker.context, let previous, let episode = previous.attentionSound?.episode {
            let live = previous.waitingSubagentIDs.compactMap { child -> (String, Set<UUID>)? in
                let requests = liveWorkerAttentionSoundIDs(child, root: id, after: worker.ancestryCutoff)
                return requests.isEmpty ? nil : (child, requests)
            }
            if !live.isEmpty {
                worker.heldAttentionSound = ProvisionalCodexWorker.HeldAttentionSound(
                    episode: episode, workerRequests: Dictionary(uniqueKeysWithValues: live))
            }
            if !worker.detached {
                let remapping = rebuiltAttentionSoundIDs(from: previous, provisional: worker,
                                                         to: worker.liveAttentionSoundIDs(for: id),
                                                         events: worker.briefRequests)
                for (request, claim) in previous.attentionSoundClaims {
                    _ = worker.worker.queueAttentionSound(remapping[request] ?? request, for: id, claim: claim)
                }
                updateDetachedAttentionSound(episode, in: worker, id: id, opening: openingAttention) { remapping }
            }
        }
        var row = session
        let request = worker.pendingApproval(for: id)
        row.showDetachedWorkerRequest(request)
        row.possiblyStaleDetachedApproval = request != nil && worker.worker.approvalIsInactive(for: id, asOf: approvalObservedAt)
        row.setPhase(.working, at: request?.time ?? row.updatedAt)
        let questions = worker.worker.questions(for: id).filter { $0.at > worker.ancestryCutoff }
        row.replaceCodexSubagents([], requests: [], questions: questions, possiblyStaleWorkerIDs: [], at: row.updatedAt)
        worker.detachedSession = row
        codexProvisionalWorkers[id] = worker
        // Without an identified host, the normal session row remains the way to reach an approval.
        guard request != nil else {
            if previous != nil { removeSession(id, deleteSpool: false, preserveDetachedWorker: true) }
            return
        }
        sessionContexts[id] = worker.context
        deriveOpenedPullRequests(&row)
        sessions[id] = row
        mergeBriefRequests(worker.briefRequests, for: row)
        if notify, previous?.phase != .attention { onTransition?(row, previous?.phase ?? .idle) }
    }

    private func codexRoot(for inferred: CodexRollout.SubagentMeta, among roots: Set<String>) -> String? {
        inferred.rootID.flatMap { roots.contains($0) ? $0 : nil }
            ?? codexSubagents.root(for: inferred.parentID, among: roots)
    }

    private func codexRoot(for ancestry: ProvisionalCodexWorker.Ancestry, among roots: Set<String>) -> String? {
        ancestry.rollout.flatMap { codexRoot(for: $0, among: roots) }
            ?? ancestry.sessionHint.flatMap { codexSubagents.root(for: $0, among: roots) }
    }

    private func readCodexChildMetadata(_ id: String, path: String, at time: Date, retry: Bool) {
        let provisional = codexProvisionalWorkers[id]
        let provisionalContext = provisional?.detached == true ? provisional?.context : nil
        guard codexMetadataRequests[id] == nil,
              provisionalContext != nil || codexSubagents.needsMetadata(id) else { return }
        if provisionalContext != nil { codexProvisionalWorkers[id]?.retriedMetadata = true }
        let token = UUID()
        codexMetadataRequests[id] = token
        let home = codexHome
        let deliver = metadataDelivery
        metadataWork { [weak self] in
            let meta = CodexRollout.subagentMeta(path: path, id: id, home: home)
            deliver { [weak self] in
                guard let self, self.codexMetadataRequests[id] == token else { return }
                self.codexMetadataRequests[id] = nil
                if let provisionalContext {
                    guard let provisional = self.codexProvisionalWorkers[id],
                          provisional.context == provisionalContext else { return }
                    if let meta {
                        self.promoteCodexWorker(id, sessionID: id, inferred: meta, provisional: provisional)
                        return
                    }
                } else if let meta {
                    self.codexSubagents.enrich(id, with: meta)
                    self.syncCodexSubagents(at: time)
                    return
                }
                if retry {
                    // Codex can publish SubagentStart before creating the rollout file.
                    self.metadataRetry { [weak self] in
                        deliver { [weak self] in
                            self?.readCodexChildMetadata(id, path: path, at: time, retry: false)
                        }
                    }
                }
            }
        }
    }

    /// The worker's id is its rollout thread id (`CodexRollout.subagentMeta` accepts a rollout only when
    /// its `session_meta` id equals it), which is the key of the thread's row in Codex's database.
    private func readCodexChildModel(_ id: String, at time: Date) {
        guard let lookup = detailsLookup, codexSubagents.needsModel(id) else { return }
        var read = codexModelReads[id] ?? SubagentModelRead()
        guard read.inFlight == nil, read.attempts < Self.subagentModelReadLimit else { return }
        let now = clock()
        if let last = read.lastStartedAt, now.timeIntervalSince(last) < Self.codexModelReadSpacing { return }
        let token = UUID()
        read.attempts += 1
        read.inFlight = token
        read.lastStartedAt = now
        codexModelReads[id] = read
        let deliver = metadataDelivery
        metadataWork { [weak self] in
            let model = lookup(CodexHistory.agent, id, nil)?.model
            deliver { [weak self] in
                guard let self, self.codexModelReads[id]?.inFlight == token else { return }
                self.codexModelReads[id]?.inFlight = nil
                if self.codexSubagents.setModel(id, model) { self.syncCodexSubagents(at: time) }
            }
        }
    }

    /// Reads the model and effort of the subagent `event` names, when its row has no model yet.
    /// `retry` tries once more after a pause when the first read finds nothing, because Claude Code
    /// can announce a subagent before it writes the file. A subagent that has ended by the time the
    /// result arrives is not brought back.
    private func readClaudeSubagentMeta(session id: String, event ev: [String: Any], retry: Bool) {
        guard let session = sessions[id], session.agent == "claude" else { return }
        // A read still out for a subagent that has left the list is abandoned; its count stays.
        let live = Set(session.subagents.map(\.id))
        for agentID in claudeSubagentReads[id]?.keys.filter({ !live.contains($0) }) ?? [] {
            claudeSubagentReads[id]?[agentID]?.inFlight = nil
        }
        guard let agentID = AgentSession.agentID(ev), let path = ev["transcript_path"] as? String, !path.isEmpty else { return }
        readClaudeSubagentMeta(session: id, agentID: agentID, transcriptPath: path, retry: retry)
    }

    private func readClaudeSubagentMeta(session id: String, agentID: String, transcriptPath path: String, retry: Bool) {
        guard let lookup = subagentMetaLookup, let context = sessionContexts[id],
              let subagent = sessions[id]?.subagents.first(where: { $0.id == agentID }), subagent.model == nil else { return }
        var read = claudeSubagentReads[id]?[agentID] ?? SubagentModelRead()
        guard read.inFlight == nil, read.attempts < Self.subagentModelReadLimit else { return }
        let token = UUID()
        read.attempts += 1
        read.inFlight = token
        claudeSubagentReads[id, default: [:]][agentID] = read
        let deliver = metadataDelivery
        metadataWork { [weak self] in
            let info = lookup(path, agentID)
            deliver { [weak self] in
                guard let self, self.claudeSubagentReads[id]?[agentID]?.inFlight == token else { return }
                self.claudeSubagentReads[id]?[agentID]?.inFlight = nil
                guard self.sessionContexts[id] == context, var current = self.sessions[id],
                      let i = current.subagents.firstIndex(where: { $0.id == agentID }) else { return }
                if let info {
                    let before = current.subagents[i]
                    if before.model == nil { current.subagents[i].model = info.model }
                    if before.effort == nil { current.subagents[i].effort = info.effort }
                    if current.subagents[i] != before { self.sessions[id] = current }
                }
                if info == nil, retry {
                    self.metadataRetry { [weak self] in
                        deliver { [weak self] in
                            self?.readClaudeSubagentMeta(session: id, agentID: agentID, transcriptPath: path, retry: false)
                        }
                    }
                }
            }
        }
    }

    /// `before` is the row a live event or answer is about, as it was before any of it was applied.
    /// Returns the workers that joined a session.
    @discardableResult
    private func syncCodexSubagents(at time: Date, notifying before: AgentSession? = nil,
                                    openingWorkerAttention: Bool = false, soundNewHumanRequest: Bool = false,
                                    reportIndirectChanges: Bool = false) -> Set<String> {
        let joined = adoptWaitingCodexWorkers()
        let roots = codexRoots
        var endedWaits: [String] = []
        var uncoveredFailures: [AgentSession] = []
        for (id, var session) in sessions where roots.contains(id) {
            let previous = session
            updateCodexSubagents(&session, among: roots, at: time,
                                 openingAttention: openingWorkerAttention && id == before?.id)
            // A delayed start can correct elapsed time without changing the child's identity.
            guard session != previous || session.trackedBriefRequests != previous.trackedBriefRequests ||
                !session.subagents.elementsEqual(previous.subagents, by: {
                $0.startedAt == $1.startedAt
            }) else { continue }
            sessions[id] = session
            guard reportIndirectChanges, id != before?.id else { continue }
            // A worker permission can keep phone attention active while the Mac shows a failure.
            if previous.phase == .attention, session.phase != .attention {
                endedWaits.append(id)
            }
            if session.showsUnheardFailure, !previous.showsUnheardFailure {
                uncoveredFailures.append(previous)
            }
        }
        if let before, !report(before.id, replacing: before, at: time, joined: joined),
           soundNewHumanRequest, let current = sessions[before.id] {
            reportLiveAttentionSound(current, replacing: before, at: time)
        }
        for id in endedWaits { onIndirectWorkerAttentionEnded?(id) }
        for previous in uncoveredFailures {
            report(previous.id, replacing: previous, at: time, joined: joined, localOnly: true)
        }
        return joined
    }

    /// Returns the workers that joined a session.
    private func adoptWaitingCodexWorkers() -> Set<String> {
        let roots = codexRootsWithCutoffs
        var attempted: Set<String> = []
        while let (id, provisional) = codexProvisionalWorkers.first(where: { id, worker in
            guard !attempted.contains(id), worker.detached, let ancestry = worker.ancestry,
                  let root = codexRoot(for: ancestry, among: roots.subtracting([id])) else { return false }
            return sessions[root] != nil || (codexWorkerCutoffs[root] ?? .distantPast) > worker.ancestryCutoff
        }), let ancestry = provisional.ancestry {
            attempted.insert(id)
            promoteCodexWorker(id, sessionID: ancestry.sessionHint ?? id, inferred: ancestry.rollout,
                               provisional: provisional)
        }
        return attempted.filter { codexProvisionalWorkers[$0] == nil }
    }

    private func updateCodexSubagents(_ session: inout AgentSession, among roots: Set<String>, at time: Date,
                                     openingAttention: Bool = false) {
        let boundary = codexWorkerCutoffs[session.id] ?? .distantPast
        let children = codexSubagents.children(of: session.id, among: roots, after: boundary)
        // A verified worker whose later read failed was filed by its path. Its requests follow it
        // into the verified model; the path-only row is dropped below.
        for child in children {
            guard let legacy = session.takeLegacyCodexWorker(child.id) else { continue }
            codexSubagents.adoptLegacyWorker(legacy, id: child.id, host: session.id,
                                             after: max(boundary, codexWorkerCutoffs[child.id] ?? .distantPast))
        }
        let start = codexRequestCutoffs[session.id] ?? .distantPast
        let requests = codexSubagents.requests(for: children, since: start,
                                              after: boundary, asOf: approvalObservedAt)
        let questions = codexSubagents.questions(for: children, since: start, after: boundary)
        // An older transferred request can keep an inactive worker visible under a newer request.
        let possiblyStaleWorkerIDs = Set(children.filter { child in
            codexSubagents.hasTransferredApproval(child.id, since: start, after: boundary) &&
                codexSubagents.approvalIsInactive(for: child.id, asOf: approvalObservedAt)
        }.map(\.id))
        session.replaceCodexSubagents(children, requests: requests, questions: questions,
                                      possiblyStaleWorkerIDs: possiblyStaleWorkerIDs, at: time)
        session.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: session, humanOnly: $0) },
                                             opening: openingAttention,
                                             workerPermissions: { liveWorkerPermissionSoundIDs(in: session) })
    }

    private var codexRoots: Set<String> {
        Set(sessions.values.lazy.filter { $0.agent == "codex" && self.codexProvisionalWorkers[$0.id]?.detached != true }
            .map(\.id))
    }

    private var codexRootsWithCutoffs: Set<String> {
        codexRoots.union(codexWorkerCutoffs.keys.filter { codexProvisionalWorkers[$0]?.detached != true })
    }

    private func refreshMetadata(_ session: AgentSession, revision: Int, branch: Bool, title: Bool, includeDetails: Bool,
                                 transcriptPath: String?) {
        let id = session.id, cwd = session.cwd, agent = session.agent
        let branchToken = branch ? branchRequests[id] : nil
        let titleContext = sessionContexts[id]
        let lookup = title ? titleLookup : nil
        let generatedLookup = title ? generatedTitleLookup : nil
        let details = includeDetails ? detailsLookup : nil
        guard branch || lookup != nil || generatedLookup != nil || details != nil else { return }
        let branchLookup = self.branchLookup
        let deliver = metadataDelivery
        if details != nil { pendingDetails[id] = revision }
        metadataWork { [weak self] in
            let checkout = branch ? Git.checkout(for: cwd) : nil
            let foundBranch = branch ? branchLookup?(cwd) : nil
            let foundTitle = lookup?(agent, id, transcriptPath)
            let foundGenerated = generatedLookup?(agent, id, transcriptPath)
            let foundDetails = details?(agent, id, transcriptPath)
            deliver { [weak self] in
                guard let self, var current = self.sessions[id] else { return }
                if self.sessionContexts[id] == titleContext, self.pendingDetails[id] == revision {
                    self.pendingDetails[id] = nil
                }
                var applyBranch = false
                if let branchToken, self.branchRequests[id] == branchToken, current.cwd == cwd {
                    current.checkout = checkout
                    applyBranch = true
                }
                // An unrelated hook must not throw away a useful title. A newer nil or
                // empty lookup also leaves the last successful lookup intact. Both titles are judged
                // against the revision applied before this reply, so neither hides the other.
                if self.sessionContexts[id] == titleContext, revision > (self.titleApplied[id] ?? 0) {
                    var applied = false
                    if lookup != nil, let foundTitle, !foundTitle.isEmpty {
                        current.foundTitle = foundTitle
                        applied = true
                    }
                    if generatedLookup != nil, let foundGenerated, !foundGenerated.isEmpty {
                        current.generatedTitle = foundGenerated
                        applied = true
                    }
                    if applied { self.titleApplied[id] = revision }
                }
                if self.sessionContexts[id] == titleContext, let foundDetails {
                    if let model = foundDetails.model, !model.isEmpty,
                       revision > (self.modelRevision[id] ?? 0) {
                        current.model = model
                        self.modelRevision[id] = revision
                    }
                    if foundDetails.originator != nil || foundDetails.launchCwd != nil || foundDetails.branch != nil,
                       revision > (self.originatorRevision[id] ?? 0) {
                        if let originator = foundDetails.originator { current.originator = originator }
                        if let launchCwd = foundDetails.launchCwd { current.launchCwd = launchCwd }
                        if let recorded = foundDetails.branch { current.recordedBranch = recorded }
                        self.originatorRevision[id] = revision
                    }
                }
                // One rule for the branch: the test seam's answer, else what was read from disk, else the
                // recorded one. A checkout read earlier stands until a read says otherwise.
                if applyBranch {
                    current.branch = Self.branch(checkout: current.checkout, seam: branchLookup != nil,
                                                 lookedUp: foundBranch, recorded: current.recordedBranch)
                } else if branchLookup == nil, current.checkout == nil {
                    current.branch = current.recordedBranch
                }
                self.derivePullRequests(&current)
                if current.branch != self.sessions[id]?.branch || current.checkout != self.sessions[id]?.checkout ||
                    current.recordedBranch != self.sessions[id]?.recordedBranch ||
                    current.pullRequest != self.sessions[id]?.pullRequest ||
                    current.openedPullRequests != self.sessions[id]?.openedPullRequests ||
                    current.foundTitle != self.sessions[id]?.foundTitle ||
                    current.generatedTitle != self.sessions[id]?.generatedTitle ||
                    current.model != self.sessions[id]?.model || current.originator != self.sessions[id]?.originator ||
                    current.launchCwd != self.sessions[id]?.launchCwd {
                    if let existing = self.sessions[id],
                       RouteSnapshot(current, pin: self.tuiPins[id]) != RouteSnapshot(existing, pin: self.tuiPins[id]) {
                        self.bumpRoutingRevision(for: id)
                    }
                    self.sessions[id] = current
                }
            }
        }
    }

    /// How long a deferred jump waits for routing metadata before it goes ahead without it.
    @ObservationIgnored var jumpDeferralLimit: TimeInterval = 1

    /// Wait behind already submitted origin or launch-directory metadata before a Codex jump.
    /// The fence performs no I/O and cancels if the session was replaced in the meantime. If the
    /// metadata queue has not got there within `jumpDeferralLimit`, the jump goes ahead with
    /// what is known, so a click is never swallowed by a slow lookup.
    func deferJumpIfNeeded(_ id: String, completion: @escaping (AgentSession) -> Void) -> Bool {
        if let session = sessions[id] { rereadMissingOriginator(session) }
        guard let session = sessions[id], needsJumpMetadata(session), let context = sessionContexts[id] else { return false }
        let deliver = metadataDelivery
        let settled = Flag()
        let finish: (SessionStore?) -> Void = { store in
            guard !settled.value else { return }
            settled.value = true
            guard let store, store.sessionContexts[id] == context, let current = store.sessionForJump(id) else { return }
            completion(current)
        }
        metadataWork { [weak self] in
            deliver { finish(self) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + jumpDeferralLimit) { [weak self] in finish(self) }
        return true
    }

    /// A Codex run with no terminal and no originator yet may be a VS Code thread whose rollout was
    /// written after the last hook read it. Hooks are the only other trigger, so a click reads again;
    /// otherwise the jump would give up on a thread that is in VS Code.
    private func rereadMissingOriginator(_ session: AgentSession) {
        guard session.agent == CodexHistory.agent, session.originator == nil, !session.hasTerminal,
              detailsLookup != nil, pendingDetails[session.id] == nil else { return }
        metadataRevision += 1
        refreshMetadata(session, revision: metadataRevision, branch: false, title: true, includeDetails: true,
                        transcriptPath: nil)
    }

    /// Routing metadata can settle while a prepared jump waits for an earlier focus action.
    func sessionForJump(_ id: String) -> AgentSession? {
        guard var session = sessions[id] else { return nil }
        session.jumpMetadataPending = needsJumpMetadata(session)
        return session
    }

    private func needsJumpMetadata(_ session: AgentSession) -> Bool {
        guard session.agent == CodexHistory.agent, pendingDetails[session.id] != nil else { return false }
        return session.originator == nil
            || (session.origin == .cli && (session.launchCwd ?? "").isEmpty)
    }

    private final class Flag: @unchecked Sendable { var value = false }

    /// A failure the row shows that nobody has heard is always reported. Otherwise a change whose only new
    /// askers are workers in `joined` says nothing, as each asked on a row of its own, and a restored
    /// session reports only what involves a request made since the spool was read. The event that answers
    /// a request counts too, so its peek and phone alert follow the row.
    private func reports(_ session: AgentSession, replacing previous: AgentSession, joined: Set<String>) -> Bool {
        if session.showsUnheardFailure { return true }
        let asking = session.waitingSubagentIDs.subtracting(previous.waitingSubagentIDs)
        if !asking.isEmpty, asking.isSubset(of: joined) { return false }
        guard restored.contains(session.id) else { return true }
        let since = watchingSince ?? .distantFuture
        return session.hasRequest(after: since) || previous.hasRequest(after: since)
    }

    /// Reports what a change did to a row, however it came about, `previous` being the row before all of
    /// it: a new phase, or else a new alert within attention.
    @discardableResult
    private func report(_ id: String, replacing previous: AgentSession, at time: Date, liveFailure: Date? = nil,
                        joined: Set<String> = [], localOnly: Bool = false) -> Bool {
        guard var session = sessions[id], reports(session, replacing: previous, joined: joined) else { return false }
        let from = session.reportedPhase(replacing: previous, liveFailure: liveFailure)
        if from != session.phase {
            let transition = localOnly ? onLocalTransition : onTransition
            transition?(session, from)
        } else if session.noteWorkerReviewEscalation(from: previous, at: time) {
            sessions[id] = session
            onWorkerReviewEscalation?(session)
        } else {
            return false
        }
        return true
    }

    /// Marks the row and the caller's copy, which the peek is timed from.
    func noteFailureAnnounced(_ session: inout AgentSession) {
        sessions[session.id]?.noteFailureAnnounced()
        session.noteFailureAnnounced()
    }

    func loadSpool(at directory: URL = Paths.spool) {
        loadedSpool = directory
        watchingSince = watchingSince ?? clock()
        if recoveringSpool {
            // Recovery may already have read a snapshot that predates a successful socket bind.
            spoolReload = directory
            return
        }
        guard CodexSpool.hasPending(in: directory) else {
            replaySpool(Self.readSpool(at: directory))
            metadataWork { CodexSpool.pruneEndMarks(in: directory) }
            return
        }
        recoveringSpool = true
        recoverSpool(at: directory)
    }

    private func recoverSpool(at directory: URL) {
        let home = codexHome
        let deliver = metadataDelivery
        let retry = metadataRetry
        metadataWork { [weak self] in
            do {
                try CodexSpool.recover(in: directory, home: home)
            } catch CodexSpool.Failure.busy {
                retry { deliver { [weak self] in self?.recoverSpool(at: directory) } }
                return
            } catch {
                NSLog("Bellhop: could not recover deferred Codex hook events")
            }
            let spool = Self.readSpool(at: directory)
            deliver { [weak self] in self?.replaySpool(spool) }
            CodexSpool.pruneEndMarks(in: directory)
        }
    }

    private static let spoolSweepSpacing: TimeInterval = 60
    /// The folder the last spool load named. A store that never loaded one sweeps none.
    @ObservationIgnored private var loadedSpool: URL?
    @ObservationIgnored private var sweepingSpool = false
    @ObservationIgnored private var lastSpoolSweep = Date.distantPast

    /// Applies the events hooks set aside on a busy lock, so they do not pile up until the next launch.
    /// Nothing is replayed: the socket has already delivered them.
    private func sweepDeferredSpool() {
        guard let directory = loadedSpool, !sweepingSpool, !recoveringSpool else { return }
        let now = clock()
        let elapsed = now.timeIntervalSince(lastSpoolSweep)
        // A clock moved back counts as due, or no sweep would run until it caught up.
        guard elapsed < 0 || elapsed >= Self.spoolSweepSpacing else { return }
        sweepingSpool = true
        lastSpoolSweep = now
        let home = codexHome
        let deliver = metadataDelivery
        metadataWork { [weak self] in
            if CodexSpool.hasPending(in: directory) {
                do {
                    try CodexSpool.recover(in: directory, home: home)
                } catch CodexSpool.Failure.busy {
                    // The next sweep takes what is left.
                } catch {
                    NSLog("Bellhop: could not recover deferred Codex hook events")
                }
            }
            CodexSpool.pruneEndMarks(in: directory)
            deliver { [weak self] in self?.sweepingSpool = false }
        }
    }

    private struct SpoolContents {
        let envelopes: [[String: Any]]
        let rootEnds: [String: Date]
        let workerEnds: [String: Date]
    }

    private static func readSpool(at directory: URL) -> SpoolContents {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let envelopes: [[String: Any]] = files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  CodexWorkerSpool.canReplay(obj, at: file)
            else { return nil }
            return obj
        }
        return SpoolContents(envelopes: envelopes, rootEnds: CodexSpool.rootEnds(in: directory),
                             workerEnds: CodexSpool.workerEnds(in: directory))
    }

    private func replaySpool(_ spool: SpoolContents) {
        codexWorkerCutoffs.merge(spool.rootEnds, uniquingKeysWith: max)
        let endedWorker = reconcileRetainedCodexWorkerEnds(spool.workerEnds)
        for envelope in spool.envelopes { ingest(envelope, source: .spool) }
        if !spool.rootEnds.isEmpty || endedWorker { syncCodexSubagents(at: clock()) }
        pruneAfterSpoolReplay = true
        finishSpoolReplayIfReady()
    }

    private func reconcileRetainedCodexWorkerEnds(_ ends: [String: Date]) -> Bool {
        var changed = false
        for (id, time) in ends where time > (endedSessions[id]?.at ?? .distantPast) {
            if var worker = codexProvisionalWorkers[id], let row = worker.detachedSession,
               worker.pendingApproval(for: id) != nil {
                if time >= worker.latestActivity {
                    retireDetachedCodexWorker(id, at: time)
                } else {
                    noteCodexWorkerEnd(id, at: time)
                    worker.ancestryCutoff = max(worker.ancestryCutoff, time)
                    worker.worker.endWorkerApprovals(id, through: time)
                    showDetachedCodexApproval(&worker, id: id, row: row, notify: false)
                }
                changed = true
            } else if codexSubagents.endTransferredApproval(id, at: time) {
                noteCodexWorkerEnd(id, at: time)
                changed = true
            }
        }
        return changed
    }

    private func finishSpoolReplayIfReady() {
        guard pruneAfterSpoolReplay, !codexRolloutBatches.values.contains(where: { $0.pending != nil }) else { return }
        pruneAfterSpoolReplay = false
        recoveringSpool = false
        liveEndsDuringSpoolRecovery.removeAll()
        let reload = spoolReload
        spoolReload = nil
        // A replay is silent, but this can time out a request over a failure nobody has heard, which sounds.
        prune(now: clock())
        if let reload { loadSpool(at: reload) }
    }

    static let housekeepingInterval: TimeInterval = 4

    func startHousekeeping() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.housekeepingInterval, repeats: true) { [weak self] _ in
            self?.prune()
            self?.sweepCodexTerminals()
            self?.refreshCheckouts()
        }
    }

    /// The row's branch. `seam` is true when a test or snapshot replaced the lookup, whose answer
    /// (even nil) wins; else a checkout that was read decides (nil when detached); else the branch
    /// the transcript or Codex recorded.
    static func branch(checkout: Git.Checkout?, seam: Bool, lookedUp: String?, recorded: String?) -> String? {
        if seam { return lookedUp }
        if let checkout { return checkout.branch }
        return recorded
    }

    /// Re-reads every live session's checkout from disk, off the main thread, so a `git switch` that
    /// no hook reports still reaches the row. One sweep at a time; the `HEAD` cache keeps a quiet
    /// repository down to one `stat` per session. Each answer is applied to the sessions still in
    /// the directory that was read. Called on the housekeeping tick.
    func refreshCheckouts() {
        guard !checkoutSweeping else { return }
        let cwds = Set(sessions.values.map(\.cwd).filter { !$0.isEmpty })
        guard !cwds.isEmpty else {
            onCheckoutSweep?()
            return
        }
        let cache = headCache
        let branchLookup = self.branchLookup
        let deliver = metadataDelivery
        checkoutSweeping = true
        metadataWork {
            let read = Git.checkouts(for: cwds, cache: cache)
            let looked = branchLookup.map { lookup in Dictionary(uniqueKeysWithValues: cwds.map { ($0, lookup($0)) }) }
            deliver { [weak self] in
                guard let self else { return }
                self.checkoutSweeping = false
                self.headCache = read.cache
                self.applyCheckouts(read.found, read: cwds, lookedUp: looked)
                self.onCheckoutSweep?()
            }
        }
    }

    private func applyCheckouts(_ found: [String: Git.Checkout], read: Set<String>, lookedUp: [String: String?]?) {
        for (id, session) in sessions where read.contains(session.cwd) {
            var current = session
            current.checkout = found[session.cwd]
            current.branch = Self.branch(checkout: current.checkout, seam: lookedUp != nil,
                                         lookedUp: lookedUp?[session.cwd] ?? nil, recorded: current.recordedBranch)
            derivePullRequests(&current)
            if current != session {
                if current.checkout?.path != session.checkout?.path { bumpRoutingRevision(for: id) }
                sessions[id] = current
            }
        }
    }

    /// The open pull request for a session's checked-out branch, from its own repository's list.
    /// A detached session, one with no checkout and one showing only a recorded branch have none.
    private func pullRequest(for session: AgentSession) -> PullRequest? {
        guard let checkout = session.checkout, let branch = checkout.branch else { return nil }
        return pullRequests[checkout.repository]?.byBranch[branch]
    }

    /// The pull requests the session opened that may still be open, besides its branch's own. One a
    /// repository lists is shown as listed; one the lists say nothing sure about, by its number alone.
    private func deriveOpenedPullRequests(_ session: inout AgentSession) {
        guard !session.openedLinks.isEmpty else { return }
        let own = session.pullRequest.flatMap {
            OpenedPullRequestLink($0.url.absoluteString, observed: .distantPast)?.key
        }
        // Two clones can list one repository: the newer answer speaks, and the same one each time.
        let lists = pullRequests.sorted { ($0.value.started, $0.key) > ($1.value.started, $1.key) }
        session.deriveOpenedPullRequests { link in
            // Worked out even for a link not shown: what a list proves now, a later failure cannot.
            let pull = openPullRequest(for: &link, in: lists)
            return showsOpenedPullRequests && link.key != own ? pull : nil
        }
    }

    /// What `lists`, newest first, leave of `link` to show. A pull request proven closed stays so until
    /// a run started after the one that proved it lists it, whatever becomes of the lists meanwhile.
    private func openPullRequest(for link: inout OpenedPullRequestLink,
                                 in lists: [(key: String, value: PullRequestList)]) -> PullRequest? {
        // A run that started before the link was seen may have asked before the pull request existed.
        let deciding = lists.first { repository, list in
            list.open[link.key] != nil || list.isComplete && list.started > link.observed
                && pullRequestRepositories[repository]?.contains(link.repository) == true
        }?.value
        guard let deciding else {
            return link.closed == nil ? PullRequest(number: link.number, isDraft: false, url: link.url) : nil
        }
        if let open = deciding.open[link.key] {
            if let proof = link.closed, deciding.started <= proof { return nil }
            link.closed = nil
            return open
        }
        // The first proof is enough, as runs are made one at a time, and keeping it leaves the row
        // unchanged when a later run says the same.
        if link.closed == nil { link.closed = deciding.started }
        return nil
    }

    private func derivePullRequests(_ session: inout AgentSession) {
        session.pullRequest = pullRequest(for: session)
        deriveOpenedPullRequests(&session)
    }

    private func derivePullRequests() {
        for (id, session) in sessions {
            var current = session
            derivePullRequests(&current)
            if current != session { sessions[id] = current }
        }
    }

    /// Keeps the links the hook reported on the row the event belongs to, a Codex worker's on its root.
    private func noteOpenedPullRequests(_ event: [String: Any], from id: String, agent: String,
                                        inferred: CodexRollout.SubagentMeta?, at time: Date) {
        guard let reported = event[HookDialect.openedPullRequestsKey] as? [String] else { return }
        let links = reported.compactMap { OpenedPullRequestLink($0, observed: time) }
        guard !links.isEmpty else { return }
        var row = id
        if agent == "codex" {
            let child = AgentSession.agentID(event) ?? inferred?.id ?? id
            row = codexSubagents.root(for: child, among: codexRoots)
                ?? inferred.flatMap { codexRoot(for: $0, among: codexRoots) }
                ?? (child == id ? nil : codexSubagents.root(for: id, among: codexRoots))
                ?? child
        }
        // An event from before the session ended is not the next one's.
        guard time >= (endedSessions[row]?.at ?? .distantPast) else { return }
        if var session = sessions[row] {
            for link in links { session.noteOpened(link) }
            deriveOpenedPullRequests(&session)
            if session != sessions[row] { sessions[row] = session }
        }
        // A worker whose root is not known yet may have no row to hold them.
        for link in links { codexProvisionalWorkers[row]?.detachedSession?.noteOpened(link) }
    }

    /// A row that turns out to be another's worker leaves its links there.
    private func carryOpenedPullRequests(of worker: AgentSession?, to session: inout AgentSession) {
        guard let worker, !worker.openedLinks.isEmpty else { return }
        for link in worker.openedLinks.reversed() { session.noteOpened(link) }
        deriveOpenedPullRequests(&session)
    }

    /// Stores a repository's open pull requests by head branch, or drops them when `byBranch` is nil,
    /// with nothing known about what else is open.
    func setPullRequests(_ byBranch: [String: PullRequest]?, forRepository repository: String) {
        setPullRequestList(byBranch.map { PullRequestList(byBranch: $0) }, forRepository: repository)
    }

    /// Stores a repository's list, or drops it when `list` is nil (gh failed, the switch went off, or
    /// no session is left there), and re-derives every session's pull requests.
    func setPullRequestList(_ list: PullRequestList?, forRepository repository: String) {
        pullRequests[repository] = list
        if let list, !list.repositories.isEmpty { pullRequestRepositories[repository] = list.repositories }
        derivePullRequests()
    }

    func setShowsOpenedPullRequests(_ shows: Bool) {
        guard shows != showsOpenedPullRequests else { return }
        showsOpenedPullRequests = shows
        derivePullRequests()
    }

    /// Drops a repository's check verdicts and keeps its pull request numbers.
    func clearPullRequestChecks(forRepository repository: String) {
        guard var list = pullRequests[repository] else { return }
        list.clearChecks()
        setPullRequestList(list, forRepository: repository)
    }

    /// The events that bring a removed session back: the user has used it again.
    private static let reviving: Set<String> = ["UserPromptSubmit", "SessionStart", "PreToolUse"]

    /// The user removes a session. It stays hidden, whatever else it reports, until it is used again.
    func dismiss(_ id: String) {
        guard let session = sessions[id] else { return }
        dismissed.insert(id)
        let time = session.agent == "codex" ? max(clock(), session.updatedAt) : nil
        if let time {
            codexWorkerCutoffs[id] = max(time, codexWorkerCutoffs[id] ?? .distantPast)
            try? CodexSpool.discard(id, worker: false, in: codexSpool, home: codexHome, at: time)
            if codexProvisionalWorkers[id]?.detached == true {
                codexMetadataRequests[id] = nil
                try? CodexSpool.discard(id, worker: true, in: codexSpool, home: codexHome, at: time)
            }
        }
        // Its process was alive when it was last pruned; `prune` lets it go once that ends.
        if session.agent == "claude", session.pid > 0 {
            runningDismissed.insert(id)
            dismissedProcess[id] = (session.pid, pidStarts[id])
        }
        remove(id, discardAt: time)
    }

    /// Codex hooks run in a shared daemon that outlives every TUI, so its pid says nothing about
    /// a thread. Looks for each such thread's TUI in one read of the process table, off the main
    /// thread. The first match is pinned (pid and start time); after that the session lives while
    /// that process does, and goes after `Liveness.tuiMissLimit` sweeps in a row that miss it (see
    /// `Liveness.tuiGone`). Silent: no sound, no peek.
    func sweepCodexTerminals(now: Date = Date()) {
        guard !sweeping else { return }
        let tracked = sessions.values.filter { Liveness.tracksTUI($0) && codexProvisionalWorkers[$0.id]?.detached != true }
        let threads = codexThreads
        guard !tracked.isEmpty || threads != nil else { return }
        let probes = tracked.map {
            CodexTerminals.Probe(id: $0.id, cwd: $0.tuiCwd, alsoIn: $0.otherTuiCwds, origin: $0.origin, pinned: tuiPins[$0.id],
                                 fresh: !tuiSwept.contains($0.id) && isFresh($0, now: now), creator: tuiCreators[$0.id])
        }
        let stamps = Dictionary(uniqueKeysWithValues: tracked.map { ($0.id, $0.updatedAt) })
        let detached = codexProvisionalWorkers.filter { $0.value.detached }.keys
        let taken = Set(sessions.keys.map { $0.lowercased() }).union(dismissed.map { $0.lowercased() })
            .union(detached.map { $0.lowercased() })
        let handled = discovered
        let sources = codexSources
        let deliver = metadataDelivery
        sweeping = true
        metadataWork {
            // One read of the process table answers both the liveness check and the discovery.
            let processes = sources.processes()
            let swept = processes.map { CodexTerminals.sweep(probes, processes: $0) }
            let found = processes.flatMap { table in
                threads.map { CodexDiscovery.discover(processes: table, taken: taken, handled: handled, threads: $0) }
            } ?? []
            let table = Dictionary((processes ?? []).map { ($0.identity, $0.tty) },
                                   uniquingKeysWith: { first, _ in first })
            deliver { [weak self] in
                self?.sweeping = false
                guard let swept else {
                    // An unreadable table says nothing; it also breaks a run of misses.
                    for id in stamps.keys { self?.tuiMisses[id] = nil }
                    return
                }
                self?.applySweep(swept, probes: probes, stamps: stamps, now: now, ttys: table)
                self?.addDiscovered(found, present: Set(table.keys), now: now)
            }
        }
    }

    private func applySweep(_ swept: CodexTerminals.Sweep, probes: [CodexTerminals.Probe], stamps: [String: Date],
                            now: Date, ttys: [CodexTerminals.Identity: String]) {
        let probed = Dictionary(uniqueKeysWithValues: probes.map { ($0.id, $0) })
        for (id, stamp) in stamps {
            // An event since the look began says the session is in use, and so does corrected
            // metadata: launch details can arrive without a newer event, and a verdict reached from
            // the old directory or origin says nothing about the session as it is now.
            guard codexProvisionalWorkers[id]?.detached != true,
                  let s = sessions[id], s.updatedAt == stamp, let verdict = swept.verdicts[id],
                  let probe = probed[id], s.tuiCwd == probe.cwd, s.otherTuiCwds == probe.alsoIn,
                  s.origin == probe.origin else {
                tuiMisses[id] = nil
                continue
            }
            tuiSwept.insert(id)
            if let creator = swept.creators[id] { tuiCreators[id] = creator }
            // A TUI that started after the thread went quiet cannot be the thread's own, so it is
            // never recorded as its lone TUI: after a restart the thread's own TUI may be gone and
            // only a stranger left.
            if tuiLone[id] == nil, let lone = swept.loneTUI[id],
               lone.started <= s.updatedAt.addingTimeInterval(CodexTerminals.startSlack) {
                tuiLone[id] = lone
            }
            tuiEvidence[id] = swept.supersessionTUI[id]
            switch verdict {
            case .matched(let identity, let exact):
                let oldPin = tuiPins[id]
                tuiPins[id] = identity
                if oldPin != identity { bumpRoutingRevision(for: id) }
                tuiMisses[id] = nil
                // A process that has a row never gets another from discovery, even after that row is removed.
                discovered.insert(identity)
                if exact, let tty = ttys[identity] { bind(id, to: identity, tty: tty) }
            case .alive:
                tuiMisses[id] = nil
            case .seen:
                tuiSeenAt[id] = now
                tuiMisses[id] = nil
            case .gone:
                tuiMisses[id, default: 0] += 1
                if Liveness.tuiGone(s, misses: tuiMisses[id], lastSeen: nil, now: now) { remove(id) }
            case .unmatched:
                if Liveness.tuiGone(s, misses: nil, lastSeen: tuiSeenAt[id], now: now) { remove(id) }
            }
        }
        removeSupersededThreads(swept, probes: probes, stamps: stamps)
    }

    /// Gives a row the terminal and pid of the TUI that holds its thread, so a jump finds the right
    /// tab; a hook from the shared daemon reports neither. Only a row with no terminal of its own.
    private func bind(_ id: String, to tui: CodexTerminals.Identity, tty: String) {
        let sweepEvidence = TerminalRouteEvidence(
            pid: tui.pid,
            startedExact: tui.startedExact,
            tty: tty.isEmpty ? nil : tty,
            env: [:],
            provenance: .tuiSweep
        )
        guard var row = sessions[id], Liveness.tracksTUI(row),
              row.pid != tui.pid || row.tty != tty || !row.tuiBound || row.routeEvidence != sweepEvidence
        else { return }
        row.pid = tui.pid
        row.tty = tty
        row.tuiBound = true
        row.routeEvidence = sweepEvidence
        bumpRoutingRevision(for: id)
        sessions[id] = row
    }

    /// Makes a row for each TUI the sweep found holding a thread that has none. The row is pinned
    /// to that process, so it goes when the process does (see `applySweep`). Silent, and its time is
    /// the process's start, so no hook that follows can look older than the row.
    private func addDiscovered(_ found: [CodexDiscovery.Found], present: Set<CodexTerminals.Identity>, now: Date) {
        discovered.formIntersection(present)
        var addedRoot = false
        for item in found {
            let id = item.record.id, proc = item.proc
            // `found` was read before this sweep's own matches were noted, so check again.
            guard sessions[id] == nil, codexProvisionalWorkers[id]?.detached != true,
                  !dismissed.contains(id), !discovered.contains(proc.identity) else { continue }
            var s = AgentSession(id: id, at: proc.started)
            s.agent = CodexHistory.agent
            s.cwd = item.record.cwd.isEmpty ? proc.cwd : item.record.cwd
            s.foundTitle = item.record.name
            s.generatedTitle = item.record.generatedTitle
            s.firstPrompt = item.record.firstPrompt
            s.pid = proc.pid
            s.tty = proc.tty
            s.tuiBound = true
            s.routeEvidence = TerminalRouteEvidence(
                pid: proc.pid,
                startedExact: proc.exactStartTime,
                tty: proc.tty.isEmpty ? nil : proc.tty,
                env: [:],
                provenance: .tuiSweep
            )
            s.setPhase(.idle, at: proc.started)
            metadataRevision += 1
            lifecycleGeneration &+= 1
            sessions[id] = s
            addedRoot = true
            tuiPins[id] = proc.identity
            bumpRoutingRevision(for: id)
            tuiSwept.insert(id)
            discovered.insert(proc.identity)
            sessionContexts[id] = UUID()
            branchRequests[id] = UUID()
            refreshMetadata(s, revision: metadataRevision, branch: true, title: true, includeDetails: true,
                            transcriptPath: nil)
        }
        if addedRoot { syncCodexSubagents(at: now) }
    }

    /// Whether the thread was made just now: this first sighting falls within the start window of
    /// its creation time. A thread resumed from the picker is old by then. Only the sighting
    /// counts, never `startedAt`: the spool keeps just a thread's last event, so after a restart
    /// that event can sit right after a long-ago creation and make an old thread look new.
    private func isFresh(_ s: AgentSession, now: Date) -> Bool {
        guard let created = CodexTerminals.creationTime(ofThread: s.id) else { return false }
        let age = now.timeIntervalSince(created)
        return age >= -CodexTerminals.startSlack && age <= CodexTerminals.startWindow
    }

    /// `/new` or `/resume` can replace a waiting thread in its sole pinned TUI. A row is removed
    /// only when all of these hold:
    /// - the older thread is waiting (your turn or idle), never working or needing the human;
    /// - it is pinned on certainty (exact argv or rollout proof, or the one TUI in its creation
    ///   window), never a lone-TUI guess, and that TUI is the only one in its directories;
    /// - the newer thread is an interactive CLI thread (`Liveness.isInteractiveCLIThread`) in the same
    ///   directory with a later event, created after the pinned TUI started, and not pinned to
    ///   another TUI. `codex exec` runs, the desktop app and VS Code threads share the directory
    ///   but not the TUI, so they never count;
    /// - the newer thread's own evidence names the pinned TUI (`Sweep.supersessionTUI`). Without a
    ///   known creator an unrelated TUI elsewhere makes that ambiguous, because a picker resume
    ///   keeps the thread's old directory. With one (the pinned TUI was the only TUI that could
    ///   have made the fresh newer thread, `tuiCreators`) a TUI elsewhere does not make the newer
    ///   thread ambiguous, but then the older thread must also have been silent since the newer one
    ///   was created, and no TUI outside the older thread's directories may have started before its
    ///   last update (`Sweep.earliestOutside`): such a TUI may have picker-resumed the older thread
    ///   and still hold it, while the creator only made the newer one;
    /// - the sweep's metadata (directories, origin, last event) still matches the session.
    private func removeSupersededThreads(_ swept: CodexTerminals.Sweep, probes: [CodexTerminals.Probe],
                                         stamps: [String: Date]) {
        guard !swept.soleTUI.isEmpty else { return }
        // Metadata can change the matching directories or origin without advancing the hook time.
        let current = Set(probes.compactMap { probe -> String? in
            guard let s = sessions[probe.id], s.updatedAt == stamps[s.id], Liveness.tracksTUI(s),
                  s.tuiCwd == probe.cwd, s.otherTuiCwds == probe.alsoIn, s.origin == probe.origin else { return nil }
            return s.id
        })
        for id in swept.soleTUI {
            guard current.contains(id), let old = sessions[id], let pin = tuiPins[id],
                  old.phase == .yourTurn || old.phase == .idle else { continue }
            let newer = sessions.values.contains { other in
                other.id != id && current.contains(other.id) && Liveness.isInteractiveCLIThread(other)
                    && other.tuiCwd == old.tuiCwd && other.updatedAt > old.updatedAt
                    && swept.supersessionTUI[other.id] == pin
                    && (tuiPins[other.id] == nil || tuiPins[other.id] == pin)
                    && (CodexTerminals.creationTime(ofThread: other.id).map { $0 > pin.started } ?? false)
                    && (tuiCreators[other.id] != pin
                        || (CodexTerminals.creationTime(ofThread: other.id).map { old.updatedAt < $0 } ?? false)
                        && olderThreadIsOnlyHeldHere(old, swept))
            }
            if newer { remove(id) }
        }
    }

    /// Whether no TUI outside the older thread's directories could hold it. Resuming a thread
    /// updates it, so a TUI that started after the thread's last update cannot have resumed it;
    /// one that started before may have, without naming it. `startSlack` covers clock rounding.
    ///
    /// Known gap: Codex 0.174 likely fires SessionStart(source: resume) on the first prompt, not
    /// at resume time. So a picker resume with no prompt yet, followed by `/new` in another TUI,
    /// can briefly remove the older row. It returns on that thread's next hook event, because
    /// `remove` does not dismiss. An accepted, bounded trade-off.
    private func olderThreadIsOnlyHeldHere(_ old: AgentSession, _ swept: CodexTerminals.Sweep) -> Bool {
        guard let earliest = swept.earliestOutside[old.id] else { return true }
        return earliest > old.updatedAt.addingTimeInterval(CodexTerminals.startSlack)
    }

    /// Forget sessions whose process has gone away without a SessionEnd, drop background
    /// shells whose process is gone, find ones no hook announced, then expire silent subagents
    /// and stale shell holds. `descendants` lists the processes under a pid.
    func prune(now: Date = Date(), alive: (Int32) -> Bool = Liveness.processExists,
               descendants: (Int32) -> [ProcessTree.Descendant] = ProcessTree.descendantProcesses,
               startOf: (Int32) -> Double? = Liveness.processStart) {
        approvalObservedAt = now
        endedSessions = endedSessions.filter { now.timeIntervalSince($0.value.at) <= Liveness.idleExpiry }
        codexProvisionalWorkers = codexProvisionalWorkers.filter {
            now.timeIntervalSince($0.value.latestActivity) <= AgentSession.subagentExpiry
                || $0.value.pendingApproval(for: $0.key) != nil
        }
        codexWorkerCutoffs = codexWorkerCutoffs.filter {
            sessions[$0.key] != nil || now.timeIntervalSince($0.value) <= Liveness.idleExpiry
        }
        for id in endedSessions.keys where endedSessions[id]?.suspended != nil {
            if let expires = endedSessions[id]?.suspendedUntil, now >= expires { endedSessions[id]?.suspended = nil }
        }
        for (id, s) in sessions where codexProvisionalWorkers[id]?.detached != true
            && Liveness.isGone(s, restored: restored.contains(id), now: now, alive: alive,
                               started: pidStarts[id], startOf: startOf) {
            remove(id)
        }
        // A dismissed session's process is gone: its transcript is history again.
        let finished = runningDismissed.filter { id in
            guard let process = dismissedProcess[id] else { return true }
            return !Liveness.isSameProcess(pid: process.pid, started: process.started, alive: alive, startOf: startOf)
        }
        if !finished.isEmpty {
            runningDismissed.subtract(finished)
            for id in finished { dismissedProcess[id] = nil }
        }
        for (id, s) in sessions { checkShells(id, s, now: now, descendants: descendants) }
        let unexpired = sessions
        expireSubagents(now: now)
        let waiting = sessions.values.lazy.filter { $0.agent == "codex" }.reduce(into: Set<String>()) { waiting, root in
            let start = codexRequestCutoffs[root.id] ?? .distantPast
            let cutoff = codexWorkerCutoffs[root.id] ?? .distantPast
            waiting.formUnion(root.waitingSubagentIDs.filter {
                codexSubagents.hasTransferredApproval($0, since: start, after: cutoff)
            })
        }
        for child in codexSubagents.expire(at: now, keeping: waiting) { discardCodexWorker(child) }
        for (id, row) in sessions {
            guard let worker = codexProvisionalWorkers[id], worker.detached, worker.pendingApproval(for: id) != nil
            else { continue }
            let inactive = worker.worker.approvalIsInactive(for: id, asOf: approvalObservedAt)
            if row.possiblyStaleApproval != inactive { sessions[id]?.possiblyStaleDetachedApproval = inactive }
        }
        syncCodexSubagents(at: now)
        for (id, previous) in unexpired where sessions[id]?.showsUnheardFailure == true {
            report(id, replacing: previous, at: now)
        }
        expireShellHolds(now: now)
    }

    /// Drops shells whose process is gone and, once the main thread's turn has ended, adds Claude
    /// command shells still running under the session that no hook announced (Bellhop restarted,
    /// or missed the launch). Such a shell is the subagent's when exactly one could own it, else the
    /// main thread's (it is listed, never holds). A stopped subagent's held shell that ends is kept
    /// as ended for `AgentSession.resumeGrace`: the subagent usually resumes on the news. The last
    /// hold ending is a finished moment, like `SubagentStop`; finding a shell is silent.
    private func checkShells(_ id: String, _ s: AgentSession, now: Date,
                             descendants: (Int32) -> [ProcessTree.Descendant]) {
        // The main turn ended, or a restart left only a subagent's events to go on.
        let discovering = s.basePhase == .yourTurn || (s.basePhase == .idle && s.runningSubagentCount > 0)
        let live = s.shells.filter { $0.endedAt == nil }
        // A command queued behind a permission prompt has no process yet: hold every shell
        // while the session waits on the human.
        guard s.agent == "claude", s.pid > 0, !live.isEmpty || discovering, s.phase != .attention else {
            shellMisses[id] = nil
            return
        }
        let processes = descendants(s.pid)
        let result = ShellLiveness.step(shells: live, misses: shellMisses[id] ?? [:], commands: processes.map(\.command))
        shellMisses[id] = result.misses.isEmpty ? nil : result.misses
        let kept = Set(result.shells.map(\.id))
        let running = Set(s.subagents.filter(\.holds).map(\.id))
        // Only announced background work makes its subagent resume; a found shell may have been foreground.
        let ended = live.filter { shell in
            guard !kept.contains(shell.id), shell.holds, !shell.discovered else { return false }
            // The main thread's own shell: Claude Code wakes the model when it exits. A restored
            // session has no turn to wait for.
            guard let agent = shell.agentID else { return !restored.contains(id) }
            return !running.contains(agent)
        }.map { shell -> BackgroundShell in
            var shell = shell
            shell.endedAt = now
            return shell
        }
        let found = discovering ? ShellLiveness.discover(processes, known: result.shells, owners: s.shellOwners,
                                                         foreground: s.foregroundCommands, now: now,
                                                         within: AgentSession.shellHoldLimit) : []
        guard result.shells.count != live.count || !found.isEmpty, var next = sessions[id] else { return }
        next.setShells(s.shells.filter { $0.endedAt != nil } + ended + result.shells + found, at: now)
        sessions[id] = next
        if found.isEmpty { finished(id, from: s.phase, to: next) }
    }

    /// A live phase change that the housekeeping tick made: the last hold ended, so it is a your-turn
    /// moment like `SubagentStop`. A restored session never sounds.
    private func finished(_ id: String, from old: Phase, to session: AgentSession) {
        guard old == .working, session.phase != .working, !restored.contains(id) else { return }
        onTransition?(session, old)
    }

    /// A shell that has held a session for `shellHoldLimit` stops holding it, and an ended shell whose
    /// subagent did not resume within `resumeGrace` is forgotten. When that ends the last hold it is
    /// the turn's finished moment, once.
    private func expireShellHolds(now: Date) {
        for (id, s) in sessions where s.shells.contains(where: \.holds) {
            var next = s
            guard next.expireShellHolds(now: now) else { continue }
            sessions[id] = next
            finished(id, from: s.phase, to: next)
        }
    }

    /// What routing a click to a Codex thread needs from the store beyond the process table: which
    /// TUIs have moved on to a newer thread, and which one TUI could stand in for this thread by
    /// the lone-TUI guess (see `CodexTerminals.JumpHints`). `activeAt` is the thread's last event,
    /// which a row has and a Recent entry brings as its `lastActive`.
    func jumpHints(forThread id: String, activeAt: Date) -> CodexTerminals.JumpHints {
        let key = id.lowercased()
        var hints = CodexTerminals.JumpHints()
        for (otherID, other) in sessions where otherID.lowercased() != key {
            if let pin = tuiPins[otherID] { hints.occupied.insert(pin) }
            guard other.updatedAt > activeAt else { continue }
            if let pin = tuiPins[otherID] { hints.movedOn.insert(pin) }
            // A thread made in a TUI after that TUI started: its evidence names the TUI it was made in.
            if let named = tuiEvidence[otherID], let made = CodexTerminals.creationTime(ofThread: otherID),
               made > named.started, Liveness.isInteractiveCLIThread(other) {
                hints.movedOn.insert(named)
            }
        }
        // Only once a sweep has judged the thread: before that nothing says which TUI is its own.
        if let row = sessions[id], Liveness.tracksTUI(row), tuiPins[id] == nil, tuiSwept.contains(id) {
            hints.restrictLone = true
            hints.loneTUI = tuiLone[id]
        }
        return hints
    }

    func jumpHints(for session: AgentSession) -> CodexTerminals.JumpHints {
        jumpHints(forThread: session.id, activeAt: session.updatedAt)
    }

    /// What stopping a session's process needs that its row does not hold: the pid with the start time
    /// the hook recorded for it, the TUI a sweep pinned, and what the store knows about other TUIs.
    /// Nil for an id with no row. A Codex row's recorded start is not used: its hooks run in the shared
    /// daemon, so that start is the daemon's and the row's own process is the pin. A Claude row whose
    /// process another Claude row also claims (`/clear` or `/resume` start a new session id in the same
    /// process, and the older row is dropped when the new one starts, but a row kept by a missed event
    /// would still say the same) has no recorded start, so it is not verifiable and is never stopped.
    func restartContext(for id: String) -> RestartContext? {
        guard let row = sessions[id] else { return nil }
        var recorded: Date?
        if !Liveness.tracksTUI(row), let start = pidStarts[id], start.isFinite, start > 0,
           !sharesProcess(row) {
            recorded = Date(timeIntervalSince1970: start)
        }
        return RestartContext(pid: row.pid, recordedStart: recorded, pin: tuiPins[id], tty: row.tty,
                              jumpHints: jumpHints(for: row))
    }

    /// Whether another Claude row records the same process (pid) as this one.
    private func sharesProcess(_ row: AgentSession) -> Bool {
        guard row.agent == "claude", row.pid > 0 else { return false }
        return sessions.values.contains { $0.id != row.id && $0.agent == "claude" && $0.pid == row.pid }
    }

    /// A subagent that never sent `SubagentStop` must not hold a session at working forever.
    /// This is housekeeping, not a your-turn moment: it is late by up to the expiry, so it neither
    /// sounds nor peeks, unless `prune` finds that it uncovered a failure nobody has heard.
    private func expireSubagents(now: Date) {
        for (id, s) in sessions where !s.subagents.isEmpty {
            var next = s
            guard next.expireSubagents(now: now) else { continue }
            if next.agent != "codex" {
                next.updatePromotedWorkerSounds(eligible: { liveAttentionSoundIDs(in: next, humanOnly: $0) },
                                               opening: false)
            }
            sessions[id] = next
        }
    }

    func routingRevision(for sessionID: String) -> UInt64? {
        sessionRoutingRevisions[sessionID]
    }

    private func bumpRoutingRevision(for sessionID: String) {
        routingRevision &+= 1
        sessionRoutingRevisions[sessionID] = routingRevision
    }

    /// Builds atomic `.hookDirect` terminal route evidence from one hook envelope, rejecting
    /// synthetic or PID-overridden envelopes, envelopes omitting explicit `pid_overridden == false`,
    /// missing/non-positive PIDs, missing or inconsistent microsecond start times, malformed fields,
    /// and headless shared Codex daemon hooks.
    private static func directRouteEvidence(from envelope: [String: Any], agent: String) -> TerminalRouteEvidence? {
        if let synthetic = envelope["synthetic"] {
            guard exactBool(synthetic) == false else { return nil }
        }
        guard exactBool(envelope["pid_overridden"]) == false else { return nil }
        guard let pid = exactInt32(envelope["pid"]), pid > 0,
              let sec = exactInt64(envelope["pid_started_sec"]), sec > 0,
              let usec = exactInt32(envelope["pid_started_usec"]), (0..<1_000_000).contains(usec)
        else { return nil }

        let exact = ProcessTree.KernelStartTime(tvSec: sec, tvUsec: usec)
        if let rawStarted = envelope["pid_started"] {
            guard let number = nonBoolNumber(rawStarted) else { return nil }
            let approx = number.doubleValue
            guard approx.isFinite, abs(approx - exact.secondsSince1970) <= 0.001 else { return nil }
        }

        let cleanTTY: String?
        if let rawTTY = envelope["tty"] {
            guard let text = rawTTY as? String else { return nil }
            cleanTTY = (!text.isEmpty && !text.allSatisfy { $0 == "?" }) ? text : nil
        } else {
            cleanTTY = nil
        }

        // Shared Codex app-server hooks carry the daemon's PID, no controlling terminal, and the
        // daemon's environment, so they never constitute direct session terminal routing evidence.
        if agent == CodexHistory.agent, cleanTTY == nil {
            return nil
        }

        let cleanEnv: [String: String]
        if let rawEnv = envelope["env"] {
            guard let dict = rawEnv as? [String: String] else { return nil }
            cleanEnv = dict
        } else {
            cleanEnv = [:]
        }

        return TerminalRouteEvidence(
            pid: pid,
            startedExact: exact,
            tty: cleanTTY,
            env: cleanEnv,
            provenance: .hookDirect
        )
    }

    private static func exactBool(_ raw: Any?) -> Bool? {
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        return raw as? Bool
    }

    private static func nonBoolNumber(_ raw: Any?) -> NSNumber? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func exactInt64(_ raw: Any?) -> Int64? {
        guard let number = nonBoolNumber(raw) else { return nil }
        let doubleVal = number.doubleValue
        guard doubleVal.isFinite,
              doubleVal.rounded(.towardZero) == doubleVal,
              doubleVal >= -9_007_199_254_740_992,
              doubleVal <= 9_007_199_254_740_992 else {
            let intVal = number.int64Value
            return String(intVal) == number.stringValue ? intVal : nil
        }
        let intVal = number.int64Value
        guard Double(intVal) == doubleVal else { return nil }
        return intVal
    }

    private static func exactInt32(_ raw: Any?) -> Int32? {
        guard let val = exactInt64(raw),
              val >= Int64(Int32.min),
              val <= Int64(Int32.max) else { return nil }
        return Int32(val)
    }

    /// Verifies right before a deferred external jump action that `sessionID` is still live in the
    /// store, its lifecycle/routing state still matches, and the resolved terminal process is still
    /// alive (non-zombie) with exact `KernelStartTime` identity.
    func isResolvedDestinationValid(
        for sessionID: String,
        resolvedPID: Int32?,
        resolvedStart: ProcessTree.KernelStartTime?,
        codexTerminal: CodexTerminals.Terminal?,
        expectedLifecycleGeneration: UInt64? = nil,
        expectedRoutingRevision: UInt64? = nil
    ) -> Bool {
        if let expectedLifecycleGeneration, lifecycleGeneration != expectedLifecycleGeneration {
            return false
        }
        guard let session = sessions[sessionID] else { return false }
        if let expectedRoutingRevision, sessionRoutingRevisions[sessionID] != expectedRoutingRevision {
            return false
        }

        if let terminal = codexTerminal {
            guard session.agent == CodexHistory.agent, session.origin != .vscode else { return false }
            let pid = resolvedPID ?? terminal.pid
            guard pid > 0, terminal.pid == pid else { return false }
            if let termIdentity = terminal.identity, termIdentity.pid != pid { return false }
            if let resolvedStart, let termStart = terminal.identity?.startedExact, resolvedStart != termStart {
                return false
            }
            guard let expectedStart = resolvedStart ?? terminal.identity?.startedExact else { return false }
            guard !terminal.tty.isEmpty, !terminal.tty.allSatisfy({ $0 == "?" }) else { return false }
            let identity = CodexTerminals.Identity(pid: pid, startedExact: expectedStart)
            if let pin = tuiPins[sessionID], pin != identity { return false }
            let hints = jumpHints(for: session)
            guard !hints.movedOn.contains(identity), !hints.occupied.contains(identity) else { return false }
            return exactProcessStartLookup(pid) == expectedStart
        }

        if session.agent == CodexHistory.agent,
           session.origin == .vscode,
           resolvedPID == nil,
           resolvedStart == nil {
            return !session.hasTerminal && !session.tuiBound
        }

        guard let pid = resolvedPID, pid > 0, let expectedStart = resolvedStart else { return false }
        guard !session.tuiBound,
              let evidence = session.routeEvidence,
              evidence.provenance == .hookDirect,
              evidence.pid == pid,
              evidence.startedExact == expectedStart,
              !sharesProcess(session) else { return false }
        return exactProcessStartLookup(pid) == expectedStart
    }

    func remove(_ id: String, discardAt: Date? = nil) {
        codexRolloutBatches[id] = nil
        removeInOrder(id, discardAt: discardAt)
    }

    private func removeInOrder(_ id: String, discardAt: Date? = nil) {
        if codexRolloutBatches[id]?.pending == nil { codexRolloutBatches[id] = nil }
        if sessions[id]?.agent != "claude" { removeCodexDescendants(of: id, discardAt: discardAt) }
        removeSession(id, deleteSpool: discardAt == nil)
    }

    private func removeCodexDescendants(of id: String, discardAt: Date? = nil) {
        for child in codexSubagents.remove(rootID: id, among: codexRoots.union([id])) {
            discardCodexWorker(child, at: discardAt)
        }
    }

    private func discardCodexWorker(_ child: Subagent, at time: Date? = nil) {
        codexMetadataRequests[child.id] = nil
        codexModelReads[child.id] = nil
        // The hook can already have saved its next callback before the store receives it.
        try? CodexSpool.discard(child.id, worker: true, in: codexSpool, home: codexHome,
                                at: time ?? child.lastSeenAt)
    }

    private func removeSession(_ id: String, deleteSpool: Bool = true, preserveDetachedWorker: Bool = false) {
        let existed = sessions[id] != nil
        let agent = sessions[id]?.agent
        sessions[id] = nil
        if briefActivity[id] != nil { briefActivity[id] = nil }
        if existed {
            lifecycleGeneration &+= 1
            routingRevision &+= 1
        }
        sessionRoutingRevisions[id] = nil
        claudeSubagentReads[id] = nil
        codexOwnRolloutChecks.remove(id)
        codexWorkerRollouts[id] = nil
        if !preserveDetachedWorker { codexProvisionalWorkers[id] = nil }
        restored.remove(id)
        replayedRows.remove(id)
        tuiPins[id] = nil
        tuiMisses[id] = nil
        tuiSeenAt[id] = nil
        tuiCreators[id] = nil
        tuiLone[id] = nil
        tuiEvidence[id] = nil
        pidStarts[id] = nil
        tuiSwept.remove(id)
        shellMisses[id] = nil
        branchRequests[id] = nil
        sessionContexts[id] = nil
        titleApplied[id] = nil
        modelRevision[id] = nil
        originatorRevision[id] = nil
        pendingDetails[id] = nil
        codexRequestCutoffs[id] = nil
        if deleteSpool, let f = Paths.spoolFile(id) {
            let file = agent == "codex" ? codexSpool.appendingPathComponent(f.lastPathComponent) : f
            try? FileManager.default.removeItem(at: file)
        }
        onRemove?(id)
    }
}

enum Liveness {
    static let idleExpiry: TimeInterval = 6 * 3600
    /// How long after its last event a Codex session whose TUI was never pinned stays listed.
    /// A thread no sweep can tie to a TUI by argv or start time (`codex resume --last`, the
    /// `/resume` picker) is one of these: it expires after this long waiting, and comes back with
    /// its next prompt.
    static let tuiGrace: TimeInterval = 10 * 60

    /// Claude's pid is the session's own process. Codex's pid is a host shared by many threads,
    /// so a live host cannot vouch for a thread that was only restored from the spool, nor for
    /// one the VS Code extension runs: it has no process of its own to watch, so silence is all
    /// there is to go on.
    static func isGone(_ s: AgentSession, restored: Bool, now: Date,
                       alive: (Int32) -> Bool, started: Double? = nil,
                       startOf: (Int32) -> Double? = Liveness.processStart) -> Bool {
        // A row bound to its TUI lives by the sweep, which watches that process.
        if s.tuiBound { return false }
        let idle = now.timeIntervalSince(s.updatedAt) > idleExpiry
        if s.pid <= 0 { return idle }
        if !isSameProcess(pid: s.pid, started: started, alive: alive, startOf: startOf) { return true }
        return s.agent == "codex" && idle && (restored || isExtensionHosted(s))
    }

    /// A Codex session of the VS Code extension: hooks run in the shared host, with no terminal.
    static func isExtensionHosted(_ s: AgentSession) -> Bool {
        s.agent == CodexHistory.agent && !s.hasTerminal && s.origin == .vscode
    }

    /// A Codex session whose life is its TUI: hooks ran in the shared daemon (no terminal) or a
    /// sweep bound the TUI's own terminal to it (`tuiBound`), and it is not the extension's.
    static func tracksTUI(_ s: AgentSession) -> Bool {
        s.agent == CodexHistory.agent && (!s.hasTerminal || s.tuiBound) && s.origin != .vscode
    }

    /// Sweeps in a row that must miss a pinned TUI before its session goes, like
    /// `ShellLiveness.missLimit`.
    static let tuiMissLimit = 2

    /// A Codex thread a person drives in a TUI: no terminal of its own (the shared daemon ran its
    /// hooks), a CLI origin, and not a `codex exec` run, which shares that origin.
    static func isInteractiveCLIThread(_ s: AgentSession) -> Bool {
        guard tracksTUI(s), s.origin == .cli else { return false }
        let o = s.originator?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return !(o.hasPrefix("codex_exec") || o.hasPrefix("codex-exec"))
    }

    /// Whether a TUI-tracked session is gone. `misses` is nil for a session no sweep has pinned to
    /// a TUI: it gets `tuiGrace` after its last event, or after the last sweep that guessed its TUI
    /// was there (`lastSeen`), and never while it is working or waiting on the owner (needs you,
    /// error). For a pinned session `misses` counts the sweeps in a row that did not find its
    /// process, and only that decides, whatever the phase: it is gone at `tuiMissLimit`.
    static func tuiGone(_ s: AgentSession, misses: Int?, lastSeen: Date? = nil, now: Date) -> Bool {
        if let misses { return misses >= tuiMissLimit }
        guard s.phase == .yourTurn || s.phase == .idle else { return false }
        return now.timeIntervalSince(max(s.updatedAt, lastSeen ?? .distantPast)) > tuiGrace
    }

    static func processExists(_ pid: Int32) -> Bool {
        !(kill(pid, 0) != 0 && errno == ESRCH)
    }

    /// How far apart two readings of one process's start time may be. They come from the same
    /// kernel field through a JSON double, so only rounding separates them.
    static let startTolerance: Double = 1

    /// Whether the process the hook saw is still running under this pid. Without a recorded start
    /// time (an older hook), or when the pid's start cannot be read now, existing is all there is to go on.
    static func isSameProcess(pid: Int32, started: Double?, alive: (Int32) -> Bool,
                              startOf: (Int32) -> Double?) -> Bool {
        guard alive(pid) else { return false }
        guard let started, let current = startOf(pid) else { return true }
        return abs(current - started) <= startTolerance
    }

    /// When the process with this pid started, in seconds since 1970; nil when it cannot be read.
    static func processStart(_ pid: Int32) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else {
            return nil
        }
        let start = info.kp_proc.p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }
}

enum Git {
    /// What HEAD points at.
    enum Head: Equatable {
        /// `ref: refs/heads/<name>`. The branch may not exist yet (an unborn branch).
        case branch(String)
        /// A commit: its first 7 hex digits.
        case detached(String)

        /// The branch name, nil when detached.
        var branch: String? {
            if case .branch(let name) = self { return name }
            return nil
        }

        /// The branch name, or "detached 1a2b3c4".
        var label: String {
            switch self {
            case .branch(let name): return name
            case .detached(let short): return "detached \(short)"
            }
        }
    }

    struct Checkout: Equatable {
        /// The working tree's root: the directory that holds `.git`.
        let path: String
        /// The main working tree's root, or the bare repository; `path` outside a linked worktree.
        let repository: String
        let head: Head

        var branch: String? { head.branch }
        var isLinked: Bool { path != repository }
    }

    /// `HEAD` files already parsed, by path, with the modification date each was read at. A value
    /// handed in and handed back, so it needs no lock and drops unused entries by construction.
    /// Only the file's content is cached: the `.git` pointer and `commondir` are read every time.
    struct HeadCache {
        struct Entry {
            let modified: Date
            let head: Head?
        }
        fileprivate(set) var entries: [String: Entry] = [:]
    }

    /// The repository root containing `cwd`, if any.
    static func root(for cwd: String) -> URL? {
        guard !cwd.isEmpty else { return nil }
        var url = URL(fileURLWithPath: cwd)
        for _ in 0..<24 {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url }
            if url.path == "/" { return nil }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// Uncached: History and tests.
    static func checkout(for cwd: String) -> Checkout? {
        var used = HeadCache()
        return locate(cwd, cache: HeadCache(), used: &used)
    }

    /// One answer per readable cwd. The returned cache holds only the `HEAD` files this call used.
    static func checkouts(for cwds: Set<String>, cache: HeadCache)
        -> (found: [String: Checkout], cache: HeadCache) {
        var used = HeadCache()
        var found: [String: Checkout] = [:]
        for cwd in cwds {
            if let checkout = locate(cwd, cache: cache, used: &used) { found[cwd] = checkout }
        }
        return (found, used)
    }

    static func branch(for cwd: String) -> String? { checkout(for: cwd)?.branch }

    private static func locate(_ cwd: String, cache: HeadCache, used: inout HeadCache) -> Checkout? {
        var isDirectory: ObjCBool = false
        guard cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
              isDirectory.boolValue, let root = root(for: cwd)
        else { return nil }
        let marker = root.appendingPathComponent(".git", isDirectory: false)
        guard FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            guard let head = head(in: marker, cache: cache, used: &used) else { return nil }
            return Checkout(path: root.path, repository: root.path, head: head)
        }
        guard let link = firstLine(of: marker), link.hasPrefix("gitdir:") else { return nil }
        let pointer = link.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !pointer.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: pointer, isDirectory: true, relativeTo: root).standardizedFileURL
        let common = firstLine(of: directory.appendingPathComponent("commondir")).flatMap { path -> URL? in
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true, relativeTo: directory).standardizedFileURL
        }
        let repository = common.map { $0.lastPathComponent == ".git" ? $0.deletingLastPathComponent() : $0 } ?? root
        guard looksLikeRepository(repository) else { return nil }
        guard let head = head(in: directory, cache: cache, used: &used) else { return nil }
        return Checkout(path: root.path, repository: repository.path, head: head)
    }

    /// A `.git` file and its `commondir` are whatever the directory's owner wrote, and the result
    /// becomes gh's working directory. Only a working tree (it has `.git`) or a bare repository
    /// (`HEAD`, `objects` and `refs`) qualifies.
    private static func looksLikeRepository(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent(".git").path) { return true }
        var isDirectory: ObjCBool = false
        func isDir(_ name: String) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent(name).path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        return fm.fileExists(atPath: url.appendingPathComponent("HEAD").path) && isDir("objects") && isDir("refs")
    }

    /// The files read here are all tiny; a first line past this many bytes is not a git file.
    private static let lineLimit = 4096
    private static let branchLimit = 255

    private static func firstLine(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: lineLimit) else { return nil }
        let line = data.prefix { $0 != UInt8(ascii: "\n") }
        return String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `directory`'s `HEAD` through the cache. A permission change leaves the modification date
    /// alone, so a file that is not readable now is never answered from the cache, and never put in it.
    private static func head(in directory: URL, cache: HeadCache, used: inout HeadCache) -> Head? {
        let file = directory.appendingPathComponent("HEAD")
        guard access(file.path, R_OK) == 0 else { return nil }
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        else { return nil }
        if let entry = used.entries[file.path] ?? cache.entries[file.path], entry.modified == modified {
            used.entries[file.path] = entry
            return entry.head
        }
        guard let line = firstLine(of: file) else { return nil }
        let head = parse(head: line)
        used.entries[file.path] = HeadCache.Entry(modified: modified, head: head)
        return head
    }

    private static func parse(head line: String) -> Head? {
        let prefix = "ref: refs/heads/"
        if line.hasPrefix(prefix) {
            let name = String(line.dropFirst(prefix.count))
            let clean = !name.isEmpty && name.count <= branchLimit
                && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            return clean ? .branch(name) : nil
        }
        guard line.count == 40 || line.count == 64, line.allSatisfy(\.isHexDigit), line.allSatisfy(\.isASCII)
        else { return nil }
        return .detached(String(line.prefix(7)))
    }
}

private extension AgentSession {
    /// A worker permission nobody may need to answer goes behind everything that needs the person.
    func urgency(localWaiting: Set<String>) -> Int {
        if RowText.isUnconfirmedWorkerPermission(self, localWaiting: localWaiting) { return 2 }
        return switch phaseForDisplay {
        case .attention: 0
        case .error: localWaiting.contains(id) ? 0 : 1
        case .yourTurn: 3
        case .working: 4
        case .idle: 5
        }
    }
}
