import SwiftUI

struct SignalReceipt: Hashable {
    let key: ExternalNoticeKey
    let order: UInt64

    init(_ notice: StoredExternalNotice) {
        key = ExternalNoticeKey(source: notice.source, id: notice.id)
        order = notice.receivedOrder
    }

    func open(to destination: SignalDestination) -> IslandTarget {
        .externalNotice(.open(source: key.source, id: key.id, destination: destination), receivedOrder: order)
    }

    var toggle: IslandTarget { .externalNotice(.toggleDetail(source: key.source, id: key.id), receivedOrder: order) }
    var dismiss: IslandTarget { .externalNotice(.dismiss(source: key.source, id: key.id), receivedOrder: order) }
}

struct SignalDestination: Hashable, Sendable {
    let url: String
    let worktree: String?

    init(_ notice: StoredExternalNotice) {
        url = notice.notice.url
        worktree = IslandController.normalizedExternalWorktree(of: notice)
    }
}

struct PinnedSignals {
    static let empty = PinnedSignals(brief: [], pinned: [], expanded: false)
    static let pinnedLimit = 3
    static let sessionHeight: CGFloat = 34
    static let pinHeight: CGFloat = 46
    static let headerHeight: CGFloat = 26

    struct Row: Identifiable {
        let target: IslandTarget
        let title: String
        let detail: String
        let date: Date?
        var signal: Signal?
        var destinationUnavailable = false

        var id: IslandTarget { target }
        var targets: [IslandTarget] {
            guard let signal else { return [target] }
            var actions = [target]
            if target != signal.receipt.toggle { actions.append(signal.receipt.toggle) }
            if signal.detailOpen {
                if signal.canOpen, target != signal.openTarget { actions.append(signal.openTarget) }
                actions.append(signal.receipt.dismiss)
            }
            return actions
        }
        var height: CGFloat {
            guard let signal else { return PinnedSignals.sessionHeight }
            return PinnedSignals.pinHeight + (signal.detailOpen ? detailHeight : 0)
        }
        var detailHeight: CGFloat { detail.isEmpty ? 54 : 86 }
    }

    struct Signal {
        let receipt: SignalReceipt
        let reason: String
        let showsMark: Bool
        let route: SignalDestination
        let githubDestination: String?
        let detailOpen: Bool

        init(_ notice: StoredExternalNotice, detailOpen: Bool) {
            receipt = SignalReceipt(notice)
            reason = Self.reason(for: notice)
            showsMark = notice.behavior?.showsNoticeMark == true
            route = SignalDestination(notice)
            githubDestination = notice.notice.parsedURL.map { url in
                let parts = url.pathComponents
                let item = parts[3] == "pull" ? "PR" : "issue"
                return "GitHub · \(parts[1])/\(parts[2]) \(item) #\(parts[4])"
            }
            self.detailOpen = detailOpen
        }

        var source: String { receipt.key.source == "doorman" ? "Doorman" : receipt.key.source }
        var hasWorktree: Bool { route.worktree != nil }
        var openTarget: IslandTarget { receipt.open(to: route) }
        var disclosureAccessibilityValue: String { detailOpen ? "Expanded" : "Collapsed" }
        var canOpen: Bool { hasWorktree || githubDestination != nil }
        var openLabel: String { hasWorktree ? "Open" : "Open on GitHub" }
        var destination: String {
            if hasWorktree {
                if let githubDestination { return "Worktree session or \(githubDestination)" }
                return "Worktree session, if available"
            }
            return githubDestination ?? "No destination available"
        }

        private static func reason(for notice: StoredExternalNotice) -> String {
            switch notice.kind {
            case .readyToMerge: "Ready to merge"
            case .reviewPassed: "Review passed"
            case .changesRequested: "Changes requested"
            case .ciFailed: "Checks failed"
            case .conflict: "Merge conflict"
            case .needsUpdate: "Needs update"
            case .merged: "Merged"
            case .mergedDifferentHead: "Merged with a different head"
            case .closed: "Closed"
            case .staleHead: "Commit changed"
            case .incompleteSnapshot: "Incomplete update"
            case .policyBlocked: "Blocked by policy"
            case .info: notice.urgency == .error ? "Error reported" : "Update"
            }
        }
    }

    var brief: [Row]
    var pinned: [Row]
    var expanded: Bool

    var count: Int { brief.count + pinned.count }
    var indicatorCount: Int {
        (brief + pinned).count { $0.signal?.showsMark == true }
    }
    var shownPinned: ArraySlice<Row> { pinned.prefix(expanded ? pinned.count : Self.pinnedLimit) }
    var hasDisclosure: Bool { pinned.count > Self.pinnedLimit }
    var disclosureLabel: String {
        expanded ? "Show fewer signals" : "Show \(pinned.count - Self.pinnedLimit) more"
    }
    var scrollHeight: CGFloat {
        let headers = (brief.isEmpty ? 0 : Self.headerHeight) + (pinned.isEmpty ? 0 : Self.headerHeight)
        return min(headers + (brief + shownPinned).reduce(0) { $0 + $1.height }, 256)
    }
    var height: CGFloat { scrollHeight + (hasDisclosure ? Self.headerHeight : 0) }

    var targets: [IslandTarget] {
        (brief.isEmpty ? [] : [.dismissReturnBrief])
            + brief.flatMap(\.targets) + shownPinned.flatMap(\.targets)
            + (hasDisclosure ? [.signalsDisclosure] : [])
    }

    static func make(_ ui: IslandUI, store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> PinnedSignals {
        guard ui.approval.open == nil, ui.approval.waiting.isEmpty, let snapshot else { return .empty }
        let items = ui.returnBrief.rows(store: store, snapshot: snapshot)
        let titles = items.isEmpty ? [:] : SessionLabels.titles(store.ordered)

        func row(_ notice: StoredExternalNotice, inBrief: Bool = false) -> Row {
            let signal = Signal(notice, detailOpen: ui.expandedExternalDetails.contains(SignalReceipt(notice)))
            return Row(target: inBrief && signal.canOpen ? signal.openTarget : signal.receipt.toggle,
                       title: notice.notice.title, detail: notice.notice.detail, date: notice.receivedAt, signal: signal,
                       destinationUnavailable: ui.unavailableSignalDestination == signal.openTarget)
        }

        func session(_ id: String, detail: String, item: ReturnBriefRow) -> Row? {
            guard let session = store.sessions[id], let context = store.sessionContext(for: id) else { return nil }
            return Row(target: .returnBriefSession(id: id, context: context),
                       title: titles[id] ?? session.displayTitle ?? SessionLabels.placeholder,
                       detail: detail, date: ui.returnBrief.eventDate(for: item, store: store))
        }

        let brief = items.compactMap { item -> Row? in
            switch item {
            case .ask(let id): session(id, detail: "Needs input", item: item)
            case .completed(let id): session(id, detail: "Finished", item: item)
            case .failed(let id): session(id, detail: "Failed", item: item)
            case .signal(let notice): row(notice, inBrief: true)
            }
        }
        let keys = Set(brief.compactMap { $0.target.externalNoticeKey })
        let pinned = snapshot.notices.filter { !keys.contains(ExternalNoticeKey(source: $0.source, id: $0.id)) }
            .map { row($0) }
        return PinnedSignals(brief: brief, pinned: pinned, expanded: ui.signalsExpanded)
    }
}

struct PinnedSignalsView: View {
    let signals: PinnedSignals
    let ui: IslandUI
    let now: Date

    var body: some View {
        if signals.count > 0 {
            VStack(spacing: 0) {
                IslandList(ui: ui, height: signals.scrollHeight, scrollRegion: .externalSignals) {
                    VStack(spacing: 0) {
                        if !signals.brief.isEmpty {
                            HStack {
                                heading("While You Were Away")
                                Spacer(minLength: 8)
                                dismiss(.dismissReturnBrief, label: "Dismiss return briefing")
                                    .id(IslandTarget.dismissReturnBrief)
                            }
                            .padding(.horizontal, 10)
                            rows(signals.brief)
                        }
                        if !signals.pinned.isEmpty {
                            heading("Pinned Signals")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                            rows(signals.shownPinned)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                if signals.hasDisclosure {
                    HStack(spacing: 6) {
                        Text(signals.disclosureLabel)
                        Image(systemName: signals.expanded ? "chevron.up" : "chevron.down")
                            .accessibilityHidden(true)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30)
                    .frame(height: PinnedSignals.headerHeight)
                    .background(HoverFill(hot: ui.hovered == .signalsDisclosure))
                    .islandTarget(.signalsDisclosure)
                    .padding(.horizontal, 10)
                }
            }
            .overlay(alignment: .bottom) { Hairline(leading: 20, trailing: 20) }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .frame(height: PinnedSignals.headerHeight)
            .accessibilityAddTraits(.isHeader)
    }

    private func rows(_ rows: some RandomAccessCollection<PinnedSignals.Row>) -> some View {
        ForEach(Array(rows)) { row in
            let hot = ui.hovered.map { row.target.isSameRow(as: $0) } ?? false
            VStack(alignment: .leading, spacing: 0) {
                if let signal = row.signal {
                    signalHeader(row, signal)
                    if signal.detailOpen { signalDetail(row, signal) }
                } else {
                    sessionLabel(row)
                }
            }
            .padding(.horizontal, 10)
            .background(HoverFill(hot: hot))
            .overlay(alignment: .bottom) { Hairline(leading: 10, trailing: 10) }
            .id(row.target)
        }
    }

    private func signalHeader(_ row: PinnedSignals.Row, _ signal: PinnedSignals.Signal) -> some View {
        let togglesDetail = row.target == signal.receipt.toggle
        let disclosureIcon = signal.detailOpen ? "chevron.down" : "chevron.right"
        let disclosureLabel = signal.detailOpen ? "Hide signal details" : "Show signal details"
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "pin")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .frame(width: 12)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    title(row.title)
                    Text("\(signal.source) · \(signal.reason)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if signal.showsMark { NoticeMark() }
                age(row.date)
                if togglesDetail {
                    chevron(disclosureIcon).accessibilityHidden(true)
                }
            }
            .frame(height: PinnedSignals.pinHeight)
            .islandTarget(row.target)
            .accessibilityHint(togglesDetail ? disclosureLabel : "Open signal destination")
            .accessibilityValue(togglesDetail ? signal.disclosureAccessibilityValue : "")
            if !togglesDetail {
                chevron(disclosureIcon)
                    .accessibilityLabel(disclosureLabel)
                    .modifier(SignalControl(target: signal.receipt.toggle, hot: ui.hovered == signal.receipt.toggle))
                    .accessibilityValue(signal.disclosureAccessibilityValue)
                    .id(signal.receipt.toggle)
            }
        }
    }

    private func signalDetail(_ row: PinnedSignals.Row, _ signal: PinnedSignals.Signal) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !row.detail.isEmpty {
                Text(row.detail)
                    .foregroundStyle(Theme.text2)
                    .lineLimit(2, reservesSpace: true)
                    .accessibilityLabel(row.detail)
            }
            Text(row.destinationUnavailable ? "No matching session could be opened" : signal.destination)
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
                .truncationMode(.middle)
            Hairline(leading: 0, trailing: 0)
            HStack(spacing: 6) {
                if signal.canOpen, row.target != signal.openTarget {
                    signalAction(signal.openLabel, target: signal.openTarget, icon: "arrow.up.right")
                }
                signalAction("Dismiss", target: signal.receipt.dismiss)
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 20)
        .frame(height: row.detailHeight, alignment: .topLeading)
    }

    private func sessionLabel(_ row: PinnedSignals.Row) -> some View {
        HStack(spacing: 8) {
            title(row.title)
            Spacer(minLength: 4)
            Text(row.detail)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
                .fixedSize()
            age(row.date)
            chevron("arrow.up.right").accessibilityHidden(true)
        }
        .frame(height: PinnedSignals.sessionHeight)
        .islandTarget(row.target)
    }

    private func title(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.text1)
            .lineLimit(1)
    }

    @ViewBuilder private func age(_ date: Date?) -> some View {
        if let date {
            Text(HistoryRow.relative(date, now: now))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Theme.text3)
                .fixedSize()
        }
    }

    private func chevron(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .frame(width: 14)
    }

    private func signalAction(_ title: String, target: IslandTarget, icon: String? = nil) -> some View {
        HStack(spacing: 5) {
            Text(title)
            if let icon { chevron(icon).accessibilityHidden(true) }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(icon != nil || ui.hovered == target ? Theme.text1 : Theme.text2)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(HoverFill(hot: ui.hovered == target))
        .islandTarget(target)
        .id(target)
    }

    private func dismiss(_ target: IslandTarget, label: String) -> some View {
        Image(systemName: "xmark")
            .accessibilityLabel(label)
            .modifier(SignalControl(target: target, hot: ui.hovered == target))
    }
}

private struct SignalControl: ViewModifier {
    let target: IslandTarget
    let hot: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(hot ? Theme.text1 : Theme.text2)
            .frame(width: 24, height: 24)
            .background(HoverFill(hot: hot))
            .islandTarget(target)
    }
}
