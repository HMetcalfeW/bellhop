import AppKit
import BellhopSupport
import Observation

enum PhoneAlertAgent: String, CaseIterable {
    case claude, codex

    var descriptor: AgentDescriptor {
        switch self {
        case .claude: .claude
        case .codex: .codex
        }
    }

    var label: String { descriptor.shortName }
}

enum PhoneSettingsAction: Hashable {
    case setup, restart, manual, copyTopic, confirmPairing, cancelPairing, reload, subscription
    case togglePaused, retryPause, toggleAway, decreaseAway, increaseAway
    case moments(PhoneAlertAgent), toggleMoment(PhoneAlertAgent, SoundMoment), toggleExternalAlerts
    case sendTest, askDisconnect, cancelDisconnect, confirmDisconnect
    case connectCompanion, startCompanionPairing, continueCompanion, practiceCompanion, askRepairCompanion
    case toggleCompanionApproval(PhoneAlertAgent), retryCompanionApprovalOff(PhoneAlertAgent)
}

/// The Phone page's temporary UI state. The notification service owns the saved settings.
@Observable
final class PhoneSettingsModel {
    enum TestResult: Equatable { case sending, sent, failed }

    var notifications: PhoneNotifications?
    private var pairing: PhonePairing?
    private let previewSetup: PhonePairing.State?
    private let previewCompanionStatus: CompanionStatus?
    private let previewAwaitingPhone: Bool
    private let onComparison: () -> Void
    private let copy: (String) -> Bool

    static let externalProvenanceFooter =
        "Sends fixed “Local PR signal” text only, never titles, links, or paths. "
        + "Any process under your Mac user account can post a local signal."

    var externalAlertsEnabled = false
    var confirmingDisconnect = false
    var confirmingRepair = false
    var testResult: TestResult?
    var setCompanionApproval: ((PhoneAlertAgent, Bool) -> Void)?
    var companionApprovalNotice: SettingsStatus?
    private(set) var notice: SettingsStatus?
    private(set) var copiedTopic = false
    private(set) var pairingCompanion: Bool

    private var retrySetup: PhonePairing.State?
    @ObservationIgnored private var pendingConfig: RelayConfig?
    @ObservationIgnored private var testAttempt: UUID?

    init(pairing: PhonePairing? = nil, previewSetup: PhonePairing.State? = nil,
         previewCompanionStatus: CompanionStatus? = nil,
         previewCompanionPairing: Bool = false, previewAwaitingPhone: Bool = false,
         externalAlertsEnabled: Bool = false,
         onComparison: @escaping () -> Void = {},
         copy: @escaping (String) -> Bool = { topic in
             let pasteboard = NSPasteboard.general
             let item = PhoneSettingsModel.topicPasteboardItem(topic)
             pasteboard.clearContents()
             return pasteboard.writeObjects([item])
         }) {
        self.pairing = pairing
        self.previewSetup = previewSetup
        self.previewCompanionStatus = previewCompanionStatus
        self.previewAwaitingPhone = previewAwaitingPhone
        self.pairingCompanion = previewCompanionPairing
        self.externalAlertsEnabled = externalAlertsEnabled
        self.onComparison = onComparison
        self.copy = copy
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

    var companionStatus: CompanionStatus? {
        if let previewCompanionStatus { return previewCompanionStatus }
        guard let notifications else { return nil }
        return MainActor.assumeIsolated { notifications.companionStatus }
    }

    var awaitingCompanion: Bool {
        if previewAwaitingPhone { return true }
        guard let pairing else { return false }
        return MainActor.assumeIsolated { pairing.isAwaitingCompanion }
    }

    var finishedCompanionPairing: Bool {
        pairingCompanion && setupState == .idle && (companionStatus != nil || pairingNeedsVerification)
    }

    var canPracticeCompanion: Bool {
        guard preferences?.paused == false, pendingStop == nil else { return false }
        return companionStatus == .needsPractice || companionStatus == .practiceFailed
    }

    func companionApprovalAction(for agent: PhoneAlertAgent) -> PhoneSettingsAction? {
        guard companionStatus == .ready, pendingStop == nil, let preferences, setCompanionApproval != nil else {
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
            return state == .unpaired ? [.startCompanionPairing, .setup] : [.continueCompanion]
        case .phoneAlerts(let agent):
            return preferences == nil ? [] : SoundMoment.allCases.map { .toggleMoment(agent, $0) }
        case .phoneSubscription:
            return subscription == nil ? [] : [.copyTopic]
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
        if finishedCompanionPairing { return [.continueCompanion] }
        guard state == .unpaired else { return [.cancelPairing] }
        switch setupState {
        case .idle, .failed: return [.restart, .cancelPairing]
        case .preparing, .scan, .manual: return [.cancelPairing]
        case .compare: return awaitingCompanion ? [.cancelPairing] : [.confirmPairing, .cancelPairing]
        }
    }

    private func companionActions() -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = pendingStop == nil ? [.togglePaused] : []
        if canPracticeCompanion { actions.append(.practiceCompanion) }
        actions += PhoneAlertAgent.allCases.compactMap { companionApprovalAction(for: $0) }
        if pendingStop == .pause { actions.append(.retryPause) }
        if pendingStop == nil { actions.append(.askRepairCompanion) }
        return actions + [.askDisconnect]
    }

    private func deliveryActions(_ preferences: PhoneNotifications.Preferences) -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = [.togglePaused, .toggleAway]
        if preferences.onlyWhenAway {
            if preferences.awayMinutes > 1 { actions.append(.decreaseAway) }
            if preferences.awayMinutes < Int.max { actions.append(.increaseAway) }
        }
        actions += PhoneAlertAgent.allCases.map { .moments($0) }
        actions.append(.toggleExternalAlerts)
        if pendingStop == .pause {
            actions.append(.retryPause)
        } else if !preferences.paused, testResult != .sending {
            actions.append(.sendTest)
        }
        return actions + [.subscription, .askDisconnect]
    }

    func summary(for agent: PhoneAlertAgent, preferences: PhoneNotifications.Preferences) -> String {
        let moments = SoundMoment.allCases.filter { preferences.alertEnabled(bucket: agent.rawValue, moment: $0) }
        switch moments.count {
        case 0: return "Off"
        case SoundMoment.allCases.count: return "All alerts"
        default: return moments.map(\.label).joined(separator: ", ")
        }
    }

    @MainActor
    func startPairing(manually: Bool = false, companion: Bool = false) {
        clearPairing()
        let service = pairing ?? PhonePairing()
        pairing = service
        pairingCompanion = companion
        service.onComparison = onComparison
        if companion {
            service.startCompanion()
        } else if manually {
            service.startManual()
        } else {
            service.startQR()
        }
    }

    @MainActor
    func clearPairing() {
        pairing?.cancel()
        pairingCompanion = false
        pendingConfig = nil
        retrySetup = nil
        copiedTopic = false
        notice = nil
    }

    @MainActor
    func confirmCompanionPairing() {
        guard pairingCompanion, !awaitingCompanion, let notifications else { return }
        pairing?.confirmCompanion(using: notifications)
    }

    @MainActor
    func startCompanionPractice() {
        guard canPracticeCompanion else { return }
        notifications?.startCompanionPractice()
    }

    @MainActor
    func updateCompanionApproval(_ action: PhoneSettingsAction, for agent: PhoneAlertAgent) {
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
        if route == .phoneSubscription, let subscription {
            setup = subscription
        } else if case .manual(let manualSetup) = setupState {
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
        confirmingDisconnect = false
        confirmingRepair = false
        testAttempt = nil
        testResult = nil
        notice = nil
        companionApprovalNotice = nil
    }

    func dismissDisconnect() {
        confirmingDisconnect = false
        confirmingRepair = false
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
    func disconnect() {
        guard let notifications else { return }
        do {
            try notifications.unpair()
            externalAlertsEnabled = false
            clearPageFeedback()
        } catch {
            notice = nil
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
    }
}
