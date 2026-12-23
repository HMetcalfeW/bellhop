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
    var target: IslandTarget? { notice?.button.map { .notice($0.action) } }
    var settings: SettingsModel { controller.settingsModel! }
    /// The keyboard's stops that belong to notices; the empty list adds its own Hooks stop.
    var noticeRows: [IslandTarget] { controller.keyRows().filter { if case .notice = $0 { true } else { false } } }

    /// `withUpdater: false` is a source build. `automatic` is what the engine reports at the start.
    init(withUpdater: Bool = true, automatic: Bool = true, recovery: UpdateRecovery? = nil) {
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
        model = UpdateModel(engine: engine, recovery: recovery)
        if withUpdater { c.updates = model }
    }

    /// Offers an update and waits for the notice to show it.
    func offer(_ version: String = "0.3.1") async throws {
        model.found(version: version, stage: .notDownloaded, reply: replies.reply)
        try await mainActorWait { self.controller.ui.notices.pendingUpdate == self.model.phase.pendingOffer }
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
    @Test func aQuietOfferStaysClosedEvenWhenThereAreNoSessions() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        let target = try #require(rig.target)
        rig.controller.perform(target)
        #expect(rig.replies.answers.isEmpty, "a hidden target cannot be activated")
        #expect(rig.kinds == [.appUpdate])
        #expect(rig.notice?.title == "Bellhop 0.3.1 is available")
        #expect(rig.notice?.button?.label == "Update & Restart")
        #expect(rig.notice?.buttonAccessibilityLabel == "Update Bellhop to 0.3.1 and restart")
        #expect(rig.notice?.detail == "Your sessions keep running while Bellhop restarts.")
        #expect(rig.controller.ui.mode == .collapsed && rig.scheduled == 0)
        #expect(rig.controller.ui.notices.pendingUpdate?.version == "0.3.1")
        #expect(!rig.controller.ui.notices.showsNoticeMark)
        rig.controller.perform(.open)
        #expect(rig.noticeRows == [target])
        #expect(rig.replies.answers.isEmpty)
        #expect(KeyPolicy.jumpTarget(index: 0, order: rig.controller.keyRows()) == nil)
    }

    @Test func theUpdateButtonRunsTheInstallWithoutAnotherTarget() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.open)
        let target = try #require(rig.target)
        rig.controller.ui.hovered = target
        rig.controller.ui.keyHighlighted = true
        rig.controller.perform(target)
        rig.controller.perform(target)
        #expect(rig.replies.answers == [.install])
        #expect(rig.model.phase == .downloading("0.3.1", fraction: nil))
        try await mainActorWait { rig.notice?.button == nil }
        #expect(rig.kinds == [.appUpdate] && rig.noticeRows.isEmpty)
        #expect(rig.controller.ui.hovered == nil && !rig.controller.ui.keyHighlighted)
        rig.model.extracting()
        rig.model.extracted(0.5)
        try await mainActorWait { rig.notice?.title == "Preparing Bellhop 0.3.1…" }
        #expect(rig.notice?.detail == "50%")
        rig.model.readyToInstall(reply: rig.replies.reply)
        rig.controller.perform(target)
        try await mainActorWait { rig.notice?.title == "Installing Bellhop 0.3.1…" }
        #expect(rig.notice?.button == nil && rig.noticeRows.isEmpty)
        #expect(rig.replies.answers == [.install, .install] && rig.engine.checks == 0)
    }

    @Test(arguments: [IslandTarget.notice(.update(.check)), .jump("session")])
    func installClickRequiresCurrentAim(prior: IslandTarget) {
        let install = IslandTarget.notice(.update(.install(UpdateOffer(version: "0.3.1"))))
        var click = ClickInput(shown: .expanded, target: install, clickCount: 1, sinceOpen: 5,
                               sinceTargetChange: 0, highlighted: prior, pointerMoved: false)
        #expect(InteractionPolicy.click(click) == .none)

        click.sinceTargetChange = Motion.targetSettle
        #expect(InteractionPolicy.click(click) == .none, "the visible highlight still shows another target")

        click.highlighted = install
        click.sinceApprovalChange = 0
        #expect(InteractionPolicy.click(click) == .none, "the approval layout just shifted")

        click.sinceApprovalChange = nil
        #expect(InteractionPolicy.click(click) == .perform(install))
        click.clickCount = 2
        #expect(InteractionPolicy.click(click) == .none)
    }

    @Test(arguments: [false, true])
    func aDisplacedInstallClickWaitsForTheOfferToSettle(listScrolled: Bool) async throws {
        let rig = UpdateRig()
        try await rig.offer()
        let install = try #require(rig.target)
        let controller = rig.controller
        var clock: TimeInterval = 100
        var screenPoint = NSPoint(x: -5000, y: -5000)
        controller.uptime = { clock }
        controller.pointerLocation = { screenPoint }
        controller.buildWindow()
        let panel = try #require(controller.islandPanel)
        panel.ordersFront = false
        controller.perform(.open)
        let view = try #require(panel.contentView)
        clock = 105

        let retry = IslandTarget.notice(.update(.check))
        let oldPoint = CGPoint(x: view.bounds.midX, y: 48)
        func targetFrame(_ target: IslandTarget, at point: CGPoint) -> TargetFrame {
            TargetFrame(target: target, rect: CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16))
        }
        controller.ui.targets = [targetFrame(retry, at: oldPoint)]
        let inView = NSPoint(x: oldPoint.x, y: view.isFlipped ? oldPoint.y : view.bounds.height - oldPoint.y)
        screenPoint = panel.convertPoint(toScreen: view.convert(inView, to: nil))
        controller.refreshPointer()
        #expect(controller.ui.hovered == retry)

        let newPoint: CGPoint
        if listScrolled {
            controller.noteScroll()
            newPoint = oldPoint
        } else {
            panel.setFrameOrigin(NSPoint(x: panel.frame.minX + 12, y: panel.frame.minY))
            newPoint = CGPoint(x: oldPoint.x - 12, y: oldPoint.y)
        }
        controller.ui.targets = [targetFrame(install, at: newPoint)]
        controller.refreshPointer()
        #expect(controller.ui.hovered == install)
        func click() {
            controller.click(inWindow: panel.convertPoint(fromScreen: screenPoint), timestamp: clock, clickCount: 1)
        }
        click()
        #expect(rig.replies.answers.isEmpty)

        clock = 106
        click()
        #expect(rig.replies.answers == [.install])
    }

    @Test(arguments: [KeyPolicy.down, KeyPolicy.tab])
    func returnRequiresKeyboardSelectionAndAFreshPress(navigationKey: Int) async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.open)
        let target = try #require(rig.target)
        rig.controller.ui.hovered = target
        #expect(!rig.controller.ui.keyHighlighted)
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(rig.replies.answers.isEmpty)

        rig.controller.ui.hovered = nil
        rig.controller.key(keyCode: navigationKey, characters: nil)
        #expect(rig.controller.ui.hovered == target && rig.controller.ui.keyHighlighted)
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: "\r", isRepeat: true)
        #expect(rig.replies.answers.isEmpty)
        rig.controller.key(keyCode: KeyPolicy.returnKey, characters: "\r")
        #expect(rig.replies.answers == [.install])
    }

    @Test func aStaleButtonDoesNothingBeforeAndAfterAnIdenticalVersionIsRendered() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.controller.perform(.open)
        let stale = try #require(rig.target)
        rig.controller.ui.hovered = stale
        rig.controller.ui.keyHighlighted = true
        rig.model.found(version: "0.3.1", stage: .notDownloaded, reply: rig.replies.reply)
        #expect(rig.target == stale)
        rig.controller.perform(stale)
        #expect(rig.replies.answers.isEmpty)
        try await mainActorWait { rig.target != stale }
        #expect(rig.controller.ui.hovered == nil && !rig.controller.ui.keyHighlighted)
        rig.controller.perform(stale)
        #expect(rig.replies.answers.isEmpty)
        rig.controller.perform(try #require(rig.target))
        #expect(rig.replies.answers == [.install])
    }

    @Test func staleRetryOnlyChecksAndCannotInstallAnUnrenderedOffer() async throws {
        let rig = UpdateRig()
        rig.controller.perform(.open)
        rig.model.perform(.check)
        rig.model.failed(.unreachable) {}
        rig.model.sessionEnded()
        try await mainActorWait { rig.notice?.button?.action == .update(.check) }
        let retry = try #require(rig.target)
        rig.controller.perform(retry)
        #expect(rig.engine.checks == 2)
        rig.model.found(version: "0.3.1", stage: .downloaded, reply: rig.replies.reply)
        #expect(rig.target == retry)
        rig.controller.perform(retry)
        #expect(rig.engine.checks == 2 && rig.replies.answers.isEmpty)
        try await mainActorWait { rig.target != retry }
        rig.controller.perform(retry)
        #expect(rig.replies.answers.isEmpty)
    }

    @Test func anotherNoticeAndItsHighlightStayWhenTheOfferClears() async throws {
        let rig = UpdateRig()
        rig.controller.raiseNotice(.eventSocketFailed(reason: "fixture"), announce: false)
        try await rig.offer()
        rig.controller.ui.hovered = .notice(.retrySocket)
        rig.model.sessionEnded()
        try await mainActorWait { rig.notice == nil }
        #expect(rig.kinds == [.eventSocketFailed])
        #expect(rig.controller.ui.hovered == .notice(.retrySocket))
        try await rig.offer("0.3.2")
        rig.controller.updates = nil
        #expect(rig.kinds == [.eventSocketFailed])
    }

    @Test func settingsAndFinderHideTheNoticeTarget() async throws {
        let rig = UpdateRig()
        try await rig.offer()
        rig.openAbout()
        let target = try #require(rig.target)
        rig.controller.perform(target)
        #expect(rig.replies.answers.isEmpty)
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.find)
        #expect(rig.controller.ui.finderOpen)
        rig.controller.perform(target)
        #expect(rig.replies.answers.isEmpty)
    }

    @Test func aSourceBuildCannotActOnAFabricatedTarget() {
        let rig = UpdateRig(withUpdater: false)
        let offer = UpdateOffer(version: "0.3.1")
        rig.controller.raiseNotice(StatusNotice.appUpdate(for: .available(offer))!, announce: false)
        rig.controller.perform(.open)
        rig.controller.perform(.notice(.update(.install(offer))))
        #expect(rig.engine.checks == 0 && rig.replies.answers.isEmpty)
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
        #expect(rig.settings.keyRows == [.update(.check), .toggleUpdateChecks, .openReleases, .openRepository, .openFeedback, .quit])
    }

    @Test func anOldKeyboardCheckCannotInstallWhileAboutCatchesUp() async throws {
        let rig = UpdateRig()
        rig.openAbout()
        let check = SettingsAction.update(.check)
        rig.settings.highlight(check)
        rig.controller.ui.hovered = .settings(check)
        rig.controller.ui.keyHighlighted = true
        rig.controller.perform(.settings(check))
        #expect(rig.engine.checks == 1)
        rig.model.found(version: "0.3.1", stage: .notDownloaded, reply: rig.replies.reply)
        #expect(rig.settings.keyFocus == check)
        rig.controller.handle(.activate)
        #expect(rig.replies.answers.isEmpty)
        try await mainActorWait { rig.settings.systemState.update == rig.model.phase }
        #expect(rig.settings.keyFocus == nil && rig.controller.ui.hovered == nil && !rig.controller.ui.keyHighlighted)
        let offer = try #require(rig.model.phase.pendingOffer)
        #expect(rig.settings.keyRows.first == .update(.install(offer)))
        rig.controller.perform(.settings(.update(.install(offer))))
        try await mainActorWait { rig.settings.systemState.update == .downloading("0.3.1", fraction: nil) }
        #expect(rig.replies.answers == [.install])
        #expect(rig.settings.keyRows.first == .toggleUpdateChecks)
    }

    @Test func replacingTheUpdaterInvalidatesAnInstallTargetWithTheSameVersion() async throws {
        let rig = UpdateRig()
        rig.openAbout()
        try await rig.offer()
        let old = try #require(rig.settings.keyRows.first)
        let replacement = UpdateModel(engine: FakeUpdateEngine())
        let replacementReplies = ReplyLog()
        replacement.found(version: "0.3.1", stage: .installing, reply: replacementReplies.reply)
        rig.settings.highlight(old)
        rig.controller.ui.hovered = .settings(old)
        rig.controller.updates = replacement
        #expect(rig.settings.keyFocus == nil && rig.controller.ui.hovered == nil)
        rig.controller.perform(.settings(old))
        #expect(rig.replies.answers.isEmpty && replacementReplies.answers.isEmpty)
        let current = try #require(rig.settings.keyRows.first)
        rig.controller.perform(.settings(current))
        #expect(replacementReplies.answers == [.install])
        #expect(replacement.phase == .installing("0.3.1"))
    }

    @Test func theSwitchWritesThroughAndManualChecksStillWork() {
        let rig = UpdateRig()
        rig.openAbout()
        rig.controller.perform(.settings(.toggleUpdateChecks))
        #expect(!rig.engine.automaticallyChecks && !rig.model.automaticChecks)
        #expect(!rig.settings.systemState.updateChecksAutomatically)
        rig.controller.perform(.settings(.update(.check)))
        #expect(rig.engine.checks == 1)
        rig.controller.perform(.settings(.toggleUpdateChecks))
        #expect(rig.engine.automaticallyChecks && rig.model.automaticChecks)
    }

    @Test func releaseNotesAndRepositoryUseTheirConstantURLs() {
        let rig = UpdateRig()
        rig.openAbout()
        rig.controller.perform(.settings(.openReleases))
        rig.controller.perform(.settings(.openRepository))
        #expect(rig.opened == [AboutInfo.releasesURL, AboutInfo.repositoryURL])
    }

    @Test(arguments: [true, false])
    func feedbackOpensTheFixedChooserOnlyFromOpenAbout(withUpdater: Bool) {
        let rig = UpdateRig(withUpdater: withUpdater)
        rig.openAbout()
        #expect(rig.opened.isEmpty)
        rig.controller.perform(.settings(.openFeedback))
        let exact = URL(string: "https://github.com/HMetcalfeW/bellhop/issues/new/choose")!
        #expect(rig.opened == [exact])
        rig.settings.highlight(.openFeedback)
        rig.controller.handle(.activate)
        #expect(rig.opened == [exact, exact])
        rig.controller.perform(.settings(.back))
        rig.controller.perform(.settings(.openFeedback))
        rig.controller.perform(.settings(.openPage(.about)))
        rig.controller.set(.collapsed, opener: .click)
        rig.controller.perform(.settings(.openFeedback))
        #expect(rig.opened == [exact, exact])
    }

    private static let previous = RestoreTarget(version: "0.3.0", build: "3", id: UUID())

    private func recoveryRig(_ fake: RestoreAttempt) async throws -> UpdateRig {
        let target = Self.previous
        let recovery = UpdateRecovery(previous: { target }, save: { _ in false },
                                      restore: { target, _ in await fake.wait(target) })
        let rig = UpdateRig(recovery: recovery)
        rig.openAbout()
        rig.model.refreshRecovery()
        try await mainActorWait { rig.settings.system.restoreTarget == target }
        return rig
    }

    @Test func staleConfirmationCannotRestoreAfterCancelCloseOrSameLookingReplacement() async throws {
        let fake = RestoreAttempt()
        let rig = try await recoveryRig(fake)
        let target = Self.previous
        let request = SettingsAction.requestRestore(target)
        let before = rig.settings.pageHeight
        rig.settings.highlight(request)
        rig.controller.handle(.activate)
        let first = try #require(rig.settings.confirmingRestore)
        #expect(first.target == target)
        #expect(rig.settings.pageHeight > before)
        #expect(rig.settings.keyFocus == nil)
        #expect(rig.settings.keyRows.contains(.confirmRestore(first)))
        rig.controller.handle(.close)
        #expect(rig.settings.route == .about && rig.settings.confirmingRestore == nil)
        #expect(rig.settings.pageHeight == before)

        rig.controller.perform(.settings(request))
        let second = try #require(rig.settings.confirmingRestore)
        #expect(second != first)
        rig.controller.perform(.settings(.confirmRestore(first)))
        #expect(rig.model.recoveryPhase == .available(target))
        rig.controller.set(.collapsed, opener: .click)
        #expect(rig.settings.confirmingRestore == nil)
        rig.controller.perform(.settings(.confirmRestore(second)))

        rig.controller.set(.expanded, opener: .click)
        rig.controller.perform(.settings(.open))
        #expect(rig.settings.route == .root && rig.settings.confirmingRestore == nil)
        rig.controller.perform(.settings(.openPage(.about)))
        rig.controller.perform(.settings(request))
        let third = try #require(rig.settings.confirmingRestore)
        rig.controller.perform(.settings(.confirmRestore(second)))
        #expect(rig.settings.confirmingRestore == third && fake.restored.isEmpty)
        let replacement = UpdateModel(engine: FakeUpdateEngine(), recovery: UpdateRecovery(
            previous: { target }, save: { _ in false }, restore: { target, _ in await fake.wait(target) }))
        replacement.refreshRecovery()
        try await mainActorWait { replacement.recoveryPhase == .available(target) }
        rig.controller.updates = replacement
        #expect(rig.settings.confirmingRestore == nil)
        rig.controller.perform(.settings(.confirmRestore(third)))
        #expect(replacement.recoveryPhase == .available(target) && fake.restored.isEmpty)
    }

    @Test func confirmationRejectsDoubleClicksAndClicksAimedAtTheOldLayout() async throws {
        let rig = try await recoveryRig(RestoreAttempt())
        let clock: TimeInterval = 42
        rig.controller.uptime = { clock }
        rig.controller.perform(.settings(.requestRestore(Self.previous)))
        let question = try #require(rig.settings.confirmingRestore)
        let confirm = IslandTarget.settings(.confirmRestore(question))
        func click(at time: TimeInterval, count: Int = 1) -> ClickAction {
            InteractionPolicy.click(ClickInput(shown: .expanded, target: confirm, clickCount: count, sinceOpen: 5,
                                               sinceSettingsChange: rig.controller.settingsChangeSince(time, for: confirm)))
        }
        #expect(click(at: clock - 0.01) == .none)
        #expect(click(at: clock + Motion.rowClickGuard / 2) == .none)
        #expect(click(at: clock + Motion.rowClickGuard + 0.01, count: 2) == .none)
        #expect(click(at: clock + Motion.rowClickGuard + 0.01) == .perform(confirm))
    }

    @Test func confirmedRestoreSuspendsTheOfferAndWatchUntilFailure() async throws {
        let fake = RestoreAttempt()
        defer { fake.finish() }
        let rig = try await recoveryRig(fake)
        let target = Self.previous
        try await rig.offer("0.3.4")
        let offer = try #require(rig.model.phase.pendingOffer)
        try await mainActorWait { rig.settings.system.update == .available(offer) }
        let request = SettingsAction.requestRestore(target)
        #expect(rig.settings.keyRows.prefix(4) == [.update(.install(offer)), .toggleUpdateChecks, .openReleases, request])
        rig.controller.perform(.settings(request))
        let question = try #require(rig.settings.confirmingRestore)
        let confirm = SettingsAction.confirmRestore(question)
        #expect(rig.settings.keyRows.prefix(5) == [
            .update(.install(offer)), .toggleUpdateChecks, .openReleases, .cancelRestore(question), confirm
        ])
        rig.controller.perform(.settings(confirm))
        rig.controller.perform(.settings(confirm))
        rig.controller.perform(.settings(.update(.install(offer))))
        try await mainActorWait {
            fake.restored == [target] && rig.settings.system.recovery == .restoring(target)
        }
        #expect(rig.replies.answers.isEmpty)
        #expect(!rig.settings.keyRows.contains(request) && !rig.settings.keyRows.contains(.update(.install(offer))))
        #expect(rig.notice == nil && rig.controller.ui.notices.pendingUpdate == nil)

        rig.controller.updateWatch = UpdateWatch(running: BundleVersion(short: "0.3.3", build: "6"),
                                                readDisk: { BundleVersion(short: target.version, build: target.build) })
        rig.controller.checkForUpdate()
        #expect(!rig.kinds.contains(.restartAfterUpdate))
        fake.finish()
        try await mainActorWait { rig.settings.system.recovery == .failed }
        #expect(rig.settings.keyRows.contains(.update(.install(offer))))
        #expect(rig.settings.keyRows.contains(.openReleases))
        #expect(rig.replies.answers.isEmpty)
    }

    @Test func anUnreachableCheckReplacesTheRestoreErrorAndCanBeRetried() async throws {
        let fake = RestoreAttempt()
        defer { fake.finish() }
        let rig = try await recoveryRig(fake)
        let target = Self.previous
        rig.controller.perform(.settings(.requestRestore(target)))
        let question = try #require(rig.settings.confirmingRestore)
        rig.controller.perform(.settings(.confirmRestore(question)))
        try await mainActorWait { fake.restored == [target] }
        fake.finish()
        try await mainActorWait { rig.settings.system.recovery == .failed }

        rig.engine.didCheck = { [unowned model = rig.model!] in model.failed(.unreachable) {} }
        rig.controller.perform(.settings(.update(.check)))
        let unreachable = UpdatePhase.failed(.unreachable)
        try await mainActorWait { rig.settings.system.update == unreachable }
        let state = rig.settings.systemState
        let failure = SystemRows.recoveryUpdateRow(unreachable, state: state)
        #expect(failure.footnote == SystemRows.updateRow(unreachable, automaticChecks: true).footnote)
        try #require(state.recovery != .failed)
        try await mainActorWait { rig.settings.system.restoreTarget == target }

        rig.engine.didCheck = { [unowned model = rig.model!] in model.notFound {} }
        rig.controller.perform(.settings(.update(.check)))
        try await mainActorWait { rig.settings.system.update == .upToDate }
        #expect(rig.engine.checks == 2)
        #expect(rig.settings.system.restoreTarget == target && fake.restored == [target])
    }

    @Test func restoringDisablesLocalQuitEvenForStaleActions() async throws {
        let fake = RestoreAttempt()
        defer { fake.finish() }
        let rig = try await recoveryRig(fake)
        var quits = 0
        rig.controller.quitApp = { quits += 1 }
        let staleQuit = try #require(rig.controller.makeMenu().item(withTitle: "Quit Bellhop"))
        let quitSelector = try #require(staleQuit.action)
        let quitTarget = try #require(staleQuit.target)
        #expect(staleQuit.isEnabled && rig.settings.keyRows.contains(.quit))

        rig.controller.perform(.settings(.requestRestore(Self.previous)))
        let question = try #require(rig.settings.confirmingRestore)
        rig.controller.perform(.settings(.confirmRestore(question)))
        #expect(rig.model.recoveryPhase == .restoring(Self.previous))
        rig.controller.perform(.settings(.quit))
        _ = (quitTarget as AnyObject).perform(quitSelector, with: staleQuit)
        #expect(quits == 0)

        try await mainActorWait { fake.restored == [Self.previous] && rig.settings.system.recovery == .restoring(Self.previous) }
        #expect(!rig.settings.keyRows.contains(.quit))
        let disabledQuit = try #require(rig.controller.makeMenu().item(withTitle: "Quit Bellhop"))
        #expect(!disabledQuit.isEnabled)

        fake.finish()
        try await mainActorWait { rig.settings.system.recovery == .failed }
        #expect(rig.settings.keyRows.contains(.quit))
        let enabledQuit = try #require(rig.controller.makeMenu().item(withTitle: "Quit Bellhop"))
        #expect(enabledQuit.isEnabled)
        rig.controller.perform(.settings(.quit))
        _ = (quitTarget as AnyObject).perform(quitSelector, with: staleQuit)
        #expect(quits == 2)
    }

    @Test func externalReplacementInvalidatesAConfirmationBeforeTheNextPoll() async throws {
        let fake = RestoreAttempt()
        let rig = try await recoveryRig(fake)
        let target = Self.previous
        rig.controller.perform(.settings(.requestRestore(target)))
        let question = try #require(rig.settings.confirmingRestore)
        rig.controller.updateWatch = UpdateWatch(running: BundleVersion(short: "0.3.3", build: "6"),
                                                readDisk: { BundleVersion(short: "0.3.5", build: "8") })
        rig.controller.perform(.settings(.confirmRestore(question)))
        #expect(rig.settings.confirmingRestore == nil && rig.settings.system.restoreTarget == nil)
        #expect(rig.kinds.contains(.restartAfterUpdate))
        #expect(rig.model.recoveryPhase == .available(target) && fake.restored.isEmpty)
    }

    @Test func theBuildAndPageMustHaveAnUpdaterRow() {
        let source = UpdateRig(withUpdater: false)
        source.openAbout()
        #expect(source.settings.keyRows == [.openRepository, .openFeedback, .quit])
        source.controller.perform(.settings(.update(.check)))
        #expect(source.engine.checks == 0)
        let live = UpdateRig()
        live.openAbout()
        live.controller.perform(.settings(.back))
        live.controller.perform(.settings(.update(.check)))
        #expect(live.engine.checks == 0)
    }

    @Test func theUpdaterArrivingLateGivesAnOpenAboutItsRows() {
        let rig = UpdateRig(withUpdater: false)
        rig.openAbout()
        #expect(rig.settings.keyRows == [.openRepository, .openFeedback, .quit])
        rig.controller.updates = rig.model
        #expect(rig.settings.keyRows.count == 6)
        rig.controller.updates = nil
        #expect(rig.settings.keyRows == [.openRepository, .openFeedback, .quit])
    }
}

/// The test acts while restore is suspended and supplies its result without launching a process.
@MainActor
private final class RestoreAttempt {
    private(set) var restored: [RestoreTarget] = []
    private var result: CheckedContinuation<Bool, Never>?

    func wait(_ target: RestoreTarget) async -> Bool {
        restored.append(target)
        return await withCheckedContinuation { result = $0 }
    }

    func finish() {
        result?.resume(returning: false)
        result = nil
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

    @Test(arguments: [UpdatePhase.available(UpdateOffer(version: "0.3.1")), .failed(.unreachable)])
    func aNoticeWithAButtonRegistersItAsATarget(phase: UpdatePhase) async throws {
        let ui = IslandUI()
        ui.notices.raise(StatusNotice.appUpdate(for: phase)!)
        let intent = try #require(phase.intent)
        let target = IslandTarget.notice(.update(intent))
        try await host(ui) { $0.targets.contains { $0.target == target } }
        #expect(targets(ui).contains(target), "\(phase)")
    }

    @Test(arguments: [UpdatePhase.downloading("0.3.1", fraction: 0.4), .preparing("0.3.1"), .installing("0.3.1")])
    func aNoticeWithNoButtonRegistersNoTarget(phase: UpdatePhase) async throws {
        let ui = IslandUI()
        // The socket notice is the control: it publishes its button in the same pass as the row above it.
        ui.notices.raise(StatusNotice.appUpdate(for: phase)!)
        ui.notices.raise(.eventSocketFailed(reason: "x"))
        try await host(ui) { $0.targets.contains { $0.target == .notice(.retrySocket) } }
        #expect(!targets(ui).contains { if case .notice(.update) = $0 { true } else { false } }, "\(phase)")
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
        for action in [SettingsAction.update(.check), .toggleUpdateChecks, .openReleases, .openRepository, .openFeedback, .quit] {
            #expect(rows.contains(.settings(action)), "\(action)")
        }
        let source = aboutUI(.aboutSource)
        try await host(source) { $0.targets.contains { $0.target == .settings(.quit) } }
        let sourceRows = targets(source)
        for action in [SettingsAction.update(.check), .toggleUpdateChecks, .openReleases] {
            #expect(!sourceRows.contains(.settings(action)), "\(action) on a source build")
        }
        #expect(sourceRows.contains(.settings(.openRepository)))
        #expect(sourceRows.contains(.settings(.openFeedback)))
    }

    @Test(arguments: [SettingsMenuDemoState.aboutUpdateDownloading, .aboutUpdateInstalling, .aboutRestoring])
    func theFirstRowIsNotATargetWhileAStepRuns(state: SettingsMenuDemoState) async throws {
        let ui = aboutUI(state)
        try await host(ui) { $0.targets.contains { $0.target == .settings(.openReleases) } }
        #expect(!targets(ui).contains(.settings(.update(.check))))
        #expect(targets(ui).contains(.settings(.toggleUpdateChecks)), "the switch still works while one runs")
        #expect(targets(ui).contains(.settings(.quit)) == (state != .aboutRestoring))
    }

    @Test func onlyVisibleRestoreActionsRegisterTargets() async throws {
        let available = aboutUI(.aboutRestore)
        let previous = try #require(available.settingsModel?.system.restoreTarget)
        let request = IslandTarget.settings(.requestRestore(previous))
        try await host(available) { $0.targets.contains { $0.target == request } }
        #expect(!targets(available).contains { if case .settings(.confirmRestore) = $0 { true } else { false } })

        let failure = aboutUI(.aboutRestoreFailed)
        try await host(failure) { $0.targets.contains { $0.target == .settings(.openReleases) } }
        #expect(!targets(failure).contains {
            if case .settings(let action) = $0 { action.isRestoreAction } else { false }
        })
    }

    @Test(arguments: [SettingsMenuDemoState.aboutRestoreConfirm, .aboutRestoreConfirmLong])
    func confirmationShowsOnlyItsOwnButtonsAndBothFit(state: SettingsMenuDemoState) async throws {
        let ui = aboutUI(state)
        let model = try #require(ui.settingsModel)
        let question = try #require(model.confirmingRestore)
        let confirm = IslandTarget.settings(.confirmRestore(question))
        let cancel = IslandTarget.settings(.cancelRestore(question))
        try await host(ui) { $0.targets.contains { $0.target == confirm } }
        let confirmRect = try #require(ui.targets.first { $0.target == confirm }?.rect)
        let cancelRect = try #require(ui.targets.first { $0.target == cancel }?.rect)
        let viewport = try #require(ui.scrollRegions[.subMode])
        #expect(viewport.contains(confirmRect) && viewport.contains(cancelRect))
        #expect(cancelRect.maxX < confirmRect.minX)
        #expect(!targets(ui).contains { if case .settings(.requestRestore) = $0 { true } else { false } })
        if state == .aboutRestoreConfirmLong {
            #expect(question.target.version.utf8.count == 64 && question.target.build.utf8.count == 32)
            #expect(question.target.version == model.system.version)
        }
    }

    @Test(arguments: [SettingsMenuDemoState.about, .aboutUpdateAvailable, .aboutUpdateFailed,
                      .aboutUpdateLong])
    func theFirstRowIsATargetWhereThePhaseOffersAnAction(state: SettingsMenuDemoState) async throws {
        let ui = aboutUI(state)
        try await host(ui) { $0.targets.contains { $0.target == .settings(.quit) } }
        let intent = try #require(ui.settingsModel?.systemState.update?.intent)
        #expect(targets(ui).contains(.settings(.update(intent))), "\(state)")
    }
}
