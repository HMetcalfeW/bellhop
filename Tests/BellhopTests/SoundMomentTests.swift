import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// Hook events in, sounds out: a `SessionStore` feeding an `IslandController` whose player
/// writes to a recording output. No panel, no audio.
@MainActor
private struct Rig {
    let store: SessionStore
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

    init(mode: IslandMode = .collapsed, enabled: Bool = true, store: SessionStore? = nil,
         phone: PhoneNotifications? = nil) {
        _ = TestEnv.support
        let store = store ?? SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        self.store = store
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

    /// Wait for callbacks posted by the queued hook deliveries as well as the deliveries themselves.
    func drainSoundQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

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
    mutating func replayLate(_ name: String, at ts: Double, _ extra: [String: Any], agent: String = "codex") throws {
        let latest = max(tick, ts)
        tick = ts - 1
        try replayLate([(name, extra)], agent: agent)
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
    mutating func askOverAFailure(_ agent: String) async {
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
        await drainSoundQueue()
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
    func aFinishedTurnPlaysOneSoundInAnyMode(mode: IslandMode) async {
        var rig = Rig(mode: mode)
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x"]])
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aPermissionThenTheEndOfTheTurnPlaysNeedsYouThenFinished() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", askBash)
        rig.send("PermissionRequest", askBash)
        rig.send("Notification", ["notification_type": "permission_prompt", "message": "needs permission"])
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"], "one needs-you sound however many events announce it")
        rig.later()
        rig.send("PostToolUse", askBash)
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass", "Tink"])
    }

    @Test func queuedResolutionLetsTheFinishedSoundPlay() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        let store = rig.store
        let events = [agentEnvelope("PermissionRequest", session: "s", ts: 2, extra: askBash),
                      agentEnvelope("PostToolUse", session: "s", ts: 3, extra: askBash),
                      agentEnvelope("Stop", session: "s", ts: 4, extra: snapshot([]))]
        for event in events { DispatchQueue.main.async { store.ingest(event) } }

        await rig.drainSoundQueue()

        #expect(store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Tink"])
    }

    @Test func aResolvedAlertDoesNotInterruptAPlayingCompletion() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
        let events = rig.output.events

        rig.send("UserPromptSubmit", ["prompt": "go again"])
        rig.send("PermissionRequest", askBash)
        rig.send("PostToolUse", askBash)
        await rig.drainSoundQueue()

        #expect(rig.output.events == events)
    }

    @Test func resolvingAfterSoundAdmissionDoesNotUndoIt() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PermissionRequest", askBash)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])

        rig.send("PostToolUse", askBash)
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()

        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        #expect(rig.played == ["Glass"], "the playing alert still takes priority over a completion")
    }

    @Test func theSameRequestCanStillSoundAfterReorderedLifecycleRecovery() async throws {
        let rig = Rig()
        let store = rig.store
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: askBash))
        let request = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect(store.sessions["s"]?.trackedBriefRequests == [request])

        await rig.drainSoundQueue()

        #expect(store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Glass"])
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aReorderedEndCanSoundBeforeTheSessionResumes(outcome: (resolved: Bool, expired: Bool)) async {
        let rig = Rig()
        let store = rig.store
        var now = Date(timeIntervalSince1970: 5)
        store.clock = { now }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: askBash))
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        #expect(store.sessions["s"] == nil)
        if outcome.resolved {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 5, extra: askBash))
        }
        if outcome.expired { now += 60 }

        await rig.drainSoundQueue()

        let stillWaiting = !outcome.resolved && !outcome.expired
        #expect(rig.played == (stillWaiting ? ["Glass"] : []))
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect((store.sessions["s"]?.phase == .attention) == stillWaiting)
        await rig.drainSoundQueue()
        #expect(rig.played == (stillWaiting ? ["Glass"] : []))
    }

    @Test(arguments: [false, true], [false, true])
    func anAnsweredPermissionDoesNotSoundWhenRecovered(drainBeforeAnswer: Bool, shadowOnlyRequest: Bool) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { at(10) }
        let first = askBash.merging(["tool_use_id": "first"]) { _, id in id }
        let answered = askBash.merging(["tool_use_id": "answered"]) { _, id in id }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: first))
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 5, extra: first))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 6, extra: answered))
        try #require(store.sessions["s"]?.trackedBriefRequests.count == 1)
        let beforeAnswer = drainBeforeAnswer ? ["Glass"] : []
        if drainBeforeAnswer {
            await rig.drainSoundQueue()
            try #require(rig.played == beforeAnswer)
            rig.later()
        }

        store.permissionAnswered(sessionID: "s", agentID: nil, transcriptPath: nil, tool: "Bash")
        if shadowOnlyRequest {
            // The replacement is ahead of the notice, so only the suspended copy sees it.
            store.ingest(agentEnvelope("SubagentStart", session: "s", ts: 9, extra: sub("other")), replay: true)
            let notice = ["notification_type": "permission_prompt", "message": "Permission needed", "agent_id": "other"]
            store.ingest(agentEnvelope("Notification", session: "s", ts: 8, extra: notice))
        }
        try #require(store.sessions["s"]?.trackedBriefRequests.isEmpty == true)
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))

        #expect(store.sessions["s"]?.attention?.kind == .permission)
        #expect(store.sessions["s"]?.trackedBriefRequests.count == (shadowOnlyRequest ? 2 : 1))
        await rig.drainSoundQueue()
        #expect(rig.played == beforeAnswer + (shadowOnlyRequest ? ["Glass"] : []))
    }

    enum SuspendedInputDrain: CaseIterable {
        case beforeEnd, beforeResume, afterResume
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], SuspendedInputDrain.allCases)
    func aRecoveredInputSoundsAfterTheSuspendedWaitEnds(
        wait: (overlaps: Bool, replayedWait: Bool), drain: SuspendedInputDrain
    ) async throws {
        let (overlaps, replayedWait) = wait
        let rig = Rig()
        let store = rig.store
        store.clock = { at(60) }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 10, extra: ["prompt": "go"]))
        if replayedWait {
            let restored = askBash.merging(sub("restored")) { _, child in child }
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 26, extra: restored), replay: true)
        }
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 30, extra: askBash))
        if drain == .beforeEnd {
            await rig.drainSoundQueue()
            try #require(rig.played == ["Glass"])
            rig.later()
        }

        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 20))
        try #require(store.sessions["s"] == nil)
        // The replacement is ahead of the live input, so only the suspended session applies it.
        store.ingest(agentEnvelope("SubagentStart", session: "s", ts: 50, extra: sub("other")), replay: true)
        let input = ["notification_type": "elicitation_dialog", "message": "Enter a value", "agent_id": "other"]
        if overlaps { store.ingest(agentEnvelope("Notification", session: "s", ts: 35, extra: input)) }
        store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 40, extra: askBash))
        if !overlaps { store.ingest(agentEnvelope("Notification", session: "s", ts: 45, extra: input)) }
        try #require(store.sessions["s"]?.attention == nil)
        if drain == .beforeResume {
            await rig.drainSoundQueue()
            #expect(rig.played == (overlaps ? ["Glass"] : []))
            rig.later()
        }

        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 25))

        try #require(store.sessions["s"]?.attention?.kind == .input)
        #expect(store.sessions["s"]?.trackedBriefRequests.count == (replayedWait ? 2 : 1))
        await rig.drainSoundQueue()
        #expect(rig.played == (drain == .beforeEnd && !overlaps ? ["Glass", "Glass"] : ["Glass"]))
    }

    enum SuspendedPermissionReplay {
        case resolved, unrelatedCompletion, unrelatedPermission, resolvedThenUnrelatedPermission
    }

    @Test(arguments: [SuspendedPermissionReplay.resolved, .unrelatedCompletion, .unrelatedPermission,
                      .resolvedThenUnrelatedPermission])
    func aSuspendedSoundUsesReplayEvidenceBeforeTheSessionResumes(outcome: SuspendedPermissionReplay) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { Date(timeIntervalSince1970: 7) }
        let request = askBash.merging(["tool_use_id": "call1"]) { _, id in id }
        let unrelated = request.merging(sub("other")) { _, child in child }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: request))
        let original = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        #expect(store.sessions["s"] == nil)

        if outcome != .unrelatedPermission {
            let completed = outcome == .unrelatedCompletion ? unrelated : request
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 5, extra: completed), replay: true)
        }
        if outcome == .unrelatedPermission || outcome == .resolvedThenUnrelatedPermission {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 6, extra: unrelated), replay: true)
            #expect(store.sessions["s"]?.attentionFrom == "other")
        } else {
            #expect(store.sessions["s"]?.trackedBriefRequests.isEmpty == true)
        }

        let stillWaiting = outcome == .unrelatedCompletion || outcome == .unrelatedPermission
        let expected = stillWaiting ? ["Glass"] : []
        await rig.drainSoundQueue()
        #expect(rig.played == expected)

        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect(store.sessions["s"]?.trackedBriefRequests.contains(original) == stillWaiting)
        await rig.drainSoundQueue()
        #expect(rig.played == expected)
    }

    enum PermissionBesideReplay: CaseIterable {
        case pending, resolved, replayed, overlapping, afterGap
    }

    @Test(arguments: [false, true], PermissionBesideReplay.allCases)
    func aFreshWaitBesideARestoredPermissionRemainsEligibleAtSessionStart(
        overtaken: Bool, outcome: PermissionBesideReplay
    ) async throws {
        let rig = Rig()
        let store = rig.store
        let replayed = askBash.merging(["tool_use_id": "replayed", "agent_id": "other"]) { _, new in new }
        let fresh = askBash.merging(["tool_use_id": "fresh"]) { _, new in new }
        let next = askBash.merging(["tool_use_id": "next"]) { _, new in new }
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 5, extra: replayed), replay: true)
        let replayedRequest = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)

        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: overtaken ? 4 : 6, extra: fresh),
                     replay: outcome == .replayed)
        try #require(store.sessions["s"]?.trackedBriefRequests.count == 2)
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect(rig.controller.ui.mode == .collapsed)
        if outcome == .overlapping {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 7, extra: next))
        }
        if outcome == .resolved || outcome == .overlapping || outcome == .afterGap {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 8, extra: fresh))
        }
        if outcome == .afterGap {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 9, extra: next))
        }
        try #require(store.sessions["s"]?.trackedBriefRequests.contains(replayedRequest) == true)
        try #require(store.sessions["s"]?.phase == .attention)

        await rig.drainSoundQueue()

        let expectsSound = outcome == .pending || outcome == .overlapping || outcome == .afterGap
        #expect(rig.played == (expectsSound ? ["Glass"] : []))
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    enum RecoveredPermissionOutcome: CaseIterable {
        case pending, resolvedByReplay, overlapping, afterGap
    }

    @Test(arguments: [false, true], RecoveredPermissionOutcome.allCases)
    func aSuspendedPermissionQueuesOneSoundBesideAnUnrelatedReplay(
        drainBeforeStart: Bool, outcome: RecoveredPermissionOutcome
    ) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { at(7) }
        let resolved = outcome == .resolvedByReplay
        let fresh = askBash.merging(["tool_use_id": "fresh"]) { _, new in new }
        let replayed = askBash.merging(["tool_use_id": "replayed", "agent_id": "other"]) { _, new in new }
        let next = askBash.merging(["tool_use_id": "next"]) { _, new in new }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: fresh))
        let original = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        if resolved {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 5, extra: fresh), replay: true)
        }
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 6, extra: replayed), replay: true)
        let expected = resolved ? [] : ["Glass"]
        if drainBeforeStart {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
            rig.later()
        }

        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))

        try #require(store.sessions["s"]?.phase == .attention)
        #expect(store.sessions["s"]?.trackedBriefRequests.contains(original) == !resolved)
        if outcome == .overlapping {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 7, extra: next))
        }
        if outcome == .overlapping || outcome == .afterGap {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 8, extra: fresh))
        }
        if outcome == .afterGap {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 9, extra: next))
        }
        await rig.drainSoundQueue()
        #expect(rig.played == expected + (drainBeforeStart && outcome == .afterGap ? ["Glass"] : []))
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    enum ReplayedPermissionClear: CaseIterable {
        case wrongOrigin, typedFinish, noticeClear, newTurn
    }

    @Test(arguments: ReplayedPermissionClear.allCases)
    func aReplayedFinishLeavesAnUnheardRecoveredInputEligible(clear: ReplayedPermissionClear) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { at(10) }
        let request = askBash.merging(["tool_use_id": "first"]) { _, id in id }
        let finish = clear == .wrongOrigin ? request.merging(sub("other")) { _, child in child } : request
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        if clear == .noticeClear {
            let notice = ["notification_type": "permission_prompt", "message": "Permission needed"]
            store.ingest(agentEnvelope("Notification", session: "s", ts: 4, extra: notice))
        } else {
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 4, extra: request))
        }
        let original = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        if clear == .newTurn {
            store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 9, extra: ["prompt": "again"]), replay: true)
        } else {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 9, extra: finish), replay: true)
        }
        await rig.drainSoundQueue()
        #expect(rig.played == (clear == .wrongOrigin ? ["Glass"] : []))
        rig.later()

        let input = ["notification_type": "elicitation_dialog", "message": "Enter a value", "agent_id": "other"]
        store.ingest(agentEnvelope("Notification", session: "s", ts: 8, extra: input))
        try #require(store.sessions["s"]?.trackedBriefRequests.isEmpty == true)
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))

        #expect(store.sessions["s"]?.attention?.kind == .input)
        #expect(store.sessions["s"]?.trackedBriefRequests.contains(original) ==
                (clear == .wrongOrigin || clear == .noticeClear))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
    }

    @Test(arguments: [false, true])
    func aDelayedWorkerToolStartKeepsTheRepeatedPermissionsOwnLiveOrigin(replayed: Bool) {
        let input = ["command": "git fetch"]
        let first = AttentionTool(["tool_name": "Bash", "tool_use_id": "first", "tool_input": input])
        let next = AttentionTool(["tool_name": "Bash", "tool_use_id": "next", "tool_input": input])
        let escalated = ["command": "git fetch", "sandbox_permissions": "require_escalated"]
        let request = AttentionTool(["tool_name": "Bash", "tool_input": escalated], isRequest: true, codexWorker: true)
        var ledger = ToolAttentionRequests<WorkerAttentionKind>()
        _ = ledger.apply("PreToolUse", tool: first, attention: nil, from: "worker", at: at(1))
        _ = ledger.apply("PermissionRequest", tool: request, attention: .permission, from: "worker", at: at(3))
        _ = ledger.apply("PermissionRequest", tool: request, attention: .permission, from: "worker",
                         at: at(4), openedLive: !replayed)
        #expect(ledger.pending.map(\.at) == [at(3)])

        _ = ledger.apply("PreToolUse", tool: next, attention: nil, from: "worker", at: at(2), openedLive: replayed)

        #expect(ledger.pending.map(\.at) == [at(3), at(4)])
        #expect(ledger.pending.map(\.openedLive) == [false, !replayed])
    }

    struct SuspendedNotificationReplay: Sendable {
        var event: String? = nil
        var at = 5.0
        var origin: String? = nil
        var noticeOrigin: String? = nil
        var notice = "permission_prompt"
        var sounds = true
        var recoversNotice = true
    }

    @Test(arguments: [false, true], [
        SuspendedNotificationReplay(),
        .init(event: "PostToolUse", sounds: false),
        .init(event: "PostToolUse", at: 3.5),
        .init(event: "PostToolUse", at: 4, origin: "other"),
        .init(event: "PostToolUse", origin: "other", sounds: false),
        .init(event: "PostToolUse", origin: "other", noticeOrigin: "worker"),
        .init(event: "PostToolUseFailure", at: 4, origin: "worker", noticeOrigin: "worker", sounds: false),
        .init(event: "PreToolUse", origin: "other", sounds: false),
        .init(event: "PermissionRequest", sounds: false),
        .init(event: "PermissionRequest", origin: "other"),
        .init(event: "UserPromptSubmit", sounds: false, recoversNotice: false),
        .init(event: "PostToolUse", origin: "other", notice: "elicitation_dialog"),
        .init(event: "PostToolUse", notice: "elicitation_dialog", sounds: false),
        .init(event: "Notification", notice: "elicitation_dialog", sounds: false),
    ])
    func suspendedNoticeSoundFollowsReplayClearings(
        drainBeforeResume: Bool, replay: SuspendedNotificationReplay
    ) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { Date(timeIntervalSince1970: 6) }
        var notice: [String: Any] = ["notification_type": replay.notice, "message": "Please respond"]
        notice["agent_id"] = replay.noticeOrigin
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("Notification", session: "s", ts: 4, extra: notice))
        let original = try #require(store.sessions["s"]?.trackedBriefRequests.first)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        #expect(store.sessions["s"] == nil)

        if let event = replay.event {
            var fields = event == "Notification" ? notice : askBash
            fields["agent_id"] = replay.origin
            fields["tool_use_id"] = "call1"
            fields["message"] = "A later event"
            store.ingest(agentEnvelope(event, session: "s", ts: replay.at, extra: fields), replay: true)
            #expect(store.sessions["s"] != nil)
        }

        let expected = replay.sounds ? ["Glass"] : []
        if drainBeforeResume {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
        }
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect(store.sessions["s"]?.trackedBriefRequests.contains(original) == replay.recoversNotice)
        await rig.drainSoundQueue()
        #expect(rig.played == expected)
    }

    @Test(arguments: [false, true])
    func reusingTheToolIDDoesNotPlayTheEarlierAlert(endSession: Bool) async throws {
        var rig = Rig()
        let request = askBash.merging(["tool_use_id": "call1"]) { _, id in id }
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PermissionRequest", request)
        let first = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        if endSession {
            rig.send("SessionEnd")
        } else {
            rig.send("PostToolUse", request)
        }
        rig.send("UserPromptSubmit", session: "other", agent: "codex", ["prompt": "go"])
        rig.send("Stop", session: "other", agent: "codex", snapshot([]))
        if endSession { rig.send("SessionStart") }
        rig.send("PermissionRequest", request)
        let second = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        #expect(first.id != second.id)

        await rig.drainSoundQueue()

        // The earlier alert would take priority over the intervening completion.
        #expect(rig.played == ["Pop", "Glass"])
    }

    @Test(arguments: [false, true])
    func aReplayedPermissionCannotCarryASoundAcrossALiveWaitGap(answeredInBellhop: Bool) async throws {
        var rig = Rig()
        let first = askBash.merging(["tool_use_id": "first"]) { _, id in id }
        let next = askBash.merging(["tool_use_id": "next"]) { _, id in id }
        let restored = askBash.merging(["tool_use_id": "restored", "agent_id": "other"]) { _, value in value }
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("other"))
        rig.send("PermissionRequest", first)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 3.5, extra: restored), replay: true)
        if answeredInBellhop {
            rig.store.permissionAnswered(sessionID: "s", agentID: nil, transcriptPath: nil, tool: "Bash")
        } else {
            rig.send("PostToolUse", first)
        }
        try #require(rig.store.sessions["s"]?.phase == .attention)
        try #require(rig.store.sessions["s"]?.attentionFrom == "other")
        try #require(rig.store.sessions["s"]?.trackedBriefRequests.count == 1)

        rig.send("UserPromptSubmit", session: "codex", agent: "codex", ["prompt": "go"])
        rig.send("Stop", session: "codex", agent: "codex", snapshot([]))
        rig.send("PermissionRequest", next)

        try #require(rig.store.sessions["s"]?.trackedBriefRequests.count == 2)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Pop", "Glass"])
    }

    @Test func expiringAChildPermissionEndsItsQueuedSoundUnderAReplayedMainPermission() async throws {
        let rig = Rig()
        let store = rig.store
        let expiry = AgentSession.subagentExpiry + 4
        let restored = askBash.merging(["tool_use_id": "restored"]) { _, id in id }
        let child = askBash.merging(["tool_use_id": "child", "agent_id": "worker"]) { _, value in value }
        let next = askBash.merging(["tool_use_id": "next"]) { _, id in id }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("SubagentStart", session: "s", ts: 2, extra: sub("worker")))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 2.5, extra: restored), replay: true)
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 3, extra: child))
        try #require(store.sessions["s"]?.trackedBriefRequests.count == 2)

        store.prune(now: at(expiry), alive: { _ in true }, descendants: { _ in [] }, startOf: { _ in nil })

        try #require(store.sessions["s"]?.phase == .attention)
        try #require(store.sessions["s"]?.trackedBriefRequests.count == 1)
        store.ingest(agentEnvelope("UserPromptSubmit", session: "other", agent: "codex", ts: expiry + 1,
                                   extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("Stop", session: "other", agent: "codex", ts: expiry + 2, extra: snapshot([])))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: expiry + 3, extra: next))

        try #require(store.sessions["s"]?.trackedBriefRequests.count == 2)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Pop", "Glass"])
    }

    @Test(arguments: [false, true])
    func aReplayedCodexQuestionCannotCarryASoundAcrossALiveWaitGap(overlaps: Bool) async throws {
        var rig = Rig()
        let first = workerQuestion("w1")
        let next = workerQuestion("w3")
        rig.send("SessionStart", agent: "codex")
        rig.send("PermissionRequest", agent: "codex", first)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 2.5,
                                       extra: workerQuestion("w2")), replay: true)
        if overlaps { rig.send("PermissionRequest", agent: "codex", next) }
        rig.send("PostToolUse", agent: "codex", first)
        try #require(rig.store.sessions["s"]?.phase == .attention)
        try #require(rig.store.sessions["s"]?.questionRequests.count == (overlaps ? 2 : 1))

        rig.send("UserPromptSubmit", session: "other", ["prompt": "go"])
        rig.send("Stop", session: "other", snapshot([]))
        if !overlaps { rig.send("PermissionRequest", agent: "codex", next) }

        try #require(rig.store.sessions["s"]?.questionRequests.count == 2)
        await rig.drainSoundQueue()
        #expect(rig.played == (overlaps ? ["Ping"] : ["Tink", "Ping"]))
    }

    @Test func anUnrelatedRowEndingDoesNotQuietAnAttentionSound() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", session: "other", ["prompt": "go"])
        rig.send("PermissionRequest", askBash)
        rig.send("SessionEnd", session: "other")

        await rig.drainSoundQueue()

        #expect(rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.played == ["Glass"])
    }

    @Test func aRequestStillSoundsUnderAnotherRequestInItsRow() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("first"))
        rig.send("SubagentStart", sub("second"))
        rig.send("PermissionRequest", askBash.merging(sub("first")) { _, child in child })
        rig.send("PermissionRequest", askBash.merging(sub("second")) { _, child in child })
        #expect(rig.store.sessions["s"]?.attentionFrom == "second")
        #expect(rig.store.sessions["s"]?.trackedBriefRequests.count == 2)

        await rig.drainSoundQueue()

        #expect(rig.played == ["Glass"])
    }

    @Test(arguments: [false, true])
    func aLiveRequestCanTakeOverTheSoundAsTheFirstRequestResolves(suspended: Bool) async {
        var rig = Rig()
        rig.store.clock = { at(7) }
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("first"))
        rig.send("SubagentStart", sub("second"))
        let first = askBash.merging(sub("first")) { _, child in child }
        let second = askBash.merging(sub("second")) { _, child in child }
        rig.send("PermissionRequest", first)
        rig.send("PermissionRequest", second)
        rig.send("PostToolUse", first)
        #expect(rig.store.sessions["s"]?.attentionFrom == "second")
        #expect(rig.store.sessions["s"]?.trackedBriefRequests.count == 1)

        if suspended {
            rig.store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
            #expect(rig.store.sessions["s"] == nil)
        }
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])

        if suspended {
            rig.store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
            #expect(rig.store.sessions["s"]?.attentionFrom == "second")
            await rig.drainSoundQueue()
            #expect(rig.played == ["Glass"])
        }
    }

    @Test(arguments: [false, true])
    func anInputDialogReplacementInheritsTheSoundOnlyWhenLive(replay: Bool) async throws {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Notification", ["notification_type": "elicitation_dialog", "message": "First input"])
        let first = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        let event = agentEnvelope("Notification", session: "s", ts: 3,
                                  extra: ["notification_type": "elicitation_dialog", "message": "Second input"])
        rig.store.ingest(event, replay: replay)
        let second = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        #expect(first.id != second.id)
        #expect(rig.store.sessions["s"]?.phase == .attention)

        await rig.drainSoundQueue()

        #expect(rig.played == (replay ? [] : ["Glass"]))
    }

    @Test(arguments: [false, true])
    func aPermissionNotificationFollowsItsTypedRequest(resolved: Bool) async throws {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        let notification = ["notification_type": "permission_prompt", "message": "Waiting for permission"]
        rig.send("Notification", notification)
        let notice = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        rig.send("PermissionRequest", askBash)
        let typed = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        #expect(notice.id != typed.id)
        if resolved {
            rig.send("PostToolUse", askBash)
            rig.send("Stop", snapshot([]))
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (resolved ? ["Tink"] : ["Glass"]))
    }

    @Test(arguments: [false, true], [false, true])
    func aCodexWorkerSoundsOnlyWhileItsRequestIsOpen(hosted: Bool, resolved: Bool) async {
        var rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let row = hosted ? "root" : worker
        let request: [String: Any] = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        if hosted {
            rig.send("SessionStart", session: row, agent: "codex")
            rig.send("SubagentStart", session: row, agent: "codex", ["agent_id": worker, "turn_id": "turn"])
        }
        rig.send("PermissionRequest", session: row, agent: "codex", request)
        #expect(rig.store.sessions[row]?.phase == .attention)
        #expect(rig.store.sessions[row]?.attentionFrom == (hosted ? worker : nil))
        if resolved {
            rig.send("PostToolUse", session: row, agent: "codex", request)
            #expect(rig.store.sessions[row]?.phase != .attention)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (resolved ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true], [false, true])
    func aHiddenWorkerPermissionCanTakeOverTheSoundOnlyWhenLive(hosted: Bool, replay: Bool) async throws {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let row = hosted ? "root" : worker
        func event(_ name: String, _ ts: Double, tool: String, id: String, replay: Bool = false) {
            rig.store.ingest(agentEnvelope(name, session: row, agent: "codex", ts: ts,
                                          extra: ["agent_id": worker, "turn_id": "turn",
                                                  "tool_name": tool, "tool_use_id": id]), replay: replay)
        }
        if hosted { rig.store.ingest(agentEnvelope("SessionStart", session: row, agent: "codex")) }

        event("PermissionRequest", 2, tool: "Read", id: "first")
        event("PermissionRequest", 3, tool: "Write", id: "survivor", replay: replay)
        let survivor = try #require(rig.store.sessions[row]?.trackedBriefRequests.first)
        event("PermissionRequest", 4, tool: "Bash", id: "latest")
        #expect(rig.store.sessions[row]?.attention?.title == "Allow Bash?")
        event("PostToolUse", 5, tool: "Read", id: "first")
        event("PostToolUse", 6, tool: "Bash", id: "latest")
        #expect(rig.store.sessions[row]?.trackedBriefRequests == [survivor])
        #expect(rig.store.sessions[row]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (replay ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aNewerReplayedWorkerPermissionDoesNotHideAnOlderLiveSound(hosted: Bool) async throws {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let row = hosted ? "root" : worker
        if hosted { rig.store.ingest(agentEnvelope("SessionStart", session: row, agent: "codex")) }
        rig.store.ingest(agentEnvelope("PermissionRequest", session: row, agent: "codex", ts: 2,
                                      extra: ["agent_id": worker, "turn_id": "turn",
                                              "tool_name": "Read", "tool_use_id": "first"]))
        let first = try #require(rig.store.sessions[row]?.trackedBriefRequests.first)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: row, agent: "codex", ts: 3,
                                      extra: ["agent_id": worker, "turn_id": "turn",
                                              "tool_name": "Write", "tool_use_id": "second"]), replay: true)
        #expect(rig.store.sessions[row]?.trackedBriefRequests.first != first)
        #expect(rig.store.sessions[row]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: [("UserPromptSubmit", true), ("Interrupt", false)])
    func hostedWorkerSoundRespectsCutoffsAtTheRequestsTimestamp(cutoff: String, heard: Bool) async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let row = "root"
        rig.store.ingest(agentEnvelope("SessionStart", session: row, agent: "codex"))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: row, agent: "codex", ts: 2,
                                      extra: ["agent_id": worker, "turn_id": "turn",
                                              "tool_name": "Read", "tool_use_id": "first"]))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: row, agent: "codex", ts: 3,
                                      extra: ["agent_id": worker, "turn_id": "turn",
                                              "tool_name": "Write", "tool_use_id": "second"]), replay: true)
        rig.store.ingest(agentEnvelope(cutoff, session: row, agent: "codex", ts: 2, extra: ["prompt": "go"]))
        #expect(rig.store.sessions[row]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (heard ? ["Ping"] : []))
    }

    @Test(arguments: [(false, false, 1.0), (false, false, 2.0), (true, false, 1.0), (false, true, 1.0)])
    func aDetachedWorkersSoundFollowsItsLiveRequestToItsHost(replay: Bool, resolved: Bool, rootStart: Double) async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let request: [String: Any] = ["agent_id": worker, "turn_id": "turn",
                                      "tool_name": "Read", "tool_use_id": "read"]
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 2, extra: request),
                         replay: replay)
        #expect(rig.store.sessions[worker]?.phase == .attention)
        rig.store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: rootStart))
        #expect(rig.store.sessions[worker] == nil)
        #expect(rig.store.sessions[root]?.attentionFrom == worker)
        if resolved {
            rig.store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 3, extra: request))
            #expect(rig.store.sessions[root]?.phase != .attention)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (replay || resolved ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aSurvivingWaitCanFollowAnOverlappingWorkerRequestToItsHost(replay: Bool) async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let first = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "first"]
        let second = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "second"]
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 2, extra: first))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 3, extra: second),
                         replay: replay)
        rig.store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        rig.store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 4, extra: first))
        #expect(rig.store.sessions[worker] == nil)
        #expect(rig.store.sessions[root]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (replay ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aHostsLiveRequestCanTakeOverAPromotedWorkersSound(replay: Bool) async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let first = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "first"]
        let second = ["tool_name": "Write", "tool_use_id": "second"]
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 2, extra: first))
        rig.store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        #expect(rig.store.sessions[worker] == nil)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 3, extra: second),
                         replay: replay)
        rig.store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 4, extra: first))
        #expect(rig.store.sessions[root]?.phase == .attention)
        #expect(rig.store.sessions[root]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (replay ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aPromotedWaitSurvivesAnInterruptCutoffOnlyWithALiveRequestBeyondIt(replay: Bool) async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let first = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "first"]
        let second = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "second"]
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 2, extra: first))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 4, extra: second),
                         replay: replay)
        #expect(rig.store.sessions[root] == nil)
        rig.store.ingest(agentEnvelope("Interrupt", session: root, agent: "codex", ts: 3))
        #expect(rig.store.sessions[worker] == nil)
        #expect(rig.store.sessions[root]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (replay ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aProvisionalWorkersSoundFollowsAConfirmedLiveWait(interrupted: Bool) async throws {
        _ = TestEnv.support
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        let rollout = store.codexHome.appendingPathComponent("sessions/rollout-\(worker).jsonl")
        let request = ["turn_id": "turn", "tool_name": "Read", "tool_use_id": "read",
                       "transcript_path": rollout.path]
        store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        store.ingest(agentEnvelope("PermissionRequest", session: worker, agent: "codex", ts: 3, extra: request))
        try #require(deadlines.count == 1)
        deadlines.removeFirst()()
        #expect(store.sessions[worker]?.attention?.title == "Allow Read?")

        if interrupted {
            store.ingest(agentEnvelope("Interrupt", session: root, agent: "codex", ts: 4))
        }
        store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: interrupted ? 5 : 2,
                                   extra: ["agent_id": worker, "turn_id": "turn"]))
        #expect(store.sessions[worker] == nil)
        #expect(store.sessions[root]?.attention?.title == (interrupted ? nil : "Allow Read?"))

        await rig.drainSoundQueue()

        #expect(rig.played == (interrupted ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true], [(false, false), (true, false), (false, true)])
    func aNestedWorkersSoundFollowsEachConfirmedHost(secondPromotion: Bool, outcome: (replay: Bool, resolved: Bool))
        async throws {
        _ = TestEnv.support
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let worker = "30303030-3030-3030-3030-303030303030"
        let intermediate = "40404040-4040-4040-4040-404040404040"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        for id in secondPromotion ? [parent, intermediate] : [parent] {
            let rollout = store.codexHome.appendingPathComponent("sessions/rollout-\(id).jsonl")
            let deadline = deadlines.count
            store.ingest(agentEnvelope("PreToolUse", session: id, agent: "codex", ts: 2,
                                       extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": rollout.path]))
            try #require(deadlines.count == deadline + 1)
            deadlines.remove(at: deadline)()
            try #require(store.sessions[id]?.phase == .working)
        }

        let request = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "write"]
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3, extra: request),
                     replay: outcome.replay)
        try #require(store.sessions[parent]?.attentionFrom == worker)

        let firstHost = secondPromotion ? intermediate : root
        store.ingest(agentEnvelope("SubagentStart", session: firstHost, agent: "codex", ts: 2,
                                   extra: ["agent_id": parent, "turn_id": "turn"]))
        #expect(store.sessions[parent] == nil)
        try #require(store.sessions[firstHost]?.attentionFrom == worker)
        if secondPromotion {
            store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                       extra: ["agent_id": intermediate, "turn_id": "turn"]))
            #expect(store.sessions[intermediate] == nil)
            try #require(store.sessions[root]?.attentionFrom == worker)
        }
        if outcome.resolved {
            store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 4, extra: request))
            #expect(store.sessions[root]?.phase != .attention)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (outcome.replay || outcome.resolved ? [] : ["Ping"]))
    }

    enum SuccessiveWaitRoute: Equatable, CaseIterable {
        case hostedChild, rebuiltLocal, detachedBeforeDrain, detachedAfterDrain
        case detachedLocalBeforeDrain, detachedLocalAfterDrain
        case localBeforeDetaching(drainBeforeRoot: Bool, childEndsBeforeDetaching: Bool)
        case localRequestDetaches(drainBeforeRoot: Bool, announcedIntermediate: Bool)

        static let allCases: [Self] = [
            .hostedChild, .rebuiltLocal, .detachedBeforeDrain, .detachedAfterDrain,
            .detachedLocalBeforeDrain, .detachedLocalAfterDrain,
        ] + [false, true].flatMap { early in
            [false, true].flatMap {
                [Self.localBeforeDetaching(drainBeforeRoot: early, childEndsBeforeDetaching: $0),
                 Self.localRequestDetaches(drainBeforeRoot: early, announcedIntermediate: $0)]
            }
        }

        var drainsBeforeRoot: Bool {
            switch self {
            case .localBeforeDetaching(let early, _), .localRequestDetaches(let early, _): return early
            default: break
            }
            return self == .detachedBeforeDrain || self == .detachedLocalBeforeDrain
        }
        var detaches: Bool {
            if case .localBeforeDetaching = self { return true }
            return requestDetaches || drainsBeforeRoot || self == .detachedAfterDrain || self == .detachedLocalAfterDrain
        }
        var addsLocalWait: Bool {
            opensLocalBeforePromotion || requestDetaches || self == .detachedLocalBeforeDrain || self == .detachedLocalAfterDrain
        }
        var opensLocalBeforePromotion: Bool {
            if case .localBeforeDetaching = self { return true }
            return self == .rebuiltLocal
        }
        var requestDetaches: Bool {
            if case .localRequestDetaches = self { return true }
            return false
        }
        var announcedIntermediate: Bool {
            if case .localRequestDetaches(_, let announced) = self { return announced }
            return false
        }
        var childEndsBeforeDetaching: Bool {
            if case .localBeforeDetaching(_, let ends) = self { return ends }
            return false
        }
    }

    @Test(arguments: SuccessiveWaitRoute.allCases.flatMap { route in [false, true].map { ($0, route) } },
          [NestedWaitReplacement.overlapping, .replayed, .afterGap])
    func aPromotedNestedWaitCanContinueUnderItsSecondHost(
        routing: (rootAlreadyWaiting: Bool, route: SuccessiveWaitRoute), replacement: NestedWaitReplacement
    ) async throws {
        let (rootAlreadyWaiting, route) = routing
        _ = TestEnv.support
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let worker = "30303030-3030-3030-3030-303030303030"
        let intermediate = "40404040-4040-4040-4040-404040404040"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        func showRoot() {
            if rootAlreadyWaiting {
                store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 1,
                                           extra: ["tool_name": "Read", "tool_use_id": "root"]), replay: true)
            } else {
                store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
            }
        }
        if !route.detaches { showRoot() }
        for id in [parent, intermediate] {
            let rollout = store.codexHome.appendingPathComponent("sessions/rollout-\(id).jsonl")
            let deadline = deadlines.count
            store.ingest(agentEnvelope("PreToolUse", session: id, agent: "codex", ts: 2,
                                       extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": rollout.path]))
            try #require(deadlines.count == deadline + 1)
            deadlines.remove(at: deadline)()
        }
        let intermediateRequest = ["tool_name": "Read", "tool_use_id": "intermediate", "turn_id": "turn"]
        store.ingest(agentEnvelope("PermissionRequest", session: intermediate, agent: "codex", ts: 2.5,
                                   extra: intermediateRequest), replay: !route.announcedIntermediate)
        try #require(store.sessions[intermediate]?.phase == .attention)
        if route.announcedIntermediate {
            await rig.drainSoundQueue()
            #expect(rig.played == ["Ping"])
            rig.later()
        }
        let first = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "first"]
        var second = ["turn_id": "turn", "tool_name": "List", "tool_use_id": "second"]
        if !route.addsLocalWait { second["agent_id"] = worker }
        if route.requestDetaches { second["agent_id"] = intermediate }
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3, extra: first))
        try #require(store.sessions[parent]?.attentionFrom == worker)
        store.ingest(agentEnvelope("SubagentStart", session: intermediate, agent: "codex", ts: 2,
                                   extra: ["agent_id": parent, "turn_id": "turn"]))
        #expect(store.sessions[parent] == nil)
        try #require(store.sessions[intermediate]?.waitingSubagentIDs.contains(worker) == true)
        func promoteToRoot() {
            store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                       extra: ["agent_id": intermediate, "turn_id": "turn"]))
        }
        if !route.opensLocalBeforePromotion && !route.requestDetaches { promoteToRoot() }
        if route.detaches && !route.opensLocalBeforePromotion && !route.requestDetaches {
            try #require(store.sessions[root] == nil)
            try #require(store.sessions[intermediate]?.attention?.title == "Allow Read?")
        } else if route == .hostedChild {
            try #require(store.sessions[root]?.waitingSubagentIDs == [intermediate, worker])
        }
        let recipient = route == .hostedChild ? root : intermediate
        if replacement == .afterGap {
            store.ingest(agentEnvelope("PostToolUse", session: recipient, agent: "codex", ts: 4, extra: first))
            #expect(store.sessions[recipient]?.waitingSubagentIDs.contains(worker) == false)
        }
        store.ingest(agentEnvelope("PermissionRequest", session: route.requestDetaches ? root : recipient,
                                   agent: "codex", ts: 5, extra: second),
                     replay: replacement == .replayed)
        if route.addsLocalWait {
            try #require(store.sessions[intermediate]?.attention?.title == "Allow List?")
        }
        if route.requestDetaches {
            try #require(store.sessions[root] == nil)
            if route.announcedIntermediate {
                store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 5.5, extra: second))
                try #require(store.sessions[intermediate]?.attention?.title == "Allow Read?")
            }
        }
        if replacement != .afterGap && route.childEndsBeforeDetaching {
            store.ingest(agentEnvelope("PostToolUse", session: intermediate, agent: "codex", ts: 6, extra: first))
            #expect(store.sessions[intermediate]?.waitingSubagentIDs.contains(worker) == false)
        }
        if route.opensLocalBeforePromotion {
            promoteToRoot()
            if route.detaches {
                try #require(store.sessions[root] == nil)
                try #require(store.sessions[intermediate]?.attention?.title == "Allow List?")
            }
        }
        if replacement != .afterGap && !route.childEndsBeforeDetaching {
            store.ingest(agentEnvelope("PostToolUse", session: route.detaches ? intermediate : root,
                                       agent: "codex", ts: 6, extra: first))
        }
        let expected = replacement == .overlapping || route.announcedIntermediate ? ["Ping"] : []
        if route.drainsBeforeRoot {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
        }
        if route.detaches { showRoot() }
        #expect(store.sessions[intermediate] == nil)
        #expect(store.sessions[root]?.waitingSubagentIDs == (route.addsLocalWait ? [intermediate] : [intermediate, worker]))
        if route.addsLocalWait, !rootAlreadyWaiting {
            #expect(store.sessions[root]?.attention?.title == (route.announcedIntermediate ? "Allow Read?" : "Allow List?"))
        }

        await rig.drainSoundQueue()

        #expect(rig.played == expected)
    }

    @Test func aPromotedWorkerCannotCarryASoundAcrossAWaitGap() async {
        let rig = Rig()
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let request = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 2, extra: request))
        rig.store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        rig.store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 3, extra: request))
        #expect(rig.store.sessions[root]?.phase != .attention)
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "other", ts: 4, extra: ["prompt": "go"]))
        rig.store.ingest(agentEnvelope("Stop", session: "other", ts: 5, extra: snapshot([])))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 6, extra: request))
        #expect(rig.store.sessions[root]?.attentionFrom == worker)

        await rig.drainSoundQueue()

        #expect(rig.played == ["Tink", "Ping"])
    }

    enum PermissionRecovery {
        case pending, resolved, expired, replayed
    }

    @Test(arguments: [false, true], [PermissionRecovery.pending, .resolved, .expired, .replayed])
    func aTypedPermissionKeepsTheLiveNoticeSoundThroughReorderedRecovery(drainBeforeResume: Bool,
                                                                         outcome: PermissionRecovery) async {
        let rig = Rig()
        let store = rig.store
        var now = Date(timeIntervalSince1970: 6)
        store.clock = { now }
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 1, extra: ["prompt": "go"]))
        store.ingest(agentEnvelope("Notification", session: "s", ts: 4,
                                   extra: ["notification_type": "permission_prompt", "message": "Waiting for permission"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 5, extra: askBash),
                     replay: outcome == .replayed)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        #expect(store.sessions["s"] == nil)
        if outcome == .resolved {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 6, extra: askBash))
        }
        if outcome == .expired { now += 60 }

        let expected = outcome == .pending ? ["Glass"] : []
        if drainBeforeResume {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
        }
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3))
        #expect(store.sessions["s"]?.attention?.title == (outcome == .pending ? "Allow Bash?" : nil))
        await rig.drainSoundQueue()
        #expect(rig.played == expected)
    }

    enum PromotedWorkerWait {
        case pending, resolved, overlapping, replayed, afterGap, afterCutoff
    }

    @Test(arguments: [false, true], [PromotedWorkerWait.pending, .resolved, .overlapping, .replayed, .afterGap, .afterCutoff])
    func anAlreadyAnnouncedHostWaitCannotTakeOverAResolvedWorkersSound(sibling: Bool,
                                                                      workerWait: PromotedWorkerWait) async {
        let rig = Rig()
        let store = rig.store
        let worker = "20202020-2020-2020-2020-202020202020"
        let root = "root"
        let hostRequest = ["tool_name": "Write", "tool_use_id": "write"]
        let workerRequest = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        let nextWorker = sibling ? "30303030-3030-3030-3030-303030303030" : worker
        store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        if sibling {
            store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                       extra: ["agent_id": nextWorker, "turn_id": "turn"]))
            #expect(store.sessions[root]?.subagents.contains(where: { $0.id == nextWorker }) == true)
        }
        store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex",
                                   ts: workerWait == .afterCutoff ? 5 : 2, extra: hostRequest))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        rig.later()

        store.ingest(agentEnvelope("PermissionRequest", session: worker, agent: "codex", ts: 3, extra: workerRequest))
        store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                   extra: ["agent_id": worker, "turn_id": "turn"]))
        #expect(store.sessions[worker] == nil)
        let nextRequest = ["agent_id": nextWorker, "turn_id": "turn", "tool_name": "List", "tool_use_id": "list"]
        if workerWait == .overlapping || workerWait == .replayed {
            store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 4, extra: nextRequest),
                         replay: workerWait == .replayed)
        }
        if workerWait == .afterCutoff {
            store.ingest(agentEnvelope("UserPromptSubmit", session: root, agent: "codex", ts: 4,
                                       extra: ["prompt": "go again"]))
        } else if workerWait != .pending {
            store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 5, extra: workerRequest))
        }
        if workerWait == .afterGap || workerWait == .afterCutoff {
            #expect(store.sessions[root]?.waitingSubagentIDs.isEmpty == true)
            store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 6, extra: nextRequest))
        }
        let remaining: Set<String> = switch workerWait {
        case .pending: [worker]
        case .resolved: []
        default: [nextWorker]
        }
        #expect(store.sessions[root]?.waitingSubagentIDs == remaining)
        #expect(store.sessions[root]?.attention?.title == "Allow Write?")

        await rig.drainSoundQueue()

        #expect(rig.played == (workerWait == .pending || workerWait == .overlapping ? ["Ping", "Ping"] : ["Ping"]))
    }

    enum HostRowWait {
        case root, overtakenRoot, legacyWorker
    }

    @Test(arguments: [HostRowWait.root, .overtakenRoot, .legacyWorker],
          [PromotedWorkerWait.overlapping, .replayed, .afterGap])
    func aPromotedWorkersSoundCanCarryToAnOverlappingLocalWait(route: HostRowWait,
                                                              workerWait: PromotedWorkerWait) async throws {
        let rig = Rig()
        let store = rig.store
        let root = "root"
        let worker = "20202020-2020-2020-2020-202020202020"
        let hostRequest = ["tool_name": "Write", "tool_use_id": "write"]
        let workerRequest = ["agent_id": worker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        store.codexHome = soundTempDir("legacy")
        let legacyPath = store.codexHome.appendingPathComponent(
            "sessions/rollout-30303030-3030-3030-3030-303030303030.jsonl"
        ).path
        store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex",
                                   ts: route == .overtakenRoot ? 7 : 2, extra: hostRequest))
        let announced = try #require(store.sessions[root]?.briefRequests.first?.id)
        let announcedAt = try #require(store.sessions[root]?.updatedAt)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        rig.later()

        store.ingest(agentEnvelope("PermissionRequest", session: worker, agent: "codex", ts: 3, extra: workerRequest))
        store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                   extra: ["agent_id": worker, "turn_id": "turn"]))
        #expect(store.sessions[worker] == nil)
        #expect(store.sessions[root]?.waitingSubagentIDs == [worker])

        var localRequest = ["tool_name": "List", "tool_use_id": "list"]
        if route == .legacyWorker { localRequest["transcript_path"] = legacyPath }
        let next = agentEnvelope("PermissionRequest", session: root, agent: "codex",
                                 ts: workerWait == .afterGap ? 6 : 4, extra: localRequest)
        if workerWait != .afterGap { store.ingest(next, replay: workerWait == .replayed) }
        store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 5, extra: workerRequest))
        if workerWait == .afterGap { store.ingest(next) }

        #expect(store.sessions[root]?.briefRequests.count == 2)
        #expect(store.sessions[root]?.briefRequests.contains(where: { $0.id == announced }) == true)
        #expect(store.sessions[root]?.waitingSubagentIDs == (route == .legacyWorker ? [legacyPath] : []))
        if route == .overtakenRoot {
            #expect(store.sessions[root]?.updatedAt == announcedAt)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (workerWait == .overlapping ? ["Ping", "Ping"] : ["Ping"]))
    }

    @Test(arguments: [(false, false), (true, false), (false, true), (true, true)],
          [(false, false), (true, false), (false, true)])
    func aNestedLiveWaitCanSoundWhenItsVerifiedHostAppears(
        reclassification: (explicitStart: Bool, afterDrain: Bool), outcome: (replay: Bool, resolved: Bool)
    ) async throws {
        _ = TestEnv.support
        var work: [() -> Void] = [], deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { work.append($0) }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let worker = "30303030-3030-3030-3030-303030303030"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        let directory = store.codexHome.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rollout = directory.appendingPathComponent("rollout-\(parent).jsonl")
        let spawn: [String: Any] = ["parent_thread_id": root, "depth": 1]
        let payload: [String: Any] = ["id": parent, "source": ["subagent": ["thread_spawn": spawn]]]
        var metadata = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": payload])
        metadata.append(UInt8(ascii: "\n"))
        try metadata.write(to: rollout)
        store.ingest(agentEnvelope("PreToolUse", session: parent, agent: "codex", ts: 2,
                                   extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": rollout.path]))
        try #require(deadlines.count == 1)
        deadlines.removeFirst()()
        let request = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "write"]
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3, extra: request),
                     replay: outcome.replay)
        try #require(store.sessions[parent]?.attentionFrom == worker)
        if reclassification.explicitStart {
            store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                       extra: ["agent_id": parent, "turn_id": "turn"]))
        } else {
            try #require(!work.isEmpty)
            work.removeFirst()()
        }
        try #require(store.sessions[parent] == nil && store.sessions[root] == nil)
        if outcome.resolved {
            store.ingest(agentEnvelope("PostToolUse", session: parent, agent: "codex", ts: 4, extra: request))
        }
        let expected = outcome.replay || outcome.resolved ? [] : ["Ping"]
        if reclassification.afterDrain {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
        }

        store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        #expect(store.sessions[root]?.attentionFrom == (outcome.resolved ? nil : worker))
        await rig.drainSoundQueue()

        #expect(rig.played == expected)
    }

    enum NestedWaitDrain {
        case beforeRoot, afterRoot, afterResolvingParent
    }

    @Test(arguments: [NestedWaitDrain.beforeRoot, .afterRoot, .afterResolvingParent], [false, true])
    func aDetachedParentsVisibleRequestDoesNotHideANestedWait(drain: NestedWaitDrain,
                                                               resolveChild: Bool) async throws {
        _ = TestEnv.support
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let child = "30303030-3030-3030-3030-303030303030"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        let rollout = store.codexHome.appendingPathComponent("sessions/rollout-\(parent).jsonl")
        store.ingest(agentEnvelope("PreToolUse", session: parent, agent: "codex", ts: 2,
                                   extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": rollout.path]))
        try #require(deadlines.count == 1)
        deadlines.removeFirst()()
        let childRequest = ["agent_id": child, "turn_id": "turn", "tool_name": "List", "tool_use_id": "list"]
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3, extra: childRequest))
        try #require(store.sessions[parent]?.attentionFrom == child)
        let childID = try #require(store.sessions[parent]?.briefRequests.first?.id)
        let parentRequest = ["turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 4,
                                   extra: parentRequest), replay: drain != .afterResolvingParent)
        store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                   extra: ["agent_id": parent, "turn_id": "turn"]))
        try #require(store.sessions[root] == nil)
        try #require(store.sessions[parent]?.attention?.title == "Allow Read?")
        #expect(store.sessions[parent]?.waitingSubagentIDs.isEmpty == true)
        if resolveChild {
            store.ingest(agentEnvelope("PostToolUse", session: parent, agent: "codex", ts: 5, extra: childRequest))
        }
        let expected = resolveChild ? [] : ["Ping"]
        if drain == .beforeRoot {
            await rig.drainSoundQueue()
            #expect(rig.played == expected)
        }

        let hostRequest = ["tool_name": "Write", "tool_use_id": "write"]
        store.ingest(agentEnvelope("PermissionRequest", session: root, agent: "codex", ts: 1, extra: hostRequest),
                     replay: true)
        try #require(store.sessions[parent] == nil)
        #expect(store.sessions[root]?.attention?.title == "Allow Write?")
        try #require(store.sessions[root]?.waitingSubagentIDs.contains(parent) == true)
        if drain == .afterResolvingParent {
            var hostedParentRequest = parentRequest
            hostedParentRequest["agent_id"] = parent
            store.ingest(agentEnvelope("PostToolUse", session: root, agent: "codex", ts: 6, extra: hostedParentRequest))
            #expect(store.sessions[root]?.waitingSubagentIDs.contains(parent) == false)
        }
        #expect(store.sessions[root]?.briefRequests.contains(where: { $0.id == childID }) == !resolveChild)

        await rig.drainSoundQueue()

        #expect(rig.played == expected)
    }

    enum NestedWaitReplacement {
        case overlapping, replayed, afterGap
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)],
          [(false, NestedWaitReplacement.overlapping), (false, .replayed), (false, .afterGap),
           (true, .overlapping), (true, .replayed), (true, .afterGap)])
    func aNestedLiveWaitCanPassItsSoundToAnOverlappingRequest(
        routing: (rootStartsFirst: Bool, sendWorkerID: Bool),
        replacement: (sibling: Bool, wait: NestedWaitReplacement)
    ) async throws {
        _ = TestEnv.support
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let worker = "30303030-3030-3030-3030-303030303030"
        let root = "root"
        store.codexHome = soundTempDir("worker")
        let rollout = store.codexHome.appendingPathComponent("sessions/rollout-\(parent).jsonl")
        store.ingest(agentEnvelope("PreToolUse", session: parent, agent: "codex", ts: 2,
                                   extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": rollout.path]))
        try #require(deadlines.count == 1)
        deadlines.removeFirst()()
        let first = ["agent_id": worker, "turn_id": "turn", "tool_name": "Write", "tool_use_id": "write"]
        let nextWorker = replacement.sibling ? "40404040-4040-4040-4040-404040404040" : worker
        let second = ["agent_id": nextWorker, "turn_id": "turn", "tool_name": "Read", "tool_use_id": "read"]
        if replacement.sibling {
            store.ingest(agentEnvelope("SubagentStart", session: parent, agent: "codex", ts: 2,
                                       extra: ["agent_id": nextWorker, "turn_id": "turn"]))
            try #require(store.sessions[parent]?.subagents.contains(where: { $0.id == nextWorker }) == true)
        }
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3, extra: first))
        try #require(store.sessions[parent]?.attentionFrom == worker)
        store.ingest(agentEnvelope("SubagentStart", session: root, agent: "codex", ts: 2,
                                   extra: ["agent_id": parent, "turn_id": "turn"]))
        try #require(store.sessions[parent] == nil && store.sessions[root] == nil)
        if routing.rootStartsFirst {
            store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
            try #require(store.sessions[root]?.attention?.title == "Allow Write?")
        }

        if replacement.wait == .afterGap {
            store.ingest(agentEnvelope("PostToolUse", session: parent, agent: "codex", ts: 4, extra: first))
            #expect(store.sessions[root]?.phase != .attention)
            store.ingest(agentEnvelope("UserPromptSubmit", session: "other", ts: 4, extra: ["prompt": "go"]))
            store.ingest(agentEnvelope("Stop", session: "other", ts: 5, extra: snapshot([])))
        }
        let session = routing.sendWorkerID ? nextWorker : parent
        store.ingest(agentEnvelope("PermissionRequest", session: session, agent: "codex", ts: 6, extra: second),
                     replay: replacement.wait == .replayed)
        if replacement.wait != .afterGap {
            store.ingest(agentEnvelope("PostToolUse", session: parent, agent: "codex", ts: 7, extra: first))
        }
        if !routing.rootStartsFirst {
            store.ingest(agentEnvelope("SessionStart", session: root, agent: "codex", ts: 1))
        }
        #expect(store.sessions[root]?.attentionFrom == nextWorker)
        #expect(store.sessions[root]?.attention?.title == "Allow Read?")

        await rig.drainSoundQueue()

        switch replacement.wait {
        case .overlapping: #expect(rig.played == ["Ping"])
        case .replayed: #expect(rig.played.isEmpty)
        case .afterGap: #expect(rig.played == (routing.rootStartsFirst ? ["Tink", "Ping"] : ["Tink"]))
        }
    }

    @Test func queuedAttentionKeepsPriorityOverAnError() async {
        var rig = Rig()
        rig.send("PermissionRequest", askBash)
        rig.send("UserPromptSubmit", session: "other", agent: "codex", ["prompt": "go"])
        rig.send("StopFailure", session: "other", agent: "codex", ["error": "rate limited"])

        await rig.drainSoundQueue()

        #expect(rig.store.sessions["other"]?.phase == .error)
        #expect(rig.played == ["Glass"])
    }

    @Test func aCompletionFollowedByAnotherPromptStillSounds() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "first"])
        rig.send("Stop", snapshot([]))
        rig.send("UserPromptSubmit", ["prompt": "second"])
        #expect(rig.store.sessions["s"]?.phase == .working)

        await rig.drainSoundQueue()

        #expect(rig.played == ["Tink"])
    }

    @Test func replayedAttentionIsSilent() async {
        let rig = Rig()
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", extra: askBash), replay: true)
        #expect(rig.store.sessions["s"]?.phase == .attention)

        await rig.drainSoundQueue()

        #expect(rig.output.events.isEmpty)
    }

    @Test func skippingAResolvedAlertLeavesCooldownAvailableForTheNext() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PermissionRequest", askBash)
        rig.send("PostToolUse", askBash)
        await rig.drainSoundQueue()
        #expect(rig.output.events.isEmpty)

        rig.send("PermissionRequest", askBash)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
    }

    @Test func aFailedTurnPlaysTheErrorSound() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("StopFailure", ["error": "rate limited"])
        await rig.drainSoundQueue()
        #expect(rig.played == ["Basso"])
    }

    @Test func aQuestionPlaysNeedsYou() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", askQuestion)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
    }

    // MARK: Background shells

    @Test func aMainThreadDevServerPlaysFinishedAtStop() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Bash", "tool_use_id": "t1",
                                "tool_input": ["command": "npm run dev", "run_in_background": true]])
        rig.send("Stop", ["last_assistant_message": "Running on :5173.",
                          "background_tasks": [["id": "b1", "type": "shell", "status": "running", "command": "npm run dev"]]])
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aSubagentsBackgroundTestRunIsSilentUntilItEnds() async {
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
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        let gone: (Int32) -> [ProcessTree.Descendant] = { _ in [] }
        rig.store.prune(now: t0.addingTimeInterval(10), alive: { _ in true }, descendants: gone)
        rig.store.prune(now: t0.addingTimeInterval(14), alive: { _ in true }, descendants: gone)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty, "the agent may resume on the news")
        rig.store.prune(now: t0.addingTimeInterval(14 + AgentSession.resumeGrace + 1), alive: { _ in true }, descendants: gone)
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    // MARK: Background subagents

    @Test func stopWhileASubagentRunsIsSilentAndItsEndPlaysFinishedOnce() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("PreToolUse", inside("a1"))
        rig.send("Stop", snapshot(["a1"]))
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty, "the island still shows working")
        rig.later()
        rig.send("PostToolUse", inside("a1"))
        rig.send("SubagentStop", sub("a1"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
        rig.send("Stop", snapshot([]))  // the main thread's wake-up turn ends: still one sound
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func theLastOfSeveralSubagentsPlaysFinishedOnce() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        for id in ["a1", "a2", "a3"] { rig.send("SubagentStart", sub(id)) }
        rig.send("Stop", snapshot(["a1", "a2", "a3"]))
        rig.later()
        rig.send("SubagentStop", sub("a2"))
        rig.send("SubagentStop", sub("a1"))
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a3"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aWakeUpTurnThatStartsWithAPromptAfterTheSubagentsEndedStillSounds() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        rig.send("SubagentStop", sub("a1"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
        rig.later()
        rig.send("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/x"]])
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink", "Tink"], "the answer that follows the report is its own moment")
    }

    @Test func aForegroundSubagentTurnPlaysOnce() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", ["tool_name": "Agent", "tool_use_id": "t1",
                                "tool_input": ["subagent_type": "Explore", "description": "look"]])
        rig.send("SubagentStart", sub("a1"))
        rig.send("PreToolUse", inside("a1"))
        rig.send("SubagentStop", sub("a1"))
        rig.send("PostToolUse", ["tool_name": "Agent", "tool_use_id": "t1"])
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aSubagentThatNeedsYouPlaysNeedsYouThenFinishedWhenItEnds() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1"]))
        rig.later()
        let request = askBash.merging(sub("a1")) { _, agentValue in agentValue }
        rig.send("PermissionRequest", request)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
        rig.later()
        rig.send("PostToolUse", request)
        rig.send("SubagentStop", sub("a1"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass", "Tink"])
    }

    @Test func sessionsOfDifferentAgentsEachSound() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", session: "c", agent: "claude", ["prompt": "go"])
        rig.send("UserPromptSubmit", session: "x", agent: "codex", ["prompt": "go"])
        rig.send("Stop", session: "c", agent: "claude", snapshot([]))
        rig.send("Stop", session: "x", agent: "codex", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink", "Pop"])
    }

    // MARK: Codex

    @Test func codexTurnsSoundThroughTheCodexBucket() async {
        var rig = Rig()
        let tool: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "ls"], "model": "gpt-x"]
        rig.send("UserPromptSubmit", agent: "codex", ["prompt": "go"])
        rig.send("PreToolUse", agent: "codex", tool)
        rig.send("PermissionRequest", agent: "codex", tool)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", tool)
        rig.send("Stop", agent: "codex", ["last_assistant_message": "done"])
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Pop"])
    }

    // MARK: Codex worker reviews

    /// `nil` asks from the main thread, a name from a second worker.
    @Test(arguments: [nil, "w2"] as [String?])
    func aPendingReviewThatBecomesAPromptPlaysNeedsYouOnce(asker: String?) async {
        var rig = Rig()
        rig.openWorkerReview()
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        rig.later()
        let question = asker.map(workerQuestion) ?? askQuestion
        rig.send("PermissionRequest", agent: "codex", question)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Ping"])
        #expect(rig.controller.soundStore.lastSilentSound == nil, "nothing asked for a second sound and was refused")
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Ping"], "a repeated prompt is not a new escalation")
    }

    @Test func aQuestionOwnsItsChimeWhenTheEarlierWorkerReviewClears() async throws {
        var rig = Rig()
        rig.openWorkerReview()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        try #require(rig.store.sessions["s"]?.attentionForDisplay.from == "w2")

        await rig.drainSoundQueue()

        #expect(rig.played == ["Ping"])
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    /// A failure stamped before the permission leaves the request open, so the session's phase stays put.
    @Test(arguments: [false, true])
    func aPendingReviewThatBecomesAFailurePlaysTheErrorSoundOnce(stampedEarlier: Bool) async {
        var rig = Rig()
        rig.openWorkerReview()
        await rig.drainSoundQueue()
        rig.later()
        rig.store.ingest(agentEnvelope("StopFailure", session: "s", agent: "codex", ts: stampedEarlier ? 1.5 : 3,
                                       extra: ["error": "rate limited"]))
        #expect(rig.store.sessions["s"]?.phase == (stampedEarlier ? .attention : .error))
        #expect(rig.store.sessions["s"]?.phaseForDisplay == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Sosumi"])
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    /// The failure is announced while the request is open, or before the request opens.
    @Test(arguments: [true, false], [true, false])
    func aClearedWorkerRequestDoesNotAnnounceItsFailureAgain(failedFirst: Bool, peekStillUp: Bool) async throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        if failedFirst {
            rig.openFailureWithAWorkerPermission()
        } else {
            rig.openWorkerReview()
            await rig.drainSoundQueue()
            rig.later()
            rig.store.ingest(agentEnvelope("StopFailure", session: "s", agent: "codex", ts: 1.5,
                                           extra: ["error": "rate limited"]))
        }
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        try #require(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        if !peekStillUp { rig.controller.set(.collapsed, opener: .click) }
        await rig.drainSoundQueue()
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
        await rig.drainSoundQueue()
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
    func aPeekOnAnAnnouncedFailureGivesWayToAMoreUrgentAlert(agent: String) async throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.controller.uptime = { 100 }  // the next alert joins the peek rather than replacing it
        await rig.askOverAFailure(agent)
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        await rig.drainSoundQueue()
        let before = rig.played
        let (since, scheduled) = (ui.peekSince, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: agent, subagentAsks(agent))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == .peek && ui.peekID == "b")
        #expect(ui.peekSince == since)
        #expect(closes.count == scheduled + 1)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == nil, "nothing asked for a second sound and was refused")
    }

    @Test(arguments: LesserAlert.allCases)
    fileprivate func aPeekOnAnAnnouncedFailureStaysOverALesserAlert(alert: LesserAlert) async throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.controller.uptime = { 100 }
        await rig.askOverAFailure("claude")
        await rig.drainSoundQueue()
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
        await rig.drainSoundQueue()
        let before = rig.played
        let (since, generation, scheduled) = (ui.peekSince, ui.peekGeneration, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: "claude", subagentAsks("claude"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(ui.mode == .peek && ui.peekID == "s")
        #expect(ui.peekSince == since && ui.peekGeneration == generation)
        #expect(closes.count == scheduled)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test func aPeekOnAnAnnouncedFailureStaysOverAnAlertThatWasAlreadyWaiting() async throws {
        var rig = Rig()
        var closes: [DispatchWorkItem] = []
        rig.controller.scheduleClose = { _, work in closes.append(work) }
        rig.send("PreToolUse", session: "b", askQuestion)
        await rig.drainSoundQueue()
        rig.later()
        await rig.askOverAFailure("claude")  // closes the peek first, so this one starts after `b` asked
        await rig.drainSoundQueue()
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
        await rig.drainSoundQueue()
        #expect(rig.played == before)
    }

    /// The more urgent alert waits while the island is open, or while an approval card blocks peeks.
    @Test(arguments: [true, false])
    func aClearedRequestOverAFailureLeavesAnOpenIslandOrABlockedPeekAlone(openIsland: Bool) async throws {
        var rig = Rig()
        rig.controller.uptime = { 100 }
        await rig.askOverAFailure("claude")
        await rig.drainSoundQueue()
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
    func aFailureAfterTheAnnouncedOneStillSounds(work: String) async throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        rig.send("StopFailure", agent: "codex", failedTurn.1)  // a repeat, which is silent
        await rig.drainSoundQueue()
        rig.later()
        let before = rig.played
        rig.send(work, agent: "codex", ["prompt": "again", "turn_id": "next", "tool_name": "Read"])
        try #require(rig.store.sessions["s"]?.phase == .working)
        rig.send("StopFailure", agent: "codex", ["turn_id": "next", "error": "rate limited"])
        await rig.drainSoundQueue()
        #expect(rig.played == before + ["Sosumi"])
    }

    /// A second failure is news only to a row that does not read Failed as it arrives: it does over a worker's
    /// permission and does not under a question.
    @Test(arguments: [false, true], [false, true])
    func aSecondFailureSoundsOnlyIfTheRowDidNotReadFailed(question: Bool, resumed: Bool) async throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        await rig.drainSoundQueue()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if question {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        }
        await rig.drainSoundQueue()
        try #require(rig.store.sessions["s"]?.phaseForDisplay == (question ? .attention : .error))
        rig.later()
        let before = rig.played
        let news = question ? ["Sosumi"] : []

        rig.send("StopFailure", agent: "codex", resumed ? resumedFailure : failedTurn.1)

        await rig.drainSoundQueue()
        // The main thread's own failure ends the question, so the new failure shows at once.
        #expect(rig.played == before + (resumed ? [] : news))
        rig.later()
        if question { rig.send("PostToolUse", agent: "codex", workerQuestion("w2")) }
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        await rig.drainSoundQueue()
        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == before + news)
    }

    /// The row of a failed turn keeps its heading over a worker's permission, so it keeps the failure sound.
    @Test(arguments: [false, true])
    func aNewWorkerPermissionSoundsAsItsRowReads(overAFailure: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        if overAFailure {
            rig.send("PreToolUse", agent: "codex", workerAsks("w1"))
            rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        }
        await rig.drainSoundQueue()
        let before = rig.played
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))

        try #require(rig.store.sessions["s"]?.phaseForDisplay == (overAFailure ? .error : .attention))
        await rig.drainSoundQueue()
        #expect(rig.played == before + [overAFailure ? "Sosumi" : "Ping"])
    }

    /// A question is something to answer, so its row reads as needing the person and not as the failure.
    @Test func aWorkersQuestionOverAFailurePlaysNeedsYou() async throws {
        var rig = Rig()
        await rig.askOverAFailure("codex")
        await rig.drainSoundQueue()
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        #expect(rig.played == ["Sosumi", "Ping"])
    }

    /// A worker permission over a known failure has its own alert. Clearing the permission is silent.
    @Test func aFailureSoundedWithAWorkerPermissionIsNotSoundedAgainWhenItClears() async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("PreToolUse", agent: "codex", workerAsks("w1"))
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        await rig.drainSoundQueue()
        rig.later()
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "overloaded"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi", "Sosumi"])
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Sosumi", "Sosumi"])
    }

    @Test(arguments: [false, true], [false, true])
    func aQueuedFailureRepeatNeedsTheWorkerPermission(unheardFailure: Bool, answered: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("PreToolUse", agent: "codex", workerAsks("w1"))
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        rig.later()
        if unheardFailure {
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
            await rig.drainSoundQueue()
            rig.later()
            rig.send("StopFailure", agent: "codex", resumedFailure)
            try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)
            try #require(rig.store.sessions["s"]?.hasKnownFailure == false)
        }
        let before = rig.played

        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))
        if unheardFailure { rig.send("PostToolUse", agent: "codex", workerQuestion("w2")) }
        if answered { rig.send("PostToolUse", agent: "codex", workerAsks("w1")) }
        await rig.drainSoundQueue()

        #expect(rig.played == before + (unheardFailure || !answered ? ["Sosumi"] : []))
    }

    @Test(arguments: [false, true], [false, true])
    func aSurvivingWorkerPermissionCarriesTheQueuedRepeatOfAKnownFailure(bothAnswered: Bool,
                                                                       repeatedFailure: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("StopFailure", agent: "codex", ["turn_id": "turn", "error": "rate limited"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        if repeatedFailure {
            let first = try #require(rig.store.sessions["s"])
            rig.send("StopFailure", agent: "codex", resumedFailure)
            let repeatRow = try #require(rig.store.sessions["s"])
            #expect(repeatRow.failedAt != first.failedAt)
            #expect(repeatRow.peekAlertSince == first.peekAlertSince)
        }
        if bothAnswered {
            rig.send("PostToolUse", agent: "codex", workerAsks("w2"))
        }

        let waiting: Set<String> = bothAnswered ? [] : ["w2"]
        try #require(rig.store.sessions["s"]?.permissionOnlyCodexWorkerIDs == waiting)
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == (bothAnswered ? ["Sosumi"] : ["Sosumi", "Sosumi"]))
    }

    @Test(arguments: [false, true])
    func aWorkerQuestionCanCoverAQueuedFailureRepeatWithoutEndingIt(permissionAnswered: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("StopFailure", agent: "codex", failedTurn.1)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        rig.later()
        let permission = workerAsks("w1")
        let question = workerQuestion("w1")

        rig.send("PermissionRequest", agent: "codex", permission)
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        rig.send("PermissionRequest", agent: "codex", question)
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        rig.send("PostToolUse", agent: "codex", question)
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        if permissionAnswered { rig.send("PostToolUse", agent: "codex", permission) }

        await rig.drainSoundQueue()

        #expect(rig.played == (permissionAnswered ? ["Sosumi"] : ["Sosumi", "Sosumi"]))
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aQueuedFailureRepeatSoundsTheWorkerWhenTheFailureClears(outcome: (replayed: Bool, answered: Bool)) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.deliver("F")
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        rig.later()

        let worker = workerAsks("w1")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 11, extra: worker),
                         replay: outcome.replayed)
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        rig.deliver("PreToolUse", at: 12, ["turn_id": "next-turn", "tool_name": "Read", "tool_use_id": "read"])
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        if outcome.answered {
            rig.send("PostToolUse", agent: "codex", worker)
            try #require(rig.store.sessions["s"]?.attention == nil)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (outcome.replayed || outcome.answered ? ["Sosumi"] : ["Sosumi", "Ping"]))
    }

    enum MovingFailurePermission: CaseIterable { case pending, answered, alreadyHeard, humanDestination }

    @Test(arguments: MovingFailurePermission.allCases)
    func aQueuedFailureRepeatFollowsOnlyItsLiveWorkerPermission(outcome: MovingFailurePermission) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        if outcome == .humanDestination {
            rig.send("PermissionRequest", session: "b", agent: "codex", askQuestion)
            await rig.drainSoundQueue()
            try #require(rig.played == ["Ping"])
            rig.later()
        }
        rig.deliver("F")
        await rig.drainSoundQueue()
        try #require(rig.played.last == "Sosumi")
        rig.later()
        let before = rig.played

        let worker = workerAsks("w1")
        rig.send("PermissionRequest", agent: "codex", worker)
        let request = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first?.id)
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        if outcome == .alreadyHeard {
            await rig.drainSoundQueue()
            try #require(rig.played == before + ["Sosumi"])
            rig.later()
        }
        rig.send("PermissionRequest", session: "b", agent: "codex", worker)
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.contains { $0.id == request } == true)
        try #require(rig.store.sessions["b"]?.hasOnlyCodexWorkerPermissions == (outcome != .humanDestination))
        if outcome == .answered {
            rig.send("PostToolUse", session: "b", agent: "codex", worker)
            try #require(rig.store.sessions["b"]?.attention == nil)
        }

        await rig.drainSoundQueue()
        let extra: [String] = switch outcome {
        case .pending: ["Ping"]
        case .alreadyHeard: ["Sosumi"]
        case .answered, .humanDestination: []
        }
        #expect(rig.played == before + extra)
    }

    enum MovingPermissionToFailure: CaseIterable { case pending, answered, alreadyHeard, newerFailure }

    @Test(arguments: [false, true], MovingPermissionToFailure.allCases)
    func aQueuedWorkerPermissionUsesItsNewHostsKnownFailure(sourceFailed: Bool,
                                                           outcome: MovingPermissionToFailure) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send(failedTurn.0, session: "b", agent: "codex", failedTurn.1)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        try #require(rig.store.sessions["b"]?.hasKnownFailure == true)
        rig.later()
        if sourceFailed {
            rig.deliver("F")
            await rig.drainSoundQueue()
            try #require(rig.played == ["Sosumi", "Sosumi"])
            rig.later()
        }
        let before = rig.played

        let worker = workerAsks("w1")
        rig.send("PermissionRequest", agent: "codex", worker)
        let request = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first?.id)
        let sourceTone = sourceFailed ? "Sosumi" : "Ping"
        if outcome == .alreadyHeard {
            await rig.drainSoundQueue()
            try #require(rig.played == before + [sourceTone])
            rig.later()
        }

        rig.send("PermissionRequest", session: "b", agent: "codex", worker)
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.contains { $0.id == request } == true)
        try #require(rig.store.sessions["b"]?.hasRequestSinceFailure == true)
        if outcome == .answered {
            rig.send("PostToolUse", session: "b", agent: "codex", worker)
            try #require(rig.store.sessions["b"]?.waitingSubagentIDs.isEmpty == true)
        } else if outcome == .newerFailure {
            rig.send("StopFailure", session: "b", agent: "codex", resumedFailure)
            try #require(rig.store.sessions["b"]?.trackedBriefRequests.contains { $0.id == request } == true)
            try #require(rig.store.sessions["b"]?.hasRequestSinceFailure == false)
        }

        await rig.drainSoundQueue()
        let extra: [String] = switch outcome {
        case .pending: ["Sosumi"]
        case .alreadyHeard: [sourceTone]
        case .answered, .newerFailure: []
        }
        #expect(rig.played == before + extra)
    }

    @Test(arguments: [MovingPermissionToFailure.pending, .answered, .newerFailure], [false, true])
    func aQueuedPromotedPermissionUsesItsNewHostsKnownFailure(outcome: MovingPermissionToFailure,
                                                             movesAfterPromotion: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send(failedTurn.0, session: "b", agent: "codex", failedTurn.1)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        try #require(rig.store.sessions["b"]?.hasKnownFailure == true)
        rig.later()

        let permission = workerAsks("leaf")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 10, extra: permission))
        try #require(rig.store.sessions["leaf"]?.attention?.kind == .permission)
        let promotionHost = movesAfterPromotion ? "s" : "b"
        let parent: [String: Any] = ["agent_id": "mid", "tool_name": "Read"]
        rig.store.ingest(agentEnvelope("PreToolUse", session: promotionHost, agent: "codex", ts: 20, extra: parent))
        try #require(rig.store.sessions["leaf"] == nil)
        let request = try #require(rig.store.sessions[promotionHost]?.trackedBriefRequests.first?.id)
        if movesAfterPromotion {
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30,
                                           extra: permission))
        }
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.first?.id == request)
        try #require(rig.store.sessions["b"]?.failedAt == at(3))
        try #require(rig.store.sessions["b"]?.hasKnownFailure == true)
        try #require(rig.store.sessions["b"]?.hasRequestSinceFailure == true)
        if outcome == .answered {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 40, extra: permission))
            try #require(rig.store.sessions["b"]?.waitingSubagentIDs.isEmpty == true)
        } else if outcome == .newerFailure {
            rig.store.ingest(agentEnvelope("StopFailure", session: "b", agent: "codex", ts: 40, extra: resumedFailure))
            try #require(rig.store.sessions["b"]?.trackedBriefRequests.first?.id == request)
            try #require(rig.store.sessions["b"]?.failedAt == at(40))
            try #require(rig.store.sessions["b"]?.hasRequestSinceFailure == false)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (outcome == .pending ? ["Sosumi", "Sosumi"] : ["Sosumi"]))
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test func anotherWorkerPermissionIsNotAnEscalation() async {
        var rig = Rig()
        rig.openWorkerReview()
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test(arguments: [nil, "w2"] as [String?], ["pending", "answered", "replaced", "replayed"])
    func anEscalationNeedsALiveHumanPrompt(asker: String?, outcome: String) async throws {
        var rig = Rig()
        rig.openWorkerReview()
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        let question = asker.map(workerQuestion) ?? askQuestion
        rig.send("PermissionRequest", agent: "codex", question)
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == false)
        if outcome == "replaced" {
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w3"))
        } else if outcome == "replayed" {
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 3.5,
                                           extra: workerQuestion("w3")), replay: true)
        }
        if outcome != "pending" {
            rig.send("PostToolUse", agent: "codex", question)
        }

        try #require(rig.store.sessions["s"]?.phase == .attention)
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == (outcome == "answered"))
        await rig.drainSoundQueue()
        #expect(rig.played == (outcome == "pending" || outcome == "replaced" ? ["Ping", "Ping"] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func anEscalationFollowsItsWorkerToTheRoot(answered: Bool) async throws {
        var deadlines: [() -> Void] = []
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { $0() }, metadataRetry: { _ in },
                                 scheduleRolloutFallback: { deadlines.append($0) })
        let rig = Rig(store: store)
        let parent = "20202020-2020-2020-2020-202020202020"
        let storeHome = soundTempDir("worker")
        defer { try? FileManager.default.removeItem(at: storeHome) }
        store.codexHome = storeHome
        let path = storeHome.appendingPathComponent("sessions/rollout-\(parent).jsonl").path
        store.ingest(agentEnvelope("PreToolUse", session: parent, agent: "codex", ts: 2,
                                   extra: ["turn_id": "turn", "tool_name": "Read", "transcript_path": path]))
        try #require(deadlines.count == 1)
        deadlines.removeFirst()()
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 3,
                                   extra: workerAsks("30303030-3030-3030-3030-303030303030")))
        try #require(store.sessions[parent]?.hasOnlyCodexWorkerPermissions == true)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        let question = workerQuestion("40404040-4040-4040-4040-404040404040")
        store.ingest(agentEnvelope("PermissionRequest", session: parent, agent: "codex", ts: 4, extra: question))
        try #require(store.sessions[parent]?.hasOnlyCodexWorkerPermissions == false)
        store.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: 1))
        store.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: 2,
                                   extra: ["agent_id": parent, "turn_id": "turn"]))
        try #require(store.sessions[parent] == nil && store.sessions["root"]?.phase == .attention)
        if answered {
            store.ingest(agentEnvelope("PostToolUse", session: parent, agent: "codex", ts: 5, extra: question))
        }
        try #require(store.sessions["root"]?.hasOnlyCodexWorkerPermissions == answered)
        await rig.drainSoundQueue()
        #expect(rig.played == (answered ? ["Ping"] : ["Ping", "Ping"]))
    }

    @Test(arguments: [false, true], [false, true])
    func aHumanChimeFollowsARequestAcrossALateEnd(answered: Bool, drainBeforeResume: Bool) async throws {
        let rig = Rig()
        let store = rig.store
        store.clock = { at(10) }
        let waiting = askBash.merging(["tool_use_id": "waiting", "agent_id": "other"]) { _, new in new }
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 1, extra: waiting), replay: true)
        let fresh = askBash.merging(["tool_use_id": "live"]) { _, new in new }
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 5, extra: fresh))
        let live = try #require(store.sessions["s"]?.trackedBriefRequests.last)
        store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 2))
        try #require(store.sessions["s"] == nil)
        if answered {
            store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 6, extra: fresh))
        }
        if drainBeforeResume {
            await rig.drainSoundQueue()
            #expect(rig.played == (answered ? [] : ["Glass"]))
        }
        store.ingest(agentEnvelope("SessionStart", session: "s", ts: 3, extra: ["source": "resume"]))
        #expect(store.sessions["s"]?.trackedBriefRequests.contains(live) == !answered)
        await rig.drainSoundQueue()
        #expect(rig.played == (answered ? [] : ["Glass"]))
    }

    @Test(arguments: [nil, "w2"] as [String?])
    func aFailureWithAWorkerPermissionThatBecomesAPromptPlaysNeedsYouOnce(asker: String?) async throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        await rig.drainSoundQueue()
        let before = rig.played
        rig.later()
        let question = asker.map(workerQuestion) ?? askQuestion
        rig.send("PermissionRequest", agent: "codex", question)
        #expect(rig.store.sessions["s"]?.phaseForDisplay == .attention)
        await rig.drainSoundQueue()
        #expect(rig.played == before + ["Ping"])
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question)
        await rig.drainSoundQueue()
        #expect(rig.played == before + ["Ping"], "a repeated prompt is not a new escalation")
    }

    @Test func aWorkerPermissionWhileTheSessionStaysFailedIsSilent() async throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        await rig.drainSoundQueue()
        let before = rig.played
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
    }

    @Test func aFailureThatGoesBackToAPendingReviewIsSilent() async throws {
        var rig = Rig()
        rig.openFailureWithAWorkerPermission()
        await rig.drainSoundQueue()
        let before = rig.played
        rig.later()
        rig.send("PreToolUse", agent: "codex",
                 ["turn_id": "next", "tool_name": "Bash", "tool_input": ["command": "ls"]])
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
    }

    @Test(arguments: [false, true])
    func anEscalationSoundsButDoesNotPeekWhileDetailsAreHidden(hidden: Bool) async {
        var rig = Rig()
        if hidden { rig.controller.ui.privacy = .countsOnly }
        rig.openWorkerReview()
        rig.controller.set(.collapsed, opener: .click)
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PermissionRequest", agent: "codex", askQuestion)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Ping"])
        #expect(rig.controller.ui.mode == (hidden ? .collapsed : .peek))
    }

    @Test(arguments: [nil, "w2"] as [String?], [false, true])
    func aReplayedEscalationIsSilent(asker: String?, afterAFailure: Bool) async {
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
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aLiveElicitationUpdateKeepsTheQueuedSound() async throws {
        var rig = Rig()
        try rig.restart([("SessionStart", [:]), ("PermissionRequest", askQuestion)])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        for message in ["Enter a value", "Enter a value for the connection"] {
            rig.send("Notification", agent: "codex", ["notification_type": "elicitation_dialog", "message": message])
        }
        try #require(rig.store.sessions["s"]?.trackedBriefRequests.count == 2)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aRestoredPendingReviewIsSilentUntilALiveEscalation() async throws {
        var rig = Rig()
        let time = try rig.restoreWorkerReview()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        #expect(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: time + 2,
                                       extra: askQuestion))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    /// A question asked after the restart is news whether or not the main thread has been heard since.
    @Test(arguments: [false, true])
    func aRestoredReviewSoundsForAWorkersNewQuestion(heard: Bool) async throws {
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
        await rig.drainSoundQueue()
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

    @Test func lookupsThatReplaceTheSessionDoNotHideAMoment() async {
        var rig = Rig()
        rig.store.titleLookup = { _, _, _ in "A title" }
        rig.store.detailsLookup = { _, _, _ in TitleLookup.Details(model: "claude-opus", originator: nil) }
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aRestoredSessionSoundsOnItsNextLiveMoment() async {
        var rig = Rig()
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 0, extra: ["prompt": "go"]), replay: true)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func masterOffIsSilentThroughTheWholeChain() async {
        var rig = Rig(enabled: false)
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PermissionRequest", askBash)
        rig.send("Stop", snapshot([]))
        await rig.drainSoundQueue()
        #expect(rig.output.events.isEmpty)
    }
}

@MainActor
@Suite struct OvertakenSubagentStopTests {
    /// The subagent's own loop finishes at the same moment as the main thread: its `SubagentStop`
    /// is stamped just before the `Stop` but is delivered just after it.
    @Test func aSubagentStopThatArrivesAfterTheStopItPrecedesStillEndsTheHoldWithOneSound() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot(["a1"])))
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.store.ingest(agentEnvelope("SubagentStop", session: "s", ts: 9.9, extra: sub("a1")))
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aStaleStopForAnotherSubagentChangesNothing() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot(["a1"])))
        rig.store.ingest(agentEnvelope("SubagentStop", session: "s", ts: 9.9, extra: sub("zzz")))
        #expect(rig.store.sessions["s"]?.phase == .working)
        #expect(rig.store.sessions["s"]?.updatedAt == Date(timeIntervalSince1970: t0.timeIntervalSince1970 + 10))
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
    }

    @Test func otherStaleEventsAreStillDropped() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.store.ingest(agentEnvelope("Stop", session: "s", ts: 10, extra: snapshot([])))
        await rig.drainSoundQueue()
        let played = rig.played
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 9.9, extra: askBash))
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == played)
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

    @Test func anInterruptDropsTheForegroundSubagentAndSoundsOnce() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: false))
        rig.send("SubagentStart", sub("a1"))
        rig.send("Interrupt")
        #expect(rig.store.sessions["s"]?.subagents.isEmpty == true)
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func anInterruptedAgentCallDropsItToo() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: false))
        rig.send("SubagentStart", sub("a1"))
        rig.send("PostToolUseFailure", ["tool_name": "Agent", "tool_use_id": "t1", "is_interrupt": true])
        #expect(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func anInterruptKeepsABackgroundSubagent() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("PreToolUse", agentCall(background: true))
        rig.send("SubagentStart", sub("a1"))
        rig.send("Interrupt")
        #expect(rig.store.sessions["s"]?.runningSubagentCount == 1)
        #expect(rig.store.sessions["s"]?.phase == .working)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a1"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Tink"])
    }

    @Test func aStopWithASnapshotKeepsOnlyWhatItStillLists() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("SubagentStart", sub("a2"))
        rig.send("Stop", snapshot(["a2"]))
        #expect(rig.store.sessions["s"]?.subagents.map(\.id) == ["a2"])
        #expect(rig.store.sessions["s"]?.phase == .working)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        rig.send("SubagentStop", sub("a2"))
        await rig.drainSoundQueue()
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

    @Test func expiryNeverSoundsOrPeeks() async {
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
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    // Only subagents seen through their own hooks hold the phase

    @Test func aSnapshotOnlyTaskShowsButDoesNotHoldOrCount() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("Stop", snapshot(["task-9"]))
        let s = rig.store.sessions["s"]
        #expect(s?.subagents.map(\.id) == ["task-9"], "still a child line")
        #expect(s?.runningSubagentCount == 0)
        #expect(s?.phase == .yourTurn)
        #expect(s?.subagentActivity == nil)
        #expect(rig.store.runningSubagentTotal == 0)
        await rig.drainSoundQueue()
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

    @Test func aSnapshotTaskNeverDoublesTheCount() async {
        var rig = Rig()
        rig.send("UserPromptSubmit", ["prompt": "go"])
        rig.send("SubagentStart", sub("a1"))
        rig.send("Stop", snapshot(["a1-task"]))  // a1 is not listed: finished unseen; the task is shown only
        let s = rig.store.sessions["s"]
        #expect(s?.runningSubagentCount == 0)
        #expect(s?.phase == .yourTurn)
        await rig.drainSoundQueue()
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
    /// A prompt that never arrived ended the question; a late event that changes nothing else carries its time.
    @Test(arguments: [false, true])
    func aLateCutoffThatUncoversAFailureIsHeard(replayed: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.deliver("PermissionRequest", at: 20, workerQuestion("w1"))
        rig.deliver("StopFailure", at: 10, failedTurn.1)
        rig.deliver("Notification", at: 40, [:])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        var late = agentEnvelope("Notification", session: "s", agent: "codex", ts: 30, extra: [:])
        late["codex_request_cutoff"] = at(25).timeIntervalSince1970
        rig.store.ingest(late, replay: replayed)

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == (replayed ? ["Ping"] : ["Ping", "Sosumi"]))
    }

    /// A resumed session takes back what was still open, without announcing it again, also when the
    /// resume is delivered after later work.
    @Test func aResumeDeliveredLateRecoversItsRequestSilently() async throws {
        let rig = Rig()
        rig.store.clock = { at(6) }
        func deliver(_ name: String, at ts: Double, _ extra: [String: Any] = [:]) {
            rig.later()
            rig.store.ingest(agentEnvelope(name, session: "s", ts: ts, extra: extra))
        }
        deliver("SessionStart", at: 1)
        deliver("PermissionRequest", at: 4, ["tool_name": "Bash", "tool_use_id": "waiting"])
        await rig.drainSoundQueue()
        deliver("SessionEnd", at: 2)
        deliver("PreToolUse", at: 5, ["tool_name": "Read"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Glass"] && rig.store.sessions["s"]?.phase == .working)

        deliver("SessionStart", at: 3, ["source": "resume"])

        try #require(rig.store.sessions["s"]?.phase == .attention)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
    }

    /// A worker known only by the session its hooks name: a later hook can name another session, and
    /// its request goes there.
    @Test(arguments: [false, true], [false, true])
    func aRequestThatMovesItsWorkerIsHeardWhereItArrives(replayed: Bool, destinationWaiting: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send("PreToolUse", agent: "codex", ["agent_id": "w1", "tool_name": "Bash"])
        if destinationWaiting {
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 20,
                                           extra: workerQuestion("w2")), replay: true)
            try #require(rig.store.sessions["b"]?.waitingSubagentIDs == ["w2"])
        }
        await rig.drainSoundQueue()
        try #require(rig.played.isEmpty)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30,
                                       extra: workerQuestion("w1")), replay: replayed)

        try #require(rig.store.sessions["b"]?.phase == .attention)
        #expect(rig.store.sessions["b"]?.waitingSubagentIDs.contains("w1") == true)
        await rig.drainSoundQueue()
        #expect(rig.played == (replayed ? [] : ["Ping"]))
        #expect((rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "b") == (!replayed && !destinationWaiting))
    }

    @Test(arguments: [false, true], [false, true])
    func aLateQuestionThatMovesItsWorkerSoundsOnlyOnALiveHost(replayed: Bool, restored: Bool) async throws {
        var rig = Rig()
        try rig.restart(restored ? [("SessionStart", [:])] : [])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if !restored {
            rig.store.ingest(agentEnvelope("SessionStart", session: "s", agent: "codex", ts: 10))
        }
        rig.store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 11))
        rig.store.ingest(agentEnvelope("PreToolUse", session: "a", agent: "codex", ts: 20,
                                       extra: workerAsks("w1")))
        try #require(rig.store.sessions["a"]?.subagents.contains { $0.id == "w1" } == true)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 30,
                                       extra: workerQuestion("w1")), replay: replayed)

        try #require(rig.store.sessions["s"]?.questionRequests.count == 1)
        #expect(rig.store.sessions["a"]?.waitingSubagentIDs.isEmpty == true)
        await rig.drainSoundQueue()
        #expect(rig.played == (replayed || restored ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func childrenSharingAWaitKeepOneSoundWhenTheirParentMoves(firstAnswered: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let parent: [String: Any] = ["agent_id": "mid", "turn_id": "parent", "tool_name": "Read"]
        rig.send("PreToolUse", agent: "codex", parent)
        rig.send("PermissionRequest", session: "mid", agent: "codex", workerQuestion("leaf1"))
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()
        rig.send("PermissionRequest", session: "mid", agent: "codex", workerQuestion("leaf2"))
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs == ["leaf1", "leaf2"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])

        if firstAnswered {
            rig.send("PostToolUse", session: "mid", agent: "codex", workerQuestion("leaf1"))
        }
        rig.send("PreToolUse", session: "b", agent: "codex", parent)

        let waiting: Set<String> = firstAnswered ? ["leaf2"] : ["leaf1", "leaf2"]
        #expect(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.waitingSubagentIDs == waiting)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: [false, true])
    func aQueuedChimeFollowsASurvivingQuestionToItsNewRoot(answered: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        let surviving = workerQuestion("w2")
        rig.send("PermissionRequest", agent: "codex", surviving)
        let request = try #require(rig.store.sessions["s"]?.questionRequests.first { $0.workerID == "w2" }?.id)
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        rig.send("PermissionRequest", session: "b", agent: "codex", surviving)
        try #require(rig.store.sessions["b"]?.questionRequests.first?.id == request)
        #expect(rig.store.sessions["s"]?.questionRequests.isEmpty == true)
        if answered {
            rig.send("PostToolUse", session: "b", agent: "codex", surviving)
            try #require(rig.store.sessions["b"]?.questionRequests.isEmpty == true)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (answered ? [] : ["Ping"]))
    }

    @Test func aFreshQuestionIsHeardAlongsideAQuestionAlreadyQueuedByItsChild() async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 10,
                                       extra: workerQuestion("w2")), replay: true)
        rig.send("PreToolUse", agent: "codex", ["agent_id": "mid", "tool_name": "Read"])
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 40,
                                       extra: workerQuestion("leaf")))
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs == ["leaf"])
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30,
                                       extra: workerQuestion("mid")))

        #expect(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.waitingSubagentIDs == ["w2", "mid", "leaf"])
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Ping"])
    }

    @Test(arguments: [false, true])
    func aHeardQuestionKeepsItsSoundHistoryWhenPlacedAndMoved(pathOnly: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let worker = pathOnly ? try #require(CodexRollout.rolloutThreadID(codexWorkerThread)) : "leaf"
        let question = workerQuestion(worker)
        if pathOnly {
            rig.deliver("PermissionRequest", at: 10, asked(question: true, byPath: true, id: worker))
            try #require(rig.store.sessions["s"]?.questionRequests.count == 1)
        } else {
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 10,
                                           extra: question))
            try #require(rig.store.sessions[worker]?.questionRequests.count == 1)
        }
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        if pathOnly {
            var identified = question
            identified["transcript_path"] = codexWorkerThread
            rig.deliver("PermissionRequest", at: 20, identified)
        } else {
            rig.deliver("PreToolUse", at: 20, ["agent_id": "mid", "tool_name": "Read"])
        }
        try #require(rig.store.sessions[worker] == nil)
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.contains(worker) == true)
        let request = try #require(rig.store.sessions["s"]?.questionRequests.first?.id)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30,
                                       extra: question))

        #expect(rig.store.sessions["s"]?.questionRequests.isEmpty == true)
        try #require(rig.store.sessions["b"]?.questionRequests.first?.id == request)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: [false, true])
    func aQueuedQuestionFollowsItsWorkerThroughPromotionAndAnotherMove(answeredBeforePlayback: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let question = workerQuestion("leaf")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 10, extra: question))
        try #require(rig.store.sessions["leaf"]?.questionRequests.count == 1)

        rig.deliver("PreToolUse", at: 20, ["agent_id": "mid", "tool_name": "Read"])
        try #require(rig.store.sessions["leaf"] == nil)
        let request = try #require(rig.store.sessions["s"]?.questionRequests.first?.id)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30, extra: question))
        try #require(rig.store.sessions["s"]?.questionRequests.isEmpty == true)
        try #require(rig.store.sessions["b"]?.questionRequests.first?.id == request)
        if answeredBeforePlayback {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 40, extra: question))
            try #require(rig.store.sessions["b"]?.questionRequests.isEmpty == true)
        }

        await rig.drainSoundQueue()

        #expect(rig.played == (answeredBeforePlayback ? [] : ["Ping"]))
        #expect(rig.controller.soundStore.lastSilentSound == nil)
    }

    @Test func aWorkerPermissionThatCarriedTheChimeStaysQuietAfterMoving() async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send("PermissionRequest", agent: "codex", workerAsks("w1"))
        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        rig.send("PostToolUse", agent: "codex", workerAsks("w1"))
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        let remaining = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first?.id)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        rig.send("PermissionRequest", session: "b", agent: "codex", workerAsks("w2"))

        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.first?.id == remaining)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: [false, true])
    func aPromotedWorkersReplacementPermissionSoundsOnlyOnce(drainBeforePromotion: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let first: [String: Any] = ["agent_id": "leaf", "turn_id": "turn", "tool_name": "Read", "tool_use_id": "first"]
        let survivor: [String: Any] = ["agent_id": "leaf", "turn_id": "turn", "tool_name": "Write", "tool_use_id": "write"]
        rig.send("PermissionRequest", session: "mid", agent: "codex", first)
        rig.send("PermissionRequest", session: "mid", agent: "codex", survivor)
        rig.send("PostToolUse", session: "mid", agent: "codex", first)
        try #require(rig.store.sessions["leaf"]?.attention?.title == "Allow Write?")
        if drainBeforePromotion {
            await rig.drainSoundQueue()
            try #require(rig.played == ["Ping"])
        }

        rig.send("PreToolUse", agent: "codex", ["agent_id": "mid", "tool_name": "Read"])

        try #require(rig.store.sessions["leaf"] == nil)
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        let request = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first?.id)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.later()

        rig.send("PermissionRequest", session: "b", agent: "codex", survivor)

        try #require(rig.store.sessions["b"]?.trackedBriefRequests.first?.id == request)
        #expect(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    enum MovingQuestion: CaseIterable {
        case pending, answered, answeredWithLocal, alreadyHeard
    }

    @Test(arguments: MovingQuestion.allCases, [false, true])
    func theSameLiveQuestionKeepsOneChimeWhenItsWorkerMoves(outcome: MovingQuestion,
                                                             destinationWaiting: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        if destinationWaiting {
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 10,
                                           extra: workerQuestion("w2")), replay: true)
        }
        let question = workerQuestion("w1")
        rig.deliver("PermissionRequest", at: 20, question)
        let request = try #require(rig.store.sessions["s"]?.questionRequests.first?.id)
        if outcome == .alreadyHeard {
            await rig.drainSoundQueue()
            try #require(rig.played == ["Ping"])
            rig.later()
        }

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30, extra: question))

        #expect(rig.store.sessions["s"]?.questionRequests.isEmpty == true)
        #expect(rig.store.sessions["b"]?.questionRequests.contains { $0.id == request } == true)
        if outcome == .answeredWithLocal {
            let local = ["tool_name": "Read", "tool_use_id": "local"]
            rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 35, extra: local))
        }
        if outcome == .answered || outcome == .answeredWithLocal {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 40, extra: question))
            #expect(rig.store.sessions["b"]?.questionRequests.contains { $0.id == request } == false)
        }
        await rig.drainSoundQueue()
        #expect(rig.played == (outcome == .answered ? [] : ["Ping"]))
    }

    @Test func theSameReplayedQuestionStaysSilentWhenItsWorkerMoves() async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let question = workerQuestion("w1")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 20,
                                       extra: question), replay: true)
        let request = try #require(rig.store.sessions["s"]?.questionRequests.first?.id)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "b", agent: "codex", ts: 30, extra: question))

        #expect(rig.store.sessions["b"]?.questionRequests.first?.id == request)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
    }

    @Test(arguments: [false, true])
    func aWorkerAnswerThroughAnotherRootAnnouncesTheFailureItUncovers(approvalGrace: Bool) async throws {
        let phone = try ApprovalRig(approval: approvalGrace ? ["codex": true] : [:], start: false)
        var rig = Rig(phone: phone.notifications)
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.send("SessionStart", session: "b", agent: "codex")
        let question = workerQuestion("w1")
        rig.deliver("PermissionRequest", at: 20, question)
        rig.deliver("StopFailure", at: 10, failedTurn.1)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"] && rig.store.sessions["s"]?.phaseForDisplay == .attention)
        let told = approvalGrace ? [] : ["Codex needs you"]
        if approvalGrace {
            try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })
            #expect(phone.scheduler.sleepRequests == [PhoneNotifications.approvalGrace])
        } else {
            try #require(try await published(to: phone) == told)
            phone.scheduler.advance(by: 3_600)
        }
        rig.later()

        rig.store.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 30, extra: question))

        try #require(rig.store.sessions["s"]?.phaseForDisplay == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
        #expect(phone.scheduler.sleeperCount == 0)
        phone.scheduler.advance(by: 3_600)
        #expect(try await published(to: phone) == told)
        rig.later()
        rig.store.ingest(agentEnvelope("PostToolUse", session: "b", agent: "codex", ts: 40, extra: question))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping", "Sosumi"])
    }

    @Test(arguments: [false, true])
    func aLiveQuestionBehindADetachedReplayedPermissionIsHeardOnce(promotedBeforeDrain: Bool) async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }
        rig.send("SessionStart", agent: "codex")
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 2,
                                       extra: workerAsks("leaf")), replay: true)
        try #require(rig.store.sessions["leaf"]?.attention?.isPermission == true)
        await rig.drainSoundQueue()
        try #require(rig.played.isEmpty)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "mid", agent: "codex", ts: 3,
                                       extra: workerQuestion("leaf")))
        try #require(rig.store.sessions["leaf"]?.attention?.kind == .question)

        func placeParent() {
            rig.store.ingest(agentEnvelope("PreToolUse", session: "s", agent: "codex", ts: 4,
                                           extra: ["agent_id": "mid", "tool_name": "Read"]))
        }
        if promotedBeforeDrain { placeParent() }
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])

        rig.later()
        if !promotedBeforeDrain { placeParent() }
        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    /// A Codex session "s", and a request from a worker whose parent "mid" no session is known to hold.
    private func openWaitingWorker(question: Bool) async throws -> Rig {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = rig.controller
        rig.store.onRemove = { controller.sessionRemoved($0) }  // as the app wires it
        rig.send("SessionStart", agent: "codex")
        rig.send("PermissionRequest", session: "mid", agent: "codex",
                 question ? workerQuestion("leaf") : workerAsks("leaf"))
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"] && rig.store.sessions["leaf"] != nil)
        rig.controller.set(.collapsed, opener: .click)
        rig.later()
        return rig
    }

    /// The waiting worker asked on a row of its own, so the session it turns out to belong to takes the
    /// request over without asking again.
    @Test(arguments: [false, true], [false, true])
    func aWaitingWorkerJoinsItsSessionSilently(question: Bool, replayed: Bool) async throws {
        let rig = try await openWaitingWorker(question: question)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.store.ingest(agentEnvelope("PreToolUse", session: "s", agent: "codex", ts: 30,
                                       extra: ["agent_id": "mid", "tool_name": "Read"]), replay: replayed)

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.store.sessions["s"]?.phaseSince == at(2))  // the row has waited since the worker asked
    }

    /// The event that places the waiting worker's parent can be a request itself, which is new there.
    @Test(arguments: [false, true])
    func theRequestThatBringsAWaitingWorkerInIsHeard(question: Bool) async throws {
        var rig = try await openWaitingWorker(question: question)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("PermissionRequest", agent: "codex", workerQuestion("mid"))

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        await rig.drainSoundQueue()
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
    func aFailureUncoveredAsAWaitingWorkerJoinsIsHeard(leafAsks: Bool) async throws {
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
        await rig.drainSoundQueue()
        let heard = rig.played
        try #require(!heard.contains("Sosumi"))
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        var answer = asked(question: true, byPath: true)
        answer["agent_id"] = named
        rig.send("PostToolUse", agent: "codex", answer)

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phaseForDisplay == .error)
        try #require(rig.store.sessions["s"]?.subagents.contains { $0.id == "leaf" } == true)
        await rig.drainSoundQueue()
        #expect(rig.played == heard + ["Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// Reading a worker's own metadata can place it without the worker waiting on it, which then joins
    /// when an overtaken prompt moves the cutoff.
    @Test func aLatePromptThatBringsAWaitingWorkerInIsSilent() async throws {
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
        await rig.drainSoundQueue()
        try #require(rig.played == ["Ping"])
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        rig.deliver("UserPromptSubmit", at: 1.5, [:])  // before the row's last event and the worker's request

        try #require(rig.store.sessions["leaf"] == nil && rig.store.sessions["s"]?.phase == .attention)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test(arguments: [false, true], [false, true])
    func aQuestionChimesOnlyWhileItCoversTheFailure(restored: Bool, answered: Bool) async throws {
        var rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn])
            try #require(rig.store.sessions["s"]?.hasReplayedFailure == true)
        } else {
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", agent: "codex")
        }
        let beforeRequests: Double = restored ? 100 : 10
        rig.deliver("PermissionRequest", at: beforeRequests + 1, workerQuestion("w1"))
        rig.deliver("PermissionRequest", at: beforeRequests + 2, workerAsks("w2"))
        if !restored { rig.deliver("F") }
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .attention)

        if answered {
            rig.deliver("PostToolUse", at: beforeRequests + 3, workerQuestion("w1"))
            try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        }

        await rig.drainSoundQueue()
        let expected = answered ? (restored ? [] : ["Sosumi"]) : ["Ping"]
        #expect(rig.played == expected)
    }

    /// What is heard while the three arrive, in each order.
    fileprivate nonisolated static let arrivals: [(String, [String])] = [
        ("FQP", ["Sosumi", "Ping"]), ("FPQ", ["Sosumi", "Sosumi", "Ping"]), ("QFP", ["Ping"]),
        ("QPF", ["Ping"]), ("PFQ", ["Ping", "Sosumi", "Ping"]), ("PQF", ["Ping", "Ping"]),
    ]

    private func open(_ order: String) async -> Rig {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        rig.send("SessionStart", agent: "codex")
        for step in order {
            rig.later()
            rig.deliver(step)
            await rig.drainSoundQueue()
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
    fileprivate func aFailureInViewHasBeenAnnouncedOnce(cover: Cover) async throws {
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
        func step(_ what: String, newPermission: Bool = false, _ act: () -> Void) async {
            rig.controller.set(.collapsed, opener: .click)
            rig.later()
            let before = failures
            act()
            await rig.drainSoundQueue()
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
                await rig.drainSoundQueue()
                #expect(failures == before, "a replay alerts nobody")
                owed = rig.store.sessions["s"]?.phaseForDisplay != .error
            } else {
                await step("\(letter) arrives", newPermission: letter == "P" || letter == "Q" && !cover.question) {
                    rig.deliver(name, at: ts, extra)
                }
            }
        }
        if cover.matchesArrivals { #expect(rig.played == cover.arrival.1) }

        if cover.clearing == .expiry {
            await step("the workers expire") {
                rig.store.prune(now: at(10_000), alive: { _ in true }, descendants: { _ in [] },
                                startOf: { _ in nil })
            }
        } else {
            // The failure ends a main-thread request itself.
            for letter in cover.permissionFirst ? "PQ" : "QP" where letter == "P" || cover.asker != .mainThread {
                let event = cover.clears(letter)
                await step("\(letter) cleared") {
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
        await rig.drainSoundQueue()
        let first = try #require(rig.store.sessions["s"])
        rig.later()
        if failures == .replayed {
            rig.store.ingest(agentEnvelope(failedTurn.0, session: "s", agent: "codex", ts: 3, extra: failedTurn.1),
                             replay: true)
        } else {
            rig.send(failedTurn.0, agent: "codex", failedTurn.1)
        }
        await rig.drainSoundQueue()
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
        await rig.drainSoundQueue()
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

        await rig.drainSoundQueue()
        try #require(rig.store.sessions["s"]?.phaseForDisplay == .error)
        #expect(rig.played == heard + ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(try await published(to: phone) == told)
    }

    @Test func answeringAQuestionOverAPendingReviewIsSilent() async throws {
        var rig = await open("PQ")
        let before = rig.played

        answer("Q", in: &rig)

        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aFailureUnderTwoQuestionsIsHeardWhenTheLastIsAnswered() async throws {
        var rig = await open("PQ")
        rig.later()
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 13,
                                       extra: workerQuestion("w3")))
        rig.later()
        rig.deliver("F")
        await rig.drainSoundQueue()
        let before = rig.played

        answer("Q", in: &rig)
        await rig.drainSoundQueue()
        #expect(rig.played == before)
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w3"))

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        await rig.drainSoundQueue()
        #expect(rig.played == before + ["Sosumi"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// A failure restored from the spool gives way like one that was heard here.
    @Test(arguments: [false, true])
    func aPeekOnAKnownFailureGivesWayWhenItsQuestionIsAnswered(restored: Bool) async throws {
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
                await rig.drainSoundQueue()
            }
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.later()
        rig.send("PreToolUse", session: "b", askQuestion)
        let ui = rig.controller.ui
        try #require(ui.mode == .peek && ui.peekID == "s")
        await rig.drainSoundQueue()
        let before = rig.played
        let (since, scheduled) = (ui.peekSince, closes.count)
        rig.later()

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        #expect(ui.mode == .peek && ui.peekID == "b")
        #expect(ui.peekSince == since)
        #expect(closes.count == scheduled + 1)
        await rig.drainSoundQueue()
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
    func clearingWhatWasOverAKnownFailureIsNotNewToAnotherPeek(restored: Bool, question: Bool) async throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = await open("FP")
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let told = try #require(rig.store.sessions["s"]).peekAlertSince
        if question {
            rig.later()
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        }
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        await rig.drainSoundQueue()
        let heard = rig.played
        rig.later()

        rig.send("PostToolUse", agent: "codex", question ? workerQuestion("w1") : workerAsks("w2"))

        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 1)
        #expect(rig.store.sessions["s"]?.peekAlertSince == told, "back to when the failure was told")
        await rig.drainSoundQueue()
        #expect(rig.played == heard)

        // What is asked next is new.
        rig.later()
        rig.send("PermissionRequest", agent: "codex", question ? workerQuestion("w3") : workerAsks("w3"))
        #expect(try peekCount(rig) == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func aQuestionAskedAndAnsweredDuringAnotherPeekLeavesAKnownFailureOld(
        restored: Bool, permission: Bool
    ) async throws {
        var rig = Rig()
        if restored {
            let asked: [(String, [String: Any])] = permission ? [("PermissionRequest", workerAsks("w2"))] : []
            try rig.restart([("SessionStart", [:]), failedTurn] + asked)
        } else {
            rig = await open(permission ? "FP" : "F")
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
    @Test func aNewPermissionOverAKnownFailureIsNewToAnotherPeek() async throws {
        var rig = await open("F")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        await rig.drainSoundQueue()
        let heard = rig.played
        try #require(heard.last == "Glass")
        rig.later()

        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))

        await rig.drainSoundQueue()
        #expect(rig.played == heard + ["Sosumi"])
        #expect(rig.controller.ui.peekID == "b")
        #expect(try peekCount(rig) == 2)
    }

    @Test func thePeekForANewPermissionOverAKnownFailureStartsWithIt() async throws {
        var rig = await open("F")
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
    func answeringOverAnUnheardFailureIsNewToAnotherPeek(order: String) async throws {
        var rig = await open(order)
        try openPeekOnAnotherSession(&rig)
        try #require(try peekCount(rig) == 1)
        await rig.drainSoundQueue()
        let heard = rig.played
        try #require(heard.last == "Glass")
        rig.later()

        rig.send("PostToolUse", agent: "codex", request("Q"))

        await rig.drainSoundQueue()
        #expect(rig.played == heard + ["Sosumi"])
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
    func answeringOverAKnownFailureIsNotANewWaitForTheShortcut(restored: Bool) async throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = await open("FP")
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
    func aRepeatedFailureIsNotANewWait(restored: Bool) async throws {
        var rig = Rig()
        if restored {
            try rig.restart([("SessionStart", [:]), failedTurn, ("PermissionRequest", workerAsks("w2"))])
        } else {
            rig = await open("FP")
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

    @Test func aKnownFailureUncoveredBehindAnotherSessionsPeekLeavesItAlone() async throws {
        var rig = await open("FQ")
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
    func aNewWaitOverAFailureIsNewToTheShortcut(uncovered: Bool) async throws {
        var rig = await open(uncovered ? "QPF" : "FP")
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

    /// A subagent's question over the row, then its answer.
    func askAndAnswer(at ts: Double) async {
        ingest("PermissionRequest", at: ts, question)
        await rig.drainSoundQueue()
        ingest("PostToolUse", at: ts + 1, question)
    }

    var question: [String: Any] {
        askQuestion.merging(sub("a1")) { _, worker in worker }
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
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 1)
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 20)
        if prompt == .behindAnotherRepeat { row.fail(at: 21) }
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 1, "nothing says yet that it is not a repeat")
        #expect(try row.session.peekAlertSince == told)

        row.prompt(at: 19.9, text)

        await row.rig.drainSoundQueue()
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
        await row.askAndAnswer(at: 30)
        try #require(try row.session.phase == .error)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        #expect(try row.session.peekAlertSince == retold)
    }

    /// The prompts arrive before the failure they belong to, the one sent first arriving last.
    @Test(arguments: ["claude", "agy"])
    func aTurnAnOlderPromptTrailsStillMakesTheNextFailureNews(agent: String) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        let told = try row.session.peekAlertSince
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("Notification", at: 19)
        row.prompt(at: 18)
        row.prompt(at: 9)
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 1)

        row.fail(at: 20)

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        #expect(try row.session.peekAlertSince > told)
        #expect(try await row.phoneErrors() == 2)
        row.moveOn()
        row.fail(at: 30)
        await row.rig.drainSoundQueue()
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
        await row.rig.drainSoundQueue()
        let told = try row.session.peekAlertSince
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("Notification", at: 18)
        if subagents { row.ingest("UserPromptSubmit", at: 15, theirs) } else { row.prompt(at: 9) }

        row.fail(at: 20)
        if subagents { row.ingest("UserPromptSubmit", at: 19.9, theirs) }

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 1)
        #expect(try row.session.phase == .error && row.session.peekAlertSince == told)
        #expect(try await row.phoneErrors() == 1)
    }

    /// The turn it began is the one that failed at that time.
    @Test(arguments: ["claude", "agy"], [(10.0, 0), (20, 1)])
    func aLatePromptStampedLikeAFailureBeganItsTurn(agent: String, prompt: (at: Double, alerts: Int)) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        row.moveOn()
        row.fail(at: 20)
        row.ingest("Notification", at: 21)
        let sounded = row.sounded

        row.prompt(at: prompt.at)

        await row.rig.drainSoundQueue()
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
    func aLatePromptOlderThanTheFailureLeavesTheRowAlone(repeated: Bool) async throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.prompt(at: 5)
        row.fail(at: 10)
        if repeated { row.fail(at: 20) }
        row.ingest("Notification", at: 25)
        let before = try row.session
        await row.rig.drainSoundQueue()
        let played = row.rig.played

        row.prompt(at: 3)

        #expect(try row.session == before)
        await row.rig.drainSoundQueue()
        #expect(row.rig.played == played)
    }

    @Test(arguments: [false, true])
    func aLatePromptOnAWorkingRowShowsNothing(repeated: Bool) async throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        try #require(try await row.phoneErrors() == 1)
        if repeated { row.fail(at: 15) }
        row.moveOn()
        row.prompt(at: 20)
        row.ingest("Notification", at: 22)
        let before = try row.session
        try #require(before.phase == .working)
        await row.rig.drainSoundQueue()
        let played = row.rig.played

        row.prompt(at: 12)

        let after = try row.session
        #expect(after.phase == .working && after.phaseSince == before.phaseSince)
        #expect(after.lastPrompt == before.lastPrompt)
        await row.rig.drainSoundQueue()
        #expect(row.rig.played == played && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 30)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        #expect(try await row.phoneErrors() == 2)
        row.moveOn()
        row.fail(at: 31)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
    }

    /// A question over the row keeps its wait, and the failure is heard once it is answered. One answered
    /// before the prompt arrives leaves the failure the later wait that began then.
    @Test(arguments: ["claude", "agy"], [false, true])
    func aNewTurnShownAroundAQuestionIsHeardOnce(agent: String, answeredFirst: Bool) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, row.question)
        await row.rig.drainSoundQueue()
        if answeredFirst { row.ingest("PostToolUse", at: 22, row.question) }
        row.moveOn()
        let since = try row.session.phaseSince
        await row.rig.drainSoundQueue()
        let played = row.rig.played
        let sent = try await row.phoneErrors()

        row.prompt(at: 19.9)

        #expect(try row.session.phaseSince == since)
        if !answeredFirst {
            await row.rig.drainSoundQueue()
            #expect(row.rig.played == played)
            row.ingest("PostToolUse", at: 22, row.question)
        }
        try #require(try row.session.phase == .error)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        #expect(try await row.phoneErrors() == sent + 1)
    }

    /// A background subagent has waited since before the main turn failed, so that wait is not the failure's.
    @Test(arguments: ["claude", "agy"], [false, true])
    func aFailureUnderAnOpenQuestionLeavesTheWait(agent: String, failedBefore: Bool) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        if failedBefore { row.fail(at: 10) }
        await row.rig.drainSoundQueue()
        row.moveOn()
        let sounded = row.sounded
        row.ingest("PermissionRequest", at: 12, row.question)

        row.fail(at: 20)

        try #require(try row.session.phase == .attention)
        #expect(try row.session.phaseSince == at(12))
        await row.rig.drainSoundQueue()
        #expect(row.sounded == sounded)

        row.moveOn()
        row.ingest("PostToolUse", at: 22, row.question)

        try #require(try row.session.phase == .error)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == sounded + 1)
    }

    @Test func aLateCodexPromptLeavesAWorkerQuestionAlone() async throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        row.ingest("PermissionRequest", at: 12, workerAsks("w1"))
        row.ingest("StopFailure", at: 20, resumedFailure)
        row.ingest("PermissionRequest", at: 21, workerQuestion("w2"))
        try #require(try row.session.phaseForDisplay == .attention && row.session.phaseSince == at(12))

        row.prompt(at: 19.9)

        #expect(try row.session.phaseForDisplay == .attention && row.session.phaseSince == at(12))
        #expect(try row.session.hasKnownFailure)
    }

    /// What is replayed from before a restart alerts nobody, and a turn that began between two replayed
    /// failures is no news about a live repeat of the newer one. That repeat's own late prompt is.
    @Test(arguments: ["claude", "agy"], [false, true])
    func aReplayedNewTurnLeavesALiveRepeatSilent(agent: String, promptReplayed: Bool) async throws {
        let row = try TurnRig(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.moveOn()
        row.fail(at: 10, replay: true)
        row.fail(at: 20, replay: true)
        if promptReplayed { row.prompt(at: 15, replay: true) }
        try #require(try row.session.phase == .error && row.session.hasReplayedFailure)

        row.fail(at: 30)
        row.prompt(at: 15)  // older than the failure that one repeats

        await row.rig.drainSoundQueue()
        #expect(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 0)

        row.prompt(at: 25)

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 1)
        #expect(try await row.phoneErrors() == 1)
    }

    /// A worker's permission sounds as the displayed failure. A late Codex prompt cannot change it.
    @Test func aLatePromptAfterTheFailureSoundedAgainIsSilent() async throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, workerAsks("w1"))
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 2)
        row.moveOn()

        row.prompt(at: 19.9)
        row.ingest("PostToolUse", at: 22, workerAsks("w1"))

        try #require(try row.session.phase == .error)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func aQueuedWorkerPermissionTellsAKnownFailureOnlyWhileOpen(latePrompt: Bool, answeredEarly: Bool) async throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        let permission = workerAsks("w1")
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 1)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, permission)
        try #require(try row.session.isFailedBehindWorkerPermission)

        if latePrompt { row.prompt(at: 19.9) }
        if answeredEarly { row.ingest("PostToolUse", at: 22, permission) }

        await row.rig.drainSoundQueue()
        let expected = answeredEarly ? 1 : 2
        #expect(row.sounded == expected)
        if !answeredEarly {
            try #require(try row.session.isFailedBehindWorkerPermission)
            row.moveOn()
            row.ingest("PostToolUse", at: 22, permission)
            await row.rig.drainSoundQueue()
        }
        #expect(try row.session.phase == .error)
        #expect(row.sounded == expected)
    }

    @Test(arguments: [false, true])
    func aQueuedWorkerPermissionCarriesItsFailuresRepeat(promptBeforeRepeat: Bool) async throws {
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        let permission = workerAsks("w1")
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 1)
        row.moveOn()
        row.fail(at: 20)
        row.ingest("PermissionRequest", at: 21, permission)

        if promptBeforeRepeat {
            row.ingest("Notification", at: 21.5)
            row.prompt(at: 20.5)
        }
        row.ingest("StopFailure", at: 22, resumedFailure)
        try #require(try row.session.failedAt == at(22))
        try #require(try row.session.isFailedBehindWorkerPermission)
        if !promptBeforeRepeat { row.prompt(at: 19.9) }
        try #require(try row.session.announcedFailedAt == at(22))

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        // A second queued sound would be suppressed by the sound player's cooldown.
        #expect(row.rig.controller.soundStore.lastSilentSound == nil)
        row.moveOn()
        row.ingest("PostToolUse", at: 23, permission)
        await row.rig.drainSoundQueue()
        #expect(try row.session.phase == .error)
        #expect(row.sounded == 2)
    }

    /// A failure spooled after the first read found no socket and nobody heard it.
    @Test func aFailureAfterAnUnheardOneIsAnnounced() async throws {
        var rig = Rig()
        try rig.restart([("SessionStart", [:])], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate([failedTurn], agent: "claude")
        try #require(rig.store.sessions["s"]?.showsUnheardFailure == true)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)

        rig.send("StopFailure", failedTurn.1)

        await rig.drainSoundQueue()
        #expect(rig.played == ["Basso"])
    }

    /// Codex's hooks report no failed turn, so its prompts say nothing of a failure.
    @Test(arguments: [(false, 19.0), (true, 19), (false, 25), (true, 25)], [18.0, 9])
    func aLateCodexPromptLeavesARepeatSilent(order: (promptFirst: Bool, askedAt: Double),
                                             promptAt: Double) async throws {
        let (promptFirst, askedAt) = order
        let row = try TurnRig("codex")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        try #require(try await row.phoneErrors() == 1)
        row.moveOn()
        row.ingest("PermissionRequest", at: askedAt, workerAsks("w1"))
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 2)
        let told = try row.session.peekAlertSince
        row.moveOn()
        if promptFirst {
            row.ingest("Notification", at: 19.5)  // the main thread's, so the prompt is late here too
            row.prompt(at: promptAt)
        }
        row.ingest("StopFailure", at: 20, resumedFailure)
        if !promptFirst { row.prompt(at: promptAt) }
        await row.rig.drainSoundQueue()

        try #require(try row.session.isFailedBehindWorkerPermission)
        #expect(row.sounded == 2 && row.rig.controller.ui.mode == .collapsed)
        #expect(try row.session.peekAlertSince == told)
        #expect(try row.session.phaseSince == at(askedAt))
        #expect(try await row.phoneErrors() == 1)
        row.ingest("PostToolUse", at: 30, workerAsks("w1"))

        await row.rig.drainSoundQueue()
        try #require(try row.session.phase == .error)
        #expect(row.sounded == 2)
        // The same-host answer is a separate phone transition.
        #expect(try await row.phoneErrors() == 2)
    }

    /// An answer given in Bellhop is timed when it is given, which can be later than a failure on its way.
    @Test func aNewTurnsFailureNeverMovesTheWaitBack() async throws {
        let row = try TurnRig("claude")
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        row.fail(at: 10)
        await row.rig.drainSoundQueue()
        row.ingest("Notification", at: 12)
        row.prompt(at: 11)
        row.ingest("PermissionRequest", at: 13, subagentAsks("claude"))
        row.moveOn()
        row.rig.store.clock = { at(15) }
        row.rig.store.permissionAnswered(sessionID: "s", agentID: "a1", transcriptPath: nil, tool: "Bash")
        try #require(try row.session.phase == .error && row.session.phaseSince == at(15))
        try #require(row.sounded == 1)

        row.fail(at: 14)

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 2)
        #expect(try row.session.phaseSince == at(15))
    }

    /// A row whose failure, stamped 101, was spooled after the first read of the spool, so nobody has heard it.
    private func replayedFailure(_ agent: String) async throws -> TurnRig {
        var row = try TurnRig(agent)
        try row.rig.restart([("SessionStart", [:])], agent: agent)
        try row.rig.replayLate([failedTurn], agent: agent)
        try #require(try row.session.showsUnheardFailure)
        await row.rig.drainSoundQueue()
        try #require(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        try #require(try await row.phoneErrors() == 0)
        return row
    }

    /// A hook spools its event before it sends it, so a failure can be replayed and then delivered live with
    /// the same time, even behind a later event.
    @Test(arguments: ["claude", "codex", "agy"], [false, true])
    func aLiveCopyOfAReplayedFailureIsAnnouncedOnce(agent: String, overtaken: Bool) async throws {
        let row = try await replayedFailure(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        if overtaken { row.ingest("Notification", at: 102) }
        await row.rig.drainSoundQueue()
        try #require(row.sounded == 0)

        row.ingest("StopFailure", at: 101, failedTurn.1)

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 1)
        #expect(row.rig.controller.ui.mode == .peek && row.rig.controller.ui.peekID == "s")
        #expect(try await row.phoneErrors() == 1)

        row.moveOn()
        row.ingest("StopFailure", at: 101, failedTurn.1)

        await row.rig.drainSoundQueue()
        #expect(row.sounded == 1 && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 1)
    }

    /// Not an event of another kind, an older failure or a subagent's.
    @Test(arguments: ["claude", "codex", "agy"])
    func noOtherLiveEventAnnouncesAReplayedFailure(agent: String) async throws {
        let row = try await replayedFailure(agent)
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }

        let workerFailure = failedTurn.1.merging(sub("a1")) { _, worker in worker }
        row.ingest("StopFailure", at: 50, failedTurn.1)
        row.ingest("Notification", at: 101)
        for ts in [101.0, 102, 101] {  // the last one overtaken
            row.ingest("StopFailure", at: ts, workerFailure)
        }

        await row.rig.drainSoundQueue()
        try #require(try row.session.showsUnheardFailure)
        #expect(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 0)
    }

    /// A replayed Codex failure under an existing worker permission is announced when that permission clears.
    @Test(arguments: [101.0, 102])
    func aLiveCopyOfAReplayedCodexFailureAwaitsTheAnswer(otherEventAt: Double) async throws {
        var row = try TurnRig("codex")
        try row.rig.restart([("SessionStart", [:])])
        defer { try? FileManager.default.removeItem(at: row.rig.store.codexHome) }
        try row.rig.replayLate([failedTurn, ("PermissionRequest", workerAsks("w1"))])
        try #require(try row.session.isFailedBehindWorkerPermission && row.session.showsUnheardFailure)
        row.ingest("Notification", at: otherEventAt)
        await row.rig.drainSoundQueue()
        try #require(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)

        row.ingest("StopFailure", at: 101, failedTurn.1)

        await row.rig.drainSoundQueue()
        try #require(try row.session.isFailedBehindWorkerPermission)
        #expect(row.rig.played.isEmpty && row.rig.controller.ui.mode == .collapsed)
        #expect(try await row.phoneErrors() == 0)

        row.ingest("PostToolUse", at: 103, workerAsks("w1"))

        await row.rig.drainSoundQueue()
        try #require(try row.session.phase == .error)
        #expect(row.sounded == 1)
        #expect(try await row.phoneErrors() == 1)

        row.moveOn()
        row.ingest("StopFailure", at: 101, failedTurn.1)
        await row.rig.drainSoundQueue()
        #expect(row.sounded == 1 && row.rig.controller.ui.mode == .collapsed)
    }

    /// A change of phase reports itself, so it is no escalation as well.
    @Test func aFailureThatChangesThePhaseDoesNotAlsoEscalate() throws {
        var working = AgentSession(id: "s", at: t0)
        working.agent = "codex"
        working.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        var failed = working
        failed.apply("StopFailure", ["error": "rate limited"], at: at(2))
        let worker = Subagent(id: "w1", type: "Check")
        let request = CodexSubagents.Request(id: worker.id, time: at(3),
                                             attention: .init(kind: .permission, title: "Allow Bash?"),
                                             briefIdentity: UUID())
        failed.replaceCodexSubagents([worker], requests: [request], questions: [], possiblyStaleWorkerIDs: [],
                                     at: at(3))
        try #require(failed.isFailedBehindWorkerPermission && failed.showsUnheardFailure)

        let escalated = failed.noteWorkerReviewEscalation(from: working, at: at(3))

        #expect(!escalated)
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

    private func expectSilence(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) async {
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.controller.ui.mode == .collapsed, sourceLocation: sourceLocation)
    }

    @Test(arguments: [false, true], [false, true])
    func aSubagentsNewRequestAfterARestartIsAnnounced(question: Bool, byPath: Bool) async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)
        await expectSilence(rig)

        rig.send("PermissionRequest", agent: "codex", asked(question: question, byPath: byPath))

        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    @Test(arguments: [false, true], ["PermissionRequest", "PostToolUse"])
    func aRepeatOrAnswerOfARestoredRequestIsSilent(question: Bool, event: String) async throws {
        for byPath in [false, true] {
            var rig = Rig()
            let request = asked(question: question, byPath: byPath)
            try rig.restart([started, prompted, ("PermissionRequest", request)])
            defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
            try #require(rig.store.sessions["s"]?.phase == .attention)

            rig.send(event, agent: "codex", request)

            #expect((rig.store.sessions["s"]?.phase == .attention) == (event == "PermissionRequest"))
            await expectSilence(rig)
        }
    }

    @Test(arguments: [false, true])
    func aLateLivePlanBehindItsWorkersReplayedPermissionCanChime(resolved: Bool) async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate("PermissionRequest", at: 102, workerAsks("w1"))
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await expectSilence(rig)

        let plan: [String: Any] = ["agent_id": "w1", "turn_id": "turn", "tool_name": "ExitPlanMode",
                                   "tool_use_id": "plan", "tool_input": ["plan": "Update the fixture"]]
        rig.deliver("PermissionRequest", at: 101, plan)
        try #require(rig.store.sessions["s"]?.attention?.kind == .permission)
        try #require(rig.store.sessions["s"]?.attentionForDisplay.attention?.kind == .plan)
        if resolved {
            rig.send("PostToolUse", agent: "codex", plan)
            try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (resolved ? [] : ["Ping"]))
    }

    @Test func anotherPermissionOverARestoredReviewIsSilent() async throws {
        var rig = Rig()
        try rig.restart([started, ("PermissionRequest", workerAsks("w1"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))

        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        await expectSilence(rig)
    }

    @Test(arguments: ["hosted", "rollout", "notification", "permission"], [false, true])
    func aNewHumanRequestBesideARestoredQuestionSoundsOnce(source: String, replay: Bool) async throws {
        var rig = Rig()
        try rig.restart([started, prompted, ("PermissionRequest", askQuestion)])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let restored = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first)
        await expectSilence(rig)

        let request: (String, [String: Any]) = switch source {
        case "notification":
            ("Notification", ["notification_type": "elicitation_dialog", "message": "Enter a value"])
        case "permission":
            ("PermissionRequest", workerAsks("w1"))
        default:
            ("PermissionRequest", asked(question: true, byPath: source == "rollout"))
        }
        rig.store.ingest(agentEnvelope(request.0, session: "s", agent: "codex", ts: 101, extra: request.1), replay: replay)
        try #require(rig.store.sessions["s"]?.trackedBriefRequests.count == 2)
        await rig.drainSoundQueue()
        let first = !replay && source != "permission" ? ["Ping"] : []
        #expect(rig.played == first)
        #expect(rig.controller.ui.mode == .collapsed)
        rig.later()

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 102,
                                       extra: workerQuestion("w2")))
        try #require(rig.store.sessions["s"]?.trackedBriefRequests.contains(restored) == true)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    enum ReturningWorkerQuestion: CaseIterable {
        case pending, answered, alreadyHeard
    }

    enum ReturningWorkerRoute: CaseIterable {
        case sameEpisode, inheritedClaim, newEpisode
    }

    @Test(arguments: ReturningWorkerQuestion.allCases, ReturningWorkerRoute.allCases)
    func aLiveWorkerQuestionKeepsItsChimeAcrossHostsAfterRestart(
        outcome: ReturningWorkerQuestion, route: ReturningWorkerRoute
    ) async throws {
        var rig = Rig()
        try rig.restart([started, prompted, ("PermissionRequest", askQuestion)])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let restored = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first?.id)
        rig.send("SessionStart", session: "b", agent: "codex")
        await expectSilence(rig)

        let firstQuestion = workerQuestion("w1")
        rig.send("PermissionRequest", agent: "codex", firstQuestion)
        let first = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first { $0.id != restored }?.id)
        let worker = route == .inheritedClaim ? "w2" : "w1"
        let question = workerQuestion(worker)
        let request: UUID
        if route == .inheritedClaim {
            rig.send("PermissionRequest", agent: "codex", question)
            request = try #require(rig.store.sessions["s"]?.trackedBriefRequests.first {
                $0.id != restored && $0.id != first
            }?.id)
            try #require(rig.store.sessions["s"]?.waitingSubagentIDs == ["w1", "w2"])
        } else {
            request = first
        }
        if outcome == .alreadyHeard {
            await rig.drainSoundQueue()
            try #require(rig.played == ["Ping"])
            rig.later()
        }
        if route == .inheritedClaim {
            rig.send("PostToolUse", agent: "codex", firstQuestion)
        }
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs == [worker])
        try #require(Set(rig.store.sessions["s"]?.trackedBriefRequests.map(\.id) ?? []) == [restored, request])

        rig.send("PermissionRequest", session: "b", agent: "codex", question)

        try #require(rig.store.sessions["s"]?.phase == .attention)
        try #require(rig.store.sessions["s"]?.trackedBriefRequests.map(\.id) == [restored])
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs.isEmpty == true)
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.map(\.id) == [request])
        try #require(rig.store.sessions["b"]?.waitingSubagentIDs == [worker])

        if route == .newEpisode {
            rig.send("PostToolUse", agent: "codex", askQuestion)
            try #require(rig.store.sessions["s"]?.phase == .working)
            try #require(rig.store.sessions["s"]?.trackedBriefRequests.isEmpty == true)
        }
        let remaining = route == .newEpisode ? [] : [restored]

        rig.send("PermissionRequest", agent: "codex", question)

        try #require(rig.store.sessions["s"]?.phase == .attention)
        try #require(rig.store.sessions["s"]?.waitingSubagentIDs == [worker])
        try #require(rig.store.sessions["b"]?.trackedBriefRequests.isEmpty == true)
        try #require(rig.store.sessions["b"]?.waitingSubagentIDs.isEmpty == true)
        try #require(Set(rig.store.sessions["s"]?.trackedBriefRequests.map(\.id) ?? []) == Set(remaining + [request]))
        if outcome == .answered {
            rig.send("PostToolUse", agent: "codex", question)
            let phase: Phase = remaining.isEmpty ? .working : .attention
            try #require(rig.store.sessions["s"]?.phase == phase)
            try #require(rig.store.sessions["s"]?.trackedBriefRequests.map(\.id) == remaining)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (outcome == .answered ? [] : ["Ping"]))
    }

    @Test(arguments: [false, true])
    func aRecoveredInputSoundsOnceIfItOpenedAfterWatching(live: Bool) async throws {
        var rig = Rig()
        try rig.restart([], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 10, extra: prompted.1))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 30, extra: askBash))
        rig.store.ingest(agentEnvelope("SessionEnd", session: "s", ts: 20))
        try #require(rig.store.sessions["s"] == nil)

        // Advance the replacement so only the suspended session accepts the older notification.
        rig.store.ingest(agentEnvelope("SubagentStart", session: "s", ts: 105, extra: sub("a1")), replay: true)
        rig.store.ingest(agentEnvelope("PostToolUse", session: "s", ts: 35, extra: askBash))
        let input = ["notification_type": "elicitation_dialog", "message": "Enter a value"]
        rig.store.ingest(agentEnvelope("Notification", session: "s", ts: live ? 102 : 40, extra: input))
        try #require(rig.store.sessions["s"]?.attention == nil)
        rig.store.ingest(agentEnvelope("SessionStart", session: "s", ts: 25))
        try #require(rig.store.sessions["s"]?.attention?.kind == .input)
        await rig.drainSoundQueue()
        #expect(rig.played == (live ? ["Glass"] : []))
        rig.later()

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 110, extra: askQuestion))
        try #require(rig.store.sessions["s"]?.attention?.kind == .question)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])

        rig.later()
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 111, extra: subagentAsks("claude")))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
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
    @Test func aRestoredFailureStaysSilentAfterTheMainSessionIsHeardFrom() async throws {
        var rig = Rig()
        try rig.restart([started, failedTurn, ("PermissionRequest", workerAsks("w2"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        rig.send("SessionStart", agent: "codex", ["source": "compact"])
        rig.send("PostToolUse", agent: "codex", request("P"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        await expectSilence(rig)
    }

    /// Clearing what was restored uncovers a failure that was also there before.
    @Test(arguments: ["Q", "P", "QP", "PQ"])
    func aFailureFromBeforeTheRestartIsNeverAnnounced(cleared: String) async throws {
        var rig = Rig()
        try rig.restart([started, failedTurn] + cleared.map { ("PermissionRequest", request($0)) })
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        await expectSilence(rig)

        for step in cleared {
            rig.later()
            rig.send("PostToolUse", agent: "codex", request(step))
            await expectSilence(rig)
        }

        #expect(rig.store.sessions["s"]?.phase == .error)
    }

    @Test(arguments: [false, true], [false, true])
    func aNewRequestOverARestoredFailureIsAnnouncedAndTheFailureIsNot(
        question: Bool, restoredPermission: Bool
    ) async throws {
        var rig = Rig()
        let restored = restoredPermission ? [("PermissionRequest", workerAsks("w2"))] : []
        try rig.restart([started, failedTurn] + restored)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        // A permission over a failure that is already over a permission changes nothing, restart or not.
        let sounds = question ? ["Ping"] : restoredPermission ? [] : ["Sosumi"]

        rig.send("PermissionRequest", agent: "codex", asked(question: question, byPath: false))

        await rig.drainSoundQueue()
        #expect(rig.played == sounds)
        #expect((rig.controller.ui.mode == .peek) == !sounds.isEmpty)
        for extra in [asked(question: question, byPath: false)] + (restoredPermission ? [workerAsks("w2")] : []) {
            rig.controller.set(.collapsed, opener: .click)
            rig.later()
            rig.send("PostToolUse", agent: "codex", extra)
            await rig.drainSoundQueue()
            #expect(rig.played == sounds)
            #expect(rig.controller.ui.mode == .collapsed)
        }
        #expect(rig.store.sessions["s"]?.phase == .error)
    }

    /// The finished turn of a restored session stays silent; only what a subagent asks is news.
    @Test func aNewQuestionWhileARestoredTurnWaitsOnItsSubagentsIsAnnounced() async throws {
        var rig = Rig()
        try rig.restart([prompted, ("PreToolUse", workerAsks("w1")), ("Stop", ["turn_id": "turn"])])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        rig.send("SubagentStop", agent: "codex", ["agent_id": "w1", "turn_id": "turn"])

        try #require(rig.store.sessions["s"]?.phase == .yourTurn)
        await rig.drainSoundQueue()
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

        await rig.drainSoundQueue()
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
        await expectSilence(rig)

        rig.send("PostToolUse", agent: "codex", request)

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == (followed ? ["Sosumi"] : []))
        #expect(try await published(to: phone) == (followed ? ["Codex hit an error"] : []))

        // Once: a question asked and answered over it does not tell it again.
        rig.later()
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w2"))
        await rig.drainSoundQueue()
        #expect(rig.played == (followed ? ["Sosumi", "Ping"] : ["Ping"]))
    }

    /// The socket can deliver an event the spool has already replayed.
    @Test func aReplayedFailureDeliveredAgainStaysSilent() async throws {
        var rig = Rig()
        try rig.restart([started, prompted, failedTurn])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        deliverEarly("StopFailure", failedTurn.1, at: 3, to: rig)
        await expectSilence(rig)

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        await rig.drainSoundQueue()
        rig.later()
        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))
        await rig.drainSoundQueue()
        try #require(rig.store.sessions["s"]?.phase == .error)
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: ["claude", "codex"], [(false, false), (true, false), (false, true)])
    func aLateSocketPromptSoundsWhenItOpensAWaitOnALiveRow(
        agent: String, outcome: (replayed: Bool, answered: Bool)
    ) async throws {
        var rig = Rig()
        try rig.restart([], agent: agent)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"] == nil)
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", agent: agent, ts: 10, extra: prompted.1))
        try #require(rig.store.sessions["s"]?.phase == .working)
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: agent, ts: 30, extra: askBash),
                         replay: outcome.replayed)
        try #require(rig.store.sessions["s"]?.attention?.kind == .permission)
        if outcome.answered {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "s", agent: agent, ts: 40, extra: askBash))
            try #require(rig.store.sessions["s"]?.attention == nil)
        }

        await rig.drainSoundQueue()
        let expected = agent == "claude" ? "Glass" : "Ping"
        #expect(rig.played == (outcome.replayed || outcome.answered ? [] : [expected]))
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func anOverlappingLateClaudePermissionCanCarryTheLiveChime(outcome: (replayed: Bool, answered: Bool)) async throws {
        var rig = Rig()
        try rig.restart([], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let first = askBash.merging(["tool_use_id": "first"]) { _, new in new }
        let second = askBash.merging(sub("second")) { _, new in new }
            .merging(["tool_use_id": "second"]) { _, new in new }
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", agent: "claude", ts: 10, extra: prompted.1))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "claude", ts: 30, extra: first))
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "claude", ts: 31, extra: second),
                         replay: outcome.replayed)
        rig.store.ingest(agentEnvelope("PostToolUse", session: "s", agent: "claude", ts: 32, extra: first))
        try #require(rig.store.sessions["s"]?.attentionFrom == "second")
        if outcome.answered {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "s", agent: "claude", ts: 33, extra: second))
            try #require(rig.store.sessions["s"]?.attention == nil)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (outcome.replayed || outcome.answered ? [] : ["Glass"]))
    }

    @Test(arguments: [(false, false), (true, false), (false, true)], [false, true])
    func aLateHostedCodexPermissionSoundsOnlyWhileLive(
        outcome: (replayed: Bool, answered: Bool), replayedStart: Bool
    ) async throws {
        var rig = Rig()
        try rig.restart([])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s", agent: "codex", ts: 10, extra: prompted.1))
        if replayedStart {
            try rig.replayLate("PreToolUse", at: 29, workerAsks("w1"))
        }
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 30, extra: workerAsks("w1")),
                         replay: outcome.replayed)
        try #require(rig.store.sessions["s"]?.hasOnlyCodexWorkerPermissions == true)
        if outcome.answered {
            rig.store.ingest(agentEnvelope("PostToolUse", session: "s", agent: "codex", ts: 31, extra: workerAsks("w1")))
            try #require(rig.store.sessions["s"]?.attention == nil)
        }

        await rig.drainSoundQueue()
        #expect(rig.played == (replayedStart || outcome.replayed || outcome.answered ? [] : ["Ping"]))
    }

    enum LatePermissionRoute: CaseIterable { case legacy, replayedLegacyTool, detached, liveTool, replayedTool }

    @Test(arguments: LatePermissionRoute.allCases, [(false, false), (true, false), (false, true)])
    func aLateLegacyOrDetachedCodexPermissionSoundsOnlyWhileLive(
        route: LatePermissionRoute, outcome: (replayed: Bool, answered: Bool)
    ) async throws {
        var rig = Rig()
        try rig.restart([])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let worker = "20202020-2020-2020-2020-202020202020"
        let detached = route != .legacy && route != .replayedLegacyTool
        let row = detached ? worker : "s"
        let request = detached ? workerAsks(worker) : asked(question: false, byPath: true)
        if !detached {
            deliverEarly("UserPromptSubmit", prompted.1, at: 10, to: rig)
            if route == .replayedLegacyTool {
                try rig.replayLate("PreToolUse", at: 29, request)
            }
        } else if route == .liveTool || route == .replayedTool {
            rig.store.ingest(agentEnvelope("PreToolUse", session: "s", agent: "codex", ts: 29, extra: request),
                             replay: route == .replayedTool)
            try #require(rig.store.sessions[worker] == nil)
        }

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: 30, extra: request),
                         replay: outcome.replayed)
        try #require(rig.store.sessions[row]?.attention?.isPermission == true)
        if detached {
            try #require(rig.store.sessions["s"] == nil)
        } else {
            try #require(rig.store.sessions[row]?.attentionFrom == codexWorkerThread)
        }
        if outcome.answered {
            deliverEarly("PostToolUse", request, at: 31, to: rig)
            try #require(rig.store.sessions[row]?.attention == nil)
        }

        await rig.drainSoundQueue()
        let replayedTool = route == .replayedTool || route == .replayedLegacyTool
        #expect(rig.played == (outcome.replayed || outcome.answered || replayedTool ? [] : ["Ping"]))
    }

    @Test func aLateDirectClaudePermissionIsVisibleButSilentOnARestoredRow() async throws {
        var rig = Rig()
        try rig.restart([started, prompted], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.phase == .working)

        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "claude", ts: 50, extra: askBash))

        try #require(rig.store.sessions["s"]?.attention?.isPermission == true)
        #expect(rig.store.sessions["s"]?.attentionFrom == nil)
        await rig.drainSoundQueue()
        #expect(rig.played.isEmpty)
    }

    @Test(arguments: [false, true])
    func aLiveRequestStampedBeforeTheSpoolWasReadStaysSilentInARestoredSession(question: Bool) async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        deliverEarly("PermissionRequest", asked(question: question, byPath: false), at: 50, to: rig)

        try #require(rig.store.sessions["s"]?.phase == .attention)
        await expectSilence(rig)

        rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        await rig.drainSoundQueue()
        #expect(rig.played == ["Ping"])
    }

    @Test(arguments: ["codex", "claude", "claude-subagent"])
    func aLatePrewatchPromptDoesNotMuteANewPrompt(route: String) async throws {
        var rig = Rig()
        let agent = route == "codex" ? "codex" : "claude"
        try rig.restart([started, prompted], agent: agent)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try rig.replayLate([("PreToolUse", ["tool_name": "Read", "tool_use_id": "read"])], agent: agent)
        try #require(rig.store.sessions["s"]?.phase == .working)

        var early = askQuestion
        early["tool_use_id"] = "early"
        if route == "claude-subagent" { early["agent_id"] = "a1" }
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: agent, ts: 50, extra: early))

        try #require(rig.store.sessions["s"]?.questionRequests.count == 1)
        await expectSilence(rig)

        var fresh = early
        fresh["tool_use_id"] = "fresh"
        if route == "claude-subagent" { fresh["agent_id"] = "a2" }
        rig.send("PermissionRequest", agent: agent, fresh)

        try #require(rig.store.sessions["s"]?.questionRequests.count == 2)
        await rig.drainSoundQueue()
        #expect(rig.played == (agent == "codex" ? ["Ping"] : ["Glass"]))
    }

    @Test func aLatePrewatchPromptStaysQuietAfterTheRestoredRowGoesLive() async throws {
        var rig = Rig()
        var restored = askQuestion
        restored["tool_use_id"] = "restored"
        try rig.restart([started, ("PermissionRequest", restored)], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(rig.store.sessions["s"]?.questionRequests.count == 1)
        rig.send("PreToolUse", agent: "claude", ["tool_name": "Read", "tool_use_id": "read"])

        var early = askQuestion.merging(sub("a1")) { _, worker in worker }
        early["tool_use_id"] = "early"
        rig.store.ingest(agentEnvelope("PermissionRequest", session: "s", agent: "claude", ts: 50, extra: early))
        try #require(rig.store.sessions["s"]?.questionRequests.count == 2)
        await expectSilence(rig)

        var fresh = askQuestion.merging(sub("a2")) { _, worker in worker }
        fresh["tool_use_id"] = "fresh"
        rig.send("PermissionRequest", agent: "claude", fresh)
        try #require(rig.store.sessions["s"]?.questionRequests.count == 3)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
    }

    @Test(arguments: [false, true])
    func aLateClaudePromptStaysQuietWhenTheLiveRowHasReplayedEvents(replayFirst: Bool) async throws {
        var rig = Rig()
        try rig.restart([], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        let store = rig.store
        var first = askBash.merging(sub("first")) { _, worker in worker }
        first["tool_use_id"] = "first"
        var early = askBash.merging(sub("early")) { _, worker in worker }
        early["tool_use_id"] = "early"
        store.ingest(agentEnvelope("UserPromptSubmit", session: "s", ts: 10, extra: prompted.1))
        if replayFirst {
            try rig.replayLate("PermissionRequest", at: 20, first, agent: "claude")
            try #require(store.sessions["s"]?.attentionFrom == "first")
        }
        let read = ["tool_name": "Read", "tool_use_id": "read"]
        store.ingest(agentEnvelope("PreToolUse", session: "s", ts: 21, extra: read))
        store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 30, extra: early))

        try #require(store.sessions["s"]?.trackedBriefRequests.count == (replayFirst ? 2 : 1))
        #expect(store.sessions["s"]?.attentionFrom == "early")
        await rig.drainSoundQueue()
        #expect(rig.played == (replayFirst ? [] : ["Glass"]))

        if replayFirst {
            rig.later()
            var fresh = askBash.merging(sub("fresh")) { _, worker in worker }
            fresh["tool_use_id"] = "fresh"
            store.ingest(agentEnvelope("PermissionRequest", session: "s", ts: 101, extra: fresh))
            try #require(store.sessions["s"]?.trackedBriefRequests.count == 3)
            await rig.drainSoundQueue()
            #expect(rig.played == ["Glass"])
        }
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
        await expectSilence(rig)
        rig.store.clock = { at(1000) }

        switch way {
        case "hook": rig.send("PostToolUse", request)
        case "bellhop":
            rig.store.permissionAnswered(sessionID: "s", agentID: "a1", transcriptPath: nil, tool: "Bash")
        default: expire(rig, at: 10_000)
        }

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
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
            await rig.drainSoundQueue()
            _ = try await published(to: phone)  // the phone keeps only the newest alert not yet sent
        }
        rig.later()
        phone.scheduler.advance(by: 3_600)  // past the phone's repeat limit, so a second alert would go out

        expire(rig, at: 10_000)

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == (heard ? ["Sosumi", "Ping"] : ["Ping", "Sosumi"]))
        let told = ["Codex hit an error", "Codex needs you"]
        #expect(try await published(to: phone) == (heard ? told : told.reversed()))
    }

    @Test func expiryUncoveringAFailureFromBeforeTheRestartIsSilent() async throws {
        var rig = Rig()
        try rig.restart([started, failedTurn, ("PermissionRequest", workerAsks("w2"))])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", agent: "codex", workerQuestion("w1"))
        await rig.drainSoundQueue()
        rig.controller.set(.collapsed, opener: .click)

        expire(rig, at: 10_000)

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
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
        await rig.drainSoundQueue()
        #expect(rig.played == (timedOut ? ["Sosumi"] : []))
        #expect(rig.controller.ui.mode == (timedOut ? .peek : .collapsed))
        if timedOut { #expect(rig.controller.ui.peekID == "s") }
        #expect(try await published(to: phone) == (timedOut ? ["Codex hit an error"] : []))
    }

    /// The question's worker goes quiet while another still waits: the row turns to the failure without a
    /// change of phase.
    @Test func expiringTheQuestionOverAnotherWorkersPermissionTellsTheFailure() async throws {
        var rig = Rig()
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", agent: "codex")
        rig.deliver("Q")
        rig.deliver("F")
        rig.deliver("PermissionRequest", at: 1_200, workerAsks("w2"))
        await rig.drainSoundQueue()
        try #require(!rig.played.contains("Sosumi"))
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        expire(rig, at: 1_900)

        try #require(rig.store.sessions["s"]?.isFailedBehindWorkerPermission == true)
        await rig.drainSoundQueue()
        #expect(rig.played.last == "Sosumi")
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    /// A path-only worker's event takes its own way into the row.
    @Test func aPathOnlyWorkersRequestThatOnlyTheSpoolToldOfIsSilent() async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }

        try rig.replayLate([("PermissionRequest", asked(question: true, byPath: true))])

        try #require(rig.store.sessions["s"]?.phase == .attention)
        await expectSilence(rig)
    }

    @Test func aReplayedFailureIsNotTimedByAnEarlierOneThatWasHeard() async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        deliverEarly("StopFailure", failedTurn.1, at: 50, to: rig)
        await rig.drainSoundQueue()
        try #require(rig.played == ["Sosumi"])
        deliverEarly("UserPromptSubmit", ["prompt": "again", "turn_id": "turn2"], at: 60, to: rig)

        try rig.replayLate("StopFailure", at: 70, ["turn_id": "turn2", "error": "rate limited"])

        let row = try #require(rig.store.sessions["s"])
        try #require(row.phase == .error && row.hasReplayedFailure)
        #expect(row.peekAlertSince == at(70))
    }

    /// The failure is stamped before the spool was read, but it arrived live and only the request hides it.
    @Test func aHiddenLiveFailureIsNotMadeOldByAReplayThatFollows() async throws {
        var rig = Rig()
        try rig.restart([started, prompted])
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        deliverEarly("PermissionRequest", workerQuestion("w1"), at: 60, to: rig)
        deliverEarly("StopFailure", failedTurn.1, at: 50, to: rig)
        try rig.replayLate([("SessionStart", ["source": "compact"])])
        try #require(rig.store.sessions["s"]?.phase == .attention)
        await expectSilence(rig)

        rig.send("PostToolUse", agent: "codex", workerQuestion("w1"))

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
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

    /// With phone approval on, "needs you" may still be queued when the worker's request is answered.
    @Test(arguments: [(true, false, false, false), (true, true, false, false), (false, true, false, false),
                      (true, true, true, false), (false, true, true, false), (true, true, true, true),
                      (true, true, false, true), (false, true, false, true)])
    func aQueuedPhoneAlertIsDroppedWhenItsAnswerUncoversAKnownFailure(
        outcome: (restored: Bool, acrossRoots: Bool, permission: Bool, anotherPermissionOpen: Bool)
    ) async throws {
        let phone = try ApprovalRig(approval: ["codex": true], start: false)
        var rig = Rig(phone: phone.notifications)
        let told = outcome.restored ? [] : ["Codex hit an error"]
        if outcome.restored {
            try rig.restart([started, failedTurn])
        } else {
            rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            rig.send("SessionStart", agent: "codex")
            rig.send("StopFailure", agent: "codex", failedTurn.1)
        }
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        try #require(try await published(to: phone) == told)
        if outcome.acrossRoots { rig.send("SessionStart", session: "b", agent: "codex") }
        let request = outcome.permission ? workerAsks("w1") : workerQuestion("w1")
        rig.send("PermissionRequest", agent: "codex", request)
        if outcome.anotherPermissionOpen {
            rig.send("PermissionRequest", agent: "codex", workerAsks("w2"))
        }
        let waiting = try #require(rig.store.sessions["s"])
        try #require(waiting.phase == .attention)
        #expect(waiting.phaseForDisplay == (outcome.permission ? .error : .attention))
        try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })
        await rig.drainSoundQueue()
        let sounded = rig.played
        rig.later()

        rig.send("PostToolUse", session: outcome.acrossRoots ? "b" : "s", agent: "codex", request)

        let row = try #require(rig.store.sessions["s"])
        #expect(row.phase == (outcome.anotherPermissionOpen ? .attention : .error))
        #expect(row.phaseForDisplay == .error && row.hasKnownFailure)
        #expect(row.waitingSubagentIDs == (outcome.anotherPermissionOpen ? ["w2"] : []))
        await rig.drainSoundQueue()
        #expect(rig.played == sounded)
        #expect(phone.scheduler.sleeperCount == (outcome.anotherPermissionOpen ? 1 : 0))
        phone.scheduler.advance(by: 3_600)
        #expect(try await published(to: phone) == told + (outcome.anotherPermissionOpen ? ["Codex needs you"] : []))
    }

    @Test(arguments: [false, true])
    func aCrossHostAnswerCancelsPendingPhoneAttentionOnlyWhenTheWaitEnds(questionStillOpen: Bool) async throws {
        let phone = try ApprovalRig(approval: ["codex": true], start: false)
        var rig = Rig(phone: phone.notifications)
        rig.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("SessionStart", session: "b", agent: "codex")
        rig.send("UserPromptSubmit", agent: "codex", ["prompt": "go"])
        let question = workerQuestion("w1")
        rig.send("PermissionRequest", agent: "codex", question)
        if questionStillOpen {
            rig.send("PermissionRequest", agent: "codex", workerQuestion("w2"))
        }
        try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })

        rig.send("PostToolUse", session: "b", agent: "codex", question)

        #expect(rig.store.sessions["s"]?.phaseForDisplay == (questionStillOpen ? .attention : .working))
        #expect(phone.scheduler.sleeperCount == (questionStillOpen ? 1 : 0))
        phone.scheduler.advance(by: PhoneNotifications.approvalGrace)
        #expect(try await published(to: phone) == (questionStillOpen ? ["Codex needs you"] : []))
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
    func anOvertakenNewRequestInARestoredSessionIsAnnounced(agent: String) async throws {
        var rig = Rig()
        try rig.restart([prompted], agent: agent)
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("UserPromptSubmit", agent: agent, prompted.1)
        try rig.replayLate([unrelatedCall(agent)], agent: agent)
        await expectSilence(rig)

        try overtaken("PermissionRequest", agent == "claude" ? subagentAsks(agent) : askQuestion,
                      agent: agent, in: rig)

        await rig.drainSoundQueue()
        #expect(rig.played == [agent == "claude" ? "Glass" : "Ping"])
        #expect(rig.controller.ui.mode == .peek && rig.controller.ui.peekID == "s")
    }

    @Test func anOvertakenAnswerOfARestoredRequestIsNotReported() async throws {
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
        await expectSilence(rig)
    }

    /// The last subagent's end finishes the turn, with nothing asked since the restart.
    @Test func anOvertakenSubagentStopThatFinishesARestoredTurnIsSilent() async throws {
        var rig = Rig()
        try rig.restart([("SubagentStart", inside("a1"))], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("UserPromptSubmit", prompted.1)
        try rig.replayLate([("Stop", snapshot(["a1"]))], agent: "claude")
        try #require(rig.store.sessions["s"]?.phase == .working)

        try overtaken("SubagentStop", sub("a1"), agent: "claude", in: rig)

        try #require(rig.store.sessions["s"]?.phase == .yourTurn)
        await expectSilence(rig)
    }

    /// The question's phone alert is still queued, so reporting the answer drops it.
    @Test func anOvertakenAnswerThatUncoversARestoredFailureDoesNotAnnounceIt() async throws {
        let phone = try ApprovalRig(start: false)
        var rig = Rig(phone: phone.notifications)
        try rig.restart([failedTurn], agent: "claude")
        defer { try? FileManager.default.removeItem(at: rig.store.codexHome) }
        rig.send("PermissionRequest", subagentAsks("claude"))
        await rig.drainSoundQueue()
        try #require(await approvalEventually { phone.scheduler.sleeperCount == 1 })
        try rig.replayLate([unrelatedCall("claude")], agent: "claude")
        try #require(rig.played == ["Glass"])
        rig.controller.set(.collapsed, opener: .click)
        rig.later()

        try overtaken("PostToolUse", subagentAsks("claude"), agent: "claude", in: rig)
        phone.scheduler.advance(by: PhoneNotifications.approvalGrace)

        try #require(rig.store.sessions["s"]?.phase == .error)
        await rig.drainSoundQueue()
        #expect(rig.played == ["Glass"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(try await published(to: phone) == [])
    }
}
