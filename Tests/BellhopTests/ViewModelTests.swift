import Foundation
import Testing
@testable import Bellhop

/// The words and numbers the island shows, as pure functions of the sessions.
@Suite struct ViewModelTests {
    init() { _ = TestEnv.support }

    // MARK: Helpers

    private func working(tool: String, input: [String: Any] = [:], id: String = "s1") -> AgentSession {
        var s = session(id)
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("PreToolUse", ["tool_name": tool, "tool_input": input])])
        return s
    }

    private func yourTurn(_ message: String, id: String = "s1") -> AgentSession {
        var s = session(id)
        run(&s, [("UserPromptSubmit", ["prompt": "go"]), ("Stop", ["last_assistant_message": message])])
        return s
    }

    private func question(options: [String] = ["Global", "This project", "Ask each time"],
                          id: String = "s1") -> AgentSession {
        var s = session(id)
        let opts = options.map { ["label": $0] }
        run(&s, [("PreToolUse", ["tool_name": "AskUserQuestion", "tool_input": [
            "questions": [["question": "Install the hooks?", "options": opts]],
        ]])])
        return s
    }

    private func permission() -> AgentSession {
        var s = session()
        run(&s, [("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "npm run migrate"]])])
        return s
    }

    private func withChildren(_ s: AgentSession, agents: [(String, String?, Double)] = [],
                              shells: [(String, Double)] = []) -> AgentSession {
        var s = s
        // Newest first, as the model keeps them.
        s.subagents = agents.enumerated().map { Subagent(id: "a\($0.offset)", type: $0.element.0, description: $0.element.1,
                                                          startedAt: at($0.element.2)) }
        s.shells = shells.enumerated().map { BackgroundShell(id: "s\($0.offset)", command: $0.element.0, startedAt: at($0.element.1)) }
        return s
    }

    // MARK: Activity line

    @Test func workingVerbsFollowTheTool() {
        let cases: [(tool: String, input: [String: Any], verb: String, text: String)] = [
            ("Edit", ["file_path": "/p/IslandController.swift"], "Editing", "IslandController.swift"),
            ("Write", ["file_path": "/p/a.txt"], "Editing", "a.txt"),
            ("MultiEdit", ["file_path": "/p/b.txt"], "Editing", "b.txt"),
            ("NotebookEdit", ["file_path": "/p/n.ipynb"], "Editing", "n.ipynb"),
            ("Read", ["file_path": "/p/r.md"], "Reading", "r.md"),
            ("Bash", ["command": "npm test\nsecond"], "Running", "npm test"),
            ("Grep", ["pattern": "foo"], "Searching", "“foo”"),
            ("Glob", ["pattern": "**/*.swift"], "Searching", "**/*.swift"),
            ("WebFetch", ["url": "https://example.com/x"], "Fetching", "example.com"),
            ("WebSearch", ["query": "swiftui canvas"], "Searching the web", "swiftui canvas"),
            ("mcp__linear__get_issue", ["description": "ENG-1"], "linear · get_issue", "ENG-1"),
        ]
        for c in cases {
            let a = RowText.activity(working(tool: c.tool, input: c.input))
            #expect(a.verb == c.verb, "\(c.tool)")
            #expect(a.text == c.text, "\(c.tool)")
            #expect(a.mono, "\(c.tool)")
        }
    }

    @Test func todoWriteIsPlanningWithNoTarget() {
        #expect(RowText.activity(working(tool: "TodoWrite")) == RowText.Activity(verb: "Planning"))
    }

    @Test func noToolIsThinking() {
        var s = session()
        run(&s, [("UserPromptSubmit", ["prompt": "go"])])
        #expect(RowText.activity(s) == RowText.Activity(text: "Thinking"))
    }

    @Test func agentCallWithoutSubagentsIsDelegating() {
        let s = working(tool: "Agent", input: ["description": "Map timing", "subagent_type": "Explore"])
        let a = RowText.activity(s)
        #expect(a.verb == "Delegating")
        #expect(a.text == "Map timing")
    }

    @Test func foregroundAgentCallWithTwoSubagentsWaitsOnThem() {
        var s = session()
        run(&s, [
            ("UserPromptSubmit", ["prompt": "go"]),
            ("PreToolUse", ["tool_name": "Agent", "tool_use_id": "t1", "tool_input": ["description": "x"]]),
            ("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"]),
            ("SubagentStart", ["agent_id": "a2", "agent_type": "Explore"]),
        ])
        #expect(RowText.activity(s) == RowText.Activity(verb: "Waiting on 2 agents"))
    }

    @Test func aBackgroundAgentCallStillShowsTheCountWhileItsToolIsAgent() {
        var s = session()
        run(&s, [
            ("UserPromptSubmit", ["prompt": "go"]),
            ("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"]),
            ("PreToolUse", ["tool_name": "Agent", "tool_use_id": "t1",
                            "tool_input": ["description": "x", "run_in_background": true]]),
        ])
        #expect(RowText.activity(s).verb == "Waiting on 1 agent")
    }

    @Test func subagentsAloneKeepASessionWorkingAndSayHowMany() {
        // The main thread stopped, two background subagents still run.
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", ts: 1, cwd: "/tmp/p"))
        store.ingest(envelope("Stop", ts: 2, extra: ["last_assistant_message": "Launched."]))
        store.ingest(envelope("SubagentStart", ts: 3, extra: ["agent_id": "a1", "agent_type": "Explore"]))
        store.ingest(envelope("SubagentStart", ts: 4, extra: ["agent_id": "a2", "agent_type": "Explore"]))
        let sessions = store.ordered
        let s = sessions[0]

        #expect(s.phase == .working)
        #expect(RowText.activity(s) == RowText.Activity(verb: "2 agents working"))
        #expect(s.phase.tintHex == Theme.workingHex)  // blue, not the your-turn green
        #expect(RowText.headerRight(sessions) == RowText.HeaderCount(text: "1 working", phase: .working))
        #expect(store.runningSubagentTotal == 2)
        #expect(RowText.headerLeft(sessionCount: sessions.count, agents: store.runningSubagentTotal) == "1 session · 2 agents")
        #expect(RowText.wingCount(sessions) == RowText.WingCount(count: 1, phase: .working, pulses: false))
    }

    @Test func yourTurnShowsTheFirstSentence() {
        #expect(RowText.activity(yourTurn("Fixed: the parser skips the cut line. All 42 tests pass.")).text
                == "Fixed: the parser skips the cut line.")
        #expect(RowText.activity(session()).text == "Waiting for your first prompt")
        #expect(RowText.activity(session()).style == .dim)
    }

    @Test func firstSentenceRules() {
        let cases: [(String, String)] = [
            ("One. Two.", "One."),
            ("Really? Yes.", "Really?"),
            ("Done! Next.", "Done!"),
            ("No terminator here", "No terminator here"),
            ("v1.2 shipped. Next", "v1.2 shipped."),  // a dot inside a token is not a sentence end
            ("Only one.", "Only one."),
            ("", ""),
        ]
        for (input, expected) in cases { #expect(RowText.firstSentence(input) == expected, "\(input)") }
    }

    @Test func needsYouShowsTheQuestionStrongly() {
        let a = RowText.activity(question())
        #expect(a.text == "Install the hooks?")
        #expect(a.style == .strong)
        #expect(RowText.activity(permission()).text == "Allow Bash?")
    }

    @Test func aSubagentQuestionNamesItsAgentType() {
        var s = session()
        run(&s, [("PreToolUse", ["agent_id": "a1", "agent_type": "Explore", "tool_name": askQuestion["tool_name"]!,
                                "tool_input": askQuestion["tool_input"]!])])
        #expect(s.phase == .attention)
        #expect(RowText.activity(s).text.hasPrefix("Explore asks: "))
    }

    @Test func aCodexWorkerPermissionNamesTheDisambiguatedWorker() throws {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: 1))
        store.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: 2,
                                   extra: ["agent_id": "first-a123456", "agent_type": "default"]))
        store.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: 3,
                                   extra: ["agent_id": "second-b123456", "agent_type": "default"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "root", agent: "codex", ts: 4,
                                   extra: ["agent_id": "second-b123456", "tool_name": "Bash"]))

        let root = try #require(store.sessions["root"])
        #expect(RowText.activity(root).text == "Subagent b123456 asks: Allow Bash?")
    }

    @Test func errorShowsTheMessageInTheErrorStyle() {
        var s = session()
        run(&s, [("StopFailure", ["error": "rate_limit"])])
        let a = RowText.activity(s)
        #expect(a.text == "rate_limit")
        #expect(a.style == .error)
    }

    // MARK: Option hints and row heights

    @Test func optionHintsText() {
        #expect(RowText.optionHintsText(["Global", "This project", "Ask each time"])
                == "Global · This project · Ask each time")
        #expect(RowText.optionHintsText(["A", "B"]) == "A · B")
        #expect(RowText.optionHintsText([]) == "")
    }

    @Test func rowHeightsAre58And80And78() {
        #expect(Metrics.rowHeight(session()) == 58)
        #expect(Metrics.rowHeight(question()) == 80)
        #expect(Metrics.rowHeight(permission()) == 80)  // the command is its third line
        let kids = withChildren(working(tool: "Edit"), agents: [("Explore", "x", 5)])
        #expect(Metrics.rowHeight(kids) == 58)
        #expect(AgentTreeLayout(session: kids, disclosure: .init()).height == AgentTreeLayout.summaryHeight)
        let shellOnly = withChildren(session(), shells: [("npm run dev", 5)])
        #expect(Metrics.rowHeight(shellOnly) == 78)
        #expect(Metrics.rowHeight(kids, peek: true) == 58)  // no child line in the peek
    }

    @Test func actionHintsAndTheAgentSummaryHaveSeparateSpace() {
        let s = withChildren(question(), agents: [("Explore", "x", 5)])
        #expect(Metrics.rowHeight(s) == 80)
        #expect(AgentTreeLayout(session: s, disclosure: .init()).height == AgentTreeLayout.summaryHeight)
        #expect(s.attention?.hasAction == true)
    }

    @Test func aQuestionWithoutOptionsHasNoThirdLine() {
        let s = question(options: [])
        #expect(s.attention?.hasAction == false)
        #expect(Metrics.rowHeight(s) == 58)
    }

    // MARK: Child line

    @Test func childLineListsAgentsNewestFirstThenShells() {
        let s = withChildren(session(), agents: [("Explore", "Newest", 30), ("Plan", nil, 20)],
                             shells: [("npm run dev", 10), ("tail -f log", 5)])
        let kids = RowText.children(s)
        #expect(kids.items.map(\.label) == ["Newest", "Plan", "npm run dev"])  // description, else type
        #expect(kids.items.map(\.kind) == [.agent, .agent, .shell])
        #expect(kids.overflow == 1)
    }

    @Test func childLineSortsByStartTimeNotByInput() {
        let s = withChildren(session(), agents: [("Explore", "Older", 10), ("Explore", "Newer", 40)])
        #expect(RowText.children(s).items.map(\.label) == ["Newer", "Older"])
    }

    @Test func childLineCapsAtThreeWithAPlusN() {
        let s = withChildren(session(), agents: (0..<6).map { ("Explore", "agent \($0)", Double(100 - $0)) })
        let kids = RowText.children(s)
        #expect(kids.items.count == 3)
        #expect(kids.overflow == 3)
        let exactly = withChildren(session(), agents: (0..<3).map { ("Explore", "agent \($0)", Double($0)) })
        #expect(RowText.children(exactly).overflow == 0)
    }

    @Test func childLineIsAbsentWhenThereAreNoChildren() {
        let kids = RowText.children(session())
        #expect(kids.items.isEmpty)
        #expect(kids.overflow == 0)
        #expect(!Metrics.hasChildren(session()))
    }

    @Test func shellCommandsAreMiddleTruncatedTo28() {
        let long = "swift build -c release --product bellhop --verbose"
        let cut = RowText.truncateMiddle(long, limit: 28)
        #expect(cut.count == 28)
        #expect(cut.contains("…"))
        #expect(cut.hasPrefix("swift build -c"))
        #expect(cut.hasSuffix("--verbose"))
        #expect(RowText.truncateMiddle("npm run dev", limit: 28) == "npm run dev")
        #expect(RowText.truncateMiddle(String(repeating: "x", count: 28), limit: 28).count == 28)
        #expect(RowText.truncateMiddle("first\nsecond", limit: 28) == "first")
        let s = withChildren(session(), shells: [(long, 1)])
        #expect(RowText.children(s).items[0].label.count == 28)
    }

    @Test func anAgentWithNeitherDescriptionNorTypeIsLabelled() {
        let s = withChildren(session(), agents: [("", nil, 1)])
        #expect(RowText.children(s).items[0].label == "subagent")
    }

    // MARK: Header and sections

    @Test func headerLeftTextWithAndWithoutAgents() {
        #expect(RowText.headerLeft(sessionCount: 0, agents: 0) == "No sessions")
        #expect(RowText.headerLeft(sessionCount: 1, agents: 0) == "1 session")
        #expect(RowText.headerLeft(sessionCount: 5, agents: 0) == "5 sessions")
        #expect(RowText.headerLeft(sessionCount: 5, agents: 3) == "5 sessions · 3 agents")
        #expect(RowText.headerLeft(sessionCount: 2, agents: 1) == "2 sessions · 1 agent")
        #expect(RowText.agentCount(1) == "1 agent")
        #expect(RowText.agentCount(2) == "2 agents")
    }

    @Test func headerRightForNeedsYouWorkingAndNeither() {
        let waiting = [question(id: "first"), question(id: "second")]
        #expect(RowText.headerRight(waiting) == RowText.HeaderCount(text: "2 need you", phase: .attention))
        #expect(RowText.headerRight([question()]) == RowText.HeaderCount(text: "1 needs you", phase: .attention))
        #expect(RowText.headerRight([question(), working(tool: "Edit", id: "editing")])?.text == "1 needs you")
        #expect(RowText.headerRight([working(tool: "Edit")]) == RowText.HeaderCount(text: "1 working", phase: .working))
        #expect(RowText.headerRight([yourTurn("Done.", id: "done"), session("ready")]) == nil)
        #expect(RowText.headerRight([]) == nil)
        var failed = session()
        run(&failed, [("StopFailure", ["error": "x"])])
        #expect(RowText.headerRight([failed]) == RowText.HeaderCount(text: "1 needs you", phase: .error))
    }

    @Test func compactHeaderLabelsTheCountWithADistinctSymbolForEachPhase() {
        var failed = session("failed")
        run(&failed, [("StopFailure", ["error": "Timed out"])])
        let mixed = RowText.headerRight([question(), failed], localWaiting: [], compact: true)
        #expect(mixed == RowText.HeaderCount(text: "2", phase: .attention, symbol: "bell"))
        #expect(RowText.headerRight([failed], compact: true) ==
                RowText.HeaderCount(text: "1", phase: .error, symbol: "exclamationmark.circle"))
        let running = (1...12).map { working(tool: "Edit", id: "working-\($0)") }
        #expect(RowText.headerRight(running, compact: true) ==
                RowText.HeaderCount(text: "12", phase: .working, symbol: "hourglass"))
        #expect(RowText.headerRight([], compact: true) == nil)
    }

    @Test func peekBandShowsTheStateWordOrTheCount() {
        #expect(RowText.peekBand(question(), count: 1) == RowText.HeaderCount(text: "Question", phase: .attention))
        #expect(RowText.peekBand(question(), count: 2) == RowText.HeaderCount(text: "2 need you", phase: .attention))
        #expect(RowText.peekBand(yourTurn("Done."), count: 1).text == "Your turn")
    }

    @Test func sectionNamesAndCountsDistinguishReadyAndFinishedRows() {
        let sessions = [question(id: "question"), yourTurn("Done.", id: "done"), yourTurn("Fixed.", id: "fixed"),
                        working(tool: "Edit", id: "editing"), session("ready")]
        let groups = Metrics.groups(sessions)
        #expect(groups.map(\.title) == ["Needs you", "Your turn", "Working"])
        #expect(groups.map(\.sessions.count) == [1, 3, 1])
        #expect(groups.map { $0.sessions.map(\.id) } == [["question"], ["done", "fixed", "ready"], ["editing"]])
        #expect(RowText.sectionTitle(.error) == "Needs you")
        #expect(RowText.sectionTitle(.idle) == "Your turn")
        #expect(groups.map { RowText.sectionCounts($0) } == [
            [.init(title: "Needs you", count: 1)],
            [.init(title: "Your turn", count: 2), .init(title: "Ready", count: 1)],
            [.init(title: "Working", count: 1)],
        ])
    }

    @Test func readyAndFinishedOnlyHeadingsOmitTheOtherLabel() throws {
        let ready = try #require(Metrics.groups([session()]).first)
        let finished = try #require(Metrics.groups([yourTurn("Done.")]).first)
        #expect(RowText.sectionCounts(ready) == [.init(title: "Ready", count: 1)])
        #expect(RowText.sectionCounts(finished) == [.init(title: "Your turn", count: 1)])
    }

    @MainActor @Test func jumpHintsRequireAnActiveLiveList() {
        let ui = IslandUI()
        ui.mode = .expanded
        let waiting = question()
        let labels = RowLabels([waiting])
        let row = SessionRow(session: waiting, ui: ui, labels: labels, referenceDate: nil)
        #expect(row.jumpHint == nil, "hover-only opens and snapshots leave the signal off")

        ui.showsJumpHints = true
        #expect(row.jumpHint == 1)
        #expect(waiting.pillLabel == "question")
        #expect(RowText.optionHintsText(waiting.attention?.options ?? []) == "Global · This project · Ask each time")
        ui.historyOpen = true
        #expect(row.jumpHint == 1, "the history disclosure does not take a digit")
        ui.finderOpen = true
        #expect(row.jumpHint == nil)
        ui.finderOpen = false
        ui.newTaskOpen = true
        #expect(row.jumpHint == nil)
        ui.newTaskOpen = false
        ui.settingsOpen = true
        #expect(row.jumpHint == nil)
        ui.settingsOpen = false
        #expect(SessionRow(session: waiting, ui: ui, labels: labels, inPeek: true, referenceDate: nil).jumpHint == nil)
        ui.mode = .collapsed
        #expect(row.jumpHint == nil)
        ui.mode = .expanded
        ui.showsJumpHints = false
        #expect(row.jumpHint == nil, "resigning focus removes the hint from the existing row")
    }

    // MARK: Row freeze

    private func sessions(_ ids: [(String, Phase)]) -> [AgentSession] {
        ids.enumerated().map { i, pair in
            var s = AgentSession(id: pair.0, at: at(Double(i)))
            s.phase = pair.1
            return s
        }
    }

    @Test func aFrozenRowKeepsItsSlotAndSectionWhenItsPhaseChanges() {
        let before = sessions([("a", .working), ("b", .working), ("c", .yourTurn)])
        let frozen = FrozenOrder(Metrics.groups(before))
        // "a" finishes and "c" starts working: live order would move both.
        let after = sessions([("a", .yourTurn), ("b", .working), ("c", .working)])

        let live = Metrics.groups(after).map { ($0.title, $0.sessions.map(\.id)) }
        #expect(live.map(\.0) == ["Your turn", "Working"])
        #expect(live[0].1 == ["a"])

        let held = Metrics.groups(after, frozen: frozen).map { ($0.title, $0.sessions.map(\.id)) }
        #expect(held.map(\.0) == ["Your turn", "Working"])
        #expect(held[0].1 == ["c"])  // c stays in "Your turn"
        #expect(held[1].1 == ["a", "b"])  // a keeps its slot ahead of b in "Working"
    }

    @Test func sharedRepositorySessionsKeepIdentityAndTargetsDuringHover() {
        var before = sessions([("design", .working), ("tests", .working)])
        for i in before.indices { before[i].cwd = "/tmp/bellhop" }
        before[0].title = "Polish the island"
        before[1].title = "Cover keyboard navigation"
        let labels = RowLabels(before)
        #expect(labels.titles["design"] == "Polish the island")
        #expect(labels.titles["tests"] == "Cover keyboard navigation")
        #expect(labels.metas.values.allSatisfy { $0.folder == nil })

        let frozen = FrozenOrder(Metrics.groups(before))
        var after = before
        after[1].phase = .attention
        after[1].attention = Attention(kind: .question, title: "Which scope?", options: ["Global", "This project"])
        // The store now ranks the attention row first, but the row under the pointer stays put.
        after.reverse()
        let held = Metrics.groups(after, frozen: frozen).flatMap(\.sessions)
        #expect(held.map(\.id) == ["design", "tests"])
        #expect(held[1].phase == .attention)
        let targets = held.map { IslandTarget.jump($0.id) }
        #expect(KeyPolicy.jumpTarget(index: 0, order: targets) == .jump("design"))
        #expect(KeyPolicy.jumpTarget(index: 1, order: targets) == .jump("tests"))
        #expect(RowLabels(held).titles == labels.titles)
        #expect(RowText.optionHintsText(held[1].attention!.options) == "Global · This project")
        #expect(Metrics.groups(after).flatMap(\.sessions).map(\.id) == ["tests", "design"])
    }

    @Test func duplicateLongTitlesPreserveTheirDisambiguators() {
        var rows = sessions([("session-one", .working), ("session-two", .working)])
        for i in rows.indices { rows[i].title = String(repeating: "A long shared session title ", count: 5) }
        let labels = RowLabels(rows)
        #expect(labels.disambiguated == Set(rows.map(\.id)))
        #expect(labels.titles[rows[0].id] != labels.titles[rows[1].id])
        #expect(labels.titles.values.allSatisfy { $0.contains(" · ") })
        rows[1].title = "A distinct title"
        #expect(RowLabels(rows).disambiguated.isEmpty)
    }

    @Test func childRowKeepsItsHeightWhenItGainsAnActionLine() {
        var row = withChildren(working(tool: "Edit"), agents: [("Explore", "Read code", 1)])
        let frozen = FrozenOrder(Metrics.groups([row]))
        row.phase = .attention
        row.attention = Attention(kind: .question, title: "Scope?", options: ["Global", "Project"])
        #expect(Metrics.rowHeight(row, frozen: frozen) == 58)
        #expect(Metrics.rowHeight(row) == 80)
    }

    @Test func theMetaPlacementIsFrozenWithTheHeightAndThawsWithIt() {
        var row = working(tool: "Edit")
        let before = FrozenOrder(Metrics.groups([row]))
        let labels = RowLabels([row])
        #expect(RowMeasure.plan(row, labels: labels, peek: false).placement == .inline)
        #expect(before.placements[row.id] == .inline)
        row.title = String(repeating: "a long title that cannot share its line ", count: 4)
        let longLabels = RowLabels([row])
        #expect(RowMeasure.plan(row, labels: longLabels, peek: false).placement == .below, "the live plan moved the meta down")
        // Frozen: the height still assumes the meta beside the title, so the row draws it there.
        #expect(Metrics.rowHeight(row, labels: longLabels, frozen: before) == Metrics.rowBase)
        #expect(Metrics.metaPlacement(row, peek: false, labels: longLabels, frozen: before) == .inline)
        #expect(RowMeasure.plan(row, labels: longLabels, peek: false, frozen: before).placement == .inline)
        // Thawed: the live height and the live placement agree again.
        #expect(Metrics.metaPlacement(row, peek: false, labels: longLabels, frozen: nil) == .below)
        #expect(Metrics.rowHeight(row, labels: longLabels) == Metrics.rowBase + Metrics.metaLine)
        // The peek is never frozen, and a row the freeze never saw is laid out live.
        #expect(Metrics.metaPlacement(row, peek: true, labels: longLabels, frozen: before)
            == RowMeasure.plan(row, labels: longLabels, peek: true).placement)
        let newcomer = FrozenOrder(Metrics.groups([]))
        #expect(Metrics.metaPlacement(row, peek: false, labels: longLabels, frozen: newcomer) == .below)
    }

    @Test func aFrozenBelowPlacementStaysBelowWhenTheLiveTitleShrinks() {
        var row = working(tool: "Edit")
        row.title = String(repeating: "a long title that cannot share its line ", count: 4)
        let frozen = FrozenOrder(Metrics.groups([row]))
        #expect(frozen.placements[row.id] == .below)
        #expect(Metrics.rowHeight(row, frozen: frozen) == Metrics.rowBase + Metrics.metaLine)
        row.title = "short"
        let labels = RowLabels([row])
        #expect(RowMeasure.plan(row, labels: labels, peek: false).placement == .inline)
        #expect(RowMeasure.plan(row, labels: labels, peek: false, frozen: frozen).placement == .below)
    }

    @Test func frozenHeightKeepsPointerInNextRowWhenOptionsAppear() {
        let before = sessions([("first", .working), ("next", .working)])
        let frozen = FrozenOrder(Metrics.groups(before))
        var after = before
        after[0].phase = .attention
        after[0].attention = Attention(kind: .question, title: "Which scope?", options: ["Global", "Project"])

        // Match the list's top padding, section header, and zero-spacing row stack.
        func nextFrame(_ rows: [AgentSession], frozen: FrozenOrder?) -> CGRect {
            var y = Metrics.listPadTop
            for group in Metrics.groups(rows, frozen: frozen) {
                y += Metrics.sectionHeader
                for row in group.sessions {
                    let height = Metrics.rowHeight(row, frozen: frozen)
                    if row.id == "next" { return CGRect(x: 0, y: y, width: Metrics.expandedWidth, height: height) }
                    y += height
                }
                y += Metrics.sectionGap
            }
            return .zero
        }
        let original = nextFrame(before, frozen: frozen)
        let pointer = CGPoint(x: 20, y: original.minY + 1)
        #expect(original.contains(pointer))
        #expect(nextFrame(after, frozen: frozen) == original)
        #expect(nextFrame(after, frozen: frozen).contains(pointer))
        #expect(Metrics.rowHeight(after[0], frozen: frozen) == 58)
        #expect(Metrics.contentHeight(after, [], frozen: frozen)
                == Metrics.contentHeight(before, [], frozen: frozen))
        #expect(Metrics.rowHeight(after[0]) == 80)
        #expect(nextFrame(after, frozen: nil).minY > original.minY)
        #expect(!nextFrame(after, frozen: nil).contains(pointer))
    }

    @Test(arguments: [false, true])
    func aSubagentStartingAboveAFrozenRowDoesNotMoveIt(treeOpen: Bool) {
        var disclosure = AgentTreeDisclosure()
        var before = sessions([("first", .working), ("next", .working)])
        if treeOpen {
            before[0].subagents = [Subagent(id: "w0", type: "Explore", startedAt: at(1))]
            disclosure.toggleSession("first")
        }
        let frozen = FrozenOrder(Metrics.groups(before), agentTree: disclosure)
        var after = before
        after[0].subagents.insert(Subagent(id: "w1", type: "Plan", startedAt: at(2)), at: 0)

        func nextFrame(_ rows: [AgentSession], frozen: FrozenOrder?) -> CGFloat {
            var y = Metrics.listPadTop
            for group in Metrics.groups(rows, frozen: frozen) {
                y += Metrics.sectionHeader
                for row in group.sessions {
                    if row.id == "next" { return y }
                    y += Metrics.rowHeight(row, frozen: frozen)
                        + AgentTreeLayout(session: row, disclosure: disclosure, frozen: frozen).height
                }
                y += Metrics.sectionGap
            }
            return 0
        }
        #expect(nextFrame(after, frozen: frozen) == nextFrame(before, frozen: frozen))
        #expect(Metrics.contentHeight(after, [], frozen: frozen, agentTree: disclosure)
                == Metrics.contentHeight(before, [], frozen: frozen, agentTree: disclosure))
        // What the frozen tree cannot hold is not drawn, so it cannot be hit either.
        let held = AgentTreeLayout(session: after[0], disclosure: disclosure, frozen: frozen)
        #expect(held.targets.count == (treeOpen ? 2 : 0))

        // Once the freeze lets go, the tree takes its live height and the rows below move.
        let grown = treeOpen ? AgentTreeLayout.rowHeight : AgentTreeLayout.summaryHeight
        #expect(nextFrame(after, frozen: nil) == nextFrame(before, frozen: nil) + grown)
        #expect(AgentTreeLayout(session: after[0], disclosure: disclosure).targets.count == (treeOpen ? 3 : 1))
    }

    @Test func anAgentStartedUnderAFreezeTakesNoRowInTheFrozenTree() {
        var disclosure = AgentTreeDisclosure()
        var before = sessions([("first", .working), ("next", .working)])
        before[0].subagents = [Subagent(id: "w0", type: "Explore", startedAt: at(1)),
                               Subagent(id: "gone", type: "Plan", startedAt: at(2))]
        disclosure.toggleSession("first")
        let frozen = FrozenOrder(Metrics.groups(before), agentTree: disclosure)
        // One agent ends and another starts: the frozen tree has room for a row, but not for the newcomer.
        var after = before
        after[0].subagents = [Subagent(id: "w0", type: "Explore", startedAt: at(1)),
                              Subagent(id: "w1", type: "Review", startedAt: at(3))]
        let held = AgentTreeLayout(session: after[0], disclosure: disclosure, frozen: frozen)
        #expect(held.rows.map(\.id) == ["w0"])
        #expect(held.height == AgentTreeLayout(session: before[0], disclosure: disclosure).height)
        #expect(Set(AgentTreeLayout(session: after[0], disclosure: disclosure).rows.map(\.id)) == ["w0", "w1"])
    }

    @Test func aNewSessionAppendsAndARemovedOneDisappears() {
        let before = sessions([("a", .working), ("b", .working)])
        let frozen = FrozenOrder(Metrics.groups(before))
        let after = sessions([("b", .working), ("n", .working), ("c", .working)])
        let held = Metrics.groups(after, frozen: frozen)
        #expect(held.count == 1)
        #expect(held[0].sessions.map(\.id) == ["b", "n", "c"])  // a is gone; new ones follow, in live order
    }

    @Test func aNewSessionWaitsBehindEveryFrozenRowWhileFrozen() {
        let frozen = FrozenOrder(Metrics.groups(sessions([("a", .working)])))
        let held = Metrics.groups(sessions([("a", .working), ("n", .attention)]), frozen: frozen)
        // Its own section would sit above "a" and push it down under the pointer.
        #expect(held.map(\.title) == ["Working"])
        #expect(held[0].sessions.map(\.id) == ["a", "n"])
        #expect(Metrics.groups(sessions([("a", .working), ("n", .attention)])).map(\.title) == ["Needs you", "Working"])
    }

    @Test func releasingTheFreezeResorts() {
        let before = sessions([("a", .working), ("c", .yourTurn)])
        let frozen = FrozenOrder(Metrics.groups(before))
        let after = sessions([("a", .yourTurn), ("c", .working)])
        #expect(Metrics.groups(after, frozen: frozen).map(\.sessions).map { $0.map(\.id) } == [["c"], ["a"]])
        #expect(Metrics.groups(after, frozen: nil).map(\.sessions).map { $0.map(\.id) } == [["a"], ["c"]])
    }

    @Test func contentHeightMatchesTheLaidOutRowsFrozenAndLive() {
        let list = [question(), withChildren(working(tool: "Edit", id: "working"), agents: [("Explore", "x", 1)]), yourTurn("Done.", id: "done")]
        let hist = (0..<3).map { HistoryEntry(id: "h\($0)", cwd: "/tmp/p", title: "T\($0)", lastActive: at(Double($0))) }
        func expected(_ groups: [SessionGroup], frozen: FrozenOrder? = nil) -> CGFloat {
            let leadingID = Metrics.leadingQuestion(list, frozen: frozen)?.sessionID
            let blocks = groups.map { group in
                Metrics.sectionHeader + group.sessions.map {
                    SessionRowLayout($0, detail: .standard, frozen: frozen, promotesQuestion: $0.id == leadingID).height
                        + AgentTreeLayout(session: $0, disclosure: .init()).height
                }.reduce(0, +)
            }
                + [Metrics.historyRow + 3 * Metrics.historyRow]  // the toggle row heads the open history
            return Metrics.listPadTop + blocks.reduce(0, +) + CGFloat(blocks.count - 1) * Metrics.sectionGap + Metrics.listPadBottom
        }
        let live = Metrics.contentHeight(list, hist, historyOpen: true)
        #expect(live == expected(Metrics.groups(list)))
        let literal: CGFloat = 4 + 108 + 102 + 74 + 120 + 18 + 6  // pad, four blocks, three gaps, pad
        #expect(live == literal)

        // Frozen with the sections the rows had before their phases changed.
        var frozenSource = list
        frozenSource[0].phase = .working
        frozenSource[0].attention = nil
        frozenSource[2].phase = .working
        let frozen = FrozenOrder(Metrics.groups(frozenSource))
        let held = Metrics.groups(list, frozen: frozen)
        let frozenHeight = Metrics.contentHeight(list, hist, historyOpen: true, frozen: frozen)
        #expect(frozenHeight == expected(held, frozen: frozen))
        #expect(frozenHeight < live)  // one section header fewer: the frozen grouping is what is laid out
    }

    @Test func theEmptyStateAddsTheNoticeAndTheHooksRow() {
        let base = Metrics.contentHeight([], [])
        #expect(base == Metrics.listPadTop + Metrics.noticeRow + Metrics.hooksRow + Metrics.listPadBottom)
    }

    // MARK: Wings

    @Test func wingDotsAreCappedAtFourInRankOrder() {
        let list = sessions([("a", .working), ("b", .idle), ("c", .attention), ("d", .yourTurn), ("e", .error), ("f", .working)])
        #expect(RowText.wingDots(list) == [.attention, .error, .yourTurn, .working])
        #expect(RowText.wingDots(Array(list.prefix(2))) == [.working, .idle].sorted { $0.rank < $1.rank })
        #expect(RowText.wingDots([]).isEmpty)
    }

    @Test func wingCountPicksTheMostUrgentClass() {
        #expect(RowText.wingCount(sessions([("a", .attention), ("b", .error), ("c", .yourTurn)]))
                == RowText.WingCount(count: 2, phase: .attention, pulses: true))
        #expect(RowText.wingCount(sessions([("a", .error), ("b", .working)]))
                == RowText.WingCount(count: 1, phase: .error, pulses: true))
        #expect(RowText.wingCount(sessions([("a", .yourTurn), ("b", .yourTurn), ("c", .working)]))
                == RowText.WingCount(count: 2, phase: .yourTurn, pulses: false))
        #expect(RowText.wingCount(sessions([("a", .working), ("b", .idle)]))
                == RowText.WingCount(count: 1, phase: .working, pulses: false))
        #expect(RowText.wingCount(sessions([("a", .idle)])) == nil)
        #expect(RowText.wingCount([]) == nil)
    }

    @Test func theQuietRuleAt16And14MinutesAndWithAnyLiveRow() {
        let now = at(10_000)
        func yourTurnAgo(_ minutes: Double) -> AgentSession {
            var s = AgentSession(id: "t", at: now)
            s.phase = .yourTurn
            s.phaseSince = now.addingTimeInterval(-minutes * 60)
            return s
        }
        #expect(RowText.isQuiet([yourTurnAgo(16)], now: now))
        #expect(!RowText.isQuiet([yourTurnAgo(14)], now: now))
        #expect(!RowText.isQuiet([yourTurnAgo(20), yourTurnAgo(14)], now: now))  // every your-turn row must be old
        #expect(RowText.isQuiet([yourTurnAgo(20), session()], now: now))  // a ready row does not count
        for phase in [Phase.working, .attention, .error] {
            var s = yourTurnAgo(60)
            s.phase = phase
            #expect(!RowText.isQuiet([yourTurnAgo(60), s], now: now), "\(phase)")
        }
        #expect(RowText.isQuiet([], now: now))
    }

    @Test func aQuietIslandCollapsesToTheBareNotch() {
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        var s = AgentSession(id: "t", at: at(0))
        s.phase = .yourTurn
        s.phaseSince = at(0)
        let old = at(60 * 60)
        #expect(Metrics.bodySize(.collapsed, ui, [s], [], now: old).width == 200)
        #expect(Metrics.bodySize(.collapsed, ui, [s], [], now: at(5 * 60)).width >= 200 + 2 * Metrics.wing)
        #expect(Metrics.bodySize(.collapsed, ui, [], [], now: old).width == 200)
    }

    // MARK: Recent

    private func entries(_ n: Int, agents: [String] = [], cwd: String = "/tmp/p") -> [HistoryEntry] {
        (0..<n).map { i in
            HistoryEntry(id: "h\(i)", agent: i < agents.count ? agents[i] : "claude", cwd: cwd, title: "Title \(i)",
                         lastActive: at(Double(1000 - i)))
        }
    }

    @Test func recentShowsFiveRowsAndTheCachedListAfterShowMore() {
        let store = HistoryStore(preview: entries(30))
        let shown = Metrics.historyShown(store, [])
        let collapsed = Metrics.historyRows(shown, expanded: false)
        #expect(collapsed.rows.count == 5)
        #expect(collapsed.more)

        let more = Metrics.historyShown(store, [], expanded: true)
        let expanded = Metrics.historyRows(more, expanded: true)
        #expect(expanded.rows.count == 30)
        #expect(!expanded.more)
    }

    @Test func recentOffersNoShowMoreWithFiveOrFewer() {
        let five = Metrics.historyRows(Metrics.historyShown(HistoryStore(preview: entries(5)), []), expanded: false)
        #expect(five.rows.count == 5)
        #expect(!five.more)
        #expect(Metrics.historyRows([], expanded: false).rows.isEmpty)
    }

    @Test func recentExcludesLiveSessions() {
        let store = HistoryStore(preview: entries(3))
        let live = [AgentSession(id: "h1", at: at(0))]
        #expect(Metrics.historyShown(store, live).map(\.id) == ["h0", "h2"])
    }

    @Test func showMoreAddsARowToTheContentHeight() {
        let six = entries(6)
        let collapsed = Metrics.contentHeight([], six, historyOpen: true)
        let five = Metrics.contentHeight([], Array(six.prefix(5)), historyOpen: true)
        #expect(collapsed == five + Metrics.historyRow)
        #expect(Metrics.contentHeight([], six, historyOpen: true, historyExpanded: true)
                == five + Metrics.historyRow)
    }

    // MARK: History is hidden until asked for

    private func live(_ n: Int) -> [AgentSession] { (0..<n).map { AgentSession(id: "s\($0)", at: at(0)) } }

    @Test func hiddenHistoryCostsOneToggleRowWhateverItsLength() {
        let ss = live(1)
        let none = Metrics.contentHeight(ss, [])
        for n in [1, 5, 6, 30] {
            let hidden = Metrics.contentHeight(ss, entries(n))
            #expect(hidden == none + Metrics.sectionGap + Metrics.historyRow, "\(n) entries")
        }
    }

    @Test func noHistoryMeansNoToggleRowOpenOrShut() {
        let ss = live(1)
        let none = Metrics.contentHeight(ss, [])
        #expect(Metrics.contentHeight(ss, [], historyOpen: true) == none)
    }

    @Test func openHistoryAddsItsRowsBelowTheToggle() {
        let ss = live(1)
        let hidden = Metrics.contentHeight(ss, entries(3))
        let open = Metrics.contentHeight(ss, entries(3), historyOpen: true)
        #expect(open == hidden + 3 * Metrics.historyRow)
    }

    @Test func theEmptyStateCarriesItsOwnButtonSoHiddenHistoryAddsNoRow() {
        let bare = Metrics.contentHeight([], [])
        #expect(Metrics.contentHeight([], entries(3)) == bare)
        // Open, the section header and the rows follow the empty line.
        #expect(Metrics.contentHeight([], entries(3), historyOpen: true)
                == bare + Metrics.sectionGap + Metrics.sectionHeader + 3 * Metrics.historyRow)
    }

    @Test func theToggleCountsPastSessionsLessLiveOnes() {
        let store = HistoryStore(preview: entries(8))
        #expect(Metrics.historyCount(store, []) == 8)
        #expect(Metrics.historyCount(store, [AgentSession(id: "h1", at: at(0)), AgentSession(id: "h2", at: at(0))]) == 6)
        #expect(Metrics.historyCount(HistoryStore(preview: []), []) == 0)
    }

    @Test func bodySizeFollowsTheUIsHistoryFlag() {
        let ss = live(1)
        let ui = IslandUI()
        let hist = entries(3)
        let hidden = Metrics.bodySize(.expanded, ui, ss, hist)
        ui.historyOpen = true
        #expect(Metrics.bodySize(.expanded, ui, ss, hist).height == hidden.height + 3 * Metrics.historyRow)
    }

    @Test func theRecoveryNoticeAndTheHistoryListAddUp() {
        let ss = live(1)
        let hist = entries(3)
        let ui = IslandUI()
        ui.historyOpen = true
        let bare = Metrics.bodySize(.expanded, ui, ss, hist).height
        ui.jumpRecovery = JumpRecovery(sessionID: "s0", issue: .tabUnavailable)
        let both = Metrics.bodySize(.expanded, ui, ss, hist).height
        #expect(both == bare + Metrics.jumpRecoveryHeight, "notice and open history stack")
        // History hidden: the toggle row and the notice stack too.
        ui.historyOpen = false
        let hidden = Metrics.bodySize(.expanded, ui, ss, hist).height
        ui.jumpRecovery = nil
        #expect(hidden == Metrics.bodySize(.expanded, ui, ss, hist).height + Metrics.jumpRecoveryHeight)
        // A list past the cap shares it with the notice: the island never outgrows the panel.
        ui.historyOpen = true
        ui.historyExpanded = true
        ui.jumpRecovery = JumpRecovery(sessionID: "s0", issue: .tabUnavailable)
        let crowd = live(8)
        let full = Metrics.bodySize(.expanded, ui, crowd, entries(20)).height
        #expect(full == ui.notch.height + Metrics.maxList + Metrics.footer)
    }

    @Test func recentMetaLeadsWithTheHarnessAndShowsTheFolderOnlyWhenItVaries() {
        let home = "/Users/x"
        var list = entries(4, agents: ["claude", "claude", "claude", "codex"], cwd: "\(home)/Projects")
        list[2].cwd = "\(home)/Projects/site"
        list[3].origin = .cli
        list[3].originator = "codex-tui"
        func meta(_ i: Int) -> String { RowText.historyMeta(list[i], in: list, relative: "3h ago", home: home) }
        #expect(meta(0) == "Claude Code · 3h ago")  // common folder
        #expect(meta(2) == "Claude Code · site · 3h ago")  // folder varies
        #expect(meta(3) == "Codex CLI · 3h ago")

        let uniform = entries(3)
        #expect(RowText.historyMeta(uniform[0], in: uniform, relative: "now", home: home) == "Claude Code · now")
    }

    // MARK: Harness and model

    @Test func harnessTextForEachHarness() {
        var claude = AgentSession(id: "c", at: at(0))
        claude.model = "claude-opus-5-5"
        #expect(RowText.harnessText(claude) == "Claude Code · Opus 5.5")
        claude.model = "claude-sonnet-5-5"
        #expect(RowText.harnessText(claude) == "Claude Code · Sonnet 5.5")

        var codex = AgentSession(id: "x", at: at(0))
        codex.agent = "codex"
        codex.model = "gpt-6.2-sol"
        codex.originator = "codex-tui"
        #expect(RowText.harnessText(codex) == "Codex CLI · gpt-6.2-sol")
    }

    @Test func aNilModelOmitsTheSeparator() {
        #expect(RowText.harnessText(harness: "Claude Code", model: nil) == "Claude Code")
        #expect(RowText.harnessText(harness: "Codex CLI", model: "") == "Codex CLI")
        #expect(RowText.harnessText(AgentSession(id: "c", at: at(0))) == "Claude Code")
        var codex = AgentSession(id: "x", at: at(0))
        codex.agent = "codex"
        codex.originator = "codex-tui"
        #expect(RowText.harnessText(codex) == "Codex CLI")
    }

    @Test func onlyAModelLongerThan18CharactersTruncates() {
        #expect(RowText.harnessText(harness: "Codex CLI", model: "gpt-6.2-sol") == "Codex CLI · gpt-6.2-sol")
        let exact = String(repeating: "m", count: 18)
        #expect(RowText.harnessText(harness: "Codex CLI", model: exact) == "Codex CLI · \(exact)")
        let long = "gpt-6.2-sol-preview-2026-01-01"
        let text = RowText.harnessText(harness: "Codex CLI", model: long)
        #expect(text.hasPrefix("Codex CLI · gpt-6.2"))  // the harness is whole
        #expect(text.hasSuffix("01-01"))
        #expect(text.count == "Codex CLI · ".count + 18)
        #expect(text.contains("…"))
    }

    @Test func historyRowsCarryTheHarnessOnTheirRightHandSide() {
        let e = HistoryEntry(id: "h", agent: "codex", cwd: "/tmp/p", title: "t", lastActive: at(0),
                           origin: .cli, originator: "codex-tui")
        let other = HistoryEntry(id: "h2", cwd: "/tmp/p", title: "u", lastActive: at(1))
        #expect(RowText.historyMeta(e, in: [e, other], relative: "3h ago") == "Codex CLI · 3h ago")
        #expect(RowText.historyMeta(e, in: [e], relative: "3h ago") == "Codex CLI · p · 3h ago")  // a lone row names its folder
    }

    @Test func liveMetaLeavesTheAgentToTheBadge() {
        #expect(RowText.liveMeta(SessionLabels.Meta(folder: "site", branch: "hero", agent: "codex")) == "site · hero")
        #expect(RowText.liveMeta(SessionLabels.Meta(folder: nil, branch: nil, agent: "codex")) == "")
        #expect(RowText.liveMeta(nil) == "")
    }

    // MARK: Snapshot data

    @Test func theDemoDataCoversEveryDesignedCase() throws {
        let store = Snapshot.demoStore()
        let list = store.ordered
        #expect(list.count == 5)
        #expect(list.contains { $0.agent == "codex" })

        let projects = Snapshot.demoRoot.appendingPathComponent("Projects").path
        let shared = list.filter { $0.cwd == projects }
        #expect(shared.count == 4)
        let titles = RowText.labelsForTest(list)
        #expect(Set(shared.map { titles[$0.id] ?? "" }).count == 4)  // four different rendered titles

        let busy = try #require(list.first { $0.subagents.count == 2 && $0.shells.count == 1 })
        #expect(busy.phase == .working)
        #expect(RowText.children(busy).items.count == 3)

        let site = try #require(list.first { $0.cwd.hasSuffix("/site") })
        #expect(site.branch == "hero-motion")

        #expect(Set(list.map(RowText.harnessText)) == ["Claude Code · Opus 5.5", "Claude Code · Sonnet 5.5", "Codex CLI · gpt-6.2-sol"])
        #expect(Snapshot.demoHistory().contains { $0.agent == "codex" })
        #expect(store.runningSubagentTotal == 2)
    }

    @Test func theDemoExpandedContentFitsTheListCap() {
        let store = Snapshot.demoStore()
        let hist = Metrics.historyShown(HistoryStore(preview: Array(Snapshot.demoHistory().prefix(5))), store.ordered)
        let height = Metrics.contentHeight(store.ordered, hist)
        #expect(height <= Metrics.maxList)
    }

    @Test func theQuietDemoIsQuiet() {
        #expect(RowText.isQuiet(Snapshot.demoQuietStore().ordered, now: Date()))
        #expect(!RowText.isQuiet(Snapshot.demoStore().ordered, now: Date()))
    }
}

extension RowText {
    /// The titles `RowLabels` would draw, for the tests.
    static func labelsForTest(_ sessions: [AgentSession]) -> [String: String] {
        var titles = SessionLabels.titles(sessions)
        for s in sessions where titles[s.id] == nil { titles[s.id] = "New session" }
        return titles
    }
}
