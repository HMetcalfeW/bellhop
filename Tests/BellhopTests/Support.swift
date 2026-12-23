import AppKit
import Foundation
@testable import Bellhop

/// Points `Paths.support` at a throwaway directory so no test touches the real
/// ~/Library/Application Support/Bellhop. Touch `TestEnv.support` before any store use.
enum TestEnv {
    /// The folder every test makes its files and fakes in. Foundation's temporary directory ignores TMPDIR on
    /// macOS, and the run's cleanup finds a fake that outlives its test by the run's TMPDIR in its arguments.
    static var temporaryDirectory: URL {
        guard let value = ProcessInfo.processInfo.environment["TMPDIR"], !value.isEmpty else {
            return FileManager.default.temporaryDirectory
        }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    /// Where product code that asks Foundation for a temporary directory puts its files, for a test that checks that.
    static var foundationTemporaryDirectory: URL { FileManager.default.temporaryDirectory }

    static let support: URL = {
        let dir = temporaryDirectory
            .appendingPathComponent("bellhop-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Paths.support = dir
        // Never the live app's preview folder: `buildWindow()` clears it in the background.
        SettingsServices.previewsDirectory = dir.appendingPathComponent("previews", isDirectory: true)
        // Never the machine's real cursor: one over the island would hover a row and change the result.
        IslandController.systemPointer = { NSPoint(x: -5000, y: -5000) }
        // Never the machine's real screens: a notch laptop, so no test adds a menu bar item or moves with the monitor.
        IslandController.systemDisplays = { [DisplayInfo(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656)] }
        // Never the apps installed on this Mac: icons resolve from them, which a CI runner does not have,
        // and a late resolve would swap a glyph tile for a coloured logo in a render.
        AgentIcons.shared.enabled = false
        return dir
    }()
}

/// A `TaskUsage` whose Codex root, support folder and hook all sit in a throwaway directory, so a
/// controller built with it never lists `~/.codex/sessions` or runs a real hook.
func tempTaskUsage() -> TaskUsage {
    let dir = TestEnv.support.appendingPathComponent("usage-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return TaskUsage(codexRoot: dir, support: dir, hook: dir.appendingPathComponent("unused-hook"))
}

let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

func session(_ id: String = "s1") -> AgentSession { AgentSession(id: id, at: t0) }

/// Runs a sequence of (event name, payload) through the reducer, one second apart.
@discardableResult
func run(_ s: inout AgentSession, _ steps: [(String, [String: Any])], from start: Double = 1) -> Double {
    var t = start
    for (name, ev) in steps {
        s.apply(name, ev, at: at(t))
        t += 1
    }
    return t
}

extension NSMenu {
    /// Chooses an item as a click would. AppKit sends the action through the app object, which a test process
    /// has only once something asks for it, and drops the action without a word until then. Asking creates
    /// no window or menu bar item, and no Dock icon: an unbundled process starts with activation prohibited.
    @MainActor func chooseItem(at index: Int) {
        _ = NSApplication.shared
        performActionForItem(at: index)
    }
}

func envelope(_ name: String, session: String = "s1", ts: Double = 1, pid: Int? = nil,
              cwd: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
    var ev: [String: Any] = ["session_id": session, "hook_event_name": name]
    if let cwd { ev["cwd"] = cwd }
    for (k, v) in extra { ev[k] = v }
    var env: [String: Any] = ["event": ev, "ts": t0.timeIntervalSince1970 + ts]
    if let pid { env["pid"] = pid }
    return env
}

let askQuestion: [String: Any] = [
    "tool_name": "AskUserQuestion",
    "tool_input": ["questions": [
        ["question": "Which   database?\nPick one", "options": [
            ["label": "Postgres"], ["label": "SQLite"], ["label": "A"], ["label": "B"], ["label": "C"],
        ]],
    ]],
]
