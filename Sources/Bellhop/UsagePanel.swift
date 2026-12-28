import BellhopSupport
import SwiftUI

enum UsageStripReading: Equatable {
    case quota(LimitWindow), waiting(UsageSource), reset, stale(String), limit(age: String, isStale: Bool)

    init(_ summary: UsageSummary, source: UsageSource, now: Date) {
        if let report = summary.limitReportedAt {
            self = .limit(age: UsageLabel.ageSince(report, now: now), isStale: summary.status == .stale)
        } else if let window = summary.tightestWindow { self = .quota(window) }
        else if summary.status == .stale { self = .stale(UsageLabel.detail(summary, now: now, compact: true)) }
        else if summary.status == .reset { self = .reset }
        else { self = .waiting(source) }
    }

    var status: String {
        switch self {
        case let .quota(window): usageWindowName(window)
        case .waiting: "Waiting for usage"
        case .reset: "Window reset"
        case let .stale(status): status
        case let .limit(age, isStale): isStale ? "Past limit · \(age)" : "Rate limit reported"
        }
    }

    var compactStatus: String {
        switch self {
        case .waiting: "Waiting"
        case .limit(_, false): "Rate limit"
        default: status
        }
    }

    var accessibilityValue: String {
        switch self {
        case let .quota(window):
            let duration = window.minutes == nil ? "Window length unknown" : usageWindowName(window)
            return "\(UsageLabel.spokenPercent(window)) remaining. \(duration)."
        case let .waiting(source):
            return "\(UsageLabel.waitingTitle). \(UsageLabel.waitingDetail(for: source))."
        case let .limit(age, isStale):
            return "\(UsageLabel.rateLimitTitle(isStale: isStale)), \(age)."
        case .reset, .stale:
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
    var concern: MacUsageConcern?
    var macHighlighted = false
    @Environment(\.islandGradientActive) private var gradientActive

    static func height(lines: Int, opensUsage: Bool = false) -> CGFloat { lines == 0 && !opensUsage ? 0 : height }

    static func windows(_ summary: UsageSummary, now: Date) -> [UsageLabel.Window] {
        summary.windows.prefix(2).map { UsageLabel.window($0, now: now) }
    }

    static func showsPlan(_ usage: TaskUsage, now: Date) -> Bool {
        usage.showClaudeCost || !UsagePanel.providers(usage, now: now).isEmpty
    }

    static func accessibilityLabel(_ details: [UsageProviderDetail], now: Date, hasCosts: Bool = false) -> String {
        let providers = details.map { detail in
            let value = detail.summary.map { UsageStripReading($0, source: detail.source, now: now).accessibilityValue }
                ?? "\(UsagePanelLabel.enablement(detail.enablement))."
            return "\(detail.source.name). \(value)"
        }
        let costs = hasCosts ? ["Claude Code estimated API cost."] : []
        return (["Plan Usage."] + providers + costs).joined(separator: " ")
    }

    static func macAccessibilityLabel(_ concern: MacUsageConcern?) -> String {
        concern.map { "This Mac. \($0.accessibilityLabel)" } ?? "This Mac"
    }

    var body: some View {
        if opensUsage {
            let details = UsagePanel.providers(usage, now: now)
            let showsPlan = !details.isEmpty || usage.showClaudeCost
            HStack(spacing: 8) {
                if showsPlan {
                    plan(details)
                        .islandTarget(.openUsage)
                        .accessibilityLabel(Self.accessibilityLabel(details, now: now, hasCosts: usage.showClaudeCost))
                        .accessibilityHint("Opens Plan Usage")
                }
                mac(compact: showsPlan)
            }
            .padding(.horizontal, Self.horizontalInset)
            .frame(height: Self.height)
        } else {
            let details = usage.stripLines(now: now).map { usage.providerDetail(for: $0, now: now) }
            if !details.isEmpty {
                passiveSummary(details)
                    .padding(.horizontal, Self.horizontalInset)
                    .frame(height: Self.height)
            }
        }
    }

    private func plan(_ details: [UsageProviderDetail]) -> some View {
        let hasQuota = details.contains { $0.summary?.tightestWindow != nil && $0.summary?.limitReportedAt == nil }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Plan Usage")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text1)
                if hasQuota {
                    Text("Remaining")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.text2)
                }
            }
            .fixedSize()
            if details.isEmpty {
                Text("Estimated API cost")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
                Spacer(minLength: 0)
            } else {
                providers(details, compact: true)
            }
            chevron
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background { backing(hot: highlighted) }
    }

    private func mac(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.text2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("This Mac")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.text1)
                if let concern {
                    Text(concern.title)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.text2)
                        .minimumScaleFactor(0.85)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            chevron
        }
        .padding(.horizontal, 9)
        .frame(width: compact ? 140 : nil, height: 38)
        .background { backing(hot: macHighlighted) }
        .islandTarget(.openMacResources)
        .accessibilityLabel(Self.macAccessibilityLabel(concern))
    }

    private func passiveSummary(_ details: [UsageProviderDetail]) -> some View {
        HStack(spacing: 12) {
            Text(details.allSatisfy { $0.summary?.status == .missing } ? "Usage" : "Remaining")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text2)
                .fixedSize()
            providers(details)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background { backing(hot: false) }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.text2)
            .accessibilityHidden(true)
    }

    private func backing(hot: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return shape.fill(gradientActive ? Theme.islandGradientUsageBacking : Theme.fillRaised)
            .overlay { HoverFill(hot: hot, radius: 10) }
            .overlay { shape.strokeBorder(Theme.hairline) }
    }

    private func providers(_ details: [UsageProviderDetail], compact: Bool = false) -> some View {
        // Fit the whole row so a longer provider can use space left by its neighbors.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(details, id: \.source) { detail in
                    UsageStripItem(detail: detail, now: now, stacked: false).fixedSize()
                    Spacer(minLength: detail.source == details.last?.source ? 0 : 12)
                }
            }
            HStack(spacing: compact ? 8 : 12) {
                ForEach(details, id: \.source) { detail in
                    UsageStripItem(detail: detail, now: now, stacked: true, compact: compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageStripItem: View {
    let detail: UsageProviderDetail
    let now: Date
    let stacked: Bool
    var compact = false
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        if let summary = detail.summary {
            let reading = UsageStripReading(summary, source: detail.source, now: now)
            let resets = UsagePanelLabel.resetHelp(detail, now: now, locale: locale, timeZone: timeZone)
            if let resets {
                item(reading).help(resets)
            } else {
                item(reading)
            }
        } else {
            VStack(alignment: .leading, spacing: 1) {
                name
                Text(UsagePanelLabel.enablement(detail.enablement, compact: true))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text2)
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(detail.source.name)
            .accessibilityValue(UsagePanelLabel.enablement(detail.enablement))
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
            Text(compact ? reading.compactStatus : reading.status).foregroundStyle(Theme.text2)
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

private struct UsageViewportHeightKey: EnvironmentKey { static let defaultValue = CGFloat.infinity }

extension EnvironmentValues {
    var usageViewportHeight: CGFloat {
        get { self[UsageViewportHeightKey.self] }
        set { self[UsageViewportHeightKey.self] = newValue }
    }
}

struct UsagePanel: View {
    let usage: TaskUsage
    let now: Date
    var sessions: [AgentSession] = []
    var costDetailsExpanded = false
    var costDetailsHighlighted = false
    var resourceSnapshot: MacResourceReading?
    var makeResourceSample: MacResourceMonitor.Factory?
    var storage: StorageWatchContent? = .off
    var storageExpanded = false
    var storageSort: StorageSort = .size
    var storageSubfolderLimit = StorageWatchContent.subfolderBatchSize
    var storageChoosing = false
    var storageConcern: MacUsageConcern?
    var storageEvidence: StorageTarget?
    var resourceDetailsExpanded = false
    var concern: MacUsageConcern?
    var highlighted: IslandTarget?
    var storageCheckFinished: (() -> Void)?
    var showsMacResources = false
    @Environment(\.usageViewportHeight) private var viewportHeight

    static func providers(_ usage: TaskUsage, now: Date) -> [UsageProviderDetail] {
        UsageSource.allCases.map { usage.providerDetail(for: $0, now: now) }.filter { $0.enablement != .off }
    }

    var body: some View {
        Group {
            if showsMacResources { mac } else { plan }
        }
        .padding(.horizontal, UsageStrip.horizontalInset + 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var mac: some View {
        let storageFirst = storageConcern?.opensStorage == true
        let compact = viewportHeight < 248 && !storageExpanded && !storageFirst
        return MacResourcesView(fixture: resourceSnapshot, makeSample: makeResourceSample,
                                storage: storage.map {
                                    StorageWatchView(content: $0, expanded: storageExpanded, sort: storageSort,
                                                     subfolderLimit: storageSubfolderLimit,
                                                     choosing: storageChoosing, evidence: storageEvidence,
                                                     concern: storageConcern, highlighted: highlighted)
                                }, storageFirst: storageFirst,
                                concern: storageConcern == nil ? concern : nil, detailsExpanded: resourceDetailsExpanded,
                                hasDetailsControl: storage != nil, highlighted: highlighted, compact: compact)
            .onChange(of: storage) { _, current in
                if current?.scanning == false { storageCheckFinished?() }
            }
    }

    private var plan: some View {
        let providers = Self.providers(usage, now: now)
        let quotaHeading = UsagePanelLabel.quotaHeading(providers, now: now) ?? "Provider quotas"
        return VStack(alignment: .leading, spacing: 0) {
            if !providers.isEmpty {
                Text(quotaHeading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 12)
                ForEach(providers, id: \.source) { detail in
                    let followsHeading = detail.source == providers.first?.source
                    UsageProviderRow(detail: detail, now: now, account: usage.accountDetails(for: detail.source, now: now))
                        .padding(.top, followsHeading ? 8 : 12)
                        .padding(.bottom, 12)
                    Hairline(leading: 0, trailing: 0)
                }
            }
            if let costs = usage.sessionCostSummary(for: sessions) {
                SessionCostsSection(costs: costs, now: now, expanded: costDetailsExpanded, highlighted: costDetailsHighlighted)
                Hairline(leading: 0, trailing: 0)
            } else if usage.showClaudeCost {
                Text("Estimated API cost unavailable")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text1)
                    .padding(.vertical, 12)
                Hairline(leading: 0, trailing: 0)
            }
            Text(UsagePanelLabel.settingsHelp(showsProviderRows: !providers.isEmpty || usage.showClaudeCost))
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                .padding(.vertical, 10)
        }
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
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var allowances: some View {
        if let reading = detail.reading {
            VStack(alignment: .leading, spacing: 6) {
                if detail.summary?.reportedLimit == true {
                    let age = UsageLabel.ageSince(reading.seenAt, now: now)
                    note("Previous allowance · read \(age)")
                }
                windows(reading.windows)
            }
        } else if detail.summary?.reportedLimit == true {
            note("No allowance windows reported")
        } else if detail.summary?.status == .missing {
            note(UsageLabel.waitingDetail(for: detail.source))
        }
    }

    @ViewBuilder private func windows(_ windows: [LimitWindow]) -> some View {
        if windows.count == 1, let window = windows.first {
            cell(window)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 16, alignment: .topLeading)],
                      alignment: .leading, spacing: 10) {
                ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                    cell(window)
                }
            }
        }
    }

    private var status: String {
        guard let summary = detail.summary else { return UsagePanelLabel.enablement(detail.enablement) }
        guard summary.status != .missing else { return UsageLabel.waitingTitle }
        if let report = summary.limitReportedAt {
            let title = UsageLabel.rateLimitTitle(isStale: summary.status == .stale)
            return "\(title)\n\(UsageLabel.ageSince(report, now: now))"
        }
        return UsageLabel.detail(summary, now: now, compact: true)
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
    static func enablement(_ state: UsageProviderDetail.Enablement, compact: Bool = false) -> String {
        switch state {
        case .on: "Usage on"
        case .off: "Usage off"
        case .checking: compact ? "Checking…" : "Status line not checked"
        case .customStatusLine: compact ? "Custom setup" : "Uses a custom status line"
        case .unavailable: compact ? "Unavailable" : "Usage unavailable"
        }
    }

    static func quotaHeading(_ providers: [UsageProviderDetail], now: Date) -> String? {
        let showsPercent = providers.contains { detail in
            detail.reading?.windows.contains { detail.state(of: $0, now: now) != .reset } == true
        }
        return showsPercent ? "Quota remaining" : nil
    }

    static func settingsHelp(showsProviderRows: Bool) -> String {
        let page = SystemRows.usageTitle
        if showsProviderRows { return "Manage provider usage and costs in Settings → \(page)." }
        return "Turn on provider usage in Settings → \(page)."
    }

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
