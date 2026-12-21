import BellhopSupport
import CoreFoundation
import Foundation

enum ClaudeStatusLine {
    typealias Status = StatusLineState

    private static var tap: StatusLineTap {
        StatusLineTap(
            argument: "statusline", agent: "claude", settingsURL: Installer.settingsURL, flags: [:],
            disabled: UsageReading.claudeDisabled(in:), read: UsageReading.readClaude(in:),
            parse: reading(from:now:), render: summary, additionalUsage: costEnvelope)
    }

    static func capture() -> Int32 { tap.capture() }
    static func status() -> Status { tap.status() }
    static func configure(install: Bool) -> Int32 {
        if !install, !removeCostConsent() {
            FileHandle.standardError.write(Data("Could not remove Claude estimated-cost consent. Check Bellhop's usage folder permissions.\n".utf8))
            return StatusLineState.unavailable.rawValue
        }
        return tap.configure(install: install)
    }

    static func removeCostConsent() -> Bool {
        UsageConsent.claudeCost.setEnabled(false, in: supportDir.appendingPathComponent("usage", isDirectory: true))
    }

    private static func costEnvelope(data: Data, now: Date, directory: URL, quotaChanged: Bool) -> Data? {
        guard UsageConsent.claudeCost.isEnabled(in: directory),
              let reading = ClaudeCostReading(statusLine: data, seenAt: now),
              UsageConsent.claudeCost.isEnabled(in: directory),
              !FileManager.default.fileExists(atPath: UsageReading.claudeDisabled(in: directory).path) else { return nil }
        return reading.envelope(refreshQuota: quotaChanged)
    }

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
