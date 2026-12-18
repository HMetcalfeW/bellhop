import Foundation

/// Paths, peer executable expectation and self-alarm limit for `bellhop-hook await` / `codex-await`.
///
/// Release builds never honour environment overrides (`BELLHOP_HOME`, `BELLHOP_APP_PATH`,
/// `BELLHOP_AWAIT_ALARM`). Debug builds honour `BELLHOP_HOME`, and honour `BELLHOP_APP_PATH` and
/// `BELLHOP_AWAIT_ALARM` only when `BELLHOP_HOME` is non-empty.
public struct AwaitPaths: Equatable, Sendable {
    public let home: URL
    public let supportDirectory: URL
    public let decisionSocketPath: String
    public let expectedAppPath: String
    public let alarmSeconds: UInt32

    /// The default app executable expected on the other end of the decision socket: `Bellhop`
    /// beside this binary after resolving symlinks.
    public static func defaultExpectedAppPath(executable: URL? = Bundle.main.executableURL) -> String {
        let exe = executable ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return exe.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("Bellhop").path
    }

    /// Resolves the paths and limits for a phone-approval wait.
    public static func resolve(
        isDebug: Bool,
        env: [String: String],
        defaultHome: URL,
        timing: DecisionWire.Timing = DecisionWire.claude,
        executable: URL? = Bundle.main.executableURL
    ) -> AwaitPaths {
        let defaultApp = defaultExpectedAppPath(executable: executable)
        let limit = max(timing.selfAlarm, 0)
        let defaultAlarm = UInt32(clamping: limit)

        let home: URL
        let expectedAppPath: String
        let alarmSeconds: UInt32

        if isDebug, let overrideHome = env["BELLHOP_HOME"], !overrideHome.isEmpty {
            home = URL(fileURLWithPath: overrideHome, isDirectory: true)
            if let overrideApp = env["BELLHOP_APP_PATH"], !overrideApp.isEmpty {
                expectedAppPath = overrideApp
            } else {
                expectedAppPath = defaultApp
            }
            if let text = env["BELLHOP_AWAIT_ALARM"], let seconds = Int(text), seconds > 0 {
                alarmSeconds = UInt32(clamping: min(seconds, limit))
            } else {
                alarmSeconds = defaultAlarm
            }
        } else {
            home = defaultHome
            expectedAppPath = defaultApp
            alarmSeconds = defaultAlarm
        }

        let supportDirectory = home.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
        let decisionSocketPath = supportDirectory.appendingPathComponent(DecisionWire.socketName).path
        return AwaitPaths(
            home: home,
            supportDirectory: supportDirectory,
            decisionSocketPath: decisionSocketPath,
            expectedAppPath: expectedAppPath,
            alarmSeconds: alarmSeconds
        )
    }
}
