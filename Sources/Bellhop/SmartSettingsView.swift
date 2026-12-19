import SwiftUI

// The three Smart Titles pages, built from the settings kit: the page that picks where the
// inference runs, the Model page and What Gets Sent.
// What every row says comes from `SmartCopy`; what a click does is a `SmartAction` the model
// answers. Colour is never decoration: a dot carries a state's hue, everything else is a Theme grey.
// This file holds layout and drawing only.

// MARK: - Shared pieces

/// One line of a row: a dot (amber needs the user, red stopped) beside words that say the same thing.
private struct SmartDetail: View {
    let line: SmartLine
    var hot = false
    var size: CGFloat = 11

    var body: some View {
        HStack(spacing: 6) {
            if let dot = SystemRows.smartDot(line.tone) { SettingsDot(color: SettingsTint.dot(dot)) }
            Text(line.text)
                .font(.system(size: size))
                .foregroundStyle(line.tone == .neutral ? SettingsText.tertiary(hot: hot) : Theme.text2)
                .lineLimit(1)
        }
    }
}

/// A single-line field on a control fill, for the Model ID and the command's Model. The live field is
/// AppKit (it takes typing focus as the finder's does); a snapshot draws its text.
private struct SmartField: View {
    let model: SettingsModel
    let label: String
    let placeholder: String
    let text: Binding<String>
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        field
            .padding(.horizontal, 8)
            .frame(width: 216, height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.fillControl))
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private var field: some View {
        if snapshot {
            let empty = text.wrappedValue.isEmpty
            Text(empty ? placeholder : text.wrappedValue)
                .font(.system(size: 12))
                .foregroundStyle(empty ? Theme.text3 : Theme.text1)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            SearchField(text: text, placeholder: placeholder, onSubmit: { model.smart.commitDrafts() },
                        onFocus: { model.setTextFocused($0) })
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .nativeRegion(.text)
        }
    }
}

// MARK: - The page

/// Where the inference runs, then the model, a test, today's count and what is sent.
struct SmartSettingsPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let state = model.smart.state
        let providers = SmartCopy.providerRows(state)
        MenuPage {
            VStack(spacing: 0) {
                ForEach(Array(providers.enumerated()), id: \.element.provider) { index, row in
                    SmartProviderRowView(row: row, place: RowPlace(index, of: providers.count), ui: ui)
                }
            }
            SettingsGroupFooter(text: SmartCopy.providerFooter(state))
            VStack(spacing: 0) {
                modelRow(SmartCopy.modelRow(state), state: state)
                actionRow(SmartCopy.sendTestRow(state), action: .smart(.sendTest), place: .middle)
                valueRow(SmartCopy.todayRow(state))
                chevronRow(SmartCopy.whatGetsSentLabel, action: .smart(.openSent), place: .last)
            }
            .padding(.top, 16)
        }
    }

    // MARK: Group 2

    @ViewBuilder
    private func modelRow(_ row: SmartModelFieldRow, state: SmartSettingsState) -> some View {
        switch row.kind {
        case .picker(let value):
            let action = SettingsAction.smart(.openModel)
            let hot = !row.dimmed && ui.isHot(action)
            let drawn = SettingsRow(height: SettingsMetrics.playRowHeight, place: .first, hot: hot) {
                Text(row.label).font(.system(size: 13)).foregroundStyle(row.dimmed ? Theme.text3 : Theme.text1)
                Spacer(minLength: 12)
                if let problem = row.problem { SmartDetail(line: problem, size: 13).padding(.trailing, 8) }
                Text(value).font(.system(size: 13)).foregroundStyle(row.dimmed ? Theme.text3 : Theme.text2).lineLimit(1)
                SettingsChevron().padding(.leading, 8).opacity(row.dimmed ? 0.4 : 1)
            }
            .contentShape(Rectangle())
            .accessibilityLabel(row.label)
            .accessibilityValue(value)
            if row.dimmed { drawn } else { drawn.settingsTarget(action) }
        case .field(let placeholder, _):
            SettingsRow(height: SettingsMetrics.playRowHeight, place: .first) {
                Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 12)
                SmartField(model: model, label: "Model passed to the command", placeholder: placeholder,
                           text: Binding(get: { model.smart.commandModelText },
                                         set: { model.smart.setCommandModelText($0) }))
            }
        case .fixed(let value):
            SettingsRow(height: SettingsMetrics.playRowHeight, place: .first) {
                Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 12)
                Text(value).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func actionRow(_ row: SmartActionRow, action: SettingsAction, place: RowPlace) -> some View {
        let hot = row.enabled && ui.isHot(action)
        let drawn = SettingsRow(height: SettingsMetrics.playRowHeight, place: place, hot: hot) {
            Text(row.label).font(.system(size: 13)).foregroundStyle(row.enabled ? Theme.text1 : Theme.text3)
            Spacer(minLength: 12)
            if let value = row.value { SmartDetail(line: value, size: 13) }
        }
        .contentShape(Rectangle())
        .accessibilityLabel(row.label)
        .accessibilityValue(row.value?.text ?? "")
        if row.enabled { drawn.settingsTarget(action) } else { drawn }
    }

    private func valueRow(_ row: SmartActionRow) -> some View {
        SettingsRow(height: SettingsMetrics.playRowHeight, place: .middle) {
            Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            if let value = row.value { SmartDetail(line: value, size: 13).monospacedDigit() }
        }
        .accessibilityElement(children: .combine)
    }

    private func chevronRow(_ title: String, action: SettingsAction, place: RowPlace) -> some View {
        SettingsRow(height: SettingsMetrics.playRowHeight, place: place, hot: ui.isHot(action)) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            SettingsChevron().accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .settingsTarget(action)
    }
}

/// Off, Claude API, On-Device or Custom Command: a 48 pt row that selects, and a trailing button that is its own target.
private struct SmartProviderRowView: View {
    let row: SmartProviderRow
    let place: RowPlace
    let ui: IslandUI

    /// What the trailing button does, and what VoiceOver calls it.
    private var button: (action: SettingsAction, name: String)? {
        guard let label = row.button else { return nil }
        switch row.provider {
        case .off, .onDevice: return nil
        case .claudeAPI:
            return label == "Remove" ? (.smart(.removeKey), "Remove API key") : (.smart(.pasteKey), "Paste API key")
        case .command:
            return (.smart(.chooseCommand), label == "Change…" ? "Change command" : "Choose command")
        }
    }

    var body: some View {
        let action = SettingsAction.smart(.select(row.provider))
        let hot = !row.dimmed && (ui.isHot(action) || (button.map { ui.isHot($0.action) } ?? false))
        ZStack(alignment: .trailing) {
            let drawn = SettingsRow(height: 48, place: place, hot: hot, ruleFrom: SettingsGrid.markEdge) {
                CheckMark(shown: row.selected)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.system(size: 13)).foregroundStyle(row.dimmed ? Theme.text3 : Theme.text1).lineLimit(1)
                    SmartDetail(line: row.detail, hot: hot)
                }
                .padding(.leading, SettingsGrid.gap)
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
            .accessibilityLabel("\(row.title), \(row.detail.text)")
            .accessibilityAddTraits(row.selected ? .isSelected : [])
            if row.dimmed { drawn } else { drawn.settingsTarget(action) }
            if let button {
                SettingsGroupButton(label: row.button ?? "", hot: ui.isHot(button.action))
                    .accessibilityLabel(button.name)
                    .settingsTarget(button.action)
                    .padding(.trailing, SettingsGrid.pad)
            }
        }
    }
}

// MARK: - The Model page

/// The three current models with their rough cost, then the models the key lists and a Model ID field.
struct SmartModelPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let state = model.smart.state
        let builtIn = SmartCopy.builtInModelRows(state)
        let others = SmartCopy.otherModelRows(state)
        let idRow = SmartCopy.modelIDRow(state)
        MenuPage {
            SettingsList {
                VStack(spacing: 0) {
                    ForEach(Array(builtIn.enumerated()), id: \.element.id) { index, row in
                        SmartModelOptionView(row: row, place: RowPlace(index, of: builtIn.count), ui: ui)
                    }
                    SettingsGroupHeader(title: SmartCopy.otherModelsHeader).accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        ForEach(Array(others.enumerated()), id: \.element.id) { index, row in
                            SmartModelOptionView(row: row, place: index == 0 ? .first : .middle, ui: ui)
                        }
                        modelIDRow(idRow, place: others.isEmpty ? .only : .last)
                    }
                    SettingsGroupFooter(text: SmartCopy.modelFooter(state))
                }
            }
            .scrollRegionViewport(.subMode)
        }
    }

    private func modelIDRow(_ row: SmartModelIDRow, place: RowPlace) -> some View {
        SettingsRow(height: SettingsMetrics.playRowHeight, place: place, ruleFrom: SettingsGrid.marginEdge) {
            Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            if let status = model.smart.modelIDStatus { SmartDetail(line: status, size: 13).padding(.trailing, 8) }
            SmartField(model: model, label: row.label, placeholder: row.placeholder,
                       text: Binding(get: { model.smart.modelIDText }, set: { model.smart.setModelIDText($0) }))
        }
    }
}

private struct SmartModelOptionView: View {
    let row: SmartModelOptionRow
    let place: RowPlace
    let ui: IslandUI

    var body: some View {
        let action = SettingsAction.smart(.chooseModel(row.id))
        let hot = !row.dimmed && ui.isHot(action)
        let drawn = SettingsRow(height: 48, place: place, hot: hot, ruleFrom: SettingsGrid.markEdge) {
            CheckMark(shown: row.selected)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.system(size: 13)).foregroundStyle(row.dimmed ? Theme.text3 : Theme.text1).lineLimit(1)
                Text(row.detail).font(.system(size: 11)).foregroundStyle(SettingsText.tertiary(hot: hot)).lineLimit(1)
            }
            .padding(.leading, SettingsGrid.gap)
            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("\(row.title), \(row.detail)")
        .accessibilityAddTraits(row.selected ? .isSelected : [])
        if row.dimmed { drawn } else { drawn.settingsTarget(action) }
    }
}

// MARK: - What Gets Sent

/// Two groups of plain rows: what is sent and what never is.
struct SmartSentPage: View {
    var body: some View {
        MenuPage {
            group(SmartCopy.sentHeader, SmartCopy.sent)
            group(SmartCopy.neverSentHeader, SmartCopy.neverSent, last: true)
            SettingsGroupFooter(text: SmartCopy.sentFooter)
        }
    }

    private func group(_ header: String, _ rows: [SmartSentRow], last: Bool = false) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: header).accessibilityAddTraits(.isHeader)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                SettingsRow(place: RowPlace(index, of: rows.count)) {
                    Text(row.title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                    Spacer(minLength: 12)
                    Text(row.detail).font(.system(size: 11)).foregroundStyle(Theme.text3).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
