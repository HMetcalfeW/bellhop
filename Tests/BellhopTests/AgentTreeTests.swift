import AppKit
import Observation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

@MainActor @Suite(.serialized) struct AgentTreeTests {
    private static let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let root = IslandTarget.agentTree("tree")
    private let review = IslandTarget.agentNode(session: "tree", agent: "review")
    private let fixtures = IslandTarget.agentNode(session: "tree", agent: "fixtures")
    private let coverage = IslandTarget.agentNode(session: "tree", agent: "tests")

    @MainActor private struct Rig {
        let controller: IslandController
        let store: SessionStore
        let window: IslandPanel?

        init(hosted: Bool = false, depth: Int = 0, accessibilityFixture: Bool = false,
             fixture: SessionStore? = nil, peekID: String? = nil) throws {
            _ = TestEnv.support
            store = try fixture ?? Snapshot.demoAgentTreeStore(now: referenceDate, additionalLevels: depth)
            let history = HistoryStore(preview: [])
            let c = IslandController(store: store, history: history, codexHooks: fakeCodexHooks(),
                                     taskUsage: tempTaskUsage())
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = fakeGeneralControls()
            controller = c
            c.ui.peekID = peekID
            c.set(peekID == nil ? .expanded : .peek, opener: peekID == nil ? .click : .peek)
            guard hosted else {
                window = nil
                return
            }
            let size = Metrics.panelSize(notch: c.ui.notch)
            let view = IslandView(store: store, history: history, ui: c.ui, referenceDate: referenceDate)
                .frame(width: size.width, height: size.height)
                .environment(\.islandPerform) { c.perform($0) }
                .transformEnvironment(\.accessibilityEnabled) { if accessibilityFixture { $0 = true } }
                .transformEnvironment(\.bellhopSnapshot) { if accessibilityFixture { $0 = true } }
            let hosting = NSHostingView(rootView: view)
            let window = IslandPanel(frame: CGRect(origin: .zero, size: size))
            self.window = window
            window.controller = c
            window.keyAllowed = true
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }

        func showOnDisplay() throws -> IslandPanel {
            let window = try #require(window)
            let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
            let usable = screen.visibleFrame
            window.setFrameOrigin(CGPoint(x: usable.midX - window.frame.width / 2,
                                          y: usable.midY - window.frame.height / 2))
            window.collectionBehavior = [.ignoresCycle]
            window.level = .normal
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            window.displayIfNeeded()
            if !window.isVisible || window.screen == nil {
                window.orderOut(nil)
                Issue.record("The isolated test panel is not on a display")
                throw CancellationError()
            }
            return window
        }

        func pressArrow(_ code: Int, times: Int) throws {
            let window = try #require(window)
            let arrow = code == KeyPolicy.down ? NSDownArrowFunctionKey : NSUpArrowFunctionKey
            let characters = String(try #require(UnicodeScalar(arrow)))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil,
                                                      characters: characters, charactersIgnoringModifiers: characters,
                                                      isARepeat: false, keyCode: UInt16(code)))
            for _ in 0..<times { window.sendEvent(event) }
        }

        func waitForUpdate(_ condition: () -> Bool) async throws {
            try await mainActorWait(until: condition)
        }

        func frame(_ target: IslandTarget) -> CGRect? {
            controller.ui.targets.first { $0.target == target }?.rect
        }

        func click(_ target: IslandTarget) async throws {
            try await waitForUpdate { frame(target) != nil && controller.ui.listRegion != nil }
            let rect = try #require(frame(target))
            let point = CGPoint(x: rect.midX, y: rect.midY)
            let hit = controller.hit(point)
            try #require(hit == target)
            let click = InteractionPolicy.click(ClickInput(shown: .expanded, target: hit, clickCount: 1, sinceOpen: 5))
            try #require(click == .perform(target))
            controller.perform(target)
        }

        func stop(_ agent: String) {
            store.ingest([
                "agent": "codex", "ts": referenceDate.timeIntervalSince1970,
                "event": ["session_id": "tree", "hook_event_name": "SubagentStop", "agent_id": agent]
            ], replay: true)
        }

        func selectWithKeyboard(_ target: IslandTarget) throws {
            try #require(controller.ui.hovered == nil)
            let index = try #require(controller.keyRows().firstIndex(of: target))
            controller.handle(.move(1))
            controller.handle(.move(index))
            try #require(controller.ui.hovered == target)
        }
    }

    @Test(arguments: ["codex", "claude"])
    func eachWorkerRowReportsItsOwnWaitingStateUntilItsRequestIsResolved(harness: String) throws {
        let rig = try Rig()
        let store = rig.store
        let rootID = "waiting-workers"
        let now = Self.referenceDate
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(rootID)
        func send(_ name: String, _ offset: TimeInterval, agent: String? = nil, tool: String? = nil) {
            var fields = ["session_id": rootID, "hook_event_name": name]
            fields["agent_id"] = agent
            fields["tool_name"] = tool
            fields["tool_use_id"] = tool
            store.ingest(["agent": harness, "ts": now.timeIntervalSince1970 + offset, "event": fields])
        }
        func expectRows(waiting: Set<String>, summary: String) throws {
            let session = try #require(store.sessions[rootID])
            let tree = AgentTreeLayout(session: session, disclosure: disclosure)
            let rows = tree.rows
            #expect(tree.summaryText == summary)
            #expect(AgentTreeLayout(session: session, disclosure: .init()).summaryText == summary)
            #expect(Set(rows.map(\.id)) == ["first", "second", "working"])
            for row in rows {
                let state = waiting.contains(row.id) ? "Waiting" : "Working"
                #expect(row.state == state)
                #expect(row.accessibilityValue(at: now).hasPrefix("\(state), "))
            }
            #expect(session.runningSubagentCount == 3)
        }

        send("SessionStart", 0)
        send("SubagentStart", 1, agent: "first")
        send("SubagentStart", 2, agent: "second")
        send("SubagentStart", 3, agent: "working")
        send("PermissionRequest", 4, agent: "first", tool: "Read")
        send("PermissionRequest", 5, agent: "second", tool: "Write")
        send("PermissionRequest", 6, tool: "Bash")
        #expect(store.sessions[rootID]?.attention?.title == "Allow Bash?")
        try expectRows(waiting: ["first", "second"], summary: "2 waiting · 1 working")

        send("PostToolUse", 7, agent: "second", tool: "Write")
        try expectRows(waiting: ["first"], summary: "1 waiting · 2 working")
        send("PostToolUseFailure", 8, agent: "first", tool: "Read")
        try expectRows(waiting: [], summary: "3 agents working")

        send("PermissionRequest", 9, agent: "first", tool: "Read")
        send("PermissionRequest", 10, agent: "second", tool: "Write")
        send("PermissionRequest", 11, agent: "working", tool: "Grep")
        try expectRows(waiting: ["first", "second", "working"], summary: "3 agents waiting")
        var single = try #require(store.sessions[rootID])
        single.subagents.removeAll { $0.id != "first" }
        #expect(AgentTreeLayout(session: single, disclosure: .init()).summaryText == "1 agent waiting")
    }

    @Test func expiryRemovesTheWaitingRowWithoutChangingItsActiveSibling() throws {
        let rig = try Rig()
        let store = rig.store
        let rootID = "waiting-worker-expiry"
        let now = Self.referenceDate
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(rootID)
        func send(_ name: String, _ offset: TimeInterval, agent: String? = nil) {
            var fields = ["session_id": rootID, "hook_event_name": name, "tool_name": "Read"]
            fields["agent_id"] = agent
            store.ingest(["agent": "codex", "ts": now.timeIntervalSince1970 + offset, "event": fields])
        }
        let worker = UUID().uuidString
        send("SessionStart", 0)
        send("PermissionRequest", 1, agent: worker)
        send("SubagentStart", 3, agent: "active")
        let start = try #require(store.sessions[rootID])
        let before = AgentTreeLayout(session: start, disclosure: disclosure)
        #expect(before.rows.first { $0.id == worker }?.state == "Waiting")
        #expect(start.runningSubagentCount == 2)

        store.prune(now: now.addingTimeInterval(AgentSession.subagentExpiry + 2), alive: { _ in true })
        let session = try #require(store.sessions[rootID])
        let rows = AgentTreeLayout(session: session, disclosure: disclosure).rows
        #expect(rows.map(\.id) == ["active"])
        #expect(rows.first?.state == "Working")
        #expect(rows.first?.accessibilityValue(at: now).hasPrefix("Working, ") == true)
        #expect(session.attention == nil)
        #expect(session.runningSubagentCount == 1)
    }

    @Test
    func mouseTargetsOpenTheNestedRowsWithoutTriggeringTheSessionJump() async throws {
        let rig = try Rig(hosted: true)
        let c = rig.controller
        let notice = IslandTarget.notice(.restart)
        c.raiseNotice(.restartAfterUpdate)
        try await rig.waitForUpdate {
            guard let noticeFrame = rig.frame(notice), let jumpFrame = rig.frame(.jump("tree")) else { return false }
            return rig.frame(root) != nil && noticeFrame.maxY <= jumpFrame.minY
        }
        let noticeFrame = try #require(rig.frame(notice))
        let summaryFrame = try #require(rig.frame(root))
        let jumpFrame = try #require(rig.frame(.jump("tree")))
        #expect(noticeFrame.maxY <= jumpFrame.minY)
        #expect(c.hit(CGPoint(x: noticeFrame.midX, y: noticeFrame.midY)) == notice)
        #expect(summaryFrame.minY >= jumpFrame.maxY)
        #expect(abs(summaryFrame.height - AgentTreeLayout.summaryHeight) < 0.01)
        #expect(c.hit(CGPoint(x: jumpFrame.midX, y: jumpFrame.midY)) == .jump("tree"))
        #expect(rig.frame(review) == nil)

        try await rig.click(root)
        #expect(c.keyRows().contains(.agentNode(session: "tree", agent: "docs")), "the collapsed overflow must be reachable")
        let targets = c.keyRows()
        #expect(targets.contains(coverage))
        #expect(targets.contains(fixtures))
        try await rig.waitForUpdate { rig.frame(fixtures) != nil }
        try await rig.click(review)
        #expect(c.ui.agentTree.openSessions["tree"] == ["review"])
        try await rig.click(coverage)
        #expect(c.ui.agentTree.openSessions["tree"] == ["review", "tests"])
        try await rig.click(review)
        #expect(c.keyRows() == targets)
        #expect(c.ui.agentTree.openSessions["tree"] == ["tests"])
        #expect(c.ui.mode == .expanded)

        let childFrame = try #require(rig.frame(coverage))
        let region = try #require(c.ui.listRegion)
        c.ui.listRegion = CGRect(x: region.minX, y: region.minY, width: region.width, height: 1)
        #expect(c.hit(CGPoint(x: childFrame.midX, y: childFrame.midY)) == nil)
        #expect(c.hit(CGPoint(x: noticeFrame.midX, y: noticeFrame.midY)) == notice)
    }

    @Test(arguments: [false, true])
    func rightOnAnOpenRowMovesOnlyToAChildTheTreeDraws(trimmed: Bool) throws {
        let rig = try Rig()
        let c = rig.controller
        c.handle(.move(1))
        c.handle(.right)
        c.handle(.right)
        try #require(c.ui.hovered == review)
        c.handle(.activate)
        if trimmed {
            // A freeze with room for review's row and its details only, so its child is not drawn.
            var frozen = FrozenOrder(Metrics.groups(rig.store.ordered), agentTree: c.ui.agentTree)
            frozen.treeHeights["tree"] = AgentTreeLayout.summaryHeight + AgentTreeLayout.rowHeight
                + AgentTreeLayout.detailHeight
            c.ui.frozen = frozen
            try #require(!c.keyRows().contains(coverage))
        }
        c.handle(.right)
        #expect(c.ui.hovered == (trimmed ? review : coverage))
    }

    @Test func keyboardBacktracksAndReopeningStartsAtTheSessionList() throws {
        let rig = try Rig()
        let c = rig.controller
        c.handle(.move(1))
        #expect(c.ui.hovered == .jump("tree"))
        c.handle(.right)
        #expect(c.ui.hovered == root)
        c.handle(.right)
        #expect(c.ui.hovered == review)
        c.handle(.activate)
        c.handle(.right)
        #expect(c.ui.hovered == coverage)
        #expect(c.ui.scrollRequest?.target == coverage)
        let session = try #require(rig.store.sessions["tree"])
        let tree = AgentTreeLayout(session: session, disclosure: c.ui.agentTree)
        let row = try #require(tree.rows.first(where: { $0.target == coverage }))
        #expect(row.name == "test-coverage")
        #expect(row.state == "Working")
        #expect(row.isOpen == false)
        #expect(row.startedAt == Self.referenceDate.addingTimeInterval(-236))
        #expect(row.accessibilityValue(at: Self.referenceDate) == "Working, 3m, Level 2, parent parser-review, details collapsed")
        #expect(row.effortText == nil)
        #expect(row.accessibilityLocation == "Level 2, parent parser-review, details collapsed")
        c.handle(.space)
        let expanded = AgentTreeLayout(session: session, disclosure: c.ui.agentTree)
        #expect(expanded.rows.first(where: { $0.target == coverage })?.accessibilityLocation == "Level 2, parent parser-review, details expanded")
        c.handle(.close)
        c.handle(.close)
        #expect(c.ui.hovered == review)
        c.handle(.left)
        #expect(c.ui.agentTree.openSessions["tree"] == [])
        c.handle(.left)
        #expect(c.ui.hovered == root)
        c.handle(.close)
        #expect(c.ui.agentTree.openSessions.isEmpty)
        #expect(c.ui.mode == .expanded)
        c.handle(.close)
        c.set(.expanded, opener: .click)
        #expect(c.keyRows() == [.jump("tree"), root])
    }

    @Test
    func disappearedAgentsClearTheDetailAndDoNotReopenTheTree() async throws {
        let rig = try Rig(hosted: true)
        try await rig.click(root)
        let c = rig.controller
        try rig.selectWithKeyboard(coverage)
        c.handle(.activate)
        rig.stop("tests")
        try await rig.waitForUpdate { c.ui.hovered == review }
        #expect(c.ui.scrollRequest?.target == review)
        #expect(c.ui.agentTree.openSessions["tree"] == [])
        #expect(!c.keyRows().contains(coverage))
        #expect(c.keyRows().contains(fixtures))
        c.perform(coverage)
        #expect(c.ui.agentTree.openSessions["tree"] == [])

        rig.stop("review")
        try await rig.waitForUpdate { c.ui.hovered == root }
        #expect(c.ui.scrollRequest?.target == root)
        for id in ["docs", "ux", "build", "fixtures"] { rig.stop(id) }
        try await rig.waitForUpdate { c.ui.agentTree.openSessions.isEmpty }
        #expect(rig.controller.keyRows() == [.jump("tree")])
        #expect(rig.controller.ui.hovered == .jump("tree"))
        rig.store.ingest([
            "agent": "codex", "ts": Self.referenceDate.timeIntervalSince1970,
            "event": ["session_id": "tree", "hook_event_name": "SubagentStart", "agent_id": "fresh"]
        ], replay: true)
        #expect(rig.controller.keyRows() == [.jump("tree"), root])
        #expect(rig.controller.ui.agentTree.openSessions.isEmpty)
    }

    @Test func focusFindsTheNearestAncestorAfterSeveralWorkersDisappearTogether() throws {
        let rig = try Rig()
        let c = rig.controller
        let original = try #require(rig.store.sessions["tree"])
        c.perform(root)
        try rig.selectWithKeyboard(fixtures)
        var next = original
        next.subagents.removeAll { $0.id == "fixtures" || $0.id == "tests" }
        c.ui.reconcileAgentTree(in: [next])
        #expect(c.ui.hovered == review)
        #expect(c.ui.scrollRequest?.target == review)
    }

    @Test func aVanishedPointerHighlightDoesNotSelectOrScrollToAnAncestor() throws {
        let rig = try Rig()
        let c = rig.controller
        c.perform(root)
        c.ui.hovered = fixtures
        rig.stop("fixtures")
        c.ui.reconcileAgentTree(in: rig.store.ordered)
        #expect(c.ui.hovered == nil)
        #expect(c.ui.scrollRequest == nil)
        #expect(c.keyRows().contains(coverage))

        c.handle(.activate)
        #expect(c.ui.agentTree.openSessions["tree"] == [])
    }

    @Test func anUnrelatedPointerHighlightStaysPutWhenWorkersDisappear() throws {
        let rig = try Rig()
        let c = rig.controller
        c.perform(root)
        c.ui.hovered = review
        rig.stop("tests")
        c.ui.reconcileAgentTree(in: rig.store.ordered)
        #expect(c.ui.hovered == review)
        #expect(c.ui.scrollRequest == nil)
    }

    @Test func pointerRoutingRejectsStaleAgentFramesAfterCollapseOrStop() throws {
        let rig = try Rig()
        let c = rig.controller
        let summary = CGRect(x: 0, y: 0, width: 100, height: 28)
        let worker = summary.offsetBy(dx: 0, dy: summary.height)
        let summaryPoint = CGPoint(x: summary.midX, y: summary.midY)
        let workerPoint = CGPoint(x: worker.midX, y: worker.midY)
        c.ui.targets = [TargetFrame(target: root, rect: summary), TargetFrame(target: coverage, rect: worker)]

        #expect(c.hit(summaryPoint) == root)
        #expect(c.hit(workerPoint) == nil)
        c.perform(root)
        #expect(c.hit(workerPoint) == coverage)
        c.perform(root)
        #expect(c.hit(workerPoint) == nil)

        c.perform(root)
        rig.stop("tests")
        #expect(c.hit(workerPoint) == nil)
        #expect(c.hit(summaryPoint) == root)
        for agent in ["docs", "ux", "build", "review", "fixtures"] { rig.stop(agent) }
        #expect(c.hit(summaryPoint) == nil)
    }

    @Test func aVanishedPointerOutlineDoesNotSelectOrScrollToTheSession() throws {
        let rig = try Rig()
        let c = rig.controller
        c.ui.hovered = root
        for agent in ["docs", "ux", "build", "review", "tests", "fixtures"] { rig.stop(agent) }
        c.ui.reconcileAgentTree(in: rig.store.ordered)
        #expect(c.ui.hovered == nil)
        #expect(c.ui.scrollRequest == nil)
        #expect(c.keyRows() == [.jump("tree")])
    }

    @Test func twoSessionsKeepIndependentDisclosuresWithTheSameWorkerID() throws {
        let rig = try Rig()
        let c = rig.controller
        rig.store.ingest(envelope("SessionStart", session: "other", ts: Self.referenceDate.timeIntervalSince1970), replay: true)
        rig.store.ingest(envelope("SubagentStart", session: "other", ts: Self.referenceDate.timeIntervalSince1970,
                                  extra: ["agent_id": "review", "agent_type": "Explore"]), replay: true)
        let otherRoot = IslandTarget.agentTree("other")
        let otherReview = IslandTarget.agentNode(session: "other", agent: "review")
        c.perform(root)
        c.perform(otherRoot)
        c.perform(review)
        #expect(c.keyRows().contains(coverage))
        #expect(c.keyRows().contains(otherReview))
        #expect(c.ui.agentTree.openSessions == ["tree": ["review"], "other": []])
        c.perform(otherReview)
        c.perform(root)
        #expect(!c.keyRows().contains(coverage))
        #expect(c.keyRows().contains(otherReview))
        #expect(c.ui.agentTree.openSessions == ["other": ["review"]])
        rig.store.dismiss("other")
        c.sessionRemoved("other")
        #expect(c.ui.agentTree.openSessions.isEmpty)
    }

    @Test func observedClaudeAgentsKeepPassiveChipsAndStayOutOfTheOutline() throws {
        var session = AgentSession(id: "claude", at: Self.referenceDate)
        session.subagents = [
            Subagent(id: "observed", type: "Explore", description: "Read the draft", holds: false, background: true),
            Subagent(id: "running", type: "Review", description: "Review the patch"),
        ]
        session.shells = [BackgroundShell(id: "build", command: "make")]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        let tree = AgentTreeLayout(session: session, disclosure: disclosure)
        #expect(tree.summaryText == "1 agent working")
        #expect(tree.rows.map(\.name) == ["Review the patch"])
        let row = try #require(tree.rows.first)
        #expect(row.startedAt == nil)
        #expect(row.accessibilityValue(at: Self.referenceDate) == "Working, Level 1, details collapsed")
        #expect(row.detailText == "Review")
        #expect(RowText.children(session, includeRunningAgents: false).items.map(\.label) == ["Read the draft", "make"])
        session.shells = []
        session.subagents.removeAll(where: \.holds)
        #expect(Metrics.hasChildren(session))
        #expect(AgentTreeLayout(session: session, disclosure: disclosure).targets.isEmpty)
    }

    @Test func unnamedCodexWorkersKeepDistinctLabelsAndTargets() {
        var session = AgentSession(id: "tree", at: Self.referenceDate)
        session.agent = "codex"
        let first = "019aaa00-0000-0000-0000-00000a123456"
        let second = "019aaa00-0000-0000-0000-00000b123456"
        let third = "019aaa00-0000-0000-0000-000000abcdef"
        session.subagents = [
            Subagent(id: first, type: "default", description: nil, displayIDSuffix: "a123456"),
            Subagent(id: second, type: "default", description: nil, displayIDSuffix: "b123456"),
            Subagent(id: third, type: "default", description: nil),
        ]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        let rows = AgentTreeLayout(session: session, disclosure: disclosure).rows
        #expect(Set(rows.map(\.name)) == ["Subagent a123456", "Subagent b123456", "Subagent abcdef"])
        #expect(Set(rows.map(\.target)) == [
            .agentNode(session: "tree", agent: first),
            .agentNode(session: "tree", agent: second),
            .agentNode(session: "tree", agent: third),
        ])
        #expect(rows.allSatisfy { $0.detailText == "No activity details" })
    }

    @Test func codexWorkersWithTheSameRoleAreDistinguishedInTheirDetails() {
        var session = AgentSession(id: "tree", at: Self.referenceDate)
        session.agent = "codex"
        session.subagents = [
            Subagent(id: "019aaa00-0000-0000-0000-00000a123456", type: "explorer", description: nil, displayIDSuffix: "a123456"),
            Subagent(id: "019aaa00-0000-0000-0000-00000b123456", type: "explorer", description: nil, displayIDSuffix: "b123456"),
        ]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        for agent in session.subagents { disclosure.toggleDetail(agent.id, in: session.id) }
        let rows = AgentTreeLayout(session: session, disclosure: disclosure).rows
        #expect(rows.map(\.name) == ["explorer", "explorer"])
        #expect(Set(rows.map(\.detailText)) == ["Thread a123456", "Thread b123456"])
        #expect(Set(rows.map { $0.accessibilityValue(at: Self.referenceDate) }) == [
            "Working, Level 1, details expanded, Thread a123456",
            "Working, Level 1, details expanded, Thread b123456",
        ])
    }

    @Test func codexNamesAndParentReferencesAreBoundedWhileHoverKeepsTheTitle() throws {
        var session = AgentSession(id: "tree", at: Self.referenceDate)
        session.agent = "codex"
        let title = String(repeating: "Investigate the replay timing. ", count: 9).trimmingCharacters(in: .whitespaces)
        session.subagents = [
            Subagent(id: "parent", type: "explorer", description: nil, taskName: title),
            Subagent(id: "child", type: "reviewer", description: "Review replay", parentID: "parent"),
        ]
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession(session.id)
        let rows = AgentTreeLayout(session: session, disclosure: disclosure).rows
        let parent = try #require(rows.first { $0.id == "parent" })
        let child = try #require(rows.first { $0.id == "child" })
        #expect(parent.name == String(title.prefix(80)))
        #expect(parent.fullName == title)
        #expect(child.accessibilityLocation == "Level 2, parent \(parent.name), details collapsed")
    }

    @Test func groupStalenessOnlyIncludesWorkersTheTreeShows() {
        var session = AgentSession(id: "tree", at: Self.referenceDate)
        session.agent = "codex"
        let agents = [
            Subagent(id: "running", type: "explorer", description: "Review replay"),
            Subagent(id: "passive", type: "explorer", description: "Check status", holds: false),
        ]
        session.replaceCodexSubagents(agents, requests: [], questions: [],
                                      possiblyStaleWorkerIDs: ["running", "passive", "unrelated"], at: Self.referenceDate)
        let layout = AgentTreeLayout(session: session, disclosure: .init())
        #expect(layout.summaryText == "1 agent working")
    }

    @Test func snapshotsPropagateAgentFixtureFailuresBeforeWritingShots() {
        enum FixtureError: Error { case unavailable }
        let output = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(throws: FixtureError.unavailable) {
            try Snapshot.run(dir: output.path, localIcons: false) { _ in throw FixtureError.unavailable }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test
    func pressingTheSessionJumpInvokesOnlyTheTerminalActionOnce() async throws {
        let rig = try Rig(hosted: true)
        let c = rig.controller
        var ids: [String] = []
        c.runJump = { session, completion in
            ids.append(session.id)
            completion(nil)
        }
        try await rig.click(root)
        try await rig.click(coverage)
        #expect(ids.isEmpty)
        try await rig.click(.jump("tree"))
        try await mainActorWait { !ids.isEmpty }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(ids == ["tree"])
        #expect(c.ui.mode == .collapsed)
    }

    @Test func disclosuresPreserveTheHoverOpenedPanelsKeyboardEligibility() throws {
        let c = try Rig().controller
        c.set(.collapsed)
        c.buildWindow()
        let panel = try #require(c.islandPanel)
        panel.ordersFront = false
        c.set(.expanded, opener: .hover)
        #expect(!panel.keyAllowed)
        c.perform(root)
        c.perform(coverage)
        #expect(c.ui.agentTree.openSessions["tree"] == ["tests"])
        #expect(!panel.keyAllowed)
        #expect(c.ui.scrollRequest == nil)
    }

    private struct AccessibleElement {
        let object: NSObject

        // SwiftUI can expose virtual children via AppKit's Objective-C selectors even when the
        // object cannot be cast to NSAccessibilityProtocol in Swift.
        private func read(_ selectorName: String, attribute: String) -> Any? {
            let selector = NSSelectorFromString(selectorName)
            if object.responds(to: selector), let value = object.perform(selector) {
                return value.takeUnretainedValue()
            }
            let legacy = NSSelectorFromString("accessibilityAttributeValue:")
            guard object.responds(to: legacy) else { return nil }
            return object.perform(legacy, with: attribute)?.takeUnretainedValue()
        }

        var label: String? {
            if let label = read("accessibilityLabel", attribute: "AXDescription") as? String, !label.isEmpty {
                return label
            }
            return read("accessibilityTitle", attribute: "AXTitle") as? String
        }
        var role: String? { read("accessibilityRole", attribute: "AXRole") as? String }
        var value: String? { read("accessibilityValue", attribute: "AXValue") as? String }
        var children: [NSObject] {
            let children = read("accessibilityChildren", attribute: "AXChildren") as? [Any] ?? []
            return NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
        }

        func press() -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            if object.responds(to: selector), let implementation = object.method(for: selector) {
                typealias Press = @convention(c) (NSObject, Selector) -> ObjCBool
                if unsafeBitCast(implementation, to: Press.self)(object, selector).boolValue { return true }
            }
            let names = NSSelectorFromString("accessibilityActionNames")
            let action = NSSelectorFromString("accessibilityPerformAction:")
            guard object.responds(to: names), object.responds(to: action),
                  let advertised = object.perform(names)?.takeUnretainedValue() as? [String],
                  advertised.contains("AXPress") else { return false }
            object.perform(action, with: "AXPress")
            return true
        }
    }

    private func accessibilityElements(in view: NSView) -> [AccessibleElement] {
        var visited: Set<ObjectIdentifier> = []
        var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: view).compactMap { $0 as? NSObject }
        var result: [AccessibleElement] = []
        while let object = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            let element = AccessibleElement(object: object)
            result.append(element)
            nodes.append(contentsOf: element.children.reversed())
        }
        return result
    }

    private final class AccessibilityFixtureParent: NSView {
        var rawChildren: [Any] = []
        override func accessibilityChildren() -> [Any]? { rawChildren }
    }

    private final class AccessibilityFixtureButton: NSAccessibilityElement {
        override func accessibilityPerformPress() -> Bool { true }
    }

    @Test func accessibilityTraversalExcludesAnIgnoredButtonThatRespondsToPress() {
        let parent = AccessibilityFixtureParent()
        parent.setAccessibilityElement(true)
        let ignored = AccessibilityFixtureButton()
        ignored.setAccessibilityRole(.button)
        ignored.setAccessibilityLabel("Ignored button")
        ignored.setAccessibilityElement(false)
        let exposed = AccessibilityFixtureButton()
        exposed.setAccessibilityRole(.button)
        exposed.setAccessibilityLabel("Exposed button")
        exposed.setAccessibilityElement(true)
        parent.rawChildren = [ignored, exposed]

        #expect(AccessibleElement(object: ignored).press())
        let buttons = accessibilityElements(in: parent).filter { $0.role == NSAccessibility.Role.button.rawValue }
        #expect(buttons.compactMap(\.label) == ["Exposed button"])
    }

    private func accessibilityButton(_ label: String, in view: NSView) throws -> AccessibleElement {
        view.layoutSubtreeIfNeeded()
        let elements = accessibilityElements(in: view)
        let labels = elements.compactMap { element in element.label.map { "\(element.role ?? "?") \($0)" } }
        let buttonRole = NSAccessibility.Role.button.rawValue
        try #require(elements.contains { $0.label == "Find sessions" && $0.role == buttonRole },
                     "The AppKit hierarchy lacked the existing Find sessions button. Found \(labels)")
        return try #require(elements.first { $0.label == label && $0.role == buttonRole },
                            "AppKit did not expose the \(label) button. Found \(labels)")
    }

    @Test
    func accessibilityButtonsAnnounceContextAndActivateTheirOwnDisclosure() async throws {
        // The snapshot layout hosts the same controls and actions without relying on SwiftUI's nested
        // scroll renderer to export accessibility children in an offscreen test window.
        let rig = try Rig(hosted: true, accessibilityFixture: true)
        let window = try #require(rig.window)
        let hosted = try #require(window.contentView)
        var jumps: [String] = []
        rig.controller.runJump = { session, completion in
            jumps.append(session.id)
            completion(nil)
        }
        try await rig.waitForUpdate { rig.frame(root) != nil }
        let summary = try accessibilityButton("Show agent rows", in: hosted)
        #expect(summary.value == "Collapsed, 6 agents working")
        #expect(!accessibilityElements(in: hosted).contains { $0.label == "test-coverage" })
        try #require(summary.press())
        try await rig.waitForUpdate { rig.frame(coverage) != nil && rig.frame(fixtures) != nil }
        let expanded = try accessibilityButton("Hide agent rows", in: hosted)
        #expect(expanded.value == "Expanded, 6 agents working")
        let child = try accessibilityButton("test-coverage", in: hosted)
        #expect(child.value == "Working, 3m, Level 2, parent parser-review, details collapsed")
        let nestedY = try #require(rig.frame(fixtures)?.minY)
        try #require(child.press())
        try await rig.waitForUpdate { rig.frame(fixtures).map { $0.minY > nestedY } ?? false }
        let opened = try accessibilityButton("test-coverage", in: hosted)
        #expect(opened.value == "Working, 3m, Level 2, parent parser-review, details expanded, gpt-6.2-sol · Read · ParserTests.swift")
        #expect(rig.controller.ui.agentTree.openSessions["tree"] == ["tests"])
        #expect(rig.controller.ui.mode == .expanded)

        let hide = try accessibilityButton("Hide agent rows", in: hosted)
        try #require(hide.press())
        try await rig.waitForUpdate { rig.frame(coverage) == nil }
        let collapsed = try accessibilityButton("Show agent rows", in: hosted)
        #expect(collapsed.value == "Collapsed, 6 agents working")
        #expect(!accessibilityElements(in: hosted).contains { $0.label == "test-coverage" })
        #expect(rig.controller.ui.agentTree.openSessions.isEmpty)
        #expect(jumps.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func possiblyStaleApprovalsAnnounceStatusAndKeepTheJump(inPeek: Bool, restored: Bool) async throws {
        let store = try retainedApprovalFixture(restored: restored)
        #expect(store.sessions["tree"]?.possiblyStaleApproval == false)
        let now = Self.referenceDate.addingTimeInterval(AgentSession.subagentExpiry + 4)
        store.prune(now: now, alive: { _ in true })
        let rootSession = try #require(store.sessions["tree"])
        #expect(rootSession.possiblyStaleApproval)

        let rig = try Rig(hosted: true, accessibilityFixture: true, fixture: store, peekID: inPeek ? "tree" : nil)
        let c = rig.controller
        let target = IslandTarget.jump("tree")
        if !inPeek {
            try await rig.waitForUpdate { rig.frame(.agentTree("tree")) != nil }
            let hosted = try #require(rig.window?.contentView)
            let collapsed = try accessibilityButton("Show agent rows", in: hosted)
            #expect(collapsed.value == "Collapsed, 1 agent waiting (1 possibly stale)")
            c.ui.hovered = target
            c.perform(.agentTree("tree"))
        }
        try await rig.waitForUpdate {
            rig.frame(target) != nil && (inPeek || rig.frame(.dismiss("tree")) != nil)
        }
        let hosted = try #require(rig.window?.contentView)
        hosted.layoutSubtreeIfNeeded()
        let spoken = accessibilityElements(in: hosted).flatMap { [$0.label, $0.value].compactMap { $0 } }
        #expect(spoken.contains(where: { $0.contains("Possibly stale") }))
        if restored {
            #expect(spoken.contains(where: { $0.contains("Details unavailable after restart. Jump to Codex.") }))
            #expect(!spoken.contains(where: { $0.contains("Which database?") || $0.contains("Postgres") }))
        } else {
            #expect(spoken.contains(where: { $0.contains("Which database?") }))
            #expect(spoken.contains(where: { $0.contains("Postgres") && $0.contains("SQLite") }))
        }
        if !inPeek {
            let expanded = try accessibilityButton("Hide agent rows", in: hosted)
            #expect(expanded.value == "Expanded, 1 agent waiting (1 possibly stale)")
            let tree = AgentTreeLayout(session: rootSession, disclosure: c.ui.agentTree)
            let worker = try #require(tree.rows.first)
            #expect(worker.stateText == "Waiting · Possibly stale")
            #expect(worker.accessibilityValue(at: now).hasPrefix("Waiting, Possibly stale, "))
        }

        let row = try #require(rig.frame(target))
        let hit = try #require(c.hit(CGPoint(x: row.midX, y: row.midY)))
        #expect(hit == target)
        var jumped: String?
        c.runJump = { session, complete in
            jumped = session.id
            complete(nil)
        }
        c.perform(hit)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(jumped == "tree")
    }

    @Test(arguments: [false, true])
    func aLiveApprovalWaiterIsSpokenAsClickToAnswerNotPossiblyStale(waiting: Bool) async throws {
        let store = try retainedApprovalFixture(restored: false)
        store.prune(now: Self.referenceDate.addingTimeInterval(AgentSession.subagentExpiry + 4), alive: { _ in true })
        try #require(store.sessions["tree"]?.possiblyStaleApproval == true)

        let rig = try Rig(hosted: true, accessibilityFixture: true, fixture: store, peekID: "tree")
        if waiting { rig.controller.ui.approval.waiting = ["tree"] }
        try await rig.waitForUpdate { rig.frame(.jump("tree")) != nil }
        let hosted = try #require(rig.window?.contentView)
        hosted.layoutSubtreeIfNeeded()
        let spoken = accessibilityElements(in: hosted).flatMap { [$0.label, $0.value].compactMap { $0 } }
        #expect(spoken.contains { $0.contains("Possibly stale") } == !waiting)
        #expect(spoken.filter { $0.contains("Click to answer") }.count == (waiting ? 1 : 0))
    }

    private func retainedApprovalFixture(restored: Bool) throws -> SessionStore {
        _ = TestEnv.support
        let home = TestEnv.support.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = home
        let referenceDate = Self.referenceDate
        store.clock = { referenceDate }
        let time = referenceDate.timeIntervalSince(t0)
        let root = agentEnvelope("SessionStart", session: "tree", agent: "codex", ts: time,
                                 extra: ["session_title": "Review fixture changes"])
        var tool = askQuestion
        tool["agent_id"] = "worker"
        tool["tool_use_id"] = "question"
        let request = agentEnvelope("PermissionRequest", session: "worker", agent: "codex", ts: time + 1, extra: tool)
        if restored {
            let later = agentEnvelope("PreToolUse", session: "worker", agent: "codex", ts: time + 2,
                                      extra: ["agent_id": "worker", "tool_name": "Read", "tool_use_id": "other"])
            let spool = home.appendingPathComponent("spool")
            for envelope in [root, request, later] { try CodexSpool.save(envelope, in: spool, home: home) }
            store.loadSpool(at: spool)
        } else {
            store.ingest(root)
            store.ingest(request)
        }
        store.ingest(agentEnvelope("SubagentStart", session: "tree", agent: "codex", ts: time + 3,
                                   extra: ["agent_id": "worker"]))
        return store
    }

    @Test(arguments: [false, true])
    func smartWorkerPeekKeepsTheOriginalQuestionInAccessibility(stale: Bool) async throws {
        let store = try retainedApprovalFixture(restored: false)
        let question = try #require(store.sessions["tree"]?.attention)
        store.setAttentionSummary("Choose a database", for: "tree", matching: question)
        if stale {
            store.prune(now: Self.referenceDate.addingTimeInterval(AgentSession.subagentExpiry + 4), alive: { _ in true })
        }

        let rig = try Rig(hosted: true, accessibilityFixture: true, fixture: store, peekID: "tree")
        try await rig.waitForUpdate { rig.frame(.jump("tree")) != nil }
        let hosted = try #require(rig.window?.contentView)
        hosted.layoutSubtreeIfNeeded()
        let values = accessibilityElements(in: hosted).compactMap(\.value)
        let original = try #require(values.first { $0.contains("Which database?") })
        #expect(original.contains("Possibly stale") == stale)
    }

    private func longOutline() async throws -> (Rig, IslandTarget, CGRect) {
        let rig = try Rig(hosted: true, depth: 30)
        let c = rig.controller
        try await rig.click(root)
        let last = IslandTarget.agentNode(session: "tree", agent: "worker-29")
        try await rig.waitForUpdate { rig.frame(last) != nil && c.ui.listRegion?.height == Metrics.maxList }
        let region = try #require(c.ui.listRegion)
        return (rig, last, region)
    }

    @Test
    func longNestedOutlineUsesTheListCapAndRequestsScrollingForOffscreenRows() async throws {
        let (rig, last, region) = try await longOutline()
        let c = rig.controller
        let initial = try #require(rig.frame(last))
        #expect(region.height == Metrics.maxList)
        #expect(initial.minY >= region.maxY)
        #expect(c.hit(CGPoint(x: initial.midX, y: initial.midY)) == nil)
        let session = try #require(rig.store.sessions["tree"])
        let layout = AgentTreeLayout(session: session, disclosure: c.ui.agentTree)
        let deepRow = try #require(layout.rows.first(where: { $0.target == last }))
        let parent = try #require(layout.rows.first(where: { $0.id == deepRow.parentID }))
        #expect(deepRow.depth == 32)
        #expect(layout.indent(for: deepRow) - layout.indent(for: parent) >= 5)
        #expect(layout.indent(for: deepRow) < initial.width / 2)
        try rig.selectWithKeyboard(last)
        #expect(c.ui.scrollRequest?.target == last)

        c.raiseNotice(.restartAfterUpdate)
        let withNotice = Metrics.maxList - Metrics.statusNoticeHeight
        try await rig.waitForUpdate { c.ui.listRegion?.height == withNotice }
        let body = Metrics.bodySize(.expanded, c.ui, rig.store.ordered, [])
        #expect(body.height == c.ui.notch.height + Metrics.maxList + Metrics.footer)
    }

    @Test
    func theKeyboardBringsTheLastWorkerIntoTheScrollableViewport() async throws {
        let rig = try Rig(hosted: true, depth: 30)
        let window = try #require(rig.window)
        defer { window.orderOut(nil) }
        if !NSScreen.screens.isEmpty { _ = try rig.showOnDisplay() }
        let c = rig.controller
        try await rig.click(root)
        let last = IslandTarget.agentNode(session: "tree", agent: "worker-29")
        try await rig.waitForUpdate { rig.frame(last) != nil && c.ui.listRegion?.height == Metrics.maxList }
        let hosted = try #require(window.contentView)
        let scroll = try #require(nativeScrollView(in: hosted))
        let initial = try #require(rig.frame(last))
        let initialRegion = try #require(c.ui.listRegion)
        let initialViewport = scroll.documentVisibleRect
        try #require(initial.minY >= initialRegion.maxY)
        #expect(c.hit(CGPoint(x: initial.midX, y: initial.midY)) == nil)
        let rows = c.keyRows()
        let index = try #require(rows.firstIndex(of: last))
        try rig.pressArrow(KeyPolicy.down, times: index + 1)
        try #require(c.ui.hovered == last)
        try #require(c.ui.scrollRequest?.target == last)
        try await requireVisibleRow(last, in: rig, scroll: scroll, previousViewport: initialViewport)
        let visible = try #require(rig.frame(last))
        #expect(c.hit(CGPoint(x: visible.midX, y: visible.midY)) == last)
        let top = try #require(rows.first)
        let hiddenTop = try #require(rig.frame(top))
        #expect(c.hit(CGPoint(x: hiddenTop.midX, y: hiddenTop.midY)) != top)

        let lowerViewport = scroll.documentVisibleRect
        try rig.pressArrow(KeyPolicy.up, times: index)
        try #require(c.ui.scrollRequest?.target == top)
        try await requireVisibleRow(top, in: rig, scroll: scroll, previousViewport: lowerViewport)
        let returned = try #require(rig.frame(top))
        #expect(c.hit(CGPoint(x: returned.midX, y: returned.midY)) == top)
    }

    private func requireVisibleRow(_ target: IslandTarget, in rig: Rig, scroll: NSScrollView,
                                   previousViewport: CGRect) async throws {
        let c = rig.controller
        func reachedTarget() -> Bool {
            guard let frame = rig.frame(target), let region = c.ui.listRegion else { return false }
            return scroll.documentVisibleRect.origin != previousViewport.origin && region.contains(frame)
        }
        defer {
            if !reachedTarget() {
                Issue.record("""
                    Requested \(String(describing: c.ui.scrollRequest?.target)), waiting for \(target).
                    Native viewport went from \(previousViewport) to \(scroll.documentVisibleRect).
                    Target frame \(String(describing: rig.frame(target))), list region \(String(describing: c.ui.listRegion)).
                    """)
            }
        }
        try await rig.waitForUpdate(reachedTarget)
    }

    private func nativeScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = nativeScrollView(in: child) { return scroll }
        }
        return nil
    }
}
