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

struct AgentSession: Identifiable, Equatable {
    let id: String
    var agent = "claude"
    var cwd = ""
    var title: String?
    var model: String?
    var pid: Int32 = 0
    var tty: String?
    var env: [String: String] = [:]
    var phase: Phase = .idle
    var attention: Attention?
    var tool: ToolActivity?
    var lastPrompt: String?
    var lastMessage: String?
    var branch: String?
    var startedAt: Date
    var updatedAt: Date
    var phaseSince: Date

    init(id: String, at ts: Date) {
        self.id = id
        startedAt = ts
        updatedAt = ts
        phaseSince = ts
    }

    var project: String {
        cwd.isEmpty ? "session" : (cwd as NSString).lastPathComponent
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
    mutating func setPhase(_ p: Phase, at ts: Date) {
        if p != phase {
            phase = p
            phaseSince = ts
        }
    }

    mutating func apply(_ name: String, _ ev: [String: Any], at ts: Date) {
        updatedAt = ts
        if let c = ev["cwd"] as? String, !c.isEmpty { cwd = c }
        let toolName = ev["tool_name"] as? String ?? ""
        let input = ev["tool_input"] as? [String: Any] ?? [:]

        switch name {
        case "SessionStart":
            if let t = ev["session_title"] as? String, !t.isEmpty { title = Self.clean(t) }
            if let m = ev["model"] as? String, !m.isEmpty { model = m }
            if ev["source"] as? String != "compact" {
                attention = nil
                tool = nil
                setPhase(.idle, at: ts)
            }

        case "UserPromptSubmit":
            if let p = ev["prompt"] as? String { lastPrompt = Self.clean(p) }
            attention = nil
            tool = nil
            setPhase(.working, at: ts)

        case "PreToolUse":
            if let a = Self.blockingAttention(toolName, input) {
                attention = a
                setPhase(.attention, at: ts)
            } else {
                attention = nil
                tool = ToolActivity(name: toolName, summary: Self.summarize(toolName, input))
                setPhase(.working, at: ts)
            }

        case "PermissionRequest":
            if let a = Self.blockingAttention(toolName, input) {
                if attention == nil { attention = a }
            } else {
                attention = Attention(
                    kind: .permission,
                    title: "Allow \(Self.toolLabel(toolName))?",
                    detail: Self.summarize(toolName, input)
                )
            }
            setPhase(.attention, at: ts)

        case "PostToolUse":
            attention = nil
            setPhase(.working, at: ts)

        case "PostToolUseFailure":
            attention = nil
            if ev["is_interrupt"] as? Bool == true {
                tool = nil
                setPhase(.yourTurn, at: ts)
            } else {
                setPhase(.working, at: ts)
            }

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
            if let m = ev["last_assistant_message"] as? String, !m.isEmpty { lastMessage = Self.clean(m) }
            setPhase(.yourTurn, at: ts)

        case "StopFailure":
            tool = nil
            attention = nil
            let err = (ev["error_details"] as? String) ?? (ev["error"] as? String) ?? "The turn failed"
            lastMessage = Self.clean(err)
            setPhase(.error, at: ts)

        case "Interrupt":
            tool = nil
            attention = nil
            setPhase(.yourTurn, at: ts)

        default:
            break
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
