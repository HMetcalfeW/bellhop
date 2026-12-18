import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The Codex path of the stop: which TUI provably holds a thread, and every way it is refused. The
// process table is a fixture; nothing is signalled.

private let thread = "01a2478b-af54-78d1-930f-225066fef282"
private let other = "01a24772-3cca-7430-b3cb-afd748a331de"
private let tuiStart = Date(timeIntervalSince1970: 1_790_000_000)

private func rollout(_ id: String) -> String {
    "/Users/me/.codex/sessions/2026/12/05/rollout-2026-12-05T13-51-06-\(id).jsonl"
}

/// A Homebrew Cask install's resolved path; the kernel name is `codex`.
private let codexPath = "/opt/homebrew/Caskroom/codex/0.178.0/bin/codex"

/// A TUI that names the thread in argv and, unless `files` says otherwise, holds its rollout open.
private func tui(_ pid: Int32, tty: String = "ttys005", start: Date = tuiStart, argv: [String]? = nil,
                 files: [String]? = nil, cwd: String = "/work/app", comm: String = "codex",
                 readable: Bool = true) -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, comm: comm, tty: tty, started: start, argv: argv ?? ["codex", "resume", thread],
                        cwd: cwd, openFiles: files ?? [rollout(thread)], openFilesReadable: readable)
}

private func request(pin: CodexTerminals.Identity? = nil, tuiBound: Bool = false, pid: Int32 = 0, tty: String? = nil,
                     hints: CodexTerminals.JumpHints = .init(), thread id: String? = thread) -> StopRequest {
    StopRequest(sessionID: thread, agent: .codex, pid: pid, pidStart: nil, tty: tty, thread: id, pin: pin,
                tuiBound: tuiBound, hints: hints)
}

/// The kernel's view of the same processes, `skew` seconds apart in start time (a source with another
/// precision), or nothing at all.
private func sources(_ processes: [CodexTerminals.Proc]?, skew: TimeInterval = 0, kernel: Bool = true) -> StopSources {
    StopSources(process: { pid in
        guard kernel, let p = processes?.first(where: { $0.pid == pid }) else { return nil }
        return ProcessFacts(pid: pid, comm: p.comm, path: codexPath, started: p.started.addingTimeInterval(skew), tty: p.tty,
                            argv: p.argv)
    }, codex: codexProcessFixture(processes))
}

@Suite("SessionStop exactTUI")
struct SessionStopExactTUITests {
    private func exact(_ processes: [CodexTerminals.Proc]?, hints: CodexTerminals.JumpHints = .init(),
                       id: String = thread) -> CodexTerminals.ExactTUI {
        CodexTerminals.exactTUI(threadID: id, hints: hints, sources: codexProcessFixture(processes))
    }

    @Test("a TUI that holds the thread's rollout open is the one, in either letter case")
    func rolloutHeld() {
        let p = tui(10)
        #expect(exact([p]) == .one(p))
        #expect(exact([p], id: thread.uppercased()) == .one(p))
        let plainArgv = tui(10, argv: ["codex"])
        #expect(exact([plainArgv]) == .one(plainArgv))
    }

    @Test("argv alone proves nothing, and neither does the store's pin: only the open rollout does")
    func argvAloneIsNotProof() {
        let p = tui(10, files: [])
        #expect(exact([p]) == .none, "it may have moved on to another thread and kept the id in argv")
        #expect(exact([p], hints: .init(movedOn: [CodexTerminals.Identity(pid: 99, started: tuiStart)])) == .none)
        let elsewhere = tui(10, files: [rollout("01a24772-3cca-7430-b3cb-afd748a331de")])
        #expect(exact([elsewhere]) == .none)
        let quiet = tui(10, files: ["/Users/me/.codex/log/codex.log"])
        #expect(exact([quiet]) == .none, "open files that name no rollout prove nothing")
    }

    @Test("a TUI beside unrelated ones is still the one")
    func amongOthers() {
        let mine = tui(10)
        let bystander = tui(11, tty: "ttys006", argv: ["codex", "resume", other], files: [rollout(other)])
        let plain = tui(12, tty: "ttys007", argv: ["codex"], files: [])
        #expect(exact([bystander, mine, plain]) == .one(mine))
    }

    @Test("a guess by directory or start time is not exact", arguments: [
        ("the lone TUI in the thread's directory", [tui(10, argv: ["codex"], files: [])]),
        ("a TUI that started when the thread was created",
         [tui(10, start: CodexTerminals.creationTime(ofThread: thread)!, argv: ["codex"], files: [])]),
        ("only TUIs that name another thread", [tui(10, argv: ["codex", "resume", other], files: [])]),
        ("no process at all", []),
    ] as [(String, [CodexTerminals.Proc])])
    func notExact(_ name: String, _ processes: [CodexTerminals.Proc]) {
        #expect(exact(processes) == .none, Comment(rawValue: name))
    }

    @Test("a thread id that is not a UUID is never looked up")
    func notAUUID() {
        for id in ["", "x1", "019a-b", "../etc", thread + "0", "not-a-uuid-at-all-not-a-uuid-at-all!"] {
            #expect(exact([tui(10, argv: ["codex", "resume", id])], id: id) == .none, Comment(rawValue: id))
        }
    }

    @Test("two TUIs that name the thread are many, and neither is chosen")
    func many() {
        #expect(exact([tui(10), tui(11, tty: "ttys006")]) == .many)
        #expect(exact([tui(10), tui(11, tty: "ttys006", argv: ["codex"])]) == .many)
    }

    @Test("one process listed twice is one TUI")
    func listedTwice() {
        let p = tui(10)
        #expect(exact([p, p]) == .one(p))
    }

    @Test("the app-server, the daemon and --listen are never a TUI, even naming the thread", arguments: [
        ["codex", "app-server", "--listen", "stdio://", thread],
        ["codex", "daemon", thread],
        ["codex", "--listen", "unix:///tmp/x.sock", thread],
        ["codex", "app-server", "resume", thread],
    ])
    func daemonNeverSelected(_ argv: [String]) {
        #expect(exact([tui(10, argv: argv)]) == .none)
        let real = tui(11, tty: "ttys006")
        #expect(exact([tui(10, argv: argv), real]) == .one(real))
        #expect(exact([tui(10, tty: "", argv: argv)]) == .none)
    }

    @Test("a process with no terminal, or one whose argv could not be read, is not a TUI")
    func notTUIs() {
        #expect(exact([tui(10, tty: "")]) == .none)
        let unreadable = CodexTerminals.Proc(pid: 10, tty: "", started: tuiStart, argv: [], cwd: "", describable: false)
        #expect(exact([unreadable]) == .none)
        #expect(exact([tui(10, comm: "node")]) == .none)
    }

    @Test("a claimant the store says moved on to a newer thread is not this thread's")
    func movedOn() {
        let p = tui(10)
        #expect(exact([p], hints: .init(movedOn: [p.identity])) == .none)
        let someoneElse = CodexTerminals.Identity(pid: 99, started: tuiStart)
        #expect(exact([p], hints: .init(movedOn: [someoneElse])) == .one(p))
    }

    @Test("a claimant pinned to another row is not this thread's")
    func occupied() {
        let p = tui(10)
        #expect(exact([p], hints: .init(occupied: [p.identity])) == .none)
        let someoneElse = CodexTerminals.Identity(pid: 99, started: tuiStart)
        #expect(exact([p], hints: .init(occupied: [someoneElse])) == .one(p))
    }

    @Test("a pin by pid alone, with another start time, is another process")
    func pinNeedsTheStart() {
        let p = tui(10)
        let stale = CodexTerminals.Identity(pid: 10, started: tuiStart.addingTimeInterval(-5000))
        #expect(exact([p], hints: .init(movedOn: [stale], occupied: [stale])) == .one(p))
    }

    @Test("a TUI that also holds another thread's rollout is refused")
    func holdsAnotherRollout() {
        #expect(exact([tui(10, files: [rollout(other)])]) == .none)
        #expect(exact([tui(10, files: [rollout(thread), rollout(other)])]) == .none)
        #expect(exact([tui(10, argv: ["codex"], files: [rollout(thread), rollout(other)])]) == .none)
        #expect(exact([tui(10, files: [rollout(thread), "/Users/me/.codex/sessions/rollout-2026-unnamed.jsonl"])]) == .none)
    }

    @Test("its own rollout and unrelated files do not count against it")
    func ownFilesAreFine() {
        let p = tui(10, files: [rollout(thread), "/Users/me/.codex/log/codex.log", "/work/app/notes.jsonl",
                                "/Users/me/.codex/sessions/rollout-x.txt"])
        #expect(exact([p]) == .one(p))
    }

    @Test("open files that could not be read in full refuse, even with a pin or argv naming the thread")
    func unreadableFiles() {
        let p = tui(10, files: [], readable: false)
        #expect(exact([p]) == .unreadable)
        let quiet = tui(10, argv: ["codex"], files: [rollout(thread)], readable: false)
        #expect(exact([quiet]) == .unreadable)
    }

    @Test("a peer TUI that could not be read might be the real holder, so the answer is unreadable")
    func unreadablePeer() {
        let mine = tui(10)
        let blind = tui(11, tty: "ttys006", argv: ["codex", "resume", other], files: [], readable: false)
        #expect(exact([mine, blind]) == .unreadable, "the one that names it is not enough")
        #expect(exact([blind]) == .unreadable)
        // A terminal process whose argv could not be read is listed with its terminal and not describable.
        let hidden = CodexTerminals.Proc(pid: 12, tty: "ttys007", started: tuiStart, argv: [], cwd: "", describable: false)
        #expect(exact([mine, hidden]) == .unreadable)
        // The shared host has no terminal: it is not a TUI and not a peer that could hold a thread.
        let host = CodexTerminals.Proc(pid: 13, tty: "", started: tuiStart, argv: [], cwd: "", describable: false)
        #expect(exact([mine, host]) == .one(mine))
        let listening = tui(14, tty: "", argv: ["codex", "app-server", "--listen", "stdio://"], files: [])
        #expect(exact([mine, listening]) == .one(mine))
    }

    @Test("a peer that is readable and holds another thread does not matter")
    func readablePeer() {
        let mine = tui(10)
        let peer = tui(11, tty: "ttys006", argv: ["codex", "resume", other], files: [rollout(other)])
        #expect(exact([mine, peer]) == .one(mine))
    }

    @Test("holding only this thread's rollout, any other rollout or none", arguments: [
        ([rollout(thread)], true), ([rollout(thread), rollout(other)], false), ([rollout(other)], false), ([], false),
        (["/x/notes.jsonl"], false), ([rollout(thread.uppercased())], true), (["/x/rollout-bad.jsonl", rollout(thread)], false),
    ] as [([String], Bool)])
    func holdsOnlyRollout(_ files: [String], _ expected: Bool) {
        #expect(CodexTerminals.holdsOnlyRollout(of: thread, in: files) == expected)
    }

    @Test("an unreadable table is unreadable, not empty")
    func unreadable() {
        #expect(exact(nil) == .unreadable)
    }
}

@Suite("SessionStop Codex identity")
struct SessionStopCodexIdentityTests {
    private func resolved(_ r: StopRequest, _ processes: [CodexTerminals.Proc]?, skew: TimeInterval = 0,
                          ownPID: Int32 = 1) -> StopResolution {
        SessionStop.resolve(r, sources: sources(processes, skew: skew), ownPID: ownPID)
    }

    private func target(_ pid: Int32 = 10, started: Date = tuiStart, tty: String = "ttys005") -> StopResolution {
        .target(StopTarget(pid: pid, started: started, comm: "codex", tty: tty, path: codexPath, proof: .codex(thread: thread)))
    }

    @Test("an unbound row's exact claimant is the target, with the kernel's start time")
    func exact() {
        #expect(resolved(request(), [tui(10)]) == target())
    }

    @Test("a pinned, unbound row's claimant must be the pin")
    func pinned() {
        let p = tui(10)
        #expect(resolved(request(pin: p.identity), [p]) == target())
        #expect(resolved(request(pin: .init(pid: 77, started: tuiStart)), [p]) == .refused(.unverified))
    }

    @Test("a bound row agrees with the TUI's pin, pid and terminal")
    func bound() {
        let p = tui(10)
        let r = request(pin: p.identity, tuiBound: true, pid: 10, tty: "ttys005")
        #expect(resolved(r, [p]) == target())
        #expect(resolved(request(pin: p.identity, tuiBound: true, pid: 10, tty: "/dev/ttys005"), [p]) == target())
    }

    @Test("a mismatched start time between the process list and the kernel never becomes an alreadyGone")
    func precision() {
        let p = tui(10)
        // The list's start is the kernel's, rounded: 0.4 s apart is the same process, and the target
        // carries the kernel's reading, so the later check compares like with like.
        let kernelStart = tuiStart.addingTimeInterval(0.4)
        #expect(resolved(request(), [p], skew: 0.4) == target(started: kernelStart))
        let machine = StopMachine(running: StopTarget(pid: 10, started: kernelStart, comm: "codex", tty: "ttys005", path: codexPath,
                                                  proof: .codex(thread: thread)))
        let src = sources([p], skew: 0.4)
        let log = machine.stop(request(), resolve: { SessionStop.resolve($0, sources: src) })
        #expect(machine.signals == [10], "it was signalled, not treated as gone")
        #expect(log.outcomes.isEmpty)
        // A kernel that says another start altogether is another process.
        #expect(resolved(request(), [p], skew: 30) == .refused(.unverified))
        #expect(resolved(request(), [p], skew: -5) == .refused(.unverified))
    }

    @Test("refused, each alone", arguments: [
        ("no TUI at all", [] as [CodexTerminals.Proc]?, request()),
        ("the table could not be read", nil, request()),
        ("two claimants", [tui(10), tui(11, tty: "ttys006")], request()),
        ("a TUI named by argv that holds another thread's rollout", [tui(10, files: [rollout(other)])], request()),
        ("a TUI that only names the thread", [tui(10, files: [])], request()),
        ("a TUI that only names the thread, with the store's pin on it", [tui(10, files: [])], request(pin: tui(10).identity)),
        ("a peer TUI whose files could not be read", [tui(10), tui(11, tty: "ttys006", argv: ["codex"], files: [], readable: false)], request()),
        ("a TUI whose files could not be read", [tui(10, files: [], readable: false)], request()),
        ("a TUI that moved on", [tui(10)], request(hints: .init(movedOn: [tui(10).identity]))),
        ("a TUI that is another row's pin", [tui(10)], request(hints: .init(occupied: [tui(10).identity]))),
        ("a pin that is another process", [tui(10)], request(pin: .init(pid: 77, started: tuiStart))),
        ("a pin with the same pid and another start", [tui(10)],
         request(pin: .init(pid: 10, started: tuiStart.addingTimeInterval(-60)))),
        ("a bound row with no pin", [tui(10)], request(tuiBound: true, pid: 10, tty: "ttys005")),
        ("a bound row on another terminal", [tui(10)],
         request(pin: tui(10).identity, tuiBound: true, pid: 10, tty: "ttys009")),
        ("a bound row with no terminal", [tui(10)], request(pin: tui(10).identity, tuiBound: true, pid: 10, tty: nil)),
        ("a bound row with another pid", [tui(10)],
         request(pin: tui(10).identity, tuiBound: true, pid: 11, tty: "ttys005")),
        ("a bound row with no pid", [tui(10)], request(pin: tui(10).identity, tuiBound: true, pid: 0, tty: "ttys005")),
        ("a request with no thread", [tui(10)], request(thread: nil)),
        ("a request with an empty thread", [tui(10)], request(thread: "")),
        ("a request whose thread is not a UUID", [tui(10, argv: ["codex", "resume", "x1"])], request(thread: "x1")),
        ("the app-server naming the thread", [tui(10, argv: ["codex", "app-server", thread])], request()),
        ("the daemon naming the thread", [tui(10, argv: ["codex", "daemon", thread])], request()),
        ("a --listen process naming the thread", [tui(10, argv: ["codex", "--listen", "x", thread])], request()),
        ("codex exec resuming the thread", [tui(10, argv: ["codex", "exec", "resume", thread])], request()),
        ("a lone TUI in the directory", [tui(10, argv: ["codex"], files: [])], request()),
        ("a TUI that started when the thread was created",
         [tui(10, start: CodexTerminals.creationTime(ofThread: thread)!, argv: ["codex"], files: [])], request()),
        ("a TUI with pid 1", [tui(1)], request()),
    ] as [(String, [CodexTerminals.Proc]?, StopRequest)])
    func refused(_ name: String, _ processes: [CodexTerminals.Proc]?, _ r: StopRequest) {
        #expect(resolved(r, processes, ownPID: 999) == .refused(.unverified), Comment(rawValue: name))
    }

    @Test("Bellhop's own process is never a target")
    func ownProcess() {
        #expect(resolved(request(), [tui(10)], ownPID: 10) == .refused(.unverified))
        #expect(resolved(request(), [tui(10)], ownPID: 11) == target())
    }

    @Test("the kernel must agree with the process list: a pid it does not know, another program or another terminal")
    func kernelAgrees() {
        let p = tui(10)
        #expect(resolved(request(), [p]) == target())
        let gone = SessionStop.resolve(request(), sources: sources([p], kernel: false))
        #expect(gone == .refused(.unverified))
        let swapped = StopSources(process: { ProcessFacts(pid: $0, comm: "zsh", path: "/bin/zsh", started: tuiStart, tty: "ttys005", argv: ["-zsh"]) },
                                  codex: codexProcessFixture([p]))
        #expect(SessionStop.resolve(request(), sources: swapped) == .refused(.unverified))
        let elsewhere = StopSources(process: { ProcessFacts(pid: $0, comm: "codex", path: codexPath, started: tuiStart, tty: "ttys009", argv: p.argv) },
                                    codex: codexProcessFixture([p]))
        #expect(SessionStop.resolve(request(), sources: elsewhere) == .refused(.unverified))
        let noPath = StopSources(process: { ProcessFacts(pid: $0, comm: "codex", path: "", started: tuiStart, tty: "ttys005", argv: p.argv) },
                                 codex: codexProcessFixture([p]))
        #expect(SessionStop.resolve(request(), sources: noPath) == .refused(.unverified))
        let hidden = StopSources(process: { ProcessFacts(pid: $0, comm: "codex", path: codexPath, started: tuiStart, tty: "ttys005", argv: nil) },
                                 codex: codexProcessFixture([p]))
        #expect(SessionStop.resolve(request(), sources: hidden) == .refused(.unverified))
    }

    @Test("the terminal is compared only for a bound row")
    func terminalOnlyWhenBound() {
        #expect(resolved(request(tuiBound: false, pid: 0, tty: "ttys009"), [tui(10)]) == target())
    }

    @Test("the daemon beside the real TUI never becomes the target")
    func daemonBesideTheTUI() {
        let daemon = tui(5, tty: "", argv: ["codex", "app-server", "--listen", "stdio://", thread])
        let real = tui(10)
        #expect(resolved(request(), [daemon, real]) == target())
        #expect(resolved(request(), [daemon]) == .refused(.unverified))
    }

    @Test("a Claude request never reads the Codex table, and a Codex request never reads one pid unasked")
    func agentsAreSeparate() {
        var asked: [Int32] = []
        let src = StopSources(process: { asked.append($0); return nil }, codex: codexProcessFixture([tui(10)]))
        #expect(SessionStop.resolve(request(), sources: src) == .refused(.unverified), "the kernel knows no such pid")
        #expect(asked == [10])
        asked = []
        #expect(SessionStop.resolve(claudeRequest(), sources: src) == .refused(.unverified))
        #expect(asked == [4242])
    }
}

@Suite("SessionStop Codex end to end")
struct SessionStopCodexEndToEndTests {
    private func run(_ r: StopRequest, _ processes: [CodexTerminals.Proc]?, running: StopTarget?) -> (StopMachine, OutcomeLog) {
        let machine = StopMachine(running: running)
        let src = sources(processes)
        return (machine, machine.stop(r, resolve: { SessionStop.resolve($0, sources: src, ownPID: 1) }))
    }

    private let running = StopTarget(pid: 10, started: tuiStart, comm: "codex", tty: "ttys005", path: codexPath,
                                           proof: .codex(thread: thread))

    @Test("an exact claimant is signalled once and its exit is waited for")
    func signalled() {
        let (machine, log) = run(request(), [tui(10)], running: running)
        #expect(machine.signals == [10])
        #expect(log.outcomes.isEmpty)
        machine.running = nil
        machine.runNextStep()
        #expect(log.only == .exited)
        #expect(machine.signals == [10])
    }

    @Test("every refusal signals nothing and reads nothing again", arguments: [
        ("no TUI", [] as [CodexTerminals.Proc]?),
        ("an unreadable table", nil),
        ("two claimants", [tui(10), tui(11, tty: "ttys006")]),
        ("another thread's rollout", [tui(10, files: [rollout(other)])]),
        ("argv alone", [tui(10, files: [])]),
        ("the daemon", [tui(10, tty: "", argv: ["codex", "daemon", thread])]),
        ("the app-server", [tui(10, argv: ["codex", "app-server", "--listen", "stdio://", thread])]),
    ] as [(String, [CodexTerminals.Proc]?)])
    func refusals(_ name: String, _ processes: [CodexTerminals.Proc]?) {
        let (machine, log) = run(request(), processes, running: running)
        #expect(log.only == .refused(.unverified), Comment(rawValue: name))
        #expect(machine.signals.isEmpty)
        #expect(machine.calls == ["resolve"])
    }

    @Test("a moved-on or occupied claimant is refused end to end")
    func hinted() {
        let p = tui(10)
        for hints in [CodexTerminals.JumpHints(movedOn: [p.identity]), CodexTerminals.JumpHints(occupied: [p.identity])] {
            let (machine, log) = run(request(hints: hints), [p], running: running)
            #expect(log.only == .refused(.unverified))
            #expect(machine.signals.isEmpty)
        }
    }

    @Test("the session turning busy after the table read stops it before the signal")
    func changedAfterResolve() {
        let machine = StopMachine(running: running)
        let src = sources([tui(10)])
        let log = machine.stop(request(), recheck: { _ in false }, resolve: { SessionStop.resolve($0, sources: src, ownPID: 1) })
        #expect(log.only == .refused(.changed))
        #expect(machine.signals.isEmpty)
    }
}
