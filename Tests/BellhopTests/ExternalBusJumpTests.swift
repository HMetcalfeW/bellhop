import AppKit
import BellhopSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

private let codexThreadExact = "01a2478b-af54-78d1-930f-225066fef282"
private let codexThreadOther = "01a24772-3cca-7430-b3cb-afd748a331de"
private let codexThreadCreated = CodexTerminals.creationTime(ofThread: codexThreadExact)!

private func makeDirectHookEnvelope(
    eventName: String = "SessionStart",
    sessionID: String,
    agent: String = "claude",
    pid: Int32 = 4100,
    startedExact: ProcessTree.KernelStartTime = ProcessTree.KernelStartTime(tvSec: 1_700_000_100, tvUsec: 456_789),
    pidOverridden: Any? = false,
    synthetic: Any? = nil,
    tty: Any? = "ttys011",
    env: Any? = ["TERM_PROGRAM": "Apple_Terminal"],
    cwd: String = "/tmp/worktrees/feature-a",
    ts: Double = 10,
    includeExactStart: Bool = true,
    startedDoubleOverride: Any? = nil,
    extraEvent: [String: Any] = [:]
) -> [String: Any] {
    var ev: [String: Any] = [
        "session_id": sessionID,
        "hook_event_name": eventName,
        "cwd": cwd,
    ]
    for (k, v) in extraEvent { ev[k] = v }

    var out: [String: Any] = [
        "v": 1,
        "agent": agent,
        "pid": Int(pid),
        "ts": t0.timeIntervalSince1970 + ts,
        "event": ev,
    ]
    if let pidOverridden { out["pid_overridden"] = pidOverridden }
    if let synthetic { out["synthetic"] = synthetic }
    if let tty { out["tty"] = tty }
    if let env { out["env"] = env }
    if let startedDoubleOverride {
        out["pid_started"] = startedDoubleOverride
    } else if includeExactStart {
        out["pid_started"] = startedExact.secondsSince1970
    }
    if includeExactStart {
        out["pid_started_sec"] = NSNumber(value: startedExact.tvSec)
        out["pid_started_usec"] = NSNumber(value: startedExact.tvUsec)
    }
    return out
}

private func makeExternalNotice(
    id: String = "gh:repo:99:pr:42",
    eventID: String = "dm:event-1",
    kind: ExternalNoticeKind = .readyToMerge,
    urgency: ExternalNoticeUrgency = .attention,
    title: String = "PR #42 ready to merge",
    detail: String = "Checks green",
    worktree: String = "/tmp/worktrees/feature-a",
    url: String = "https://github.com/acme/widgets/pull/42",
    expiresAtUnix: Int64 = 1_700_010_000,
    reconcile: Bool = false
) -> ExternalNotice {
    ExternalNotice(
        id: id,
        eventID: eventID,
        kind: kind,
        urgency: urgency,
        title: title,
        detail: detail,
        worktree: worktree,
        url: url,
        expiresAtUnix: expiresAtUnix,
        reconcile: reconcile
    )
}

// MARK: - 1. ProcessTree.KernelStartTime & Zombie Rejection

@Suite struct ProcessIdentityStartTimeTests {
    @Test func kernelStartTimePreservesExactMicrosecondIdentity() {
        let a = ProcessTree.KernelStartTime(tvSec: 1_700_000_000, tvUsec: 123_456)
        let b = ProcessTree.KernelStartTime(tvSec: 1_700_000_000, tvUsec: 123_457)
        #expect(a != b)
        #expect(Set([a, b]).count == 2)

        let raw = timeval(tv_sec: 1_700_000_000, tv_usec: 123_456)
        #expect(ProcessTree.KernelStartTime(raw) == a)
        #expect(abs(a.secondsSince1970 - 1_700_000_000.123456) < 1e-9)
    }

    @Test func kernelStartTimeApproximationHandlesRolloverAndNonFiniteDates() {
        let nearCarry = Date(timeIntervalSince1970: 1_700_000_000.9999999)
        let approx = ProcessTree.KernelStartTime(approximating: nearCarry)
        #expect(approx == ProcessTree.KernelStartTime(tvSec: 1_700_000_001, tvUsec: 0))

        let nanApprox = ProcessTree.KernelStartTime(approximating: Date(timeIntervalSince1970: .nan))
        #expect(nanApprox == ProcessTree.KernelStartTime(tvSec: 0, tvUsec: 0))
    }

    @Test func kernelStartTimeRejectsZombieAndNonPositiveProcesses() {
        var live = kinfo_proc()
        live.kp_proc.p_pid = 555
        live.kp_proc.p_stat = CChar(SRUN)
        live.kp_proc.p_starttime = timeval(tv_sec: 1_700_123_456, tv_usec: 789_012)
        #expect(ProcessTree.kernelStartTime(of: live) == ProcessTree.KernelStartTime(tvSec: 1_700_123_456, tvUsec: 789_012))

        var zombie = live
        zombie.kp_proc.p_stat = CChar(SZOMB)
        #expect(ProcessTree.kernelStartTime(of: zombie) == nil)

        var zeroPID = live
        zeroPID.kp_proc.p_pid = 0
        #expect(ProcessTree.kernelStartTime(of: zeroPID) == nil)

        var negativePID = live
        negativePID.kp_proc.p_pid = -4
        #expect(ProcessTree.kernelStartTime(of: negativePID) == nil)
    }

    @Test func liveSelfEntryMatchesStartTimeAndInvalidPIDsReturnNil() throws {
        let selfPID = getpid()
        let entry = try #require(ProcessTree.entry(of: selfPID))
        let start = try #require(ProcessTree.startTime(of: selfPID))
        #expect(entry.pid == selfPID)
        #expect(entry.startedExact == start)
        #expect(entry.startedExact.tvSec > 0)
        #expect((0..<1_000_000).contains(entry.startedExact.tvUsec))

        #expect(ProcessTree.entry(of: 0) == nil)
        #expect(ProcessTree.entry(of: -1) == nil)
        #expect(ProcessTree.startTime(of: 0) == nil)
        #expect(ProcessTree.startTime(of: -1) == nil)
        #expect(ProcessTree.startTime(of: Int32.max) == nil)
    }
}

// MARK: - 2. CodexTerminals Exact Microsecond Identity & Strict Proof

@Suite struct CodexTerminalsExactIdentityTests {
    @Test func subSecondPIDReuseDistinguishesIdentitiesAndCarriesTerminalIdentity() {
        let t1 = ProcessTree.KernelStartTime(tvSec: 1_700_000_500, tvUsec: 100_001)
        let t2 = ProcessTree.KernelStartTime(tvSec: 1_700_000_500, tvUsec: 100_002)

        let id1 = CodexTerminals.Identity(pid: 888, startedExact: t1)
        let id2 = CodexTerminals.Identity(pid: 888, startedExact: t2)
        #expect(id1 != id2)

        let oldProc = CodexTerminals.Proc(
            pid: 888,
            tty: "ttys004",
            started: t1.date,
            argv: ["codex", "resume", codexThreadExact],
            cwd: "/tmp/worktrees/feature-a",
            startedExact: t1
        )
        let reusedProc = CodexTerminals.Proc(
            pid: 888,
            tty: "ttys004",
            started: t2.date,
            argv: ["codex", "resume", codexThreadExact],
            cwd: "/tmp/worktrees/feature-a",
            startedExact: t2
        )

        // When the older lifetime moved on, a sub-second PID-reused process with a new tv_usec is distinct.
        let hints = CodexTerminals.JumpHints(movedOn: [id1])
        let blockedOld = CodexTerminals.proofMatch(
            threadID: codexThreadExact,
            hints: hints,
            sources: codexProcessFixture([oldProc])
        )
        #expect(blockedOld == .ambiguous(1))

        let matchedReused = CodexTerminals.proofMatch(
            threadID: codexThreadExact,
            hints: hints,
            sources: codexProcessFixture([reusedProc])
        )
        guard case .found(let terminal, let evidence) = matchedReused else {
            Issue.record("expected exact proof match for new process lifetime, got \(matchedReused)")
            return
        }
        #expect(evidence == .exact)
        #expect(terminal.identity == id2)
    }

    @Test func proofMatchRejectsWindowAndLoneHeuristicsThatJumpMatchAccepts() {
        var session = AgentSession(id: codexThreadExact, at: t0)
        session.agent = "codex"
        session.cwd = "/tmp/worktrees/feature-a"
        session.originator = "codex-tui"

        // Start-window candidate (no thread ID in argv, no rollout open).
        let windowTUI = CodexTerminals.Proc(
            pid: 901,
            tty: "ttys002",
            started: codexThreadCreated.addingTimeInterval(-2),
            argv: ["codex"],
            cwd: "/tmp/worktrees/feature-a"
        )
        let otherOldTUI = CodexTerminals.Proc(
            pid: 902,
            tty: "ttys003",
            started: codexThreadCreated.addingTimeInterval(-3600),
            argv: ["codex"],
            cwd: "/tmp/worktrees/feature-a"
        )
        #expect(CodexTerminals.jumpMatch(for: session, sources: codexProcessFixture([windowTUI, otherOldTUI]))
            != .missing)
        #expect(CodexTerminals.proofMatch(threadID: codexThreadExact,
                                          sources: codexProcessFixture([windowTUI, otherOldTUI])) == .missing)

        // Lone-TUI-in-directory candidate.
        let loneTUI = CodexTerminals.Proc(
            pid: 903,
            tty: "ttys005",
            started: codexThreadCreated.addingTimeInterval(-7200),
            argv: ["codex"],
            cwd: "/tmp/worktrees/feature-a"
        )
        if case .found(_, let evidence) = CodexTerminals.jumpMatch(for: session, sources: codexProcessFixture([loneTUI])) {
            #expect(evidence == .lone)
        } else {
            Issue.record("expected lone match in jumpMatch")
        }
        #expect(CodexTerminals.proofMatch(threadID: codexThreadExact,
                                          sources: codexProcessFixture([loneTUI])) == .missing)
    }
}

// MARK: - 3. SessionStore TerminalRouteEvidence, Generations & Destination Validation

@Suite struct SessionStoreRouteValidationTests {
    init() { _ = TestEnv.support }

    private func makeStore() -> SessionStore {
        SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
    }

    @Test func populatesHookDirectRouteEvidenceAndNeverMergesStaleEnv() throws {
        let store = makeStore()
        let start1 = ProcessTree.KernelStartTime(tvSec: 1_700_000_100, tvUsec: 111_222)
        store.ingest(makeDirectHookEnvelope(
            sessionID: "s1",
            pid: 501,
            startedExact: start1,
            tty: "ttys001",
            env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "9"],
            ts: 1
        ))
        let first = try #require(store.sessions["s1"]?.routeEvidence)
        #expect(first == TerminalRouteEvidence(
            pid: 501,
            startedExact: start1,
            tty: "ttys001",
            env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "9"],
            provenance: .hookDirect
        ))

        // Second envelope omits env (or sends empty env): Session.env keeps old keys for legacy display,
        // while TerminalRouteEvidence.env is bound atomically to the new envelope's own snapshot.
        store.ingest(makeDirectHookEnvelope(
            eventName: "Stop",
            sessionID: "s1",
            pid: 501,
            startedExact: start1,
            tty: "ttys001",
            env: [:],
            ts: 2
        ))
        let second = try #require(store.sessions["s1"]?.routeEvidence)
        #expect(second.env.isEmpty)
        #expect(store.sessions["s1"]?.env["WEZTERM_PANE"] == "9")
    }

    @Test func rejectsSyntheticOverriddenMalformedAndHeadlessDaemonEnvelopes() {
        let store = makeStore()
        let validStart = ProcessTree.KernelStartTime(tvSec: 1_700_000_200, tvUsec: 333_444)

        store.ingest(makeDirectHookEnvelope(sessionID: "syn", synthetic: true))
        #expect(store.sessions["syn"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "ovr", pidOverridden: true))
        #expect(store.sessions["ovr"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "omitted-ovr", pidOverridden: nil))
        #expect(store.sessions["omitted-ovr"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "numeric-ovr", pidOverridden: NSNumber(value: 0)))
        #expect(store.sessions["numeric-ovr"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "string-ovr", pidOverridden: "false"))
        #expect(store.sessions["string-ovr"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "no-exact", includeExactStart: false))
        #expect(store.sessions["no-exact"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(sessionID: "bad-pid", pid: 0, startedExact: validStart))
        #expect(store.sessions["bad-pid"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(
            sessionID: "bad-usec",
            startedExact: ProcessTree.KernelStartTime(tvSec: 1_700_000_200, tvUsec: 1_000_000)
        ))
        #expect(store.sessions["bad-usec"]?.routeEvidence == nil)

        store.ingest(makeDirectHookEnvelope(
            sessionID: "mismatch-double",
            startedExact: validStart,
            startedDoubleOverride: validStart.secondsSince1970 + 2.0
        ))
        #expect(store.sessions["mismatch-double"]?.routeEvidence == nil)

        // Shared Codex daemon reports no controlling TTY -> never `.hookDirect`.
        store.ingest(makeDirectHookEnvelope(sessionID: "codex-daemon", agent: "codex", tty: ""))
        #expect(store.sessions["codex-daemon"]?.routeEvidence == nil)

        // An unverified update clears existing `.hookDirect` evidence.
        store.ingest(makeDirectHookEnvelope(sessionID: "downgraded", startedExact: validStart, ts: 1))
        #expect(store.sessions["downgraded"]?.routeEvidence?.provenance == .hookDirect)
        store.ingest(makeDirectHookEnvelope(eventName: "Stop", sessionID: "downgraded", pidOverridden: true, ts: 2))
        #expect(store.sessions["downgraded"]?.routeEvidence == nil)
    }

    @Test func lifecycleGenerationAndRoutingRevisionTrackMutationsAccurately() {
        let store = makeStore()
        #expect(store.lifecycleGeneration == 0)
        #expect(store.routingRevision == 0)

        let start = ProcessTree.KernelStartTime(tvSec: 1_700_000_300, tvUsec: 500)
        store.ingest(makeDirectHookEnvelope(sessionID: "s1", pid: 610, startedExact: start, tty: "ttys001", ts: 1))
        let lifeAfterAdd = store.lifecycleGeneration
        let routeAfterAdd = store.routingRevision(for: "s1")
        #expect(lifeAfterAdd == 1)
        #expect(routeAfterAdd != nil)

        // Same-route phase transition leaves lifecycleGeneration and routingRevision unchanged.
        store.ingest(makeDirectHookEnvelope(eventName: "Stop", sessionID: "s1", pid: 610, startedExact: start, tty: "ttys001", ts: 2))
        #expect(store.lifecycleGeneration == lifeAfterAdd)
        #expect(store.routingRevision(for: "s1") == routeAfterAdd)

        // Changing terminal route bumps routingRevision without bumping lifecycleGeneration.
        store.ingest(makeDirectHookEnvelope(eventName: "PreToolUse", sessionID: "s1", pid: 610, startedExact: start, tty: "ttys009", ts: 3))
        #expect(store.lifecycleGeneration == lifeAfterAdd)
        let routeAfterTTYChange = store.routingRevision(for: "s1")
        #expect(routeAfterTTYChange != routeAfterAdd)

        // Non-compact SessionStart bumps both lifecycleGeneration and routingRevision.
        store.ingest(makeDirectHookEnvelope(eventName: "SessionStart", sessionID: "s1", pid: 610, startedExact: start, tty: "ttys009", ts: 4))
        #expect(store.lifecycleGeneration == lifeAfterAdd + 1)
        #expect(store.routingRevision(for: "s1") != routeAfterTTYChange)

        let lifeBeforeRemove = store.lifecycleGeneration
        store.remove("s1")
        #expect(store.lifecycleGeneration == lifeBeforeRemove + 1)
        #expect(store.routingRevision(for: "s1") == nil)
    }

    @Test func isResolvedDestinationValidEnforcesExactStartLivenessAndCodexOwnership() {
        let store = makeStore()
        let exactStart = ProcessTree.KernelStartTime(tvSec: 1_700_000_400, tvUsec: 222_333)
        var liveTable: [Int32: ProcessTree.KernelStartTime] = [777: exactStart]
        store.exactProcessStartLookup = { liveTable[$0] }

        store.ingest(makeDirectHookEnvelope(sessionID: "claude-1", pid: 777, startedExact: exactStart, tty: "ttys002", ts: 1))
        let lifeGen = store.lifecycleGeneration
        let routeRev = store.routingRevision(for: "claude-1")

        #expect(store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: exactStart,
            codexTerminal: nil,
            expectedLifecycleGeneration: lifeGen,
            expectedRoutingRevision: routeRev
        ))

        // Nil start time rejected.
        #expect(!store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: nil,
            codexTerminal: nil
        ))

        // Sub-second PID reuse (tv_usec differs by 1) rejected.
        liveTable[777] = ProcessTree.KernelStartTime(tvSec: 1_700_000_400, tvUsec: 222_334)
        #expect(!store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: exactStart,
            codexTerminal: nil
        ))

        // Zombie or exited process (`nil` lookup) rejected.
        liveTable[777] = nil
        #expect(!store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: exactStart,
            codexTerminal: nil
        ))

        // Restore live process, then test generation/revision mismatch rejection.
        liveTable[777] = exactStart
        #expect(!store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: exactStart,
            codexTerminal: nil,
            expectedLifecycleGeneration: lifeGen + 1,
            expectedRoutingRevision: routeRev
        ))
        #expect(!store.isResolvedDestinationValid(
            for: "claude-1",
            resolvedPID: 777,
            resolvedStart: exactStart,
            codexTerminal: nil,
            expectedLifecycleGeneration: lifeGen,
            expectedRoutingRevision: (routeRev ?? 0) + 1
        ))

        // Codex TUI validation and VS Code validation.
        let codexStart = ProcessTree.KernelStartTime(tvSec: 1_700_000_500, tvUsec: 999_001)
        liveTable[910] = codexStart
        store.ingest(makeDirectHookEnvelope(
            sessionID: codexThreadExact,
            agent: "codex",
            pid: 1000,
            tty: "",
            ts: 2
        ))
        let codexIdentity = CodexTerminals.Identity(pid: 910, startedExact: codexStart)
        let codexTerm = CodexTerminals.Terminal(
            pid: 910,
            tty: "ttys008",
            bundle: "com.apple.Terminal",
            env: [:],
            identity: codexIdentity
        )
        #expect(store.isResolvedDestinationValid(
            for: codexThreadExact,
            resolvedPID: 910,
            resolvedStart: codexStart,
            codexTerminal: codexTerm
        ))

        // Sub-second PID reuse on Codex TUI rejected.
        liveTable[910] = ProcessTree.KernelStartTime(tvSec: 1_700_000_500, tvUsec: 999_002)
        #expect(!store.isResolvedDestinationValid(
            for: codexThreadExact,
            resolvedPID: 910,
            resolvedStart: codexStart,
            codexTerminal: codexTerm
        ))

        // VS Code Codex session validates without a terminal PID.
        store.detailsLookup = { _, id, _ in
            id == "vscode-thread" ? .init(originator: "codex_vscode") : nil
        }
        store.ingest(makeDirectHookEnvelope(sessionID: "vscode-thread", agent: "codex", pid: 1000, tty: "", ts: 3))
        #expect(store.sessions["vscode-thread"]?.origin == .vscode)
        #expect(store.isResolvedDestinationValid(
            for: "vscode-thread",
            resolvedPID: nil,
            resolvedStart: nil,
            codexTerminal: nil
        ))
    }
}

// MARK: - 4. Jumper Strict Mode (`allowAppOnlyFallback: false`) Across All 5 Paths

@Suite struct JumperStrictExternalModeTests {
    private let routeStart = ProcessTree.KernelStartTime(tvSec: 1_700_001_000, tvUsec: 42_000)

    private func verifiedClaudeSession(
        id: String = "claude-strict",
        tty: String? = "ttys004",
        env: [String: String]
    ) -> AgentSession {
        var s = AgentSession(id: id, at: t0)
        s.agent = "claude"
        s.cwd = "/tmp/worktrees/feature-a"
        s.pid = 4321
        s.tty = tty
        s.env = env
        s.routeEvidence = TerminalRouteEvidence(
            pid: 4321,
            startedExact: routeStart,
            tty: tty,
            env: env,
            provenance: .hookDirect
        )
        return s
    }

    @Test func path1TmuxFocusesBeforeRaisingHostAndNeverActivatesAppOnFailure() {
        let tmuxBin = Jumper.tmuxPaths[0]
        let session = verifiedClaudeSession(
            tty: "ttys004",
            env: [
                "TERM_PROGRAM": "Apple_Terminal",
                "TMUX": "/tmp/tmux-501/default,123,0",
                "TMUX_PANE": "%3",
            ]
        )

        // Failure case: first tmux command (`switch-client`) exits non-zero -> short-circuits immediately
        // without running `select-window` or `select-pane`, and raises zero host apps.
        let failRec = JumpRecorder()
        failRec.executables = [tmuxBin]
        var failResult: StrictJumpResult?
        Jumper.jumpStrict(to: session, io: failRec.io) { failResult = $0 }
        #expect(failRec.apps.isEmpty, "host app must not raise before tmux focus succeeds")
        #expect(failRec.runs.count == 1 && failRec.runs[0].exe == tmuxBin)
        #expect(failRec.runs[0].args.suffix(3) == ["switch-client", "-t", "%3"])
        failRec.finishRun(0, code: 1)
        #expect(failRec.runs.count == 1, "strict tmux focus must stop on the first failing tmux subcommand")
        #expect(failResult == .unavailable(.paneUnavailable))
        #expect(failRec.apps.isEmpty)

        // Interactive non-strict jump continues across remaining tmux subcommands when `switch-client` fails.
        let interactiveRec = JumpRecorder()
        interactiveRec.executables = [tmuxBin]
        Jumper.jump(to: session, allowAppOnlyFallback: true, io: interactiveRec.io) { _ in }
        #expect(interactiveRec.runs.count == 1)
        interactiveRec.finishRun(0, code: 1)
        #expect(interactiveRec.runs.count == 2)
        interactiveRec.finishRun(1, code: 0)
        #expect(interactiveRec.runs.count == 3)
        interactiveRec.finishRun(2, code: 0)

        // Missing tmux binary -> immediate `.paneUnavailable` with zero app activation.
        let missingBinRec = JumpRecorder()
        var missingResult: StrictJumpResult?
        Jumper.jumpStrict(to: session, io: missingBinRec.io) { missingResult = $0 }
        #expect(missingResult == .unavailable(.paneUnavailable))
        #expect(missingBinRec.untouched)

        // Success case: all 3 tmux commands exit 0 -> THEN raises Terminal.app -> `.activated`.
        let okRec = JumpRecorder()
        okRec.executables = [tmuxBin]
        var okResult: StrictJumpResult?
        Jumper.jumpStrict(to: session, io: okRec.io) { okResult = $0 }
        #expect(okRec.apps.isEmpty)
        okRec.finishRun(0, code: 0)
        #expect(okRec.apps.isEmpty)
        okRec.finishRun(1, code: 0)
        #expect(okRec.apps.isEmpty)
        okRec.finishRun(2, code: 0)
        #expect(okRec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(okResult == .activated)
    }

    @Test func path2WezTermAndKittyRequirePaneVarBinaryAndZeroExitBeforeRaisingApp() {
        let wezBin = Jumper.weztermPaths[0]
        let kittyBin = Jumper.kittyPaths[0]

        // Missing pane variable -> zero CLI runs, zero app activations.
        let missingPaneSession = verifiedClaudeSession(env: ["TERM_PROGRAM": "WezTerm"])
        let missingPaneRec = JumpRecorder()
        missingPaneRec.executables = [wezBin]
        var missingPaneResult: StrictJumpResult?
        Jumper.jumpStrict(to: missingPaneSession, io: missingPaneRec.io) { missingPaneResult = $0 }
        #expect(missingPaneResult == .unavailable(.paneUnavailable))
        #expect(missingPaneRec.untouched)

        // Missing binary -> zero app activations.
        let wezSession = verifiedClaudeSession(env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "12"])
        let missingBinRec = JumpRecorder()
        var missingBinResult: StrictJumpResult?
        Jumper.jumpStrict(to: wezSession, io: missingBinRec.io) { missingBinResult = $0 }
        #expect(missingBinResult == .unavailable(.paneUnavailable))
        #expect(missingBinRec.untouched)

        // CLI failure (e.g. kitty remote control disabled) -> zero app activations.
        let kittySession = verifiedClaudeSession(env: ["__CFBundleIdentifier": "net.kovidgoyal.kitty", "KITTY_WINDOW_ID": "5"])
        let failCLIRec = JumpRecorder()
        failCLIRec.executables = [kittyBin]
        var failCLIResult: StrictJumpResult?
        Jumper.jumpStrict(to: kittySession, io: failCLIRec.io) { failCLIResult = $0 }
        #expect(failCLIRec.apps.isEmpty)
        #expect(failCLIRec.runs.count == 1 && failCLIRec.runs[0].exe == kittyBin)
        failCLIRec.finishRun(0, code: 1)
        #expect(failCLIResult == .unavailable(.paneUnavailable))
        #expect(failCLIRec.apps.isEmpty)

        // CLI exit 0 -> raises host app only after CLI succeeded -> `.activated`.
        let okRec = JumpRecorder()
        okRec.executables = [wezBin]
        var okResult: StrictJumpResult?
        Jumper.jumpStrict(to: wezSession, io: okRec.io) { okResult = $0 }
        #expect(okRec.apps.isEmpty)
        okRec.finishRun(0, code: 0)
        #expect(okRec.apps.map(\.bundle) == ["com.github.wez.wezterm"])
        #expect(okResult == .activated)
    }

    @Test func path3MissingTTYOutsideTmuxReturnsTabUnavailableWithZeroAppActivation() {
        for term in ["Apple_Terminal", "iTerm.app"] {
            let session = verifiedClaudeSession(tty: nil, env: ["TERM_PROGRAM": term])
            let rec = JumpRecorder()
            var result: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: rec.io) { result = $0 }
            #expect(result == .unavailable(.tabUnavailable))
            #expect(rec.untouched)
        }
    }

    @Test func path4UnsupportedOrUnknownHostBundleReturnsTabUnavailableWithZeroAppActivation() {
        let tmuxBin = Jumper.tmuxPaths[0]

        for env in [
            ["TERM_PROGRAM": "ghostty"],
            ["TERM_PROGRAM": "WarpTerminal"],
            [:],
        ] {
            let session = verifiedClaudeSession(tty: "ttys004", env: env)
            let rec = JumpRecorder()
            var result: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: rec.io) { result = $0 }
            #expect(result == .unavailable(.tabUnavailable))
            #expect(rec.untouched)
        }

        // Claude in TMUX with unknown/unsupported host bundle (`TERM_PROGRAM=tmux` or `ghostty` and no `__CFBundleIdentifier`)
        // returns `.unavailable(.tabUnavailable)` immediately with zero tmux commands and zero app activations.
        for termProgram in ["tmux", "ghostty", ""] {
            var env: [String: String] = [
                "TMUX": "/tmp/tmux-501/default,123,0",
                "TMUX_PANE": "%4",
            ]
            if !termProgram.isEmpty { env["TERM_PROGRAM"] = termProgram }
            let session = verifiedClaudeSession(tty: "ttys004", env: env)
            let rec = JumpRecorder()
            rec.executables = [tmuxBin]
            var result: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: rec.io) { result = $0 }
            #expect(result == .unavailable(.tabUnavailable))
            #expect(rec.untouched, "unsupported or unknown host bundle in TMUX must not run tmux or open apps")
        }

        // Codex CLI with `found.bundle == nil` and empty/unknown `TERM_PROGRAM` (outside TMUX and inside TMUX)
        // never fabricates `com.apple.Terminal` and runs zero tmux commands and zero app activations.
        var codexSession = AgentSession(id: codexThreadExact, at: t0)
        codexSession.agent = "codex"
        codexSession.cwd = "/tmp/worktrees/feature-a"
        codexSession.originator = "codex-tui"
        let tuiStart = ProcessTree.KernelStartTime(tvSec: 1_700_002_100, tvUsec: 12_345)
        for codexEnv in [
            [:],
            ["TERM_PROGRAM": "unknown-term"],
            ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%8"],
            ["TERM_PROGRAM": "tmux", "TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%8"],
        ] {
            let unbundled = CodexTerminals.Terminal(
                pid: 5600,
                tty: "ttys009",
                bundle: nil,
                env: codexEnv,
                identity: CodexTerminals.Identity(pid: 5600, startedExact: tuiStart)
            )
            let rec = JumpRecorder()
            rec.executables = [tmuxBin]
            var io = rec.io
            io.findCodexByProofHinted = { _, _, done in done(.found(unbundled, evidence: .exact)) }
            var result: StrictJumpResult?
            Jumper.jumpStrict(to: codexSession, io: io) { result = $0 }
            #expect(result == .unavailable(.tabUnavailable))
            #expect(rec.untouched)
        }

        // Positive contrast: Codex CLI in TMUX with a verified GUI host bundle focuses tmux then raises that host app.
        let bundledTmux = CodexTerminals.Terminal(
            pid: 5601,
            tty: "ttys009",
            bundle: "com.apple.Terminal",
            env: ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%8"],
            identity: CodexTerminals.Identity(pid: 5601, startedExact: tuiStart)
        )
        let okCodexRec = JumpRecorder()
        okCodexRec.executables = [tmuxBin]
        var okCodexIO = okCodexRec.io
        okCodexIO.findCodexByProofHinted = { _, _, done in done(.found(bundledTmux, evidence: .exact)) }
        var okCodexResult: StrictJumpResult?
        Jumper.jumpStrict(to: codexSession, io: okCodexIO) { okCodexResult = $0 }
        #expect(okCodexRec.runs.count == 1)
        okCodexRec.finishRun(0, code: 0)
        okCodexRec.finishRun(1, code: 0)
        okCodexRec.finishRun(2, code: 0)
        #expect(okCodexRec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(okCodexResult == .activated)
    }

    @Test func path5AppleScriptDistinguishesPreActivationMissFromPostActivationTimeoutWithoutAppFallback() {
        let termStrict = Jumper.terminalScript("ttys007", allowAppOnlyFallback: false)
        let itermStrict = Jumper.itermScript("ttys007", allowAppOnlyFallback: false)
        #expect(termStrict.contains("is running) then return \"missing\""))
        #expect(termStrict.contains("return \"verified\""))
        #expect(termStrict.contains("return \"unverified\""))
        #expect(itermStrict.contains("is running) then return \"missing\""))
        #expect(itermStrict.contains("return \"verified\""))
        #expect(itermStrict.contains("return \"unverified\""))

        for (term, expectedAppFragment) in [
            ("Apple_Terminal", "Terminal.app"),
            ("iTerm.app", "iTerm2"),
        ] {
            let session = verifiedClaudeSession(tty: "ttys007", env: ["TERM_PROGRAM": term])

            // Pre-activation TTY miss -> `.unavailable(.tabUnavailable)` and 0 `openApp`.
            let missRec = JumpRecorder()
            var missResult: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: missRec.io) { missResult = $0 }
            #expect(missRec.runs.count == 1 && missRec.runs[0].args.last?.contains(expectedAppFragment) == true)
            missRec.finishRun(0, code: 0, output: "missing\n")
            #expect(missResult == .unavailable(.tabUnavailable))
            #expect(missRec.apps.isEmpty)

            // Pre-activation Automation denied (-1743) -> `.unavailable(.automationDenied)` and 0 `openApp`.
            let deniedRec = JumpRecorder()
            var deniedResult: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: deniedRec.io) { deniedResult = $0 }
            deniedRec.finishRun(0, code: 1, output: "execution error: Not authorized (-1743)")
            #expect(deniedResult == .unavailable(.automationDenied))
            #expect(deniedRec.apps.isEmpty)

            // Post-activation verification timeout -> `.postActivationTimeout(.tabVerificationTimedOut)` and 0 Swift `openApp`.
            let timeoutRec = JumpRecorder()
            var timeoutResult: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: timeoutRec.io) { timeoutResult = $0 }
            timeoutRec.finishRun(0, code: 0, output: "unverified\n")
            #expect(timeoutResult == .postActivationTimeout(.tabVerificationTimedOut))
            #expect(timeoutRec.apps.isEmpty)

            // Non-zero or killed/timed-out osascript exit (without -1743) where `activate` may already have run
            // -> `.postActivationTimeout(.tabVerificationTimedOut)`, never `.unavailable(.tabUnavailable)`.
            for (exitCode, errOutput) in [
                (Int32(1), "execution error: AppleEvent timed out. (-1712)"),
                (Int32(15), ""),
                (Int32(-1), ""),
            ] {
                #expect(Jumper.strictScriptOutcome(code: exitCode, output: errOutput) == .postActivationTimeout)
                let errRec = JumpRecorder()
                var errResult: StrictJumpResult?
                Jumper.jumpStrict(to: session, io: errRec.io) { errResult = $0 }
                errRec.finishRun(0, code: exitCode, output: errOutput)
                #expect(errResult == .postActivationTimeout(.tabVerificationTimedOut))
                #expect(errRec.apps.isEmpty)
            }

            // Verified -> `.activated` and 0 extra `openApp`.
            let okRec = JumpRecorder()
            var okResult: StrictJumpResult?
            Jumper.jumpStrict(to: session, io: okRec.io) { okResult = $0 }
            okRec.finishRun(0, code: 0, output: "verified\n")
            #expect(okResult == .activated)
            #expect(okRec.apps.isEmpty)
        }
    }

    @Test func strictCodexRequiresExactProofAndHandlesUnjudgedRules() {
        var cliCodex = AgentSession(id: codexThreadExact, at: t0)
        cliCodex.agent = "codex"
        cliCodex.cwd = "/tmp/worktrees/feature-a"
        cliCodex.originator = "codex-tui"

        let tuiStart = ProcessTree.KernelStartTime(tvSec: 1_700_002_000, tvUsec: 55_000)
        let exactTerminal = CodexTerminals.Terminal(
            pid: 5500,
            tty: "ttys006",
            bundle: "com.apple.Terminal",
            env: [:],
            identity: CodexTerminals.Identity(pid: 5500, startedExact: tuiStart)
        )

        // Reject `.window` and `.lone` evidence in strict mode even if returned by a proof hook.
        for nonExact in [CodexTerminals.JumpEvidence.window, .lone] {
            let rec = JumpRecorder()
            var io = rec.io
            io.findCodexByProof = { _, done in done(.found(exactTerminal, evidence: nonExact)) }
            var result: StrictJumpResult?
            Jumper.jumpStrict(to: cliCodex, io: io) { result = $0 }
            #expect(result == .unavailable(.codexTabNotFound))
            #expect(rec.untouched)
        }

        // Reject `.unjudged` when neither `.vscode` nor `.hookDirect`.
        let unjudgedRec = JumpRecorder()
        var unjudgedIO = unjudgedRec.io
        unjudgedIO.findCodexByProof = { _, done in done(.unjudged) }
        var unjudgedResult: StrictJumpResult?
        Jumper.jumpStrict(to: cliCodex, io: unjudgedIO) { unjudgedResult = $0 }
        #expect(unjudgedResult == .unavailable(.codexNoTerminal))
        #expect(unjudgedRec.untouched)

        // Allow `.vscode` Codex session via strict VS Code URL route.
        var vscode = AgentSession(id: codexThreadExact, at: t0)
        vscode.agent = "codex"
        vscode.cwd = "/tmp/worktrees/feature-a"
        vscode.originator = "codex_vscode"
        let vsRec = JumpRecorder()
        var vsResult: StrictJumpResult?
        Jumper.jumpStrict(to: vscode, io: vsRec.io) { vsResult = $0 }
        #expect(vsRec.urls.count == 1 && vsRec.urls[0].scheme == "vscode")
        vsRec.urlCompletions[0](true)
        #expect(vsRec.urls.count == 2 && vsRec.urls[1].absoluteString == "vscode://openai.chatgpt/local/\(codexThreadExact)")
        vsRec.urlCompletions[1](true)
        #expect(vsResult == .activated)

        // Allow `.unjudged` when Codex session carries verified `.hookDirect` route evidence.
        var directCodex = cliCodex
        directCodex.routeEvidence = TerminalRouteEvidence(
            pid: 5501,
            startedExact: tuiStart,
            tty: "ttys008",
            env: ["TERM_PROGRAM": "Apple_Terminal"],
            provenance: .hookDirect
        )
        let directRec = JumpRecorder()
        var directIO = directRec.io
        directIO.findCodexByProof = { _, done in done(.unjudged) }
        var directResult: StrictJumpResult?
        Jumper.jumpStrict(to: directCodex, io: directIO) { directResult = $0 }
        #expect(directRec.runs.count == 1)
        directRec.finishRun(0, code: 0, output: "verified\n")
        #expect(directResult == .activated)
    }

    @Test func asyncInvalidationBeforeDeferredSideEffectAbortsWithZeroAppActivation() {
        let wezBin = Jumper.weztermPaths[0]
        let session = verifiedClaudeSession(env: ["TERM_PROGRAM": "WezTerm", "WEZTERM_PANE": "3"])
        let rec = JumpRecorder()
        rec.executables = [wezBin]
        var stillValid = true
        var results: [StrictJumpResult] = []
        Jumper.jumpStrict(
            to: session,
            isStillValid: { stillValid },
            io: rec.io
        ) { results.append($0) }

        #expect(rec.runs.count == 1)
        #expect(rec.apps.isEmpty)
        stillValid = false
        rec.finishRun(0, code: 0)
        #expect(results == [.invalidated])
        #expect(rec.apps.isEmpty, "invalidation after pane CLI must block host app activation")
    }
}

// MARK: - 5. IslandController Approval-Isolated External Jump, PeekSubject, ScrollRegion & Keyboard

@MainActor
private final class ExternalControllerRig {
    private final class MutableUnixClock: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Int64 = 1_700_000_000
        var value: Int64 {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private let unixClock = MutableUnixClock()
    let store: SessionStore
    let externalStore: ExternalNoticeStore
    let controller: IslandController
    let recorder = JumpRecorder()
    let soundOutput = RecordingOutput()
    let soundClock = Clock()
    var handBacks: [String] = []
    var openedPRs: [URL] = []
    var approvalBlocking: (String?) -> Bool = { _ in false }
    var currentUnix: Int64 {
        get { unixClock.value }
        set { unixClock.value = newValue }
    }
    var currentDate = Date(timeIntervalSince1970: 1_700_000_000)
    var livePIDs: [Int32: ProcessTree.KernelStartTime] = [:]

    init() {
        _ = TestEnv.support
        let clockBox = unixClock
        store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        externalStore = ExternalNoticeStore(
            now: { clockBox.value },
            scheduleFlush: { _, fire in fire(); return {} },
            deliverMain: { work in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { work() }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { work() }
                    }
                }
            },
            resolveWorktree: { ($0 as NSString).resolvingSymlinksInPath }
        )
        controller = IslandController(
            store: store,
            history: HistoryStore(preview: []),
            externalStore: externalStore,
            codexHooks: fakeCodexHooks(),
            taskUsage: tempTaskUsage()
        )
        store.exactProcessStartLookup = { [weak self] pid in self?.livePIDs[pid] }
        controller.jumpIO = recorder.io
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.scheduleClose = { _, _ in }
        controller.wallClock = { [unowned self] in self.currentDate }
        controller.isApprovalBlockingExternalNavigation = { [unowned self] sessionID in
            self.approvalBlocking(sessionID)
        }
        controller.openPullRequest = { [unowned self] url in
            self.openedPRs.append(url)
        }
        controller.approvals = LocalApprovals(
            requests: { [] },
            decide: { _, _ in false },
            handBack: { [unowned self] sessionID in
                self.handBacks.append(sessionID)
            }
        )
        let tones = ["Glass", "Tink", "Basso", "Ping", "Pop", "Sosumi", "Submarine", "Bottle", "Funk", "Hero"]
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic",
                                                    url: soundToneRoot(tones.map { "\($0).aiff" }))])
        let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                          legacySound: { nil })
        controller.soundStore = settings
        controller.soundLibrary = library
        let sClock = soundClock
        controller.sounds = SoundPlayer(store: settings, library: library, output: soundOutput, now: { sClock.t })
        controller.connectStore()
        _ = externalStore.activate()
        controller.set(.expanded, opener: .click)
    }

    @discardableResult
    func putSnapshot(source: String = "doorman", _ notices: [ExternalNotice]) -> ExternalWireAck {
        externalStore.applySnapshot(source: source, notices: notices, generation: externalStore.currentListenerGeneration)
    }

    func renderedTarget(_ action: ExternalNoticeAction) -> IslandTarget {
        let notice = externalStore.activeNoticesSnapshot().first { $0.source == action.source && $0.id == action.id }
        if case .open = action, let notice {
            return SignalReceipt(notice).open(to: SignalDestination(notice))
        }
        return .externalNotice(action, receivedOrder: notice?.receivedOrder)
    }

    func hasExpandedDetail(_ id: String) -> Bool {
        controller.ui.expandedExternalDetails.contains { $0.key == ExternalNoticeKey(source: "doorman", id: id) }
    }

    func addDirectClaudeSession(
        _ id: String,
        pid: Int32 = 7100,
        start: ProcessTree.KernelStartTime = ProcessTree.KernelStartTime(tvSec: 1_700_000_100, tvUsec: 777),
        tty: String = "ttys004",
        env: [String: String] = ["TERM_PROGRAM": "Apple_Terminal"],
        cwd: String = "/tmp/worktrees/feature-a",
        ts: Double = 1
    ) {
        livePIDs[pid] = start
        store.ingest(makeDirectHookEnvelope(
            sessionID: id,
            agent: "claude",
            pid: pid,
            startedExact: start,
            tty: tty,
            env: env,
            cwd: cwd,
            ts: ts
        ))
    }

    func addCodexSession(
        _ id: String = codexThreadExact,
        cwd: String = "/tmp/worktrees/feature-a",
        ts: Double = 1
    ) {
        store.ingest(makeDirectHookEnvelope(
            sessionID: id,
            agent: "codex",
            pid: 9900,
            tty: "",
            env: [:],
            cwd: cwd,
            ts: ts
        ))
    }
}

@MainActor
@Suite struct SignalListTests {
    @Test func oneNewSignalAndTwoMarksStayIndependentOfSessionActivity() throws {
        let rig = ExternalControllerRig()
        let ui = rig.controller.ui
        rig.store.clock = { t0 }
        let marked = makeExternalNotice(id: "marked", worktree: "", reconcile: true)
        let quiet = makeExternalNotice(id: "quiet", kind: .info, urgency: .done, worktree: "", reconcile: true)
        let closed = makeExternalNotice(id: "closed", kind: .closed, urgency: .done, worktree: "", reconcile: true)
        let initial = [marked, quiet, closed]
        #expect(rig.putSnapshot(initial) == .snapshotOK(accepted: 3))
        ui.returnBrief.sample(isAway: true, store: rig.store, external: rig.externalStore)
        rig.currentUnix += 12 * 60
        let new = makeExternalNotice(id: "new", kind: .changesRequested, worktree: "", reconcile: true)
        #expect(rig.putSnapshot(initial + [new]) == .snapshotOK(accepted: 4))
        ui.returnBrief.sample(isAway: false, store: rig.store, external: rig.externalStore)

        func projection() -> PinnedSignals {
            PinnedSignals.make(ui, snapshot: rig.externalStore.activeSnapshot())
        }
        let before = projection()
        ui.returnBrief.presentOnOpen()
        let snapshot = rig.externalStore.activeSnapshot()
        let brief = ReturnBriefPresentation.make(ui, store: rig.store, snapshot: snapshot)
        let briefSignal = try #require(brief.rows.first)
        let newPin = try #require(before.pinned.first { $0.signal.receipt.key.id == new.id })
        let first = try #require(before.pinned.first { $0.signal.receipt.key.id == marked.id })
        #expect(briefSignal.target == .returnBriefSignal(newPin.signal.receipt))
        #expect(before.count == 4 && before.indicatorCount == 2)
        #expect(first.signal.showsMark == true)
        #expect(HistoryRow.relative(try #require(first.date),
                                    now: Date(timeIntervalSince1970: Double(rig.currentUnix))) == "12m ago")
        #expect(briefSignal.date == Date(timeIntervalSince1970: Double(rig.currentUnix)))
        #expect(before.pinned.filter { $0.signal.showsMark }.map { $0.signal.receipt.key.id } == [marked.id, new.id])

        ui.returnBrief.sample(isAway: true, store: rig.store, external: rig.externalStore)
        rig.store.ingest(agentEnvelope("Stop", session: "finished", agent: "claude", ts: 1))
        rig.store.ingest(agentEnvelope("PreToolUse", session: "asking", agent: "claude", ts: 2, extra: [
            "tool_name": "AskUserQuestion", "tool_use_id": "question-1",
            "tool_input": ["questions": [["question": "Which folder?"]]],
        ]))
        ui.returnBrief.sample(isAway: false, store: rig.store, external: rig.externalStore)
        let after = projection()
        ui.returnBrief.presentOnOpen()
        let secondBrief = ReturnBriefPresentation.make(ui, store: rig.store, snapshot: snapshot)
        #expect(secondBrief.rows.map(\.kind) == [.completed])
        #expect(secondBrief.question?.text == "Which folder?")
        #expect(after.indicatorCount == 2)
        #expect(after.pinned.count == 4)
        #expect(after.shownPinned.count == 3)
        #expect(after.disclosureLabel == "Show 1 more")
        #expect(StatusItemContent.make(rig.store.ordered, now: t0, signalCount: after.indicatorCount).signalCount == 2)
    }

    @Test(arguments: [
        ("https://github.com/acme/widgets/pull/42", "", "GitHub · acme/widgets PR #42", true),
        ("https://github.com/acme/widgets/issues/42", "", "GitHub · acme/widgets issue #42", true),
        ("https://github.com/acme/widgets/pull/42?open=1", "", "No destination available", false),
        ("https://another.example/acme/widgets/pull/42", "relative", "No destination available", false),
        ("", "", "No destination available", false),
        ("", "/tmp/worktrees/feature-a", "Worktree session, if available", true),
        ("https://github.com/acme/widgets/pull/42", "/tmp/worktrees/feature-a",
         "Worktree session or GitHub · acme/widgets PR #42", true),
    ])
    func detailShowsOnlySupportedDestinations(url: String, worktree: String, label: String, canOpen: Bool) {
        let notice = makeExternalNotice(kind: .policyBlocked, urgency: .error, worktree: worktree, url: url)
        let stored = StoredExternalNotice(source: "doorman", notice: notice, receivedOrder: 15)
        let signal = PinnedSignals.Signal(stored, detailOpen: true)
        let row = PinnedSignals.Row(title: notice.title, detail: notice.detail, date: stored.receivedAt,
                                    signal: signal, destinationUnavailable: false)
        #expect(signal.source == "Doorman")
        #expect(signal.reason == "Blocked by policy")
        #expect(signal.destination == label)
        #expect(row.targets.contains(signal.openTarget) == canOpen)
        #expect(row.targets.contains(signal.receipt.dismiss))
    }

    @Test func keyboardCanInspectDismissAndOpenTheExactReceipt() throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        #expect(rig.putSnapshot(source: "ci", [notice]) == .snapshotOK(accepted: 1))
        let detail = rig.renderedTarget(.toggleDetail(source: "doorman", id: notice.id))
        let open = rig.renderedTarget(.open(source: "doorman", id: notice.id))
        let dismiss = rig.renderedTarget(.dismiss(source: "doorman", id: notice.id))
        let ciDetail = rig.renderedTarget(.toggleDetail(source: "ci", id: notice.id))
        controller.perform(.openSignals)
        #expect(controller.keyRows().filter(\.isSignalTarget) == [detail, ciDetail])
        controller.ui.hovered = detail
        controller.ui.keyHighlighted = true
        controller.handle(.activate)
        #expect(controller.keyRows().filter(\.isSignalTarget) == [detail, open, dismiss, ciDetail])
        #expect(rig.openedPRs.isEmpty)
        controller.handle(.tab(1))
        #expect(controller.ui.hovered == open)
        controller.handle(.tab(1))
        #expect(controller.ui.hovered == dismiss)
        controller.handle(.activate)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.source) == ["ci"])
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 0))
        controller.perform(open)
        #expect(rig.openedPRs.isEmpty)

        controller.ui.hovered = ciDetail
        controller.ui.keyHighlighted = true
        controller.handle(.space)
        controller.handle(.tab(1))
        controller.handle(.activate)
        #expect(rig.openedPRs == [try #require(notice.parsedURL)])
        #expect(rig.handBacks.isEmpty)
    }

    @Test(arguments: [false, true])
    func changingTheDestinationOfTheSameReceiptInvalidatesOpen(changeWorktree: Bool) throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        rig.addDirectClaudeSession("original", cwd: "/tmp/worktrees/feature-a")
        rig.addDirectClaudeSession("replacement", pid: 7101, cwd: "/tmp/worktrees/feature-b")
        let original = makeExternalNotice(reconcile: true)
        #expect(rig.putSnapshot([original]) == .snapshotOK(accepted: 1))
        controller.perform(.openSignals)
        let detail = rig.renderedTarget(.toggleDetail(source: "doorman", id: original.id))
        controller.perform(detail)
        let oldOpen = rig.renderedTarget(.open(source: "doorman", id: original.id))
        #expect(controller.keyRows().contains(oldOpen))

        var proof: (() -> Bool)?
        var finish: ((StrictJumpResult) -> Void)?
        var attemptedSessions: [String] = []
        controller.runExternalStrictJump = { session, valid, _, done in
            attemptedSessions.append(session.id)
            proof = valid
            finish = done
        }
        controller.perform(oldOpen)
        #expect(proof?() == true)
        controller.ui.hovered = oldOpen
        controller.ui.keyHighlighted = true

        let changed = makeExternalNotice(
            worktree: changeWorktree ? "/tmp/worktrees/feature-b" : original.worktree,
            url: changeWorktree ? original.url : "https://github.com/acme/widgets/pull/43",
            reconcile: true
        )
        #expect(rig.putSnapshot([changed]) == .snapshotOK(accepted: 1))
        let newOpen = rig.renderedTarget(.open(source: "doorman", id: original.id))
        #expect(oldOpen.externalNoticeOrder == newOpen.externalNoticeOrder)
        #expect(!oldOpen.isSameRow(as: newOpen))
        #expect(controller.keyRows().contains(newOpen))
        #expect(controller.ui.hovered == nil)
        #expect(proof?() == false)
        let completeFirst = try #require(finish)
        completeFirst(.unavailable(.tabUnavailable))
        controller.perform(oldOpen)
        #expect(attemptedSessions == ["original"])
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.handBacks.isEmpty)

        controller.perform(newOpen)
        #expect(attemptedSessions == ["original", changeWorktree ? "replacement" : "original"])
        #expect(proof?() == true)
        let completeSecond = try #require(finish)
        completeSecond(.unavailable(.tabUnavailable))
        #expect(rig.openedPRs == [try #require(changed.parsedURL)])
    }

    @Test(arguments: ["", "https://ghe.example/acme/widgets/pull/42"])
    func openKeepsWorktreeDetailsVisibleWhenNoSessionOrAllowedURLIsAvailable(url: String) throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let notice = makeExternalNotice(url: url, reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let detail = rig.renderedTarget(.toggleDetail(source: "doorman", id: notice.id))
        controller.perform(.openSignals)
        controller.perform(detail)
        let open = rig.renderedTarget(.open(source: "doorman", id: notice.id))
        #expect(controller.keyRows().contains(open))
        controller.perform(open)
        let projection = PinnedSignals.make(controller.ui, snapshot: rig.externalStore.activeSnapshot())
        let row = try #require(projection.pinned.first)
        #expect(row.destinationUnavailable)
        #expect(row.signal.detailOpen == true)
        #expect(row.targets.contains(open))
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.recorder.untouched)

        controller.perform(detail)
        controller.perform(detail)
        #expect(controller.ui.unavailableSignalDestination == nil)
    }

    @Test func briefWithoutAnAllowedDestinationOpensDetails() throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        controller.ui.returnBrief.sample(isAway: true, store: rig.store, external: rig.externalStore)
        let notice = makeExternalNotice(worktree: "", url: "https://ghe.example/acme/widgets/pull/42", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        controller.ui.returnBrief.sample(isAway: false, store: rig.store, external: rig.externalStore)
        controller.set(.collapsed)
        controller.set(.expanded)
        let stored = try #require(rig.externalStore.activeNoticesSnapshot().first)
        let receipt = SignalReceipt(stored)
        let target = IslandTarget.returnBriefSignal(receipt)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget) == [.dismissReturnBrief, target])
        controller.ui.hovered = target
        controller.ui.keyHighlighted = true
        controller.handle(.activate)
        #expect(controller.ui.destination == .signals)
        #expect(controller.ui.hovered == receipt.toggle)
        let signals = PinnedSignals.make(controller.ui, snapshot: rig.externalStore.activeSnapshot())
        let row = try #require(signals.pinned.first)
        #expect(row.signal.detailOpen)
        #expect(row.signal.destination == "No destination available")
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.recorder.untouched)
        controller.perform(.navigationBack(.signals))
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.hovered == target)
    }

    @Test func disclosureAccessibilityValueTracksTheVisibleDetail() throws {
        let rig = ExternalControllerRig()
        let ui = rig.controller.ui
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        rig.controller.perform(.openSignals)
        func signal() throws -> PinnedSignals.Signal {
            let signals = PinnedSignals.make(ui, snapshot: rig.externalStore.activeSnapshot())
            return try #require(signals.pinned.first).signal
        }
        let toggle = rig.renderedTarget(.toggleDetail(source: "doorman", id: notice.id))
        #expect(try signal().disclosureAccessibilityValue == "Collapsed")
        rig.controller.perform(toggle)
        #expect(try signal().disclosureAccessibilityValue == "Expanded")
        rig.controller.perform(toggle)
        #expect(try signal().disclosureAccessibilityValue == "Collapsed")
    }
}

@MainActor
@Suite struct PinnedSignalsTests {
    @Test func theRootAccessibilityActionRequiresAVisibleSignal() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let action = controller.actionForCurrentPresentation()
        let disclosure = rig.renderedTarget(.toggleDetail(source: "doorman", id: notice.id))
        let dismiss = rig.renderedTarget(.dismiss(source: "doorman", id: notice.id))
        let open = rig.renderedTarget(.open(source: "doorman", id: notice.id))

        action(.openSignals)
        action(disclosure)
        #expect(controller.keyRows().contains(dismiss))
        action(.navigationBack(.signals))
        #expect(controller.ui.destination == .glance)
        action(open)
        action(dismiss)
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == [notice.id])

        action(.openSignals)
        if !controller.keyRows().contains(dismiss) { action(disclosure) }
        #expect(controller.keyRows().contains(dismiss))
        action(dismiss)
        #expect(rig.externalStore.activeNoticesSnapshot().isEmpty)
    }

    @Test func backRestoresFocusToTheHeaderPinButton() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        controller.perform(.openSignals)
        #expect(controller.ui.destination == .signals)
        controller.perform(.navigationBack(.signals))
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.hovered == .openSignals && controller.ui.keyHighlighted)
        #expect(controller.ui.navigationFocus?.focus == .target(.openSignals))
    }

    @Test(arguments: [true, false], [IslandDestination.usage, .macResources])
    func backFromSignalsDetailsSkipsSignalsWhenApprovalIsWaiting(approvalWaiting: Bool, destination: IslandDestination) throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        rig.addDirectClaudeSession("waiting")
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let now = rig.currentDate
        let sample = try #require(LimitWindow(minutes: 300, used: 16, reset: now.timeIntervalSince1970 + 3600))
        controller.taskUsage.showCodex = true
        controller.taskUsage.record(UsageReading(windows: [sample], seenAt: now), for: UsageSource.codex)
        controller.ui.taskUsage = controller.taskUsage

        controller.perform(.openSignals)
        try #require(controller.ui.destination == .signals)
        let opener: IslandTarget = destination == .usage ? .openUsage : .openMacResources
        try #require(controller.keyRows().suffix(2).elementsEqual([.openUsage, .openMacResources]))
        controller.ui.targets = [TargetFrame(target: opener, rect: CGRect(x: 10, y: 100, width: 500, height: 32))]
        controller.perform(opener)
        try #require(controller.ui.destination == destination)

        let request = LocalRequest(
            id: "incoming", agent: "claude", sessionID: "waiting", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp", oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        if approvalWaiting {
            controller.approvals.requests = { [request] }
            controller.approvalsChanged()
            #expect(controller.ui.approval.open?.id == request.id)
            #expect(controller.ui.destination == destination)
        }

        controller.handle(.close)
        if approvalWaiting {
            #expect(controller.ui.destination == .glance)
            #expect(controller.ui.approval.open?.id == request.id && !controller.ui.approval.armed)
            #expect(controller.keyRows().contains(.approvalCard))
            #expect(controller.ui.hovered == nil && !controller.ui.keyHighlighted)
            #expect(controller.ui.navigationFocus?.focus == .heading)
            #expect(rig.handBacks.isEmpty)
        } else {
            #expect(controller.ui.destination == .signals)
            #expect(controller.ui.hovered == opener && controller.ui.keyHighlighted)
            #expect(controller.ui.navigationFocus?.focus == .target(opener))
        }
    }

    @Test(arguments: [true, false])
    func signalsOmitUpdaterActionsAndTheirRowHeight(offerAvailable: Bool) throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let ui = controller.ui
        let phase: UpdatePhase = offerAvailable ? .available(UpdateOffer(version: "1.2.3")) : .failed(.unreachable)
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let update = try #require(StatusNotice.appUpdate(for: phase))
        let updateTarget = IslandTarget.notice(try #require(update.button?.action))
        let socket = StatusNotice.externalSocketFailed(reason: "Unable to open the socket.")
        ui.notices.raise(socket)
        ui.notices.raise(update)

        #expect(controller.keyRows().contains(updateTarget))
        #expect(Metrics.noticesHeight(ui) == 2 * Metrics.statusNoticeHeight)
        controller.perform(.openSignals)
        try #require(ui.destination == .signals)
        #expect(ui.visibleNotices.items == [socket])
        #expect(ui.notices.items == [socket, update])
        #expect(!controller.keyRows().contains(updateTarget))
        #expect(controller.keyRows().contains(.notice(.retryExternalSocket)))
        #expect(Metrics.noticesHeight(ui) == Metrics.statusNoticeHeight)
        controller.perform(.navigationBack(.signals))
        #expect(controller.keyRows().contains(updateTarget))
    }

    @Test func inspectingAnOutcomeHidesAndRejectsTheHeaderPinActionUntilBack() throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        rig.store.clock = { t0 }
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        controller.ui.returnBrief.willSleep(store: rig.store, external: rig.externalStore)
        rig.store.ingest(agentEnvelope("Stop", session: "finished", ts: 1))
        rig.store.clock = { at(601) }
        controller.ui.returnBrief.sample(isAway: false, store: rig.store, external: rig.externalStore)
        controller.set(.collapsed)
        controller.set(.expanded)

        let context = try #require(rig.store.sessionContext(for: "finished"))
        let outcome = IslandTarget.returnBriefSession(id: "finished", context: context)
        #expect(controller.keyRows().contains(.openSignals))
        controller.perform(outcome)
        try #require(controller.ui.briefInspectionShowing)
        #expect(!controller.keyRows().contains(.openSignals))
        controller.perform(.openSignals)
        #expect(controller.ui.briefInspectionShowing)
        controller.perform(.backToReturnBrief)
        #expect(controller.keyRows().contains(.openSignals))
        #expect(controller.ui.hovered == outcome)
    }

    @Test func threePinnedRowsExpandToTheStoreLimitAndEscapeReturnsToThree() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        #expect(controller.keyRows().filter(\.isSignalTarget).isEmpty)

        let notices = (1...12).map { i in
            makeExternalNotice(id: "notice-\(i)", eventID: "notice-event-\(i)", worktree: "", reconcile: true)
        }
        #expect(rig.putSnapshot(Array(notices.prefix(3))) == .snapshotOK(accepted: 3))
        #expect(controller.keyRows().filter(\.isSignalTarget) == [.openSignals])
        controller.perform(.openSignals)
        #expect(controller.keyRows().filter(\.isSignalTarget).count == 3)
        #expect(!controller.keyRows().contains(.signalsDisclosure))
        #expect(rig.putSnapshot(Array(notices.prefix(4))) == .snapshotOK(accepted: 4))
        #expect(controller.keyRows().filter(\.isSignalTarget).last == .signalsDisclosure)

        #expect(rig.putSnapshot(notices) == .snapshotOK(accepted: 12))
        #expect(rig.putSnapshot(source: "ci", notices) == .snapshotOK(accepted: 12))
        #expect(controller.keyRows().filter(\.isExternalNoticeTarget).count == 3)
        controller.perform(.signalsDisclosure)
        #expect(controller.keyRows().filter(\.isExternalNoticeTarget).count == 24)
        controller.handle(.close)
        #expect(controller.ui.mode == .expanded)
        #expect(controller.keyRows().filter(\.isExternalNoticeTarget).count == 3)
    }

    @Test func deletingTheLastCollapsedSignalHighlightsTheRevealedSignal() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        rig.addDirectClaudeSession("live")
        let notices = (1...4).map { i in
            makeExternalNotice(id: "notice-\(i)", eventID: "event-\(i)", worktree: "", reconcile: true)
        }
        #expect(rig.putSnapshot(notices) == .snapshotOK(accepted: 4))
        let third = rig.renderedTarget(.toggleDetail(source: "doorman", id: "notice-3"))
        let fourth = rig.renderedTarget(.toggleDetail(source: "doorman", id: "notice-4"))
        #expect(controller.keyRows().contains(.jump("live")))
        controller.perform(.openSignals)
        #expect(!controller.keyRows().contains(.jump("live")))
        #expect(controller.keyRows().filter(\.isSignalTarget).suffix(2) == [third, .signalsDisclosure])
        #expect(!controller.keyRows().contains(fourth))

        controller.ui.hovered = third
        controller.handle(.remove)
        #expect(controller.ui.hovered == fourth)
        #expect(controller.ui.scrollRequest?.target == fourth)
        #expect(!controller.keyRows().contains(.signalsDisclosure))

        controller.handle(.remove)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["notice-1", "notice-2"])
        #expect(rig.store.sessions["live"] != nil)
    }

    @Test func dismissingTheBriefLeavesTheSignalPinned() throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let presence = SettablePresence()
        controller.returnBriefPresence = presence
        controller.sampleReturnPresence()
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        presence.away = false
        controller.sampleReturnPresence()
        controller.set(.collapsed)
        controller.set(.expanded)

        let stored = try #require(rig.externalStore.activeNoticesSnapshot().first)
        let receipt = SignalReceipt(stored)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget) == [.dismissReturnBrief, .returnBriefSignal(receipt)])
        controller.perform(.dismissReturnBrief)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget).isEmpty)
        #expect(controller.keyRows().filter(\.isSignalTarget) == [.openSignals])
        controller.perform(.openSignals)
        #expect(controller.keyRows().filter(\.isSignalTarget) == [receipt.toggle])
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == [notice.id])
    }

    @Test(arguments: [false, true])
    func workspaceSleepAndWakeBriefIncludesOnlySignalsFromTheAbsence(wasAlreadyAway: Bool) throws {
        let rig = ExternalControllerRig()
        rig.store.clock = { t0 }
        let controller = rig.controller
        let notifications = NotificationCenter()
        let presence = SettablePresence()
        presence.away = wasAlreadyAway
        controller.returnBriefPresence = presence
        let beforeSleep = makeExternalNotice(id: "before-sleep", eventID: "before-sleep", worktree: "", reconcile: true)
        let duringSleep = makeExternalNotice(id: "during-sleep", eventID: "during-sleep", worktree: "", reconcile: true)
        let afterWake = makeExternalNotice(id: "after-wake", eventID: "after-wake", worktree: "", reconcile: true)
        controller.startReturnPresence(notifications: notifications)
        #expect(presence.thresholds == [300])
        #expect(rig.putSnapshot([beforeSleep]) == .snapshotOK(accepted: 1))

        notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(rig.putSnapshot([beforeSleep, duringSleep]) == .snapshotOK(accepted: 2))
        #expect(presence.thresholds == [300])
        #expect(controller.keyRows().filter(\.isReturnBriefTarget).isEmpty)

        presence.away = false
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(presence.thresholds == [300, 300])
        #expect(rig.putSnapshot([beforeSleep, duringSleep, afterWake]) == .snapshotOK(accepted: 3))
        let pinned = rig.externalStore.activeNoticesSnapshot()
        let storedBeforeSleep = try #require(pinned.first { $0.id == beforeSleep.id })
        let storedDuringSleep = try #require(pinned.first { $0.id == duringSleep.id })
        let expected: [IslandTarget] = wasAlreadyAway
            ? [.returnBriefSignal(SignalReceipt(storedDuringSleep)), .returnBriefSignal(SignalReceipt(storedBeforeSleep))]
            : [.returnBriefSignal(SignalReceipt(storedDuringSleep))]
        controller.set(.collapsed)
        controller.set(.expanded)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget) == [.dismissReturnBrief] + expected)
    }

    @Test func expandingSamplesReturnPresenceOnlyAfterMonitoringStarts() {
        let rig = ExternalControllerRig()
        rig.store.clock = { t0 }
        let controller = rig.controller
        let presence = SettablePresence()
        controller.returnBriefPresence = presence
        controller.set(.collapsed)
        controller.set(.expanded)
        #expect(presence.thresholds.isEmpty)
        controller.set(.collapsed)

        let notifications = NotificationCenter()
        controller.startReturnPresence(notifications: notifications)
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        presence.away = false
        #expect(presence.thresholds == [300])
        #expect(controller.ui.returnBrief.presentedDuration == nil)

        controller.set(.expanded)
        #expect(presence.thresholds == [300, 300])
        #expect(controller.keyRows().filter(\.isReturnBriefTarget).count == 2)
        #expect(controller.keyRows().filter(\.isSignalTarget) == [.openSignals])
    }

    @Test func approvalHidesSignalTargetsAndRejectsStaleOpenDetailAndDismiss() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let open = rig.renderedTarget(.open(source: "doorman", id: notice.id))
        let detail = rig.renderedTarget(.toggleDetail(source: "doorman", id: notice.id))
        controller.ui.hovered = open
        controller.ui.keyHighlighted = true
        let request = LocalRequest(
            id: "request", agent: "claude", sessionID: "session", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp",
                                          oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        controller.approvals.requests = { [request] }
        controller.approvalsChanged()
        #expect(controller.ui.approval.open?.id == request.id)
        #expect(controller.ui.hovered == nil)
        #expect(controller.keyRows().filter(\.isSignalTarget).isEmpty)
        controller.perform(open)
        controller.perform(.externalNotice(.toggleDetail(source: "doorman", id: notice.id)))
        controller.perform(.externalNotice(.dismiss(source: "doorman", id: notice.id)))
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.handBacks.isEmpty)
        #expect(controller.ui.expandedExternalDetails.isEmpty)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == [notice.id])
        controller.approvals.requests = { [] }
        controller.approvalsChanged()
        controller.perform(.openSignals)
        controller.perform(detail)
        #expect(controller.keyRows().contains(open))
        controller.perform(open)
        #expect(rig.openedPRs.count == 1)
    }

    @Test func actionableSignalsLightAnOtherwiseIdleNotchAndMenuBar() {
        let rig = ExternalControllerRig()
        let ui = rig.controller.ui
        ui.notch = CGSize(width: 200, height: 32)
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        let passive = makeExternalNotice(id: "passive", eventID: "passive-event", kind: .closed,
                                         urgency: .done, worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice, passive]) == .snapshotOK(accepted: 2))
        let store = rig.externalStore
        let visible = PinnedSignals.make(ui, snapshot: store.activeSnapshot())
        #expect(visible.count == 2)
        #expect(visible.indicatorCount == 1)
        #expect(Metrics.bodySize(.collapsed, ui, [], [], signals: visible).width > ui.notch.width)
        #expect(!StatusItemContent.make([], now: rig.currentDate, signalCount: visible.indicatorCount).isIdle)

        #expect(rig.putSnapshot([passive]) == .snapshotOK(accepted: 1))
        let quiet = PinnedSignals.make(ui, snapshot: store.activeSnapshot())
        #expect(quiet.count == 1)
        #expect(quiet.indicatorCount == 0)
        #expect(Metrics.bodySize(.collapsed, ui, [], [], signals: quiet).width == ui.notch.width)
        #expect(StatusItemContent.make([], now: rig.currentDate, signalCount: quiet.indicatorCount).isIdle)
    }

    @Test func mixedNotchReservesRoomForBothCountsAndTheStatusNotice() {
        let sessions = (1...12).map { i in
            var session = AgentSession(id: "live-\(i)", at: t0)
            session.phase = .working
            return session
        }
        let bell = IslandBellSummary(sessions, localWaiting: [], now: t0)
        let mixed = bell.wingWidth(notice: true, signalCount: 12)
        let withoutNotice = bell.wingWidth(notice: false, signalCount: 12)
        let singleSignal = bell.wingWidth(notice: true, signalCount: 1)
        #expect(mixed == withoutNotice + NoticeMark.diameter + IslandBellSummary.wingSpacing)
        #expect(mixed > singleSignal)
        #expect(withoutNotice > 32)
        #expect(bell.wingWidth(notice: true, updateAvailable: true, signalCount: 12)
                == mixed + UpdateMark.width + IslandBellSummary.wingSpacing)
        let waiting = IslandBellSummary(sessions, localWaiting: ["live-1"], now: t0)
        #expect(waiting.waitingCount == 1 && waiting.status == nil)
        #expect(waiting.wingWidth(notice: true, signalCount: 12) > waiting.wingWidth(notice: true))
    }

    @Test func aWaitingRequestSuppressesTheSignalProjectionBeforeACardIsOpen() {
        let rig = ExternalControllerRig()
        let notice = makeExternalNotice(worktree: "", reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let ui = rig.controller.ui
        #expect(ui.approval.open == nil)
        let snapshot = rig.externalStore.activeSnapshot()
        #expect(PinnedSignals.make(ui, snapshot: snapshot).indicatorCount == 1)
        ui.approval.waiting = ["session"]
        let blocked = PinnedSignals.make(ui, snapshot: snapshot)
        #expect(blocked.targets.isEmpty && blocked.indicatorCount == 0)
    }

    @Test func supersededSignalCannotOpenOrDismissItsReplacement() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let original = makeExternalNotice(id: "same-pr", eventID: "first", worktree: "", reconcile: true)
        #expect(rig.putSnapshot([original]) == .snapshotOK(accepted: 1))
        let oldOpen = rig.renderedTarget(.open(source: "doorman", id: original.id))
        let oldDismiss = rig.renderedTarget(.dismiss(source: "doorman", id: original.id))
        let oldDetail = rig.renderedTarget(.toggleDetail(source: "doorman", id: original.id))
        controller.perform(oldDetail)
        #expect(rig.hasExpandedDetail(original.id))
        let replacement = makeExternalNotice(id: original.id, eventID: "second", worktree: "", reconcile: true)
        #expect(rig.putSnapshot([replacement]) == .snapshotOK(accepted: 1))
        let newOpen = rig.renderedTarget(.open(source: "doorman", id: replacement.id))
        #expect(!oldOpen.isSameRow(as: newOpen))

        controller.ui.hovered = oldOpen
        controller.ui.keyHighlighted = true
        controller.handle(.remove)
        controller.handle(.activate)
        controller.perform(oldOpen)
        controller.perform(oldDismiss)
        controller.perform(oldDetail)
        #expect(rig.openedPRs.isEmpty)
        #expect(!rig.hasExpandedDetail(original.id))
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.eventID) == [replacement.eventID])
        controller.perform(newOpen)
        #expect(rig.openedPRs.count == 1)
    }

    @Test func expiredAwaySignalIsInvisibleAndCannotOpenBeforeHousekeeping() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let presence = SettablePresence()
        controller.returnBriefPresence = presence
        controller.sampleReturnPresence()
        let expires = rig.currentUnix + 90
        let notice = makeExternalNotice(worktree: "", expiresAtUnix: expires, reconcile: true)
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))
        let open = rig.renderedTarget(.open(source: "doorman", id: notice.id))
        presence.away = false
        controller.sampleReturnPresence()
        controller.set(.collapsed)
        controller.set(.expanded)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget).count == 2)

        rig.currentUnix = expires
        #expect(rig.externalStore.metrics.activeCount == 1)
        #expect(controller.keyRows().filter(\.isSignalTarget).isEmpty)
        #expect(controller.keyRows().filter(\.isReturnBriefTarget).isEmpty)
        controller.perform(open)
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.externalStore.metrics.activeCount == 1)
    }

    @Test(arguments: [true, false])
    func staleBriefResultCannotOpenDetailsAfterAnApprovalOrSessionReuse(approvalArrives: Bool) throws {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        let id = "brief-session"
        rig.store.clock = { t0 }
        rig.addDirectClaudeSession(id)
        let presence = SettablePresence()
        controller.returnBriefPresence = presence
        controller.sampleReturnPresence()
        rig.store.ingest(makeDirectHookEnvelope(eventName: "Stop", sessionID: id, pid: 7100,
                                                startedExact: .init(tvSec: 1_700_000_100, tvUsec: 777), ts: 5))
        presence.away = false
        controller.sampleReturnPresence()
        controller.set(.collapsed)
        controller.set(.expanded)

        let context = try #require(rig.store.sessionContext(for: id))
        let target = IslandTarget.returnBriefSession(id: id, context: context)
        try #require(controller.keyRows().contains(target))
        if approvalArrives {
            rig.approvalBlocking = { _ in true }
        } else {
            rig.store.dismiss(id)
            rig.addDirectClaudeSession(id, pid: 7101, ts: 10)
            #expect(rig.store.sessionContext(for: id) != context)
        }
        controller.perform(target)
        #expect(controller.ui.sessionDetails[id] == nil)
        #expect(rig.recorder.untouched)
        #expect(rig.handBacks.isEmpty)
    }
}

@MainActor
@Suite struct ExternalNoticeControllerTests {
    @Test func transientApprovalCancelsAPendingExternalJumpEvenAfterTheCardCloses() throws {
        let rig = ExternalControllerRig()
        rig.addDirectClaudeSession("jump-session")
        let controller = rig.controller
        let notice = makeExternalNotice()
        #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))

        var proof: (() -> Bool)?
        var completion: ((StrictJumpResult) -> Void)?
        controller.runExternalStrictJump = { _, valid, _, done in
            proof = valid
            completion = done
        }
        controller.perform(rig.renderedTarget(.open(source: "doorman", id: notice.id)))
        try #require(proof?() == true)
        let request = LocalRequest(
            id: "transient", agent: "claude", sessionID: "other", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp",
                                          oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        controller.approvals.requests = { [request] }
        controller.approvalsChanged()
        controller.approvals.requests = { [] }
        controller.approvalsChanged()
        #expect(controller.ui.approval.open == nil)
        #expect(proof?() == false)
        completion?(.unavailable(.tabUnavailable))
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.handBacks.isEmpty)
    }

    @Test func pausedLookupInvalidatedByArrivingApprovalProducesZeroHandBackZeroTerminalAndZeroBrowserOpen() {
        for lookupWouldHaveSucceeded in [true, false] {
            let rig = ExternalControllerRig()
            rig.addCodexSession(codexThreadExact, cwd: "/tmp/worktrees/feature-a")
            let tuiStart = ProcessTree.KernelStartTime(tvSec: 1_700_000_050, tvUsec: 321_000)
            rig.livePIDs[8200] = tuiStart

            var pausedProof: ((CodexTerminals.JumpMatch) -> Void)?
            var io = rig.recorder.io
            io.findCodexByProofHinted = { _, _, done in pausedProof = done }
            rig.controller.jumpIO = io

            let notice = makeExternalNotice(
                id: "gh:repo:1:pr:42",
                worktree: "/tmp/worktrees/feature-a",
                url: "https://github.com/acme/widgets/pull/42"
            )
            #expect(rig.putSnapshot([notice]) == .snapshotOK(accepted: 1))

            rig.controller.perform(.externalNotice(.open(source: "doorman", id: notice.id)))
            #expect(rig.controller.hasRunningJump)
            #expect(pausedProof != nil)

            // Approval arrives while async proof lookup is suspended.
            var queriedSessionIDs: [String?] = []
            rig.approvalBlocking = { id in
                queriedSessionIDs.append(id)
                return true
            }

            let match: CodexTerminals.JumpMatch = if lookupWouldHaveSucceeded {
                .found(
                    CodexTerminals.Terminal(
                        pid: 8200,
                        tty: "ttys005",
                        bundle: "com.apple.Terminal",
                        env: [:],
                        identity: CodexTerminals.Identity(pid: 8200, startedExact: tuiStart)
                    ),
                    evidence: .exact
                )
            } else {
                .missing
            }
            pausedProof?(match)

            #expect(!rig.controller.hasRunningJump, "runningJump must release cleanly once on invalidation")
            #expect(rig.handBacks.isEmpty, "external jump must never call approvals.handBack")
            #expect(rig.recorder.untouched, "zero terminal scripts, apps, or URLs may run after approval arrives")
            #expect(rig.openedPRs.isEmpty, "invalidated jump must NOT fall back to opening notice.url")
            #expect(!queriedSessionIDs.isEmpty)
        }
    }

    @Test func pausedLookupInvalidatedByNoticeChangeOrStoreGenerationChangeAbortsCompletely() {
        // Case A: Notice eventID changes mid-lookup.
        do {
            let rig = ExternalControllerRig()
            rig.addCodexSession(codexThreadExact, cwd: "/tmp/worktrees/feature-a")
            var pausedProof: ((CodexTerminals.JumpMatch) -> Void)?
            var io = rig.recorder.io
            io.findCodexByProofHinted = { _, _, done in pausedProof = done }
            rig.controller.jumpIO = io

            let initial = makeExternalNotice(id: "gh:repo:1:pr:10", eventID: "dm:e1",
                                             worktree: "/tmp/worktrees/feature-a",
                                             url: "https://github.com/acme/widgets/pull/10")
            _ = rig.putSnapshot([initial])
            rig.controller.perform(.externalNotice(.open(source: "doorman", id: initial.id)))
            #expect(rig.controller.hasRunningJump)

            // Snapshot updates eventID while lookup is in flight.
            let updated = makeExternalNotice(id: "gh:repo:1:pr:10", eventID: "dm:e2",
                                             worktree: "/tmp/worktrees/feature-a",
                                             url: "https://github.com/acme/widgets/pull/10")
            _ = rig.putSnapshot([updated])
            pausedProof?(.missing)

            #expect(!rig.controller.hasRunningJump)
            #expect(rig.handBacks.isEmpty)
            #expect(rig.recorder.untouched)
            #expect(rig.openedPRs.isEmpty)
        }

        // Case B: Session routingRevision changes mid-lookup.
        do {
            let rig = ExternalControllerRig()
            rig.addCodexSession(codexThreadExact, cwd: "/tmp/worktrees/feature-a")
            var pausedProof: ((CodexTerminals.JumpMatch) -> Void)?
            var io = rig.recorder.io
            io.findCodexByProofHinted = { _, _, done in pausedProof = done }
            rig.controller.jumpIO = io

            let notice = makeExternalNotice(id: "gh:repo:1:pr:11",
                                            worktree: "/tmp/worktrees/feature-a",
                                            url: "https://github.com/acme/widgets/pull/11")
            _ = rig.putSnapshot([notice])
            rig.controller.perform(.externalNotice(.open(source: "doorman", id: notice.id)))
            #expect(rig.controller.hasRunningJump)

            // Session moves to another directory mid-lookup -> bumps routingRevision.
            rig.store.ingest(makeDirectHookEnvelope(
                eventName: "PreToolUse",
                sessionID: codexThreadExact,
                agent: "codex",
                pid: 9900,
                tty: "",
                env: [:],
                cwd: "/tmp/worktrees/other",
                ts: 50
            ))
            pausedProof?(.missing)

            #expect(!rig.controller.hasRunningJump)
            #expect(rig.handBacks.isEmpty)
            #expect(rig.recorder.untouched)
            #expect(rig.openedPRs.isEmpty)
        }
    }

    @Test func singleMatchingVerifiedSessionActivatesExactTerminalWithoutHandBack() {
        let rig = ExternalControllerRig()
        rig.addDirectClaudeSession("s1", cwd: "/tmp/worktrees/feature-a")
        let notice = makeExternalNotice(worktree: "/tmp/worktrees/feature-a")
        _ = rig.putSnapshot([notice])

        rig.controller.perform(.externalNotice(.open(source: "doorman", id: notice.id)))
        #expect(rig.controller.hasRunningJump)
        #expect(rig.recorder.runs.count == 1)
        rig.recorder.finishRun(0, code: 0, output: "verified\n")

        #expect(!rig.controller.hasRunningJump)
        #expect(rig.handBacks.isEmpty)
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func unavailableDestinationFallsBackToValidatedGitHubURLAndRefusesUnsafeURLs() {
        // 0 matching sessions -> opens validated github.com PR URL.
        let zeroMatchRig = ExternalControllerRig()
        let prNotice = makeExternalNotice(
            id: "gh:repo:1:pr:55",
            worktree: "/tmp/worktrees/no-live-session",
            url: "https://github.com/acme/widgets/pull/55"
        )
        _ = zeroMatchRig.putSnapshot([prNotice])
        zeroMatchRig.controller.perform(.externalNotice(.open(source: "doorman", id: prNotice.id)))
        #expect(zeroMatchRig.openedPRs.map(\.absoluteString) == ["https://github.com/acme/widgets/pull/55"])
        #expect(zeroMatchRig.handBacks.isEmpty)
        #expect(zeroMatchRig.recorder.untouched)
        #expect(zeroMatchRig.controller.ui.mode == .collapsed)

        // 1 matching session whose terminal tab is missing -> falls back to validated github.com URL.
        let missingTabRig = ExternalControllerRig()
        missingTabRig.addDirectClaudeSession("s1", cwd: "/tmp/worktrees/feature-a")
        _ = missingTabRig.putSnapshot([makeExternalNotice(
            id: "gh:repo:1:pr:56",
            worktree: "/tmp/worktrees/feature-a",
            url: "https://github.com/acme/widgets/pull/56"
        )])
        missingTabRig.controller.perform(.externalNotice(.open(source: "doorman", id: "gh:repo:1:pr:56")))
        missingTabRig.recorder.finishRun(0, code: 0, output: "missing\n")
        #expect(missingTabRig.openedPRs.map(\.absoluteString) == ["https://github.com/acme/widgets/pull/56"])
        #expect(missingTabRig.recorder.apps.isEmpty)

        // Post-activation verification timeout and non-zero/killed osascript exits (without -1743)
        // do NOT open browser URL on top of an already-activated terminal.
        for (exitCode, scriptOut) in [
            (Int32(0), "unverified\n"),
            (Int32(1), "execution error: AppleEvent timed out. (-1712)"),
            (Int32(15), ""),
        ] {
            let timeoutRig = ExternalControllerRig()
            timeoutRig.addDirectClaudeSession("s1", cwd: "/tmp/worktrees/feature-a")
            _ = timeoutRig.putSnapshot([makeExternalNotice(
                id: "gh:repo:1:pr:57",
                worktree: "/tmp/worktrees/feature-a",
                url: "https://github.com/acme/widgets/pull/57"
            )])
            timeoutRig.controller.perform(.externalNotice(.open(source: "doorman", id: "gh:repo:1:pr:57")))
            timeoutRig.recorder.finishRun(0, code: exitCode, output: scriptOut)
            #expect(timeoutRig.openedPRs.isEmpty)
            #expect(timeoutRig.controller.ui.mode == .collapsed)
        }

        // Adversarial unsafe URLs constructed directly in memory are rejected by GitHubURL.publicPullOrIssue.
        for unsafeURL in [
            "http://github.com/acme/widgets/pull/55",
            "https://ghe.internal.example/acme/widgets/pull/55",
            "https://evil.example/acme/widgets/pull/55",
            "https://github.com/acme/widgets/pull/55?redirect=evil",
            "javascript:alert(1)",
        ] {
            let unsafeRig = ExternalControllerRig()
            _ = unsafeRig.putSnapshot([makeExternalNotice(
                id: "gh:repo:1:pr:99",
                worktree: "",
                url: unsafeURL
            )])
            unsafeRig.controller.perform(.externalNotice(.open(source: "doorman", id: "gh:repo:1:pr:99")))
            #expect(unsafeRig.openedPRs.isEmpty, "must reject unsafe URL: \(unsafeURL)")
        }
    }

    @Test func multiSessionWorktreeWithoutURLHighlightsFirstMatchingRowAndEmptyTargetTogglesDetail() {
        let rig = ExternalControllerRig()
        rig.addDirectClaudeSession("first-session", pid: 7101, cwd: "/tmp/worktrees/shared", ts: 1)
        rig.addDirectClaudeSession("second-session", pid: 7102, cwd: "/tmp/worktrees/shared", ts: 2)

        let multiNotice = makeExternalNotice(
            id: "notice-shared",
            detail: "2 sessions share this worktree",
            worktree: "/tmp/worktrees/shared",
            url: ""
        )
        let emptyNotice = makeExternalNotice(
            id: "notice-empty",
            detail: "Inline build summary",
            worktree: "",
            url: ""
        )
        _ = rig.putSnapshot([multiNotice, emptyNotice])

        rig.controller.perform(.externalNotice(.open(source: "doorman", id: "notice-shared")))
        #expect(rig.openedPRs.isEmpty)
        #expect(rig.recorder.untouched)
        #expect(rig.controller.ui.mode == .expanded)
        #expect(rig.controller.ui.hovered == .jump("first-session"))
        #expect(rig.controller.ui.scrollRequest?.target == .jump("first-session"))

        // Empty-target notice toggles inline detail expansion on open and on explicit toggleDetail.
        #expect(!rig.hasExpandedDetail("notice-empty"))
        rig.controller.perform(.externalNotice(.open(source: "doorman", id: "notice-empty")))
        #expect(rig.hasExpandedDetail("notice-empty"))
        rig.controller.perform(.externalNotice(.toggleDetail(source: "doorman", id: "notice-empty")))
        #expect(!rig.hasExpandedDetail("notice-empty"))
    }

    @Test func customDoubleCompletionReleasesRunningJumpSlotOnlyOnce() {
        let rig = ExternalControllerRig()
        rig.addDirectClaudeSession("s1", cwd: "/tmp/worktrees/feature-a")
        _ = rig.putSnapshot([makeExternalNotice(id: "n1", worktree: "/tmp/worktrees/feature-a", url: "")])

        var capturedCompletion: ((StrictJumpResult) -> Void)?
        rig.controller.runExternalStrictJump = { _, _, _, done in
            capturedCompletion = done
        }
        rig.controller.perform(.externalNotice(.open(source: "doorman", id: "n1")))
        #expect(rig.controller.hasRunningJump)

        capturedCompletion?(.activated)
        #expect(!rig.controller.hasRunningJump)
        // Firing a stale second completion must not crash, toggle state, or corrupt a subsequent jump.
        capturedCompletion?(.unavailable(.tabUnavailable))
        #expect(!rig.controller.hasRunningJump)
        #expect(!rig.hasExpandedDetail("n1"))
    }

    @Test(arguments: ["https://github.com/acme/widgets/pull/202", "", "https://ghe.example/acme/widgets/pull/202"])
    func clickingImmediateUnavailableFallbackCancelsPriorInFlightExternalJump(secondURL: String) {
        for firstLookupWouldHaveMatched in [true, false] {
            let rig = ExternalControllerRig()
            rig.addCodexSession(codexThreadExact, cwd: "/tmp/worktrees/feature-a")
            let tuiStart = ProcessTree.KernelStartTime(tvSec: 1_700_000_050, tvUsec: 321_000)
            rig.livePIDs[8200] = tuiStart

            var pausedProof: ((CodexTerminals.JumpMatch) -> Void)?
            var io = rig.recorder.io
            io.findCodexByProofHinted = { _, _, done in pausedProof = done }
            rig.controller.jumpIO = io

            let noticeA = makeExternalNotice(
                id: "notice-a",
                worktree: "/tmp/worktrees/feature-a",
                url: "https://github.com/acme/widgets/pull/101"
            )
            let noticeB = makeExternalNotice(
                id: "notice-b",
                worktree: "/tmp/worktrees/no-live-session",
                url: secondURL
            )
            _ = rig.putSnapshot([noticeA, noticeB])
            rig.controller.perform(.openSignals)
            rig.controller.perform(rig.renderedTarget(.toggleDetail(source: "doorman", id: noticeB.id)))

            // Click Notice A -> suspends inside async proof lookup.
            rig.controller.perform(.externalNotice(.open(source: "doorman", id: "notice-a")))
            #expect(rig.controller.hasRunningJump)
            #expect(pausedProof != nil)

            let openB = rig.renderedTarget(.open(source: "doorman", id: noticeB.id))
            #expect(rig.controller.keyRows().contains(openB))
            rig.controller.perform(openB)
            let expectedURLs = [noticeB.parsedURL].compactMap { $0 }
            #expect(rig.openedPRs == expectedURLs)
            if expectedURLs.isEmpty {
                #expect(rig.controller.ui.unavailableSignalDestination == openB)
                #expect(rig.hasExpandedDetail(noticeB.id))
            }

            let match: CodexTerminals.JumpMatch = if firstLookupWouldHaveMatched {
                .found(
                    CodexTerminals.Terminal(
                        pid: 8200,
                        tty: "ttys005",
                        bundle: "com.apple.Terminal",
                        env: [:],
                        identity: CodexTerminals.Identity(pid: 8200, startedExact: tuiStart)
                    ),
                    evidence: .exact
                )
            } else {
                .missing
            }
            pausedProof?(match)

            #expect(!rig.controller.hasRunningJump)
            #expect(rig.recorder.untouched, "cancelled Notice A must never activate its terminal")
            #expect(rig.openedPRs == expectedURLs, "cancelled Notice A must never open its fallback URL")
            if expectedURLs.isEmpty {
                #expect(rig.controller.ui.mode == .expanded)
                #expect(rig.controller.ui.unavailableSignalDestination == openB)
            }
        }
    }

    @Test func highlightingMultipleMatchesCancelsPriorInFlightExternalJump() {
        do {
            let rig = ExternalControllerRig()
            rig.addCodexSession(codexThreadExact, cwd: "/tmp/worktrees/feature-a")
            rig.addDirectClaudeSession("shared-1", pid: 7501, cwd: "/tmp/worktrees/shared", ts: 1)
            rig.addDirectClaudeSession("shared-2", pid: 7502, cwd: "/tmp/worktrees/shared", ts: 2)

            var pausedProof: ((CodexTerminals.JumpMatch) -> Void)?
            var io = rig.recorder.io
            io.findCodexByProofHinted = { _, _, done in pausedProof = done }
            rig.controller.jumpIO = io

            let noticeA = makeExternalNotice(
                id: "notice-a",
                worktree: "/tmp/worktrees/feature-a",
                url: "https://github.com/acme/widgets/pull/101"
            )
            let noticeShared = makeExternalNotice(
                id: "notice-shared",
                worktree: "/tmp/worktrees/shared",
                url: ""
            )
            _ = rig.putSnapshot([noticeA, noticeShared])

            rig.controller.perform(.externalNotice(.open(source: "doorman", id: "notice-a")))
            #expect(rig.controller.hasRunningJump)

            rig.controller.perform(.externalNotice(.open(source: "doorman", id: "notice-shared")))
            #expect(rig.controller.ui.hovered == .jump("shared-1"))

            pausedProof?(.missing)
            #expect(!rig.controller.hasRunningJump)
            #expect(rig.openedPRs.isEmpty)
            #expect(rig.recorder.untouched)
        }
    }

    @Test func staleExternalAlertForDismissedOrSupersededEventPlaysZeroSoundsAndPreservesArrivalTimes() {
        let rig = ExternalControllerRig()
        let key = ExternalNoticeKey(source: "doorman", id: "pr:42")

        // Case A: Notice is dismissed before a queued stale `externalAlert` callback runs.
        let t1 = Date(timeIntervalSince1970: 1_700_000_010)
        rig.currentDate = t1
        let firstNotice = makeExternalNotice(id: "pr:42", eventID: "ev-1", kind: .readyToMerge, urgency: .attention)
        _ = rig.putSnapshot([firstNotice])
        #expect(rig.soundOutput.plays.count == 1)
        #expect(rig.controller.externalPeekArrivalTimes[key] == t1)

        rig.controller.dismissExternalNotice(source: "doorman", id: "pr:42")
        #expect(rig.controller.externalPeekArrivalTimes[key] == nil)

        rig.soundClock.t += 30
        rig.currentDate = Date(timeIntervalSince1970: 1_700_000_020)
        let staleDismissedAlert = ExternalAlertEvent(
            source: "doorman",
            notice: firstNotice,
            behavior: firstNotice.behavior!,
            generation: rig.externalStore.currentListenerGeneration
        )
        rig.controller.externalAlert(staleDismissedAlert)
        #expect(rig.soundOutput.plays.count == 1, "stale alert for dismissed notice must play zero sounds")
        #expect(rig.controller.externalPeekArrivalTimes[key] == nil)

        // Case B: Notice is superseded by `ev-2` before a stale `externalAlert` for `ev-1` arrives.
        let t2 = Date(timeIntervalSince1970: 1_700_000_050)
        rig.soundClock.t += 30
        rig.currentDate = t2
        let replacementNotice = makeExternalNotice(id: "pr:42", eventID: "ev-2", kind: .ciFailed, urgency: .error)
        _ = rig.putSnapshot([replacementNotice])
        #expect(rig.soundOutput.plays.count == 2)
        #expect(rig.controller.externalPeekArrivalTimes[key] == t2)

        rig.soundClock.t += 30
        rig.currentDate = Date(timeIntervalSince1970: 1_700_000_099)
        let staleSupersededAlert = ExternalAlertEvent(
            source: "doorman",
            notice: firstNotice,
            behavior: firstNotice.behavior!,
            generation: rig.externalStore.currentListenerGeneration
        )
        rig.controller.externalAlert(staleSupersededAlert)
        #expect(rig.soundOutput.plays.count == 2, "stale alert for superseded eventID must play zero sounds")
        #expect(rig.controller.externalPeekArrivalTimes[key] == t2,
                "stale alert for superseded eventID must not clobber the replacement arrival timestamp")
    }

    @Test func worktreeMatchingUsesPreResolvedOrLexicalPathsWithoutNestedWorktreeLeakage() throws {
        // Pure lexical normalization canonicalizes dot segments, trailing slashes, and macOS /private firmlinks.
        #expect(IslandController.lexicalNormalizeDirectoryPath("/tmp//wt/./sub/../feature-a/") == "/tmp/wt/feature-a")
        #expect(IslandController.lexicalNormalizeDirectoryPath("/private/tmp/wt/feature-a") == "/tmp/wt/feature-a")
        #expect(IslandController.lexicalNormalizeDirectoryPath("/private/var/folders/ab/cd/T/wt") == "/var/folders/ab/cd/T/wt")
        #expect(IslandController.lexicalNormalizeDirectoryPath("/private/other/dir") == "/private/other/dir")
        #expect(IslandController.lexicalNormalizeDirectoryPath("relative/wt") == nil)
        #expect(IslandController.lexicalNormalizeDirectoryPath("/tmp/bad\npath") == nil)

        // Nested child directory without a matching `checkout.path` never matches a parent worktree notice.
        let nestedRig = ExternalControllerRig()
        nestedRig.addDirectClaudeSession("nested-unpopulated", pid: 7301, cwd: "/tmp/worktrees/parent/nested-wt")
        let parentNotice = makeExternalNotice(
            id: "parent-notice",
            worktree: "/tmp/worktrees/parent",
            url: "https://github.com/acme/widgets/pull/88"
        )
        _ = nestedRig.putSnapshot([parentNotice])
        nestedRig.controller.perform(.externalNotice(.open(source: "doorman", id: "parent-notice")))
        #expect(nestedRig.recorder.untouched, "nested directory without matching checkout must not jump")
        #expect(nestedRig.openedPRs.map(\.absoluteString) == ["https://github.com/acme/widgets/pull/88"])

        // Real git worktree subdirectory matches via off-main `session.checkout.path`, while a nested git
        // checkout inside it has its own `checkout.path` and does not match the parent worktree.
        // Also verifies symlinked `notice.worktree` populated via `ExternalNoticeStore.applyWorktreeResolution`.
        let tempBase = TestEnv.temporaryDirectory.appendingPathComponent("bh-extwt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }
        let parentWT = tempBase.appendingPathComponent("real-parent", isDirectory: true)
        let parentSubdir = parentWT.appendingPathComponent("Sources/App", isDirectory: true)
        let nestedWT = parentWT.appendingPathComponent("vendor/nested-repo", isDirectory: true)
        let symlinkWT = tempBase.appendingPathComponent("link-parent")
        try FileManager.default.createDirectory(at: parentWT.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "ref: refs/heads/feat/parent\n".write(
            to: parentWT.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8
        )
        try FileManager.default.createDirectory(at: parentSubdir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedWT.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "ref: refs/heads/feat/nested\n".write(
            to: nestedWT.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(at: symlinkWT, withDestinationURL: parentWT)

        let symlinkRig = ExternalControllerRig()
        symlinkRig.addDirectClaudeSession("nested-checkout", pid: 7302, cwd: nestedWT.path, ts: 1)
        #expect(symlinkRig.store.sessions["nested-checkout"]?.checkout?.path == nestedWT.path)

        let linkNotice = makeExternalNotice(
            id: "symlink-notice",
            worktree: symlinkWT.path,
            url: "https://github.com/acme/widgets/pull/89"
        )
        _ = symlinkRig.putSnapshot([linkNotice])
        let gen = symlinkRig.externalStore.currentListenerGeneration
        let resolvedPath = ExternalNoticeStore.defaultResolveWorktree(symlinkWT.path)
        _ = symlinkRig.externalStore.applyWorktreeResolution(
            source: "doorman",
            id: "symlink-notice",
            originalWorktree: symlinkWT.path,
            resolved: resolvedPath,
            generation: gen
        )

        // Only the nested checkout exists so far -> must NOT match parent worktree!
        symlinkRig.controller.perform(.externalNotice(.open(source: "doorman", id: "symlink-notice")))
        #expect(symlinkRig.recorder.untouched)
        #expect(symlinkRig.openedPRs.map(\.absoluteString) == ["https://github.com/acme/widgets/pull/89"])

        // Add a session in a subdirectory of `parentWT` -> `session.checkout.path == parentWT.path` -> matches and jumps!
        symlinkRig.openedPRs.removeAll()
        symlinkRig.controller.set(.expanded, opener: .click)
        symlinkRig.addDirectClaudeSession("parent-subdir", pid: 7303, cwd: parentSubdir.path, ts: 2)
        #expect(symlinkRig.store.sessions["parent-subdir"]?.checkout?.path == parentWT.path)

        symlinkRig.controller.perform(.externalNotice(.open(source: "doorman", id: "symlink-notice")))
        #expect(symlinkRig.recorder.runs.count == 1)
        symlinkRig.recorder.finishRun(0, code: 0, output: "verified\n")
        #expect(symlinkRig.openedPRs.isEmpty)
    }

    @Test func multiSessionWorktreeMatchAbortsWhenAnyCandidateSessionIsBlockedByApproval() {
        for url in ["https://github.com/acme/widgets/pull/77", ""] {
            let rig = ExternalControllerRig()
            rig.addDirectClaudeSession("s1", pid: 7401, cwd: "/tmp/worktrees/shared", ts: 1)
            rig.addDirectClaudeSession("s2", pid: 7402, cwd: "/tmp/worktrees/shared", ts: 2)
            rig.approvalBlocking = { sessionID in sessionID == "s2" }

            let notice = makeExternalNotice(
                id: "multi-blocked",
                detail: "Blocked by candidate session approval",
                worktree: "/tmp/worktrees/shared",
                url: url
            )
            _ = rig.putSnapshot([notice])

            rig.controller.perform(.externalNotice(.open(source: "doorman", id: "multi-blocked")))
            #expect(rig.openedPRs.isEmpty, "blocked multi-session worktree match must not open notice.url")
            #expect(rig.controller.ui.hovered == nil, "blocked multi-session worktree match must not move highlight")
            #expect(!rig.hasExpandedDetail("multi-blocked"))
            #expect(rig.recorder.untouched)
            #expect(rig.handBacks.isEmpty)
        }
    }
}

// MARK: - 6. PeekSubject Priority, Live Peek Interplay & Approval Suppression

@MainActor
@Suite struct PeekSubjectPriorityTests {
    private func makeSession(_ id: String, phase: Phase) -> AgentSession {
        var s = AgentSession(id: id, at: t0)
        s.setPhase(phase, at: t0)
        return s
    }

    private func makeStored(
        source: String = "doorman",
        id: String,
        kind: ExternalNoticeKind,
        urgency: ExternalNoticeUrgency,
        order: UInt64 = 1
    ) -> StoredExternalNotice {
        StoredExternalNotice(
            source: source,
            notice: makeExternalNotice(id: id, kind: kind, urgency: urgency),
            receivedOrder: order,
            resolvedWorktree: nil
        )
    }

    @Test func selectSubjectFollowsExactSixTierPriorityAndApprovalSuppression() {
        let sAttention = makeSession("s-att", phase: .attention)
        let sError = makeSession("s-err", phase: .error)
        let sTurn = makeSession("s-turn", phase: .yourTurn)
        let sWorking = makeSession("s-work", phase: .working)

        let extUrgent = makeStored(id: "ext-att", kind: .readyToMerge, urgency: .attention, order: 1)
        let extError = makeStored(id: "ext-err", kind: .ciFailed, urgency: .error, order: 2)
        let extSilentError = makeStored(id: "ext-silent-err", kind: .incompleteSnapshot, urgency: .error, order: 0)
        let extSilentAttention = makeStored(id: "ext-silent-att", kind: .needsUpdate, urgency: .attention, order: 0)
        let extDone = makeStored(id: "ext-done", kind: .merged, urgency: .done, order: 3)
        let extSilentDone = makeStored(id: "ext-closed", kind: .closed, urgency: .done, order: 0)

        let allSessions = [sAttention, sError, sTurn, sWorking]
        let allExternals = [extSilentError, extSilentAttention, extSilentDone, extUrgent, extError, extDone]

        // 1. Approval active suppresses ALL peeks.
        #expect(PeekPolicy.selectSubject(sessions: allSessions, externalNotices: allExternals, approvalBlocking: true) == nil)

        // 2. Session .attention wins over everything.
        #expect(PeekPolicy.selectSubject(sessions: allSessions, externalNotices: allExternals, approvalBlocking: false)
            == .session("s-att"))

        // 3. Session .error wins over External .attention/.error, Session .yourTurn, and External .done.
        #expect(PeekPolicy.selectSubject(sessions: [sError, sTurn, sWorking], externalNotices: allExternals, approvalBlocking: false)
            == .session("s-err"))

        // 4. Alert-eligible External .attention / .error wins over Session .yourTurn and External .done,
        //    skipping non-alert-eligible incomplete_snapshot / needs_update.
        #expect(PeekPolicy.selectSubject(sessions: [sTurn, sWorking], externalNotices: allExternals, approvalBlocking: false)
            == .external(source: "doorman", id: "ext-att"))
        #expect(PeekPolicy.selectSubject(sessions: [sTurn, sWorking], externalNotices: [extSilentError, extError, extDone], approvalBlocking: false)
            == .external(source: "doorman", id: "ext-err"))

        // 5. Session .yourTurn wins over External .done.
        #expect(PeekPolicy.selectSubject(sessions: [sTurn, sWorking], externalNotices: [extSilentError, extSilentDone, extDone], approvalBlocking: false)
            == .session("s-turn"))

        // 6. Alert-eligible External .done peeks when only working/idle sessions exist, skipping silent closed/stale_head.
        #expect(PeekPolicy.selectSubject(sessions: [sWorking], externalNotices: [extSilentDone, extDone], approvalBlocking: false)
            == .external(source: "doorman", id: "ext-done"))
        #expect(PeekPolicy.selectSubject(sessions: [sWorking], externalNotices: [extSilentError, extSilentAttention, extSilentDone], approvalBlocking: false)
            == nil)
    }

    @Test func defaultExternalPeekViewNotReadyChimesWithoutOpeningBlankPeek() {
        let rig = ExternalControllerRig()
        #expect(!rig.controller.externalPeekViewReady)
        rig.controller.set(.collapsed, opener: .click)

        _ = rig.putSnapshot([makeExternalNotice(id: "pr-ready", eventID: "e1", kind: .readyToMerge, urgency: .attention)])
        #expect(rig.soundOutput.plays.count == 1)
        #expect(rig.controller.ui.mode == .collapsed, "must not open a blank peek while externalPeekViewReady is false")
        #expect(rig.controller.ui.peekSubject == nil)

        // Session peeks still work normally and do not promote an external notice when externalPeekViewReady is false.
        rig.store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 1))
        rig.store.ingest(agentEnvelope("PreToolUse", session: "s1", ts: 2, extra: askQuestion))
        #expect(rig.controller.ui.mode == .peek)
        #expect(rig.controller.ui.peekSubject == .session("s1"))

        rig.soundClock.t += 30
        _ = rig.putSnapshot([makeExternalNotice(id: "pr-ci", eventID: "e2", kind: .ciFailed, urgency: .error)])
        #expect(rig.controller.ui.peekSubject == .session("s1"))

        rig.store.ingest(agentEnvelope("PostToolUse", session: "s1", ts: 3, extra: askQuestion))
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func liveControllerPeeksHonorPriorityAndSuppressWhenApprovalBlocks() {
        let rig = ExternalControllerRig()
        rig.controller.externalPeekViewReady = true
        rig.controller.set(.collapsed, opener: .click)

        // Session finishes -> peeks `.session("s1")` (`.yourTurn`).
        rig.store.ingest(agentEnvelope("SessionStart", session: "s1", ts: 1))
        rig.store.ingest(agentEnvelope("UserPromptSubmit", session: "s1", ts: 2, extra: ["prompt": "build"]))
        rig.store.ingest(agentEnvelope("Stop", session: "s1", ts: 3))
        #expect(rig.controller.ui.mode == .peek)
        #expect(rig.controller.ui.peekSubject == .session("s1"))

        // External `.done` (`merged`) arrives -> lower priority than Session `.yourTurn`, so `"s1"` stays!
        _ = rig.putSnapshot([makeExternalNotice(id: "pr-done", eventID: "e1", kind: .merged, urgency: .done)])
        #expect(rig.controller.ui.peekSubject == .session("s1"))

        // External `.attention` (`ready_to_merge`) arrives -> higher priority than Session `.yourTurn`, replaces peek!
        _ = rig.putSnapshot([
            makeExternalNotice(id: "pr-done", eventID: "e1", kind: .merged, urgency: .done),
            makeExternalNotice(id: "pr-ready", eventID: "e2", kind: .readyToMerge, urgency: .attention),
        ])
        #expect(rig.controller.ui.mode == .peek)
        #expect(rig.controller.ui.peekSubject == .external(source: "doorman", id: "pr-ready"))
        #expect(rig.controller.ui.peekID == nil)

        // Session `.error` arrives -> higher priority than External `.attention`, replaces peek!
        rig.store.ingest(agentEnvelope("StopFailure", session: "s2", ts: 4, extra: ["error": "failed"]))
        #expect(rig.controller.ui.peekSubject == .session("s2"))

        // Approval becomes active -> suppresses active peek immediately and blocks any subsequent peek!
        rig.approvalBlocking = { _ in true }
        rig.controller.reconcileApprovalPeekSuppression()
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.controller.ui.peekSubject == nil)

        rig.store.ingest(agentEnvelope("PreToolUse", session: "s3", ts: 5, extra: askQuestion))
        #expect(rig.controller.ui.mode == .collapsed)
        _ = rig.putSnapshot([makeExternalNotice(id: "pr-ci", eventID: "e3", kind: .ciFailed, urgency: .error)])
        #expect(rig.controller.ui.mode == .collapsed)
    }

    @Test func aWaitingRequestPreemptsExternalPeeksAndKeepsItsSessionPeek() {
        let rig = ExternalControllerRig()
        let controller = rig.controller
        controller.externalPeekViewReady = true
        controller.set(.collapsed)
        _ = rig.putSnapshot([makeExternalNotice(worktree: "")])
        #expect(controller.ui.peekSubject?.externalKey != nil)

        let request = LocalRequest(
            id: "waiting", agent: "claude", sessionID: "waiting-session", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp",
                                          oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        controller.approvals.requests = { [request] }
        controller.approvalsChanged()
        #expect(controller.ui.mode == .collapsed)

        rig.store.ingest(agentEnvelope("SessionStart", session: request.sessionID, ts: 1))
        rig.store.ingest(agentEnvelope("PreToolUse", session: request.sessionID, ts: 2, extra: askQuestion))
        #expect(controller.ui.mode == .peek)
        #expect(controller.ui.peekSubject == .session(request.sessionID))
        _ = rig.putSnapshot([makeExternalNotice(eventID: "replacement", kind: .ciFailed, urgency: .error, worktree: "")])
        #expect(controller.ui.peekSubject == .session(request.sessionID))
        controller.perform(.jump(request.sessionID))
        #expect(controller.ui.mode == .expanded)
        #expect(rig.handBacks.isEmpty)
    }

    @Test func externalStoreOmissionExpiryAndDeactivationReconcileActivePeekPromoteAlertsAndPruneUIState() async throws {
        // 1. Snapshot omission promotes a queued fresh alert and prunes expanded detail + hover.
        do {
            let rig = ExternalControllerRig()
            rig.controller.externalPeekViewReady = true
            var fakeUptime: TimeInterval = 100
            rig.controller.uptime = { fakeUptime }
            rig.controller.set(.collapsed, opener: .click)

            let firstNotice = makeExternalNotice(id: "pr-omit", eventID: "e1", kind: .readyToMerge, urgency: .attention)
            let queuedNotice = makeExternalNotice(id: "pr-queued", eventID: "e2", kind: .merged, urgency: .done)
            let firstKey = ExternalNoticeKey(source: "doorman", id: "pr-omit")
            let queuedKey = ExternalNoticeKey(source: "doorman", id: "pr-queued")

            rig.currentDate = t0.addingTimeInterval(10)
            _ = rig.putSnapshot([firstNotice])
            #expect(rig.controller.ui.mode == .peek)
            #expect(rig.controller.ui.peekSubject == .external(firstKey))

            // Queue a lower-priority fresh alert (`merged`, `.done`) during the active peek series.
            fakeUptime += 3
            rig.soundClock.t += 30
            rig.currentDate = t0.addingTimeInterval(12)
            _ = rig.putSnapshot([firstNotice, queuedNotice])
            #expect(rig.controller.ui.peekSubject == .external(firstKey))

            rig.controller.perform(rig.renderedTarget(.toggleDetail(source: "doorman", id: "pr-omit")))
            rig.controller.ui.hovered = .externalNotice(.open(source: "doorman", id: "pr-omit"))
            #expect(rig.hasExpandedDetail("pr-omit"))

            // Omitting `pr-omit` while keeping `pr-queued` prunes `pr-omit` state and promotes `pr-queued`.
            _ = rig.putSnapshot([queuedNotice])
            #expect(rig.controller.ui.mode == .peek)
            #expect(rig.controller.ui.peekSubject == .external(queuedKey))
            #expect(!rig.hasExpandedDetail("pr-omit"))
            #expect(rig.controller.ui.hovered == nil)
            #expect(rig.controller.externalPeekArrivalTimes[firstKey] == nil)
            #expect(rig.controller.externalPeekArrivalTimes[queuedKey] != nil)

            // Omitting `pr-queued` as well collapses the peek cleanly.
            _ = rig.putSnapshot([])
            #expect(rig.controller.ui.mode == .collapsed)
            #expect(rig.controller.ui.peekSubject == nil)
            #expect(rig.controller.externalPeekArrivalTimes.isEmpty)
        }

        // 2. TTL expiry via `pruneExpired()` clears active external peek and prunes expanded detail.
        do {
            let rig = ExternalControllerRig()
            rig.controller.externalPeekViewReady = true
            rig.controller.set(.collapsed, opener: .click)

            let extKey = ExternalNoticeKey(source: "doorman", id: "pr-exp")
            _ = rig.putSnapshot([makeExternalNotice(
                id: "pr-exp",
                eventID: "e1",
                kind: .ciFailed,
                urgency: .error,
                expiresAtUnix: rig.currentUnix + 30
            )])
            rig.controller.perform(rig.renderedTarget(.toggleDetail(source: "doorman", id: "pr-exp")))
            #expect(rig.controller.ui.mode == .peek)
            #expect(rig.controller.ui.peekSubject == .external(extKey))

            rig.currentUnix += 31
            rig.externalStore.pruneExpired()
            #expect(rig.controller.ui.mode == .collapsed)
            #expect(rig.controller.ui.peekSubject == nil)
            #expect(!rig.hasExpandedDetail("pr-exp"))
            #expect(rig.controller.externalPeekArrivalTimes[extKey] == nil)
        }

        // 3. `deactivate()` clears active external peek, hover, arrival times, and expanded detail.
        do {
            let rig = ExternalControllerRig()
            rig.controller.externalPeekViewReady = true
            rig.controller.set(.collapsed, opener: .click)

            let extKey = ExternalNoticeKey(source: "doorman", id: "pr-off")
            _ = rig.putSnapshot([makeExternalNotice(id: "pr-off", eventID: "e1", kind: .readyToMerge, urgency: .attention)])
            rig.controller.perform(rig.renderedTarget(.toggleDetail(source: "doorman", id: "pr-off")))
            rig.controller.ui.hovered = .externalNotice(.open(source: "doorman", id: "pr-off"))
            #expect(rig.controller.ui.mode == .peek)
            #expect(rig.controller.ui.peekSubject == .external(extKey))

            _ = rig.externalStore.deactivate()
            #expect(rig.controller.ui.mode == .collapsed)
            #expect(rig.controller.ui.peekSubject == nil)
            #expect(rig.controller.ui.expandedExternalDetails.isEmpty)
            #expect(rig.controller.ui.hovered == nil)
            #expect(rig.controller.externalPeekArrivalTimes.isEmpty)
        }

        // 4. `IslandView` registers `@Observable` tracking on `externalStore.notices` and re-evaluates
        //    when `externalStore.notices` changes even without any mutation on `store` or `ui`.
        do {
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            let extStore = ExternalNoticeStore(
                now: { 1_700_000_000 },
                scheduleFlush: { _, fire in fire(); return {} },
                deliverMain: { work in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { work() }
                    } else {
                        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
                    }
                },
                resolveWorktree: { $0 }
            )
            _ = extStore.activate()
            let ui = IslandUI()
            ui.mode = .peek
            ui.peekSubject = .external(source: "doorman", id: "pr-obs")
            var reportedModes: [IslandMode] = []
            ui.onFrame = { _, mode in reportedModes.append(mode) }

            let view = IslandView(store: store, history: HistoryStore(preview: []), externalStore: extStore,
                                  ui: ui, referenceDate: t0)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 600, height: 200)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await mainActorWait { reportedModes.contains(.collapsed) }

            _ = extStore.applySnapshot(
                source: "doorman",
                notices: [makeExternalNotice(id: "pr-obs", eventID: "e1", kind: .needsUpdate, urgency: .attention)],
                generation: extStore.currentListenerGeneration
            )
            host.layoutSubtreeIfNeeded()
            try await mainActorWait { reportedModes.last == .peek }
            #expect(reportedModes.last == .peek)

            _ = extStore.applySnapshot(
                source: "doorman",
                notices: [],
                generation: extStore.currentListenerGeneration
            )
            host.layoutSubtreeIfNeeded()
            try await mainActorWait { reportedModes.last == .collapsed }
            #expect(reportedModes.last == .collapsed)
            withExtendedLifetime((window, host)) {}
        }
    }
}

// MARK: - 7. ScrollRegion Clipping (Targets & NativeRegions), AimGuard, Hotkeys & Delete Dismissal

@MainActor
@Suite struct ScrollRegionAndExternalInteractionTests {
    @Test func scrollRegionClipsBothTargetsAndNativeRegionsPerViewport() throws {
        let rig = ExternalControllerRig()
        let host = IslandHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 600)
        let panel = IslandPanel(frame: host.frame)
        panel.ordersFront = false
        panel.contentView = host
        rig.controller.buildWindow()
        rig.controller.islandPanel?.ordersFront = false
        rig.controller.set(.expanded, opener: .click)

        let ui = rig.controller.ui
        ui.settingsOpen = true
        ui.scrollRegions = [
            .sessions: CGRect(x: 0, y: 200, width: 560, height: 200),
            .externalSignals: CGRect(x: 0, y: 40, width: 560, height: 100),
            .subMode: CGRect(x: 0, y: 80, width: 560, height: 200),
        ]

        let visibleExt = IslandTarget.externalNotice(.open(source: "doorman", id: "vis"))
        let scrolledOutExt = IslandTarget.externalNotice(.open(source: "doorman", id: "out"))
        let pinnedExt = IslandTarget.externalNotice(.open(source: "doorman", id: "pinned"))
        let visibleSession = IslandTarget.jump("s-vis")
        let scrolledOutSession = IslandTarget.jump("s-out")

        ui.targets = [
            TargetFrame(target: visibleExt, rect: CGRect(x: 10, y: 60, width: 500, height: 36), scrollRegion: .externalSignals),
            TargetFrame(target: scrolledOutExt, rect: CGRect(x: 10, y: 160, width: 500, height: 36), scrollRegion: .externalSignals),
            TargetFrame(target: pinnedExt, rect: CGRect(x: 10, y: 160, width: 500, height: 36), scrollRegion: nil),
            TargetFrame(target: visibleSession, rect: CGRect(x: 10, y: 250, width: 500, height: 58), scrollRegion: .sessions),
            TargetFrame(target: scrolledOutSession, rect: CGRect(x: 10, y: 150, width: 500, height: 58), scrollRegion: .sessions),
        ]

        #expect(rig.controller.hit(CGPoint(x: 50, y: 70)) == visibleExt)
        // At y=170, `scrolledOutExt` (.externalSignals) and `scrolledOutSession` (.sessions) are both outside
        // their respective scroll viewports, while `pinnedExt` (`scrollRegion: nil`) is unclipped and wins!
        #expect(rig.controller.hit(CGPoint(x: 50, y: 170)) == pinnedExt)
        ui.targets.removeAll { $0.target == pinnedExt }
        #expect(rig.controller.hit(CGPoint(x: 50, y: 170)) == nil)
        #expect(rig.controller.hit(CGPoint(x: 50, y: 270)) == visibleSession)

        // NativeRegion clipping against `ui.scrollRegions[.subMode]` and unclipped header fields.
        ui.nativeRegions = [
            NativeRegion(kind: .text, rect: CGRect(x: 20, y: 120, width: 200, height: 28), scrollRegion: .subMode),
            NativeRegion(kind: .text, rect: CGRect(x: 20, y: 40, width: 200, height: 28), scrollRegion: .subMode),
            NativeRegion(kind: .drag, rect: CGRect(x: 20, y: 320, width: 200, height: 28), scrollRegion: nil),
        ]

        #expect(NativeRegion.hit(CGPoint(x: 40, y: 130), in: ui.nativeRegions, scrollRegions: ui.scrollRegions)?.kind == .text)
        #expect(NativeRegion.hit(CGPoint(x: 40, y: 50), in: ui.nativeRegions, scrollRegions: ui.scrollRegions) == nil,
                "native field scrolled above .subMode viewport must be clipped")
        #expect(NativeRegion.hit(CGPoint(x: 40, y: 330), in: ui.nativeRegions, scrollRegions: ui.scrollRegions)?.kind == .drag,
                "native region outside any scroll container stays active")

        let contentView = try #require(rig.controller.islandPanel?.contentView)
        func windowPoint(_ islandPt: CGPoint) -> NSPoint {
            contentView.convert(
                CGPoint(x: islandPt.x, y: contentView.isFlipped ? islandPt.y : contentView.bounds.height - islandPt.y),
                to: nil
            )
        }
        #expect(rig.controller.passesToNativeView(inWindow: windowPoint(CGPoint(x: 40, y: 130))))
        #expect(!rig.controller.passesToNativeView(inWindow: windowPoint(CGPoint(x: 40, y: 50))))
        #expect(rig.controller.passesToNativeView(inWindow: windowPoint(CGPoint(x: 40, y: 330))))
    }

    @Test func swiftUIEnvironmentPropagatesBellhopScrollRegionToTargetsAndNativeRegions() async throws {
        _ = TestEnv.support
        final class Probe {
            var regions: [ScrollRegion: CGRect] = [:]
            var targets: [TargetFrame] = []
            var native: [NativeRegion] = []
        }
        let probe = Probe()
        let extTarget = IslandTarget.externalNotice(.open(source: "doorman", id: "n1"))
        let view = VStack(spacing: 0) {
            Color.clear
                .frame(width: 200, height: 28)
                .islandTarget(.find)
                .nativeRegion(.drag)
            VStack(spacing: 0) {
                Color.clear
                    .frame(width: 200, height: 36)
                    .islandTarget(extTarget)
                    .nativeRegion(.text)
            }
            .frame(width: 200, height: 80)
            .scrollRegionViewport(.externalSignals)
        }
        .coordinateSpace(name: IslandSpace.name)
        .onPreferenceChange(ScrollRegionsKey.self) { probe.regions = $0 }
        .onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 }
        .onPreferenceChange(NativeRegionsKey.self) { probe.native = $0 }

        let size = CGSize(width: 220, height: 140)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait {
            probe.regions[.externalSignals] != nil && probe.targets.count == 2 && probe.native.count == 2
        }
        withExtendedLifetime((window, host)) {}

        #expect(probe.targets.first { $0.target == .find }?.scrollRegion == nil)
        #expect(probe.targets.first { $0.target == extTarget }?.scrollRegion == .externalSignals)
        #expect(probe.native.first { $0.kind == .drag }?.scrollRegion == nil)
        #expect(probe.native.first { $0.kind == .text }?.scrollRegion == .externalSignals)

        // SessionFinderView propagates `.subMode` scrollRegion to its row targets while keeping its search field unclipped.
        let finderUI = IslandUI()
        finderUI.finderOpen = true
        final class FinderProbe {
            var regions: [ScrollRegion: CGRect] = [:]
            var targets: [TargetFrame] = []
            var native: [NativeRegion] = []
        }
        let finderProbe = FinderProbe()
        var finderSession = AgentSession(id: "finder-s1", at: t0)
        finderSession.title = "Finder target"
        finderSession.cwd = "/tmp/worktrees/finder"
        let matches = SessionMatch.find("", live: [finderSession], history: [])
        let finderView = SessionFinderView(ui: finderUI, results: matches, now: t0)
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(ScrollRegionsKey.self) { finderProbe.regions = $0 }
            .onPreferenceChange(TargetFramesKey.self) { finderProbe.targets = $0 }
            .onPreferenceChange(NativeRegionsKey.self) { finderProbe.native = $0 }
        let finderHost = NSHostingView(rootView: finderView)
        finderHost.frame = CGRect(x: 0, y: 0, width: 420, height: 300)
        let finderWindow = NSWindow(contentRect: finderHost.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        finderWindow.contentView = finderHost
        finderHost.layoutSubtreeIfNeeded()
        try await mainActorWait {
            finderProbe.regions[.subMode] != nil && !finderProbe.targets.isEmpty && !finderProbe.native.isEmpty
        }
        withExtendedLifetime((finderWindow, finderHost)) {}

        #expect(finderProbe.regions[.subMode] != nil)
        #expect(finderProbe.targets.first { $0.target == .jump("finder-s1") }?.scrollRegion == .subMode)
        #expect(finderProbe.native.first { $0.kind == .text }?.scrollRegion == nil)
    }

    @Test func aimGuardProtectsExternalNoticeTargetsAndJumpLogRedactsPayload() {
        let openA = IslandTarget.externalNotice(.open(source: "doorman", id: "gh:repo:1:pr:42"))
        let dismissA = IslandTarget.externalNotice(.dismiss(source: "doorman", id: "gh:repo:1:pr:42"))
        let detailA = IslandTarget.externalNotice(.toggleDetail(source: "doorman", id: "gh:repo:1:pr:42"))
        let openB = IslandTarget.externalNotice(.open(source: "doorman", id: "gh:repo:1:pr:99"))

        // Settling guard after rows shift under a stationary pointer.
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: openA, clickCount: 1, sinceOpen: 5, sinceTargetChange: 0.1
        )) == .none)
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: openA, clickCount: 1, sinceOpen: 5, sinceTargetChange: Motion.targetSettle
        )) == .perform(openA))

        // Highlight on another row drops the click; highlight on same row's open/detail/dismiss permits it.
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: openA, clickCount: 1, sinceOpen: 5, highlighted: openB
        )) == .none)
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: dismissA, clickCount: 1, sinceOpen: 5, highlighted: openA
        )) == .perform(dismissA))
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: detailA, clickCount: 1, sinceOpen: 5, highlighted: openA
        )) == .perform(detailA))

        // Approval card layout shift guard also protects external notice rows.
        #expect(InteractionPolicy.click(ClickInput(
            shown: .expanded, target: openA, clickCount: 1, sinceOpen: 5, sinceApprovalChange: 0.05
        )) == .none)

        // JumpLog.describe logs only action kind and source, never leaking id/title/detail/url/worktree.
        for target in [openA, dismissA, detailA] {
            let text = JumpLog.describe(target)
            #expect(text.contains("doorman"))
            #expect(!text.contains("pr:42"))
            #expect(!text.contains("99"))
        }
    }

    @Test func numberHotkeysStayScopedToLiveSessionRowsAndDeleteDismissesExternalNotices() async throws {
        let rig = ExternalControllerRig()
        var jumpedSessionIDs: [String] = []
        rig.controller.runJump = { session, done in
            jumpedSessionIDs.append(session.id)
            done(nil)
        }
        func drainQueuedJumps() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        rig.addDirectClaudeSession("live-1", pid: 7201, cwd: "/tmp/worktrees/one", ts: 1)
        rig.addDirectClaudeSession("live-2", pid: 7202, cwd: "/tmp/worktrees/two", ts: 2)

        let ext1 = makeExternalNotice(id: "ext-1", eventID: "ev-1", worktree: "", url: "https://github.com/acme/widgets/pull/1")
        let ext2 = makeExternalNotice(id: "ext-2", eventID: "ev-2", worktree: "", url: "https://github.com/acme/widgets/pull/2")
        _ = rig.putSnapshot([ext1, ext2])
        let extOne = rig.renderedTarget(.toggleDetail(source: "doorman", id: "ext-1"))
        let extTwo = rig.renderedTarget(.toggleDetail(source: "doorman", id: "ext-2"))

        let rows = rig.controller.keyRows()
        #expect(rows.prefix(3) == [
            .openSignals,
            .jump("live-1"),
            .jump("live-2"),
        ])

        // Pressing "1" jumps to `live-1`, NEVER firing `ext-1`!
        rig.controller.handle(.jumpIndex(0))
        await drainQueuedJumps()
        try #require(jumpedSessionIDs == ["live-1"])
        #expect(rig.controller.ui.mode == .collapsed)
        #expect(rig.openedPRs.isEmpty, "digit hotkeys must never activate external notices")
        // Re-expand after `startLiveJump` collapsed the island.
        rig.controller.set(.expanded, opener: .click)

        // Pressing "3" when only two live sessions exist does nothing.
        rig.controller.handle(.jumpIndex(2))
        #expect(rig.openedPRs.isEmpty)

        rig.controller.perform(.openSignals)
        try #require(rig.controller.ui.destination == .signals)
        rig.controller.handle(.jumpIndex(0))
        rig.controller.perform(.jump("live-2"))
        await drainQueuedJumps()
        #expect(jumpedSessionIDs == ["live-1"])
        #expect(rig.controller.ui.mode == .expanded && rig.controller.ui.destination == .signals)
        // Scrolled-out, unmeasured, or non-`.externalSignals` external notice cannot be deleted by key
        // when `.externalSignals` viewport clips it.
        rig.controller.ui.scrollRegions[.externalSignals] = CGRect(x: 0, y: 40, width: 560, height: 80)
        rig.controller.ui.targets = []
        rig.controller.ui.hovered = extOne
        rig.controller.handle(.remove)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["ext-1", "ext-2"])

        rig.controller.ui.targets = [
            TargetFrame(target: extOne,
                        rect: CGRect(x: 10, y: 50, width: 500, height: 36),
                        scrollRegion: nil),
        ]
        rig.controller.handle(.remove)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["ext-1", "ext-2"])

        rig.controller.ui.targets = [
            TargetFrame(target: extOne,
                        rect: CGRect(x: 10, y: 200, width: 500, height: 36),
                        scrollRegion: .externalSignals),
        ]
        rig.controller.ui.hovered = extOne
        rig.controller.handle(.remove)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["ext-1", "ext-2"])

        // Visible external notice deleted by `Delete` key: removed from store, suppressed on re-snapshot,
        // and keyboard highlight advances to `ext-2`.
        rig.controller.ui.targets = [
            TargetFrame(target: extOne,
                        rect: CGRect(x: 10, y: 50, width: 500, height: 36),
                        scrollRegion: .externalSignals),
            TargetFrame(target: extTwo,
                        rect: CGRect(x: 10, y: 88, width: 500, height: 36),
                        scrollRegion: .externalSignals),
        ]
        rig.controller.handle(.remove)
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["ext-2"])
        #expect(rig.controller.ui.hovered == extTwo)

        // Re-sending the dismissed `(ext-1, ev-1)` in a later snapshot keeps it suppressed!
        _ = rig.putSnapshot([ext1, ext2])
        #expect(rig.externalStore.activeNoticesSnapshot().map(\.id) == ["ext-2"])

        // Session `Delete` dismissal still works as before.
        rig.controller.perform(.navigationBack(.signals))
        rig.controller.ui.scrollRegions.removeValue(forKey: .sessions)
        rig.controller.ui.hovered = .jump("live-1")
        rig.controller.handle(.remove)
        #expect(rig.store.sessions["live-1"] == nil)
        #expect(rig.store.sessions["live-2"] != nil)
    }
}
