import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The stop engine on the Claude path and its preflight. Nothing here signals anything: the process
// table is a fixture, `signalTerm` records the pid it is given, and time moves only when a test
// runs the next scheduled step.

/// A scripted machine behind `SessionStopIO`: what is running, what a signal answers, and every call
/// in order. `after` stores the step; `runNextStep()` is the clock.
final class StopMachine {
    /// The process that is running, by pid and start time; nil when nothing is.
    var running: StopTarget?
    var resolution: StopResolution
    var termResult: SignalResult = .sent
    private(set) var signals: [Int32] = []
    private(set) var calls: [String] = []
    private(set) var delays: [TimeInterval] = []
    private(set) var rechecked: [StopTarget] = []
    private(set) var holds = 0
    private(set) var releases = 0
    private var pending: [() -> Void] = []

    init(running: StopTarget?, resolution: StopResolution? = nil) {
        self.running = running
        self.resolution = resolution ?? running.map { .target($0) } ?? .refused(.unverified)
    }

    var hasPendingStep: Bool { !pending.isEmpty }

    func runNextStep() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()()
    }

    func io(resolve: ((StopRequest) -> StopResolution)? = nil) -> SessionStopIO {
        SessionStopIO(
            resolve: { [self] request in
                calls.append("resolve")
                return resolve?(request) ?? resolution
            },
            signalTerm: { [self] target in
                calls.append("signal")
                signals.append(target.pid)
                return termResult
            },
            isSame: { [self] target in
                calls.append("isSame")
                return running == target
            },
            after: { [self] delay, work in
                calls.append("after")
                delays.append(delay)
                pending.append(work)
            })
    }

    /// Runs the stop with both thread hops direct, and collects every outcome.
    func stop(_ request: StopRequest, recheck: @escaping (StopTarget) -> Bool = { _ in true },
              resolve: ((StopRequest) -> StopResolution)? = nil) -> OutcomeLog {
        let log = OutcomeLog()
        SessionStop.stop(request, io: io(resolve: resolve), recheck: { [self] target in
            calls.append("recheck")
            rechecked.append(target)
            return recheck(target)
        }, offMain: { $0() }, onMain: { $0() }, hold: { [self] in
            holds += 1
            return { [self] in releases += 1 }
        }, completion: { log.outcomes.append($0) })
        return log
    }
}

final class OutcomeLog {
    var outcomes: [StopOutcome] = []
    var only: StopOutcome? { outcomes.count == 1 ? outcomes[0] : nil }
}

let recordedStart = Date(timeIntervalSince1970: 1_700_000_000.25)
let target4242 = StopTarget(pid: 4242, started: recordedStart, comm: "claude", tty: "ttys005")

func claudeRequest(pid: Int32 = 4242, start: Date? = recordedStart, tty: String? = "ttys005") -> StopRequest {
    StopRequest(sessionID: "019a-b", agent: .claude, pid: pid, pidStart: start, tty: tty, thread: nil, pin: nil,
                tuiBound: false, hints: CodexTerminals.JumpHints())
}

func claudeFacts(pid: Int32 = 4242, comm: String = "claude", started: Date = recordedStart, tty: String = "ttys005",
                 argv: [String]? = ["claude"]) -> ProcessFacts {
    ProcessFacts(pid: pid, comm: comm, started: started, tty: tty, argv: argv)
}

func stopSources(_ facts: ProcessFacts?) -> StopSources {
    StopSources(process: { $0 == facts?.pid ? facts : nil }, codex: codexProcessFixture([]))
}

/// Splits the `comm` and `args` columns of a `ps -o pid,comm,args` line the way a caller of
/// `AgentProcess` gets them: comm as one word, args as argv.
private func psShape(_ comm: String, _ args: String) -> (comm: String, argv: [String]) {
    (comm, args.split(separator: " ").map(String.init))
}

@Suite("SessionStop identity")
struct SessionStopIdentityTests {
    @Test("the process the hook recorded, running claude on the session's terminal, is the target")
    func verified() {
        let resolved = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts()))
        #expect(resolved == .target(target4242))
    }

    @Test("the target carries the kernel's start time, not the recorded one")
    func targetStartIsTheKernels() {
        let kernel = recordedStart.addingTimeInterval(0.4)
        let resolved = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts(started: kernel)))
        #expect(resolved == .target(StopTarget(pid: 4242, started: kernel, comm: "claude", tty: "ttys005")))
    }

    @Test("a terminal given with its /dev/ prefix is the same terminal")
    func ttyPrefix() {
        let resolved = SessionStop.resolve(claudeRequest(tty: "/dev/ttys005"), sources: stopSources(claudeFacts()))
        #expect(resolved == .target(target4242))
    }

    @Test("each mismatch alone refuses, so nothing is ever signalled", arguments: [
        ("a pid that now belongs to another process (gone)", claudeRequest(), nil as ProcessFacts?),
        ("a start time an hour off", claudeRequest(), claudeFacts(started: recordedStart.addingTimeInterval(3600))),
        ("a start time 2 s earlier", claudeRequest(), claudeFacts(started: recordedStart.addingTimeInterval(-2))),
        ("the same pid running zsh", claudeRequest(), claudeFacts(comm: "zsh", argv: ["-zsh"])),
        ("a shell whose argv mentions claude", claudeRequest(), claudeFacts(comm: "zsh", argv: ["claude"])),
        ("the right program on another terminal", claudeRequest(), claudeFacts(tty: "ttys009")),
        ("the right program with no terminal", claudeRequest(), claudeFacts(tty: "")),
        ("argv the kernel would not give", claudeRequest(), claudeFacts(argv: nil)),
        ("a facts record for another pid", claudeRequest(), claudeFacts(pid: 4243)),
        ("a request with no recorded start", claudeRequest(start: nil), claudeFacts()),
        ("a request with no terminal", claudeRequest(tty: nil), claudeFacts()),
        ("a request with an empty terminal", claudeRequest(tty: ""), claudeFacts(tty: "")),
        ("a request with no pid", claudeRequest(pid: 0), claudeFacts(pid: 0)),
        ("a negative pid", claudeRequest(pid: -1), claudeFacts(pid: -1)),
        ("pid 1", claudeRequest(pid: 1), claudeFacts(pid: 1)),
        ("two processes with no terminal", claudeRequest(tty: "??"), claudeFacts(tty: "??")),
        ("a terminal that is only a question mark", claudeRequest(tty: "?"), claudeFacts(tty: "?")),
        ("a terminal that is a dash", claudeRequest(tty: "-"), claudeFacts(tty: "-")),
    ] as [(String, StopRequest, ProcessFacts?)])
    func refused(_ name: String, _ request: StopRequest, _ facts: ProcessFacts?) {
        #expect(SessionStop.resolve(request, sources: stopSources(facts)) == .refused(.unverified), Comment(rawValue: name))
    }

    @Test("a start within the hook's rounding still verifies")
    func startTolerance() {
        let near = claudeFacts(started: recordedStart.addingTimeInterval(Liveness.startTolerance))
        #expect(SessionStop.resolve(claudeRequest(), sources: stopSources(near)) != .refused(.unverified))
        let far = claudeFacts(started: recordedStart.addingTimeInterval(Liveness.startTolerance + 0.5))
        #expect(SessionStop.resolve(claudeRequest(), sources: stopSources(far)) == .refused(.unverified))
    }

    @Test("Bellhop's own process is never a target")
    func ownProcess() {
        let own = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts()), ownPID: 4242)
        #expect(own == .refused(.unverified))
    }

    @Test("the target carries the command name and terminal the kernel showed")
    func targetCarriesTheKernelsReading() {
        let resolved = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts()))
        #expect(resolved == .target(StopTarget(pid: 4242, started: recordedStart, comm: "claude", tty: "ttys005")))
    }

    @Test("a terminal name is a real device name, or nothing", arguments: [
        ("ttys005", "ttys005"), ("/dev/ttys005", "ttys005"), ("ttys0", "ttys0"), ("ttyp3", "ttyp3"),
        ("", nil), ("?", nil), ("??", nil), ("-", nil), ("tty", nil), ("/dev/", nil), ("console", nil),
        ("ttys 5", nil), ("ttys/5", nil), ("ttys005\n", nil), ("/dev/null", nil),
    ] as [(String, String?)])
    func ttyNames(_ input: String, _ expected: String?) {
        #expect(SessionStop.ttyName(input) == expected)
    }

    @Test("an agent Bellhop does not stop is never a target")
    func otherAgents() {
        var request = claudeRequest()
        request.agent = .agy
        #expect(SessionStop.resolve(request, sources: stopSources(claudeFacts())) == .refused(.unverified))
        request.agent = AgentID(rawValue: "nonesuch")
        #expect(SessionStop.resolve(request, sources: stopSources(claudeFacts())) == .refused(.unverified))
    }
}

@Suite("SessionStop program names")
struct SessionStopProgramTests {
    // The shapes `ps -o pid,comm,args -p <pid>` prints, written from what the hook and
    // CodexTerminals already parse; real output from the owner's machine is an owner check.
    @Test("Claude Code, native or under a runtime, is recognised", arguments: [
        psShape("claude", "claude"),
        psShape("claude", "claude --resume 019a-b"),
        psShape("claude", "claude --model opus --resume 019a-b"),
        psShape("2.1.5", "/Users/me/.local/share/claude/versions/2.1.5 --resume 019a-b"),
        psShape("claude", "/Users/me/.local/bin/claude"),
        psShape("node", "node /Users/me/.nvm/versions/node/v22.1.0/bin/claude"),
        psShape("node", "/opt/homebrew/bin/node /opt/homebrew/bin/claude --resume 019a-b"),
        psShape("node", "node --no-warnings /Users/me/lib/node_modules/@anthropic-ai/claude-code/cli.js"),
        psShape("bun", "bun /Users/me/.bun/install/global/node_modules/@anthropic-ai/claude-code/cli.js"),
    ])
    func claude(_ shape: (comm: String, argv: [String])) {
        #expect(AgentProcess.isClaude(comm: shape.comm, argv: shape.argv))
        #expect(AgentProcess.matches(agent: .claude, comm: shape.comm, argv: shape.argv))
    }

    @Test("anything else is not an interactive Claude Code session", arguments: [
        psShape("zsh", "-zsh"),
        psShape("zsh", "claude"),
        psShape("bash", "bash -c claude"),
        psShape("csh", "csh -c claude"),
        psShape("nu", "claude"),
        psShape("vim", "vim claude-notes.md"),
        psShape("grep", "grep claude-code notes.txt"),
        psShape("tail", "tail -f /logs/claude-code/x.log"),
        psShape("less", "less /Users/me/.local/share/claude/versions/2.1.5"),
        psShape("node", "node /Users/me/app/server.js"),
        psShape("node", "node server.js --name claude"),
        psShape("node", "node a.js b.js /Users/me/bin/claude"),
        psShape("node", "node server.js /Users/me/claude"),
        psShape("node", "node server.js /Users/me/bin/claude"),
        psShape("bun", "bun run claude"),
        psShape("node", "node /x/@anthropic-ai/claude-code/other.js"),
        psShape("node", "node /x/@anthropic-ai/claude-code/sub/cli.js"),
        psShape("node", "node /x/claude-code/cli.js"),
        psShape("node", "node /x/@other/claude-code/cli.js"),
        psShape("node", "bun /x/bin/claude"),
        psShape("node", "node"),
        psShape("2.1.5", "claude --resume 019a-b"),
        psShape("2.1.5", "/Users/me/versions/2.1.5 --resume 019a-b"),
        psShape("2.1.5", "/Users/claude/versions/tool"),
        psShape("2.1.5", "/Users/me/.local/share/claude/versions/2.1.5/helper"),
        psShape("versions", "/Users/me/.local/share/claude/versions"),
        psShape("helper", "/Users/me/.local/share/claude/versions/2.1.5/helper"),
        psShape("Claude", "/Applications/Claude.app/Contents/MacOS/Claude"),
        psShape("claude", "claude mcp serve"),
        psShape("claude", "claude doctor"),
        psShape("claude", "claude update"),
        psShape("claude", "claude install"),
        psShape("claude", "claude config list"),
        psShape("claude", "claude setup-token"),
        psShape("claude", "claude -p hello"),
        psShape("claude", "claude --print hello"),
        psShape("claude", "claude --print=hello"),
        psShape("2.1.5", "/Users/me/.local/share/claude/versions/2.1.5 mcp serve"),
        psShape("node", "node /x/bin/claude mcp serve"),
        psShape("node", "/opt/homebrew/bin/node /opt/homebrew/bin/claude doctor"),
        psShape("node", "node /x/node_modules/@anthropic-ai/claude-code/cli.js -p hi"),
        psShape("codex", "codex resume 019a-b"),
        psShape("", ""),
    ])
    func notClaude(_ shape: (comm: String, argv: [String])) {
        #expect(!AgentProcess.isClaude(comm: shape.comm, argv: shape.argv))
        #expect(!AgentProcess.matches(agent: .claude, comm: shape.comm, argv: shape.argv))
    }

    @Test("a Codex TUI is recognised and everything else the codex command does is not", arguments: [
        (psShape("codex", "codex"), true),
        (psShape("codex", "codex resume 019a-b"), true),
        (psShape("codex", "/opt/homebrew/bin/codex fork 019a-b"), true),
        (psShape("codex", "codex -C /work/app resume 019a-b"), true),
        (psShape("codex", "codex app-server"), false),
        (psShape("codex", "codex app-server --listen unix://"), false),
        (psShape("codex", "codex daemon start"), false),
        (psShape("codex", "codex --listen stdio://"), false),
        (psShape("codex", "codex exec resume 019a-b"), false),
        (psShape("codex", "codex exec hello"), false),
        (psShape("codex", "codex e hello"), false),
        (psShape("codex", "codex review"), false),
        (psShape("codex", "codex mcp list"), false),
        (psShape("codex", "codex mcp-server"), false),
        (psShape("codex", "codex proto"), false),
        (psShape("codex", "codex sandbox macos ls"), false),
        (psShape("codex", "codex apply"), false),
        (psShape("codex", "codex login"), false),
        (psShape("codex", "codex logout"), false),
        (psShape("codex", "codex cloud"), false),
        (psShape("codex", "codex completion zsh"), false),
        (psShape("node", "node codex.js"), false),
        (psShape("codex", "node codex"), false),
        (psShape("codex", "bash"), false),
        (psShape("claude", "claude"), false),
        (psShape("codex", ""), false),
    ] as [((comm: String, argv: [String]), Bool)])
    func codex(_ shape: (comm: String, argv: [String]), _ expected: Bool) {
        #expect(AgentProcess.matches(agent: .codex, comm: shape.comm, argv: shape.argv) == expected)
    }

    @Test("an agent with no arm never matches")
    func noArm() {
        #expect(!AgentProcess.matches(agent: .agy, comm: "claude", argv: ["claude"]))
        #expect(!AgentProcess.matches(agent: AgentID(rawValue: "x"), comm: "codex", argv: ["codex"]))
    }
}

@Suite("SessionStop sequence")
struct SessionStopSequenceTests {
    @Test("one signal to the one pid, then the poll sees it gone: exited")
    func exits() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        #expect(machine.signals == [4242])
        #expect(log.outcomes.isEmpty, "the outcome waits for the process to go")
        #expect(machine.hasPendingStep)
        machine.running = nil
        machine.runNextStep()
        #expect(log.only == .exited)
        #expect(machine.signals == [4242])
        #expect(!machine.hasPendingStep)
    }

    @Test("the order is resolve, recheck, identity again, signal, then wait")
    func order() {
        let machine = StopMachine(running: target4242)
        _ = machine.stop(claudeRequest())
        #expect(machine.calls == ["resolve", "recheck", "isSame", "signal", "after"])
        #expect(machine.delays == [SessionStop.pollInterval])
    }

    @Test("it exits only after some polls: no outcome early, none twice")
    func exitsLate() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        for _ in 0..<5 {
            machine.runNextStep()
            #expect(log.outcomes.isEmpty)
        }
        machine.running = nil
        machine.runNextStep()
        #expect(log.only == .exited)
        machine.runNextStep()
        #expect(log.outcomes == [.exited])
        #expect(machine.signals == [4242])
    }

    @Test("a pid reused by another process (same pid, other start) counts as exited")
    func reusedPid() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        machine.running = StopTarget(pid: 4242, started: recordedStart.addingTimeInterval(500))
        machine.runNextStep()
        #expect(log.only == .exited)
        #expect(machine.signals == [4242])
    }

    @Test("a process that never exits is reported at 8 s, with one signal and nothing after")
    func didNotExit() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        let steps = Int((SessionStop.exitTimeout / SessionStop.pollInterval).rounded())
        #expect(steps == 32)
        for _ in 1..<steps {
            machine.runNextStep()
            #expect(log.outcomes.isEmpty)
        }
        #expect(machine.hasPendingStep)
        machine.runNextStep()
        #expect(log.only == .didNotExit)
        #expect(machine.signals == [4242], "no second signal, no escalation")
        #expect(!machine.hasPendingStep, "nothing is scheduled after the deadline")
        #expect(machine.delays.count == steps)
        #expect(machine.delays.allSatisfy { $0 == SessionStop.pollInterval })
        #expect(machine.delays.reduce(0, +) == SessionStop.exitTimeout)
        machine.runNextStep()
        #expect(log.outcomes == [.didNotExit])
        #expect(machine.signals == [4242])
    }

    @Test("a process that exits exactly on the last poll is exited, not didNotExit")
    func exitsOnTheLastPoll() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        for _ in 1..<32 { machine.runNextStep() }
        machine.running = nil
        machine.runNextStep()
        #expect(log.only == .exited)
    }

    @Test("gone at the signal (no such process): alreadyGone, one call, no wait")
    func goneAtTheSignal() {
        let machine = StopMachine(running: target4242)
        machine.termResult = .gone
        let log = machine.stop(claudeRequest())
        #expect(log.only == .alreadyGone)
        #expect(machine.signals == [4242])
        #expect(!machine.hasPendingStep)
    }

    @Test("gone between the table read and the signal: no signal at all, alreadyGone")
    func goneBeforeTheSignal() {
        let machine = StopMachine(running: nil, resolution: .target(target4242))
        let log = machine.stop(claudeRequest())
        #expect(log.only == .alreadyGone)
        #expect(machine.signals.isEmpty)
        #expect(machine.calls == ["resolve", "recheck", "isSame"])
    }

    @Test("a pid reused between the read and the signal is not signalled")
    func reusedBeforeTheSignal() {
        let machine = StopMachine(running: StopTarget(pid: 4242, started: recordedStart.addingTimeInterval(90)),
                                  resolution: .target(target4242))
        let log = machine.stop(claudeRequest())
        #expect(log.only == .alreadyGone)
        #expect(machine.signals.isEmpty)
    }

    @Test("permission denied: denied, nothing more, no wait")
    func denied() {
        let machine = StopMachine(running: target4242)
        machine.termResult = .denied
        let log = machine.stop(claudeRequest())
        #expect(log.only == .denied)
        #expect(machine.signals == [4242])
        #expect(!machine.hasPendingStep)
    }

    @Test("an unverified process is refused before anything is looked at again or signalled")
    func unverified() {
        let machine = StopMachine(running: target4242, resolution: .refused(.unverified))
        let log = machine.stop(claudeRequest())
        #expect(log.only == .refused(.unverified))
        #expect(machine.signals.isEmpty)
        #expect(machine.calls == ["resolve"])
    }

    @Test("the session changed before the signal: refused changed, nothing signalled")
    func changed() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest(), recheck: { _ in false })
        #expect(log.only == .refused(.changed))
        #expect(machine.signals.isEmpty)
        #expect(machine.calls == ["resolve", "recheck"], "the identity is not even read again")
    }

    @Test("the recheck runs after the table is read, not before")
    func recheckAfterResolve() {
        let machine = StopMachine(running: target4242)
        _ = machine.stop(claudeRequest(), recheck: { _ in
            machine.calls.first == "resolve"
        })
        #expect(machine.signals == [4242])
    }

    @Test("end to end with the real identity check: a reused pid running another program is never signalled")
    func endToEndRefusal() {
        let machine = StopMachine(running: target4242)
        let sources = stopSources(claudeFacts(comm: "zsh", argv: ["-zsh"]))
        let log = machine.stop(claudeRequest(), resolve: { SessionStop.resolve($0, sources: sources) })
        #expect(log.only == .refused(.unverified))
        #expect(machine.signals.isEmpty)
    }

    @Test("end to end with the real identity check: a verified session is signalled once")
    func endToEndSend() {
        let machine = StopMachine(running: target4242)
        let sources = stopSources(claudeFacts())
        let log = machine.stop(claudeRequest(), resolve: { SessionStop.resolve($0, sources: sources) })
        #expect(log.outcomes.isEmpty)
        #expect(machine.signals == [4242])
    }

    @Test("the recheck is given the resolved process, and the app is held awake from the click to the outcome")
    func recheckGetsTheTargetAndTheHoldIsReleased() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        #expect(machine.rechecked == [target4242])
        #expect(machine.holds == 1 && machine.releases == 0, "held while it waits for the exit")
        machine.running = nil
        machine.runNextStep()
        #expect(log.only == .exited)
        #expect(machine.releases == 1)
    }

    @Test("the hold is released on every other way out, once", arguments: [0, 1, 2, 3, 4])
    func holdReleased(_ way: Int) {
        let machine = StopMachine(running: target4242)
        var recheck = true
        switch way {
        case 0: machine.resolution = .refused(.unverified)
        case 1: recheck = false
        case 2: machine.running = nil
        case 3: machine.termResult = .denied
        default: machine.termResult = .gone
        }
        let log = machine.stop(claudeRequest(), recheck: { _ in recheck })
        #expect(log.outcomes.count == 1)
        #expect(machine.holds == 1 && machine.releases == 1)
    }

    @Test("a stop that never exits releases the hold at the deadline")
    func holdReleasedAtTheDeadline() {
        let machine = StopMachine(running: target4242)
        let log = machine.stop(claudeRequest())
        for _ in 0..<32 { machine.runNextStep() }
        #expect(log.only == .didNotExit)
        #expect(machine.releases == 1)
    }

    @Test("the real hold begins and ends an activity")
    func realHold() {
        let end = SessionStop.holdAwake()
        end()
    }

    @Test("the one termination request takes the verified target and no signal number, and the live value builds")
    func theSeamTakesOnlyAPid() {
        let signature: @Sendable (StopTarget) -> SignalResult = SessionStopIO.live.signalTerm
        _ = signature
    }
}

@Suite("SessionStop preflight")
struct SessionStopPreflightTests {
    private final class Probes {
        var automation: OSStatus = noErr
        var binary: URL? = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        private(set) var binaryAsked = 0
        private(set) var automationAsked = 0
        var io: StopPreflightIO {
            StopPreflightIO(codexBinary: { [self] in binaryAsked += 1; return binary },
                            automationStatus: { [self] in automationAsked += 1; return automation })
        }
    }

    private func row(_ id: String = "019a-b", agent: String = "claude") -> AgentSession {
        var s = AgentSession(id: id, at: t0)
        s.agent = agent
        return s
    }

    @Test("a valid Claude session passes without a codex binary")
    func claudePasses() {
        let probes = Probes()
        probes.binary = nil
        #expect(SessionStop.preflight(session: row(), io: probes.io) == nil)
        #expect(probes.binaryAsked == 0)
    }

    @Test("a valid Codex session with a binary passes")
    func codexPasses() {
        let probes = Probes()
        #expect(SessionStop.preflight(session: row(agent: "codex"), io: probes.io) == nil)
    }

    @Test("a bad session id is refused, and nothing else is asked", arguments: ["", "-a", "--cd", "../x", "a b", "０１２", "id;rm"])
    func badID(_ id: String) {
        let probes = Probes()
        #expect(SessionStop.preflight(session: row(id), io: probes.io) == .invalidSessionID)
        #expect(probes.automationAsked == 0 && probes.binaryAsked == 0)
    }

    @Test("Codex with no codex binary is refused")
    func noBinary() {
        let probes = Probes()
        probes.binary = nil
        #expect(SessionStop.preflight(session: row(agent: "codex"), io: probes.io) == .codexCommandMissing)
        #expect(probes.automationAsked == 0)
    }

    @Test("Automation already denied for Terminal is refused, for both agents")
    func automationDenied() {
        for agent in ["claude", "codex"] {
            let probes = Probes()
            probes.automation = SessionStop.automationDeniedStatus
            #expect(SessionStop.preflight(session: row(agent: agent), io: probes.io) == .automationDenied)
        }
        #expect(SessionStop.automationDeniedStatus == -1743)
    }

    @Test("not yet asked, Terminal not running and any other status pass: the system asks at resume time", arguments: [
        noErr, -1744, -600, -50, 1,
    ] as [OSStatus])
    func passingStatuses(_ status: OSStatus) {
        let probes = Probes()
        probes.automation = status
        #expect(SessionStop.preflight(session: row(), io: probes.io) == nil)
    }

    @Test("an agent Bellhop cannot resume is refused")
    func unsupportedAgent() {
        let probes = Probes()
        #expect(SessionStop.preflight(session: row(agent: "agy"), io: probes.io) == .resumeUnsupported)
        #expect(SessionStop.preflight(session: row(agent: "nonesuch"), io: probes.io) == .resumeUnsupported)
    }

    @Test("a bad id wins over a denied Automation")
    func order() {
        let probes = Probes()
        probes.automation = SessionStop.automationDeniedStatus
        #expect(SessionStop.preflight(session: row("-a"), io: probes.io) == .invalidSessionID)
    }
}

/// A kernel record built by hand, so a decision can be asked about any process without reading or
/// signalling one.
private func fakeInfo(pid: Int32 = 4242, start: Date = recordedStart, comm: String = "claude", state: Int32 = SRUN,
                      uid: uid_t = getuid(), dev: dev_t = -1) -> kinfo_proc {
    var info = kinfo_proc()
    info.kp_proc.p_pid = pid
    info.kp_proc.p_stat = CChar(state)
    let whole = start.timeIntervalSince1970.rounded(.down)
    info.kp_proc.p_starttime = timeval(tv_sec: Int(whole), tv_usec: Int32((start.timeIntervalSince1970 - whole) * 1_000_000))
    withUnsafeMutableBytes(of: &info.kp_proc.p_comm) { bytes in
        for (i, byte) in comm.utf8.prefix(16).enumerated() { bytes[i] = byte }
    }
    info.kp_eproc.e_ucred.cr_uid = uid
    info.kp_eproc.e_tdev = dev
    return info
}

private func isGone(_ lookup: SessionStop.KernelLookup) -> Bool {
    if case .gone = lookup { return true }
    return false
}

private func isFound(_ lookup: SessionStop.KernelLookup) -> Bool {
    if case .found = lookup { return true }
    return false
}

@Suite("SessionStop machine")
struct SessionStopMachineTests {
    private let named = StopTarget(pid: 4242, started: recordedStart, comm: "claude", tty: "")

    private func decide(_ target: StopTarget, _ lookup: SessionStop.KernelLookup, own: Int32 = 1) -> SessionStop.SignalDecision {
        SessionStop.decide(target, read: { _ in lookup }, own: own)
    }

    @Test("only an ordinary other process may be signalled", arguments: [
        (Int32(2), true), (4242, true), (Int32.max, true), (1, false), (0, false), (-1, false), (-4242, false),
        (Int32.min, false),
    ] as [(Int32, Bool)])
    func mayTerm(_ pid: Int32, _ allowed: Bool) {
        #expect(SessionStop.mayTerm(pid, own: 99) == allowed)
        #expect(!SessionStop.mayTerm(99, own: 99), "Bellhop itself")
        #expect(!SessionStop.mayTerm(getpid()), "the default own pid is this process")
    }

    @Test("the last look refuses pids 0, 1, a negative one and Bellhop's own without reading anything",
          arguments: [Int32(0), 1, -1, -7, 99])
    func refusedPids(_ pid: Int32) {
        var reads = 0
        let decision = SessionStop.decide(StopTarget(pid: pid, started: recordedStart), read: { _ in
            reads += 1
            return .found(fakeInfo(pid: pid))
        }, own: 99)
        #expect(decision == .refuse)
        #expect(reads == 0)
        #expect(SessionStop.decide(StopTarget(pid: getpid(), started: recordedStart), read: { _ in
            reads += 1
            return .found(fakeInfo(pid: getpid()))
        }) == .refuse, "this very process")
        #expect(reads == 0)
    }

    @Test("the last look says send only for the same process")
    func decideSame() {
        #expect(decide(named, .found(fakeInfo())) == .send)
        #expect(decide(StopTarget(pid: 4242, started: recordedStart), .found(fakeInfo(comm: "anything"))) == .send,
                "a target with no command name or terminal on record is matched on pid and start")
        #expect(decide(named, .found(fakeInfo(start: recordedStart.addingTimeInterval(0.0005)))) == .send)
    }

    @Test("a reused pid, an exited process and a zombie are gone, and nothing is sent")
    func decideGone() {
        #expect(decide(named, .gone) == .gone)
        #expect(decide(named, .found(fakeInfo(start: recordedStart.addingTimeInterval(0.002)))) == .gone)
        #expect(decide(named, .found(fakeInfo(start: recordedStart.addingTimeInterval(500)))) == .gone)
        #expect(decide(named, .found(fakeInfo(state: SZOMB))) == .gone)
    }

    @Test("what cannot be told to be the target is refused: a failed read, another command, terminal or owner")
    func decideRefused() {
        #expect(decide(named, .failed) == .refuse)
        #expect(decide(named, .found(fakeInfo(comm: "zsh"))) == .refuse)
        #expect(decide(StopTarget(pid: 4242, started: recordedStart, comm: "claude", tty: "ttys005"),
                       .found(fakeInfo(dev: -1))) == .refuse)
        #expect(decide(named, .found(fakeInfo(uid: getuid() &+ 1))) == .refuse)
    }

    @Test("the poll reads a process as gone only when it certainly is")
    func isSame() {
        func same(_ lookup: SessionStop.KernelLookup) -> Bool { SessionStop.liveIsSame(named, read: { _ in lookup }) }
        #expect(same(.found(fakeInfo())))
        #expect(!same(.gone))
        #expect(!same(.found(fakeInfo(state: SZOMB))))
        #expect(!same(.found(fakeInfo(start: recordedStart.addingTimeInterval(9)))), "a reused pid")
        #expect(same(.failed), "a failed read keeps the wait going and never resumes")
        #expect(same(.found(fakeInfo(comm: "zsh"))), "another command is not an exit either")
    }

    @Test("the process facts need one process, owned by the user, unchanged while argv was read")
    func facts() throws {
        let argv = ["claude", "--resume", "x"]
        func read(_ lookups: [SessionStop.KernelLookup]) -> ProcessFacts? {
            var queue = lookups
            return SessionStop.liveFacts(of: 4242, read: { _ in queue.isEmpty ? .gone : queue.removeFirst() },
                                         arguments: { _ in argv })
        }
        let ok = try #require(read([.found(fakeInfo()), .found(fakeInfo())]))
        #expect(ok.pid == 4242 && ok.comm == "claude" && ok.started == recordedStart && ok.argv == argv)
        #expect(ok.tty == "", "no terminal device")
        #expect(read([.gone]) == nil)
        #expect(read([.failed]) == nil)
        #expect(read([.found(fakeInfo(state: SZOMB)), .found(fakeInfo())]) == nil, "a zombie")
        #expect(read([.found(fakeInfo(uid: getuid() &+ 1)), .found(fakeInfo())]) == nil, "another user's process")
        #expect(read([.found(fakeInfo()), .gone]) == nil, "gone while argv was read")
        #expect(read([.found(fakeInfo()), .failed]) == nil)
        #expect(read([.found(fakeInfo()), .found(fakeInfo(start: recordedStart.addingTimeInterval(1)))]) == nil,
                "another process under the same pid")
        #expect(read([.found(fakeInfo()), .found(fakeInfo(comm: "zsh"))]) == nil, "replaced while argv was read")
        let hidden = SessionStop.liveFacts(of: 4242, read: { _ in .found(fakeInfo()) }, arguments: { _ in nil })
        #expect(hidden?.argv == nil, "argv the kernel would not give stays unknown")
    }

    @Test("the kernel read of a pid that cannot be a process says gone, and of this process says found")
    func readsTheKernel() {
        #expect(isGone(SessionStop.readKernel(0)))
        #expect(isGone(SessionStop.readKernel(-1)))
        #expect(isGone(SessionStop.readKernel(Int32.max)))
        #expect(isFound(SessionStop.readKernel(getpid())))
    }

    @Test("this process's own facts read back: its pid, a name, and a start in the past")
    func ownFacts() throws {
        let facts = try #require(SessionStop.liveFacts(of: getpid()))
        #expect(facts.pid == getpid())
        #expect(!facts.comm.isEmpty)
        #expect(facts.started < Date() && facts.started > Date(timeIntervalSinceNow: -86_400 * 365))
        let own = StopTarget(pid: getpid(), started: facts.started, comm: facts.comm, tty: facts.tty)
        #expect(SessionStop.liveIsSame(own))
        #expect(!SessionStop.liveIsSame(StopTarget(pid: getpid(), started: facts.started.addingTimeInterval(60))))
        #expect(!SessionStop.liveIsSame(StopTarget(pid: Int32.max, started: facts.started)))
        #expect(SessionStop.liveFacts(of: Int32.max) == nil)
        #expect(SessionStop.liveFacts(of: 0) == nil)
    }
}
