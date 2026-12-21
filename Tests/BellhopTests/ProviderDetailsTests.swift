import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct ProviderDetailsTests {
    private let now = Date(timeIntervalSince1970: 1_893_456_000)

    @Test(arguments: ["12.75", "0", "00.00"])
    func codexKeepsOnlyTheReportedNumberOfCredits(_ reported: String) throws {
        let balance = ["hasCredits": reported == "12.75", "unlimited": false, "balance": reported] as [String: Any]
        let details = try #require(CodexAccountDetails(snapshot: ["planType": "plus", "credits": balance]))
        #expect(details.plan == "Plus")
        #expect(details.creditBalance == (reported == "12.75" ? "12.75" : "0"))
    }

    @Test(arguments: ["", "NaN", "1e5", "-4", "$5", "5 credits", "١٢", "123456789012345678901"])
    func malformedCreditAmountsDoNotLeakIntoTheProjection(_ value: String) {
        let details = CodexAccountDetails(snapshot: ["credits": ["hasCredits": true, "unlimited": false, "balance": value]])
        #expect(details == nil)
    }

    @Test func codexDoesNotUseResetCreditsOrFabricateMissingBalances() {
        let noBalance = ["hasCredits": false, "unlimited": false, "balance": NSNull()] as [String: Any]
        #expect(CodexAccountDetails(snapshot: ["credits": noBalance, "rateLimitResetCredits": ["availableCount": 2]]) == nil)
        #expect(CodexAccountDetails(snapshot: ["credits": ["hasCredits": 1, "unlimited": false, "balance": "10"]]) == nil)
        #expect(CodexAccountDetails(snapshot: ["planType": "fixture@example.test"]) == nil)
        #expect(CodexAccountDetails(snapshot: ["credits": ["hasCredits": true, "unlimited": true, "balance": "10"]]) == nil)
        let unlimited = CodexAccountDetails(snapshot: ["credits": ["hasCredits": true, "unlimited": true, "balance": NSNull()]])
        #expect(unlimited?.creditBalance == "Unlimited")
    }

    @Test func codexOmitsConflictingFieldsInDuplicateGenericBuckets() {
        let credits = ["hasCredits": true, "unlimited": false, "balance": "5"] as [String: Any]
        let primary = ["planType": "plus", "credits": credits] as [String: Any]
        let duplicate = ["planType": "business", "credits": credits] as [String: Any]
        let details = CodexAccountDetails(snapshot: primary, duplicate: duplicate)
        #expect(details?.plan == nil && details?.creditBalance == "5")
        var differentCredits = credits
        differentCredits["balance"] = "4"
        #expect(CodexAccountDetails(snapshot: primary, duplicate: ["planType": "business", "credits": differentCredits]) == nil)
    }

    @Test func antigravityProjectionContainsOnlyPlanAndTimeAndSignalsAnOmittedPlan() throws {
        let data = Data(#"{"product":"antigravity","plan_tier":"Pro","email":"fixture@example.test","quota":{"credits":{"remaining_amount":8}}}"#.utf8)
        let reading = try #require(AgyPlanReading(statusLine: data, seenAt: now))
        let encoded = try #require(reading.envelope(refreshQuota: false))
        let envelope = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(envelope.keys) == ["kind", "agent", "plan", "ts", "refresh_quota"])
        #expect(AgyPlanReading(usage: envelope)?.plan == "Google AI Pro")
        #expect(envelope["refresh_quota"] as? Bool == false)
        for payload in [#"{"product":"antigravity"}"#, #"{"product":"antigravity","plan_tier":"fixture@example.test"}"#] {
            let empty = try #require(AgyPlanReading(statusLine: Data(payload.utf8), seenAt: now))
            #expect(empty.plan == nil)
        }
        #expect(AgyPlanReading(statusLine: Data(#"{"product":"other","plan_tier":"Pro"}"#.utf8), seenAt: now) == nil)
    }

    @Test func antigravityPlanNeedsAProviderSwitchFreshObservationAndCurrentOptIn() throws {
        let support = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        var clock = now
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("unused"),
                              agyStatus: .installed, clock: { clock })
        let original = agyPlan("Google AI Pro", at: clock)
        usage.receive(original)
        #expect(!usage.showProviderDetails && usage.accountDetails(for: .agy, now: clock) == nil)

        clock += 1
        try #require(usage.setShowProviderDetails(true))
        usage.receive(original)
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "written before opt-in")
        usage.receive(agyPlan("Google AI Pro", at: clock))
        #expect(usage.accountDetails(for: .agy, now: clock)?.plan == "Google AI Pro")
        #expect(usage.accountDetails(for: .agy, now: clock)?.creditBalance == nil)
        #expect(usage.accountDetails(for: .agy, now: clock.addingTimeInterval(901)) == nil)
        #expect(usage.accountDetails(for: .claude, now: clock) == nil)
        #expect(usage.readings.isEmpty)

        let directory = support.appendingPathComponent("usage")
        let marker = UsageConsent.providerDetails.marker(in: directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [marker.lastPathComponent])
        #expect(try Data(contentsOf: marker).isEmpty)
        let disabled = UsageReading.agyDisabled(in: directory)
        try Data().write(to: disabled)
        #expect(usage.accountDetails(for: .agy, now: clock) == nil)
        let late = agyPlan("Google AI Pro", at: clock)
        try FileManager.default.removeItem(at: disabled)
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "the old plan does not return after reinstall")
        usage.receive(late)
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "a ping from before reinstall cannot restore the plan")
        clock += 1
        usage.receive(agyPlan("Google AI Ultra", at: clock))
        #expect(usage.accountDetails(for: .agy, now: clock)?.plan == "Google AI Ultra", "old conflict history was cleared")

        try #require(UsageConsent.providerDetails.setEnabled(false, in: directory))
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "works before the file watch delivers its event")
        usage.receive(agyPlan("Google AI Pro", at: clock))
        #expect(!usage.showProviderDetails)
        clock += 1
        try #require(usage.setShowProviderDetails(true))
        usage.receive(agyPlan("Google AI Pro", at: clock.addingTimeInterval(-1)))
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "cannot replay a prior consent interval")
    }

    @Test func antigravitySuppressesConflictingFreshPlansAndClearsOnMissingValues() throws {
        let support = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        var clock = now
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("unused"),
                              agyStatus: .installed, clock: { clock })
        #expect(usage.setShowProviderDetails(true))
        clock += 1
        usage.receive(agyPlan("Google AI Ultra", at: clock))
        usage.receive(agyPlan("Google AI Pro", at: clock.addingTimeInterval(-1)))
        #expect(usage.accountDetails(for: .agy, now: clock) == nil, "out-of-order readings can still disagree")

        clock += 901
        usage.receive(agyPlan("Google AI Ultra", at: clock))
        #expect(usage.accountDetails(for: .agy, now: clock)?.plan == "Google AI Ultra")
        clock += 1
        usage.receive(agyPlan(nil, at: clock))
        #expect(usage.accountDetails(for: .agy, now: clock) == nil)
    }

    private func agyPlan(_ plan: String?, at date: Date) -> [String: Any] {
        ["kind": AgyPlanReading.kind, "agent": "agy", "plan": plan.map { $0 as Any } ?? NSNull(),
         "ts": date.timeIntervalSince1970, "refresh_quota": false]
    }
}
