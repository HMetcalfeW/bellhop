import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// Stands in for the hook binary: records the subcommands and lets the test answer them.
final class FakeHookRunner {
    var calls: [[String]] = []
    var pending: [(Int32, String) -> Void] = []

    var runner: CodexHooks.Runner {
        { exe, args, completion in
            #expect(exe == "/fake/bellhop-hook")
            self.calls.append(args)
            self.pending.append(completion)
        }
    }

    func answer(_ index: Int, _ code: Int32, _ output: String = "") { pending[index](code, output) }
}

private func hooksFile(_ contents: String?) -> URL {
    let dir = TestEnv.temporaryDirectory
        .appendingPathComponent("bellhop-codexhooks-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("hooks.json")
    if let contents { try? Data(contents.utf8).write(to: url) }
    return url
}

private let installedJSON = #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"'/A/bellhop-hook' codex"}]}]}}"#

/// A clock the test moves by hand.
final class FakeClock {
    var date = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
}

private func make(_ file: URL, _ fake: FakeHookRunner, clock: FakeClock = FakeClock()) -> CodexHooks {
    CodexHooks(binary: "/fake/bellhop-hook", hooksURL: { file }, runner: fake.runner, now: { clock.date })
}

@Suite struct CodexHookStateTests {
    @Test(arguments: [
        (Int32(0), CodexHookState.active), (1, .notInstalled), (2, .untrusted),
        (3, .needsReload), (4, .trustUnknown), (5, .error),
    ])
    func exitCodeMapsToState(_ code: Int32, _ state: CodexHookState) {
        #expect(CodexHookState(exitCode: code) == state)
    }

    @Test(arguments: [
        ("Codex hooks: 10/10 events installed, trusted, outdated", true),
        ("Codex hooks: 10/10 events installed, trusted, outdated; restart Codex (VS Code or terminal sessions)", true),
        ("Codex hooks: 10/10 events installed, untrusted, outdated; run bellhop-hook codex-install", true),
        ("bellhop-hook: using codex /x (BELLHOP_CODEX)\nCodex hooks: 10/10 events installed, trusted, outdated", true),
        ("Codex hooks: 10/10 events installed, trusted", false),
        ("Codex hooks: 0/10 events installed", false),
        ("", false),
        ("outdated", false),
    ])
    func statusTextSaysWhetherTheEntriesAreOutdated(_ output: String, _ expected: Bool) {
        #expect(CodexHookState.isOutdated(output: output) == expected)
    }

    @Test(arguments: [
        ("Bellhop hooks: 13/13 events installed\nBellhop hooks: outdated (the entries still work; bellhop-hook install updates them)", true),
        ("Bellhop hooks: 13/13 events installed", false),
        ("Bellhop hooks: 1/13 events installed", false),
        ("Could not parse /x/settings.json", false),
    ])
    func claudeStatusTextSaysWhetherTheEntriesAreOutdated(_ output: String, _ expected: Bool) {
        #expect(ClaudeHookStatus.isOutdated(output: output) == expected)
        if output.hasPrefix("Bellhop hooks: 13/13") {
            #expect(ClaudeHookStatus(output: output, exitCode: 0) == .installed(count: 13, total: 13), "the count still parses")
        }
    }

    @Test(arguments: [Int32(6), 7, 127, 255, -1, 139])
    func unknownCodesAreErrors(_ code: Int32) {
        #expect(CodexHookState(exitCode: code) == .error)
    }

    @Test func menuStatusForEveryState() {
        let expected: [(CodexHookState, String)] = [
            (.unknown, "Codex hooks: checking..."),
            (.notInstalled, "Codex hooks: not installed"),
            (.active, "Codex hooks: active"),
            (.untrusted, "Codex hooks: untrusted - reinstall"),
            (.needsReload, "Codex hooks: restart Codex"),
            (.trustUnknown, "Codex hooks: trust unknown"),
            (.error, "Codex hooks: error"),
        ]
        for (state, text) in expected { #expect(state.menuStatus == text) }
    }

    @Test func installedAndInstallTitleForEveryState() {
        let installed: [CodexHookState] = [.active, .untrusted, .needsReload, .trustUnknown]
        let absent: [CodexHookState] = [.unknown, .notInstalled, .error]
        for s in installed {
            #expect(s.installed)
            #expect(s.installTitle == "Reinstall Codex Hooks")
        }
        for s in absent {
            #expect(!s.installed)
            #expect(s.installTitle == "Install Codex Hooks")
        }
    }
}

@Suite struct CodexHooksTests {
    @Test func preCheckIsFalseForAMissingFile() {
        #expect(!CodexHooks.mentionsHook(at: hooksFile(nil)))
    }

    @Test func preCheckIsFalseWithoutOurBinary() {
        #expect(!CodexHooks.mentionsHook(at: hooksFile(#"{"hooks":{"Stop":[{"hooks":[{"command":"/other/tool"}]}]}}"#)))
        #expect(!CodexHooks.mentionsHook(at: hooksFile("")))
    }

    @Test func preCheckIsTrueWithOurBinary() {
        #expect(CodexHooks.mentionsHook(at: hooksFile(installedJSON)))
    }

    @Test func hooksPathFollowsCodexHome() {
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(CodexHooks.defaultHooksURL(environment: [:], home: home).path == "/Users/me/.codex/hooks.json")
        #expect(CodexHooks.defaultHooksURL(environment: ["CODEX_HOME": ""], home: home).path == "/Users/me/.codex/hooks.json")
        #expect(CodexHooks.defaultHooksURL(environment: ["CODEX_HOME": "/elsewhere"], home: home).path == "/elsewhere/hooks.json")
    }

    @Test func startsUnknown() {
        #expect(make(hooksFile(nil), FakeHookRunner()).state == .unknown)
    }

    @Test func refreshWithoutHooksSpawnsNothing() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(nil), fake)
        hooks.refresh()
        #expect(hooks.state == .notInstalled)
        #expect(fake.calls.isEmpty)
        let other = make(hooksFile(#"{"hooks":{}}"#), fake)
        other.refresh()
        #expect(other.state == .notInstalled)
        #expect(fake.calls.isEmpty)
    }

    @Test func refreshRunsStatusAndMapsTheCode() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        var changes = 0
        hooks.onChange = { changes += 1 }
        hooks.refresh()
        #expect(fake.calls == [["codex-status"]])
        #expect(hooks.state == .unknown)  // nothing yet: the process is still running
        fake.answer(0, 3)
        #expect(hooks.state == .needsReload)
        #expect(changes == 1)
        hooks.refresh(force: true)
        fake.answer(1, 3)
        #expect(changes == 1)  // unchanged state is not republished
    }

    @Test func installUsesTheStatusCodeItExitsWith() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(nil), fake)
        hooks.install()
        #expect(fake.calls == [["codex-install"]])
        fake.answer(0, 2)
        #expect(hooks.state == .untrusted)
    }

    @Test func installFailureIsAnError() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(nil), fake)
        hooks.install()
        fake.answer(0, -1)  // the binary could not be started
        #expect(hooks.state == .error)
    }

    @Test func uninstallSuccessRechecksTheFile() {
        let fake = FakeHookRunner()
        let file = hooksFile(installedJSON)
        let hooks = make(file, fake)
        hooks.uninstall()
        #expect(fake.calls == [["codex-uninstall"]])
        try? Data(#"{"hooks":{}}"#.utf8).write(to: file)  // what a real uninstall leaves
        fake.answer(0, 0)
        #expect(hooks.state == .notInstalled)
        #expect(fake.calls.count == 1)  // the pre-check answered; no status call needed
    }

    @Test func uninstallErrorIsReported() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.uninstall()
        fake.answer(0, 5)
        #expect(hooks.state == .error)
        #expect(fake.calls.count == 1)
    }

    @Test func aSlowOlderReplyCannotOverwriteANewerState() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.refresh()
        hooks.refresh(force: true)
        fake.answer(1, 2)  // the newer call answers first
        fake.answer(0, 0)  // the older, stale one arrives late
        #expect(hooks.state == .untrusted)
    }

    // MARK: Throttle

    @Test func aSecondRefreshWithinFiveMinutesStartsNoProcess() {
        let fake = FakeHookRunner()
        let clock = FakeClock()
        let hooks = make(hooksFile(installedJSON), fake, clock: clock)
        hooks.refresh()
        fake.answer(0, 0)
        clock.advance(CodexHooks.refreshInterval - 1)
        hooks.refresh()
        #expect(fake.calls.count == 1)
        #expect(hooks.state == .active)  // the last result is kept
    }

    @Test func aRefreshAfterFiveMinutesRunsAgain() {
        let fake = FakeHookRunner()
        let clock = FakeClock()
        let hooks = make(hooksFile(installedJSON), fake, clock: clock)
        hooks.refresh()
        fake.answer(0, 0)
        clock.advance(CodexHooks.refreshInterval)
        hooks.refresh()
        #expect(fake.calls.count == 2)
    }

    @Test func forceRunsEvenWithinTheInterval() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.refresh()
        fake.answer(0, 0)
        hooks.refresh(force: true)
        #expect(fake.calls.count == 2)
    }

    @Test func aRefreshWhileTheFirstIsStillRunningStartsNoSecondProcess() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.refresh()
        hooks.refresh()
        #expect(fake.calls.count == 1)
    }

    @Test func theFilePreCheckIsNotThrottled() {
        let fake = FakeHookRunner()
        let file = hooksFile(installedJSON)
        let hooks = make(file, fake)
        hooks.refresh()
        fake.answer(0, 0)
        try? Data(#"{"hooks":{}}"#.utf8).write(to: file)  // removed behind the app's back
        hooks.refresh()
        #expect(hooks.state == .notInstalled)
        #expect(fake.calls.count == 1)
    }

    @Test func hooksAppearingBehindTheAppsBackSkipTheThrottle() {
        let fake = FakeHookRunner()
        let file = hooksFile(#"{"hooks":{}}"#)
        let hooks = make(file, fake)
        hooks.refresh()
        #expect(hooks.state == .notInstalled)
        #expect(fake.calls.isEmpty)
        try? Data(installedJSON.utf8).write(to: file)  // installed from a terminal, inside the interval
        hooks.refresh()
        #expect(fake.calls == [["codex-status"]])
        fake.answer(0, 0)
        #expect(hooks.state == .active)
    }

    @Test func aFileThatMentionsUsButReportsNotInstalledStaysThrottled() {
        let fake = FakeHookRunner()
        let clock = FakeClock()
        let hooks = make(hooksFile(installedJSON), fake, clock: clock)
        hooks.refresh()
        fake.answer(0, 1)  // an old-path entry: mentioned, yet not installed
        #expect(hooks.state == .notInstalled)
        clock.advance(CodexHooks.refreshInterval - 1)
        hooks.refresh()
        hooks.refresh()
        #expect(fake.calls.count == 1, "the pre-check and the state have always agreed on the file, so no new process")
    }

    @Test func aFileWithoutHooksNeverSkipsTheThrottleForAnAgreeingState() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.refresh()
        fake.answer(0, 0)
        hooks.refresh()
        #expect(fake.calls.count == 1)  // state active and the file mentions us: they agree
    }

    @Test func uninstallSuccessForcesTheRecheckInsideTheInterval() {
        let fake = FakeHookRunner()
        let file = hooksFile(installedJSON)
        let hooks = make(file, fake)
        hooks.refresh()
        fake.answer(0, 0)
        hooks.uninstall()
        fake.answer(1, 0)  // file still lists our binary, so the status call must run despite the throttle
        #expect(fake.calls == [["codex-status"], ["codex-uninstall"], ["codex-status"]])
    }

    @Test func installResetsTheThrottleClock() {
        let fake = FakeHookRunner()
        let clock = FakeClock()
        let hooks = make(hooksFile(installedJSON), fake, clock: clock)
        hooks.install()
        clock.advance(CodexHooks.refreshInterval - 1)
        fake.answer(0, 0)
        clock.advance(CodexHooks.refreshInterval - 1)  // under the interval since the install answered
        hooks.refresh()
        #expect(fake.calls == [["codex-install"]])
    }

    // MARK: Refresh during install or uninstall

    @Test func refreshIsANoOpWhileAnInstallRuns() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.install()
        hooks.refresh()
        hooks.refresh(force: true)
        #expect(fake.calls == [["codex-install"]])
        fake.answer(0, 0)
        #expect(hooks.state == .active)  // the install's result was not discarded
    }

    @Test func refreshIsANoOpWhileAnUninstallRuns() {
        let fake = FakeHookRunner()
        let file = hooksFile(installedJSON)
        let hooks = make(file, fake)
        hooks.uninstall()
        hooks.refresh(force: true)
        #expect(fake.calls == [["codex-uninstall"]])
        try? Data(#"{"hooks":{}}"#.utf8).write(to: file)
        fake.answer(0, 0)
        #expect(hooks.state == .notInstalled)
    }

    @Test func refreshWorksAgainOnceTheInstallIsDone() {
        let fake = FakeHookRunner()
        let hooks = make(hooksFile(installedJSON), fake)
        hooks.install()
        fake.answer(0, 2)
        hooks.refresh(force: true)
        #expect(fake.calls == [["codex-install"], ["codex-status"]])
    }
}

@Suite struct CodexHooksOutdatedTests {
    @Test func anOutdatedStatusIsActiveWithTheFlagSetAndAnInstallClearsIt() {
        let file = hooksFile(installedJSON)
        let fake = FakeHookRunner()
        let hooks = make(file, fake)
        var changes = 0
        hooks.onChange = { changes += 1 }
        hooks.refresh()
        fake.answer(0, 0, "Codex hooks: 10/10 events installed, trusted, outdated")
        #expect(hooks.state == .active && hooks.outdated && changes == 1)
        hooks.install()
        fake.answer(1, 0, "Installed Bellhop hooks for 10 Codex events\nCodex hooks: 10/10 events installed, trusted")
        #expect(hooks.state == .active && !hooks.outdated && changes == 2, "the flag alone is a change worth publishing")
    }

    @Test func anOutdatedFlagAloneIsPublishedAndAPlainStatusLeavesItOff() {
        let file = hooksFile(installedJSON)
        let fake = FakeHookRunner()
        let hooks = make(file, fake)
        hooks.refresh()
        fake.answer(0, 0, "Codex hooks: 10/10 events installed, trusted")
        #expect(hooks.state == .active && !hooks.outdated)
    }

    @Test func anUntrustedOutdatedStatusIsStillUntrusted() {
        let file = hooksFile(installedJSON)
        let fake = FakeHookRunner()
        let hooks = make(file, fake)
        hooks.refresh()
        fake.answer(0, 2, "Codex hooks: 10/10 events installed, untrusted, outdated; run bellhop-hook codex-install")
        #expect(hooks.state == .untrusted, "a real problem is not hidden by the update line")
    }
}

@Suite struct CodexHooksProcessSafetyTests {
    @Test func childEnvironmentKeepsAllowlistedKeysAndDropsSecrets() {
        var parent: [String: String] = [
            "BELLHOP_HOME": "/tmp/bellhop-home",
            "CODEX_HOME": "/tmp/codex-home",
            "BELLHOP_CODEX": "/tmp/bin/codex",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "OPENAI_API_KEY": "sk-openai-secret",
            "SSH_AUTH_SOCK": "/tmp/ssh.sock",
        ]
        for key in ChildEnvironment.codexAppServerKeys { parent[key] = "val-\(key)" }
        let filtered = CodexHooks.childEnvironment(from: parent)
        for key in CodexHooks.childEnvironmentKeys {
            #expect(filtered[key] == parent[key], "\(key) should pass through")
        }
        for secret in ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "SSH_AUTH_SOCK"] {
            #expect(filtered[secret] == nil, "\(secret) must not reach bellhop-hook")
        }
        #expect(CodexHooks.childEnvironment(from: [:]).isEmpty)
        #expect(CodexHooks.childEnvironment(from: ["CODEX_HOME": "/tmp/c"]) == ["CODEX_HOME": "/tmp/c"])
        #expect(Set(CodexHooks.childEnvironment().keys).isSubset(of: Set(CodexHooks.childEnvironmentKeys)))
    }

    @Test func liveRunnerStripsSecretsAndEnforcesBoundedTimeout() async throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-codex-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeScript(_ name: String, _ body: String) throws -> String {
            let url = dir.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        let envScript = try makeScript("env.sh", "exec /usr/bin/env")
        let hungScript = try makeScript("hung.sh", "exec /bin/sleep 600")
        let parent = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/example",
            "BELLHOP_HOME": "/tmp/bh",
            "CODEX_HOME": "/tmp/ch",
            "BELLHOP_CODEX": "/tmp/codex",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
        ]
        let neverFires = Run.Schedule { _, _ in }

        let envResult: (Int32, String) = await withCheckedContinuation { cont in
            let runner = CodexHooks.liveRunner(schedule: neverFires, environment: { CodexHooks.childEnvironment(from: parent) })
            runner(envScript, ["codex-status"]) { cont.resume(returning: ($0, $1)) }
        }
        #expect(envResult.0 == 0)
        #expect(envResult.1.contains("BELLHOP_HOME=/tmp/bh"))
        #expect(envResult.1.contains("CODEX_HOME=/tmp/ch"))
        #expect(envResult.1.contains("BELLHOP_CODEX=/tmp/codex"))
        #expect(!envResult.1.contains("AWS_SECRET_ACCESS_KEY"))
        #expect(!envResult.1.contains("GITHUB_TOKEN"))
        #expect(!envResult.1.contains("secret-aws"))

        final class Armed: @unchecked Sendable {
            private let lock = NSLock()
            private var value: (TimeInterval, DispatchWorkItem)?
            func set(_ seconds: TimeInterval, _ work: DispatchWorkItem) { lock.withLock { value = (seconds, work) } }
            func get() -> (TimeInterval, DispatchWorkItem)? { lock.withLock { value } }
        }
        let armed = Armed()
        let schedule = Run.Schedule { seconds, work in armed.set(seconds, work) }
        let (statuses, sink) = AsyncStream.makeStream(of: Int32.self)
        CodexHooks.liveRunner(schedule: schedule)(hungScript, ["codex-status"]) { code, _ in
            sink.yield(code)
            sink.finish()
        }
        let (seconds, work) = try #require(armed.get(), "Expected CodexHooks.liveRunner to arm a deadline.")
        #expect(seconds == CodexHooks.commandTimeout)
        work.perform()
        var hungCode: Int32?
        for await value in statuses { hungCode = value; break }
        let code = try #require(hungCode)
        #expect(code == SIGTERM)
        #expect(CodexHookState(exitCode: code) == .error)
    }
}
