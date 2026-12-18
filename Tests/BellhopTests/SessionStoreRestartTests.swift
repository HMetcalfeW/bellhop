import Foundation
import Testing
@testable import Bellhop

// `SessionStore.restartContext(for:)`: what the stop needs that a row does not hold.

private final class Table { var procs: [CodexTerminals.Proc]? = [] }

private func claudeEvent(_ id: String = "c1", ts: Double = 1, pid: Int = 4242, started: Double? = 1_700_000_000.25,
                         tty: String? = "ttys005") -> [String: Any] {
    var e = agentEnvelope("UserPromptSubmit", session: id, ts: ts, pid: pid, tty: tty, cwd: "/work/app")
    if let started { e["pid_started"] = started }
    return e
}

private func store(_ table: Table = Table()) -> SessionStore {
    _ = TestEnv.support
    let s = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    s.codexSources = CodexTerminals.Sources(processes: { table.procs }, parents: { [:] }, appBundle: { _ in nil },
                                            environment: { _ in nil })
    s.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
    return s
}

/// A UUIDv7 whose time field is `date`, so each thread has its own id.
private func thread(at date: Date, _ tail: Int = 0) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

private func tui(_ pid: Int32, argv: [String], start: Date = t0) -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, tty: "ttys\(pid)", started: start, argv: argv, cwd: "/work/app")
}

private func codexEvent(_ id: String, ts: Double) -> [String: Any] {
    var e = agentEnvelope("Stop", session: id, agent: "codex", ts: ts, pid: 900, cwd: "/work/app")
    e["pid_started"] = 1_600_000_000.5  // the shared daemon's start, not the TUI's
    return e
}

@Suite("SessionStoreRestart claude")
struct SessionStoreRestartClaudeTests {
    @Test("a Claude row gives its pid, the start the hook recorded and its terminal")
    func recorded() throws {
        let st = store()
        st.ingest(claudeEvent())
        let context = try #require(st.restartContext(for: "c1"))
        #expect(context.pid == 4242)
        #expect(context.recordedStart == Date(timeIntervalSince1970: 1_700_000_000.25))
        #expect(context.tty == "ttys005")
        #expect(context.pin == nil)
        #expect(context.processStart == Date(timeIntervalSince1970: 1_700_000_000.25))
    }

    @Test("a hook that recorded no start leaves it nil, with the pid still known")
    func noStart() throws {
        let st = store()
        st.ingest(claudeEvent(started: nil))
        let context = try #require(st.restartContext(for: "c1"))
        #expect(context.pid == 4242)
        #expect(context.recordedStart == nil)
        #expect(context.processStart == nil)
    }

    @Test("a later event with another pid updates both together")
    func newerPid() throws {
        let st = store()
        st.ingest(claudeEvent(ts: 1, pid: 4242, started: 1_700_000_000))
        st.ingest(claudeEvent(ts: 2, pid: 5151, started: 1_700_005_000))
        let context = try #require(st.restartContext(for: "c1"))
        #expect(context.pid == 5151)
        #expect(context.recordedStart == Date(timeIntervalSince1970: 1_700_005_000))
    }

    @Test("a start the hook sent that is not a real time is not a start", arguments: [0.0, -5, Double.nan, .infinity, -.infinity])
    func invalidStart(_ start: Double) throws {
        let st = store()
        st.ingest(claudeEvent(started: start))
        let context = try #require(st.restartContext(for: "c1"))
        #expect(context.pid == 4242)
        #expect(context.recordedStart == nil)
    }

    @Test("two Claude rows that record one process are neither verifiable")
    func sharedProcess() throws {
        let st = store()
        st.ingest(claudeEvent("c1", ts: 1))
        #expect(try #require(st.restartContext(for: "c1")).recordedStart != nil)
        // A second session id in the same process whose older row was not dropped by a session start.
        st.ingest(claudeEvent("c2", ts: 2))
        #expect(try #require(st.restartContext(for: "c1")).recordedStart == nil)
        #expect(try #require(st.restartContext(for: "c2")).recordedStart == nil)
        st.remove("c2")
        #expect(try #require(st.restartContext(for: "c1")).recordedStart != nil, "alone again")
    }

    @Test("a session start in the same process drops the older row, so the newer one stays verifiable")
    func sessionStartDropsTheOlderRow() throws {
        let st = store()
        st.ingest(claudeEvent("c1", ts: 1))
        var start = agentEnvelope("SessionStart", session: "c2", ts: 2, pid: 4242, tty: "ttys005", cwd: "/work/app")
        start["pid_started"] = 1_700_000_000.25
        st.ingest(start)
        #expect(st.restartContext(for: "c1") == nil)
        #expect(try #require(st.restartContext(for: "c2")).recordedStart != nil)
    }

    @Test("rows in different processes do not affect each other")
    func separateProcesses() throws {
        let st = store()
        st.ingest(claudeEvent("c1", ts: 1, pid: 4242))
        st.ingest(claudeEvent("c2", ts: 2, pid: 5151))
        #expect(try #require(st.restartContext(for: "c1")).recordedStart != nil)
        #expect(try #require(st.restartContext(for: "c2")).recordedStart != nil)
    }

    @Test("an id the store does not know has no context, and a removed row loses it")
    func unknown() {
        let st = store()
        #expect(st.restartContext(for: "nope") == nil)
        st.ingest(claudeEvent())
        #expect(st.restartContext(for: "c1") != nil)
        st.remove("c1")
        #expect(st.restartContext(for: "c1") == nil)
    }

    @Test("a row with no terminal gives a nil terminal")
    func noTerminal() throws {
        let st = store()
        st.ingest(claudeEvent(tty: nil))
        #expect(try #require(st.restartContext(for: "c1")).tty == nil)
    }

    @Test("the hints are the store's own jump hints for the row")
    func hints() throws {
        let st = store()
        st.ingest(claudeEvent())
        let row = try #require(st.sessions["c1"])
        #expect(try #require(st.restartContext(for: "c1")).jumpHints == st.jumpHints(for: row))
    }
}

@Suite("SessionStoreRestart codex")
struct SessionStoreRestartCodexTests {
    @Test("a pinned Codex row gives the pin, the TUI's pid and terminal, and no recorded start")
    func pinned() throws {
        let table = Table()
        let id = thread(at: at(-3600), 1)
        let p = tui(500, argv: ["codex", "resume", id])
        table.procs = [p]
        let st = store(table)
        st.ingest(codexEvent(id, ts: 1))
        // Before the sweep the daemon's start is on file but is not the row's process.
        #expect(try #require(st.restartContext(for: id)).recordedStart == nil)
        st.sweepCodexTerminals(now: at(2))
        let context = try #require(st.restartContext(for: id))
        #expect(context.pin == p.identity)
        #expect(context.pid == 500)
        #expect(context.tty == "ttys500")
        #expect(context.recordedStart == nil, "the hook's start is the shared daemon's")
        #expect(context.processStart == p.started, "the process start is the pinned TUI's")
    }

    @Test("an unpinned Codex row has no pin")
    func unpinned() throws {
        let st = store()
        st.ingest(codexEvent(thread(at: at(-3600), 2), ts: 1))
        let context = try #require(st.restartContext(for: thread(at: at(-3600), 2)))
        #expect(context.pin == nil)
        #expect(context.recordedStart == nil)
    }

    @Test("another row's pin is occupied, and a newer row's pin has moved on")
    func hintsCarryOtherRows() throws {
        let table = Table()
        let older = thread(at: at(-7200), 1), newer = thread(at: at(-3600), 2)
        let pOlder = tui(500, argv: ["codex", "resume", older], start: at(-7300))
        let pNewer = tui(501, argv: ["codex", "resume", newer], start: at(-3700))
        table.procs = [pOlder, pNewer]
        let st = store(table)
        st.ingest(codexEvent(older, ts: 1))
        st.ingest(codexEvent(newer, ts: 50))
        st.sweepCodexTerminals(now: at(60))
        let forOlder = try #require(st.restartContext(for: older))
        #expect(forOlder.pin == pOlder.identity)
        #expect(forOlder.jumpHints.occupied == [pNewer.identity])
        #expect(forOlder.jumpHints.movedOn == [pNewer.identity], "the newer thread's TUI is not the older thread's")
        let forNewer = try #require(st.restartContext(for: newer))
        #expect(forNewer.pin == pNewer.identity)
        #expect(forNewer.jumpHints.occupied == [pOlder.identity])
        #expect(forNewer.jumpHints.movedOn.isEmpty)
    }
}
