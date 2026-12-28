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
        let openedMac = navigation.push(.macResources, from: .openMacResources, mode: mode)
        #expect(!openedFinder && !openedUsage && !openedMac)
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
        controller.perform(.question(.showIndex))
        #expect(controller.ui.questionSelection.showingIndex)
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

    @Test(arguments: [false, true])
    func theGearOpensTheSettingsMenuAndBackFocusesTheGear(byKeyboard: Bool) {
        let controller = makeController()
        controller.perform(.settings(.openHooks))
        #expect(controller.settingsModel?.route == .hooks)
        controller.set(.collapsed)
        controller.set(.expanded, opener: .click)
        let gear = IslandTarget.settings(.open)
        if byKeyboard {
            controller.ui.hovered = gear
            controller.ui.keyHighlighted = true
            controller.handle(.activate)
        } else {
            controller.perform(gear)
        }
        #expect(controller.ui.destination == .settings)
        #expect(controller.settingsModel?.route == .root)

        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.navigationFocus?.focus == .target(gear))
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

    @Test func macOpenerStaysAvailableWithoutProvidersWhenItFits() throws {
        let controller = makeController()
        let ui = controller.ui
        let usagePage = try #require(ui.usagePage)
        let directory = soundTempDir("no-plans")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = TaskUsage(codexRoot: directory, support: directory, claudeStatus: .absent,
                              agyStatus: .absent, showCodex: false)
        ui.taskUsage = usage
        let plan = TargetFrame(target: .openUsage, rect: CGRect(x: 10, y: 300, width: 350, height: 32))
        let mac = TargetFrame(target: .openMacResources, rect: CGRect(x: 368, y: 300, width: 142, height: 32))
        ui.targets = [mac]
        ui.usagePage = nil
        controller.perform(.openMacResources)
        #expect(ui.destination == .glance)
        #expect(!controller.keyRows().contains(.openMacResources))

        ui.usagePage = usagePage
        ui.targets = []
        controller.perform(.openMacResources)
        #expect(ui.destination == .glance)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        controller.wallClock = { now }
        ui.targets = [plan, mac]
        #expect(!usage.showClaudeCost && usage.stripLines(now: now).isEmpty)
        #expect(controller.keyRows().last == .openMacResources)
        #expect(!controller.keyRows().contains(.openUsage))
        #expect(controller.hit(CGPoint(x: plan.rect.midX, y: plan.rect.midY)) == nil)
        controller.perform(.openUsage)
        #expect(ui.destination == .glance)
        ui.approval = ApprovalDemo.realNotch.display(sessions: controller.store.ordered, at: now)
        ui.jumpRecovery = JumpRecovery(sessionID: "d1", issue: .automationDenied)
        let normal = Metrics.glanceLayout(ui, now: now)
        #expect(normal.pinnedHeight == Metrics.approvalHeight(ui) + Metrics.jumpRecoveryHeight)
        #expect(normal.usageHeight == UsageStrip.height(lines: 0, opensUsage: true))

        ui.availableSettingsHeight = normal.pinnedHeight + Metrics.footer + 1
        let capped = Metrics.glanceLayout(ui, now: now)
        #expect(capped.pinnedHeight == normal.pinnedHeight)
        #expect(capped.usageHeight == 0)
        #expect(capped.listLimit == 1)
        let size = Metrics.bodySize(.expanded, ui, controller.store.ordered, [], now: now)
        #expect(size.height == ui.notch.height + ui.availableSettingsHeight)
        controller.perform(.openMacResources)
        #expect(ui.destination == .glance)
        #expect(!controller.keyRows().contains(.openMacResources))

        ui.availableSettingsHeight = .infinity
        controller.perform(.openMacResources)
        #expect(controller.ui.destination == .macResources)
        controller.handle(.close)
        #expect(controller.ui.destination == .glance)
        #expect(controller.ui.mode == .expanded)
        #expect(ui.navigationFocus?.focus == .target(.openMacResources))
    }

    @Test func diskAndGrowthOpenStorageAndBackRestoresTheOpener() {
        let controller = makeController()
        let ui = controller.ui
        let opener = TargetFrame(target: .openMacResources, rect: CGRect(x: 14, y: 220, width: 500, height: 38))
        let concerns: [MacUsageConcern?] = [.resource(.disk(freeBytes: 1_000)), .folderGrowth, .resource(.memory), nil]

        for concern in concerns {
            ui.usageConcernFixture = concern
            ui.targets = [opener]
            controller.perform(.openMacResources)
            #expect(ui.destination == .macResources)
            controller.perform(.navigationBack(.usage))
            #expect(ui.destination == .macResources)
            #expect(ui.usageStorageExpanded == (concern?.opensStorage == true))
            #expect(ui.usageStorageSort == (concern == .folderGrowth ? .growth : .size))
            #expect(ui.usageStorageConcern == (concern?.opensStorage == true ? concern : nil))
            ui.usageConcernFixture = nil
            #expect(ui.usageStorageConcern == (concern?.opensStorage == true ? concern : nil))
            if concern?.opensStorage == true {
                #expect(ui.scrollRequest?.target == .usage(.storage))
                #expect(ui.scrollRequest?.alignAtTop == true)
            } else {
                #expect(ui.scrollRequest == nil)
            }
            #expect(!ui.keyHighlighted)
            controller.handle(.close)
            #expect(ui.destination == .glance)
            #expect(ui.navigationFocus?.focus == .target(.openMacResources))
        }
    }

    @Test(arguments: [MacUsageConcern.resource(.disk(freeBytes: 1_000)), .folderGrowth])
    func returnBriefCostOpensUsageWithoutOpeningStorage(concern: MacUsageConcern) throws {
        let seconds = 60.0
        let now = at(seconds)
        let support = soundTempDir("return-brief-cost")
        defer { try? FileManager.default.removeItem(at: support) }
        let controller = makeController(support: support, usageClock: { now })
        let ui = controller.ui
        let store = controller.store
        let external = controller.externalStore
        let usage = controller.taskUsage
        controller.wallClock = { now }
        store.clock = { now }
        try #require(usage.setShowClaudeCost(true))

        let id = "00000000-0000-0000-0000-000000000001"
        ui.returnBrief.sample(isAway: true, store: store, external: external)
        store.ingest(agentEnvelope("StopFailure", session: id, ts: seconds))
        ui.returnBrief.sample(isAway: false, store: store, external: external)
        ui.returnBrief.presentOnOpen()
        usage.receive(["kind": "usage", "agent": "claude", "session_id": id,
                       "total_cost_usd": 0.5, "ts": now.timeIntervalSince1970])

        ui.usageConcernFixture = concern
        ui.targets = [TargetFrame(target: .returnBriefCost, rect: CGRect(x: 14, y: 220, width: 500, height: 32))]
        try #require(controller.keyRows().contains(.returnBriefCost))
        controller.perform(.returnBriefCost)

        #expect(ui.destination == .usage)
        #expect(!ui.usageStorageExpanded)
        #expect(ui.usageStorageSort == .size)
        #expect(ui.usageStorageConcern == nil)
        #expect(ui.scrollRequest == nil)
        #expect(controller.keyRows().allSatisfy { !$0.isUsageControl })
        controller.perform(.navigationBack(.usage))
        #expect(ui.destination == .glance)
        #expect(ui.navigationFocus?.focus == .target(.returnBriefCost))
    }

    @Test func manualStorageCheckAnnouncesRepeatedFailuresAndIgnoresCanceledChecks() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let folder = try fixture.directory("Work")
        var scanTime = at(60)
        var eligible = false
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            now: { scanTime }, eligible: { eligible }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: fixture.home.appendingPathComponent("Library/Caches"))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await monitoring.add(folder)
        monitoring.refresh()
        await storage.waitForScan()
        let checkedAt = try #require(monitoring.content.report?.checkedAt)
        let pending = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        let ui = controller.ui
        var announcements: [String] = []
        controller.announceStorageCheck = { announcements.append($0) }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        perform(.openMacResources)
        perform(.usage(.storage))

        perform(.usage(.checkNow))
        await storage.waitForScan()
        let firstFailure = monitoring.content
        let issue = try #require(firstFailure.issue)
        #expect(firstFailure.report?.checkedAt == checkedAt)
        controller.finishManualStorageCheck()
        #expect(announcements == [issue])

        perform(.usage(.checkNow))
        controller.finishManualStorageCheck()
        await storage.waitForScan()
        let secondFailure = monitoring.content
        #expect(secondFailure.issue == issue)
        #expect(secondFailure.report == firstFailure.report)
        #expect(secondFailure != firstFailure)
        controller.finishManualStorageCheck()
        controller.finishManualStorageCheck()
        #expect(announcements == [issue, issue])

        perform(.usage(.checkNow))
        try #require(monitoring.content.scanning)
        monitoring.setSleeping(true)
        await storage.waitForScan()
        #expect(monitoring.content.finishedScanID == nil)

        // The next visible outcome may be a background failure if the view missed the cancellation.
        scanTime.addTimeInterval(86_400)
        eligible = true
        monitoring.setSleeping(false)
        await storage.waitForScan()
        #expect(monitoring.content.issue == issue)
        #expect(monitoring.content.finishedScanID != nil)
        controller.finishManualStorageCheck()
        #expect(announcements == [issue, issue])
    }

    @Test func queuedStorageCheckSurvivesAnEarlyCompletionCallback() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let first = try fixture.directory("First")
        let replacement = try fixture.directory("Second")
        let gate = StorageWatchTests.ScanGate()
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            now: { at(60) }, eligible: { false }, scan: { await gate.scan($0) }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: fixture.home.appendingPathComponent("Library/Caches"))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await monitoring.add(first)
        monitoring.refresh()
        await gate.waitForScan()

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        var announcements: [String] = []
        controller.announceStorageCheck = { announcements.append($0) }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            controller.ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        perform(.openMacResources)
        perform(.usage(.storage))
        monitoring.remove(monitoring.content.target(first))
        await monitoring.add(replacement)
        perform(.usage(.checkNow))
        #expect(!monitoring.content.scanning)
        controller.finishManualStorageCheck()
        #expect(announcements.isEmpty)

        await gate.finish()
        await gate.waitForScan()
        await gate.finish()
        await storage.waitForScan()
        controller.finishManualStorageCheck()
        #expect(monitoring.content.report?.rows.map(\.url) == [replacement])
        #expect(announcements == ["Storage check complete."])
    }

    @Test(arguments: [true, false])
    func pendingRevealRequiresTheSameOpenPanelAndDirectory(leave: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let caches = try fixture.directory("Caches")
        let gate = StorageWatchTests.PinGate()
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            now: { at(60) }, eligible: { false }, polls: false, pin: { await gate.pin($0, home: $1, excluding: $2) }))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} }, caches: caches)
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        var revealed: [URL] = []
        controller.revealInFinder = { revealed.append($0) }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            controller.ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        func openStorage() {
            perform(.openMacResources)
            perform(.usage(.storage))
        }

        openStorage()
        await gate.pauseNext()
        perform(.usage(.addCaches))
        await gate.waitForPin()
        #expect(monitoring.content.roots.isEmpty)
        await gate.finish()
        await controller.storageAddition?.value
        #expect(monitoring.content.roots == [caches])
        monitoring.refresh()
        await storage.waitForScan()
        let reveal = IslandTarget.usage(.revealFolder(monitoring.content.target(caches, reading: true)))
        try #require(controller.keyRows().contains(reveal))

        await gate.pauseNext()
        perform(reveal)
        await gate.waitForPin()
        #expect(revealed.isEmpty)
        if leave {
            perform(.navigationBack(.macResources))
            #expect(controller.ui.destination == .glance)
            openStorage()
            controller.ui.targets = [TargetFrame(target: reveal, rect: box)]
        } else {
            try FileManager.default.moveItem(at: caches, to: fixture.home.appendingPathComponent("OldCaches"))
            _ = try fixture.directory("Caches")
        }
        await gate.finish()
        await controller.storageReveal?.value
        #expect(revealed.isEmpty)
        if leave {
            perform(reveal)
            await controller.storageReveal?.value
            #expect(revealed == [caches])
        } else {
            #expect(monitoring.content.report == nil)
            #expect(monitoring.content.issue != nil)
        }
    }

    enum StorageAdditionInterruption: CaseIterable {
        case newChooser, back, collapseStorage, closeIsland
    }

    @Test func rejectedStorageFolderAnnouncesOnceForEachChoice() async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let folder = try fixture.directory("Work")
        let caches = fixture.home.appendingPathComponent("UnavailableCaches")
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            eligible: { false }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} }, caches: caches)
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        var announcements: [String] = []
        controller.announceStorageCheck = { announcements.append($0) }
        var finish: ((URL?) -> Void)?
        controller.chooseStorageFolder = { _, completion in finish = completion }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            controller.ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        func choose(_ url: URL?) async throws {
            finish = nil
            perform(.usage(.chooseFolder))
            let reply = try #require(finish)
            reply(url)
            await controller.storageAddition?.value
        }
        perform(.openMacResources)
        perform(.usage(.storage))

        try await choose(nil)
        #expect(announcements.isEmpty)

        await monitoring.add(fixture.home)
        let issue = try #require(monitoring.content.issue)
        #expect(issue.contains("For Home, choose a subfolder."))
        #expect(!issue.contains(fixture.home.path))
        #expect(announcements.isEmpty)

        try await choose(fixture.home)
        #expect(announcements == [issue])
        #expect(monitoring.content.roots.isEmpty)

        try await choose(fixture.home)
        #expect(announcements == [issue, issue])
        #expect(monitoring.content.roots.isEmpty)

        try await choose(folder)
        #expect(announcements == [issue, issue])
        #expect(monitoring.content.issue == nil)
        #expect(monitoring.content.roots == [folder])

        perform(.usage(.addCaches))
        await controller.storageAddition?.value
        #expect(announcements == [issue, issue, issue])
        #expect(monitoring.content.roots == [folder])
    }

    enum StorageAdditionVisibility: CaseIterable {
        case occluded, countsOnly, differentMonitoring
    }

    @Test(arguments: StorageAdditionVisibility.allCases)
    func storageRejectionStaysSilentWhenItsPageIsHidden(_ visibility: StorageAdditionVisibility) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let caches = fixture.home.appendingPathComponent("UnavailableCaches")
        let gate = StorageWatchTests.PinGate()
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            eligible: { false }, polls: false, pin: { await gate.pin($0, home: $1, excluding: $2) }))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} }, caches: caches)
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        var announcements: [String] = []
        controller.announceStorageCheck = { announcements.append($0) }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            controller.ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        perform(.openMacResources)
        perform(.usage(.storage))
        await gate.pauseNext()
        perform(.usage(.addCaches))
        let pending = try #require(controller.storageAddition)
        await gate.waitForPin()

        switch visibility {
        case .occluded:
            controller.ui.occluded = true
        case .countsOnly:
            controller.ui.privacy = .countsOnly
        case .differentMonitoring:
            let otherStorage = StorageWatch(support: fixture.support, home: fixture.home)
            controller.ui.usageMonitoring = MacUsageMonitoring(storage: otherStorage, resources: ResourceWatch { _ in {} },
                                                                caches: caches)
        }
        await gate.finish()
        await pending.value
        #expect(monitoring.content.issue != nil)
        #expect(announcements.isEmpty)
    }

    @Test(arguments: StorageAdditionInterruption.allCases, [true, false])
    func pendingAdditionCannotOutliveAnInterruption(_ interruption: StorageAdditionInterruption, valid: Bool) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let caches = valid ? try fixture.directory("Caches") : fixture.home.appendingPathComponent("UnavailableCaches")
        let folder = try fixture.directory("Work")
        let gate = StorageWatchTests.PinGate()
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(
            eligible: { false }, polls: false, pin: { await gate.pin($0, home: $1, excluding: $2) }))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} }, caches: caches)
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        var announcements: [String] = []
        controller.announceStorageCheck = { announcements.append($0) }
        var finish: ((URL?) -> Void)?
        controller.chooseStorageFolder = { _, completion in finish = completion }
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func perform(_ target: IslandTarget) {
            controller.ui.targets = [TargetFrame(target: target, rect: box)]
            controller.perform(target)
        }
        func openStorage() {
            perform(.openMacResources)
            perform(.usage(.storage))
        }

        openStorage()
        await gate.pauseNext()
        perform(.usage(.addCaches))
        let pending = try #require(controller.storageAddition)
        await gate.waitForPin()
        switch interruption {
        case .newChooser:
            perform(.usage(.chooseFolder))
            #expect(controller.ui.usageStorageChooser != nil)
        case .back:
            perform(.navigationBack(.macResources))
            #expect(controller.ui.destination == .glance)
        case .collapseStorage:
            perform(.usage(.storage))
            #expect(!controller.ui.usageStorageExpanded)
        case .closeIsland:
            controller.set(.collapsed)
            #expect(controller.ui.mode == .collapsed)
        }
        await gate.finish()
        await pending.value
        #expect(monitoring.content.roots.isEmpty)
        #expect(monitoring.content.issue == nil)
        #expect(announcements.isEmpty)

        switch interruption {
        case .newChooser:
            break
        case .back:
            openStorage()
        case .collapseStorage:
            perform(.usage(.storage))
        case .closeIsland:
            controller.set(.expanded, opener: .click)
            openStorage()
        }
        if interruption != .newChooser { perform(.usage(.chooseFolder)) }
        let choose = try #require(finish)
        choose(folder)
        await controller.storageAddition?.value
        #expect(monitoring.content.roots == [folder])
        #expect(announcements.isEmpty)
        await storage.waitForPersistence()
    }

    enum StorageClearFocusMovement: CaseIterable { case none, keyboard, pointer }

    @Test(arguments: [false, true], StorageClearFocusMovement.allCases)
    func storageClearKeepsKeyboardFocusThroughLayoutChanges(fails: Bool, movement: StorageClearFocusMovement) async throws {
        let fixture = try StorageTestFolders()
        defer { fixture.remove() }
        let storage = StorageWatch(support: fixture.support, home: fixture.home, dependencies: .init(polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: fixture.home.appendingPathComponent("Library/Caches"))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await storage.waitForPersistence()
        try #require(monitoring.content.enabled)

        let controller = makeController(support: fixture.support, usageMonitoring: monitoring)
        let ui = controller.ui
        var pointer = CGPoint(x: -5_000, y: -5_000)
        controller.pointerLocation = { pointer }
        if movement == .pointer {
            let panel = IslandPanel(frame: CGRect(x: 0, y: 0, width: 560, height: 400))
            panel.ordersFront = false
            controller.layoutScreens = { [] }
            controller.buildWindow(using: panel)
        }
        let disclosure = IslandTarget.usage(.storage)
        let details = IslandTarget.usage(.resourceDetails)
        let back = IslandTarget.navigationBack(.macResources)
        let disable = IslandTarget.usage(.setMonitoring(false))
        let retry = IslandTarget.usage(.retryStorageClear)
        let enable = IslandTarget.usage(.setMonitoring(true))
        func mount(_ targets: [IslandTarget]) {
            let center = controller.islandPanel?.contentView?.bounds.midX ?? 120
            ui.targets = targets.enumerated().map { index, target in
                TargetFrame(target: target, rect: CGRect(x: center - 60, y: 40 + 32 * CGFloat(index), width: 120, height: 28))
            }
            ui.scrollRegions = [:]
        }
        mount([.openMacResources])
        controller.perform(.openMacResources)
        mount([disclosure])
        controller.perform(disclosure)

        // Both clearing and the fallback write fail when the pending file is a directory.
        let pending = fixture.support.appendingPathComponent("StorageWatch.json.pending")
        if fails { try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false) }

        func clear(using action: IslandTarget, next: IslandTarget) async throws {
            mount([back, disclosure, action, details])
            if movement == .pointer {
                pointer = CGPoint(x: -5_000, y: -5_000)
                controller.refreshPointer()
            }
            ui.hovered = disclosure
            controller.handle(.tab(1))
            try #require(ui.keyHighlighted && ui.hovered == action)
            controller.handle(.activate)

            // Reconcile before yielding the main actor to the persistence task.
            try #require(monitoring.content.clearing)
            #expect(controller.keyRows() == [back, disclosure, details])
            controller.perform(action)  // The outgoing frame may still be mounted.
            mount([back, disclosure, details])
            controller.reconcileUsageSelection()
            #expect(ui.keyHighlighted && ui.hovered == disclosure)
            #expect(ui.scrollRequest?.target == disclosure)

            switch movement {
            case .none:
                break
            case .keyboard:
                controller.handle(.tab(-1))
                #expect(ui.keyHighlighted && ui.hovered == back)
            case .pointer:
                let panel = try #require(controller.islandPanel)
                let host = try #require(panel.contentView)
                let frame = try #require(ui.targets.first { $0.target == details })
                let local = CGPoint(x: frame.rect.midX, y: host.isFlipped ? frame.rect.midY : host.bounds.height - frame.rect.midY)
                pointer = panel.convertPoint(toScreen: host.convert(local, to: nil))
                controller.refreshPointer()
                #expect(!ui.keyHighlighted && ui.hovered == details)
            }
            await storage.waitForPersistence()
            #expect(!monitoring.content.clearing && !monitoring.content.enabled)
            #expect(controller.keyRows().contains(next))
            mount([back, disclosure, details])
            controller.perform(next)  // The next control cannot activate before it mounts.
            #expect(!monitoring.content.clearing && !monitoring.content.enabled)
            mount([back, disclosure, next, details])
            if movement == .pointer { controller.refreshPointer() }
            controller.reconcileUsageSelection()
            switch movement {
            case .none: #expect(ui.keyHighlighted && ui.hovered == disclosure)
            case .keyboard: #expect(ui.keyHighlighted && ui.hovered == back)
            case .pointer: #expect(!ui.keyHighlighted && ui.hovered == next)
            }
        }

        try await clear(using: disable, next: fails ? retry : enable)
        if fails {
            try #require(monitoring.content.needsClearRetry)
            try FileManager.default.removeItem(at: pending)
            try await clear(using: retry, next: enable)
        }
        #expect(!monitoring.content.needsClearRetry)
    }

    @Test func usageFolderChooserKeepsActionsAndStaleSelectionsInTheirOwnPage() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("bellhop-storage-navigation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("Home", isDirectory: true)
        let folder = home.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var scanTime = at(60)
        let storage = StorageWatch(support: directory, home: home, dependencies: .init(now: { scanTime }, eligible: { false }, scan: { roots in
            let rows = roots.map { StorageMeasurement(directory: $0, bytes: 8_000) }
            return StorageScanResult(rows: rows, incomplete: false)
        }, polls: false))
        var starts = 0
        var sample: ResourceWatch.Delivery?
        let resources = ResourceWatch { deliver in
            starts += 1
            sample = deliver
            return {}
        }
        let monitoring = MacUsageMonitoring(storage: storage, resources: resources,
                                            caches: home.appendingPathComponent("Library/Caches", isDirectory: true))
        monitoring.start()
        defer { monitoring.stop() }
        let controller = makeController(support: directory, usageMonitoring: monitoring)
        let ui = controller.ui
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func target(_ action: UsageAction) -> TargetFrame {
            TargetFrame(target: .usage(action), rect: box)
        }
        ui.targets = [TargetFrame(target: .openMacResources, rect: box)]
        controller.perform(.openMacResources)
        #expect(!monitoring.content.enabled && starts == 0)
        #expect(controller.keyRows() == [.navigationBack(.macResources), .usage(.storage), .usage(.resourceDetails)])
        ui.targets = [target(.storage), target(.setMonitoring(true))]
        controller.perform(.usage(.setMonitoring(true)))
        #expect(!monitoring.content.enabled)
        controller.handle(.tab(1))
        controller.handle(.tab(1))
        #expect(ui.hovered == .usage(.storage))
        controller.handle(.activate)
        #expect(ui.usageStorageExpanded)
        controller.handle(.tab(1))
        controller.handle(.activate)
        #expect(monitoring.content.enabled && starts == 1)
        let beginning = ContinuousClock().now
        let beforeSleep = try #require(sample)
        beforeSleep(.memory(time: beginning, elevated: true))
        beforeSleep(.memory(time: beginning.advanced(by: .seconds(61)), elevated: true))
        #expect(monitoring.concern(now: at(60)) == .resource(.memory))
        monitoring.setSleeping(true)
        #expect(monitoring.concern(now: at(60)) == nil)
        monitoring.setSleeping(false)
        #expect(starts == 2)
        beforeSleep(.memory(time: beginning.advanced(by: .seconds(62)), elevated: true))
        #expect(monitoring.concern(now: at(60)) == nil)
        #expect(ui.hovered == .usage(.setMonitoring(false)))
        #expect(monitoring.content.roots.isEmpty)

        var finish: ((URL?) -> Void)?
        controller.chooseStorageFolder = { _, completion in finish = completion }
        ui.targets = [target(.chooseFolder), target(.setMonitoring(false))]
        controller.perform(.usage(.chooseFolder))
        #expect(ui.usageStorageChooser != nil && controller.keyRows().isEmpty)
        controller.handle(.close)
        controller.perform(.usage(.setMonitoring(false)))
        #expect(ui.destination == .macResources && monitoring.content.enabled)
        let cancel = try #require(finish)
        cancel(nil)
        #expect(ui.usageStorageChooser == nil && monitoring.content.roots.isEmpty)

        controller.perform(.usage(.chooseFolder))
        let stale = try #require(finish)
        controller.set(.collapsed)
        stale(folder)
        #expect(monitoring.content.roots.isEmpty)
        controller.set(.expanded, opener: .click)
        ui.targets = [TargetFrame(target: .openMacResources, rect: box)]
        controller.perform(.openMacResources)
        ui.targets = [target(.storage), target(.chooseFolder)]
        controller.perform(.usage(.storage))
        controller.perform(.usage(.chooseFolder))
        stale(folder)
        #expect(ui.usageStorageChooser != nil && monitoring.content.roots.isEmpty)
        let choose = try #require(finish)
        choose(folder)
        await controller.storageAddition?.value
        #expect(monitoring.content.roots.map(\.path) == [folder.path])

        monitoring.refresh()
        await storage.waitForScan()
        let old = UsageAction.removeFolder(monitoring.content.target(folder))
        let reveal = UsageAction.revealFolder(monitoring.content.target(folder, reading: true))
        let rowTargets = Array(controller.keyRows().prefix(5))
        #expect(rowTargets == [.navigationBack(.macResources), .usage(.storage), .usage(reveal),
                               .usage(old), .usage(.setMonitoring(false))])
        #expect(Set(controller.keyRows()).count == controller.keyRows().count)

        var revealed: [URL] = []
        controller.revealInFinder = { revealed.append($0) }
        ui.targets = [target(reveal), target(.checkNow)]
        ui.hovered = .usage(.checkNow)
        ui.keyHighlighted = true
        scanTime = scanTime.addingTimeInterval(30)
        controller.handle(.activate)
        #expect(monitoring.content.scanning)
        #expect(ui.hovered == .usage(.checkNow))
        controller.handle(.activate)
        ui.hovered = .usage(reveal)
        await storage.waitForScan()
        let newReveal = UsageAction.revealFolder(monitoring.content.target(folder, reading: true))
        try #require(reveal != newReveal)
        controller.reconcileUsageSelection()
        #expect(ui.hovered == .usage(reveal))
        controller.handle(.activate)
        #expect(revealed.isEmpty)
        ui.targets = [target(newReveal)]
        ui.keyHighlighted = false
        controller.reconcileUsageSelection()
        #expect(ui.hovered == .usage(reveal))
        ui.keyHighlighted = true
        controller.reconcileUsageSelection()
        #expect(ui.hovered == .usage(newReveal))
        controller.perform(.usage(reveal))
        #expect(revealed.isEmpty)
        controller.handle(.activate)
        await controller.storageReveal?.value
        #expect(revealed.map(\.path) == [folder.path])

        ui.targets = [target(old)]
        controller.perform(.usage(old))
        #expect(monitoring.content.roots.isEmpty)
        ui.targets = [target(.chooseFolder)]
        controller.perform(.usage(.chooseFolder))
        let chooseAgain = try #require(finish)
        chooseAgain(folder)
        await controller.storageAddition?.value
        ui.targets = [target(old), target(.setMonitoring(false))]
        controller.perform(.usage(old))
        #expect(monitoring.content.roots.map(\.path) == [folder.path])

        let disable = IslandTarget.usage(.setMonitoring(false))
        let rows = controller.keyRows()
        let disableIndex = try #require(rows.firstIndex(of: disable))
        ui.hovered = rows[disableIndex - 1]
        controller.handle(.tab(1))
        try #require(ui.keyHighlighted && ui.hovered == disable)
        ui.scrollRegions[.subMode] = CGRect(x: 0, y: 100, width: 250, height: 100)
        controller.key(keyCode: 121, characters: nil) // Page Down
        #expect(ui.usagePageScroll?.direction == 1)
        ui.targets = [TargetFrame(target: disable, rect: box.offsetBy(dx: 0, dy: -100))]
        controller.handle(.activate)
        #expect(monitoring.content.enabled)
        controller.handle(.space)
        #expect(monitoring.content.enabled && monitoring.content.roots.map(\.path) == [folder.path])

        controller.key(keyCode: 116, characters: nil) // Page Up
        #expect(ui.usagePageScroll?.direction == -1)
        ui.targets = [target(.setMonitoring(false))]
        controller.handle(.activate)
        #expect(!monitoring.content.enabled && monitoring.content.roots.isEmpty)
        #expect(monitoring.concern(now: at(60)) == nil)
    }

    @Test func storageShowMoreMovesKeyboardSelectionAndRejectsStaleActions() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("bellhop-storage-more-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("Home", isDirectory: true)
        let folder = home.appendingPathComponent("Work", isDirectory: true)
        let children = (1...5).map { folder.appendingPathComponent("Folder \($0)", isDirectory: true) }
        for child in children {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        }
        var scanTime = at(60)
        let storage = StorageWatch(support: directory, home: home, dependencies: .init(
            now: { scanTime }, eligible: { false }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: home.appendingPathComponent("Library/Caches", isDirectory: true))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await monitoring.add(folder)
        try #require(monitoring.content.roots == [folder], Comment(rawValue: monitoring.content.issue ?? ""))
        monitoring.refresh()
        await storage.waitForScan()
        try #require(monitoring.content.report?.rows.count == 6, Comment(rawValue: monitoring.content.issue ?? ""))

        let controller = makeController(support: directory, usageMonitoring: monitoring)
        let ui = controller.ui
        let box = CGRect(x: 15, y: 120, width: 210, height: 28)
        func frame(_ target: IslandTarget) -> TargetFrame { TargetFrame(target: target, rect: box) }
        func openStorage() {
            ui.targets = [frame(.openMacResources)]
            controller.perform(.openMacResources)
            ui.targets = [frame(.usage(.storage))]
            controller.perform(.usage(.storage))
        }

        openStorage()
        let folderURL = try #require(children.last)
        let previous = IslandTarget.usage(.showMoreSubfolders(monitoring.content.target(folderURL, reading: true)))
        try #require(controller.keyRows().contains(previous))
        scanTime = scanTime.addingTimeInterval(30)
        monitoring.refresh()
        await storage.waitForScan()
        ui.targets = [frame(previous)]
        controller.perform(previous)
        #expect(ui.usageSubfolderLimit == 4)

        let folderTarget = monitoring.content.target(folderURL, reading: true)
        let more = IslandTarget.usage(.showMoreSubfolders(folderTarget))
        let reveal = IslandTarget.usage(.revealFolder(folderTarget))
        #expect(controller.keyRows().contains(more))
        #expect(!controller.keyRows().contains(reveal))
        ui.targets = [frame(more)]
        let order = controller.keyRows()
        let moreIndex = try #require(order.firstIndex(of: more))
        ui.hovered = order[moreIndex - 1]
        controller.handle(.tab(1))
        #expect(ui.hovered == more)
        controller.handle(.activate)
        #expect(ui.hovered == reveal)
        #expect(ui.scrollRequest?.target == reveal)
        #expect(controller.keyRows().contains(reveal))
        #expect(!controller.keyRows().contains(more))
        controller.perform(more)
        #expect(ui.usageSubfolderLimit == 8)

        controller.handle(.close)
        openStorage()
        #expect(controller.keyRows().contains(more))
        #expect(!controller.keyRows().contains(reveal))
    }

    @Test func storageGrowthReviewKeepsSortControlsVisibleOnAShortScreen() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("bellhop-storage-sort-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("Home", isDirectory: true)
        let roots = (1...8).map { home.appendingPathComponent("Work \($0)", isDirectory: true) }
        let growing = roots[0].appendingPathComponent("Previews", isDirectory: true)
        let largest = roots[1].appendingPathComponent("Archive", isDirectory: true)
        for folder in roots + [growing, largest] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var scanTime = at(60)
        let laterCheck = scanTime.addingTimeInterval(86_400)
        let grew: @MainActor @Sendable () -> Bool = { scanTime == laterCheck }
        let gib: Int64 = 1_024 * 1_024 * 1_024
        let storage = StorageWatch(support: directory, home: home, dependencies: .init(
            now: { scanTime }, eligible: { false }, scan: { roots in
                let grew = await grew()
                let result = StorageScanner().scan(roots)
                let rows = result.rows.map { reading in
                    let bytes = reading.directory.url == growing ? (grew ? 5 : 3) * gib : 12 * gib
                    return StorageMeasurement(directory: reading.directory, bytes: bytes)
                }
                return StorageScanResult(rows: rows, incomplete: result.incomplete)
            }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: home.appendingPathComponent("Library/Caches", isDirectory: true))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        for root in roots { await monitoring.add(root) }
        try #require(monitoring.content.roots.count == 8)
        monitoring.refresh()
        await storage.waitForScan()
        scanTime = laterCheck
        monitoring.refresh()
        await storage.waitForScan()
        let evidence = try #require(monitoring.content.growthEvidence(now: scanTime))
        try #require(evidence.url == growing)

        let controller = makeController(support: directory, usageMonitoring: monitoring)
        controller.wallClock = { laterCheck }
        controller.pointerLocation = { CGPoint(x: -5_000, y: -5_000) }
        let ui = controller.ui
        ui.notch = CGSize(width: 200, height: 37)
        ui.availableSettingsHeight = 215
        let opener = TargetFrame(target: .openMacResources, rect: CGRect(x: 14, y: 180, width: 400, height: 38))
        ui.targets = [opener]
        controller.perform(.openMacResources)
        try #require(ui.usageStorageSort == .growth)
        try #require(ui.usageStorageEvidence == evidence)

        let size = Metrics.bodySize(.expanded, ui, controller.store.ordered, [], now: scanTime)
        let host = NSHostingView(rootView: IslandView(store: controller.store, history: HistoryStore(preview: []),
                                                      ui: ui, referenceDate: scanTime, destinationTransition: .identity)
            .frame(width: size.width, height: size.height)
            .transaction { $0.disablesAnimations = true })
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        defer { withExtendedLifetime(window) {} }

        let sortBySize = IslandTarget.usage(.sortStorage(.size))
        let sortByGrowth = IslandTarget.usage(.sortStorage(.growth))
        let growthRow = IslandTarget.usage(.revealFolder(evidence))
        let largestRow = IslandTarget.usage(.revealFolder(monitoring.content.target(largest, reading: true)))
        func visibleFrame(_ target: IslandTarget) -> TargetFrame? {
            guard let region = ui.scrollRegions[.subMode] else { return nil }
            return ui.targets.first { $0.target == target && $0.scrollRegion == .subMode && region.intersects($0.rect) }
        }
        func waitForSortAndResults(_ row: IslandTarget) async throws {
            try await mainActorWait {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                return visibleFrame(sortBySize) != nil && visibleFrame(sortByGrowth) != nil && visibleFrame(row) != nil
            }
        }

        try await waitForSortAndResults(growthRow)
        let control = try #require(visibleFrame(sortBySize))
        let point = CGPoint(x: control.rect.midX, y: control.rect.midY)
        try #require(controller.hit(point) == sortBySize)
        controller.perform(sortBySize)
        try #require(ui.usageStorageSort == .size)
        try await waitForSortAndResults(largestRow)
        #expect(controller.hit(point) == sortBySize)
        #expect(Array(controller.keyRows().prefix(5)) == [
            .navigationBack(.macResources), .usage(.storage), sortBySize, sortByGrowth, largestRow,
        ])

        for _ in 0..<4 { controller.handle(.tab(1)) }
        try #require(ui.keyHighlighted && ui.hovered == sortByGrowth)
        controller.handle(.activate)
        #expect(ui.usageStorageSort == .growth)
        try await waitForSortAndResults(growthRow)
        #expect(ui.keyHighlighted && ui.hovered == sortByGrowth)

        controller.handle(.close)
        ui.usageConcernFixture = .resource(.disk(freeBytes: gib))
        ui.targets = [opener]
        controller.perform(.openMacResources)
        #expect(ui.usageStorageSort == .size)
        #expect(ui.usageStorageEvidence == nil)
        #expect(controller.keyRows().firstIndex(of: sortBySize) == 18)
    }

    @Test func liveUsageFooterRoutesClicksAndKeysAndHidesDetailsAfterRevocation() async throws {
        var now = at(60)
        var uptime = 10.0
        let support = soundTempDir("navigation-costs")
        defer { try? FileManager.default.removeItem(at: support) }
        let controller = makeController(support: support, usageClock: { now }, uptime: { uptime })
        let ui = controller.ui
        let usage = controller.taskUsage
        controller.wallClock = { now }
        controller.pointerLocation = { CGPoint(x: -5000, y: -5000) }
        ui.usageConcernFixture = .resource(.disk(freeBytes: 1_000))
        usage.showCodex = false
        try #require(usage.setShowClaudeCost(true))
        now = at(61)
        for index in 1...24 {
            let id = String(format: "00000000-0000-0000-0000-%012d", index)
            controller.store.ingest(agentEnvelope("SessionStart", session: id, ts: 1), replay: true)
            usage.receive(["kind": "usage", "agent": "claude", "session_id": id,
                           "total_cost_usd": 0.0, "ts": now.timeIntervalSince1970])
        }
        try #require(usage.sessionCostSummary(for: controller.store.ordered)?.subtotal?.usd == 0)
        #expect(usage.stripLines(now: now).isEmpty)
        controller.buildWindow()
        let panel = try #require(controller.islandPanel)
        panel.ordersFront = false
        panel.keyAllowed = true
        let host = try #require(panel.contentView)
        #expect(ui.destination == .glance)
        controller.key(keyCode: 121, characters: nil) // Page Down
        #expect(ui.usagePageScroll == nil)

        func waitFor(_ target: IslandTarget) async throws {
            try await mainActorWait {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                return ui.targets.contains { $0.target == target && !$0.rect.isEmpty }
            }
        }

        try await waitFor(.openUsage)
        try await waitFor(.openMacResources)
        let footer = try #require(ui.targets.first { $0.target == .openUsage })
        let mac = try #require(ui.targets.first { $0.target == .openMacResources })
        #expect(!footer.rect.intersects(mac.rect))
        #expect(controller.hit(CGPoint(x: mac.rect.midX, y: mac.rect.midY)) == .openMacResources)
        #expect(controller.keyRows().suffix(2).elementsEqual([.openUsage, .openMacResources]))
        let centre = CGPoint(x: footer.rect.midX, y: footer.rect.midY)
        #expect(controller.hit(centre) == .openUsage)
        let location = host.convert(CGPoint(x: centre.x, y: host.isFlipped ? centre.y : host.bounds.height - centre.y), to: nil)
        uptime += Motion.rowClickGuard + 1
        controller.click(inWindow: location, timestamp: uptime, clickCount: 1)
        try #require(ui.destination == .usage)
        #expect(!ui.usageStorageExpanded)
        #expect(ui.usageStorageConcern == nil)

        try await waitFor(.usageCostDetails)
        controller.key(keyCode: 48, characters: "\t")
        #expect(ui.hovered == .navigationBack(.usage))
        controller.key(keyCode: 48, characters: "\t")
        #expect(ui.hovered == .usageCostDetails)
        controller.key(keyCode: 36, characters: "\r")
        #expect(ui.usageCostDetailsExpanded)
        try await verifyUsagePageScrolling(controller, host: host)
        controller.key(keyCode: 53, characters: "\u{1b}")
        try #require(ui.destination == .glance)
        #expect(ui.hovered == .openUsage && ui.keyHighlighted)

        try await waitFor(.openUsage)
        try await waitFor(.openMacResources)
        controller.key(keyCode: 48, characters: "\t")
        #expect(ui.hovered == .openMacResources)
        controller.key(keyCode: 36, characters: "\r")
        try #require(ui.destination == .macResources)
        #expect(ui.usageStorageExpanded)
        #expect(!controller.keyRows().contains(.usageCostDetails))
        controller.key(keyCode: 53, characters: "\u{1b}")
        try #require(ui.destination == .glance)
        #expect(ui.hovered == .openMacResources && ui.keyHighlighted)
        #expect(ui.navigationFocus?.focus == .target(.openMacResources))

        try await waitFor(.openUsage)
        controller.key(keyCode: 48, characters: "\t", modifiers: .shift)
        #expect(ui.hovered == .openUsage)
        controller.key(keyCode: 36, characters: "\r")
        try #require(ui.destination == .usage)
        try await waitFor(.usageCostDetails)
        controller.perform(.usageCostDetails)
        try #require(ui.usageCostDetailsExpanded)
        let directory = support.appendingPathComponent("usage", isDirectory: true)
        try #require(UsageConsent.claudeCost.setEnabled(false, in: directory))
        // The old vnode has to invalidate the mounted view even if another marker appears first.
        try #require(UsageConsent.claudeCost.setEnabled(true, in: directory))
        try await mainActorWait {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return !ui.targets.contains { $0.target == .usageCostDetails }
        }
        #expect(usage.showClaudeCost)
        #expect(usage.sessionCostSummary(for: controller.store.ordered)?.contributions.isEmpty == true)
        #expect(!controller.keyRows().contains(.usageCostDetails))
        controller.perform(.usageCostDetails)
        #expect(ui.usageCostDetailsExpanded)
        try #require(UsageConsent.claudeCost.setEnabled(false, in: directory))
        try await mainActorWait { !usage.showClaudeCost }
        #expect(usage.sessionCostSummary(for: controller.store.ordered) == nil)
        controller.handle(.close)
        #expect(ui.destination == .glance)
        let focus: IslandFocus = UsageStrip.showsPlan(usage, now: now) ? .target(.openUsage) : .heading
        #expect(ui.navigationFocus?.focus == focus)
    }

    @Test func externalConsentRevocationUpdatesAnOpenSettingsPage() async throws {
        let support = soundTempDir("settings-cost-revocation")
        defer { try? FileManager.default.removeItem(at: support) }
        let controller = makeController(support: support)
        try #require(controller.taskUsage.setShowClaudeCost(true))
        controller.perform(.settings(.open))
        try #require(controller.ui.settingsOpen)
        let model = try #require(controller.settingsModel)
        try #require(model.systemState.showClaudeCost)
        try #require(UsageConsent.claudeCost.setEnabled(false, in: support.appendingPathComponent("usage", isDirectory: true)))
        try await mainActorWait { !model.systemState.showClaudeCost }
        #expect(controller.ui.settingsOpen)
    }

    private func verifyUsagePageScrolling(_ controller: IslandController, host: NSView) async throws {
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > scroll.documentVisibleRect.height * 2 { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        try await mainActorWait {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return scrollView(in: host) != nil
        }
        let scroll = try #require(scrollView(in: host))
        let document = try #require(scroll.documentView)
        func atBottom() -> Bool {
            let visible = scroll.documentVisibleRect
            return document.isFlipped ? visible.maxY >= document.bounds.maxY - 1 : visible.minY <= document.bounds.minY + 1
        }
        let pages = Int(ceil(document.bounds.height / max(1, scroll.documentVisibleRect.height - 24))) + 1
        for _ in 0..<pages where !atBottom() {
            let before = scroll.documentVisibleRect
            controller.key(keyCode: 121, characters: nil) // Page Down
            try await mainActorWait { scroll.documentVisibleRect != before }
        }
        #expect(atBottom())
        let bottomY = scroll.documentVisibleRect.minY
        controller.key(keyCode: 116, characters: nil) // Page Up
        try await mainActorWait {
            let y = scroll.documentVisibleRect.minY
            let movedUp = document.isFlipped ? bottomY - y : y - bottomY
            return movedUp > 1 && !atBottom()
        }
        #expect(!atBottom())
        let request = controller.ui.usagePageScroll
        let viewport = scroll.documentVisibleRect
        controller.key(keyCode: 121, characters: nil, modifiers: .shift) // Shift-Page Down
        #expect(controller.ui.usagePageScroll == request)
        #expect(scroll.documentVisibleRect == viewport)
    }

    @Test func planViewportFitsVisibleProvidersAndRespectsTheShortScreenCap() {
        let directory = soundTempDir("usage-viewport")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ui = IslandUI()
        ui.navigation = IslandNavigation(destination: .usage)
        let now = at(60)
        let heights: [(count: Int, height: CGFloat)] = [(0, 100), (1, 140), (2, 200), (3, 270)]

        for (count, height) in heights {
            ui.taskUsage = TaskUsage(codexRoot: directory, support: directory,
                                     claudeStatus: count >= 2 ? .installed : .absent,
                                     agyStatus: count >= 3 ? .custom : .absent, showCodex: count >= 1)
            ui.usageCostDetailsExpanded = false
            ui.availableSettingsHeight = .infinity
            #expect(Metrics.usageDetailHeight(ui, now: now) == height)

            ui.availableSettingsHeight = 96 + Metrics.footer
            #expect(Metrics.usageDetailHeight(ui, now: now) == 96)
        }

        ui.usageCostDetailsExpanded = true
        #expect(Metrics.usageDetailHeight(ui, now: now) == 96)
        ui.availableSettingsHeight = .infinity
        #expect(Metrics.usageDetailHeight(ui, now: now) == Metrics.usagePageHeight)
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

    private func makeController(support: URL? = nil, usageClock: @escaping () -> Date = Date.init,
                                uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                usageMonitoring: MacUsageMonitoring? = nil) -> IslandController {
        _ = TestEnv.support
        let directory = support ?? soundTempDir("island-navigation")
        let usage = TaskUsage(codexRoot: directory, support: directory, hook: directory.appendingPathComponent("unused"),
                              clock: usageClock)
        let controller = IslandController(store: Snapshot.demoStore(), history: HistoryStore(preview: []),
                                          codexHooks: fakeCodexHooks(), taskUsage: usage, usageMonitoring: usageMonitoring)
        controller.uptime = uptime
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
