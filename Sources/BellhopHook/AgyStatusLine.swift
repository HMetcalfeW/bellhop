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
            parse: AgyUsage.reading(from:now:), render: { _ in nil })
    }

    static func capture() -> Int32 { tap.capture() }
    static func status() -> Status { tap.status() }
    static func configure(install: Bool) -> Int32 { tap.configure(install: install) }
}
