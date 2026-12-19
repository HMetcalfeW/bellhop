import Foundation
import Testing
@testable import Bellhop

// A Codex TUI shows as a row as soon as its process runs, not only after its first hook event; and a
// sweep that began from stale metadata never expires a live row.

private final class Machine {
    var procs: [CodexTerminals.Proc]? = []
    var sources: CodexTerminals.Sources {
        CodexTerminals.Sources(processes: { [self] in procs }, parents: { [:] }, appBundle: { _ in nil },
                               environment: { _ in nil })
    }
}

private final class Held { var jobs: [() -> Void] = [] }

private func millis(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

/// A UUIDv7 whose time field is `date`.
private func v7(at date: Date, _ tail: Int = 0) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

private let resumed = "01a24dd4-95c5-7000-8000-000000000001"

private func resume(_ id: String, pid: Int32 = 500, tty: String = "ttys002", start: Date = t0,
                    cwd: String = "/work/app") -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, tty: tty, started: start, argv: ["codex", "resume", id], cwd: cwd)
}

/// A plain `codex` holds its thread's rollout open; `holding` lists the threads whose rollouts it has.
private func plain(pid: Int32 = 501, tty: String = "ttys003", start: Date, cwd: String = "/work/app",
                   argv: [String] = ["codex"], holding: [String] = []) -> CodexTerminals.Proc {
    var proc = CodexTerminals.Proc(pid: pid, tty: tty, started: start, argv: argv, cwd: cwd)
    proc.openFiles = holding.map { "/home/.codex/sessions/rollout-2026-12-05T00-00-00-\($0).jsonl" }
    return proc
}

private func makeStore(_ machine: Machine, db: CodexFixture?, held: Held? = nil) -> SessionStore {
    let store = held.map { box in SessionStore(metadataWork: { box.jobs.append($0) }, metadataDelivery: { $0() }) }
        ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    store.codexSources = machine.sources
    store.codexThreads = db.map { .reading(db: $0.db) }
    return store
}

private func fixture(_ build: (CodexFixture) -> Void) -> CodexFixture {
    let f = CodexFixture()
    build(f)
    f.close()
    return f
}

/// The daemon's hook: its own pid and no terminal.
private func daemonHook(_ name: String, _ id: String, ts: Double, cwd: String = "/work/app") -> [String: Any] {
    agentEnvelope(name, session: id, agent: "codex", ts: ts, pid: 900, cwd: cwd)
}


// MARK: - A resumed thread appears

@Suite struct CodexDiscoveryResumeTests {
    init() { _ = TestEnv.support }

    @Test func aResumeWithNoRowAppearsWithItsTerminalBound() throws {
        let db = fixture { $0.codexThread(resumed, title: "Fix the build", first: "fix it", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.agent == "codex")
        #expect(row.displayTitle == "Fix the build")
        #expect(row.foundTitle == nil && row.generatedTitle == "Fix the build", "Codex's own title is not a thread name")
        #expect(row.cwd == "/work/app")
        #expect(row.tty == "ttys002")
        #expect(row.pid == 500)
        #expect(row.phase == .idle)
        #expect(row.hasTerminal)
        #expect(store.sessions.count == 1)
    }

    @Test func aDiscoveredResumeDisplaysWorkerActivityAlreadyReceived() throws {
        let db = fixture { $0.codexThread(resumed, title: "Fix the build", created: millis(at(-3600))) }
        let machine = Machine()
        let store = makeStore(machine, db: db)
        store.ingest(agentEnvelope("PermissionRequest", session: resumed, agent: "codex", ts: 2,
                                   extra: ["agent_id": "worker", "tool_name": "Read"]))
        store.ingest(agentEnvelope("SubagentStart", session: "other-root", agent: "codex", ts: 3,
                                   extra: ["agent_id": "unrelated-worker"]))
        #expect(Set(store.sessions.keys) == ["worker"])
        #expect(store.sessions["worker"]?.attention?.title == "Allow Read?")

        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.tty == "ttys002")
        #expect(row.subagents.map(\.id) == ["worker"])
        #expect(row.attentionFrom == "worker")
        #expect(store.sessions.count == 1)
    }

    @Test func theFirstPromptTitlesAThreadWithNoName() throws {
        let db = fixture { $0.codexThread(resumed, first: "make the island wider", created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(try #require(store.sessions[resumed]).displayTitle == "Make the island wider")
    }

    @Test func aThreadNameBeatsTheGeneratedTitleAndTheTwoStayApart() throws {
        let db = fixture { $0.codexThread(resumed, name: "Island width", title: "Generated", first: "make the island wider",
                                          created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.foundTitle == "Island width" && row.generatedTitle == "Generated")
        #expect(row.displayTitle == "Island width")
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedGeneratedTitleNeverBecomesANameAndTheHeadlineShowsInstead(form: RelayedForm) throws {
        let relayedTitle = form.message("please review the diff")
        let db = fixture { $0.codexThread(resumed, title: relayedTitle, first: "make the island wider", created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.foundTitle == nil && row.generatedTitle == nil)
        #expect(row.displayTitle == "Make the island wider")
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedFirstMessageTitlesNothing(form: RelayedForm) throws {
        let relayedFirst = form.message("please review the diff")
        let db = fixture { $0.codexThread(resumed, first: relayedFirst, created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.firstPrompt == nil && row.displayTitle == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedElementLongerThanTheCutLeavesNoOpenTagInTheFirstMessageOrTheTitle(form: RelayedForm) throws {
        let relayed = form.message(String(repeating: "peer words ", count: 80))
        #expect(relayed.count > 600, "longer than the 600 characters `clean` keeps")
        let text = "Fix the hover.\n" + relayed
        let db = fixture { $0.codexThread(resumed, title: text, first: text, created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.firstPrompt == "Fix the hover." && row.generatedTitle == "Fix the hover.")
        #expect(row.displayTitle == "Fix the hover.")
    }

    @Test func aResumeWhoseThreadIsNotInTheDatabaseIsSkipped() {
        let db = fixture { $0.codexThread("another", title: "Other", created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }

    @Test func anArchivedThreadIsSkipped() {
        let db = fixture { $0.codexThread(resumed, title: "Gone", created: millis(at(-60)), archived: true) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }

    @Test func aPickerResumeNamingNoThreadIsSkipped() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-60))) }
        let machine = Machine()
        machine.procs = [CodexTerminals.Proc(pid: 500, tty: "ttys002", started: t0, argv: ["codex", "resume", "--last"], cwd: "/work/app")]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }

    @Test func aSubagentThreadIsIgnored() {
        let spec = #"{"subagent":{"thread_spawn":{"parent_thread_id":"p","depth":1}}}"#
        let db = fixture { $0.codexThread(resumed, title: "Child", created: millis(at(-60)), source: spec) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }

    @Test func aThreadTheDatabaseCallsVSCodeStillAppearsWhenResumedInATerminal() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-60)), source: "vscode") }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[resumed] != nil)
    }

    @Test func nothingIsReadWithoutTheThreadSeam() {
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: nil)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }

    @Test func anUnreadableDatabaseIsSkippedSafely() throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let junk = dir.appendingPathComponent("state_5.sqlite")
        try Data("this is not a database".utf8).write(to: junk)
        let machine = Machine()
        machine.procs = [resume(resumed), plain(start: at(1))]
        for threads in [CodexDiscovery.Threads.reading(db: junk),
                        .reading(db: dir.appendingPathComponent("missing.sqlite"))] {
            let store = makeStore(machine, db: nil)
            store.codexThreads = threads
            store.sweepCodexTerminals(now: at(5))
            #expect(store.sessions.isEmpty)
        }
    }

    @Test func aDatabaseWithoutCreationTimesYieldsNoPlainMatch() {
        let f = CodexFixture(schema: "CREATE TABLE threads (id TEXT, title TEXT, first_user_message TEXT, cwd TEXT, archived INTEGER)")
        f.exec("INSERT INTO threads VALUES ('x', 'T', NULL, '/work/app', 0)")
        f.close()
        let machine = Machine()
        machine.procs = [plain(start: at(1), holding: ["x"])]
        let store = makeStore(machine, db: f)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions.isEmpty)
    }
}

// MARK: - A row that a hook made

@Suite struct CodexDiscoveryBindingTests {
    init() { _ = TestEnv.support }

    @Test func anExistingRowGetsTheTUIsTerminalAndPid() throws {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", resumed, ts: 1))
        #expect(store.sessions[resumed]?.pid == 900)
        #expect(store.sessions[resumed]?.hasTerminal == false)
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.tty == "ttys002")
        #expect(row.pid == 500)
        #expect(store.sessions.count == 1)
    }

    @Test func aDaemonHookDoesNotUndoTheBinding() throws {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", resumed, ts: 1))
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        store.ingest(daemonHook("UserPromptSubmit", resumed, ts: 10))
        let row = try #require(store.sessions[resumed])
        #expect(row.pid == 500)
        #expect(row.tty == "ttys002")
        #expect(row.phase == .working)
    }

    @Test func aHookWithItsOwnTerminalStillWins() throws {
        let machine = Machine()
        let store = makeStore(machine, db: nil)
        store.ingest(agentEnvelope("Stop", session: resumed, agent: "codex", ts: 1, pid: 777, tty: "ttys009", cwd: "/work/app"))
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        let row = try #require(store.sessions[resumed])
        #expect(row.pid == 777)
        #expect(row.tty == "ttys009")
        #expect(!row.tuiBound)
    }

    @Test func aBoundRowStillGoesWhenItsProcessDoes() {
        let machine = Machine()
        let store = makeStore(machine, db: nil)
        store.ingest(daemonHook("Stop", resumed, ts: 1))
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[resumed]?.tuiBound == true)
        machine.procs = []
        store.sweepCodexTerminals(now: at(6))
        #expect(store.sessions[resumed] != nil, "one miss")
        store.sweepCodexTerminals(now: at(7))
        #expect(store.sessions[resumed] == nil)
    }

    @Test func aBoundRowIsNotRemovedByTheDeadDaemonPidRule() {
        let machine = Machine()
        let store = makeStore(machine, db: nil)
        store.ingest(daemonHook("Stop", resumed, ts: 1))
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        store.prune(now: at(10), alive: { _ in false })
        #expect(store.sessions[resumed] != nil, "its own sweep watches its process, not prune")
    }
}

// MARK: - Its lifetime

@Suite struct CodexDiscoveryLifetimeTests {
    init() { _ = TestEnv.support }

    @Test func theRowGoesWhenItsProcessExits() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[resumed] != nil)
        machine.procs = []
        store.sweepCodexTerminals(now: at(6))
        #expect(store.sessions[resumed] != nil, "one miss is not an exit")
        store.sweepCodexTerminals(now: at(7))
        #expect(store.sessions[resumed] == nil)
    }

    @Test func aRowThatWentWhileItsProcessRunsIsNotMadeAgain() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        store.remove(resumed)  // superseded by `/new`, say
        store.sweepCodexTerminals(now: at(9))
        store.sweepCodexTerminals(now: at(13))
        #expect(store.sessions[resumed] == nil)
    }

    @Test func aNewProcessForTheSameThreadMakesTheRowAgain() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        machine.procs = []
        store.sweepCodexTerminals(now: at(6))
        store.sweepCodexTerminals(now: at(7))
        #expect(store.sessions[resumed] == nil)
        machine.procs = [resume(resumed, pid: 600, tty: "ttys004", start: at(100))]
        store.sweepCodexTerminals(now: at(105))
        #expect(store.sessions[resumed]?.pid == 600)
    }

    @Test func aHookMadeRowTheOwnerRemovedIsNotMadeAgainWhileItsProcessRuns() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", resumed, ts: 1))
        machine.procs = [resume(resumed)]
        store.sweepCodexTerminals(now: at(5))
        #expect(store.sessions[resumed]?.pid == 500)
        store.remove(resumed)
        store.sweepCodexTerminals(now: at(9))
        #expect(store.sessions[resumed] == nil)
    }

    @Test func aDismissedThreadStaysOutWhileItsProcessRuns() {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(5))
        store.dismiss(resumed)
        store.sweepCodexTerminals(now: at(9))
        #expect(store.sessions[resumed] == nil)
    }

    @Test func aHookAfterDiscoveryUpdatesTheSameRow() throws {
        let db = fixture { $0.codexThread(resumed, title: "T", created: millis(at(-3600))) }
        let machine = Machine()
        machine.procs = [resume(resumed)]
        let store = makeStore(machine, db: db)
        var moved: [Phase] = []
        store.onTransition = { _, old in moved.append(old) }
        store.sweepCodexTerminals(now: at(5))
        #expect(moved.isEmpty, "discovery is silent")
        store.ingest(daemonHook("UserPromptSubmit", resumed, ts: 6))
        store.ingest(daemonHook("Stop", resumed, ts: 9))
        store.sweepCodexTerminals(now: at(10))
        #expect(store.sessions.count == 1)
        let row = try #require(store.sessions[resumed])
        #expect(row.phase == .yourTurn)
        #expect(row.tty == "ttys002")
        #expect(row.pid == 500)
    }

    // #27: a picker resume elsewhere never supersedes a live row.
    @Test func aPickerResumeElsewhereDoesNotSupersedeALiveRow() {
        let older = v7(at: t0, 1), newer = v7(at: at(50), 2)
        let db = fixture {
            $0.codexThread(older, title: "Older", created: millis(t0))
            $0.codexThread(newer, title: "Newer", cwd: "/work/other", created: millis(at(50)))
        }
        let machine = Machine()
        let mine = plain(pid: 500, tty: "ttys003", start: at(-3))
        machine.procs = [mine]
        let store = makeStore(machine, db: db)
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
        store.ingest(agentEnvelope("UserPromptSubmit", session: older, agent: "codex", ts: 0.5, pid: 900, cwd: "/work/app"))
        store.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        store.sweepCodexTerminals(now: at(2))
        machine.procs = [mine, resume(newer, pid: 501, tty: "ttys004", start: at(100), cwd: "/work/other")]
        for n in 0..<4 { store.sweepCodexTerminals(now: at(110 + Double(n))) }
        #expect(store.sessions[newer] != nil, "the picker resume is listed")
        #expect(store.sessions[older] != nil, "its row is live: its TUI still runs")
    }
}

// MARK: - A plain `codex`

@Suite struct CodexDiscoveryPlainTests {
    init() { _ = TestEnv.support }

    @Test func aPlainCodexMatchesTheNewestThreadOfItsDirectoryCreatedAfterItStarted() throws {
        let db = fixture {
            $0.codexThread("before", title: "Older", created: millis(at(-100)))
            $0.codexThread("first", title: "First", created: millis(at(20)))
            $0.codexThread("second", title: "Second", created: millis(at(40)))
            $0.codexThread("elsewhere", title: "Elsewhere", cwd: "/work/other", created: millis(at(60)))
        }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["second"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(Set(store.sessions.keys) == ["second"])
        let row = try #require(store.sessions["second"])
        #expect(row.tty == "ttys003")
        #expect(row.pid == 501)
    }

    @Test func aThreadCreatedBeforeTheProcessStartedIsNotItsThread() {
        let db = fixture { $0.codexThread("early", title: "Early", created: millis(at(5))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["early"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func aPlainCodexWithNoThreadYetIsSkipped() {
        let db = fixture { _ in }
        let machine = Machine()
        machine.procs = [plain(start: at(10))]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func twoTUIsThatCouldEachHaveMadeTheThreadAreSkipped() {
        let db = fixture { $0.codexThread("new", title: "New", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(pid: 501, tty: "ttys003", start: at(10), holding: ["new"]), plain(pid: 502, tty: "ttys004", start: at(20), holding: ["new"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func aTUIThatStartedAfterTheThreadWasMadeIsNotAnAmbiguity() {
        let db = fixture { $0.codexThread("new", title: "New", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(pid: 501, tty: "ttys003", start: at(10), holding: ["new"]), plain(pid: 502, tty: "ttys004", start: at(50), holding: ["new"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions["new"]?.pid == 501)
    }

    @Test func twoThreadsCreatedAtTheSameInstantAreSkipped() {
        let db = fixture {
            $0.codexThread("a", title: "A", created: millis(at(40)))
            $0.codexThread("b", title: "B", created: millis(at(40)))
        }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["a", "b"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func aSubagentThreadIsNeverMatched() {
        let spec = #"{"subagent":{"thread_spawn":{"parent_thread_id":"p","depth":1}}}"#
        let db = fixture { $0.codexThread("child", title: "Child", created: millis(at(40)), source: spec) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["child"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func aThreadFromAnotherHostIsNotMatched() {
        let db = fixture { $0.codexThread("ext", title: "Ext", created: millis(at(40)), source: "vscode") }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["ext"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func aThreadAnotherTUINamesIsNotMatched() {
        let db = fixture { $0.codexThread(resumed, title: "Mine", cwd: "/work/app", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: [resumed]), resume(resumed, pid: 502, tty: "ttys004", start: at(-100), cwd: "/work/elsewhere")]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions[resumed]?.pid == 502)
    }

    @Test func aPlainCodexThatHoldsNoRolloutGetsNoRowAndCostsNoDatabaseRead() {
        var reads = 0
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: [])]
        let store = makeStore(machine, db: nil)
        store.codexThreads = CodexDiscovery.Threads(thread: { _ in nil }, createdAfter: { _ in reads += 1; return [] })
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
        #expect(reads == 0)
    }

    @Test func aPlainTUIDoesNotClaimAnExitedTUIsThread() {
        let other = v7(at: at(20), 2)
        let db = fixture { $0.codexThread(other, title: "Exited", created: millis(at(20))) }
        let machine = Machine()
        machine.procs = [plain(pid: 501, start: t0, holding: ["someone-elses-or-nothing"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(60))
        #expect(store.sessions.isEmpty, "a thread the TUI does not hold was matched: \(store.sessions.keys)")
    }

    @Test func aSupersededThreadOfAPlainTUIIsNotMadeAgain() {
        let t1 = v7(at: at(2), 1), t2 = v7(at: at(30), 2)
        let db = fixture {
            $0.codexThread(t1, title: "First", created: millis(at(2)))
            $0.codexThread(t2, title: "After new", created: millis(at(30)))
        }
        let machine = Machine()
        machine.procs = [plain(pid: 501, start: t0, holding: [t2])]
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", t2, ts: 31))
        store.sweepCodexTerminals(now: at(60))
        #expect(store.sessions[t1] == nil, "the thread /new replaced came back")
        #expect(store.sessions[t2] != nil)
    }

    @Test func aTUIHoldingBothRolloutsOfASupersededThreadDoesNotMakeTheOldRowAgain() {
        let t1 = v7(at: at(2), 1), t2 = v7(at: at(30), 2)
        let db = fixture {
            $0.codexThread(t1, title: "First", created: millis(at(2)))
            $0.codexThread(t2, title: "After new", created: millis(at(30)))
        }
        let machine = Machine()
        machine.procs = [plain(pid: 501, start: t0, holding: [t1, t2])]
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", t2, ts: 31))
        store.sweepCodexTerminals(now: at(60))
        #expect(store.sessions[t1] == nil, "the first sweep made the replaced thread's row")
        #expect(store.sessions[t2] != nil)
    }

    @Test func aThreadThatAlreadyHasARowIsNotMadeTwice() {
        let db = fixture { $0.codexThread("new", title: "New", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: ["new"])]
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", "new", ts: 45))
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.count == 1)
        #expect(store.sessions["new"]?.pid == 501, "the open rollout is proof enough to bind the hook row")
    }

    @Test func aPlainCodexWithoutTheRolloutDoesNotRebindAHookRow() {
        let db = fixture { $0.codexThread("new", title: "New", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), holding: [])]
        let store = makeStore(machine, db: db)
        store.ingest(daemonHook("Stop", "new", ts: 45))
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.count == 1)
        #expect(store.sessions["new"]?.pid == 900, "a plain codex is not proof enough to rebind a hook row")
    }

    @Test func aSubcommandIsNotATUI() {
        let db = fixture { $0.codexThread("new", title: "New", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), argv: ["codex", "login"], holding: ["new"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions.isEmpty)
    }

    @Test func theProcessesDirectoryFlagNamesTheThreadsDirectory() {
        let db = fixture { $0.codexThread("new", title: "New", cwd: "/work/other", created: millis(at(40))) }
        let machine = Machine()
        machine.procs = [plain(start: at(10), argv: ["codex", "-C", "/work/other"], holding: ["new"])]
        let store = makeStore(machine, db: db)
        store.sweepCodexTerminals(now: at(70))
        #expect(store.sessions["new"] != nil)
    }
}

// MARK: - A stale sweep

@Suite struct CodexStaleSweepTests {
    init() { _ = TestEnv.support }

    private let id = v7(at: t0)

    /// A session in /work/app whose TUI really runs in /work/launch, the directory the rollout will say.
    private func setUp(_ jobs: Held) -> (SessionStore, Machine) {
        let machine = Machine()
        machine.procs = [plain(pid: 500, start: at(-3), cwd: "/work/launch")]
        let store = makeStore(machine, db: nil, held: jobs)
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
        store.ingest(daemonHook("Stop", id, ts: 1))
        drain(jobs)
        return (store, machine)
    }

    private func drain(_ jobs: Held) {
        let ready = jobs.jobs
        jobs.jobs.removeAll()
        ready.forEach { $0() }
    }

    @Test func aCorrectedLiveRowSurvivesAStaleSweep() {
        let jobs = Held()
        let (store, _) = setUp(jobs)
        store.sweepCodexTerminals(now: at(Liveness.tuiGrace + 100))  // looks in /work/app: nothing
        let stale = jobs.jobs.removeLast()
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs", launchCwd: "/work/launch") }
        store.ingest(daemonHook("Stop", id, ts: 1))  // same time: only the metadata is newer
        drain(jobs)
        #expect(store.sessions[id]?.tuiCwd == "/work/launch")
        stale()
        #expect(store.sessions[id] != nil, "a verdict reached from the old directory was applied")
        store.sweepCodexTerminals(now: at(Liveness.tuiGrace + 101))
        drain(jobs)
        #expect(store.sessions[id] != nil, "the next sweep finds its TUI in the corrected directory")
    }

    @Test func aGenuineExpiryStillRemovesItsRow() {
        let jobs = Held()
        let (store, _) = setUp(jobs)
        store.sweepCodexTerminals(now: at(Liveness.tuiGrace + 100))
        drain(jobs)
        #expect(store.sessions[id] == nil)
    }
}
