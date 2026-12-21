import BellhopSupport
import Foundation

/// Antigravity CLI's usage status line. Its output stacks below the CLI's own line, so the capture
/// prints nothing: an empty line leaves the CLI's status bar as it was.
enum AgyStatusLine {
    typealias Status = StatusLineState

    static var settingsURL: URL { Installer.home.appendingPathComponent(".gemini/antigravity-cli/settings.json") }

    private static var tap: StatusLineTap {
        StatusLineTap(
            argument: "agy-statusline", agent: "agy", settingsURL: settingsURL,
            flags: ["stack_with_default": true],
            disabled: UsageReading.agyDisabled(in:), read: UsageReading.readAgy(in:),
            parse: AgyUsage.reading(from:now:), render: { _ in nil }, additionalUsage: planEnvelope)
    }

    static func capture() -> Int32 { tap.capture() }
    static func status() -> Status { tap.status() }
    static func configure(install: Bool) -> Int32 { tap.configure(install: install) }

    private static func planEnvelope(data: Data, now: Date, directory: URL, quotaChanged: Bool) -> Data? {
        guard UsageConsent.providerDetails.isEnabled(in: directory),
              let reading = AgyPlanReading(statusLine: data, seenAt: now),
              UsageConsent.providerDetails.isEnabled(in: directory),
              !FileManager.default.fileExists(atPath: UsageReading.agyDisabled(in: directory).path) else { return nil }
        return reading.envelope(refreshQuota: quotaChanged)
    }
}
