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
        #expect(Set(env.keys) == Set(ChildEnvironment.codexAppServerKeys + ["CODEX_HOME"]))
    }

    @Test func anAbsentVariableStaysAbsent() {
        let env = ChildEnvironment.codexAppServer(from: ["PATH": "/usr/bin"], codexHome: "/tmp/h")
        #expect(env == ["PATH": "/usr/bin", "CODEX_HOME": "/tmp/h"])
    }
}
