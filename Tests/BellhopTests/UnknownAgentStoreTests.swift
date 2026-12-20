import BellhopSupport
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// An envelope from an agent Bellhop has no descriptor for (`future`) goes through the store as an
/// ordinary row, and none of the Claude- or Codex-specific paths treat it as theirs.
@Suite struct UnknownAgentStoreTests {
    init() { _ = TestEnv.support }

    private func makeStore() -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.branchLookup = { _ in nil }
        return store
    }

    /// A store whose metadata lookup reports the VS Code extension as the originator for every
    /// session, whatever the agent: only the code that reads the originator can tell them apart.
    private func makeExtensionStore() -> SessionStore {
        let store = makeStore()
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_vscode") }
        return store
    }

    private func send(_ store: SessionStore, agent: String, _ name: String, session: String, ts: Double,
                      pid: Int? = nil, extra: [String: Any] = [:]) {
        var env = envelope(name, session: session, ts: ts, pid: pid, cwd: "/Users/tester/work/proj", extra: extra)
        env["agent"] = agent
        store.ingest(env)
    }

    @Test func anUnknownAgentLeavesTheHookReceiptsAlone() {
        let store = makeStore()
        send(store, agent: "future", "SessionStart", session: "a1", ts: 1, pid: 4242)
        send(store, agent: "future", "UserPromptSubmit", session: "a1", ts: 2, pid: 4242)
        #expect(store.liveHookAgents.isEmpty)
        for agent in AgentID.shipped { #expect(store.hookReceiptRevision(for: agent) == 0, "\(agent)") }
        #expect(store.sessions["a1"] != nil)
    }

    @Test func aKnownAgentDoesRecordAReceipt() {
        let store = makeStore()
        send(store, agent: "future", "SessionStart", session: "a1", ts: 1, pid: 4242)
        send(store, agent: "claude", "SessionStart", session: "c1", ts: 2, pid: 4343)
        #expect(store.liveHookAgents == [.claude])
        #expect(store.hookReceiptRevision(for: .claude) == 1)
        #expect(store.hookReceiptRevision(for: .codex) == 0)
    }

    @Test func aReceiptFromAntigravityCountsAndOneFromAnUnknownAgentDoesNot() {
        let store = makeStore()
        send(store, agent: "future", "SessionStart", session: "a1", ts: 1, pid: 4242)
        #expect(store.liveHookAgents.isEmpty, "an agent the registry does not list has no hooks to confirm")
        #expect(store.hookReceiptRevision(for: AgentID(rawValue: "future")) == 0)
        send(store, agent: "agy", "SessionStart", session: "g1", ts: 2, pid: 4343)
        #expect(store.liveHookAgents == [.agy])
        #expect(store.hookReceiptRevision(for: .agy) == 1)
    }

    @Test func theRowKeepsTheAgentNameAndTheLabelTheCodeGivesIt() throws {
        let store = makeExtensionStore()
        send(store, agent: "future", "SessionStart", session: "a1", ts: 1, pid: 4242, extra: ["model": "future-pro-1"])
        send(store, agent: "future", "UserPromptSubmit", session: "a1", ts: 2, pid: 4242)
        send(store, agent: "codex", "SessionStart", session: "x1", ts: 3, pid: 4343)
        let row = try #require(store.sessions["a1"])
        #expect(row.agent == "future")
        #expect(row.harnessLabel == "Future")
        // The same originator that makes a Codex row the extension's says nothing about an unknown agent's.
        #expect(row.originator == "codex_vscode")
        #expect(row.origin == .unknown)
        #expect(try #require(store.sessions["x1"]).origin == .vscode)
        #expect(row.modelLabel == ModelNames.display("future-pro-1"))
        #expect(row.phase == .working)
    }

    @Test func aSamePidSessionStartFromAnUnknownAgentEvictsNoRow() {
        let store = makeStore()
        send(store, agent: "claude", "SessionStart", session: "c1", ts: 1, pid: 4242)
        send(store, agent: "future", "SessionStart", session: "a1", ts: 2, pid: 4242)
        #expect(Set(store.sessions.keys) == ["c1", "a1"])
        // The same rule the other way round, and between two unknown rows.
        send(store, agent: "future", "SessionStart", session: "a2", ts: 3, pid: 4242)
        send(store, agent: "claude", "SessionStart", session: "c2", ts: 4, pid: 4242)
        #expect(store.sessions["a1"] != nil)
        #expect(store.sessions["a2"] != nil)
        // Claude's /clear still drops the old Claude row, so the exemption is not a general loss of the rule.
        #expect(store.sessions["c1"] == nil)
        #expect(store.sessions["c2"] != nil)
    }

    @Test func noCodexOnlyLivenessPathAppliesToAnUnknownAgent() throws {
        let store = makeExtensionStore()
        send(store, agent: "future", "SessionStart", session: "a1", ts: 1, pid: 4242)
        send(store, agent: "codex", "SessionStart", session: "x1", ts: 1, pid: 4242)
        let agy = try #require(store.sessions["a1"])
        let codex = try #require(store.sessions["x1"])
        let later = t0.addingTimeInterval(48 * 3600)
        // Both rows carry the extension's originator and no terminal, so only the agent differs.
        #expect(agy.originator == codex.originator)
        #expect(agy.hasTerminal == codex.hasTerminal)
        #expect(Liveness.isExtensionHosted(codex))
        #expect(!Liveness.isExtensionHosted(agy))
        // A Codex row restored from the spool is not vouched for by a live host after a long silence,
        // nor is one the extension runs, restored or not.
        #expect(Liveness.isGone(codex, restored: true, now: later, alive: { _ in true }))
        #expect(Liveness.isGone(codex, restored: false, now: later, alive: { _ in true }))
        #expect(!Liveness.isGone(agy, restored: true, now: later, alive: { _ in true }))
        #expect(!Liveness.isGone(agy, restored: false, now: later, alive: { _ in true }))
        // A dead process still ends it, as for any row with a pid.
        #expect(Liveness.isGone(agy, restored: true, now: later, alive: { _ in false }))
    }
}
