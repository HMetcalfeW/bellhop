import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The updater as the island shows it: the notice that follows its phase, the About rows that act on
// it, and what a source build (no updater) leaves out. Every updater here is `UpdateModel` over a fake
// engine, so nothing checks for an update, starts Sparkle or touches the network. The island follows
// the model through Observation and hops to the main queue to read it, so a test waits for the state
// it expects and never for a time.

@MainActor
private final class UpdateRig {
    let controller: IslandController
    let engine = FakeUpdateEngine()
    let replies = ReplyLog()
    private(set) var model: UpdateModel!
    private(set) var opened: [URL] = []
    private(set) var scheduled = 0

    var kinds: [StatusNotice.Kind] { controller.ui.notices.items.map(\.kind) }
    var notice: StatusNotice? { controller.ui.notices.items.first { $0.kind == .appUpdate } }
    var settings: SettingsModel { controller.settingsModel! }
    /// The keyboard's stops that belong to notices; the empty list adds its own Hooks stop.
    var noticeRows: [IslandTarget] { controller.keyRows().filter { if case .notice = $0 { true } else { false } } }

    /// `withUpdater: false` is a source build. `automatic` is what the engine reports at the start.
    init(withUpdater: Bool = true, automatic: Bool = true) {
        _ = TestEnv.support
        let file = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-update-island-\(UUID().uuidString).json")
        let codex = CodexHooks(binary: "/x/bellhop-hook", hooksURL: { file }, runner: { _, _, completion in completion(0, "") })
        let c = IslandController(store: SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                                 history: HistoryStore(preview: []), codexHooks: codex, taskUsage: tempTaskUsage())
        controller = c
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        c.scheduleClose = { [unowned self] _, _ in scheduled += 1 }
        c.openExternal = { [unowned self] in opened.append($0) }
        let library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(["Glass.aiff"]))])
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"), legacySound: { true })
        c.soundStore = store
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: store, library: library, output: RecordingOutput())
        engine.automaticallyChecks = automatic
        model = UpdateModel(engine: engine)
        if withUpdater { c.updates = model }
    }

    /// Offers an update and waits for the notice to show it.
    func offer(_ version: String = "0.3.1") async throws {
        model.found(version: version, alreadyDownloaded: false, reply: replies.reply)
        try await mainActorWait { self.notice != nil }
    }

    func openAbout() {
        controller.set(.expanded, opener: .click)
        controller.wireSettings()
        controller.perform(.settings(.open))
        controller.perform(.settings(.openPage(.about)))
    }
}

// MARK: - The notice

@MainActor
@Suite struct UpdateIslandNoticeTests {
    @Test func anOfferRaisesTheNoticeAndLeavesTheIslandClosed() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        #expect(rig.kinds == [.appUpdate])
        #expect(rig.notice?.title == "Bellhop 0.3.1 is available")
        #expect(rig.controller.ui.mode == .collapsed, "the ring is the whole announcement")
        #expect(rig.scheduled == 0, "no passive open to close again")
        #expect(rig.noticeRows == [.notice(.update)])
    }

    @Test func updateStartsTheDownloadAndTheRowLosesItsButtonInPlace() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers == [.install], "the click is the consent, and only it")
        #expect(rig.model.phase == .downloading("0.3.1", fraction: nil))
        try await mainActorWait { rig.notice?.button == nil }
        #expect(rig.kinds == [.appUpdate], "the same row, changed")
        #expect(rig.notice?.title == "Downloading Bellhop 0.3.1…")
        #expect(rig.controller.ui.notices.targets.isEmpty)
        #expect(rig.noticeRows.isEmpty, "a row with nothing to click is not a stop for the keyboard")
    }

    @Test func aPressWhileAStepRunsChangesNothing() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.notice(.update))
        try await mainActorWait { rig.notice?.button == nil }
        rig.controller.perform(.notice(.update))
        rig.model.extracting()
        try await mainActorWait { rig.notice?.title == "Preparing Bellhop 0.3.1…" }
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers == [.install], "the held reply was answered once")
        #expect(rig.engine.checks == 0, "and a press never starts another check")
    }

    @Test func aPressBeforeTheRowCatchesUpWithTheModelDoesNotInstall() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.notice(.update))
        rig.model.extracting()
        try await mainActorWait { rig.notice?.title == "Preparing Bellhop 0.3.1…" }
        // The model is ready to install, but the row still says Preparing: nothing has run on the main queue yet.
        rig.model.readyToInstall(reply: rig.replies.reply)
        #expect(rig.notice?.button == nil)
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers == [.install], "a row with no button cannot install")
        #expect(rig.model.phase == .ready("0.3.1"))
        try await mainActorWait { rig.notice?.button?.label == "Restart" }
    }

    @Test func aHighlightOnTheButtonDoesNotCarryToTheNextStage() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.ui.hovered = .notice(.update)
        rig.controller.perform(.notice(.update))
        try await mainActorWait { rig.notice?.button == nil }
        #expect(rig.controller.ui.hovered == nil, "nothing is lit on a row with no button")
        rig.model.readyToInstall(reply: rig.replies.reply)
        try await mainActorWait { rig.notice?.button?.label == "Restart" }
        #expect(rig.controller.ui.hovered == nil, "Restart does not appear pre-highlighted")
    }

    @Test func aHighlightElsewhereIsLeftAloneWhenTheStageChanges() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.ui.hovered = .notice(.retrySocket)
        rig.controller.perform(.notice(.update))
        try await mainActorWait { rig.notice?.button == nil }
        #expect(rig.controller.ui.hovered == .notice(.retrySocket))
    }

    @Test func theRestartButtonAppearsWhenTheDownloadIsReadyAndInstallsOnce() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.notice(.update))
        rig.model.readyToInstall(reply: rig.replies.reply)
        try await mainActorWait { rig.notice?.button?.label == "Restart" }
        #expect(rig.notice?.title == "Bellhop 0.3.1 is ready · Restart to finish")
        #expect(rig.notice?.buttonAccessibilityLabel == "Restart Bellhop to finish updating")
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers == [.install, .install])
        try await mainActorWait { rig.notice?.title == "Installing Bellhop 0.3.1…" }
        #expect(rig.notice?.button == nil)
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers.count == 2)
    }

    @Test func aStepTheUserAskedForThatFailsOffersTryAgainWhichChecksOnce() async throws {
        let rig = UpdateRig()
        rig.model.primary()
        rig.model.checkStarted()
        rig.model.failed(.unreachable, acknowledge: {})
        try await mainActorWait { rig.notice != nil }
        #expect(rig.notice?.title == "Bellhop couldn't update")
        #expect(rig.notice?.detail == "Couldn't reach GitHub to check for updates.")
        #expect(rig.notice?.button?.label == "Try Again")
        #expect(rig.engine.checks == 1)
        rig.controller.perform(.notice(.update))
        #expect(rig.engine.checks == 2)
        rig.model.checkStarted()
        try await mainActorWait { rig.notice == nil }
        #expect(rig.kinds.isEmpty, "checking clears it")
    }

    @Test func theNoticeClearsWhenTheSessionEndsOrThereIsNothingNew() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.model.sessionEnded()
        try await mainActorWait { rig.notice == nil }
        try await rig.offer("0.3.2")
        rig.model.notFound(acknowledge: {})
        try await mainActorWait { rig.notice == nil }
        #expect(rig.model.phase == .upToDate)
    }

    @Test func theNoticeIsNotASessionAndAddsNoCount() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        let sessions = rig.controller.store.ordered
        #expect(sessions.isEmpty)
        #expect(KeyPolicy.jumpTarget(index: 0, order: rig.controller.keyRows()) == nil, "1 never presses its button")
    }

    @Test func settingsOpenSwallowsTheButton() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.ui.settingsOpen = true
        rig.controller.perform(.notice(.update))
        #expect(rig.replies.answers.isEmpty)
        #expect(rig.model.phase == .available("0.3.1"))
    }

    @Test func theButtonDoesNothingWhenNoUpdateIsOnOffer() {
        let rig = UpdateRig()
        rig.controller.perform(.notice(.update))
        #expect(rig.engine.checks == 0 && rig.replies.answers.isEmpty)
        #expect(rig.model.phase == .idle)
    }

    @Test func aSourceBuildHasNoUpdaterAndItsStaleButtonDoesNothing() {
        let rig = UpdateRig(withUpdater: false)
        rig.controller.raiseNotice(StatusNotice.appUpdate(for: .available("0.3.1"))!, announce: false)
        rig.controller.perform(.notice(.update))
        #expect(rig.engine.checks == 0 && rig.replies.answers.isEmpty)
        #expect(rig.controller.updates == nil)
    }

    @Test func takingTheUpdaterAwayTakesItsNoticeAway() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.updates = nil
        #expect(rig.kinds.isEmpty)
    }

    @Test func anotherNoticeIsLeftAloneByTheUpdatersRows() async throws {
        let rig = UpdateRig()
        rig.controller.raiseNotice(.eventSocketFailed(reason: "x"), announce: false)
        try await rig.offer()
        rig.model.sessionEnded()
        try await mainActorWait { rig.notice == nil }
        #expect(rig.kinds == [.eventSocketFailed])
    }
}

// MARK: - About

@MainActor
@Suite struct UpdateIslandAboutTests {
    @Test func aboutTakesTheUpdatersPhaseAndSwitchWhenSettingsAreBuilt() {
        let rig = UpdateRig(automatic: false)
        rig.openAbout()
        #expect(rig.settings.systemState.update == .idle)
        #expect(!rig.settings.systemState.updateChecksAutomatically)
        #expect(rig.settings.keyRows == [.updatePrimary, .toggleUpdateChecks, .openReleases, .openRepository, .quit])
    }

    @Test func aboutFollowsThePhaseWhileItIsOpen() async throws {
        let rig = UpdateRig()
        rig.openAbout()
        try await rig.offer()
        try await mainActorWait { rig.settings.systemState.update == .available("0.3.1") }
        rig.controller.perform(.settings(.updatePrimary))
        try await mainActorWait { rig.settings.systemState.update == .downloading("0.3.1", fraction: nil) }
        let row = SystemRows.updateRow(rig.settings.systemState.update!, automaticChecks: true)
        #expect(!row.isTarget)
    }

    @Test func theFirstRowChecksThenUpdatesThroughTheSameAction() async throws {
        let rig = UpdateRig()
        rig.openAbout()
        rig.controller.perform(.settings(.updatePrimary))
        #expect(rig.engine.checks == 1, "idle: check")
        rig.model.checkStarted()
        try await mainActorWait { rig.settings.systemState.update == .checking }
        rig.controller.perform(.settings(.updatePrimary))
        #expect(rig.engine.checks == 1, "checking: the row is dimmed, so no second check")
        try await rig.offer()
        try await mainActorWait { rig.settings.systemState.update == .available("0.3.1") }
        rig.controller.perform(.settings(.updatePrimary))
        #expect(rig.replies.answers == [.install])
    }

    @Test func theSwitchWritesThroughToTheEngineBothWays() {
        let rig = UpdateRig()
        rig.openAbout()
        rig.controller.perform(.settings(.toggleUpdateChecks))
        #expect(!rig.engine.automaticallyChecks && !rig.model.automaticChecks)
        #expect(!rig.settings.systemState.updateChecksAutomatically)
        rig.controller.perform(.settings(.toggleUpdateChecks))
        #expect(rig.engine.automaticallyChecks && rig.model.automaticChecks)
    }

    @Test func releaseNotesOpensTheReleasesPageConstantAndNothingElse() {
        let rig = UpdateRig()
        rig.openAbout()
        rig.controller.perform(.settings(.openReleases))
        #expect(rig.opened == [AboutInfo.releasesURL])
        rig.controller.perform(.settings(.openRepository))
        #expect(rig.opened == [AboutInfo.releasesURL, AboutInfo.repositoryURL])
    }

    @Test func noneOfTheThreeDoesAnythingFromTheRoot() {
        let rig = UpdateRig()
        rig.controller.set(.expanded, opener: .click)
        rig.controller.wireSettings()
        rig.controller.perform(.settings(.open))
        for action in [SettingsAction.updatePrimary, .toggleUpdateChecks, .openReleases] {
            rig.controller.perform(.settings(action))
        }
        #expect(rig.engine.checks == 0 && rig.opened.isEmpty)
        #expect(rig.engine.automaticallyChecks)
        rig.controller.perform(.settings(.openPage(.general)))
        for action in [SettingsAction.updatePrimary, .toggleUpdateChecks, .openReleases] {
            rig.controller.perform(.settings(action))
        }
        #expect(rig.engine.checks == 0 && rig.opened.isEmpty && rig.engine.automaticallyChecks)
    }

    @Test func aSourceBuildKeepsTodaysAboutPageAndItsUpdateActionsDoNothing() {
        let rig = UpdateRig(withUpdater: false)
        rig.openAbout()
        #expect(rig.settings.systemState.update == nil)
        #expect(rig.settings.keyRows == [.openRepository, .quit])
        rig.controller.perform(.settings(.updatePrimary))
        rig.controller.perform(.settings(.toggleUpdateChecks))
        #expect(rig.engine.checks == 0)
        #expect(rig.engine.automaticallyChecks && rig.settings.systemState.updateChecksAutomatically)
    }

    @Test func theUpdaterArrivingLateGivesAnOpenAboutItsRows() {
        let rig = UpdateRig(withUpdater: false)
        rig.openAbout()
        #expect(rig.settings.keyRows == [.openRepository, .quit])
        rig.controller.updates = rig.model
        #expect(rig.settings.keyRows.count == 5)
        rig.controller.updates = nil
        #expect(rig.settings.keyRows == [.openRepository, .quit])
    }
}

// MARK: - What the views register as targets

@MainActor
@Suite struct UpdateIslandViewTests {
    init() { _ = TestEnv.support }

    private let notch = CGSize(width: 200, height: 37)

    /// `view` hosted live in an island with `ui`, returned once it has published its targets.
    private func host(_ ui: IslandUI, store: SessionStore = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }),
                      ready: (IslandUI) -> Bool) async throws {
        ui.notch = notch
        ui.mode = .expanded
        let size = Metrics.panelSize(notch: notch)
        let root = IslandView(store: store, history: HistoryStore(preview: []), ui: ui).frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await mainActorWait { ready(ui) }
        withExtendedLifetime((window, hosting)) {}
    }

    private func targets(_ ui: IslandUI) -> [IslandTarget] { ui.targets.map(\.target) }

    @Test(arguments: [UpdatePhase.available("0.3.1"), .ready("0.3.1"), .failed(.unreachable)])
    func aNoticeWithAButtonRegistersItAsATarget(phase: UpdatePhase) async throws {
        let ui = IslandUI()
        ui.notices.raise(StatusNotice.appUpdate(for: phase)!)
        try await host(ui) { $0.targets.contains { $0.target == .notice(.update) } }
        #expect(targets(ui).contains(.notice(.update)), "\(phase)")
    }

    @Test(arguments: [UpdatePhase.downloading("0.3.1", fraction: 0.4), .preparing("0.3.1"), .installing("0.3.1")])
    func aNoticeWithNoButtonRegistersNoTarget(phase: UpdatePhase) async throws {
        let ui = IslandUI()
        // The socket notice is the control: it publishes its button in the same pass as the row above it.
        ui.notices.raise(StatusNotice.appUpdate(for: phase)!)
        ui.notices.raise(.eventSocketFailed(reason: "x"))
        try await host(ui) { $0.targets.contains { $0.target == .notice(.retrySocket) } }
        #expect(!targets(ui).contains(.notice(.update)), "\(phase)")
    }

    private func aboutUI(_ state: SettingsMenuDemoState) -> IslandUI {
        let ui = IslandUI()
        ui.settingsOpen = true
        ui.settingsModel = .demo(state)
        return ui
    }

    @Test func aboutRegistersTheThreeUpdateRowsOnlyWithAnUpdater() async throws {
        let withUpdater = aboutUI(.about)
        try await host(withUpdater) { $0.targets.contains { $0.target == .settings(.quit) } }
        let rows = targets(withUpdater)
        for action in [SettingsAction.updatePrimary, .toggleUpdateChecks, .openReleases, .openRepository, .quit] {
            #expect(rows.contains(.settings(action)), "\(action)")
        }
        let source = aboutUI(.aboutSource)
        try await host(source) { $0.targets.contains { $0.target == .settings(.quit) } }
        let sourceRows = targets(source)
        for action in [SettingsAction.updatePrimary, .toggleUpdateChecks, .openReleases] {
            #expect(!sourceRows.contains(.settings(action)), "\(action) on a source build")
        }
        #expect(sourceRows.contains(.settings(.openRepository)))
    }

    @Test(arguments: [SettingsMenuDemoState.aboutUpdateDownloading])
    func theFirstRowIsNotATargetWhileAStepRuns(state: SettingsMenuDemoState) async throws {
        let ui = aboutUI(state)
        try await host(ui) { $0.targets.contains { $0.target == .settings(.quit) } }
        #expect(!targets(ui).contains(.settings(.updatePrimary)))
        #expect(targets(ui).contains(.settings(.toggleUpdateChecks)), "the switch still works while one runs")
    }

    @Test(arguments: [SettingsMenuDemoState.about, .aboutUpdateAvailable, .aboutUpdateReady, .aboutUpdateFailed,
                      .aboutUpdateLong])
    func theFirstRowIsATargetWhereThePhaseOffersAnAction(state: SettingsMenuDemoState) async throws {
        let ui = aboutUI(state)
        try await host(ui) { $0.targets.contains { $0.target == .settings(.quit) } }
        #expect(targets(ui).contains(.settings(.updatePrimary)), "\(state)")
    }
}
