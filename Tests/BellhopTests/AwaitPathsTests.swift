import BellhopSupport
import Foundation
import Testing

@Suite struct AwaitPathsTests {
    private static let defaultHome = URL(fileURLWithPath: "/opt/bellhop-test/default-home", isDirectory: true)
    private static let sandboxHome = "/opt/bellhop-test/sandbox-home"
    private static let executable = URL(fileURLWithPath: "/opt/bellhop-test/Bellhop.app/Contents/MacOS/bellhop-hook")
    private static let defaultApp = "/opt/bellhop-test/Bellhop.app/Contents/MacOS/Bellhop"

    @Test func releaseIgnoresAllOverrides() {
        let env = [
            "BELLHOP_HOME": Self.sandboxHome,
            "BELLHOP_APP_PATH": "/opt/bellhop-test/fake-app",
            "BELLHOP_AWAIT_ALARM": "5",
        ]

        let claude = AwaitPaths.resolve(
            isDebug: false, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.claude, executable: Self.executable
        )
        #expect(claude.home == Self.defaultHome)
        #expect(claude.supportDirectory == Self.defaultHome.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true))
        #expect(claude.decisionSocketPath == "/opt/bellhop-test/default-home/Library/Application Support/Bellhop/decide.sock")
        #expect(claude.expectedAppPath == Self.defaultApp)
        #expect(claude.alarmSeconds == UInt32(DecisionWire.claude.selfAlarm))

        let codex = AwaitPaths.resolve(
            isDebug: false, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.codex, executable: Self.executable
        )
        #expect(codex.home == Self.defaultHome)
        #expect(codex.expectedAppPath == Self.defaultApp)
        #expect(codex.alarmSeconds == UInt32(DecisionWire.codex.selfAlarm))

        let defaultSignature = AwaitPaths.resolve(isDebug: false, env: env, defaultHome: Self.defaultHome)
        #expect(defaultSignature.home == Self.defaultHome)
        #expect(defaultSignature.decisionSocketPath == "/opt/bellhop-test/default-home/Library/Application Support/Bellhop/decide.sock")
        #expect(defaultSignature.expectedAppPath == AwaitPaths.defaultExpectedAppPath())
        #expect(defaultSignature.alarmSeconds == UInt32(DecisionWire.claude.selfAlarm))
    }

    @Test("debug ignores app and alarm overrides when BELLHOP_HOME is absent or empty", arguments: [nil, ""])
    func debugWithoutHomeIgnoresAppAndAlarmOverrides(homeValue: String?) {
        var env = [
            "BELLHOP_APP_PATH": "/opt/bellhop-test/fake-app",
            "BELLHOP_AWAIT_ALARM": "5",
        ]
        if let homeValue { env["BELLHOP_HOME"] = homeValue }

        let resolved = AwaitPaths.resolve(
            isDebug: true, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.claude, executable: Self.executable
        )
        #expect(resolved.home == Self.defaultHome)
        #expect(resolved.supportDirectory == Self.defaultHome.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true))
        #expect(resolved.decisionSocketPath == "/opt/bellhop-test/default-home/Library/Application Support/Bellhop/decide.sock")
        #expect(resolved.expectedAppPath == Self.defaultApp)
        #expect(resolved.alarmSeconds == UInt32(DecisionWire.claude.selfAlarm))
    }

    @Test func debugWithHomeAppliesValidOverrides() {
        let env = [
            "BELLHOP_HOME": Self.sandboxHome,
            "BELLHOP_APP_PATH": "/opt/bellhop-test/fake-app",
            "BELLHOP_AWAIT_ALARM": "15",
        ]

        let resolved = AwaitPaths.resolve(
            isDebug: true, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.claude, executable: Self.executable
        )
        #expect(resolved.home == URL(fileURLWithPath: Self.sandboxHome, isDirectory: true))
        #expect(resolved.supportDirectory == URL(fileURLWithPath: Self.sandboxHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true))
        #expect(resolved.decisionSocketPath == "/opt/bellhop-test/sandbox-home/Library/Application Support/Bellhop/decide.sock")
        #expect(resolved.expectedAppPath == "/opt/bellhop-test/fake-app")
        #expect(resolved.alarmSeconds == 15)
    }

    @Test func debugWithHomeAndMissingOrEmptyAppFallsBackToDefaultApp() {
        for appValue in [nil, ""] as [String?] {
            var env = ["BELLHOP_HOME": Self.sandboxHome]
            if let appValue { env["BELLHOP_APP_PATH"] = appValue }
            let resolved = AwaitPaths.resolve(
                isDebug: true, env: env, defaultHome: Self.defaultHome,
                timing: DecisionWire.claude, executable: Self.executable
            )
            #expect(resolved.home == URL(fileURLWithPath: Self.sandboxHome, isDirectory: true))
            #expect(resolved.expectedAppPath == Self.defaultApp)
            #expect(resolved.alarmSeconds == UInt32(DecisionWire.claude.selfAlarm))
        }
    }

    @Test("debug falls back to the timing limit on invalid, zero, negative or overflowing alarm values", arguments: [
        "", "0", "-1", "-300", "abc", "10s", " 10", "99999999999999999999999999",
    ])
    func debugInvalidAlarmFallsBack(raw: String) {
        let env = ["BELLHOP_HOME": Self.sandboxHome, "BELLHOP_AWAIT_ALARM": raw]
        let resolved = AwaitPaths.resolve(
            isDebug: true, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.claude, executable: Self.executable
        )
        #expect(resolved.alarmSeconds == UInt32(DecisionWire.claude.selfAlarm), "raw=\(raw)")
    }

    @Test("debug alarm override can only shorten the timing limit", arguments: [
        ("1", 1 as UInt32),
        ("130", 130 as UInt32),
        ("131", 130 as UInt32),
        ("100000", 130 as UInt32),
        ("\(Int.max)", 130 as UInt32),
    ])
    func debugAlarmClampsToTimingLimit(raw: String, expected: UInt32) {
        let env = ["BELLHOP_HOME": Self.sandboxHome, "BELLHOP_AWAIT_ALARM": raw]
        let resolved = AwaitPaths.resolve(
            isDebug: true, env: env, defaultHome: Self.defaultHome,
            timing: DecisionWire.codex, executable: Self.executable
        )
        #expect(resolved.alarmSeconds == expected, "raw=\(raw)")
    }
}
