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

private func tui(_ pid: Int32, tty: String = "ttys005", start: Date = tuiStart, argv: [String]? = nil,
                 files: [String] = [], cwd: String = "/work/app", comm: String = "codex") -> CodexTerminals.Proc {
    CodexTerminals.Proc(pid: pid, comm: comm, tty: tty, started: start, argv: argv ?? ["codex", "resume", thread],
                        cwd: cwd, openFiles: files)
}

private func request(pin: CodexTerminals.Identity? = nil, tuiBound: Bool = false, pid: Int32 = 0, tty: String? = nil,
                     hints: CodexTerminals.JumpHints = .init(), thread id: String? = thread) -> StopRequest {
    StopRequest(sessionID: thread, agent: .codex, pid: pid, pidStart: nil, tty: tty, thread: id, pin: pin,
                tuiBound: tuiBound, hints: hints)
}

private func sources(_ processes: [CodexTerminals.Proc]?) -> StopSources {
    StopSources(process: { _ in nil }, codex: codexProcessFixture(processes))
}

@Suite("SessionStop exactTUI")
struct SessionStopExactTUITests {
    private func exact(_ processes: [CodexTerminals.Proc]?, hints: CodexTerminals.JumpHints = .init(),
                       id: String = thread) -> CodexTerminals.ExactTUI {
        CodexTerminals.exactTUI(threadID: id, hints: hints, sources: codexProcessFixture(processes))
    }

    @Test("a TUI whose argv names the thread is the one, in either letter case")
    func argvNamesIt() {
        let p = tui(10)
        #expect(exact([p]) == .one(p))
        #expect(exact([p], id: thread.uppercased()) == .one(p))
    }

    @Test("a TUI that holds the thread's rollout open is the one, whatever its argv")
    func rolloutHeld() {
        let p = tui(10, argv: ["codex"], files: [rollout(thread)])
        #expect(exact([p]) == .one(p))
    }

    @Test("a TUI beside unrelated ones is still the one")
    func amongOthers() {
        let mine = tui(10)
        let bystander = tui(11, tty: "ttys006", argv: ["codex", "resume", other])
        let plain = tui(12, tty: "ttys007", argv: ["codex"])
        #expect(exact([bystander, mine, plain]) == .one(mine))
    }

    @Test("a guess by directory or start time is not exact", arguments: [
        ("the lone TUI in the thread's directory", [tui(10, argv: ["codex"])]),
        ("a TUI that started when the thread was created", [tui(10, start: CodexTerminals.creationTime(ofThread: thread)!, argv: ["codex"])]),
        ("only TUIs that name another thread", [tui(10, argv: ["codex", "resume", other])]),
        ("no process at all", []),
    ] as [(String, [CodexTerminals.Proc])])
    func notExact(_ name: String, _ processes: [CodexTerminals.Proc]) {
        #expect(exact(processes) == .none, Comment(rawValue: name))
    }

    @Test("two TUIs that name the thread are many, and neither is chosen")
    func many() {
        #expect(exact([tui(10), tui(11, tty: "ttys006")]) == .many)
        #expect(exact([tui(10), tui(11, tty: "ttys006", argv: ["codex"], files: [rollout(thread)])]) == .many)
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
        #expect(exact([tui(10, files: ["/Users/me/.codex/sessions/rollout-2026-unnamed.jsonl"])]) == .none)
    }

    @Test("its own rollout and unrelated files do not count against it")
    func ownFilesAreFine() {
        let p = tui(10, files: [rollout(thread), "/Users/me/.codex/log/codex.log", "/work/app/notes.jsonl",
                                "/Users/me/.codex/sessions/rollout-x.txt"])
        #expect(exact([p]) == .one(p))
    }

    @Test("an unreadable table is unreadable, not empty")
    func unreadable() {
        #expect(exact(nil) == .unreadable)
    }
}

@Suite("SessionStop Codex identity")
struct SessionStopCodexIdentityTests {
    private func resolved(_ r: StopRequest, _ processes: [CodexTerminals.Proc]?) -> StopResolution {
        SessionStop.resolve(r, sources: sources(processes))
    }

    @Test("the one exact claimant is the target, with its own start time")
    func exact() {
        let p = tui(10)
        #expect(resolved(request(), [p]) == .target(StopTarget(pid: 10, started: tuiStart)))
    }

    @Test("a bound row agrees with the TUI's pid and terminal")
    func bound() {
        let p = tui(10)
        let r = request(pin: p.identity, tuiBound: true, pid: 10, tty: "ttys005")
        #expect(resolved(r, [p]) == .target(StopTarget(pid: 10, started: tuiStart)))
    }

    @Test("refused, each alone", arguments: [
        ("no TUI at all", [] as [CodexTerminals.Proc], request()),
        ("the table could not be read", nil, request()),
        ("two claimants", [tui(10), tui(11, tty: "ttys006")], request()),
        ("a TUI named by argv that holds another thread's rollout", [tui(10, files: [rollout(other)])], request()),
        ("a TUI that moved on", [tui(10)], request(hints: .init(movedOn: [tui(10).identity]))),
        ("a TUI that is another row's pin", [tui(10)], request(hints: .init(occupied: [tui(10).identity]))),
        ("a pin that is another process", [tui(10)], request(pin: .init(pid: 77, started: tuiStart))),
        ("a pin with the same pid and another start", [tui(10)],
         request(pin: .init(pid: 10, started: tuiStart.addingTimeInterval(-60)))),
        ("a bound row on another terminal", [tui(10)], request(tuiBound: true, pid: 10, tty: "ttys009")),
        ("a bound row with no terminal", [tui(10)], request(tuiBound: true, pid: 10, tty: nil)),
        ("a bound row with another pid", [tui(10)], request(tuiBound: true, pid: 11, tty: "ttys005")),
        ("a request with no thread", [tui(10)], request(thread: nil)),
        ("a request with an empty thread", [tui(10)], request(thread: "")),
        ("the app-server naming the thread", [tui(10, argv: ["codex", "app-server", thread])], request()),
        ("the daemon naming the thread", [tui(10, argv: ["codex", "daemon", thread])], request()),
        ("a --listen process naming the thread", [tui(10, argv: ["codex", "--listen", "x", thread])], request()),
        ("a lone TUI in the directory", [tui(10, argv: ["codex"])], request()),
        ("a TUI that started when the thread was created",
         [tui(10, start: CodexTerminals.creationTime(ofThread: thread)!, argv: ["codex"])], request()),
    ] as [(String, [CodexTerminals.Proc]?, StopRequest)])
    func refused(_ name: String, _ processes: [CodexTerminals.Proc]?, _ r: StopRequest) {
        #expect(resolved(r, processes) == .refused(.unverified), Comment(rawValue: name))
    }

    @Test("the terminal is compared only for a bound row")
    func terminalOnlyWhenBound() {
        let p = tui(10)
        #expect(resolved(request(tuiBound: false, pid: 0, tty: "ttys009"), [p]) == .target(StopTarget(pid: 10, started: tuiStart)))
    }

    @Test("the daemon beside the real TUI never becomes the target")
    func daemonBesideTheTUI() {
        let daemon = tui(5, tty: "", argv: ["codex", "app-server", "--listen", "stdio://", thread])
        let real = tui(10)
        #expect(resolved(request(), [daemon, real]) == .target(StopTarget(pid: 10, started: tuiStart)))
        #expect(resolved(request(), [daemon]) == .refused(.unverified))
    }

    @Test("a Claude request never reads the Codex table, and a Codex request never reads one pid")
    func agentsAreSeparate() {
        var asked: [Int32] = []
        let src = StopSources(process: { asked.append($0); return nil }, codex: codexProcessFixture([tui(10)]))
        #expect(SessionStop.resolve(request(), sources: src) == .target(StopTarget(pid: 10, started: tuiStart)))
        #expect(asked.isEmpty)
        #expect(SessionStop.resolve(claudeRequest(), sources: src) == .refused(.unverified))
        #expect(asked == [4242])
    }
}

@Suite("SessionStop Codex end to end")
struct SessionStopCodexEndToEndTests {
    private func run(_ r: StopRequest, _ processes: [CodexTerminals.Proc]?, running: StopTarget?) -> (StopMachine, OutcomeLog) {
        let machine = StopMachine(running: running)
        let src = sources(processes)
        return (machine, machine.stop(r, resolve: { SessionStop.resolve($0, sources: src) }))
    }

    @Test("an exact claimant is signalled once and its exit is waited for")
    func signalled() {
        let p = tui(10)
        let (machine, log) = run(request(), [p], running: StopTarget(pid: 10, started: tuiStart))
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
        ("the daemon", [tui(10, tty: "", argv: ["codex", "daemon", thread])]),
        ("the app-server", [tui(10, argv: ["codex", "app-server", "--listen", "stdio://", thread])]),
    ] as [(String, [CodexTerminals.Proc]?)])
    func refusals(_ name: String, _ processes: [CodexTerminals.Proc]?) {
        let (machine, log) = run(request(), processes, running: StopTarget(pid: 10, started: tuiStart))
        #expect(log.only == .refused(.unverified), Comment(rawValue: name))
        #expect(machine.signals.isEmpty)
        #expect(machine.calls == ["resolve"])
    }

    @Test("a moved-on or occupied claimant is refused end to end")
    func hinted() {
        let p = tui(10)
        for hints in [CodexTerminals.JumpHints(movedOn: [p.identity]), CodexTerminals.JumpHints(occupied: [p.identity])] {
            let (machine, log) = run(request(hints: hints), [p], running: StopTarget(pid: 10, started: tuiStart))
            #expect(log.only == .refused(.unverified))
            #expect(machine.signals.isEmpty)
        }
    }

    @Test("the session turning busy after the table read stops it before the signal")
    func changedAfterResolve() {
        let machine = StopMachine(running: StopTarget(pid: 10, started: tuiStart))
        let src = sources([tui(10)])
        let log = machine.stop(request(), recheck: { false }, resolve: { SessionStop.resolve($0, sources: src) })
        #expect(log.only == .refused(.changed))
        #expect(machine.signals.isEmpty)
    }
}
