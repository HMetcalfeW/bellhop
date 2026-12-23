import BellhopSupport
import Foundation
import Observation

// Which open sessions still run on settings that changed, which of them may be restarted now, and the
// state of each restart. Pure rules, a tracker of the changes and the model the Agents page reads.
// Nothing here signals a process, opens a terminal or reads the session store: the stop, the resume,
// the preflight and the store's rows come in through the seams of `SessionRestartModel`.

// MARK: - Rules

enum RestartRules {
    /// A row that changed less than this ago may still have an event in flight.
    static let quietWindow: TimeInterval = 2

    /// The harness whose settings a session's agent reads; nil for an agent with no Agents page.
    static func harness(of agent: String) -> AgentHarness? {
        switch AgentID(rawValue: agent) {
        case .claude: .claude
        case .codex: .codex
        default: nil
        }
    }

    /// When the session's process started: the clock a settings read is compared with. Without a
    /// record the session's first event stands in, which is later, so it errs toward "not stale".
    static func processStart(of session: AgentSession, context: RestartContext?) -> Date {
        context?.processStart ?? session.startedAt
    }

    /// Whether the session read its settings before `change` was written. Equal is not stale: a
    /// process that started in the same instant as the result read the new files.
    static func isStale(_ session: AgentSession, by change: SettingsChange, context: RestartContext?) -> Bool {
        guard harness(of: session.agent) == change.harness else { return false }
        if let folder = change.exempt, isInside(session.cwd, folder) { return false }
        return processStart(of: session, context: context) < change.at
    }

    /// Whether `path` is `folder` or below it. A sibling that shares a name prefix is not.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        let root = trimmed(folder)
        guard !root.isEmpty else { return false }
        let p = trimmed(path)
        return p == root || p.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private static func trimmed(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Whether one session may be restarted now. It runs at the render, at the click and again just
    /// before the signal, so the three never disagree about what idle means. `otherRestart` is true
    /// while a different session's restart is stopping or resuming. `canResume` is the descriptor's
    /// answer, a seam so a test can stand in for an agent that cannot resume.
    static func verdict(_ s: AgentSession, now: Date, context: RestartContext?, otherRestart: Bool = false,
                        canResume: (AgentID) -> Bool = { $0.support(.resume).isAvailable }) -> Verdict {
        if otherRestart { return .busy(.otherRestart) }
        let agent = AgentID(rawValue: s.agent)
        guard agent == .claude || agent == .codex, canResume(agent) else { return .unavailable(.unsupportedAgent) }
        if agent == .codex {
            if s.origin == .vscode { return .unavailable(.editor) }
            // A Codex thread driven in a TUI has no terminal of its own while the shared daemon runs its
            // hooks, so a missing tty says nothing about it; its origin does.
            guard isCodexCLI(s) else { return .unavailable(.noTerminal) }
        } else if !s.hasTerminal {
            return .unavailable(.noTerminal)
        }
        // Without the store's record of the process nothing can prove which process is the session's.
        guard let context, hasVerifiableProcess(s, context: context) else { return .unavailable(.unverifiable) }
        return idleVerdict(s, now: now)
    }

    /// Claude's own process needs a pid and the start the hook recorded with it. A Codex TUI is found
    /// by the stop engine from the process table, so it needs no recorded pid here.
    private static func hasVerifiableProcess(_ s: AgentSession, context: RestartContext) -> Bool {
        guard AgentID(rawValue: s.agent) == .claude else { return true }
        return (context.pid > 0 || s.pid > 0) && context.recordedStart != nil
    }

    /// An interactive Codex CLI thread: not an editor's, and not `codex exec`, which shares the CLI origin.
    private static func isCodexCLI(_ s: AgentSession) -> Bool {
        guard s.origin == .cli else { return false }
        let originator = s.originator?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return !(originator.hasPrefix("codex_exec") || originator.hasPrefix("codex-exec"))
    }

    /// Whether the store still ties the process the stop resolved to this session, right now: it is not
    /// one a sweep says moved on to another thread or belongs to another row, it is the row's pin when
    /// there is one, and it is the row's recorded pid, start and terminal when the row has them (every
    /// Claude row, and a Codex row bound to its TUI). The stop read the process table off the main
    /// thread, so the store may have learned something since.
    static func ownsProcess(_ target: StopTarget, of s: AgentSession, context: RestartContext?) -> Bool {
        guard let context else { return false }
        func isTarget(_ id: CodexTerminals.Identity) -> Bool {
            id.pid == target.pid && abs(id.started.timeIntervalSince(target.started)) <= Liveness.startTolerance
        }
        if context.jumpHints.movedOn.contains(where: isTarget) || context.jumpHints.occupied.contains(where: isTarget) {
            return false
        }
        if let pin = context.pin, !isTarget(pin) { return false }
        let rowTTY = SessionStop.ttyName(context.tty ?? s.tty ?? "")
        let sameTTY = rowTTY != nil && rowTTY == SessionStop.ttyName(target.tty)
        switch AgentID(rawValue: s.agent) {
        case .claude:
            guard let start = context.recordedStart else { return false }
            return (context.pid > 0 ? context.pid : s.pid) == target.pid && sameTTY
                && abs(start.timeIntervalSince(target.started)) <= Liveness.startTolerance
        case .codex:
            return s.tuiBound ? context.pin != nil && s.pid == target.pid && sameTTY : true
        default:
            return false
        }
    }

    /// The idle rows of the table. Each one names why, and the order puts the most specific first.
    private static func idleVerdict(_ s: AgentSession, now: Date) -> Verdict {
        if s.attention != nil || s.phase == .attention { return .busy(.needsYou) }
        if !s.awaitedAgentCalls.isEmpty { return .busy(.working) }
        let subagents = s.runningSubagentCount
        if subagents > 0 { return .busy(.subagents(subagents)) }
        if s.runningShellCount + s.resumingSubagentCount + s.resumingMainShellCount > 0 { return .busy(.background) }
        if s.phase == .error { return .busy(.failedTurn) }
        guard s.phase == .idle || s.phase == .yourTurn else { return .busy(.working) }
        if now.timeIntervalSince(s.updatedAt) < quietWindow { return .busy(.justChanged) }
        return .ready
    }
}

// MARK: - Stale changes

/// The settings writes that open sessions may not have picked up. It keeps each change's label and
/// time and never a value, and lives in memory only.
struct StaleTracker: Equatable {
    private(set) var changes: [SettingsChange] = []

    init(changes: [SettingsChange] = []) { self.changes = changes }

    /// Turns a write's result into at most one change and keeps it. `at` is when the result arrived.
    @discardableResult
    mutating func record(_ request: HarnessWriteRequest, _ result: HarnessWriteResult, at: Date) -> SettingsChange? {
        guard let change = Self.change(for: request, result, at: at) else { return nil }
        changes.append(change)
        return change
    }

    static func change(for request: HarnessWriteRequest, _ result: HarnessWriteResult, at: Date) -> SettingsChange? {
        guard let setting = HarnessCatalog.setting(request.id), setting.harness == request.harness else { return nil }
        // An open session already takes these.
        if setting.applies == .live || setting.applies == .reload { return nil }
        switch result.status {
        case "ok":
            // The page's own "Already set.": the file did not change.
            if let version = result.version, version == request.version { return nil }
            return SettingsChange(harness: request.harness, label: setting.label, at: at, exempt: nil)
        case "overridden":
            // A project or local file keeps its own value in that folder; the other layers hide the
            // write everywhere, and the page already says so.
            guard result.overriddenBy == .project || result.overriddenBy == .local,
                  let cwd = request.cwd, !cwd.isEmpty else { return nil }
            return SettingsChange(harness: request.harness, label: setting.label, at: at, exempt: cwd)
        default:
            return nil
        }
    }

    /// The labels of the changes this session predates, each once, in the order they were written.
    func labels(for session: AgentSession, context: RestartContext?) -> [String] {
        var labels: [String] = []
        for change in changes where RestartRules.isStale(session, by: change, context: context) {
            if !labels.contains(change.label) { labels.append(change.label) }
        }
        return labels
    }

    /// Drops the changes no open session predates. A restarted session started after them, so it
    /// leaves the list by itself; this only frees the record.
    mutating func retire(_ sessions: [AgentSession], context: (String) -> RestartContext?) {
        changes.removeAll { change in
            !sessions.contains { RestartRules.isStale($0, by: change, context: context($0.id)) }
        }
    }
}

// MARK: - Rows

/// One line of the restart list, with everything the page draws: the session's own facts while it is
/// in the store, the captured ones once it has left.
struct SessionRestartRow: Identifiable, Equatable {
    let id: String
    var harness: AgentHarness
    /// "Claude Code", "Codex CLI": the first words of the row's second line.
    var harnessLabel: String
    var cwd: String
    var projectedTitle: SessionTitle?
    var title: String? { projectedTitle?.text }
    var tty: String?
    var titleSuffix: String?
    /// The settings the session predates ("Model"), each once.
    var labels: [String]
    /// The session's phase, for "Idle" or "Your turn"; the captured one when it has left the store.
    var phase: Phase
    /// Whether the store still lists the session.
    var isOpen: Bool
    var verdict: Verdict
    /// Nil until the owner clicks Restart.
    var progress: RestartProgress?
}

/// What the choice page says after a write: how many open sessions still run on the old settings.
struct SessionRestartNotice: Equatable {
    var count: Int
    var labels: [String]
}

// MARK: - Model

@Observable
final class SessionRestartModel {
    /// Asks, in the same turn as the signal and with the process the stop resolved, whether the session
    /// is still idle, unchanged and still that process's.
    typealias Recheck = (StopTarget) -> Bool

    /// What the owner has done to one session, with the facts the row needs after the store drops it.
    private struct Attempt {
        var held: Held
        var progress: RestartProgress
        /// Which resume is under way, so the answer of one that was given up on is ignored.
        var resumeToken = 0
    }

    /// How long a resume may take before the row stops waiting for it. `JumpIO.run` has no timeout of
    /// its own, and a hung `osascript` would otherwise leave the row undismissable and block every other.
    static let resumeTimeout: TimeInterval = 30

    /// The session as it was at the click. The store removes a row when its process exits, so the
    /// outcome row and a retry of the resume stand on this.
    private struct Held {
        var entry: HistoryEntry
        var harness: AgentHarness
        var harnessLabel: String
        var projectedTitle: SessionTitle?
        var tty: String?
        var titleSuffix: String?
        var labels: [String]
        var phase: Phase
        var startedAt: Date

        init?(_ s: AgentSession, labels: [String]) {
            guard let harness = RestartRules.harness(of: s.agent) else { return nil }
            self.harness = harness
            harnessLabel = s.harnessLabel
            projectedTitle = s.projectedTitle
            tty = SessionRestartModel.titleTerminal(s.tty)
            self.labels = labels
            phase = s.phase
            startedAt = s.startedAt
            entry = HistoryEntry(id: s.id, agent: s.agent, cwd: s.tuiCwd, title: projectedTitle?.text ?? "",
                                 lastActive: s.updatedAt, origin: s.origin, originator: s.originator,
                                 model: s.model, branch: s.branch, checkout: s.checkout)
        }
    }

    private(set) var tracker: StaleTracker
    private var attempts: [String: Attempt] = [:]

    private let stop: (StopRequest, @escaping Recheck, @escaping (StopOutcome) -> Void) -> Void
    private let resume: (HistoryEntry, @escaping (JumpIssue?) -> Void) -> Void
    private let preflight: (AgentSession) -> JumpIssue?
    private let sessions: () -> [AgentSession]
    private let now: () -> Date
    private let contextFor: (String) -> RestartContext?
    private let canResume: (AgentID) -> Bool
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private let log: (String) -> Void
    private var resumeCount = 0

    /// Inert by default: no sessions, nothing stops, nothing resumes. The app installs the live seams.
    init(stop: @escaping (StopRequest, @escaping Recheck, @escaping (StopOutcome) -> Void) -> Void = { _, _, done in
             done(.refused(.unverified))
         },
         resume: @escaping (HistoryEntry, @escaping (JumpIssue?) -> Void) -> Void = { _, done in
             done(.resumeUnsupported)
         },
         preflight: @escaping (AgentSession) -> JumpIssue? = { _ in nil },
         sessions: @escaping () -> [AgentSession] = { [] },
         now: @escaping () -> Date = { Date() },
         contextFor: @escaping (String) -> RestartContext? = { _ in nil },
         canResume: @escaping (AgentID) -> Bool = { $0.support(.resume).isAvailable },
         after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { _, _ in },
         log: @escaping (String) -> Void = { _ in },
         tracker: StaleTracker = StaleTracker()) {
        self.after = after
        self.log = log
        self.stop = stop
        self.resume = resume
        self.preflight = preflight
        self.sessions = sessions
        self.now = now
        self.contextFor = contextFor
        self.canResume = canResume
        self.tracker = tracker
    }

    // MARK: Reading

    /// The id of the restart that is stopping or resuming, if any. Only one runs at a time.
    var runningID: String? {
        attempts.first { $0.value.progress == .stopping || $0.value.progress == .resuming }?.key
    }

    /// The id whose question is open: Restart was clicked and not yet confirmed.
    var confirmingID: String? { attempts.first { $0.value.progress == .confirming }?.key }

    /// Where one session's restart stands; nil when the owner has not started one.
    func progress(for id: String) -> RestartProgress? { attempts[id]?.progress }

    /// Whether one open session may be restarted now. Nil when the store does not list it.
    func verdict(for id: String) -> Verdict? {
        guard let s = sessions().first(where: { $0.id == id }) else { return nil }
        return verdict(of: s)
    }

    private func verdict(of s: AgentSession) -> Verdict {
        let running = runningID
        return RestartRules.verdict(s, now: now(), context: contextFor(s.id),
                                    otherRestart: running != nil && running != s.id, canResume: canResume)
    }

    /// The rows for one harness, or for all of them, derived from the store on every read: a busy
    /// session becomes restartable when it goes idle, and Bellhop never clicks it. A restart that is
    /// running or has an outcome keeps its row after the store drops the session, and the order is by
    /// start so a row keeps its place when that happens.
    func rows(for harness: AgentHarness? = nil) -> [SessionRestartRow] {
        let open = sessions()
        var rows: [SessionRestartRow] = []
        for s in open {
            guard let kind = RestartRules.harness(of: s.agent), harness == nil || kind == harness else { continue }
            let labels = tracker.labels(for: s, context: contextFor(s.id))
            let attempt = attempts[s.id]
            guard !labels.isEmpty || attempt?.progress.keepsRowAfterEnd == true else { continue }
            let projectedTitle = s.projectedTitle
            let tty = Self.titleTerminal(s.tty)
            let held = attempt?.held
            rows.append(SessionRestartRow(
                id: s.id, harness: kind, harnessLabel: s.harnessLabel, cwd: s.tuiCwd,
                projectedTitle: projectedTitle, tty: tty,
                titleSuffix: held?.projectedTitle == projectedTitle && held?.tty == tty ? held?.titleSuffix : nil,
                labels: labels.isEmpty ? attempt?.held.labels ?? [] : labels, phase: s.phase, isOpen: true,
                verdict: verdict(of: s), progress: attempt?.progress))
        }
        let openIDs = Set(open.map(\.id))
        for (id, attempt) in attempts where !openIDs.contains(id) && attempt.progress.keepsRowWhenSessionLeaves {
            guard harness == nil || attempt.held.harness == harness else { continue }
            rows.append(SessionRestartRow(
                id: id, harness: attempt.held.harness, harnessLabel: attempt.held.harnessLabel,
                cwd: attempt.held.entry.cwd, projectedTitle: attempt.held.projectedTitle,
                tty: attempt.held.tty, titleSuffix: attempt.held.titleSuffix, labels: attempt.held.labels,
                phase: attempt.held.phase, isOpen: false, verdict: .unavailable(.unverifiable),
                progress: attempt.progress))
        }
        let started = Dictionary(uniqueKeysWithValues: open.map { ($0.id, $0.startedAt) })
        rows.sort {
            let a = started[$0.id] ?? attempts[$0.id]?.held.startedAt ?? .distantPast
            let b = started[$1.id] ?? attempts[$1.id]?.held.startedAt ?? .distantPast
            return a == b ? $0.id < $1.id : a < b
        }
        Self.distinguishShortenedTitles(in: &rows)
        return rows
    }

    private static func distinguishShortenedTitles(in rows: inout [SessionRestartRow]) {
        // Width can hide the distinguishing words even when the projected titles differ.
        let groups = Dictionary(grouping: rows.indices) { rows[$0].harness }
        for indices in groups.values where indices.count > 1 {
            let shortened = indices.filter { rows[$0].projectedTitle?.isShortened == true }
            guard !shortened.isEmpty else { continue }
            let suffixes = SessionLabels.titleSuffixes(indices.map { (rows[$0].id, rows[$0].tty) })
            var used = Set(indices.compactMap { rows[$0].titleSuffix })
            var number = 1
            for index in shortened where rows[index].titleSuffix == nil {
                let id = rows[index].id
                if let suffix = suffixes[id], suffix.count <= 12,
                   (rows[index].tty == suffix || UUID(uuidString: id) != nil),
                   used.insert(suffix).inserted {
                    rows[index].titleSuffix = suffix
                    continue
                }
                while !used.insert("Session \(number)").inserted { number += 1 }
                rows[index].titleSuffix = "Session \(number)"
            }
        }
    }

    private static func titleTerminal(_ tty: String?) -> String? {
        guard let name = tty.flatMap(SessionStop.ttyName), name.count <= 12 else { return nil }
        return name
    }

    /// The line of the choice page: how many open sessions still run on the old settings, counting
    /// only those that are restartable or will be. Nil when there are none.
    func notice(for harness: AgentHarness) -> SessionRestartNotice? {
        let pending = rows(for: harness).filter { row in
            guard row.isOpen, row.progress == nil else { return false }
            if case .unavailable = row.verdict { return false }
            return true
        }
        guard !pending.isEmpty else { return nil }
        var labels: [String] = []
        for label in pending.flatMap(\.labels) where !labels.contains(label) { labels.append(label) }
        return SessionRestartNotice(count: pending.count, labels: labels)
    }

    // MARK: Recording

    /// A write's result arrived. At most one change is kept, and only the label of the setting.
    func didWrite(_ request: HarnessWriteRequest, _ result: HarnessWriteResult) {
        guard tracker.record(request, result, at: now()) != nil else { return }
        // A session restarted for an earlier change started before this one, so it is stale again.
        attempts = attempts.filter { $0.value.progress != .done }
    }

    /// Settings opened: the outcomes that finished well are old news. Failures stay until retried or
    /// dismissed.
    func settingsDidOpen() {
        attempts = attempts.filter { $0.value.progress != .done }
        tracker.retire(sessions(), context: contextFor)
    }

    // MARK: Actions (a click or an accessibility press; nothing here is called by a key or a timer)

    /// Restart was clicked on a row. Opens the question when the session is idle now; anything else
    /// does nothing, and the row already says why.
    func restart(_ id: String) {
        guard runningID == nil, let s = sessions().first(where: { $0.id == id }),
              attempts[id]?.progress.keepsRowAfterEnd != true,
              verdict(of: s) == .ready,
              var held = Held(s, labels: tracker.labels(for: s, context: contextFor(id))) else { return }
        held.titleSuffix = rows(for: held.harness).first { $0.id == id }?.titleSuffix
        // One question is open at a time.
        attempts = attempts.filter { $0.value.progress != .confirming }
        attempts[id] = Attempt(held: held, progress: .confirming)
    }

    /// The open question was dismissed.
    func cancel() {
        attempts = attempts.filter { $0.value.progress != .confirming }
    }

    /// The question's Restart was clicked: check again, preflight, then stop.
    func confirm() {
        guard runningID == nil, let id = confirmingID, var attempt = attempts[id] else { return }
        guard let s = sessions().first(where: { $0.id == id }) else {
            attempts[id] = nil
            return
        }
        let context = contextFor(id)
        switch RestartRules.verdict(s, now: now(), context: context, canResume: canResume) {
        case .ready: break
        case .busy:
            log(SessionStopLog.refusal(sessionID: id, agent: s.agent, reason: "changed"))
            attempt.progress = .failed(.changed)
            attempts[id] = attempt
            return
        case .unavailable:
            log(SessionStopLog.refusal(sessionID: id, agent: s.agent, reason: "unverified"))
            attempt.progress = .failed(.unverified)
            attempts[id] = attempt
            return
        }
        if let issue = preflight(s) {
            log(SessionStopLog.refusal(sessionID: id, agent: s.agent, reason: "preflight-\(issue)"))
            attempt.progress = .failed(.preflight(issue))
            attempts[id] = attempt
            return
        }
        guard let context else { return }
        attempt.progress = .stopping
        attempts[id] = attempt
        let stamp = s.updatedAt
        stop(Self.request(for: s, context: context), { [weak self] in self?.stillIdle(id, stamp: stamp, target: $0) ?? false }) {
            [weak self] outcome in self?.stopFinished(id, outcome)
        }
    }

    /// Resume once more after a stop that worked and a resume that did not, or after a stop that was
    /// obeyed late, once the session has left. Nothing is stopped.
    func resumeAgain(_ id: String) {
        guard runningID == nil, var attempt = attempts[id],
              attempt.progress.isResumeFailure
                  || (attempt.progress == .failed(.didNotExit) && !sessions().contains { $0.id == id })
        else { return }
        attempt.progress = .resuming
        attempts[id] = attempt
        startResume(id, attempt.held.entry)
    }

    /// Dismiss an outcome row. A running restart cannot be dismissed.
    func dismiss(_ id: String) {
        guard let progress = attempts[id]?.progress, progress != .stopping, progress != .resuming else { return }
        attempts[id] = nil
    }

    // MARK: Steps

    /// The last check before the signal: the same session, the same last event, still idle, and the
    /// store still ties the resolved process to it. The restart itself is not "another restart".
    private func stillIdle(_ id: String, stamp: Date, target: StopTarget) -> Bool {
        guard let s = sessions().first(where: { $0.id == id }), s.updatedAt == stamp else { return false }
        let context = contextFor(id)
        return RestartRules.ownsProcess(target, of: s, context: context)
            && RestartRules.verdict(s, now: now(), context: context, canResume: canResume) == .ready
    }

    private func stopFinished(_ id: String, _ outcome: StopOutcome) {
        // A second answer for the same stop changes nothing.
        guard var attempt = attempts[id], attempt.progress == .stopping else { return }
        switch outcome {
        case .exited, .alreadyGone:
            attempt.progress = .resuming
            attempts[id] = attempt
            startResume(id, attempt.held.entry)
        case .refused(.unverified): fail(id, .unverified)
        case .refused(.changed): fail(id, .changed)
        case .didNotExit: fail(id, .didNotExit)
        case .denied: fail(id, .denied)
        }
    }

    /// Resumes the captured entry, and gives up waiting after `resumeTimeout`: the row then offers
    /// Resume Again and Dismiss, and the late answer of the call it gave up on changes nothing.
    private func startResume(_ id: String, _ entry: HistoryEntry) {
        resumeCount += 1
        let token = resumeCount
        attempts[id]?.resumeToken = token
        resume(entry) { [weak self] issue in
            guard let self, var attempt = attempts[id], attempt.progress == .resuming, attempt.resumeToken == token
            else { return }
            attempt.progress = issue.map { .failed(.resume($0)) } ?? .done
            attempts[id] = attempt
        }
        // Known limit: the call it gives up on may still finish, and a late success followed by Resume Again
        // could open a second Terminal window. The run has no timeout of its own to cancel.
        after(Self.resumeTimeout) { [weak self] in
            guard let self, var attempt = attempts[id], attempt.progress == .resuming, attempt.resumeToken == token
            else { return }
            attempt.progress = .failed(.resume(.terminalLaunchFailed))
            attempts[id] = attempt
        }
    }

    private func fail(_ id: String, _ failure: RestartFailure) {
        attempts[id]?.progress = .failed(failure)
    }

    static func request(for s: AgentSession, context: RestartContext) -> StopRequest {
        let agent = AgentID(rawValue: s.agent)
        return StopRequest(sessionID: s.id, agent: agent, pid: context.pid > 0 ? context.pid : s.pid,
                           pidStart: context.processStart, tty: context.tty ?? s.tty,
                           thread: agent == .codex ? s.id : nil, pin: context.pin, tuiBound: s.tuiBound,
                           hints: context.jumpHints,
                           entrypoint: agent == .claude ? s.env["CLAUDE_CODE_ENTRYPOINT"] : nil)
    }
}

private extension RestartProgress {
    /// An outcome the page keeps showing after the store has dropped the session. The process is gone
    /// or going, so a fresh Restart must not replace it: the way back is to resume or to dismiss.
    var keepsRowAfterEnd: Bool {
        switch self {
        case .stopping, .resuming, .done, .failed(.resume): true
        case .confirming, .failed: false
        }
    }

    /// The row of a stop that asked and was not obeyed in time stays when the session leaves: the process
    /// did get the request, and exiting late is the end state the owner asked for, so the way on is to
    /// resume it. (While the session is still listed, Restart tries again.)
    var keepsRowWhenSessionLeaves: Bool {
        keepsRowAfterEnd || self == .failed(.didNotExit)
    }

    var isResumeFailure: Bool {
        if case .failed(.resume) = self { return true }
        return false
    }
}

// MARK: - Demo states

/// The states the snapshots draw. The model is built over fixed sessions and a fixed clock, so a render
/// never depends on the store, the process table or the wall clock, and nothing stops or resumes.
extension SessionRestartModel {
    enum Demo: CaseIterable {
        /// One idle and one busy Claude Code session, one Codex thread in the editor.
        case overview
        /// An idle Codex CLI thread and one in the editor.
        case codex
        case confirming
        case stopping
        case done
        case failedStop
        case failedResume
        /// Titles and folders far longer than a row.
        case long
    }

    private static let demoNow = Date(timeIntervalSince1970: 2_000_000)
    private static let demoHome = "/Users/you"

    static func demo(_ state: Demo) -> SessionRestartModel {
        let fixtures = demoSessions(state)
        let model = SessionRestartModel(
            sessions: { fixtures.map(\.session) }, now: { demoNow },
            contextFor: { id in fixtures.first { $0.session.id == id }?.context },
            tracker: StaleTracker(changes: [
                SettingsChange(harness: .claude, label: "Model", at: demoNow.addingTimeInterval(-600), exempt: nil),
                SettingsChange(harness: .codex, label: "Model", at: demoNow.addingTimeInterval(-600), exempt: nil),
            ]))
        model.seedDemo(state, fixtures.map(\.session))
        return model
    }

    private static func demoSessions(_ state: Demo) -> [(session: AgentSession, context: RestartContext)] {
        switch state {
        case .overview:
            return [demoClaude("demo-idle", "Fix login redirect", "web-app"),
                    demoClaude("demo-busy", "Refactor the parser", "cli", phase: .working),
                    demoCodex("demo-editor", "Triage the inbox", "notes", originator: "codex_vscode")]
        case .codex:
            return [demoCodex("demo-codex", "Rename the config keys", "infra"),
                    demoCodex("demo-editor", "Triage the inbox", "notes", originator: "codex_vscode")]
        case .confirming:
            let heading = "Rework the quarterly reconciliation export so that every ledger line keeps "
            return [demoClaude("demo-idle", heading + "VAT before we publish it", "web-app"),
                    demoClaude("demo-busy", heading + "tax before we publish it", "web-app", phase: .working)]
        case .stopping, .failedStop:
            return [demoClaude("demo-idle", "Fix login redirect", "web-app"),
                    demoClaude("demo-busy", "Refactor the parser", "cli", phase: .working)]
        case .done, .failedResume:
            // The store drops a session when its process exits: only the held outcome is left.
            return [demoClaude("demo-busy", "Refactor the parser", "cli", phase: .working)]
        case .long:
            let title = "Rework the quarterly reconciliation export so that every ledger line keeps its original "
                + "currency, rounding rule and source document reference"
            let folder = "Projects/clients/northwind-traders/finance-platform/services/reconciliation-exporter"
            return [demoClaude("demo-long", title, folder, yourTurn: true),
                    demoCodex("demo-long-codex", title, folder),
                    demoClaude("demo-long-busy", title, folder, phase: .working)]
        }
    }

    private func seedDemo(_ state: Demo, _ sessions: [AgentSession]) {
        func held(_ id: String, _ title: String, _ folder: String, _ phase: Phase = .idle) -> Held? {
            Held(Self.demoClaude(id, title, folder, phase: phase).session, labels: ["Model"])
        }
        switch state {
        case .overview, .codex, .long: break
        case .confirming:
            if let s = sessions.first(where: { $0.id == "demo-idle" }), let h = Held(s, labels: ["Model"]) {
                attempts[s.id] = Attempt(held: h, progress: .confirming)
            }
        case .stopping:
            if let s = sessions.first(where: { $0.id == "demo-idle" }), let h = Held(s, labels: ["Model"]) {
                attempts[s.id] = Attempt(held: h, progress: .stopping)
            }
        case .failedStop:
            if let s = sessions.first(where: { $0.id == "demo-idle" }), let h = Held(s, labels: ["Model"]) {
                attempts[s.id] = Attempt(held: h, progress: .failed(.didNotExit))
            }
        case .done:
            if let h = held("demo-done", "Fix login redirect", "web-app") {
                attempts["demo-done"] = Attempt(held: h, progress: .done)
            }
        case .failedResume:
            if let h = held("demo-gone", "Fix login redirect", "web-app") {
                attempts["demo-gone"] = Attempt(held: h, progress: .failed(.resume(.terminalLaunchFailed)))
            }
        }
    }

    private static func demoClaude(_ id: String, _ title: String, _ folder: String, phase: Phase = .idle,
                                   yourTurn: Bool = false) -> (session: AgentSession, context: RestartContext) {
        var s = demoBase(id, title, folder, agent: "claude")
        s.phase = yourTurn ? .yourTurn : phase
        s.pid = 4_100
        let context = RestartContext(pid: 4_100, recordedStart: s.startedAt, pin: nil, tty: "ttys001", jumpHints: .init())
        return (s, context)
    }

    private static func demoCodex(_ id: String, _ title: String, _ folder: String,
                                  originator: String = "codex-tui") -> (session: AgentSession, context: RestartContext) {
        var s = demoBase(id, title, folder, agent: "codex")
        s.originator = originator
        s.tuiBound = originator != "codex_vscode"
        let isEditor = originator == "codex_vscode"
        s.tty = isEditor ? nil : "ttys002"
        let pin = isEditor ? nil : CodexTerminals.Identity(pid: 4_200, started: s.startedAt)
        return (s, RestartContext(pid: isEditor ? 0 : 4_200, recordedStart: nil, pin: pin, tty: s.tty, jumpHints: .init()))
    }

    private static func demoBase(_ id: String, _ title: String, _ folder: String, agent: String) -> AgentSession {
        var s = AgentSession(id: id, at: demoNow.addingTimeInterval(-3_600))
        s.agent = agent
        s.title = title
        s.cwd = "\(demoHome)/\(folder.contains("/") ? folder : "Projects/\(folder)")"
        s.tty = "ttys001"
        s.updatedAt = demoNow.addingTimeInterval(-60)
        return s
    }
}
