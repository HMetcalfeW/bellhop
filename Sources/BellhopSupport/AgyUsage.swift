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
            return LimitWindow(minutes: minutes, used: percentageUsed(left), reset: resetEpoch(bucket, now: now))
        }
        return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: now)
    }

    /// The standalone quota command nests buckets under `command.data.groups`. Only a current
    /// window or an explicitly unused window can become a fresh reading.
    public static func standaloneReading(from data: Data, now: Date) -> UsageReading? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["status"] as? String == "SUCCESS",
              let command = json["command"] as? [String: Any], command["name"] as? String == "usage",
              let result = command["data"] as? [String: Any],
              let groups = result["groups"] as? [[String: Any]] else { return nil }
        let reported = groups.flatMap { $0["buckets"] as? [[String: Any]] ?? [] }
        let windows = buckets.compactMap { key, minutes -> LimitWindow? in
            let matching = reported.filter { $0["id"] as? String == key }
            guard matching.count == 1, let bucket = matching.first,
                  let left = number(bucket["remaining_fraction"]), (0...1).contains(left),
                  let reset = standaloneReset(bucket["reset_time"]),
                  reset > now.timeIntervalSince1970 || (reset == 0 && left == 1) else { return nil }
            return LimitWindow(minutes: minutes, used: percentageUsed(left), reset: reset)
        }
        return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: now)
    }

    private static func standaloneReset(_ value: Any?) -> Double? {
        if let text = value as? String { return date(from: text)?.timeIntervalSince1970 }
        return number(value) == 0 ? 0 : nil
    }

    private static func percentageUsed(_ remaining: Double) -> Double {
        // Avoid rounding an exact whole percentage down when the display floors it.
        (min(max((1 - remaining) * 100, 0), 100) * 10_000).rounded() / 10_000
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
