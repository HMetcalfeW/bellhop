import Foundation

/// Helpers get only allowlisted variables, so a token or API key
/// exported in the shell never reaches one.
public enum ChildEnvironment {
    /// Only what `codex` children need. PATH finds `node` for a `#!/usr/bin/env node` launcher,
    /// HOME serves config and keychain lookups, TMPDIR scratch files and LANG/LC_* UTF-8. Proxy
    /// and CA variables get codex through a corporate proxy (a proxy URL can carry its password).
    /// XDG_* keeps a user's moved config and caches. CODEX_HOME is not
    /// copied: the caller names the home.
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
