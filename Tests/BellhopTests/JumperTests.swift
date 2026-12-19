import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// Records everything Jumper would do instead of doing it: no osascript, no URLs opened, no
/// apps launched. Completions are held until the test fires them, like the real asynchronous ones.
final class JumpRecorder {
    var runs: [(exe: String, args: [String])] = []
    var runCompletions: [((Int32, String) -> Void)?] = []
    var urls: [URL] = []
    var urlCompletions: [(Bool) -> Void] = []
    var apps: [(bundle: String, urls: [URL])] = []
    var logs: [String] = []
    var traces: [String] = []
    var executables: Set<String> = []
    var terminalIsRunning = false
    var canOpenApp = true
    var codex: URL?
    var roots: [String: URL] = [:]

    var io: JumpIO {
        JumpIO(
            run: { self.runs.append(($0, $1)); self.runCompletions.append($2) },
            isExecutable: { self.executables.contains($0) },
            openURL: { self.urls.append($0); self.urlCompletions.append($1) },
            openApp: { bundle, urls, completion in
                self.apps.append((bundle, urls))
                completion?(self.canOpenApp)
            },
            terminalRunning: { self.terminalIsRunning },
            codexBinary: { self.codex },
            gitRoot: { self.roots[$0] },
            log: { self.logs.append($0) },
            findLiveCodex: { session, done in done(CodexTerminals.jumpMatch(for: session, sources: codexProcessFixture([]))) },
            trace: { self.traces.append($0) }
        )
    }

    var untouched: Bool { runs.isEmpty && urls.isEmpty && apps.isEmpty }

    func finishRun(_ index: Int, code: Int32 = 0, output: String = "") {
        runCompletions[index]?(code, output)
    }
}

func codexProcessFixture(_ processes: [CodexTerminals.Proc]?) -> CodexTerminals.Sources {
    CodexTerminals.Sources(processes: { processes }, parents: { [:] }, appBundle: { _ in nil },
                           environment: { _ in ["__CFBundleIdentifier": "com.apple.Terminal"] })
}

private func live(_ id: String = "019a-b", agent: String = "claude", cwd: String = "/work/app",
                  tty: String? = nil, env: [String: String] = [:]) -> AgentSession {
    var s = AgentSession(id: id, at: t0)
    s.agent = agent
    s.cwd = cwd
    s.tty = tty
    s.env = env
    return s
}

/// A Codex thread the VS Code extension started: its rollout names the extension as the originator.
private func vscodeCodex(_ id: String = "019a-b", cwd: String = "/work/app") -> AgentSession {
    var s = live(id, agent: "codex", cwd: cwd)
    s.originator = "codex_vscode"
    return s
}

private func past(_ id: String, agent: String = "claude", cwd: String = "/work/app",
                  origin: CodexOrigin = .unknown) -> HistoryEntry {
    HistoryEntry(id: id, agent: agent, cwd: cwd, title: "t", lastActive: t0, origin: origin)
}

/// Characters Terminal's line editor would act on as keystrokes if a name carried them.
private let keystrokeControls = [
    "\n", "\r", "\t", "\u{0B}", "\u{0C}", "\u{03}", "\u{15}", "\u{1B}", "\u{1C}", "\u{1D}", "\u{1E}", "\u{1F}",
    "\u{7F}", "\u{00}", "\u{80}", "\u{85}", "\u{9B}", "\u{9F}", "\u{2028}", "\u{2029}",
]

/// A file path cannot hold NUL: `URL` turns it into the text "%00".
private let pathControls = keystrokeControls.filter { $0 != "\u{00}" }

@Suite struct RunTests {
    private let queue = DispatchQueue(label: "bellhop.tests.run")

    private func result(_ exe: String, _ args: [String]) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            Run.detached(exe, args, queue: queue) { cont.resume(returning: ($0, $1)) }
        }
    }

    @Test func deliversExitCodeAndOutput() async {
        let ok = await result("/bin/echo", ["hello", "world"])
        #expect(ok.0 == 0)
        #expect(ok.1 == "hello world\n")
        let bad = await result("/usr/bin/false", [])
        #expect(bad.0 == 1)
        #expect(bad.1.isEmpty)
    }

    @Test func capturesStandardErrorToo() async {
        let r = await result("/bin/sh", ["-c", "echo out; echo err 1>&2; exit 3"])
        #expect(r.0 == 3)
        #expect(r.1.contains("out") && r.1.contains("err"))
    }

    /// A named pipe in a temp directory. A child that reads it cannot exit until `release()` opens and
    /// closes the write end, so the test, not a clock, decides when the child ends.
    private struct Fifo {
        let directory: URL
        let path: String

        init() throws {
            directory = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-fifo-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            path = directory.appendingPathComponent("gate").path
            guard mkfifo(path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        /// A file the shell that reads the pipe creates once its reader has ended.
        var endedMarker: String { directory.appendingPathComponent("reader-ended").path }

        /// Opens the writing end once a reader has the pipe, and closes it so the reader gets end-of-file.
        /// The open does not block: no reader yet is `ENXIO`, and the loop tries again until a reader
        /// shows up or `readerEnded` says none ever will. Returns whether the reader was released.
        func release(readerEnded: @escaping @Sendable () -> Bool) async -> Bool {
            let target = path
            return await Task.detached {
                while true {
                    let descriptor = open(target, O_WRONLY | O_NONBLOCK)
                    if descriptor >= 0 {
                        close(descriptor)
                        return true
                    }
                    guard errno == ENXIO, !readerEnded() else { return false }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }.value
        }

        /// Returns once the shell that reads the pipe has seen its reader end.
        func waitForReaderToEnd() async {
            let marker = endedMarker
            await Task.detached {
                while !FileManager.default.fileExists(atPath: marker) {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }.value
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private final class Arrival: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived = false
        var hasArrived: Bool { lock.withLock { arrived } }
        func mark() { lock.withLock { arrived = true } }
    }

    @Test func returnsBeforeTheProcessEnds() async throws {
        let fifo = try Fifo()
        defer { fifo.remove() }
        let arrival = Arrival()
        let (statuses, sink) = AsyncStream.makeStream(of: Int32.self)
        let launched = Run.detached("/bin/cat", [fifo.path], queue: queue) { status, _ in
            arrival.mark()
            sink.yield(status)
        }
        let atReturn = arrival.hasArrived
        // The completion is delivered with `queue.async`, so after this barrier it has run if it was ever going to.
        queue.sync {}
        let afterDrain = arrival.hasArrived
        #expect(launched)
        #expect(!atReturn, "not run when detached returned")
        #expect(!afterDrain, "not run after the queue drained")
        // Without a launched child nothing would ever open the pipe for reading.
        guard launched else { return }
        let released = await fifo.release { arrival.hasArrived }
        #expect(released, "the child opened the pipe for reading")
        var status: Int32?
        for await value in statuses { status = value; break }
        #expect(status == 0, "the completion arrives once the child ends")
    }

    @Test func missingExecutableCompletesWithFailure() async {
        let r = await result("/nonexistent/bellhop-nope", [])
        #expect(r.0 == -1)
        #expect(r.1.isEmpty)
        #expect(!Run.detached("/nonexistent/bellhop-nope", [], queue: queue))
    }

    @Test func outputLargerThanThePipeDoesNotStall() async {
        let r = await result("/usr/bin/head", ["-c", "300000", "/dev/zero"])
        #expect(r.0 == 0)
        #expect(r.1.utf8.count == 300_000)
    }

    @Test func capturesParentOutputWhenAChildKeepsStdoutOpen() async throws {
        let fifo = try Fifo()
        defer { fifo.remove() }
        // The background `cat` inherits the captured stdout and cannot end until the test releases it. Its shell
        // leaves a marker when `cat` ends, which also covers a `cat` that never started.
        let script = "printf parent; { /bin/cat \"$1\"; : > \"$2\"; } &"
        let r = await result("/bin/sh", ["-c", script, "sh", fifo.path, fifo.endedMarker])
        #expect(r.0 == 0)
        #expect(r.1 == "parent")
        // Without the shell's own output nothing is known to have started the reader that release() waits for.
        guard r.0 == 0, r.1 == "parent" else { return }
        let marker = fifo.endedMarker
        let released = await fifo.release { FileManager.default.fileExists(atPath: marker) }
        #expect(released, "the background reader opened the pipe")
        guard released else { return }
        await fifo.waitForReaderToEnd()
    }

    @Test func nilCompletionIsFine() {
        #expect(Run.detached("/usr/bin/true", [], completion: nil))
    }

    @Test(arguments: [false, true])
    func cancelBeforeAttachStopsTheAttachedProcess(viaTerminate: Bool) async {
        let handle = Run.Handle()
        if viaTerminate { handle.terminate() } else { handle.cancel() }
        let (statuses, sink) = AsyncStream.makeStream(of: Int32.self)
        let launched = Run.detached("/bin/sleep", ["600"], queue: queue, handle: handle) { status, _ in
            sink.yield(status)
        }
        #expect(launched)
        var status: Int32?
        for await value in statuses { status = value; break }
        #expect(status == SIGTERM)
        #expect(!handle.hasAttachedProcess)
    }

    @Test func handleReleasesItsProcessAfterExitAndOnLaunchFailure() async throws {
        let fifo = try Fifo()
        defer { fifo.remove() }
        let handle = Run.Handle()
        let arrival = Arrival()
        let (statuses, sink) = AsyncStream.makeStream(of: Int32.self)
        let launched = Run.detached("/bin/cat", [fifo.path], queue: queue, handle: handle) { status, _ in
            arrival.mark()
            sink.yield(status)
        }
        #expect(launched)
        #expect(handle.hasAttachedProcess)
        guard launched else { return }
        let released = await fifo.release { arrival.hasArrived }
        #expect(released)
        var status: Int32?
        for await value in statuses { status = value; break }
        #expect(status == 0)
        #expect(!handle.hasAttachedProcess)
        handle.cancel()  // safe no-op after exit

        let failedHandle = Run.Handle()
        let failedStatus: Int32 = await withCheckedContinuation { cont in
            let started = Run.detached("/nonexistent/bellhop-nope", [], queue: queue, handle: failedHandle) { code, _ in
                cont.resume(returning: code)
            }
            #expect(!started)
        }
        #expect(failedStatus == -1)
        #expect(!failedHandle.hasAttachedProcess)
    }

    @Test(arguments: [
        ("hello\n", nil as Int?, "hello\n", false),
        ("", 10 as Int?, "", false),
        ("hello", 2 as Int?, "", true),
    ])
    func capturedTextClosesTheReaderDescriptor(content: String, limit: Int?, expectedText: String, expectedOverLimit: Bool) throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("out.txt")
        try Data(content.utf8).write(to: file)
        let reader = try FileHandle(forReadingFrom: file)
        let fd = reader.fileDescriptor
        var before = stat()
        #expect(fstat(fd, &before) == 0)
        let captured = Run.capturedText(from: reader, limit: limit)
        #expect(captured.text == expectedText)
        #expect(captured.overLimit == expectedOverLimit)
        withExtendedLifetime(reader) {
            let closed: Bool
            if fcntl(fd, F_GETFD) == -1 {
                closed = errno == EBADF
            } else {
                var after = stat()
                closed = fstat(fd, &after) != 0 || after.st_dev != before.st_dev || after.st_ino != before.st_ino
            }
            #expect(closed, "capturedText must close the reader descriptor before returning")
        }
    }
}

@Suite struct JumperResumeTests {
    @Test func plansFollowTerminalState() {
        #expect(Jumper.resumePlan(terminalRunning: false) == .firstWindow)
        #expect(Jumper.resumePlan(terminalRunning: true) == .newWindow)
    }

    @Test func scriptsDifferByPlan() {
        let first = Jumper.resumeScript(.firstWindow, command: "echo hi")
        #expect(first.contains("in window 1"))
        #expect(first.contains("count of windows"))
        #expect(first.contains("waited < 30"))
        #expect(first.contains("busy of selected tab"))
        let new = Jumper.resumeScript(.newWindow, command: "echo hi")
        #expect(!new.contains("window 1"))
        #expect(new.contains(#"do script "echo hi""#))
    }

    @Test func claudeCommandQuotesASpaceAndASingleQuote() {
        let rec = JumpRecorder()
        Jumper.resume(past("abc-123", cwd: "/Users/me/it's here"), io: rec.io)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].exe == "/usr/bin/osascript")
        #expect(rec.runs[0].args[0] == "-e")
        // Shell quoting is `'it'\''s here'`; the AppleScript string doubles the backslash.
        #expect(rec.runs[0].args[1].contains(#"do script "cd -- '/Users/me/it'\\''s here' && claude --resume abc-123""#))
        #expect(Jumper.terminalCommand(cwd: "/Users/me/it's here", launch: "claude --resume", id: "abc-123")
            == #"cd -- '/Users/me/it'\''s here' && claude --resume abc-123"#)
    }

    @Test func emptyCwdMeansHome() {
        let cmd = Jumper.terminalCommand(cwd: "", launch: "claude --resume", id: "ab")
        #expect(cmd == "cd -- '\(NSHomeDirectory())' && claude --resume ab")
    }

    @Test func escapingBackslashAndQuote() {
        #expect(Jumper.appleScriptEscape(#"a\b"c"#) == #"a\\b\"c"#)
    }

    @Test func claudeResumeUsesThePlanForTheTerminalState() {
        let rec = JumpRecorder()
        Jumper.resume(past("ab"), io: rec.io)
        #expect(rec.runs[0].args[1].contains("in window 1"))
        rec.terminalIsRunning = true
        Jumper.resume(past("ab"), io: rec.io)
        #expect(!rec.runs[1].args[1].contains("in window 1"))
    }

    @Test(arguments: ["future", "gemini", "", "Claude", "claude "])
    func anUnknownAgentIsNeverResumedAsClaude(_ agent: String) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/x/codex")
        rec.terminalIsRunning = true
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("ab", agent: agent), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.resumeUnsupported])
        #expect(rec.untouched)
    }

    @Test func antigravityIsKnownButIsNeverResumed() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/x/codex")
        rec.terminalIsRunning = true
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("ab", agent: "agy"), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.resumeUnsupported])
        #expect(rec.untouched)
    }

    @Test func resumeUnsupportedHasItsOwnMessage() {
        #expect(JumpIssue.resumeUnsupported.message == "Bellhop can’t resume this agent’s sessions.")
    }

    @Test func aBadIDStillWinsOverAnUnknownAgent() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("a b", agent: "future"), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.invalidSessionID])
        #expect(rec.untouched)
    }

    @Test(arguments: ["claude", "codex"])
    func terminalResumeReportsDeliveryAndScriptErrors(_ agent: String) throws {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/x/codex")
        let entry = past("ab", agent: agent)
        var outcomes: [JumpIssue?] = []
        Jumper.resume(entry, io: rec.io) { outcomes.append($0) }
        #expect(outcomes.isEmpty)
        try #require(rec.runs.count == 1)
        rec.finishRun(0, code: 1, output: "boom")
        Jumper.resume(entry, io: rec.io) { outcomes.append($0) }
        try #require(rec.runs.count == 2)
        rec.finishRun(1, code: 1, output: "Not authorized to send Apple events (-1743)")
        Jumper.resume(entry, io: rec.io) { outcomes.append($0) }
        try #require(rec.runs.count == 3)
        rec.finishRun(2)
        #expect(outcomes == [.terminalLaunchFailed, .automationDenied, nil])
        #expect(rec.logs.count == 2)
    }

    @Test(arguments: ["", "../etc", "abc;rm -rf", "g1", "a b", "$(x)", "ab'cd", "ab\ncd",
                      "-abc", "--help", "-", "０１２３", "\u{0661}\u{0662}", "ab\u{FF21}", "abc\r\n"])
    func badIDsAreRejectedForBothAgents(_ id: String) {
        for agent in ["claude", "codex"] {
            let rec = JumpRecorder()
            rec.codex = URL(fileURLWithPath: "/x/codex")
            var outcomes: [JumpIssue?] = []
            Jumper.resume(past(id, agent: agent), io: rec.io) { outcomes.append($0) }
            #expect(rec.untouched, "agent \(agent) id \(id.debugDescription)")
            #expect(rec.logs.count == 1)
            #expect(outcomes == [.invalidSessionID])
        }
    }

    @Test func goodIDs() {
        #expect(Jumper.validID("019ab3c4-d5e6-7890-abcd-ef0123456789"))
        #expect(Jumper.validID("ABCDEF-0123"))
        #expect(Jumper.validID("a-b"))
        #expect(!Jumper.validID(""))
        #expect(!Jumper.validID("xyz"))
        #expect(!Jumper.validID("-ab"))
        #expect(!Jumper.validID("\u{FF11}\u{FF12}"))  // fullwidth digits are hex digits to Character, not ASCII
    }

    @Test func theLaunchTableCoversExactlyTheAgentsItCanResume() {
        let codex = URL(fileURLWithPath: "/opt/my tools/codex")
        #expect(Jumper.resumeLaunch(.claude, codex: nil) == "claude --resume")
        #expect(Jumper.resumeLaunch(.claude, codex: codex) == "claude --resume")
        #expect(Jumper.resumeLaunch(.codex, codex: codex) == "'/opt/my tools/codex' resume")
        #expect(Jumper.resumeLaunch(.codex, codex: nil) == nil)
        #expect(Jumper.resumeLaunch(AgentID(rawValue: "agy"), codex: codex) == nil)
        #expect(Jumper.resumeLaunch(AgentID(rawValue: ""), codex: codex) == nil)
    }

    @Test(arguments: [CodexOrigin.vscode, .cli, .unknown])
    func everyCodexOriginResumesInTerminalAndOpensNothingElse(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex", cwd: "/work/my app", origin: origin), io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.isEmpty && rec.apps.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs.first?.exe == "/usr/bin/osascript")
        #expect(rec.runs.first?.args[1].contains(#"do script "cd -- '/work/my app' && '/opt/homebrew/bin/codex' resume 019a-b""#) == true)
        #expect(outcomes.isEmpty)
    }

    @Test(arguments: [CodexOrigin.vscode, .cli, .unknown])
    func aCodexThreadWithNoBinaryIsReportedNeverSentToVSCode(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex", origin: origin), io: rec.io) { outcomes.append($0) }
        #expect(rec.untouched)
        #expect(rec.logs.count == 1)
        #expect(outcomes == [.codexCommandMissing])
    }

    @Test func theBundledBinaryResumesInTerminal() {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/Users/me/.vscode/extensions/openai.chatgpt-1/bin/a b/codex")
        Jumper.resume(past("019a-b", agent: "codex", cwd: "/work/it's", origin: .vscode), io: rec.io)
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        let script = rec.runs[0].args[1]
        #expect(script.contains(#"cd -- '/work/it'\\''s' && '/Users/me/.vscode/extensions/openai.chatgpt-1/bin/a b/codex' resume 019a-b"#))
        #expect(script.contains("in window 1"))
    }

    @Test(arguments: [CodexOrigin.vscode, .cli, .unknown])
    func aThreadATUIProvablyHoldsIsFocusedNotResumed(_ origin: CodexOrigin) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var io = rec.io
        var asked: [String] = []
        let holder = CodexTerminals.Terminal(pid: 70, tty: "ttys009", bundle: "com.apple.Terminal")
        io.findCodexByProof = { id, done in asked.append(id); done(.found(holder, evidence: .exact)) }
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex", origin: origin), io: io) { outcomes.append($0) }
        #expect(asked == ["019a-b"])
        #expect(rec.urls.isEmpty && rec.apps.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs.first?.args[1].contains("ttys009") == true)
        #expect(rec.runs.first?.args[1].contains("do script") == false)
        #expect(rec.traces.contains { $0.contains("route=codex-tui pid=70") })
        #expect(outcomes.isEmpty)  // the answer waits for Terminal
        rec.finishRun(0, output: "true")
        #expect(outcomes == [nil])
    }

    @Test(arguments: [CodexTerminals.JumpMatch.ambiguous(2), .metadataPending, .unjudged])
    func anUnresolvedLookupNeverStartsASecondClient(_ match: CodexTerminals.JumpMatch) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var io = rec.io
        io.findCodexByProof = { _, done in done(match) }
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex", origin: .vscode), io: io) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test(arguments: keystrokeControls)
    func aControlCharacterInTheDirectoryIsRefusedForEveryAgent(_ control: String) {
        for agent in ["claude", "codex"] {
            let rec = JumpRecorder()
            rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
            var outcomes: [JumpIssue?] = []
            Jumper.resume(past("019a-b", agent: agent, cwd: "/work/a\(control)b"), io: rec.io) { outcomes.append($0) }
            #expect(rec.untouched, "agent \(agent) control \(control.debugDescription)")
            #expect(outcomes == [.unsafePath])
            #expect(rec.logs.count == 1)
        }
    }

    @Test(arguments: pathControls)
    func aControlCharacterInTheCodexPathIsRefused(_ control: String) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/co\(control)dex/codex")
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex"), io: rec.io) { outcomes.append($0) }
        #expect(rec.untouched)
        #expect(outcomes == [.unsafePath])
    }

    @Test(arguments: keystrokeControls)
    func closingTheNoticeNeverTypesAControlCharacterEither(_ control: String) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        var s = live("019a-b", agent: "codex", cwd: "/work/a\(control)b")
        s.originator = "codex-tui"
        var outcomes: [JumpIssue?] = []
        Jumper.resumeClosed(s, io: rec.io) { outcomes.append($0) }
        #expect(rec.untouched)
        #expect(outcomes == [.unsafePath])
    }

    @Test func aControlCharacterIsNotRefusedWhenNothingIsTyped() {
        // A thread a TUI holds is focused by its tty; its directory is never typed.
        let rec = JumpRecorder()
        var io = rec.io
        let holder = CodexTerminals.Terminal(pid: 70, tty: "ttys009", bundle: "com.apple.Terminal")
        io.findCodexByProof = { _, done in done(.found(holder, evidence: .exact)) }
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past("019a-b", agent: "codex", cwd: "/work/a\nb"), io: io) { outcomes.append($0) }
        #expect(rec.runs.count == 1)
        #expect(!outcomes.contains(.unsafePath))
    }

    @Test(arguments: [
        (#"/w/it's"#, #"'/w/it'\\''s'"#),
        (#"/w/say "hi""#, #"'/w/say \"hi\"'"#),
        (#"/w/back\slash"#, #"'/w/back\\slash'"#),
        (#"/w/$(x)"#, #"'/w/$(x)'"#),
        ("/w/`x`", "'/w/`x`'"),
        ("/w/a;b", "'/w/a;b'"),
        ("/w/my app", "'/w/my app'"),
        ("/w/日本 café", "'/w/日本 café'"),
        (#"/w/a\nb"#, #"'/w/a\\nb'"#),  // a backslash and an n, not a newline
    ])
    func aHostileButLegalDirectoryReachesTheScriptEscaped(_ cwd: String, _ expected: String) {
        let rec = JumpRecorder()
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        for (agent, launch) in [("claude", "claude --resume"), ("codex", "'/opt/homebrew/bin/codex' resume")] {
            Jumper.resume(past("ab", agent: agent, cwd: cwd), io: rec.io)
            #expect(rec.runs.last?.args[1].contains(#"do script "cd -- \#(expected) && \#(launch) ab""#) == true,
                    "agent \(agent) cwd \(cwd)")
        }
    }

    @Test(arguments: [
        ("-", "'./-'"), ("-P", "'./-P'"), ("--", "'./--'"), ("work/app", "'./work/app'"), ("my project", "'./my project'"),
        ("~", "'./~'"), ("/work", "'/work'"),
        (" ", "'./ '"),  // a folder named with a space is a relative name, not the home directory
    ])
    func aRelativeDirectoryIsAnchoredSoCdNeverReadsItAsOldpwd(_ cwd: String, _ expected: String) {
        #expect(Jumper.terminalCommand(cwd: cwd, launch: "claude --resume", id: "ab") == "cd -- \(expected) && claude --resume ab")
    }

    @Test func anEmptyDirectoryStillMeansHome() {
        #expect(Jumper.terminalCommand(cwd: "", launch: "claude --resume", id: "ab") == "cd -- '\(NSHomeDirectory())' && claude --resume ab")
    }

    @Test(arguments: [
        (0x20, true), (0x41, true), (0x7E, true), (0xA0, true), (0xE9, true), (0x65E5, true), (0x1F600, true),
        (0x1F, false), (0x7F, false), (0x80, false), (0x85, false), (0x9F, false), (0x2028, false), (0x2029, false),
    ])
    func isTypeableDrawsTheLineAtControlsAndLineSeparators(_ scalar: Int, _ allowed: Bool) throws {
        let character = try #require(Unicode.Scalar(UInt32(scalar)))
        #expect(Jumper.isTypeable("/w/a\(character)b") == allowed, "U+\(String(scalar, radix: 16, uppercase: true))")
    }

    @Test func aClaudeEntryNeverLooksForACodexTUI() {
        let rec = JumpRecorder()
        var io = rec.io
        var asked = 0
        io.findCodexByProof = { _, done in asked += 1; done(.missing) }
        Jumper.resume(past("ab"), io: io)
        #expect(asked == 0)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains(#"do script "cd -- '/work/app' && claude --resume ab""#))
    }
}

@Suite struct JumperJumpTests {
    @Test func codexURLsEncodeASpaceAndNeedAnAbsoluteCwd() {
        let urls = Jumper.codexURLs(cwd: "/Users/me/My Project/a#b", id: "019a-b")
        #expect(urls.folder?.absoluteString == "vscode://file/Users/me/My%20Project/a%23b")
        #expect(urls.thread?.absoluteString == "vscode://openai.chatgpt/local/019a-b")
        #expect(Jumper.codexURLs(cwd: "", id: "ab").folder == nil)
        #expect(Jumper.codexURLs(cwd: "relative/dir", id: "ab").folder == nil)
        #expect(Jumper.codexURLs(cwd: "/x", id: "a/../b").thread == nil)
    }

    @Test func liveCodexSessionOpensTheFolderThenTheThread() {
        let rec = JumpRecorder()
        Jumper.jump(to: vscodeCodex("019a-b", cwd: "/work/my app"), io: rec.io)
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/my%20app"])
        #expect(rec.runs.isEmpty && rec.apps.isEmpty)
        rec.urlCompletions[0](false)  // even if the first open reports failure
        #expect(rec.urls.last?.absoluteString == "vscode://openai.chatgpt/local/019a-b")
        #expect(rec.urls.count == 2)
    }

    @Test func liveCodexSessionFallsBackFromTheFolderToTheThreadAndReportsARefusedThread() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: vscodeCodex("019a-b", cwd: "/work/my app"), io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/my%20app"])
        rec.urlCompletions[0](false)  // the folder was not taken; the thread is still tried
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/my%20app", "vscode://openai.chatgpt/local/019a-b"])
        #expect(outcomes.isEmpty)
        rec.urlCompletions[1](false)
        #expect(outcomes == [.threadUnavailable])
        #expect(rec.runs.isEmpty && rec.apps.isEmpty)
    }

    @Test func liveCodexSessionReportsNothingWhenTheThreadOpens() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: vscodeCodex("019a-b", cwd: "/work/app"), io: rec.io) { outcomes.append($0) }
        rec.urlCompletions[0](true)
        rec.urlCompletions[1](true)
        #expect(outcomes == [nil])
    }

    @Test func rejectedCodexThreadHandoffReportsFailure() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: vscodeCodex(cwd: ""), io: rec.io) { outcomes.append($0) }
        rec.urlCompletions[0](false)
        #expect(outcomes == [.threadUnavailable])
    }

    @Test func liveCodexSessionWithoutAFolderOpensTheThreadOnly() {
        let rec = JumpRecorder()
        Jumper.jump(to: vscodeCodex("019a-b", cwd: ""), io: rec.io)
        #expect(rec.urls.map(\.absoluteString) == ["vscode://openai.chatgpt/local/019a-b"])
    }

    @Test func codexSessionWithATtyAndNoTUIOffersResumeInsteadOfActivatingTerminal() {
        let rec = JumpRecorder()
        let io = rec.io
        var s = live("019a-b", agent: "codex", tty: "ttys004", env: ["TERM_PROGRAM": "Apple_Terminal"])
        s.originator = "codex-tui"
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: io) { outcomes.append($0) }
        #expect(outcomes == [.codexTerminalClosed])
        #expect(rec.untouched)
    }

    @Test func headlessCodexRunWithNoEvidenceOfVSCodeNeverOpensTheIDE() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        let s = live("019a-b", agent: "codex", cwd: "/work/app")  // no tty, no rollout, no originator
        #expect(s.origin == .unknown)
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.untouched)
        #expect(rec.traces.contains { $0.contains("route=none") })
        #expect(!rec.traces.contains { $0.contains("vscode-url") })
    }

    @Test(arguments: ["", "??", "?"])
    func aTtyThatIsNotATerminalIsNoTerminalEither(_ tty: String) {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(agent: "codex", tty: tty), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.untouched)
    }

    @Test func unknownOriginWithAnUnrecognisedOriginatorAndNoTerminalIsStillNoTerminal() {
        let rec = JumpRecorder()
        var s = live(agent: "codex")
        s.originator = "some_other_client"
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.untouched)
    }

    @Test func unknownOriginWithATerminalKeepsItsTerminalBehaviour() {
        let rec = JumpRecorder()
        var s = live(agent: "codex", tty: "ttys004", env: ["TERM_PROGRAM": "Apple_Terminal"])
        s.originator = "some_other_client"
        #expect(s.origin == .unknown)
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains(#"tty of tab tabNumber of targetWindow is "/dev/ttys004""#))
        rec.finishRun(0, output: "true\n")
        #expect(outcomes == [nil])
    }

    @Test func codexExecOriginatorTakesTheTerminalPathNotTheIDE() {
        let rec = JumpRecorder()
        var s = live(agent: "codex")
        s.originator = "codex_exec"
        #expect(s.origin == .cli)
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.isEmpty)
        #expect(!outcomes.contains(.codexNoTerminal))
    }

    @Test func vscodeOriginStillOpensTheThreadWithoutATerminal() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: vscodeCodex(), io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/app"])
        rec.urlCompletions[0](true)
        #expect(rec.urls.last?.absoluteString == "vscode://openai.chatgpt/local/019a-b")
        rec.urlCompletions[1](true)
        #expect(outcomes == [nil])
    }

    @Test func aRunWhoseOriginatorIsStillBeingReadKeepsThePendingResult() {
        let rec = JumpRecorder()
        var s = live(agent: "codex")
        s.jumpMetadataPending = true
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexTabNotFound])
        #expect(rec.untouched)
    }

    @Test func noTerminalNoticeOffersRetryAndNeverResume() {
        #expect(JumpIssue.codexNoTerminal.message == "This Codex run has no terminal Bellhop can open.")
        let live = JumpRecovery(sessionID: "s1", issue: .codexNoTerminal)
        #expect(live.buttons(canRetry: true).map(\.label) == ["Retry jump"])
        #expect(live.buttons(canRetry: true).map(\.target) == [.retryJump])
        #expect(live.buttons(canRetry: false).isEmpty)
        let closed = JumpRecovery(sessionID: "s1", issue: .codexTerminalClosed)
        #expect(closed.buttons(canRetry: true).map(\.label) == ["Resume in Terminal", "Retry jump"])
    }

    @Test(arguments: [JumpIssue.invalidSessionID, .unsafePath, .codexCommandMissing])
    func aLiveNoticeThatRetryCannotFixOffersNoButtons(_ issue: JumpIssue) {
        let live = JumpRecovery(sessionID: "s1", issue: issue)
        #expect(live.buttons(canRetry: true).isEmpty)
    }

    @Test func aRecentNoticeForAnUnsafePathOffersNoTryAgain() {
        let recent = JumpRecovery(sessionID: "s1", issue: .unsafePath, isRecent: true)
        #expect(recent.buttons(canRetry: true).isEmpty)
        #expect(JumpIssue.unsafePath.message.contains("control character"))
    }

    /// Routing only: the same session goes to the notice before its originator is known and to VS Code
    /// after. Reading the originator again is covered by the store tests.
    @Test func onceTheOriginatorIsKnownTheSameJumpRoutesToVSCode() {
        let rec = JumpRecorder()
        var s = live("019a-b", agent: "codex", cwd: "/work/app")
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.urls.isEmpty)
        s.originator = "codex_vscode"
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/app"])
    }

    @Test func terminalTabFoundDoesNothingMore() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["__CFBundleIdentifier": "com.apple.Terminal"]), io: rec.io) {
            outcomes.append($0)
        }
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].exe == "/usr/bin/osascript")
        #expect(rec.runs[0].args[1].contains(#"tty of tab tabNumber of targetWindow is "/dev/ttys001""#))
        #expect(rec.apps.isEmpty)  // nothing happens until the script answers
        rec.finishRun(0, output: "true\n")
        #expect(rec.apps.isEmpty)
        #expect(outcomes == [nil])
    }

    @Test func terminalScriptChecksTheFrontWindowAndSelectedTTYAfterRequestingFocus() throws {
        let script = Jumper.terminalScript("ttys004")
        let select = try #require(script.range(of: "set selected tab of targetWindow to tab tabNumber of targetWindow"))
        let verify = try #require(script.range(of: "if frontmost and frontmost of targetWindow"))
        let success = try #require(script.range(of: #"if tty of selected tab of targetWindow is "/dev/ttys004" then return true"#))
        #expect(select.upperBound < verify.lowerBound && verify.upperBound < success.lowerBound)
        #expect(script.components(separatedBy: "return true").count == 2)
    }

    @Test func iTermScriptChecksTheFrontWindowAndCurrentSessionTTYAfterRequestingFocus() throws {
        let script = Jumper.itermScript("ttys004")
        let activation = try #require(script.range(of: "activate"))
        let verify = try #require(script.range(of: "if frontmost and (exists current window)"))
        let success = try #require(script.range(of: #"if tty of current session of current window is "/dev/ttys004" then return true"#))
        #expect(activation.upperBound < verify.lowerBound && verify.upperBound < success.lowerBound)
        #expect(script.components(separatedBy: "return true").count == 2)
    }

    @Test func iTermFocusMissActivatesTheAppAndReportsTheTabUnavailable() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "iTerm.app"]), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0, output: "false\n")
        #expect(outcomes == [.tabUnavailable])
        #expect(rec.apps.map(\.bundle) == ["com.googlecode.iterm2"])
    }

    @Test func terminalTabNotFoundFallsBackToActivatingTheApp() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "Apple_Terminal"]), io: rec.io) {
            outcomes.append($0)
        }
        rec.finishRun(0, output: "false\n")
        #expect(outcomes == [.tabUnavailable])
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(rec.apps[0].urls.isEmpty)
    }

    @Test func aFailedTabSelectionFinishesAfterTheFallbackActivation() throws {
        let rec = JumpRecorder()
        var io = rec.io
        var activate: ((Bool) -> Void)?
        io.openApp = { _, _, done in activate = done }
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "Apple_Terminal"]), io: io) { outcomes.append($0) }
        rec.finishRun(0, output: "false\n")
        #expect(outcomes.isEmpty)
        let didActivate = try #require(activate)
        didActivate(true)
        #expect(outcomes == [.tabUnavailable])
    }

    @Test func automationDenialHasItsOwnRecovery() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "Apple_Terminal"]), io: rec.io) {
            outcomes.append($0)
        }
        rec.finishRun(0, code: 1, output: "Not authorized to send Apple events to Terminal. (-1743)")
        #expect(outcomes == [.automationDenied])
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
    }

    @Test func itermAutomationDenialHasItsOwnRecovery() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "iTerm.app"]), io: rec.io) {
            outcomes.append($0)
        }
        rec.finishRun(0, code: 1, output: "Not authorized to send Apple events to iTerm2. (-1743)")
        #expect(outcomes == [.automationDenied])
        #expect(rec.apps.map(\.bundle) == ["com.googlecode.iterm2"])
    }

    @Test func noTtyInITermBringsTheAppForwardWithoutANotice() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "iTerm.app"]), io: rec.io) { outcomes.append($0) }
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.googlecode.iterm2"])
        #expect(outcomes == [nil])
    }

    @Test func noTtyWithAnAppThatCannotOpenIsReported() {
        let rec = JumpRecorder()
        rec.canOpenApp = false
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "iTerm.app"]), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.appUnavailable])
    }

    /// A headless `claude -p` run from a Bash tool has Terminal's bundle id and no tty. The tab in
    /// front is not its tab, so Terminal is not brought forward.
    @Test(arguments: [nil, "", "??"])
    func aClaudeSessionWithNoTtyInTerminalIsReportedNotActivated(tty: String?) {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(tty: tty, env: ["TERM_PROGRAM": "Apple_Terminal", "__CFBundleIdentifier": "com.apple.Terminal"]),
                    io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.tabUnavailable])
        #expect(rec.untouched)
        #expect(rec.traces.contains { $0.contains("route=terminal-no-tty") })
    }

    @Test func aClaudeSessionInTerminalWithATtyStillGetsItsTab() {
        let rec = JumpRecorder()
        Jumper.jump(to: live(tty: "ttys004", env: ["TERM_PROGRAM": "Apple_Terminal"]), io: rec.io)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys004"))
    }

    @Test func aClaudeSessionInTmuxWithNoTtyStillUsesTheTmuxPath() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let env = ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%7", "TERM_PROGRAM": "Apple_Terminal"]
        Jumper.jump(to: live(env: env), io: rec.io)
        #expect(rec.runs.first?.args == ["-S", "/tmp/tmux-501/default", "switch-client", "-t", "%7"])
    }

    @Test func aFailedScriptAlsoFallsBack() {
        let rec = JumpRecorder()
        Jumper.jump(to: live(tty: "ttys001", env: ["TERM_PROGRAM": "iTerm.app"]), io: rec.io)
        #expect(rec.runs[0].args[1].contains(#"tell application "iTerm2""#))
        rec.finishRun(0, code: 1, output: "true")
        #expect(rec.apps.map(\.bundle) == ["com.googlecode.iterm2"])
    }

    @Test func aTtyWithOddCharactersNeverReachesAScript() {
        let rec = JumpRecorder()
        Jumper.jump(to: live(tty: #"x" & (do shell script "id")"#, env: ["TERM_PROGRAM": "Apple_Terminal"]), io: rec.io)
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
    }

    @Test func tmuxCommandsRunOneAfterAnother() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let env = ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%7", "TERM_PROGRAM": "Apple_Terminal"]
        Jumper.jump(to: live(tty: "ttys001", env: env), io: rec.io)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args == ["-S", "/tmp/tmux-501/default", "switch-client", "-t", "%7"])
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])  // in tmux: no tab script
        rec.finishRun(0)
        #expect(rec.runs[1].args == ["-S", "/tmp/tmux-501/default", "select-window", "-t", "%7"])
        rec.finishRun(1)
        #expect(rec.runs[2].args == ["-S", "/tmp/tmux-501/default", "select-pane", "-t", "%7"])
        rec.finishRun(2)
        #expect(rec.runs.count == 3)
    }

    @Test func tmuxWithoutABinaryDoesNothing() {
        let rec = JumpRecorder()
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "Apple_Terminal"]
        Jumper.jump(to: live(env: env), io: rec.io)
        #expect(rec.runs.isEmpty)
    }

    @Test func tmuxPaneMissWithTheHostAppBroughtForwardIsOnlyTraced() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux", "/opt/homebrew/bin/wezterm"]
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        #expect(rec.runs.map(\.exe) == ["/opt/homebrew/bin/tmux", "/opt/homebrew/bin/wezterm"])
        rec.finishRun(1)
        #expect(outcomes.isEmpty)
        rec.finishRun(0, code: 1)
        rec.finishRun(2)
        rec.finishRun(3)
        #expect(outcomes == [nil], "the app is in front: nothing to recover")
        let all = rec.traces.joined(separator: "\n")
        #expect(all.contains("tmux switch-client exit=1") && all.contains("tmux focused=false host=ok issue=none"))
    }

    @Test func tmuxPaneMissWithNoHostAppReportsThePane() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0, code: 1)
        rec.finishRun(1)
        rec.finishRun(2)
        #expect(outcomes == [.paneUnavailable])
    }

    @Test func tmuxSuccessReportsNothing() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "Apple_Terminal"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0)
        rec.finishRun(1)
        rec.finishRun(2)
        #expect(outcomes == [nil])
    }

    @Test func tmuxSuccessWithAWezTermPaneFailureIsOnlyTraced() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux", "/opt/homebrew/bin/wezterm"]
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0)
        rec.finishRun(2)
        rec.finishRun(3)
        #expect(outcomes.isEmpty)
        rec.finishRun(1, code: 1)
        #expect(outcomes == [nil])
    }

    @Test func tmuxSuccessWithAnUnavailableTerminalReportsRecovery() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/tmux"]
        rec.canOpenApp = false
        let env = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "Apple_Terminal"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0)
        rec.finishRun(1)
        rec.finishRun(2)
        #expect(outcomes == [.appUnavailable])
    }

    @Test func weztermAndKittyUseTheirOwnCLIAndStillActivate() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/wezterm", "/Applications/kitty.app/Contents/MacOS/kitty"]
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]), io: rec.io)
        #expect(rec.runs[0].exe == "/opt/homebrew/bin/wezterm")
        #expect(rec.runs[0].args == ["cli", "activate-pane", "--pane-id", "3"])
        #expect(rec.apps.map(\.bundle) == ["com.github.wez.wezterm"])
        Jumper.jump(to: live(env: ["__CFBundleIdentifier": "net.kovidgoyal.kitty", "KITTY_WINDOW_ID": "9"]), io: rec.io)
        #expect(rec.runs[1].args == ["@", "focus-window", "--match", "id:9"])
    }

    @Test func weztermWithoutTheBinaryJustActivates() {
        let rec = JumpRecorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]), io: rec.io) { outcomes.append($0) }
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.count == 1)
        #expect(outcomes == [nil], "the app is in front: no notice")
    }

    @Test func weztermWithoutAPaneVariableJustActivates() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/wezterm"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "WezTerm"]), io: rec.io) { outcomes.append($0) }
        #expect(rec.runs.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.github.wez.wezterm"])
        #expect(outcomes == [nil])
    }

    @Test func kittyFailureWithTheAppForwardIsOnlyTraced() {
        let rec = JumpRecorder()
        rec.executables = ["/Applications/kitty.app/Contents/MacOS/kitty"]
        var outcomes: [JumpIssue?] = []
        let env = ["__CFBundleIdentifier": "net.kovidgoyal.kitty", "KITTY_WINDOW_ID": "9"]
        Jumper.jump(to: live("k1", env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0, code: 1, output: "Remote control is disabled")
        #expect(outcomes == [nil])
        #expect(rec.apps.map(\.bundle) == ["net.kovidgoyal.kitty"])
        #expect(rec.traces.contains { $0.contains("session=k1") && $0.contains("exit=1") })
    }

    @Test func kittyWithTheAppAndTheCLIBothFailingIsReported() {
        let rec = JumpRecorder()
        rec.executables = ["/Applications/kitty.app/Contents/MacOS/kitty"]
        rec.canOpenApp = false
        var outcomes: [JumpIssue?] = []
        let env = ["__CFBundleIdentifier": "net.kovidgoyal.kitty", "KITTY_WINDOW_ID": "9"]
        Jumper.jump(to: live(env: env), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0, code: 1)
        #expect(outcomes == [.appUnavailable])
    }

    @Test func aPaneSelectedByTheCLIIsSuccessEvenIfTheAppDidNotOpen() {
        let rec = JumpRecorder()
        rec.executables = ["/opt/homebrew/bin/wezterm"]
        rec.canOpenApp = false
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]), io: rec.io) { outcomes.append($0) }
        rec.finishRun(0)
        #expect(outcomes == [nil])
    }

    @Test func everyFallbackRouteTracesTheSessionAndRoute() {
        let cases: [(env: [String: String], executables: Set<String>)] = [
            (["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"], []),
            (["__CFBundleIdentifier": "net.kovidgoyal.kitty", "KITTY_WINDOW_ID": "9"], []),
            (["TERM_PROGRAM": "vscode"], []),
            (["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "Apple_Terminal"], []),
        ]
        for c in cases {
            let rec = JumpRecorder()
            rec.executables = c.executables
            Jumper.jump(to: live("s9", env: c.env), io: rec.io)
            #expect(rec.traces.contains { $0.hasPrefix("jump session=s9: route=fallback-app") }, "\(c.env)")
        }
    }

    @Test func editorsOpenTheRepoRootOrElseTheCwd() {
        let rec = JumpRecorder()
        rec.roots["/work/app/sub"] = URL(fileURLWithPath: "/work/app")
        Jumper.jump(to: live(cwd: "/work/app/sub", env: ["TERM_PROGRAM": "vscode"]), io: rec.io)
        #expect(rec.apps[0].bundle == "com.microsoft.VSCode")
        #expect(rec.apps[0].urls.map(\.path) == ["/work/app"])
        Jumper.jump(to: live(cwd: "/elsewhere", env: ["TERM_PROGRAM": "vscode"]), io: rec.io)
        #expect(rec.apps[1].urls.map(\.path) == ["/elsewhere"])
    }

    @Test func noKnownAppDoesNothing() {
        let rec = JumpRecorder()
        Jumper.jump(to: live(), io: rec.io)
        #expect(rec.untouched)
    }

    @Test func scriptAnswers() {
        #expect(Jumper.scriptFound(code: 0, output: "true\n"))
        #expect(!Jumper.scriptFound(code: 0, output: "false\n"))
        #expect(!Jumper.scriptFound(code: 0, output: ""))
        #expect(!Jumper.scriptFound(code: 1, output: "true"))
        #expect(!Jumper.scriptFound(code: -1, output: ""))
    }

    @Test(arguments: [(Int32(0), "false\n"), (Int32(0), ""), (Int32(1), "execution error: not allowed (-1743)"), (Int32(-1), "")])
    func runScriptReportsANonTrueResultAndSaysItFellBack(_ result: (code: Int32, output: String)) {
        let rec = JumpRecorder()
        var answers: [JumpIssue?] = []
        Jumper.runScript("SCRIPT-BODY-MARKER", route: "terminal-script", session: "s1", io: rec.io) { answers.append($0) }
        #expect(rec.runs.count == 1)
        #expect(answers.isEmpty, "nothing is reported until osascript ends")
        rec.finishRun(0, code: result.code, output: result.output)
        #expect(answers == [result.output.contains("(-1743)") ? .automationDenied : .tabUnavailable])
        #expect(rec.traces.count == 1)
        let trace = rec.traces[0]
        #expect(trace.contains("session=s1") && trace.contains("route=terminal-script"))
        #expect(trace.contains("exit=\(result.code)") && trace.contains("found=false") && trace.contains("fallback=true"))
        #expect(!trace.contains("SCRIPT-BODY-MARKER"), "the script is never logged")
    }

    @Test func runScriptReportsATrueResultWithoutFallingBack() {
        let rec = JumpRecorder()
        var answers: [JumpIssue?] = []
        Jumper.runScript("x", route: "iterm-script", session: "s2", io: rec.io) { answers.append($0) }
        rec.finishRun(0, output: "true\n")
        #expect(answers == [nil])
        #expect(rec.traces.first?.contains("found=true") == true)
        #expect(rec.traces.first?.contains("fallback=false") == true)
    }

    @Test func theTracedOutputIsTrimmedOnOneLineAndShort() {
        #expect(Jumper.traceText("  false \n") == "false")
        #expect(Jumper.traceText("a\nb\n\nc") == "a b c")
        #expect(Jumper.traceText(String(repeating: "x", count: 500)).count == 120)
    }

    @Test func aTerminalJumpTracesItsRouteAndWhyItFellBack() {
        let rec = JumpRecorder()
        Jumper.jump(to: live("s3", tty: "ttys004", env: ["__CFBundleIdentifier": "com.apple.Terminal", "OPENAI_API_KEY": "sk-secret"]),
                    io: rec.io)
        rec.finishRun(0, output: "false\n")
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        let all = rec.traces.joined(separator: "\n")
        #expect(all.contains("session=s3") && all.contains("tty=ttys004") && all.contains("bundle=com.apple.Terminal"))
        #expect(all.contains("route=terminal-script") && all.contains("route=fallback-app"))
        #expect(!all.contains("sk-secret") && !all.contains("tell application"))
    }
}

@Suite struct CodexLocatorTests {
    private func makeExtensions(_ layout: [(dir: String, executable: Bool)]) -> URL {
        let root = TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-ext-\(UUID().uuidString)", isDirectory: true)
        for (dir, executable) in layout {
            let bin = root.appendingPathComponent(dir).appendingPathComponent("bin/darwin-arm64", isDirectory: true)
            try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let file = bin.appendingPathComponent("codex")
            try? Data("#!/bin/sh\n".utf8).write(to: file)
            try? FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path)
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func picksTheNumericallyNewestOfThree() {
        let root = makeExtensions([
            ("openai.chatgpt-26.9.1-darwin-arm64", true),
            ("openai.chatgpt-26.10.0-darwin-arm64", true),
            ("openai.chatgpt-9.99.0-darwin-arm64", true),
        ])
        let found = Jumper.codexBinary(extensions: root)
        #expect(found?.path.contains("openai.chatgpt-26.10.0-darwin-arm64") == true)
        #expect(found?.lastPathComponent == "codex")
    }

    @Test func ignoresANonExecutableFile() {
        let root = makeExtensions([
            ("openai.chatgpt-26.9.1-darwin-arm64", true),
            ("openai.chatgpt-26.10.0-darwin-arm64", false),
        ])
        #expect(Jumper.codexBinary(extensions: root)?.path.contains("26.9.1") == true)
        let none = makeExtensions([("openai.chatgpt-1.0.0-darwin-arm64", false)])
        #expect(Jumper.codexBinary(extensions: none) == nil)
    }

    @Test func ignoresOtherExtensions() {
        let root = makeExtensions([("someone.else-99.0.0", true)])
        #expect(Jumper.codexBinary(extensions: root) == nil)
    }

    @Test func emptyOrMissingDirectoryGivesNil() {
        #expect(Jumper.codexBinary(extensions: makeExtensions([])) == nil)
        #expect(Jumper.codexBinary(extensions: URL(fileURLWithPath: "/nonexistent/bellhop-ext")) == nil)
    }

    @Test func versionOrderIsNumeric() {
        #expect(Jumper.versionLess("26.9.1", "26.10.0"))
        #expect(!Jumper.versionLess("26.10.0", "26.9.1"))
        #expect(Jumper.versionLess("1.0", "1.0.1"))
    }
}

@Suite struct NoBlockingCallsTests {
    @Test(arguments: ["Jumper.swift", "CodexHooks.swift", "Run.swift", "TaskLauncher.swift"])
    func sourceHasNoBlockingWaitOrInProcessAppleScript(_ file: String) throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Bellhop")
        let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
        #expect(!text.contains("waitUntilExit"))
        #expect(!text.contains("NSAppleScript"))
    }
}

private final class ArmedJumpDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(TimeInterval, DispatchWorkItem)] = []

    func record(_ seconds: TimeInterval, _ work: DispatchWorkItem) {
        lock.withLock { entries.append((seconds, work)) }
    }

    var first: (TimeInterval, DispatchWorkItem)? { lock.withLock { entries.first } }
}

@Suite struct JumperProcessSafetyTests {
    private let neverFires = Run.Schedule { _, _ in }

    private func makeScript(_ body: String, in dir: URL, name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func makeScratch() throws -> URL {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-jump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func releaseFifo(_ path: String, stopWhen done: @escaping @Sendable () -> Bool) async -> Bool {
        await Task.detached {
            while true {
                let fd = open(path, O_WRONLY | O_NONBLOCK)
                if fd >= 0 {
                    close(fd)
                    return true
                }
                guard errno == ENXIO, !done() else { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }.value
    }

    @Test func childEnvironmentKeepsAllowlistedKeysAndDropsSecrets() {
        let parent: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "HOME": "/Users/example",
            "USER": "example",
            "LOGNAME": "example",
            "TMPDIR": "/var/folders/x/T/",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LC_CTYPE": "UTF-8",
            "TERM": "xterm-256color",
            "TMUX": "/tmp/tmux-501/default,100,0",
            "TMUX_TMPDIR": "/tmp/tmux-custom",
            "WEZTERM_UNIX_SOCKET": "/tmp/wezterm.sock",
            "KITTY_LISTEN_ON": "unix:/tmp/kitty.sock",
            "XDG_RUNTIME_DIR": "/tmp/runtime",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "OPENAI_API_KEY": "sk-openai-secret",
            "SSH_AUTH_SOCK": "/tmp/ssh.sock",
        ]
        let filtered = Jumper.childEnvironment(from: parent)
        for key in Jumper.childEnvironmentKeys {
            #expect(filtered[key] == parent[key], "\(key) should pass through")
        }
        for secret in ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "SSH_AUTH_SOCK"] {
            #expect(filtered[secret] == nil, "\(secret) must not reach jump helpers")
        }
        #expect(Jumper.childEnvironment(from: [:]).isEmpty)
        #expect(Jumper.childEnvironment(from: ["PATH": "/usr/bin"]) == ["PATH": "/usr/bin"])
        #expect(Set(Jumper.childEnvironment().keys).isSubset(of: Set(Jumper.childEnvironmentKeys)))
    }

    @Test func liveJumpIOStripsUnlistedEnvironmentVariables() async {
        let parent = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/example",
            "TMUX": "/tmp/tmux.sock,1,0",
            "WEZTERM_UNIX_SOCKET": "/tmp/wezterm.sock",
            "KITTY_LISTEN_ON": "unix:/tmp/kitty.sock",
            "AWS_SECRET_ACCESS_KEY": "secret-aws",
            "GITHUB_TOKEN": "ghp_secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
        ]
        let io = JumpIO.live(schedule: neverFires, environment: { Jumper.childEnvironment(from: parent) })
        let (code, output): (Int32, String) = await withCheckedContinuation { cont in
            io.run("/usr/bin/env", []) { cont.resume(returning: ($0, $1)) }
        }
        #expect(code == 0)
        #expect(output.contains("PATH=/usr/bin:/bin"))
        #expect(output.contains("TMUX=/tmp/tmux.sock,1,0"))
        #expect(output.contains("WEZTERM_UNIX_SOCKET=/tmp/wezterm.sock"))
        #expect(output.contains("KITTY_LISTEN_ON=unix:/tmp/kitty.sock"))
        #expect(!output.contains("AWS_SECRET_ACCESS_KEY"))
        #expect(!output.contains("GITHUB_TOKEN"))
        #expect(!output.contains("ANTHROPIC_API_KEY"))
        #expect(!output.contains("secret-aws"))
    }

    @MainActor @Test func hungJumpTimesOutAndDoesNotWedgeSubsequentJumps() async throws {
        let dir = try makeScratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hung = try makeScript("exec /bin/sleep 600", in: dir, name: "hung.sh")
        let ok = try makeScript("echo true", in: dir, name: "ok.sh")

        let armed = ArmedJumpDeadline()
        let schedule = Run.Schedule { seconds, work in armed.record(seconds, work) }
        let liveIO = JumpIO.live(schedule: schedule)
        var launchCount = 0
        var exits: [Int32] = []
        var io = liveIO
        io.openApp = { _, _, done in done?(true) }
        io.runWithHandle = { _, _, handle, done in
            launchCount += 1
            let script = launchCount == 1 ? hung : ok
            liveIO.runWithHandle?(script, [], handle) { code, output in
                exits.append(code)
                done?(code, output)
            }
        }

        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let controller = IslandController(store: store, history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.scheduleClose = { _, _ in }
        controller.jumpIO = io

        let s1 = live("s1", tty: "ttys001", env: ["__CFBundleIdentifier": "com.apple.Terminal"])
        let s2 = live("s2", tty: "ttys002", env: ["__CFBundleIdentifier": "com.apple.Terminal"])
        controller.jump(s1)
        try await mainActorWait { armed.first != nil }
        let (seconds, work) = try #require(armed.first)
        #expect(seconds == Jumper.commandTimeout)
        work.perform()
        try await mainActorWait { controller.ui.jumpRecovery?.sessionID == "s1" }
        #expect(controller.ui.jumpRecovery?.issue == .tabUnavailable)
        #expect(exits == [SIGTERM])

        controller.jump(s2)
        try await mainActorWait { exits.count == 2 }
        #expect(exits == [SIGTERM, 0])
        #expect(controller.ui.jumpRecovery == nil)
    }

    @MainActor @Test func supersedingJumpCancelsHungPredecessorAndRunsPendingJump() async throws {
        let dir = try makeScratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hung = try makeScript("exec /bin/sleep 600", in: dir, name: "hung.sh")
        let ok = try makeScript("echo true", in: dir, name: "ok.sh")

        let liveIO = JumpIO.live(schedule: neverFires)
        var launchCount = 0
        var fallbackCount = 0
        var exits: [Int32] = []
        var io = liveIO
        io.openApp = { _, _, done in
            fallbackCount += 1
            done?(true)
        }
        io.runWithHandle = { _, _, handle, done in
            launchCount += 1
            let script = launchCount == 1 ? hung : ok
            liveIO.runWithHandle?(script, [], handle) { code, output in
                exits.append(code)
                done?(code, output)
            }
        }

        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let controller = IslandController(store: store, history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.scheduleClose = { _, _ in }
        controller.jumpIO = io

        let s1 = live("s1", tty: "ttys001", env: ["__CFBundleIdentifier": "com.apple.Terminal"])
        let s2 = live("s2", tty: "ttys002", env: ["__CFBundleIdentifier": "com.apple.Terminal"])
        controller.jump(s1)
        try await mainActorWait { launchCount == 1 }
        controller.jump(s2)
        try await mainActorWait { exits.count == 2 }
        #expect(exits == [SIGTERM, 0])
        #expect(fallbackCount == 0, "a cancelled jump must not steal focus with its fallback app")
        #expect(controller.ui.jumpRecovery == nil)
    }

    @MainActor @Test func concurrentSiblingSubprocessesOfOneJumpDoNotCancelEachOther() async throws {
        let dir = try makeScratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tmuxFifo = dir.appendingPathComponent("tmux.fifo").path
        let weztermFifo = dir.appendingPathComponent("wezterm.fifo").path
        try #require(mkfifo(tmuxFifo, 0o600) == 0)
        try #require(mkfifo(weztermFifo, 0o600) == 0)
        let hung = try makeScript("exec /bin/sleep 600", in: dir, name: "hung.sh")

        let sessionEnv = ["TMUX": "/tmp/s,1,0", "TMUX_PANE": "%1", "TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"]
        let liveIO = JumpIO.live(schedule: neverFires)

        // Positive: sibling tmux and wezterm commands share one cancellation scope and run concurrently.
        let scope = JumpCancellation()
        var handles: [Run.Handle] = []
        var runCount = 0
        var finished = false
        var outcome: JumpIssue? = .appUnavailable
        var io = liveIO
        io.isExecutable = { $0 == "/opt/homebrew/bin/tmux" || $0 == "/opt/homebrew/bin/wezterm" }
        io.openApp = { _, _, done in done?(true) }
        io.runWithHandle = { exe, args, handle, done in
            runCount += 1
            if let handle { handles.append(handle) }
            if exe.hasSuffix("/tmux"), args.contains("switch-client") {
                liveIO.runWithHandle?("/bin/cat", [tmuxFifo], handle, done)
            } else if exe.hasSuffix("/wezterm") {
                liveIO.runWithHandle?("/bin/cat", [weztermFifo], handle, done)
            } else {
                liveIO.runWithHandle?("/usr/bin/true", [], handle, done)
            }
        }
        Jumper.jump(to: live("sib", env: sessionEnv), io: io.scoped(to: scope)) { issue in
            outcome = issue
            finished = true
        }
        try await mainActorWait { handles.count == 2 }
        #expect(!scope.isCancelled)
        let tmuxHandle = handles[0]
        let weztermHandle = handles[1]
        try #require(tmuxHandle.hasAttachedProcess && weztermHandle.hasAttachedProcess)
        async let releasedTmux = releaseFifo(tmuxFifo) { !tmuxHandle.hasAttachedProcess }
        async let releasedWezterm = releaseFifo(weztermFifo) { !weztermHandle.hasAttachedProcess }
        let (tmuxDone, weztermDone) = await (releasedTmux, releasedWezterm)
        #expect(tmuxDone && weztermDone)
        try await mainActorWait { finished }
        #expect(outcome == nil)
        #expect(runCount == 4, "all three tmux steps and wezterm complete without cancelling each other")

        // Negative: cancelling the scope stops both concurrent siblings and skips remaining tmux steps.
        let cancelScope = JumpCancellation()
        var cancelLaunches = 0
        var cancelExits: [Int32] = []
        var cancelFinished = false
        var cancelIO = liveIO
        cancelIO.isExecutable = { $0 == "/opt/homebrew/bin/tmux" || $0 == "/opt/homebrew/bin/wezterm" }
        cancelIO.openApp = { _, _, done in done?(true) }
        cancelIO.runWithHandle = { _, _, handle, done in
            cancelLaunches += 1
            liveIO.runWithHandle?(hung, [], handle) { code, output in
                cancelExits.append(code)
                done?(code, output)
            }
        }
        Jumper.jump(to: live("sib-cancel", env: sessionEnv), io: cancelIO.scoped(to: cancelScope)) { _ in
            cancelFinished = true
        }
        try await mainActorWait { cancelLaunches == 2 }
        cancelScope.cancel()
        try await mainActorWait { cancelFinished }
        #expect(cancelLaunches == 2, "remaining tmux commands are skipped once cancelled")
        #expect(cancelExits == [SIGTERM, SIGTERM])
    }
}
