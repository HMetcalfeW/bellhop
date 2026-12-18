import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The restart model's state machine against fakes of every seam. The fake holds each completion until
// the test fires it, like the real asynchronous ones, and nothing here signals a process, opens a
// terminal or reads a clock.

private final class RestartFake {
    var sessions: [AgentSession]
    var contexts: [String: RestartContext] = [:]
    var clock = restartNow
    var preflightIssue: JumpIssue?
    var preflights: [String] = []
    var stops: [(request: StopRequest, recheck: SessionRestartModel.Recheck, done: (StopOutcome) -> Void)] = []
    var resumes: [(entry: HistoryEntry, done: (JumpIssue?) -> Void)] = []
    /// Every timer the model asked for; a test fires one by hand, so no clock is read.
    var timers: [(delay: TimeInterval, fire: () -> Void)] = []
    var logs: [String] = []

    init(_ sessions: [AgentSession]) {
        self.sessions = sessions
        for s in sessions { contexts[s.id] = restartContext(s) }
    }

    /// A model over the fake with one change per harness, written ten minutes before `clock`.
    func model() -> SessionRestartModel {
        let at = restartAt(-600)
        return SessionRestartModel(
            stop: { self.stops.append(($0, $1, $2)) },
            resume: { self.resumes.append(($0, $1)) },
            preflight: { self.preflights.append($0.id); return self.preflightIssue },
            sessions: { self.sessions },
            now: { self.clock },
            contextFor: { self.contexts[$0] },
            after: { self.timers.append(($0, $1)) },
            log: { self.logs.append($0) },
            tracker: StaleTracker(changes: [
                SettingsChange(harness: .claude, label: "Model", at: at, exempt: nil),
                SettingsChange(harness: .codex, label: "Model", at: at, exempt: nil),
            ]))
    }

    func update(_ id: String, _ change: (inout AgentSession) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&sessions[i])
    }

    func remove(_ id: String) { sessions.removeAll { $0.id == id } }

    /// Everything a refusal must leave untouched.
    var untouched: Bool { stops.isEmpty && resumes.isEmpty && preflights.isEmpty }
}

private func twoClaude() -> RestartFake { RestartFake([restartClaude("a"), restartClaude("b")]) }

/// Click Restart, confirm, and let the stop engine ask its recheck: the engine's own path.
private func startRestart(_ model: SessionRestartModel, _ id: String) {
    model.restart(id)
    model.confirm()
}

@Suite("SessionRestartModel") struct SessionRestartModelTests {
    // MARK: the flow

    @Test("Restart opens a question and stops nothing; cancel closes it")
    func restartOnlyAsks() {
        let fake = twoClaude()
        let model = fake.model()
        model.restart("a")
        #expect(model.progress(for: "a") == .confirming)
        #expect(model.confirmingID == "a")
        #expect(fake.untouched)
        model.cancel()
        #expect(model.progress(for: "a") == nil)
        #expect(model.confirmingID == nil)
        model.confirm()
        #expect(fake.untouched)
    }

    @Test("confirming preflights, stops once with the session's facts, then resumes the captured entry")
    func claudeFlow() throws {
        let fake = RestartFake([restartClaude("a", cwd: "/work/app")])
        let model = fake.model()
        startRestart(model, "a")
        #expect(fake.preflights == ["a"])
        #expect(model.progress(for: "a") == .stopping)
        #expect(model.runningID == "a")
        let stop = try #require(fake.stops.first)
        #expect(fake.stops.count == 1)
        #expect(stop.request == StopRequest(
            sessionID: "a", agent: .claude, pid: 4_100, pidStart: restartAt(-3_600), tty: "ttys001", thread: nil,
            pin: nil, tuiBound: false, hints: .init()))
        #expect(stop.recheck(restartTarget(restartClaude("a"))))
        #expect(fake.resumes.isEmpty)

        stop.done(.exited)
        #expect(model.progress(for: "a") == .resuming)
        let resume = try #require(fake.resumes.first)
        #expect(fake.resumes.count == 1)
        #expect(resume.entry.id == "a")
        #expect(resume.entry.agent == "claude")
        #expect(resume.entry.cwd == "/work/app")
        #expect(resume.entry.title == "Fix login redirect")

        resume.done(nil)
        #expect(model.progress(for: "a") == .done)
        #expect(model.runningID == nil)
        #expect(fake.stops.count == 1)
    }

    @Test("a Codex thread asks the engine for its thread and the TUI the store pinned")
    func codexRequest() throws {
        var s = restartCodex("x1")
        s.tuiBound = true
        let fake = RestartFake([s])
        let pin = CodexTerminals.Identity(pid: 4_200, started: restartAt(-3_000))
        fake.contexts["x1"] = RestartContext(pid: 4_200, recordedStart: nil, pin: pin, tty: "ttys002",
                                             jumpHints: .init(movedOn: [CodexTerminals.Identity(pid: 9, started: restartAt(-9))]))
        let model = fake.model()
        startRestart(model, "x1")
        let request = try #require(fake.stops.first).request
        #expect(request.agent == .codex)
        #expect(request.thread == "x1")
        #expect(request.pid == 4_200)
        #expect(request.pidStart == restartAt(-3_000))
        #expect(request.pin == pin)
        #expect(request.tty == "ttys002")
        #expect(request.tuiBound)
        #expect(request.hints.movedOn.count == 1)
    }

    @Test("a process that exited or was already gone is resumed", arguments: [StopOutcome.exited, .alreadyGone])
    func exitedResumes(_ outcome: StopOutcome) {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(outcome)
        #expect(fake.resumes.count == 1)
        #expect(model.progress(for: "a") == .resuming)
    }

    @Test("a stop that did not happen shows the failure, resumes nothing and never stops again", arguments: [
        (StopOutcome.refused(.unverified), RestartFailure.unverified),
        (.refused(.changed), .changed),
        (.didNotExit, .didNotExit),
        (.denied, .denied),
    ])
    func stopFailures(_ outcome: StopOutcome, _ failure: RestartFailure) {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(outcome)
        #expect(model.progress(for: "a") == .failed(failure))
        #expect(fake.resumes.isEmpty)
        #expect(model.runningID == nil)
        // No escalation: the only way to a second stop is a new click and a new confirmation.
        model.confirm()
        #expect(fake.stops.count == 1)
        #expect(fake.resumes.isEmpty)
    }

    @Test("after a failed stop a fresh click and confirmation is a new attempt")
    func retryAfterFailure() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.didNotExit)
        model.restart("a")
        #expect(model.progress(for: "a") == .confirming)
        #expect(fake.stops.count == 1)
        model.confirm()
        #expect(fake.stops.count == 2)
        fake.stops[1].done(.exited)
        #expect(fake.resumes.count == 1)
    }

    @Test("a second answer for the same stop or resume changes nothing")
    func duplicateCompletions() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.stops[0].done(.exited)
        fake.stops[0].done(.didNotExit)
        #expect(fake.resumes.count == 1)
        fake.resumes[0].done(nil)
        fake.resumes[0].done(.terminalLaunchFailed)
        #expect(model.progress(for: "a") == .done)
    }

    // MARK: preflight

    @Test("a preflight failure stops nothing and says nothing was stopped", arguments: [
        JumpIssue.codexCommandMissing, .automationDenied, .invalidSessionID,
    ])
    func preflightFails(_ issue: JumpIssue) {
        let fake = twoClaude()
        fake.preflightIssue = issue
        let model = fake.model()
        startRestart(model, "a")
        #expect(model.progress(for: "a") == .failed(.preflight(issue)))
        #expect(fake.preflights == ["a"])
        #expect(fake.stops.isEmpty)
        #expect(fake.resumes.isEmpty)
        #expect(model.runningID == nil)
    }

    @Test("once the preflight passes again a fresh confirmation stops")
    func preflightRetry() {
        let fake = twoClaude()
        fake.preflightIssue = .codexCommandMissing
        let model = fake.model()
        startRestart(model, "a")
        fake.preflightIssue = nil
        startRestart(model, "a")
        #expect(fake.stops.count == 1)
    }

    // MARK: the race between click and signal

    @Test("the session turns busy before the engine's last check: the recheck says no, nothing is stopped")
    func recheckRace() throws {
        let cases: [(String, (inout AgentSession) -> Void, Verdict)] = [
            ("working", { $0.phase = .working }, .busy(.working)),
            ("question", { $0.attention = Attention(kind: .question, title: "Which?") }, .busy(.needsYou)),
            ("permission", { $0.attention = Attention(kind: .permission, title: "Run?"); $0.phase = .attention }, .busy(.needsYou)),
            ("subagent", { $0.subagents = [Subagent(id: "s", type: "general-purpose")] }, .busy(.subagents(1))),
            ("shell", { $0.shells = [BackgroundShell(id: "b", command: "sleep 9")] }, .busy(.background)),
            ("agent call", { $0.awaitedAgentCalls = ["t"] }, .busy(.working)),
            ("failed turn", { $0.phase = .error }, .busy(.failedTurn)),
        ]
        for (name, change, verdict) in cases {
            let fake = twoClaude()
            let model = fake.model()
            startRestart(model, "a")
            let stop = try #require(fake.stops.first, "\(name)")
            #expect(stop.recheck(restartTarget(restartClaude("a"))), "\(name): idle until it changed")
            fake.update("a", change)
            #expect(!stop.recheck(restartTarget(restartClaude("a"))), "\(name)")
            // The engine reports what the recheck decided, and signals nothing.
            stop.done(.refused(.changed))
            #expect(model.progress(for: "a") == .failed(.changed), "\(name)")
            #expect(model.verdict(for: "a") == verdict, "\(name)")
            #expect(fake.resumes.isEmpty, "\(name)")
            #expect(fake.stops.count == 1, "\(name)")
        }
    }

    @Test("a newer event with the same phase also fails the recheck")
    func recheckSeesNewEvent() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        let stop = try #require(fake.stops.first)
        // Past the quiet window and still idle, but not the row the click saw.
        fake.update("a") { $0.updatedAt = restartAt(-30) }
        #expect(model.verdict(for: "a") == .ready)
        #expect(!stop.recheck(restartTarget(restartClaude("a"))))
        stop.done(.refused(.changed))
        #expect(model.progress(for: "a") == .failed(.changed))
        #expect(fake.resumes.isEmpty)
    }

    @Test("a session the store dropped fails the recheck, and a stale clock does not matter")
    func recheckGone() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        let stop = try #require(fake.stops.first)
        fake.clock = restartAt(3_600)
        #expect(stop.recheck(restartTarget(restartClaude("a"))))
        fake.remove("a")
        #expect(!stop.recheck(restartTarget(restartClaude("a"))))
        fake.sessions.append(restartClaude("a"))
        fake.contexts["a"] = nil
        #expect(!stop.recheck(restartTarget(restartClaude("a"))))
    }

    @Test("the recheck does not count the restart itself as another restart")
    func recheckIgnoresItself() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        #expect(model.runningID == "a")
        #expect(try #require(fake.stops.first).recheck(restartTarget(restartClaude("a"))))
    }

    @Test("a session that turns busy between Restart and the confirming click is not stopped")
    func confirmRace() {
        let fake = twoClaude()
        let model = fake.model()
        model.restart("a")
        fake.update("a") { $0.phase = .working }
        model.confirm()
        #expect(model.progress(for: "a") == .failed(.changed))
        #expect(model.verdict(for: "a") == .busy(.working))
        #expect(fake.untouched)
    }

    @Test("a session the store can no longer vouch for at the confirming click is not stopped")
    func confirmUnverifiable() {
        let fake = twoClaude()
        let model = fake.model()
        model.restart("a")
        fake.contexts["a"] = nil
        model.confirm()
        #expect(model.progress(for: "a") == .failed(.unverified))
        #expect(fake.untouched)
    }

    @Test("a session that left the store before the confirming click drops the question")
    func confirmGone() {
        let fake = twoClaude()
        let model = fake.model()
        model.restart("a")
        fake.remove("a")
        model.confirm()
        #expect(model.progress(for: "a") == nil)
        #expect(model.rows().map(\.id) == ["b"])
        #expect(fake.untouched)
    }

    // MARK: eligibility at the click

    @Test("Restart does nothing on a session that is not idle or not available")
    func clickOnIneligible() {
        let fake = RestartFake([
            restartClaude("busy", phase: .working), restartCodex("editor", originator: "codex_vscode"),
            restartClaude("just", updated: restartNow), restartClaude("failed", phase: .error),
        ])
        var noTerminal = restartClaude("noterm")
        noTerminal.tty = nil
        fake.sessions.append(noTerminal)
        fake.contexts["noterm"] = restartContext(noTerminal)
        let model = fake.model()
        for id in ["busy", "editor", "just", "failed", "noterm", "missing"] {
            model.restart(id)
            #expect(model.progress(for: id) == nil, "\(id)")
        }
        model.confirm()
        #expect(model.confirmingID == nil)
        #expect(fake.untouched)
    }

    @Test("only one question is open at a time")
    func oneQuestion() {
        let fake = twoClaude()
        let model = fake.model()
        model.restart("a")
        model.restart("b")
        #expect(model.progress(for: "a") == nil)
        #expect(model.progress(for: "b") == .confirming)
        model.confirm()
        #expect(fake.stops.map(\.request.sessionID) == ["b"])
    }

    // MARK: one at a time

    @Test("a second restart while one runs is refused and does nothing")
    func oneAtATime() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        #expect(model.verdict(for: "b") == .busy(.otherRestart))
        #expect(model.rows().first { $0.id == "b" }?.verdict == .busy(.otherRestart))
        model.restart("b")
        model.confirm()
        #expect(model.progress(for: "b") == nil)
        model.restart("a")
        #expect(model.progress(for: "a") == .stopping)
        #expect(fake.stops.count == 1)
        #expect(fake.preflights == ["a"])

        // It is the same while the resume runs.
        fake.stops[0].done(.exited)
        model.restart("b")
        #expect(model.progress(for: "b") == nil)
        #expect(model.verdict(for: "b") == .busy(.otherRestart))

        // Once it is over the other session can go.
        fake.resumes[0].done(nil)
        model.restart("b")
        #expect(model.progress(for: "b") == .confirming)
        model.confirm()
        #expect(fake.stops.count == 2)
    }

    @Test("a restart that failed does not hold the other sessions back")
    func failureReleasesLock() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.denied)
        #expect(model.runningID == nil)
        #expect(model.verdict(for: "b") == .ready)
    }

    // MARK: resume failure

    @Test("a resume that failed after the stop keeps the row and a retry that stops nothing", arguments: [
        JumpIssue.automationDenied, .terminalLaunchFailed, .codexCommandMissing,
    ])
    func resumeFailure(_ issue: JumpIssue) throws {
        let fake = RestartFake([restartClaude("a", cwd: "/work/app")])
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.remove("a")
        fake.resumes[0].done(issue)
        #expect(model.progress(for: "a") == .failed(.resume(issue)))
        let row = try #require(model.rows().first)
        #expect(row.id == "a")
        #expect(!row.isOpen)
        #expect(row.progress == .failed(.resume(issue)))
        #expect(row.title == "Fix login redirect")
        #expect(row.cwd == "/work/app")

        // Resume Again: the same entry, once more, with no stop.
        model.resumeAgain("a")
        #expect(model.progress(for: "a") == .resuming)
        #expect(fake.resumes.count == 2)
        #expect(fake.resumes[1].entry == fake.resumes[0].entry)
        fake.resumes[1].done(issue)
        #expect(model.progress(for: "a") == .failed(.resume(issue)))
        model.resumeAgain("a")
        fake.resumes[2].done(nil)
        #expect(model.progress(for: "a") == .done)
        #expect(fake.stops.count == 1)
        #expect(fake.preflights == ["a"])
    }

    @Test("Resume Again does nothing except after a failed resume")
    func resumeAgainGuard() {
        let fake = twoClaude()
        let model = fake.model()
        model.resumeAgain("a")
        startRestart(model, "a")
        model.resumeAgain("a")
        #expect(fake.resumes.isEmpty)
        fake.stops[0].done(.didNotExit)
        model.resumeAgain("a")
        #expect(fake.resumes.isEmpty)
        model.restart("a")
        model.confirm()
        fake.stops[1].done(.exited)
        fake.resumes[0].done(nil)
        model.resumeAgain("a")
        #expect(fake.resumes.count == 1)
    }

    @Test("Resume Again waits for a restart that is running")
    func resumeAgainWhileRunning() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.resumes[0].done(.terminalLaunchFailed)
        startRestart(model, "b")
        model.resumeAgain("a")
        #expect(fake.resumes.count == 1)
        #expect(model.progress(for: "a") == .failed(.resume(.terminalLaunchFailed)))
    }

    @Test("Dismiss removes an outcome and never one that is running")
    func dismiss() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        model.dismiss("a")
        #expect(model.progress(for: "a") == .stopping)
        fake.stops[0].done(.exited)
        model.dismiss("a")
        #expect(model.progress(for: "a") == .resuming)
        fake.resumes[0].done(.automationDenied)
        fake.remove("a")
        model.dismiss("a")
        #expect(model.progress(for: "a") == nil)
        #expect(model.rows().map(\.id) == ["b"])
        #expect(fake.stops.count == 1)
        #expect(fake.resumes.count == 1)
    }

    // MARK: the session leaves the store

    @Test("the store dropping the session while it stops does not lose the restart, in either order")
    func disappearsMidRestart() throws {
        // The row goes first: the process exited before the engine said so.
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.remove("a")
        let held = try #require(model.rows().first { $0.id == "a" })
        #expect(!held.isOpen)
        #expect(held.progress == .stopping)
        fake.stops[0].done(.exited)
        #expect(model.rows().first { $0.id == "a" }?.progress == .resuming)
        fake.resumes[0].done(nil)
        #expect(model.progress(for: "a") == .done)
        #expect(model.rows().first { $0.id == "a" }?.title == "Fix login redirect")

        // The engine goes first: the row is still listed when the resume completes.
        let other = twoClaude()
        let second = other.model()
        startRestart(second, "a")
        other.stops[0].done(.alreadyGone)
        other.resumes[0].done(nil)
        #expect(second.rows().first { $0.id == "a" }?.isOpen == true)
        other.remove("a")
        #expect(second.rows().first { $0.id == "a" }?.isOpen == false)
        #expect(second.progress(for: "a") == .done)
    }

    @Test("a failure that asked nothing of the process leaves with the session")
    func failureLeavesWithSession() {
        for (outcome, failure) in [(StopOutcome.refused(.changed), RestartFailure.changed), (.refused(.unverified), .unverified),
                                   (.denied, .denied)] {
            let fake = twoClaude()
            let model = fake.model()
            startRestart(model, "a")
            fake.stops[0].done(outcome)
            #expect(model.rows().contains { $0.id == "a" && $0.progress == .failed(failure) })
            fake.remove("a")
            #expect(!model.rows().contains { $0.id == "a" }, "\(failure)")
        }
    }

    // MARK: settings reopening

    @Test("reopening Settings drops finished restarts and keeps failures")
    func settingsReopen() {
        let fake = RestartFake([restartClaude("a"), restartClaude("b"), restartClaude("c")])
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.resumes[0].done(nil)
        startRestart(model, "b")
        fake.stops[1].done(.exited)
        fake.resumes[1].done(.terminalLaunchFailed)
        startRestart(model, "c")
        fake.stops[2].done(.didNotExit)
        fake.remove("a")
        model.settingsDidOpen()
        #expect(model.progress(for: "a") == nil)
        #expect(model.progress(for: "b") == .failed(.resume(.terminalLaunchFailed)))
        #expect(model.progress(for: "c") == .failed(.didNotExit))
    }

    @Test("reopening Settings retires the changes no open session predates")
    func settingsReopenRetires() {
        let fake = RestartFake([restartClaude("a", started: restartAt(-700))])
        let model = fake.model()
        #expect(model.tracker.changes.count == 2)
        model.settingsDidOpen()
        #expect(model.tracker.changes.map(\.harness) == [.claude])
        fake.remove("a")
        model.settingsDidOpen()
        #expect(model.tracker.changes.isEmpty)
    }

    // MARK: recording writes

    @Test("a write result is recorded through the model; one that changed nothing is not")
    func didWrite() {
        let fake = RestartFake([restartClaude("a")])
        let model = SessionRestartModel(sessions: { fake.sessions }, now: { fake.clock },
                                        contextFor: { fake.contexts[$0] })
        model.didWrite(restartWrite(version: "v1"), HarnessWriteResult(status: "ok", version: "v1"))
        model.didWrite(restartWrite(), HarnessWriteResult(status: "conflict"))
        model.didWrite(restartWrite("claude.idleCompact"), HarnessWriteResult(status: "ok", version: "v2"))
        #expect(model.tracker.changes.isEmpty)
        #expect(model.rows().isEmpty)

        fake.clock = restartAt(100)
        model.didWrite(restartWrite(), HarnessWriteResult(status: "ok", version: "v2"))
        #expect(model.tracker.changes == [SettingsChange(harness: .claude, label: "Model", at: restartAt(100), exempt: nil)])
        #expect(model.rows().map(\.id) == ["a"])
        #expect(model.rows().first?.labels == ["Model"])
    }

    @Test("a new change brings a restarted session back, and drops the old finished outcome")
    func newChangeAfterRestart() {
        let fake = RestartFake([restartClaude("a")])
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.resumes[0].done(nil)
        #expect(model.progress(for: "a") == .done)
        // The session came back as a new process, after the first change.
        fake.sessions = [restartClaude("a", started: restartAt(-300))]
        fake.contexts["a"] = restartContext(fake.sessions[0])
        model.didWrite(restartWrite("claude.effortCap"), HarnessWriteResult(status: "ok", version: "v2"))
        #expect(model.progress(for: "a") == nil)
        #expect(model.rows().first?.labels == ["Effort cap"])
        #expect(model.verdict(for: "a") == .ready)
    }

    @Test("a write that does not record leaves a finished outcome alone")
    func failedWriteKeepsOutcome() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.resumes[0].done(nil)
        model.didWrite(restartWrite(), HarnessWriteResult(status: "failed"))
        #expect(model.progress(for: "a") == .done)
    }

    // MARK: rows

    @Test("only sessions that predate a change are listed, for the harness asked for")
    func rowsAreStaleOnly() {
        let fake = RestartFake([
            restartClaude("old"), restartClaude("new", started: restartAt(-60)),
            restartCodex("codex"), restartClaude("busy", phase: .working),
        ])
        let model = fake.model()
        #expect(Set(model.rows().map(\.id)) == ["old", "codex", "busy"])
        #expect(Set(model.rows(for: .claude).map(\.id)) == ["old", "busy"])
        #expect(model.rows(for: .codex).map(\.id) == ["codex"])
        let byID = Dictionary(uniqueKeysWithValues: model.rows().map { ($0.id, $0) })
        #expect(byID["old"]?.verdict == .ready)
        #expect(byID["busy"]?.verdict == .busy(.working))
        #expect(byID["codex"]?.harnessLabel == "Codex CLI")
        #expect(byID["old"]?.harnessLabel == "Claude Code")
        #expect(byID["old"]?.title == "Fix login redirect")
    }

    @Test("a restarted session, on a new process, leaves the list by itself")
    func restartedLeaves() {
        let fake = twoClaude()
        let model = fake.model()
        #expect(model.rows().count == 2)
        fake.contexts["a"] = restartContext(fake.sessions[0], start: restartAt(-10))
        #expect(model.rows().map(\.id) == ["b"])
    }

    @Test("a busy row becomes ready when it goes idle, with no click and no clock of its own")
    func busyBecomesReady() {
        let fake = twoClaude()
        fake.update("a") { $0.phase = .working }
        let model = fake.model()
        #expect(model.rows().first { $0.id == "a" }?.verdict == .busy(.working))
        fake.update("a") { $0.phase = .yourTurn; $0.updatedAt = restartNow }
        #expect(model.rows().first { $0.id == "a" }?.verdict == .busy(.justChanged))
        fake.clock = restartAt(2)
        #expect(model.rows().first { $0.id == "a" }?.verdict == .ready)
        #expect(fake.untouched)
    }

    @Test("nothing restarts on its own, however many reads and however much time passes")
    func nothingAutomatic() {
        let fake = twoClaude()
        let model = fake.model()
        for hours in 0..<48 {
            fake.clock = restartAt(Double(hours) * 3_600)
            _ = model.rows()
            _ = model.notice(for: .claude)
            _ = model.verdict(for: "a")
            model.settingsDidOpen()
        }
        #expect(fake.untouched)
        #expect(model.runningID == nil)
        #expect(model.confirmingID == nil)
    }

    @Test("rows keep their order by start when a session leaves the store")
    func rowOrder() {
        let fake = RestartFake([
            restartClaude("late", started: restartAt(-1_000)), restartClaude("early", started: restartAt(-2_000)),
            restartClaude("mid", started: restartAt(-1_500)),
        ])
        let model = fake.model()
        #expect(model.rows().map(\.id) == ["early", "mid", "late"])
        startRestart(model, "mid")
        fake.remove("mid")
        #expect(model.rows().map(\.id) == ["early", "mid", "late"])
    }

    @Test("the choice page's notice counts restartable and busy sessions, not unavailable or finished ones")
    func notice() {
        let fake = RestartFake([
            restartClaude("idle"), restartClaude("busy", phase: .working),
            restartCodex("editor", originator: "codex_vscode"),
        ])
        let model = fake.model()
        #expect(model.notice(for: .claude) == SessionRestartNotice(count: 2, labels: ["Model"]))
        #expect(model.notice(for: .codex) == nil)
        model.restart("idle")
        #expect(model.notice(for: .claude)?.count == 1)
        model.cancel()
        fake.sessions = []
        #expect(model.notice(for: .claude) == nil)
    }

    // MARK: inert

    @Test("a model built with no seams lists nothing, records nothing and stops nothing")
    func inert() {
        let model = SessionRestartModel()
        model.restart("a")
        model.confirm()
        model.resumeAgain("a")
        model.dismiss("a")
        model.cancel()
        model.settingsDidOpen()
        model.didWrite(restartWrite(), HarnessWriteResult(status: "ok", version: "v2"))
        #expect(model.rows().isEmpty)
        #expect(model.runningID == nil)
        #expect(model.notice(for: .claude) == nil)
    }

    @Test("the inert stop refuses, so a model built by a test or a snapshot signals nothing")
    func inertStopRefuses() {
        let fake = RestartFake([restartClaude("a")])
        let model = SessionRestartModel(sessions: { fake.sessions }, now: { fake.clock },
                                        contextFor: { fake.contexts[$0] },
                                        tracker: StaleTracker(changes: [
                                            SettingsChange(harness: .claude, label: "Model", at: restartAt(-1), exempt: nil)]))
        startRestart(model, "a")
        #expect(model.progress(for: "a") == .failed(.unverified))
    }
}

// MARK: - The demo states

@Suite("SessionRestartDemo") struct SessionRestartDemoTests {
    @Test("the overview lists an idle and a busy Claude session and a Codex thread in the editor")
    func overview() {
        let rows = SessionRestartModel.demo(.overview).rows()
        #expect(rows.count == 3)
        #expect(rows.first { $0.id == "demo-idle" }?.verdict == .ready)
        #expect(rows.first { $0.id == "demo-busy" }?.verdict == .busy(.working))
        #expect(rows.first { $0.id == "demo-editor" }?.verdict == .unavailable(.editor))
        #expect(rows.allSatisfy { $0.progress == nil && $0.labels == ["Model"] })
    }

    @Test("the Codex state lists an idle Codex CLI thread beside the editor's")
    func codex() {
        let rows = SessionRestartModel.demo(.codex).rows(for: .codex)
        #expect(rows.first { $0.id == "demo-codex" }?.verdict == .ready)
        #expect(rows.first { $0.id == "demo-editor" }?.verdict == .unavailable(.editor))
    }

    @Test("each progress state is on the idle row", arguments: [
        (SessionRestartModel.Demo.confirming, RestartProgress.confirming),
        (.stopping, .stopping),
        (.failedStop, .failed(.didNotExit)),
    ])
    func progressStates(_ demo: SessionRestartModel.Demo, _ progress: RestartProgress) {
        let model = SessionRestartModel.demo(demo)
        #expect(model.progress(for: "demo-idle") == progress)
        #expect(model.rows().first { $0.id == "demo-busy" }?.progress == nil)
    }

    @Test("done and a failed resume are held outcomes of a session the store no longer lists")
    func heldOutcomes() throws {
        let done = try #require(SessionRestartModel.demo(.done).rows().first { $0.progress == .done })
        #expect(!done.isOpen)
        #expect(done.title == "Fix login redirect")
        let failed = try #require(SessionRestartModel.demo(.failedResume).rows().first { $0.progress != nil })
        #expect(failed.progress == .failed(.resume(.terminalLaunchFailed)))
        #expect(!failed.isOpen)
    }

    @Test("the long state has titles and folders longer than a row, for both agents")
    func long() {
        let rows = SessionRestartModel.demo(.long).rows()
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { ($0.title ?? "").count > 60 })
        #expect(rows.allSatisfy { $0.cwd.count > 80 })
        #expect(Set(rows.map(\.harness)) == [.claude, .codex])
    }

    @Test("every demo state is built from fixed sessions: it signals and resumes nothing")
    func demosAreInert() {
        for demo in SessionRestartModel.Demo.allCases {
            let model = SessionRestartModel.demo(demo)
            for row in model.rows() { model.restart(row.id) }
            model.confirm()
            model.settingsDidOpen()
            #expect(model.rows().count >= 1, "\(demo)")
        }
    }
}

@Suite("SessionRestartModel entry point and audit") struct SessionRestartAuditTests {
    @Test("a Claude session's recorded entry point goes to the engine, and a Codex session sends none")
    func entrypointIsCarried() throws {
        var s = restartClaude("a")
        s.env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
        let fake = RestartFake([s, restartClaude("b", cwd: "/work/site"), restartCodex("x")])
        let model = fake.model()
        startRestart(model, "a")
        #expect(try #require(fake.stops.first).request.entrypoint == "sdk-cli")
        fake.stops[0].done(.refused(.unverified))
        startRestart(model, "b")
        #expect(fake.stops[1].request.entrypoint == nil, "an unrecorded entry point stays nil")
        var codex = restartCodex("y")
        codex.env["CLAUDE_CODE_ENTRYPOINT"] = "cli"
        #expect(SessionRestartModel.request(for: codex, context: restartContext(codex)).entrypoint == nil)
    }

    @Test("a refusal before any stop is logged by session prefix, kind and reason, with no folder or title")
    func refusalsAreLogged() {
        let fake = RestartFake([restartClaude("019a1234-5678", cwd: "/work/app")])
        let model = fake.model()
        model.restart("019a1234-5678")
        fake.update("019a1234-5678") { $0.phase = .working }
        model.confirm()
        #expect(fake.logs == ["restart refused session=019a1234 kind=claude reason=changed"])
        let preflight = RestartFake([restartClaude("b", cwd: "/work/app")])
        preflight.preflightIssue = .codexCommandMissing
        let second = preflight.model()
        startRestart(second, "b")
        #expect(preflight.logs == ["restart refused session=b kind=claude reason=preflight-codexCommandMissing"])
        for line in fake.logs + preflight.logs {
            #expect(!line.contains("/work") && !line.contains("Fix login"))
        }
    }
}

@Suite("SessionRestartModel late exit and resume timeout") struct SessionRestartModelLateTests {
    /// A stop that asked and was not obeyed in time.
    private func notObeyed() -> (RestartFake, SessionRestartModel) {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.didNotExit)
        return (fake, model)
    }

    @Test("a stop that was not obeyed in time keeps its row when the session exits later, and offers the resume")
    func lateExitKeepsTheRow() {
        let (fake, model) = notObeyed()
        #expect(model.rows().first { $0.id == "a" }?.isOpen == true)
        fake.remove("a")
        let row = model.rows().first { $0.id == "a" }
        #expect(row?.isOpen == false)
        #expect(row?.progress == .failed(.didNotExit))
        #expect(row?.title == "Fix login redirect")
        #expect(fake.resumes.isEmpty, "nothing resumed by itself")
        model.resumeAgain("a")
        #expect(model.progress(for: "a") == .resuming)
        #expect(fake.resumes.count == 1)
        #expect(fake.stops.count == 1, "no second stop")
        fake.resumes[0].done(nil)
        #expect(model.progress(for: "a") == .done)
    }

    @Test("while the session is still listed the late-exit resume is not offered, and Dismiss removes the row")
    func notWhileRunning() {
        let (fake, model) = notObeyed()
        model.resumeAgain("a")
        #expect(model.progress(for: "a") == .failed(.didNotExit))
        #expect(fake.resumes.isEmpty, "the process may still be running: a resume would be a second client")
        fake.remove("a")
        model.dismiss("a")
        #expect(model.rows().first { $0.id == "a" } == nil)
    }

    @Test("a failure that did not ask the process to stop is not held after the session leaves")
    func otherFailuresStillLeave() {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.refused(.unverified))
        fake.remove("a")
        model.resumeAgain("a")
        #expect(fake.resumes.isEmpty)
        #expect(!model.rows().contains { $0.id == "a" })
    }

    @Test("a resume that never answers gives up after 30 s with Resume Again, and the row can be dismissed")
    func resumeTimesOut() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        #expect(model.progress(for: "a") == .resuming)
        let timer = try #require(fake.timers.last)
        #expect(timer.delay == 30 && SessionRestartModel.resumeTimeout == 30)
        #expect(model.runningID == "a")
        timer.fire()
        #expect(model.progress(for: "a") == .failed(.resume(.terminalLaunchFailed)))
        #expect(model.runningID == nil, "the other row can be restarted again")
        // The answer of the call it gave up on changes nothing.
        fake.resumes[0].done(nil)
        #expect(model.progress(for: "a") == .failed(.resume(.terminalLaunchFailed)))
        model.dismiss("a")
        #expect(model.progress(for: "a") == nil)
    }

    @Test("a resume that answers in time is not failed by its own timer")
    func answeredResumeIgnoresTheTimer() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        fake.resumes[0].done(nil)
        try #require(fake.timers.last).fire()
        #expect(model.progress(for: "a") == .done)
    }

    @Test("Resume Again after a timeout has its own timer, and the first call's late answer cannot finish it")
    func resumeAgainHasItsOwnToken() throws {
        let fake = twoClaude()
        let model = fake.model()
        startRestart(model, "a")
        fake.stops[0].done(.exited)
        try #require(fake.timers.last).fire()
        model.resumeAgain("a")
        #expect(model.progress(for: "a") == .resuming)
        #expect(fake.resumes.count == 2)
        fake.resumes[0].done(nil)
        #expect(model.progress(for: "a") == .resuming, "the first call is stale")
        fake.timers[0].fire()
        #expect(model.progress(for: "a") == .resuming, "the first timer is stale")
        fake.timers[1].fire()
        #expect(model.progress(for: "a") == .failed(.resume(.terminalLaunchFailed)))
    }
}

@Suite("SessionRestartModel owns the process") struct SessionRestartOwnershipTests {
    private let row = restartClaude("a")
    private var target: StopTarget { restartTarget(row) }

    private func owns(_ target: StopTarget, _ s: AgentSession, _ context: RestartContext?) -> Bool {
        RestartRules.ownsProcess(target, of: s, context: context)
    }

    @Test("the process the store recorded for a Claude row is owned, and any other is not")
    func claude() {
        let context = restartContext(row)
        #expect(owns(target, row, context))
        var other = target
        other.pid += 1
        #expect(!owns(other, row, context), "another pid")
        other = target
        other.started = target.started.addingTimeInterval(5)
        #expect(!owns(other, row, context), "another start")
        other = target
        other.tty = "ttys009"
        #expect(!owns(other, row, context), "another terminal")
        other.tty = ""
        #expect(!owns(other, row, context), "no terminal")
        #expect(!owns(target, row, nil), "no record")
        var unrecorded = context
        unrecorded.recordedStart = nil
        #expect(!owns(target, row, unrecorded))
    }

    @Test("a Codex row's process is its pin, and never one that moved on or belongs to another row")
    func codex() {
        var s = restartCodex("x1")
        s.tuiBound = true
        s.pid = 4_200
        s.tty = "ttys002"
        let context = restartContext(s)
        let t = restartTarget(s)
        #expect(owns(t, s, context))
        var moved = context
        moved.jumpHints.movedOn = [CodexTerminals.Identity(pid: 4_200, started: t.started)]
        #expect(!owns(t, s, moved), "the sweep learned it moved on while the table was read")
        var taken = context
        taken.jumpHints.occupied = [CodexTerminals.Identity(pid: 4_200, started: t.started)]
        #expect(!owns(t, s, taken))
        var repinned = context
        repinned.pin = CodexTerminals.Identity(pid: 4_201, started: t.started)
        #expect(!owns(t, s, repinned), "the row now has another TUI")
        var unpinned = context
        unpinned.pin = nil
        #expect(!owns(t, s, unpinned), "a bound row needs its pin")
        var elsewhere = t
        elsewhere.tty = "ttys009"
        #expect(!owns(elsewhere, s, context))
        var unbound = s
        unbound.tuiBound = false
        unbound.pid = 0
        #expect(owns(t, unbound, context), "an unbound row is the exact claimant the engine proved")
    }

    @Test("an agent with no arm owns nothing")
    func other() {
        var s = restartClaude("a")
        s.agent = "agy"
        #expect(!owns(target, s, restartContext(s)))
    }

    @Test("the model's recheck refuses a target the store no longer ties to the session")
    func recheckUsesIt() throws {
        let fake = RestartFake([restartClaude("a")])
        let model = fake.model()
        startRestart(model, "a")
        let stop = try #require(fake.stops.first)
        #expect(stop.recheck(restartTarget(restartClaude("a"))))
        var wrong = restartTarget(restartClaude("a"))
        wrong.pid = 4_101
        #expect(!stop.recheck(wrong))
        fake.contexts["a"]?.recordedStart = nil
        #expect(!stop.recheck(restartTarget(restartClaude("a"))), "the store lost the record")
    }
}
