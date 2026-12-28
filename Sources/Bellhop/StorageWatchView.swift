import SwiftUI

enum MacUsageConcern: Equatable, Sendable {
    case resource(ResourceConcern)
    case folderGrowth

    static func current(resource: ResourceConcern?, report: StorageReport?, now: Date) -> Self? {
        if let resource { return .resource(resource) }
        return qualifyingGrowth(in: report, now: now).isEmpty ? nil : .folderGrowth
    }

    static func qualifyingGrowth(in report: StorageReport?, now: Date) -> [StorageRow] {
        guard let report, let previous = report.previousCheckedAt,
              previous < report.checkedAt, (0...86_400).contains(now.timeIntervalSince(report.checkedAt))
        else { return [] }
        return report.rows.filter(hasMaterialGrowth)
    }

    fileprivate static func hasMaterialGrowth(_ row: StorageRow) -> Bool {
        let threshold: Int64 = 2 * 1_024 * 1_024 * 1_024
        guard let change = row.change, change >= threshold, row.bytes > change else { return false }
        let prior = row.bytes - change
        return change >= prior / 5 + (prior % 5 == 0 ? 0 : 1)
    }

    var opensStorage: Bool {
        switch self {
        case .resource(.disk), .folderGrowth: true
        case .resource(.cpu), .resource(.memory): false
        }
    }

    var title: String {
        switch self {
        case .resource(.disk): "Disk space low"
        case .resource(.memory): "Memory pressure"
        case .resource(.cpu): "High CPU use"
        case .folderGrowth: "Folder growth"
        }
    }

    var action: String { opensStorage ? "Review storage" : "Review This Mac" }

    var accessibilityLabel: String { "\(title). \(action)." }

    func detail(locale: Locale) -> String {
        switch self {
        case .resource(.disk(let freeBytes)):
            "The startup disk has \(StorageWatchContent.size(freeBytes, locale: locale)) available."
        case .resource(.memory):
            "macOS has reported sustained memory pressure."
        case .resource(.cpu):
            "CPU use has stayed high. Agent activity shows each agent’s share of this Mac’s total CPU capacity."
        case .folderGrowth:
            "A watched folder grew substantially since the previous check."
        }
    }
}

enum UsageAction: Hashable {
    case resourceDetails
    case storage
    case setMonitoring(Bool)
    case retryStorageClear
    case chooseFolder
    case addCaches
    case checkNow
    case sortStorage(StorageSort)
    case showMoreSubfolders(StorageTarget)
    case removeFolder(StorageTarget)
    case revealFolder(StorageTarget)

    var scrollID: Self {
        switch self {
        case .setMonitoring: .setMonitoring(false)
        case let .showMoreSubfolders(folder): .showMoreSubfolders(folder.scrollID)
        case let .removeFolder(folder): .removeFolder(folder.scrollID)
        case let .revealFolder(folder): .revealFolder(folder.scrollID)
        default: self
        }
    }
}

enum StorageSort: String, CaseIterable {
    case size = "Largest"
    case growth = "Most growth"
}

struct StorageTarget: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    let generation: UUID
    var checkedAt: Date? = nil

    private static let scrollGeneration = UUID()
    var scrollID: Self { Self(url: url, generation: Self.scrollGeneration) }

    var description: String { "StorageTarget" }
    var debugDescription: String { description }
}

struct StorageWatchContent: Equatable {
    enum Section: Identifiable {
        enum Kind { case watched, subfolders }
        case watched([WatchedFolder])
        case subfolders([StorageRow], sharedContext: String?, more: MoreSubfolders?)

        var id: Kind {
            switch self {
            case .watched: .watched
            case .subfolders: .subfolders
            }
        }
    }

    struct WatchedFolder: Identifiable {
        let url: URL
        let reading: StorageRow?
        var id: URL { url }
    }

    struct MoreSubfolders {
        let target: StorageTarget
        let count: Int
    }

    struct ReadingLabels {
        let primary: String
        let secondary: String?
        let changePeriod: String?
        let accessibilityValue: String
        var isPinnedForGrowth = false

        var pinHelp: String? {
            isPinnedForGrowth ? "Pinned because this folder triggered the growth alert." : nil
        }
    }

    struct ComparisonWindow {
        let start: Date
        let end: Date

        private var elapsed: TimeInterval { end.timeIntervalSince(start) }

        func duration(locale: Locale, width: Duration.UnitsFormatStyle.UnitWidth = .narrow) -> String {
            if elapsed < 1 { return width == .wide ? "less than 1 second" : "<1s" }
            let units: Set<Duration.UnitsFormatStyle.Unit>
            let seconds: TimeInterval
            if elapsed < 60 {
                units = [.seconds]
                seconds = elapsed.rounded(.down)
            } else {
                units = elapsed >= 172_800 ? [.days, .hours, .minutes] : [.hours, .minutes]
                seconds = (elapsed / 60).rounded(.down) * 60
            }
            return Duration.seconds(seconds).formatted(.units(allowed: units, width: width).locale(locale))
        }

        func dateRange(locale: Locale, timeZone: TimeZone) -> String {
            var calendar = locale.calendar
            calendar.timeZone = timeZone
            let dates = Date.IntervalFormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
                .year().month(.abbreviated).day()
            let sameDay = calendar.isDate(start, inSameDayAs: end)
            guard sameDay || elapsed < 3_600 else { return dates.format(start..<end) }

            let offsetChanged = timeZone.secondsFromGMT(for: start) != timeZone.secondsFromGMT(for: end)
            if sameDay && (offsetChanged || elapsed < 1) {
                let date = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
                let clock = date.hour().minute(.twoDigits)
                let time = offsetChanged ? clock.timeZone(.localizedGMT(.short))
                    : clock.second(.twoDigits).secondFraction(.fractional(3))
                let day = start.formatted(date.year().month(.abbreviated).day())
                return "\(day), \(start.formatted(time))–\(end.formatted(time))"
            }
            let timed = dates.hour().minute()
            return (elapsed < 60 ? timed.second() : timed).format(start..<end)
        }

        func details(locale: Locale, timeZone: TimeZone) -> String {
            let stamp = Date.FormatStyle(locale: locale, calendar: locale.calendar, timeZone: timeZone)
                .year().month(.abbreviated).day().hour().minute(.twoDigits).second(.twoDigits)
                .timeZone(.localizedGMT(.short))
            let format = elapsed < 1 ? stamp.secondFraction(.fractional(3)) : stamp
            return "Compared \(start.formatted(format)) to \(end.formatted(format)). Elapsed time \(duration(locale: locale, width: .wide))"
        }
    }

    var enabled = false
    var roots: [URL] = []
    var caches: URL?
    var report: StorageReport?
    var scanning = false
    var restoring = false
    var clearing = false
    var issue: String?
    var needsClearRetry = false
    var generation = UUID()
    // Two completed checks can have identical timestamps and issues.
    var finishedScanID: UUID?

    static let off = Self()
    static let subfolderBatchSize = 4

    static let monitorExplanation = "Checks CPU use, memory pressure and free space in the background."
    static let scheduleExplanation = "Measures chosen folders daily while this Mac is idle and plugged in."
    static let clearExplanation = "Turning off monitoring clears the watch list and history. Your files stay in place."
    static let privacyExplanation = "History stays on this Mac. \(clearExplanation)"
    static let privacySummary = "History stays on this Mac. Turning this off clears the watch list and history. Files stay put."
    static let loadingStatus = "Loading saved sizes…"
    static let clearingStatus = "Clearing saved storage history…"

    var comparisonBaseline: Date? { comparisonWindow?.start }

    var comparisonWindow: ComparisonWindow? {
        guard let report, let previous = report.previousCheckedAt,
              previous < report.checkedAt, report.checkedAt.timeIntervalSince(previous) < Double(Int64.max),
              report.rows.contains(where: { $0.change != nil }) else { return nil }
        return ComparisonWindow(start: previous, end: report.checkedAt)
    }

    var canAddCaches: Bool {
        guard let caches else { return false }
        return !roots.contains { Self.overlap($0, caches) }
    }

    var monitoringAction: UsageAction { needsClearRetry ? .retryStorageClear : .setMonitoring(!enabled) }
    var canCheckNow: Bool { enabled && !roots.isEmpty && !scanning && !restoring }
    var checkTitle: String { scanning ? "Checking…" : "Check Now" }

    func status(formatDate: (Date) -> String) -> String? {
        if clearing { return Self.clearingStatus }
        if restoring { return Self.loadingStatus }
        guard let report else {
            if let issue { return issue }
            return !roots.isEmpty && !scanning ? "Waiting for the first check." : nil
        }
        let checked = "Disk estimates · Checked \(formatDate(report.checkedAt))"
        let detail = issue ?? (report.incomplete ? "Try choosing a narrower folder." : nil)
        return [checked, detail].compactMap { $0 }.joined(separator: " · ")
    }

    func checkOutcome(scanID: UUID, previousDate: Date?) -> String? {
        guard enabled, !scanning, !restoring, finishedScanID == scanID else { return nil }
        if let issue { return issue }
        guard let report, report.checkedAt != previousDate else { return nil }
        return "Storage check complete."
    }

    func growthEvidence(now: Date) -> StorageTarget? {
        let ranked = MacUsageConcern.qualifyingGrowth(in: report, now: now).sorted(by: Self.byGrowth)
        let source = ranked.first { parent(of: $0.url) != nil } ?? ranked.first { roots.contains($0.url) }
        return source.map { target($0.url, reading: true) }
    }

    func isCurrentGrowthEvidence(_ evidence: StorageTarget) -> Bool {
        // Freshness is checked at opening, but the comparison can change at the same check date.
        guard evidence == target(evidence.url, reading: true), comparisonBaseline != nil,
              let row = report?.rows.first(where: { $0.url == evidence.url }) else { return false }
        return MacUsageConcern.hasMaterialGrowth(row)
    }

    func concern(resource: ResourceConcern?, now: Date) -> MacUsageConcern? {
        guard enabled else { return nil }
        return MacUsageConcern.current(resource: resource, report: scanning ? nil : report, now: now)
    }

    func sections(sortedBy sort: StorageSort, evidence: StorageTarget?,
                  subfolderLimit: Int = Self.subfolderBatchSize) -> [Section] {
        let rows = report?.rows ?? []
        let evidenceURL = evidence.flatMap { isCurrentGrowthEvidence($0) ? $0.url : nil }
        let pinned = sort == .growth ? evidenceURL : nil
        let byGrowth = effectiveSort(sort) == .growth
        let ranked = rows.filter { parent(of: $0.url) != nil && (!byGrowth || ($0.change ?? 0) > 0) }
            .sorted(by: byGrowth ? Self.byGrowth : Self.bySize)
        let children = prioritizing(pinned, in: ranked, at: \.url)
        let watched = roots.map { url in WatchedFolder(url: url, reading: rows.first { $0.url == url }) }
        let watchedSection = Section.watched(prioritizing(pinned, in: watched, at: \.url))
        if children.isEmpty { return watched.isEmpty ? [] : [watchedSection] }
        let visible = children.prefix(subfolderLimit)
        let remaining = children.dropFirst(subfolderLimit)
        let more = remaining.first.map {
            MoreSubfolders(target: target($0.url, reading: true), count: min(remaining.count, Self.subfolderBatchSize))
        }
        let sharedContext = children.first.flatMap { first in
            let parent = first.url.deletingLastPathComponent()
            return children.allSatisfy { $0.url.deletingLastPathComponent() == parent } ? childContext(first.url) : nil
        }
        let childSection = Section.subfolders(Array(visible), sharedContext: sharedContext, more: more)
        // Keep the sort control in the same section position when switching to Largest.
        return children.contains { $0.url == evidenceURL } ? [childSection, watchedSection] : [watchedSection, childSection]
    }

    private func prioritizing<Row>(_ url: URL?, in rows: [Row], at key: KeyPath<Row, URL>) -> [Row] {
        guard let url, let index = rows.firstIndex(where: { $0[keyPath: key] == url }), index != rows.startIndex
        else { return rows }
        var reordered = rows
        let first = reordered.remove(at: index)
        reordered.insert(first, at: 0)
        return reordered
    }

    private static func byGrowth(_ left: StorageRow, _ right: StorageRow) -> Bool {
        let first = left.change ?? 0
        let second = right.change ?? 0
        return first == second ? bySize(left, right) : first > second
    }

    private static func bySize(_ left: StorageRow, _ right: StorageRow) -> Bool {
        left.bytes == right.bytes ? left.url.path < right.url.path : left.bytes > right.bytes
    }

    private func parent(of url: URL) -> URL? {
        guard !roots.contains(url) else { return nil }
        let parent = url.deletingLastPathComponent().path
        return roots.first { $0.path == parent }
    }

    func childContext(_ url: URL) -> String? {
        guard let parent = parent(of: url) else { return nil }
        let matching = roots.filter { $0.lastPathComponent == parent.lastPathComponent }
        guard matching.count > 1 else { return parent.lastPathComponent }
        let suffix = parent.pathComponents.suffix(2)
        let matchingSuffix = matching.filter { $0.pathComponents.suffix(2).elementsEqual(suffix) }
        return matchingSuffix.count == 1 ? suffix.joined(separator: "/") : parent.path
    }

    func comparisonSummary(locale: Locale, timeZone: TimeZone, hasGrowthLead: Bool) -> String? {
        let partial = report?.incomplete == true ? "Partial check" : nil
        let window = comparisonWindow
        let range = window?.dateRange(locale: locale, timeZone: timeZone)
        let duration = sortActions.isEmpty && !hasGrowthLead ? window?.duration(locale: locale) : nil
        let labels = [partial, range, duration].compactMap { $0 }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    func readingLabels(for row: StorageRow, sortedBy sort: StorageSort, evidence: StorageTarget? = nil,
                       locale: Locale) -> ReadingLabels {
        let size = Self.size(row.bytes, locale: locale)
        let spokenSize = "\(size) on disk"
        guard let window = comparisonWindow, let change = row.change else {
            return ReadingLabels(primary: size, secondary: nil, changePeriod: nil, accessibilityValue: spokenSize)
        }
        let signedChange = change == 0 ? nil : Self.change(change, locale: locale)
        let duration = window.duration(locale: locale, width: .wide)
        let spokenChange = signedChange.map { "\(change > 0 ? "Grew" : "Decreased") by \($0.dropFirst()) over \(duration)" }
            ?? "No change over \(duration)"
        if sort == .growth, change > 0, let signedChange {
            let isPinned = evidence?.url == row.url && evidence.map(isCurrentGrowthEvidence) == true
            let watchedLead = isPinned && roots.contains(row.url)
            if watchedLead || parent(of: row.url) != nil {
                let spokenReading = "\(spokenChange), \(spokenSize)"
                return ReadingLabels(primary: signedChange, secondary: spokenSize,
                                     changePeriod: watchedLead ? "over \(window.duration(locale: locale))" : nil,
                                     accessibilityValue: isPinned ? "Pinned for growth, \(spokenReading)" : spokenReading,
                                     isPinnedForGrowth: isPinned)
            }
        }
        return ReadingLabels(primary: size, secondary: signedChange, changePeriod: nil,
                             accessibilityValue: "\(spokenSize), \(spokenChange)")
    }

    func sortLabels(for sort: StorageSort, locale: Locale) -> (title: String, accessibilityLabel: String) {
        guard sort == .growth, let window = comparisonWindow else { return (sort.rawValue, sort.rawValue) }
        return ("\(sort.rawValue) · \(window.duration(locale: locale))",
                "\(sort.rawValue) over \(window.duration(locale: locale, width: .wide))")
    }

    func effectiveSort(_ sort: StorageSort) -> StorageSort {
        sortActions.isEmpty ? .size : sort
    }

    private func actions(for section: Section) -> [UsageAction] {
        switch section {
        case let .watched(watched):
            watched.flatMap { folder -> [UsageAction] in
                let remove = UsageAction.removeFolder(target(folder.url))
                guard let reading = folder.reading else { return [remove] }
                return [.revealFolder(target(reading.url, reading: true)), remove]
            }
        case let .subfolders(children, _, more):
            sortActions + children.map { .revealFolder(target($0.url, reading: true)) }
                + (more.map { [.showMoreSubfolders($0.target)] } ?? [])
        }
    }

    var sortActions: [UsageAction] {
        guard comparisonBaseline != nil,
              report?.rows.contains(where: { parent(of: $0.url) != nil && ($0.change ?? 0) > 0 }) == true
        else { return [] }
        return StorageSort.allCases.map(UsageAction.sortStorage)
    }

    private static func overlap(_ first: URL, _ second: URL) -> Bool {
        first.pathComponents.starts(with: second.pathComponents) || second.pathComponents.starts(with: first.pathComponents)
    }

    func targets(expanded: Bool, sort: StorageSort, evidence: StorageTarget? = nil,
                 subfolderLimit: Int = Self.subfolderBatchSize) -> [UsageAction] {
        guard expanded, !clearing else { return [.storage] }
        guard enabled else { return [.storage, monitoringAction] }
        var actions: [UsageAction] = [.storage]
        actions += sections(sortedBy: sort, evidence: evidence, subfolderLimit: subfolderLimit)
            .flatMap { self.actions(for: $0) }
        actions.append(monitoringAction)
        actions.append(.chooseFolder)
        if canAddCaches { actions.append(.addCaches) }
        if !roots.isEmpty { actions.append(.checkNow) }
        return actions
    }

    func target(_ url: URL, reading: Bool = false) -> StorageTarget {
        StorageTarget(url: url, generation: generation, checkedAt: reading ? report?.checkedAt : nil)
    }

    static func size(_ bytes: Int64, locale: Locale = .current) -> String {
        bytes.formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale))
    }

    static func change(_ bytes: Int64, locale: Locale = .current) -> String {
        if bytes == 0 { return "No change" }
        let magnitude = bytes.magnitude > UInt64(Int64.max) ? Int64.max : Int64(bytes.magnitude)
        return (bytes > 0 ? "+" : "−") + size(magnitude, locale: locale)
    }
}

/// Owns the shared consent for the two independently scheduled monitors.
@MainActor @Observable
final class MacUsageMonitoring {
    typealias QuitTaskScheduler = @MainActor (Duration?, @escaping @MainActor () async -> Void) -> Task<Void, Never>

    private let storage: StorageWatch
    private let resources: ResourceWatch
    private let caches: URL
    private let scheduleQuitTask: QuitTaskScheduler
    private var generation = UUID()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pendingQuit: UUID?

    init(storage: StorageWatch, resources: ResourceWatch, caches: URL,
         scheduleQuitTask: @escaping QuitTaskScheduler = { delay, operation in
             Task { @MainActor in
                 if let delay {
                     do { try await Task.sleep(for: delay) } catch { return }
                 }
                 await operation()
             }
         }) {
        self.storage = storage
        self.resources = resources
        self.caches = caches
        self.scheduleQuitTask = scheduleQuitTask
        storage.choicesChanged = { [weak self] in
            guard let self else { return }
            self.generation = UUID()
            self.syncResources()
        }
    }

    var content: StorageWatchContent {
        StorageWatchContent(enabled: storage.enabled, roots: storage.roots, caches: caches,
                            report: storage.report, scanning: storage.isScanning, restoring: storage.isRestoring,
                            clearing: storage.isClearing, issue: storage.issue, needsClearRetry: storage.needsClearRetry,
                            generation: generation, finishedScanID: storage.finishedScanID)
    }

    func concern(now: Date) -> MacUsageConcern? {
        content.concern(resource: resources.concern, now: now)
    }

    func start() {
        started = true
        storage.start()
        syncResources()
    }

    func stop() {
        started = false
        syncResources()
        storage.stop()
    }

    private func syncResources() {
        if started, storage.enabled { resources.start() } else { resources.stop() }
    }

    func deferQuitForConsent(reply: @escaping @MainActor (Bool) -> Void) -> Bool {
        if pendingQuit != nil { return true }
        guard storage.needsConsentWaitOnQuit() else { return false }
        let request = UUID()
        pendingQuit = request
        let timeout = scheduleQuitTask(.seconds(5)) { [weak self] in
            self?.finishQuit(request, allow: false, reply: reply)
        }
        _ = scheduleQuitTask(nil) { [weak self, storage] in
            await storage.waitForPersistence()
            timeout.cancel()
            guard let self else { return }
            self.finishQuit(request, allow: !storage.revocationUnconfirmed, reply: reply)
        }
        return true
    }

    private func finishQuit(_ request: UUID, allow: Bool, reply: (Bool) -> Void) {
        guard pendingQuit == request else { return }
        pendingQuit = nil
        reply(allow)
    }

    func setSleeping(_ sleeping: Bool) {
        resources.setSleeping(sleeping)
        storage.setSleeping(sleeping)
    }

    func setEnabled(_ enabled: Bool) { storage.setEnabled(enabled) }

    @discardableResult
    func add(_ url: URL) async -> String? { await storage.addRoot(url) }

    @discardableResult
    func addCaches() async -> String? { await add(caches) }

    func remove(_ target: StorageTarget) {
        guard storage.enabled, target.generation == generation, storage.roots.contains(target.url) else { return }
        storage.removeRoot(target.url)
    }

    @discardableResult
    func refresh() -> UUID? { storage.refresh() }

    func reveal(_ target: StorageTarget, accepting: () -> Bool = { true }) async -> URL? {
        await storage.revealURL(for: target.url) {
            accepting() && storage.enabled && target.generation == generation
                && storage.report?.checkedAt == target.checkedAt
                && storage.report?.rows.contains(where: { $0.url == target.url }) == true
        }
    }
}

struct StorageWatchView: View {
    let content: StorageWatchContent
    let expanded: Bool
    let sort: StorageSort
    var subfolderLimit = StorageWatchContent.subfolderBatchSize
    let choosing: Bool
    var evidence: StorageTarget?
    let concern: MacUsageConcern?
    let highlighted: IslandTarget?
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.islandGradientActive) private var gradientActive
    @Environment(\.islandPerform) private var perform

    private let groupInset: CGFloat = 10
    private let folderMarkWidth: CGFloat = 14
    private let folderGap: CGFloat = 7
    private let removeColumn: CGFloat = 26
    private let actionInset: CGFloat = 7
    private let finderMarkWidth: CGFloat = 17
    private let readingGap: CGFloat = 6
    private let rowHeight: CGFloat = 35

    private var diskPressure: Bool {
        if case .resource(.disk)? = concern { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            disclosure
            if expanded {
                VStack(alignment: .leading, spacing: diskPressure ? 8 : 10) {
                    if content.enabled {
                        evidenceSections
                        if let status {
                            supporting(status).padding(.top, content.report == nil ? 0 : 5)
                        }
                    }
                    if content.clearing {
                        supporting(StorageWatchContent.clearingStatus)
                    } else if content.needsClearRetry {
                        if let issue = content.issue { supporting(issue) }
                        control("Try Again", action: content.monitoringAction, hint: "Clears the watch list and saved sizes")
                            .accessibilityValue(content.issue ?? "")
                    } else {
                        monitoringGroup
                        if content.enabled {
                            actions
                        } else if let issue = content.issue {
                            supporting(issue)
                        }
                    }
                }
                .padding(.top, 3)
                .padding(.bottom, 14)
            }
        }
    }

    private var disclosure: some View {
        let target = IslandTarget.usage(.storage)
        let comparison = expanded && content.enabled ? content.comparisonWindow : nil
        let partial = expanded && content.enabled && content.report?.incomplete == true ? "Partial check" : nil
        let comparisonDetails = comparison?.details(locale: locale, timeZone: timeZone)
        let status = disclosureStatus
        let accessibilityStatus = expanded ? [partial, comparisonDetails] : [status]
        let accessibilityValue = ([expanded ? "Expanded" : "Collapsed"] + accessibilityStatus)
            .compactMap { $0 }.joined(separator: ". ")
        return HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .font(.system(size: 12, weight: .medium))
                .accessibilityHidden(true)
            Text("Storage")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text1)
            Spacer(minLength: 8)
            if let status {
                Text(status).font(.system(size: 11))
                    .lineLimit(1)
            }
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(Theme.text2)
        .frame(height: 35)
        .background(HoverFill(hot: highlighted == target, radius: 6))
        .islandTarget(target)
        .accessibilityLabel("Storage")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(expanded ? "Hides storage details" : "Shows storage details")
        .help(comparisonDetails ?? "")
        .id(target)
    }

    private var disclosureStatus: String? {
        if !expanded, content.clearing { return StorageWatchContent.clearingStatus }
        guard content.enabled else { return nil }
        if !expanded {
            if content.restoring { return StorageWatchContent.loadingStatus }
            return content.scanning ? content.checkTitle : "Monitoring on"
        }
        return content.comparisonSummary(locale: locale, timeZone: timeZone, hasGrowthLead: growthLead != nil)
    }

    private var growthLead: StorageTarget? {
        evidence.flatMap { sort == .growth && content.isCurrentGrowthEvidence($0) ? $0 : nil }
    }

    private var monitoringSwitch: some View {
        let target = IslandTarget.usage(content.monitoringAction)
        return HStack {
            Text("Monitor This Mac")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text1)
            Spacer()
            SettingsSwitch(on: content.enabled)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, groupInset)
        .frame(minHeight: 28)
        .background(HoverFill(hot: highlighted == target, radius: 6))
        .islandTarget(target, isToggle: true)
        .accessibilityLabel("Monitor This Mac")
        .accessibilityValue([content.enabled ? "On" : "Off", content.issue].compactMap { $0 }.joined(separator: ". "))
        .accessibilityHint(content.enabled ? StorageWatchContent.clearExplanation :
            "\(StorageWatchContent.monitorExplanation) \(StorageWatchContent.scheduleExplanation) \(StorageWatchContent.privacyExplanation)")
        .id(target.scrollID)
    }

    private var monitoringGroup: some View {
        storageGroup {
            monitoringSwitch
            if !content.enabled {
                rowDivider(leading: groupInset)
                VStack(alignment: .leading, spacing: 2) {
                    supporting(StorageWatchContent.monitorExplanation)
                    supporting(StorageWatchContent.scheduleExplanation)
                    supporting(StorageWatchContent.privacySummary)
                }
                .padding(.horizontal, groupInset)
                .padding(.top, 4)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            control("Choose Folder…", action: .chooseFolder)
            if content.canAddCaches { control("Add Caches", action: .addCaches, hint: "Watches your Library Caches folder") }
            Spacer(minLength: 0)
            if !content.roots.isEmpty {
                checkControl
            }
        }
        if choosing {
            supporting("Choosing a folder…")
        } else if content.roots.isEmpty {
            supporting("Choose a folder to track its size on disk.")
        }
    }

    private var checkControl: some View {
        control(content.checkTitle, action: .checkNow, enabled: content.canCheckNow)
            .accessibilityRepresentation {
                Button("Check Now") { perform?(.usage(.checkNow)) }
                    .disabled(!content.canCheckNow)
                    .accessibilityValue(content.scanning ? content.checkTitle : status ?? "")
            }
    }

    @ViewBuilder private var evidenceSections: some View {
        if case let .resource(.disk(freeBytes))? = concern {
            diskReading(freeBytes)
        }
        let sections = content.sections(sortedBy: sort, evidence: evidence, subfolderLimit: subfolderLimit)
        ForEach(sections) { section in
            switch section {
            case let .watched(watched):
                watchedFolders(watched)
            case let .subfolders(children, sharedContext, more):
                subfolders(children, sharedContext: sharedContext, more: more)
            }
        }
    }

    private func diskReading(_ bytes: Int64) -> some View {
        let available = StorageWatchContent.size(bytes, locale: locale)
        return supporting("\(available) free on the startup disk at opening")
            .monospacedDigit()
            .padding(.horizontal, groupInset)
    }

    private func watchedFolders(_ watched: [StorageWatchContent.WatchedFolder]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle("Watched folders")
                Spacer()
                Text("Includes subfolders").font(.system(size: 10)).foregroundStyle(Theme.text2)
            }
            .padding(.horizontal, groupInset)
            storageGroup {
                ForEach(watched) { folder in
                    HStack(spacing: 0) {
                        let context = rootContext(folder.url)
                        if let row = folder.reading {
                            reading(row, context: context)
                        } else {
                            folderName(folder.url, context: context)
                                .padding(.leading, groupInset)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel(folder.url.path)
                            Text("Size unavailable").font(.system(size: 10)).foregroundStyle(Theme.text2)
                                .lineLimit(1)
                                .padding(.leading, readingGap)
                                .padding(.trailing, finderMarkWidth + readingGap)
                        }
                        remove(folder.url)
                    }
                    .padding(.trailing, actionInset)
                    .frame(minHeight: rowHeight)
                    .overlay(alignment: .bottom) {
                        if folder.id != watched.last?.id { folderDivider }
                    }
                }
            }
        }
    }

    private func subfolders(_ rows: [StorageRow], sharedContext: String?,
                            more: StorageWatchContent.MoreSubfolders?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                sectionTitle("Subfolders", context: sharedContext)
                Spacer(minLength: 4)
                if !content.sortActions.isEmpty {
                    sortControl
                }
            }
            .padding(.horizontal, groupInset)
            storageGroup {
                ForEach(rows, id: \.url) { row in
                    reading(row, context: sharedContext == nil ? content.childContext(row.url) : nil)
                        .padding(.trailing, removeColumn + actionInset)
                        .overlay(alignment: .bottom) {
                            if row.url != rows.last?.url || more != nil { folderDivider }
                        }
                }
                if let more {
                    showMore(more)
                }
            }
        }
    }

    private func showMore(_ more: StorageWatchContent.MoreSubfolders) -> some View {
        let target = IslandTarget.usage(.showMoreSubfolders(more.target))
        return HStack(spacing: folderGap) {
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .frame(width: folderMarkWidth)
                .accessibilityHidden(true)
            Text("Show \(more.count) more")
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, groupInset)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(HoverFill(hot: highlighted == target, radius: 5))
        .islandTarget(target)
        .accessibilityLabel("Show more subfolders")
        .accessibilityValue("\(more.count.formatted())")
        .id(target.scrollID)
    }

    private var sortControl: some View {
        HStack(spacing: 2) {
            ForEach(StorageSort.allCases, id: \.self) { option in
                let target = IslandTarget.usage(.sortStorage(option))
                let labels = content.sortLabels(for: option, locale: locale)
                Text(labels.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(sort == option ? Theme.text1 : Theme.text2)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 21)
                    .background {
                        if sort == option { RoundedRectangle(cornerRadius: 5).fill(Theme.fillControl) }
                    }
                    .background(HoverFill(hot: highlighted == target, radius: 5))
                    .islandTarget(target)
                    .accessibilityLabel(labels.accessibilityLabel)
                    .accessibilityAddTraits(sort == option ? .isSelected : [])
                    .id(target)
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 7).fill(gradientActive ? Theme.islandGradientUsageBacking : Theme.fillRaised)
        }
    }

    private var status: String? {
        content.status(formatDate: date)
    }

    private func reading(_ row: StorageRow, context: String?) -> some View {
        let target = IslandTarget.usage(.revealFolder(content.target(row.url, reading: true)))
        let labels = content.readingLabels(for: row, sortedBy: sort, evidence: evidence, locale: locale)
        let finderHelp = "Show in Finder · \(row.url.path)"
        return HStack(spacing: readingGap) {
            folderName(row.url, context: context, isPinned: labels.isPinnedForGrowth)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(labels.primary)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text1)
                    if let period = labels.changePeriod {
                        Text(period).font(.system(size: 10)).foregroundStyle(Theme.text2)
                    }
                }
                if let secondary = labels.secondary {
                    Text(secondary).font(.system(size: 10)).foregroundStyle(Theme.text2)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            Image(systemName: "arrow.up.forward")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Theme.text2)
                .frame(width: finderMarkWidth)
                .opacity(highlighted == target ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.leading, groupInset)
        .frame(minHeight: rowHeight)
        .background(HoverFill(hot: highlighted == target, radius: 6))
        .islandTarget(target)
        .accessibilityLabel(row.url.path)
        .accessibilityValue(labels.accessibilityValue)
        .accessibilityHint("Shows this folder in Finder")
        .help(labels.pinHelp.map { "\($0) \(finderHelp)" } ?? finderHelp)
        .id(target.scrollID)
    }

    private func storageGroup<Content: View>(@ViewBuilder _ rows: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return VStack(alignment: .leading, spacing: 0, content: rows)
            .background(gradientActive ? Theme.islandGradientSettingsGroup : Theme.fillRaised, in: shape)
            .clipShape(shape)
    }

    private func remove(_ url: URL) -> some View {
        let target = IslandTarget.usage(.removeFolder(content.target(url)))
        return Image(systemName: "minus.circle")
            .font(.system(size: 11))
            .foregroundStyle(Theme.text2)
            .frame(width: removeColumn, height: rowHeight)
            .background(HoverFill(hot: highlighted == target, radius: 5))
            .islandTarget(target)
            .accessibilityLabel("Remove \(url.path) from monitoring")
            .help("Stop watching this folder")
            .id(target.scrollID)
    }

    private func rootContext(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().path
        guard let home = content.caches?.deletingLastPathComponent().deletingLastPathComponent().path,
              parent == home || parent.hasPrefix(home + "/") else { return parent }
        return "~" + parent.dropFirst(home.count)
    }

    private func folderName(_ url: URL, context: String?, isPinned: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: folderGap) {
            Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundStyle(Theme.text2)
                .frame(width: folderMarkWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text1)
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(Theme.text2)
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                }
                if let context {
                    Text(context)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.text2)
                        .truncationMode(.middle)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
    }

    private var folderDivider: some View {
        rowDivider(leading: groupInset + folderMarkWidth + folderGap)
    }

    private func rowDivider(leading: CGFloat) -> some View {
        Hairline(leading: leading, trailing: groupInset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func sectionTitle(_ title: String, context: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).fixedSize()
            if let context {
                Text("·")
                Text(context).truncationMode(.middle)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.text2)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(context.map { "\(title) in \($0)" } ?? title)
        .accessibilityAddTraits(.isHeader)
    }

    private func supporting(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
    }

    private func control(_ title: String, action: UsageAction, hint: String = "", enabled: Bool = true) -> some View {
        let target = IslandTarget.usage(action)
        return Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(enabled ? Theme.text1 : Theme.text2)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(minWidth: action == .checkNow ? 72 : nil, minHeight: 24)
            .background { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.hairline) }
            .background(HoverFill(hot: highlighted == target, radius: 5))
            .islandTarget(target)
            .accessibilityLabel(title)
            .accessibilityHint(hint)
            .id(target.scrollID)
    }

    private func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).month(.abbreviated).day().hour().minute())
    }
}
