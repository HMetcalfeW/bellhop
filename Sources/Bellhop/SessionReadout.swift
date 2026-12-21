import Foundation

/// A local presentation of what Bellhop has heard from a session.
struct SessionReadout: Identifiable, Equatable {
    enum State: Equatable {
        case request(Request)
        case needsYou
        case failed
        case working
        case ready
        case yourTurn
        case unknown
    }

    struct Request: Equatable {
        enum Source: Equatable {
            case main
            case subagent(name: String?)
        }

        let kind: AttentionKind
        let source: Source
        /// Only questions and input requests get a preview. Permission and plan review use the
        /// existing approval or terminal paths, which hold the original request when available.
        let preview: String?
    }

    struct Action: Equatable {
        enum Source: Equatable {
            case main
            case subagent(name: String?)
            case session
        }

        let verb: String
        let object: String?
        let source: Source
    }

    enum Freshness: Equatable {
        case fresh(age: TimeInterval)
        case stale(age: TimeInterval)
        case unknown

        var isFresh: Bool {
            if case .fresh = self { return true }
            return false
        }

        var isStale: Bool {
            if case .stale = self { return true }
            return false
        }
    }

    struct Event: Equatable {
        enum Kind: Equatable {
            case promptSubmitted
            case subagentObserved(name: String?)
        }

        let kind: Kind
        let at: Date
    }

    let id: String
    let task: String?
    let taskIsDisambiguated: Bool
    let project: String?
    let agent: String?
    let model: String?
    let branch: String?
    let pullRequest: String?
    let state: State
    /// The last known tool observation or a session-level work summary.
    let lastAction: Action?
    /// Age of the latest session observation, which can be newer than `lastAction`.
    let freshness: Freshness
    let recentEvents: [Event]

    struct DetailLine: Equatable {
        let label: String
        let text: String
        var isCommand = false
    }

    static func detailLines(for session: AgentSession, leadingQuestion: QuestionIndex.Entry? = nil) -> [DetailLine] {
        var lines: [DetailLine] = []
        if let question = leadingQuestion, question.sessionID == session.id {
            // Attention.options describes only the first question in its own request.
            if question.id.position == 0, let attention = session.questionAttention(for: question.id.requestID),
               let line = requestLine(attention, label: "Question") {
                lines.append(line)
            }
            if let attention = session.attention, attention.kind != .question {
                let label = attention.isPermission ? "Separate permission" : "Separate request"
                lines.append(requestLine(attention, label: label) ?? DetailLine(label: label, text: "Review in session"))
            }
        } else if session.phase == .attention, let attention = session.attention, let line = requestLine(attention) {
            lines.append(line)
        }
        if session.phase == .yourTurn || session.phase == .error,
           let result = safeLine(session.lastMessage, limit: 512) {
            lines.append(DetailLine(label: "Result", text: plainActivity(result)))
        }
        let runningShells = session.shells.filter { $0.endedAt == nil }.suffix(3)
        if session.phase == .working, let tool = session.tool, tool.name == "Bash",
           !runningShells.contains(where: { $0.id == tool.backgroundShellID }),
           let command = safeLine(tool.summary, limit: 512) {
            lines.append(DetailLine(label: "Shell", text: command, isCommand: true))
        }
        lines += runningShells.compactMap { shell in
            let raw = shell.script.isEmpty ? shell.command : shell.script
            guard let command = safeLine(raw, limit: 512) else { return nil }
            return DetailLine(label: "Background shell", text: command, isCommand: true)
        }
        return lines
    }

    private static func requestLine(_ attention: Attention, label: String = "Request") -> DetailLine? {
        if let notice = attention.restartDetailsNotice { return DetailLine(label: label, text: notice) }
        if attention.kind == .question {
            return safeLine(RowText.optionHintsText(attention.options), limit: 512).map { DetailLine(label: "Choices", text: $0) }
        }
        return safeLine(attention.detail, limit: 512).map { DetailLine(label: label, text: $0, isCommand: attention.isPermission) }
    }

    static func staleRequestAccessibilityDetails(for session: AgentSession) -> String? {
        guard session.possiblyStaleApproval, let attention = session.attention else { return nil }
        if let notice = attention.restartDetailsNotice { return notice }
        guard attention.kind == .question else { return nil }
        return requestLine(attention)?.text
    }

    static func plainActivity(_ text: String) -> String {
        // Keep only rendered characters. Links in agent text never become controls in the island.
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let inline = try? AttributedString(markdown: text, options: options) else { return text }
        let plain = String(inline.characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return plain.isEmpty ? text : plain
    }

    static let staleAfter: TimeInterval = 5 * 60
    private static let lineLimit = 120

    /// Use the same title and folder disambiguation as the live list, with a required clock and home
    /// path so callers can project a frozen list or build fixtures without consulting the system.
    static func make(_ sessions: [AgentSession], now: Date, home: String) -> [SessionReadout] {
        let titles = taskTitles(sessions)
        let meta = SessionLabels.meta(sessions, home: home)
        return sessions.map { session in
            let freshness = freshness(at: session.updatedAt, now: now)
            let state = state(for: session, freshness: freshness)
            let folder = meta[session.id]?.folder ?? (session.cwd.isEmpty ? nil : session.location(home: home))
            let title = titles[session.id]
            return SessionReadout(
                id: session.id, task: title?.text, taskIsDisambiguated: title?.isDisambiguated == true,
                project: safeLine(folder),
                agent: session.agent.isEmpty ? nil : safeLine(session.harnessLabel), model: safeLine(session.modelLabel),
                branch: safeLine(session.checkout?.head.label ?? session.branch),
                pullRequest: safeLine(meta[session.id]?.pullRequest), state: state,
                lastAction: state == .working ? action(for: session) : nil,
                freshness: freshness, recentEvents: recentEvents(for: session, now: now)
            )
        }
    }

    static func freshness(at event: Date, now: Date) -> Freshness {
        let age = now.timeIntervalSince(event)
        guard event > .distantPast, age.isFinite, age >= 0 else { return .unknown }
        return age < staleAfter ? .fresh(age: age) : .stale(age: age)
    }

    private static func state(for session: AgentSession, freshness: Freshness) -> State {
        switch session.phase {
        case .attention:
            guard let attention = session.attention else { return .needsYou }
            let source: Request.Source = session.attentionFrom.map { id in
                .subagent(name: safeLine(session.subagents.first { $0.id == id }?.type))
            } ?? .main
            let preview: String?
            switch attention.kind {
            case .question, .input:
                preview = safeLine(attention.detail ?? attention.title)
            case .permission, .plan:
                preview = nil
            }
            return .request(Request(kind: attention.kind, source: source, preview: preview))
        case .error: return .failed
        case .working: return freshness.isFresh ? .working : .unknown
        case .idle: return session.lastSessionStartAt > .distantPast ? .ready : .unknown
        case .yourTurn: return .yourTurn
        }
    }

    private static func action(for session: AgentSession) -> Action? {
        // Tools carry no timestamps, so a child observed at the latest update could still have
        // been followed by a parent tool at the same time.
        let latestChildren = session.subagents.filter { $0.holds && $0.lastSeenAt == session.updatedAt }
        if session.tool == nil, latestChildren.count == 1, let child = latestChildren.first, let tool = child.tool {
            return action(for: tool, source: .subagent(name: safeLine(child.type)))
        }
        if let summary = session.subagentActivity {
            return Action(verb: summary, object: nil, source: .session)
        }
        guard latestChildren.isEmpty, let tool = session.tool else { return nil }
        return action(for: tool, source: .main)
    }

    private static func action(for tool: ToolActivity, source: Action.Source) -> Action? {
        // Only file tools are known to have a basename as their summary. Other summaries can be
        // shortened commands, search text or tool input, and do not describe the tool's outcome.
        switch tool.name {
        case "Read": return Action(verb: "Requested read", object: safeLine(tool.summary), source: source)
        case "Edit", "MultiEdit", "NotebookEdit":
            return Action(verb: "Requested edit", object: safeLine(tool.summary), source: source)
        case "Write": return Action(verb: "Requested write", object: safeLine(tool.summary), source: source)
        case "Bash": return Action(verb: "Called shell", object: nil, source: source)
        default:
            guard let name = safeLine(AgentSession.toolLabel(tool.name)) else { return nil }
            return Action(verb: "Called tool", object: name, source: source)
        }
    }

    static func recentEvents(for session: AgentSession, now: Date) -> [Event] {
        let since = max(session.lastSessionStartAt, session.lastPromptAt ?? session.startedAt)
        func includes(_ date: Date) -> Bool {
            date >= since && date <= session.updatedAt && freshness(at: date, now: now).isFresh
        }
        // A retained child without `startSeen` may be a task snapshot or be inferred from a tool.
        // With a start hook, `startedAt` is the first observation, even if a tool arrived earlier.
        var events = session.subagents.filter { $0.startSeen && includes($0.startedAt) }.map {
            Event(kind: .subagentObserved(name: safeLine($0.type)), at: $0.startedAt)
        }
        if let prompt = session.lastPromptAt, includes(prompt) {
            events.append(Event(kind: .promptSubmitted, at: prompt))
        }
        return Array(events.sorted { $0.at > $1.at }.prefix(2))
    }

    static func taskTitles(_ sessions: [AgentSession]) -> [String: (text: String, isDisambiguated: Bool)] {
        // The title projection can silently cut text in the middle of a secret. Clean its inputs
        // first, preserving the existing precedence and disambiguation of the resulting labels.
        let candidates = sessions.map { session in
            var copy = session
            copy.title = safeLine(session.title)
            copy.foundTitle = safeLine(session.foundTitle)
            copy.smartTitle = safeLine(session.smartTitle)
            copy.generatedTitle = safeLine(session.generatedTitle)
            copy.firstPrompt = session.userPromptSerial == 1 && session.lastPromptHadSecret
                ? nil : safeLine(session.firstPrompt)
            copy.tty = safeLine(session.tty)
            return copy
        }
        let labels = SessionLabels.titles(candidates)
        return candidates.reduce(into: [:]) { result, candidate in
            let observed = candidate.displayTitle
            if let observed { result[candidate.id] = (observed, false) }
            let title = observed ?? SessionLabels.placeholder
            let prefix = title + RowText.metaSeparator
            guard let label = labels[candidate.id], label.hasPrefix(prefix) else { return }
            // The headline may end in a display ellipsis. The remaining untrusted source is the
            // ID fallback, which must be checked whole before revealing even a short prefix.
            let suffix = String(label.dropFirst(prefix.count))
            guard suffix == candidate.tty || safeLine(candidate.id) == candidate.id else { return }
            let ending = String((RowText.metaSeparator + suffix).prefix(lineLimit / 2))
            let available = lineLimit - ending.count
            let heading = title.count <= available ? title : String(title.prefix(available - 1)) + "…"
            result[candidate.id] = (heading + ending, true)
        }
    }

    private static func safeLine(_ raw: String?, limit: Int = lineLimit) -> String? {
        guard let text = SmartText.sanitize(raw, limit: limit), !text.isEmpty else { return nil }
        return text
    }
}
