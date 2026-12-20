import AppKit
import Foundation
import Testing
@testable import Bellhop

private let slot = SoundSlot(bucket: "codex", moment: .finished)

/// One of each kind of settings control, list rows and not.
private let sampleActions: [SettingsAction] = [
    .open, .back, .toggleEnabled, .editSlot(slot), .playSlot(slot), .resetSlot(slot),
    .tab(.builtin), .choose(.none), .clipTone("system/Hero"), .chooseFile, .deleteClip("a"),
    .libraryPlaylist("p"), .librarySong("s"), .searchResult(0),
    .librarySongs, .libraryPlaylists, .libraryAction("x"), .submitSearch, .openStore("u"),
    .playDraft, .saveDraft,
]

// MARK: - Click table

@Suite struct SettingsClickTests {
    private func click(_ target: IslandTarget?, count: Int = 1, since: TimeInterval? = 5,
                       shown: IslandMode = .expanded) -> ClickAction {
        InteractionPolicy.click(ClickInput(shown: shown, target: target, clickCount: count, sinceOpen: since))
    }

    @Test(arguments: sampleActions, [1, 2, 3])
    func aSettingsTargetTakesOneClickAndOnlyAPlayRepeats(action: SettingsAction, count: Int) {
        let expected: ClickAction = count == 1 || action.survivesRepeatedClicks ? .perform(.settings(action)) : .none
        #expect(click(.settings(action), count: count) == expected)
    }

    @Test(arguments: sampleActions)
    func theRowGuardStillHoldsAfterAnOpen(action: SettingsAction) {
        let t = IslandTarget.settings(action)
        #expect(click(t, since: 0.24) == .none)
        #expect(click(t, since: 0.26) == .perform(t))
        #expect(click(t, since: 0) == .none)
        #expect(click(t, since: nil) == .perform(t))
    }

    @Test func aSettingsClickNeverExpandsOrCloses() {
        for count in 1...3 {
            for since in [nil, 0.0, 0.1, 0.3, 5.0] as [TimeInterval?] {
                #expect(click(.settings(.open), count: count, since: since, shown: .peek) != .expand)
                #expect(click(.settings(.open), count: count, since: since) != .expand)
            }
        }
    }

    @Test func otherTargetsKeepTheirRules() {
        #expect(click(.jump("a"), count: 2) == .none)
        #expect(click(.resume("h"), count: 3) == .none)
        #expect(click(.jump("a"), since: 0.24) == .none)
        #expect(click(.jump("a"), since: 0.26) == .perform(.jump("a")))
        #expect(click(.open, count: 2) == .expand)
        #expect(click(nil) == .none)
        #expect(click(.settings(.open), shown: .collapsed) == .expand)
    }
}

// MARK: - inList

@Suite struct TargetInListTests {
    @Test func sessionRowsAreInTheList() {
        for t in [IslandTarget.jump("a"), .resume("h"), .settings(.openHooks), .showMore, .historyToggle, .dismiss("a")] { #expect(t.inList) }
    }

    @Test func theNotchTargetIsNot() {
        #expect(!IslandTarget.open.inList)
    }

    @Test(arguments: sampleActions)
    func aSettingsTargetFollowsItsAction(action: SettingsAction) {
        #expect(IslandTarget.settings(action).inList == action.inList)
    }

    @Test func theGearBackTabsAndButtonsAreNotListRows() {
        for a in [SettingsAction.open, .back, .toggleEnabled, .tab(.search), .submitSearch, .playDraft, .saveDraft] {
            #expect(!IslandTarget.settings(a).inList)
        }
        for a in [SettingsAction.choose(.none), .chooseFile, .librarySong("s"), .searchResult(1), .libraryPlaylist("p")] {
            #expect(IslandTarget.settings(a).inList)
        }
    }
}

// MARK: - Geometry

@Suite struct SettingsGeometryTests {
    init() { _ = TestEnv.support }

    private let notches: [CGSize] = [
        CGSize(width: 200, height: 37), CGSize(width: 180, height: 32),
        CGSize(width: 232, height: 38), CGSize(width: 180, height: 24),  // the last is the no-notch pill
    ]

    private func ui(_ notch: CGSize, settings: Bool) -> IslandUI {
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .expanded
        ui.settingsOpen = settings
        return ui
    }

    @Test func scrollableSettingsPagesFitBelowTheNotchOnShortDisplays() {
        let ui = ui(notches[0], settings: true)
        ui.availableSettingsHeight = 200
        for route in [SettingsRoute.root, .appearance, .general, .usageAndCosts] {
            let model = SettingsModel.demo(route: route)
            ui.settingsModel = model
            #expect(model.pageHeight > 200)
            #expect(ui.settingsPageHeight(model) == 200)
            #expect(Metrics.bodySize(.expanded, ui, [], []).height == ui.notch.height + 200)
        }
    }

    private func sessions(_ n: Int) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        for i in 0..<n {
            store.ingest(envelope("SessionStart", session: "s\(i)", ts: Double(i), cwd: "/tmp/p\(i)"))
            store.ingest(envelope("UserPromptSubmit", session: "s\(i)", ts: 100, cwd: "/tmp/p\(i)", extra: ["prompt": "go"]))
        }
        return store
    }

    @Test func settingsBodyIsTheExpandedWidthByNotchPlusThePagesHeight() {
        let routes: [(SettingsRoute?, CGFloat)] = [
            (.root, SettingsLayout.root), (.hooks, SettingsLayout.height(for: .hooks)),
            (.general, SettingsLayout.general), (.usageAndCosts, SettingsLayout.height(for: .usageAndCosts)),
            (.appearance, SettingsLayout.appearance), (.waitingShortcut, SettingsLayout.compact), (.about, SettingsLayout.aboutLinks), (.main, SettingsLayout.full),
            (.phone, SettingsLayout.compact), (.phoneAlerts(.claude), SettingsLayout.compact),
            (.phonePairing, SettingsLayout.phonePairing), (.phoneSubscription, SettingsLayout.phonePairing),
            (.picker(SoundSlot(bucket: "claude", moment: .attention)), SettingsLayout.full),
            (.clip(SoundSlot(bucket: "claude", moment: .attention)), SettingsMetrics.clipHeight(showsOverview: true)),
        ]
        for n in notches {
            for (route, height) in routes {
                let ui = ui(n, settings: true)
                ui.settingsModel = SettingsModel.demo(route: route ?? .root)
                let body = Metrics.bodySize(.expanded, ui, [], [])
                #expect(body == CGSize(width: Metrics.expandedWidth, height: n.height + height), "\(String(describing: route))")
            }
        }
    }

    @Test func settingsBodyPlusShadowFitsThePanel() {
        for n in notches {
            let ui = ui(n, settings: true)
            let frame = Metrics.frameSize(.expanded, ui, [], [])
            let window = Metrics.windowSize(for: frame, .expanded)
            let panel = Metrics.panelSize(notch: n)
            #expect(window.width <= panel.width)
            #expect(window.height <= panel.height)
            #expect(frame.width + 2 * Metrics.shadowRadius <= panel.width)
            #expect(frame.height + Metrics.shadowRadius + Metrics.shadowY <= panel.height)
        }
    }

    @Test func settingsBodyDoesNotDependOnSessionsOrHistory() {
        for n in notches {
            let empty = Metrics.bodySize(.expanded, ui(n, settings: true), [], [])
            #expect(empty.height == n.height + SettingsLayout.root, "no model: the root's height")
            for count in [0, 1, 12] {
                let ss = sessions(count).ordered
                let hist = Metrics.historyShown(
                    HistoryStore(preview: (0..<12).map {
                        HistoryEntry(id: "h\($0)", cwd: "/tmp/p\($0)", title: "S\($0)", lastActive: at(Double($0)))
                    }), ss)
                let full = ui(n, settings: true)
                full.historyExpanded = true
                #expect(Metrics.bodySize(.expanded, full, ss, hist) == empty)
            }
        }
    }

    @Test func settingsClosedKeepsTheListSize() {
        let n = notches[0]
        let ss = sessions(3).ordered
        let closed = Metrics.bodySize(.expanded, ui(n, settings: false), ss, [])
        #expect(closed.height == n.height + Metrics.listHeight(ss, []) + Metrics.footer)
        #expect(closed != Metrics.bodySize(.expanded, ui(n, settings: true), ss, []))
    }

    @Test func settingsOnlyChangesTheExpandedMode() {
        let n = notches[0]
        let ss = sessions(2).ordered
        for mode in [IslandMode.collapsed, .peek] {
            let on = ui(n, settings: true)
            let off = ui(n, settings: false)
            on.peekID = ss.first?.id
            off.peekID = ss.first?.id
            #expect(Metrics.bodySize(mode, on, ss, []) == Metrics.bodySize(mode, off, ss, []))
        }
    }

    @Test func thePanelIsStillTheTallestListBodyAndFitsTheSettingsBody() {
        let n = notches[0]
        let panel = Metrics.panelSize(notch: n)
        let listBody = Metrics.maxList + UsageStrip.height + Metrics.footer
        #expect(panel.height == n.height + listBody + Metrics.shadowBelow)
        #expect(SettingsLayout.height <= listBody)
    }
}

// MARK: - Controller seams

@MainActor
@Suite struct SettingsControllerSeamTests {
    private final class Box<T> { var value: T; init(_ v: T) { value = v } }

    private struct Rig {
        let controller: IslandController
        let output = RecordingOutput()
        let clock = Clock()
        let menus = Box<[NSMenu]>([])
        let received = Box<[SettingsAction]>([])
        let store: SoundSettingsStore

        init(enabled: Bool = true) {
            _ = TestEnv.support
            let controller = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                              history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                              taskUsage: tempTaskUsage())
            controller.runHooks = { _, _ in }
            controller.approvalHooks = fakeApprovalHooks()
            controller.localApproval = fakeLocalApproval()
            controller.general = fakeGeneralControls()
            self.controller = controller
            // No wall-clock timer closes the island here (a peek fuse is 3-6 s): a slow machine would fire it mid-test.
            controller.scheduleClose = { _, _ in }
            let dir = soundToneRoot(["Glass.aiff", "Tink.aiff", "Basso.aiff", "Ping.aiff", "Pop.aiff",
                                     "Sosumi.aiff", "Submarine.aiff", "Bottle.aiff", "Funk.aiff"])
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: dir)])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { enabled })
            self.store = store
            controller.soundStore = store
            controller.soundLibrary = library
            let (output, clock) = (output, clock)
            controller.sounds = SoundPlayer(store: store, library: library, output: output, now: { clock.t })
            let menus = menus
            controller.presentSettingsMenu = { menus.value.append($0) }
            controller.set(.expanded, opener: .click)
        }

        func transition(agent: String = "claude", to phase: Phase, from old: Phase) {
            var s = AgentSession(id: "s", at: t0)
            s.agent = agent
            s.phase = phase
            controller.transition(s, from: old)
        }

        var played: [String] { output.plays.map { $0.url.lastPathComponent } }
    }

    // MARK: perform

    @Test func settingsTargetsForwardToTheClosure() {
        let rig = Rig()
        let received = rig.received
        rig.controller.settingsAction = { received.value.append($0) }
        for a in sampleActions { rig.controller.perform(.settings(a)) }
        #expect(rig.received.value == sampleActions)
        #expect(rig.menus.value.isEmpty, "with the model wired the gear no longer pops the menu")
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func withoutTheClosureTheGearDoesNotPopTheMenu() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(rig.menus.value.isEmpty)
        #expect(!rig.controller.ui.settingsOpen)
        #expect(rig.controller.ui.mode == .expanded)
    }

    @Test func withoutTheClosureOtherSettingsActionsDoNothing() {
        let rig = Rig()
        for a in sampleActions where a != .open { rig.controller.perform(.settings(a)) }
        #expect(rig.menus.value.isEmpty)
        #expect(rig.controller.ui.mode == .expanded)
    }

    // MARK: hit

    private func layout(_ rig: Rig) {
        let ui = rig.controller.ui
        ui.listRegion = CGRect(x: 0, y: 100, width: 400, height: 200)
        ui.targets = [
            TargetFrame(target: .settings(.open), rect: CGRect(x: 360, y: 4, width: 28, height: 28)),
            TargetFrame(target: .settings(.back), rect: CGRect(x: 10, y: 4, width: 80, height: 28)),
            TargetFrame(target: .settings(.choose(.none)), rect: CGRect(x: 10, y: 40, width: 380, height: 30)),
            TargetFrame(target: .settings(.tab(.builtin)), rect: CGRect(x: 10, y: 60, width: 80, height: 30)),
            TargetFrame(target: .jump("a"), rect: CGRect(x: 10, y: 310, width: 380, height: 56)),
            TargetFrame(target: .settings(.choose(.builtin("x"))), rect: CGRect(x: 10, y: 150, width: 380, height: 30)),
        ]
    }

    @Test func hitClipsOnlyListRowsToTheListRegion() {
        let rig = Rig()
        layout(rig)
        #expect(rig.controller.hit(CGPoint(x: 370, y: 10)) == .settings(.open), "the gear is above the list")
        #expect(rig.controller.hit(CGPoint(x: 20, y: 10)) == .settings(.back))
        #expect(rig.controller.hit(CGPoint(x: 20, y: 75)) == .settings(.tab(.builtin)), "tabs above the list stay hittable")
        #expect(rig.controller.hit(CGPoint(x: 20, y: 45)) == nil, "a scrolled-out settings row is not hittable")
        #expect(rig.controller.hit(CGPoint(x: 20, y: 330)) == nil, "a scrolled-out session row is not hittable")
        #expect(rig.controller.hit(CGPoint(x: 20, y: 160)) == .settings(.choose(.builtin("x"))))
    }

    @Test func hitPicksTheSmallestTarget() {
        let rig = Rig()
        layout(rig)
        // The tab row overlaps the scrolled-out row's rect; the tab is smaller and not clipped.
        #expect(rig.controller.hit(CGPoint(x: 20, y: 65)) == .settings(.tab(.builtin)))
    }

    // MARK: close state

    @Test func collapsingClearsTheSettingsFlagAndRegions() {
        let rig = Rig()
        rig.controller.ui.settingsOpen = true
        rig.controller.ui.nativeRegions = [NativeRegion(kind: .text, rect: CGRect(x: 0, y: 0, width: 10, height: 10))]
        rig.controller.set(.collapsed)
        #expect(!rig.controller.ui.settingsOpen)
        #expect(rig.controller.ui.nativeRegions.isEmpty)
    }

    @Test func staysOpenAcrossAnExpandedReopen() {
        let rig = Rig()
        rig.controller.ui.settingsOpen = true
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.controller.ui.settingsOpen)
    }

    // MARK: sound cutover

    @Test(arguments: [("claude", "Glass.aiff"), ("codex", "Ping.aiff"), ("gemini", "Submarine.aiff")])
    func needsYouPlaysTheAgentsSound(agent: String, file: String) {
        let rig = Rig()
        rig.transition(agent: agent, to: .attention, from: .working)
        #expect(rig.played == [file])
    }

    @Test func finishedPlaysQuieterThanNeedsYou() {
        let rig = Rig()
        rig.transition(to: .yourTurn, from: .working)
        rig.clock.t += 20
        rig.transition(to: .attention, from: .working)
        #expect(rig.played == ["Tink.aiff", "Glass.aiff"])
        let volumes = rig.output.plays.map(\.volume)
        #expect(volumes[0] < volumes[1])
    }

    @Test func anErrorPlaysItsOwnSound() {
        let rig = Rig()
        rig.transition(agent: "codex", to: .error, from: .working)
        #expect(rig.played == ["Sosumi.aiff"])
    }

    @Test(arguments: [(Phase.working, Phase.idle), (.yourTurn, .attention), (.idle, .yourTurn), (.working, .working)])
    func transitionsThatAreNotMomentsAreSilent(new: Phase, old: Phase) {
        let rig = Rig()
        rig.transition(to: new, from: old)
        #expect(rig.output.events.isEmpty)
    }

    @Test func offIsSilent() {
        let rig = Rig(enabled: false)
        rig.transition(to: .attention, from: .working)
        #expect(rig.output.events.isEmpty)
    }

    @Test func theCooldownDropsARepeatFromTheSameAgent() {
        let rig = Rig()
        rig.transition(to: .yourTurn, from: .working)
        rig.clock.t += 2
        rig.transition(to: .yourTurn, from: .working)
        #expect(rig.played == ["Tink.aiff"])
    }

    // MARK: menu

    @Test func playSoundsIsBoundToTheSettingsAndTogglesIt() throws {
        let rig = Rig()
        let menu = rig.controller.makeMenu()
        let item = try #require(menu.item(withTitle: "Play Sounds"))
        #expect(item.state == .on)
        #expect(menu.item(withTitle: "Chime When Agents Need You") == nil)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(!rig.store.settings.enabled)
        #expect(try #require(rig.controller.makeMenu().item(withTitle: "Play Sounds")).state == .off)
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.store.settings.enabled)
    }

    @Test func theMenuReflectsAnOffStore() throws {
        let rig = Rig(enabled: false)
        #expect(try #require(rig.controller.makeMenu().item(withTitle: "Play Sounds")).state == .off)
    }
}
