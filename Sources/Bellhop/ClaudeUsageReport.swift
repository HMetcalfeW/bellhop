import BellhopSupport
import Foundation

enum ClaudeUsageReport {
    private struct Report: Decodable {
        struct Usage: Decodable {
            let input_tokens: Int?
            let output_tokens: Int?
        }

        let type: String
        let subtype: String
        let is_error: Bool
        let num_turns: Int
        let total_cost_usd: Double
        let duration_api_ms: Int?
        let usage: Usage?
        let result: String

        var isLocalSuccess: Bool {
            type == "result" && subtype == "success" && !is_error && num_turns == 0 && total_cost_usd == 0
                && (duration_api_ms ?? 0) == 0 && (usage?.input_tokens ?? 0) == 0 && (usage?.output_tokens ?? 0) == 0
        }
    }

    private enum Bucket: String, CaseIterable {
        case session = "Current session:"
        case weekly = "Current week (all models):"

        var minutes: Int { self == .session ? 300 : 10_080 }
    }

    static func reading(from data: Data, now: Date) -> UsageReading? {
        guard data.count <= 65_536, let report = try? JSONDecoder().decode(Report.self, from: data),
              report.isLocalSuccess else { return nil }
        var windows: [Bucket: LimitWindow] = [:]
        for raw in report.result.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let bucket = Bucket.allCases.first(where: { line.hasPrefix($0.rawValue) }) else {
                if warnsOfStaleUsage(line) { return nil }
                continue
            }
            let detail = line.dropFirst(bucket.rawValue.count)
            guard windows[bucket] == nil, let window = window(from: detail, bucket: bucket, now: now)
            else { return nil }
            windows[bucket] = window
        }
        return windows.isEmpty ? nil : UsageReading(windows: Array(windows.values), seenAt: now)
    }

    private static func warnsOfStaleUsage(_ line: String) -> Bool {
        // Claude can return last-known quotas with a separate note after a rate limit.
        let modelRow = line.prefixMatch(of: #/Current week \([^)]*\):/#)
        let text = line[(modelRow?.range.upperBound ?? line.startIndex)...].lowercased()
        return text.contains(#/\b(?:as\s+of|last[- ]known|rate[- ]limit(?:ed|ing| reached| exceeded)|http 429|from (?:the )?cache)\b/#)
            || text.contains(#/\b(?:(?:stale|cached) (?:usage|quota|data|results?|snapshot|bars)|(?:usage|quota|data|results?|snapshot|bars) (?:is |are )?(?:stale|cached))\b/#)
    }

    private static func window(from detail: Substring, bucket: Bucket, now: Date) -> LimitWindow? {
        guard let match = detail.wholeMatch(of: #/ ([0-9]{1,3})% used(?: · resets (.+))?/#),
              let used = Double(match.1), used <= 100 else { return nil }
        var reset: Date?
        if let text = match.2 {
            guard let date = resetDate(text, windowMinutes: bucket.minutes, now: now) else { return nil }
            reset = date
        }
        return LimitWindow(minutes: bucket.minutes, used: used, reset: reset?.timeIntervalSince1970)
    }

    private static func resetDate(_ text: Substring, windowMinutes: Int, now: Date) -> Date? {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let pattern = #/([A-Z][a-z]{2}) ([0-9]{1,2}), ([0-9]{1,2})(?::([0-9]{2}))?(am|pm) \(([A-Za-z0-9_+\/-]+)\)/#
        guard let parts = text.wholeMatch(of: pattern), let month = months.firstIndex(of: String(parts.1)),
              let day = Int(parts.2), (1...31).contains(day), let hour = Int(parts.3), (1...12).contains(hour),
              let minute = Int(parts.4 ?? "0"), (0...59).contains(minute),
              let timeZone = TimeZone(identifier: String(parts.6)) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let matching = DateComponents(month: month + 1, day: day, hour: hour % 12 + (parts.5 == "pm" ? 12 : 0),
                                      minute: minute, second: 0)
        // The report omits the year, so find the next strict match in its own time zone. A match
        // outside this quota window is stale or unrelated. Allow a minute for display rounding.
        guard let first = calendar.nextDate(after: now, matching: matching, matchingPolicy: .strict),
              first.timeIntervalSince(now) <= Double(windowMinutes + 1) * 60,
              first == calendar.nextDate(after: now, matching: matching, matchingPolicy: .strict,
                                         repeatedTimePolicy: .last) else { return nil }
        return first
    }
}
