import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct SessionCostSummaryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func addsAmountsBeforeRoundingAndCountsEachLiveSessionOnce() throws {
        let first = session(1)
        let second = session(2)
        let zero = session(3)
        let missing = session(4)
        var otherProvider = session(5)
        otherProvider.agent = "codex"
        let closed = session(6)
        let firstReading = try reading(for: first, usd: 0.006, secondsOld: 3600)
        let readings = [first.id: firstReading, second.id: try reading(for: second, usd: 0.006),
                        zero.id: try reading(for: zero, usd: 0), otherProvider.id: try reading(for: otherProvider, usd: 14),
                        closed.id: try reading(for: closed, usd: 42)]
        let summary = SessionCostSummary(sessions: [first, second, first, zero, missing, otherProvider], claudeReadings: readings)

        #expect(summary.coverage == "3 of 5 sessions")
        #expect(summary.subtotal?.usd == 0.012)
        #expect(summary.subtotal?.display == "$0.01")
        #expect(summary.contributions.map(\.id) == [first.id, second.id, zero.id])
        #expect(summary.contributions.map(\.estimate.amount.display) == ["<$0.01", "<$0.01", "$0.00"])
        #expect(summary.contributions[0].estimate.amount.spoken == "Less than one cent in USD")
        #expect(summary.oldestReading == firstReading.seenAt)
    }

    @Test func aDuplicateFromAnEarlierLifetimeCannotSupplyTheCurrentReading() throws {
        let old = session(1)
        let oldReading = try reading(for: old, usd: 0.25, secondsOld: 5)
        var reopened = old
        reopened.apply("SessionStart", [:], at: now)
        let stale = SessionCostSummary(sessions: [old, reopened], claudeReadings: [old.id: oldReading])
        #expect(stale.coverage == "0 of 1 session")
        #expect(stale.contributions.isEmpty && stale.subtotal == nil && stale.oldestReading == nil)

        let newReading = try reading(for: reopened, usd: 0)
        let fresh = SessionCostSummary(sessions: [reopened, old], claudeReadings: [old.id: newReading])
        #expect(fresh.coverage == "1 of 1 session")
        #expect(fresh.subtotal?.display == "$0.00")
    }

    @Test func finiteIndividualEstimatesDoNotProduceAnInfiniteSubtotal() throws {
        let first = session(1)
        let second = session(2)
        let readings = [first.id: try reading(for: first, usd: 1e308), second.id: try reading(for: second, usd: 1e308)]
        let summary = SessionCostSummary(sessions: [first, second], claudeReadings: readings)
        #expect(summary.coverage == "2 of 2 sessions")
        #expect(summary.contributions.count == 2)
        #expect(summary.subtotal == nil)
    }

    @Test func aCanonicalDecimalCentIsVisibleAndSpokenAsAFullCent() throws {
        let first = session(1)
        let second = session(2)
        let readings = [first.id: try reading(for: first, usd: 0.009), second.id: try reading(for: second, usd: 0.001)]
        let total = try #require(SessionCostSummary(sessions: [first, second], claudeReadings: readings).subtotal)
        #expect(total.usd == 0.01)
        #expect(total.display == "$0.01")
        #expect(total.spoken == "$0.01 in USD")
    }

    @Test(arguments: [
        (0, [], "No open sessions", nil),
        (2, [], "0 of 2 sessions · waiting for readings", nil),
        (2, [1e308, 1e308], "2 of 2 sessions", "Subtotal unavailable"),
        (2, [0.75], "1 of 2 sessions · estimated subtotal", nil),
    ] as [(Int, [Double], String, String?)])
    func usageCardLabelsReflectCoverage(liveCount: Int, amounts: [Double], coverage: String, unavailable: String?) throws {
        let live = (0..<liveCount).map(session)
        let readings = try Dictionary(uniqueKeysWithValues: zip(live, amounts).map { row, amount in
            (row.id, try reading(for: row, usd: amount))
        })
        let summary = SessionCostSummary(sessions: live, claudeReadings: readings)
        #expect(summary.coverageLabel == coverage)
        #expect(summary.unavailableSubtotalLabel == unavailable)
    }

    @Test func titlesUseTheSameSafeDisambiguationAsTheFullLiveList() throws {
        var priced = session(1)
        var unpriced = session(2)
        var privateTitle = session(3)
        priced.title = "Review the report"
        unpriced.title = priced.title
        priced.tty = "ttys001"
        unpriced.tty = "ttys002"
        privateTitle.firstPrompt = "password=example-only-title"
        let live = [priced, unpriced, privateTitle]
        let readings = [priced.id: try reading(for: priced, usd: 1), privateTitle.id: try reading(for: privateTitle, usd: 1)]
        let summary = SessionCostSummary(sessions: live, claudeReadings: readings)
        let readouts = SessionReadout.make(live, now: now, home: "/unused")
        #expect(summary.contributions[0].title == readouts[0].task)
        #expect(summary.contributions[0].title != priced.title)
        #expect(summary.contributions[1].title == readouts[2].task ?? SessionLabels.placeholder)
        #expect(!summary.contributions[1].title.contains("example-only-title"))
    }

    private func session(_ index: Int) -> AgentSession {
        AgentSession(id: "00000000-0000-0000-0000-00000000000\(index)", at: now.addingTimeInterval(-7200))
    }

    private func reading(for session: AgentSession, usd: Double, secondsOld: TimeInterval = 0) throws -> ClaudeCostReading {
        try #require(ClaudeCostReading(usage: ["kind": "usage", "agent": "claude", "session_id": session.id,
                                             "total_cost_usd": usd, "ts": now.timeIntervalSince1970 - secondsOld]))
    }
}
