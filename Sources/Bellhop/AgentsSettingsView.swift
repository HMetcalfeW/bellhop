import SwiftUI

// The Agents settings pages: home, Folder, the choice pages and the read-only lists. Everything shown
// comes from `AgentsSettingsModel`; every tap is an `AgentsAction` that the controller routes, so this
// file holds layout and drawing only. It is built from the settings kit (SettingsKit.swift) and follows
// the grid the other settings pages use: groups on `fillRaised` from x 10 to 550, content from 20
// to 540, a 16 pt foot under the last group.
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
    func agentsTarget(_ action: AgentsAction, _ targets: AgentsTargets, isToggle: Bool = false) -> some View {
        if action.inList {
            islandTarget(targets.map(action), isToggle: isToggle).id(action)
        } else {
            islandTarget(targets.map(action), isToggle: isToggle)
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
            if model.choicePage(id) != nil {
                AgentsChoicePageView(model: model, id: id, ui: ui, targets: targets, reveal: reveal,
                                     scrollsToEnd: scrollsToEnd)
            } else {
                AgentsListPageView(model: model, id: id)
            }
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
/// the shown agent, the row that shows its file in Finder, and the footer.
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
        pageContent
        notes
    }

    @ViewBuilder
    private var pageContent: some View {
        switch model.pageState {
        case .loading:
            SettingsNote(text: model.readingText)
        case .failed(let status):
            AgentsStatusBlock(status: status, ui: ui, targets: targets)
            AgentsRestartSection(model: model, ui: ui, targets: targets)
        case .failedStale(let status):
            SettingsGroupFooter(text: AgentsSettingsModel.folderFooter)
            AgentsStatusBlock(status: status, ui: ui, targets: targets)
            AgentsRestartSection(model: model, ui: ui, targets: targets)
            groups
        case .loaded, .refreshing:
            SettingsGroupFooter(text: AgentsSettingsModel.folderFooter)
            // Under the Folder group and not at the foot of a long page, where a result would be out of view.
            if let result = model.writeStatus { AgentsResultLine(status: result) }
            AgentsRestartSection(model: model, ui: ui, targets: targets)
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
            AgentsGroupLines(model: model, rows: group.rows, ui: ui, targets: targets)
        }
        if let title = model.revealTitle {
            AgentsRevealRow(title: title, harness: model.tab, ui: ui, targets: targets)
                .padding(.top, SettingsMetrics.sectionGap * 2)
        }
        SettingsGroupFooter(text: model.footer)
    }

    /// Why each dimmed tab is dimmed, at the end of the list in every state of the page.
    @ViewBuilder
    private var notes: some View {
        ForEach(model.unavailableNotes, id: \.self) { SettingsGroupFooter(text: $0) }
    }
}

/// One segment per agent of the registry: 28 pt track, 24 pt segments. A live one is reached by the pointer
/// and by accessibility; one the page cannot serve is dimmed and is neither.
struct AgentsTabs: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        SettingsSegmentedTrack {
            ForEach(model.tabs) { item in
                if let harness = item.harness, item.listing.isAvailable {
                    let action = AgentsAction.tab(harness)
                    let selected = harness == model.tab
                    SettingsSegment(title: item.title, selected: selected, hot: targets.isHot(action, in: ui))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .agentsTarget(action, targets)
                } else {
                    // No target and no action: VoiceOver reads the reason where a sighted reader sees the note below.
                    SettingsSegment(title: item.title, selected: false)
                        .opacity(0.4)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.title)
                        .accessibilityValue("Unavailable. \(item.listing.unavailable ?? AgentMenu.notOffered)")
                }
            }
        }
    }
}

/// A read failure's status line with "Try Again" under it.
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

/// A group's lines top to bottom: each row, and under the one that asks its question and the 8 pt that
/// close it, as on Hooks.
struct AgentsGroupLines: View {
    let model: AgentsSettingsModel
    let rows: [AgentRow]
    let ui: IslandUI
    let targets: AgentsTargets

    private enum Line: Identifiable {
        case row(AgentRow), question, pad(HarnessRowID)

        var id: String {
            switch self {
            case .row(let row): "row:\(row.id.setting):\(row.id.instance ?? "")"
            case .question: "question"
            case .pad: "pad"
            }
        }
    }

    private var lines: [Line] {
        rows.flatMap { row -> [Line] in
            model.question?.row == row.id ? [.row(row), .question, .pad(row.id)] : [.row(row)]
        }
    }

    var body: some View {
        let all = lines
        VStack(spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.element.id) { index, line in
                let place = RowPlace(index, of: all.count)
                switch line {
                case .row(let row):
                    AgentsRowView(row: row, place: place, asking: model.question?.row == row.id, ui: ui,
                                  targets: targets)
                case .question:
                    if let question = model.question {
                        AgentsQuestionView(question: question, place: place, indent: 0, ui: ui, targets: targets)
                    }
                case .pad:
                    SettingsRow(height: 8, place: place, ruleFrom: nil) { EmptyView() }
                }
            }
        }
    }
}

/// A catalog row: its label, an optional dot and value, the layer it comes from, and a chevron when it
/// opens a page, or a switch when it is one. A row that is information or locked is not a target.
struct AgentsRowView: View {
    let row: AgentRow
    let place: RowPlace
    var asking = false
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        AgentsValueRow(label: row.label, value: row.value, spoken: row.fullValue, unset: row.valueIsUnset,
                       origin: row.origin, warning: row.warning, locked: row.locked,
                       chevron: row.action?.hasChevron == true, action: row.action, control: row.control,
                       switchDim: !row.enabled, saving: row.saving, asking: asking, place: place, ui: ui,
                       targets: targets)
    }
}

/// The page's one row shape: the label at x 20 keeps 160 pt; at the right, ending at x 540 (8 pt
/// before a chevron), an optional 6 pt dot, the value in secondary and the layer in 11 tertiary. The
/// value is cut in the middle to fit. With an `action` the whole row is the target; without one the
/// pointer does not light it and a click does nothing. A switch is the exception: the switch alone is
/// the target, in a 44 x 32 frame that still ends at x 540.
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
    var control: AgentControl?
    /// The switch is drawn dimmed: a write is running, a read failed or it has no side to move to.
    var switchDim = false
    /// The write for this row is running: `Saving…` stands where the layer was.
    var saving = false
    /// The question is open under this row: the hairline waits for the end of it.
    var asking = false
    var place: RowPlace = .only
    let ui: IslandUI
    let targets: AgentsTargets

    private var accessibilityText: String {
        var parts = [spoken ?? value]
        if let origin { parts.append("from \(origin)") }
        if locked { parts.append("locked by managed settings") }
        if saving { parts.append("saving") }
        return parts.joined(separator: ", ")
    }

    private var switchOn: Bool? {
        if case .toggle(let on)? = control { return on }
        return nil
    }

    var body: some View {
        let hot = action.map { targets.isHot($0, in: ui) } ?? false
        let row = SettingsRow(place: place, hot: hot, ruleFrom: asking ? nil : SettingsGrid.marginEdge) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .frame(minWidth: 160, alignment: .leading)
                .layoutPriority(1)
                .accessibilityHidden(switchOn != nil)
            Spacer(minLength: 12)
            if warning != nil {
                SettingsDot(color: SettingsTint.dot(.amber)).padding(.trailing, 6)
            }
            if switchOn == nil {
                Text(value)
                    .font(.system(size: 13))
                    .foregroundStyle(unset ? SettingsText.tertiary(hot: hot) : Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if saving {
                Text("Saving…")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, switchOn == nil ? SettingsGrid.gap : 0)
                    .accessibilityHidden(switchOn != nil)
            } else if let origin {
                Text(origin)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, switchOn == nil ? SettingsGrid.gap : 0)
                    .accessibilityHidden(switchOn != nil)
            }
            if locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .padding(.leading, SettingsGrid.gap)
                    .accessibilityHidden(true)
            }
            if chevron { SettingsChevron().padding(.leading, SettingsGrid.gap) }
            if let on = switchOn { toggle(on: on) }
        }
        .contentShape(Rectangle())
        if switchOn != nil {
            // The switch is the one element: it carries the label, so the row's own texts stay quiet.
            row
        } else if let action {
            row.accessibilityLabel(label).accessibilityValue(accessibilityText).agentsTarget(action, targets)
        } else {
            row.accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(accessibilityText)
        }
    }

    /// The switch in a 44 x 32 target; the visible switch still ends at x 540. A dimmed switch is not a target.
    @ViewBuilder
    private func toggle(on: Bool) -> some View {
        let drawn = SettingsSwitch(on: on, dim: switchDim || saving)
            .frame(width: 44, height: 32)
            .contentShape(Rectangle())
            .accessibilityLabel(label)
            .accessibilityValue(accessibilityText + (on ? ", on" : ", off"))
            .accessibilityAddTraits(.isToggle)
        Group {
            if let action, !switchDim, !saving {
                drawn.agentsTarget(action, targets, isToggle: true)
            } else {
                drawn
            }
        }
        .padding(.trailing, -6)
    }
}

/// "Set Model to Opus for Claude Code?", what it changes and applies to, and the two buttons. `indent`
/// aligns the text with the rows above it.
struct AgentsQuestionView: View {
    let question: AgentsQuestion
    let place: RowPlace
    var indent: CGFloat = 0
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        SettingsRow(height: 48, place: place, ruleFrom: nil) {
            VStack(alignment: .leading, spacing: 2) {
                Text(question.text).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                    .truncationMode(.middle)
                Text(question.detail).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
            .accessibilityElement(children: .combine)
            .modifier(MovesVoiceOverHere())
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                SettingsGroupButton(label: "Cancel", hot: targets.isHot(.cancel, in: ui))
                    .accessibilityLabel("Cancel")
                    .agentsTarget(.cancel, targets)
                SettingsSmallPrimaryButton(label: question.confirm, hot: targets.isHot(.confirm, in: ui))
                    .accessibilityLabel(question.confirm)
                    .agentsTarget(.confirm, targets)
            }
        }
    }
}

/// What a write said: a dot, if the result earns one, then the words in 11 regular. A quiet result
/// has no dot and reads in tertiary.
struct AgentsResultLine: View {
    let status: AgentsResultStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let dot = status.dot { SettingsDot(color: SettingsTint.dot(dot == .red ? .red : .amber)) }
            Text(status.text)
                .font(.system(size: 11))
                .foregroundStyle(status.dot == nil ? Theme.text3 : Theme.text2)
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

// MARK: - Restart

/// "RESTART TO APPLY": the open sessions of the shown agent that started before a write, each with the
/// state of its restart. The rows are read from the store on every draw, so a busy session turns
/// restartable when it goes idle; a live page also draws once a second, for the two quiet seconds after
/// a session's last event, which nothing else would end.
struct AgentsRestartSection: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets
    @Environment(\.bellhopSnapshot) private var snapshot

    var body: some View {
        if snapshot {
            list
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { _ in list }
        }
    }

    @ViewBuilder
    private var list: some View {
        let lines = model.restartLines
        if !lines.isEmpty {
            SettingsGroupHeader(title: AgentsRestartText.header).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                    AgentsRestartRow(line: line, place: RowPlace(index, of: lines.count), ui: ui, targets: targets)
                }
            }
            SettingsGroupFooter(text: model.restartFooter(for: lines))
        }
    }
}

/// One session: its title, then where it runs and how its restart stands, and at the right the buttons
/// that apply. A failure puts its words on a third line after its dot. While the owner is being asked, the
/// row is the question.
struct AgentsRestartRow: View {
    let line: AgentsRestartLine
    let place: RowPlace
    let ui: IslandUI
    let targets: AgentsTargets

    /// A failure's words get a line of their own, and a second one when they are long.
    private var height: CGFloat {
        guard line.dot != nil else { return 48 }
        return line.state.count > 52 ? 78 : 64
    }

    var body: some View {
        if let question = line.question {
            questionRow(question)
        } else {
            SettingsRow(height: height, place: place) {
                text
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    ForEach(line.buttons) { button in
                        AgentsRestartButtonView(button: button, title: line.title, ui: ui, targets: targets)
                    }
                }
            }
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                .truncationMode(.middle)
            if let dot = line.dot {
                Text(line.place).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(1)
                    .truncationMode(.middle)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SettingsDot(color: SettingsTint.dot(dot == .red ? .red : .amber))
                    Text(line.state).font(.system(size: 11)).foregroundStyle(Theme.text2).lineSpacing(2)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("\(line.place) · \(line.state)").font(.system(size: 11))
                    .foregroundStyle(line.quiet ? Theme.text3 : Theme.text2)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.spoken)
    }

    /// The detail wraps to two lines beside the buttons, so the row is taller than the write question's.
    private func questionRow(_ question: AgentsRestartQuestion) -> some View {
        SettingsRow(height: 60, place: place) {
            VStack(alignment: .leading, spacing: 2) {
                Text(question.text).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                    .truncationMode(.middle)
                Text(question.detail).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .modifier(MovesVoiceOverHere())
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                SettingsGroupButton(label: "Cancel", hot: targets.isHot(.cancelRestart, in: ui))
                    .accessibilityLabel("Cancel")
                    .agentsTarget(.cancelRestart, targets)
                SettingsSmallPrimaryButton(label: "Restart", hot: targets.isHot(.confirmRestart, in: ui))
                    .accessibilityLabel("Restart \(line.title)")
                    .agentsTarget(.confirmRestart, targets)
            }
        }
    }
}

/// A button of a restart row. One with no action is the same button drawn dim: it is no target, and
/// VoiceOver says when it becomes one.
struct AgentsRestartButtonView: View {
    let button: AgentsRestartButton
    let title: String
    let ui: IslandUI
    let targets: AgentsTargets

    private var spoken: String { button.label == "Restart" ? "Restart \(title)" : "\(button.label) \(title)" }

    var body: some View {
        if let action = button.action {
            drawn(hot: targets.isHot(action, in: ui))
                .accessibilityLabel(spoken)
                .agentsTarget(action, targets)
        } else {
            drawn(hot: false)
                .opacity(0.4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
                .accessibilityHint(button.hint ?? "")
                .accessibilityAddTraits(.isButton)
                .disabled(true)
        }
    }

    @ViewBuilder
    private func drawn(hot: Bool) -> some View {
        if button.primary {
            SettingsSmallPrimaryButton(label: button.label, hot: hot)
        } else {
            SettingsGroupButton(label: button.label, hot: hot)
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

/// One group: "Your defaults", then a row per folder of a live session, a tick on the current one.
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

// MARK: - Choice

/// A choice page: the row's choices with a tick on the user's own value, the question under the choice
/// that was picked, the layers that set the row, and what the change applies to. Under all of it, the
/// last write's result.
struct AgentsChoicePageView: View {
    let model: AgentsSettingsModel
    let id: HarnessRowID
    let ui: IslandUI
    let targets: AgentsTargets
    var reveal: AgentsAction?
    var scrollsToEnd = false

    private enum Line: Identifiable {
        case choice(AgentChoiceRow), question, pad

        var id: String {
            switch self {
            case .choice(let row): "choice:\(row.option.map(String.init) ?? "hand")"
            case .question: "question"
            case .pad: "pad"
            }
        }
    }

    var body: some View {
        let page = model.choicePage(id)
        AgentsListFrame(keyRows: { model.keyRows(for: .list(id)) }, reveal: reveal, scrollsToEnd: scrollsToEnd) {
            if let page {
                let lines = lines(of: page)
                let targetsOn = model.choicesAreTargets(page)
                if let projectOverride = page.projectOverride {
                    VStack(spacing: 0) {
                        AgentsValueRow(label: "In effect for this folder", value: projectOverride.effectiveValue,
                                       place: .first, ui: ui, targets: targets)
                        AgentsValueRow(label: "Saved in \(projectOverride.savedFile)", value: projectOverride.savedValue,
                                       place: .last, ui: ui, targets: targets)
                    }
                    .padding(.bottom, SettingsMetrics.sectionGap)
                }
                ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                    let place = RowPlace(index, of: lines.count)
                    switch line {
                    case .choice(let row):
                        AgentsChoiceRowView(row: row, place: place, targetsOn: targetsOn,
                                            saving: model.saving?.row == id && model.saving?.option == row.option,
                                            asking: model.question?.row == id && model.question?.option == row.option,
                                            ui: ui, targets: targets)
                    case .question:
                        if let question = model.question {
                            AgentsQuestionView(question: question, place: place,
                                               indent: SettingsGrid.markEdge - SettingsGrid.marginEdge,
                                               ui: ui, targets: targets)
                        }
                    case .pad:
                        SettingsRow(height: 8, place: place, ruleFrom: nil) { EmptyView() }
                    }
                }
                SettingsGroupHeader(title: "WHERE IT COMES FROM").accessibilityAddTraits(.isHeader)
                ForEach(Array(page.sources.enumerated()), id: \.offset) { index, source in
                    AgentsSourceRowView(source: source, place: RowPlace(index, of: page.sources.count))
                }
                SettingsGroupFooter(text: page.footer)
                if let result = model.writeStatus {
                    AgentsResultLine(status: result)
                    // The home page lists them; this page only says they are there.
                    if let notice = model.restartNotice {
                        AgentsResultLine(status: AgentsResultStatus(text: notice, dot: nil))
                    }
                }
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    /// The choices top to bottom, and under the asked one its question and the 8 pt that close it.
    private func lines(of page: AgentChoicePage) -> [Line] {
        page.rows.flatMap { row -> [Line] in
            let asking = model.question?.row == id && model.question?.option != nil && model.question?.option == row.option
            return asking ? [.choice(row), .question, .pad] : [.choice(row)]
        }
    }
}

/// One choice: a tick in the mark column, the name at x 44 and a note at the right. A value set by
/// hand is shown and is no target.
struct AgentsChoiceRowView: View {
    let row: AgentChoiceRow
    let place: RowPlace
    let targetsOn: Bool
    let saving: Bool
    /// The question is open under this row: the hairline waits for the end of it.
    let asking: Bool
    let ui: IslandUI
    let targets: AgentsTargets

    private var action: AgentsAction? {
        guard targetsOn, let option = row.option else { return nil }
        return .pick(option)
    }

    private var accessibilityText: String {
        [row.ticked ? "selected" : nil, saving ? "saving" : row.note].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        let hot = action.map { targets.isHot($0, in: ui) } ?? false
        let drawn = SettingsRow(place: place, hot: hot, ruleFrom: asking ? nil : SettingsGrid.markEdge) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.text1)
                .opacity(row.ticked ? 1 : 0)
                .frame(width: SettingsGrid.mark)
                .accessibilityHidden(true)
            Text(row.name)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, SettingsGrid.gap)
            Spacer(minLength: 12)
            if saving || row.note != nil {
                Text(saving ? "Saving…" : row.note ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .contentShape(Rectangle())
        if let action {
            drawn.accessibilityLabel(row.name).accessibilityValue(accessibilityText)
                .accessibilityAddTraits(row.ticked ? .isSelected : [])
                .agentsTarget(action, targets)
        } else {
            drawn.accessibilityElement(children: .ignore).accessibilityLabel(row.name)
                .accessibilityValue(accessibilityText)
                .accessibilityAddTraits(row.ticked ? .isSelected : [])
        }
    }
}

/// A layer that sets the row: its name, its value and, on one of them, `In effect` or `Ignored`.
struct AgentsSourceRowView: View {
    let source: AgentSource
    let place: RowPlace

    var body: some View {
        SettingsRow(place: place) {
            Text(source.layer)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
            Spacer(minLength: 12)
            Text(source.value)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text2)
                .lineLimit(1)
                .truncationMode(.middle)
            if let note = source.note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, SettingsGrid.gap)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(source.layer)
        .accessibilityValue([source.value, source.note].compactMap { $0 }.joined(separator: ", "))
    }
}

// MARK: - List

/// A read-only list: one group of 32 pt rows, the item at x 20 and `On`, `Off` or its origin at the
/// right. Nothing in it is a target.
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
