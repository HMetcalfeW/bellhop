import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

// The home, topic and detail pages of Agent settings as drawn: which parts of a row are targets, which
// row is lit, what VoiceOver reads and where colour is. Demo states and fakes only: no process starts.

private let notch = CGSize(width: 200, height: 37)
private let bodyWidth = Metrics.expandedWidth
private let pageHeight = AgentsSettingsView.height
private let tall: CGFloat = 1_200
private let fast = HarnessRowID("claude.fast")

private func stub(_ action: AgentsAction) -> IslandTarget { .jump("agents:\(action)") }

private func notchUI(hovering action: AgentsAction? = nil) -> IslandUI {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    ui.hovered = action.map(stub)
    return ui
}

@MainActor private func image(_ view: some View) throws -> Shot {
    let renderer = ImageRenderer(content: view.environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark))
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage, "the view did not render"))
}

@MainActor private func render(_ model: AgentsSettingsModel, route: AgentsRoute, hover: AgentsAction? = nil,
                               focus: AgentsAction? = nil) throws -> Shot {
    let ui = notchUI(hovering: hover)
    return try image(SettingsIslandFrame(ui: ui, route: .main, pageHeight: pageHeight) {
        VStack(spacing: 0) {
            Color.clear.frame(height: notch.height)
            AgentsSettingsView(model: model, ui: ui, route: route, targets: AgentsTargets(map: stub), keyFocus: focus)
                .frame(height: pageHeight)
        }
    })
}

private func hues(_ px: Shot) -> Int {
    px.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(px.width), height: CGFloat(px.height)), over: 24).count
}

@MainActor private final class Page {
    var targets: [TargetFrame] = []
    var region: CGRect?
    var host: NSView?
    var window: NSWindow?

    func frame(_ action: AgentsAction) -> CGRect? { targets.first { $0.target == stub(action) }?.rect }

    /// The labels and values VoiceOver finds on the page.
    func spoken() -> [String] {
        guard let host else { return [] }
        var pending = NSAccessibility.unignoredChildrenForOnlyChild(from: host).compactMap { $0 as? NSObject }
        var visited: Set<ObjectIdentifier> = []
        var found: [String] = []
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
            found += [attribute("accessibilityLabel", legacy: "AXDescription"),
                      attribute("accessibilityTitle", legacy: "AXTitle"),
                      attribute("accessibilityValue", legacy: "AXValue")].compactMap { $0 as? String }
            let children = attribute("accessibilityChildren", legacy: "AXChildren") as? [Any] ?? []
            pending += NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
        }
        return found
    }
}

/// `read` lays the page out for VoiceOver to be asked about: a plain stack, whose rows exist as
/// accessibility elements without a scrolling window on screen. It registers no list region.
@MainActor private func live(_ model: AgentsSettingsModel, route: AgentsRoute, read: Bool = false,
                             until ready: (Page) -> Bool = { _ in true }) async throws -> Page {
    let page = Page()
    let ui = notchUI()
    let size = CGSize(width: bodyWidth, height: notch.height + tall)
    let view = VStack(spacing: 0) {
        Color.clear.frame(height: notch.height)
        AgentsSettingsView(model: model, ui: ui, route: route, targets: AgentsTargets(map: stub)).frame(height: tall)
    }
    .frame(width: size.width, height: size.height, alignment: .top)
    .coordinateSpace(name: IslandSpace.name)
    .environment(\.colorScheme, .dark)
    // SwiftUI builds the tree VoiceOver reads only while it believes something is reading.
    .environment(\.accessibilityEnabled, true)
    .environment(\.bellhopSnapshot, read)
    .onPreferenceChange(TargetFramesKey.self) { page.targets = $0 }
    .onPreferenceChange(ScrollRegionsKey.self) { page.region = $0[.subMode] }
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    page.host = host
    page.window = window
    try await mainActorWait { (read || page.region != nil) && ready(page) }
    return page
}

private func isRowTarget(_ frame: TargetFrame, of actions: [AgentsAction]) -> Bool {
    actions.contains { stub($0) == frame.target }
}

// MARK: - Targets

@MainActor @Suite struct AgentTopicViewsTargetTests {
    init() { _ = TestEnv.support }

    @Test func aSwitchRowOpensItsPageExceptWhereItsSwitchIsDrawn() async throws {
        let page = try await live(.demo(.topicOpen), route: .topic(.model),
                                  until: { $0.frame(.open(fast)) != nil })
        let body = try #require(page.frame(.open(fast)))
        let toggle = try #require(page.frame(.toggle(fast)))
        #expect(toggle.width == 44 && abs(toggle.height - 32) < 0.01, "\(toggle)")
        #expect(body.contains(toggle) && body.width == 540)
        // The controller's own hit test, over the frames the page registered.
        let rig = SettingsClickGuardTests.Rig()
        rig.c.ui.targets = page.targets
        #expect(rig.c.hit(CGPoint(x: toggle.midX, y: toggle.midY)) == stub(.toggle(fast)))
        for point in [CGPoint(x: body.minX + 20, y: body.midY), CGPoint(x: toggle.minX - 2, y: toggle.midY),
                      CGPoint(x: body.maxX - 1, y: body.midY)] {
            #expect(rig.c.hit(point) == stub(.open(fast)), "\(point)")
        }
    }

    @Test func theCombinedRulesRegisterAnOpeningAndTheFixedProviderRegistersNothing() async throws {
        let agents = AgentsSettingsModel.demo(.claude)
        let open = AgentsAction.open(AgentTopics.rulesRow)
        let permissions = try await live(agents, route: .topic(.permissions), until: { $0.frame(open) != nil })
        #expect(permissions.frame(open) != nil)
        #expect(permissions.frame(.toggle(AgentTopics.rulesRow)) == nil)

        let fact = HarnessRowID("claude.provider")
        let provider = try await live(agents, route: .topic(.provider), until: { $0.frame(.fold(.provider)) != nil })
        #expect(provider.frame(.open(fact)) == nil && provider.frame(.toggle(fact)) == nil)
    }

    @Test func aRowThatOpensAPageEndsInAChevronAndARowThatStatesAFactDoesNot() throws {
        let row = AgentRow(id: HarnessRowID("claude.allow"), label: "Rules", value: "1 allow", fullValue: "1 allow",
                           valueIsUnset: false, origin: nil, warning: nil, locked: false, opens: false, control: nil)
        func drawn(_ detail: HarnessRowID?) throws -> Int {
            let item = AgentTopicRow(row: row, explanation: nil, detail: detail, keyAction: detail.map { .open($0) })
            let px = try image(AgentsTopicRowView(item: item, harness: .claude, place: .only, ui: notchUI(),
                                                  targets: AgentsTargets(map: stub))
                .padding(.horizontal, SettingsGrid.inset).frame(width: bodyWidth, height: 32).background(Color.black))
            return px.brightest(in: CGRect(x: 533, y: 8, width: 7, height: 16))
        }
        let opening = try drawn(row.id), fact = try drawn(nil)
        #expect(opening > 60 && opening != fact, "\(opening) \(fact)")
    }

    @Test(arguments: [AgentsDemoState.detailInfo, .detailUnset, .detailLong, .rules, .rulesCounts])
    func aReadOnlyDetailRegistersNoTarget(state: AgentsDemoState) async throws {
        let agents = AgentsSettingsModel.demo(state)
        let route = try #require(state.route)
        guard case .list(let id) = route else { Issue.record("not a detail"); return }
        #expect(agents.detail(id)?.metaNote == "Read-only")
        let page = try await live(agents, route: route)
        #expect(page.targets.isEmpty, "\(page.targets.map(\.target))")
    }

    @Test func aRuleSpeaksItsActionAndSourceWithItsText() async throws {
        let page = try await live(.demo(.rules), route: .list(AgentTopics.rulesRow), read: true)
        #expect(page.spoken().contains { $0.contains("Bash(demo-command-1 *)") && $0.contains("Allow · settings.json") })
    }

    @Test func aCountOnlyRulesPageSpeaksOneAvailabilityNotice() async throws {
        let page = try await live(.demo(.rulesCounts), route: .list(AgentTopics.rulesRow), read: true)
        let spoken = page.spoken()
        #expect(spoken.filter { $0 == "Only the count is available." }.count == 1)
        #expect(spoken.contains("ALLOW · 45") && spoken.contains("ASK · 17") && spoken.contains("DENY · 108"))
    }

    @Test(arguments: ["invalid", "unreadable", "stale", "ok"], [true, false])
    func filteredSettingsSpeakOneReadWarningAndOnlyReportAConfirmedEmptyResult(state: String,
                                                                               hasMatch: Bool) async throws {
        let folder = "/fixture"
        let user = HarnessFile(layer: .user, path: "/Users/you/.claude/settings.json", state: "ok")
        let isStale = state == "stale"
        let local = HarnessFile(layer: .local, path: folder + "/.claude/settings.local.json",
                                state: isStale ? "ok" : state)
        let mode = HarnessReading(id: "claude.mode", value: .string("default"), origin: .user)
        let snapshot = HarnessSnapshot(harness: .claude, cwd: folder, files: [local, user], readings: hasMatch ? [mode] : [])
        let store = isStale ? HarnessSettingsStore(demo: [.claude: .failed(.unreadable)], kept: [.claude: snapshot])
            : HarnessSettingsStore(demo: [.claude: .loaded(snapshot)])
        let agents = AgentsSettingsModel(store: store, folders: { [folder] }, home: "/Users/you", fileExists: { _ in true })
        agents.perform(.pickFolder(folder))
        agents.perform(.configuredOnly)
        let spoken = try await live(agents, route: .home, read: true).spoken()
        let warning: String? = switch state {
        case "invalid": "A settings file is invalid."
        case "unreadable": "A settings file couldn’t be read."
        case "stale": "Couldn't read settings.json."
        default: nil
        }
        if let warning { #expect(spoken.filter { $0.contains(warning) }.count == 1) }
        #expect(!spoken.contains { $0.contains("The latest read failed.") })
        #expect(spoken.contains("Default mode") == hasMatch)
        #expect(spoken.contains("No configured settings") == (warning == nil && !hasMatch))
    }

    @Test(arguments: ["effective-count", "layer-count", "effective-length", "layer-length", "below", "count-only"])
    func rulesSpeakABoundsNoticeOnlyAtAProjectedListOrRuleCap(_ source: String) async throws {
        let maxCount = ClaudeSettingsProjection.maxListItems
        let maxLength = ClaudeSettingsProjection.maxStringCharacters
        let longRule = String(repeating: "x", count: maxLength)
        let value: HarnessValue = switch source {
        case "effective-count": .list((0..<maxCount).map { "Read(/fixture/\($0))" })
        case "effective-length": .list([longRule])
        case "count-only": .count(maxCount)
        default: .list(["Read"])
        }
        let layer: HarnessValue? = switch source {
        case "layer-count": .list(Array(repeating: "Read", count: maxCount))
        case "layer-length": .list([longRule])
        case "below": .list(Array(repeating: String(longRule.dropLast()), count: maxCount - 1))
        default: nil
        }
        let reading = HarnessReading(id: "claude.allow", value: value, origin: .user,
                                     layers: layer.map { [HarnessLayerValue(layer: .user, value: $0)] } ?? [])
        let snapshot = HarnessSnapshot(harness: .claude, readings: [reading])
        let agents = AgentsSettingsModel(store: HarnessSettingsStore(demo: [.claude: .loaded(snapshot)]), home: "/Users/you")
        let spoken = try await live(agents, route: .list(AgentTopics.rulesRow), read: true).spoken()
        let notices = spoken.filter { $0.contains("Rules may be incomplete") }
        let expectsNotice = source != "below" && source != "count-only"
        #expect(notices.count == (expectsNotice ? 1 : 0))
        if expectsNotice {
            #expect(notices.first?.contains("\(maxCount)") == true)
            #expect(notices.first?.contains("\(maxLength)") == true)
        }
    }

    @Test func theDisclosureIsOneRowTargetThatShowsTheFoldedRowsAndSaysItsState() async throws {
        let agents = AgentsSettingsModel.demo(.topic)
        let folded = try #require(agents.topicPage(.model)).folded
        let closed = try await live(agents, route: .topic(.model), until: { $0.frame(.fold(.model)) != nil })
        let disclosure = try #require(closed.frame(.fold(.model)))
        #expect(disclosure.width == 540 && disclosure.height >= 32)
        #expect(closed.targets.filter { $0.target == stub(.fold(.model)) }.count == 1)
        #expect(folded.allSatisfy { closed.frame(.open($0.id)) == nil })
        let shut = try await live(agents, route: .topic(.model), read: true).spoken()
        #expect(shut.contains("collapsed") && !shut.contains("expanded"), "\(shut)")

        agents.perform(.fold(.model))
        let open = try await live(agents, route: .topic(.model), until: { $0.frame(.fold(.model)) != nil })
        for row in folded {
            let frame = try #require(open.frame(.open(row.id)), "\(row.row.label)")
            #expect(frame.minY >= (open.frame(.fold(.model))?.maxY ?? 0), "under the disclosure")
        }
        let unfolded = try await live(agents, route: .topic(.model), read: true).spoken()
        #expect(unfolded.contains("expanded") && !unfolded.contains("collapsed"), "\(unfolded)")
    }

    @Test func restartButtonsAreOnTheHomeOnly() async throws {
        let agents = AgentsSettingsModel.demo(.restart)
        let restart = AgentsAction.restart("demo-idle")
        let home = try await live(agents, route: .home, until: { $0.frame(restart) != nil })
        #expect(home.frame(restart) != nil)
        for route in [AgentsRoute.topic(.model), .list(HarnessRowID("claude.model"))] {
            let page = try await live(agents, route: route, until: { !$0.targets.isEmpty })
            #expect(page.frame(restart) == nil, "\(route)")
        }
    }

    @Test(arguments: [AgentsRoute.topic(.model), .list(HarnessRowID("claude.model"))])
    func aPageWithNothingReadDrawsOnlyTheStatus(route: AgentsRoute) async throws {
        let loading = try await live(.demo(.loading), route: route)
        #expect(loading.targets.isEmpty)
        let words = try await live(.demo(.loading), route: route, read: true).spoken()
        #expect(words.contains("Reading Codex's settings…"), "\(words)")
        let failed = try await live(.demo(.invalid), route: route, until: { $0.frame(.retry) != nil })
        #expect(failed.targets.map(\.target) == [stub(.retry)])
    }

    @Test func rowsKeptAfterAFailedReadStillOpenButNoSwitchIsATarget() async throws {
        let agents = AgentsSettingsModel.demo(.topicFailedStale)
        let rows = try #require(agents.topicPage(.tools)).rows
        #expect(rows.contains { $0.row.control != nil })
        let page = try await live(agents, route: .topic(.tools),
                                  until: { page in page.frame(.retry) != nil && page.targets.count > 1 })
        #expect(rows.allSatisfy { page.frame(.toggle($0.id)) == nil })
        #expect(rows.compactMap(\.detail).allSatisfy { page.frame(.open($0)) != nil })
    }

    @Test(arguments: [AgentsDemoState.claude, .codex, .noPrompt, .long])
    func everyTargetOfATopicPageIsOneOfItsRows(state: AgentsDemoState) async throws {
        for topic in AgentsTopic.allCases {
            let agents = AgentsSettingsModel.demo(state)
            guard let content = agents.topicPage(topic) else { continue }
            agents.perform(.fold(topic))
            let known = agents.keyRows(for: .topic(topic))
                + (content.rows + content.folded).compactMap(\.detail).map { .open($0) }
            let page = try await live(agents, route: .topic(topic), until: { !$0.targets.isEmpty || known.isEmpty })
            for target in page.targets {
                #expect(isRowTarget(target, of: known), "\(state) \(topic): \(target.target)")
            }
        }
    }
}

// MARK: - The lit row

@MainActor @Suite struct AgentTopicViewsFocusTests {
    init() { _ = TestEnv.support }

    @Test(arguments: [
        (AgentsDemoState.claude, AgentsAction.openTopic(.model), AgentsAction.openTopic(.model)),
        (.claude, .openFolder, .openFolder),
        (.topic, .fold(.model), .fold(.model)),
        (.topicOpen, .open(fast), .open(fast)),
        // Back from a switch row's page leaves the key on its switch: the row is what lights.
        (.topicOpen, .toggle(fast), .open(fast)),
        (.more, .openTopic(.git), .openTopic(.git)),
    ])
    func theKeyboardsRowIsDrawnAsAHoveredOne(state: AgentsDemoState, focus: AgentsAction, hovered: AgentsAction) throws {
        let agents = AgentsSettingsModel.demo(state)
        let route = try #require(state.route)
        let plain = try render(agents, route: route)
        let focused = try render(agents, route: route, focus: focus)
        #expect(!focused.isEqual(to: plain), "Return would act on an unlit row")
        #expect(try focused.isEqual(to: render(agents, route: route, hover: hovered)))
    }

    @Test func theSettingsViewLightsTheRowBackReturnedToForTheKeys() throws {
        let rig = SettingsClickGuardTests.Rig()
        rig.c.harnessStore = AgentsSettingsModel.demo(.claude).store
        rig.c.wireSettings()
        rig.c.perform(.settings(.open))
        rig.c.perform(.settings(.openPage(.agents)))
        for _ in 0..<5 { rig.c.handle(.move(1)) }
        rig.c.handle(.right)
        rig.c.handle(.close)
        let model = try #require(rig.c.settingsModel)
        let opener = SettingsAction.agents(.openTopic(.model))
        #expect(model.route == .agents(.home) && model.keyFocus == opener)
        func drawn(hovering: IslandTarget?) throws -> Shot {
            let ui = notchUI()
            ui.hovered = hovering
            let size = SettingsView.bodySize(notch: notch, pageHeight: model.pageHeight)
            return try image(SettingsIslandFrame(model: model, ui: ui)
                .frame(width: 760, height: size.height, alignment: .top))
        }
        let focused = try drawn(hovering: nil)
        #expect(try focused.isEqual(to: drawn(hovering: .settings(opener))), "lit as the pointer would light it")
        model.clearKeyFocus()
        #expect(try !focused.isEqual(to: drawn(hovering: nil)))
    }
}

// MARK: - Colour and words

@MainActor @Suite struct AgentTopicViewsContentTests {
    init() { _ = TestEnv.support }

    private func home(_ row: AgentHomeRow) throws -> Shot {
        try image(AgentsHomeRowView(row: row, place: .only, ui: notchUI(), targets: AgentsTargets(map: stub))
            .padding(.horizontal, SettingsGrid.inset).frame(width: bodyWidth, height: 56).background(Color.black))
    }

    private func row(value: String = "High", warnings: [AgentWarning] = [], fallback: Bool = false,
                     override: Bool = false) -> AgentHomeRow {
        AgentHomeRow(topic: .model, title: "Model & effort", value: value, valueIsFallback: fallback,
                     sentence: "New sessions use High effort.", warnings: warnings, projectOverride: override)
    }

    @Test func projectOverrideIsGreyTextAndOnlyAWarningDrawsColour() throws {
        let plain = try home(row()), overridden = try home(row(override: true))
        #expect(!plain.isEqual(to: overridden), "the words are drawn")
        #expect(hues(overridden) == 0, "and they are grey")
        #expect(hues(try home(row(value: "", warnings: [.promptsOff]))) > 0)
    }

    @Test func eachWarningHasItsOwnDotAndSaysItsWords() throws {
        let one = hues(try home(row(value: "", warnings: [.promptsOff])))
        let two = hues(try home(row(value: "", warnings: [.promptsOff, .fullAccess])))
        #expect(one > 0 && two == 2 * one, "\(one) \(two)")
        let spoken = AgentsHomeRowView.spoken(row(value: "", warnings: [.promptsOff, .fullAccess]))
        #expect(spoken == "Prompts off, Full access, New sessions use High effort.")
    }

    @Test func aHomeRowSaysItsValueWhatQualifiesItAndItsSentence() {
        #expect(AgentsHomeRowView.spoken(row()) == "High, New sessions use High effort.")
        #expect(AgentsHomeRowView.spoken(row(fallback: true, override: true))
                == "High, No value in visible settings, Project override, New sessions use High effort.")
    }

    private func topicRow(value: String = "Cached", unset: Bool = false, locked: Bool = false,
                          control: AgentControl? = .choice) -> AgentTopicRow {
        let id = HarnessRowID("codex.web")
        let row = AgentRow(id: id, label: "Web search", value: value, fullValue: value, valueIsUnset: unset,
                           origin: locked ? "Managed" : nil, warning: nil, locked: locked, opens: false,
                           control: control)
        return AgentTopicRow(row: row, explanation: "Lets Codex search.", detail: id, keyAction: .open(id))
    }

    @Test func aTopicRowSaysItsValueSourceAndExplanation() {
        #expect(AgentsTopicRowView.spoken(topicRow()) == "Cached, Lets Codex search.")
        #expect(AgentsTopicRowView.spoken(topicRow(unset: true))
                == "Cached, No value in visible settings, Lets Codex search.")
        #expect(AgentsTopicRowView.spoken(topicRow(locked: true, control: nil))
                == "Cached, from Managed, Locked by managed settings., Lets Codex search.")
    }

    @Test func aProjectOverrideIsOneNoteUnderTheSourcesAndNoRepeatedRows() async throws {
        let route = AgentsRoute.list(HarnessRowID("claude.model"))
        let note = "This project sets it to Sonnet. Changing your default won’t change it here."
        let spoken = try await live(.demo(.choiceOverridden), route: route, read: true).spoken()
        #expect(spoken.filter { $0 == note }.count == 1, "\(spoken)")
        #expect(!spoken.contains("In effect for this folder") && !spoken.contains("Saved in settings.json"),
                "\(spoken)")
        let plain = try await live(.demo(.choice), route: route, read: true).spoken()
        #expect(!plain.contains { $0.hasPrefix("This project sets it to") }, "\(plain)")
    }

    @Test func aSwitchRowLeavesItsStateToTheSwitch() async throws {
        #expect(AgentsTopicRowView.spoken(topicRow(value: "Off", control: .toggle(on: false))) == "Lets Codex search.")
        let spoken = try await live(.demo(.topicOpen), route: .topic(.model), read: true).spoken()
        #expect(spoken.contains("Fast mode") && spoken.contains("off"), "\(spoken)")
    }
}
