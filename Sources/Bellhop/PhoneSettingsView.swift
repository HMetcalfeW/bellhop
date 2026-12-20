import AppKit
import BellhopSupport
import SwiftUI

struct PhoneSettingsPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        if case .paired = model.phone.state {
            SettingsScrollList(keyRows: { model.keyRows }, reveal: model.phoneReveal, snapshotAtEnd: model.listAtEnd) {
                configuredContent
            }
        } else {
            MenuPage { phonePage }
        }
    }

    var configuredContent: some View {
        VStack(spacing: 0) {
            if model.route == .phoneAlertSettings {
                if canOpenAlertSettings, let preferences = model.phone.preferences {
                    awaySettings(preferences, followsPause: false)
                    moments(preferences, externalFooter: "Sends a generic iPhone alert for local PR signals. "
                            + "Any process under your Mac user account can post a local signal.")
                }
                if let notice = model.phone.notice { PhoneStatusLine(status: notice) }
            } else {
                phonePage
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var phonePage: some View {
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
                if browsing && model.phone.pendingStop == nil &&
                    (model.phone.canUpgradeCompanion || model.phone.upgradeStatus != nil || preferences.paused) {
                    upgrade(paused: preferences.paused)
                }
                delivery(preferences)
                moments(preferences)
                device(preferences)
            }
            if let status = model.phone.deliveryStatus { PhoneStatusLine(status: status) }
        }
    }

    private var browsing: Bool { !model.phone.confirmingDisconnect }

    private var canOpenAlertSettings: Bool {
        browsing && model.phone.pendingStop == nil && model.phone.companionStatus != nil
    }

    private func upgrade(paused: Bool) -> some View {
        let pending = model.phone.upgradeStatus != nil
        return SettingsRow(height: 52) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Upgrade to Bellhop for iPhone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .accessibilityAddTraits(.isHeader)
                if pending {
                    Text(paused ? "Resume phone alerts to finish setup." : "Finish setup on your iPhone.")
                    Text(paused ? "ntfy stays selected until practice is verified."
                         : "ntfy alerts continue until practice is verified.")
                } else {
                    Text("Private alerts, optional prompt review and your Mac’s theme.")
                    Text(paused ? "Resume phone alerts to set up iPhone."
                         : "ntfy delivers alerts until your practice reply is verified.")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                PhoneButton(pending ? "Resume setup" : "Set up iPhone", action: .upgradeCompanion,
                            ui: ui, enabled: model.phone.canUpgradeCompanion, primary: true)
                if pending {
                    PhoneButton("Cancel setup", action: .cancelUpgrade, ui: ui)
                }
            }
            .fixedSize()
        }
        .padding(.bottom, 8)
    }

    private func companion(_ preferences: PhoneNotifications.Preferences, status: CompanionStatus) -> some View {
        VStack(spacing: 0) {
            PhoneSwitchRow(title: "Pause iPhone alerts and approvals", on: preferences.paused, action: .togglePaused, ui: ui,
                           place: .first, enabled: browsing && model.phone.pendingStop == nil)
            command("Alert settings", action: .alertSettings, place: .last, chevron: true,
                    height: SettingsMetrics.rowHeight, enabled: canOpenAlertSettings)
            SettingsGroupFooter(text: preferences.paused
                                ? "Resume on this Mac to receive private alerts on your iPhone."
                                : "Lock-screen alerts contain no project names, prompts, or reply buttons.")
            PhoneCompanionProgress(status: status, ui: ui, canPractice: browsing && model.phone.canPracticeCompanion)
            if status == .ready { companionApprovals(preferences) }
            companionDevice
        }
    }

    private func companionApprovals(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Approve from iPhone").accessibilityAddTraits(.isHeader)
            ForEach(Array(model.phone.companionApprovalAgents.enumerated()), id: \.element) { index, agent in
                let place = RowPlace(index, of: model.phone.companionApprovalAgents.count)
                let action = model.phone.companionApprovalAction(for: agent)
                if action == .retryCompanionApprovalOff(agent) {
                    command("Retry turning off \(model.phone.label(agent)) approval", action: .retryCompanionApprovalOff(agent),
                            place: place, value: "Off for now", enabled: browsing)
                } else {
                    PhoneSwitchRow(title: model.phone.label(agent), accessibilityTitle: "Approve \(model.phone.label(agent)) requests from iPhone",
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
            awaySettings(preferences, followsPause: true)
        }
    }

    @ViewBuilder
    private func awaySettings(_ preferences: PhoneNotifications.Preferences, followsPause: Bool) -> some View {
        let place: RowPlace = if followsPause {
            preferences.onlyWhenAway ? .middle : .last
        } else {
            preferences.onlyWhenAway ? .first : .only
        }
        PhoneSwitchRow(title: "Only when I’m away", on: preferences.onlyWhenAway, action: .toggleAway,
                       ui: ui, place: place, enabled: browsing)
        if preferences.onlyWhenAway {
            awayThreshold(preferences.awayMinutes)
            SettingsGroupFooter(text: "Locking this Mac or putting the display to sleep counts as away immediately.")
        } else {
            SettingsGroupFooter(text: "Alerts can arrive while you’re using this Mac.")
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

    private func moments(_ preferences: PhoneNotifications.Preferences,
                         externalFooter: String = PhoneSettingsModel.externalProvenanceFooter) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Alert me when").accessibilityAddTraits(.isHeader)
            let rows = model.phone.alertRows
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, listing in
                let place = RowPlace(index, of: rows.count + 1)
                let title = model.phone.label(listing.id)
                if let reason = listing.unavailable {
                    dimmed(title, reason: reason, place: place)
                } else {
                    command(title, action: .moments(listing.id), place: place,
                            value: model.phone.summary(for: listing.id, preferences: preferences), chevron: true,
                            enabled: browsing)
                }
            }
            PhoneSwitchRow(title: "External signals", on: model.phone.externalAlertsEnabled,
                           action: .toggleExternalAlerts, ui: ui, place: .last, enabled: browsing)
            SettingsGroupFooter(text: externalFooter)
        }
    }

    private func dimmed(_ title: String, reason: String, place: RowPlace) -> some View {
        SettingsRow(height: SettingsMetrics.playRowHeight, place: place) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text3)
            Spacer(minLength: 8)
            Text(reason).font(.system(size: 13)).foregroundStyle(Theme.text3).lineLimit(1).truncationMode(.tail)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(SettingsUnavailable.spoken(reason))
    }

    private func device(_ preferences: PhoneNotifications.Preferences) -> some View {
        VStack(spacing: 0) {
            if model.phone.pendingStop == .pause {
                command("Retry saving pause", action: .retryPause, place: .first, enabled: browsing)
            } else {
                command(testTitle, action: .sendTest, place: .first,
                        enabled: browsing && !preferences.paused && model.phone.testResult != .sending)
            }
            command("Subscription details", action: .subscription, place: .middle, chevron: true,
                    height: SettingsMetrics.rowHeight, enabled: browsing)
            if model.phone.confirmingDisconnect {
                disconnectQuestion(place: .last)
            } else {
                let title = model.phone.pendingStop == .disconnect ? "Retry disconnect…" : "Disconnect…"
                command(title, action: .askDisconnect, place: .last)
            }
        }
        .padding(.top, 8)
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
                         chevron: Bool = false, height: CGFloat? = nil, enabled: Bool = true) -> some View {
        let target = SettingsAction.phone(action)
        let hot = enabled && ui.isHot(target)
        return SettingsRow(height: height ?? (chevron ? SettingsMetrics.playRowHeight : SettingsMetrics.rowHeight),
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

struct PhoneCompanionProgress: View {
    let status: CompanionStatus
    let ui: IslandUI
    let canPractice: Bool
    var upgrading = false
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: "Private alerts").accessibilityAddTraits(.isHeader)
            SettingsRow(place: .only) {
                if status == .practicing {
                    Group {
                        if snapshot {
                            Image(systemName: "clock").foregroundStyle(Theme.text2)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .accessibilityHidden(true)
                    .padding(.trailing, 8)
                }
                Text(status.title).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 8)
                if status == .needsPractice || status == .practiceFailed {
                    PhoneButton(status == .practiceFailed ? "Retry practice" : "Send practice alert",
                                action: upgrading ? .practiceUpgrade : .practiceCompanion, ui: ui, enabled: canPractice)
                }
            }
            SettingsGroupFooter(text: upgrading && status == .subscriptionExpired
                                ? "Open Bellhop on your iPhone to enable alerts again. If it can’t reconnect, cancel setup and try again."
                                : status.detail)
        }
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
    let agent: AgentID

    var body: some View {
        MenuPage {
            if let preferences = model.phone.preferences {
                VStack(spacing: 0) {
                    ForEach(Array(SoundMoment.allCases.enumerated()), id: \.element) { index, moment in
                        PhoneSwitchRow(title: moment.label, accessibilityTitle: "\(model.phone.label(agent)), \(moment.label)",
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
