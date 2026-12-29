import Foundation

/// A child given one of these environments gets only allowlisted variables, so a token or API key
/// exported in the shell never reaches it. A child that inherits everything says why where it starts.
public enum ChildEnvironment {
    /// Only what `codex` children need. PATH lets a `#!/usr/bin/env node` launcher find `node`.
    /// HOME is where config and keychain lookups start, TMPDIR holds scratch files and LANG and
    /// LC_* give UTF-8. The proxy and CA variables let codex reach the network behind a corporate
    /// proxy (a proxy URL can carry its password). The XDG_* variables point at config and caches
    /// a user has moved. CODEX_HOME is not copied because the caller names the home.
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
