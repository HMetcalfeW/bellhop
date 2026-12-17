import BellhopSupport
import Foundation
import Observation

@Observable
final class TaskUsage {
    enum ClaudeStatus: Int32 { case installed, absent, custom, unavailable }

    private(set) var readings: [TaskHarness: UsageReading] = [:]
    private(set) var claudeStatus: ClaudeStatus?
    private(set) var changingClaude = false
    /// Whether the island shows Codex's line. A display preference; Settings → General owns it.
    var showCodex: Bool
    private var claudeFailure: Date?
    @ObservationIgnored private var lastClaudeStop: Date?
    @ObservationIgnored private var claudeRevision = 0
    @ObservationIgnored private var lastClaudeStatusAt: Date?
    /// Called with every status the hook reports from a read (not from an install or removal, which
    /// answer their own caller), so Settings stays in step with what the island sees.
    @ObservationIgnored var onClaudeStatus: ((ClaudeStatus) -> Void)?
    @ObservationIgnored private var refreshingCodex = false
    @ObservationIgnored private var lastCodexScanAt: Date?
    @ObservationIgnored private let codexRoot: URL
    @ObservationIgnored private let usageDirectory: URL
    @ObservationIgnored private let hook: URL
    /// Injected so a test decides when the status-read throttle's window has passed.
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let worker = DispatchQueue(label: "bellhop.usage", qos: .utility)

    init(codexRoot: URL = CodexUsage.sessions, support: URL = Paths.support, hook: URL = Paths.hookBinary,
         claudeStatus: ClaudeStatus? = nil, showCodex: Bool = true, clock: @escaping () -> Date = Date.init) {
        self.showCodex = showCodex
        self.clock = clock
        self.codexRoot = codexRoot
        usageDirectory = support.appendingPathComponent("usage", isDirectory: true)
        self.hook = hook
        self.claudeStatus = claudeStatus
    }

    func refresh() {
        refreshClaudeReading()
        refreshClaudeStatus()
        guard !refreshingCodex else { return }
        let now = Date()
        let wait: TimeInterval = readings[.codex].map { now.timeIntervalSince($0.seenAt) < 15 * 60 } == true ? 180 : 60
        guard lastCodexScanAt.map({ now.timeIntervalSince($0) >= wait }) ?? true else { return }
        lastCodexScanAt = now
        refreshingCodex = true
        let root = codexRoot
        worker.async {
            let reading = CodexUsage.latest(in: root)
            DispatchQueue.main.async { [weak self] in
                self?.refreshingCodex = false
                self?.record(reading, for: .codex)
            }
        }
    }

    /// Asks the installer what the status line holds. Throttled to once a minute unless `force`d;
    /// the answer is also handed to `completion`, which settings use to draw the switch.
    func refreshClaudeStatus(force: Bool = false, completion: ((ClaudeStatus) -> Void)? = nil) {
        guard !changingClaude else { return }
        let now = clock()
        guard force || (lastClaudeStatusAt.map { now.timeIntervalSince($0) >= 60 } ?? true) else { return }
        lastClaudeStatusAt = now
        let revision = claudeRevision
        // Inherits the app's environment on purpose: the hook finds ~/.claude and Bellhop's support
        // folder through HOME and BELLHOP_HOME, and reads nothing else from it.
        Run.detached(hook.path, ["statusline-status"]) { [weak self] code, _ in
            guard let self, !self.changingClaude, self.claudeRevision == revision else { return }
            let status = ClaudeStatus(rawValue: code) ?? .unavailable
            self.claudeStatus = status
            self.onClaudeStatus?(status)
            completion?(status)
        }
    }

    private func refreshClaudeReading() {
        guard !changingClaude else { return }
        let revision = claudeRevision
        let directory = usageDirectory
        worker.async {
            let reading = UsageReading.readClaude(in: directory)
            let disabled = FileManager.default.fileExists(atPath: UsageReading.claudeDisabled(in: directory).path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.claudeRevision == revision else { return }
                if disabled { self.readings[.claude] = nil }
                else { self.record(reading, for: .claude) }
            }
        }
    }

    /// Installs or removes Bellhop's Claude status line, then reads what the settings file really
    /// holds: `completion` gets that state and whether the command did what was asked. A user's own
    /// status line is never replaced (the installer reports `.custom`), so there is nothing to restore.
    func setClaudeStatusLine(install: Bool, completion: @escaping (_ status: ClaudeStatus, _ succeeded: Bool) -> Void) {
        guard !changingClaude else { return }
        claudeRevision += 1
        changingClaude = true
        // Inherits the app's environment on purpose: the hook finds ~/.claude and Bellhop's support
        // folder through HOME and BELLHOP_HOME, and reads nothing else from it.
        Run.detached(hook.path, [install ? "statusline-install" : "statusline-uninstall"]) { [weak self] code, _ in
            guard let self else { return }
            // Same environment as above, for the same reason.
            Run.detached(self.hook.path, ["statusline-status"]) { [weak self] statusCode, _ in
                guard let self else { return }
                let status = ClaudeStatus(rawValue: statusCode) ?? .unavailable
                self.changingClaude = false
                self.lastClaudeStatusAt = self.clock()
                self.claudeStatus = status
                let succeeded = code == 0 && (status == .installed) == install
                if succeeded, !install { self.readings[.claude] = nil }
                completion(status, succeeded)
            }
        }
    }

    func receive(_ envelope: [String: Any]) {
        let agent = envelope["agent"] as? String
        if envelope["kind"] as? String == "usage", agent == "claude" {
            refreshClaudeReading()
            return
        }
        guard let event = envelope["event"] as? [String: Any], let name = event["hook_event_name"] as? String else { return }
        let date = (envelope["ts"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date()
        if agent == "claude" {
            receiveClaude(name: name, error: event["error"] as? String, at: date)
        } else if agent == "codex", name == "Stop", let path = event["transcript_path"] as? String {
            let root = codexRoot
            worker.asyncAfter(deadline: .now() + .milliseconds(600)) {
                let reading = CodexUsage.read(path: path, in: root)
                DispatchQueue.main.async { [weak self] in self?.record(reading, for: .codex) }
            }
        }
    }

    func receiveClaude(name: String, error: String?, at date: Date) {
        guard date >= (lastClaudeStop ?? .distantPast) else { return }
        if name == "Stop" {
            lastClaudeStop = date
            claudeFailure = nil
        } else if name == "StopFailure", error == "rate_limit" {
            lastClaudeStop = date
            claudeFailure = date
        }
    }

    func record(_ reading: UsageReading?, for harness: TaskHarness) {
        guard let reading, !reading.windows.isEmpty, reading.seenAt >= (readings[harness]?.seenAt ?? .distantPast) else { return }
        readings[harness] = reading
    }

    /// Whether the island shows this agent's usage at all. Claude's is on while its status line is
    /// installed; Codex's is the preference.
    func shows(_ harness: TaskHarness) -> Bool {
        harness == .claude ? claudeStatus == .installed : showCodex
    }

    /// The agents whose lines the island's strip draws: switched on, and with something to say.
    func stripLines(now: Date) -> [TaskHarness] {
        TaskHarness.allCases.filter { shows($0) && summary(for: $0, now: now).status != .missing }
    }

    func summary(for harness: TaskHarness, now: Date) -> UsageSummary {
        UsageSummary(reading: readings[harness], failure: harness == .claude ? claudeFailure : nil, now: now)
    }
}

struct UsageSummary {
    enum Status: Equatable { case missing, reset, fresh, stale }

    let status: Status
    let seenAt: Date?
    let windows: [LimitWindow]
    let reportedLimit: Bool

    init(reading: UsageReading?, failure: Date?, now: Date) {
        // A hook can land between the island clock's 30-second ticks.
        let liveFailure = failure.flatMap { (-60...5 * 60 * 60).contains(now.timeIntervalSince($0)) ? $0 : nil }
        let newerFailure = liveFailure.flatMap { $0 >= (reading?.seenAt ?? .distantPast) ? $0 : nil }
        seenAt = newerFailure ?? reading?.seenAt
        windows = (reading?.windows ?? []).filter { $0.resetsAt.map { $0 > now } ?? true }
        reportedLimit = newerFailure != nil
        if let seenAt {
            if windows.isEmpty && !reportedLimit { status = .reset }
            else { status = (-60...15 * 60).contains(now.timeIntervalSince(seenAt)) ? .fresh : .stale }
        } else {
            status = .missing
        }
    }

    var headroom: Double? {
        guard status == .fresh else { return nil }
        if reportedLimit { return 0 }
        return windows.map(\.used).max().map { max(0, 100 - $0) }
    }
}
