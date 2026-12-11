import Foundation

/// Claude's model aliases and the family rule, shared by the New Task model picker (in the app target,
/// which `BellhopSupport` cannot see) and the harness catalog's Claude model choices, so the two
/// cannot disagree about which IDs an alias stands for.
public enum ClaudeModelAliases {
    /// Claude Code has no command that lists models, so these are the documented aliases, in the
    /// order the picker lists them.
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
