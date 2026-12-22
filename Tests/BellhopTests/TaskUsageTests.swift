import BellhopSupport
import AppKit
import Darwin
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

    @Test func usageStripPairsEachRemainingAmountWithItsReset() throws {
        let now = at(0)
        let short = try #require(LimitWindow(minutes: 300, used: 15, reset: at(300).timeIntervalSince1970))
        let week = try #require(LimitWindow(minutes: 10_080, used: 80, reset: nil))
        let third = try #require(LimitWindow(minutes: nil, used: 0, reset: nil))
        let cases: [([LimitWindow], [String])] = [
            ([week], ["Week 20% left · reset unknown"]),
            ([third, week, short], ["5h 85% left · resets in 5m", "Week 20% left · reset unknown"])
        ]
        for (windows, expected) in cases {
            let reading = UsageReading(windows: windows, seenAt: now)
            let summary = UsageSummary(reading: reading, failure: nil, now: now)
            let labels = UsageStrip.windows(summary, now: now)
            #expect(labels.map(\.full) == expected)
            #expect(labels.map(\.isLow) == (expected.count == 1 ? [true] : [false, true]))
        }
    }

    @Test func usageStripFreshnessIncludesTheAgeAndKeepsPickerWording() throws {
        let window = try #require(LimitWindow(minutes: 300, used: 20, reset: at(7200).timeIntervalSince1970))
        let reading = UsageReading(windows: [window], seenAt: at(0))
        let cases: [(UsageReading?, Date, String, String)] = [
            (nil, at(0), "No usage reading", "No usage reading"),
            (reading, at(120), "Read 2m ago", "Read 2m ago"),
            (reading, at(3660), "Stale · 1h 1m ago", "Stale · 1h 1m ago"),
            (reading, at(7200), "Reset · 2h ago", "Reset · reading 2h ago")
        ]
        for (reading, now, strip, picker) in cases {
            let summary = UsageSummary(reading: reading, failure: nil, now: now)
            #expect(UsageLabel.detail(summary, now: now, compact: true) == strip)
            #expect(UsageLabel.detail(summary, now: now) == picker)
        }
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

    @MainActor @Test func claudeCostGatesAndFormatsAnExactSessionWithoutPersistingIt() throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        var now = at(1)
        let usage = TaskUsage(codexRoot: support, support: support, clock: { now })
        let id = "12345678-1234-1234-1234-123456789abc"
        let row = session(id)
        let envelope = try costEnvelope(id: id, usd: 0.84, at: now)
        #expect(EventServer.acceptsHookEnvelope(envelope))
        usage.receive(envelope)
        #expect(!usage.showClaudeCost && usage.estimatedCostLabel(for: row) == nil)
        #expect(!FileManager.default.fileExists(atPath: support.path))

        usage.setShowClaudeCost(true)
        #expect(usage.showClaudeCost)
        usage.receive(envelope)
        #expect(usage.estimatedCostLabel(for: row) == "Est. $0.84")
        #expect(usage.estimatedCostLabel(for: session(id.uppercased())) == nil)
        var codex = row
        codex.agent = "codex"
        #expect(usage.estimatedCostLabel(for: codex) == nil)
        #expect(usage.readings.isEmpty)
        now = at(3600)
        #expect(usage.estimatedCostLabel(for: row) == "Est. $0.84")

        let directory = support.appendingPathComponent("usage")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files == ["claude-cost-enabled"])
        #expect(try Data(contentsOf: directory.appendingPathComponent("claude-cost-enabled")).isEmpty)
        let restarted = TaskUsage(codexRoot: support, support: support, clock: { now })
        #expect(restarted.showClaudeCost)
        #expect(restarted.estimatedCostLabel(for: row) == nil)
        usage.setShowClaudeCost(false)
        #expect(!usage.showClaudeCost && usage.estimatedCostLabel(for: row) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        usage.setShowClaudeCost(true)
        usage.receive(envelope)
        #expect(usage.estimatedCostLabel(for: row) == nil)
    }

    @MainActor @Test func claudeCostRejectsMalformedAndOvertakenReadings() throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        var now = at(1)
        let usage = TaskUsage(codexRoot: support, support: support, clock: { now })
        usage.setShowClaudeCost(true)
        let id = "12345678-1234-1234-1234-123456789abc"
        let row = session(id)
        now = at(5)
        let base: [String: Any] = ["kind": "usage", "agent": "claude", "session_id": id, "ts": now.timeIntervalSince1970]
        usage.receive(base)
        let invalid: [Any] = [true, -0.25, Double.nan, Double.infinity, "0.84"]
        for value in invalid {
            usage.receive(base.merging(["total_cost_usd": value]) { _, new in new })
        }
        usage.receive(base.merging(["agent": "codex", "total_cost_usd": 0.84]) { _, new in new })
        #expect(usage.estimatedCostLabel(for: row) == nil)

        usage.receive(try costEnvelope(id: id, usd: 0, at: at(4)))
        #expect(usage.estimatedCostLabel(for: row) == "Est. $0.00")
        usage.receive(try costEnvelope(id: id, usd: 0.006, at: now))
        usage.receive(try costEnvelope(id: id, usd: 0.84, at: at(3)))
        #expect(usage.estimatedCostLabel(for: row) == "Est. <$0.01")
        usage.receive(try costEnvelope(id: id, usd: 1e300, at: now))
        #expect(usage.estimatedCostLabel(for: row) == "Est. $1.00E+300")
        var reopened = row
        reopened.apply("SessionStart", [:], at: at(6))
        #expect(usage.estimatedCostLabel(for: reopened) == nil)

        UsageConsent.claudeCost.setEnabled(false, in: support.appendingPathComponent("usage"))
        usage.receive(try costEnvelope(id: id, usd: 0.84, at: now))
        #expect(!usage.showClaudeCost)
        #expect(usage.estimatedCostLabel(for: row) == nil)
    }

    @MainActor @Test func claudeCostRevocationReportsFailureWhileConsentRemains() throws {
        guard geteuid() != 0 else { return }
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = support.appendingPathComponent("usage", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: support)
        }
        let usage = TaskUsage(codexRoot: support, support: support, claudeStatus: .installed)
        try #require(usage.setShowClaudeCost(true))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        #expect(!usage.setShowClaudeCost(false))
        #expect(usage.showClaudeCost && UsageConsent.claudeCost.isEnabled(in: directory))
        usage.setClaudeStatusLine(install: false) { status, succeeded in
            #expect(status == .installed && !succeeded)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(usage.setShowClaudeCost(false))
        #expect(!usage.showClaudeCost && !UsageConsent.claudeCost.isEnabled(in: directory))
    }

    @Test func claudeCostRevocationDistinguishesAbsentAndUntrustedDirectories() throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = support.appendingPathComponent("usage", isDirectory: true)
        let files = FileManager.default
        defer { try? files.removeItem(at: support) }
        #expect(UsageConsent.claudeCost.setEnabled(false, in: directory))
        #expect(!files.fileExists(atPath: directory.path))
        try #require(UsageConsent.claudeCost.setEnabled(true, in: directory))

        try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
        #expect(!UsageConsent.claudeCost.setEnabled(false, in: directory))
        #expect(!UsageConsent.claudeCost.isEnabled(in: directory))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(UsageConsent.claudeCost.isEnabled(in: directory))

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(!UsageConsent.claudeCost.isEnabled(in: directory))
        #expect(UsageConsent.claudeCost.setEnabled(false, in: directory))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(!UsageConsent.claudeCost.isEnabled(in: directory))
    }

    @MainActor @Test func lateCostCannotAppearOnAReplacementRowWithoutASessionStartHook() throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        var now = at(1)
        let usage = TaskUsage(codexRoot: support, support: support, clock: { now })
        usage.setShowClaudeCost(true)
        let id = "12345678-1234-1234-1234-123456789abc"
        now = at(4)
        usage.receive(agentEnvelope("SessionEnd", session: id, ts: 3))
        usage.receive(try costEnvelope(id: id, usd: 0.84, at: at(2)))
        var replacement = AgentSession(id: id, at: at(4))
        replacement.apply("UserPromptSubmit", [:], at: at(4))
        #expect(usage.estimatedCostLabel(for: replacement) == nil)
        usage.receive(try costEnvelope(id: id, usd: 0, at: at(4)))
        #expect(usage.estimatedCostLabel(for: replacement) == "Est. $0.00")
    }

    @MainActor @Test func theSubtotalUsesCurrentConsentAndOnlyTheLatestEstimatePerLiveIdentity() async throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        var now = at(1)
        let usage = TaskUsage(codexRoot: support, support: support, clock: { now })
        let row = session("12345678-1234-1234-1234-123456789abc")
        let closed = session("abcd0000-1234-1234-1234-123456789abc")
        #expect(usage.sessionCostSummary(for: [row]) == nil)
        try #require(usage.setShowClaudeCost(true))
        #expect(usage.sessionCostSummary(for: [row])?.subtotal == nil)
        now = at(6)
        let current = try costEnvelope(id: row.id, usd: 0.04, at: at(4))
        usage.receive(current)
        usage.receive(current)
        usage.receive(try costEnvelope(id: row.id, usd: 4, at: at(3)))
        usage.receive(try costEnvelope(id: row.id, usd: 4, at: at(7)))
        usage.receive(try costEnvelope(id: closed.id, usd: 1, at: now))

        #expect(usage.sessionCostSummary(for: [row, row])?.subtotal?.usd == 0.04)
        #expect(usage.sessionCostSummary(for: [row])?.oldestReading == at(4))
        #expect(usage.sessionCostSummary(for: [])?.subtotal == nil)
        #expect(UsageConsent.claudeCost.setEnabled(false, in: support.appendingPathComponent("usage")))
        try await mainActorWait { !usage.showClaudeCost }
        #expect(usage.sessionCostSummary(for: [row]) == nil)
        #expect(usage.estimatedCost(for: row) == nil)
        try #require(usage.setShowClaudeCost(true))
        usage.receive(current)
        #expect(usage.sessionCostSummary(for: [row])?.subtotal == nil)
    }

    @MainActor @Test func monitorFailurePreservesTheSavedSwitchAndAllowsRevocationWithoutPublishingCosts() throws {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let directory = support.appendingPathComponent("usage", isDirectory: true)
        var now = at(1)
        let usage = TaskUsage(codexRoot: support, support: support, clock: { now }, openConsentWatch: { _ in -1 })
        let row = session("12345678-1234-1234-1234-123456789abc")
        try #require(usage.setShowClaudeCost(true))
        #expect(usage.showClaudeCost && UsageConsent.claudeCost.isEnabled(in: directory))
        let restarted = TaskUsage(codexRoot: support, support: support, clock: { now }, openConsentWatch: { _ in -1 })
        #expect(restarted.showClaudeCost)
        now = at(2)
        for instance in [usage, restarted] {
            instance.receive(try costEnvelope(id: row.id, usd: 1.25, at: now))
            #expect(instance.estimatedCost(for: row) == nil)
            #expect(instance.sessionCostSummary(for: [row]) == nil)
        }
        #expect(restarted.setShowClaudeCost(false))
        #expect(!restarted.showClaudeCost && !UsageConsent.claudeCost.isEnabled(in: directory))
    }

    private func costEnvelope(id: String, usd: Double, at time: Date) throws -> [String: Any] {
        let payload = Data("""
            {"session_id":"\(id)","cost":{"total_cost_usd":\(usd),"total_duration_ms":900},"model":{"id":"example"}}
            """.utf8)
        let reading = try #require(ClaudeCostReading(statusLine: payload, seenAt: time))
        let data = try #require(reading.envelope(refreshQuota: false))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(envelope.keys) == ["kind", "agent", "session_id", "total_cost_usd", "ts", "refresh_quota"])
        return envelope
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

    // MARK: Usage sources

    @Test func usageSourcesTakeTheirNamesFromTheAgentDescriptors() {
        #expect(UsageSource.allCases == [.claude, .codex, .agy])
        #expect(UsageSource.allCases.map(\.name) == ["Claude", "Codex", "Antigravity"])
        for source in UsageSource.allCases { #expect(source.name == source.descriptor.shortName) }
    }

    @Test func onlyClaudeAndCodexMapToTheNewTaskLauncher() {
        #expect(TaskHarness.allCases.map(\.usageSource) == [.claude, .codex])
        #expect(TaskHarness.allCases.map(\.rawValue) == ["claude", "codex"])
    }

    // MARK: Antigravity's line

    private func usage(agy: TaskUsage.ClaudeStatus?, claude: TaskUsage.ClaudeStatus? = .installed,
                       codex: Bool = true, sources: [UsageSource] = UsageSource.allCases, seen: Date = Date()) -> TaskUsage {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: claude, agyStatus: agy,
                              showCodex: codex)
        let window = LimitWindow(minutes: 300, used: 20, reset: nil)!
        for source in sources { usage.record(UsageReading(windows: [window], seenAt: seen), for: source) }
        return usage
    }

    @Test func antigravityShowsOnlyWhileItsStatusLineIsInstalled() {
        for status in [nil, .absent, .custom, .unavailable] as [TaskUsage.ClaudeStatus?] {
            let hidden = usage(agy: status)
            #expect(!hidden.shows(.agy) && !hidden.stripLines(now: Date()).contains(.agy), "\(String(describing: status))")
            #expect(hidden.readings[.agy] != nil, "the cached reading is kept, only not drawn")
        }
        let shown = usage(agy: .installed)
        #expect(shown.shows(.agy) && shown.stripLines(now: Date()) == [.claude, .codex, .agy])
    }

    @Test func anInstalledAntigravityLineWithoutAReadingWaitsInsteadOfDrawingWindows() {
        let now = Date()
        let waiting = usage(agy: .installed, sources: [.claude, .codex])
        #expect(waiting.stripLines(now: now) == [.claude, .codex, .agy])
        #expect(waiting.providerDetail(for: .agy, now: now).summary?.status == .missing)
        let empty = usage(agy: .installed, claude: .absent, codex: false, sources: [])
        empty.record(UsageReading(windows: [], seenAt: Date()), for: .agy)
        #expect(empty.readings[.agy] == nil && empty.stripLines(now: now) == [.agy], "a reading with no windows is no reading")
        #expect(UsageStrip.height(lines: waiting.stripLines(now: now).count) == UsageStrip.height)
        #expect(UsageStrip.height(lines: empty.stripLines(now: now).count) == UsageStrip.height)
    }

    @Test func theWaitingLineGoesAwayTheMomentAReadingIsRecorded() {
        let now = Date()
        let usage = usage(agy: .installed, sources: [])
        #expect(usage.providerDetail(for: .agy, now: now).summary?.status == .missing)
        let window = LimitWindow(minutes: 300, used: 20, reset: nil)!
        usage.record(UsageReading(windows: [window], seenAt: now), for: .agy)
        #expect(usage.stripLines(now: now).contains(.agy))
        #expect(usage.providerDetail(for: .agy, now: now).summary?.status == .fresh)
    }

    @Test func theWaitingLineNeedsAnInstalledStatusLine() {
        for status in [nil, .absent, .custom, .unavailable] as [TaskUsage.ClaudeStatus?] {
            let usage = usage(agy: status, sources: [])
            #expect(usage.providerDetail(for: .agy, now: Date()).summary == nil
                    && !usage.stripLines(now: Date()).contains(.agy),
                    "\(String(describing: status))")
        }
    }

    @Test func allEnabledProvidersWaitWithoutAReading() {
        let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: .installed,
                              agyStatus: .installed, showCodex: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(usage.stripLines(now: now) == [.claude, .codex, .agy])
        for source in UsageSource.allCases {
            let detail = usage.providerDetail(for: source, now: now)
            #expect(detail.summary?.status == .missing)
            #expect(detail.reading == nil && detail.summary?.tightestWindow == nil)
        }
    }

    @Test func aRealReadingNeverReadsAsWaiting() throws {
        let now = Date()
        let fresh = usage(agy: .installed, sources: [.agy], seen: now.addingTimeInterval(-60))
        #expect(fresh.providerDetail(for: .agy, now: now).summary?.status == .fresh)
        let stale = usage(agy: .installed, sources: [.agy], seen: now.addingTimeInterval(-3600))
        #expect(stale.providerDetail(for: .agy, now: now).summary?.status == .stale)
        let window = try #require(LimitWindow(minutes: 300, used: 90, reset: now.addingTimeInterval(60).timeIntervalSince1970))
        let spent = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, agyStatus: .installed)
        spent.record(UsageReading(windows: [window], seenAt: now), for: .agy)
        let after = now.addingTimeInterval(120)
        #expect(spent.providerDetail(for: .agy, now: after).summary?.status == .reset)
    }

    @Test func antigravityGoesStaleAndResetLikeTheOthers() throws {
        let now = Date()
        let old = usage(agy: .installed, claude: .absent, codex: false, sources: [.agy], seen: now.addingTimeInterval(-3600))
        let stale = old.summary(for: .agy, now: now)
        #expect(stale.status == .stale && stale.headroom == nil)
        #expect(old.stripLines(now: now) == [.agy], "a stale reading is still drawn, as Stale")
        let window = try #require(LimitWindow(minutes: 300, used: 90, reset: now.addingTimeInterval(60).timeIntervalSince1970))
        let spent = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, agyStatus: .installed)
        spent.record(UsageReading(windows: [window], seenAt: now), for: .agy)
        #expect(spent.summary(for: .agy, now: now).headroom == 10)
        let after = now.addingTimeInterval(120)
        #expect(spent.summary(for: .agy, now: after).status == .reset && spent.summary(for: .agy, now: after).windows.isEmpty)
    }

    @Test func antigravityHasNoRateLimitFailureLine() {
        let usage = usage(agy: .installed, codex: false, sources: [])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: now)
        #expect(usage.summary(for: .claude, now: now).limitReportedAt == now)
        #expect(usage.summary(for: .agy, now: now).status == .missing && !usage.summary(for: .agy, now: now).reportedLimit)
        #expect(usage.stripLines(now: now) == [.claude, .agy])
    }

    @Test func theStripFitsTwoOrThreeProvidersInTheSameBand() {
        let all = usage(agy: .installed)
        #expect(UsageStrip.height(lines: all.stripLines(now: Date()).count) == UsageStrip.height)
        let two = usage(agy: .absent)
        #expect(two.stripLines(now: Date()) == [.claude, .codex])
        #expect(UsageStrip.height(lines: 2) == UsageStrip.height)
    }

    @Test func theIslandReservesTheSameHeightWhenAThirdProviderAppears() {
        let sessions = (0..<3).map { session("\($0)") }
        let ui = IslandUI()
        let base = Metrics.bodySize(.expanded, ui, sessions, []).height
        for (agy, lines) in [(TaskUsage.ClaudeStatus.absent, 2), (.installed, 3)] {
            ui.taskUsage = usage(agy: agy)
            #expect(Metrics.bodySize(.expanded, ui, sessions, []).height == base + UsageStrip.height(lines: lines))
        }
    }

    @Test func newTaskKeepsItsTwoTilesAndItsHeadroomComparison() {
        let usage = usage(agy: .installed, sources: [.claude, .codex])
        usage.record(UsageReading(windows: [LimitWindow(minutes: 300, used: 0, reset: nil)!], seenAt: Date()), for: .agy)
        usage.record(UsageReading(windows: [LimitWindow(minutes: 300, used: 10, reset: nil)!], seenAt: Date()), for: .claude)
        usage.record(UsageReading(windows: [LimitWindow(minutes: 300, used: 70, reset: nil)!], seenAt: Date()), for: .codex)
        let now = Date()
        #expect(TaskHarness.allCases.count == 2)
        func more(_ own: TaskHarness, _ other: TaskHarness) -> Bool {
            UsageLabel.hasMoreHeadroom(own: usage.summary(for: own, now: now).headroom, other: usage.summary(for: other, now: now).headroom,
                                       ownShown: usage.shows(own), otherShown: usage.shows(other))
        }
        #expect(more(.claude, .codex) && !more(.codex, .claude), "Antigravity's 100% left takes no part")
        usage.showCodex = false
        #expect(!more(.claude, .codex))
    }

    @Test func newTaskKeepsBothWindowsAndAStaleReadingLegibleInEachLiveTile() throws {
        let now = at(0)
        let live = CGFloat(NewTaskModel().liveHarnesses.count)
        #expect(live == 2 && !NewTaskModel().notes.isEmpty, "an unavailable agent is a note under the row, not a tile in it")
        let rowWidth = Metrics.expandedWidth - 2 * NewTaskView.horizontalInset - NewTaskView.tileSpacing * (live - 1)
        let tileContentWidth = rowWidth / live - 2 * NewTaskView.tileInset

        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        func label(minutes: Int, used: Double, resetsInMinutes: Int?) throws -> UsageLabel.Window {
            let resetAt = resetsInMinutes.map { now.addingTimeInterval(Double($0) * 60).timeIntervalSince1970 }
            let window = try #require(LimitWindow(minutes: minutes, used: used, reset: resetAt))
            let summary = UsageSummary(reading: UsageReading(windows: [window], seenAt: now), failure: nil, now: now)
            return try #require(UsageStrip.windows(summary, now: now).first)
        }
        func needed(_ label: UsageLabel.Window) -> CGFloat {
            width(label.remaining) + NewTaskView.usageSpacing + width(label.reset) * NewTaskView.resetMinimumScale
        }

        // Claude and Codex report a five-hour and a weekly window. A five-hour window one minute
        // short of its period prints the longest text it can show.
        for used in [0.0, 39, 79, 80, 99.5] {
            let fiveHour = try label(minutes: 300, used: used, resetsInMinutes: 299)
            #expect(fiveHour.reset == "resets in 4h 59m")
            #expect(needed(fiveHour) <= tileContentWidth, "\(fiveHour.full) needs \(needed(fiveHour)) pt of \(tileContentWidth)")
            let weekToday = try label(minutes: 10_080, used: used, resetsInMinutes: 1440)
            #expect(weekToday.reset == "resets in 1d")
            #expect(needed(weekToday) <= tileContentWidth, "\(weekToday.full) needs \(needed(weekToday)) pt of \(tileContentWidth)")
        }
        let unknown = try label(minutes: 10_080, used: 39, resetsInMinutes: nil)
        #expect(unknown.remaining == "Week 61% left" && unknown.reset == "reset unknown")
        #expect(needed(unknown) <= tileContentWidth)

        // A weekly window that has just rolled over prints the longest reset a week allows.
        for used in [0.0, 39, 79, 80, 99.5, 100] {
            let week = try label(minutes: 10_080, used: used, resetsInMinutes: 10_079)
            #expect(week.reset == "resets in 6d 23h")
            #expect(needed(week) <= tileContentWidth, "\(week.full) needs \(needed(week)) pt of \(tileContentWidth)")
        }

        // The formatter stops counting at 52,560,000 minutes, so this is the longest stale line it can print.
        let staleAge = Double(52_559_999) * 60
        let staleWindow = try #require(LimitWindow(minutes: 300, used: 99.5, reset: nil))
        let stale = UsageReading(windows: [staleWindow], seenAt: now.addingTimeInterval(-staleAge))
        let detail = UsageLabel.detail(UsageSummary(reading: stale, failure: nil, now: now), now: now)
        #expect(detail == "Stale · 36499d 23h ago")
        #expect(width(detail) <= tileContentWidth)
    }

    // MARK: Antigravity's reading file

    private func supportWithAgyReading(_ reading: UsageReading?) throws -> URL {
        let support = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dir = support.appendingPathComponent("usage", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let reading {
            let data = try JSONEncoder().encode(reading)
            #expect(FileManager.default.createFile(atPath: dir.appendingPathComponent("agy.json").path, contents: data,
                                                   attributes: [.posixPermissions: 0o600]))
        }
        return support
    }

    @MainActor private func eventually(_ done: () -> Bool) async -> Bool {
        while !done() {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    @MainActor @Test func theAntigravityPingRereadsItsFile() async throws {
        let window = try #require(LimitWindow(minutes: 300, used: 30, reset: nil))
        let reading = UsageReading(windows: [window], seenAt: Date())
        let support = try supportWithAgyReading(reading)
        defer { try? FileManager.default.removeItem(at: support) }
        let usage = TaskUsage(codexRoot: support, support: support, agyStatus: .installed)
        #expect(usage.readings[.agy] == nil)
        usage.receive(["kind": "usage", "agent": "agy"])
        #expect(await eventually { usage.readings[.agy] != nil })
        #expect(usage.readings[.agy] == reading && usage.readings[.claude] == nil)
        #expect(usage.stripLines(now: Date()) == [.codex, .agy])
    }

    @MainActor @Test func anAntigravityPlanPingAlsoRefreshesChangedQuotaWithoutStoringDetails() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldWindow = try #require(LimitWindow(minutes: 300, used: 30, reset: nil))
        let newWindow = try #require(LimitWindow(minutes: 300, used: 45, reset: nil))
        let newer = UsageReading(windows: [newWindow], seenAt: now)
        let support = try supportWithAgyReading(newer)
        defer { try? FileManager.default.removeItem(at: support) }
        let directory = support.appendingPathComponent("usage")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let usage = TaskUsage(codexRoot: support, support: support, agyStatus: .installed, clock: { now })
        try #require(usage.setShowProviderDetails(true))
        usage.record(UsageReading(windows: [oldWindow], seenAt: now.addingTimeInterval(-10)), for: UsageSource.agy)
        let payload = Data(#"{"product":"antigravity","plan_tier":"Pro","email":"fixture@example.test"}"#.utf8)
        let plan = try #require(AgyPlanReading(statusLine: payload, seenAt: now))
        let data = try #require(plan.envelope(refreshQuota: true))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["refresh_quota"] as? Bool == true)
        usage.receive(envelope)

        #expect(await eventually { usage.readings[.agy] == newer })
        #expect(usage.accountDetails(for: .agy, now: now)?.plan == "Google AI Pro")
        let cached = try Data(contentsOf: directory.appendingPathComponent("agy.json"))
        let json = try #require(JSONSerialization.jsonObject(with: cached) as? [String: Any])
        #expect(Set(json.keys) == ["windows", "seenAt"])
        #expect(try JSONDecoder().decode(UsageReading.self, from: cached) == newer)
    }

    @MainActor @Test func theDisabledMarkerDropsAntigravitysReadingOnTheNextPing() async throws {
        let window = try #require(LimitWindow(minutes: 300, used: 30, reset: nil))
        let support = try supportWithAgyReading(UsageReading(windows: [window], seenAt: Date()))
        defer { try? FileManager.default.removeItem(at: support) }
        let usage = TaskUsage(codexRoot: support, support: support, agyStatus: .installed)
        usage.receive(["kind": "usage", "agent": "agy"])
        #expect(await eventually { usage.readings[.agy] != nil })
        try Data().write(to: UsageReading.agyDisabled(in: support.appendingPathComponent("usage")))
        usage.receive(["kind": "usage", "agent": "agy"])
        #expect(await eventually { usage.readings[.agy] == nil })
    }

    @MainActor @Test func aFullRefreshReadsAntigravitysFileToo() async throws {
        let window = try #require(LimitWindow(minutes: 10_080, used: 12, reset: nil))
        let support = try supportWithAgyReading(UsageReading(windows: [window], seenAt: Date()))
        defer { try? FileManager.default.removeItem(at: support) }
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("no-hook"))
        usage.refresh()
        #expect(await eventually { usage.readings[.agy] != nil })
    }
}
