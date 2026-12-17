import Foundation

/// How an agent's native hook payload becomes the event Bellhop sends and spools. The canonical
/// form is Claude Code's hook schema v1; a dialect only maps into it, then every agent shares the
/// trimming and the spool rule.
public enum HookDialect: Equatable, Sendable {
    /// Claude Code's hook schema v1: the canonical form. Codex writes it too.
    case claudeV1

    /// Nil for an agent Bellhop has no hook dialect for.
    public static func of(_ agent: AgentID) -> HookDialect? {
        switch agent {
        case .claude, .codex: .claudeV1
        default: nil
        }
    }

    /// The native payload as a canonical v1 event, trimmed for the wire and the spool.
    public func event(from payload: [String: Any]) -> [String: Any] {
        Self.trimmed(canonical(payload))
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
    func canonical(_ payload: [String: Any]) -> [String: Any] {
        switch self {
        case .claudeV1: payload
        }
    }

    private static let stringLimit = 1500
    private static let messageLimit = 4000
    private static let listLimit = 20
    private static let depthLimit = 4
    private static let messageKeys = ["last_assistant_message", "prompt", "message", "error"]

    static func trimmed(_ event: [String: Any]) -> [String: Any] {
        var event = event
        // Tool output can be megabytes; Bellhop doesn't need it.
        event.removeValue(forKey: "tool_response")
        if let input = event["tool_input"] { event["tool_input"] = trim(input) }
        for key in messageKeys {
            guard let text = event[key] as? String else { continue }
            event[key] = key == "last_assistant_message" ? headAndTail(text) : clip(text, messageLimit)
        }
        return event
    }

    /// A final message keeps its beginning and its end, because an agent asks its question at the end. The app
    /// finds the join by its length and its offset (`LastMessageTail`), so these numbers are shared with it.
    private static func headAndTail(_ s: String) -> String {
        s.count > messageLimit ? String(s.prefix(1500)) + " … " + String(s.suffix(2500)) : s
    }

    private static func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

    private static func trim(_ v: Any, depth: Int = 0) -> Any {
        switch v {
        case let s as String: return clip(s, stringLimit)
        case let d as [String: Any]: return depth > depthLimit ? "…" : d.mapValues { trim($0, depth: depth + 1) }
        case let a as [Any]: return Array(a.prefix(listLimit)).map { trim($0, depth: depth + 1) }
        default: return v
        }
    }
}
