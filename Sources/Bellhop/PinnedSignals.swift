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
    static let empty = PinnedSignals(pinned: [], expanded: false)
    static let pinnedLimit = 3
    static let pinHeight: CGFloat = 46
    static let headerHeight: CGFloat = 26

    struct Row: Identifiable {
        let title: String
        let detail: String
        let date: Date?
        let signal: Signal
        let destinationUnavailable: Bool

        var target: IslandTarget { signal.receipt.toggle }
        var id: IslandTarget { target }
        var targets: [IslandTarget] {
            var actions = [target]
            if signal.detailOpen {
                if signal.canOpen { actions.append(signal.openTarget) }
                actions.append(signal.receipt.dismiss)
            }
            return actions
        }
        var height: CGFloat {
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

    var pinned: [Row]
    var expanded: Bool

    var count: Int { pinned.count }
    var indicatorCount: Int { pinned.count { $0.signal.showsMark } }
    var shownPinned: ArraySlice<Row> { pinned.prefix(expanded ? pinned.count : Self.pinnedLimit) }
    var hasDisclosure: Bool { pinned.count > Self.pinnedLimit }
    var disclosureLabel: String {
        expanded ? "Show fewer signals" : "Show \(pinned.count - Self.pinnedLimit) more"
    }
    var scrollHeight: CGFloat {
        pinned.isEmpty ? Self.pinHeight : min(shownPinned.reduce(0) { $0 + $1.height }, 256)
    }
    var height: CGFloat { scrollHeight + (hasDisclosure ? Self.headerHeight : 0) }

    var targets: [IslandTarget] {
        shownPinned.flatMap(\.targets) + (hasDisclosure ? [.signalsDisclosure] : [])
    }

    static func make(_ ui: IslandUI, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> PinnedSignals {
        guard ui.approval.open == nil, ui.approval.waiting.isEmpty, ui.permissionReview == nil,
              let snapshot else { return .empty }
        let pinned = snapshot.notices.map { notice in
            let signal = Signal(notice, detailOpen: ui.expandedExternalDetails.contains(SignalReceipt(notice)))
            return Row(title: notice.notice.title, detail: notice.notice.detail, date: notice.receivedAt, signal: signal,
                       destinationUnavailable: ui.unavailableSignalDestination == signal.openTarget)
        }
        return PinnedSignals(pinned: pinned, expanded: ui.signalsExpanded)
    }
}

struct PinnedSignalsView: View {
    let signals: PinnedSignals
    let ui: IslandUI
    let now: Date
    let height: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if signals.count > 0 {
                IslandList(ui: ui, height: max(0, height - (signals.hasDisclosure ? PinnedSignals.headerHeight : 0)),
                           scrollRegion: .externalSignals) {
                    VStack(spacing: 0) { rows(signals.shownPinned) }.padding(.horizontal, 10)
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
                    .frame(height: min(height, PinnedSignals.headerHeight))
                    .background(HoverFill(hot: ui.hovered == .signalsDisclosure))
                    .islandTarget(.signalsDisclosure)
                    .padding(.horizontal, 10)
                }
            } else {
                Text("No pinned signals")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .frame(height: height)
            }
        }
    }

    private func rows(_ rows: ArraySlice<PinnedSignals.Row>) -> some View {
        ForEach(rows) { row in
            let hot = ui.hovered.map { row.target.isSameRow(as: $0) } ?? false
            VStack(alignment: .leading, spacing: 0) {
                signalHeader(row, row.signal)
                if row.signal.detailOpen { signalDetail(row, row.signal) }
            }
            .padding(.horizontal, 10)
            .background(HoverFill(hot: hot))
            .overlay(alignment: .bottom) { Hairline(leading: 10, trailing: 10) }
            .id(row.target)
        }
    }

    private func signalHeader(_ row: PinnedSignals.Row, _ signal: PinnedSignals.Signal) -> some View {
        let disclosureIcon = signal.detailOpen ? "chevron.down" : "chevron.right"
        let disclosureLabel = signal.detailOpen ? "Hide signal details" : "Show signal details"
        return HStack(spacing: 8) {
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
            chevron(disclosureIcon).accessibilityHidden(true)
        }
        .frame(height: PinnedSignals.pinHeight)
        .islandTarget(row.target)
        .accessibilityHint(disclosureLabel)
        .accessibilityValue(signal.disclosureAccessibilityValue)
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
                if signal.canOpen {
                    signalAction(signal.openLabel, target: signal.openTarget, icon: "arrow.up.right")
                }
                signalAction("Dismiss", target: signal.receipt.dismiss)
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 20)
        .frame(height: row.detailHeight, alignment: .topLeading)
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
}
