import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

@Suite struct UsagePanelTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ minutes: Int?, used: Double, resetsIn seconds: Double? = nil) throws -> LimitWindow {
        try #require(LimitWindow(minutes: minutes, used: used, reset: seconds.map { now.timeIntervalSince1970 + $0 }))
    }

    private func testUsage(claude: TaskUsage.ClaudeStatus? = .installed, codex: Bool = true,
                           agy: TaskUsage.ClaudeStatus? = .installed) -> TaskUsage {
        TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: claude, agyStatus: agy, showCodex: codex)
    }

    @Test func providersRetainTheirOwnWindowsAndResetTimes() throws {
        let usage = testUsage()
        let claude = try window(300, used: 78, resetsIn: 1800)
        let codex = try window(300, used: 36, resetsIn: 7200)
        let weekly = try window(10_080, used: 26, resetsIn: 86_400)
        let unknown = try window(nil, used: 12)
        let readings: [(UsageSource, [LimitWindow])] = [(.claude, [claude, weekly, unknown]), (.codex, [codex, weekly]), (.agy, [weekly])]
        for (source, windows) in readings {
            usage.record(UsageReading(windows: windows, seenAt: now), for: source)
            let detail = usage.providerDetail(for: source, now: now)
            #expect(detail.enablement == .on)
            #expect(detail.reading?.windows == windows)
            #expect(detail.reading?.seenAt == now)
            #expect(windows.allSatisfy { detail.state(of: $0, now: now) == .current })
        }
        #expect(usage.stripLines(now: now) == [.claude, .codex, .agy])
        #expect(usage.summary(for: .claude, now: now).tightestWindow?.resetsAt == claude.resetsAt)
        #expect(usage.summary(for: .codex, now: now).tightestWindow?.resetsAt == codex.resetsAt)
        #expect(UsageStripReading(usage.summary(for: .agy, now: now), source: .agy, now: now).accessibilityValue == "74% remaining. Weekly.")
    }

    @Test func footerResetHelpShowsOnlyTheProvidersOwnReportedWindows() throws {
        let usage = testUsage()
        let claude = try window(300, used: 78, resetsIn: 1800)
        let codex = try window(300, used: 36, resetsIn: 7200)
        let unknown = try window(nil, used: 12)
        let weekly = try window(10_080, used: 26, resetsIn: 86_400)
        let locale = Locale(identifier: "en_US")
        let timeZone = try #require(TimeZone(identifier: "America/New_York"))
        func help(_ source: UsageSource, at date: Date? = nil) -> String? {
            let time = date ?? now
            return UsagePanelLabel.resetHelp(usage.providerDetail(for: source, now: time), now: time,
                                             locale: locale, timeZone: timeZone)
        }

        #expect(help(.agy) == nil)
        usage.record(UsageReading(windows: [claude, unknown], seenAt: now), for: .claude)
        usage.record(UsageReading(windows: [codex], seenAt: now), for: .codex)
        usage.record(UsageReading(windows: [weekly], seenAt: now), for: .agy)
        let claudeHelp = try #require(help(.claude))
        let codexHelp = try #require(help(.codex))
        let agyHelp = try #require(help(.agy))
        #expect(claudeHelp.contains("3:30") && !claudeHelp.contains("5:00"))
        #expect(claudeHelp.contains("Unknown window · Reset time unknown"))
        #expect(codexHelp.contains("5:00") && !codexHelp.contains("3:30"))
        #expect(agyHelp.hasPrefix("Weekly · Resets Jan 16, 2027") && !agyHelp.contains("5h"))
        #expect(help(.agy, at: now.addingTimeInterval(3600))?.hasPrefix("Weekly · Reported reset") == true)
        #expect(help(.agy, at: now.addingTimeInterval(86_400))?.hasPrefix("Weekly · Reset Jan 16") == true)
        usage.showCodex = false
        #expect(help(.codex) == nil)
    }

    @Test func tightestWindowUsesRemainingCapacityAndStableTies() throws {
        let short = try window(300, used: 40, resetsIn: 1800)
        let tied = try window(300, used: 40, resetsIn: 600)
        let unknownReset = try window(300, used: 40)
        let unknownDuration = try window(nil, used: 40, resetsIn: 300)
        let tight = try window(10_080, used: 79, resetsIn: 7200)
        func preferred(_ windows: [LimitWindow]) -> LimitWindow? {
            UsageSummary(reading: UsageReading(windows: windows, seenAt: now), failure: nil, now: now).tightestWindow
        }
        #expect(preferred([tied, tight]) == tight)
        #expect(preferred([short, tied, unknownReset, unknownDuration]) == tied)
        #expect(preferred([unknownDuration, unknownReset, tied, short]) == tied)
        #expect(preferred([unknownDuration, unknownReset]) == unknownReset)
    }

    @Test func exhaustedAndSubPercentReadingsRemainDistinct() throws {
        let low = UsageStripReading.quota(try window(nil, used: 99.5))
        let spent = UsageStripReading.quota(try window(300, used: 101))
        #expect(low.accessibilityValue == "Less than 1% remaining. Window length unknown.")
        #expect(spent.accessibilityValue == "0% remaining. 5h.")
    }

    @Test func resetLabelsUseLocalClockTimeAndKeepAnUnknownResetExplicit() throws {
        let east = try #require(TimeZone(identifier: "America/New_York"))
        let locale = Locale(identifier: "en_US")
        let soon = now.addingTimeInterval(1800)
        let later = now.addingTimeInterval(7200)
        func reset(_ date: Date?, state: UsageProviderDetail.WindowState = .current) -> String {
            UsagePanelLabel.reset(date, state: state, locale: locale, timeZone: east)
        }
        #expect(reset(soon).hasPrefix("Resets Jan 15, 2027"))
        #expect(reset(soon).contains("3:30"))
        #expect(reset(later).contains("5:00"))
        #expect(reset(soon, state: .reset).hasPrefix("Reset Jan 15, 2027"))
        #expect(reset(later, state: .previous).hasPrefix("Reported reset Jan 15, 2027"))
        #expect(reset(nil) == "Reset time unknown")
    }

    @Test func longAgesAndDurationsStayReadableWithoutInventingAReset() throws {
        let minutes = 52_559_999
        let seenAt = now.addingTimeInterval(-Double(minutes) * 60)
        let long = try window(minutes, used: 45)
        let stale = UsageSummary(reading: UsageReading(windows: [long], seenAt: seenAt), failure: nil, now: now)
        #expect(UsageLabel.detail(stale, now: now) == "Stale · 36499d 23h ago")
        #expect(UsageStripReading(stale, source: .claude, now: now) == .stale("Stale · 36499d 23h ago"))
        #expect(UsageStripReading.quota(long).status == "36499d 23h")
        #expect(UsageLabel.window(long, now: now).reset == "reset unknown")
    }

    @Test func staleResetAndMissingReadingsHaveNoCurrentQuota() throws {
        let usage = testUsage()
        let expired = try window(300, used: 99, resetsIn: 0)
        let active = try window(10_080, used: 20, resetsIn: 86_400)
        usage.record(UsageReading(windows: [expired], seenAt: now), for: .claude)
        usage.record(UsageReading(windows: [active], seenAt: now.addingTimeInterval(-3600)), for: .codex)
        usage.record(UsageReading(windows: [], seenAt: now), for: .agy)

        #expect(UsageStripReading(usage.summary(for: .claude, now: now), source: .claude, now: now) == .reset)
        let reset = usage.providerDetail(for: .claude, now: now)
        #expect(reset.reading?.windows == [expired])
        #expect(reset.state(of: expired, now: now) == .reset)
        let staleReading = UsageStripReading(usage.summary(for: .codex, now: now), source: .codex, now: now)
        #expect(staleReading == .stale("Stale · 1h ago"))
        #expect(staleReading.status == "Stale · 1h ago")
        let stale = usage.providerDetail(for: .codex, now: now)
        #expect(stale.reading?.windows == [active])
        #expect(stale.state(of: active, now: now) == .previous)
        let agy = usage.providerDetail(for: .agy, now: now)
        #expect(agy.reading == nil)
        #expect(agy.summary?.status == .missing)
        let waiting = UsageStripReading(usage.summary(for: .agy, now: now), source: .agy, now: now)
        #expect(waiting.status == "Waiting for usage")
        #expect(waiting.accessibilityValue == "No reading yet. From the status line or an enabled idle check.")
    }

    @Test func waitingLinesStateWhichProviderCanSupplyAReading() throws {
        let usage = testUsage(agy: .absent)
        for (source, origin) in [(UsageSource.claude, "the status line"), (.codex, "local sessions")] {
            let detail = usage.providerDetail(for: source, now: now)
            let summary = try #require(detail.summary)
            #expect(detail.reading == nil && summary.headroom == nil)
            let waiting = UsageStripReading(summary, source: source, now: now)
            #expect(waiting == .waiting(source))
            #expect(waiting.status == "Waiting for usage")
            #expect(waiting.accessibilityValue == "No reading yet. From \(origin) or an enabled idle check.")
        }
    }

    @Test func footerButtonSpeaksWaitingProvidersAndRealZeroPercentSeparately() throws {
        let usage = testUsage(agy: .absent)
        let spent = try window(300, used: 100, resetsIn: 3600)
        usage.record(UsageReading(windows: [spent], seenAt: now), for: .codex)
        let details = usage.stripLines(now: now).map { usage.providerDetail(for: $0, now: now) }
        let label = UsageStrip.accessibilityLabel(details, now: now)
        #expect(label == "Usage. Claude. No reading yet. From the status line or an enabled idle check. Codex. 0% remaining. 5h.")
    }

    @MainActor @Test func resourcesOnlyFooterRendersTheSameBandAsAQuotaFooter() {
        let usage = testUsage(claude: .absent, codex: false, agy: .absent)
        func height(opensUsage: Bool) -> CGFloat {
            NSHostingView(rootView: UsageStrip(usage: usage, now: now, opensUsage: opensUsage)
                .frame(width: Metrics.expandedWidth)).fittingSize.height
        }
        #expect(UsageStrip.accessibilityLabel([], now: now) == "Usage. Mac resources.")
        #expect(UsageStrip.accessibilityLabel([], now: now, hasCosts: true) == "Usage.")
        #expect(height(opensUsage: false) == UsageStrip.height(lines: 0))
        #expect(height(opensUsage: true) == UsageStrip.height(lines: 0, opensUsage: true))
        usage.showCodex = true
        #expect(height(opensUsage: true) == UsageStrip.height(lines: 1))
    }

    @MainActor @Test func resourcesOnlyPanelOmitsProviderRowsOnlyWhenEveryProviderAndCostsAreOff() throws {
        let support = soundTempDir("resources-only-panel")
        defer { try? FileManager.default.removeItem(at: support) }
        let usage = TaskUsage(codexRoot: support, support: support, claudeStatus: .absent, agyStatus: .absent, showCodex: false)
        func height() -> CGFloat {
            NSHostingView(rootView: UsagePanel(usage: usage, now: now)
                .frame(width: Metrics.expandedWidth)).fittingSize.height
        }
        let resourcesOnly = height()
        #expect(resourcesOnly > 0)
        usage.showCodex = true
        #expect(height() - resourcesOnly > 100)
        usage.showCodex = false
        try #require(usage.setShowClaudeCost(true))
        #expect(height() - resourcesOnly > 100)
    }

    @Test func settingsHelpNamesProviderUsageAndTheDirectSettingsPage() throws {
        let state = SystemSettingsState(claudeUsage: .absent)
        let page = try #require(SystemRows.rootRows(state).first { $0.kind == .usageAndCosts })
        #expect(page.title == "Usage & Costs")
        #expect(SystemRows.usageRows(state).contains { $0.action == .toggleClaudeUsage && $0.enabled && !$0.on })
        #expect(UsagePanelLabel.settingsHelp(showsProviderRows: false) ==
                "Turn on provider usage in Settings → \(page.title).")
        #expect(UsagePanelLabel.settingsHelp(showsProviderRows: true) ==
                "Manage provider usage and costs in Settings → \(page.title).")
    }

    @Test func quotaHeadingFollowsVisiblePercentages() throws {
        let support = soundTempDir("quota-heading")
        defer { try? FileManager.default.removeItem(at: support) }
        let usage = TaskUsage(codexRoot: support, support: support, claudeStatus: .absent,
                              agyStatus: .absent, showCodex: true)
        func heading(at date: Date) -> String? {
            let providers = UsageSource.allCases.map { usage.providerDetail(for: $0, now: date) }
            return UsagePanelLabel.quotaHeading(providers, now: date)
        }

        #expect(heading(at: now) == nil)
        let spent = try window(300, used: 100, resetsIn: 7200)
        usage.record(UsageReading(windows: [spent], seenAt: now), for: .codex)
        #expect(heading(at: now) == "Quota remaining")
        #expect(heading(at: now.addingTimeInterval(3600)) == "Quota remaining")
        #expect(heading(at: now.addingTimeInterval(7200)) == nil)

        usage.showCodex = false
        #expect(heading(at: now) == nil)
        try #require(usage.setShowClaudeCost(true))
        #expect(heading(at: now) == nil)
    }

    @Test func aNewerRateLimitReportSupersedesAnOlderAllowance() throws {
        let usage = testUsage()
        let active = try window(300, used: 70, resetsIn: 1800)
        let quotaTime = now.addingTimeInterval(-9 * 60)
        let reportTime = now.addingTimeInterval(-2 * 60)
        usage.record(UsageReading(windows: [active], seenAt: quotaTime), for: .claude)
        usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: reportTime)
        let summary = usage.summary(for: .claude, now: now)
        #expect(summary.quotaSeenAt == quotaTime && summary.limitReportedAt == reportTime)
        let currentReport = UsageStripReading(summary, source: .claude, now: now)
        #expect(currentReport.accessibilityValue == "Rate limit reported, 2m ago.")
        #expect(usage.providerDetail(for: .claude, now: now).state(of: active, now: now) == .previous)
        let later = now.addingTimeInterval(901)
        let pastReport = UsageStripReading(usage.summary(for: .claude, now: later), source: .claude, now: later)
        #expect(pastReport.accessibilityValue == "Past rate limit report, 17m ago.")
        usage.record(UsageReading(windows: [active], seenAt: now), for: .claude)
        let replacement = usage.summary(for: .claude, now: now)
        #expect(replacement.limitReportedAt == nil && replacement.quotaSeenAt == now)
        #expect(UsageStripReading(replacement, source: .claude, now: now) == .quota(active))
    }

    @MainActor @Test(arguments: [false, true])
    func thePanelDrawsTheRateLimitReportsOwnAge(hasPreviousAllowance: Bool) throws {
        let usage = testUsage(codex: false, agy: .absent)
        if hasPreviousAllowance {
            let allowance = try window(300, used: 70, resetsIn: 1800)
            usage.record(UsageReading(windows: [allowance], seenAt: now.addingTimeInterval(-9 * 60)), for: .claude)
        }
        func render(reportMinutesAgo: Double) throws -> Shot {
            let reportTime = now.addingTimeInterval(-reportMinutesAgo * 60)
            usage.receiveClaude(name: "StopFailure", error: "rate_limit", at: reportTime)
            let summary = usage.summary(for: .claude, now: now)
            #expect(summary.limitReportedAt == reportTime)
            #expect(summary.quotaSeenAt == (hasPreviousAllowance ? now.addingTimeInterval(-9 * 60) : nil))
            let panel = UsagePanel(usage: usage, now: now)
                .frame(width: Metrics.expandedWidth)
                .background(Color.black)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(Snapshot.render(panel, scale: 1)))
        }
        let olderReport = try render(reportMinutesAgo: 8)
        let newerReport = try render(reportMinutesAgo: 2)
        #expect(!olderReport.isEqual(to: newerReport))
    }

    @Test func disabledDetailDropsItsCachedReadingAndLastReadTime() throws {
        let usage = testUsage(claude: .custom, agy: .absent)
        let cached = UsageReading(windows: [try window(300, used: 70)], seenAt: now)
        for source in UsageSource.allCases { usage.record(cached, for: source) }
        #expect(usage.providerDetail(for: .codex, now: now).reading == cached)
        #expect(usage.stripLines(now: now) == [.codex])
        usage.showCodex = false
        for (source, state) in [(UsageSource.claude, UsageProviderDetail.Enablement.customStatusLine), (.codex, .off), (.agy, .off)] {
            let detail = usage.providerDetail(for: source, now: now)
            #expect(detail.enablement == state)
            #expect(detail.reading == nil)
            #expect(detail.summary == nil)
        }
        #expect(usage.stripLines(now: now).isEmpty)
    }

    @Test func accountLineCombinesPlanAndCreditsWithoutRepeatingTheQuotaAge() {
        let details = UsageAccountDetails(plan: "Plus", creditBalance: "42.5", seenAt: now)
        let label = UsagePanelLabel.account(details, quotaSeenAt: now.addingTimeInterval(-120), now: now)
        #expect(label.display == "Plus · 42.5 credits")
        #expect(label.accessibility == "Plan, Plus. Credit balance, 42.5 credits.")
    }

    @Test func accountLineShowsAgeWhenItDiffersOrThereIsNoQuotaReading() {
        let agy = UsageAccountDetails(plan: "Google AI Ultra", creditBalance: nil, seenAt: now.addingTimeInterval(-300))
        let plan = UsagePanelLabel.account(agy, quotaSeenAt: now, now: now)
        #expect(plan.display == "Google AI Ultra · Read 5m ago")
        #expect(plan.accessibility == "Plan, Google AI Ultra. Details read 5m ago.")
        let codex = UsageAccountDetails(plan: nil, creditBalance: "Unlimited", seenAt: now)
        let balance = UsagePanelLabel.account(codex, quotaSeenAt: nil, now: now)
        #expect(balance.display == "Unlimited credits · Read <1m ago")
        #expect(balance.accessibility == "Credit balance, Unlimited credits. Details read <1m ago.")
    }

    @MainActor @Test func panelDrawsAllWindowsAndHidesDisabledReadings() throws {
        let usage = testUsage(codex: false, agy: .absent)
        let short = try window(300, used: 78, resetsIn: 1800)
        let weekly = try window(10_080, used: 26, resetsIn: 86_400)
        let unknownReset = try window(1_440, used: 40)
        let knownReset = try window(1_440, used: 40, resetsIn: 7200)
        let timeZone = try #require(TimeZone(identifier: "America/New_York"))
        func render(_ windows: [LimitWindow]) throws -> Shot {
            usage.record(UsageReading(windows: windows, seenAt: now), for: .claude)
            let panel = UsagePanel(usage: usage, now: now)
                .frame(width: Metrics.expandedWidth)
                .background(Color.black)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
                .environment(\.locale, Locale(identifier: "en_US"))
                .environment(\.timeZone, timeZone)
            return Shot(try #require(Snapshot.render(panel, scale: 1)))
        }

        let twoWindows = try render([short, weekly])
        let threeWindows = try render([short, weekly, unknownReset])
        #expect(threeWindows.height > twoWindows.height, "the third window gets a new grid row")
        let dated = try render([short, weekly, knownReset])
        #expect(!dated.isEqual(to: threeWindows), "a window with no reset draws different text")

        let cached = UsageReading(windows: [short, weekly], seenAt: now)
        usage.record(cached, for: .codex)
        usage.record(cached, for: .agy)
        #expect(try render([short, weekly, unknownReset]).isEqual(to: threeWindows))
        usage.showCodex = true
        #expect(try !render([short, weekly, unknownReset]).isEqual(to: threeWindows))
    }

    @MainActor @Test(arguments: [false, true])
    func threeProvidersFitOnOneLine(antigravityWaiting: Bool) throws {
        let usage = testUsage()
        usage.record(UsageReading(windows: [try window(300, used: 78, resetsIn: 1800)], seenAt: now), for: .claude)
        usage.record(UsageReading(windows: [try window(300, used: 36, resetsIn: 1800)], seenAt: now), for: .codex)
        if !antigravityWaiting {
            usage.record(UsageReading(windows: [try window(10_080, used: 26, resetsIn: 1800)], seenAt: now), for: .agy)
        }
        let bitmap = try footerBitmap(usage)
        #expect(bitmap.pixelsHigh == Int(UsageStrip.height * 2))
        #expect(try foregroundHeight(in: 26..<530, of: bitmap) < 15)
    }

    @MainActor @Test func wideReadingsStackEveryProvider() throws {
        let usage = testUsage()
        let wide = try window(nil, used: 99.5, resetsIn: 1800)
        for source in UsageSource.allCases {
            usage.record(UsageReading(windows: [wide], seenAt: now), for: source)
        }
        let bitmap = try footerBitmap(usage, width: 534)
        #expect(bitmap.pixelsHigh == Int(UsageStrip.height * 2))
        for columns in [108..<175, 250..<320, 395..<465] {
            #expect(try foregroundHeight(in: columns, of: bitmap) > 18)
        }
    }

    @MainActor @Test func quotaRingArcStandsOutFromItsTrackOnAGradient() throws {
        let ring = UsageRing(fraction: 0.25)
            .environment(\.islandGradientActive, true)
            .background(Color.black)
        let image = try #require(Snapshot.render(ring, scale: 4))
        let bitmap = NSBitmapImageRep(cgImage: image)
        // Sample at the center of the stroke, midway through each quadrant.
        let levels = try [(9, 9), (38, 9), (9, 38), (38, 38)].map { x, y in
            try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).redComponent
        }
        let track = try #require(levels.min())
        let arc = try #require(levels.max())
        #expect(track > 0.35)
        #expect(arc - track > 0.15)
    }

    @MainActor private func footerBitmap(_ usage: TaskUsage, width: CGFloat = 556) throws -> NSBitmapImageRep {
        let strip = UsageStrip(usage: usage, now: now)
            .frame(width: width)
            .environment(\.colorScheme, .dark)
        let image = try #require(Snapshot.render(strip, scale: 2))
        return NSBitmapImageRep(cgImage: image)
    }

    private func foregroundHeight(in columns: Range<Int>, of bitmap: NSBitmapImageRep) throws -> CGFloat {
        let rows = (0..<bitmap.pixelsHigh).filter { y in
            (columns.lowerBound * 2..<columns.upperBound * 2).contains { x in
                (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.45
            }
        }
        return CGFloat(try #require(rows.last) - #require(rows.first) + 1) / 2
    }

    @MainActor @Test func readOnlyFooterRegistersNoClickTarget() async throws {
        let usage = testUsage()
        let fresh = try window(300, used: 78, resetsIn: 1800)
        usage.record(UsageReading(windows: [fresh], seenAt: now), for: .claude)
        let target = IslandTarget.newTask(.open)
        var frames: [TargetFrame] = []
        let view = VStack(spacing: 0) {
            UsageStrip(usage: usage, now: now)
            Color.clear.frame(height: UsageStrip.height).islandTarget(target)
        }
        .frame(width: Metrics.expandedWidth, height: UsageStrip.height * 2)
        .coordinateSpace(name: IslandSpace.name)
        .onPreferenceChange(TargetFramesKey.self) { frames = $0 }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: Metrics.expandedWidth, height: UsageStrip.height * 2),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await mainActorWait { frames.contains { $0.target == target } }
        #expect(frames.map(\.target) == [target])
        #expect(frames.first?.rect.minY ?? 0 >= UsageStrip.height)
        withExtendedLifetime((window, host)) {}
    }
}
