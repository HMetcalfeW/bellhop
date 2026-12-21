import Foundation
import os
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct ReturnBriefTests {
    private final class Fixture {
        let ui = IslandUI()
        let store: SessionStore
        let external: ExternalNoticeStore
        var time = at(0)

        init(store: SessionStore? = nil, now: @escaping @Sendable () -> Int64 = { 100 }) {
            _ = TestEnv.support
            self.store = store ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            external = ExternalNoticeStore(now: now, scheduleFlush: { _, _ in {} }, deliverMain: { _ in })
            self.store.clock = { [unowned self] in time }
        }

        var brief: ReturnBrief { ui.returnBrief }
        var presentation: ReturnBriefPresentation {
            ReturnBriefPresentation.make(ui, store: store, snapshot: external.activeSnapshot())
        }
        var rows: [ReturnBriefPresentation.Row] { presentation.rows }
        var question: ReturnBriefPresentation.Question? { presentation.question }
        var sessionIDs: [String] {
            rows.compactMap {
                if case .returnBriefSession(let id, _) = $0.target { return id }
                return nil
            }
        }
        var signalIDs: [String] {
            rows.compactMap {
                if case .returnBriefSignal(let receipt) = $0.target { return receipt.key.id }
                return nil
            }
        }

        func sample(_ away: Bool, _ seconds: Double) {
            time = at(seconds)
            brief.sample(isAway: away, store: store, external: external)
        }

        func send(_ name: String, _ session: String, _ seconds: Double, agent: String = "claude",
                  extra: [String: Any] = [:], replay: Bool = false, synthetic: Bool = false) {
            time = at(seconds)
            var message = agentEnvelope(name, session: session, agent: agent, ts: seconds, extra: extra)
            if synthetic { message["synthetic"] = true }
            store.ingest(message, replay: replay)
        }

        func publish(_ notices: [ExternalNotice], source: String = "doorman") {
            let ack = external.applySnapshot(source: source, notices: notices,
                                             generation: external.currentListenerGeneration)
            #expect(ack == .snapshotOK(accepted: notices.count))
        }
    }

    @Test func returnPublishesOnlyLiveActivityFromItsAbsence() {
        let h = Fixture()
        h.send("PreToolUse", "already-waiting", 1, extra: askQuestion)
        h.send("Stop", "already-finished", 2)
        h.sample(false, 3)
        h.sample(true, 4)
        h.send("PreToolUse", "ask", 5, extra: askQuestion)
        h.send("PreToolUse", "answered", 6, extra: askQuestion)
        h.send("PostToolUse", "answered", 7, extra: askQuestion)
        h.send("StopFailure", "failed", 8)
        h.send("StopFailure", "retried", 9)
        h.send("UserPromptSubmit", "retried", 10)
        h.send("Stop", "retried", 11)
        h.send("Stop", "spooled", 12, replay: true)
        h.send("Stop", "synthetic", 13, synthetic: true)
        h.send("Interrupt", "interrupted", 14)
        h.sample(true, 15)
        #expect(h.rows.isEmpty)

        h.sample(false, 16)
        h.brief.presentOnOpen()
        #expect(h.question?.entry.sessionID == "ask" && h.question?.entry.at == at(5))
        #expect(h.sessionIDs == ["failed", "retried"])
        #expect(h.rows.map(\.kind) == [.failed, .completed])
        #expect(h.rows.map(\.date) == [at(8), at(11)])
        h.send("PostToolUse", "ask", 17, extra: askQuestion)
        h.send("UserPromptSubmit", "failed", 18)
        h.send("Stop", "new", 19)
        #expect(h.sessionIDs == ["retried"] && h.question == nil)
        h.brief.endPresentation()
        h.sample(false, 20)
        #expect(h.rows.isEmpty)
    }

    @Test func sessionRecapDoesNotCountTowardExternalIndicators() {
        let h = Fixture()
        h.sample(true, 0)
        h.send("Stop", "finished", 1)
        h.send("StopFailure", "failed", 2)
        h.sample(false, 3)

        h.brief.presentOnOpen()
        let recap = ReturnBriefPresentation.make(h.ui, store: h.store, snapshot: nil)
        let pins = PinnedSignals.make(h.ui, snapshot: nil)
        #expect(recap.rows.map(\.kind) == [.failed, .completed])
        #expect(pins.pinned.isEmpty)
        #expect(pins.indicatorCount == 0)
        #expect(Metrics.bodySize(.collapsed, h.ui, [], [], now: h.time, signals: pins) == h.ui.notch)
        #expect(StatusItemContent.make([], now: h.time, signalCount: pins.indicatorCount).isIdle)
    }

    @Test func equalTimeRequestsKeepTheirIdentityWhenOnlyOneIsAnswered() {
        let h = Fixture()
        let first = askQuestion.merging(["tool_use_id": "first"]) { _, value in value }
        let second = askQuestion.merging(["tool_use_id": "second"]) { _, value in value }
        h.send("PreToolUse", "s", 1, extra: first)
        h.sample(false, 1)
        h.sample(true, 1)
        h.send("PreToolUse", "s", 1, extra: second)
        h.sample(false, 1)
        h.brief.presentOnOpen()
        #expect(h.question?.entry.sessionID == "s")
        #expect(h.question?.entry.at == at(1))
        h.send("PostToolUse", "s", 2, extra: second)
        #expect(h.store.sessions["s"]?.phase == .attention)
        #expect(h.presentation.isEmpty)
    }

    @Test func questionAgeUsesTheQualifyingRequestInsideTheFixedWindow() {
        let h = Fixture()
        let first = askQuestion.merging(["tool_use_id": "first"]) { _, value in value }
        let second = askQuestion.merging(["tool_use_id": "second"]) { _, value in value }
        let third = askQuestion.merging(["tool_use_id": "third"]) { _, value in value }
        h.send("PreToolUse", "s", 1, extra: first)
        h.sample(false, 2)
        h.sample(true, 3)
        h.send("PreToolUse", "s", 4, extra: second)
        h.sample(false, 5)
        h.send("PreToolUse", "s", 6, extra: third)
        h.brief.presentOnOpen()
        #expect(h.question?.entry.sessionID == "s")
        #expect(h.question?.entry.at == at(4))
        h.send("PostToolUse", "s", 7, extra: second)
        #expect(h.presentation.isEmpty)
    }

    @Test(arguments: [true, false])
    func priorOutcomeDoesNotComeBackAfterAMissedPrompt(interrupt: Bool) {
        let h = Fixture()
        h.sample(true, 0)
        h.send("Stop", "s", 1)
        h.sample(false, 2)
        h.brief.presentOnOpen()
        #expect(h.sessionIDs == ["s"])
        #expect(h.rows.map(\.kind) == [.completed])

        let tool: [String: Any] = ["tool_name": "Bash", "tool_use_id": "new", "tool_input": ["command": "pwd"]]
        h.send("PreToolUse", "s", 3, extra: tool)
        #expect(h.rows.isEmpty)
        if interrupt {
            h.send("PostToolUseFailure", "s", 4, extra: tool.merging(["is_interrupt": true]) { _, value in value })
        } else {
            h.send("Notification", "s", 4, extra: ["notification_type": "idle_prompt"])
        }
        #expect(h.store.sessions["s"]?.basePhase == .yourTurn)
        #expect(h.rows.isEmpty)
    }

    @Test func acceptingAnOvertakenRequestDoesNotRecordAWorkerOrStaleTerminal() {
        let h = Fixture()
        h.sample(false, 1)
        h.sample(true, 2)
        h.send("SessionStart", "claude", 3)
        h.send("SubagentStart", "claude", 5, extra: ["agent_id": "worker"])
        h.send("PreToolUse", "claude", 4, extra: askQuestion)
        h.send("Stop", "claude", 3)
        h.send("SessionStart", "codex", 6, agent: "codex")
        h.send("SubagentStart", "codex", 7, agent: "codex", extra: ["agent_id": "child"])
        h.send("PermissionRequest", "codex", 8, agent: "codex", extra: [
            "agent_id": "child", "tool_name": "Bash", "tool_use_id": "worker-permission",
            "tool_input": ["command": "pwd"],
        ])
        h.sample(false, 9)
        h.brief.presentOnOpen()
        #expect(h.question?.entry.sessionID == "claude")
        #expect(h.question?.entry.at == at(4))
        #expect(h.rows.isEmpty)
        #expect(h.store.briefActivity["codex"]?.requests.values.map(\.at) == [at(8)])
        h.send("Stop", "codex", 10, agent: "codex", extra: ["agent_id": "child"])
        #expect(h.store.briefActivity["codex"]?.requests.isEmpty ?? true)
        #expect(h.question?.entry.sessionID == "claude")
    }

    @Test func deferredCodexEventUsesTheOriginalReceiptWindow() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() },
                                 scheduleRolloutFallback: { _ in })
        let h = Fixture(store: store)
        let id = "10101010-1010-1010-1010-101010101010"
        let path = TestEnv.temporaryDirectory.appendingPathComponent("rollout-\(id).jsonl").path
        store.codexHome = TestEnv.temporaryDirectory
        h.sample(false, 1)
        h.sample(true, 2)
        h.send("Stop", id, 3, agent: "codex", extra: ["transcript_path": path])
        #expect(store.sessions[id] == nil)
        h.sample(false, 4)
        h.brief.presentOnOpen()
        #expect(h.presentation.isEmpty)
        while !jobs.isEmpty { jobs.removeFirst()() }
        #expect(h.sessionIDs == [id] && h.rows.first?.kind == .completed && h.rows.first?.date == at(3))
    }

    @Test(arguments: [(false, false), (true, true), (true, false)])
    func fallbackRetainsReceiptWhenCodexMetadataConfirmsRole(worker: Bool, hostVisible: Bool) throws {
        var jobs: [() -> Void] = []
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() },
                                 metadataRetry: { _ in }, scheduleRolloutFallback: { deadlines.append($0) })
        let h = Fixture(store: store)
        let id = "20202020-2020-2020-2020-202020202020"
        let root = "host"
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        let rollout = sessions.appendingPathComponent("rollout-\(id).jsonl")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var payload: [String: Any] = ["id": id, "source": "cli"]
        if worker { payload["source"] = ["subagent": ["thread_spawn": ["parent_thread_id": root]]] }
        var metadata = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": payload])
        metadata.append(UInt8(ascii: "\n"))
        try metadata.write(to: rollout)
        store.codexHome = home

        if hostVisible { h.send("SessionStart", root, 0, agent: "codex") }
        h.sample(false, 1)
        h.sample(true, 2)
        var event: [String: Any] = ["transcript_path": rollout.path]
        if worker {
            event["tool_name"] = "Bash"
            event["tool_use_id"] = "worker-ask"
            event["tool_input"] = ["command": "pwd"]
        }
        h.send(worker ? "PermissionRequest" : "Stop", id, 3, agent: "codex", extra: event)
        try #require(!deadlines.isEmpty)
        deadlines.removeFirst()()
        #expect(store.sessions[id] != nil)
        h.sample(false, 4)
        h.brief.presentOnOpen()
        #expect(h.presentation.isEmpty)
        let provisionalOrders = Set(store.briefActivity[id]?.requests.values.map(\.receiptOrder) ?? [])
        if worker {
            #expect(provisionalOrders.count == 1)
            #expect(store.briefActivity[id]?.requests.values.map(\.at) == [at(3)])
        }

        while !jobs.isEmpty { jobs.removeFirst()() }
        if worker {
            let owner = hostVisible ? root : id
            #expect(Set(store.briefActivity[owner]?.requests.values.map(\.receiptOrder) ?? []) == provisionalOrders)
            #expect(Set(store.briefActivity[owner]?.requests.values.map(\.at) ?? []) == [at(3)])
            #expect(h.presentation.isEmpty)
        } else {
            #expect(h.sessionIDs == [id] && h.rows.first?.kind == .completed && h.rows.first?.date == at(3))
        }
    }

    @Test func removingASessionClearsItsOutcomeAcrossIDReuse() {
        let h = Fixture()
        h.sample(true, 0)
        h.send("Stop", "used-again", 1)
        h.sample(false, 2)
        h.brief.presentOnOpen()
        #expect(h.sessionIDs == ["used-again"] && h.rows.first?.kind == .completed)
        h.send("SessionEnd", "used-again", 3)
        h.send("SessionStart", "used-again", 4)
        #expect(h.store.sessions["used-again"] != nil)
        #expect(h.rows.isEmpty)
    }

    @Test func doormanVersionArrivalsAreBoundedByTheReturn() {
        let h = Fixture()
        h.external.activate()
        let old = notice("old")
        h.publish([old])
        h.sample(false, 0)
        h.sample(true, 1)
        let new = notice("new")
        h.publish([old, new])
        h.publish([notice("other")], source: "other")
        h.sample(false, 2)
        h.brief.presentOnOpen()
        #expect(h.signalIDs == ["new"])
        #expect(h.rows.first?.date == Date(timeIntervalSince1970: 100))

        h.publish([old, notice("new", title: "Refreshed"), notice("arrived-after-return")])
        #expect(h.rows.map(\.title) == ["Refreshed"])
        h.publish([old, notice("new", version: "replacement")])
        #expect(h.signalIDs.isEmpty)
        #expect(h.external.activeNoticesSnapshot().contains { $0.id == "new" })
    }

    @Test func doormanSnapshotIsBriefedOnceAndDismissedByVersion() throws {
        let now: Int64 = 1_800_000_000
        let payload = Data("""
            {"kind":"snapshot","notices":[{"detail":"acme/widget","event_id":"dm:example",
            "expires_at_unix":1800021600,"id":"gh:repo:100:pr:42","kind":"ready_to_merge",
            "title":"PR #42 · ready to merge","urgency":"attention","url":"https://github.com/acme/widget/pull/42"}],
            "schema":"bellhop.external.v1","source":"doorman"}
            """.utf8.filter { $0 != 10 })
        let frame = try ExternalWire.decodeFrame(payload, effectiveNowUnix: now)
        guard case .snapshot(let source, let notices) = frame else {
            Issue.record("Expected Doorman snapshot")
            return
        }
        let h = Fixture(now: { now })
        h.external.activate()
        h.sample(true, 0)
        h.publish(notices, source: source)
        h.sample(false, 1)
        h.brief.presentOnOpen()
        #expect(h.signalIDs == ["gh:repo:100:pr:42"])
        h.publish(notices, source: source)
        #expect(h.signalIDs.count == 1)
        let snapshot = h.external.activeSnapshot()
        let recap = ReturnBriefPresentation.make(h.ui, store: h.store, snapshot: snapshot)
        let pins = PinnedSignals.make(h.ui, snapshot: snapshot)
        #expect(recap.rows.count == 1)
        #expect(pins.pinned.map { $0.signal.receipt.key.id } == ["gh:repo:100:pr:42"])
        #expect(pins.indicatorCount == 1)
        #expect(!StatusItemContent.make([], now: h.time, signalCount: pins.indicatorCount).isIdle)
        h.external.dismiss(source: source, id: try #require(notices.first?.id))
        #expect(h.signalIDs.isEmpty)
    }

    @Test func briefDismissalAndListenerRestartDoNotDismissActiveSignals() {
        let h = Fixture()
        h.external.activate()
        h.sample(true, 0)
        h.publish([notice("quiet")])
        h.sample(false, 1)
        h.brief.presentOnOpen()
        #expect(h.signalIDs == ["quiet"])
        h.brief.endPresentation()
        #expect(h.signalIDs.isEmpty)
        #expect(h.external.activeNoticesSnapshot().map(\.id) == ["quiet"])

        h.sample(true, 2)
        h.publish([notice("restarted")])
        h.sample(false, 3)
        h.brief.presentOnOpen()
        #expect(h.signalIDs == ["restarted"])
        h.external.activate()
        #expect(h.signalIDs.isEmpty)
        #expect(h.external.activeNoticesSnapshot().map(\.id) == ["restarted"])
    }

    @Test func expiredAndDismissedSignalsDropFromTheBrief() {
        let clock = OSAllocatedUnfairLock(initialState: Int64(100))
        let h = Fixture(now: { clock.withLock { $0 } })
        h.external.activate()
        h.sample(true, 0)
        h.publish([notice("expires"), notice("dismissed")])
        h.sample(false, 1)
        h.brief.presentOnOpen()
        #expect(h.signalIDs == ["dismissed", "expires"])
        h.external.dismiss(source: "doorman", id: "dismissed")
        #expect(h.signalIDs == ["expires"])
        clock.withLock { $0 = 200 }
        #expect(h.signalIDs.isEmpty)
    }

    @Test func pendingRequestIdentityDoesNotChangeWorkerSnapshotsOrEquality() throws {
        let original = PendingAttention<WorkerAttentionKind>(agentID: nil, attention: .permission, at: at(1))
        let encoded = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(PendingAttention<WorkerAttentionKind>.self, from: encoded)
        #expect(restored == original)
        #expect(restored.briefIdentity != original.briefIdentity)
    }

    @Test func extractingALegacyWorkerPreservesRequestIdentity() throws {
        var requests = ToolAttentionRequests<WorkerAttentionKind>()
        let original = PendingAttention<WorkerAttentionKind>(agentID: "worker", attention: .permission, at: at(1))
        requests.addRequest(original)
        let extracted = requests.extractRequests(from: "worker", thread: nil)
        #expect(requests.pending.isEmpty)
        let request = try #require(extracted.pending.first)
        #expect(request.briefIdentity == original.briefIdentity)
    }

    private func notice(_ id: String, version: String = "1", title: String = "PR update") -> ExternalNotice {
        ExternalNotice(id: id, eventID: version, kind: .readyToMerge, urgency: .attention, title: title,
                       expiresAtUnix: 200, reconcile: true)
    }
}
