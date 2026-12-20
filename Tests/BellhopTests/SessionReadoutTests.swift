import Foundation
import Testing
@testable import Bellhop

@Suite struct SessionReadoutTests {
    private let home = "/Users/demo"

    private func read(_ session: AgentSession, now: Date = at(10)) throws -> SessionReadout {
        try #require(SessionReadout.make([session], now: now, home: home).first)
    }

    @Test func liveCheckoutAndHarnessProvideContext() throws {
        var s = session()
        s.agent = "codex"
        s.tty = "ttys001"
        s.checkout = Git.Checkout(path: "/work/menu-readout", repository: "/work/Bellhop", head: .branch("main"))
        run(&s, [
            ("SessionStart", ["session_title": "Review menu interactions", "model": "gpt-6.2-sol"]),
            ("UserPromptSubmit", ["cwd": "/work/menu-readout/Sources", "prompt": "Read the menu code"]),
            ("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/work/menu-readout/Sources/Menu.swift"]]),
            ("PostToolUse", ["tool_name": "Read"]),
        ])

        let row = try read(s)
        #expect(row.id == s.id)
        #expect(row.task == "Review menu interactions")
        #expect(row.project == "menu-readout")
        #expect(row.agent == "Codex CLI")
        #expect(row.model == "gpt-6.2-sol")
        #expect(row.branch == "main")
        #expect(row.state == .working)
        #expect(row.lastAction == .init(verb: "Requested read", object: "Menu.swift", source: .main))
        #expect(row.freshness == .fresh(age: 6))
        #expect(row.recentEvents == [.init(kind: .promptSubmitted, at: at(2))])
    }

    @Test func duplicateTaskAndProjectNamesRemainDistinguishable() {
        var first = session("one-1")
        var second = session("two-2")
        first.cwd = "/work/team-one/client"
        second.cwd = "/work/team-two/client"
        first.title = "Review tests"
        second.title = first.title

        let rows = SessionReadout.make([first, second], now: at(10), home: home)
        #expect(rows.map(\.id) == [first.id, second.id])
        #expect(rows.map(\.task) == ["Review tests · one-", "Review tests · two-"])
        #expect(rows.map(\.project) == ["team-one/client", "team-two/client"])
    }

    @Test func longSingleWordPromptKeepsItsDisplayEllipsis() throws {
        var s = session()
        let word = String(repeating: "menu", count: 18)
        s.apply("UserPromptSubmit", ["prompt": word], at: at(1))
        let expected = String(word.prefix(Headline.limit - 1)).capitalized + "…"
        #expect(try read(s).task == expected)
    }

    @Test func duplicateTaskSuffixesAreCheckedBeforeDisplay() {
        var first = session("password=example-only-value")
        var second = session("safe-2")
        first.title = "Check the menu"
        second.title = first.title
        first.tty = "password=example-only-terminal"
        second.tty = "ttys002"

        let rows = SessionReadout.make([first, second], now: at(10), home: home)
        #expect(rows.map(\.task) == ["Check the menu", "Check the menu · ttys002"])
    }

    @Test func untitledSessionsWithoutAFolderUseDistinctTerminalsOrSafeIDs() {
        var first = session("one-1")
        var second = session("two-2")
        first.tty = "ttys001"
        second.tty = "ttys002"

        let separate = SessionReadout.make([first, second], now: at(10), home: home)
        #expect(separate.map(\.project) == [nil, nil])
        #expect(separate.map(\.task) == ["New session · ttys001", "New session · ttys002"])
        #expect(separate.allSatisfy { $0.taskIsDisambiguated })

        second.tty = first.tty
        let shared = SessionReadout.make([first, second], now: at(10), home: home)
        #expect(shared.map(\.task) == ["New session · one-", "New session · two-"])

        let alone = SessionReadout.make([first], now: at(10), home: home)
        #expect(alone.map(\.task) == [nil])
        #expect(alone.map(\.taskIsDisambiguated) == [false])
    }

    @Test func missingContextHasNoActivityOrHistory() throws {
        var s = AgentSession(id: "unknown", at: .distantPast)
        s.agent = ""
        let row = try read(s)
        #expect(row.task == nil)
        #expect(row.project == nil)
        #expect(row.agent == nil)
        #expect(row.model == nil)
        #expect(row.branch == nil)
        #expect(row.state == .unknown)
        #expect(row.freshness == .unknown)
        #expect(row.lastAction == nil)
        #expect(row.recentEvents.isEmpty)
    }

    @Test func observedReadyWorkingYourTurnAndFailureStayDistinct() throws {
        var s = session()
        s.apply("SessionStart", [:], at: at(1))
        #expect(try read(s).state == .ready)

        s.apply("UserPromptSubmit", ["prompt": "Check the change"], at: at(2))
        let working = try read(s)
        #expect(working.state == .working)
        #expect(working.lastAction == nil)

        s.apply("Interrupt", [:], at: at(3))
        let interrupted = try read(s)
        #expect(interrupted.state == .yourTurn)
        #expect(interrupted.lastAction == nil)

        s.apply("StopFailure", ["error_details": "The harness disconnected"], at: at(4))
        let failed = try read(s, now: at(600))
        #expect(failed.state == .failed)
        #expect(failed.freshness == .stale(age: 596))
        #expect(failed.lastAction == nil)
    }

    @Test func staleOrFutureWorkingDataLosesItsAction() throws {
        var s = session()
        run(&s, [
            ("UserPromptSubmit", ["prompt": "Run checks"]),
            ("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test\nprintf done"]]),
        ])
        let edge = SessionReadout.staleAfter + 2
        #expect(try read(s, now: at(edge - 1)).lastAction == .init(verb: "Called shell", object: nil, source: .main))

        let stale = try read(s, now: at(edge))
        #expect(stale.freshness == .stale(age: SessionReadout.staleAfter))
        #expect(stale.state == .unknown)
        #expect(stale.lastAction == nil)
        #expect(stale.recentEvents.isEmpty)

        let future = try read(s, now: at(0))
        #expect(future.freshness == .unknown)
        #expect(future.state == .unknown)
        #expect(future.lastAction == nil)
        #expect(future.recentEvents.isEmpty)
    }

    @Test func childReadIsAttributedWhenNoParentToolCompetes() throws {
        var s = session()
        run(&s, [
            ("UserPromptSubmit", ["prompt": "Review the setup"]),
            ("PreToolUse", ["tool_name": "Edit", "tool_input": ["file_path": "/work/Parent.swift"]]),
            ("SubagentStart", ["agent_id": "worker", "agent_type": "Explore"]),
        ])
        #expect(s.tool?.summary == "Parent.swift")
        #expect(try read(s).lastAction == nil)

        s.apply("PreToolUse", ["agent_id": "worker", "tool_name": "Read",
                               "tool_input": ["file_path": "/work/Setup.swift"]], at: at(4))
        #expect(s.tool?.summary == "Parent.swift")
        #expect(try read(s).lastAction == nil)

        s.apply("PreToolUse", ["tool_name": "Write", "tool_input": ["file_path": "/work/Draft.md"]], at: at(4))
        #expect(s.tool?.summary == "Draft.md")
        #expect(s.subagents.first?.tool?.summary == "Setup.swift")
        #expect(try read(s).lastAction == nil)

        s.apply("PreToolUse", ["tool_name": "Write", "tool_input": ["file_path": "/work/Notes.md"]], at: at(5))
        #expect(try read(s).lastAction == .init(verb: "Requested write", object: "Notes.md", source: .main))

        s.apply("Stop", [:], at: at(6))
        #expect(s.tool == nil)
        #expect(try read(s).lastAction == .init(verb: "1 agent working", object: nil, source: .session))

        s.apply("PreToolUse", ["agent_id": "worker", "tool_name": "Read",
                               "tool_input": ["file_path": "/work/Menu.swift"]], at: at(7))
        let working = try read(s)
        #expect(working.state == .working)
        #expect(working.lastAction == .init(verb: "Requested read", object: "Menu.swift",
                                             source: .subagent(name: "Explore")))

        let stale = try read(s, now: at(7 + SessionReadout.staleAfter))
        #expect(stale.state == .unknown)
        #expect(stale.lastAction == nil)

        s.apply("SubagentStop", ["agent_id": "worker"], at: at(8))
        let finished = try read(s)
        #expect(finished.state == .yourTurn)
        #expect(finished.lastAction == nil)
    }

    @Test func childQuestionStaysPendingWithItsSourceAndAnEventAge() throws {
        var s = session()
        run(&s, [
            ("SessionStart", [:]),
            ("UserPromptSubmit", ["prompt": "Review the setup"]),
            ("SubagentStart", ["agent_id": "worker", "agent_type": "Explore"]),
            ("PreToolUse", ["agent_id": "worker", "tool_name": "AskUserQuestion",
                            "tool_input": ["questions": [["question": "Which fixture should I use?"]]]]),
        ])
        let request = SessionReadout.State.request(.init(kind: .question, source: .subagent(name: "Explore"),
                                                         preview: "Which fixture should I use?"))
        let row = try read(s)
        #expect(row.state == request)
        #expect(row.lastAction == nil)
        #expect(row.recentEvents == [.init(kind: .subagentObserved(name: "Explore"), at: at(3)),
                                     .init(kind: .promptSubmitted, at: at(2))])

        let stale = try read(s, now: at(600))
        #expect(stale.state == request)
        #expect(stale.freshness == .stale(age: 596))

        s.apply("PostToolUse", ["agent_id": "worker", "tool_name": "AskUserQuestion"], at: at(5))
        #expect(try read(s).state == .working)
    }

    @Test func permissionAndPlanDataStayOutOfPreview() throws {
        var s = session()
        let command = "swift test\nprintf done"
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": command]], at: at(1))
        #expect(s.attention?.detail == "swift test")
        let permission = try read(s)
        #expect(permission.state == .request(.init(kind: .permission, source: .main, preview: nil)))
        #expect(permission.lastAction == nil)

        s.apply("PreToolUse", ["tool_name": "ExitPlanMode", "tool_input": ["plan": "# Outline\n1. Verify"]], at: at(2))
        #expect(s.attention?.detail == "Outline")
        let plan = try read(s)
        #expect(plan.state == .request(.init(kind: .plan, source: .main, preview: nil)))
        #expect(plan.lastAction == nil)
    }

    @Test func historyUsesOnlyTheTwoNewestVerifiedEvents() throws {
        var s = session()
        run(&s, [
            ("UserPromptSubmit", ["prompt": "Check the changes"]),
            ("SubagentStart", ["agent_id": "first", "agent_type": "Review"]),
            ("SubagentStart", ["agent_id": "second", "agent_type": "Explore"]),
            ("PreToolUse", ["agent_id": "inferred", "agent_type": "Worker", "tool_name": "Read"]),
        ])
        #expect(try read(s).recentEvents == [.init(kind: .subagentObserved(name: "Explore"), at: at(3)),
                                             .init(kind: .subagentObserved(name: "Review"), at: at(2))])

        s.apply("UserPromptSubmit", ["prompt": "Now check keyboard navigation"], at: at(5))
        #expect(try read(s).recentEvents == [.init(kind: .promptSubmitted, at: at(5))])

        s.apply("SessionStart", ["source": "resume"], at: at(6))
        #expect(try read(s).recentEvents.isEmpty)
    }

    @Test func textIsCheckedBeforeTruncationAndToolInputIsNeverAnObject() throws {
        var s = session()
        s.foundTitle = "Check menu layout"
        s.title = String(repeating: "x", count: 72) + " password=example-only-value"
        run(&s, [
            ("UserPromptSubmit", ["prompt": "Look for duplicate labels"]),
            ("PreToolUse", ["tool_name": "Grep", "tool_input": ["pattern": "private query text"]]),
        ])
        let row = try read(s)
        #expect(row.task == "Check menu layout")
        #expect(row.lastAction == .init(verb: "Called tool", object: "Grep", source: .main))

        s.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Use password=example-only-value?"], at: at(3))
        #expect(try read(s).state == .request(.init(kind: .input, source: .main, preview: nil)))
    }
}
