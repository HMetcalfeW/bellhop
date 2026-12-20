import AppKit
import CryptoKit
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

@MainActor @Suite struct PhoneSettingsModelTests {
    private enum TestFailure: Error { case unavailable }

    private final class Secret: SecretStore {
        var data: Data?
        var failSave = false
        var failDelete = false
        var failLoad = false
        var loadCount = 0
        var saveCount = 0

        func load() throws -> Data? {
            loadCount += 1
            if failLoad { throw TestFailure.unavailable }
            return data
        }

        func save(_ data: Data) throws {
            saveCount += 1
            if failSave { throw TestFailure.unavailable }
            self.data = data
        }

        func delete() throws {
            if failDelete { throw TestFailure.unavailable }
            data = nil
        }
    }

    private struct Presence: PresenceSource {
        let away: Bool
        func isAway(threshold: TimeInterval) -> Bool { away }
    }

    private struct Clock: RelayClock {
        var now: Date { Date(timeIntervalSince1970: 0) }
        var uptime: TimeInterval { 0 }
    }

    private final class Transport: AlertTransport {
        var succeeds: Bool
        private(set) var messages: [String] = []
        init(succeeds: Bool) { self.succeeds = succeeds }
        func publish(topic: String, json: [String: Any]) async throws {
            if let message = json["message"] as? String { messages.append(message) }
            if !succeeds { throw TestFailure.unavailable }
        }
        func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private final class Preview: SoundPreviewing {
        func preview(_ choice: SoundChoice, as moment: SoundMoment) {}
        func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
        func stopPreview() {}
    }

    @MainActor private final class Rig {
        let secret: Secret
        let phone: PhoneSettingsModel
        let notifications: PhoneNotifications
        let transport: Transport
        let model: SettingsModel
        var effects: [SettingsEffect] { effectLog.values }
        var copied: [String] { copies.values }
        var pairingStarts: Int { pairingTransportCalls.values.count }
        var pairingServers: [String] { pairingTransportCalls.values }
        var relayReads: Int { relayInputs.values.count }
        var copySucceeds: Bool {
            get { copies.succeeds }
            set { copies.succeeds = newValue }
        }

        private final class Log<Element> {
            var values: [Element] = []
            var succeeds = true
        }
        private let effectLog = Log<SettingsEffect>()
        private let copies = Log<String>()
        private let pairingTransportCalls = Log<String>()
        private let relayInputs = Log<String?>()

        init(paired: Bool = false, sends: Bool = true, failLoad: Bool = false, away: Bool = false,
             storedConfig: RelayConfig? = nil,
             previewCompanionStatus: CompanionStatus? = nil,
             previewSetup: PhonePairing.State? = nil, previewAwaitingPhone: Bool = false,
             secret: Secret = Secret(), notifications: PhoneNotifications? = nil,
             copiedRelay: String? = "https://relay.example",
             roster: [AgentDescriptor] = AgentDescriptor.all) throws {
            self.secret = secret
            if let storedConfig {
                secret.data = try StrictJSON.encode(storedConfig)
            } else if paired {
                secret.data = try StrictJSON.encode(RelayConfig(secret: Data(repeating: 5, count: 32)))
            }
            secret.failLoad = failLoad
            let pairing = PhonePairing(clock: Clock(), randomBytes: { Data(repeating: 6, count: 32) },
                                       makeTransport: { [pairingTransportCalls] server, _ in
                pairingTransportCalls.values.append(server.absoluteString)
                throw TestFailure.unavailable
            })
            phone = PhoneSettingsModel(roster: roster, pairing: pairing, previewSetup: previewSetup,
                                       previewCompanionStatus: previewCompanionStatus,
                                       previewAwaitingPhone: previewAwaitingPhone, readRelay: { [relayInputs] in
                relayInputs.values.append(copiedRelay)
                return copiedRelay
            }, copy: { [copies] topic in
                copies.values.append(topic)
                return copies.succeeds
            })
            transport = Transport(succeeds: sends)
            self.notifications = notifications ?? PhoneNotifications(secrets: secret, presence: Presence(away: away),
                                                                clock: Clock(), makeTransport: { [transport] _, _ in transport })
            let dir = soundTempDir()
            model = SettingsModel(
                store: SoundSettingsStore(file: dir.appendingPathComponent("settings.json"), legacySound: { nil }),
                tones: SoundLibrary(roots: []), player: Preview(),
                search: MusicPreviewSearch(fetch: { _ in throw TestFailure.unavailable }),
                libraries: [], phone: phone, effect: { [effectLog] in effectLog.values.append($0) })
            model.phoneNotifications = self.notifications
            model.perform(.open)
            model.perform(.openPage(.phone))
        }

        func act(_ action: PhoneSettingsAction) { model.perform(.phone(action)) }
        func startManual() {
            act(.setup)
        }
    }

    @Test func anAutomaticFailureReplacesThePairingReloadHint() async throws {
        let rig = try Rig(sends: false, away: true)
        rig.startManual()
        rig.secret.failLoad = true
        rig.act(.confirmPairing)
        rig.secret.failLoad = false
        rig.act(.reload)
        #expect(rig.phone.deliveryStatus?.text.contains("Pairing loaded") == true)

        var session = AgentSession(id: "fixture-session", at: Clock().now)
        session.agent = "claude"
        session.phase = .attention
        let task = try #require(rig.notifications.transition(session, from: .working))
        _ = await task.value
        #expect(rig.phone.deliveryStatus?.isError == true)
        #expect(rig.phone.deliveryStatus?.text.contains("couldn’t reach ntfy") == true)
    }

    @Test func setupRequiresExplicitEnableAndTearsDownOnBackAndClose() throws {
        let rig = try Rig()
        #expect(rig.phone.rootValue == "Set up")
        #expect(rig.model.keyRows == [.phone(.connectCompanion), .phone(.setup)])
        rig.act(.confirmPairing)
        #expect(rig.secret.data == nil)
        rig.act(.setup)
        #expect(rig.model.route == .phonePairing)
        #expect(rig.model.keyRows == [.phone(.copyTopic), .phone(.confirmPairing), .phone(.cancelPairing)])
        #expect(rig.pairingStarts == 0)
        guard case .manual(let setup) = rig.phone.setupState else {
            Issue.record("Expected manual subscription details")
            return
        }
        rig.act(.copyTopic)
        #expect(rig.copied == [setup.topic] && rig.phone.copiedTopic)
        #expect(rig.secret.data == nil)
        rig.model.perform(.back)
        #expect(rig.phone.setupState == .idle && rig.model.route == .phone)
        #expect(!rig.phone.copiedTopic)
        #expect(rig.effects.suffix(2) == [.protectPhonePairing(true), .protectPhonePairing(false)])
        rig.startManual()
        rig.model.islandClosed()
        #expect(rig.phone.setupState == .idle && rig.model.route == .phone)
        rig.act(.confirmPairing)
        #expect(rig.secret.data == nil)
        #expect(rig.effects.last == .protectPhonePairing(false))
    }

    @Test func failedSaveKeepsTheSameManualSubscriptionForARetryAndDetailsDoNotRotateIt() async throws {
        let rig = try Rig()
        rig.startManual()
        guard case .manual(let expected) = rig.phone.setupState else {
            Issue.record("Expected manual subscription details")
            return
        }
        rig.copySucceeds = false
        rig.act(.copyTopic)
        #expect(!rig.phone.copiedTopic && rig.phone.notice?.isError == true)
        rig.secret.failSave = true
        rig.act(.confirmPairing)
        await rig.model.settled()
        #expect(rig.transport.messages.isEmpty)
        #expect(rig.secret.data == nil)
        #expect(rig.phone.setupState == .manual(expected) && rig.phone.notice?.isError == true)
        #expect(rig.phone.notice?.text.contains(expected.topic) == false)
        rig.secret.failSave = false
        rig.act(.confirmPairing)
        #expect(rig.model.route == .phone && rig.phone.rootValue == "On")
        #expect(rig.model.pageHeight == SettingsLayout.full)
        #expect(rig.phone.subscription == expected)
        rig.act(.subscription)
        #expect(rig.model.route == .phoneSubscription)
        #expect(rig.model.keyRows == [.phone(.copyTopic)])
        let saved = try #require(rig.secret.data)
        rig.copySucceeds = true
        rig.act(.copyTopic)
        #expect(rig.copied.last == expected.topic && rig.phone.copiedTopic)
        rig.model.perform(.back)
        #expect(rig.secret.data == saved && !rig.phone.copiedTopic)
        await rig.model.settled()
        #expect(rig.transport.messages == ["Bellhop test notification"])
    }

    @Test(arguments: [false, true])
    func unverifiableSaveLeavesSetupAndReloadUsesTheStoredPairingWithoutSending(replaced: Bool) async throws {
        let rig = try Rig(sends: false)
        rig.startManual()
        guard case .manual(let original) = rig.phone.setupState else {
            Issue.record("Expected manual subscription details")
            return
        }
        rig.secret.failLoad = true
        rig.act(.confirmPairing)
        await rig.model.settled()
        #expect(rig.model.route == .phone && rig.phone.deliveryStatus?.text.contains("Pairing was saved") == true)
        #expect(rig.model.keyRows == [.phone(.askDisconnect), .phone(.reload)])
        #expect(rig.secret.data != nil && rig.secret.saveCount == 1)
        #expect(rig.transport.messages.isEmpty)

        rig.act(.cancelPairing)
        rig.model.islandClosed()
        rig.model.perform(.open)
        rig.model.perform(.back)
        rig.model.perform(.openPage(.phone))
        #expect(rig.phone.deliveryStatus?.text.contains("after restart") == true)
        if replaced {
            let other = RelayConfig(secret: Data(repeating: 10, count: 32))
            rig.secret.data = try StrictJSON.encode(other)
        }
        rig.secret.failLoad = false
        rig.act(.reload)
        await rig.model.settled()
        #expect(rig.secret.saveCount == 1)
        #expect(rig.transport.messages.isEmpty)
        #expect(rig.phone.subscription != nil && (rig.phone.subscription == original) == !replaced)
        #expect(rig.model.route == .phone && rig.phone.rootValue == "On")
        #expect(rig.phone.deliveryStatus?.text.contains("Send a test alert") == true)
        rig.act(.sendTest)
        await rig.model.settled()
        #expect(rig.transport.messages == ["Bellhop test notification"])
        #expect(rig.phone.testResult == .failed)
    }

    @Test(arguments: [false, true])
    func savedPairingCanBeExplicitlyDisconnectedEvenWhenReadbackIsUnavailable(failedDisconnect: Bool) async throws {
        let rig = try Rig()
        rig.startManual()
        rig.secret.failLoad = true
        rig.act(.confirmPairing)
        rig.secret.failDelete = failedDisconnect
        rig.act(.askDisconnect)
        rig.act(.confirmDisconnect)
        #expect(rig.phone.pendingStop == .disconnect)
        #expect(rig.phone.deliveryStatus?.text.contains("Couldn’t verify disconnect") == true)
        #expect((rig.secret.data != nil) == failedDisconnect)
        await rig.model.settled()
        #expect(rig.transport.messages.isEmpty)

        let relaunched = try Rig(secret: rig.secret)
        #expect(relaunched.phone.rootValue == (failedDisconnect ? "On" : "Set up"))
        await relaunched.model.settled()
        #expect(relaunched.transport.messages.isEmpty)

        rig.secret.failDelete = false
        rig.act(.confirmDisconnect)
        #expect(rig.secret.data == nil && rig.phone.pendingStop == nil)
        #expect(rig.phone.rootValue == "Set up")
    }

    @Test func awayControlsAndMomentsPersistIndependentlyOfPause() throws {
        let rig = try Rig(paired: true)
        #expect(rig.phone.preferences?.onlyWhenAway == true && rig.phone.preferences?.awayMinutes == 3)
        rig.act(.decreaseAway)
        rig.act(.decreaseAway)
        rig.act(.decreaseAway)
        #expect(rig.phone.preferences?.awayMinutes == 1)
        #expect(!rig.model.keyRows.contains(.phone(.decreaseAway)))
        rig.act(.increaseAway)
        rig.act(.toggleAway)
        #expect(rig.phone.preferences?.onlyWhenAway == false)
        #expect(!rig.model.keyRows.contains(.phone(.increaseAway)))
        rig.act(.increaseAway)
        #expect(rig.phone.preferences?.awayMinutes == 2)
        rig.act(.moments(.claude))
        #expect(rig.model.keyRows == SoundMoment.allCases.map { .phone(.toggleMoment(.claude, $0)) })
        rig.act(.toggleMoment(.claude, .finished))
        rig.act(.toggleMoment(.codex, .finished))
        let prefs = try #require(rig.phone.preferences)
        #expect(rig.phone.summary(for: .claude, preferences: prefs) == "Needs you, Error")
        #expect(rig.phone.summary(for: .codex, preferences: prefs) == "All alerts")
        rig.model.perform(.back)
        rig.act(.togglePaused)
        #expect(rig.phone.rootValue == "Paused")
        #expect(!rig.model.keyRows.contains(.phone(.sendTest)))
        rig.act(.sendTest)
        #expect(rig.phone.testResult == nil)
        rig.act(.togglePaused)
        #expect(rig.phone.rootValue == "On")
        #expect(rig.phone.preferences?.alertEnabled(bucket: "claude", moment: .finished) == false)
    }

    @Test func differentEnabledMomentsHaveDifferentSummariesEvenWithEqualCounts() throws {
        let phone = PhoneSettingsDemoState.equalCounts.makeModel().phone
        let preferences = try #require(phone.preferences)
        #expect(phone.summary(for: .claude, preferences: preferences) == "Needs you, Error")
        #expect(phone.summary(for: .codex, preferences: preferences) == "Needs you, Finished")
    }

    @Test func aSingleEnabledMomentUsesItsNameAndNoEnabledMomentsReadOff() throws {
        let rig = try Rig(paired: true)
        rig.act(.moments(.codex))
        rig.act(.toggleMoment(.codex, .attention))
        rig.act(.toggleMoment(.codex, .finished))
        let single = try #require(rig.phone.preferences)
        #expect(rig.phone.summary(for: .codex, preferences: single) == "Error")
        rig.act(.toggleMoment(.codex, .error))
        let off = try #require(rig.phone.preferences)
        #expect(rig.phone.summary(for: .codex, preferences: off) == "Off")
        #expect(rig.phone.summary(for: .claude, preferences: off) == "All alerts")
    }

    private static func future(phoneAlerts: AgentDescriptor.Support) -> AgentDescriptor {
        var support = AgentDescriptor.claude.support
        support[.phoneAlerts] = phoneAlerts
        return AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future Agent", shortName: "Future",
                               processModel: .ownProcess, approvalTiming: nil, support: support)
    }

    private static let notOffered = "Not offered for Antigravity yet"

    @Test func everyKnownAgentIsARowAndOnlyAntigravityIsDimmed() throws {
        let rig = try Rig(paired: true)
        let rows = rig.phone.alertRows
        #expect(rows.map(\.id) == [.claude, .codex, .agy])
        #expect(rows.map(\.unavailable) == [nil, nil, Self.notOffered])
        #expect(rig.phone.label(.agy) == "Antigravity" && rig.phone.label(AgentID(rawValue: "other")) == "other")
        let preferences = try #require(rig.phone.preferences)
        #expect(rig.phone.summary(for: .claude, preferences: preferences) == "All alerts")
        #expect(rig.phone.summary(for: .codex, preferences: preferences) == "All alerts")
    }

    @Test func togglingAClaudeMomentStillWritesTheRecord() throws {
        let rig = try Rig(paired: true)
        let before = try #require(rig.secret.data)
        rig.act(.moments(.claude))
        rig.act(.toggleMoment(.claude, .finished))
        #expect(rig.secret.data != before)
        #expect(rig.phone.preferences?.alertEnabled(bucket: "claude", moment: .finished) == false)
    }

    @Test func aDimmedAgentIsNeitherAKeyNorARouteNorAWrite() throws {
        let rig = try Rig(paired: true)
        #expect(!rig.phone.keyActions(for: .phone).contains(.moments(.agy)))
        #expect(rig.phone.keyActions(for: .phone).contains(.moments(.claude)))
        #expect(!rig.model.keyRows.contains(.phone(.moments(.agy))))
        rig.act(.moments(.agy))
        #expect(rig.model.route == .phone)
        #expect(rig.phone.keyActions(for: .phoneAlerts(.agy)).isEmpty)

        let stored = try #require(rig.secret.data)
        let saves = rig.secret.saveCount
        rig.act(.toggleMoment(.agy, .finished))
        rig.phone.updatePreference(.toggleMoment(.agy, .attention))
        #expect(rig.secret.data == stored, "the stored record is byte-identical")
        #expect(rig.secret.saveCount == saves)
        #expect(rig.phone.notice == nil)
    }

    @Test func aNewAgentThatDeclaresPhoneAlertsIsALiveRowThatStartsOff() throws {
        let rig = try Rig(paired: true, roster: AgentDescriptor.all + [Self.future(phoneAlerts: .native)])
        let future = AgentID(rawValue: "future")
        let row = try #require(rig.phone.alertRows.first { $0.id == future })
        #expect(row.isAvailable)
        #expect(rig.phone.label(future) == "Future")
        let preferences = try #require(rig.phone.preferences)
        #expect(rig.phone.summary(for: future, preferences: preferences) == "Off")
        #expect(rig.phone.summary(for: .claude, preferences: preferences) == "All alerts")
        #expect(rig.model.keyRows.contains(.phone(.moments(future))))
        rig.act(.moments(future))
        #expect(rig.model.route == .phoneAlerts(future))
        #expect(rig.model.pageHeight == SettingsLayout.compact)
    }

    @Test func aNewAgentWithoutPhoneAlertsIsDimmedWithItsReason() throws {
        let reason = "not offered for Future yet"
        let rig = try Rig(paired: true, roster: AgentDescriptor.all + [Self.future(phoneAlerts: .unsupported(reason))])
        let future = AgentID(rawValue: "future")
        let row = try #require(rig.phone.alertRows.first { $0.id == future })
        #expect(row.unavailable == "Not offered for Future yet")
        #expect(!rig.model.keyRows.contains(.phone(.moments(future))))
        let stored = try #require(rig.secret.data)
        rig.act(.toggleMoment(future, .finished))
        #expect(rig.secret.data == stored)
    }

    @Test func thePagePutsOneTargetOnEachLiveAgentRowAndNoneOnTheDimmedOne() async throws {
        final class Probe { var targets: [TargetFrame] = [] }
        let rig = try Rig(paired: true)
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        let probe = Probe()
        let size = CGSize(width: Metrics.expandedWidth, height: 700)
        let view = PhoneSettingsPage(model: rig.model, ui: ui)
            .frame(width: size.width, height: size.height, alignment: .top)
            .coordinateSpace(name: IslandSpace.name)
            .environment(\.bellhopSnapshot, true)
            .environment(\.colorScheme, .dark)
            .onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // The last button on the page registers last, so its target means the rows above it have.
        try await mainActorWait { probe.targets.contains { $0.target == .settings(.phone(.askDisconnect)) } }
        withExtendedLifetime((window, host)) {}

        func count(_ action: PhoneSettingsAction) -> Int { probe.targets.filter { $0.target == .settings(.phone(action)) }.count }
        #expect(count(.moments(.claude)) == 1)
        #expect(count(.moments(.codex)) == 1)
        #expect(count(.moments(.agy)) == 0)
        let agentTargets = probe.targets.filter {
            switch $0.target {
            case .settings(.phone(.moments)), .settings(.phone(.toggleMoment)): true
            default: false
            }
        }
        #expect(agentTargets.count == 2, "no target names the dimmed agent in any form")
    }

    @Test func theConfiguredPageIsTallerThanThePanelSoItsHeightIsClampedAndItScrolls() throws {
        let content = SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count)
        #expect(content == 544, "504 for two agents and one more row of 40")
        #expect(content > SettingsLayout.full)
        #expect(SettingsLayout.height(for: .phone, phoneConfigured: true) == SettingsLayout.full)
        #expect(SettingsLayout.height(for: .phone, phoneConfigured: true, phoneAgentRows: 2) == SettingsLayout.full)
        #expect(SettingsLayout.height(for: .phone, phoneConfigured: true, phoneAgentRows: 1) < SettingsLayout.full,
                "a short roster still gets a shorter page")
        #expect(SettingsLayout.height(for: .phone) == SettingsLayout.compact)
        let rig = try Rig(paired: true)
        #expect(rig.model.pageHeight == SettingsLayout.full)
    }

    @Test func eachAgentRowAddsOneRowOfHeight() {
        #expect(SettingsLayout.phoneConfigured(agentRows: 3) - SettingsLayout.phoneConfigured(agentRows: 2)
                == SettingsMetrics.playRowHeight)
        #expect(SettingsLayout.phoneConfigured(agentRows: 2) == SettingsLayout.full + SettingsMetrics.pageFoot)
    }

    @Test func withoutPairingThePageOffersBothSetupPaths() throws {
        let rig = try Rig()
        #expect(rig.phone.preferences == nil)
        #expect(rig.model.keyRows == [.phone(.connectCompanion), .phone(.setup)])
    }

    @Test func companionInstallDoesNotStartPairingUntilTheUserContinues() throws {
        let rig = try Rig()
        rig.model.islandClosed()
        rig.act(.connectCompanion)
        #expect(rig.model.isShown && rig.model.route == .phoneInstall)
        #expect(PhonePairing.companionURL.absoluteString == "https://hmetcalfew.github.io/bellhop/remote/app/")
        #expect(rig.pairingStarts == 0 && rig.phone.setupState == .idle)
        #expect(!rig.effects.contains(.protectPhonePairing(true)) && rig.relayReads == 0)
        rig.act(.confirmPairing)
        #expect(rig.secret.data == nil && rig.pairingStarts == 0)
        rig.act(.startCompanionPairing)
        #expect(rig.model.route == .phonePairing && rig.phone.pairingCompanion)
        #expect(rig.pairingStarts == 1 && rig.effects.contains(.protectPhonePairing(true)))
        #expect(rig.model.keyRows == [.phone(.restart), .phone(.cancelPairing)])
        rig.act(.manual)
        #expect(rig.phone.setupState == .failed(.unavailable))
        rig.act(.restart)
        #expect(rig.pairingServers == ["https://relay.example", "https://relay.example"])
        #expect(rig.relayReads == 1 && rig.phone.pairingCompanion)
        rig.model.perform(.back)
        #expect(rig.model.route == .phoneInstall && rig.phone.setupState == .idle)
        #expect(rig.effects.last == .protectPhonePairing(false))
        rig.act(.setup)
        #expect(rig.model.route == .phonePairing && !rig.phone.pairingCompanion)
    }

    @Test(arguments: [false, true])
    func sleepingLeavesThePairingPageAndRequiresAnExplicitRelayPasteToResume(upgrading: Bool) throws {
        let rig = try Rig(paired: upgrading)
        let saved = rig.secret.data
        let start: PhoneSettingsAction = upgrading ? .upgradeCompanion : .connectCompanion
        rig.act(start)
        rig.act(.startCompanionPairing)
        #expect(rig.model.route == .phonePairing && rig.pairingStarts == 1)

        rig.model.phonePairingWillSleep()
        #expect(rig.model.route == .phone && rig.phone.setupState == .idle)
        #expect(!rig.phone.pairingCompanion && !rig.phone.upgradingCompanion)
        #expect(rig.secret.data == saved)
        rig.act(.restart)
        rig.act(start)
        #expect(rig.model.route == .phoneInstall && rig.relayReads == 1 && rig.pairingStarts == 1)
        rig.act(.startCompanionPairing)
        #expect(rig.relayReads == 2 && rig.pairingStarts == 2)
    }

    @Test(arguments: [false, true])
    func rejectingTheDefaultRelayKeepsTheInstallPageAndSavedState(upgrading: Bool) throws {
        let rig = try Rig(paired: upgrading, copiedRelay: "https://NTFY.SH.:443/path/")
        let original = rig.secret.data
        rig.act(upgrading ? .upgradeCompanion : .connectCompanion)
        rig.act(.startCompanionPairing)

        #expect(rig.model.route == .phoneInstall && rig.phone.notice?.isError == true)
        #expect(rig.relayReads == 1 && rig.pairingStarts == 0)
        #expect(rig.secret.data == original && rig.secret.saveCount == 0)
    }

    @Test(arguments: [false, true])
    func legacyUpgradeUsesTheProtectedSetupAndRetainsItsSourceForRetry(hasPhoneKey: Bool) throws {
        let phoneKey = hasPhoneKey ? P256.Signing.PrivateKey().publicKey.x963Representation : nil
        let config = RelayConfig(secret: Data(repeating: 5, count: 32), phoneKey: phoneKey)
        let rig = try Rig(storedConfig: config)
        rig.act(.toggleExternalAlerts)
        let effects = rig.effects
        let subscription = try #require(rig.phone.subscription)
        let saved = try #require(rig.secret.data)

        #expect(rig.phone.canUpgradeCompanion)
        #expect(rig.model.keyRows.first == .phone(.upgradeCompanion))
        #expect(rig.model.pageHeight == SettingsLayout.full)
        rig.act(.startCompanionPairing)
        #expect(rig.pairingStarts == 0 && rig.model.route == .phone)

        rig.act(.upgradeCompanion)
        #expect(rig.model.route == .phoneInstall && rig.phone.upgradingCompanion)
        #expect(rig.model.keyRows == [.phone(.startCompanionPairing), .phone(.cancelPairing)])
        #expect(rig.pairingStarts == 0 && rig.effects == effects)
        rig.act(.setup)
        #expect(rig.model.route == .phoneInstall)

        rig.act(.startCompanionPairing)
        #expect(rig.model.route == .phonePairing && rig.phone.pairingCompanion)
        #expect(rig.pairingStarts == 1 && rig.effects.contains(.protectPhonePairing(true)))
        #expect(rig.model.keyRows == [.phone(.restart), .phone(.cancelPairing)])
        rig.act(.manual)
        #expect(rig.phone.setupState == .failed(.unavailable))
        rig.act(.restart)
        #expect(rig.pairingStarts == 2 && rig.phone.upgradingCompanion)

        rig.model.perform(.back)
        #expect(rig.model.route == .phoneInstall && rig.phone.upgradingCompanion)
        #expect(rig.phone.setupState == .idle)
        #expect(rig.effects.last == .protectPhonePairing(false))
        rig.act(.startCompanionPairing)
        #expect(rig.pairingStarts == 3)
        rig.model.islandClosed()
        #expect(rig.model.route == .phone && !rig.phone.upgradingCompanion)
        #expect(rig.phone.setupState == .idle)
        #expect(rig.effects.last == .protectPhonePairing(false))
        #expect(rig.phone.externalAlertsEnabled && rig.phone.subscription == subscription)
        #expect(rig.secret.data == saved && rig.secret.saveCount == 0)
    }

    @Test func startingOrRetryingAnUpgradeRequiresItsOriginalLegacyPairing() throws {
        let rig = try Rig(paired: true)
        rig.act(.upgradeCompanion)
        let original = try #require(rig.secret.data)
        let replacement = try StrictJSON.encode(RelayConfig(secret: Data(repeating: 9, count: 32)))
        rig.secret.data = replacement
        rig.phone.reload()
        rig.act(.startCompanionPairing)
        #expect(rig.model.route == .phoneInstall && rig.pairingStarts == 0)
        #expect(rig.model.keyRows == [.phone(.cancelPairing)])
        rig.act(.cancelPairing)

        rig.act(.upgradeCompanion)
        rig.act(.startCompanionPairing)
        #expect(rig.pairingStarts == 1)
        rig.secret.data = original
        rig.phone.reload()
        rig.act(.restart)
        rig.act(.confirmPairing)
        #expect(rig.pairingStarts == 1 && rig.secret.saveCount == 0)
        #expect(rig.model.keyRows == [.phone(.cancelPairing)])
        rig.model.perform(.back)
        #expect(rig.model.route == .phone && !rig.phone.upgradingCompanion)
    }

    @Test func pausedUnavailableAndDisconnectingLegacyPairingsCannotStartAnUpgrade() throws {
        let rig = try Rig(paired: true)
        rig.act(.togglePaused)
        #expect(!rig.phone.canUpgradeCompanion)
        rig.act(.upgradeCompanion)
        #expect(rig.model.route == .phone)

        rig.act(.togglePaused)
        rig.act(.askDisconnect)
        #expect(!rig.phone.canUpgradeCompanion)
        rig.act(.upgradeCompanion)
        #expect(rig.phone.confirmingDisconnect && rig.model.route == .phone)
        rig.act(.cancelDisconnect)

        rig.secret.failLoad = true
        rig.phone.reload()
        #expect(!rig.phone.canUpgradeCompanion)
        rig.act(.upgradeCompanion)
        #expect(rig.model.keyRows == [.phone(.reload)] && rig.model.route == .phone)
        #expect(rig.pairingStarts == 0)
    }

    @Test(arguments: [false, true])
    func stagedUpgradeSurvivesBackAndCloseAndOnlyExplicitCancelAbandonsIt(cancelsFromPhone: Bool) throws {
        let rig = try Rig(paired: true, previewSetup: .idle)
        let original = try #require(rig.secret.data)
        let sourceID = try #require(rig.notifications.companionUpgradeSourceID)
        var candidate = RelayConfig(secret: Data(repeating: 6, count: 32),
                                    phoneKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        candidate.pageURL = PhonePairing.companionURL.absoluteString
        candidate.companion = CompanionEnrollment(vapidKey: P256.Signing.PrivateKey().rawRepresentation)

        rig.act(.upgradeCompanion)
        rig.act(.startCompanionPairing)
        try rig.notifications.stageCompanionUpgrade(candidate, from: sourceID)
        #expect(rig.phone.upgradeStatus == .waitingForSubscription)
        #expect(rig.model.keyRows == [.phone(.cancelPairing)])
        rig.act(.continueCompanion)
        #expect(rig.model.route == .phonePairing)
        rig.model.perform(.back)
        #expect(rig.model.route == .phone && !rig.phone.upgradingCompanion)
        #expect(Array(rig.model.keyRows.prefix(2)) == [.phone(.upgradeCompanion), .phone(.cancelUpgrade)])
        rig.act(.upgradeCompanion)
        #expect(rig.model.route == .phonePairing && rig.phone.upgradingCompanion)

        rig.model.islandClosed()
        #expect(rig.phone.upgradeStatus == .waitingForSubscription)
        #expect(rig.effects.last == .protectPhonePairing(false))
        rig.model.perform(.open)
        rig.act(.togglePaused)
        #expect(!rig.model.keyRows.contains(.phone(.upgradeCompanion)))
        #expect(rig.model.keyRows.first == .phone(.cancelUpgrade))
        #expect(rig.phone.upgradeStatus == .waitingForSubscription)
        rig.act(.togglePaused)
        if !cancelsFromPhone {
            rig.act(.upgradeCompanion)
            #expect(rig.model.route == .phonePairing)
        }
        rig.act(cancelsFromPhone ? .cancelUpgrade : .cancelPairing)
        #expect(rig.model.route == .phone && !rig.phone.upgradingCompanion)
        #expect(rig.phone.upgradeStatus == nil)
        #expect(rig.pairingStarts == 1)
        #expect(rig.secret.data == original)
    }

    @Test func promotionDismissesTheLegacyDisconnectQuestionAndRequiresANewConfirmation() async throws {
        let service = try CompanionRig()
        let source = try service.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        let rig = try Rig(notifications: service.notifications)
        rig.act(.toggleExternalAlerts)
        let practice = try await service.startUpgrade(from: sourceID)
        rig.act(.askDisconnect)
        #expect(rig.phone.confirmingDisconnect)
        #expect(rig.model.keyRows == [.phone(.cancelDisconnect), .phone(.confirmDisconnect)])
        service.relay.emit(service.phone.reply(practice))

        try #require(await approvalEventually { service.notifications.companionStatus == .ready })
        #expect(!rig.phone.confirmingDisconnect)
        #expect(!rig.model.keyRows.contains(.phone(.confirmDisconnect)))
        rig.act(.confirmDisconnect)
        #expect(!rig.phone.disconnect())
        #expect(try service.stored().pairingId == service.keys.pid)
        #expect(rig.phone.externalAlertsEnabled)

        rig.act(.askDisconnect)
        #expect(rig.phone.confirmingDisconnect)
        rig.act(.confirmDisconnect)
        #expect(service.store.data == nil)
        #expect(!rig.phone.externalAlertsEnabled)
    }

    @Test func anOpenSubscriptionPageCanReturnToPhoneAfterPromotion() async throws {
        let service = try CompanionRig()
        let source = try service.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        let sourceTopic = try #require(source.keys?.alertTopic)
        let manual = PhonePairing.ManualSetup(server: "https://fixture.example", topic: "fixture-topic")
        let rig = try Rig(previewSetup: .manual(manual), notifications: service.notifications)
        let practice = try await service.startUpgrade(from: sourceID)
        rig.act(.subscription)
        #expect(rig.model.route == .phoneSubscription)
        rig.act(.copyTopic)
        #expect(rig.copied == [sourceTopic])
        service.relay.emit(service.phone.reply(practice))

        try #require(await approvalEventually { service.notifications.companionStatus == .ready })
        #expect(rig.phone.subscription == nil)
        #expect(rig.model.keyRows == [.phone(.continueCompanion)])
        rig.act(.copyTopic)
        rig.phone.copyTopic(for: rig.model.route)
        #expect(rig.copied == [sourceTopic])
        rig.act(.continueCompanion)
        #expect(rig.model.route == .phone)
        #expect(rig.phone.companionStatus == .ready)
    }

    @Test(arguments: [false, true])
    func practiceContinuesToPhoneWithSuccessOrTheReloadAction(failReadback: Bool) async throws {
        let service = try CompanionRig()
        let source = try service.installLegacy(approvals: false)
        let sourceID = try #require(source.pairingId)
        let rig = try Rig(notifications: service.notifications)
        let practice = try await service.startUpgrade(from: sourceID)
        rig.act(.upgradeCompanion)
        #expect(rig.model.route == .phonePairing && rig.phone.upgradingCompanion)
        #expect(!rig.phone.finishedCompanionPairing)
        #expect(!rig.model.keyRows.contains(.phone(.continueCompanion)))

        if failReadback { service.failUpgradeReadback(failRollback: true) }
        service.relay.emit(service.phone.reply(practice))
        try #require(await approvalEventually {
            if failReadback { return service.notifications.pairingNeedsVerification }
            return service.notifications.didCompleteCompanionUpgrade(from: sourceID)
        })
        #expect(rig.phone.finishedCompanionPairing == !failReadback)
        #expect(rig.phone.upgradeNeedsPairingReload == failReadback)
        #expect(rig.model.keyRows == [.phone(.continueCompanion)])
        rig.act(.continueCompanion)
        #expect(rig.model.route == .phone)
        if failReadback {
            #expect(rig.model.keyRows.contains(.phone(.reload)))
            service.store.onLoad = nil
            service.store.failSave = false
            rig.act(.reload)
            #expect(try service.stored() == source)
            #expect(rig.phone.companionStatus == nil)
        } else {
            #expect(rig.phone.companionStatus == .ready)
        }
    }

    @Test(arguments: [CompanionStatus.waitingForSubscription, .needsPractice, .practicing, .practiceFailed,
                      .subscriptionExpired])
    func pendingUpgradeOnlyOffersRetryablePracticeOrCancellation(status: CompanionStatus) throws {
        let rig = try Rig(paired: true)
        let phone = PhoneSettingsModel(previewUpgradeStatus: status, previewUpgradingCompanion: true)
        phone.notifications = rig.notifications
        let model = SettingsModel.demo(route: .phonePairing, phone: phone)
        let canPractice = status == .needsPractice || status == .practiceFailed
        #expect(model.keyRows == (canPractice ? [.phone(.practiceUpgrade), .phone(.cancelPairing)] : [.phone(.cancelPairing)]))
        #expect(!phone.finishedCompanionPairing)
    }

    @Test func successfulUpgradeOffersContinueAndNeverSendsAnNtfyTest() async throws {
        let rig = try Rig(paired: true)
        let phone = PhoneSettingsModel(previewCompanionStatus: .ready, previewUpgradingCompanion: true)
        phone.notifications = rig.notifications
        let model = SettingsModel.demo(route: .phonePairing, phone: phone)
        #expect(phone.finishedCompanionPairing && model.keyRows == [.phone(.continueCompanion)])
        model.perform(.phone(.continueCompanion))
        #expect(model.route == .phone)
        await model.settled()
        #expect(rig.transport.messages.isEmpty)
    }

    @Test(arguments: [false, true])
    func companionComparisonStopsOfferingMacConfirmationOncePressed(awaitingPhone: Bool) throws {
        let rig = try Rig(previewSetup: .compare(code: "241803"), previewAwaitingPhone: awaitingPhone)
        rig.act(.connectCompanion)
        rig.act(.startCompanionPairing)
        #expect(rig.model.keyRows == (awaitingPhone
                                      ? [.phone(.cancelPairing)]
                                      : [.phone(.confirmPairing), .phone(.cancelPairing)]))
        rig.act(.cancelPairing)
        #expect(rig.model.route == .phone && rig.secret.data == nil)
    }

    @Test func verifiedCompanionPairingExposesContinueWithoutSendingAnNtfyTest() async throws {
        let rig = try Rig(paired: true, previewCompanionStatus: .waitingForSubscription)
        let phone = PhoneSettingsModel(previewSetup: .idle, previewCompanionStatus: .waitingForSubscription,
                                       previewCompanionPairing: true)
        phone.notifications = rig.notifications
        let model = SettingsModel.demo(route: .phonePairing, phone: phone)
        #expect(model.keyRows == [.phone(.continueCompanion)])
        model.perform(.phone(.confirmPairing))
        #expect(model.route == .phonePairing && rig.secret.saveCount == 0)
        model.perform(.phone(.continueCompanion))
        #expect(model.route == .phone && !phone.pairingCompanion)
        #expect(!model.keyRows.contains(.phone(.sendTest)))
        await model.settled()
        #expect(rig.transport.messages.isEmpty)
    }

    @Test(arguments: [CompanionStatus.waitingForSubscription, .needsPractice, .practicing, .practiceFailed,
                      .ready, .subscriptionExpired])
    func onlyReadyUnpausedCompanionsOfferApprovalOptIns(status: CompanionStatus) throws {
        let rig = try Rig(paired: true, previewCompanionStatus: status)
        var updates: [AgentID: Bool] = [:]
        rig.phone.setCompanionApproval = { updates[$0] = $1 }
        #expect(rig.model.keyRows.contains(.phone(.practiceCompanion)) == (status == .needsPractice || status == .practiceFailed))
        #expect(!rig.model.keyRows.contains(.phone(.subscription)))
        #expect(!rig.model.keyRows.contains(.phone(.sendTest)))
        #expect(!rig.model.keyRows.contains(.phone(.toggleExternalAlerts)))
        #expect(updates.isEmpty)
        #expect(rig.phone.companionApprovalAgents == [.claude, .codex])
        #expect(!rig.model.keyRows.contains(.phone(.toggleCompanionApproval(.agy))))
        rig.act(.toggleCompanionApproval(.agy))
        #expect(updates.isEmpty)
        rig.act(.toggleCompanionApproval(.claude))
        #expect(updates == (status == .ready ? [.claude: true] : [:]))
        rig.act(.toggleCompanionApproval(.codex))
        #expect(updates == (status == .ready ? [.claude: true, .codex: true] : [:]))
        updates.removeAll()
        rig.act(.togglePaused)
        rig.act(.toggleCompanionApproval(.claude))
        #expect(updates.isEmpty && !rig.model.keyRows.contains(.phone(.practiceCompanion)))
    }

    @Test func companionAlertSettingsExposeOnlyAlertPreferencesAndReturnFromAgentMoments() throws {
        let rig = try Rig(paired: true, previewCompanionStatus: .ready)
        #expect(Array(rig.model.keyRows.prefix(2)) == [.phone(.togglePaused), .phone(.alertSettings)])
        rig.act(.alertSettings)
        #expect(rig.model.route == .phoneAlertSettings)
        #expect(rig.model.keyRows == [
            .phone(.toggleAway), .phone(.decreaseAway), .phone(.increaseAway),
            .phone(.moments(.claude)), .phone(.moments(.codex)), .phone(.toggleExternalAlerts),
        ])
        rig.act(.sendTest)
        rig.act(.subscription)
        rig.act(.askDisconnect)
        #expect(rig.phone.testResult == nil)
        #expect(rig.model.route == .phoneAlertSettings && !rig.phone.confirmingDisconnect)
        rig.act(.toggleExternalAlerts)
        #expect(rig.phone.externalAlertsEnabled)
        rig.act(.moments(.codex))
        #expect(rig.model.route == .phoneAlerts(.codex))
        rig.act(.toggleMoment(.codex, .finished))
        #expect(rig.phone.preferences?.alertEnabled(bucket: "codex", moment: .finished) == false)
        rig.model.perform(.back)
        #expect(rig.model.route == .phoneAlertSettings && !rig.model.direction.forward)
        rig.model.perform(.back)
        #expect(rig.model.route == .phone)
        rig.act(.askDisconnect)
        #expect(!rig.model.keyRows.contains(.phone(.alertSettings)))
        rig.act(.cancelDisconnect)
        rig.secret.failSave = true
        rig.act(.togglePaused)
        #expect(rig.phone.pendingStop == .pause)
        rig.act(.alertSettings)
        #expect(rig.model.route == .phone)
    }

    @Test func anExistingPhoneShowsStatusAndPairAgainRequiresVerifiedDisconnect() throws {
        let rig = try Rig(paired: true, previewCompanionStatus: .subscriptionExpired)
        rig.model.islandClosed()
        rig.act(.connectCompanion)
        #expect(rig.model.route == .phone && rig.phone.rootValue == "Reconnect")
        rig.act(.startCompanionPairing)
        #expect(rig.pairingStarts == 0)
        rig.act(.askRepairCompanion)
        #expect(rig.model.keyRows == [.phone(.cancelDisconnect), .phone(.confirmDisconnect)])
        rig.act(.cancelDisconnect)
        #expect(rig.secret.data != nil && rig.pairingStarts == 0)
        rig.act(.askRepairCompanion)
        rig.secret.failDelete = true
        rig.act(.confirmDisconnect)
        #expect(rig.phone.confirmingRepair && rig.secret.data != nil && rig.pairingStarts == 0)
        rig.secret.failDelete = false
        rig.act(.confirmDisconnect)
        #expect(rig.model.route == .phoneInstall)
        #expect(rig.secret.data == nil && rig.pairingStarts == 0 && rig.relayReads == 0)
        rig.act(.startCompanionPairing)
        #expect(rig.model.route == .phonePairing && rig.phone.pairingCompanion)
        #expect(rig.pairingStarts == 1 && rig.relayReads == 1)
    }

    @Test func legacyPairingCannotUseCompanionApprovalControls() throws {
        let rig = try Rig(paired: true)
        rig.phone.setCompanionApproval = { _, _ in Issue.record("Legacy pairing reached companion approval") }
        rig.act(.toggleCompanionApproval(.claude))
        #expect(!rig.model.keyRows.contains(.phone(.toggleCompanionApproval(.claude))))
    }

    @Test func aFailedDisarmOffersOnlyRetryOffForThatAgent() throws {
        let receiver = P256.KeyAgreement.PrivateKey()
        let subscription = WebPushSubscription(endpoint: "https://fixture.push.apple.com/fixture",
                                               p256dh: Base64URL.encode(receiver.publicKey.x963Representation),
                                               auth: Base64URL.encode(Data(repeating: 0, count: 16)))
        var config = RelayConfig(secret: Data(repeating: 5, count: 32),
                                 phoneKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        config.pageURL = PhonePairing.companionURL.absoluteString
        config.companion = CompanionEnrollment(vapidKey: P256.Signing.PrivateKey().rawRepresentation,
                                               subscription: subscription, practiced: true)
        config.approval = ["claude": true]
        let rig = try Rig(storedConfig: config)
        var writes: [Bool] = []
        rig.phone.setCompanionApproval = { [notifications = rig.notifications] agent, enabled in
            writes.append(enabled)
            try? notifications.setApprovalEnabled(enabled, bucket: agent.rawValue)
        }
        try #require(rig.phone.companionStatus == .ready)
        rig.secret.failSave = true
        rig.act(.toggleCompanionApproval(.claude))
        #expect(rig.model.keyRows.contains(.phone(.retryCompanionApprovalOff(.claude))))
        #expect(rig.model.keyRows.contains(.phone(.toggleCompanionApproval(.codex))))
        #expect(!rig.model.keyRows.contains(.phone(.toggleCompanionApproval(.claude))))
        rig.act(.toggleCompanionApproval(.claude))
        #expect(writes == [false])
        rig.secret.failSave = false
        rig.act(.retryCompanionApprovalOff(.claude))
        let saved = try JSONDecoder().decode(RelayConfig.self, from: #require(rig.secret.data))
        #expect(!saved.approvalEnabled(bucket: "claude"))
        #expect(writes == [false, false])
        #expect(rig.model.keyRows.contains(.phone(.toggleCompanionApproval(.claude))))
    }

    @Test(arguments: [true, false])
    func testsReportTheOutcomeAndCanBeRetried(sends: Bool) async throws {
        let rig = try Rig(paired: true, sends: sends)
        rig.act(.sendTest)
        #expect(rig.phone.testResult == .sending)
        #expect(!rig.model.keyRows.contains(.phone(.sendTest)))
        await rig.model.settled()
        #expect(rig.phone.testResult == (sends ? .sent : .failed))
        #expect(rig.phone.deliveryStatus?.isError == !sends)
        #expect(rig.phone.deliveryStatus?.text.contains(sends ? "Test sent to ntfy" : "Try again") == true)
        #expect(rig.model.keyRows.contains(.phone(.sendTest)))
    }

    @Test(arguments: [true, false])
    func aFinishedTestAlertRevealsTheEndOfTheListWhereItsStatusLineIs(sends: Bool) async throws {
        let rig = try Rig(paired: true, sends: sends)
        let last = SettingsAction.phone(.askDisconnect)
        #expect(rig.model.keyRows.last == last)
        #expect(rig.model.phoneReveal == nil, "nothing to reveal before a test")

        rig.act(.sendTest)
        #expect(rig.phone.testResult == .sending)
        #expect(rig.model.phoneReveal == nil, "Sending… is the row's own value: there is no line yet")
        await rig.model.settled()
        #expect(rig.phone.testResult == (sends ? .sent : .failed))
        #expect(rig.phone.deliveryStatus != nil)
        #expect(rig.model.phoneReveal == last, "the list scrolls to its end, under which the line sits")

        // A key move after the result is the newer intent.
        rig.model.highlight(.phone(.togglePaused))
        #expect(rig.model.phoneReveal == .phone(.togglePaused))

        // The next result reveals the end again, from a keyboard highlight on the Send row too.
        rig.model.highlight(.phone(.sendTest))
        rig.act(.sendTest)
        #expect(rig.model.phoneReveal == nil, "a new test starts from no reveal, so the end is a change")
        await rig.model.settled()
        #expect(rig.model.phoneReveal == last)

        rig.phone.clearPageFeedback()
        #expect(rig.model.phoneReveal == rig.model.reveal, "with no result the reveal is the key move's")
    }

    @Test func aKeyMoveWhileATestSendsKeepsItsRowInViewWhenTheResultArrives() async throws {
        let rig = try Rig(paired: true, sends: false)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.act(.sendTest)
        rig.model.highlight(.phone(.toggleAway))
        #expect(rig.model.phoneReveal == .phone(.toggleAway), "the key move scrolls while the test sends")
        await rig.model.settled()
        #expect(rig.phone.testResult == .failed)
        #expect(rig.model.phoneReveal == .phone(.toggleAway), "the user took over, so the result leaves the list alone")
        #expect(moves == 0, "nothing scrolled by itself")

        // A key move after the result still wins, and the next result reveals the end again.
        rig.model.highlight(.phone(.sendTest))
        rig.act(.sendTest)
        await rig.model.settled()
        #expect(rig.model.phoneReveal == .phone(.askDisconnect))
        #expect(moves == 1)
    }

    enum DroppedAttempt: String, CaseIterable { case islandClosed, backToRoot, unpaired }

    @Test(arguments: DroppedAttempt.allCases)
    func aTestDroppedAfterAKeyMoveDoesNotHideALaterResult(drop: DroppedAttempt) async throws {
        let rig = try Rig(paired: true, sends: true)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.act(.sendTest)
        rig.model.highlight(.phone(.toggleAway))
        #expect(rig.phone.testResult == .sending)

        switch drop {
        case .islandClosed:
            rig.model.islandClosed()
            rig.model.perform(.open)
        case .backToRoot:
            rig.model.perform(.back)
            rig.model.perform(.openPage(.phone))
        case .unpaired:
            rig.act(.askDisconnect)
            rig.act(.confirmDisconnect)
            rig.startManual()
        }
        #expect(rig.phone.testResult == nil, "the dropped test's result is gone")
        await rig.model.settled()
        #expect(rig.phone.testResult == nil, "the dropped test's result is discarded when it comes back")
        #expect(moves == 0)

        // The next test's result is a new one: the key move saw only the dropped test.
        if drop == .unpaired { rig.act(.confirmPairing) } else { rig.act(.sendTest) }
        #expect(rig.phone.testResult == .sending)
        await rig.model.settled()
        #expect(rig.phone.testResult == .sent)
        #expect(rig.model.phoneReveal == rig.model.keyRows.last, "\(drop): the result's line is scrolled into view")
        #expect(moves == 1, "\(drop): and the click guard is told once")
    }

    @Test func aResultWithNoKeyMoveSinceSendingScrollsTheListAndSaysSo() async throws {
        let rig = try Rig(paired: true, sends: true)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.model.highlight(.phone(.togglePaused))
        rig.act(.sendTest)
        #expect(moves == 0, "sending moves nothing")
        await rig.model.settled()
        #expect(rig.model.phoneReveal == rig.model.keyRows.last)
        #expect(moves == 1)
    }

    @Test func aKeyMoveARouteChangeAndAnOpenQuestionDoNotSayTheListScrolledByItself() async throws {
        let rig = try Rig(paired: true, sends: true)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.model.highlight(.phone(.toggleAway))
        rig.act(.moments(.claude))
        rig.model.perform(.back)
        #expect(moves == 0)

        rig.act(.sendTest)
        rig.act(.askDisconnect)
        await rig.model.settled()
        #expect(rig.phone.testResult == .sent)
        #expect(rig.model.phoneReveal == .phone(.confirmDisconnect))
        #expect(moves == 0, "the open question decides what shows, so the result moves nothing")
    }

    @Test func aPairingsOwnTestAlertRevealsTheEndOfTheListAndSaysSo() async throws {
        let rig = try Rig(sends: true)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.startManual()
        rig.act(.confirmPairing)
        #expect(rig.model.route == .phone && rig.phone.testResult == .sending)
        #expect(moves == 0)
        await rig.model.settled()
        #expect(rig.phone.testResult == .sent)
        #expect(rig.model.phoneReveal == rig.model.keyRows.last && rig.model.keyRows.last == .phone(.askDisconnect))
        #expect(moves == 1)
    }

    @Test func theDisconnectQuestionStillWinsOverATestResult() async throws {
        let rig = try Rig(paired: true, sends: false)
        rig.act(.sendTest)
        await rig.model.settled()
        #expect(rig.model.phoneReveal == .phone(.askDisconnect))
        rig.act(.askDisconnect)
        #expect(rig.phone.confirmingDisconnect)
        #expect(rig.model.phoneReveal == .phone(.confirmDisconnect))
        rig.act(.cancelDisconnect)
        #expect(rig.model.phoneReveal == .phone(.askDisconnect), "back to the result's end once it is closed")
    }

    enum QuestionClose: String, CaseIterable { case cancelButton, backAction, escapeKey }

    private func close(_ question: QuestionClose, on rig: Rig) {
        switch question {
        case .cancelButton: rig.act(.cancelDisconnect)
        case .backAction: rig.model.perform(.back)
        case .escapeKey: rig.model.keyBack().map { rig.model.perform($0) }
        }
    }

    @Test(arguments: QuestionClose.allCases)
    func closingTheQuestionOverAResultThatCameInUnderItSaysTheListScrolled(how: QuestionClose) async throws {
        let rig = try Rig(paired: true, sends: false)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.act(.sendTest)
        rig.act(.askDisconnect)
        await rig.model.settled()
        #expect(rig.phone.testResult == .failed)
        #expect(moves == 0, "the question holds the list, so the result moves nothing")

        close(how, on: rig)
        #expect(!rig.phone.confirmingDisconnect)
        #expect(rig.model.phoneReveal == rig.model.keyRows.last, "\(how): the list goes to the result")
        #expect(moves == 1, "\(how): and the click guard is told once")
    }

    @Test(arguments: QuestionClose.allCases)
    func closingTheQuestionWithNoResultOrOneAKeyMoveSawDoesNotSayTheListScrolled(how: QuestionClose) async throws {
        let rig = try Rig(paired: true, sends: false)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }

        rig.act(.askDisconnect)
        close(how, on: rig)
        #expect(moves == 0, "\(how): no result is shown")

        rig.act(.sendTest)
        #expect(rig.phone.testResult == .sending)
        rig.act(.askDisconnect)
        close(how, on: rig)
        #expect(moves == 0, "\(how): a result still sending is not one to scroll to")

        await rig.model.settled()
        #expect(rig.phone.testResult == .failed)
        #expect(moves == 1, "the result itself scrolled the list once")
        rig.model.highlight(.phone(.togglePaused))
        rig.act(.askDisconnect)
        close(how, on: rig)
        #expect(rig.model.phoneReveal == .phone(.togglePaused), "the key move saw the result")
        #expect(moves == 1, "\(how): so closing the question scrolls nothing new")
    }

    @Test func aKeyMoveWhileTheQuestionIsOpenIsTheUsersOwnAndSaysNothingOnClosing() async throws {
        let rig = try Rig(paired: true, sends: false)
        var moves = 0
        rig.model.onPhoneListMoved = { moves += 1 }
        rig.act(.sendTest)
        rig.act(.askDisconnect)
        await rig.model.settled()
        rig.model.highlight(.phone(.confirmDisconnect))
        rig.act(.cancelDisconnect)
        #expect(moves == 0)
    }

    @Test func aDemoStateThatTheLivePageScrollsToTheEndOfIsDrawnFromThere() throws {
        let fromEnd: Set<PhoneSettingsDemoState> = [.configuredEnd, .disconnect, .testError]
        for state in PhoneSettingsDemoState.allCases {
            #expect(state.makeModel().listAtEnd == fromEnd.contains(state), "\(state)")
            #expect(state.makeModel(fromEnd: false).listAtEnd == false, "\(state)")
        }
    }

    @Test(arguments: [PhoneSettingsDemoState.disconnect, .testError, .configuredEnd])
    func thePhoneShotsKeepTheFinalControlsVisible(state: PhoneSettingsDemoState) throws {
        func render(fromEnd: Bool) throws -> Shot {
            let ui = IslandUI()
            ui.hovered = state.hover.map { .settings($0) }
            let view = SettingsIslandFrame(model: state.makeModel(fromEnd: fromEnd), ui: ui)
                .environment(\.colorScheme, .dark).environment(\.bellhopSnapshot, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            return Shot(try #require(renderer.cgImage))
        }
        let top = try render(fromEnd: false), end = try render(fromEnd: true)
        #expect(top.height == end.height)
        #expect(!top.isEqual(to: end), "\(state) is drawn from its end")
        if state == .disconnect {
            // Asking to disconnect hides the upgrade row, leaving room for the whole question.
            for shot in [top, end] {
                let rows = (shot.height - 3 * Int(SettingsMetrics.rowHeight))..<shot.height
                let edge = try #require((shot.width / 2..<shot.width).first {
                    (shot.litSpan(column: $0, rows: rows, over: 100)?.count ?? 0) >= 20
                }, "Cancel has a full-height outline")
                let span = try #require(shot.litSpan(column: edge, rows: rows, over: 100))
                let foot = shot.height - Int(SettingsMetrics.pageFoot) + 2
                #expect(span.upperBound < foot, "the question fits above the page foot")
                #expect(shot.brightest(in: CGRect(x: shot.width / 2, y: foot, width: 1, height: 1)) == 0)
            }
            return
        }
        let all = CGRect(x: 0, y: 0, width: CGFloat(end.width), height: CGFloat(end.height))
        if state == .testError {
            #expect(!end.chroma(in: all, over: 24).isEmpty, "the failure line's red is drawn")
            #expect(top.chroma(in: all, over: 24).isEmpty, "from the top it is below the clip")
            return
        }
        // Drawn from its end the list is the top render moved up by what it overflows, so that shift is read
        // from the two renders: the probes below only mean something while it is more than a few points.
        let bandTop = 64, bandHeight = end.height - 2 * bandTop
        let band = CGRect(x: 0, y: CGFloat(bandTop), width: CGFloat(end.width), height: CGFloat(bandHeight))
        let overflow = try #require((1...48).first { shift in
            end.matches(band, top, band.offsetBy(dx: 0, dy: CGFloat(shift)))
        }, "\(state): the top render is the end render shifted down by the list's overflow, within the shared middle band")
        let probeNeeds = 4
        #expect(overflow >= probeNeeds,
                "\(state): the list overflows by \(overflow) pt, the probes need \(probeNeeds); move them with the layout")
        // Under the last group, inside the foot: black from the end, still the group's fill from the top.
        let probe = (x: end.width / 2, y: end.height - Int(SettingsMetrics.pageFoot) + 2)
        let probeRect = CGRect(x: probe.x, y: probe.y, width: 1, height: 1)
        #expect(end.brightest(in: probeRect) == 0, "\(state): from its end the last group has ended and black shows below it")
        #expect(top.brightest(in: probeRect) > 20, "\(state): from the top the last group runs past the probe")
    }

    @Test func disconnectNeedsConfirmationAndCanRecoverFromAStorageError() throws {
        let rig = try Rig(paired: true)
        rig.act(.confirmDisconnect)
        #expect(rig.secret.data != nil)
        rig.act(.askDisconnect)
        #expect(rig.model.keyRows == [.phone(.cancelDisconnect), .phone(.confirmDisconnect)])
        #expect(rig.model.keyBack() == .phone(.cancelDisconnect))
        rig.model.perform(.back)
        #expect(!rig.phone.confirmingDisconnect && rig.secret.data != nil)
        rig.act(.askDisconnect)
        rig.secret.failDelete = true
        rig.act(.confirmDisconnect)
        #expect(rig.secret.data != nil && rig.phone.deliveryStatus?.text.contains("still saved") == true)
        #expect(rig.phone.confirmingDisconnect)
        rig.act(.cancelDisconnect)
        #expect(rig.phone.rootValue == "Paused for now")
        #expect(rig.phone.deliveryStatus?.text.contains("may resume after restart") == true)
        rig.act(.askDisconnect)
        rig.secret.failDelete = false
        rig.act(.confirmDisconnect)
        #expect(rig.secret.data == nil && rig.model.keyRows == [.phone(.connectCompanion), .phone(.setup)])
        #expect(rig.model.shrinking && rig.model.route == .phone)
    }

    @Test func retryingAFailedPausePersistsItInsteadOfResuming() throws {
        let rig = try Rig(paired: true)
        rig.secret.failSave = true
        rig.act(.togglePaused)
        #expect(rig.phone.rootValue == "Paused for now")
        #expect(rig.phone.pendingStop == .pause && rig.model.keyRows.contains(.phone(.retryPause)))
        #expect(!rig.model.keyRows.contains(.phone(.sendTest)))
        #expect(rig.phone.deliveryStatus?.text.contains("may resume after restart") == true)
        rig.secret.failSave = false
        rig.act(.retryPause)
        #expect(rig.phone.rootValue == "Paused" && rig.phone.pendingStop == nil)
        let data = try #require(rig.secret.data)
        let saved = try JSONDecoder().decode(RelayConfig.self, from: data)
        #expect(saved.paused)
    }

    @Test func aReadErrorDuringPausePreservesTheRetryAfterReload() throws {
        let rig = try Rig(paired: true)
        rig.secret.failLoad = true
        rig.act(.togglePaused)
        #expect(rig.phone.pendingStop == .pause)
        #expect(rig.model.keyRows == [.phone(.retryPause), .phone(.reload)])
        rig.act(.retryPause)
        #expect(rig.phone.pendingStop == .pause)
        rig.secret.failLoad = false
        rig.act(.reload)
        #expect(rig.phone.rootValue == "Paused" && rig.phone.pendingStop == nil)
        let data = try #require(rig.secret.data)
        #expect(try JSONDecoder().decode(RelayConfig.self, from: data).paused)
    }

    @Test func anAutomaticFailureReplacesTheOldTestSuccess() async throws {
        let rig = try Rig(paired: true)
        rig.act(.toggleAway)
        rig.act(.sendTest)
        await rig.model.settled()
        #expect(rig.phone.deliveryStatus?.text.contains("Test sent to ntfy") == true)
        rig.transport.succeeds = false
        var session = AgentSession(id: "fixture-session", at: Clock().now)
        session.agent = "claude"
        session.phase = .attention
        let task = try #require(rig.notifications.transition(session, from: .working))
        _ = await task.value
        #expect(rig.phone.deliveryStatus?.isError == true)
        #expect(rig.phone.deliveryStatus?.text.contains("couldn’t reach ntfy") == true)
    }

    @Test func theTopicPasteboardItemPreservesTextAndMarksItConcealedAndTransient() {
        let topic = "bellhop-example-topic"
        let item = PhoneSettingsModel.topicPasteboardItem(topic)
        #expect(item.string(forType: .string) == topic)
        #expect(item.types.contains(.init("org.nspasteboard.ConcealedType")))
        #expect(item.types.contains(.init("org.nspasteboard.TransientType")))
    }

    @Test func temporarilyUnreadableSettingsCanBeReloaded() throws {
        let rig = try Rig(paired: true, failLoad: true)
        rig.model.perform(.back)
        rig.model.perform(.openPage(.phone))
        #expect(rig.secret.loadCount == 1)
        #expect(rig.phone.rootValue == "Unavailable" && rig.model.keyRows == [.phone(.reload)])
        rig.secret.failLoad = false
        rig.act(.reload)
        #expect(rig.phone.rootValue == "On" && rig.secret.loadCount == 2)
        rig.secret.failLoad = true
        rig.model.perform(.back)
        rig.model.perform(.openPage(.phone))
        #expect(rig.phone.rootValue == "On" && rig.secret.loadCount == 2)
    }

    @Test func thePanelProtectsSubscriptionDetailsUntilAfterTeardown() async throws {
        _ = TestEnv.support
        let panel = IslandPanel(frame: CGRect(x: 0, y: 0, width: 560, height: 488))
        panel.sharingType = .readOnly
        panel.protectPhoneDetails(true)
        #expect(panel.sharingType == .none)
        panel.protectPhoneDetails(false)
        #expect(panel.sharingType == .none, "the outgoing page still has time to fade")
        panel.protectPhoneDetails(true)
        await pastTheRestoreDelay()
        #expect(panel.sharingType == .none, "entering again cancels the pending restore")
        panel.protectPhoneDetails(false)
        await pastTheRestoreDelay()
        #expect(panel.sharingType == .readOnly)
    }

    /// Returns after the panel's restore timer. Its timer is armed on the main queue for
    /// `contentOutDuration + contentInDuration`; this one is armed on the same queue a little later, so
    /// however long a busy machine delays both, the restore (if it was not cancelled) has run first.
    private func pastTheRestoreDelay() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Motion.contentOutDuration + Motion.contentInDuration + 0.05) { continuation.resume() }
        }
    }

    @Test func androidSubscriptionLinksPreserveTheServerOrFallBackToManual() throws {
        let topic = "bellhop-example-topic"
        let url = try #require(PhonePairingPage.subscriptionLink(server: "https://relay.example:8443/", topic: topic))
        #expect(url.absoluteString == "ntfy://relay.example:8443/\(topic)")
        #expect(PhonePairingPage.subscriptionLink(server: "https://relay.example/ntfy", topic: topic) == nil)
        #expect(PhonePairingPage.groupedCode("123405") == "123 405")
    }

    @Test func theKeyboardHighlightShowsOnTheCancelButton() throws {
        let ui = IslandUI()
        func draw() throws -> Shot {
            let view = PhoneButton("Cancel", action: .cancelDisconnect, ui: ui)
                .frame(width: 100, height: 32)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(ImageRenderer(content: view).cgImage))
        }
        let quiet = try draw()
        ui.hovered = .settings(.phone(.cancelDisconnect))
        let highlighted = try draw()
        let upperEdge = CGRect(x: 42, y: 4, width: 16, height: 1)
        #expect(highlighted.brightest(in: upperEdge) > quiet.brightest(in: upperEdge) + 30)
    }

    @Test(arguments: PhoneSettingsDemoState.allCases)
    func phoneSnapshotsSizeTheIslandToThePage(state: PhoneSettingsDemoState) throws {
        let model = state.makeModel()
        let ui = IslandUI()
        let view = SettingsIslandFrame(model: model, ui: ui).environment(\.bellhopSnapshot, true)
        let renderer = ImageRenderer(content: view)
        let image = try #require(renderer.cgImage)
        #expect(CGFloat(image.height) == ui.notch.height + model.pageHeight)
        if state == .configured { #expect(model.phone.rootValue == "On") }
        if state == .externalOn { #expect(model.phone.externalAlertsEnabled) }
    }

    @Test func externalSignalsSwitchDefaultsOffEmitsEffectWithoutKeychainWriteAndDimsOnDisconnect() throws {
        let rig = try Rig(paired: true)
        #expect(!rig.phone.externalAlertsEnabled)
        #expect(rig.model.keyRows.contains(.phone(.toggleExternalAlerts)))
        let savesBefore = rig.secret.saveCount

        rig.act(.toggleExternalAlerts)
        #expect(rig.phone.externalAlertsEnabled)
        #expect(rig.effects.last == .setExternalPhoneAlerts(true))
        #expect(rig.secret.saveCount == savesBefore)

        rig.act(.askDisconnect)
        #expect(rig.model.keyRows == [.phone(.cancelDisconnect), .phone(.confirmDisconnect)])
        rig.act(.toggleExternalAlerts)
        #expect(rig.phone.externalAlertsEnabled, "ignored while confirming disconnect")

        rig.act(.cancelDisconnect)
        #expect(rig.model.keyRows.contains(.phone(.toggleExternalAlerts)))
        rig.act(.toggleExternalAlerts)
        #expect(!rig.phone.externalAlertsEnabled)
        #expect(rig.effects.suffix(2) == [.setExternalPhoneAlerts(true), .setExternalPhoneAlerts(false)])
        #expect(rig.secret.saveCount == savesBefore)
    }

    @Test func configuredPhonePageFitsWithinPhoneConfiguredHeightAcrossStatusAndDisconnectStates() throws {
        let ui = IslandUI()
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded

        func fittingHeight(_ model: SettingsModel) -> CGFloat {
            let host = NSHostingView(
                rootView: PhoneSettingsPage(model: model, ui: ui).configuredContent
                    .frame(width: Metrics.expandedWidth)
                    .environment(\.bellhopSnapshot, true)
            )
            return host.fittingSize.height
        }

        for demo in [PhoneSettingsDemoState.configured, .externalOn, .paused, .equalCounts, .disconnect, .testError,
                     .companionSubscribe, .companionPractice, .companionReady, .companionExpired] {
            let model = demo.makeModel()
            let height = fittingHeight(model)
            let available = model.phone.companionStatus == nil
                ? SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count) : model.pageHeight
            #expect(height + SettingsMetrics.pageFoot <= available,
                    "\(demo): \(height) + \(SettingsMetrics.pageFoot) > \(available)")
        }

        let rig = try Rig(paired: true)
        rig.phone.testResult = .sent
        #expect(fittingHeight(rig.model) + SettingsMetrics.pageFoot <= SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count))

        rig.act(.askDisconnect)
        #expect(rig.phone.confirmingDisconnect && rig.phone.deliveryStatus != nil)
        #expect(fittingHeight(rig.model) + SettingsMetrics.pageInset <= SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count))
        rig.act(.cancelDisconnect)

        rig.secret.failSave = true
        rig.act(.togglePaused)
        #expect(rig.phone.pendingStop == .pause)
        #expect(fittingHeight(rig.model) + SettingsMetrics.pageFoot <= SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count))

        rig.secret.failDelete = true
        rig.act(.askDisconnect)
        rig.act(.confirmDisconnect)
        #expect(rig.phone.confirmingDisconnect && rig.phone.pendingStop == .disconnect && rig.phone.deliveryStatus != nil)
        #expect(fittingHeight(rig.model) + SettingsMetrics.pageInset <= SettingsLayout.phoneConfigured(agentRows: AgentDescriptor.all.count))

        // Verify zero colour decoration on the configured, externalOn, and equalCounts Phone Settings pages.
        for demo in [PhoneSettingsDemoState.configured, .externalOn, .equalCounts, .companionReady] {
            let model = demo.makeModel()
            ui.hovered = demo.hover.map { .settings($0) }
            let renderer = ImageRenderer(
                content: SettingsIslandFrame(model: model, ui: ui)
                    .environment(\.colorScheme, .dark)
                    .environment(\.bellhopSnapshot, true)
            )
            renderer.scale = 1
            let shot = Shot(try #require(renderer.cgImage))
            let body = CGRect(x: Metrics.ear(.expanded), y: 0, width: Metrics.expandedWidth,
                              height: ui.notch.height + model.pageHeight)
            #expect(shot.chroma(in: body, over: 24).isEmpty, "\(demo) must have zero colour decoration")
        }
    }
}
