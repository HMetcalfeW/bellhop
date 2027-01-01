import Foundation

/// Maps an agent's hook payload to the canonical form, Claude Code's hook schema v1. Trimming and the
/// spool rule are then shared.
public enum HookDialect: Equatable, Sendable {
    /// Claude Code's hook schema v1: the canonical form. Codex writes it too.
    case claudeV1
    /// Antigravity CLI's hooks: camelCase protojson payloads that need mapping, and a reply on stdout.
    case agy

    public static func of(_ agent: AgentID) -> HookDialect? {
        switch agent {
        case .claude, .codex: .claudeV1
        case .agy: .agy
        default: nil
        }
    }

    /// Nil drops the event, neither sent nor spooled. `.claudeV1` never drops.
    public func event(from payload: [String: Any]) -> [String: Any]? {
        canonical(payload).map(Self.trimmed)
    }

    /// Evidence for the outer hook envelope, separate from the harness-supplied event.
    public func eventWithQuestionEllipses(from payload: [String: Any]) -> (event: [String: Any], wholeEllipses: UInt32)? {
        guard let event = canonical(payload) else { return nil }
        return (Self.trimmed(event), Self.wholeQuestionEllipses(in: event))
    }

    /// Stdout for this payload. Antigravity reads `{}` on a deciding event as an allow, so only events
    /// hooks.md lists as non-deciding get one. `PreToolUse` and unknown names get nothing, which leaves
    /// Antigravity's own prompt. Claude can add hook output to the model's context, so it gets none.
    public func reply(to payload: [String: Any]) -> String? {
        switch self {
        case .claudeV1: nil
        case .agy:
            switch payload["hookEventName"] as? String {
            case "SessionStart", "PreInvocation", "PostInvocation", "PostToolUse", "Stop": "{}"
            default: nil
            }
        }
    }

    public enum Spool: Equatable, Sendable {
        case write(String), remove(String), skip
    }

    /// An id that is not a plain name gets no file, so it cannot leave the spool directory.
    public static func spool(for event: [String: Any]) -> Spool {
        let id = event["session_id"] as? String ?? ""
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return .skip
        }
        let file = "\(id).json"
        return event["hook_event_name"] as? String == "SessionEnd" ? .remove(file) : .write(file)
    }

    // No default: a new dialect must say how it maps.
    func canonical(_ payload: [String: Any]) -> [String: Any]? {
        switch self {
        case .claudeV1: payload
        case .agy: Self.agyEvent(payload)
        }
    }

    // MARK: Antigravity

    /// An allowlist, so transcript paths, workspace lists and counters never leave agy's payload.
    private static func agyEvent(_ payload: [String: Any]) -> [String: Any]? {
        guard let id = payload["conversationId"] as? String, !id.isEmpty else { return nil }
        // A subagent conversation sends its own events, with the parent's id as `rootConversationId` (observed
        // live, not in hooks.md's common fields). It must not get a row.
        if let root = payload["rootConversationId"] as? String, !root.isEmpty, root != id { return nil }
        guard let name = payload["hookEventName"] as? String else { return nil }

        var event: [String: Any] = ["session_id": id]
        if let cwd = payload["cwd"] as? String { event["cwd"] = cwd }
        if let model = payload["modelName"] as? String { event["model"] = model }

        switch name {
        case "SessionStart":
            event["hook_event_name"] = "SessionStart"
            event["source"] = "startup"
        case "PreInvocation":
            // protojson omits a zero, so a missing count is the first model call of the turn.
            let count = payload["invocationNum"]
            guard count == nil || isZero(count) else { return nil }
            event["hook_event_name"] = "UserPromptSubmit"
            if let prompt = payload["lastUserInput"] as? String { event["prompt"] = prompt }
        case "PreToolUse", "PostToolUse":
            guard let call = payload["toolCall"] as? [String: Any], let tool = call["name"] as? String,
                  !tool.isEmpty else { return nil }
            event["hook_event_name"] = name
            if let callID = call["id"] as? String { event["tool_use_id"] = callID }
            addAgyTool(tool, args: call["args"], to: &event)
            if name == "PostToolUse", let error = payload["error"] as? String, !error.isEmpty {
                event["hook_event_name"] = "PostToolUseFailure"
                event["error"] = error
            }
        case "Stop":
            let error = payload["error"] as? String ?? ""
            switch payload["terminationReason"] as? String {
            case "ERROR":
                event["hook_event_name"] = "StopFailure"
                if !error.isEmpty { event["error"] = error }
            case "USER_CANCELED":
                event["hook_event_name"] = "Interrupt"
            default:
                // Antigravity stops its main loop while a subagent or background command runs, and only the
                // last Stop has fullyIdle true. So a dev server keeps the row working until it or the session
                // exits. An absent or non-boolean value keeps the Stop.
                if isFalse(payload["fullyIdle"]) { return nil }
                event["hook_event_name"] = "Stop"
            }
        default:
            return nil
        }
        return event
    }

    /// A JSON `false` decodes to an NSNumber that bridges to Int 0, so booleans are refused by type.
    private static func isZero(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue == 0
    }

    private static func isFalse(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return !number.boolValue
    }

    private static func addAgyTool(_ tool: String, args: Any?, to event: inout [String: Any]) {
        guard tool == "run_command" else {
            event["tool_name"] = tool
            if let args = args as? [String: Any] { event["tool_input"] = args }
            return
        }
        event["tool_name"] = "Bash"
        if let command = (args as? [String: Any])?["CommandLine"] as? String {
            event["tool_input"] = ["command": command]
        }
    }

    private static let stringLimit = 1500
    private static let messageLimit = 4000
    private static let listLimit = 20
    private static let depthLimit = 4
    private static let messageKeys = ["last_assistant_message", "prompt", "message", "error"]
    private static let truncationMark: Unicode.Scalar = "…"

    /// A tool-input cut is the full allowed prefix followed by the hook's mark. Count the prefix
    /// separately because a trailing Unicode prepend character can join the mark into its grapheme.
    public static func isClippedToolInputString(_ text: String, knownWhole: Bool = false) -> Bool {
        guard text.unicodeScalars.last == truncationMark else { return false }
        return String(text.unicodeScalars.dropLast()).count == stringLimit && (!knownWhole || text.count != stringLimit)
    }

    /// Bits for question positions whose whole wording would otherwise look like an old hook cut.
    public static let wholeQuestionEllipsesKey = "whole_question_ellipses"

    public static func wholeQuestionEllipsisMask(_ value: Any?) -> UInt32 {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let mask = UInt32(number.stringValue), mask < (1 << listLimit) else { return 0 }
        return mask
    }

    private static func wholeQuestionEllipses(in event: [String: Any]) -> UInt32 {
        guard event["tool_name"] as? String == "AskUserQuestion",
              let input = event["tool_input"] as? [String: Any], let items = input["questions"] as? [Any] else { return 0 }
        var mask: UInt32 = 0
        for (index, item) in items.prefix(listLimit).enumerated() {
            guard let question = (item as? [String: Any])?["question"] as? String,
                  question.unicodeScalars.last == truncationMark,
                  isLonger(question, than: stringLimit - 1), !isLonger(question, than: stringLimit),
                  isClippedToolInputString(question) else { continue }
            mask |= 1 << index
        }
        return mask
    }

    static func trimmed(_ event: [String: Any]) -> [String: Any] {
        var event = event
        // Only this hook says which pull requests a command opened, and it must read the command and
        // its output before either is cut.
        event.removeValue(forKey: openedPullRequestsKey)
        let opened = OpenedPullRequests.links(in: event)
        if !opened.isEmpty { event[openedPullRequestsKey] = opened }
        // Tool output can be megabytes; Bellhop doesn't need it.
        event.removeValue(forKey: "tool_response")
        event.removeValue(forKey: wholeQuestionEllipsesKey)
        if let input = event["tool_input"] { event["tool_input"] = trim(input) }
        // Only this hook speaks for the whole message: a flag that arrived in the payload is not trusted.
        event.removeValue(forKey: hadSecretKey)
        for key in messageKeys {
            guard let text = event[key] as? String else { continue }
            if key == "last_assistant_message" {
                // The cut below drops the middle, so the whole message is judged first. A message that
                // is not cut reaches the app whole, and the app judges it itself.
                if isLonger(text, than: messageLimit), containsSecret(text) { event[hadSecretKey] = true }
                event[key] = headAndTail(text)
            } else {
                event[key] = clip(text, messageLimit)
            }
        }
        return event
    }

    /// True only when a cut final message held a secret or was too long to scan, else absent. A verdict, never text.
    public static let hadSecretKey = "last_assistant_message_had_secret"

    /// One to five links of the pull requests a command opened, never other output. Absent when none.
    public static let openedPullRequestsKey = "opened_pull_requests"

    /// The most UTF-16 units (the pattern engine's unit) of a final message the hook scans. A longer one
    /// counts as holding a secret, which only costs its model summary. Measured on the release build, cost is
    /// linear: at this limit the slowest message found takes 0.35 s, and every rule's worst case added
    /// together about 1 s, inside the hook's 3-second alarm, after which it sends nothing. Stay under about
    /// 350,000: past roughly 380,000 name characters in a row, the key-and-value rule's lookahead runs out of
    /// engine stack and silently finds nothing.
    static let judgeLimit = 200_000

    /// Judged as the app judges text (`Redactor.prepared`), so a secret split by a zero-width character or a
    /// line break is found here as it is there.
    private static func containsSecret(_ text: String) -> Bool {
        guard text.utf16.count <= judgeLimit else { return true }
        return Redactor.containsSecret(Redactor.prepared(text))
    }

    /// A final message keeps its beginning and its end, because an agent asks its question at the end. The app
    /// finds the join by its length and its offset (`LastMessageTail`), so these numbers are shared with it.
    private static func headAndTail(_ s: String) -> String {
        isLonger(s, than: messageLimit) ? String(s.prefix(1500)) + " … " + String(s.suffix(2500)) : s
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        isLonger(s, than: n) ? String(s.prefix(n)) + String(truncationMark) : s
    }

    /// `s.count > n` without walking the rest of a long string: a tool call can carry a whole file, and the
    /// agent waits while the hook runs. Not `utf8.count` first: a string parsed from JSON walks itself
    /// for that when any of it is not ASCII.
    static func isLonger(_ s: String, than n: Int) -> Bool {
        guard let end = s.index(s.startIndex, offsetBy: n, limitedBy: s.endIndex) else { return false }
        return end != s.endIndex
    }

    private static func trim(_ v: Any, depth: Int = 0) -> Any {
        switch v {
        case let s as String: return clip(s, stringLimit)
        case let d as [String: Any]: return depth > depthLimit ? "…" : d.mapValues { trim($0, depth: depth + 1) }
        case let a as [Any]: return Array(a.prefix(listLimit)).map { trim($0, depth: depth + 1) }
        default: return v
        }
    }
}
