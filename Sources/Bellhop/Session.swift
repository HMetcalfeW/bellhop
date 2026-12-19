import BellhopSupport
import Foundation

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

struct Attention: Equatable {
    var kind: AttentionKind
    var title: String
    var detail: String?
    var options: [String] = []
    /// Smart summaries only: every question of the ask joined (or the elicitation message), cut to 1,200
    /// characters, and how many questions there were. In memory only; never shown or sent as it is.
    var fullText: String?
    var questionCount = 1
}

struct OpenQuestions: Equatable {
    let count: Int
    let since: Date
    fileprivate let firstDetail: String?

    var preview: String {
        guard let text = SmartText.sanitize(firstDetail, limit: 160), !text.isEmpty else { return "Question for you" }
        return text
    }
}

struct ToolActivity: Equatable {
    var name: String
    var summary: String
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
    /// `startedAt` is its `SubagentStart`. Otherwise it is only when Bellhop first heard of it (a tool
    /// event, a snapshot, a restart), which can be later than the agent really started.
    var startSeen = false
    /// The whole text of its last foreground Bash call (its `PreToolUse` or `PostToolUse`). Under the
    /// session that command looks like any background shell, so it is never taken for one.
    var foregroundScript: String?

    /// `startedAt` and `lastSeenAt` are timing, not identity: they stay out of equality.
    static func == (a: Subagent, b: Subagent) -> Bool {
        a.id == b.id && a.type == b.type && a.description == b.description && a.tool == b.tool
    }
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

private struct AttentionTool: Hashable {
    /// Fields only some permission requests carry. Codex adds its `description` (the model's justification)
    /// to the request's `tool_input`, so the request never equals the PreToolUse or PostToolUse input.
    private static let requestOnlyKeys: Set<String> = ["description"]

    var id: String?
    let name: String
    let inputDigest: String?
    /// The input without `requestOnlyKeys`.
    let coreDigest: String?
    /// The input itself carries a request-only key. Claude's tool events do (Bash, Agent), so its
    /// requests compare whole; only a tool event without the key lets the request's copy be ignored.
    let hasRequestOnlyKeys: Bool
    let isRequest: Bool

    init(_ event: [String: Any], isRequest: Bool = false) {
        id = (event["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        name = event["tool_name"] as? String ?? ""
        let input = event["tool_input"] as? [String: Any]
        inputDigest = input.flatMap(canonicalDigest)
        coreDigest = input.flatMap { canonicalDigest($0.filter { !Self.requestOnlyKeys.contains($0.key) }) }
        hasRequestOnlyKeys = input?.keys.contains { Self.requestOnlyKeys.contains($0) } == true
        self.isRequest = isRequest
    }

    func matchesInput(of other: AttentionTool) -> Bool {
        let toolSide = isRequest ? other : self
        let ignoreRequestKeys = isRequest != other.isRequest && !toolSide.hasRequestOnlyKeys
        let mine = ignoreRequestKeys ? coreDigest : inputDigest
        let theirs = ignoreRequestKeys ? other.coreDigest : other.inputDigest
        return (name.isEmpty || other.name.isEmpty || name == other.name)
            && (mine == nil || theirs == nil || mine == theirs)
    }
}

private struct PendingAttention: Equatable {
    let agentID: String?
    var tool: AttentionTool?
    var attention: Attention
    var at: Date = .distantPast
    var possibleToolIDs: Set<String>?
    /// The Codex thread (its transcript path) that raised a permission request; see `codexThread`.
    var thread: String?
    /// The directory of the permission hook, even if a later hook moves the session.
    var permissionCwd: String?
}

private struct AttentionToolEvent: Equatable {
    let agentID: String?
    let tool: AttentionTool
    let at: Date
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

        mutating func observe(_ name: String, _ event: [String: Any], at ts: Date) {
            if ts < shadow.updatedAt {
                _ = shadow.applyOvertakenAttention(name, event, at: ts)
            } else {
                shadow.apply(name, event, at: ts)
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
    var phase: Phase = .idle
    /// What the main thread's own events say, before subagents are taken into account.
    private(set) var basePhase: Phase = .idle
    /// Foreground `Agent`/`Task` calls the main thread has started and not yet seen finish.
    var awaitedAgentCalls: Set<String> = []
    private var pendingAttention: [PendingAttention] = []
    /// Codex worker threads that have sent a tool event or SessionStart in this session.
    private var seenWorkerThreads: Set<String> = []
    /// PreToolUse supplies IDs that Claude's PermissionRequest payload omits.
    private var activeAttentionTools: [AttentionToolEvent] = []
    private var finishedAttentionTools: [AttentionToolEvent] = []
    private var attentionResetAt: Date = .distantPast
    private var attentionResetByOrigin: [String?: Date] = [:]

    var attention: Attention? {
        get { pendingAttention.last?.attention }
        set {
            pendingAttention = newValue.map { [PendingAttention(agentID: nil, attention: $0)] } ?? []
        }
    }
    /// The subagent that raised `attention`, nil when the main thread did.
    var attentionFrom: String? { pendingAttention.last?.agentID }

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

    /// A newer permission may be on top of a question that still needs an answer.
    var openQuestions: OpenQuestions? {
        let questions = pendingAttention.filter { $0.attention.kind == .question && $0.at != .distantPast }
        guard let first = questions.first else { return nil }
        let count = questions.reduce(0) { $0 + $1.attention.questionCount }
        return OpenQuestions(count: count, since: first.at, firstDetail: first.attention.detail)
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
    var startedAt: Date
    private(set) var lastSessionStartAt = Date.distantPast
    var updatedAt: Date
    var phaseSince: Date

    init(id: String, at ts: Date, followingEnd: Date? = nil) {
        self.id = id
        startedAt = ts
        updatedAt = ts
        phaseSince = ts
        if let followingEnd { attentionResetAt = followingEnd }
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
        let shown: Phase = if !pendingAttention.isEmpty {
            .attention
        } else {
            yielded && runningSubagentCount + runningShellCount + resumingSubagentCount + resumingMainShellCount > 0
                ? .working : basePhase
        }
        if shown != phase {
            phase = shown
            phaseSince = ts
        }
    }

    mutating func apply(_ name: String, _ ev: [String: Any], at ts: Date) {
        reduce(name, ev, at: ts)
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
                                         at ts: Date) -> Bool {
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
        else { return false }
        pendingAttention.remove(at: index)
        settle(at: ts)
        return true
    }

    /// Tool hooks from independent agents may arrive in a different order from their timestamps.
    /// Apply their request changes without moving the session's metadata or phase clock backward.
    mutating func applyOvertakenAttention(_ name: String, _ ev: [String: Any], at ts: Date) -> OvertakenEvent {
        let before = (pendingAttention, subagents, basePhase, lastSessionStartAt)
        let agentID = effectiveAgentID(name, ev)
        switch name {
        case "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure":
            guard applyToolAttention(name, ev, from: agentID, at: ts) else { return .ignored }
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
    /// message belong to the events that overtook it, so it changes only what it is newer than the last one for:
    /// the user's own prompt, and whether the newest prompt held a secret.
    mutating func noteLatePrompt(_ ev: [String: Any], at ts: Date) {
        guard !classifierRun, effectiveAgentID("UserPromptSubmit", ev) == nil else { return }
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
        shadow.resetAttention(at: end)
        shadow.subagents.removeAll { $0.lastSeenAt <= end }
        shadow.settle(at: updatedAt)
        return SuspendedAttention(shadow: shadow)
    }

    mutating func restoreAttention(_ suspended: SuspendedAttention, after start: Date) -> Bool {
        let shadow = suspended.shadow
        var recovered: [PendingAttention] = []
        for request in shadow.pendingAttention where request.at > start && request.at > resetTime(for: request.agentID) {
            if let tool = request.tool {
                guard !wasFinished(tool, from: request.agentID, after: request.at),
                      matchingRequest(tool, from: request.agentID, through: .distantFuture) == nil else { continue }
            }
            guard !pendingAttention.contains(request) else { continue }
            addRequest(request)
            recovered.append(request)
        }
        guard let latest = recovered.last else { return false }
        let origins = Set(recovered.map(\.agentID))
        for event in shadow.activeAttentionTools where event.at > start && origins.contains(event.agentID) {
            guard event.at > resetTime(for: event.agentID),
                  !wasFinished(event.tool, from: event.agentID, after: event.at) else { continue }
            noteToolStart(event.tool, from: event.agentID, at: event.at)
        }
        for subagent in shadow.subagents where subagent.lastSeenAt > start && origins.contains(subagent.id) {
            if !subagents.contains(where: { $0.id == subagent.id }) { subagents.append(subagent) }
        }
        updatedAt = max(updatedAt, latest.at)
        if basePhase == .idle { basePhase = .working }
        settle(at: updatedAt)
        return true
    }

    private mutating func reduce(_ name: String, _ ev: [String: Any], at ts: Date) {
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
            _ = applyToolAttention(name, ev, from: agentID, at: ts)
            if agentID == nil, ["Agent", "Task"].contains(toolName) {
                notePendingSubagent(input)
                noteAgentCall(ev, input)
            }
            if toolName == "Bash", input["run_in_background"] as? Bool == true {
                noteShell(ev, input, from: agentID, at: ts)
            }
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
            } else {
                if blocking == nil {
                    tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
                }
                basePhase = .working
            }

        case "PermissionRequest":
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
            } else {
                basePhase = .working
            }
            _ = applyToolAttention(name, ev, from: agentID, at: ts)

        case "PostToolUse", "PostToolUseFailure":
            _ = applyToolAttention(name, ev, from: agentID, at: ts)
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
                                      from: agentID, event: ev, at: ts)
                }
            case "elicitation_dialog":
                raiseNotification(Attention(kind: .input,
                                            title: message.isEmpty ? "Waiting for your input" : message,
                                            fullText: message.isEmpty ? nil : message),
                                  from: agentID, event: ev, at: ts)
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
            tool = nil
            clearRequests(from: nil, at: ts)
            clearWorkerRequests(at: ts)
            awaitedAgentCalls = []
            dropForegroundSubagents(at: ts)
            let err = (ev["error_details"] as? String) ?? (ev["error"] as? String) ?? "The turn failed"
            lastMessage = Self.clean(err)
            lastMessageTail = nil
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

    private mutating func noteShell(_ ev: [String: Any], _ input: [String: Any], from agentID: String?, at ts: Date) {
        let command = Self.summarize("Bash", input)
        let id = (ev["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cmd:\(command)"
        guard !shells.contains(where: { $0.id == id }) else { return }
        shells.append(BackgroundShell(id: id, command: command, script: input["command"] as? String ?? "", startedAt: ts,
                                      agentID: agentID, holds: agentID != nil))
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
        guard !toolName.isEmpty else { return }
        subagents[i].tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
        if toolName == "Bash", input["run_in_background"] as? Bool != true, let command = input["command"] as? String {
            subagents[i].foregroundScript = ShellLiveness.trimmed(command)
        }
    }

    // MARK: Pending requests

    private mutating func applyToolAttention(_ name: String, _ event: [String: Any],
                                             from agentID: String?, at ts: Date) -> Bool {
        // Hooks can share a timestamp. Within a tie, apply state changes in delivery order.
        guard ts >= resetTime(for: agentID) else { return false }
        let tool = AttentionTool(event, isRequest: name == "PermissionRequest")
        let thread = codexThread(event)
        if name == "PreToolUse" { clearAnsweredRequests(movedOnBy: tool, from: agentID, thread: thread, at: ts) }
        if name != "PermissionRequest" { clearMainPermissionNotification(at: ts) }
        if name == "PostToolUse" || name == "PostToolUseFailure" {
            finishRequest(tool, from: agentID, at: ts)
            return true
        }
        let input = event["tool_input"] as? [String: Any] ?? [:]
        let blocking = Self.blockingAttention(tool.name, input)
        if name == "PreToolUse" {
            guard !wasFinished(tool, from: agentID, after: ts) else { return false }
            noteToolStart(tool, from: agentID, at: ts)
            // A request without an ID clears only on its matching completion, Stop or UserPromptSubmit,
            // never here. Ambiguous: a denial and a still-pending parallel request look the same; prefer showing waiting.
            clearNotificationAttention(from: agentID, at: ts)
            if let blocking { raise(blocking, for: tool, from: agentID, thread: thread, at: ts) }
        } else {
            // In auto mode Claude fires PermissionRequest and its classifier answers, so the hook alone is
            // no proof a dialog is up (a long build then looked like a prompt for minutes). A Notification
            // `permission_prompt`, which Claude sends when it does ask, still raises it, so a real dialog
            // shows after the notification's own delay (about 6 s): accepted, to stop the long false prompts.
            // A question or a plan always waits on the human.
            if blocking == nil, !isCodexSession, Self.unattendedModes.contains(event["permission_mode"] as? String ?? "") {
                return false
            }
            let a = blocking ?? Attention(kind: .permission, title: "Allow \(Self.toolLabel(tool.name))?",
                                          detail: Self.summarize(tool.name, input))
            let permissionCwd = a.kind == .permission ? event["cwd"] as? String : nil
            if tool.id == nil, a.kind == .permission {
                noteAnonymousPermission(a, for: tool, from: agentID, thread: thread, permissionCwd: permissionCwd, at: ts)
            } else {
                guard !wasFinished(tool, from: agentID, after: ts) else { return false }
                raise(a, for: tool, from: agentID, thread: thread, permissionCwd: permissionCwd, at: ts)
            }
        }
        return true
    }

    private func wasFinished(_ tool: AttentionTool, from agentID: String?, after ts: Date) -> Bool {
        finishedAttentionTools.contains {
            guard $0.agentID == agentID else { return false }
            // A tied completion identifies the same call only when its ID matches.
            if let id = tool.id { return $0.tool.id == id && $0.at >= ts }
            return $0.at > ts && !tool.name.isEmpty && !$0.tool.name.isEmpty && tool.matchesInput(of: $0.tool)
        }
    }

    private mutating func noteToolStart(_ tool: AttentionTool, from agentID: String?, at ts: Date) {
        guard let id = tool.id,
              !activeAttentionTools.contains(where: { $0.agentID == agentID && $0.tool.id == id && $0.at > ts })
        else { return }
        activeAttentionTools.removeAll { $0.agentID == agentID && $0.tool.id == id }
        activeAttentionTools.append(AttentionToolEvent(agentID: agentID, tool: tool, at: ts))
        for i in pendingAttention.indices {
            let pending = pendingAttention[i]
            guard pending.agentID == agentID, pending.at >= ts, pending.attention.kind == .permission,
                  let request = pending.tool, request.id == nil, request.matchesInput(of: tool) else { continue }
            pendingAttention[i].possibleToolIDs = (pending.possibleToolIDs ?? []).union([id])
        }
    }

    private mutating func noteAnonymousPermission(_ a: Attention, for tool: AttentionTool, from agentID: String?,
                                                  thread: String?, permissionCwd: String?, at ts: Date) {
        let possibleIDs = Set(activeAttentionTools.compactMap { active -> String? in
            guard active.agentID == agentID, active.at <= ts, !tool.name.isEmpty,
                  tool.matchesInput(of: active.tool) else { return nil }
            let id = active.tool.id
            return pendingAttention.contains { $0.agentID == agentID && $0.tool?.id == id } ? nil : id
        })
        if possibleIDs.isEmpty {
            if !wasFinished(tool, from: agentID, after: ts) {
                raise(a, for: tool, from: agentID, thread: thread, permissionCwd: permissionCwd, at: ts)
            }
            return
        }
        let existing = pendingAttention.filter { $0.agentID == agentID && $0.tool == tool }
        let allPossibleIDs = existing.reduce(possibleIDs) { $0.union($1.possibleToolIDs ?? []) }
        guard existing.count < allPossibleIDs.count else { return }
        removePermissionNotification(from: agentID, at: ts)
        addRequest(PendingAttention(agentID: agentID, tool: tool, attention: a, at: ts, possibleToolIDs: possibleIDs,
                                    thread: thread, permissionCwd: permissionCwd))
    }

    private mutating func addRequest(_ pending: PendingAttention) {
        let index = pendingAttention.firstIndex { $0.at > pending.at } ?? pendingAttention.endIndex
        pendingAttention.insert(pending, at: index)
    }

    private mutating func removePermissionNotification(from agentID: String?, at ts: Date) {
        pendingAttention.removeAll {
            $0.agentID == agentID && $0.at <= ts && $0.tool == nil && $0.attention.kind == .permission
        }
    }

    private func matchingRequest(_ tool: AttentionTool, from agentID: String?, through ts: Date) -> Int? {
        if let id = tool.id,
           let exact = pendingAttention.firstIndex(where: { $0.agentID == agentID && $0.at <= ts && $0.tool?.id == id }) {
            return exact
        }
        guard tool.id == nil || !tool.name.isEmpty else { return nil }
        let matches = pendingAttention.indices.filter { i in
            let request = pendingAttention[i]
            guard request.agentID == agentID, request.at <= ts, request.possibleToolIDs == nil,
                  let pending = request.tool,
                  pending.id == nil || (tool.id == nil && !tool.name.isEmpty) else { return false }
            return tool.matchesInput(of: pending)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private mutating func raise(_ a: Attention, for tool: AttentionTool, from agentID: String?, thread: String?,
                                permissionCwd: String? = nil, at ts: Date) {
        removePermissionNotification(from: agentID, at: ts)
        if let index = matchingRequest(tool, from: agentID, through: .distantFuture) {
            if tool.id != nil { pendingAttention[index].tool?.id = tool.id }
            // The duplicate PermissionRequest can omit details already supplied by PreToolUse.
            if pendingAttention[index].attention.detail == nil { pendingAttention[index].attention = a }
            return
        }
        if tool.id == nil, pendingAttention.contains(where: {
               $0.agentID == agentID && $0.tool.map { tool.matchesInput(of: $0) } == true
           }) { return }
        addRequest(PendingAttention(agentID: agentID, tool: tool, attention: a, at: ts,
                                    thread: thread, permissionCwd: permissionCwd))
    }

    private mutating func raiseNotification(_ a: Attention, from agentID: String?, event: [String: Any], at ts: Date) {
        pendingAttention.removeAll { $0.agentID == agentID && $0.tool == nil && $0.attention.kind == a.kind }
        if let agentID {
            subagentTool(agentID, event, "", [:], at: ts)
        } else {
            basePhase = .working
        }
        addRequest(PendingAttention(agentID: agentID, attention: a, at: ts))
    }

    private mutating func finishRequest(_ eventTool: AttentionTool, from agentID: String?, at ts: Date) {
        var tool = eventTool
        if tool.id == nil {
            let matches = activeAttentionTools.filter {
                $0.agentID == agentID && $0.at <= ts && tool.matchesInput(of: $0.tool)
            }
            if matches.count == 1 { tool.id = matches.first?.tool.id }
        }
        if let index = matchingRequest(tool, from: agentID, through: ts) {
            pendingAttention.remove(at: index)
        }
        clearNotificationAttention(from: agentID, at: ts)
        if let id = tool.id {
            activeAttentionTools.removeAll { $0.agentID == agentID && $0.at <= ts && $0.tool.id == id }
            resolvePossibleOwner(id, from: agentID, at: ts)
        }
        let receipt = AttentionToolEvent(agentID: agentID, tool: tool, at: ts)
        if !finishedAttentionTools.contains(receipt) { finishedAttentionTools.append(receipt) }
    }

    private mutating func resolvePossibleOwner(_ id: String, from agentID: String?, at ts: Date) {
        let affected = Set(pendingAttention.compactMap { pending in
            pending.agentID == agentID && pending.at <= ts && pending.possibleToolIDs?.contains(id) == true
                ? pending.tool : nil
        })
        for signature in affected {
            let indices = pendingAttention.indices.filter {
                let p = pendingAttention[$0]
                return p.agentID == agentID && p.at <= ts && p.tool == signature && p.possibleToolIDs != nil
            }
            var remaining: Set<String> = []
            var removed: Set<Int> = []
            for index in indices {
                pendingAttention[index].possibleToolIDs?.remove(id)
                let possible = pendingAttention[index].possibleToolIDs ?? []
                if possible.isEmpty { removed.insert(index) }
                remaining.formUnion(possible)
            }
            // These prompts have identical inputs. Keep at most one prompt per possible live owner.
            let surplus = indices.count - removed.count - remaining.count
            if surplus > 0 { removed.formUnion(indices.filter { !removed.contains($0) }.suffix(surplus)) }
            for index in removed.sorted(by: >) { pendingAttention.remove(at: index) }
        }
    }

    /// A `permission_prompt` Notification carries no `agent_id`, even when a subagent's prompt raised it
    /// (live events from builder subagents show this), so it is filed under the main thread, whose own
    /// events are the only ones that clear it. Any later tool event from any agent shows the session
    /// moved past the prompt, so it clears too; Stop already ends it.
    private mutating func clearMainPermissionNotification(at ts: Date) {
        pendingAttention.removeAll {
            $0.agentID == nil && $0.tool == nil && $0.attention.kind == .permission && $0.at < ts
        }
    }

    private mutating func clearNotificationAttention(from agentID: String?, at ts: Date) {
        pendingAttention.removeAll { $0.agentID == agentID && $0.at <= ts && $0.tool == nil }
    }

    private func resetTime(for agentID: String?) -> Date {
        max(attentionResetAt, attentionResetByOrigin[agentID] ?? .distantPast)
    }

    private mutating func resetAttention(at ts: Date) {
        attentionResetAt = max(attentionResetAt, ts)
        attentionResetByOrigin = attentionResetByOrigin.filter { $0.value > ts }
        pendingAttention.removeAll { $0.at <= ts }
        activeAttentionTools.removeAll { $0.at <= ts }
        finishedAttentionTools.removeAll { $0.at <= ts }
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
              !name.lowercased().hasSuffix("-" + id.lowercased()) else { return nil }
        return path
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

    /// Codex blocks a thread while its own prompt is up, so a later PreToolUse for a different call on
    /// the same thread proves the prompt was answered, even though Codex sends no "approved" event and
    /// the call's own PostToolUse can be minutes away (or never come, for a background terminal). Only
    /// a call that starts after the request counts: a parallel call's completion proves nothing.
    private mutating func clearAnsweredRequests(movedOnBy tool: AttentionTool, from agentID: String?,
                                                thread: String?, at ts: Date) {
        guard let thread else { return }
        pendingAttention.removeAll { request in
            request.agentID == agentID && request.thread == thread && request.at < ts
                && request.attention.kind == .permission && !Self.isSameCall(request, as: tool)
        }
    }

    /// Whether `tool` may be the call `request` is asking about. Unknown counts as the same call.
    private static func isSameCall(_ request: PendingAttention, as tool: AttentionTool) -> Bool {
        guard let asked = request.tool else { return true }
        if let id = tool.id {
            if asked.id == id || request.possibleToolIDs?.contains(id) == true { return true }
            // The request's own start was seen, so a start with another ID is a new call, even with the
            // same command (a denial followed by the same command again).
            if asked.id != nil || request.possibleToolIDs != nil { return false }
        }
        return tool.matchesInput(of: asked)
    }

    /// The main thread was interrupted or failed: no worker's prompt is still waiting either.
    private mutating func clearWorkerRequests(at ts: Date) {
        for sub in subagents where sub.isCodexThread { clearRequests(from: sub.id, at: ts) }
    }

    private mutating func clearRequests(from agentID: String?, at ts: Date) {
        guard ts >= resetTime(for: agentID) else { return }
        attentionResetByOrigin[agentID] = ts
        pendingAttention.removeAll { $0.agentID == agentID && $0.at <= ts }
        activeAttentionTools.removeAll { $0.agentID == agentID && $0.at <= ts }
        finishedAttentionTools.removeAll { $0.agentID == agentID && $0.at <= ts }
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
            || activeAttentionTools.contains { $0.agentID == agentID && $0.at > ts }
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
    static func blockingAttention(_ tool: String, _ input: [String: Any]) -> Attention? {
        switch tool {
        case "AskUserQuestion":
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
                title: qs.count > 1 ? "\(qs.count) questions for you" : "Question for you",
                detail: q.isEmpty ? nil : q,
                options: Array(opts.prefix(4)),
                fullText: boundedFullText(all),
                questionCount: max(1, qs.count)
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

extension AgentSession {
    static let titleLimit = 80

    /// session_title -> found title -> smart title -> Codex's generated title -> headline of the first prompt -> nil.
    /// The folder never leads; the view renders `nil` as "New session".
    var displayTitle: String? {
        for candidate in [title, foundTitle, smartTitle, generatedTitle] {
            guard let c = candidate else { continue }
            let t = String(Self.clean(c).prefix(Self.titleLimit)).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        return Headline.make(firstPrompt)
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

    static func make(_ prompt: String?) -> String? {
        guard let prompt else { return nil }
        var text = prompt.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while let rest = stripOpener(text) { text = rest }
        guard let first = text.first else { return nil }
        text = first.uppercased() + text.dropFirst()
        return cut(text)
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
        guard text.count > limit else { return text }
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
        /// `#27` or `#27 draft`, drawn after the branch.
        var pullRequest: String?

        var parts: [String] { [folder, branch, pullRequest, agent].compactMap { $0 } }
    }

    private static let placeholder = "New session"

    /// id -> title. Untitled rows have no entry (the view shows "New session"), unless they
    /// collide, in which case they are told apart like titled ones.
    static func titles(_ sessions: [AgentSession]) -> [String: String] {
        var result: [String: String] = [:]
        for group in Dictionary(grouping: sessions, by: { $0.displayTitle ?? "" }).values {
            guard group.count > 1 else {
                for s in group { result[s.id] = s.displayTitle }
                continue
            }
            let ttyCounts = Dictionary(grouping: group.compactMap { tty($0) }, by: { $0 }).mapValues(\.count)
            for s in group {
                let suffix = tty(s).flatMap { ttyCounts[$0] == 1 ? $0 : nil } ?? idSuffix(s, in: group)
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
            result[s.id] = Meta(folder: suffix?.full ?? (path == common && !linked ? nil : folders[path]),
                                branch: branchLabel(s), agent: mixedAgents ? s.agent : nil,
                                distinguishesFolder: suffix != nil || linked, compactFolder: suffix?.compact,
                                pullRequest: s.pullRequest?.label)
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

    private static func tty(_ s: AgentSession) -> String? {
        guard let t = s.tty, !t.isEmpty, !t.allSatisfy({ $0 == "?" }) else { return nil }
        return t
    }

    /// First four characters of the id, longer only when siblings share that prefix.
    private static func idSuffix(_ s: AgentSession, in group: [AgentSession]) -> String {
        var n = 4
        let others = group.filter { $0.id != s.id }
        while n < s.id.count, others.contains(where: { $0.id.prefix(n) == s.id.prefix(n) }) { n += 1 }
        return String(s.id.prefix(n))
    }
}
