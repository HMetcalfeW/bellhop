import BellhopSupport
import Foundation

struct SessionCostAmount: Equatable {
    let usd: Double

    var isSubCent: Bool { usd > 0 && usd < 0.01 }

    var display: String {
        if isSubCent { return "<$0.01" }
        let format = usd >= 1_000_000 ? "$%.2E" : "$%.2f"
        return String(format: format, locale: Locale(identifier: "en_US_POSIX"), usd)
    }

    var spoken: String { isSubCent ? "Less than one cent in USD" : "\(display) in USD" }
    var rowLabel: String { "Est. \(display)" }
}

struct SessionCostEstimate: Equatable {
    let amount: SessionCostAmount
    let seenAt: Date

    init?(session: AgentSession, reading: ClaudeCostReading?) {
        guard session.agent == UsageSource.claude.rawValue, let reading, reading.sessionID == session.id,
              reading.seenAt >= session.costLifetimeStartedAt else { return nil }
        amount = SessionCostAmount(usd: reading.usd)
        seenAt = reading.seenAt
    }
}

struct SessionCostSummary: Equatable {
    struct Contribution: Equatable, Identifiable {
        let id: String
        let title: String
        let estimate: SessionCostEstimate
    }

    let liveCount: Int
    let contributions: [Contribution]
    let subtotal: SessionCostAmount?

    var oldestReading: Date? { contributions.map(\.estimate.seenAt).min() }
    var coverage: String {
        "\(contributions.count) of \(liveCount) \(liveCount == 1 ? "session" : "sessions")"
    }

    var coverageLabel: String {
        if liveCount == 0 { return "No open sessions" }
        if contributions.isEmpty { return "\(coverage) · waiting for readings" }
        return subtotal == nil ? coverage : "\(coverage) · estimated subtotal"
    }

    var unavailableSubtotalLabel: String? {
        subtotal == nil && !contributions.isEmpty ? "Subtotal unavailable" : nil
    }

    init(sessions: [AgentSession], claudeReadings: [String: ClaudeCostReading]) {
        let live = Self.distinctLiveSessions(sessions)
        let estimates = live.compactMap { session in
            SessionCostEstimate(session: session, reading: claudeReadings[session.id]).map { (session, $0) }
        }
        let titles = estimates.isEmpty ? [:] : SessionReadout.taskTitles(live)
        liveCount = live.count
        contributions = estimates.map { session, estimate in
            Contribution(id: session.id, title: titles[session.id]?.text ?? SessionLabels.placeholder, estimate: estimate)
        }
        subtotal = Self.sum(estimates.map { $0.1.amount.usd })
    }

    private static func sum(_ values: [Double]) -> SessionCostAmount? {
        guard !values.isEmpty else { return nil }
        let binarySum = values.reduce(0, +)
        guard binarySum.isFinite else { return nil }
        // Use the canonical decimal spelling so binary addition cannot put exactly one cent below the threshold.
        let locale = Locale(identifier: "en_US_POSIX")
        var decimalSum = Decimal.zero
        for value in values where value >= 1e-128 {
            guard let decimal = Decimal(string: String(value), locale: locale), !decimal.isNaN else {
                return SessionCostAmount(usd: binarySum)
            }
            decimalSum += decimal
        }
        let usd = Double(NSDecimalNumber(decimal: decimalSum).stringValue)
        // Decimal has a narrower exponent range. Preserve valid very large or very small estimates.
        return SessionCostAmount(usd: usd.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? binarySum)
    }

    private struct Identity: Hashable {
        let agent: String
        let id: String

        init(_ session: AgentSession) {
            agent = session.agent
            id = session.id
        }
    }

    private static func distinctLiveSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        // Resolve the current lifetime before looking up a reading, even if an older copy is listed first.
        let latest = Dictionary(sessions.map { (Identity($0), $0) }, uniquingKeysWith: { first, second in
            (first.costLifetimeStartedAt, first.updatedAt) < (second.costLifetimeStartedAt, second.updatedAt) ? second : first
        })
        var seen: Set<Identity> = []
        return sessions.compactMap {
            let identity = Identity($0)
            return seen.insert(identity).inserted ? latest[identity] : nil
        }
    }
}

private extension AgentSession {
    var costLifetimeStartedAt: Date { max(startedAt, lastSessionStartAt) }
}
