import Foundation
import Testing
@testable import Bellhop

// What the store contributes to routing a click: whether a pid is still the session's own process
// (a pid is reused), which Recent entries are still running, and what it tells the Codex lookup.

private func claude(_ id: String = "c1", ts: Double = 1, pid: Int = 4242, started: Double? = nil,
                    name: String = "UserPromptSubmit") -> [String: Any] {
    var e = agentEnvelope(name, session: id, ts: ts, pid: pid, cwd: "/work/app")
    if let started { e["pid_started"] = started }
    return e
}

private func store() -> SessionStore {
    _ = TestEnv.support
    return SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
}

@Suite struct PidStartTimeTests {
    private let recorded = 1_700_000_000.25

    private func isGone(started: Double?, now currentStart: Double?, alive: Bool = true) -> Bool {
        var s = AgentSession(id: "c1", at: t0)
        s.agent = "claude"
        s.pid = 4242
        return Liveness.isGone(s, restored: true, now: at(10), alive: { _ in alive }, started: started, startOf: { _ in currentStart })
    }

    @Test func aLivePidWithAnotherStartTimeIsAnotherProcess() {
        #expect(isGone(started: recorded, now: recorded + 3600))
        #expect(isGone(started: recorded, now: recorded - 60))
    }

    @Test func aLivePidWithTheSameStartTimeIsTheSameSession() {
        #expect(!isGone(started: recorded, now: recorded))
        #expect(!isGone(started: recorded, now: recorded + 0.4), "rounding through JSON is not another process")
    }

    @Test func noRecordedStartTimeKeepsTodaysBehaviour() {
        #expect(!isGone(started: nil, now: 12345))
        #expect(isGone(started: nil, now: 12345, alive: false))
    }

    @Test func aStartTimeThatCannotBeReadNowDoesNotRemoveALiveSession() {
        #expect(!isGone(started: recorded, now: nil))
    }

    @Test func aDeadPidIsGoneWhateverTheStartTime() {
        #expect(isGone(started: recorded, now: recorded, alive: false))
    }

    @Test func theLiveReadFindsThisProcessAndNotANonexistentOne() throws {
        let mine = try #require(Liveness.processStart(getpid()))
        #expect(abs(mine - Date().timeIntervalSince1970) < 86_400 * 365 && mine <= Date().timeIntervalSince1970)
        #expect(Liveness.processStart(2_147_483_000) == nil)
    }

    @Test func aRestoredSessionWhosePidNowBelongsToAnotherProcessIsPruned() {
        let st = store()
        st.ingest(claude(started: recorded), replay: true)
        #expect(st.sessions["c1"] != nil)
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in self.recorded + 5000 })
        #expect(st.sessions["c1"] == nil)
    }

    @Test func aSessionWhosePidStillHasItsStartTimeIsKept() {
        let st = store()
        st.ingest(claude(started: recorded))
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in self.recorded })
        #expect(st.sessions["c1"] != nil)
    }

    @Test func anEnvelopeWithoutAStartTimeIsKeptWhileItsPidLives() {
        let st = store()
        st.ingest(claude(started: nil), replay: true)
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in self.recorded + 5000 })
        #expect(st.sessions["c1"] != nil)
    }

    @Test func aLaterEventWithoutAStartTimeForgetsTheOldOne() {
        let st = store()
        st.ingest(claude(ts: 1, started: recorded))
        st.ingest(claude(ts: 2, started: nil))
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in self.recorded + 5000 })
        #expect(st.sessions["c1"] != nil)
    }
}

@Suite struct RunningDismissedTests {
    private let entry = HistoryEntry(id: "c1", cwd: "/work/app", title: "T", lastActive: at(0))
    private let other = HistoryEntry(id: "c2", cwd: "/work/app", title: "U", lastActive: at(0))

    private func rig() -> (SessionStore, HistoryStore) {
        let st = store()
        let history = HistoryStore(preview: [entry, other])
        history.hide(whileRunningIn: st)
        return (st, history)
    }

    @Test func aDismissedSessionWhoseProcessRunsStaysOutOfRecent() {
        let (st, history) = rig()
        st.ingest(claude())
        #expect(history.entries.map(\.id) == ["c1", "c2"])
        st.dismiss("c1")
        #expect(st.sessions["c1"] == nil)
        #expect(history.entries.map(\.id) == ["c2"])
        #expect(Metrics.historyShown(history, []).map(\.id) == ["c2"])
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in nil })
        #expect(history.entries.map(\.id) == ["c2"], "still running after a prune")
    }

    @Test func itReturnsToRecentOnceItsProcessEnds() {
        let (st, history) = rig()
        st.ingest(claude(started: 500))
        st.dismiss("c1")
        st.prune(now: at(10), alive: { _ in false }, descendants: { _ in [] })
        #expect(history.entries.map(\.id) == ["c1", "c2"])
    }

    @Test func aPidTakenByAnotherProcessDoesNotKeepItHidden() {
        let (st, history) = rig()
        st.ingest(claude(started: 500))
        st.dismiss("c1")
        st.prune(now: at(10), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in 99_999 })
        #expect(history.entries.map(\.id) == ["c1", "c2"])
    }

    @Test func usingItAgainBringsTheRowBackAndClearsTheHiding() {
        let (st, history) = rig()
        st.ingest(claude(ts: 1))
        st.dismiss("c1")
        st.ingest(claude(ts: 2))
        #expect(st.sessions["c1"] != nil)
        #expect(st.runningDismissed.isEmpty)
        #expect(history.entries.map(\.id) == ["c1", "c2"], "live rows are left out by the list itself")
    }

    @Test func aSessionThatEndedItselfIsRecent() {
        let (st, history) = rig()
        st.ingest(claude(ts: 1))
        st.dismiss("c1")
        st.ingest(claude(ts: 2, name: "SessionEnd"))
        #expect(history.entries.map(\.id) == ["c1", "c2"])
    }

    @Test func nothingIsHiddenWithoutADismissalOrForACodexRowOrAClaudeRowWithNoProcess() {
        let (st, history) = rig()
        st.ingest(claude("c2", pid: 0))
        st.dismiss("c2")
        #expect(history.entries.map(\.id) == ["c1", "c2"])
        st.ingest(agentEnvelope("Stop", session: "c1", agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        st.dismiss("c1")
        #expect(history.entries.map(\.id) == ["c1", "c2"], "a Codex pid is the shared daemon's, not the thread's")
        #expect(st.runningDismissed.isEmpty)
    }

    @Test func aHistoryStoreWithNoStoreHidesNothing() {
        #expect(HistoryStore(preview: [entry]).entries == [entry])
    }
}

// MARK: - What the store tells the Codex lookup

private final class Table { var procs: [CodexTerminals.Proc]? = [] }

private func thread(at date: Date, _ tail: Int = 0) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

private func tui(_ pid: Int32, start: Date, argv: [String] = ["codex"]) -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, tty: "ttys\(pid)", started: start, argv: argv, cwd: "/work/app")
}

private func codexStore(_ table: Table) -> SessionStore {
    let st = store()
    st.codexSources = CodexTerminals.Sources(processes: { table.procs }, parents: { [:] }, appBundle: { _ in nil },
                                             environment: { _ in nil })
    st.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
    return st
}

private func codexEvent(_ name: String, _ id: String, ts: Double) -> [String: Any] {
    agentEnvelope(name, session: id, agent: "codex", ts: ts, pid: 900, cwd: "/work/app")
}

@Suite struct CodexJumpHintsTests {
    init() { _ = TestEnv.support }

    private let older = thread(at: at(-86_400), 1)
    private let newer = thread(at: at(600), 2)

    /// `codex resume <older>`, then /new made `<newer>` in it. `<older>` is working, so it is not removed as superseded.
    private func moved() -> (SessionStore, CodexTerminals.Proc) {
        let x = tui(500, start: at(-3600), argv: ["codex", "resume", older])
        let table = Table()
        table.procs = [x]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", older, ts: 1))
        st.ingest(codexEvent("UserPromptSubmit", newer, ts: 700))
        st.sweepCodexTerminals(now: at(701))
        return (st, x)
    }

    @Test func theTUIAThreadWasMadeInIsMovedOnForTheOlderThread() throws {
        let (st, x) = moved()
        #expect(st.sessions[older] != nil && st.sessions[newer] != nil)
        let row = try #require(st.sessions[older])
        let hints = st.jumpHints(for: row)
        #expect(hints.movedOn == [x.identity])
        // The older row's argv names that TUI, and a click on it finds no tab.
        let sources = codexProcessFixture([x])
        var cli = row
        cli.originator = "codex_cli_rs"
        #expect(CodexTerminals.jumpMatch(for: cli, sources: sources) != .ambiguous(1), "without hints the stale claim stands")
        #expect(CodexTerminals.jumpMatch(for: cli, hints: hints, sources: sources) == .ambiguous(1))
        #expect(CodexTerminals.proofMatch(threadID: older, hints: st.jumpHints(forThread: older, activeAt: at(1)),
                                          sources: sources) == .ambiguous(1))
    }

    @Test func theNewerThreadItselfIsNotToldItsTUIMovedOn() throws {
        let (st, _) = moved()
        let row = try #require(st.sessions[newer])
        #expect(st.jumpHints(for: row).movedOn.isEmpty)
    }

    @Test func aThreadWithNoNewerThreadHasNoMovedOnTUI() throws {
        let x = tui(500, start: at(-3600), argv: ["codex", "resume", older])
        let table = Table()
        table.procs = [x]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", older, ts: 1))
        st.sweepCodexTerminals(now: at(2))
        #expect(try st.jumpHints(for: #require(st.sessions[older])).movedOn.isEmpty)
    }

    @Test func aRecentEntryOlderThanTheNewerThreadIsToldToo() {
        let (st, x) = moved()
        #expect(st.jumpHints(forThread: older, activeAt: at(1)).movedOn == [x.identity])
        #expect(st.jumpHints(forThread: older, activeAt: at(900)).movedOn.isEmpty, "used after it: it moved back")
    }

    // MARK: Lone TUI

    private let loneID = thread(at: t0, 3)

    @Test func anUnpinnedRowOnlyTakesTheTUIItWasSeenWith() throws {
        let mine = tui(600, start: at(-100))  // well before the thread: never pinned, only guessed
        let table = Table()
        table.procs = [mine]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        st.sweepCodexTerminals(now: at(2))
        let row = try #require(st.sessions[loneID])
        let hints = st.jumpHints(for: row)
        #expect(hints.restrictLone && hints.loneTUI == mine.identity)
        #expect(hints.movedOn.isEmpty)
        var cli = row
        cli.originator = "codex_cli_rs"
        let own = codexProcessFixture([mine])
        #expect(CodexTerminals.jumpMatch(for: cli, hints: hints, sources: own) != .ambiguous(1))
        guard case .found(let found, .lone) = CodexTerminals.jumpMatch(for: cli, hints: hints, sources: own) else {
            Issue.record("its own TUI is not found")
            return
        }
        #expect(found.pid == 600)
        // Its TUI closes; one plain TUI is left in the folder, a stranger.
        let stranger = codexProcessFixture([tui(601, start: at(9000))])
        #expect(CodexTerminals.jumpMatch(for: cli, hints: hints, sources: stranger) == .ambiguous(1))
        // The first TUI seen is kept: a sweep that finds the stranger does not replace it.
        table.procs = [tui(601, start: at(9000))]
        st.sweepCodexTerminals(now: at(9001))
        #expect(st.jumpHints(for: try #require(st.sessions[loneID])).loneTUI == mine.identity)
    }

    @Test func aPlainThreadBesideAResumedTUIIsStillFoundAfterTheSweepJudgedIt() throws {
        // `codex resume <older>` is older's own TUI; thread B runs in a plain `codex` in the same folder.
        let held = tui(500, start: at(-3600), argv: ["codex", "resume", older])
        let mine = tui(600, start: at(-100))
        let table = Table()
        table.procs = [held, mine]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", older, ts: 0.5))
        st.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        st.sweepCodexTerminals(now: at(2))
        let row = try #require(st.sessions[loneID])
        let hints = st.jumpHints(for: row)
        #expect(hints.restrictLone && hints.loneTUI == mine.identity, "the held TUI is not a rival, so mine was recorded")
        var cli = row
        cli.originator = "codex_cli_rs"
        guard case .found(let found, .lone) = CodexTerminals.jumpMatch(for: cli, hints: hints,
                                                                     sources: codexProcessFixture([held, mine])) else {
            Issue.record("the plain TUI is not found after the sweep")
            return
        }
        #expect(found.pid == 600)
        // A resumed TUI nobody holds could be this thread's moved-on TUI: no lone TUI is recorded.
        let free = codexStore(table)
        free.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        free.sweepCodexTerminals(now: at(2))
        #expect(free.jumpHints(for: try #require(free.sessions[loneID])).loneTUI == nil)
    }

    @Test func aTUIThatStartedAfterTheThreadWentQuietIsNeverItsLoneTUI() throws {
        // The app restarted after the thread's own TUI closed: the first TUI a sweep sees is a stranger.
        let stranger = tui(601, start: at(5000))
        let table = Table()
        table.procs = [stranger]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1), replay: true)
        st.sweepCodexTerminals(now: at(5001))
        let row = try #require(st.sessions[loneID])
        let hints = st.jumpHints(for: row)
        #expect(hints.restrictLone && hints.loneTUI == nil)
        var cli = row
        cli.originator = "codex_cli_rs"
        #expect(CodexTerminals.jumpMatch(for: cli, hints: hints, sources: codexProcessFixture([stranger])) == .ambiguous(1))
        // A TUI that started a moment after the last event is within the clocks' slack.
        let table2 = Table()
        table2.procs = [tui(602, start: at(1 + CodexTerminals.startSlack))]
        let st2 = codexStore(table2)
        st2.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        st2.sweepCodexTerminals(now: at(2))
        #expect(st2.jumpHints(for: try #require(st2.sessions[loneID])).loneTUI == table2.procs?.first?.identity)
    }

    @Test func aRowNoSweepHasJudgedYetKeepsTheOldLoneBehaviour() throws {
        let table = Table()
        table.procs = [tui(600, start: at(-100))]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        let before = st.jumpHints(for: try #require(st.sessions[loneID]))
        #expect(!before.restrictLone, "a click before the first sweep has nothing to judge by")
        st.sweepCodexTerminals(now: at(2))
        let after = st.jumpHints(for: try #require(st.sessions[loneID]))
        #expect(after.restrictLone && after.loneTUI != nil)
    }

    @Test func aSweptRowWithNoLoneTUIRecordedIsExplicitlyRestricted() throws {
        let table = Table()
        table.procs = []
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", loneID, ts: 1))
        st.sweepCodexTerminals(now: at(2))
        let hints = st.jumpHints(for: try #require(st.sessions[loneID]))
        #expect(hints.restrictLone && hints.loneTUI == nil)
    }

    @Test func theTUIsPinnedToOtherThreadsAreOccupied() throws {
        let (st, x) = moved()
        #expect(try st.jumpHints(for: #require(st.sessions[newer])).occupied.contains(x.identity),
                "the older thread is pinned to it by its argv")
        #expect(st.jumpHints(forThread: "no-such-thread", activeAt: .distantFuture).occupied.contains(x.identity))
    }

    @Test func aPinnedRowIsNotRestrictedAndAnUnknownThreadHasNoHints() throws {
        let id = thread(at: t0, 4)
        let mine = tui(500, start: at(-3))  // inside the creation window: pinned
        let table = Table()
        table.procs = [mine]
        let st = codexStore(table)
        st.ingest(codexEvent("UserPromptSubmit", id, ts: 0.5))
        st.sweepCodexTerminals(now: at(2))
        #expect(try st.jumpHints(for: #require(st.sessions[id])) == CodexTerminals.JumpHints())
        let unknown = st.jumpHints(forThread: "not-a-row", activeAt: .distantFuture)
        #expect(unknown.movedOn.isEmpty && !unknown.restrictLone && unknown.loneTUI == nil)
    }
}
