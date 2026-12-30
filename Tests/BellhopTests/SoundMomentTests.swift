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

    init(mode: IslandMode = .collapsed, enabled: Bool = true, phone: PhoneNotifications? = nil) {
        _ = TestEnv.support
        controller = IslandController(store: store, history: HistoryStore(preview: []), externalStore: signals,
                                      codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage(),
                                      phoneNotifications: phone)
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
        // Read between the spool's events and the ones a test stamps after them, whatever the load takes.
        store.clock = { at(time + 1.5) }
        store.loadSpool(at: spool)
        return time
    }

    /// Reads `events` from the spool into a Bellhop that has just started. They are stamped 1, 2, …, it
    /// started watching at 100, and what is sent afterwards is stamped later than that.
    mutating func restart(_ events: [(String, [String: Any])], agent: String = "codex") throws {
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store.clock = { at(100) }
        for (index, (name, extra)) in events.enumerated() {
            try spool(agentEnvelope(name, session: "s", agent: agent, ts: Double(index + 1), extra: extra))
        }
        store.loadSpool(at: store.codexHome.appendingPathComponent("spool"))
        tick = 100
    }

    /// Hooks that found no socket after the first read of the spool; the read after the bind replays them.
    /// The clock has moved on by then, and still only the first read says what was there before.
    mutating func replayLate(_ events: [(String, [String: Any])], agent: String = "codex",
                             readAt: Double = 200) throws {
        for (name, extra) in events {
            tick += 1
            try spool(agentEnvelope(name, session: "s", agent: agent, ts: tick, extra: extra))
        }
        store.clock = { at(readAt) }
        store.loadSpool(at: store.codexHome.appendingPathComponent("spool"))
    }

    /// Saves an event as its hook does. Claude's spool keeps only a session's last one.
    private func spool(_ envelope: [String: Any]) throws {
        let spool = store.codexHome.appendingPathComponent("spool")
        if envelope["agent"] as? String == "codex" {
            return try CodexSpool.save(envelope, in: spool, home: store.codexHome)
        }
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: envelope).write(to: spool.appendingPathComponent("s.json"))
    }

    /// F: the main turn fails. Q: one subagent asks a question. P: another asks for permission. Each keeps
    /// its own stamp however late it arrives: the failure is the oldest, as it ends every request before it.
    mutating func deliver(_ step: Character) {
        let (name, ts, extra): (String, Double, [String: Any]) = switch step {
        case "F": (failedTurn.0, 10, failedTurn.1)
        case "Q": ("PermissionRequest", 11, workerQuestion("w1"))
        default: ("PermissionRequest", 12, workerAsks("w2"))
        }
        deliver(name, at: ts, extra)
    }

    /// A Codex hook for the session, stamped `ts` however late it is delivered.
    mutating func deliver(_ name: String, at ts: Double, _ extra: [String: Any]) {
        tick = max(tick, ts)
        store.ingest(agentEnvelope(name, session: "s", agent: "codex", ts: ts, extra: extra))
    }

    /// The same hook when it found no socket, so only a later read of the spool delivers it.
    mutating func replayLate(_ name: String, at ts: Double, _ extra: [String: Any]) throws {
        let latest = max(tick, ts)
        tick = ts - 1
        try replayLate([(name, extra)])
        tick = latest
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

/// Everything published for the session, once a later test alert has gone out.
@MainActor
private func published(to phone: ApprovalRig) async throws -> [String] {
    try await phone.notifications.sendTestAlert()
    await approvalSettle()
    return phone.transport.published.compactMap(\.message).filter { $0 != "Bellhop test notification" }
}

/// Writes a subagent's rollout header under `home`, naming only its direct parent, and returns its path.
private func rollout(_ id: String, parent: String, in home: URL) throws -> String {
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appendingPathComponent("rollout-\(id).jsonl")
    let source = ["subagent": ["thread_spawn": ["parent_thread_id": parent]]]
    var header = try JSONSerialization.data(withJSONObject: ["type": "session_meta",
                                                             "payload": ["id": id, "source": source]])
    header.append(10)
    try header.write(to: file)
    return file.path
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

    @Test(arguments: ["UserPromptSubmit", "PreToolUse"])
    func aFailureAfterTheAnnouncedOneStillSounds(work: String) throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        rig.send("StopFailure", agent: "codex", failedTurn.1)  // a repeat, which is silent
        rig.later()
        let before = rig.played
        rig.send(work, agent: "codex", ["prompt": "again", "turn_id": "next", "tool_name": "Read"])
        try #require(rig.store.sessions["s"]?.phase == .working)
        rig.send("StopFailure", agent: "codex", ["turn_id": "next", "error": "rate limited"])
        #expect(rig.played == before + ["Sosumi"])
    }

    /// A second failure is news only to a row that does not read Failed as it arrives: it does over a worker's
    /// permission and does not under a question.
    @Test(arguments: [false, true], [false, true])
    func aSecondFailureSoundsOnlyIfTheRowDidNotReadFailed(question: Bool, resumed: Bool) throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if question {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        }
        try #require(rig.store.sessions["s"]?.phaseForDisplay == (question ? .attention : .error))
        rig.later()
        let before = rig.played
        let news = question ? ["Sosumi"] : []

        rig.send("StopFailure", agent: "codex", resumed ? resumedFailure : failedTurn.1)

        // The main thread's own failure ends the question, so the new failure shows at once.
        #expect(rig.played == before + (resumed ? [] : news))
        rig.later()
        if question { rig.send("PostToolUse", agent: "codex", workerQuestion("w2")) }
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == before + news)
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

    /// A question asked after the restart is news whether or not the main thread has been heard since.
    @Test(arguments: [false, true])
    func aRestoredReviewSoundsForAWorkersNewQuestion(heard: Bool) throws {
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
        #expect(rig.played == ["Ping"])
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

/// What was asked, by the letters `Rig.deliver` takes.
private func request(_ step: Character) -> [String: Any] {
    step == "Q" ? workerQuestion("w1") : workerAsks("w2")
}

private let failedTurn: (String, [String: Any]) = ("StopFailure", ["turn_id": "turn", "error": "rate limited"])

/// The failure of a resumed main thread, whose rollout has another name: it leaves worker requests open.
private let resumedFailure = failedTurn.1.merging(
    ["transcript_path": "/tmp/rollout-10101010-1010-1010-1010-101010101010.jsonl"]) { _, resumed in resumed }

/// A turn's two failures: both live, both replayed from before the restart, or only the first of them.
private enum Failures: CaseIterable { case live, replayed, replayedThenLive }

/// What happens over a failed row and leaves it reading Failed.
private enum Uncovering: CaseIterable { case expiredQuestion, answeredBesideAPermission, waitingWorkerJoins }

/// A turn that fails, a first request that covers it and a second worker's permission: who asks what, the
/// order the three arrive in, their stamps, and how the requests go.
private struct Cover: Sendable, CustomTestStringConvertible {
    /// `namedLater` is asked path-only, and a hook that clears it is the first to name the worker.
    enum Asker: CaseIterable { case subagent, pathOnly, namedLater, mainThread }
    enum Launch: CaseIterable { case live, restored, lateFailure }
    enum Clearing: CaseIterable { case hook, bellhop, workerStop, expiry }

    /// The order F, Q and P arrive in, and all that is heard meanwhile when Q is a subagent's question
    /// stamped after the failure and none of them is replayed.
    let arrival: (String, [String])
    /// F, Q, P by stamp. Otherwise Q, F, P: the failure is newer than the first request and ends it.
    let failureFirst: Bool
    let asker: Asker
    let question: Bool
    let launch: Launch
    let clearing: Clearing
    let permissionFirst: Bool

    var order: String { arrival.0 }
    var matchesArrivals: Bool { failureFirst && asker == .subagent && question && launch != .lateFailure }

    func arrives(_ letter: Character) -> (name: String, ts: Double, extra: [String: Any]) {
        let base: Double = launch == .live ? 0 : 100  // after the spool was read
        switch letter {
        case "F": return (failedTurn.0, base + (failureFirst ? 10 : 15), failedTurn.1)
        case "Q":
            var event = asked(question: question, byPath: asker == .pathOnly || asker == .namedLater)
            if asker == .mainThread { event["agent_id"] = nil }
            return ("PermissionRequest", base + 11, event)
        default: return ("PermissionRequest", base + (failureFirst ? 12 : 20), workerAsks("w2"))
        }
    }

    /// The event that answers `letter`, or ends its worker's turn.
    func clears(_ letter: Character) -> [String: Any] {
        var event = arrives(letter).extra
        if letter == "Q", asker == .namedLater { event["agent_id"] = CodexRollout.rolloutThreadID(codexWorkerThread) }
        return event
    }

    var testDescription: String {
        "\(order) \(failureFirst ? "F<Q<P" : "Q<F<P") \(asker) \(question ? "question" : "permission") "
            + "\(launch) \(clearing)\(permissionFirst ? " P-first" : "")"
    }

    /// Left out: a main-thread request stamped after its own turn failed (that needs a new prompt, which
    /// ends the failure), and an order of clearing where expiry drops all at once or only one request is left.
    static var all: [Cover] {
        var all: [Cover] = []
        for arrival in SoundMomentHiddenFailureTests.arrivals {
            for failureFirst in [true, false] {
                for asker in Asker.allCases where asker != .mainThread || !failureFirst {
                    for question in [true, false] {
                        for launch in Launch.allCases {
                            for clearing in Clearing.allCases {
                                let oneWay = clearing == .expiry || asker == .mainThread
                                for permissionFirst in oneWay ? [false] : [false, true] {
                                    all.append(Cover(arrival: arrival, failureFirst: failureFirst, asker: asker,
                                                     question: question, launch: launch, clearing: clearing,
                                                     permissionFirst: permissionFirst))
                                }
                            }
                        }
                    }
                }
            }
        }
        return all
    }
}

@MainActor
@Suite struct SoundMomentHiddenFailureTests {
    @Test func aRowThatNeverFailedHasNoKnownFailure() {
        let session = AgentSession(id: "s", at: at(0))

        #expect(!session.hasReplayedFailure)
        #expect(!session.hasKnownFailure)
    }

    /// A prompt that never arrived ended the question; a late event that changes nothing else carries its time.
    @Test(arguments: [false, true])
    func aLateCutoffThatUncoversAFailureIsHeard(replayed: Bool) throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.deliver("PermissionRequest", at: 20, workerQuestion("w1"))
        rig.deliver("StopFailure", at: 10, failedTurn.1)
        rig.deliver("Notification", at: 40, [:])
        try #require(rig.played == ["Ping"])
        rig.later()

        var late = agentEnvelope("Notification", session: "s", agent: "codex", ts: 30, extra: [:])
        late["codex_request_cutoff"] = at(25).timeIntervalSince1970
        rig.store.ingest(late, replay: replayed)

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == (replayed ? ["Ping"] : ["Ping", "Sosumi"]))
    }

    /// A resumed session takes back what was still open, without announcing it again, also when the
    /// resume is delivered after later work.
    @Test func aResumeDeliveredLateRecoversItsRequestSilently() throws {
        let rig = Rig()
        func deliver(_ name: String, at ts: Double, _ extra: [String: Any] = [:]) {
            rig.later()
            rig.store.ingest(agentEnvelope(name, session: "s", ts: ts, extra: extra))
        }
        deliver("SessionStart", at: 1)
        deliver("PermissionRequest", at: 4, ["tool_name": "Bash", "tool_use_id": "waiting"])
        deliver("SessionEnd", at: 2)
        deliver("PreToolUse", at: 5, ["tool_name": "Read"])
        try #require(rig.played == ["Glass"] && rig.store.sessions["s"]?.phase == .working)

        deliver("SessionStart", at: 3, ["source": "resume"])

        try #require(rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Glass"])
    }

    /// A worker known only by the session its hooks name: a later hook can name another session, and
    /// its request goes there.
    @Test(arguments: [false, true])
    func aRequestThatMovesItsWorkerIsHeardWhereItArrives(replayed: Bool) throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send("PreToolUse", agent: "codex", ["agent_id": "w1", "tool_name": "Bash"])
        try #require(rig.played.isEmpty)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30,
                                       extra: workerQuestion("w1")), replay: replayed)

        try #require(rig.store.sessions["b"]?.phase == .attention)
        #expect(rig.played == (replayed ? [] : ["Ping"]))
        #expect((rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "b") == !replayed)
    }

    /// A Codex session "s", and a request from a worker whose parent "mid" no session is known to hold.
    private func openWaitingWorker(question: Bool) throws -> Rig {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }  // as the app wires it
        rig.send("SessionStart", agent: "codex")
        rig.send("PermissionRequest", session: "mid", agent: "codex",
                 question ? workerQuestion("leaf") : workerAsks("leaf"))
        try #require(rig.played == ["Ping"] && rig.store.sessions["leaf"] != nil)
        rig.controller.set(.collapsed, opener: .click)
        rig.later()
        return rig
    }

    /// The waiting worker asked on a row of its own, so the session it turns out to belong to takes the
    /// request over without asking again.
    @Test(arguments: [false, true], [false, true])
    func aWaitingWorkerJoinsItsSessionSilently(question: Bool, replayed: Bool) throws {
        let rig = try openWaitingWorker(question: question)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.store.ingest(agentEnvelope("PreToolUse", session: "s", agent: "codex", ts: 30,
                                       extra: ["agent_id": "mid", "tool_name": "Read"]), replay: replayed)

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.store.sessions["s"]?.phaseSince == at(2))  // the row has waited since the worker asked
    }

    /// The event that places the waiting worker's parent can be a request itself, which is new there.
    @Test(arguments: [false, true])
    func theRequestThatBringsAWaitingWorkerInIsHeard(question: Bool) throws {
        var rig = try openWaitingWorker(question: question)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("PermissionRequest", agent: "codex", workerQuestion("mid"))

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Ping", "Ping"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// An older Codex's hooks name their own thread, and each rollout names only the direct parent.
    @Test func aNestedRequestReachesThePhoneOnce() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.store.codexHome = home
        defer { try? FileManager.default.removeItem(at: home) }
        let mid = "30303030-3030-3030-3030-303030303030", leaf = "40404040-4040-4040-4040-404040404040"
        let midPath = try rollout(mid, parent: "s", in: home)
        var ask = workerQuestion(leaf)
        ask["agent_id"] = nil
        ask["transcript_path"] = try rollout(leaf, parent: mid, in: home)
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.send("SessionStart", agent: "codex")
        rig.send("PermissionRequest", session: leaf, agent: "codex", ask)
        let told = try await published(to: phone)
        try #require(told == ["Codex needs you"])
        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit, so a second alert would go out

        rig.send("PreToolUse", session: mid, agent: "codex",
                 ["transcript_path": midPath, "tool_name": "Read", "turn_id": "turn"])

        try #require(rig.store.sessions["s"]?.phase == .attention)
        #expect(try await published(to: phone) == ["Codex needs you"])
    }

    /// A worker known only by its path asks while the turn fails. The hook that first names it answers it
    /// and places the worker waiting on it, so the failure comes into view whether or not that one asks.
    @Test(arguments: [false, true])
    func aFailureUncoveredAsAWaitingWorkerJoinsIsHeard(leafAsks: Bool) throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }  // as the app wires it
        let named = try #require(CodexRollout.rolloutThreadID(codexWorkerThread))
        rig.send("SessionStart", agent: "codex")
        rig.deliver("PermissionRequest", at: 20, asked(question: true, byPath: true))
        rig.deliver(failedTurn.0, at: 10, failedTurn.1)  // older than the question, which stays over it
        rig.send(leafAsks ? "PermissionRequest" : "PreToolUse", session: named, agent: "codex", workerAsks("leaf"))
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        let heard = rig.played
        try #require(!heard.contains("Sosumi"))
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        var answer = asked(question: true, byPath: true)
        answer["agent_id"] = named
        rig.send("PostToolUse", agent: "codex", answer)

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phaseForDisplay == .error)
        try #require(rig.store.sessions["s"]?.subagents.contains { $0.id == "leaf" } == true)
        #expect(rig.played == heard + ["Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// Reading a worker's own metadata can place it without the worker waiting on it, which then joins
    /// when an overtaken prompt moves the cutoff.
    @Test func aLatePromptThatBringsAWaitingWorkerInIsSilent() throws {
        var rig = Rig()
        let home = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.store.codexHome = home
        defer { try? FileManager.default.removeItem(at: home) }
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }  // as the app wires it
        let mid = "30303030-3030-3030-3030-303030303030"
        rig.send("SessionStart", agent: "codex")
        rig.send("PermissionRequest", session: mid, agent: "codex", workerAsks("leaf"))
        rig.send("PreToolUse", session: mid, agent: "codex",
                 ["agent_id": mid, "transcript_path": try rollout(mid, parent: "s", in: home), "tool_name": "Read"])
        rig.deliver("Notification", at: 30, [:])
        try #require(rig.store.sessions["s"]?.subagents.map(\.id) == [mid] && rig.store.sessions["leaf"] != nil)
        try #require(rig.played == ["Ping"])
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        rig.deliver("UserPromptSubmit", at: 1.5, [:])  // before the row's last event and the worker's request

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    /// What is heard while the three arrive, in each order.
    fileprivate nonisolated static let arrivals: [(String, [String])] = [
        ("FQP", ["Sosumi", "Ping"]), ("FPQ", ["Sosumi", "Sosumi", "Ping"]), ("QFP", ["Ping"]),
        ("QPF", ["Ping"]), ("PFQ", ["Ping", "Sosumi", "Ping"]), ("PQF", ["Ping", "Ping"]),
    ]

    private func open(_ order: String) -> Rig {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        for step in order {
            rig.later()
            rig.deliver(step)
        }
        return rig
    }

    private func answer(_ step: Character, in rig: inout Rig) {
        rig.controller.set(.collapsed, opener: .click)
        rig.later()
        rig.send("PostToolUse", agent: "codex", request(step))
    }

    /// Whatever covers a failure and however it goes, a row that shows the failure has said so, once, with
    /// a sound and a peek. Only a new permission sounds it again, and one that a replay leaves in view is
    /// old news.
    @Test(arguments: Cover.all)
    fileprivate func aFailureInViewHasBeenAnnouncedOnce(cover: Cover) throws {
        var rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if cover.launch == .live {
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", agent: "codex")
        } else {
            try rig.restart([("SessionStart", [:])])
            rig.store.clock = { at(1000) }
        }
        // A failure that a replay leaves in view is old news.
        var owed = true
        var failures: Int { rig.played.filter { $0 == "Sosumi" }.count }
        func step(_ what: String, newPermission: Bool = false, _ act: () throws -> Void) rethrows {
            rig.controller.set(.collapsed, opener: .click)
            rig.later()
            let before = failures
            try act()
            if owed, rig.store.sessions["s"]?.phaseForDisplay == .error {
                #expect(failures > 0, "\(what): Failed, and never announced")
            }
            guard failures > before else { return }
            #expect(failures == before + 1 && (before == 0 || newPermission), "\(what): announced again")
            #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s", "\(what): no peek")
        }

        for letter in cover.order {
            let (name, ts, extra) = cover.arrives(letter)
            if letter == "F", cover.launch == .lateFailure {
                let before = failures
                try rig.replayLate(name, at: ts, extra)
                rig.store.clock = { at(1000) }
                #expect(failures == before, "a replay alerts nobody")
                owed = rig.store.sessions["s"]?.phaseForDisplay != .error
            } else {
                step("\(letter) arrives", newPermission: letter == "P" || letter == "Q" && !cover.question) {
                    rig.deliver(name, at: ts, extra)
                }
            }
        }
        if cover.matchesArrivals { #expect(rig.played == cover.arrival.1) }

        if cover.clearing == .expiry {
            step("the workers expire") {
                rig.store.prune(now: at(10_000), alive: { _ in true }, descendants: { _ in [] },
                                startOf: { _ in nil })
            }
        } else {
            // The failure ends a main-thread request itself.
            for letter in cover.permissionFirst ? "PQ" : "QP" where letter == "P" || cover.asker != .mainThread {
                let event = cover.clears(letter)
                step("\(letter) cleared") {
                    switch cover.clearing {
                    case .bellhop where letter == "P" || !cover.question:
                        // Bellhop answers the request it holds, so it names the worker as that request did.
                        let held = cover.arrives(letter).extra
                        rig.store.permissionAnswered(
                            sessionID: "s", agentID: held["agent_id"] as? String,
                            transcriptPath: held["transcript_path"] as? String, tool: "Bash")
                    case .workerStop:
                        let worker = event.filter { ["agent_id", "transcript_path", "turn_id"].contains($0.key) }
                        rig.send("SubagentStop", agent: "codex", worker)
                    default:
                        rig.send("PostToolUse", agent: "codex", event)
                    }
                }
            }
        }
        #expect(rig.store.sessions["s"]?.phaseForDisplay == .error, "nothing is left over the failure")
    }

    /// The second failure lands on a row that already reads Failed, so nothing that happens over it afterwards
    /// is followed by the first one's news again.
    @Test(arguments: Failures.allCases, Uncovering.allCases)
    fileprivate func aRepeatedFailureIsNeverAnnouncedAgain(failures: Failures, uncovering: Uncovering) async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }  // as the app wires it
        if failures == .live {
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", agent: "codex")
            rig.send(failedTurn.0, agent: "codex", failedTurn.1)
        } else {
            try rig.restart([("SessionStart", [:]), failedTurn])
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let first = try #require(rig.store.sessions["s"])
        rig.later()
        if failures == .replayed {
            rig.store.ingest(agentEnvelope(failedTurn.0, session: "s", agent: "codex", ts: 3, extra: failedTurn.1),
                             replay: true)
        } else {
            rig.send(failedTurn.0, agent: "codex", failedTurn.1)
        }
        let second = try #require(rig.store.sessions["s"])
        try #require(second.phase == .error && second.failedAt != first.failedAt)
        #expect(second.hasReplayedFailure == (failures == .replayed))
        #expect(second.peekAlertSince == first.peekAlertSince)
        let heard = failures == .live ? ["Sosumi"] : []
        #expect(rig.played == heard)

        rig.later()
        if uncovering == .waitingWorkerJoins {
            // A worker whose parent no session is known to hold asks on a row of its own.
            rig.send("PermissionRequest", session: "mid", agent: "codex", workerAsks("leaf"))
        } else {
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
            if uncovering == .answeredBesideAPermission {
                rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
            }
        }
        try #require(rig.played == heard + ["Ping"])
        let told = try await published(to: phone)
        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit, so a second alert would go out
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        switch uncovering {
        case .expiredQuestion:
            rig.store.prune(now: at(10_000), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in nil })
        case .answeredBesideAPermission:
            rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        case .waitingWorkerJoins:
            rig.send("PreToolUse", agent: "codex", ["agent_id": "mid", "tool_name": "Read"])
            try #require(rig.store.sessions["leaf"] == nil)
        }

        try #require(rig.store.sessions["s"]?.phaseForDisplay == .error)
        #expect(rig.played == heard + ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(try await published(to: phone) == told)
    }

    @Test func answeringAQuestionOverAPendingReviewIsSilent() throws {
        var rig = open("PQ")
        let before = rig.played

        answer("Q", in: &rig)

        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        #expect(rig.played == before)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aFailureUnderTwoQuestionsIsHeardWhenTheLastIsAnswered() throws {
        var rig = open("PQ")
        rig.later()
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 13,
                                       extra: workerQuestion("w3")))
        rig.later()
        rig.deliver("F")
        let before = rig.played

        answer("Q", in: &rig)
        #expect(rig.played == before)
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w3"))

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(rig.played == before + ["Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// A failure restored from the spool gives way like one that was heard here.
    @Test(arguments: [false, true])
    func aPeekOnAKnownFailureGivesWayWhenItsQuestionIsAnswered(restored: Bool) throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.controller.uptime = { 100 }  // the next alert joins the peek rather than replacing it
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        } else {
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", agent: "codex")
            for step in "FPQ" {
                rig.later()
                rig.deliver(step)
            }
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        let before = rig.played
        let (since, scheduled) = (ui.peekSince, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(ui.mode == .peek && ui.peekID == "b")
        #expect(ui.peekSince == since)
        #expect(closes.count == scheduled + 1)
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == nil, "nothing asked for a second sound and was refused")
    }

    private func openPeekOnAnotherSession(_ rig: inout Rig) throws {
        rig.controller.set(.collapsed, opener: .click)
        rig.controller.uptime = { 100 }  // what arrives next joins the peek rather than replacing it
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        try #require(rig.controller.ui.peekID == "b")
    }

    /// What that peek counts: itself and the alerts new since it opened.
    private func peekCount(_ rig: Rig) throws -> Int {
        PeekPolicy.peekCount(shown: try #require(rig.store.sessions["b"]), since: rig.controller.ui.peekSince,
                             in: rig.store.ordered(localWaiting: rig.controller.ui.approval.waiting))
    }

    @Test(arguments: [false, true], [false, true])
    func clearingWhatWasOverAKnownFailureIsNotNewToAnotherPeek(restored: Bool, question: Bool) throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = open("FP")
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let told = try #require(rig.store.sessions["s"]).peekAlertSince
        if question {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        }
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        let heard = rig.played
        rig.later()

        rig.send("PostToolUse", agent: "codex", question ? workerQuestion("w1") : workerAsks("w2"))

        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 1)
        #expect(rig.store.sessions["s"]?.peekAlertSince == told, "back to when the failure was told")
        #expect(rig.played == heard)

        // What is asked next is new.
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question ? workerQuestion("w3") : workerAsks("w3"))
        #expect(try peekCount(rig) == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func aQuestionAskedAndAnsweredDuringAnotherPeekLeavesAKnownFailureOld(restored: Bool, permission: Bool) throws {
        var rig = Rig()
        if restored {
            let asked: [(String, [String: Any])] = permission ? [("PermissionRequest", workerAsks("w2"))] : []
            try rig.restart([("SessionStart", [:]), failedTurn] + asked)
        } else {
            rig = open(permission ? "FP" : "F")
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try openPeekOnAnotherSession(&rig)
        let alertSince = try #require(rig.store.sessions["s"]).peekAlertSince
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        try #require(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 2, "the question is new")
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 1)
        #expect(rig.store.sessions["s"]?.peekAlertSince == alertSince)
    }

    /// A new permission over a failure already heard sounds as that failure again, so it is a new alert.
    @Test func aNewPermissionOverAKnownFailureIsNewToAnotherPeek() throws {
        var rig = open("F")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))

        #expect(rig.played.last == "Sosumi")
        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 2)
    }

    @Test func thePeekForANewPermissionOverAKnownFailureStartsWithIt() throws {
        var rig = open("F")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.controller.set(.collapsed, opener: .click)
        let failed = try #require(rig.store.sessions["s"]).peekAlertSince
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))

        try #require(rig.controller.ui.peekID == "s")
        #expect(try #require(rig.controller.ui.peekSince) > failed)
        #expect(rig.controller.ui.peekSince == rig.store.sessions["s"]?.peekAlertSince)
    }

    @Test(arguments: ["QF", "QPF"])
    func answeringOverAnUnheardFailureIsNewToAnotherPeek(order: String) throws {
        var rig = open(order)
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        rig.later()

        rig.send("PostToolUse", agent: "codex", request("Q"))

        #expect(rig.played.last == "Sosumi")
        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 2)
    }

    /// A question in another session and a pending review in a third, for the shortcut to take turns with.
    private func addWaitingSessions(_ rig: inout Rig) throws {
        rig.send("PreToolUse", session: "b", askQuestion)
        rig.send("SessionStart", session: "r", agent: "codex")
        rig.send("PermissionRequest", session: "r", agent: "codex", workerAsks("w9"))
        try #require(rig.store.sessions["r"]?.hasOnlyCodexWorkerPermissions == true)
    }

    private func press(_ cycle: inout WaitingSessionCycle, _ rig: Rig, _ count: Int = 1) -> [String] {
        (0..<count).compactMap { _ in cycle.next(in: rig.store.ordered, localWaiting: [])?.id }
    }

    @Test(arguments: [false, true])
    func answeringOverAKnownFailureIsNotANewWaitForTheShortcut(restored: Bool) throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = open("FP")
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try addWaitingSessions(&rig)
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        var cycle = WaitingSessionCycle()
        try #require(press(&cycle, rig, 2) == ["s", "b"])
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(press(&cycle, rig) == ["r"], "the review not yet visited goes first")
    }

    /// A repeat keeps the time the failure was told at, also after a question has come and gone over the row,
    /// whose answer would otherwise date it.
    @Test(arguments: [false, true])
    func aRepeatedFailureIsNotANewWait(restored: Bool) throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = open("FP")
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let told = try #require(rig.store.sessions["s"]).peekAlertSince
        rig.controller.set(.collapsed, opener: .click)
        rig.controller.uptime = { 100 }  // what arrives next joins the peek rather than replacing it
        rig.later()
        try addWaitingSessions(&rig)
        try #require(rig.controller.ui.peekID == "b")
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        var cycle = WaitingSessionCycle()
        try #require(press(&cycle, rig, 2) == ["s", "b"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        let count = try peekCount(rig)
        rig.later()

        // The permission stays open, so the row stays among the shortcut's turns.
        rig.send("StopFailure", agent: "codex", resumedFailure)

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(rig.store.sessions["s"]?.peekAlertSince == told)
        #expect(try peekCount(rig) == count)
        #expect(press(&cycle, rig) == ["r"], "the review not yet visited goes first")
    }

    /// The cycle takes rows as they are, so it is handed one row asked later and then earlier. Only a
    /// failure that is both shown and known keeps its wait when the time falls back.
    @Test(arguments: [true, false])
    func anEarlierAlertTimeIsOtherwiseANewWaitForTheShortcut(failureShown: Bool) throws {
        func row(asked: Double) throws -> AgentSession {
            var rig = Rig()
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
            // Told to nobody, the shown failure stays unknown.
            if failureShown { rig.store.onTransition = nil }
            rig.send("SessionStart", agent: "codex")
            rig.deliver("StopFailure", at: 10, failedTurn.1)
            if !failureShown { rig.deliver("UserPromptSubmit", at: 20, ["prompt": "again", "turn_id": "turn2"]) }
            rig.deliver("PermissionRequest", at: asked, failureShown ? workerAsks("w1") : workerQuestion("w1"))
            return try #require(rig.store.sessions["s"])
        }
        var others = Rig()
        others.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: others.store.codexHome) }
        try addWaitingSessions(&others)
        let other = try #require(others.store.sessions["b"])
        let review = try #require(others.store.sessions["r"])
        let (later, earlier) = (try row(asked: 80), try row(asked: 60))
        try #require(earlier.peekAlertSince < later.peekAlertSince)
        try #require(earlier.hasKnownFailure != failureShown && (earlier.phaseForDisplay == .error) == failureShown)
        var cycle = WaitingSessionCycle()
        func press(_ rows: [AgentSession]) -> String? { cycle.next(in: rows, localWaiting: [])?.id }
        try #require(press([later, other]) == "s")
        try #require(press([later, other]) == "b")

        #expect(press([earlier, other, review]) == "s")
    }

    @Test func aKnownFailureUncoveredBehindAnotherSessionsPeekLeavesItAlone() throws {
        var rig = open("FQ")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let opened = rig.controller.uptime()
        rig.controller.uptime = { opened + 60 }  // long after the first peek, so the next alert takes over
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "b")
        let generation = ui.peekGeneration
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.peekID == "b")
        #expect(ui.peekGeneration == generation, "the other session's peek was not presented again")
    }

    /// What the shortcut does take as a new wait: a failure not heard before that the answer uncovers, or a
    /// question asked after a known one.
    @Test(arguments: [true, false])
    func aNewWaitOverAFailureIsNewToTheShortcut(uncovered: Bool) throws {
        var rig = open(uncovered ? "QPF" : "FP")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try addWaitingSessions(&rig)
        if !uncovered {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        }
        var cycle = WaitingSessionCycle()
        try #require(press(&cycle, rig, 2) == ["s", "b"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        if !uncovered {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w3"))
        }

        #expect(press(&cycle, rig) == ["s"])
    }
}

/// The prompt of a second failed turn, delivered after its failure.
private enum LatePrompt: CaseIterable {
    case own, relayed, classifier, behindAnotherRepeat
}

/// One session, "s", whose events each carry their own stamp however late they are delivered.
@MainActor
private struct TurnRig {
    let agent: String
    let phone: ApprovalRig
    var rig: Rig
    private let classifier: Bool

    init(_ agent: String, classifier: Bool = false) throws {
        var config = ApprovalRig.qrConfig(FakePhone())
        config.alerts["agy"] = ["error": true]  // off until the user turns it on
        let phone = try ApprovalRig(config: config, start: false)
        (self.agent, self.phone, self.classifier) = (agent, phone, classifier)
        rig = Rig(phone: phone.notifications)
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        ingest("SessionStart", at: 1)
    }

    func ingest(_ name: String, at ts: Double, _ extra: [String: Any] = [:], replay: Bool = false) {
        var envelope = agentEnvelope(name, session: "s", agent: agent, ts: ts, extra: extra)
        if classifier { envelope["classifier"] = true }
        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit, which would hide a second alert
        rig.store.ingest(envelope, replay: replay)
    }

    func fail(at ts: Double, replay: Bool = false) {
        ingest("StopFailure", at: ts, ["error": "rate limited"], replay: replay)
    }

    func prompt(at ts: Double, _ text: String = "go on", replay: Bool = false) {
        ingest("UserPromptSubmit", at: ts, ["prompt": text], replay: replay)
    }

    /// A worker's question over the row, then its answer.
    func askAndAnswer(at ts: Double) {
        ingest("PermissionRequest", at: ts, question)
        ingest("PostToolUse", at: ts + 1, question)
    }

    var question: [String: Any] {
        agent == "codex" ? workerQuestion("w1") : askQuestion.merging(sub("a1")) { _, worker in worker }
    }

    /// Past every cooldown, with the island closed again.
    func moveOn() {
        rig.later()
        rig.controller.set(.collapsed, opener: .click)
    }

    var session: AgentSession { get throws { try #require(rig.store.sessions["s"]) } }

    /// How often the agent's failure tone has played.
    var sounded: Int {
        let tone = ["claude": "Basso", "codex": "Sosumi"][agent] ?? "Funk"
        return rig.played.filter { $0 == tone }.count
    }

    func phoneErrors() async throws -> Int {
        try await published(to: phone).filter { $0.hasSuffix("hit an error") }.count
    }
}

@MainActor
@Suite struct SoundMomentNewTurnFailureTests {
    @Test(arguments: [
        ("claude", LatePrompt.own), ("claude", .relayed), ("claude", .classifier), ("claude", .behindAnotherRepeat),
        ("agy", .own),
    ])
    fileprivate func aNewTurnsFailureIsAnnouncedOnce(agent: String, prompt: LatePrompt) async throws {
        let row = try TurnRig(agent, classifier: prompt == .classifier)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        let text = prompt == .relayed ? "<agent-message from=\"x\">done</agent-message>" : "go on"
        row.fail(at: 10)
        let told = try row.session.peekAlertSince
        try #require(row.sounded == 1)
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 20)
        if prompt == .behindAnotherRepeat { row.fail(at: 21) }
        try #require(row.sounded == 1, "nothing says yet that it is not a repeat")
        #expect(try row.session.peekAlertSince == told)

        row.prompt(at: 19.9, text)

        #expect(row.sounded == 2)
        #expect(row.rig.controller.ui.mode == .peek && row.rig.controller.ui.peekID == "s")
        #expect(try row.session.phase == .error)
        let retold = try row.session.peekAlertSince
        #expect(retold > told)
        #expect(try await row.phoneErrors() == 2)

        row.moveOn()
        row.prompt(at: 19.9, text)
        row.ingest("Notification", at: 24)
        row.prompt(at: 23, text)
        #expect(try await row.phoneErrors() == 2)
        row.askAndAnswer(at: 30)
        try #require(try row.session.phase == .error)
        #expect(row.sounded == 2)
        #expect(try row.session.peekAlertSince == retold)
    }

    /// The prompts arrive before the failure they belong to, the one sent first arriving last.
    @Test(arguments: ["claude", "agy"])
    func aTurnAnOlderPromptTrailsStillMakesTheNextFailureNews(agent: String) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        let told = try row.session.peekAlertSince
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("Notification", at: 19)
        row.prompt(at: 18)
        row.prompt(at: 9)
        try #require(row.sounded == 1)

        row.fail(at: 20)

        #expect(row.sounded == 2)
        #expect(try row.session.peekAlertSince > told)
        #expect(try await row.phoneErrors() == 2)
        row.moveOn()
        row.fail(at: 30)
        #expect(row.sounded == 2)
        #expect(try await row.phoneErrors() == 2)
    }

    /// Neither the failed turn's own prompt nor a subagent's begins a turn after it.
    @Test(arguments: [("claude", false), ("claude", true), ("agy", false)])
    func aPromptOfNoNewTurnLeavesARepeatSilent(agent: String, subagents: Bool) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        let theirs = sub("a1").merging(["prompt": "go on"]) { _, new in new }
        row.fail(at: 10)
        let told = try row.session.peekAlertSince
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("Notification", at: 18)
        if subagents { row.ingest("UserPromptSubmit", at: 15, theirs) } else { row.prompt(at: 9) }

        row.fail(at: 20)
        if subagents { row.ingest("UserPromptSubmit", at: 19.9, theirs) }

        #expect(row.sounded == 1)
        #expect(try row.session.phase == .error && row.session.peekAlertSince == told)
        #expect(try await row.phoneErrors() == 1)
    }

    /// The turn it began is the one that failed at that time.
    @Test(arguments: ["claude", "agy"], [(10.0, 0), (20, 1)])
    func aLatePromptStampedLikeAFailureBeganItsTurn(agent: String, prompt: (at: Double, alerts: Int)) throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("Notification", at: 21)
        let sounded = row.sounded

        row.prompt(at: prompt.at)

        #expect(row.sounded == sounded + prompt.alerts)
    }

    /// Only a failure in a row that already read Failed is said to come from work.
    @Test func aFailureThatChangesThePhaseIsReportedFromTheRealOne() throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.ingest("Stop", at: 5)
        var origins: [Phase] = []
        let announce = row.rig.store.onTransition
        row.rig.store.onTransition = { origins.append($1); announce?($0, $1) }

        row.fail(at: 10)
        row.fail(at: 20)
        row.prompt(at: 19.9)

        #expect(origins == [.yourTurn, .working])
    }

    @Test(arguments: [false, true])
    func aLatePromptOlderThanTheFailureLeavesTheRowAlone(repeated: Bool) throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.prompt(at: 5)
        row.fail(at: 10)
        if repeated { row.fail(at: 20) }
        row.ingest("Notification", at: 25)
        let before = try row.session
        let played = row.rig.played

        row.prompt(at: 3)

        #expect(try row.session == before)
        #expect(row.rig.played == played)
    }

    @Test(arguments: [false, true])
    func aLatePromptOnAWorkingRowShowsNothing(repeated: Bool) async throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        try #require(try await row.phoneErrors() == 1)
        if repeated { row.fail(at: 15) }
        row.moveOn()
        row.prompt(at: 20)
        row.ingest("Notification", at: 22)
        let before = try row.session
        try #require(before.phase == .working)
        let played = row.rig.played

        row.prompt(at: 12)

        let after = try row.session
        #expect(after.phase == .working && after.phaseSince == before.phaseSince)
        #expect(after.lastPrompt == before.lastPrompt)
        #expect(row.rig.played == played && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 30)
        #expect(row.sounded == 2)
        #expect(try await row.phoneErrors() == 2)
        row.moveOn()
        row.fail(at: 31)
        #expect(row.sounded == 2)
    }

    /// A question over the row keeps its wait, and the failure is heard once it is answered. One answered
    /// before the prompt arrives leaves the failure the later wait that began then.
    @Test(arguments: ["claude", "agy"], [false, true])
    func aNewTurnShownAroundAQuestionIsHeardOnce(agent: String, answeredFirst: Bool) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, row.question)
        if answeredFirst { row.ingest("PostToolUse", at: 22, row.question) }
        row.moveOn()
        let since = try row.session.phaseSince
        let played = row.rig.played
        let sent = try await row.phoneErrors()

        row.prompt(at: 19.9)

        #expect(try row.session.phaseSince == since)
        if !answeredFirst {
            #expect(row.rig.played == played)
            row.ingest("PostToolUse", at: 22, row.question)
        }
        try #require(try row.session.phase == .error)
        #expect(row.sounded == 2)
        #expect(try await row.phoneErrors() == sent + 1)
    }

    /// The row has waited on a worker since before the failure under it, so that wait is not the failure's.
    @Test func aNewTurnUnderAQuestionOpenSinceBeforeItsFailureLeavesTheWait() throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        row.ingest("PermissionRequest", at: 12, workerAsks("w1"))
        row.ingest("StopFailure", at: 20, resumedFailure)
        row.ingest("PermissionRequest", at: 21, workerQuestion("w2"))
        try #require(try row.session.phaseForDisplay == .attention)
        try #require(try row.session.phaseSince == at(12))

        row.prompt(at: 19.9)

        try #require(try row.session.hasKnownFailure == false)
        #expect(try row.session.phaseSince == at(12))
    }

    /// The same where a background subagent asks and the main turn fails under it.
    @Test(arguments: ["claude", "agy"], [false, true])
    func aFailureUnderAnOpenQuestionLeavesTheWait(agent: String, failedBefore: Bool) throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        if failedBefore { row.fail(at: 10) }
        row.moveOn()
        let sounded = row.sounded
        row.ingest("PermissionRequest", at: 12, row.question)

        row.fail(at: 20)

        try #require(try row.session.phase == .attention)
        #expect(try row.session.phaseSince == at(12))
        #expect(row.sounded == sounded)

        row.moveOn()
        row.ingest("PostToolUse", at: 22, row.question)

        try #require(try row.session.phase == .error)
        #expect(row.sounded == sounded + 1)
    }

    /// What is replayed from before a restart alerts nobody, and a turn that began between two replayed
    /// failures is no news about a live repeat of the newer one. That repeat's own late prompt is.
    @Test(arguments: ["claude", "agy"])
    func aReplayedNewTurnLeavesALiveRepeatSilent(agent: String) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.moveOn()
        row.fail(at: 10, replay: true)
        row.fail(at: 20, replay: true)
        row.prompt(at: 15, replay: true)
        try #require(try row.session.phase == .error && row.session.hasReplayedFailure)

        row.fail(at: 30)
        row.prompt(at: 12)  // older than the failure that one repeats

        #expect(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 0)

        row.prompt(at: 25)

        #expect(row.sounded == 1)
        #expect(try await row.phoneErrors() == 1)
    }

    /// A worker's permission over the second failure sounds as that failure, so the prompt that shows it was
    /// not a repeat has nothing left to tell.
    @Test func aLatePromptAfterTheFailureSoundedAgainIsSilent() throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, workerAsks("w1"))
        try #require(row.sounded == 2)
        row.moveOn()

        row.prompt(at: 19.9)
        row.ingest("PostToolUse", at: 22, workerAsks("w1"))

        try #require(try row.session.phase == .error)
        #expect(row.sounded == 2)
    }

    /// A failure spooled after the first read found no socket and nobody heard it.
    @Test func aFailureAfterAnUnheardOneIsAnnounced() throws {
        var rig = Rig()
        try rig.restart([("SessionStart", [:])], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate([failedTurn], agent: "claude")
        try #require(rig.store.sessions["s"]?.showsUnheardFailure == true)
        #expect(rig.played.isEmpty)

        rig.send("StopFailure", failedTurn.1)

        #expect(rig.played == ["Basso"])
    }

    /// Behind a worker's permission a second failure looks the same, and only the prompt that began its turn says
    /// it is not a repeat. It is heard once the permission goes. A prompt older than the first failure says nothing.
    @Test(arguments: [false, true], [18.0, 9])
    func aNewTurnsFailureBehindAPermissionIsAnnouncedWhenItGoes(promptFirst: Bool, promptAt: Double) async throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("PermissionRequest", at: 19, workerAsks("w1"))
        try #require(row.sounded == 2)
        row.moveOn()
        if promptFirst {
            row.ingest("Notification", at: 19.5)  // the main thread's, so the prompt is late here too
            row.prompt(at: promptAt)
        }
        row.ingest("StopFailure", at: 20, resumedFailure)
        if !promptFirst { row.prompt(at: promptAt) }

        try #require(try row.session.isFailedBehindWorkerPermission)
        #expect(row.sounded == 2 && row.rig.controller.ui.mode == .collapsed)
        #expect(try row.session.phaseSince == at(19))

        row.ingest("PostToolUse", at: 30, workerAsks("w1"))

        let news = promptAt > 10
        try #require(try row.session.phase == .error)
        #expect(row.sounded == (news ? 3 : 2))
        #expect(row.rig.controller.ui.mode == (news ? .peek : .collapsed))
        if news { #expect(try await row.phoneErrors() == 2) }
    }

    /// A worker's clock is its own, so its request can be asked and answered at later times than a failure that
    /// arrives after it. The waiting shortcut takes only a later wait than the one it visited for a new one.
    @Test func aNewTurnsFailureNeverMovesTheWaitBack() throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        row.ingest("PermissionRequest", at: 30, workerAsks("w1"))
        let visited = try row.session.peekAlertSince
        row.ingest("PostToolUse", at: 31, workerAsks("w1"))
        row.moveOn()
        let sounded = row.sounded
        row.ingest("Notification", at: 19)
        row.prompt(at: 18)

        row.fail(at: 20)

        #expect(row.sounded == sounded + 1)
        #expect(try row.session.phaseSince == at(31))

        row.moveOn()
        row.ingest("PermissionRequest", at: 25, workerAsks("w2"))

        try #require(try row.session.isFailedBehindWorkerPermission)
        #expect(row.sounded == sounded + 2)
        #expect(try row.session.peekAlertSince > visited)
    }

    /// A row whose failure, stamped 101, was spooled after the first read of the spool, so nobody has heard it.
    private func replayedFailure(_ agent: String) throws -> TurnRig {
        var row = try TurnRig(agent)
        try row.rig.restart([("SessionStart", [:])], agent: agent)
        try row.rig.replayLate([failedTurn], agent: agent)
        try #require(try row.session.showsUnheardFailure)
        try #require(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        return row
    }

    /// A hook spools its event before it sends it, so a failure can be replayed and then delivered live with
    /// the same time, even behind a later event.
    @Test(arguments: ["claude", "codex", "agy"], [false, true])
    func aLiveCopyOfAReplayedFailureIsAnnouncedOnce(agent: String, overtaken: Bool) async throws {
        let row = try replayedFailure(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        if overtaken { row.ingest("Notification", at: 102) }
        try #require(row.sounded == 0)

        row.ingest("StopFailure", at: 101, failedTurn.1)

        #expect(row.sounded == 1)
        #expect(row.rig.controller.ui.mode == .peek && row.rig.controller.ui.peekID == "s")
        #expect(try await row.phoneErrors() == 1)

        row.moveOn()
        row.ingest("StopFailure", at: 101, failedTurn.1)

        #expect(row.sounded == 1 && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 1)
    }

    /// Not an event of another kind, an older failure or a subagent's.
    @Test(arguments: ["claude", "codex", "agy"])
    func noOtherLiveEventAnnouncesAReplayedFailure(agent: String) async throws {
        let row = try replayedFailure(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }

        row.ingest("StopFailure", at: 50, failedTurn.1)
        row.ingest("Notification", at: 101)
        for ts in [101.0, 102, 101] {  // the last one overtaken
            row.ingest("StopFailure", at: ts, failedTurn.1.merging(sub("a1")) { _, theirs in theirs })
        }

        try #require(try row.session.showsUnheardFailure)
        #expect(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 0)
    }
}

/// What a subagent asks, under its `agent_id` or, as an older Codex sends it, only its rollout path.
private func asked(question: Bool, byPath: Bool, id: String = "w1") -> [String: Any] {
    var event = question ? workerQuestion(id) : workerAsks(id)
    if byPath {
        event["agent_id"] = nil
        event["transcript_path"] = codexWorkerThread
    }
    return event
}

@MainActor
@Suite struct SoundMomentRestartTests {
    private let started: (String, [String: Any]) = ("SessionStart", [:])
    private let prompted: (String, [String: Any]) = ("UserPromptSubmit", ["prompt": "go", "turn_id": "turn"])

    private func expectSilence(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(rig.played.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.controller.ui.mode == .collapsed, sourceLocation: sourceLocation)
    }

    @Test(arguments: [false, true], [false, true])
    func aSubagentsNewRequestAfterARestartIsAnnounced(question: Bool, byPath: Bool) throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)
        expectSilence(rig)

        rig.send("PermissionRequest", agent: "codex", asked(question: question, byPath: byPath))

        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    @Test(arguments: [false, true], ["PermissionRequest", "PostToolUse"])
    func aRepeatOrAnswerOfARestoredRequestIsSilent(question: Bool, event: String) throws {
        for byPath in [false, true] {
            var rig = Rig()
            let request = asked(question: question, byPath: byPath)
            try rig.restart([started, prompted, ("PermissionRequest", request)])
            defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
            try #require(rig.store.sessions["s"]?.phase == .attention)

            rig.send(event, agent: "codex", request)

            #expect((rig.store.sessions["s"]?.phase == .attention) == (event == "PermissionRequest"))
            expectSilence(rig)
        }
    }

    @Test func anotherPermissionOverARestoredReviewIsSilent() throws {
        var rig = Rig()
        try rig.restart([started, ("PermissionRequest", workerAsks("w1"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))

        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        expectSilence(rig)
    }

    @Test func answeringAQuestionAskedSinceTheRestartDismissesItsPeek() throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        try #require(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    /// Once the main session is heard from, the row is no longer restored, but its failure still is.
    @Test func aRestoredFailureStaysSilentAfterTheMainSessionIsHeardFrom() throws {
        var rig = Rig()
        try rig.restart([started, failedTurn, ("PermissionRequest", workerAsks("w2"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("SessionStart", agent: "codex", ["source": "compact"])
        rig.send("PostToolUse", agent: "codex", request("P"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        expectSilence(rig)
    }

    /// Clearing what was restored uncovers a failure that was also there before.
    @Test(arguments: ["Q", "P", "QP", "PQ"])
    func aFailureFromBeforeTheRestartIsNeverAnnounced(cleared: String) throws {
        var rig = Rig()
        try rig.restart([started, failedTurn] + cleared.map { ("PermissionRequest", request($0)) })
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        expectSilence(rig)

        for step in cleared {
            rig.later()
            rig.send("PostToolUse", agent: "codex", request(step))
            expectSilence(rig)
        }

        #expect(rig.store.sessions["s"]?.phase == .error)
    }

    @Test(arguments: [false, true], [false, true])
    func aNewRequestOverARestoredFailureIsAnnouncedAndTheFailureIsNot(question: Bool, restoredPermission: Bool) throws {
        var rig = Rig()
        let restored = restoredPermission ? [("PermissionRequest", workerAsks("w2"))] : []
        try rig.restart([started, failedTurn] + restored)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        // A permission over a failure that is already over a permission changes nothing, restart or not.
        let sounds = question ? ["Ping"] : restoredPermission ? [] : ["Sosumi"]

        rig.send("PermissionRequest", agent: "codex", asked(question: question, byPath: false))

        #expect(rig.played == sounds)
        #expect((rig.controller.ui.mode == .peek) == !sounds.isEmpty)
        for extra in [asked(question: question, byPath: false)] + (restoredPermission ? [workerAsks("w2")] : []) {
            rig.controller.set(.collapsed, opener: .click)
            rig.later()
            rig.send("PostToolUse", agent: "codex", extra)
            #expect(rig.played == sounds)
            #expect(rig.controller.ui.mode == .collapsed)
        }
        #expect(rig.store.sessions["s"]?.phase == .error)
    }

    /// The finished turn of a restored session stays silent; only what a subagent asks is news.
    @Test func aNewQuestionWhileARestoredTurnWaitsOnItsSubagentsIsAnnounced() throws {
        var rig = Rig()
        try rig.restart([prompted, ("PreToolUse", workerAsks("w1")), ("Stop", ["turn_id": "turn"])])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        #expect(rig.played == ["Ping"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        rig.send("SubagentStop", agent: "codex", ["agent_id": "w1", "turn_id": "turn"])

        try #require(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Ping"])
    }

    /// A live event stamped before the spool was read: a hook stamps its event when it starts.
    private func deliverEarly(_ name: String, _ extra: [String: Any], at ts: Double, to rig: Rig) {
        rig.store.ingest(agentEnvelope(name, session: "s", agent: "codex", ts: ts, extra: extra))
    }

    @Test func aLiveFailureStampedBeforeTheSpoolWasReadIsAnnounced() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)

        deliverEarly("StopFailure", failedTurn.1, at: 50, to: rig)

        #expect(rig.played == ["Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        #expect(try await published(to: phone) == ["Codex hit an error"])
    }

    /// The failure and the request over it both come from the spool: from before its first read, or written
    /// after that by hooks that found no socket.
    @Test(arguments: [false, true], [false, true])
    func aReplayedFailureIsHeardOnlyIfItFollowedTheFirstRead(question: Bool, followed: Bool) async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        let request = asked(question: question, byPath: false)
        let failure = [failedTurn, ("PermissionRequest", request)]
        if followed {
            try rig.restart([started, prompted])
            try rig.replayLate(failure)
        } else {
            try rig.restart([started, prompted] + failure)
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .attention)
        expectSilence(rig)

        rig.send("PostToolUse", agent: "codex", request)

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == (followed ? ["Sosumi"] : []))
        #expect(try await published(to: phone) == (followed ? ["Codex hit an error"] : []))

        // Once: a question asked and answered over it does not tell it again.
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w2"))
        #expect(rig.played == (followed ? ["Sosumi", "Ping"] : ["Ping"]))
    }

    /// The socket can deliver an event the spool has already replayed.
    @Test func aReplayedFailureDeliveredAgainStaysSilent() throws {
        var rig = Rig()
        try rig.restart([started, prompted, failedTurn])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        deliverEarly("StopFailure", failedTurn.1, at: 3, to: rig)
        expectSilence(rig)

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: [false, true])
    func aLiveRequestStampedBeforeTheSpoolWasReadStaysSilentInARestoredSession(question: Bool) throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        deliverEarly("PermissionRequest", asked(question: question, byPath: false), at: 50, to: rig)

        try #require(rig.store.sessions["s"]?.phase == .attention)
        expectSilence(rig)
    }

    @Test func thePhoneHearsOnlyWhatIsNewAfterARestart() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([started, failedTurn, ("PermissionRequest", workerAsks("w1"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        #expect(try await published(to: phone) == [])

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        #expect(try await published(to: phone) == ["Codex needs you"])

        // Answering it uncovers the failure from before the restart.
        rig.send("PostToolUse", agent: "codex", workerQuestion("w2"))
        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(try await published(to: phone) == ["Codex needs you"])
    }

    /// A background subagent's request outlives a failed turn, so one from before the restart can cover a
    /// failure that followed the first read. The replay told nobody, so whatever uncovers it does.
    @Test(arguments: ["hook", "bellhop", "expiry"])
    func aFailureUnderARequestFromBeforeTheRestartIsToldWhenUncovered(by way: String) async throws {
        let phone = try ApprovalRig(approval: [:], start: false)
        var rig = Rig(phone: phone.notifications)
        let request = subagentAsks("claude")
        try rig.restart([("PermissionRequest", request)], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate([("StopFailure", ["error": "rate limited"])], agent: "claude")
        try #require(rig.store.sessions["s"]?.phase == .attention)
        expectSilence(rig)
        rig.store.clock = { at(1000) }

        switch way {
        case "hook": rig.send("PostToolUse", request)
        case "bellhop":
            rig.store.permissionAnswered(sessionID: "s", agentID: "a1", transcriptPath: nil, tool: "Bash")
        default: expire(rig, at: 10_000)
        }

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Basso"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        #expect(try await published(to: phone) == ["Claude hit an error"])
    }

    private func expire(_ rig: Rig, at time: Double) {
        rig.store.prune(now: at(time), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in nil })
    }

    /// Expiry is late by half an hour, so all it tells is a failure that nobody has heard.
    @Test(arguments: [false, true])
    func expiryTellsOnlyAFailureNobodyHasHeard(heard: Bool) async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        for step in heard ? "FQ" : "QF" {
            rig.later()
            rig.deliver(step)
            _ = try await published(to: phone)  // the phone keeps only the newest alert not yet sent
        }
        rig.later()
        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit, so a second alert would go out

        expire(rig, at: 10_000)

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == (heard ? ["Sosumi", "Ping"] : ["Ping", "Sosumi"]))
        let told = ["Codex hit an error", "Codex needs you"]
        #expect(try await published(to: phone) == (heard ? told : told.reversed()))
    }

    @Test func expiryUncoveringAFailureFromBeforeTheRestartIsSilent() throws {
        var rig = Rig()
        try rig.restart([started, failedTurn, ("PermissionRequest", workerAsks("w2"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        rig.controller.set(.collapsed, opener: .click)

        expire(rig, at: 10_000)

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    /// A reload while Bellhop runs replays what hooks spooled for want of a socket, then prunes. The replay
    /// tells nobody, but the prune can time out a question over a failure nobody has heard.
    @Test(arguments: [false, true])
    func aReloadTellsAFailureOnlyOnceItsQuestionHasTimedOut(timedOut: Bool) async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        // The question is stamped 102, so it times out half an hour after that.
        try rig.replayLate([failedTurn, ("PermissionRequest", workerQuestion("w1"))],
                           readAt: timedOut ? 2_000 : 1_800)

        try #require(rig.store.sessions["s"]?.phase == (timedOut ? .error : .attention))
        #expect(rig.played == (timedOut ? ["Sosumi"] : []))
        #expect(rig.controller.ui.mode == (timedOut ? .peek : .collapsed))
        if timedOut { #expect(rig.controller.ui.peekID == "s") }
        #expect(try await published(to: phone) == (timedOut ? ["Codex hit an error"] : []))
    }

    /// The question's worker goes quiet while another still waits: the row turns to the failure without a
    /// change of phase.
    @Test func expiringTheQuestionOverAnotherWorkersPermissionTellsTheFailure() throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.deliver("Q")
        rig.deliver("F")
        rig.deliver("PermissionRequest", at: 1_200, workerAsks("w2"))
        try #require(!rig.played.contains("Sosumi"))
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        expire(rig, at: 1_900)

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(rig.played.last == "Sosumi")
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// A path-only worker's event takes its own way into the row.
    @Test func aPathOnlyWorkersRequestThatOnlyTheSpoolToldOfIsSilent() throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        try rig.replayLate([("PermissionRequest", asked(question: true, byPath: true))])

        try #require(rig.store.sessions["s"]?.phase == .attention)
        expectSilence(rig)
    }

    @Test func aReplayedFailureIsNotTimedByAnEarlierOneThatWasHeard() throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        deliverEarly("StopFailure", failedTurn.1, at: 50, to: rig)
        try #require(rig.played == ["Sosumi"])
        deliverEarly("UserPromptSubmit", ["prompt": "again", "turn_id": "turn2"], at: 60, to: rig)

        try rig.replayLate("StopFailure", at: 70, ["turn_id": "turn2", "error": "rate limited"])

        let row = try #require(rig.store.sessions["s"])
        try #require(row.phase == .error && row.hasReplayedFailure)
        #expect(row.peekAlertSince == at(70))
    }

    /// The failure is stamped before the spool was read, but it arrived live and only the request hides it.
    @Test func aHiddenLiveFailureIsNotMadeOldByAReplayThatFollows() throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        deliverEarly("PermissionRequest", workerQuestion("w1"), at: 60, to: rig)
        deliverEarly("StopFailure", failedTurn.1, at: 50, to: rig)
        try rig.replayLate([("SessionStart", ["source": "compact"])])
        try #require(rig.store.sessions["s"]?.phase == .attention)
        expectSilence(rig)

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Sosumi"])
    }

    /// Only a failure from before a restart is kept from the phone.
    @Test func withoutARestartThePhoneStillHearsAnAnswerUncoverAToldFailure() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("StopFailure", agent: "codex", failedTurn.1)
        #expect(try await published(to: phone) == ["Codex hit an error"])
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        #expect(try await published(to: phone) == ["Codex hit an error", "Codex needs you"])

        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        #expect(try await published(to: phone) == ["Codex hit an error", "Codex needs you", "Codex hit an error"])
    }

    /// With phone approval on, "needs you" waits, and may still be waiting when the question is answered.
    @Test func aQueuedPhoneAlertIsDroppedWhenItsAnswerUncoversARestoredFailure() async throws {
        let phone = try ApprovalRig(approval: ["codex": true], start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([started, failedTurn])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        try #require(rig.store.sessions["s"]?.phase == .error)
        phone.scheduler.advance(by: PhoneNotifications.approvalGrace)

        #expect(try await published(to: phone) == [])
    }

    /// A live event stamped just before the replayed one that was delivered ahead of it.
    private func overtaken(_ name: String, _ extra: [String: Any], agent: String, in rig: Rig) throws {
        let ts = try #require(rig.store.sessions["s"]).updatedAt.timeIntervalSince(t0) - 0.5
        rig.store.ingest(agentEnvelope(name, session: "s", agent: agent, ts: ts, extra: extra))
    }

    /// What the rebind replays ahead of it: a tool call that asks nothing.
    private func unrelatedCall(_ agent: String) -> (String, [String: Any]) {
        ("PreToolUse", agent == "claude" ? inside("a2") : ["tool_name": "Read", "turn_id": "turn"])
    }

    /// A Claude subagent's request, or one of the Codex main thread.
    @Test(arguments: ["claude", "codex"])
    func anOvertakenNewRequestInARestoredSessionIsAnnounced(agent: String) throws {
        var rig = Rig()
        try rig.restart([prompted], agent: agent)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("UserPromptSubmit", agent: agent, prompted.1)
        try rig.replayLate([unrelatedCall(agent)], agent: agent)
        expectSilence(rig)

        try overtaken("PermissionRequest", agent == "claude" ? subagentAsks(agent) : askQuestion,
                      agent: agent, in: rig)

        #expect(rig.played == [agent == "claude" ? "Glass" : "Ping"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    @Test func anOvertakenAnswerOfARestoredRequestIsNotReported() throws {
        var rig = Rig()
        try rig.restart([("PermissionRequest", subagentAsks("claude"))], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate([unrelatedCall("claude")], agent: "claude")
        var reports = 0
        let report = rig.store.onTransition
        rig.store.onTransition = { reports += 1; report?($0, $1) }

        try overtaken("PostToolUse", subagentAsks("claude"), agent: "claude", in: rig)

        try #require(rig.store.sessions["s"]?.phase == .working)
        #expect(reports == 0)
        expectSilence(rig)
    }

    /// The last subagent's end finishes the turn, with nothing asked since the restart.
    @Test func anOvertakenSubagentStopThatFinishesARestoredTurnIsSilent() throws {
        var rig = Rig()
        try rig.restart([("SubagentStart", inside("a1"))], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("UserPromptSubmit", prompted.1)
        try rig.replayLate([("Stop", snapshot(["a1"]))], agent: "claude")
        try #require(rig.store.sessions["s"]?.phase == .working)

        try overtaken("SubagentStop", sub("a1"), agent: "claude", in: rig)

        try #require(rig.store.sessions["s"]?.phase == .yourTurn)
        expectSilence(rig)
    }

    /// The question's phone alert is still queued, so reporting the answer drops it.
    @Test func anOvertakenAnswerThatUncoversARestoredFailureDoesNotAnnounceIt() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([failedTurn], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", subagentAsks("claude"))
        try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })
        try rig.replayLate([unrelatedCall("claude")], agent: "claude")
        try #require(rig.played == ["Glass"])
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        try overtaken("PostToolUse", subagentAsks("claude"), agent: "claude", in: rig)
        phone.scheduler.advance(by: PhoneNotifications.approvalGrace)

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Glass"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(try await published(to: phone) == [])
    }
}
