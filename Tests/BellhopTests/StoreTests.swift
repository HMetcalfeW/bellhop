import Foundation
import Testing
@testable import Bellhop

@Suite struct StoreTests {
    init() { _ = TestEnv.support }

    @Test func sessionEndRemoves() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "a", ts: 1))
        #expect(store.sessions["a"] != nil)
        store.ingest(envelope("SessionEnd", session: "a", ts: 2))
        #expect(store.sessions.isEmpty)
    }

    @Test func sessionEndForUnknownIsHarmless() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionEnd", session: "ghost"))
        #expect(store.sessions.isEmpty)
    }

    @Test func malformedEnvelopesAreIgnored() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest([:])
        store.ingest(["event": ["hook_event_name": "Stop"]])
        store.ingest(["event": ["session_id": "", "hook_event_name": "Stop"]])
        store.ingest(["event": ["session_id": "x"]])
        #expect(store.sessions.isEmpty)
    }

    @Test func staleEventIsDropped() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 10))
        store.ingest(envelope("Stop", session: "a", ts: 20))
        #expect(store.sessions["a"]?.phase == .yourTurn)
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 15))  // older than updatedAt
        #expect(store.sessions["a"]?.phase == .yourTurn)
        #expect(store.sessions["a"]?.updatedAt == at(20))
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 20))  // equal timestamps are accepted
        #expect(store.sessions["a"]?.phase == .working)
    }

    @Test func envelopeMetadataIsCaptured() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var e = envelope("SessionStart", session: "a", ts: 1, pid: 4242, cwd: "/tmp/proj")
        e["tty"] = "ttys003"
        e["env"] = ["TERM_PROGRAM": "iTerm.app"]
        store.ingest(e)
        let s = store.sessions["a"]
        #expect(s?.pid == 4242)
        #expect(s?.tty == "ttys003")
        #expect(s?.env["TERM_PROGRAM"] == "iTerm.app")
        #expect(s?.cwd == "/tmp/proj")
        // later events without a pid/tty don't erase them
        store.ingest(envelope("Stop", session: "a", ts: 2))
        #expect(store.sessions["a"]?.pid == 4242)
        #expect(store.sessions["a"]?.tty == "ttys003")
    }

    @Test func clearReplacesSessionWithSamePid() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "old", ts: 1, pid: 777))
        store.ingest(envelope("SessionStart", session: "other", ts: 1, pid: 888))
        store.ingest(envelope("SessionStart", session: "new", ts: 2, pid: 777))
        #expect(Set(store.sessions.keys) == ["new", "other"])
    }

    @Test func samePidOnNonStartEventDoesNotEvict() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "a", ts: 1, pid: 777))
        store.ingest(envelope("UserPromptSubmit", session: "b", ts: 2, pid: 777))
        #expect(Set(store.sessions.keys) == ["a", "b"])
    }

    @Test func orderedByPhaseRankThenStartTime() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "idle", ts: 1))
        store.ingest(envelope("UserPromptSubmit", session: "workOld", ts: 2))
        store.ingest(envelope("UserPromptSubmit", session: "workNew", ts: 6))
        store.ingest(envelope("Stop", session: "done", ts: 3))
        store.ingest(envelope("StopFailure", session: "err", ts: 4))
        store.ingest(envelope("PermissionRequest", session: "ask", ts: 5,
                              extra: ["tool_name": "Bash", "tool_input": ["command": "x"]]))
        #expect(store.ordered.map(\.id) == ["ask", "err", "done", "workOld", "workNew", "idle"])
    }

    @Test func onTransitionFiresOnlyOnPhaseChange() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var calls: [(String, Phase, Phase)] = []
        store.onTransition = { s, old in calls.append((s.id, old, s.phase)) }

        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1))  // idle -> working
        store.ingest(envelope("PreToolUse", session: "a", ts: 2, extra: ["tool_name": "Read", "tool_input": ["file_path": "/x"]]))
        store.ingest(envelope("PostToolUse", session: "a", ts: 3))  // still working
        store.ingest(envelope("Stop", session: "a", ts: 4))  // -> yourTurn
        store.ingest(envelope("Stop", session: "a", ts: 5))  // no change
        #expect(calls.count == 2)
        #expect(calls[0] == ("a", .idle, .working))
        #expect(calls[1] == ("a", .working, .yourTurn))
    }

    @Test func onTransitionNotFiredOnReplay() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var count = 0
        store.onTransition = { _, _ in count += 1 }
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1), replay: true)
        #expect(store.sessions["a"]?.phase == .working)
        #expect(count == 0)
        store.ingest(envelope("Stop", session: "a", ts: 2))
        #expect(count == 1)
    }

    @Test func stalEventDoesNotFireTransition() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var count = 0
        store.onTransition = { _, _ in count += 1 }
        store.ingest(envelope("Stop", session: "a", ts: 10))
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 5))
        #expect(count == 1)
    }

    // MARK: spool / prune, always against the temp support dir

    @Test func pathsAreRedirected() {
        #expect(Paths.support.path.hasPrefix(FileManager.default.temporaryDirectory.path)
                || Paths.support.path.contains("bellhop-tests-"))
        #expect(!Paths.support.path.contains("Library/Application Support"))
    }

    @Test func spoolFileNameValidation() {
        #expect(Paths.spoolFile("abc-123_X")?.lastPathComponent == "abc-123_X.json")
        #expect(Paths.spoolFile("") == nil)
        #expect(Paths.spoolFile("../etc") == nil)
        #expect(Paths.spoolFile("a/b") == nil)
    }

    @Test func removeDeletesSpoolFile() throws {
        Paths.ensure()
        let id = "rm-\(UUID().uuidString)"
        let file = try #require(Paths.spoolFile(id))
        try Data("{}".utf8).write(to: file)
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("UserPromptSubmit", session: id, ts: 1))
        store.ingest(envelope("SessionEnd", session: id, ts: 2))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [false, true])
    func aPreviousSessionEndCannotRemoveAResumedSessionOrItsSpool(reverseDelivery: Bool) throws {
        Paths.ensure()
        let id = "resumed-\(UUID().uuidString)"
        let file = try #require(Paths.spoolFile(id))
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: id, ts: 1))
        let end = envelope("SessionEnd", session: id, ts: 2)
        let reopen = envelope("SessionStart", session: id, ts: 3, extra: ["source": "resume"])
        let permission = envelope("PermissionRequest", session: id, ts: 4,
                                  extra: ["tool_name": "Bash", "tool_use_id": "waiting"])
        if reverseDelivery {
            try Data("{}".utf8).write(to: file)
            for event in [permission, reopen, end] { store.ingest(event) }
        } else {
            store.ingest(end)
            try Data("{}".utf8).write(to: file)
            for event in [reopen, permission] { store.ingest(event) }
        }
        #expect(store.sessions[id]?.phase == .attention)
        #expect(store.sessions[id]?.updatedAt == at(4))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func lateWorkAndCompactionDoNotPreventTheCurrentSessionEnding() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "late-work"
        store.ingest(envelope("SessionStart", session: id, ts: 1))
        store.ingest(envelope("SessionStart", session: id, ts: 3, extra: ["source": "compact"]))
        store.ingest(envelope("PostToolUse", session: id, ts: 4))
        store.ingest(envelope("SessionEnd", session: id, ts: 2))
        #expect(store.sessions[id] == nil)
    }

    @Test func delayedResumeRecoversOnlyThePendingRequestsFromItsLifetime() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var alerts = 0
        store.onTransition = { session, _ in if session.phase == .attention { alerts += 1 } }
        store.clock = { Date(timeIntervalSince1970: 3_000_000) }  // inside the 15 s window, however slow the run
        let id = "late-resume-start"
        store.ingest(envelope("SessionStart", session: id, ts: 1))
        for (timestamp, toolID) in [(1.5, "prior"), (2.5, "before-resume"), (4, "newer")] {
            store.ingest(envelope("PermissionRequest", session: id, ts: timestamp,
                                  extra: ["tool_name": "Bash", "tool_use_id": toolID, "tool_input": ["command": toolID]]))
        }
        store.ingest(envelope("SessionEnd", session: id, ts: 2))
        #expect(store.sessions[id] == nil)

        store.ingest(envelope("SessionStart", session: id, ts: 3, extra: ["source": "resume"]))
        #expect(store.sessions[id]?.attention?.detail == "newer")
        #expect(store.sessions[id]?.updatedAt == at(4))
        store.ingest(envelope("PostToolUse", session: id, ts: 5,
                              extra: ["tool_name": "Bash", "tool_use_id": "newer"]))
        #expect(store.sessions[id]?.attention == nil)
        #expect(alerts == 1)
    }

    enum ResumeDelivery: CaseIterable { case chronological, beforeInterveningHooks, afterInterveningHooks }
    enum InterveningHooks: CaseIterable { case none, independentRequest, completedRequest, reset }

    @Test(arguments: ResumeDelivery.allCases, InterveningHooks.allCases)
    func resumedRequestsSurviveIndependentHooksAndRespectCompletions(
        delivery: ResumeDelivery, intervening: InterveningHooks
    ) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { Date(timeIntervalSince1970: 3_000_000) }
        let id = "resume-intervening"
        func send(_ name: String, at ts: Double, extra: [String: Any] = [:]) {
            store.ingest(envelope(name, session: id, ts: ts, extra: extra))
        }
        func prompt(_ toolID: String, event: String, at ts: Double) {
            send(event, at: ts, extra: [
                "tool_name": "Bash", "tool_use_id": toolID, "tool_input": ["command": toolID],
            ])
        }
        func resume() { send("SessionStart", at: 3, extra: ["source": "resume"]) }

        send("SessionStart", at: 1)
        if delivery == .chronological {
            send("SessionEnd", at: 2)
            resume()
            prompt("A", event: "PermissionRequest", at: 4)
        } else {
            prompt("A", event: "PermissionRequest", at: 4)
            send("SessionEnd", at: 2)
            #expect(store.sessions[id] == nil)
            if delivery == .beforeInterveningHooks { resume() }
        }

        switch intervening {
        case .none: break
        case .independentRequest:
            prompt("B", event: "PermissionRequest", at: 5)
        case .completedRequest:
            prompt("A", event: "PostToolUse", at: 5)
            prompt("B", event: "PermissionRequest", at: 6)
        case .reset:
            send("UserPromptSubmit", at: 5)
            prompt("B", event: "PermissionRequest", at: 6)
        }
        if delivery == .afterInterveningHooks { resume() }

        if intervening != .none {
            #expect(store.sessions[id]?.attention?.detail == "B")
            prompt("B", event: "PostToolUse", at: 7)
        }
        let aSurvives = intervening == .none || intervening == .independentRequest
        #expect(store.sessions[id]?.attention?.detail == (aSurvives ? "A" : nil))
        prompt("A", event: "PostToolUse", at: 8)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func replayDoesNotRecoverSuspendedAttention(replayStart: Bool) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let id = "resume-replay"
        store.ingest(envelope("SessionStart", session: id, ts: 1), replay: !replayStart)
        store.ingest(envelope("PermissionRequest", session: id, ts: 4,
                              extra: ["tool_name": "Bash", "tool_use_id": "waiting"]), replay: !replayStart)
        store.ingest(envelope("SessionEnd", session: id, ts: 2))
        store.ingest(envelope("SessionStart", session: id, ts: 3), replay: replayStart)
        #expect(store.sessions[id]?.phase == .idle)
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: [false, true])
    func newerStartOrExpiredSnapshotDoesNotRecoverSuspendedAttention(expired: Bool) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let start = Date(timeIntervalSince1970: 3_000_000)
        store.clock = { start }
        let id = "old-suspended-attention"
        func send(_ name: String, at offset: Double, extra: [String: Any] = [:]) {
            var value = envelope(name, session: id, extra: extra)
            value["ts"] = start.timeIntervalSince1970 + offset
            store.ingest(value)
        }
        send("SessionStart", at: 1)
        send("PermissionRequest", at: 4, extra: ["tool_name": "Bash", "tool_use_id": "waiting"])
        send("SessionEnd", at: 2)
        if expired { store.prune(now: start.addingTimeInterval(30)) }
        send("SessionStart", at: expired ? 3 : 5, extra: ["source": "resume"])
        #expect(store.sessions[id]?.attention == nil)
    }

    @Test(arguments: [(14.0, true), (15.0, false), (60.0, false)])
    func suspendedAttentionIsRecoveredOnlyInsideItsWindow(elapsed: Double, recovered: Bool) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var now = Date(timeIntervalSince1970: 3_000_000)
        store.clock = { now }
        let id = "suspended-window"
        store.ingest(envelope("SessionStart", session: id, ts: 1))
        store.ingest(envelope("PermissionRequest", session: id, ts: 4,
                              extra: ["tool_name": "Bash", "tool_use_id": "waiting"]))
        store.ingest(envelope("SessionEnd", session: id, ts: 2))
        now.addTimeInterval(elapsed)
        store.ingest(envelope("SessionStart", session: id, ts: 3, extra: ["source": "resume"]))
        #expect((store.sessions[id]?.attention != nil) == recovered)
    }

    @Test func loadSpoolReplaysWithoutTransitionsAndPrunesDead() throws {
        Paths.ensure()
        let alive = "alive-\(UUID().uuidString)"
        let dead = "dead-\(UUID().uuidString)"
        let nopid = "nopid-\(UUID().uuidString)"
        for (id, pid) in [(alive, Int(getpid())), (dead, 2_000_000), (nopid, 0)] {
            var e = envelope("UserPromptSubmit", session: id, ts: 1, pid: pid)
            e["ts"] = Date().timeIntervalSince1970
            let data = try JSONSerialization.data(withJSONObject: e)
            try data.write(to: try #require(Paths.spoolFile(id)))
        }
        try Data("not json".utf8).write(to: Paths.spool.appendingPathComponent("junk.json"))

        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var fired = 0
        store.onTransition = { _, _ in fired += 1 }
        store.loadSpool()
        #expect(fired == 0)
        #expect(store.sessions[alive]?.phase == .working)
        #expect(store.sessions[dead] == nil)  // pid gone -> pruned
        #expect(store.sessions[nopid] != nil)  // no pid, recent -> kept
        #expect(!FileManager.default.fileExists(atPath: try #require(Paths.spoolFile(dead)).path))
        #expect(FileManager.default.fileExists(atPath: try #require(Paths.spoolFile(alive)).path))
        store.remove(alive)
        store.remove(nopid)
    }

    @Test func pruneDropsPidlessSessionsAfterSixHours() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let old = Date().timeIntervalSince1970 - 7 * 3600
        let e = ["event": ["session_id": "old", "hook_event_name": "Stop"], "ts": old] as [String: Any]
        store.ingest(e)
        store.ingest(["event": ["session_id": "fresh", "hook_event_name": "Stop"]])
        store.prune()
        #expect(store.sessions["old"] == nil)
        #expect(store.sessions["fresh"] != nil)
    }
}

@Suite struct GitTests {
    @Test func branchFromHeadFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-\(UUID().uuidString)")
        let sub = root.appendingPathComponent("a/b")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("ref: refs/heads/feature/x\n".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        #expect(Git.branch(for: sub.path) == "feature/x")
        try Data("0123456789abcdef0123456789abcdef01234567\n".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        #expect(Git.branch(for: sub.path) == nil)
        #expect(Git.checkout(for: sub.path)?.head == .detached("0123456"))
        try Data("0123456789abcdef\n".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        #expect(Git.checkout(for: sub.path) == nil)
        #expect(Git.branch(for: "") == nil)
    }
}
