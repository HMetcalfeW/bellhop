import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// Antigravity's status line through the app's hook calls. The hook is a stand-in script that keeps its
// state in a temp folder and answers `agy-statusline-*` with the real exit codes; it answers Claude's
// `statusline-*` commands with a failure, so a call that reaches the wrong agent shows up.

private final class FakeAgyHook {
    private static let script: URL = {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-agy-usage-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("bellhop-hook")
        let body = """
        #!/bin/sh
        dir="$(cd "$(dirname "$0")" && pwd)"
        echo "$1" >> "$dir/calls"
        state="$(cat "$dir/state")"
        case "$1" in
          agy-statusline-status)
            if mv "$dir/hold" "$dir/held" 2>/dev/null; then
              trap 'echo > "$dir/finished"' EXIT
              echo > "$dir/started"
              cat "$dir/gate" > /dev/null
            fi
            case "$state" in installed|locked-on) exit 0;; absent|locked-off) exit 1;; custom) exit 2;; *) exit 3;; esac ;;
          agy-statusline-install)
            case "$state" in absent|installed) echo installed > "$dir/state"; exit 0;; custom) exit 2;; *) exit 3;; esac ;;
          agy-statusline-uninstall)
            case "$state" in absent|installed) echo absent > "$dir/state"; exit 0;; custom) exit 2;; *) exit 3;; esac ;;
        esac
        exit 64
        """
        try? body.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }()

    private let dir: URL
    var hook: URL { dir.appendingPathComponent("bellhop-hook") }

    var state: String {
        get { (try? String(contentsOf: dir.appendingPathComponent("state"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { try? newValue.write(to: dir.appendingPathComponent("state"), atomically: true, encoding: .utf8) }
    }

    var calls: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// The next status read answers with the state it saw, then waits on a pipe until `releaseHeldRead`;
    /// the pipes order the test against the process without a pause.
    func holdNextStatusRead() {
        for name in ["started", "gate", "finished"] { mkfifo(dir.appendingPathComponent(name).path, 0o600) }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("hold").path, contents: Data())
    }

    func heldReadStarted() async { await through("started", writing: false) }

    /// Lets the held read finish, and returns once its process is exiting.
    func releaseHeldRead() async {
        await through("gate", writing: true)
        await through("finished", writing: false)
    }

    private func through(_ pipe: String, writing: Bool) async {
        let file = dir.appendingPathComponent(pipe).path
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                if writing {
                    let handle = FileHandle(forWritingAtPath: file)
                    try? handle?.write(contentsOf: Data("\n".utf8))
                    try? handle?.close()
                } else {
                    let handle = FileHandle(forReadingAtPath: file)
                    _ = try? handle?.readToEnd()
                    try? handle?.close()
                }
                done.resume()
            }
        }
    }

    init(state: String) {
        dir = Self.script.deletingLastPathComponent().appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("bellhop-hook"), withDestinationURL: Self.script)
        try? "".write(to: dir.appendingPathComponent("calls"), atomically: true, encoding: .utf8)
        self.state = state
    }
}

private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// The value a callback-style call hands back; it waits on the callback alone.
private func answer<T>(_ start: (@escaping @Sendable (T) -> Void) -> Void) async -> T {
    await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
        let box = OnceBox(continuation)
        start { box.deliver($0) }
    }
}

private final class OnceBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }
    func deliver(_ value: Value) {
        let taken = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { continuation = nil }
            return continuation
        }
        if let taken { taken.resume(returning: value) } else { Issue.record("the completion was called more than once") }
    }
}

@MainActor @Suite(.serialized) struct AgyUsageStatusLineTests {
    init() { _ = TestEnv.support }

    private func usage(_ fake: FakeAgyHook, status: TaskUsage.ClaudeStatus? = nil, clock: StepClock = StepClock()) -> TaskUsage {
        TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, hook: fake.hook, agyStatus: status, clock: clock.now)
    }

    private func change(_ usage: TaskUsage, install: Bool) async -> (status: TaskUsage.ClaudeStatus, succeeded: Bool) {
        await answer { done in usage.setAgyStatusLine(install: install) { done(($0, $1)) } }
    }

    private func read(_ usage: TaskUsage, force: Bool = true) async -> TaskUsage.ClaudeStatus {
        await answer { done in usage.refreshAgyStatus(force: force) { done($0) } }
    }

    private func reading() -> UsageReading {
        UsageReading(windows: [LimitWindow(minutes: 300, used: 40, reset: nil)!], seenAt: Date())
    }

    @Test func installingShowsTheAntigravityLineAndRunsOnlyItsOwnCommands() async {
        let fake = FakeAgyHook(state: "absent")
        let usage = usage(fake, status: .absent)
        #expect(!usage.shows(.agy))
        let result = await change(usage, install: true)
        #expect(result.status == .installed && result.succeeded)
        #expect(fake.calls == ["agy-statusline-install", "agy-statusline-status"], "the real state is read afterwards")
        #expect(usage.agyStatus == .installed && usage.shows(.agy))
        #expect(usage.claudeStatus == nil, "Claude's state is not touched")
    }

    @Test func removingHidesTheLineAtOnceAndDropsTheReading() async {
        let fake = FakeAgyHook(state: "installed")
        let usage = usage(fake, status: .installed)
        usage.record(reading(), for: .agy)
        #expect(usage.stripLines(now: Date()) == [.codex, .agy])
        let result = await change(usage, install: false)
        #expect(result.status == .absent && result.succeeded && fake.state == "absent")
        #expect(usage.readings[.agy] == nil && usage.stripLines(now: Date()) == [.codex])
    }

    @Test func aStatusLineOfTheUsersOwnIsRefusedAndNothingChanges() async {
        let fake = FakeAgyHook(state: "custom")
        let usage = usage(fake, status: .custom)
        let result = await change(usage, install: true)
        #expect(result.status == .custom && !result.succeeded && fake.state == "custom")
        #expect(!usage.shows(.agy))
    }

    @Test func aFailedRemovalKeepsTheLineAndTheReading() async {
        let fake = FakeAgyHook(state: "locked-on")
        let usage = usage(fake, status: .installed)
        usage.record(reading(), for: .agy)
        let result = await change(usage, install: false)
        #expect(result.status == .installed && !result.succeeded)
        #expect(usage.shows(.agy) && usage.readings[.agy] != nil)
    }

    @Test func aReadAnnouncesToAntigravitysCallbackOnlyAndAnInstallDoesNot() async {
        let fake = FakeAgyHook(state: "installed")
        let usage = usage(fake)
        var agy: [TaskUsage.ClaudeStatus] = []
        var claude: [TaskUsage.ClaudeStatus] = []
        usage.onAgyStatus = { agy.append($0) }
        usage.onClaudeStatus = { claude.append($0) }
        _ = await read(usage)
        #expect(agy == [.installed] && claude.isEmpty)
        _ = await change(usage, install: false)
        #expect(agy == [.installed], "an install or removal answers its own caller")
    }

    @Test func aReadIsThrottledToOnceAMinuteUnlessForced() async {
        let fake = FakeAgyHook(state: "installed")
        let clock = StepClock()
        let usage = usage(fake, clock: clock)
        _ = await read(usage)
        clock.advance(59)
        var refused = true
        usage.refreshAgyStatus { _ in refused = false }
        clock.advance(1)
        fake.state = "absent"
        let admitted = await read(usage, force: false)
        #expect(admitted == .absent && refused)
        #expect(fake.calls == ["agy-statusline-status", "agy-statusline-status"])
    }

    @Test func aSecondChangeWhileOneRunsIsIgnored() async {
        let fake = FakeAgyHook(state: "absent")
        let usage = usage(fake, status: .absent)
        var ignored = false
        let succeeded = await answer { done in
            usage.setAgyStatusLine(install: true) { done($1) }
            usage.setAgyStatusLine(install: false) { _, _ in ignored = true }
        }
        #expect(succeeded && !ignored)
        #expect(fake.calls == ["agy-statusline-install", "agy-statusline-status"])
    }

    @Test func aReadStartedBeforeAnInstallNeverOverwritesWhatTheInstallReports() async {
        let fake = FakeAgyHook(state: "absent")
        let usage = usage(fake, status: .absent)
        fake.holdNextStatusRead()
        var late: [TaskUsage.ClaudeStatus] = []
        usage.refreshAgyStatus(force: true) { late.append($0) }
        await fake.heldReadStarted()
        let result = await change(usage, install: true)
        #expect(result.status == .installed && result.succeeded)
        await fake.releaseHeldRead()
        let after = await read(usage)
        #expect(after == .installed && late.isEmpty, "the held read saw `absent` before the install and is dropped")
        #expect(usage.agyStatus == .installed)
    }

    @Test func claudeAndAntigravityKeepTheirOwnState() async {
        let fake = FakeAgyHook(state: "installed")
        let usage = usage(fake)
        _ = await read(usage)
        #expect(usage.agyStatus == .installed && usage.claudeStatus == nil)
        #expect(usage.shows(.agy) && !usage.shows(.claude))
    }
}
