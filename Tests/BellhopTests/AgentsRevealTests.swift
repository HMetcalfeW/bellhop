import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

/// Where an Agents page's list stands when it appears, on a laid-out island.
@MainActor @Suite(.serialized) struct AgentsRevealTests {
    private static let sandbox = AgentsAction.open(HarnessRowID("claude.sandboxNetwork"))

    /// A Claude Code snapshot whose Model topic lists an effort row for each of 60 models.
    private static func manyModels() -> HarnessSettingsStore {
        let efforts = (10..<70).map {
            HarnessReading(id: "claude.effort", instance: "claude-model-\($0)", value: .string("high"), origin: .user)
        }
        return HarnessSettingsStore(demo: [.claude: .loaded(
            HarnessSnapshot(harness: .claude, version: "sha256:t", readings: efforts))])
    }

    @MainActor private struct Island {
        let rig: SettingsClickGuardTests.Rig
        let host: NSView
        let window: NSWindow

        var c: IslandController { rig.c }
        var model: SettingsModel { c.settingsModel! }

        init(store: HarnessSettingsStore = AgentsSettingsModel.demo(.claude).store) {
            let rig = SettingsClickGuardTests.Rig()
            rig.c.harnessStore = store
            rig.c.wireSettings()
            let size = Metrics.panelSize(notch: rig.c.ui.notch)
            // A window that is never shown gets no display frames to end a page transition on.
            let root = IslandView(store: rig.c.store, history: rig.c.history, ui: rig.c.ui)
                .frame(width: size.width, height: size.height)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
            let host = NSHostingView(rootView: root)
            host.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            self.rig = rig
            self.host = host
            self.window = window
            rig.c.perform(.settings(.open))
            rig.c.perform(.settings(.openPage(.agents)))
        }

        func perform(_ action: AgentsAction) { c.perform(.settings(.agents(action))) }

        func frame(_ action: AgentsAction) -> CGRect? { rig.rect(.agents(action)) }

        /// The row is laid out and wholly inside the list's visible region.
        func shows(_ action: AgentsAction) -> Bool {
            guard let row = frame(action), let region = c.ui.listRegion else { return false }
            return region.contains(row)
        }

        /// How far the page's list is scrolled from its top.
        var scrolled: CGFloat? {
            var found: [NSScrollView] = []
            func visit(_ view: NSView) {
                if let scroll = view as? NSScrollView { found.append(scroll) }
                view.subviews.forEach(visit)
            }
            visit(host)
            return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }?
                .contentView.bounds.origin.y
        }

        /// Waits for `done`, forcing a layout on every turn. The limit is a count of turns, not a clock: it
        /// only ends a wait whose state can never come, so that the test fails by name.
        func settle(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                    until done: () -> Bool) async throws {
            for _ in 0..<600 {
                host.layoutSubtreeIfNeeded()
                if done() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try #require(done(), "gave up waiting for \(what)", sourceLocation: sourceLocation)
        }

        /// The Model topic, opened forward and laid out from its top.
        func openModel() async throws {
            perform(.openTopic(.model))
            let first = try openers().first
            try await settle("the Model topic to be laid out") { shows(first) }
        }

        /// The first and last rows of the Model topic's long group, and the first behind its disclosure
        /// (the last of them while it is closed), which is not the last row of the page.
        func openers() throws -> (first: AgentsAction, last: AgentsAction, folded: AgentsAction) {
            let page = try #require(model.agents.topicPage(.model))
            let shown = page.rows.compactMap(\.keyAction), folded = page.folded.compactMap(\.keyAction)
            try #require(shown.count > 30 && folded.count > 1)
            return (shown[0], shown[shown.count - 1], folded[0])
        }

        /// The Permissions topic with its disclosure open, so that its list is longer than the page.
        func openLongTopic() async throws {
            perform(.openTopic(.permissions))
            perform(.fold(.permissions))
            try await settle("the folded rows to be laid out") { frame(AgentsRevealTests.sandbox) != nil }
        }
    }

    @Test(arguments: [false, true])
    func backScrollsToTheOffScreenRowThatOpenedThePage(keyboard: Bool) async throws {
        let island = Island()
        try await island.openLongTopic()
        let region = try #require(island.c.ui.listRegion)
        let before = try #require(island.frame(Self.sandbox))
        try #require(before.minY >= region.maxY, "the row starts below the list")

        if keyboard { island.model.highlight(.agents(Self.sandbox)) }
        // The highlight scrolls the list, so the pointer's case is the one that starts off screen.
        island.perform(Self.sandbox)
        #expect(island.model.route == .agents(.list(HarnessRowID("claude.sandboxNetwork"))))
        try await island.settle("the topic page to leave") { island.frame(.fold(.permissions)) == nil }

        island.c.perform(.settings(.back))
        #expect(island.model.route == .agents(.topic(.permissions)))
        try await island.settle("the row that opened the page to be on screen") { island.shows(Self.sandbox) }
        #expect((island.scrolled ?? 0) > 0)
    }

    @Test func aPageOpenedForwardStartsAtItsTop() async throws {
        let island = Island(store: Self.manyModels())
        try await island.openModel()
        let far = try island.openers().last
        island.model.highlight(.agents(far))
        try await island.settle("the highlighted row to be on screen") { island.shows(far) }
        island.c.perform(.settings(.back))
        try await island.settle("the topic page to leave") { island.frame(far) == nil }

        try await island.openModel()
        // A scroll asked for at the mount would be queued behind it, so give it turns to arrive.
        for _ in 0..<20 {
            island.host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(island.scrolled == 0)
        #expect(!island.shows(far))
    }

    @Test func aKeyOnAPageAlreadyShownScrollsItsRowIntoView() async throws {
        let island = Island()
        try await island.openLongTopic()
        try #require(!island.shows(Self.sandbox))
        island.model.highlight(.agents(Self.sandbox))
        try await island.settle("the highlighted row to be on screen") { island.shows(Self.sandbox) }
        #expect((island.scrolled ?? 0) > 0)
    }

    /// The rows behind the disclosure follow a group far longer than the page, so a list that has just
    /// appeared has not built them.
    @Test func backReachesARowTheListHasNotBuiltYet() async throws {
        let island = Island(store: Self.manyModels())
        try await island.openModel()
        island.perform(.fold(.model))
        let folded = try island.openers().folded
        try #require(!island.shows(folded))

        island.perform(folded)
        try await island.settle("the topic page to leave") { island.frame(folded) == nil }
        island.c.perform(.settings(.back))
        #expect(island.model.route == .agents(.topic(.model)))
        try await island.settle("the row that opened the page to be on screen") { island.shows(folded) }
    }
}
