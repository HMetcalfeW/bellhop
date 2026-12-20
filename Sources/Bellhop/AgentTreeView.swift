import SwiftUI

struct AgentTreeDisclosure: Equatable {
    private(set) var openSessions: [String: Set<String>] = [:]

    mutating func toggleSession(_ id: String) {
        if openSessions.removeValue(forKey: id) == nil { openSessions[id] = [] }
    }

    mutating func toggleDetail(_ agent: String, in session: String) {
        guard var details = openSessions[session] else { return }
        if details.remove(agent) == nil { details.insert(agent) }
        openSessions[session] = details
    }

    mutating func reconcile(with runningIDs: [String: Set<String>]) {
        for session in openSessions.keys {
            openSessions[session] = runningIDs[session].map { openSessions[session, default: []].intersection($0) }
        }
    }
}

struct AgentTreeLayout {
    static let summaryHeight: CGFloat = 28
    static let rowHeight: CGFloat = 28
    static let detailHeight: CGFloat = 22
    private static let indentPerLevel: CGFloat = 14
    private static let indentBudget: CGFloat = 196
    /// Room for real model ids, and a bound against an absurd one.
    static let modelLimit = 32

    struct Row: Identifiable {
        let node: SubagentNode
        let sessionID: String
        let depth: Int
        let parent: Subagent?
        let harness: String
        let isOpen: Bool
        let isWaiting: Bool
        let isPossiblyStale: Bool

        var id: String { node.id }
        var parentID: String? { parent?.id }
        var name: String { AgentTreeLayout.label(node.agent, harness: harness) }
        var state: String { isWaiting ? "Waiting" : "Working" }
        var stateText: String { isPossiblyStale ? "\(state) · \(RowText.possiblyStale)" : state }
        var phase: Phase { isWaiting ? .attention : .working }
        var startedAt: Date? { node.agent.startedAt == .distantPast ? nil : node.agent.startedAt }
        var target: IslandTarget { .agentNode(session: sessionID, agent: id) }

        var accessibilityLocation: String {
            let details = isOpen ? "details expanded" : "details collapsed"
            let level = "Level \(depth + 1)"
            guard let parent else { return "\(level), \(details)" }
            return "\(level), parent \(AgentTreeLayout.label(parent, harness: harness)), \(details)"
        }

        /// The model's display name, whole. An id longer than `modelLimit` is cut from the end, so what
        /// shows is always the start of the name.
        var modelText: String? {
            guard let label = node.agent.modelLabel else { return nil }
            guard label.count > AgentTreeLayout.modelLimit else { return label }
            return String(label.prefix(AgentTreeLayout.modelLimit - 1)) + "…"
        }

        var effortText: String? { node.agent.effort.map { "\($0) effort" } }

        func accessibilityValue(at date: Date) -> String {
            let elapsed = startedAt.map { Elapsed.format(date.timeIntervalSince($0)) }
            let stale = isPossiblyStale ? RowText.possiblyStale : nil
            return [state, stale, node.agent.modelLabel, elapsed, accessibilityLocation].compactMap { $0 }
                .joined(separator: ", ")
        }

        var detailText: String {
            let agent = node.agent
            let activity = agent.tool.map { [$0.name, $0.summary].filter { !$0.isEmpty }.joined(separator: " · ") }
            let role = agent.type.isEmpty || agent.type == "default" ? nil : agent.type
            let identity = harness == "codex" ? "Thread \(agent.displayIDSuffix ?? String(agent.id.suffix(6)))" : nil
            let text = [agent.nickname, identity, role, agent.modelLabel, effortText, activity, agent.description]
                .compactMap { $0 }
                .filter { !$0.isEmpty && $0 != name }.joined(separator: " · ")
            return text.isEmpty ? "No activity details" : text
        }
    }

    let session: AgentSession
    let agents: [Subagent]
    /// Whether the summary line is drawn: there are agents, and a frozen tree has room for it.
    let shows: Bool
    let isOpen: Bool
    let rows: [Row]
    /// The tree's height while the row order is frozen. Only what fits in it is drawn and hittable.
    private let frozenHeight: CGFloat?
    private let indentationStep: CGFloat

    init(session: AgentSession, disclosure: AgentTreeDisclosure, frozen: FrozenOrder? = nil) {
        self.session = session
        agents = session.subagents.filter(\.holds)
        frozenHeight = frozen?.treeHeights[session.id]
        shows = !agents.isEmpty && (frozenHeight ?? Self.summaryHeight) >= Self.summaryHeight
        let details = disclosure.openSessions[session.id]
        isOpen = details != nil && shows
        var running = session
        running.subagents = agents
        let visible = isOpen ? Self.visibleRows(running.subagentTree, session: session, details: details ?? []) : []
        if let frozenHeight {
            let held = frozen?.treeRows[session.id] ?? []
            rows = Self.rows(visible.filter { held.contains($0.id) }, fitting: frozenHeight - Self.summaryHeight)
        } else {
            rows = visible
        }
        let deepest = rows.lazy.map(\.depth).max() ?? 0
        indentationStep = min(Self.indentPerLevel, Self.indentBudget / CGFloat(max(deepest, 1)))
    }

    /// The leading rows whose lines, details included, fit in `room`.
    private static func rows(_ rows: [Row], fitting room: CGFloat) -> [Row] {
        var used: CGFloat = 0
        var fitting: [Row] = []
        for row in rows {
            used += rowHeight + (row.isOpen ? detailHeight : 0)
            guard used <= room else { break }
            fitting.append(row)
        }
        return fitting
    }

    static func label(_ agent: Subagent, harness: String) -> String {
        harness == "codex" ? agent.displayLabel : RowText.agentLabel(agent)
    }

    var summary: IslandTarget { .agentTree(session.id) }

    var targets: [IslandTarget] {
        shows ? [summary] + rows.map(\.target) : []
    }

    var height: CGFloat {
        if let frozenHeight { return frozenHeight }
        guard shows else { return 0 }
        return Self.summaryHeight + CGFloat(rows.count) * Self.rowHeight
            + CGFloat(rows.filter(\.isOpen).count) * Self.detailHeight
    }

    func indent(for row: Row) -> CGFloat {
        Metrics.textInset + 16 + CGFloat(row.depth) * indentationStep
    }

    private static func visibleRows(_ nodes: [SubagentNode], session: AgentSession, details: Set<String>) -> [Row] {
        var rows: [Row] = []
        let waiting = session.waitingSubagentIDs
        func append(_ nodes: [SubagentNode], depth: Int, parent: Subagent?) {
            for node in nodes {
                rows.append(Row(node: node, sessionID: session.id, depth: depth, parent: parent,
                                harness: session.agent, isOpen: details.contains(node.id),
                                isWaiting: waiting.contains(node.id),
                                isPossiblyStale: session.possiblyStaleWorkerIDs.contains(node.id)))
                append(node.children, depth: depth + 1, parent: node.agent)
            }
        }
        append(nodes, depth: 0, parent: nil)
        return rows
    }
}

extension IslandUI {
    func reconcileAgentTree(in sessions: [AgentSession]) {
        let active = sessions.filter { $0.runningSubagentCount > 0 }
        let runningIDs = Dictionary(uniqueKeysWithValues: active.map { session in
            (session.id, Set(session.subagents.lazy.filter(\.holds).map(\.id)))
        })
        agentTree.reconcile(with: runningIDs)
        let previousParents = agentTreeParents
        agentTreeParents = Dictionary(uniqueKeysWithValues: active.compactMap { session in
            guard agentTree.openSessions[session.id] != nil else { return nil }
            let rows = AgentTreeLayout(session: session, disclosure: agentTree).rows
            return (session.id, Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                row.parentID.map { (row.id, $0) }
            }))
        })

        guard let id = hovered?.agentTreeSessionID else { return }
        guard let survivors = runningIDs[id] else {
            moveAgentTreeFocus(to: sessions.contains(where: { $0.id == id }) ? .jump(id) : nil)
            return
        }
        guard case .agentNode(_, let agent) = hovered else { return }
        guard agentTree.openSessions[id] != nil else {
            moveAgentTreeFocus(to: .agentTree(id))
            return
        }
        guard !survivors.contains(agent) else { return }
        var ancestor = previousParents[id]?[agent]
        while let candidate = ancestor {
            if survivors.contains(candidate) {
                moveAgentTreeFocus(to: .agentNode(session: id, agent: candidate))
                return
            }
            ancestor = previousParents[id]?[candidate]
        }
        moveAgentTreeFocus(to: .agentTree(id))
    }

    private func moveAgentTreeFocus(to target: IslandTarget?) {
        guard keyHighlighted else {
            hovered = nil
            return
        }
        hovered = target
        scrollRequest = target.map { IslandScrollRequest(target: $0) }
        if target == nil { keyHighlighted = false }
    }
}

struct AgentTreeView: View {
    let session: AgentSession
    let ui: IslandUI
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast
    var referenceDate: Date?

    var body: some View {
        let tree = AgentTreeLayout(session: session, disclosure: ui.agentTree, frozen: ui.frozen)
        if tree.height > 0 {
            VStack(spacing: 0) {
                if tree.shows {
                    summary(tree)
                        .id(tree.summary)
                }
                ForEach(tree.rows) { row in
                    let indent = tree.indent(for: row)
                    VStack(spacing: 0) {
                        nodeRow(row, indent: indent)
                        if row.isOpen { detail(row, indent: indent) }
                    }
                    .id(row.target)
                }
            }
            .frame(height: tree.height, alignment: .top)
        }
    }

    private func summary(_ tree: AgentTreeLayout) -> some View {
        let count = RowText.agentCount(tree.agents.count)
        let names = tree.agents.prefix(2).map { AgentTreeLayout.label($0, harness: session.agent) }.joined(separator: ", ")
        return HStack(spacing: 7) {
            disclosure(tree.isOpen)
            Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
            Text(count).font(.system(size: 11, weight: .semibold)).fixedSize()
            if !tree.isOpen {
                Text("·").accessibilityHidden(true)
                Text(names).lineLimit(1)
                if tree.agents.count > 2 {
                    Text("+\(tree.agents.count - 2)").fixedSize()
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.text2)
        .font(.system(size: 11))
        .frame(height: AgentTreeLayout.summaryHeight)
        .padding(.leading, Metrics.textInset)
        .padding(.trailing, 10)
        .background(HoverFill(hot: ui.hovered == tree.summary))
        .islandTarget(tree.summary)
        .accessibilityLabel(tree.isOpen ? "Hide \(count)" : "Show \(count)")
        .accessibilityValue(tree.isOpen ? "Expanded" : "Collapsed")
    }

    @ViewBuilder
    private func nodeRow(_ row: AgentTreeLayout.Row, indent: CGFloat) -> some View {
        if let referenceDate {
            nodeRow(row, indent: indent, now: referenceDate)
        } else if let start = row.startedAt {
            TimelineView(.periodic(from: start, by: 1)) { tick in
                nodeRow(row, indent: indent, now: tick.date)
            }
        } else {
            nodeRow(row, indent: indent, now: .distantPast)
        }
    }

    private func nodeRow(_ row: AgentTreeLayout.Row, indent: CGFloat, now: Date) -> some View {
        // The model is dropped whole, never truncated, when the name needs the width: the first
        // variant that fits is drawn, and the last variant truncates the name.
        ViewThatFits(in: .horizontal) {
            if row.modelText != nil { nodeContent(row, now: now, showsModel: true) }
            nodeContent(row, now: now, showsModel: false)
        }
        .frame(height: AgentTreeLayout.rowHeight)
        .padding(.leading, indent)
        .padding(.trailing, 10)
        .background(HoverFill(hot: ui.hovered == row.target))
        .islandTarget(row.target)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.accessibilityValue(at: now))
        .accessibilityHint(row.isOpen ? "Hides agent details" : "Shows agent details")
    }

    private func nodeContent(_ row: AgentTreeLayout.Row, now: Date, showsModel: Bool) -> some View {
        let tint = gradientActive && !increasedContrast
            ? Theme.sessionStateTint(row.phase, preferences: ui.appearance.preferences) : nil
        return HStack(spacing: 7) {
            disclosure(row.isOpen)
            Circle()
                .fill(tint.map { Color(hex: $0.dot) } ?? row.phase.tint)
                .frame(width: 5, height: 5)
                .background {
                    if tint != nil { Circle().fill(Theme.surface).padding(-2) }
                }
                .accessibilityHidden(true)
            Text(row.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .help([row.name, row.node.agent.modelLabel].compactMap { $0 }.joined(separator: " · "))
            Spacer(minLength: 4)
            if showsModel, let model = row.modelText {
                Text(model)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .fixedSize()
                    .help(row.node.agent.modelLabel ?? model)
            }
            Text(row.stateText)
                .font(.system(size: 11))
                .foregroundStyle(tint.map { Color(hex: $0.label) } ?? Theme.text2.color(increased: increasedContrast))
                .fixedSize()
                .padding(.horizontal, tint == nil ? 0 : 5)
                .background(tint == nil ? Color.clear : Theme.sessionStateBacking, in: Capsule())
            if let start = row.startedAt {
                Elapsed(since: start, referenceDate: now).fixedSize()
            }
        }
    }

    private func detail(_ row: AgentTreeLayout.Row, indent: CGFloat) -> some View {
        Text(row.detailText)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .help(row.detailText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: AgentTreeLayout.detailHeight)
            .padding(.leading, indent + 26)
            .padding(.trailing, 10)
    }

    private func disclosure(_ isOpen: Bool) -> some View {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .frame(width: 12)
            .accessibilityHidden(true)
    }
}
