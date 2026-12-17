import BellhopSupport
import Foundation

/// Display names for the models and harnesses a session can run under. Pure functions.
enum ModelNames {
    private static let families: Set<String> = ["opus", "sonnet", "haiku", "fable"]

    /// "claude-sonnet-5-5" -> "Sonnet 5.5"; a bare alias ("opus") is capitalized; any other id is
    /// shown trimmed and unchanged ("gpt-6.2-sol"); blank or nil is nil.
    static func display(_ id: String?) -> String? {
        guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if families.contains(lower) { return lower.capitalized }
        return claudeName(lower) ?? raw
    }

    /// `claude-<family>-<major>[-<minor>][-<yyyymmdd>][[1m]]`, else nil.
    private static func claudeName(_ id: String) -> String? {
        var s = id
        if s.hasSuffix("]"), let open = s.lastIndex(of: "[") { s = String(s[..<open]) }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0] == "claude", families.contains(parts[1]) else { return nil }
        var rest = Array(parts.dropFirst(2))
        if rest.count > 1, isDigits(rest[rest.count - 1]), rest[rest.count - 1].count == 8 { rest.removeLast() }
        guard (1...2).contains(rest.count), rest.allSatisfy({ isDigits($0) && $0.count <= 2 }) else { return nil }
        return parts[1].capitalized + " " + rest.joined(separator: ".")
    }

    private static func isDigits(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy(\.isNumber) }
}

enum Harness {
    /// Which harness runs a session: Claude Code, Antigravity CLI, or Codex as the terminal client,
    /// the VS Code extension, or (origin not known) plain "Codex".
    static func label(agent: String, origin: CodexOrigin) -> String {
        switch agent {
        case "claude": return "Claude Code"
        case AgentID.agy.rawValue: return AgentDescriptor.agy.name
        case CodexHistory.agent:
            switch origin {
            case .cli: return "Codex CLI"
            case .vscode: return "Codex · VS Code"
            case .unknown: return "Codex"
            }
        default: return agent.isEmpty ? "Agent" : agent.capitalized
        }
    }
}
