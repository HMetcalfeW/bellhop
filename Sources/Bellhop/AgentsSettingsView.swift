import SwiftUI

// The Agents settings pages: home, Folder and the read-only lists (plan 8.3, 8.4, 8.6, 8.7, 8.8 A and
// C to J). Everything shown comes from `AgentsSettingsModel`; every tap is an `AgentsAction` that the
// controller routes, so this file holds layout and drawing only. It is built from the settings kit
// (SettingsKit.swift) and follows the grid the other settings pages use: groups on `fillRaised` from
// x 10 to 550, content from 20 to 540, a 16 pt foot under the last group.
//
// The view does not know how an `AgentsAction` becomes a click target: `AgentsTargets` says. The
// wiring supplies `{ .settings(.agents($0)) }`; the view only registers frames and reads
// `ui.hovered` for the highlight, as every other settings page does.

// MARK: - Targets

/// How an Agents action becomes an island click target. The pointer's highlight and the keyboard's
/// are both `ui.hovered`, so one comparison lights a row either way.
struct AgentsTargets {
    let map: (AgentsAction) -> IslandTarget

    func isHot(_ action: AgentsAction, in ui: IslandUI) -> Bool { ui.hovered == map(action) }
}

extension View {
    /// Registers this view as the click target for an Agents action. A row of a scrolling list also
    /// carries its action as its id, so a key can scroll it into view.
    @ViewBuilder
    func agentsTarget(_ action: AgentsAction, _ targets: AgentsTargets) -> some View {
        if action.inList {
            islandTarget(targets.map(action)).id(action)
        } else {
            islandTarget(targets.map(action))
        }
    }
}

// MARK: - The pages

/// One Agents page at the size of the island body under the notch. `reveal` is the row a key just
/// moved the highlight to: a live list scrolls it into view (the pointer never sets it).
/// `scrollsToEnd` and `snapshotOffset` show a scrolled list in a snapshot, which cannot scroll: the
/// end of it, or the list `snapshotOffset` points down from its top. A live list ignores both.
struct AgentsSettingsView: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let route: AgentsRoute
    let targets: AgentsTargets
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0

    /// Every Agents page is as tall as Sounds: none may be shorter than the page that leads to it.
    static let height = SettingsLayout.full

    var body: some View {
        switch route {
        case .home:
            AgentsHomePage(model: model, ui: ui, targets: targets, reveal: reveal, scrollsToEnd: scrollsToEnd,
                           snapshotOffset: snapshotOffset)
        case .folder:
            AgentsFolderPage(model: model, ui: ui, targets: targets, reveal: reveal)
        case .list(let id):
            AgentsListPageView(model: model, id: id)
        }
    }
}

/// A page's scrolling list under `top`, to the island's bottom edge, which publishes its visible
/// region so a row scrolled out of view cannot be clicked.
private struct AgentsListFrame<Content: View>: View {
    let keyRows: () -> [AgentsAction]
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0
    @ViewBuilder let content: Content

    var body: some View {
        AgentsList(keyRows: keyRows, reveal: reveal, scrollsToEnd: scrollsToEnd, snapshotOffset: snapshotOffset) {
            content
        }
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: ListRegionKey.self, value: g.frame(in: .named(IslandSpace.name)))
                }
            )
    }
}

/// A scrolling list with a 16 pt foot inside it. ImageRenderer cannot draw a ScrollView, so a
/// snapshot gets a clipped stack, from its top or, for the page's last shot, from its end. A live list
/// scrolls the revealed row by the least distance that shows it: to the top for the first row and to
/// the end for the last.
struct AgentsList<Content: View>: View {
    let keyRows: () -> [AgentsAction]
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0
    @ViewBuilder let content: Content
    @Environment(\.bellhopSnapshot) private var snapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Anchor: Hashable { case top, end }

    var body: some View {
        if snapshot {
            GeometryReader { g in
                VStack(spacing: 0) { content }
                    .padding(.bottom, SettingsMetrics.pageFoot)
                    .frame(width: g.size.width, height: g.size.height, alignment: scrollsToEnd ? .bottom : .top)
                    .offset(y: -snapshotOffset)
            }
            .clipped()
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        LazyVStack(spacing: 0) {
                            Color.clear.frame(height: 0).id(Anchor.top)
                            content
                        }
                        Color.clear.frame(height: 0).id(Anchor.end)
                    }
                    .padding(.bottom, SettingsMetrics.pageFoot)
                }
                .onChange(of: reveal) { _, row in
                    guard let row else { return }
                    scroll(to: row, with: proxy)
                }
            }
        }
    }

    private func scroll(to row: AgentsAction, with proxy: ScrollViewProxy) {
        let rows = keyRows()
        let move = {
            if row == rows.first {
                proxy.scrollTo(Anchor.top, anchor: .top)
            } else if row == rows.last {
                proxy.scrollTo(Anchor.end, anchor: .bottom)
            } else {
                proxy.scrollTo(row)
            }
        }
        if reduceMotion { move() } else { withAnimation(Motion.rowHover, move) }
    }
}

// MARK: - Home

/// The segmented control (y 8 to 36), then the list from y 44: the Folder row, the headed groups of
/// the shown agent, the row that shows its file in Finder, and the footer (8.3).
struct AgentsHomePage: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            AgentsTabs(model: model, ui: ui, targets: targets)
            AgentsListFrame(keyRows: { model.keyRows(for: .home) }, reveal: reveal, scrollsToEnd: scrollsToEnd,
                            snapshotOffset: snapshotOffset) {
                content
            }
            .padding(.top, SettingsMetrics.sectionGap)
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    /// Under the Folder group the page is what the read says: nothing yet, the groups, or a failure
    /// (above the last groups when there are some). The Folder group's footer says where changes go,
    /// which means nothing before there is anything to read, so it comes with the groups.
    @ViewBuilder
    private var content: some View {
        AgentsValueRow(label: "Folder", value: model.folderValue, spoken: spokenFolder, chevron: true,
                       action: .openFolder, ui: ui, targets: targets)
        switch model.pageState {
        case .loading:
            SettingsNote(text: model.readingText)
        case .failed(let status):
            AgentsStatusBlock(status: status, ui: ui, targets: targets)
        case .failedStale(let status):
            SettingsGroupFooter(text: AgentsSettingsModel.folderFooter)
            AgentsStatusBlock(status: status, ui: ui, targets: targets)
            groups
        case .loaded, .refreshing:
            SettingsGroupFooter(text: AgentsSettingsModel.folderFooter)
            groups
        }
    }

    private var spokenFolder: String {
        model.folder.map(model.shortPath) ?? AgentRows.defaultsName
    }

    /// The headed groups, the reveal row and the footer.
    @ViewBuilder
    private var groups: some View {
        ForEach(model.groups) { group in
            SettingsGroupHeader(title: group.title).accessibilityAddTraits(.isHeader)
            ForEach(Array(group.rows.enumerated()), id: \.element.id) { index, row in
                AgentsRowView(row: row, place: RowPlace(index, of: group.rows.count), ui: ui, targets: targets)
            }
        }
        if let title = model.revealTitle {
            AgentsRevealRow(title: title, harness: model.tab, ui: ui, targets: targets)
                .padding(.top, SettingsMetrics.sectionGap * 2)
        }
        SettingsGroupFooter(text: model.footer)
    }
}

/// "Claude Code" and "Codex": 28 pt track, 24 pt segments. Reached by the pointer and by accessibility.
struct AgentsTabs: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        SettingsSegmentedTrack {
            ForEach(model.tabTitles, id: \.harness) { item in
                let action = AgentsAction.tab(item.harness)
                let selected = item.harness == model.tab
                SettingsSegment(title: item.title, selected: selected, hot: targets.isHot(action, in: ui))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .agentsTarget(action, targets)
            }
        }
    }
}

/// A read failure's status line with "Try Again" under it (8.6, 8.8 H and I).
struct AgentsStatusBlock: View {
    let status: AgentsReadStatus
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AgentsStatusLine(status: status)
            HStack(spacing: 0) {
                QuietButton(label: "Try Again", hot: targets.isHot(.retry, in: ui))
                    .accessibilityLabel("Try Again")
                    .agentsTarget(.retry, targets)
                Spacer(minLength: 0)
            }
            .padding(.top, SettingsMetrics.sectionGap)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A dot, then the words in 11 regular secondary. The dot never stands alone.
struct AgentsStatusLine: View {
    let status: AgentsReadStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            SettingsDot(color: SettingsTint.dot(status.dot == .red ? .red : .amber))
            Text(status.text)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, SettingsGrid.pad)
        .padding(.top, SettingsMetrics.sectionGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

// MARK: - Rows

/// A catalog row: its label, an optional dot and value, the layer it comes from, and a chevron when it
/// opens a list. A row that is information or locked is not a target.
struct AgentsRowView: View {
    let row: AgentRow
    let place: RowPlace
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        AgentsValueRow(label: row.label, value: row.value, spoken: row.fullValue, unset: row.valueIsUnset,
                       origin: row.origin, warning: row.warning, locked: row.locked,
                       chevron: row.action?.hasChevron == true, action: row.action, place: place,
                       ui: ui, targets: targets)
    }
}

/// The page's one row shape (8.3): the label at x 20 keeps 160 pt; at the right, ending at x 540 (8 pt
/// before a chevron), an optional 6 pt dot, the value in secondary and the layer in 11 tertiary. The
/// value is cut in the middle to fit. With an `action` the whole row is the target; without one the
/// pointer does not light it and a click does nothing.
struct AgentsValueRow: View {
    let label: String
    let value: String
    /// What VoiceOver reads for the value: the whole of it.
    var spoken: String?
    /// Nothing is set: the value is tertiary.
    var unset = false
    var origin: String?
    var warning: AgentWarning?
    var locked = false
    var chevron = false
    var action: AgentsAction?
    var place: RowPlace = .only
    let ui: IslandUI
    let targets: AgentsTargets

    private var accessibilityText: String {
        var parts = [spoken ?? value]
        if let origin { parts.append("from \(origin)") }
        if locked { parts.append("locked by managed settings") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let hot = action.map { targets.isHot($0, in: ui) } ?? false
        let row = SettingsRow(place: place, hot: hot) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .frame(minWidth: 160, alignment: .leading)
                .layoutPriority(1)
            Spacer(minLength: 12)
            if warning != nil {
                SettingsDot(color: SettingsTint.dot(.amber)).padding(.trailing, 6)
            }
            Text(value)
                .font(.system(size: 13))
                .foregroundStyle(unset ? SettingsText.tertiary(hot: hot) : Theme.text2)
                .lineLimit(1)
                .truncationMode(.middle)
            if let origin {
                Text(origin)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, SettingsGrid.gap)
            }
            if locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .padding(.leading, SettingsGrid.gap)
                    .accessibilityHidden(true)
            }
            if chevron { SettingsChevron().padding(.leading, SettingsGrid.gap) }
        }
        .contentShape(Rectangle())
        if let action {
            row.accessibilityLabel(label).accessibilityValue(accessibilityText).agentsTarget(action, targets)
        } else {
            row.accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(accessibilityText)
        }
    }
}

/// "Show settings.json in Finder": its own group of one row, `arrow.up.right` at the right.
struct AgentsRevealRow: View {
    let title: String
    let harness: AgentHarness
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        let action = AgentsAction.reveal(harness)
        let hot = targets.isHot(action, in: ui)
        SettingsRow(hot: hot) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
            Spacer(minLength: 12)
            Image(systemName: "arrow.up.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SettingsText.tertiary(hot: hot))
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(title)
        .agentsTarget(action, targets)
    }
}

// MARK: - Folder

/// One group: "Your defaults", then a row per folder of a live session, a tick on the current one (8.4).
struct AgentsFolderPage: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets
    var reveal: AgentsAction?

    var body: some View {
        AgentsListFrame(keyRows: { model.keyRows(for: .folder) }, reveal: reveal) {
            let rows = model.folderRows
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                AgentsFolderRowView(row: row, place: RowPlace(index, of: rows.count), ui: ui, targets: targets,
                                    spoken: row.path.map(model.shortPath) ?? row.title)
            }
            SettingsGroupFooter(text: AgentsSettingsModel.folderPageFooter)
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }
}

struct AgentsFolderRowView: View {
    let row: AgentFolderRow
    let place: RowPlace
    let ui: IslandUI
    let targets: AgentsTargets
    let spoken: String

    var body: some View {
        let action = AgentsAction.pickFolder(row.path)
        SettingsRow(place: place, hot: targets.isHot(action, in: ui), ruleFrom: SettingsGrid.markEdge) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.text1)
                .opacity(row.selected ? 1 : 0)
                .frame(width: SettingsGrid.mark)
                .accessibilityHidden(true)
            Text(row.title)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, SettingsGrid.gap)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(row.selected ? .isSelected : [])
        .agentsTarget(action, targets)
    }
}

// MARK: - List

/// A read-only list: one group of 32 pt rows, the item at x 20 and `On`, `Off` or its origin at the
/// right. Nothing in it is a target (8.4).
struct AgentsListPageView: View {
    let model: AgentsSettingsModel
    let id: HarnessRowID

    var body: some View {
        let page = model.listPage(id)
        AgentsListFrame(keyRows: { [] }) {
            if let page, !page.items.isEmpty {
                ForEach(Array(page.items.enumerated()), id: \.offset) { index, item in
                    AgentsListItemRow(item: item, place: RowPlace(index, of: page.items.count))
                }
                if let footer = page.footer { SettingsGroupFooter(text: footer) }
            } else {
                SettingsNote(text: "None")
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }
}

struct AgentsListItemRow: View {
    let item: AgentListItem
    let place: RowPlace

    private var isState: Bool { item.trailing == "On" || item.trailing == "Off" }

    var body: some View {
        SettingsRow(place: place) {
            Text(item.text)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 12)
            if let trailing = item.trailing {
                Text(trailing)
                    .font(.system(size: isState ? 13 : 11))
                    .foregroundStyle(isState ? Theme.text2 : Theme.text3)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.text)
        .accessibilityValue(item.trailing ?? "")
    }
}
