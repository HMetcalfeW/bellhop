import Foundation

/// The environment a spawned helper gets. The process environment is read only through an
/// allowlist: a token or API key the user exported in their shell never reaches a child.
public enum ChildEnvironment {
    /// What `codex app-server` needs to run hooks/list and the trust write, and nothing more:
    /// - PATH: the codex launcher is often a `#!/usr/bin/env node` script and finds node on it.
    /// - HOME: user-level config and keychain lookups resolve from it.
    /// - TMPDIR: the per-user macOS temp directory for its scratch files.
    /// - LANG, LC_ALL, LC_CTYPE: UTF-8 handling of paths and JSON.
    /// CODEX_HOME is not copied; the caller names the home it wants.
    public static let codexAppServerKeys = ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"]

    public static func codexAppServer(from parent: [String: String], codexHome: String) -> [String: String] {
        var env = parent.filter { codexAppServerKeys.contains($0.key) }
        env["CODEX_HOME"] = codexHome
        return env
    }
}
