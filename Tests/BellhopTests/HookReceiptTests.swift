import BellhopSupport
import Testing
@testable import Bellhop

@Suite struct HookReceiptTests {
    init() { _ = TestEnv.support }

    private func event(_ name: String, agent: AgentID, ts: Double = 1,
                       extra: [String: Any] = [:]) -> [String: Any] {
        var value = envelope(name, session: agent.rawValue, ts: ts, extra: extra)
        value["agent"] = agent.rawValue
        return value
    }

    @Test(arguments: AgentID.shipped)
    func liveSessionStartConfirmsItsHarnessWithoutAPhaseChange(agent: AgentID) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var transitions = 0
        store.onTransition = { _, _ in transitions += 1 }

        store.ingest(event("SessionStart", agent: agent))

        #expect(transitions == 0)
        #expect(store.liveHookAgents == [agent])
        #expect(store.sessions[agent.rawValue]?.phase == .idle)
    }

    @Test(arguments: [false, true], ["SessionStart", "UserPromptSubmit"])
    func deferredCodexRootAppliesItsTransitionAndAddsTheSessionBeforeItsFirstReceipt(replay: Bool, event: String) throws {
        var work: [() -> Void] = []
        let store = SessionStore(metadataWork: { work.append($0) }, metadataDelivery: { $0() },
                                 scheduleRolloutFallback: { _ in })
        store.codexHome = TestEnv.support
        let root = "11111111-2222-3333-4444-555555555555"
        let transcript = store.codexHome.appendingPathComponent("sessions/rollout-\(root).jsonl")
        var callbacks: [String] = []
        store.onTransition = { session, _ in
            #expect(store.sessions[root]?.phase == session.phase)
            callbacks.append("transition")
        }
        store.onAdd = { session in callbacks.append(session.id) }
        store.onReceipt = { callbacks.append("receipt") }

        let hook = agentEnvelope(event, session: root, agent: "codex", extra: ["transcript_path": transcript.path])
        store.ingest(hook, replay: replay)
        #expect(store.sessions.isEmpty)
        #expect(store.liveHookAgents.isEmpty)
        #expect(callbacks.isEmpty)
        try #require(work.count == 1)

        work.removeFirst()()
        let expected: Phase = event == "SessionStart" ? .idle : .working
        #expect(store.sessions[root]?.phase == expected)
        let liveCallbacks = (expected == .working ? ["transition"] : []) + [root, "receipt"]
        #expect(callbacks == (replay ? [] : liveCallbacks))
        #expect(store.liveHookAgents == (replay ? [] : [.codex]))
    }

    @Test func replayDemoAndRejectedEventsDoNotConfirmEitherHarness() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(event("SessionStart", agent: .codex, ts: 2), replay: true)
        var demo = event("SessionStart", agent: .claude)
        demo["synthetic"] = true
        store.ingest(demo)
        store.ingest(event("UserPromptSubmit", agent: .codex, ts: 1))
        store.ingest(["agent": "codex", "event": ["session_id": "codex"]])
        store.ingest(envelope("SessionStart", session: "unknown-agent"))

        #expect(store.sessions.count == 3)
        #expect(store.liveHookAgents.isEmpty)
        store.ingest(event("SessionEnd", agent: .codex, ts: 3))
        #expect(store.liveHookAgents == [.codex])
        #expect(store.sessions["codex"] == nil)
        store.ingest(event("SessionStart", agent: .claude, ts: 3))
        #expect(store.liveHookAgents == [.codex, .claude])
    }

    @Test func hookActivityPreservesStatusAndUsesTheReceiptOfTheMatchingHarness() {
        var state = SystemSettingsState.nothingInstalled
        #expect(SystemRows.hookActivity(agent: .claude, state, received: false) == nil)
        #expect(SystemRows.hookActivity(agent: .codex, state, received: false) == nil)

        state.hooks[.codex] = .installed
        #expect(SystemRows.hookRow(agent: .claude, state).status == "Not installed")
        #expect(SystemRows.hookActivity(agent: .codex, state, received: false) ==
                "Start or restart Codex to send the first event.")
        #expect(SystemRows.hookActivity(agent: .codex, state, received: true) == "Receiving events")

        state.hooks[.codex] = .notInstalled
        state.hooks[.claude] = .counted(13, of: 13)
        #expect(SystemRows.hookRow(agent: .codex, state).status == "Not installed")
        #expect(SystemRows.hookActivity(agent: .claude, state, received: false) ==
                "Start or restart Claude Code to send the first event.")
        #expect(SystemRows.hookActivity(agent: .claude, state, received: true) == "Receiving events")

        state.running[.claude] = .removing
        state.hooks[.codex] = .needsReload
        #expect(SystemRows.hookActivity(agent: .claude, state, received: true) == nil)
        #expect(SystemRows.hookRow(agent: .codex, state).status == "Restart Codex to load hooks")
        #expect(SystemRows.hookActivity(agent: .codex, state, received: false) == nil)
    }

    @Test func onlyAcceptedLiveCodexWorkerEventsConfirmReceipt() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(event("SessionStart", agent: .codex), replay: true)
        let worker = ["agent_id": "worker", "turn_id": "turn"]
        store.ingest(event("SubagentStart", agent: .codex, ts: 2, extra: worker), replay: true)
        var demo = event("PreToolUse", agent: .codex, ts: 3, extra: worker)
        demo["synthetic"] = true
        store.ingest(demo)
        store.ingest(event("SubagentStart", agent: .codex, ts: 1, extra: worker))
        #expect(store.liveHookAgents.isEmpty)
        #expect(store.hookReceiptRevision(for: .codex) == 0)

        store.ingest(event("SubagentStart", agent: .codex, ts: 4, extra: worker))
        #expect(store.liveHookAgents == [.codex])
        let revision = store.hookReceiptRevision(for: .codex)
        #expect(revision == 1)
        let request = worker.merging(["tool_name": "Write", "tool_use_id": "write"]) { _, new in new }
        store.ingest(event("PermissionRequest", agent: .codex, ts: 5, extra: request))
        store.resetHookReceipt(for: .codex, ifUnchangedSince: revision)
        #expect(store.liveHookAgents == [.codex])
        #expect(store.hookReceiptRevision(for: .codex) == 2)
    }

    @Test func anOvertakenSubagentStopConfirmsReceiptWhenItChangesTheSession() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let agent = ["agent_id": "child", "agent_type": "Explore"]
        store.ingest(event("SubagentStart", agent: .claude, ts: 2, extra: agent), replay: true)
        store.ingest(event("PreToolUse", agent: .claude, ts: 4, extra: ["tool_name": "Read"]), replay: true)
        store.ingest(event("SubagentStop", agent: .claude, ts: 3, extra: ["agent_id": "other"]))
        #expect(store.liveHookAgents.isEmpty)
        store.ingest(event("SubagentStop", agent: .claude, ts: 3, extra: agent))
        #expect(store.liveHookAgents == [.claude])
    }

    @Test func anOvertakenPermissionConfirmsReceiptWhenItAddsARequest() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(event("SessionStart", agent: .claude), replay: true)
        store.ingest(event("PreToolUse", agent: .claude, ts: 3, extra: ["tool_name": "Read"]), replay: true)
        store.ingest(event("PermissionRequest", agent: .claude, ts: 2, extra: [
            "tool_name": "Bash", "tool_use_id": "waiting"
        ]))
        #expect(store.sessions["claude"]?.phase == .attention)
        #expect(store.liveHookAgents == [.claude])
    }
}
