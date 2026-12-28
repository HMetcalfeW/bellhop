import AppKit
import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

// Usage display lives in Settings → Usage & Costs: "Show Claude usage" installs or removes Claude Code's
// status line, "Show Codex usage" is a display preference, and the island's strip draws only the
// agents that are switched on and have a reading. Nothing here touches ~/.claude or ~/.codex: the
// hook is a fake script that keeps its state in a temp directory and returns the real exit codes
// (`statusline-status`: 0 installed, 1 absent, 2 a status line of the user's own, 3 unavailable).
// Antigravity's `agy-statusline-*` answer the same way from a state of their own.

/// A stand-in for `bellhop-hook`'s status-line commands. `state` (Claude's) and `agyState` are each one of `installed`, `absent`,
/// `custom` (the user's own status line), `broken` (every command fails), `locked-off` and `locked-on`
/// (reads answer, writes fail; the file stays as it was).
///
/// One script serves the whole run, and each test gets its own folder holding a link to it, with its own
/// `state` and `calls`. A new executable file for every test slows the first exec of every other script in
/// the run (the system looks at each one first), and a test elsewhere that gives its fake `gh` one second
/// to start then loses that race. A link costs none of that, and a read left running by an earlier test
/// writes to that test's folder, never to this one's.
private final class FakeStatusLineHook {
    private static let script: URL = {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-usage-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("bellhop-hook")
        let body = """
        #!/bin/sh
        dir="$(cd "$(dirname "$0")" && pwd)"
        echo "$1" >> "$dir/calls"
        state="$(cat "$dir/state")"
        agy="$(cat "$dir/agy-state" 2>/dev/null || echo absent)"
        case "$1" in
          agy-statusline-status)
            case "$agy" in installed|locked-on) exit 0;; absent|locked-off) exit 1;; custom) exit 2;; *) exit 3;; esac ;;
          agy-statusline-install)
            case "$agy" in absent|installed) echo installed > "$dir/agy-state"; exit 0;; custom) exit 2;; *) exit 3;; esac ;;
          agy-statusline-uninstall)
            case "$agy" in absent|installed) echo absent > "$dir/agy-state"; exit 0;; custom) exit 2;; *) exit 3;; esac ;;
          statusline-status)
            case "$state" in installed|locked-on) exit 0;; absent|locked-off) exit 1;; custom) exit 2;; *) exit 3;; esac ;;
          statusline-install)
            case "$state" in absent|installed) echo installed > "$dir/state"; exit 0;; custom) exit 2;; *) exit 3;; esac ;;
          statusline-uninstall)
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

    var agyState: String {
        get { (try? String(contentsOf: dir.appendingPathComponent("agy-state"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { try? newValue.write(to: dir.appendingPathComponent("agy-state"), atomically: true, encoding: .utf8) }
    }

    /// The commands run so far, in order.
    var calls: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// A fake of its own, with its state set and its call log empty.
    static func using(state: String, agy: String = "absent") -> FakeStatusLineHook {
        let fake = FakeStatusLineHook()
        fake.state = state
        fake.agyState = agy
        try? "".write(to: fake.dir.appendingPathComponent("calls"), atomically: true, encoding: .utf8)
        return fake
    }

    private init() {
        dir = Self.script.deletingLastPathComponent()
            .appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("bellhop-hook"), withDestinationURL: Self.script)
    }
}

/// The usage throttle's clock: it moves only when a test moves it, so a test, not the machine's load, decides
/// whether the 60-second window has passed.
private final class UsageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private func reading(_ used: Double = 40, at seen: Date = Date()) -> UsageReading {
    UsageReading(windows: [LimitWindow(minutes: 300, used: used, reset: nil)!], seenAt: seen)
}

/// Resumes a callback's continuation once. A second call is a product bug, and it is reported as an issue
/// instead of resuming twice, which would crash the whole test process and lose every other result.
private final class SingleDelivery<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var repeats = 0
    private var returned = false

    private enum Outcome { case first(CheckedContinuation<Value, Never>), early, late }

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func deliver(_ value: Value) {
        let outcome = lock.withLock { () -> Outcome in
            if let continuation { self.continuation = nil; return .first(continuation) }
            repeats += 1
            return returned ? .late : .early
        }
        switch outcome {
        case .first(let continuation): continuation.resume(returning: value)
        case .early: break  // reported by `finish()`, in the test's own task
        case .late: Issue.record("the completion was called more than once")
        }
    }

    /// Called by the waiting test after it resumed: reports a repeat that came before that.
    func finish() {
        let early = lock.withLock { () -> Int in returned = true; return repeats }
        if early > 0 { Issue.record("the completion was called more than once") }
    }
}

/// The answer a callback-style call gives. It waits on the callback alone: a time bound would count
/// the time the test spent queued behind other suites.
private func answer<T>(_ start: (@escaping @Sendable (T) -> Void) -> Void) async -> T {
    var delivery: SingleDelivery<T>?
    let value: T = await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
        let once = SingleDelivery(continuation)
        delivery = once
        start { once.deliver($0) }
    }
    delivery?.finish()
    return value
}

private func change(_ usage: TaskUsage, install: Bool) async -> (status: TaskUsage.ClaudeStatus, succeeded: Bool) {
    await answer { done in
        usage.setClaudeStatusLine(install: install) { done(($0, $1)) }
    }
}

private func read(_ usage: TaskUsage, force: Bool = true) async -> TaskUsage.ClaudeStatus {
    await answer { done in
        usage.refreshClaudeStatus(force: force) { done($0) }
    }
}

// MARK: - The switch's work: install, remove, fail

@MainActor @Suite(.serialized) struct UsageHookProcessTests {
    init() { _ = TestEnv.support }

    private func usage(_ fake: FakeStatusLineHook, status: TaskUsage.ClaudeStatus? = nil,
                       clock: UsageClock = UsageClock()) -> TaskUsage {
        TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, hook: fake.hook, claudeStatus: status, clock: clock.now)
    }

    @Test func switchingOnInstallsTheStatusLineAndShowsClaude() async {
        let fake = FakeStatusLineHook.using(state: "absent")
        let usage = usage(fake, status: .absent)
        #expect(!usage.shows(.claude))
        let result = await change(usage, install: true)
        #expect(result.status == .installed && result.succeeded)
        #expect(fake.state == "installed")
        #expect(fake.calls == ["statusline-install", "statusline-status"], "the real state is read afterwards")
        #expect(usage.claudeStatus == .installed && usage.shows(.claude) && !usage.changingClaude)
    }

    @Test func switchingOffRemovesItAndHidesClaudeAtOnce() async {
        let fake = FakeStatusLineHook.using(state: "installed")
        let usage = usage(fake, status: .installed)
        usage.record(reading(), for: .claude)
        #expect(usage.stripLines(now: Date()) == [.claude, .codex])
        let result = await change(usage, install: false)
        #expect(result.status == .absent && result.succeeded)
        #expect(fake.state == "absent")
        #expect(!usage.shows(.claude) && usage.stripLines(now: Date()) == [.codex], "the cached reading is gone from the strip")
    }

    @Test func aStatusLineOfTheUsersOwnIsNeverReplacedAndTheSwitchStaysOff() async {
        let fake = FakeStatusLineHook.using(state: "custom")
        let usage = usage(fake, status: .custom)
        let result = await change(usage, install: true)
        #expect(result.status == .custom && !result.succeeded)
        #expect(fake.state == "custom", "the user's own status line is untouched")
        #expect(!usage.shows(.claude))
    }

    @Test func aFailedInstallLeavesTheSwitchOff() async {
        for state in ["broken", "locked-off"] {
            let fake = FakeStatusLineHook.using(state: state)
            let usage = usage(fake, status: .absent)
            let result = await change(usage, install: true)
            #expect(!result.succeeded, "\(state)")
            #expect(result.status != .installed && !usage.shows(.claude), "\(state)")
            #expect(usage.claudeStatus == result.status, "\(state): the switch shows what is really there")
        }
    }

    @Test func aFailedRemovalLeavesTheSwitchOnAndClaudeShown() async {
        let fake = FakeStatusLineHook.using(state: "locked-on")
        let usage = usage(fake, status: .installed)
        usage.record(reading(), for: .claude)
        let result = await change(usage, install: false)
        #expect(result.status == .installed && !result.succeeded)
        #expect(usage.shows(.claude) && usage.stripLines(now: Date()) == [.claude, .codex], "still installed, still shown")
    }

    @Test func aSecondChangeWhileOneRunsIsIgnored() async {
        let fake = FakeStatusLineHook.using(state: "absent")
        let usage = usage(fake, status: .absent)
        var ignored = false
        let succeeded = await answer { done in
            usage.setClaudeStatusLine(install: true) { done($1) }
            #expect(usage.changingClaude)
            usage.setClaudeStatusLine(install: false) { _, _ in ignored = true }
        }
        #expect(succeeded && !ignored)
        #expect(fake.calls == ["statusline-install", "statusline-status"], "only the first one ran")
    }

    @Test func aForcedReadReportsTheStatusAndAnUnforcedOneWithinAMinuteIsThrottled() async {
        let fake = FakeStatusLineHook.using(state: "installed")
        let clock = UsageClock()
        let usage = usage(fake, clock: clock)
        let first = await read(usage)
        #expect(first == .installed && usage.claudeStatus == .installed)
        var asked = false
        usage.refreshClaudeStatus { _ in asked = true }
        fake.state = "absent"
        let forced = await read(usage)
        #expect(forced == .absent && !asked, "the throttled call never started")
        #expect(fake.calls == ["statusline-status", "statusline-status"])
    }

    @Test func anUnforcedReadIsRefusedInsideTheWindowAndAdmittedOnceItHasPassed() async {
        let fake = FakeStatusLineHook.using(state: "installed")
        let clock = UsageClock()
        let usage = usage(fake, clock: clock)
        _ = await read(usage)
        clock.advance(59)
        var refused = true
        usage.refreshClaudeStatus { _ in refused = false }
        clock.advance(1)
        fake.state = "absent"
        let admitted = await read(usage, force: false)
        #expect(admitted == .absent, "the read after the window ran")
        #expect(refused, "the read inside the window never started")
        #expect(fake.calls == ["statusline-status", "statusline-status"])
    }

    @Test func aFinishedChangeOpensTheWindowAtTheClockNotBefore() async {
        let fake = FakeStatusLineHook.using(state: "absent")
        let clock = UsageClock()
        let usage = usage(fake, status: .absent, clock: clock)
        _ = await change(usage, install: true)
        clock.advance(59)
        var refused = true
        usage.refreshClaudeStatus { _ in refused = false }
        clock.advance(1)
        let admitted = await read(usage, force: false)
        #expect(admitted == .installed && refused)
        #expect(fake.calls == ["statusline-install", "statusline-status", "statusline-status"])
    }

    @Test func claudeIsOnForAnInstallThatAlreadyHasTheStatusLine() async {
        let fake = FakeStatusLineHook.using(state: "installed")
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, hook: fake.hook)
        usage.record(reading(), for: .claude)
        #expect(!usage.shows(.claude), "until the status is read")
        let status = await read(usage)
        #expect(status == .installed && usage.shows(.claude), "no switch was flipped; the file already said so")
        #expect(fake.calls == ["statusline-status"], "reading changes nothing")
    }

    @Test func theErrorWordsNameWhatWentWrong() {
        #expect(SystemRows.claudeUsageError(status: .custom, installing: true).contains("status line of its own"))
        #expect(SystemRows.claudeUsageError(status: .unavailable, installing: true).contains("add"))
        #expect(SystemRows.claudeUsageError(status: .installed, installing: false).contains("remove"))
    }
}

// MARK: - The strip: which agents, and when none

@Suite struct UsageStripLinesTests {
    init() { _ = TestEnv.support }

    private func usage(claude: TaskUsage.ClaudeStatus? = .installed, codex: Bool = true,
                       readings: [TaskHarness] = TaskHarness.allCases) -> TaskUsage {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: claude, showCodex: codex)
        for harness in readings { usage.record(reading(), for: harness) }
        return usage
    }

    @Test func bothAgentsOnWithReadingsDrawBothLines() {
        #expect(usage().stripLines(now: Date()) == [.claude, .codex])
    }

    @Test func claudeOffHidesOnlyClaudeEvenWithACachedReading() {
        #expect(usage(claude: .absent).stripLines(now: Date()) == [.codex])
    }

    @Test func codexOffHidesOnlyCodex() {
        #expect(usage(codex: false).stripLines(now: Date()) == [.claude])
    }

    @Test func noAgentOnMeansNoStrip() {
        let none = usage(claude: .absent, codex: false)
        #expect(none.stripLines(now: Date()).isEmpty)
        #expect(UsageStrip.height(lines: none.stripLines(now: Date()).count) == 0)
    }

    @Test func enabledAgentsDrawLinesBeforeTheirFirstReading() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(usage(readings: [.codex]).stripLines(now: now) == [.claude, .codex])
        #expect(usage(readings: [.claude]).stripLines(now: now) == [.claude, .codex])
        #expect(usage(readings: []).stripLines(now: now) == [.claude, .codex])
        #expect(usage(codex: false, readings: []).stripLines(now: now) == [.claude])
        #expect(usage(claude: .absent, readings: []).stripLines(now: now) == [.codex])
    }

    @Test func claudeIsHiddenUntilTheStatusLineHasBeenReadAsInstalled() {
        for status in [nil, .absent, .custom, .unavailable] as [TaskUsage.ClaudeStatus?] {
            #expect(!usage(claude: status).shows(.claude), "\(String(describing: status))")
        }
        #expect(usage(claude: .installed).shows(.claude))
    }

    @Test func aReportedRateLimitCountsAsSomethingToShow() {
        let usage = usage(codex: false, readings: [])
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: Date())
        #expect(usage.stripLines(now: Date()) == [.claude])
    }

    @Test func theCodexPreferenceTakesEffectAtOnce() {
        let usage = usage()
        usage.showCodex = false
        #expect(usage.stripLines(now: Date()) == [.claude])
        usage.showCodex = true
        #expect(usage.stripLines(now: Date()) == [.claude, .codex])
    }

    @Test func theStripReservesOneBandForAnyNumberOfProviders() {
        #expect(UsageStrip.height(lines: 0) == 0)
        #expect(UsageStrip.height(lines: 1) == UsageStrip.height)
        #expect(UsageStrip.height(lines: UsageSource.allCases.count) == UsageStrip.height)
        let sessions = (0..<3).map { session("\($0)") }
        let ui = IslandUI()
        let base = Metrics.bodySize(.expanded, ui, sessions, []).height
        for (state, lines) in [(usage(claude: .absent, codex: false), 0), (usage(claude: .absent), 1), (usage(), 2)] {
            ui.taskUsage = state
            #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == base + UsageStrip.height(lines: lines))
        }
    }

    @Test func moreHeadroomNeedsBothAgentsShownAndAGapOfFifteen() {
        func more(_ own: Double?, _ other: Double?, _ ownShown: Bool = true, _ otherShown: Bool = true) -> Bool {
            UsageLabel.hasMoreHeadroom(own: own, other: other, ownShown: ownShown, otherShown: otherShown)
        }
        #expect(more(80, 60))
        #expect(more(75, 60), "exactly fifteen counts")
        #expect(!more(74, 60))
        #expect(!more(80, 60, true, false), "the other agent is off: nothing to compare with")
        #expect(!more(80, 60, false, true), "this agent is off: it claims nothing")
        #expect(!more(80, nil) && !more(nil, 60))
    }

    @Test func aTileComparesOnlyWithAnAgentThatIsSwitchedOn() {
        let on = usage(claude: .installed, codex: true)
        on.record(reading(10), for: .claude)   // 90 left
        on.record(reading(70), for: .codex)    // 30 left
        let now = Date()
        func more(_ usage: TaskUsage, _ harness: TaskHarness) -> Bool {
            let other: TaskHarness = harness == .claude ? .codex : .claude
            return UsageLabel.hasMoreHeadroom(own: usage.summary(for: harness, now: now).headroom,
                                              other: usage.summary(for: other, now: now).headroom,
                                              ownShown: usage.shows(harness), otherShown: usage.shows(other))
        }
        #expect(more(on, .claude) && !more(on, .codex))
        on.showCodex = false
        #expect(!more(on, .claude), "Codex is off, so Claude has nothing to beat")
        #expect(!more(on, .codex))
    }

    @Test func theNewTaskTilesDropTheUsageOfAnAgentThatIsSwitchedOff() {
        // Same switch, same rule: the form reads `shows`, so an off agent has no headroom to compare.
        let usage = usage(claude: .absent, codex: true)
        #expect(!usage.shows(.claude) && usage.shows(.codex))
        #expect(usage.summary(for: .codex, now: Date()).headroom != nil)
    }
}

// MARK: - Migration: existing installs keep what they had

@Suite struct UsageMigrationTests {
    init() { _ = TestEnv.support }

    @Test func codexUsageIsOnWhenNothingWasEverStored() throws {
        let name = "bellhop-usage-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(Prefs.codexUsageShown(in: defaults), "an install that had the strip keeps Codex's line")
        defaults.set(false, forKey: "showCodexUsage")
        #expect(!Prefs.codexUsageShown(in: defaults), "a stored choice wins")
        defaults.set(true, forKey: "showCodexUsage")
        #expect(Prefs.codexUsageShown(in: defaults))
    }

    @Test func aNewUsageObjectShowsCodexByDefaultAndClaudeOnlyOnceItsStatusLineIsSeenInstalled() {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support)
        #expect(usage.showCodex && usage.shows(.codex))
        #expect(!usage.shows(.claude), "not installed or not read yet")
    }

    @Test func idleUsageRefreshRequiresAPersistedOptIn() throws {
        let name = "bellhop-idle-usage-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!Prefs.refreshUsageWhileIdle(in: defaults))
        defaults.set(true, forKey: Prefs.refreshUsageWhileIdleKey)
        #expect(Prefs.refreshUsageWhileIdle(in: defaults))
        defaults.set(false, forKey: Prefs.refreshUsageWhileIdleKey)
        #expect(!Prefs.refreshUsageWhileIdle(in: defaults))
    }
}

// MARK: - Usage & Costs: the switches ask for work

@Suite struct UsageSettingsModelTests {
    private final class Log { var list: [SettingsEffect] = [] }

    private func usage(_ log: Log, claude: TaskUsage.ClaudeStatus? = .absent, codex: Bool = true,
                         agy: TaskUsage.ClaudeStatus? = nil, agyHooks: HookState = .notInstalled) -> SettingsModel {
        _ = TestEnv.support
        let dir = soundTempDir("usage-settings")
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Tone00.aiff"]))])
        let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
        let model = SettingsModel(store: store, tones: library, player: Silent(),
                                  search: MusicPreviewSearch(fetch: { _ in throw PreviewError.offline }), libraries: [], previewsDir: dir.appendingPathComponent("previews"),
                                  effect: { log.list.append($0) })
        model.perform(.open)
        model.updateSystem {
            $0 = .healthy
            $0.claudeUsage = claude
            $0.showCodexUsage = codex
            $0.agyUsage = agy
            $0.hooks[.agy] = agyHooks
        }
        model.perform(.openPage(.usageAndCosts))
        log.list = []
        return model
    }

    private final class Silent: SoundPreviewing {
        func preview(_ c: SoundChoice, as moment: SoundMoment) {}
        func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
        func stopPreview() {}
    }

    @Test func claudeOffAsksToInstallAndWaitsForTheAnswer() {
        let log = Log()
        let model = usage(log, claude: .absent)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(true)])
        #expect(!model.systemState.claudeUsageOn, "the switch moves when the file says so, not on the click")
        #expect(model.systemState.claudeUsageBusy)
    }

    @Test func claudeOnAsksToRemove() {
        let log = Log()
        let model = usage(log, claude: .installed)
        #expect(model.systemState.claudeUsageOn)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(false)])
    }

    @Test func claudeCostStartsOffAndCanBeToggledAfterInstallation() {
        let log = Log()
        let model = usage(log, claude: .installed)
        #expect(!model.systemState.showClaudeCost)
        #expect(model.keyRows == [.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails, .toggleClaudeCost])
        #expect(SettingsAction.toggleClaudeCost.isRow && SettingsAction.toggleClaudeCost.inList)

        model.perform(.toggleClaudeCost)
        #expect(model.systemState.showClaudeCost)
        model.perform(.toggleClaudeCost)
        #expect(!model.systemState.showClaudeCost)
        #expect(log.list == [.setShowClaudeCost(true), .setShowClaudeCost(false)])
    }

    @Test func claudeCostCanBeRevokedAfterAnExternalStatusLineChange() {
        let unavailable: [TaskUsage.ClaudeStatus?] = [nil, .absent, .custom, .unavailable]
        for status in unavailable {
            let log = Log()
            let model = usage(log, claude: .installed)
            model.perform(.toggleClaudeCost)
            model.updateSystem { $0.claudeUsage = status }

            #expect(model.systemState.showClaudeCost && SystemRows.canSwitchClaudeCost(model.systemState))
            #expect(model.keyRows.contains(.toggleClaudeCost))
            model.perform(.toggleClaudeCost)
            #expect(!model.systemState.showClaudeCost)
            #expect(!model.keyRows.contains(.toggleClaudeCost))
            model.perform(.toggleClaudeCost)
            #expect(log.list == [.setShowClaudeCost(true), .setShowClaudeCost(false)])
        }
    }

    @Test func claudeCostIsUnavailableWhileTheStatusLineIsMissingOrChanging() {
        let log = Log()
        let model = usage(log, claude: nil)
        let unavailable: [TaskUsage.ClaudeStatus?] = [nil, .absent, .custom, .unavailable]
        for status in unavailable {
            model.updateSystem { $0.claudeUsage = status }
            #expect(!model.keyRows.contains(.toggleClaudeCost))
            #expect(model.pageHeight == SettingsLayout.height(for: .usageAndCosts))
            model.perform(.toggleClaudeCost)
        }
        model.updateSystem { $0.claudeUsage = .installed; $0.claudeUsageBusy = true }
        #expect(!model.keyRows.contains(.toggleClaudeCost))
        #expect(model.pageHeight == SettingsLayout.height(for: .usageAndCosts))
        model.perform(.toggleClaudeCost)
        model.updateSystem { $0.claudeUsageBusy = false }
        model.perform(.back)
        model.perform(.toggleClaudeCost)
        #expect(!model.systemState.showClaudeCost)
        #expect(log.list.isEmpty)
    }

    @Test func aCustomStatusLineStillTriesSoTheRefusalCanBeShown() {
        for status in [TaskUsage.ClaudeStatus.custom, .unavailable] {
            let log = Log()
            let model = usage(log, claude: status)
            model.perform(.toggleClaudeUsage)
            #expect(log.list == [.setClaudeUsage(true)], "\(status)")
        }
    }

    @Test func aSecondClickWhileItRunsAsksForNothing() {
        let log = Log()
        let model = usage(log)
        model.perform(.toggleClaudeUsage)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(true)])
    }

    @Test func aNewAttemptClearsTheLastError() {
        let log = Log()
        let model = usage(log, claude: .custom)
        model.updateSystem { $0.claudeUsageError = "Couldn’t." }
        model.perform(.toggleClaudeUsage)
        #expect(model.systemState.claudeUsageError == nil)
    }

    @Test func beforeTheStatusIsReadTheSwitchDoesNothing() {
        let log = Log()
        let model = usage(log, claude: nil)
        model.perform(.toggleClaudeUsage)
        #expect(log.list.isEmpty && !model.systemState.claudeUsageBusy)
        #expect(!model.keyRows.contains(.toggleClaudeUsage))
    }

    @Test func aReadClearsTheErrorOnlyWhenTheStatusChanged() {
        var state = SystemSettingsState()
        state.claudeUsage = .custom
        state.claudeUsageError = "refused"
        state.claudeStatusRead(.custom)
        #expect(state.claudeUsageError == "refused" && state.claudeUsage == .custom)
        state.claudeStatusRead(.absent)
        #expect(state.claudeUsageError == nil && state.claudeUsage == .absent)
        state.claudeUsageError = "again"
        state.claudeStatusRead(.absent)
        #expect(state.claudeUsageError == "again")
    }

    @Test func codexFlipsAndAsksForTheNewValue() {
        let log = Log()
        let model = usage(log, codex: true)
        model.perform(.toggleCodexUsage)
        #expect(!model.systemState.showCodexUsage)
        model.perform(.toggleCodexUsage)
        #expect(model.systemState.showCodexUsage)
        #expect(log.list == [.setShowCodexUsage(false), .setShowCodexUsage(true)])
    }

    @Test func usageActionsRequireTheUsagePage() {
        let log = Log()
        let model = usage(log, claude: .installed)
        model.perform(.back)
        for page in [nil, RootRowKind.general, .about] {
            if let page { model.perform(.openPage(page)) }
            #expect(model.route == (page?.route ?? .root))
            for action in [SettingsAction.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle,
                           .toggleAgyUsage, .toggleClaudeCost, .toggleProviderDetails] {
                model.perform(action)
            }
            #expect(log.list.isEmpty)
            #expect(model.systemState.showCodexUsage && !model.systemState.claudeUsageBusy)
            #expect(!model.systemState.refreshUsageWhileIdle && !model.systemState.showClaudeCost
                    && !model.systemState.showProviderDetails)
            if page != nil { model.perform(.back) }
        }
    }

    @Test func usageSwitchesAreRowsTheArrowsReach() {
        let model = usage(Log(), claude: .absent)
        #expect(model.keyRows == [.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails])
        for action in [SettingsAction.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails] {
            #expect(action.isRow && action.inList && !action.hasChevron)
        }
    }

    @Test func idleUsageRefreshSwitchDisclosesProviderChecksAndCanBeRevoked() {
        let log = Log()
        let model = usage(log, claude: .absent, codex: false)
        let disclosure = SystemRows.idleUsageFootnote
        for name in ["Claude", "Codex", "Antigravity"] { #expect(disclosure.contains(name)) }
        #expect(disclosure.contains("may contact their providers"))
        let width = (disclosure as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        #expect(ceil(width) <= Metrics.expandedWidth - 2 * SettingsGrid.marginEdge)
        #expect(!model.systemState.refreshUsageWhileIdle)
        model.perform(.toggleRefreshUsageWhileIdle)
        #expect(model.systemState.refreshUsageWhileIdle)
        model.perform(.toggleRefreshUsageWhileIdle)
        #expect(!model.systemState.refreshUsageWhileIdle)
        #expect(log.list == [.setRefreshUsageWhileIdle(true), .setRefreshUsageWhileIdle(false)])
    }

    @Test func providerDetailsSwitchIsOffByDefaultAndDoesNotOptIntoIdleRefresh() {
        let log = Log()
        let model = usage(log, claude: .absent, codex: false)
        #expect(!model.systemState.showProviderDetails)
        #expect(model.keyRows.contains(.toggleProviderDetails))
        #expect(SettingsAction.toggleProviderDetails.isRow && SettingsAction.toggleProviderDetails.inList)
        #expect(SystemRows.providerDetailsFootnote.contains("in memory on this Mac"))
        model.perform(.toggleProviderDetails)
        #expect(model.systemState.showProviderDetails && !model.systemState.refreshUsageWhileIdle)
        model.perform(.toggleProviderDetails)
        #expect(!model.systemState.showProviderDetails && !model.systemState.refreshUsageWhileIdle)
        #expect(log.list == [.setShowProviderDetails(true), .setShowProviderDetails(false)])
    }

    // MARK: Antigravity

    @Test func agyOffAsksToInstallAndWaitsForTheAnswer() {
        let log = Log()
        let model = usage(log, agy: .absent, agyHooks: .installed)
        model.perform(.toggleAgyUsage)
        #expect(log.list == [.setAgyUsage(true)])
        #expect(!model.systemState.agyUsageOn, "the switch moves when the file says so, not on the click")
        #expect(model.systemState.agyUsageBusy)
        #expect(!model.systemState.claudeUsageBusy, "Claude's switch is its own")
    }

    @Test func agyOnAsksToRemove() {
        let log = Log()
        let model = usage(log, agy: .installed, agyHooks: .installed)
        #expect(model.systemState.agyUsageOn)
        model.perform(.toggleAgyUsage)
        #expect(log.list == [.setAgyUsage(false)])
    }

    @Test func aCustomOrUnavailableAgyStatusLineStillTriesSoTheRefusalCanBeShown() {
        for status in [TaskUsage.ClaudeStatus.custom, .unavailable] {
            let log = Log()
            let model = usage(log, agy: status, agyHooks: .installed)
            model.perform(.toggleAgyUsage)
            #expect(log.list == [.setAgyUsage(true)], "\(status)")
        }
    }

    @Test func aSecondAgyClickWhileItRunsAsksForNothing() {
        let log = Log()
        let model = usage(log, agy: .absent, agyHooks: .installed)
        model.perform(.toggleAgyUsage)
        model.perform(.toggleAgyUsage)
        #expect(log.list == [.setAgyUsage(true)])
    }

    @Test func aNewAgyAttemptClearsTheLastError() {
        let model = usage(Log(), agy: .custom, agyHooks: .installed)
        model.updateSystem { $0.agyUsageError = "Couldn’t." }
        model.perform(.toggleAgyUsage)
        #expect(model.systemState.agyUsageError == nil)
    }

    @Test func beforeAgysStatusIsReadTheSwitchDoesNothingAndHasNoRow() {
        let log = Log()
        let model = usage(log, agy: nil, agyHooks: .installed)
        model.perform(.toggleAgyUsage)
        #expect(log.list.isEmpty && !model.systemState.agyUsageBusy)
        #expect(!model.systemState.showsAgyUsage && !model.keyRows.contains(.toggleAgyUsage))
    }

    @Test func theAgySwitchDoesNothingOffTheUsagePage() {
        let log = Log()
        let model = usage(log, agy: .absent, agyHooks: .installed)
        model.perform(.back)
        model.perform(.openPage(.about))
        model.perform(.toggleAgyUsage)
        #expect(log.list.isEmpty && !model.systemState.agyUsageBusy)
    }

    @Test func anAgyReadClearsTheErrorOnlyWhenTheStatusChanged() {
        var state = SystemSettingsState()
        state.agyUsage = .custom
        state.agyUsageError = "refused"
        state.agyStatusRead(.custom)
        #expect(state.agyUsageError == "refused" && state.agyUsage == .custom)
        state.agyStatusRead(.absent)
        #expect(state.agyUsageError == nil && state.agyUsage == .absent)
        state.agyUsageError = "again"
        state.agyStatusRead(.absent)
        #expect(state.agyUsageError == "again")
        #expect(state.claudeUsage == nil && state.claudeUsageError == nil, "Claude's half is untouched")
    }

    @Test func theAgyRowShowsOnlyForHooksOrAnInstalledStatusLineOnceTheStatusIsKnown() {
        let cases: [(HookState, TaskUsage.ClaudeStatus?, Bool)] = [
            (.installed, .absent, true), (.installed, .installed, true), (.installed, .custom, true),
            (.notInstalled, .installed, true), (.unknown, .installed, true), (.partial, .installed, true),
            (.notInstalled, .absent, false), (.notInstalled, .custom, false), (.notInstalled, .unavailable, false),
            (.partial, .absent, false), (.readFailed, .absent, false), (.unknown, .absent, false),
            (.installed, nil, false), (.notInstalled, nil, false),
        ]
        for (hooks, status, shown) in cases {
            let model = usage(Log(), agy: status, agyHooks: hooks)
            #expect(model.systemState.showsAgyUsage == shown, "\(hooks) \(String(describing: status))")
            #expect(model.keyRows.contains(.toggleAgyUsage) == shown, "\(hooks) \(String(describing: status))")
        }
    }

    @Test func theAgyRowComesAfterCodexAndBeforeIdleRefresh() {
        let model = usage(Log(), claude: .absent, agy: .absent, agyHooks: .installed)
        #expect(model.keyRows == [.toggleClaudeUsage, .toggleCodexUsage, .toggleAgyUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails])
        #expect(SettingsAction.toggleAgyUsage.isRow && SettingsAction.toggleAgyUsage.inList
                && !SettingsAction.toggleAgyUsage.hasChevron)
    }

    @Test func theInstalledAgyRowNamesIdleChecksOnlyWhenEnabled() {
        let model = usage(Log(), agy: .installed)
        func status() -> String? { SystemRows.usageRows(model.systemState).first { $0.agent == .agy }?.status }
        #expect(status() == "Bellhop’s status line is installed.")
        model.perform(.toggleRefreshUsageWhileIdle)
        #expect(status() == "Bellhop’s status line is installed. Idle checks can also update quota.")
        model.updateSystem { $0.agyUsage = .absent; $0.hooks[.agy] = .installed }
        #expect(status() == "Adds Bellhop’s status line to Antigravity CLI.")
    }

    @Test func withoutTheAgyRowClaudeAndCodexAreAsTheyWere() {
        let model = usage(Log(), claude: .absent, agy: .absent, agyHooks: .notInstalled)
        #expect(model.keyRows == [.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails])
        model.perform(.toggleClaudeUsage)
        model.perform(.toggleCodexUsage)
        #expect(model.systemState.claudeUsageBusy && !model.systemState.showCodexUsage)
    }

    @Test func reopeningSettingsClearsTheUsageVoiceOverRestoreRequest() {
        let model = usage(Log())
        model.perform(.back)
        #expect(model.route == .root)
        #expect(model.returnedRootRow == .usageAndCosts)
        #expect(model.reveal == .openPage(.usageAndCosts))
        #expect(model.keyFocus == nil)

        model.islandClosed()
        model.perform(.open)
        #expect(model.route == .root)
        #expect(model.returnedRootRow == nil && model.reveal == nil)
    }

    @Test func staleUsageSwitchesDoNothingAfterSettingsCloses() {
        let log = Log()
        let model = usage(log, claude: .installed, agy: .installed, agyHooks: .installed)
        let actions = model.keyRows
        #expect(actions.count == 6)

        model.islandClosed()
        for action in actions { model.perform(action) }
        #expect(log.list.isEmpty)
    }

    @Test(arguments: [TaskUsage.ClaudeStatus.absent, .installed])
    func usageReservesRoomForAllSwitchFootnotesAndErrors(claude: TaskUsage.ClaudeStatus) {
        let model = usage(Log(), claude: claude, agy: .installed, agyHooks: .installed)
        let footnoteWidth = Metrics.expandedWidth - 2 * SettingsGrid.marginEdge
        let attributes = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 11)]
        let costFootnote = SystemRows.claudeCostDetail(model.systemState)
        #expect(ceil((costFootnote as NSString).size(withAttributes: attributes).width) <= footnoteWidth)

        let providerRows = 2 * SettingsLayout.usageDetailRow + SettingsMetrics.rowHeight
        let footnotes = 3 * SettingsLayout.footerGap + 4 * SettingsLayout.footerLineHeight
        let switches = 3 * (SettingsLayout.generalGroupGap + SettingsMetrics.rowHeight)
        let height = SettingsMetrics.pageInset + providerRows + footnotes + switches + SettingsMetrics.pageFoot
        #expect(model.pageHeight == height)

        model.updateSystem { $0.claudeCostError = "Could not update estimated-cost sharing." }
        let errorHeight = SettingsLayout.footerGap + 2 * SettingsLayout.footerLineHeight
        #expect(model.pageHeight == height + errorHeight)
        model.updateSystem { $0.claudeCostError = nil; $0.providerDetailsError = SystemRows.providerDetailsRevokeError }
        #expect(model.pageHeight == height + errorHeight)
    }

    @Test func theAgyRowChangesUsageHeightAndLeavesGeneralCompact() {
        let model = usage(Log(), agy: .absent)
        let twoProviders = model.pageHeight
        model.updateSystem { $0.hooks[.agy] = .installed }
        #expect(model.pageHeight == twoProviders + SettingsLayout.usageDetailRow)
        model.updateSystem { $0.agyUsageError = "Couldn’t add the status line." }
        #expect(model.pageHeight == twoProviders + SettingsLayout.usageDetailRow, "the error fits its own row")
        model.updateSystem { $0.hooks[.agy] = .notInstalled }
        #expect(model.pageHeight == twoProviders)
        #expect(SystemRows.usageRows(model.systemState).allSatisfy { $0.agent != .agy })
        #expect(SystemRows.usageRootRow(model.systemState).dot == nil)

        model.perform(.back)
        #expect(model.route == .root)
        model.perform(.openPage(.general))
        #expect(model.pageHeight == SettingsLayout.general)
        model.updateSystem { $0.hooks[.agy] = .installed }
        #expect(model.pageHeight == SettingsLayout.general)
        #expect(SystemRows.usageRootRow(model.systemState).dot == .red, "the returning row keeps its error")
    }

    /// A later agent declares no usage and is listed dimmed, with an explanation in its row.
    private static var withoutUsage: AgentDescriptor {
        var support = AgentDescriptor.claude.support
        support[.usage] = .unsupported("not offered for Future yet")
        return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                               processModel: .ownProcess, approvalTiming: nil, support: support)
    }

    @Test func dimmedAgentsIncreaseUsageHeightUntilItScrollsAndAreSkippedByKeys() {
        let model = usage(Log())
        let keys = model.keyRows
        let twoProviders = model.pageHeight
        model.updateSystem { $0.roster = AgentDescriptor.all + [Self.withoutUsage] }
        #expect(model.pageHeight == twoProviders + SettingsLayout.usageDetailRow)
        #expect(model.keyRows == keys)

        model.updateSystem { state in
            for index in 1...4 {
                let future = Self.withoutUsage
                state.roster.append(AgentDescriptor(id: AgentID(rawValue: "future-\(index)"),
                                                    name: future.name, shortName: future.shortName,
                                                    processModel: .ownProcess, approvalTiming: nil, support: future.support))
            }
        }
        #expect(model.pageHeight == SettingsLayout.full)
        #expect(model.keyRows == keys)
    }

    @MainActor @Test func theOverflowingUsagePageRegistersItsViewport() async throws {
        final class Viewport { var rect: CGRect? }
        let viewport = Viewport()
        let model = usage(Log(), claude: .installed, agy: .installed, agyHooks: .installed)
        model.updateSystem { $0.roster = AgentDescriptor.all + [Self.withoutUsage] }
        let frame = CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: SettingsLayout.full)
        let page = SettingsUsagePage(model: model, ui: IslandUI())
            .frame(width: frame.width, height: frame.height)
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(ScrollRegionsKey.self) { viewport.rect = $0[.subMode] }
        let host = NSHostingView(rootView: page)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { viewport.rect != nil }
        #expect(viewport.rect == frame)
        withExtendedLifetime(window) {}
    }

    @Test func setupAndBillingInstructionsStayWithTheirControls() {
        let model = usage(Log(), claude: .absent, agy: .absent, agyHooks: .installed)
        let providers = SystemRows.usageRows(model.systemState)
        #expect(providers.first { $0.agent == .claude }?.detail?.contains("Adds Bellhop’s status line") == true)
        let agy = providers.first { $0.agent == .agy }
        #expect(agy?.detail?.contains("Antigravity CLI") == true)
        #expect(agy?.detail == "Adds Bellhop’s status line to Antigravity CLI.")
        #expect(SystemRows.claudeCostDetail(model.systemState).contains("Requires Show Claude usage"))
        #expect(SystemRows.claudeCostDetail(model.systemState).contains("can differ from your bill"))

        model.updateSystem { $0.claudeUsage = .installed }
        #expect(SystemRows.claudeCostDetail(model.systemState) == SystemRows.claudeCostFootnote)
        #expect(SystemRows.claudeCostTitle.contains("Claude"))
    }

    @Test func registryOrderIsKeptAndAnExistingCostOptInCanAlwaysBeRevoked() {
        let log = Log()
        let model = usage(log, claude: .installed)
        model.updateSystem { $0.roster = [.codex, Self.withoutUsage, .claude] }
        let rows = SystemRows.usageRows(model.systemState)
        #expect(rows.map(\.action) == [.toggleCodexUsage, nil, .toggleClaudeUsage])
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(model.keyRows == [.toggleCodexUsage, .toggleClaudeUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails, .toggleClaudeCost])
        model.perform(.toggleClaudeCost)
        model.updateSystem { $0.roster = [.codex, Self.withoutUsage] }
        #expect(SystemRows.claudeCostAvailable(model.systemState))
        #expect(model.keyRows.last == .toggleClaudeCost)
        model.perform(.toggleClaudeCost)
        #expect(!SystemRows.claudeCostAvailable(model.systemState))
        #expect(!model.keyRows.contains(.toggleClaudeCost))
        model.perform(.toggleClaudeCost)
        #expect(!model.systemState.showClaudeCost)
        #expect(log.list == [.setShowClaudeCost(true), .setShowClaudeCost(false)])
    }

    @Test func theRootUsageRowFollowsEnabledProvidersAndKeepsPermissionErrorsVisible() {
        let model = usage(Log(), claude: nil, codex: false, agy: .absent, agyHooks: .installed)
        func row() -> RootRow { SystemRows.usageRootRow(model.systemState) }
        #expect(row().value == "Off · Estimates off" && row().dot == nil)
        model.perform(.toggleCodexUsage)
        #expect(row().value == "1 agent · Estimates off" && row().dot == nil)
        model.updateSystem { $0.claudeUsage = .installed; $0.agyUsage = .installed; $0.showClaudeCost = true }
        model.perform(.back)
        #expect(row().value == "3 agents · Estimates on" && row().dot == nil)
        model.updateSystem { $0.claudeCostError = "Permission denied" }
        #expect(row().accessibilityValue == "3 agents · Estimates on · Needs attention" && row().dot == .red)
        model.updateSystem { $0.claudeUsage = .unavailable }
        #expect(row().accessibilityValue == "2 agents · Estimates on · Needs attention" && row().dot == .red)
    }

    @Test func theAgyErrorWordsNameWhatWentWrong() {
        #expect(SystemRows.agyUsageError(status: .custom, installing: true)
                == "Antigravity CLI already has a status line of its own, so Bellhop left it alone.")
        #expect(SystemRows.agyUsageError(status: .unavailable, installing: true)
                == "Couldn’t add Bellhop’s status line to Antigravity CLI’s settings.")
        #expect(SystemRows.agyUsageError(status: .installed, installing: false)
                == "Couldn’t remove Bellhop’s status line from Antigravity CLI’s settings.")
        #expect(SystemRows.claudeUsageError(status: .custom, installing: true).contains("Claude Code"),
                "Claude's words are its own")
    }
}

// MARK: - Usage & Costs: the real round trip on the fake hook

extension UsageHookProcessTests {
    private final class Prefs_ {
        var codex = true
        var refreshUsageWhileIdle = false
    }

    /// The two status reads: all the app asks for until a switch is flipped.
    private static let reads: Set<String> = ["statusline-status", "agy-statusline-status"]

    private struct Rig {
        let controller: IslandController
        let fake: FakeStatusLineHook
        let usage: TaskUsage
        let clock = UsageClock()
        let prefs = Prefs_()
        var model: SettingsModel { controller.settingsModel! }

        init(state: String, agy: String = "absent", codexStored: Bool = true, idleRefreshStored: Bool = false,
             cached: TaskUsage.ClaudeStatus? = nil,
             cachedAgy: TaskUsage.ClaudeStatus? = nil, openSettings: Bool = true, support: URL = TestEnv.support) {
            _ = TestEnv.support
            fake = FakeStatusLineHook.using(state: state, agy: agy)
            usage = TaskUsage(codexRoot: support, support: support, hook: fake.hook, claudeStatus: cached,
                              agyStatus: cachedAgy, clock: clock.now)
            prefs.codex = codexStored
            prefs.refreshUsageWhileIdle = idleRefreshStored
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: usage)
            controller = c
            c.runHooks = { _, _ in }
            let prefs = prefs
            var controls = fakeGeneralControls()
            controls.showCodexUsage = { prefs.codex }
            controls.setShowCodexUsage = { prefs.codex = $0 }
            controls.refreshUsageWhileIdle = { prefs.refreshUsageWhileIdle }
            controls.setRefreshUsageWhileIdle = { prefs.refreshUsageWhileIdle = $0 }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = controls
            let sound = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { true })
            let library = SoundLibrary(roots: [])
            c.soundStore = sound
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: sound, library: library, output: RecordingOutput())
            c.set(.expanded, opener: .click)
            // Wiring settings reads the status line at once, so a rig that must start with nothing
            // asked leaves it out; the process that read starts would otherwise race the first check.
            guard openSettings else { return }
            c.wireSettings()
            c.perform(.settings(.open))
            c.perform(.settings(.openPage(.usageAndCosts)))
        }
    }

    /// Hook processes answer on the main queue. True once the state holds, false only when cancelled.
    private func eventually(_ done: () -> Bool) async -> Bool {
        while !done() {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    @Test func openingSettingsReadsTheRealStatusAndTheStoredCodexChoice() async {
        let rig = Rig(state: "installed", codexStored: false)
        #expect(await eventually { rig.model.system.claudeUsage == .installed })
        #expect(rig.model.systemState.claudeUsageOn)
        #expect(!rig.model.systemState.showCodexUsage && !rig.usage.showCodex, "the stored choice, not the default")
        #expect(rig.usage.shows(.claude) && !rig.usage.shows(.codex))
        #expect(rig.fake.calls.allSatisfy { Self.reads.contains($0) }, "opening settings only reads")
        #expect(rig.fake.state == "installed")
    }

    @Test func flippingClaudeOnInstallsAndTheSwitchFollowsTheFile() async {
        let rig = Rig(state: "absent")
        #expect(await eventually { rig.model.system.claudeUsage == .absent })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(rig.model.systemState.claudeUsageBusy)
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(rig.fake.state == "installed")
        #expect(rig.model.systemState.claudeUsageOn && rig.model.systemState.claudeUsageError == nil)
        #expect(rig.usage.shows(.claude))
    }

    @Test func flippingClaudeOffRemovesItAndHidesTheLine() async {
        let rig = Rig(state: "installed")
        #expect(await eventually { rig.model.system.claudeUsage == .installed })
        rig.usage.record(reading(), for: .claude)
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(rig.fake.state == "absent")
        #expect(!rig.model.systemState.claudeUsageOn && rig.model.systemState.claudeUsageError == nil)
        #expect(!rig.usage.shows(.claude) && !rig.usage.stripLines(now: Date()).contains(.claude))
    }

    @Test func aRefusalShowsItsErrorAndTheSwitchStaysOff() async {
        let rig = Rig(state: "custom")
        #expect(await eventually { rig.model.system.claudeUsage == .custom })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(rig.fake.state == "custom", "the user's own status line is untouched")
        #expect(!rig.model.systemState.claudeUsageOn)
        #expect(rig.model.systemState.claudeUsageError == SystemRows.claudeUsageError(status: .custom, installing: true))
        #expect(!rig.usage.shows(.claude))
    }

    @Test func aWriteThatFailsShowsTheErrorAndKeepsTheState() async {
        let rig = Rig(state: "locked-off")
        #expect(await eventually { rig.model.system.claudeUsage == .absent })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(!rig.model.systemState.claudeUsageOn)
        #expect(rig.model.systemState.claudeUsageError == SystemRows.claudeUsageError(status: .absent, installing: true))
        #expect(!rig.usage.shows(.claude))
    }

    @Test func aFailedRemovalKeepsTheSwitchOnWithItsError() async {
        let rig = Rig(state: "locked-on")
        #expect(await eventually { rig.model.system.claudeUsage == .installed })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(rig.model.systemState.claudeUsageOn)
        #expect(rig.model.systemState.claudeUsageError == SystemRows.claudeUsageError(status: .installed, installing: false))
        #expect(rig.usage.shows(.claude))
    }

    @Test(arguments: ["installed", "locked-on"])
    func turningOffClaudeUsageClearsTheCostErrorWhenConsentIsRevoked(state: String) async throws {
        guard geteuid() != 0 else { return }
        let support = soundTempDir("usage-cost-revocation")
        let directory = support.appendingPathComponent("usage")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: support)
        }
        let rig = Rig(state: state, support: support)
        try #require(await eventually { rig.model.system.claudeUsage == .installed })
        rig.controller.perform(.settings(.toggleClaudeCost))
        try #require(rig.model.system.showClaudeCost)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        rig.controller.perform(.settings(.toggleClaudeCost))
        #expect(rig.model.system.showClaudeCost && rig.model.system.claudeCostError != nil)
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(rig.model.system.claudeUsageOn && rig.model.system.claudeCostError != nil)
        #expect(UsageConsent.claudeCost.isEnabled(in: directory))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        rig.controller.perform(.settings(.toggleClaudeUsage))
        try #require(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(!rig.model.system.showClaudeCost && !UsageConsent.claudeCost.isEnabled(in: directory))
        #expect(rig.model.system.claudeCostError == nil)
        #expect(rig.model.system.claudeUsageOn == (state == "locked-on"))
        #expect((SystemRows.usageRootRow(rig.model.systemState).dot == .red) == (state == "locked-on"))
    }

    @Test func externalClaudeUninstallClearsTheCostWarningAfterFailedRevocation() async throws {
        guard geteuid() != 0 else { return }
        let support = soundTempDir("usage-cost-external-uninstall")
        let directory = support.appendingPathComponent("usage")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: support)
        }
        let rig = Rig(state: "installed", support: support)
        try #require(await eventually { rig.model.system.claudeUsage == .installed })

        try Data().write(to: directory)
        rig.controller.perform(.settings(.toggleClaudeCost))
        let optInWarning = try #require(rig.model.system.claudeCostError)
        #expect(!rig.model.system.showClaudeCost)
        _ = await read(rig.usage)
        #expect(rig.model.system.claudeCostError == optInWarning)
        try FileManager.default.removeItem(at: directory)

        rig.controller.perform(.settings(.toggleClaudeCost))
        try #require(rig.model.system.showClaudeCost)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        rig.controller.perform(.settings(.toggleClaudeCost))
        let revokeWarning = try #require(rig.model.system.claudeCostError)
        #expect(rig.model.system.showClaudeCost)
        _ = await read(rig.usage)
        #expect(rig.model.system.claudeCostError == revokeWarning)

        // The external hook revokes the marker before removing the status line.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try #require(UsageConsent.claudeCost.setEnabled(false, in: directory))
        let exitCode: Int32 = await answer { done in
            Run.detached(rig.fake.hook.path, ["statusline-uninstall"]) { code, _ in done(code) }
        }
        try #require(exitCode == 0)
        rig.controller.warmUsage()
        #expect(await read(rig.usage) == .absent)
        #expect(!rig.model.system.showClaudeCost)
        #expect(rig.model.system.claudeCostError == nil)
        #expect(SystemRows.usageRootRow(rig.model.systemState).dot == nil)
    }

    @Test func theCodexSwitchStoresThePreferenceAndTheStripFollowsAtOnce() async {
        let rig = Rig(state: "absent")
        #expect(await eventually { rig.model.system.claudeUsage == .absent }, "the read opening settings has ended")
        rig.controller.perform(.settings(.toggleCodexUsage))
        #expect(!rig.prefs.codex && !rig.usage.showCodex && !rig.usage.shows(.codex))
        rig.controller.perform(.settings(.toggleCodexUsage))
        #expect(rig.prefs.codex && rig.usage.showCodex)
    }

    @Test func theCodexSwitchNeverRunsTheHook() async {
        let rig = Rig(state: "absent")
        #expect(await eventually { rig.model.system.claudeUsage == .absent }, "the read opening settings has ended")
        rig.controller.perform(.settings(.toggleCodexUsage))
        #expect(rig.fake.calls.filter { !Self.reads.contains($0) }.isEmpty)
        #expect(rig.fake.state == "absent")
    }

    @Test func theIdleRefreshSwitchReadsAndWritesThePreferenceAndUpdatesTheScheduler() {
        let rig = Rig(state: "absent", idleRefreshStored: true)
        #expect(rig.model.systemState.refreshUsageWhileIdle && rig.usage.refreshUsageWhileIdle)
        rig.controller.perform(.settings(.toggleRefreshUsageWhileIdle))
        #expect(!rig.prefs.refreshUsageWhileIdle && !rig.usage.refreshUsageWhileIdle)
        rig.controller.perform(.settings(.toggleRefreshUsageWhileIdle))
        #expect(rig.prefs.refreshUsageWhileIdle && rig.usage.refreshUsageWhileIdle)
    }

    @Test func theProviderDetailsSwitchPersistsOnlyItsConsent() throws {
        let support = soundTempDir("usage-provider-details")
        defer { try? FileManager.default.removeItem(at: support) }
        let rig = Rig(state: "absent", support: support)
        let directory = support.appendingPathComponent("usage")
        #expect(!rig.model.systemState.showProviderDetails && !rig.usage.showProviderDetails)
        rig.controller.perform(.settings(.toggleProviderDetails))
        #expect(rig.model.systemState.showProviderDetails && rig.usage.showProviderDetails)
        #expect(!rig.usage.refreshUsageWhileIdle)
        let marker = UsageConsent.providerDetails.marker(in: directory)
        #expect(try Data(contentsOf: marker).isEmpty)
        rig.controller.perform(.settings(.toggleProviderDetails))
        #expect(!rig.model.systemState.showProviderDetails && !rig.usage.showProviderDetails)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: [false, true])
    func aFailedProviderDetailsRevokeShowsTheSavedStateAndPausesIncomingDetails(externalRemoval: Bool) throws {
        guard geteuid() != 0 else { return }
        let support = soundTempDir("usage-provider-details-locked")
        let directory = support.appendingPathComponent("usage")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: support)
        }
        let rig = Rig(state: "absent", agy: "installed", cachedAgy: .installed, support: support)
        func reportPlan() {
            rig.usage.receive(["kind": AgyPlanReading.kind, "agent": "agy", "plan": "Google AI Pro",
                               "ts": rig.clock.now().timeIntervalSince1970])
        }
        rig.controller.perform(.settings(.toggleProviderDetails))
        reportPlan()
        try #require(rig.usage.accountDetails(for: .agy, now: rig.clock.now()) != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        rig.clock.advance(1)
        rig.controller.perform(.settings(.toggleProviderDetails))
        #expect(rig.model.systemState.showProviderDetails)
        #expect(rig.model.systemState.providerDetailsError == SystemRows.providerDetailsRevokeError)
        let failedRow = SystemRows.usageRootRow(rig.model.systemState)
        #expect(failedRow.dot == .red && failedRow.accessibilityValue.contains("Needs attention"))
        #expect(UsageConsent.providerDetails.isEnabled(in: directory))
        #expect(TaskUsage(codexRoot: support, support: support).showProviderDetails == rig.usage.showProviderDetails)
        #expect(rig.usage.accountDetails(for: .agy, now: rig.clock.now()) == nil)
        rig.clock.advance(1)
        reportPlan()
        #expect(rig.usage.accountDetails(for: .agy, now: rig.clock.now()) == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if externalRemoval {
            try #require(UsageConsent.providerDetails.setEnabled(false, in: directory))
            reportPlan()
        } else {
            rig.controller.perform(.settings(.toggleProviderDetails))
        }
        #expect(!rig.model.systemState.showProviderDetails)
        #expect(rig.model.systemState.providerDetailsError == nil)
        let retriedRow = SystemRows.usageRootRow(rig.model.systemState)
        #expect(retriedRow.dot == nil && !retriedRow.accessibilityValue.contains("Needs attention"))
        #expect(!TaskUsage(codexRoot: support, support: support).showProviderDetails)
    }

    @Test func observingOffConsentDoesNotClearAFailedActivation() throws {
        let support = soundTempDir("usage-provider-details-invalid-marker")
        defer { try? FileManager.default.removeItem(at: support) }
        let directory = support.appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("invalid marker".utf8).write(to: UsageConsent.providerDetails.marker(in: directory))
        let rig = Rig(state: "absent", support: support)
        rig.controller.perform(.settings(.toggleProviderDetails))
        try #require(rig.model.systemState.providerDetailsError == SystemRows.providerDetailsSaveError)

        rig.usage.onProviderDetailsConsent?(false)
        #expect(!rig.model.systemState.showProviderDetails)
        #expect(rig.model.systemState.providerDetailsError == SystemRows.providerDetailsSaveError)
        #expect(SystemRows.usageRootRow(rig.model.systemState).dot == .red)
    }

    // MARK: Readings are cached before the first expand

    @Test func collapsingReadsTheStatusWithoutAnyExpand() async {
        let rig = Rig(state: "installed", openSettings: false)
        #expect(rig.usage.claudeStatus == nil && rig.fake.calls.isEmpty, "nothing has asked yet")
        rig.controller.set(.collapsed)
        #expect(await eventually { rig.usage.claudeStatus == .installed }, "read as the island collapsed")
        #expect(await eventually { rig.usage.agyStatus == .absent }, "and Antigravity's with it")
        #expect(rig.fake.calls.contains("statusline-status") && rig.fake.calls.contains("agy-statusline-status"))
    }

    @Test func theLaunchWarmUpReadsTheStatusAndLeavesTheRestAlone() async {
        let rig = Rig(state: "installed", agy: "installed", openSettings: false)
        rig.controller.warmUsage()
        #expect(await eventually { rig.usage.claudeStatus == .installed && rig.usage.agyStatus == .installed })
        #expect(rig.fake.calls.allSatisfy { Self.reads.contains($0) } && rig.fake.state == "installed")
        #expect(rig.fake.calls.sorted() == ["agy-statusline-status", "statusline-status"], "one read of each")
    }

    @Test func aSecondWarmUpInsideTheThrottleReadsNothingMore() async {
        let rig = Rig(state: "installed", openSettings: false)
        rig.controller.warmUsage()
        #expect(await eventually { rig.usage.claudeStatus == .installed && rig.usage.agyStatus == .absent })
        let reads = rig.fake.calls.count
        rig.controller.warmUsage()
        rig.controller.warmUsage()
        #expect(rig.fake.calls.count == reads, "throttled as before")
    }

    // MARK: Settings stays in step with every read

    @Test func aRefusalClearsOnceTheFileReadsDifferently() async {
        let rig = Rig(state: "custom")
        #expect(await eventually { rig.model.system.claudeUsage == .custom })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        #expect(rig.model.systemState.claudeUsageError != nil)
        rig.fake.state = "absent"
        let status = await read(rig.usage)
        #expect(status == .absent)
        #expect(rig.model.systemState.claudeUsage == .absent && rig.model.systemState.claudeUsageError == nil,
                "the condition the error described is gone")
    }

    @Test func aReadThatSeesTheSameThingKeepsTheError() async {
        let rig = Rig(state: "custom")
        #expect(await eventually { rig.model.system.claudeUsage == .custom })
        rig.controller.perform(.settings(.toggleClaudeUsage))
        #expect(await eventually { !rig.model.system.claudeUsageBusy })
        _ = await read(rig.usage)
        #expect(rig.model.systemState.claudeUsageError == SystemRows.claudeUsageError(status: .custom, installing: true))
    }

    @Test func aReadTheIslandMakesOnItsOwnMovesTheSwitch() async {
        let rig = Rig(state: "installed")
        #expect(await eventually { rig.model.system.claudeUsage == .installed })
        rig.fake.state = "absent"
        _ = await read(rig.usage)
        #expect(!rig.model.systemState.claudeUsageOn, "no settings action was involved")
    }

    @Test func openingSettingsShowsWhatTheIslandAlreadyKnowsAtOnce() async {
        let rig = Rig(state: "absent", cached: .installed)
        #expect(rig.model.system.claudeUsage == .installed, "the cached status, before the read returns")
        #expect(await eventually { rig.model.system.claudeUsage == .absent }, "then the read corrects it")
    }

    // MARK: Antigravity

    private func agyRig(state: String = "absent", agy: String) -> Rig {
        let rig = Rig(state: state, agy: agy)
        rig.model.updateSystem { $0.hooks[.agy] = .installed }
        return rig
    }

    @Test func openingSettingsReadsAgysStatusToo() async {
        let rig = Rig(state: "absent", agy: "installed")
        #expect(await eventually { rig.model.system.agyUsage == .installed })
        #expect(rig.model.systemState.agyUsageOn && rig.usage.shows(.agy))
        #expect(rig.fake.agyState == "installed", "reading changes nothing")
    }

    @Test func flippingAgyOnInstallsAndTheSwitchFollowsTheFile() async {
        let rig = agyRig(agy: "absent")
        #expect(await eventually { rig.model.system.agyUsage == .absent })
        rig.controller.perform(.settings(.toggleAgyUsage))
        #expect(rig.model.systemState.agyUsageBusy)
        #expect(await eventually { !rig.model.system.agyUsageBusy })
        #expect(rig.fake.agyState == "installed" && rig.fake.state == "absent", "only Antigravity's file changed")
        #expect(rig.model.systemState.agyUsageOn && rig.model.systemState.agyUsageError == nil)
        #expect(rig.usage.agyStatus == .installed && rig.usage.shows(.agy))
        #expect(rig.fake.calls.contains("agy-statusline-install") && !rig.fake.calls.contains("statusline-install"))
    }

    @Test func flippingAgyOffRemovesItAndHidesTheLine() async {
        let rig = agyRig(agy: "installed")
        #expect(await eventually { rig.model.system.agyUsage == .installed })
        rig.usage.record(reading(), for: .agy)
        rig.controller.perform(.settings(.toggleAgyUsage))
        #expect(await eventually { !rig.model.system.agyUsageBusy })
        #expect(rig.fake.agyState == "absent")
        #expect(!rig.model.systemState.agyUsageOn && rig.model.systemState.agyUsageError == nil)
        #expect(!rig.usage.shows(.agy) && !rig.usage.stripLines(now: Date()).contains(.agy))
    }

    @Test func anAgyRefusalShowsItsErrorAndTheSwitchStaysOff() async {
        let rig = agyRig(agy: "custom")
        #expect(await eventually { rig.model.system.agyUsage == .custom })
        rig.controller.perform(.settings(.toggleAgyUsage))
        #expect(await eventually { !rig.model.system.agyUsageBusy })
        #expect(rig.fake.agyState == "custom", "the user's own status line is untouched")
        #expect(!rig.model.systemState.agyUsageOn)
        #expect(rig.model.systemState.agyUsageError == SystemRows.agyUsageError(status: .custom, installing: true))
        #expect(rig.model.systemState.claudeUsageError == nil)
    }

    @Test func aFailedAgyRemovalKeepsTheSwitchOnWithItsError() async {
        let rig = agyRig(agy: "locked-on")
        #expect(await eventually { rig.model.system.agyUsage == .installed })
        rig.controller.perform(.settings(.toggleAgyUsage))
        #expect(await eventually { !rig.model.system.agyUsageBusy })
        #expect(rig.model.systemState.agyUsageOn)
        #expect(rig.model.systemState.agyUsageError == SystemRows.agyUsageError(status: .installed, installing: false))
    }

    @Test func anAgyErrorClearsOnceTheFileReadsDifferentlyAndStaysOnTheSameRead() async {
        let rig = agyRig(agy: "custom")
        #expect(await eventually { rig.model.system.agyUsage == .custom })
        rig.controller.perform(.settings(.toggleAgyUsage))
        #expect(await eventually { !rig.model.system.agyUsageBusy })
        _ = await answer { done in rig.usage.refreshAgyStatus(force: true) { done($0) } }
        #expect(rig.model.systemState.agyUsageError != nil, "the same answer keeps the refusal")
        rig.fake.agyState = "absent"
        let status = await answer { done in rig.usage.refreshAgyStatus(force: true) { done($0) } }
        #expect(status == .absent && rig.model.systemState.agyUsageError == nil)
    }

    @Test func turningAgyHooksOffNeverStrandsAnInstalledStatusLine() async {
        let rig = Rig(state: "absent", agy: "installed")
        #expect(await eventually { rig.model.system.agyUsage == .installed })
        rig.model.updateSystem { $0.hooks[.agy] = .notInstalled }
        #expect(rig.model.systemState.showsAgyUsage, "hooks off, status line still there: the switch to remove it stays")
        rig.model.updateSystem { $0.agyUsage = .absent }
        #expect(!rig.model.systemState.showsAgyUsage)
    }

    // MARK: Which status reads happen when

    @Test func theRefreshAsksForBothStatusesOncePerWindow() async {
        let fake = FakeStatusLineHook.using(state: "installed", agy: "installed")
        let clock = UsageClock()
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, hook: fake.hook, clock: clock.now)
        usage.refresh()
        #expect(await eventually { usage.claudeStatus == .installed && usage.agyStatus == .installed })
        #expect(fake.calls.sorted() == ["agy-statusline-status", "statusline-status"])
        clock.advance(59)
        usage.refresh()
        #expect(fake.calls.count == 2, "inside the window nothing more is asked")
        clock.advance(1)
        fake.agyState = "absent"
        usage.refresh()
        #expect(await eventually { usage.agyStatus == .absent })
        #expect(fake.calls.sorted() == ["agy-statusline-status", "agy-statusline-status",
                                        "statusline-status", "statusline-status"])
    }
}
