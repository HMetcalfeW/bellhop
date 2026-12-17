import Foundation
import Testing
@testable import Bellhop

/// Throwaway rollout and transcript files; nothing here reads ~/.codex or ~/.claude.
private enum Files {
    static let dir: URL = TranscriptFixture.tempDir()

    @discardableResult
    static func write(_ content: String, name: String = UUID().uuidString + ".jsonl") -> URL {
        TranscriptFixture.write(content, to: dir.appendingPathComponent(name))
    }

    /// A first line shaped like a real rollout's: timestamp and type first, the originator
    /// early in the payload, and the bulky base instructions last.
    static func sessionMeta(originator: String?, pad: Int = 0) -> String {
        let key = originator.map { #""originator":"\#($0)","# } ?? ""
        let instructions = pad > 0 ? #","base_instructions":"\#(String(repeating: "p", count: pad))""# : ""
        return #"{"timestamp":"2026-12-05T13:23:18Z","type":"session_meta","payload":{"id":"t","cwd":"/w",\#(key)"cli_version":"0.174.0","source":"vscode"\#(instructions)}}"# + "\n"
    }

    static func rollout(originator: String?, pad: Int = 0) -> URL {
        write(sessionMeta(originator: originator, pad: pad) + #"{"type":"event_msg"}"# + "\n")
    }
}

@Suite struct ModelDisplayNameTests {
    @Test(arguments: [
        ("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"),
        ("claude-haiku-5-5", "Haiku 5.5"), ("claude-fable-5-2", "Fable 5.2"),
        ("claude-opus-5", "Opus 5"), ("claude-opus-4-1-20250805", "Opus 4.1"),
        ("claude-sonnet-5-5[1m]", "Sonnet 5.5"),
        ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable"), ("Opus", "Opus"),
        ("gpt-6.2-sol", "gpt-6.2-sol"), ("  gpt-6.2-sol \n", "gpt-6.2-sol"),
        ("claude-3-5-sonnet-20241022", "claude-3-5-sonnet-20241022"), ("claude-opus-x", "claude-opus-x"),
        ("claude-opus-5-5-5-5", "claude-opus-5-5-5-5"),
    ])
    func table(_ id: String, _ expected: String) {
        #expect(ModelNames.display(id) == expected)
    }

    @Test(arguments: [nil, "", "   ", "\n"] as [String?])
    func blankIsNil(_ id: String?) {
        #expect(ModelNames.display(id) == nil)
    }
}

@Suite struct HarnessLabelTests {
    @Test func labelsByAgentAndOrigin() {
        #expect(Harness.label(agent: "claude", origin: .unknown) == "Claude Code")
        #expect(Harness.label(agent: "claude", origin: .cli) == "Claude Code")
        #expect(Harness.label(agent: "codex", origin: .cli) == "Codex CLI")
        #expect(Harness.label(agent: "codex", origin: .vscode) == "Codex · VS Code")
        #expect(Harness.label(agent: "codex", origin: .unknown) == "Codex")
    }

    @Test func aLiveSessionUsesItsOriginatorThenItsTerminal() {
        var s = session("c")
        #expect(s.harnessLabel == "Claude Code")
        s.tty = "ttys001"
        #expect(s.harnessLabel == "Claude Code")

        s.agent = "codex"
        s.tty = nil
        #expect(s.harnessLabel == "Codex")  // no terminal, no rollout: nothing to go on
        s.tty = "?"
        #expect(s.harnessLabel == "Codex")
        s.tty = "ttys001"
        #expect(s.harnessLabel == "Codex CLI")  // a terminal and no rollout yet: assume the CLI

        s.originator = "codex_vscode"
        #expect(s.harnessLabel == "Codex · VS Code")  // the rollout outranks the terminal guess
        s.originator = "codex-tui"
        s.tty = nil
        #expect(s.harnessLabel == "Codex CLI")
        s.originator = "codex_exec"
        s.tty = nil
        #expect(s.harnessLabel == "Codex CLI")  // `codex exec` is a terminal tool
        s.originator = "something_else"
        s.tty = "ttys001"
        #expect(s.harnessLabel == "Codex")  // a rollout was read and is neither
    }

    @Test func aHistoryEntryUsesItsOrigin() {
        func entry(_ agent: String, _ origin: CodexOrigin) -> HistoryEntry {
            HistoryEntry(id: "a", agent: agent, cwd: "/w", title: "t", lastActive: t0, origin: origin)
        }
        #expect(entry("claude", .unknown).harnessLabel == "Claude Code")
        #expect(entry("codex", .cli).harnessLabel == "Codex CLI")
        #expect(entry("codex", .vscode).harnessLabel == "Codex · VS Code")
        #expect(entry("codex", .unknown).harnessLabel == "Codex")
    }

    @Test func modelLabelsUseTheDisplayNames() {
        var s = session("m")
        #expect(s.modelLabel == nil)
        s.model = "claude-sonnet-5-5"
        #expect(s.modelLabel == "Sonnet 5.5")
        var e = HistoryEntry(id: "a", cwd: "/w", title: "t", lastActive: t0)
        #expect(e.modelLabel == nil)
        e.model = "gpt-6.2-sol"
        #expect(e.modelLabel == "gpt-6.2-sol")
    }
}

@Suite struct CodexOriginatorTests {
    @Test(arguments: [
        ("codex-tui", CodexOrigin.cli), ("codex_cli_rs", .cli), ("codex-cli", .cli), ("Codex-TUI", .cli),
        ("codex_vscode", .vscode), ("codex-vscode", .vscode), ("VSCode", .vscode),
        ("codex_exec", .cli), ("Codex-Exec", .cli), ("", .unknown), ("something", .unknown),
        // Only the codex exec originator is the CLI; a name that merely contains "exec" is not.
        ("my_executor", .unknown), ("vendor-exec-runner", .unknown), ("codex_exec_rs", .cli),
    ])
    func originatorMapsToAnOrigin(_ originator: String, _ expected: CodexOrigin) {
        #expect(CodexOrigin(originator: originator) == expected)
    }

    @Test func nilOriginatorIsUnknown() {
        #expect(CodexOrigin(originator: nil) == .unknown)
    }

    @Test func rolloutHeadGivesTheRawOriginator() {
        #expect(CodexHistory.rolloutOriginator(path: Files.rollout(originator: "codex-tui").path) == "codex-tui")
        #expect(CodexHistory.rolloutOriginator(path: Files.rollout(originator: "codex_vscode").path) == "codex_vscode")
        #expect(CodexHistory.rolloutOriginator(path: Files.rollout(originator: "codex_exec").path) == "codex_exec")
    }

    @Test func aFirstLineLongerThanTheCapStillYieldsAnEarlyOriginator() {
        let big = Files.rollout(originator: "codex-tui", pad: CodexHistory.rolloutHeadSize * 2)
        #expect(CodexHistory.rolloutOriginator(path: big.path) == "codex-tui")
    }

    @Test func missingOrGarbledFirstLinesAreUnknown() {
        #expect(CodexHistory.rolloutOriginator(path: nil) == nil)
        #expect(CodexHistory.rolloutOriginator(path: "") == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.dir.appendingPathComponent("nope.jsonl").path) == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.write("").path) == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.write("not json at all\n").path) == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.rollout(originator: nil).path) == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.write(#"{"type":"session_meta","payload":{"originator":"codex-tui"#).path) == nil)
        #expect(CodexHistory.rolloutOriginator(path: Files.write(#"{"type":"session_meta","payload":{"originator":""}}"# + "\n").path) == nil)
        #expect(CodexOrigin(originator: CodexHistory.rolloutOriginator(path: Files.write("{{{\n").path)) == .unknown)
    }

    @Test func anOriginatorOnALaterLineIsIgnored() {
        let later = Files.write(#"{"type":"turn_context"}"# + "\n" + Files.sessionMeta(originator: "codex-tui"))
        #expect(CodexHistory.rolloutOriginator(path: later.path) == nil)
    }

    @Test func anOriginatorBeyondTheCapIsUnknown() {
        let pad = String(repeating: "p", count: CodexHistory.rolloutHeadSize + 100)
        let line = #"{"type":"session_meta","payload":{"pad":"\#(pad)","originator":"codex-tui"}}"# + "\n"
        let origin = CodexHistory.rolloutOriginator(path: Files.write(line).path)
        #expect(origin == nil)
        #expect(CodexOrigin(originator: origin) == .unknown)
    }

    @Test func anEscapedOriginatorIsRejected() {
        let url = Files.write(#"{"type":"session_meta","payload":{"originator":"codex\"tui"}}"# + "\n")
        #expect(CodexHistory.rolloutOriginator(path: url.path) == nil)
    }
}

@Suite struct CodexThreadDetailsTests {
    private func fixture(source: String = "vscode", originator: String?, model: String? = "gpt-6.2-sol") -> (CodexFixture, URL) {
        let rollout = Files.rollout(originator: originator)
        let f = CodexFixture()
        f.thread("t1", title: "Thread", ms: 5)
        f.exec("UPDATE threads SET source = '\(source)', model = \(model.map { "'\($0)'" } ?? "NULL"), rollout_path = '\(rollout.path)' WHERE id = 't1'")
        f.close()
        return (f, rollout)
    }

    @Test func sourceVSCodeWithACLIOriginatorIsCLI() throws {
        let (f, _) = fixture(source: "vscode", originator: "codex-tui")
        let entry = try #require(CodexHistory.load(db: f.db).first)
        #expect(entry.origin == .cli)
        #expect(entry.originator == "codex-tui")
        #expect(entry.harnessLabel == "Codex CLI")
    }

    @Test func aVSCodeOriginatorIsVSCode() throws {
        let (f, _) = fixture(source: "cli", originator: "codex_vscode")  // source is not consulted
        let entry = try #require(CodexHistory.load(db: f.db).first)
        #expect(entry.origin == .vscode)
        #expect(entry.harnessLabel == "Codex · VS Code")
    }

    @Test func aThreadWithoutAReadableRolloutIsUnknown() throws {
        let f = CodexFixture()
        f.thread("t1", title: "Thread", ms: 5)
        f.exec("UPDATE threads SET source = 'vscode', rollout_path = '/nonexistent/rollout.jsonl' WHERE id = 't1'")
        f.thread("t2", title: "Other", ms: 4)
        f.close()
        let rows = CodexHistory.load(db: f.db)
        #expect(rows.map(\.origin) == [.unknown, .unknown])
        #expect(rows.map(\.harnessLabel) == ["Codex", "Codex"])
    }

    @Test func historyCarriesTheDatabaseModel() throws {
        let (f, _) = fixture(originator: "codex-tui", model: "gpt-6.2-sol")
        #expect(try #require(CodexHistory.load(db: f.db).first).modelLabel == "gpt-6.2-sol")
        let (g, _) = fixture(originator: "codex-tui", model: nil)
        #expect(try #require(CodexHistory.load(db: g.db).first).modelLabel == nil)
        let (h, _) = fixture(originator: "codex-tui", model: "")
        #expect(try #require(CodexHistory.load(db: h.db).first).modelLabel == nil)
    }

    @Test func aDatabaseWithoutModelOrRolloutColumnsStillLists() {
        let f = CodexFixture(schema: """
            CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT,
              cwd TEXT, updated_at_ms INTEGER, updated_at INTEGER, archived INTEGER NOT NULL DEFAULT 0)
            """)
        f.thread("a", title: "A", ms: 1)
        f.close()
        let rows = CodexHistory.load(db: f.db)
        #expect(rows.map(\.id) == ["a"])
        #expect(rows.first?.model == nil)
        #expect(rows.first?.origin == .unknown)
        #expect(TitleLookup.details(agent: "codex", id: "a", transcriptPath: nil, db: f.db) == nil)
    }

    @Test func liveLookupReadsTheModelAndOriginatorFromTheDatabaseAndRollout() {
        let (f, _) = fixture(originator: "codex-tui")
        let d = TitleLookup.details(agent: "codex", id: "t1", transcriptPath: nil, db: f.db)
        #expect(d == TitleLookup.Details(model: "gpt-6.2-sol", originator: "codex-tui", launchCwd: "/w"))
    }

    @Test func liveLookupPrefersTheHookRolloutPathAndFallsBackToTheDatabaseOne() {
        let (f, _) = fixture(originator: "codex-tui")
        let hooked = Files.rollout(originator: "codex_vscode")
        #expect(TitleLookup.details(agent: "codex", id: "t1", transcriptPath: hooked.path, db: f.db)?.originator == "codex_vscode")
        let missing = Files.dir.appendingPathComponent("gone.jsonl").path
        #expect(TitleLookup.details(agent: "codex", id: "t1", transcriptPath: missing, db: f.db)?.originator == "codex-tui")
    }

    @Test func liveLookupHasNothingForAnUnknownThreadOrAgent() {
        let (f, _) = fixture(originator: "codex-tui")
        #expect(TitleLookup.details(agent: "codex", id: "nope", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.details(agent: "codex", id: "", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.details(agent: "gemini", id: "t1", transcriptPath: nil, db: f.db) == nil)
    }
}

@Suite struct ClaudeModelTests {
    typealias F = TranscriptFixture
    private func assistant(_ model: String?) -> String {
        var message: [String: Any] = ["role": "assistant", "content": [["type": "text", "text": "hi"]]]
        if let model { message["model"] = model }
        return F.json(["type": "assistant", "message": message])
    }
    private func transcript(_ lines: [String]) -> URL { Files.write(F.text(lines)) }

    @Test func theNewestAssistantModelWins() {
        let url = transcript([F.user("hi"), assistant("claude-opus-5-5"), F.user("again"), assistant("claude-sonnet-5-5"), F.aiTitle("T")])
        #expect(Transcript.lastModel(url) == "claude-sonnet-5-5")
    }

    @Test func placeholderAndMissingModelsAreSkipped() {
        let url = transcript([assistant("claude-haiku-5-5"), assistant("<synthetic>"), assistant(nil), assistant("")])
        #expect(Transcript.lastModel(url) == "claude-haiku-5-5")
        #expect(Transcript.lastModel(transcript([F.user("hi"), F.aiTitle("T")])) == nil)
        #expect(Transcript.lastModel(Files.dir.appendingPathComponent("none.jsonl")) == nil)
    }

    @Test func onlyTheTailIsRead() {
        let url = transcript([assistant("claude-opus-5-5"), F.filler(Transcript.tailSize + 10).trimmingCharacters(in: .newlines), F.user("x")])
        #expect(Transcript.lastModel(url) == nil)
    }

    @Test func aPartialLastLineIsIgnored() {
        let url = Files.write(F.text([assistant("claude-opus-5-5")]) + #"{"type":"assistant","message":{"model":"claude-sonnet-5-5""#)
        #expect(Transcript.lastModel(url) == "claude-opus-5-5")
    }

    @Test func lookupReadsTheTranscriptTail() {
        let url = transcript([assistant("opus")])
        #expect(TitleLookup.details(agent: "claude", id: "s", transcriptPath: url.path)?.model == "opus")
        #expect(TitleLookup.details(agent: "claude", id: "s", transcriptPath: nil) == nil)
        #expect(TitleLookup.details(agent: "claude", id: "s", transcriptPath: url.deletingPathExtension().path) == nil)
    }

    @Test func historyEntriesCarryTheTranscriptModel() throws {
        let root = F.tempDir()
        let project = root.appendingPathComponent("-w", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        F.write(F.text([F.user("do it", cwd: "/w"), assistant("claude-opus-5-5")]), to: project.appendingPathComponent("s1.jsonl"))
        let (entries, _) = HistoryStore.scan(root: root, cache: ScanCache())
        let entry = try #require(entries.first)
        #expect(entry.modelLabel == "Opus 5.5")
        #expect(entry.harnessLabel == "Claude Code")
    }
}

@Suite struct StoreModelHarnessTests {
    init() { _ = TestEnv.support }

    private func store(_ details: [TitleLookup.Details?]) -> (SessionStore, () -> Int) {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var n = 0
        store.detailsLookup = { _, _, _ in
            defer { n += 1 }
            return details[min(n, details.count - 1)]
        }
        return (store, { n })
    }

    @Test func aPayloadModelIsUsedAndBeatsTheLookup() {
        let (st, _) = store([.init(model: "claude-haiku-5-5")])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["model": "claude-opus-5-5"]))
        #expect(st.sessions["a"]?.modelLabel == "Opus 5.5")
    }

    @Test func theLookupFillsAndRefreshesTheModelWhenThePayloadHasNone() {
        let (st, _) = store([.init(model: "claude-opus-5-5"), .init(model: "claude-sonnet-5-5"), nil])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        #expect(st.sessions["a"]?.modelLabel == "Opus 5.5")
        st.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        #expect(st.sessions["a"]?.modelLabel == "Sonnet 5.5")
        st.ingest(agentEnvelope("UserPromptSubmit", session: "a", ts: 3))  // nothing found: keep the last one
        #expect(st.sessions["a"]?.modelLabel == "Sonnet 5.5")
    }

    @Test func aPayloadModelOnAnyEventUpdatesTheModel() {
        let (st, _) = store([nil])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["model": "sonnet"]))
        st.ingest(agentEnvelope("PreToolUse", session: "a", ts: 2, extra: ["model": "opus"]))
        #expect(st.sessions["a"]?.modelLabel == "Opus")
    }

    @Test func theLookupRunsOnlyAtTheTitleRefreshPoints() {
        let (st, calls) = store([.init(model: "opus")])
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        for (i, name) in ["PreToolUse", "PostToolUse", "Notification"].enumerated() {
            st.ingest(agentEnvelope(name, session: "a", ts: Double(i + 2)))
        }
        #expect(calls() == 1)
        st.ingest(agentEnvelope("UserPromptSubmit", session: "a", ts: 10))
        st.ingest(agentEnvelope("Stop", session: "a", ts: 11))
        #expect(calls() == 3)
    }

    @Test func aCodexSessionTakesItsOriginatorFromTheLookup() {
        let (st, _) = store([.init(model: "gpt-6.2-sol", originator: "codex-tui")])
        st.ingest(agentEnvelope("SessionStart", session: "c", agent: "codex", ts: 1, extra: ["model": "gpt-6.2-sol"]))
        let s = st.sessions["c"]
        #expect(s?.harnessLabel == "Codex CLI")
        #expect(s?.modelLabel == "gpt-6.2-sol")
        #expect(s?.originator == "codex-tui")
    }

    @Test func aCodexSessionWithATerminalAndNoRolloutIsTheCLI() {
        let (st, _) = store([nil])
        st.ingest(agentEnvelope("SessionStart", session: "c", agent: "codex", ts: 1, tty: "ttys004"))
        st.ingest(agentEnvelope("SessionStart", session: "v", agent: "codex", ts: 1))
        #expect(st.sessions["c"]?.harnessLabel == "Codex CLI")
        #expect(st.sessions["v"]?.harnessLabel == "Codex")
    }

    @Test func noLookupInstalledLeavesTheModelToThePayload() {
        let st = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        st.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["model": "claude-fable-5-2"]))
        #expect(st.sessions["a"]?.modelLabel == "Fable 5.2")
        st.ingest(agentEnvelope("SessionStart", session: "b", ts: 1))
        #expect(st.sessions["b"]?.modelLabel == nil)
    }

    @Test func theLookupInstalledInTheAppHasTheStoreShape() {
        let lookup: (String, String, String?) -> TitleLookup.Details? = TitleLookup.details
        _ = lookup
    }

    /// Returns once the main queue has run every deferral timer: a later-deadline item on the same
    /// queue runs after them, however slow the machine is (a fixed sleep only guessed at that).
    @MainActor
    private func pastDeferralTimers(of store: SessionStore) async {
        await withCheckedContinuation { c in
            DispatchQueue.main.asyncAfter(deadline: .now() + store.jumpDeferralLimit + 0.1) { c.resume() }
        }
    }

    // The deferral's timer fires on the main queue, so these run there too: `calls` and `jobs` are
    // never touched from two threads.
    @MainActor
    @Test func aJumpStuckBehindSlowOriginMetadataGoesAheadAfterTheLimit() async {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.jumpDeferralLimit = 0.05
        store.detailsLookup = { _, _, _ in .init(originator: "codex-tui") }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1, tty: "ttys004"))
        var calls = 0
        let jumped: AgentSession? = await withCheckedContinuation { c in
            #expect(store.deferJumpIfNeeded("a") { calls += 1; c.resume(returning: $0) })  // the fence never runs
        }
        #expect(jumped?.id == "a")
        #expect(jumped?.originator == nil)
        #expect(jumped?.origin == .cli)
        #expect(jumped?.jumpMetadataPending == true)
        jobs.forEach { $0() }  // a late fence must not jump a second time
        #expect(calls == 1)
    }

    @MainActor
    @Test func aJumpDeliveredBeforeTheLimitRunsOnceAndAReplacedSessionNeverJumps() async {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.jumpDeferralLimit = 0.05
        store.detailsLookup = { _, _, _ in nil }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        var calls = 0
        #expect(store.deferJumpIfNeeded("a") { _ in calls += 1 })
        jobs[1]()
        #expect(calls == 1)
        await pastDeferralTimers(of: store)
        #expect(calls == 1)  // the timer finds the jump already made

        store.ingest(agentEnvelope("Stop", session: "a", agent: "codex", ts: 2))
        #expect(store.deferJumpIfNeeded("a") { _ in calls += 1 })
        store.remove("a")
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 3))
        await pastDeferralTimers(of: store)
        #expect(calls == 1)  // the session was replaced, so there is nothing to jump to
    }

    @MainActor
    @Test func aJumpReadsAgainForARunWithNoTerminalWhoseRolloutAppearedLate() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var rollout: TitleLookup.Details?
        var reads = 0
        store.detailsLookup = { _, _, _ in reads += 1; return rollout }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        #expect(store.sessions["a"]?.origin == .unknown)
        #expect(reads == 1)
        rollout = .init(originator: "codex_vscode")
        #expect(!store.deferJumpIfNeeded("a") { _ in })  // settled before the click proceeds
        #expect(reads == 2)
        #expect(store.sessions["a"]?.origin == .vscode)
    }

    @MainActor
    @Test func aRunWithNoRolloutIsReadOncePerClickAndStaysUnknown() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var reads = 0
        store.detailsLookup = { _, _, _ in reads += 1; return nil }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        #expect(!store.deferJumpIfNeeded("a") { _ in })
        #expect(!store.deferJumpIfNeeded("a") { _ in })
        #expect(reads == 3)
        #expect(store.sessions["a"]?.origin == .unknown)
    }

    /// The re-read must carry a newer revision than the first read, or a lookup that recorded only a
    /// branch (so the originator slot is already current) would discard the originator found later.
    @MainActor
    @Test func aLateOriginatorIsAppliedEvenAfterAnEarlierReadRecordedOnlyABranch() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var rollout = TitleLookup.Details(branch: "main")
        store.detailsLookup = { _, _, _ in rollout }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        #expect(store.sessions["a"]?.originator == nil)
        rollout = .init(originator: "codex_vscode")
        #expect(!store.deferJumpIfNeeded("a") { _ in })
        #expect(store.sessions["a"]?.origin == .vscode)
    }

    @MainActor
    @Test func aJumpDoesNotReadAgainForASessionWithATerminal() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var reads = 0
        store.detailsLookup = { _, _, _ in reads += 1; return nil }  // no originator, so only the terminal rules it out
        store.ingest(agentEnvelope("SessionStart", session: "tty", agent: "codex", ts: 1, tty: "ttys004"))
        #expect(store.sessions["tty"]?.originator == nil)
        #expect(store.sessions["tty"]?.origin == .cli)
        let before = reads
        #expect(!store.deferJumpIfNeeded("tty") { _ in })
        #expect(reads == before)
    }

    @MainActor
    @Test func aJumpDoesNotReadAgainForASessionWhoseOriginatorIsKnown() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var reads = 0
        store.detailsLookup = { _, _, _ in reads += 1; return .init(originator: "codex_cli_rs") }
        store.ingest(agentEnvelope("SessionStart", session: "known", agent: "codex", ts: 1))
        let before = reads
        #expect(!store.deferJumpIfNeeded("known") { _ in })
        #expect(reads == before)
    }

    @MainActor
    @Test func aClaudeJumpNeverReadsTheRolloutAgain() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        var reads = 0
        store.detailsLookup = { _, _, _ in reads += 1; return nil }
        store.ingest(agentEnvelope("SessionStart", session: "c", ts: 1))
        let before = reads
        #expect(!store.deferJumpIfNeeded("c") { _ in })
        #expect(reads == before)
    }
}

@Suite struct CodexResumeByRolloutTests {
    @Test func aCLIRolloutResumesWithCodexResumeEvenWhenSourceSaysVSCode() throws {
        let rollout = Files.rollout(originator: "codex-tui")
        let f = CodexFixture()
        f.thread("019a-b", title: "Thread", ms: 5)
        f.exec("UPDATE threads SET source = 'vscode', rollout_path = '\(rollout.path)' WHERE id = '019a-b'")
        f.close()
        let entry = try #require(CodexHistory.load(db: f.db).first)

        let rec = JumpRecorder()
        rec.handlers = ["vscode"]  // VS Code is installed; the origin still wins
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        Jumper.resume(entry, io: rec.io)
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("cd -- '/work/app' && '/opt/homebrew/bin/codex' resume 019a-b"))
    }

    @Test func aVSCodeRolloutResumesInTerminalNotTheExtension() throws {
        let rollout = Files.rollout(originator: "codex_vscode")
        let f = CodexFixture()
        f.thread("019a-b", title: "Thread", ms: 5)
        f.exec("UPDATE threads SET source = 'cli', rollout_path = '\(rollout.path)' WHERE id = '019a-b'")
        f.close()
        let entry = try #require(CodexHistory.load(db: f.db).first)

        let rec = JumpRecorder()
        rec.handlers = ["vscode"]
        rec.codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
        Jumper.resume(entry, io: rec.io)
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("cd -- '/work/app' && '/opt/homebrew/bin/codex' resume 019a-b"))
    }
}

@Suite struct LiveCodexJumpTests {
    private func live(originator: String?, tty: String? = nil, env: [String: String] = [:]) -> AgentSession {
        var s = AgentSession(id: "019a-b", at: t0)
        s.agent = "codex"
        s.cwd = "/work/app"
        s.originator = originator
        s.tty = tty
        s.env = env
        return s
    }

    private func recorder(handler: Bool = true) -> JumpRecorder {
        let rec = JumpRecorder()
        if handler { rec.handlers = ["vscode"] }
        return rec
    }

    private func io(_ rec: JumpRecorder, found: CodexTerminals.Terminal?) -> JumpIO {
        var io = rec.io
        io.findLiveCodex = { _, done in done(found.map { .found($0, evidence: .exact) } ?? .missing) }
        return io
    }

    @Test func aCLISessionWithoutATUINeverOpensVSCodeOrTheApp() {
        let rec = recorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(originator: "codex-tui", env: ["TERM_PROGRAM": "iTerm.app"]), io: io(rec, found: nil)) {
            outcomes.append($0)
        }
        #expect(rec.urls.isEmpty)
        #expect(rec.apps.isEmpty)
        #expect(outcomes == [.codexTerminalClosed])
    }

    @Test func aCLISessionWithNoTerminalInfoAndNoTUIOffersResume() {
        let rec = recorder()
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(originator: "codex-tui"), io: io(rec, found: nil)) { outcomes.append($0) }
        #expect(rec.urls.isEmpty)
        #expect(rec.apps.isEmpty)
        #expect(outcomes == [.codexTerminalClosed])
    }

    @Test func aCLISessionWithItsTUIFoundTakesTheTerminalPath() {
        let rec = recorder()
        let found = CodexTerminals.Terminal(pid: 9, tty: "ttys004", bundle: "com.apple.Terminal")
        Jumper.jump(to: live(originator: nil, tty: "ttys004", env: ["TERM_PROGRAM": "Apple_Terminal"]), io: io(rec, found: found))
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys004"))
    }

    @Test func aVSCodeSessionOpensTheThread() {
        let rec = recorder(handler: false)  // the rollout decides, whatever handles vscode://
        Jumper.jump(to: live(originator: "codex_vscode"), io: rec.io)
        #expect(rec.urls.map(\.absoluteString) == ["vscode://file/work/app"])
        #expect(rec.apps.isEmpty)
    }

    @Test(arguments: [true, false])
    func anUnknownSessionWithoutATtyNeverOpensVSCode(handler: Bool) {
        let rec = recorder(handler: handler)
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: live(originator: nil), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.untouched)
    }
}

@Suite struct ClaudeRecordedBranchTests {
    private func transcript(_ text: String) -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-rec-\(UUID().uuidString).jsonl")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private let none = FileManager.default.temporaryDirectory.appendingPathComponent("none-\(UUID().uuidString).sqlite")

    @Test func detailsCarryTheTranscriptsRecordedBranchWithOrWithoutAModel() {
        let user = #"{"type":"user","cwd":"/w","gitBranch":"feature/old","message":{"role":"user","content":"hi"}}"#
        let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-1","content":"ok"}}"#
        let both = TitleLookup.details(agent: "claude", id: "a", transcriptPath: transcript(user + "\n" + reply + "\n"), db: none)
        #expect(both == TitleLookup.Details(model: "claude-opus-5-1", branch: "feature/old"))
        let branchOnly = TitleLookup.details(agent: "claude", id: "a", transcriptPath: transcript(user + "\n"), db: none)
        #expect(branchOnly == TitleLookup.Details(branch: "feature/old"))
    }

    @Test func aTranscriptWithNeitherGivesNothing() {
        let user = #"{"type":"user","cwd":"/w","message":{"role":"user","content":"hi"}}"#
        #expect(TitleLookup.details(agent: "claude", id: "a", transcriptPath: transcript(user + "\n"), db: none) == nil)
        #expect(TitleLookup.details(agent: "claude", id: "a", transcriptPath: "/nonexistent/x.jsonl", db: none) == nil)
        #expect(TitleLookup.details(agent: "claude", id: "a", transcriptPath: nil, db: none) == nil)
        #expect(TitleLookup.details(agent: "claude", id: "a", transcriptPath: "/x/not-a-transcript.txt", db: none) == nil)
    }
}
