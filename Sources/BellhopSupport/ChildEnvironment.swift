import Foundation

/// The environment a spawned helper gets. The process environment is read only through an
/// allowlist: a token or API key the user exported in their shell never reaches a child.
public enum ChildEnvironment {
    /// What `codex app-server` needs to run hooks/list and the trust write, and nothing more:
    /// - PATH: the codex launcher is often a `#!/usr/bin/env node` script and finds node on it.
    /// - HOME: user-level config and keychain lookups resolve from it.
    /// - TMPDIR: the per-user macOS temp directory for its scratch files.
    /// - LANG, LC_ALL, LC_CTYPE: UTF-8 handling of paths and JSON.
    /// - Proxy and CA variables (HTTPS_PROXY, HTTP_PROXY, ALL_PROXY, NO_PROXY in both cases,
    ///   SSL_CERT_FILE, SSL_CERT_DIR, NODE_EXTRA_CA_CERTS): codex may need the network at startup,
    ///   and behind a corporate proxy it cannot reach it without them. They name hosts and file
    ///   paths, not credentials.
    /// - XDG_CONFIG_HOME, XDG_CACHE_HOME, XDG_DATA_HOME, XDG_STATE_HOME: where a user who moved
    ///   those directories keeps codex's config and caches.
    /// CODEX_HOME is not copied; the caller names the home it wants. Everything else is dropped.
    public static let codexAppServerKeys = [
        "PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
        "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
    ]

    public static func codexAppServer(from parent: [String: String], codexHome: String) -> [String: String] {
        var env = parent.filter { codexAppServerKeys.contains($0.key) }
        env["CODEX_HOME"] = codexHome
        return env
    }
}
