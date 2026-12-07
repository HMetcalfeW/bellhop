import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct TaskUsageTests {
    init() { _ = TestEnv.support }

    @Test func viewsDistinguishMissingFreshStaleAndExpiredWindows() throws {
        let now = at(0)
        let reset = at(3600)
        let window = try #require(LimitWindow(minutes: 10_080, used: 82, reset: reset.timeIntervalSince1970))
        let reading = UsageReading(windows: [window], seenAt: now)
        let missing = UsageSummary(reading: nil, failure: nil, now: now)
        let fresh = UsageSummary(reading: reading, failure: nil, now: now)
        let stale = UsageSummary(reading: reading, failure: nil, now: at(901))
        let expired = UsageSummary(reading: reading, failure: nil, now: reset)
        #expect(missing.status == .missing && missing.headroom == nil)
        #expect(fresh.status == .fresh && fresh.headroom == 18)
        #expect(UsageSummary(reading: reading, failure: nil, now: at(-30)).status == .fresh)
        #expect(stale.status == .stale && stale.headroom == nil && stale.windows == [window])
        #expect(expired.status == .reset && expired.headroom == nil && expired.windows.isEmpty)
    }

    @Test func usageWindowProvidesSeparateLinesAndAFullLabel() throws {
        let now = at(0)
        let weekly = try #require(LimitWindow(minutes: 10_080, used: 82, reset: at(8700).timeIntervalSince1970))
        let unknown = try #require(LimitWindow(minutes: 300, used: 99.5, reset: nil))
        let knownLabel = UsageLabel.window(weekly, now: now)
        #expect(knownLabel.remaining == "Week 18% left")
        #expect(knownLabel.reset == "resets in 2h 25m")
        #expect(knownLabel.full == "Week 18% left · resets in 2h 25m")
        let unknownLabel = UsageLabel.window(unknown, now: now)
        #expect(unknownLabel.remaining == "5h <1% left")
        #expect(unknownLabel.reset == "reset unknown")
        #expect(unknownLabel.full == "5h <1% left · reset unknown")
    }

    @Test func claudeRateLimitFailureExpiresAndClearsAfterSuccess() {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support)
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: at(1))
        #expect(usage.summary(for: .claude, now: at(2)).reportedLimit)
        #expect(usage.summary(for: .claude, now: at(2)).headroom == 0)
        #expect(usage.summary(for: .claude, now: at(1000)).headroom == nil)
        #expect(usage.summary(for: .claude, now: at(18_002)).status == .missing)
        usage.receiveClaude(name: "Stop", error: nil, at: at(5))
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: at(4))
        #expect(usage.summary(for: .claude, now: at(6)).status == .missing)
    }

    @Test func usageStoreKeepsNewestReadingEvenWhenHooksCompleteOutOfOrder() throws {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support)
        let first = try #require(LimitWindow(minutes: 10_080, used: 25, reset: nil))
        let latest = try #require(LimitWindow(minutes: 10_080, used: 63, reset: nil))
        usage.record(UsageReading(windows: [latest], seenAt: at(8)), for: .codex)
        usage.record(UsageReading(windows: [first], seenAt: at(2)), for: .codex)
        #expect(usage.summary(for: .codex, now: at(10)).headroom == 37)
        #expect(usage.summary(for: .claude, now: at(10)).headroom == nil)
    }

    @Test func optOutHidesEvenACacheLeftByAnInFlightStatusLine() throws {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let window = try #require(LimitWindow(minutes: 300, used: 9, reset: nil))
        let reading = UsageReading(windows: [window], seenAt: at(0))
        let cache = dir.appendingPathComponent("claude.json")
        let data = try JSONEncoder().encode(reading)
        #expect(fm.createFile(atPath: cache.path, contents: data, attributes: [.posixPermissions: 0o600]))
        #expect(UsageReading.readClaude(in: dir) == reading)
        let marker = UsageReading.claudeDisabled(in: dir)
        try Data().write(to: marker)
        #expect(UsageReading.readClaude(in: dir) == nil)
        try fm.removeItem(at: marker)
        #expect(UsageReading.readClaude(in: dir) == reading)
    }

    @Test func rolloutReadsLatestCompleteAccountSampleAndRestrictsPaths() throws {
        let dir = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = dir.appendingPathComponent("sessions")
        let day = root.appendingPathComponent("2026/12/06")
        let file = day.appendingPathComponent("rollout-fixture.jsonl")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = """
        {"timestamp":"2026-12-06T10:00:00.250Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":23.5,"window_minutes":10080,"resets_at":1797099634},"secondary":{"used_percent":9,"window_minutes":300}}}}
        {"timestamp":"2026-12-06T10:00:01Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"a-model","primary":{"used_percent":91,"window_minutes":300}}}}
        {"timestamp":"2026-12-06T10:00:02Z","type":"event_msg","payload":
        """
        try (String(repeating: "x", count: CodexUsage.tailLimit + 100) + "\n" + fixture).write(to: file, atomically: true, encoding: .utf8)
        let reading = try #require(CodexUsage.read(path: file.path, in: root))
        #expect(reading.windows.map(\.minutes) == [300, 10_080])
        #expect(reading.windows.map(\.used) == [9, 23.5])
        #expect(CodexUsage.latest(in: root) == reading)
        let outside = dir.appendingPathComponent("outside.jsonl")
        try fixture.write(to: outside, atomically: true, encoding: .utf8)
        let link = day.appendingPathComponent("rollout-link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(CodexUsage.read(path: outside.path, in: root) == nil)
        #expect(CodexUsage.read(path: link.path, in: root) == nil)
    }
}
