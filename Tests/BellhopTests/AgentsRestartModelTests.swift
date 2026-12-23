import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The Agents page's side of "Restart to apply": the five actions and how keys treat them, the text and
// buttons of every state, how a write's result reaches the tracker, and what navigation does to a
// restart. Every seam of `SessionRestartModel` is a fake that holds its completion until the test fires
// it, so nothing signals a process, opens a terminal or reads the process table.

/// Fakes of every seam of the restart model, held by the test.
final class AgentsRestartFakes {
    var sessions: [AgentSession]
    var contexts: [String: RestartContext] = [:]
    var clock = restartNow
    var preflightIssue: JumpIssue?
    var preflights: [String] = []
    var stops: [(request: StopRequest, recheck: SessionRestartModel.Recheck, done: (StopOutcome) -> Void)] = []
    var resumes: [(entry: HistoryEntry, done: (JumpIssue?) -> Void)] = []

    init(_ sessions: [AgentSession]) {
        self.sessions = sessions
        for s in sessions { contexts[s.id] = restartContext(s) }
    }

    /// A model over the fakes. `changes` default to one Model change per harness, ten minutes old.
    func model(changes: [SettingsChange]? = nil) -> SessionRestartModel {
        let at = restartAt(-600)
        return SessionRestartModel(
            stop: { self.stops.append(($0, $1, $2)) },
            resume: { self.resumes.append(($0, $1)) },
            preflight: { self.preflights.append($0.id); return self.preflightIssue },
            sessions: { self.sessions },
            now: { self.clock },
            contextFor: { self.contexts[$0] },
            tracker: StaleTracker(changes: changes ?? [
                SettingsChange(harness: .claude, label: "Model", at: at, exempt: nil),
                SettingsChange(harness: .codex, label: "Model", at: at, exempt: nil),
            ]))
    }

    func update(_ id: String, _ change: (inout AgentSession) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&sessions[i])
    }

    /// Everything a refusal must leave untouched.
    var untouched: Bool { stops.isEmpty && resumes.isEmpty && preflights.isEmpty }
}

func agentsRestartSnapshot(_ harness: AgentHarness) -> HarnessSnapshot {
    let model = HarnessReading(id: "\(harness.rawValue).model", value: .string("fable"), origin: .user,
                               layers: [HarnessLayerValue(layer: .user, value: .string("fable"))])
    return HarnessSnapshot(
        harness: harness, version: "sha256:t",
        files: [HarnessFile(layer: .user, path: "/Users/you/.\(harness.rawValue)/"
            + (harness == .claude ? "settings.json" : "config.toml"), state: "ok")],
        readings: [model])
}

/// The page over a demo store (no runner) and the fakes' restart model.
func agentsRestartPage(_ fakes: AgentsRestartFakes, changes: [SettingsChange]? = nil) -> AgentsSettingsModel {
    let store = HarnessSettingsStore(demo: [.claude: .loaded(agentsRestartSnapshot(.claude)),
                                            .codex: .loaded(agentsRestartSnapshot(.codex))])
    return AgentsSettingsModel(store: store, folders: { ["/work/app", "/work/site"] }, home: "/Users/you",
                               restart: fakes.model(changes: changes))
}

private func twoClaude() -> AgentsRestartFakes {
    AgentsRestartFakes([restartClaude("a"), restartClaude("b", cwd: "/work/site")])
}

private let everyRestartAction: [AgentsAction] = [
    .restart("a"), .confirmRestart, .cancelRestart, .resumeAgain("a"), .dismissRestart("a"),
]

// MARK: - Keys

@Suite("AgentsRestartKeys") struct AgentsRestartKeysTests {
    @Test("the five actions are list targets that no arrow key reaches", arguments: everyRestartAction)
    func notAKeyRow(_ action: AgentsAction) {
        #expect(action.inList)
        #expect(!action.isRow)
        #expect(!action.hasChevron)
        #expect(!SettingsAction.agents(action).isRow)
        #expect(SettingsAction.agents(action).inList)
    }

    @Test("with stale sessions of every state on the page, the key rows hold none of them")
    func keyRowsNeverHoldOne() {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartClaude("b", phase: .working)])
        let page = agentsRestartPage(fakes)
        #expect(page.restartLines.count == 2)
        let before = page.keyRows(for: .home)
        page.perform(.restart("a"))
        #expect(page.restartLines.first { $0.id == "a" }?.question != nil)
        let withQuestion = page.keyRows(for: .home)
        for rows in [before, withQuestion] {
            for action in everyRestartAction + [.restart("b")] { #expect(!rows.contains(action), "\(action)") }
        }
        #expect(page.keyRows(for: .folder).allSatisfy { if case .pickFolder = $0 { true } else { false } })
    }

    @Test("a key turns each of them into the shown tab again, a step that changes nothing",
          arguments: everyRestartAction)
    func keyActivationIsANoOp(_ action: AgentsAction) {
        let page = agentsRestartPage(twoClaude())
        #expect(page.keyActivation(of: action) == .tab(.claude))
        page.perform(.restart("a"))
        #expect(page.keyActivation(of: action) == .tab(.claude), "also with the question open")
    }

    @Test("Return and Space with the question open stop nothing and leave it open")
    func returnAndSpaceDoNothing() {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        #expect(page.restart.confirmingID == "a")
        for action in [AgentsAction.confirmRestart, .restart("a"), .cancelRestart] {
            // What the controller does with a key on a highlighted row: perform what `keyActivation` says.
            page.perform(page.keyActivation(of: action))
        }
        #expect(page.restart.confirmingID == "a", "still asking")
        #expect(fakes.untouched, "nothing preflighted, stopped or resumed")
    }

    @Test("an open write question does not make a key confirm a restart")
    func aWriteQuestionDoesNotChangeThat() {
        let page = agentsRestartPage(twoClaude())
        page.perform(.open(HarnessRowID("claude.model")))
        let setting = HarnessCatalog.setting("claude.model")
        let index = setting.flatMap { setting in
            page.snapshot.flatMap { HarnessCatalog.options(for: setting, instance: nil, in: $0) }?
                .firstIndex { $0.value == .string("opus") }
        }
        page.perform(.pick(index ?? 0))
        #expect(page.question != nil)
        #expect(page.keyActivation(of: .confirmRestart) == .tab(.claude))
    }

    @Test("they are valid on the home page and nowhere else")
    func acceptedOnHomeOnly() {
        let page = agentsRestartPage(twoClaude())
        page.perform(.open(HarnessRowID("claude.model")))
        let list = AgentsRoute.list(HarnessRowID("claude.model"))
        for action in everyRestartAction {
            #expect(page.accepts(action, on: .home), "\(action)")
            #expect(!page.accepts(action, on: .folder), "\(action)")
            #expect(!page.accepts(action, on: list), "\(action)")
            for other in AgentsTopic.allCases.map(AgentsRoute.topic) + [.list(HarnessRowID("claude.fast"))] {
                #expect(!page.accepts(action, on: other), "\(action) on \(other)")
            }
        }
    }
}

// MARK: - Clicks

@Suite("AgentsRestartActions") struct AgentsRestartActionsTests {
    @Test("a click on Restart asks and stops nothing; Cancel closes the question")
    func restartAsks() {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        #expect(page.restart.confirmingID == "a")
        #expect(fakes.untouched)
        page.perform(.cancelRestart)
        #expect(page.restart.confirmingID == nil)
        #expect(fakes.untouched)
    }

    @Test("the question's Restart preflights, stops once with the session's facts, then resumes it")
    func confirmStopsOnceThenResumes() throws {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        #expect(fakes.preflights == ["a"])
        let stop = try #require(fakes.stops.first)
        #expect(fakes.stops.count == 1)
        #expect(stop.request.sessionID == "a" && stop.request.pid == 4_100)
        #expect(page.restartLines.first { $0.id == "a" }?.state == "Stopping…")
        stop.done(.exited)
        #expect(fakes.resumes.map(\.entry.id) == ["a"])
        #expect(page.restartLines.first { $0.id == "a" }?.state == "Reopening in Terminal…")
        fakes.resumes[0].done(nil)
        let line = try #require(page.restartLines.first { $0.id == "a" })
        #expect(line.state == "Restarted. It is open in a new Terminal window.")
        #expect(line.quiet && line.dot == nil && line.buttons.isEmpty)
    }

    @Test("a confirm with no question open does nothing")
    func confirmNeedsAQuestion() {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.confirmRestart)
        #expect(fakes.untouched)
    }

    @Test("a Codex session whose thread cannot be proved says so plainly and can be tried again; Claude keeps its own words")
    func codexUnproven() throws {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartCodex("x")])
        let page = agentsRestartPage(fakes)
        page.perform(.tab(.codex))
        page.perform(.restart("x"))
        page.perform(.confirmRestart)
        fakes.stops[0].done(.refused(.unverified))
        let line = try #require(page.restartLines.first { $0.id == "x" })
        #expect(line.state == "Bellhop can't tell which thread this Codex session is on, so it can't restart it safely.")
        #expect(line.dot == .amber)
        #expect(line.buttons.map(\.label) == ["Restart"], "no dead end: the proof can arrive")
        #expect(fakes.resumes.isEmpty)
        // Another try is a new, confirmed attempt.
        page.perform(.restart("x"))
        page.perform(.confirmRestart)
        #expect(fakes.stops.count == 2)
        fakes.stops[1].done(.refused(.unverified))
        // Claude's unverified outcome is unchanged.
        page.perform(.tab(.claude))
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        fakes.stops[2].done(.refused(.unverified))
        let claude = try #require(page.restartLines.first { $0.id == "a" })
        #expect(claude.state == "Bellhop couldn't confirm the process, so it left it alone.")
        #expect(claude.buttons.map(\.label) == ["Dismiss"])
    }

    @Test("a session the shown agent does not list is no target: another tab's, an unknown id")
    func foreignIDsAreIgnored() {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartCodex("x")])
        let page = agentsRestartPage(fakes)
        page.perform(.restart("x"))
        page.perform(.restart("nobody"))
        page.perform(.resumeAgain("x"))
        page.perform(.dismissRestart("x"))
        #expect(page.restart.confirmingID == nil)
        #expect(fakes.untouched)
        page.perform(.tab(.codex))
        page.perform(.restart("x"))
        #expect(page.restart.confirmingID == "x")
        page.perform(.cancelRestart)
        page.perform(.restart("a"))
        #expect(page.restart.confirmingID == nil, "a Claude session on the Codex tab")
    }

    @Test("one restart runs at a time: another session's Restart waits and does nothing")
    func oneAtATime() throws {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        #expect(page.restart.runningID == "a")
        let other = try #require(page.restartLines.first { $0.id == "b" })
        #expect(other.state == "Another restart is running.")
        #expect(other.buttons.map(\.label) == ["Restart"] && other.buttons[0].action == nil)
        page.perform(.restart("b"))
        page.perform(.confirmRestart)
        #expect(fakes.stops.count == 1, "no second stop")
        #expect(page.restart.confirmingID == nil)
        fakes.stops[0].done(.exited)
        fakes.resumes[0].done(nil)
        let free = try #require(page.restartLines.first { $0.id == "b" })
        #expect(free.state == "Idle" && free.buttons[0].action == .restart("b"))
    }

    @Test("opening a restart question closes a write question")
    func closesTheWriteQuestion() {
        let page = agentsRestartPage(twoClaude())
        page.perform(.open(HarnessRowID("claude.model")))
        let setting = HarnessCatalog.setting("claude.model")
        let index = setting.flatMap { setting in
            page.snapshot.flatMap { HarnessCatalog.options(for: setting, instance: nil, in: $0) }?
                .firstIndex { $0.value == .string("opus") }
        }
        page.perform(.pick(index ?? 0))
        #expect(page.question != nil)
        page.perform(.restart("a"))
        #expect(page.question == nil)
        #expect(page.restart.confirmingID == "a")
    }

    @Test("a failed resume resumes again once and can be dismissed; nothing signals")
    func resumeFailureAndRetry() throws {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        fakes.stops[0].done(.exited)
        fakes.resumes[0].done(.terminalLaunchFailed)
        let failed = try #require(page.restartLines.first { $0.id == "a" })
        #expect(failed.dot == .red)
        #expect(failed.state == "Stopped, but Terminal didn't open it. Bellhop couldn’t send the resume command to Terminal.")
        #expect(failed.buttons.map(\.label) == ["Resume Again", "Dismiss"])
        page.perform(.resumeAgain("a"))
        #expect(fakes.resumes.count == 2 && fakes.stops.count == 1)
        fakes.resumes[1].done(nil)
        #expect(page.restartLines.first { $0.id == "a" }?.quiet == true)
        // A failed one can be dismissed instead.
        let other = twoClaude()
        let second = agentsRestartPage(other)
        second.perform(.restart("a"))
        second.perform(.confirmRestart)
        other.stops[0].done(.exited)
        other.resumes[0].done(.automationDenied)
        other.sessions.removeAll { $0.id == "a" }
        second.perform(.dismissRestart("a"))
        #expect(second.restart.progress(for: "a") == nil)
        #expect(second.restartLines.map(\.id) == ["b"], "only the other session is left")
    }
}

// MARK: - Navigation

@Suite("AgentsRestartNavigation") struct AgentsRestartNavigationTests {
    /// A page whose first session is stopping.
    private func stopping() -> (AgentsSettingsModel, AgentsRestartFakes) {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        return (page, fakes)
    }

    @Test("a tab, a folder, Back and reopening settings keep a restart that is running")
    func keepsARunningRestart() {
        let (page, fakes) = stopping()
        page.perform(.tab(.codex))
        page.perform(.tab(.claude))
        page.perform(.openFolder)
        page.perform(.pickFolder("/work/app"))
        _ = page.back(from: .home)
        page.pageDidOpen()
        page.settingsDidOpen()
        #expect(page.restart.progress(for: "a") == .stopping)
        #expect(page.restartLines.first { $0.id == "a" }?.state == "Stopping…")
        #expect(fakes.stops.count == 1)
    }

    @Test("the outcome is still there after the page changed while the restart ran")
    func keepsTheOutcome() throws {
        let (page, fakes) = stopping()
        page.perform(.tab(.codex))
        _ = page.back(from: .home)
        fakes.stops[0].done(.didNotExit)
        page.perform(.tab(.claude))
        let line = try #require(page.restartLines.first { $0.id == "a" })
        #expect(line.state == "Asked it to stop, but it is still running. Nothing more was sent.")
        #expect(line.dot == .amber)
    }

    @Test("a stop that was obeyed late keeps its row with the resume, and Resume Again reopens it once")
    func lateExitOffersTheResume() throws {
        let (page, fakes) = stopping()
        fakes.stops[0].done(.didNotExit)
        #expect(page.restartLines.first { $0.id == "a" }?.buttons.map(\.label) == ["Restart"], "still running: ask again")
        fakes.sessions.removeAll { $0.id == "a" }
        let line = try #require(page.restartLines.first { $0.id == "a" })
        #expect(line.state == "Asked it to stop, and it has since exited. Open it again from here.")
        #expect(line.dot == .amber)
        #expect(line.buttons.map(\.label) == ["Resume Again", "Dismiss"])
        #expect(fakes.resumes.isEmpty)
        page.perform(.resumeAgain("a"))
        #expect(fakes.resumes.count == 1)
        #expect(fakes.stops.count == 1, "nothing more is stopped")
        #expect(page.restartLines.first { $0.id == "a" }?.state == "Reopening in Terminal…")
    }

    @Test("a question that was only asked closes with the step that leaves its page")
    func closesAnOpenQuestion() {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        for leave in [{ page.perform(.tab(.codex)); page.perform(.tab(.claude)) },
                      { page.perform(.openFolder) },
                      { _ = page.back(from: .home) },
                      { page.settingsDidOpen() },
                      { page.pageDidOpen() }] as [() -> Void] {
            page.perform(.restart("a"))
            #expect(page.restart.confirmingID == "a")
            leave()
            #expect(page.restart.confirmingID == nil)
        }
        #expect(fakes.untouched)
    }

    @Test("Esc closes the restart question before it goes back, then reports nothing to close")
    func escClosesTheQuestion() {
        let page = agentsRestartPage(twoClaude())
        page.perform(.restart("a"))
        #expect(page.closeQuestion())
        #expect(page.restart.confirmingID == nil)
        #expect(!page.closeQuestion())
    }

    @Test("a key that moves the highlight closes the question, as it does a write's")
    func highlightClosesTheQuestion() {
        let page = agentsRestartPage(twoClaude())
        page.perform(.restart("a"))
        page.highlightMoved(to: .openFolder)
        #expect(page.restart.confirmingID == nil)
    }

    @Test("reopening settings drops a finished restart and keeps a failed one")
    func reopenDropsDoneKeepsFailures() throws {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartClaude("b", cwd: "/work/site")])
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        fakes.stops[0].done(.exited)
        fakes.resumes[0].done(nil)
        page.perform(.restart("b"))
        page.perform(.confirmRestart)
        fakes.stops[1].done(.didNotExit)
        // The first one's process is gone, so the store no longer lists it; the page holds its outcome.
        fakes.sessions.removeAll { $0.id == "a" }
        #expect(page.restartLines.map(\.id).sorted() == ["a", "b"])
        page.settingsDidOpen()
        #expect(page.restartLines.map(\.id) == ["b"], "the done one is old news")
        #expect(page.restartLines.first?.dot == .amber)
    }

    @Test("a restarted session leaves the list for good once its process is newer than the write")
    func staleClearsAfterARestart() {
        let fakes = AgentsRestartFakes([restartClaude("a")])
        let page = agentsRestartPage(fakes)
        #expect(page.restartLines.map(\.id) == ["a"])
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        fakes.stops[0].done(.exited)
        fakes.resumes[0].done(nil)
        // The store now lists the resumed session under the same id with a new process.
        let started = restartAt(-30)
        fakes.sessions = [restartClaude("a", started: started)]
        fakes.contexts["a"] = restartContext(fakes.sessions[0], start: started)
        page.settingsDidOpen()
        #expect(page.restartLines.isEmpty)
        #expect(page.restartNotice == nil)
    }
}

// MARK: - A write reaches the tracker

@Suite("AgentsRestartWrites") struct AgentsRestartWritesTests {
    private func livePage(_ fakes: AgentsRestartFakes, _ runner: FakeHarnessRunner) -> AgentsSettingsModel {
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner)
        let page = AgentsSettingsModel(store: store, home: "/Users/you",
                                       restart: fakes.model(changes: []))
        page.pageDidOpen()
        runner.answer(0, 0, harnessJSON(agentsRestartSnapshot(.claude)))
        return page
    }

    private func write(_ page: AgentsSettingsModel, _ runner: FakeHarnessRunner, status: String,
                       version: String = "sha256:next", overriddenBy: HarnessLayer? = nil) throws {
        let id = HarnessRowID("claude.model")
        page.perform(.open(id))
        let setting = try #require(HarnessCatalog.setting("claude.model"))
        let snapshot = try #require(page.snapshot)
        let index = try #require(HarnessCatalog.options(for: setting, instance: nil, in: snapshot)
            .firstIndex { $0.value == .string("opus") })
        page.perform(.pick(index))
        page.perform(.confirm)
        let result = HarnessWriteResult(status: status, overriddenBy: overriddenBy, version: version)
        let at = runner.calls.lastIndex { $0.args.count > 1 && $0.args[1] == "write" } ?? -1
        let code: Int32 = ["ok", "overridden"].contains(status) ? 0 : 1
        runner.answer(at, code, String(decoding: (try? JSONEncoder().encode(result)) ?? Data(), as: UTF8.self))
    }

    @Test("a saved write lists the open sessions that started before it, once per result")
    func savedWriteListsStaleSessions() throws {
        let fakes = twoClaude()
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        #expect(page.restartLines.isEmpty, "nothing was written yet")
        try write(page, runner, status: "ok")
        #expect(page.restartLines.map(\.id).sorted() == ["a", "b"])
        #expect(page.restart.tracker.changes.map(\.label) == ["Model"], "one change per result")
        #expect(page.restartFooter(for: page.restartLines).hasPrefix("These sessions started before Model changed"))
    }

    @MainActor @Test("the restart notice is drawn under a result on topic and setting pages only")
    func restartNoticeRoutes() throws {
        let fakes = twoClaude()
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        try write(page, runner, status: "ok")
        #expect(page.restartNotice != nil)
        func height(_ route: AgentsRoute) throws -> CGFloat {
            let view = AgentsWriteResult(model: page, route: route).frame(width: 560)
                .fixedSize(horizontal: false, vertical: true)
            return try #require(ImageRenderer(content: view).nsImage).size.height
        }
        let (setting, topic) = (try height(.list(HarnessRowID("claude.model"))), try height(.topic(.model)))
        let (home, folder) = (try height(.home), try height(.folder))
        #expect(home == folder)
        #expect(topic >= home + SettingsMetrics.sectionGap && setting >= home + SettingsMetrics.sectionGap)
    }

    @Test("a write that fails records nothing: conflict, refused, readonly, invalid", arguments: [
        "conflict", "refused", "readonly", "invalid", "failed",
    ])
    func failedWriteRecordsNothing(status: String) throws {
        let fakes = twoClaude()
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        try write(page, runner, status: status)
        #expect(page.restart.tracker.changes.isEmpty)
        #expect(page.restartLines.isEmpty)
        #expect(page.restartNotice == nil)
    }

    @Test("\"Already set.\" records nothing: the file did not change")
    func alreadySetRecordsNothing() throws {
        let fakes = twoClaude()
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        try write(page, runner, status: "ok", version: "sha256:t")
        #expect(page.writeStatus?.text == "Already set.")
        #expect(page.restartLines.isEmpty)
    }

    @Test("a session that started after the write is not listed")
    func newerSessionsAreNotListed() throws {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartClaude("late", started: restartAt(60))])
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        try write(page, runner, status: "ok")
        #expect(page.restartLines.map(\.id) == ["a"])
    }

    @Test("the section is only on the tab of the harness that changed")
    func onlyTheChangedHarnessesTab() throws {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartCodex("x")])
        let runner = FakeHarnessRunner()
        let page = livePage(fakes, runner)
        try write(page, runner, status: "ok")
        #expect(page.restartLines.map(\.id) == ["a"])
        page.perform(.tab(.codex))
        #expect(page.restartLines.isEmpty, "a Claude change lists no Codex session")
        #expect(page.restartNotice == nil)
    }
}

// MARK: - The words and buttons of every state

@Suite("AgentsRestartLines") struct AgentsRestartLinesTests {
    private func line(_ fakes: AgentsRestartFakes, _ id: String, tab: AgentHarness = .claude) throws -> AgentsRestartLine {
        let page = agentsRestartPage(fakes)
        if tab != .claude { page.perform(.tab(tab)) }
        return try #require(page.restartLines.first { $0.id == id }, "no row for \(id)")
    }

    @Test("an idle session reads Idle, a session waiting on its owner's turn reads Your turn, each with Restart",
          arguments: [(Phase.idle, "Idle"), (.yourTurn, "Your turn")])
    func ready(_ phase: Phase, _ words: String) throws {
        for session in [restartClaude("a", phase: phase), restartCodex("a", phase: phase)] {
            let fakes = AgentsRestartFakes([session])
            let tab: AgentHarness = session.agent == "codex" ? .codex : .claude
            let line = try line(fakes, "a", tab: tab)
            #expect(line.state == words)
            #expect(line.dot == nil && !line.quiet && line.question == nil)
            #expect(line.buttons == [AgentsRestartButton(label: "Restart", action: .restart("a"), hint: nil, primary: false)])
        }
    }

    @Test("a busy session says why, and its Restart is drawn but is no target", arguments: [
        (BusyReason.otherRestart, "Another restart is running."),
        (.needsYou, "Waiting for you."),
        (.working, "Working. Restart when it is idle."),
        (.subagents(2), "Running 2 subagents."),
        (.subagents(1), "Running 1 subagent."),
        (.background, "Running a background command."),
        (.failedTurn, "Last turn failed."),
        (.justChanged, "Just changed."),
    ])
    func busyWords(_ reason: BusyReason, _ words: String) {
        #expect(AgentsRestartText.busy(reason) == words)
    }

    @Test("a working Claude session and its hint")
    func busyRow() throws {
        let line = try line(AgentsRestartFakes([restartClaude("a", phase: .working)]), "a")
        #expect(line.state == "Working. Restart when it is idle.")
        let button = try #require(line.buttons.first)
        #expect(line.buttons.count == 1 && button.label == "Restart")
        #expect(button.action == nil, "no target")
        #expect(button.hint == "Available when it is idle")
    }

    @Test("a session that was just active is busy for the quiet window, then ready")
    func justChanged() throws {
        let fakes = AgentsRestartFakes([restartClaude("a", updated: restartNow)])
        let page = agentsRestartPage(fakes)
        #expect(page.restartLines.first?.state == "Just changed.")
        #expect(page.restartLines.first?.buttons.first?.action == nil)
        fakes.clock = restartAt(RestartRules.quietWindow)
        #expect(page.restartLines.first?.state == "Idle")
        #expect(page.restartLines.first?.buttons.first?.action == .restart("a"))
    }

    @Test("an unavailable session says why and has no button", arguments: [
        (UnavailableReason.editor, "Runs in VS Code. Restart it there."),
        (.noTerminal, "No terminal. Restart it where it runs."),
        (.unverifiable, "Bellhop can't confirm which process this is."),
        (.unsupportedAgent, "Restart isn't available for this agent."),
    ])
    func unavailableWords(_ reason: UnavailableReason, _ words: String) {
        #expect(AgentsRestartText.unavailable(reason) == words)
    }

    @Test("a Codex thread in the editor and a Claude session with no terminal have no button")
    func unavailableRows() throws {
        let editor = try line(AgentsRestartFakes([restartCodex("x", originator: "codex_vscode")]), "x", tab: .codex)
        #expect(editor.state == "Runs in VS Code. Restart it there." && editor.buttons.isEmpty)
        var headless = restartClaude("h")
        headless.tty = nil
        let none = try line(AgentsRestartFakes([headless]), "h")
        #expect(none.state == "No terminal. Restart it where it runs." && none.buttons.isEmpty)
    }

    @Test("asking shows the question with the title in it; the confirmation says what is lost")
    func question() throws {
        let fakes = twoClaude()
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        let ask = try #require(page.restartLines.first { $0.id == "a" }?.question)
        #expect(ask.text == "Restart \"Fix login redirect\"?")
        #expect(ask.detail == "Stops it, then resumes it in a new Terminal window. Anything typed but not sent is lost.")
    }

    @Test func shortenedTitlesKeepDistinctNamesThroughConfirmationAndOutcome() throws {
        let heading = "Refactor the Codex hook installer to preserve user hooks and back up config in"
        var alpha = restartClaude("alpha"), omega = restartClaude("omega")
        alpha.title = heading + " Settings"
        omega.title = heading + " Finder"
        omega.tty = "/dev/ttys002"
        let fakes = AgentsRestartFakes([alpha, omega])
        let page = agentsRestartPage(fakes)
        let lines = page.restartLines
        #expect(lines.map(\.title) == [heading + "…", heading + "…"])
        #expect(lines.map(\.titleSuffix) == ["ttys001", "ttys002"])
        #expect(lines.map { $0.buttons.first?.action } == [.restart(alpha.id), .restart(omega.id)])
        #expect(lines.map(\.spoken) == ["Claude Code session \(heading)… · ttys001, idle",
                                      "Claude Code session \(heading)… · ttys002, idle"])

        page.perform(.restart(omega.id))
        let question = "Restart \"\(heading)… · ttys002\"?"
        #expect(page.restartLines.first { $0.id == omega.id }?.question?.text == question)
        fakes.sessions.removeAll { $0.id == alpha.id }
        #expect(page.restartLines.first?.question?.text == question)
        page.perform(.confirmRestart)
        let stop = try #require(fakes.stops.first)
        fakes.sessions.removeAll()
        stop.done(.exited)
        #expect(page.restartLines.first?.namedTitle == "\(heading)… · ttys002")
        #expect(fakes.resumes.first?.entry.title == heading + "…")
    }

    @Test func restartLabelsFallBackToLocalNumbersWhenIdentifiersAreUnusable() {
        let title = String(repeating: "Check the current release ", count: 5)
        var alpha = restartClaude("shared-restart-alpha"), omega = restartClaude("shared-restart-omega")
        alpha.title = title
        omega.title = title
        alpha.tty = "ttys001\u{202E}"
        omega.tty = "ttys001\u{001B}"
        let page = agentsRestartPage(AgentsRestartFakes([alpha, omega]))
        #expect(page.restartLines.map(\.titleSuffix) == ["Session 1", "Session 2"])
    }

    @Test func differentShortenedTitlesGetVisibleIdentifiersBeforeWidthTruncation() throws {
        let heading = "Rework the quarterly reconciliation export so that every ledger line keeps "
        var alpha = restartClaude("alpha"), omega = restartClaude("omega")
        alpha.title = heading + "VAT before we publish it"
        omega.title = heading + "tax before we publish it"
        omega.tty = "ttys002"
        let page = agentsRestartPage(AgentsRestartFakes([alpha, omega]))
        let lines = page.restartLines
        #expect(lines.count == 2 && lines.allSatisfy(\.titleIsShortened))
        #expect(Set(lines.map(\.title)).count == 2)
        #expect(lines.map(\.titleSuffix) == ["ttys001", "ttys002"])
        page.perform(.restart(omega.id))
        let question = try #require(page.restartLines.first { $0.id == omega.id }?.question)
        #expect(question.text.hasSuffix(" · ttys002\"?"))
    }

    @Test func aFailedLiveRestartUsesTheCurrentTitleAfterSmartTitlesClearAndRename() throws {
        var alpha = restartClaude("alpha"), omega = restartClaude("omega")
        alpha.title = nil
        alpha.smartTitle = String(repeating: "Generated release checklist ", count: 4)
        omega.tty = "ttys002"
        let fakes = AgentsRestartFakes([alpha, omega])
        fakes.preflightIssue = .unsafePath
        let page = agentsRestartPage(fakes)
        page.perform(.restart(alpha.id))
        page.perform(.confirmRestart)
        #expect(page.restart.progress(for: alpha.id) == .failed(.preflight(.unsafePath)))
        #expect(page.restartLines.first?.titleSuffix == "ttys001")

        fakes.update(alpha.id) { $0.clearSmartText() }
        page.settingsDidOpen()
        let cleared = try #require(page.restartLines.first)
        #expect(cleared.title == "New session" && cleared.titleSuffix == nil)
        #expect(cleared.spoken.hasPrefix("Claude Code session New session, failed"))
        #expect(cleared.buttons.first?.action == .restart(alpha.id))

        fakes.update(alpha.id) { $0.title = "Renamed in Terminal" }
        page.settingsDidOpen()
        #expect(page.restartLines.first?.spoken.hasPrefix("Claude Code session Renamed in Terminal, failed") == true)
        page.perform(.restart(alpha.id))
        #expect(page.restartLines.first?.question?.text == "Restart \"Renamed in Terminal\"?")
        #expect(fakes.stops.isEmpty)
    }

    @Test("every failure has its words, its dot and its buttons", arguments: [
        (RestartFailure.didNotExit, "Asked it to stop, but it is still running. Nothing more was sent.", AgentsDot.amber, ["Restart"]),
        (.changed, "It started working again, so Bellhop left it alone.", .amber, ["Restart"]),
        (.unverified, "Bellhop couldn't confirm the process, so it left it alone.", .amber, ["Dismiss"]),
        (.denied, "macOS wouldn't let Bellhop stop it.", .amber, ["Dismiss"]),
        (.preflight(.codexCommandMissing), "Couldn’t find the codex command. Nothing was stopped.", .amber, ["Restart"]),
        (.resume(.automationDenied),
         "Stopped, but Terminal didn't open it. Allow Bellhop to control your terminal in Automation settings.",
         .red, ["Resume Again", "Dismiss"]),
    ])
    func failures(_ failure: RestartFailure, _ words: String, _ dot: AgentsDot, _ buttons: [String]) {
        let result = AgentsRestartText.failure(failure)
        #expect(result.text == words)
        #expect(result.dot == dot)
        // The model's own row, reached the way the engine would reach it.
        let fakes = AgentsRestartFakes([restartClaude("a")])
        if case .preflight(let issue) = failure { fakes.preflightIssue = issue }
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        switch failure {
        case .preflight:
            #expect(fakes.stops.isEmpty, "nothing was stopped")
        case .resume(let issue):
            fakes.stops[0].done(.exited)
            fakes.resumes[0].done(issue)
        case .didNotExit: fakes.stops[0].done(.didNotExit)
        case .changed: fakes.stops[0].done(.refused(.changed))
        case .unverified: fakes.stops[0].done(.refused(.unverified))
        case .denied: fakes.stops[0].done(.denied)
        }
        let line = page.restartLines.first
        #expect(line?.state == words)
        #expect(line?.dot == dot)
        #expect(line?.buttons.map(\.label) == buttons)
    }

    @Test("a retry is a target only while the session is idle, and a retry after a change waits for it")
    func retryNeedsAnIdleSession() throws {
        let fakes = AgentsRestartFakes([restartClaude("a")])
        let page = agentsRestartPage(fakes)
        page.perform(.restart("a"))
        page.perform(.confirmRestart)
        fakes.stops[0].done(.refused(.changed))
        #expect(page.restartLines.first?.buttons.first?.action == .restart("a"))
        fakes.update("a") { $0.phase = .working }
        let busy = try #require(page.restartLines.first?.buttons.first)
        #expect(busy.label == "Restart" && busy.action == nil && busy.hint == "Available when it is idle")
        fakes.update("a") { $0.tty = nil }
        #expect(page.restartLines.first?.buttons.map(\.label) == ["Dismiss"], "nothing to retry")
    }

    @Test("each row is one spoken element, and its buttons name the session")
    func spokenLabels() throws {
        let fakes = AgentsRestartFakes([restartClaude("a"), restartCodex("x")])
        let claude = try line(fakes, "a")
        #expect(claude.spoken == "Claude Code session Fix login redirect, idle")
        let codex = try line(fakes, "x", tab: .codex)
        #expect(codex.spoken == "Codex CLI session Rename the config keys, idle")
        let busy = try line(AgentsRestartFakes([restartClaude("a", phase: .working)]), "a")
        #expect(busy.spoken == "Claude Code session Fix login redirect, Working. Restart when it is idle.")
    }

    @Test("a long title is kept whole for the view to cut and a long folder is cut in the middle")
    func longText() throws {
        var long = restartClaude("a", cwd: "/Users/you/Projects/clients/northwind-traders/finance-platform/services/exporter")
        long.title = String(repeating: "Reconcile the quarterly export ", count: 2)
        let line = try line(AgentsRestartFakes([long]), "a")
        #expect(line.title == long.displayTitle)
        #expect(line.place.contains("…"))
        #expect(line.place.count <= "Claude Code · ".count + AgentsRestartText.folderLimit)
        #expect(line.place.hasPrefix("Claude Code · ~/Projects/"))
    }

    @Test("a session with no title is a new session")
    func untitled() throws {
        var s = restartClaude("a")
        s.title = nil
        #expect(try line(AgentsRestartFakes([s]), "a").title == "New session")
    }

    @Test("the footer names every setting the sessions predate, once")
    func footer() {
        let at = restartAt(-600)
        let changes = [SettingsChange(harness: .claude, label: "Model", at: at, exempt: nil),
                       SettingsChange(harness: .claude, label: "Effort", at: at, exempt: nil),
                       SettingsChange(harness: .claude, label: "Model", at: at, exempt: nil)]
        let page = agentsRestartPage(AgentsRestartFakes([restartClaude("a"), restartClaude("b")]), changes: changes)
        #expect(page.restartFooter(for: page.restartLines)
            == "These sessions started before Model and Effort changed, so they may still use the old setting. "
            + "Restart stops an idle session, then resumes it in a new Terminal window. Anything typed but not sent is lost.")
        let one = agentsRestartPage(AgentsRestartFakes([restartClaude("a")]))
        #expect(one.restartFooter(for: one.restartLines).hasPrefix("This session started before Model changed, so it may still"))
        #expect(AgentsRestartText.listed(["Model", "Effort", "Context"]) == "Model, Effort and Context")
    }
}

// MARK: - The choice page's line

@Suite("AgentsRestartChoiceHint") struct AgentsRestartChoiceHintTests {
    @Test("one open session says it, and points to Agent settings")
    func one() {
        let page = agentsRestartPage(AgentsRestartFakes([restartClaude("a")]))
        #expect(page.restartNotice == "1 open session may still use the old Model. Restart it from Agent settings.")
    }

    @Test("several say how many, and both labels when two settings changed")
    func several() {
        let at = restartAt(-600)
        let page = agentsRestartPage(
            AgentsRestartFakes([restartClaude("a"), restartClaude("b", phase: .working)]),
            changes: [SettingsChange(harness: .claude, label: "Model", at: at, exempt: nil),
                      SettingsChange(harness: .claude, label: "Effort", at: at, exempt: nil)])
        #expect(page.restartNotice
            == "2 open sessions may still use the old Model and Effort. Restart them from Agent settings.")
    }

    @Test("a busy session counts, an unavailable one does not")
    func busyCountsUnavailableDoesNot() {
        let busy = agentsRestartPage(AgentsRestartFakes([restartClaude("a", phase: .working)]))
        #expect(busy.restartNotice?.hasPrefix("1 open session") == true)
        let editor = agentsRestartPage(AgentsRestartFakes([restartCodex("x", originator: "codex_vscode")]))
        editor.perform(.tab(.codex))
        #expect(editor.restartNotice == nil, "the editor's session is not Bellhop's to restart")
    }

    @Test("with no stale session there is no line")
    func none() {
        #expect(agentsRestartPage(AgentsRestartFakes([])).restartNotice == nil)
        let newer = AgentsRestartFakes([restartClaude("a", started: restartAt(60))])
        #expect(agentsRestartPage(newer).restartNotice == nil)
    }
}
