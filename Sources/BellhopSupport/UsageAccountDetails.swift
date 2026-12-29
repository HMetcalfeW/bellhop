import CoreFoundation
import Foundation

// The result of one idle quota check. `bellhop-hook codex-usage` writes it to stdout, and the app
// keeps it in memory only.
package struct IdleUsageReply: Codable {
    private let windows: [LimitWindow]
    private let seenAt: Date
    private let codexAccount: CodexAccountDetails?

    package init(quota: UsageReading, codexDetails: CodexAccountDetails? = nil) {
        windows = quota.windows
        seenAt = quota.seenAt
        codexAccount = codexDetails
    }

    package var quota: UsageReading { UsageReading(windows: windows, seenAt: seenAt) }
    package var codexDetails: CodexAccountDetails? { codexAccount?.validated }
}

package struct CodexAccountDetails: Codable, Equatable {
    package let plan: String?
    package let creditBalance: String?
    static let unlimited = "Unlimited"

    private static let plans = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro (More)",
        "prolite": "Pro", "promax": "Pro (Max)", "team": "Team", "business": "Business",
        "self_serve_business_prolite": "Self Serve Business ProLite",
        "self_serve_business_usage_based": "Self Serve Business Usage Based",
        "ent26": "Enterprise", "hc_consumption": "Enterprise", "law": "Enterprise", "finserv": "Enterprise",
        "enterprise_cbp_automation": "Enterprise (Automation)",
        "enterprise_cbp_usage_based": "Enterprise CBP Usage Based", "enterprise": "Enterprise",
        "edu": "Edu", "edu_plus": "Edu Plus", "edu_pro": "Edu Pro",
        "sci": "Academic Researchers", "sci_plus": "Academic Researchers Plus",
    ]

    private init?(plan: String?, creditBalance: String?) {
        guard plan != nil || creditBalance != nil else { return nil }
        self.plan = plan
        self.creditBalance = creditBalance
    }

    package init?(snapshot: [String: Any], duplicate: [String: Any]? = nil) {
        let plan = snapshot["planType"] as? String
        let duplicatePlan = duplicate?["planType"]
        let credits = Self.balance(from: snapshot["credits"])
        let duplicateCredits = duplicate?["credits"]
        self.init(
            plan: Self.absent(duplicatePlan) || plan == duplicatePlan as? String
                ? plan.flatMap { Self.plans[$0] } : nil,
            creditBalance: Self.absent(duplicateCredits) || credits == Self.balance(from: duplicateCredits) ? credits : nil)
    }

    fileprivate var validated: Self? {
        Self(plan: plan.flatMap { Self.plans.values.contains($0) ? $0 : nil },
             creditBalance: creditBalance == Self.unlimited ? Self.unlimited : Self.amount(creditBalance))
    }

    private static func balance(from value: Any?) -> String? {
        guard let credits = value as? [String: Any], let unlimited = bool(credits["unlimited"]),
              let hasCredits = bool(credits["hasCredits"]) else { return nil }
        if unlimited { return absent(credits["balance"]) ? Self.unlimited : nil }
        guard let amount = amount(credits["balance"] as? String), hasCredits || amount == "0" else { return nil }
        return amount
    }

    private static func amount(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 20 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let whole = parts[0].drop(while: { $0 == "0" })
        let fraction = parts.dropFirst().first.map { $0.reversed().drop(while: { $0 == "0" }).reversed() }
        let integer = whole.isEmpty ? "0" : String(whole)
        return fraction.map { $0.isEmpty ? integer : "\(integer).\(String($0))" } ?? integer
    }

    private static func absent(_ value: Any?) -> Bool { value == nil || value is NSNull }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

package struct AgyPlanReading {
    package static let kind = "agy-plan"
    package let plan: String?
    package let seenAt: Date

    private static let plans = [
        "free": "Free", "plus": "Google AI Plus", "google ai plus": "Google AI Plus",
        "pro": "Google AI Pro", "google ai pro": "Google AI Pro",
        "ultra": "Google AI Ultra", "google ai ultra": "Google AI Ultra",
        "team standard": "Team Standard", "team premium": "Team Premium",
        "gemini enterprise": "Gemini Enterprise",
    ]

    package init?(statusLine data: Data, seenAt: Date) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["product"] as? String == "antigravity" else { return nil }
        self.plan = (json["plan_tier"] as? String).flatMap { Self.plans[$0.lowercased()] }
        self.seenAt = seenAt
    }

    package init?(usage envelope: [String: Any]) {
        guard let seconds = envelope["ts"] as? NSNumber, CFGetTypeID(seconds) != CFBooleanGetTypeID(),
              seconds.doubleValue.isFinite, seconds.doubleValue > 0 else { return nil }
        plan = (envelope["plan"] as? String).flatMap { Self.plans.values.contains($0) ? $0 : nil }
        seenAt = Date(timeIntervalSince1970: seconds.doubleValue)
    }

    package func envelope(refreshQuota: Bool) -> Data? {
        try? JSONSerialization.data(withJSONObject: [
            "kind": Self.kind, "agent": "agy", "plan": plan.map { $0 as Any } ?? NSNull(),
            "ts": seenAt.timeIntervalSince1970, "refresh_quota": refreshQuota,
        ])
    }
}
