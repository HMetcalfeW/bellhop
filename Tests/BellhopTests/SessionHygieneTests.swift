import Foundation
import Testing
@testable import Bellhop

// MARK: - Fixtures

private final class Calls { var processes = 0 }

/// Codex processes the test controls, standing in for the live process table.
private final class Machine {
    var procs: [CodexTerminals.Proc]? = []
    let calls = Calls()

    var sources: CodexTerminals.Sources {
        CodexTerminals.Sources(
            processes: { [self] in
                calls.processes += 1
                return procs
            },
            parents: { [:] }, appBundle: { _ in nil }, environment: { _ in nil })
    }

    /// A TUI whose argv names `thread`, so it matches whatever the directory.
    static func tui(_ thread: String, pid: Int32 = 500) -> CodexTerminals.Proc {
        CodexTerminals.Proc(pid: pid, tty: "ttys003", started: t0, argv: ["codex", "resume", thread], cwd: "/work/app")
    }
}

/// A Codex session as the shared daemon reports it: a pid, no terminal.
private func daemonSession(_ id: String, _ name: String = "UserPromptSubmit", ts: Double = 1) -> [String: Any] {
    agentEnvelope(name, session: id, agent: "codex", ts: ts, pid: 900, cwd: "/work/app")
}

private func makeStore(_ machine: Machine, originator: String? = nil, held: Box<[() -> Void]>? = nil) -> SessionStore {
    let store = held.map { box in
        SessionStore(metadataWork: { box.value.append($0) }, metadataDelivery: { $0() })
    } ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    store.codexSources = machine.sources
    if let originator { store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: originator) } }
    return store
}

private final class Box<T> { var value: T; init(_ v: T) { value = v } }

// MARK: - Codex TUI liveness

@Suite struct CodexTUILivenessTests {
    init() { _ = TestEnv.support }

    private let grace = Liveness.tuiGrace

    @Test func aSessionWhoseTUIIsRunningStaysHoweverOldItIs() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "Stop"))
        for day in 1...3 { store.sweepCodexTerminals(now: at(Double(day) * 86_400)) }
        #expect(store.sessions["a"] != nil)
    }

    @Test func aTUIFoundOnceAndNowGoneRemovesTheSessionSilently() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        var transitions = 0
        var removed: [String] = []
        store.onTransition = { _, _ in transitions += 1 }
        store.onRemove = { removed.append($0) }
        store.ingest(daemonSession("a", "Stop"))
        transitions = 0
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions["a"] != nil)

        machine.procs = []  // the TUI quit; the daemon lives on
        store.sweepCodexTerminals(now: at(9))  // seconds after the last event: no grace for a TUI that was there
        #expect(store.sessions["a"] != nil, "one miss is not enough")
        store.sweepCodexTerminals(now: at(13))
        #expect(store.sessions["a"] == nil)
        #expect(removed == ["a"])
        #expect(transitions == 0, "removal makes no sound and no peek")
    }

    @Test func aTUIThatWasNeverFoundGetsTenMinutesAfterTheLastEvent() {
        let machine = Machine()
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "Stop", ts: 1))
        store.sweepCodexTerminals(now: at(1 + grace))  // exactly at the limit: kept
        #expect(store.sessions["a"] != nil)
        store.sweepCodexTerminals(now: at(1 + grace + 1))
        #expect(store.sessions["a"] == nil)
    }

    @Test func aNeverFoundSessionIsKeptWhileWorkingAndGoesOnceItStops() {
        let machine = Machine()
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "UserPromptSubmit", ts: 1))
        store.sweepCodexTerminals(now: at(3 * 3600))
        #expect(store.sessions["a"]?.phase == .working)
        #expect(store.sessions["a"] != nil)
        store.ingest(daemonSession("a", "Stop", ts: 3 * 3600))
        store.sweepCodexTerminals(now: at(3 * 3600 + grace + 1))
        #expect(store.sessions["a"] == nil)
    }

    @Test func aNeverFoundSessionWaitingOnTheOwnerIsKeptButYourTurnAndReadyExpire() {
        let machine = Machine()
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("wait", "PermissionRequest", ts: 1))
        store.ingest(daemonSession("turn", "Stop", ts: 1))
        store.ingest(daemonSession("ready", "SessionStart", ts: 1))
        #expect(store.sessions["wait"]?.phase == .attention)
        #expect(store.sessions["turn"]?.phase == .yourTurn)
        #expect(store.sessions["ready"]?.phase == .idle)
        store.sweepCodexTerminals(now: at(1 + 3 * grace))
        #expect(store.sessions["wait"] != nil)
        #expect(store.sessions["turn"] == nil)
        #expect(store.sessions["ready"] == nil)
    }

    @Test func aWorkingSessionWhoseTUIVanishedIsStillRemoved() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "UserPromptSubmit"))
        store.sweepCodexTerminals(now: at(2))
        machine.procs = []
        store.sweepCodexTerminals(now: at(3))
        store.sweepCodexTerminals(now: at(7))
        #expect(store.sessions["a"] == nil)
    }

    @Test func anUnknownOriginWithNoTerminalIsHeldToTheSameRule() {
        let machine = Machine()
        let store = makeStore(machine)  // no rollout read: origin unknown
        store.ingest(daemonSession("a", "Stop"))
        #expect(store.sessions["a"]?.origin == .unknown)
        store.sweepCodexTerminals(now: at(1 + grace + 1))
        #expect(store.sessions["a"] == nil)
    }

    @Test func oneReadOfTheProcessTableServesEverySession() {
        let machine = Machine()
        let store = makeStore(machine, originator: "codex-tui")
        for id in ["a", "b", "c"] { store.ingest(daemonSession(id, "Stop")) }
        store.sweepCodexTerminals(now: at(2))
        #expect(machine.calls.processes == 1)
    }

    @Test func eachSessionIsMatchedToItsOwnTUI() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "Stop"))
        store.ingest(agentEnvelope("Stop", session: "b", agent: "codex", ts: 1, pid: 900, cwd: "/elsewhere"))
        store.sweepCodexTerminals(now: at(2))
        store.sweepCodexTerminals(now: at(1 + grace + 1))
        #expect(store.sessions["a"] != nil)
        #expect(store.sessions["b"] == nil)
    }

    // MARK: What the check leaves alone

    @Test func sessionsWithATerminalOrOfAnotherAgentOrFromVSCodeAreNotTUITracked() {
        let machine = Machine()
        let store = makeStore(machine)
        store.ingest(agentEnvelope("Stop", session: "tty", agent: "codex", ts: 1, pid: 900, tty: "ttys004"))
        store.ingest(agentEnvelope("Stop", session: "cl", agent: "claude", ts: 1, pid: 901))
        store.sweepCodexTerminals(now: at(1 + 3 * grace))
        #expect(Set(store.sessions.keys) == ["tty", "cl"])
        #expect(machine.calls.processes == 0, "nothing to look for, so no read")

        let vscode = makeStore(machine, originator: "codex_vscode")
        vscode.ingest(daemonSession("v", "Stop"))
        vscode.sweepCodexTerminals(now: at(1 + 3 * grace))
        #expect(vscode.sessions["v"] != nil)
        #expect(machine.calls.processes == 0)
    }

    @Test func anUnreadableProcessTableRemovesNothing() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "Stop"))
        store.sweepCodexTerminals(now: at(2))  // seen
        machine.procs = nil
        store.sweepCodexTerminals(now: at(1 + 5 * grace))
        #expect(store.sessions["a"] != nil)
    }

    @Test func anEventDuringTheLookKeepsTheSession() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let jobs = Box<[() -> Void]>([])
        let store = makeStore(machine, originator: "codex-tui", held: jobs)
        store.ingest(daemonSession("a", "Stop", ts: 1))
        jobs.value.removeAll()  // the metadata lookups the ingest queued
        store.sweepCodexTerminals(now: at(2))
        jobs.value.removeFirst()()  // seen

        machine.procs = []
        store.sweepCodexTerminals(now: at(3))
        store.ingest(daemonSession("a", "UserPromptSubmit", ts: 3))  // used again while the look was out
        jobs.value.removeLast()()
        #expect(store.sessions["a"] != nil)
    }

    @Test func aSecondSweepWhileOneIsOutStartsNoSecondRead() {
        let machine = Machine()
        let jobs = Box<[() -> Void]>([])
        let store = makeStore(machine, originator: "codex-tui", held: jobs)
        store.ingest(daemonSession("a", "Stop"))
        jobs.value.removeAll()
        store.sweepCodexTerminals(now: at(2))
        store.sweepCodexTerminals(now: at(3))
        #expect(jobs.value.count == 1)
        jobs.value[0]()
        store.sweepCodexTerminals(now: at(4))  // the first one has landed
        #expect(jobs.value.count == 2)
    }

    @Test func aRemovedSessionForgetsThatItsTUIWasSeen() {
        let machine = Machine()
        machine.procs = [Machine.tui("a")]
        let store = makeStore(machine, originator: "codex-tui")
        store.ingest(daemonSession("a", "Stop", ts: 1))
        store.sweepCodexTerminals(now: at(2))
        store.remove("a")
        machine.procs = []
        store.ingest(daemonSession("a", "Stop", ts: 100))  // the thread is used again, TUI not yet matchable
        store.sweepCodexTerminals(now: at(101))
        #expect(store.sessions["a"] != nil, "the grace applies again, not the seen-then-gone rule")
    }

    // MARK: The decision

    @Test(arguments: [
        // misses (nil: never pinned), phase, seconds since last event, gone
        (nil, Phase.yourTurn, 600.0, false),
        (nil, Phase.yourTurn, 601.0, true),
        (nil, Phase.idle, 601.0, true),
        (nil, Phase.working, 601.0, false),
        (nil, Phase.working, 86_400.0, false),
        (nil, Phase.attention, 86_400.0, false),
        (nil, Phase.error, 86_400.0, false),
        (1, Phase.yourTurn, 0.0, false),  // one miss is never enough
        (1, Phase.working, 0.0, false),
        (1, Phase.attention, 86_400.0, false),
        (2, Phase.yourTurn, 0.0, true),
        (2, Phase.working, 0.0, true),
        (2, Phase.attention, 0.0, true),  // pinned: gone is gone, whatever it was waiting on
        (2, Phase.error, 0.0, true),
    ] as [(Int?, Phase, Double, Bool)])
    func tuiGoneTable(misses: Int?, phase: Phase, since: Double, gone: Bool) {
        var s = session()
        s.agent = "codex"
        s.setPhase(phase, at: t0)
        #expect(Liveness.tuiGone(s, misses: misses, now: t0.addingTimeInterval(since)) == gone)
    }

    @Test func aSightingRestartsTheGraceOfAnUnpinnedSession() {
        var s = session()
        s.agent = "codex"
        s.setPhase(.yourTurn, at: t0)
        let seen = t0.addingTimeInterval(1000)
        #expect(!Liveness.tuiGone(s, misses: nil, lastSeen: seen, now: seen.addingTimeInterval(Liveness.tuiGrace)))
        #expect(Liveness.tuiGone(s, misses: nil, lastSeen: seen, now: seen.addingTimeInterval(Liveness.tuiGrace + 1)))
        // A sighting does not matter to a pinned one.
        #expect(Liveness.tuiGone(s, misses: 2, lastSeen: seen, now: seen))
    }

    @Test func onlyTerminallessNonVSCodeCodexSessionsAreTUITracked() {
        var s = session()
        s.agent = "codex"
        #expect(Liveness.tracksTUI(s))
        s.originator = "codex-tui"
        #expect(Liveness.tracksTUI(s))
        s.tty = "ttys001"
        #expect(!Liveness.tracksTUI(s))
        s.tty = "??"  // no controlling terminal
        #expect(Liveness.tracksTUI(s))
        s.tty = nil
        s.originator = "codex_vscode"
        #expect(!Liveness.tracksTUI(s))
        s.originator = "codex-tui"
        s.agent = "claude"
        #expect(!Liveness.tracksTUI(s))
    }
}

// MARK: - VS Code sessions idle-expire

@Suite struct VSCodeIdleExpiryTests {
    init() { _ = TestEnv.support }

    private func vscode(tty: String? = nil, originator: String? = "codex_vscode") -> AgentSession {
        var s = session()
        s.agent = "codex"
        s.pid = 900
        s.tty = tty
        s.originator = originator
        return s
    }

    @Test(arguments: [(7.0, true), (1.0, false), (6.0, false)])
    func aHostSessionExpiresAfterSixHoursEvenWhenConfirmedByALiveEvent(hours: Double, gone: Bool) {
        let now = t0.addingTimeInterval(hours * 3600 + (hours == 6 ? 0 : 1))
        #expect(Liveness.isGone(vscode(), restored: false, now: now, alive: { _ in true }) == gone)
    }

    @Test func theSameIdleHostSessionsOfOtherOriginsAreStillVouchedForByTheHost() {
        let now = t0.addingTimeInterval(7 * 3600)
        #expect(!Liveness.isGone(vscode(originator: nil), restored: false, now: now, alive: { _ in true }))
        #expect(!Liveness.isGone(vscode(originator: "codex-tui"), restored: false, now: now, alive: { _ in true }))
        #expect(!Liveness.isGone(vscode(tty: "ttys002"), restored: false, now: now, alive: { _ in true }))
        var claude = vscode()
        claude.agent = "claude"
        #expect(!Liveness.isGone(claude, restored: false, now: now, alive: { _ in true }))
    }

    @Test func aDeadHostStillEndsItImmediately() {
        #expect(Liveness.isGone(vscode(), restored: false, now: t0, alive: { _ in false }))
    }

    @Test func pruneAppliesItToALiveSessionTheStoreHolds() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_vscode") }
        store.ingest(agentEnvelope("Stop", session: "v", agent: "codex", ts: 1, pid: 900))  // a live event, not a replay
        store.prune(now: at(5 * 3600), alive: { _ in true })
        #expect(store.sessions["v"] != nil)
        store.prune(now: at(1 + 6 * 3600 + 1), alive: { _ in true })
        #expect(store.sessions["v"] == nil)
    }
}

// MARK: - Removing a session

@Suite struct DismissTests {
    init() { _ = TestEnv.support }

    private func store() -> SessionStore { SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }) }

    private func started(_ id: String = "a") -> SessionStore {
        let st = store()
        st.ingest(envelope("SessionStart", session: id, ts: 1))
        st.ingest(envelope("Stop", session: id, ts: 2))
        return st
    }

    @Test func aDismissedSessionIsGoneAndReportedAsRemovedButMakesNoTransition() {
        let st = started()
        st.ingest(envelope("SessionStart", session: "b", ts: 1))
        var removed: [String] = []
        var transitions = 0
        st.onRemove = { removed.append($0) }
        st.onTransition = { _, _ in transitions += 1 }
        st.dismiss("a")
        #expect(st.sessions["a"] == nil)
        #expect(st.sessions["b"] != nil)
        #expect(removed == ["a"])
        #expect(transitions == 0)
    }

    @Test func dismissingAnUnknownSessionDoesNothing() {
        let st = started()
        var removed = 0
        st.onRemove = { _ in removed += 1 }
        st.dismiss("nope")
        #expect(removed == 0)
        #expect(st.sessions["a"] != nil)
        // And it did not mark "nope" as dismissed: its first event is an ordinary one.
        st.ingest(envelope("Stop", session: "nope", ts: 3))
        #expect(st.sessions["nope"] != nil)
    }

    @Test(arguments: ["Stop", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "Notification", "SubagentStart", "SubagentStop"])
    func otherEventsDoNotBringItBack(name: String) {
        let st = started()
        st.dismiss("a")
        st.ingest(envelope(name, session: "a", ts: 10))
        #expect(st.sessions["a"] == nil)
    }

    @Test(arguments: ["UserPromptSubmit", "SessionStart", "PreToolUse"])
    func aPromptASessionStartOrAToolCallBringsItBack(name: String) {
        let st = started()
        st.dismiss("a")
        st.ingest(envelope("Stop", session: "a", ts: 5))  // ignored
        st.ingest(envelope(name, session: "a", ts: 10))
        #expect(st.sessions["a"] != nil)
        // It is an ordinary session again: later events apply.
        st.ingest(envelope("Stop", session: "a", ts: 11))
        #expect(st.sessions["a"]?.phase == .yourTurn)
    }

    @Test func itStaysHiddenAcrossManyIgnoredEvents() {
        let st = started()
        st.dismiss("a")
        for i in 0..<5 { st.ingest(envelope("Stop", session: "a", ts: Double(10 + i))) }
        #expect(st.sessions["a"] == nil)
    }

    @Test func dismissingOneSessionLeavesOthersTouchedByTheSameEventsAlone() {
        let st = started("a")
        st.ingest(envelope("SessionStart", session: "b", ts: 1))
        st.dismiss("a")
        st.ingest(envelope("Stop", session: "b", ts: 10))
        #expect(st.sessions["b"]?.phase == .yourTurn)
        #expect(st.sessions["a"] == nil)
    }

    @Test func sessionEndClearsTheDismissalSoALaterStartOfThatIdIsOrdinary() {
        let st = started()
        st.dismiss("a")
        st.ingest(envelope("SessionEnd", session: "a", ts: 10))
        st.ingest(envelope("Stop", session: "a", ts: 11))  // not a reviving event, yet it is not ignored now
        #expect(st.sessions["a"] != nil)
    }

    @Test func theSpoolFileIsRemovedAndNotLeftByIgnoredEvents() throws {
        let tag = UUID().uuidString.prefix(8)
        let id = "dismiss-\(tag)"
        Paths.ensure()
        let file = try #require(Paths.spoolFile(id))
        try Data("{}".utf8).write(to: file)
        let st = started(id)
        st.dismiss(id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try Data("{}".utf8).write(to: file)  // the hook spools every event, even one the app ignores
        st.ingest(envelope("Stop", session: id, ts: 10))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aDismissedCodexSessionStaysOutOfTheTUISweep() {
        let machine = Machine()
        let st = makeStore(machine, originator: "codex-tui")
        st.ingest(daemonSession("a", "Stop"))
        st.dismiss("a")
        st.sweepCodexTerminals(now: at(5))
        #expect(st.sessions["a"] == nil)
        #expect(machine.calls.processes == 0)
    }
}
