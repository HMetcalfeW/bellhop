import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct CodexWorkerReviewPresentationTests {
    private let now = Snapshot.fixtureDate

    @Test func workerPermissionStaysVisibleWithNeutralCopy() throws {
        let shot = try Snapshot.workerPermissionReviewShot(now: now)
        let session = try #require(shot.store.ordered.first)
        let worker = try #require(session.attentionFrom)
        #expect(shot.store.ordered.map(\.id) == [session.id])
        #expect(session.attention?.kind == .permission)
        #expect(WaitingSessions.ids(in: [session], localWaiting: []) == [session.id])
        #expect(RowText.headerRight([session], localWaiting: [], now: now) == .init(text: "1 pending", phase: .idle))
        #expect(RowText.headerRight([session], localWaiting: [], now: now, compact: true)
                == .init(text: "1", phase: .idle, symbol: "hourglass"))

        let group = try #require(Metrics.groups([session]).first)
        #expect(group.sessions.map(\.id) == [session.id])
        #expect(RowText.sectionCounts(group) == [.init(title: "Pending review", count: 1)])
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
        let layout = SessionRowLayout(session, readout: readout, detail: .brief, section: group.title)
        let pending = RowText.isPendingWorkerReview(session, localWaiting: [])
        #expect(layout.caption == "Permission")
        #expect(RowText.sessionActivity(session, readout: readout, detail: .brief, pendingWorkerReview: pending)?.text
                == "review-release-branch · Bash request in Codex")
        #expect(RowText.activity(session).text == "review-release-branch asks: Allow Bash?")

        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        let tree = AgentTreeLayout(session: session, disclosure: disclosure, pendingWorkerReview: pending)
        #expect(tree.summaryText == "1 agent pending review")
        #expect(tree.rows.map(\.stateText) == ["Pending review"])
        #expect(tree.rows.map(\.target) == [.agentNode(session: session.id, agent: worker)])
    }

    @Test func localWaiterTakesPriorityOverTheWorkerPermission() throws {
        let session = try permissionSession()
        let waiting: Set<String> = [session.id]
        let pending = RowText.isPendingWorkerReview(session, localWaiting: waiting)
        let group = try #require(Metrics.groups([session]).first)
        #expect(!pending)
        #expect(RowText.headerRight([session], localWaiting: waiting, now: now)?.text == "1 needs you")
        #expect(RowText.sectionCounts(group, localWaiting: waiting) == [.init(title: "Needs you", count: 1)])
        #expect(AgentTreeLayout(session: session, disclosure: .init(), pendingWorkerReview: pending).summaryText
                == "1 agent waiting")
    }

    @Test func mixedRowsCountOnlyTheHumanPromptOrError() throws {
        let pending = try permissionSession()
        var direct = AgentSession(id: "terminal", at: now)
        direct.agent = "codex"
        direct.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "git status"]],
                     at: now)
        #expect(RowText.headerRight([pending, direct], localWaiting: [], now: now)
                == .init(text: "1 needs you", phase: .attention))
        let group = try #require(Metrics.groups([pending, direct]).first)
        #expect(RowText.sectionCounts(group) == [.init(title: "Needs you", count: 1),
                                                .init(title: "Pending review", count: 1)])

        var error = AgentSession(id: "error", at: now)
        error.phase = .error
        #expect(RowText.headerRight([pending, error], localWaiting: [], now: now)
                == .init(text: "1 needs you", phase: .error))
    }

    @Test func parentPermissionStillWinsOnTheSameRow() throws {
        var session = try permissionSession()
        session.apply("PermissionRequest", ["tool_name": "Read", "tool_input": ["file_path": "/project/Package.swift"]],
                      at: now)
        #expect(session.attentionFrom == nil)
        #expect(!RowText.isPendingWorkerReview(session, localWaiting: []))
        #expect(RowText.headerRight([session], localWaiting: [], now: now)?.text == "1 needs you")
        #expect(RowText.activity(session).text == "Allow Read?")
    }

    @Test func anotherWorkerPromptTakesPriorityEvenWhenThePermissionIsNewer() throws {
        var session = try permissionSession()
        let worker = try #require(session.subagents.first)
        let permission = try #require(session.attention)
        let latest = CodexSubagents.Request(id: worker.id, time: now, attention: permission, briefIdentity: UUID())
        let other = Subagent(id: "check", type: "Check")
        for kind: AttentionKind in [.question, .plan, .input] {
            let prompt = CodexSubagents.Request(id: other.id, time: now.addingTimeInterval(-1),
                                                attention: .init(kind: kind, title: "Review changes"),
                                                briefIdentity: UUID())
            session.replaceCodexSubagents([worker, other], requests: [latest, prompt], questions: [],
                                          possiblyStaleWorkerIDs: [], at: now)
            #expect(session.attentionFrom == worker.id)
            #expect(session.attention?.kind == .permission)
            #expect(!RowText.isPendingWorkerReview(session, localWaiting: []))
            #expect(RowText.headerRight([session], localWaiting: [], now: now)?.text == "1 needs you")
            let peek = try #require(DecisionPeekContent(session, localWaiting: []))
            let heading = switch kind {
            case .question: "Question"
            case .plan: "Plan review"
            case .input: "Needs you"
            case .permission: "Permission"
            }
            #expect(peek.kind == heading && peek.request == "Review changes")
            #expect(peek.asker == "Check · \(session.harnessLabel)" && peek.target == .jump(session.id))
            let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
            guard case .request(let request) = readout.state else {
                Issue.record("The earlier request must appear in the row")
                continue
            }
            #expect(request.kind == kind)
            #expect(RowText.sessionActivity(session, readout: readout, detail: .brief)?.text == "Check asks: Review changes")
        }
    }

    @Test func leadingWorkerQuestionDetailsAlsoShowTheSeparatePermission() throws {
        var session = try permissionSession()
        let worker = try #require(session.subagents.first)
        let permission = try #require(session.attention)
        let latest = CodexSubagents.Request(id: worker.id, time: now, attention: permission, briefIdentity: UUID())
        let other = Subagent(id: "check", type: "Check")
        let questionTime = now.addingTimeInterval(-1)
        let text = "Which fixture should the tests use?"
        let wording = try #require(QuestionIndex.Wording(text))
        let prompt = CodexSubagents.Request(id: other.id, time: questionTime,
                                           attention: .init(kind: .question, title: text, options: ["Quick", "Full"]),
                                           briefIdentity: UUID())
        let question = QuestionIndex.Request(id: prompt.briefIdentity, workerID: other.id, at: questionTime,
                                             wording: [wording], count: 1)
        session.replaceCodexSubagents([worker, other], requests: [latest, prompt], questions: [question],
                                      possiblyStaleWorkerIDs: [], at: now)

        let leading = try #require(Metrics.leadingQuestion([session]))
        #expect(leading.text == text)
        let lines = SessionReadout.detailLines(for: session, leadingQuestion: leading)
        #expect(lines.contains(.init(label: "Choices", text: "Quick · Full")))
        #expect(lines.contains(.init(label: "Separate permission", text: "git log -1 --oneline origin/main",
                                     isCommand: true)))
        #expect(DecisionPeekContent(session, localWaiting: [])?.kind == "Question")
    }

    @Test func aWorkerPlanRemainsTheDisplayedPromptWhenTheSameWorkerRequestsPermissionLater() throws {
        var session = try permissionSession()
        let worker = try #require(session.subagents.first)
        var children = CodexSubagents()
        let earlier = now.addingTimeInterval(-1)
        let plan: [String: Any] = ["tool_name": "ExitPlanMode", "tool_use_id": "plan", "turn_id": "turn",
                                   "tool_input": ["plan": "Update the fixture"]]
        let permission: [String: Any] = ["tool_name": "Bash", "tool_use_id": "shell", "turn_id": "turn",
                                         "tool_input": ["command": "git status"]]
        _ = children.record("PermissionRequest", id: worker.id, sessionID: session.id, event: plan,
                            meta: nil, at: earlier, snapshot: nil, after: .distantPast)
        _ = children.record("PermissionRequest", id: worker.id, sessionID: session.id, event: permission,
                            meta: nil, at: now, snapshot: nil, after: .distantPast)
        let requests = children.requests(for: [worker], since: .distantPast, after: .distantPast, asOf: now)
        session.replaceCodexSubagents([worker], requests: requests, questions: [], possiblyStaleWorkerIDs: [], at: now)
        #expect(session.attention?.kind == .permission)
        let peek = try #require(DecisionPeekContent(session, localWaiting: []))
        #expect(peek.kind == "Plan review" && peek.request == "Update the fixture")
        #expect(peek.target == .jump(session.id))
        #expect(SessionReadout.detailLines(for: session).contains(.init(label: "Request", text: "Update the fixture")))

        let local = try #require(DecisionPeekContent(session, localWaiting: [session.id]))
        #expect(local.kind == "Permission" && local.request == "Allow Bash?")
        #expect(local.target == .reviewPeek(session.id))
    }

    @Test func aRootErrorIsShownOverAnAmbiguousPermission() throws {
        var session = try permissionSession()
        session.lastMessage = "Connection failed"
        session.setPhase(.error, at: now)
        #expect(session.phase == .attention && session.attention?.kind == .permission)
        #expect(DecisionPeekContent(session, localWaiting: []) == nil)
        #expect(RowText.peekBand(session, count: 1) == .init(text: "Failed", phase: .error))
        #expect(RowText.activity(session).text == "Connection failed")
        #expect(RowText.headerRight([session], localWaiting: []) == .init(text: "1 needs you", phase: .error))
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
        #expect(readout.state == .failed)
        #expect(SessionReadout.detailLines(for: session).contains(.init(label: "Result", text: "Connection failed")))
        let summary = IslandBellSummary([session], localWaiting: [], now: now)
        #expect(summary.status == .failed && summary.waitingCount == 0)
        #expect(StatusItemContent.make([session], now: now).dots == [.error])
        #expect(PeekPriority.of(session: session, localWaiting: []) == .sessionError)
        #expect(PeekPriority.of(session: session, localWaiting: [session.id]) == .sessionAttention)
        #expect(DecisionPeekContent(session, localWaiting: [session.id])?.target == .reviewPeek(session.id))
    }

    @Test func staleWorkerPermissionKeepsTheStaleStatus() throws {
        var session = try permissionSession()
        let worker = try #require(session.subagents.first)
        let permission = try #require(session.attention)
        let request = CodexSubagents.Request(id: worker.id, time: now, attention: permission, briefIdentity: UUID(),
                                             possiblyStale: true)
        session.replaceCodexSubagents([worker], requests: [request], questions: [],
                                      possiblyStaleWorkerIDs: [worker.id], at: now)
        #expect(!RowText.isPendingWorkerReview(session, localWaiting: []))
        #expect(RowText.headerRight([session], localWaiting: [], now: now) == nil)
        let group = try #require(Metrics.groups([session]).first)
        #expect(RowText.sectionCounts(group) == [.init(title: "Stale", count: 1)])
        #expect(RowText.sectionCounts(group, localWaiting: [session.id]) == [.init(title: "Needs you", count: 1)])
        #expect(SessionRowLayout(session, detail: .standard).caption == "Possibly stale")
        #expect(AgentTreeLayout(session: session, disclosure: .init()).summaryText == "1 agent waiting (1 possibly stale)")
        #expect(IslandBellSummary([session], localWaiting: [], now: now).status == .stale)
        let localSummary = IslandBellSummary([session], localWaiting: [session.id], now: now)
        #expect(localSummary.status == nil && localSummary.waitingCount == 1)
        let menu = StatusItemContent.make([session], now: now)
        #expect(menu.dots == [.idle] && menu.count == nil && !menu.isIdle)
        #expect(menu.tooltip == "Bellhop")

        let local = StatusItemContent.make([session], now: now, localWaiting: [session.id])
        #expect(local.dots == [.attention] && local.count == .init(count: 1, phase: .attention, pulses: true))
        #expect(local.tooltip == "Bellhop: 1 needs you")

        var direct = AgentSession(id: "terminal", at: now)
        direct.apply("PermissionRequest", ["tool_name": "Read", "tool_input": ["file_path": "/project/Package.swift"]],
                     at: now)
        let mixed = StatusItemContent.make([session, direct], now: now)
        #expect(mixed.dots == [.attention, .idle] && mixed.count == .init(count: 1, phase: .attention, pulses: true))
        #expect(mixed.tooltip == "Bellhop: 1 needs you")

        session.setPhase(.error, at: now)
        let failed = try #require(Metrics.groups([session]).first)
        #expect(RowText.sectionCounts(failed) == [.init(title: "Needs you", count: 1)])
    }

    @Test func staleWorkerPermissionPeeksNeutrallyAndDefersToAnError() throws {
        var session = try permissionSession()
        session.tty = "ttys007"
        let worker = try #require(session.subagents.first)
        let permission = try #require(session.attention)
        let request = CodexSubagents.Request(id: worker.id, time: now, attention: permission, briefIdentity: UUID(),
                                             possiblyStale: true)
        session.replaceCodexSubagents([worker], requests: [request], questions: [],
                                      possiblyStaleWorkerIDs: [worker.id], at: now)

        let peek = try #require(DecisionPeekContent(session, localWaiting: []))
        #expect(peek.kind == "Pending review" && peek.phase == .idle)
        #expect(peek.request == "Bash request in Codex")
        #expect(peek.destination == "Open terminal" && peek.target == .jump(session.id))
        #expect(peek.spokenValue == "Pending review, Bash request in Codex, Possibly stale")
        #expect(PeekPolicy.trailing(for: session, waiting: false, count: 1) == .possiblyStale)
        session.originator = "codex_vscode"
        #expect(DecisionPeekContent(session, localWaiting: [])?.destination == "Open VS Code")

        let waiting: Set<String> = [session.id]
        let local = try #require(DecisionPeekContent(session, localWaiting: waiting))
        #expect(local.kind == "Permission" && local.phase == .attention && local.request == "Allow Bash?")
        #expect(local.destination == "Review in Bellhop" && local.target == .reviewPeek(session.id))
        #expect(local.spokenValue == "Allow Bash?, Click to answer")

        var failed = AgentSession(id: "failed", at: now)
        failed.setPhase(.error, at: now)
        #expect(PeekPriority.of(session: session, localWaiting: []) == .sessionPendingReview)
        #expect(PeekPolicy.selectSubject(sessions: [session, failed], externalNotices: [], approvalBlocking: false)
                == .session(failed.id))
        #expect(PeekPolicy.selectSubject(sessions: [session, failed], externalNotices: [], approvalBlocking: false,
                                         localWaiting: waiting) == .session(session.id))
    }

    @Test func staleWorkerPermissionOnlyEscalatesForANewHumanAlert() throws {
        var stale = try permissionSession()
        let worker = try #require(stale.subagents.first)
        let permission = try #require(stale.attention)
        let request = CodexSubagents.Request(id: worker.id, time: now, attention: permission,
                                             briefIdentity: UUID(), possiblyStale: true)
        stale.replaceCodexSubagents([worker], requests: [request], questions: [],
                                    possiblyStaleWorkerIDs: [worker.id], at: now)
        try #require(stale.hasOnlyCodexWorkerPermissions && stale.possiblyStaleApproval)
        let later = now.addingTimeInterval(10)

        var fresh = stale
        var refreshedRequest = request
        refreshedRequest.possiblyStale = false
        fresh.replaceCodexSubagents([worker], requests: [refreshedRequest], questions: [],
                                    possiblyStaleWorkerIDs: [], at: later)
        #expect(RowText.isPendingWorkerReview(fresh, localWaiting: []))
        let refreshed = fresh.noteWorkerReviewEscalation(from: stale, at: later)
        #expect(!refreshed)
        #expect(fresh.peekAlertSince == stale.phaseSince)

        var direct = stale
        direct.apply("PermissionRequest", ["tool_name": "Read", "tool_input": ["file_path": "/project/Package.swift"]],
                     at: later)
        let directEscalated = direct.noteWorkerReviewEscalation(from: stale, at: later)
        #expect(directEscalated)
        #expect(direct.phase == stale.phase && direct.phaseSince == stale.phaseSince)
        #expect(direct.peekAlertSince == later)
        #expect(DecisionPeekContent(direct, localWaiting: [])?.request == "Allow Read?")
        let confirmed = direct
        let repeated = direct.noteWorkerReviewEscalation(from: confirmed, at: later.addingTimeInterval(1))
        #expect(!repeated)
        #expect(direct.peekAlertSince == later)

        var failed = stale
        failed.setPhase(.error, at: later)
        let failureEscalated = failed.noteWorkerReviewEscalation(from: stale, at: later)
        #expect(failureEscalated)
        #expect(failed.phase == .attention && failed.phaseForDisplay == .error && failed.peekAlertSince == later)
    }

    @Test func aPendingReviewPeeksWithNeutralCopyAndStillJumpsToCodex() throws {
        var session = try permissionSession()
        session.tty = "ttys007"
        #expect(PeekPolicy.selectSubject(sessions: [session], externalNotices: [], approvalBlocking: false)
                == .session(session.id))
        #expect(PeekPolicy.selectSubject(sessions: [session], externalNotices: [], approvalBlocking: true) == nil)
        let peek = try #require(DecisionPeekContent(session, localWaiting: []))
        #expect(peek.kind == "Pending review" && peek.phase == .idle)
        #expect(peek.asker == "review-release-branch · \(session.harnessLabel)")
        #expect(peek.request == "Bash request in Codex")
        #expect(peek.spokenValue == "Pending review, Bash request in Codex")
        #expect(peek.destination == "Open terminal" && peek.target == .jump(session.id))

        session.originator = "codex_vscode"
        #expect(DecisionPeekContent(session, localWaiting: [])?.destination == "Open VS Code")
        #expect(DecisionPeekContent(session, localWaiting: [])?.target == .jump(session.id))

        let local = try #require(DecisionPeekContent(session, localWaiting: [session.id]))
        #expect(local.kind == "Permission" && local.phase == .attention)
        #expect(local.destination == "Review in Bellhop" && local.target == .reviewPeek(session.id))
        #expect(local.spokenValue.contains("Click to answer"))
    }

    @Test func aPeekCountsFreshHumanDecisionsEvenWhenWorkerReviewIsInTheSeries() throws {
        let pending = try permissionSession()
        var direct = AgentSession(id: "terminal", at: now)
        direct.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "git status"]], at: now)
        let earlier = pending.phaseSince.addingTimeInterval(-1)
        var older = AgentSession(id: "already-announced", at: earlier)
        older.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "git status"]], at: earlier)
        let sessions = [pending, direct, older]
        #expect(PeekPolicy.selectSubject(sessions: sessions, externalNotices: [], approvalBlocking: false)
                == .session(direct.id))
        #expect(PeekPolicy.replacement(for: pending, sessions: sessions).id == direct.id)
        #expect(PeekPolicy.replacement(for: pending, sessions: [pending, older]).id == pending.id)
        #expect(PeekPolicy.replacement(for: direct, sessions: sessions, since: pending.phaseSince).id == direct.id)
        #expect(PeekPolicy.replaces(current: PeekPriority.of(session: pending, localWaiting: []),
                                    incoming: PeekPriority.of(session: direct, localWaiting: []), coalescing: true))
        #expect(PeekPolicy.peekDecisionIDs(shown: pending, since: nil, in: sessions, localWaiting: []) == [direct.id])
        #expect(PeekPolicy.peekDecisionIDs(shown: direct, since: pending.phaseSince, in: sessions, localWaiting: []) == [direct.id])
        #expect(PeekPolicy.peekDecisionIDs(shown: pending, since: nil, in: sessions, localWaiting: [pending.id])
                == [pending.id, direct.id])
        #expect(DecisionPeekContent(direct, localWaiting: [])?.kind == "Permission")
    }

    @Test func collapsedAndMenuBarKeepPendingReviewsVisibleWithoutAWaitingCount() throws {
        let pending = try permissionSession()
        let summary = IslandBellSummary([pending], localWaiting: [], now: now)
        #expect(summary.sessionCount == 1 && summary.waitingCount == 0)
        #expect(summary.status == .pendingReview)
        let menu = StatusItemContent.make([pending], now: now, signalCount: 2)
        #expect(menu.dots == [.idle] && menu.count == nil && !menu.isIdle)
        #expect(menu.tooltip == "Bellhop: 1 pending · 2 signals" && menu.signalCount == 2)

        let privateSummary = IslandPrivacySummary([pending], localWaiting: [])
        let privateMenu = StatusItemContent.countsOnly(privateSummary)
        #expect(privateMenu.tooltip == "Bellhop, 1 pending session" && privateMenu.dots.isEmpty)
        #expect(privateMenu.count == nil && privateMenu.privatePendingCount == 1)

        let local = IslandBellSummary([pending], localWaiting: [pending.id], now: now)
        #expect(local.waitingCount == 1 && local.status == nil)
        let localMenu = StatusItemContent.make([pending], now: now, localWaiting: [pending.id])
        #expect(localMenu.dots == [.attention] && localMenu.count?.count == 1)
        #expect(localMenu.tooltip == "Bellhop: 1 needs you")
    }

    @Test func collapsedAndMenuBarCountAHumanPromptBesideAPendingReview() throws {
        let pending = try permissionSession()
        var direct = AgentSession(id: "terminal", at: now)
        direct.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "git status"]], at: now)
        let sessions = [pending, direct]
        let summary = IslandBellSummary(sessions, localWaiting: [], now: now)
        #expect(summary.sessionCount == 2 && summary.waitingCount == 1 && summary.status == nil)
        let menu = StatusItemContent.make(sessions, now: now)
        #expect(menu.dots == [.attention, .idle])
        #expect(menu.count == .init(count: 1, phase: .attention, pulses: true))
        #expect(menu.tooltip == "Bellhop: 1 needs you")
    }

    private func permissionSession() throws -> AgentSession {
        let shot = try Snapshot.workerPermissionReviewShot(now: now)
        return try #require(shot.store.ordered.first)
    }
}
