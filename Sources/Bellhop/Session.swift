import BellhopSupport
import Foundation
import os

/// Where a session is, from the human's point of view.
enum Phase: String, CaseIterable {
    case attention  // blocked on you: a question, a permission, a plan to approve
    case error      // the turn failed
    case yourTurn   // finished; waiting for your next prompt
    case working
    case idle       // started, nothing asked yet

    var rank: Int {
        switch self {
        case .attention: 0
        case .error: 1
        case .yourTurn: 2
        case .working: 3
        case .idle: 4
        }
    }

    var isLive: Bool { self == .working || self == .attention }
}

enum AttentionKind { case question, permission, plan, input }

struct Attention: ToolAttentionContent {
    var kind: AttentionKind
    var title: String
    var detail: String?
    var options: [String] = []
    /// Smart summaries only: every question of the ask joined (or the elicitation message), cut to 1,200
    /// characters, and how many questions there were. In memory only; never shown or sent as it is.
    var fullText: String?
    var questionCount = 1
    var questionWording: [QuestionIndex.Wording]?
    var detailsUnavailableAfterRestart = false
    var isPermission: Bool { kind == .permission }
    var hasDetail: Bool { detail?.isEmpty == false || !options.isEmpty }
}

struct OpenQuestions: Equatable {
    let count: Int
    let since: Date
    let previewPossiblyStale: Bool
    let possiblyStaleCount: Int
    fileprivate let firstDetail: String?

    var otherPossiblyStaleCount: Int { possiblyStaleCount - (previewPossiblyStale ? 1 : 0) }

    var preview: String {
        guard let firstDetail else { return "Question for you" }
        return String(firstDetail.prefix(160)).trimmingCharacters(in: .whitespaces)
    }
}

struct ToolActivity: Equatable {
    var name: String
    var summary: String
    var backgroundShellID: String?
}

/// A subagent the session is running, from `SubagentStart` or a `Stop` task snapshot.
struct Subagent: Identifiable, Equatable {
    let id: String            // agent_id, or the task id when it came from a Stop snapshot
    var type: String          // agent_type
    var description: String?  // from the launching Agent/Task call or the snapshot
    var tool: ToolActivity?   // last tool it ran, when hooks attribute it
    var startedAt: Date = .distantPast  // event time; a snapshot keeps an earlier time when ids match
    /// The last event attributed to it (start, one of its tools, a snapshot listing it); drives expiry.
    var lastSeenAt: Date = .distantPast
    /// Seen through its own hooks (`SubagentStart`, or an event carrying its `agent_id`). Only
    /// these hold the session at working and count as running; a task known only from a `Stop`
    /// snapshot is shown as a child line, because its task id is not known to equal the agent id.
    var holds = true
    /// Launched in the background, or listed by a `Stop` snapshot (which lists only those).
    /// A foreground subagent ends with the main thread's call, so an interrupt drops it.
    var background = false
    /// A Codex worker thread, known only by its transcript path (see `codexWorkerThread`).
    var isCodexThread = false
    var codexThreadTurn: String?
    /// `startedAt` is its `SubagentStart`. Otherwise it is only when Bellhop first heard of it (a tool
    /// event, a snapshot, a restart), which can be later than the agent really started.
    var startSeen = false
    /// The whole text of its last foreground Bash call (its `PreToolUse` or `PostToolUse`). Under the
    /// session that command looks like any background shell, so it is never taken for one.
    var foregroundScript: String?

    var parentID: String? = nil
    var taskName: String? = nil
    var nickname: String? = nil
    var displayIDSuffix: String? = nil
    /// The model id and effort the subagent runs on, from its own metadata (see `ClaudeSubagentMeta`
    /// and `CodexSubagents`); nil until known, and never guessed from another source.
    var model: String? = nil
    var effort: String? = nil

    var modelLabel: String? { ModelNames.display(model) }

    var displayLabel: String {
        if let label = taskName ?? nickname ?? Self.meaningful(type) { return String(label.prefix(80)) }
        return "Subagent \(displayIDSuffix ?? String(id.suffix(6)))"
    }

    static func meaningful(_ value: String?) -> String? {
        guard let value else { return nil }
        let label = AgentSession.clean(value)
        guard !["", "default", "subagent"].contains(label.lowercased()) else { return nil }
        return label
    }

    /// `startedAt` and `lastSeenAt` are timing, not identity: they stay out of equality.
    static func == (a: Subagent, b: Subagent) -> Bool {
        a.id == b.id && a.type == b.type && a.description == b.description && a.tool == b.tool &&
            a.parentID == b.parentID && a.taskName == b.taskName && a.nickname == b.nickname &&
            a.displayIDSuffix == b.displayIDSuffix && a.holds == b.holds && a.model == b.model && a.effort == b.effort
    }
}

struct SubagentNode: Identifiable {
    var id: String { agent.id }
    let agent: Subagent
    let children: [SubagentNode]
}

/// A background shell, listed while it runs. Finished shells are only observable as absence.
struct BackgroundShell: Identifiable, Equatable {
    let id: String            // tool_use_id, the task id from a snapshot, or `pid:<n>` when found running
    var command: String       // first line, for the screen
    /// The whole command as the hook, the snapshot or the process gave it; empty when unknown. Two
    /// scripts can share a first line (`set -e`, `cd /repo`), so shells are told apart by this.
    var script = ""
    var startedAt: Date = .distantPast  // event time; a snapshot keeps an earlier time when ids match
    /// The subagent that launched it, nil for the main thread or when unknown. A subagent can end its
    /// turn while its own shell runs ("waiting on its own background work").
    var agentID: String?
    /// Found in the session's process tree rather than announced as background by a hook or a task
    /// list (a missed event, a restart). It may be a subagent's foreground command, so it never starts
    /// the resume grace, and that subagent's stop drops it if it was its last foreground Bash call.
    var discovered = false
    /// Holds a yielded session at working. A subagent's shell does from the start, until
    /// `shellHoldLimit` after `startedAt`. A main-thread shell does only once its turn has ended
    /// (`AgentSession.holdMainShells`), until `heldUntil`: Claude Code wakes the model when it exits.
    /// Past either limit a hung command or a dev server is only listed, so it cannot keep a row
    /// busy for good; the line itself stays while it runs.
    var holds = true
    /// When the process check found a held shell gone while its subagent was stopped. The subagent is
    /// told and usually resumes within seconds, so the row stays working for `resumeGrace`, until
    /// that subagent's next hook, rather than going green and back. Not listed any more.
    var endedAt: Date?
    /// When a main-thread shell stops holding: `AgentSession.mainShellHold` after the Stop that ended
    /// the turn it was started in. Nil for a subagent's shell and for one not yet held.
    var heldUntil: Date?
    /// A main-thread shell that never holds: found in the process table, listed by a Stop that no hook
    /// announced, or carried into a later turn. Its turn was not the one that just ended.
    var retired = false

    /// Started by the main thread's own hook and not yet retired: the kind a Stop turns into a hold.
    var mainThreadOwned: Bool { agentID == nil && !discovered && !retired && !command.isEmpty }

    /// Kept when a main-thread `Stop` does not list it: launched by a subagent, or found running.
    /// The process check (`ShellLiveness`) still drops it once it ends.
    var outlivesStop: Bool { (agentID != nil || discovered) && !command.isEmpty }

    /// What identifies the command: the whole script when known, else the first line.
    var matchText: String { ShellLiveness.trimmed(script.isEmpty ? command : script) }

    /// `startedAt` is display timing, not identity: it stays out of equality.
    static func == (a: BackgroundShell, b: BackgroundShell) -> Bool {
        a.id == b.id && a.command == b.command
    }
}

/// The `Agent`/`Task` call that will become the next `SubagentStart`.
struct PendingSubagent: Equatable {
    var type: String
    var description: String?
    var background = false
}


enum RouteProvenance: String, Equatable, Hashable, Sendable {
    /// Direct hook envelope carrying positive PID, exact microsecond kernel start time,
    /// complete route environment snapshot, and neither synthetic nor PID-overridden flags.
    case hookDirect
    /// Bound by a process-table sweep matching a Codex TUI.
    case tuiSweep
}

/// Atomic terminal routing snapshot bound to one verified process lifetime.
struct TerminalRouteEvidence: Equatable, Sendable {
    let pid: Int32
    let startedExact: ProcessTree.KernelStartTime
    let tty: String?
    let env: [String: String]
    let provenance: RouteProvenance
}

struct AgentSession: Identifiable, Equatable {
    enum OvertakenEvent {
        case ignored, orderingOnly, applied
    }

    struct SuspendedAttention {
        fileprivate var shadow: AgentSession
        fileprivate let liveWaitAtEnd: AttentionSound.Episode?

        var continuesLiveWait: Bool {
            guard let liveWaitAtEnd else { return false }
            return shadow.attentionEpisode.value === liveWaitAtEnd
        }

        fileprivate mutating func updateSoundWaits(opening: Bool) {
            if shadow.agent == "claude" {
                shadow.updatePromotedWorkerSounds(eligible: { _ in shadow.liveHumanAttentionSoundIDs },
                                                  opening: opening)
            }
            // A replay-only wait still holds the row in attention, but cannot carry a live chime.
            if continuesLiveWait, shadow.liveHumanAttentionSoundIDs.isEmpty {
                shadow.attentionEpisode.value = AttentionSound.Episode()
            }
        }

        mutating func suppressSound(forAnswered request: PendingAttention<Attention>) {
            // A local answer is no hook receipt. A late start can still recover the prompt.
            guard shadow.toolRequests.suppressPermissionSound(matching: request) else { return }
            updateSoundWaits(opening: false)
        }

        mutating func reconcileSound(with replacement: AgentSession) {
            if shadow.toolRequests.suppressSounds(where: { request in
                replacement.attentionWasCleared(request) || replacement.notificationSoundWasCleared(request)
            }) {
                updateSoundWaits(opening: false)
            }
        }

        func containsAttentionSound(_ sound: AttentionSound, in episode: AttentionSound.Episode,
                                    restrictedTo allowed: Set<UUID>?, given replacement: AgentSession?) -> Bool {
            guard shadow.attentionEpisode.value === episode else { return false }
            return shadow.pendingAttention.contains { request in
                let matching = allowed?.contains(request.briefIdentity)
                    ?? (request.briefIdentity == sound.requestID || request.openedLive)
                guard !request.soundSuppressed, matching else {
                    return false
                }
                guard let replacement else { return true }
                return replacement.canRecoverAttention(request)
                    && !replacement.notificationSoundWasCleared(request)
            }
        }

        mutating func observe(_ name: String, _ event: [String: Any], at ts: Date, openedLive: Bool,
                              openingAttention: Bool) {
            if ts < shadow.updatedAt {
                let applied = shadow.applyOvertakenAttention(name, event, at: ts, openedLive: openedLive)
                updateSoundWaits(opening: openingAttention && applied == .applied)
            } else {
                shadow.apply(name, event, at: ts, openedLive: openedLive)
                updateSoundWaits(opening: openingAttention)
            }
        }
    }

    let id: String
    var agent = "claude"
    var markedForFollowUp = false
    var cwd = ""
    var title: String?
    /// A title looked up outside the hook stream (transcript ai-title, Codex thread name).
    var foundTitle: String?
    /// The title Codex generated for the thread. It ranks below every other title: it can be the thread's
    /// first message, and no alert carries it.
    var generatedTitle: String?
    var firstPrompt: String?
    /// The model id, from a hook payload or looked up (transcript tail, Codex database).
    var model: String?
    /// A Codex rollout's raw `originator`; nil until its first line has been read.
    var originator: String?
    /// The directory a Codex TUI was launched in, from its rollout's `session_meta`; nil until read.
    /// `cwd` follows the agent into other directories, the TUI's own never moves.
    var launchCwd: String?
    /// Set on a deferred jump's snapshot if the metadata still hasn't arrived at dispatch.
    var jumpMetadataPending = false
    var pid: Int32 = 0
    var tty: String?
    /// `pid` and `tty` are the Codex TUI's own, bound by a sweep of the process table rather than
    /// reported by a hook. The session is still tracked as a TUI session (see `Liveness.tracksTUI`),
    /// and a hook from the shared daemon does not overwrite them.
    var tuiBound = false
    var env: [String: String] = [:]
    var routeEvidence: TerminalRouteEvidence?
    /// Outstanding requests take priority, then the main thread and running subagents.
    var phase: Phase = .idle {
        didSet {
            if phase != oldValue { attentionEpisode.value = phase == .attention ? AttentionSound.Episode() : nil }
        }
    }
    // Audio dispatch uses this token. It does not affect equality of session snapshots.
    private struct AttentionEpisode: Equatable {
        var value: AttentionSound.Episode?
        static func == (lhs: Self, rhs: Self) -> Bool { true }
    }
    private var attentionEpisode = AttentionEpisode()
    /// What the main thread's own events say, before subagents are taken into account.
    private(set) var basePhase: Phase = .idle
    /// Foreground `Agent`/`Task` calls the main thread has started and not yet seen finish.
    var awaitedAgentCalls: Set<String> = []
    private var toolRequests = ToolAttentionRequests<Attention>()
    private var pendingAttention: [PendingAttention<Attention>] {
        get { toolRequests.pending }
        set { toolRequests.pending = newValue }
    }
    /// The Codex worker model owns this request; root hook events only change their own requests.
    private var codexSubagentRequest: CodexSubagents.Request?
    /// The latest attention request from each worker. The question index tracks every open ask separately.
    private var codexSubagentRequests: [CodexSubagents.Request] = []
    private var codexWorkerQuestions: [QuestionIndex.Request] = []
    var questionReceiptOrders: [UUID: UInt64] = [:]
    struct BriefRequest: Equatable {
        let id: UUID
        let at: Date
    }

    var briefRequests: [BriefRequest] {
        let local = possiblyStaleDetachedApproval ? [] : pendingAttention
        return local.map { BriefRequest(id: $0.briefIdentity, at: $0.at) } +
            codexSubagentRequests.filter { !$0.possiblyStale }.map { BriefRequest(id: $0.briefIdentity, at: $0.time) }
    }

    var trackedBriefRequests: [BriefRequest] {
        let requests = briefRequests
        let recordedIDs = Set(requests.map(\.id))
        return requests + questionRequests.filter { !recordedIDs.contains($0.id) }.map {
            BriefRequest(id: $0.id, at: $0.at)
        }
    }
    private var codexWaitingSubagentIDs: Set<String> = []
    private(set) var possiblyStaleWorkerIDs: Set<String> = []
    var possiblyStaleDetachedApproval = false
    /// Codex worker threads that have sent a tool event or SessionStart in this session.
    private var seenWorkerThreads: Set<String> = []
    /// Rollouts named for another UUID whose header showed this session's own main thread (a resume or fork).
    private var codexMainThreads: Set<String> = []

    var attention: Attention? {
        get { pendingAttention.last?.attention ?? codexSubagentRequest?.attention }
        set {
            pendingAttention = newValue.map { [PendingAttention(agentID: nil, attention: $0)] } ?? []
        }
    }
    struct AttentionSound {
        final class WorkerWait: Sendable {
            private struct State: Sendable {
                var carried: Set<UUID>
                var eligible: Set<UUID>
            }

            private let state: OSAllocatedUnfairLock<State>
            let humanOnly: Bool
            let workerPermissionOnly: Bool
            private let requiresSurvivor: Bool

            init(carried: Set<UUID>, eligible: Set<UUID>, humanOnly: Bool = false,
                 workerPermissionOnly: Bool = false, requiresSurvivor: Bool = true) {
                state = OSAllocatedUnfairLock(initialState: State(carried: carried, eligible: eligible))
                self.humanOnly = humanOnly
                self.workerPermissionOnly = workerPermissionOnly
                self.requiresSurvivor = requiresSurvivor
            }

            var requests: Set<UUID> { state.withLock { $0.carried } }

            func update(eligible: Set<UUID>, opening: Bool, remapping: [UUID: UUID] = [:]) -> Bool {
                state.withLock {
                    for (old, rebuilt) in remapping {
                        if $0.carried.remove(old) != nil { $0.carried.insert(rebuilt) }
                        if $0.eligible.remove(old) != nil { $0.eligible.insert(rebuilt) }
                    }
                    let wasCarrying = !$0.carried.isEmpty
                    $0.carried.formIntersection(eligible)
                    if opening, !$0.carried.isEmpty || !requiresSurvivor && wasCarrying {
                        $0.carried.formUnion(eligible.subtracting($0.eligible))
                    }
                    $0.eligible = eligible
                    return !$0.carried.isEmpty
                }
            }
        }

        final class Episode: Sendable {
            typealias Host = (id: String, episode: Episode, wait: WorkerWait?)

            private struct WeakWait: Sendable {
                weak var value: WorkerWait?
            }

            private struct State: Sendable {
                var host: Host?
                var promotedWaits: [WeakWait] = []
            }

            private let state = OSAllocatedUnfairLock(initialState: State())
            var host: Host? { state.withLock { $0.host } }

            func forward(to host: Host) -> [WorkerWait]? {
                state.withLock {
                    guard $0.host == nil else { return nil }
                    $0.host = host
                    let waits = $0.promotedWaits.compactMap(\.value)
                    $0.promotedWaits.removeAll()
                    return waits
                }
            }

            func track(_ waits: [WorkerWait]) {
                guard !waits.isEmpty else { return }
                state.withLock {
                    $0.promotedWaits.removeAll { $0.value == nil }
                    $0.promotedWaits.append(contentsOf: waits.map { WeakWait(value: $0) })
                }
            }

            func updateWorkerWaits(eligible: (Bool) -> Set<UUID>, opening: Bool,
                                   workerPermissions: () -> Set<UUID> = { [] },
                                   remapping: () -> [UUID: UUID] = { [:] }) {
                // The store supplies synchronous lookups on its actor.
                state.withLockUnchecked {
                    $0.promotedWaits.removeAll { $0.value == nil }
                    guard !$0.promotedWaits.isEmpty else { return }
                    let live = $0.promotedWaits.contains { $0.value?.humanOnly == false } ? eligible(false) : []
                    let human = $0.promotedWaits.contains { $0.value?.humanOnly == true } ? eligible(true) : []
                    let permissions = $0.promotedWaits.contains { $0.value?.workerPermissionOnly == true }
                        ? workerPermissions() : []
                    let ids = remapping()
                    $0.promotedWaits.removeAll {
                        guard let wait = $0.value else { return true }
                        let eligible = wait.workerPermissionOnly ? permissions : (wait.humanOnly ? human : live)
                        return !wait.update(eligible: eligible, opening: opening, remapping: ids)
                    }
                }
            }
        }

        let episode: Episode
        let requestID: UUID
        let wait: WorkerWait?
        let hostedWorker: String?

        init(episode: Episode, requestID: UUID, wait: WorkerWait? = nil, hostedWorker: String? = nil) {
            self.episode = episode
            self.requestID = requestID
            self.wait = wait
            self.hostedWorker = hostedWorker
        }
    }

    func receiveAttentionSound(from source: AttentionSound.Episode, requests: Set<UUID>?,
                               remapping: [UUID: UUID] = [:], eligible: (Bool) -> Set<UUID>) {
        guard let episode = attentionEpisode.value, source !== episode else { return }
        let live = eligible(false)
        let wait = requests.map { AttentionSound.WorkerWait(carried: $0, eligible: live) }
        guard let inherited = source.forward(to: (id, episode, wait)) else { return }
        // Inherited waits keep their own restrictions and adopt the new host's eligibility baseline.
        let human = inherited.contains(where: \.humanOnly) ? eligible(true) : []
        var tracked = inherited.filter {
            !$0.workerPermissionOnly &&
                $0.update(eligible: $0.humanOnly ? human : live, opening: false, remapping: remapping)
        }
        if let wait { tracked.append(wait) }
        episode.track(tracked)
    }

    func updatePromotedWorkerSounds(eligible: (Bool) -> Set<UUID>, opening: Bool,
                                    workerPermissions: () -> Set<UUID> = { [] }) {
        attentionEpisode.value?.updateWorkerWaits(eligible: eligible, opening: opening,
                                                  workerPermissions: workerPermissions)
    }

    var attentionSound: AttentionSound? {
        guard let episode = attentionEpisode.value else { return nil }
        if let request = pendingAttention.last(where: { !$0.soundSuppressed }) {
            return AttentionSound(episode: episode, requestID: request.briefIdentity)
        }
        return codexSubagentRequest.map {
            AttentionSound(episode: episode, requestID: $0.briefIdentity)
        }
    }

    func liveHumanAttentionSound(eligible: Set<UUID>) -> AttentionSound? {
        // An older plan from a worker can still be open behind that worker's latest permission.
        let latest = trackedBriefRequests.filter { eligible.contains($0.id) }.max { $0.at < $1.at }?.id
        guard let episode = attentionEpisode.value, let id = latest ?? eligible.first else { return nil }
        let wait = AttentionSound.WorkerWait(carried: eligible, eligible: eligible, humanOnly: true,
                                             requiresSurvivor: false)
        episode.track([wait])
        return AttentionSound(episode: episode, requestID: id, wait: wait)
    }

    var attentionSoundClaims: [UUID: UUID] {
        pendingAttention.reduce(into: [:]) { $0[$1.briefIdentity] = $1.soundClaim }
    }

    mutating func queueAttentionSound(_ id: UUID, claim: UUID) -> Bool {
        guard let index = pendingAttention.firstIndex(where: { $0.briefIdentity == id && $0.soundClaim == nil }) else {
            return false
        }
        pendingAttention[index].soundClaim = claim
        return true
    }

    func hasPendingAttentionSound(_ id: UUID?, allowLive: Bool,
                                  since start: Date = .distantPast, after end: Date? = nil) -> Bool {
        pendingAttention.contains { request in
            !request.soundSuppressed && (request.briefIdentity == id || (allowLive && request.openedLive))
                && request.at >= start && (end.map { request.at > $0 } ?? true)
        }
    }

    func liveAttentionSoundIDs(since start: Date, after end: Date, humanOnly: Bool = false) -> Set<UUID> {
        Set(pendingAttention.lazy.filter {
            $0.openedLive && !$0.soundSuppressed && $0.at >= start && $0.at > end
                && (!humanOnly || !$0.attention.isPermission)
        }.map(\.briefIdentity))
    }

    var liveHumanAttentionSoundIDs: Set<UUID> {
        Set(pendingAttention.lazy.filter {
            $0.openedLive && !$0.soundSuppressed && !(isCodexSession && $0.agentID != nil && $0.attention.isPermission)
        }.map(\.briefIdentity))
    }

    /// The subagent that raised `attention`, nil when the main thread did.
    var attentionFrom: String? {
        if let pending = pendingAttention.last { return pending.agentID }
        return codexSubagentRequest?.id
    }
    var waitingSubagentIDs: Set<String> {
        codexWaitingSubagentIDs.union(pendingAttention.compactMap(\.agentID))
    }
    var possiblyStaleApproval: Bool {
        if !pendingAttention.isEmpty { return possiblyStaleDetachedApproval }
        return codexSubagentRequest?.possiblyStale == true
    }

    func matchesPermissionRequest(tool: String, digest: String?, cwd: String, agentID: String?) -> Bool {
        // Multiple pending permissions can share the same tool, input, and folder.
        guard let pending = pendingAttention.last, pending.attention.kind == .permission,
              !pendingAttention.dropLast().contains(where: { $0.attention.kind == .permission }),
              let digest, let request = pending.tool, request.isRequest,
              let permissionCwd = pending.permissionCwd, !permissionCwd.isEmpty,
              permissionCwd.utf8.elementsEqual(cwd.utf8)
        else { return false }
        let sameAgent = switch (agentID, pending.agentID) {
        case (nil, nil): true
        case (let id?, let origin?): id.utf8.elementsEqual(origin.utf8)
        default: false
        }
        return sameAgent && request.inputDigest == digest && request.name.utf8.elementsEqual(tool.utf8)
    }

    /// Other attention can be live underneath the permission preview.
    var hasOnlyPermissionAttention: Bool {
        pendingAttention.count == 1 && pendingAttention.first?.attention.kind == .permission
            && codexSubagentRequests.isEmpty
    }

    /// The only requests are ambiguous worker permissions, including possibly stale ones. A worker's open
    /// question or plan is on its request, which then is not only a permission.
    var hasOnlyCodexWorkerPermissions: Bool {
        isCodexSession && phase == .attention && basePhase != .error && pendingAttention.isEmpty
            && !codexSubagentRequests.isEmpty && codexSubagentRequests.allSatisfy(\.isOnlyPermission)
    }

    /// Workers whose own open requests are all ambiguous permissions, whatever else the session is waiting on.
    var permissionOnlyCodexWorkerIDs: Set<String> {
        guard isCodexSession else { return [] }
        return Set(codexSubagentRequests.filter(\.isOnlyPermission).map(\.id))
            .subtracting(codexWorkerQuestions.compactMap(\.workerID))
            .subtracting(pendingAttention.compactMap(\.agentID))
    }

    /// The newest worker request is still tracked above. The Mac gives known prompts precedence over ambiguous permissions.
    var attentionForDisplay: (attention: Attention?, from: String?) {
        guard isCodexSession, pendingAttention.isEmpty, codexSubagentRequest?.attention.isPermission == true else {
            return (attention, attentionFrom)
        }
        let prompts = codexSubagentRequests.compactMap { request -> (CodexSubagents.Prompt, String)? in
            let prompt = request.attention.isPermission ? request.nonPermissionPrompt
                : .init(attention: request.attention, time: request.time)
            return prompt.map { ($0, request.id) }
        }
        if let (prompt, workerID) = prompts.max(by: { ($0.0.time, $0.1) < ($1.0.time, $1.1) }) {
            return (prompt.attention, workerID)
        }
        if let question = codexWorkerQuestions.min(by: { $0.at < $1.at }) {
            return (.init(kind: .question, title: "Question", detail: question.wording?.first?.text), question.workerID)
        }
        return basePhase == .error ? (nil, nil) : (attention, attentionFrom)
    }

    var phaseForDisplay: Phase {
        if phase == .attention, basePhase == .error, codexSubagentRequest?.attention.isPermission == true,
           attentionForDisplay.attention == nil { return .error }
        return phase
    }

    /// The main turn failed and all that is still open is worker permissions, so the failure is shown.
    var isFailedBehindWorkerPermission: Bool { phase == .attention && phaseForDisplay == .error }

    /// The newest of those permissions was asked after that failure.
    var hasRequestSinceFailure: Bool {
        guard isFailedBehindWorkerPermission, let failedAt, let request = codexSubagentRequest else { return false }
        return request.time > failedAt
    }

    var possiblyStaleApprovalForDisplay: Bool {
        guard possiblyStaleApproval else { return false }
        let shown = attentionForDisplay
        return shown.attention == attention && shown.from == attentionFrom
    }

    var openQuestions: OpenQuestions? {
        let index = QuestionIndex(sessions: [self])
        guard let first = index.entries.first else { return nil }
        let possiblyStaleCount = index.entries.lazy.filter(\.possiblyStale).reduce(0) { $0 + $1.count }
        return OpenQuestions(count: index.count, since: first.at, previewPossiblyStale: first.possiblyStale,
                             possiblyStaleCount: possiblyStaleCount, firstDetail: first.text)
    }

    var questionRequests: [QuestionIndex.Request] {
        let workerRequests = Set(codexWorkerQuestions.map(\.id))
        return localQuestionRequests().filter { !workerRequests.contains($0.id) } + codexWorkerQuestions
    }

    func questionAttention(for requestID: UUID) -> Attention? {
        let attention = pendingAttention.first { $0.briefIdentity == requestID }?.attention
            ?? codexSubagentRequests.first { $0.briefIdentity == requestID }?.attention
        return attention?.kind == .question ? attention : nil
    }

    func localQuestionRequests(workerID: String? = nil) -> [QuestionIndex.Request] {
        pendingAttention.compactMap { request in
            guard request.attention.kind == .question, request.at != .distantPast,
                  request.at.timeIntervalSince1970.isFinite else { return nil }
            return QuestionIndex.Request(id: request.briefIdentity, workerID: workerID ?? request.agentID,
                                         at: request.at, wording: request.attention.questionWording,
                                         count: request.attention.questionCount)
        }
    }

    var tool: ToolActivity?
    var subagents: [Subagent] = []
    var shells: [BackgroundShell] = []
    var pendingSubagents: [PendingSubagent] = []
    var lastPrompt: String?
    /// How many prompts the user typed on the main thread. A prompt that only carries a relayed message, a
    /// worker's prompt and any prompt of a classifier-run session count for none. In memory only.
    private(set) var userPromptSerial = 0
    /// When the newest of those prompts was sent.
    private(set) var lastPromptAt: Date?
    /// The newest main-thread prompt, whoever wrote it, looked like it held a secret. It is judged on the whole
    /// prompt, relayed text included, before `clean` cuts it. A classifier-run session never sets it.
    private(set) var lastPromptHadSecret = false
    /// When that prompt was sent.
    private var promptJudgedAt: Date?
    /// Started by Bellhop's own classifier command, so it has no prompt of the user's. Set by the store.
    var classifierRun = false
    var lastMessage: String?
    /// A title a model wrote for `smart titles`; set by the store, never by a hook.
    var smartTitle: String?
    /// The end of the last assistant message, for the turn summary. In memory only.
    private(set) var lastMessageTail: LastMessageTail?
    private var summaryEntry: AttentionSummary?
    private var turnSummaryEntry: TurnSummary?
    var branch: String?
    var checkout: Git.Checkout?
    /// The branch the transcript or Codex's database recorded; shown only when the checkout cannot be read.
    var recordedBranch: String?
    /// The open pull request for `checkout`'s branch, derived by the store.
    var pullRequest: PullRequest?
    /// Links of the pull requests this session opened, newest first. In memory only.
    private(set) var openedLinks: [OpenedPullRequestLink] = []
    /// Those of `openedLinks` to show besides `pullRequest`, derived by the store.
    var openedPullRequests: [PullRequest] = []
    /// The branch's own first, then those opened, newest first.
    var listedPullRequests: [PullRequest] { (pullRequest.map { [$0] } ?? []) + openedPullRequests }
    var pullRequestSummary: PullRequestSummary? { PullRequestSummary(listedPullRequests) }

    mutating func noteOpened(_ link: OpenedPullRequestLink) {
        var link = link
        if let index = openedLinks.firstIndex(where: { $0.key == link.key }) {
            let known = openedLinks[index]
            link = known.joined(with: link)
            guard known.observed < link.observed else {
                openedLinks[index] = link
                return
            }
            openedLinks.remove(at: index)
        }
        openedLinks.insert(link, at: openedLinks.firstIndex { $0.observed <= link.observed } ?? openedLinks.endIndex)
        if openedLinks.count > OpenedPullRequestLink.limit { openedLinks.removeLast() }
    }

    /// Sets `openedPullRequests` to what `shown` gives for the links, newest first. `shown` may change
    /// what a link holds against its pull request.
    mutating func deriveOpenedPullRequests(_ shown: (inout OpenedPullRequestLink) -> PullRequest?) {
        openedPullRequests = openedLinks.indices.compactMap { shown(&openedLinks[$0]) }
    }
    var startedAt: Date
    private(set) var lastSessionStartAt = Date.distantPast
    var updatedAt: Date
    var phaseSince: Date
    private var workerReviewEscalatedAt: Date?
    private(set) var failedAt: Date?
    /// The failure replayed from before the spool was first read, and the one last announced.
    private var replayedFailedAt: Date?
    private(set) var announcedFailedAt: Date?
    private var failureAlertSince: Date?
    /// While the failure is taken for a repeat, when the one it repeats happened.
    private var repeatedFailureAt: Date?
    /// A main-thread turn began after the newest failure, as a prompt that arrived late says. A prompt on time
    /// needs no record: it takes the row out of Failed.
    private var turnFollowsFailure = false

    var hasReplayedFailure: Bool { failedAt != nil && failedAt == replayedFailedAt }
    var hasKnownFailure: Bool { hasReplayedFailure || failedAt != nil && failedAt == announcedFailedAt }
    var showsUnheardFailure: Bool { phaseForDisplay == .error && !hasKnownFailure }

    /// A known failure keeps the time it was told, whatever was asked and answered over it since.
    var peekAlertSince: Date {
        guard phaseForDisplay == .error, hasKnownFailure, let failedAt else { return newestAlertSince }
        return announcedFailedAt == failedAt ? failureAlertSince ?? failedAt : failedAt
    }

    /// The failure is being told, by the newest alert over it.
    mutating func noteFailureAnnounced() {
        (announcedFailedAt, failureAlertSince) = (failedAt, newestAlertSince)
    }

    /// The failure was there before the spool was first read, which makes it known whatever it repeats.
    mutating func noteFailureReplayed() {
        (replayedFailedAt, repeatedFailureAt) = (failedAt, nil)
    }

    /// A prompt that arrived after newer events still began a turn, at `ts`. After the newest failure, it makes the
    /// next one news. Between that failure and the one it was taken to repeat, it shows that they ended two turns
    /// and that nobody has heard the newer. Otherwise it says nothing. Codex's hooks report no failed turn, so its
    /// prompts have none to tell apart.
    private mutating func noteLateTurn(at ts: Date) {
        guard !isCodexSession, let failedAt, ts > repeatedFailureAt ?? failedAt else { return }
        if ts > failedAt {
            turnFollowsFailure = true
        } else {
            (repeatedFailureAt, announcedFailedAt) = (nil, nil)
            phaseSince = max(phaseSince, failedAt)  // a request made since keeps its own wait
        }
    }

    /// The phase a change from `previous` is reported as coming from. A row that stays in Failed can come to have a
    /// failure to announce: one nobody has heard, which was taken for heard before or which the live event behind
    /// the change reports, `liveFailure` being when that `StopFailure` happened. A phase that has not changed
    /// reports nothing, so such a failure is reported as coming from work: no alert for a failure reads what came
    /// before it. A failure read from the spool alerts nobody, so where its live copy follows, that copy is its
    /// first alert, though the row already shows it.
    func reportedPhase(replacing previous: AgentSession, liveFailure: Date?) -> Phase {
        previous.phase == .error && phase == .error && !hasKnownFailure
            && (previous.hasKnownFailure || failedAt == liveFailure) ? .working : previous.phase
    }

    private var newestAlertSince: Date {
        guard phase == .attention, !hasOnlyCodexWorkerPermissions, !possiblyStaleApprovalForDisplay,
              let workerReviewEscalatedAt else { return phaseSince }
        return max(phaseSince, workerReviewEscalatedAt)
    }

    /// A new human-facing Mac alert can replace a pending review, or a failure shown over worker
    /// permissions, and the last prompt going, however it goes, can uncover that failure, all without
    /// changing the hook phase.
    mutating func noteWorkerReviewEscalation(from previous: AgentSession?, at time: Date) -> Bool {
        guard let previous, phase == .attention, !hasOnlyCodexWorkerPermissions else { return false }
        let prompts = attentionForDisplay.attention != nil
        guard (previous.hasOnlyCodexWorkerPermissions || previous.isFailedBehindWorkerPermission) && prompts
                || previous.phaseForDisplay == .attention && isFailedBehindWorkerPermission
        else { return false }
        workerReviewEscalatedAt = time
        return true
    }

    /// Whether something asked after `time` is still open.
    func hasRequest(after time: Date) -> Bool {
        pendingAttention.contains { $0.at > time } || codexSubagentRequests.contains { $0.time > time }
    }

    init(id: String, at ts: Date, followingEnd: Date? = nil) {
        self.id = id
        startedAt = ts
        updatedAt = ts
        phaseSince = ts
        if let followingEnd { toolRequests.resetAt = followingEnd }
    }

    /// The directory a Codex TUI is looked for in: where it was launched, else the event's.
    var tuiCwd: String {
        guard let launchCwd, !launchCwd.isEmpty else { return cwd }
        return launchCwd
    }

    /// Other directories the TUI may be in: the event's, when it differs from `tuiCwd`.
    var otherTuiCwds: [String] {
        cwd.isEmpty || cwd == tuiCwd ? [] : [cwd]
    }

    var project: String {
        cwd.isEmpty ? "session" : (cwd as NSString).lastPathComponent
    }

    /// Whether the hook ran under a terminal. A Codex hook in the shared app-server daemon has none.
    var hasTerminal: Bool {
        guard let tty, !tty.isEmpty else { return false }
        return !tty.allSatisfy { $0 == "?" }
    }

    /// Where a Codex session runs. A session with a terminal and no rollout read yet is the CLI.
    var origin: CodexOrigin {
        guard agent == CodexHistory.agent else { return .unknown }
        let known = CodexOrigin(originator: originator)
        guard known == .unknown, originator == nil, hasTerminal else { return known }
        return .cli
    }

    var harnessLabel: String { Harness.label(agent: agent, origin: origin) }
    var modelLabel: String? { ModelNames.display(model) }

    /// Subagents still running, as their own hooks say.
    var runningSubagentCount: Int { subagents.filter(\.holds).count }

    var subagentTree: [SubagentNode] {
        let ids = Set(subagents.map(\.id))
        let branches = Dictionary(grouping: subagents) { child in
            child.parentID.flatMap { $0 != child.id && ids.contains($0) ? $0 : nil }
        }
        var seen: Set<String> = []
        func node(_ child: Subagent) -> SubagentNode? {
            guard seen.insert(child.id).inserted else { return nil }
            return SubagentNode(agent: child, children: (branches[child.id] ?? []).compactMap(node))
        }
        var roots = (branches[nil] ?? []).compactMap(node)
        roots += subagents.compactMap(node)
        return roots
    }

    /// Background shells still running and holding the session at working (see `BackgroundShell.holds`).
    /// Only where the process check can see a shell end (a Claude session with a pid); elsewhere a
    /// shell's end is never observed, so it is listed and does not hold.
    var runningShellCount: Int {
        guard canCheckShells else { return 0 }
        return shells.filter { $0.holds && $0.endedAt == nil }.count
    }

    /// Stopped subagents whose last background command just ended, within `resumeGrace`: they are
    /// expected to resume, so they still count as working agents.
    var resumingSubagentCount: Int {
        guard canCheckShells else { return 0 }
        let running = Set(subagents.filter(\.holds).map(\.id))
        return Set(shells.compactMap { $0.holds && $0.endedAt != nil ? $0.agentID : nil }).subtracting(running).count
    }

    /// The main thread's held shells that just ended, within `resumeGrace`: Claude Code is waking the
    /// model with the news, so the row stays working until that turn's Stop (or the grace runs out).
    var resumingMainShellCount: Int {
        guard canCheckShells else { return 0 }
        return shells.filter { $0.holds && $0.endedAt != nil && $0.agentID == nil }.count
    }

    /// The held shells the main thread itself started, a part of `runningShellCount`.
    var runningMainShellCount: Int {
        guard canCheckShells else { return 0 }
        return shells.filter { $0.holds && $0.endedAt == nil && $0.agentID == nil }.count
    }

    var canCheckShells: Bool { agent == "claude" && pid > 0 }

    /// The subagents a shell with no known launcher could belong to: running, listed by the last
    /// `Stop` (a restart rebuilds subagents from it) or waiting on its own background work (it left
    /// a shell behind). The start time only where `SubagentStart` gave it.
    var shellOwners: [ShellLiveness.Owner] {
        var owners = subagents.filter { $0.holds || $0.background }
            .map { ShellLiveness.Owner(id: $0.id, startedAt: $0.startSeen ? $0.startedAt : nil) }
        for id in shells.compactMap(\.agentID) where !owners.contains(where: { $0.id == id }) {
            owners.append(ShellLiveness.Owner(id: id, startedAt: nil))
        }
        return owners
    }

    /// The last foreground Bash call of each running subagent (`Subagent.foregroundScript`).
    var foregroundCommands: Set<String> {
        Set(subagents.compactMap { $0.holds ? $0.foregroundScript : nil })
    }

    /// "2 agents working" or "1 command running" when background work is the only reason the session
    /// is working, "Waiting on 2 agents" when the main thread is blocked on a foreground agent call,
    /// else nil. Never replaces a real main-thread tool activity, except the agent call it is waiting on.
    var subagentActivity: String? {
        let n = runningSubagentCount + resumingSubagentCount, m = runningShellCount
        guard n + m > 0, phase == .working else { return nil }
        let agents = n == 1 ? "1 agent" : "\(n) agents"
        if n > 0, !awaitedAgentCalls.isEmpty { return "Waiting on \(agents)" }
        guard basePhase != .working, tool == nil else { return nil }
        // The main thread's own shells: the model is woken when the last one exits.
        if n == 0, m == runningMainShellCount { return m == 1 ? "A shell is running" : "\(m) shells running" }
        let commands = m == 1 ? "1 command" : "\(m) commands"
        switch (n > 0, m > 0) {
        // A Codex main thread that has stopped is waiting on its workers, as one blocked on an agent call is.
        case (true, false): return agent == CodexHistory.agent ? "Waiting on \(agents)" : "\(agents) working"
        case (false, true): return "\(commands) running"
        default: return "\(agents), \(commands) running"
        }
    }

    var pillLabel: String {
        switch phase {
        case .attention:
            switch attention?.kind {
            case .question: "question"
            case .permission: "permission"
            case .plan: "plan"
            default: "needs you"
            }
        case .error: "error"
        case .yourTurn: "your turn"
        case .working: "working"
        case .idle: "ready"
        }
    }
}

// MARK: - Applying hook events

extension AgentSession {
    /// Records what the main thread says, then shows it (see `phase`).
    mutating func setPhase(_ p: Phase, at ts: Date) {
        basePhase = p
        settle(at: ts)
    }

    /// A change to the displayed phase restarts `phaseSince`.
    private mutating func settle(at ts: Date) {
        let yielded = basePhase == .yourTurn || basePhase == .idle
        let shown: Phase = if attention != nil {
            .attention
        } else {
            yielded && runningSubagentCount + runningShellCount + resumingSubagentCount + resumingMainShellCount > 0
                ? .working : basePhase
        }
        if shown != phase {
            phase = shown
            phaseSince = ts
            workerReviewEscalatedAt = nil
        }
    }

    mutating func apply(_ name: String, _ ev: [String: Any], at ts: Date, openedLive: Bool = false) {
        reduce(name, ev, at: ts, openedLive: openedLive)
        settle(at: ts)
    }

    /// The user answered a permission in Bellhop, so the harness is about to run or refuse the tool,
    /// but its next event may be a long command's end. Drops the oldest pending permission of that
    /// subagent whose tool is `tool`, or that a notification raised (it names no tool), and shows
    /// the session's phase without it. The subagent is named as the store names it from an event, so
    /// a Codex worker (no `agent_id`, its own `transcriptPath`) matches too. A subagent's prompt can
    /// reach the row only as the main thread's `permission_prompt` notification, so that is the
    /// fallback when the subagent has nothing of its own. Nothing else changes, and no tool receipt
    /// is recorded, so the real `PostToolUse` is applied as usual. A question or a plan is never dropped.
    mutating func dropAnsweredPermission(from agentID: String?, transcriptPath: String?, tool name: String,
                                         at ts: Date) -> PendingAttention<Attention>? {
        var event: [String: Any] = [:]
        event["agent_id"] = agentID
        event["transcript_path"] = transcriptPath
        let owner = effectiveAgentID("PermissionRequest", event)
        func oldest(of owner: String?, named: Bool) -> Int? {
            pendingAttention.firstIndex {
                $0.agentID == owner && $0.attention.kind == .permission
                    && ($0.tool == nil || (named && $0.tool?.name == name))
            }
        }
        guard let index = oldest(of: owner, named: true) ?? (owner == nil ? nil : oldest(of: nil, named: false))
        else { return nil }
        let request = pendingAttention.remove(at: index)
        settle(at: ts)
        return request
    }

    /// Tool hooks from independent agents may arrive in a different order from their timestamps.
    /// Apply their request changes without moving the session's metadata or phase clock backward.
    mutating func applyOvertakenAttention(_ name: String, _ ev: [String: Any], at ts: Date,
                                         openedLive: Bool = false) -> OvertakenEvent {
        let before = (pendingAttention, subagents, basePhase, lastSessionStartAt)
        let agentID = effectiveAgentID(name, ev)
        switch name {
        case "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure":
            guard applyToolAttention(name, ev, from: agentID, at: ts, openedLive: openedLive) else { return .ignored }
            if name != "PostToolUse" && name != "PostToolUseFailure",
               pendingAttention.contains(where: { $0.agentID == agentID && $0.at == ts }) {
                if let agentID {
                    if !subagents.contains(where: { $0.id == agentID && $0.lastSeenAt > ts }) {
                        subagentTool(agentID, ev, ev["tool_name"] as? String ?? "",
                                     ev["tool_input"] as? [String: Any] ?? [:], at: ts)
                    }
                } else if basePhase == .idle {
                    basePhase = .working
                }
            }
        case "SubagentStop":
            guard let agentID, ts >= resetTime(for: agentID) else { return .ignored }
            _ = endSubagent(agentID, at: ts)
        case "SessionStart" where ev["source"] as? String != "compact" && codexWorkerThread(ev) == nil:
            guard ts > lastSessionStartAt else { return .ignored }
            lastSessionStartAt = ts
            resetAttention(at: ts)
        case "UserPromptSubmit", "Stop", "StopFailure", "Interrupt":
            if let agentID, name == "StopFailure" || name == "Interrupt" || (name == "Stop" && isCodexWorker(agentID, ev)) {
                guard ts >= resetTime(for: agentID) else { return .ignored }
                _ = endSubagent(agentID, at: ts)
            } else {
                clearRequests(from: agentID, at: ts)
            }
            if agentID == nil, name != "UserPromptSubmit" {
                if name == "StopFailure" || name == "Interrupt" { clearWorkerRequests(at: ts) }
                if name == "Stop", let tasks = ev["background_tasks"] as? [[String: Any]],
                   !tasks.contains(where: { Self.taskKind($0) == .subagent }) {
                    resetAttention(at: ts)
                } else {
                    for sub in subagents where !sub.background { clearRequests(from: sub.id, at: ts) }
                }
            }
        default:
            return .ignored
        }
        settle(at: updatedAt)
        let after = (pendingAttention, subagents, basePhase, lastSessionStartAt)
        return before == after ? .orderingOnly : .applied
    }

    /// A main-thread prompt that arrived after newer events. The phase, the requests, the clock and the last
    /// message belong to the events that overtook it. It still began a turn, whoever wrote it, and otherwise it
    /// changes only what it is newer than the last one for: the user's own prompt, and whether the newest prompt
    /// held a secret.
    mutating func noteLatePrompt(_ ev: [String: Any], at ts: Date) {
        guard effectiveAgentID("UserPromptSubmit", ev) == nil else { return }
        noteLateTurn(at: ts)
        guard !classifierRun else { return }
        let prompt = ev["prompt"] as? String
        if ts > (promptJudgedAt ?? .distantPast) { judgeSecret(in: prompt, at: ts) }
        if ts > (lastPromptAt ?? .distantPast) { noteUserPrompt(prompt, at: ts) }
    }

    /// What a main-thread prompt changes. A classifier-run session has no prompt of the user's at all.
    private mutating func notePrompt(_ prompt: String?, at ts: Date) {
        guard !classifierRun else { return }
        judgeSecret(in: prompt, at: ts)
        noteUserPrompt(prompt, at: ts)
    }

    /// The agent is handed the whole prompt, text another program relayed into it included, and may repeat it
    /// later. So the flag is judged on all of it, and a prompt that is only relayed text sets it from its own.
    private mutating func judgeSecret(in prompt: String?, at ts: Date) {
        lastPromptHadSecret = prompt.map(SmartText.hasSecret) ?? false
        promptJudgedAt = ts
    }

    /// The user's own part of a prompt. Text relayed into the prompt is not the user's: a prompt that is nothing
    /// else changes none of this (the turn still starts), and in a longer one only the user's words are kept.
    private mutating func noteUserPrompt(_ prompt: String?, at ts: Date) {
        var text: String?
        if let prompt {
            guard let own = PromptOrigin.userText(prompt) else { return }
            text = own
        }
        userPromptSerial += 1
        lastPromptAt = ts
        guard let text else { return }
        lastPrompt = Self.clean(text)
        if firstPrompt == nil, let p = lastPrompt, !p.isEmpty { firstPrompt = p }
    }

    func suspendAttention(after end: Date) -> SuspendedAttention? {
        guard pendingAttention.contains(where: { $0.at > end }) else { return nil }
        var shadow = self
        shadow.toolRequests.resetAttention(at: end)
        shadow.subagents.removeAll { $0.lastSeenAt <= end }
        shadow.settle(at: updatedAt)
        let liveWaitAtEnd = liveHumanAttentionSoundIDs.isEmpty ? nil : attentionEpisode.value
        var suspended = SuspendedAttention(shadow: shadow, liveWaitAtEnd: liveWaitAtEnd)
        suspended.updateSoundWaits(opening: false)
        return suspended
    }

    mutating func trackNotificationSoundClears(_ enabled: Bool) {
        toolRequests.trackNotificationSoundClears(enabled)
    }

    mutating func restoreAttention(_ suspended: SuspendedAttention, after start: Date) -> Bool {
        defer { trackNotificationSoundClears(false) }
        let shadow = suspended.shadow
        let wasWaiting = phase == .attention
        var recovered: [PendingAttention<Attention>] = []
        for request in shadow.pendingAttention where request.at > start && canRecoverAttention(request) {
            let suppressSound = notificationSoundWasCleared(request)
            toolRequests.addRecoveredRequest(request, suppressSound: suppressSound)
            recovered.append(request)
        }
        guard let latest = recovered.last else { return false }
        let origins = Set(recovered.map(\.agentID))
        for event in shadow.toolRequests.active where event.at > start && origins.contains(event.agentID) {
            guard event.at > resetTime(for: event.agentID),
                  !toolRequests.wasFinished(event.tool, from: event.agentID, after: event.at) else { continue }
            toolRequests.noteToolStart(event.tool, from: event.agentID, at: event.at)
        }
        for subagent in shadow.subagents where subagent.lastSeenAt > start && origins.contains(subagent.id) {
            if !subagents.contains(where: { $0.id == subagent.id }) { subagents.append(subagent) }
        }
        updatedAt = max(updatedAt, latest.at)
        if basePhase == .idle { basePhase = .working }
        settle(at: updatedAt)
        if phase == .attention, let source = shadow.attentionEpisode.value {
            if !wasWaiting {
                attentionEpisode = shadow.attentionEpisode
            } else if agent == "claude" {
                receiveAttentionSound(from: source, requests: nil, eligible: { _ in liveHumanAttentionSoundIDs })
            }
        }
        return true
    }

    private func canRecoverAttention(_ request: PendingAttention<Attention>) -> Bool {
        guard !attentionWasCleared(request) else { return false }
        if let tool = request.tool,
           toolRequests.matchingRequest(tool, from: request.agentID, through: .distantFuture) != nil {
            return false
        }
        return !pendingAttention.contains(request)
    }

    private func attentionWasCleared(_ request: PendingAttention<Attention>) -> Bool {
        if request.at <= resetTime(for: request.agentID) { return true }
        guard let tool = request.tool else { return false }
        return toolRequests.wasFinished(tool, from: request.agentID, after: request.at)
    }

    private func notificationSoundWasCleared(_ request: PendingAttention<Attention>) -> Bool {
        if toolRequests.notificationSoundWasCleared(request) { return true }
        guard request.tool == nil, request.attention.kind == .input else { return false }
        // A later input dialog from the same origin replaces the notice.
        return pendingAttention.contains {
            $0.tool == nil && $0.attention.kind == .input && $0.agentID == request.agentID && $0.at > request.at
        }
    }

    /// A detached Codex worker's request on its own row. It keeps the request's real time, so the open
    /// question count and the finder see it, unlike the `attention` setter's undated request.
    mutating func showDetachedWorkerRequest(_ request: CodexSubagents.Request?) {
        pendingAttention = request.map {
            [PendingAttention(agentID: nil, attention: $0.attention, at: $0.time, briefIdentity: $0.briefIdentity)]
        } ?? []
    }

    mutating func replaceCodexSubagents(_ children: [Subagent], requests: [CodexSubagents.Request],
                                       questions: [QuestionIndex.Request], possiblyStaleWorkerIDs: Set<String>,
                                       at ts: Date) {
        let verifiedIDs = Set(children.map { $0.id.lowercased() })
        let fallback = subagents.filter { child in
            guard child.isCodexThread else { return false }
            return CodexRollout.rolloutThreadID(child.id).map { !verifiedIDs.contains($0.lowercased()) } ?? true
        }
        subagents = children + fallback
        let request = requests.max { ($0.time, $0.id) < ($1.time, $1.id) }
        codexSubagentRequest = request
        codexSubagentRequests = requests
        codexWorkerQuestions = questions
        codexWaitingSubagentIDs = Set(requests.map(\.id))
        self.possiblyStaleWorkerIDs = possiblyStaleWorkerIDs
        settle(at: max(phaseSince, ts, request?.time ?? ts))
    }

    /// Applies the path-only worker fallback without moving the verified host's own clock or metadata.
    mutating func applyLegacyCodexWorker(_ name: String, _ event: [String: Any], at ts: Date,
                                         openedLive: Bool) -> Bool? {
        guard let thread = codexWorkerThread(event) else { return nil }
        let terminal = name == "SessionEnd" || name == "Stop" || name == "StopFailure" || name == "Interrupt"
        if terminal, !seenWorkerThreads.contains(thread) { return nil }
        guard ts > resetTime(for: thread) else { return false }
        if name == "SessionEnd" { return endSubagent(thread, at: ts) }

        let lastWorkerEvent = subagents.first { $0.id == thread }?.lastSeenAt ?? .distantPast
        if ts < max(updatedAt, lastWorkerEvent) {
            return applyOvertakenAttention(name, event, at: ts, openedLive: openedLive) == .applied
        }
        let hostUpdate = updatedAt
        var workerEvent = event
        workerEvent["cwd"] = nil
        workerEvent["model"] = nil
        apply(name, workerEvent, at: ts, openedLive: openedLive)
        updatedAt = hostUpdate
        return true
    }

    struct LegacyCodexWorker {
        let child: Subagent
        let requests: ToolAttentionRequests<Attention>
    }

    mutating func takeLegacyCodexWorker(_ id: String) -> LegacyCodexWorker? {
        guard let index = subagents.firstIndex(where: { child in
            child.isCodexThread && CodexRollout.rolloutThreadID(child.id)?.caseInsensitiveCompare(id) == .orderedSame
        }) else { return nil }
        let child = subagents.remove(at: index)
        let requests = toolRequests.extractRequests(from: child.id, thread: CodexWorkerAttention.legacyThreadKey(for: child.id))
        return LegacyCodexWorker(child: child, requests: requests)
    }

    mutating func restoreLegacyCodexWorker(_ requests: ToolAttentionRequests<Attention>, after cutoff: Date) {
        toolRequests.restoreWorker(requests, after: cutoff) { _, attention in attention }
    }

    private mutating func reduce(_ name: String, _ ev: [String: Any], at ts: Date, openedLive: Bool) {
        updatedAt = ts
        if let c = ev["cwd"] as? String, !c.isEmpty { cwd = c }
        if let m = ev["model"] as? String, !m.isEmpty { model = m }
        let toolName = ev["tool_name"] as? String ?? ""
        let input = ev["tool_input"] as? [String: Any] ?? [:]
        let agentID = effectiveAgentID(name, ev)

        switch name {
        case "SessionStart":
            // A worker thread starting says nothing about the session: it must not reset it.
            if agentID != nil, isCodexWorker(agentID, ev) {
                subagentTool(agentID!, ev, "", [:], at: ts)
                break
            }
            if let t = ev["session_title"] as? String, !t.isEmpty { title = Self.clean(t) }
            if ev["source"] as? String != "compact" {
                lastSessionStartAt = ts
                resetAttention(at: ts)
                tool = nil
                subagents = []
                shells = []
                pendingSubagents = []
                awaitedAgentCalls = []
                setPhase(.idle, at: ts)
            }

        case "UserPromptSubmit":
            // A worker's task prompt is not the user's: it neither sets the session's prompt nor its phase.
            if let agentID, isCodexWorker(agentID, ev) {
                clearRequests(from: agentID, at: ts)
                if subagents.contains(where: { $0.id == agentID }) { subagentTool(agentID, ev, "", [:], at: ts) }
                break
            }
            // A new turn: a Stop without a message must not summarise the last one.
            if agentID == nil {
                notePrompt(ev["prompt"] as? String, at: ts)
                lastMessageTail = nil
                retireMainShells()
            }
            clearRequests(from: agentID, at: ts)
            tool = nil
            awaitedAgentCalls = []
            setPhase(.working, at: ts)

        case "PreToolUse":
            let blocking = Self.blockingAttention(toolName, input)
            _ = applyToolAttention(name, ev, from: agentID, at: ts, openedLive: openedLive)
            if agentID == nil, ["Agent", "Task"].contains(toolName) {
                notePendingSubagent(input)
                noteAgentCall(ev, input)
            }
            let shellID = toolName == "Bash" && input["run_in_background"] as? Bool == true
                ? noteShell(ev, input, from: agentID, at: ts) : nil
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
            } else {
                if blocking == nil {
                    tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input), backgroundShellID: shellID)
                }
                basePhase = .working
            }

        case "PermissionRequest":
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
            } else {
                basePhase = .working
            }
            _ = applyToolAttention(name, ev, from: agentID, at: ts, openedLive: openedLive)

        case "PostToolUse", "PostToolUseFailure":
            _ = applyToolAttention(name, ev, from: agentID, at: ts, openedLive: openedLive)
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
            } else {
                finishAgentCall(ev, toolName)
                if name == "PostToolUseFailure", ev["is_interrupt"] as? Bool == true {
                    tool = nil
                    if ["Agent", "Task"].contains(toolName), awaitedAgentCalls.isEmpty { dropForegroundSubagents(at: ts) }
                    setPhase(.yourTurn, at: ts)
                } else {
                    setPhase(.working, at: ts)
                }
            }

        case "SubagentStart":
            guard let agentID else { break }
            startSubagent(agentID, type: ev["agent_type"] as? String ?? "", at: ts)

        case "SubagentStop":
            guard let agentID else { break }
            shells.removeAll { $0.agentID == agentID && $0.endedAt != nil }  // it resumed and is done
            dropForegroundShells(of: agentID)
            _ = endSubagent(agentID, at: ts)

        case "Notification":
            let message = Self.clean(ev["message"] as? String ?? "")
            switch ev["notification_type"] as? String ?? "" {
            case "permission_prompt":
                if !pendingAttention.contains(where: { agentID == nil || $0.agentID == agentID }) {
                    raiseNotification(Attention(kind: .permission,
                                                title: message.isEmpty ? "Needs your permission" : message),
                                      from: agentID, event: ev, at: ts, openedLive: openedLive)
                }
            case "elicitation_dialog":
                raiseNotification(Attention(kind: .input,
                                            title: message.isEmpty ? "Waiting for your input" : message,
                                            fullText: message.isEmpty ? nil : message),
                                  from: agentID, event: ev, at: ts, openedLive: openedLive)
            case "idle_prompt":
                if agentID == nil, basePhase == .working,
                   !pendingAttention.contains(where: { $0.agentID == nil }) {
                    tool = nil
                    setPhase(.yourTurn, at: ts)
                }
            default:
                break
            }

        case "Stop":
            // A worker's Stop ends that thread only: the session's turn is the main thread's.
            if let agentID, isCodexWorker(agentID, ev) {
                _ = endSubagent(agentID, at: ts)
                break
            }
            tool = nil
            clearRequests(from: nil, at: ts)
            awaitedAgentCalls = []
            if let m = ev["last_assistant_message"] as? String, !m.isEmpty {
                lastMessage = Self.clean(m)
                lastMessageTail = LastMessageTail(message: m, hookFoundSecret: Self.isJSONTrue(ev[HookDialect.hadSecretKey]))
            }
            if let tasks = ev["background_tasks"] as? [[String: Any]] {
                applySnapshot(tasks, at: ts)
            } else {
                shells = shells.filter(\.outlivesStop)
                dropForegroundSubagents(at: ts)
            }
            holdMainShells(at: ts)
            setPhase(.yourTurn, at: ts)

        case "StopFailure":
            if let agentID {
                _ = endSubagent(agentID, at: ts)
                break
            }
            // Failing again is no news to a row that reads Failed and has said so, unless a turn began since.
            // Looked at before anything is cleared, while the row is still as it was shown.
            let repeated = phaseForDisplay == .error && hasKnownFailure && !turnFollowsFailure
                ? repeatedFailureAt ?? failedAt : nil
            let toldSince = repeated == nil ? nil : peekAlertSince
            tool = nil
            clearRequests(from: nil, at: ts)
            clearWorkerRequests(at: ts)
            awaitedAgentCalls = []
            dropForegroundSubagents(at: ts)
            let err = (ev["error_details"] as? String) ?? (ev["error"] as? String) ?? "The turn failed"
            lastMessage = Self.clean(err)
            lastMessageTail = nil
            (failedAt, repeatedFailureAt, turnFollowsFailure) = (ts, repeated, false)
            // Requests are dated against the newer failure, which is as known as the one it repeats.
            if let toldSince {
                (announcedFailedAt, failureAlertSince) = (ts, toldSince)
            } else if phase == .error {
                // Another failure to wait on, though the phase does not change. An answer given in Bellhop is timed
                // when it is given, which can be later than this, and the wait must not move back.
                phaseSince = max(phaseSince, ts)
            }
            setPhase(.error, at: ts)

        case "Interrupt":
            if let agentID {
                _ = endSubagent(agentID, at: ts)
                break
            }
            tool = nil
            clearRequests(from: nil, at: ts)
            clearWorkerRequests(at: ts)
            awaitedAgentCalls = []
            dropForegroundSubagents(at: ts)
            setPhase(.yourTurn, at: ts)

        default:
            break
        }
    }

    // MARK: Subagents and background shells

    static let pendingCap = 8

    /// Non-empty `agent_id`: present only on events fired inside a subagent.
    static func agentID(_ ev: [String: Any]) -> String? {
        guard let id = ev["agent_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    private mutating func notePendingSubagent(_ input: [String: Any]) {
        let desc = (input["description"] as? String).map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }
        pendingSubagents.append(PendingSubagent(type: input["subagent_type"] as? String ?? "", description: desc,
                                                background: input["run_in_background"] as? Bool == true))
        if pendingSubagents.count > Self.pendingCap { pendingSubagents.removeFirst() }
    }

    private mutating func noteShell(_ ev: [String: Any], _ input: [String: Any], from agentID: String?, at ts: Date) -> String {
        let command = Self.summarize("Bash", input)
        let id = (ev["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cmd:\(command)"
        guard !shells.contains(where: { $0.id == id }) else { return id }
        shells.append(BackgroundShell(id: id, command: command, script: input["command"] as? String ?? "", startedAt: ts,
                                      agentID: agentID, holds: agentID != nil))
        return id
    }

    /// A foreground call blocks the main thread until its agents finish; a background one returns at once.
    private mutating func noteAgentCall(_ ev: [String: Any], _ input: [String: Any]) {
        guard input["run_in_background"] as? Bool != true else { return }
        awaitedAgentCalls.insert(ev["tool_use_id"] as? String ?? "")
    }

    private mutating func finishAgentCall(_ ev: [String: Any], _ toolName: String) {
        guard ["Agent", "Task"].contains(toolName) else { return }
        awaitedAgentCalls.remove(ev["tool_use_id"] as? String ?? "")
    }

    /// Newest first: a new subagent goes on the front.
    private mutating func startSubagent(_ id: String, type: String, at ts: Date) {
        let pending = pendingSubagents.firstIndex { $0.type == type }.map { pendingSubagents.remove(at: $0) }
        // An unmatched start is foreground only while the main thread is waiting on an agent call.
        let background = pending?.background ?? awaitedAgentCalls.isEmpty
        shells.removeAll { $0.agentID == id && $0.endedAt != nil }  // it resumed
        if let i = subagents.firstIndex(where: { $0.id == id }) {
            if subagents[i].description == nil { subagents[i].description = pending?.description }
            subagents[i].lastSeenAt = ts
            subagents[i].holds = true  // its own hook confirms the id
            subagents[i].startedAt = min(subagents[i].startedAt, ts)
            subagents[i].startSeen = true
            return
        }
        subagents.insert(Subagent(id: id, type: type, description: pending?.description, startedAt: ts, lastSeenAt: ts,
                                  background: background, startSeen: true), at: 0)
    }

    /// Records the tool a subagent ran, creating the subagent when its start was missed.
    private mutating func subagentTool(_ id: String, _ ev: [String: Any], _ toolName: String, _ input: [String: Any],
                                       at ts: Date) {
        shells.removeAll { $0.agentID == id && $0.endedAt != nil }  // it resumed
        if !subagents.contains(where: { $0.id == id }) {
            let isThread = codexWorkerThread(ev) == id
            if isThread { seenWorkerThreads.insert(id) }
            subagents.insert(Subagent(id: id, type: ev["agent_type"] as? String ?? (isThread ? "worker" : ""),
                                      startedAt: ts, lastSeenAt: ts, background: isThread || awaitedAgentCalls.isEmpty,
                                      isCodexThread: isThread), at: 0)
        }
        guard let i = subagents.firstIndex(where: { $0.id == id }) else { return }
        subagents[i].lastSeenAt = ts
        subagents[i].holds = true
        if subagents[i].isCodexThread, let turn = ev["turn_id"] as? String, !turn.isEmpty {
            subagents[i].codexThreadTurn = turn
        }
        guard !toolName.isEmpty else { return }
        subagents[i].tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
        if toolName == "Bash", input["run_in_background"] as? Bool != true, let command = input["command"] as? String {
            subagents[i].foregroundScript = ShellLiveness.trimmed(command)
        }
    }

    // MARK: Pending requests

    /// Codex workers track tool requests with the same matching and ordering as session hooks.
    mutating func applyWorkerAttention(_ name: String, _ event: [String: Any], at ts: Date,
                                       saved: CodexWorkerAttention?, after cutoff: Date, openedLive: Bool) -> Bool {
        let before = pendingAttention
        if let saved {
            let latestTool = name == "PermissionRequest" || name == "PreToolUse"
                ? AttentionTool(event, isRequest: name == "PermissionRequest", codexWorker: true) : nil
            saved.restore(into: &toolRequests, after: cutoff, latestTool: latestTool) { tool, hasInput in
                let input = hasInput ? event["tool_input"] as? [String: Any] : nil
                var attention = Self.blockingAttention(tool.name, input ?? [:], event: event)
                    ?? Self.permissionAttention(tool.name, input)
                if !attention.hasDetail {
                    attention.detailsUnavailableAfterRestart = true
                    attention.detail = nil
                }
                return attention
            }
            return before != pendingAttention
        }
        switch name {
        case "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure":
            _ = applyToolAttention(name, event, from: nil, at: ts, isWorkerState: true, openedLive: openedLive)
        case "UserPromptSubmit":
            clearRequests(from: nil, at: ts)
        default:
            break
        }
        return before != pendingAttention
    }

    var latestWorkerAttention: (attention: Attention, time: Date, key: WorkerApprovalKey?, briefIdentity: UUID)? {
        pendingAttention.last.map { request in
            (request.attention, request.at, request.tool.map { WorkerApprovalKey(time: request.at, tool: $0) },
             request.briefIdentity)
        }
    }

    func nonPermissionWorkerPrompt(since start: Date, after end: Date) -> CodexSubagents.Prompt? {
        pendingAttention.last { !$0.attention.isPermission && $0.at >= start && $0.at > end }.map {
            .init(attention: $0.attention, time: $0.at)
        }
    }

    struct WorkerApprovalKey: Hashable {
        let time: Date
        var tool: AttentionTool

        var withoutID: Self {
            var key = self
            key.tool.id = nil
            return key
        }
    }

    var workerApprovalKeys: Set<WorkerApprovalKey> {
        Set(pendingAttention.compactMap { request in
            request.tool.map { WorkerApprovalKey(time: request.at, tool: $0) }
        })
    }

    mutating func endWorkerApprovals(through cutoff: Date) {
        resetAttention(at: cutoff)
    }

    private mutating func applyToolAttention(_ name: String, _ event: [String: Any],
                                             from agentID: String?, at ts: Date, isWorkerState: Bool = false,
                                             openedLive: Bool) -> Bool {
        let tool = AttentionTool(event, isRequest: name == "PermissionRequest",
                                 codexWorker: isWorkerState || isCodexWorker(agentID, event))
        let input = event["tool_input"] as? [String: Any] ?? [:]
        let blocking = Self.blockingAttention(tool.name, input, event: event)
        if name == "PermissionRequest", blocking == nil, !isCodexSession, !isWorkerState,
           Self.unattendedModes.contains(event["permission_mode"] as? String ?? "") {
            return false
        }
        let attention = name == "PermissionRequest" ? blocking ?? Self.permissionAttention(tool.name, input) : blocking
        let permissionCwd = name == "PermissionRequest" && attention?.kind == .permission ? event["cwd"] as? String : nil
        return toolRequests.apply(name, tool: tool, attention: attention, from: agentID,
                                  thread: isWorkerState ? CodexWorkerAttention.legacyThread(in: event) : codexThread(event),
                                  permissionCwd: permissionCwd, at: ts, openedLive: openedLive)
    }

    private static func permissionAttention(_ tool: String, _ input: [String: Any]?) -> Attention {
        Attention(kind: .permission, title: "Allow \(toolLabel(tool))?", detail: input.map { summarize(tool, $0) })
    }

    private mutating func raiseNotification(_ a: Attention, from agentID: String?, event: [String: Any],
                                           at ts: Date, openedLive: Bool) {
        let existing = pendingAttention.last {
            $0.agentID == agentID && $0.tool == nil && $0.attention.kind == a.kind && $0.at == ts
        }
        pendingAttention.removeAll { $0.agentID == agentID && $0.tool == nil && $0.attention.kind == a.kind }
        if let agentID {
            subagentTool(agentID, event, "", [:], at: ts)
        } else {
            basePhase = .working
        }
        toolRequests.addRequest(PendingAttention(agentID: agentID, attention: a, at: ts,
                                                briefIdentity: existing?.briefIdentity,
                                                openedLive: existing?.openedLive ?? openedLive))
    }

    /// The thread a Codex event came from: its transcript path. Nil for Claude (its parallel tool calls
    /// keep a prompt visible) and for an event with no path, so such an event never proves a request
    /// answered: that fails toward showing the request.
    private func codexThread(_ event: [String: Any]) -> String? {
        guard agent == CodexHistory.agent,
              let path = event["transcript_path"] as? String, !path.isEmpty else { return nil }
        return path
    }

    /// The thread of a Codex worker (subagent) event. Workers report the parent's `session_id`, no
    /// `agent_id` and their own rollout, so the path is their identity and stands in for `agent_id`
    /// everywhere. The main thread's rollout ends in `-<session_id>.jsonl`; a path that does not end in
    /// some other thread's UUID is taken for the main thread, so an unfamiliar path never hides its Stop.
    private func codexWorkerThread(_ event: [String: Any]) -> String? {
        guard let path = codexThread(event) else { return nil }
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard name.count > 36, UUID(uuidString: String(name.suffix(36))) != nil,
              !name.lowercased().hasSuffix("-" + id.lowercased()), !codexMainThreads.contains(path) else { return nil }
        return path
    }

    /// The rollout at `path` is this session's main thread: its events keep the path as their thread but
    /// are never a worker's.
    mutating func noteCodexMainThread(_ path: String) {
        codexMainThreads.insert(path)
    }

    func isCodexMainThread(_ path: String) -> Bool {
        codexMainThreads.contains(path)
    }

    private var isCodexSession: Bool { agent == CodexHistory.agent }

    /// Claude permission modes whose permission checks run without the user.
    private static let unattendedModes: Set<String> = ["auto", "bypassPermissions", "dontAsk"]

    /// The thread an event belongs to: Claude's `agent_id`, else a Codex worker's path. A Stop, StopFailure
    /// or Interrupt from a path that never sent a tool event or SessionStart here is not a worker's: a main
    /// rollout named for another UUID (a resumed or forked thread) must still be able to end the turn.
    private func effectiveAgentID(_ name: String, _ ev: [String: Any]) -> String? {
        if let id = Self.agentID(ev) { return id }
        guard let thread = codexWorkerThread(ev) else { return nil }
        let endsTurn = name == "Stop" || name == "StopFailure" || name == "Interrupt"
        return endsTurn && !seenWorkerThreads.contains(thread) ? nil : thread
    }

    private func isCodexWorker(_ agentID: String?, _ event: [String: Any]) -> Bool {
        agentID != nil && codexWorkerThread(event) == agentID
    }

    /// The main thread was interrupted or failed: no worker's prompt is still waiting either.
    private mutating func clearWorkerRequests(at ts: Date) {
        for sub in subagents where sub.isCodexThread { clearRequests(from: sub.id, at: ts) }
    }

    private mutating func clearRequests(from agentID: String?, at ts: Date) {
        toolRequests.clearRequests(from: agentID, at: ts)
    }

    private mutating func resetAttention(at ts: Date) {
        toolRequests.resetAttention(at: ts)
    }

    private func resetTime(for agentID: String?) -> Date {
        toolRequests.resetTime(for: agentID)
    }

    // MARK: Subagent lifetime

    /// Seconds without an event attributed to a subagent before it is presumed gone. Claude
    /// fires no hook when a background subagent dies without a `SubagentStop`.
    static let subagentExpiry: TimeInterval = 30 * 60

    /// Seconds without an event before a Codex worker thread is presumed gone (Codex sends a Stop
    /// only when a worker's turn ends). A worker with an unanswered request is waiting on the human,
    /// so it keeps `subagentExpiry`: letting it lapse would hide a prompt that is really up.
    static let codexWorkerWindow: TimeInterval = 3 * 60

    /// Removes one subagent without touching `updatedAt`. True when it was running.
    private mutating func endSubagent(_ agentID: String, at ts: Date) -> Bool {
        let before = subagents.count
        let hadAttention = pendingAttention.contains { $0.agentID == agentID && $0.at <= ts }
        let hasNewerRequest = pendingAttention.contains { $0.agentID == agentID && $0.at > ts }
            || toolRequests.active.contains { $0.agentID == agentID && $0.at > ts }
        if !hasNewerRequest { subagents.removeAll { $0.id == agentID } }
        clearRequests(from: agentID, at: ts)
        guard subagents.count != before || hadAttention else { return false }
        settle(at: updatedAt)
        return true
    }

    /// Drops subagents with no event for `subagentExpiry`. True when any were dropped.
    @discardableResult
    mutating func expireSubagents(now: Date) -> Bool {
        let expired = Set(subagents.filter { sub in
            guard !isCodexSession || sub.isCodexThread else { return false }
            let waiting = pendingAttention.contains { $0.agentID == sub.id }
            let limit = sub.isCodexThread && !waiting ? Self.codexWorkerWindow : Self.subagentExpiry
            return now.timeIntervalSince(sub.lastSeenAt) > limit
        }.map(\.id))
        guard !expired.isEmpty else { return false }
        subagents.removeAll { expired.contains($0.id) }
        for id in expired { clearRequests(from: id, at: now) }
        settle(at: now)
        return true
    }

    /// How long after its start a background shell may hold a yielded session at working. Long
    /// enough for a full test suite; a dev server or a hung command stops holding after it.
    static let shellHoldLimit: TimeInterval = 60 * 60

    /// How long after a turn ended its main-thread background shells keep the row working. Long
    /// enough for a CI watch or a build; a dev server outlasts it and is then only listed.
    static let mainShellHold: TimeInterval = 15 * 60

    /// How long a stopped subagent whose last background command ended keeps the row working while
    /// it picks up the result (`BackgroundShell.endedAt`).
    static let resumeGrace: TimeInterval = 90

    /// Stops shells older than `shellHoldLimit` from holding, and forgets ended shells whose subagent
    /// did not resume within `resumeGrace`. True when anything changed.
    @discardableResult
    mutating func expireShellHolds(now: Date) -> Bool {
        var changed = false
        for i in shells.indices where shells[i].holds {
            let over = shells[i].heldUntil.map { now > $0 } ?? (now.timeIntervalSince(shells[i].startedAt) > Self.shellHoldLimit)
            guard over else { continue }
            shells[i].holds = false
            changed = true
        }
        let before = shells.count
        shells.removeAll { $0.endedAt.map { now.timeIntervalSince($0) > Self.resumeGrace } == true }
        changed = changed || shells.count != before
        guard changed else { return false }
        settle(at: now)
        return true
    }

    /// The turn ended: the shells the main thread started in it hold the row until `mainShellHold`
    /// has passed. Each Stop restarts the time of those still held.
    private mutating func holdMainShells(at ts: Date) {
        for i in shells.indices where shells[i].mainThreadOwned && shells[i].endedAt == nil {
            // A hold that ran out stays out: a wake-up Stop does not start another.
            if let until = shells[i].heldUntil, until <= ts { continue }
            shells[i].holds = true
            shells[i].heldUntil = ts.addingTimeInterval(Self.mainShellHold)
        }
    }

    /// A restart replays only the last event, so a Stop that ended its turn less than `mainShellHold`
    /// ago still holds the main-thread shells it lists, as it did live, until `mainShellHold` after it.
    mutating func holdRestoredMainShells(stoppedAt stop: Date, now: Date) {
        let until = stop.addingTimeInterval(Self.mainShellHold)
        guard now <= until else { return }
        for i in shells.indices where shells[i].agentID == nil && !shells[i].discovered && shells[i].endedAt == nil
            && !shells[i].command.isEmpty {
            shells[i].retired = false
            shells[i].holds = true
            shells[i].heldUntil = until
        }
        settle(at: stop)
    }

    /// A new prompt: a shell still running from an earlier turn is background work the owner has
    /// seen, so it is only listed from now on.
    private mutating func retireMainShells() {
        for i in shells.indices where shells[i].agentID == nil && !shells[i].discovered {
            shells[i].retired = true
            shells[i].holds = false
        }
    }

    /// A subagent stopped. A shell found for it that is its last foreground Bash call ended with that
    /// call, so it goes now, without any grace. Every other found shell is kept: it outlived the
    /// agent's turn, so it is background work, and the process check drops it once it ends.
    private mutating func dropForegroundShells(of agentID: String) {
        guard let script = subagents.first(where: { $0.id == agentID })?.foregroundScript else { return }
        shells.removeAll { $0.agentID == agentID && $0.discovered && $0.matchText == script }
    }

    /// Replaces the shell list from a process-table check, then shows the result.
    mutating func setShells(_ next: [BackgroundShell], at ts: Date) {
        shells = next
        settle(at: ts)
    }

    /// The main thread stopped or was interrupted: a foreground subagent cannot still be running.
    private mutating func dropForegroundSubagents(at ts: Date) {
        for sub in subagents where !sub.background { clearRequests(from: sub.id, at: ts) }
        subagents.removeAll { !$0.background }
    }

    /// Replaces both lists from a `Stop` payload's `background_tasks`.
    private mutating func applySnapshot(_ tasks: [[String: Any]], at ts: Date) {
        var newShells: [BackgroundShell] = []
        var newAgents: [Subagent] = []
        var claimed: Set<String> = []
        let taskIDs = Set(tasks.compactMap { $0["id"] as? String })
        let owner = ShellLiveness.owner(among: shellOwners, startedAt: nil)
        for t in tasks {
            guard let id = t["id"] as? String, !id.isEmpty else { continue }
            let desc = (t["description"] as? String).map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }
            switch Self.taskKind(t) {
            case .shell:
                let command = Self.summarize("Bash", t["command"].map { ["command": $0] } ?? [:])
                let text = command.isEmpty ? (desc ?? "") : command
                let script = t["command"] as? String ?? ""
                let match = ShellLiveness.trimmed(script.isEmpty ? text : script)
                // Snapshot ids cannot be correlated with tool_use_id, so fall back to the same
                // command from an earlier entry that no other task has claimed.
                // The same command can be in the list twice, an earlier turn's and this turn's: the
                // one that has not been retired is the turn that just ended.
                let candidates = shells.filter { $0.matchText == match && !claimed.contains($0.id) && !taskIDs.contains($0.id) }
                let earlier = shells.first { $0.id == id }
                    ?? candidates.first { !$0.retired } ?? candidates.first
                if let earlier { claimed.insert(earlier.id) }
                // A shell no hook announced has an unknown launcher (see `likelyShellOwner`).
                let agentID = earlier.map(\.agentID) ?? owner
                newShells.append(BackgroundShell(id: id, command: text, script: script.isEmpty ? earlier?.script ?? "" : script,
                                                 startedAt: earlier.map { min($0.startedAt, ts) } ?? ts,
                                                 agentID: agentID, holds: earlier?.holds ?? (agentID != nil),
                                                 endedAt: earlier?.endedAt, heldUntil: earlier?.heldUntil,
                                                 // Not announced by a hook: not known to be this turn's.
                                                 retired: earlier?.retired ?? (agentID == nil)))
            case .subagent:
                // Only subagents already known by their agent_id stay holding; the rest are shown.
                var sub = Subagent(id: id, type: t["agent_type"] as? String ?? "subagent", description: desc,
                                   startedAt: ts, lastSeenAt: ts, holds: false, background: true)
                if let known = subagents.first(where: { $0.id == id }) {
                    sub.tool = known.tool
                    sub.startedAt = min(known.startedAt, ts)
                    sub.holds = known.holds
                    sub.startSeen = known.startSeen
                    sub.foregroundScript = known.foregroundScript
                    sub.description = desc ?? known.description
                    sub.model = known.model
                    sub.effort = known.effort
                }
                newAgents.append(sub)
            case nil:
                break
            }
        }
        // A shell the snapshot does not list ended, unless the main thread's list may not cover it.
        shells = newShells + shells.filter { shell in
            !claimed.contains(shell.id) && shell.outlivesStop && !newShells.contains { $0.matchText == shell.matchText }
        }
        if newAgents.isEmpty { resetAttention(at: ts) }
        retainPendingBackgroundAgents(in: &newAgents, at: ts)
        // Newest first; the snapshot lists oldest first, so reverse before the stable sort.
        subagents = newAgents.reversed().sorted { $0.startedAt > $1.startedAt }
    }

    private mutating func retainPendingBackgroundAgents(in newAgents: inout [Subagent], at ts: Date) {
        let listed = Set(newAgents.map(\.id))
        let uncorrelated = newAgents.filter { !$0.holds }
        var replaced: Set<String> = []
        for sub in subagents where !listed.contains(sub.id) {
            // A task ID can differ from the agent ID. A matching uncorrelated task gives
            // no evidence that this background request ended.
            let possibleTasks = uncorrelated.filter { $0.type == sub.type || $0.type == "subagent" || sub.type.isEmpty }
            guard sub.background, !possibleTasks.isEmpty,
                  pendingAttention.contains(where: { $0.agentID == sub.id }) else {
                clearRequests(from: sub.id, at: ts)
                continue
            }
            if let task = possibleTasks.first(where: { !replaced.contains($0.id) }) { replaced.insert(task.id) }
            newAgents.append(sub)
        }
        newAgents.removeAll { replaced.contains($0.id) }
    }

    private enum TaskKind { case shell, subagent }

    /// `type` is a display name; an entry without one is classified by its fields.
    private static func taskKind(_ t: [String: Any]) -> TaskKind? {
        switch (t["type"] as? String ?? "").lowercased() {
        case "shell": return .shell
        case "subagent": return .subagent
        case "":
            if t["command"] is String { return .shell }
            if t["agent_type"] is String { return .subagent }
            return nil
        default: return nil
        }
    }

    /// The agent's full question text for a summary request, at most `fullTextLimit` characters. A cut
    /// ends in "…" so `SmartText.sanitize` drops the partial word (or partial token) before the cut.
    static let fullTextLimit = 1_200

    static func boundedFullText(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        return text.count > fullTextLimit ? String(text.prefix(fullTextLimit)) + "…" : text
    }

    /// Tools that stop and wait for the human.
    static func blockingAttention(_ tool: String, _ input: [String: Any], event: [String: Any] = [:]) -> Attention? {
        switch tool {
        case "AskUserQuestion":
            let items = input["questions"] as? [Any] ?? []
            let qs = input["questions"] as? [[String: Any]] ?? []
            let first = qs.first
            let q = clean(first?["question"] as? String ?? "")
            let opts = (first?["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            // The RAW texts, joined and cut once: a cut hidden inside one question's `clean` could leave a
            // half token in the middle of the text that the summary request sends.
            let all = qs.compactMap { $0["question"] as? String }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            return Attention(
                kind: .question,
                title: items.count > 1 ? "\(items.count) questions for you" : "Question for you",
                detail: q.isEmpty ? nil : q,
                options: Array(opts.prefix(4)),
                fullText: boundedFullText(all),
                questionCount: max(1, items.count),
                questionWording: QuestionIndex.Wording.capture(
                    items, wholeEllipses: event[HookDialect.wholeQuestionEllipsesKey] as? UInt32 ?? 0)
            )
        case "ExitPlanMode":
            let plan = (input["plan"] as? String ?? "")
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#*-> \t")) }
                .first { !$0.isEmpty }
            return Attention(kind: .plan, title: "Plan ready for review", detail: plan.map(clean))
        default:
            return nil
        }
    }

    static func summarize(_ tool: String, _ i: [String: Any]) -> String {
        func s(_ k: String) -> String? {
            guard let v = i[k] as? String, !v.isEmpty else { return nil }
            return v
        }
        func firstLine(_ v: String?) -> String {
            (v ?? "").split(separator: "\n").first.map(String.init) ?? ""
        }
        switch tool {
        case "Bash":
            return firstLine(s("command"))
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit":
            return s("file_path").map { ($0 as NSString).lastPathComponent } ?? ""
        case "Grep":
            return s("pattern").map { "“\($0)”" } ?? ""
        case "Glob":
            return s("pattern") ?? ""
        case "WebFetch":
            return s("url").flatMap { URL(string: $0)?.host } ?? ""
        case "WebSearch":
            return s("query") ?? ""
        case "Agent", "Task":
            return s("description") ?? ""
        case "TodoWrite":
            return "updating the plan"
        default:
            return firstLine(s("description") ?? s("command") ?? s("file_path") ?? s("query") ?? s("url"))
        }
    }

    static func toolLabel(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        let parts = tool.components(separatedBy: "__").dropFirst()
        return parts.joined(separator: " · ")
    }

    /// True only for a JSON `true`: a number or a string in the field is not the hook's verdict.
    static func isJSONTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func clean(_ s: String) -> String {
        let flat = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return flat.count > 600 ? String(flat.prefix(600)) + "…" : flat
    }
}

// MARK: - Smart text

/// The end of a finished turn's last assistant message, kept so a model can summarise the question an
/// agent asks there. The whole message is never kept: only its last 1,200 characters without its fenced
/// code blocks, and whether the message looked like it held a secret, worked out while it was in hand
/// (a cut can remove the word a secret pattern needs, and code can hold one, so the tail alone cannot be judged).
/// The message is the one the app received: when the hook cut it, that is its beginning and its end, and
/// the middle the hook dropped is never seen here and never sent. The hook judges a message it cuts before
/// it cuts it, and says so in the event, so a secret in the dropped middle still counts.
struct LastMessageTail: Equatable {
    static let limit = 1_200
    let text: String
    /// The message was longer than the tail: the first word of `text` may be a piece of a token.
    let startsMidMessage: Bool
    /// `SmartText.hasSecret` of the message as received, code blocks included, or the hook's own verdict on
    /// the whole message when it cut one.
    let fullMessageHadSecret: Bool

    init(message: String, hookFoundSecret: Bool = false) {
        let flat = Self.prose(of: message).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        startsMidMessage = flat.count > Self.limit
        text = startsMidMessage ? String(flat.suffix(Self.limit)) : flat
        fullMessageHadSecret = hookFoundSecret || SmartText.hasSecret(message)
    }
}

// MARK: Fenced code

private extension LastMessageTail {
    /// A fence line: three or more backticks or tildes after any indentation. Markdown stops at three spaces,
    /// but a fence inside a list item sits deeper, and mistaking prose for code only drops a few words, where
    /// mistaking code for prose would send it.
    struct Fence {
        let mark: Character
        let length: Int
        let hasInfo: Bool

        init(mark: Character, length: Int, hasInfo: Bool) {
            self.mark = mark
            self.length = length
            self.hasInfo = hasInfo
        }

        init?(_ line: Substring) {
            let body = line.drop(while: \.isWhitespace)
            guard let mark = body.first, mark == "`" || mark == "~" else { return nil }
            let run = body.prefix { $0 == mark }
            guard run.count >= 3 else { return nil }
            self.mark = mark
            length = run.count
            hasInfo = body.dropFirst(run.count).contains { !$0.isWhitespace }
        }

        /// A closer repeats the mark, is at least as long and says nothing else.
        func isClosed(by other: Fence) -> Bool { other.mark == mark && other.length >= length && !other.hasInfo }
    }

    /// Which lines are fenced code under one reading of a text, and whether the text ends outside every block.
    struct Reading {
        let code: [Bool]
        let endsOutside: Bool
        var endsInProse: Bool { code.last == false }
    }

    /// What the hook writes between the first 1,500 and the last 2,500 characters of a message over 4,000.
    static let join = Array(" … ")
    static let headLength = 1_500
    static let cutLength = 4_003

    /// `message` without its fenced code blocks, a block that is never closed running to the end of its text.
    ///
    /// A message the app received whole is read from its first line, where no block is open. A message the hook
    /// cut is two texts joined by ` … `. The head starts the message, so it is read the same way. The tail
    /// starts at an unknown place, so it is read under every state it could have begun in (`tailReadings`) and
    /// the lines any plausible reading calls code are dropped. The words that touch the join may be pieces of
    /// a token, so they go and the join stays. A ` … ` anywhere else is plain text.
    static func prose(of message: String) -> String {
        let chars = Array(message)
        guard chars.count == cutLength, chars[headLength..<(headLength + join.count)].elementsEqual(join) else {
            let all = lines(message)
            return kept(all, in: [read(all)]).joined(separator: "\n")
        }
        let headLines = lines(String(chars[..<headLength]))
        let head = read(headLines)
        var headText = kept(headLines, in: [head]).joined(separator: "\n")
        if head.endsInProse { headText = withoutLastWord(headText) }

        let tailLines = lines(String(chars[(headLength + join.count)...]))
        let keptTail = keptIndices(tailLines.count, in: plausible(tailReadings(tailLines)))
        let tailText = keptTail.map { tailLines[$0] }.joined(separator: "\n")
        // The tail's first line is a piece of a line, so its first word may be a piece of a token. When that
        // line is code, the first line kept is a whole one.
        return headText + String(join) + (keptTail.first == 0 ? withoutFirstWord(tailText) : tailText)
    }

    static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    /// Reads `lines` as Markdown does: a block opened by a fence closes only at a fence line of the same mark,
    /// at least as long and with no info string, and everything inside it, other fence lines included, is code.
    /// `open` is the block already open before the first line.
    static func read(_ lines: [Substring], open: Fence? = nil) -> Reading {
        var open = open
        var code: [Bool] = []
        code.reserveCapacity(lines.count)
        for line in lines {
            let fence = Fence(line)
            if let block = open {
                code.append(true)
                if let fence, block.isClosed(by: fence) { open = nil }
            } else if let fence {
                code.append(true)
                open = fence
            } else {
                code.append(false)
            }
        }
        return Reading(code: code, endsOutside: open == nil)
    }

    /// Every way the tail of a cut message could have begun. The middle the hook dropped hides which, so the
    /// tail is read once for each:
    /// - outside every block. A first line that looks like a fence line is read as one, because the cut may
    ///   have fallen at the start of the line or in its indent;
    /// - outside every block, the first line's fence cut short of its real length, so only a longer closer
    ///   ends the block (one reading per longer bare fence of its mark further down);
    /// - outside every block, a first line that looks like an opener (it has an info string) is plain text.
    ///   The cut may have fallen just before a run of marks inside a line of prose (``` for blocks), and
    ///   reading it only as an opener would flip which later fence opens a block and which closes one. A
    ///   first line with no info string is not offered as prose: that would put every tail that begins at a
    ///   real opener in doubt;
    /// - inside a block of unknown mark and length that a later fence line closes. A fence line can close it
    ///   only if no earlier fence line of its mark is as long, since that one would have closed it first. The
    ///   first line does not count as such an earlier line: it may be a run of marks cut from the middle of a
    ///   line of code, and a run longer than the real closer would otherwise rule the closer out.
    static func tailReadings(_ lines: [Substring]) -> [Reading] {
        guard let firstLine = lines.first else { return [] }
        let rest = Array(lines.dropFirst())
        var readings = [read(lines)]

        if let opener = Fence(firstLine) {
            if opener.hasInfo {
                let after = read(rest)
                readings.append(Reading(code: [false] + after.code, endsOutside: after.endsOutside))
            }
            let longer = Set(rest.compactMap { line -> Int? in
                guard let fence = Fence(line), !fence.hasInfo, fence.mark == opener.mark, fence.length > opener.length else { return nil }
                return fence.length
            })
            for length in longer.sorted() {
                let after = read(rest, open: Fence(mark: opener.mark, length: length, hasInfo: false))
                readings.append(Reading(code: [true] + after.code, endsOutside: after.endsOutside))
            }
        }

        var longestBare: [Character: Int] = [:]
        for (index, line) in lines.enumerated() {
            guard let fence = Fence(line), !fence.hasInfo else { continue }
            let longest = longestBare[fence.mark] ?? 0
            if index > 0 { longestBare[fence.mark] = max(longest, fence.length) }
            guard longest < fence.length else { continue }
            let after = read(Array(lines[(index + 1)...]))
            readings.append(Reading(code: Array(repeating: true, count: index + 1) + after.code, endsOutside: after.endsOutside))
        }
        return readings
    }

    /// Messages end in prose far more often than inside a block, so the readings that end outside are the
    /// ones to believe; when none does, all of them are kept in play.
    static func plausible(_ readings: [Reading]) -> [Reading] {
        let outside = readings.filter(\.endsOutside)
        return outside.isEmpty ? readings : outside
    }

    /// The lines no reading calls code: where the readings disagree the line is dropped, never kept.
    static func keptIndices(_ count: Int, in readings: [Reading]) -> [Int] {
        (0..<count).filter { index in !readings.contains { $0.code[index] } }
    }

    static func kept(_ lines: [Substring], in readings: [Reading]) -> [Substring] {
        keptIndices(lines.count, in: readings).map { lines[$0] }
    }

    static func withoutLastWord(_ text: String) -> String {
        guard let space = text.lastIndex(where: \.isWhitespace) else { return "" }
        return String(text[...space])
    }

    static func withoutFirstWord(_ text: String) -> String {
        String(text.drop { !$0.isWhitespace })
    }
}

/// A model's one-line summary of an attention, tied to the attention it was written for.
private struct AttentionSummary: Equatable {
    let text: String
    let matching: Attention
}

/// A model's one-line summary of a finished turn's last message, tied to the tail it was written for.
private struct TurnSummary: Equatable {
    let text: String
    let matching: LastMessageTail
}

extension AgentSession {
    /// The summary for the attention shown now; nil once the attention has changed or been answered.
    var attentionSummary: String? {
        guard let entry = summaryEntry, entry.matching == attention else { return nil }
        return entry.text
    }

    /// Applies only while the session's attention still equals `matching`; true when it was kept.
    @discardableResult
    mutating func setAttentionSummary(_ text: String, matching: Attention) -> Bool {
        guard !text.isEmpty, attention == matching else { return false }
        summaryEntry = AttentionSummary(text: text, matching: matching)
        return true
    }

    /// The summary of the last message, while the session is still waiting on it and that message stands.
    var turnSummary: String? {
        guard phase == .yourTurn, let entry = turnSummaryEntry, entry.matching == lastMessageTail else { return nil }
        return entry.text
    }

    /// Applies only while the session is finished and its last message is still `matching`; true when kept.
    @discardableResult
    mutating func setTurnSummary(_ text: String, matching: LastMessageTail) -> Bool {
        guard !text.isEmpty, phase == .yourTurn, lastMessageTail == matching else { return false }
        turnSummaryEntry = TurnSummary(text: text, matching: matching)
        return true
    }

    mutating func clearSmartText() {
        smartTitle = nil
        summaryEntry = nil
        turnSummaryEntry = nil
    }
}

// MARK: - Titles

struct SessionTitle: Equatable {
    let text: String
    let isShortened: Bool
}

extension AgentSession {
    static let titleLimit = 80

    /// session_title -> found title -> smart title -> Codex's generated title -> headline of the first prompt -> nil.
    /// The folder never leads; the view renders `nil` as "New session".
    var displayTitle: String? { projectedTitle?.text }

    var projectedTitle: SessionTitle? {
        for candidate in [title, foundTitle, smartTitle, generatedTitle] {
            guard let candidate else { continue }
            let title = Self.clean(candidate)
            if !title.isEmpty {
                let shortened = title.count > Self.titleLimit
                return SessionTitle(text: shortened ? Self.shortenTitle(title) : title, isShortened: shortened)
            }
        }
        return Headline.project(firstPrompt)
    }

    private static func shortenTitle(_ title: String) -> String {
        let cutoff = title.index(title.startIndex, offsetBy: titleLimit - 1)
        var head = title[..<cutoff]
        // Prefer a whole word when it costs no more than a quarter of the title budget.
        if title[cutoff] != " ", let space = head.suffix(titleLimit / 4).lastIndex(of: " ") {
            head = head[..<space]
        }
        return head + "…"
    }

    /// "atlas", or "~/Projects" when cwd is the home directory or a direct child of it. Only home is
    /// ever a bare "~": a directory literally named `~` elsewhere gets its full path.
    func location(home: String = NSHomeDirectory()) -> String {
        Self.location(of: cwd, home: home)
    }

    /// `location(home:)` for any path, such as a linked worktree's root.
    static func location(of path: String, home: String = NSHomeDirectory()) -> String {
        guard !path.isEmpty else { return "session" }
        let dir = trimmed(path), base = trimmed(home)
        if dir == base { return "~" }
        let last = (dir as NSString).lastPathComponent
        if last == "~", (dir as NSString).deletingLastPathComponent != base { return dir }
        return (dir as NSString).deletingLastPathComponent == base ? "~/\(last)" : last
    }

    fileprivate static func trimmed(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

/// A one-line title made from a prompt.
enum Headline {
    static let limit = 60
    private static let openers = ["please", "can you", "could you"]

    static func make(_ prompt: String?) -> String? { project(prompt)?.text }

    static func project(_ prompt: String?) -> SessionTitle? {
        guard let prompt else { return nil }
        var text = prompt.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while let rest = stripOpener(text) { text = rest }
        guard let first = text.first else { return nil }
        text = first.uppercased() + text.dropFirst()
        let shortened = text.count > limit
        return SessionTitle(text: shortened ? cut(text) : text, isShortened: shortened)
    }

    /// Drops one leading opener when it is a whole word, with a trailing comma or space.
    private static func stripOpener(_ text: String) -> String? {
        let lower = text.lowercased()
        for opener in openers where lower.hasPrefix(opener) {
            let rest = text.dropFirst(opener.count)
            guard rest.isEmpty || rest.first == "," || rest.first == " " else { continue }
            return String(rest.drop { $0 == "," || $0 == " " })
        }
        return nil
    }

    /// At most `limit` characters including the ellipsis, cut at a word boundary.
    private static func cut(_ text: String) -> String {
        var head = String(text.prefix(limit - 1))
        let splitsWord = text[text.index(text.startIndex, offsetBy: limit - 1)] != " "
        if splitsWord, let space = head.lastIndex(of: " ") { head = String(head[..<space]) }
        while let last = head.last, last == " " || ",;:-".contains(last) { head.removeLast() }
        return head + "…"
    }
}

enum SessionLabels {
    /// What a row shows after its title, each piece only when it varies.
    struct Meta: Equatable {
        var folder: String?
        var branch: String?
        var agent: String?
        var distinguishesFolder = false
        /// A shorter `folder` for a row too narrow to draw it whole; unique among the rows.
        var compactFolder: String?
        /// `#27`, `#27 draft` or `#27, #211 +2`, then `· Checks failed` or another verdict when there is one.
        var pullRequest: String?
        /// `pullRequest` without the verdict, which a line too narrow for both keeps.
        var pullRequestNumber: String?

        var parts: [String] { [folder, branch, pullRequest, agent].compactMap { $0 } }
    }

    static let placeholder = "New session"

    /// id -> title. Untitled rows have no entry (the view shows "New session"), unless they
    /// collide, in which case they are told apart like titled ones.
    static func titles(_ sessions: [AgentSession]) -> [String: String] {
        var result: [String: String] = [:]
        for group in Dictionary(grouping: sessions, by: { $0.displayTitle ?? "" }).values {
            guard group.count > 1 else {
                for s in group { result[s.id] = s.displayTitle }
                continue
            }
            let suffixes = titleSuffixes(group.map { ($0.id, $0.tty) })
            for s in group {
                guard let suffix = suffixes[s.id] else { continue }
                result[s.id] = "\(s.displayTitle ?? placeholder) · \(suffix)"
            }
        }
        return result
    }

    /// id -> the meta pieces to show beside the title.
    static func meta(_ sessions: [AgentSession], home: String = NSHomeDirectory()) -> [String: Meta] {
        let paths = sessions.map(labelPath)
        // A linked worktree's name is what the owner asked to see, so it never counts toward, or
        // hides behind, the folder most rows share.
        let common = commonFolder(zip(sessions, paths).filter { !isLinked($0.0) && !$0.1.isEmpty }.map(\.1))
        let folders = Dictionary(paths.filter { !$0.isEmpty }.map {
            ($0, AgentSession.location(of: $0, home: home))
        }, uniquingKeysWith: { first, _ in first })
        let suffixes = distinguishingFolders(folders, home: AgentSession.trimmed(home))
        let mixedAgents = Set(sessions.map(\.agent)).count > 1
        var result: [String: Meta] = [:]
        for (s, path) in zip(sessions, paths) {
            let suffix = suffixes[path]
            let linked = isLinked(s) && !path.isEmpty
            let pulls = s.pullRequestSummary
            result[s.id] = Meta(folder: suffix?.full ?? (path == common && !linked ? nil : folders[path]),
                                branch: branchLabel(s), agent: mixedAgents ? s.agent : nil,
                                distinguishesFolder: suffix != nil || linked, compactFolder: suffix?.compact,
                                pullRequest: pulls?.labelWithChecks,
                                pullRequestNumber: pulls?.label)
        }
        return result
    }

    private static func isLinked(_ s: AgentSession) -> Bool { s.checkout?.isLinked == true }

    /// A linked worktree is labelled by its own root, wherever in it the session sits; every
    /// other session by its working directory.
    private static func labelPath(_ s: AgentSession) -> String {
        AgentSession.trimmed(s.checkout.flatMap { $0.isLinked ? $0.path : nil } ?? s.cwd)
    }

    /// The detached label, else the branch; `main` and `master` only when they have a pull request.
    private static func branchLabel(_ s: AgentSession) -> String? {
        if let head = s.checkout?.head, case .detached = head { return head.label }
        guard let branch = s.branch, !branch.isEmpty else { return nil }
        return (branch == "main" || branch == "master") && s.pullRequest == nil ? nil : branch
    }

    /// The label that tells a path from the others sharing its folder name, and the shorter form
    /// of it (`first/…/last`) for a row too narrow to draw it whole.
    private struct Distinguished {
        var full: String
        var compact: String?
    }

    private static func distinguishingFolders(_ folders: [String: String], home: String) -> [String: Distinguished] {
        let groups = Dictionary(grouping: folders, by: \.value)
        let reserved = Set(folders.values)
        var labels: [String: String] = [:]
        // Paths sharing a label are never home or its children: those labels (`~`, `~/x`) belong to one path.
        for (_, entries) in groups where entries.count > 1 {
            let group = entries.map(\.key)
            let components = group.map { $0.split(separator: "/") }
            for (index, path) in group.enumerated() {
                let parts = components[index]
                let suffix = (0..<parts.count).lazy.map { parts.suffix($0 + 1) }.first { suffix in
                    !reserved.contains(suffix.joined(separator: "/")) && !components.indices.contains { other in
                        other != index && components[other].suffix(suffix.count).elementsEqual(suffix)
                    }
                }
                let whole = tilde(path, home: home)
                labels[path] = suffix?.joined(separator: "/") ?? (reserved.contains(whole) ? "./\(whole)" : whole)
            }
        }
        // A shorter form is offered only when no other row would draw the same text.
        let compacts = labels.compactMapValues(compact)
        let drawn = Dictionary(grouping: labels, by: { compacts[$0.key] ?? $0.value }).mapValues(\.count)
        return labels.reduce(into: [:]) { result, entry in
            result[entry.key] = Distinguished(full: entry.value,
                                              compact: compacts[entry.key].flatMap { drawn[$0] == 1 ? $0 : nil })
        }
    }

    /// `~/x/app` for a path under `home`, else the path itself.
    private static func tilde(_ path: String, home: String) -> String {
        guard home != "/", path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// `first/…/last` when a label has three or more components, keeping a leading slash.
    private static func compact(_ label: String) -> String? {
        let parts = label.split(separator: "/")
        guard parts.count >= 3, let first = parts.first, let last = parts.last else { return nil }
        return (label.hasPrefix("/") ? "/" : "") + "\(first)/…/\(last)"
    }

    /// The folder most rows share: at least two rows have it and it has strictly the most.
    static func commonFolder(_ folders: [String]) -> String? {
        let counts = Dictionary(grouping: folders, by: { $0 }).mapValues(\.count)
        guard let top = counts.max(by: { $0.value < $1.value }), top.value >= 2 else { return nil }
        return counts.values.filter { $0 == top.value }.count == 1 ? top.key : nil
    }

    /// A unique terminal, else four characters of the id, extended only when peers share that prefix.
    static func titleSuffixes(_ group: [(id: String, tty: String?)]) -> [String: String] {
        let terminals = group.compactMap(\.tty).filter { !$0.isEmpty && !$0.allSatisfy { $0 == "?" } }
        let ttyCounts = Dictionary(grouping: terminals, by: { $0 }).mapValues(\.count)
        return group.reduce(into: [:]) { result, row in
            if let tty = row.tty, ttyCounts[tty] == 1 {
                result[row.id] = tty
                return
            }
            let others = group.filter { $0.id != row.id }
            var n = 4
            while n < row.id.count, others.contains(where: { $0.id.prefix(n) == row.id.prefix(n) }) { n += 1 }
            result[row.id] = String(row.id.prefix(n))
        }
    }
}
