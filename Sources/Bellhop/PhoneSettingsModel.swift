import AppKit
import BellhopSupport
import Observation

enum PhoneSettingsAction: Hashable {
    case setup, restart, manual, copyTopic, confirmPairing, cancelPairing, reload, subscription
    case togglePaused, retryPause, toggleAway, decreaseAway, increaseAway
    case moments(AgentID), toggleMoment(AgentID, SoundMoment), toggleExternalAlerts
    case sendTest, askDisconnect, cancelDisconnect, confirmDisconnect
}

extension PhoneSettingsAction {
    /// True for the controls the configured page draws inside its scrolling list, so one scrolled out
    /// of view cannot be clicked. The pairing steps, the reload retry and the alert switches sit on
    /// pages that do not scroll.
    var inList: Bool {
        switch self {
        case .togglePaused, .toggleAway, .decreaseAway, .increaseAway, .moments, .toggleExternalAlerts,
             .sendTest, .retryPause, .subscription, .askDisconnect, .cancelDisconnect, .confirmDisconnect:
            true
        case .setup, .restart, .manual, .copyTopic, .confirmPairing, .cancelPairing, .reload, .toggleMoment:
            false
        }
    }
}

/// The Phone page's temporary UI state. The notification service owns the saved settings.
@Observable
final class PhoneSettingsModel {
    enum TestResult: Equatable { case sending, sent, failed }

    var notifications: PhoneNotifications?
    private var pairing: PhonePairing?
    private let previewSetup: PhonePairing.State?
    private let onComparison: () -> Void
    private let copy: (String) -> Bool
    let roster: [AgentDescriptor]

    static let externalProvenanceFooter =
        "Sends fixed “Local PR signal” text only, never titles, links, or paths. "
        + "Any process under your Mac user account can post a local signal."

    var externalAlertsEnabled = false
    var confirmingDisconnect = false
    var testResult: TestResult?
    /// The test alert that came back last, sent or failed. A page that scrolls compares it with the attempts
    /// it saw at its last key move to tell a result that arrived after that move.
    private(set) var lastFinishedAttempt: UUID?
    /// The test alert still sending. One dropped by `clearPageFeedback` never comes back.
    var sendingAttempt: UUID? { testAttempt }
    /// Called once a test's result is in place, after `lastFinishedAttempt` names it.
    @ObservationIgnored var onTestFinished: () -> Void = {}
    private(set) var notice: SettingsStatus?
    private(set) var copiedTopic = false

    private var retrySetup: PhonePairing.State?
    @ObservationIgnored private var pendingConfig: RelayConfig?
    @ObservationIgnored private var testAttempt: UUID?

    init(roster: [AgentDescriptor] = AgentDescriptor.all,
         pairing: PhonePairing? = nil, previewSetup: PhonePairing.State? = nil,
         externalAlertsEnabled: Bool = false,
         onComparison: @escaping () -> Void = {},
         copy: @escaping (String) -> Bool = { topic in
             let pasteboard = NSPasteboard.general
             let item = PhoneSettingsModel.topicPasteboardItem(topic)
             pasteboard.clearContents()
             return pasteboard.writeObjects([item])
         }) {
        self.roster = roster
        self.pairing = pairing
        self.previewSetup = previewSetup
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

    /// The rows of `agent`'s alert page, dimmed where it cannot report the moment.
    func momentRows(_ agent: AgentID) -> [MomentListing] {
        roster.first { $0.id == agent }.map(AgentMenu.moments) ?? []
    }

    private func reportedMoments(_ agent: AgentID) -> [SoundMoment] {
        momentRows(agent).filter(\.isAvailable).map(\.moment)
    }

    var rootValue: String {
        guard notifications != nil else { return "Set up" }
        switch state {
        case .unpaired: return "Set up"
        case .unavailable: return "Unavailable"
        case .paired(let preferences):
            guard preferences.paused else { return "On" }
            return pendingStop == nil ? "Paused" : "Paused for now"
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
            case .unpaired: return [.setup]
            case .unavailable:
                switch pendingStop {
                case .pause: return [.retryPause, .reload]
                case .disconnect: return [.askDisconnect, .reload]
                case nil:
                    if pairingNeedsVerification { return [.askDisconnect, .reload] }
                    return notifications == nil ? [] : [.reload]
                }
            case .paired(let preferences): return deliveryActions(preferences)
            }
        case .phoneAlerts(let agent):
            guard preferences != nil, offersAlerts(agent) else { return [] }
            return reportedMoments(agent).map { .toggleMoment(agent, $0) }
        case .phoneSubscription:
            return subscription == nil ? [] : [.copyTopic]
        case .phonePairing:
            switch setupState {
            case .idle, .failed: return [.restart, .manual, .cancelPairing]
            case .preparing, .scan: return [.manual, .cancelPairing]
            case .compare: return [.confirmPairing, .manual, .cancelPairing]
            case .manual: return [.copyTopic, .confirmPairing, .cancelPairing]
            }
        default: return []
        }
    }

    private func deliveryActions(_ preferences: PhoneNotifications.Preferences) -> [PhoneSettingsAction] {
        var actions: [PhoneSettingsAction] = [.togglePaused, .toggleAway]
        if preferences.onlyWhenAway {
            if preferences.awayMinutes > 1 { actions.append(.decreaseAway) }
            if preferences.awayMinutes < Int.max { actions.append(.increaseAway) }
        }
        actions += alertRows.filter(\.isAvailable).map { .moments($0.id) }
        actions.append(.toggleExternalAlerts)
        if pendingStop == .pause {
            actions.append(.retryPause)
        } else if !preferences.paused, testResult != .sending {
            actions.append(.sendTest)
        }
        return actions + [.subscription, .askDisconnect]
    }

    func summary(for agent: AgentID, preferences: PhoneNotifications.Preferences) -> String {
        let reported = reportedMoments(agent)
        let moments = reported.filter { preferences.alertEnabled(bucket: agent.rawValue, moment: $0) }
        switch moments.count {
        case 0: return "Off"
        case reported.count: return "All alerts"
        default: return moments.map(\.label).joined(separator: ", ")
        }
    }

    @MainActor
    func startPairing(manually: Bool = false) {
        clearPairing()
        let service = pairing ?? PhonePairing()
        pairing = service
        service.onComparison = onComparison
        if manually { service.startManual() } else { service.startQR() }
    }

    @MainActor
    func clearPairing() {
        pairing?.cancel()
        pendingConfig = nil
        retrySetup = nil
        copiedTopic = false
        notice = nil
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
        testAttempt = nil
        testResult = nil
        notice = nil
    }

    func dismissDisconnect() {
        confirmingDisconnect = false
        notice = nil
    }

    @MainActor
    func reload() {
        let checkingSavedPairing = pairingNeedsVerification
        notifications?.reload()
        if checkingSavedPairing, case .paired = state, pendingStop == nil {
            notice = SettingsStatus(text: "Pairing loaded. Send a test alert to check delivery.", isError: false)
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
                guard offersAlerts(agent), reportedMoments(agent).contains(moment) else { return }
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
        lastFinishedAttempt = attempt
        onTestFinished()
    }
}
