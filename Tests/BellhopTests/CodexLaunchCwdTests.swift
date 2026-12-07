import Foundation
import Testing
@testable import Bellhop

// A Codex hook's `cwd` is the turn's working directory and follows the agent into other
// directories; the TUI process stays where it was launched. The incident these cover: the TUI
// was launched in /work, the agent then worked in /work/feature-map, and the jump found no TUI,
// said the terminal was closed and offered a Resume that started a second TUI.

private let thread = "01a2478b-af54-78d1-930f-225066fef282"
private let launchDir = "/work"
private let worktree = "/work/feature-map"
private let created = CodexTerminals.creationTime(ofThread: thread)!

private func tui(_ pid: Int32, start: TimeInterval, cwd: String = launchDir, argv: [String] = ["codex"]) -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, tty: "ttys\(pid)", started: created.addingTimeInterval(start), argv: argv, cwd: cwd)
}

/// A CLI session whose event cwd has left the launch directory.
private func movedSession(launchCwd: String? = launchDir, cwd: String = worktree) -> AgentSession {
    var s = AgentSession(id: thread, at: t0)
    s.agent = "codex"
    s.cwd = cwd
    s.launchCwd = launchCwd
    s.originator = "codex-tui"
    s.pid = 12726
    s.tty = ""
    s.env = ["__CFBundleIdentifier": "com.apple.Terminal"]
    return s
}

private func realIO(_ rec: JumpRecorder, _ procs: [CodexTerminals.Proc]) -> JumpIO {
    var io = rec.io
    let sources = CodexTerminals.Sources(processes: { procs }, parents: { [:] }, appBundle: { _ in nil },
                                         environment: { _ in ["__CFBundleIdentifier": "com.apple.Terminal"] })
    io.locateCodex = { id, cwd, lookup, done in
        done(CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup, sources: sources))
    }
    io.codexNearby = { id, cwd, done in
        done(CodexTerminals.nearbyTerminals(threadID: id, cwd: cwd, sources: sources))
    }
    return io
}

@Suite struct CodexLaunchCwdJumpTests {
    @Test func theIncidentOneTUIInTheLaunchDirectoryStartedInTheWindowIsFocused() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: movedSession(), io: realIO(rec, [tui(35431, start: 0)])) { outcomes.append($0) }
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys35431"))
        #expect(rec.traces.contains { $0.contains("route=codex-tui pid=35431") })
        #expect(!rec.traces.contains { $0.contains("codex-tui-missing") })
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func theSameWithoutAWindowMatchStillFocusesTheOnlyTUIInTheLaunchDirectory() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: movedSession(), io: realIO(rec, [tui(70, start: -3600)])) { outcomes.append($0) }
        #expect(rec.traces.contains { $0.contains("match=only-tui-in-directory") })
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func twoPlainTUIsInTheLaunchDirectoryAreNotFoundAndNeverClosed() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let procs = [tui(70, start: -3600), tui(71, start: -1800)]
        Jumper.jump(to: movedSession(), io: realIO(rec, procs)) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
        #expect(!rec.traces.contains { $0.contains("codex-tui-missing") })
    }

    @Test func noTUIInEitherDirectoryMeansTheTerminalIsClosed() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let elsewhere = tui(70, start: -3600, cwd: "/elsewhere")
        Jumper.jump(to: movedSession(), io: realIO(rec, [elsewhere])) { outcomes.append($0) }
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched)
        var none: [JumpIssue?] = []
        Jumper.jump(to: movedSession(), io: realIO(JumpRecorder(), [])) { none.append($0) }
        #expect(none == [.codexTerminalClosed])
    }

    @Test func aTUIInTheEventDirectoryAloneStillCounts() {
        // A thread resumed from the picker in another directory: its rollout names the first
        // directory, its TUI runs in the event's.
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: movedSession(), io: realIO(rec, [tui(70, start: -3600, cwd: worktree)])) { outcomes.append($0) }
        #expect(rec.traces.contains { $0.contains("route=codex-tui pid=70") })
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func aTUIInEachDirectoryCannotBeToldApart() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let procs = [tui(70, start: -3600), tui(71, start: -1800, cwd: worktree)]
        Jumper.jump(to: movedSession(), io: realIO(rec, procs)) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func anUnreadableTableIsNeitherClosedNorAmbiguous() {
        let rec = JumpRecorder()
        var io = rec.io
        let sources = CodexTerminals.Sources(processes: { nil }, parents: { [:] }, appBundle: { _ in nil }, environment: { _ in nil })
        io.locateCodex = { id, cwd, lookup, done in
            done(CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup, sources: sources))
        }
        io.codexNearby = { id, cwd, done in done(CodexTerminals.nearbyTerminals(threadID: id, cwd: cwd, sources: sources)) }
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: movedSession(), io: io) { outcomes.append($0) }
        #expect(!outcomes.contains(.codexTerminalClosed) && !outcomes.contains(.codexTabNotFound))
    }

    @Test func aSessionWithNoLaunchDirectoryBehavesAsBefore() {
        let s = movedSession(launchCwd: nil)
        #expect(s.tuiCwd == worktree && s.otherTuiCwds.isEmpty)
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: realIO(rec, [tui(70, start: -3600)])) { outcomes.append($0) }
        #expect(outcomes == [.codexTerminalClosed], "the old behaviour, kept when the rollout could not be read")
    }

    @Test func resumeStartsInTheLaunchDirectoryOnlyWhenNothingIsRunning() throws {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(movedSession(), io: realIO(rec, [])) { issues.append($0) }
        try #require(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("cd '/work' && '/opt/homebrew/bin/codex' resume \(thread)"))
        #expect(!rec.runs[0].args[1].contains("feature-map"))
        #expect(issues.isEmpty)
        rec.finishRun(0)
        #expect(issues == [nil])
    }

    @Test func resumeFocusesTheTUIInsteadOfStartingASecondOne() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        Jumper.resumeClosed(movedSession(), io: realIO(rec, [tui(35431, start: 0)]))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys35431"))
        #expect(!rec.runs[0].args[1].contains("resume"))
    }

    @Test func resumeNeverStartsASecondTUIWhileSeveralAreInTheLaunchDirectory() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(movedSession(), io: realIO(rec, [tui(70, start: -3600), tui(71, start: -1800)])) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched)
    }
}

@Suite struct CodexLaunchCwdLivenessTests {
    init() { _ = TestEnv.support }

    private func sources(_ procs: [CodexTerminals.Proc]) -> CodexTerminals.Sources {
        CodexTerminals.Sources(processes: { procs }, parents: { [:] }, appBundle: { _ in nil }, environment: { _ in nil })
    }

    @Test func aProbeAtTheLaunchDirectoryMatchesTheWindowTUI() {
        let t = tui(35431, start: 0)
        let probe = CodexTerminals.Probe(id: thread, cwd: launchDir, alsoIn: [worktree], origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([t]))?.verdicts == [thread: .matched(t.identity, exact: false)])
        #expect(CodexTerminals.sweep([probe], sources: sources([t]))?.soleTUI == [thread])
    }

    @Test func aProbeAtOnlyTheEventDirectoryIsTheOldMiss() {
        let probe = CodexTerminals.Probe(id: thread, cwd: worktree, origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(35431, start: 0)]))?.verdicts == [thread: .unmatched])
    }

    @Test func twoTUIsInTheWindowCannotBeToldApart() {
        let probe = CodexTerminals.Probe(id: thread, cwd: launchDir, alsoIn: [worktree], origin: .cli)
        let procs = [tui(70, start: -2), tui(71, start: 1, cwd: worktree)]
        #expect(CodexTerminals.sweep([probe], sources: sources(procs))?.verdicts == [thread: .unmatched])
        #expect(CodexTerminals.sweep([probe], sources: sources(procs))?.soleTUI == [])
    }

    @Test func noTUIInEitherDirectoryIsUnmatched() {
        let probe = CodexTerminals.Probe(id: thread, cwd: launchDir, alsoIn: [worktree], origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(70, start: 0, cwd: "/elsewhere")]))?.verdicts == [thread: .unmatched])
    }

    @Test func aWindowPinWithAnotherTUIInTheEventDirectoryIsNotTheSoleTUI() {
        let pinned = tui(70, start: 0)
        let other = tui(71, start: -3600, cwd: worktree)
        let probe = CodexTerminals.Probe(id: thread, cwd: launchDir, alsoIn: [worktree], origin: .cli)
        let swept = CodexTerminals.sweep([probe], sources: sources([pinned, other]))
        #expect(swept?.verdicts == [thread: .matched(pinned.identity, exact: false)])
        #expect(swept?.soleTUI == [])
    }

    @Test func aTUIOutsideTheThreadsDirectoriesMakesItsSupersessionEvidenceAmbiguous() {
        let mine = tui(70, start: 0)
        let probe = CodexTerminals.Probe(id: thread, cwd: launchDir, alsoIn: [worktree], origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([mine]))?.supersessionTUI == [thread: mine.identity])
        let swept = CodexTerminals.sweep([probe], sources: sources([mine, tui(71, start: 100, cwd: "/elsewhere")]))
        #expect(swept?.supersessionTUI[thread] == nil)
        #expect(swept?.soleTUI == [thread], "as the older thread it is still the only TUI in its directories")
    }

    private func store(_ procs: [CodexTerminals.Proc], launch: String?) -> SessionStore {
        let s = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        s.codexSources = sources(procs)
        s.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex-tui", launchCwd: launch) }
        s.ingest(agentEnvelope("Stop", session: thread, agent: "codex", ts: 1, pid: 900, cwd: worktree))
        return s
    }

    @Test func aLiveSessionThatMovedIsKeptPastTheGraceAndShowsItsEventDirectory() {
        let s = store([tui(35431, start: 0)], launch: launchDir)
        #expect(s.sessions[thread]?.launchCwd == launchDir)
        #expect(s.sessions[thread]?.cwd == worktree)
        #expect(s.sessions[thread]?.project == "feature-map", "the row still shows the working directory")
        s.sweepCodexTerminals(now: at(2))
        s.sweepCodexTerminals(now: at(1 + Liveness.tuiGrace + 1))
        #expect(s.sessions[thread] != nil)
    }

    @Test func storesMetadataWhenOnlyTheLaunchDirectoryChanges() {
        let s = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        s.detailsLookup = { _, _, _ in TitleLookup.Details(launchCwd: launchDir) }
        s.ingest(agentEnvelope("Stop", session: thread, agent: "codex", ts: 1, pid: 900, cwd: worktree))
        #expect(s.sessions[thread]?.launchCwd == launchDir)
    }

    @Test func theSameSessionWithoutALaunchDirectoryIsTheOldDrop() {
        let s = store([tui(35431, start: 0)], launch: nil)
        s.sweepCodexTerminals(now: at(2))
        s.sweepCodexTerminals(now: at(1 + Liveness.tuiGrace + 1))
        #expect(s.sessions[thread] == nil)
    }
}

@Suite struct CodexRolloutMetaTests {
    private static let dir = TranscriptFixture.tempDir()

    private func file(_ content: String) -> String {
        TranscriptFixture.write(content, to: Self.dir.appendingPathComponent(UUID().uuidString + ".jsonl")).path
    }

    private func meta(_ payload: String, pad: Int = 0) -> String {
        let tail = pad > 0 ? #","base_instructions":"\#(String(repeating: "p", count: pad))""# : ""
        return #"{"timestamp":"2026-12-05T11:46:09Z","type":"session_meta","payload":{\#(payload)\#(tail)}}"# + "\n"
    }

    @Test func readsTheLaunchDirectoryNextToTheOriginator() {
        let path = file(meta(#""id":"t","cwd":"/Users/h/Projects","originator":"codex-tui","cli_version":"1""#))
        #expect(CodexHistory.rolloutMeta(path: path) == .init(originator: "codex-tui", launchCwd: "/Users/h/Projects"))
        #expect(CodexHistory.rolloutOriginator(path: path) == "codex-tui")
    }

    @Test func aMissingCwdLeavesOnlyTheOriginator() {
        let path = file(meta(#""id":"t","originator":"codex-tui""#))
        #expect(CodexHistory.rolloutMeta(path: path) == .init(originator: "codex-tui", launchCwd: nil))
    }

    @Test func theCwdAloneIsReadWithoutAnOriginator() {
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"/w""#))) == .init(originator: nil, launchCwd: "/w"))
    }

    @Test func aFirstLineLongerThanTheCapStillYieldsAnEarlyCwd() {
        let path = file(meta(#""cwd":"/w","originator":"codex-tui""#, pad: CodexHistory.rolloutHeadSize * 2))
        #expect(CodexHistory.rolloutMeta(path: path).launchCwd == "/w")
    }

    @Test func malformedOrAbsentFirstLinesGiveNothing() {
        let nothing = CodexHistory.RolloutMeta()
        #expect(CodexHistory.rolloutMeta(path: nil) == nothing)
        #expect(CodexHistory.rolloutMeta(path: "") == nothing)
        #expect(CodexHistory.rolloutMeta(path: Self.dir.appendingPathComponent("nope.jsonl").path) == nothing)
        #expect(CodexHistory.rolloutMeta(path: file("")) == nothing)
        #expect(CodexHistory.rolloutMeta(path: file("not json at all\n")) == nothing)
        #expect(CodexHistory.rolloutMeta(path: file("{{{\n")) == nothing)
        // Not a session_meta line, even though it names a cwd.
        #expect(CodexHistory.rolloutMeta(path: file(#"{"type":"event_msg","payload":{"cwd":"/w"}}"# + "\n")) == nothing)
        // Cut off inside the value.
        #expect(CodexHistory.rolloutMeta(path: file(#"{"type":"session_meta","payload":{"cwd":"/Users/h"#)).launchCwd == nil)
        // A cwd that is empty, or holds a JSON escape, is not trusted.
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"""#))).launchCwd == nil)
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"/a\"b""#))).launchCwd == nil)
        // A cwd on a later line is ignored.
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""id":"t""#) + meta(#""cwd":"/w""#))).launchCwd == nil)
    }

    @Test func anOverlongCwdIsIgnored() {
        let long = "/" + String(repeating: "a", count: CodexHistory.maxLaunchCwdLength)
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"\#(long)""#))).launchCwd == nil)
    }

    @Test func liveDetailsCarryTheLaunchDirectoryFromTheHooksRollout() {
        let path = file(meta(#""cwd":"/Users/h/Projects","originator":"codex-tui""#))
        let details = TitleLookup.details(agent: "codex", id: "t1", transcriptPath: path, db: Self.dir.appendingPathComponent("none.sqlite"))
        #expect(details == TitleLookup.Details(originator: "codex-tui", launchCwd: "/Users/h/Projects"))
    }

    @Test func aLaunchDirectoryThatIsNotAbsoluteIsIgnored() {
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"relative/dir","originator":"codex-tui""#)))
            == .init(originator: "codex-tui", launchCwd: nil))
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"~/Projects""#))).launchCwd == nil)
        #expect(CodexHistory.rolloutMeta(path: file(meta(#""cwd":"/abs""#))).launchCwd == "/abs")
    }

    @Test func sessionDirectoriesFallBackToTheEventDirectory() {
        var s = AgentSession(id: "a", at: t0)
        s.cwd = worktree
        #expect(s.tuiCwd == worktree && s.otherTuiCwds.isEmpty)
        s.launchCwd = ""
        #expect(s.tuiCwd == worktree && s.otherTuiCwds.isEmpty)
        s.launchCwd = launchDir
        #expect(s.tuiCwd == launchDir && s.otherTuiCwds == [worktree])
        s.launchCwd = worktree
        #expect(s.otherTuiCwds.isEmpty)
    }
}

// MARK: - Supersession by a newer thread in the same TUI

/// A UUIDv7 whose time field is `date`.
private func thread(at date: Date, _ tail: Int) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

@Suite struct CodexLaunchCwdSupersessionTests {
    init() { _ = TestEnv.support }

    private let older = thread(at: at(-86_400), 1)
    private let newer = thread(at: at(600), 2)

    private func proc(_ pid: Int32, start: Double, cwd: String, argv: [String]) -> CodexTerminals.Proc {
        CodexTerminals.Proc(pid: pid, tty: "ttys\(pid)", started: at(start), argv: argv, cwd: cwd)
    }

    private func store(_ procs: [CodexTerminals.Proc], launch: [String: String],
                       work: @escaping (@escaping () -> Void) -> Void = { $0() }) -> SessionStore {
        let s = SessionStore(metadataWork: work, metadataDelivery: { $0() })
        s.codexSources = CodexTerminals.Sources(processes: { procs }, parents: { [:] }, appBundle: { _ in nil },
                                                environment: { _ in nil })
        s.detailsLookup = { _, id, _ in TitleLookup.Details(originator: "codex_cli_rs", launchCwd: launch[id]) }
        return s
    }

    @Test func aNewThreadWithTheSameLaunchDirectoryButAnotherEventDirectorySupersedes() {
        let x = proc(500, start: -3600, cwd: "/work/app", argv: ["codex", "resume", older])
        let s = store([x], launch: [older: "/work/app", newer: "/work/app"])
        s.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/app/sub"))
        s.sweepCodexTerminals(now: at(701))
        #expect(s.sessions[older] == nil)
        #expect(s.sessions[newer] != nil)
    }

    @Test func aNewerThreadPinnedToAnotherTUIDoesNotSupersede() {
        // B was created in /work/app, but runs in its own TUI Y in /work/other.
        let x = proc(500, start: -3600, cwd: "/work/app", argv: ["codex", "resume", older])
        let y = proc(501, start: 590, cwd: "/work/other", argv: ["codex", "resume", newer])
        let s = store([x, y], launch: [older: "/work/app", newer: "/work/app"])
        s.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/other"))
        s.sweepCodexTerminals(now: at(701))
        #expect(s.sessions[older] != nil, "its TUI X is alive")
        #expect(s.sessions[newer] != nil)
    }

    @Test(arguments: ["/work/other", ""])
    func aResumePickerThreadInAnotherTUIDoesNotSupersede(processCwd: String) {
        let x = proc(500, start: -3600, cwd: "/work/app", argv: ["codex", "resume", older])
        let y = proc(501, start: -1800, cwd: processCwd, argv: ["codex"])
        let s = store([x, y], launch: [older: "/work/app", newer: "/work/app"])
        s.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/other"))
        s.sweepCodexTerminals(now: at(701))
        #expect(Set(s.sessions.keys) == [older, newer])
    }

    @Test(arguments: [
        ("/work/other", false, false),
        ("", true, false),
        ("", false, true),
    ])
    func aNewerExactMatchNeedsAnUnambiguousOlderTUI(processCwd: String, olderExact: Bool, keepsOlder: Bool) {
        var x = olderExact
            ? proc(500, start: -3600, cwd: "/work/app", argv: ["codex", "resume", older])
            : proc(500, start: -86_401, cwd: "/work/app", argv: ["codex"])
        x.openFiles = ["/home/.codex/sessions/rollout-2026-12-05T00-00-00-\(newer).jsonl"]
        let y = proc(501, start: -86_402, cwd: processCwd, argv: ["codex"])
        let s = store([x, y], launch: [older: "/work/app", newer: "/work/app"])
        s.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/other"))
        s.sweepCodexTerminals(now: at(701))
        #expect(s.sessions[newer] != nil)
        #expect((s.sessions[older] != nil) == keepsOlder)
    }

    @Test func changedEventDirectoryMakesAnInFlightSweepIneligibleForSupersession() {
        let x = proc(500, start: -3600, cwd: "/work/app", argv: ["codex", "resume", older])
        let y = proc(501, start: -1800, cwd: "/work/other", argv: ["codex"])
        var jobs: [() -> Void] = []
        let s = store([x, y], launch: [older: "/work/app", newer: "/work/app"], work: { jobs.append($0) })
        s.ingest(agentEnvelope("Stop", session: older, agent: "codex", ts: 1, pid: 900, cwd: "/work/app"))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/app"))
        jobs.removeFirst()()
        jobs.removeFirst()()

        s.sweepCodexTerminals(now: at(701))
        s.ingest(agentEnvelope("Stop", session: newer, agent: "codex", ts: 700, pid: 900, cwd: "/work/other"))
        jobs.removeFirst()()
        jobs.removeFirst()()
        #expect(Set(s.sessions.keys) == [older, newer])
    }
}
