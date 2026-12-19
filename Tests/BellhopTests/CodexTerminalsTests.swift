import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// 2026-12-05 13:51:06 local time, give or take: the creation time inside this id.
private let threadB = "01a2478b-af54-78d1-930f-225066fef282"
private let threadA = "01a24772-3cca-7430-b3cb-afd748a331de"
private let created = CodexTerminals.creationTime(ofThread: threadB)!

private func tui(_ pid: Int32, tty: String = "ttys003", start: TimeInterval, cwd: String = "/work/app",
                 argv: [String] = ["codex"], comm: String = "codex") -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, comm: comm, tty: tty, started: created.addingTimeInterval(start), argv: argv, cwd: cwd)
}

private func rollout(_ id: String) -> String {
    "/Users/me/.codex/sessions/2026/12/05/rollout-2026-12-05T13-51-06-\(id).jsonl"
}

private func jumpFixtureSession(threadID: String = threadB, cwd: String = "/work/app",
                                originator: String? = "codex-tui") -> AgentSession {
    var session = AgentSession(id: threadID, at: t0)
    session.agent = "codex"
    session.cwd = cwd
    session.originator = originator
    return session
}

private extension CodexTerminals.JumpMatch {
    var foundPID: Int32? {
        guard case .found(let terminal, _) = self else { return nil }
        return terminal.pid
    }
}

private func terminalFrom(_ match: CodexTerminals.JumpMatch) -> CodexTerminals.Terminal? {
    guard case .found(let terminal, _) = match else { return nil }
    return terminal
}

private func liveTerminal(threadID: String, cwd: String, from processes: [CodexTerminals.Proc]) -> CodexTerminals.Terminal? {
    terminalFrom(CodexTerminals.jumpMatch(for: jumpFixtureSession(threadID: threadID, cwd: cwd),
                                          sources: codexProcessFixture(processes)))
}

private func proofTerminal(threadID: String, from processes: [CodexTerminals.Proc]) -> CodexTerminals.Terminal? {
    terminalFrom(CodexTerminals.proofMatch(threadID: threadID, sources: codexProcessFixture(processes)))
}

/// A UUIDv7 whose time field is `date`.
private func uuid7(at date: Date) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-000000000000"
}

@Suite struct CodexTerminalsMatchTests {
    @Test func creationTimeIsTheUUIDv7Prefix() {
        #expect(CodexTerminals.creationTime(ofThread: "01a2478b-af54-78d1-930f-225066fef282")
            == Date(timeIntervalSince1970: Double(0x01a2_478b_af54) / 1000))
        #expect(CodexTerminals.creationTime(ofThread: "019a-b") == nil)
        #expect(CodexTerminals.creationTime(ofThread: "01a2478b-af54-48d1-930f-225066fef282") == nil)  // version 4
        #expect(CodexTerminals.creationTime(ofThread: "") == nil)
    }

    @Test func isUUIDAcceptsASCIIHexAndRejectsFullwidthAndMalformedStrings() {
        #expect(CodexTerminals.isUUID("01a2478b-af54-78d1-930f-225066fef282"))
        #expect(CodexTerminals.isUUID("01A2478B-AF54-78D1-930F-225066FEF282"))
        #expect(!CodexTerminals.isUUID("\u{FF10}1a2478b-af54-78d1-930f-225066fef282"))
        #expect(!CodexTerminals.isUUID("\u{FF21}1a2478b-af54-78d1-930f-225066fef282"))
        #expect(!CodexTerminals.isUUID("\u{FF41}1a2478b-af54-78d1-930f-225066fef282"))
        #expect(!CodexTerminals.isUUID("01a2478g-af54-78d1-930f-225066fef282"))
        #expect(!CodexTerminals.isUUID("01a2478b-af54-78d1-930f-225066fef28"))
        #expect(!CodexTerminals.isUUID(""))
    }

    @Test func argvNamingTheThreadWinsWhateverTheDirectory() {
        let procs = [
            tui(1, tty: "ttys001", start: -10, cwd: "/work/app"),
            tui(2, tty: "ttys005", start: -500, cwd: "/elsewhere", argv: ["codex", "resume", threadB]),
        ]
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: procs)?.pid == 2)
        #expect(liveTerminal(threadID: threadB.uppercased(), cwd: "/work/app", from: procs)?.pid == 2)
    }

    @Test func forkNamingTheThreadMatchesToo() {
        let procs = [tui(7, start: 0, argv: ["codex", "fork", threadB])]
        #expect(liveTerminal(threadID: threadB, cwd: "/nowhere", from: procs)?.pid == 7)
    }

    @Test func twoTUIsInOneDirectoryAreToldApartByStartTime() {
        let older = tui(10, tty: "ttys002", start: -3600)
        let newer = tui(11, tty: "ttys003", start: -2)  // the TUI started 2 s before its thread
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [older, newer])?.pid == 11)
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [newer, older])?.pid == 11)
        // A thread made 5 s after the older TUI started, long before the newer one, is the older one's.
        let id = uuid7(at: created.addingTimeInterval(-1800))
        #expect(CodexTerminals.creationTime(ofThread: id) == created.addingTimeInterval(-1800))
        let early = tui(10, tty: "ttys002", start: -1805)
        #expect(liveTerminal(threadID: id, cwd: "/work/app", from: [early, newer])?.pid == 10)
    }

    @Test func aTUIMustHaveStartedWithinTenSecondsBeforeTheThread() {
        // Two TUIs keep the lone-TUI fallback out of it, so only the window decides.
        func pid(_ before: TimeInterval) -> Int32? {
            let procs = [tui(1, tty: "ttys001", start: -before), tui(2, tty: "ttys002", start: -7200)]
            return liveTerminal(threadID: threadB, cwd: "/work/app", from: procs)?.pid
        }
        #expect(pid(0) == 1)
        #expect(pid(9.9) == 1)
        #expect(pid(10) == 1)
        #expect(pid(10.1) == nil, "older than the window is not this thread's TUI, however old")
        #expect(pid(3600) == nil)
    }

    @Test func aTUIThatStartedJustAfterTheThreadStillQualifies() {
        let procs = [tui(10, start: -3600), tui(11, start: 3)]
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: procs)?.pid == 11)
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [tui(10, start: -3600), tui(11, start: 30)]) == nil)
    }

    @Test func aTUINamingAnotherThreadIsExcluded() {
        let other = tui(20, start: -1, argv: ["codex", "resume", threadA])
        let plain = tui(21, tty: "ttys004", start: -100)
        // The plain TUI beside it is not B's: B's own TUI may be the one that names A (moved on by /new).
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [other, plain]) == nil)
        #expect(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: codexProcessFixture([other, plain])) == .ambiguous(2))
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [other]) == nil)
        // Unless that TUI is known to hold the other thread: it is A's, not B's moved-on TUI.
        let held = CodexTerminals.JumpHints(occupied: [other.identity])
        #expect(CodexTerminals.jumpMatch(for: jumpFixtureSession(), hints: held,
                                         sources: codexProcessFixture([other, plain])).foundPID == 21)
        // Occupied but a TUI that does not name another thread is no help: it may be B's own.
        let both = CodexTerminals.JumpHints(occupied: [plain.identity])
        #expect(CodexTerminals.jumpMatch(for: jumpFixtureSession(), hints: both,
                                         sources: codexProcessFixture([other, plain])) == .ambiguous(2))
        // A TUI named for another thread in another directory is no such doubt.
        let elsewhere = tui(22, tty: "ttys005", start: -1, cwd: "/elsewhere", argv: ["codex", "resume", threadA])
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [elsewhere, plain])?.pid == 21)
    }

    @Test func theDaemonAndOtherNonTUIsAreExcluded() {
        let daemon = tui(30, tty: "", start: -1, argv: ["codex", "app-server", "--listen", "unix://"])
        let daemonWithTTY = tui(31, start: -1, argv: ["codex", "app-server", "daemon", "pid-update-loop"])
        let host = tui(32, start: -1, argv: ["codex-code-mode-host"], comm: "codex-code-mode-host")
        let node = tui(33, start: -1, comm: "node")
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [daemon, daemonWithTTY, host, node]) == nil)
        let real = tui(34, tty: "ttys009", start: -1)
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [daemon, daemonWithTTY, real])?.pid == 34)
        #expect(liveTerminal(threadID: threadB, cwd: "/elsewhere", from: [daemon, daemonWithTTY]) == nil)
    }

    @Test func noMatchGivesNil() {
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: []) == nil)
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [tui(1, start: 0, cwd: "/other")]) == nil)
    }

    @Test func aLoneTUIInTheDirectoryIsUsedEvenIfItStartedLater() {
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [tui(1, start: 600)])?.pid == 1)
        // A thread id without a time (not a UUIDv7) falls back the same way.
        #expect(liveTerminal(threadID: "019a-b", cwd: "/work/app", from: [tui(1, start: 0)])?.pid == 1)
    }

    @Test func theHeuristicNeedsALiveCLISession() {
        // Neither the lone TUI nor one inside the window is guessed for any other kind of lookup.
        for originator in [nil, "codex_vscode"] {
            let session = jumpFixtureSession(originator: originator)
            #expect(CodexTerminals.jumpMatch(for: session, sources: codexProcessFixture([tui(1, start: 600)])) == .unjudged)
            #expect(CodexTerminals.jumpMatch(for: session, sources: codexProcessFixture([tui(1, start: -2)])) == .unjudged)
        }
        #expect(CodexTerminals.proofMatch(threadID: threadB, sources: codexProcessFixture([tui(1, start: -2)])) == .missing)
    }

    @Test func aClosedThreadNeverFocusesAnotherThreadsTUI() {
        // A Recent thread that is closed, and a live TUI in the same directory
        // that started before the thread (it is on a different thread). Resume, do not focus.
        let other = tui(40, start: -3600)
        #expect(proofTerminal(threadID: threadB, from: [other]) == nil)
        let onAnother = tui(41, tty: "ttys004", start: -3600, argv: ["codex", "resume", threadA])
        #expect(proofTerminal(threadID: threadB, from: [other, onAnother]) == nil)
    }

    @Test func proofOnlyStillFollowsTheArgv() {
        let procs = [tui(1, start: -10), tui(2, tty: "ttys005", start: -500, cwd: "/elsewhere", argv: ["codex", "resume", threadB])]
        #expect(proofTerminal(threadID: threadB, from: procs)?.pid == 2)
    }

    @Test func aTUIHoldingTheThreadsRolloutOpenIsProof() {
        var holder = tui(50, tty: "ttys006", start: -7200, cwd: "/elsewhere")
        holder.openFiles = ["/dev/ttys006", rollout(threadB)]
        let bystander = tui(51, tty: "ttys007", start: -1)
        let sources = codexProcessFixture([bystander, holder])
        for originator in [nil, "codex-tui"] {
            let match = CodexTerminals.jumpMatch(for: jumpFixtureSession(originator: originator), sources: sources)
            #expect(terminalFrom(match)?.pid == 50)
        }
        #expect(proofTerminal(threadID: threadB.uppercased(), from: [holder])?.pid == 50)
    }

    @Test func aRolloutOfAnotherThreadOrAnotherFileIsNoProof() {
        var onA = tui(52, start: -1)
        onA.openFiles = [rollout(threadA)]
        var lookalike = tui(53, tty: "ttys008", start: -1)
        lookalike.openFiles = ["/tmp/notes-\(threadB).jsonl", "/tmp/rollout-\(threadB).txt", "/work/app/\(threadB)"]
        #expect(proofTerminal(threadID: threadB, from: [onA, lookalike]) == nil)
        #expect(!CodexTerminals.holdsRollout(onA, thread: threadB))
        #expect(CodexTerminals.holdsRollout(onA, thread: threadA))
    }

    @Test func twoLaterTUIsInTheDirectoryAreAmbiguous() {
        let procs = [tui(1, start: 600), tui(2, tty: "ttys004", start: 900)]
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: procs) == nil)
        #expect(liveTerminal(threadID: "019a-b", cwd: "/work/app", from: procs) == nil)
    }

    // MARK: A TUI that has moved on

    @Test func aTUIPinnedToANewerThreadNoLongerClaimsTheOldOne() {
        // `codex resume A`, then /new made B in the same TUI: A's argv still names A.
        let x = tui(1, start: -3600, argv: ["codex", "resume", threadA])
        let sources = codexProcessFixture([x])
        let sessionA = jumpFixtureSession(threadID: threadA)
        #expect(terminalFrom(CodexTerminals.jumpMatch(for: sessionA, sources: sources))?.pid == 1)
        let hints = CodexTerminals.JumpHints(movedOn: [x.identity])
        #expect(CodexTerminals.jumpMatch(for: sessionA, hints: hints, sources: sources) == .ambiguous(1))
        #expect(CodexTerminals.proofMatch(threadID: threadA, hints: hints, sources: sources) == .ambiguous(1))
        // Another TUI pinned to a newer thread changes nothing here.
        let unrelated = CodexTerminals.JumpHints(movedOn: [CodexTerminals.Identity(pid: 99, started: created)])
        #expect(terminalFrom(CodexTerminals.jumpMatch(for: sessionA, hints: unrelated, sources: sources))?.pid == 1)
        #expect(terminalFrom(CodexTerminals.proofMatch(threadID: threadA, hints: unrelated, sources: sources))?.pid == 1)
    }

    // MARK: The lone-TUI guess

    @Test func theLoneTUIIsOnlyTakenWhenItIsTheOneTheThreadWasSeenWith() {
        let mine = tui(1, start: 600)
        let stranger = tui(2, tty: "ttys004", start: 900)
        let session = jumpFixtureSession()
        func match(_ hints: CodexTerminals.JumpHints, _ procs: [CodexTerminals.Proc]) -> CodexTerminals.JumpMatch {
            CodexTerminals.jumpMatch(for: session, hints: hints, sources: codexProcessFixture(procs))
        }
        let seenMine = CodexTerminals.JumpHints(restrictLone: true, loneTUI: mine.identity)
        #expect(terminalFrom(match(seenMine, [mine]))?.pid == 1)
        // Its own TUI closed and a stranger is now alone in the folder: no tab, not the stranger's.
        #expect(match(seenMine, [stranger]) == .ambiguous(1))
        // A thread no sweep has recorded a TUI for takes none by this guess.
        #expect(match(CodexTerminals.JumpHints(restrictLone: true), [mine]) == .ambiguous(1))
        // No store hints at all: the guess is as it was.
        #expect(terminalFrom(match(CodexTerminals.JumpHints(), [stranger]))?.pid == 2)
    }

    @Test func aSweepNamesTheLoneTUIOfAnUnpinnedThreadOnly() {
        let lone = tui(1, start: 600)
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        func sweep(_ probe: CodexTerminals.Probe, _ procs: [CodexTerminals.Proc]) -> CodexTerminals.Sweep {
            CodexTerminals.sweep([probe], processes: procs)
        }
        #expect(sweep(probe, [lone]).loneTUI == [threadB: lone.identity])
        #expect(sweep(probe, [lone, tui(2, tty: "ttys004", start: 900)]).loneTUI.isEmpty, "two TUIs: no lone one")
        #expect(sweep(probe, [tui(3, start: 0, argv: ["codex", "resume", threadA])]).loneTUI.isEmpty, "it names another thread")
        #expect(sweep(probe, [tui(4, start: 0, cwd: "")]).loneTUI.isEmpty, "directory unreadable")
        #expect(sweep(CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: lone.identity), [lone]).loneTUI.isEmpty)
        #expect(sweep(CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .vscode), [lone]).loneTUI.isEmpty)
    }
}


@Suite struct CodexTerminalsLocateTests {
    private func sources(procs: [CodexTerminals.Proc], parents: [Int32: Int32] = [:], apps: [Int32: String] = [:],
                         env: [Int32: [String: String]] = [:]) -> CodexTerminals.Sources {
        CodexTerminals.Sources(processes: { procs }, parents: { parents },
                               appBundle: { apps[$0] }, environment: { env[$0] })
    }

    @Test func theBundleComesFromTheTUIsAncestry() {
        // codex(60) -> zsh(59) -> login(58) -> iTerm2(57); the TUI's env disagrees on purpose.
        let s = sources(procs: [tui(60, tty: "ttys003", start: -2)],
                        parents: [60: 59, 59: 58, 58: 57, 57: 1],
                        apps: [57: "com.googlecode.iterm2"],
                        env: [60: ["__CFBundleIdentifier": "com.apple.Terminal", "HOME": "/Users/me", "TMUX_PANE": "%3"]])
        let found = terminalFrom(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: s))
        #expect(found?.pid == 60)
        #expect(found?.tty == "ttys003")
        #expect(found?.bundle == "com.googlecode.iterm2")
        #expect(found?.env == ["__CFBundleIdentifier": "com.apple.Terminal", "TMUX_PANE": "%3"])  // allow-listed keys only
    }

    @Test func theBundleFallsBackToTheTUIsOwnEnvironmentNeverAnythingElse() {
        // Under tmux the ancestry ends at the tmux server (no app); the TUI's env still names the terminal.
        let s = sources(procs: [tui(60, start: -2)], parents: [60: 59, 59: 1],
                        env: [60: ["__CFBundleIdentifier": "com.mitchellh.ghostty"]])
        #expect(terminalFrom(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: s))?.bundle == "com.mitchellh.ghostty")
        let bare = sources(procs: [tui(60, start: -2)], parents: [60: 1])
        let found = terminalFrom(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: bare))
        #expect(found?.bundle == nil)
        #expect(found?.env == [:])
    }

    @Test func aProofOnlyLookupFindsTheHolderAndNothingElse() {
        var holder = tui(60, tty: "ttys003", start: -7200)
        holder.openFiles = [rollout(threadB)]
        let older = tui(61, tty: "ttys004", start: -3600)
        #expect(terminalFrom(CodexTerminals.proofMatch(threadID: threadB, sources: sources(procs: [older, holder])))?.pid == 60)
        #expect(CodexTerminals.proofMatch(threadID: threadB, sources: sources(procs: [older])) == .missing)
    }

    @Test func noTUIMeansNoTerminal() {
        let s = sources(procs: [tui(70, tty: "", start: 0, argv: ["codex", "app-server"])])
        #expect(terminalFrom(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: s)) == nil)
    }
}

@Suite struct ProcessTreeHelperTests {
    @Test func ancestorsRunNearestFirstAndStopBeforeLaunchd() {
        #expect(ProcessTree.ancestors(of: 5, parents: [5: 4, 4: 3, 3: 1, 1: 0]) == [4, 3])
        #expect(ProcessTree.ancestors(of: 5, parents: [:]).isEmpty)
        #expect(ProcessTree.ancestors(of: 5, parents: [5: 4, 4: 5]) == [4])  // a cycle ends
    }

    @Test func environmentFollowsTheArguments() {
        func buffer(_ argc: Int32, _ exec: String, _ args: [String], _ env: [String]) -> [UInt8] {
            var raw = withUnsafeBytes(of: argc) { Array($0) }
            raw += Array(exec.utf8) + [0, 0]
            for a in args + env { raw += Array(a.utf8) + [0] }
            return raw
        }
        let raw = buffer(2, "/bin/codex", ["codex", "resume"], ["A=1", "B=x=y", "NOEQUALS", "__CFBundleIdentifier=com.apple.Terminal"])
        #expect(ProcessTree.parseEnvironment(raw, keys: ["A", "B", "__CFBundleIdentifier", "NOEQUALS"])
            == ["A": "1", "B": "x=y", "__CFBundleIdentifier": "com.apple.Terminal"])
        #expect(ProcessTree.parseArguments(raw) == ["codex", "resume"])
        #expect(ProcessTree.parseEnvironment([1, 0], keys: ["A"]) == nil)
        #expect(ProcessTree.parseEnvironment(buffer(0, "x", [], ["A=1"]), keys: ["A"]) == nil)
    }

    @Test func onlyTheAllowListedKeysAreEverReturned() {
        func buffer(_ env: [String]) -> [UInt8] {
            var raw = withUnsafeBytes(of: Int32(1)) { Array($0) }
            raw += Array("/bin/codex".utf8) + [0, 0]
            for a in ["codex"] + env { raw += Array(a.utf8) + [0] }
            return raw
        }
        let secret = "sk-planted-not-a-real-key"
        let raw = buffer(["OPENAI_API_KEY=\(secret)", "TMUX_PANE=%3", "GITHUB_TOKEN=\(secret)", "TERM_PROGRAM=ghostty",
                          "NOT_TMUX_PANE=x", "TMUX_PANE_EXTRA=y"])
        let env = ProcessTree.parseEnvironment(raw, keys: ["TMUX_PANE", "TERM_PROGRAM"])
        #expect(env == ["TMUX_PANE": "%3", "TERM_PROGRAM": "ghostty"])
        let dump = String(describing: env as Any)
        #expect(!dump.contains(secret) && !dump.contains("OPENAI_API_KEY") && !dump.contains("GITHUB_TOKEN"))
        #expect(ProcessTree.parseEnvironment(raw, keys: [])?.isEmpty == true)
        #expect(ProcessTree.parseEnvironment(raw, keys: ["OPENAI_API_KEY"]) == ["OPENAI_API_KEY": secret], "only a key asked for by name is returned")
    }

    @Test func theLiveEnvironmentReadReturnsOnlyTheKeysAskedFor() {
        let env = ProcessTree.environment(of: getpid(), keys: ["PATH"])
        #expect(env?["PATH"] != nil)
        #expect(env?.keys.contains { $0 != "PATH" } == false)
        #expect(ProcessTree.environment(of: getpid(), keys: [])?.isEmpty == true)
    }

    @Test func openFilePathsListsAFileThisProcessHolds() throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-fd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rollout-x-\(threadB).jsonl")
        try Data().write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        let held = ProcessTree.openFilePaths(of: getpid()).map { ($0 as NSString).resolvingSymlinksInPath }
        #expect(held.contains((file.path as NSString).resolvingSymlinksInPath))
        try handle.close()
        #expect(!ProcessTree.openFilePaths(of: getpid()).contains { $0.hasSuffix("-\(threadB).jsonl") })
        #expect(ProcessTree.openFilePaths(of: 0x7fff_fff0).isEmpty)
    }

    @Test func theLiveReadsWorkOnThisProcess() {
        let me = getpid()
        #expect(ProcessTree.currentDirectory(of: me) != nil)
        #expect(!ProcessTree.ancestors(of: me, parents: ProcessTree.parentTable()).isEmpty)
    }
}

/// Jumper with a TUI lookup: the lookup's answer is held until the test fires it.
@Suite struct CodexTUIJumpTests {
    private final class Lookup {
        var calls: [(id: String, cwd: String)] = []
        var completions: [(CodexTerminals.JumpMatch) -> Void] = []
    }

    private func io(_ rec: JumpRecorder, _ lookup: Lookup) -> JumpIO {
        var io = rec.io
        io.findLiveCodex = { session, done in
            lookup.calls.append((session.id, session.cwd))
            lookup.completions.append(done)
        }
        io.findCodexByProof = { id, done in
            lookup.calls.append((id, ""))
            lookup.completions.append(done)
        }
        return io
    }

    private func liveCodex(origin: String? = nil, cwd: String = "/work/app") -> AgentSession {
        var s = AgentSession(id: threadB, at: t0)
        s.agent = "codex"
        s.cwd = cwd
        s.originator = origin
        // What a Codex hook envelope really carries: the daemon's pid and environment, no tty.
        s.pid = 12726
        s.tty = ""
        s.env = ["TERM_PROGRAM": "Apple_Terminal", "__CFBundleIdentifier": "com.apple.Terminal"]
        return s
    }

    private func past(_ origin: CodexOrigin) -> HistoryEntry {
        HistoryEntry(id: threadB, agent: "codex", cwd: "/work/app", title: "t", lastActive: t0, origin: origin)
    }

    private let iterm = CodexTerminals.Terminal(pid: 60, tty: "ttys003", bundle: "com.googlecode.iterm2")

    @Test func aLiveSessionFocusesTheTUIsTabAndTheBundleComesFromTheTUINotTheEnvelope() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(), io: io(rec, lookup))
        #expect(lookup.calls.map(\.id) == [threadB])
        #expect(lookup.calls.map(\.cwd) == ["/work/app"])
        #expect(rec.untouched)  // nothing happens until the lookup answers: the caller is not blocked
        lookup.completions[0](.found(iterm, evidence: .exact))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains(#"tell application "iTerm2""#))
        #expect(rec.runs[0].args[1].contains("/dev/ttys003"))
        #expect(!rec.runs[0].args[1].contains(#"tell application "Terminal""#))
        #expect(rec.apps.isEmpty && rec.urls.isEmpty)
        rec.finishRun(0, output: "false\n")  // tab not found: bring the TUI's app forward, not the envelope's
        #expect(rec.apps.map(\.bundle) == ["com.googlecode.iterm2"])
    }

    @Test func aLiveSessionInTerminalGetsTheTerminalTabScript() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(), io: io(rec, lookup))
        lookup.completions[0](.found(.init(pid: 59, tty: "ttys005", bundle: "com.apple.Terminal"), evidence: .exact))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains(#"tty of selected tab of targetWindow is "/dev/ttys005""#))
    }

    @Test func theTUIsTmuxPaneIsUsedForAJump() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(), io: io(rec, lookup))
        lookup.completions[0](.found(.init(pid: 59, tty: "ttys005", bundle: "com.apple.Terminal",
                                               env: ["TMUX": "/tmp/tmux-501/default,1,0", "TMUX_PANE": "%4"]), evidence: .exact))
        #expect(rec.runs.first?.args == ["-S", "/tmp/tmux-501/default", "switch-client", "-t", "%4"])
    }

    @Test func noTUIForACLISessionOffersToResumeAndActivatesNothing() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: io(rec, lookup)) { outcomes.append($0) }
        lookup.completions[0](.missing)
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched, "no app is brought forward onto some other thread's tab")
        #expect(rec.traces.contains { $0.contains("session=\(threadB)") && $0.contains("route=codex-tui-missing") })
        #expect(!rec.traces.contains { $0.contains("route=fallback-app") })
    }

    @Test(arguments: ["codex_exec", "codex-exec"])
    func aCodexExecJumpIgnoresAnUnrelatedTUICreatedAtTheSameTime(originator: String) {
        let rec = JumpRecorder()
        let unrelated = tui(70, tty: "ttys009", start: -1)
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: originator), io: realIO(rec, [unrelated])) { outcomes.append($0) }
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(rec.runs.isEmpty)
        #expect(outcomes == [nil])
        #expect(rec.traces.contains { $0.contains("route=fallback-app") })
        #expect(!rec.traces.contains { $0.contains("codex-tui-missing") })
    }

    @Test(arguments: ["codex_exec", "codex-exec"])
    func aCodexExecJumpStillFollowsExactOwnership(originator: String) throws {
        let rec = JumpRecorder()
        let unrelated = tui(70, tty: "ttys009", start: -1)
        let owner = tui(71, tty: "ttys010", start: -60, cwd: "/elsewhere", argv: ["codex", "resume", threadB])
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: originator), io: realIO(rec, [unrelated, owner])) { outcomes.append($0) }
        try #require(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys010"))
        #expect(rec.apps.isEmpty)
        rec.finishRun(0, output: "true")
        #expect(outcomes == [nil])
    }

    @Test func noTUIForASessionOfUnknownOriginAndNoTerminalHasNowhereToGo() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(), io: io(rec, lookup)) { outcomes.append($0) }
        lookup.completions[0](.unjudged)
        #expect(rec.untouched)
        #expect(outcomes == [.codexNoTerminal])
    }

    /// The real matching over a fixed process table, as the app runs it.
    private func realIO(_ rec: JumpRecorder, _ procs: [CodexTerminals.Proc]?) -> JumpIO {
        var io = rec.io
        let sources = codexProcessFixture(procs)
        io.findLiveCodex = { session, done in done(CodexTerminals.jumpMatch(for: session, sources: sources)) }
        io.findCodexByProof = { id, done in done(CodexTerminals.proofMatch(threadID: id, sources: sources)) }
        return io
    }

    @Test func aPlainTUIStartedAnHourEarlierIsFocusedWhenItIsTheOnlyOneInTheDirectory() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, [tui(70, tty: "ttys009", start: -3600)])) {
            outcomes.append($0)
        }
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys009"))
        #expect(rec.traces.contains { $0.contains("route=codex-tui") && $0.contains("match=only-tui-in-directory") })
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func severalTUIsInTheDirectoryGiveTheTabNotFoundNoticeAndNoActivation() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let procs = [tui(70, tty: "ttys009", start: -3600), tui(71, tty: "ttys010", start: -1800)]
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, procs)) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
        #expect(rec.traces.contains { $0.contains("route=codex-tui-ambiguous") && $0.contains("candidates=2") })
    }

    @Test func aTUIThatNamesAnotherThreadMayHaveMovedOnSoTheTerminalIsNotClosed() {
        // Started as `codex resume A`, then moved to this thread with /new or the picker.
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let stranger = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadA])
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, [stranger])) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func noCodexTUIAtAllInTheDirectoryMeansTheTerminalIsClosed() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let elsewhere = tui(70, tty: "ttys009", start: -3600, cwd: "/elsewhere", argv: ["codex", "resume", threadA])
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, [elsewhere])) { outcomes.append($0) }
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched)
    }

    @Test func anUnreadableProcessTableNeverSaysTheTerminalIsClosed() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, nil)) { outcomes.append($0) }
        #expect(!outcomes.contains(.codexTerminalClosed) && !outcomes.contains(.codexTabNotFound))
        #expect(rec.traces.contains { $0.contains("no TUI found, using the session's own terminal") })
    }

    @Test func aUniqueWindowMatchWinsOverOtherTUIsInTheDirectory() {
        let rec = JumpRecorder()
        let procs = [tui(70, tty: "ttys009", start: -3600), tui(71, tty: "ttys010", start: -2)]
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, procs))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys010"))
    }

    @Test func anUnknownOriginatorNeverShowsTheClosedNotice() {
        let rec = JumpRecorder()
        var s = liveCodex()
        s.tty = "ttys003"  // a terminal makes it look like the CLI, but its originator was never read
        #expect(s.originator == nil && s.origin == .cli)
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: realIO(rec, [])) { outcomes.append($0) }
        #expect(!outcomes.contains(.codexTerminalClosed) && !outcomes.contains(.codexTabNotFound))
        #expect(rec.traces.contains { $0.contains("no TUI found, using the session's own terminal") })
        #expect(rec.runs.count == 1, "the session's own terminal is tried")
    }

    @Test func resumeClosedFocusesATUIThatHasAppearedInsteadOfStartingASecond() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [tui(70, tty: "ttys009", start: -3600)]))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys009"))
        #expect(!rec.runs[0].args[1].contains("resume"))
    }

    @Test func resumeClosedReportsTerminalFailureWhenNoTUIIsFound() throws {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [])) { issues.append($0) }
        try #require(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
        #expect(issues.isEmpty)
        rec.finishRun(0, code: 1)
        #expect(issues == [.terminalLaunchFailed])
    }

    @Test func resumeClosedDoesNotResumeWhileATUIOnAnotherThreadMayHaveMovedOn() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        let stranger = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadA])
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [stranger])) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func resumeClosedDoesNotResumeWhenTheProcessTableIsUnreadable() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, nil)) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func resumeClosedWithABadIDStillAnswers() {
        let rec = JumpRecorder()
        var s = AgentSession(id: "bad;id", at: t0)
        s.agent = "codex"
        s.originator = "codex-tui"
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(s, io: realIO(rec, [])) { issues.append($0) }
        #expect(issues == [.invalidSessionID])
        #expect(rec.untouched)
    }

    @Test func resumeClosedReportsAFocusThatFails() {
        let rec = JumpRecorder()
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [tui(70, tty: "ttys009", start: -3600)])) {
            issues.append($0)
        }
        #expect(issues.isEmpty, "nothing is reported until the tab script ends")
        rec.finishRun(0, code: 1, output: "Not authorized to send Apple events to Terminal. (-1743)")
        #expect(issues == [.automationDenied])
    }

    @Test func resumeClosedReportsNothingWhenTheFocusWorks() {
        let rec = JumpRecorder()
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [tui(70, tty: "ttys009", start: -3600)])) {
            issues.append($0)
        }
        rec.finishRun(0, output: "true\n")
        #expect(issues == [nil])
    }

    @Test func resumeClosedWithSeveralCandidatesDoesNotResumeAndReportsTabNotFound() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        let procs = [tui(80, tty: "ttys010", start: -3600), tui(81, tty: "ttys011", start: -1800)]
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, procs)) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched, "no second TUI is started and nothing is focused")
    }

    @Test func anExactArgvMatchStillFocusesItsTab() {
        let rec = JumpRecorder()
        var io = rec.io
        let mine = tui(71, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadB])
        io.findLiveCodex = { session, done in
            let sources = CodexTerminals.Sources(processes: { [mine] }, parents: { [71: 5] }, appBundle: { $0 == 5 ? "com.apple.Terminal" : nil },
                                                 environment: { _ in nil })
            done(CodexTerminals.jumpMatch(for: session, sources: sources))
        }
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: io) { outcomes.append($0) }
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys009"))
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func theLookupIsToldTheSessionsOriginAndAPastThreadNeedsProof() {
        let rec = JumpRecorder()
        var liveOrigins: [CodexOrigin] = []
        var proofIDs: [String] = []
        var io = rec.io
        io.findLiveCodex = { session, _ in liveOrigins.append(session.origin) }
        io.findCodexByProof = { id, _ in proofIDs.append(id) }
        var cli = liveCodex(origin: "codex-tui")
        cli.tty = "ttys003"
        Jumper.jump(to: cli, io: io)
        Jumper.jump(to: liveCodex(), io: io)  // no originator and no tty: not known to be the CLI
        Jumper.resume(past(.cli), io: io)
        Jumper.resume(past(.unknown), io: io)
        // A jump looks a live session up with its origin; a past thread only ever by exact proof.
        #expect(liveOrigins == [.cli, .unknown])
        #expect(proofIDs == [threadB, threadB])
    }

    @Test func aClosedHistoryThreadResumesEvenWithAnUnrelatedTUIInItsDirectory() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        // The real matching, fed a live TUI that started long before the thread (so is on another thread).
        let stranger = tui(70, tty: "ttys009", start: -3600)
        Jumper.resume(past(.cli), io: realIO(rec, [stranger]))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
        #expect(!rec.runs[0].args[1].contains("/dev/ttys009"))
    }

    private func hinted(_ rec: JumpRecorder, _ procs: [CodexTerminals.Proc]) -> JumpIO {
        var io = rec.io
        let sources = codexProcessFixture(procs)
        io.findLiveCodexHinted = { session, hints, done in
            done(CodexTerminals.jumpMatch(for: session, hints: hints, sources: sources))
        }
        io.findCodexByProofHinted = { id, hints, done in
            done(CodexTerminals.proofMatch(threadID: id, hints: hints, sources: sources))
        }
        return io
    }

    @Test func aClaimTheTUIHasMovedOnFromGivesTheNoticeAndFocusesNothing() throws {
        let x = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadB])
        let moved = CodexTerminals.JumpHints(movedOn: [x.identity])
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), hints: moved, io: hinted(rec, [x])) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
        // The same TUI with no word that it moved on is B's tab.
        let plain = JumpRecorder()
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: hinted(plain, [x]))
        try #require(plain.runs.count == 1)
        #expect(plain.runs[0].args[1].contains("/dev/ttys009"))
    }

    @Test func aMovedOnTUIIsNeverResumedOrFocusedFromHistoryEither() {
        let x = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadB])
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resume(past(.cli), hints: .init(movedOn: [x.identity]), io: hinted(rec, [x])) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched, "neither the stale tab nor a second TUI on the thread")
    }

    @Test func hintsReachTheLiveLookupOnResumeClosedToo() {
        let x = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadB])
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), hints: .init(movedOn: [x.identity]), io: hinted(rec, [x])) { issues.append($0) }
        #expect(issues == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func aVSCodeSessionNeverLooksForATUI() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(origin: "codex_vscode"), io: io(rec, lookup))
        #expect(lookup.calls.isEmpty)
        #expect(rec.urls.count == 1)
    }

    @Test func aClaudeSessionNeverLooksForATUI() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var s = liveCodex()
        s.agent = "claude"
        s.tty = "ttys003"
        Jumper.jump(to: s, io: io(rec, lookup))
        #expect(lookup.calls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys003"))
    }

    @Test(arguments: [CodexOrigin.cli, .unknown])
    func aHistoryThreadWithARunningTUIReportsTheFocusResult(_ origin: CodexOrigin) throws {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        let lookup = Lookup()
        var issues: [JumpIssue?] = []
        Jumper.resume(past(origin), io: io(rec, lookup)) { issues.append($0) }
        #expect(lookup.calls.map(\.id) == [threadB])
        #expect(rec.untouched)
        lookup.completions[0](.found(iterm, evidence: .exact))
        try #require(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys003"))
        #expect(!rec.runs.contains { $0.args.joined().contains("resume") })
        #expect(rec.urls.isEmpty)
        #expect(issues.isEmpty)
        rec.finishRun(0, output: origin == .cli ? "true" : "false")
        #expect(issues == [origin == .cli ? nil : .tabUnavailable])
    }

    @Test(arguments: [CodexOrigin.cli, .unknown])
    func aHistoryThreadWithNoTUIResumesAsBefore(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        let lookup = Lookup()
        Jumper.resume(past(origin), io: io(rec, lookup))
        lookup.completions[0](.missing)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
    }

    @Test func aVSCodeHistoryThreadLooksForATUIThenResumesInTerminal() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        let lookup = Lookup()
        Jumper.resume(past(.vscode), io: io(rec, lookup))
        #expect(lookup.calls.map(\.id) == [threadB])
        lookup.completions[0](.missing)
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
    }

    @Test func aBadIDNeverLooksForATUI() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        let bad = HistoryEntry(id: "ab;rm", agent: "codex", cwd: "/w", title: "t", lastActive: t0, origin: .cli)
        Jumper.resume(bad, io: io(rec, lookup))
        #expect(lookup.calls.isEmpty)
    }
}

@Suite struct CodexTerminalsSweepTests {
    private func sources(_ procs: [CodexTerminals.Proc]?, reads: Box? = nil) -> CodexTerminals.Sources {
        CodexTerminals.Sources(processes: { reads?.n += 1; return procs }, parents: { [:] }, appBundle: { _ in nil }, environment: { _ in nil })
    }

    final class Box { var n = 0 }

    @Test func reportsWhichThreadsHaveATUIFromOneRead() {
        let reads = Box()
        let probes = [
            CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli),
            CodexTerminals.Probe(id: threadA, cwd: "/elsewhere", origin: .unknown),
            CodexTerminals.Probe(id: "019a-b", cwd: "/nowhere", origin: .cli),
        ]
        let first = tui(1, start: -2)
        let second = tui(2, tty: "ttys004", start: 0, cwd: "/else", argv: ["codex", "resume", threadA])
        let found = CodexTerminals.sweep(probes, sources: sources([first, second], reads: reads))?.verdicts
        #expect(found == [threadB: .matched(first.identity, exact: false), threadA: .matched(second.identity, exact: true), "019a-b": .unmatched])
        #expect(reads.n == 1)
    }

    @Test func noTUIAtAllMeansNothingMatches() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([]))?.verdicts == [threadB: .unmatched])
        // A daemon or a process without a terminal is not a TUI.
        let daemon = tui(9, tty: "", start: -2, argv: ["codex", "app-server"])
        #expect(CodexTerminals.sweep([probe], sources: sources([daemon]))?.verdicts == [threadB: .unmatched])
    }

    @Test func anUnreadableTableIsNotTheSameAsNoTUI() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources(nil))?.verdicts == nil)
        #expect(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: sources(nil)) == .unjudged)
    }

    @Test func anUnpinnedSweepUsesTheJumpsRules() {
        // Same window as a jump: 10 s before the thread's creation counts, 12 s does not, and
        // only a CLI session may be found by it.
        let cli = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        let vscode = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .vscode)
        let near = tui(1, start: -9)
        #expect(CodexTerminals.sweep([cli], sources: sources([near]))?.verdicts == [threadB: .matched(near.identity, exact: false)])
        #expect(CodexTerminals.sweep([cli], sources: sources([tui(1, start: -12), tui(2, tty: "ttys004", start: -3600)]))?.verdicts == [threadB: .unmatched])
        #expect(CodexTerminals.sweep([vscode], sources: sources([tui(1, start: -2)]))?.verdicts == [threadB: .unmatched])
        // An open rollout is proof whatever the origin or directory.
        var holder = tui(3, tty: "ttys006", start: -7200, cwd: "/elsewhere")
        holder.openFiles = [rollout(threadB)]
        #expect(CodexTerminals.sweep([vscode], sources: sources([holder]))?.verdicts == [threadB: .matched(holder.identity, exact: true)])
    }

    @Test func noProbesNeedNoMatching() {
        #expect(CodexTerminals.sweep([], sources: sources([]))?.verdicts == [:])
    }

    // MARK: Pinned

    @Test func aPinnedThreadIsAliveWhileThatExactProcessIsListed() {
        let pinned = tui(1, start: -2)
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: pinned.identity)
        // Other TUIs in the directory change nothing, and the heuristic is not re-run.
        let crowd = [pinned, tui(2, tty: "ttys004", start: 600), tui(3, tty: "ttys005", start: -1)]
        #expect(CodexTerminals.sweep([probe], sources: sources(crowd))?.verdicts == [threadB: .alive])
        // Not even a cwd that no longer matches.
        var moved = pinned
        moved.cwd = "/somewhere/else"
        #expect(CodexTerminals.sweep([probe], sources: sources([moved]))?.verdicts == [threadB: .alive])
    }

    @Test func aPinnedThreadIsGoneWhenItsProcessIsNotListedOrThePidWasReused() {
        let pinned = tui(1, start: -2)
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: pinned.identity)
        #expect(CodexTerminals.sweep([probe], sources: sources([]))?.verdicts == [threadB: .gone])
        var reused = pinned  // the same pid, started later: another process
        reused.started = pinned.started.addingTimeInterval(3600)
        #expect(CodexTerminals.sweep([probe], sources: sources([reused]))?.verdicts == [threadB: .gone])
        // A TUI the heuristic would pick does not rescue it.
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(2, tty: "ttys004", start: -1)]))?.verdicts == [threadB: .gone])
    }

    @Test func aPinnedThreadResumedInANewTUIIsFoundByExactProof() {
        let pinned = tui(1, start: -2)
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: pinned.identity)
        let resumed = tui(5, tty: "ttys007", start: 3600, argv: ["codex", "resume", threadB])
        #expect(CodexTerminals.sweep([probe], sources: sources([resumed]))?.verdicts == [threadB: .matched(resumed.identity, exact: true)])
    }

    @Test(arguments: [false, true])
    func conflictingExactClaimsKeepTheRowWithoutAssigningOrReplacingAPin(_ wasPinned: Bool) {
        let old = tui(1, start: -2).identity
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli,
                                         pinned: wasPinned ? old : nil, fresh: !wasPinned)
        let named = tui(2, start: -1, argv: ["codex", "resume", threadB])
        var holder = tui(3, start: -3600, cwd: "/other")
        holder.openFiles = [rollout(threadB)]
        let conflicted = CodexTerminals.sweep([probe], sources: sources([named, holder]))
        #expect(conflicted?.verdicts == [threadB: .seen])
        #expect(conflicted?.supersessionTUI == [:])
        #expect(conflicted?.creators == [:])
        #expect(conflicted?.soleTUI == [])

        // A repeated observation of one process is still one claimant when the conflict clears.
        let resolved = CodexTerminals.sweep([probe], sources: sources([holder, holder]))
        #expect(resolved?.verdicts == [threadB: .matched(holder.identity, exact: true)])
    }

    @Test func anUnreadableDirectoryCanPreventPinningTheOnlyKnownWindowMatch() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        let competing = [tui(1, start: -4), tui(2, start: -1, cwd: "")]
        let swept = CodexTerminals.sweep([probe], sources: sources(competing))
        #expect(swept?.verdicts == [threadB: .seen])
        #expect(swept?.supersessionTUI == [:])
    }

    @Test func aProcessWhoseArgvCannotBeReadStillExists() {
        let pinned = tui(1, start: -2)
        var unreadable = pinned
        unreadable.argv = []
        unreadable.describable = false
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: pinned.identity)
        #expect(CodexTerminals.sweep([probe], sources: sources([unreadable]))?.verdicts == [threadB: .alive])
        // But it is nobody's TUI: it cannot be matched.
        let fresh = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.sweep([fresh], sources: sources([unreadable]))?.verdicts == [threadB: .unmatched])
        #expect(!CodexTerminals.isTUI(unreadable))
    }

    // MARK: Liveness is stricter than a jump

    @Test func theLoneTUIGuessKeepsAThreadAliveButNeverPinsIt() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        // Older than the thread, whatever by how much: a /new inside it.
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(1, start: -3600)]))?.verdicts == [threadB: .seen])
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(1, start: -12)]))?.verdicts == [threadB: .seen])
        // Up to 10 s after the creation; later is an unrelated TUI.
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(2, start: 5.5)]))?.verdicts == [threadB: .seen])
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(2, start: 11)]))?.verdicts == [threadB: .unmatched])
        // Jumps keep the guess.
        #expect(liveTerminal(threadID: threadB, cwd: "/work/app", from: [tui(2, start: 11)])?.pid == 2)
    }

    @Test func theLoneTUIGuessNeedsExactlyOneTUIInTheDirectory() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        let two = [tui(1, start: -3600), tui(2, tty: "ttys004", start: -7200)]
        #expect(CodexTerminals.sweep([probe], sources: sources(two))?.verdicts == [threadB: .unmatched])
        let other = [tui(1, start: -3600), tui(2, tty: "ttys004", start: -7200, cwd: "/elsewhere")]
        #expect(CodexTerminals.sweep([probe], sources: sources(other))?.verdicts == [threadB: .seen])
        let namesAnother = tui(3, start: -3600, argv: ["codex", "resume", threadA])
        #expect(CodexTerminals.sweep([probe], sources: sources([namesAnother]))?.verdicts == [threadB: .unmatched])
    }

    @Test func theLoneTUIGuessNeedsACreationTimeForLiveness() {
        let probe = CodexTerminals.Probe(id: "019a-b", cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.sweep([probe], sources: sources([tui(1, start: 0)]))?.verdicts == ["019a-b": .unmatched])
        #expect(liveTerminal(threadID: "019a-b", cwd: "/work/app", from: [tui(1, start: 0)])?.pid == 1)
    }

    @Test func twoTUIsStartedTogetherCannotBeToldApartSoNeitherIsPinned() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        let pair = [tui(1, start: -4), tui(2, tty: "ttys004", start: -1)]  // 3 s apart, both in the window
        #expect(CodexTerminals.sweep([probe], sources: sources(pair))?.verdicts == [threadB: .unmatched])
        #expect(CodexTerminals.jumpMatch(for: jumpFixtureSession(), sources: sources(pair)) == .ambiguous(2))
        // One in the window and another long before it: the one in the window is it.
        let one = tui(3, tty: "ttys005", start: -2)
        let old = tui(4, tty: "ttys006", start: -3600)
        #expect(CodexTerminals.sweep([probe], sources: sources([old, one]))?.verdicts == [threadB: .matched(one.identity, exact: false)])
    }

    @Test func aTUIIsTheSoleOneOnlyWhenNoOtherTUIIsInTheDirectory() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        let mine = tui(1, start: -2, argv: ["codex", "resume", threadB])
        #expect(CodexTerminals.sweep([probe], sources: sources([mine]))?.soleTUI == [threadB])
        let busy = [mine, tui(2, tty: "ttys004", start: 100)]
        #expect(CodexTerminals.sweep([probe], sources: sources(busy))?.soleTUI == [])
        let elsewhere = [mine, tui(2, tty: "ttys004", start: 100, cwd: "/elsewhere")]
        #expect(CodexTerminals.sweep([probe], sources: sources(elsewhere))?.soleTUI == [threadB])
        // A pinned thread counts too.
        let pinned = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, pinned: mine.identity)
        #expect(CodexTerminals.sweep([pinned], sources: sources([mine]))?.soleTUI == [threadB])
        #expect(CodexTerminals.sweep([pinned], sources: sources(busy))?.soleTUI == [])
    }
}

/// Who created a fresh thread: a new thread takes the cwd of the TUI that made it (or its
/// `-C/--cd`), so the one TUI that could have made it is the evidence, whatever runs elsewhere.
@Suite struct CodexCreatorTests {
    private func sources(_ procs: [CodexTerminals.Proc]) -> CodexTerminals.Sources {
        CodexTerminals.Sources(processes: { procs }, parents: { [:] }, appBundle: { _ in nil }, environment: { _ in nil })
    }

    private func fresh(creator: CodexTerminals.Identity? = nil, isFresh: Bool = true) -> CodexTerminals.Probe {
        CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli, fresh: isFresh, creator: creator)
    }

    private let mine = tui(1, start: -3600)
    private var elsewhere: CodexTerminals.Proc { tui(2, tty: "ttys004", start: 100, cwd: "/work/other") }

    @Test func theOnlyTUIThatCouldHaveMadeAFreshThreadIsItsCreatorWhateverRunsElsewhere() {
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, elsewhere]))
        #expect(swept?.creators == [threadB: mine.identity])
        #expect(swept?.supersessionTUI == [threadB: mine.identity])
    }

    @Test func theEarliestTUIOutsideTheThreadsDirectoriesIsReported() {
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, elsewhere, tui(3, tty: "ttys005", start: 50, cwd: "/x")]))
        #expect(swept?.earliestOutside == [threadB: created.addingTimeInterval(50)])
        #expect(CodexTerminals.sweep([fresh()], sources: sources([mine]))?.earliestOutside == [:])
        let blind = tui(3, tty: "ttys005", start: 7, cwd: "")
        #expect(CodexTerminals.sweep([fresh()], sources: sources([mine, blind]))?.earliestOutside[threadB] == blind.started)
    }

    @Test func aThreadThatIsNotFreshHasNoCreator() {
        let swept = CodexTerminals.sweep([fresh(isFresh: false)], sources: sources([mine, elsewhere]))
        #expect(swept?.creators == [:])
        #expect(swept?.supersessionTUI[threadB] == nil, "a picker resume keeps the old cwd: ambiguous")
    }

    @Test func twoTUIsInTheDirectoryLeaveNoCreator() {
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, tui(3, tty: "ttys005", start: -2), elsewhere]))
        #expect(swept?.creators == [:])
        #expect(swept?.supersessionTUI[threadB] == nil)
    }

    @Test func aTUIWithAnUnreadableDirectoryCouldHaveMadeItToo() {
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, tui(3, tty: "ttys005", start: 0, cwd: "")]))
        #expect(swept?.creators == [:])
        #expect(swept?.supersessionTUI[threadB] == nil)
    }

    @Test(arguments: [["codex", "-C", "/work/app"], ["codex", "--cd", "/work/app"], ["codex", "--cd=/work/app"],
                      ["codex", "-C/work/app"], ["codex", "-C", "../app"], ["codex", "--cd", "./../app"]])
    func aTUIWhoseCdArgumentPointsIntoTheDirectoryIsACandidate(argv: [String]) {
        let cd = tui(2, tty: "ttys004", start: 0, cwd: "/work/other", argv: argv)
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, cd]))
        #expect(swept?.creators == [:], "\(argv)")
        #expect(swept?.supersessionTUI[threadB] == nil)
    }

    @Test(arguments: [["codex", "resume"], ["codex", "resume", "--last"], ["codex", "resume", "11111111-2222-7333-8444-555555555555"]])
    func aResumeAnywhereIsACandidateForAnyThread(argv: [String]) {
        let resumer = tui(2, tty: "ttys004", start: 0, cwd: "/work/other", argv: argv)
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, resumer]))
        #expect(swept?.creators == [:], "\(argv)")
        #expect(swept?.supersessionTUI[threadB] == nil)
    }

    @Test func aPlainTUIElsewhereIsNotACandidate() {
        let plain = tui(2, tty: "ttys004", start: 0, cwd: "/work/other", argv: ["codex"])
        #expect(CodexTerminals.sweep([fresh()], sources: sources([mine, plain]))?.creators == [threadB: mine.identity])
    }

    @Test func aCdArgumentPointingElsewhereIsNotACandidate() {
        let cd = tui(2, tty: "ttys004", start: 0, cwd: "/work/other", argv: ["codex", "-C", "/work/third"])
        #expect(CodexTerminals.sweep([fresh()], sources: sources([mine, cd]))?.creators == [threadB: mine.identity])
    }

    @Test func aRecycledPidDoesNotMatchTheRecordedCreator() {
        let recycled = tui(1, start: 500)  // same pid as `mine`, a different process
        let swept = CodexTerminals.sweep([fresh(creator: mine.identity, isFresh: false)], sources: sources([recycled, elsewhere]))
        #expect(swept?.supersessionTUI[threadB] == nil)
        let same = CodexTerminals.sweep([fresh(creator: mine.identity, isFresh: false)], sources: sources([mine, elsewhere]))
        #expect(same?.supersessionTUI == [threadB: mine.identity])
        #expect(same?.creators == [:], "a creator already known is not reported again")
    }

    @Test func withNoCreatorKnownAfterARestartAmbiguityStands() {
        let swept = CodexTerminals.sweep([fresh(creator: nil, isFresh: false)], sources: sources([mine, elsewhere]))
        #expect(swept?.supersessionTUI[threadB] == nil)
    }

    @Test func anExactClaimBeatsTheCreator() {
        let claimant = tui(3, tty: "ttys005", start: 0, cwd: "/work/other", argv: ["codex", "resume", threadB])
        let swept = CodexTerminals.sweep([fresh()], sources: sources([mine, claimant]))
        #expect(swept?.supersessionTUI == [threadB: claimant.identity])
    }
}
