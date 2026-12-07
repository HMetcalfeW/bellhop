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

    /// `startedAt` and `lastSeenAt` are timing, not identity: they stay out of equality.
    static func == (a: Subagent, b: Subagent) -> Bool {
        a.id == b.id && a.type == b.type && a.description == b.description && a.tool == b.tool
    }
}

/// A background shell, listed while it runs. Finished shells are only observable as absence.
struct BackgroundShell: Identifiable, Equatable {
    let id: String            // tool_use_id, or the task id from a snapshot
    var command: String       // first line
    var startedAt: Date = .distantPast  // event time; a snapshot keeps an earlier time when ids match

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

struct AgentSession: Identifiable, Equatable {
    let id: String
    var agent = "claude"
    var cwd = ""
    var title: String?
    /// A title looked up outside the hook stream (transcript ai-title, Codex database).
    var foundTitle: String?
    var firstPrompt: String?
    /// The model id, from a hook payload or looked up (transcript tail, Codex database).
    var model: String?
    /// A Codex rollout's raw `originator`; nil until its first line has been read.
    var originator: String?
    /// The directory a Codex TUI was launched in, from its rollout's `session_meta`; nil until read.
    /// `cwd` follows the agent into other directories, the TUI's own never moves.
    var launchCwd: String?
    var pid: Int32 = 0
    var tty: String?
    var env: [String: String] = [:]
    /// What the session shows. Equals `basePhase`, except a main thread that has yielded
    /// (`.yourTurn`/`.idle`) with subagents still running shows `.working`.
    var phase: Phase = .idle
    /// What the main thread's own events say, before subagents are taken into account.
    private(set) var basePhase: Phase = .idle
    /// Foreground `Agent`/`Task` calls the main thread has started and not yet seen finish.
    var awaitedAgentCalls: Set<String> = []
    /// The phase to go back to when the subagent that raised `attention` clears it.
    private var phaseBeforeSubagentAttention: Phase?
    var attention: Attention? {
        didSet { if attention == nil { attentionFrom = nil } }
    }
    /// The subagent that raised `attention`, nil when the main thread did.
    var attentionFrom: String?
    var tool: ToolActivity?
    var subagents: [Subagent] = []
    var shells: [BackgroundShell] = []
    var pendingSubagents: [PendingSubagent] = []
    var lastPrompt: String?
    var lastMessage: String?
    var branch: String?
    var checkout: Git.Checkout?
    /// The branch the transcript or Codex's database recorded; shown only when the checkout cannot be read.
    var recordedBranch: String?
    /// The open pull request for `checkout`'s branch, derived by the store.
    var pullRequest: PullRequest?
    var startedAt: Date
    var updatedAt: Date
    var phaseSince: Date

    init(id: String, at ts: Date) {
        self.id = id
        startedAt = ts
        updatedAt = ts
        phaseSince = ts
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

    /// Subagents still running, as their own hooks say. Background shells never count.
    var runningSubagentCount: Int { subagents.filter(\.holds).count }

    /// "2 agents working" when subagents are the only reason the session is working,
    /// "Waiting on 2 agents" when the main thread is blocked on a foreground agent call, else nil.
    /// Never replaces a real main-thread tool activity, except the agent call it is waiting on.
    var subagentActivity: String? {
        let n = runningSubagentCount
        guard n > 0, phase == .working else { return nil }
        let agents = n == 1 ? "1 agent" : "\(n) agents"
        if !awaitedAgentCalls.isEmpty { return "Waiting on \(agents)" }
        return basePhase != .working && tool == nil ? "\(agents) working" : nil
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

    /// Derives `phase` from `basePhase` and the running subagents. A change restarts `phaseSince`.
    private mutating func settle(at ts: Date) {
        let yielded = basePhase == .yourTurn || basePhase == .idle
        let shown: Phase = yielded && runningSubagentCount > 0 ? .working : basePhase
        if shown != phase {
            phase = shown
            phaseSince = ts
        }
    }

    mutating func apply(_ name: String, _ ev: [String: Any], at ts: Date) {
        reduce(name, ev, at: ts)
        settle(at: ts)
    }

    private mutating func reduce(_ name: String, _ ev: [String: Any], at ts: Date) {
        updatedAt = ts
        if let c = ev["cwd"] as? String, !c.isEmpty { cwd = c }
        if let m = ev["model"] as? String, !m.isEmpty { model = m }
        let toolName = ev["tool_name"] as? String ?? ""
        let input = ev["tool_input"] as? [String: Any] ?? [:]
        let agentID = Self.agentID(ev)

        switch name {
        case "SessionStart":
            if let t = ev["session_title"] as? String, !t.isEmpty { title = Self.clean(t) }
            if ev["source"] as? String != "compact" {
                attention = nil
                tool = nil
                subagents = []
                shells = []
                pendingSubagents = []
                awaitedAgentCalls = []
                setPhase(.idle, at: ts)
            }

        case "UserPromptSubmit":
            if let p = ev["prompt"] as? String {
                lastPrompt = Self.clean(p)
                if firstPrompt == nil, let p = lastPrompt, !p.isEmpty { firstPrompt = p }
            }
            attention = nil
            tool = nil
            awaitedAgentCalls = []
            setPhase(.working, at: ts)

        case "PreToolUse":
            if agentID == nil, ["Agent", "Task"].contains(toolName) {
                notePendingSubagent(input)
                noteAgentCall(ev, input)
            }
            if toolName == "Bash", input["run_in_background"] as? Bool == true {
                noteShell(ev, input, at: ts)
            }
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
                if let a = Self.blockingAttention(toolName, input) {
                    raise(a, from: agentID, at: ts)
                } else {
                    clearAttention(raisedBy: agentID, at: ts)
                }
            } else if let a = Self.blockingAttention(toolName, input) {
                attention = a
                setPhase(.attention, at: ts)
            } else {
                attention = nil
                tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
                setPhase(.working, at: ts)
            }

        case "PermissionRequest":
            if let a = Self.blockingAttention(toolName, input) {
                if attention == nil {
                    attention = a
                    noteAttentionOrigin(agentID)
                }
            } else {
                attention = Attention(
                    kind: .permission,
                    title: "Allow \(Self.toolLabel(toolName))?",
                    detail: Self.summarize(toolName, input)
                )
                noteAttentionOrigin(agentID)
            }
            setPhase(.attention, at: ts)

        case "PostToolUse":
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
                clearAttention(raisedBy: agentID, at: ts)
            } else {
                finishAgentCall(ev, toolName)
                attention = nil
                setPhase(.working, at: ts)
            }

        case "PostToolUseFailure":
            if let agentID {
                subagentTool(agentID, ev, toolName, input, at: ts)
                clearAttention(raisedBy: agentID, at: ts)
            } else {
                finishAgentCall(ev, toolName)
                attention = nil
                if ev["is_interrupt"] as? Bool == true {
                    tool = nil
                    if ["Agent", "Task"].contains(toolName) { dropForegroundSubagents() }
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
            subagents.removeAll { $0.id == agentID }

        case "Notification":
            let message = Self.clean(ev["message"] as? String ?? "")
            switch ev["notification_type"] as? String ?? "" {
            case "permission_prompt":
                if phase != .attention {
                    attention = Attention(kind: .permission, title: message.isEmpty ? "Needs your permission" : message)
                    setPhase(.attention, at: ts)
                }
            case "elicitation_dialog":
                attention = Attention(kind: .input, title: message.isEmpty ? "Waiting for your input" : message)
                setPhase(.attention, at: ts)
            case "idle_prompt":
                if phase == .working {
                    tool = nil
                    setPhase(.yourTurn, at: ts)
                }
            default:
                break
            }

        case "Stop":
            tool = nil
            attention = nil
            awaitedAgentCalls = []
            if let m = ev["last_assistant_message"] as? String, !m.isEmpty { lastMessage = Self.clean(m) }
            if let tasks = ev["background_tasks"] as? [[String: Any]] {
                applySnapshot(tasks, at: ts)
            } else {
                shells = []
                dropForegroundSubagents()
            }
            setPhase(.yourTurn, at: ts)

        case "StopFailure":
            tool = nil
            attention = nil
            awaitedAgentCalls = []
            let err = (ev["error_details"] as? String) ?? (ev["error"] as? String) ?? "The turn failed"
            lastMessage = Self.clean(err)
            setPhase(.error, at: ts)

        case "Interrupt":
            tool = nil
            attention = nil
            awaitedAgentCalls = []
            dropForegroundSubagents()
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

    private mutating func noteShell(_ ev: [String: Any], _ input: [String: Any], at ts: Date) {
        let command = Self.summarize("Bash", input)
        let id = (ev["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cmd:\(command)"
        guard !shells.contains(where: { $0.id == id }) else { return }
        shells.append(BackgroundShell(id: id, command: command, startedAt: ts))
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
        if let i = subagents.firstIndex(where: { $0.id == id }) {
            if subagents[i].description == nil { subagents[i].description = pending?.description }
            subagents[i].lastSeenAt = ts
            subagents[i].holds = true  // its own hook confirms the id
            return
        }
        subagents.insert(Subagent(id: id, type: type, description: pending?.description, startedAt: ts, lastSeenAt: ts,
                                  background: background), at: 0)
    }

    /// Records the tool a subagent ran, creating the subagent when its start was missed.
    private mutating func subagentTool(_ id: String, _ ev: [String: Any], _ toolName: String, _ input: [String: Any],
                                       at ts: Date) {
        if !subagents.contains(where: { $0.id == id }) {
            subagents.insert(Subagent(id: id, type: ev["agent_type"] as? String ?? "", startedAt: ts, lastSeenAt: ts,
                                      background: awaitedAgentCalls.isEmpty), at: 0)
        }
        guard let i = subagents.firstIndex(where: { $0.id == id }) else { return }
        subagents[i].lastSeenAt = ts
        subagents[i].holds = true
        guard !toolName.isEmpty else { return }
        subagents[i].tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
    }

    private mutating func raise(_ a: Attention, from agentID: String, at ts: Date) {
        attention = a
        noteAttentionOrigin(agentID)
        setPhase(.attention, at: ts)
    }

    /// Remembers where to return when the raising subagent clears it. Call before the phase moves.
    private mutating func noteAttentionOrigin(_ agentID: String?) {
        attentionFrom = agentID
        if agentID != nil, basePhase != .attention { phaseBeforeSubagentAttention = basePhase }
    }

    /// A subagent's own progress only clears an attention that same subagent raised. The main
    /// thread goes back to `.working`, or stays yielded when it was idle behind a background subagent.
    private mutating func clearAttention(raisedBy agentID: String, at ts: Date) {
        guard attention != nil, attentionFrom == agentID else { return }
        attention = nil
        let yielded = phaseBeforeSubagentAttention.flatMap { $0 == .yourTurn || $0 == .idle ? $0 : nil }
        phaseBeforeSubagentAttention = nil
        setPhase(yielded ?? .working, at: ts)
    }

    /// Seconds without an event attributed to a subagent before it is presumed gone. Claude
    /// fires no hook when a background subagent dies without a `SubagentStop`.
    static let subagentExpiry: TimeInterval = 30 * 60

    /// Removes one subagent without touching `updatedAt`. True when it was running.
    mutating func endSubagent(_ agentID: String) -> Bool {
        let before = subagents.count
        subagents.removeAll { $0.id == agentID }
        guard subagents.count != before else { return false }
        settle(at: updatedAt)
        return true
    }

    /// Drops subagents with no event for `subagentExpiry`. True when any were dropped.
    @discardableResult
    mutating func expireSubagents(now: Date) -> Bool {
        let before = subagents.count
        subagents.removeAll { now.timeIntervalSince($0.lastSeenAt) > Self.subagentExpiry }
        guard subagents.count != before else { return false }
        settle(at: now)
        return true
    }

    /// The main thread stopped or was interrupted: a foreground subagent cannot still be running.
    private mutating func dropForegroundSubagents() {
        subagents.removeAll { !$0.background }
    }

    /// Replaces both lists from a `Stop` payload's `background_tasks`.
    private mutating func applySnapshot(_ tasks: [[String: Any]], at ts: Date) {
        var newShells: [BackgroundShell] = []
        var newAgents: [Subagent] = []
        var claimed: Set<String> = []
        let taskIDs = Set(tasks.compactMap { $0["id"] as? String })
        for t in tasks {
            guard let id = t["id"] as? String, !id.isEmpty else { continue }
            let desc = (t["description"] as? String).map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }
            switch Self.taskKind(t) {
            case .shell:
                let command = Self.summarize("Bash", t["command"].map { ["command": $0] } ?? [:])
                let text = command.isEmpty ? (desc ?? "") : command
                // Snapshot ids cannot be correlated with tool_use_id, so fall back to the same
                // command from an earlier entry that no other task has claimed.
                let earlier = shells.first { $0.id == id }
                    ?? shells.first { $0.command == text && !claimed.contains($0.id) && !taskIDs.contains($0.id) }
                if let earlier { claimed.insert(earlier.id) }
                newShells.append(BackgroundShell(id: id, command: text, startedAt: earlier.map { min($0.startedAt, ts) } ?? ts))
            case .subagent:
                // Only subagents already known by their agent_id stay holding; the rest are shown.
                var sub = Subagent(id: id, type: t["agent_type"] as? String ?? "subagent", description: desc,
                                   startedAt: ts, lastSeenAt: ts, holds: false, background: true)
                if let known = subagents.first(where: { $0.id == id }) {
                    sub.tool = known.tool
                    sub.startedAt = min(known.startedAt, ts)
                    sub.holds = known.holds
                    sub.description = desc ?? known.description
                }
                newAgents.append(sub)
            case nil:
                break
            }
        }
        shells = newShells
        // Newest first; the snapshot lists oldest first, so reverse before the stable sort.
        subagents = newAgents.reversed().sorted { $0.startedAt > $1.startedAt }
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

    /// Tools that stop and wait for the human.
    static func blockingAttention(_ tool: String, _ input: [String: Any]) -> Attention? {
        switch tool {
        case "AskUserQuestion":
            let qs = input["questions"] as? [[String: Any]] ?? []
            let first = qs.first
            let q = clean(first?["question"] as? String ?? "")
            let opts = (first?["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            return Attention(
                kind: .question,
                title: qs.count > 1 ? "\(qs.count) questions for you" : "Question for you",
                detail: q.isEmpty ? nil : q,
                options: Array(opts.prefix(4))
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

    static func clean(_ s: String) -> String {
        let flat = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return flat.count > 600 ? String(flat.prefix(600)) + "…" : flat
    }
}

// MARK: - Titles

extension AgentSession {
    static let titleLimit = 80

    /// session_title -> found title -> headline of the first prompt -> nil. The folder never leads;
    /// the view renders `nil` as "New session".
    var displayTitle: String? {
        for candidate in [title, foundTitle] {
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
