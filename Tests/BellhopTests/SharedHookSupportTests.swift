@testable import BellhopSupport
import Foundation
import Testing

/// A KERN_PROCARGS2 block: Int32 argc, the exec path, NUL padding, the argv, then the environment.
private func procArgs(argc: Int32 = 1, argv: [String] = ["codex"], env: [String]) -> [UInt8] {
    var raw = withUnsafeBytes(of: argc) { Array($0) }
    raw += Array("/bin/codex".utf8) + [0, 0]
    for entry in argv + env { raw += Array(entry.utf8) + [0] }
    return raw
}

private let planted = "sk-planted-not-a-real-key"

@Suite struct HookEnvironmentReadTests {
    @Test func theHookKeyIsReturnedAndNothingElse() {
        let raw = procArgs(env: ["PATH=/usr/bin", "OPENAI_API_KEY=\(planted)", "CODEX_HOME=/tmp/codex-home",
                                 "GITHUB_TOKEN=\(planted)", "CODEX_HOME_EXTRA=x"])
        let env = ProcessTree.parseEnvironment(raw, keys: ["CODEX_HOME"])
        #expect(env == ["CODEX_HOME": "/tmp/codex-home"])
        let dump = String(describing: env as Any)
        #expect(!dump.contains(planted) && !dump.contains("OPENAI_API_KEY") && !dump.contains("GITHUB_TOKEN"))
    }

    @Test func aSecretIsReturnedOnlyWhenItsKeyIsNamed() {
        let raw = procArgs(env: ["OPENAI_API_KEY=\(planted)", "CODEX_HOME=/tmp/h"])
        #expect(ProcessTree.parseEnvironment(raw, keys: ["CODEX_HOME"])?["OPENAI_API_KEY"] == nil)
        #expect(ProcessTree.parseEnvironment(raw, keys: [])?.isEmpty == true)
        #expect(ProcessTree.parseEnvironment(raw, keys: ["OPENAI_API_KEY"])?["OPENAI_API_KEY"] == planted)
    }

    @Test func malformedBlocksAreHandledWithoutCrashing() {
        #expect(ProcessTree.parseEnvironment([], keys: ["CODEX_HOME"]) == nil)
        #expect(ProcessTree.parseEnvironment([1, 0, 0], keys: ["CODEX_HOME"]) == nil)
        #expect(ProcessTree.parseEnvironment(procArgs(argc: 0, env: ["CODEX_HOME=/h"]), keys: ["CODEX_HOME"]) == nil)
        // Entries without `=` are skipped; an empty value is still a value.
        let odd = procArgs(env: ["NOEQUALS", "CODEX_HOME=", "=orphan"])
        #expect(ProcessTree.parseEnvironment(odd, keys: ["CODEX_HOME", "NOEQUALS", ""]) == ["CODEX_HOME": "", "": "orphan"])
        // argc claims more arguments than the block holds: nothing follows them.
        #expect(ProcessTree.parseEnvironment(procArgs(argc: 9, env: ["CODEX_HOME=/h"]), keys: ["CODEX_HOME"])?.isEmpty == true)
        // Cut off in the middle of the last string, with no terminating NUL.
        let cut = Array(procArgs(env: ["CODEX_HOME=/tmp/codex-home"]).dropLast())
        #expect(ProcessTree.parseEnvironment(cut, keys: ["CODEX_HOME"]) == ["CODEX_HOME": "/tmp/codex-home"])
    }

    @Test func aProcessThatIsGoneHasNoEnvironment() {
        #expect(ProcessTree.environment(of: Int32.max, keys: ["CODEX_HOME"]) == nil)
    }
}

@Suite struct SharedProcessTableTests {
    @Test func theListedProcessesIncludeThisOneAndFilterByUser() {
        let me = getpid()
        #expect(ProcessTree.kernelProcesses().contains { $0.kp_proc.p_pid == me })
        let mine = ProcessTree.kernelProcesses(uid: getuid())
        #expect(mine.contains { $0.kp_proc.p_pid == me })
        #expect(mine.allSatisfy { $0.kp_eproc.e_ucred.cr_uid == getuid() })
    }

    @Test func oneProcessByPid() throws {
        let entry = try #require(ProcessTree.entry(of: getpid()))
        #expect(entry.pid == getpid() && entry.ppid == getppid() && !entry.comm.isEmpty)
        let listed = try #require(ProcessTree.kernelProcesses().first { $0.kp_proc.p_pid == getpid() })
        #expect(ProcessTree.name(of: listed) == entry.comm)
        #expect(ProcessTree.entry(of: Int32.max) == nil)
    }

    @Test func theAgentWalkSkipsShellsAndStopsAtANonShell() throws {
        #expect(ProcessTree.firstNonShell(from: Int32.max) == nil)
        // The test runner is not a shell, so it is its own agent.
        #expect(ProcessTree.firstNonShell(from: getpid())?.pid == getpid())
        // A shell blocked on its stdin: the walk starts at the shell and lands on this process.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/zsh")
        child.arguments = ["-c", "read line"]
        let input = Pipe()
        child.standardInput = input
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        #expect(ProcessTree.entry(of: child.processIdentifier)?.comm == "zsh")
        #expect(ProcessTree.firstNonShell(from: child.processIdentifier)?.pid == getpid())
    }
}

@Suite struct SharedCodexLocatorTests {
    private let systemCodex = "/opt/homebrew/bin/codex"

    @Test func theAppAlwaysSearchesTheSystemDirectories() {
        let found = CodexLocator.resolve(environment: ["BELLHOP_HOME": "/tmp/redirected"], home: URL(fileURLWithPath: "/nonexistent/home"),
                                         isExecutable: { $0 == systemCodex })
        #expect(found?.source == "/opt/homebrew/bin")
    }

    @Test func theHookDropsTheSystemDirectoriesWhenBellhopHomeIsSet() {
        #expect(CodexLocator.systemBinDirs(forHook: [:]) == CodexLocator.systemBinDirs)
        #expect(CodexLocator.systemBinDirs(forHook: ["BELLHOP_HOME": ""]) == CodexLocator.systemBinDirs)
        #expect(CodexLocator.systemBinDirs(forHook: ["BELLHOP_HOME": "/tmp/redirected"]).isEmpty)

        let home = URL(fileURLWithPath: "/nonexistent/home")
        func hookFind(_ env: [String: String]) -> CodexLocator.Found? {
            CodexLocator.resolve(environment: env, home: home, systemBinDirs: CodexLocator.systemBinDirs(forHook: env),
                                 isExecutable: { $0 == systemCodex })
        }
        #expect(hookFind([:])?.source == "/opt/homebrew/bin")
        #expect(hookFind(["BELLHOP_HOME": "/tmp/redirected"]) == nil)
        let override = hookFind(["BELLHOP_HOME": "/tmp/redirected", "BELLHOP_CODEX": "/x/codex"])
        #expect(override == nil, "an override that is not executable is not used")
    }

    @Test func theBundledCodexIsFoundByNumericVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-shared-ext-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func install(_ dir: String, executable: Bool) throws {
            let bin = root.appendingPathComponent(dir).appendingPathComponent("bin/darwin-arm64", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let file = bin.appendingPathComponent("codex")
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path)
        }
        #expect(CodexLocator.bundled(in: root) == nil)
        try install("openai.chatgpt-26.9.1-darwin-arm64", executable: true)
        try install("openai.chatgpt-26.10.0-darwin-arm64", executable: true)
        try install("someone.else-99.0.0", executable: true)
        #expect(CodexLocator.bundled(in: root)?.path.contains("openai.chatgpt-26.10.0-darwin-arm64") == true)
        try install("openai.chatgpt-27.0.0-darwin-arm64", executable: false)
        #expect(CodexLocator.bundled(in: root)?.path.contains("openai.chatgpt-26.10.0-darwin-arm64") == true,
                "a newer extension whose codex is not executable is skipped")
    }

    @Test func versionOrderIsNumericWithNameAsTiebreak() {
        #expect(CodexLocator.versionLess("26.9.1", "26.10.0"))
        #expect(!CodexLocator.versionLess("26.10.0", "26.9.1"))
        #expect(CodexLocator.versionLess("1.0", "1.0.1"))
        #expect(!CodexLocator.versionLess("1.0.1", "1.0"))
        #expect(CodexLocator.versionLess("26.1-darwin-arm64", "26.1-darwin-x64"))
        #expect(!CodexLocator.versionLess("26.1", "26.1"))
    }
}
