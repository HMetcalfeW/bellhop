import AppKit
import Testing
@testable import Bellhop

@MainActor @Suite(.serialized)
struct IslandPrivacyTests {
    private static let project = "/tmp/fixture-private-project"
    private static let command = "printf fixture-private-command"

    private final class StatusItem: StatusItemPresenting {
        var anchorFrame: CGRect? = CGRect(x: 1180, y: 876, width: 45, height: 24)
        var content: StatusItemContent?
        var removed = false
        func update(_ content: StatusItemContent) { self.content = content }
        func setHighlighted(_ on: Bool) {}
        func popUp(_ menu: NSMenu) {}
        func remove() { removed = true }
    }

    @MainActor private final class Rig {
        let controller: IslandController
        let status = StatusItem()
        var displays = [DisplayGeometryTests.plainLaptop]
        var jumps: [String] = []
        var copied: [String] = []

        var store: SessionStore { controller.store }
        var ui: IslandUI { controller.ui }
        var panel: IslandPanel { controller.islandPanel! }

        init(defaults: UserDefaults? = nil) {
            _ = TestEnv.support
            controller = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                          history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage(), privacyDefaults: defaults)
            controller.approvalHooks = fakeApprovalHooks()
            controller.localApproval = fakeLocalApproval()
            controller.general = fakeGeneralControls()
            controller.runHooks = { _, _ in }
            controller.scheduleClose = { _, _ in }
            controller.scheduleHide = { _, _ in }
            controller.scheduleArm = { _, _ in }
            controller.pointerLocation = { CGPoint(x: -5000, y: -5000) }
            controller.layoutScreens = { [unowned self] in self.displays }
            controller.makeStatusItem = { [unowned self] _ in self.status }
            controller.runJump = { [weak self] session, done in self?.jumps.append(session.id); done(nil) }
            controller.copyText = { [weak self] text in self?.copied.append(text) }
            controller.ui.taskUsage = controller.taskUsage
            controller.ui.newTaskModel = controller.newTaskModel
            controller.buildWindow()
            panel.ordersFront = false
            controller.showsStatusItem = true
            controller.screensChanged()
            controller.connectStore()
        }

        func ask(session: String, at time: Double) {
            store.ingest(envelope("SessionStart", session: session, ts: time, cwd: project))
            store.ingest(envelope("PermissionRequest", session: session, ts: time + 1, cwd: project,
                                  extra: ["tool_name": "Bash", "tool_input": ["command": command]]))
        }

        func activate(_ title: String, in menu: NSMenu? = nil) throws {
            let menu = menu ?? controller.makeMenu()
            let index = try #require(menu.items.firstIndex { $0.title == title })
            menu.performActionForItem(at: index)
        }

        func layoutUntil(_ ready: () -> Bool) async throws {
            for _ in 0..<150 {
                if ready() { return }
                panel.contentView?.needsLayout = true
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(ready())
        }
    }

    @Test func defaultsAreOffAndOnlyThePreferenceSurvivesRelaunch() throws {
        let suite = "bellhop-privacy-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rig = Rig(defaults: defaults)
        #expect(rig.ui.privacy == .details)
        rig.ask(session: "a", at: 1)
        try rig.activate("Share Counts Only")
        #expect(defaults.persistentDomain(forName: suite)?.keys.sorted() == [IslandPrivacy.preferenceKey])
        let relaunched = Rig(defaults: defaults)
        #expect(relaunched.ui.privacy == .countsOnly && relaunched.ui.mode == .collapsed)
        #expect(relaunched.status.content?.privatePendingCount == 0)
        try relaunched.activate("Restore Details")
        #expect(relaunched.ui.privacy == .awaitingOpen)
        #expect(Rig(defaults: defaults).ui.privacy == .details)
    }

    @Test func statusAndContextMenuOnlyContainTheGenericLiveCount() async throws {
        let rig = Rig()
        rig.ask(session: "a", at: 1)
        try await rig.layoutUntil { rig.status.content?.count?.count == 1 }
        let stale = rig.controller.makeMenu(removing: "a")
        #expect(stale.item(withTitle: "Remove session") != nil)
        try rig.activate("Share Counts Only", in: stale)
        let menu = rig.controller.makeMenu(removing: "a")
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["1 pending session", "Restore Details"])
        #expect(menu.items.allSatisfy { $0.representedObject == nil && $0.keyEquivalent.isEmpty })
        #expect(rig.status.content?.tooltip == "Bellhop, 1 pending session")
        #expect(rig.status.content?.count == nil && rig.status.content?.dots.isEmpty == true)
        #expect(rig.status.content?.pendingVersion == nil && rig.status.content?.signalCount == 0)
        let content = try #require(rig.status.content)
        #expect(StatusItemImage.make(content).isTemplate)
        try rig.activate("Remove session", in: stale)
        #expect(rig.store.sessions["a"] != nil)

        rig.ask(session: "b", at: 3)
        try await rig.layoutUntil { rig.status.content?.privatePendingCount == 2 }
        #expect(rig.ui.mode == .collapsed && !rig.controller.peekFuseArmed)
        try rig.activate("Restore Details")
        rig.controller.statusItemClicked(secondary: false)
        try rig.activate("Remove session", in: stale)
        #expect(rig.store.sessions["a"] != nil)
        #expect(rig.status.content?.privatePendingCount == nil)
    }

    @Test func aMenuOpenDuringTheTransitionIsEmptied() throws {
        let rig = Rig()
        var presented: NSMenu?
        rig.controller.presentSettingsMenu = { menu in
            presented = menu
            if let index = menu.items.firstIndex(where: { $0.title == "Share Counts Only" }) {
                menu.performActionForItem(at: index)
            }
        }
        rig.controller.statusItemClicked(secondary: true)
        #expect(rig.ui.privacy == .countsOnly)
        #expect(try #require(presented).items.isEmpty)
    }

    @Test func editorAndHiddenTargetsLeaveTheHostWhileTheDraftSurvives() async throws {
        let rig = Rig()
        rig.ask(session: "a", at: 1)
        rig.controller.perform(.open)
        rig.controller.perform(.newTask(.open))
        rig.controller.newTaskModel.prompt = "fixture-private-draft"
        try await rig.layoutUntil { !rig.ui.nativeRegions.isEmpty }
        let editorHost = try #require(rig.panel.contentView)
        try rig.activate("Share Counts Only")
        #expect(editorHost.isHidden && rig.panel.contentView !== editorHost)
        #expect(!rig.ui.newTaskOpen && rig.ui.nativeRegions.isEmpty)
        #expect(rig.controller.newTaskModel.prompt == "fixture-private-draft")
        try await rig.layoutUntil { rig.ui.targets.contains { $0.target == .restoreIslandDetails } }
        #expect(Set(rig.ui.targets.map(\.target)) == [.restoreIslandDetails])
        rig.controller.perform(.newTask(.launch))
        rig.controller.perform(.jump("a"))
        rig.controller.jumpToNextWaitingSession()
        rig.controller.handle(.find)
        rig.controller.handle(.jumpIndex(0))
        rig.controller.handle(.activate)
        #expect(rig.jumps.isEmpty && !rig.ui.finderOpen && rig.ui.privacy == .countsOnly)
        #expect(!rig.controller.keyGoesToField(keyCode: KeyPolicy.returnKey, composing: true))
        rig.controller.handle(.tab(1))
        rig.controller.handle(.activate)
        #expect(rig.ui.privacy == .awaitingOpen && rig.ui.mode == .collapsed)
        rig.controller.hotKeyPressed()
        #expect(rig.ui.privacy == .details)
        rig.controller.perform(.newTask(.open))
        #expect(rig.controller.newTaskModel.prompt == "fixture-private-draft")
    }

    @Test func collapsingAlertsAndDisplayChangesCannotRevealThePeek() throws {
        let rig = Rig()
        rig.ask(session: "a", at: 1)
        try #require(rig.ui.mode == .peek)
        try rig.activate("Share Counts Only")
        #expect(rig.ui.peekSubject == nil && !rig.controller.peekFuseArmed)
        rig.controller.raiseNotice(.eventSocketFailed(reason: "fixture-private-socket"))
        rig.displays = []
        rig.controller.screensChanged()
        rig.displays = [DisplayGeometryTests.notchLaptop]
        rig.controller.screensChanged()
        rig.controller.clearNotice(.eventSocketFailed)
        rig.controller.set(.expanded, opener: .hover)
        #expect(rig.ui.privacy == .countsOnly && rig.ui.mode == .collapsed)
        #expect(rig.controller.preferredPeekSubject() == nil)
        #expect(rig.status.removed)
    }

    @Test func theMountedAccessibilityTreeContainsOnlySafeLabels() async throws {
        let rig = Rig()
        rig.ask(session: "a", at: 1)
        rig.controller.set(.expanded, opener: .click)
        try await rig.layoutUntil { rig.ui.targets.contains { $0.target == .jump("a") } }
        try rig.activate("Share Counts Only")
        try await rig.layoutUntil {
            rig.panel.contentView.map { accessibilityText(in: $0).contains("Restore Details") } ?? false
        }
        let labels = accessibilityText(in: try #require(rig.panel.contentView))
        #expect(labels.contains("1 pending session"))
        #expect(labels.contains("Counts only"))
        #expect(!labels.joined(separator: " ").contains("fixture-private"))
        #expect(!labels.contains("Allow") && !labels.contains("Settings"))
    }

    private func accessibilityText(in view: NSView) -> Set<String> {
        var visited: Set<ObjectIdentifier> = []
        var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: view).compactMap { $0 as? NSObject }
        var result: Set<String> = []
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityHelp", "accessibilityChildren"] {
                let selector = NSSelectorFromString(name)
                guard node.responds(to: selector) else { continue }
                let value = node.perform(selector)?.takeUnretainedValue()
                if let text = value as? String, !text.isEmpty { result.insert(text) }
                if name == "accessibilityChildren", let children = value as? [Any] {
                    nodes.append(contentsOf: NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject })
                }
            }
        }
        return result
    }
}
