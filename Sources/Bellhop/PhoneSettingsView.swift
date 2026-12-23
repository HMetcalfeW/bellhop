import AppKit
import BellhopSupport
import SwiftUI

struct PhoneSettingsPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        if case .paired = model.phone.state {
            // The paired page is taller than the panel once every agent has a row, so it scrolls.
            SettingsScrollList(keyRows: { model.keyRows }, reveal: model.phoneReveal, snapshotAtEnd: model.listAtEnd) {
                configuredContent
            }
        } else {
            MenuPage {
                switch model.phone.state {
                case .unpaired:
                    command("Set up phone alerts", action: .setup, chevron: true)
                    SettingsGroupFooter(text: "Get a notification when Claude or Codex needs you, finishes, or hits an error.")
                case .unavailable:
                    unavailable
                case .paired:
                    EmptyView()
                }
            }
        }
    }

    /// The paired page's rows, under the page's top inset and between its side margins.
    var configuredContent: some View {
        VStack(spacing: 0) {
            if let preferences = model.phone.preferences {
                delivery(preferences)
                moments(preferences)
                externalSignals
                device(preferences)
            }
            if let status = model.phone.deliveryStatus { PhoneStatusLine(status: status) }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    private var browsing: Bool { !model.phone.confirmingDisconnect }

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
            let rows = model.phone.alertRows
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, listing in
                let place = RowPlace(index, of: rows.count)
                let title = model.phone.label(listing.id)
                if let reason = listing.unavailable {
                    PhoneDimmedRow(title: title, reason: reason, place: place, height: SettingsMetrics.playRowHeight)
                } else {
                    command(title, action: .moments(listing.id), place: place,
                            value: model.phone.summary(for: listing.id, preferences: preferences), chevron: true,
                            enabled: browsing)
                }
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
            Text("Stop sending alerts to this phone?")
                .font(.system(size: 13)).foregroundStyle(Theme.text1)
                .modifier(MovesVoiceOverHere())
            Spacer(minLength: 8)
            PhoneButton("Cancel", action: .cancelDisconnect, ui: ui)
            PhoneButton("Disconnect", action: .confirmDisconnect, ui: ui)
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

struct PhoneAlertMomentsPage: View {
    let model: SettingsModel
    let ui: IslandUI
    let agent: AgentID

    var body: some View {
        MenuPage {
            if let preferences = model.phone.preferences {
                VStack(spacing: 0) {
                    let rows = model.phone.momentRows(agent)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, listing in
                        let moment = listing.moment
                        let spoken = "\(model.phone.label(agent)), \(moment.label)"
                        let place = RowPlace(index, of: rows.count)
                        if let reason = listing.unavailable {
                            PhoneDimmedRow(title: moment.label, accessibilityTitle: spoken, reason: reason,
                                           place: place, moment: moment)
                        } else {
                            PhoneSwitchRow(title: moment.label, accessibilityTitle: spoken,
                                           on: preferences.alertEnabled(bucket: agent.rawValue, moment: moment),
                                           action: .toggleMoment(agent, moment), ui: ui, place: place, moment: moment)
                        }
                    }
                }
            }
            if let notice = model.phone.notice { PhoneStatusLine(status: notice) }
        }
    }
}

/// A row for something that cannot be switched: its name and why, with no target. A moment keeps its
/// dot, in grey, so its title lines up with the switch rows and it does not read as a state.
private struct PhoneDimmedRow: View {
    let title: String
    var accessibilityTitle: String?
    let reason: String
    let place: RowPlace
    var height = SettingsMetrics.rowHeight
    var moment: SoundMoment?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        SettingsRow(height: height, place: place,
                    ruleFrom: moment == nil ? SettingsGrid.marginEdge : SettingsGrid.markEdge) {
            if moment != nil {
                SettingsDot(color: Theme.text3.color(increased: contrast == .increased))
                    .frame(width: SettingsGrid.mark).padding(.trailing, SettingsGrid.gap)
                    .accessibilityHidden(true)
            }
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text3)
            Spacer(minLength: 8)
            Text(reason).font(.system(size: 13)).foregroundStyle(Theme.text3).lineLimit(1).truncationMode(.tail)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityValue(SettingsUnavailable.spoken(reason))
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
