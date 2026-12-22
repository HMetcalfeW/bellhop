import AppKit
import SwiftUI
import Testing
@testable import Bellhop

@Suite struct GlanceTests {
    @MainActor @Test func sevenSessionsFitWithTheLeadingQuestionAndKeepTheFailureVisible() throws {
        let now = at(1_800)
        let sessions = Snapshot.glanceStore(now: now).ordered
        let groups = Metrics.groups(sessions)
        let rows = groups.flatMap(\.sessions)
        let leading = try #require(Metrics.leadingQuestion(sessions))
        #expect(rows.count == 7 && Set(rows.map(\.id)).count == 7)
        #expect(rows.first?.id == leading.sessionID)
        #expect(rows.contains { $0.phase == .error })
        #expect(Set(rows.map(\.agent)).count == 3)
        #expect(Metrics.contentHeight(rows, [], now: now) < Metrics.maxList)

        let command = try #require(rows.first { $0.id.hasSuffix("000002") })
        let readout = try #require(SessionReadout.make(rows, now: now, home: "/").first { $0.id == command.id })
        let activity = try #require(RowText.sessionActivity(command, readout: readout, detail: .standard))
        #expect(!activity.text.contains("--filter"))
        let commands = SessionReadout.detailLines(for: command).filter(\.isCommand)
        #expect(commands.count == 1 && commands.first?.text.contains("--filter") == true)

        var team = try #require(rows.first { $0.id.hasSuffix("000007") })
        let teamReadout = try #require(SessionReadout.make([team], now: now, home: "/").first)
        let summary = AgentTreeLayout(session: team, disclosure: .init())
        #expect(summary.targets == [.agentTree(team.id)])
        #expect(RowText.sessionActivity(team, readout: teamReadout, detail: .standard,
                                        showsAgentSummary: summary.shows) == nil)

        var teamBeforeWorkers = team
        teamBeforeWorkers.subagents = []
        let freeze = FrozenOrder(Metrics.groups([teamBeforeWorkers]), now: now)
        let hidden = AgentTreeLayout(session: team, disclosure: .init(), frozen: freeze)
        #expect(hidden.targets.isEmpty)
        #expect(RowText.sessionActivity(team, readout: teamReadout, detail: .standard,
                                        showsAgentSummary: hidden.shows)?.text == "2 agents working")

        team.shells = [BackgroundShell(id: "shell", command: "swift test", startedAt: now)]
        #expect(RowText.sessionActivity(team, readout: teamReadout, detail: .standard,
                                        showsAgentSummary: summary.shows)?.text == "Running a background command")
        team.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/Projects/RowText.swift"]], at: now)
        let reading = try #require(SessionReadout.make([team], now: now, home: "/").first)
        #expect(RowText.sessionActivity(team, readout: reading, detail: .standard,
                                        showsAgentSummary: summary.shows)?.text == "Requested read RowText.swift")
    }

    @MainActor @Test func yieldedWorkerCountOnlyAppearsWithoutTheAgentSummary() throws {
        var team = AgentSession(id: "yielded", at: at(1))
        team.apply("UserPromptSubmit", ["prompt": "Check the fixtures"], at: at(2))
        let frozen = FrozenOrder(Metrics.groups([team]), now: at(2))
        team.apply("SubagentStart", ["agent_id": "worker", "agent_type": "Tester"], at: at(3))
        team.apply("Stop", [:], at: at(4))

        let readout = try #require(SessionReadout.make([team], now: at(4), home: "/").first)
        #expect(readout.lastAction == .init(verb: "1 agent working", object: nil, source: .session))
        let summary = AgentTreeLayout(session: team, disclosure: .init())
        let hidden = AgentTreeLayout(session: team, disclosure: .init(), frozen: frozen)
        #expect(summary.shows && !hidden.shows)
        #expect(RowText.sessionActivity(team, readout: readout, detail: .standard,
                                        showsAgentSummary: summary.shows) == nil)
        #expect(RowText.sessionActivity(team, readout: readout, detail: .standard,
                                        showsAgentSummary: hidden.shows)?.text == "1 agent working")
    }

    @Test func agentSummaryKeepsActivityItDoesNotRepresent() throws {
        func text(_ session: AgentSession) throws -> String? {
            let readout = try #require(SessionReadout.make([session], now: session.updatedAt, home: "/").first)
            let summary = AgentTreeLayout(session: session, disclosure: .init())
            return RowText.sessionActivity(session, readout: readout, detail: .standard,
                                           showsAgentSummary: summary.shows)?.text
        }

        var team = AgentSession(id: "team", at: at(1))
        team.pid = 4242
        team.apply("UserPromptSubmit", ["prompt": "Check the fixtures"], at: at(2))
        team.apply("SubagentStart", ["agent_id": "worker", "agent_type": "Tester"], at: at(3))
        team.apply("PreToolUse", ["tool_name": "Agent", "tool_use_id": "agent-call"], at: at(4))
        #expect(try text(team) == "Waiting on 1 agent")

        team.apply("Stop", [:], at: at(5))
        team.shells = [BackgroundShell(id: "shell", command: "swift test", agentID: "other", endedAt: at(5))]
        #expect(try text(team) == "2 agents working")
        team.shells[0].endedAt = nil
        #expect(try text(team) == "1 agent, 1 command running")

        var shellOnly = team
        shellOnly.apply("SubagentStop", ["agent_id": "worker"], at: at(6))
        #expect(try text(shellOnly) == "1 command running")

        team.apply("PreToolUse", ["agent_id": "worker", "tool_name": "Read",
                                  "tool_input": ["file_path": "/work/Fixture.swift"]], at: at(6))
        #expect(try text(team) == "Tester · Requested read Fixture.swift")
        team.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test"]], at: at(7))
        #expect(try text(team) == "Called shell")
    }

    @Test func detailKeepsDistinctShellsThatShareTheirFirstLine() {
        var session = AgentSession(id: "shells", at: at(1))
        session.apply("PreToolUse", ["tool_name": "Bash", "tool_use_id": "background", "tool_input": [
            "command": "cd /work\n./background-check", "run_in_background": true,
        ]], at: at(2))
        let single = SessionReadout.detailLines(for: session)
        #expect(single.map(\.label) == ["Background shell"])

        session.apply("PreToolUse", ["tool_name": "Bash", "tool_use_id": "foreground", "tool_input": [
            "command": "cd /work\n./foreground-check",
        ]], at: at(3))
        let both = SessionReadout.detailLines(for: session)
        #expect(both.map(\.label) == ["Shell", "Background shell"])
        #expect(both.first?.text == "cd /work" && both.last?.text.contains("./background-check") == true)
    }

    @Test func permissionAndPlanDetailsAreReadOnlySafeText() {
        var session = AgentSession(id: "waiting", at: at(1))
        session.phase = .attention
        session.attention = Attention(kind: .permission, title: "Allow Bash?", detail: "printf '%s' \u{202E}ready\u{001B}")
        #expect(SessionReadout.detailLines(for: session) == [.init(label: "Request", text: "printf '%s' ready", isCommand: true)])

        session.attention = Attention(kind: .plan, title: "Approve plan", detail: "Check the fixture report.")
        #expect(SessionReadout.detailLines(for: session) == [.init(label: "Request", text: "Check the fixture report.")])

        session.attention?.detail = nil
        #expect(SessionReadout.detailLines(for: session).isEmpty)
    }

    @Test func thePromotedQuestionGetsOnlyItsOwnChoicesAndLabelsASeparatePermission() throws {
        var session = AgentSession(id: "overlap", at: at(1))
        let older: [String: Any] = ["tool_name": "AskUserQuestion", "tool_use_id": "older",
            "tool_input": ["questions": [["question": "Which fixture?", "options": [["label": "Legacy"]]]]]]
        let newer: [String: Any] = ["tool_name": "AskUserQuestion", "tool_use_id": "newer",
            "tool_input": ["questions": [["question": "Which report?", "options": [["label": "Summary"]]]]]]
        session.apply("PreToolUse", older, at: at(2))
        session.apply("PreToolUse", newer, at: at(3))
        let question = try #require(Metrics.leadingQuestion([session]))
        #expect(question.text == "Which fixture?")
        #expect(session.attention?.options == ["Summary"])
        let choices = SessionReadout.DetailLine(label: "Choices", text: "Legacy")
        #expect(SessionReadout.detailLines(for: session, leadingQuestion: question) == [choices])

        session.apply("PermissionRequest", ["tool_name": "Bash", "tool_use_id": "permission",
                                             "tool_input": ["command": "printf ready"]], at: at(4))
        let permission = SessionReadout.DetailLine(label: "Separate permission", text: "printf ready", isCommand: true)
        #expect(Metrics.leadingQuestion([session])?.id == question.id)
        #expect(SessionReadout.detailLines(for: session, leadingQuestion: question) == [choices, permission])
        #expect(SessionDetailLayout(session: session, now: at(5), leadingQuestion: question).detailCapacity == 2)

        let frozen = FrozenOrder(Metrics.groups([session]))
        session.apply("PostToolUse", older, at: at(5))
        #expect(Metrics.leadingQuestion([session], frozen: frozen) == nil)
        #expect(Metrics.leadingQuestion([session])?.text == "Which report?")
    }

    @Test(arguments: [nil, "password=example-only-value"] as [String?])
    func aSeparatePermissionWithoutSafeDetailStillHasAReadOnlyNotice(command: String?) throws {
        var session = pending("overlap", since: at(2))
        var permission: [String: Any] = ["tool_name": "Bash", "tool_use_id": "permission"]
        permission["tool_input"] = command.map { ["command": $0] }
        session.apply("PermissionRequest", permission, at: at(3))
        #expect(session.attention?.kind == .permission)
        #expect(session.attention?.detail == (command ?? ""))

        let question = try #require(Metrics.leadingQuestion([session]))
        let notice = SessionReadout.DetailLine(label: "Separate permission", text: "Review in session")
        #expect(SessionReadout.detailLines(for: session, leadingQuestion: question) == [notice])
        #expect(SessionDetailLayout(session: session, now: at(4), leadingQuestion: question).detailCapacity == 1)

        session.apply("PreToolUse", ["tool_name": "ExitPlanMode", "tool_use_id": "plan"], at: at(4))
        #expect(session.attention?.kind == .plan)
        #expect(SessionReadout.detailLines(for: session, leadingQuestion: question) == [
            .init(label: "Separate request", text: "Review in session"),
        ])
    }

    @Test func aFreshParentRequestDoesNotMakeATransferredWorkerQuestionCurrent() throws {
        var session = AgentSession(id: "root", at: at(1))
        session.agent = "codex"
        let wording = try #require(QuestionIndex.Wording("Which worker fixture?"))
        let workerID = "worker"
        let requestID = UUID()
        let worker = Subagent(id: workerID, type: "tester")
        let attention = Attention(kind: .question, title: "Question for you", detail: wording.text)
        let request = QuestionIndex.Request(id: requestID, workerID: workerID, at: at(2), wording: [wording], count: 1)
        var workerRequest = CodexSubagents.Request(id: workerID, time: at(2), attention: attention, briefIdentity: requestID)
        session.replaceCodexSubagents([worker], requests: [workerRequest], questions: [request],
                                      possiblyStaleWorkerIDs: [], at: at(2))
        let frozen = FrozenOrder(Metrics.groups([session]))
        #expect(frozen.leadingQuestionID?.requestID == requestID)

        workerRequest.possiblyStale = true
        session.replaceCodexSubagents([worker], requests: [workerRequest], questions: [request],
                                      possiblyStaleWorkerIDs: [workerID], at: at(3))
        session.apply("PermissionRequest", ["tool_name": "Bash", "tool_use_id": "permission"], at: at(4))
        #expect(!session.possiblyStaleApproval && session.possiblyStaleWorkerIDs == [workerID])
        #expect(Metrics.leadingQuestion([session]) == nil && Metrics.leadingQuestion([session], frozen: frozen) == nil)
        #expect(SessionMatch.find("is:question", live: [session], history: []).map(\.target) == [.jump(session.id)])

        session.apply("PreToolUse", ["tool_name": "AskUserQuestion", "tool_use_id": "root-question",
                                      "tool_input": ["questions": [["question": "Which parent fixture?"]]]], at: at(5))
        #expect(Metrics.leadingQuestion([session])?.text == "Which parent fixture?")
        #expect(Metrics.leadingQuestion([session], frozen: frozen) == nil)
        #expect(session.openQuestions?.count == 2)
    }

    @MainActor @Test func anOpenDisclosureGrowsOnResultOnceRowGeometryIsReleased() async throws {
        _ = TestEnv.support
        let now = at(5)
        let id = "details"
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: id, ts: 1), replay: true)
        store.ingest(envelope("UserPromptSubmit", session: id, ts: 2, extra: ["prompt": "Check the fixture"]), replay: true)
        let session = try #require(store.sessions[id])
        let opened = SessionDetailLayout(session: session, now: now)
        #expect(opened.detailCapacity == 0)
        let ui = IslandUI()
        ui.mode = .expanded
        ui.sessionDetails[id] = opened
        ui.frozen = FrozenOrder(Metrics.groups(store.ordered))
        let scroll = IslandScrollRequest(target: .sessionDetails(id), detailsHeight: opened.height)
        ui.scrollRequest = scroll

        let window = NSWindow(contentRect: CGRect(origin: .zero, size: Metrics.panelSize(notch: ui.notch)),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let view = IslandView(store: store, history: HistoryStore(preview: []), ui: ui, referenceDate: now)
            .environment(\.bellhopSnapshot, true)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        store.ingest(envelope("Stop", session: id, ts: 3, extra: ["last_assistant_message": "Fixture check finished."]), replay: true)
        let finished = try #require(store.sessions[id])
        #expect(SessionReadout.detailLines(for: finished) == [.init(label: "Result", text: "Fixture check finished.")])
        #expect(ui.measuredSessionDetails(in: store.ordered, now: now)[id] == opened)
        ui.frozen = nil
        try await mainActorWait { ui.sessionDetails[id]?.detailCapacity == 1 }

        #expect(ui.sessionDetails[id]?.height == opened.height + SessionDetailLayout.rowHeight)
        #expect(ui.scrollRequest?.id == scroll.id && ui.scrollRequest?.detailsHeight == ui.sessionDetails[id]?.height)

        store.ingest(envelope("UserPromptSubmit", session: id, ts: 4, extra: ["prompt": "Check the next fixture"]), replay: true)
        try await mainActorWait { ui.sessionDetails[id] == opened }
        withExtendedLifetime((window, host)) {}
    }

    @MainActor @Test(arguments: AppearancePreferences.Detail.allCases)
    func relatedLongTitlesKeepTheirDistinctEndings(detail: AppearancePreferences.Detail) throws {
        let prefix = "Confirm how Workflow Monitoring displays Warnings for Multiple Workers"
        let now = at(5)
        let sessions = ["Settings", "Finder"].map { ending in
            var session = AgentSession(id: ending, at: now)
            session.cwd = "/Projects/Bellhop"
            session.apply("SessionStart", ["session_title": "\(prefix) \(ending)"], at: now)
            session.setPhase(.working, at: now)
            return session
        }
        let readouts = SessionReadout.make(sessions, now: now, home: "/")
        let layouts = zip(sessions, readouts).map {
            SessionRowLayout($0.0, readout: $0.1, detail: detail, section: "Working")
        }
        let byID = Dictionary(uniqueKeysWithValues: zip(sessions.map(\.id), layouts))
        #expect(layouts.allSatisfy { $0.fit.titleLines == 2 })
        #expect(zip(readouts, sessions).allSatisfy { $0.0.task?.hasSuffix($0.1.id) == true })
        #expect(RowMeasure.glanceTags(sessions, readouts: readouts, labels: RowLabels(sessions), layouts: byID).isEmpty)

        let shots = try sessions.indices.map { index in
            let row = SessionListRow(session: sessions[index], readout: readouts[index], ui: IslandUI(), layout: layouts[index])
                .frame(width: SessionRowLayout.width)
                .background(Color.black)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(ImageRenderer(content: row).cgImage))
        }
        let firstLine = CGRect(x: SessionRowLayout.leading + Metrics.markColumn + SessionRowLayout.contentGap,
                               y: layouts[0].top, width: layouts[0].titleWidth, height: SessionRowLayout.line)
        let secondLine = firstLine.offsetBy(dx: 0, dy: SessionRowLayout.line)
        #expect(shots[0].matches(firstLine, shots[1], firstLine))
        #expect(!shots[0].matches(secondLine, shots[1], secondLine))

        let shortTitles = sessions.map { session in
            var short = session
            short.title = session.id
            return short
        }
        let freeze = FrozenOrder(Metrics.groups(shortTitles), detail: detail, now: now)
        let held = GlanceRows(sessions, detail: detail, frozen: freeze, now: now)
        #expect(held.layouts.values.allSatisfy { $0.fit.titleLines == 1 })
        let tags = RowMeasure.glanceTags(sessions, readouts: readouts, labels: RowLabels(sessions), layouts: held.layouts)
        #expect(tags.count == 2 && Set(tags.values).count == 2)
    }

    @Test func liveLayoutReadsEventsAfterTheLastTickWithoutTreatingFutureEventsAsFresh() throws {
        let tick = at(20)
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "working", ts: 19), replay: true)
        store.ingest(envelope("PreToolUse", session: "working", ts: 21, extra: [
            "tool_name": "Read", "tool_input": ["file_path": "/Projects/IslandView.swift"],
        ]), replay: true)
        let now = GlanceRows.liveDate(for: tick, wallClock: at(22))
        let live = GlanceRows(store.ordered, detail: .standard, frozen: nil, now: now)
        let readout = try #require(live.readouts["working"])
        #expect(readout.state == .working && readout.freshness == .fresh(age: 1))
        #expect(!((try #require(live.layouts["working"])).showsCaption))

        let future = GlanceRows(store.ordered, detail: .standard, frozen: nil,
                                now: GlanceRows.liveDate(for: tick, wallClock: at(20.5)))
        #expect(future.readouts["working"]?.state == .unknown)
        #expect(future.layouts["working"]?.caption == "Unknown")
    }

    @Test func promotingAnOlderQuestionKeepsOneRowAndFreezesPriorityUntilThePointerLeaves() throws {
        let older = pending("older", since: at(2))
        let newer = pending("newer", since: at(5))
        let working = AgentSession(id: "working", at: at(1))
        let groups = Metrics.groups([newer, working, older])
        #expect(groups.flatMap(\.sessions).map(\.id) == ["older", "newer", "working"])
        let frozen = FrozenOrder(groups)
        #expect(Metrics.leadingQuestion([newer, older], frozen: frozen)?.sessionID == "older")

        let released = [newer, working]
        #expect(Metrics.leadingQuestion(released, frozen: frozen) == nil)
        #expect(Metrics.groups(released, frozen: frozen).flatMap(\.sessions).map(\.id) == ["newer", "working"])
        #expect(Metrics.leadingQuestion(released)?.sessionID == "newer")
        #expect(Metrics.leadingQuestion([]) == nil)
    }

    @Test func aPossiblyStaleQuestionKeepsItsWarningAndCannotBePromoted() throws {
        var older = pending("detached", since: at(2))
        let newer = pending("live", since: at(5))
        let frozen = FrozenOrder(Metrics.groups([newer, older]))
        #expect(frozen.leadingQuestionSessionID == older.id)

        older.possiblyStaleDetachedApproval = true
        let sessions = [newer, older]
        #expect(older.possiblyStaleApproval && !older.questionRequests.isEmpty)
        #expect(Metrics.leadingQuestion([older]) == nil)
        #expect(Metrics.leadingQuestion(sessions, frozen: frozen) == nil)
        #expect(Metrics.groups(sessions, frozen: frozen).first?.sessions.first?.id == older.id)
        #expect(Metrics.leadingQuestion(sessions)?.sessionID == newer.id)
        let readout = try #require(SessionReadout.make([older], now: at(6), home: "/").first)
        #expect(RowText.sessionStatus(readout, possiblyStaleApproval: older.possiblyStaleApproval) == "Possibly stale")
    }

    @Test func conciseProseKeepsMeaningWithoutMarkdownPunctuation() throws {
        var session = AgentSession(id: "turn", at: at(1))
        session.apply("UserPromptSubmit", ["prompt": "Check the layout"], at: at(2))
        session.apply("Stop", ["last_assistant_message": "**Finished** checking the `Bellhop` fixtures."], at: at(3))
        let readout = try #require(SessionReadout.make([session], now: at(4), home: "/").first)
        let activity = RowText.sessionActivity(session, readout: readout, detail: .standard)
        #expect(activity?.text == "Finished checking the Bellhop fixtures.")
        #expect(activity?.style == .normal)
        #expect(SessionReadout.plainActivity("Keep swift_* and the unmatched *") == "Keep swift_* and the unmatched *")
    }

    private func pending(_ id: String, since date: Date) -> AgentSession {
        var session = AgentSession(id: id, at: at(1))
        session.apply("PreToolUse", ["tool_name": "AskUserQuestion",
                                     "tool_input": ["questions": [["question": "Which Bellhop fixture should I use?"]]]],
                      at: date)
        return session
    }
}
