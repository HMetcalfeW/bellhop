import Foundation
import SwiftUI
import Testing
@testable import Bellhop

@Suite struct SessionRowDetailTests {
    @Test func densityChangesAddedContextWhileKeepingTheObservedActionTruthful() throws {
        var session = AgentSession(id: "working", at: at(1))
        session.cwd = "/Projects/bellhop"
        session.branch = "appearance"
        session.apply("SessionStart", ["session_title": "Check the rows", "model": "claude-sonnet-4-6"], at: at(2))
        session.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/Projects/Menu.swift"]], at: at(5))
        let row = try #require(SessionReadout.make([session], now: at(47), home: "/").first)
        #expect(row.task == "Check the rows" && row.project == "bellhop")
        #expect(RowText.sessionStatus(row, possiblyStaleApproval: false) == "Working")
        #expect(RowText.sessionAge(row.freshness) == "42s")
        #expect(RowText.sessionContext(row) == "Claude Code · appearance · Sonnet 4.6")
        #expect(RowText.sessionActivity(session, readout: row, detail: .brief) == nil)
        #expect(RowText.sessionActivity(session, readout: row, detail: .standard)?.text == "Requested read Menu.swift")
        let brief = SessionRowLayout(session, detail: .brief)
        let standard = SessionRowLayout(session, detail: .standard)
        let detailed = SessionRowLayout(session, detail: .detailed)
        #expect(brief.height < standard.height && standard.height < detailed.height)
        #expect(!brief.showsAge && standard.showsAge && detailed.showsAge)
        #expect(!standard.showsMetadata && detailed.showsMetadata)

        let expired = try #require(SessionReadout.make([session], now: at(305), home: "/").first)
        #expect(RowText.sessionStatus(expired, possiblyStaleApproval: false) == "Stale")
        #expect(RowText.sessionMark(expired.state) == .idle)
        #expect(RowText.sessionActivity(session, readout: expired, detail: .standard)?.text == "No recent activity")
        #expect(RowText.headerRight([session], now: at(305)) == nil)
    }

    @MainActor @Test(arguments: [
        (.standard, "Check focus after returning from Usage", false, false, true),
        (.detailed, "Check focus after returning from Usage", false, false, true),
        (.standard, "Run the fresh-install and upgrade checks", false, false, true),
        (.standard, "Run tests", false, false, false),
        (.brief, "Check focus after returning from Usage", false, false, false),
        (.standard, "Check focus after returning from Usage", true, false, false),
        (.standard, "Check focus after returning from Usage", false, true, false),
    ] as [(AppearancePreferences.Detail, String, Bool, Bool, Bool)])
    func projectMovesWhenItMakesRoomForAWholeWorkingTitle(detail: AppearancePreferences.Detail, title: String,
                                                          longActivity: Bool, failed: Bool, projectMoves: Bool) throws {
        var session = AgentSession(id: "working", at: at(1))
        session.apply("SessionStart", ["session_title": title], at: at(2))
        if failed {
            session.apply("StopFailure", ["error_details": "The fixture timed out"], at: at(3))
        } else if longActivity {
            let file = String(repeating: "WideName", count: 7) + ".swift"
            session.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/Projects/\(file)"]], at: at(3))
        } else {
            session.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test"]], at: at(3))
        }

        var other = AgentSession(id: "other", at: at(1))
        other.cwd = "/Projects/Release/Client"
        let width = Metrics.expandedWidth - 2 * SessionRowLayout.listInset
        let layout = SessionRowLayout(session, detail: detail)
        let ui = IslandUI()
        ui.mode = .expanded

        func render(_ project: String) throws -> Shot {
            var rowSession = session
            rowSession.cwd = "/Projects/\(project)/Client"
            let readout = try #require(SessionReadout.make([rowSession, other], now: at(4), home: "/").first)
            try #require(readout.project == "\(project)/Client")
            let row = SessionListRow(session: rowSession, readout: readout, ui: ui, layout: layout)
            let renderer = ImageRenderer(content: row.frame(width: width)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            return Shot(try #require(renderer.cgImage))
        }

        let first = try render("Keyboard")
        let second = try render("Accessibility")
        #expect(CGFloat(first.height) == layout.height && first.height == second.height)
        #expect(CGFloat(first.width) == width && first.width == second.width)

        let hasActivity = failed || detail != .brief
        let top = (layout.height - SessionRowLayout.line - (hasActivity ? 18 : 0) - (layout.showsMetadata ? 18 : 0)) / 2
        let left = SessionRowLayout.leading + Metrics.markColumn + SessionRowLayout.contentGap
        let statusLeft = width - 6 - SessionRowLayout.disclosureWidth - SessionRowLayout.disclosureGap
            - SessionRowLayout.statusWidth(for: detail)
        let headline = CGRect(x: left, y: top, width: statusLeft - left, height: SessionRowLayout.line)
        #expect(first.matches(headline, second, headline) == projectMoves)
        if hasActivity {
            let activity = headline.offsetBy(dx: 0, dy: SessionRowLayout.line + 2)
            #expect(first.matches(activity, second, activity) != projectMoves)
        }
        let status = CGRect(x: statusLeft, y: 0, width: width - statusLeft, height: layout.height)
        #expect(first.matches(status, second, status))
    }

    @MainActor @Test(arguments: AppearancePreferences.Detail.allCases)
    func optedInClaudeCostRendersOnlyInDetailsAndDisappearsOnRevocation(detail: AppearancePreferences.Detail) throws {
        _ = TestEnv.support
        let support = soundTempDir("live-row-cost")
        defer { try? FileManager.default.removeItem(at: support) }
        let now = at(9)
        let usage = TaskUsage(codexRoot: support, support: support, claudeStatus: .installed, clock: { now })
        var session = AgentSession(id: "12345678-1234-1234-1234-123456789abc", at: at(1))
        session.apply("SessionStart", ["session_title": "Review fixtures"], at: at(2))
        session.apply("UserPromptSubmit", ["prompt": "Review fixtures"], at: at(3))
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
        if detail == .brief {
            #expect(RowText.sessionActivity(session, readout: readout, detail: detail) == nil)
        }
        let layout = SessionRowLayout(session, detail: detail)
        let ui = IslandUI()
        ui.mode = .expanded
        ui.taskUsage = usage
        func renderRow() throws -> Shot {
            let row = SessionListRow(session: session, readout: readout,
                                     ui: ui, layout: layout)
            let renderer = ImageRenderer(content: row.frame(width: Metrics.expandedWidth)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        func renderDetails() throws -> Shot {
            let details = SessionDetailsView(readout: readout, layout: SessionDetailLayout(readout, session: session),
                                             now: now, session: session, usage: usage)
            let renderer = ImageRenderer(content: details.frame(width: Metrics.expandedWidth)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        let reading: [String: Any] = ["kind": "usage", "agent": "claude", "session_id": session.id,
                                      "total_cost_usd": 0.84, "ts": now.timeIntervalSince1970]
        usage.receive(reading)
        let disabled = try renderRow()
        let disabledDetails = try renderDetails()
        try #require(usage.setShowClaudeCost(true))
        usage.receive(reading)
        let enabled = try renderRow()
        let enabledDetails = try renderDetails()

        #expect(CGFloat(disabled.height) == layout.height && enabled.height == disabled.height)
        // Exclude the provider glyph, whose antialiasing varies between AppKit draws.
        let text = CGRect(x: Metrics.textInset, y: 0, width: Metrics.expandedWidth - Metrics.textInset, height: layout.height)
        #expect(enabled.matches(text, disabled, text))
        let amount = CGRect(x: 400, y: 0, width: 150, height: 24)
        #expect(!enabledDetails.matches(amount, disabledDetails, amount))

        try #require(usage.setShowClaudeCost(false))
        let revoked = try renderDetails()
        #expect(revoked.matches(amount, disabledDetails, amount))
    }

    @MainActor @Test(arguments: [
        (0.006, "Estimated Claude session cost. Less than one cent in USD."),
        (1.0, "Estimated Claude session cost. $1.00 in USD."),
    ])
    func costAccessibilityLabelUsesTheTypedEstimate(usd: Double, expected: String) {
        #expect(SessionDetailsView.costAccessibilityLabel(SessionCostAmount(usd: usd)) == expected)
    }

    @Test func aDisambiguatedTitleReplacesItsSeparateFolderTag() throws {
        var first = AgentSession(id: "one-1", at: at(1))
        var second = AgentSession(id: "two-2", at: at(1))
        first.cwd = "/Projects/bellhop"
        second.cwd = first.cwd
        let sessions = [first, second]
        let tags = RowLabels(sessions).tags
        let row = try #require(SessionReadout.make(sessions, now: at(2), home: "/").first)
        let tag = try #require(tags[first.id])
        #expect(row.task == "New session · one-")
        #expect(RowText.sessionProject(row, tag: tag) == "bellhop")

        first.title = "Review the list"
        let named = try #require(SessionReadout.make([first, second], now: at(2), home: "/").first)
        #expect(RowText.sessionProject(named, tag: tag) == "bellhop · id one-")
    }

    @Test func folderTagsDoNotExposePrefixesOfRejectedIDs() throws {
        var first = AgentSession(id: "password=example-only-value", at: at(1))
        var second = AgentSession(id: "safe-2", at: at(1))
        first.cwd = "/Projects/bellhop"
        second.cwd = first.cwd
        let sessions = [first, second]
        let tag = try #require(RowLabels(sessions).tags[first.id])
        let row = try #require(SessionReadout.make(sessions, now: at(2), home: "/").first)

        #expect(row.task == nil)
        #expect(RowText.sessionProject(row, tag: tag) == "bellhop")
    }

    @Test func childQuestionKeepsItsSourceOriginalWordingAndOptionsAtEveryDensity() throws {
        var session = AgentSession(id: "parent", at: at(1))
        session.apply("SessionStart", ["session_title": "Check fixtures"], at: at(2))
        session.apply("UserPromptSubmit", ["prompt": "Check fixtures"], at: at(3))
        session.apply("SubagentStart", ["agent_id": "child", "agent_type": "Explore"], at: at(4))
        let before = Metrics.groups([session])
        session.apply("PreToolUse", [
            "agent_id": "child", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which fixture should I use?",
                                           "options": [["label": "Legacy"], ["label": "Current"]]]]],
        ], at: at(5))
        let question = try #require(session.attention)
        let savedSummary = session.setAttentionSummary("Choose a fixture", matching: question)
        #expect(savedSummary)
        let row = try #require(SessionReadout.make([session], now: at(9), home: "/").first)
        #expect(RowText.sessionStatus(row, possiblyStaleApproval: false) == "Question")
        #expect(RowText.sessionMark(row.state) == .attention)
        #expect(question.options == ["Legacy", "Current"])
        for density in AppearancePreferences.Detail.allCases {
            let frozen = FrozenOrder(before, detail: density)
            let visible = SessionRowLayout(session, detail: density, frozen: frozen)
            #expect(visible.height == frozen.sessionHeights[session.id])
            let activity = try #require(RowText.sessionActivity(session, readout: row, detail: density))
            #expect(activity.text == "Explore asks: Choose a fixture")
            #expect(activity.original == "Explore asks: Which fixture should I use?")
            let groups = Metrics.groups([session], frozen: frozen)
            let group = try #require(groups.first)
            #expect(group.title == "Working")
            #expect(RowText.sectionCounts(group, readouts: [row.id: row]) == [.init(title: "Needs you", count: 1)])
            #expect(Metrics.questionControl(in: groups, live: [session])?.count == 1)
        }
        let layout = SessionDetailLayout(row, session: session)
        #expect(layout.eventCapacity == 2)
        #expect(layout.detailCapacity == 1)
        #expect(SessionReadout.detailLines(for: session) == [.init(label: "Choices", text: "Legacy · Current")])
        #expect(row.recentEvents.map(RowText.sessionEvent) == ["Subagent observed · Explore", "Prompt submitted"])
    }

    @Test func readyFailureAndYourTurnAreDistinctAndMissingDataDoesNotInventActivity() throws {
        var session = AgentSession(id: "ready", at: .distantPast)
        session.agent = ""
        let missing = try #require(SessionReadout.make([session], now: at(1), home: "/").first)
        #expect(missing.project == nil && missing.task == nil)
        #expect(RowText.sessionAge(missing.freshness) == nil && RowText.sessionContext(missing) == nil)
        #expect(SessionDetailLayout(missing).eventCapacity == 0)
        #expect(RowText.sessionStatus(missing, possiblyStaleApproval: false) == "Unknown")

        session.apply("SessionStart", [:], at: at(2))
        let ready = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(ready, possiblyStaleApproval: false) == "Ready")
        session.apply("Interrupt", [:], at: at(3))
        let turn = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(turn, possiblyStaleApproval: false) == "Your turn")
        session.apply("StopFailure", ["error_details": "The network connection closed"], at: at(4))
        let failed = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(failed, possiblyStaleApproval: false) == "Failed")
        #expect(RowText.sessionMark(failed.state) == .error)
        #expect(RowText.sessionActivity(session, readout: failed, detail: .brief)?.text == "The network connection closed")
    }

    @Test func tallDetailAddsOnlyItsOwnedSpaceToTheScrollableContent() throws {
        var owner = AgentSession(id: "owner", at: at(2))
        owner.title = String(repeating: "Long task heading ", count: 24)
        owner.cwd = "/Projects/owner"
        let others = (0..<18).map { AgentSession(id: "row-\($0)", at: at(2)) }
        let sessions = [owner] + others
        let row = try #require(SessionReadout.make(sessions, now: at(5), home: "/").first)
        #expect(row.task?.count ?? 0 <= 120)
        let open = [owner.id: SessionDetailLayout(row)]
        let full = Metrics.contentHeight(sessions, [], detail: .detailed)
        #expect(Metrics.contentHeight(sessions, [], detail: .detailed, sessionDetails: open)
                    == full + open[owner.id]!.height)
        #expect(Metrics.listHeight(sessions, [], detail: .detailed, sessionDetails: open) == Metrics.maxList)
        #expect(Metrics.contentHeight(others, [], detail: .detailed, sessionDetails: open)
                    == Metrics.contentHeight(others, [], detail: .detailed))
    }
}
