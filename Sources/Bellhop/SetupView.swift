import SwiftUI

struct SetupGuideView: View {
    let guide: SetupGuide
    let ui: IslandUI
    var icons: AgentIcons = .shared

    var body: some View {
        VStack(spacing: 0) {
            if let receipt = guide.receipt {
                success(receipt)
            } else {
                lead
                ForEach(Array(guide.rows.enumerated()), id: \.element.agent) { index, row in
                    SetupRowView(row: row, place: RowPlace(index, of: guide.rows.count + (guide.login == nil ? 0 : 1)),
                                 ui: ui, icons: icons)
                }
            }
            if let login = guide.login {
                SetupLoginRowView(row: login, place: .last, ui: ui)
            }
            if guide.receipt == nil { footer }
        }
    }

    private func success(_ receipt: SetupReceipt) -> some View {
        var format = Date.FormatStyle.dateTime.hour().minute().locale(RowLabels.clockLocale)
        format.timeZone = RowLabels.clockTimeZone
        let time = receipt.time.formatted(format)
        let phone = IslandTarget.setup(.connectPhone)
        let done = IslandTarget.setup(.done)
        return SettingsRow(height: SetupLayout.success, place: guide.login == nil ? .only : .first,
                           ruleFrom: SettingsGrid.tileEdge) {
            SettingsTile(symbol: "checkmark", fill: Theme.fillTile).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Receiving events")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.text1)
                Text("\(SystemRows.name(receipt.agent)) · \(time)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
            }
            .padding(.leading, 12)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            SettingsGroupButton(label: "Connect iPhone", hot: ui.hovered == phone)
                .accessibilityHint("Optional. Opens Phone setup.")
                .islandTarget(phone)
                .id(phone)
            SettingsSmallPrimaryButton(label: "Done", hot: ui.hovered == done)
                .islandTarget(done)
                .id(done)
                .padding(.leading, 8)
        }
    }

    private var lead: some View {
        guide.lead.reduce(Text("")) { text, piece in
            text + Text(piece.text).font(piece.mono ? Theme.mono(12) : .system(size: 13))
        }
        .foregroundStyle(Theme.text1)
        .lineLimit(1)
        .modifier(MovesVoiceOverOnChange(value: guide.leadText))
        .padding(.horizontal, SettingsGrid.pad)
        .frame(maxWidth: .infinity, minHeight: SetupLayout.lead, maxHeight: SetupLayout.lead, alignment: .leading)
    }

    private var footer: some View {
        let target = IslandTarget.setup(guide.link.action)
        let hot = ui.hovered == target
        return HStack(spacing: 6) {
            Text(guide.footer)
                .foregroundStyle(guide.footerIsProblem ? Theme.text2 : Theme.text3)
                .lineLimit(1)
            HStack(spacing: 3) {
                Text(guide.link.label)
                Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .lineLimit(1)
            .padding(.leading, 2)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .accessibilityLabel(guide.link.label)
            .accessibilityHint("Opens the README in your browser")
            .islandTarget(target)
            .id(target)
            Spacer(minLength: 0)
            if guide.canRescan {
                let rescan = IslandTarget.setup(.rescan)
                Text("Rescan")
                    .foregroundStyle(ui.hovered == rescan ? Theme.text1 : Theme.text2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(HoverFill(hot: ui.hovered == rescan, radius: 6))
                    .islandTarget(rescan)
                    .id(rescan)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, SettingsGrid.pad)
        .padding(.top, 3)
        .frame(maxWidth: .infinity, minHeight: SetupLayout.footer, maxHeight: SetupLayout.footer, alignment: .topLeading)
    }
}

private struct SetupRowView: View {
    let row: SetupRow
    let place: RowPlace
    let ui: IslandUI
    let icons: AgentIcons

    var body: some View {
        // Only the button is a target: a stray click on a 540 pt row must not edit a settings file.
        SettingsRow(height: SetupLayout.row, place: place, ruleFrom: SettingsGrid.tileEdge) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                status
            }
            .padding(.leading, 12)
            .accessibilityElement(children: .combine)
            .accessibilityValue(row.control == .connected ? "Connected" : "")
            Spacer(minLength: 12)
            control
        }
    }

    @ViewBuilder
    private var icon: some View {
        if icons.found(agent: row.agent.rawValue) != nil {
            HarnessIcon(agent: row.agent.rawValue, size: 24, icons: icons)
        } else {
            SettingsTile(symbol: AgentIcon.fallbackSymbol(agent: row.agent.rawValue), fill: Theme.fillTile)
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            if let dot = row.dot { SettingsDot(color: SettingsTint.dot(dot)) }
            Text(row.status)
                .font(.system(size: 11))
                .foregroundStyle(row.level == .secondary ? Theme.text2 : Theme.text3)
                .lineLimit(1)
                // A long CODEX_HOME path gives up its middle, so "and trusted" stays readable.
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private var control: some View {
        switch row.control {
        case .none:
            EmptyView()
        case .connected:
            HStack(spacing: 5) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                Text("Connected").font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(Theme.text2)
            .accessibilityHidden(true)
        case .button(let kind, let style, let live):
            let target = IslandTarget.setup(.connect(row.agent))
            let hot = live && ui.hovered == target
            let drawn = Group {
                switch style {
                case .primary: SettingsSmallPrimaryButton(label: kind.label, hot: hot)
                case .group: SettingsGroupButton(label: kind.label, hot: hot)
                }
            }
            if live {
                drawn
                    .accessibilityLabel(row.controlLabel ?? kind.label)
                    .islandTarget(target)
                    .id(target)
            } else {
                drawn.opacity(0.4).accessibilityHidden(true)
            }
        }
    }
}

/// Open at Login: a tile, the words, and the settings switch. The whole switch is the target.
private struct SetupLoginRowView: View {
    let row: SetupLoginRow
    let place: RowPlace
    let ui: IslandUI

    var body: some View {
        let target = IslandTarget.setup(.toggleLogin)
        SettingsRow(height: SetupLayout.row, place: place, hot: ui.hovered == target, ruleFrom: SettingsGrid.tileEdge) {
            SettingsTile(symbol: "power", fill: Theme.fillTile).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(SetupLoginRow.name).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                HStack(spacing: 6) {
                    if let dot = row.dot { SettingsDot(color: SettingsTint.dot(dot)) }
                    Text(row.status)
                        .font(.system(size: 11))
                        .foregroundStyle(row.dot == nil ? Theme.text3 : Theme.text2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.leading, 12)
            Spacer(minLength: 12)
            SettingsSwitch(on: row.on)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .accessibilityElement()
                .accessibilityLabel(SetupLoginRow.name)
                .accessibilityValue(row.on ? "on" : "off")
                .accessibilityAddTraits(.isToggle)
                .islandTarget(target)
                .id(target)
        }
    }
}

/// When the lead changes after a command, VoiceOver moves to it. Live only: ImageRenderer drops a view
/// that asks for accessibility focus.
private struct MovesVoiceOverOnChange: ViewModifier {
    let value: String
    @Environment(\.bellhopSnapshot) private var snapshot
    @AccessibilityFocusState private var focused: Bool

    func body(content: Content) -> some View {
        if snapshot {
            content
        } else {
            content
                .accessibilityFocused($focused)
                .onChange(of: value) {
                    focused = false
                    DispatchQueue.main.async { focused = true }
                }
        }
    }
}
