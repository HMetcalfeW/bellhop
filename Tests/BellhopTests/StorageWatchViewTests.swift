import Foundation
import Testing
@testable import Bellhop

@Suite struct StorageWatchViewTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let gib: Int64 = 1_024 * 1_024 * 1_024
    private let folder = URL(fileURLWithPath: "/Example/Private Folder", isDirectory: true)
    private let locale = Locale(identifier: "en_US")

    @Test func anOpenerOnlyOffersGrowthForRecentComparableMaterialChanges() {
        let boundary = StorageRow(url: folder, bytes: 12 * gib, change: 2 * gib)
        let fresh = report(rows: [boundary])
        #expect(concern(fresh) == .folderGrowth)
        #expect(concern(report(rows: [boundary], age: 86_400)) == .folderGrowth)
        #expect(concern(report(rows: [boundary], age: 86_401)) == nil)
        #expect(concern(report(rows: [boundary], age: -1)) == nil)
        #expect(concern(report(rows: [boundary], incomplete: true)) == .folderGrowth)
        #expect(concern(report(rows: [boundary], comparable: false)) == nil)
        for row in [
            StorageRow(url: folder, bytes: 12 * gib + 1, change: 2 * gib),
            StorageRow(url: folder, bytes: 3 * gib, change: gib),
            StorageRow(url: folder, bytes: 2 * gib, change: 2 * gib),
            StorageRow(url: folder, bytes: 20 * gib, change: nil),
            StorageRow(url: folder, bytes: 20 * gib, change: -2 * gib),
        ] {
            #expect(concern(report(rows: [row])) == nil)
        }
        for signal in [ResourceConcern.disk(freeBytes: 4 * gib), .memory, .cpu] {
            #expect(MacUsageConcern.current(resource: signal, report: fresh, now: now) == .resource(signal))
        }
    }

    @Test func watchedTotalsAreSeparateFromTheFourLargestSubfolders() {
        let locations = (1...5).map { folder.appendingPathComponent("Volume \($0)", isDirectory: true) }
        let rows = [StorageRow(url: folder, bytes: 65 * gib, change: -gib)] + locations.enumerated().map { index, url in
            StorageRow(url: url, bytes: Int64(9 - index) * gib, change: nil)
        }
        let content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: rows))
        let sections = content.sections(sortedBy: .size, evidence: nil)
        #expect(sections.map(\.id) == [.watched, .subfolders])
        guard case let .watched(watched) = sections.first,
              case let .subfolders(children, sharedContext, more) = sections.last else {
            Issue.record("Expected watched totals followed by measured subfolders")
            return
        }
        #expect(watched.map(\.reading) == [rows[0]])
        #expect(children.map(\.url) == Array(locations.prefix(4)))
        #expect(sharedContext == folder.lastPathComponent)
        #expect(more?.target == content.target(locations[4], reading: true))
        #expect(more?.count == 1)
        #expect(!children.contains { $0.url == folder })
    }

    @Test func qualifyingChildLeadsEvenWhenItsParentShrinksAndFourChangesAreLarger() throws {
        let evidenceURL = folder.appendingPathComponent("Frame Preview Cache", isDirectory: true)
        let evidenceRow = StorageRow(url: evidenceURL, bytes: 5 * gib, change: 2 * gib)
        let largerChanges = (1...4).map {
            StorageRow(url: folder.appendingPathComponent("Working set \($0)", isDirectory: true),
                       bytes: 26 * gib, change: 3 * gib)
        }
        let rows = [StorageRow(url: folder, bytes: 130 * gib, change: -gib), evidenceRow] + largerChanges
        let content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: rows))
        let evidence = try #require(content.growthEvidence(now: now))
        #expect(evidence.url == evidenceURL)
        let sections = content.sections(sortedBy: .growth, evidence: evidence)
        #expect(sections.map(\.id) == [.subfolders, .watched])
        guard case let .subfolders(children, _, more) = sections.first else {
            Issue.record("Expected the growing subfolder before watched folders")
            return
        }
        #expect(children.first == evidenceRow)
        #expect(children.count == 4)
        let pinned = content.readingLabels(for: evidenceRow, sortedBy: .growth, evidence: evidence, locale: locale)
        #expect(pinned.isPinnedForGrowth)
        #expect(pinned.pinHelp == "Pinned because this folder triggered the growth alert.")
        #expect(pinned.primary == StorageWatchContent.change(2 * gib, locale: locale))
        #expect(children.dropFirst().allSatisfy {
            !content.readingLabels(for: $0, sortedBy: .growth, evidence: evidence, locale: locale).isPinnedForGrowth
        })

        let actions = content.targets(expanded: true, sort: .growth, evidence: evidence)
        let next = try #require(more?.target)
        #expect(Array(actions.prefix(4)) == [.storage, .sortStorage(.size), .sortStorage(.growth), .revealFolder(evidence)])
        #expect(actions.firstIndex(of: .showMoreSubfolders(next)) == 7)
        #expect(actions.firstIndex(of: .revealFolder(content.target(folder, reading: true))) == 8)
        #expect(actions.firstIndex(of: .removeFolder(content.target(folder))) == 9)
        #expect(Set(actions).count == actions.count)

        let bySize = content.sections(sortedBy: .size, evidence: evidence)
        #expect(bySize.map(\.id) == sections.map(\.id))
        guard case let .subfolders(largest, _, more) = bySize.first else {
            Issue.record("Expected subfolders to stay above watched folders in Largest")
            return
        }
        #expect(largest == largerChanges)
        #expect(more?.target == evidence)
        let sizeActions = content.targets(expanded: true, sort: .size, evidence: evidence)
        let largestTargets = largerChanges.map { UsageAction.revealFolder(content.target($0.url, reading: true)) }
        #expect(Array(sizeActions.prefix(7)) == [.storage, .sortStorage(.size), .sortStorage(.growth)] + largestTargets)
        #expect(!sizeActions.contains(.revealFolder(evidence)))
        #expect(!content.readingLabels(for: evidenceRow, sortedBy: .size, evidence: evidence,
                                       locale: locale).isPinnedForGrowth)
        #expect(!content.readingLabels(for: evidenceRow, sortedBy: .growth, locale: locale).isPinnedForGrowth)

        var refreshed = content
        refreshed.report = report(rows: rows, age: 60)
        #expect(refreshed.sections(sortedBy: .size, evidence: evidence).map(\.id) == [.watched, .subfolders])
        #expect(!refreshed.readingLabels(for: evidenceRow, sortedBy: .growth, evidence: evidence,
                                         locale: locale).isPinnedForGrowth)
    }

    @Test func discardingComparisonAtTheSameCheckDateClearsGrowthEvidence() throws {
        let smaller = StorageRow(url: folder.appendingPathComponent("Previews", isDirectory: true),
                                 bytes: 5 * gib, change: 2 * gib)
        let larger = StorageRow(url: folder.appendingPathComponent("Archive", isDirectory: true),
                                bytes: 20 * gib, change: gib)
        let measured = report(rows: [smaller, larger])
        var content = StorageWatchContent(enabled: true, roots: [folder], report: measured)
        let evidence = try #require(content.growthEvidence(now: now))
        #expect(evidence.url == smaller.url)
        #expect(content.isCurrentGrowthEvidence(evidence))

        let modestGrowth = StorageRow(url: smaller.url, bytes: smaller.bytes, change: gib)
        content.report = report(rows: [modestGrowth, larger])
        #expect(content.comparisonBaseline != nil)
        #expect(!content.isCurrentGrowthEvidence(evidence))
        #expect(!content.readingLabels(for: modestGrowth, sortedBy: .growth, evidence: evidence,
                                       locale: locale).isPinnedForGrowth)

        content.report = measured.withoutComparison()
        #expect(evidence == content.target(smaller.url, reading: true))
        #expect(!content.isCurrentGrowthEvidence(evidence))
        let unmeasured = try #require(content.report?.rows.first)
        #expect(!content.readingLabels(for: unmeasured, sortedBy: .growth, evidence: evidence,
                                       locale: locale).isPinnedForGrowth)
        #expect(content.sortActions.isEmpty)
        for sort in StorageSort.allCases {
            let sections = content.sections(sortedBy: sort, evidence: evidence)
            #expect(sections.map(\.id) == [.watched, .subfolders])
            guard case let .subfolders(children, _, _) = sections.last else {
                Issue.record("Expected measured subfolders after watched folders")
                continue
            }
            #expect(children.map(\.url) == [larger.url, smaller.url])
        }
    }

    @Test func rootGrowthCoversDirectFilesAndFallbackWhenNoChildQualifies() throws {
        let largerRoot = URL(fileURLWithPath: "/Example/Unchanged", isDirectory: true)
        let directFiles = StorageRow(url: folder, bytes: 8 * gib, change: 3 * gib)
        let firstReading = StorageRow(url: largerRoot, bytes: 50 * gib, change: nil)
        let stableChildren = (1...9).map {
            StorageRow(url: folder.appendingPathComponent("Stable \($0)", isDirectory: true), bytes: 2 * gib, change: 0)
        }
        let content = StorageWatchContent(enabled: true, roots: [largerRoot, folder],
                                          report: report(rows: [firstReading, directFiles] + stableChildren.reversed()))
        let evidence = try #require(content.growthEvidence(now: now))
        #expect(evidence.url == folder)
        let sections = content.sections(sortedBy: .growth, evidence: evidence)
        #expect(sections.map(\.id) == [.watched, .subfolders])
        #expect(content.effectiveSort(.growth) == .size)
        guard case let .watched(watched) = sections.first, case let .subfolders(children, _, more) = sections.last else {
            Issue.record("Expected an inclusive watched folder row")
            return
        }
        #expect(watched.map(\.reading) == [directFiles, firstReading])
        #expect(children == Array(stableChildren.prefix(4)))
        let reveals = stableChildren.map { UsageAction.revealFolder(content.target($0.url, reading: true)) }
        let next = try #require(more?.target)
        #expect(more?.count == 4)
        let initial = content.targets(expanded: true, sort: .growth, evidence: evidence)
        #expect(Array(initial.prefix(2)) == [.storage, .revealFolder(evidence)])
        #expect(initial.contains(.showMoreSubfolders(next)))
        #expect(!initial.contains(reveals[4]))
        let second = content.targets(expanded: true, sort: .growth, evidence: evidence, subfolderLimit: 8)
        #expect(second.contains(reveals[4]))
        #expect(second.contains(.showMoreSubfolders(content.target(stableChildren[8].url, reading: true))))
        #expect(!second.contains(.showMoreSubfolders(next)))
        let all = content.targets(expanded: true, sort: .growth, evidence: evidence, subfolderLimit: 12)
        #expect(all.filter { reveals.contains($0) } == reveals)
        #expect(!all.contains { if case .showMoreSubfolders = $0 { true } else { false } })

        let four = StorageWatchContent(enabled: true, roots: [folder],
                                       report: report(rows: [directFiles] + stableChildren.prefix(4)))
        guard case let .subfolders(onlyChildren, _, onlyMore) = four.sections(sortedBy: .size, evidence: nil).last else {
            Issue.record("Expected all four measured subfolders")
            return
        }
        #expect(onlyChildren.count == 4)
        #expect(onlyMore == nil)
    }

    @Test func duplicateNamesKeepContextAndDistinctFinderActions() {
        let first = URL(fileURLWithPath: "/Example/Archive/Animation", isDirectory: true)
        let second = URL(fileURLWithPath: "/Example/Workspace/Animation", isDirectory: true)
        let firstChild = first.appendingPathComponent("Proxies", isDirectory: true)
        let secondChild = second.appendingPathComponent("Proxies", isDirectory: true)
        let rows = [first, second, firstChild, secondChild].map { StorageRow(url: $0, bytes: 8 * gib, change: nil) }
        let content = StorageWatchContent(enabled: true, roots: [first, second], report: report(rows: rows, comparable: false))
        #expect(content.childContext(firstChild) == "Archive/Animation")
        #expect(content.childContext(secondChild) == "Workspace/Animation")
        guard case let .subfolders(children, sharedContext, _) = content.sections(sortedBy: .size, evidence: nil,
                                                                                 subfolderLimit: 1).last else {
            Issue.record("Expected subfolders from both watched folders")
            return
        }
        #expect(children.map(\.url) == [firstChild])
        #expect(sharedContext == nil)
        let targets = content.targets(expanded: true, sort: .size)
        #expect(targets.contains(.revealFolder(content.target(firstChild, reading: true))))
        #expect(targets.contains(.revealFolder(content.target(secondChild, reading: true))))
        #expect(Set(targets).count == targets.count)
    }

    @Test func partialChecksKeepValidChangesButFirstAndStaleChecksDoNotPromoteGrowth() {
        let child = folder.appendingPathComponent("Previews", isDirectory: true)
        let row = StorageRow(url: child, bytes: 4 * gib, change: 2 * gib)
        let unknown = StorageRow(url: folder.appendingPathComponent("New", isDirectory: true),
                                 bytes: 4 * gib, change: nil)
        let partial = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row, unknown], incomplete: true))
        let first = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row], comparable: false))
        let stale = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row], age: 86_401))
        for content in [first, stale] {
            #expect(content.growthEvidence(now: now) == nil)
            #expect(content.sections(sortedBy: .growth, evidence: nil).map(\.id) == [.watched, .subfolders])
        }
        #expect(partial.growthEvidence(now: now)?.url == child)
        #expect(partial.comparisonBaseline == partial.report?.previousCheckedAt)
        #expect(partial.readingLabels(for: row, sortedBy: .size, locale: locale).secondary != nil)
        #expect(partial.readingLabels(for: unknown, sortedBy: .size, locale: locale).secondary == nil)
        #expect(first.readingLabels(for: row, sortedBy: .size, locale: locale).secondary == nil)
        #expect(stale.readingLabels(for: row, sortedBy: .size, locale: locale).secondary != nil)
        #expect(!partial.sortActions.isEmpty)
        #expect(first.sortActions.isEmpty)
    }

    @Test func rejectedChoiceKeepsGrowthVisibleAndCheckingSuppressesOnlyGrowth() {
        let row = StorageRow(url: folder, bytes: 8 * gib, change: 3 * gib)
        var content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row]),
                                          issue: "Choose a different folder.")
        #expect(content.concern(resource: nil, now: now) == .folderGrowth)
        content.scanning = true
        #expect(content.concern(resource: nil, now: now) == nil)
        #expect(content.concern(resource: .memory, now: now) == .resource(.memory))
        #expect(content.readingLabels(for: row, sortedBy: .size, locale: locale).secondary != nil)
        content.enabled = false
        #expect(content.concern(resource: .memory, now: now) == nil)
    }

    @Test func storageRowsKeepTheirScrollIdentityAcrossActionChanges() {
        let row = StorageRow(url: folder, bytes: gib, change: nil)
        let before = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row], age: 10))
        let after = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [row]))
        let old = IslandTarget.usage(.revealFolder(before.target(folder, reading: true)))
        let new = IslandTarget.usage(.revealFolder(after.target(folder, reading: true)))
        #expect(old != new)
        #expect(old.scrollID == new.scrollID)
        #expect(new.scrollID != IslandTarget.usage(.removeFolder(after.target(folder))).scrollID)
        #expect(IslandTarget.usage(.setMonitoring(true)).scrollID == IslandTarget.usage(.setMonitoring(false)).scrollID)
    }

    @Test func disclosureAndConsentGateEveryAction() {
        let caches = URL(fileURLWithPath: "/Example/Library/Caches", isDirectory: true)
        let row = StorageRow(url: folder, bytes: 12 * gib, change: 2 * gib)
        var content = StorageWatchContent(roots: [], caches: caches)
        #expect(content.targets(expanded: false, sort: .size) == [.storage])
        #expect(content.targets(expanded: true, sort: .size) == [.storage, .setMonitoring(true)])
        content.enabled = true
        #expect(content.targets(expanded: true, sort: .size) == [.storage, .setMonitoring(false), .chooseFolder, .addCaches])
        content.roots = [folder, caches]
        content.report = report(rows: [row])
        #expect(content.targets(expanded: true, sort: .growth) == [
            .storage, .revealFolder(content.target(folder, reading: true)), .removeFolder(content.target(folder)),
            .removeFolder(content.target(caches)), .setMonitoring(false), .chooseFolder, .checkNow,
        ])
        content.scanning = true
        #expect(content.targets(expanded: true, sort: .growth).contains(.checkNow))
        #expect(!content.canCheckNow)
    }

    @Test func failedRevocationOffersOnlyAClearRetryUntilItSucceeds() {
        var content = StorageWatchContent(issue: "Couldn’t clear saved storage monitoring.", needsClearRetry: true)
        #expect(content.targets(expanded: false, sort: .size) == [.storage])
        #expect(content.targets(expanded: true, sort: .size) == [.storage, .retryStorageClear])
        #expect(content.concern(resource: .memory, now: now) == nil)
        content.needsClearRetry = false
        content.issue = nil
        #expect(content.targets(expanded: true, sort: .size) == [.storage, .setMonitoring(true)])
    }

    @Test(arguments: [false, true]) func clearingRemovesTheMonitoringActionUntilTheResult(_ retrying: Bool) {
        let issue = retrying ? "Couldn’t clear saved storage monitoring." : nil
        var content = StorageWatchContent(clearing: true, issue: issue, needsClearRetry: retrying)
        #expect(content.status { _ in "Today" } == "Clearing saved storage history…")
        #expect(content.targets(expanded: true, sort: .size) == [.storage])
        #expect(content.targets(expanded: false, sort: .size) == [.storage])
        content.clearing = false
        #expect(content.targets(expanded: true, sort: .size) == [
            .storage, retrying ? .retryStorageClear : .setMonitoring(true),
        ])
    }

    @Test func restoringShowsLoadingBeforeTheFirstCheckIsAvailable() {
        var content = StorageWatchContent(enabled: true, roots: [folder], restoring: true)
        func status() -> String? { content.status { _ in "Jan 15 at 10:24 AM" } }
        #expect(status() == "Loading saved sizes…")
        #expect(content.targets(expanded: true, sort: .size).contains(.checkNow))
        #expect(!content.canCheckNow)
        content.restoring = false
        #expect(status() == "Waiting for the first check.")
        #expect(content.canCheckNow)
        content.scanning = true
        #expect(content.checkTitle == "Checking…")
        #expect(status() == nil)
        content.scanning = false
        content.report = report(rows: [], comparable: false)
        #expect(status() == "Disk estimates · Checked Jan 15 at 10:24 AM")
    }

    @Test func checkFeedbackRequiresANewReadingOrIssueAfterChecking() {
        let row = StorageRow(url: folder, bytes: gib, change: nil)
        let before = report(rows: [row], age: 10)
        let scanID = UUID()
        var content = StorageWatchContent(enabled: true, roots: [folder], report: before, scanning: true)
        #expect(content.checkOutcome(scanID: scanID, previousDate: before.checkedAt) == nil)
        content.scanning = false
        content.issue = "Couldn’t save this check."
        #expect(content.checkOutcome(scanID: scanID, previousDate: before.checkedAt) == nil)
        content.finishedScanID = scanID
        #expect(content.checkOutcome(scanID: scanID, previousDate: before.checkedAt) == content.issue)
        #expect(content.checkOutcome(scanID: UUID(), previousDate: before.checkedAt) == nil)
        content.issue = nil
        #expect(content.checkOutcome(scanID: scanID, previousDate: before.checkedAt) == nil)
        content.report = report(rows: [row])
        #expect(content.checkOutcome(scanID: scanID, previousDate: before.checkedAt) == "Storage check complete.")
    }

    @Test func partialStatusKeepsTheCheckDateAndOneActionableDetail() {
        var content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [], incomplete: true))
        func status() -> String? { content.status { _ in "Today" } }
        #expect(status() == "Disk estimates · Checked Today · Try choosing a narrower folder.")
        let issue = "Some folders couldn’t be fully checked. Try choosing a narrower folder."
        content.issue = issue
        #expect(status() == "Disk estimates · Checked Today · \(issue)")
        content.issue = "Couldn’t save this check."
        #expect(status() == "Disk estimates · Checked Today · Couldn’t save this check.")
        content.issue = nil
        content.report = report(rows: [], incomplete: false)
        #expect(status() == "Disk estimates · Checked Today")
    }

    @Test func growthSortUsesTheMeasuredIntervalEvenOnPartialAndStaleChecks() {
        let child = folder.appendingPathComponent("Previews", isDirectory: true)
        let row = StorageRow(url: child, bytes: 4 * gib, change: 2 * gib)
        let content = StorageWatchContent(enabled: true, roots: [folder],
                                          report: report(rows: [row], age: 86_401, incomplete: true, interval: 66_600))
        #expect(content.growthEvidence(now: now) == nil)
        #expect(content.sortActions == [.sortStorage(.size), .sortStorage(.growth)])
        #expect(content.sortLabels(for: .size, locale: locale).title == "Largest")
        let growth = content.sortLabels(for: .growth, locale: locale)
        #expect(growth.title == "Most growth · 18h 30m")
        #expect(growth.accessibilityLabel == "Most growth over 18 hours, 30 minutes")
        let header = content.comparisonSummary(locale: locale, timeZone: .gmt, hasGrowthLead: false)
        #expect(header?.hasPrefix("Partial check · ") == true)
        #expect(header?.contains("18h 30m") == false)
        let lead = content.readingLabels(for: row, sortedBy: .growth, evidence: content.growthEvidence(now: now),
                                         locale: locale)
        #expect(lead.changePeriod == nil)
        #expect(!lead.isPinnedForGrowth)
        #expect(lead.pinHelp == nil)
        let magnitude = StorageWatchContent.size(2 * gib, locale: locale)
        let size = StorageWatchContent.size(4 * gib, locale: locale)
        #expect(lead.accessibilityValue == "Grew by \(magnitude) over 18 hours, 30 minutes, \(size) on disk")
    }

    @Test func partialRootOnlyHeaderShowsThePeriodWhenNoControlOrLeadShowsIt() {
        let row = StorageRow(url: folder, bytes: 4 * gib, change: 2 * gib)
        let content = StorageWatchContent(enabled: true, roots: [folder],
                                          report: report(rows: [row], incomplete: true))
        #expect(content.sortActions.isEmpty)
        let header = content.comparisonSummary(locale: locale, timeZone: .gmt, hasGrowthLead: false)
        #expect(header?.hasPrefix("Partial check · ") == true)
        #expect(header?.hasSuffix(" · 24h") == true)
        let withLead = content.comparisonSummary(locale: locale, timeZone: .gmt, hasGrowthLead: true)
        #expect(withLead?.contains("24h") == false)
        #expect(withLead?.contains("2027") == true)
        #expect(content.readingLabels(for: row, sortedBy: .growth, evidence: content.growthEvidence(now: now),
                                      locale: locale).changePeriod == "over 24h")
    }

    @Test func absentOrInvalidBaselinesNeverShowAComparison() {
        let child = folder.appendingPathComponent("Previews", isDirectory: true)
        let row = StorageRow(url: child, bytes: 4 * gib, change: 2 * gib)
        let unknown = StorageRow(url: child, bytes: 4 * gib, change: nil)
        let reports = [
            report(rows: [row], comparable: false),
            report(rows: [row], interval: 0),
            report(rows: [row], interval: -60),
            report(rows: [row], interval: .infinity),
            report(rows: [unknown]),
        ]
        for report in reports {
            let content = StorageWatchContent(enabled: true, roots: [folder], report: report)
            #expect(content.comparisonWindow == nil)
            #expect(content.sortActions.isEmpty)
            #expect(content.sortLabels(for: .growth, locale: locale).title == "Most growth")
            #expect(content.comparisonSummary(locale: locale, timeZone: .gmt, hasGrowthLead: false) == nil)
            let first = content.readingLabels(for: report.rows[0], sortedBy: .size, locale: locale)
            #expect(first.secondary == nil)
            #expect(first.changePeriod == nil)
            #expect(first.accessibilityValue == "\(first.primary) on disk")
        }
    }

    @Test(arguments: [
        (0.5, "<1s"), (13, "13s"), (59.8, "59s"), (60, "1m"),
        (66_600, "18h 30m"), (86_400, "24h"), (90_000, "25h"), (179_460, "2d 1h 51m"),
    ])
    func elapsedLabelsRepresentShortUnevenAndMultidayMeasurements(seconds: TimeInterval, expected: String) throws {
        let row = StorageRow(url: folder, bytes: 4 * gib, change: 2 * gib)
        let content = StorageWatchContent(report: report(rows: [row], interval: seconds))
        let window = try #require(content.comparisonWindow)
        #expect(window.duration(locale: locale) == expected)
    }

    @Test func dateRangesIncludeSameDayTimesAndBothYearsWhenTheyDiffer() throws {
        let row = StorageRow(url: folder, bytes: 4 * gib, change: 2 * gib)
        let laterToday = StorageWatchContent(report: report(rows: [row], interval: 5_400))
        let sameDay = try #require(laterToday.comparisonWindow)
        let display = sameDay.dateRange(locale: locale, timeZone: .gmt)
        #expect(display.contains("Jan 15"))
        #expect(display.contains("6:30"))
        #expect(display.contains("8:00"))
        let localized = sameDay.dateRange(locale: Locale(identifier: "fr_FR"), timeZone: .gmt)
        #expect(localized.contains("janv."))
        let details = sameDay.details(locale: locale, timeZone: .gmt)
        #expect(details.contains("6:30:00"))
        #expect(details.contains("8:00:00"))

        let spansYears = StorageWatchContent(report: report(rows: [row], interval: 16 * 86_400))
        let acrossYears = try #require(spansYears.comparisonWindow)
        let dated = acrossYears.dateRange(locale: locale, timeZone: .gmt)
        #expect(dated.contains("2026"))
        #expect(dated.contains("2027"))
    }

    @Test func clockChangesUseElapsedHoursAndDisambiguateRepeatedLocalTimes() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let parser = ISO8601DateFormatter()
        let fallStart = try #require(parser.date(from: "2025-11-02T01:30:00-04:00"))
        let fallEnd = try #require(parser.date(from: "2025-11-02T01:30:00-05:00"))
        let repeated = StorageWatchContent.ComparisonWindow(start: fallStart, end: fallEnd)
        #expect(repeated.duration(locale: locale) == "1h")
        #expect(repeated.dateRange(locale: locale, timeZone: zone).contains("GMT-4"))
        #expect(repeated.dateRange(locale: locale, timeZone: zone).contains("GMT-5"))
        #expect(repeated.details(locale: locale, timeZone: zone).contains("GMT-4"))
        #expect(repeated.details(locale: locale, timeZone: zone).contains("GMT-5"))

        let springStart = try #require(parser.date(from: "2025-03-08T09:00:00-05:00"))
        let springEnd = try #require(parser.date(from: "2025-03-09T09:00:00-04:00"))
        let spring = StorageWatchContent.ComparisonWindow(start: springStart, end: springEnd)
        #expect(spring.duration(locale: locale) == "23h")
    }

    @Test func readingsHideStableChangesVisuallyAndKeepThemAvailableToVoiceOver() {
        let unchanged = StorageRow(url: folder, bytes: 5 * gib, change: 0)
        let growing = StorageRow(url: folder, bytes: 5 * gib, change: 2 * gib)
        let shrinking = StorageRow(url: folder, bytes: 5 * gib, change: -2 * gib)
        let unmeasured = StorageRow(url: folder, bytes: 5 * gib, change: nil)
        var content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [unchanged]))
        let current = StorageWatchContent.size(5 * gib, locale: locale)
        let change = StorageWatchContent.change(2 * gib, locale: locale)
        let magnitude = StorageWatchContent.size(2 * gib, locale: locale)
        let stable = content.readingLabels(for: unchanged, sortedBy: .size, locale: locale)
        #expect(stable.primary == current)
        #expect(stable.secondary == nil)
        #expect(stable.accessibilityValue == "\(current) on disk, No change over 24 hours")
        content.report = report(rows: [growing])
        let lead = content.readingLabels(for: growing, sortedBy: .growth, evidence: content.growthEvidence(now: now),
                                         locale: locale)
        #expect(lead.primary == change)
        #expect(lead.secondary == "\(current) on disk")
        #expect(lead.changePeriod == "over 24h")
        #expect(lead.isPinnedForGrowth)
        #expect(lead.accessibilityValue == "Pinned for growth, Grew by \(magnitude) over 24 hours, \(current) on disk")
        let routine = content.readingLabels(for: growing, sortedBy: .size, locale: locale)
        #expect(routine.changePeriod == nil)
        #expect(routine.accessibilityValue == "\(current) on disk, Grew by \(magnitude) over 24 hours")
        let smaller = content.readingLabels(for: shrinking, sortedBy: .size, locale: locale)
        #expect(smaller.accessibilityValue == "\(current) on disk, Decreased by \(magnitude) over 24 hours")
        let first = content.readingLabels(for: unmeasured, sortedBy: .size, locale: locale)
        #expect(first.secondary == nil)
        #expect(first.accessibilityValue == "\(current) on disk")
    }

    @Test func mostGrowthPutsEveryPositiveSubfolderChangeBeforeItsSize() throws {
        let flagged = StorageRow(url: folder.appendingPathComponent("Previews"), bytes: 14 * gib, change: 7 * gib)
        let modest = StorageRow(url: folder.appendingPathComponent("Proxies"), bytes: 12 * gib, change: gib)
        let root = StorageRow(url: folder, bytes: 40 * gib, change: 8 * gib)
        let content = StorageWatchContent(enabled: true, roots: [folder],
                                          report: report(rows: [flagged, modest, root], interval: 66_600))
        let evidence = try #require(content.growthEvidence(now: now))
        #expect(evidence.url == flagged.url)
        for row in [flagged, modest] {
            let magnitude = StorageWatchContent.size(try #require(row.change), locale: locale)
            let size = StorageWatchContent.size(row.bytes, locale: locale)
            let growth = content.readingLabels(for: row, sortedBy: .growth, evidence: evidence, locale: locale)
            #expect(growth.primary == "+\(magnitude)")
            #expect(growth.secondary == "\(size) on disk")
            #expect(growth.changePeriod == nil)
            let isFlagged = row == flagged
            let prefix = isFlagged ? "Pinned for growth, " : ""
            #expect(growth.isPinnedForGrowth == isFlagged)
            #expect(growth.accessibilityValue == "\(prefix)Grew by \(magnitude) over 18 hours, 30 minutes, \(size) on disk")
            let largest = content.readingLabels(for: row, sortedBy: .size, evidence: evidence, locale: locale)
            #expect(largest.primary == size)
            #expect(largest.secondary == "+\(magnitude)")
            #expect(largest.accessibilityValue == "\(size) on disk, Grew by \(magnitude) over 18 hours, 30 minutes")
        }
        let unselectedRoot = content.readingLabels(for: root, sortedBy: .growth, evidence: evidence, locale: locale)
        #expect(unselectedRoot.primary == StorageWatchContent.size(root.bytes, locale: locale))
        #expect(unselectedRoot.changePeriod == nil)
        #expect(!unselectedRoot.isPinnedForGrowth)
    }

    @Test func growthViewKeepsSizeFirstWithoutAComparableIncreaseOrCurrentRootEvidence() throws {
        let root = StorageRow(url: folder, bytes: 14 * gib, change: 7 * gib)
        let stable = StorageRow(url: folder.appendingPathComponent("Stable"), bytes: 3 * gib, change: 0)
        let shrinking = StorageRow(url: folder.appendingPathComponent("Shrinking"), bytes: 3 * gib, change: -gib)
        let unknown = StorageRow(url: folder.appendingPathComponent("New"), bytes: 3 * gib, change: nil)
        var content = StorageWatchContent(enabled: true, roots: [folder], report: report(rows: [root]))
        let oldEvidence = try #require(content.growthEvidence(now: now))
        content.report = report(rows: [root, stable, shrinking, unknown], age: 1)
        let staleRoot = content.readingLabels(for: root, sortedBy: .growth, evidence: oldEvidence, locale: locale)
        #expect(staleRoot.primary == StorageWatchContent.size(root.bytes, locale: locale))
        #expect(staleRoot.changePeriod == nil)
        for row in [stable, shrinking, unknown] {
            let reading = content.readingLabels(for: row, sortedBy: .growth, locale: locale)
            let size = StorageWatchContent.size(row.bytes, locale: locale)
            #expect(reading.primary == size)
            #expect(reading.changePeriod == nil)
            #expect(reading.accessibilityValue.hasPrefix("\(size) on disk"))
            #expect(reading.secondary == (row == shrinking ? StorageWatchContent.change(-gib, locale: locale) : nil))
        }
    }

    @Test func displayChangesUseSignedLocalizedSizesAndDoNotLeakTargetPaths() {
        #expect(StorageWatchContent.size(0, locale: locale).hasPrefix("0"))
        #expect(StorageWatchContent.change(gib, locale: locale).hasPrefix("+"))
        #expect(StorageWatchContent.change(-gib, locale: locale).hasPrefix("−"))
        #expect(StorageWatchContent.change(.min, locale: locale).hasPrefix("−"))
        #expect(StorageWatchContent.change(0, locale: locale) == "No change")
        let target = IslandTarget.usage(.removeFolder(StorageWatchContent.off.target(folder)))
        #expect(JumpLog.describe(target) == "usageControl")
        #expect(!String(reflecting: target).contains(folder.lastPathComponent))
    }

    @MainActor @Test func revealRevalidatesAReadingAfterTheDirectoryIsReplaced() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("bellhop-storage-reveal-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("Home", isDirectory: true)
        let selected = home.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        let checkTime = now
        let allocated = gib
        let storage = StorageWatch(support: directory, home: home, dependencies: .init(
            now: { checkTime }, eligible: { false }, scan: { roots in
                StorageScanResult(rows: roots.map { StorageMeasurement(directory: $0, bytes: allocated) }, incomplete: false)
            }, polls: false))
        let monitoring = MacUsageMonitoring(storage: storage, resources: ResourceWatch { _ in {} },
                                            caches: home.appendingPathComponent("Library/Caches", isDirectory: true))
        monitoring.start()
        defer { monitoring.stop() }
        monitoring.setEnabled(true)
        await monitoring.add(selected)
        monitoring.refresh()
        await storage.waitForScan()
        let row = try #require(monitoring.content.report?.rows.first)
        let target = monitoring.content.target(row.url, reading: true)
        #expect(await monitoring.reveal(target)?.path == selected.path)

        let moved = home.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.moveItem(at: selected, to: moved)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        #expect(await monitoring.reveal(target) == nil)
        #expect(monitoring.content.issue != nil)
        #expect(monitoring.content.report?.rows.contains(where: { $0.url == row.url }) != true)
    }

    private func concern(_ report: StorageReport) -> MacUsageConcern? {
        MacUsageConcern.current(resource: nil, report: report, now: now)
    }

    private func report(rows: [StorageRow], age: TimeInterval = 0, incomplete: Bool = false,
                        comparable: Bool = true, interval: TimeInterval = 86_400) -> StorageReport {
        let checked = now.addingTimeInterval(-age)
        return StorageReport(checkedAt: checked, rows: rows, incomplete: incomplete,
                             previousCheckedAt: comparable ? checked.addingTimeInterval(-interval) : nil)
    }
}
