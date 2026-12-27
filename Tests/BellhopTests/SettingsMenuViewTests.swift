import AppKit
import BellhopSupport
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

// The settings menu: its model (pages, Hooks, General, About, the keyboard), the controller that
// runs what it asks for, and the pages as drawn. Everything is faked: no hook binary runs, no login
// item or preference is touched, no panel is ordered on screen, and nothing reads ~/.claude or ~/.codex.

/// A Codex checker that reads no real file and runs no real command, for rigs that open settings.
func fakeCodexHooks() -> CodexHooks {
    CodexHooks(binary: "/x/bellhop-hook",
               hooksURL: { TestEnv.temporaryDirectory.appendingPathComponent("bellhop-none-\(UUID().uuidString).json") },
               runner: { _, _, completion in completion(1, "") })
}

/// The General page's controls on fakes: nothing reads or writes the login item or the preferences.
func fakeGeneralControls() -> GeneralControls {
    GeneralControls(loginEnabled: { false }, setLogin: { _ in }, hoverOpen: { true }, setHoverOpen: { _ in },
                    keepHistoryOpen: { false }, setKeepHistoryOpen: { _ in },
                    showPullRequests: { true }, setShowPullRequests: { _ in }, githubCLIFound: { true })
}

private let slot = SoundSlot(bucket: "codex", moment: .finished)
private let notch = CGSize(width: 200, height: 37)

private final class EffectLog {
    var list: [SettingsEffect] = []
    var hookRuns: [SettingsEffect] { list.filter { if case .runHook = $0 { true } else { false } } }
    var approvalChanges: [SettingsEffect] { list.filter { if case .setLocalApproval = $0 { true } else { false } } }
}

private final class SilentPlayer: SoundPreviewing {
    func preview(_ c: SoundChoice, as moment: SoundMoment) {}
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
    func stopPreview() {}
}

private final class FakeLibrary: SongLibrary {
    let id = "fake"
    let title = "Fake"
    var lists: [LibraryPlaylist]
    init(playlists: Int) {
        lists = (0..<playlists).map { LibraryPlaylist(id: "p\($0)", name: "List \($0)", count: $0 + 1) }
    }
    func access() async -> LibraryAccess { .ready(nil) }
    func perform(_ action: LibraryAction, text: String?) async {}
    func playlists() async throws -> [LibraryPlaylist] { lists }
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage {
        LibraryPage(songs: (0..<3).map {
            LibrarySong(id: "s\($0)", title: "Song \($0)", artist: "Artist", album: nil, durationMs: 1000, isrc: nil)
        }, next: nil)
    }
}

/// A model on fakes, with the effects it asks for recorded.
private func menuModel(_ log: EffectLog, tones: Int = 3, playlists: Int = 2,
                       agents: AgentsSettingsModel = AgentsSettingsModel(),
                       roster: [AgentDescriptor] = AgentDescriptor.all) -> SettingsModel {
    let dir = soundTempDir("settings-menu")
    let names = (0..<tones).map { String(format: "Tone%02d.aiff", $0) }
    let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(names))])
    let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
    return SettingsModel(
        store: store, tones: library, player: SilentPlayer(),
        search: MusicPreviewSearch(fetch: { _ in throw PreviewError.offline }),
        libraries: [FakeLibrary(playlists: playlists)], previewsDir: dir.appendingPathComponent("previews"),
        agents: agents, roster: roster, effect: { log.list.append($0) })
}

/// The model with settings open and the controller's reads answered.
private func opened(_ log: EffectLog, _ state: SystemSettingsState = .healthy, tones: Int = 3,
                    playlists: Int = 2, agents: AgentsSettingsModel = AgentsSettingsModel(),
                    roster: [AgentDescriptor] = AgentDescriptor.all) -> SettingsModel {
    let model = menuModel(log, tones: tones, playlists: playlists, agents: agents, roster: roster)
    model.perform(.open)
    model.updateSystem { var next = state; next.roster = $0.roster; $0 = next }
    return model
}

// MARK: - Pages and Back

@Suite struct SettingsMenuNavigationTests {
    @Test func openShowsTheRootAndAsksForBothStatuses() {
        let log = EffectLog()
        let model = menuModel(log)
        model.perform(.open)
        #expect(model.route == .root)
        #expect(log.list == [.setOpen(true), .refreshHookStatus])
    }

    @Test(arguments: RootRowKind.allCases)
    func theGearReopensAtTheRootAndRefreshesOnce(from page: RootRowKind) {
        let log = EffectLog()
        let model = opened(log)
        let row = SettingsAction.openPage(page)
        model.perform(row)
        model.perform(.open)
        #expect(model.route == page.route)
        #expect(log.list == [.setOpen(true), .refreshHookStatus])
        model.islandClosed()
        #expect(!model.isShown)
        model.perform(.open)
        #expect(model.route == .root && model.keyFocus == nil)
        #expect(log.list == [.setOpen(true), .refreshHookStatus, .setOpen(true), .refreshHookStatus])
    }

    @Test(arguments: RootRowKind.allCases)
    func eachRootRowOpensItsPageAndBackIsTheRoot(kind: RootRowKind) {
        let model = opened(EffectLog())
        model.perform(.openPage(kind))
        #expect(model.route == kind.route)
        model.perform(.back)
        #expect(model.route == .root)
    }

    @Test func openingUsageFromTheRootReturnsToTheSameDisclosure() {
        let log = EffectLog()
        let model = opened(log)
        let row = SettingsAction.openPage(.usageAndCosts)
        let opening = log.list
        model.highlight(row)
        model.perform(model.activation(of: row))
        #expect(model.route == .usageAndCosts)
        model.perform(.back)
        #expect(model.route == .root && model.keyFocus == row && model.reveal == row)
        #expect(model.returnedRootRow == .usageAndCosts && !model.restoresUsageDisclosure)
        #expect(log.list == opening)

        model.perform(.openPage(.general))
        #expect(model.returnedRootRow == nil)
        model.perform(.openUsageAndCosts)
        model.perform(.back)
        #expect(model.route == .general && model.restoresUsageDisclosure)
    }

    @Test func backFromTheRootClosesSettings() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.back)
        #expect(model.route == nil && !model.isShown)
        #expect(log.list.last == .setOpen(false))
    }

    @Test func aPageOpensOnlyFromTheRoot() {
        let model = opened(EffectLog())
        model.perform(.openPage(.hooks))
        model.perform(.openPage(.about))
        #expect(model.route == .hooks, "a stray openPage from another page does nothing")
    }

    @Test func theExplicitConnectionsRouteWorksWhileSettingsIsOpen() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.openPage(.about))
        model.highlight(.openRepository)
        model.perform(.openHooks)
        #expect(model.route == .hooks && model.pageTitle == "Connections")
        #expect(model.keyFocus == nil && model.confirmingHookOff == nil)
        #expect(log.list == [.setOpen(true), .refreshHookStatus])
        model.perform(.back)
        #expect(model.route == .root)
    }

    @Test func theExplicitConnectionsRouteOpensFromClosedSettings() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.openPage(.about))
        model.islandClosed()
        model.perform(.openHooks)
        #expect(model.route == .hooks && model.isShown)
        #expect(log.list == [.setOpen(true), .refreshHookStatus, .setOpen(true), .refreshHookStatus])
        model.perform(.back)
        #expect(model.route == .root)
    }

    @Test func backFromTheSoundsPagesWalksUpOneLevelAtATime() async {
        let model = opened(EffectLog())
        model.perform(.openPage(.sounds))
        model.perform(.editSlot(slot))
        model.perform(.tab(.library("fake")))
        await model.settled()
        model.perform(.libraryPlaylist("p0"))
        await model.settled()
        #expect(model.backAction == .libraryPlaylists)
        model.perform(model.backAction)
        #expect(model.backAction == .librarySongs, "Playlists, then the songs")
        model.perform(model.backAction)
        #expect(model.backAction == .back)
        model.perform(.back)
        #expect(model.route == .main)
        model.perform(.back)
        #expect(model.route == .root)
    }

    @Test func theRootFitsNineRowsAndShortMenuPagesStayCompact() {
        #expect(RootRowKind.groups.map(\.count) == [3, 3, 3])
        #expect(SettingsLayout.height(for: .root) == 416, "8 + 120 + 16 + 120 + 16 + 120 + 16")
        for route in [SettingsRoute.main, .picker(slot), .clip(slot)] {
            let height = route == .clip(slot) ? SettingsMetrics.clipHeight(showsOverview: true) : 488
            #expect(SettingsLayout.height(for: route) == height)
        }
        for route in [SettingsRoute.phone, .waitingShortcut] {
            #expect(SettingsLayout.height(for: route) == 216)
        }
        #expect(SettingsLayout.height(for: .about) == 248, "About has room for the feedback row")
        #expect(SettingsLayout.height(for: .hooks) == SettingsLayout.hooks(question: 0, footerLines: [2], hookRows: 3, approvalRows: 3),
                "Hooks holds the Allow and Deny group under its rows")
        #expect(SettingsLayout.height(for: .hooks) == 380, "8 + 3 x 48 + (8 + 24 + 3 x 48) + 36 + 16")
        #expect(SettingsLayout.height(for: .general) == SettingsLayout.general, "General uses its compact height")
    }

    @Test func soundsNavigationReportsHeightChangesAndPageDirection() {
        let model = opened(EffectLog())
        model.perform(.openPage(.sounds))
        #expect(!model.shrinking && model.direction.forward, "root to Sounds grows")
        model.perform(.editSlot(slot))
        #expect(!model.shrinking, "a page as tall keeps the height")
        model.perform(.back)
        #expect(!model.shrinking && !model.direction.forward, "Back is the other way")
        model.perform(.back)
        #expect(model.shrinking, "Sounds to the root shrinks")
    }

    @Test func thePageTransitionShiftsTwelvePointsTheRightWayAndNotAtAllUnderReduceMotion() {
        #expect(PageShift.offset(forward: true, leaving: true) == -Motion.pageShift)
        #expect(PageShift.offset(forward: true, leaving: false) == Motion.pageShift)
        #expect(PageShift.offset(forward: false, leaving: true) == Motion.pageShift)
        #expect(PageShift.offset(forward: false, leaving: false) == -Motion.pageShift)
        let direction = PageDirection()
        let still = PageShift(direction: direction, leaving: true, reduceMotion: true, away: true)
        #expect(still.offset == 0, "Reduce Motion crossfades with no offset")
        #expect(PageShift(direction: direction, leaving: true, reduceMotion: false, away: false).offset == 0)
    }
}

// MARK: - Hooks

@Suite struct SettingsHooksTests {
    private func hooksPage(_ state: SystemSettingsState = .healthy) -> (SettingsModel, EffectLog) {
        let log = EffectLog()
        let model = opened(log, state)
        model.perform(.openPage(.hooks))
        return (model, log)
    }

    @Test func aModelGivenTheRegistryRosterDrawsWhatTheDefaultModelDraws() {
        let states: [SystemSettingsState] = [.healthy, .allInstalled, .codexUntrusted, .nothingInstalled, .checking,
                                             .approval(on: [.claude, .codex])]
        for state in states {
            let given = opened(EffectLog(), state, roster: AgentDescriptor.all)
            let standard = opened(EffectLog(), state)
            for model in [given, standard] { model.perform(.openPage(.hooks)) }
            let (a, b) = (given.systemState, standard.systemState)
            #expect(a.roster == AgentDescriptor.all && b.roster == AgentDescriptor.all)
            #expect(SystemRows.hooksSummary(a) == SystemRows.hooksSummary(b))
            #expect(SystemRows.rootRows(a) == SystemRows.rootRows(b))
            #expect(SystemRows.approvalFooters(a) == SystemRows.approvalFooters(b))
            #expect(SystemRows.hookListings(a).map(\.id) == [.claude, .codex, .agy])
            #expect(SystemRows.hookListings(a).allSatisfy { $0.isAvailable })
            #expect(SystemRows.approvalListings(a).map(\.id) == [.claude, .codex, .agy])
            #expect(SystemRows.approvalListings(a).filter(\.isAvailable).map(\.id) == [.claude, .codex])
            for agent in SystemRows.hookListings(a).map(\.id) {
                #expect(SystemRows.hookRow(agent: agent, a) == SystemRows.hookRow(agent: agent, b))
                #expect(SystemRows.connectionRow(agent: agent, a, received: true) == SystemRows.connectionRow(agent: agent, b, received: true))
                #expect(SystemRows.approvalRow(agent: agent, a) == SystemRows.approvalRow(agent: agent, b))
                #expect(SystemRows.turnOffPrompt(agent: agent, in: a.roster) == SystemRows.turnOffPrompt(agent: agent))
            }
            #expect(given.keyRows == standard.keyRows)
            #expect(given.pageHeight == standard.pageHeight)
        }
    }

    @Test func aSwitchThatIsOffRunsTheInstallAndReadsInstallingUntilItReturns() {
        let (model, log) = hooksPage(.nothingInstalled)
        model.perform(.toggleHook(.claude))
        #expect(log.hookRuns == [.runHook(.claude, .installing)])
        #expect(SystemRows.hookRow(agent: .claude, model.systemState).status == "Installing…")
        #expect(model.confirmingHookOff == nil, "switching on never asks")
        model.perform(.toggleHook(.claude))
        #expect(log.hookRuns.count == 1, "a dimmed switch is not a target")
        model.updateSystem { $0.running[.claude] = nil; $0.hooks[.claude] = .counted(13, of: 13) }
        #expect(SystemRows.hookRow(agent: .claude, model.systemState).status == "13 of 13 events")
    }

    @Test func aSwitchThatIsOnRunsNothingAndOpensTheQuestionWithItsWords() {
        let (model, log) = hooksPage()
        model.perform(.toggleHook(.claude))
        #expect(log.hookRuns.isEmpty)
        #expect(model.confirmingHookOff == .claude)
        let prompt = SystemRows.turnOffPrompt(agent: .claude)
        #expect(prompt.question == "Turn off Claude Code hooks?")
        #expect(prompt.consequence == "Bellhop will stop seeing Claude sessions.")
        #expect(SystemRows.hookRow(agent: .claude, model.systemState).switchOn, "the hooks are still installed")
    }

    @Test func turnOffRunsTheUninstallAndTheRowReadsRemoving() {
        let (model, log) = hooksPage()
        model.perform(.toggleHook(.codex))
        model.perform(.confirmHookOff(.codex))
        #expect(log.hookRuns == [.runHook(.codex, .removing)])
        #expect(model.confirmingHookOff == nil)
        #expect(SystemRows.hookRow(agent: .codex, model.systemState).status == "Removing…")
    }

    @Test func turnOffNeedsTheQuestionToBeOpenForThatAgent() {
        let (model, log) = hooksPage()
        model.perform(.confirmHookOff(.claude))
        model.perform(.toggleHook(.codex))
        model.perform(.confirmHookOff(.claude))
        #expect(log.hookRuns.isEmpty, "a Turn Off with no question for its agent runs nothing")
    }

    @Test func turnOffIgnoresAQuestionForAHookThatIsAlreadyOff() {
        let (model, log) = hooksPage()
        model.perform(.toggleHook(.codex))
        model.updateSystem { $0.hooks[.codex] = .notInstalled }
        model.perform(.confirmHookOff(.codex))
        #expect(model.confirmingHookOff == nil && log.hookRuns.isEmpty)
    }

    @Test func cancelASecondClickMovingTheHighlightAndBackEachCloseItWithNoCommand() {
        let (model, log) = hooksPage()
        let closers: [(String, () -> Void)] = [
            ("Cancel", { model.perform(.cancelHookOff) }),
            ("a second click", { model.perform(.toggleHook(.claude)) }),
            ("the highlight moving", { model.highlight(.toggleHook(.codex)) }),
            ("Left or Esc", { _ = model.keyBack() }),
            ("Back", { model.perform(.back) }),
        ]
        for (name, close) in closers {
            if model.route != .hooks { model.perform(.openPage(.hooks)) }
            model.perform(model.confirmingHookOff == nil ? .toggleHook(.claude) : .cancelHookOff)
            if model.confirmingHookOff == nil { model.perform(.toggleHook(.claude)) }
            #expect(model.confirmingHookOff == .claude, Comment(rawValue: name))
            close()
            #expect(model.confirmingHookOff == nil, Comment(rawValue: name))
        }
        #expect(log.hookRuns.isEmpty)
    }

    @Test func leftWithTheQuestionOpenOnlyClosesItAndTheNextLeftGoesBack() {
        let (model, _) = hooksPage()
        model.perform(.toggleHook(.claude))
        #expect(model.keyBack() == nil)
        #expect(model.route == .hooks)
        #expect(model.keyBack() == .back)
    }

    @Test func oneQuestionIsOpenAtATime() {
        let (model, _) = hooksPage()
        model.perform(.toggleHook(.claude))
        model.perform(.toggleHook(.codex))
        #expect(model.confirmingHookOff == .codex)
    }

    @Test func returnWithTheQuestionOpenIsTurnOffAndSpaceIsReturnOnAnyRowButASlot() {
        let (model, _) = hooksPage()
        #expect(model.activation(of: .toggleHook(.claude)) == .toggleHook(.claude), "no question: a click on the switch")
        model.perform(.toggleHook(.claude))
        #expect(model.activation(of: .toggleHook(.claude)) == .confirmHookOff(.claude))
        #expect(model.spaceAction(of: .toggleHook(.claude)) == .confirmHookOff(.claude))
        #expect(model.spaceAction(of: .editSlot(slot)) == .playSlot(slot))
        #expect(model.activation(of: .editSlot(slot)) == .editSlot(slot))
    }

    @Test func repairRunsTheInstallAgainAndOnlyWhereItIsOffered() {
        let (model, log) = hooksPage(.codexUntrusted)
        model.perform(.repairHook(.claude))
        #expect(log.hookRuns.isEmpty, "Claude is whole: nothing to repair")
        model.perform(.repairHook(.codex))
        #expect(log.hookRuns == [.runHook(.codex, .installing)])
        model.perform(.repairHook(.codex))
        #expect(log.hookRuns.count == 1, "not while it runs")
    }

    @Test func aCheckingSwitchIsDimmedAndDoesNothing() {
        let (model, log) = hooksPage(.checking)
        model.perform(.toggleHook(.claude))
        #expect(log.hookRuns.isEmpty && model.confirmingHookOff == nil)
    }

    @Test func aFailedClaudeUpdateShowsTheFailedRowUntilTheNextStatus() {
        let (model, _) = hooksPage()
        model.updateSystem { $0.hooks[.claude] = $0.hook(.claude).afterUpdateFailure(output: "") }
        let row = SystemRows.hookRow(agent: .claude, model.systemState)
        #expect(row.status == "Couldn’t update settings.json" && row.offersRepair && row.switchOn)
        #expect(SystemRows.rootRows(model.systemState).first { $0.kind == .hooks }?.value == "Claude Code failed")
    }

    @Test func theConnectionLeadsWithTheNextStepAndKeepsSetupDetails() {
        let waiting = SystemRows.connectionRow(agent: .claude, .healthy, received: false)
        let receiving = SystemRows.connectionRow(agent: .claude, .healthy, received: true)
        #expect(waiting.status == "Start or restart Claude Code to send the first event.")
        #expect(receiving.status == "Receiving events")
        #expect(waiting.detail == "13 of 13 events" && receiving.detail == waiting.detail)
        let partial = SystemRows.connectionRow(agent: .claude, .claudePartial, received: true)
        #expect(partial.status == "Some hooks are missing" && partial.detail == "9 of 13 events" && partial.offersRepair)
        let untrusted = SystemRows.connectionRow(agent: .codex, .codexUntrusted, received: true)
        #expect(untrusted.status == "Not trusted" && untrusted.detail == nil && untrusted.offersRepair)
        var reloading = SystemSettingsState.healthy
        reloading.hooks[.codex] = .needsReload
        let restart = SystemRows.connectionRow(agent: .codex, reloading, received: true)
        #expect(restart.status == "Restart Codex to load hooks" && !restart.offersRepair)
    }

    @Test func theHooksActionsDoNothingOffThePage() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.toggleHook(.claude))
        model.perform(.repairHook(.codex))
        model.perform(.confirmHookOff(.claude))
        #expect(log.hookRuns.isEmpty && model.confirmingHookOff == nil)
    }

    @Test func phoneApprovalsAreNotOnThePage() {
        // The relay's approve-install and approve-uninstall come later, as their own page.
        let names = [HookCommand.installing, .removing].map(\.statusText) + SystemRows.rootRows(.healthy).map(\.title)
        #expect(!names.contains { $0.localizedCaseInsensitiveContains("approv") })
    }
}

// MARK: - Allow and Deny in Bellhop

@Suite struct LocalApprovalSettingsSwitchTests {
    private func hooksPage(_ state: SystemSettingsState = .healthy) -> (SettingsModel, EffectLog) {
        let log = EffectLog()
        let model = opened(log, state)
        model.perform(.openPage(.hooks))
        return (model, log)
    }

    @MainActor @Test func theRowFollowsTheSocketWithoutChangingTheSwitchOrPageHeight() throws {
        let rig = try ApprovalRig(config: RelayConfig(secret: RelayVectors.secret), start: false, localOn: ["claude"])
        let (model, _) = hooksPage(.approval(on: [.claude]))
        #expect(model.approvalSocket === ApprovalSocketStatus.app, "a page reads what the app's wiring writes")
        model.approvalSocket = rig.coordinator.socketStatus
        let listening = model.pageHeight
        func presentation() -> (HookRowModel, ApprovalAnswer?) {
            let state = model.systemState
            let row = SystemRows.approvalRow(agent: .claude, state)
            return (row, SystemRows.approvalAnswer(agent: .claude, state, row: row))
        }
        let (switchBefore, answerBefore) = presentation()
        #expect(answerBefore?.destination == "Set to answer in Bellhop for new sessions")
        rig.log.listenFails = true
        rig.coordinator.start()
        let (switchDuring, answerDuring) = presentation()
        #expect(switchDuring == switchBefore)
        #expect(answerDuring?.destination == "Answer in Terminal")
        #expect(answerDuring?.reason == SystemRows.approvalUnreachableReason)
        #expect(answerDuring?.level == .secondary)
        #expect(SystemRows.approvalFooters(model.systemState).first?.text == SystemRows.approvalFooter)
        #expect(model.pageHeight == listening)
        rig.log.listenFails = false
        rig.coordinator.localSettingChanged()
        #expect(presentation().1 == answerBefore)
        #expect(model.pageHeight == listening)
    }

    @MainActor @Test func aFailedStartForThePhoneAloneAddsNothingToThePage() throws {
        let rig = try ApprovalRig(start: false)
        let (model, _) = hooksPage()
        model.approvalSocket = rig.coordinator.socketStatus
        let before = model.pageHeight
        rig.log.listenFails = true
        rig.coordinator.start()
        #expect(rig.coordinator.socketStatus.failed)
        #expect(SystemRows.approvalFooters(model.systemState).map(\.text) == [SystemRows.approvalFooter])
        #expect(model.pageHeight == before)
    }

    @Test func theGroupStartsOffForBothAgentsAndSavesNothing() {
        let (model, log) = hooksPage()
        for agent in LocalApprovalSetting.agents {
            let row = SystemRows.approvalRow(agent: agent, model.systemState)
            #expect(row.status == "Off" && !row.switchOn, "\(agent)")
        }
        #expect(log.approvalChanges.isEmpty)
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func aSwitchThatIsOffAsksFirstAndSavesNothingUntilTurnOn(agent: AgentID) {
        let (model, log) = hooksPage()
        model.perform(.toggleApproval(agent))
        #expect(model.confirmingApprovalOn == agent)
        #expect(log.approvalChanges.isEmpty, "asking changes nothing")
        #expect(!model.systemState.localApproval.on.contains(agent))
        model.perform(.confirmApprovalOn(agent))
        #expect(log.approvalChanges == [.setLocalApproval(agent, true)])
        #expect(model.confirmingApprovalOn == nil)
        let row = SystemRows.approvalRow(agent: agent, model.systemState)
        #expect(row.status == "Turning on…" && row.switchOn && row.switchEnabled, "it can be called off")
    }

    @Test func turnOnNeedsTheQuestionToBeOpenForThatAgent() {
        let (model, log) = hooksPage()
        model.perform(.confirmApprovalOn(.claude))
        model.perform(.toggleApproval(.codex))
        model.perform(.confirmApprovalOn(.claude))
        #expect(log.approvalChanges.isEmpty, "a Turn On with no question for its agent saves nothing")
    }

    @Test func cancelASecondClickMovingTheHighlightLeftAndBackEachCloseItWithNothingSaved() {
        let (model, log) = hooksPage()
        let closers: [(String, () -> Void)] = [
            ("Cancel", { model.perform(.cancelApprovalOn) }),
            ("a second click", { model.perform(.toggleApproval(.claude)) }),
            ("the highlight moving", { model.highlight(.toggleApproval(.codex)) }),
            ("Left or Esc", { _ = model.keyBack() }),
            ("Back", { model.perform(.back) }),
        ]
        for (name, close) in closers {
            if model.route != .hooks { model.perform(.openPage(.hooks)) }
            if model.confirmingApprovalOn == nil { model.perform(.toggleApproval(.claude)) }
            #expect(model.confirmingApprovalOn == .claude, Comment(rawValue: name))
            close()
            #expect(model.confirmingApprovalOn == nil, Comment(rawValue: name))
        }
        #expect(log.approvalChanges.isEmpty)
        #expect(model.systemState.localApproval.on.isEmpty)
    }

    @Test func aSwitchThatIsOnTurnsOffAtOnceWithoutAQuestion() {
        let (model, log) = hooksPage(.approval(on: [.claude, .codex]))
        model.perform(.toggleApproval(.claude))
        #expect(model.confirmingApprovalOn == nil)
        #expect(log.approvalChanges == [.setLocalApproval(.claude, false)])
        #expect(!model.systemState.localApproval.on.contains(.claude), "the island stops offering with the click")
        #expect(model.systemState.localApproval.on.contains(.codex))
    }

    @Test func offWhileAHooksCommandRunsIsSavedAtOnceAndTheRowShowsNoChangeOfItsOwn() {
        var state = SystemSettingsState.approval(on: [.claude, .codex])
        state.running[.claude] = .removing
        let (model, log) = hooksPage(state)
        #expect(model.keyRows.contains(.toggleApproval(.claude)), "an on switch is still a key row")
        model.perform(.toggleApproval(.claude))
        #expect(log.approvalChanges == [.setLocalApproval(.claude, false)])
        #expect(!model.systemState.localApproval.on.contains(.claude), "the island stops offering with the click")
        #expect(model.systemState.localApproval.running.isEmpty, "no change of the entry is running")
        let row = SystemRows.approvalRow(agent: .claude, model.systemState)
        #expect(row.status == "Waiting for Claude Code hooks…" && !row.switchOn && !row.switchEnabled)
    }

    @Test func onWhileAHooksCommandRunsStillSavesNothing() {
        var state = SystemSettingsState.approval()
        state.running[.claude] = .removing
        let (model, log) = hooksPage(state)
        model.perform(.toggleApproval(.claude))
        model.perform(.confirmApprovalOn(.claude))
        model.perform(.repairApproval(.claude))
        #expect(model.confirmingApprovalOn == nil && log.approvalChanges.isEmpty)
        #expect(!model.keyRows.contains(.toggleApproval(.claude)))
    }

    @Test func oneQuestionIsOpenAtATimeAcrossBothGroups() {
        let (model, _) = hooksPage()
        model.perform(.toggleHook(.claude))
        #expect(model.confirmingHookOff == .claude)
        model.perform(.toggleApproval(.codex))
        #expect(model.confirmingHookOff == nil && model.confirmingApprovalOn == .codex)
        model.perform(.toggleHook(.codex))
        #expect(model.confirmingApprovalOn == nil && model.confirmingHookOff == .codex)
    }

    @Test func aKeyWithTheQuestionOpenNeverConfirmsTurnOn() {
        let (model, log) = hooksPage()
        #expect(model.activation(of: .toggleApproval(.claude)) == .toggleApproval(.claude))
        model.perform(.toggleApproval(.claude))
        for action in [model.activation(of: .toggleApproval(.claude)), model.spaceAction(of: .toggleApproval(.claude))] {
            #expect(action == .toggleApproval(.claude), "a key is the row's own action, which closes the question")
            #expect(action != .confirmApprovalOn(.claude))
        }
        model.perform(.confirmApprovalOn(.claude))
        #expect(log.approvalChanges == [.setLocalApproval(.claude, true)], "a click or an accessibility press still confirms")
    }

    @Test func withTheAgentsHooksOffTheSwitchIsNotATargetAndNotAKeyRow() {
        let (model, log) = hooksPage(.nothingInstalled)
        model.perform(.toggleApproval(.claude))
        model.perform(.toggleApproval(.codex))
        #expect(model.confirmingApprovalOn == nil && log.approvalChanges.isEmpty)
        #expect(!model.keyRows.contains(.toggleApproval(.claude)) && !model.keyRows.contains(.toggleApproval(.codex)))
        model.updateSystem { $0.hooks[.claude] = .counted(13, of: 13) }
        #expect(model.keyRows.contains(.toggleApproval(.claude)) && !model.keyRows.contains(.toggleApproval(.codex)),
                "only the agent whose hooks are on")
    }

    @Test(arguments: LocalApprovalSetting.agents, [SystemSettingsState.nothingInstalled, .checking])
    func aSwitchSavedOnWithoutTheHooksIsAKeyRowThatTurnsOffAndNeverBackOn(agent: AgentID, base: SystemSettingsState) {
        let (model, log) = hooksPage(.approval(base: base, on: [agent]))
        #expect(model.keyRows.contains(.toggleApproval(agent)))
        model.perform(.repairApproval(agent))
        model.perform(.confirmApprovalOn(agent))
        #expect(log.approvalChanges.isEmpty, "nothing asked and nothing to repair")
        model.perform(.toggleApproval(agent))
        #expect(model.confirmingApprovalOn == nil && !model.systemState.localApproval.on.contains(agent))
        #expect(log.approvalChanges == [.setLocalApproval(agent, false)])
        #expect(model.systemState.localApproval.running.contains(agent) == (base == .nothingInstalled),
                "before the status arrives no change of the entry is shown, so the row cannot get stuck")
        #expect(!model.keyRows.contains(.toggleApproval(agent)))
        model.perform(.toggleApproval(agent))
        model.perform(.confirmApprovalOn(agent))
        model.perform(.repairApproval(agent))
        #expect(log.approvalChanges.count == 1 && model.confirmingApprovalOn == nil)
    }

    @Test(arguments: LocalApprovalSetting.agents, [HookState.Condition.notInstalled, .unknown])
    func aQuestionLeftOpenOnASwitchThatBecameOnNeverTurnsOnWithoutTheHooks(agent: AgentID, condition: HookState.Condition) {
        let (model, log) = hooksPage()
        model.perform(.toggleApproval(agent))
        #expect(model.confirmingApprovalOn == agent)
        model.updateSystem {
            $0.hooks[agent] = HookState(condition: condition)
            $0.localApproval.on.insert(agent)
        }
        #expect(SystemRows.approvalRow(agent: agent, model.systemState).switchEnabled, "enabled, for turning off")
        model.perform(.confirmApprovalOn(agent))
        #expect(log.approvalChanges.isEmpty && model.systemState.localApproval.running.isEmpty)
    }

    @Test func aTurnOffInFlightIsNotATargetAndAChangeCannotStartTwice() {
        let (model, log) = hooksPage(.approval(running: [.claude]))
        model.perform(.toggleApproval(.claude))
        model.perform(.confirmApprovalOn(.claude))
        model.perform(.repairApproval(.claude))
        #expect(log.approvalChanges.isEmpty && model.confirmingApprovalOn == nil)
        #expect(!model.keyRows.contains(.toggleApproval(.claude)))
    }

    @Test(arguments: LocalApprovalSetting.agents)
    func aTurnOnInFlightTakesOneOffAndNothingElse(agent: AgentID) {
        let (model, log) = hooksPage(.approval(on: [agent], running: [agent]))
        model.perform(.repairApproval(agent))
        #expect(log.approvalChanges.isEmpty)
        #expect(model.keyRows.contains(.toggleApproval(agent)))
        model.perform(.toggleApproval(agent))
        model.perform(.toggleApproval(agent))
        model.perform(.confirmApprovalOn(agent))
        #expect(log.approvalChanges == [.setLocalApproval(agent, false)])
    }

    @Test func repairIsOfferedOnlyForCodexThatHasNotTrustedTheHookAndRunsTheChangeAgain() {
        let (model, log) = hooksPage(.approval(base: .codexUntrusted, on: [.codex], untrusted: [.codex]))
        model.perform(.repairApproval(.claude))
        #expect(log.approvalChanges.isEmpty, "Claude has nothing to repair")
        model.perform(.repairApproval(.codex))
        #expect(log.approvalChanges == [.setLocalApproval(.codex, true)], "the entry is installed again, still on")
        let row = SystemRows.approvalRow(agent: .codex, model.systemState)
        #expect(row.status == "Turning on…" && !row.offersRepair, "the old answer is cleared while it runs")
        model.perform(.repairApproval(.codex))
        #expect(log.approvalChanges.count == 1, "not while it runs")
    }

    // MARK: Hooks and approval changes never run on one agent's file together

    @Test(arguments: [true, false])
    func whileAnApprovalChangeRunsTheHookRowIsNotATargetNorAKeyRowAndNothingStarts(running: Bool) {
        let state = SystemSettingsState.approval(running: running ? [.claude] : [], syncing: running ? [] : [.claude])
        let (model, log) = hooksPage(state)
        model.perform(.toggleHook(.claude))
        model.perform(.repairHook(.claude))
        #expect(log.hookRuns.isEmpty && model.confirmingHookOff == nil, "a click on the dimmed row does nothing")
        #expect(!model.keyRows.contains(.toggleHook(.claude)) && model.keyRows.contains(.toggleHook(.codex)))
        model.perform(.toggleHook(.codex))
        #expect(model.confirmingHookOff == .codex, "the other agent is not held")
    }

    @Test func aHooksQuestionOpenBeforeAnApprovalChangeStartedCannotStartTheRemoval() {
        let (model, log) = hooksPage()
        model.perform(.toggleHook(.claude))
        #expect(model.confirmingHookOff == .claude)
        model.updateSystem { $0.localApproval.syncing = [.claude] }
        model.perform(.confirmHookOff(.claude))
        #expect(log.hookRuns.isEmpty, "Turn Off is refused while the approval change rewrites the file")
        #expect(model.systemState.running[.claude] == nil)
    }

    @Test(arguments: [HookCommand.installing, .removing])
    func whileAHooksCommandRunsAnOffApprovalSwitchIsNotATargetNorAKeyRowAndNothingStarts(command: HookCommand) {
        var state = SystemSettingsState.approval()
        state.running[.claude] = command
        let (model, log) = hooksPage(state)
        model.perform(.toggleApproval(.claude))
        model.perform(.repairApproval(.claude))
        #expect(log.approvalChanges.isEmpty && model.confirmingApprovalOn == nil)
        #expect(model.systemState.localApproval.on.isEmpty, "the saved switch did not move")
        #expect(!model.keyRows.contains(.toggleApproval(.claude)) && model.keyRows.contains(.toggleApproval(.codex)))
    }

    @Test func anApprovalQuestionOpenBeforeAHooksCommandStartedCannotTurnOn() {
        let (model, log) = hooksPage()
        model.perform(.toggleApproval(.claude))
        #expect(model.confirmingApprovalOn == .claude)
        model.updateSystem { $0.running[.claude] = .removing }
        model.perform(.confirmApprovalOn(.claude))
        #expect(log.approvalChanges.isEmpty, "Turn On is refused while the hooks command rewrites the file")
        #expect(!model.systemState.localApproval.on.contains(.claude))
    }

    @Test func theActionsDoNothingOffThePage() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.toggleApproval(.claude))
        model.perform(.confirmApprovalOn(.claude))
        model.perform(.repairApproval(.codex))
        #expect(log.approvalChanges.isEmpty && model.confirmingApprovalOn == nil)
    }

    @Test func antigravityHasNoSwitch() {
        let (model, log) = hooksPage(.allInstalled)
        model.perform(.toggleApproval(.agy))
        #expect(model.confirmingApprovalOn == nil && log.approvalChanges.isEmpty)
    }

    @Test func thePageGrowsWithTheQuestionAndTheFootersAndShrinksBack() {
        let (model, _) = hooksPage()
        let off = model.pageHeight
        model.perform(.toggleApproval(.claude))
        #expect(model.pageHeight == off + SettingsLayout.approvalQuestion && !model.shrinking)
        model.perform(.cancelApprovalOn)
        #expect(model.pageHeight == off && model.shrinking, "closing the question shrinks the island")
        model.perform(.toggleHook(.claude))
        #expect(model.pageHeight == off + SettingsLayout.hookQuestion)
        model.perform(.cancelHookOff)
        model.updateSystem { $0.localApproval.on = [.claude, .codex] }
        #expect(model.pageHeight == SettingsLayout.hooks(question: 0, footerLines: [2, 1, 2], hookRows: 3, approvalRows: 3))
        #expect(model.pageHeight > off && model.pageHeight <= SettingsLayout.full)
    }

    @Test func everyApprovalActionIsAListedClickTargetAndOnlyTheSwitchIsAKeyRow() {
        for action in [SettingsAction.toggleApproval(.claude), .confirmApprovalOn(.claude), .cancelApprovalOn,
                       .repairApproval(.codex)] {
            #expect(action.inList, "scrolled out of view it cannot be clicked: \(action)")
        }
        #expect(SettingsAction.toggleApproval(.claude).isRow)
        for action in [SettingsAction.confirmApprovalOn(.claude), .cancelApprovalOn, .repairApproval(.codex)] {
            #expect(!action.isRow, "\(action)")
        }
    }
}

// MARK: - The Hooks list: every agent, scrolling, and what a dimmed row refuses

@Suite struct SettingsHooksListTests {
    private static let future = AgentID(rawValue: "future")

    /// A later agent that declares hooks and Allow and Deny, with no hook driver in this build.
    private static var futureDescriptor: AgentDescriptor {
        AgentDescriptor(id: future, name: "Future Agent", shortName: "Future", processModel: .ownProcess,
                        approvalTiming: nil, support: AgentDescriptor.claude.support)
    }

    private func hooksPage(_ state: SystemSettingsState = .healthy,
                           roster: [AgentDescriptor] = AgentDescriptor.all) -> (SettingsModel, EffectLog) {
        let log = EffectLog()
        let model = opened(log, state, roster: roster)
        model.perform(.openPage(.hooks))
        return (model, log)
    }

    @Test func theKeyRowsAreTheLiveSwitchesAndLeaveOutTheDimmedOne() {
        let (model, _) = hooksPage()
        #expect(model.keyRows == [.toggleHook(.claude), .toggleHook(.codex), .toggleHook(.agy),
                                  .toggleApproval(.claude), .toggleApproval(.codex)])
        #expect(!model.keyRows.contains(.toggleApproval(.agy)))
    }

    @Test(arguments: [SettingsAction.toggleApproval(.agy), .confirmApprovalOn(.agy), .repairApproval(.agy)])
    func aDimmedApprovalRowDoesNothingEvenWithItsHooksInstalled(action: SettingsAction) {
        var state = SystemSettingsState.allInstalled
        state.localApproval.on = [.agy]
        state.localApproval.untrusted = [.agy]
        let (model, log) = hooksPage(state)
        let before = log.list
        model.perform(action)
        #expect(log.list == before, "no effect: \(log.list)")
        #expect(model.confirmingApprovalOn == nil && model.confirmingHookOff == nil, "no question")
        #expect(model.systemState.localApproval.on == [.agy], "nothing saved or cleared")
        #expect(model.systemState.localApproval.running.isEmpty)
    }

    @Test func anAgentWithNoHookDriverIsNeitherAKeyRowNorSwitchable() {
        let roster = AgentDescriptor.all + [Self.futureDescriptor]
        var state = SystemSettingsState.healthy
        state.hooks[Self.future] = .installed
        let (model, log) = hooksPage(state, roster: roster)
        let before = log.list
        for action in [SettingsAction.toggleHook(Self.future), .confirmHookOff(Self.future), .repairHook(Self.future),
                       .toggleApproval(Self.future), .confirmApprovalOn(Self.future), .repairApproval(Self.future)] {
            model.perform(action)
        }
        #expect(log.list == before)
        #expect(model.confirmingHookOff == nil && model.confirmingApprovalOn == nil)
        #expect(!model.keyRows.contains(.toggleHook(Self.future)))
        #expect(SystemRows.hookRow(agent: Self.future, model.systemState).status == AgentMenu.notBuilt)
        #expect(model.keyRows.contains(.toggleApproval(Self.future)) == false, "its hooks are not on in a way that matters")
    }

    @Test func theTopRowsKeepTheirHeightsWhateverFollowsThem() {
        #expect(SettingsLayout.hookRowHeight == 48)
        let (model, _) = hooksPage()
        #expect(model.pageHeight == 380, "8 + 3 x 48 + (8 + 24 + 3 x 48) + 36 + 16")
        #expect(SettingsLayout.height(for: .hooks) == 380)
    }

    @Test func aFourthAgentGrowsTheContentByTwoRowsAndAFifthOutgrowsThePanel() {
        let roster = AgentDescriptor.all + [Self.futureDescriptor]
        let (model, _) = hooksPage(.healthy, roster: roster)
        #expect(model.pageHeight == 380 + 2 * SettingsLayout.hookRowHeight, "a row in each group")
        #expect(SettingsLayout.hooks(question: 0, footerLines: [2], hookRows: 4, approvalRows: 4) == 476)
        #expect(SettingsLayout.height(for: .hooks, roster: roster) == 476)
        let five = roster + [Self.futureDescriptor]
        #expect(SettingsLayout.height(for: .hooks, roster: five) == SettingsLayout.full, "the page never outgrows the panel")
    }

    @Test func theTwoOverflowStatesAreClampedToThePanel() {
        func content(question: CGFloat) -> CGFloat {
            SettingsLayout.hooks(question: question, footerLines: [2, 1, 2], hookRows: 3, approvalRows: 3)
        }
        #expect(content(question: SettingsLayout.approvalQuestion) == 505)
        #expect(content(question: SettingsLayout.hookQuestion) == 493)

        let (codexOn, _) = hooksPage()
        codexOn.updateSystem { $0.localApproval.on = [.codex] }
        codexOn.perform(.toggleApproval(.claude))
        #expect(codexOn.confirmingApprovalOn == .claude)
        #expect(codexOn.pageHeight == SettingsLayout.full, "505 of content, 488 of page")

        let (bothOn, _) = hooksPage()
        bothOn.updateSystem { $0.localApproval.on = [.claude, .codex] }
        bothOn.perform(.toggleHook(.claude))
        #expect(bothOn.confirmingHookOff == .claude)
        #expect(bothOn.pageHeight == SettingsLayout.full, "493 of content, 488 of page")
    }

    @Test func aQuestionThatOpensIsTheListsRevealAndAKeysRowIsOtherwise() {
        let (model, _) = hooksPage()
        #expect(model.hooksReveal == nil)
        model.highlight(.toggleApproval(.codex))
        #expect(model.hooksReveal == .toggleApproval(.codex), "the row a key moved to")
        model.perform(.toggleApproval(.claude))
        #expect(model.hooksReveal == .confirmApprovalOn(.claude), "the open question's confirm button")
        model.perform(.cancelApprovalOn)
        #expect(model.hooksReveal == .toggleApproval(.codex))
        model.perform(.toggleHook(.claude))
        #expect(model.hooksReveal == .confirmHookOff(.claude))
    }

    @Test(arguments: [SettingsAction.toggleHook(.claude), .repairHook(.codex), .confirmHookOff(.claude), .cancelHookOff,
                      .toggleApproval(.claude), .confirmApprovalOn(.claude), .cancelApprovalOn, .repairApproval(.codex)])
    func everyHooksControlIsAListRowSoOneScrolledOutOfViewCannotBeClicked(action: SettingsAction) {
        #expect(action.inList)
        #expect(IslandTarget.settings(action).inList)
    }

    @Test func menuNavigationControlsAreOutsideTheList() {
        for action in [SettingsAction.open, .back] {
            #expect(!action.inList, "\(action)")
        }
    }

    @Test func aSnapshotCannotScrollSoOnlyTheDemoDrawsTheEnd() {
        #expect(!SettingsModel.demo(route: .hooks).listAtEnd)
        #expect(SettingsModel.demo(route: .hooks, listAtEnd: true).listAtEnd)
        #expect(!hooksPage().0.listAtEnd)
    }
}

// MARK: - General, About, the root

@Suite struct SettingsGeneralAboutTests {
    @Test func theFourSwitchesFlipTheirStateAndAskForTheNewValue() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.openPage(.general))
        let before = model.systemState
        model.perform(.toggleLogin)
        model.perform(.toggleHoverOpen)
        model.perform(.toggleKeepHistory)
        model.perform(.togglePullRequests)
        #expect(model.systemState.openAtLogin == !before.openAtLogin)
        #expect(model.systemState.openOnHover == !before.openOnHover)
        #expect(model.systemState.keepHistoryOpen == !before.keepHistoryOpen)
        #expect(model.systemState.showPullRequests == !before.showPullRequests)
        #expect(log.list.suffix(4) == [.setLogin(!before.openAtLogin), .setHoverOpen(!before.openOnHover),
                                       .setKeepHistory(!before.keepHistoryOpen),
                                       .setShowPullRequests(!before.showPullRequests)])
        model.perform(.togglePullRequests)
        #expect(log.list.last == .setShowPullRequests(before.showPullRequests), "on again")
    }

    @Test func withoutGitHubCLITheRowIsOffAndItsSwitchDoesNothing() {
        let log = EffectLog()
        var state = SystemSettingsState.healthy
        state.githubCLIFound = false
        let model = opened(log, state)
        model.perform(.openPage(.general))
        let before = log.list
        model.perform(.togglePullRequests)
        #expect(log.list == before, "no effect is asked for")
        #expect(model.systemState.showPullRequests, "the stored preference is left alone")
        #expect(model.keyRows == [.toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .toggleExternalSignals,
                                  .openUsageAndCosts, .openWaitingShortcut])
    }

    @Test func theSwitchDoesNothingOffTheGeneralPage() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.togglePullRequests)
        for kind in [RootRowKind.hooks, .about] {
            model.perform(.openPage(kind))
            model.perform(.togglePullRequests)
            model.perform(.back)
        }
        #expect(model.systemState.showPullRequests)
        #expect(!log.list.contains(.setShowPullRequests(false)))
    }

    @Test func externalSignalsStartOffAndCanBeToggledWithoutGitHubCLI() {
        let log = EffectLog()
        let model = opened(log, SystemSettingsState())
        #expect(!model.systemState.githubCLIFound)
        #expect(!model.systemState.showExternalSignals)
        model.perform(.toggleExternalSignals)
        #expect(!model.systemState.showExternalSignals)
        #expect(!log.list.contains(.setShowExternalSignals(true)))

        model.perform(.openPage(.general))
        #expect(model.keyRows.contains(.toggleExternalSignals))
        let before = log.list.count
        for enabled in [true, false, true] {
            model.perform(.toggleExternalSignals)
            #expect(model.systemState.showExternalSignals == enabled)
        }
        #expect(Array(log.list.dropFirst(before)) == [
            .setShowExternalSignals(true), .setShowExternalSignals(false), .setShowExternalSignals(true)
        ])
    }

    @Test func theGeneralPageFitsItsGroups() {
        #expect(SettingsLayout.general < SettingsLayout.full)
        #expect(SettingsLayout.general == SettingsMetrics.pageInset + 8 * SettingsMetrics.rowHeight
                + 2 * SettingsLayout.generalGroupGap + SettingsMetrics.pageFoot)
    }

    @Test func aboutAsksToOpenTheRepositoryAndToQuitAndNothingElseDoes() {
        let log = EffectLog()
        let model = opened(log)
        for action in [SettingsAction.openRepository, .quit, .toggleLogin, .toggleHoverOpen, .toggleKeepHistory,
                       .togglePullRequests] {
            model.perform(action)
        }
        #expect(log.list == [.setOpen(true), .refreshHookStatus], "quitting is only reachable from About")
        model.perform(.openPage(.about))
        model.perform(.openRepository)
        model.perform(.quit)
        #expect(log.list.suffix(2) == [.openRepository, .quit])
    }

    // MARK: About's Updates group

    private func aboutWithUpdater(_ phase: UpdatePhase = .idle, checks: Bool = true) -> (SettingsModel, EffectLog) {
        let log = EffectLog()
        let model = opened(log, .release(phase, automaticChecks: checks))
        model.perform(.openPage(.about))
        return (model, log)
    }

    @Test func theUpdatesRowsJoinAboutOnlyWhenThereIsAnUpdater() {
        let (withUpdater, _) = aboutWithUpdater()
        #expect(withUpdater.keyRows == [.update(.check), .toggleUpdateChecks, .openReleases, .openRepository, .openFeedback, .quit])
        let source = opened(EffectLog())
        source.perform(.openPage(.about))
        #expect(source.keyRows == [.openRepository, .openFeedback, .quit], "both builds include feedback")
        #expect(source.pageHeight == SettingsLayout.aboutLinks, "and keeps the short page height")
        #expect(withUpdater.pageHeight == SettingsLayout.aboutLinks + SettingsLayout.aboutUpdates)
        #expect(SettingsLayout.aboutLinks + SettingsLayout.aboutUpdates <= SettingsLayout.full)
    }

    @Test func aDimmedFirstRowIsNotAKeyStopAndTheOtherTwoStillAre() {
        for phase in [UpdatePhase.checking, .downloading("0.3.1", fraction: 0.3), .downloading("0.3.1", fraction: nil),
                      .preparing("0.3.1"), .installing("0.3.1")] {
            let (model, _) = aboutWithUpdater(phase)
            #expect(model.keyRows == [.toggleUpdateChecks, .openReleases, .openRepository, .openFeedback, .quit], "\(phase)")
        }
        for phase in [UpdatePhase.idle, .upToDate, .available(UpdateOffer(version: "0.3.1")), .failed(.unreachable)] {
            let (model, _) = aboutWithUpdater(phase)
            #expect(model.keyRows.first == phase.intent.map(SettingsAction.update), "\(phase)")
        }
    }

    @Test func theFirstRowAsksTheUpdaterOnlyWhereThePhaseOffersAnAction() throws {
        for phase in [UpdatePhase.idle, .upToDate, .available(UpdateOffer(version: "0.3.1")), .failed(.unreachable)] {
            let (model, log) = aboutWithUpdater(phase)
            let intent = try #require(phase.intent)
            model.perform(.update(intent))
            #expect(log.list.last == .update(intent), "\(phase)")
        }
        for phase in [UpdatePhase.checking, .downloading("0.3.1", fraction: 0.3), .preparing("0.3.1"), .installing("0.3.1")] {
            let (model, log) = aboutWithUpdater(phase)
            let before = log.list
            model.perform(.update(.check))
            #expect(log.list == before, "\(phase): a dimmed row is not a target, and neither is its key")
        }
    }

    @Test func theSwitchFlipsAndAsksForTheNewValueEachTime() {
        let (model, log) = aboutWithUpdater(checks: true)
        model.perform(.toggleUpdateChecks)
        #expect(!model.systemState.updateChecksAutomatically)
        #expect(log.list.last == .setUpdateChecks(false))
        model.perform(.toggleUpdateChecks)
        #expect(model.systemState.updateChecksAutomatically)
        #expect(log.list.last == .setUpdateChecks(true))
    }

    @Test func theReleaseNotesRowAsksToOpenTheReleasesPage() {
        let (model, log) = aboutWithUpdater()
        model.perform(.openReleases)
        #expect(log.list.last == .openReleases)
    }

    @Test func withNoUpdaterTheFirstTwoDoNothing() {
        let log = EffectLog()
        let model = opened(log)
        model.perform(.openPage(.about))
        let before = log.list
        model.perform(.update(.check))
        model.perform(.toggleUpdateChecks)
        #expect(log.list == before)
        #expect(model.systemState.updateChecksAutomatically, "the switch did not move either")
    }

    @Test func noneOfTheThreeActsOffTheAboutPage() {
        let log = EffectLog()
        let offer = UpdateOffer(version: "0.3.1")
        let model = opened(log, .release(.available(offer)))
        let before = log.list
        let three: [SettingsAction] = [.update(.install(offer)), .toggleUpdateChecks, .openReleases]
        for action in three { model.perform(action) }  // the root
        for kind in [RootRowKind.hooks, .general, .sounds] {
            model.perform(.openPage(kind))
            for action in three { model.perform(action) }
            model.perform(.back)
        }
        #expect(log.list == before, "nothing was asked for: \(log.list)")
        #expect(model.systemState.updateChecksAutomatically)
    }

    @Test func theUpdatesRowsAreScrollingKeyRows() {
        for action in [SettingsAction.update(.check), .toggleUpdateChecks, .openReleases, .openFeedback, .quit] {
            #expect(action.isRow && action.inList && !action.hasChevron, "\(action)")
        }
    }

    @Test func theRepositoryIsHttpsOnGitHubAndTheAllowListStillRefusesIt() {
        let url = AboutInfo.repositoryURL
        #expect(url.scheme == "https" && url.host == "github.com")
        #expect(!SettingsServices.isAllowed(url))
        var opened = false
        #expect(!SettingsServices.open(url, using: { _ in opened = true }))
        #expect(!opened)
    }

    @Test func theRootGroupsAppearanceAndAlertsAndShowsTheConnectionStatus() {
        let state = SystemSettingsState(hooks: [.claude: .counted(9, of: 13), .codex: .installed, .agy: .notInstalled])
        let model = opened(EffectLog(), state)
        let rows = SystemRows.rootRows(model.systemState)
        #expect(rows.map(\.title) == ["Appearance", "Sounds", "Phone", "Agent connections", "Agent settings",
                                    "Smart Titles", "General", "Usage & Costs", "About"])
        #expect(rows[2].value == "Set up")
        #expect(rows[3].value == "Claude Code needs repair" && rows[3].dot == .amber, "before opening Connections")
        #expect(model.keyRows.count == 9)
    }
}

// MARK: - The keyboard's rows

@Suite struct SettingsKeyRowsTests {
    @Test func theRootAndTheMenuPagesListTheirRowsInOrder() {
        let model = opened(EffectLog())
        #expect(model.keyRows == [.openPage(.appearance), .openPage(.sounds), .openPage(.phone), .openPage(.hooks),
                                  .openPage(.agents), .openPage(.smart), .openPage(.general),
                                  .openPage(.usageAndCosts), .openPage(.about)])
        model.perform(.openPage(.hooks))
        #expect(model.keyRows == [.toggleHook(.claude), .toggleHook(.codex), .toggleHook(.agy),
                                  .toggleApproval(.claude), .toggleApproval(.codex)], "no Repair, no Back")
        model.perform(.back)
        model.perform(.openPage(.general))
        #expect(model.keyRows == [.toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .togglePullRequests,
                                  .toggleExternalSignals, .openUsageAndCosts, .openWaitingShortcut])
        model.perform(.openUsageAndCosts)
        #expect(model.keyRows == [.toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails])
        model.updateSystem { $0.claudeUsage = .absent }
        #expect(model.keyRows == [.toggleClaudeUsage, .toggleCodexUsage, .toggleRefreshUsageWhileIdle, .toggleProviderDetails])
        model.perform(.back)
        model.perform(.back)
        model.perform(.openPage(.about))
        #expect(model.keyRows == [.openRepository, .openFeedback, .quit])
    }

    @Test func soundsListsPlaySoundsThenEveryAgentsSlotsAndNoVolumeOrPlayTarget() {
        let model = opened(EffectLog())
        model.perform(.openPage(.sounds))
        #expect(model.keyRows.count == 1 + SoundAgent.buckets().count * SoundMoment.allCases.count)
        #expect(model.keyRows.first == .toggleEnabled)
        #expect(!model.keyRows.contains(.playSlot(slot)))
    }

    @Test func thePickerListsEveryRowWhetherOrNotItIsOnScreen() {
        let model = opened(EffectLog(), tones: 40)
        model.perform(.openPage(.sounds))
        model.perform(.editSlot(slot))
        #expect(model.keyRows.count == 2 + 40, "None, Default and all forty tones")
        #expect(!model.keyRows.contains { if case .tab = $0 { true } else { false } }, "segments are not rows")
        model.setQuery("Tone1")
        #expect(model.keyRows.count == 10, "a filter narrows the rows and hides the fixed two")
    }

    @Test func everyKeyRowIsARowAndNoControlIsAKeyRow() {
        let model = opened(EffectLog(), tones: 5)
        model.perform(.openPage(.sounds))
        model.perform(.editSlot(slot))
        for action in model.keyRows { #expect(action.isRow, "\(action)") }
        let notRows: [SettingsAction] = [.back, .open, .tab(.search), .repairHook(.codex), .cancelHookOff,
                                         .confirmHookOff(.claude), .repairApproval(.codex), .cancelApprovalOn,
                                         .confirmApprovalOn(.claude), .playDraft, .saveDraft, .openStore("x"),
                                         .deleteClip("c"), .clipTone("t"), .playSlot(slot), .libraryAction("a")]
        for action in notRows { #expect(!action.isRow, "\(action)") }
    }

    @Test func theLibraryHasAPlaylistsRowOnlyWhenItHasPlaylistsAndTheFieldIsEmpty() async {
        for (playlists, expected) in [(2, true), (0, false)] {
            let model = opened(EffectLog(), playlists: playlists)
            model.perform(.openPage(.sounds))
            model.perform(.editSlot(slot))
            model.perform(.tab(.library("fake")))
            await model.settled()
            #expect(model.keyRows.contains(.libraryPlaylists) == expected, "\(playlists) playlists")
            #expect(model.keyRows.contains(.librarySong("s0")))
            model.setQuery("Song")
            #expect(!model.keyRows.contains(.libraryPlaylists), "a filter hides the row")
        }
    }

    @Test func highlightingARowRevealsItAndChangingTheTabThePageOrTheFieldClearsIt() {
        let model = opened(EffectLog(), tones: 5)
        model.perform(.openPage(.sounds))
        model.perform(.editSlot(slot))
        let row = model.keyRows[3]
        model.highlight(row)
        #expect(model.reveal == row && model.keyFocus == row)
        model.setQuery("x")
        #expect(model.reveal == nil, "the field's text clears it")
        model.highlight(row)
        model.perform(.tab(.files))
        #expect(model.reveal == nil, "the tab clears it")
        model.highlight(model.keyRows[0])
        model.perform(.back)
        #expect(model.reveal == nil && model.keyFocus == nil, "the page clears it")
        model.highlight(.openPage(.hooks))
        model.clearKeyFocus()
        #expect(model.keyFocus == nil && model.reveal == .openPage(.hooks), "the pointer moving drops only the highlight")
    }
}

// MARK: - Agents

/// The Agents page in the settings model: its route, Back, lifecycle, key rows and click-target flags. The
/// store runs through a fake runner, so nothing starts a process and nothing reads ~/.claude or ~/.codex.
@Suite struct SettingsMenuAgentsTests {
    private let plugins = HarnessRowID("claude.plugins")

    private func fake(folders: [String] = []) -> (runner: FakeHarnessRunner, agents: AgentsSettingsModel) {
        let runner = FakeHarnessRunner()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner)
        return (runner, AgentsSettingsModel(store: store, folders: { folders }, home: "/Users/you"))
    }

    private func reads(_ runner: FakeHarnessRunner) -> [[String]] { runner.calls.map(\.args) }

    @Test func theRowOpensTheHomePageAndBackIsTheRoot() {
        let model = opened(EffectLog())
        model.perform(.openPage(.agents))
        #expect(model.route == .agents(.home))
        #expect(model.pageTitle == "Agent settings")
        model.perform(.back)
        #expect(model.route == .root)
        #expect(model.pageTitle == "Settings")
    }

    @Test func backWalksFromADetailAndFromFolderToHomeAndHomeToTheRoot() {
        let model = opened(EffectLog(), agents: .demo(.claude))
        model.perform(.openPage(.agents))
        model.perform(.agents(.openTopic(.tools)))
        #expect(model.route == .agents(.topic(.tools)) && model.pageTitle == "Tools & plugins")
        model.perform(.agents(.open(plugins)))
        #expect(model.route == .agents(.list(plugins)))
        #expect(model.pageTitle == "Plugins", "a list is titled with its row's label")
        #expect(model.direction.forward)
        model.perform(.back)
        #expect(model.route == .agents(.topic(.tools)) && !model.direction.forward)
        model.perform(.back)
        #expect(model.route == .agents(.home) && !model.direction.forward)
        model.perform(.agents(.openFolder))
        #expect(model.route == .agents(.folder) && model.pageTitle == "Folder")
        model.perform(.back)
        #expect(model.route == .agents(.home))
        model.perform(.back)
        #expect(model.route == .root)
    }

    @Test func pickingAFolderGoesBackToHomeAndAFolderNobodyListedStaysOnThePage() {
        let (_, agents) = fake(folders: ["/Users/you/work/site"])
        let model = opened(EffectLog(), agents: agents)
        model.perform(.openPage(.agents))
        model.perform(.agents(.openFolder))
        model.perform(.agents(.pickFolder("/not/a/live/session")))
        #expect(model.route == .agents(.folder) && agents.folder == nil, "only a listed folder can be chosen")
        model.perform(.agents(.pickFolder("/Users/you/work/site")))
        #expect(model.route == .agents(.home) && agents.folder == "/Users/you/work/site")
    }

    @Test func anAgentsActionActsOnlyOnThePageThatDrawsItAndOnlyWhileSettingsAreShown() {
        let (_, agents) = fake(folders: ["/a"])
        let model = opened(EffectLog(), agents: agents)
        model.perform(.agents(.openFolder))
        #expect(model.route == .root, "nothing opens from the root")
        model.perform(.openPage(.agents))
        model.perform(.agents(.pickFolder("/a")))
        #expect(agents.folder == nil && model.route == .agents(.home), "a folder is picked on the Folder page")
        model.perform(.agents(.openFolder))
        model.perform(.agents(.tab(.codex)))
        #expect(agents.tab == .claude, "the segments belong to home")
        model.perform(.back)
        model.islandClosed()
        model.perform(.agents(.tab(.codex)))
        #expect(agents.tab == .claude, "settings are not shown")
    }

    @Test func anAgentsRowOpensOnlyFromTheRoot() {
        let model = opened(EffectLog(), agents: .demo(.claude))
        model.perform(.openPage(.hooks))
        model.perform(.openPage(.agents))
        #expect(model.route == .hooks)
    }

    // MARK: Lifecycle

    @Test func theGearReadsBothQuietlyAndEnteringAgentsReadsTheShownOneForced() {
        let (runner, agents) = fake()
        let model = opened(EffectLog(), agents: agents)
        #expect(reads(runner) == [["harness-config", "read", "claude"], ["harness-config", "read", "codex"]],
                "settings became visible: both, unforced, no model list")
        model.perform(.openPage(.agents))
        #expect(reads(runner).count == 3, "forced: a read right after the others still runs")
        #expect(reads(runner).last == ["harness-config", "read", "claude"])
        model.perform(.agents(.tab(.codex)))
        #expect(reads(runner).last == ["harness-config", "read", "codex", "--models"], "the page asks for the model list")
        #expect(!reads(runner).prefix(2).contains { $0.contains("--models") }, "the root's read never does")
    }

    @Test func tryAgainReadsAgainAndReopeningShowsTheRootWithDefaultAgentScope() {
        let (runner, agents) = fake(folders: ["/Users/you/work/site"])
        let model = opened(EffectLog(), agents: agents)
        model.perform(.openPage(.agents))
        let entered = reads(runner).count
        model.perform(.agents(.retry))
        #expect(reads(runner).count == entered + 1, "Try Again is a forced read")
        model.perform(.agents(.openFolder))
        model.perform(.agents(.pickFolder("/Users/you/work/site")))
        #expect(reads(runner).last == ["harness-config", "read", "claude", "--cwd", "/Users/you/work/site"])
        model.islandClosed()
        let closed = reads(runner).count
        model.perform(.open)
        #expect(model.route == .root && agents.folder == nil)
        #expect(Array(reads(runner)[closed...]) == [["harness-config", "read", "claude"]],
                "only Claude needs a refresh after a project-scoped read")
        model.perform(.openPage(.agents))
        #expect(reads(runner).count == closed + 2)
        #expect(reads(runner).last == ["harness-config", "read", "claude"])
    }

    @Test func reopeningFromTheCodexAgentsPageDoesNotAskForModelsUntilReentering() {
        let (runner, agents) = fake()
        let model = opened(EffectLog(), agents: agents)
        model.perform(.openPage(.agents))
        model.perform(.agents(.tab(.codex)))
        model.islandClosed()
        let closed = reads(runner).count
        model.perform(.open)
        #expect(model.route == .root)
        #expect(reads(runner).count == closed)
        model.perform(.openPage(.agents))
        #expect(Array(reads(runner)[closed...]) == [["harness-config", "read", "codex", "--models"]])
    }

    @Test func reopeningFromAgentsReadsBothHarnessesQuietlyWhenStale() {
        let runner = FakeHarnessRunner(), clock = StoreClock()
        let store = HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: runner.runner, now: { clock.date })
        let model = opened(EffectLog(), agents: AgentsSettingsModel(store: store, home: "/Users/you"))
        model.perform(.openPage(.agents))
        model.islandClosed()
        clock.advance(HarnessSettingsStore.refreshInterval)
        let closed = reads(runner).count
        model.perform(.open)
        #expect(model.route == .root)
        #expect(Array(reads(runner)[closed...])
                == [["harness-config", "read", "claude"], ["harness-config", "read", "codex"]])
    }

    @Test func reopeningOntoTheRootOrAnotherPageDoesNotForceAnAgentsRead() {
        let (runner, agents) = fake()
        let model = opened(EffectLog(), agents: agents)
        let first = reads(runner).count
        model.islandClosed()
        model.perform(.open)
        #expect(reads(runner).count == first, "a result under five minutes old is reused")
        model.perform(.openPage(.hooks))
        model.islandClosed()
        model.perform(.open)
        #expect(reads(runner).count == first, "reopening from Hooks also reuses a recent result")
    }

    @Test func goingBackWithinAgentsIsNotEnteringThePage() {
        let (runner, agents) = fake()
        let model = opened(EffectLog(), agents: agents)
        model.perform(.openPage(.agents))
        model.perform(.agents(.openFolder))
        let before = reads(runner).count
        model.perform(.back)
        #expect(model.route == .agents(.home) && reads(runner).count == before)
    }

    @Test func settingsReadNothingWhenTheModelIsInert() {
        let model = opened(EffectLog())
        model.perform(.openPage(.agents))
        #expect(model.agents.pageState == .loading, "an inert store has nothing and starts nothing")
        model.perform(.agents(.retry))
        #expect(model.route == .agents(.home))
    }

    // MARK: Keys, flags and layout

    @Test func theKeyRowsAreTheSubModelsAndEveryOneIsARow() {
        let model = opened(EffectLog(), agents: .demo(.claude))
        model.perform(.openPage(.agents))
        let rows = model.keyRows
        #expect(rows == model.agents.keyRows(for: .home).map(SettingsAction.agents))
        #expect(rows == [.agents(.focusSearch), .agents(.configuredOnly), .agents(.openFolder)]
                + AgentsTopic.homeList.map { .agents(.openTopic($0)) })
        for row in rows { #expect(row.isRow, "\(row)") }
        #expect(!rows.contains(.agents(.tab(.codex))) && !rows.contains(.agents(.retry)), "pointer-only controls")
        model.perform(.agents(.openTopic(.tools)))
        #expect(model.keyRows == model.agents.keyRows(for: .topic(.tools)).map(SettingsAction.agents))
        #expect(model.keyRows.contains(.agents(.open(plugins))))
        for row in model.keyRows { #expect(row.isRow, "\(row)") }
        model.perform(.back)
        model.perform(.agents(.openFolder))
        #expect(model.keyRows == [SettingsAction.agents(.pickFolder(nil))] + model.agents.folderChoices.map { SettingsAction.agents(.pickFolder($0)) })
    }

    @Test func theAgentsFlagsFollowTheActionsOwnAndRetryIsInTheList() {
        let table: [(AgentsAction, inList: Bool, isRow: Bool, chevron: Bool)] = [
            (.tab(.claude), false, false, false), (.openFolder, true, true, true), (.pickFolder(nil), true, true, false),
            (.pickFolder("/a"), true, true, false), (.open(plugins), true, true, true),
            (.retry, true, false, false), (.reveal(.codex), true, true, false),
            (.openTopic(.model), true, true, true), (.fold(.model), true, true, false),
        ]
        for (action, inList, isRow, chevron) in table {
            let wrapped = SettingsAction.agents(action)
            #expect(wrapped.inList == inList, "inList \(action)")
            #expect(wrapped.isRow == isRow, "isRow \(action)")
            #expect(wrapped.hasChevron == chevron, "hasChevron \(action)")
            #expect(IslandTarget.settings(wrapped).inList == inList, "the click target agrees: \(action)")
        }
    }

    @Test func everyAgentsRouteIsTheFullHeightAndDeeperThanTheRoot() {
        for route in [AgentsRoute.home, .folder, .topic(.tools), .topic(.git), .list(plugins)] {
            #expect(SettingsLayout.height(for: .agents(route)) == SettingsLayout.full)
            #expect(AgentsSettingsView.height == SettingsLayout.full)
            #expect(SettingsRoute.agents(route).depth > SettingsRoute.root.depth)
        }
        #expect(SettingsRoute.agents(.home).depth == 2)
        #expect(SettingsRoute.agents(.folder).depth == 3 && SettingsRoute.agents(.topic(.more)).depth == 3)
        #expect(SettingsRoute.agents(.topic(.git)).depth == 4 && SettingsRoute.agents(.list(plugins)).depth == 5)
        let model = opened(EffectLog())
        model.perform(.openPage(.agents))
        #expect(model.pageHeight == 488 && !model.shrinking, "the root grows into Agents")
        model.perform(.back)
        #expect(model.pageHeight == SettingsLayout.root && model.shrinking)
    }

    @Test func aKeyRevealsTheAgentsRowAndOtherPagesRevealNothing() {
        let model = opened(EffectLog(), agents: .demo(.claude))
        #expect(model.agentsReveal == nil)
        model.highlight(.openPage(.agents))
        #expect(model.agentsReveal == nil, "a root row is not an Agents row")
        model.perform(.openPage(.agents))
        model.perform(.agents(.openTopic(.more)))
        model.highlight(.agents(.reveal(.claude)))
        #expect(model.agentsReveal == .reveal(.claude) && model.keyFocus == .agents(.reveal(.claude)))
        model.perform(.agents(.openTopic(.git)))
        #expect(model.agentsReveal == nil, "a page change clears it")
    }

    @Test func theRootSaysWhatNeedsAttentionWithAnAmberDot() throws {
        let model = opened(EffectLog(), agents: .demo(.rootWarning))
        let row = try #require(SystemRows.rootRows(model.systemState, agentsValue: model.agents.rootValue)
            .first { $0.kind == .agents })
        #expect(row.value == "Prompts off in Codex" && row.dot == .amber)
        let quiet = try #require(SystemRows.rootRows(opened(EffectLog()).systemState,
                                                      agentsValue: opened(EffectLog()).agents.rootValue)
            .first { $0.kind == .agents })
        #expect(quiet.value == "Models & permissions" && quiet.dot == nil)
    }

    @Test func everyAgentsTitleFitsTheHeaderBoxAndALongerLabelIsNotUsed() {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let labels = HarnessCatalog.all.map { AgentRows.clean($0.label) }
        let titles = ["Agent settings", "Folder"] + AgentsTopic.allCases.map(\.title)
            + labels.map(AgentTopics.headerTitle)
        for title in titles {
            #expect(width(title) <= SettingsHeader.titleWidth, "\(title) is \(width(title)) pt")
        }
        let long = labels.filter { $0.count > AgentTopics.headerLimit }
        #expect(long.contains { width($0) > SettingsHeader.titleWidth }, "some labels would be cut off")
        #expect(long.allSatisfy { AgentTopics.headerTitle($0) == "Setting" })
    }

    @Test func aSnapshotScrollIsSetOnlyByTheDemo() {
        #expect(SettingsModel.demo(route: .agents(.home)).agentsScroll == AgentsSnapshotScroll())
        let shot = SettingsModel.demo(route: .agents(.home), agentsScroll: AgentsSnapshotScroll(toEnd: true, offset: 250))
        #expect(shot.agentsScroll.toEnd && shot.agentsScroll.offset == 250)
    }
}

// MARK: - The controller

@MainActor
@Suite struct SettingsMenuControllerTests {
    private final class Box<T> { var value: T; init(_ v: T) { value = v } }

    /// What the General page's fakes hold.
    private final class Prefs_ {
        var login = false, hover = true, history = false, loginFails = false, pullRequests = true, gh = true
        var externalSignals = false
    }

    private struct Rig {
        let controller: IslandController
        let runs = Box<[String]>([])
        let completions = Box<[(Int32, String) -> Void]>([])
        let codexRuns = Box<[[String]]>([])
        /// Antigravity's commands, answered at once as "not installed" so Claude's own `runs` and
        /// `completions` stay in the order these tests were written against.
        let agyRuns = Box<[String]>([])
        let prefs = Prefs_()
        let opened = Box<[URL]>([])
        let quits = Box<Int>(0)

        var model: SettingsModel { controller.settingsModel! }
        var ui: IslandUI { controller.ui }

        init(codexMentionsHooks: Bool = false, codexExit: Int32 = 0, codexOutput: String = "") {
            _ = TestEnv.support
            let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-menu-\(UUID().uuidString).json")
            if codexMentionsHooks { try? "{\"hooks\":\"'/x/bellhop-hook' codex\"}".write(to: file, atomically: true, encoding: .utf8) }
            let codexRuns = codexRuns
            let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { file }, runner: { _, args, completion in
                codexRuns.value.append(args)
                completion(codexExit, codexOutput)
            })
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: codex, taskUsage: tempTaskUsage())
            controller = c
            let (runs, completions, prefs, opened, quits, agyRuns) = (runs, completions, prefs, opened, quits, agyRuns)
            c.runHooks = { command, completion in
                if command.hasPrefix("agy-") {
                    agyRuns.value.append(command)
                    completion(1, "")
                    return
                }
                runs.value.append(command)
                completions.value.append(completion)
            }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = GeneralControls(
                loginEnabled: { prefs.login }, setLogin: { on in
                    if prefs.loginFails { throw URLError(.cancelled) }
                    prefs.login = on
                },
                hoverOpen: { prefs.hover }, setHoverOpen: { prefs.hover = $0 },
                keepHistoryOpen: { prefs.history }, setKeepHistoryOpen: { prefs.history = $0 },
                showPullRequests: { prefs.pullRequests }, setShowPullRequests: { prefs.pullRequests = $0 },
                githubCLIFound: { prefs.gh },
                showExternalSignals: { prefs.externalSignals },
                setShowExternalSignals: { prefs.externalSignals = $0 })
            c.openExternal = { opened.value.append($0) }
            c.quitApp = { quits.value += 1 }
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic",
                                                        url: soundToneRoot((0..<40).map { String(format: "T%02d.aiff", $0) }))])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { true })
            c.soundStore = store
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: store, library: library, output: RecordingOutput())
            c.set(.expanded, opener: .click)
            c.wireSettings()
        }

        func gear() { controller.perform(.settings(.open)) }
        /// The keyboard's highlight on a row, as the arrows leave it.
        func light(_ action: SettingsAction) {
            ui.hovered = .settings(action)
            model.highlight(action)
        }
        func go(_ kind: RootRowKind) { controller.perform(.settings(.openPage(kind))) }
        func press(_ action: KeyAction, times: Int = 1) { for _ in 0..<times { controller.handle(action) } }
        /// Answers the oldest unanswered hook command.
        func answer(_ code: Int32, _ output: String = "") { completions.value.removeFirst()(code, output) }
    }

    // MARK: Reading the statuses

    @Test func theGearReadsBothStatusesEvenInsideTheCodexInterval() {
        let rig = Rig(codexMentionsHooks: true)
        rig.controller.codexHooks.refresh()
        #expect(rig.codexRuns.value.count == 1)
        rig.gear()
        #expect(rig.runs.value == ["status"])
        #expect(rig.codexRuns.value.count == 2, "forced past the five-minute throttle")
        rig.controller.perform(.settings(.back))
        rig.gear()
        #expect(rig.runs.value == ["status", "status"], "every time settings open")
        rig.go(.hooks)
        #expect(rig.runs.value.count == 2, "entering Hooks asks for nothing")
        #expect(rig.agyRuns.value == ["agy-status", "agy-status"], "Antigravity is read with Claude, each time")
    }

    @Test func aPartialStatusReachesTheRootWithoutTheHooksPageEverOpening() {
        let rig = Rig(codexMentionsHooks: true)
        rig.gear()
        #expect(SystemRows.rootRows(rig.model.systemState).first { $0.kind == .hooks }?.value == "Checking…",
                "until the first answers")
        rig.answer(1, "Bellhop hooks: 9/13 events installed")
        #expect(rig.model.system.hook(.claude) == .counted(9, of: 13))
        #expect(rig.model.system.hook(.codex) == .installed, "Codex's answer came through onChange")
        let hooks = SystemRows.rootRows(rig.model.systemState).first { $0.kind == .hooks }
        #expect(hooks?.value == "Claude Code needs repair" && hooks?.dot == .amber)
    }

    @Test func aLaterReadKeepsTheLastValueOnScreenUntilTheNewOneArrives() {
        let rig = Rig()
        rig.gear()
        rig.answer(0, "Bellhop hooks: 13/13 events installed")
        rig.controller.perform(.settings(.back))
        rig.gear()
        #expect(rig.model.system.hook(.claude) == .counted(13, of: 13))
        rig.answer(0, "garbled")
        let after = rig.model.system.hook(.claude)
        #expect(after.condition == .failed(.read) && after.lastCount == 13)
    }

    @Test func onlyTheLatestStatusAnswerCounts() {
        let rig = Rig()
        rig.gear()
        rig.controller.perform(.settings(.back))
        rig.gear()
        rig.answer(0, "Bellhop hooks: 13/13 events installed")  // the older request
        #expect(rig.model.system.hook(.claude) == .unknown)
        rig.answer(1, "Bellhop hooks: 2/13 events installed")
        #expect(rig.model.system.hook(.claude) == .counted(2, of: 13))
    }

    // MARK: Install, uninstall, repair

    @Test func aSwitchOnRunsInstallThenAFreshStatus() {
        let rig = Rig()
        rig.gear()
        rig.answer(0, "Bellhop hooks: 0/13 events installed")
        rig.go(.hooks)
        rig.controller.perform(.settings(.toggleHook(.claude)))
        #expect(rig.runs.value == ["status", "install"])
        #expect(SystemRows.hookRow(agent: .claude, rig.model.systemState).status == "Installing…")
        rig.answer(0)
        #expect(rig.runs.value.last == "status", "followed by a fresh status")
        #expect(rig.model.system.running[.claude] != nil, "the row keeps its word until the status is in")
        rig.answer(0, "Bellhop hooks: 13/13 events installed")
        #expect(rig.model.system.running[.claude] == nil)
        #expect(SystemRows.hookRow(agent: .claude, rig.model.systemState).status == "13 of 13 events")
    }

    @Test func aNonZeroInstallShowsTheFailedRowAndRunsNoStatus() {
        let rig = Rig()
        rig.gear()
        rig.answer(0, "Bellhop hooks: 0/13 events installed")
        rig.go(.hooks)
        rig.controller.perform(.settings(.toggleHook(.claude)))
        rig.answer(1, "boom")
        #expect(rig.runs.value == ["status", "install"])
        let row = SystemRows.hookRow(agent: .claude, rig.model.systemState)
        #expect(row.status == "Couldn’t update settings.json" && row.dot == .red && row.offersRepair)
    }

    @Test func turnOffByClickAndByReturnBothRunTheUninstall() {
        for byKey in [false, true] {
            let rig = Rig()
            rig.gear()
            rig.answer(0, "Bellhop hooks: 13/13 events installed")
            rig.go(.hooks)
            rig.controller.perform(.settings(.toggleHook(.claude)))
            #expect(rig.runs.value == ["status"], "asking runs nothing")
            if byKey {
                rig.light(.toggleHook(.claude))
                rig.press(.activate)
            } else {
                rig.controller.perform(.settings(.confirmHookOff(.claude)))
            }
            #expect(rig.runs.value == ["status", "uninstall"], byKey ? "Return" : "click")
        }
    }

    @Test func cancelLeavesTheConnectionOnAndFailedTurnOffShowsRepair() {
        let rig = Rig()
        rig.controller.perform(.settings(.openHooks))
        rig.answer(0, "Bellhop hooks: 13/13 events installed")
        rig.press(.move(1))
        #expect(rig.model.keyFocus == .toggleHook(.claude))
        rig.press(.activate)
        #expect(rig.model.confirmingHookOff == .claude && rig.runs.value == ["status"])
        rig.controller.perform(.settings(.cancelHookOff))
        #expect(rig.model.confirmingHookOff == nil && rig.runs.value == ["status"])
        rig.light(.toggleHook(.claude))
        rig.press(.activate)
        rig.press(.activate)
        #expect(rig.runs.value == ["status", "uninstall"])
        rig.answer(1)
        let row = SystemRows.connectionRow(agent: .claude, rig.model.systemState, received: true)
        #expect(row.status == "Couldn’t update settings.json" && row.switchOn && row.offersRepair)
        #expect(rig.model.route == .hooks && rig.model.confirmingHookOff == nil)
    }

    // MARK: Hooks in 0.1.0's form: connected, with a quiet Update

    private static let outdatedClaude = "Bellhop hooks: 13/13 events installed\nBellhop hooks: outdated (the entries still work; bellhop-hook install updates them)"
    private static let outdatedCodex = "Codex hooks: 10/10 events installed, trusted, outdated"

    @Test func outdatedHooksAreConnectedWithTheUpdateLineAndNoRepairOrAlarm() {
        let rig = Rig(codexMentionsHooks: true, codexOutput: Self.outdatedCodex)
        rig.gear()
        rig.answer(0, Self.outdatedClaude)
        #expect(rig.model.system.hook(.claude).condition == .installed)
        #expect(rig.model.system.hook(.claude).events == .init(count: 13, total: 13))
        #expect(rig.model.system.hook(.codex).condition == .installed)
        #expect(rig.model.system.hook(.claude).outdated && rig.model.system.hook(.codex).outdated)
        for agent in [AgentID.claude, .codex] {
            let row = SystemRows.hookRow(agent: agent, rig.model.systemState)
            #expect(row.status == "Update available: protects against a deleted Bellhop")
            #expect(row.level == .secondary && row.dot == nil, "quiet: no hue")
            #expect(row.switchOn && row.switchEnabled, "still connected")
            #expect(row.offersUpdate && !row.offersRepair, "an Update, never a Repair")
        }
        let root = SystemRows.rootRows(rig.model.systemState).first { $0.kind == .hooks }
        #expect(root?.value == "Claude Code, Codex" && root?.dot == nil, "the root says connected, with no alarm")
    }

    @Test func plainStatusesAreNotOutdated() {
        let rig = Rig(codexMentionsHooks: true, codexOutput: "Codex hooks: 10/10 events installed, trusted")
        rig.gear()
        rig.answer(0, "Bellhop hooks: 13/13 events installed")
        #expect(!rig.model.system.hook(.claude).outdated && !rig.model.system.hook(.codex).outdated)
        for agent in AgentID.shipped { #expect(!SystemRows.hookRow(agent: agent, rig.model.systemState).offersUpdate) }
    }

    @Test func updateRunsTheInstallPathAndTheNextStatusClearsTheLine() {
        let rig = Rig()
        rig.gear()
        rig.answer(0, Self.outdatedClaude)
        rig.go(.hooks)
        rig.controller.perform(.settings(.repairHook(.claude)))
        #expect(rig.runs.value == ["status", "install"], "the existing install, which migrates the entries")
        #expect(SystemRows.hookRow(agent: .claude, rig.model.systemState).status == "Installing…")
        rig.answer(0)
        rig.answer(0, "Bellhop hooks: 13/13 events installed")
        let row = SystemRows.hookRow(agent: .claude, rig.model.systemState)
        #expect(row.status == "13 of 13 events" && !row.offersUpdate && !rig.model.system.hook(.claude).outdated)
    }

    @Test func updateOnCodexRunsCodexInstall() {
        let rig = Rig(codexMentionsHooks: true, codexOutput: Self.outdatedCodex)
        rig.gear()
        #expect(rig.model.system.hook(.codex).outdated)
        rig.go(.hooks)
        rig.controller.codexHooks.refresh(force: true)
        rig.controller.perform(.settings(.repairHook(.codex)))
        #expect(rig.codexRuns.value.last == ["codex-install"])
    }

    @Test func updateIsOnlyWhereItIsOffered() {
        let log = EffectLog()
        let model = opened(log, .outdated)
        model.perform(.openPage(.hooks))
        model.perform(.repairHook(.claude))
        #expect(log.hookRuns == [.runHook(.claude, .installing)])
        let healthyLog = EffectLog()
        let healthy = opened(healthyLog, .healthy)
        healthy.perform(.openPage(.hooks))
        healthy.perform(.repairHook(.claude))
        #expect(healthyLog.hookRuns.isEmpty, "not outdated, not broken: nothing to do")
    }

    @Test func aPartialClaudeInstallIsStillARepairEvenIfTheFlagIsStale() {
        var state = SystemSettingsState.claudePartial
        state.hooks[.claude]?.outdated = true
        let row = SystemRows.hookRow(agent: .claude, state)
        #expect(row.offersRepair && !row.offersUpdate && row.dot == .amber)
    }

    @Test func repairRunsTheInstallAndCodexUsesItsOwnCommands() {
        let rig = Rig()
        rig.gear()
        rig.go(.hooks)
        rig.model.updateSystem { $0 = .codexUntrusted }
        rig.controller.perform(.settings(.repairHook(.codex)))
        #expect(rig.codexRuns.value.last == ["codex-install"], "through CodexHooks, like the right-click menu")
        #expect(rig.runs.value == ["status"], "not through the Claude runner")
        #expect(rig.model.system.hook(.codex) == .installed, "exit 0 is a trusted, active install")
        #expect(rig.model.system.running[.codex] == nil)
        rig.controller.perform(.settings(.toggleHook(.codex)))
        rig.controller.perform(.settings(.confirmHookOff(.codex)))
        #expect(rig.codexRuns.value.last == ["codex-uninstall"])
    }

    // MARK: General and About

    @Test func theGeneralSwitchesWritePreferencesThroughTheFakes() {
        let rig = Rig()
        rig.gear()
        rig.go(.general)
        rig.controller.perform(.settings(.toggleHoverOpen))
        rig.controller.perform(.settings(.toggleKeepHistory))
        rig.controller.perform(.settings(.toggleLogin))
        rig.controller.perform(.settings(.togglePullRequests))
        #expect(!rig.prefs.hover && rig.prefs.history && rig.prefs.login && !rig.prefs.pullRequests)
        #expect(rig.model.system.openAtLogin)
    }

    private func click(_ title: String, _ rig: Rig) throws {
        let item = try #require(rig.controller.makeMenu().item(withTitle: title))
        _ = (item.target as AnyObject).perform(item.action!, with: item)
    }

    @Test func theMenusOpenOnHoverMovesTheOpenGeneralPage() throws {
        let rig = Rig()
        rig.gear()
        rig.go(.general)
        #expect(rig.model.systemState.openOnHover)
        try click("Open on Hover", rig)
        #expect(!rig.prefs.hover)
        #expect(!rig.model.systemState.openOnHover)
        #expect(try #require(rig.controller.makeMenu().item(withTitle: "Open on Hover")).state == .off)
        try click("Open on Hover", rig)
        #expect(rig.prefs.hover && rig.model.systemState.openOnHover)
        #expect(try #require(rig.controller.makeMenu().item(withTitle: "Open on Hover")).state == .on)
    }

    @Test func aStaleMenuLeavesOpenOnHoverAlone() throws {
        let rig = Rig()
        rig.gear()
        rig.go(.general)
        let item = try #require(rig.controller.makeMenu().item(withTitle: "Open on Hover"))
        item.tag -= 1
        _ = (item.target as AnyObject).perform(item.action!, with: item)
        #expect(rig.prefs.hover && rig.model.systemState.openOnHover)
    }

    @Test func theMenusSoundSwitchReportsAFailedSaveOnTheOpenSoundsPage() throws {
        let rig = Rig()
        var full = false
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                       legacySound: { true }, writeSettings: { data, url in
            if full { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        rig.controller.soundStore = store
        rig.controller.wireSettings()
        rig.gear()
        rig.go(.sounds)
        try click("Play Sounds", rig)
        #expect(!store.settings.enabled && rig.model.status.text.isEmpty)
        full = true
        try click("Play Sounds", rig)
        #expect(store.settings.enabled)
        #expect(rig.model.status == SettingsStatus(text: SettingsRows.soundsNotSaved, isError: true))
    }

    @Test func theExternalSignalsSwitchAppliesTheStoredPreferenceToTheListener() {
        let rig = Rig()
        rig.prefs.externalSignals = true
        var applied: [Bool] = []
        let prefs = rig.prefs
        rig.controller.retryExternalSocket = { applied.append(prefs.externalSignals) }
        rig.gear()
        rig.go(.general)
        #expect(rig.model.systemState.showExternalSignals)
        #expect(applied.isEmpty)

        rig.controller.perform(.settings(.toggleExternalSignals))
        #expect(!rig.prefs.externalSignals)
        rig.controller.perform(.settings(.toggleExternalSignals))
        #expect(rig.prefs.externalSignals)
        #expect(applied == [false, true])
    }

    @Test func theSettingsReadWhetherGitHubCLIIsFoundAndTheStoredPreference() {
        let rig = Rig()
        rig.prefs.gh = false
        rig.prefs.pullRequests = false
        rig.gear()
        #expect(!rig.model.system.githubCLIFound && !rig.model.system.showPullRequests)
    }

    @Test func aLoginItemThatCannotBeChangedRevertsTheSwitch() {
        let rig = Rig()
        rig.prefs.loginFails = true
        rig.gear()
        rig.go(.general)
        rig.controller.perform(.settings(.toggleLogin))
        #expect(!rig.model.system.openAtLogin, "the switch shows what the system says")
    }

    @Test func settingsReadTheCurrentPreferencesWhenTheyOpen() {
        let rig = Rig()
        rig.prefs.login = true
        rig.prefs.history = true
        rig.gear()
        #expect(rig.model.system.openAtLogin && rig.model.system.keepHistoryOpen)
    }

    @Test func keepHistoryOpenStartsAFreshlyOpenedIslandWithHistoryOpen() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.ui.historyOpen)
        rig.prefs.history = true
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .click)
        #expect(rig.ui.historyOpen)
        rig.prefs.history = false
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .click)
        #expect(!rig.ui.historyOpen)
    }

    @Test func gitHubOpensTheConstantAndQuitIsOnlyReachableFromAbout() {
        let rig = Rig()
        rig.gear()
        rig.controller.perform(.settings(.quit))
        rig.controller.perform(.settings(.openRepository))
        #expect(rig.quits.value == 0 && rig.opened.value.isEmpty, "not from the root")
        rig.go(.about)
        rig.controller.perform(.settings(.openRepository))
        #expect(rig.opened.value == [AboutInfo.repositoryURL])
        rig.controller.perform(.settings(.quit))
        #expect(rig.quits.value == 1)
    }

    @Test func rightOnAnAgentsPageOpensWhatTheRowPromisesAndAsksNothing() {
        let rig = Rig()
        let snapshot = HarnessSnapshot(
            harness: AgentHarness.claude, version: "sha256:t",
            files: [HarnessFile(layer: .user, path: "/Users/you/.claude/settings.json", state: "ok")],
            readings: [])
        rig.controller.harnessStore = HarnessSettingsStore(demo: [.claude: .loaded(snapshot)])
        rig.controller.wireSettings()
        rig.gear()
        rig.light(.openPage(.agents))
        rig.press(.right)
        rig.light(.agents(.openTopic(.model)))
        rig.press(.right)
        #expect(rig.model.route == .agents(.topic(.model)))
        rig.light(.agents(.fold(.model)))
        rig.press(.right)
        #expect(rig.model.agents.isExpanded(.model), "Right opens a closed disclosure")
        rig.press(.right)
        #expect(rig.model.agents.isExpanded(.model), "and does not close it again")
        rig.light(.agents(.toggle(HarnessRowID("claude.fast"))))
        rig.press(.right)
        #expect(rig.model.route == .agents(.list(HarnessRowID("claude.fast"))))
        #expect(rig.model.agents.question == nil && rig.model.agents.saving == nil)
    }

    @Test func theRightClickMenuStillHasQuitAndOpensConnections() {
        let rig = Rig()
        let titles = rig.controller.makeMenu().items.map(\.title)
        #expect(titles.contains("Quit Bellhop") && titles.contains("Agent connections…"))
    }

    // MARK: Keys

    @Test func rulesKeysScrollTheNativeViewportToTheEndWithoutSelectingAnAction() throws {
        let rig = Rig()
        let snapshot = try #require(AgentsSettingsModel.demo(.rules).snapshot)
        let rules = AgentTopics.rulesRow
        rig.controller.harnessStore = HarnessSettingsStore(demo: [.claude: .loaded(snapshot)])
        rig.controller.wireSettings()
        rig.gear()
        rig.go(.agents)
        rig.controller.perform(.settings(.agents(.openTopic(.permissions))))
        rig.controller.perform(.settings(.agents(.open(rules))))
        try #require(rig.model.route == .agents(.list(rules)))
        guard case .rules(let page)? = rig.model.agents.detail(rules)?.body else {
            Issue.record("Expected the Rules detail fixture")
            return
        }
        #expect(page.actions.map(\.count) == [45, 17, 108])
        #expect(rig.model.keyRows.isEmpty)

        rig.ui.notch = notch
        let root = SettingsIslandFrame(model: rig.model, ui: rig.ui)
        let host = NSHostingView(rootView: root)
        host.frame.size = SettingsView.bodySize(notch: notch, pageHeight: rig.model.pageHeight)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { withExtendedLifetime(window) {} }
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize

        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
        }
        let scroll = try #require(findScroll(in: host))
        let document = try #require(scroll.documentView)
        let visible = scroll.documentVisibleRect
        try #require(!visible.isEmpty && document.bounds.height > visible.height * 8)

        func press(_ code: Int, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) {
            rig.controller.key(keyCode: code, characters: nil, modifiers: modifiers, isRepeat: repeatKey)
            host.layoutSubtreeIfNeeded()
        }
        func remaining() -> CGFloat {
            let viewport = scroll.documentVisibleRect
            return document.isFlipped ? document.bounds.maxY - viewport.maxY : viewport.minY - document.bounds.minY
        }

        let start = remaining()
        press(KeyPolicy.down)
        let down = remaining()
        #expect(down < start && start - down < visible.height)
        press(KeyPolicy.up)
        #expect(abs(remaining() - start) < 1)
        press(Int(kVK_PageDown), modifiers: .command)
        #expect(abs(remaining() - start) < 1)
        press(Int(kVK_PageDown))
        #expect(remaining() < down)
        press(Int(kVK_PageUp))
        #expect(abs(remaining() - start) < 1)

        for _ in 0..<40 where remaining() >= 1 { press(Int(kVK_PageDown), repeatKey: true) }
        #expect(abs(remaining()) < 1, "the viewport reaches the document foot below the final Deny rule")
        press(KeyPolicy.down)
        #expect(abs(remaining()) < 1, "scrolling stops at the end")
        for key in [KeyPolicy.tab, KeyPolicy.returnKey, KeyPolicy.space, KeyPolicy.right] { press(key) }
        #expect(rig.model.route == .agents(.list(rules)))
        #expect(rig.model.keyFocus == nil && !rig.ui.keyHighlighted)
        #expect(rig.model.agents.question == nil && rig.model.agents.saving == nil)

        rig.ui.permissionReview = LocalRequest(
            id: "review", agent: "claude", sessionID: "fixture", agentID: nil, tool: "Read", cwd: "/fixture",
            detail: ApprovalDetail.render(tool: "Read", input: [:], cwd: "/fixture", oversize: false), offeredAt: 1)
        press(KeyPolicy.up)
        press(Int(kVK_PageUp))
        #expect(abs(remaining()) < 1, "a permission review has priority over the Rules scroller")
        rig.ui.permissionReview = nil
        press(Int(kVK_PageUp), repeatKey: true)
        #expect(remaining() > 1)

        var automationOpens = 0
        rig.controller.openAutomationSettings = { _ in automationOpens += 1; return true }
        rig.ui.jumpRecovery = JumpRecovery(sessionID: "fixture", issue: .automationDenied)
        let beforeRecoveryKeys = remaining()
        press(KeyPolicy.down)
        try #require(rig.ui.keyHighlighted && rig.ui.hovered == .automationSettings)
        #expect(abs(remaining() - beforeRecoveryKeys) < 1)
        press(Int(kVK_PageDown), modifiers: .command)
        #expect(abs(remaining() - beforeRecoveryKeys) < 1)
        press(Int(kVK_PageDown))
        let recoveryPageDown = remaining()
        #expect(recoveryPageDown < beforeRecoveryKeys)
        #expect(rig.ui.keyHighlighted && rig.ui.hovered == .automationSettings)
        press(Int(kVK_PageUp))
        let recoveryPageUp = remaining()
        #expect(recoveryPageUp > recoveryPageDown)
        #expect(rig.ui.keyHighlighted && rig.ui.hovered == .automationSettings)
        press(KeyPolicy.down)
        #expect(rig.ui.keyHighlighted && rig.ui.hovered == .dismissJumpRecovery)
        press(KeyPolicy.up)
        #expect(rig.ui.keyHighlighted && rig.ui.hovered == .automationSettings)
        #expect(abs(remaining() - recoveryPageUp) < 1)
        #expect(automationOpens == 0 && rig.ui.jumpRecovery?.issue == .automationDenied)
        #expect(rig.model.keyFocus == nil && rig.model.route == .agents(.list(rules)))
        rig.ui.jumpRecovery = nil

        press(KeyPolicy.escape)
        #expect(rig.model.route == .agents(.topic(.permissions)))
        press(KeyPolicy.escape)
        rig.controller.perform(.settings(.agents(.focusSearch)))
        #expect(rig.model.textFocused)
        #expect(rig.controller.keyGoesToField(keyCode: Int(kVK_PageDown)))
        #expect(rig.controller.keyGoesToField(keyCode: Int(kVK_PageUp)))
    }

    @Test func downUpReturnRightAndLeftDoTheirThingOnTheRoot() {
        let rig = Rig()
        rig.gear()
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.appearance)), "with no highlight Down takes the first row")
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.sounds)))
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.phone)))
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.hooks)))
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.agents)))
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.smart)))
        rig.press(.move(1))
        #expect(rig.ui.hovered == .settings(.openPage(.general)))
        rig.press(.move(-1))
        #expect(rig.ui.hovered == .settings(.openPage(.smart)))
        rig.press(.move(-1))
        #expect(rig.ui.hovered == .settings(.openPage(.agents)))
        rig.press(.move(-1))
        #expect(rig.ui.hovered == .settings(.openPage(.hooks)))
        rig.press(.activate)
        #expect(rig.model.route == .hooks)
        rig.press(.left)
        #expect(rig.model.route == .root)
        rig.light(.openPage(.about))
        rig.press(.right)
        #expect(rig.model.route == .about, "Right performs a row with a chevron")
        rig.light(.openRepository)
        rig.press(.right)
        #expect(rig.opened.value.isEmpty, "a row without a chevron ignores Right")
        rig.press(.space)
        #expect(rig.opened.value == [AboutInfo.repositoryURL], "Space is Return there")
    }

    @Test func appearanceKeysSelectAndEscapeReturnsToTheEntry() {
        let rig = Rig()
        rig.gear()
        rig.press(.move(1))
        #expect(rig.model.keyFocus == .openPage(.appearance))
        rig.press(.right)
        #expect(rig.model.route == .appearance)
        rig.press(.tab(1), times: 2)
        #expect(rig.model.keyFocus == .appearance(.preview(.peek)))
        rig.press(.activate)
        #expect(rig.model.appearancePreviewMode == .peek)
        rig.press(.move(1), times: 2)
        #expect(rig.model.keyFocus == .appearance(.palette(.focus)))
        #expect(rig.ui.appearance.preferences.palette == .classic)
        rig.press(.activate)
        #expect(rig.ui.appearance.preferences.palette == .focus)
        rig.press(.close)
        #expect(rig.model.route == .root && rig.model.keyFocus == .openPage(.appearance))
        rig.press(.move(1))
        #expect(rig.model.keyFocus == .openPage(.sounds))
    }

    @Test func appearanceTabEntersAndLeavesCustomColorFieldsWithoutSaving() {
        let rig = Rig()
        rig.gear()
        rig.go(.appearance)
        rig.light(.appearance(.palette(.custom)))
        rig.press(.activate)
        rig.press(.tab(1))
        #expect(rig.model.keyFocus == .appearance(.customColor(.base)))
        rig.press(.activate)
        #expect(rig.model.customFieldFocus == .base)
        rig.model.focusCustomGradientColor(.base, focused: true)
        rig.model.clearKeyFocus()
        #expect(!rig.controller.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(1)))
        #expect(rig.controller.keyGoesToField(keyCode: KeyPolicy.tab, action: .tab(1), composing: true))
        rig.press(.tab(1))
        #expect(rig.model.customFieldFocus == .light)
        rig.model.focusCustomGradientColor(.light, focused: true)
        rig.press(.tab(-1))
        #expect(rig.model.customFieldFocus == .base)
        rig.model.focusCustomGradientColor(.base, focused: true)
        rig.press(.close)
        #expect(rig.model.customGradientDraft != nil && !rig.model.textFocused)
        rig.press(.close)
        #expect(rig.model.route == .root && rig.model.customGradientDraft == nil)
        #expect(rig.ui.appearance.preferences == .classic)
    }

    @Test func leavingTheAppearancePreviewKeepsTheTaskDraft() {
        let rig = Rig()
        rig.ui.taskUsage = tempTaskUsage()
        rig.ui.newTaskModel = rig.controller.newTaskModel
        rig.controller.perform(.newTask(.open))
        #expect(rig.ui.newTaskOpen)
        rig.controller.newTaskModel.prompt = "Keep this draft"
        rig.controller.perform(.newTask(.back))
        rig.gear()
        rig.go(.appearance)
        rig.press(.tab(1), times: 2)
        rig.press(.activate)
        #expect(rig.model.appearancePreviewMode == .peek)
        rig.press(.left)
        #expect(rig.model.route == .root)
        rig.press(.left)
        #expect(!rig.ui.settingsOpen)
        rig.controller.perform(.newTask(.open))
        #expect(rig.ui.newTaskOpen && rig.controller.newTaskModel.prompt == "Keep this draft")
    }

    @Test func usageAndCostsFollowsTabOrderAndBackReturnsToTheDisclosure() {
        let rig = Rig()
        rig.gear()
        rig.go(.general)
        rig.model.updateSystem { $0.githubCLIFound = false; $0.claudeUsage = nil }
        for action in [SettingsAction.toggleLogin, .toggleHoverOpen, .toggleKeepHistory, .toggleExternalSignals,
                       .openUsageAndCosts] {
            rig.press(.tab(1))
            #expect(rig.model.keyFocus == action)
        }
        rig.press(.right)
        #expect(rig.model.route == .usageAndCosts)
        #expect(rig.model.pageTitle == "Usage & Costs")
        rig.press(.tab(1))
        #expect(rig.model.keyFocus == .toggleCodexUsage, "Tab skips the checking provider")
        rig.press(.tab(1))
        #expect(rig.model.keyFocus == .toggleRefreshUsageWhileIdle)
        rig.press(.tab(1))
        #expect(rig.model.keyFocus == .toggleProviderDetails)
        rig.press(.left)
        #expect(rig.model.route == .general)
        #expect(rig.model.keyFocus == .openUsageAndCosts)
        #expect(rig.model.reveal == .openUsageAndCosts)
        rig.press(.tab(1))
        #expect(rig.model.keyFocus == .openWaitingShortcut)
    }

    @Test func usageAndCostsOpensFromTheRootAndLeftReturnsToItsRow() {
        let rig = Rig()
        rig.gear()
        let usage = SettingsAction.openPage(.usageAndCosts)
        rig.press(.move(1), times: 8)
        #expect(rig.model.keyFocus == usage)
        rig.press(.right)
        #expect(rig.model.route == .usageAndCosts && rig.model.direction.forward)
        rig.press(.tab(1))
        #expect(rig.model.keyFocus != nil, "the page takes keyboard focus before Back")
        rig.press(.left)
        #expect(rig.model.route == .root && !rig.model.direction.forward)
        #expect(rig.model.keyFocus == usage && rig.model.reveal == usage)
        #expect(rig.model.returnedRootRow == .usageAndCosts)
        rig.press(.move(1))
        #expect(rig.model.keyFocus == .openPage(.about))
    }

    @Test func upOnTheFirstRowAndDownOnTheLastNeitherMoveNorWrap() {
        let rig = Rig()
        rig.gear()
        rig.press(.move(1))
        rig.press(.move(-1))
        #expect(rig.ui.hovered == .settings(.openPage(.appearance)))
        rig.press(.move(1), times: 9)
        #expect(rig.ui.hovered == .settings(.openPage(.about)))
    }

    @Test func leftOnTheRootClosesSettingsAndNeverTheIsland() {
        let rig = Rig()
        rig.gear()
        rig.press(.left)
        #expect(!rig.ui.settingsOpen && rig.ui.mode == .expanded && rig.model.route == nil)
    }

    @Test func spaceTogglesASwitchRowAndPlaysASlotWithoutOpeningIt() {
        let rig = Rig()
        rig.gear()
        rig.go(.general)
        rig.press(.move(1))
        rig.press(.move(1))
        rig.press(.space)
        #expect(!rig.prefs.hover, "Space on a switch row is Return")
        rig.controller.perform(.settings(.back))
        rig.go(.sounds)
        rig.light(.editSlot(slot))
        rig.press(.space)
        #expect(rig.model.route == .main, "Space on a slot plays it and does not open the picker")
        rig.press(.activate)
        #expect(rig.model.route == .picker(slot), "Return opens it")
    }

    @Test func digitsAndDeleteDoNothingInSettings() {
        let rig = Rig()
        rig.gear()
        rig.press(.move(1))
        let before = rig.ui.hovered
        rig.press(.jumpIndex(0))
        rig.press(.remove)
        rig.press(.none)
        #expect(rig.ui.hovered == before && rig.model.route == .root && rig.ui.mode == .expanded)
    }

    @Test func escapeInAFocusedFieldOnlyDropsTheFocusAndTheNextOneGoesBack() {
        let rig = Rig()
        rig.gear()
        rig.go(.sounds)
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.model.setQuery("glass")
        rig.model.setTextFocused(true)
        rig.press(.close)
        #expect(!rig.model.textFocused && rig.model.query == "glass" && rig.model.route == .picker(slot))
        rig.press(.close)
        #expect(rig.model.route == .main)
    }

    @Test func downThirtyTimesHighlightsTheThirtiethRowAndRevealsIt() {
        let rig = Rig()
        rig.gear()
        rig.go(.sounds)
        rig.controller.perform(.settings(.editSlot(slot)))
        let rows = rig.model.keyRows
        #expect(rows.count == 42)
        rig.press(.move(1), times: 30)
        #expect(rig.ui.hovered == .settings(rows[29]))
        #expect(rig.model.reveal == rows[29])
    }

    @Test func thePointerNeverSetsReveal() {
        let rig = Rig()
        rig.gear()
        rig.go(.sounds)
        rig.controller.perform(.settings(.editSlot(slot)))
        rig.ui.hovered = .settings(rig.model.keyRows[20])
        rig.controller.refreshPointer()
        #expect(rig.model.reveal == nil)
    }
}

// MARK: - The leave rule and the keys in a real panel

@MainActor
@Suite struct SettingsLeaveHeldTests {
    private final class Pointer { var location = NSPoint(x: -5000, y: -5000) }

    private struct Rig {
        let controller: IslandController
        let pointer = Pointer()
        let closes = Box()

        final class Box { var delays: [TimeInterval] = []; var works: [DispatchWorkItem] = [] }

        var panel: IslandPanel { controller.islandPanel! }
        var ui: IslandUI { controller.ui }
        var model: SettingsModel { controller.settingsModel! }

        init() {
            _ = TestEnv.support
            let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                     history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                     taskUsage: tempTaskUsage())
            controller = c
            let pointer = pointer, closes = closes
            c.pointerLocation = { pointer.location }
            c.scheduleClose = { delay, work in
                closes.delays.append(delay)
                closes.works.append(work)
            }
            c.runHooks = { _, _ in }
            c.approvalHooks = fakeApprovalHooks()
            c.localApproval = fakeLocalApproval()
            c.general = GeneralControls(
                loginEnabled: { false }, setLogin: { _ in }, hoverOpen: { true }, setHoverOpen: { _ in },
                keepHistoryOpen: { false }, setKeepHistoryOpen: { _ in },
                showPullRequests: { true }, setShowPullRequests: { _ in }, githubCLIFound: { true })
            let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
            let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                           legacySound: { true })
            c.soundStore = store
            c.soundLibrary = library
            c.sounds = SoundPlayer(store: store, library: library, output: RecordingOutput())
            c.buildWindow()
            c.islandPanel?.ordersFront = false
            panel.setFrame(NSRect(origin: panel.frame.origin, size: Metrics.panelSize(notch: c.ui.notch)), display: true)
            c.set(.expanded, opener: .click)
        }

        /// The pointer at island coordinates `(x, y)`, top-left origin; nil for far away.
        func point(_ x: CGFloat?, _ y: CGFloat = 0) {
            guard let x else {
                pointer.location = NSPoint(x: -5000, y: -5000)
                controller.refreshPointer()
                return
            }
            pointer.location = NSPoint(x: panel.frame.minX + x, y: panel.frame.maxY - y)
            controller.refreshPointer()
        }

        var centre: CGFloat { panel.frame.width / 2 }
        var belowRoot: CGFloat { ui.notch.height + SettingsLayout.root + 20 }
        func toSounds() {
            controller.perform(.settings(.open))
            controller.perform(.settings(.openPage(.sounds)))
        }
    }

    @Test func aKeyboardBackFromSoundsWithThePointerBelowTheNewEdgeSchedulesNoClose() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        #expect(rig.ui.hovering)
        rig.controller.handle(.left)
        #expect(rig.model.route == .root)
        #expect(rig.controller.leaveHeld, "the island shrank under a pointer that is now outside")
        #expect(rig.closes.works.isEmpty, "no collapse is scheduled")
        rig.point(rig.centre, rig.belowRoot + 10)
        rig.point(rig.centre + 3, rig.belowRoot + 20)
        #expect(rig.closes.works.isEmpty, "further samples outside schedule none")
        #expect(rig.ui.mode == .expanded)
    }

    @Test func oneSampleInsideClearsItAndTheNextLeaveClosesAfterTheUsualDelay() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.controller.handle(.left)
        rig.point(rig.centre, 100)
        #expect(!rig.controller.leaveHeld)
        rig.point(rig.centre, rig.belowRoot + 20)
        #expect(rig.closes.delays == [Motion.collapseExpanded])
    }

    @Test func aTimerAlreadyRunningDoesNotCloseAHeldIsland() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.point(nil)
        #expect(rig.closes.works.count == 1, "the pointer left the tall island, so a close was scheduled")
        rig.controller.handle(.left)
        #expect(rig.controller.leaveHeld)
        rig.closes.works.forEach { $0.perform() }
        #expect(rig.ui.mode == .expanded, "a held island ignores a timer that was already running")
    }

    @Test func aPointerBackWithThePointerOnTheDiscLeavesItClear() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre - 250, 18)
        rig.controller.perform(.settings(.back))
        #expect(rig.model.route == .root)
        #expect(!rig.controller.leaveHeld)
        rig.point(nil)
        #expect(rig.closes.delays == [Motion.collapseExpanded], "the next leave closes as today")
    }

    @Test func aRouteChangeWithThePointerInsideTheBodyNeverHoldsIt() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.point(rig.centre, 100)
        rig.controller.perform(.settings(.openPage(.sounds)))
        rig.controller.perform(.settings(.editSlot(SoundSlot(bucket: "claude", moment: .attention))))
        #expect(!rig.controller.leaveHeld)
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.openPage(.hooks)))
        #expect(!rig.controller.leaveHeld, "root to Hooks shrinks while the pointer stays inside")
    }

    @Test func enteringTheCompactPhonePageHoldsWhenThePointerIsBelowIt() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.point(rig.centre, 275)
        rig.controller.perform(.settings(.openPage(.phone)))
        #expect(rig.controller.leaveHeld)
        rig.point(rig.centre, 100)
        #expect(!rig.controller.leaveHeld)
    }

    @Test func leavingSettingsForAShorterListHoldsItToo() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        rig.controller.perform(.settings(.openPage(.sounds)))
        rig.point(rig.centre, 230)
        rig.controller.perform(.settings(.back))
        #expect(!rig.controller.leaveHeld, "the root is tall enough to hold the pointer")
        rig.controller.perform(.settings(.back))
        #expect(!rig.ui.settingsOpen)
        #expect(rig.controller.leaveHeld, "the empty session list is shorter than Sounds")
    }

    @Test func itDoesNotSurviveACollapse() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.controller.handle(.left)
        #expect(rig.controller.leaveHeld)
        rig.controller.set(.collapsed)
        #expect(!rig.controller.leaveHeld)
    }

    @Test func theHotKeyAndAClickOutsideStillCloseAHeldIsland() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.controller.handle(.left)
        #expect(rig.controller.leaveHeld)
        rig.controller.hotKeyPressed()
        #expect(rig.ui.mode == .collapsed)

        rig.controller.set(.expanded, opener: .click)
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.controller.handle(.left)
        #expect(rig.controller.leaveHeld)
        let v = rig.panel.contentView!
        rig.controller.click(inWindow: v.convert(CGPoint(x: 4, y: v.isFlipped ? 4 : v.bounds.height - 4), to: nil),
                             timestamp: 100, clickCount: 1)
        #expect(rig.ui.mode == .collapsed, "a click outside closes whether or not the rule is held")
    }

    @Test func escOnTheSessionsClosesAHeldIsland() {
        let rig = Rig()
        rig.toSounds()
        rig.point(rig.centre, rig.belowRoot)
        rig.controller.handle(.left)
        rig.controller.handle(.left)
        #expect(!rig.ui.settingsOpen)
        rig.controller.handle(.close)
        #expect(rig.ui.mode == .collapsed)
    }

    @Test func aHoverOpenedIslandThatNeverTookKeyIgnoresEveryKey() {
        let rig = Rig()
        rig.controller.set(.collapsed)
        rig.controller.set(.expanded, opener: .hover)
        #expect(!rig.panel.keyAllowed)
        rig.controller.perform(.settings(.open))  // the gear press would promote it; undo that for the test
        rig.panel.keyAllowed = false
        rig.controller.key(keyCode: KeyPolicy.down, characters: nil)
        rig.controller.key(keyCode: KeyPolicy.left, characters: nil)
        #expect(rig.ui.hovered == nil && rig.model.route == .root)
    }

    @Test func aKeyIsHandledWhenThePanelMayBeKey() {
        let rig = Rig()
        rig.controller.perform(.settings(.open))
        #expect(rig.panel.keyAllowed)
        rig.controller.key(keyCode: KeyPolicy.down, characters: nil)
        #expect(rig.ui.hovered == .settings(.openPage(.appearance)))
    }
}

// MARK: - Drawing

@MainActor private func render(_ model: SettingsModel, hover: SettingsAction? = nil, scale: CGFloat = 1,
                               icons: AgentIcons? = nil) throws -> Shot {
    let renderIcons = icons ?? AgentIcons()
    if icons == nil { renderIcons.enabled = false }
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    ui.hovered = hover.map { .settings($0) }
    let view = SettingsIslandFrame(model: model, ui: ui)
        .environment(\.agentIcons, renderIcons)
        .environment(\.bellhopSnapshot, true)
        .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = scale
    return Shot(try #require(renderer.cgImage), scale: Int(scale))
}

@MainActor private var menuShots: [String: Shot] = [:]

/// Each menu state is rendered once for the whole run.
@MainActor private func shot(_ state: SettingsMenuDemoState) throws -> Shot {
    if let cached = menuShots[state.rawValue] { return cached }
    let made = try render(SettingsModel.demo(state), hover: state.hover)
    menuShots[state.rawValue] = made
    return made
}

enum ExpectedSettingsRootTiles {
    static let sounds: CGFloat = 68
    static let phone: CGFloat = 108
    static let connections: CGFloat = 164
    static let defaults: CGFloat = 204
    static let smartTitles: CGFloat = 244

    static func rects(ear: CGFloat, notchHeight: CGFloat) -> [CGRect] {
        [sounds, phone, connections, defaults, smartTitles].map { center in
            CGRect(x: ear + 20, y: notchHeight + center - 12, width: 24, height: 24)
        }
    }
}

@MainActor @Suite struct SettingsMenuDrawingTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)
    private var body: CGRect { CGRect(x: ear + 10, y: notch.height, width: 540, height: 216) }
    private var connectionsCenterY: CGFloat { notch.height + ExpectedSettingsRootTiles.connections }
    private var defaultsCenterY: CGFloat { notch.height + ExpectedSettingsRootTiles.defaults }

    @Test(arguments: SettingsMenuDemoState.allCases)
    func everyMenuStateRendersAtItsPagesHeight(state: SettingsMenuDemoState) throws {
        let px = try shot(state)
        let height = SettingsModel.demo(state).pageHeight
        #expect(CGFloat(px.width) == Metrics.expandedWidth + 2 * ear, "\(state)")
        #expect(CGFloat(px.height) == notch.height + height, "\(state)")
    }

    @Test func aboutDrawsTheFullUpdateActionAndTheEndOfTheLongVersion() throws {
        let ordinary = try shot(.aboutUpdateAvailable)
        let long = try shot(.aboutUpdateLong)
        let model = SettingsModel.demo(.aboutUpdateLong)
        model.updateSystem { $0.update = .available(updateWithDifferentLastDigit) }
        let changed = try render(model)

        let top = notch.height + 16 + 40 + 16
        let label = CGRect(x: ear + 20, y: top, width: 110, height: SettingsMetrics.rowHeight)
        let version = CGRect(x: ear + 130, y: top, width: 410, height: SettingsMetrics.rowHeight)
        #expect(ordinary.brightest(in: label) > 100)
        #expect(long.matches(label, ordinary, label), "Update & Restart keeps its full-size label")
        #expect(!long.matches(version, changed, version), "the last version digit is visible")
    }

    @Test func theUpdateNoticeDrawsTheFullActionAndTheEndOfTheLongVersion() throws {
        let ordinary = try updateNoticeShot(Snapshot.updateOffer)
        let long = try updateNoticeShot(Snapshot.longUpdateOffer)
        let changed = try updateNoticeShot(updateWithDifferentLastDigit)

        let button = CGRect(x: ear + 420, y: notch.height, width: 120, height: Metrics.statusNoticeHeight)
        let title = CGRect(x: ear + 20, y: notch.height, width: 400, height: Metrics.statusNoticeHeight)
        #expect(ordinary.brightest(in: button) > 100)
        #expect(long.matches(button, ordinary, button), "Update & Restart keeps its full-size button")
        #expect(!long.matches(title, changed, title), "the last version digit is visible")
    }

    private var updateWithDifferentLastDigit: UpdateOffer {
        UpdateOffer(version: String(Snapshot.longUpdateOffer.version.dropLast()) + "7")
    }

    private func updateNoticeShot(_ offer: UpdateOffer) throws -> Shot {
        let ui = IslandUI()
        ui.mode = .expanded
        ui.notch = notch
        ui.notices.raise(Snapshot.updateNotice(.available(offer)))
        let size = Metrics.frameSize(.expanded, ui, [], [])
        let view = IslandView(store: SessionStore(), history: HistoryStore(preview: []), ui: ui,
                              referenceDate: Date(timeIntervalSince1970: 1_800_000_000))
            .frame(width: size.width, height: size.height)
            .environment(\.bellhopSnapshot, true)
            .environment(\.colorScheme, .dark)
        return Shot(try #require(Snapshot.render(view, scale: 1)))
    }

    @Test func theHealthyRootHasExactlyFiveColouredTilesInOrder() async throws {
        let px = try shot(.root)
        let ear = ear
        #expect(px.isColour(ear + 22, notch.height + ExpectedSettingsRootTiles.sounds, "FF2D55", tolerance: 3), "Sounds is pink")
        #expect(px.isColour(ear + 22, notch.height + ExpectedSettingsRootTiles.phone, "40C8E0", tolerance: 3), "Phone is teal")
        #expect(px.isColour(ear + 22, connectionsCenterY, "5E5CE6", tolerance: 3), "Agent connections is indigo")
        #expect(px.isColour(ear + 22, defaultsCenterY, "A2845E", tolerance: 3), "Agent settings is brown")
        #expect(px.isColour(ear + 22, notch.height + ExpectedSettingsRootTiles.smartTitles, "BF5AF2", tolerance: 3), "Smart Titles is purple")
        let tiles = rootTiles
        let stray = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
                .filter { p in !tiles.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        }
        #expect(stray.isEmpty, "colour outside the five tiles: \(stray.prefix(3))")
    }

    private var rootTiles: [CGRect] {
        ExpectedSettingsRootTiles.rects(ear: ear, notchHeight: notch.height)
    }

    @Test func aCodexProblemAddsOneDotSizedRegionBesideTheConnectionsValue() async throws {
        let px = try shot(.rootHooksProblem)
        let ear = ear
        let tiles = rootTiles
        let extra = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
                .filter { p in !tiles.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        }
        let xs = extra.map(\.x), ys = extra.map(\.y)
        #expect(!extra.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one 6 pt dot")
        #expect(abs(ys.min()! - connectionsCenterY) < 6, "on the Agent connections row")
        #expect(xs.min()! > ear + 300, "beside the value, not the tile")
    }

    @Test func anAgentDefaultsWarningAddsOneDotSizedRegionBesideItsValueAndNothingElseHasHue() async throws {
        let model = SettingsModel.demo(route: .root, agents: .demo(.rootWarning))
        model.updateSystem { $0 = .healthy }
        let px = try render(model, hover: nil)
        let ear = ear
        let tiles = rootTiles
        let extra = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
                .filter { p in !tiles.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        }
        let xs = extra.map(\.x), ys = extra.map(\.y)
        #expect(!extra.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one 6 pt dot")
        #expect(abs(ys.min()! - defaultsCenterY) < 6, "on the Agent settings row")
        #expect(xs.min()! > ear + 300, "beside the value, not the tile")
    }

    @Test(arguments: [SettingsMenuDemoState.general, .usageOff, .generalHotKeyInUse, .about])
    func generalAndAboutHaveNoHueAtAll(state: SettingsMenuDemoState) async throws {
        let px = try shot(state)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        #expect(found.isEmpty, "\(state): \(found.prefix(3))")
    }

    @Test(arguments: [SettingsMenuDemoState.hooks, .hooksConfirm, .hooksChecking, .hooksRunning, .hooksNone, .hooksUpdate,
                      .hooksApprovalAsking, .hooksApprovalOn, .hooksApprovalClaude, .hooksApprovalRunning,
                      .hooksOverflow, .hooksAntigravityApproval])
    func hooksPagesWithNothingWrongHaveNoHueAndShowGlyphTiles(state: SettingsMenuDemoState) async throws {
        let px = try shot(state)
        let ear = ear
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        #expect(found.isEmpty, "\(state): \(found.prefix(3))")
        #expect(px.isColour(ear + 22, notch.height + 32, "636366", tolerance: 3), "\(state): a glyph tile on fillTile")
    }

    @Test func aFailedApprovalSwitchHasOnlyItsRedDotAsHue() async throws {
        let px = try shot(.hooksApprovalFailed)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        let xs = found.map(\.x), ys = found.map(\.y)
        #expect(!found.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one dot")
    }

    @Test func everyApprovalStateIsTallerThanTheOffPageOnlyByWhatItAdds() {
        let off = SettingsModel.demo(.hooks).pageHeight
        #expect(SettingsModel.demo(.hooksApprovalAsking).pageHeight == off + SettingsLayout.approvalQuestion)
        #expect(SettingsModel.demo(.hooksApprovalClaude).pageHeight > off, "the applies line")
        #expect(SettingsModel.demo(.hooksApprovalOn).pageHeight > SettingsModel.demo(.hooksApprovalClaude).pageHeight,
                "Codex adds its own line")
        #expect(SettingsModel.demo(.hooksApprovalFailed).pageHeight == off, "the switch went back off")
        #expect(SettingsModel.demo(.hooksConfirm).pageHeight == off + SettingsLayout.hookQuestion)
        #expect(SettingsModel.demo(.hooksOverflow).pageHeight == SettingsLayout.full,
                "Codex's line and Claude's question are taller than the panel: the page is clamped")
        #expect(SettingsModel.demo(.hooksAntigravityApproval).pageHeight == SettingsModel.demo(.hooksApprovalOn).pageHeight,
                "Antigravity's rows are listed whether or not it is installed: installing it adds no height")
    }

    @Test func theHotKeyRefusalAppearsUnderTheShortcutsAndHasNoHue() async throws {
        let with = try shot(.generalHotKeyInUse), without = try shot(.general)
        // Find the end of the last filled row in the gap between the shortcut label and key caps.
        let rowX = ear + 0.75 * Metrics.expandedWidth
        let rowEnd = try #require((Int(notch.height)..<with.height).last { y in
            with.isColour(rowX, CGFloat(y), Theme.fillRaisedHex)
        })
        let line = CGRect(x: ear + SettingsGrid.marginEdge, y: CGFloat(rowEnd + 1) + SettingsLayout.footerGap,
                          width: 300, height: SettingsLayout.footerLineHeight)
        let (a, b) = (with.brightness(in: line), without.brightness(in: line))
        #expect(a.contains { $0 > 60 }, "the unavailable explanation is drawn there")
        #expect(!b.contains { $0 > 60 }, "the healthy page needs no footnote")
        let hue = await with.scan { $0.chroma(in: line, over: 24) }
        #expect(hue.isEmpty, "no dot and no hue: \(hue.prefix(3))")
    }

    @Test func aUsageErrorHasOnlyItsDotAsHue() async throws {
        let px = try shot(.usageClaudeError)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        let xs = found.map(\.x), ys = found.map(\.y)
        #expect(!found.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one dot")
    }

    @Test func aHooksProblemHasOnlyItsDotAsHue() async throws {
        let px = try shot(.hooksProblem)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        let xs = found.map(\.x), ys = found.map(\.y)
        #expect(!found.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one dot")
    }

    @Test func aRealProviderIconIsDrawnUnchangedAndEverythingElseStaysFree() async throws {
        let icons = AgentIcons()
        let orange = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor(srgbRed: 0.85, green: 0.45, blue: 0.3, alpha: 1).setFill()
            rect.fill()
            return true
        }
        icons.inject(AgentIcon.Found(image: orange, fullBleed: true), agent: "claude")
        // A cache miss would look the app up on this Mac, so every other row is resolved against a
        // lookup that finds nothing: it shows the glyph tile, which adds no hue of its own.
        let nothing = AgentIcon.Lookup(app: { _ in nil }, extensionIcon: { _ in nil })
        for agent in AgentID.shipped where agent != .claude {
            icons.resolveNow(agent: agent.rawValue, lookup: nothing)
        }
        let model = SettingsModel.demo(.hooks)
        let px = try render(model, icons: icons)
        let icon = CGRect(x: ear + 20, y: notch.height + 20, width: 24, height: 24)
        #expect(px.isColour(icon.midX, icon.midY, "D9734D", tolerance: 4), "the provider icon keeps its original hue")
        #expect(px.chroma(in: icon.insetBy(dx: 8, dy: 8), over: 24).count == 64,
                "chroma above 24 across the icon")
        #expect(px.isColour(ear + 22, notch.height + 80, "636366", tolerance: 3), "Codex shows a glyph tile")
        let stray = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
                .filter { !icon.insetBy(dx: -1, dy: -1).contains($0) }
        }
        #expect(stray.isEmpty, "only the icon carries hue: \(stray.prefix(3))")

        icons.enabled = false
        let fallback = try render(model, icons: icons)
        #expect(fallback.isColour(ear + 22, notch.height + 32, "636366", tolerance: 3),
                "disabling installed icons restores the glyph even when an icon is cached")
        #expect(fallback.chroma(in: icon, over: 24).isEmpty)
    }

    @Test func aRenderNeverDrawsAnIconTheSharedStoreHoldsWhileIconsAreOff() throws {
        let priorEnabled = AgentIcons.shared.enabled
        let priorIcon = AgentIcons.shared.cached(agent: "claude")
        defer {
            AgentIcons.shared.inject(priorIcon, agent: "claude")
            AgentIcons.shared.enabled = priorEnabled
        }
        // `enabled` is left as the test environment set it: a real install's icon arriving late looks the same.
        let orange = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor(red: 0.85, green: 0.45, blue: 0.3, alpha: 1).setFill()
            rect.fill()
            return true
        }
        AgentIcons.shared.inject(AgentIcon.Found(image: orange, fullBleed: true), agent: "claude")
        let px = try render(SettingsModel.demo(.hooks))
        let ear = ear
        #expect(px.isColour(ear + 22, notch.height + 32, "636366", tolerance: 3), "the glyph tile, not the logo")
        let hue = px.chroma(in: CGRect(x: ear + 20, y: notch.height + 20, width: 24, height: 24), over: 24)
        #expect(hue.isEmpty, "no hue at the tile: \(hue.prefix(3))")
    }

    @Test func thePointerNeverLightsAHooksRowButTheKeyboardDoes() async throws {
        let healthy = SettingsModel.demo(.hooks)
        let pointer = try render(healthy, hover: .toggleHook(.claude))
        let row = CGPoint(x: ear + 200, y: notch.height + 20)
        #expect(pointer.isColour(row.x, row.y, Theme.fillRaisedHex), "the pointer on the switch leaves the row alone")
        healthy.highlight(.toggleHook(.claude))
        let keys = try render(healthy)
        #expect(!keys.isColour(row.x, row.y, Theme.fillRaisedHex), "the keyboard's highlight lights it")
    }

    @Test func theConfirmLineSitsUnderItsRowWithTheSwitchStillOn() throws {
        let px = try shot(.hooksConfirm)
        let ear = ear
        // The Codex row is 56 pt lower than in the plain page: 8 + 48 + 56, its tile centred 24 into it.
        #expect(px.isColour(ear + 22, notch.height + 8 + 48 + 56 + 24, "636366", tolerance: 3))
        // Claude's switch is on: the graphite track, white knob at the right.
        #expect(px.isColour(ear + 524, notch.height + 8 + 24, "FFFFFF", tolerance: 3))
        #expect(px.isColour(ear + 508 + 4, notch.height + 8 + 24, "8E8E93", tolerance: 3))
    }

    @Test func theGearIsAGraphiteFreeDiscEndingAtX540() async throws {
        let ui = IslandUI()
        ui.notch = notch
        let view = HeaderBar(ui: ui, sessions: [])
            .frame(width: Metrics.expandedWidth, height: notch.height)
            .background(Color.black)
            .environment(\.bellhopSnapshot, true).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let px = Shot(try #require(renderer.cgImage))
        let y = notch.height / 2
        #expect(px.isColour(519, y - 6, Theme.fillRaisedHex), "the disc is fillRaised from x 516")
        #expect(px.isColour(537, y - 6, Theme.fillRaisedHex), "and to x 540")
        #expect(px.isColour(514, y, "000000") && px.isColour(542, y, "000000"), "black outside it")
    }
}

// MARK: - The mount: scrolling a key's row into view, and the shadow's flattening

@MainActor @Suite struct SettingsMenuMountTests {
    init() { _ = TestEnv.support }

    private func hosted(_ c: IslandController) -> (host: NSHostingView<some View>, window: NSWindow) {
        let ui = c.ui
        ui.notch = notch
        let size = Metrics.panelSize(notch: ui.notch)
        let root = IslandView(store: c.store, history: c.history, ui: ui).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    // A headless hosting view runs layout but no scroll animation or display pass, so the scroll
    // itself is checked by eye on the running app. What this pins is the mount: rows below the fold
    // are not laid out (the list is lazy), yet a key reaches them and asks the list to reveal them.
    @Test func aKeyReachesARowThatIsNotLaidOutAndAsksTheListToRevealIt() async throws {
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic",
                                                    url: soundToneRoot((0..<40).map { String(format: "T%02d.aiff", $0) }))])
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { true })
        c.soundStore = store
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: store, library: library, output: RecordingOutput())
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        c.set(.expanded, opener: .click)
        c.wireSettings()
        c.perform(.settings(.open))
        c.perform(.settings(.openPage(.sounds)))
        c.perform(.settings(.editSlot(SoundSlot(bucket: "codex", moment: .finished))))
        let (host, window) = hosted(c)
        // The lazy list has laid out a screenful: a row reaches the foot of the list's region. Row 30 being
        // absent is read from that update.
        try await mainActorWait {
            guard let region = c.ui.listRegion else { return false }
            return c.ui.targets.contains { $0.rect.maxY >= region.maxY - 0.5 }
        }
        withExtendedLifetime((host, window)) {}
        let rows = c.settingsModel!.keyRows
        let target = rows[29]
        #expect(rows.count == 42)
        #expect(c.ui.targets.first { $0.target == .settings(target) } == nil, "the list is lazy: row 30 is not laid out")
        for _ in 0..<30 { c.handle(.move(1)) }
        #expect(c.ui.hovered == .settings(target), "the arrows reached it through the model, not the geometry")
        #expect(c.settingsModel?.reveal == target)
    }

    @Test func theFlattenedShadowKeepsTheNativeFieldAlive() async throws {
        // The island's shadow is drawn on the flattened island; the picker's AppKit field must survive it.
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(), taskUsage: tempTaskUsage())
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        c.set(.expanded, opener: .click)
        c.ui.settingsOpen = true
        c.ui.settingsModel = SettingsModel.demo(route: .picker(slot), tab: .builtin)
        let (host, window) = hosted(c)
        try await mainActorWait { c.ui.nativeRegions.contains { $0.kind == .text } }
        withExtendedLifetime(window) {}
        #expect(c.ui.nativeRegions.map(\.kind) == [.text])
        func fields(_ v: NSView) -> Int { (v is NSTextField ? 1 : 0) + v.subviews.map(fields).reduce(0, +) }
        #expect(fields(host) >= 1, "the text field is in the hierarchy")
    }
}
