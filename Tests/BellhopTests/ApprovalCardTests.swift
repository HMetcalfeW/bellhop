import AppKit
import Carbon.HIToolbox
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// MARK: - Fixtures

private let home = "/Users/test"

private func request(_ id: String, session: String, agent: String = "claude", tool: String = "Bash",
                     input: [String: Any]? = ["command": "npm test"], age: TimeInterval = 10,
                     oversize: Bool = false, agentID: String? = nil) -> LocalRequest {
    LocalRequest(id: id, agent: agent, sessionID: session, agentID: agentID, tool: tool, cwd: "\(home)/Projects/site",
                 detail: ApprovalDetail.render(tool: tool, input: input, cwd: "\(home)/Projects/site",
                                               oversize: oversize, home: home),
                 offeredAt: -age, inputDigest: input.flatMap(canonicalDigest))
}

private func lines(_ count: Int) -> String { (0..<count).map { "line \($0 + 1)" }.joined(separator: "\n") }

@MainActor
@Suite struct ApprovalCardRowPreviewTests {
    init() { _ = TestEnv.support }

    private func waiting(tool: String = "Bash", input: [String: Any] = ["command": "npm test"],
                         agentID: String? = nil, cwd: String? = "\(home)/Projects/site") -> AgentSession {
        var session = AgentSession(id: "a", at: t0)
        var event: [String: Any] = ["tool_name": tool, "tool_input": input]
        if let cwd { event["cwd"] = cwd }
        if let agentID {
            session.apply("SubagentStart", ["agent_id": agentID, "agent_type": "Explore"], at: t0)
            event["agent_id"] = agentID
        }
        session.apply("PermissionRequest", event, at: t0.addingTimeInterval(1))
        return session
    }

    private func display(_ requests: LocalRequest...) -> ApprovalDisplay {
        let queue = ApprovalQueues(requests: requests)
        return ApprovalDisplay(open: queue.open, position: queue.position, stubs: queue.stubs)
    }

    @Test func aMatchingBashRequestRefersToTheCard() {
        let approval = display(request("r1", session: "a"))
        let session = waiting()
        #expect(session.attention?.detail == "npm test")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == "Review above or jump to session ↗")
    }

    @Test func theStandardApprovalFixturesUseTheReference() throws {
        for demo in [ApprovalDemo.armed, .codex] {
            let sessions = demo.store.ordered
            let approval = demo.display(sessions: sessions, at: t0)
            let open = try #require(approval.open)
            let session = try #require(sessions.first { $0.id == open.sessionID })
            #expect(RowText.approvalReference(session, visibleApproval: approval) == "Review above or jump to session ↗")
        }
    }

    @Test func theNotShownFixtureHasNoRowsAndOffersNoAllow() throws {
        let demo = ApprovalDemo.notShown
        let approval = demo.display(sessions: demo.store.ordered, at: t0)
        let open = try #require(approval.open)
        #expect(open.detail.rows.isEmpty)
        #expect(!open.detail.complete)
        #expect(!open.canAllow)
        #expect(approval.userOpened)

        let shown = ApprovalDemo.codex
        let whole = try #require(shown.display(sessions: shown.store.ordered, at: t0).open)
        #expect(!whole.detail.rows.isEmpty && whole.canAllow)
    }

    @Test func aSubagentKeepsItsAttributionAndMatchesItsOwnCard() {
        let session = waiting(agentID: "worker")
        let approval = display(request("r1", session: "a", agentID: "worker"))
        #expect(RowText.activity(session).text == "Explore asks: Allow Bash?")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == "Review above or jump to session ↗")
        #expect(RowText.approvalReference(session, visibleApproval: display(request("r1", session: "a"))) == nil)
    }

    @Test func requesterIDsMustMatchByteForByte() {
        let composed = "worker-caf\u{00E9}"
        let decomposed = "worker-cafe\u{0301}"
        let session = waiting(agentID: composed)
        let matching = display(request("r1", session: "a", agentID: composed))
        let different = display(request("r1", session: "a", agentID: decomposed))
        #expect(session.attentionFrom == different.open?.agentID)
        #expect(RowText.approvalReference(session, visibleApproval: matching) != nil)
        #expect(RowText.approvalReference(session, visibleApproval: different) == nil)
    }

    @Test func anotherRequestKeepsTheRowPreview() {
        let session = waiting()
        let different = [
            request("r1", session: "b"),
            request("r1", session: "a", agent: "codex"),
            request("r1", session: "a", agentID: "worker"),
            request("r1", session: "a", tool: "shell"),
            request("r1", session: "a", input: ["command": "npm run lint"]),
        ]
        for request in different {
            #expect(RowText.approvalReference(session, visibleApproval: display(request)) == nil)
        }
    }

    @Test func requestsWithTheSamePreviewCanCarryDifferentInputs() {
        for (tool, shown, queued) in [
            ("Bash", ["command": "npm test"], ["command": "npm test\nnpm run lint"]),
            ("Read", ["file_path": "config.json"], ["file_path": "fixtures/config.json"]),
        ] {
            let card = request("r1", session: "a", tool: tool, input: shown)
            let session = waiting(tool: tool, input: queued)
            #expect(card.detail.complete)
            #expect(card.detail.question == [.text(session.attention?.title ?? "")])
            #expect(card.detail.rows == [[.text(session.attention?.detail ?? "")]])
            #expect(RowText.approvalReference(session, visibleApproval: display(card)) == nil)
        }
    }

    @Test func bothTheCardAndTheSessionMustHaveAnInputDigest() {
        let session = waiting()
        let card = request("r1", session: "a")
        var cardWithoutDigest = card
        cardWithoutDigest.inputDigest = nil
        #expect(RowText.approvalReference(session, visibleApproval: display(cardWithoutDigest)) == nil)

        var sessionWithoutToolInput = AgentSession(id: "a", at: t0)
        sessionWithoutToolInput.apply("PermissionRequest", ["tool_name": card.tool, "cwd": card.cwd],
                                      at: t0.addingTimeInterval(1))
        #expect(sessionWithoutToolInput.attention?.kind == .permission)
        #expect(!sessionWithoutToolInput.matchesPermissionRequest(tool: card.tool, digest: card.inputDigest,
                                                                  cwd: card.cwd, agentID: card.agentID))
    }

    @Test func aQueueOrAnAbsentCardKeepsTheRowPreview() {
        let session = waiting()
        let approval = request("r1", session: "a")
        #expect(RowText.approvalReference(session, visibleApproval: nil) == nil)
        #expect(RowText.approvalReference(session, visibleApproval: ApprovalDisplay(open: approval)) == nil)
        #expect(RowText.approvalReference(session, visibleApproval: display(approval, request("r2", session: "a"))) == nil)
        #expect(RowText.approvalReference(session, visibleApproval: display(approval, request("r2", session: "b"))) != nil)
    }

    @Test func parallelPermissionsKeepTheRowPreviewWithOnlyOneVisibleCard() {
        let approval = display(request("r1", session: "a"))
        let event: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "npm test"],
                                    "cwd": "\(home)/Projects/site"]
        let first = event.merging(["tool_use_id": "first"]) { _, new in new }
        let second = event.merging(["tool_use_id": "second"]) { _, new in new }
        var session = AgentSession(id: "a", at: t0)
        session.apply("PreToolUse", first, at: t0.addingTimeInterval(1))
        session.apply("PreToolUse", second, at: t0.addingTimeInterval(2))
        session.apply("PermissionRequest", event, at: t0.addingTimeInterval(3))
        session.apply("PermissionRequest", event, at: t0.addingTimeInterval(4))
        #expect(session.attention?.detail == "npm test")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == nil)

        session.apply("PostToolUse", second, at: t0.addingTimeInterval(5))
        #expect(session.attention?.detail == "npm test")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == "Review above or jump to session ↗")

        session.apply("PostToolUse", first, at: t0.addingTimeInterval(6))
        #expect(session.attention == nil)
    }

    @Test func theSameCommandInAnotherFolderKeepsTheRowPreview() {
        let approval = display(request("r1", session: "a"))
        let session = waiting(cwd: "\(home)/Projects/other")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == nil)
    }

    @Test(arguments: ["\(home)/Projects/other", nil] as [String?])
    func aLaterHookCannotSupplyThePermissionsFolder(originalCwd: String?) throws {
        let approval = display(request("r1", session: "a"))
        let cardCwd = try #require(approval.open?.cwd)
        var session = waiting(cwd: originalCwd)
        session.apply("SubagentStart", ["agent_id": "other", "agent_type": "Explore", "cwd": cardCwd],
                      at: t0.addingTimeInterval(2))
        #expect(session.cwd == cardCwd)
        #expect(session.phase == .attention)
        #expect(session.attention?.detail == "npm test")
        #expect(RowText.approvalReference(session, visibleApproval: approval) == nil)
    }

    @Test func thePreviewMustMatchTheCardsBytes() {
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let approval = display(request("r1", session: "a", tool: "Read", input: ["file_path": composed]))
        let matching = waiting(tool: "Read", input: ["file_path": composed])
        let different = waiting(tool: "Read", input: ["file_path": decomposed])
        #expect(different.attention?.detail == composed)
        #expect(different.attention?.detail?.utf8.elementsEqual(composed.utf8) == false)
        #expect(RowText.approvalReference(matching, visibleApproval: approval) != nil)
        #expect(RowText.approvalReference(different, visibleApproval: approval) == nil)
    }

    @Test func aQuestionKeepsItsPreviewEvenWhenTheTextMatches() {
        var session = waiting()
        session.attention?.kind = .question
        let approval = display(request("r1", session: "a"))
        #expect(RowText.approvalReference(session, visibleApproval: approval) == nil)
    }

    @Test func anIncompleteOrNonPlainCardKeepsTheRowPreview() {
        let session = waiting()
        let approval = display(request("r1", session: "a", oversize: true))
        #expect(approval.open?.detail.complete == false)
        #expect(RowText.approvalReference(session, visibleApproval: approval) == nil)
        for command in ["npm test \u{200B}", "npm test\nnpm run lint", String(repeating: "x", count: 100)] {
            let input = ["command": command]
            let approval = display(request("r1", session: "a", input: input))
            #expect(approval.open?.detail.complete == true)
            #expect(RowText.approvalReference(waiting(input: input), visibleApproval: approval) == nil)
        }
    }

    @Test func theQueueRepresentsThreeSessionsAndKeepsTheSelectedSessionsAgentTree() throws {
        let demo = ApprovalDemo.queue
        let sessions = demo.store.ordered
        let ui = IslandUI()
        ui.approval = demo.display(sessions: sessions, at: t0)
        let open = try #require(ui.approval.open)
        let parent = try #require(sessions.first { $0.id == open.sessionID })
        let groups = Metrics.groups(sessions)
        ui.frozen = FrozenOrder(groups)
        let presentation = ApprovalListPresentation(ui, sessions: sessions)
        let visible = Metrics.listGroups(groups, represented: presentation.represented, frozen: ui.frozen, agentTree: ui.agentTree)

        #expect(ui.approval.position == .init(index: 1, count: 2))
        #expect(WaitingSessions.ids(in: sessions, localWaiting: ui.approval.waiting).count == 3)
        #expect(RowText.headerRight(sessions, localWaiting: ui.approval.waiting)?.text == "3 need you")
        #expect(presentation.represented == Set(sessions.map(\.id)))
        #expect(visible.flatMap(\.sessions).map(\.id) == [parent.id])
        #expect(AgentTreeLayout(session: parent, disclosure: ui.agentTree, frozen: ui.frozen).targets == [.agentTree(parent.id)])
        #expect(Metrics.contentHeight(sessions, [], frozen: ui.frozen, represented: presentation.represented)
                == Metrics.listPadTop + AgentTreeLayout.summaryHeight + Metrics.listPadBottom)
    }

    @Test func aWholeWrappedRequestCanReplaceItsOwnPreviewButKeepsOtherPromptsVisible() {
        let ui = IslandUI()
        let input = ["command": "npm test\nnpm run lint \u{200B}"]
        let card = request("r1", session: "a", input: input)
        ui.approval = display(card)
        #expect(ApprovalListPresentation(ui, sessions: [waiting(input: input)]).represented == ["a"])
        #expect(ApprovalListPresentation(ui, sessions: [waiting()]).represented.isEmpty)

        var session = AgentSession(id: "a", at: t0)
        session.apply("PreToolUse", askQuestion, at: t0.addingTimeInterval(1))
        session.apply("PermissionRequest", ["tool_name": card.tool, "tool_input": input, "cwd": card.cwd],
                      at: t0.addingTimeInterval(2))
        #expect(RowText.approvalMatchesPreview(session, request: card))
        #expect(session.openQuestions != nil)
        #expect(ApprovalListPresentation(ui, sessions: [session]).represented.isEmpty)

        ui.approval = display(request("r2", session: "a", oversize: true))
        #expect(ApprovalListPresentation(ui, sessions: [waiting()]).represented.isEmpty)
    }

    @Test func theCardNamesTheRequestingChildEvenWhenTheParentHasOtherAgents() {
        let requester = request("r1", session: "a", agentID: "worker")
        var session = waiting(agentID: "worker")
        session.apply("SubagentStart", ["agent_id": "checker", "agent_type": "Checker"], at: t0.addingTimeInterval(2))
        #expect(ApprovalCardView.requester(requester, session: session)?.display == "Explore (worker)")
        #expect(ApprovalCardView.requester(request("r2", session: "a"), session: session) == nil)
    }

    @Test func requesterLabelsEscapeHookTextForDisplayHelpAndSpeech() throws {
        let id = "worker\u{200B}"
        let requester = request("r1", session: "a", agentID: id)
        var session = waiting(agentID: id)
        let child = try #require(session.subagents.firstIndex { $0.id == id })
        session.subagents[child].type = "Check\u{202E}er\n"
        session.subagents[child].description = "A free-form description"

        let label = try #require(ApprovalCardView.requester(requester, session: session))
        #expect(label.display == "Check‹U+202E›er‹U+000A› (worker‹U+200B›)")
        for code in ["U+202E", "U+000A", "U+200B"] {
            #expect(label.spoken.contains("escaped character \(code)"))
        }
        #expect(ApprovalCardView.requester(requester, session: nil)?.display == "Subagent (worker‹U+200B›)")
    }
}

// MARK: - The drawn width of a row is the width that was measured

@MainActor
@Suite struct ApprovalCardRowWidthTests {
    init() { _ = TestEnv.support }

    private static let samples: [(String, [String: Any])] = [
        ("Bash", ["command": "npm test -- --filter RetryPolicy"]),
        ("Bash", ["command": "echo caf\u{E9} \u{202E}evil\u{200B}\u{200B}\u{200B}\u{200B} done"]),
        ("Bash", ["command": String(repeating: "abcdefghij", count: 20)]),
        ("Bash", ["command": "swift test --filter 'ClickPolicyTests|KeyPolicyTests' --parallel --enable-code-coverage --verbose --skip-build"]),
        ("Edit", ["file_path": "Sources/Bellhop/Motion.swift", "old_string": "a = 0.12", "new_string": "a = 0.08\u{200B}"]),
        ("Edit", ["file_path": "notes.md", "old_string": "na\u{EF}ve \u{2014} caf\u{E9}", "new_string": "\u{65E5}\u{672C}\u{8A9E}"]),
        ("Write", ["file_path": "a.txt", "content": lines(6)]),
        ("Bash", ["command": "npm install", "description": "network-access https://registry.npmjs.org:443"]),
        ("Bash", ["command": "ls", "time\u{200B}out": 5000, String(repeating: "key ", count: 30): true]),
    ]

    private final class Width { var value: CGFloat = 0 }

    /// The width the view draws a row at: what SwiftUI's layout gave it, read from inside the render.
    private func drawn(_ runs: [ApprovalDetail.Run]) -> CGFloat {
        let width = Width()
        let view = ApprovalRowView(runs: runs).background(GeometryReader { proxy in
            width.value = proxy.size.width
            return Color.clear
        })
        _ = ImageRenderer(content: view).cgImage
        return width.value
    }

    @Test func everyRowDrawsAtTheWidthItWasMeasuredAt() async throws {
        for (tool, input) in Self.samples {
            let detail = ApprovalDetail.render(tool: tool, input: input, cwd: "\(home)/Projects/site", oversize: false, home: home)
            let all = [detail.question] + detail.directory + detail.rows
            for runs in all {
                let measured = ApprovalDetail.width(of: runs)
                let width = drawn(runs)
                #expect(abs(width - measured) <= 0.5, "\(tool): drawn \(width) measured \(measured) for \(ApprovalDetail.spoken(runs))")
                if detail.complete {
                    #expect(width <= ApprovalDetail.boxWidth + 0.5, "\(tool): a row of a complete request is wider than the box")
                }
            }
        }
    }

    @Test func aWrappedRowIsCountedWithItsMark() async throws {
        let detail = ApprovalDetail.render(tool: "Bash", input: ["command": String(repeating: "x", count: 150)],
                                           cwd: "\(home)/p", oversize: false, home: home)
        #expect(detail.rows.count > 1)
        #expect(detail.rows.dropFirst().allSatisfy { $0.first == .wrap })
        for row in detail.rows {
            #expect(abs(drawn(row) - ApprovalDetail.width(of: row)) <= 0.5, "\(row): drawn \(drawn(row)) measured \(ApprovalDetail.width(of: row))")
        }
    }

    @Test func theTextColumnGivesTheBoxItsMeasuredWidth() async throws {
        #expect(ApprovalLayout.textColumn - 2 * ApprovalLayout.boxHorizontal == ApprovalDetail.boxWidth)
    }

    /// The brightest red channel of a row drawn on black, 0 to 255.
    private func brightest(_ runs: [ApprovalDetail.Run], gradient: Bool, contrast: Bool) throws -> Double {
        let renderer = ImageRenderer(content: ApprovalRowView(runs: runs)
            .environment(\.islandGradientActive, gradient)
            .environment(\.bellhopSnapshotContrast, contrast)
            .background(Color.black))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        // Read as sRGB bytes, so a level here is the theme's white opacity times 255.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return Double(stride(from: 0, to: image.width * image.height * 4, by: 4).map { bytes[$0] }.max() ?? 0)
    }

    /// Flat black, a gradient palette, and Increase Contrast, which also flattens a gradient.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aFieldsNameIsDrawnGreyerThanRequestText(gradient: Bool, contrast: Bool) throws {
        let text = try brightest([.text("description: ")], gradient: gradient, contrast: contrast)
        let label = try brightest([.label("description: ")], gradient: gradient, contrast: contrast)
        #expect(label > 60, "the name is drawn: \(label)")
        #expect(text - label >= 40, "name \(label) against request text \(text)")
    }
}

// MARK: - What a button is called

@MainActor
@Suite struct ApprovalCardButtonNameTests {
    init() { _ = TestEnv.support }

    private static let network: [String: Any] = ["command": "npm install",
                                                 "description": "network-access https://registry.npmjs.org:443"]

    private func name(_ verb: String, _ request: LocalRequest) -> String {
        ApprovalCardView.buttonName(verb, request)
    }

    /// The verb and the question, which every name starts with.
    private func head(_ verb: String, _ request: LocalRequest) -> String {
        "\(verb) \(ApprovalCardView.spokenQuestion(request))"
    }

    @Test(arguments: ["Allow", "Deny"])
    func aRequestOfOneRowIsNamedByIt(_ verb: String) {
        let one = request("r1", session: "a")
        #expect(name(verb, one) == head(verb, one) + ", npm test")
        let none = request("r2", session: "a", oversize: true)
        #expect(name(verb, none) == head(verb, none) + ", no details")
    }

    @Test(arguments: [(2, ", and 1 more line"), (3, ", and 2 more lines"), (20, ", and 19 more lines")])
    func aLongerRequestSaysHowManyRowsFollow(_ count: Int, _ rest: String) {
        let long = request("r1", session: "a", input: ["command": lines(count)])
        #expect(long.detail.rows.count == count)
        #expect(name("Allow", long) == head("Allow", long) + ", line 1" + rest)
        #expect(name("Deny", long) == head("Deny", long) + ", line 1" + rest)
    }

    @Test func aNetworkRequestsNameSaysThereIsMoreThanTheCommand() {
        let network = request("r1", session: "a", agent: "codex", input: Self.network)
        #expect(name("Allow", network) == head("Allow", network) + ", npm install, and 1 more line")
    }

    /// The labels VoiceOver finds on the open card.
    private func labels(_ request: LocalRequest, armed: Bool, expecting: [String]) async -> Set<String> {
        let ui = IslandUI()
        ui.approval = ApprovalDisplay(open: request, userOpened: true, armed: armed)
        let card = ApprovalCardView(request: request, display: ui.approval, session: nil, labels: RowLabels([]),
                                    ui: ui, referenceDate: nil)
            .frame(width: 540, height: 300, alignment: .top)
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopSnapshot, true)
            .transformEnvironment(\.accessibilityEnabled) { $0 = true }
        let host = NSHostingView(rootView: card)
        host.frame = CGRect(x: 0, y: 0, width: 540, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func found() -> Set<String> {
            var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: host).compactMap { $0 as? NSObject }
            var visited: Set<ObjectIdentifier> = []
            var labels: Set<String> = []
            while let node = nodes.popLast() {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                func value(_ name: String) -> Any? {
                    let selector = NSSelectorFromString(name)
                    return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
                }
                if let label = value("accessibilityLabel") as? String { labels.insert(label) }
                let children = value("accessibilityChildren") as? [Any] ?? []
                nodes += NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
            }
            return labels
        }
        // Main-queue turns until the tree is built. Bounded, so a missing label fails instead of hanging.
        for _ in 0..<200 where !found().isSuperset(of: expecting) {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        return found()
    }

    @Test(arguments: [true, false])
    func bothButtonsOfTheCardCarryThoseNames(armed: Bool) async {
        let network = request("r1", session: "a", agent: "codex", input: Self.network)
        let expected = ["Deny", "Allow"].map { head($0, network) + ", npm install, and 1 more line" }
        let found = await labels(network, armed: armed, expecting: expected)
        for label in expected { #expect(found.contains(label), "\(label) in \(found.sorted())") }
    }
}

// MARK: - The rig: a real panel, a fake coordinator, an injected clock

@MainActor
private final class CardRig {
    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    let controller: IslandController
    let pointer = Box(NSPoint(x: -5000, y: -5000))
    let clock = Box<TimeInterval>(100)
    /// Every effect in the order it happened: "decide r1 allow", "handBack s1", "jump s1".
    let events = Box<[String]>([])
    let requests: Box<[LocalRequest]>
    /// What `decide` answers; a refused decision leaves the request waiting.
    let accepts = Box(true)
    let timers = Box<[DispatchWorkItem]>([])

    var panel: IslandPanel { controller.islandPanel! }
    var ui: IslandUI { controller.ui }
    var decisions: [String] { events.value.filter { $0.hasPrefix("decide") } }

    private static let iconsOff: Void = { AgentIcons.shared.enabled = false }()
    private static let layoutPassLimit = 240

    /// A rig with the island opened the way `opener` says, and its card laid out.
    static func make(_ list: [LocalRequest], sessions: [String]? = nil, opener: Opener? = .click,
                     agents: [String: String] = [:], pids: [String: Int] = [:], display: DisplayInfo? = nil) async throws -> CardRig {
        let rig = CardRig(list, sessions: sessions, agents: agents, pids: pids, display: display)
        if let opener {
            rig.controller.set(.expanded, opener: opener)
            try await rig.settle {
                let card: IslandTarget = rig.ui.approval.userOpened ? .approvalCard : .approval(.claim)
                return rig.ui.targets.contains { $0.target == card }
                    || (list.isEmpty && rig.ui.targets.contains { $0.target.inList })
            }
            try await rig.settleStable()
        }
        return rig
    }

    private init(_ list: [LocalRequest], sessions: [String]?, agents: [String: String], pids: [String: Int], display: DisplayInfo?) {
        _ = TestEnv.support
        Self.iconsOff
        requests = Box(list)
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        let c = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                 taskUsage: tempTaskUsage())
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        if let display { c.layoutScreens = { [display] } }
        controller = c
        let (pointer, clock, events, requests, accepts, timers) = (pointer, clock, events, requests, accepts, timers)
        c.pointerLocation = { pointer.value }
        c.uptime = { clock.value }
        c.scheduleClose = { _, _ in }
        c.scheduleArm = { _, work in timers.value.append(work) }
        c.runHooks = { _, _ in }
        c.runJump = { session, done in
            events.value.append("jump \(session.id)")
            done(nil)
        }
        c.approvals = LocalApprovals(
            requests: { requests.value },
            decide: { id, decision in
                events.value.append("decide \(id) \(decision == .allow ? "allow" : "deny")")
                guard accepts.value else { return false }
                requests.value.removeAll { $0.id == id }
                return true
            },
            handBack: { id in
                events.value.append("handBack \(id)")
                requests.value.removeAll { $0.sessionID == id }
            })
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
        let settings = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { true })
        c.soundStore = settings
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: settings, library: library, output: RecordingOutput())
        c.buildWindow()
        c.islandPanel?.ordersFront = false
        c.islandPanel?.setFrame(NSRect(origin: c.islandPanel!.frame.origin, size: Metrics.panelSize(notch: c.ui.notch)), display: true)
        if display != nil, let host = c.islandPanel?.contentView as? IslandHostingView {
            // The in-place click tests keep real SwiftUI target frames, without display-link animation on a hidden window.
            host.rootView = AnyView(host.rootView.transaction {
                $0.animation = nil
                $0.disablesAnimations = true
            })
        }
        c.connectStore()
        let ids = sessions ?? Array(Set(list.map(\.sessionID))).sorted()
        for (i, id) in ids.enumerated() {
            var e = envelope("SessionStart", session: id, ts: Double(i + 1), pid: pids[id], cwd: "\(home)/Projects/site")
            if let agent = agents[id] { e["agent"] = agent }
            store.ingest(e)
        }
        // The live coordinator reports waiting requests even while the island is collapsed.
        c.approvalsChanged()
    }

    /// One main-queue turn after everything already queued: the controller's hops run in it.
    func turn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    /// An offscreen panel can skip AppKit's normal layout pass. Lay out the real host and let the
    /// controller receive its queued frame reports. The sleep leaves room for SwiftUI transitions.
    private func layoutTurn() async throws {
        try await Task.sleep(nanoseconds: 5_000_000)
        if let host = panel.contentView {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }
        await turn()
    }

    private var layoutState: String {
        let frames = ui.targets.map { "\($0.target) at \($0.rect)" }
        return "mode=\(ui.mode), peek=\(ui.peekSubject as Any), notice=\(ui.permissionNotification?.id as Any), "
            + "review=\(ui.permissionReview?.id as Any), open=\(ui.approval.open?.id as Any), armed=\(ui.approval.armed), "
            + "userOpened=\(controller.userOpened), displayUserOpened=\(ui.approval.userOpened), occluded=\(ui.occluded), "
            + "panel=\(panel.frame), targets=\(frames)"
    }

    /// Waits for the frames the view reports, with a finite budget of layout passes.
    func settle(_ condition: String = "the expected layout to appear", sourceLocation: SourceLocation = #_sourceLocation,
                _ until: () -> Bool) async throws {
        for _ in 0..<Self.layoutPassLimit {
            if until() { return }
            try await layoutTurn()
        }
        try #require(until(), "Waited for \(condition). \(layoutState)", sourceLocation: sourceLocation)
    }

    /// Until the frames stop changing. It waits on state within the layout-pass budget.
    func settleStable(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var last = ui.targets, same = 0
        for _ in 0..<Self.layoutPassLimit {
            try await layoutTurn()
            same = ui.targets == last ? same + 1 : 0
            if same == 6 { return }
            last = ui.targets
        }
        try #require(same == 6, "Target frames never settled. \(layoutState)", sourceLocation: sourceLocation)
    }

    func frame(_ target: IslandTarget) -> CGRect? { ui.targets.first { $0.target == target }?.rect }

    /// Where the view put a target; a test that needs it fails here, not on a missing value later.
    func rect(_ target: IslandTarget, sourceLocation: SourceLocation = #_sourceLocation) throws -> CGRect {
        try #require(frame(target), "No \(target) on screen. \(layoutState)", sourceLocation: sourceLocation)
    }

    func permissionRow(_ target: IslandTarget, sourceLocation: SourceLocation = #_sourceLocation) async throws -> CGRect {
        func row() -> CGRect? { ui.targets.first { $0.target == target && $0.rect.height == Metrics.decisionPeekRow }?.rect }
        try await settle("permission notification row \(target)", sourceLocation: sourceLocation) { row() != nil }
        try await settleStable(sourceLocation: sourceLocation)
        return try #require(row(), "No permission notification row. \(layoutState)", sourceLocation: sourceLocation)
    }

    /// The card is on screen and armed or not as the test expects, so a refusal below means the rules
    /// refused and not that nothing was there to answer.
    func requireCard(armed: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try #require(frame(.approvalCard) != nil, "No card on screen. \(layoutState)", sourceLocation: sourceLocation)
        try #require(ui.approval.armed == armed, "Expected armed=\(armed). \(layoutState)", sourceLocation: sourceLocation)
    }

    /// A second goes by, and the timer the controller set for the end of it fires.
    func armTheCard(settleAfter: Bool = true, requireArmed: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        // Until the card is laid out and still: a frame that moves after the second starts restarts it.
        if requireArmed {
            try await settle("the approval card before advancing the arming clock", sourceLocation: sourceLocation) { frame(.approvalCard) != nil }
        }
        if settleAfter { try await settleStable(sourceLocation: sourceLocation) }
        clock.value += ApprovalArming.delay + 0.01
        for work in timers.value where !work.isCancelled { work.perform() }
        timers.value = []
        if settleAfter { try await settleStable(sourceLocation: sourceLocation) }
        if requireArmed { try requireCard(armed: true, sourceLocation: sourceLocation) }
    }

    func advance(_ seconds: TimeInterval) { clock.value += seconds }

    /// The user moving the pointer to a screen position: a mouse-moved event, on the island's own view
    /// unless `report` is the global monitor's handler. `controller.refreshPointer()` is what the island
    /// does by itself, and is no move.
    func move(to screen: NSPoint, report: ((NSEvent) -> Void)? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        pointer.value = screen
        guard let host = panel.contentView as? IslandHostingView,
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: panel.convertPoint(fromScreen: screen),
                                             modifierFlags: [], timestamp: clock.value, windowNumber: panel.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else {
            Issue.record("No mouse-moved event for the island", sourceLocation: sourceLocation)
            return
        }
        if let report { report(event) } else { host.mouseMoved(with: event) }
    }

    /// The user moving the pointer one point to the right.
    func nudge(sourceLocation: SourceLocation = #_sourceLocation) {
        move(to: NSPoint(x: pointer.value.x + 1, y: pointer.value.y), sourceLocation: sourceLocation)
    }

    /// Island coordinates, top-left origin.
    func screenPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        panel.convertPoint(toScreen: windowPoint(CGPoint(x: x, y: y)))
    }

    /// The user moving the pointer to a point of the island.
    func point(_ x: CGFloat, _ y: CGFloat) { move(to: screenPoint(x, y)) }

    private func windowPoint(_ p: CGPoint) -> CGPoint {
        let view = panel.contentView!
        return view.convert(CGPoint(x: p.x, y: view.isFlipped ? p.y : view.bounds.height - p.y), to: nil)
    }

    func pointOn(_ target: IslandTarget) throws {
        let r = try rect(target)
        point(r.midX, r.midY)
    }

    func click(_ target: IslandTarget, count: Int = 1) throws {
        let r = try rect(target)
        try click(at: CGPoint(x: r.midX, y: r.midY), count: count)
    }

    func click(at p: CGPoint, count: Int = 1) throws {
        try #require(panel.contentView != nil)
        point(p.x, p.y)
        controller.click(inWindow: windowPoint(p), timestamp: clock.value, clickCount: count)
    }

    func chord(isRepeat: Bool = false) {
        controller.key(keyCode: 36, characters: "\r", modifiers: .command, isRepeat: isRepeat)
    }

    func denyChord() { controller.key(keyCode: 2, characters: "d", modifiers: .command) }

    /// The card ready for a chord: armed, a touch in this open, focus on the card.
    func readyForChord() async throws {
        try await armTheCard()
        controller.key(keyCode: 125, characters: nil)
    }

    func reopen() async throws {
        controller.set(.collapsed)
        try await settleStable()
        controller.set(.expanded, opener: .click)
        try await settle { self.frame(.approvalCard) != nil }
        try await settleStable()
    }
}

private func one() -> [LocalRequest] { [request("r1", session: "a")] }

private func notificationDisplay(height: CGFloat = 900, x: CGFloat = 0) -> DisplayInfo {
    DisplayInfo(frame: CGRect(x: x, y: 0, width: 1512, height: height),
                visibleFrame: CGRect(x: x, y: 0, width: 1512, height: height - 37),
                safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656)
}

// MARK: - A panel that moves on screen

@MainActor
@Suite struct ApprovalCardPanelMoveTests {
    private final class MenuBarItem: StatusItemPresenting {
        var anchorFrame: CGRect? = CGRect(x: 700, y: 876, width: 40, height: 24)
        func update(_ content: StatusItemContent) {}
        func setHighlighted(_ on: Bool) {}
        func popUp(_ menu: NSMenu) {}
        func remove() {}
    }

    /// The display the rig opens on, moved `x` to the right.
    private func laptop(x: CGFloat) -> DisplayInfo {
        var display = DisplayGeometryTests.notchLaptop
        display.frame.origin.x = x
        display.visibleFrame.origin.x = x
        return display
    }

    @Test(arguments: [false, true])
    func movingTheDisplayMakesAnArmedCardWaitAgain(keyboardFirst: Bool) async throws {
        let rig = try await CardRig.make(one())
        if keyboardFirst { try await rig.readyForChord() } else { try await rig.armTheCard() }
        let card = try rig.rect(.approvalCard)
        let origin = rig.panel.frame.origin
        rig.controller.layoutScreens = { [laptop(x: 500)] }
        rig.controller.screensChanged()
        #expect(rig.panel.frame.origin.x == origin.x + 500)
        #expect(try rig.rect(.approvalCard) == card, "the move shows only in screen coordinates")
        #expect(!rig.ui.approval.armed)
        #expect(rig.timers.value.contains { !$0.isCancelled }, "the move itself sets the redraw")
        rig.chord()
        rig.denyChord()
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.deny("r1")))
        #expect(rig.events.value.isEmpty)
        rig.advance(ApprovalArming.delay - 0.1)
        rig.chord()
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .buttonClick)
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        if !keyboardFirst {
            rig.chord()
            #expect(rig.events.value.isEmpty, "the second passed, but the user has not moved to the card")
            rig.controller.key(keyCode: 125, characters: nil)
        }
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerTheMovedIslandSlidUnderIsNotATouch() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        // Where the card will be; the pointer goes there while the island is still elsewhere.
        rig.move(to: NSPoint(x: rig.panel.frame.minX + 2000 + card.midX, y: rig.panel.frame.maxY - card.midY))
        rig.controller.layoutScreens = { [laptop(x: 2000)] }
        rig.controller.screensChanged()
        try await rig.settleStable()
        #expect(rig.ui.hovered == .approvalCard, "the pointer is on the card, so focus is there")
        try await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value.isEmpty, "the first move after the displays change may be theirs, not the user's")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// The window holds whole points, so a display whose centre falls between them asks for a frame
    /// the panel never takes.
    @Test(arguments: [false, true])
    func aScreenNotificationThatMovesNothingLeavesTheCardArmed(betweenPoints: Bool) async throws {
        var display = laptop(x: 0)
        if betweenPoints { display.auxiliaryLeftWidth = 663; display.auxiliaryRightWidth = 664 }
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.layoutScreens = { [display] }
        rig.controller.screensChanged()
        try #require((rig.panel.frame.midX != DisplayGeometry.placement(on: display).centerX) == betweenPoints)
        rig.controller.set(.expanded, opener: .click)
        try await rig.readyForChord()
        let frame = rig.panel.frame
        rig.controller.screensChanged()
        #expect(rig.panel.frame == frame)
        #expect(rig.ui.approval.armed)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// Nothing is on screen with no display, and the second starts again when one is back.
    @Test func withNoDisplayTheCardIsNotArmedAndWaitsAgain() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        try await rig.readyForChord()
        let frame = rig.panel.frame
        rig.controller.layoutScreens = { [] }
        rig.controller.screensChanged()
        func tryToDecide() {
            rig.chord()
            rig.denyChord()
            rig.controller.performApproval(.allow("r1"), input: .buttonClick)
            rig.controller.performApproval(.deny("r1"), input: .accessibilityPress)
        }
        #expect(!rig.ui.approval.armed)
        tryToDecide()
        #expect(rig.events.value.isEmpty)

        // Another session asks while there is still no display, which reads the card again.
        rig.requests.value.append(request("r2", session: "b"))
        rig.controller.approvalsChanged()
        try #require(rig.ui.approval.stubs.map(\.id) == ["r2"])
        try await rig.armTheCard(requireArmed: false)
        #expect(!rig.ui.approval.armed)
        tryToDecide()
        #expect(rig.events.value.isEmpty)

        rig.controller.layoutScreens = { [DisplayGeometryTests.notchLaptop] }
        rig.controller.screensChanged()
        #expect(rig.panel.frame == frame, "the display is back where it was")
        #expect(!rig.ui.approval.armed)
        rig.advance(ApprovalArming.delay - 0.1)
        tryToDecide()
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value.isEmpty, "the card came back as a new one, so the user moves to it again")
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 126, characters: nil)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// macOS can move a window itself when the displays change, before it says that they did.
    @Test(arguments: [false, true])
    func aPanelTheSystemMovedFirstStillWaitsAgain(toTheNewPlace: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let origin = rig.panel.frame.origin
        rig.panel.setFrameOrigin(NSPoint(x: origin.x + 500, y: origin.y))
        if toTheNewPlace { rig.controller.layoutScreens = { [laptop(x: 500)] } }
        rig.controller.screensChanged()
        #expect(rig.panel.frame.origin.x == origin.x + (toTheNewPlace ? 500 : 0))
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// The panel under the menu bar item is placed again by a screen change and by an open.
    @Test(arguments: [true, false])
    func aMenuBarPanelThatMovesWithItsItemWaitsAgain(byScreenChange: Bool) async throws {
        let item = MenuBarItem()
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.layoutScreens = { [DisplayGeometryTests.plainLaptop] }
        rig.controller.makeStatusItem = { _ in item }
        rig.controller.showsStatusItem = true
        rig.controller.screensChanged()
        rig.controller.statusItemClicked(secondary: false)
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        let origin = rig.panel.frame.origin
        item.anchorFrame = item.anchorFrame?.offsetBy(dx: -100, dy: 0)
        if byScreenChange { rig.controller.screensChanged() } else { rig.controller.set(.expanded, opener: .click) }
        #expect(rig.panel.frame.origin.x == origin.x - 100)
        #expect(try rig.rect(.approvalCard) == card)
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.deny("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// The screen position of the card's middle where the panel is now.
    private func onScreen(_ card: CGRect, _ rig: CardRig) -> NSPoint {
        NSPoint(x: rig.panel.frame.minX + card.midX, y: rig.panel.frame.maxY - card.midY)
    }

    /// A display goes, macOS puts the pointer on the card, and the panel stays where it is.
    @Test func aPointerADisplayChangePutsOnTheCardIsNotATouch() async throws {
        var external = DisplayGeometryTests.plainLaptop
        external.frame.origin.x = 5000
        external.visibleFrame.origin.x = 5000
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.layoutScreens = { [DisplayGeometryTests.notchLaptop, external] }
        rig.controller.screensChanged()
        rig.pointer.value = NSPoint(x: 5400, y: 300)
        rig.controller.set(.expanded, opener: .hotKey)
        try await rig.armTheCard()
        let frame = rig.panel.frame
        rig.pointer.value = onScreen(try rig.rect(.approvalCard), rig)
        rig.controller.layoutScreens = { [DisplayGeometryTests.notchLaptop] }
        rig.controller.screensChanged()
        try #require(rig.panel.frame == frame)
        #expect(!rig.ui.approval.armed, "a display went")
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard, "the pointer is on the card, so focus is there")
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value.isEmpty, "the first move after the displays change may be theirs, not the user's")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aScreenNotificationThatFindsThePointerMovedDropsItsTouchAndKeepsTheCardArmed() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        try rig.pointOn(.approvalCard)
        // macOS moved the pointer along the card: the place is the same, and no event says so.
        rig.pointer.value.x += 20
        rig.controller.screensChanged()
        #expect(rig.ui.approval.armed)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// macOS posts the screen notification for much more than a change of place, HDR headroom included.
    @Test(arguments: [false, true])
    func screenNotificationsThatMoveNothingLeaveTheUsersMoveStanding(betweenMoves: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        if betweenMoves {
            rig.controller.screensChanged()
            try rig.pointOn(.approvalCard)
            rig.controller.screensChanged()
        } else {
            try rig.pointOn(.approvalCard)
            for _ in 0..<5 { rig.controller.screensChanged() }
        }
        #expect(rig.ui.approval.armed)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    enum AfterVoiceOver: CaseIterable { case nothingMoves, theIslandMoves, thePointerIsMoved }

    /// VoiceOver can follow the pointer, so its touch goes when the pointer's would.
    @Test(arguments: AfterVoiceOver.allCases)
    func aDisplayChangeTakesBackAVoiceOverTouch(_ change: AfterVoiceOver) async throws {
        let rig = try await CardRig.make(one())
        rig.controller.voiceOverArmsChord = true
        try await rig.armTheCard()
        func voiceOverMovesOntoTheCard() async {
            rig.ui.onApprovalVoiceOver?(true, true)
            await rig.turn()
        }
        await voiceOverMovesOntoTheCard()
        switch change {
        case .nothingMoves: break
        case .theIslandMoves: rig.controller.layoutScreens = { [laptop(x: 500)] }
        case .thePointerIsMoved: rig.pointer.value = NSPoint(x: -3000, y: -3000)
        }
        rig.controller.screensChanged()
        try await rig.armTheCard()
        if change != .nothingMoves {
            rig.chord()
            rig.denyChord()
            #expect(rig.events.value.isEmpty)
            await voiceOverMovesOntoTheCard()
        }
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// macOS can move the window before it says the displays changed, and a pointer that did not move
    /// then reads another position.
    @Test(arguments: [false, true])
    func aSampleBetweenTheMoveAndTheNotificationIsNoTouch(fromAnEvent: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let origin = rig.panel.frame.origin
        rig.panel.setFrameOrigin(NSPoint(x: origin.x + 500, y: origin.y))
        let there = onScreen(try rig.rect(.approvalCard), rig)
        if fromAnEvent {
            rig.move(to: there)
        } else {
            rig.pointer.value = there
            rig.controller.refreshPointer()
        }
        try #require(rig.ui.hovered == .approvalCard)
        #expect(!rig.ui.approval.armed, "the panel's move is seen before the sample is judged")
        rig.chord()
        rig.controller.layoutScreens = { [laptop(x: 500)] }
        rig.controller.screensChanged()
        try await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
    }

    /// The window or a display has moved and nothing has said so: a press and the chord are refused all
    /// the same, for an approval in the list too.
    @Test(arguments: [false, true])
    func aDecisionLooksForAMoveThatNothingHasReported(theDisplaysOnly: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        if theDisplaysOnly {
            rig.controller.layoutScreens = { [laptop(x: 500)] }
        } else {
            rig.panel.setFrameOrigin(NSPoint(x: rig.panel.frame.minX + 500, y: rig.panel.frame.minY))
        }
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.deny("r1")))
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        #expect(!rig.ui.approval.armed)
        rig.advance(ApprovalArming.delay - 0.1)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"], "a key's touch stays through the move")
    }

    /// Equal displays and the menu bar item: another display takes the same coordinates, so the panel
    /// reads the same frame on another screen.
    @Test(arguments: [true, false])
    func anotherDisplayAtTheSameCoordinatesMakesTheCardWaitAgain(withASecondBeside: Bool) async throws {
        let item = MenuBarItem()
        var main = DisplayGeometryTests.plainLaptop
        main.id = 1
        var other = main
        other.id = 2
        var beside = other
        beside.frame.origin.x += main.frame.width
        beside.visibleFrame.origin.x += main.frame.width
        let before = withASecondBeside ? [main, beside] : [main]
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.layoutScreens = { before }
        rig.controller.makeStatusItem = { _ in item }
        rig.controller.showsStatusItem = true
        rig.controller.screensChanged()
        rig.controller.statusItemClicked(secondary: false)
        try await rig.armTheCard()
        let frame = rig.panel.frame
        rig.controller.layoutScreens = { [other] }
        rig.controller.screensChanged()
        #expect(rig.panel.frame == frame, "the coordinates are the same")
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// Everyday use: open, move onto the card, wait a second, Command-Return, while another session
    /// goes on working. The item's anchor falls between points, which the window rounds.
    @Test(arguments: [false, true])
    func aMoveOntoTheCardAnswersWhileAnotherSessionUpdates(menuBar: Bool) async throws {
        let item = MenuBarItem()
        let rig = try await CardRig.make(one(), sessions: ["a", "b"], opener: nil)
        if menuBar {
            item.anchorFrame = CGRect(x: 700.25, y: 876, width: 40, height: 24)
            rig.controller.layoutScreens = { [DisplayGeometryTests.plainLaptop] }
            rig.controller.makeStatusItem = { _ in item }
            rig.controller.showsStatusItem = true
            rig.controller.screensChanged()
            // The item moves while the island is closed, so opening moves the panel.
            item.anchorFrame = item.anchorFrame?.offsetBy(dx: -100, dy: 0)
            rig.controller.statusItemClicked(secondary: false)
        } else {
            rig.controller.set(.expanded, opener: .click)
        }
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        if menuBar { try #require(rig.panel.frame.midX != item.anchorFrame?.midX) }
        try rig.pointOn(.approvalCard)
        rig.controller.store.ingest(envelope("PreToolUse", session: "b", ts: 10, extra: ["tool_name": "Bash"]))
        rig.advance(0.5)
        rig.requests.value.append(request("r2", session: "b"))
        rig.controller.approvalsChanged()
        try await rig.armTheCard()
        let frame = rig.panel.frame
        rig.controller.set(.expanded, opener: .click)  // places the panel again
        #expect(rig.panel.frame == frame)
        #expect(rig.ui.approval.armed, "placing the panel where it is restarts nothing")
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A move with no request waiting is taken in when it happens, not held against the next card.
    @Test func aDisplayMoveBeforeARequestArrivesDoesNotCostTheUsersNextMove() async throws {
        let rig = try await CardRig.make([], sessions: ["a"])
        rig.controller.layoutScreens = { [laptop(x: 500)] }
        rig.controller.screensChanged()
        try await rig.settleStable()
        rig.nudge()
        rig.requests.value = one()
        rig.controller.approvalsChanged()
        try await rig.armTheCard()
        try rig.pointOn(.approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A click's touch outlasts a display change only while the highlight does, and a panel that leaves
    /// the pointer behind takes the highlight.
    @Test func aClickedCardThatMovesOffThePointerIsNotAnsweredByTheChord() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        try rig.click(at: CGPoint(x: card.midX, y: card.minY + 20))
        try #require(rig.ui.hovered == .approvalCard)
        rig.controller.layoutScreens = { [laptop(x: 500)] }
        rig.controller.screensChanged()
        try await rig.armTheCard()
        #expect(rig.ui.hovered == nil, "the card is no longer under the pointer")
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.controller.key(keyCode: 125, characters: nil)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A press outlasts a display change that leaves the panel and the pointer where they were, and the
    /// card still waits its second again.
    @Test func aClickedCardThatStaysPutThroughADisplayChangeAnswersAfterAnotherSecond() async throws {
        var external = DisplayGeometryTests.plainLaptop
        external.frame.origin.x = 5000
        external.visibleFrame.origin.x = 5000
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.layoutScreens = { [DisplayGeometryTests.notchLaptop, external] }
        rig.controller.screensChanged()
        rig.controller.set(.expanded, opener: .click)
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        try rig.click(at: CGPoint(x: card.midX, y: card.minY + 20))
        let frame = rig.panel.frame
        rig.controller.layoutScreens = { [DisplayGeometryTests.notchLaptop] }
        rig.controller.screensChanged()
        try #require(rig.panel.frame == frame)
        #expect(!rig.ui.approval.armed, "a display went")
        rig.chord()
        rig.advance(ApprovalArming.delay - 0.1)
        rig.chord()
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// The panel moving under a resting pointer changes where the pointer is in the island, which takes
    /// the highlight from the keyboard as a pointer move does.
    @Test func aPanelThatMovesUnderAPointerInTheHeaderTakesTheKeysHighlight() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.point(rig.panel.frame.width / 2, rig.ui.notch.height / 2)
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.controller.layoutScreens = { [laptop(x: 60)] }
        rig.controller.screensChanged()
        try await rig.armTheCard()
        #expect(rig.ui.hovered == nil)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }
}

// MARK: - A touch belongs to the card

@MainActor
@Suite struct ApprovalCardTouchTests {
    /// A point of the header with no control in it: the camera housing.
    private func header(_ rig: CardRig) -> CGPoint {
        CGPoint(x: rig.panel.frame.width / 2, y: rig.ui.notch.height / 2)
    }

    /// Command-Return and Command-D do nothing for an armed card, until the pointer moves on it: once,
    /// or twice after the displays changed.
    private func expectNoTouch(_ rig: CardRig, displaysChanged: Bool = false,
                               sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await rig.settleStable()
        #expect(rig.ui.hovered == .approvalCard, "the pointer is on the card, so focus is there",
                sourceLocation: sourceLocation)
        try await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty, sourceLocation: sourceLocation)
        if displaysChanged {
            rig.nudge(sourceLocation: sourceLocation)
            rig.chord()
            #expect(rig.events.value.isEmpty, sourceLocation: sourceLocation)
        }
        rig.nudge(sourceLocation: sourceLocation)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"], sourceLocation: sourceLocation)
    }

    /// A notice is the row that can move the card: it arrives above it or leaves. The list is at its
    /// full height, so the island keeps its size.
    @Test(arguments: [true, false])
    func aCardThatARowMovesUnderAStillPointerIsNotTouched(noticeArrives: Bool) async throws {
        let rig = try await CardRig.make(one(), sessions: ["a"] + (1...12).map { "s\($0)" })
        if !noticeArrives {
            rig.ui.notices.raise(.restartAfterUpdate)
            try await rig.settleStable()
        }
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        // Just past the edge the card is about to cross.
        rig.point(card.midX, noticeArrives ? card.maxY + 8 : card.minY - 8)
        try #require(rig.ui.hovered != .approvalCard)
        if noticeArrives {
            rig.ui.notices.raise(.restartAfterUpdate)
        } else {
            rig.ui.notices.clear(.restartAfterUpdate)
        }
        try await rig.settle("the card to move") { rig.frame(.approvalCard).map { $0.minY != card.minY } == true }
        try await expectNoTouch(rig)
    }

    @Test(arguments: [true, false])
    func aPointerThatWasInTheHeaderIsNotATouchWhenTheIslandMovesTheCardUnderIt(restedThere: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        let spot = header(rig)
        rig.point(spot.x, spot.y)
        var display = DisplayGeometryTests.notchLaptop
        if restedThere {
            // The display, and the island with it, goes up until the card is under the pointer.
            let rise = card.midY - spot.y
            display.frame.origin.y += rise
            display.visibleFrame.origin.y += rise
        } else {
            display.frame.origin.x += 2000
            rig.move(to: NSPoint(x: rig.panel.frame.minX + 2000 + card.midX, y: rig.panel.frame.maxY - card.midY))
        }
        rig.controller.layoutScreens = { [display] }
        rig.controller.screensChanged()
        try await expectNoTouch(rig, displaysChanged: true)
    }

    /// A highlight that is on the card without the user having moved it there is set by hand here.
    @Test func aClickInTheHeaderLeavesNoTouch() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        let spot = header(rig)
        rig.point(spot.x, spot.y)
        try #require(rig.controller.hit(spot) == nil)
        rig.ui.keyHighlighted = true
        rig.ui.hovered = .approvalCard
        try rig.click(at: spot)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
    }

    /// Layouts, updates and timers read the pointer too, and what they find may have been put there by
    /// something else.
    @Test func aPointerTheIslandOnlyReadIsNoTouchUntilTheUserMovesIt() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        for p in [CGPoint(x: card.midX, y: card.midY), header(rig), CGPoint(x: card.midX, y: card.minY + 20)] {
            rig.pointer.value = rig.screenPoint(p.x, p.y)
            rig.controller.refreshPointer()
        }
        rig.controller.store.ingest(envelope("PreToolUse", session: "b", ts: 10, extra: ["tool_name": "Bash"]))
        try await rig.settleStable()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        // The event for the place the island had already read still counts.
        rig.move(to: rig.pointer.value)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// While the panel ignores the mouse its tracking area is silent, and the global monitor's report is
    /// the only one of the move.
    @Test func aMoveOnlyTheGlobalMonitorReportsIsTheUsers() async throws {
        let rig = try await CardRig.make(one())
        var monitors: [(mask: NSEvent.EventTypeMask, handler: (NSEvent) -> Void)] = []
        rig.controller.addGlobalMonitor = { mask, handler in
            monitors.append((mask, handler))
            return nil
        }
        rig.controller.installMonitors()
        let moved = try #require(monitors.first { $0.mask == .mouseMoved }).handler
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        let spot = rig.screenPoint(card.midX, card.midY)
        rig.pointer.value = spot
        rig.controller.refreshPointer()
        rig.chord()
        #expect(rig.events.value.isEmpty, "the island reading the pointer there is no move")
        rig.move(to: spot, report: moved)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// Focus Bellhop put on the card is not the user's, and neither is a move elsewhere in the island.
    @Test func voiceOverFocusBellhopPlacedAndAPointerMoveOffTheCardDoNotAllow() async throws {
        let rig = try await CardRig.make(one())
        rig.controller.voiceOverArmsChord = true
        try await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, false)
        await rig.turn()
        let spot = header(rig)
        rig.point(spot.x, spot.y)
        rig.nudge()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        try rig.pointOn(.approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// VoiceOver focus that Bellhop placed stays on the card while an arrow steps from one row to another.
    @Test func anArrowBetweenRowsIsNoMoveToTheCardThatVoiceOverFocusStaysOn() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        rig.controller.voiceOverArmsChord = true
        try await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, false)
        await rig.turn()
        // The pointer puts the highlight on a row, so the arrow steps from there and never crosses the card.
        try rig.pointOn(.jump("a"))
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .jump("b"))
        try await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.controller.key(keyCode: 126, characters: nil)
        rig.controller.key(keyCode: 126, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"], "an arrow onto the card is a move to it")
    }

    /// VoiceOver focus that Bellhop placed stays on the card while the keys take the highlight off it.
    @Test func anArrowOffTheCardTakesBackTheMoveToItWhileVoiceOverFocusStaysThere() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        rig.controller.voiceOverArmsChord = true
        try await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, false)
        await rig.turn()
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .jump("a"))
        try await rig.armTheCard()
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.controller.key(keyCode: 126, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A highlight can be left on the card while the pointer is elsewhere; it is set by hand here. A move
    /// outside the panel does not take it away, and is no move to the card.
    @Test func aPointerMovingOutsideThePanelDoesNotTouchAHighlightedCard() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.ui.keyHighlighted = true
        rig.ui.hovered = .approvalCard
        rig.nudge()
        rig.nudge()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
    }

    /// The highlight is on a row, where the keyboard put it, when the user first moves onto the card.
    @Test func theFirstMoveOntoTheCardCountsWhileTheHighlightIsOnARow() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        try await rig.armTheCard()
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .jump("a"))
        try rig.pointOn(.approvalCard)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aClickOnTheCardUnderAPointerThatRestedThereIsAMoveToIt() async throws {
        let probe = try await CardRig.make(one())
        let card = try probe.rect(.approvalCard)
        let spot = CGPoint(x: card.midX, y: card.minY + 20)
        let rig = try await CardRig.make(one(), opener: nil)
        rig.pointer.value = rig.screenPoint(spot.x, spot.y)
        rig.controller.set(.expanded, opener: .hotKey)
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value.isEmpty, "the island opened under a pointer that did not move")
        try rig.click(at: spot)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func leftFromTheAgentLineBackToTheCardIsAMoveToIt() async throws {
        let rig = try await CardRig.make(one(), opener: nil)
        let store = rig.controller.store
        store.ingest(envelope("SubagentStart", session: "a", ts: 10, extra: ["agent_id": "w", "agent_type": "Explore"]))
        store.ingest(envelope("PermissionRequest", session: "a", ts: 11, cwd: "\(home)/Projects/site",
                              extra: ["tool_name": "Bash", "tool_input": ["command": "npm test"]]))
        rig.controller.set(.expanded, opener: .hotKey)
        try await rig.armTheCard()
        for _ in 0..<8 where rig.ui.hovered != .agentTree("a") {
            rig.controller.key(keyCode: 125, characters: nil)
        }
        try #require(rig.ui.hovered == .agentTree("a"))
        rig.chord()
        #expect(rig.events.value.isEmpty, "the highlight is off the card")
        rig.controller.key(keyCode: 123, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test(arguments: [false, true])
    func theTouchStaysThroughWhatChangesElsewhere(keyboard: Bool) async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b", "c", "d"])
        try await rig.armTheCard()
        if keyboard {
            rig.controller.key(keyCode: 125, characters: nil)
        } else {
            try rig.pointOn(.approvalCard)
        }
        try #require(rig.ui.hovered == .approvalCard)
        let store = rig.controller.store
        store.ingest(envelope("PreToolUse", session: "b", ts: 10, extra: ["tool_name": "Bash"]))
        try await rig.settleStable()
        rig.requests.value.append(request("r2", session: "b"))
        rig.controller.approvalsChanged()
        try #require(rig.ui.approval.stubs.map(\.id) == ["r2"])
        try await rig.settleStable()
        rig.controller.approvalsChanged()
        rig.ui.showsJumpHints.toggle()
        try await rig.settleStable()
        rig.controller.perform(.sessionDetails("c"))
        try #require(rig.ui.sessionDetails["c"] != nil)
        try await rig.settleStable()
        rig.controller.dismissSession("d")
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }
}

// MARK: - The card's size and where it sits

@MainActor
@Suite struct ApprovalCardGeometryTests {
    private func shape(_ r: LocalRequest) -> CGFloat {
        ApprovalLayout.cardHeight(directoryRows: r.detail.directory.count, detailRows: r.detail.rows.count,
                                  complete: r.detail.complete)
    }

    @Test(arguments: [1, 3, ApprovalDetail.maxRows])
    func theCardIsAsTallAsItsRowsSay(rows: Int) async throws {
        let r = request("r1", session: "a", input: ["command": lines(rows)])
        #expect(r.detail.rows.count == rows)
        #expect(r.canAllow)
        let rig = try await CardRig.make([r])
        let card = try rig.rect(.approvalCard)
        #expect(abs(card.height - shape(r)) <= 0.5, "\(card.height) vs \(shape(r))")
        #expect(abs(card.minY - (rig.ui.notch.height + ApprovalLayout.blockTop)) <= 0.5)
        #expect(Metrics.frameSize(.expanded, rig.ui, rig.controller.store.ordered, []).height <= Metrics.panelSize(notch: rig.ui.notch).height)
    }

    @Test func aRequestTooLongToShowWholeHasItsNoticeLine() async throws {
        let r = request("r1", session: "a", tool: "Write", input: ["file_path": "f.txt", "content": lines(ApprovalDetail.maxRows + 10)])
        #expect(!r.canAllow)
        let rig = try await CardRig.make([r])
        let card = try rig.rect(.approvalCard)
        #expect(abs(card.height - shape(r)) <= 0.5)
        #expect(card.height > ApprovalLayout.cardHeight(directoryRows: 1, detailRows: ApprovalDetail.maxRows, complete: true))
        try await rig.armTheCard()
        #expect(rig.frame(.approval(.deny("r1"))) != nil)
        #expect(rig.frame(.approval(.allow("r1"))) == nil, "an incomplete request has no Allow button")
        #expect(rig.frame(.approval(.terminal("a"))) != nil)
    }

    @Test(arguments: [false, true])
    func theTerminalTargetIsAsTallAsAButtonAndAClickOnItAnswersInTheTerminal(incomplete: Bool) async throws {
        let r = incomplete
            ? request("r1", session: "a", tool: "Write", input: ["file_path": "f.txt", "content": lines(ApprovalDetail.maxRows + 10)])
            : request("r1", session: "a")
        try #require(r.canAllow != incomplete)
        let rig = try await CardRig.make([r])
        try await rig.armTheCard()
        let link = try rig.rect(.approval(.terminal("a")))
        let deny = try rig.rect(.approval(.deny("r1")))
        #expect(link.height >= ApprovalLayout.buttonHeight, "the link is \(link.height) pt tall")
        #expect(link.width >= 100 + ApprovalLayout.linkSlop, "and \(link.width) pt wide")
        #expect(!link.intersects(deny), "it does not overlap Deny")
        if let allow = rig.frame(.approval(.allow("r1"))) { #expect(!link.intersects(allow)) }
        // A click just inside the bottom corner of the target, outside the label's own text line.
        let v = try #require(rig.panel.contentView)
        let inside = CGPoint(x: link.maxX - 2, y: link.maxY - 2)
        rig.move(to: NSPoint(x: rig.panel.frame.minX + inside.x, y: rig.panel.frame.maxY - inside.y))
        rig.controller.click(inWindow: v.convert(CGPoint(x: inside.x, y: v.isFlipped ? inside.y : v.bounds.height - inside.y), to: nil),
                             timestamp: rig.clock.value, clickCount: 1)
        await rig.turn()
        #expect(rig.events.value == ["handBack a", "jump a"], "\(rig.events.value)")
    }

    /// The tallest card (most detail rows, two directory rows, the notice) stays at or under this many points, so
    /// raising the row count or the row height can never make the island taller than the cap allows.
    private static let tallestCardCap: CGFloat = 2 * 10 + 16 + 4 + 15 + 2 * 15 + 6 + (20 * 15 + 2 * 6) + 4 + 15 + 8 + 24

    @Test func theDetailBoxHoldsExactlyTheRowsThatFitItsMaximumHeight() {
        #expect(ApprovalDetail.maxRows == 24)
        #expect(ApprovalLayout.rowHeight == 12.5)
        #expect(24 * ApprovalLayout.rowHeight == ApprovalLayout.maxDetailHeight)
        #expect(25 * ApprovalLayout.rowHeight > ApprovalLayout.maxDetailHeight)
        #expect(ApprovalLayout.maxDetailHeight == 300)
    }

    @Test func theTallestCardStaysUnderTheCapAndTheDetailBoxUnderItsMaximum() {
        let tallest = ApprovalLayout.cardHeight(directoryRows: ApprovalDetail.maxDirectoryRows,
                                                detailRows: ApprovalDetail.maxRows, complete: false)
        #expect(Self.tallestCardCap == 454)
        #expect(tallest <= Self.tallestCardCap, "\(tallest) against \(Self.tallestCardCap)")
        #expect((444...446).contains(tallest), "the tallest card is \(tallest) pt")
        #expect(CGFloat(ApprovalDetail.maxRows) * ApprovalLayout.rowHeight <= ApprovalLayout.maxDetailHeight)
        #expect(ApprovalDetail.fontSize >= 10, "never smaller than 10 pt")
        let tallGlyphs = NSAttributedString(string: "Aljgpqy|_()[]{}$@\u{C5}\u{E7}", attributes: [.font: ApprovalDetail.font])
        let ink = CTLineGetImageBounds(CTLineCreateWithAttributedString(tallGlyphs), nil)
        #expect(ink.height <= ApprovalLayout.rowHeight, "the tallest glyphs (\(ink.height) pt) fit a row")
    }

    private final class IdealWidth { var value: CGFloat = 0 }

    @Test func theNotWholeNoticeIsOneRowInTheTextColumn() {
        let width = NSAttributedString(string: ApprovalCardView.notWholeNotice,
                                       attributes: [.font: NSFont.systemFont(ofSize: ApprovalLayout.noticeSize)]).size().width
        #expect(width <= ApprovalLayout.textColumn - 8, "\(width) against \(ApprovalLayout.textColumn)")
        // The width SwiftUI's own Text asks for, which is what lineLimit(1) would truncate.
        let ideal = IdealWidth()
        let view = Text(ApprovalCardView.notWholeNotice).font(.system(size: ApprovalLayout.noticeSize)).fixedSize()
            .background(GeometryReader { proxy in
                ideal.value = proxy.size.width
                return Color.clear
            })
        _ = ImageRenderer(content: view).cgImage
        #expect(ideal.value > 0)
        #expect(ideal.value <= ApprovalLayout.textColumn - 8, "drawn \(ideal.value) against \(ApprovalLayout.textColumn)")
        #expect(ApprovalCardView.notWholeNotice.contains("denied"))
        #expect(ApprovalCardView.notWholeNotice.contains("terminal"))
    }

    @Test func voiceOverReadsTheSameNoticeAsTheCardDraws() {
        let whole = request("r1", session: "a")
        let cut = request("r2", session: "a", tool: "Write",
                          input: ["file_path": "f.txt", "content": lines(ApprovalDetail.maxRows + 10)])
        #expect(!ApprovalCardView.spokenDetail(whole).contains(ApprovalCardView.notWholeNotice))
        #expect(ApprovalCardView.spokenDetail(cut).hasSuffix(ApprovalCardView.notWholeNotice))
    }

    @Test(arguments: [0, 1, 3])
    func stubsStackUnderTheCardAtTheirOwnHeight(stubs: Int) async throws {
        let list = [request("r0", session: "s0", age: 100)] + (0..<stubs).map { request("r\($0 + 1)", session: "s\($0 + 1)", age: 50 - Double($0)) }
        let rig = try await CardRig.make(list)
        let ui = rig.ui
        let size = Metrics.approvalBlock(ui)
        #expect(size.visibleStubs == stubs)
        let card = try rig.rect(.approvalCard)
        for i in 0..<stubs {
            let stub = try rig.rect(.approval(.show("s\(i + 1)")))
            #expect(abs(stub.height - ApprovalLayout.stubHeight) <= 0.5)
            #expect(abs(stub.minY - (card.maxY + ApprovalLayout.stubGap + CGFloat(i) * (ApprovalLayout.stubHeight + ApprovalLayout.stubGap))) <= 0.5)
        }
        let body = Metrics.frameSize(.expanded, ui, rig.controller.store.ordered, [])
        #expect(card.maxY <= body.height)
    }

    @Test func moreStubsThanThreeHaveOneControlThatReachesAllOverflowSessions() async throws {
        let list = (0..<6).map { request("r\($0)", session: "s\($0)", age: 100 - Double($0)) }
        let rig = try await CardRig.make(list)
        let size = Metrics.approvalBlock(rig.ui)
        #expect(size.visibleStubs == ApprovalLayout.maxStubs)
        #expect(size.hiddenStubs == 2)
        #expect(rig.frame(.approval(.show("s4"))) != nil)
        let rows = rig.controller.keyRows()
        #expect(!rows.contains(.approval(.show("s5"))))
        rig.ui.hovered = .approval(.show("s4"))
        rig.controller.handle(.activate)
        #expect(rig.ui.approval.open?.sessionID == "s4")
        #expect(rig.controller.keyRows().contains(.approval(.show("s5"))))
        rig.ui.hovered = .approval(.show("s5"))
        rig.controller.handle(.activate)
        #expect(rig.ui.approval.open?.sessionID == "s5")
        #expect(rig.decisions.isEmpty)
    }

    @Test func theTallestBlockFitsTheListAndThePanel() async throws {
        let list = [request("r0", session: "s0", tool: "Write", input: ["file_path": "f", "content": lines(ApprovalDetail.maxRows + 10)], age: 100)]
            + (1...4).map { request("r\($0)", session: "s\($0)", age: 50) }
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        let queues = ApprovalQueues(requests: list)
        ui.approval = ApprovalDisplay(open: queues.open, position: queues.position, stubs: queues.stubs, userOpened: true)
        ui.notices.raise(.restartAfterUpdate)
        let block = Metrics.approvalBlock(ui)
        #expect(block.height + Metrics.noticesHeight(ui) <= Metrics.maxList)
        let body = Metrics.bodySize(.expanded, ui, [], [])
        #expect(body.height <= Metrics.panelSize(notch: ui.notch).height - Metrics.shadowBelow)
    }

    @Test func noCardMeansNoBlock() async throws {
        let ui = IslandUI()
        #expect(Metrics.approvalHeight(ui) == 0)
        let rig = try await CardRig.make([], sessions: ["a"])
        #expect(rig.ui.approval.open == nil)
        #expect(rig.frame(.approvalCard) == nil)
    }
}

// MARK: - Which keys reach the card

@MainActor
@Suite struct ApprovalCardKeyTests {
    @Test func onlyRequestNavigationIsInTheKeyboardOrder() async throws {
        let rig = try await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        try await rig.armTheCard()
        let rows = rig.controller.keyRows()
        #expect(rows.filter(\.isApprovalSurface) == [.approvalCard, .approval(.show("b"))])
        #expect(rows.filter { $0 == .approvalCard }.count == 1)
        #expect(rows.firstIndex(of: .approvalCard)! < rows.firstIndex(of: .jump("a"))!)
    }

    @Test func aNoticeComesBeforeTheCardInTheOrder() async throws {
        let rig = try await CardRig.make(one())
        rig.ui.notices.raise(.restartAfterUpdate)
        let rows = rig.controller.keyRows()
        #expect(rows.first == .notice(.restart))
        #expect(rows.firstIndex(of: .approvalCard) == 1)
    }

    @Test func theCardIsNotAStopOnAHoverOpenedIsland() async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        #expect(!rig.controller.keyRows().contains(.approvalCard))
    }

    @Test func theCardIsNotAStopWithoutARequest() async throws {
        let rig = try await CardRig.make([], sessions: ["a"])
        #expect(!rig.controller.keyRows().contains(.approvalCard))
    }

    /// Return, the keypad's Enter, Space and the digits, with the highlight on every control the
    /// card has and the card armed.
    @Test(arguments: [
        IslandTarget.approval(.allow("r1")), .approval(.deny("r1")), .approval(.claim),
        .approval(.terminal("a")), .approval(.show("b")), .approvalCard,
    ])
    func plainKeysNeverPressACardControl(highlighted: IslandTarget) async throws {
        let rig = try await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        try await rig.readyForChord()
        rig.ui.hovered = highlighted
        for (code, characters) in [(36, "\r"), (76, "\u{3}"), (49, " "), (18, "1"), (19, "2"), (20, "3")] as [(Int, String)] {
            rig.controller.key(keyCode: code, characters: characters)
        }
        #expect(rig.decisions.isEmpty, "\(rig.events.value)")
    }

    @Test func theHighlightedCardDoesNothingOnReturnSpaceOrDelete() async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        #expect(rig.ui.hovered == .approvalCard)
        for (code, characters) in [(36, "\r"), (76, "\u{3}"), (49, " "), (51, "\u{7F}"), (117, "")] as [(Int, String)] {
            rig.controller.key(keyCode: code, characters: characters)
        }
        #expect(rig.events.value.isEmpty)
        #expect(rig.controller.store.sessions["a"] != nil, "Delete removed nothing")
        #expect(rig.ui.approval.open?.id == "r1")
    }

    @Test func digitsStillCountSessionsOnly() async throws {
        let rig = try await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        let first = rig.controller.keyRows().first { if case .jump = $0 { true } else { false } }!.sessionID!
        rig.controller.key(keyCode: 18, characters: "1")
        await rig.turn()
        #expect(rig.events.value.last == "jump \(first)")
        #expect(rig.decisions.isEmpty)
    }

    @Test func matchingSessionsKeepOneJumpAndTheTabStopsFollowThePinnedQueue() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "b", age: 5)])
        for id in ["a", "b"] {
            rig.controller.store.ingest(envelope("PermissionRequest", session: id, ts: 3, cwd: "\(home)/Projects/site",
                                                 extra: ["tool_name": "Bash", "tool_input": ["command": "npm test"]]))
        }
        try await rig.settleStable()
        let rows: [IslandTarget] = [.approvalCard, .approval(.terminal("a")), .approval(.show("b")), .approval(.terminal("b"))]
        #expect(rig.controller.keyRows() == rows)
        #expect(rig.frame(.jump("a")) == nil && rig.frame(.jump("b")) == nil)
        let tabRows = [rows[0], rows[1], .approvalSessionDetails("a"), rows[2], rows[3], .approvalSessionDetails("b")]
        #expect(rig.controller.keyRows(includeSessionDetails: true) == tabRows)
        for target in tabRows {
            rig.controller.handle(.tab(1))
            #expect(rig.ui.hovered == target)
        }
        let sessionControl = try rig.rect(.approvalSessionDetails("b"))
        #expect(rig.controller.removableSession(at: CGPoint(x: sessionControl.midX, y: sessionControl.midY)) == "b")
        #expect(rig.frame(.approvalSessionDismiss("b")) != nil)
        let approval = rig.ui.approval
        let sessions = rig.controller.store.ordered
        let represented = ApprovalListPresentation(rig.ui, sessions: sessions).represented
        let collapsedHeight = Metrics.contentHeight(sessions, [], represented: represented)
        rig.controller.handle(.activate)
        let details = try #require(rig.ui.sessionDetails["b"])
        #expect(rig.ui.scrollRequest?.target == .sessionDetails("b"))
        #expect(Metrics.contentHeight(sessions, [], sessionDetails: rig.ui.sessionDetails, represented: represented)
                == collapsedHeight + details.height)
        #expect(rig.ui.approval.open == approval.open)
        let open = try #require(approval.open)
        #expect(!ApprovalCardView.isHighlighted(.approvalSessionDetails("a"), request: open))
        #expect(!ApprovalCardView.isHighlighted(.approvalSessionDismiss("a"), request: open))
        rig.controller.handle(.close)
        #expect(rig.ui.hovered == .approvalSessionDetails("b") && rig.ui.sessionDetails.isEmpty)
        rig.controller.handle(.jumpIndex(1))
        await rig.turn()
        #expect(rig.events.value == ["handBack b", "jump b"])
        #expect(rig.decisions.isEmpty)
    }

    @Test(arguments: [false, true])
    func removingARepresentedSessionHandsBackOnlyItsOwnRequest(keyboard: Bool) async throws {
        let sibling = request("r2", session: "b", age: 5)
        let rig = try await CardRig.make(one() + [sibling])
        rig.controller.store.onRemove = { [weak controller = rig.controller] id in
            guard let controller else { return }
            controller.sessionRemoved(id)
            controller.approvals.handBack(id)
            controller.approvalsChanged()
        }
        rig.controller.store.ingest(envelope("PermissionRequest", session: "a", ts: 3, cwd: "\(home)/Projects/site",
                                             extra: ["tool_name": "Bash", "tool_input": ["command": "npm test"]]))
        try await rig.settleStable()
        try #require(rig.ui.approval.open?.sessionID == "a")
        try #require(rig.controller.keyRows(includeSessionDetails: true).contains(.approvalSessionDetails("a")))
        if keyboard {
            rig.ui.hovered = .approvalSessionDetails("a")
            rig.controller.handle(.remove)
        } else {
            try rig.pointOn(.approvalSessionDismiss("a"))
            rig.advance(Motion.targetSettle + Motion.rowClickGuard)
            try rig.click(.approvalSessionDismiss("a"))
        }
        #expect(rig.controller.store.sessions["a"] == nil)
        #expect(rig.controller.store.sessions["b"] != nil)
        #expect(rig.requests.value == [sibling] && rig.ui.approval.open == sibling)
        #expect(rig.events.value == ["handBack a"])
    }

    @Test(arguments: ["a", "b"])
    func deletingAPinnedSessionDoesNotMoveChordFocus(removed: String) async throws {
        let first = request("r1", session: "a", age: 20)
        let stub = request("r2", session: "b", age: 5)
        let rig = try await CardRig.make([first, stub])
        rig.controller.store.onRemove = { [weak controller = rig.controller] id in
            guard let controller else { return }
            controller.sessionRemoved(id)
            controller.approvals.handBack(id)
            controller.approvalsChanged()
        }
        for id in ["a", "b"] {
            rig.controller.store.ingest(envelope("PermissionRequest", session: id, ts: 3, cwd: "\(home)/Projects/site",
                                                 extra: ["tool_name": "Bash", "tool_input": ["command": "npm test"]]))
        }
        try await rig.armTheCard()
        let detail = IslandTarget.approvalSessionDetails(removed)
        let rows = rig.controller.keyRows(includeSessionDetails: true)
        let index = try #require(rows.firstIndex(of: detail))
        for _ in 0...index { rig.controller.key(keyCode: 48, characters: "\t") }
        try #require(rig.ui.hovered == detail)
        rig.chord()
        #expect(rig.decisions.isEmpty)

        rig.controller.key(keyCode: 51, characters: "\u{7F}")
        let surviving = removed == "a" ? stub : first
        try #require(rig.ui.approval.open == surviving)
        #expect(rig.controller.store.sessions[removed] == nil)
        #expect(rig.ui.hovered == .approvalSessionDetails(surviving.sessionID))
        rig.chord()
        #expect(rig.decisions.isEmpty)

        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["handBack \(removed)"])
    }

    @Test func tabAndShiftTabWalkTheListLikeDownAndUp() async throws {
        let rig = try await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        let rows = rig.controller.keyRows()
        rig.controller.key(keyCode: 48, characters: "\t")
        #expect(rig.ui.hovered == rows[0])
        rig.controller.key(keyCode: 48, characters: "\t")
        #expect(rig.ui.hovered == rows[1])
        rig.controller.key(keyCode: 48, characters: "\u{19}", modifiers: .shift)
        #expect(rig.ui.hovered == rows[0])
    }

    @Test func tabInSettingsFinderAndNewTaskNeverTargetsOrArmsTheApproval() async throws {
        let cases: [(ReferenceWritableKeyPath<IslandUI, Bool>, IslandTarget?)] = [
            (\IslandUI.settingsOpen, nil), (\IslandUI.finderOpen, nil),
            (\IslandUI.newTaskOpen, .newTask(.folderList)),
        ]
        let pending = one()
        for (open, expected) in cases {
            let rig = try await CardRig.make(pending)
            rig.ui[keyPath: open] = true
            rig.ui.hovered = nil
            rig.controller.key(keyCode: 48, characters: "\t")
            #expect(rig.ui.hovered == expected)
            rig.controller.key(keyCode: 48, characters: "\u{19}", modifiers: .shift)
            #expect(rig.ui.hovered == expected)
            try await rig.armTheCard(settleAfter: false, requireArmed: false)
            #expect(!rig.ui.approval.armed)
            rig.chord()
            rig.denyChord()
            #expect(rig.decisions.isEmpty && rig.requests.value == pending)
        }
    }
}

// MARK: - The chords

@MainActor
@Suite struct ApprovalCardChordTests {
    @Test func commandReturnAllowsAndCommandDDeniesOnAnArmedFocusedCard() async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])

        let other = try await CardRig.make(one())
        try await other.readyForChord()
        other.denyChord()
        #expect(other.events.value == ["decide r1 deny"])
    }

    @Test func theHotKeyThenAnImmediateChordDecidesNothing() async throws {
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.hotKeyPressed()
        try await rig.settle { rig.frame(.approvalCard) != nil }
        rig.chord()
        #expect(rig.decisions.isEmpty, "inside the first second")
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty, "armed, but no touch and no focus yet")
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aStillPointerUnderAnIslandThatOpensIsNotATouch() async throws {
        // Where the card will be, from an identical rig; the pointer rests there before the island opens.
        let probe = try await CardRig.make(one())
        let spot = try probe.rect(.approvalCard)
        let rig = try await CardRig.make(one(), opener: nil)
        rig.pointer.value = NSPoint(x: rig.panel.frame.minX + spot.midX, y: rig.panel.frame.maxY - spot.midY)
        rig.controller.hotKeyPressed()
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        #expect(rig.ui.hovered == .approvalCard, "the pointer is on the card, so focus is there")
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty, "the island opened and grew under a pointer that did not move")
        // One unit inside the island is the user acting.
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerThatStartsOutsideAndMovesOntoTheCardIsATouch() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.decisions.isEmpty)
        try rig.pointOn(.approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerOutsideTheIslandIsNoTouch() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.ui.hovered = .approvalCard
        rig.move(to: NSPoint(x: -4000, y: -4000))
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test(arguments: [(125, "Down"), (48, "Tab")])
    func keyboardOnlyReachesTheCardWithTheHighlightKeys(code: Int, name: String) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.controller.key(keyCode: code, characters: code == 48 ? "\t" : nil)
        #expect(rig.ui.hovered == .approvalCard, Comment(rawValue: name))
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func withANoticeTheCardIsTheSecondStop() async throws {
        let rig = try await CardRig.make(one())
        rig.ui.notices.raise(.restartAfterUpdate)
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .notice(.restart))
        rig.chord()
        #expect(rig.decisions.isEmpty, "the highlight is on the notice, not the card")
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func focusOnASessionRowRefusesTheChord() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        #expect(rig.ui.hovered == .jump("a"))
        rig.chord()
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aClickInTheIslandIsATouchButNeedsFocusToo() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        try rig.click(.approvalCard)
        #expect(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// Whether the panel reports the VoiceOver cursor, and each of Bellhop's own moves exactly once, is
    /// unmeasured: a report is neither a touch nor focus, whoever made the move.
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func voiceOverReportsDoNotArmTheChord(onCard: Bool, byUser: Bool) async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(onCard, byUser)
        await rig.turn()
        rig.chord()
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func voiceOverDoesNotLendFocusToAKeyboardTouch() async throws {
        let rig = try await CardRig.make(one(), sessions: ["a", "b"])
        try await rig.armTheCard()
        rig.ui.onApprovalVoiceOver?(true, true)
        await rig.turn()
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 125, characters: nil)
        try #require(rig.ui.hovered == .jump("a"))
        rig.chord()
        #expect(rig.decisions.isEmpty, "the keyboard touched, the highlight is on a row, and the cursor report adds nothing")
    }

    /// With the switch on, only a move the user made onto the card arms the chord.
    @Test func withTheSwitchOnAUserMoveArmsAndBellhopsOwnMoveDoesNot() async throws {
        let ours = try await CardRig.make(one())
        ours.controller.voiceOverArmsChord = true
        try await ours.armTheCard()
        ours.ui.onApprovalVoiceOver?(true, false)
        await ours.turn()
        ours.chord()
        #expect(ours.decisions.isEmpty)
        let users = try await CardRig.make(one())
        users.controller.voiceOverArmsChord = true
        try await users.armTheCard()
        users.ui.onApprovalVoiceOver?(true, true)
        await users.turn()
        users.chord()
        #expect(users.events.value == ["decide r1 allow"])
    }

    @Test func reopeningClearsTheTouchAndTheFocus() async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        try await rig.reopen()
        try await rig.armTheCard()
        rig.ui.hovered = nil
        rig.chord()
        #expect(rig.decisions.isEmpty)
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty, "the focus is back but the touch is not")
    }

    @Test func aHeldChordAnswersAtMostOnce() async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        rig.chord(isRepeat: true)
        rig.denyChord()
        #expect(rig.events.value == ["decide r1 deny"])
        let held = try await CardRig.make(one())
        try await held.readyForChord()
        held.chord(isRepeat: true)
        #expect(held.decisions.isEmpty)
    }

    @Test func theChordIsRefusedInsideTheFirstSecond() async throws {
        let rig = try await CardRig.make(one())
        try rig.requireCard(armed: false)
        rig.controller.key(keyCode: 125, characters: nil)
        rig.advance(ApprovalArming.delay - 0.1)
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func theChordNeverActsWithoutTheKeyboard() async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        try await rig.armTheCard(requireArmed: false)
        try #require(rig.frame(.approval(.claim)) != nil, "the card is on screen as Click to answer")
        rig.chord()
        rig.denyChord()
        #expect(rig.decisions.isEmpty)
        #expect(!rig.panel.keyAllowed)
    }

    @Test func theChordDoesNothingInSettingsTheFinderOrNewTask() async throws {
        for open in [\IslandUI.settingsOpen, \IslandUI.finderOpen, \IslandUI.newTaskOpen] {
            let rig = try await CardRig.make(one())
            try await rig.readyForChord()
            rig.ui[keyPath: open] = true
            rig.chord()
            rig.denyChord()
            #expect(rig.decisions.isEmpty)
        }
    }

    @Test func aTextFieldKeepsTheChord() async throws {
        let rig = try await CardRig.make(one())
        rig.ui.finderOpen = true
        #expect(rig.controller.keyGoesToField(keyCode: 36, action: .allow))
        #expect(rig.controller.keyGoesToField(keyCode: 2, action: .deny))
    }

    @Test func aChordForAnIncompleteRequestNeverAllows() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", tool: "Write", input: ["file_path": "f", "content": lines(ApprovalDetail.maxRows + 10)])])
        try await rig.readyForChord()
        rig.chord()
        #expect(rig.decisions.isEmpty)
        rig.denyChord()
        #expect(rig.events.value == ["decide r1 deny"])
    }
}

// MARK: - Buttons, stubs and the controller's other paths

@MainActor
@Suite struct ApprovalCardControllerTests {
    @Test func anArmedClickOnAllowDecidesOnceWithTheCardsID() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        try rig.click(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
        #expect(rig.ui.approval.open == nil, "the answered card is gone")
    }

    @Test func anArmedClickOnDenyDecidesDeny() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        try rig.click(.approval(.deny("r1")))
        #expect(rig.events.value == ["decide r1 deny"])
    }

    @Test func theButtonsAreTargetsOnlyOnceTheCardIsArmed() async throws {
        let rig = try await CardRig.make(one())
        #expect(!rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) == nil)
        #expect(rig.frame(.approval(.deny("r1"))) == nil)
        try await rig.armTheCard()
        #expect(rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) != nil)
        #expect(rig.frame(.approval(.deny("r1"))) != nil)
    }

    @Test func anIncompleteRequestArmsAfterTheSameSecondAndDenyIsALiveTarget() async throws {
        let r = request("r1", session: "a", tool: "Write",
                        input: ["file_path": "f.txt", "content": lines(ApprovalDetail.maxRows + 10)])
        try #require(!r.canAllow)
        let rig = try await CardRig.make([r])
        #expect(!rig.ui.approval.armed)
        #expect(rig.frame(.approval(.deny("r1"))) == nil, "unarmed, Deny is drawn but is not a target yet")
        #expect(rig.frame(.approval(.terminal("a"))) != nil, "the way to the terminal is open from the start")
        try await rig.armTheCard()
        #expect(rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) == nil, "an incomplete request has no Allow button")
        try rig.click(.approval(.deny("r1")))
        #expect(rig.events.value == ["decide r1 deny"])
    }

    @Test func aClickInTheFirstSecondDecidesNothing() async throws {
        let rig = try await CardRig.make(one())
        try rig.requireCard(armed: false)
        rig.advance(0.5)
        try rig.click(.approvalCard)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aSecondClickDecidesNothing() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        try rig.click(.approval(.allow("r1")), count: 2)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aRefusedDecisionLeavesTheCardWhereItWas() async throws {
        let rig = try await CardRig.make(one())
        rig.accepts.value = false
        try await rig.armTheCard()
        try rig.click(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
        #expect(rig.ui.approval.open?.id == "r1")
    }

    @Test func aDecisionForAnotherIDIsRefused() async throws {
        let rig = try await CardRig.make([request("r1", session: "a"), request("r2", session: "b", age: 5)])
        try await rig.armTheCard()
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        rig.controller.performApproval(.deny("nope"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
    }

    @Test func aChangedRequestStartsTheSecondAgain() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        #expect(rig.ui.approval.armed)
        rig.requests.value = [request("r9", session: "a", input: ["command": "rm -rf build"])]
        rig.controller.approvalsChanged()
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.allow("r9"), input: .buttonClick)
        #expect(rig.decisions.isEmpty, "neither the old id nor the new one, inside the new second")
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.controller.performApproval(.allow("r9"), input: .buttonClick)
        #expect(rig.events.value == ["decide r9 allow"])
    }

    @Test func aMovedCardStartsTheSecondAgain() async throws {
        let rig = try await CardRig.make(one())
        try await rig.armTheCard()
        rig.ui.notices.raise(.restartAfterUpdate)
        try await rig.settle { !rig.ui.approval.armed }
        #expect(!rig.ui.approval.armed, "the card moved down by a notice")
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func openingAStubStartsTheSecondForItsCard() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "b", age: 5)])
        try await rig.armTheCard()
        try rig.click(.approval(.show("b")))
        #expect(rig.ui.approval.open?.id == "r2")
        #expect(rig.ui.approval.stubs.map(\.id) == ["r1"])
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.controller.performApproval(.allow("r2"), input: .buttonClick)
        #expect(rig.events.value == ["decide r2 allow"])
    }

    @Test func aHoverOpenedIslandOffersClickToAnswerAndNothingElse() async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        #expect(!rig.ui.approval.userOpened)
        #expect(rig.frame(.approval(.claim)) != nil)
        #expect(rig.frame(.approvalCard) == nil)
        try await rig.armTheCard(requireArmed: false)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .accessibilityPress)
        #expect(rig.decisions.isEmpty)
    }

    @Test func clickToAnswerClaimsTheIslandAndDoesNotDecide() async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        rig.advance(1)
        try rig.click(.approval(.claim))
        #expect(rig.events.value.isEmpty)
        #expect(rig.controller.userOpened)
        try await rig.settle { rig.frame(.approvalCard) != nil }
        #expect(rig.ui.approval.userOpened)
        #expect(!rig.ui.approval.armed, "a claimed card arms afresh")
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        #expect(rig.panel.keyAllowed)
    }

    /// A hover-opened island is the user's for approvals only through a click on the card. The gear, New
    /// Task and the finder keep it open and give it the keys, and must not make the card answerable.
    private enum Detour: CaseIterable, CustomTestStringConvertible {
        case settings, newTask, finder, followUps
        var testDescription: String { "\(self)" }

        @MainActor func enter(_ rig: CardRig) throws {
            switch self {
            case .settings: rig.controller.perform(.settings(.open))
            case .newTask:
                rig.ui.taskUsage = rig.controller.taskUsage
                rig.ui.newTaskModel = rig.controller.newTaskModel
                rig.controller.perform(.newTask(.open))
            case .finder: rig.controller.perform(.find)
            case .followUps:
                let controller = rig.controller
                let mark = try #require(controller.makeMenu(removing: "a").item(withTitle: "Mark for Follow-up"))
                _ = (mark.target as AnyObject).perform(mark.action!, with: mark)
                let show = try #require(controller.makeMenu().item(withTitle: "Show Follow-ups (1)"))
                _ = (show.target as AnyObject).perform(show.action!, with: show)
            }
        }

        @MainActor func leave(_ rig: CardRig) {
            switch self {
            case .settings: rig.controller.perform(.settings(.back))
            case .newTask: rig.controller.perform(.newTask(.back))
            case .finder, .followUps: rig.controller.perform(.find)
            }
        }

        @MainActor func isOpen(_ rig: CardRig) -> Bool {
            switch self {
            case .settings: rig.ui.settingsOpen
            case .newTask: rig.ui.newTaskOpen
            case .finder, .followUps: rig.ui.finderOpen
            }
        }
    }

    @Test(arguments: Detour.allCases)
    private func aDetourThroughAnotherPageNeverMakesAHoverOpenedCardAnswerable(_ detour: Detour) async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        try detour.enter(rig)
        try #require(detour.isOpen(rig), "\(detour) opened")
        detour.leave(rig)
        try #require(!detour.isOpen(rig), "\(detour) closed")
        rig.controller.approvalsChanged()
        try await rig.settle { rig.frame(.approval(.claim)) != nil || rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        #expect(rig.frame(.approval(.claim)) != nil, "the card still reads Click to answer")
        #expect(rig.frame(.approvalCard) == nil && !rig.ui.approval.userOpened)
        try await rig.armTheCard(requireArmed: false)
        rig.controller.key(keyCode: 125, characters: nil)
        rig.ui.hovered = .approvalCard
        rig.chord()
        rig.denyChord()
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        #expect(rig.decisions.isEmpty, "\(detour): nothing was decided")
        #expect(rig.panel.keyAllowed, "the island still keeps its keys for the form it opened")
    }

    @Test(arguments: Detour.allCases)
    private func aCardAHoverOpenedIslandKeptThroughADetourIsClaimedByAClickOnIt(_ detour: Detour) async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        try detour.enter(rig)
        detour.leave(rig)
        rig.controller.approvalsChanged()
        try await rig.settle { rig.frame(.approval(.claim)) != nil }
        try await rig.settleStable()
        rig.advance(1)
        try rig.click(.approval(.claim))
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        #expect(rig.ui.approval.userOpened && rig.events.value.isEmpty, "the click claims and decides nothing")
        try await rig.armTheCard()
        // The pointer already rests on the card, so the keyboard moves off it and back.
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 126, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.decisions == ["decide r1 allow"], "after the claim, the normal gestures allow")
    }

    @Test func aClaimIsNotATouchForTheChord() async throws {
        let rig = try await CardRig.make(one(), opener: .hover)
        rig.advance(1)
        try rig.click(.approval(.claim))
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        try await rig.armTheCard()
        rig.ui.hovered = .approvalCard
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aPeekNeverDecides() async throws {
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.set(.peek, opener: .peek)
        try await rig.armTheCard(settleAfter: false, requireArmed: false)
        try #require(rig.ui.mode == .peek)
        try #require(rig.ui.approval.open != nil)
        rig.controller.performApproval(.allow("r1"), input: .buttonClick)
        rig.controller.performApproval(.deny("r1"), input: .accessibilityPress)
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func theAccessibilityActionIsRefusedUnarmedAndAcceptedArmedWithNoTouch() async throws {
        let rig = try await CardRig.make(one())
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.decisions.isEmpty, "unarmed")
        try await rig.armTheCard()
        #expect(rig.ui.hovered != .approvalCard)
        rig.controller.perform(.approval(.deny("r1")))
        #expect(rig.events.value == ["decide r1 deny"], "no pointer move and no focus needed")
    }

    @Test func answerInTerminalHandsBackThenJumps() async throws {
        for agent in ["claude", "codex"] {
            let list = [request("r1", session: "a", agent: agent, tool: agent == "codex" ? "shell" : "Bash")]
            let rig = try await CardRig.make(list, agents: ["a": agent])
            try await rig.armTheCard()
            try rig.click(.approval(.terminal("a")))
            await rig.turn()
            #expect(rig.events.value == ["handBack a", "jump a"], "\(agent): \(rig.events.value)")
            #expect(rig.ui.approval.open == nil)
        }
    }

    @Test func clickingTheRowOfAWaitingSessionHandsBackThenJumps() async throws {
        for agent in ["claude", "codex"] {
            let rig = try await CardRig.make([request("r1", session: "a", agent: agent, tool: agent == "codex" ? "shell" : "Bash")],
                              agents: ["a": agent])
            try await rig.armTheCard()
            rig.controller.perform(.jump("a"))
            await rig.turn()
            #expect(rig.events.value == ["handBack a", "jump a"], "\(agent): \(rig.events.value)")
            #expect(rig.decisions.isEmpty)
        }
    }

    @Test func aRowOfASessionWithNothingWaitingJumpsWithoutAHandBack() async throws {
        let rig = try await CardRig.make([request("r1", session: "a")], sessions: ["a", "b"])
        rig.controller.perform(.jump("b"))
        await rig.turn()
        #expect(rig.events.value == ["jump b"])
    }

    @Test func theRowOfAWaitingSessionInAPeekOpensTheIslandInsteadOfJumping() async throws {
        let rig = try await CardRig.make(one(), opener: nil)
        rig.controller.set(.peek, opener: .peek)
        rig.controller.perform(.jump("a"))
        #expect(rig.events.value.isEmpty)
        #expect(rig.ui.mode == .expanded)
    }

    @Test func clickingALocalReviewPeekOpensOnlyThatSessionsOldestRequestAndStartsArmingAfresh() async throws {
        let older = request("a1", session: "a", age: 30)
        let head = request("b1", session: "b", age: 20)
        let newer = request("b2", session: "b", age: 10)
        let rig = try await CardRig.make([older, newer, head], opener: nil, display: notificationDisplay())
        rig.ui.peekID = "b"
        rig.controller.set(.peek, opener: .peek)
        #expect(rig.ui.approval.open?.id == older.id)
        let target = IslandTarget.reviewPeek("b", requestID: head.id)
        try #require(rig.ui.permissionNotification == head)
        let row = try await rig.permissionRow(target)
        let spot = CGPoint(x: row.midX, y: row.midY)
        try #require(rig.controller.hit(spot) == target)
        rig.point(spot.x, spot.y)
        rig.advance(Motion.targetSettle + Motion.rowClickGuard)
        try rig.click(at: spot)

        try #require(rig.ui.mode == .expanded)
        #expect(rig.ui.permissionReview == head)
        #expect(rig.ui.approval.open?.id == head.id)
        #expect(rig.ui.approval.stubs.map(\.id) == [older.id])
        #expect(rig.ui.approval.position?.count == 2)
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow(head.id), input: .buttonClick)
        await rig.turn()
        #expect(rig.events.value.isEmpty)

        try await rig.armTheCard()
        rig.controller.voiceOverArmsChord = true
        rig.controller.voiceOverMoved(onCard: true, byUser: false)
        rig.chord()
        #expect(rig.events.value.isEmpty, "the opening click is not a touch after opening")
    }

    @Test func aStaleLocalReviewTargetDoesNotJumpOrOpenAnUnrelatedRequest() async throws {
        let older = request("a1", session: "a", age: 20)
        let head = request("b1", session: "b", age: 10)
        let next = request("b2", session: "b", age: 5)
        let rig = try await CardRig.make([older, head, next], opener: nil)
        rig.ui.peekID = "b"
        rig.controller.set(.peek, opener: .peek)

        rig.requests.value = [older, next]
        rig.controller.perform(.reviewPeek("b", requestID: head.id))
        await rig.turn()
        #expect(rig.ui.mode == .collapsed)
        #expect(rig.ui.permissionReview == nil)
        #expect(rig.ui.approval.open == older)
        #expect(rig.events.value.isEmpty)
    }

    @Test func aLocalReviewTargetForAMissingSessionOrReplacedPeekDoesNothing() async throws {
        let older = request("a1", session: "a", age: 20)
        let head = request("b1", session: "b", age: 10)
        let rig = try await CardRig.make([older, head], sessions: ["a"], opener: nil)
        rig.ui.peekID = "b"
        rig.controller.set(.peek, opener: .peek)
        rig.controller.perform(.reviewPeek("b", requestID: head.id))
        #expect(rig.ui.mode == .peek)
        #expect(rig.ui.approval.open?.id == older.id)

        rig.controller.store.ingest(envelope("SessionStart", session: "b", ts: 3, cwd: "\(home)/Projects/site"))
        rig.ui.peekID = "a"
        rig.controller.perform(.reviewPeek("b", requestID: head.id))
        #expect(rig.ui.mode == .peek)
        #expect(rig.ui.approval.open?.id == older.id)
        #expect(rig.events.value.isEmpty)
    }

    @Test func anEmptyCoordinatorChangesNothing() async throws {
        let rig = try await CardRig.make([], sessions: ["a"])
        rig.controller.approvals = .none
        rig.controller.approvalsChanged()
        #expect(rig.ui.approval.open == nil)
        #expect(rig.ui.approval.stubs.isEmpty)
        #expect(!rig.ui.approval.armed)
        #expect(rig.ui.approval.waiting.isEmpty)
        #expect(Metrics.approvalHeight(rig.ui) == 0)
        rig.controller.perform(.jump("a"))
        await rig.turn()
        #expect(rig.events.value == ["jump a"])
        rig.chord()
        #expect(rig.decisions.isEmpty)
    }

    @Test func aRowClickInsideTheGuardAfterTheCardChangedHeightDoesNothing() async throws {
        let rig = try await CardRig.make([], sessions: ["a", "b"])
        rig.advance(5)
        let before = try rig.rect(.jump("a"))
        rig.requests.value = one()
        rig.controller.approvalsChanged()
        try await rig.settleStable()
        #expect(try rig.rect(.jump("a")).minY > before.minY, "the list moved down under the pointer")
        rig.advance(0.05)
        try rig.click(.jump("a"))
        #expect(rig.events.value.isEmpty)
        rig.advance(Motion.rowClickGuard)
        try rig.click(.jump("a"))
        await rig.turn()
        #expect(rig.events.value.contains { $0.hasSuffix(" a") })
    }
}

@MainActor
@Suite struct ApprovalNotificationReviewTests {
    private func peek(_ requests: [LocalRequest], height: CGFloat = 900, pid: Int? = nil) async throws -> CardRig {
        let rig = try await CardRig.make(requests, opener: nil, pids: pid.map { ["a": $0] } ?? [:],
                                        display: notificationDisplay(height: height))
        rig.ui.peekID = "a"
        rig.controller.set(.peek, opener: .peek)
        return rig
    }

    @Test func theNotificationHeaderReviewsTheSameRequestAsItsRow() async throws {
        let rig = try await peek([request("older", session: "b", age: 30)] + one())
        let target = IslandTarget.reviewPeek("a", requestID: "r1")
        let header = CGPoint(x: rig.panel.frame.width / 2 - 120, y: rig.ui.notch.height / 2)
        try await rig.settleStable()
        #expect(rig.controller.hit(header) == target)
        rig.controller.perform(.open)
        #expect(rig.ui.mode == .peek, "a stale generic accessibility target does nothing")
        rig.point(header.x, header.y)
        rig.advance(5)
        try rig.click(at: header)
        #expect(rig.ui.permissionReview?.id == "r1")
        #expect(rig.ui.approval.open?.id == "r1")
        #expect(rig.events.value.isEmpty)
    }

    @Test func aQuestionCanResolveWhileAWorkersPermissionStaysInTheSameNotification() async throws {
        let worker = request("r1", session: "a", agentID: "worker")
        let rig = try await CardRig.make([worker], opener: nil, display: notificationDisplay())
        let store = rig.controller.store
        store.ingest(envelope("SubagentStart", session: "a", ts: 2, extra: ["agent_id": "worker", "agent_type": "Explore"]))
        store.ingest(envelope("PermissionRequest", session: "a", ts: 3, extra: [
            "agent_id": "worker", "tool_name": "Bash", "tool_input": ["command": "npm test"],
        ]))
        store.ingest(envelope("PreToolUse", session: "a", ts: 4, extra: askQuestion.merging(["tool_use_id": "q"]) { _, new in new }))
        #expect(store.sessions["a"]?.attention?.kind == .question)
        rig.ui.peekID = "a"
        rig.controller.set(.peek, opener: .peek)
        try await rig.settle { rig.frame(.reviewPeek("a")) != nil }
        #expect(rig.ui.permissionNotification == worker)

        store.ingest(envelope("PostToolUse", session: "a", ts: 5, extra: ["tool_name": "AskUserQuestion", "tool_use_id": "q"]))
        #expect(store.sessions["a"]?.phase == .attention)
        #expect(store.sessions["a"]?.attention?.kind == .permission)
        let target = IslandTarget.reviewPeek("a", requestID: worker.id)
        try await rig.settle { rig.frame(target) != nil }
        try await rig.settleStable()
        rig.advance(5)
        try rig.click(target)
        #expect(rig.ui.permissionReview == worker)
        #expect(rig.events.value.isEmpty)
    }

    @Test func clippedReviewCannotBeAnsweredByClickChordOrAccessibility() async throws {
        let long = request("r1", session: "a", input: ["command": lines(12)])
        let rig = try await peek([long], height: 190)
        rig.controller.perform(.reviewPeek("a", requestID: long.id))
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.armTheCard(requireArmed: false)
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow(long.id), input: .buttonClick)
        rig.controller.perform(.approval(.allow(long.id)))
        rig.controller.perform(.approval(.deny(long.id)))
        rig.controller.handle(.tab(1))
        rig.controller.handle(.tab(1))
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)

        rig.controller.perform(.approval(.showSessions))
        #expect(rig.ui.permissionReview == nil)
        try await rig.settle { rig.frame(.approval(.terminal("a"))) != nil }
        try await rig.armTheCard(requireArmed: false)
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow(long.id)))
        #expect(rig.events.value.isEmpty)
    }

    @Test func movingTheSameSizeReviewRestartsTheVisibleSecond() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let before = try rig.rect(.approvalCard)
        let origin = rig.panel.frame.origin
        rig.controller.layoutScreens = { [notificationDisplay(x: 500)] }
        rig.controller.screensChanged()
        #expect(rig.panel.frame.origin != origin)
        #expect(try rig.rect(.approvalCard) == before)
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aReviewTheIslandMovedTakesANewPointerBaseline() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        let spot = NSPoint(x: rig.panel.frame.minX + 500 + card.midX, y: rig.panel.frame.maxY - card.midY)
        rig.move(to: spot)
        rig.controller.layoutScreens = { [notificationDisplay(x: 500)] }
        rig.controller.screensChanged()
        try await rig.armTheCard()
        rig.move(to: NSPoint(x: -4000, y: -4000))
        rig.move(to: spot)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value.isEmpty, "back where it was when the island moved")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A centre between whole points asks for a frame the window never takes, so the panel does not move.
    private func reviewBetweenPoints() async throws -> CardRig {
        var display = notificationDisplay()
        display.auxiliaryLeftWidth = 655
        let rig = try await peek(one())
        rig.controller.layoutScreens = { [display] }
        rig.controller.screensChanged()
        try await rig.settleStable()
        try #require(rig.panel.frame.midX != DisplayGeometry.placement(on: display).centerX)
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        return rig
    }

    @Test func aPointerAScreenNotificationPutsOnAReviewIsNotATouch() async throws {
        let rig = try await reviewBetweenPoints()
        let card = try rig.rect(.approvalCard)
        let frame = rig.panel.frame
        rig.pointer.value = rig.screenPoint(card.midX, card.midY)
        rig.controller.screensChanged()
        try #require(rig.panel.frame == frame)
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aReviewBetweenPointsTakesANewPointerBaselineAtEveryLayout() async throws {
        let rig = try await reviewBetweenPoints()
        let card = try rig.rect(.approvalCard)
        let spot = rig.screenPoint(card.midX, card.midY)
        rig.pointer.value = spot
        rig.controller.screensChanged()
        try await rig.armTheCard()
        rig.move(to: NSPoint(x: -4000, y: -4000))
        rig.move(to: spot)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value.isEmpty, "back where it was at the layout")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A click is the user's, so a pointer it finds somewhere new has moved, with no event before it.
    @Test func aClickOnAReviewWithNoMoveBeforeItIsAMoveToIt() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        rig.chord()
        #expect(rig.events.value.isEmpty)
        rig.pointer.value = rig.screenPoint(card.midX, card.minY + 20)
        rig.controller.click(inWindow: rig.panel.convertPoint(fromScreen: rig.pointer.value),
                             timestamp: rig.clock.value, clickCount: 1)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    /// A click on a review counts as the pointer's move, not as a press, so a display that goes takes it
    /// back although the panel and the highlight stay.
    @Test func aDisplayThatGoesTakesBackAClickOnAReview() async throws {
        var external = DisplayGeometryTests.plainLaptop
        external.frame.origin.x = 5000
        external.visibleFrame.origin.x = 5000
        let rig = try await peek(one())
        rig.controller.layoutScreens = { [notificationDisplay(), external] }
        rig.controller.screensChanged()
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        try rig.click(at: CGPoint(x: card.midX, y: card.minY + 20))
        let frame = rig.panel.frame
        rig.controller.layoutScreens = { [notificationDisplay()] }
        rig.controller.screensChanged()
        try #require(rig.panel.frame == frame)
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        rig.denyChord()
        #expect(rig.events.value.isEmpty)
        rig.nudge()
        rig.chord()
        #expect(rig.events.value.isEmpty, "the first move after the displays change may be theirs, not the user's")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func secondaryStatusClickOffersCountsOnlyAndStaleConnectionsKeepsReviewVisible() async throws {
        let rig = try await peek(one())
        let menu = rig.controller.makeMenu()
        let index = try #require(menu.items.firstIndex { $0.title == "\(SystemRows.agentConnectionsTitle)…" })
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        var menuTitles: [String] = []
        rig.controller.presentSettingsMenu = { menuTitles = $0.items.map(\.title) }
        rig.controller.statusItemClicked(secondary: true)
        menu.performActionForItem(at: index)
        #expect(menuTitles == ["Share Counts Only"])
        #expect(!rig.ui.settingsOpen)
        #expect(rig.ui.permissionReview?.id == "r1")
    }

    @Test(arguments: [false, true])
    func shareFromAnArmedReviewRequiresFreshOpenLayoutAndDwellAfterRestore(useKeyboard: Bool) async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let oldHost = rig.panel.contentView
        if useKeyboard {
            func press(_ modifiers: NSEvent.ModifierFlags, repeatKey: Bool = false) throws {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                        timestamp: rig.clock.value, windowNumber: rig.panel.windowNumber,
                                                        context: nil, characters: "p", charactersIgnoringModifiers: "p",
                                                        isARepeat: repeatKey, keyCode: UInt16(kVK_ANSI_P)))
                rig.panel.sendEvent(event)
            }
            try press(.command)
            try press([.command, .shift], repeatKey: true)
            #expect(rig.ui.privacy == .details && rig.ui.approval.armed)
            try press([.command, .shift])
        } else {
            rig.controller.presentSettingsMenu = { menu in menu.performActionForItem(at: 0) }
            rig.controller.statusItemClicked(secondary: true)
        }
        #expect(rig.ui.privacy == .countsOnly)
        #expect(rig.panel.contentView !== oldHost)
        #expect(rig.ui.permissionReview == nil)
        #expect(rig.ui.approval.open == nil && !rig.ui.approval.armed)
        #expect(rig.ui.countsOnlyWaiting == ["a"])
        rig.chord()
        rig.controller.performApproval(.terminal("a"), input: .accessibilityPress)
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        rig.controller.performApproval(.deny("r1"), input: .buttonClick)
        #expect(rig.events.value.isEmpty)

        try await rig.settle { rig.frame(.restoreIslandDetails) != nil }
        rig.controller.perform(.restoreIslandDetails)
        #expect(rig.ui.privacy == .awaitingOpen && rig.ui.mode == .collapsed)
        rig.controller.set(.expanded, opener: .hover)
        rig.controller.reopened()
        #expect(rig.ui.mode == .collapsed)
        rig.controller.hotKeyPressed()
        #expect(rig.ui.privacy == .details && rig.controller.userOpened)
        rig.advance(10)
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        #expect(rig.events.value.isEmpty, "A clock jump without a rendered card cannot carry over arming")
        try await rig.settle { rig.frame(.approvalCard) != nil }
        #expect(!rig.ui.approval.armed)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value.isEmpty, "Elapsed time alone cannot restore the previous card's focus")
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func restoredApprovalNeverBindsAnUnknownWaiterToALaterSession() async throws {
        let rig = try await CardRig.make([], sessions: [], opener: nil, display: notificationDisplay())
        let share = rig.controller.makeMenu()
        share.performActionForItem(at: try #require(share.items.firstIndex { $0.title == "Share Counts Only" }))
        let restore = rig.controller.makeMenu()
        restore.performActionForItem(at: try #require(restore.items.firstIndex { $0.title == "Restore Details" }))

        // The live coordinator refuses unknown sessions. Even a waiter injected without a
        // context must not become approvable when another process reports the same session id.
        rig.requests.value = one()
        rig.controller.approvalsChanged()
        rig.controller.store.ingest(envelope("SessionStart", session: "a", ts: 1, cwd: "\(home)/Projects/site"))
        rig.controller.hotKeyPressed()
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.armTheCard(requireArmed: false)
        #expect(!rig.ui.approval.armed)
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        #expect(rig.events.value.isEmpty)

        rig.requests.value = [request("r2", session: "a")]
        rig.controller.approvalsChanged()
        try await rig.armTheCard()
        rig.controller.performApproval(.allow("r2"), input: .accessibilityPress)
        #expect(rig.events.value == ["decide r2 allow"])
    }

    @Test(arguments: [false, true])
    func aReplacementProcessCannotInheritTheOldWaitersReview(openFirst: Bool) async throws {
        let rig = try await peek(one(), pid: 31_001)
        let target = IslandTarget.reviewPeek("a", requestID: "r1")
        if openFirst {
            rig.controller.perform(target)
            try await rig.armTheCard()
        }
        let store = rig.controller.store
        let context = try #require(store.sessionContext(for: "a"))
        store.ingest(envelope("SessionStart", session: "a", ts: 10, pid: 31_002, cwd: "\(home)/Projects/site"))
        try #require(store.sessionContext(for: "a") != context)
        rig.controller.perform(target)
        rig.controller.perform(.approval(.reviewTerminal("r1")))
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.deny("r1")))
        #expect(rig.ui.permissionReview == nil)
        #expect(rig.requests.value == one())
        #expect(rig.events.value.isEmpty)
    }

    @Test func allSessionsDoesNotUnbindARequestFromItsOriginalProcess() async throws {
        let rig = try await peek(one(), pid: 31_001)
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let store = rig.controller.store
        let context = try #require(store.sessionContext(for: "a"))
        store.ingest(envelope("SessionStart", session: "a", ts: 10, pid: 31_002, cwd: "\(home)/Projects/site"))
        try #require(store.sessionContext(for: "a") != context)
        rig.controller.perform(.approval(.showSessions))
        #expect(rig.ui.permissionReview == nil)
        try await rig.settle { rig.frame(.approval(.terminal("a"))) != nil }
        try await rig.armTheCard(requireArmed: false)
        #expect(!rig.ui.approval.armed)
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.terminal("a")))
        #expect(rig.requests.value == one())
        #expect(rig.events.value.isEmpty)
    }

    @Test(arguments: [false, true])
    func occlusionRestartsTheVisibleSecondForTheReviewedRequest(inList: Bool) async throws {
        let rig = try await peek(one())
        rig.controller.approvalWindowOccluded = { _, ui in ui.occluded }
        rig.ui.occluded = false
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        if inList { rig.controller.perform(.approval(.showSessions)) }
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        rig.advance(0.75)
        rig.ui.occluded = true
        rig.advance(0.75)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(!rig.ui.approval.armed)
        #expect(rig.events.value.isEmpty)

        rig.ui.occluded = false
        rig.advance(0.75)
        rig.controller.perform(.approval(.allow("r1")))
        #expect(!rig.ui.approval.armed)
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aStationarySecondMouseDownAndBodyClickDoNotCreditTheChord() async throws {
        let rig = try await peek(one())
        let target = IslandTarget.reviewPeek("a", requestID: "r1")
        let row = try await rig.permissionRow(target)
        let spot = CGPoint(x: row.minX + 18, y: row.midY)
        try #require(rig.controller.hit(spot) == target)
        rig.point(spot.x, spot.y)
        rig.advance(5)
        try rig.click(at: spot)
        try #require(rig.ui.permissionReview?.id == "r1")
        try await rig.settle("the review card") { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        let card = try rig.rect(.approvalCard)
        try #require(card.contains(spot), "The original mouse point \(spot) should overlap the review card \(card)")
        try #require(rig.controller.hit(spot) == .approvalCard, "The second mouse-down must hit the card at the original point")
        try rig.click(at: spot, count: 2)
        rig.advance(Motion.rowClickGuard + 0.01)
        try rig.click(at: spot)
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value.isEmpty)
        rig.point(spot.x + 4, spot.y)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aStationaryMouseDownStillDoesNotCreditTheChordInAllSessions() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        let card = try rig.rect(.approvalCard)
        let spot = CGPoint(x: card.midX, y: card.midY)
        rig.point(spot.x, spot.y)
        rig.controller.perform(.approval(.showSessions))
        try await rig.armTheCard()
        try #require(rig.controller.hit(spot) == .approvalCard)
        try rig.click(at: spot)
        rig.chord()
        #expect(rig.events.value.isEmpty)
        rig.point(spot.x + 4, spot.y)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func hoveringAndHoldingReturnLeaveTheNotificationPassive() async throws {
        let rig = try await peek(one())
        let target = IslandTarget.reviewPeek("a", requestID: "r1")
        try await rig.settle { rig.frame(target) != nil }
        try rig.pointOn(target)
        rig.advance(5)
        rig.controller.handle(.activate)
        rig.chord(isRepeat: true)
        rig.controller.perform(.approval(.allow("r1")))
        try await rig.settleStable()
        #expect(rig.ui.mode == .peek)
        #expect(rig.ui.permissionReview == nil)
        #expect(!rig.ui.approval.armed)
        #expect(rig.frame(.approval(.allow("r1"))) == nil)
        #expect(rig.frame(.approval(.deny("r1"))) == nil)
        #expect(rig.events.value.isEmpty)
    }

    @Test func accessibilityReviewStartsAProtectedCardAndIgnoresHiddenListActions() async throws {
        let rig = try await peek(one() + [request("other", session: "b")])
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        #expect(rig.ui.permissionReview?.id == "r1")
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.armTheCard()

        let allSessions = IslandTarget.approval(.showSessions)
        #expect(rig.controller.keyRows(includeSessionDetails: true) == [allSessions, .approvalCard, .approval(.reviewTerminal("r1"))])
        #expect(rig.ui.targets.allSatisfy { ApprovalNotificationReview.contains($0.target, request: one()[0]) })
        rig.controller.handle(.find)
        rig.controller.handle(.jumpIndex(1))
        rig.controller.perform(.jump("b"))
        rig.controller.perform(.approval(.show("b")))
        rig.controller.perform(.approval(.terminal("b")))
        #expect(rig.ui.destination == .glance)
        #expect(rig.ui.permissionReview?.id == "r1")
        #expect(rig.events.value.isEmpty)

        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value == ["decide r1 allow"])
        #expect(rig.ui.mode == .collapsed)
        #expect(rig.requests.value.map(\.id) == ["other"])
    }

    @Test func aHeldPointerAndAutomaticFocusDoNotCountAsMovementInReview() async throws {
        let rig = try await peek(one())
        let target = IslandTarget.reviewPeek("a", requestID: "r1")
        let row = try await rig.permissionRow(target)
        rig.point(row.midX, row.midY)
        rig.advance(5)
        rig.controller.perform(target)
        try #require(rig.ui.permissionReview?.id == "r1")
        try await rig.armTheCard()
        try #require(rig.frame(.approval(.allow("r1"))) != nil, "VoiceOver can press Allow when the card is armed")

        rig.controller.voiceOverArmsChord = true
        rig.controller.voiceOverMoved(onCard: true, byUser: false)
        rig.chord()
        #expect(rig.events.value.isEmpty)
        try rig.pointOn(.approvalCard)
        rig.chord(isRepeat: true)
        #expect(rig.events.value.isEmpty)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func movingTheKeyboardHighlightAllowsTheExistingChordAfterArming() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        rig.controller.handle(.tab(1))
        #expect(rig.ui.hovered == .approval(.showSessions))
        rig.controller.handle(.tab(1))
        #expect(rig.ui.hovered == .approvalCard)
        rig.controller.handle(.activate)
        #expect(rig.events.value.isEmpty)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aResolvedReviewRejectsItsOldButtonsAndLeavesTheNextRequestWaiting() async throws {
        let rig = try await peek(one() + [request("r2", session: "a", age: 1)])
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        rig.requests.value.removeFirst()
        rig.controller.perform(.approval(.allow("r1")))
        rig.controller.perform(.approval(.deny("r2")))
        rig.controller.perform(.approval(.reviewTerminal("r1")))
        #expect(rig.events.value.isEmpty)
        rig.controller.approvalsChanged()
        #expect(rig.ui.mode == .collapsed)
        #expect(rig.ui.permissionReview == nil)
        #expect(rig.ui.approval.open?.id == "r2")
        #expect(!rig.ui.approval.armed)
    }

    @Test func allSessionsLeavesTheRequestWaitingAndRestartsTheListCardClock() async throws {
        let rig = try await peek(one())
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try await rig.armTheCard()
        rig.controller.perform(.approval(.showSessions))
        #expect(rig.ui.mode == .expanded)
        #expect(rig.ui.permissionReview == nil)
        #expect(!rig.ui.approval.armed)
        #expect(rig.requests.value == one())
        rig.controller.perform(.approval(.reviewTerminal("r1")))
        rig.controller.perform(.approval(.allow("r1")))
        #expect(rig.events.value.isEmpty)
        try await rig.settle { rig.frame(.approval(.terminal("a"))) != nil }
    }

    @Test func aFreshListOpenRestoresItsTransitionAndKeepsTheOriginalRequestBinding() async throws {
        let rig = try await peek(one(), pid: 31_001)
        rig.controller.perform(.reviewPeek("a", requestID: "r1"))
        try #require(rig.ui.permissionReview?.id == "r1")
        rig.controller.perform(.approval(.showSessions))
        #expect(rig.ui.returningFromPermissionReview)

        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .hotKey)
        #expect(!rig.ui.returningFromPermissionReview)
        #expect(rig.ui.approval.open?.id == "r1")

        let store = rig.controller.store
        let context = try #require(store.sessionContext(for: "a"))
        store.ingest(envelope("SessionStart", session: "a", ts: 10, pid: 31_002, cwd: "\(home)/Projects/site"))
        try #require(store.sessionContext(for: "a") != context)
        rig.controller.perform(.approval(.terminal("a")))
        #expect(rig.requests.value == one())
        #expect(rig.events.value.isEmpty)
    }

    @Test func anOversizedNotificationCanBeDeniedOrHandedBackButCannotBeAllowed() async throws {
        let oversized = request("r1", session: "a", input: ["command": lines(300)])
        for terminal in [false, true] {
            let rig = try await peek([oversized])
            rig.controller.perform(.reviewPeek("a", requestID: "r1"))
            try await rig.armTheCard()
            #expect(rig.frame(.approval(.allow("r1"))) == nil)
            #expect(rig.frame(.approval(.deny("r1"))) != nil)
            rig.controller.perform(.approval(.allow("r1")))
            try rig.pointOn(.approvalCard)
            rig.chord()
            #expect(rig.events.value.isEmpty)
            if terminal {
                try rig.click(.approval(.reviewTerminal("r1")))
                await rig.turn()
                #expect(rig.events.value == ["handBack a", "jump a"])
            } else {
                try rig.click(.approval(.deny("r1")))
                #expect(rig.events.value == ["decide r1 deny"])
            }
            #expect(rig.ui.permissionReview == nil)
        }
    }
}

// MARK: - What the user did on one request is not an interaction with the next

@MainActor
@Suite struct ApprovalCardCarryOverTests {
    @Test func theQueueAdvancingWithinASessionNeedsANewInteraction() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "a", age: 10)])
        try await rig.readyForChord()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
        try await rig.settleStable()
        try #require(rig.ui.approval.open?.id == "r2")
        try await rig.armTheCard()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"], "the touch and the highlight were for r1")
        // A fresh key move: down to the row and back up to the card.
        rig.controller.key(keyCode: 125, characters: nil)
        rig.controller.key(keyCode: 126, characters: nil)
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow", "decide r2 allow"])
    }

    /// Decided: a highlight key pressed on the card counts as acting even when the highlight cannot move
    /// (Up at the top), because it is a deliberate key press after this request appeared.
    @Test func aClampedUpOnTheCardIsAKeyPressThatCounts() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "a", age: 10)])
        try await rig.readyForChord()
        rig.chord()
        try await rig.settleStable()
        try #require(rig.ui.approval.open?.id == "r2")
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard, "the highlight stayed on the card")
        rig.chord()
        try #require(rig.events.value == ["decide r1 allow"], "nothing has acted since r2 appeared")
        rig.controller.key(keyCode: 126, characters: nil)
        try #require(rig.ui.hovered == .approvalCard, "Up at the top leaves the highlight where it was")
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow", "decide r2 allow"])
    }

    @Test func aNewCardUnderARestingPointerThatAlreadyTouchedTheIslandIsRefused() async throws {
        let probe = try await CardRig.make(one())
        let spot = try probe.rect(.approvalCard)
        let rig = try await CardRig.make([], sessions: ["a"])
        // The user moves the pointer inside the island, then rests it where the card will appear.
        rig.point(spot.midX, spot.midY)
        rig.point(spot.midX + 1, spot.midY)
        rig.advance(5)
        rig.requests.value = one()
        rig.controller.approvalsChanged()
        try await rig.settle { rig.frame(.approvalCard) != nil }
        try await rig.settleStable()
        rig.controller.refreshPointer()
        try await rig.armTheCard()
        try #require(rig.ui.hovered == .approvalCard, "the resting pointer is on the card: focus is there")
        rig.chord()
        #expect(rig.decisions.isEmpty, "the touch was made before this request appeared")
        // The user acting now is a touch.
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }

    @Test func aPointerTouchOnOneRequestDoesNotCarryToTheNext() async throws {
        let rig = try await CardRig.make([request("r1", session: "a", age: 20), request("r2", session: "a", age: 10)])
        try await rig.armTheCard()
        try rig.pointOn(.approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
        try await rig.settleStable()
        try #require(rig.ui.approval.open?.id == "r2")
        rig.controller.refreshPointer()
        try await rig.armTheCard()
        rig.controller.refreshPointer()
        try #require(rig.ui.hovered == .approvalCard)
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"], "the pointer has not moved since r2 appeared")
        rig.nudge()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow", "decide r2 allow"])
    }

    /// The outer guard in `decide`: the island must be the user's even when every other rule says yes.
    @Test func aCardThatIsNotTheUsersIsNeverAnswered() async throws {
        let rig = try await CardRig.make(one())
        try await rig.readyForChord()
        rig.controller.revokeUserOpenedForTests()
        try #require(!rig.controller.userOpened)
        try #require(rig.ui.approval.armed, "the card still shows armed, so only the guard refuses")
        rig.chord()
        rig.denyChord()
        rig.controller.performApproval(.allow("r1"), input: .accessibilityPress)
        rig.controller.performApproval(.deny("r1"), input: .buttonClick)
        #expect(rig.decisions.isEmpty)
        // The same state, once the user opens the island again, answers.
        try await rig.reopen()
        try await rig.readyForChord()
        rig.chord()
        #expect(rig.events.value == ["decide r1 allow"])
    }
}

// MARK: - The jump to the next waiting session hands the request back

@MainActor
@Suite struct ApprovalCardWaitingJumpTests {
    private func waiting(_ rig: CardRig, session: String, agent: String) {
        var e = envelope("PermissionRequest", session: session, ts: 50, cwd: "\(home)/Projects/site",
                         extra: ["tool_name": agent == "codex" ? "shell" : "Bash", "tool_input": ["command": "npm test"]])
        e["agent"] = agent
        rig.controller.store.ingest(e)
    }

    @Test(arguments: ["claude", "codex"])
    func theWaitingHotKeyHandsBackThenJumps(agent: String) async throws {
        let tool = agent == "codex" ? "shell" : "Bash"
        let rig = try await CardRig.make([request("r1", session: "a", agent: agent, tool: tool)], agents: ["a": agent])
        waiting(rig, session: "a", agent: agent)
        try #require(rig.controller.store.sessions["a"]?.phase == .attention)
        rig.controller.jumpToNextWaitingSession()
        await rig.turn()
        #expect(rig.events.value == ["handBack a", "jump a"], "\(agent)")
        #expect(rig.ui.approval.open == nil, "the card left with the hand-back")
        #expect(rig.decisions.isEmpty)
    }

    @Test func aWaitingSessionWithNoRequestJumpsWithoutAHandBack() async throws {
        let rig = try await CardRig.make([], sessions: ["a"])
        waiting(rig, session: "a", agent: "claude")
        try #require(rig.controller.store.sessions["a"]?.phase == .attention)
        rig.controller.jumpToNextWaitingSession()
        await rig.turn()
        #expect(rig.events.value == ["jump a"])
    }
}

// MARK: - How the card is drawn

@MainActor
@Suite struct ApprovalCardAppearanceTests {
    init() { _ = TestEnv.support }

    private func card(lit: Bool, session: AgentSession? = nil, labels: RowLabels = RowLabels([])) -> some View {
        let ui = IslandUI()
        let r = request("r1", session: "a")
        ui.approval = ApprovalDisplay(open: r, userOpened: true, armed: true)
        ui.hovered = lit ? .approvalCard : nil
        return ApprovalCardView(request: r, display: ui.approval, session: session, labels: labels, ui: ui, referenceDate: nil)
            .frame(width: 540)
            .background(Color.black)
            .environment(\.bellhopSnapshot, true)
    }

    /// The red channel, 0 to 255, at a pixel of a render at 2x.
    private func red(_ view: some View, x: Int, y: Int) throws -> Double {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let color = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return Double(color.redComponent * 255)
    }

    @Test func theHighlightedCardIsDrawnLighterThanTheUnlitOne() throws {
        let unlit = try red(card(lit: false), x: 8, y: 60)
        let lit = try red(card(lit: true), x: 8, y: 60)
        let raised = try red(Rectangle().fill(Theme.fillRaised).frame(width: 20, height: 20), x: 10, y: 10)
        #expect(abs(unlit - raised) <= 1, "the unlit card is the raised grey: \(unlit) against \(raised)")
        #expect(lit - unlit >= 5, "lit \(lit) against unlit \(unlit)")
    }

    @Test func increaseContrastLiftsTheTextLevelsAndFillsInASnapshot() throws {
        func level(_ style: some ShapeStyle, _ increased: Bool) throws -> Double {
            let swatch = Rectangle().fill(style).frame(width: 20, height: 20).background(Color.black)
                .environment(\.bellhopSnapshotContrast, increased)
            return try red(swatch, x: 10, y: 10)
        }
        let text2 = (try level(Theme.text2, false), try level(Theme.text2, true))
        let text3 = (try level(Theme.text3, false), try level(Theme.text3, true))
        // Values are as drawn (the renderer's own blending), so the claims are relative: each level
        // rises, and a lifted text3 is the normal text2, as the levels say.
        #expect(text2.1 - text2.0 >= 20, "text2 \(text2)")
        #expect(text3.1 - text3.0 >= 20, "text3 \(text3)")
        #expect(abs(text3.1 - text2.0) <= 1, "text3 lifted \(text3.1), text2 \(text2.0)")
        let fill = (try level(Theme.fillControl, false), try level(Theme.fillControl, true))
        #expect(fill.1 > fill.0, "fillControl \(fill)")
    }

    private func denyPixel(increased: Bool) throws -> Double {
        let button = ApprovalButton(label: "Deny", key: "\u{2318}D", style: .deny)
            .background(Color.black)
            .environment(\.bellhopSnapshotContrast, increased)
        // 4 pt in from the left edge at 2x, mid height: inside the fill, left of the label.
        return try red(button, x: 8, y: Int(ApprovalLayout.buttonHeight))
    }

    @Test func denyIsALiveGreyThatStepsUpUnderIncreaseContrast() throws {
        let normal = try denyPixel(increased: false)
        let increased = try denyPixel(increased: true)
        let control = try red(Rectangle().fill(Theme.fillControl).frame(width: 20, height: 20).background(Color.black), x: 10, y: 10)
        let link = try red(Rectangle().fill(Color.clear).frame(width: 20, height: 20).background(Color.black), x: 10, y: 10)
        #expect(increased - normal >= 8, "Deny \(normal) normal, \(increased) with Increase Contrast")
        #expect(normal > control, "Deny \(normal) is brighter than the flat control fill \(control)")
        #expect(normal - link >= 60, "Deny \(normal) is a filled button; the terminal link has no fill (\(link))")
        #expect(Theme.fillDeny.color(increased: true) != Theme.fillDeny.color(increased: false))
    }

    /// The header band of a 2x render as ink runs: a run is columns with any pixel lighter than the
    /// card's own fill, joined while the gap between them is under 6 pt (a word space is about 3 pt).
    private func headerRuns(_ view: some View) throws -> [ClosedRange<Double>] {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        var runs: [ClosedRange<Double>] = []
        var last: Int?
        var start = 0
        for x in 0..<rep.pixelsWide {
            let ink = (16..<56).contains { y in
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.redComponent * 255 > 90
            }
            guard ink else { continue }
            if let l = last, x - l > 12 { runs.append(Double(start) / 2...Double(l) / 2); start = x }
            else if last == nil { start = x }
            last = x
        }
        if let l = last { runs.append(Double(start) / 2...Double(l) / 2) }
        return runs
    }

    @Test func theHeaderDrawsTheRowsMetaWithinItsWidthUnderALongTitle() throws {
        var s = AgentSession(id: "a", at: t0)
        s.cwd = "\(home)/Projects/site"
        s.model = "claude-sonnet-5-5"
        s.title = "Refactor the Codex hook installer to preserve user hooks and back up config"
        let labels = RowLabels([s])
        let plan = ApprovalCardView.headerMeta(s, labels: labels)
        try #require(plan.text.contains("Sonnet"), "the row's meta names the model: \(plan.text)")
        try #require(plan.text.contains("site"), "and the folder: \(plan.text)")
        let with = try headerRuns(card(lit: false, session: s, labels: labels))
        let alone = try headerRuns(card(lit: false, session: nil, labels: RowLabels([])))
        // Title, meta and the elapsed time are three runs when the meta is drawn; with the harness
        // label alone the label is only about 66 pt wide.
        try #require(with.count >= 3, "title, meta and elapsed: \(with)")
        let meta = with[with.count - 2]
        let width = meta.upperBound - meta.lowerBound
        #expect(width <= Double(ApprovalCardView.metaWidth) + 1, "the meta stays within its width: \(width)")
        #expect(width > 120, "and shows more than the harness label: \(width), alone \(alone)")
    }

    @Test func theCardsHeaderCarriesTheRowsMeta() {
        var s = AgentSession(id: "a", at: t0)
        s.cwd = "\(home)/Projects/bellhop"
        let labels = RowLabels([s])
        let plan = ApprovalCardView.headerMeta(s, labels: labels)
        #expect(plan.text == RowMeasure.plan(s, labels: labels, peek: false).text)
        #expect(plan.text.hasPrefix("Claude Code"))
        #expect(plan.text.contains(" · "), "the harness is followed by the rest of the row's meta: \(plan.text)")
    }
}
