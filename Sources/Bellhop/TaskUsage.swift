import BellhopSupport
import Foundation
import Observation

@Observable
final class TaskUsage {
    enum ClaudeStatus: Int32 { case installed, absent, custom, unavailable }

    private(set) var readings: [TaskHarness: UsageReading] = [:]
    private(set) var claudeStatus: ClaudeStatus?
    private(set) var changingClaude = false
    private var claudeFailure: Date?
    @ObservationIgnored private var lastClaudeStop: Date?
    @ObservationIgnored private var claudeRevision = 0
    @ObservationIgnored private var lastClaudeStatusAt: Date?
    @ObservationIgnored private var refreshingCodex = false
    @ObservationIgnored private var lastCodexScanAt: Date?
    @ObservationIgnored private let codexRoot: URL
    @ObservationIgnored private let usageDirectory: URL
    @ObservationIgnored private let hook: URL
    @ObservationIgnored private let worker = DispatchQueue(label: "bellhop.usage", qos: .utility)

    init(codexRoot: URL = CodexUsage.sessions, support: URL = Paths.support, hook: URL = Paths.hookBinary,
         claudeStatus: ClaudeStatus? = nil) {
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

    private func refreshClaudeStatus() {
        guard !changingClaude else { return }
        let now = Date()
        guard lastClaudeStatusAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        lastClaudeStatusAt = now
        let revision = claudeRevision
        Run.detached(hook.path, ["statusline-status"]) { [weak self] code, _ in
            guard let self, !self.changingClaude, self.claudeRevision == revision else { return }
            self.claudeStatus = ClaudeStatus(rawValue: code) ?? .unavailable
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

    func toggleClaudeStatusLine() {
        guard !changingClaude, claudeStatus == .absent || claudeStatus == .installed else { return }
        let install = claudeStatus == .absent
        claudeRevision += 1
        changingClaude = true
        Run.detached(hook.path, [install ? "statusline-install" : "statusline-uninstall"]) { [weak self] code, _ in
            guard let self else { return }
            self.changingClaude = false
            self.lastClaudeStatusAt = Date()
            self.claudeStatus = code == 0 ? (install ? .installed : .absent) : ClaudeStatus(rawValue: code) ?? .unavailable
            if code == 0, !install { self.readings[.claude] = nil }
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
