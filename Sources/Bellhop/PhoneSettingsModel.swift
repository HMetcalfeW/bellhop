import AppKit
import BellhopSupport
import Observation

enum PhoneSettingsAction: Hashable {
    case setup, restart, manual, copyTopic, confirmPairing, cancelPairing, reload, subscription
    case togglePaused, retryPause, toggleAway, decreaseAway, increaseAway
    case moments(AgentID), toggleMoment(AgentID, SoundMoment), toggleExternalAlerts
    case sendTest, askDisconnect, cancelDisconnect, confirmDisconnect
    case connectCompanion, startCompanionPairing, continueCompanion, practiceCompanion, askRepairCompanion
    case upgradeCompanion, cancelUpgrade, practiceUpgrade, alertSettings
    case toggleCompanionApproval(AgentID), retryCompanionApprovalOff(AgentID)
}

extension PhoneSettingsAction {
    /// True for the controls the configured page draws inside its scrolling list, so one scrolled out
    /// of view cannot be clicked. The pairing steps, the reload retry and the alert switches sit on
    /// pages that do not scroll.
    var inList: Bool {
        switch self {
        case .togglePaused, .toggleAway, .decreaseAway, .increaseAway, .moments, .toggleExternalAlerts,
             .sendTest, .retryPause, .subscription, .askDisconnect, .cancelDisconnect, .confirmDisconnect,
             .upgradeCompanion, .cancelUpgrade, .practiceCompanion, .askRepairCompanion, .alertSettings,
             .toggleCompanionApproval, .retryCompanionApprovalOff:
            true
        case .setup, .restart, .manual, .copyTopic, .confirmPairing, .cancelPairing, .reload, .toggleMoment,
             .connectCompanion, .startCompanionPairing, .continueCompanion, .practiceUpgrade:
            false
        }
    }
}

/// The Phone page's temporary UI state. The notification service owns the saved settings.
@Observable
final class PhoneSettingsModel {
    enum TestResult: Equatable { case sending, sent, failed }

    private struct DisconnectQuestion {
        let service: ObjectIdentifier
        let targetID: String
        let repair: Bool
    }

    var notifications: PhoneNotifications?
    private var pairing: PhonePairing?
    private let previewSetup: PhonePairing.State?
    private let previewCompanionStatus: CompanionStatus?
    private let previewAwaitingPhone: Bool
    private let previewUpgradeStatus: CompanionStatus?
    private let previewUpgradingCompanion: Bool
    private let onComparison: () -> Void
    private let copy: (String) -> Bool
    private let readRelay: () -> String?
    let roster: [AgentDescriptor]

    static let externalProvenanceFooter =
        "Sends fixed “Local PR signal” text only, never titles, links, or paths. "
        + "Any process under your Mac user account can post a local signal."

    var externalAlertsEnabled = false
    private var disconnectQuestion: DisconnectQuestion?
    var testResult: TestResult?
    var setCompanionApproval: ((AgentID, Bool) -> Void)?
    var companionApprovalNotice: SettingsStatus?
    /// The test alert that came back last, sent or failed. A page that scrolls compares it with the attempts
    /// it saw at its last key move to tell a result that arrived after that move.
    private(set) var lastFinishedAttempt: UUID?
    /// The test alert still sending. One dropped by `clearPageFeedback` never comes back.
    var sendingAttempt: UUID? { testAttempt }
    /// Called once a test's result is in place, after `lastFinishedAttempt` names it.
    @ObservationIgnored var onTestFinished: () -> Void = {}
    private(set) var notice: SettingsStatus?
    private(set) var copiedTopic = false
    private(set) var pairingCompanion: Bool

    private var upgradeSourceID: String?
    private var companionRelay: String?
    private var retrySetup: PhonePairing.State?
    @ObservationIgnored private var pendingConfig: RelayConfig?
    @ObservationIgnored private var testAttempt: UUID?

    init(roster: [AgentDescriptor] = AgentDescriptor.all,
         pairing: PhonePairing? = nil, previewSetup: PhonePairing.State? = nil,
         previewCompanionStatus: CompanionStatus? = nil,
         previewCompanionPairing: Bool = false, previewAwaitingPhone: Bool = false,
         previewUpgradeStatus: CompanionStatus? = nil, previewUpgradingCompanion: Bool = false,
         externalAlertsEnabled: Bool = false,
         onComparison: @escaping () -> Void = {},
         readRelay: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) },
         copy: @escaping (String) -> Bool = { topic in
             let pasteboard = NSPasteboard.general
             let item = PhoneSettingsModel.topicPasteboardItem(topic)
             pasteboard.clearContents()
             return pasteboard.writeObjects([item])
         }) {
        self.roster = roster
        self.pairing = pairing
        self.previewSetup = previewSetup
        self.previewCompanionStatus = previewCompanionStatus
        self.previewAwaitingPhone = previewAwaitingPhone
        self.previewUpgradeStatus = previewUpgradeStatus
        self.previewUpgradingCompanion = previewUpgradingCompanion
        self.pairingCompanion = previewCompanionPairing || previewUpgradingCompanion
        self.externalAlertsEnabled = externalAlertsEnabled
        self.onComparison = onComparison
        self.copy = copy
        self.readRelay = readRelay
    }

    // The existing SettingsModel is also used by off-main sound model tests. Phone services
    // are attached only to instances driven by the main-thread panel or its fixtures.
    var state: PhoneNotifications.State {
        guard let notifications else { return .unavailable }
        return MainActor.assumeIsolated { notifications.state }
    }

    var preferences: PhoneNotifications.Preferences? {
        if case .paired(let preferences) = state { return preferences }
        return nil
    }

    var pendingStop: PhoneNotifications.PendingStop? {
        guard let notifications else { return nil }
        return MainActor.assumeIsolated { notifications.pendingStop }
    }

    private var currentDisconnectQuestion: DisconnectQuestion? {
        guard let question = disconnectQuestion, let notifications,
              question.service == ObjectIdentifier(notifications),
              MainActor.assumeIsolated({ notifications.disconnectTargetID }) == question.targetID else { return nil }
        return question
    }

    var confirmingDisconnect: Bool { currentDisconnectQuestion != nil }
    var confirmingRepair: Bool { currentDisconnectQuestion?.repair == true }

    var companionStatus: CompanionStatus? {
        if let previewCompanionStatus { return previewCompanionStatus }
        guard let notifications else { return nil }
        return MainActor.assumeIsolated { notifications.companionStatus }
    }

    var upgradeStatus: CompanionStatus? {
        if let previewUpgradeStatus { return previewUpgradeStatus }
        guard let notifications else { return nil }
        return MainActor.assumeIsolated { notifications.companionUpgradeStatus }
    }

    var upgradingCompanion: Bool { upgradeSourceID != nil || previewUpgradingCompanion }

    private var eligibleUpgradeSourceID: String? {
        guard !confirmingDisconnect, pendingStop == nil, !pairingNeedsVerification,
              companionStatus == nil, preferences != nil, let notifications else { return nil }
        return MainActor.assumeIsolated { notifications.companionUpgradeSourceID }
    }

    var canUpgradeCompanion: Bool {
        eligibleUpgradeSourceID != nil && preferences?.paused == false
    }

    var canStartCompanionUpgradePairing: Bool {
        if previewUpgradingCompanion { return true }
        guard let upgradeSourceID else { return false }
        return upgradeSourceID == eligibleUpgradeSourceID && preferences?.paused == false && upgradeStatus == nil
    }

    var canPracticeUpgradeCompanion: Bool {
        guard preferences?.paused == false, pendingStop == nil else { return false }
        if !previewUpgradingCompanion {
            guard let upgradeSourceID, upgradeSourceID == eligibleUpgradeSourceID else { return false }
        }
        return upgradeStatus == .needsPractice || upgradeStatus == .practiceFailed
    }

    var awaitingCompanion: Bool {
        if previewAwaitingPhone { return true }
        guard let pairing else { return false }
        return MainActor.assumeIsolated { pairing.isAwaitingCompanion }
    }

    var upgradeNeedsPairingReload: Bool {
        upgradingCompanion && (pairingNeedsVerification || state == .unavailable)
    }

    var finishedCompanionPairing: Bool {
        guard pairingCompanion, setupState == .idle else { return false }
        if upgradingCompanion {
            guard !upgradeNeedsPairingReload, upgradeStatus == nil, companionStatus == .ready else { return false }
            if previewUpgradingCompanion { return true }
            guard let upgradeSourceID, let notifications else { return false }
            return MainActor.assumeIsolated { notifications.didCompleteCompanionUpgrade(from: upgradeSourceID) }
        }
        return companionStatus != nil || pairingNeedsVerification
    }

    var canPracticeCompanion: Bool {
        guard preferences?.paused == false, pendingStop == nil else { return false }
        return companionStatus == .needsPractice || companionStatus == .practiceFailed
    }

    var companionApprovalAgents: [AgentID] {
        AgentMenu.listings(.phoneApprovals, in: roster).filter {
            $0.isAvailable && LocalApprovalSetting.agents.contains($0.id)
        }.map(\.id)
    }

    func companionApprovalAction(for agent: AgentID) -> PhoneSettingsAction? {
        guard companionApprovalAgents.contains(agent), companionStatus == .ready, pendingStop == nil,
              let preferences, setCompanionApproval != nil else {
            return nil
        }
        if let notifications, MainActor.assumeIsolated({ notifications.companionApprovalNeedsSave(bucket: agent.rawValue) }) {
            return .retryCompanionApprovalOff(agent)
        }
        guard !preferences.paused || preferences.approvalEnabled(bucket: agent.rawValue) else { return nil }
        return .toggleCompanionApproval(agent)
    }

    var pairingNeedsVerification: Bool {
        guard let notifications else { return false }
        return MainActor.assumeIsolated { notifications.pairingNeedsVerification }
    }

    var subscription: PhonePairing.ManualSetup? {
        guard let notifications else { return nil }
        return MainActor.assumeIsolated {
            guard let details = notifications.subscription else { return nil }
            return PhonePairing.ManualSetup(server: details.server, topic: details.topic)
        }
    }

    /// Every known agent, dimmed with its reason when it has no phone alerts.
    var alertRows: [AgentListing] { AgentMenu.listings(.phoneAlerts, in: roster) }

    func label(_ agent: AgentID) -> String {
        roster.first { $0.id == agent }?.shortName ?? agent.rawValue
    }

    private func offersAlerts(_ agent: AgentID) -> Bool {
        alertRows.first { $0.id == agent }?.isAvailable ?? false
    }

    var rootValue: String {
        guard notifications != nil else { return "Set up" }
        switch state {
        case .unpaired: return "Set up"
        case .unavailable: return "Unavailable"
        case .paired(let preferences):
            if preferences.paused { return pendingStop == nil ? "Paused" : "Paused for now" }
            switch companionStatus {
            case .ready, nil: return "On"
            case .subscriptionExpired: return "Reconnect"
            default: return "Finish setup"
            }
        }
    }

    var setupState: PhonePairing.State {
        if let previewSetup { return previewSetup }
        if let retrySetup { return retrySetup }
        guard let pairing else { return .idle }
        return MainActor.assumeIsolated { pairing.state }
    }

    var deliveryStatus: SettingsStatus? {
        if let notice, notice.isError { return notice }
        if pendingStop == .pause {
            return SettingsStatus(text: "Paused for now. Alerts may resume after restart. Retry saving the pause.", isError: true)
        }
        if pendingStop == .disconnect {
            return SettingsStatus(text: pairingNeedsVerification
                                  ? "Couldn’t verify disconnect. Alerts may resume after restart."
                                  : "Pairing is still saved. Alerts may resume after restart.", isError: true)
        }
        if pairingNeedsVerification {
            return SettingsStatus(text: "Pairing was saved. Reload to check it. Alerts may start after restart.",
                                  isError: true)
        }
        if companionStatus != nil { return companionApprovalNotice ?? notice }
        switch testResult {
        case .sending: return nil
        case .failed: return SettingsStatus(text: "Couldn’t send test alert. Try again in a moment.", isError: true)
        case .sent, nil:
            if let notifications, MainActor.assumeIsolated({ notifications.deliveryFailed }) {
                return SettingsStatus(text: "An alert couldn’t reach ntfy. Send a test to check delivery.", isError: true)
            }
            if testResult == .sent {
                return SettingsStatus(
                    text: "Test sent to ntfy. If it doesn’t arrive, check the topic and ntfy’s notification permissions.",
                    isError: false)
            }
            return notice
        }
    }

    func keyActions(for route: SettingsRoute?) -> [PhoneSettingsAction] {
        switch route {
        case .phone:
            if confirmingDisconnect { return [.cancelDisconnect, .confirmDisconnect] }
            switch state {
            case .unpaired: return [.connectCompanion, .setup]
            case .unavailable:
                switch pendingStop {
                case .pause: return [.retryPause, .reload]
                case .disconnect: return [.askDisconnect, .reload]
                case nil:
                    if pairingNeedsVerification { return [.askDisconnect, .reload] }
                    return notifications == nil ? [] : [.reload]
                }
            case .paired(let preferences):
                return companionStatus == nil ? deliveryActions(preferences) : companionActions()
            }
        case .phoneInstall:
            if upgradingCompanion {
                return canStartCompanionUpgradePairing ? [.startCompanionPairing, .cancelPairing] : [.cancelPairing]
            }
            return state == .unpaired ? [.startCompanionPairing, .setup] : [.continueCompanion]
        case .phoneAlertSettings:
            guard let preferences, companionStatus != nil, pendingStop == nil, !confirmingDisconnect else { return [] }
            return alertPreferenceActions(preferences)
        case .phoneAlerts(let agent):
            guard preferences != nil, offersAlerts(agent) else { return [] }
            return SoundMoment.allCases.map { .toggleMoment(agent, $0) }
        case .phoneSubscription:
            return subscription == nil ? [.continueCompanion] : [.copyTopic]
        case .phonePairing:
            if pairingCompanion { return companionPairingActions }
            switch setupState {
            case .idle, .failed: return [.restart, .manual, .cancelPairing]
            case .preparing, .scan: return [.manual, .cancelPairing]
            case .compare: return [.confirmPairing, .manual, .cancelPairing]
            case .manual: return [.copyTopic, .confirmPairing, .cancelPairing]
            }
        default: return []
        }
    }

    private var companionPairingActions: [PhoneSettingsAction] {
        if upgradeNeedsPairingReload || finishedCompanionPairing { return [.continueCompanion] }
        if upgradingCompanion, upgradeStatus != nil {
            return canPracticeUpgradeCompanion ? [.practiceUpgrade, .cancelPairing] : [.cancelPairing]
        }
        guard upgradingCompanion ? canStartCompanionUpgradePairing : state == .unpaired else { return [.cancelPairing] }
        switch setupState {
        case .idle, .failed: return [.restart, .cancelPairing]
        case .preparing, .scan, .manual: return [.cancelPairing]
        case .compare: return awaitingCompanion ? [.cancelPairing] : [.confirmPairing, .cancelPairing]
        }
    }

    private func companionActions() -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = pendingStop == nil ? [.togglePaused, .alertSettings] : []
        if canPracticeCompanion { actions.append(.practiceCompanion) }
        actions += companionApprovalAgents.compactMap { companionApprovalAction(for: $0) }
        if pendingStop == .pause { actions.append(.retryPause) }
        if pendingStop == nil { actions.append(.askRepairCompanion) }
        return actions + [.askDisconnect]
    }

    private func deliveryActions(_ preferences: PhoneNotifications.Preferences) -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = []
        if canUpgradeCompanion { actions.append(.upgradeCompanion) }
        if upgradeStatus != nil, pendingStop == nil { actions.append(.cancelUpgrade) }
        actions += [.togglePaused] + alertPreferenceActions(preferences)
        if pendingStop == .pause {
            actions.append(.retryPause)
        } else if !preferences.paused, testResult != .sending {
            actions.append(.sendTest)
        }
        return actions + [.subscription, .askDisconnect]
    }

    private func alertPreferenceActions(_ preferences: PhoneNotifications.Preferences) -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = [.toggleAway]
        if preferences.onlyWhenAway {
            if preferences.awayMinutes > 1 { actions.append(.decreaseAway) }
            if preferences.awayMinutes < Int.max { actions.append(.increaseAway) }
        }
        actions += alertRows.filter(\.isAvailable).map { .moments($0.id) }
        return actions + [.toggleExternalAlerts]
    }

    func summary(for agent: AgentID, preferences: PhoneNotifications.Preferences) -> String {
        let moments = SoundMoment.allCases.filter { preferences.alertEnabled(bucket: agent.rawValue, moment: $0) }
        switch moments.count {
        case 0: return "Off"
        case SoundMoment.allCases.count: return "All alerts"
        default: return moments.map(\.label).joined(separator: ", ")
        }
    }

    @MainActor
    func beginCompanionUpgrade() -> SettingsRoute? {
        guard canUpgradeCompanion, let sourceID = eligibleUpgradeSourceID else { return nil }
        upgradeSourceID = sourceID
        pairingCompanion = true
        return upgradeStatus == nil ? .phoneInstall : .phonePairing
    }

    @MainActor
    func companionRelayFromPasteboard() -> String? {
        do {
            return try PhonePairing.companionRelay(readRelay())
        } catch {
            notice = SettingsStatus(text: error.localizedDescription, isError: true)
            return nil
        }
    }

    @MainActor
    func startPairing(companion: Bool = false, relay: String? = nil) {
        if upgradingCompanion, !companion || !canStartCompanionUpgradePairing { return }
        let server = relay ?? companionRelay
        if companion, server == nil { return }
        clearPairing()
        let service = pairing ?? PhonePairing()
        pairing = service
        pairingCompanion = companion
        service.onComparison = onComparison
        if companion, let server {
            companionRelay = server
            service.startCompanion(options: .init(server: server), upgradingFrom: upgradeSourceID)
        } else {
            service.startManual()
        }
    }

    @MainActor
    func clearPairing(keepingUpgradeIntent: Bool = true) {
        pairing?.cancel()
        companionRelay = nil
        if !keepingUpgradeIntent { upgradeSourceID = nil }
        pairingCompanion = keepingUpgradeIntent && upgradingCompanion
        pendingConfig = nil
        retrySetup = nil
        copiedTopic = false
        notice = nil
    }

    @MainActor
    func confirmCompanionPairing() {
        guard pairingCompanion, !awaitingCompanion, let notifications else { return }
        if upgradingCompanion, !canStartCompanionUpgradePairing { return }
        pairing?.confirmCompanion(using: notifications)
    }

    @MainActor
    func startCompanionPractice() {
        if upgradingCompanion {
            guard canPracticeUpgradeCompanion else { return }
            notifications?.startCompanionUpgradePractice()
            return
        }
        guard canPracticeCompanion else { return }
        notifications?.startCompanionPractice()
    }

    @MainActor
    func cancelCompanionUpgrade() {
        notifications?.cancelCompanionUpgrade()
    }

    @MainActor
    func updateCompanionApproval(_ action: PhoneSettingsAction, for agent: AgentID) {
        guard companionApprovalAction(for: agent) == action, let preferences else { return }
        let enabled = action == .toggleCompanionApproval(agent) && !preferences.approvalEnabled(bucket: agent.rawValue)
        companionApprovalNotice = nil
        setCompanionApproval?(agent, enabled)
    }

    @MainActor
    func savePairing() -> PhoneNotifications.Installation? {
        let step = setupState
        guard let notifications, let config = pendingConfig ?? pairing?.confirm() else { return nil }
        do {
            return try notifications.installPairing(config)
        } catch {
            pendingConfig = config
            retrySetup = step
            notice = SettingsStatus(text: "Couldn’t save this pairing. Try again or cancel.", isError: true)
            return nil
        }
    }

    func copyTopic(for route: SettingsRoute?) {
        let setup: PhonePairing.ManualSetup
        if route == .phoneSubscription {
            guard let subscription else { return }
            setup = subscription
        } else if route == .phonePairing, case .manual(let manualSetup) = setupState {
            setup = manualSetup
        } else {
            return
        }
        copiedTopic = copy(setup.topic)
        notice = copiedTopic ? nil : SettingsStatus(text: "Couldn’t copy the topic. Try again or enter it by hand.",
                                                    isError: true)
    }

    static func topicPasteboardItem(_ topic: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(topic, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        return item
    }

    func clearPageFeedback() {
        disconnectQuestion = nil
        testAttempt = nil
        testResult = nil
        notice = nil
        companionApprovalNotice = nil
    }

    func dismissDisconnect() {
        disconnectQuestion = nil
        notice = nil
    }

    @MainActor
    func reload() {
        let checkingSavedPairing = pairingNeedsVerification
        notifications?.reload()
        if checkingSavedPairing, case .paired = state, pendingStop == nil {
            if companionStatus == nil {
                notice = SettingsStatus(text: "Pairing loaded. Send a test alert to check delivery.", isError: false)
            } else {
                notice = nil
            }
        } else {
            notice = nil
        }
    }

    @MainActor
    func updatePreference(_ action: PhoneSettingsAction) {
        guard let notifications, let preferences else { return }
        do {
            switch action {
            case .togglePaused: try notifications.setPaused(!preferences.paused)
            case .toggleAway: try notifications.setOnlyWhenAway(!preferences.onlyWhenAway)
            case .decreaseAway: try notifications.setAwayMinutes(preferences.awayMinutes - 1)
            case .increaseAway: try notifications.setAwayMinutes(preferences.awayMinutes + 1)
            case .toggleMoment(let agent, let moment):
                guard offersAlerts(agent) else { return }
                let wasEnabled = preferences.alertEnabled(bucket: agent.rawValue, moment: moment)
                try notifications.setAlertEnabled(!wasEnabled, bucket: agent.rawValue, moment: moment)
            default: return
            }
            notice = nil
        } catch {
            notice = pendingStop == .pause && action == .togglePaused ? nil
                : SettingsStatus(text: "Couldn’t save Phone settings. Try again.", isError: true)
        }
    }

    @MainActor
    func retryPause() {
        guard let notifications, pendingStop == .pause else { return }
        notice = nil
        try? notifications.retryPendingStop()
    }

    @MainActor
    func askDisconnect(repair: Bool = false) {
        guard let notifications, let targetID = notifications.disconnectTargetID else { return }
        disconnectQuestion = DisconnectQuestion(service: ObjectIdentifier(notifications), targetID: targetID, repair: repair)
    }

    @MainActor
    func disconnect() -> Bool {
        guard currentDisconnectQuestion != nil, let notifications else { return false }
        do {
            try notifications.unpair()
            externalAlertsEnabled = false
            clearPageFeedback()
            return true
        } catch {
            notice = nil
            return false
        }
    }

    func beginTest() -> UUID {
        let attempt = UUID()
        testAttempt = attempt
        testResult = .sending
        notice = nil
        return attempt
    }

    @MainActor
    func queuePairingTest() -> Task<Result<Void, PhoneNotifications.Failure>, Never>? {
        try? notifications?.queueTestAlert()
    }

    @MainActor
    func sendTest(_ attempt: UUID) async {
        guard testAttempt == attempt, let notifications else { return }
        let result: TestResult
        do {
            try await notifications.sendTestAlert()
            result = .sent
        } catch {
            result = .failed
        }
        finishTest(attempt, result: result)
    }

    @MainActor
    func finishPairingTest(_ attempt: UUID, delivery: Task<Result<Void, PhoneNotifications.Failure>, Never>) async {
        let result = await delivery.value
        switch result {
        case .success: finishTest(attempt, result: .sent)
        case .failure: finishTest(attempt, result: .failed)
        }
    }

    private func finishTest(_ attempt: UUID, result: TestResult) {
        guard testAttempt == attempt else { return }
        testAttempt = nil
        testResult = result
        lastFinishedAttempt = attempt
        onTestFinished()
    }
}
