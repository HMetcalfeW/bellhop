import AppKit
import SwiftUI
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
        private weak var preparedHost: IslandHostingView?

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

        func layoutUntil(_ description: String, sourceLocation: SourceLocation = #_sourceLocation,
                         _ ready: () -> Bool) async throws {
            for _ in 0..<240 {
                if ready() { return }
                if let host = panel.contentView as? IslandHostingView {
                    if host !== preparedHost {
                        preparedHost = host
                        host.rootView = AnyView(host.rootView
                            .transformEnvironment(\.accessibilityEnabled) { $0 = true }
                            .transaction { $0.disablesAnimations = true })
                    }
                    host.needsLayout = true
                    host.layoutSubtreeIfNeeded()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(ready(), "Waiting for \(description) in \(ui.mode), targets \(ui.targets.map(\.target))",
                         sourceLocation: sourceLocation)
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
        try await rig.layoutUntil("the status item count") { rig.status.content?.count?.count == 1 }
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
        try await rig.layoutUntil("the private status item count") { rig.status.content?.privatePendingCount == 2 }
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
        try await rig.layoutUntil("the native draft editor") { !rig.ui.nativeRegions.isEmpty }
        let editorHost = try #require(rig.panel.contentView)
        try rig.activate("Share Counts Only")
        #expect(editorHost.isHidden && rig.panel.contentView !== editorHost)
        #expect(!rig.ui.newTaskOpen && rig.ui.nativeRegions.isEmpty)
        #expect(rig.controller.newTaskModel.prompt == "fixture-private-draft")
        try await rig.layoutUntil("the restore action frame") { rig.ui.targets.contains { $0.target == .restoreIslandDetails } }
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
        try await rig.layoutUntil("the detailed session row") { rig.ui.targets.contains { $0.target == .jump("a") } }
        try rig.activate("Share Counts Only")
        try await rig.layoutUntil("the accessible Restore Details action") {
            rig.panel.contentView.map { accessibilityText(in: $0).contains("Restore Details") } ?? false
        }
        let labels = accessibilityText(in: try #require(rig.panel.contentView))
        #expect(labels.contains("1 pending session"))
        #expect(labels.contains("Counts only"))
        #expect(!labels.joined(separator: " ").contains("fixture-private"))
        #expect(!labels.contains("Allow") && !labels.contains("Settings"))
    }

    @Test func voiceOverCanShareFromAnOpenBriefingAndTheOldRootStaysInactiveAfterRestore() async throws {
        let rig = Rig()
        rig.displays = [DisplayGeometryTests.notchLaptop]
        rig.controller.screensChanged()
        rig.store.clock = { at(1) }
        rig.ui.returnBrief.willSleep(store: rig.store, external: rig.controller.externalStore)
        rig.store.clock = { at(60) }
        rig.store.ingest(envelope("PreToolUse", session: "briefing", ts: 60, cwd: Self.project, extra: [
            "tool_name": "AskUserQuestion", "tool_use_id": "fixture-briefing-request",
            "tool_input": ["questions": [["question": "Which fixture-private-briefing command should run?"]]],
        ]))
        rig.store.clock = { at(601) }
        rig.ui.returnBrief.sample(isAway: false, store: rig.store, external: rig.controller.externalStore)
        rig.controller.hotKeyPressed()
        try #require(ReturnBriefPresentation.make(rig.ui, store: rig.store, snapshot: nil).question != nil)
        let oldAction = rig.controller.actionForCurrentPresentation()
        let oldHost = try #require(rig.panel.contentView)
        try await rig.layoutUntil("VoiceOver's Share Counts Only action") { shareAccessibilityAction(in: oldHost) != nil }
        let share = try #require(shareAccessibilityAction(in: oldHost))
        try #require(perform(share))
        #expect(rig.ui.privacy == .countsOnly)
        #expect(oldHost.isHidden && rig.panel.contentView !== oldHost)
        #expect(rig.ui.returnBrief.presentedDuration == nil)
        let maskedHost = try #require(rig.panel.contentView)
        try await rig.layoutUntil("the counts-only VoiceOver tree") { accessibilityText(in: maskedHost).contains("Restore Details") }
        #expect(rig.ui.targets.allSatisfy { !$0.target.isReturnBriefTarget })
        #expect(shareAccessibilityAction(in: maskedHost) == nil)
        #expect(!accessibilityText(in: maskedHost).joined(separator: " ").contains("fixture-private-briefing"))
        #expect(rig.controller.keyRows() == [.restoreIslandDetails])

        rig.controller.actionForCurrentPresentation()(.restoreIslandDetails)
        rig.controller.hotKeyPressed()
        #expect(rig.ui.privacy == .details && rig.ui.mode == .expanded)
        #expect(ReturnBriefPresentation.make(rig.ui, store: rig.store, snapshot: nil).isEmpty)
        oldAction(.shareIslandCounts)
        oldAction(.find)
        #expect(rig.ui.privacy == .details && !rig.ui.finderOpen)
        rig.controller.actionForCurrentPresentation()(.find)
        #expect(rig.ui.finderOpen)
    }

    private struct SurfaceIdentityProbe: View {
        let mode: IslandMode
        @State private var identity = UUID()

        var body: some View {
            Text(verbatim: "fixture-\(mode)-\(identity.uuidString)")
        }
    }

    @Test func shareActionFollowsTheModeWithoutRemountingTheLiveSurface() async throws {
        let size = CGSize(width: 540, height: 100)
        func fixture(_ mode: IslandMode) -> some View {
            SurfaceIdentityProbe(mode: mode)
                .modifier(IslandSurface(size: size, mode: mode, housing: .zero, preferences: .classic))
                .modifier(IslandShareAccessibility(available: mode == .expanded))
                .transformEnvironment(\.accessibilityEnabled) { $0 = true }
                .transaction { $0.disablesAnimations = true }
        }

        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        let host = NSHostingView(rootView: fixture(.expanded))
        window.contentView = host
        defer { withExtendedLifetime(window) {} }

        func present(_ mode: IslandMode, source: SourceLocation = #_sourceLocation) async throws -> UUID {
            host.rootView = fixture(mode)
            let prefix = "fixture-\(mode)-"
            for _ in 0..<60 {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                _ = host.fittingSize
                let label = accessibilityText(in: host).first { $0.hasPrefix(prefix) }
                if let label, (shareAccessibilityAction(in: host) != nil) == (mode == .expanded) {
                    return try #require(UUID(uuidString: String(label.dropFirst(prefix.count))), sourceLocation: source)
                }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            Issue.record("Waiting for the \(mode) surface and its accessibility actions", sourceLocation: source)
            throw CancellationError()
        }

        let opened = try await present(.expanded)
        let closed = try await present(.collapsed)
        let reopened = try await present(.expanded)
        let peek = try await present(.peek)
        #expect(closed == opened)
        #expect(reopened == opened)
        #expect(peek == opened)
    }

    private func shareAccessibilityAction(in view: NSView) -> NSAccessibilityCustomAction? {
        accessibilityNodes(in: view).lazy.compactMap {
            accessibilityValue("accessibilityCustomActions", of: $0) as? [NSAccessibilityCustomAction]
        }.joined().first { $0.name == "Share Counts Only" }
    }

    private func perform(_ action: NSAccessibilityCustomAction) -> Bool {
        if let handler = action.handler { return handler() }
        guard let target = action.target as? NSObject, let selector = action.selector,
              target.responds(to: selector), let implementation = target.method(for: selector) else { return false }
        typealias Perform = @convention(c) (NSObject, Selector, NSAccessibilityCustomAction) -> ObjCBool
        return unsafeBitCast(implementation, to: Perform.self)(target, selector, action).boolValue
    }

    private func accessibilityText(in view: NSView) -> Set<String> {
        Set(accessibilityNodes(in: view).flatMap { node in
            ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityHelp"].compactMap {
                accessibilityValue($0, of: node) as? String
            }.filter { !$0.isEmpty }
        })
    }

    private func accessibilityValue(_ name: String, of node: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
    }

    private func accessibilityNodes(in view: NSView) -> [NSObject] {
        var visited: Set<ObjectIdentifier> = []
        var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: view).compactMap { $0 as? NSObject }
        var result: [NSObject] = []
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            result.append(node)
            if let children = accessibilityValue("accessibilityChildren", of: node) as? [Any] {
                nodes.append(contentsOf: NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject })
            }
        }
        return result
    }
}
