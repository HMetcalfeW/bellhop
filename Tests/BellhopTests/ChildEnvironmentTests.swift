import BellhopSupport
import Testing

struct ChildEnvironmentTests {
    private let parent = [
        "PATH": "/opt/homebrew/bin:/usr/bin", "HOME": "/Users/someone", "TMPDIR": "/var/folders/x/T/",
        "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "UTF-8",
        "GITHUB_TOKEN": "ghp_not_a_real_token", "OPENAI_API_KEY": "sk-not-real", "AWS_SECRET_ACCESS_KEY": "nope",
        "SSH_AUTH_SOCK": "/tmp/agent", "BELLHOP_HOME": "/tmp/bh", "CODEX_HOME": "/Users/someone/.codex-parent",
    ]

    @Test func aSecretLookingVariableIsNotPassed() {
        let env = ChildEnvironment.codexAppServer(from: parent, codexHome: "/tmp/codex-home")
        for key in ["GITHUB_TOKEN", "OPENAI_API_KEY", "AWS_SECRET_ACCESS_KEY", "SSH_AUTH_SOCK", "BELLHOP_HOME"] {
            #expect(env[key] == nil, "\(key) must not reach codex app-server")
        }
    }

    @Test func theNamedCodexHomeIsPassedNotTheParents() {
        let env = ChildEnvironment.codexAppServer(from: parent, codexHome: "/tmp/codex-home")
        #expect(env["CODEX_HOME"] == "/tmp/codex-home")
        #expect(ChildEnvironment.codexAppServer(from: [:], codexHome: "/tmp/h")["CODEX_HOME"] == "/tmp/h")
    }

    @Test func theVariablesCodexNeedsComeThrough() {
        let env = ChildEnvironment.codexAppServer(from: parent, codexHome: "/tmp/codex-home")
        for key in ChildEnvironment.codexAppServerKeys { #expect(env[key] == parent[key], "\(key)") }
        #expect(Set(env.keys) == Set(["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "CODEX_HOME"]))
    }

    @Test func proxyCertificateAndXDGVariablesComeThroughButATokenBesideThemDoesNot() {
        let extra = [
            "HTTPS_PROXY": "http://proxy.corp:3128", "HTTP_PROXY": "http://proxy.corp:3128",
            "ALL_PROXY": "socks5://proxy.corp:1080", "NO_PROXY": "localhost",
            "https_proxy": "http://proxy.corp:3128", "http_proxy": "http://proxy.corp:3128",
            "all_proxy": "socks5://proxy.corp:1080", "no_proxy": "localhost",
            "SSL_CERT_FILE": "/etc/ca.pem", "SSL_CERT_DIR": "/etc/certs", "NODE_EXTRA_CA_CERTS": "/etc/corp.pem",
            "XDG_CONFIG_HOME": "/x/config", "XDG_CACHE_HOME": "/x/cache",
            "XDG_DATA_HOME": "/x/data", "XDG_STATE_HOME": "/x/state",
        ]
        let env = ChildEnvironment.codexAppServer(from: parent.merging(extra) { $1 }, codexHome: "/tmp/h")
        for (key, value) in extra { #expect(env[key] == value, "\(key)") }
        #expect(env["GITHUB_TOKEN"] == nil)
        #expect(env["OPENAI_API_KEY"] == nil)
    }

    @Test func anAbsentVariableStaysAbsent() {
        let env = ChildEnvironment.codexAppServer(from: ["PATH": "/usr/bin"], codexHome: "/tmp/h")
        #expect(env == ["PATH": "/usr/bin", "CODEX_HOME": "/tmp/h"])
    }
}
