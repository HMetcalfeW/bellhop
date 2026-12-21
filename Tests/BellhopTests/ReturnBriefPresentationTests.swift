import SwiftUI
import Testing
@testable import Bellhop

@MainActor
@Suite struct ReturnBriefPresentationTests {
    private struct Fixture {
        let store: SessionStore
        let controller: IslandController

        init() {
            _ = TestEnv.support
            store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            controller = IslandController(store: store, history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
            controller.approvalHooks = fakeApprovalHooks()
            controller.localApproval = fakeLocalApproval()
            controller.general = fakeGeneralControls()
            controller.soundStore = SoundSettingsStore(file: soundTempDir("return-brief").appendingPathComponent("sounds.json"),
                                                       legacySound: { nil })
            controller.scheduleClose = { _, _ in }
            controller.runHooks = { _, _ in }
        }

        var ui: IslandUI { controller.ui }
        var brief: ReturnBriefPresentation { ReturnBriefPresentation.make(ui, store: store, snapshot: nil) }

        func leave(at time: Double) {
            store.clock = { at(time) }
            ui.returnBrief.willSleep(store: store, external: controller.externalStore)
        }

        func comeBack(at time: Double) {
            store.clock = { at(time) }
            ui.returnBrief.sample(isAway: false, store: store, external: controller.externalStore)
        }

        func send(_ event: String, to id: String, at time: Double, extra: [String: Any] = [:]) {
            store.clock = { at(time) }
            store.ingest(agentEnvelope(event, session: id, ts: time, extra: extra))
        }

        func ask(_ id: String, at time: Double, _ wording: [String]) {
            send("PreToolUse", to: id, at: time, extra: Self.question(id, wording))
        }

        static func question(_ id: String, _ wording: [String]) -> [String: Any] {
            ["tool_name": "AskUserQuestion", "tool_use_id": id,
             "tool_input": ["questions": wording.map { ["question": $0] }]]
        }
    }

    @Test func onlyFirstDeliberateOpenConsumesTheAbsence() {
        let h = Fixture()
        h.leave(at: 1)
        h.send("Stop", to: "finished", at: 100)
        h.comeBack(at: 601)
        #expect(h.ui.mode == .collapsed && h.brief.isEmpty)
        h.ui.peekID = "finished"
        h.controller.set(.peek, opener: .peek)
        #expect(h.brief.isEmpty)
        h.controller.set(.collapsed)
        h.controller.set(.expanded, opener: .hover)
        #expect(h.brief.isEmpty)
        #expect(h.controller.keyRows().contains(.jump("finished")))
        h.controller.set(.collapsed)
        h.controller.set(.expanded, opener: .hotKey)
        #expect(h.brief.duration == 600)
        #expect(h.brief.rows.map(\.kind) == [.completed])
        #expect(!h.controller.keyRows().contains(.jump("finished")))
        h.controller.set(.collapsed)
        h.controller.set(.expanded, opener: .click)
        #expect(h.brief.isEmpty)
        #expect(h.controller.keyRows().contains(.jump("finished")))
    }

    @Test func aQuietReturnAndGenericPlanKeepTheirNormalRoute() {
        let h = Fixture()
        h.leave(at: 1)
        h.comeBack(at: 601)
        h.controller.set(.expanded)
        #expect(h.brief.isEmpty && h.ui.destination == .glance)
        h.controller.set(.collapsed)
        h.leave(at: 700)
        h.send("PreToolUse", to: "plan", at: 720, extra: ["tool_name": "ExitPlanMode", "tool_use_id": "plan"])
        h.comeBack(at: 1400)
        h.controller.set(.expanded)
        #expect(h.brief.isEmpty && h.ui.destination == .glance)
        #expect(h.controller.keyRows().contains(.jump("plan")))
    }

    @Test func leadingQuestionAndViewAllRespectTheFixedReceiptWindow() throws {
        let h = Fixture()
        h.ask("older", at: 1, ["Keep the keyboard shortcut?"])
        h.leave(at: 5)
        h.ask("new", at: 8, ["Play a sound or only show the alert?", "Use the same setting for all agents?"])
        h.ask("answered", at: 9, ["Still needed?"])
        h.send("PostToolUse", to: "answered", at: 10, extra: Fixture.question("answered", ["Still needed?"]))
        h.comeBack(at: 605)
        h.controller.set(.expanded, opener: .click)
        let question = try #require(h.brief.question)
        #expect(question.text == "Play a sound or only show the alert?")
        #expect(question.newLabel == "2 new questions" && question.openLabel == "View all 3 questions")

        h.ui.hovered = question.leadingTarget
        h.controller.handle(.space)
        #expect(h.ui.destination == .glance)
        h.controller.handle(.activate)
        #expect(h.ui.destination == .glance)
        h.ui.keyHighlighted = true
        h.controller.handle(.activate)
        #expect(h.ui.destination == .questions && h.ui.questionSelection.selected == question.entry.id)
        h.controller.handle(.right)
        h.controller.handle(.right)
        #expect(h.ui.questionSelection.selected?.sessionID == "older")
        h.controller.handle(.close)
        #expect(h.ui.hovered == question.leadingTarget)

        h.ask("later", at: 610, ["Arrived after return?"])
        #expect(h.brief.question?.newCount == 2 && h.brief.question?.openCount == 4)
        h.controller.perform(question.allTarget)
        #expect(h.ui.destination == .questions && h.ui.questionSelection.selected == question.entry.id)
        h.controller.handle(.close)
        #expect(h.ui.hovered == question.allTarget)
        h.controller.handle(.close)
        #expect(h.ui.destination == .glance && h.brief.isEmpty)
        #expect(h.store.questionIndex.count == 4)
    }

    @Test func outcomeOpensExistingSessionDetailsWithoutActivatingATerminal() throws {
        let h = Fixture()
        h.leave(at: 1)
        h.send("StopFailure", to: "retried", at: 2, extra: ["error": "A retry is needed."])
        h.send("UserPromptSubmit", to: "retried", at: 3)
        h.send("Stop", to: "retried", at: 4, extra: ["last_assistant_message": "The build succeeded."])
        h.send("StopFailure", to: "failed", at: 5, extra: ["error": "The fixture timed out."])
        h.comeBack(at: 601)
        h.controller.set(.expanded)
        #expect(h.brief.rows.map(\.kind) == [.failed, .completed])
        let first = try #require(h.brief.rows.first)
        let second = try #require(h.brief.rows.last)
        #expect(first.detail.contains("The fixture timed out."))
        h.controller.runJump = { _, _ in Issue.record("Outcome activated a terminal") }
        h.controller.perform(first.target)
        #expect(h.ui.destination == .glance && h.brief.isEmpty)
        #expect(h.ui.sessionDetails["failed"] != nil)
        #expect(h.ui.scrollRequest?.target == .sessionDetails("failed"))
        #expect(h.controller.keyRows().contains(.backToReturnBrief))
        h.controller.handle(.close)
        #expect(h.ui.sessionDetails["failed"] == nil)
        #expect(h.brief.rows.map(\.target) == [first.target, second.target])
        #expect(h.ui.hovered == first.target && h.ui.keyHighlighted)
        #expect(h.ui.navigationFocus?.focus == .target(first.target))

        h.controller.perform(second.target)
        #expect(h.ui.sessionDetails["retried"] != nil)
        h.controller.perform(.backToReturnBrief)
        #expect(h.ui.hovered == second.target)
        #expect(h.ui.sessionDetails["retried"] == nil)
    }

    @Test func newerAbsenceIsPendingWhileTheOpenBriefKeepsItsOriginalWindow() throws {
        let h = Fixture()
        h.leave(at: 1)
        h.send("Stop", to: "first", at: 101)
        h.comeBack(at: 601)
        h.controller.set(.expanded)
        let firstTargets = h.brief.targets
        let opener = try #require(h.brief.rows.first?.target)
        h.controller.perform(opener)
        h.leave(at: 700)
        h.send("Stop", to: "second", at: 800)
        h.comeBack(at: 1300)
        h.controller.perform(.backToReturnBrief)
        #expect(h.brief.targets == firstTargets)
        h.controller.perform(.dismissReturnBrief)
        h.controller.set(.collapsed)
        h.controller.set(.expanded)
        #expect(h.brief.rows.map(\.kind) == [.completed])
        #expect(h.brief.targets != firstTargets)
    }

    @Test func missingOutcomeRestoresTheBriefingHeading() throws {
        let h = Fixture()
        h.leave(at: 1)
        h.send("StopFailure", to: "failed", at: 2)
        h.send("Stop", to: "finished", at: 3)
        h.comeBack(at: 601)
        h.controller.set(.expanded)
        let opener = try #require(h.brief.rows.first?.target)
        h.controller.perform(opener)
        let context = h.store.sessionContext(for: "failed")
        h.store.ingest(agentEnvelope("SessionStart", session: "failed", agent: "codex", ts: 602))
        #expect(h.store.sessionContext(for: "failed") != context)
        h.controller.reconcileBriefInspection()
        #expect(h.brief.rows.map(\.kind) == [.completed])
        #expect(h.ui.hovered == nil && h.ui.navigationFocus?.focus == .heading)
        #expect(h.ui.sessionDetails["failed"] == nil)
    }

    @Test(arguments: [true, false])
    func arrivingApprovalTakesPrecedenceAndTheSameBriefReturns(inspecting: Bool) throws {
        let h = Fixture()
        h.leave(at: 1)
        h.send("Stop", to: "finished", at: 2)
        h.comeBack(at: 601)
        h.controller.set(.expanded)
        let targets = h.brief.targets
        let opener = try #require(h.brief.rows.first?.target)
        if inspecting { h.controller.perform(opener) }
        h.ui.hovered = inspecting ? .backToReturnBrief : opener
        h.ui.keyHighlighted = true

        let request = LocalRequest(
            id: "incoming", agent: "claude", sessionID: "other", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp", oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        var decisions = 0
        h.controller.approvals = LocalApprovals(requests: { [request] }, decide: { _, _ in decisions += 1; return true },
                                                handBack: { _ in decisions += 1 })
        h.controller.approvalsChanged()
        #expect(h.ui.approval.open?.id == request.id)
        #expect(h.ui.hovered == nil && !h.ui.keyHighlighted && !h.ui.approval.armed)
        #expect(h.controller.keyRows().filter(\.isReturnBriefTarget).isEmpty)
        h.controller.perform(opener)
        h.controller.perform(.backToReturnBrief)
        #expect(h.ui.returnBrief.inspection == nil && decisions == 0)

        h.controller.approvals = LocalApprovals(requests: { [] }, decide: { _, _ in false }, handBack: { _ in })
        h.controller.approvalsChanged()
        #expect(h.brief.targets == targets && h.ui.sessionDetails["finished"] == nil)
    }

    @Test(arguments: [(30.0, "Away for less than a minute"), (47.0 * 60, "Away for 47 minutes"),
                      (65.0 * 60, "Away for 1 hour, 5 minutes")])
    func durationUsesFullSpokenUnits(seconds: Double, expected: String) {
        let brief = ReturnBriefPresentation(duration: seconds, question: nil, rows: [])
        #expect(brief.spokenDuration(locale: Locale(identifier: "en_US")) == expected)
    }

    @Test func waitingApprovalTakesTheOpenAndLeavesThePendingBriefForLater() {
        let h = Fixture()
        h.leave(at: 1)
        h.send("Stop", to: "finished", at: 2)
        h.comeBack(at: 601)

        let request = LocalRequest(
            id: "waiting", agent: "claude", sessionID: "session", agentID: nil, tool: "Bash", cwd: "/tmp",
            detail: ApprovalDetail.render(tool: "Bash", input: ["command": "pwd"], cwd: "/tmp", oversize: false, home: "/tmp"),
            offeredAt: 0
        )
        var decisions = 0
        h.controller.approvals = LocalApprovals(requests: { [request] }, decide: { _, _ in decisions += 1; return true },
                                                handBack: { _ in decisions += 1 })
        h.controller.set(.expanded, opener: .click)
        #expect(h.ui.approval.open?.id == request.id)
        #expect(h.brief.isEmpty && h.controller.keyRows().filter(\.isReturnBriefTarget).isEmpty)
        h.controller.perform(.dismissReturnBrief)
        h.controller.handle(.activate)
        #expect(decisions == 0)

        h.controller.set(.collapsed)
        h.controller.approvals = LocalApprovals(requests: { [] }, decide: { _, _ in false }, handBack: { _ in })
        h.controller.approvalsChanged()
        h.controller.set(.expanded, opener: .hotKey)
        #expect(h.brief.rows.map(\.kind) == [.completed])
    }

    @Test func constrainedBriefKeepsUsageVisibleAndNeverUsesCostAsActivity() {
        let h = Fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let support = soundTempDir("brief-usage")
        let external = Snapshot.SignalDemo.returnBrief.prepare(h.ui, sessions: h.store, now: now, support: support)
        let brief = ReturnBriefPresentation.make(h.ui, store: h.store, snapshot: external.activeSnapshot())
        #expect(brief.costSummary(h.ui, sessions: h.store.ordered)?.subtotal?.display == "$0.84")
        #expect(ReturnBriefPresentation.empty.costSummary(h.ui, sessions: h.store.ordered) == nil)
        h.ui.availableSettingsHeight = 155
        let layout = Metrics.glanceLayout(h.ui, now: now, minimumBriefHeightForCost: brief.minimumHeight)
        #expect(layout.usageHeight > 0 && layout.briefCostHeight == 0)
        let size = Metrics.bodySize(.expanded, h.ui, h.store.ordered, [], now: now, brief: brief)
        #expect(size.height <= h.ui.notch.height + h.ui.availableSettingsHeight)
    }
}
