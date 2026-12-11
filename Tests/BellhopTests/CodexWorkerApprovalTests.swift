import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct CodexWorkerApprovalTests {
    enum Approval: CaseIterable {
        case question, plan, permission

        var kind: AttentionKind {
            switch self {
            case .question: .question
            case .plan: .plan
            case .permission: .permission
            }
        }

        var name: String {
            switch self {
            case .question: "AskUserQuestion"
            case .plan: "ExitPlanMode"
            case .permission: "Bash"
            }
        }

        var detail: String {
            switch self {
            case .question: "Which fixture should the tests use?"
            case .plan: "Update the fixture"
            case .permission: "echo fixture-approval"
            }
        }

        var options: [String] { self == .question ? ["Quick fixture", "Full fixture"] : [] }

        var tool: [String: Any] {
            let input: [String: Any]
            switch self {
            case .question:
                input = ["questions": [["question": detail, "options": options.map { ["label": $0] }]]]
            case .plan:
                input = ["plan": "## \(detail)\nRun the fixtures."]
            case .permission:
                input = ["command": detail]
            }
            return ["tool_name": name, "tool_use_id": "request", "tool_input": input]
        }
    }

    private struct Harness {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let time = Date().timeIntervalSince(t0)
        var spool: URL { home.appendingPathComponent("spool") }

        init() throws {
            _ = TestEnv.support
            try save(event("SessionStart", 0, worker: nil))
        }

        func clean() { try? FileManager.default.removeItem(at: home) }

        func event(_ name: String, _ offset: Double, worker: String? = "worker", turn: String = "turn",
                   tool: [String: Any] = [:]) -> [String: Any] {
            var fields = tool
            fields["agent_id"] = worker
            fields["turn_id"] = turn
            return agentEnvelope(name, session: "root", agent: "codex", ts: time + offset, extra: fields)
        }

        func save(_ envelope: [String: Any]) throws {
            try CodexSpool.save(envelope, in: spool, home: home)
        }

        func restart() -> SessionStore {
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            store.codexHome = home
            store.loadSpool(at: spool)
            return store
        }
    }

    @Test(arguments: [false, true])
    func unrelatedActivityKeepsBothApprovalsAcrossRestart(reverse: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "bash",
                                    "tool_input": ["command": "echo fixture-command"]]
        let second = ["tool_name": "Read", "tool_use_id": "read"]
        let third = ["tool_name": "Write", "tool_use_id": "write"]
        let events = [h.event("PermissionRequest", 1, tool: first), h.event("PermissionRequest", 2, tool: second),
                      h.event("PreToolUse", 3, tool: third), h.event("PostToolUse", 4, tool: third)]
        for event in reverse ? Array(events.reversed()) : events { try h.save(event) }

        let restored = h.restart()
        #expect(restored.sessions["root"]?.attention?.title == "Allow Read?")
        #expect(restored.sessions["root"]?.attentionFrom == "worker")
        #expect(restored.sessions["root"]?.waitingSubagentIDs == ["worker"])
        #expect(restored.sessions["root"]?.subagents.first?.tool?.name == "Write")
        let file = h.spool.appendingPathComponent("worker.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("fixture-command"))

        let finishedSecond = h.event("PostToolUse", 3, tool: second)
        restored.ingest(finishedSecond)
        #expect(restored.sessions["root"]?.attention?.title == "Allow Bash?")
        restored.loadSpool(at: h.spool)
        #expect(restored.sessions["root"]?.attention?.title == "Allow Bash?")
        try h.save(finishedSecond)
        try h.save(events[1])
        #expect(h.restart().sessions["root"]?.attention?.title == "Allow Bash?")

        try h.save(h.event("PostToolUseFailure", 5, tool: first))
        try h.save(h.event("PreToolUse", 6, tool: third))
        try h.save(events[0])
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }

    @Test(arguments: Approval.allCases)
    func olderWorkerApprovalsHaveAVisibleActionLine(approval: Approval) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("PermissionRequest", 1, tool: approval.tool))
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"]))

        let session = try #require(h.restart().sessions["root"])
        let attention = try #require(session.attention)
        #expect(attention.kind == approval.kind)
        #expect(attention.detail == nil)
        #expect(attention.options.isEmpty)
        #expect(attention.restartDetailsNotice == "Details unavailable after restart. Jump to Codex.")
        #expect(attention.hasAction)
        #expect(Metrics.rowHeight(session) == Metrics.rowAttention)
        #expect(Metrics.rowHeight(session, peek: true) == Metrics.rowAttention)
        let bytes = try String(contentsOf: h.spool.appendingPathComponent("worker.json"), encoding: .utf8)
        #expect(!bytes.contains(approval.detail))
        #expect(approval.options.allSatisfy { !bytes.contains($0) })
    }

    @Test(arguments: Approval.allCases)
    func latestSpoolAndLiveApprovalsKeepDetailsThroughReplay(approval: Approval) throws {
        let h = try Harness()
        defer { h.clean() }
        let live = h.restart()
        let request = h.event("PermissionRequest", 1, tool: approval.tool)
        live.ingest(request)
        try h.save(request)

        let latest = try #require(h.restart().sessions["root"]?.attention)
        #expect(latest.detail == approval.detail)
        #expect(latest.options == approval.options)
        #expect(latest.restartDetailsNotice == nil)

        let next = h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"])
        live.ingest(next)
        try h.save(next)
        live.loadSpool(at: h.spool)
        #expect(live.sessions["root"]?.attention == latest)
    }

    @Test func latestApprovalDetailsMatchTheOriginalPreToolRequest() throws {
        let h = try Harness()
        defer { h.clean() }
        let question = Approval.question
        try h.save(h.event("PreToolUse", 1, tool: question.tool))
        var request = question.tool
        request["tool_use_id"] = nil
        var input = try #require(request["tool_input"] as? [String: Any])
        input["description"] = "Fixture selection"
        request["tool_input"] = input
        try h.save(h.event("PermissionRequest", 2, tool: request))

        let att = try #require(h.restart().sessions["root"]?.attention)
        #expect(att.detail == question.detail)
        #expect(att.options == question.options)
        #expect(att.restartDetailsNotice == nil)
    }

    @Test func aSparseLatestCallbackStillOffersTheOriginalConversation() throws {
        let h = try Harness()
        defer { h.clean() }
        let question = Approval.question
        try h.save(h.event("PreToolUse", 1, tool: question.tool))
        try h.save(h.event("PermissionRequest", 2, tool: ["tool_name": question.name, "tool_use_id": "request"]))
        let attention = try #require(h.restart().sessions["root"]?.attention)
        #expect(attention.detail == nil)
        #expect(attention.options.isEmpty)
        #expect(attention.detailsUnavailableAfterRestart)
    }

    @Test(arguments: Approval.allCases)
    func aSparseLiveCallbackKeepsRestartGuidanceUntilDetailsArrive(approval: Approval) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("PermissionRequest", 1, tool: approval.tool))
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"]))
        let store = h.restart()
        let restored = try #require(store.sessions["root"]?.attention)
        #expect(restored.detailsUnavailableAfterRestart)

        let sparse = ["tool_name": approval.name, "tool_use_id": "request"]
        store.ingest(h.event("PermissionRequest", 3, tool: sparse))
        #expect(store.sessions["root"]?.attention == restored)

        store.ingest(h.event("PermissionRequest", 4, tool: approval.tool))
        let enriched = try #require(store.sessions["root"]?.attention)
        #expect(enriched.detail == approval.detail)
        #expect(enriched.options == approval.options)
        #expect(enriched.restartDetailsNotice == nil)
        store.ingest(h.event("PostToolUse", 5, tool: sparse))
        #expect(store.sessions["root"]?.attention == nil)
    }

    @Test func aMatchingSpoolCallbackCanRestoreMissingDetailsOnWarmReplay() throws {
        let h = try Harness()
        defer { h.clean() }
        let question = Approval.question
        try h.save(h.event("PreToolUse", 1, tool: question.tool))
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"]))
        let store = h.restart()
        #expect(store.sessions["root"]?.attention?.detailsUnavailableAfterRestart == true)

        try h.save(h.event("PermissionRequest", 3, tool: question.tool))
        store.loadSpool(at: h.spool)
        #expect(store.sessions["root"]?.attention?.detail == question.detail)
        #expect(store.sessions["root"]?.attention?.options == question.options)
        #expect(store.sessions["root"]?.attention?.restartDetailsNotice == nil)
        store.ingest(h.event("PostToolUse", 4, tool: question.tool))
        #expect(store.sessions["root"]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func overlappingQuestionsOnlyUseUnambiguousDetails(ambiguous: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let question = Approval.question
        var next = question.tool
        next["tool_use_id"] = "another-question"
        if !ambiguous {
            next["tool_input"] = ["questions": [["question": "Which suite should run?",
                                                 "options": [["label": "Unit tests"]]]]]
        }
        try h.save(h.event("PreToolUse", 1, tool: question.tool))
        try h.save(h.event("PreToolUse", 2, tool: next))
        var request = next
        if ambiguous { request["tool_use_id"] = nil }
        try h.save(h.event("PermissionRequest", 3, tool: request))

        let store = h.restart()
        let latest = try #require(store.sessions["root"]?.attention)
        #expect(latest.detail == (ambiguous ? nil : "Which suite should run?"))
        #expect(latest.options == (ambiguous ? [] : ["Unit tests"]))
        #expect(latest.detailsUnavailableAfterRestart == ambiguous)

        store.ingest(h.event("PostToolUse", 4, tool: next))
        let older = try #require(store.sessions["root"]?.attention)
        #expect(older.detail == nil)
        #expect(older.options.isEmpty)
        #expect(older.detailsUnavailableAfterRestart)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func restoredQuestionGuidanceUsesTheContainingCodexSession(inPeek: Bool) async throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("SessionStart", 0, worker: nil, tool: ["session_title": "Review fixture changes"]))
        try h.save(h.event("PermissionRequest", 1, tool: Approval.question.tool))
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"]))
        let store = h.restart()
        let history = HistoryStore(preview: [])
        let controller = IslandController(store: store, history: history, codexHooks: fakeCodexHooks())
        let mode: IslandMode = inPeek ? .peek : .expanded
        controller.ui.peekID = inPeek ? "root" : nil
        controller.set(mode, opener: inPeek ? .peek : .click)

        let target = IslandTarget.jump("root")
        let frames = AsyncStream<TargetFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let size = Metrics.panelSize(notch: controller.ui.notch)
        let view = IslandView(store: store, history: history, ui: controller.ui, referenceDate: at(h.time + 3))
            .frame(width: size.width, height: size.height)
            .environment(\.bellhopSnapshot, true)
        let hosting = NSHostingView(rootView: view.onPreferenceChange(TargetFramesKey.self) { targets in
            if let row = targets.first(where: { $0.target == target }) { frames.continuation.yield(row) }
        })
        let panel = IslandPanel(frame: CGRect(origin: .zero, size: size))
        panel.contentView = hosting
        defer { panel.contentView = nil }
        hosting.layoutSubtreeIfNeeded()
        var frameStream = frames.stream.makeAsyncIterator()
        let row = try #require(await frameStream.next()).rect
        let noticePoint = CGPoint(x: row.minX + Metrics.textInset + 20, y: row.maxY - 16)
        let hit = controller.hit(noticePoint)
        #expect(hit == target)
        let action = InteractionPolicy.click(ClickInput(shown: mode, target: hit, clickCount: 1, sinceOpen: nil))
        guard case .perform(let clicked) = action else {
            Issue.record("The restored request's guidance should be inside the session jump target.")
            return
        }

        let jumps = AsyncStream<String>.makeStream()
        controller.runJump = { session, finish in
            jumps.continuation.yield(session.id)
            jumps.continuation.finish()
            finish(nil)
        }
        controller.perform(clicked)
        var jumpStream = jumps.stream.makeAsyncIterator()
        #expect(await jumpStream.next() == "root")
        #expect(controller.ui.mode == .collapsed)
    }

    @Test func anonymousApprovalsRemainMatchedByInputAcrossRestart() throws {
        let h = try Harness()
        defer { h.clean() }
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "first",
                                    "tool_input": ["command": "echo first-fixture"]]
        let second: [String: Any] = ["tool_name": "Bash", "tool_use_id": "second",
                                     "tool_input": ["command": "echo second-fixture"]]
        let firstRequest: [String: Any] = ["tool_name": "Bash",
                                           "tool_input": ["command": "echo first-fixture", "description": "First action"]]
        let secondRequest: [String: Any] = ["tool_name": "Bash",
                                            "tool_input": ["command": "echo second-fixture", "description": "Second action"]]
        try h.save(h.event("PreToolUse", 1, tool: first))
        try h.save(h.event("PreToolUse", 2, tool: second))
        try h.save(h.event("PermissionRequest", 3, tool: firstRequest))
        try h.save(h.event("PostToolUse", 5, tool: second))
        try h.save(h.event("PermissionRequest", 4, tool: secondRequest))
        try h.save(h.event("PreToolUse", 6, tool: ["tool_name": "Read", "tool_use_id": "third"]))

        let store = h.restart()
        #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
        let file = h.spool.appendingPathComponent("worker.json")
        let bytes = try String(contentsOf: file, encoding: .utf8)
        #expect(!bytes.contains("first-fixture"))
        #expect(!bytes.contains("second-fixture"))
        #expect(!bytes.contains("First action"))
        #expect(!bytes.contains("Second action"))

        let completion = h.event("PostToolUse", 7, tool: first)
        store.ingest(completion)
        #expect(store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
        try h.save(completion)
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }

    @Test func singleEnvelopeWorkerSpoolRemainsReadableAndCanBeUpdated() throws {
        let h = try Harness()
        defer { h.clean() }
        let request: [String: Any] = ["tool_name": "Read", "tool_use_id": "read",
                                      "tool_input": ["file_path": "/fixtures/example.txt"]]
        let legacy = h.event("PermissionRequest", 1, tool: request)
        try CodexSpool.write(legacy, to: h.spool.appendingPathComponent("worker.json"))
        #expect(h.restart().sessions["root"]?.attention?.detail == "example.txt")

        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Write", "tool_use_id": "write"]))
        #expect(h.restart().sessions["root"]?.attention?.title == "Allow Read?")
        try h.save(h.event("PostToolUse", 3, tool: ["tool_name": "Read", "tool_use_id": "read"]))
        #expect(h.restart().sessions["root"]?.attention == nil)
    }

    @Test(arguments: ["UserPromptSubmit", "Interrupt"])
    func rootCutoffsKeepOnlyFreshApprovalsWhenWritesAreReordered(barrier: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let old = ["tool_name": "Write", "tool_use_id": "old"]
        let new = ["tool_name": "Read", "tool_use_id": "new"]
        try h.save(h.event("PermissionRequest", 1, tool: old))
        try h.save(h.event("PermissionRequest", 3, tool: new))
        try h.save(h.event("PreToolUse", 4, tool: ["tool_name": "Bash"]))
        try h.save(h.event(barrier, 2, worker: nil))
        try h.save(h.event("PostToolUse", 5, worker: nil))

        let store = h.restart()
        #expect(store.sessions["root"]?.attention?.title == "Allow Read?")
        store.ingest(h.event("PostToolUse", 5, tool: new))
        #expect(store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }

    @Test(arguments: ["SubagentStop", "SessionEnd", "UserPromptSubmit"])
    func workerCutoffClearsPreviousApprovals(terminal: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let old = h.event("PermissionRequest", 1, tool: ["tool_name": "Write", "tool_use_id": "old"])
        try h.save(old)
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Bash"]))
        try h.save(h.event(terminal, 3))
        try h.save(old)
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs.isEmpty == true)

        let turn = terminal == "UserPromptSubmit" ? "turn" : "next"
        let new = ["tool_name": "Read", "tool_use_id": "new"]
        try h.save(h.event("PermissionRequest", 4, turn: turn, tool: new))
        try h.save(h.event("PreToolUse", 5, turn: turn, tool: ["tool_name": "Bash"]))
        try h.save(old)
        let store = h.restart()
        #expect(store.sessions["root"]?.attention?.title == "Allow Read?")
        store.ingest(h.event("PostToolUse", 6, turn: turn, tool: new))
        #expect(store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }

    @Test func newTurnDropsThePreviousApprovalAtATiedTimestamp() throws {
        let h = try Harness()
        defer { h.clean() }
        let new = ["tool_name": "Read", "tool_use_id": "new"]
        try h.save(h.event("PermissionRequest", 1, tool: ["tool_name": "Write", "tool_use_id": "old"]))
        try h.save(h.event("PermissionRequest", 1, turn: "next", tool: new))
        try h.save(h.event("PreToolUse", 2, turn: "next", tool: ["tool_name": "Bash"]))
        let store = h.restart()
        #expect(store.sessions["root"]?.attention?.title == "Allow Read?")
        store.ingest(h.event("PostToolUse", 3, turn: "next", tool: new))
        #expect(store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }
}
