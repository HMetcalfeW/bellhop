import SwiftUI

// The home, topic and detail pages of Agent settings, drawn from the values in AgentTopics.swift.
// Layout and drawing only: every tap is an `AgentsAction` that the controller routes.

// MARK: - A row that grows

/// A group's row that is as tall as what it holds, and never shorter than the kit's row: an
/// explanation wraps and the row grows, and the type never shrinks.
struct AgentsBlockRow<Content: View>: View {
    var place: RowPlace = .only
    var hot = false
    var ruleFrom: CGFloat? = SettingsGrid.marginEdge
    var padding: CGFloat = 5
    @ViewBuilder let content: Content
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        let top = place.roundsTop ? SettingsGrid.radius : 0
        let bottom = place.roundsBottom ? SettingsGrid.radius : 0
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                           bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
        content
            .padding(.horizontal, SettingsGrid.pad)
            .padding(.vertical, padding)
            .frame(maxWidth: .infinity, minHeight: SettingsMetrics.rowHeight, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                shape.fill(gradientActive ? Theme.islandGradientSettingsGroup : Theme.fillRaised)
                shape.fill(Theme.fillHover).opacity(hot ? 1 : 0)
            }
            .overlay(alignment: .bottom) {
                if place.hasRule, let from = ruleFrom {
                    Rectangle().fill(Theme.hairline).frame(height: 0.5)
                        .padding(.leading, max(0, from - SettingsGrid.inset))
                }
            }
            .animation(Motion.rowHover, value: hot)
    }
}

/// Wrapping text on the row text edge, outside a group.
private struct AgentsPageText: View {
    let text: String
    var size: CGFloat = 11
    var weight: Font.Weight = .regular
    var color: TextLevel = Theme.text3
    var top: CGFloat = 4
    var checking = false

    var body: some View {
        Group {
            if checking {
                HStack(alignment: .firstTextBaseline, spacing: 2 * SettingsGrid.gap) {
                    line
                    AgentsCheckingText()
                }
            } else {
                line
            }
        }
        .padding(.horizontal, SettingsGrid.pad)
        .padding(.top, top)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var line: some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Fits on an existing line so a cached read can update without moving the rows below it.
struct AgentsCheckingText: View {
    static let label = "Checking saved settings…"

    var body: some View {
        Text(Self.label)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .fixedSize()
    }
}

/// What a page says while it has no good read: the reading line, or the failure with "Try Again".
struct AgentsPageStatus: View {
    let model: AgentsSettingsModel
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        switch model.pageState {
        case .loading: SettingsNote(text: model.readingText)
        case .failed(let status), .failedStale(let status):
            AgentsStatusBlock(status: status, ui: ui, targets: targets)
        case .loaded, .refreshing: EmptyView()
        }
    }
}

// MARK: - Home rows

/// A topic on the home: its mark, name and one fact, and under the first two a plain sentence.
struct AgentsHomeRowView: View {
    let row: AgentHomeRow
    let place: RowPlace
    let ui: IslandUI
    let targets: AgentsTargets

    static func symbol(_ topic: AgentsTopic) -> String {
        switch topic {
        case .permissions: "shield"
        case .model: "cube"
        case .context: "square.stack"
        case .subagents: "point.3.connected.trianglepath.dotted"
        case .tools: "powerplug"
        case .more, .git, .notifications, .privacy, .provider: "ellipsis.circle"
        }
    }

    /// What VoiceOver reads after the name: the value or the warnings, then what qualifies it.
    static func spoken(_ row: AgentHomeRow) -> String {
        let lastKnown = row.lastKnownWarnings.compactMap(AgentRows.phrase)
        var parts: [String] = []
        if !lastKnown.isEmpty {
            parts.append(lastKnown.count == 1 ? "Last known warning" : "Last known warnings")
            parts += lastKnown
        }
        parts += row.warnings.filter { !row.lastKnownWarnings.contains($0) }.compactMap { warningLabel($0, in: row) }
        if !row.value.isEmpty { parts.append(row.value) }
        if row.valueIsFallback { parts.append("No value in visible settings") }
        if row.projectOverride { parts.append(AgentTopics.projectOverrideTag) }
        if let sentence = row.sentence { parts.append(sentence) }
        return parts.joined(separator: ", ")
    }

    private static func warningLabel(_ warning: AgentWarning, in row: AgentHomeRow) -> String? {
        AgentRows.phrase(warning).map { row.savedWarning == warning ? "Saved · \($0)" : $0 }
    }

    private var sentence: String? {
        let warnings = row.lastKnownWarnings.compactMap(AgentRows.phrase)
        guard !warnings.isEmpty else { return row.sentence }
        let status = "Last known · \(warnings.joined(separator: ", "))."
        return [status, row.sentence].compactMap { $0 }.joined(separator: " ")
    }

    var body: some View {
        let action = AgentsAction.openTopic(row.topic)
        let hot = targets.isHot(action, in: ui)
        AgentsBlockRow(place: place, hot: hot, ruleFrom: SettingsGrid.markEdge,
                       padding: sentence == nil ? 5 : 10) {
            HStack(spacing: 0) {
                AgentsRowMark(symbol: Self.symbol(row.topic))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 0) {
                        Text(row.title)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text1)
                            .lineLimit(1)
                            .fixedSize()
                        if row.projectOverride {
                            Text(AgentTopics.projectOverrideTag)
                                .font(.system(size: 11))
                                .foregroundStyle(SettingsText.tertiary(hot: hot))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.leading, SettingsGrid.gap)
                        }
                        Spacer(minLength: 12)
                        ForEach(Array(row.warnings.enumerated()), id: \.offset) { index, warning in
                            SettingsDot(color: SettingsTint.dot(.amber))
                                .padding(.leading, index == 0 ? 0 : 12)
                                .padding(.trailing, 6)
                            Text(Self.warningLabel(warning, in: row) ?? "")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.text2)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        if !row.value.isEmpty {
                            Text(row.value)
                                .font(.system(size: 13))
                                .foregroundStyle(row.valueIsFallback ? SettingsText.tertiary(hot: hot) : Theme.text2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if let sentence {
                        Text(sentence)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text2)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                SettingsChevron().padding(.leading, SettingsGrid.gap)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.title)
        .accessibilityValue(Self.spoken(row))
        .accessibilityAddTraits(.isButton)
        .agentsTarget(action, targets)
    }
}

/// The neutral glyph in a home row's mark column.
struct AgentsRowMark: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12))
            .foregroundStyle(Theme.text2)
            .frame(width: SettingsGrid.mark)
            .padding(.trailing, SettingsGrid.gap)
            .accessibilityHidden(true)
    }
}

// MARK: - Topic rows

/// A setting on a topic page: name and value, its explanation, and at the right the chevron of its
/// page or its switch. The row opens the setting's page; a switch is a target of its own on top.
struct AgentsTopicRowView: View {
    let item: AgentTopicRow
    let harness: AgentHarness
    let place: RowPlace
    var asking = false
    let ui: IslandUI
    let targets: AgentsTargets

    private var row: AgentRow { item.row }

    private var switchOn: Bool? {
        if case .toggle(let on)? = row.control { return on }
        return nil
    }

    /// A value from the user's own file is the ordinary case: only another layer is named.
    private var origin: String? {
        row.origin == AgentRows.userFileName(harness) ? nil : row.origin
    }

    /// The row is lit for the pointer on it, and for the key on either of its targets.
    private var hot: Bool {
        guard let id = item.detail else { return false }
        return targets.isHot(.open(id), in: ui) || targets.isHot(.toggle(id), in: ui)
    }

    static func spoken(_ item: AgentTopicRow) -> String {
        let row = item.row
        // The switch is an element of its own and says its state.
        var parts: [String] = []
        if case .toggle? = row.control {} else { parts.append(row.fullValue) }
        if row.valueIsUnset { parts.append("No value in visible settings") }
        if let phrase = item.savedWarning ?? item.lastKnownWarning ?? row.warning.flatMap(AgentRows.phrase) { parts.append(phrase) }
        if let origin = row.origin { parts.append("from \(origin)") }
        if item.showsLock && row.locked { parts.append(AgentTopics.lockedNote) }
        if row.saving { parts.append("saving") }
        if let explanation = item.explanation { parts.append(explanation) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if let on = switchOn {
            // The switch sits over the row, not in it, so VoiceOver finds two elements and each
            // target keeps its own frame.
            opening.overlay(alignment: .trailing) { toggle(on: on).padding(.trailing, SettingsGrid.pad - 6) }
        } else {
            opening
        }
    }

    @ViewBuilder
    private var opening: some View {
        let drawn = AgentsBlockRow(place: place, hot: hot, ruleFrom: asking ? nil : SettingsGrid.marginEdge) {
            HStack(spacing: 0) {
                text
                if switchOn != nil {
                    Color.clear.frame(width: 32 + SettingsGrid.gap, height: 1)
                } else if item.detail != nil {
                    SettingsChevron().padding(.leading, SettingsGrid.gap)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.label)
        .accessibilityValue(Self.spoken(item))
        if let id = item.detail {
            drawn.accessibilityAddTraits(.isButton).agentsTarget(.open(id), targets)
        } else {
            drawn
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text(row.label)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 12)
                if row.warning != nil {
                    SettingsDot(color: SettingsTint.dot(.amber)).padding(.trailing, 6)
                }
                if switchOn == nil {
                    Text(row.value)
                        .font(.system(size: 13))
                        .foregroundStyle(row.valueIsUnset ? SettingsText.tertiary(hot: hot) : Theme.text2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if row.saving {
                    meta("Saving…")
                } else if let origin {
                    meta(origin)
                }
                if item.showsLock && row.locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(SettingsText.tertiary(hot: hot))
                        .padding(.leading, SettingsGrid.gap)
                }
            }
            let explanation = [item.savedWarning ?? item.lastKnownWarning, item.explanation].compactMap { $0 }.joined(separator: " ")
            if !explanation.isEmpty {
                Text(explanation)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func meta(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(SettingsText.tertiary(hot: hot))
            .lineLimit(1)
            .fixedSize()
            .padding(.leading, SettingsGrid.gap)
    }

    /// The switch in a 44 x 32 target. A dimmed switch is not a target.
    @ViewBuilder
    private func toggle(on: Bool) -> some View {
        let dim = !row.enabled || row.locked || row.saving
        let drawn = SettingsSwitch(on: on, dim: dim)
            .frame(width: 44, height: 32)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.label)
            .accessibilityValue(on ? "on" : "off")
            .accessibilityAddTraits(.isToggle)
        if case .toggle(let id)? = row.action {
            drawn.agentsTarget(.toggle(id), targets, isToggle: true)
        } else {
            drawn
        }
    }
}

/// "4 more settings": opens in place. The chevron points down, and up while the rows are shown.
struct AgentsDisclosureRow: View {
    let topic: AgentsTopic
    let title: String
    let hint: String?
    let expanded: Bool
    let place: RowPlace
    let ui: IslandUI
    let targets: AgentsTargets

    var body: some View {
        let action = AgentsAction.fold(topic)
        let hot = targets.isHot(action, in: ui)
        AgentsBlockRow(place: place, hot: hot) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13)).foregroundStyle(Theme.text1).lineLimit(1)
                    if let hint {
                        Text(hint)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SettingsText.tertiary(hot: hot))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hint.map { "\(title), \($0)" } ?? title)
        .accessibilityValue(expanded ? "expanded" : "collapsed")
        .accessibilityAddTraits(.isButton)
        .agentsTarget(action, targets)
    }
}

// MARK: - Topic page

struct AgentsTopicPageView: View {
    let model: AgentsSettingsModel
    let topic: AgentsTopic
    let ui: IslandUI
    let targets: AgentsTargets
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0

    private enum Line: Identifiable {
        case setting(AgentTopicRow), disclosure, question, pad

        var id: String {
            switch self {
            case .setting(let item): "row:\(item.id.setting):\(item.id.instance ?? "")"
            case .disclosure: "disclosure"
            case .question: "question"
            case .pad: "pad"
            }
        }
    }

    var body: some View {
        AgentsListFrame(keyRows: { model.keyRows(for: .topic(topic)) }, reveal: reveal, scrollsToEnd: scrollsToEnd,
                        snapshotOffset: snapshotOffset) {
            if let page = model.topicPage(topic) {
                content(page)
            } else {
                AgentsPageStatus(model: model, ui: ui, targets: targets)
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    @ViewBuilder
    private func content(_ page: AgentTopicPage) -> some View {
        AgentsPageText(text: page.meta, top: 0)
        if let scope = page.reviewScope {
            AgentsPageText(text: scope, color: Theme.text2, top: 2, checking: model.pageState == .refreshing)
        }
        if let visibility = page.reviewVisibility { AgentsPageText(text: visibility, top: 2) }
        if let note = page.metaNote { AgentsPageText(text: note, top: 2) }
        AgentsPageStatus(model: model, ui: ui, targets: targets)
        AgentsWriteResult(model: model, route: .topic(topic))
        if !page.rows.isEmpty {
            group(page.rows.map { .setting($0) })
        }
        if !page.folded.isEmpty {
            group([.disclosure] + (model.isExpanded(topic) ? page.folded.map { .setting($0) } : []), page: page)
        }
        if !page.links.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(page.links.enumerated()), id: \.element.id) { index, link in
                    AgentsValueRow(label: link.topic.title, value: link.value, chevron: true,
                                   action: .openTopic(link.topic), place: RowPlace(index, of: page.links.count),
                                   ui: ui, targets: targets)
                }
            }
            .padding(.top, SettingsMetrics.sectionGap)
        }
        if topic == .more, let title = model.revealTitle {
            AgentsRevealRow(title: title, harness: model.tab, ui: ui, targets: targets)
                .padding(.top, SettingsMetrics.sectionGap)
        }
    }

    /// One group: the rows top to bottom, and under the one that asks its question and the 8 pt that
    /// close it.
    private func group(_ lines: [Line], page: AgentTopicPage? = nil) -> some View {
        let all = lines.flatMap { line -> [Line] in
            if case .setting(let item) = line, model.question?.row == item.id { return [line, .question, .pad] }
            return [line]
        }
        return VStack(spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.element.id) { index, line in
                let place = RowPlace(index, of: all.count)
                switch line {
                case .setting(let item):
                    AgentsTopicRowView(item: item, harness: model.tab, place: place,
                                       asking: model.question?.row == item.id, ui: ui, targets: targets)
                case .disclosure:
                    if let page {
                        let expanded = model.isExpanded(topic)
                        AgentsDisclosureRow(topic: topic,
                                            title: AgentTopics.foldLabel(count: page.folded.count, expanded: expanded),
                                            hint: page.foldHint, expanded: expanded, place: place, ui: ui,
                                            targets: targets)
                    }
                case .question:
                    if let question = model.question {
                        AgentsQuestionView(question: question, place: place, indent: 0, ui: ui, targets: targets)
                    }
                case .pad:
                    SettingsRow(height: 8, place: place, ruleFrom: nil) { EmptyView() }
                }
            }
        }
        .padding(.top, SettingsMetrics.sectionGap)
    }
}

/// What the last write said, and on a topic or a setting's page whether open sessions may still use the old value.
struct AgentsWriteResult: View {
    let model: AgentsSettingsModel
    let route: AgentsRoute

    /// The home page lists those sessions; these pages only say they are there.
    private var saysRestart: Bool {
        switch route {
        case .topic, .list: true
        case .home, .folder: false
        }
    }

    var body: some View {
        if let result = model.writeResult(on: route) {
            AgentsResultLine(status: result)
            if saysRestart, let notice = model.restartNotice {
                AgentsResultLine(status: AgentsResultStatus(text: notice, dot: nil))
            }
        }
    }
}

// MARK: - Detail page

struct AgentsDetailPageView: View {
    let model: AgentsSettingsModel
    let id: HarnessRowID
    let ui: IslandUI
    let targets: AgentsTargets
    var reveal: AgentsAction?
    var scrollsToEnd = false
    var snapshotOffset: CGFloat = 0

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
        AgentsListFrame(keyRows: { model.keyRows(for: .list(id)) }, reveal: reveal, scrollsToEnd: scrollsToEnd,
                        snapshotOffset: snapshotOffset, rulesScroll: id == AgentTopics.rulesRow ? model.rulesScroll : nil) {
            if let page = model.detail(id) {
                content(page)
            } else if model.snapshot == nil {
                AgentsPageStatus(model: model, ui: ui, targets: targets)
            } else {
                SettingsNote(text: "None")
            }
        }
        .padding(.top, SettingsMetrics.pageInset)
        .padding(.horizontal, SettingsGrid.inset)
    }

    @ViewBuilder
    private func content(_ page: AgentDetailPage) -> some View {
        let checking = model.pageState == .refreshing
        if let heading = page.heading {
            AgentsPageText(text: heading, size: 13, weight: .semibold, color: Theme.text1, top: 0)
                .accessibilityAddTraits(.isHeader)
        }
        let checkingInMetadata = checking && page.reviewScope == nil && page.group == .permissions
        AgentsPageText(text: page.meta, top: page.heading == nil ? 0 : 4,
                       checking: checkingInMetadata && page.metaNote == nil)
        if let note = page.metaNote {
            AgentsPageText(text: note, top: 2, checking: checkingInMetadata)
        }
        AgentsPageText(text: page.explanation, size: 13, color: Theme.text1, top: 8)
        if let sentence = page.valueSentence { AgentsPageText(text: sentence, size: 13, color: Theme.text1) }
        if let timing = page.timing { AgentsPageText(text: timing, color: Theme.text2, top: 6) }
        if let scope = page.reviewScope {
            AgentsPageText(text: scope, color: Theme.text2, top: 2, checking: checking)
        }
        if let visibility = page.reviewVisibility { AgentsPageText(text: visibility, top: 2) }
        AgentsPageStatus(model: model, ui: ui, targets: targets)
        AgentsWriteResult(model: model, route: .list(id))
        if !page.sources.isEmpty {
            SettingsGroupHeader(title: "WHERE IT COMES FROM").accessibilityAddTraits(.isHeader)
            ForEach(Array(page.sources.enumerated()), id: \.offset) { index, source in
                AgentsSourceRowView(source: source, place: RowPlace(index, of: page.sources.count))
            }
            if let note = page.overrideNote { SettingsGroupFooter(text: note) }
        }
        bodyRows(page.body)
    }

    @ViewBuilder
    private func bodyRows(_ body: AgentDetailPage.Body) -> some View {
        switch body {
        case .choices(let page): choices(page)
        case .toggle(let row):
            defaultHeader
            toggleRow(row)
        case .noEntries:
            defaultHeader
            SettingsGroupFooter(text: AgentTopics.noEntries(for: id))
        case .list(let list): items(list)
        case .rules(let page): AgentsRulesList(page: page)
        case .none: EmptyView()
        }
    }

    private var defaultHeader: some View {
        SettingsGroupHeader(title: "YOUR DEFAULT").accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func toggleRow(_ row: AgentRow) -> some View {
        let asking = model.question?.row == row.id
        AgentsValueRow(label: row.label, value: row.value, spoken: row.fullValue, unset: row.valueIsUnset,
                       warning: row.warning, locked: row.locked, action: row.action, control: row.control,
                       switchDim: !row.enabled, saving: row.saving, asking: asking,
                       place: asking ? .first : .only, ui: ui, targets: targets)
        if asking, let question = model.question {
            AgentsQuestionView(question: question, place: .middle, indent: 0, ui: ui, targets: targets)
            SettingsRow(height: 8, place: .last, ruleFrom: nil) { EmptyView() }
        }
    }

    /// The choices top to bottom, and under the asked one its question and the 8 pt that close it.
    @ViewBuilder
    private func choices(_ page: AgentChoicePage) -> some View {
        let lines = page.rows.flatMap { row -> [Line] in
            let asking = model.question?.row == id && model.question?.option != nil && model.question?.option == row.option
            return asking ? [.choice(row), .question, .pad] : [.choice(row)]
        }
        let targetsOn = model.choicesAreTargets(page)
        defaultHeader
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
        SettingsGroupFooter(text: page.footer)
    }

    @ViewBuilder
    private func items(_ list: AgentListPage) -> some View {
        if list.items.isEmpty {
            SettingsNote(text: "None")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                    AgentsListItemRow(item: item, place: RowPlace(index, of: list.items.count))
                }
            }
            .padding(.top, SettingsMetrics.sectionGap)
            if let footer = list.footer { SettingsGroupFooter(text: footer) }
        }
    }
}

private struct AgentsRulesList: View {
    let page: AgentRulesPage

    private enum Line {
        case action(String, Int)
        case tool(String)
        case rule(AgentRuleAction, AgentListItem, RowPlace)
        case countOnly
    }

    private var onlyCounts: Bool {
        page.actions.allSatisfy { $0.tools.isEmpty } && page.actions.contains { $0.count > 0 }
    }

    private var lines: [Line] {
        let onlyCounts = onlyCounts
        let groups = page.actions.flatMap { action -> [Line] in
            let header = Line.action(action.action.rawValue, action.count)
            if action.tools.isEmpty { return action.count > 0 && !onlyCounts ? [header, .countOnly] : [header] }
            return [header] + action.tools.flatMap { tool in
                [.tool(tool.name)] + tool.rules.enumerated().map { index, rule in
                    .rule(action.action, rule, RowPlace(index, of: tool.rules.count))
                }
            }
        }
        return onlyCounts ? [.countOnly] + groups : groups
    }

    var body: some View {
        if let note = page.projectionNote { SettingsGroupFooter(text: note) }
        if page.actions.isEmpty {
            SettingsGroupFooter(text: "No permission rules in visible settings.")
        }
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
            switch line {
            case .action(let title, let count):
                SettingsGroupHeader(title: "\(title.uppercased()) · \(count)").accessibilityAddTraits(.isHeader)
            case .tool(let name):
                AgentsPageText(text: name, weight: .semibold, color: Theme.text2, top: 6)
                    .padding(.bottom, 6)
                    .accessibilityAddTraits(.isHeader)
            case .rule(let action, let rule, let place):
                let detail = [action.rawValue, rule.trailing].compactMap { $0 }.joined(separator: " · ")
                AgentsBlockRow(place: place) {
                    HStack(alignment: .firstTextBaseline, spacing: SettingsGrid.gap) {
                        Text(verbatim: rule.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.text1)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(Theme.text2)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: "\(rule.text), \(detail)"))
                }
            case .countOnly:
                SettingsGroupFooter(text: "Only the count is available.")
            }
        }
    }
}
