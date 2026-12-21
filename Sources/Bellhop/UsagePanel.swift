import BellhopSupport
import SwiftUI

enum UsageStripReading: Equatable {
    case quota(LimitWindow), waiting, reset, stale(String), limit

    init(_ summary: UsageSummary, now: Date) {
        if let window = summary.tightestWindow { self = .quota(window) }
        else if summary.status == .stale { self = .stale(UsageLabel.detail(summary, now: now, compact: true)) }
        else if summary.reportedLimit { self = .limit }
        else if summary.status == .reset { self = .reset }
        else { self = .waiting }
    }

    var status: String {
        switch self {
        case let .quota(window): usageWindowName(window)
        case .waiting: "Waiting for usage"
        case .reset: "Window reset"
        case let .stale(status): status
        case .limit: "Rate limit reported"
        }
    }

    var accessibilityValue: String {
        switch self {
        case let .quota(window):
            let duration = window.minutes == nil ? "Window length unknown" : usageWindowName(window)
            return "\(UsageLabel.spokenPercent(window)) remaining. \(duration)."
        case .waiting:
            return "\(UsageLabel.waitingLine.text). \(UsageLabel.waitingLine.detail)."
        case .reset, .stale, .limit:
            return status
        }
    }
}

struct UsageStrip: View {
    static let height: CGFloat = 46
    static let horizontalInset: CGFloat = 14
    let usage: TaskUsage
    let now: Date
    var opensUsage = false
    var highlighted = false
    @Environment(\.islandGradientActive) private var gradientActive

    static func height(lines: Int, hasCostEntry: Bool = false) -> CGFloat { lines == 0 && !hasCostEntry ? 0 : height }

    static func windows(_ summary: UsageSummary, now: Date) -> [UsageLabel.Window] {
        summary.windows.prefix(2).map { UsageLabel.window($0, now: now) }
    }

    var body: some View {
        let sources = usage.stripLines(now: now)
        let height = Self.height(lines: sources.count, hasCostEntry: opensUsage && usage.showClaudeCost)
        if height > 0 {
            Group {
                if opensUsage {
                    strip(sources)
                        .islandTarget(.openUsage)
                        .accessibilityHint("Opens Usage")
                } else {
                    strip(sources)
                }
            }
            .padding(.horizontal, Self.horizontalInset)
            .frame(height: height)
        }
    }

    private func strip(_ sources: [UsageSource]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 12) {
            Text(sources.isEmpty ? "Usage" : "Remaining")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text2)
                .fixedSize()
            if sources.isEmpty { Spacer(minLength: 0) } else { providers(sources) }
            if opensUsage {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(HoverFill(hot: highlighted && opensUsage, radius: 10))
        .background { shape.fill(gradientActive ? Theme.islandGradientUsageBacking : Theme.fillRaised) }
        .overlay { shape.strokeBorder(Theme.hairline) }
    }

    private func providers(_ sources: [UsageSource]) -> some View {
        // Fit the whole row so a longer provider can use space left by its neighbors.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(sources, id: \.self) { source in
                    provider(source, stacked: false).fixedSize()
                    Spacer(minLength: source == sources.last ? 0 : 12)
                }
            }
            HStack(spacing: 12) {
                ForEach(sources, id: \.self) { source in
                    provider(source, stacked: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func provider(_ source: UsageSource, stacked: Bool) -> some View {
        UsageStripItem(detail: usage.providerDetail(for: source, now: now), now: now, stacked: stacked)
    }
}

private struct UsageStripItem: View {
    let detail: UsageProviderDetail
    let now: Date
    let stacked: Bool
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        if let summary = detail.summary {
            let reading = UsageStripReading(summary, now: now)
            let resets = UsagePanelLabel.resetHelp(detail, now: now, locale: locale, timeZone: timeZone)
            if let resets {
                item(reading).help(resets)
            } else {
                item(reading)
            }
        }
    }

    private func item(_ reading: UsageStripReading) -> some View {
        HStack(spacing: 6) {
            if case let .quota(window) = reading {
                UsageRing(fraction: window.remainingPercent / 100)
            }
            if stacked {
                VStack(alignment: .leading, spacing: 1) {
                    name
                    value(reading)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    name
                    value(reading)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.source.name)
        .accessibilityValue(reading.accessibilityValue)
    }

    private var name: some View {
        Text(detail.source.name).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text1)
    }

    private func value(_ reading: UsageStripReading) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if case let .quota(window) = reading {
                Text(UsageLabel.percent(window)).fontWeight(.semibold).monospacedDigit().foregroundStyle(Theme.text1)
                    .fixedSize()
            }
            Text(reading.status).foregroundStyle(Theme.text2)
        }
        .font(.system(size: 11))
    }
}

struct UsageRing: View {
    let fraction: Double
    @Environment(\.contrastIncreased) private var contrastIncreased

    var body: some View {
        Circle().strokeBorder(Theme.text3.color(increased: contrastIncreased), lineWidth: 1.5)
            .overlay {
                if fraction > 0 {
                    Circle().inset(by: 0.75).trim(from: 0, to: fraction)
                        .stroke(Theme.text1, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

struct UsagePanel: View {
    let usage: TaskUsage
    let now: Date
    var sessions: [AgentSession] = []
    var costDetailsExpanded = false
    var costDetailsHighlighted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(UsageSource.allCases, id: \.self) { source in
                UsageProviderRow(detail: usage.providerDetail(for: source, now: now), now: now,
                                 account: usage.accountDetails(for: source, now: now))
                Hairline(leading: 0, trailing: 0)
            }
            if let costs = usage.sessionCostSummary(for: sessions) {
                SessionCostsSection(costs: costs, now: now, expanded: costDetailsExpanded, highlighted: costDetailsHighlighted)
                Hairline(leading: 0, trailing: 0)
            }
            Text("Manage under Usage & Costs in Settings")
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                .padding(.vertical, 10)
        }
        .padding(.horizontal, UsageStrip.horizontalInset + 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SessionCostsSection: View {
    let costs: SessionCostSummary
    let now: Date
    let expanded: Bool
    let highlighted: Bool
    @Environment(\.islandGradientActive) private var gradientActive

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if costs.contributions.isEmpty {
                card
                    .accessibilityElement(children: .combine)
            } else {
                card
                    .islandTarget(.usageCostDetails)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityHint(expanded ? "Hides contributing sessions" : "Shows contributing sessions")
                    .id(IslandTarget.usageCostDetails)
                if expanded {
                    ForEach(costs.contributions) { contribution in
                        contributionRow(contribution)
                    }
                }
            }
            Text("Claude Code uses API rates for this estimate. Your bill depends on your billing plan.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
        }
        .padding(.vertical, 12)
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Estimated API cost")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                Text(costs.coverageLabel)
                Text("Claude Code status line · USD")
                if let oldest = costs.oldestReading {
                    Text("Oldest estimate · \(UsageLabel.readAge(oldest, now: now))")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            Spacer(minLength: 0)
            if let subtotal = costs.subtotal {
                let label = subtotal.isSubCent ? subtotal.display : "≈\(subtotal.display)"
                Text(label)
                    .font(.system(size: 20, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.text1)
                    .accessibilityLabel(subtotal.spoken)
            } else if let label = costs.unavailableSubtotalLabel {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
            }
            if !costs.contributions.isEmpty {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .accessibilityHidden(true)
            }
        }
        .padding(10)
        .background(HoverFill(hot: highlighted, radius: 10))
        .background { shape.fill(gradientActive ? Theme.islandGradientUsageBacking : Theme.fillRaised) }
        .overlay { shape.strokeBorder(Theme.hairline) }
    }

    private func contributionRow(_ contribution: SessionCostSummary.Contribution) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(contribution.title)
                    .lineLimit(2)
                    .foregroundStyle(Theme.text1)
                Text(UsageLabel.readAge(contribution.estimate.seenAt, now: now))
                    .foregroundStyle(Theme.text2)
            }
            Spacer(minLength: 0)
            Text(contribution.estimate.amount.display)
                .monospacedDigit()
                .foregroundStyle(Theme.text1)
                .accessibilityLabel(contribution.estimate.amount.spoken)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }
}

private struct UsageProviderRow: View {
    let detail: UsageProviderDetail
    let now: Date
    let account: UsageAccountDetails?
    private let iconSize: CGFloat = 26
    private let iconSpacing: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    provider.frame(width: 148, alignment: .leading)
                    allowances
                }
                VStack(alignment: .leading, spacing: 9) {
                    provider
                    allowances
                }
            }
            if let account {
                let label = UsagePanelLabel.account(account, quotaSeenAt: detail.reading?.seenAt, now: now)
                Text(label.display)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(label.accessibility)
                    .padding(.leading, iconSize + iconSpacing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private var provider: some View {
        HStack(alignment: .top, spacing: iconSpacing) {
            HarnessIcon(agent: detail.source.rawValue, size: iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(detail.source.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .accessibilityAddTraits(.isHeader)
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                if detail.summary?.reportedLimit == true, let reading = detail.reading {
                    Text(UsageLabel.readAge(reading.seenAt, now: now))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var allowances: some View {
        if let reading = detail.reading {
            if reading.windows.count == 1, let window = reading.windows.first {
                cell(window)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 16, alignment: .topLeading)],
                          alignment: .leading, spacing: 10) {
                    ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, window in
                        cell(window)
                    }
                }
            }
        } else if detail.enablement == .on, detail.source == .agy {
            note(UsageLabel.waitingLine.detail)
        } else if detail.enablement == .off, detail.source == .agy {
            note("Antigravity CLI hooks are required to show usage.")
        } else if detail.summary?.reportedLimit == true {
            note("No allowance windows reported")
        }
    }

    private var status: String {
        switch detail.enablement {
        case .on:
            guard let summary = detail.summary else { return "No reading yet" }
            if summary.reportedLimit { return summary.status == .stale ? "Past rate limit report" : "Rate limit reported" }
            return UsageLabel.detail(summary, now: now, compact: true)
        case .off: return "Usage off"
        case .checking: return "Status line not checked"
        case .customStatusLine: return "Uses a custom status line"
        case .unavailable: return "Usage unavailable"
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func cell(_ window: LimitWindow) -> some View {
        UsageWindowCell(window: window, state: detail.state(of: window, now: now))
    }
}

private struct UsageWindowCell: View {
    let window: LimitWindow
    let state: UsageProviderDetail.WindowState
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(remaining)
                    .font(.system(size: state == .current ? 16 : 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text1)
                Text(usageWindowName(window))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
            }
            if state == .current {
                Capsule().fill(Theme.hairline)
                    .overlay(alignment: .leading) {
                        GeometryReader { geometry in
                            Capsule().fill(Theme.text1)
                                .frame(width: geometry.size.width * window.remainingPercent / 100)
                        }
                    }
                    .frame(height: 3)
                    .accessibilityHidden(true)
            }
            Text(reset)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.minutes == nil ? "Window length unknown" : usageWindowName(window))
        .accessibilityValue("\(spokenRemaining). \(reset)")
    }

    private var remaining: String {
        switch state {
        case .current: UsageLabel.percent(window)
        case .previous: "Last reading \(UsageLabel.percent(window))"
        case .reset: "Window reset"
        }
    }

    private var reset: String {
        UsagePanelLabel.reset(window.resetsAt, state: state, locale: locale, timeZone: timeZone)
    }

    private var spokenRemaining: String {
        switch state {
        case .current: "\(UsageLabel.spokenPercent(window)) remaining"
        case .previous: "Last reading \(UsageLabel.spokenPercent(window)) remaining"
        case .reset: remaining
        }
    }
}

enum UsagePanelLabel {
    struct Account {
        let display: String
        let accessibility: String
    }

    static func account(_ details: UsageAccountDetails, quotaSeenAt: Date?, now: Date) -> Account {
        let credits = details.creditBalance.map { $0 == "1" ? "1 credit" : "\($0) credits" }
        let sharesQuotaAge = quotaSeenAt.map { abs(details.seenAt.timeIntervalSince($0)) < 5 * 60 } ?? false
        let age = sharesQuotaAge ? nil : UsageLabel.readAge(details.seenAt, now: now)
        let display = [details.plan, credits, age].compactMap { $0 }.joined(separator: " · ")
        let accessibility = [details.plan.map { "Plan, \($0)." }, credits.map { "Credit balance, \($0)." },
                             age.map { "Details \($0.lowercased())." }].compactMap { $0 }.joined(separator: " ")
        return Account(display: display, accessibility: accessibility)
    }

    static func resetHelp(_ detail: UsageProviderDetail, now: Date, locale: Locale, timeZone: TimeZone) -> String? {
        guard let windows = detail.reading?.windows, !windows.isEmpty else { return nil }
        return windows.map { window in
            let date = reset(window.resetsAt, state: detail.state(of: window, now: now), locale: locale, timeZone: timeZone)
            return "\(usageWindowName(window)) · \(date)"
        }.joined(separator: "\n")
    }

    static func reset(_ date: Date?, state: UsageProviderDetail.WindowState, locale: Locale, timeZone: TimeZone) -> String {
        guard let date else { return "Reset time unknown" }
        var style = Date.FormatStyle.dateTime.year().month(.abbreviated).day().hour().minute().locale(locale)
        style.timeZone = timeZone
        let label: String = switch state {
        case .current: "Resets"
        case .previous: "Reported reset"
        case .reset: "Reset"
        }
        return "\(label) \(date.formatted(style))"
    }
}

private func usageWindowName(_ window: LimitWindow) -> String {
    guard let minutes = window.minutes else { return "Unknown window" }
    return minutes == 10_080 ? "Weekly" : UsageLabel.durationLabel(minutes)
}
