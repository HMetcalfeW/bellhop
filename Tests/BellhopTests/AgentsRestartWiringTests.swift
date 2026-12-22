import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// "Restart to apply" through the controller: a click on a laid-out row, the click guard on the question's
// button, an accessibility press, the store's real rows and the store's write through a fake hook
// runner. The stop, the resume and the preflight probe are fakes the test fires by hand, so nothing
// signals a process, opens a terminal or asks the system for anything.

@MainActor @Suite("AgentsRestartWiring", .serialized) struct AgentsRestartWiringTests {
    private let modelRow = HarnessRowID("claude.model")

    /// What the controller was asked to do, and the answers the test gives.
    private final class Fakes {
        var stops: [(request: StopRequest, recheck: (StopTarget) -> Bool, done: (StopOutcome) -> Void)] = []
        var resumes: [(entry: HistoryEntry, done: (JumpIssue?) -> Void)] = []
        var automation: OSStatus = noErr
        var probes = 0
    }

    private struct Setup {
        let rig: SettingsClickGuardTests.Rig
        let runner: FakeHarnessRunner
        let clock: SettingsClickGuardTests.Box<TimeInterval>
        let fakes: Fakes

        var agents: AgentsSettingsModel { rig.c.settingsModel!.agents }
        var restart: SessionRestartModel { agents.restart }
        var untouched: Bool { fakes.stops.isEmpty && fakes.resumes.isEmpty && fakes.probes == 0 }

        /// What a click on the laid-out target does, through the click policy and the controller's guard.
        @discardableResult
        func guardedClick(_ action: AgentsAction) async throws -> ClickAction {
            try await rig.settle { rig.rect(.agents(action)) != nil }
            let rect = try #require(rig.rect(.agents(action)), "\(action) is not laid out")
            let target = rig.c.hit(CGPoint(x: rect.midX, y: rect.midY))
            let decision = InteractionPolicy.click(ClickInput(
                shown: .expanded, target: target, clickCount: 1, sinceOpen: 5,
                sinceSettingsChange: rig.c.settingsChangeSince(clock.value, for: target)))
            if case .perform(let performed) = decision { rig.c.perform(performed) }
            return decision
        }

        /// An accessibility press and a key's confirm both reach the controller's `perform` directly.
        func perform(_ action: AgentsAction) { rig.c.perform(.settings(.agents(action))) }

        func pastTheGuard() { clock.value += Motion.rowClickGuard + 0.05 }
    }

    /// A Claude session in its own terminal (a second session in one terminal replaces the first).
    private func ingest(_ rig: SettingsClickGuardTests.Rig, _ id: String, title: String, cwd: String = "/work/app",
                        started: Double = 1_700_000_000.5, ts: Double = 1, slot: Int = 0) {
        var start = agentEnvelope("SessionStart", session: id, ts: ts, pid: 4242 + slot, tty: "ttys00\(5 + slot)",
                                  cwd: cwd, extra: ["session_title": title])
        start["pid_started"] = started
        rig.c.store.ingest(start)
    }

    /// An island with the Agents page open on a loaded Claude snapshot and one idle Claude session.
    private func setup(sessions: [(String, String)] = [("c1", "Fix login redirect")]) -> Setup {
        let runner = FakeHarnessRunner()
        let clock = SettingsClickGuardTests.Box<TimeInterval>(1000)
        let fakes = Fakes()
        let rig = SettingsClickGuardTests.Rig(hosted: true)
        let c = rig.c
        c.harnessStore = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner)
        c.runStop = { request, recheck, done in fakes.stops.append((request, recheck, done)) }
        c.runResume = { entry, done in fakes.resumes.append((entry, done)) }
        c.preflightIO = StopPreflightIO(codexBinary: { URL(fileURLWithPath: "/fake/codex") },
                                        automationStatus: { fakes.probes += 1; return fakes.automation })
        c.wireSettings()
        c.uptime = { clock.value }
        for (index, session) in sessions.enumerated() {
            ingest(rig, session.0, title: session.1, cwd: index == 0 ? "/work/app" : "/work/site", slot: index)
        }
        c.perform(.settings(.open))
        c.perform(.settings(.openPage(.agents)))
        let read = runner.calls.lastIndex { $0.args.prefix(3) == ["harness-config", "read", "claude"] } ?? 0
        runner.answer(read, 0, harnessJSON(HarnessSnapshot(
            harness: AgentHarness.claude, version: "sha256:t",
            files: [HarnessFile(layer: .user, path: "/Users/you/.claude/settings.json", state: "ok")],
            readings: [HarnessReading(id: "claude.model", value: .string("fable"), origin: .user,
                                      layers: [HarnessLayerValue(layer: .user, value: .string("fable"))])])))
        return Setup(rig: rig, runner: runner, clock: clock, fakes: fakes)
    }

    /// Writes the Claude model through the page, as the owner would, and answers it with `status`. Leaves
    /// the page where it is (the choice page); `home()` goes back.
    private func write(_ s: Setup, status: String = "ok", version: String = "sha256:next") throws {
        s.perform(.openTopic(.model))
        s.perform(.open(modelRow))
        let setting = try #require(HarnessCatalog.setting("claude.model"))
        let snapshot = try #require(s.agents.snapshot)
        let index = try #require(HarnessCatalog.options(for: setting, instance: nil, in: snapshot)
            .firstIndex { $0.value == .string("opus") })
        s.perform(.pick(index))
        s.perform(.confirm)
        let at = s.runner.calls.lastIndex { $0.args.count > 1 && $0.args[1] == "write" } ?? -1
        let result = HarnessWriteResult(status: status, version: version)
        s.runner.answer(at, status == "ok" ? 0 : 1,
                        String(decoding: (try? JSONEncoder().encode(result)) ?? Data(), as: UTF8.self))
    }

    private func home(_ s: Setup) async throws {
        // Back from the setting's page to its topic, then to the home.
        s.rig.c.perform(.settings(.back))
        s.rig.c.perform(.settings(.back))
        try await s.rig.settle { s.rig.c.settingsModel?.route == .agents(.home) }
    }

    private func savedAndAtHome(sessions: [(String, String)] = [("c1", "Fix login redirect")]) async throws -> Setup {
        let s = setup(sessions: sessions)
        try write(s)
        try await home(s)
        return s
    }

    // MARK: a write reaches the tracker

    @Test("a saved write lists the open session, once, and the choice page says so before Back")
    func aSavedWriteReachesTheTracker() async throws {
        let s = setup()
        #expect(s.agents.restartLines.isEmpty, "nothing was written yet")
        try write(s)
        #expect(s.restart.tracker.changes.count == 1, "didWrite ran once for the one result")
        #expect(s.agents.restartNotice == "1 open session may still use the old Model. Restart it from Agent settings.")
        try await home(s)
        #expect(s.agents.restartLines.map(\.id) == ["c1"])
        #expect(s.agents.restartLines.first?.state == "Idle")
        #expect(s.untouched, "listing a session stopped and resumed nothing")
    }

    @Test("a write that fails records nothing and the page shows no list or line", arguments: ["conflict", "refused"])
    func aFailedWriteRecordsNothing(status: String) async throws {
        let s = setup()
        try write(s, status: status)
        #expect(s.restart.tracker.changes.isEmpty)
        #expect(s.agents.restartNotice == nil)
        try await home(s)
        #expect(s.agents.restartLines.isEmpty)
    }

    @Test("'Already set.' records nothing: the file did not change")
    func alreadySet() throws {
        let s = setup()
        try write(s, version: "sha256:t")
        #expect(s.agents.writeStatus?.text == "Already set.")
        #expect(s.restart.tracker.changes.isEmpty)
    }

    @Test("a session that started after the write is not stale, and a restart clears it")
    func aSessionStartedAfterTheWriteIsNotListed() async throws {
        let s = setup()
        try write(s)
        // A process that began a moment ago read the new file.
        ingest(s.rig, "fresh", title: "Fresh one", started: Date().timeIntervalSince1970 + 30, slot: 1)
        try await home(s)
        #expect(s.agents.restartLines.map(\.id) == ["c1"])
    }

    // MARK: click only

    @Test("no key reaches Restart: the arrows pass over it, and Return and Space on it do nothing")
    func keysDoNotRestart() async throws {
        let s = try await savedAndAtHome()
        let target = IslandTarget.settings(.agents(.restart("c1")))
        #expect(!s.rig.c.keyRows().contains(target))
        for _ in 0..<40 {
            s.rig.c.handle(.move(1))
            #expect(s.rig.c.ui.hovered != target)
        }
        s.rig.c.settingsModel?.highlight(.agents(.restart("c1")))
        s.rig.c.handle(.activate)
        s.rig.c.handle(.space)
        #expect(s.restart.confirmingID == nil, "not even the question opened")
        #expect(s.untouched)
    }

    @Test("a click on Restart asks, an early click on the question's Restart is dropped, a later one stops it once")
    func theGuardDropsAnEarlyConfirm() async throws {
        let s = try await savedAndAtHome()
        s.pastTheGuard()
        try await s.guardedClick(.restart("c1"))
        #expect(s.restart.confirmingID == "c1")
        #expect(s.untouched, "the first click only asked")
        let early = try await s.guardedClick(.confirmRestart)
        #expect(early == .none, "a click aimed at what was there before is dropped")
        #expect(s.untouched)
        s.pastTheGuard()
        try await s.guardedClick(.confirmRestart)
        #expect(s.fakes.probes == 1, "the preflight ran first")
        let stop = try #require(s.fakes.stops.first)
        #expect(s.fakes.stops.count == 1)
        #expect(stop.request.sessionID == "c1" && stop.request.pid == 4242 && stop.request.tty == "ttys005")
        #expect(stop.request.pidStart == Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(s.restart.progress(for: "c1") == .stopping)
    }

    @Test("an accessibility press on the question's Restart stops the session even inside the guard window")
    func anAccessibilityPressConfirms() async throws {
        let s = try await savedAndAtHome()
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        #expect(s.fakes.stops.count == 1)
        #expect(s.restart.progress(for: "c1") == .stopping)
    }

    @Test("the question's age counts from the click that opened it")
    func theQuestionsAge() async throws {
        let s = try await savedAndAtHome()
        let confirm = IslandTarget.settings(.agents(.confirmRestart))
        s.clock.value = 5000
        s.perform(.restart("c1"))
        #expect(s.restart.confirmingID == "c1")
        s.clock.value = 5000.1
        let age = try #require(s.rig.c.settingsChangeSince(s.clock.value, for: confirm))
        #expect(abs(age - 0.1) < 0.001, "since the question opened, not since the page did")
        let other = try #require(s.rig.c.settingsChangeSince(s.clock.value, for: .settings(.agents(.cancelRestart))))
        #expect(other > 1, "a button that did not move is judged by the page alone")
    }

    // MARK: the live seams

    @Test("the preflight goes through the controller's probe: a denied Automation stops nothing")
    func preflightRefusesBeforeAnyStop() async throws {
        let s = try await savedAndAtHome()
        s.fakes.automation = OSStatus(SessionStop.automationDeniedStatus)
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        #expect(s.fakes.probes == 1)
        #expect(s.fakes.stops.isEmpty && s.fakes.resumes.isEmpty)
        let line = try #require(s.agents.restartLines.first)
        #expect(line.state == "Allow Bellhop to control your terminal in Automation settings. Nothing was stopped.")
        #expect(line.dot == .amber)
    }

    @Test("the stop's recheck reads the store: idle at the click, not once the session starts working")
    func recheckReadsTheStore() async throws {
        let s = try await savedAndAtHome()
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        let stop = try #require(s.fakes.stops.first)
        let target = StopTarget(pid: 4242, started: Date(timeIntervalSince1970: 1_700_000_000.5), comm: "claude", tty: "ttys005", path: "/x/claude", proof: .claude)
        #expect(stop.recheck(target))
        s.rig.c.store.ingest(agentEnvelope("UserPromptSubmit", session: "c1", ts: 500, pid: 4242, tty: "ttys005",
                                           cwd: "/work/app"))
        #expect(!stop.recheck(target), "it started working again")
    }

    @Test("after the stop the resume is the controller's, the island stays open and the row stays")
    func resumeKeepsTheIslandAndTheRow() async throws {
        let s = try await savedAndAtHome()
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        s.fakes.stops[0].done(.exited)
        // The process is gone, so the store drops the session; the page holds the row.
        s.rig.c.store.remove("c1")
        #expect(s.fakes.resumes.map(\.entry.id) == ["c1"])
        #expect(s.fakes.resumes.first?.entry.cwd == "/work/app")
        #expect(s.agents.restartLines.first?.state == "Reopening in Terminal…")
        #expect(s.rig.c.ui.mode == .expanded && s.rig.c.ui.settingsOpen, "the island did not collapse on its own")
        s.fakes.resumes[0].done(.terminalLaunchFailed)
        #expect(s.rig.c.ui.jumpRecovery == nil, "this page shows the outcome; no recovery strip")
        #expect(s.rig.c.ui.mode == .expanded)
        let failed = try #require(s.agents.restartLines.first)
        #expect(failed.dot == .red && failed.buttons.map(\.label) == ["Resume Again", "Dismiss"])
        s.perform(.resumeAgain("c1"))
        #expect(s.fakes.resumes.count == 2 && s.fakes.stops.count == 1, "resumed again, stopped nothing")
        s.fakes.resumes[1].done(nil)
        #expect(s.agents.restartLines.first?.state == "Restarted. It is open in a new Terminal window.")
        #expect(s.rig.c.ui.mode == .expanded)
    }

    @Test("only one restart runs at a time through the controller")
    func oneAtATime() async throws {
        let s = try await savedAndAtHome(sessions: [("c1", "Fix login redirect"), ("c2", "Refactor the parser")])
        #expect(s.agents.restartLines.count == 2)
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        s.perform(.restart("c2"))
        s.perform(.confirmRestart)
        #expect(s.fakes.stops.count == 1)
        #expect(s.agents.restartLines.first { $0.id == "c2" }?.state == "Another restart is running.")
    }

    // MARK: leaving the page or the island

    @Test("Back, another tab and a collapse keep a restart that is running and its outcome")
    func navigationKeepsTheRestart() async throws {
        let s = try await savedAndAtHome()
        s.perform(.restart("c1"))
        s.perform(.confirmRestart)
        s.perform(.tab(.codex))
        s.perform(.tab(.claude))
        s.rig.c.perform(.settings(.back))
        #expect(s.restart.progress(for: "c1") == .stopping)
        s.rig.c.perform(.settings(.openPage(.agents)))
        #expect(s.rig.c.settingsModel?.route == .agents(.home))
        s.rig.c.set(.collapsed)
        s.rig.c.set(.expanded, opener: .click)
        s.rig.c.perform(.settings(.open))
        #expect(s.rig.c.ui.settingsOpen && s.rig.c.settingsModel?.route == .root)
        #expect(s.restart.progress(for: "c1") == .stopping, "the island closing is not the restart ending")
        s.fakes.stops[0].done(.didNotExit)
        s.rig.c.perform(.settings(.openPage(.agents)))
        #expect(s.agents.restartLines.first?.state == "Asked it to stop, but it is still running. Nothing more was sent.")
    }

    @Test("a question that was only asked closes when the island closes")
    func anAskedQuestionDoesNotSurviveACollapse() async throws {
        let s = try await savedAndAtHome()
        s.perform(.restart("c1"))
        #expect(s.restart.confirmingID == "c1")
        s.rig.c.set(.collapsed)
        #expect(s.restart.confirmingID == nil)
        #expect(s.untouched)
    }
}
