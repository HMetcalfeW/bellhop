import AppKit
import Foundation
import SwiftUI
import Testing
import BellhopSupport
@testable import Bellhop

@Suite struct SessionRowDetailTests {
    @Test func densityChangesAddedContextWhileKeepingTheObservedActionTruthful() throws {
        var session = AgentSession(id: "working", at: at(1))
        session.cwd = "/Projects/bellhop"
        session.branch = "appearance"
        session.apply("SessionStart", ["session_title": "Check the rows", "model": "claude-sonnet-4-6"], at: at(2))
        session.apply("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/Projects/Menu.swift"]], at: at(5))
        let row = try #require(SessionReadout.make([session], now: at(47), home: "/").first)
        #expect(row.task == "Check the rows" && row.project == "bellhop")
        #expect(RowText.sessionStatus(row, possiblyStaleApproval: false) == "Working")
        #expect(RowText.sessionAge(row.freshness) == "42s")
        #expect(RowText.sessionContext(row) == "Claude Code · appearance · Sonnet 4.6")
        #expect(RowText.sessionActivity(session, readout: row, detail: .brief) == nil)
        #expect(RowText.sessionActivity(session, readout: row, detail: .standard)?.text == "Requested read Menu.swift")
        let brief = SessionRowLayout(session, detail: .brief)
        let standard = SessionRowLayout(session, detail: .standard)
        let detailed = SessionRowLayout(session, detail: .detailed)
        #expect(brief.height < standard.height && standard.height < detailed.height)
        #expect(!brief.showsAge && standard.showsAge && detailed.showsAge)
        #expect(!standard.showsMetadata && detailed.showsMetadata)

        let expired = try #require(SessionReadout.make([session], now: at(305), home: "/").first)
        #expect(RowText.sessionStatus(expired, possiblyStaleApproval: false) == "Stale")
        #expect(RowText.sessionMark(expired.state) == .idle)
        #expect(RowText.sessionActivity(session, readout: expired, detail: .standard)?.text == "No recent activity")
        #expect(RowText.headerRight([session], now: at(305)) == nil)
    }

    @MainActor @Test(arguments: AppearancePreferences.Detail.allCases, [false, true])
    func longTitlesGetTwoLinesAndProjectStaysBelow(detail: AppearancePreferences.Detail, wideProject: Bool) throws {
        let now = at(5)
        let title = "Check keyboard navigation when several sessions ask a question at once"
        var session = AgentSession(id: "working", at: at(1))
        session.apply("SessionStart", ["session_title": title], at: at(2))
        session.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test"]], at: at(3))
        // An exception claims some of the title's width for its caption.
        session.apply("StopFailure", ["error_details": "The fixture timed out"], at: at(4))
        let ui = IslandUI()
        ui.mode = .expanded

        func render(project: String) throws -> (Shot, SessionRowLayout) {
            session.cwd = "/Projects/\(project)"
            let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
            let label = try #require(readout.project)
            #expect((RowMeasure.meta(label) > SessionRowLayout.maxProjectWidth) == wideProject)
            let layout = SessionRowLayout(session, readout: readout, detail: detail, section: "Needs you")
            let row = SessionListRow(session: session, readout: readout, ui: ui, layout: layout)
            let renderer = ImageRenderer(content: row.frame(width: SessionRowLayout.width)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            return (Shot(try #require(renderer.cgImage)), layout)
        }

        let (first, layout) = try render(project: wideProject ? "Keyboard Workflow and Rendering Prototype" : "Keyboard")
        let (second, _) = try render(project: wideProject ? "Accessibility Workflow and Rendering Prototype" : "Accessibility")
        let left = SessionRowLayout.leading + Metrics.markColumn + SessionRowLayout.contentGap
        let headline = CGRect(x: left, y: layout.top, width: layout.titleWidth, height: layout.titleHeight)
        let secondary = CGRect(x: left, y: headline.maxY + SessionRowLayout.spacing,
                               width: SessionRowLayout.maxProjectWidth, height: SessionRowLayout.line)
        #expect(layout.fit.titleLines == 2)
        #expect(CGFloat(first.height) == layout.height && first.height == second.height)
        #expect(CGFloat(first.width) == SessionRowLayout.width && first.width == second.width)
        #expect(first.matches(headline, second, headline))
        #expect(!first.matches(secondary, second, secondary))
    }

    @MainActor @Test func aFrozenTitleKeepsItsHeightAndSpeaksTheCurrentActivityAndStatus() throws {
        let now = at(5)
        var session = AgentSession(id: "working", at: at(1))
        session.cwd = "/Work/Projects/Bellhop"
        session.apply("SessionStart", ["session_title": "Check focus after returning from Usage"], at: at(2))
        session.apply("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test"]], at: at(3))
        let frozen = FrozenOrder(Metrics.groups([session]), now: now)
        let initial = SessionRowLayout(session, detail: .standard, section: "Working", frozen: frozen)
        let ui = IslandUI()
        ui.mode = .expanded

        session.title = "Check keyboard navigation when several sessions ask a question at the same time in different sessions"
        session.apply("PreToolUse", ["tool_name": "Edit", "tool_input": ["file_path": "/Projects/IslandView.swift"]], at: at(4))
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
        let layout = SessionRowLayout(session, readout: readout, detail: .standard, section: "Working", frozen: frozen)
        let natural = SessionRowLayout(session, readout: readout, detail: .standard, section: "Working")
        #expect(!layout.showsCaption)
        #expect(layout.fit == initial.fit && layout.height == initial.height)
        #expect(natural.fit.titleLines == 2 && natural.height == initial.height + SessionRowLayout.line)
        #expect(Metrics.contentHeight([session], [], detail: .standard, now: now)
                == Metrics.contentHeight([session], [], frozen: frozen, detail: .standard, now: now) + SessionRowLayout.line)

        let names = rowNames(SessionListRow(session: session, readout: readout, ui: ui, layout: layout), height: layout.height)
        #expect(names.contains { $0.contains("Check keyboard navigation when several sessions ask a question at the same time…") })
        #expect(names.contains { $0.contains("Requested edit IslandView.swift") })
        #expect(names.contains { $0.contains("Bellhop") })
        #expect(names.contains { $0.contains("Working") })
        #expect(!names.contains { $0.contains("Called shell") })
    }

    @MainActor @Test func briefSpeaksTheQuietStatusWithoutAnAge() throws {
        var session = AgentSession(id: "working", at: at(1))
        session.apply("UserPromptSubmit", ["prompt": "Check layout"], at: at(2))
        let readout = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        let layout = SessionRowLayout(session, readout: readout, detail: .brief, section: "Working")
        let row = SessionListRow(session: session, readout: readout, ui: IslandUI(), layout: layout)
        let names = rowNames(row, height: layout.height)
        #expect(!layout.showsCaption && !layout.showsAge)
        #expect(names.contains { $0.contains("Claude Code, Working") })
        #expect(!names.contains { $0.contains("Updated") })
    }

    @MainActor @Test(arguments: [AppearancePreferences.Detail.standard, .detailed],
                      [(59, "59m"), (60, "1h00"), (599, "9h59"), (600, "10h00"), (1439, "23h59"),
                       (7217, "120h17"), (60017, "1000h17")])
    func sessionAgeDrawsEveryDigit(detail: AppearancePreferences.Detail, example: (Int, String)) throws {
        let (minutes, expected) = example
        let now = at(60 * 60 * 24 * 60)
        let updated = now.addingTimeInterval(-Double(minutes * 60))
        var session = AgentSession(id: "old-session", at: updated)
        session.apply("SessionStart", ["session_title": "Check elapsed time in the session row"], at: updated)
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)

        let reference = try renderAgeFixture(
            Text(expected).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.glanceMetadata)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 80, height: SessionRowLayout.line, alignment: .trailing))
        let firstInk = try #require((0..<reference.width).first {
            reference.litSpan(column: $0, rows: 0..<reference.height, over: 4) != nil
        })
        let ageWidth = CGFloat(reference.width - firstInk + 1)
        let expectedAge = CGRect(x: CGFloat(firstInk - 1), y: 0, width: ageWidth, height: SessionRowLayout.line)

        for isPreview in [false, true] {
            let width: CGFloat = isPreview ? 400 : SessionRowLayout.width
            let layout = SessionRowLayout(session, readout: readout, detail: detail, section: "Ready",
                                          width: width, showsDisclosure: !isPreview)
            let row = SessionListRow(session: session, readout: readout, ui: IslandUI(), layout: layout,
                                     previewPreferences: isPreview ? AppearancePreferences(detail: detail) : nil)
            let actual = try renderAgeFixture(row.frame(width: width))
            let disclosureRoom = isPreview ? 0
                : SessionRowLayout.trailing + SessionRowLayout.disclosureWidth + SessionRowLayout.disclosureGap
            let actualAge = CGRect(x: width - disclosureRoom - ageWidth, y: layout.top,
                                   width: ageWidth, height: SessionRowLayout.line)
            #expect(actual.matches(actualAge, reference, expectedAge),
                    "Expected the complete, right-aligned \(expected) label at width \(width)")
            if !isPreview {
                #expect(rowNames(row, height: layout.height).contains { $0.contains("Updated \(expected) ago") })
            }
        }
    }

    @Test func olderAgeTakesTitleRoomWithoutMovingFrozenRows() throws {
        var session = AgentSession(id: "aging", at: at(1))
        session.apply("SessionStart", ["session_title": "Watch the age cross ten hours"], at: at(2))
        let justBefore = at(2 + 599 * 60)
        let initialReadout = try #require(SessionReadout.make([session], now: justBefore, home: "/").first)
        let nextReadout = try #require(SessionReadout.make([session], now: justBefore.addingTimeInterval(60), home: "/").first)
        let initial = SessionRowLayout(session, readout: initialReadout, detail: .standard, section: "Ready")
        let title = try #require(initialReadout.task)
        let width = SessionRowLayout.width - initial.titleWidth + RowMeasure.title(title)
        let before = SessionRowLayout(session, readout: initialReadout, detail: .standard, section: "Ready", width: width)
        var frozen = FrozenOrder(Metrics.groups([session]), now: justBefore)
        frozen.sessionFits[session.id] = before.fit
        let after = SessionRowLayout(session, readout: nextReadout, detail: .standard, section: "Ready",
                                     frozen: frozen, width: width)
        let natural = SessionRowLayout(session, readout: nextReadout, detail: .standard, section: "Ready", width: width)
        #expect(before.ageWidth == 32)
        #expect(after.ageWidth > before.ageWidth)
        #expect(before.titleWidth - after.titleWidth == after.ageWidth - before.ageWidth)
        #expect(before.fit.titleLines == 1 && natural.fit.titleLines == 2)
        #expect(after.fit == before.fit && after.height == before.height)
    }

    @MainActor private func renderAgeFixture<V: View>(_ view: V) throws -> Shot {
        let renderer = ImageRenderer(content: view.background(Color.black)
            .environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
        return Shot(try #require(renderer.cgImage))
    }

    @MainActor @Test func hoveringLeavesSecondaryTextInPlace() throws {
        var session = AgentSession(id: "working", at: at(1))
        session.cwd = "/Projects/Bellhop"
        session.apply("SessionStart", ["session_title": "Check the fixture"], at: at(2))
        session.apply("Stop", ["last_assistant_message":
            "The navigation fixture now covers moving between rows and returning from the last row to the beginning."], at: at(3))
        let readout = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        let layout = SessionRowLayout(session, readout: readout, detail: .standard, section: "Your turn")
        let ui = IslandUI()
        ui.mode = .expanded
        func render() throws -> Shot {
            let row = SessionListRow(session: session, readout: readout, ui: ui, layout: layout)
                .frame(width: SessionRowLayout.width)
                .background(Color.black)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(ImageRenderer(content: row).cgImage))
        }
        // The hover backing also changes. Match the bright text mask, independent of the backing.
        let before = try render()
        ui.hovered = .jump(session.id)
        let after = try render()
        let left = SessionRowLayout.leading + Metrics.markColumn + SessionRowLayout.contentGap
        let actionsLeft = SessionRowLayout.width - SessionRowLayout.trailing - SessionRowLayout.disclosureWidth
            - SessionRowLayout.disclosureGap - SessionRowLayout.hoverActionsWidth
        let top = layout.top + layout.titleHeight + SessionRowLayout.spacing
        let region = CGRect(x: left, y: top, width: actionsLeft - left, height: SessionRowLayout.line)
        let beforeBright = before.brightness(in: region)
        let afterBright = after.brightness(in: region)
        let stride = Int(region.width)
        let changed = zip(beforeBright, afterBright).filter { abs($0.0 - $0.1) > 40 }
        #expect(stride > 0 && changed.isEmpty)
    }

    @MainActor private func rowNames(_ row: SessionListRow, height: CGFloat) -> [String] {
        let host = NSHostingView(rootView: row.frame(width: SessionRowLayout.width).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: SessionRowLayout.width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return withExtendedLifetime(window) { accessibleRowNames(in: host) }
    }

    /// The island as it is drawn, so the flags the list hands to its rows are the ones under test.
    @MainActor @Test(arguments: [false, true], [false, true])
    func theListSpeaksAWorkerPermissionAsAPromptOnlyWhenItsCardIsLive(possiblyStale: Bool, liveCard: Bool) async throws {
        let now = Snapshot.fixtureDate
        var session = try #require(Snapshot.workerPermissionReviewShot(now: now).store.ordered.first)
        if possiblyStale {
            let worker = try #require(session.subagents.first)
            let request = CodexSubagents.Request(id: worker.id, time: now, attention: try #require(session.attention),
                                                 briefIdentity: UUID(), possiblyStale: true)
            session.replaceCodexSubagents([worker], requests: [request], questions: [],
                                          possiblyStaleWorkerIDs: [worker.id], at: now)
        }
        let ui = IslandUI()
        ui.mode = .expanded
        ui.agentTree.toggleSession(session.id)
        if liveCard { ui.approval.waiting = [session.id] }
        let size = Metrics.bodySize(.expanded, ui, [session], [], now: now)
        var frames: [TargetFrame] = []
        let view = ExpandedView(sessions: [session], history: [], ui: ui, now: now, referenceDate: now)
            .frame(width: size.width, height: size.height, alignment: .top)
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopSnapshot, true)
            .environment(\.accessibilityEnabled, true)
            .onPreferenceChange(TargetFramesKey.self) { frames = $0 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { frames.contains { $0.target == .jump(session.id) } }
        let names = withExtendedLifetime(window) { accessibleRowNames(in: host) }
        func says(_ text: String) -> Bool { names.contains { $0.contains(text) } }

        #expect(says("review-release-branch asks: Allow Bash?") == liveCard)
        #expect(says("review-release-branch · Bash request in Codex") != liveCard)
        let stale = possiblyStale ? " (1 possibly stale)" : ""
        #expect(says("Expanded, 1 agent pending review\(stale)") != liveCard)
        #expect(says("Expanded, 1 agent waiting\(stale)") == liveCard)
        #expect(says("Permission") == (liveCard && !possiblyStale))
        #expect(says("Pending review") != liveCard)
    }

    enum AroundAFailure: CaseIterable {
        case noRequest, requestAfter, requestBefore, secondRequestAfter, requestBeforeAnOrdinaryFailure
    }

    @MainActor @Test(arguments: [true, false], AroundAFailure.allCases)
    func thePeekOfAFailureNamesOnlyARequestNewerThanIt(inPeek: Bool, order: AroundAFailure) async throws {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let request = workerGitFetch("worker")
        // A resumed main thread has a rollout of another name, whose failure leaves worker requests open.
        let failure: [String: Any] = [
            "turn_id": "turn", "error": "Rate limited",
            "transcript_path": "/tmp/rollout-10101010-1010-1010-1010-101010101010.jsonl",
        ]
        var events: [(String, [String: Any])] = [("SessionStart", [:]), ("PreToolUse", request)]
        switch order {
        case .noRequest: events += [("StopFailure", failure)]
        case .requestAfter: events += [("StopFailure", failure), ("PermissionRequest", request)]
        case .requestBefore: events += [("PermissionRequest", request), ("StopFailure", failure)]
        case .secondRequestAfter:
            events += [("PermissionRequest", request), ("StopFailure", failure),
                       ("PermissionRequest", workerGitFetch("second"))]
        case .requestBeforeAnOrdinaryFailure:
            events += [("PermissionRequest", request), ("StopFailure", ["turn_id": "turn", "error": "Rate limited"])]
        }
        for (index, event) in events.enumerated() {
            store.ingest(agentEnvelope(event.0, session: "s", agent: "codex", ts: Double(index + 1), extra: event.1))
        }
        let session = try #require(store.sessions["s"])
        try #require(session.phaseForDisplay == .error)
        let leftOpen: [AroundAFailure] = [.requestAfter, .requestBefore, .secondRequestAfter]
        try #require(session.isFailedBehindWorkerPermission == leftOpen.contains(order))

        let names = try await accessibleNames(of: session, inPeek: inPeek)
        func says(_ text: String) -> Bool { names.contains { $0.contains(text) } }
        let asker: String? = switch order {
        case .requestAfter: "worker"
        case .secondRequestAfter: "second"
        case .noRequest, .requestBefore, .requestBeforeAnOrdinaryFailure: nil
        }
        let named = inPeek && asker != nil
        #expect(says("Bash request in Codex") == named, "\(names)")
        if named, let asker { #expect(says("Subagent \(asker) · Bash request in Codex"), "\(names)") }
        #expect(says("Rate limited") != named, "\(names)")
    }

    @MainActor @Test func thePeekAfterARestartStillNamesARequestNewerThanTheFailure() async throws {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let spool = store.codexHome.appendingPathComponent("spool")
        let now = Date().timeIntervalSince1970
        let failure = agentEnvelope("StopFailure", session: "s", agent: "codex", ts: now - 2,
                                    extra: ["turn_id": "turn", "error": "Rate limited"])
        try CodexRootSpool.save(failure, at: spool.appendingPathComponent("s.json"))
        try CodexSpool.save(agentEnvelope("PermissionRequest", session: "s", agent: "codex", ts: now - 1,
                                          extra: workerGitFetch("worker")), in: spool, home: store.codexHome)
        store.loadSpool(at: spool)
        let session = try #require(store.sessions["s"])
        try #require(session.isFailedBehindWorkerPermission)

        let names = try await accessibleNames(of: session, inPeek: true)
        #expect(names.contains { $0.contains("Subagent worker · Bash request in Codex") }, "\(names)")
    }

    /// The raw phase stays `.attention` behind the failure, so height and drawing can disagree.
    @MainActor @Test(arguments: [true, false])
    func aFailedRowReservesTheActionLineOnlyWhereItDrawsIt(inPeek: Bool) async throws {
        let session = try failedBehindAWorkerPermission()
        let detail = try #require(session.attention?.detail)

        let draws = try await accessibleNames(of: session, inPeek: inPeek).contains { $0.contains(detail) }

        #expect(draws != inPeek)
        #expect(Metrics.rowHeight(session, peek: inPeek) == (inPeek ? Metrics.rowBase : Metrics.rowAttention))
        let ui = IslandUI()
        ui.peekID = session.id
        #expect(Metrics.bodySize(.peek, ui, [session], []).height == ui.notch.height + Metrics.rowBase + 10)
        // The open list draws no action line for any request.
        var answered = session
        answered.replaceCodexSubagents(session.subagents, requests: [], questions: [],
                                       possiblyStaleWorkerIDs: [], at: at(10))
        #expect(SessionRowLayout(session, detail: .standard).height
                == SessionRowLayout(answered, detail: .standard).height)
    }

    @MainActor @Test func anOrdinaryRequestKeepsItsRowAndPeekHeights() {
        var session = AgentSession(id: "s", at: at(1))
        session.agent = "codex"
        session.apply("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "git fetch"]], at: at(2))

        #expect(Metrics.rowHeight(session) == Metrics.rowAttention)
        let ui = IslandUI()
        ui.peekID = session.id
        #expect(Metrics.bodySize(.peek, ui, [session], []).height == ui.notch.height + Metrics.decisionPeekRow + 10)
    }

    @MainActor private func failedBehindAWorkerPermission() throws -> AgentSession {
        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = TestEnv.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let request = workerGitFetch("worker")
        let events: [(String, [String: Any])] = [
            ("SessionStart", [:]), ("PreToolUse", request),
            ("StopFailure", ["turn_id": "turn", "error": "Rate limited",
                             "transcript_path": "/tmp/rollout-10101010-1010-1010-1010-101010101010.jsonl"]),
            ("PermissionRequest", request),
        ]
        for (index, event) in events.enumerated() {
            store.ingest(agentEnvelope(event.0, session: "s", agent: "codex", ts: Double(index + 1), extra: event.1))
        }
        let session = try #require(store.sessions["s"])
        try #require(session.isFailedBehindWorkerPermission)
        return session
    }

    private func workerGitFetch(_ worker: String) -> [String: Any] {
        ["agent_id": worker, "turn_id": "turn", "tool_name": "Bash",
         "tool_input": ["command": "git fetch", "sandbox_permissions": "require_escalated"]]
    }

    /// The names a session's row exposes, hosted as the peek or the list draws it.
    @MainActor private func accessibleNames(of session: AgentSession, inPeek: Bool) async throws -> [String] {
        try #require(DecisionPeekContent(session, localWaiting: [])?.kind == nil)
        let ui = IslandUI()
        ui.mode = inPeek ? .peek : .expanded
        var frames: [TargetFrame] = []
        let size = CGSize(width: Metrics.expandedWidth, height: 120)
        let view = SessionRow(session: session, ui: ui, labels: RowLabels([session]), animateIn: false,
                              inPeek: inPeek, referenceDate: Snapshot.fixtureDate)
            .frame(width: size.width, height: size.height, alignment: .top)
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopSnapshot, true)
            .environment(\.accessibilityEnabled, true)
            .onPreferenceChange(TargetFramesKey.self) { frames = $0 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { frames.contains { $0.target == .jump(session.id) } }
        return withExtendedLifetime(window) { accessibleRowNames(in: host) }
    }

    @Test func onlyRoutineStatusMatchingTheHeadingIsQuiet() {
        #expect(!RowText.showsGlanceStatus("Working", section: "Working"))
        #expect(!RowText.showsGlanceStatus("Your turn", section: "Your turn"))
        #expect(RowText.showsGlanceStatus("Your turn", section: "Working"))
        #expect(RowText.showsGlanceStatus("Working", section: nil))
        for caption in ["Ready", "Needs you", "Failed", "Question", "Permission", "Possibly stale", "Stale", "Unknown"] {
            #expect(RowText.showsGlanceStatus(caption, section: caption))
        }
    }

    @MainActor private func accessibleRowNames(in host: NSView) -> [String] {
        var pending = NSAccessibility.unignoredChildrenForOnlyChild(from: host).compactMap { $0 as? NSObject }
        var visited: Set<ObjectIdentifier> = []
        var names: [String] = []
        while let node = pending.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            func attribute(_ name: String, legacy: String) -> Any? {
                let selector = NSSelectorFromString(name)
                if node.responds(to: selector), let value = node.perform(selector) {
                    return value.takeUnretainedValue()
                }
                let getter = NSSelectorFromString("accessibilityAttributeValue:")
                return node.responds(to: getter) ? node.perform(getter, with: legacy)?.takeUnretainedValue() : nil
            }
            names += [attribute("accessibilityLabel", legacy: "AXDescription"),
                      attribute("accessibilityTitle", legacy: "AXTitle"),
                      attribute("accessibilityValue", legacy: "AXValue")].compactMap { $0 as? String }
            let children = attribute("accessibilityChildren", legacy: "AXChildren") as? [Any] ?? []
            pending += NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
        }
        return names
    }

    @MainActor @Test(arguments: AppearancePreferences.Detail.allCases)
    func optedInClaudeCostRendersOnlyInDetailsAndDisappearsOnRevocation(detail: AppearancePreferences.Detail) throws {
        _ = TestEnv.support
        let support = soundTempDir("live-row-cost")
        defer { try? FileManager.default.removeItem(at: support) }
        let now = at(9)
        let usage = TaskUsage(codexRoot: support, support: support, claudeStatus: .installed, clock: { now })
        var session = AgentSession(id: "12345678-1234-1234-1234-123456789abc", at: at(1))
        session.apply("SessionStart", ["session_title": "Review fixtures"], at: at(2))
        session.apply("UserPromptSubmit", ["prompt": "Review fixtures"], at: at(3))
        let readout = try #require(SessionReadout.make([session], now: now, home: "/").first)
        if detail == .brief {
            #expect(RowText.sessionActivity(session, readout: readout, detail: detail) == nil)
        }
        let layout = SessionRowLayout(session, readout: readout, detail: detail)
        let ui = IslandUI()
        ui.mode = .expanded
        ui.taskUsage = usage
        func renderRow() throws -> Shot {
            let row = SessionListRow(session: session, readout: readout,
                                     ui: ui, layout: layout)
            let renderer = ImageRenderer(content: row.frame(width: Metrics.expandedWidth)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        func renderDetails() throws -> Shot {
            let details = SessionDetailsView(readout: readout, layout: SessionDetailLayout(readout, session: session),
                                             now: now, session: session, usage: usage)
            let renderer = ImageRenderer(content: details.frame(width: Metrics.expandedWidth)
                .background(Color.black).environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        let reading: [String: Any] = ["kind": "usage", "agent": "claude", "session_id": session.id,
                                      "total_cost_usd": 0.84, "ts": now.timeIntervalSince1970]
        usage.receive(reading)
        let disabled = try renderRow()
        let disabledDetails = try renderDetails()
        try #require(usage.setShowClaudeCost(true))
        usage.receive(reading)
        let enabled = try renderRow()
        let enabledDetails = try renderDetails()

        #expect(CGFloat(disabled.height) == layout.height && enabled.height == disabled.height)
        // Exclude the provider glyph, whose antialiasing varies between AppKit draws.
        let text = CGRect(x: Metrics.textInset, y: 0, width: Metrics.expandedWidth - Metrics.textInset, height: layout.height)
        #expect(enabled.matches(text, disabled, text))
        let amount = CGRect(x: 400, y: 0, width: 150, height: 24)
        #expect(!enabledDetails.matches(amount, disabledDetails, amount))

        try #require(usage.setShowClaudeCost(false))
        let revoked = try renderDetails()
        #expect(revoked.matches(amount, disabledDetails, amount))
    }

    @MainActor @Test func theCostLabelTakesItsRoomFromTheVerdictAndFromNothingElse() throws {
        var session = AgentSession(id: "cost-room", at: at(1))
        session.cwd = "/work/site"
        session.pullRequest = PullRequest(number: 27, isDraft: true,
                                          url: try #require(URL(string: "https://github.com/o/r/pull/27")),
                                          checkStatus: .failure)
        func readout(branchLength: Int) throws -> SessionReadout {
            session.branch = String(repeating: "b", count: branchLength)
            return try #require(SessionReadout.make([session], now: at(2), home: "/").first)
        }
        func line(_ row: SessionReadout, cost: String?) -> String {
            SessionDetailsView.contextLine(row, cost: cost) ?? ""
        }
        let cost = "Est. $0.84"
        // A line that fits its row only while no cost shares it.
        let tight = try #require((1...90).lazy.compactMap { try? readout(branchLength: $0) }.first {
            line($0, cost: nil).hasSuffix("Checks failed") && !line($0, cost: cost).contains("Checks")
        })
        #expect(line(tight, cost: cost) + " · Checks failed" == line(tight, cost: nil), "only the verdict goes")
        #expect(line(tight, cost: nil) == RowText.sessionContext(tight))

        let short = try readout(branchLength: 4)
        #expect(line(short, cost: cost).hasSuffix("#27 draft · Checks failed"))
        #expect(line(short, cost: cost) == line(short, cost: nil))
    }

    @MainActor @Test(arguments: [
        (0.006, "Estimated Claude session cost. Less than one cent in USD."),
        (1.0, "Estimated Claude session cost. $1.00 in USD."),
    ])
    func costAccessibilityLabelUsesTheTypedEstimate(usd: Double, expected: String) {
        #expect(SessionDetailsView.costAccessibilityLabel(SessionCostAmount(usd: usd)) == expected)
    }

    @Test func aDisambiguatedTitleReplacesItsSeparateFolderTag() throws {
        var first = AgentSession(id: "one-1", at: at(1))
        var second = AgentSession(id: "two-2", at: at(1))
        first.cwd = "/Projects/bellhop"
        second.cwd = first.cwd
        let sessions = [first, second]
        let tags = RowLabels(sessions).tags
        let row = try #require(SessionReadout.make(sessions, now: at(2), home: "/").first)
        let tag = try #require(tags[first.id])
        #expect(row.task == "New session · one-")
        #expect(RowText.sessionProject(row, tag: tag) == "bellhop")

        first.title = "Review the list"
        let named = try #require(SessionReadout.make([first, second], now: at(2), home: "/").first)
        #expect(RowText.sessionProject(named, tag: tag) == "bellhop · id one-")
    }

    @Test func folderTagsDoNotExposePrefixesOfRejectedIDs() throws {
        var first = AgentSession(id: "password=example-only-value", at: at(1))
        var second = AgentSession(id: "safe-2", at: at(1))
        first.cwd = "/Projects/bellhop"
        second.cwd = first.cwd
        let sessions = [first, second]
        let tag = try #require(RowLabels(sessions).tags[first.id])
        let row = try #require(SessionReadout.make(sessions, now: at(2), home: "/").first)

        #expect(row.task == nil)
        #expect(RowText.sessionProject(row, tag: tag) == "bellhop")
    }

    @Test func childQuestionKeepsItsSourceOriginalWordingAndOptionsAtEveryDensity() throws {
        var session = AgentSession(id: "parent", at: at(1))
        session.apply("SessionStart", ["session_title": "Check fixtures"], at: at(2))
        session.apply("UserPromptSubmit", ["prompt": "Check fixtures"], at: at(3))
        session.apply("SubagentStart", ["agent_id": "child", "agent_type": "Explore"], at: at(4))
        let before = Metrics.groups([session])
        session.apply("PreToolUse", [
            "agent_id": "child", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which fixture should I use?",
                                           "options": [["label": "Legacy"], ["label": "Current"]]]]],
        ], at: at(5))
        let question = try #require(session.attention)
        let savedSummary = session.setAttentionSummary("Choose a fixture", matching: question)
        #expect(savedSummary)
        let row = try #require(SessionReadout.make([session], now: at(9), home: "/").first)
        #expect(RowText.sessionStatus(row, possiblyStaleApproval: false) == "Question")
        #expect(RowText.sessionMark(row.state) == .attention)
        #expect(question.options == ["Legacy", "Current"])
        for density in AppearancePreferences.Detail.allCases {
            let frozen = FrozenOrder(before, detail: density)
            let visible = SessionRowLayout(session, detail: density, frozen: frozen)
            #expect(visible.fit == frozen.sessionFits[session.id])
            let activity = try #require(RowText.sessionActivity(session, readout: row, detail: density))
            #expect(activity.text == "Explore asks: Choose a fixture")
            #expect(activity.original == "Explore asks: Which fixture should I use?")
            let groups = Metrics.groups([session], frozen: frozen)
            let group = try #require(groups.first)
            #expect(group.title == "Working")
            #expect(RowText.sectionCounts(group, readouts: [row.id: row]) == [.init(title: "Needs you", count: 1)])
            #expect(Metrics.questionControl(in: groups, live: [session])?.count == 1)
        }
        let layout = SessionDetailLayout(row, session: session)
        #expect(layout.eventCapacity == 2)
        #expect(layout.detailCapacity == 1)
        #expect(SessionReadout.detailLines(for: session) == [.init(label: "Choices", text: "Legacy · Current")])
        #expect(row.recentEvents.map(RowText.sessionEvent) == ["Subagent observed · Explore", "Prompt submitted"])
    }

    @Test func readyFailureAndYourTurnAreDistinctAndMissingDataDoesNotInventActivity() throws {
        var session = AgentSession(id: "ready", at: .distantPast)
        session.agent = ""
        let missing = try #require(SessionReadout.make([session], now: at(1), home: "/").first)
        #expect(missing.project == nil && missing.task == nil)
        #expect(RowText.sessionAge(missing.freshness) == nil && RowText.sessionContext(missing) == nil)
        #expect(SessionDetailLayout(missing).eventCapacity == 0)
        #expect(RowText.sessionStatus(missing, possiblyStaleApproval: false) == "Unknown")

        session.apply("SessionStart", [:], at: at(2))
        let ready = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(ready, possiblyStaleApproval: false) == "Ready")
        session.apply("Interrupt", [:], at: at(3))
        let turn = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(turn, possiblyStaleApproval: false) == "Your turn")
        session.apply("StopFailure", ["error_details": "The network connection closed"], at: at(4))
        let failed = try #require(SessionReadout.make([session], now: at(5), home: "/").first)
        #expect(RowText.sessionStatus(failed, possiblyStaleApproval: false) == "Failed")
        #expect(RowText.sessionMark(failed.state) == .error)
        #expect(RowText.sessionActivity(session, readout: failed, detail: .brief)?.text == "The network connection closed")
    }

    @Test(arguments: AppearancePreferences.Detail.allCases)
    func tallDetailAddsOnlyItsOwnedSpaceToTheScrollableContent(detail: AppearancePreferences.Detail) throws {
        var owner = AgentSession(id: "owner", at: at(2))
        owner.title = String(repeating: "Long task heading ", count: 24)
        owner.cwd = "/Projects/owner"
        let others = (0..<18).map { AgentSession(id: "row-\($0)", at: at(2)) }
        let sessions = [owner] + others
        let row = try #require(SessionReadout.make(sessions, now: at(5), home: "/").first)
        #expect(row.task?.count ?? 0 <= 120)
        let disclosure = SessionDetailLayout(row)
        let open = [owner.id: disclosure]
        let reclaimed = detail == .detailed ? SessionRowLayout.line + SessionRowLayout.spacing : 0
        let full = Metrics.contentHeight(sessions, [], detail: detail)
        #expect(Metrics.contentHeight(sessions, [], detail: detail, sessionDetails: open)
                    == full + disclosure.height - reclaimed)
        #expect(Metrics.listHeight(sessions, [], detail: detail, sessionDetails: open) == Metrics.maxList)
        #expect(Metrics.contentHeight(others, [], detail: detail, sessionDetails: open)
                    == Metrics.contentHeight(others, [], detail: detail))
        #expect(Metrics.contentHeight(sessions, [], detail: detail, sessionDetails: open, represented: [owner.id])
                    == Metrics.contentHeight(others, [], detail: detail) + disclosure.height)
    }

    @MainActor @Test func theOpenDetailedRowLeavesContextToTheDisclosureAndKeepsBothTargets() async throws {
        let now = at(5)
        var session = AgentSession(id: "question", at: at(1))
        session.cwd = "/Projects/Bellhop"
        session.branch = "original-branch"
        session.pullRequest = PullRequest(number: 27, isDraft: true,
                                          url: try #require(URL(string: "https://github.com/o/r/pull/27")))
        session.apply("SessionStart", ["session_title": "Check the open question", "model": "claude-sonnet-4-6"], at: at(2))
        session.apply("PreToolUse", [
            "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which fixture should I use?",
                                           "options": [["label": "Legacy"], ["label": "Current"]]]]],
        ], at: at(3))
        let ui = IslandUI(appearance: IslandAppearance(AppearancePreferences(detail: .detailed)))
        ui.mode = .expanded
        ui.frozen = FrozenOrder(Metrics.groups([session]), detail: .detailed, now: now)

        func capture() async throws -> (names: [String], row: CGRect, disclosure: CGRect) {
            let size = Metrics.bodySize(.expanded, ui, [session], [], now: now)
            let row = IslandTarget.jump(session.id)
            let disclosure = IslandTarget.sessionDetails(session.id)
            var frames: [TargetFrame] = []
            let view = ExpandedView(sessions: [session], history: [], ui: ui, now: now, referenceDate: now)
                .frame(width: size.width, height: size.height, alignment: .top)
                .coordinateSpace(name: IslandSpace.name)
                .environment(\.bellhopSnapshot, true)
                .environment(\.accessibilityEnabled, true)
                .onPreferenceChange(TargetFramesKey.self) { frames = $0 }
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await mainActorWait { frames.contains { $0.target == row } && frames.contains { $0.target == disclosure } }
            return try withExtendedLifetime(window) {
                (accessibleRowNames(in: host),
                 try #require(frames.first { $0.target == row }?.rect),
                 try #require(frames.first { $0.target == disclosure }?.rect))
            }
        }

        let closed = try await capture()
        #expect(closed.names.contains { $0.contains("Claude Code · original-branch · Sonnet 4.6") })
        #expect(closed.names.contains("Collapsed"))

        let leading = try #require(Metrics.leadingQuestion([session], frozen: ui.frozen))
        ui.sessionDetails[session.id] = SessionDetailLayout(session: session, now: now, leadingQuestion: leading)
        session.branch = "current-branch"
        let open = try await capture()
        #expect(open.names.contains { $0.contains("Claude Code · current-branch · Sonnet 4.6 · #27 draft") })
        #expect(!open.names.contains { $0.contains("current-branch") && !$0.contains("#27 draft") })
        #expect(open.names.contains { $0.contains("Legacy · Current") })
        #expect(open.names.contains("Expanded"))
        #expect(open.row.minY == closed.row.minY && open.row.width == closed.row.width)
        #expect(open.row.height == closed.row.height - SessionRowLayout.line - SessionRowLayout.spacing)
        #expect(open.disclosure == closed.disclosure)
        #expect(open.disclosure.size == CGSize(width: SessionRowLayout.disclosureWidth, height: 28))
        #expect(open.row.minY <= open.disclosure.minY && open.disclosure.maxY <= open.row.maxY)
        #expect(!open.row.intersects(open.disclosure))
    }
}
