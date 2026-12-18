import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// Which sessions are stale and which may be restarted. Every case builds the session by hand and
// passes the clock in, so nothing reads a real clock, the store or the process table.

let restartNow = Date(timeIntervalSince1970: 3_000_000)

func restartAt(_ seconds: TimeInterval) -> Date { restartNow.addingTimeInterval(seconds) }

/// A Claude Code session that started an hour ago, idle for a minute, in a terminal.
func restartClaude(_ id: String = "c1", cwd: String = "/work/app", phase: Phase = .idle,
                   started: Date = restartAt(-3_600), updated: Date = restartAt(-60)) -> AgentSession {
    var s = AgentSession(id: id, at: started)
    s.agent = "claude"
    s.cwd = cwd
    s.title = "Fix login redirect"
    s.tty = "ttys001"
    s.pid = 4_100
    s.phase = phase
    s.updatedAt = updated
    return s
}

/// A Codex thread in the CLI, run by the shared daemon: no terminal of its own.
func restartCodex(_ id: String = "x1", cwd: String = "/work/app", phase: Phase = .idle,
                  originator: String? = "codex-tui", started: Date = restartAt(-3_600),
                  updated: Date = restartAt(-60)) -> AgentSession {
    var s = AgentSession(id: id, at: started)
    s.agent = "codex"
    s.cwd = cwd
    s.title = "Rename the config keys"
    s.originator = originator
    s.phase = phase
    s.updatedAt = updated
    return s
}

/// What the store would hold for `s`: Claude's recorded start, or Codex's pinned TUI.
func restartContext(_ s: AgentSession, start: Date? = nil) -> RestartContext {
    if s.agent == "codex" {
        let pin = CodexTerminals.Identity(pid: 4_200, started: start ?? s.startedAt)
        return RestartContext(pid: 4_200, recordedStart: nil, pin: pin, tty: "ttys002", jumpHints: .init())
    }
    return RestartContext(pid: s.pid, recordedStart: start ?? s.startedAt, pin: nil, tty: s.tty, jumpHints: .init())
}

/// The process the stop engine would have resolved for `s`, as `restartContext` describes it.
func restartTarget(_ s: AgentSession) -> StopTarget {
    let context = restartContext(s)
    if s.agent == "codex", let pin = context.pin {
        return StopTarget(pid: pin.pid, started: pin.started, comm: "codex", tty: "ttys002", path: "/x/codex",
                          proof: .codex(thread: s.id))
    }
    return StopTarget(pid: context.pid, started: context.recordedStart ?? s.startedAt, comm: "claude", tty: s.tty ?? "", path: "/x/claude", proof: .claude)
}

func restartWrite(_ id: String = "claude.model", harness: AgentHarness = .claude, version: String = "v1",
                  cwd: String? = nil) -> HarnessWriteRequest {
    HarnessWriteRequest(harness: harness, id: id, op: "set", value: .string("x"), version: version, cwd: cwd)
}

// MARK: - The verdict

@Suite("SessionRestartRules") struct SessionRestartRulesTests {
    private func verdictWithContext(_ s: AgentSession, now: Date = restartNow, other: Bool = false) -> Verdict {
        RestartRules.verdict(s, now: now, context: restartContext(s), otherRestart: other)
    }

    // MARK: ready

    @Test("an idle or your-turn session is ready, Claude and Codex", arguments: [Phase.idle, .yourTurn])
    func ready(_ phase: Phase) {
        #expect(verdictWithContext(restartClaude(phase: phase)) == .ready)
        #expect(verdictWithContext(restartCodex(phase: phase)) == .ready)
    }

    @Test("a Codex CLI thread with a terminal of its own and no rollout read yet is ready")
    func codexWithTerminal() {
        var s = restartCodex(originator: nil)
        s.tty = "ttys002"
        #expect(verdictWithContext(s) == .ready)
    }

    // MARK: busy

    @Test("a running turn is busy")
    func working() {
        #expect(verdictWithContext(restartClaude(phase: .working)) == .busy(.working))
        #expect(verdictWithContext(restartCodex(phase: .working)) == .busy(.working))
    }

    @Test("a question or a permission waiting is busy, whether the phase or the attention says so")
    func needsYou() {
        for kind in [AttentionKind.question, .permission, .plan, .input] {
            var s = restartClaude()
            s.attention = Attention(kind: kind, title: "Allow?")
            #expect(verdictWithContext(s) == .busy(.needsYou))
        }
        #expect(verdictWithContext(restartClaude(phase: .attention)) == .busy(.needsYou))
        #expect(verdictWithContext(restartCodex(phase: .attention)) == .busy(.needsYou))
    }

    @Test("a failed turn is busy: its text is the owner's to read first")
    func failedTurn() {
        #expect(verdictWithContext(restartClaude(phase: .error)) == .busy(.failedTurn))
        #expect(verdictWithContext(restartCodex(phase: .error)) == .busy(.failedTurn))
    }

    @Test("running subagents are busy, by count, even when the phase says your turn", arguments: [1, 2, 5])
    func subagents(_ count: Int) {
        var s = restartClaude(phase: .yourTurn)
        s.subagents = (0..<count).map { Subagent(id: "a\($0)", type: "general-purpose") }
        #expect(verdictWithContext(s) == .busy(.subagents(count)))
    }

    @Test("a subagent that does not hold the session does not make it busy")
    func nonHoldingSubagent() {
        var s = restartClaude(phase: .yourTurn)
        var sub = Subagent(id: "a", type: "general-purpose")
        sub.holds = false
        s.subagents = [sub]
        #expect(verdictWithContext(s) == .ready)
    }

    @Test("a background shell is busy")
    func backgroundShell() {
        var s = restartClaude(phase: .yourTurn)
        s.shells = [BackgroundShell(id: "b1", command: "npm run dev")]
        #expect(s.runningShellCount == 1)
        #expect(verdictWithContext(s) == .busy(.background))
    }

    @Test("a subagent or the main thread about to resume after its shell ended is busy")
    func resumingAfterShell() {
        var sub = restartClaude(phase: .yourTurn)
        sub.shells = [BackgroundShell(id: "b1", command: "make", agentID: "a1", endedAt: restartAt(-5))]
        #expect(sub.resumingSubagentCount == 1)
        #expect(verdictWithContext(sub) == .busy(.background))

        var main = restartClaude(phase: .yourTurn)
        main.shells = [BackgroundShell(id: "b2", command: "make", endedAt: restartAt(-5))]
        #expect(main.resumingMainShellCount == 1)
        #expect(verdictWithContext(main) == .busy(.background))
    }

    @Test("an outstanding foreground agent call is busy in any phase", arguments: [Phase.working, .yourTurn, .idle])
    func foregroundAgentCall(_ phase: Phase) {
        var s = restartClaude(phase: phase)
        s.awaitedAgentCalls = ["toolu_1"]
        #expect(verdictWithContext(s) == .busy(.working))
    }

    @Test("a row that changed less than two seconds ago is busy; at two seconds it is ready")
    func quietWindow() {
        let s = restartClaude(updated: restartNow)
        #expect(verdictWithContext(s, now: restartNow) == .busy(.justChanged))
        #expect(verdictWithContext(s, now: restartAt(1.9)) == .busy(.justChanged))
        #expect(verdictWithContext(s, now: restartAt(2)) == .ready)
        #expect(verdictWithContext(s, now: restartAt(60)) == .ready)
    }

    @Test("another restart in flight is busy, ahead of every other row")
    func otherRestart() {
        #expect(verdictWithContext(restartClaude(), other: true) == .busy(.otherRestart))
        #expect(verdictWithContext(restartClaude(phase: .working), other: true) == .busy(.otherRestart))
        #expect(verdictWithContext(restartCodex(originator: "codex_vscode"), other: true) == .busy(.otherRestart))
    }

    // MARK: unavailable

    @Test("a Codex thread of the VS Code extension is the editor's")
    func editor() {
        #expect(verdictWithContext(restartCodex(originator: "codex_vscode")) == .unavailable(.editor))
        var withTerminal = restartCodex(originator: "codex_vscode")
        withTerminal.tty = "ttys003"
        #expect(verdictWithContext(withTerminal) == .unavailable(.editor))
    }

    @Test("a Claude session with no terminal has nothing to return to")
    func claudeNoTerminal() {
        for tty in [nil, "", "??"] as [String?] {
            var s = restartClaude()
            s.tty = tty
            #expect(verdictWithContext(s) == .unavailable(.noTerminal))
        }
    }

    @Test("codex exec and a Codex thread of unknown origin have no terminal to return to",
          arguments: ["codex_exec", "codex-exec", "codex_exec_run", "something-else"])
    func codexNotInteractive(_ originator: String) {
        var s = restartCodex(originator: originator)
        s.tty = "ttys002"
        #expect(verdictWithContext(s) == .unavailable(.noTerminal))
        #expect(verdictWithContext(restartCodex(originator: originator)) == .unavailable(.noTerminal))
    }

    @Test("a Codex thread whose rollout was never read and has no terminal is not provably a TUI")
    func codexUnknownOrigin() {
        #expect(verdictWithContext(restartCodex(originator: nil)) == .unavailable(.noTerminal))
    }

    @Test("Claude without a pid and a recorded start cannot be verified")
    func claudeUnverifiable() {
        let s = restartClaude()
        var noStart = restartContext(s)
        noStart.recordedStart = nil
        #expect(RestartRules.verdict(s, now: restartNow, context: noStart) == .unavailable(.unverifiable))

        var noPid = s
        noPid.pid = 0
        var noPidContext = restartContext(s)
        noPidContext.pid = 0
        #expect(RestartRules.verdict(noPid, now: restartNow, context: noPidContext) == .unavailable(.unverifiable))

        var pidFromRow = restartContext(s)
        pidFromRow.pid = 0
        #expect(RestartRules.verdict(s, now: restartNow, context: pidFromRow) == .ready)
    }

    @Test("a session the store holds no record of cannot be verified")
    func noContext() {
        #expect(RestartRules.verdict(restartClaude(), now: restartNow, context: nil) == .unavailable(.unverifiable))
        #expect(RestartRules.verdict(restartCodex(), now: restartNow, context: nil) == .unavailable(.unverifiable))
    }

    @Test("an agent other than Claude Code and Codex is unsupported")
    func unsupportedAgents() {
        for agent in ["agy", "gemini", ""] {
            var s = restartClaude()
            s.agent = agent
            #expect(RestartRules.verdict(s, now: restartNow, context: restartContext(s)) == .unavailable(.unsupportedAgent))
        }
    }

    @Test("an agent whose descriptor cannot resume is unsupported, standing in for the agy slot")
    func cannotResume() {
        let s = restartClaude()
        #expect(RestartRules.verdict(s, now: restartNow, context: restartContext(s), canResume: { _ in false })
            == .unavailable(.unsupportedAgent))
        #expect(RestartRules.verdict(s, now: restartNow, context: restartContext(s), canResume: { $0 == .claude })
            == .ready)
        let codex = restartCodex()
        #expect(RestartRules.verdict(codex, now: restartNow, context: restartContext(codex), canResume: { $0 == .claude })
            == .unavailable(.unsupportedAgent))
    }

    @Test("an unavailable row stays unavailable whatever the phase is")
    func unavailableBeforeBusy() {
        #expect(verdictWithContext(restartCodex(phase: .working, originator: "codex_vscode")) == .unavailable(.editor))
        var s = restartClaude(phase: .attention)
        s.tty = nil
        #expect(verdictWithContext(s) == .unavailable(.noTerminal))
    }
}

// MARK: - Which writes make a session stale

@Suite("SessionRestartStale") struct SessionRestartStaleTests {
    private func record(_ result: HarnessWriteResult, id: String = "claude.model", harness: AgentHarness = .claude,
                        version: String = "v1", cwd: String? = nil) -> SettingsChange? {
        var tracker = StaleTracker()
        let change = tracker.record(restartWrite(id, harness: harness, version: version, cwd: cwd), result, at: restartNow)
        #expect(tracker.changes == (change.map { [$0] } ?? []))
        return change
    }

    private func ok(_ version: String = "v2") -> HarnessWriteResult { HarnessWriteResult(status: "ok", version: version) }

    // MARK: the table of results

    @Test("a write that went through is recorded by label and time, never by value")
    func okRecords() {
        #expect(record(ok()) == SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: nil))
        #expect(record(ok(), id: "codex.model", harness: .codex)
            == SettingsChange(harness: .codex, label: "Model", at: restartNow, exempt: nil))
    }

    @Test("a write the file already held records nothing")
    func alreadySet() {
        #expect(record(ok("v1"), version: "v1") == nil)
        #expect(record(HarnessWriteResult(status: "ok")) != nil)
    }

    @Test("rows an open session already takes record nothing", arguments: [
        ("claude.idleCompact", AgentHarness.claude), ("codex.mcp", .codex),
    ])
    func liveAndReload(_ id: String, _ harness: AgentHarness) {
        #expect(HarnessCatalog.setting(id)?.applies != .newSessions)
        #expect(record(ok(), id: id, harness: harness) == nil)
    }

    @Test("rows that apply to new sessions, on restart or by unknown record", arguments: [
        ("claude.model", AgentHarness.claude), ("codex.web", .codex), ("codex.notifications", .codex),
        ("claude.effortCap", .claude),
    ])
    func newSessionsRestartAndUnknown(_ id: String, _ harness: AgentHarness) throws {
        let setting = try #require(HarnessCatalog.setting(id))
        #expect([HarnessApplies.newSessions, .restart, .unknown].contains(setting.applies))
        #expect(record(ok(), id: id, harness: harness)?.label == setting.label)
    }

    @Test("an unknown row, or one of the other harness, records nothing")
    func unknownRow() {
        #expect(record(ok(), id: "claude.nope") == nil)
        #expect(record(ok(), id: "codex.model", harness: .claude) == nil)
    }

    @Test("overridden by a project or local file exempts that folder, and only with a folder",
          arguments: [HarnessLayer.project, .local])
    func overriddenByFile(_ layer: HarnessLayer) {
        let result = HarnessWriteResult(status: "overridden", overriddenBy: layer)
        #expect(record(result, cwd: "/work/app")
            == SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: "/work/app"))
        #expect(record(result, cwd: nil) == nil)
        #expect(record(result, cwd: "") == nil)
    }

    @Test("overridden by managed settings, the environment or flags records nothing",
          arguments: [HarnessLayer.managed, .environment, .flags, .user])
    func overriddenElsewhere(_ layer: HarnessLayer) {
        #expect(record(HarnessWriteResult(status: "overridden", overriddenBy: layer), cwd: "/work/app") == nil)
        #expect(record(HarnessWriteResult(status: "overridden"), cwd: "/work/app") == nil)
    }

    @Test("a write that did not happen records nothing", arguments: [
        "conflict", "refused", "invalid", "readonly", "failed", "unparsable", "backupFailed", "",
    ])
    func failures(_ status: String) {
        #expect(record(HarnessWriteResult(status: status, version: "v2"), cwd: "/work/app") == nil)
    }

    // MARK: staleness

    private let change = SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: nil)

    @Test("a process that started before the write is stale, after it is not, and equal is not")
    func startBoundary() {
        let before = restartClaude(started: restartAt(-1))
        let equal = restartClaude(started: restartNow)
        let after = restartClaude(started: restartAt(1))
        #expect(RestartRules.isStale(before, by: change, context: restartContext(before)))
        #expect(!RestartRules.isStale(equal, by: change, context: restartContext(equal)))
        #expect(!RestartRules.isStale(after, by: change, context: restartContext(after)))
    }

    @Test("Claude is judged by its recorded process start, not its first event")
    func claudeUsesRecordedStart() {
        // The first event is long after the write; the process started before it.
        let s = restartClaude(started: restartAt(60))
        #expect(RestartRules.isStale(s, by: change, context: restartContext(s, start: restartAt(-30))))
        // And the other way round: an old first event, a process that started after the write.
        let restarted = restartClaude(started: restartAt(-600))
        #expect(!RestartRules.isStale(restarted, by: change, context: restartContext(restarted, start: restartAt(30))))
    }

    @Test("Codex is judged by the pinned TUI's start")
    func codexUsesPin() {
        let codexChange = SettingsChange(harness: .codex, label: "Model", at: restartNow, exempt: nil)
        let s = restartCodex(started: restartAt(-600))
        #expect(RestartRules.isStale(s, by: codexChange, context: restartContext(s, start: restartAt(-30))))
        #expect(!RestartRules.isStale(s, by: codexChange, context: restartContext(s, start: restartAt(30))))
    }

    @Test("with no record of the process, the session's first event stands in")
    func fallsBackToFirstEvent() {
        let old = restartClaude(started: restartAt(-5))
        let young = restartClaude(started: restartAt(5))
        #expect(RestartRules.isStale(old, by: change, context: nil))
        #expect(!RestartRules.isStale(young, by: change, context: nil))
        var bare = restartContext(old)
        bare.recordedStart = nil
        #expect(RestartRules.isStale(old, by: change, context: bare))
        let codexChange = SettingsChange(harness: .codex, label: "Model", at: restartNow, exempt: nil)
        let codexOld = restartCodex(started: restartAt(-5))
        var unpinned = restartContext(codexOld)
        unpinned.pin = nil
        #expect(RestartRules.isStale(codexOld, by: codexChange, context: unpinned))
    }

    @Test("a change for one agent never lists the other's sessions")
    func perHarness() {
        let claude = restartClaude()
        let codex = restartCodex()
        let codexChange = SettingsChange(harness: .codex, label: "Model", at: restartNow, exempt: nil)
        #expect(!RestartRules.isStale(codex, by: change, context: restartContext(codex)))
        #expect(!RestartRules.isStale(claude, by: codexChange, context: restartContext(claude)))
        var agy = restartClaude()
        agy.agent = "agy"
        #expect(!RestartRules.isStale(agy, by: change, context: nil))
    }

    @Test("a session in or under the exempt folder keeps the other layer's value; a sibling does not")
    func exemptFolder() {
        let exempt = SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: "/work/app")
        func stale(_ cwd: String) -> Bool {
            let s = restartClaude(cwd: cwd)
            return RestartRules.isStale(s, by: exempt, context: restartContext(s))
        }
        #expect(!stale("/work/app"))
        #expect(!stale("/work/app/"))
        #expect(!stale("/work/app/packages/web"))
        #expect(stale("/work/app2"))
        #expect(stale("/work/application"))
        #expect(stale("/work"))
        #expect(stale("/other/app"))
        #expect(stale(""))
    }

    @Test("an exempt folder written with a trailing slash still matches")
    func exemptTrailingSlash() {
        let exempt = SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: "/work/app/")
        let inside = restartClaude(cwd: "/work/app/src")
        #expect(!RestartRules.isStale(inside, by: exempt, context: restartContext(inside)))
        let root = SettingsChange(harness: .claude, label: "Model", at: restartNow, exempt: "/")
        #expect(!RestartRules.isStale(inside, by: root, context: restartContext(inside)))
    }

    // MARK: labels and retiring

    @Test("two writes before a restart list a session once, naming both labels")
    func twoLabels() {
        var tracker = StaleTracker()
        tracker.record(restartWrite("claude.model"), ok(), at: restartAt(0))
        tracker.record(restartWrite("claude.effortCap"), ok(), at: restartAt(10))
        let s = restartClaude()
        #expect(tracker.labels(for: s, context: restartContext(s)) == ["Model", "Effort cap"])
    }

    @Test("a label written twice is named once, and a session that started between the writes names only the later")
    func labelsDeduplicateAndRespectStart() {
        var tracker = StaleTracker()
        tracker.record(restartWrite("claude.model"), ok(), at: restartAt(0))
        tracker.record(restartWrite("claude.model"), ok("v3"), at: restartAt(10))
        tracker.record(restartWrite("claude.effortCap"), ok("v4"), at: restartAt(20))
        let old = restartClaude(started: restartAt(-100))
        let between = restartClaude(started: restartAt(15))
        #expect(tracker.labels(for: old, context: restartContext(old)) == ["Model", "Effort cap"])
        #expect(tracker.labels(for: between, context: restartContext(between)) == ["Effort cap"])
        let after = restartClaude(started: restartAt(30))
        #expect(tracker.labels(for: after, context: restartContext(after)).isEmpty)
    }

    @Test("a change leaves the list when no open session predates it")
    func retire() {
        var tracker = StaleTracker()
        tracker.record(restartWrite("claude.model"), ok(), at: restartAt(0))
        tracker.record(restartWrite("codex.model", harness: .codex), ok(), at: restartAt(0))
        let restarted = restartClaude(started: restartAt(30))
        let codexOld = restartCodex(started: restartAt(-100))
        tracker.retire([restarted, codexOld], context: { id in id == "c1" ? restartContext(restarted) : restartContext(codexOld) })
        #expect(tracker.changes.map(\.harness) == [.codex])
        tracker.retire([], context: { _ in nil })
        #expect(tracker.changes.isEmpty)
    }

    @Test("a change stays while an old session of its harness is open")
    func retireKeeps() {
        var tracker = StaleTracker()
        tracker.record(restartWrite("claude.model"), ok(), at: restartAt(0))
        let old = restartClaude(started: restartAt(-100))
        tracker.retire([old], context: { _ in restartContext(old) })
        #expect(tracker.changes.count == 1)
    }
}
