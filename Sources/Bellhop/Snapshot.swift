import AppKit
import SwiftUI

/// `Bellhop --snapshot <dir>` renders each island state over a fake menu bar to PNG,
/// for design review without needing screen-recording permission.
enum Snapshot {
    static func run(dir: String) {
        MainActor.assumeIsolated {
            let out = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            for old in ["4-empty-no-hooks.png"] { try? FileManager.default.removeItem(at: out.appendingPathComponent(old)) }

            let full = demoStore()
            let trimmed = demoStore(only: ["demo-3", "demo-2", "demo-1"])
            let empty = SessionStore()
            let history = HistoryStore(preview: demoHistory())
            let noHistory = HistoryStore(preview: [])
            struct Shot { var name: String; var store: SessionStore; var history: HistoryStore; var mode: IslandMode; var peek: String?; var hooks: Bool }
            let shots = [
                Shot(name: "0-idle-notch", store: empty, history: noHistory, mode: .collapsed, peek: nil, hooks: true),
                Shot(name: "1-collapsed", store: full, history: history, mode: .collapsed, peek: nil, hooks: true),
                Shot(name: "2-peek-question", store: full, history: history, mode: .peek, peek: "demo-3", hooks: true),
                Shot(name: "3-expanded", store: trimmed, history: HistoryStore(preview: Array(demoHistory().prefix(5))), mode: .expanded, peek: nil, hooks: true),
                Shot(name: "4-empty-history", store: empty, history: history, mode: .expanded, peek: nil, hooks: true),
                Shot(name: "5-empty-no-hooks", store: empty, history: history, mode: .expanded, peek: nil, hooks: false),
            ]
            for shot in shots {
                let ui = IslandUI()
                ui.notch = CGSize(width: 200, height: 37)
                ui.mode = shot.mode
                ui.peekID = shot.peek
                ui.hooksInstalled = shot.hooks
                let sessions = shot.store.ordered
                let hist = Metrics.historyShown(shot.history, sessions)
                let frame = Metrics.frameSize(Metrics.mode(ui, sessions), ui, sessions, hist)
                let w: CGFloat = 760
                let h = max(90, frame.height + 60)
                let view = ZStack(alignment: .top) {
                    Backdrop().frame(width: w, height: h)
                    IslandView(store: shot.store, history: shot.history, ui: ui)
                        .frame(width: w, height: h, alignment: .top)
                }
                .frame(width: w, height: h)
                .environment(\.colorScheme, .dark)
                .environment(\.bellhopSnapshot, true)

                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                guard let img = renderer.cgImage else { continue }
                let rep = NSBitmapImageRep(cgImage: img)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: out.appendingPathComponent("\(shot.name).png"))
                }
            }
            print("Wrote snapshots to \(out.path)")
        }
    }

    static func demoHistory() -> [HistoryEntry] {
        let home = NSHomeDirectory() + "/Projects"
        let now = Date()
        func e(_ n: Int, _ proj: String, _ title: String, ago: TimeInterval) -> HistoryEntry {
            HistoryEntry(id: String(format: "0a1b2c3d-0000-4000-8000-%012x", n), cwd: "\(home)/\(proj)",
                         title: title, lastActive: now.addingTimeInterval(-ago))
        }
        return [
            e(1, "atlas", "Add LRU eviction to the tile cache", ago: 12 * 60),
            e(2, "velox", "Investigate p99 latency spikes in batch writer", ago: 3 * 3600),
            e(3, "cartographer", "Draft the export API and its auth model", ago: 30 * 3600),
            e(4, "scout-ai", "Fix flaky migration test on staging", ago: 3 * 86400),
            e(5, "linda", "Port the settings screen to SwiftUI", ago: 12 * 86400),
            e(6, "atlas", "Bump toolchain and fix new warnings", ago: 20 * 86400),
        ]
    }

    static func demoStore(only: Set<String>? = nil) -> SessionStore {
        let store = SessionStore()
        let home = NSHomeDirectory() + "/Projects"
        let now = Date().timeIntervalSince1970
        var t = now - 400
        func send(_ id: String, _ event: [String: Any]) {
            t += 20
            if let only, !only.contains(id) { return }
            var ev = event
            ev["session_id"] = id
            store.ingest(["ts": t, "event": ev], replay: true)
        }
        send("demo-1", ["hook_event_name": "SessionStart", "source": "startup", "cwd": "\(home)/atlas"])
        send("demo-1", ["hook_event_name": "UserPromptSubmit", "cwd": "\(home)/atlas", "prompt": "move the tile cache to LRU eviction"])
        send("demo-1", ["hook_event_name": "PreToolUse", "cwd": "\(home)/atlas", "tool_name": "Edit",
                        "tool_input": ["file_path": "\(home)/atlas/src/cache/tiles.rs"]])
        send("demo-2", ["hook_event_name": "SessionStart", "source": "startup", "cwd": "\(home)/velox"])
        send("demo-2", ["hook_event_name": "Stop", "cwd": "\(home)/velox",
                        "last_assistant_message": "The spikes line up with GC pauses in the batch writer. I capped the buffer at 4 MB and p99 dropped from 180 ms to 41 ms."])
        send("demo-3", ["hook_event_name": "SessionStart", "source": "startup", "cwd": "\(home)/cartographer"])
        send("demo-3", ["hook_event_name": "PreToolUse", "cwd": "\(home)/cartographer", "tool_name": "AskUserQuestion",
                        "tool_input": ["questions": [["question": "Should exports require an API key or reuse the session cookie?",
                                                      "options": [["label": "API key"], ["label": "Session cookie"], ["label": "Both"]]]]]])
        send("demo-4", ["hook_event_name": "SessionStart", "source": "startup", "cwd": "\(home)/scout-ai"])
        send("demo-4", ["hook_event_name": "PermissionRequest", "cwd": "\(home)/scout-ai", "tool_name": "Bash",
                        "tool_input": ["command": "npm run migrate -- --env staging"]])
        send("demo-5", ["hook_event_name": "SessionStart", "source": "startup", "cwd": "\(home)/linda"])
        return store
    }

    /// A stand-in for wallpaper, menu bar and the physical notch.
    struct Backdrop: View {
        var body: some View {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(hex: "2B3550"), Color(hex: "6E6A86"), Color(hex: "C9A79A")],
                               startPoint: .top, endPoint: .bottom)
                Rectangle().fill(.black.opacity(0.28)).frame(height: 37)
                HStack {
                    Text("  Terminal   Shell   Edit   View   Window   Help")
                    Spacer()
                    Text("Fri 11:24  ")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(height: 37)
                UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                    .fill(.black)
                    .frame(width: 200, height: 37)
            }
        }
    }
}
