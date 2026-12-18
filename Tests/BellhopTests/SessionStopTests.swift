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
    private(set) var logs: [String] = []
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
              resolve: ((StopRequest) -> StopResolution)? = nil,
              onMain: @escaping (@escaping () -> Void) -> Void = { $0() }) -> OutcomeLog {
        let log = OutcomeLog()
        SessionStop.stop(request, io: io(resolve: resolve), recheck: { [self] target in
            calls.append("recheck")
            rechecked.append(target)
            return recheck(target)
        }, offMain: { $0() }, onMain: onMain, hold: { [self] in
            holds += 1
            return { [self] in releases += 1 }
        }, log: { [self] in logs.append($0) }, completion: { log.outcomes.append($0) })
        return log
    }
}

final class OutcomeLog {
    var outcomes: [StopOutcome] = []
    var only: StopOutcome? { outcomes.count == 1 ? outcomes[0] : nil }
}

let recordedStart = Date(timeIntervalSince1970: 1_700_000_000.25)
// Names only, read from a real machine: a native Claude Code session's kernel process name is its version
// string, its resolved path is `.../claude/versions/<version>`, argv[0] is `claude` and its terminal is a
// real `ttysNNN`. The helpers it starts keep the version name with another argv[0] and no terminal.
let nativePath = "/Users/me/.local/share/claude/versions/2.1.339"
let target4242 = StopTarget(pid: 4242, started: recordedStart, comm: "2.1.339", tty: "ttys005", path: nativePath, proof: .claude)

func claudeRequest(pid: Int32 = 4242, start: Date? = recordedStart, tty: String? = "ttys005",
                   entrypoint: String? = nil) -> StopRequest {
    StopRequest(sessionID: "019a-b", agent: .claude, pid: pid, pidStart: start, tty: tty, thread: nil, pin: nil,
                tuiBound: false, hints: CodexTerminals.JumpHints(), entrypoint: entrypoint)
}

func claudeFacts(pid: Int32 = 4242, comm: String = "2.1.339", path: String = nativePath, started: Date = recordedStart,
                 tty: String = "ttys005", argv: [String]? = ["claude"]) -> ProcessFacts {
    ProcessFacts(pid: pid, comm: comm, path: path, started: started, tty: tty, argv: argv)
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
        #expect(resolved == .target(StopTarget(pid: 4242, started: kernel, comm: "2.1.339", tty: "ttys005", path: nativePath, proof: .claude)))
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
        ("the same pid running zsh", claudeRequest(), claudeFacts(comm: "zsh", path: "/bin/zsh", argv: ["-zsh"])),
        ("a shell whose argv mentions claude", claudeRequest(), claudeFacts(comm: "zsh", path: "/bin/zsh", argv: ["claude"])),
        ("a helper that carries the version name with another argv[0]", claudeRequest(),
         claudeFacts(argv: ["ugrep", "-r", "needle"])),
        ("a process whose only evidence is the version name", claudeRequest(), claudeFacts(path: "/usr/bin/ugrep")),
        ("a kernel that would not name the executable", claudeRequest(), claudeFacts(path: "")),
        ("the native binary with no terminal", claudeRequest(), claudeFacts(tty: "")),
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

    @Test("a recorded entry point other than the terminal program is never stopped; an unrecorded one is allowed", arguments: [
        (nil as String?, true), ("cli", true), ("sdk-cli", false), ("claude-vscode", false), ("sdk-ts", false), ("", false),
        ("CLI", false), ("cli ", false),
    ] as [(String?, Bool)])
    func entrypoint(_ value: String?, _ allowed: Bool) {
        let resolved = SessionStop.resolve(claudeRequest(entrypoint: value), sources: stopSources(claudeFacts()))
        #expect((resolved == .target(target4242)) == allowed)
        if !allowed { #expect(resolved == .refused(.unverified)) }
    }

    @Test("Bellhop's own process is never a target")
    func ownProcess() {
        let own = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts()), ownPID: 4242)
        #expect(own == .refused(.unverified))
    }

    @Test("the target carries the command name and terminal the kernel showed")
    func targetCarriesTheKernelsReading() {
        let resolved = SessionStop.resolve(claudeRequest(), sources: stopSources(claudeFacts()))
        #expect(resolved == .target(StopTarget(pid: 4242, started: recordedStart, comm: "2.1.339", tty: "ttys005", path: nativePath, proof: .claude)))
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

/// One running process as the matcher sees it.
struct ProcShape: Sendable, CustomTestStringConvertible {
    var comm: String
    var path: String
    var argv: [String]
    var tty: String
    var testDescription: String { "\(comm) \(path) \(argv) \(tty)" }
}

private func proc(_ comm: String, _ path: String, _ args: String, tty: String = "ttys004") -> ProcShape {
    ProcShape(comm: comm, path: path, argv: args.split(separator: " ").map(String.init), tty: tty)
}

private let nativeSession = "/Users/me/.local/share/claude/versions/"
private let cask = "/opt/homebrew/Caskroom/codex/0.178.0/bin/codex"

@Suite("SessionStop program names")
struct SessionStopProgramTests {
    // Names only. The native Claude shapes and the Codex shared host were read from a real machine; a Node
    // or Bun install of Claude Code and a live Codex TUI were not available, so those rows are the
    // documented shapes and unverified.
    @Test("Claude Code is recognised by its resolved path, whatever name the kernel shows", arguments: [
        proc("2.1.339", nativeSession + "2.1.339", "claude"),
        proc("2.1.345", nativeSession + "2.1.345", "claude --resume 019a-b"),
        proc("2.1.337", nativeSession + "2.1.337", "claude --model opus --resume 019a-b"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --model doctor"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -r mcp"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --effort high --verbose"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -c"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --continue"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -n my-project"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -cd"),
        proc("node", "/opt/homebrew/bin/node", "node /opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"),
        proc("node", "/opt/homebrew/Cellar/node/22.1.0/bin/node", "node /Users/me/.nvm/versions/node/v22/bin/claude --resume x"),
        proc("bun", "/Users/me/.bun/bin/bun", "bun /Users/me/.bun/install/global/node_modules/@anthropic-ai/claude-code/cli.js"),
        proc("node", "/opt/homebrew/bin/node", "claude"),
    ])
    func claude(_ p: ProcShape) {
        #expect(AgentProcess.isClaude(comm: p.comm, path: p.path, argv: p.argv, tty: p.tty))
        #expect(AgentProcess.matches(agent: .claude, comm: p.comm, path: p.path, argv: p.argv, tty: p.tty))
    }

    @Test("anything else is not an interactive Claude Code session", arguments: [
        // A helper the native binary starts: the same version name and path, another argv[0], no terminal.
        proc("2.1.339", nativeSession + "2.1.339", "ugrep -r needle", tty: "??"),
        proc("2.1.339", nativeSession + "2.1.339", "ugrep -r needle"),
        proc("2.1.339", "/opt/homebrew/bin/ugrep", "ugrep -r needle", tty: "??"),
        proc("2.1.339", "/usr/bin/ugrep", "claude"),
        proc("2.1.339", "", "claude"),
        proc("2.1.339", nativeSession + "2.1.339", "claude", tty: "??"),
        proc("2.1.339", nativeSession + "2.1.339", "claude", tty: ""),
        proc("2.1.339", nativeSession + "2.1.339", "claude", tty: "-"),
        proc("2.1.339", nativeSession + "2.1.339/helper", "claude"),
        proc("2.1.339", "/Users/me/.local/share/claude/versions", "claude"),
        proc("2.1.339", "/Users/me/versions/2.1.339", "claude"),
        proc("2.1.339", "/Users/me/.local/bin/claude", "claude"),
        proc("zsh", "/bin/zsh", "claude"),
        proc("zsh", "/bin/zsh", "-zsh"),
        proc("2.1.339", "/bin/zsh", "claude"),
        proc("zsh", nativeSession + "2.1.339", "claude"),
        proc("csh", "/bin/csh", "csh -c claude"),
        proc("nu", "/opt/homebrew/bin/nu", "claude"),
        proc("vim", "/usr/bin/vim", "vim claude-notes.md"),
        proc("node", "/opt/homebrew/bin/node", "node /Users/me/app/server.js"),
        proc("node", "/opt/homebrew/bin/node", "node server.js --name claude"),
        proc("node", "/opt/homebrew/bin/node", "node server.js /Users/me/claude"),
        proc("node", "/opt/homebrew/bin/node", "node server.js /Users/me/bin/claude"),
        proc("bun", "/Users/me/.bun/bin/bun", "bun run claude"),
        proc("node", "/opt/homebrew/bin/node", "node /x/@anthropic-ai/claude-code/other.js"),
        proc("node", "/opt/homebrew/bin/node", "node /x/@anthropic-ai/claude-code/sub/cli.js"),
        proc("node", "/opt/homebrew/bin/node", "node /x/claude-code/cli.js"),
        proc("node", "/opt/homebrew/bin/node", "node /x/@other/claude-code/cli.js"),
        proc("node", "/opt/homebrew/bin/node", "bun /x/bin/claude"),
        proc("node", "/opt/homebrew/bin/node", "node"),
        proc("node", "/opt/homebrew/bin/node", "claude", tty: "??"),
        proc("node", "/bin/zsh", "claude"),
        proc("Claude", "/Applications/Claude.app/Contents/MacOS/Claude", "Claude"),
        proc("2.1.339", nativeSession + "2.1.339", "claude mcp serve"),
        proc("2.1.339", nativeSession + "2.1.339", "claude doctor"),
        proc("2.1.339", nativeSession + "2.1.339", "claude update"),
        proc("2.1.339", nativeSession + "2.1.339", "claude install"),
        proc("2.1.339", nativeSession + "2.1.339", "claude config list"),
        proc("2.1.339", nativeSession + "2.1.339", "claude setup-token"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --verbose mcp serve"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --model opus doctor"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --unknown-flag value update"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -p hello"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --resume x --print hello"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --print=hello"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -cp hello"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -pc hello"),
        proc("2.1.339", nativeSession + "2.1.339", "claude -dp"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --input-format stream-json"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --output-format stream-json"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --input-format=stream-json"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --output-format=json"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --sdk-url wss://example.invalid/x"),
        proc("2.1.339", nativeSession + "2.1.339", "claude --sdk-url=wss://example.invalid/x"),
        proc("node", "/opt/homebrew/bin/node", "node /x/node_modules/@anthropic-ai/claude-code/cli.js -cp hi"),
        proc("node", "/opt/homebrew/bin/node", "node /x/bin/claude mcp serve"),
        proc("node", "/opt/homebrew/bin/node", "node /x/node_modules/@anthropic-ai/claude-code/cli.js -p hi"),
        proc("codex", cask, "codex resume 019a-b"),
        proc("", "", ""),
    ])
    func notClaude(_ p: ProcShape) {
        #expect(!AgentProcess.isClaude(comm: p.comm, path: p.path, argv: p.argv, tty: p.tty))
        #expect(!AgentProcess.matches(agent: .claude, comm: p.comm, path: p.path, argv: p.argv, tty: p.tty))
    }

    @Test("a Codex TUI is recognised by its resolved path and a real terminal, and nothing else codex does is", arguments: [
        (proc("codex", cask, "codex"), true),
        (proc("codex", "/opt/homebrew/bin/codex", "codex resume 019a-b"), true),
        (proc("codex", cask, "/opt/homebrew/bin/codex fork 019a-b"), true),
        (proc("codex", cask, "codex -C /work/app resume 019a-b"), true),
        // The process list holds only kernel name `codex`, so the release binaries' longer names are not
        // reachable and are not accepted.
        (proc("codex-aarch64-ap", "/opt/homebrew/Caskroom/codex/0.178.0/codex-aarch64-apple-darwin", "codex"), false),
        (proc("codex-x86_64-app", "/usr/local/Caskroom/codex/0.178.0/codex-x86_64-apple-darwin", "codex resume x"), false),
        // An option's value is not a subcommand.
        (proc("codex", cask, "codex --profile debug"), true),
        (proc("codex", cask, "codex -m review"), true),
        (proc("codex", cask, "codex -c model=review resume 019a-b"), true),
        (proc("codex", cask, "codex -c k=v"), true),
        (proc("codex", cask, "codex --cd exec"), true),
        (proc("codex", cask, "codex -s read-only -a never-ish"), true),
        (proc("codex", cask, "codex --yolo"), true),
        (proc("codex", cask, "codex --search resume 019a-b"), true),
        // The shared host here: the Codex binary, no terminal, no TUI.
        (proc("codex", cask, "codex", tty: "??"), false),
        (proc("codex", cask, "codex app-server --listen stdio://", tty: "??"), false),
        (proc("codex", cask, "codex", tty: ""), false),
        (proc("codex", cask, "codex app-server"), false),
        (proc("codex", cask, "codex app-server --listen unix://"), false),
        (proc("codex", cask, "codex --profile x app-server"), false),
        (proc("codex", cask, "codex daemon start"), false),
        (proc("codex", cask, "codex mcp-server"), false),
        (proc("codex", cask, "codex -m x mcp-server"), false),
        (proc("codex", cask, "codex --listen stdio://"), false),
        (proc("codex", cask, "codex exec resume 019a-b"), false),
        (proc("codex", cask, "codex exec hello"), false),
        (proc("codex", cask, "codex e hello"), false),
        (proc("codex", cask, "codex review"), false),
        (proc("codex", cask, "codex -m gpt-x exec hello"), false),
        (proc("codex", cask, "codex --unknown-flag value exec"), false),
        (proc("codex", cask, "codex mcp list"), false),
        (proc("codex", cask, "codex proto"), false),
        (proc("codex", cask, "codex sandbox macos ls"), false),
        (proc("codex", cask, "codex apply"), false),
        (proc("codex", cask, "codex login"), false),
        (proc("codex", cask, "codex logout"), false),
        (proc("codex", cask, "codex cloud"), false),
        (proc("codex", cask, "codex completion zsh"), false),
        (proc("codex", cask, "codex debug"), false),
        (proc("codex", cask, "codex help"), false),
        (proc("codex", "/opt/homebrew/bin/node", "node codex.js"), false),
        (proc("codex", cask, "node codex"), false),
        (proc("codex", cask, "bash"), false),
        (proc("codex", "", "codex"), false),
        (proc("codex", "/bin/zsh", "codex"), false),
        (proc("codex", "/usr/local/bin/codex-extra", "codex"), false),
        (proc("claude", nativeSession + "2.1.339", "claude"), false),
        (proc("codex", cask, ""), false),
    ] as [(ProcShape, Bool)])
    func codex(_ p: ProcShape, _ expected: Bool) {
        #expect(AgentProcess.matches(agent: .codex, comm: p.comm, path: p.path, argv: p.argv, tty: p.tty) == expected)
    }

    @Test("the native binary's path must be exactly .../claude/versions/<version>", arguments: [
        (nativeSession + "2.1.339", true),
        ("/opt/x/claude/versions/9", true),
        (nativeSession + "2.1.339/helper", false),
        (nativeSession + "2.1.339/bin/claude", false),
        ("/Users/me/.local/share/claude/versions", false),
        ("/Users/me/.local/share/claude/versions/", false),
        ("/Users/me/.local/share/claude-code/versions/2.1.339", false),
        ("/Users/me/.local/share/Claude/versions/2.1.339", false),
        ("/Users/me/.local/share/notclaude/versions/2.1.339", false),
        ("/Users/me/.local/share/claude/versionsx/2.1.339", false),
        ("/Users/me/.local/share/claude/old/2.1.339", false),
        ("/Users/me/versions/2.1.339", false),
        ("claude/versions", false),
        ("", false),
    ] as [(String, Bool)])
    func versionedBinaryShape(_ path: String, _ accepted: Bool) {
        let p = proc("2.1.339", path, "claude")
        #expect(AgentProcess.isClaude(comm: p.comm, path: p.path, argv: p.argv, tty: p.tty) == accepted)
    }

    @Test("an agent with no arm never matches")
    func noArm() {
        #expect(!AgentProcess.matches(agent: .agy, comm: "2.1.339", path: nativePath, argv: ["claude"], tty: "ttys004"))
        #expect(!AgentProcess.matches(agent: AgentID(rawValue: "x"), comm: "codex", path: cask, argv: ["codex"], tty: "ttys004"))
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
        machine.running = StopTarget(pid: 4242, started: recordedStart.addingTimeInterval(500), comm: "2.1.339", tty: "ttys005", path: nativePath, proof: .claude)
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
        let machine = StopMachine(running: StopTarget(pid: 4242, started: recordedStart.addingTimeInterval(90), comm: "2.1.339", tty: "ttys005", path: nativePath, proof: .claude),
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

    @Test("Bellhop's own last look saying no is a refusal, not the system's denial, and nothing is waited for")
    func refusedAtTheSignal() {
        let machine = StopMachine(running: target4242)
        machine.termResult = .refused
        let log = machine.stop(claudeRequest())
        #expect(log.only == .refused(.unverified))
        #expect(!machine.hasPendingStep)
        #expect(machine.holds == 1 && machine.releases == 1)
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
        let sources = stopSources(claudeFacts(comm: "zsh", path: "/bin/zsh", argv: ["-zsh"]))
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

    @Test("the hold is released on every other way out, once", arguments: [0, 1, 2, 3, 4, 5])
    func holdReleased(_ way: Int) {
        let machine = StopMachine(running: target4242)
        var recheck = true
        switch way {
        case 0: machine.resolution = .refused(.unverified)
        case 1: recheck = false
        case 2: machine.running = nil
        case 3: machine.termResult = .denied
        case 4: machine.termResult = .refused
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

    @Test("the recheck, the identity look and the signal run in one block: nothing defers between them")
    func noHopBetweenTheRecheckAndTheSignal() {
        let machine = StopMachine(running: target4242)
        var deferred: [() -> Void] = []
        let log = machine.stop(claudeRequest(), onMain: { deferred.append($0) })
        #expect(deferred.count == 1, "only the table read hands back to the main thread")
        #expect(machine.calls == ["resolve"], "no recheck, look or signal until the main turn runs")
        #expect(machine.signals.isEmpty)
        deferred.removeFirst()()
        #expect(deferred.isEmpty, "no further hop")
        #expect(machine.calls == ["resolve", "recheck", "isSame", "signal", "after"])
        #expect(machine.signals == [4242])
        #expect(log.outcomes.isEmpty)
    }

    @Test("a recheck that says no on the main turn stops it in that same turn")
    func recheckNoIsFinalInTheSameTurn() {
        let machine = StopMachine(running: target4242)
        var deferred: [() -> Void] = []
        let log = machine.stop(claudeRequest(), recheck: { _ in false }, onMain: { deferred.append($0) })
        deferred.removeFirst()()
        #expect(deferred.isEmpty)
        #expect(log.only == .refused(.changed))
        #expect(machine.signals.isEmpty)
    }

    @Test("every attempt and outcome is logged by session prefix, kind, pid and result only")
    func auditLog() {
        let secretID = "019a1234-5678-aaaa-bbbb-cccccccccccc"
        var request = claudeRequest(tty: "ttys005")
        request.sessionID = secretID
        for way in 0..<4 {
            let machine = StopMachine(running: target4242)
            switch way {
            case 0: machine.running = nil
            case 1: machine.resolution = .refused(.unverified)
            case 2: machine.termResult = .denied
            default: break
            }
            _ = machine.stop(request, recheck: { _ in way != 3 })
            #expect(machine.logs.count == 2, "an attempt line and a result line")
            #expect(machine.logs.first == "stop attempt session=019a1234 kind=claude pid=4242")
            let result = machine.logs.last ?? ""
            #expect(result.hasPrefix("stop result session=019a1234 kind=claude pid=4242 outcome="))
            for line in machine.logs {
                #expect(!line.contains("/") && !line.contains("ttys") && !line.contains(secretID) && !line.contains("--"), "\(line)")
            }
        }
    }

    @Test("the log words for each outcome")
    func logWords() {
        let request = claudeRequest()
        let words: [(StopOutcome, String)] = [
            (.exited, "exited"), (.alreadyGone, "alreadyGone"), (.refused(.unverified), "refused-unverified"),
            (.refused(.changed), "refused-changed"), (.didNotExit, "didNotExit"), (.denied, "denied"),
        ]
        for (outcome, text) in words {
            #expect(SessionStopLog.result(request, outcome) == "stop result session=019a-b kind=claude pid=4242 outcome=\(text)")
        }
        #expect(SessionStopLog.refusal(sessionID: "019a1234-5678", agent: "codex", reason: "preflight-codexCommandMissing")
            == "restart refused session=019a1234 kind=codex reason=preflight-codexCommandMissing")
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

private let namedPath = "/Users/me/claude"
private let uuidA = "01a2478b-af54-78d1-930f-225066fef282"
private let uuidB = "01a24772-3cca-7430-b3cb-afd748a331de"
private func rolloutPath(_ id: String) -> String { "/Users/me/.codex/sessions/2026/12/05/rollout-2026-12-05T13-51-06-\(id).jsonl" }

@Suite("SessionStop machine")
struct SessionStopMachineTests {
    private let named = StopTarget(pid: 4242, started: recordedStart, comm: "claude", tty: "ttys005", path: namedPath,
                                   proof: .claude)
    private let tty: (dev_t) -> String = { _ in "ttys005" }
    private let path: (Int32) -> String? = { _ in namedPath }

    private func decide(_ target: StopTarget, _ lookup: SessionStop.KernelLookup, own: Int32 = 1,
                        files: [String]? = nil) -> SessionStop.SignalDecision {
        SessionStop.decide(target, read: { _ in lookup }, ttyOf: tty, pathOf: path, openFiles: { _ in files }, own: own)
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
        let decision = SessionStop.decide(StopTarget(pid: pid, started: recordedStart, comm: "claude", tty: "ttys005", path: namedPath, proof: .claude), read: { _ in
            reads += 1
            return .found(fakeInfo(pid: pid))
        }, ttyOf: tty, pathOf: path, own: 99)
        #expect(decision == .refuse)
        #expect(reads == 0)
        #expect(SessionStop.decide(StopTarget(pid: getpid(), started: recordedStart, comm: "claude", tty: "ttys005", path: namedPath, proof: .claude), read: { _ in
            reads += 1
            return .found(fakeInfo(pid: getpid()))
        }, ttyOf: tty, pathOf: path) == .refuse, "this very process")
        #expect(reads == 0)
    }

    @Test("the last look says send only for the same process, on its recorded name and terminal")
    func decideSame() {
        #expect(decide(named, .found(fakeInfo())) == .send)
        #expect(decide(named, .found(fakeInfo(start: recordedStart.addingTimeInterval(0.0005)))) == .send)
    }

    @Test("a target with no command name or no real terminal on record is never signalled", arguments: [
        ("", "ttys005"), ("claude", ""), ("claude", "??"), ("claude", "?"), ("claude", "-"), ("claude", "console"),
    ])
    func targetNeedsNameAndTerminal(_ comm: String, _ tty: String) {
        let target = StopTarget(pid: 4242, started: recordedStart, comm: comm, tty: tty, path: namedPath, proof: .claude)
        #expect(SessionStop.gate(target, .found(fakeInfo()), ttyOf: { _ in tty }, pathOf: path) == .unsure)
        #expect(SessionStop.decide(target, read: { _ in .found(fakeInfo()) }, ttyOf: { _ in tty }, pathOf: path) == .refuse)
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
        #expect(SessionStop.decide(named, read: { _ in .found(fakeInfo()) }, ttyOf: { _ in "ttys009" }, pathOf: path) == .refuse)
        #expect(SessionStop.decide(named, read: { _ in .found(fakeInfo()) }, ttyOf: { _ in "" }, pathOf: path) == .refuse)
        #expect(SessionStop.decide(named, read: { _ in .found(fakeInfo()) }, ttyOf: tty, pathOf: { _ in "/usr/bin/other" }) == .refuse,
                "another executable under the same pid, name and terminal")
        #expect(SessionStop.decide(named, read: { _ in .found(fakeInfo()) }, ttyOf: tty, pathOf: { _ in nil }) == .refuse,
                "an executable the kernel would not name")
        #expect(decide(named, .found(fakeInfo(uid: getuid() &+ 1))) == .refuse)
    }

    @Test("a Codex target is signalled only while its process holds that thread's rollout and no other")
    func codexThreadProvedAtTheSignal() {
        let target = StopTarget(pid: 4242, started: recordedStart, comm: "codex", tty: "ttys005", path: namedPath,
                                proof: .codex(thread: uuidA))
        let found = SessionStop.KernelLookup.found(fakeInfo(comm: "codex"))
        #expect(decide(target, found, files: [rolloutPath(uuidA)]) == .send)
        #expect(decide(target, found, files: [rolloutPath(uuidA), "/Users/me/notes.txt"]) == .send)
        #expect(decide(target, found, files: [rolloutPath(uuidA.uppercased())]) == .send, "the id's letter case does not matter")
        #expect(decide(target, found, files: [rolloutPath(uuidB)]) == .refuse, "moved to another thread")
        #expect(decide(target, found, files: [rolloutPath(uuidA), rolloutPath(uuidB)]) == .refuse)
        #expect(decide(target, found, files: []) == .refuse, "no rollout open: nothing proves the thread")
        #expect(decide(target, found, files: nil) == .refuse, "the open files could not be read")
        #expect(decide(target, .gone, files: nil) == .gone, "gone stays gone, whatever the files say")
        // A target with no thread (Claude) does not look at files at all.
        var reads = 0
        let claude = SessionStop.decide(named, read: { _ in .found(fakeInfo()) }, ttyOf: tty, pathOf: path, openFiles: { _ in
            reads += 1
            return nil
        }, own: 1)
        #expect(claude == .send)
        #expect(reads == 0)
    }

    @Test("the real signal path answers pids that must never be signalled without sending anything", arguments: [
        (Int32(1), SignalResult.refused), (0, .refused), (-1, .refused), (-4242, .refused), (Int32.max, .gone),
    ] as [(Int32, SignalResult)])
    func liveSignalNeverSendsToThese(_ pid: Int32, _ expected: SignalResult) {
        // None of these reaches the call: a refused pid stops at the guard, and a pid with no process says gone.
        let target = StopTarget(pid: pid, started: recordedStart, comm: "x", tty: "ttys001", path: "/x", proof: .claude)
        #expect(SessionStop.liveSignal(target) == expected)
    }

    @Test("the real signal path refuses Bellhop's own process")
    func liveSignalRefusesItself() {
        let target = StopTarget(pid: getpid(), started: recordedStart, comm: "x", tty: "ttys001", path: "/x", proof: .claude)
        #expect(SessionStop.liveSignal(target) == .refused)
    }

    @Test("the last look's answer maps to a result, and only send goes on")
    func resultForDecision() {
        #expect(SessionStop.result(for: .send) == nil)
        #expect(SessionStop.result(for: .gone) == .gone)
        #expect(SessionStop.result(for: .refuse) == .refused)
    }

    @Test("the call's result maps: zero is sent, no such process is gone, anything else is the system's denial", arguments: [
        (Int32(0), Int32(0), SignalResult.sent), (0, ESRCH, .sent), (0, EPERM, .sent),
        (-1, ESRCH, .gone), (-1, EPERM, .denied), (-1, EINVAL, .denied), (-1, 0, .denied), (-1, EACCES, .denied),
        (1, ESRCH, .gone),
    ] as [(Int32, Int32, SignalResult)])
    func resultOfKill(_ returned: Int32, _ code: Int32, _ expected: SignalResult) {
        #expect(SessionStop.result(ofKill: returned, errno: code) == expected)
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

    @Test("the process facts need one process, owned by the user, unchanged while argv and path were read")
    func facts() throws {
        let argv = ["claude", "--resume", "x"]
        func read(_ lookups: [SessionStop.KernelLookup], path: String? = nativePath) -> ProcessFacts? {
            var queue = lookups
            return SessionStop.liveFacts(of: 4242, read: { _ in queue.isEmpty ? .gone : queue.removeFirst() },
                                         arguments: { _ in argv }, path: { _ in path })
        }
        let ok = try #require(read([.found(fakeInfo()), .found(fakeInfo())]))
        #expect(ok.pid == 4242 && ok.comm == "claude" && ok.started == recordedStart && ok.argv == argv)
        #expect(ok.path == nativePath, "the kernel's resolved path is part of the facts")
        #expect(ok.tty == "", "no terminal device")
        #expect(read([.found(fakeInfo()), .found(fakeInfo())], path: nil)?.path == "", "a path the kernel would not give stays empty")
        #expect(read([.gone]) == nil)
        #expect(read([.failed]) == nil)
        #expect(read([.found(fakeInfo(state: SZOMB)), .found(fakeInfo())]) == nil, "a zombie")
        #expect(read([.found(fakeInfo(uid: getuid() &+ 1)), .found(fakeInfo())]) == nil, "another user's process")
        #expect(read([.found(fakeInfo()), .gone]) == nil, "gone while argv was read")
        #expect(read([.found(fakeInfo()), .failed]) == nil)
        #expect(read([.found(fakeInfo()), .found(fakeInfo(start: recordedStart.addingTimeInterval(1)))]) == nil,
                "another process under the same pid")
        #expect(read([.found(fakeInfo()), .found(fakeInfo(comm: "zsh"))]) == nil, "replaced while argv was read")
        let hidden = SessionStop.liveFacts(of: 4242, read: { _ in .found(fakeInfo()) }, arguments: { _ in nil },
                                           path: { _ in nil })
        #expect(hidden?.argv == nil, "argv the kernel would not give stays unknown")
    }

    @Test("the kernel read of a pid that cannot be a process says gone, and of this process says found")
    func readsTheKernel() {
        #expect(isGone(SessionStop.readKernel(0)))
        #expect(isGone(SessionStop.readKernel(-1)))
        #expect(isGone(SessionStop.readKernel(Int32.max)))
        #expect(isFound(SessionStop.readKernel(getpid())))
    }

    @Test("this process's own facts read back: its pid, a name, a path, and a start in the past")
    func ownFacts() throws {
        let facts = try #require(SessionStop.liveFacts(of: getpid()))
        #expect(facts.pid == getpid())
        #expect(!facts.comm.isEmpty)
        #expect(facts.path.hasPrefix("/"), "proc_pidpath names the executable")
        #expect(SessionStop.processPath(getpid()) == facts.path)
        #expect(SessionStop.processPath(Int32.max) == nil)
        #expect(facts.started < Date() && facts.started > Date(timeIntervalSinceNow: -86_400 * 365))
        let own = StopTarget(pid: getpid(), started: facts.started, comm: facts.comm, tty: facts.tty, path: facts.path,
                             proof: .claude)
        #expect(SessionStop.liveIsSame(own))
        #expect(!SessionStop.liveIsSame(StopTarget(pid: getpid(), started: facts.started.addingTimeInterval(60),
                                                   comm: facts.comm, tty: facts.tty, path: facts.path, proof: .claude)))
        #expect(!SessionStop.liveIsSame(StopTarget(pid: Int32.max, started: facts.started, comm: "x", tty: "ttys001",
                                                   path: "/x", proof: .claude)))
        #expect(SessionStop.liveFacts(of: Int32.max) == nil)
        #expect(SessionStop.liveFacts(of: 0) == nil)
    }
}
