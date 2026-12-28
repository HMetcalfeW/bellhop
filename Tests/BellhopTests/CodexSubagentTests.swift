import Darwin
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct CodexSubagentTests {
    private final class Jobs {
        private var pending: [() -> Void] = []
        var count: Int { pending.count }
        func add(_ task: @escaping () -> Void) { pending.append(task) }
        func runFirst() { pending.removeFirst()() }
        func runLast() { pending.removeLast()() }
        func drain() {
            while !pending.isEmpty { runFirst() }
        }
    }

    private struct Harness {
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: SessionStore
        let time = Date().timeIntervalSince(t0)
        /// The default store's retries and rollout deadlines: held here, so nothing reaches the store
        /// later from another queue.
        let retries = Jobs(), deadlines = Jobs()

        init(store: SessionStore? = nil) throws {
            _ = TestEnv.support
            self.store = store ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() },
                                               metadataRetry: retries.add, scheduleRolloutFallback: deadlines.add)
            self.store.codexHome = home
            try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"),
                                                    withIntermediateDirectories: true)
        }

        func clean() { try? FileManager.default.removeItem(at: home) }

        /// Points the store at a spool of its own: the shared one's lock is taken by every other
        /// test that prunes, removes or dismisses.
        func ownSpool() throws -> URL {
            let spool = home.appendingPathComponent("spool", isDirectory: true)
            try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
            store.codexSpoolDirectory = spool
            return spool
        }

        func file(_ id: String) -> URL {
            home.appendingPathComponent("sessions/rollout-\(id).jsonl")
        }

        func rollout(_ id: String, parent: String?, root: String? = nil, path: String? = nil,
                     nickname: String? = nil, role: String? = nil, padding: Int = 0) throws {
            var payload: [String: Any] = ["id": id, "source": "cli"]
            if let root {
                payload["session_id"] = root
                payload["parent_thread_id"] = parent
                payload["agent_path"] = path
                payload["agent_nickname"] = nickname
                payload["agent_role"] = role
            } else if let parent {
                var spawn: [String: Any] = ["parent_thread_id": parent, "depth": 1]
                spawn["agent_path"] = path
                spawn["agent_nickname"] = nickname
                spawn["agent_role"] = role
                payload["source"] = ["subagent": ["thread_spawn": spawn]]
            }
            payload["base_instructions"] = String(repeating: "a", count: padding)
            let record: [String: Any] = ["type": "session_meta", "payload": payload]
            var data = try JSONSerialization.data(withJSONObject: record)
            data.append(UInt8(ascii: "\n"))
            try data.write(to: file(id))
        }

        func event(_ name: String, _ session: String, _ offset: Double, child: String? = nil,
                   role: String? = nil, turn: String? = nil, extra: [String: Any] = [:], replay: Bool = false) {
            var event = extra
            event["agent_id"] = child
            event["agent_type"] = role
            event["turn_id"] = turn
            if let child {
                event[name == "SubagentStop" ? "agent_transcript_path" : "transcript_path"] = file(child).path
            }
            store.ingest(agentEnvelope(name, session: session, agent: "codex", ts: time + offset, extra: event),
                         replay: replay)
        }

        var tree: [SubagentNode] { store.sessions["root"]?.subagentTree ?? [] }
    }

    @Test func childRolloutRoutesByImmediateParentAcrossSharedAndLegacySessionIDs() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("parent", parent: "root", path: "/root/inspect-hooks", nickname: "Atlas", role: "default",
                      padding: 30_000)
        try h.rollout("leaf", parent: "parent", root: "root", nickname: "Ada")
        h.event("SubagentStart", "root", 2, child: "leaf", role: "default")
        h.event("SubagentStart", "parent", 1, child: "parent", role: "default")
        #expect(h.store.sessions.isEmpty)
        h.event("SessionStart", "root", 0, extra: ["session_title": "Root title"])
        #expect(Set(h.store.sessions.keys) == ["root"])
        #expect(h.tree.first?.agent.displayLabel == "inspect-hooks")
        #expect(h.tree.first?.children.first?.agent.displayLabel == "Ada")
        h.event("PostToolUse", "leaf", 3, child: "leaf", role: "default", extra: ["tool_name": "Read",
                "tool_input": ["file_path": "/project/notes.txt"], "cwd": "/child", "model": "child-model"])
        #expect(h.tree.first?.children.first?.agent.tool?.summary == "notes.txt")
        #expect(h.store.sessions["root"]?.displayTitle == "Root title")
        #expect(h.store.sessions["root"]?.cwd.isEmpty == true)
        #expect(h.store.sessions["root"]?.model == nil)
        #expect(h.store.runningSubagentTotal == 2)
    }

    @Test func incompleteMetadataCanEnrichAStableHostedChild() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "worker-abcdef", role: "default")
        #expect(h.tree.first?.agent.displayLabel == "Subagent abcdef")
        try h.rollout("worker-abcdef", parent: "root", nickname: "Turing")
        h.event("PostToolUse", "root", 2, child: "worker-abcdef", role: "default")
        h.event("SubagentStart", "root", 3, child: "worker-abcdef", role: "default")
        #expect(h.tree.map(\.id) == ["worker-abcdef"])
        #expect(h.tree.first?.agent.displayLabel == "Turing")
    }

    @Test func retryUsesScheduledWorkAndDelivery() throws {
        let work = Jobs(), deliveries = Jobs(), retries = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                metadataRetry: retries.add))
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("SubagentStart", "root", 1, child: "worker", role: "default")
        work.drain()
        #expect(retries.count == 0)
        deliveries.drain()
        #expect(retries.count == 1)
        try h.rollout("worker", parent: "root", nickname: "Curie")
        retries.drain()
        #expect(work.count == 0)
        deliveries.drain()
        #expect(work.count == 1)
        work.drain()
        #expect(h.tree.first?.agent.displayLabel == "Subagent worker")
        deliveries.drain()
        #expect(h.tree.first?.agent.displayLabel == "Curie")
        #expect(retries.count == 0)
    }

    @Test func untaggedClassificationDefersOnlyItsOwnEventsAndPreservesTheirOrder() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "10101010-1010-1010-1010-101010101010"
        let childID = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: nil)
        try h.rollout(childID, parent: id, root: id, nickname: "Ada")
        h.event("SessionStart", id, 0, extra: ["transcript_path": h.file(id).path])
        h.event("UserPromptSubmit", id, 1, extra: ["prompt": "root request"])
        h.event("SessionStart", "unrelated", 1)
        #expect(h.store.sessions[id] == nil)
        #expect(h.store.sessions["unrelated"]?.phase == .idle)
        work.drain()
        #expect(h.store.sessions[id] == nil)
        deliveries.drain()
        #expect(h.store.sessions[id]?.lastPrompt == "root request")
        #expect(h.store.sessions[id]?.phase == .working)

        h.event("PreToolUse", id, 2, extra: ["transcript_path": h.file(childID).path, "tool_name": "Read"])
        h.event("Stop", id, 4)
        h.event("UserPromptSubmit", id, 3, extra: ["prompt": "stale prompt"])
        #expect(h.store.sessions[id]?.basePhase == .working)
        #expect(h.store.sessions[id]?.subagents.isEmpty == true)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id]?.basePhase == .yourTurn)
        #expect(h.store.sessions[id]?.phase == .working)
        // A late prompt is still the newest one the user typed, so it is the last prompt; the phase it overtook stays.
        #expect(h.store.sessions[id]?.lastPrompt == "stale prompt")
        #expect(h.store.sessions[id]?.subagents.map(\.id) == [childID])
        #expect(h.store.sessions[childID] == nil)

        // The child's rollout was read already, so its end is placed at once and the root's end does
        // not wait behind another read.
        h.event("SessionEnd", id, 5, extra: ["transcript_path": h.file(childID).path])
        #expect(h.store.sessions[id] != nil)
        h.event("SessionEnd", id, 6)
        #expect(h.store.sessions[id] == nil)

        h.event("SessionStart", id, 7)
        h.event("PreToolUse", id, 8, extra: ["transcript_path": h.file(childID).path, "tool_name": "Read"])
        h.event("SessionEnd", id, 9)
        h.event("SessionStart", id, 10)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id]?.phase == .idle)
        #expect(h.store.sessions[id]?.subagents.isEmpty == true)
    }

    @Test(arguments: [true, false])
    func rolloutDeadlineReleasesReplayAndLiveEventsWithoutApplyingLateMetadata(removeBeforeDelivery: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: "root", nickname: "Ada")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        var phases: [Phase] = []
        h.store.onTransition = { session, _ in phases.append(session.phase) }

        h.event("PreToolUse", id, 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"], replay: true)
        h.event("PermissionRequest", id, 2, extra: ["tool_name": "Read"])
        h.event("SessionEnd", id, 3)
        h.event("SessionStart", id, 4)
        try #require(deadlines.count == 1)
        #expect(h.store.sessions[id] == nil)
        #expect(phases.isEmpty)
        #expect(h.store.hookReceiptRevision(for: .codex) == 1)
        work.drain()
        try #require(deliveries.count == 1)

        deadlines.runFirst()
        #expect(h.store.sessions[id]?.phase == .idle)
        #expect(h.store.sessions[id]?.updatedAt == at(h.time + 4))
        #expect(h.tree.isEmpty)
        #expect(phases == [.attention])
        #expect(h.store.hookReceiptRevision(for: .codex) == 4)

        if removeBeforeDelivery {
            h.store.remove(id)
            h.event("SessionStart", id, 5, extra: ["session_title": "Replacement"])
        }
        deliveries.drain()
        #expect(Set(h.store.sessions.keys) == ["root", id])
        #expect(h.store.sessions[id]?.title == (removeBeforeDelivery ? "Replacement" : nil))
        #expect(h.tree.isEmpty)
        #expect(phases == [.attention])
        #expect(h.store.hookReceiptRevision(for: .codex) == (removeBeforeDelivery ? 5 : 4))
    }

    @Test(arguments: [true, false])
    func lateRolloutVerificationMovesAnOwnIDWorkerWithoutRepeatingAlerts(isWorker: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: isWorker ? "root" : nil, nickname: "Ada")
        h.event("SessionStart", "root", 0)
        h.event("UserPromptSubmit", "root", 1, extra: ["prompt": "host prompt"])
        work.drain()
        deliveries.drain()
        var alerts: [String] = []
        h.store.onTransition = { session, _ in
            if session.phase == .attention { alerts.append(session.id) }
        }

        h.event("PreToolUse", worker, 2, turn: "turn", extra: ["transcript_path": h.file(worker).path,
                                                              "tool_name": "Read", "tool_use_id": "read"], replay: true)
        h.event("PermissionRequest", worker, 3, turn: "turn", extra: ["tool_name": "Read", "tool_use_id": "read"])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")
        h.event("PermissionRequest", worker, 4, turn: "turn", extra: ["tool_name": "Write", "tool_use_id": "write"])
        h.event("PostToolUse", worker, 5, turn: "turn", extra: ["tool_name": "Write", "tool_use_id": "write"])
        work.drain()
        deliveries.drain()

        #expect(h.store.sessions["root"]?.lastPrompt == "host prompt")
        #expect(alerts == [worker])
        #expect(h.store.hookReceiptRevision(for: .codex) == 5)
        if isWorker {
            #expect(h.store.sessions[worker] == nil)
            #expect(h.tree.first?.id == worker)
            #expect(h.tree.first?.agent.displayLabel == "Ada")
            #expect(h.tree.first?.agent.startedAt == at(h.time + 2))
            #expect(h.store.sessions["root"]?.attentionFrom == worker)
            #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
            h.event("PostToolUse", worker, 6, turn: "turn", extra: ["tool_name": "Read", "tool_use_id": "read"])
            #expect(h.store.sessions[worker] == nil)
            #expect(h.store.sessions["root"]?.attention == nil)
        } else {
            #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")
            #expect(h.tree.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func lateOwnIDVerificationRespectsTheRealRootsInterrupt(newRun: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", root: "root")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("PermissionRequest", worker, 1, turn: "old", extra: ["transcript_path": h.file(worker).path,
                                                                     "tool_name": "Read"])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        h.event("Interrupt", "root", 2)
        h.event("SubagentStart", "root", 3, child: "sibling")
        if newRun {
            h.event("PermissionRequest", worker, 4, turn: "new", extra: ["tool_name": "Write"])
        }
        work.drain()
        deliveries.drain()

        #expect(h.store.sessions[worker] == nil)
        #expect(h.tree.map(\.id) == (newRun ? [worker, "sibling"] : ["sibling"]))
        #expect(h.store.sessions["root"]?.attention?.title == (newRun ? "Allow Write?" : nil))
        if !newRun {
            h.event("PreToolUse", worker, 4, turn: "new", extra: ["tool_name": "Write"])
            #expect(h.store.sessions[worker] == nil)
            #expect(h.tree.map(\.id) == [worker, "sibling"])
        }
        #expect(h.tree.first?.agent.startedAt == at(h.time + 4))
    }

    @Test(arguments: [true, false])
    func taggedStartAdoptsTheOwnIDWorkerBeforeItsRolloutArrives(interrupted: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", nickname: "Ada")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        var alerts: [String] = []
        h.store.onTransition = { session, _ in
            if session.phase == .attention { alerts.append(session.id) }
        }
        h.event("PermissionRequest", worker, 2, turn: "turn", extra: ["transcript_path": h.file(worker).path,
                                                                      "tool_name": "Read", "tool_use_id": "read"])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")

        if interrupted { h.event("Interrupt", "root", 3) }
        h.event("SubagentStart", "root", interrupted ? 4 : 1, child: worker, turn: "turn")
        #expect(h.store.sessions[worker] == nil)
        #expect(h.tree.map(\.id) == [worker])
        #expect(h.tree.first?.agent.startedAt == at(h.time + (interrupted ? 4 : 1)))
        #expect(h.store.sessions["root"]?.attention?.title == (interrupted ? nil : "Allow Read?"))
        #expect(alerts == [worker])
        let receipts = h.store.hookReceiptRevision(for: .codex)

        work.drain()
        deliveries.drain()
        #expect(h.tree.first?.agent.displayLabel == "Ada")
        #expect(h.store.sessions["root"]?.attention?.title == (interrupted ? nil : "Allow Read?"))
        #expect(alerts == [worker])
        #expect(h.store.hookReceiptRevision(for: .codex) == receipts)
        h.event("PostToolUse", worker, 5, turn: "turn", extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test(arguments: [true, false])
    func cappedOwnIDHistoryPreservesTheCurrentRunAndItsApprovals(newTurn: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", root: "root")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("PermissionRequest", worker, 1, turn: "first", extra: ["transcript_path": h.file(worker).path,
                                                                       "tool_name": "Read", "tool_use_id": "read"])
        for time in 2...66 {
            h.event("PreToolUse", worker, Double(time), turn: newTurn ? "later" : "first", extra: ["tool_name": "Write"])
        }
        #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")
        work.drain()
        deliveries.drain()

        #expect(h.store.sessions[worker] == nil)
        #expect(h.tree.first?.agent.startedAt == at(h.time + (newTurn ? 2 : 1)))
        #expect(h.store.sessions["root"]?.attentionFrom == (newTurn ? nil : worker))
        #expect(h.store.sessions["root"]?.attention?.title == (newTurn ? nil : "Allow Read?"))
        h.event("PostToolUse", worker, 67, turn: newTurn ? "later" : "first",
                extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    enum OwnIDLookupOrder: CaseIterable {
        case rolloutAfterTag, missingAfterTag, missingBeforeTag, missingBeforeFallback
    }

    @Test(arguments: [true, false], OwnIDLookupOrder.allCases)
    func ownIDTagKeepsTheProvisionalApprovalUntilAncestryIsKnown(interrupted: Bool, order: OwnIDLookupOrder) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        let fromRollout = order == .rolloutAfterTag
        if fromRollout { try h.rollout(worker, parent: "root", nickname: "Ada") }
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        var alerts: [String] = []
        h.store.onTransition = { session, _ in
            if session.phase == .attention { alerts.append(session.id) }
        }
        h.event("PermissionRequest", worker, 1, turn: "turn", extra: ["transcript_path": h.file(worker).path,
                                                                      "tool_name": "Read", "tool_use_id": "read"])
        try #require(deadlines.count == 1)
        if order == .missingBeforeFallback {
            work.drain()
            deliveries.drain()
        }
        deadlines.runFirst()
        if order == .missingBeforeTag {
            work.drain()
            deliveries.drain()
        }
        #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")

        if interrupted { h.event("Interrupt", "root", 2) }
        h.event("PreToolUse", worker, 2, child: worker, turn: "turn", extra: ["tool_name": "Write"])
        #expect(h.store.sessions[worker]?.attention?.title == "Allow Read?")
        #expect(h.tree.isEmpty)
        #expect(work.count == 1)
        work.drain()
        deliveries.drain()
        if !fromRollout {
            #expect(h.tree.isEmpty)
            h.event("SubagentStart", "root", interrupted ? 3 : 2, child: worker, turn: "turn")
        }

        let expectedStart = interrupted ? (fromRollout ? nil : at(h.time + 3)) : at(h.time + 1)
        #expect(h.tree.first?.agent.startedAt == expectedStart)
        #expect(h.store.sessions["root"]?.attention?.title == (interrupted ? nil : "Allow Read?"))
        #expect(alerts == [worker])
        h.event("PostToolUse", worker, 4, turn: "turn", extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test func detachedOwnIDWorkerCanRetryItsMetadataOnce() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        h.event("PermissionRequest", id, 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        deadlines.runFirst()
        h.event("PreToolUse", id, 2, child: id)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id]?.attention?.title == "Allow Read?")
        #expect(h.tree.isEmpty)

        try h.rollout(id, parent: "root", nickname: "Ada")
        for offset in 3...8 { h.event("PreToolUse", id, Double(offset), child: id) }
        try #require(work.count == 1)
        work.drain()
        deliveries.drain()
        #expect(work.count == 0)
        #expect(h.tree.first?.agent.displayLabel == "Ada")
        #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
    }

    @Test(arguments: [true, false], ["PostToolUse", "SessionEnd", "SubagentStart", "Interrupt", "Dismiss"])
    func parentlessWorkerApprovalStaysActionablePastWorkerExpiry(startedWithApproval: Bool, resolution: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        var alerts: [String] = []
        h.store.onTransition = { session, _ in
            if session.phase == .attention { alerts.append(session.id) }
        }
        h.store.ingest(agentEnvelope(startedWithApproval ? "PermissionRequest" : "PreToolUse",
                                    session: id, agent: "codex", ts: h.time + 1, pid: 101, tty: "/dev/ttys035",
                                    extra: ["agent_id": id, "transcript_path": h.file(id).path, "turn_id": "turn",
                                            "tool_name": "Read", "tool_use_id": "read"]))
        if !startedWithApproval {
            #expect(h.store.sessions[id] == nil)
            h.event("PermissionRequest", id, 2, child: id, turn: "turn",
                    extra: ["tool_name": "Read", "tool_use_id": "read"])
        }
        let afterExpiry = AgentSession.subagentExpiry + 10
        h.store.prune(now: at(h.time + afterExpiry), alive: { _ in false })
        let row = try #require(h.store.sessions[id])
        #expect(row.attention?.title == "Allow Read?")
        #expect(row.phase == .attention)
        #expect(row.pid == 101)
        #expect(row.tty == "/dev/ttys035")
        #expect(h.store.sessionForJump(id)?.tty == row.tty)
        #expect(h.store.ordered.first?.id == id)
        #expect(h.tree.isEmpty)
        #expect(alerts == [id])

        h.store.ingest(agentEnvelope("PostToolUse", session: id, agent: "codex", ts: h.time + afterExpiry + 1,
                                    pid: 102, tty: "??", extra: ["agent_id": id, "turn_id": "turn",
                                                                  "tool_name": "Write", "tool_use_id": "write"]))
        #expect(h.store.sessions[id]?.attention?.title == "Allow Read?")
        #expect(h.store.sessionForJump(id)?.pid == 101)
        let resolved = afterExpiry + 2
        if resolution == "Interrupt" {
            h.event("Interrupt", "root", resolved)
            h.event("SubagentStart", "root", resolved, child: id, turn: "turn")
        } else if resolution == "SubagentStart" {
            h.event(resolution, "root", resolved, child: id, turn: "turn")
        } else if resolution == "Dismiss" {
            h.store.dismiss(id)
            h.event("PermissionRequest", id, 2, child: id, turn: "turn",
                    extra: ["tool_name": "Read", "tool_use_id": "read"], replay: true)
            h.event("SubagentStart", "root", resolved, child: id, turn: "turn")
        } else {
            h.event(resolution, id, resolved, turn: "turn", extra: ["tool_name": "Read", "tool_use_id": "read"])
        }
        #expect(h.store.sessions[id] == nil)
        #expect(h.store.sessions["root"]?.attention?.title == (resolution == "SubagentStart" ? "Allow Read?" : nil))
        #expect(h.tree.map(\.id) == (resolution == "SubagentStart" ? [id] : []))
        #expect(alerts == [id])
    }

    @Test func lateRolloutTransfersTheParentlessApprovalAfterWorkerExpiry() throws {
        let work = Jobs(), deliveries = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("PermissionRequest", id, 1, child: id, extra: ["tool_name": "Read", "tool_use_id": "read"])
        h.store.prune(now: at(h.time + AgentSession.subagentExpiry + 2), alive: { _ in false })
        #expect(h.store.sessions[id]?.attention?.title == "Allow Read?")
        #expect(h.tree.isEmpty)
        try h.rollout(id, parent: "root", nickname: "Ada")
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id] == nil)
        #expect(h.tree.first?.agent.displayLabel == "Ada")
        #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")

        h.event("PermissionRequest", "root", 2, child: "ordinary", extra: ["tool_name": "Write", "tool_use_id": "write"])
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [id, "ordinary"])
        let resolved = AgentSession.subagentExpiry + 4
        h.store.prune(now: at(h.time + resolved - 1), alive: { _ in false })
        #expect(h.tree.map(\.id) == [id])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")

        // This approval has the same clock time but was requested after the transfer.
        h.event("PermissionRequest", id, 1, extra: ["tool_name": "Bash", "tool_use_id": "bash"])
        h.event("PostToolUse", id, resolved, extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        h.store.prune(now: at(h.time + resolved + AgentSession.subagentExpiry + 1), alive: { _ in false })
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    enum ApprovalStalenessRoute: CaseIterable {
        case detached, transferredBeforeExpiry, transferredAfterExpiry
    }

    @Test(arguments: ApprovalStalenessRoute.allCases)
    func retainedApprovalStalenessFollowsWorkerActivity(route: ApprovalStalenessRoute) throws {
        let work = Jobs(), deliveries = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        let spool = h.home.appendingPathComponent("spool")
        var observed = at(h.time)
        h.store.clock = { observed }
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        let approval = agentEnvelope("PermissionRequest", session: id, agent: "codex", ts: h.time + 1,
                                     extra: ["agent_id": id, "transcript_path": h.file(id).path,
                                             "tool_name": "Read", "tool_use_id": "read"])
        try CodexSpool.save(approval, in: spool, home: h.home)
        h.store.ingest(approval)
        var target = id
        func transfer() throws {
            try h.rollout(id, parent: "root")
            work.drain()
            deliveries.drain()
            #expect(h.store.sessions[id] == nil)
            target = "root"
        }
        if route == .transferredBeforeExpiry { try transfer() }

        let boundary = AgentSession.subagentExpiry + 1
        observed = at(h.time + boundary)
        h.store.prune(now: observed, alive: { _ in false })
        #expect(h.store.sessions[target]?.possiblyStaleApproval == false)
        observed = at(h.time + boundary + 1)
        h.store.prune(now: observed, alive: { _ in false })
        #expect(h.store.sessions[target]?.possiblyStaleApproval == true)
        #expect(h.store.sessionForJump(target)?.attention?.title == "Allow Read?")

        h.event("PreToolUse", "root", boundary + 2, extra: ["tool_name": "Bash"])
        for _ in 0..<2 { h.store.loadSpool(at: spool) }
        #expect(h.store.sessions[target]?.possiblyStaleApproval == true)
        if route == .transferredAfterExpiry { try transfer() }
        #expect(h.store.sessions[target]?.possiblyStaleApproval == true)
        #expect(h.store.sessions["root"]?.possiblyStaleWorkerIDs == (target == "root" ? [id] : []))

        observed = at(h.time + 60)
        h.store.prune(now: observed, alive: { _ in false })
        #expect(h.store.sessions[target]?.possiblyStaleApproval == false)
        observed = at(h.time + boundary + 1)
        h.store.prune(now: observed, alive: { _ in false })
        #expect(h.store.sessions[target]?.possiblyStaleApproval == true)

        h.event("PermissionRequest", "root", boundary + 3, extra: ["tool_name": "Bash", "tool_use_id": "root-bash"])
        #expect(h.store.sessions["root"]?.possiblyStaleApproval == false)
        #expect(h.store.sessions["root"]?.possiblyStaleWorkerIDs == (target == "root" ? [id] : []))
        h.event("PostToolUse", "root", boundary + 4, extra: ["tool_name": "Bash", "tool_use_id": "root-bash"])
        #expect(h.store.sessions[target]?.possiblyStaleApproval == true)

        h.event("PreToolUse", id, boundary + 5, child: id, extra: ["tool_name": "Write"])
        #expect(h.store.sessions[target]?.attention?.title == "Allow Read?")
        #expect(h.store.sessions[target]?.possiblyStaleApproval == false)
        #expect(h.store.sessions["root"]?.possiblyStaleWorkerIDs.isEmpty == true)
        h.event("PostToolUse", id, boundary + 6, child: id, extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions[target]?.attention == nil)
        #expect(h.store.sessions["root"]?.possiblyStaleWorkerIDs.isEmpty == true)
    }

    private let detachedWorker = "20202020-2020-2020-2020-202020202020"

    private func detachedAsk(_ text: String) -> [String: Any] {
        ["tool_name": "AskUserQuestion", "tool_use_id": "ask",
         "tool_input": ["questions": [["question": text]]]]
    }

    @Test func aDetachedWorkersQuestionIsAnOpenQuestionAndFindsWithIsQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: detachedAsk("Which fixture?"))
        let row = try #require(h.store.sessions[id])
        #expect(row.attention?.kind == .question)
        #expect(row.openQuestions?.count == 1)
        #expect(row.openQuestions?.preview == "Which fixture?")
        #expect(SessionMatch.find("is:question ", live: [row], history: []).map(\.target) == [.jump(id)])
    }

    @Test func aDetachedWorkerKeepsTheQuestionReceiptThroughPermissionChurnAndPromotion() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        try h.rollout(id, parent: "root")
        let start = at(h.time)
        h.store.clock = { start }
        let external = ExternalNoticeStore(now: { 100 }, scheduleFlush: { _, _ in {} }, deliverMain: { _ in })
        let ui = IslandUI()
        let brief = ui.returnBrief
        brief.sample(isAway: true, store: h.store, external: external)

        let question = detachedAsk("Which fixture?")
        h.event("PermissionRequest", id, 1, child: id, turn: "worker-turn", extra: question)
        let detached = try #require(h.store.questionIndex.entries.first)
        let receipt = try #require(detached.receiptOrder)
        #expect(detached.sessionID == id)

        for index in 0..<64 {
            let permission = ["tool_name": "Read", "tool_use_id": "read-\(index)"]
            let time = Double(2 + index * 2)
            h.event("PermissionRequest", id, time, child: id, turn: "worker-turn", extra: permission)
            h.event("PostToolUse", id, time + 1, child: id, turn: "worker-turn", extra: permission)
        }
        h.event("SessionStart", "root", 0)
        brief.sample(isAway: false, store: h.store, external: external)

        let promoted = try #require(h.store.questionIndex.entries.first)
        #expect(h.store.sessions[id] == nil)
        #expect(promoted.sessionID == "root")
        #expect(promoted.workerID == id)
        #expect(promoted.id.requestID == detached.id.requestID)
        #expect(promoted.receiptOrder == receipt)
        brief.presentOnOpen()
        let presentation = ReturnBriefPresentation.make(ui, store: h.store, snapshot: nil)
        #expect(presentation.question?.entry.id == promoted.id)

        h.event("PostToolUse", id, 130, child: id, turn: "worker-turn", extra: question)
        #expect(h.store.questionIndex.entries.isEmpty)
        #expect(ReturnBriefPresentation.make(ui, store: h.store, snapshot: nil).isEmpty)
    }

    @Test func aDetachedWorkersPermissionIsNotAnOpenQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: ["tool_name": "Read", "tool_use_id": "read"])
        let row = try #require(h.store.sessions[id])
        #expect(row.attention?.title == "Allow Read?")
        #expect(row.openQuestions == nil)
        #expect(SessionMatch.find("is:question ", live: [row], history: []).isEmpty)
    }

    @Test func dismissingTheDetachedRowRemovesItsQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        _ = try h.ownSpool()
        let id = detachedWorker
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: detachedAsk("Which fixture?"))
        try #require(h.store.sessions[id]?.openQuestions?.count == 1)
        h.store.dismiss(id)
        #expect(h.store.sessions[id] == nil)
        #expect(h.store.ordered.allSatisfy { $0.openQuestions == nil })
    }

    @Test func thePossiblyStaleLabelDoesNotHideADetachedQuestion() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        var observed = at(h.time)
        h.store.clock = { observed }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: detachedAsk("Which fixture?"))
        observed = at(h.time + AgentSession.subagentExpiry + 2)
        h.store.prune(now: observed, alive: { _ in false })
        let row = try #require(h.store.sessions[id])
        #expect(row.possiblyStaleApproval)
        #expect(row.openQuestions?.count == 1)
        let index = h.store.questionIndex
        let entry = try #require(index.entries.first)
        let queue = QuestionFocusQueue(index: index, newIDs: [entry.id])
        #expect(queue.label(for: entry) == "Possibly stale")
    }

    enum LaterWorkerRequest: CaseIterable {
        case permissionBeforeTransfer, permissionAfterTransfer, questionAfterTransfer
    }

    @Test(arguments: LaterWorkerRequest.allCases)
    func transferredWorkerQuestionsKeepTheirWarningUnderANewerRequest(later: LaterWorkerRequest) throws {
        let h = try Harness()
        defer { h.clean() }
        _ = try h.ownSpool()
        let id = detachedWorker
        let turn = "worker-turn"
        let first = detachedAsk("Which fixture?")
        var second = detachedAsk("Which branch?")
        second["tool_use_id"] = "second-ask"
        let permission = ["tool_name": "Read", "tool_use_id": "read"]
        var observed = at(h.time)
        h.store.clock = { observed }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, turn: turn, extra: first)
        if later == .permissionBeforeTransfer {
            h.event("PermissionRequest", id, 2, child: id, turn: turn, extra: second)
            h.event("PermissionRequest", id, 3, child: id, turn: turn, extra: permission)
            h.event("SubagentStart", "root", 4, child: id)
        } else {
            h.event("SubagentStart", "root", 2, child: id)
            h.event("PermissionRequest", id, 3, child: id, turn: turn,
                    extra: later == .permissionAfterTransfer ? permission : second)
        }

        let expiry = AgentSession.subagentExpiry + 5
        h.event("PreToolUse", "root", expiry - 1, extra: detachedAsk("Which project?"))
        h.event("PermissionRequest", "root", expiry, extra: permission)
        observed = at(h.time + expiry)
        h.store.prune(now: observed, alive: { _ in false })

        let root = try #require(h.store.sessions["root"])
        let index = h.store.questionIndex
        let workerTexts = later == .permissionAfterTransfer ? ["Which fixture?"] : ["Which fixture?", "Which branch?"]
        let count = workerTexts.count + 1
        #expect(root.possiblyStaleWorkerIDs == [id])
        #expect(index.count == count)
        #expect(index.sessionCount == 1)
        #expect(index.entries.map(\.text) == workerTexts + ["Which project?"])
        #expect(root.attention?.kind == .permission)
        #expect(root.briefRequests.contains { $0.at == at(h.time + 3) } == (later != .permissionBeforeTransfer))
        #expect(Metrics.leadingQuestion([root])?.text == "Which project?")
        let queue = QuestionFocusQueue(index: index, newIDs: [])
        #expect(queue.entries.map { queue.label(for: $0) } == Array(repeating: "Possibly stale", count: count - 1) + ["Waiting"])
        let matches = SessionMatch.find("is:question", live: h.store.ordered, history: [])
        #expect(matches.map(\.target) == [.jump("root")])
        let questions = try #require(matches.first?.openQuestions)
        #expect(questions.count == count)
        #expect(questions.previewPossiblyStale)
        #expect(questions.otherPossiblyStaleCount == count - 2)

        h.event("PreToolUse", id, expiry + 1, child: id, turn: turn, extra: ["tool_name": "Write"])
        let live = h.store.questionIndex
        #expect(live.entries.map(\.id) == index.entries.map(\.id))
        let liveQueue = QuestionFocusQueue(index: live, newIDs: [])
        #expect(liveQueue.entries.map { liveQueue.label(for: $0) } == Array(repeating: "Waiting", count: count))
        #expect(h.store.sessions["root"]?.openQuestions?.possiblyStaleCount == 0)

        h.event("PostToolUse", id, expiry + 2, child: id, turn: turn, extra: first)
        #expect(h.store.questionIndex.entries.map(\.id) == Array(index.entries.map(\.id).dropFirst()))
        #expect(h.store.sessions["root"]?.openQuestions?.count == count - 1)
    }

    @Test func theLiveApprovalWaiterKeepsTheAnswerPromptOverAStaleLabelInThePeek() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        var observed = at(h.time)
        h.store.clock = { observed }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: ["tool_name": "Read", "tool_use_id": "read"])
        observed = at(h.time + AgentSession.subagentExpiry + 2)
        h.store.prune(now: observed, alive: { _ in false })
        let stale = try #require(h.store.sessions[id])
        try #require(stale.possiblyStaleApproval)
        #expect(PeekPolicy.trailing(for: stale, waiting: true, count: 1) == .clickToAnswer)
        #expect(PeekPolicy.trailing(for: stale, waiting: false, count: 1) == .possiblyStale)
        #expect(PeekPolicy.spokenStatus(for: stale, waiting: true) == "Click to answer")
        #expect(PeekPolicy.spokenStatus(for: stale, waiting: false) == RowText.possiblyStale)

        h.event("PreToolUse", id, AgentSession.subagentExpiry + 3, child: id, extra: ["tool_name": "Write"])
        let fresh = try #require(h.store.sessions[id])
        #expect(!fresh.possiblyStaleApproval)
        #expect(PeekPolicy.trailing(for: fresh, waiting: false, count: 1) == .elapsed)
        #expect(PeekPolicy.trailing(for: fresh, waiting: false, count: 2) == .nothing)
        #expect(PeekPolicy.spokenStatus(for: fresh, waiting: false) == nil)
    }

    /// The newest request is a transferred approval gone quiet, and another worker's older plan is what
    /// the island shows: nothing on screen is stale. Restored, the hidden approval has lost its command.
    @MainActor @Test(arguments: [false, true])
    func aStaleApprovalBehindAnotherWorkersPlanLeavesThePlanFresh(restored: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = detachedWorker
        var observed = at(h.time)
        h.store.clock = { observed }
        let permission = ["tool_name": "Bash", "tool_use_id": "bash"]
        if restored {
            let spool = try h.ownSpool()
            let later = ["tool_name": "Write", "tool_use_id": "write"]
            for (name, offset, tool) in [("PermissionRequest", 4.0, permission), ("PreToolUse", 4.5, later)] {
                var fields: [String: Any] = tool
                fields["agent_id"] = id
                fields["transcript_path"] = h.file(id).path
                try CodexSpool.save(agentEnvelope(name, session: id, agent: "codex", ts: h.time + offset,
                                                  extra: fields), in: spool, home: h.home)
            }
            h.store.loadSpool(at: spool)
        }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", "root", 1, child: "ordinary",
                extra: ["tool_name": "Read", "tool_use_id": "read"])
        h.event("PermissionRequest", "root", 3, child: "ordinary",
                extra: ["tool_name": "ExitPlanMode", "tool_use_id": "plan", "tool_input": ["plan": "## Fixture"]])
        if !restored { h.event("PermissionRequest", id, 4, child: id, extra: permission) }
        h.event("SubagentStart", "root", 5, child: id)
        let expiry = AgentSession.subagentExpiry + 6
        h.event("PreToolUse", "root", expiry - 1, child: "ordinary",
                extra: ["tool_name": "Write", "tool_use_id": "other"])
        observed = at(h.time + expiry - 1)
        h.store.prune(now: observed, alive: { _ in false })
        let fresh = try #require(h.store.sessions["root"])
        observed = at(h.time + expiry)
        h.store.prune(now: observed, alive: { _ in false })
        let root = try #require(h.store.sessions["root"])
        try #require(!fresh.possiblyStaleApproval && root.possiblyStaleApproval)
        try #require(root.attentionForDisplay.attention?.kind == .plan)
        try #require((root.attention?.restartDetailsNotice != nil) == restored)

        #expect(PeekPolicy.trailing(for: root, waiting: false, count: 1) == .elapsed)
        #expect(root.peekAlertSince == at(h.time + 3))
        #expect(IslandBellSummary([root], localWaiting: [], now: observed).waitingCount == 1)
        #expect(SessionRowLayout(root, detail: .standard).caption != RowText.possiblyStale)
        #expect(SessionReadout.staleRequestAccessibilityDetails(for: root) == nil)
        let shots = try [fresh, root].map { session in
            let view = PeekView(session: session, sessions: [session], ui: IslandUI(), referenceDate: observed)
                .frame(width: Metrics.peekWidth)
                .background(Color.black)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(ImageRenderer(content: view).cgImage))
        }
        #expect(shots[0].isEqual(to: shots[1]))
    }

    @Test func ordinaryWorkerApprovalKeepsItsExistingExpiryWithoutStaleLabel() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", "root", 1, child: "ordinary", extra: ["tool_name": "Read"])
        h.store.prune(now: at(h.time + AgentSession.subagentExpiry + 1), alive: { _ in false })
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
        #expect(h.store.sessions["root"]?.possiblyStaleApproval == false)
        #expect(h.store.sessions["root"]?.possiblyStaleWorkerIDs.isEmpty == true)
        h.store.prune(now: at(h.time + AgentSession.subagentExpiry + 2), alive: { _ in false })
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.tree.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func warmWorkerEndMarksOnlyRetireOlderRetainedApprovals(transferred: Bool, olderEnd: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: ["tool_name": "Read"])
        if transferred { h.event("SubagentStart", "root", 2, child: id) }
        let visible = transferred ? "root" : id
        #expect(h.store.sessions[visible]?.attention?.title == "Allow Read?")

        let end = at(h.time + (olderEnd ? 0.5 : 3))
        try CodexSpool.discard(id, worker: true, in: spool, home: h.home, at: end)
        h.store.loadSpool(at: spool)
        #expect(h.store.sessions[visible]?.attention?.title == (olderEnd ? "Allow Read?" : nil))
        #expect(h.tree.map(\.id) == (olderEnd && transferred ? [id] : []))
        #expect((h.store.sessions[id] != nil) == (olderEnd && !transferred))
    }

    @Test(arguments: [false, true], [false, true])
    func overtakenWorkerEndMarksPreserveOnlyNewerApprovals(transferred: Bool, newerRequest: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", id, 1, child: id, extra: ["tool_name": "Read", "tool_use_id": "read"])
        if transferred { h.event("SubagentStart", "root", 2, child: id) }
        let visible = transferred ? "root" : id
        h.event(newerRequest ? "PermissionRequest" : "PreToolUse", id, 4, child: id,
                extra: ["tool_name": "Write", "tool_use_id": "write"])
        #expect(h.store.sessions[visible]?.attention?.title == (newerRequest ? "Allow Write?" : "Allow Read?"))

        try CodexSpool.discard(id, worker: true, in: spool, home: h.home, at: at(h.time + 3))
        h.store.loadSpool(at: spool)
        #expect(h.store.sessions[visible]?.attention?.title == (newerRequest ? "Allow Write?" : nil))
        if newerRequest {
            h.event("PostToolUse", id, 5, child: id, extra: ["tool_name": "Write", "tool_use_id": "write"])
            #expect(h.store.sessions[visible]?.attention == nil)
        }
    }

    @Test(arguments: ["inferred", "self-tagged", "host-tagged"], [false, true])
    func confirmedWorkerApprovalStaysVisibleUntilTheHostRowArrives(source: String, previouslyEnded: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: "root", nickname: "Ada")
        let start = previouslyEnded ? 2.0 : 0
        if previouslyEnded {
            h.event("SessionStart", "root", 0)
            h.event("SessionEnd", "root", 1)
            h.event("PermissionRequest", id, 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Bash"])
            #expect(h.store.sessions.isEmpty)
        }
        if source == "inferred" {
            h.event("PermissionRequest", id, start + 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        } else {
            if source == "host-tagged" {
                h.event("SubagentStart", "root", start, child: id)
                #expect(h.store.sessions.isEmpty)
            }
            h.event("PermissionRequest", id, start + 1, child: id, extra: ["tool_name": "Read"])
        }
        #expect(h.store.sessionForJump(id)?.attention?.title == "Allow Read?")
        #expect(h.tree.isEmpty)
        h.store.prune(now: at(h.time + start + AgentSession.subagentExpiry + 3), alive: { _ in false })
        #expect(h.store.sessionForJump(id)?.attention?.title == "Allow Read?")

        var hostApprovalAtRemoval: String?
        h.store.onRemove = { [weak store = h.store] removed in
            if removed == id { hostApprovalAtRemoval = store?.sessions["root"]?.attention?.title }
        }
        h.event("SessionStart", "root", start)
        #expect(h.store.sessions[id] == nil)
        #expect(h.tree.first?.agent.displayLabel == "Ada")
        #expect(h.tree.first?.agent.startedAt == at(h.time + start + (source == "host-tagged" ? 0 : 1)))
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
        #expect(hostApprovalAtRemoval == "Allow Read?")
    }

    @Test func dismissingAParentlessApprovalSupersedesItsWorkerSpool() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = try h.ownSpool()
        let id = "20202020-2020-2020-2020-202020202051"
        let stored = agentEnvelope("PermissionRequest", session: id, agent: "codex", ts: h.time + 1,
                                   extra: ["agent_id": id, "tool_name": "Read", "tool_use_id": "read"])
        try CodexSpool.save(stored, in: spool, home: h.home)
        let receipt = spool.appendingPathComponent("\(id).json")
        #expect(CodexSpool.read(receipt) != nil)
        h.store.ingest(stored)
        #expect(h.store.sessions[id]?.attention?.title == "Allow Read?")
        h.store.dismiss(id)

        try CodexSpool.save(stored, in: spool, home: h.home)
        #expect(CodexSpool.read(receipt) == nil)
        #expect(h.store.sessions[id] == nil)
    }

    @Test func removingACodexSessionDeletesItsFileInTheStoresSpoolOnly() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = try h.ownSpool()
        let id = "remove-\(UUID().uuidString)"
        Paths.ensure()
        let shared = try #require(Paths.spoolFile(id))
        defer { try? FileManager.default.removeItem(at: shared) }
        let own = spool.appendingPathComponent(shared.lastPathComponent)
        for file in [own, shared] { try Data("{}".utf8).write(to: file) }
        h.event("SessionStart", id, 0)
        h.store.remove(id)
        #expect(h.store.sessions[id] == nil)
        #expect(!FileManager.default.fileExists(atPath: own.path))
        #expect(FileManager.default.fileExists(atPath: shared.path), "another store's file is not this store's to delete")
    }

    @Test func replayedOwnIDWorkerWithAHostKeepsItsLiveApproval() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("PermissionRequest", id, 1, turn: "turn", extra: ["transcript_path": h.file(id).path,
                                                                  "tool_name": "Read", "tool_use_id": "read"])
        deadlines.runFirst()

        let replayTime = h.time + 2
        var replayed = agentEnvelope("PreToolUse", session: id, agent: "codex", ts: replayTime,
                                     extra: ["agent_id": id, "turn_id": "turn", "tool_name": "Write"])
        // Older checkpoints tracked the host and run timing without saving pending approvals.
        replayed["codex_worker_run"] = ["session_hint": "root", "started_at": at(replayTime).timeIntervalSince1970,
                                        "turn": "turn"]
        h.store.ingest(replayed, replay: true)
        #expect(h.store.sessions[id] == nil)
        #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
    }

    @Test(arguments: [true, false], [true, false])
    func reusedOwnIDGetsItsOwnRolloutLookup(newerFinishesFirst: Bool, replacementIsWorker: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", nickname: "Old")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        let path = h.file(worker).path
        h.event("PreToolUse", worker, 1, turn: "old", extra: ["transcript_path": path, "tool_name": "Read"])
        deadlines.runFirst()
        h.event("SessionEnd", worker, 2)
        #expect(h.store.sessions[worker] == nil)
        work.drain()
        try #require(deliveries.count == 1)

        try h.rollout(worker, parent: replacementIsWorker ? "root" : nil, nickname: "New")
        h.event("SessionStart", worker, 3, extra: ["session_title": "Replacement"])
        work.drain()
        try #require(deliveries.count == 2)
        deliveries.runLast()
        h.event("PermissionRequest", worker, 4, turn: "new", extra: ["transcript_path": path, "tool_name": "Write"])
        for time in 5...7 { h.event("PreToolUse", worker, Double(time), turn: "new", extra: ["transcript_path": path]) }
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        try #require(work.count == 1)
        work.drain()
        try #require(deliveries.count == 2)
        if newerFinishesFirst { deliveries.runLast() } else { deliveries.runFirst() }
        if !newerFinishesFirst {
            #expect(h.store.sessions[worker]?.title == "Replacement")
            #expect(h.tree.isEmpty)
        }
        deliveries.drain()

        #expect(h.store.sessions[worker]?.title == (replacementIsWorker ? nil : "Replacement"))
        #expect(h.tree.first?.agent.displayLabel == (replacementIsWorker ? "New" : nil))
        #expect(h.tree.first?.agent.startedAt == (replacementIsWorker ? at(h.time + 4) : nil))
        #expect(h.store.sessions[replacementIsWorker ? "root" : worker]?.attention?.title == "Allow Write?")
        if !replacementIsWorker {
            h.event("PreToolUse", worker, 1.5, child: worker, turn: "old", extra: ["tool_name": "Read"])
            h.event("SubagentStart", "root", 2.5, child: worker, turn: "old")
            #expect(h.store.sessions[worker]?.title == "Replacement")
            #expect(h.store.sessions[worker]?.attention?.title == "Allow Write?")
            #expect(h.tree.isEmpty)
        }
    }

    @Test func knownOwnIDWorkerOnlyClassifiesDifferentRollouts() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        let nested = "30303030-3030-3030-3030-303030303030"
        try h.rollout(worker, parent: "root", nickname: "Ada")
        try h.rollout(nested, parent: worker, nickname: "Babbage")
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", worker, 1, extra: ["transcript_path": h.file(worker).path, "tool_name": "Read"])
        work.drain()
        deliveries.drain()
        deadlines.drain()
        #expect(h.tree.first?.agent.displayLabel == "Ada")

        h.event("PreToolUse", worker, 2, extra: ["transcript_path": h.file(worker).path, "tool_name": "Write"])
        #expect(work.count == 0)
        #expect(h.tree.first?.agent.tool?.name == "Write")
        work.drain()
        deliveries.drain()
        h.event("PreToolUse", worker, 3, extra: ["transcript_path": h.file(nested).path, "tool_name": "Read"])
        try #require(work.count == 1)
        work.drain()
        deliveries.drain()
        #expect(h.tree.first?.children.first?.agent.displayLabel == "Babbage")
    }

    @Test(arguments: [true, false])
    func provisionalOwnIDLeavesTheFirstSessionPreviewForAConfirmedRoot(isWorker: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: isWorker ? "root" : nil)
        var added: [String] = []
        h.store.onAdd = { added.append($0.id) }

        h.event("PreToolUse", id, 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        deadlines.runFirst()
        #expect(h.store.sessions[id]?.phase == .working)
        #expect(h.store.liveHookAgents == [.codex])
        #expect(h.store.liveSessionHookAgents.isEmpty)
        #expect(added.isEmpty)

        if isWorker { h.event("SessionStart", "root", 2) }
        work.drain()
        deliveries.drain()
        #expect(h.store.liveSessionHookAgents == [.codex])
        #expect(h.store.hookReceiptRevision(for: .codex) == (isWorker ? 2 : 1))
        #expect(added == [isWorker ? "root" : id])
        #expect(h.tree.map(\.id) == (isWorker ? [id] : []))
    }

    @Test func provisionalRootAnnouncesOnceEvenIfMetadataRemainsStalled() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: nil)
        var added: [String] = []
        h.store.onAdd = { added.append($0.id) }
        h.event("SessionStart", id, 1, extra: ["transcript_path": h.file(id).path])
        deadlines.runFirst()
        #expect(added.isEmpty)
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(added == [id])
        #expect(h.store.liveSessionHookAgents == [.codex])
        #expect(h.store.sessions[id]?.phase == .idle)
        work.drain()
        deliveries.drain()
        #expect(added == [id])
        #expect(h.store.hookReceiptRevision(for: .codex) == 1)
    }

    @Test func endingADetachedOwnIDWorkerInvalidatesItsLookup() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: "root")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        let path = h.file(id).path
        h.event("PreToolUse", id, 1, extra: ["transcript_path": path, "tool_name": "Read"])
        deadlines.runFirst()
        h.event("PreToolUse", id, 2, child: id)
        #expect(h.store.sessions[id] == nil)
        h.event("SessionEnd", id, 3)
        work.drain()
        try #require(deliveries.count == 1)
        try h.rollout(id, parent: nil)
        h.event("SessionStart", id, 4, extra: ["transcript_path": path])
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id]?.phase == .idle)
        #expect(h.tree.isEmpty)
    }

    @Test func reusedOwnIDKeepsOnlyTwoReadsOutstandingDuringRepeatedReplacements() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        for offset in stride(from: 1.0, through: 7.0, by: 2.0) {
            h.event("PreToolUse", id, offset, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
            try #require(deadlines.count == 1)
            deadlines.runFirst()
            if offset < 7 { h.event("SessionEnd", id, offset + 1) }
        }
        try #require(work.count == 2)
        try h.rollout(id, parent: "root", nickname: "Latest")
        work.runFirst()
        deliveries.runFirst()
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions[id] != nil)
        try #require(work.count == 2)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id] == nil)
        #expect(h.tree.first?.agent.displayLabel == "Latest")
        #expect(h.tree.first?.agent.startedAt == at(h.time + 7))
    }

    @Test func removalDuringRolloutFallbackDiscardsTheRemainingEvents() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.store.onTransition = { [weak store = h.store] session, _ in
            if session.phase == .attention { store?.remove(session.id) }
        }

        h.event("PermissionRequest", id, 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        h.event("SessionStart", id, 2)
        deadlines.runFirst()
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions[id] == nil)
        #expect(h.store.hookReceiptRevision(for: .codex) == 2)
    }

    @Test(arguments: [true, false], [true, false])
    func stalledWorkerEndKeepsItsRootAndSiblings(queuedEnd: Bool, rootHasRollout: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let root = "a1010101-1010-1010-1010-101010101010"
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: root, root: root)
        try h.rollout("sibling", parent: root)
        h.event("SessionStart", root, 0)
        h.event("SubagentStart", root, 1, child: "sibling")
        work.drain()
        deliveries.drain()

        let path = h.file(worker).path
        h.event("PermissionRequest", root, 2, extra: ["transcript_path": path, "tool_name": "Read"])
        if queuedEnd { h.event("SessionEnd", root, 3, extra: ["transcript_path": path]) }
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        if !queuedEnd { h.event("SessionEnd", root, 3, extra: ["transcript_path": path]) }

        #expect(h.store.sessions[root]?.subagents.map(\.id) == ["sibling"])
        #expect(h.store.sessions[root]?.attention == nil)
        #expect(h.store.hookReceiptRevision(for: .codex) == 2)

        let rootFields = rootHasRollout ? ["transcript_path": h.file(root.uppercased()).path] : [:]
        h.event("SessionEnd", root, 4, extra: rootFields)
        #expect(h.store.sessions.isEmpty)
        #expect(h.store.hookReceiptRevision(for: .codex) == 3)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions.isEmpty)
        #expect(h.store.hookReceiptRevision(for: .codex) == 3)
    }

    @Test(arguments: ["SessionEnd", "Interrupt"])
    func missingWorkerRolloutCannotEndItsRootOrSiblings(_ boundary: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "sibling")
        h.event(boundary, "root", 2, extra: ["transcript_path": h.file(worker).path])
        #expect(h.tree.map(\.id) == ["sibling"])
        #expect(h.store.sessions["root"]?.basePhase == .idle)
        #expect(h.store.hookReceiptRevision(for: .codex) == 2)

        h.event(boundary, "root", 3, extra: ["transcript_path": h.file("custom-root").path])
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.phase == (boundary == "SessionEnd" ? nil : .yourTurn))
        #expect(h.store.hookReceiptRevision(for: .codex) == 3)
    }

    @Test func rolloutEventLimitReleasesAFloodWithoutRequeuingTheStalledRead() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let id = "20202020-2020-2020-2020-202020202020"
        try h.rollout(id, parent: "root", root: "root")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        func rootPrompt(_ index: Int) {
            h.event("UserPromptSubmit", "root", Double(index), extra: ["prompt": "prompt \(index)"])
        }

        h.event("PreToolUse", "root", 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        for index in 2..<64 { rootPrompt(index) }
        #expect(h.store.sessions["root"]?.lastPrompt == nil)
        try #require(work.count == 1)
        try #require(deadlines.count == 1)
        rootPrompt(64)
        #expect(h.store.sessions["root"]?.lastPrompt == "prompt 64")
        rootPrompt(65)
        #expect(h.store.sessions["root"]?.lastPrompt == "prompt 65")
        #expect(work.count == 1)
        // The read's own deadline and the held event's.
        #expect(deadlines.count == 2)

        deadlines.runFirst()
        work.drain()
        deliveries.drain()
        deadlines.drain()
        // The worker's event, held while its read was stalled, lands with the read.
        #expect(h.store.hookReceiptRevision(for: .codex) == 66)
        #expect(h.tree.map(\.id) == [id])
        #expect(h.store.sessions["root"]?.lastPrompt == "prompt 65")

        h.event("UserPromptSubmit", "root", 66, extra: ["transcript_path": h.file(id).path, "prompt": "child prompt"])
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions["root"]?.lastPrompt == "prompt 65")
        #expect(h.tree.map(\.id) == [id])
    }

    @Test func replayOfOlderUntaggedSpoolIsIdempotentAfterDeferredClassification() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let childID = "20202020-2020-2020-2020-202020202020"
        try h.rollout(childID, parent: "root", root: "root", nickname: "Ada")
        let spool = h.home.appendingPathComponent("spool")
        let root = agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time)
        try CodexRootSpool.save(root, at: spool.appendingPathComponent("root.json"))
        let worker = agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + 1,
                                   extra: ["transcript_path": h.file(childID).path, "tool_name": "Read"])
        try JSONSerialization.data(withJSONObject: worker).write(to: spool.appendingPathComponent("\(childID).json"))

        for _ in 0..<2 {
            h.store.loadSpool(at: spool)
            work.drain()
            deliveries.drain()
            deadlines.drain()
            #expect(Set(h.store.sessions.keys) == ["root"])
            #expect(h.tree.map(\.id) == [childID])
            #expect(h.store.sessions["root"]?.attentionFrom == childID)
        }
    }

    @Test func socketReplaySkipsTheLiveRootEventButRecoversItsWorkerRequests() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("PreToolUse", "root", 3, extra: ["tool_name": "Read"])
        let spool = h.home.appendingPathComponent("spool")
        let root = spool.appendingPathComponent("root.json")
        for (name, offset) in [("Interrupt", 0.25), ("UserPromptSubmit", 1), ("Stop", 3)] {
            let time = h.time + offset
            try CodexRootSpool.save(agentEnvelope(name, session: "root", agent: "codex", ts: time), at: root)
        }
        for (worker, offset) in [("interrupted", 0.125), ("stale", 0.5), ("current", 2)] {
            let request = agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + offset,
                                        extra: ["agent_id": worker, "tool_name": "Bash",
                                                "tool_input": ["command": "swift build", "description": "Build the app"]])
            try CodexSpool.save(request, in: spool, home: h.home)
        }

        h.store.loadSpool(at: spool)
        #expect(h.store.sessions["root"]?.attentionFrom == "current")
        #expect(!h.tree.map(\.id).contains("interrupted"))
        h.event("PostToolUse", "root", 4, child: "current",
                extra: ["tool_name": "Bash", "tool_input": ["command": "swift build"], "tool_use_id": "build"])
        #expect(h.store.sessions["root"]?.attention == nil, "The spooled cutoff suppressed the older request")
        h.event("SubagentStop", "root", 5, child: "stale")
        h.event("SubagentStop", "root", 5, child: "current")
        #expect(h.store.sessions["root"]?.phase == .working, "The equal-timestamp Stop never replaced the live event")
        #expect(h.store.sessions["root"]?.updatedAt == at(h.time + 3))
    }

    @Test(arguments: [true, false])
    func dismissedSessionsRejectPendingBatchesAfterSameIDRevives(newerFinishesFirst: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let oldChild = "20202020-2020-2020-2020-202020202020"
        let newChild = "30303030-3030-3030-3030-303030303030"
        try h.rollout(oldChild, parent: "root", root: "root", nickname: "Old")
        try h.rollout(newChild, parent: "root", root: "root", nickname: "New")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()
        h.event("PreToolUse", "root", 1, extra: ["transcript_path": h.file(oldChild).path, "tool_name": "Read"])
        h.event("SessionEnd", "root", 2)
        work.drain()
        h.store.dismiss("root")
        #expect(h.store.sessions["root"] == nil)

        h.event("SessionStart", "root", 3)
        h.event("PreToolUse", "root", 4, extra: ["transcript_path": h.file(newChild).path, "tool_name": "Read"])
        h.event("Stop", "root", 5)
        try #require(deadlines.count == 2)
        deadlines.runFirst()
        #expect(h.store.sessions["root"]?.basePhase == .idle)
        work.drain()
        if newerFinishesFirst {
            deliveries.runLast()
            #expect(h.tree.map(\.id) == [newChild])
        }
        deliveries.drain()
        #expect(h.tree.map(\.id) == [newChild])
        #expect(h.store.sessions["root"]?.basePhase == .yourTurn)
        #expect(h.store.sessions["root"]?.phase == .working)
    }

    @Test func cancelledReplayStillPrunesExpiredSessions() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let childID = "20202020-2020-2020-2020-202020202020"
        try h.rollout(childID, parent: "root", root: "root")
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        let spool = h.home.appendingPathComponent("spool")
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        let worker = agentEnvelope("PreToolUse", session: "root", agent: "codex", ts: h.time + 1,
                                   extra: ["transcript_path": h.file(childID).path, "tool_name": "Read"])
        let expired = agentEnvelope("Stop", session: "expired-replay", agent: "codex",
                                    ts: h.time - 2 * Liveness.idleExpiry)
        try JSONSerialization.data(withJSONObject: worker).write(to: spool.appendingPathComponent("worker.json"))
        try JSONSerialization.data(withJSONObject: expired).write(to: spool.appendingPathComponent("expired.json"))
        h.store.loadSpool(at: spool)
        #expect(h.store.sessions["expired-replay"] != nil)
        h.store.remove("root")
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions.isEmpty)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions.isEmpty)
        h.event("SessionStart", "root", 2)
        #expect(h.tree.isEmpty)
    }

    @Test func olderHostedHookKeepsOrphanedNodeVisibleUntilItsParentArrives() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("leaf", parent: "in-between", nickname: "Ada")
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "leaf", role: "default")
        #expect(h.tree.map(\.id) == ["leaf"])
        #expect(h.tree.first?.agent.parentID == nil)
        try h.rollout("in-between", parent: "root", role: "explorer")
        h.event("SubagentStart", "root", 2, child: "in-between")
        #expect(h.tree.map(\.id) == ["in-between"])
        #expect(h.tree.first?.children.map(\.id) == ["leaf"])
        #expect(Set(h.store.sessions.keys) == ["root"])
    }

    @Test(arguments: [false, true], [false, true])
    func nestedHooksResolveThroughKnownWorkersWithoutRollouts(oversized: Bool, rootFirst: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        if oversized {
            try h.rollout("parent", parent: "root", padding: CodexRollout.subagentHeaderLimit)
            try h.rollout("leaf", parent: "parent", padding: CodexRollout.subagentHeaderLimit)
        }
        h.event("SessionStart", "other", 0)
        if rootFirst { h.event("SessionStart", "root", 0) }
        h.event("SubagentStart", "parent", 2, child: "leaf", replay: true)
        #expect(h.store.runningSubagentTotal == 0)
        h.event("SubagentStart", "root", 1, child: "parent", replay: true)
        if !rootFirst {
            #expect(h.store.runningSubagentTotal == 0)
            h.event("SessionStart", "root", 0)
        }
        #expect(Set(h.store.sessions.keys) == ["root", "other"])
        #expect(h.tree.map(\.id) == ["leaf", "parent"])
        #expect(h.tree.allSatisfy { $0.children.isEmpty })
        #expect(h.store.sessions["other"]?.subagents.isEmpty == true)
        #expect(h.store.runningSubagentTotal == 2)

        h.event("SubagentStop", "root", 3, child: "parent")
        #expect(h.tree.map(\.id) == ["leaf"])
        h.event("SessionEnd", "root", 4)
        h.event("SessionStart", "root", 5)
        #expect(h.tree.isEmpty)
        #expect(h.store.runningSubagentTotal == 0)
    }

    @Test func nestedHookStaysVisibleAsItsRolloutArrives() throws {
        let work = Jobs(), deliveries = Jobs(), retries = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                metadataRetry: retries.add))
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "parent")
        h.event("SubagentStart", "parent", 2, child: "leaf")
        work.drain()
        deliveries.drain()
        #expect(h.tree.map(\.id) == ["leaf", "parent"])
        #expect(retries.count == 2)

        try h.rollout("parent", parent: "root", nickname: "Atlas")
        try h.rollout("leaf", parent: "parent", nickname: "Ada")
        retries.drain()
        deliveries.drain()
        work.drain()
        deliveries.drain()
        #expect(h.tree.map(\.id) == ["parent"])
        #expect(h.tree.first?.agent.displayLabel == "Atlas")
        #expect(h.tree.first?.children.first?.agent.displayLabel == "Ada")
        #expect(h.store.runningSubagentTotal == 2)
    }

    @Test func activeWorkerKeepsItsHookAncestryAfterAQuietParentExpires() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "parent", replay: true)
        h.event("SubagentStart", "parent", 3, child: "leaf", replay: true)
        h.store.prune(now: at(h.time + 2 + AgentSession.subagentExpiry), alive: { _ in true })
        #expect(h.tree.map(\.id) == ["leaf"])
        #expect(h.store.runningSubagentTotal == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func pruningAnExpiredWorkerPreservesOnlyNewerReceipts(workerWriteIsNewer: Bool, lockIsHeld: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = try h.ownSpool()
        let worker = UUID().uuidString
        let file = spool.appendingPathComponent("\(worker).json")
        let start = h.time - AgentSession.subagentExpiry
        h.event("SessionStart", "root", 0)
        h.store.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: start,
                                    extra: ["agent_id": worker]))
        #expect(h.tree.map(\.id) == [worker])
        let saved = agentEnvelope("PreToolUse", session: "root", agent: "codex",
                                  ts: workerWriteIsNewer ? h.time : start,
                                  extra: ["agent_id": worker, "tool_name": "Read"])
        try CodexSpool.save(saved, in: spool, home: h.home)
        let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
        defer { try? lock.close() }
        if lockIsHeld { try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0) }

        h.store.prune(now: at(h.time + 1), alive: { _ in true })
        #expect(h.tree.isEmpty)
        if lockIsHeld {
            #expect(CodexSpool.hasPending(in: spool))
            #expect(FileManager.default.fileExists(atPath: file.path))
            try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)
            try CodexSpool.recover(in: spool, home: h.home)
        }
        if workerWriteIsNewer {
            let record = try #require(CodexSpool.read(file))
            #expect(CodexSpool.timestamp(record) == at(h.time))
            h.store.ingest(record, replay: true)
            #expect(h.tree.map(\.id) == [worker])
        } else {
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func unresolvedHooksWaitForAWitnessedRootEvenWhenThereIsOnlyOneSession() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "other", 1, child: "parent", replay: true)
        h.event("SubagentStart", "parent", 2, child: "leaf", replay: true)
        h.event("SubagentStart", "cycle-one", 3, child: "cycle-two", replay: true)
        h.event("SubagentStart", "cycle-two", 4, child: "cycle-one", replay: true)
        #expect(h.tree.isEmpty)
        #expect(h.store.runningSubagentTotal == 0)
        h.event("SessionStart", "other", 0)
        #expect(h.store.sessions["other"]?.subagentTree.map(\.id) == ["leaf", "parent"])
        #expect(h.tree.isEmpty)
        #expect(h.store.runningSubagentTotal == 2)
    }

    @Test func lateRootTakesItsChildBackFromTheHostedFallback() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("worker", parent: "other")
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "worker", replay: true)
        #expect(h.tree.map(\.id) == ["worker"])
        h.event("SessionStart", "other", 0)
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["other"]?.subagentTree.map(\.id) == ["worker"])
        #expect(h.store.runningSubagentTotal == 1)
    }

    @Test func outOfOrderSubagentStartCorrectsAgeWithoutOvertakingActivity() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", "root", 3, child: "worker", turn: "current",
                extra: ["tool_name": "Read"])
        h.event("SubagentStart", "root", 1, child: "worker", turn: "current", replay: true)
        #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
        #expect(h.tree.first?.agent.lastSeenAt == at(h.time + 3))
        #expect(h.tree.first?.agent.tool?.name == "Read")
        #expect(h.store.sessions["root"]?.attentionFrom == "worker")
        h.event("SubagentStop", "root", 4, child: "worker", turn: "current")
        h.event("SubagentStart", "root", 2, child: "worker", turn: "earlier", replay: true)
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test func staleWorkerHookDoesNotReplaceNewerSessionHint() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("PostToolUse", "root", 3, child: "worker", extra: ["tool_name": "Read"])
        h.event("SubagentStart", "unknown-parent", 1, child: "worker", replay: true)
        #expect(h.tree.map(\.id) == ["worker"])
        #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
        #expect(Set(h.store.sessions.keys) == ["root"])
    }

    @Test func revivedWorkerResetsElapsedTimeAndActivityForTheNewTurn() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("worker", parent: "root", nickname: "Atlas")
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "worker", turn: "first")
        h.event("PermissionRequest", "root", 2, child: "worker", turn: "first", extra: ["tool_name": "Read"])
        h.event("SubagentStop", "root", 3, child: "worker", turn: "first")
        h.event("UserPromptSubmit", "root", 6, child: "worker", turn: "second")
        #expect(h.tree.first?.agent.startedAt == at(h.time + 6))
        #expect(h.tree.first?.agent.tool == nil)
        #expect(h.tree.first?.agent.displayLabel == "Atlas")
        #expect(h.store.sessions["root"]?.attention == nil)

        h.event("SubagentStart", "root", 1, child: "worker")
        h.event("PermissionRequest", "root", 7, child: "worker", turn: "first", extra: ["tool_name": "Write"])
        #expect(h.tree.first?.agent.startedAt == at(h.time + 6))
        #expect(h.tree.first?.agent.tool == nil)
        h.event("SubagentStart", "root", 5, child: "worker", turn: "second")
        #expect(h.tree.first?.agent.startedAt == at(h.time + 5))
        #expect(h.tree.first?.agent.lastSeenAt == at(h.time + 6))
    }

    @Test(arguments: [true, false], [true, false])
    func workerSpoolRetainsEachRunAcrossWriteOrderAndRestart(reverse: Bool, inferred: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "12121212-3434-5656-7878-909090909090"
        if inferred { try h.rollout(worker, parent: "root", nickname: "Atlas") }
        let spool = h.home.appendingPathComponent("spool")
        let file = spool.appendingPathComponent("\(worker).json")
        try CodexRootSpool.save(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time),
                                at: spool.appendingPathComponent("root.json"))
        let start = agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: h.time + 1,
                                  extra: ["agent_id": worker, "turn_id": "first"])
        let transcript = inferred ? ["transcript_path": h.file(worker).path] : ["agent_id": worker]
        let tool = agentEnvelope("PostToolUse", session: worker, agent: "codex", ts: h.time + 2,
                                 extra: transcript.merging(["tool_name": "Read"]) { _, tool in tool })
        let stopIdentity = inferred ? ["agent_transcript_path": h.file(worker).path] : ["agent_id": worker]
        let stop = agentEnvelope("SubagentStop", session: "root", agent: "codex", ts: h.time + 4,
                                 extra: stopIdentity.merging(["turn_id": "first"]) { _, turn in turn })
        func save(_ envelope: [String: Any]) throws {
            try CodexSpool.save(envelope, in: spool, home: h.home)
        }
        func restart() -> SessionStore {
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            store.codexHome = h.home
            store.loadSpool(at: spool)
            return store
        }

        // Older Bellhop versions wrote the raw envelope. The first replacement must still read it.
        try JSONSerialization.data(withJSONObject: reverse ? tool : start).write(to: file)
        try save(reverse ? start : tool)
        let active = restart()
        #expect(active.sessions["root"]?.subagents.first?.startedAt == at(h.time + 1))
        #expect(active.sessions["root"]?.subagents.first?.tool?.name == "Read")
        #expect(Set(active.sessions.keys) == ["root"])

        for envelope in reverse ? [stop, tool] : [tool, stop] { try save(envelope) }
        #expect(restart().runningSubagentTotal == 0)
        let restartTurn = agentEnvelope("UserPromptSubmit", session: "root", agent: "codex", ts: h.time + 6,
                                        extra: ["agent_id": worker, "turn_id": "second"])
        try save(restartTurn)
        let resumed = restart()
        resumed.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: h.time + 2,
                                     extra: ["agent_id": worker]))
        #expect(resumed.sessions["root"]?.subagents.first?.startedAt == at(h.time + 6))
        #expect(resumed.sessions["root"]?.subagents.first?.tool == nil)

        let staleEnd = agentEnvelope("SessionEnd", session: worker, agent: "codex", ts: h.time + 5,
                                     extra: transcript)
        try save(staleEnd)
        #expect(restart().runningSubagentTotal == 1)
        let end = agentEnvelope("SessionEnd", session: worker, agent: "codex", ts: h.time + 7,
                                extra: transcript)
        try save(end)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(Set(restart().sessions.keys) == ["root"])
        #expect(restart().runningSubagentTotal == 0)
    }

    @Test func workerSessionEndPreventsOlderWritesFromRestoringTheWorker() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        try CodexRootSpool.save(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time),
                                at: spool.appendingPathComponent("root.json"))
        let closed = spool.appendingPathComponent("closed.json")
        func save(_ name: String, worker: String, time: Double) throws {
            let event = agentEnvelope(name, session: "root", agent: "codex", ts: h.time + time,
                                      extra: ["agent_id": worker, "tool_name": "Read"])
            try CodexSpool.save(event, in: spool, home: h.home)
        }
        try save("SubagentStart", worker: "closed", time: 1)
        try save("SessionEnd", worker: "closed", time: 7)
        try save("PostToolUse", worker: "closed", time: 6)
        try save("PostToolUse", worker: "closed", time: 7)
        try save("PostToolUse", worker: "unrelated", time: 5)
        #expect(!FileManager.default.fileExists(atPath: closed.path))
        h.store.loadSpool(at: spool)
        #expect(h.tree.map(\.id) == ["unrelated"])

        try save("PostToolUse", worker: "closed", time: 8)
        try save("SubagentStart", worker: "closed", time: 6)
        let restarted = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        restarted.codexHome = h.home
        restarted.loadSpool(at: spool)
        let agents = restarted.sessions["root"]?.subagents ?? []
        #expect(agents.map(\.id) == ["closed", "unrelated"])
        #expect(agents.first?.startedAt == at(h.time + 8))
    }

    @Test(arguments: [false, true])
    func coldReplayRecoversAnEndDeferredByAHeldLock(worker: Bool) throws {
        let retry = Jobs()
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }, metadataRetry: retry.add)
        let h = try Harness(store: store)
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let id = worker ? "worker" : "root"
        let fields = worker ? ["agent_id": id] : [:]
        let start = agentEnvelope(worker ? "SubagentStart" : "SessionStart", session: "root",
                                  agent: "codex", ts: h.time, extra: fields)
        let end = agentEnvelope("SessionEnd", session: "root", agent: "codex", ts: h.time + 1, extra: fields)
        if worker {
            try CodexSpool.save(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time),
                                in: spool, home: h.home)
        }
        try CodexSpool.save(start, in: spool, home: h.home)
        let file = spool.appendingPathComponent("\(id).json")
        let original = try Data(contentsOf: file)

        let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
        defer { try? lock.close() }
        try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        try CodexSpool.save(end, in: spool, home: h.home)
        #expect(try Data(contentsOf: file) == original)
        #expect(CodexSpool.hasPending(in: spool))
        h.store.loadSpool(at: spool)
        #expect(retry.count == 1)
        #expect(h.store.sessions.isEmpty)
        try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)

        retry.drain()
        #expect(!CodexSpool.hasPending(in: spool))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(Set(h.store.sessions.keys) == (worker ? ["root"] : []))
        #expect(h.store.runningSubagentTotal == 0)
        try CodexSpool.save(start, in: spool, home: h.home)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [false, true])
    func pendingActivityCannotUndoALaterEndOrDismissal(dismiss: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        // A root can still be replayed after the worker watermark's former 30-minute window.
        let earlier = h.time - 31 * 60
        let start = agentEnvelope("SessionStart", session: "root", agent: "codex", ts: earlier)
        try CodexSpool.save(start, in: spool, home: h.home)
        let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
        defer { try? lock.close() }
        try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let tool = agentEnvelope("PostToolUse", session: "root", agent: "codex", ts: earlier + 1)
        try CodexSpool.save(tool, in: spool, home: h.home)
        try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)

        if dismiss {
            try CodexSpool.discard("root", worker: false, in: spool, home: h.home, at: at(earlier + 2))
        } else {
            let end = agentEnvelope("SessionEnd", session: "root", agent: "codex", ts: earlier + 2)
            try CodexSpool.save(end, in: spool, home: h.home)
        }
        h.store.loadSpool(at: spool)
        #expect(h.store.sessions.isEmpty)
        #expect(!CodexSpool.hasPending(in: spool))
        #expect(!FileManager.default.fileExists(atPath: spool.appendingPathComponent("root.json").path))
    }

    @Test func uncontendedDismissalDoesNotCreatePendingWork() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let start = agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time)
        try CodexSpool.save(start, in: spool, home: h.home)
        try CodexSpool.discard("root", worker: false, in: spool, home: h.home, at: at(h.time + 1))
        #expect(!CodexSpool.hasPending(in: spool))
        h.store.loadSpool(at: spool)
        #expect(h.store.sessions.isEmpty)
    }

    @Test(arguments: ["claude", "codex"])
    func liveEndSupersedesAQueuedSpoolSnapshot(provider: String) throws {
        let delivery = Jobs()
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: delivery.add)
        let h = try Harness(store: store)
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let codex = agentEnvelope("SessionStart", session: "other", agent: "codex", ts: h.time)
        try CodexSpool.save(codex, in: spool, home: h.home)
        let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
        defer { try? lock.close() }
        try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        try CodexSpool.save(codex, in: spool, home: h.home)
        try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)

        let ended = spool.appendingPathComponent("ended.json")
        let start = agentEnvelope("SessionStart", session: "ended", agent: provider, ts: h.time)
        try JSONSerialization.data(withJSONObject: start).write(to: ended)
        h.store.loadSpool(at: spool)
        #expect(delivery.count == 1)
        try FileManager.default.removeItem(at: ended)
        h.store.ingest(agentEnvelope("SessionEnd", session: "ended", agent: provider, ts: h.time))
        let missed = agentEnvelope("UserPromptSubmit", session: "during-bind", agent: "claude", ts: h.time + 2)
        try JSONSerialization.data(withJSONObject: missed).write(to: spool.appendingPathComponent("during-bind.json"))
        h.store.loadSpool(at: spool)
        #expect(delivery.count == 1)
        delivery.drain()
        #expect(Set(h.store.sessions.keys) == ["other", "during-bind"])
    }

    @Test func deferredPromptRetainsItsCutoffWithoutReplacingANewerTool() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        let start = agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time)
        try CodexSpool.save(start, in: spool, home: h.home)
        let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
        defer { try? lock.close() }
        try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let prompt = agentEnvelope("UserPromptSubmit", session: "root", agent: "codex", ts: h.time + 1)
        try CodexSpool.save(prompt, in: spool, home: h.home)
        try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)
        let tool = agentEnvelope("PostToolUse", session: "root", agent: "codex", ts: h.time + 2)
        try CodexSpool.save(tool, in: spool, home: h.home)

        h.store.loadSpool(at: spool)
        let record = try #require(CodexSpool.read(spool.appendingPathComponent("root.json")))
        #expect(CodexRootSpool.requestCutoff(in: record) == CodexRootSpool.requestCutoff(in: prompt))
        #expect(record["ts"] as? Double == tool["ts"] as? Double)
    }

    @Test func inferredWorkerSpoolReusesItsVerifiedHeaderForReplay() throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "12121212-3434-5656-7878-909090909090"
        try h.rollout(worker, parent: "parent", root: "root")
        let path = h.file(worker)
        let fields = ["transcript_path": path.path]
        let tool = agentEnvelope("PostToolUse", session: worker, agent: "codex", ts: h.time, extra: fields)
        var workers = CodexWorkerSpool(home: h.home)
        #expect(workers.workerID(in: tool) == worker)
        try FileManager.default.removeItem(at: path)

        let unrelated = agentEnvelope("PostToolUse", session: "other", agent: "codex", ts: h.time, extra: fields)
        #expect(workers.workerID(in: unrelated) == nil)
        let file = h.home.appendingPathComponent("spool/\(worker).json")
        try workers.save(tool, workerID: worker, at: file)
        let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(CodexWorkerRun.snapshot(in: record)?.sessionHint == "root")
    }

    @Test(arguments: [false, true])
    func verifiedWorkerSpoolReplaysWithoutItsRollout(ownSessionID: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let worker = "12121212-3434-5656-7878-909090909090"
        try h.rollout(worker, parent: "root")
        let spool = h.home.appendingPathComponent("spool")
        let childFile = spool.appendingPathComponent("\(worker).json")
        try CodexRootSpool.save(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time),
                                at: spool.appendingPathComponent("root.json"))
        let tool = agentEnvelope("PermissionRequest", session: ownSessionID ? worker : "root",
                                 agent: "codex", ts: h.time + 2,
                                 extra: ["transcript_path": h.file(worker).path, "tool_name": "Read"])
        try CodexSpool.save(tool, in: spool, home: h.home)
        try FileManager.default.removeItem(at: h.file(worker))

        let wrongName = spool.appendingPathComponent("other-worker.json")
        try FileManager.default.moveItem(at: childFile, to: wrongName)
        h.store.loadSpool(at: spool)
        #expect(Set(h.store.sessions.keys) == ["root"])
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.attention == nil)

        try FileManager.default.moveItem(at: wrongName, to: childFile)
        h.store.loadSpool(at: spool)
        #expect(Set(h.store.sessions.keys) == ["root"])
        #expect(h.tree.map(\.id) == [worker])
        #expect(h.tree.first?.agent.startedAt == at(h.time + 2))
        #expect(h.store.sessions["root"]?.attentionFrom == worker)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
    }

    @Test func untaggedLegacyWorkerToolUsesVerifiedRolloutOnly() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "12121212-3434-5656-7878-909090909090"
        try h.rollout(id, parent: "root", nickname: "Curie")
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", id, 1,
                extra: ["transcript_path": h.file(id).path, "tool_name": "Read"])
        #expect(h.tree.map(\.id) == [id])
        #expect(h.tree.first?.agent.displayLabel == "Curie")
        #expect(Set(h.store.sessions.keys) == ["root"])
    }

    @Test func stoppingANestedParentPromotesItsSurvivorToTheSessionRoot() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("grandparent", parent: "root", role: "explorer")
        try h.rollout("parent", parent: "grandparent", role: "explorer")
        try h.rollout("leaf", parent: "parent", role: "worker")
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 0.5, child: "grandparent", turn: "g1")
        h.event("SubagentStart", "root", 1, child: "parent", turn: "p1")
        h.event("SubagentStart", "root", 2, child: "leaf", turn: "l1")
        h.event("Stop", "root", 3)
        h.event("SubagentStop", "root", 4, child: "parent", turn: "p1")
        #expect(Set(h.tree.map(\.id)) == ["grandparent", "leaf"])
        #expect(h.tree.allSatisfy { $0.children.isEmpty && $0.agent.holds })
        #expect(h.store.runningSubagentTotal == 2)
        #expect(h.store.sessions["root"]?.phase == .working)
        h.event("SubagentStop", "root", 5, child: "leaf", turn: "l1")
        h.event("SubagentStop", "root", 5.1, child: "grandparent", turn: "g1")
        h.event("PostToolUse", "root", 4.5, child: "leaf", turn: "l1", replay: true)
        h.event("PostToolUse", "root", 6, child: "leaf", turn: "l1")
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.phase == .yourTurn)
        h.event("PreToolUse", "root", 7, child: "leaf", turn: "l2")
        #expect(h.store.runningSubagentTotal == 1)
        h.event("SessionEnd", "root", 8)
        #expect(h.store.sessions.isEmpty)
        h.event("SessionStart", "root", 9)
        #expect(h.tree.isEmpty)
    }

    @Test func fallbackDistinguishesDefaultRoleSiblingsAndKeepsFullRoles() throws {
        let h = try Harness()
        defer { h.clean() }
        let role = String(repeating: "validation-role", count: 10)
        try h.rollout("long-role", parent: "root", role: role)
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "worker-one-abcdef", role: "default")
        h.event("SubagentStart", "root", 2, child: "worker-two-abcdef", role: "default")
        h.event("SubagentStart", "root", 3, child: "long-role", role: "default")
        h.event("PostToolUse", "root", 4, child: "long-role", role: "worker")
        #expect(h.tree.first?.agent.type == role)
        #expect(h.tree.first?.agent.displayLabel == String(role.prefix(80)))
        let fallback = h.tree.dropFirst().map(\.agent)
        #expect(fallback.map(\.type) == ["default", "default"])
        #expect(Set(fallback.map(\.displayLabel)).count == 2)
        #expect(fallback.allSatisfy { $0.displayLabel.hasPrefix("Subagent ") })
    }

    @Test func childPermissionAndProgressKeepRootToolAndAttentionIndependent() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", "root", 1, extra: ["tool_name": "Read"])
        h.event("SubagentStart", "root", 2, child: "worker", role: "test")
        h.event("PermissionRequest", "root", 3, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attentionFrom == "worker")
        #expect(h.store.sessions["root"]?.phase == .attention)
        #expect(h.store.sessions["root"]?.tool?.name == "Read")
        h.event("PostToolUse", "root", 4, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attention == nil)
        h.event("PermissionRequest", "root", 5, extra: ["tool_name": "Write"])
        h.event("PostToolUse", "root", 6, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("PermissionRequest", "root", 7, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attentionFrom == nil)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("PreToolUse", "root", 8, child: "worker", extra: ["tool_name": "AskUserQuestion",
                 "tool_input": ["questions": [["question": "Which file?"]]]])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("PostToolUse", "root", 9, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
    }

    @Test func rootPermissionCompletionRevealsTheStillWaitingWorker() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("PermissionRequest", "root", 1, extra: ["tool_name": "Write", "tool_use_id": "write"])
        h.event("PermissionRequest", "root", 2, extra: ["tool_name": "Read", "tool_use_id": "read"])
        h.event("PermissionRequest", "root", 3, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")

        h.event("PostToolUse", "root", 4, extra: ["tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("PostToolUse", "root", 5, extra: ["tool_name": "Write", "tool_use_id": "write"])
        #expect(h.store.sessions["root"]?.attentionFrom == "worker")
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        h.event("PostToolUse", "root", 6, child: "worker", extra: ["tool_name": "Bash"])
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test func workerCompletionsAffectOnlyTheirOwnRequestsEvenWhenOvertaken() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        let write = ["tool_name": "Write", "tool_use_id": "write"]
        let bash = ["tool_name": "Bash", "tool_use_id": "bash"]
        let read = ["tool_name": "Read", "tool_use_id": "read"]
        h.event("PermissionRequest", "root", 1, child: "worker", role: "Current", turn: "run", extra: write)
        h.event("PreToolUse", "root", 3, child: "worker", turn: "run", extra: read)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("PostToolUse", "root", 4, child: "worker", turn: "run", extra: read)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")

        h.event("PermissionRequest", "different-parent", 2, child: "worker", role: "Older", turn: "run", extra: bash)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(h.tree.first?.agent.tool?.name == "Read")
        #expect(h.tree.first?.agent.lastSeenAt == at(h.time + 4))
        #expect(h.tree.first?.agent.type == "Current")
        h.event("PostToolUse", "root", 5, child: "worker", turn: "run", extra: bash)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")

        h.event("PermissionRequest", "root", 3, child: "worker", turn: "run", extra: read)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        h.event("SubagentStop", "root", 6, child: "worker", turn: "run")
        h.event("PermissionRequest", "root", 7, child: "worker", turn: "next", extra: bash)
        h.event("PermissionRequest", "root", 4, child: "worker", turn: "run", extra: write)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        h.event("PostToolUse", "root", 8, child: "worker", turn: "next", extra: bash)
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test func workerRequestsForTheSameToolAreMatchedByCallID() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        let first: [String: Any] = ["tool_name": "Bash", "tool_use_id": "first", "tool_input": ["command": "echo first"]]
        let second: [String: Any] = ["tool_name": "Bash", "tool_use_id": "second", "tool_input": ["command": "echo second"]]
        h.event("PermissionRequest", "root", 1, child: "worker", extra: first)
        h.event("PermissionRequest", "root", 2, child: "worker", extra: second)
        #expect(h.store.sessions["root"]?.attention?.detail == "echo second")
        h.event("PostToolUse", "root", 3, child: "worker", extra: ["tool_name": "Bash", "tool_use_id": "second"])
        #expect(h.store.sessions["root"]?.attention?.detail == "echo first")
        h.event("PostToolUseFailure", "root", 4, child: "worker", extra: ["tool_name": "Bash", "tool_use_id": "first"])
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func staleWorkersCannotReturnAfterTheRootLifetimeEnds(replay: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 1)
        h.event("SubagentStart", "root", 2, child: "stale")
        h.event("SessionEnd", "root", 4)
        h.event("PermissionRequest", "root", 3, child: "stale", extra: ["tool_name": "Write"], replay: replay)
        h.event("PermissionRequest", "root", 6, child: "fresh", extra: ["tool_name": "Read"], replay: replay)
        h.event("SessionStart", "root", 5)
        h.event("PermissionRequest", "root", 3, child: "stale", extra: ["tool_name": "Write"], replay: replay)
        #expect(h.tree.map(\.id) == ["fresh"])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
    }

    @Test(arguments: [false, true])
    func rootInterruptRejectsLateWorkerActivityAndKeepsLaterWorkers(interruptArrivesLast: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "old")
        h.event("PermissionRequest", "root", 2, child: "old", extra: ["tool_name": "Write"])
        if !interruptArrivesLast { h.event("Interrupt", "root", 4) }
        h.event("PostToolUse", "root", 5)
        h.event("SubagentStart", "root", 6, child: "new")
        if interruptArrivesLast { h.event("Interrupt", "root", 4) }

        h.event("SubagentStart", "root", 3, child: "late-start")
        h.event("PreToolUse", "root", 4, child: "old", extra: ["tool_name": "Read"])
        #expect(h.tree.map(\.id) == ["new"])
        #expect(h.store.sessions["root"]?.attention == nil)

        h.event("SubagentStart", "root", 7, child: "old")
        #expect(h.tree.map(\.id) == ["old", "new"])
        #expect(h.tree.first?.agent.startedAt == at(h.time + 7))
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func spoolRecoveryKeepsAnInterruptOvertakenByLaterRootActivity(deferred: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        func save(_ name: String, _ offset: Double, child: String? = nil) throws {
            let event = agentEnvelope(name, session: "root", agent: "codex", ts: h.time + offset,
                                      extra: child.map { ["agent_id": $0] } ?? [:])
            try CodexSpool.save(event, in: spool, home: h.home)
        }
        try save("SessionStart", 0)
        try save("SubagentStart", 1, child: "old")
        if deferred {
            let lock = try FileHandle(forUpdating: spool.appendingPathComponent(".codex-root-spool.lock"))
            defer { try? lock.close() }
            try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            try save("Interrupt", 4)
            #expect(CodexSpool.hasPending(in: spool))
            try #require(flock(lock.fileDescriptor, LOCK_UN) == 0)
        } else {
            try save("Interrupt", 4)
        }
        try save("PostToolUse", 5)
        try save("SubagentStart", 6, child: "new")
        try save("PreToolUse", 3, child: "old")
        try save("SubagentStart", 2, child: "late-start")

        h.store.loadSpool(at: spool)
        #expect(!CodexSpool.hasPending(in: spool))
        #expect(h.tree.map(\.id) == ["new"])
        let root = try #require(CodexSpool.read(spool.appendingPathComponent("root.json")))
        #expect(CodexSpool.timestamp(root) == at(h.time + 5))
    }

    @Test(arguments: ["SessionEnd", "Interrupt"], [true, false])
    func unclassifiedWorkerTerminalKeepsTheRootAndSiblingAfterReplay(_ boundary: String, journaled: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let root = "a1010101-1010-1010-1010-101010101010"
        let worker = "20202020-2020-2020-2020-202020202020"
        let spool = h.home.appendingPathComponent("spool")
        func save(_ envelope: [String: Any]) throws { try CodexSpool.save(envelope, in: spool, home: h.home) }
        try save(agentEnvelope("SessionStart", session: root, agent: "codex", ts: h.time))
        try save(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: h.time + 1,
                               extra: ["agent_id": "sibling", "tool_name": "Read"]))
        let uncertain = agentEnvelope(boundary, session: root, agent: "codex", ts: h.time + 2,
                                      extra: ["transcript_path": h.file(worker).path])
        if journaled {
            let journal = spool.appendingPathComponent(".codex-pending")
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
            let receipt = try JSONSerialization.data(withJSONObject: ["id": root, "envelope": uncertain])
            try receipt.write(to: journal.appendingPathComponent("\(UUID().uuidString).json"))
            #expect(CodexSpool.hasPending(in: spool))
        } else {
            try save(uncertain)
        }

        h.store.loadSpool(at: spool)
        #expect(!CodexSpool.hasPending(in: spool))
        #expect(CodexSpool.rootEnds(in: spool).isEmpty)
        let snapshot = try #require(CodexSpool.read(spool.appendingPathComponent("\(root).json")))
        #expect(CodexRootSpool.interruptCutoff(in: snapshot) == nil)
        #expect(h.store.sessions[root]?.subagents.map(\.id) == ["sibling"])
        #expect(h.store.sessions[root]?.attentionFrom == "sibling")

        try save(agentEnvelope(boundary, session: root, agent: "codex", ts: h.time + 3,
                               extra: ["transcript_path": h.file(root).path]))
        let restored = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        restored.codexHome = h.home
        restored.loadSpool(at: spool)
        if boundary == "SessionEnd" {
            #expect(restored.sessions[root] == nil)
            #expect(CodexSpool.rootEnds(in: spool)[root] == at(h.time + 3))
        } else {
            #expect(restored.sessions[root]?.subagents.isEmpty == true)
            #expect(restored.sessions[root]?.attention == nil)
        }
    }

    @Test(arguments: ["SessionEnd", "Interrupt"])
    func lateWorkerMetadataCannotAttachOldWorkToTheResumedRoot(_ boundary: String) throws {
        let retries = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() },
                                                metadataRetry: retries.add))
        defer { h.clean() }
        let stale = "44444444-4444-4444-4444-444444444444"
        h.event("SessionStart", "root", 1)
        h.event(boundary, "root", 4)
        h.event("SubagentStart", "unknown-parent", 2, child: stale)
        h.event("PermissionRequest", "unknown-parent", 3, child: stale, extra: ["tool_name": "Write"])
        h.event("SessionStart", "root", 5)
        try h.rollout(stale, parent: "root", root: "root")
        retries.drain()
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.attention == nil)
    }

    @Test func spoolReplayUsesThePersistedRootEndAcrossAppRestarts() throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        func save(_ name: String, _ offset: Double, session: String = "root", child: String? = nil) throws {
            let extra = child.map { ["agent_id": $0] } ?? [:]
            let event = agentEnvelope(name, session: session, agent: "codex", ts: h.time + offset, extra: extra)
            try CodexSpool.save(event, in: spool, home: h.home)
        }
        try save("SessionStart", 1)
        try save("SubagentStart", 2, child: "stale")
        try save("SessionEnd", 4)
        try save("SessionStart", 5)
        try save("SubagentStart", 6, child: "fresh")

        #expect(h.store.sessions.isEmpty)
        #expect(FileManager.default.fileExists(atPath: spool.appendingPathComponent("stale.json").path))
        h.store.loadSpool(at: spool)
        #expect(h.tree.map(\.id) == ["fresh"])
    }

    @Test(arguments: [true, false])
    func restoresPendingChildPermissionInEitherReplayOrder(childFirst: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let root = { h.event("SessionStart", "root", 0, replay: true) }
        let child = {
            h.event("PermissionRequest", "root", 1, child: "worker", extra: ["tool_name": "Bash"], replay: true)
        }
        if childFirst { child(); root() } else { root(); child() }
        #expect(h.store.sessions["root"]?.attentionFrom == "worker")
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(h.store.sessions["root"]?.phase == .attention)
    }

    @Test(arguments: [true, false], [true, false])
    func rootToolActivityPreservesPendingWorkerPermission(childFirst: Bool, replay: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let rootTools = {
            h.event("PreToolUse", "root", 3, extra: ["tool_name": "Read"], replay: replay)
            h.event("PostToolUse", "root", 4, extra: ["tool_name": "Read"], replay: replay)
        }
        let child = {
            h.event("PermissionRequest", "root", 2, child: "worker",
                    extra: ["tool_name": "Bash"], replay: replay)
        }
        h.event("SessionStart", "root", 0, replay: replay)
        if childFirst { child(); rootTools() } else { rootTools(); child() }
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(h.store.sessions["root"]?.phase == .attention)
        h.event("UserPromptSubmit", "root", 5, replay: replay)
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.store.sessions["root"]?.phase == .working)
    }

    @Test(arguments: [true, false])
    func replayIgnoresResolvedAndOvertakenChildPermissions(childFirst: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let root = { h.event("UserPromptSubmit", "root", 2, replay: true) }
        let children = {
            h.event("PermissionRequest", "root", 1, child: "stale", extra: ["tool_name": "Bash"], replay: true)
            h.event("SubagentStop", "root", 4, child: "resolved", turn: "turn", replay: true)
            h.event("PermissionRequest", "root", 3, child: "resolved", turn: "turn",
                    extra: ["tool_name": "Read"], replay: true)
        }
        if childFirst { children(); root() } else { root(); children() }
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.store.sessions["root"]?.phase == .working)
    }

    @Test(arguments: [true, false])
    func rootRequestCutoffSurvivesOverwrittenSpoolAndOutOfOrderWrites(toolFirst: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let directory = h.home.appendingPathComponent("spool")
        let rootFile = directory.appendingPathComponent("root.json")
        let prompt = agentEnvelope("UserPromptSubmit", session: "root", agent: "codex", ts: h.time + 2)
        let tool = agentEnvelope("PostToolUse", session: "root", agent: "codex", ts: h.time + 3)
        for event in toolFirst ? [tool, prompt] : [prompt, tool] {
            try CodexRootSpool.save(event, at: rootFile)
        }
        let rootRecord = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: rootFile)) as? [String: Any])
        let rootEvent = try #require(rootRecord["event"] as? [String: Any])
        #expect(rootEvent["hook_event_name"] as? String == "PostToolUse")
        #expect(CodexRootSpool.requestCutoff(in: rootRecord) == CodexRootSpool.requestCutoff(in: prompt))

        func spool(_ name: String, _ event: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: event)
            try data.write(to: directory.appendingPathComponent("\(name).json"))
        }
        try spool("old", agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + 1,
                                      extra: ["agent_id": "old", "tool_name": "Bash"]))
        try spool("new", agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + 2.5,
                                      extra: ["agent_id": "new", "tool_name": "Write"]))
        // The unrelated root uses a legacy envelope with no cutoff metadata.
        try spool("other", agentEnvelope("Stop", session: "other", agent: "codex", ts: h.time + 4))
        try spool("other-child", agentEnvelope("PermissionRequest", session: "other", agent: "codex",
                                              ts: h.time + 1, extra: ["agent_id": "other-child", "tool_name": "Read"]))
        h.store.loadSpool(at: directory)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
        #expect(h.store.sessions["other"]?.attention?.title == "Allow Read?")
        h.event("PostToolUse", "root", 5, child: "new", extra: ["tool_name": "Write"])
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.store.sessions["other"]?.attention?.title == "Allow Read?")

        let stop = agentEnvelope("Stop", session: "root", agent: "codex", ts: h.time + 7)
        try CodexRootSpool.save(stop, at: rootFile)
        let end = agentEnvelope("SessionEnd", session: "root", agent: "codex", ts: h.time + 6)
        try CodexRootSpool.save(end, at: rootFile)
        let stoppedRecord = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: rootFile)) as? [String: Any])
        #expect(CodexRootSpool.requestCutoff(in: stoppedRecord) == CodexRootSpool.requestCutoff(in: prompt))
        h.event("Stop", "root", 7)
        h.event("SessionEnd", "root", 6)
        #expect(h.store.sessions["root"] != nil)

        let finalEnd = agentEnvelope("SessionEnd", session: "root", agent: "codex", ts: h.time + 8)
        try CodexRootSpool.save(finalEnd, at: rootFile)
        #expect(!FileManager.default.fileExists(atPath: rootFile.path))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("other.json").path))
    }

    @Test(arguments: [false, true])
    func ignoresCyclicEdgesAndKeepsBothAgentsUnderTheirKnownHost(sharedRoot: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("atlas", parent: "ada", nickname: "Atlas")
        try h.rollout("ada", parent: "atlas", nickname: "Ada")
        h.event("SessionStart", "root", 0)
        if !sharedRoot { h.event("SessionStart", "other", 0) }
        h.event("SubagentStart", "root", 1, child: "atlas")
        h.event("SubagentStart", sharedRoot ? "root" : "other", 2, child: "ada")
        let otherTree = h.store.sessions["other"]?.subagentTree ?? []
        #expect(Set(h.tree.map(\.id)) == (sharedRoot ? ["atlas", "ada"] : ["atlas"]))
        #expect(otherTree.map(\.id) == (sharedRoot ? [] : ["ada"]))
        #expect((h.tree + otherTree).allSatisfy { $0.children.isEmpty && $0.agent.parentID == nil })
        #expect(Set(h.store.sessions.keys) == (sharedRoot ? ["root"] : ["root", "other"]))
        #expect(h.store.runningSubagentTotal == 2)
    }

    @Test(arguments: [true, false])
    func verifiedUntaggedWorkerDoesNotModifySharedRootActivity(hosted: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "12121212-3434-5656-7878-909090909090"
        try h.rollout(id, parent: "root", root: hosted ? "root" : nil, nickname: "Curie")
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", "root", 1, extra: ["tool_name": "Read"])
        h.event("PreToolUse", "root", 2,
                extra: ["transcript_path": h.file(id).path, "tool_name": "Write", "model": "child-model"])
        #expect(h.tree.map(\.id) == [id])
        #expect(h.tree.first?.agent.tool?.name == "Write")
        #expect(h.store.sessions["root"]?.tool?.name == "Read")
        #expect(h.store.sessions["root"]?.model == nil)
        h.event("SessionEnd", "root", 3, extra: ["transcript_path": h.file(id).path])
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.tool?.name == "Read")
    }

    @Test func legacyParentFallbackCannotOverridePersistedRoot() throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "12121212-3434-5656-7878-909090909090"
        try h.rollout(id, parent: "root", root: "different-root")
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", "root", 1, extra: ["transcript_path": h.file(id).path, "tool_name": "Write"])
        #expect(h.tree.isEmpty)
        #expect(h.store.sessions["root"]?.tool?.name == "Write")
    }

    @Test(arguments: [false, true], ["PostToolUse", "SessionEnd"])
    func verifiedWorkerTakesItsFallbackApprovalBeforeApplyingTheNextEvent(unrelatedFirst: Bool, completion: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "12121212-3434-5656-7878-909090909090"
        let transcript = h.file(id).path
        h.event("SessionStart", "root", 0)
        h.event("PreToolUse", "root", 1, extra: ["transcript_path": transcript, "tool_name": "Read", "tool_use_id": "read"])
        h.event("PermissionRequest", "root", 2,
                extra: ["transcript_path": transcript, "tool_name": "Read", "tool_use_id": "read"])
        #expect(h.tree.map(\.id) == [transcript])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")

        try h.rollout(id, parent: "root", nickname: "Ada")
        if unrelatedFirst {
            h.event("PostToolUse", "root", 3,
                    extra: ["transcript_path": transcript, "tool_name": "Write", "tool_use_id": "other"])
            #expect(h.tree.map(\.id) == [id])
            #expect(h.tree.first?.agent.startedAt == at(h.time + 1))
            #expect(h.store.sessions["root"]?.waitingSubagentIDs == [id])
            #expect(h.store.sessions["root"]?.attention?.title == "Allow Read?")
        }
        h.event(completion, "root", 4, extra: ["transcript_path": transcript, "tool_name": "Read", "tool_use_id": "read"])
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.tree.map(\.id) == (completion == "SessionEnd" ? [] : [id]))
    }

    @Test(arguments: [false, true], ["PostToolUse", "PostToolUseFailure"])
    func verifiedWorkerClearsItsFallbackEscalationOnCommandOnlyCompletion(replay: Bool, completion: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let id = "12121212-3434-5656-7878-909090909090"
        let transcript = h.file(id).path
        let command = "echo fixture-approval"
        h.event("SessionStart", "root", 0, replay: replay)
        h.event("PermissionRequest", "root", 1,
                extra: ["transcript_path": transcript, "tool_name": "Bash",
                        "tool_input": ["command": command, "description": "Run the fixture?",
                                       "sandbox_permissions": "require_escalated"]], replay: replay)
        #expect(h.tree.map(\.id) == [transcript])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")

        try h.rollout(id, parent: "root", nickname: "Ada")
        h.event("PostToolUse", "root", 2, extra: ["transcript_path": transcript, "tool_name": "Bash",
                                                 "tool_input": ["command": "echo unrelated-fixture"]], replay: replay)
        #expect(h.tree.map(\.id) == [id])
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [id])
        h.event(completion, "root", 3, extra: ["transcript_path": transcript, "tool_name": "Bash",
                                              "tool_input": ["command": command]], replay: replay)
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.store.sessions["root"]?.waitingSubagentIDs.isEmpty == true)
    }

    @Test(arguments: [false, true], ["Stop", "StopFailure"])
    func rootFailureClearsOnlyOlderVerifiedWorkerApprovals(replay: Bool, boundary: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let spool = h.home.appendingPathComponent("spool")
        var events = [agentEnvelope("SessionStart", session: "root", agent: "codex", ts: h.time)]
        events.append(agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + 1,
                                    extra: ["agent_id": "old", "tool_name": "Read"]))
        events.append(agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: h.time + 3,
                                    extra: ["agent_id": "new", "tool_name": "Write"]))
        events.append(agentEnvelope(boundary, session: "root", agent: "codex", ts: h.time + 2))
        if replay {
            for event in events { try CodexSpool.save(event, in: spool, home: h.home) }
            h.store.loadSpool(at: spool)
        } else {
            for event in events { h.store.ingest(event) }
        }
        let expected: Set<String> = boundary == "StopFailure" ? ["new"] : ["old", "new"]
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == expected)
        #expect(Set(h.tree.map(\.id)) == expected)
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Write?")
    }

    @Test func unknownAndUnrelatedRolloutsRemainOrdinaryRootSessions() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("ordinary", parent: "other", root: "ordinary")
        h.event("SessionStart", "ordinary", 0, extra: ["transcript_path": h.file("ordinary").path])
        h.event("SessionStart", "unknown", 1, extra: ["transcript_path": h.file("missing").path])
        #expect(Set(h.store.sessions.keys) == ["ordinary", "unknown"])
        #expect(h.store.runningSubagentTotal == 0)
    }

    @Test func validatesRolloutIdentityAndBoundsTheFirstRecord() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("worker", parent: "root", nickname: "Other")
        #expect(CodexRollout.subagentMeta(path: h.file("worker").path, id: "claimed", home: h.home) == nil)
        #expect(CodexRollout.subagentMeta(path: h.file("worker").path, id: "worker",
                                        home: h.home.appendingPathComponent("other")) == nil)
        try h.rollout("oversize", parent: "root", nickname: "Other", padding: CodexRollout.subagentHeaderLimit)
        #expect(CodexRollout.subagentMeta(path: h.file("oversize").path, id: "oversize", home: h.home) == nil)
        let alias = h.file("alias")
        let outside = h.home.appendingPathComponent("rollout-worker.jsonl")
        try FileManager.default.copyItem(at: h.file("worker"), to: outside)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        #expect(CodexRollout.subagentMeta(path: alias.path, id: "worker", home: h.home) == nil)
    }

    @Test func rolloutPathsMatchTheHomeAsSpelledBeforeAnyLinkIsResolved() throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("worker", parent: "root")
        let link = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: h.home)
        defer { try? FileManager.default.removeItem(at: link) }
        let viaLink = link.appendingPathComponent("sessions/rollout-worker.jsonl").path
        #expect(CodexRollout.subagentMeta(path: viaLink, id: "worker", home: link)?.parentID == "root")
        // Refused on its spelling alone, so a store left on the default home never looks inside it.
        #expect(CodexRollout.subagentMeta(path: h.file("worker").path, id: "worker", home: link) == nil)
        #expect(CodexRollout.subagentMeta(path: viaLink, id: "worker", home: h.home) == nil)
    }

    @Test(arguments: ["SessionEnd", "Interrupt"], [true, false])
    func aMainRolloutUnderAnotherUUIDEndsItsRootButAWorkersDoesNot(_ boundary: String, mainThread: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        let thread = "01a24dd4-cccc-7e70-9908-b12799ef1a07"
        try h.rollout(thread, parent: mainThread ? nil : "root")
        h.event("SessionStart", "root", 0)
        h.event("UserPromptSubmit", "root", 1, extra: ["prompt": "go"])
        h.event(boundary, "root", 2, extra: ["transcript_path": h.file(thread).path])
        switch (mainThread, boundary) {
        case (true, "SessionEnd"): #expect(h.store.sessions["root"] == nil)
        case (true, _): #expect(h.store.sessions["root"]?.phase == .yourTurn)
        default:
            #expect(h.store.sessions["root"] != nil)
            #expect(h.store.sessions["root"]?.basePhase == .working)
        }
    }

    @Test(arguments: ["Read", "Bash"])
    func aResumedMainThreadsNextToolClearsItsAnsweredPermission(_ nextTool: String) throws {
        let h = try Harness()
        defer { h.clean() }
        let thread = "01a24dd4-cccc-7e70-9908-b12799ef1a07"
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(thread, parent: nil)
        try h.rollout(worker, parent: "root", root: "root")
        var lookedUp: [String?] = []
        h.store.titleLookup = { _, _, path in
            lookedUp.append(path)
            return nil
        }
        let main = h.file(thread).path
        h.event("SessionStart", "root", 0)
        h.event("UserPromptSubmit", "root", 1, extra: ["transcript_path": main, "prompt": "resumed"])
        #expect(lookedUp.last == main)
        h.event("PermissionRequest", "root", 2, extra: ["transcript_path": main, "tool_name": "Bash",
                                                        "tool_input": ["command": "make"]])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")

        // Another thread moving on proves nothing about the root's request.
        h.event("PreToolUse", "root", 3, extra: ["transcript_path": h.file(worker).path, "tool_name": "Read",
                                                 "tool_use_id": "w", "tool_input": ["file_path": "/w"]])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(h.store.sessions["root"]?.attentionFrom == nil)

        let input: [String: Any] = nextTool == "Read" ? ["file_path": "/notes"] : ["command": "ls"]
        h.event("PreToolUse", "root", 4, extra: ["transcript_path": main, "tool_name": nextTool,
                                                 "tool_use_id": "next", "tool_input": input])
        #expect(h.store.sessions["root"]?.attention == nil)
        #expect(h.store.sessions["root"]?.phase == .working)
        #expect(h.store.sessions["root"]?.tool?.name == nextTool)
        #expect(h.tree.map(\.id) == [worker])
    }

    @Test func aMainThreadIsReadOnceAndNeverHeldBehindAStalledWorkerRead() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let thread = "01a24dd4-cccc-7e70-9908-b12799ef1a07"
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(thread, parent: nil)
        try h.rollout(worker, parent: "root", root: "root")
        let main = h.file(thread).path
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        h.event("UserPromptSubmit", "root", 1, extra: ["transcript_path": main, "prompt": "resumed"])
        #expect(deadlines.count == 1)
        work.drain()
        deliveries.drain()
        deadlines.drain()
        #expect(h.store.sessions["root"]?.lastPrompt == "resumed")

        h.event("PreToolUse", "root", 2, extra: ["transcript_path": main, "tool_name": "Read", "tool_use_id": "r",
                                                 "tool_input": ["file_path": "/notes"]])
        #expect(deadlines.count == 0)
        #expect(h.store.sessions["root"]?.tool?.name == "Read")
        work.drain()
        deliveries.drain()

        h.event("PermissionRequest", "root", 3, extra: ["transcript_path": h.file(worker).path, "tool_name": "Bash",
                                                        "tool_use_id": "w", "tool_input": ["command": "test"]])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions["root"]?.attention == nil)
        h.event("PermissionRequest", "root", 4, extra: ["transcript_path": main, "tool_name": "Bash",
                                                        "tool_input": ["command": "make"]])
        #expect(h.store.sessions["root"]?.attention?.title == "Allow Bash?")
        #expect(h.store.sessions["root"]?.attention?.detail == "make")
        #expect(h.store.sessions["root"]?.attentionFrom == nil)

        work.drain()
        deliveries.drain()
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [worker])
        #expect(h.tree.map(\.id) == [worker])
    }

    @Test func aFullHoldDropsWorkerActivityBeforeAnApproval() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", root: "root")
        let path = h.file(worker).path
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        h.event("PermissionRequest", "root", 1, extra: ["transcript_path": path, "tool_name": "Bash",
                                                        "tool_use_id": "w", "tool_input": ["command": "make"]])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        for index in 0...64 {
            h.event("PostToolUse", "root", 2 + Double(index) / 100,
                    extra: ["transcript_path": path, "tool_name": "Read", "tool_use_id": "r\(index)",
                            "tool_input": ["file_path": "/f\(index)"]])
        }
        #expect(h.store.sessions["root"]?.attention == nil)
        work.drain()
        deliveries.drain()
        #expect(h.store.sessions["root"]?.attention?.detail == "make")
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [worker])
    }

    @Test func aHoldFullOfApprovalsShowsTheOldestInsteadOfDroppingIt() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", root: "root")
        let path = h.file(worker).path
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        func ask(_ index: Int) {
            h.event("PermissionRequest", "root", 1 + Double(index) / 100,
                    extra: ["transcript_path": path, "tool_name": "Bash", "tool_use_id": "w\(index)",
                            "tool_input": ["command": "step \(index)"]])
        }
        ask(0)
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        for index in 1..<64 { ask(index) }
        #expect(h.store.sessions["root"]?.attention == nil)
        ask(64)
        #expect(h.store.sessions["root"]?.attention?.detail == "step 0")

        work.drain()
        deliveries.drain()
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [worker])
        #expect(h.tree.map(\.id) == [worker])
        h.event("PostToolUse", "root", 3, extra: ["transcript_path": path, "tool_name": "Bash", "tool_use_id": "w0",
                                                  "tool_input": ["command": "step 0"]])
        #expect(h.store.sessions["root"]?.attention?.detail != "step 0")
        #expect(h.store.sessions["root"]?.waitingSubagentIDs == [worker])
    }

    @Test(arguments: [false, true])
    func aHeldApprovalShowsWhenTheReadNeverLands(readable: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        if readable { try h.rollout(worker, parent: "root", root: "root") }
        let path = h.file(worker).path
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        h.event("PermissionRequest", "root", 1, extra: ["transcript_path": path, "tool_name": "Bash",
                                                        "tool_use_id": "w", "tool_input": ["command": "make"]])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions["root"]?.attention == nil)
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        #expect(h.store.sessions["root"]?.attention?.detail == "make")
        #expect(h.store.sessions["root"]?.attentionFrom != nil)
        #expect(h.store.sessions["root"]?.basePhase == .idle)

        work.drain()
        deliveries.drain()
        #expect(h.store.sessions["root"]?.attention?.detail == "make")
        #expect(h.store.sessions["root"]?.waitingSubagentIDs.count == 1)
        #expect(deadlines.count == 0)
    }

    @Test(arguments: ["Stop", "UserPromptSubmit", "Interrupt", "StopFailure"])
    func aHeldPathOnlyApprovalLandsAsIfItHadNotWaited(_ boundary: String) throws {
        enum Landing: CaseIterable { case inOrder, afterStalledRead, atFinalTimeout }
        func outcome(_ landing: Landing) throws -> (String?, Phase?, Int) {
            let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
            let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                    scheduleRolloutFallback: deadlines.add))
            defer { h.clean() }
            let path = h.file("20202020-2020-2020-2020-202020202020").path
            h.event("SessionStart", "root", 0)
            h.event("UserPromptSubmit", "root", 1, extra: ["prompt": "go"])
            work.drain()
            deliveries.drain()
            h.event("PermissionRequest", "root", 2, extra: ["transcript_path": path, "tool_name": "Bash",
                                                            "tool_use_id": "w", "tool_input": ["command": "make"]])
            if landing == .inOrder {
                work.drain()
                deliveries.drain()
            } else {
                try #require(deadlines.count == 1)
                deadlines.runFirst()
            }
            h.event(boundary, "root", 3, extra: boundary == "UserPromptSubmit" ? ["prompt": "next"] : [:])
            if landing == .atFinalTimeout {
                try #require(deadlines.count == 1)
                deadlines.runFirst()
            }
            work.drain()
            deliveries.drain()
            let row = h.store.sessions["root"]
            return (row?.attention?.detail, row?.phase, row?.waitingSubagentIDs.count ?? 0)
        }
        // A path-only worker's prompt is its own thread's: the root's Stop or next prompt leaves it, and
        // only a failed or interrupted turn ends it.
        let ends = boundary == "Interrupt" || boundary == "StopFailure"
        let expected = try outcome(.inOrder)
        #expect(expected.0 == (ends ? nil : "make"))
        #expect(expected.2 == (ends ? 0 : 1))
        for landing in [Landing.afterStalledRead, .atFinalTimeout] {
            let actual = try outcome(landing)
            #expect(actual.0 == expected.0, "\(landing)")
            #expect(actual.2 == expected.2, "\(landing)")
            // The ended turn's cutoff drops the late worker event whole, so no worker row keeps the session
            // working; in order the row came first and stays until it expires.
            #expect(actual.1 == (ends ? (boundary == "Interrupt" ? .yourTurn : .error) : expected.1), "\(landing)")
        }
    }

    @Test func aKnownWorkerPathIsReadOnceAndNeverHoldsTheRoot() throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let worker = "20202020-2020-2020-2020-202020202020"
        try h.rollout(worker, parent: "root", root: "root")
        let path = h.file(worker).path
        h.event("SessionStart", "root", 0)
        work.drain()
        deliveries.drain()

        h.event("PreToolUse", "root", 1, extra: ["transcript_path": path, "tool_name": "Read", "tool_use_id": "r1",
                                                 "tool_input": ["file_path": "/one"]])
        #expect(deadlines.count == 1)
        work.drain()
        deliveries.drain()
        deadlines.drain()
        #expect(h.tree.map(\.id) == [worker])

        h.event("PreToolUse", "root", 2, extra: ["transcript_path": path, "tool_name": "Read", "tool_use_id": "r2",
                                                 "tool_input": ["file_path": "/two"]])
        #expect(deadlines.count == 0)
        #expect(work.count == 0)
        #expect(h.tree.first?.agent.tool?.summary == "two")
        h.event("UserPromptSubmit", "root", 3, extra: ["prompt": "next"])
        #expect(h.store.sessions["root"]?.lastPrompt == "next")
        #expect(h.tree.map(\.id) == [worker])

        // Another thread's path is still read before anything is placed.
        let other = "30303030-3030-3030-3030-303030303030"
        try h.rollout(other, parent: "root", root: "root")
        h.event("PreToolUse", "root", 4, extra: ["transcript_path": h.file(other).path, "tool_name": "Read",
                                                 "tool_use_id": "o1", "tool_input": ["file_path": "/other"]])
        #expect(deadlines.count == 1)
        #expect(work.count == 1)
    }

    @Test(arguments: [true, false])
    func anEndHeldPastTheGiveUpStillLandsWithALateRead(mainThread: Bool) throws {
        let work = Jobs(), deliveries = Jobs(), deadlines = Jobs()
        let h = try Harness(store: SessionStore(metadataWork: work.add, metadataDelivery: deliveries.add,
                                                scheduleRolloutFallback: deadlines.add))
        defer { h.clean() }
        let thread = "01a24dd4-cccc-7e70-9908-b12799ef1a07"
        if mainThread {
            try h.rollout(thread, parent: nil)
        } else {
            try h.rollout(thread, parent: "root", root: "root")
        }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "sibling")
        work.drain()
        deliveries.drain()

        h.event("SessionEnd", "root", 2, extra: ["transcript_path": h.file(thread).path])
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        try #require(deadlines.count == 1)
        deadlines.runFirst()
        // Given up on: the path alone cannot prove the end is the root's, so nothing ends yet.
        #expect(h.store.sessions["root"] != nil)
        #expect(h.tree.map(\.id) == ["sibling"])

        work.drain()
        deliveries.drain()
        if mainThread {
            #expect(h.store.sessions["root"] == nil)
        } else {
            #expect(h.store.sessions["root"] != nil)
            #expect(h.tree.map(\.id) == ["sibling"])
        }
    }

    @Test func theDefaultHarnessHoldsRetriesInsteadOfRunningThemLater() throws {
        let h = try Harness()
        defer { h.clean() }
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "worker")
        #expect(h.retries.count == 1)
        #expect(h.deadlines.count == 0)
    }

    @Test(arguments: [false, true])
    func subagentLabelsUseTheLastMeaningfulPathComponent(hosted: Bool) throws {
        let h = try Harness()
        defer { h.clean() }
        try h.rollout("named", parent: "root", root: hosted ? "root" : nil,
                      path: "/root/older/inspect-hooks/ Default /subagent/", nickname: "Atlas")
        try h.rollout("generic", parent: "root", root: hosted ? "root" : nil,
                      path: "/root/default/subagent/", nickname: "Curie")
        h.event("SessionStart", "root", 0)
        h.event("SubagentStart", "root", 1, child: "named")
        h.event("SubagentStart", "root", 2, child: "generic")
        #expect(h.tree.first { $0.id == "named" }?.agent.displayLabel == "inspect-hooks")
        #expect(h.tree.first { $0.id == "generic" }?.agent.displayLabel == "Curie")
    }
}
