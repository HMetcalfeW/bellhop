import SwiftUI

struct PinnedSignals {
    static let empty = PinnedSignals(brief: [], pinned: [], expanded: false)
    static let pinnedLimit = 3
    static let rowHeight: CGFloat = 34
    static let detailHeight: CGFloat = 18
    static let headerHeight: CGFloat = 26

    struct Row: Identifiable {
        let target: IslandTarget
        let title: String
        let detail: String
        let date: Date?
        var notice: StoredExternalNotice?
        var detailOpen = false

        var id: IslandTarget { target }
        var height: CGFloat {
            PinnedSignals.rowHeight + (detailOpen ? PinnedSignals.detailHeight : 0)
        }
    }

    var brief: [Row]
    var pinned: [Row]
    var expanded: Bool

    var count: Int { brief.count + pinned.count }
    var indicatorCount: Int {
        (brief + pinned).filter { row in
            guard let notice = row.notice else { return true }
            return notice.behavior?.showsNoticeMark == true
        }.count
    }
    var shownPinned: ArraySlice<Row> { pinned.prefix(expanded ? pinned.count : Self.pinnedLimit) }
    var hasDisclosure: Bool { pinned.count > Self.pinnedLimit }
    var scrollHeight: CGFloat {
        let headers = (brief.isEmpty ? 0 : Self.headerHeight) + (pinned.isEmpty ? 0 : Self.headerHeight)
        return min(headers + (brief + shownPinned).reduce(0) { $0 + $1.height }, 256)
    }
    var height: CGFloat { scrollHeight + (hasDisclosure ? Self.headerHeight : 0) }

    var targets: [IslandTarget] {
        (brief.isEmpty ? [] : [.dismissReturnBrief])
            + brief.map(\.target) + shownPinned.map(\.target)
            + (hasDisclosure ? [.signalsDisclosure] : [])
    }

    static func make(_ ui: IslandUI, store: SessionStore, snapshot: ExternalNoticeStore.ActiveSnapshot?) -> PinnedSignals {
        guard ui.approval.open == nil, ui.approval.waiting.isEmpty, let snapshot else { return .empty }
        let items = ui.returnBrief.rows(store: store, snapshot: snapshot)
        let titles = items.isEmpty ? [:] : SessionLabels.titles(store.ordered)

        func signal(_ notice: StoredExternalNotice, date: Date? = nil) -> Row {
            let source = notice.source
            let id = notice.id
            return Row(target: .externalNotice(.open(source: source, id: id), receivedOrder: notice.receivedOrder),
                       title: notice.notice.title, detail: notice.notice.detail,
                       date: date, notice: notice,
                       detailOpen: ui.isExternalDetailExpanded(source: source, id: id))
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
            case .signal(let notice): signal(notice, date: notice.receivedAt)
            }
        }
        let keys = Set(brief.compactMap { $0.target.externalNoticeKey })
        let pinned = snapshot.notices.filter { !keys.contains(ExternalNoticeKey(source: $0.source, id: $0.id)) }
            .map { signal($0) }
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
                    let hidden = signals.pinned.count - PinnedSignals.pinnedLimit
                    let more = hidden == 1 ? "1 more signal" : "\(hidden) more signals"
                    Label(signals.expanded ? "Show fewer signals" : more,
                          systemImage: signals.expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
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
                HStack(spacing: 8) {
                    rowLabel(row)
                    if let notice = row.notice {
                        if !row.detail.isEmpty {
                            let target = IslandTarget.externalNotice(.toggleDetail(source: notice.source, id: notice.id),
                                                                     receivedOrder: notice.receivedOrder)
                            Image(systemName: row.detailOpen ? "chevron.up" : "chevron.down")
                                .accessibilityLabel(row.detailOpen ? "Hide signal details" : "Show signal details")
                                .modifier(SignalControl(target: target, hot: ui.hovered == target))
                        }
                        dismiss(.externalNotice(.dismiss(source: notice.source, id: notice.id),
                                                receivedOrder: notice.receivedOrder), label: "Dismiss signal")
                    }
                }
                .frame(height: PinnedSignals.rowHeight)
                if row.detailOpen {
                    Text(row.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                        .frame(height: PinnedSignals.detailHeight, alignment: .top)
                        .padding(.leading, 14)
                }
            }
            .padding(.horizontal, 10)
            .background(HoverFill(hot: hot))
            .id(row.target)
        }
    }

    private func rowLabel(_ row: PinnedSignals.Row) -> some View {
        HStack(spacing: 8) {
            NoticeMark().accessibilityHidden(true)
            if let notice = row.notice {
                Text(notice.source == "doorman" ? "Doorman" : notice.source)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .frame(maxWidth: 86, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            }
            Text(row.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text1)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 4)
            if row.notice == nil {
                Text(row.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(2)
            }
            if let date = row.date {
                Text(HistoryRow.relative(date, now: now))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.text3)
                    .fixedSize()
            }
            if row.notice == nil {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.text3)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: PinnedSignals.rowHeight)
        .islandTarget(row.target)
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
