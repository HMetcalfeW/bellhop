import AppKit
import Foundation
import Testing
@testable import Bellhop

private final class FakeStatusItem: StatusItemPresenting {
    var anchorFrame: CGRect?
    var contents: [StatusItemContent] = []
    var menus = 0
    var highlights: [Bool] = []
    var removed = false
    func update(_ content: StatusItemContent) { contents.append(content) }
    func setHighlighted(_ on: Bool) { highlights.append(on) }
    func popUp(_ menu: NSMenu) { menus += 1 }
    func remove() { removed = true }
}

/// What the menu bar item shows, and the island's behaviour on a display that has no notch: the
/// item appears and goes with the display, a click opens the panel under it, and nothing hovers open.
@MainActor @Suite(.serialized) struct StatusItemTests {
    private let plain = DisplayGeometryTests.plainLaptop
    private let notched = DisplayGeometryTests.notchLaptop
    /// An item near the right end of the plain laptop's menu bar.
    private let itemFrame = CGRect(x: 1300, y: 876, width: 40, height: 24)

    private final class HeadlessPanel: IslandPanel {
        var reportedKey = false
        var ordering: [Ordering] = []
        override var isKeyWindow: Bool { reportedKey }
        override func makeKey() {}
        override func orderFrontRegardless() { ordering.append(.front) }
        override func orderOut(_ sender: Any?) {
            ordering.append(.out)
            reportedKey = false
        }
    }

    @MainActor private final class Rig {
        let c: IslandController
        var items: [FakeStatusItem] = []
        var displays: [DisplayInfo]
        var anchor: CGRect?
        var hides: [DispatchWorkItem] = []
        var panel: IslandPanel { c.islandPanel! }

        init(displays: [DisplayInfo], anchor: CGRect? = nil, panel: IslandPanel? = nil) {
            _ = TestEnv.support
            self.displays = displays
            self.anchor = anchor
            let dir = soundTempDir("status-item")
            let usage = TaskUsage(codexRoot: dir, support: dir, hook: dir.appendingPathComponent("unused-hook"))
            c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: usage)
            c.scheduleClose = { _, _ in }
            c.scheduleHide = { [unowned self] _, work in self.hides.append(work) }
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            c.ui.taskUsage = usage
            c.ui.newTaskModel = c.newTaskModel
            c.layoutScreens = { [unowned self] in self.displays }
            c.makeStatusItem = { [unowned self] _ in
                let item = FakeStatusItem()
                item.anchorFrame = self.anchor
                self.items.append(item)
                return item
            }
            c.buildWindow(using: panel)
            c.islandPanel?.ordersFront = false
            c.showsStatusItem = true
            c.screensChanged()
        }

        func changeScreens(_ new: [DisplayInfo]) {
            displays = new
            c.screensChanged()
        }
    }

    // MARK: Content

    @Test func withNoSessionsTheItemIsIdle() {
        let content = StatusItemContent.make([], now: at(0))
        #expect(content.isIdle)
        #expect(content.tooltip == "Bellhop")
    }

    @Test func aSessionThatNeedsYouShowsItsDotAndCount() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "a", ts: 1))
        store.ingest(envelope("PermissionRequest", session: "a", ts: 2, extra: ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        store.ingest(envelope("SessionStart", session: "b", ts: 1))
        store.ingest(envelope("UserPromptSubmit", session: "b", ts: 2, extra: ["prompt": "go"]))
        let content = StatusItemContent.make(store.ordered, now: Date())
        #expect(!content.isIdle)
        #expect(content.dots == [.attention, .working])
        #expect(content.count == RowText.WingCount(count: 1, phase: .attention, pulses: true))
        #expect(content.tooltip == "Bellhop: 1 needs you")
    }

    @Test func aQuietListIsIdleLikeTheCollapsedIsland() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "a", ts: 1))
        #expect(StatusItemContent.make(store.ordered, now: Date().addingTimeInterval(2 * Motion.quietAge)).isIdle)
    }

    @Test func theIdleImageIsATemplateAndTheLiveImageCarriesItsColours() {
        let idle = StatusItemImage.make(StatusItemContent())
        #expect(idle.isTemplate)
        let live = StatusItemContent(dots: [.attention, .working], count: .init(count: 1, phase: .attention, pulses: true))
        let image = StatusItemImage.make(live)
        #expect(!image.isTemplate)
        #expect(image.size.width == StatusItemImage.liveWidth(live))
        #expect(image.size.height == StatusItemImage.height)
    }

    @Test func theLiveItemIsCompactAndGrowsWithItsContent() {
        let one = StatusItemContent(dots: [.working], count: .init(count: 1, phase: .working, pulses: false))
        let four = StatusItemContent(dots: [.attention, .yourTurn, .working, .working],
                                     count: .init(count: 12, phase: .attention, pulses: true))
        #expect(StatusItemImage.liveWidth(four) > StatusItemImage.liveWidth(one))
        #expect(StatusItemImage.liveWidth(four) < 90, "a menu bar item, not a banner")
    }

    @Test func anIdleOrQuietOfferUsesATemplateWithoutAFalseSessionCount() {
        let seen = at(0)
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "quiet", ts: 1))
        let offer = UpdateOffer(version: "10.10.10")
        let now = seen.addingTimeInterval(2 * Motion.quietAge + 1)
        for sessions in [[], store.ordered] {
            let content = StatusItemContent.make(sessions, now: now, pendingUpdate: offer)
            #expect(content.isIdle && content.dots.isEmpty && content.count == nil)
            #expect(content.pendingVersion == "10.10.10")
            #expect(content.tooltip == "Bellhop: Update 10.10.10 available")
            #expect(StatusItemImage.make(content).isTemplate)
        }
    }

    @Test func anIdleUpdateKeepsTheBellAndAddsATemplateMark() throws {
        let idle = StatusItemImage.make(StatusItemContent())
        let update = StatusItemImage.make(StatusItemContent(pendingVersion: "0.3.1"))
        #expect(idle.isTemplate && update.isTemplate)
        #expect(update.size.width > idle.size.width)
        let pixels = try statusPixels(update, appearance: .aqua)
        let bellEnd = Int(idle.size.width / update.size.width * CGFloat(pixels.pixelsWide))
        #expect(pixelColors(pixels, in: 0..<bellEnd).contains { $0.alphaComponent > 0.5 })
        #expect(pixelColors(pixels, in: bellEnd..<pixels.pixelsWide).contains { $0.alphaComponent > 0.5 })
    }

    @Test func theBusyUpdateMarkAdaptsWhenTheSameImageIsDrawnInLightAndDark() throws {
        let image = StatusItemImage.make(StatusItemContent(dots: [.working], pendingVersion: "0.3.1"))
        let light = try statusPixels(image, appearance: .aqua)
        let dark = try statusPixels(image, appearance: .darkAqua)
        func markLuminance(_ pixels: NSBitmapImageRep) throws -> CGFloat {
            let start = Int((image.size.width - 18) / image.size.width * CGFloat(pixels.pixelsWide))
            let values = pixelColors(pixels, in: start..<pixels.pixelsWide)
                .filter { $0.alphaComponent > 0.5 }.map(\.redComponent)
            return try #require(values.max())
        }
        #expect(try markLuminance(light) < 0.4)
        #expect(try markLuminance(dark) > 0.6)
    }

    private func statusPixels(_ image: NSImage, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        let appearance = try #require(NSAppearance(named: appearance))
        var imageRect = CGRect(origin: .zero, size: image.size)
        var pixels: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            pixels = image.cgImage(forProposedRect: &imageRect, context: nil, hints: nil)
        }
        return try NSBitmapImageRep(cgImage: #require(pixels))
    }

    private func pixelColors(_ image: NSBitmapImageRep, in columns: Range<Int>) -> [NSColor] {
        columns.flatMap { x in
            (0..<image.pixelsHigh).compactMap { y in image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
        }
    }

    @Test func anOfferGrowsTheBusyItemWithoutReplacingSessionOrSignalContent() {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", session: "working", ts: 1))
        store.ingest(envelope("UserPromptSubmit", session: "working", ts: 2, extra: ["prompt": "go"]))
        let now = Date()
        let busy = StatusItemContent.make(store.ordered, now: now, signalCount: 2)
        let offer = UpdateOffer(version: "0.3.1")
        let updating = StatusItemContent.make(store.ordered, now: now, signalCount: 2, pendingUpdate: offer)
        #expect(updating.dots == busy.dots && updating.count == busy.count && updating.signalCount == busy.signalCount)
        #expect(updating.tooltip == busy.tooltip + " · Update 0.3.1 available")
        let image = StatusItemImage.make(updating)
        #expect(!image.isTemplate && image.size.width == StatusItemImage.liveWidth(updating))
        #expect(image.size.width > StatusItemImage.liveWidth(busy))
    }

    @Test func aWorkerPermissionWithALiveCardIsNotCalledPendingInTheMenuBar() async {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        ingestPendingReview(rig.c.store, "review", ts: Date().timeIntervalSince(t0))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(rig.items.first?.contents.last?.tooltip == "Bellhop: 1 pending")

        let card = workerReviewCard("review")
        rig.c.approvals = LocalApprovals(requests: { [card] })
        rig.c.approvalsChanged()
        #expect(rig.items.first?.contents.last?.tooltip == "Bellhop: 1 needs you")
        #expect(rig.items.first?.contents.last?.dots == [.attention])
    }

    // MARK: Presentation follows the screens

    @Test func aNotchDisplayAddsNoMenuBarItem() {
        let rig = Rig(displays: [notched])
        #expect(rig.c.presentation == .notch)
        #expect(rig.items.isEmpty && rig.c.statusItem == nil)
        #expect(rig.c.ui.hasNotch)
    }

    @Test func aDisplayWithoutANotchAddsOneMenuBarItem() {
        let rig = Rig(displays: [plain])
        #expect(rig.c.presentation == .statusItem)
        #expect(rig.items.count == 1)
        #expect(!rig.c.ui.hasNotch)
        #expect(rig.c.ui.notch == CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight))
        rig.c.screensChanged()
        #expect(rig.items.count == 1, "a second layout does not add a second item")
    }

    @Test func aTestControllerNeverAddsAnItemUnlessAskedTo() {
        _ = TestEnv.support
        let c = IslandController(store: SessionStore(), history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                 taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        var made = 0
        c.layoutScreens = { [self.plain] }
        c.makeStatusItem = { _ in made += 1; return FakeStatusItem() }
        c.buildWindow()
        #expect(c.presentation == .statusItem)
        #expect(made == 0 && c.statusItem == nil)
    }

    @Test func closingTheLidSwitchesToTheMenuBarItemAndOpeningItSwitchesBack() {
        let rig = Rig(displays: [notched, DisplayGeometryTests.external])
        #expect(rig.c.presentation == .notch)
        rig.changeScreens([DisplayGeometryTests.external])
        #expect(rig.c.presentation == .statusItem)
        #expect(rig.items.count == 1 && !rig.items[0].removed)
        rig.changeScreens([notched, DisplayGeometryTests.external])
        #expect(rig.c.presentation == .notch)
        #expect(rig.items[0].removed && rig.c.statusItem == nil)
        #expect(rig.c.ui.notch == CGSize(width: 200, height: 37))
    }

    @Test func pluggingInAMonitorKeepsTheNotchIslandOnTheLaptop() {
        let rig = Rig(displays: [notched])
        rig.changeScreens([notched, DisplayGeometryTests.external])
        #expect(rig.c.presentation == .notch && rig.items.isEmpty)
    }

    @Test func unpluggingTheNotchPanelWithAMirroredMonitorUsesTheItem() {
        let rig = Rig(displays: [notched])
        rig.changeScreens([DisplayGeometryTests.mirroredNotchPanel])
        #expect(rig.c.presentation == .statusItem && rig.items.count == 1)
    }

    @Test func zeroDisplaysKeepThePresentationAndTheItem() {
        let rig = Rig(displays: [plain])
        rig.changeScreens([])
        #expect(rig.c.presentation == .statusItem)
        #expect(rig.items.count == 1 && !rig.items[0].removed)
    }

    // MARK: Click, anchoring and peeks

    @Test func aClickOpensThePanelUnderTheItemAndAnotherClosesIt() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        #expect(rig.c.ui.mode == .collapsed)
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.c.ui.mode == .expanded)
        #expect(rig.panel.frame.maxY == itemFrame.minY, "the top is the menu bar's bottom edge")
        #expect(rig.panel.keyAllowed, "a click opens the island for the keyboard, as today")
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.c.ui.mode == .collapsed)
    }

    @Test func openingFromTheMenuBarKeepsNoticesBeforeCodexTreeTargets() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        let controller = rig.c
        controller.store.ingest(agentEnvelope("SessionStart", session: "root", agent: "codex", ts: 1))
        controller.store.ingest(agentEnvelope("SubagentStart", session: "root", agent: "codex", ts: 2,
                                             extra: ["agent_id": "worker"]))
        controller.raiseNotice(.restartAfterUpdate, announce: false)
        controller.statusItemClicked(secondary: false)

        let notice = IslandTarget.notice(.restart)
        let summary = IslandTarget.agentTree("root")
        let worker = IslandTarget.agentNode(session: "root", agent: "worker")
        #expect(controller.keyRows() == [notice, .jump("root"), summary, .openUsage, .openMacResources])
        controller.perform(summary)
        #expect(controller.keyRows() == [notice, .jump("root"), summary, worker, .openUsage, .openMacResources])
        controller.clearNotice(.restartAfterUpdate)
        #expect(controller.keyRows() == [.jump("root"), summary, worker, .openUsage, .openMacResources])
        #expect(controller.ui.mode == .expanded)
    }

    @Test func thePanelIsClampedAtTheRightEdgeOfTheScreen() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.statusItemClicked(secondary: false)
        let half = (Metrics.expandedWidth + 2 * Metrics.ear(.expanded)) / 2
        #expect(rig.panel.frame.midX + half == plain.frame.maxX - DisplayGeometry.edgeMargin)
    }

    @Test func aMidScreenItemCentresThePanelOnIt() {
        let anchor = CGRect(x: 600, y: 876, width: 40, height: 24)
        let rig = Rig(displays: [plain], anchor: anchor)
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.panel.frame.midX == anchor.midX)
    }

    @Test func withoutAnItemFrameThePanelFallsBackToTheCentreUnderTheMenuBar() {
        let rig = Rig(displays: [plain], anchor: nil)
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.panel.frame.midX == plain.frame.midX)
        #expect(rig.panel.frame.maxY == 876)
    }

    @Test func escapeClosesThePanelAsToday() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.statusItemClicked(secondary: false)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(rig.c.ui.mode == .collapsed)
    }

    @Test func aPeekDropsDownUnderTheItem() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.store.ingest(envelope("SessionStart", session: "q", ts: 1))
        rig.c.store.ingest(envelope("PermissionRequest", session: "q", ts: 2,
                                    extra: ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        rig.c.ui.peekID = "q"
        rig.c.set(.peek, opener: .peek)
        #expect(rig.c.ui.mode == .peek)
        #expect(rig.panel.frame.maxY == itemFrame.minY)
        #expect(!rig.panel.keyAllowed, "a peek never takes the keyboard")
    }

    @Test func closingKeepsThePanelUpForTheAnimationAndTheHideTakesItDown() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.panel.keyAllowed)
        rig.hides.removeAll()
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.c.ui.mode == .collapsed && !rig.panel.keyAllowed, "key goes back to the active app")
        #expect(rig.panel.lastOrdering == .front, "not ordered out under the close animation")
        let hide = rig.hides.last
        #expect(hide != nil)
        hide?.perform()
        #expect(rig.panel.lastOrdering == .out)
    }

    @Test(arguments: [false, true])
    func closingTheNotchOnlyCyclesPanelOrderingToHandBackKey(stillKey: Bool) throws {
        let panel = HeadlessPanel(frame: CGRect(x: 0, y: 0, width: 200, height: 32))
        let rig = Rig(displays: [notched], panel: panel)
        rig.c.set(.expanded, opener: .click)
        panel.reportedKey = stillKey
        if stillKey { rig.c.panelBecameKey() } else { rig.c.panelResignedKey() }
        try #require(panel.keyAllowed && panel.ordering.isEmpty)

        rig.c.set(.collapsed)
        #expect(rig.c.ui.mode == .collapsed && !panel.keyAllowed && !panel.isKeyWindow)
        #expect(panel.ordering == (stillKey ? [.out, .front] : []))

        rig.c.hotKeyPressed()
        #expect(rig.c.ui.mode == .expanded && panel.keyAllowed)
    }

    @Test func escapeAlsoKeepsThePanelUpUntilTheHide() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.statusItemClicked(secondary: false)
        rig.c.key(keyCode: KeyPolicy.escape, characters: nil)
        #expect(rig.panel.lastOrdering == .front)
        rig.hides.last?.perform()
        #expect(rig.panel.lastOrdering == .out)
    }

    @Test func aHideThatArrivesAfterTheIslandReopenedDoesNothing() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.statusItemClicked(secondary: false)
        rig.c.statusItemClicked(secondary: false)
        let stale = rig.hides.last
        rig.c.statusItemClicked(secondary: false)
        stale?.perform()
        #expect(rig.panel.lastOrdering == .front, "the reopened panel stays")
    }

    @Test func theItemIsHighlightedWhileThePanelIsOpenAndNotAfter() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        let item = rig.items[0]
        #expect(item.highlights.last != true)
        rig.c.statusItemClicked(secondary: false)
        #expect(item.highlights.last == true)
        rig.c.statusItemClicked(secondary: false)
        #expect(item.highlights.last == false)
    }

    @Test func aPeekHighlightsTheItemAndTheCollapseClearsIt() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.store.ingest(envelope("SessionStart", session: "q", ts: 1))
        rig.c.store.ingest(envelope("PermissionRequest", session: "q", ts: 2,
                                    extra: ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        rig.c.ui.peekID = "q"
        rig.c.set(.peek, opener: .peek)
        #expect(rig.items[0].highlights.last == true)
        rig.c.set(.collapsed)
        #expect(rig.items[0].highlights.last == false)
    }

    @Test func aPeekNearTheRightEdgeIsClampedByItsOwnWidth() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        rig.c.store.ingest(envelope("SessionStart", session: "q", ts: 1))
        rig.c.store.ingest(envelope("PermissionRequest", session: "q", ts: 2,
                                    extra: ["tool_name": "Bash", "tool_input": ["command": "ls"]]))
        rig.c.ui.peekID = "q"
        rig.c.set(.peek, opener: .peek)
        let peekHalf = (Metrics.peekWidth + 2 * Metrics.ear(.peek)) / 2
        #expect(rig.panel.frame.midX + peekHalf == plain.frame.maxX - DisplayGeometry.edgeMargin)
        rig.c.set(.expanded, opener: .click)
        let expandedHalf = (Metrics.expandedWidth + 2 * Metrics.ear(.expanded)) / 2
        #expect(rig.panel.frame.midX + expandedHalf == plain.frame.maxX - DisplayGeometry.edgeMargin)
    }

    @Test func aRightClickShowsTheMenuNotThePanel() {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        var shown = 0
        rig.c.presentSettingsMenu = { _ in shown += 1 }
        rig.c.statusItemClicked(secondary: true)
        #expect(shown == 1 && rig.c.ui.mode == .collapsed)
    }

    @Test func theItemFollowsTheSessions() async {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        let before = rig.items[0].contents.count
        rig.c.store.ingest(envelope("SessionStart", session: "z", ts: 1))
        rig.c.store.ingest(envelope("UserPromptSubmit", session: "z", ts: 2, extra: ["prompt": "go"]))
        // The observation hops to the main queue; wait on the item's update, not on the clock.
        for _ in 0..<200 where rig.items[0].contents.count == before { await Task.yield() }
        #expect(rig.items[0].contents.last?.dots == [.working])
    }

    @Test func theItemTracksOfferReplacementConsentAndDetachmentWithoutSessionChanges() async throws {
        let rig = Rig(displays: [plain], anchor: itemFrame)
        let model = UpdateModel(engine: FakeUpdateEngine())
        rig.c.updates = model
        let item = rig.items[0]
        let replies = ReplyLog()
        model.found(version: "0.3.1", stage: .notDownloaded, reply: replies.reply)
        try await mainActorWait { item.contents.last?.pendingVersion == "0.3.1" }
        #expect(rig.c.ui.mode == .collapsed)
        let offerCount = item.contents.count
        model.found(version: "0.3.1", stage: .notDownloaded, reply: replies.reply)
        try await mainActorWait { item.contents.count > offerCount }
        #expect(item.contents.last?.pendingVersion == "0.3.1")
        rig.c.statusItemClicked(secondary: false)
        #expect(rig.c.ui.mode == .expanded && replies.answers.isEmpty)
        rig.c.perform(.notice(.update(try #require(model.phase.intent))))
        try await mainActorWait { item.contents.last?.pendingVersion == nil }
        #expect(replies.answers == [.install])
        model.sessionEnded()
        model.found(version: "0.3.2", stage: .downloaded, reply: replies.reply)
        try await mainActorWait { item.contents.last?.pendingVersion == "0.3.2" }
        rig.c.updates = nil
        #expect(item.contents.last?.pendingVersion == nil)
    }

    // MARK: No hover-open

    @Test func theNotchIslandHoversAndTheMenuBarModeDoesNot() {
        // Over the spot where the collapsed island would be on each display.
        let notch = Rig(displays: [notched])
        notch.c.pointerLocation = { NSPoint(x: 756, y: 975) }
        notch.c.refreshPointer()
        #expect(notch.c.ui.hovering, "the notch island sees the pointer on it")

        let bar = Rig(displays: [plain])
        bar.c.pointerLocation = { NSPoint(x: 720, y: 870) }
        bar.c.refreshPointer()
        #expect(!bar.c.ui.hovering, "the hidden panel has no body to hover")
        #expect(bar.c.ui.mode == .collapsed)
    }

    @Test(arguments: [true, false])
    func anOfferCannotStartHoverUntilThePointerMoves(sampleWhileStill: Bool) {
        let rig = Rig(displays: [notched])
        var point = NSPoint(x: 880, y: 970)
        rig.c.pointerLocation = { point }
        rig.c.refreshPointer()
        #expect(!rig.c.ui.hovering && !rig.c.hoverFuseArmed)

        let updater = UpdateModel(engine: FakeUpdateEngine())
        updater.found(version: "0.3.1", stage: .notDownloaded) { _ in }
        rig.c.updates = updater
        if sampleWhileStill {
            rig.c.refreshPointer()
            #expect(rig.c.ui.hovering, "the new wing can still receive a click")
            #expect(!rig.c.hoverFuseArmed)
            rig.c.refreshPointer()
            #expect(!rig.c.hoverFuseArmed)
        }
        point.x += 1
        rig.c.refreshPointer()
        #expect(rig.c.ui.mode == .collapsed && rig.c.hoverFuseArmed)
    }

    @Test func aStaleCollapsedFrameCannotTurnAnUpdateIntoAHover() async throws {
        let rig = Rig(displays: [notched])
        let sendFrame = try #require(rig.c.ui.onFrame)
        rig.c.ui.onFrame = nil  // The test controls the two reports that SwiftUI would send.
        func report(_ frame: CGSize) async {
            await withCheckedContinuation { continuation in
                sendFrame(frame, .collapsed)
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        rig.c.pointerLocation = { NSPoint(x: 880, y: 970) }
        rig.c.refreshPointer()
        let oldFrame = Metrics.frameSize(.collapsed, rig.c.ui, [], [])

        let updater = UpdateModel(engine: FakeUpdateEngine())
        updater.found(version: "0.3.1", stage: .notDownloaded) { _ in }
        rig.c.updates = updater
        rig.c.refreshPointer()
        #expect(rig.c.ui.hovering && !rig.c.hoverFuseArmed)

        await report(oldFrame)
        #expect(!rig.c.ui.hovering)
        await report(Metrics.frameSize(.collapsed, rig.c.ui, [], []))
        #expect(rig.c.ui.hovering && !rig.c.hoverFuseArmed)
    }

    @Test func anOfferLeavesAnOrdinaryNotchHoverRunning() {
        let rig = Rig(displays: [notched])
        var point = NSPoint(x: 880, y: 970)
        rig.c.pointerLocation = { point }
        rig.c.refreshPointer()
        #expect(!rig.c.hoverFuseArmed)
        point.x = 756
        rig.c.refreshPointer()
        #expect(rig.c.hoverFuseArmed)
        let updater = UpdateModel(engine: FakeUpdateEngine())
        updater.found(version: "0.3.1", stage: .notDownloaded) { _ in }
        rig.c.updates = updater
        rig.c.refreshPointer()
        #expect(rig.c.hoverFuseArmed)
    }

    @Test func anOpenPanelUnderTheItemStillSeesThePointer() {
        let anchor = CGRect(x: 600, y: 876, width: 40, height: 24)
        let rig = Rig(displays: [plain], anchor: anchor)
        rig.c.statusItemClicked(secondary: false)
        rig.c.pointerLocation = { NSPoint(x: anchor.midX, y: 860) }
        rig.c.refreshPointer()
        #expect(rig.c.ui.hovering)
    }
}
