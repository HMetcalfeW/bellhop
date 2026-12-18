import BellhopSupport
import CoreFoundation
import Foundation

enum ClaudeStatusLine {
    typealias Status = StatusLineState

    private static var tap: StatusLineTap {
        StatusLineTap(
            argument: "statusline", agent: "claude", settingsURL: Installer.settingsURL, flags: [:],
            disabled: UsageReading.claudeDisabled(in:), read: UsageReading.readClaude(in:),
            parse: reading(from:now:), render: summary)
    }

    static func capture() -> Int32 { tap.capture() }
    static func status() -> Status { tap.status() }
    static func configure(install: Bool) -> Int32 { tap.configure(install: install) }

    private static func summary(of reading: UsageReading) -> String {
        let parts = reading.windows.map { window in
            let name = window.minutes == 300 ? "5h" : "week"
            return "\(name) \(String(format: "%.0f", window.used))% used"
        }
        return parts.joined(separator: " · ")
    }

    private static func reading(from data: Data, now: Date) -> UsageReading? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let limits = json["rate_limits"] as? [String: Any] else { return nil }
        let windows = [("five_hour", 300), ("seven_day", 10_080)].compactMap { key, minutes -> LimitWindow? in
            guard let limit = limits[key] as? [String: Any], let used = number(limit["used_percentage"]) else { return nil }
            return LimitWindow(minutes: minutes, used: used, reset: number(limit["resets_at"]))
        }
        return windows.isEmpty ? nil : UsageReading(windows: windows, seenAt: now)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}
