import Foundation

/// Shared by the New Task picker and the harness catalog, so they agree
/// on which IDs an alias stands for.
public enum ClaudeModelAliases {
    /// Claude Code cannot list models, so these are the documented aliases, in picker order.
    public static let aliases = ["opus", "sonnet", "haiku", "fable"]

    /// The alias itself, or `<family>` of a `claude-<family>-…` ID whose family is an alias; else nil.
    /// Case, surrounding space and a `[1m]` suffix are ignored, so a caller need not normalise first.
    public static func family(of id: String) -> String? {
        var normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix("[1m]") { normalized.removeLast(4) }
        if aliases.contains(normalized) { return normalized }
        let parts = normalized.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude", aliases.contains(String(parts[1])) else { return nil }
        return String(parts[1])
    }
}
