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

/// `originators` names the originator a thread reports; the rest are interactive CLI threads.
private func makeStore(_ table: Table, originators: [String: String] = [:]) -> SessionStore {
    let s = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    s.codexSources = CodexTerminals.Sources(processes: { table.procs }, parents: { [:] }, appBundle: { _ in nil },
                                            environment: { _ in nil })
    s.detailsLookup = { _, id, _ in TitleLookup.Details(originator: originators[id] ?? "codex_cli_rs") }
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

    // `codex resume old` then /new inside it: the old thread stays matched by argv forever. Real
    // TUIs hold no rollout files open, so nothing but the process table and the events is known.
    @Test func resumedTUIKeepsOldThreadAliveAfterNew() {
        let table = Table()
        let old = thread(at: at(-86_400), 1), new = thread(at: at(600), 2)
        table.procs = [tui(500, start: at(-3600), argv: ["codex", "resume", old])]
        let st = makeStore(table)
        st.ingest(agentEnvelope("Stop", session: old, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        st.ingest(agentEnvelope("Stop", session: new, agent: "codex", ts: 700, pid: 900, cwd: "/work/app"))
        st.sweepCodexTerminals(now: at(701))  // the sweep that follows `new`'s first event
        #expect(st.sessions[old] == nil, "stale your-turn row never leaves while the TUI runs another thread")
        #expect(st.sessions[new] != nil, "the thread the TUI is on stays")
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

    private let old = thread(at: at(-86_400), 1)
    private let new = thread(at: at(600), 2)
    /// `codex resume old`, the only TUI in the directory, started before `new` existed.
    private var resumed: CodexTerminals.Proc { tui(500, start: at(-3600), argv: ["codex", "resume", old]) }

    private func store(_ procs: [CodexTerminals.Proc], oldEvent: String = "Stop", newEvent: String = "Stop",
                       newCwd: String = "/work/app", newTs: Double = 700) -> SessionStore {
        let table = Table()
        table.procs = procs
        let store = makeStore(table)
        store.ingest(event(oldEvent, old, ts: 1))
        store.ingest(agentEnvelope(newEvent, session: new, agent: "codex", ts: newTs, pid: 900, cwd: newCwd))
        return store
    }

    @Test func theOlderThreadGoesSilentlyWhenANewerOneAppearsInTheOnlyTUIsDirectory() {
        let store = store([resumed])
        var removed: [String] = [], transitions = 0
        store.onRemove = { removed.append($0) }
        store.onTransition = { _, _ in transitions += 1 }
        store.sweepCodexTerminals(now: at(701))
        #expect(removed == [old])
        #expect(store.sessions[new] != nil)
        #expect(transitions == 0)
    }

    @Test func aReadyOlderThreadGoesToo() {
        let store = store([resumed], oldEvent: "SessionStart")
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] == nil)
    }

    @Test func beforeTheNewerThreadExistsTheResumedOneStays() {
        let table = Table()
        table.procs = [resumed]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        for day in 1...3 { store.sweepCodexTerminals(now: at(Double(day) * 86_400)) }
        #expect(store.sessions[old] != nil)
    }

    @Test(arguments: ["UserPromptSubmit", "PermissionRequest"])
    func aWorkingOrWaitingOnTheOwnerOlderThreadIsNeverSuperseded(event name: String) {
        let store = store([resumed], oldEvent: name)
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func aThreadWithNoLaterEventIsNotNewer() {
        let store = store([resumed], newTs: 0.5)  // `new` last spoke before `old` did
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func aThreadCreatedBeforeTheTUIStartedIsNotNewer() {
        let table = Table()
        table.procs = [tui(500, start: at(1000), argv: ["codex", "resume", old])]  // `new` is older than it
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 1100))
        store.sweepCodexTerminals(now: at(1101))
        #expect(store.sessions[old] != nil)
    }

    @Test func aNewerThreadInAnotherDirectoryDoesNotSupersede() {
        let store = store([resumed], newCwd: "/work/other")
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func aSecondTUIInTheDirectoryMeansNoSupersede() {
        let store = store([resumed, tui(501, start: at(500))])
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    // F1: X resumed `old` in /work/app; Y runs in /work/other, holds no rollout open and names
    // neither thread. Codex reports `new`'s original cwd after a resume from elsewhere, so Y may be
    // the TUI `new` is really in, and the live `old` row in X must stay.
    @Test(arguments: [["codex"], ["codex", "resume"], ["codex", "resume", "--last"]])
    func aPickerResumeInAnotherDirectoryLeavesTheOlderRowAlone(argv: [String]) {
        let y = tui(501, start: at(500), argv: argv, cwd: "/work/other")
        let store = store([resumed, y])
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil, "a live row was removed")
        #expect(store.sessions[new] != nil)
    }

    // R27-2: X runs `/new` in /work/app while Y runs plain `codex` in /work/other. `new` is created
    // right then, and X is the only TUI that could have made it, so `old` goes whatever Y is.
    @Test func aNewThreadMadeInTheOnlyCandidateSupersedesDespiteATUIElsewhere() {
        let y = tui(501, start: at(500), cwd: "/work/other")
        let store = store([resumed, y], newTs: 601)
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] == nil, "/new in X left the old row behind")
        #expect(store.sessions[new] != nil)
    }

    // P1: B (cwd elsewhere) picker-resumed a thread in /work/app, chose "Use session directory" and
    // ran `/new`, so `new` is in /work/app but B made it. A is the only TUI in /work/app, yet it is
    // not the only one that could have made `new`, and B may hold `old`: the row stays.
    @Test(arguments: [["codex", "resume"], ["codex", "resume", "--last"], ["codex", "resume", "11111111-2222-7333-8444-555555555555"]])
    func aResumeElsewhereCouldHaveMadeTheNewThreadSoTheOlderRowStays(argv: [String]) {
        let b = tui(501, start: at(500), argv: argv, cwd: "/x")
        let store = store([resumed, b], newTs: 601)
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] != nil, "B may have made `new`, and may hold `old`")
        #expect(store.sessions[new] != nil)
    }

    @Test func aPlainTUIOrOneWithAnotherCdElsewhereStillLeavesTheCreatorKnown() {
        for argv in [["codex"], ["codex", "-C", "/work/third"]] {
            let y = tui(501, start: at(500), argv: argv, cwd: "/work/other")
            let store = store([resumed, y], newTs: 601)
            store.sweepCodexTerminals(now: at(602))
            #expect(store.sessions[old] == nil, "\(argv): only X could have made `new`")
        }
    }

    @Test func aTUIWhoseCdArgumentPointsIntoTheDirectoryMakesCreationAmbiguous() {
        let y = tui(501, start: at(500), argv: ["codex", "-C", "/work/app"], cwd: "/work/other")
        let store = store([resumed, y], newTs: 601)
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] != nil, "Y could have made `new`")
    }

    @Test func aTUIWithAnUnreadableDirectoryMakesCreationAmbiguous() {
        let store = store([resumed, tui(501, start: at(500), cwd: "")], newTs: 601)
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] != nil)
    }

    // Freshness is the first sighting alone: a first event close to the creation proves nothing,
    // because after a restart the spool hands back a long-ago thread's last event.
    @Test func aNewThreadSeenLateIsNotFreshSoNoCreatorIsRecorded() {
        let y = tui(501, start: at(500), cwd: "/work/other")
        let store = store([resumed, y], newTs: 601)
        store.sweepCodexTerminals(now: at(700))  // first sighting 100 s after creation, first event 1 s after
        #expect(store.sessions[old] != nil, "a late first sighting is a picker resume as far as anyone can tell")
        let late = self.store([resumed, y], newTs: 700)
        late.sweepCodexTerminals(now: at(701))
        #expect(late.sessions[old] != nil)
    }

    // F1 (restart): the spool replays only each thread's last event, so `new` replays with a first
    // event right after its creation although Y has been using it for hours. The sweep that sees it
    // for the first time is long after the creation: no creator, `old` stays live in X.
    @Test func aRestartThatReplaysALongAgoThreadDoesNotMakeItFresh() {
        let table = Table()
        table.procs = [resumed, tui(501, start: at(4000), argv: ["codex", "resume"], cwd: "/work/other")]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 601))  // replayed: created at 600
        store.ingest(event("Stop", new, ts: 4990))  // Y, which resumed `new` from the picker
        store.ingest(event("Stop", new, ts: 4995))
        store.sweepCodexTerminals(now: at(5000))
        #expect(store.sessions[old] != nil, "a live row was removed")
        #expect(store.sessions[new] != nil)
    }

    // F2: Y picker-resumed `old` at 500 (no claim in its argv), then X ran `/new` at 600. X made
    // `new`, but Y may still hold `old`: it started before `old`'s last update.
    @Test func aTUIElsewhereThatMayHaveResumedTheOlderThreadKeepsItsRow() {
        let table = Table()
        table.procs = [resumed, tui(501, start: at(400), argv: ["codex", "resume"], cwd: "/work/other")]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 500))
        store.ingest(event("Stop", new, ts: 601))
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] != nil, "old is live in Y")
    }

    @Test func aTUIElsewhereWithAnUnreadableDirectoryAlsoKeepsTheOlderRow() {
        let table = Table()
        table.procs = [resumed, tui(501, start: at(400), cwd: "")]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 500))
        store.ingest(event("Stop", new, ts: 601))
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] != nil)
    }

    @Test func aTUIElsewhereThatStartedAfterTheOlderThreadsLastUpdateCannotHoldIt() {
        let table = Table()
        table.procs = [resumed, tui(501, start: at(510), cwd: "/work/other")]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 500))
        store.ingest(event("Stop", new, ts: 601))
        store.sweepCodexTerminals(now: at(602))
        #expect(store.sessions[old] == nil, "Y started after old went quiet, so it never resumed old")
    }

    @Test func theCreatorIsDecidedOnTheFirstSweepOnly() {
        let table = Table()
        let cd = tui(501, start: at(500), argv: ["codex", "-C", "/work/app"], cwd: "/work/other")
        table.procs = [resumed, cd]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 601))
        store.sweepCodexTerminals(now: at(602))  // two candidates: no creator
        table.procs = [resumed, tui(502, start: at(600), cwd: "/work/other")]  // `cd` quit; the candidate is gone
        store.sweepCodexTerminals(now: at(603))  // a later look must not decide it afresh
        #expect(store.sessions[old] != nil)
    }

    @Test func anOlderThreadUpdatedAfterTheNewOneWasCreatedIsNotSuperseded() {
        let table = Table()
        table.procs = [resumed, tui(501, start: at(500), cwd: "/work/other")]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 605))  // spoke after `new` was created at 600
        store.ingest(event("Stop", new, ts: 606))
        store.sweepCodexTerminals(now: at(607))
        #expect(store.sessions[old] != nil)
    }

    @Test func aTUIWhoseDirectoryCannotBeReadAlsoMakesTheNewerThreadAmbiguous() {
        let blind = tui(501, start: at(500), cwd: "")
        let store = store([resumed, blind])
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func theAmbiguityNeverCostsTheOlderThreadItsOwnSupersession() {
        // `old` is a window pin in a plain TUI; another TUI elsewhere cannot hide that it is the
        // only one in its directory, and `new` is named by a rollout fd held by the same TUI.
        let table = Table()
        let oldID = thread(at: at(-86_400), 1)
        table.procs = [tui(500, start: at(-86_400 - 3), holding: new), tui(501, start: at(-50), cwd: "/work/other")]
        let store = makeStore(table)
        store.ingest(event("Stop", oldID, ts: -86_000))
        store.sweepCodexTerminals(now: at(-85_999))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[oldID] == nil)
        #expect(store.sessions[new] != nil)
    }

    // `codex`, then /new: the plain TUI has no UUID in its argv, so `old` is tied to it by the
    // creation window alone, and that is enough.
    @Test func aWindowPinIsSupersededByANewThreadInAPlainTUI() {
        let table = Table()
        let oldID = thread(at: at(-86_400), 1)
        table.procs = [tui(500, start: at(-86_400 - 3))]
        let store = makeStore(table)
        store.ingest(event("Stop", oldID, ts: -86_000))
        store.sweepCodexTerminals(now: at(-85_999))  // the sweep that pins it
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[oldID] == nil)
        #expect(store.sessions[new] != nil)
    }

    @Test func aWorkingWindowPinnedThreadIsKept() {
        let table = Table()
        let oldID = thread(at: at(-86_400), 1)
        table.procs = [tui(500, start: at(-86_400 - 3))]
        let store = makeStore(table)
        store.ingest(event("UserPromptSubmit", oldID, ts: -86_000))
        store.sweepCodexTerminals(now: at(-85_999))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[oldID] != nil)
    }

    // A run with no terminal of its own, the desktop app and the extension are threads in the same
    // directory that are not this TUI's.
    @Test(arguments: ["codex_exec", "codex-exec", "Codex Desktop", "codex_vscode", ""])
    func aNewerThreadThatIsNotAnInteractiveCLIOneDoesNotSupersede(originator: String) {
        let table = Table()
        table.procs = [resumed]
        let store = makeStore(table, originators: [new: originator])
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil, "\(originator)")
    }

    @Test func aNewerThreadWithATerminalOfItsOwnDoesNotSupersede() {
        let table = Table()
        table.procs = [resumed]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(agentEnvelope("Stop", session: new, agent: "codex", ts: 700, pid: 901, tty: "ttys009", cwd: "/work/app"))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] != nil)
    }

    @Test func aRolloutFdIsStillProofIfCodexEverHoldsOne() {
        let table = Table()
        table.procs = [tui(500, start: at(-3600), argv: ["codex"], holding: old)]
        let store = makeStore(table)
        store.ingest(event("Stop", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))
        #expect(store.sessions[old] == nil)
        #expect(store.sessions[new] != nil)
    }

    @Test func newerExactProofOutsideTheThreadDirectoriesOverridesASharedCachedPin() {
        let table = Table()
        table.procs = [tui(500, start: at(-3600), argv: ["codex", "resume", old], holding: new)]
        let store = makeStore(table)
        store.ingest(event("UserPromptSubmit", old, ts: 1))
        store.ingest(event("Stop", new, ts: 700))
        store.sweepCodexTerminals(now: at(701))  // both threads pin to the same process
        #expect(Set(store.sessions.keys) == [old, new])

        table.procs = [resumed, tui(501, start: at(702), argv: ["codex", "resume", new], cwd: "/other")]
        store.ingest(event("Stop", old, ts: 703))
        store.ingest(event("Stop", new, ts: 704))
        store.sweepCodexTerminals(now: at(705))
        #expect(Set(store.sessions.keys) == [old, new])
    }

    @Test(arguments: [true, false])
    func conflictingExactProofDoesNotSupersede(olderHasAnotherClaimant: Bool) {
        let named = olderHasAnotherClaimant ? old : new
        let held = olderHasAnotherClaimant ? new : old
        let x = tui(500, start: at(-3600), argv: ["codex", "resume", named], holding: held)
        let y = tui(501, start: at(-7200), argv: ["codex", "resume", named], cwd: "/other")
        let store = store([x, y])
        store.sweepCodexTerminals(now: at(701))
        #expect(Set(store.sessions.keys) == [old, new])
    }
}

// MARK: - What a guess may and may not do

@Suite struct CodexGuessTests {
    init() { _ = TestEnv.support }

    private let id = thread(at: t0)

    // N3: two TUIs started 3 s apart, both in the thread's window. Taking the newest and pinning it
    // forever removes a working session when the wrong one closes.
    @Test func twoTUIsInTheWindowPinNothingAndAWorkingSessionIsKept() {
        let table = Table()
        let first = tui(500, start: at(-4)), second = tui(501, start: at(-1))
        table.procs = [first, second]
        let store = makeStore(table)
        store.ingest(event("UserPromptSubmit", id, ts: 1))
        for n in 0..<3 { store.sweepCodexTerminals(now: at(2 + Double(n))) }
        #expect(store.sessions[id] != nil)
        table.procs = []  // a "newest wins" guess would have pinned `second`, and removed the session as it closed
        for n in 0..<4 { store.sweepCodexTerminals(now: at(10 + Double(n))) }
        #expect(store.sessions[id] != nil, "never pinned, and working: nothing removes it")
    }

    @Test func twoTUIsInTheWindowLeaveAWaitingSessionToTheGrace() {
        let table = Table()
        table.procs = [tui(500, start: at(-4)), tui(501, start: at(-1))]
        let store = makeStore(table)
        store.ingest(event("Stop", id, ts: 1))
        store.sweepCodexTerminals(now: at(2))
        #expect(store.sessions[id] != nil)
        store.sweepCodexTerminals(now: at(1 + Liveness.tuiGrace + 1))
        #expect(store.sessions[id] == nil)
    }

    // N2: the lone-TUI guess says "alive now", nothing more.
    @Test func theLoneGuessRestartsTheGraceButDoesNotPin() {
        let table = Table()
        table.procs = [tui(500, start: at(-3600))]
        let store = makeStore(table)
        store.ingest(event("Stop", id, ts: 1))
        let g = Liveness.tuiGrace
        store.sweepCodexTerminals(now: at(g + 100))  // 100 s past the grace: the guess keeps it
        #expect(store.sessions[id] != nil)
        table.procs = []
        for n in 1...3 { store.sweepCodexTerminals(now: at(g + 100 + Double(n))) }
        #expect(store.sessions[id] != nil, "not pinned: three misses in a row do not remove it")
        store.sweepCodexTerminals(now: at(2 * g + 100 + 1))
        #expect(store.sessions[id] == nil, "gone once the grace after the last sighting has passed")
    }

    @Test func aLoneGuessNeverSupersedesAnOlderThread() {
        let table = Table()
        let old = thread(at: at(-86_400), 1), new = thread(at: at(600), 2)
        table.procs = [tui(500, start: at(-100_000))]  // plain `codex`: both threads can only be guessed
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
