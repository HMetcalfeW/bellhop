import Foundation
import Testing
@testable import Bellhop

/// What the stand-in for `ClaudeSubagentMeta.read` was asked, and what it answers next.
private final class MetaLookup {
    var calls: [(path: String, agent: String)] = []
    var answers: [ClaudeSubagentMeta.Info?]
    private let repeating: ClaudeSubagentMeta.Info?

    /// The next answers in order; `repeating` once they run out.
    init(_ answers: [ClaudeSubagentMeta.Info?] = [], then repeating: ClaudeSubagentMeta.Info? = nil) {
        self.answers = answers
        self.repeating = repeating
    }

    func answer(_ path: String, _ agent: String) -> ClaudeSubagentMeta.Info? {
        calls.append((path, agent))
        return answers.isEmpty ? repeating : answers.removeFirst()
    }
}

private final class Deferred {
    var jobs: [() -> Void] = []
    func add(_ job: @escaping () -> Void) { jobs.append(job) }

    func runAll() {
        while !jobs.isEmpty { jobs.removeFirst()() }
    }
}

private let transcript = "/Users/h/.claude/projects/p/s1.jsonl"
private let haiku = ClaudeSubagentMeta.Info(model: "claude-haiku-5-5", effort: nil)
private let sonnetHigh = ClaudeSubagentMeta.Info(model: "claude-sonnet-5-5", effort: "high")

private func claudeEvent(_ name: String, agent: String = "a1", ts: Double, session: String = "s1",
                         path: String? = transcript, tool: Bool = false) -> [String: Any] {
    var extra: [String: Any] = ["agent_id": agent, "agent_type": "Explore"]
    if let path { extra["transcript_path"] = path }
    if tool { extra["tool_name"] = "Grep"; extra["tool_input"] = ["pattern": "x"] }
    return agentEnvelope(name, session: session, ts: ts, extra: extra)
}

@MainActor @Suite struct SubagentModelTests {
    private func store(_ lookup: MetaLookup?, retry: Deferred? = nil, delivery: Deferred? = nil) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() },
                                 metadataDelivery: { job in if let delivery { delivery.add(job) } else { job() } },
                                 metadataRetry: { job in if let retry { retry.add(job) } else { job() } })
        store.subagentMetaLookup = lookup.map { lookup in { lookup.answer($0, $1) } }
        return store
    }

    private func started(_ store: SessionStore, ts: Double = 2) {
        _ = TestEnv.support
        store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 1))
        store.ingest(claudeEvent("SubagentStart", ts: ts))
    }

    @Test func aStartedSubagentGetsItsModelAndEffort() {
        let lookup = MetaLookup([sonnetHigh])
        let store = store(lookup)
        started(store)
        let sub = store.sessions["s1"]?.subagents.first
        #expect(sub?.model == "claude-sonnet-5-5")
        #expect(sub?.effort == "high")
        #expect(sub?.modelLabel == "Sonnet 5.5")
        #expect(lookup.calls.map(\.path) == [transcript])
        #expect(lookup.calls.map(\.agent) == ["a1"])
    }

    @Test func aKnownModelIsNotReadAgain() {
        let lookup = MetaLookup([haiku], then: sonnetHigh)
        let store = store(lookup)
        started(store)
        store.ingest(claudeEvent("PreToolUse", ts: 3, tool: true))
        store.ingest(claudeEvent("PreToolUse", ts: 4, tool: true))
        #expect(lookup.calls.count == 1)
        #expect(store.sessions["s1"]?.subagents.first?.model == "claude-haiku-5-5")
        #expect(store.sessions["s1"]?.subagents.first?.effort == nil)
    }

    @Test func aFileThatIsNotThereYetIsTriedOnceMoreAfterThePause() {
        let lookup = MetaLookup([nil, sonnetHigh])
        let pause = Deferred()
        let store = store(lookup, retry: pause)
        started(store)
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
        #expect(lookup.calls.count == 1)
        #expect(pause.jobs.count == 1)
        pause.runAll()
        #expect(lookup.calls.count == 2)
        #expect(store.sessions["s1"]?.subagents.first?.model == "claude-sonnet-5-5")
        #expect(pause.jobs.isEmpty)
    }

    @Test func readsStopAtThreeAttemptsPerSubagent() {
        let lookup = MetaLookup()
        let pause = Deferred()
        let store = store(lookup, retry: pause)
        started(store)
        pause.runAll()
        #expect(lookup.calls.count == 2)
        store.ingest(claudeEvent("PreToolUse", ts: 3, tool: true))
        #expect(lookup.calls.count == 3)
        for ts in 4...8 { store.ingest(claudeEvent("PreToolUse", ts: Double(ts), tool: true)) }
        pause.runAll()
        #expect(lookup.calls.count == 3)
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
        #expect(pause.jobs.isEmpty)
    }

    @Test func aReadAlreadyInFlightIsNotStartedTwice() {
        let lookup = MetaLookup([sonnetHigh])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        started(store)
        store.ingest(claudeEvent("PreToolUse", ts: 3, tool: true))
        #expect(lookup.calls.count == 1)
        delivery.runAll()
        #expect(store.sessions["s1"]?.subagents.first?.model == "claude-sonnet-5-5")
    }

    @Test func aSubagentThatEndedBeforeTheResultArrivesIsNotBroughtBack() {
        let lookup = MetaLookup([sonnetHigh])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        started(store)
        store.ingest(claudeEvent("SubagentStop", ts: 3))
        #expect(store.sessions["s1"]?.subagents.isEmpty == true)
        delivery.runAll()
        #expect(store.sessions["s1"]?.subagents.isEmpty == true)
        #expect(lookup.calls.count == 1)
    }

    @Test func aResultForAnEndedSessionIsDropped() {
        let lookup = MetaLookup([sonnetHigh])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        started(store)
        store.ingest(agentEnvelope("SessionEnd", session: "s1", ts: 3))
        delivery.runAll()
        #expect(store.sessions["s1"] == nil)
    }

    @Test func aResultFromBeforeTheProcessWasReplacedIsNotApplied() {
        let lookup = MetaLookup([haiku])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        _ = TestEnv.support
        var first = agentEnvelope("SessionStart", session: "s1", ts: 1, pid: 100)
        first["pid_started"] = 1000.0
        store.ingest(first)
        store.ingest(claudeEvent("SubagentStart", ts: 2))
        #expect(lookup.calls.count == 1)
        // The same session id comes back from a newer process while the read is out; a1 is still listed.
        var prompt = agentEnvelope("UserPromptSubmit", session: "s1", ts: 3, pid: 200, extra: ["prompt": "go"])
        prompt["pid_started"] = 2000.0
        store.ingest(prompt)
        #expect(store.sessions["s1"]?.subagents.map(\.id) == ["a1"])
        delivery.runAll()
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
    }

    @Test func aResultFromBeforeTheSessionEndedAndRestartedIsNotApplied() {
        let lookup = MetaLookup([haiku, sonnetHigh])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        started(store)
        store.ingest(agentEnvelope("SessionEnd", session: "s1", ts: 3))
        store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 4))
        store.ingest(claudeEvent("SubagentStart", ts: 5))
        #expect(lookup.calls.count == 2)
        delivery.runAll()
        let sub = store.sessions["s1"]?.subagents.first
        #expect(sub?.model == "claude-sonnet-5-5")
        #expect(sub?.effort == "high")
    }

    @Test func aSubagentThatLeavesAndReturnsDoesNotGetAFreshAllowance() {
        let lookup = MetaLookup()
        let store = store(lookup)
        started(store)
        store.ingest(claudeEvent("PreToolUse", ts: 3, tool: true))
        store.ingest(claudeEvent("PreToolUse", ts: 4, tool: true))
        #expect(lookup.calls.count == 3)
        store.ingest(claudeEvent("SubagentStop", ts: 5))
        store.ingest(agentEnvelope("PreToolUse", session: "s1", ts: 6, extra: ["tool_name": "Grep"]))
        #expect(store.sessions["s1"]?.subagents.isEmpty == true)
        store.ingest(claudeEvent("SubagentStart", ts: 7))
        store.ingest(claudeEvent("PreToolUse", ts: 8, tool: true))
        #expect(store.sessions["s1"]?.subagents.map(\.id) == ["a1"])
        #expect(lookup.calls.count == 3)
    }

    @Test func aSubagentThatLeftAndCameBackIsReadAfreshAndTheStaleResultIsDropped() {
        let lookup = MetaLookup([haiku, sonnetHigh])
        let delivery = Deferred()
        let store = store(lookup, delivery: delivery)
        started(store)
        #expect(lookup.calls.count == 1)
        let stale = delivery.jobs
        delivery.jobs = []
        store.ingest(claudeEvent("SubagentStop", ts: 3))
        store.ingest(claudeEvent("SubagentStart", ts: 4))
        store.ingest(claudeEvent("PreToolUse", ts: 5, tool: true))
        #expect(lookup.calls.count == 2)
        stale.forEach { $0() }
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
        delivery.runAll()
        #expect(store.sessions["s1"]?.subagents.first?.model == "claude-sonnet-5-5")
    }

    @Test func aNewSessionUnderTheSameIDReadsAgain() {
        let lookup = MetaLookup()
        let pause = Deferred()
        let store = store(lookup, retry: pause)
        started(store)
        pause.runAll()
        store.ingest(claudeEvent("PreToolUse", ts: 3, tool: true))
        #expect(lookup.calls.count == 3)
        store.ingest(agentEnvelope("SessionEnd", session: "s1", ts: 4))
        store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 5))
        store.ingest(claudeEvent("SubagentStart", ts: 6))
        #expect(lookup.calls.count == 4)
    }

    @Test func noLookupInstalledReadsNothing() {
        let store = store(nil)
        started(store)
        #expect(store.sessions["s1"]?.subagents.map(\.id) == ["a1"])
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
    }

    @Test func anEventWithoutAPathOrAnAgentIDReadsNothing() {
        let lookup = MetaLookup(then: sonnetHigh)
        let store = store(lookup)
        _ = TestEnv.support
        store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 1))
        store.ingest(claudeEvent("SubagentStart", ts: 2, path: nil))
        store.ingest(claudeEvent("SubagentStart", ts: 3, path: ""))
        store.ingest(agentEnvelope("PreToolUse", session: "s1", ts: 4,
                                   extra: ["transcript_path": transcript, "tool_name": "Grep"]))
        #expect(lookup.calls.isEmpty)
        #expect(store.sessions["s1"]?.subagents.first?.model == nil)
    }

    @Test func aCodexSessionNeverUsesTheClaudeLookup() {
        let lookup = MetaLookup(then: sonnetHigh)
        let store = store(lookup)
        _ = TestEnv.support
        store.ingest(agentEnvelope("SessionStart", session: "c1", agent: "codex", ts: 1))
        store.ingest(agentEnvelope("SubagentStart", session: "c1", agent: "codex", ts: 2,
                                   extra: ["agent_id": "w1", "agent_type": "worker", "transcript_path": transcript]))
        #expect(lookup.calls.isEmpty)
        #expect(store.sessions["c1"]?.subagents.allSatisfy { $0.model == nil } == true)
    }

    @Test func aStopSnapshotKeepsTheModelOfAKnownSubagent() {
        var s = session()
        s.apply("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"], at: at(1))
        s.subagents[0].model = "claude-haiku-5-5"
        s.subagents[0].effort = "high"
        s.apply("Stop", ["background_tasks": [["id": "a1", "type": "subagent", "agent_type": "Explore"]]], at: at(2))
        #expect(s.subagents.first?.model == "claude-haiku-5-5")
        #expect(s.subagents.first?.effort == "high")
    }

    @Test func modelAndEffortTakePartInEquality() {
        var a = Subagent(id: "a1", type: "Explore")
        let b = a
        a.model = "claude-haiku-5-5"
        #expect(a != b)
        var c = b
        c.effort = "high"
        #expect(c != b)
        #expect(Subagent(id: "a1", type: "Explore").modelLabel == nil)
    }
}

@MainActor @Suite struct CodexWorkerModelTests {
    private let workerID = "00000000-0000-4000-8000-000000000001"

    /// A Codex session with one worker started from a rollout whose `session_meta` names it.
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    /// `clock` is the store's wall time; each event after the first moves it on by `step` seconds
    /// (the default clears the spacing between a worker's lookups).
    private func store(home: URL, lookup: @escaping (String, String, String?) -> TitleLookup.Details?,
                       events: Int = 1, clock: Clock = Clock(), step: TimeInterval = 3,
                       delivery: Deferred? = nil) throws -> SessionStore {
        _ = TestEnv.support
        let rollouts = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
        let rollout = rollouts.appendingPathComponent("rollout-2026-12-19T00-00-00-\(workerID).jsonl")
        var header = try JSONSerialization.data(withJSONObject: [
            "type": "session_meta",
            "payload": ["id": workerID, "source": ["subagent": ["thread_spawn": [
                "parent_thread_id": "root", "agent_path": "/root/docs", "agent_role": "default",
            ]]]],
        ])
        header.append(10)
        try header.write(to: rollout)
        let store = SessionStore(metadataWork: { $0() },
                                 metadataDelivery: { job in if let delivery { delivery.add(job) } else { job() } })
        store.codexHome = home
        store.codexSpoolDirectory = home.appendingPathComponent("spool", isDirectory: true)
        store.detailsLookup = lookup
        store.clock = { clock.now }
        func send(_ name: String, _ ts: Double, _ payload: [String: Any]) {
            clock.now.addTimeInterval(step)
            var event = payload
            event["session_id"] = "root"
            event["hook_event_name"] = name
            store.ingest(["agent": "codex", "event": event, "ts": 1_800_000_000 + ts], replay: true)
        }
        send("SessionStart", 0, ["model": "gpt-6.2-sol"])
        send("SubagentStart", 1, ["agent_id": workerID, "agent_type": "default", "transcript_path": rollout.path])
        for index in 0..<(events - 1) {
            send("PostToolUse", Double(2 + index), [
                "agent_id": workerID, "tool_name": "Read", "tool_input": ["file_path": "/p/x"],
                "transcript_path": rollout.path,
            ])
        }
        return store
    }

    private func home() -> URL {
        TestEnv.temporaryDirectory.appendingPathComponent("bellhop-codex-model-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func aWorkersModelComesFromItsThreadRecord() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        var asked: [String] = []
        let store = try store(home: home) { agent, id, _ in
            asked.append("\(agent):\(id)")
            return id == self.workerID ? TitleLookup.Details(model: "gpt-6.1-mini", originator: "codex-tui") : nil
        }
        let worker = try #require(store.sessions["root"]?.subagents.first { $0.id == workerID })
        #expect(worker.model == "gpt-6.1-mini")
        #expect(worker.effort == nil)
        #expect(asked.contains("codex:\(workerID)"))
        #expect(store.sessions["root"]?.model == "gpt-6.2-sol")
    }

    @Test func aWorkerWithNoModelStaysWithoutOneAndIsAskedAtMostThreeTimes() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        var asked = 0
        let store = try store(home: home, lookup: { _, id, _ in
            if id == self.workerID { asked += 1 }
            return nil
        }, events: 8)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
        #expect(asked == 3)
    }

    @Test func aModelThatArrivesLaterIsPickedUpByALaterEvent() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        var answers: [String?] = [nil, "gpt-6.1-mini"]
        let store = try store(home: home, lookup: { _, id, _ in
            guard id == self.workerID else { return nil }
            return TitleLookup.Details(model: answers.isEmpty ? nil : answers.removeFirst())
        }, events: 3)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == "gpt-6.1-mini")
    }

    private func send(_ store: SessionStore, _ name: String, _ ts: Double, _ payload: [String: Any] = [:]) {
        var event = payload
        event["session_id"] = "root"
        event["hook_event_name"] = name
        store.ingest(["agent": "codex", "event": event, "ts": 1_800_000_000 + ts], replay: true)
    }

    private func workerEvent(_ store: SessionStore, _ ts: Double, home: URL) {
        let rollout = home.appendingPathComponent("sessions")
            .appendingPathComponent("rollout-2026-12-19T00-00-00-\(workerID).jsonl")
        send(store, "PostToolUse", ts, ["agent_id": workerID, "tool_name": "Read",
                                         "tool_input": ["file_path": "/p/x"], "transcript_path": rollout.path])
    }

    @Test func lookupsForOneWorkerAreSpacedByTheClockAndCapped() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = Clock()
        var asked = 0
        let store = try store(home: home, lookup: { _, id, _ in
            if id == self.workerID { asked += 1 }
            return nil
        }, clock: clock, step: 0)
        #expect(asked == 1)
        for ts in 10...12 { workerEvent(store, Double(ts), home: home) }
        #expect(asked == 1)
        clock.now.addTimeInterval(1.5)
        workerEvent(store, 13, home: home)
        #expect(asked == 1)
        clock.now.addTimeInterval(0.5)
        workerEvent(store, 14, home: home)
        #expect(asked == 2)
        workerEvent(store, 15, home: home)
        #expect(asked == 2)
        clock.now.addTimeInterval(2)
        workerEvent(store, 16, home: home)
        #expect(asked == 3)
        clock.now.addTimeInterval(60)
        workerEvent(store, 17, home: home)
        #expect(asked == 3)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
    }

    @Test func aFoundModelStopsFurtherLookups() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = Clock()
        var answers: [String?] = [nil, "gpt-6.1-mini"]
        var asked = 0
        let store = try store(home: home, lookup: { _, id, _ in
            guard id == self.workerID else { return nil }
            asked += 1
            return TitleLookup.Details(model: answers.isEmpty ? nil : answers.removeFirst())
        }, clock: clock, step: 0)
        clock.now.addTimeInterval(3)
        workerEvent(store, 10, home: home)
        #expect(asked == 2)
        for ts in 11...14 {
            clock.now.addTimeInterval(3)
            workerEvent(store, Double(ts), home: home)
        }
        #expect(asked == 2)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == "gpt-6.1-mini")
    }

    @Test func aWorkerDiscardedBeforeTheResultArrivesGetsNothingAndItsRecreationReadsAgain() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = Clock()
        let delivery = Deferred()
        var answers = ["gpt-old", "gpt-new"]
        var asked = 0
        let store = try store(home: home, lookup: { _, id, _ in
            guard id == self.workerID else { return nil }
            asked += 1
            return TitleLookup.Details(model: answers.removeFirst())
        }, clock: clock, delivery: delivery)
        #expect(asked == 1)
        send(store, "SessionEnd", 100)
        #expect(store.sessions["root"] == nil)
        let outstanding = delivery.jobs
        delivery.jobs = []
        send(store, "SessionStart", 200, ["model": "gpt-6.2-sol"])
        workerEvent(store, 201, home: home)
        clock.now.addTimeInterval(3)
        workerEvent(store, 202, home: home)
        // The discarded worker's read was still out; the new worker's own read was not held up by it.
        #expect(asked == 2)
        outstanding.forEach { $0() }
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
        delivery.runAll()
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == "gpt-new")
    }

    @Test(arguments: ["two words", "<synthetic>", String(repeating: "m", count: 200), "", "line\nbreak"])
    func aModelThatIsNotAnIDIsNeverTakenFromTheThreadRecord(invalid: String) throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = Clock()
        var answers: [String] = [invalid, "gpt-6.1-mini"]
        let store = try store(home: home, lookup: { _, id, _ in
            guard id == self.workerID, !answers.isEmpty else { return nil }
            return TitleLookup.Details(model: answers.removeFirst())
        }, clock: clock, step: 0)
        #expect(answers == ["gpt-6.1-mini"])
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
        clock.now.addTimeInterval(3)
        workerEvent(store, 10, home: home)
        #expect(answers.isEmpty)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == "gpt-6.1-mini")
    }

    @Test func noLookupInstalledLeavesTheModelEmpty() throws {
        let home = home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try store(home: home) { _, _, _ in nil }
        store.detailsLookup = nil
        store.ingest(["agent": "codex", "ts": 1_800_000_010, "event": [
            "session_id": "root", "hook_event_name": "PostToolUse", "agent_id": workerID,
            "tool_name": "Read", "tool_input": ["file_path": "/p/y"],
        ]], replay: true)
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
    }

    @Test func theRealLookupFindsTheModelUnderTheWorkersThreadID() throws {
        let home = home()
        let db = CodexFixture()
        defer { try? FileManager.default.removeItem(at: home) }
        db.thread(workerID, title: "Docs worker", ms: 5)
        db.thread("other-thread", title: "Another", ms: 4)
        db.exec("UPDATE threads SET model = 'gpt-6.1-mini' WHERE id = '\(workerID)'")
        db.exec("UPDATE threads SET model = 'gpt-9-wrong' WHERE id = 'other-thread'")
        db.close()
        let store = try store(home: home) { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: db.db)
        }
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == "gpt-6.1-mini")
    }

    @Test func theRealLookupWithNoModelColumnGivesNoModel() throws {
        let home = home()
        let db = CodexFixture(schema: "CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, "
                              + "updated_at_ms INTEGER, archived INTEGER NOT NULL DEFAULT 0, rollout_path TEXT)")
        defer { try? FileManager.default.removeItem(at: home) }
        db.exec("INSERT INTO threads (id, title, cwd, updated_at_ms) VALUES ('\(workerID)', 'Docs', '/p', 5)")
        db.close()
        let store = try store(home: home) { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: db.db)
        }
        let worker = try #require(store.sessions["root"]?.subagents.first { $0.id == workerID })
        #expect(worker.model == nil)
    }

    @Test func aRowWithAnotherIDDoesNotGiveTheWorkerItsModel() throws {
        let home = home()
        let db = CodexFixture()
        defer { try? FileManager.default.removeItem(at: home) }
        db.thread("not-this-worker", title: "Other", ms: 5)
        db.exec("UPDATE threads SET model = 'gpt-9-wrong' WHERE id = 'not-this-worker'")
        db.close()
        let store = try store(home: home) { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: db.db)
        }
        #expect(store.sessions["root"]?.subagents.first { $0.id == workerID }?.model == nil)
    }

    @Test func theDemoFixtureGivesEveryWorkerItsOwnModel() throws {
        let store = try Snapshot.demoAgentTreeStore(now: Date(timeIntervalSince1970: 1_800_000_000))
        let models = Dictionary(uniqueKeysWithValues: (store.sessions["tree"]?.subagents ?? []).map { ($0.id, $0.model) })
        #expect(models["docs"] == "gpt-6.1-mini")
        #expect(models["tests"] == "gpt-6.2-sol")
        #expect(models.count == 6)
        #expect(models.values.allSatisfy { $0 != nil })
    }
}

@MainActor @Suite struct AgentTreeModelTextTests {
    private func rows(_ agents: [Subagent], harness: String = "claude",
                      details: String? = nil) -> [AgentTreeLayout.Row] {
        var session = AgentSession(id: "s", at: at(0))
        session.agent = harness
        session.subagents = agents
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession("s")
        if let details { disclosure.toggleDetail(details, in: "s") }
        return AgentTreeLayout(session: session, disclosure: disclosure).rows
    }

    private func agent(_ id: String, model: String? = nil, effort: String? = nil) -> Subagent {
        var agent = Subagent(id: id, type: "Explore", description: "Map the timing")
        agent.model = model
        agent.effort = effort
        return agent
    }

    @Test(arguments: ["codex", "claude"])
    func existingTaskTextTakesPrecedenceOverRoleAndNickname(harness: String) throws {
        var worker = agent("a")
        worker.nickname = "Viewer"
        #expect(try #require(rows([worker], harness: harness).first).name == "Map the timing")
        worker.taskName = "  Audit\n springs  "
        let row = try #require(rows([worker], harness: harness).first)
        #expect(row.name == "Audit springs")
        #expect(row.detailText == "Viewer · Explore")
    }

    @Test(arguments: ["codex", "claude"])
    func unavailableTitleFallsBackToKnownWorkerName(harness: String) throws {
        var worker = agent("019aaa00-0000-0000-0000-000000111222")
        worker.taskName = "default"
        worker.description = "  "
        worker.nickname = "Viewer"
        #expect(try #require(rows([worker], harness: harness).first).name == "Viewer")
        worker.nickname = nil
        #expect(try #require(rows([worker], harness: harness).first).name == "Explore")
        worker.type = "default"
        let unnamed = try #require(rows([worker], harness: harness).first)
        #expect(unnamed.name == (harness == "codex" ? "Subagent 111222" : "subagent"))
        #expect(unnamed.detailText == "No activity details")
    }

    @Test func theMainRowKeepsItsOwnMiddleCut() {
        let id = "gpt-6.2-sol-experimental-preview-2026"
        let text = RowText.harnessText(harness: "Codex CLI", model: id)
        #expect(text == "Codex CLI · " + RowText.truncateMiddle(id, limit: RowText.modelLimit))
        #expect(RowText.modelLimit == 18)
        #expect(text.contains("…") && text.hasSuffix(String(id.suffix(8))))
    }

    @Test func theModelAndEffortAreAnnouncedOnlyInTheDisclosure() throws {
        var worker = agent("a", model: "claude-haiku-5-5", effort: "high")
        worker.tool = ToolActivity(name: "Grep", summary: "foo")
        let collapsed = try #require(rows([worker]).first)
        #expect(collapsed.accessibilityValue(at: at(1)) == "Working, Level 1, details collapsed")
        let opened = try #require(rows([worker], details: worker.id).first)
        #expect(opened.detailText == "Haiku 5.5 · high effort · Explore · Grep · foo")
        #expect(opened.accessibilityValue(at: at(1)) == "Working, Level 1, details expanded, \(opened.detailText)")
    }

    @Test func theDetailLeadsWithTheWholeModelAndOmitsTechnicalIdentityForNamedWorkers() throws {
        let model = "gpt-6.2-sol-experimental-preview-2026"
        var worker = agent("019aaa111222", model: model)
        worker.nickname = model
        worker.displayIDSuffix = "111222"
        worker.taskName = "Review release notes"
        worker.type = "Explore"
        let row = try #require(rows([worker], harness: "codex").first)
        #expect(row.name == "Review release notes")
        #expect(row.detailText == "\(model) · Explore")
    }

    @Test func duplicateVisibleCodexNamesGetDistinctDetails() throws {
        var first = agent("019aaa00-0000-0000-0000-000001000001")
        var second = agent("019aaa00-0000-0000-0000-000002000002")
        let visibleTitle = String(repeating: "Review ", count: 6)
        first.taskName = visibleTitle + "parser"
        second.taskName = visibleTitle + "fixtures"
        var unique = agent("worker-3000003")
        unique.taskName = "Verify replay"
        var hidden = agent("worker-4000004")
        hidden.taskName = unique.taskName
        hidden.holds = false

        let shown = rows([first, second, unique, hidden], harness: "codex", details: first.id)
        let firstRow = try #require(shown.first { $0.id == first.id })
        let secondRow = try #require(shown.first { $0.id == second.id })
        let uniqueRow = try #require(shown.first { $0.id == unique.id })
        #expect(firstRow.name != secondRow.name)
        #expect(firstRow.detailText == "Explore · Thread 000001")
        #expect(secondRow.detailText == "Explore · Thread 000002")
        #expect(uniqueRow.detailText == "Explore")
        #expect(firstRow.accessibilityValue(at: at(1)).contains("Thread 000001"))
        #expect(!secondRow.accessibilityValue(at: at(1)).contains("Thread"))
    }

    @Test func duplicateClaudeNamesGetDistinctDetailsWithoutShowingOpaqueIDs() throws {
        let first = Subagent(id: "private-first-id", type: "Explore", description: nil)
        let second = Subagent(id: "private-second-id", type: "Explore", description: nil)
        let shown = rows([first, second], harness: "claude", details: first.id)
        let firstRow = try #require(shown.first { $0.id == first.id })
        let secondRow = try #require(shown.first { $0.id == second.id })
        #expect(firstRow.name == secondRow.name)
        #expect(Set(shown.map(\.detailText)) == ["Row 1", "Row 2"])
        #expect(firstRow.accessibilityValue(at: at(1)).contains(firstRow.detailText))
        #expect(!secondRow.accessibilityValue(at: at(1)).contains(secondRow.detailText))
    }

    @Test func wideJapaneseNamesThatClipGetDistinctDetails() throws {
        let shared = String(repeating: "応答画面の表示確認", count: 3) + "の詳細"
        let first = Subagent(id: "first", type: "Explore", description: shared + "入力")
        let second = Subagent(id: "second", type: "Explore", description: shared + "結果")
        let shown = rows([first, second], details: second.id)
        #expect(Set(shown.map(\.detailText)) == ["Explore · Row 1", "Explore · Row 2"])
        let selected = try #require(shown.first { $0.isOpen })
        #expect(selected.fullName == second.description)
        #expect(selected.accessibilityValue(at: at(1)).contains("Row 2"))
    }

    @Test(arguments: [2, 12, 13, 14, 16])
    func nestedStaleWorkersWithWideSharedPrefixesUseTheirThreadSuffixes(depth: Int) {
        let shared = switch depth {
        case 2: String(repeating: "W", count: 25)
        case 13, 14: "応答画"
        default: "応答画面確認"
        }
        let ancestors = (0..<depth).map { index in
            Subagent(id: "ancestor-\(index)", type: "worker", description: "Ancestor task \(index)",
                     parentID: index == 0 ? nil : "ancestor-\(index - 1)")
        }
        let first = Subagent(id: "019aaa00-0000-0000-0000-000001000001", type: "worker",
                             description: shared + "入力", parentID: ancestors.last?.id)
        let second = Subagent(id: "019aaa00-0000-0000-0000-000002000002", type: "worker",
                              description: shared + "結果", parentID: ancestors.last?.id)
        var session = AgentSession(id: "s", at: at(0))
        session.agent = "codex"
        let requests = [first, second].map { worker in
            CodexSubagents.Request(id: worker.id, time: at(0), attention: .init(kind: .permission, title: "Allow Bash?"),
                                   briefIdentity: UUID(), possiblyStale: true)
        }
        session.replaceCodexSubagents(ancestors + [first, second], requests: requests, questions: [],
                                      possiblyStaleWorkerIDs: [first.id, second.id], at: at(0))
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        let shown = AgentTreeLayout(session: session, disclosure: disclosure).rows.filter { $0.depth == depth }
        #expect(shown.allSatisfy { $0.stateText == "Waiting · Possibly stale" })
        #expect(Set(shown.map(\.detailText)) == ["worker · Thread 000001", "worker · Thread 000002"])
    }

    @Test func anOpenWorkerKeepsItsTargetWhenItsRowNumberChanges() throws {
        let first = Subagent(id: "first", type: "Explore", description: nil)
        let second = Subagent(id: "second", type: "Explore", description: nil)
        let incoming = Subagent(id: "new", type: "Explore", description: nil)
        var session = AgentSession(id: "s", at: at(0))
        session.agent = "claude"
        session.subagents = [first, second]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        disclosure.toggleDetail(first.id, in: session.id)
        let before = AgentTreeLayout(session: session, disclosure: disclosure).rows
        let originallyOpen = try #require(before.first { $0.isOpen })
        #expect(originallyOpen.detailText == "Row 1")

        session.subagents.insert(incoming, at: 0)
        let after = AgentTreeLayout(session: session, disclosure: disclosure).rows
        #expect(after.filter(\.isOpen).map(\.target) == [originallyOpen.target])
        #expect(after.first { $0.isOpen }?.detailText == "Row 2")
        #expect(after.first?.isOpen == false)
    }

    @Test func anUnknownCodexIdentityUsesTheGenericLabelAndRowNumber() throws {
        let worker = Subagent(id: "opaque-worker", type: "default", description: nil, displayIDSuffix: "worker")
        let row = try #require(rows([worker], harness: "codex", details: worker.id).first)
        #expect(row.fullName == "Subagent")
        #expect(row.detailText == "Row 1")
        #expect(row.accessibilityValue(at: at(1)) == "Working, Level 1, details expanded, Row 1")
    }

    @Test func rolloutPathIdentitiesUseDistinctCanonicalThreadSuffixes() throws {
        let first = "/private/rollout-00000000-0000-0000-0000-000001000000.jsonl"
        let second = "/private/rollout-00000000-0000-0000-0000-000002000000.jsonl"
        let unknown = "/private/rollout-incomplete.jsonl"
        let agents = [first, second, unknown].map { Subagent(id: $0, type: "worker", description: nil) }
        let shown = rows(agents, harness: "codex", details: first)
        let firstRow = try #require(shown.first { $0.id == first })
        let secondRow = try #require(shown.first { $0.id == second })
        let unknownRow = try #require(shown.first { $0.id == unknown })
        #expect(firstRow.detailText == "Thread 1000000")
        #expect(secondRow.detailText == "Thread 2000000")
        #expect(unknownRow.detailText.hasPrefix("Row "))
        #expect(shown.allSatisfy { row in
            [row.fullName, row.detailText, row.accessibilityValue(at: at(1))].allSatisfy {
                !$0.contains("/private") && !$0.contains(".jsonl")
            }
        })
    }

    @Test func aSharedShortThreadSuffixFallsBackToDistinctRowNumbers() {
        let first = Subagent(id: "019aaa01-0000-0000-0000-000001000001", type: "worker", description: nil)
        let second = Subagent(id: "019aaa02-0000-0000-0000-000001000001", type: "worker", description: nil)
        let shown = rows([first, second], harness: "codex")
        #expect(Set(shown.map(\.detailText)) == ["Row 1", "Row 2"])
    }

    @Test func theDetailOnlyIncludesKnownMetadata() throws {
        let modelOnly = try #require(rows([agent("a", model: "claude-haiku-5-5")]).first)
        #expect(modelOnly.detailText == "Haiku 5.5 · Explore")
        let effortOnly = try #require(rows([agent("b", effort: "high")]).first)
        #expect(effortOnly.detailText == "high effort · Explore")
        #expect(try #require(rows([agent("c")]).first).detailText == "Explore")
    }

    @Test func theLayoutConstantsAreUnchanged() {
        #expect(AgentTreeLayout.rowHeight == 28)
        #expect(AgentTreeLayout.detailHeight == 22)
        #expect(AgentTreeLayout.summaryHeight == 28)
    }

    @Test func rowHeightsDoNotDependOnTheModel() throws {
        var session = AgentSession(id: "s", at: at(0))
        session.subagents = [agent("a", model: "claude-haiku-5-5", effort: "high"), agent("b")]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession("s")
        disclosure.toggleDetail("a", in: "s")
        let tree = AgentTreeLayout(session: session, disclosure: disclosure)
        #expect(tree.height == AgentTreeLayout.summaryHeight + 2 * AgentTreeLayout.rowHeight + AgentTreeLayout.detailHeight)
    }
}
