import AppKit
import SwiftUI
import Testing
@testable import Bellhop

@MainActor @Suite struct PhoneUpgradeViewTests {
    init() { _ = TestEnv.support }

    private final class Targets {
        var frames: [TargetFrame] = []

        func frame(_ action: PhoneSettingsAction) -> CGRect? {
            frames.first { $0.target == .settings(.phone(action)) }?.rect
        }
    }

    @ViewBuilder
    private func page(_ model: SettingsModel) -> some View {
        if model.route == .phone || model.route == .phoneAlertSettings {
            PhoneSettingsPage(model: model, ui: IslandUI())
        } else {
            PhonePairingPage(model: model, ui: IslandUI())
        }
    }

    private func targets(_ state: PhoneSettingsDemoState, waitingFor action: PhoneSettingsAction) async throws -> Targets {
        try await targets(state.makeModel(), waitingFor: action)
    }

    private func targets(_ model: SettingsModel, waitingFor action: PhoneSettingsAction) async throws -> Targets {
        let probe = Targets()
        let view = page(model)
            .environment(\.bellhopSnapshot, true)
            .frame(width: Metrics.expandedWidth, height: model.pageHeight, alignment: .top)
            .coordinateSpace(name: IslandSpace.name)
            .onPreferenceChange(TargetFramesKey.self) { probe.frames = $0 }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: model.pageHeight)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { probe.frame(action) != nil }
        withExtendedLifetime((host, window)) {}
        return probe
    }

    @Test(arguments: [PhoneSettingsDemoState.configured, .upgradeResume])
    func theUpgradeIsAboveTheExistingNtfyActions(state: PhoneSettingsDemoState) async throws {
        let probe = try await targets(state, waitingFor: .subscription)
        let upgrade = try #require(probe.frame(.upgradeCompanion))
        let pause = try #require(probe.frame(.togglePaused))
        #expect(upgrade.maxY < pause.minY)
        #expect((probe.frame(.cancelUpgrade) != nil) == (state == .upgradeResume))
        #expect(probe.frame(.toggleExternalAlerts) != nil)
        #expect(probe.frame(.alertSettings) == nil)
    }

    @Test(arguments: [false, true])
    func pendingUpgradeCopyStaysInsideTheCard(paused: Bool) throws {
        let phone = PhoneSettingsModel(previewUpgradeStatus: .practiceFailed)
        let legacy = paused ? PhoneSettingsDemoState.paused : .configured
        phone.notifications = legacy.makeModel().phone.notifications
        let model = SettingsModel.demo(route: .phone, phone: phone)
        let view = page(model)
            .frame(width: Metrics.expandedWidth, height: model.pageHeight, alignment: .top)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let shot = Shot(try #require(renderer.cgImage), scale: 2)

        let textX = SettingsGrid.marginEdge
        let textWidth = Metrics.expandedWidth / 2
        let cardTop = SettingsMetrics.pageInset
        let cardBottom = cardTop + 52
        let above = CGRect(x: textX, y: 0, width: textWidth, height: cardTop)
        let below = CGRect(x: textX, y: cardBottom, width: textWidth, height: 8)
        let lowerHalf = CGRect(x: textX, y: cardTop + 26, width: textWidth, height: 26)
        #expect(shot.brightest(in: lowerHalf) > 100)
        #expect(shot.brightest(in: above) < 64)
        #expect(shot.brightest(in: below) < 64)
    }

    @Test func pausedAndDisconnectingPairingsHaveNoUpgradeTarget() async throws {
        let paused = try await targets(.paused, waitingFor: .togglePaused)
        let disconnect = try await targets(.disconnect, waitingFor: .cancelDisconnect)
        #expect(paused.frame(.upgradeCompanion) == nil)
        #expect(disconnect.frame(.upgradeCompanion) == nil)
    }

    @Test func upgradeInstallAndPracticeOfferAnExplicitCancel() async throws {
        let install = try await targets(.upgradeInstall, waitingFor: .cancelPairing)
        #expect(install.frame(.startCompanionPairing) != nil)
        #expect(install.frame(.setup) == nil)
        let practicing = try await targets(.upgradePracticing, waitingFor: .cancelPairing)
        #expect(practicing.frame(.practiceUpgrade) == nil)
        let failed = try await targets(.upgradeRetry, waitingFor: .cancelPairing)
        #expect(failed.frame(.practiceUpgrade) != nil)
        let ready = try await targets(.upgradeReady, waitingFor: .continueCompanion)
        #expect(ready.frame(.cancelPairing) == nil)
    }

    @Test func companionOpensAlertSettingsBelowPause() async throws {
        let probe = try await targets(.companionReady, waitingFor: .alertSettings)
        let pause = try #require(probe.frame(.togglePaused))
        let alertSettings = try #require(probe.frame(.alertSettings))
        #expect(pause.midY < alertSettings.midY)
        #expect(SettingsAction.phone(.alertSettings).hasChevron)
        #expect(probe.frame(.toggleAway) == nil)
    }

    @Test func companionAlertSettingsHasFiltersAndOmitsDeviceActions() async throws {
        let model = PhoneSettingsDemoState.companionAlertSettings.makeModel()
        let probe = try await targets(model, waitingFor: .toggleExternalAlerts)
        for action in [PhoneSettingsAction.toggleAway, .decreaseAway, .increaseAway] {
            #expect(probe.frame(action) != nil)
        }
        for listing in model.phone.alertRows {
            #expect((probe.frame(.moments(listing.id)) != nil) == listing.isAvailable)
            #expect(probe.frame(.toggleCompanionApproval(listing.id)) == nil)
        }
        for action in [PhoneSettingsAction.togglePaused, .subscription, .sendTest, .askRepairCompanion, .askDisconnect] {
            #expect(probe.frame(action) == nil)
        }
    }

    @Test func companionAlertSettingsTargetIsDisabledWhileDisconnectingOrSavingPause() async throws {
        let confirming = PhoneSettingsDemoState.companionReady.makeModel()
        confirming.perform(.phone(.askDisconnect))
        let disconnect = try await targets(confirming, waitingFor: .cancelDisconnect)
        #expect(disconnect.frame(.alertSettings) == nil)

        let pending = PhoneSettingsDemoState.companionReady.makeModel()
        pending.perform(.phone(.togglePaused))
        #expect(pending.phone.pendingStop == .pause)
        let retry = try await targets(pending, waitingFor: .retryPause)
        #expect(retry.frame(.alertSettings) == nil)
    }

    @Test(arguments: [
        PhoneSettingsDemoState.upgradeInstall, .upgradeResume, .upgradePracticing, .upgradeRetry, .upgradeReady,
        .companionReady, .companionAlertSettings,
    ])
    func upgradePagesFitInTheIsland(state: PhoneSettingsDemoState) {
        let model = state.makeModel()
        let host = NSHostingView(rootView: page(model)
            .frame(width: Metrics.expandedWidth)
            .environment(\.bellhopSnapshot, true))
        #expect(host.fittingSize.height + SettingsMetrics.pageFoot <= model.pageHeight)
    }
}
