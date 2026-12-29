import AppKit
import Foundation
import Testing
@testable import Bellhop

@MainActor
@Suite struct IslandBellTests {
    @Test func multipleLocalRequestsCountTheirParentOnce() {
        let demo = ApprovalDemo.queue
        let sessions = demo.store.ordered
        let display = demo.display(sessions: sessions, at: at(100))
        #expect(display.position?.count == 2)
        #expect(display.waiting.count == 3)
        let summary = IslandBellSummary(sessions, localWaiting: display.waiting, now: at(100))
        #expect(summary.waitingCount == 3)
        #expect(summary.sessionCount == sessions.count)
    }

    @Test func childRequestsShareTheirParentAndThePeekUsesTheObservedQuestion() throws {
        var parent = AgentSession(id: "parent", at: at(0))
        parent.apply("SubagentStart", ["agent_id": "first", "agent_type": "Explore"], at: at(1))
        parent.apply("SubagentStart", ["agent_id": "second", "agent_type": "Review"], at: at(2))
        parent.apply("PermissionRequest", ["agent_id": "first", "tool_name": "Read",
                                           "tool_input": ["file_path": "Package.swift"]], at: at(3))
        parent.apply("PreToolUse", ["agent_id": "second", "tool_name": "AskUserQuestion",
                                    "tool_input": ["questions": [["question": "Use the release fixture?",
                                                                  "options": [["label": "Release"], ["label": "Debug"]]]]]], at: at(4))
        parent.tty = "ttys007"

        #expect(WaitingSessions.ids(in: [parent, parent], localWaiting: ["parent", "missing"]) == ["parent"])
        let peek = try #require(DecisionPeekContent(parent, localWaiting: []))
        #expect(peek.kind == "Question")
        #expect(peek.asker == "Review · Claude Code")
        #expect(peek.request == "Use the release fixture?")
        #expect(peek.destination == "Answer in terminal")
        #expect(peek.target == .jump("parent"))
        #expect(peek.spokenValue.contains("Use the release fixture?"))
        #expect(peek.spokenValue.contains("Release") && peek.spokenValue.contains("Debug"))
        let local = try #require(DecisionPeekContent(parent, localWaiting: ["parent"]))
        #expect(local.destination == "Open in Bellhop")
        #expect(local.target == .reviewPeek("parent"))
        #expect(local.spokenValue.contains("Click to answer"))
    }

    @Test func onlyAnUnresolvedDecisionRings() {
        var failure = AgentSession(id: "failed", at: at(0))
        failure.phase = .error
        let summary = IslandBellSummary([failure], localWaiting: ["gone"], now: at(100))
        #expect(summary.sessionCount == 1)
        #expect(summary.waitingCount == 0)
        #expect(summary.status == .failed)
        #expect(DecisionPeekContent(failure, localWaiting: []) == nil)

        var stale = AgentSession(id: "stale", at: at(0))
        stale.phase = .attention
        stale.attention = Attention(kind: .permission, title: "Allow Read?")
        stale.possiblyStaleDetachedApproval = true
        #expect(WaitingSessions.ids(in: [failure, stale], localWaiting: []).isEmpty)
        #expect(WaitingSessions.ids(in: [stale], localWaiting: ["stale"]) == ["stale"])
        #expect(DecisionPeekContent(stale, localWaiting: [])?.spokenValue.contains("Possibly stale") == true)
        let live = DecisionPeekContent(stale, localWaiting: ["stale"])
        #expect(live?.destination == "Review in Bellhop")
        #expect(live?.target == .reviewPeek("stale"))
        #expect(live?.spokenValue.contains("Click to answer") == true)
        #expect(live?.spokenValue.contains("Possibly stale") == false)

        let idle = AgentSession(id: "idle", at: at(0))
        let quiet = IslandBellSummary([idle], localWaiting: [], now: at(100))
        #expect(quiet.sessionCount == 0)
        #expect(quiet.waitingCount == 0)
        #expect(quiet.wingWidth(notice: false) == 0)
        #expect(quiet.wingWidth(notice: true) == Metrics.wing)
    }

    @Test func aLocalPermissionSummaryNamesTheBoundRequestRatherThanTheLastObservedTool() throws {
        let demo = ApprovalDemo.notification
        let sessions = demo.store.ordered
        let request = try #require(demo.display(sessions: sessions, at: at(100)).open)
        var session = try #require(sessions.first { $0.id == request.sessionID })
        session.attention = Attention(kind: .permission, title: "Allow Edit?")

        let preview = try #require(DecisionPeekContent(session, localWaiting: [session.id], permission: request))
        #expect(preview.kind == "Permission")
        #expect(preview.request == "Allow Bash?")
        #expect(preview.asker == session.harnessLabel)
        #expect(preview.target == .reviewPeek(session.id, requestID: request.id))
    }

    @Test func collapsedWingsMakeRoomForFailuresDecisionsAndNotices() {
        var failure = AgentSession(id: "failure", at: at(0))
        failure.phase = .error
        let bare = IslandBellSummary([failure], localWaiting: [], now: at(0))
        #expect(bare.wingWidth(notice: false) >= minimumWing(for: .failed, markerWidth: 12))
        #expect(bare.wingWidth(notice: true) == bare.wingWidth(notice: false) + 12)

        let pending = (0..<12).map { AgentSession(id: "waiting-\($0)", at: at(0)) }
        let combined = IslandBellSummary([failure] + pending, localWaiting: Set(pending.map(\.id)), now: at(0))
        #expect(combined.sessionCount == 13)
        #expect(combined.waitingCount == 12)
        #expect(combined.status == .failed)
        #expect(combined.wingWidth(notice: false) > bare.wingWidth(notice: true))
        #expect(combined.wingWidth(notice: true) == combined.wingWidth(notice: false) + 12)
    }

    @Test func collapsedRoutineStatesUseDistinctSymbolsAndActionableStatesUseWords() {
        #expect(IslandBellSummary.Status.working.routineSymbol == "waveform")
        #expect(IslandBellSummary.Status.ready.routineSymbol == "checkmark")
        #expect(IslandBellSummary.Status.stale.routineSymbol == "clock")
        #expect(IslandBellSummary.Status.pendingReview.routineSymbol == "hourglass")
        #expect(IslandBellSummary.Status.check.routineSymbol == nil)
        #expect(IslandBellSummary.Status.failed.routineSymbol == nil)
    }

    @Test func threeDigitRoutineCountExpandsTheWingsToFit() {
        let sessions = (0..<100).map { index in
            var session = AgentSession(id: "working-\(index)", at: at(0))
            session.phase = .working
            return session
        }
        let summary = IslandBellSummary(sessions, localWaiting: [], now: at(0))
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        #expect(summary.status == .working && summary.sessionLabel == "100 sessions")
        #expect(summary.wingWidth(notice: false) > 32)
        #expect(summary.wingWidth(notice: false) == RowMeasure.width("100", digits) + 12)
    }

    @Test func aPendingOfferFitsBothAnEmptyNotchAndBusyWings() {
        let empty = IslandBellSummary([], localWaiting: [], now: at(0))
        #expect(empty.sessionCount == 0 && empty.waitingCount == 0)
        #expect(empty.wingWidth(notice: false, updateAvailable: true) == Metrics.wing)

        var session = AgentSession(id: "failed", at: at(0))
        session.phase = .error
        let busy = IslandBellSummary([session], localWaiting: [session.id], now: at(0))
        let withNoticeAndSignals = busy.wingWidth(notice: true, signalCount: 2)
        #expect(busy.waitingCount == 1 && busy.status == .failed)
        #expect(busy.wingWidth(notice: true, updateAvailable: true, signalCount: 2)
                == withNoticeAndSignals + UpdateMark.width + IslandBellSummary.wingSpacing)

        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.notices.raise(StatusNotice.appUpdate(for: .available(UpdateOffer(version: "0.3.1")))!)
        #expect(Metrics.bodySize(.collapsed, ui, [], [], now: at(0)).width == 200 + 2 * Metrics.wing)
    }

    @Test func collapsedWorkRequiresARecentObservation() {
        var work = AgentSession(id: "work", at: at(0))
        work.phase = .working
        let boundary = SessionReadout.staleAfter
        let fresh = IslandBellSummary([work], localWaiting: [], now: at(boundary - 0.001))
        #expect(fresh.status == .working)
        #expect(fresh.wingWidth(notice: false) == 32)

        let stale = IslandBellSummary([work], localWaiting: [], now: at(boundary))
        #expect(stale.status == .stale)
        #expect(stale.wingWidth(notice: false) == 32)
        #expect(stale.sessionCount == 1)

        var active = AgentSession(id: "active", at: at(boundary))
        active.phase = .working
        let mixed = IslandBellSummary([work, active], localWaiting: [], now: at(boundary))
        #expect(mixed.status == .working)
        #expect(mixed.wingWidth(notice: false) == fresh.wingWidth(notice: false))

        work.updatedAt = .distantPast
        let unknown = IslandBellSummary([work], localWaiting: [], now: at(boundary))
        #expect(unknown.status == .check)
        #expect(unknown.wingWidth(notice: false) >= minimumWing(for: .check))
    }

    @Test func answerDestinationUsesTheKnownHost() {
        var question = AgentSession(id: "editor", at: at(0))
        question.agent = CodexHistory.agent
        question.phase = .attention
        question.attention = Attention(kind: .question, title: "Question for you", detail: "Keep the draft?")
        question.originator = "codex_vscode"
        #expect(DecisionPeekContent(question, localWaiting: [])?.destination == "Answer in VS Code")
        question.originator = nil
        #expect(DecisionPeekContent(question, localWaiting: [])?.destination == "Open session")
    }

    private func minimumWing(for status: IslandBellSummary.Status, markerWidth: CGFloat = 0) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let label = RowMeasure.width(status.rawValue, font)
        return max(Metrics.wing, label + markerWidth + IslandBellSummary.wingInset)
    }
}
