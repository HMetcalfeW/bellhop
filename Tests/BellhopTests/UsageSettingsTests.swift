import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// Usage display lives in Settings → General: "Show Claude usage" installs or removes Claude Code's
// status line, "Show Codex usage" is a display preference, and the island's strip draws only the
// agents that are switched on and have a reading. Nothing here touches ~/.claude or ~/.codex: the
// hook is a fake script that keeps its state in a temp directory and returns the real exit codes
// (`statusline-status`: 0 installed, 1 absent, 2 a status line of the user's own, 3 unavailable).

/// A stand-in for `bellhop-hook`'s three status-line commands. `state` is one of `installed`, `absent`,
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
        case "$1" in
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

    /// The commands run so far, in order.
    var calls: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// A fake of its own, with its state set and its call log empty.
    static func using(state: String) -> FakeStatusLineHook {
        let fake = FakeStatusLineHook()
        fake.state = state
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
        #expect(usage.stripLines(now: Date()) == [.claude])
        let result = await change(usage, install: false)
        #expect(result.status == .absent && result.succeeded)
        #expect(fake.state == "absent")
        #expect(!usage.shows(.claude) && usage.stripLines(now: Date()).isEmpty, "the cached reading is gone from the strip")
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
        #expect(usage.shows(.claude) && usage.stripLines(now: Date()) == [.claude], "still installed, still shown")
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

    @Test func anAgentThatIsOnButHasNoReadingDrawsNoLine() {
        #expect(usage(readings: [.codex]).stripLines(now: Date()) == [.codex])
        #expect(usage(readings: [.claude]).stripLines(now: Date()) == [.claude])
        #expect(usage(readings: []).stripLines(now: Date()).isEmpty)
    }

    @Test func claudeIsHiddenUntilTheStatusLineHasBeenReadAsInstalled() {
        for status in [nil, .absent, .custom, .unavailable] as [TaskUsage.ClaudeStatus?] {
            #expect(!usage(claude: status).shows(.claude), "\(String(describing: status))")
        }
        #expect(usage(claude: .installed).shows(.claude))
    }

    @Test func aReportedRateLimitCountsAsSomethingToShow() {
        let usage = usage(readings: [])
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

    @Test func theStripIsAsTallAsItsLinesAndTheIslandFollows() {
        #expect(UsageStrip.height(lines: 0) == 0)
        #expect(UsageStrip.height(lines: 1) == 1 + UsageStrip.lineHeight)
        #expect(UsageStrip.height(lines: 2) == UsageStrip.height, "the tallest strip is the panel's allowance")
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
}

// MARK: - General's model: the switches ask for work

@Suite struct UsageSettingsModelTests {
    private final class Log { var list: [SettingsEffect] = [] }

    private func general(_ log: Log, claude: TaskUsage.ClaudeStatus? = .absent, codex: Bool = true) -> SettingsModel {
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
        }
        model.perform(.openPage(.general))
        log.list = []
        return model
    }

    private final class Silent: SoundPreviewing {
        func preview(_ c: SoundChoice, as moment: SoundMoment) {}
        func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) {}
        func stopPreview() {}
    }

    @Test func claudeOffAsksToInstallAndWaitsForTheAnswer() {
        let log = Log()
        let model = general(log, claude: .absent)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(true)])
        #expect(!model.systemState.claudeUsageOn, "the switch moves when the file says so, not on the click")
        #expect(model.systemState.claudeUsageBusy)
    }

    @Test func claudeOnAsksToRemove() {
        let log = Log()
        let model = general(log, claude: .installed)
        #expect(model.systemState.claudeUsageOn)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(false)])
    }

    @Test func aCustomStatusLineStillTriesSoTheRefusalCanBeShown() {
        for status in [TaskUsage.ClaudeStatus.custom, .unavailable] {
            let log = Log()
            let model = general(log, claude: status)
            model.perform(.toggleClaudeUsage)
            #expect(log.list == [.setClaudeUsage(true)], "\(status)")
        }
    }

    @Test func aSecondClickWhileItRunsAsksForNothing() {
        let log = Log()
        let model = general(log)
        model.perform(.toggleClaudeUsage)
        model.perform(.toggleClaudeUsage)
        #expect(log.list == [.setClaudeUsage(true)])
    }

    @Test func aNewAttemptClearsTheLastError() {
        let log = Log()
        let model = general(log, claude: .custom)
        model.updateSystem { $0.claudeUsageError = "Couldn’t." }
        model.perform(.toggleClaudeUsage)
        #expect(model.systemState.claudeUsageError == nil)
    }

    @Test func beforeTheStatusIsReadTheSwitchDoesNothing() {
        let log = Log()
        let model = general(log, claude: nil)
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
        let model = general(log, codex: true)
        model.perform(.toggleCodexUsage)
        #expect(!model.systemState.showCodexUsage)
        model.perform(.toggleCodexUsage)
        #expect(model.systemState.showCodexUsage)
        #expect(log.list == [.setShowCodexUsage(false), .setShowCodexUsage(true)])
    }

    @Test func neitherSwitchDoesAnythingOffTheGeneralPage() {
        let log = Log()
        let model = general(log, claude: .absent)
        model.perform(.back)
        model.perform(.openPage(.about))
        model.perform(.toggleClaudeUsage)
        model.perform(.toggleCodexUsage)
        #expect(log.list.isEmpty)
        #expect(model.systemState.showCodexUsage && !model.systemState.claudeUsageBusy)
    }

    @Test func bothSwitchesAreRowsTheArrowsReach() {
        let model = general(Log(), claude: .absent)
        #expect(model.keyRows.suffix(3) == [.toggleClaudeUsage, .toggleCodexUsage, .openWaitingShortcut])
        for action in [SettingsAction.toggleClaudeUsage, .toggleCodexUsage] {
            #expect(action.isRow && !action.inList && !action.hasChevron)
        }
    }
}

// MARK: - General's controller: the real round trip on the fake hook

extension UsageHookProcessTests {
    private final class Prefs_ { var codex = true }

    private struct Rig {
        let controller: IslandController
        let fake: FakeStatusLineHook
        let usage: TaskUsage
        let clock = UsageClock()
        let prefs = Prefs_()
        var model: SettingsModel { controller.settingsModel! }

        init(state: String, codexStored: Bool = true, cached: TaskUsage.ClaudeStatus? = nil, openSettings: Bool = true) {
            _ = TestEnv.support
            fake = FakeStatusLineHook.using(state: state)
            usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, hook: fake.hook, claudeStatus: cached, clock: clock.now)
            prefs.codex = codexStored
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: usage)
            controller = c
            c.runHooks = { _, _ in }
            let prefs = prefs
            var controls = fakeGeneralControls()
            controls.showCodexUsage = { prefs.codex }
            controls.setShowCodexUsage = { prefs.codex = $0 }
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
            c.perform(.settings(.openPage(.general)))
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
        #expect(rig.fake.calls.allSatisfy { $0 == "statusline-status" }, "opening settings only reads")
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
        #expect(rig.fake.calls.filter { $0 != "statusline-status" }.isEmpty)
        #expect(rig.fake.state == "absent")
    }

    // MARK: Readings are cached before the first expand

    @Test func collapsingReadsTheStatusWithoutAnyExpand() async {
        let rig = Rig(state: "installed", openSettings: false)
        #expect(rig.usage.claudeStatus == nil && rig.fake.calls.isEmpty, "nothing has asked yet")
        rig.controller.set(.collapsed)
        #expect(await eventually { rig.usage.claudeStatus == .installed }, "read as the island collapsed")
        #expect(rig.fake.calls.contains("statusline-status"))
    }

    @Test func theLaunchWarmUpReadsTheStatusAndLeavesTheRestAlone() async {
        let rig = Rig(state: "installed", openSettings: false)
        rig.controller.warmUsage()
        #expect(await eventually { rig.usage.claudeStatus == .installed })
        #expect(rig.fake.calls.allSatisfy { $0 == "statusline-status" } && rig.fake.state == "installed")
    }

    @Test func aSecondWarmUpInsideTheThrottleReadsNothingMore() async {
        let rig = Rig(state: "installed", openSettings: false)
        rig.controller.warmUsage()
        #expect(await eventually { rig.usage.claudeStatus == .installed })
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
}
