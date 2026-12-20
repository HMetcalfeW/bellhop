import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct IslandNavigationTests {
    @Test func backPopsOnePageAndRejectsAnActionFromAnOldPage() throws {
        var navigation = IslandNavigation()
        let openedFinder = navigation.push(.finder, from: .find, mode: .expanded)
        let openedUsage = navigation.push(.usage, from: .openUsage, mode: .expanded)
        let openedFinderAgain = navigation.push(.finder, from: .find, mode: .expanded)
        let staleBack = navigation.back(from: .finder)
        #expect(openedFinder && openedUsage)
        #expect(!openedFinderAgain)
        #expect(staleBack == nil)
        #expect(navigation.destination == .usage)
        let poppedUsage = navigation.back(from: .usage)
        let usageBack = try #require(poppedUsage)
        #expect(usageBack.focus(available: [.openUsage]) == .target(.openUsage))
        #expect(navigation.destination == .finder)
        let poppedFinder = navigation.back(from: .finder)
        let finderBack = try #require(poppedFinder)
        #expect(finderBack.focus(available: [.find]) == .target(.find))
        #expect(navigation.destination == .glance)
        let poppedRoot = navigation.back(from: .glance)
        #expect(poppedRoot == nil)
    }

    @Test(arguments: [IslandMode.peek, .collapsed])
    func destinationsOpenOnlyInsideTheExpandedIsland(mode: IslandMode) {
        var navigation = IslandNavigation()
        let openedFinder = navigation.push(.finder, from: .findQuestions, mode: mode)
        let openedUsage = navigation.push(.usage, from: .openUsage, mode: mode)
        #expect(!openedFinder && !openedUsage)
        #expect(navigation.destination == .glance)
    }

    @Test func fallbackDoesNotFocusAnApprovalControl() {
        let card = IslandTarget.approval(.allow("request"))
        let back = IslandBack(opener: card)
        #expect(back.focus(available: [card]) == .heading)
        let request = IslandFocusRequest(focus: .target(card))
        #expect(!request.consume(for: .target(card)))
    }

    @Test func aFocusRequestSurvivesAnUnrelatedMountAndDeliversOnlyOnce() {
        let destination = IslandFocus.target(.find)
        let request = IslandFocusRequest(focus: destination)
        #expect(!request.consume(for: .heading))
        #expect(request.consume(for: destination))
        #expect(!request.consume(for: destination))
    }

    @Test func delayedFocusCannotReachAReusedSessionIDOrOutlastUserMovement() {
        let destination = IslandFocus.target(.jump("session"))
        let original = UUID()
        var context: UUID? = original
        let request = IslandFocusRequest(focus: destination, sessionContext: original) { _ in context }
        context = UUID()
        #expect(!request.consume(for: destination))
        context = original
        #expect(!request.consume(for: destination))

        let cancelled = IslandFocusRequest(focus: destination, sessionContext: original) { _ in context }
        cancelled.cancel()
        #expect(!cancelled.consume(for: destination))

        let current = IslandFocusRequest(focus: destination, sessionContext: original) { _ in context }
        #expect(current.consume(for: destination))
        #expect(!current.consume(for: destination))
    }

    @Test func backAndEscapeRestoreTheQuestionsAndFinderOpeners() {
        let controller = makeController()
        controller.perform(.findQuestions)
        #expect(controller.ui.destination == .questions)

        controller.perform(.navigationBack(.usage))
        #expect(controller.ui.destination == .questions)
        controller.perform(.navigationBack(.questions))
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.navigationFocus?.focus == .target(.findQuestions))
        #expect(controller.ui.hovered == .findQuestions)

        controller.perform(.find)
        controller.handle(.close)
        #expect(controller.ui.mode == .expanded)
        #expect(controller.ui.navigationFocus?.focus == .target(.find))
        controller.handle(.close)
        #expect(controller.ui.mode == .collapsed)
        #expect(controller.ui.navigationFocus == nil)
    }

    @Test func theHeadingGetsFocusIfTheQuestionOpenerDisappears() {
        let controller = makeController()
        controller.perform(.findQuestions)
        controller.store.dismiss("d2")
        controller.handle(.close)
        #expect(controller.ui.mode == .expanded)
        #expect(controller.ui.navigationFocus?.focus == .heading)
        #expect(controller.ui.hovered == nil)
        #expect(controller.ui.scrollRequest == nil)
    }

    @Test func escapeFromAPageInSettingsKeepsTheIslandOpen() {
        let controller = makeController()
        controller.perform(.settings(.open))
        controller.perform(.settings(.openPage(.appearance)))
        #expect(controller.settingsModel?.route == .appearance)
        controller.handle(.close)
        #expect(controller.ui.destination == .settings)
        #expect(controller.settingsModel?.route == .root)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.navigationFocus?.focus == .target(.settings(.open)))
    }

    @Test func reopeningTheRememberedHooksPageThroughTheGearReturnsFocusToTheGear() {
        let controller = makeController()
        controller.perform(.settings(.openHooks))
        #expect(controller.settingsModel?.route == .hooks)
        controller.set(.collapsed)
        controller.set(.expanded, opener: .click)
        controller.perform(.settings(.open))
        #expect(controller.settingsModel?.route == .hooks)

        controller.handle(.close)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.navigationFocus?.focus == .target(.settings(.open)))
    }

    @Test(arguments: [IslandDestination.settings, .newTask])
    func returningFromAnEditorPreservesTheFinderQueryAndSelection(editor: IslandDestination) throws {
        let controller = makeController()
        controller.perform(.find)
        controller.ui.finderQuery = "claude"
        let results = controller.keyRows().filter(\.inList)
        let second = try #require(results.dropFirst().first)
        controller.handle(.move(1))
        #expect(controller.ui.hovered == second)

        let opener: IslandTarget = editor == .settings ? .settings(.open) : .newTask(.open)
        controller.ui.keyHighlighted = false
        controller.ui.hovered = opener
        controller.perform(opener)
        #expect(controller.ui.destination == editor)
        controller.handle(.close)
        #expect(controller.ui.destination == .finder)
        #expect(controller.ui.finderQuery == "claude")
        #expect(controller.ui.hovered == second)
        #expect(controller.ui.navigationFocus?.focus == .target(opener))
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
    }

    @Test(arguments: [true, false], [true, false])
    func aReusedFinderResultRequiresASelectionBeforeReturnCanJump(useKeyboard: Bool, replaceAfterBack: Bool) throws {
        let controller = makeController()
        controller.store.ingest(envelope("SessionStart", session: "source", extra: ["session_title": "Navigation result"]))
        let original = try #require(controller.store.sessionContext(for: "source"))
        var jumped: [String] = []
        controller.runJump = { session, _ in jumped.append(session.id) }
        controller.perform(.find)
        controller.ui.finderQuery = "navigation result"
        #expect(controller.keyRows() == [.jump("source")])
        controller.perform(.settings(.open))
        if replaceAfterBack {
            controller.handle(.close)
            #expect(controller.ui.hovered == .jump("source"))
        }
        controller.store.dismiss("source")
        controller.store.ingest(envelope("SessionStart", session: "source", ts: 2, extra: ["session_title": "Navigation result"]))
        let replacement = try #require(controller.store.sessionContext(for: "source"))
        #expect(replacement != original)

        if replaceAfterBack {
            controller.handle(.activate)
            #expect(controller.ui.destination == .finder)
        } else {
            controller.handle(.close)
        }
        #expect(controller.ui.finderNeedsSelection)
        #expect(controller.ui.hovered == nil)
        // A remount can publish a replacement under the resting pointer.
        controller.ui.hovered = .jump("source")
        let matches = SessionMatch.find(controller.ui.finderQuery, live: controller.store.ordered, history: [])
        let finder = SessionFinderView(ui: controller.ui, results: matches, now: .distantPast)
        #expect(finder.selection == nil)
        controller.handle(.activate)
        #expect(controller.ui.destination == .finder)
        #expect(jumped.isEmpty)
        if useKeyboard {
            controller.handle(.move(1))
            #expect(controller.ui.hovered == .jump("source"))
            #expect(finder.selection == .jump("source"))
            controller.handle(.activate)
        } else {
            controller.perform(.jump("source"))
        }
        #expect(!controller.ui.finderNeedsSelection)
        #expect(controller.ui.mode == .collapsed)
    }

    @Test(arguments: [true, false])
    func restoredGlanceSelectionAppliesOnlyToTheSameSession(replaceAfterBack: Bool) throws {
        let controller = makeController()
        let directory = TestEnv.temporaryDirectory
        let target = IslandTarget.jump("source")
        controller.store.ingest(envelope("SessionStart", session: "source", cwd: directory.path))
        let original = try #require(controller.store.sessionContext(for: "source"))
        controller.runJump = { _, _ in }
        let opened = controller.beginDestination(.newTask, opener: target)
        #expect(opened)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.hovered == target)

        if replaceAfterBack {
            controller.store.dismiss("source")
            controller.store.ingest(envelope("SessionStart", session: "source", ts: 2, cwd: directory.path))
            let replacement = try #require(controller.store.sessionContext(for: "source"))
            #expect(replacement != original)

            controller.handle(.activate)
            #expect(controller.ui.mode == .expanded)
            #expect(controller.ui.hovered == nil)
            controller.ui.hovered = target
            controller.handle(.remove)
            #expect(controller.store.sessionContext(for: "source") == replacement)

            let index = try #require(controller.keyRows().firstIndex(of: target))
            for _ in 0...index { controller.handle(.move(1)) }
            #expect(controller.ui.hovered == target)
        }
        controller.handle(.activate)
        #expect(controller.ui.mode == .collapsed)
    }

    private enum SourceState: CaseIterable { case current, removed, replaced }

    @Test(arguments: SourceState.allCases)
    private func newTaskHereRestoresOnlyTheSameSession(state: SourceState) throws {
        let controller = makeController()
        let directory = TestEnv.temporaryDirectory
        controller.store.ingest(envelope("SessionStart", session: "source", cwd: directory.path))
        let original = try #require(controller.store.sessionContext(for: "source"))
        let item = try #require(controller.makeMenu(removing: "source").item(withTitle: "New Task Here…"))
        let action = try #require(item.action)
        _ = (item.target as AnyObject).perform(action, with: item)
        #expect(controller.ui.destination == .newTask)

        if state != .current { controller.store.dismiss("source") }
        if state == .replaced {
            controller.store.ingest(envelope("SessionStart", session: "source", ts: 2, cwd: directory.path))
            let replacement = try #require(controller.store.sessionContext(for: "source"))
            #expect(replacement != original)
        }
        controller.handle(.close)

        #expect(controller.ui.destination == .glance)
        let focus: IslandFocus = state == .current ? .target(.jump("source")) : .heading
        #expect(controller.ui.navigationFocus?.focus == focus)
        #expect(controller.ui.hovered == (state == .current ? .jump("source") : nil))
    }

    @Test func usageRequiresAWorkingDetailPageAndAnOpenerThatFits() throws {
        let controller = makeController()
        controller.perform(.openUsage)
        #expect(controller.ui.destination == .glance)

        controller.ui.usagePage = { _, _ in AnyView(Text("Provider quota")) }
        controller.perform(.openUsage)
        #expect(controller.ui.destination == .glance)

        let now = Date()
        controller.wallClock = { now }
        let sample = try #require(LimitWindow(minutes: 300, used: 16, reset: now.timeIntervalSince1970 + 3600))
        controller.taskUsage.showCodex = true
        controller.taskUsage.record(UsageReading(windows: [sample], seenAt: now), for: UsageSource.codex)
        controller.ui.targets = [TargetFrame(target: .openUsage, rect: CGRect(x: 10, y: 300, width: 500, height: 32))]
        let ui = controller.ui
        ui.approval = ApprovalDemo.realNotch.display(sessions: controller.store.ordered, at: now)
        ui.jumpRecovery = JumpRecovery(sessionID: "d1", issue: .automationDenied)
        let normal = Metrics.glanceLayout(ui, now: now)
        #expect(normal.pinnedHeight == Metrics.approvalHeight(ui) + Metrics.jumpRecoveryHeight)
        #expect(normal.usageHeight == UsageStrip.height(lines: 1))

        ui.availableSettingsHeight = normal.pinnedHeight + Metrics.footer + 1
        let capped = Metrics.glanceLayout(ui, now: now)
        #expect(capped.pinnedHeight == normal.pinnedHeight)
        #expect(capped.usageHeight == 0)
        #expect(capped.listLimit == 1)
        let size = Metrics.bodySize(.expanded, ui, controller.store.ordered, [], now: now)
        #expect(size.height == ui.notch.height + ui.availableSettingsHeight)
        controller.perform(.openUsage)
        #expect(ui.destination == .glance)

        ui.availableSettingsHeight = .infinity
        controller.perform(.openUsage)
        #expect(controller.ui.destination == .usage)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.mode == .expanded)
    }

    @Test func realNotchHeightReservesTheFooterAndLeavesTheExpandedTreeScrollable() throws {
        let store = Snapshot.demoStore()
        let ui = IslandUI()
        ui.mode = .expanded
        ui.notch = CGSize(width: 200, height: 37)
        ui.availableSettingsHeight = 175
        ui.agentTree.toggleSession("d1")
        ui.agentTree.toggleDetail("a1", in: "d1")
        let first = try #require(store.sessions["d1"])
        let layout = AgentTreeLayout(session: first, disclosure: ui.agentTree)
        #expect(layout.rows.contains { $0.node.id == "a1" && $0.isOpen })
        #expect(Metrics.contentHeight(store.ordered, [], agentTree: ui.agentTree) > ui.availableSettingsHeight)
        #expect(Metrics.glanceLayout(ui, now: .distantPast).listLimit == ui.availableSettingsHeight - Metrics.footer)
        #expect(Metrics.bodySize(.expanded, ui, store.ordered, []).height == ui.notch.height + ui.availableSettingsHeight)
        ui.finderOpen = true
        #expect(Metrics.bodySize(.expanded, ui, store.ordered, []).height == ui.notch.height + ui.availableSettingsHeight)
    }

    private func makeController() -> IslandController {
        _ = TestEnv.support
        let directory = soundTempDir("island-navigation")
        let usage = TaskUsage(codexRoot: directory, support: directory, hook: directory.appendingPathComponent("unused"))
        let controller = IslandController(store: Snapshot.demoStore(), history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: usage)
        controller.scheduleClose = { _, _ in }
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        let sounds = SoundSettingsStore(file: directory.appendingPathComponent("sounds.json"), legacySound: { nil })
        let library = SoundLibrary(roots: [])
        controller.soundStore = sounds
        controller.soundLibrary = library
        controller.sounds = SoundPlayer(store: sounds, library: library, output: RecordingOutput())
        controller.ui.taskUsage = usage
        controller.ui.newTaskModel = controller.newTaskModel
        controller.wireSettings()
        controller.set(.expanded, opener: .click)
        return controller
    }
}
