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
    private(set) var liveHookAgents: Set<HookAgent> = []
    /// Incremented whenever a live session is added, removed, or reset to a new session lifetime.
    private(set) var lifecycleGeneration: UInt64 = 0
    /// Incremented whenever any live session's terminal routing evidence, directory, origin, or pin changes.
    private(set) var routingRevision: UInt64 = 0
    @ObservationIgnored private var sessionRoutingRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var hookReceiptRevisions: [HookAgent: Int] = [:]

    /// Called after a live event moves a session to a new phase.
    @ObservationIgnored var onTransition: ((AgentSession, Phase) -> Void)?
    /// Called at the end of a live event (never during replay) with the session as it now stands and the
    /// hook event's name. Smart text is the only user.
    @ObservationIgnored var onLiveEvent: ((AgentSession, _ hookEvent: String) -> Void)?
    /// Called when a live (not replayed) event stores a session the store did not have. The first-run
    /// guide uses it to know a first session arrived.
    @ObservationIgnored var onAdd: ((AgentSession) -> Void)?
    /// Called once an `ingest` has finished (after `onAdd`) in which an agent sent its first live event.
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
    @ObservationIgnored private var timer: Timer?
    /// Replayed from the spool and not yet confirmed by a live event.
    @ObservationIgnored private var restored: Set<String> = []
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
    @ObservationIgnored var branchLookup: ((String) -> String?)?
    /// Called after each checkout sweep has been applied; the pull request watcher decides what to do.
    @ObservationIgnored var onCheckoutSweep: (() -> Void)?
    @ObservationIgnored private var headCache = Git.HeadCache()
    @ObservationIgnored private var checkoutSweeping = false
    /// Open pull requests by head branch, per repository (`Git.Checkout.repository`).
    @ObservationIgnored private var pullRequests: [String: [String: PullRequest]] = [:]
    @ObservationIgnored private var branchRequests: [String: UUID] = [:]
    /// Identifies a live row even when its session ID is reused.
    @ObservationIgnored private var sessionContexts: [String: UUID] = [:]
    @ObservationIgnored private var titleApplied: [String: Int] = [:]
    @ObservationIgnored private var metadataRevision = 0
    @ObservationIgnored private var modelRevision: [String: Int] = [:]
    @ObservationIgnored private var originatorRevision: [String: Int] = [:]
    @ObservationIgnored private var pendingDetails: [String: Int] = [:]

    /// The clock for how long an ended session's attention stays recoverable; a test replaces it.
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
         metadataDelivery: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.metadataWork = metadataWork
        self.metadataDelivery = metadataDelivery
    }

    /// Subagents running across all live sessions.
    var runningSubagentTotal: Int {
        sessions.values.reduce(0) { $0 + $1.runningSubagentCount }
    }

    var ordered: [AgentSession] {
        sessions.values.sorted {
            ($0.phase.rank, $0.startedAt, $0.id) < ($1.phase.rank, $1.startedAt, $1.id)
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
        defer {
            if receiptArrived {
                receiptArrived = false
                onReceipt?()
            }
        }
        guard let ev = envelope["event"] as? [String: Any],
              let id = ev["session_id"] as? String, !id.isEmpty,
              let name = ev["hook_event_name"] as? String, !name.isEmpty
        else { return }
        let ts = Date(timeIntervalSince1970: (envelope["ts"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970)

        if let ended = endedSessions[id], ts < ended.at { return }
        if name == "SessionEnd" {
            if let session = sessions[id], ts < session.lastSessionStartAt { return }
            let suspended = replay || restored.contains(id) ? nil : sessions[id]?.suspendAttention(after: ts)
            endedSessions[id] = EndedSession(at: ts, suspended: suspended,
                                            suspendedUntil: clock().addingTimeInterval(EndedSession.attentionLifetime))
            dismissed.remove(id)
            runningDismissed.remove(id)
            dismissedProcess[id] = nil
            remove(id)
            if !replay { recordHookReceipt(envelope) }
            return
        }
        if dismissed.contains(id) {
            guard Self.reviving.contains(name) else {
                // The hook spools every event; keep a restart from bringing the session back.
                if let f = Paths.spoolFile(id) { try? FileManager.default.removeItem(at: f) }
                return
            }
            dismissed.remove(id)
            runningDismissed.remove(id)
            dismissedProcess[id] = nil
        }

        let previous = sessions[id]
        let isNew = previous == nil
        var s = previous ?? AgentSession(id: id, at: ts, followingEnd: endedSessions[id]?.at)
        let oldSessionStartAt = s.lastSessionStartAt
        let oldRouteSnapshot = isNew ? nil : RouteSnapshot(s, pin: tuiPins[id])
        // Sticky: a session the classifier command started stays one, whichever event says so first.
        if envelope["classifier"] as? Bool == true { s.classifierRun = true }
        let suspended = replay ? nil : attentionAtResume(id: id, event: name, fields: ev, at: ts, session: s)
        if ts < s.updatedAt {
            let old = s.phase
            let applied = s.applyOvertakenAttention(name, ev, at: ts)
            if name == "UserPromptSubmit" { s.noteLatePrompt(ev, at: ts) }
            let recoveredAttention = suspended.map { s.restoreAttention($0, after: ts) } ?? false
            guard applied != .ignored || recoveredAttention else { return }
            if !replay, applied == .applied || recoveredAttention { recordHookReceipt(envelope) }
            if isNew || s.lastSessionStartAt != oldSessionStartAt {
                lifecycleGeneration &+= 1
                bumpRoutingRevision(for: id)
            } else if RouteSnapshot(s, pin: tuiPins[id]) != oldRouteSnapshot {
                bumpRoutingRevision(for: id)
            }
            sessions[id] = s
            if !replay, !recoveredAttention, !restored.contains(id), old != s.phase { onTransition?(s, old) }
            return
        }
        metadataRevision += 1
        let revision = metadataRevision
        let old = s.phase
        let oldCwd = s.cwd
        let oldProcessStart = pidStarts[id]

        // The shared Codex daemon reports its own pid and no tty; that never replaces a TUI a sweep bound.
        let hookTTY = (envelope["tty"] as? String) ?? ""
        if !hookTTY.isEmpty {
            let real = !hookTTY.allSatisfy { $0 == "?" }
            if real || !s.tuiBound { s.tty = hookTTY }
            if real { s.tuiBound = false }
        }
        if let agent = envelope["agent"] as? String { s.agent = agent }
        if !s.tuiBound {
            if let pid = (envelope["pid"] as? NSNumber)?.int32Value, pid > 0 {
                s.pid = pid
                // Older hooks send no start time; such a pid is judged by existing alone, as before.
                pidStarts[id] = (envelope["pid_started"] as? NSNumber)?.doubleValue
            }
            s.routeEvidence = Self.directRouteEvidence(from: envelope, agent: s.agent)
        }
        if let env = envelope["env"] as? [String: String], !env.isEmpty { s.env = env }

        s.apply(name, ev, at: ts)
        if replay, name == "Stop", AgentSession.agentID(ev) == nil { s.holdRestoredMainShells(stoppedAt: ts, now: clock()) }
        let recoveredAttention = suspended.map { s.restoreAttention($0, after: ts) } ?? false

        if s.cwd != oldCwd {
            s.branch = nil
            s.checkout = nil
            s.pullRequest = nil
        }
        let refreshBranch = s.cwd != oldCwd || name == "SessionStart" || name == "Stop"
        let refreshTitle = replay || ["SessionStart", "UserPromptSubmit", "Stop"].contains(name)
        let processReplaced = (name == "SessionStart" || name == "UserPromptSubmit") && AgentSession.agentID(ev) == nil &&
            replacesClaudeProcess(previous, with: s, event: name, previousStart: oldProcessStart)
        if previous?.agent != s.agent || sessionContexts[id] == nil || processReplaced {
            s.markedForFollowUp = false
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
        sessions[id] = s
        if replay {
            restored.insert(id)
        } else {
            restored.remove(id)
            recordHookReceipt(envelope)
        }
        refreshMetadata(s, revision: revision, branch: refreshBranch, title: refreshTitle,
                        transcriptPath: ev["transcript_path"] as? String)
        if !replay, isNew { onAdd?(s) }
        if !replay, !recoveredAttention, old != s.phase { onTransition?(s, old) }
        if !replay { onLiveEvent?(s, name) }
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
    /// its `permission_prompt` notification raises the row again. A change of phase is reported so the
    /// phone and peek follow it; leaving attention for working is no moment that sounds or peeks.
    func permissionAnswered(sessionID: String, agentID: String?, transcriptPath: String?, tool: String) {
        guard var s = sessions[sessionID] else { return }
        let old = s.phase
        guard s.dropAnsweredPermission(from: agentID, transcriptPath: transcriptPath, tool: tool, at: clock())
        else { return }
        sessions[sessionID] = s
        if old != s.phase, !restored.contains(sessionID) { onTransition?(s, old) }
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

    /// Keep following live hooks while a newer lifetime's SessionStart is still in flight.
    private func attentionAtResume(id: String, event: String, fields: [String: Any], at ts: Date,
                                   session: AgentSession) -> AgentSession.SuspendedAttention? {
        guard var ended = endedSessions[id] else { return nil }
        if clock() >= ended.suspendedUntil { ended.suspended = nil }
        if event == "SessionStart", fields["source"] as? String != "compact", ts >= session.lastSessionStartAt {
            endedSessions[id] = nil
            return ended.suspended
        }
        ended.suspended?.observe(event, fields, at: ts)
        endedSessions[id] = ended
        return nil
    }

    private func recordHookReceipt(_ envelope: [String: Any]) {
        guard envelope["synthetic"] as? Bool != true,
              let name = envelope["agent"] as? String, let agent = HookAgent(rawValue: name) else { return }
        hookReceiptRevisions[agent, default: 0] += 1
        if !liveHookAgents.contains(agent) {
            liveHookAgents.insert(agent)
            receiptArrived = true
        }
    }

    func hookReceiptRevision(for agent: HookAgent) -> Int { hookReceiptRevisions[agent] ?? 0 }

    /// Keep an event that arrived while the hook command was running.
    func resetHookReceipt(for agent: HookAgent, ifUnchangedSince revision: Int) {
        guard hookReceiptRevision(for: agent) == revision, liveHookAgents.contains(agent) else { return }
        liveHookAgents.remove(agent)
    }

    private func refreshMetadata(_ session: AgentSession, revision: Int, branch: Bool, title: Bool, transcriptPath: String?) {
        let id = session.id, cwd = session.cwd, agent = session.agent
        let branchToken = branch ? branchRequests[id] : nil
        let titleContext = sessionContexts[id]
        let lookup = title ? titleLookup : nil
        let generatedLookup = title ? generatedTitleLookup : nil
        let details = title ? detailsLookup : nil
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
                current.pullRequest = self.pullRequest(for: current)
                if current.branch != self.sessions[id]?.branch || current.checkout != self.sessions[id]?.checkout ||
                    current.recordedBranch != self.sessions[id]?.recordedBranch ||
                    current.pullRequest != self.sessions[id]?.pullRequest ||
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
        refreshMetadata(session, revision: metadataRevision, branch: false, title: true, transcriptPath: nil)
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

    func loadSpool() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.spool, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            // Safe to run again once sessions are live (Try Again after a failed bind): a file no newer
            // than what the session already holds is the same event, and replaying it would only mark
            // the row restored.
            if let id = (obj["event"] as? [String: Any])?["session_id"] as? String, let known = sessions[id],
               let ts = (obj["ts"] as? NSNumber)?.doubleValue, Date(timeIntervalSince1970: ts) <= known.updatedAt { continue }
            ingest(obj, replay: true)
        }
        prune()
    }

    func startHousekeeping() {
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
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
            current.pullRequest = pullRequest(for: current)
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
        return pullRequests[checkout.repository]?[branch]
    }

    /// Stores a repository's open pull requests by head branch, or drops them when `byBranch` is nil
    /// (gh failed, the switch went off, or no session is left there), and re-derives every session's.
    func setPullRequests(_ byBranch: [String: PullRequest]?, forRepository repository: String) {
        pullRequests[repository] = byBranch
        for (id, session) in sessions {
            var current = session
            current.pullRequest = pullRequest(for: current)
            if current != session { sessions[id] = current }
        }
    }

    /// The events that bring a removed session back: the user has used it again.
    private static let reviving: Set<String> = ["UserPromptSubmit", "SessionStart", "PreToolUse"]

    /// The user removes a session. It stays hidden, whatever else it reports, until it is used again.
    func dismiss(_ id: String) {
        guard let session = sessions[id] else { return }
        dismissed.insert(id)
        // Its process was alive when it was last pruned; `prune` lets it go once that ends.
        if session.agent == "claude", session.pid > 0 {
            runningDismissed.insert(id)
            dismissedProcess[id] = (session.pid, pidStarts[id])
        }
        remove(id)
    }

    /// Codex hooks run in a shared daemon that outlives every TUI, so its pid says nothing about
    /// a thread. Looks for each such thread's TUI in one read of the process table, off the main
    /// thread. The first match is pinned (pid and start time); after that the session lives while
    /// that process does, and goes after `Liveness.tuiMissLimit` sweeps in a row that miss it (see
    /// `Liveness.tuiGone`). Silent: no sound, no peek.
    func sweepCodexTerminals(now: Date = Date()) {
        guard !sweeping else { return }
        let tracked = sessions.values.filter(Liveness.tracksTUI)
        let threads = codexThreads
        guard !tracked.isEmpty || threads != nil else { return }
        let probes = tracked.map {
            CodexTerminals.Probe(id: $0.id, cwd: $0.tuiCwd, alsoIn: $0.otherTuiCwds, origin: $0.origin, pinned: tuiPins[$0.id],
                                 fresh: !tuiSwept.contains($0.id) && isFresh($0, now: now), creator: tuiCreators[$0.id])
        }
        let stamps = Dictionary(uniqueKeysWithValues: tracked.map { ($0.id, $0.updatedAt) })
        let taken = Set(sessions.keys.map { $0.lowercased() }).union(dismissed.map { $0.lowercased() })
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
            guard let s = sessions[id], s.updatedAt == stamp, let verdict = swept.verdicts[id],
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
        for item in found {
            let id = item.record.id, proc = item.proc
            // `found` was read before this sweep's own matches were noted, so check again.
            guard sessions[id] == nil, !dismissed.contains(id), !discovered.contains(proc.identity) else { continue }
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
            tuiPins[id] = proc.identity
            bumpRoutingRevision(for: id)
            tuiSwept.insert(id)
            discovered.insert(proc.identity)
            sessionContexts[id] = UUID()
            branchRequests[id] = UUID()
            refreshMetadata(s, revision: metadataRevision, branch: true, title: true, transcriptPath: nil)
        }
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
        endedSessions = endedSessions.filter { now.timeIntervalSince($0.value.at) <= Liveness.idleExpiry }
        for id in endedSessions.keys where endedSessions[id]?.suspended != nil {
            if let expires = endedSessions[id]?.suspendedUntil, now >= expires { endedSessions[id]?.suspended = nil }
        }
        for (id, s) in sessions where Liveness.isGone(s, restored: restored.contains(id), now: now, alive: alive,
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
        expireSubagents(now: now)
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
    /// sounds nor peeks.
    private func expireSubagents(now: Date) {
        for (id, s) in sessions where !s.subagents.isEmpty {
            var next = s
            guard next.expireSubagents(now: now) else { continue }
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

    func remove(_ id: String) {
        let existed = sessions[id] != nil
        sessions[id] = nil
        if existed {
            lifecycleGeneration &+= 1
            routingRevision &+= 1
        }
        sessionRoutingRevisions[id] = nil
        restored.remove(id)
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
        if let f = Paths.spoolFile(id) { try? FileManager.default.removeItem(at: f) }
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
