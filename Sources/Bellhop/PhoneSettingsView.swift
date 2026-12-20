import AppKit
import SwiftUI

struct PhoneSettingsPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        MenuPage {
            switch model.phone.state {
            case .unpaired:
                command("Connect iPhone", action: .connectCompanion, place: .first, chevron: true)
                command("Set up ntfy alerts", action: .setup, place: .last, chevron: true)
            case .unavailable:
                unavailable
            case .paired(let preferences):
                if let status = model.phone.companionStatus {
                    companion(preferences, status: status)
                } else {
                    delivery(preferences)
                    moments(preferences)
                    externalSignals
                    device(preferences)
                }
                if let status = model.phone.deliveryStatus { PhoneStatusLine(status: status) }
            }
        }
    }

    private var browsing: Bool { !model.phone.confirmingDisconnect }

    private func companion(_ preferences: PhoneNotifications.Preferences, status: CompanionStatus) -> some View {
        VStack(spacing: 0) {
            PhoneSwitchRow(title: "Pause iPhone alerts and approvals", on: preferences.paused, action: .togglePaused, ui: ui,
                           place: .only, enabled: browsing && model.phone.pendingStop == nil)
            SettingsGroupFooter(text: preferences.paused
                                ? "Resume on this Mac to receive private alerts on your iPhone."
                                : "Lock-screen alerts contain no project names, prompts, or reply buttons.")
            companionProgress(status)
            if status == .ready { companionApprovals(preferences) }
            companionDevice
        }
    }

    private func companionProgress(_ status: CompanionStatus) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Private alerts").accessibilityAddTraits(.isHeader)
            SettingsRow(place: .only) {
                if status == .practicing {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Text(status.title).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 8)
                if status == .needsPractice || status == .practiceFailed {
                    PhoneButton(status == .practiceFailed ? "Retry practice" : "Send practice alert",
                                action: .practiceCompanion, ui: ui,
                                enabled: browsing && model.phone.canPracticeCompanion)
                }
            }
            SettingsGroupFooter(text: status.detail)
        }
    }

    private func companionApprovals(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Approve from iPhone").accessibilityAddTraits(.isHeader)
            ForEach(Array(PhoneAlertAgent.allCases.enumerated()), id: \.element) { index, agent in
                let place = RowPlace(index, of: PhoneAlertAgent.allCases.count)
                let action = model.phone.companionApprovalAction(for: agent)
                if action == .retryCompanionApprovalOff(agent) {
                    command("Retry turning off \(agent.label) approval", action: .retryCompanionApprovalOff(agent),
                            place: place, value: "Off for now", enabled: browsing)
                } else {
                    PhoneSwitchRow(title: agent.label, accessibilityTitle: "Approve \(agent.label) requests from iPhone",
                                   on: preferences.approvalEnabled(bucket: agent.rawValue),
                                   action: .toggleCompanionApproval(agent), ui: ui,
                                   place: place, enabled: browsing && action != nil)
                }
            }
            SettingsGroupFooter(text: "Eligible reads and edits can reach your iPhone while you’re away. Shell commands stay on this Mac.")
        }
    }

    private var companionDevice: some View {
        VStack(spacing: 0) {
            if model.phone.confirmingDisconnect {
                disconnectQuestion(place: .only)
            } else if model.phone.pendingStop == .pause {
                command("Retry saving pause", action: .retryPause, place: .first)
                command("Disconnect iPhone…", action: .askDisconnect, place: .last)
            } else if model.phone.pendingStop == .disconnect {
                command("Retry disconnect…", action: .askDisconnect)
            } else {
                command("Pair again…", action: .askRepairCompanion, place: .first)
                command("Disconnect iPhone…", action: .askDisconnect, place: .last)
            }
        }
        .padding(.top, 16)
    }

    private var unavailable: some View {
        VStack(spacing: 0) {
            if model.phone.confirmingDisconnect {
                disconnectQuestion(place: .only)
            } else {
                switch model.phone.pendingStop {
                case .pause:
                    command("Retry saving pause", action: .retryPause, place: .first)
                    command("Reload Phone settings", action: .reload, place: .last)
                case .disconnect:
                    command("Retry disconnect…", action: .askDisconnect, place: .first)
                    command("Reload Phone settings", action: .reload, place: .last)
                case nil:
                    if model.phone.pairingNeedsVerification {
                        command("Disconnect…", action: .askDisconnect, place: .first)
                        command("Reload Phone settings", action: .reload, place: .last)
                    } else if model.phone.notifications != nil {
                        command("Retry", action: .reload)
                    }
                }
            }
            PhoneStatusLine(status: model.phone.deliveryStatus
                            ?? SettingsStatus(text: "Phone settings are unavailable.", isError: true))
        }
    }

    private func delivery(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            PhoneSwitchRow(title: "Pause phone alerts", on: preferences.paused, action: .togglePaused,
                           ui: ui, place: .first, enabled: browsing)
            PhoneSwitchRow(title: "Only when I’m away", on: preferences.onlyWhenAway, action: .toggleAway,
                           ui: ui, place: preferences.onlyWhenAway ? .middle : .last, enabled: browsing)
            if preferences.onlyWhenAway {
                awayThreshold(preferences.awayMinutes)
                SettingsGroupFooter(text: "Locking this Mac or putting the display to sleep counts as away immediately.")
            } else {
                SettingsGroupFooter(text: "Alerts can arrive while you’re using this Mac.")
            }
        }
    }

    private func awayThreshold(_ minutes: Int) -> some View {
        SettingsRow(place: .last) {
            Text("Idle delay")
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .accessibilityValue(minutes == 1 ? "1 minute" : "\(minutes) minutes")
            Spacer(minLength: SettingsGrid.gap)
            Text("\(minutes) min")
                .font(.system(size: 13))
                .foregroundStyle(Theme.text2)
                .monospacedDigit()
                .accessibilityHidden(true)
                .padding(.trailing, SettingsGrid.gap)
            PhoneButton("−", accessibilityLabel: "Decrease idle time", action: .decreaseAway,
                        ui: ui, enabled: browsing && minutes > 1)
            PhoneButton("+", accessibilityLabel: "Increase idle time", action: .increaseAway,
                        ui: ui, enabled: browsing && minutes < Int.max)
        }
    }

    private func moments(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Alert me when").accessibilityAddTraits(.isHeader)
            ForEach(Array(PhoneAlertAgent.allCases.enumerated()), id: \.element) { index, agent in
                command(agent.label, action: .moments(agent), place: RowPlace(index, of: PhoneAlertAgent.allCases.count),
                        value: model.phone.summary(for: agent, preferences: preferences), chevron: true,
                        enabled: browsing)
            }
        }
    }

    private var externalSignals: some View {
        VStack(spacing: 0) {
            PhoneSwitchRow(title: "External signals", on: model.phone.externalAlertsEnabled,
                           action: .toggleExternalAlerts, ui: ui, place: .only, enabled: browsing)
            SettingsGroupFooter(text: PhoneSettingsModel.externalProvenanceFooter)
        }
        .padding(.top, 16)
    }

    private func device(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            if model.phone.pendingStop == .pause {
                command("Retry saving pause", action: .retryPause, place: .first, enabled: browsing)
            } else {
                command(testTitle, action: .sendTest, place: .first,
                        enabled: browsing && !preferences.paused && model.phone.testResult != .sending)
            }
            command("Subscription details", action: .subscription, place: .middle, chevron: true, enabled: browsing)
            if model.phone.confirmingDisconnect {
                disconnectQuestion(place: .last)
            } else {
                let title = model.phone.pendingStop == .disconnect ? "Retry disconnect…" : "Disconnect…"
                command(title, action: .askDisconnect, place: .last)
            }
        }
        .padding(.top, 16)
    }

    private func disconnectQuestion(place: RowPlace) -> some View {
        SettingsRow(height: 48, place: place) {
            Text(model.phone.confirmingRepair ? "Replace this iPhone pairing?" : "Stop sending alerts to this phone?")
                .font(.system(size: 13)).foregroundStyle(Theme.text1)
                .modifier(MovesVoiceOverHere())
            Spacer(minLength: 8)
            PhoneButton("Cancel", action: .cancelDisconnect, ui: ui)
            PhoneButton(model.phone.confirmingRepair ? "Pair again" : "Disconnect", action: .confirmDisconnect, ui: ui)
                .padding(.leading, 8)
        }
    }

    private var testTitle: String {
        switch model.phone.testResult {
        case .sending: return "Sending…"
        case .failed: return "Retry test alert"
        default: return "Send test alert"
        }
    }

    private func command(_ title: String, action: PhoneSettingsAction, place: RowPlace = .only, value: String? = nil,
                         chevron: Bool = false, enabled: Bool = true) -> some View {
        let target = SettingsAction.phone(action)
        let hot = enabled && ui.isHot(target)
        return SettingsRow(height: chevron ? SettingsMetrics.playRowHeight : SettingsMetrics.rowHeight,
                           place: place, hot: hot) {
            Text(title).font(.system(size: 13)).foregroundStyle(enabled ? Theme.text1 : Theme.text3)
            Spacer(minLength: 8)
            if let value {
                Text(value).font(.system(size: 13)).foregroundStyle(Theme.text2)
            }
            if chevron { SettingsChevron().padding(.leading, 8).accessibilityHidden(true) }
        }
        .phoneTarget(target, enabled: enabled)
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "")
    }
}

private extension CompanionStatus {
    var title: String {
        switch self {
        case .waitingForSubscription: "Waiting for iPhone"
        case .needsPractice: "Practice available"
        case .practicing: "Waiting for practice reply"
        case .practiceFailed: "Practice failed"
        case .ready: "iPhone ready"
        case .subscriptionExpired: "Alert access expired"
        }
    }

    var detail: String {
        switch self {
        case .waitingForSubscription:
            "Open Bellhop from your iPhone Home Screen and enable alerts. If permission is blocked, follow the in-app instructions."
        case .needsPractice, .practicing:
            "Open the practice alert on iPhone, review the harmless example and tap Allow."
        case .practiceFailed:
            "Check that iPhone alerts are enabled and both devices are online, then retry."
        case .ready:
            "This Mac verified the practice reply."
        case .subscriptionExpired:
            "Open Bellhop on your iPhone to enable alerts again. If it can’t reconnect, pair again."
        }
    }
}

struct PhoneAlertMomentsPage: View {
    let model: SettingsModel
    let ui: IslandUI
    let agent: PhoneAlertAgent

    var body: some View {
        MenuPage {
            if let preferences = model.phone.preferences {
                VStack(spacing: 0) {
                    ForEach(Array(SoundMoment.allCases.enumerated()), id: \.element) { index, moment in
                        PhoneSwitchRow(title: moment.label, accessibilityTitle: "\(agent.label), \(moment.label)",
                                       on: preferences.alertEnabled(bucket: agent.rawValue, moment: moment),
                                       action: .toggleMoment(agent, moment), ui: ui,
                                       place: RowPlace(index, of: SoundMoment.allCases.count), moment: moment)
                    }
                }
            }
            if let notice = model.phone.notice { PhoneStatusLine(status: notice) }
        }
    }
}

private struct PhoneSwitchRow: View {
    let title: String
    var accessibilityTitle: String?
    let on: Bool
    let action: PhoneSettingsAction
    let ui: IslandUI
    let place: RowPlace
    var moment: SoundMoment?
    var enabled = true

    var body: some View {
        let target = SettingsAction.phone(action)
        SettingsRow(place: place, hot: enabled && ui.isHot(target), ruleFrom: moment == nil
                    ? SettingsGrid.marginEdge : SettingsGrid.markEdge) {
            if let moment {
                SettingsDot(color: SettingsTint.moment(moment))
                    .frame(width: SettingsGrid.mark).padding(.trailing, SettingsGrid.gap)
                    .accessibilityHidden(true)
            }
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            SettingsSwitch(on: on, dim: !enabled)
                .frame(width: 44, height: 32, alignment: .trailing)
        }
        .phoneTarget(target, enabled: enabled, isToggle: true)
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityValue(on ? "On" : "Off")
    }
}

struct PhoneButton: View {
    let title: String
    var accessibilityTitle: String?
    let action: PhoneSettingsAction
    let ui: IslandUI
    var enabled: Bool
    var primary: Bool

    init(_ title: String, accessibilityLabel: String? = nil, action: PhoneSettingsAction,
         ui: IslandUI, enabled: Bool = true, primary: Bool = false) {
        self.title = title
        accessibilityTitle = accessibilityLabel
        self.action = action
        self.ui = ui
        self.enabled = enabled
        self.primary = primary
    }

    var body: some View {
        let target = SettingsAction.phone(action)
        let hot = enabled && ui.isHot(target)
        Group {
            if primary {
                SettingsSmallPrimaryButton(label: title, hot: hot)
            } else {
                SettingsGroupButton(label: title, hot: hot)
            }
        }
        .overlay {
            if hot {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.text2, lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(minWidth: 44, minHeight: 32)
        .opacity(enabled ? 1 : 0.4)
        .phoneTarget(target, enabled: enabled)
        .accessibilityLabel(accessibilityTitle ?? title)
    }
}

struct PhoneStatusLine: View {
    let status: SettingsStatus
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        Text(status.text)
            .font(.system(size: 11))
            .foregroundStyle(status.isError ? AnyShapeStyle(Phase.error.tint) : AnyShapeStyle(Theme.text2))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.top, 6)
            .onChange(of: status, initial: true) { _, status in
                guard !snapshot, let app = NSApp else { return }
                NSAccessibility.post(element: app, notification: .announcementRequested,
                                     userInfo: [.announcement: status.text,
                                                .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
    }
}

private extension View {
    @ViewBuilder
    func phoneTarget(_ action: SettingsAction, enabled: Bool, isToggle: Bool = false) -> some View {
        if enabled {
            contentShape(Rectangle()).settingsTarget(action, isToggle: isToggle)
        } else {
            self
        }
    }
}
