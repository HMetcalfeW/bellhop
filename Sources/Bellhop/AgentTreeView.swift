import BellhopSupport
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

    struct Row: Identifiable {
        let node: SubagentNode
        let sessionID: String
        let depth: Int
        let parent: Subagent?
        let harness: String
        let isOpen: Bool
        let isWaiting: Bool
        let isPossiblyStale: Bool
        var isPendingReview = false
        var detailIdentity: String? = nil

        var id: String { node.id }
        var parentID: String? { parent?.id }
        var name: String { AgentTreeLayout.label(node.agent, harness: harness) }
        var fullName: String { AgentTreeLayout.fullLabel(node.agent, harness: harness) }
        var state: String { isPendingReview ? RowText.pendingReview : (isWaiting ? "Waiting" : "Working") }
        var stateText: String { isPossiblyStale ? "\(state) · \(RowText.possiblyStale)" : state }
        var phase: Phase { isPendingReview ? .idle : (isWaiting ? .attention : .working) }
        var startedAt: Date? { node.agent.startedAt == .distantPast ? nil : node.agent.startedAt }
        var target: IslandTarget { .agentNode(session: sessionID, agent: id) }

        var accessibilityLocation: String {
            let details = isOpen ? "details expanded" : "details collapsed"
            let level = "Level \(depth + 1)"
            guard let parent else { return "\(level), \(details)" }
            return "\(level), parent \(AgentTreeLayout.label(parent, harness: harness)), \(details)"
        }

        var effortText: String? { node.agent.effort.map { "\($0) effort" } }

        func accessibilityValue(at date: Date) -> String {
            let elapsed = startedAt.map { Elapsed.format(date.timeIntervalSince($0)) }
            let stale = isPossiblyStale ? RowText.possiblyStale : nil
            return [state, stale, elapsed, accessibilityLocation, isOpen ? detailText : nil].compactMap { $0 }
                .joined(separator: ", ")
        }

        var detailText: String {
            let agent = node.agent
            let activity = agent.tool.map { [$0.name, $0.summary].filter { !$0.isEmpty }.joined(separator: " · ") }
            let role = Subagent.meaningful(agent.type)
            var shown = Set([fullName])
            let text = [agent.modelLabel, effortText, Subagent.meaningful(agent.nickname),
                        role, detailIdentity, activity]
                .compactMap { $0 }
                .filter { !$0.isEmpty && shown.insert($0).inserted }.joined(separator: " · ")
            return text.isEmpty ? "No activity details" : text
        }
    }

    private let sessionID: String
    let summaryText: String
    /// Whether the summary line is drawn: there are agents, and a frozen tree has room for it.
    let shows: Bool
    let isOpen: Bool
    let rows: [Row]
    /// The tree's height while the row order is frozen. Only what fits in it is drawn and hittable.
    private let frozenHeight: CGFloat?
    private let indentationStep: CGFloat

    /// Pass `showsPendingReview` only where no live approval card covers the session.
    init(session: AgentSession, disclosure: AgentTreeDisclosure, frozen: FrozenOrder? = nil,
         showsPendingReview: Bool = false) {
        sessionID = session.id
        let agents = session.subagents.filter(\.holds)
        let waitingIDs = session.waitingSubagentIDs
        let waiting = agents.filter { waitingIDs.contains($0.id) }
        let waitingCount = waiting.count
        let workingCount = agents.count - waitingCount
        let unconfirmed = showsPendingReview ? session.permissionOnlyCodexWorkerIDs : []
        let reviews = waiting.filter { unconfirmed.contains($0.id) }
        func stale(_ group: [Subagent]) -> String {
            let count = group.count { session.possiblyStaleWorkerIDs.contains($0.id) }
            return count > 0 ? " (\(count) possibly stale)" : ""
        }
        if !reviews.isEmpty {
            let others = waiting.filter { !unconfirmed.contains($0.id) }
            let parts = [
                "\(RowText.agentCount(reviews.count)) pending review\(stale(reviews))",
                others.isEmpty ? nil : "\(others.count) waiting\(stale(others))",
                workingCount > 0 ? "\(workingCount) working" : nil,
            ]
            summaryText = parts.compactMap { $0 }.joined(separator: " · ")
        } else if waitingCount == 0 {
            summaryText = "\(RowText.agentCount(workingCount)) working"
        } else if workingCount == 0 {
            summaryText = "\(RowText.agentCount(waitingCount)) waiting\(stale(waiting))"
        } else {
            summaryText = "\(waitingCount) waiting\(stale(waiting)) · \(workingCount) working"
        }
        frozenHeight = frozen?.treeHeights[session.id]
        shows = !agents.isEmpty && (frozenHeight ?? Self.summaryHeight) >= Self.summaryHeight
        let details = disclosure.openSessions[session.id]
        isOpen = details != nil && shows
        var running = session
        running.subagents = agents
        let visible = isOpen ? Self.visibleRows(running.subagentTree, session: session, details: details ?? [],
                                                unconfirmed: unconfirmed) : []
        let fitted: [Row]
        if let frozenHeight {
            let held = frozen?.treeRows[session.id] ?? []
            fitted = Self.rows(visible.filter { held.contains($0.id) }, fitting: frozenHeight - Self.summaryHeight)
        } else {
            fitted = visible
        }
        let deepest = fitted.lazy.map(\.depth).max() ?? 0
        let step = min(Self.indentPerLevel, Self.indentBudget / CGFloat(max(deepest, 1)))
        indentationStep = step
        rows = Self.withIdentityDetails(fitted, isCodex: session.agent == "codex", indentation: step * CGFloat(deepest))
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
        let label = fullLabel(agent, harness: harness)
        return harness == "codex" ? String(label.prefix(80)) : label
    }

    private static func fullLabel(_ agent: Subagent, harness: String) -> String {
        if let label = workerTitle(agent) ?? Subagent.meaningful(agent.type) {
            return label
        }
        if harness == "codex" {
            return identitySuffix(agent, threadID: threadID(agent)).map { "Subagent \($0)" } ?? "Subagent"
        }
        return "subagent"
    }

    private static func workerTitle(_ agent: Subagent) -> String? {
        Subagent.meaningful(agent.taskName) ?? Subagent.meaningful(agent.description) ?? Subagent.meaningful(agent.nickname)
    }

    private static func threadID(_ agent: Subagent) -> String? {
        let candidate = CodexRollout.rolloutThreadID(agent.id) ?? agent.id
        return UUID(uuidString: candidate)?.uuidString.lowercased()
    }

    private static let maximumSuffixLength = 12

    private static func identitySuffix(_ agent: Subagent, threadID: String?) -> String? {
        guard let threadID else { return nil }
        if let suffix = agent.displayIDSuffix?.lowercased(),
           (6...maximumSuffixLength).contains(suffix.count), threadID.hasSuffix(suffix) {
            return suffix
        }
        return String(threadID.suffix(6))
    }

    private static func withIdentityDetails(_ visible: [Row], isCodex: Bool, indentation: CGFloat) -> [Row] {
        // Compare a common prefix across the outline. Indentation and long state labels leave
        // less room for names, and full-width or broad glyphs can clip well before Latin text.
        let names = visible.map { $0.name.prefix(36) }
        let stale = visible.contains(where: \.isPossiblyStale)
        let broad = names.contains { name in
            name.contains { $0.asciiValue == nil || $0 == "W" || $0 == "M" }
        }
        // Leave room for the padded state capsule and a longer elapsed time.
        let limit = (stale ? 27 : 34) - Int(indentation / 8)
        let prefixLength = max(1, broad ? limit * 2 / 3 : limit)
        let prefixes = names.map { $0.prefix(prefixLength) }
        let nameCounts = Dictionary(prefixes.map { ($0, 1) }, uniquingKeysWith: +)
        let ids = visible.map { isCodex ? threadID($0.node.agent) : nil }
        let disambiguating = visible.indices.filter { index in
            let agent = visible[index].node.agent
            let needsCodexIdentity = isCodex && workerTitle(agent) == nil
                && (Subagent.meaningful(agent.type) != nil || ids[index] == nil)
            return needsCodexIdentity || nameCounts[prefixes[index], default: 0] > 1
        }
        guard !disambiguating.isEmpty else { return visible }
        var suffixes = visible.indices.map { index in
            identitySuffix(visible[index].node.agent, threadID: ids[index])
        }
        while true {
            let groups = Dictionary(grouping: disambiguating, by: { suffixes[$0] })
            let collisions = groups.filter { $0.key != nil && $0.value.count > 1 }.values
            guard !collisions.isEmpty else { break }
            for index in collisions.joined() {
                if let id = ids[index], let suffix = suffixes[index], suffix.count < maximumSuffixLength {
                    suffixes[index] = String(id.suffix(suffix.count + 1))
                } else {
                    suffixes[index] = nil
                }
            }
        }
        var rows = visible
        for index in disambiguating {
            // The number describes the current outline position. Targets and disclosure use the worker ID.
            rows[index].detailIdentity = suffixes[index].map { "Thread \($0)" } ?? "Row \(index + 1)"
        }
        return rows
    }

    var summary: IslandTarget { .agentTree(sessionID) }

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

    private static func visibleRows(_ nodes: [SubagentNode], session: AgentSession, details: Set<String>,
                                    unconfirmed: Set<String>) -> [Row] {
        var rows: [Row] = []
        let waiting = session.waitingSubagentIDs
        func append(_ nodes: [SubagentNode], depth: Int, parent: Subagent?) {
            for node in nodes {
                let isWaiting = waiting.contains(node.id)
                let isPossiblyStale = session.possiblyStaleWorkerIDs.contains(node.id)
                rows.append(Row(node: node, sessionID: session.id, depth: depth, parent: parent,
                                harness: session.agent, isOpen: details.contains(node.id),
                                isWaiting: isWaiting, isPossiblyStale: isPossiblyStale,
                                isPendingReview: isWaiting && unconfirmed.contains(node.id)))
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
    let tree: AgentTreeLayout
    let ui: IslandUI
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.contrastIncreased) private var increasedContrast
    let referenceDate: Date?

    var body: some View {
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
        HStack(spacing: 7) {
            disclosure(tree.isOpen)
            Text(tree.summaryText).font(.system(size: 11, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.glanceMetadata)
        .font(.system(size: 11))
        .frame(height: AgentTreeLayout.summaryHeight)
        .padding(.leading, Metrics.textInset)
        .padding(.trailing, 10)
        .background(HoverFill(hot: ui.hovered == tree.summary))
        .islandTarget(tree.summary)
        .accessibilityLabel(tree.isOpen ? "Hide agent rows" : "Show agent rows")
        .accessibilityValue("\(tree.isOpen ? "Expanded" : "Collapsed"), \(tree.summaryText)")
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
                .help(row.fullName)
            Spacer(minLength: 4)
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
        .frame(height: AgentTreeLayout.rowHeight)
        .padding(.leading, indent)
        .padding(.trailing, 10)
        .background(HoverFill(hot: ui.hovered == row.target))
        .islandTarget(row.target)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.accessibilityValue(at: now))
        .accessibilityHint(row.isOpen ? "Hides agent details" : "Shows agent details")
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
            .accessibilityHidden(true)
    }

    private func disclosure(_ isOpen: Bool) -> some View {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .frame(width: 12)
            .accessibilityHidden(true)
    }
}
