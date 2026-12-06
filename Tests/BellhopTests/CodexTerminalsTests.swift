import Foundation
import Testing
@testable import Bellhop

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

    @Test func argvNamingTheThreadWinsWhateverTheDirectory() {
        let procs = [
            tui(1, tty: "ttys001", start: -10, cwd: "/work/app"),
            tui(2, tty: "ttys005", start: -500, cwd: "/elsewhere", argv: ["codex", "resume", threadB]),
        ]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: procs)?.pid == 2)
        #expect(CodexTerminals.pick(threadID: threadB.uppercased(), cwd: "/work/app", lookup: .live(.cli), from: procs)?.pid == 2)
    }

    @Test func forkNamingTheThreadMatchesToo() {
        let procs = [tui(7, start: 0, argv: ["codex", "fork", threadB])]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/nowhere", lookup: .live(.cli), from: procs)?.pid == 7)
    }

    @Test func twoTUIsInOneDirectoryAreToldApartByStartTime() {
        let older = tui(10, tty: "ttys002", start: -3600)
        let newer = tui(11, tty: "ttys003", start: -2)  // the TUI started 2 s before its thread
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [older, newer])?.pid == 11)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [newer, older])?.pid == 11)
        // A thread made 5 s after the older TUI started, long before the newer one, is the older one's.
        let id = uuid7(at: created.addingTimeInterval(-1800))
        #expect(CodexTerminals.creationTime(ofThread: id) == created.addingTimeInterval(-1800))
        let early = tui(10, tty: "ttys002", start: -1805)
        #expect(CodexTerminals.pick(threadID: id, cwd: "/work/app", lookup: .live(.cli), from: [early, newer])?.pid == 10)
    }

    @Test func aTUIMustHaveStartedWithinTenSecondsBeforeTheThread() {
        // Two TUIs keep the lone-TUI fallback out of it, so only the window decides.
        func pid(_ before: TimeInterval) -> Int32? {
            let procs = [tui(1, tty: "ttys001", start: -before), tui(2, tty: "ttys002", start: -7200)]
            return CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: procs)?.pid
        }
        #expect(pid(0) == 1)
        #expect(pid(9.9) == 1)
        #expect(pid(10) == 1)
        #expect(pid(10.1) == nil, "older than the window is not this thread's TUI, however old")
        #expect(pid(3600) == nil)
    }

    @Test func aTUIThatStartedJustAfterTheThreadStillQualifies() {
        let procs = [tui(10, start: -3600), tui(11, start: 3)]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: procs)?.pid == 11)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [tui(10, start: -3600), tui(11, start: 30)]) == nil)
    }

    @Test func aTUINamingAnotherThreadIsExcluded() {
        let other = tui(20, start: -1, argv: ["codex", "resume", threadA])
        let plain = tui(21, tty: "ttys004", start: -100)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [other, plain])?.pid == 21)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [other]) == nil)
    }

    @Test func theDaemonAndOtherNonTUIsAreExcluded() {
        let daemon = tui(30, tty: "", start: -1, argv: ["codex", "app-server", "--listen", "unix://"])
        let daemonWithTTY = tui(31, start: -1, argv: ["codex", "app-server", "daemon", "pid-update-loop"])
        let host = tui(32, start: -1, argv: ["codex-code-mode-host"], comm: "codex-code-mode-host")
        let node = tui(33, start: -1, comm: "node")
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [daemon, daemonWithTTY, host, node]) == nil)
        let real = tui(34, tty: "ttys009", start: -1)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [daemon, daemonWithTTY, real])?.pid == 34)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/elsewhere", lookup: .live(.cli), from: [daemon, daemonWithTTY]) == nil)
    }

    @Test func noMatchGivesNil() {
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: []) == nil)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [tui(1, start: 0, cwd: "/other")]) == nil)
    }

    @Test func aLoneTUIInTheDirectoryIsUsedEvenIfItStartedLater() {
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: [tui(1, start: 600)])?.pid == 1)
        // A thread id without a time (not a UUIDv7) falls back the same way.
        #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", lookup: .live(.cli), from: [tui(1, start: 0)])?.pid == 1)
    }

    @Test func theHeuristicNeedsALiveCLISession() {
        // Neither the lone TUI nor one inside the window is guessed for any other kind of lookup.
        let lookups: [CodexTerminals.Lookup] = [.live(.unknown), .live(.vscode), .proofOnly]
        for lookup in lookups {
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: lookup, from: [tui(1, start: 600)]) == nil)
            #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", lookup: lookup, from: [tui(1, start: 0)]) == nil)
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: lookup, from: [tui(1, start: -2)]) == nil)
        }
    }

    @Test func aClosedThreadNeverFocusesAnotherThreadsTUI() {
        // The reviewer's case: a Recent thread that is closed, and a live TUI in the same directory
        // that started before the thread (it is on a different thread). Resume, do not focus.
        let other = tui(40, start: -3600)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .proofOnly, from: [other]) == nil)
        let onAnother = tui(41, tty: "ttys004", start: -3600, argv: ["codex", "resume", threadA])
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .proofOnly, from: [other, onAnother]) == nil)
    }

    @Test func theJumpLookupLeavesTheLoneTUIToTheCandidateStepButKeepsExactProofAndTheStartWindow() {
        let stranger = tui(60, start: -3600, argv: ["codex", "resume", threadA])
        let plain = tui(61, tty: "ttys004", start: -3600)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.cli), from: [plain]) == nil)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.cli), from: [stranger]) == nil)
        // Exact proof and the start window still focus.
        let named = tui(62, tty: "ttys005", start: -500, cwd: "/elsewhere", argv: ["codex", "resume", threadB])
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.cli), from: [plain, named])?.pid == 62)
        var holder = tui(63, tty: "ttys006", start: -7200, cwd: "/elsewhere")
        holder.openFiles = [rollout(threadB)]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.cli), from: [plain, holder])?.pid == 63)
        let windowed = tui(64, tty: "ttys007", start: -2)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.cli), from: [plain, windowed])?.pid == 64)
    }

    @Test func candidatesAreTheTUIsInTheDirectoryThatNameNoOtherThread() {
        let plain = tui(1, tty: "ttys001", start: -3600)
        let another = tui(2, tty: "ttys002", start: -3600)
        let elsewhere = tui(3, tty: "ttys003", start: -3600, cwd: "/elsewhere")
        let otherThread = tui(4, tty: "ttys004", start: -3600, argv: ["codex", "resume", threadA])
        let daemon = tui(5, tty: "ttys005", start: -3600, argv: ["codex", "app-server"])
        let noTTY = tui(6, tty: "", start: -3600)
        let all = [plain, another, elsewhere, otherThread, daemon, noTTY]
        #expect(CodexTerminals.candidates(threadID: threadB, cwd: "/work/app", from: all).map(\.pid) == [1, 2])
        #expect(CodexTerminals.candidates(threadID: threadB, cwd: "/work/app", from: [plain, otherThread]).map(\.pid) == [1])
        #expect(CodexTerminals.candidates(threadID: threadB, cwd: "/work/app", from: [otherThread, elsewhere]).isEmpty)
        #expect(CodexTerminals.candidates(threadID: threadB, cwd: "/work/app", from: []).isEmpty)
    }

    @Test func aJumpOutsideTheCLIOnlyTakesExactProof() {
        let lone = tui(1, start: 0)
        for origin in [CodexOrigin.unknown, .vscode] {
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(origin), from: [lone]) == nil)
        }
        let named = tui(2, tty: "ttys005", start: -500, argv: ["codex", "resume", threadB])
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .jump(.unknown), from: [lone, named])?.pid == 2)
    }

    @Test func proofOnlyStillFollowsTheArgv() {
        let procs = [tui(1, start: -10), tui(2, tty: "ttys005", start: -500, cwd: "/elsewhere", argv: ["codex", "resume", threadB])]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .proofOnly, from: procs)?.pid == 2)
    }

    @Test func aTUIHoldingTheThreadsRolloutOpenIsProof() {
        var holder = tui(50, tty: "ttys006", start: -7200, cwd: "/elsewhere")
        holder.openFiles = ["/dev/ttys006", rollout(threadB)]
        let bystander = tui(51, tty: "ttys007", start: -1)
        for lookup in [CodexTerminals.Lookup.proofOnly, .live(.unknown), .live(.cli)] {
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: lookup, from: [bystander, holder])?.pid == 50)
        }
        #expect(CodexTerminals.pick(threadID: threadB.uppercased(), cwd: "/work/app", lookup: .proofOnly, from: [holder])?.pid == 50)
    }

    @Test func aRolloutOfAnotherThreadOrAnotherFileIsNoProof() {
        var onA = tui(52, start: -1)
        onA.openFiles = [rollout(threadA)]
        var lookalike = tui(53, tty: "ttys008", start: -1)
        lookalike.openFiles = ["/tmp/notes-\(threadB).jsonl", "/tmp/rollout-\(threadB).txt", "/work/app/\(threadB)"]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .proofOnly, from: [onA, lookalike]) == nil)
        #expect(!CodexTerminals.holdsRollout(onA, thread: threadB))
        #expect(CodexTerminals.holdsRollout(onA, thread: threadA))
    }

    @Test func twoLaterTUIsInTheDirectoryAreAmbiguous() {
        let procs = [tui(1, start: 600), tui(2, tty: "ttys004", start: 900)]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), from: procs) == nil)
        #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", lookup: .live(.cli), from: procs) == nil)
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
        let found = CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), sources: s)
        #expect(found?.pid == 60)
        #expect(found?.tty == "ttys003")
        #expect(found?.bundle == "com.googlecode.iterm2")
        #expect(found?.env == ["__CFBundleIdentifier": "com.apple.Terminal", "TMUX_PANE": "%3"])  // allow-listed keys only
    }

    @Test func theBundleFallsBackToTheTUIsOwnEnvironmentNeverAnythingElse() {
        // Under tmux the ancestry ends at the tmux server (no app); the TUI's env still names the terminal.
        let s = sources(procs: [tui(60, start: -2)], parents: [60: 59, 59: 1],
                        env: [60: ["__CFBundleIdentifier": "com.mitchellh.ghostty"]])
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), sources: s)?.bundle == "com.mitchellh.ghostty")
        let bare = sources(procs: [tui(60, start: -2)], parents: [60: 1])
        let found = CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), sources: bare)
        #expect(found?.bundle == nil)
        #expect(found?.env == [:])
    }

    @Test func aProofOnlyLookupFindsTheHolderAndNothingElse() {
        var holder = tui(60, tty: "ttys003", start: -7200)
        holder.openFiles = [rollout(threadB)]
        let older = tui(61, tty: "ttys004", start: -3600)
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .proofOnly,
                                      sources: sources(procs: [older, holder]))?.pid == 60)
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .proofOnly,
                                      sources: sources(procs: [older])) == nil)
    }

    @Test func noTUIMeansNoTerminal() {
        let s = sources(procs: [tui(70, tty: "", start: 0, argv: ["codex", "app-server"])])
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", lookup: .live(.cli), sources: s) == nil)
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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-fd-\(UUID().uuidString)")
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
        var completions: [(CodexTerminals.Terminal?) -> Void] = []
    }

    private func io(_ rec: JumpRecorder, _ lookup: Lookup) -> JumpIO {
        var io = rec.io
        io.locateCodex = { id, cwd, _, done in
            lookup.calls.append((id, cwd))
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
        lookup.completions[0](iterm)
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
        lookup.completions[0](CodexTerminals.Terminal(pid: 59, tty: "ttys005", bundle: "com.apple.Terminal"))
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains(#"tty of t is "/dev/ttys005""#))
    }

    @Test func theTUIsTmuxPaneIsUsedForAJump() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(), io: io(rec, lookup))
        lookup.completions[0](CodexTerminals.Terminal(pid: 59, tty: "ttys005", bundle: "com.apple.Terminal",
                                                       env: ["TMUX": "/tmp/tmux-501/default,1,0", "TMUX_PANE": "%4"]))
        #expect(rec.runs.first?.args == ["-S", "/tmp/tmux-501/default", "switch-client", "-t", "%4"])
    }

    @Test func noTUIForACLISessionOffersToResumeAndActivatesNothing() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: io(rec, lookup)) { outcomes.append($0) }
        lookup.completions[0](nil)
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched, "no app is brought forward onto some other thread's tab")
        #expect(rec.traces.contains { $0.contains("session=\(threadB)") && $0.contains("route=codex-tui-missing") })
        #expect(!rec.traces.contains { $0.contains("route=fallback-app") })
    }

    @Test(arguments: ["codex_exec", "codex-exec"])
    func noTUIForACodexExecSessionStillActivatesTheHostApp(originator: String) {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(origin: originator), io: io(rec, lookup)) { outcomes.append($0) }
        lookup.completions[0](nil)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(outcomes == [nil])
        #expect(rec.traces.contains { $0.contains("route=fallback-app") })
        #expect(!rec.traces.contains { $0.contains("codex-tui-missing") })
    }

    @Test func noTUIForASessionOfUnknownOriginStillFallsBackToTheEnvelopesApp() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: liveCodex(), io: io(rec, lookup)) { outcomes.append($0) }
        lookup.completions[0](nil)
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(outcomes == [nil])
    }

    /// The real matching over a fixed process table, as the app runs it.
    private func realIO(_ rec: JumpRecorder, _ procs: [CodexTerminals.Proc]) -> JumpIO {
        var io = rec.io
        let sources = CodexTerminals.Sources(processes: { procs }, parents: { [:] }, appBundle: { _ in nil },
                                             environment: { _ in ["__CFBundleIdentifier": "com.apple.Terminal"] })
        io.locateCodex = { id, cwd, lookup, done in
            done(CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup, sources: sources))
        }
        io.codexCandidates = { id, cwd, done in
            done(CodexTerminals.candidateTerminals(threadID: id, cwd: cwd, sources: sources))
        }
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

    @Test func aTUIOnAnotherThreadIsNotACandidateSoTheTerminalIsClosed() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let stranger = tui(70, tty: "ttys009", start: -3600, argv: ["codex", "resume", threadA])
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: realIO(rec, [stranger])) { outcomes.append($0) }
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched)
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

    @Test func resumeClosedResumesWhenNoTUIIsFound() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var issues: [JumpIssue?] = []
        Jumper.resumeClosed(liveCodex(origin: "codex-tui"), io: realIO(rec, [])) { issues.append($0) }
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
        #expect(issues.isEmpty)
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
        io.locateCodex = { id, cwd, lookup, done in
            let sources = CodexTerminals.Sources(processes: { [mine] }, parents: { [71: 5] }, appBundle: { $0 == 5 ? "com.apple.Terminal" : nil },
                                                 environment: { _ in nil })
            done(CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup, sources: sources))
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
        var asked: [CodexTerminals.Lookup] = []
        var io = rec.io
        io.locateCodex = { _, _, lookup, _ in asked.append(lookup) }
        var cli = liveCodex(origin: "codex-tui")
        cli.tty = "ttys003"
        Jumper.jump(to: cli, io: io)
        Jumper.jump(to: liveCodex(), io: io)  // no originator and no tty: not known to be the CLI
        Jumper.resume(past(.cli), io: io)
        Jumper.resume(past(.unknown), io: io)
        // A jump looks a live session up with its origin; a past thread only ever by exact proof.
        #expect(asked == [.jump(.cli), .jump(.unknown), .proofOnly, .proofOnly])
    }

    @Test func aClosedHistoryThreadResumesEvenWithAnUnrelatedTUIInItsDirectory() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var io = rec.io
        // The real matching, fed a live TUI that started long before the thread (so is on another thread).
        let stranger = tui(70, tty: "ttys009", start: -3600)
        io.locateCodex = { id, cwd, lookup, done in
            let sources = CodexTerminals.Sources(processes: { [stranger] }, parents: { [:] }, appBundle: { _ in nil },
                                                 environment: { _ in nil })
            done(CodexTerminals.locate(threadID: id, cwd: cwd, lookup: lookup, sources: sources))
        }
        Jumper.resume(past(.cli), io: io)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
        #expect(!rec.runs[0].args[1].contains("/dev/ttys009"))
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
        Jumper.jump(to: s, io: io(rec, lookup))
        #expect(lookup.calls.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
    }

    @Test(arguments: [CodexOrigin.cli, .unknown])
    func aHistoryThreadWithARunningTUIIsFocusedNotResumed(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        rec.handlers = ["vscode"]
        let lookup = Lookup()
        Jumper.resume(past(origin), io: io(rec, lookup))
        #expect(lookup.calls.map(\.id) == [threadB])
        #expect(rec.untouched)
        lookup.completions[0](iterm)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys003"))
        #expect(!rec.runs.contains { $0.args.joined().contains("resume") })
        #expect(rec.urls.isEmpty)
    }

    @Test(arguments: [CodexOrigin.cli, .unknown])
    func aHistoryThreadWithNoTUIResumesAsBefore(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        let lookup = Lookup()
        Jumper.resume(past(origin), io: io(rec, lookup))
        lookup.completions[0](nil)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("'/opt/homebrew/bin/codex' resume \(threadB)"))
    }

    @Test func aVSCodeHistoryThreadAndABadIDNeverLookForATUI() {
        let rec = JumpRecorder()
        rec.handlers = ["vscode"]
        let lookup = Lookup()
        Jumper.resume(past(.vscode), io: io(rec, lookup))
        let bad = HistoryEntry(id: "ab;rm", agent: "codex", cwd: "/w", title: "t", lastActive: t0, origin: .cli)
        Jumper.resume(bad, io: io(rec, lookup))
        #expect(lookup.calls.isEmpty)
    }
}
