import Foundation

/// A second copy of the model-picker's alias list and family rule: `ClaudeModelCatalog.aliases` and
/// `ClaudeModelCatalog.family` in `Sources/Bellhop/TaskModelCatalog.swift` at `f0835a1`
/// (`origin/feat/model-picker`, #56). That code lives in the app target, which `BellhopSupport`
/// cannot import, so the catalog's Claude model choices (plan A8) read this copy. `HarnessCatalogAliasTests`
/// pins it to #56's values. WP-S7 makes #56's code call this enum and deletes the duplicate, once
/// #56 is merged, leaving one copy.
public enum ClaudeModelAliases {
    /// Claude Code has no command that lists models, so these are the documented aliases, in #56's order.
    public static let aliases = ["opus", "sonnet", "haiku", "fable"]

    /// The alias itself, or `<family>` of a `claude-<family>-…` ID whose family is an alias; else nil.
    /// Case, surrounding space and a `[1m]` suffix are ignored, as #56's callers normalise first.
    public static func family(of id: String) -> String? {
        var normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix("[1m]") { normalized.removeLast(4) }
        if aliases.contains(normalized) { return normalized }
        let parts = normalized.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude", aliases.contains(String(parts[1])) else { return nil }
        return String(parts[1])
    }
}
