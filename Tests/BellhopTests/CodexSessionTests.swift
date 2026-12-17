import Foundation
import Testing
@testable import Bellhop

/// An envelope like the hook binary writes: agent, pid and tty beside the event payload.
func agentEnvelope(_ name: String, session: String, agent: String = "claude", ts: Double = 1,
                   pid: Int? = nil, tty: String? = nil, cwd: String? = nil,
                   extra: [String: Any] = [:]) -> [String: Any] {
    var e = envelope(name, session: session, ts: ts, pid: pid, cwd: cwd, extra: extra)
    e["agent"] = agent
    if let tty { e["tty"] = tty }
    return e
}

/// Payload shapes captured from a real Codex 0.x hook run (bare of session_title and friends).
private func codex(_ extra: [String: Any] = [:]) -> [String: Any] {
    var ev: [String: Any] = [
        "transcript_path": "/x/rollout.jsonl", "cwd": "/Users/h/proj",
        "model": "gpt-6.2-sol", "permission_mode": "default",
    ]
    for (k, v) in extra { ev[k] = v }
    return ev
}

@Suite struct CodexReducerTests {
    @Test func observedSequenceReduces() {
        var s = session("codex-1")
        let bash: [String: Any] = codex(["tool_name": "Bash", "tool_input": ["command": "echo hi > touched.txt"],
                                         "tool_use_id": "call6"])
        s.apply("SessionStart", codex(["source": "startup"]), at: at(1))
        #expect(s.phase == .idle)
        #expect(s.model == "gpt-6.2-sol")
        #expect(s.title == nil)

        s.apply("UserPromptSubmit", codex(["prompt": "RUNTOOL please"]), at: at(2))
        #expect(s.phase == .working)

        s.apply("PreModelRequest", codex(["kind": "sampling"]), at: at(3))  // not a Bellhop event
        #expect(s.phase == .working)

        s.apply("PreToolUse", bash, at: at(4))
        #expect(s.tool == ToolActivity(name: "Bash", summary: "echo hi > touched.txt"))
        #expect(s.shells.isEmpty)

        s.apply("PermissionRequest", bash, at: at(5))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .permission)
        #expect(s.attention?.title == "Allow Bash?")

        s.apply("PostToolUse", bash, at: at(6))
        #expect(s.phase == .working)
        #expect(s.attention == nil)

        s.apply("Stop", codex(["stop_hook_active": false, "last_assistant_message": "hello from mock"]), at: at(7))
        #expect(s.phase == .yourTurn)
        #expect(s.lastMessage == "hello from mock")
        #expect(s.tool == nil)
    }

    @Test func interruptReturnsToYourTurn() {
        var s = session("codex-2")
        run(&s, [("UserPromptSubmit", codex(["prompt": "go"])), ("Interrupt", codex())])
        #expect(s.phase == .yourTurn)
        #expect(s.tool == nil)
    }

    @Test func sparsePayloadsDoNotCrashOrMove() {
        var s = session("codex-3")
        run(&s, [("PermissionRequest", [:]), ("PostToolUse", [:]), ("Stop", [:])])
        #expect(s.phase == .yourTurn)
        #expect(s.lastMessage == nil)
    }
}

@Suite struct CodexStoreTests {
    init() { _ = TestEnv.support }

    @Test func codexSessionsAreKeyedBySessionId() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "t1", agent: "codex", pid: 900))
        store.ingest(agentEnvelope("UserPromptSubmit", session: "t2", agent: "codex", pid: 900))
        store.ingest(agentEnvelope("Stop", session: "t1", agent: "codex", ts: 2, pid: 900))
        #expect(store.sessions["t1"]?.phase == .yourTurn)
        #expect(store.sessions["t2"]?.phase == .working)
        #expect(store.sessions["t1"]?.agent == "codex")
    }

    @Test func codexSessionStartOnSharedPidEvictsNothing() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "t1", agent: "codex", ts: 1, pid: 900))
        store.ingest(agentEnvelope("SessionStart", session: "t2", agent: "codex", ts: 2, pid: 900))
        store.ingest(agentEnvelope("SessionStart", session: "t3", agent: "codex", ts: 3, pid: 900))
        #expect(Set(store.sessions.keys) == ["t1", "t2", "t3"])
    }

    @Test func claudeClearStillEvictsSamePid() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "old", ts: 1, pid: 777))
        store.ingest(agentEnvelope("SessionStart", session: "new", ts: 2, pid: 777))
        #expect(Set(store.sessions.keys) == ["new"])
    }

    @Test func dedupeNeverCrossesAgents() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "cx", agent: "codex", ts: 1, pid: 555))
        store.ingest(agentEnvelope("SessionStart", session: "cl", agent: "claude", ts: 2, pid: 555))
        #expect(Set(store.sessions.keys) == ["cx", "cl"])
        store.ingest(agentEnvelope("SessionStart", session: "cx2", agent: "codex", ts: 3, pid: 555))
        #expect(Set(store.sessions.keys) == ["cx", "cl", "cx2"])
    }

    @Test func missingAgentDefaultsToClaude() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "a", ts: 1, pid: 321))
        store.ingest(envelope("SessionStart", session: "b", ts: 2, pid: 321))
        #expect(store.sessions["b"]?.agent == "claude")
        #expect(store.sessions["a"] == nil)
    }
}

// MARK: - Liveness

private struct LivenessCase: Sendable, CustomTestStringConvertible {
    var agent: String
    var pid: Int32
    var restored: Bool
    var idleHours: Double
    var alive: Bool
    var gone: Bool
    var testDescription: String {
        "\(agent) pid=\(pid) restored=\(restored) idle=\(idleHours)h alive=\(alive) -> \(gone ? "gone" : "kept")"
    }
}

private func lc(_ agent: String, _ pid: Int32, restored: Bool, idle: Double, alive: Bool, gone: Bool) -> LivenessCase {
    LivenessCase(agent: agent, pid: pid, restored: restored, idleHours: idle, alive: alive, gone: gone)
}

private let livenessTable: [LivenessCase] = [
    // pid > 0, process dead: immediately, either agent, whatever else
    lc("claude", 10, restored: false, idle: 0, alive: false, gone: true),
    lc("claude", 10, restored: true, idle: 0, alive: false, gone: true),
    lc("codex", 10, restored: false, idle: 0, alive: false, gone: true),
    lc("codex", 10, restored: true, idle: 7, alive: false, gone: true),
    // pid <= 0: the idle rule, either agent, alive is irrelevant
    lc("claude", 0, restored: false, idle: 7, alive: true, gone: true),
    lc("claude", 0, restored: false, idle: 1, alive: true, gone: false),
    lc("codex", 0, restored: false, idle: 7, alive: true, gone: true),
    lc("codex", 0, restored: true, idle: 1, alive: true, gone: false),
    lc("claude", -1, restored: true, idle: 7, alive: false, gone: true),
    // Codex, restored, live host: idle expiry
    lc("codex", 10, restored: true, idle: 7, alive: true, gone: true),
    lc("codex", 10, restored: true, idle: 1, alive: true, gone: false),
    // Codex confirmed by a live event: the host vouches
    lc("codex", 10, restored: false, idle: 7, alive: true, gone: false),
    lc("codex", 10, restored: false, idle: 1, alive: true, gone: false),
    // Claude with a live pid never expires by idle, restored or not
    lc("claude", 10, restored: true, idle: 7, alive: true, gone: false),
    lc("claude", 10, restored: false, idle: 7, alive: true, gone: false),
    lc("claude", 10, restored: true, idle: 1, alive: true, gone: false),
]

@Suite struct LivenessTests {
    @Test(arguments: livenessTable)
    fileprivate func isGone(_ c: LivenessCase) {
        var s = session()
        s.agent = c.agent
        s.pid = c.pid
        let now = t0.addingTimeInterval(c.idleHours * 3600)
        #expect(Liveness.isGone(s, restored: c.restored, now: now, alive: { _ in c.alive }) == c.gone)
    }

    @Test func idleBoundaryIsExclusive() {
        var s = session()
        s.pid = 0
        #expect(!Liveness.isGone(s, restored: false, now: t0.addingTimeInterval(Liveness.idleExpiry), alive: { _ in true }))
        #expect(Liveness.isGone(s, restored: false, now: t0.addingTimeInterval(Liveness.idleExpiry + 1), alive: { _ in true }))
    }

    @Test func processExistsSeesThisProcessAndNotAGhost() {
        #expect(Liveness.processExists(getpid()))
        #expect(!Liveness.processExists(2_000_000))
    }
}

@Suite struct PruneTests {
    init() { _ = TestEnv.support }

    private func writeSpool(_ id: String) throws -> URL {
        Paths.ensure()
        let file = try #require(Paths.spoolFile(id))
        try Data("{}".utf8).write(to: file)
        return file
    }

    @Test func deadHostDropsEveryCodexThreadButNotClaude() throws {
        let tag = UUID().uuidString.prefix(8)
        let (a, b, c) = ("cxa-\(tag)", "cxb-\(tag)", "cl-\(tag)")
        // The Codex files sit in a spool of their own: the shared one's lock is taken by other tests.
        let codexSpool = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: codexSpool, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: codexSpool) }
        let files = try [a, b].map { id in
            let file = codexSpool.appendingPathComponent("\(id).json")
            try Data("{}".utf8).write(to: file)
            return file
        } + [writeSpool(c)]
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexSpoolDirectory = codexSpool
        var removed: [String] = []
        store.onRemove = { removed.append($0) }
        store.ingest(agentEnvelope("SessionStart", session: a, agent: "codex", pid: 900))
        store.ingest(agentEnvelope("SessionStart", session: b, agent: "codex", pid: 900))
        store.ingest(agentEnvelope("SessionStart", session: c, agent: "claude", pid: 901))

        store.prune(now: at(10), alive: { $0 != 900 })

        #expect(Set(store.sessions.keys) == [c])
        #expect(Set(removed) == [a, b])
        #expect(!FileManager.default.fileExists(atPath: files[0].path))
        #expect(!FileManager.default.fileExists(atPath: files[1].path))
        #expect(FileManager.default.fileExists(atPath: files[2].path))
        store.remove(c)
    }

    @Test func restoredCodexExpiresAfterIdleButLiveConfirmedDoesNot() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("UserPromptSubmit", session: "stale", agent: "codex", ts: 1, pid: 900), replay: true)
        store.ingest(agentEnvelope("UserPromptSubmit", session: "confirmed", agent: "codex", ts: 1, pid: 900), replay: true)
        store.ingest(agentEnvelope("Stop", session: "confirmed", agent: "codex", ts: 2, pid: 900))  // live event
        let later = at(7 * 3600 + 10)
        store.prune(now: later, alive: { _ in true })
        #expect(store.sessions["stale"] == nil)
        #expect(store.sessions["confirmed"] != nil)
    }

    @Test func restoredClaudeStaysWhileProcessLives() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("UserPromptSubmit", session: "cl", ts: 1, pid: 800), replay: true)
        store.prune(now: at(7 * 3600 + 10), alive: { _ in true })
        #expect(store.sessions["cl"] != nil)
    }

    @Test func restoredFlagIsClearedByRemove() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("UserPromptSubmit", session: "x", agent: "codex", ts: 1, pid: 900), replay: true)
        store.remove("x")
        // The same id comes back through a live event: it must not inherit "restored".
        store.ingest(agentEnvelope("UserPromptSubmit", session: "x", agent: "codex", ts: 2, pid: 900))
        store.prune(now: at(7 * 3600 + 10), alive: { _ in true })
        #expect(store.sessions["x"] != nil)
    }

    @Test func pidlessSessionsExpireForBothAgents() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("Stop", session: "cl", ts: 1))
        store.ingest(agentEnvelope("Stop", session: "cx", agent: "codex", ts: 1))
        store.prune(now: at(7 * 3600), alive: { _ in true })
        #expect(store.sessions.isEmpty)
    }

    @Test func defaultPruneKeepsRecentSessionsOfThisProcess() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var e = agentEnvelope("Stop", session: "me", agent: "codex", pid: Int(getpid()))
        e["ts"] = Date().timeIntervalSince1970
        store.ingest(e)
        store.prune()
        #expect(store.sessions["me"] != nil)
    }
}
