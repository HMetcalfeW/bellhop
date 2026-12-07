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
