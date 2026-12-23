import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing
@testable import Bellhop

@MainActor
@Suite struct QuestionFocusTests {
    @Test func twoNewQuestionsAreOrderedBeforeAnOlderWorkerQuestion() throws {
        let controller = makeController()
        let store = controller.store
        let worker = ask("worker", ["Which release note?"])
            .merging(["agent_id": "reviewer"]) { existing, _ in existing }
        store.ingest(agentEnvelope("PreToolUse", session: "release", ts: 1, extra: worker))
        store.clock = { Date(timeIntervalSince1970: 5) }
        controller.ui.returnBrief.willSleep(store: store, external: controller.externalStore)
        let batch = ask("root", ["Play a sound?", "Use quiet hours?"])
        store.ingest(agentEnvelope("PreToolUse", session: "sounds", ts: 8, extra: batch))
        store.clock = { Date(timeIntervalSince1970: 10) }
        controller.ui.returnBrief.sample(isAway: false, store: store, external: controller.externalStore)
        let index = store.questionIndex
        let newIDs = controller.ui.returnBrief.newQuestionIDs(in: index)
        let queue = QuestionFocusQueue(index: index, newIDs: newIDs)

        #expect(queue.count == 3)
        #expect(queue.entries.map(\.text) == ["Play a sound?", "Use quiet hours?", "Which release note?"])
        #expect(queue.entries.map(\.workerID) == [nil, nil, "reviewer"])
        #expect(newIDs == Set(queue.ids.prefix(2)))
        #expect(SessionMatch.find("is:question", live: store.ordered, history: []).count == 2)

        controller.perform(.findQuestions)
        #expect(controller.ui.questionSelection.selected == queue.ids.first)
        controller.handle(.right)
        #expect(controller.ui.questionSelection.selected == queue.ids[1])
        controller.handle(.left)
        #expect(controller.ui.questionSelection.selected == queue.ids[0])

        store.ingest(agentEnvelope("PostToolUse", session: "sounds", ts: 11, extra: batch))
        #expect(controller.ui.questionSelection.selected == queue.ids[0])
        #expect(controller.keyRows() == [.question(.showIndex), .question(.select(queue.ids[2]))])
        controller.handle(.right)
        #expect(controller.ui.hovered == .question(.select(queue.ids[2])))
        #expect(controller.ui.keyHighlighted)
        #expect(controller.ui.questionSelection.selected == queue.ids[0])
        store.ingest(agentEnvelope("SubagentStop", session: "release", ts: 12, extra: ["agent_id": "reviewer"]))
        #expect(controller.keyRows() == [.question(.showIndex)])
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.navigationFocus?.focus == .heading)
    }

    @Test func aNewQuestionMovesAheadWithoutChangingTheReaderSelection() async throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "first", ts: 1, extra: ask("first", ["Keep the local profile?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        let firstQueue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        #expect(firstQueue.position(of: selected) == "1 of 1")

        store.clock = { at(2) }
        controller.ui.returnBrief.willSleep(store: store, external: controller.externalStore)
        store.ingest(agentEnvelope("PreToolUse", session: "second", ts: 3, extra: ask("second", ["Keep the shared profile?"])))
        store.clock = { at(4) }
        controller.ui.returnBrief.sample(isAway: false, store: store, external: controller.externalStore)
        let index = store.questionIndex
        let queue = QuestionFocusQueue(index: index, newIDs: controller.ui.returnBrief.newQuestionIDs(in: index))
        let appeared = try #require(queue.entries.first?.id)
        #expect(queue.position(of: selected) == "2 of 2")
        #expect(controller.ui.questionSelection.selected == selected)
        #expect(controller.keyRows().contains(.question(.open(selected))))
        #expect(!controller.keyRows().contains(.question(.open(appeared))))
        let view = QuestionFocusView(ui: controller.ui, queue: queue, store: store, now: at(4))
            .environment(\.bellhopSnapshot, true)
        let labels = try await spokenLabels(in: view, width: Metrics.expandedWidth, afterMounting: "Original question")
        #expect(labels.contains { $0.contains("Original question") && $0.contains("Keep the local profile?") })
    }

    @Test func anEndedReaderRequestsFocusAndArrowsReachTheIndex() async throws {
        let controller = makeController()
        let store = controller.store
        let question = ask("first", ["Approach one?"])
        store.ingest(agentEnvelope("PreToolUse", session: "first", ts: 1, extra: question))
        store.ingest(agentEnvelope("PreToolUse", session: "second", ts: 2, extra: ask("second", ["Approach two?", "Approach three?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        let view = LiveQuestionReader(ui: controller.ui, store: store)
        let host = NSHostingView(rootView: view.frame(width: Metrics.expandedWidth).coordinateSpace(name: IslandSpace.name))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await layout(host)
        try #require(accessibilityLabels(in: host).contains("Open Session"))
        store.ingest(agentEnvelope("PostToolUse", session: "first", ts: 3, extra: question))
        await layout(host)
        #expect(controller.ui.navigationFocus?.focus == .questionEnded(selected))
        #expect(accessibilityLabels(in: host).contains("This request ended."))

        let entries = store.questionIndex.entries
        controller.handle(.move(1))
        #expect(controller.ui.hovered == entries.first.map { .question(.select($0.id)) })
        controller.handle(.right)
        #expect(controller.ui.hovered == entries.last.map { .question(.select($0.id)) })
        #expect(controller.ui.questionSelection.selected == selected)
        #expect(!controller.keyRows().contains { if case .question(.open) = $0 { true } else { false } })
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.selected == entries.last?.id)
    }

    @Test func anEndedReaderRequestsFocusWhenReopened() throws {
        let controller = makeController()
        let store = controller.store
        let question = ask("first", ["Proceed?"])
        store.ingest(agentEnvelope("PreToolUse", session: "first", ts: 1, extra: question))
        store.ingest(agentEnvelope("PreToolUse", session: "second", ts: 2, extra: ask("second", ["Continue?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        controller.runExternalStrictJump = { _, _, _, complete in complete(.activated) }
        controller.perform(.question(.open(selected)))
        try #require(controller.ui.mode == .collapsed)
        store.ingest(agentEnvelope("PostToolUse", session: "first", ts: 3, extra: question))

        controller.set(.expanded, opener: .hotKey)
        #expect(controller.ui.destination == .questions)
        #expect(controller.ui.questionSelection.selected == selected)
        #expect(controller.ui.navigationFocus?.focus == .questionEnded(selected))
    }

    @Test(arguments: [false, true])
    func reopeningAfterAWaitingJumpRestoresTheIndex(selectedEnded: Bool) async throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("SessionStart", session: "waiting", ts: 0))
        store.ingest(agentEnvelope("PermissionRequest", session: "waiting", ts: 1, extra: ["tool_name": "Bash"]))
        let first = ask("first", ["Keep the local profile?"])
        store.ingest(agentEnvelope("PreToolUse", session: "first", ts: 2, extra: first))
        store.ingest(agentEnvelope("PreToolUse", session: "second", ts: 3,
                                   extra: ask("second", ["Keep the shared profile?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        controller.perform(.question(.showIndex))
        var jumped: [String] = []
        controller.runJump = { session, done in jumped.append(session.id); done(.tabUnavailable) }
        controller.jumpToNextWaitingSession()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(jumped == ["waiting"])
        try #require(controller.ui.destination == .glance)
        controller.set(.collapsed)
        if selectedEnded { store.ingest(agentEnvelope("PostToolUse", session: selected.sessionID, ts: 4, extra: first)) }
        controller.set(.expanded, opener: .hotKey)

        #expect(controller.ui.destination == .questions)
        #expect(controller.ui.questionSelection.showingIndex)
        #expect(controller.ui.questionSelection.selected == selected)
        #expect(controller.ui.navigationFocus?.focus == (selectedEnded ? .heading : .questionIndexRow(selected)))
        #expect(controller.ui.scrollRequest?.target == (selectedEnded ? nil : .question(.select(selected))))
        #expect(!controller.keyRows().contains(.question(.open(selected))))
    }

    @Test func repeatedKeyboardStepsKeepTheSameDirectionUntilTheEnd() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1,
                                   extra: ask("source", ["First?", "Second?", "Third?"])))
        controller.runExternalStrictJump = { _, _, _, _ in Issue.record("Stepping opened the session") }
        let ids = store.questionIndex.entries.map(\.id)
        try #require(ids.count == 3)
        controller.perform(.findQuestions)
        controller.handle(.tab(1))
        controller.handle(.tab(1))
        #expect(controller.ui.hovered == .question(.step(from: ids[0], to: ids[1])))
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.selected == ids[1])
        #expect(controller.ui.keyHighlighted)
        #expect(controller.ui.hovered == .question(.step(from: ids[1], to: ids[2])))
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.selected == ids[2])
        #expect(!controller.ui.keyHighlighted)
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.selected == ids[2])
        #expect(controller.ui.questionJumpInProgress == nil)
    }

    @Test func questionsThatArriveAfterReturnAreNewWithoutExtendingTheBriefing() {
        let controller = makeController()
        let store = controller.store
        let brief = controller.ui.returnBrief
        let external = controller.externalStore
        store.ingest(agentEnvelope("PreToolUse", session: "older", ts: 1, extra: ask("older", ["Before sleep?"])))
        let initialIndex = store.questionIndex
        let initial = QuestionFocusQueue(index: initialIndex, newIDs: brief.newQuestionIDs(in: initialIndex))
        #expect(initial.entries.map { initial.label(for: $0) } == ["Waiting"])

        store.clock = { at(5) }
        brief.willSleep(store: store, external: external)
        store.ingest(agentEnvelope("PreToolUse", session: "away", ts: 6, extra: ask("away", ["While away?"])))
        store.clock = { at(7) }
        brief.sample(isAway: false, store: store, external: external)
        store.clock = { at(8) }
        store.ingest(agentEnvelope("PreToolUse", session: "present", ts: 8, extra: ask("present", ["After return?"])))
        store.ingest(agentEnvelope("PreToolUse", session: "late", ts: 3, extra: ask("late", ["Delayed delivery?"])))

        let index = store.questionIndex
        let queue = QuestionFocusQueue(index: index, newIDs: brief.newQuestionIDs(in: index))
        #expect(queue.entries.map(\.text) == ["While away?", "After return?", "Before sleep?", "Delayed delivery?"])
        #expect(queue.entries.map { queue.label(for: $0) } == ["New", "New", "Waiting", "Waiting"])
        brief.presentOnOpen()
        let projection = ReturnBriefPresentation.make(controller.ui, store: store, snapshot: nil)
        #expect(projection.question?.entry.sessionID == "away")
        #expect(projection.question?.newCount == 1)
    }

    @Test func exactJumpByKeyboardRetainsSelectionOnTheNextIntentionalOpen() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 3, extra: ask("source", ["First?", "Second?"])))
        controller.perform(.findQuestions)
        let second = try #require(store.questionIndex.entries.last?.id)
        controller.handle(.move(1))
        #expect(controller.ui.questionSelection.selected == second)
        store.ingest(agentEnvelope("PreToolUse", session: "later", ts: 4, extra: ask("new", ["More work?"])))

        var jumped: [String] = []
        controller.runExternalStrictJump = { session, valid, _, done in
            #expect(valid())
            jumped.append(session.id)
            done(.activated)
        }
        controller.runJump = { _, _ in Issue.record("Reader used the ordinary jump") }
        controller.handle(.jumpIndex(0))
        controller.handle(.activate)
        #expect(jumped.isEmpty)
        let openTarget = IslandTarget.question(.open(second))
        let rows = controller.keyRows()
        let openIndex = try #require(rows.firstIndex(of: openTarget))
        controller.handle(.tab(1))
        controller.handle(.tab(openIndex))
        #expect(controller.ui.hovered == openTarget)
        controller.handle(.activate)

        #expect(jumped == ["source"])
        #expect(controller.ui.mode == .collapsed)
        #expect(store.questionIndex.count == 3)
        controller.set(.expanded, opener: .hover)
        #expect(controller.ui.destination == .glance)
        controller.set(.collapsed)
        controller.set(.expanded, opener: .hotKey)
        #expect(controller.ui.destination == .questions)
        #expect(controller.ui.questionSelection.selected == second)
    }

    @Test(arguments: [true, false])
    func anAbsenceAfterAReaderJumpReturnsToGlance(withActivity: Bool) throws {
        let controller = makeController()
        let store = controller.store
        let brief = controller.ui.returnBrief
        let external = controller.externalStore
        let request = ask("source", ["Proceed?"])
        store.clock = { at(1) }
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: request))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        controller.runExternalStrictJump = { _, _, _, done in done(.activated) }
        controller.perform(.question(.open(selected)))
        try #require(controller.ui.mode == .collapsed)
        store.ingest(agentEnvelope("PostToolUse", session: "source", ts: 2, extra: request))

        store.clock = { at(5) }
        brief.willSleep(store: store, external: external)
        if withActivity {
            store.ingest(agentEnvelope("StopFailure", session: "failed", ts: 10))
            store.ingest(agentEnvelope("Stop", session: "finished", ts: 11))
        }
        store.clock = { at(5 + 47 * 60) }
        brief.sample(isAway: false, store: store, external: external)

        controller.set(.expanded, opener: .click)
        #expect(controller.ui.destination == .glance)
        let projection = ReturnBriefPresentation.make(controller.ui, store: store, snapshot: nil)
        #expect(projection.rows.map(\.kind) == (withActivity ? [.failed, .completed] : []))
        controller.set(.collapsed)
        controller.set(.expanded, opener: .hotKey)
        #expect(controller.ui.destination == .glance)
    }

    @Test func aFailedJumpKeepsTheQueueAndOffersAnIdentityBoundRetry() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 3, extra: ask("source", ["First?", "Second?"])))
        let first = try #require(store.questionIndex.entries.first?.id)
        let second = try #require(store.questionIndex.entries.last?.id)
        controller.perform(.findQuestions)
        var attempts = 0
        var settingsOpened = 0
        controller.runExternalStrictJump = { _, _, _, done in
            attempts += 1
            done(.unavailable(.automationDenied))
        }
        controller.openAutomationSettings = { _ in settingsOpened += 1; return true }
        controller.perform(.question(.open(first)))
        #expect(controller.ui.questionRecovery?.id == first)
        #expect(controller.keyRows().contains(.question(.automationSettings(first))))
        controller.perform(.question(.automationSettings(first)))
        controller.perform(.question(.open(first)))
        #expect(attempts == 2 && settingsOpened == 1)
        controller.perform(.question(.select(second)))
        controller.perform(.question(.open(first)))
        controller.perform(.question(.automationSettings(first)))
        #expect(attempts == 2 && settingsOpened == 1)
        #expect(controller.ui.questionRecovery == nil)
        #expect(store.questionIndex.count == 2)
    }

    @Test func aReusedSessionIDNeverInheritsAnInFlightOrOldTarget() throws {
        let controller = makeController()
        let store = controller.store
        let question = ask("request", ["Use the same test fixture?"])
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: question))
        controller.perform(.findQuestions)
        let original = try #require(store.questionIndex.entries.first?.id)
        var validate: (() -> Bool)?
        var finish: ((StrictJumpResult) -> Void)?
        var attempts = 0
        controller.runExternalStrictJump = { _, valid, _, done in
            attempts += 1
            validate = valid
            finish = done
        }
        controller.perform(.question(.open(original)))
        #expect(validate?() == true)
        store.ingest(agentEnvelope("SessionEnd", session: "source", ts: 2))
        store.ingest(agentEnvelope("SessionStart", session: "source", ts: 3, extra: ["source": "resume"]))
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 4, extra: question))
        let replacement = try #require(store.questionIndex.entries.first?.id)
        #expect(original.context != replacement.context)
        #expect(validate?() == false)
        finish?(.activated)
        controller.perform(.question(.open(original)))
        controller.perform(.question(.select(original)))
        #expect(attempts == 1)
        #expect(controller.ui.destination == .questions)
        #expect(controller.ui.questionSelection.selected == original)
        #expect(controller.keyRows() == [.question(.showIndex), .question(.select(replacement))])

        controller.perform(.question(.open(replacement)))
        #expect(attempts == 1)
        controller.perform(.question(.select(replacement)))
        #expect(controller.keyRows().contains(.question(.open(replacement))))
        controller.perform(.question(.open(replacement)))
        #expect(attempts == 2)
    }

    @Test func backToIndexRestoresTheExactQuestionAndRequiresASelectionToReopenIt() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1,
                                   extra: ask("request", ["Keep the local profile?", "Keep the shared profile?"])))
        let ids = store.questionIndex.entries.map(\.id)
        try #require(ids.count == 2)
        let first = IslandTarget.question(.select(ids[0]))
        let second = IslandTarget.question(.select(ids[1]))
        controller.perform(.findQuestions)
        controller.handle(.right)
        #expect(controller.ui.questionSelection.selected == ids[1])
        #expect(controller.ui.navigationFocus?.focus == .questionWording(ids[1]))

        controller.handle(.tab(1))
        #expect(controller.ui.hovered == .question(.showIndex))
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.showingIndex)
        #expect(controller.ui.navigationFocus?.focus == .questionIndexRow(ids[1]))
        #expect(controller.ui.hovered == second)
        #expect(controller.keyRows() == [.navigationBack(.questions), first, second])

        controller.runExternalStrictJump = { _, _, _, _ in Issue.record("Index tried to open the session") }
        controller.perform(.question(.open(ids[1])))
        controller.handle(.move(-1))
        #expect(controller.ui.hovered == first)
        #expect(controller.ui.questionSelection.selected == ids[1])
        controller.handle(.activate)
        #expect(controller.ui.questionSelection.current(in: ids) == ids[0])
        #expect(controller.ui.navigationFocus?.focus == .questionWording(ids[0]))
        #expect(!controller.ui.keyHighlighted)
        controller.handle(.activate)
    }

    @Test func anApprovalInterruptsTheReaderAndCancelsTheStrictJump() throws {
        let controller = makeController()
        controller.store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: ask("request", ["Proceed?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.store.questionIndex.entries.first?.id)
        var requests: [LocalRequest] = []
        var decisions = 0
        var handbacks = 0
        controller.approvals = LocalApprovals(requests: { requests }, decide: { _, _ in decisions += 1; return true },
                                               handBack: { _ in handbacks += 1 })
        var validate: (() -> Bool)?
        var finish: ((StrictJumpResult) -> Void)?
        controller.runExternalStrictJump = { _, valid, _, done in
            validate = valid
            finish = done
        }
        controller.perform(.question(.open(selected)))
        controller.ui.targets = [TargetFrame(target: .approvalCard, rect: CGRect(x: 0, y: 35, width: 400, height: 150))]
        let input = ["command": "swift test"]
        requests = [LocalRequest(id: "permission", agent: "claude", sessionID: "source", agentID: nil, tool: "Bash",
                                  cwd: "/fixture", detail: ApprovalDetail.render(tool: "Bash", input: input, cwd: "/fixture", oversize: false),
                                  offeredAt: 1)]
        #expect(validate?() == false, "guard the route even before the rendered card updates")
        controller.approvalsChanged()
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.approval.open?.id == "permission")
        #expect(controller.ui.targets.isEmpty)
        #expect(!controller.ui.approval.armed)
        finish?(.activated)
        controller.perform(.question(.open(selected)))
        controller.perform(.findQuestions)
        controller.handle(.activate)
        controller.handle(.allow)
        controller.handle(.deny)
        #expect(controller.ui.mode == .expanded)
        #expect(controller.ui.destination == .glance)
        #expect(decisions == 0 && handbacks == 0)
        requests = []
        controller.approvalsChanged()
        controller.perform(.findQuestions)
        #expect(controller.ui.questionSelection.selected == selected)
    }

    @Test func returningFromAgentConnectionsShowsAnApprovalThatArrivedWhileEditing() throws {
        let controller = makeController()
        controller.store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: ask("request", ["Proceed?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        let connections = try #require(controller.makeMenu().item(withTitle: "\(SystemRows.agentConnectionsTitle)…"))
        let open = try #require(connections.action)
        _ = (connections.target as AnyObject).perform(open, with: connections)
        try #require(controller.ui.destination == .settings)

        let detail = ApprovalDetail.render(tool: "Bash", input: ["command": "swift test"], cwd: "/fixture", oversize: false)
        let request = LocalRequest(id: "permission", agent: "claude", sessionID: "source", agentID: nil,
                                   tool: "Bash", cwd: "/fixture", detail: detail, offeredAt: 1)
        controller.approvals = LocalApprovals(requests: { [request] }, decide: { _, _ in
            Issue.record("Returning from Settings must not produce a decision")
            return false
        }, handBack: { _ in Issue.record("Returning from Settings must not hand back an approval") })
        controller.approvalsChanged()
        #expect(controller.ui.destination == .settings)
        controller.handle(.close)
        if controller.ui.settingsOpen { controller.handle(.close) }
        #expect(controller.ui.destination == .glance)
        #expect(controller.keyRows().contains(.approvalCard))
        #expect(controller.ui.approval.open?.id == request.id && !controller.ui.approval.armed)
        #expect(controller.ui.questionSelection.selected == selected)
    }

    @Test func newTaskHereFromPeekReturnsToAnApprovalAfterAReaderJump() throws {
        let controller = makeController()
        let folder = soundTempDir("questions-new-task")
        controller.store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, cwd: folder.path,
                                              extra: ask("request", ["Proceed?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        controller.runExternalStrictJump = { _, _, _, complete in complete(.activated) }
        controller.perform(.question(.open(selected)))
        try #require(controller.ui.mode == .collapsed)

        controller.ui.newTaskModel = controller.newTaskModel
        controller.ui.taskUsage = controller.taskUsage
        controller.ui.peekID = "source"
        controller.set(.peek, opener: .peek)
        let newTask = try #require(controller.makeMenu(removing: "source").item(withTitle: "New Task Here…"))
        let action = try #require(newTask.action)
        _ = (newTask.target as AnyObject).perform(action, with: newTask)
        try #require(controller.ui.destination == .newTask)
        #expect(controller.newTaskModel.folder == folder.path)

        let detail = ApprovalDetail.render(tool: "Bash", input: ["command": "swift test"], cwd: folder.path, oversize: false)
        let request = LocalRequest(id: "permission", agent: "claude", sessionID: "source", agentID: nil,
                                   tool: "Bash", cwd: folder.path, detail: detail, offeredAt: 1)
        controller.approvals = LocalApprovals(requests: { [request] }, decide: { _, _ in
            Issue.record("Returning from New Task must not produce a decision")
            return false
        }, handBack: { _ in Issue.record("Returning from New Task must not hand back an approval") })
        controller.approvalsChanged()
        #expect(controller.ui.destination == .newTask)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.keyRows().contains(.approvalCard))
        #expect(controller.ui.approval.open?.id == request.id && !controller.ui.approval.armed)
        #expect(controller.ui.questionSelection.selected == selected)
    }

    @Test func theWaitingShortcutReplacesADelayedReaderJumpAndShowsItsOwnRecovery() async throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("SessionStart", session: "waiting", ts: 1))
        store.ingest(agentEnvelope("PermissionRequest", session: "waiting", ts: 2, extra: ["tool_name": "Bash"]))
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 3, extra: ask("request", ["Proceed?"])))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        var validate: (() -> Bool)?
        var complete: ((StrictJumpResult) -> Void)?
        controller.runExternalStrictJump = { _, valid, _, done in validate = valid; complete = done }
        var jumps: [String] = []
        controller.runJump = { session, done in jumps.append(session.id); done(.tabUnavailable) }
        controller.perform(.question(.open(selected)))
        #expect(controller.ui.questionJumpInProgress == selected)

        controller.jumpToNextWaitingSession()
        #expect(validate?() == false)
        #expect(controller.ui.questionJumpInProgress == nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(jumps.isEmpty, "Wait for the old jump to release the serialized slot")
        complete?(.activated)
        complete?(.unavailable(.appUnavailable))
        #expect(jumps == ["waiting"])
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.jumpRecovery?.sessionID == "waiting")
        #expect(controller.keyRows().contains(.retryJump))
        controller.set(.collapsed)
        controller.set(.expanded, opener: .click)
        #expect(controller.ui.destination == .questions)
        #expect(controller.ui.questionSelection.selected == selected)
        #expect(controller.keyRows().contains(.question(.open(selected))))
    }

    @Test func pageKeysScrollOnlyTheOpenReaderWithoutChangingSelection() throws {
        let controller = makeController()
        controller.store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: ask("request", ["Proceed?"])))
        controller.key(keyCode: Int(kVK_PageDown), characters: nil)
        #expect(controller.ui.questionPageScroll == nil)
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        controller.key(keyCode: Int(kVK_PageDown), characters: nil, modifiers: .command)
        #expect(controller.ui.questionPageScroll == nil)
        controller.key(keyCode: Int(kVK_PageDown), characters: nil)
        let down = try #require(controller.ui.questionPageScroll)
        #expect(down.direction == .down)
        controller.key(keyCode: Int(kVK_PageUp), characters: nil, isRepeat: true)
        let up = try #require(controller.ui.questionPageScroll)
        #expect(up.direction == .up && up.id != down.id)
        #expect(controller.ui.questionSelection.selected == selected)

        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 180, height: 100))
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 180, height: 600))
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: clip.isFlipped ? 0 : 600 - clip.bounds.height))
        let top = clip.bounds.minY
        down.scroll(in: scroll)
        #expect(abs(clip.bounds.minY - top) > 1)
        up.scroll(in: scroll)
        #expect(clip.bounds.minY == top)

        controller.handle(.close)
        #expect(controller.ui.questionPageScroll == nil)
    }

    @Test func showFollowUpsFromQuestionsOpensTheFilteredFinder() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: ask("request", ["Proceed?"])))
        let context = try #require(store.sessionContext(for: "source"))
        try #require(store.setFollowUp(true, for: "source", context: context))
        controller.perform(.findQuestions)
        let selected = try #require(controller.ui.questionSelection.selected)
        let followUps = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (1)"))
        #expect(followUps.isEnabled)
        let show = try #require(followUps.action)
        _ = (followUps.target as AnyObject).perform(show, with: followUps)
        #expect(controller.ui.destination == .finder)
        #expect(controller.ui.finderQuery == "is:follow-up ")
        #expect(controller.keyRows() == [.jump("source")])
        #expect(controller.ui.questionSelection.selected == selected)
    }

    @Test func boundedWordingAndAGroupedFallbackArePreservedForTheReader() throws {
        let controller = makeController()
        let long = String(repeating: "Keep the previous cache? ", count: 18)
        let grouped = ["tool_name": "AskUserQuestion", "tool_use_id": "group", "tool_input": ["questions": [[:], [:]]]] as [String: Any]
        controller.store.ingest(agentEnvelope("PreToolUse", session: "long", ts: 1, extra: ask("long", [long])))
        controller.store.ingest(agentEnvelope("PreToolUse", session: "group", ts: 2, extra: grouped))
        let queue = QuestionFocusQueue(index: controller.store.questionIndex, newIDs: [])
        let excerpt = try #require(queue.entries.first)
        let aggregate = try #require(queue.entries.last)
        #expect(excerpt.isClipped && excerpt.text?.count == 320)
        #expect(excerpt.originalDisplayText == excerpt.text.map { $0 + "…" })
        #expect(aggregate.count == 2 && aggregate.originalDisplayText == nil)
        #expect(queue.count == 3)
        #expect(queue.position(of: excerpt.id) == "1 of 3")
        #expect(queue.position(of: aggregate.id) == "2–3 of 3")

        controller.ui.availableQuestionWidth = 405
        controller.ui.availableSettingsHeight = 270
        controller.perform(.findQuestions)
        let size = Metrics.bodySize(.expanded, controller.ui, controller.store.ordered, [])
        #expect(size.width == 405)
        #expect(size.height == controller.ui.notch.height + 270)
    }

    @Test func theWideSnapshotDrawsQuestionWordingBetweenTheTitleAndActions() throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.store(now: now)
        let ui = IslandUI()
        QuestionFocusSnapshot.standard.prepare(ui, store: store, now: now)
        let index = store.questionIndex
        let queue = QuestionFocusQueue(index: index, newIDs: ui.returnBrief.newQuestionIDs(in: index))
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .frame(width: Metrics.expandedWidth)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let pixels = NSBitmapImageRep(cgImage: image)
        try #require(pixels.pixelsWide >= 500 && pixels.pixelsHigh >= 240)
        // Sample the reading area beneath the owner.
        let wordingHasInk = stride(from: 28, to: 175, by: 2).contains { x in
            stride(from: 78, to: 140, by: 2).contains { y in
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent > 0.55
            }
        }
        #expect(wordingHasInk)
    }

    @Test(arguments: [410.0, 560.0], [270.0, 480.0])
    func theActionStaysAnchoredWhenTheWordingChanges(width: Double, availableHeight: Double) async throws {
        let controller = makeController()
        let store = controller.store
        let texts = ["Keep the local profile?", String(repeating: "Keep the shared profile? ", count: 18)]
        store.ingest(agentEnvelope("PreToolUse", session: "source", ts: 1, extra: ask("request", texts)))
        let ids = store.questionIndex.entries.map(\.id)
        try #require(ids.count == 2)
        controller.ui.availableQuestionWidth = width
        controller.ui.availableSettingsHeight = availableHeight
        controller.perform(.findQuestions)

        var frames: [TargetFrame] = []
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        let view = QuestionFocusView(ui: controller.ui, queue: queue, store: store, now: Date())
            .frame(width: width)
            .environment(\.bellhopSnapshot, true)
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(TargetFramesKey.self) { frames = $0 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await layout(host)
        let first = IslandTarget.question(.open(ids[0]))
        let second = IslandTarget.question(.open(ids[1]))
        let initial = try #require(frames.first { $0.target == first })
        let indexRow = try #require(frames.first { $0.target == .question(.select(ids[1])) })
        #expect(indexRow.rect.minY >= initial.rect.maxY)
        #expect(initial.scrollRegion == nil)

        controller.handle(.right)
        await layout(host)
        let current = try #require(frames.first { $0.target == second })
        #expect(abs(current.rect.minX - initial.rect.minX) < 0.5)
        #expect(abs(current.rect.minY - initial.rect.minY) < 0.5)
        #expect(abs(current.rect.width - initial.rect.width) < 0.5)
        #expect(abs(current.rect.height - initial.rect.height) < 0.5)
        #expect(!frames.contains { $0.target == first })
    }

    @Test(arguments: [true, false])
    func theEndedReaderClearsTheOldWordingAndOnlyShowsAnExactLiveOwner(sameContext: Bool) async throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.store(now: now)
        let ui = IslandUI()
        QuestionFocusSnapshot.ended.prepare(ui, store: store, now: now)
        if !sameContext {
            store.ingest(agentEnvelope("SessionEnd", session: "sounds", ts: now.timeIntervalSince1970 + 1))
            store.ingest(agentEnvelope("SessionStart", session: "sounds", ts: now.timeIntervalSince1970 + 2,
                                       extra: ["session_title": "Replacement title"]))
        }
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        #expect(ui.questionSelection.isReading)
        #expect(ui.questionSelection.current(in: queue.ids) == nil)
        #expect(queue.count == 1)
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .environment(\.bellhopSnapshot, true)
        let labels = try await spokenLabels(in: view, width: Metrics.expandedWidth, afterMounting: "This request ended.")
        #expect(labels.contains { $0.contains("Which release note") })
        #expect(labels.contains { $0.contains("Tune the notification sounds") } == sameContext)
        #expect(!labels.contains { $0.contains("Replacement title") })
        #expect(!labels.contains { $0.contains("Should quiet hours") || $0.contains("When a task finishes") })
    }

    @Test func theRecoveryReasonIsRenderedAboveRetryWithALongExcerpt() async throws {
        _ = TestEnv.support
        let now = at(1_800_000_000)
        let store = QuestionFocusSnapshot.store(now: now, long: true)
        let ui = IslandUI()
        QuestionFocusSnapshot.recovery.prepare(ui, store: store, now: now)
        let recovery = try #require(ui.questionRecovery)
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        let width = QuestionFocusLayout.width(ui)
        let native = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
        let labels = try await spokenLabels(in: native, width: width, afterMounting: recovery.message)
        #expect(labels.contains { $0.contains("Retry Opening Session") })
        #expect(labels.contains { $0.contains("Open the session to read the full question.") })

        let view = native.frame(width: width)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
        let failedImage = try #require(ImageRenderer(content: view).cgImage)
        ui.questionRecovery = nil
        let normalImage = try #require(ImageRenderer(content: view).cgImage)
        let failed = NSBitmapImageRep(cgImage: failedImage)
        let normal = NSBitmapImageRep(cgImage: normalImage)
        // The last line of wording, including the ellipsis, stays fully visible in recovery.
        let sameLastLine = (27..<88).allSatisfy { x in
            (217..<231).allSatisfy { y in
                guard let failure = failed.colorAt(x: x, y: y), let original = normal.colorAt(x: x, y: y) else { return false }
                return failure == original
            }
        }
        #expect(sameLastLine)
        // The notice next to the footer changes from the excerpt warning to the failure reason.
        let difference = (28..<240).contains { x in
            (263..<276).contains { y in
                guard let failure = failed.colorAt(x: x, y: y), let original = normal.colorAt(x: x, y: y) else { return false }
                return failure != original
            }
        }
        #expect(difference)

        ui.questionSelection.showIndex()
        let indexLabels = try await spokenLabels(in: native.environment(\.bellhopSnapshot, true),
                                                width: width, afterMounting: "Excerpt")
        #expect(indexLabels.contains { $0.contains("Excerpt") })
    }

    @Test func theNarrowSnapshotShowsTheEndOfTheExcerpt() throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.store(now: now, long: true)
        let ui = IslandUI()
        QuestionFocusSnapshot.excerpt.prepare(ui, store: store, now: now)
        let entry = try #require(store.questionIndex.entries.first { $0.id == ui.questionSelection.selected })
        #expect(QuestionFocusLayout.width(ui) < QuestionFocusLayout.narrowWidth)
        #expect(entry.isClipped)
        #expect(entry.text?.contains("The old profile still works") == true)
        #expect(entry.originalDisplayText?.hasSuffix("…") == true)
        let whole = try #require(store.questionIndex.entries.first { !$0.isClipped })
        #expect(whole.originalDisplayText == whole.text)
        #expect(whole.originalDisplayText?.hasSuffix("…") == false)

        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .frame(width: QuestionFocusLayout.width(ui))
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let pixels = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        // Check the last line of the excerpt above the warning.
        let lastLineHasInk = (27..<86).contains { x in
            (222..<228).contains { y in
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent > 0.55
            }
        }
        #expect(lastLineHasInk)
    }

    @Test func theWideReaderFitsTheFullExcerptWithRecoveryVisible() async throws {
        _ = TestEnv.support
        let now = at(1_800_000_000)
        let store = QuestionFocusSnapshot.store(now: now, long: true)
        let ui = IslandUI()
        QuestionFocusSnapshot.wideExcerpt.prepare(ui, store: store, now: now)
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        let entry = try #require(queue.entries.first { $0.id == ui.questionSelection.selected })
        #expect(entry.isClipped && entry.originalDisplayText?.hasSuffix("…") == true)
        ui.questionRecovery = QuestionFocusRecovery(id: entry.id, issue: .appUnavailable)
        let width = QuestionFocusLayout.width(ui)
        #expect(width == Metrics.expandedWidth)
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .frame(width: width)
            .coordinateSpace(name: IslandSpace.name)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await layout(host)

        var pending: [NSView] = [host]
        var scrollViews: [NSScrollView] = []
        while let view = pending.popLast() {
            if let scroll = view as? NSScrollView { scrollViews.append(scroll) }
            pending.append(contentsOf: view.subviews)
        }
        try #require(scrollViews.count == 2)
        let reader = try #require(scrollViews.max { $0.contentSize.height < $1.contentSize.height })
        let wording = try #require(reader.documentView)
        #expect(wording.frame.height > 100)
        #expect(wording.frame.height <= reader.contentSize.height + 0.5)
    }

    @Test(arguments: [410.0, 540.0])
    func theQuestionListAndReaderExposePossiblyStaleStatusAtBothWidths(width: Double) async throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.staleStore(now: now)
        let ui = IslandUI()
        ui.availableQuestionWidth = width
        QuestionFocusSnapshot.possiblyStale.prepare(ui, store: store, now: now)
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .environment(\.bellhopSnapshot, true)
        let labels = try await spokenLabels(in: view, width: width, afterMounting: "Open Session")
        #expect(labels.contains { $0.contains("Should the migration note") }, "\(labels)")
        #expect(labels.contains { $0.contains("Other Questions") }, "\(labels)")
        #expect(labels.contains { $0.hasPrefix("Possibly stale · 40m") && $0.contains("Codex · Subagent") }, "\(labels)")
        #expect(labels.contains { $0.contains("Which changes should lead") && $0.contains("Waiting") }, "\(labels)")
    }

    @Test(arguments: [QuestionFocusSnapshot.longTitle, "Release notes"])
    func aQuestionRowDrawsItsStaleStatusWholeAndSpeaksTheSameLine(title: String) async throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.staleStore(now: now, title: title)
        try #require(store.sessions["release"]?.displayTitle == title)
        let ui = IslandUI()
        QuestionFocusSnapshot.possiblyStaleIndex.prepare(ui, store: store, now: now)
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: [])
        try #require(queue.entries.contains { $0.possiblyStale })
        let view = QuestionFocusView(ui: ui, queue: queue, store: store, now: now)
            .environment(\.bellhopSnapshot, true)
        let image = try rendered(view.frame(width: Metrics.expandedWidth))

        if title == QuestionFocusSnapshot.longTitle {
            try #require(title.count == AgentSession.titleLimit)
            #expect(try !draws(title, in: image), "The title should truncate")
            #expect(try draws(" · Possibly stale", in: image))
        } else {
            #expect(try draws("\(title) · Possibly stale", in: image))
        }
        let labels = try await spokenLabels(in: view, width: Metrics.expandedWidth, afterMounting: "Possibly stale")
        #expect(labels.contains { $0.contains("\(title) · Possibly stale") }, "\(labels)")
    }

    @Test func aClippedQuestionRowKeepsItsStatusAndExcerptBesideALongTitle() throws {
        let controller = makeController()
        let store = controller.store
        store.ingest(agentEnvelope("SessionStart", session: "long", ts: 1,
                                   extra: ["session_title": QuestionFocusSnapshot.longTitle]))
        let text = String(repeating: "Keep the previous cache? ", count: 18)
        store.ingest(agentEnvelope("PreToolUse", session: "long", ts: 2, extra: ask("long", [text])))
        controller.perform(.findQuestions)
        controller.perform(.question(.showIndex))
        let queue = QuestionFocusQueue(index: store.questionIndex, newIDs: Set(store.questionIndex.entries.map(\.id)))
        try #require(queue.entries.map(\.isClipped) == [true])
        let view = QuestionFocusView(ui: controller.ui, queue: queue, store: store, now: at(3))
            .environment(\.bellhopSnapshot, true)
        let image = try rendered(view.frame(width: Metrics.expandedWidth))

        #expect(try draws(" · New", in: image))
        #expect(try draws("· Excerpt", in: image))
    }

    @Test func theFinderSpeaksTheWarningForThePreviewAndForAdditionalQuestions() async throws {
        _ = TestEnv.support
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = QuestionFocusSnapshot.staleStore(now: now)
        let ui = IslandUI()
        ui.finderOpen = true
        ui.finderQuery = "is:question "
        let results = SessionMatch.find(ui.finderQuery, live: store.ordered, history: [])
        let view = SessionFinderView(ui: ui, results: results, now: now)
            .environment(\.bellhopSnapshot, true)
        let labels = try await spokenLabels(in: view, width: Metrics.expandedWidth, afterMounting: "Which example")
        #expect(labels.contains { $0.contains("Which example") && $0.contains("Possibly stale") })
        #expect(labels.contains { $0.contains("Which changes should lead") && $0.contains("Waiting") &&
            $0.contains("1 more question, 1 possibly stale") })
    }

    private struct Bitmap {
        let width: Int
        let height: Int
        let luma: [UInt8]
    }

    private func rendered(_ view: some View) throws -> Bitmap {
        let renderer = ImageRenderer(content: view.background(Color.black).environment(\.colorScheme, .dark))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        var luma = [UInt8](repeating: 0, count: image.width * image.height)
        try luma.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                                 bitsPerComponent: 8, bytesPerRow: image.width,
                                                 space: CGColorSpaceCreateDeviceGray(),
                                                 bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Bitmap(width: image.width, height: image.height, luma: luma)
    }

    /// Looks for every glyph pixel of a row's secondary line, so a clipped or elided string is not a match.
    private func draws(_ text: String, in image: Bitmap) throws -> Bool {
        let line = try rendered(Text(text).font(.system(size: 11)).foregroundStyle(Theme.text2).fixedSize())
        let ink = line.luma.indices.filter { line.luma[$0] > 24 }.map { (x: $0 % line.width, y: $0 / line.width) }
        let left = try #require(ink.map(\.x).min())
        let right = try #require(ink.map(\.x).max())
        let top = try #require(ink.map(\.y).min())
        let bottom = try #require(ink.map(\.y).max())
        let columns = right - left + 1
        let rows = bottom - top + 1
        guard columns <= image.width, rows <= image.height else { return false }
        // Glyph pixels first, so most positions fail on the first few comparisons.
        let glyphs = ink.map { (x: $0.x - left, y: $0.y - top) }
        let box = (0..<rows).flatMap { y in (0..<columns).map { (x: $0, y: y) } }
        let offsets = glyphs + box
        return (0...(image.height - rows)).contains { originY in
            (0...(image.width - columns)).contains { originX in
                offsets.allSatisfy { offset in
                    let expected = Int(line.luma[(top + offset.y) * line.width + left + offset.x])
                    let actual = Int(image.luma[(originY + offset.y) * image.width + originX + offset.x])
                    return abs(expected - actual) <= 32
                }
            }
        }
    }

    private func spokenLabels(in view: some View, width: CGFloat, afterMounting text: String) async throws -> [String] {
        let host = NSHostingView(rootView: view.frame(width: width)
            .coordinateSpace(name: IslandSpace.name)
            .transformEnvironment(\.accessibilityEnabled) { $0 = true })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await layout(host)
        let labels = accessibilityLabels(in: host)
        try #require(labels.contains { $0.contains(text) }, "Accessibility tree did not contain \(text): \(labels)")
        return labels
    }

    private func layout(_ host: NSView) async {
        host.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        host.layoutSubtreeIfNeeded()
    }

    private func accessibilityLabels(in view: NSView) -> [String] {
        var labels: [String] = []
        var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: view).compactMap { $0 as? NSObject }
        var visited = Set(nodes.map(ObjectIdentifier.init))
        var index = 0
        // AppKit can return new wrappers for the same logical accessibility node.
        while index < nodes.count, index < 256 {
            let node = nodes[index]
            index += 1
            for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                let selector = NSSelectorFromString(name)
                if node.responds(to: selector), let text = node.perform(selector)?.takeUnretainedValue() as? String {
                    labels.append(text)
                }
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if node.responds(to: children), let values = node.perform(children)?.takeUnretainedValue() as? [Any] {
                let unignored = NSAccessibility.unignoredChildren(from: values).compactMap { $0 as? NSObject }
                nodes.append(contentsOf: unignored.filter { visited.insert(ObjectIdentifier($0)).inserted })
            }
        }
        return labels
    }

    private func makeController() -> IslandController {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage())
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        controller.soundStore = SoundSettingsStore(file: soundTempDir("question-focus").appendingPathComponent("sounds.json"),
                                                   legacySound: { nil })
        controller.scheduleClose = { _, _ in }
        controller.runHooks = { _, _ in }
        controller.set(.expanded, opener: .click)
        return controller
    }

    private struct LiveQuestionReader: View {
        let ui: IslandUI
        let store: SessionStore

        var body: some View {
            QuestionFocusView(ui: ui, queue: QuestionFocusQueue(index: store.questionIndex, newIDs: []), store: store, now: Date())
                .transformEnvironment(\.accessibilityEnabled) { $0 = true }
                .environment(\.islandFocusRequest, ui.navigationFocus)
        }
    }

    private func ask(_ id: String, _ texts: [String]) -> [String: Any] {
        ["tool_name": "AskUserQuestion", "tool_use_id": id, "tool_input": ["questions": texts.map { ["question": $0] }]]
    }
}
