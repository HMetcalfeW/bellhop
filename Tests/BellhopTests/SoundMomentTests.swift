import AppKit
import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Hook events in, sounds out: a `SessionStore` feeding an `IslandController` whose player
/// writes to a recording output. No panel, no audio.
@MainActor
private struct Rig {
    let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    let controller: IslandController
    let output = RecordingOutput()
    let clock = Clock()
    /// External notices; inert until a test activates it.
    let signals = ExternalNoticeStore(
        now: { 1_700_000_000 }, scheduleFlush: { _, fire in fire(); return {} },
        deliverMain: { work in
            if Thread.isMainThread {
                MainActor.assumeIsolated { work() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
            }
        },
        resolveWorktree: { $0 })
    private var tick = 0.0

    init(mode: IslandMode = .collapsed, enabled: Bool = true) {
        _ = TestEnv.support
        controller = IslandController(store: store, history: HistoryStore(preview: []), externalStore: signals,
                                      codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        // No wall-clock timer closes the island here (a peek fuse is 3-6 s): a slow machine would fire it mid-test.
        controller.scheduleClose = { _, _ in }
        let dir = soundToneRoot(["Glass.aiff", "Tink.aiff", "Basso.aiff", "Ping.aiff", "Pop.aiff",
                                 "Sosumi.aiff", "Submarine.aiff", "Bottle.aiff", "Funk.aiff"])
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: dir)])
        let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                          legacySound: { enabled ? nil : false })
        controller.soundStore = settings
        controller.soundLibrary = library
        let (output, clock) = (output, clock)
        controller.sounds = SoundPlayer(store: settings, library: library, output: output, now: { clock.t })
        controller.connectStore()
        controller.set(mode, opener: .click)
    }

    /// Sends one event one second after the last, `agent` being the hook's source.
    mutating func send(_ name: String, session: String = "s", agent: String = "claude",
                       _ extra: [String: Any] = [:]) {
        tick += 1
        store.ingest(agentEnvelope(name, session: session, agent: agent, ts: tick, extra: extra))
    }

    /// Time passes beyond every cooldown.
    func later() { clock.t += 60 }

    var played: [String] { output.plays.map { $0.url.deletingPathExtension().lastPathComponent } }

    /// A Codex session whose only open request is a worker's permission.
    mutating func openWorkerReview() {
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        send("SessionStart", agent: "codex")
        send("PermissionRequest", agent: "codex", workerAsks("w1"))
    }

    /// A Codex session restored from the spool with a worker's permission open. Returns its start.
    mutating func restoreWorkerReview() throws -> Double {
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let spool = home.appendingPathComponent("spool")
        let time = Date().timeIntervalSince(t0)
        store.codexHome = home
        for (offset, name, extra) in [(0.0, "SessionStart", [String: Any]()), (1, "PermissionRequest", workerAsks("w1"))] {
            try CodexSpool.save(agentEnvelope(name, session: "s", agent: "codex", ts: time + offset, extra: extra),
                                in: spool, home: home)
        }
        store.loadSpool(at: spool)
        return time
    }

    /// The main turn failed, then a subagent asked for permission: the row still shows the failure.
    mutating func openFailureWithAWorkerPermission() {
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        send("SessionStart", agent: "codex")
        send("PreToolUse", agent: "codex", workerAsks("w1"))
        send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        send("PermissionRequest", agent: "codex", workerAsks("w1"))
    }

    /// The main turn failed and that peek is gone; a subagent's request then takes a new one.
    mutating func askOverAFailure(_ agent: String) {
        if agent == "codex" {
            store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            send("SessionStart", agent: agent)
            send("PreToolUse", agent: agent, workerAsks("w1"))
            send("StopFailure", agent: agent, ["turn_id": "turn", "error": "rate limited"])
        } else {
            send("UserPromptSubmit", agent: agent, ["prompt": "go"])
            send("StopFailure", agent: agent, ["error": "rate limited"])
        }
        controller.set(.collapsed, opener: .click)
        later()
        send("PermissionRequest", agent: agent, subagentAsks(agent))
    }
}

/// A Codex worker's question, or a Claude subagent's permission.
private func subagentAsks(_ agent: String) -> [String: Any] {
    agent == "codex" ? workerQuestion("w1") : askBash.merging(sub("a1")) { _, worker in worker }
}

/// An alert that does not outrank a failure.
private enum LesserAlert: CaseIterable { case failure, finish, pendingReview, urgentSignal }

private func workerAsks(_ id: String) -> [String: Any] {
    ["agent_id": id, "turn_id": "turn", "tool_name": "Bash", "tool_use_id": "call-\(id)",
     "tool_input": ["command": "git fetch"]]
}

private func workerQuestion(_ id: String) -> [String: Any] {
    askQuestion.merging(["agent_id": id, "turn_id": "turn", "tool_use_id": "ask-\(id)"]) { _, worker in worker }
}

private func sub(_ id: String) -> [String: Any] { ["agent_id": id, "agent_type": "Explore"] }

private func inside(_ id: String, _ tool: String = "Grep") -> [String: Any] {
    ["agent_id": id, "agent_type": "Explore", "tool_name": tool, "tool_input": ["pattern": "x"]]
}

private func snapshot(_ ids: [String]) -> [String: Any] {
    ["last_assistant_message": "ok",
     "background_tasks": ids.map { ["id": $0, "type": "subagent", "status": "running",
                                    "description": "d", "agent_type": "Explore"] as [String: Any] }]
}

private let askBash: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]]

@MainActor
@Suite struct SoundMomentTests {
    // MARK: Plain turns

    @Test(arguments: [IslandMode.collapsed, .peek, .expanded])
    func aFinishedTurnPlaysOneSoundInAnyMode(mode: IslandMode) {
        var rig = Rig(mode: mode)
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x"]])
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Tink"])
    }

    @Test func aPermissionThenTheEndOfTheTurnPlaysNeedsYouThenFinished() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", askBash)
        rig.send("PermissionRequest", askBash)
        rig.send("Notification", ["notification_type": "permission_prompt", "message": "needs permission"])
        #expect(rig.played == ["Glass"], "one needs-you sound however many events announce it")
        rig.later()
        rig.send("PostToolUse", askBash)
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Glass", "Tink"])
    }

    @Test func aFailedTurnPlaysTheErrorSound() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("StopFailure", ["error": "rate limited"])
        #expect(rig.played == ["Basso"])
    }

    @Test func aQuestionPlaysNeedsYou() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", askQuestion)
        #expect(rig.played == ["Glass"])
    }

    // MARK: Background shells

    @Test func aMainThreadDevServerPlaysFinishedAtStop() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Bash", "tool_use_id": "t1",
                                "tool_input": ["command": "npm run dev", "run_in_background": true]])
        rig.send("Stop", ["last_assistant_message": "Running on :5173.",
                          "background_tasks": [["id": "b1", "type": "shell", "status": "running", "command": "npm run dev"]]])
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    @Test func aSubagentsBackgroundTestRunIsSilentUntilItEnds() {
        let rig = Rig()
        let send: (String, Double, [String: Any]) -> Void = { name, ts, extra in
            rig.store.ingest(agentEnvelope(name, session: "s", ts: ts, pid: 6200, extra: extra))
        }
        send("UserPromptSubmit", 1, ["prompt": "go"])
        send("SubagentStart", 2, sub("a1"))
        send("Stop", 3, snapshot(["a1"]))
        send("PreToolUse", 4, ["agent_id": "a1", "agent_type": "Explore", "tool_name": "Bash", "tool_use_id": "t2",
                               "tool_input": ["command": "go test ./...", "run_in_background": true]])
        send("SubagentStop", 5, sub("a1"))  // waiting on its own background work
        #expect(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.played.isEmpty)
        let gone: (Int32) -> [ProcessTree.Descendant] = { _ in [] }
        rig.store.prune(now: t0.addingTimeInterval(10), alive: { _ in true }, descendants: gone)
        rig.store.prune(now: t0.addingTimeInterval(14), alive: { _ in true }, descendants: gone)
        #expect(rig.played.isEmpty, "the agent may resume on the news")
        rig.store.prune(now: t0.addingTimeInterval(14 + AgentSession.resumeGrace + 1), alive: { _ in true }, descendants: gone)
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    // MARK: Background subagents

    @Test func stopWhileASubagentRunsIsSilentAndItsEndPlaysFinishedOnce() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("PreToolUse", inside("a1"))
        rig.send("Stop", snapshot(["a1"]))
        #expect(rig.played.isEmpty, "the island still shows working")
        rig.later()
        rig.send("PostToolUse", inside("a1"))
        rig.send("SubagentStop", sub("a1"))
        #expect(rig.played == ["Tink"])
        rig.send("Stop", snapshot([]))  // the main thread's wake-up turn ends: still one sound
        #expect(rig.played == ["Tink"])
    }

    @Test func theLastOfSeveralSubagentsPlaysFinishedOnce() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        for id in ["a1", "a2", "a3"] { rig.send("SubagentStart", sub(id)) }
        rig.send("Stop", snapshot(["a1", "a2", "a3"]))
        rig.later()
        rig.send("SubagentStop", sub("a2"))
        rig.send("SubagentStop", sub("a1"))
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a3"))
        #expect(rig.played == ["Tink"])
    }

    @Test func aWakeUpTurnThatStartsWithAPromptAfterTheSubagentsEndedStillSounds() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        rig.send("SubagentStop", sub("a1"))
        #expect(rig.played == ["Tink"])
        rig.later()
        rig.send("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x"]])
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Tink", "Tink"], "the answer that follows the report is its own moment")
    }

    @Test func aForegroundSubagentTurnPlaysOnce() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Agent", "tool_use_id": "t1",
                                "tool_input": ["subagent_type": "Explore", "description": "look"]])
        rig.send("SubagentStart", sub("a1"))
        rig.send("PreToolUse", inside("a1"))
        rig.send("SubagentStop", sub("a1"))
        rig.send("PostToolUse", ["tool_name": "Agent", "tool_use_id": "t1"])
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Tink"])
    }

    @Test func aSubagentThatNeedsYouPlaysNeedsYouThenFinishedWhenItEnds() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        rig.later()
        let request = askBash.merging(sub("a1")) { _, agentValue in agentValue }
        rig.send("PermissionRequest", request)
        #expect(rig.played == ["Glass"])
        rig.later()
        rig.send("PostToolUse", request)
        rig.send("SubagentStop", sub("a1"))
        #expect(rig.played == ["Glass", "Tink"])
    }

    @Test func aSubagentThatDiesSilentlyIsDroppedByExpiryWithoutASound() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        rig.store.prune(now: t0.addingTimeInterval(AgentSession.subagentExpiry + 60),
                        alive: { _ in true }, descendants: { _ in [] })
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played.isEmpty)
    }

    @Test func sessionsOfDifferentAgentsEachSound() {
        var rig = Rig()
        rig.send("UserPromptSubmit", session: "c", agent: "claude", ["prompt": "go"])
        rig.send("UserPromptSubmit", session: "x", agent: "codex", ["prompt": "go"])
        rig.send("Stop", session: "c", agent: "claude", snapshot([]))
        rig.send("Stop", session: "x", agent: "codex", snapshot([]))
        #expect(Set(rig.played) == ["Tink", "Pop"])
    }

    // MARK: Codex

    @Test func codexTurnsSoundThroughTheCodexBucket() {
        var rig = Rig()
        let tool: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "ls"], "model": "gpt-x"]
        rig.send("UserPromptSubmit", agent: "codex", ["prompt": "go"])
        rig.send("PreToolUse", agent: "codex", tool)
        rig.send("PermissionRequest", agent: "codex", tool)
        #expect(rig.played == ["Ping"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", tool)
        rig.send("Stop", agent: "codex", ["last_assistant_message": "done"])
        #expect(rig.played == ["Ping", "Pop"])
    }

    // MARK: Codex worker reviews

    /// `nil` asks from the main thread, a name from a second worker.
    @Test(arguments: [nil, "w2"] as [String?])
    func aPendingReviewThatBecomesAPromptPlaysNeedsYouOnce(asker: String?) {
        var rig = Rig()
        rig.openWorkerReview()
        #expect(rig.played == ["Ping"])
        rig.later()
        let question = asker.map(workerQuestion) ?? askQuestion
        rig.send("PermissionRequest", agent: "codex", question)
        #expect(rig.played == ["Ping", "Ping"])
        #expect(rig.controller.soundStore.lastSilentSound == nil, "nothing asked for a second sound and was refused")
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question)
        #expect(rig.played == ["Ping", "Ping"], "a repeated prompt is not a new escalation")
    }

    /// A failure stamped before the permission leaves the request open, so the session's phase stays put.
    @Test(arguments: [false, true])
    func aPendingReviewThatBecomesAFailurePlaysTheErrorSoundOnce(stampedEarlier: Bool) {
        var rig = Rig()
        rig.openWorkerReview()
        rig.later()
        rig.store.ingest(agentEnvelope("StopFailure", session: "s", agent: "codex", ts: stampedEarlier ? 1.5 : 3,
                                       extra: ["error": "rate limited"]))
        #expect(rig.store.sessions["s"]?.phase == (stampedEarlier ? .attention : .error))
        #expect(rig.store.sessions["s"]?.phaseForDisplay == .error)
        #expect(rig.played == ["Ping", "Sosumi"])
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    /// The failure is announced while the request is open, or before the request opens.
    @Test(arguments: [true, false], [true, false])
    func aClearedWorkerRequestDoesNotAnnounceItsFailureAgain(failedFirst: Bool, peekStillUp: Bool) throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        if failedFirst {
            rig.openFailureWithAWorkerPermission()
        } else {
            rig.openWorkerReview()
            rig.later()
            rig.store.ingest(agentEnvelope("StopFailure", session: "s", agent: "codex", ts: 1.5,
                                           extra: ["error": "rate limited"]))
        }
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        try #require(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        if !peekStillUp { rig.controller.set(.collapsed, opener: .click) }
        let before = rig.played
        try #require(before.filter { $0 == "Sosumi" }.count == 1)
        let silent = rig.controller.soundStore.lastSilentSound
        let ui = rig.controller.ui
        let (since, generation, scheduled) = (ui.peekSince, ui.peekGeneration, closes.count)
        let height = Metrics.bodySize(.peek, ui, rig.store.ordered, []).height
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))

        let session = try #require(rig.store.sessions["s"])
        try #require(session.phase == .error)
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == silent, "clearing the request asked for no sound")
        #expect(closes.count == scheduled)
        guard peekStillUp else {
            #expect(ui.mode == .collapsed)
            return
        }
        #expect(ui.mode == .peek && ui.peekID == "s")
        #expect(ui.peekSince == since && ui.peekGeneration == generation)
        // The plain row and its error line, at the height the peek already had.
        #expect(DecisionPeekContent(session, localWaiting: []) == nil)
        #expect(RowText.peekBand(session, count: 1) == .init(text: "Failed", phase: .error))
        #expect(RowText.requestBehindFailure(session) == nil)
        #expect(RowText.activity(session).text == "rate limited")
        #expect(Metrics.bodySize(.peek, ui, rig.store.ordered, []).height == height)
        // The close scheduled when the peek was presented still ends it.
        closes.last?.perform()
        #expect(ui.mode == .collapsed)
    }

    @Test func aClearedWorkerRequestWithNoFailureClosesItsPeek() throws {
        var rig = Rig()
        rig.openWorkerReview()
        try #require(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))

        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test(arguments: ["codex", "claude"])
    func aPeekOnAnAnnouncedFailureGivesWayToAMoreUrgentAlert(agent: String) throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.controller.uptime = { 100 }  // the next alert joins the peek rather than replacing it
        rig.askOverAFailure(agent)
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        let before = rig.played
        let (since, scheduled) = (ui.peekSince, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: agent, subagentAsks(agent))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == .peek && ui.peekID == "b")
        #expect(ui.peekSince == since)
        #expect(closes.count == scheduled + 1)
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == nil, "nothing asked for a second sound and was refused")
    }

    @Test(arguments: LesserAlert.allCases)
    fileprivate func aPeekOnAnAnnouncedFailureStaysOverALesserAlert(alert: LesserAlert) throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.controller.uptime = { 100 }
        rig.askOverAFailure("claude")
        rig.later()
        switch alert {
        case .failure:
            rig.send("StopFailure", session: "b", ["error": "overloaded"])
        case .finish:
            rig.send("UserPromptSubmit", session: "b", ["prompt": "go"])
            rig.send("Stop", session: "b", snapshot([]))
        case .pendingReview:
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", session: "b", agent: "codex")
            rig.send("PermissionRequest", session: "b", agent: "codex", workerAsks("w9"))
            try #require(rig.store.sessions["b"]?.hasOnlyCodexWorkerPermissions == true)
        case .urgentSignal:
            rig.controller.externalPeekViewReady = true
            rig.signals.activate()
            _ = rig.signals.applySnapshot(source: "doorman", notices: [ExternalNotice(
                id: "pr", eventID: "e1", kind: .ciFailed, urgency: .error, title: "Checks failed", detail: "",
                worktree: "", url: "https://github.com/acme/widgets/pull/42", expiresAtUnix: 1_700_010_000
            )], generation: rig.signals.currentListenerGeneration)
            try #require(rig.controller.externalPeekArrivalTimes.count == 1)
        }
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        let before = rig.played
        let (since, generation, scheduled) = (ui.peekSince, ui.peekGeneration, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: "claude", subagentAsks("claude"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == .peek && ui.peekID == "s")
        #expect(ui.peekSince == since && ui.peekGeneration == generation)
        #expect(closes.count == scheduled)
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test func aPeekOnAnAnnouncedFailureStaysOverAnAlertThatWasAlreadyWaiting() throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.send("PreToolUse", session: "b", askQuestion)
        rig.later()
        rig.askOverAFailure("claude")  // closes the peek first, so this one starts after `b` asked
        let ui = rig.controller.ui
        try #require(rig.store.sessions["b"]?.phase == .attention)
        try #require(ui.mode == .peek && ui.peekID == "s")
        let before = rig.played
        let (since, generation, scheduled) = (ui.peekSince, ui.peekGeneration, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: "claude", subagentAsks("claude"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == .peek && ui.peekID == "s")
        #expect(ui.peekSince == since && ui.peekGeneration == generation)
        #expect(closes.count == scheduled)
        #expect(rig.played == before)
    }

    /// The more urgent alert waits while the island is open, or while an approval card blocks peeks.
    @Test(arguments: [true, false])
    func aClearedRequestOverAFailureLeavesAnOpenIslandOrABlockedPeekAlone(openIsland: Bool) throws {
        var rig = Rig()
        rig.controller.uptime = { 100 }
        rig.askOverAFailure("claude")
        rig.later()
        // Stamped after the clearing event, so it stays fresh once an open island has dropped the series' start.
        rig.store.ingest(agentEnvelope("PreToolUse", session: "b", ts: 100, extra: askQuestion))
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        if openIsland {
            rig.controller.set(.expanded, opener: .click)
        } else {
            rig.controller.isApprovalBlockingExternalNavigation = { _ in true }
        }
        let (subject, generation) = (ui.peekSubject, ui.peekGeneration)
        rig.later()

        rig.send("PostToolUse", agent: "claude", subagentAsks("claude"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == (openIsland ? .expanded : .peek))
        #expect(ui.peekSubject == subject && ui.peekGeneration == generation)
    }

    @Test func aFailureAfterTheAnnouncedOneStillSounds() {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        rig.later()
        let before = rig.played
        rig.send("UserPromptSubmit", agent: "codex", ["prompt": "again"])
        rig.send("StopFailure", agent: "codex", ["turn_id": "next", "error": "rate limited"])
        #expect(rig.played == before + ["Sosumi"])
    }

    /// A second failure under the same open request says nothing until the request clears.
    @Test func aFailureNotYetAnnouncedSoundsWhenTheRequestClears() throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        rig.later()
        let before = rig.played
        // A resumed main thread has a rollout of another name, whose failure leaves worker requests open.
        rig.send("StopFailure", agent: "codex",
                 ["turn_id": "turn", "error": "rate limited",
                  "transcript_path": "/tmp/rollout-10101010-1010-1010-1010-101010101010.jsonl"])
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        try #require(rig.played == before)

        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))

        #expect(rig.played == before + ["Sosumi"])
    }

    /// The row of a failed turn keeps its heading over a worker's permission, so it keeps the failure sound.
    @Test(arguments: [false, true])
    func aNewWorkerPermissionSoundsAsItsRowReads(overAFailure: Bool) throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        if overAFailure {
            rig.send("PreToolUse", agent: "codex", workerAsks("w1"))
            rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        }
        let before = rig.played
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))

        try #require(rig.store.sessions["s"]?.phaseForDisplay == (overAFailure ? .error : .attention))
        #expect(rig.played == before + [overAFailure ? "Sosumi" : "Ping"])
        #expect(rig.played.contains("Ping") == !overAFailure)
    }

    /// A question is something to answer, so its row reads as needing the person and not as the failure.
    @Test func aWorkersQuestionOverAFailurePlaysNeedsYou() throws {
        var rig = Rig()
        rig.askOverAFailure("codex")
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        #expect(rig.played == ["Sosumi", "Ping"])
    }

    /// A second failure of a failed turn changes no phase, so the worker permission after it is what sounds it.
    @Test func aFailureSoundedWithAWorkerPermissionIsNotSoundedAgainWhenItClears() throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("PreToolUse", agent: "codex", workerAsks("w1"))
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        rig.later()
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "overloaded"])
        try #require(rig.played == ["Sosumi"])
        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))
        try #require(rig.played == ["Sosumi", "Sosumi"])
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Sosumi", "Sosumi"])
    }

    @Test func anotherWorkerPermissionIsNotAnEscalation() {
        var rig = Rig()
        rig.openWorkerReview()
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test(arguments: [nil, "w2"] as [String?])
    func aFailureWithAWorkerPermissionThatBecomesAPromptPlaysNeedsYouOnce(asker: String?) throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        let before = rig.played
        rig.later()
        let question = asker.map(workerQuestion) ?? askQuestion
        rig.send("PermissionRequest", agent: "codex", question)
        #expect(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        #expect(rig.played == before + ["Ping"])
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question)
        #expect(rig.played == before + ["Ping"], "a repeated prompt is not a new escalation")
    }

    @Test func aWorkerPermissionWhileTheSessionStaysFailedIsSilent() throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        let before = rig.played
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(rig.played == before)
    }

    @Test func aFailureThatGoesBackToAPendingReviewIsSilent() throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        let before = rig.played
        rig.later()
        rig.send("PreToolUse", agent: "codex",
                 ["turn_id": "next", "tool_name": "Bash", "tool_input": ["command": "ls"]])
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        #expect(rig.played == before)
    }

    @Test(arguments: [false, true])
    func anEscalationSoundsButDoesNotPeekWhileDetailsAreHidden(hidden: Bool) {
        var rig = Rig()
        if hidden { rig.controller.ui.privacy = .countsOnly }
        rig.openWorkerReview()
        rig.controller.set(.collapsed, opener: .click)
        rig.later()
        rig.send("PermissionRequest", agent: "codex", askQuestion)
        #expect(rig.played == ["Ping", "Ping"])
        #expect(rig.controller.ui.mode == (hidden ? .collapsed : .peek))
    }

    @Test(arguments: [nil, "w2"] as [String?], [false, true])
    func aReplayedEscalationIsSilent(asker: String?, afterAFailure: Bool) {
        let rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let failure: [(String, [String: Any])] = [
            ("PreToolUse", workerAsks("w1")), ("StopFailure", ["turn_id": "turn", "error": "rate limited"]),
        ]
        let events: [(String, [String: Any])] = [("SessionStart", [:])] + (afterAFailure ? failure : []) + [
            ("PermissionRequest", workerAsks("w1")),
            ("PermissionRequest", asker.map(workerQuestion) ?? askQuestion),
        ]
        for (index, event) in events.enumerated() {
            rig.store.ingest(agentEnvelope(event.0, session: "s", agent: "codex", ts: Double(index + 1),
                                           extra: event.1), replay: true)
            rig.later()
        }
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == false)
        #expect(rig.played.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aRestoredPendingReviewIsSilentUntilALiveEscalation() throws {
        var rig = Rig()
        let time = try rig.restoreWorkerReview()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        #expect(rig.played.isEmpty)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: time + 2,
                                       extra: askQuestion))
        #expect(rig.played == ["Ping"])
    }

    /// A worker's events never count as hearing from a restored session; a live main-thread one does.
    @Test(arguments: [false, true])
    func aRestoredReviewSoundsForAWorkersQuestionOnlyAfterTheMainThreadIsHeard(heard: Bool) throws {
        var rig = Rig()
        let time = try rig.restoreWorkerReview()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if heard {
            rig.store.ingest(agentEnvelope("PreToolUse", session: "s", agent: "codex", ts: time + 2,
                                           extra: ["tool_name": "Read", "tool_input": ["file_path": "/x"]]))
        }
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: time + 3,
                                       extra: workerQuestion("w2")))

        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == false)
        #expect(rig.played == (heard ? ["Ping"] : []))
    }

    /// The escalation's peek starts when the request became real, so a prompt from during the review
    /// is not counted as news in it.
    @Test func anEscalationPeekDoesNotCountAPromptThatCameDuringTheReview() throws {
        var rig = Rig()
        rig.openWorkerReview()
        rig.send("PreToolUse", session: "b", askQuestion)
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))

        let session = try #require(rig.store.sessions["s"])
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        try #require(rig.store.sessions["b"]?.phase == .attention)
        #expect(ui.peekSince == session.peekAlertSince)
        #expect(PeekPolicy.peekBell(shown: session, since: ui.peekSince, in: rig.store.ordered, localWaiting: [])
                == PeekPolicy.Bell(count: nil))
    }

    /// The main thread's events can be stamped earlier than a worker's, so an escalation time kept
    /// past its request would date a later one.
    @Test func aRequestStampedBeforeAFinishedEscalationDatesItsOwnPeek() throws {
        var rig = Rig()
        rig.openWorkerReview()
        for (ts, name, extra) in [(20.0, "PermissionRequest", workerQuestion("w1")),
                                  (21, "PostToolUse", workerAsks("w1")), (22, "PostToolUse", workerQuestion("w1"))] {
            rig.store.ingest(agentEnvelope(name, session: "s", agent: "codex", ts: ts, extra: extra))
        }
        try #require(rig.store.sessions["s"]?.phase != .attention)
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 10, extra: askBash))

        let session = try #require(rig.store.sessions["s"])
        let ui = rig.controller.ui
        let asked = at(10)
        try #require(session.phase == .attention && session.phaseSince == asked)
        try #require(ui.mode == .peek && ui.peekID == "s")
        #expect(session.peekAlertSince == asked)
        #expect(ui.peekSince == asked)
    }

    // MARK: Lookups and restore

    @Test func lookupsThatReplaceTheSessionDoNotHideAMoment() {
        var rig = Rig()
        rig.store.titleLookup = { _, _, _ in "A title" }
        rig.store.detailsLookup = { _, _, _ in TitleLookup.Details(model: "claude-opus", originator: nil) }
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Tink"])
    }

    @Test func aRestoredSessionSoundsOnItsNextLiveMoment() {
        var rig = Rig()
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 0, extra: ["prompt": "go"]), replay: true)
        #expect(rig.played.isEmpty)
        rig.send("Stop", snapshot([]))
        #expect(rig.played == ["Tink"])
    }

    @Test func masterOffIsSilentThroughTheWholeChain() {
        var rig = Rig(enabled: false)
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PermissionRequest", askBash)
        rig.send("Stop", snapshot([]))
        #expect(rig.output.events.isEmpty)
    }

    @Test func theDefaultsAreOnWhenNothingWasEverSet() {
        let rig = Rig()
        #expect(rig.controller.soundStore.settings.enabled)
    }
}

@MainActor
@Suite struct OvertakenSubagentStopTests {
    /// The subagent's own loop finishes at the same moment as the main thread: its `SubagentStop`
    /// is stamped just before the `Stop` but is delivered just after it.
    @Test func aSubagentStopThatArrivesAfterTheStopItPrecedesStillEndsTheHoldWithOneSound() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot(["a1"])))
        #expect(rig.played.isEmpty)
        rig.store.ingest(agentEnvelope("SubagentStop", session: "s", ts: 9.9, extra: sub("a1")))
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    @Test func aStaleStopForAnotherSubagentChangesNothing() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot(["a1"])))
        rig.store.ingest(agentEnvelope("SubagentStop", session: "s", ts: 9.9, extra: sub("zzz")))
        #expect(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.store.sessions["s"]?.updatedAt == Date(timeIntervalSince1970: t0.timeIntervalSince1970 + 10))
        #expect(rig.played.isEmpty)
    }

    @Test func otherStaleEventsAreStillDropped() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot([])))
        let played = rig.played
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 9.9, extra: askBash))
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == played)
    }
}

// MARK: - The gear

@MainActor
@Suite struct GearClickTests {
    private final class Menus { var shown: [NSMenu] = []; var actions: [SettingsAction] = [] }

    /// The header gear sits above the list; the list region starts below it.
    private func expanded(_ menus: Menus) -> IslandController {
        _ = TestEnv.support
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        c.presentSettingsMenu = { menus.shown.append($0) }
        c.set(.expanded, opener: .click)
        c.ui.listRegion = CGRect(x: 0, y: 37, width: 340, height: 300)
        c.ui.targets = [
            TargetFrame(target: .settings(.open), rect: CGRect(x: 300, y: 4, width: 28, height: 28)),
            TargetFrame(target: .jump("a"), rect: CGRect(x: 10, y: 40, width: 320, height: 56)),
        ]
        return c
    }

    @Test func aClickOnTheGearInTheExpandedHeaderResolvesToTheGear() {
        let c = expanded(Menus())
        #expect(c.hit(CGPoint(x: 314, y: 18)) == .settings(.open))
        #expect(c.hit(CGPoint(x: 20, y: 60)) == .jump("a"), "rows inside the list still hit")
    }

    @Test func theGearDoesNothingWhileNothingHandlesSettings() throws {
        let menus = Menus()
        let c = expanded(menus)
        c.perform(try #require(c.hit(CGPoint(x: 314, y: 18))))
        #expect(menus.shown.isEmpty, "the menu belongs to right-click now")
        #expect(c.ui.mode == .expanded)
    }

    @Test func theGearGoesToTheSettingsActionWhenWired() throws {
        let menus = Menus()
        let c = expanded(menus)
        c.settingsAction = { menus.actions.append($0) }
        c.perform(try #require(c.hit(CGPoint(x: 314, y: 18))))
        #expect(menus.actions == [.open])
        #expect(menus.shown.isEmpty)
    }

    @Test func aRowScrolledAboveTheListIsNotHit() {
        let c = expanded(Menus())
        c.ui.targets.append(TargetFrame(target: .jump("old"), rect: CGRect(x: 10, y: 0, width: 200, height: 30)))
        #expect(c.hit(CGPoint(x: 20, y: 10)) == nil)
    }
}

// MARK: - Which subagents hold the phase

@MainActor
@Suite struct SubagentHoldTests {
    private func agentCall(background: Bool) -> [String: Any] {
        ["tool_name": "Agent", "tool_use_id": "t1",
         "tool_input": ["subagent_type": "Explore", "description": "look", "run_in_background": background]]
    }

    // An interrupted foreground subagent

    @Test func anInterruptDropsTheForegroundSubagentAndSoundsOnce() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: false))
        rig.send("SubagentStart", sub("a1"))
        rig.send("Interrupt")
        #expect(rig.store.sessions["s"]?.subagents.isEmpty == true)
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    @Test func anInterruptedAgentCallDropsItToo() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: false))
        rig.send("SubagentStart", sub("a1"))
        rig.send("PostToolUseFailure", ["tool_name": "Agent", "tool_use_id": "t1", "is_interrupt": true])
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    @Test func anInterruptKeepsABackgroundSubagent() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: true))
        rig.send("SubagentStart", sub("a1"))
        rig.send("Interrupt")
        #expect(rig.store.sessions["s"]?.runningSubagentCount == 1)
        #expect(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a1"))
        #expect(rig.played == ["Tink"])
    }

    @Test func aStopWithASnapshotKeepsOnlyWhatItStillLists() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("SubagentStart", sub("a2"))
        rig.send("Stop", snapshot(["a2"]))
        #expect(rig.store.sessions["s"]?.subagents.map(\.id) == ["a2"])
        #expect(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a2"))
        #expect(rig.played == ["Tink"])
    }

    @Test func aStopWithoutASnapshotDropsForegroundSubagentsButKeepsBackgroundOnes() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: false))
        rig.send("SubagentStart", sub("fg"))
        rig.send("PreToolUse", agentCall(background: true))
        rig.send("SubagentStart", sub("bg"))
        rig.send("Stop")
        #expect(rig.store.sessions["s"]?.subagents.map(\.id) == ["bg"])
        #expect(rig.store.sessions["s"]?.phase == .working)
    }

    @Test func expiryNeverSoundsOrPeeks() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        var moves = 0
        rig.store.onTransition = { _, _ in moves += 1 }
        rig.store.prune(now: t0.addingTimeInterval(AgentSession.subagentExpiry + 60), alive: { _ in true },
                        descendants: { _ in [] })
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(moves == 0)
        #expect(rig.played.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    // Only subagents seen through their own hooks hold the phase

    @Test func aSnapshotOnlyTaskShowsButDoesNotHoldOrCount() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot(["task-9"]))
        let s = rig.store.sessions["s"]
        #expect(s?.subagents.map(\.id) == ["task-9"], "still a child line")
        #expect(s?.runningSubagentCount == 0)
        #expect(s?.phase == .yourTurn)
        #expect(s?.subagentActivity == nil)
        #expect(rig.store.runningSubagentTotal == 0)
        #expect(rig.played == ["Tink"], "the your-turn sound is not delayed by a task that may never end")
    }

    @Test func aSnapshotTaskWhoseIdMatchesASubagentStartKeepsHolding() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1", "task-9"]))
        let s = rig.store.sessions["s"]
        #expect(s?.runningSubagentCount == 1)
        #expect(s?.subagents.count == 2)
        #expect(s?.phase == .working)
    }

    @Test func aLaterSubagentStartPromotesASnapshotTask() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot(["a1"]))
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        rig.later()
        rig.send("SubagentStart", sub("a1"))
        #expect(rig.store.sessions["s"]?.runningSubagentCount == 1)
        #expect(rig.store.sessions["s"]?.phase == .working)
    }

    @Test func aSnapshotTaskNeverDoublesTheCount() {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1-task"]))  // a1 is not listed: finished unseen; the task is shown only
        let s = rig.store.sessions["s"]
        #expect(s?.runningSubagentCount == 0)
        #expect(s?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }
}
