import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct IdleUsageScheduleTests {
    private final class Request {
        let source: UsageSource
        let includingDetails: Bool
        let reply: (IdleUsageReply?) -> Void
        var cancelled = false

        init(source: UsageSource, includingDetails: Bool, reply: @escaping (IdleUsageReply?) -> Void) {
            self.source = source
            self.includingDetails = includingDetails
            self.reply = reply
        }

        func complete(_ quota: UsageReading?, details: CodexAccountDetails? = nil) {
            reply(quota.map { IdleUsageReply(quota: $0, codexDetails: details) })
        }
    }

    private final class Reader {
        var requests: [Request] = []
        var local: [UsageSource: UsageReading] = [:]
        var consent: [UsageSource: TaskUsage.ClaudeStatus] = [:]
        var checkedConsent: [UsageSource] = []
        var now = at(3600)
        let directory = TestEnv.support.appendingPathComponent("idle-\(UUID().uuidString)")

        func makeUsage(optedIn: Bool = true, codex: Bool = true, claude: TaskUsage.ClaudeStatus? = nil,
                       agy: TaskUsage.ClaudeStatus? = nil) -> TaskUsage {
            let io = IdleUsageIO(query: { [weak self] source, _, includingDetails, completion in
                let request = Request(source: source, includingDetails: includingDetails, reply: completion)
                self?.requests.append(request)
                return { request.cancelled = true }
            }, local: { [weak self] source, completion in
                completion(self?.local[source])
            }, status: { [weak self] source, completion in
                self?.checkedConsent.append(source)
                completion(self?.consent[source] ?? .installed)
            })
            return TaskUsage(codexRoot: directory, support: directory, hook: directory.appendingPathComponent("unused-hook"),
                             claudeStatus: claude, agyStatus: agy, showCodex: codex, clock: { self.now },
                             refreshUsageWhileIdle: optedIn, idleIO: io)
        }

        var sources: [UsageSource] { requests.map(\.source) }

        func reading(used: Double = 45, age: TimeInterval = 0, resetIn: TimeInterval = 3600) throws -> UsageReading {
            let window = try #require(LimitWindow(minutes: 300, used: used, reset: now.addingTimeInterval(resetIn).timeIntervalSince1970))
            return UsageReading(windows: [window], seenAt: now.addingTimeInterval(-age))
        }
    }

    @Test func optInStartsOnlyEnabledSourcesAndOptOutRejectsLateResults() throws {
        let reader = Reader()
        let usage = reader.makeUsage(optedIn: false, claude: .installed, agy: .custom)
        usage.checkIdleUsage()
        #expect(reader.sources.isEmpty)

        usage.refreshUsageWhileIdle = true
        usage.checkIdleUsage()
        #expect(reader.sources == [.claude, .codex])
        #expect(reader.checkedConsent == [.claude])

        usage.refreshUsageWhileIdle = false
        let reply = try reader.reading()
        for request in reader.requests {
            #expect(request.cancelled)
            request.complete(reply)
        }
        #expect(usage.readings.isEmpty)
    }

    @Test func passiveDataWinsAndRefreshStartsBeforeTheStaleBoundary() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        let local = try reader.reading()
        reader.local[.codex] = local
        usage.checkIdleUsage()
        #expect(usage.readings[.codex] == local)
        #expect(reader.sources.isEmpty)

        reader.now += 10 * 60 + 59
        usage.checkIdleUsage()
        #expect(reader.sources.isEmpty)

        reader.now += 1
        usage.checkIdleUsage()
        usage.checkIdleUsage()
        #expect(reader.sources == [.codex])
        #expect(usage.summary(for: .codex, now: reader.now).status == .fresh)

        let newerLocal = try reader.reading(used: 72)
        reader.local[.codex] = newerLocal
        let request = try #require(reader.requests.first)
        reader.now += 1
        request.complete(try reader.reading())
        #expect(usage.readings[.codex] == newerLocal)
    }

    @Test func expirationOfOneWindowTriggersRefreshAndSuccessUsesTheReply() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        let expires = try #require(LimitWindow(minutes: 300, used: 92, reset: reader.now.timeIntervalSince1970))
        let week = try #require(LimitWindow(minutes: 10_080, used: 47, reset: nil))
        usage.record(UsageReading(windows: [expires, week], seenAt: reader.now), for: UsageSource.codex)
        usage.checkIdleUsage()
        #expect(reader.sources == [.codex])

        let reply = try reader.reading(used: 3)
        let request = try #require(reader.requests.first)
        request.complete(reply)
        usage.checkIdleUsage()
        #expect(usage.readings[.codex] == reply)
        #expect(reader.sources == [.codex])
    }

    @Test func missingAndFailedReadingsBackOffWithoutChangingFreshness() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        let stale = try reader.reading(age: 17 * 60)
        usage.record(stale, for: UsageSource.codex)
        usage.checkIdleUsage()
        let first = try #require(reader.requests.first)
        first.complete(nil)
        reader.now += 119
        usage.checkIdleUsage()
        #expect(reader.sources == [.codex])
        #expect(usage.readings[.codex] == stale)

        reader.now += 1
        usage.checkIdleUsage()
        #expect(reader.sources.count == 2)
        let second = try #require(reader.requests.last)
        second.complete(try reader.reading(resetIn: -1))
        reader.now += 299
        usage.checkIdleUsage()
        #expect(reader.sources.count == 2)
        #expect(usage.summary(for: .codex, now: reader.now).status == .stale)

        reader.now += 1
        usage.checkIdleUsage()
        #expect(reader.sources.count == 3)
    }

    @Test func disablingCodexKeepsItsSlotUntilCancellationCompletes() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        usage.checkIdleUsage()
        let request = try #require(reader.requests.first)
        usage.showCodex = false
        #expect(request.cancelled)
        usage.showCodex = true
        #expect(reader.sources == [.codex])
        request.complete(try reader.reading())
        #expect(usage.readings[.codex] == nil)
        usage.checkIdleUsage()
        #expect(reader.sources == [.codex, .codex])
    }

    @Test func failedQueryStillPicksUpNewLocalReading() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        usage.checkIdleUsage()
        let request = try #require(reader.requests.first)
        let local = try reader.reading()
        reader.local[.codex] = local
        request.complete(nil)
        #expect(usage.readings[.codex] == local)
    }

    @Test func sleepCancelsAndWakeChecksFreshnessAgain() throws {
        let reader = Reader()
        let usage = reader.makeUsage()
        usage.checkIdleUsage()
        let request = try #require(reader.requests.first)
        usage.setIdleUsageSleeping(true)
        #expect(request.cancelled)
        request.complete(try reader.reading())
        reader.now += 60 * 60
        usage.checkIdleUsage()
        #expect(reader.sources == [.codex])
        #expect(usage.readings.isEmpty)
        usage.setIdleUsageSleeping(false)
        #expect(reader.sources == [.codex, .codex])
    }

    @Test func installedStatusIsCheckedAgainAtDispatchAndCompletion() throws {
        let reader = Reader()
        let usage = reader.makeUsage(codex: false, claude: .installed, agy: .installed)
        reader.consent[.claude] = .custom
        usage.checkIdleUsage()
        #expect(reader.sources == [.agy])
        #expect(usage.claudeStatus == .custom)

        reader.consent[.agy] = .absent
        let request = try #require(reader.requests.first)
        request.complete(try reader.reading())
        #expect(reader.checkedConsent == [.claude, .agy, .agy])
        #expect(!usage.shows(UsageSource.agy))
        #expect(usage.readings.isEmpty)
    }

    @Test func disabledMarkerWinsOverAnInstalledStatus() throws {
        let reader = Reader()
        let directory = reader.directory.appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: reader.directory) }
        try Data().write(to: UsageReading.agyDisabled(in: directory))

        let usage = reader.makeUsage(codex: false, agy: .installed)
        usage.checkIdleUsage()
        #expect(reader.checkedConsent.isEmpty)
        #expect(reader.sources.isEmpty)
    }

    @Test func unavailableConsentFailsClosedAndRetriesLater() {
        let reader = Reader()
        let usage = reader.makeUsage(codex: false, agy: .installed)
        reader.consent[.agy] = .unavailable
        usage.checkIdleUsage()
        usage.checkIdleUsage()
        #expect(reader.checkedConsent == [.agy])
        #expect(reader.sources.isEmpty)

        reader.now += 120
        reader.consent[.agy] = .installed
        usage.checkIdleUsage()
        #expect(reader.checkedConsent == [.agy, .agy])
        #expect(reader.sources == [.agy])
    }

    @Test func claudeFailureDuringRefreshRetainsItsPrecedence() throws {
        let reader = Reader()
        let usage = reader.makeUsage(codex: false, claude: .installed)
        usage.checkIdleUsage()
        reader.now += 1
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: reader.now)
        reader.now += 1
        let request = try #require(reader.requests.first)
        request.complete(try reader.reading())
        #expect(usage.readings[.claude] == nil)
        #expect(usage.summary(for: .claude, now: reader.now).reportedLimit)
    }

    @Test func enabledAntigravityChecksAgainWhenItsIdleReadingAges() throws {
        let reader = Reader()
        let usage = reader.makeUsage(codex: false, agy: .installed)
        usage.checkIdleUsage()
        let first = try #require(reader.requests.first)
        #expect(first.source == .agy && !first.includingDetails)
        first.complete(try reader.reading())
        reader.now += 11 * 60 - 1
        usage.checkIdleUsage()
        #expect(reader.sources == [.agy])
        reader.now += 1
        usage.checkIdleUsage()
        #expect(reader.sources == [.agy, .agy])
        let expected = try reader.reading(used: 62)
        reader.requests.last?.complete(expected)
        #expect(usage.readings[.agy] == expected)
        #expect(reader.checkedConsent == [.agy, .agy, .agy, .agy])
    }

    @Test func codexAccountDetailsRequireSeparateConsentAndDropOnRevokeEvenAfterReenabling() throws {
        let reader = Reader()
        defer { try? FileManager.default.removeItem(at: reader.directory) }
        let usage = reader.makeUsage(optedIn: false)
        let details = try #require(CodexAccountDetails(snapshot: ["planType": "plus",
            "credits": ["hasCredits": true, "unlimited": false, "balance": "0"]]))
        #expect(!usage.showProviderDetails)
        #expect(usage.setShowProviderDetails(true))
        #expect(reader.requests.isEmpty, "the detail switch does not enable idle refresh")
        usage.refreshUsageWhileIdle = true
        let late = try #require(reader.requests.last)
        #expect(late.includingDetails)
        #expect(usage.setShowProviderDetails(false))
        reader.now += 1
        #expect(usage.setShowProviderDetails(true))
        late.complete(try reader.reading(), details: details)
        #expect(usage.accountDetails(for: .codex, now: reader.now) == nil)
        #expect(usage.readings[.codex] != nil, "revocation leaves the authorized quota result usable")

        reader.now += 11 * 60
        usage.checkIdleUsage()
        let fresh = try #require(reader.requests.last)
        #expect(fresh !== late && fresh.includingDetails)
        fresh.complete(try reader.reading(), details: details)
        #expect(usage.accountDetails(for: .codex, now: reader.now)?.plan == "Plus")
        #expect(usage.accountDetails(for: .codex, now: reader.now)?.creditBalance == "0")
        #expect(usage.accountDetails(for: .codex, now: reader.now.addingTimeInterval(901)) == nil)
        #expect(usage.setShowProviderDetails(false))
        #expect(usage.accountDetails(for: .codex, now: reader.now) == nil)
    }

    @Test func aNewCodexReplyReplacesDetailsAndProviderSwitchDropsOutstandingReplies() throws {
        let reader = Reader()
        defer { try? FileManager.default.removeItem(at: reader.directory) }
        let usage = reader.makeUsage()
        let details = try #require(CodexAccountDetails(snapshot: ["credits": ["hasCredits": true, "unlimited": true]]))
        #expect(usage.setShowProviderDetails(true))
        usage.checkIdleUsage()
        reader.requests.last?.complete(try reader.reading(), details: details)
        #expect(usage.accountDetails(for: .codex, now: reader.now)?.creditBalance == "Unlimited")

        reader.now += 11 * 60
        usage.checkIdleUsage()
        reader.requests.last?.complete(try reader.reading())
        #expect(usage.accountDetails(for: .codex, now: reader.now) == nil, "a missing balance clears the previous value")

        reader.now += 11 * 60
        usage.checkIdleUsage()
        let outstanding = try #require(reader.requests.last)
        usage.showCodex = false
        usage.showCodex = true
        outstanding.complete(try reader.reading(), details: details)
        #expect(outstanding.cancelled)
        #expect(usage.accountDetails(for: .codex, now: reader.now) == nil)
    }
}
