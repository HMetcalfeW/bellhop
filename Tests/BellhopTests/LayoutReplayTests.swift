import Dispatch
import Foundation
import Testing
@testable import Bellhop

@Suite(.serialized) @MainActor struct LayoutReplayTests {
    private struct Layout: Equatable {
        let size: CGSize
        let order: [String]
        let heights: [String: CGFloat]
        let titleWidths: [String: CGFloat]
    }

    @Test(arguments: [0, 1, 7]) func glanceLayoutReplay(sessionCount: Int) {
        let now = Date(timeIntervalSince1970: 1_800)
        let sessions = Array(Self.fixtures(at: now).prefix(sessionCount))
        let expectedOrder: [String] = switch sessionCount {
        case 0: []
        case 1: ["team"]
        default: ["question", "failed", "done", "idle", "team", "checks", "docs"]
        }
        let observed = ReplayTimings.enabled
        var timings: ReplayTimings? = observed ? ReplayTimings() : nil

        func measure<T>(_ label: StaticString, _ work: () -> T) -> T {
            guard observed else { return work() }
            let start = DispatchTime.now().uptimeNanoseconds
            let result = work()
            timings?.record(label, nanoseconds: DispatchTime.now().uptimeNanoseconds - start)
            return result
        }

        for iteration in 0..<(observed ? 24 : 1) {
            let ui = IslandUI(appearance: IslandAppearance(.classic))
            ui.mode = KeyPolicy.hotKeyTarget(from: ui.mode)

            func layout(rows rowsLabel: StaticString, size sizeLabel: StaticString) -> Layout {
                let rows = measure(rowsLabel) {
                    GlanceRows(sessions, detail: ui.appearance.preferences.detail, frozen: ui.frozen, now: now)
                }
                let size = measure(sizeLabel) { Metrics.bodySize(ui.mode, ui, sessions, [], now: now, rows: rows) }
                return Layout(size: size, order: rows.groups.flatMap(\.sessions).map(\.id),
                              heights: rows.layouts.mapValues(\.height), titleWidths: rows.layouts.mapValues(\.titleWidth))
            }

            let first = iteration == 0
                ? layout(rows: "layout.rows.fixture-first", size: "layout.body.fixture-first")
                : layout(rows: "layout.rows.warm-open", size: "layout.body.warm-open")
            #expect(first.order == expectedOrder)
            #expect(Set(first.heights.keys) == Set(expectedOrder))
            #expect(first.heights.values.allSatisfy { $0 > 0 })
            #expect(first.size.width == Metrics.expandedWidth && first.size.height > ui.notch.height)

            // Model the selection of session rows without constructing the panel's keyboard targets.
            let sessionTargets = first.order.map(IslandTarget.jump)
            let initial = KeyPolicy.next(current: nil, order: sessionTargets, delta: 1)
            ui.hovered = KeyPolicy.next(current: initial, order: sessionTargets, delta: 1)
            ui.keyHighlighted = ui.hovered != nil
            #expect(initial == expectedOrder.first.map(IslandTarget.jump))
            #expect(ui.hovered == (expectedOrder.dropFirst().first ?? expectedOrder.first).map(IslandTarget.jump))
            let repeated = layout(rows: "layout.rows.repeat", size: "layout.body.repeat")
            #expect(first == repeated)

            if let team = sessions.first {
                ui.agentTree.toggleSession(team.id)
                let expanded = layout(rows: "layout.rows.workers", size: "layout.body.workers")
                #expect(expanded.order == first.order && expanded.heights == first.heights)
                #expect(expanded.titleWidths == first.titleWidths && expanded.size.width == first.size.width)
                #expect(expanded.size.height > first.size.height)
                let tree = AgentTreeLayout(session: team, disclosure: ui.agentTree)
                let summary = IslandTarget.agentTree(team.id)
                let firstWorker = IslandTarget.agentNode(session: team.id, agent: "review")
                #expect(tree.targets == [summary, firstWorker, .agentNode(session: team.id, agent: "tests")])
                #expect(KeyPolicy.next(current: summary, order: tree.targets, delta: 1) == firstWorker)

                ui.agentTree.toggleSession(team.id)
                #expect(layout(rows: "layout.rows.return", size: "layout.body.return") == first)
            }
        }
        if let timings {
            print("replay layout sessions=\(sessionCount)")
            timings.report()
        }
    }

    private static func fixtures(at now: Date) -> [AgentSession] {
        let entries: [(id: String, agent: String, phase: Phase, title: String)] = [
            ("team", "claude", .working, "Review how Bellhop presents a group of workers"),
            ("done", "agy", .yourTurn, "Compare the two layouts"),
            ("question", "claude", .working, "Check how seven mixed sessions share the island"),
            ("checks", "codex", .working, "Run the accessibility tests"),
            ("failed", "codex", .error, "Build a fresh snapshot"),
            ("idle", "claude", .idle, "Read the project instructions"),
            ("docs", "agy", .working, "Check the keyboard navigation guide"),
        ]
        return entries.map { entry in
            let started = now.addingTimeInterval(-30)
            var session = AgentSession(id: entry.id, at: started)
            session.agent = entry.agent
            session.title = entry.title
            session.setPhase(entry.phase, at: started)
            if entry.id == "team" {
                session.apply("SubagentStart", ["agent_id": "tests", "agent_type": "tester"], at: started)
                session.apply("SubagentStart", ["agent_id": "review", "agent_type": "reviewer"], at: started)
            } else if entry.id == "question" {
                session.apply("PreToolUse", ["tool_name": "AskUserQuestion", "tool_use_id": "question-fixture",
                                             "tool_input": ["questions": [["question": "Which layout should we keep?"]]]], at: started)
            }
            return session
        }
    }
}
