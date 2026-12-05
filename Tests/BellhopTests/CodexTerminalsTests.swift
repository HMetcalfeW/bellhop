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
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: procs)?.pid == 2)
        #expect(CodexTerminals.pick(threadID: threadB.uppercased(), cwd: "/work/app", origin: .cli, from: procs)?.pid == 2)
    }

    @Test func forkNamingTheThreadMatchesToo() {
        let procs = [tui(7, start: 0, argv: ["codex", "fork", threadB])]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/nowhere", origin: .cli, from: procs)?.pid == 7)
    }

    @Test func twoTUIsInOneDirectoryAreToldApartByStartTime() {
        let older = tui(10, tty: "ttys002", start: -3600)
        let newer = tui(11, tty: "ttys003", start: -2)  // the TUI started 2 s before its thread
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [older, newer])?.pid == 11)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [newer, older])?.pid == 11)
        // A thread made between the two starts belongs to the older TUI.
        let id = uuid7(at: created.addingTimeInterval(-1800))
        #expect(CodexTerminals.creationTime(ofThread: id) == created.addingTimeInterval(-1800))
        #expect(CodexTerminals.pick(threadID: id, cwd: "/work/app", origin: .cli, from: [older, newer])?.pid == 10)
    }

    @Test func aTUIThatStartedJustAfterTheThreadStillQualifies() {
        let procs = [tui(10, start: -3600), tui(11, start: 3)]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: procs)?.pid == 11)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [tui(10, start: -3600), tui(11, start: 30)])?.pid == 10)
    }

    @Test func aTUINamingAnotherThreadIsExcluded() {
        let other = tui(20, start: -1, argv: ["codex", "resume", threadA])
        let plain = tui(21, tty: "ttys004", start: -100)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [other, plain])?.pid == 21)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [other]) == nil)
    }

    @Test func theDaemonAndOtherNonTUIsAreExcluded() {
        let daemon = tui(30, tty: "", start: -1, argv: ["codex", "app-server", "--listen", "unix://"])
        let daemonWithTTY = tui(31, start: -1, argv: ["codex", "app-server", "daemon", "pid-update-loop"])
        let host = tui(32, start: -1, argv: ["codex-code-mode-host"], comm: "codex-code-mode-host")
        let node = tui(33, start: -1, comm: "node")
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [daemon, daemonWithTTY, host, node]) == nil)
        let real = tui(34, tty: "ttys009", start: -1)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [daemon, daemonWithTTY, real])?.pid == 34)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/elsewhere", origin: .cli, from: [daemon, daemonWithTTY]) == nil)
    }

    @Test func noMatchGivesNil() {
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: []) == nil)
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [tui(1, start: 0, cwd: "/other")]) == nil)
    }

    @Test func aLoneTUIInTheDirectoryIsUsedEvenIfItStartedLater() {
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: [tui(1, start: 600)])?.pid == 1)
        // A thread id without a time (not a UUIDv7) falls back the same way.
        #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", origin: .cli, from: [tui(1, start: 0)])?.pid == 1)
    }

    @Test func aLoneTUIFallbackNeedsAKnownCLIOrigin() {
        // The same lone, later TUI is not guessed for an origin that is not known to be the CLI.
        for origin in [CodexOrigin.unknown, .vscode] {
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: origin, from: [tui(1, start: 600)]) == nil)
            #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", origin: origin, from: [tui(1, start: 0)]) == nil)
        }
    }

    @Test func theOriginOnlyGatesTheLoneFallbackNotTheOtherRules() {
        let procs = [tui(1, start: -10), tui(2, tty: "ttys004", start: 600, argv: ["codex", "resume", threadB])]
        for origin in [CodexOrigin.cli, .unknown] {
            // Argv naming the thread, and a TUI that started before the thread, still match.
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/elsewhere", origin: origin, from: procs)?.pid == 2)
            #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: origin, from: [tui(1, start: -10)])?.pid == 1)
        }
    }

    @Test func twoLaterTUIsInTheDirectoryAreAmbiguous() {
        let procs = [tui(1, start: 600), tui(2, tty: "ttys004", start: 900)]
        #expect(CodexTerminals.pick(threadID: threadB, cwd: "/work/app", origin: .cli, from: procs) == nil)
        #expect(CodexTerminals.pick(threadID: "019a-b", cwd: "/work/app", origin: .cli, from: procs) == nil)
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
        let found = CodexTerminals.locate(threadID: threadB, cwd: "/work/app", origin: .cli, sources: s)
        #expect(found?.pid == 60)
        #expect(found?.tty == "ttys003")
        #expect(found?.bundle == "com.googlecode.iterm2")
        #expect(found?.env == ["__CFBundleIdentifier": "com.apple.Terminal", "TMUX_PANE": "%3"])  // allow-listed keys only
    }

    @Test func theBundleFallsBackToTheTUIsOwnEnvironmentNeverAnythingElse() {
        // Under tmux the ancestry ends at the tmux server (no app); the TUI's env still names the terminal.
        let s = sources(procs: [tui(60, start: -2)], parents: [60: 59, 59: 1],
                        env: [60: ["__CFBundleIdentifier": "com.mitchellh.ghostty"]])
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", origin: .cli, sources: s)?.bundle == "com.mitchellh.ghostty")
        let bare = sources(procs: [tui(60, start: -2)], parents: [60: 1])
        let found = CodexTerminals.locate(threadID: threadB, cwd: "/work/app", origin: .cli, sources: bare)
        #expect(found?.bundle == nil)
        #expect(found?.env == [:])
    }

    @Test func noTUIMeansNoTerminal() {
        let s = sources(procs: [tui(70, tty: "", start: 0, argv: ["codex", "app-server"])])
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", origin: .cli, sources: s) == nil)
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
        #expect(ProcessTree.parseEnvironment(raw) == ["A": "1", "B": "x=y", "__CFBundleIdentifier": "com.apple.Terminal"])
        #expect(ProcessTree.parseArguments(raw) == ["codex", "resume"])
        #expect(ProcessTree.parseEnvironment([1, 0]) == nil)
        #expect(ProcessTree.parseEnvironment(buffer(0, "x", [], ["A=1"])) == nil)
    }

    @Test func theLiveReadsWorkOnThisProcess() {
        let me = getpid()
        #expect(ProcessTree.currentDirectory(of: me) != nil)
        #expect(ProcessTree.environment(of: me)?["PATH"] != nil)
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

    @Test func noTUIFallsBackToTheEnvelopesTerminalApp() {
        let rec = JumpRecorder()
        let lookup = Lookup()
        Jumper.jump(to: liveCodex(origin: "codex-tui"), io: io(rec, lookup))
        lookup.completions[0](nil)
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
    }

    @Test func theLookupIsToldTheSessionsOrigin() {
        let rec = JumpRecorder()
        var asked: [CodexOrigin] = []
        var io = rec.io
        io.locateCodex = { _, _, origin, _ in asked.append(origin) }
        var cli = liveCodex(origin: "codex-tui")
        cli.tty = "ttys003"
        Jumper.jump(to: cli, io: io)
        Jumper.jump(to: liveCodex(), io: io)  // no originator and no tty: not known to be the CLI
        Jumper.resume(past(.cli), io: io)
        Jumper.resume(past(.unknown), io: io)
        #expect(asked == [.cli, .unknown, .cli, .unknown])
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

@Suite struct CodexTerminalsRunningTests {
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
        let procs = [tui(1, start: -2), tui(2, tty: "ttys004", start: 0, cwd: "/else", argv: ["codex", "resume", threadA])]
        let found = CodexTerminals.running(probes, sources: sources(procs, reads: reads))
        #expect(found == [threadB, threadA])
        #expect(reads.n == 1)
    }

    @Test func noTUIAtAllMeansNoneRunning() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.running([probe], sources: sources([])) == [])
        // A daemon or a process without a terminal is not a TUI.
        let daemon = tui(9, tty: "", start: -2, argv: ["codex", "app-server"])
        #expect(CodexTerminals.running([probe], sources: sources([daemon])) == [])
    }

    @Test func anUnreadableTableIsNotTheSameAsNoTUI() {
        let probe = CodexTerminals.Probe(id: threadB, cwd: "/work/app", origin: .cli)
        #expect(CodexTerminals.running([probe], sources: sources(nil)) == nil)
        #expect(CodexTerminals.locate(threadID: threadB, cwd: "/work/app", origin: .cli, sources: sources(nil)) == nil)
    }

    @Test func noProbesNeedNoMatching() {
        #expect(CodexTerminals.running([], sources: sources([])) == [])
    }
}
