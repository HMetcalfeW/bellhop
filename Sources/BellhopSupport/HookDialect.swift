import Foundation

/// How an agent's native hook payload becomes the event Bellhop sends and spools. The canonical
/// form is Claude Code's hook schema v1; a dialect only maps into it, then every agent shares the
/// trimming and the spool rule.
public enum HookDialect: Equatable, Sendable {
    /// Claude Code's hook schema v1: the canonical form. Codex writes it too.
    case claudeV1
    /// Antigravity CLI's hooks: camelCase protojson payloads that need mapping, and a reply on stdout.
    case agy

    /// Nil for an agent Bellhop has no hook dialect for.
    public static func of(_ agent: AgentID) -> HookDialect? {
        switch agent {
        case .claude, .codex: .claudeV1
        case .agy: .agy
        default: nil
        }
    }

    /// The native payload as a canonical v1 event, trimmed for the wire and the spool. Nil drops the
    /// event: nothing is sent and nothing is spooled. `.claudeV1` never drops.
    public func event(from payload: [String: Any]) -> [String: Any]? {
        canonical(payload).map(Self.trimmed)
    }

    /// Evidence for the outer hook envelope, separate from the harness-supplied event.
    public func eventWithQuestionEllipses(from payload: [String: Any]) -> (event: [String: Any], wholeEllipses: UInt32)? {
        guard let event = canonical(payload) else { return nil }
        return (Self.trimmed(event), Self.wholeQuestionEllipses(in: event))
    }

    /// What the hook prints on stdout for this native payload, or nil to print nothing. Antigravity
    /// parses stdout as JSON and treats `{}` on a decision-bearing event as an allow, so only the
    /// events hooks.md lists as non-deciding get a reply; `PreToolUse` and any name Bellhop does not
    /// know get no output at all (an empty reply fails open and leaves its own prompt in place).
    /// Claude can add hook stdout to the model's context, so it gets none.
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

    /// What to do with the spool file of one event.
    public enum Spool: Equatable, Sendable {
        case write(String), remove(String), skip
    }

    /// The spool file an event writes or removes, by its canonical `session_id` and `hook_event_name`.
    /// An id that is not a plain name (separators, dots, spaces) gets no file, so it cannot leave the
    /// spool directory.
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

    /// An allowlist mapping: only the fields below reach the canonical event, so transcript paths,
    /// workspace lists and counters never leave the agy process's payload.
    private static func agyEvent(_ payload: [String: Any]) -> [String: Any]? {
        guard let id = payload["conversationId"] as? String, !id.isEmpty else { return nil }
        // A subagent conversation emits its own SessionStart, PreInvocation and Stop, with its own
        // conversationId and the parent's conversationId as rootConversationId (observed live); a row
        // for it would be wrong. hooks.md's common fields do not list the field; the name is the
        // protojson spelling.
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
                // Antigravity ends the main loop while a subagent or background command still runs and
                // wakes the agent again when it finishes; only the last Stop reports fullyIdle true. A
                // background process that never ends (a dev server) keeps the row working until it ends
                // or the session process exits. An absent or non-boolean value keeps the Stop.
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

    /// True only for a JSON boolean false; the number 0 and the string "false" are not.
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
                  question.unicodeScalars.last == truncationMark, question.count == stringLimit,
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
                if text.count > messageLimit, containsSecret(text) { event[hadSecretKey] = true }
                event[key] = headAndTail(text)
            } else {
                event[key] = clip(text, messageLimit)
            }
        }
        return event
    }

    /// Set to true on the event when the full final message held a secret and the hook cut it; absent
    /// otherwise. It carries a verdict only, never any text.
    public static let hadSecretKey = "last_assistant_message_had_secret"

    /// The links of the pull requests a finished command opened, one to five strings; absent when there
    /// are none. It carries links only, never other text of the command's output.
    public static let openedPullRequestsKey = "opened_pull_requests"

    /// The most UTF-16 units of a final message the hook scans, the unit the pattern engine works in. The hook
    /// has three seconds before its alarm ends it without sending anything. Scanning stops at the first
    /// match, so the cost is that of a message with no secret. Measured on the release build at 200,000 units,
    /// the slowest messages found take 0.35 s (a run of `A=`) and ordinary, accented, CJK, emoji and
    /// combining-mark text 0.03 to 0.13 s, linear in length. Adding the slowest message for each rule
    /// together, which no single message can reach, gives about 1 s at this limit. A message past it is not
    /// scanned and counts as holding a secret, which only costs the model summary for a message of that size.
    ///
    /// The limit must also stay under about 350,000 units: past roughly 380,000 name characters in a row the
    /// key-and-value rule's lookahead runs out of engine stack and quietly finds nothing.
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
        s.count > messageLimit ? String(s.prefix(1500)) + " … " + String(s.suffix(2500)) : s
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + String(truncationMark) : s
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
