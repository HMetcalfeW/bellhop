import CoreFoundation
import Foundation

/// Turns the payload Antigravity CLI pipes to its status-line command into a `UsageReading`. Only the
/// Gemini 5-hour and weekly buckets are read, and only their remaining fraction and reset time: the
/// rest of the payload (account, plan, model, folders) is never looked at, so it cannot be stored.
public enum AgyUsage {
    private static let buckets: [(key: String, minutes: Int)] = [("gemini-5h", 300), ("gemini-weekly", 10_080)]

    public static func reading(from data: Data, now: Date) -> UsageReading? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let quota = json["quota"] as? [String: Any] else { return nil }
        let windows = buckets.compactMap { key, minutes -> LimitWindow? in
            guard let bucket = quota[key] as? [String: Any], let left = number(bucket["remaining_fraction"]),
                  left.isFinite else { return nil }
            // Four decimals: float error in (1 - left) * 100 can push 45% left to 44.999...%, which the label floors to 44.
            let used = (min(max((1 - left) * 100, 0), 100) * 10_000).rounded() / 10_000
            return LimitWindow(minutes: minutes, used: used, reset: resetEpoch(bucket, now: now))
        }
        return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: now)
    }

    /// `reset_time` when it parses, else `now + reset_in_seconds`; nil when neither is usable.
    private static func resetEpoch(_ bucket: [String: Any], now: Date) -> Double? {
        if let text = bucket["reset_time"] as? String, let date = date(from: text) {
            return date.timeIntervalSince1970
        }
        guard let seconds = number(bucket["reset_in_seconds"]), seconds.isFinite, seconds >= 0 else { return nil }
        return now.timeIntervalSince1970 + seconds
    }

    private static func date(from text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}
