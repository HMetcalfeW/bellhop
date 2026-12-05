import Foundation
import Testing
@testable import Bellhop

// Regression tests for the review of the session-hygiene PR: a live Codex session must never be
// removed because some other TUI showed up, and a dead one must still go.

private final class Table { var procs: [CodexTerminals.Proc]? = [] }

/// A UUIDv7 whose time field is `date`.
private func thread(at date: Date, _ tail: Int = 0) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

private func tui(_ pid: Int32, start: Date, argv: [String] = ["codex"], cwd: String = "/work/app",
                 holding thread: String? = nil) -> CodexTerminals.Proc {
    var p = CodexTerminals.Proc(pid: pid, tty: "ttys\(pid)", started: start, argv: argv, cwd: cwd)
    if let thread { p.openFiles = ["/home/.codex/sessions/rollout-2026-12-05T00-00-00-\(thread).jsonl"] }
    return p
}

private func makeStore(_ table: Table) -> SessionStore {
    let s = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    s.codexSources = CodexTerminals.Sources(processes: { table.procs }, parents: { [:] }, appBundle: { _ in nil },
                                            environment: { _ in nil })
    s.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
    return s
}

private func event(_ name: String, _ id: String, ts: Double) -> [String: Any] {
    agentEnvelope(name, session: id, agent: "codex", ts: ts, pid: 900, cwd: "/work/app")
}

// MARK: - The reviewer's repros

@Suite struct ReviewRepro {
    init() { _ = TestEnv.support }

    // A plain `codex` TUI matched only as the one TUI in its directory; a second TUI opens there.
    @Test func secondTUIInSameDirRemovesAWorkingSession() {
        let table = Table()
        let a = CodexTerminals.Proc(pid: 500, tty: "ttys003", started: t0, argv: ["codex"], cwd: "/work/app")
        table.procs = [a]
        let st = makeStore(table)
        st.ingest(agentEnvelope("UserPromptSubmit", session: "a", agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        #expect(st.sessions["a"]?.origin == .cli)
        st.sweepCodexTerminals(now: at(2))
        #expect(st.sessions["a"] != nil)
        let b = CodexTerminals.Proc(pid: 501, tty: "ttys004", started: t0.addingTimeInterval(60), argv: ["codex"], cwd: "/work/app")
        table.procs = [a, b]  // TUI a is still running and working
        st.sweepCodexTerminals(now: at(3))
        #expect(st.sessions["a"] != nil, "a live, working session was removed")
    }

    // `codex resume old` then /new inside it: the old thread stays matched by argv forever. The
    // new thread is proven on the same process by the rollout file it holds open.
    @Test func resumedTUIKeepsOldThreadAliveAfterNew() {
        let table = Table()
        table.procs = [tui(500, start: t0, argv: ["codex", "resume", "old"], holding: "new")]
        let st = makeStore(table)
        st.ingest(agentEnvelope("Stop", session: "old", agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        st.ingest(agentEnvelope("Stop", session: "new", agent: "codex", ts: 2, pid: 900, cwd: "/work/app"))
        for d in 1...3 { st.sweepCodexTerminals(now: at(Double(d) * 86_400)) }
        #expect(st.sessions["old"] == nil, "stale your-turn row never leaves while the TUI runs another thread")
        #expect(st.sessions["new"] != nil, "the thread the TUI is on stays")
    }

    // A dead thread whose directory holds one unrelated TUI is "found" and never expires.
    @Test func unrelatedLoneTUIKeepsDeadSession() {
        let table = Table()
        table.procs = [CodexTerminals.Proc(pid: 600, tty: "ttys009", started: t0.addingTimeInterval(5000), argv: ["codex"], cwd: "/work/app")]
        let st = makeStore(table)
        st.ingest(agentEnvelope("Stop", session: "dead", agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        st.sweepCodexTerminals(now: at(86_400))
        #expect(st.sessions["dead"] == nil, "dead session kept by an unrelated TUI")
    }
}

// MARK: - Pinning

@Suite struct CodexPinningTests {
    init() { _ = TestEnv.support }

    private let id = thread(at: t0)
    private var mine: CodexTerminals.Proc { tui(500, start: at(-3)) }  // inside the creation window

    private func pinned(_ phase: String = "Stop") -> (SessionStore, Table) {
        let table = Table()
        table.procs = [mine]
        let store = makeStore(table)
        store.ingest(event("UserPromptSubmit", id, ts: 0.5))  // reads the origin; a bare PermissionRequest does not
        store.ingest(event(phase, id, ts: 1))
        store.sweepCodexTerminals(now: at(2))
        return (store, table)
    }

    @Test func aSecondTUIOpeningInTheDirectoryChangesNothingOncePinned() {
        for phase in ["UserPromptSubmit", "Stop", "PermissionRequest"] {
            let (store, table) = pinned(phase)
            table.procs = [mine, tui(501, start: at(60)), tui(502, start: at(-1))]
            for n in 0..<5 { store.sweepCodexTerminals(now: at(3 + Double(n))) }
            #expect(store.sessions[id] != nil, "\(phase) removed while its own TUI runs")
        }
    }

    @Test func aPinnedSessionGoesOnlyAfterTwoSweepsInARowMissIt() {
        let (store, table) = pinned()
        table.procs = []
        store.sweepCodexTerminals(now: at(3))
        #expect(store.sessions[id] != nil, "one miss")
        table.procs = [mine]  // a hit breaks the run
        store.sweepCodexTerminals(now: at(4))
        table.procs = []
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[id] != nil, "the run restarted")
        store.sweepCodexTerminals(now: at(6))
        #expect(store.sessions[id] == nil)
    }

    @Test func aLookalikeTUIDoesNotKeepAGoneOneAlive() {
        let (store, table) = pinned()
        table.procs = [tui(501, start: at(-1))]  // would match by the heuristic
        store.sweepCodexTerminals(now: at(3))
        store.sweepCodexTerminals(now: at(4))
        #expect(store.sessions[id] == nil)
    }

    @Test func aReusedPidIsADifferentProcess() {
        let (store, table) = pinned()
        table.procs = [tui(500, start: at(7200))]  // same pid, started later
        store.sweepCodexTerminals(now: at(3))
        store.sweepCodexTerminals(now: at(4))
        #expect(store.sessions[id] == nil)
    }

    @Test func aProcessWhoseArgvCannotBeReadNeverCountsAsGone() {
        for phase in ["Stop", "UserPromptSubmit", "PermissionRequest"] {
            let (store, table) = pinned(phase)
            var blind = mine
            blind.argv = []
            blind.describable = false
            table.procs = [blind]
            for n in 0..<6 { store.sweepCodexTerminals(now: at(3 + Double(n) * 86_400)) }
            #expect(store.sessions[id] != nil, "\(phase) removed on an unreadable argv")
        }
    }

    @Test func anUnreadableTableBreaksARunOfMisses() {
        let (store, table) = pinned()
        table.procs = []
        store.sweepCodexTerminals(now: at(3))
        table.procs = nil
        store.sweepCodexTerminals(now: at(4))
        table.procs = []
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[id] != nil)
        store.sweepCodexTerminals(now: at(6))
        #expect(store.sessions[id] == nil)
    }

    @Test func waitingOnTheOwnerFollowsThePinnedRuleToo() {
        for phase in ["PermissionRequest", "Stop"] {
            let (store, table) = pinned(phase)
            for day in 1...3 { store.sweepCodexTerminals(now: at(Double(day) * 86_400)) }
            #expect(store.sessions[id] != nil, "alive for days")
            table.procs = []
            store.sweepCodexTerminals(now: at(4 * 86_400))
            #expect(store.sessions[id] != nil)
            store.sweepCodexTerminals(now: at(4 * 86_400 + 4))
            #expect(store.sessions[id] == nil, "\(phase) goes once its process is truly gone")
        }
    }

    @Test func aResumeInANewTUIReplacesAGonePin() {
        let (store, table) = pinned()
        table.procs = [tui(700, start: at(9000), argv: ["codex", "resume", id])]
        store.sweepCodexTerminals(now: at(3))
        store.sweepCodexTerminals(now: at(4))
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[id] != nil)
        table.procs = []
        store.sweepCodexTerminals(now: at(6))
        store.sweepCodexTerminals(now: at(7))
        #expect(store.sessions[id] == nil)
    }

    @Test func aThreadWhoseOnlyTUIStartedLongAfterItIsNotKeptAlive() {
        let table = Table()
        table.procs = [tui(600, start: at(5000))]
        let store = makeStore(table)
        store.ingest(event("Stop", id, ts: 1))
        store.sweepCodexTerminals(now: at(2))
        store.sweepCodexTerminals(now: at(1 + Liveness.tuiGrace + 1))
        #expect(store.sessions[id] == nil)
    }

    @Test func aTUIOlderThanTheThreadStillCountsWhenItIsTheOnlyOne() {
        let table = Table()
        table.procs = [tui(600, start: at(-3600))]  // /new inside an hour-old TUI
        let store = makeStore(table)
        store.ingest(event("Stop", id, ts: 1))
        store.sweepCodexTerminals(now: at(1 + Liveness.tuiGrace + 1))
        #expect(store.sessions[id] != nil)
    }
}

// MARK: - A newer thread on the same TUI

@Suite struct CodexSupersededThreadTests {
    init() { _ = TestEnv.support }

    private let old = thread(at: t0, 1)
    private let new = thread(at: at(600), 2)

    private func tuiOnNew(_ table: Table) {
        table.procs = [tui(500, start: at(-3), argv: ["codex", "resume", old], holding: new)]
    }

    @Test func theOlderThreadGoesSilentlyWhenANewerOneIsProvenOnTheSameProcess() {
        let table = Table()
        tuiOnNew(table)
        let store = makeStore(table)
        var removed: [String] = [], transitions = 0
        store.onRemove = { removed.append($0) }
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.onTransition = { _, _ in transitions += 1 }
        store.sweepCodexTerminals(now: at(701))
        #expect(removed == [old])
        #expect(store.sessions[new] != nil)
        #expect(transitions == 0)
    }

    @Test func beforeTheNewerThreadExistsTheResumedOneStays() {
        let table = Table()
        tuiOnNew(table)
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        for day in 1...3 { store.sweepCodexTerminals(now: at(Double(day) * 86_400)) }
        #expect(store.sessions[old] != nil)
    }

    @Test func aWorkingOlderThreadIsLeftAlone() {
        let table = Table()
        tuiOnNew(table)
        let store = makeStore(table)
        store.ingest(event("UserPromptSubmit", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func threadsOnDifferentProcessesDoNotSupersedeEachOther() {
        let table = Table()
        table.procs = [tui(500, start: at(-3), argv: ["codex", "resume", old]),
                       tui(501, start: at(597), argv: ["codex", "resume", new])]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(Set(store.sessions.keys) == [old, new])
    }
}

// MARK: - The x on a row

@Suite struct DismissArmingTests {
    @Test(arguments: [
        (IslandTarget.jump("a"), true),
        (IslandTarget.dismiss("a"), true),
        (IslandTarget.jump("b"), false),
        (IslandTarget.dismiss("b"), false),
        (IslandTarget.resume("a"), false),
        (IslandTarget.open, false),
        (IslandTarget.showMore, false),
    ])
    func theXIsATargetOnlyWhileItsRowIsHovered(hovered: IslandTarget, armed: Bool) {
        #expect(DismissButton.isArmed(hovered: hovered, id: "a") == armed)
    }

    @Test func nothingHoveredMeansNoX() {
        #expect(!DismissButton.isArmed(hovered: nil, id: "a"))
    }
}
