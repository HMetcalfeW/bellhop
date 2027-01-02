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
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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

        /// `watching` is when the new store starts to watch, as an event offset.
        func restart(watching: Double? = nil) -> SessionStore {
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            store.codexHome = home
            if let watching {
                let start = time + watching
                store.clock = { t0.addingTimeInterval(start) }
            }
            store.loadSpool(at: spool)
            return store
        }

        func rollout(for worker: String, filenamePrefix: String = "rollout") throws -> URL {
            let sessions = home.appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let file = sessions.appendingPathComponent("\(filenamePrefix)-\(worker).jsonl")
            let header: [String: Any] = ["type": "session_meta",
                                         "payload": ["id": worker, "session_id": "root", "parent_thread_id": "root"]]
            var bytes = try JSONSerialization.data(withJSONObject: header)
            bytes.append(UInt8(ascii: "\n"))
            try bytes.write(to: file)
            return file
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

    @Test func legacyThreadProgressAndTaggedWorkerCompletionsStayIndependent() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        func send(_ name: String, _ offset: Double, _ fields: [String: Any], worker: String? = nil) {
            var payload = fields
            payload["agent_id"] = worker
            store.ingest(agentEnvelope(name, session: codexSessionID, agent: "codex", ts: h.time + offset, extra: payload))
        }

        send("SessionStart", 0, ["transcript_path": codexMainThread])
        send("PermissionRequest", 1, codexRequest("make root"))
        send("PermissionRequest", 2, codexRequest("make legacy", thread: codexWorkerThread))
        let tagged = codexTool("make tagged", id: "tagged-call", thread: codexOtherWorker)
        send("PermissionRequest", 3, tagged, worker: "tagged")
        #expect(store.sessions[codexSessionID]?.attention?.detail == "make legacy")
        #expect(store.sessions[codexSessionID]?.waitingSubagentIDs.contains("tagged") == true)

        send("PreToolUse", 4, codexTool("make next-root", id: "next-root"))
        send("PreToolUse", 5, codexTool("make next-tagged", id: "next-tagged", thread: codexOtherWorker),
             worker: "tagged")
        #expect(store.sessions[codexSessionID]?.attention?.detail == "make legacy")

        send("PreToolUse", 6, codexTool("make next-legacy", id: "next-legacy", thread: codexWorkerThread))
        #expect(store.sessions[codexSessionID]?.attentionFrom == "tagged")
        #expect(store.sessions[codexSessionID]?.attention?.detail == "make tagged")
        send("PostToolUse", 7, tagged, worker: "tagged")
        #expect(store.sessions[codexSessionID]?.attention == nil)
    }

    enum LegacyProgress: CaseIterable {
        case sameThread, sameCall, sameTimestamp, otherPath, missingPath, tagged
    }

    @Test(arguments: LegacyProgress.allCases, [false, true])
    func verifiedLegacyWorkerProgressNeedsLaterSameThreadEvidence(progress: LegacyProgress, reverse: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "11111111-1111-1111-1111-111111111111"
        let path = try h.rollout(for: worker).path
        let request = h.event("PermissionRequest", 1, worker: nil,
                              tool: ["tool_name": "Bash", "tool_use_id": "asked", "transcript_path": path])
        var next: [String: Any] = ["tool_name": "Read", "tool_use_id": "later", "transcript_path": path]
        if progress == .sameCall {
            next["tool_name"] = "Bash"
            next["tool_use_id"] = "asked"
        }
        if progress == .otherPath { next["transcript_path"] = try h.rollout(for: worker, filenamePrefix: "rollout-other").path }
        if progress == .missingPath { next["transcript_path"] = nil }
        let advance = h.event("PreToolUse", progress == .sameTimestamp ? 1 : 2,
                              worker: progress == .tagged ? worker : nil, tool: next)
        let live = h.restart()
        let clears = progress == .sameThread
        let expected: Set<String> = clears ? [] : [worker]
        if reverse {
            live.ingest(advance)
            live.ingest(request)
            try h.save(advance)
            try h.save(request)
        } else {
            live.ingest(request)
            try h.save(request)
            #expect(live.sessions["root"]?.waitingSubagentIDs == [worker])
            let warm = h.restart()
            live.ingest(advance)
            live.loadSpool(at: h.spool)
            #expect(live.sessions["root"]?.waitingSubagentIDs == expected)
            try h.save(advance)
            warm.loadSpool(at: h.spool)
            #expect(warm.sessions["root"]?.waitingSubagentIDs == expected)
        }
        #expect(live.sessions["root"]?.waitingSubagentIDs == expected)
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs == expected)
    }

    @Test func oldCanonicalWorkerApprovalIsKeptWithoutOriginalThreadProvenance() throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "11111111-1111-1111-1111-111111111111"
        let path = try h.rollout(for: worker).path
        var old = h.event("PermissionRequest", 1, worker: worker,
                          tool: ["tool_name": "Bash", "tool_use_id": "asked", "transcript_path": path])
        old["codex_spooled_worker"] = worker
        try CodexSpool.write(old, to: h.spool.appendingPathComponent("\(worker).json"))

        let live = h.restart()
        let advance = h.event("PreToolUse", 2, worker: nil, tool: ["tool_name": "Read", "transcript_path": path])
        live.ingest(advance)
        try h.save(advance)
        #expect(live.sessions["root"]?.waitingSubagentIDs == [worker])
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs == [worker])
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
        #expect(session.hasOnlyCodexWorkerPermissions == (approval == .permission))
        #expect(attention.detail == nil)
        #expect(attention.options.isEmpty)
        #expect(attention.restartDetailsNotice == "Details unavailable after restart. Jump to Codex.")
        #expect(SessionReadout.detailLines(for: session).contains(
            .init(label: "Request", text: "Details unavailable after restart. Jump to Codex.")))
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

    @MainActor @Test(arguments: [false, true])
    func restoredQuestionGuidanceUsesTheContainingCodexSession(inPeek: Bool) async throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("SessionStart", 0, worker: nil, tool: ["session_title": "Review fixture changes"]))
        try h.save(h.event("PermissionRequest", 1, tool: Approval.question.tool))
        try h.save(h.event("PreToolUse", 2, tool: ["tool_name": "Read", "tool_use_id": "other"]))
        let store = h.restart()
        let history = HistoryStore(preview: [])
        let controller = IslandController(store: store, history: history, codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        let mode: IslandMode = inPeek ? .peek : .expanded
        controller.ui.peekID = inPeek ? "root" : nil
        controller.set(mode, opener: inPeek ? .peek : .click)

        let target = IslandTarget.jump("root")
        let size = Metrics.panelSize(notch: controller.ui.notch)
        let view = IslandView(store: store, history: history, ui: controller.ui, referenceDate: at(h.time + 3))
            .frame(width: size.width, height: size.height)
            .environment(\.bellhopSnapshot, true)
        let hosting = NSHostingView(rootView: view)
        let panel = IslandPanel(frame: CGRect(origin: .zero, size: size))
        panel.contentView = hosting
        defer { panel.contentView = nil }
        hosting.layoutSubtreeIfNeeded()
        try await mainActorWait { controller.ui.targets.contains { $0.target == target } }
        let row = try #require(controller.ui.targets.first { $0.target == target }).rect
        let noticePoint = CGPoint(x: row.minX + Metrics.textInset + 20, y: row.maxY - 16)
        let hit = controller.hit(noticePoint)
        #expect(hit == target)
        let action = InteractionPolicy.click(ClickInput(shown: mode, target: hit, clickCount: 1, sinceOpen: nil))
        guard case .perform(let clicked) = action else {
            Issue.record("The restored request's guidance should be inside the session jump target.")
            return
        }

        var jumped: [String] = []
        controller.runJump = { session, finish in
            jumped.append(session.id)
            finish(nil)
        }
        controller.perform(clicked)
        try await mainActorWait { !jumped.isEmpty }
        #expect(jumped == ["root"])
        #expect(controller.ui.mode == .collapsed)
    }

    private func shell(_ id: String?, _ command: String = "git fetch", escalated: Bool = false) -> [String: Any] {
        var input: [String: Any] = ["command": command]
        if escalated { input["sandbox_permissions"] = "require_escalated" }
        var fields: [String: Any] = ["tool_name": "Bash", "tool_input": input]
        fields["tool_use_id"] = id
        return fields
    }

    private func orders<Element>(of items: [Element]) -> [[Element]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { index -> [[Element]] in
            var rest = items
            let first = rest.remove(at: index)
            return orders(of: rest).map { [first] + $0 }
        }
    }

    @Test(arguments: [false, true])
    func aCompletionWhoseStartWasNeverSeenClearsOnlyItsOwnRequest(restarted: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let live = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        live.codexHome = h.home
        live.ingest(h.event("SessionStart", 0, worker: nil))
        func deliver(_ envelope: [String: Any]) throws { restarted ? try h.save(envelope) : live.ingest(envelope) }
        func waiting() -> Set<String>? { (restarted ? h.restart() : live).sessions["root"]?.waitingSubagentIDs }

        try deliver(h.event("PermissionRequest", 2, tool: shell(nil, escalated: true)))
        try deliver(h.event("PostToolUse", 3, tool: shell("other", "git status")))
        #expect(waiting() == ["worker"])
        try deliver(h.event("PostToolUse", 4, tool: shell("own")))
        #expect(waiting() == [])
    }

    /// A hook installed twice reports one completion twice, and only the first finds the call's start.
    @Test(arguments: [false, true])
    func aRepeatedCompletionStillCannotClearARequestOlderThanItsCall(restarted: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let live = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        live.codexHome = h.home
        live.ingest(h.event("SessionStart", 0, worker: nil))
        func deliver(_ envelope: [String: Any]) throws { restarted ? try h.save(envelope) : live.ingest(envelope) }
        func waiting() -> Set<String>? { (restarted ? h.restart() : live).sessions["root"]?.waitingSubagentIDs }

        try deliver(h.event("PermissionRequest", 2, tool: shell(nil, escalated: true)))
        try deliver(h.event("PreToolUse", 3, tool: shell("later")))
        try deliver(h.event("PostToolUse", 4, tool: shell("later")))
        #expect(waiting() == ["worker"])
        try deliver(h.event("PostToolUse", 4.5, tool: shell("later")))
        #expect(waiting() == ["worker"])
    }

    /// Launch reads the spool, then reads it again once the socket is bound: a call that ran in
    /// between must leave the older request as it was, not drop it and recover it without its command.
    @Test func rereadingTheSpoolLeavesARequestOlderThanANewlyFinishedCallAlone() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("PermissionRequest", 2, tool: shell(nil, escalated: true)))
        let store = h.restart()
        let before = try #require(store.sessions["root"]).briefRequests
        #expect(before.count == 1)
        #expect(store.sessions["root"]?.attention?.detail == "git fetch")

        try h.save(h.event("PreToolUse", 3, tool: shell("later")))
        try h.save(h.event("PostToolUse", 4, tool: shell("later")))
        store.loadSpool(at: h.spool)

        #expect(store.sessions["root"]?.attention?.detail == "git fetch")
        #expect(store.sessions["root"]?.briefRequests == before)
    }

    /// Hooks are separate processes, so arrival order must not decide which request is shown. Left out are
    /// the orders where the second request to arrive finds too few known starts to be remembered.
    @Test(arguments: [false, true])
    func twoIdenticalEscalatedCallsShowTheSameRequestsWheneverTheirStartsArrive(restarted: Bool) throws {
        let held = orders(of: ["A", "B", "first", "read", "repeat"]).filter { order in
            func place(_ name: String) -> Int { order.firstIndex(of: name) ?? order.endIndex }
            return place("first") < place("repeat")
                ? min(place("A"), place("B")) < place("repeat")
                : max(place("A"), place("B")) < place("first")
        }
        #expect(held.count == 80)
        for order in held {
            let h = try Harness()
            defer { h.clean() }
            let live = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            live.codexHome = h.home
            live.ingest(h.event("SessionStart", 0, worker: nil))
            func deliver(_ envelope: [String: Any]) throws { restarted ? try h.save(envelope) : live.ingest(envelope) }
            func shown() throws -> String {
                let root = try #require((restarted ? h.restart() : live).sessions["root"])
                let times = root.briefRequests.map { (($0.at.timeIntervalSince(t0) - h.time) * 10).rounded() / 10 }
                return "\(root.attentionFrom ?? "-") \(root.attention?.title ?? "-") \(times.sorted())"
            }
            let events = [
                "A": h.event("PreToolUse", 1, tool: shell("A")),
                "B": h.event("PreToolUse", 2, tool: shell("B")),
                "first": h.event("PermissionRequest", 3, tool: shell(nil, escalated: true)),
                "read": h.event("PermissionRequest", 3.5, worker: "other",
                                tool: ["tool_name": "Read", "tool_use_id": "read"]),
                "repeat": h.event("PermissionRequest", 4, tool: shell(nil, escalated: true))
            ]
            for name in order { try deliver(try #require(events[name])) }

            // Only the newest request of each worker shows, so completing a call uncovers the older one.
            var states = [try shown()]
            try deliver(h.event("PostToolUse", 5, tool: shell("A")))
            states.append(try shown())
            try deliver(h.event("PostToolUse", 6, tool: shell("B")))
            states.append(try shown())
            #expect(states == ["worker Allow Bash? [3.5, 4.0]", "other Allow Read? [3.0, 3.5]",
                               "other Allow Read? [3.5]"], "\(order)")
        }
    }

    @Test(arguments: [1, 2])
    func oneEscalatedCallsRepeatedRequestStaysOneHoweverItsStartArrives(starts: Int) {
        let call = AttentionTool(shell("own"))
        let request = AttentionTool(shell(nil, escalated: true), isRequest: true, codexWorker: true)
        for order in orders(of: ["first", "repeat"] + Array(repeating: "start", count: starts)) {
            var requests = ToolAttentionRequests<WorkerAttentionKind>()
            for step in order {
                let isStart = step == "start"
                _ = requests.apply(isStart ? "PreToolUse" : "PermissionRequest", tool: isStart ? call : request,
                                   attention: isStart ? nil : .permission, from: "worker",
                                   at: at(isStart ? 1 : step == "first" ? 3 : 4))
            }
            #expect(requests.pending.count == 1, "\(order)")
            _ = requests.apply("PostToolUse", tool: call, attention: nil, from: "worker", at: at(5))
            #expect(requests.pending.isEmpty, "\(order)")
        }
    }

    /// A worker ran one command twice and asked once, so either call may own the request. The first finished
    /// before it was asked, so it cannot, however late its completion arrives.
    @Test(arguments: [false, true])
    func aCallThatFinishedBeforeARequestCannotKeepItOpen(restarted: Bool) throws {
        let all = orders(of: ["one", "oneDone", "two", "ask", "twoDone"])
        let unfinished = orders(of: ["one", "oneDone", "two", "ask"])
        #expect(all.count == 120 && unfinished.count == 24)
        for order in all + unfinished {
            let h = try Harness()
            defer { h.clean() }
            let live = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            live.codexHome = h.home
            live.ingest(h.event("SessionStart", 0, worker: nil))
            func deliver(_ envelope: [String: Any]) throws { restarted ? try h.save(envelope) : live.ingest(envelope) }
            func open() throws -> Int {
                try #require((restarted ? h.restart() : live).sessions["root"]).briefRequests.count
            }
            let events = [
                "one": h.event("PreToolUse", 1, tool: shell("one")),
                "oneDone": h.event("PostToolUse", 2, tool: shell("one")),
                "two": h.event("PreToolUse", 3, tool: shell("two")),
                "ask": h.event("PermissionRequest", 4, tool: shell(nil, escalated: true)),
                "twoDone": h.event("PostToolUse", 5, tool: shell("two"))
            ]
            for name in order { try deliver(try #require(events[name])) }
            if !order.contains("twoDone") {
                #expect(try open() == 1, "\(order)")
                try deliver(try #require(events["twoDone"]))
            }
            #expect(try open() == 0, "\(order)")
        }
    }

    enum SameCommandStart: CaseIterable {
        case anotherCall, ownCallDeliveredLate, ownCallReportedAgain
    }

    enum PathOnlyDelivery: CaseIterable {
        case live, restarted, unreadRollout
    }

    /// A worker with no `agent_id` is known by its rollout path, whether or not the rollout can be read.
    @Test(arguments: SameCommandStart.allCases, PathOnlyDelivery.allCases)
    func aPathOnlyWorkersEscalationIsNotKeptByAnotherCallOfItsCommand(start: SameCommandStart,
                                                                      delivery: PathOnlyDelivery) throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "11111111-1111-1111-1111-111111111111"
        let path = try delivery == .unreadRollout ? codexWorkerThread : h.rollout(for: worker).path
        let waiter = delivery == .unreadRollout ? path : worker
        let live = h.restart()
        func deliver(_ name: String, _ offset: Double, _ tool: [String: Any]) throws {
            var fields = tool
            fields["transcript_path"] = path
            let envelope = h.event(name, offset, worker: nil, tool: fields)
            delivery == .restarted ? try h.save(envelope) : live.ingest(envelope)
        }
        func waiting() -> Set<String>? {
            (delivery == .restarted ? h.restart() : live).sessions["root"]?.waitingSubagentIDs
        }
        let call = shell(start == .anotherCall ? "later" : "own")

        if start == .ownCallReportedAgain { try deliver("PreToolUse", 1, call) }
        try deliver("PermissionRequest", 2, shell(nil, escalated: true))
        #expect(waiting() == [waiter])
        try deliver("PreToolUse", start == .ownCallDeliveredLate ? 1 : 3, call)
        #expect(waiting() == (start == .anotherCall ? [] : [waiter]))
        try deliver("PostToolUse", 4, call)
        #expect(waiting() == [])
    }

    /// Only a worker's escalated request is matched to a completion that reports the command alone.
    @Test func anEscalatedRequestFromTheMainSessionOutlastsItsCommandOnlyCompletion() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        store.ingest(h.event("SessionStart", 0, worker: nil))
        store.ingest(h.event("PreToolUse", 1, worker: nil, tool: shell("own")))
        store.ingest(h.event("PermissionRequest", 2, worker: nil, tool: shell(nil, escalated: true)))
        store.ingest(h.event("PostToolUse", 3, worker: nil, tool: shell("own")))
        #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
        store.ingest(h.event("Stop", 4, worker: nil))
        #expect(store.sessions["root"]?.attention == nil)
    }

    @Test func workerAttentionSnapshotsKeepSoundEvidenceInMemory() throws {
        var requests = ToolAttentionRequests<WorkerAttentionKind>()
        requests.trackNotificationSoundClears(true)
        requests.pending = [
            PendingAttention(agentID: nil, attention: .permission, at: at(2), openedLive: true, soundClaim: UUID()),
        ]

        let data = try JSONEncoder().encode(requests)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pending = try #require((fields["pending"] as? [[String: Any]])?.first)
        #expect(fields["notificationSoundEvidence"] == nil)
        #expect(Set(pending.keys) == ["attention", "at"])

        let decoded = try JSONDecoder().decode(ToolAttentionRequests<WorkerAttentionKind>.self, from: data)
        let request = try #require(decoded.pending.first)
        #expect(request.attention == .permission)
        #expect(!request.openedLive)
        #expect(request.soundClaim == nil)
    }

    @Test func workerStateSavedWithoutTheNewerKeysStillLoadsItsRequest() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("PreToolUse", 1, tool: shell("first")))
        try h.save(h.event("PermissionRequest", 2, tool: shell(nil, escalated: true)))
        try h.save(h.event("PermissionRequest", 2.5, tool: shell(nil, escalated: true)))
        try h.save(h.event("PreToolUse", 3, tool: shell("second", "ls")))
        try h.save(h.event("PostToolUse", 4, tool: shell("second", "ls")))
        let file = h.spool.appendingPathComponent("worker.json")
        let newer: Set<String> = ["escalatedBashDigest", "startedAt", "repeatedAt"]
        let saved = try String(contentsOf: file, encoding: .utf8)
        for key in newer { #expect(saved.contains("\"\(key)\""), "the fixture never wrote \(key)") }

        func strip(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.filter { !newer.contains($0.key) }.mapValues(strip) }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }
        let older = strip(try JSONSerialization.jsonObject(with: Data(saved.utf8)))
        try JSONSerialization.data(withJSONObject: older).write(to: file)

        let restored = try #require(h.restart().sessions["root"])
        #expect(restored.waitingSubagentIDs == ["worker"])
        #expect(restored.attention?.title == "Allow Bash?")
        try h.save(h.event("SubagentStop", 5))
        #expect(h.restart().sessions["root"]?.waitingSubagentIDs == [])
    }

    private func ask(_ text: String) -> [String: Any] {
        ["tool_name": "AskUserQuestion", "tool_use_id": "ask-\(text)",
         "tool_input": ["questions": [["question": text]]]]
    }

    @Test func aCodexWorkersQuestionIsAnOpenQuestionAndFindsWithIsQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        store.ingest(h.event("PermissionRequest", 1, tool: ask("Which fixture?")))
        let root = try #require(store.sessions["root"])
        #expect(root.attention?.kind == .question && root.attentionFrom == "worker")
        #expect(root.openQuestions?.count == 1)
        #expect(root.openQuestions?.preview == "Which fixture?")
        #expect(SessionMatch.find("is:question ", live: [root], history: []).map(\.target) == [.jump("root")])
    }

    @Test(arguments: [false, true])
    func liveHumanPromptPromotesPendingWorkerReviewWithoutChangingPhase(fromWorker: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        store.ingest(h.event("SessionStart", 0, worker: nil))
        store.ingest(h.event("PermissionRequest", 1, tool: Approval.permission.tool))
        let pending = try #require(store.sessions["root"])
        try #require(pending.hasOnlyCodexWorkerPermissions)

        var macAlerts: [AgentSession] = []
        var sharedTransitions: [Phase] = []
        store.onWorkerReviewEscalation = { macAlerts.append($0) }
        store.onTransition = { session, _ in sharedTransitions.append(session.phase) }
        let worker = fromWorker ? "sibling" : nil
        let question = ask("Which fixture?")
        store.ingest(h.event("PermissionRequest", 3, worker: worker, tool: question))
        store.ingest(h.event("PermissionRequest", 4, worker: worker, tool: question))

        let shown = try #require(macAlerts.first)
        #expect(macAlerts.count == 1)
        #expect(sharedTransitions.isEmpty)
        #expect(shown.phase == .attention && shown.phaseSince == pending.phaseSince)
        #expect(shown.peekAlertSince == t0.addingTimeInterval(h.time + 3))
        #expect(store.sessions["root"]?.peekAlertSince == shown.peekAlertSince)
        #expect(PeekPriority.of(session: shown, localWaiting: []) == .sessionAttention)
        #expect(DecisionPeekContent(shown, localWaiting: [])?.kind == "Question")
        let laterSeries = pending.phaseSince.addingTimeInterval(1)
        #expect(PeekPolicy.freshAlerts(in: [shown], since: laterSeries, excluding: "other").map(\.id) == ["root"])
    }

    /// A thread with no `agent_id` and no readable rollout is told apart by its path alone.
    @Test func anUnidentifiedWorkersQuestionPromotesPendingWorkerReviewOnce() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        store.ingest(h.event("SessionStart", 0, worker: nil))
        store.ingest(h.event("PermissionRequest", 1, tool: Approval.permission.tool))
        try #require(store.sessions["root"]?.hasOnlyCodexWorkerPermissions == true)

        var escalated: [String] = []
        var sharedTransitions = 0
        store.onWorkerReviewEscalation = { escalated.append($0.id) }
        store.onTransition = { _, _ in sharedTransitions += 1 }
        var question = ask("Which fixture?")
        question["transcript_path"] = codexWorkerThread
        store.ingest(h.event("PermissionRequest", 3, worker: nil, tool: question))

        #expect(escalated == ["root"])
        #expect(sharedTransitions == 0)
        #expect(store.sessions["root"]?.hasOnlyCodexWorkerPermissions == false)

        store.ingest(h.event("PermissionRequest", 4, worker: nil, tool: question))
        #expect(escalated == ["root"])
    }

    /// The request was made before the session's newest event, and the phase is already `.attention`.
    @Test func aLateMainSessionRequestPromotesPendingWorkerReviewOnce() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        store.ingest(h.event("SessionStart", 0, worker: nil))
        store.ingest(h.event("PermissionRequest", 1, tool: Approval.permission.tool))
        store.ingest(h.event("PreToolUse", 5, worker: nil, tool: ["tool_name": "Read", "tool_use_id": "newest"]))
        try #require(store.sessions["root"]?.hasOnlyCodexWorkerPermissions == true)
        try #require(store.sessions["root"]?.updatedAt == t0.addingTimeInterval(h.time + 5))

        var escalated: [String] = []
        var sharedTransitions = 0
        store.onWorkerReviewEscalation = { escalated.append($0.id) }
        store.onTransition = { _, _ in sharedTransitions += 1 }
        store.ingest(h.event("PreToolUse", 2, worker: nil, tool: ["tool_name": "Read", "tool_use_id": "older"]))
        #expect(escalated.isEmpty, "a late event that asks nothing")

        let question = ask("Which fixture?")
        store.ingest(h.event("PermissionRequest", 3, worker: nil, tool: question))

        #expect(escalated == ["root"])
        #expect(sharedTransitions == 0)
        #expect(store.sessions["root"]?.peekAlertSince == t0.addingTimeInterval(h.time + 3))

        store.ingest(h.event("PermissionRequest", 4, worker: nil, tool: question))
        #expect(escalated == ["root"])
    }

    @Test func aCodexWorkersPermissionIsNotAnOpenQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        store.ingest(h.event("PermissionRequest", 1, tool: Approval.permission.tool))
        let root = try #require(store.sessions["root"])
        #expect(root.waitingSubagentIDs == ["worker"])
        #expect(root.openQuestions == nil)
        #expect(SessionMatch.find("is:question ", live: [root], history: []).isEmpty)
    }

    @Test(arguments: ["PostToolUse", "SubagentStop"])
    func anAnsweredOrEndedCodexWorkerQuestionLeavesTheCount(closing: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        let question = ask("Which fixture?")
        store.ingest(h.event("PermissionRequest", 1, tool: question))
        try #require(store.sessions["root"]?.openQuestions?.count == 1)
        store.ingest(h.event(closing, 2, tool: closing == "PostToolUse" ? question : [:]))
        #expect(store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
        #expect(store.sessions["root"]?.openQuestions == nil)
    }

    @Test func everyCodexWorkersQuestionCountsOldestFirstAndANewerPermissionDoesNotHideThem() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        store.ingest(h.event("PermissionRequest", 1, worker: "first", turn: "t1", tool: ask("Older question?")))
        store.ingest(h.event("PermissionRequest", 2, worker: "second", turn: "t2", tool: ask("Newer question?")))
        store.ingest(h.event("PermissionRequest", 3, worker: "third", turn: "t3", tool: Approval.permission.tool))
        let root = try #require(store.sessions["root"])
        #expect(root.attention?.kind == .permission)
        #expect(!root.hasOnlyCodexWorkerPermissions)
        #expect(root.waitingSubagentIDs == ["first", "second", "third"])
        let open = try #require(root.openQuestions)
        #expect(open.count == 2)
        #expect(open.preview == "Older question?")
        #expect(open.since == root.subagents.first { $0.id == "first" }?.lastSeenAt)

        store.ingest(h.event("PostToolUse", 4, worker: "first", turn: "t1", tool: ask("Older question?")))
        #expect(store.sessions["root"]?.openQuestions?.count == 1)
        #expect(store.sessions["root"]?.openQuestions?.preview == "Newer question?")
    }

    @Test func anOlderPlanFromTheSameWorkerKeepsItsPromptStatus() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        var plan = Approval.plan.tool
        plan["tool_use_id"] = "plan"
        let events = [h.event("PermissionRequest", 1, tool: plan),
                      h.event("PermissionRequest", 2, tool: Approval.permission.tool)]
        for event in events {
            store.ingest(event)
            try h.save(event)
        }
        for current in [store, h.restart()] {
            let root = try #require(current.sessions["root"])
            #expect(root.attention?.kind == .permission)
            #expect(!root.hasOnlyCodexWorkerPermissions)
        }

        let finishedPlan = h.event("PostToolUse", 3, tool: plan)
        store.ingest(finishedPlan)
        try h.save(finishedPlan)
        #expect(store.sessions["root"]?.hasOnlyCodexWorkerPermissions == true)
        #expect(h.restart().sessions["root"]?.hasOnlyCodexWorkerPermissions == true)
    }

    @Test func aWorkerPermissionDoesNotOverrideTheMainTurnError() throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        store.ingest(h.event("PermissionRequest", 1, tool: Approval.permission.tool))
        var root = try #require(store.sessions["root"])
        #expect(root.hasOnlyCodexWorkerPermissions)
        root.setPhase(.error, at: root.updatedAt)
        #expect(root.phase == .attention)
        #expect(root.basePhase == .error)
        #expect(!root.hasOnlyCodexWorkerPermissions)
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

    @Test(arguments: [false, true], ["PostToolUse", "PostToolUseFailure"])
    func escalatedWorkerBashApprovalClearsOnItsOwnCompletion(lateRequest: Bool, completion: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        let tool: [String: Any] = ["tool_name": "Bash", "tool_use_id": "exec",
                                   "tool_input": ["command": "echo fixture-approval"]]
        let permission: [String: Any] = ["tool_name": "Bash", "permission_mode": "default",
                                         "tool_input": ["command": "echo fixture-approval",
                                                        "description": "Run the fixture?",
                                                        "sandbox_permissions": "require_escalated"]]
        func send(_ event: [String: Any]) throws {
            store.ingest(event)
            try h.save(event)
        }
        try send(h.event("PreToolUse", 1, tool: tool))
        let request = h.event("PermissionRequest", 2, tool: permission)
        if !lateRequest {
            try send(request)
            #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
        }
        try send(h.event("PermissionRequest", 3, worker: "sibling", tool: permission))
        try send(h.event(completion, 4, tool: tool))
        if lateRequest { try send(request) }

        for current in [store, h.restart()] {
            let root = try #require(current.sessions["root"])
            #expect(root.waitingSubagentIDs == ["sibling"])
            #expect(root.attentionFrom == "sibling")
            #expect(root.subagents.contains { $0.id == "worker" && $0.holds })
        }
        try send(h.event(completion, 5, worker: "sibling", tool: tool))
        #expect(store.sessions["root"]?.phase == .working)
        #expect(h.restart().sessions["root"]?.phase == .working)
    }

    enum SameCommandDelivery: CaseIterable {
        case bothStartsFirst, firstStartLate, secondStartLate, duplicateRequest
    }

    @Test(arguments: SameCommandDelivery.allCases)
    func sameCommandEscalationsWaitForBothCallsToComplete(delivery: SameCommandDelivery) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "first",
                                    "tool_input": ["command": "echo same-fixture"]]
        var second = first
        second["tool_use_id"] = "second"
        let permission: [String: Any] = ["tool_name": "Bash", "permission_mode": "default",
                                         "tool_input": ["command": "echo same-fixture",
                                                        "description": "Run the fixture?",
                                                        "sandbox_permissions": "require_escalated"]]
        let firstStart = h.event("PreToolUse", 1, tool: first)
        let secondStart = h.event("PreToolUse", delivery == .bothStartsFirst ? 2 : 3, tool: second)
        let firstRequest = h.event("PermissionRequest", delivery == .bothStartsFirst ? 3 : 2, tool: permission)
        let secondRequest = h.event("PermissionRequest", 4, tool: permission)
        let startsAndRequests: [[String: Any]]
        switch delivery {
        case .bothStartsFirst: startsAndRequests = [firstStart, secondStart, firstRequest, secondRequest]
        case .firstStartLate: startsAndRequests = [firstRequest, secondStart, secondRequest, firstStart]
        case .secondStartLate: startsAndRequests = [firstStart, firstRequest, secondRequest, secondStart]
        case .duplicateRequest: startsAndRequests = [firstStart, firstRequest, secondRequest]
        }
        let events = startsAndRequests + [h.event("PostToolUse", 5, tool: first)]
        var restartedBeforeLateStart: SessionStore?
        for (index, event) in events.enumerated() {
            let priorBrief = store.sessions["root"]?.briefRequests
            store.ingest(event)
            restartedBeforeLateStart?.ingest(event)
            try h.save(event)
            if index == 2, delivery == .secondStartLate || delivery == .duplicateRequest {
                #expect(store.sessions["root"]?.briefRequests == priorBrief)
            }
            if delivery == .secondStartLate, index == 2 { restartedBeforeLateStart = h.restart() }
        }
        let expected = delivery == .duplicateRequest ? Set<String>() : ["worker"]
        let liveStores = [store, restartedBeforeLateStart].compactMap { $0 }
        for current in liveStores + [h.restart()] {
            #expect(current.sessions["root"]?.waitingSubagentIDs == expected)
        }

        guard delivery != .duplicateRequest else { return }
        let finished = h.event("PostToolUse", 6, tool: second)
        for current in liveStores { current.ingest(finished) }
        try h.save(finished)
        for current in liveStores + [h.restart()] {
            #expect(current.sessions["root"]?.phase == .working)
        }
    }

    enum EscalationDelivery: CaseIterable {
        case inOrder, startAfterRequest, startAfterOtherCompletion, requestAfterOtherCompletion
    }

    @Test(arguments: EscalationDelivery.allCases)
    func laterCallWithTheSameCommandCannotClearAnEarlierEscalation(delivery: EscalationDelivery) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = h.restart()
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "first",
                                    "tool_input": ["command": "echo same-fixture"]]
        var second = first
        second["tool_use_id"] = "second"
        let permission: [String: Any] = ["tool_name": "Bash", "permission_mode": "default",
                                         "tool_input": ["command": "echo same-fixture",
                                                        "sandbox_permissions": "require_escalated"]]
        let start = h.event("PreToolUse", 1, tool: first)
        let request = h.event("PermissionRequest", 2, tool: permission)
        let laterCall = [h.event("PreToolUse", 3, tool: second), h.event("PostToolUse", 4, tool: second)]
        let events: [[String: Any]]
        switch delivery {
        case .inOrder: events = [start, request] + laterCall
        case .startAfterRequest: events = [request, start] + laterCall
        case .startAfterOtherCompletion: events = [request] + laterCall + [start]
        case .requestAfterOtherCompletion: events = laterCall + [request, start]
        }
        for (index, event) in events.enumerated() {
            store.ingest(event)
            try h.save(event)
            if index >= 2 {
                #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
                #expect(h.restart().sessions["root"]?.attention?.title == "Allow Bash?")
            }
        }

        let finished = h.event("PostToolUse", 5, tool: first)
        store.ingest(finished)
        try h.save(finished)
        #expect(store.sessions["root"]?.phase == .working)
        #expect(h.restart().sessions["root"]?.phase == .working)
    }

    @Test func restoredEscalationDoesNotBorrowInputFromAnotherBashCall() throws {
        let h = try Harness()
        defer { h.clean() }
        let command = "echo fixture-approval"
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "first", "tool_input": ["command": command]]
        var second = first
        second["tool_use_id"] = "second"
        let permission: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command,
                                                                           "sandbox_permissions": "require_escalated"]]
        try h.save(h.event("PreToolUse", 1, tool: first))
        try h.save(h.event("PermissionRequest", 2, tool: permission))
        #expect(h.restart().sessions["root"]?.attention?.detail == command)

        try h.save(h.event("PreToolUse", 3, tool: second))
        let restored = try #require(h.restart().sessions["root"]?.attention)
        #expect(restored.kind == .permission)
        #expect(restored.detail == nil)
        #expect(restored.detailsUnavailableAfterRestart)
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

    @Test(arguments: ["UserPromptSubmit", "Interrupt", "StopFailure"])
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

    @Test func aWorkerShapedRootStopFailureCannotWriteAHostCutoff() throws {
        let h = try Harness()
        defer { h.clean() }
        let failure = h.event("StopFailure", 2, worker: nil, tool: ["transcript_path": codexWorkerThread])
        #expect(CodexRootSpool.interruptCutoff(in: failure) == nil)
        try h.save(failure)
        let file = h.spool.appendingPathComponent("root.json")
        let root = try #require(CodexSpool.read(file))
        #expect(CodexSpool.timestamp(root) == at(h.time))
        #expect(CodexRootSpool.interruptCutoff(in: root) == nil)
    }

    @Test(arguments: ["SubagentStop", "SessionEnd", "UserPromptSubmit", "Interrupt", "Stop"])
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

    private final class Jobs {
        private var pending: [() -> Void] = []
        var count: Int { pending.count }
        func add(_ task: @escaping () -> Void) { pending.append(task) }
        func runFirst() { pending.removeFirst()() }
        func drain() { while !pending.isEmpty { runFirst() } }
    }

    private func spawnedRollout(_ home: URL, _ worker: String) throws -> URL {
        let file = home.appendingPathComponent("sessions/rollout-\(worker).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": [
            "id": worker, "source": ["subagent": ["thread_spawn": ["parent_thread_id": "root"]]]]])
        bytes.append(UInt8(ascii: "\n"))
        try bytes.write(to: file)
        return file
    }

    @Test(arguments: [false, true])
    func aVerifiedWorkersApprovalFiledByItsPathFollowsItAndClears(nextTurn: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        let file = try spawnedRollout(h.home, "30303030-3030-3030-3030-303030303030")
        let request: [String: Any] = ["transcript_path": file.path, "tool_name": "Bash", "tool_use_id": "b",
                                      "tool_input": ["command": "make"]]
        func send(_ name: String, _ offset: Double, _ fields: [String: Any]) {
            store.ingest(agentEnvelope(name, session: "root", agent: "codex", ts: h.time + offset, extra: fields))
        }
        send("SessionStart", 0, [:])
        send("PreToolUse", 1, ["transcript_path": file.path, "tool_name": "Read", "tool_use_id": "r"])
        #expect(store.sessions["root"]?.subagents.map(\.id) == ["30303030-3030-3030-3030-303030303030"])

        // One read fails, so the request is filed under the path.
        let header = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        send("PermissionRequest", 2, request)
        store.prune(now: Date(timeIntervalSince1970: h.time + 3), alive: { _ in true }, descendants: { _ in [] })
        #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(store.sessions["root"]?.subagents.map(\.id) == ["30303030-3030-3030-3030-303030303030"])

        try header.write(to: file)
        if nextTurn {
            send("UserPromptSubmit", 4, ["prompt": "next"])
            send("Stop", 5, [:])
        } else {
            send("PostToolUse", 4, request)
        }
        #expect(store.sessions["root"]?.attention == nil)
        #expect(store.sessions["root"]?.phase != .attention)
    }

    @Test(arguments: [false, true])
    func aWorkerApprovalHeldBehindAStalledReadShowsWhenTheReadLands(readable: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let store = SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                 scheduleRolloutFallback: deadlines.add)
        store.codexHome = h.home
        let worker = "20202020-2020-2020-2020-202020202020"
        let file = try spawnedRollout(h.home, worker)
        if !readable { try FileManager.default.removeItem(at: file) }
        func send(_ name: String, _ offset: Double, _ fields: [String: Any]) {
            store.ingest(agentEnvelope(name, session: "root", agent: "codex", ts: h.time + offset, extra: fields))
        }
        send("SessionStart", 0, [:])
        work.drain()
        deliveries.drain()

        send("PermissionRequest", 1, ["transcript_path": file.path, "tool_name": "Bash", "tool_use_id": "b",
                                      "tool_input": ["command": "make"]])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        // Held while the read is stalled: the root is not changed by another thread's event.
        #expect(store.sessions["root"]?.attention == nil)
        send("PreToolUse", 2, ["tool_name": "Read", "tool_use_id": "root-read",
                               "tool_input": ["file_path": "/project/notes.txt"]])
        #expect(store.sessions["root"]?.tool?.name == "Read")

        work.drain()
        deliveries.drain()
        #expect(store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(store.sessions["root"]?.attention?.detail == "make")
        #expect(store.sessions["root"]?.waitingSubagentIDs.count == 1)
        #expect(store.sessions["root"]?.tool?.name == "Read")

        // The give-up deadline after a landed read changes nothing.
        deadlines.drain()
        #expect(store.sessions["root"]?.attention?.detail == "make")
        #expect(store.sessions["root"]?.waitingSubagentIDs.count == 1)
    }

    /// What a store passes on to the island: the phase a session moved to, or `review` for an escalation.
    private final class Reports {
        private(set) var all: [String] = []

        init(_ store: SessionStore) {
            store.onTransition = { [unowned self] session, _ in all.append("\(session.phase)") }
            store.onWorkerReviewEscalation = { [unowned self] _ in all.append("review") }
        }
    }

    @Test(arguments: [Approval.question, .permission], [false, true])
    func aRestartedStoreReportsAWorkersNewRequest(approval: Approval, byRollout: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("UserPromptSubmit", 1, worker: nil))
        let store = h.restart(watching: 10)
        try #require(store.sessions["root"]?.phase == .working)
        let reports = Reports(store)
        // A rollout names its thread, so only a UUID there reads as a worker's.
        let worker = byRollout ? "20202020-2020-2020-2020-202020202020" : "worker"
        var tool = approval.tool
        if byRollout { tool["transcript_path"] = try h.rollout(for: worker).path }

        store.ingest(h.event("PermissionRequest", 11, worker: byRollout ? nil : worker, tool: tool))
        #expect(store.sessions["root"]?.waitingSubagentIDs == [worker])
        #expect(reports.all == ["attention"])
        store.ingest(h.event("PostToolUse", 12, worker: byRollout ? nil : worker, tool: tool))
        #expect(reports.all == ["attention", "working"])
    }

    @Test(arguments: [Approval.question, .permission], [false, true])
    func aRestartedStoreIsQuietAboutARestoredRequest(approval: Approval, byRollout: Bool) throws {
        for repeated in [false, true] {
            let h = try Harness()
            defer { h.clean() }
            let worker = byRollout ? "20202020-2020-2020-2020-202020202020" : "worker"
            var tool = approval.tool
            if byRollout { tool["transcript_path"] = try h.rollout(for: worker).path }
            try h.save(h.event("UserPromptSubmit", 1, worker: nil))
            try h.save(h.event("PermissionRequest", 2, worker: byRollout ? nil : worker, tool: tool))
            let store = h.restart(watching: 10)
            try #require(store.sessions["root"]?.waitingSubagentIDs == [worker])
            let reports = Reports(store)

            if repeated {
                store.ingest(h.event("PermissionRequest", 11, worker: byRollout ? nil : worker, tool: tool))
                #expect(reports.all.isEmpty)
            }
            store.ingest(h.event("PostToolUse", 12, worker: byRollout ? nil : worker, tool: tool))

            try #require(store.sessions["root"]?.phase == .working)
            // A repeat can restamp a worker's request, so its answer may be passed on; nothing that alerts is.
            #expect(reports.all.allSatisfy { repeated && $0 == "working" })
        }
    }

    @Test(arguments: [false, true])
    func aRestartedStoreReportsTheAnswerToANewPermission(byPath: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("UserPromptSubmit", 1, worker: nil))
        let store = h.restart(watching: 10)
        let reports = Reports(store)
        var tool = Approval.permission.tool
        if byPath { tool["transcript_path"] = codexWorkerThread }
        store.ingest(h.event("PermissionRequest", 11, worker: byPath ? nil : "worker", tool: tool))
        try #require(reports.all == ["attention"])
        let answered = h.time + 12
        store.clock = { t0.addingTimeInterval(answered) }

        store.permissionAnswered(sessionID: "root", agentID: byPath ? nil : "worker",
                                 transcriptPath: byPath ? codexWorkerThread : nil, tool: "Bash")

        #expect(reports.all == ["attention", "working"])
    }

    @Test func aRestartedStoreReportsNoFinishWhenARestoredWorkerEnds() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.save(h.event("UserPromptSubmit", 1, worker: nil))
        try h.save(h.event("PreToolUse", 2, tool: Approval.permission.tool))
        try h.save(h.event("Stop", 3, worker: nil))
        let store = h.restart(watching: 10)
        try #require(store.sessions["root"]?.phase == .working)
        let reports = Reports(store)

        store.ingest(h.event("SubagentStop", 11))

        try #require(store.sessions["root"]?.phase == .yourTurn)
        #expect(reports.all.isEmpty)
    }

    /// The failure is stamped before both requests and delivered after them, so both outlive it.
    @Test(arguments: [false, true])
    func answeringTheLastQuestionEscalatesOnlyOverAFailure(failed: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = h.home
        store.ingest(h.event("SessionStart", 0, worker: nil))
        store.ingest(h.event("PermissionRequest", 2, tool: Approval.question.tool))
        store.ingest(h.event("PermissionRequest", 3, worker: "sibling", tool: Approval.permission.tool))
        if failed { store.ingest(h.event("StopFailure", 1, worker: nil, tool: ["error": "rate limited"])) }
        try #require(store.sessions["root"]?.phaseForDisplay == .attention)
        let reports = Reports(store)

        store.ingest(h.event("PostToolUse", 4, tool: Approval.question.tool))

        #expect(store.sessions["root"]?.isFailedBehindWorkerPermission == failed)
        #expect(reports.all == (failed ? ["review"] : []))
    }
}
