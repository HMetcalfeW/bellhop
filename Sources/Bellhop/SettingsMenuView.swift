import AppKit
import BellhopSupport
import SwiftUI

// The settings menu's pages: the root, Hooks, General, Usage & Costs and About, built from the kit
// (SettingsKit.swift). What each row says comes from `SystemRows`; what a tap does is a
// `SettingsAction` the model answers. This file holds layout and drawing only.
//
// Colour stays out of everything here except the root's category tiles, a status dot beside its words
// and a real provider icon.

extension SettingsTint {
    /// A status dot's hue: amber needs you, red failed.
    static func dot(_ dot: StatusDot) -> Color {
        switch dot {
        case .amber: Phase.attention.tint
        case .red: Phase.error.tint
        }
    }

    /// The root's tile colours.
    static func tile(_ tile: SettingsTileKind) -> Color {
        switch tile {
        case .sounds: Theme.tileSounds
        case .phone: Theme.tilePhone
        case .agents: Theme.tileAgents
        case .hooks: Theme.tileHooks
        case .smart: Theme.tileSmart
        case .neutral: Theme.tileNeutral
        }
    }
}

/// A page of groups on black: 8 pt above the first, 10 pt in from the island's sides.
struct MenuPage<Content: View>: View {
    var top: CGFloat = SettingsMetrics.pageInset
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.top, top)
            .padding(.horizontal, SettingsGrid.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The 16 pt between two unheaded groups.
private let groupGap: CGFloat = 16

// MARK: - Root

struct SettingsRootPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let rows = SystemRows.rootRows(model.systemState, phoneValue: model.phone.rootValue,
                                       agentsValue: model.agents.rootValue,
                                       smart: SmartCopy.rootValue(model.smart.state),
                                       palette: model.appearance.preferences.palette)
        SettingsList(tracksRegion: true) {
            MenuPage {
                ForEach(Array(RootRowKind.groups.enumerated()), id: \.offset) { index, kinds in
                    VStack(spacing: 0) {
                        ForEach(Array(kinds.enumerated()), id: \.element) { place, kind in
                            if let row = rows.first(where: { $0.kind == kind }) {
                                RootRowView(row: row, place: RowPlace(place, of: kinds.count), ui: ui,
                                            focused: model.keyFocus == .openPage(kind),
                                            restoresVoiceOverFocus: model.returnedRootRow == kind)
                            }
                        }
                    }
                    .padding(.top, index == 0 ? 0 : SettingsLayout.rootGroupGap)
                }
            }
        }
    }
}

private struct RootRowView: View {
    let row: RootRow
    let place: RowPlace
    let ui: IslandUI
    let focused: Bool
    let restoresVoiceOverFocus: Bool

    var body: some View {
        let action = SettingsAction.openPage(row.kind)
        SettingsMenuRow(symbol: row.symbol, tile: SettingsTint.tile(row.tile), title: row.title, value: row.value,
                        dot: row.dot.map(SettingsTint.dot), hot: ui.isHot(action) || focused, place: place)
            .contentShape(Rectangle())
            .accessibilityLabel(row.title)
            .accessibilityValue(row.accessibilityValue)
            .settingsTarget(action)
            .modifier(MovesVoiceOverHere(enabled: restoresVoiceOverFocus))
    }
}

// MARK: - Hooks

private struct AgentIconsKey: EnvironmentKey {
    static let defaultValue = AgentIcons.shared
}

extension EnvironmentValues {
    var agentIcons: AgentIcons {
        get { self[AgentIconsKey.self] }
        set { self[AgentIconsKey.self] = newValue }
    }
}

/// One switch per agent, then the Allow and Deny group under them, in a list that scrolls when the
/// page is taller than the island. Only the switch and "Repair" are targets: the row itself is not, so
/// a stray click cannot edit `~/.claude/settings.json`. Turning a hook off asks first, in a line under
/// its row, and so does turning Allow and Deny on. An agent that lacks the feature is listed dimmed with
/// its reason and is not a target.
struct SettingsHooksPage: View {
    let model: SettingsModel
    let ui: IslandUI
    @Environment(\.agentIcons) private var icons
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Item: Hashable {
        case row(AgentID), question(AgentID), pad(AgentID)
    }

    /// The group's lines top to bottom: each agent's row, and under the asking one its question
    /// and the 8 pt that closes it.
    private var items: [Item] {
        SystemRows.hookListings(model.systemState).flatMap { listing -> [Item] in
            let agent = listing.id
            return model.confirmingHookOff == agent ? [.row(agent), .question(agent), .pad(agent)] : [.row(agent)]
        }
    }

    var body: some View {
        let lines = items
        SettingsScrollList(keyRows: { model.keyRows }, reveal: model.hooksReveal, snapshotAtEnd: model.listAtEnd) {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element) { index, item in
                        line(item, place: RowPlace(index, of: lines.count))
                    }
                }
                ApprovalGroup(model: model, ui: ui)
            }
            .padding(.top, SettingsMetrics.pageInset)
            .padding(.horizontal, SettingsGrid.inset)
        }
        .animation(reduceMotion ? nil : Motion.rowHover, value: model.confirmingHookOff)
        .animation(reduceMotion ? nil : Motion.rowHover, value: model.confirmingApprovalOn)
    }

    @ViewBuilder
    private func line(_ item: Item, place: RowPlace) -> some View {
        switch item {
        case .row(let agent):
            HookRowView(agent: agent, model: model, ui: ui, icons: icons, place: place,
                        asking: model.confirmingHookOff == agent)
        case .question(let agent):
            HookQuestionView(prompt: SystemRows.turnOffPrompt(agent: agent, in: model.systemState.roster), ui: ui, place: place,
                             indent: SettingsGrid.tileEdge - SettingsGrid.marginEdge,
                             cancel: .cancelHookOff, confirm: .confirmHookOff(agent))
        case .pad:
            SettingsRow(height: 8, place: place, ruleFrom: SettingsGrid.tileEdge) { EmptyView() }
        }
    }
}

private struct HookRowView: View {
    let agent: AgentID
    let model: SettingsModel
    let ui: IslandUI
    let icons: AgentIcons
    let place: RowPlace
    /// The question is open under this row: the hairline waits for the end of it.
    let asking: Bool

    private var name: String { SystemRows.name(agent, in: model.systemState.roster) }

    var body: some View {
        let state = SystemRows.connectionRow(agent: agent, model.systemState,
                                             received: model.liveHookAgents().contains(agent))
        // The pointer never lights a Hooks row; only the keyboard's highlight does.
        let hot = model.keyFocus == .toggleHook(agent)
        let row = SettingsRow(height: 48, place: place, hot: hot, ruleFrom: asking ? nil : SettingsGrid.tileEdge) {
            icon.opacity(state.unavailable ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13)).foregroundStyle(state.unavailable ? Theme.text3 : Theme.text1).lineLimit(1)
                status(state, hot: hot)
                if let detail = state.detail {
                    Text(detail).font(.system(size: 10)).foregroundStyle(Theme.text3).lineLimit(1)
                }
            }
            .padding(.leading, 12)
            Spacer(minLength: 12)
            if state.offersRepair || state.offersUpdate { repair(update: state.offersUpdate) }
            hookSwitch(state)
        }
        if state.unavailable {
            row.accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name) hooks")
                .accessibilityValue(SettingsUnavailable.spoken(state.status))
        } else {
            row
        }
    }

    @ViewBuilder
    private var icon: some View {
        if icons.found(agent: agent.rawValue) != nil {
            HarnessIcon(agent: agent.rawValue, size: 24, icons: icons)
        } else {
            SettingsTile(symbol: AgentIcon.fallbackSymbol(agent: agent.rawValue), fill: Theme.fillTile)
        }
    }

    private func status(_ state: HookRowModel, hot: Bool) -> some View {
        HStack(spacing: 6) {
            if let dot = state.dot { SettingsDot(color: SettingsTint.dot(dot)) }
            Text(state.status)
                .font(.system(size: 11))
                .foregroundStyle(state.level == .secondary ? Theme.text2 : SettingsText.tertiary(hot: hot))
                .lineLimit(1)
        }
    }

    /// "Repair", or "Update" for hooks that work but are in 0.1.0's form. One action behind both.
    private func repair(update: Bool) -> some View {
        SettingsGroupButton(label: update ? "Update" : "Repair", hot: ui.isHot(.repairHook(agent)))
            .accessibilityLabel("\(update ? "Update" : "Repair") \(name) hooks")
            .settingsTarget(.repairHook(agent))
            .padding(.trailing, 6)
    }

    /// The switch in a 44 x 32 target; the visible switch still ends at x 540. A dimmed switch
    /// (checking, or a command running) is not a target.
    @ViewBuilder
    private func hookSwitch(_ state: HookRowModel) -> some View {
        let drawn = SettingsSwitch(on: state.switchOn, dim: !state.switchEnabled)
            .frame(width: 44, height: 32)
            .contentShape(Rectangle())
            .accessibilityLabel("\(name) hooks")
            .accessibilityValue(([state.switchOn ? "on" : "off", state.status] + [state.detail].compactMap { $0 })
                .joined(separator: ", "))
            .accessibilityAddTraits(.isToggle)
        Group {
            if state.switchEnabled && !state.unavailable { drawn.settingsTarget(.toggleHook(agent)) } else { drawn }
        }
        .padding(.trailing, -6)
    }
}

/// When the question opens, VoiceOver moves to its text. Live only: ImageRenderer drops a view that
/// asks for accessibility focus.
struct MovesVoiceOverHere: ViewModifier {
    var enabled = true
    @Environment(\.bellhopSnapshot) private var snapshot
    @AccessibilityFocusState private var focused: Bool

    func body(content: Content) -> some View {
        if snapshot || !enabled {
            content
        } else {
            content.accessibilityFocused($focused).onAppear { focused = true }
        }
    }
}

/// A question under a row ("Turn off Claude Code hooks?"), what it costs, and the two buttons.
/// `indent` is how far in the row above puts its text.
private struct HookQuestionView: View {
    let prompt: TurnOffPrompt
    let ui: IslandUI
    let place: RowPlace
    let indent: CGFloat
    var height: CGFloat = SettingsLayout.hookRowHeight
    /// How many lines the consequence may take.
    var lines = 1
    let cancel: SettingsAction
    let confirm: SettingsAction

    var body: some View {
        SettingsRow(height: height, place: place, ruleFrom: nil) {
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.question).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                Text(prompt.consequence).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(lines)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
            .accessibilityElement(children: .combine)
            .modifier(MovesVoiceOverHere())
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                SettingsGroupButton(label: prompt.cancel, hot: ui.isHot(cancel))
                    .settingsTarget(cancel)
                SettingsSmallPrimaryButton(label: prompt.confirm, hot: ui.isHot(confirm))
                    .settingsTarget(confirm)
            }
        }
    }
}

// MARK: - Allow and Deny in Bellhop

/// The second group on the Hooks page: one switch for each agent, those that can answer in the island
/// live and the rest dimmed with their reason. It reuses the hook rows' states, its confirm line and its
/// click guard. Without the agent's hooks only a switch that is off is dimmed and not a target: one saved
/// on can still be turned off.
private struct ApprovalGroup: View {
    let model: SettingsModel
    let ui: IslandUI

    private enum Item: Hashable {
        case row(AgentID), question(AgentID), pad(AgentID)
    }

    private var items: [Item] {
        SystemRows.approvalListings(model.systemState).flatMap { listing -> [Item] in
            let agent = listing.id
            return model.confirmingApprovalOn == agent ? [.row(agent), .question(agent), .pad(agent)] : [.row(agent)]
        }
    }

    var body: some View {
        let lines = items
        VStack(spacing: 0) {
            SettingsGroupHeader(title: SystemRows.approvalHeader)
            VStack(spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.element) { index, item in
                    line(item, place: RowPlace(index, of: lines.count))
                }
            }
            ForEach(Array(SystemRows.approvalFooters(model.systemState).enumerated()), id: \.offset) { _, footer in
                SettingsGroupFooter(text: footer.text)
            }
        }
    }

    @ViewBuilder
    private func line(_ item: Item, place: RowPlace) -> some View {
        switch item {
        case .row(let agent):
            ApprovalSwitchRow(agent: agent, model: model, ui: ui, place: place,
                            asking: model.confirmingApprovalOn == agent)
        case .question(let agent):
            HookQuestionView(prompt: SystemRows.turnOnPrompt(agent: agent, in: model.systemState.roster), ui: ui, place: place, indent: 0,
                             height: SettingsLayout.approvalQuestionRow, lines: 2,
                             cancel: .cancelApprovalOn, confirm: .confirmApprovalOn(agent))
        case .pad:
            SettingsRow(height: 8, place: place, ruleFrom: SettingsGrid.marginEdge) { EmptyView() }
        }
    }
}

private struct ApprovalSwitchRow: View {
    let agent: AgentID
    let model: SettingsModel
    let ui: IslandUI
    let place: RowPlace
    /// The question is open under this row: the hairline waits for the end of it.
    let asking: Bool

    private var name: String { SystemRows.name(agent, in: model.systemState.roster) }

    var body: some View {
        let system = model.systemState
        let state = SystemRows.approvalRow(agent: agent, system)
        let answer = SystemRows.approvalAnswer(agent: agent, system, row: state)
        let hot = model.keyFocus == .toggleApproval(agent)
        let row = SettingsRow(height: SettingsLayout.hookRowHeight, place: place, hot: hot,
                              ruleFrom: asking ? nil : SettingsGrid.marginEdge) {
            VStack(alignment: .leading, spacing: answer?.reason == nil ? 2 : 1) {
                Text(name).font(.system(size: 13)).foregroundStyle(state.unavailable ? Theme.text3 : Theme.text1).lineLimit(1)
                if let answer {
                    Text(answer.destination).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.text2).lineLimit(1)
                        .accessibilityHidden(true)
                }
                if let status = answer == nil ? state.status : answer?.reason {
                    HStack(spacing: 6) {
                        if let dot = state.dot { SettingsDot(color: SettingsTint.dot(dot)) }
                        Text(status)
                            .font(.system(size: answer == nil ? 11 : 10))
                            .foregroundStyle((answer?.level ?? state.level) == .secondary ? Theme.text2 : SettingsText.tertiary(hot: hot))
                            .lineLimit(1)
                    }
                    .accessibilityHidden(true)
                }
            }
            Spacer(minLength: 12)
            if state.offersRepair {
                SettingsGroupButton(label: "Repair", hot: ui.isHot(.repairApproval(agent)))
                    .accessibilityLabel("Repair \(name) approval hook")
                    .settingsTarget(.repairApproval(agent))
                    .padding(.trailing, 6)
            }
            if let answer {
                Text(answer.savedLabel).font(.system(size: 10))
                    .foregroundStyle(SettingsText.tertiary(hot: hot)).lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 6)
                    .accessibilityHidden(true)
            }
            approvalSwitch(state, answer: answer)
        }
        if state.unavailable {
            row.accessibilityElement(children: .ignore)
                .accessibilityLabel("Allow and Deny in Bellhop for \(name)")
                .accessibilityValue(SettingsUnavailable.spoken(state.status))
        } else {
            row
        }
    }

    /// The switch in a 44 x 32 target, as on the hook rows. A dimmed switch is not a target.
    @ViewBuilder
    private func approvalSwitch(_ state: HookRowModel, answer: ApprovalAnswer?) -> some View {
        let drawn = SettingsSwitch(on: state.switchOn, dim: !state.switchEnabled)
            .frame(width: 44, height: 32)
            .contentShape(Rectangle())
            .accessibilityLabel("Allow and Deny in Bellhop for \(name)")
            .accessibilityValue(answer?.spoken(switchOn: state.switchOn, switchEnabled: state.switchEnabled)
                                ?? SettingsUnavailable.spoken(state.status))
            .accessibilityAddTraits(.isToggle)
        Group {
            if state.switchEnabled && !state.unavailable { drawn.settingsTarget(.toggleApproval(agent)) } else { drawn }
        }
        .padding(.trailing, -6)
    }
}

// MARK: - General

struct SettingsGeneralPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        SettingsList(tracksRegion: true) {
            let state = model.systemState
            MenuPage {
                VStack(spacing: 0) {
                    switchRow("Open at Login", on: state.openAtLogin, action: .toggleLogin, place: .first)
                    switchRow("Open on hover", on: state.openOnHover, action: .toggleHoverOpen, place: .middle)
                    switchRow("Keep history open", on: state.keepHistoryOpen, action: .toggleKeepHistory, place: .last)
                    if let error = state.loginError { SettingsErrorLine(text: error) }
                }
                signalsGroup(state).padding(.top, SettingsLayout.generalGroupGap)
                VStack(spacing: 0) {
                    openIslandRow
                    waitingShortcutRow(state.shortcuts.waiting)
                    if !state.shortcuts.openIslandAvailable {
                        SettingsGroupFooter(text: SystemRows.openIslandUnavailableLine())
                    }
                }
                .padding(.top, SettingsLayout.generalGroupGap)
            }
        }
        .environment(\.bellhopScrollRegion, .subMode)
    }

    private func signalsGroup(_ state: SystemSettingsState) -> some View {
        VStack(spacing: 0) {
            if state.githubCLIFound {
                switchRow("Show pull requests (uses GitHub CLI)", on: state.pullRequestsOn,
                          action: .togglePullRequests, place: .first)
            } else {
                SettingsSwitchRow(title: "Show pull requests (requires GitHub CLI)", on: false, place: .first,
                                  unavailable: SystemRows.missingGitHubCLI)
                    .accessibilityLabel("Show pull requests")
            }
            switchRow("Show external signals", on: state.showExternalSignals,
                      action: .toggleExternalSignals, place: .middle)
            usageDisclosure(state)
        }
    }

    private func usageDisclosure(_ state: SystemSettingsState) -> some View {
        let action = SettingsAction.openUsageAndCosts
        let summary = SystemRows.usageSummary(state)
        let hot = ui.isHot(action) || model.keyFocus == action
        return SettingsRow(place: .last, hot: hot) {
            Text(SystemRows.usageTitle).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            if summary.needsAttention {
                SettingsDot(color: SettingsTint.dot(.red)).padding(.trailing, 6).accessibilityHidden(true)
            }
            Text(summary.text).font(.system(size: 13)).foregroundStyle(Theme.text2)
            SettingsChevron().padding(.leading, 8).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(SystemRows.usageTitle)
        .accessibilityValue(summary.text)
        .settingsTarget(action)
        .modifier(MovesVoiceOverHere(enabled: model.restoresUsageDisclosure))
    }

    private func switchRow(_ title: String, on: Bool, action: SettingsAction, place: RowPlace) -> some View {
        SettingsSwitchRow(title: title, on: on, hot: ui.isHot(action) || model.keyFocus == action, place: place)
            .contentShape(Rectangle())
            .settingsTarget(action, isToggle: true)
    }

    private var openIslandRow: some View {
        SettingsRow(place: .first) {
            Text("Open island").font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            ShortcutCaps(combination: HotKeyCombination(keyCode: HotKey.keyCode, modifiers: HotKey.modifiers))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open island")
        .accessibilityValue(SystemRows.hotKeyAccessibilityLabel())
    }

    private func waitingShortcutRow(_ shortcut: WaitingShortcut) -> some View {
        let action = SettingsAction.openWaitingShortcut
        return SettingsRow(place: .last, hot: ui.isHot(action) || model.keyFocus == action) {
            Text("Jump to next waiting session").font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            ShortcutCaps(combination: shortcut.combination)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.text3)
                .padding(.leading, 8)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("Jump to next waiting session")
        .accessibilityValue(SystemRows.shortcutAccessibilityLabel(shortcut))
        .settingsTarget(action)
    }
}

private struct SettingsErrorLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            SettingsDot(color: SettingsTint.dot(.red)).accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, SettingsGrid.pad)
        .padding(.top, SettingsLayout.footerGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

struct SettingsUsagePage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        SettingsScrollList(keyRows: { model.keyRows }, reveal: model.reveal) {
            let state = model.systemState
            let providers = SystemRows.usageRows(state)
            MenuPage {
                ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                    providerRow(provider, place: RowPlace(index, of: providers.count))
                }
                idleRefresh(state).padding(.top, SettingsLayout.generalGroupGap)
                providerDetails(state).padding(.top, SettingsLayout.generalGroupGap)
                if SystemRows.claudeCostAvailable(state) {
                    estimate(state).padding(.top, SettingsLayout.generalGroupGap)
                }
            }
        }
    }

    private func idleRefresh(_ state: SystemSettingsState) -> some View {
        VStack(spacing: 0) {
            let action = SettingsAction.toggleRefreshUsageWhileIdle
            SettingsSwitchRow(title: "Refresh usage while idle", on: state.refreshUsageWhileIdle, hot: hot(action))
                .contentShape(Rectangle())
                .accessibilityHint(SystemRows.idleUsageFootnote)
                .settingsTarget(action, isToggle: true)
            SettingsGroupFooter(text: SystemRows.idleUsageFootnote)
        }
    }

    private func providerDetails(_ state: SystemSettingsState) -> some View {
        VStack(spacing: 0) {
            let action = SettingsAction.toggleProviderDetails
            SettingsSwitchRow(title: SystemRows.providerDetailsTitle, on: state.showProviderDetails, hot: hot(action))
                .contentShape(Rectangle())
                .accessibilityHint(SystemRows.providerDetailsFootnote)
                .settingsTarget(action, isToggle: true)
            SettingsGroupFooter(text: SystemRows.providerDetailsFootnote)
            if let error = state.providerDetailsError { SettingsErrorLine(text: error) }
        }
    }

    private func estimate(_ state: SystemSettingsState) -> some View {
        let detail = SystemRows.claudeCostDetail(state)
        return VStack(spacing: 0) {
            if SystemRows.canSwitchClaudeCost(state) {
                let action = SettingsAction.toggleClaudeCost
                SettingsSwitchRow(title: SystemRows.claudeCostTitle, on: state.showClaudeCost, hot: hot(action))
                    .contentShape(Rectangle())
                    .accessibilityHint(detail)
                    .settingsTarget(action, isToggle: true)
            } else {
                SettingsSwitchRow(title: SystemRows.claudeCostTitle, on: false, unavailable: "Requires Show Claude usage.")
            }
            SettingsGroupFooter(text: detail)
            if let error = state.claudeCostError { SettingsErrorLine(text: error) }
        }
    }

    @ViewBuilder
    private func providerRow(_ row: UsageRow, place: RowPlace) -> some View {
        let on = row.on ? "On" : "Off"
        let value = row.enabled ? on : "Unavailable. " + on
        let view = SettingsRow(height: row.hasDetail ? SettingsLayout.usageDetailRow : SettingsMetrics.rowHeight,
                               place: place, hot: row.enabled && row.action.map(hot) == true) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.system(size: 13)).foregroundStyle(row.enabled ? Theme.text1 : Theme.text3)
                if let detail = row.detail {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if row.error != nil {
                            SettingsDot(color: SettingsTint.dot(.red)).accessibilityHidden(true)
                        }
                        Text(detail).font(.system(size: 11)).foregroundStyle(Theme.text2)
                            .lineLimit(2)
                    }
                }
            }
            Spacer(minLength: 12)
            SettingsSwitch(on: row.on, dim: !row.enabled)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.title)
        .accessibilityValue([value, row.detail].compactMap { $0 }.joined(separator: ". "))

        if row.enabled, let action = row.action {
            view.settingsTarget(action, isToggle: true)
        } else {
            view
        }
    }

    private func hot(_ action: SettingsAction) -> Bool { ui.isHot(action) || model.keyFocus == action }
}

struct SettingsWaitingShortcutPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let state = model.systemState.shortcuts
        let options = WaitingShortcut.allCases
        MenuPage {
            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element) { index, option in
                    shortcutRow(option, selected: option == state.waiting, place: RowPlace(index, of: options.count))
                }
            }
            if let unavailable = state.unavailable {
                SettingsGroupFooter(text: "\(SystemRows.shortcutAccessibilityLabel(unavailable)) is unavailable. Choose another shortcut or try again.")
            } else {
                SettingsGroupFooter(text: "Press again to jump to the next live session that needs your input.")
            }
        }
    }

    private func shortcutRow(_ shortcut: WaitingShortcut, selected: Bool, place: RowPlace) -> some View {
        let action = SettingsAction.setWaitingShortcut(shortcut)
        return SettingsRow(place: place, hot: ui.isHot(action)) {
            ShortcutCaps(combination: shortcut.combination)
            Spacer(minLength: 12)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.text1)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityLabel(SystemRows.shortcutAccessibilityLabel(shortcut))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .settingsTarget(action)
    }
}

private struct ShortcutCaps: View {
    let combination: HotKeyCombination?

    var body: some View {
        if let combination {
            HStack(spacing: 4) {
                let caps = SystemRows.hotKeyCaps(keyCode: combination.keyCode, modifiers: combination.modifiers)
                ForEach(Array(caps.enumerated()), id: \.offset) { _, key in
                    SettingsKeyCap(key: key)
                }
            }
        } else {
            Text("Off").font(.system(size: 13)).foregroundStyle(Theme.text2)
        }
    }
}

// MARK: - About

/// The app, updates, project links and licence, then Quit.
struct SettingsAboutPage: View {
    let model: SettingsModel
    let ui: IslandUI

    var body: some View {
        let state = model.systemState
        SettingsScrollList(keyRows: { model.keyRows }, reveal: model.reveal) {
            MenuPage(top: 16) {
                HStack(spacing: 12) {
                    AboutIcon()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Bellhop").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text1)
                        Text(SystemRows.versionLine(state))
                            .font(.system(size: 11)).foregroundStyle(Theme.text3).lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, SettingsGrid.pad)
                .frame(minHeight: 40)
                .accessibilityElement(children: .combine)
                if let phase = state.update { updatesGroup(phase, state).padding(.top, groupGap) }
                VStack(spacing: 0) {
                    externalRow("GitHub", action: .openRepository, place: .first)
                    externalRow("Feedback or Report an Issue", action: .openFeedback, place: .middle)
                    SettingsRow(place: .last) {
                        Text("License").font(.system(size: 13)).foregroundStyle(Theme.text1)
                        Spacer(minLength: 12)
                        Text(AboutInfo.license).font(.system(size: 13)).foregroundStyle(Theme.text2)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("License")
                    .accessibilityValue(AboutInfo.license)
                }
                .padding(.top, groupGap)
                quitRow(enabled: state.canQuit).padding(.top, groupGap)
            }
        }
    }

    @ViewBuilder
    private func quitRow(enabled: Bool) -> some View {
        let row = SettingsRow(hot: enabled && ui.isHot(.quit)) {
            Text("Quit Bellhop").font(.system(size: 13)).foregroundStyle(enabled ? Theme.text1 : Theme.text3)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("Quit Bellhop")
        if enabled { row.settingsTarget(.quit) } else { row.disabled(true) }
    }

    private func externalRow(_ title: String, action: SettingsAction, place: RowPlace) -> some View {
        SettingsRow(place: place, hot: ui.isHot(action)) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1)
            Spacer(minLength: 12)
            Image(systemName: "arrow.up.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SettingsText.tertiary(hot: ui.isHot(action)))
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .settingsTarget(action)
    }

    private func updatesGroup(_ phase: UpdatePhase, _ state: SystemSettingsState) -> some View {
        let row = SystemRows.recoveryUpdateRow(phase, state: state)
        return VStack(spacing: 0) {
            updateRow(row)
            SettingsSwitchRow(title: "Check Automatically", on: state.updateChecksAutomatically,
                              hot: ui.isHot(.toggleUpdateChecks), place: .middle)
                .contentShape(Rectangle())
                .settingsTarget(.toggleUpdateChecks)
            externalRow("Release Notes", action: .openReleases, place: state.restoreTarget == nil ? .last : .middle)
            if let question = model.confirmingRestore {
                restoreConfirmation(question, state: state)
            } else if let target = state.restoreTarget {
                restoreRow(target, state: state)
            }
            footnote(row)
        }
    }

    private func restoreRow(_ target: RestoreTarget, state: SystemSettingsState) -> some View {
        let action = SettingsAction.requestRestore(target)
        let title = "Restore Bellhop \(SystemRows.restoreVersion(target, state: state))…"
        return SettingsRow(place: .last, hot: ui.isHot(action)) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .settingsTarget(action)
    }

    private func restoreConfirmation(_ question: RestoreConfirmation, state: SystemSettingsState) -> some View {
        let target = question.target
        let includesBuild = target.version == state.version
        let exactVersion = SystemRows.restoreVersion(target, state: state)
        let cancel = SettingsAction.cancelRestore(question)
        let confirm = SettingsAction.confirmRestore(question)
        return SettingsRow(height: SettingsLayout.restoreQuestion(includesBuild: includesBuild), place: .last) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Restore Bellhop \(target.version)?")
                    .font(.system(size: 13)).foregroundStyle(Theme.text1)
                    .lineLimit(1).minimumScaleFactor(0.8)
                if includesBuild {
                    Text("Build \(target.build)")
                        .font(.system(size: 11)).foregroundStyle(Theme.text2)
                }
                HStack(spacing: 8) {
                    Text("Older versions may lack security fixes.")
                        .font(.system(size: 11)).foregroundStyle(Theme.text2)
                    Spacer(minLength: 0)
                    SettingsGroupButton(label: "Cancel", hot: ui.isHot(cancel))
                        .settingsTarget(cancel)
                    SettingsSmallPrimaryButton(label: "Restore & Restart", hot: ui.isHot(confirm))
                        .accessibilityLabel("Restore Bellhop \(exactVersion) and restart")
                        .settingsTarget(confirm)
                }
            }
        }
    }

    /// `SettingsGroupFooter`'s line, one grey lighter when it reports a failure.
    private func footnote(_ row: UpdateRow) -> some View {
        Text(row.footnote)
            .font(.system(size: 11))
            .foregroundStyle(row.level == .secondary ? Theme.text2 : Theme.text3)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.updatesFrequently)
    }

    /// The row is a target only where the phase offers an action; otherwise it is dimmed like a busy hook switch.
    @ViewBuilder
    private func updateRow(_ row: UpdateRow) -> some View {
        let action = row.intent.map(SettingsAction.update)
        let offersInstall: Bool = switch row.intent {
        case .install: true
        default: false
        }
        let drawn = SettingsRow(place: .first, hot: action.map(ui.isHot) ?? false) {
            Group {
                Text(row.title).font(.system(size: 13)).foregroundStyle(Theme.text1)
                    .lineLimit(row.value == nil ? 2 : 1).minimumScaleFactor(0.8)
                    .layoutPriority(offersInstall ? 1 : 0)
                Spacer(minLength: 12)
                if let value = row.value {
                    Text(value).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
                        .minimumScaleFactor(offersInstall ? 0.75 : 1)
                }
            }
            .opacity(row.isTarget ? 1 : 0.75)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.value ?? "")
        if let action { drawn.settingsTarget(action) } else { drawn }
    }
}

/// The app's own icon in its own colours, 40 pt. Snapshots and tests run without a bundle, so they
/// draw a bell on a tile instead.
private struct AboutIcon: View {
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        Group {
            if !snapshot, Bundle.main.bundleURL.pathExtension == "app" {
                // App icons carry a transparent margin: drawn at 46 pt the squircle is 40.
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 46, height: 46)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.fillRaised)
                    .overlay(Image(systemName: "bell.fill").font(.system(size: 18)).foregroundStyle(Theme.text1))
            }
        }
        .frame(width: 40, height: 40)
        .accessibilityHidden(true)
    }
}
