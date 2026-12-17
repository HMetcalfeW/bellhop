import Foundation
import Testing
@testable import Bellhop

/// Built at run time so no scanner mistakes this file for one that holds a credential.
private func fakeKey() -> String { "sk-ant-" + String(repeating: "Zx9_", count: 8) }

@Suite struct ReducerTests {
    @Test func promptToolStopEndsInYourTurn() {
        var s = session()
        run(&s, [
            ("SessionStart", ["source": "startup", "cwd": "/Users/x/proj", "model": "opus"]),
            ("UserPromptSubmit", ["prompt": "  fix   the\nbug "]),
        ])
        #expect(s.phase == .working)
        #expect(s.lastPrompt == "fix the bug")
        #expect(s.project == "proj")
        #expect(s.model == "opus")

        s.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "ls -la\necho hi"]], at: at(5))
        #expect(s.phase == .working)
        #expect(s.tool == ToolActivity(name: "Bash", summary: "ls -la"))

        s.apply("PostToolUse", ["tool_name": "Bash"], at: at(6))
        #expect(s.phase == .working)

        s.apply("Stop", ["last_assistant_message": "All  done.\n\nTests pass."], at: at(7))
        #expect(s.phase == .yourTurn)
        #expect(s.lastMessage == "All done. Tests pass.")
        #expect(s.tool == nil)
        #expect(s.attention == nil)
        #expect(s.pillLabel == "your turn")
    }

    @Test func stopWithoutMessageKeepsPreviousMessage() {
        var s = session()
        s.apply("Stop", ["last_assistant_message": "first"], at: at(1))
        s.apply("UserPromptSubmit", ["prompt": "again"], at: at(2))
        s.apply("Stop", [:], at: at(3))
        #expect(s.lastMessage == "first")
    }

    @Test func aMainThreadPromptCountsItsTimeAndWhetherItHeldASecret() {
        var s = session()
        #expect(s.userPromptSerial == 0 && s.lastPromptAt == nil && !s.lastPromptHadSecret)
        s.apply("UserPromptSubmit", ["prompt": "fix the build"], at: at(1))
        #expect(s.userPromptSerial == 1 && s.lastPromptAt == at(1) && !s.lastPromptHadSecret)
        s.apply("UserPromptSubmit", ["prompt": "use \(fakeKey()) to call it"], at: at(2))
        #expect(s.userPromptSerial == 2 && s.lastPromptAt == at(2) && s.lastPromptHadSecret)
        // The flag describes the newest prompt only.
        s.apply("UserPromptSubmit", ["prompt": "thanks"], at: at(3))
        #expect(s.userPromptSerial == 3 && !s.lastPromptHadSecret)
    }

    @Test func aSecretIsJudgedOnTheWholePromptNotOnWhatCleanKept() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": String(repeating: "word ", count: 200) + "use \(fakeKey())"], at: at(1))
        #expect(s.lastPrompt?.contains("sk-ant") == false, "the stored prompt is cut at 600 characters")
        #expect(s.lastPromptHadSecret)
    }

    @Test func aPromptWithNoTextStillCountsAndStartsTheTurn() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        #expect(s.phase == .working && s.userPromptSerial == 1)
        #expect(s.lastPrompt == nil && !s.lastPromptHadSecret)
    }

    @Test(arguments: RelayedForm.allCases)
    func aWholeRelayedPromptStartsTheTurnWithoutCountingAsAPrompt(form: RelayedForm) {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": form.message("do the thing")], at: at(1))
        #expect(s.phase == .working)
        #expect(s.userPromptSerial == 0 && s.lastPromptAt == nil && !s.lastPromptHadSecret)
        #expect(s.lastPrompt == nil && s.firstPrompt == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aSecretInARelayedPromptIsFlaggedThoughThePromptCountsForNothing(form: RelayedForm) {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "fix the build"], at: at(1))
        s.apply("UserPromptSubmit", ["prompt": form.message("use \(fakeKey()) to call it")], at: at(2))
        #expect(s.lastPromptHadSecret)
        #expect(s.userPromptSerial == 1 && s.lastPromptAt == at(1) && s.lastPrompt == "fix the build")
    }

    @Test(arguments: RelayedForm.allCases)
    func aSecretInTheRelayedPartOfAMixedPromptIsFlaggedAndNeverStored(form: RelayedForm) {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "please merge it\n" + form.message("the token is \(fakeKey())")], at: at(1))
        #expect(s.lastPromptHadSecret)
        #expect(s.userPromptSerial == 1 && s.lastPrompt == "please merge it" && s.firstPrompt == "please merge it")
    }

    @Test func aRelayedPromptWithNoSecretClearsTheFlagOfTheOneBefore() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "use \(fakeKey()) to call it"], at: at(1))
        #expect(s.lastPromptHadSecret)
        s.apply("UserPromptSubmit", ["prompt": RelayedForm.agentMessage.message("all clear, carry on")], at: at(2))
        #expect(!s.lastPromptHadSecret)
        #expect(s.userPromptSerial == 1 && s.lastPromptAt == at(1))
    }

    @Test func aClassifierRunSessionStoresNoPromptAndNoSerial() {
        var s = session()
        s.classifierRun = true
        s.apply("UserPromptSubmit", ["prompt": "judge this title"], at: at(1))
        #expect(s.phase == .working)
        #expect(s.userPromptSerial == 0 && s.lastPromptAt == nil && s.lastPrompt == nil && s.firstPrompt == nil)
        s.apply("UserPromptSubmit", ["prompt": "use \(fakeKey()) to judge it"], at: at(2))
        #expect(!s.lastPromptHadSecret)
    }

    @Test func aWorkersPromptAndASubagentsPromptCountForNothing() {
        var s = codexSession()
        s.apply("UserPromptSubmit", ["prompt": "the user's prompt", "transcript_path": codexMainThread], at: at(1))
        #expect(s.userPromptSerial == 1 && s.lastPrompt == "the user's prompt")
        s.apply("UserPromptSubmit", ["prompt": "a worker's task", "transcript_path": codexWorkerThread], at: at(2))
        s.apply("UserPromptSubmit", ["prompt": "a subagent's task", "agent_id": "child"], at: at(3))
        #expect(s.userPromptSerial == 1 && s.lastPrompt == "the user's prompt" && s.lastPromptAt == at(1))
    }

    @Test func askUserQuestionThenPostToolUse() {
        var s = session()
        s.apply("UserPromptSubmit", ["prompt": "go"], at: at(1))
        s.apply("PreToolUse", askQuestion, at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .question)
        #expect(s.attention?.title == "Question for you")
        #expect(s.attention?.detail == "Which database? Pick one")
        #expect(s.attention?.options == ["Postgres", "SQLite", "A", "B"])  // capped at 4
        #expect(s.pillLabel == "question")

        s.apply("PostToolUse", ["tool_name": "AskUserQuestion"], at: at(3))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    @Test func multipleQuestionsTitle() {
        let a = AgentSession.blockingAttention("AskUserQuestion", ["questions": [["question": "a"], ["question": "b"]]])
        #expect(a?.title == "2 questions for you")
        let empty = AgentSession.blockingAttention("AskUserQuestion", [:])
        #expect(empty?.detail == nil)
        #expect(empty?.options == [])
    }

    @Test func exitPlanModeUsesFirstMeaningfulLine() {
        let a = AgentSession.blockingAttention("ExitPlanMode", ["plan": "\n## **Refactor the store**\n- step 1"])
        #expect(a?.kind == .plan)
        #expect(a?.detail == "Refactor the store")
        #expect(AgentSession.blockingAttention("Bash", [:]) == nil)

        var s = session()
        s.apply("PreToolUse", ["tool_name": "ExitPlanMode", "tool_input": ["plan": "# Plan"]], at: at(1))
        #expect(s.phase == .attention)
        #expect(s.pillLabel == "plan")
    }

    @Test func permissionRequestForBash() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]], at: at(2))
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]], at: at(3))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .permission)
        #expect(s.attention?.title == "Allow Bash?")
        #expect(s.attention?.detail == "rm -rf build")
        #expect(s.pillLabel == "permission")
        s.apply("PostToolUse", [:], at: at(4))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
    }

    @Test func permissionRequestForAskUserQuestionKeepsExistingQuestion() {
        var s = session()
        s.apply("PreToolUse", askQuestion, at: at(1))
        let before = s.attention
        s.apply("PermissionRequest", askQuestion, at: at(2))
        #expect(s.attention == before)
        #expect(s.attention?.kind == .question)
        #expect(s.phase == .attention)
    }

    @Test func permissionRequestForAskUserQuestionWithoutPriorQuestionCreatesIt() {
        var s = session()
        s.apply("PermissionRequest", askQuestion, at: at(1))
        #expect(s.attention?.kind == .question)
        #expect(s.attention?.options.first == "Postgres")
    }

    @Test func permissionRequestForMcpToolLabel() {
        var s = session()
        s.apply("PermissionRequest", ["tool_name": "mcp__github__create_issue", "tool_input": ["title": "x"]], at: at(1))
        #expect(s.attention?.title == "Allow github · create_issue?")
    }

    @Test func permissionPromptNotificationWhenAlreadyInAttentionIsNoOp() {
        var s = session()
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make"]], at: at(1))
        let before = s.attention
        let since = s.phaseSince
        s.apply("Notification", ["notification_type": "permission_prompt", "message": "Claude needs permission"], at: at(2))
        #expect(s.attention == before)
        #expect(s.phaseSince == since)
    }

    @Test func permissionPromptNotificationWhenWorkingEntersAttention() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Notification", ["notification_type": "permission_prompt", "message": " Claude   needs permission "], at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .permission)
        #expect(s.attention?.title == "Claude needs permission")

        var t = session()
        t.apply("Notification", ["notification_type": "permission_prompt"], at: at(1))
        #expect(t.attention?.title == "Needs your permission")
    }

    @Test func idlePromptWhileWorkingMeansYourTurn() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/a/b.swift"]], at: at(2))
        s.apply("Notification", ["notification_type": "idle_prompt"], at: at(3))
        #expect(s.phase == .yourTurn)
        #expect(s.tool == nil)
    }

    @Test func idlePromptIgnoredOutsideWorking() {
        var s = session()
        s.apply("Notification", ["notification_type": "idle_prompt"], at: at(1))
        #expect(s.phase == .idle)
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "x"]], at: at(2))
        s.apply("Notification", ["notification_type": "idle_prompt"], at: at(3))
        #expect(s.phase == .attention)
    }

    @Test func elicitationDialog() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Notification", ["notification_type": "elicitation_dialog", "message": "Enter token"], at: at(2))
        #expect(s.phase == .attention)
        #expect(s.attention?.kind == .input)
        #expect(s.attention?.title == "Enter token")
        #expect(s.pillLabel == "needs you")
        s.apply("Notification", ["notification_type": "elicitation_dialog"], at: at(3))
        #expect(s.attention?.title == "Waiting for your input")
    }

    @Test func unknownNotificationAndEventAreIgnored() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("Notification", ["notification_type": "auth_success"], at: at(2))
        s.apply("SomethingNew", [:], at: at(3))
        #expect(s.phase == .working)
        #expect(s.updatedAt == at(3))
    }

    @Test func interruptEvent() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "sleep 99"]], at: at(2))
        s.apply("Interrupt", [:], at: at(3))
        #expect(s.phase == .yourTurn)
        #expect(s.tool == nil)
        #expect(s.attention == nil)
    }

    @Test func postToolUseFailureInterrupt() {
        var s = session()
        s.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "x"]], at: at(1))
        s.apply("PostToolUseFailure", ["is_interrupt": true], at: at(2))
        #expect(s.phase == .yourTurn)
        #expect(s.tool == nil)
    }

    @Test func postToolUseFailureNormalKeepsWorking() {
        var s = session()
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "x"]], at: at(1))
        s.apply("PostToolUseFailure", ["is_interrupt": false], at: at(2))
        #expect(s.phase == .working)
        #expect(s.attention == nil)
        s.apply("PostToolUseFailure", [:], at: at(3))
        #expect(s.phase == .working)
    }

    @Test func stopFailureIsError() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("StopFailure", ["error": "rate_limit", "error_details": "429  Too many\nrequests"], at: at(2))
        #expect(s.phase == .error)
        #expect(s.lastMessage == "429 Too many requests")
        #expect(s.pillLabel == "error")

        var t = session()
        t.apply("StopFailure", ["error": "billing_error"], at: at(1))
        #expect(t.lastMessage == "billing_error")
        var u = session()
        u.apply("StopFailure", [:], at: at(1))
        #expect(u.lastMessage == "The turn failed")
    }

    @Test func sessionStartCompactKeepsPhase() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(1))
        s.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "make"]], at: at(2))
        let since = s.phaseSince
        s.apply("SessionStart", ["source": "compact", "model": "sonnet"], at: at(3))
        #expect(s.phase == .working)
        #expect(s.tool?.name == "Bash")
        #expect(s.phaseSince == since)
        #expect(s.model == "sonnet")
    }

    @Test func sessionStartStartupResetsToIdle() {
        var s = session()
        s.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "x"]], at: at(1))
        s.apply("SessionStart", ["source": "startup", "session_title": "  My   title "], at: at(2))
        #expect(s.phase == .idle)
        #expect(s.attention == nil)
        #expect(s.tool == nil)
        #expect(s.title == "My title")
        #expect(s.pillLabel == "ready")
        #expect(s.phaseSince == at(2))
        // resume and clear also reset
        s.apply("UserPromptSubmit", [:], at: at(3))
        s.apply("SessionStart", ["source": "resume"], at: at(4))
        #expect(s.phase == .idle)
    }

    @Test func phaseSinceOnlyChangesWithPhase() {
        var s = session()
        s.apply("UserPromptSubmit", [:], at: at(10))
        #expect(s.phaseSince == at(10))
        s.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/a"]], at: at(20))
        s.apply("PostToolUse", [:], at: at(30))
        s.apply("PreToolUse", ["tool_name": "Grep", "tool_input": ["pattern": "x"]], at: at(40))
        #expect(s.phase == .working)
        #expect(s.phaseSince == at(10))
        #expect(s.updatedAt == at(40))
        s.apply("Stop", [:], at: at(50))
        #expect(s.phaseSince == at(50))
        s.apply("Stop", [:], at: at(60))
        #expect(s.phaseSince == at(50))
        #expect(s.startedAt == t0)
    }

    @Test func cwdUpdatesAndIgnoresEmpty() {
        var s = session()
        s.apply("UserPromptSubmit", ["cwd": "/a/b"], at: at(1))
        s.apply("PostToolUse", ["cwd": ""], at: at(2))
        #expect(s.cwd == "/a/b")
        #expect(s.project == "b")
        #expect(session().project == "session")
    }

    @Test func phaseOrderingAndLiveness() {
        #expect(Phase.allCases.sorted { $0.rank < $1.rank } == [.attention, .error, .yourTurn, .working, .idle])
        #expect(Phase.working.isLive && Phase.attention.isLive)
        #expect(!Phase.yourTurn.isLive && !Phase.idle.isLive && !Phase.error.isLive)
    }
}

@Suite struct HelperTests {
    @Test func summarizeByTool() {
        typealias A = AgentSession
        #expect(A.summarize("Bash", ["command": "git status\ngit diff"]) == "git status")
        #expect(A.summarize("Bash", [:]) == "")
        #expect(A.summarize("Read", ["file_path": "/a/b/c.swift"]) == "c.swift")
        #expect(A.summarize("Edit", ["file_path": "/a/b/d.swift"]) == "d.swift")
        #expect(A.summarize("Write", [:]) == "")
        #expect(A.summarize("Grep", ["pattern": "foo"]) == "“foo”")
        #expect(A.summarize("Glob", ["pattern": "**/*.swift"]) == "**/*.swift")
        #expect(A.summarize("WebFetch", ["url": "https://example.com/a/b"]) == "example.com")
        #expect(A.summarize("WebSearch", ["query": "swift testing"]) == "swift testing")
        #expect(A.summarize("Agent", ["description": "explore"]) == "explore")
        #expect(A.summarize("Task", ["description": "do"]) == "do")
        #expect(A.summarize("TodoWrite", [:]) == "updating the plan")
        #expect(A.summarize("mcp__x__y", ["description": "line1\nline2"]) == "line1")
        #expect(A.summarize("mcp__x__y", ["query": "q"]) == "q")
        #expect(A.summarize("Whatever", [:]) == "")
    }

    @Test func toolLabel() {
        #expect(AgentSession.toolLabel("Bash") == "Bash")
        #expect(AgentSession.toolLabel("mcp__server__tool") == "server · tool")
        #expect(AgentSession.toolLabel("mcp__server__ns__tool") == "server · ns · tool")
        #expect(AgentSession.toolLabel("mcp__server") == "server")
    }

    @Test func cleanCollapsesWhitespace() {
        #expect(AgentSession.clean("  a \t b\n\n c  ") == "a b c")
        #expect(AgentSession.clean("") == "")
        #expect(AgentSession.clean(" \n ") == "")
    }

    @Test func cleanCapsLength() {
        let long = String(repeating: "x", count: 601)
        let out = AgentSession.clean(long)
        #expect(out.count == 601)
        #expect(out.hasSuffix("…"))
        #expect(out.dropLast().count == 600)
        let exact = String(repeating: "y", count: 600)
        #expect(AgentSession.clean(exact) == exact)
        #expect(AgentSession.clean(String(repeating: "word ", count: 400)).count == 601)
    }
}
