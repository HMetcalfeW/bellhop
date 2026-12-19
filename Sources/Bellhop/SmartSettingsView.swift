import SwiftUI

// The three Smart Titles pages, built from the settings kit: the page that picks where the
// inference runs, the Model page and Data & Privacy.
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

/// Source setup and activation, followed by controls for the active source.
struct SmartSettingsPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let state = model.smart.state
        let providers = SmartCopy.providerRows(state)
        MenuPage {
            SettingsGroupHeader(title: SmartCopy.activeSource(state)).accessibilityAddTraits(.isHeader)
            if state.provider == .off {
                SettingsGroupFooter(text: SmartCopy.privacyDetail(.off)).padding(.bottom, 8)
            }
            VStack(spacing: 0) {
                ForEach(Array(providers.enumerated()), id: \.element.provider) { index, row in
                    SmartProviderRowView(row: row, place: RowPlace(index, of: providers.count), ui: ui)
                }
            }
            VStack(spacing: 0) {
                if let row = SmartCopy.modelRow(state) {
                    modelRow(row)
                    actionRow(SmartCopy.sendTestRow(state), action: .smart(.sendTest), place: .middle)
                    valueRow(SmartCopy.todayRow(state))
                }
                chevronRow(SmartCopy.whatGetsSentLabel, action: .smart(.openSent), place: state.isReady ? .last : .only)
            }
            .padding(.top, 12)
        }
    }

    // MARK: Group 2

    @ViewBuilder
    private func modelRow(_ row: SmartModelFieldRow) -> some View {
        switch row.kind {
        case .picker(let value):
            let action = SettingsAction.smart(.openModel)
            SettingsRow(place: .first, hot: ui.isHot(action)) {
                Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 12)
                if let problem = row.problem { SmartDetail(line: problem, size: 13).padding(.trailing, 8) }
                Text(value).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
                SettingsChevron().padding(.leading, 8).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .accessibilityLabel(row.label)
            .accessibilityValue(value)
            .settingsTarget(action)
        case .field(let placeholder, _):
            SettingsRow(place: .first) {
                Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
                Spacer(minLength: 12)
                SmartField(model: model, label: "Model passed to the command", placeholder: placeholder,
                           text: Binding(get: { model.smart.commandModelText },
                                         set: { model.smart.setCommandModelText($0) }))
            }
        case .fixed(let value):
            SettingsRow(place: .first) {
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
        let drawn = SettingsRow(place: place, hot: hot) {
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
        SettingsRow(place: .middle) {
            Text(row.label).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            if let value = row.value { SmartDetail(line: value, size: 13).monospacedDigit() }
        }
        .accessibilityElement(children: .combine)
    }

    private func chevronRow(_ title: String, action: SettingsAction, place: RowPlace) -> some View {
        SettingsRow(place: place, hot: ui.isHot(action)) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            SettingsChevron().accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .settingsTarget(action)
    }
}

private struct SmartProviderRowView: View {
    let row: SmartProviderRow
    let place: RowPlace
    let ui: IslandUI

    var body: some View {
        SettingsRow(height: row.detail == nil ? 44 : 58, place: place, ruleFrom: SettingsGrid.markEdge) {
            CheckMark(shown: row.selected).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                SmartDetail(line: SmartLine(row.disclosure))
                if let detail = row.detail { SmartDetail(line: detail) }
            }
            .padding(.leading, SettingsGrid.gap)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(row.selected ? .isSelected : [])
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if let setup = row.setup { button(setup) }
                if let activation = row.activation { button(activation) }
            }
        }
    }

    private func button(_ button: SmartProviderButton) -> some View {
        let action = SettingsAction.smart(button.action)
        return SettingsGroupButton(label: button.label, hot: ui.isHot(action))
            .accessibilityLabel(button.accessibilityLabel)
            .accessibilityHint(row.activation == button ? row.disclosure : "")
            .settingsTarget(action)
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

// MARK: - Data & Privacy

struct SmartSentPage: View {
    var body: some View {
        MenuPage {
            SettingsList {
                VStack(spacing: 0) {
                    ForEach(Array(SmartProvider.allCases.enumerated()), id: \.element) { index, provider in
                        SettingsRow(height: 36, place: RowPlace(index, of: SmartProvider.allCases.count)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(SmartCopy.sourceName(provider)).font(.system(size: 13)).foregroundStyle(Theme.text1)
                                Text(SmartCopy.privacyDetail(provider)).font(.system(size: 11)).foregroundStyle(Theme.text3)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    group(SmartCopy.sentHeader, SmartCopy.sent)
                    group(SmartCopy.neverSentHeader, SmartCopy.neverSent)
                    SettingsGroupFooter(text: SmartCopy.sentFooter)
                }
            }
        }
    }

    private func group(_ header: String, _ rows: [SmartSentRow]) -> some View {
        VStack(spacing: 0) {
            SettingsGroupHeader(title: header).accessibilityAddTraits(.isHeader)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                SettingsRow(height: 24, place: RowPlace(index, of: rows.count)) {
                    Text(row.title).font(.system(size: 13)).foregroundStyle(Theme.text1)
                    Spacer(minLength: 12)
                    Text(row.detail).font(.system(size: 11)).foregroundStyle(Theme.text3)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
