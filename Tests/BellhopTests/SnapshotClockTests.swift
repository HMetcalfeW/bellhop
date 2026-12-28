import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct SnapshotClockTests {
    @Test(arguments: [0.0, 75.0])
    func navigationFixturesUseTheSameClockForEventsAndDisplay(offset: TimeInterval) throws {
        let fixtures = soundTempDir("snapshot-clock")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let clock = Snapshot.fixtureDate.addingTimeInterval(offset)
        let (shots, full, recent) = try Snapshot.fixtures(now: clock, root: fixtures)
        #expect(shots.allSatisfy { $0.referenceDate == clock })

        for (name, id, updatedAgo) in [("11-peek-long-title", "l1", 20.0), ("17-peek-smart-long-title", "m4", 15.0)] {
            let shot = try #require(shots.first { $0.name == name })
            #expect(shot.peek == id)
            let view = shot.island(ui: IslandUI())
            let now = try #require(view.referenceDate)
            let session = try #require(view.store.sessions[id])
            #expect(session.displayTitle == Snapshot.longTitle)
            #expect(now.timeIntervalSince(session.startedAt) == 9 * 60)
            #expect(Elapsed.format(now.timeIntervalSince(session.updatedAt)) == "\(Int(updatedAgo))s")
        }

        let sameFolder = try #require(shots.first { $0.name == "11-peek-same-folder-long-title" })
        let peers = sameFolder.store.ordered
        #expect(peers.count == 4)
        let ages: [(id: String, seconds: TimeInterval, label: String)] = [
            ("f1", 12_120, "3h22"), ("f2", 9_840, "2h44"),
            ("f3", 8_640, "2h24"), ("f4", 8_610, "2h23"),
        ]
        for (id, seconds, label) in ages {
            let session = try #require(sameFolder.store.sessions[id])
            #expect(sameFolder.referenceDate.timeIntervalSince(session.startedAt) == seconds)
            #expect(Elapsed.format(sameFolder.referenceDate.timeIntervalSince(session.phaseSince)) == label)
        }
        let tags = RowLabels(peers, timeZone: TimeZone(secondsFromGMT: 0)!, locale: Locale(identifier: "en_GB")).tags
        let firstStart = offset == 0 ? "08:02" : "08:03"
        let secondStart = offset == 0 ? "08:40" : "08:41"
        #expect(tags["f1"] == "started \(firstStart)")
        #expect(tags["f2"] == "started \(secondStart)")
        #expect(tags["f3"]?.hasPrefix("id ") == true)
        #expect(tags["f4"]?.hasPrefix("id ") == true)

        let liveRecovery = try #require(shots.first { $0.name == "11-jump-recovery-closed" })
        let recentRecovery = try #require(shots.first { $0.name == "12-recent-recovery" })
        #expect(liveRecovery.recovery == .codexTerminalClosed && !liveRecovery.recentRecovery)
        #expect(recentRecovery.recovery == .codexCommandMissing && recentRecovery.recentRecovery)
        #expect(liveRecovery.store === full && recentRecovery.history === recent)
        let entries = recentRecovery.history.entries
        let historyUI = IslandUI()
        let historyView = recentRecovery.island(ui: historyUI)
        #expect(historyView.referenceDate == clock)
        #expect(entries.prefix(2).map {
            HistoryRow(entry: $0, entries: entries, ui: historyUI, referenceDate: historyView.referenceDate).relativeAge
        } == ["12m ago", "3h ago"])
        let live = try #require(liveRecovery.store.sessions["d1"])
        #expect(clock.timeIntervalSince(live.startedAt) == 20 * 60)
        let child = try #require(RowText.children(live, includeRunningAgents: false).items.first { $0.id == "s:sh1" })
        let childElapsed = ChildLine(session: live, referenceDate: liveRecovery.referenceDate).childView(for: child).elapsed
        let childClock = try #require(childElapsed.referenceDate)
        #expect(childClock == clock)
        #expect(Elapsed.format(childClock.timeIntervalSince(childElapsed.since)) == "40s")
        #expect(!StatusItemContent.make(full.ordered, now: clock).isIdle)
    }

    @Test(arguments: [0.0, 75.0])
    func approvalAndAppearanceFixturesKeepTheirRelativeTimes(offset: TimeInterval) throws {
        let fixtures = soundTempDir("snapshot-clock")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let clock = Snapshot.fixtureDate.addingTimeInterval(offset)
        let catalog = try Snapshot.fixtures(now: clock, root: fixtures).shots
        let realNotch = try #require(catalog.first { $0.name == "17-approval-real-notch" })
        #expect(realNotch.approval?.notch == ApprovalDemo.realNotch.notch)
        let statusItem = Snapshot.approvalStatusItemShot(now: clock, privacy: .details)
        for shot in [realNotch, statusItem] {
            let view = shot.island(ui: IslandUI())
            let now = try #require(view.referenceDate)
            let approval = shot.approvalDisplay()
            let requestedAt = try #require(approval.since["r0"])
            let session = try #require(view.store.sessions["p1"])
            #expect(now == clock)
            #expect(approval.armed && approval.waiting == ["p1"])
            #expect(requestedAt == session.updatedAt)
            #expect(Elapsed.format(now.timeIntervalSince(requestedAt)) == "12s")
            #expect(now.timeIntervalSince(session.startedAt) == 15 * 60)
        }

        let queue = try #require(catalog.first { $0.name == ApprovalDemo.queue.fileName })
        let ui = IslandUI()
        ui.mode = queue.mode
        ui.approval = queue.approvalDisplay()
        let sessions = queue.store.ordered
        let presentation = ApprovalListPresentation(ui, sessions: sessions)
        let block = ApprovalBlock(ui: ui, sessions: sessions, display: ui.approval, presentation: presentation,
                                  jumpOrder: sessions.map(\.id), referenceDate: queue.island(ui: ui).referenceDate)
        let labels = RowLabels(sessions)
        let open = try #require(ui.approval.open)
        let stub = try #require(presentation.stubs.first { $0.id == "r2" })
        let cardElapsed = try #require(block.card(for: open, labels: labels).elapsed)
        let stubElapsed = try #require(block.stubRow(for: stub, labels: labels).elapsed)
        for (elapsed, expected) in [(cardElapsed, "40s"), (stubElapsed, "31s")] {
            let now = try #require(elapsed.referenceDate)
            #expect(now == clock)
            #expect(Elapsed.format(now.timeIntervalSince(elapsed.since)) == expected)
        }

        let appearance = Snapshot.appearanceStore(now: clock)
        #expect(appearance.ordered.filter { $0.id.hasPrefix("surface-") }.count == 10)
        let firstSurface = try #require(appearance.sessions["surface-0"])
        let approval = ApprovalDemo.realNotch.display(sessions: appearance.ordered, at: clock)
        #expect(clock.timeIntervalSince(firstSurface.startedAt) == 30)
        #expect(approval.since["r0"] == appearance.sessions["p1"]?.updatedAt)

        let usage = Snapshot.demoUsage(.staleAgy, now: clock, nearLimit: true, support: fixtures)
        let claude = usage.summary(for: .claude, now: clock)
        let window = try #require(claude.windows.first)
        #expect(claude.status == .fresh)
        #expect(UsageLabel.window(window, now: clock).full == "5h 8% left · resets in 2h 25m")
        let agy = usage.summary(for: .agy, now: clock)
        #expect(agy.status == .stale)
        #expect(UsageLabel.detail(agy, now: clock) == "Stale · 1h ago")
    }

    @Test func expandedUsageFixturesOfferThisMacAndOnlyShowPlanUsageWhenEnabled() throws {
        let fixtures = soundTempDir("snapshot-usage")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let clock = Snapshot.fixtureDate
        let shots = try Snapshot.fixtures(now: clock, root: fixtures).shots
        for demo in Snapshot.UsageDemo.allCases {
            let name = "14-expanded-usage-\(demo.rawValue)"
            let shot = try #require(shots.first { $0.name == name })
            let ui = IslandUI()
            shot.prepareUsage(ui, support: fixtures)
            let usage = try #require(ui.taskUsage)
            #expect(ui.usagePage != nil, "\(name) offers This Mac")
            #expect(UsagePanel.providers(usage, now: clock).map(\.source) == demo.sources, "\(name)")
            #expect(UsageStrip.showsPlan(usage, now: clock) == (demo != .none), "\(name)")
        }
    }

    @Test func planFixtureShowsCurrentQuotasForAllThreeProviders() throws {
        let fixtures = soundTempDir("snapshot-usage")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let clock = Snapshot.fixtureDate.addingTimeInterval(75)
        let panel = Snapshot.usageReadingsPanel(now: clock, support: fixtures)
        #expect(panel.now == clock)
        #expect(!panel.showsMacResources && panel.resourceSnapshot == nil)
        #expect(panel.usage.stripLines(now: clock) == [.claude, .codex, .agy])
        #expect(UsageSource.allCases.allSatisfy { panel.usage.summary(for: $0, now: clock).status == .fresh })

        let agy = panel.usage.summary(for: .agy, now: clock)
        #expect(agy.quotaSeenAt == clock.addingTimeInterval(-120))
        #expect(agy.windows.map(\.minutes) == [300, 10_080])
        #expect(agy.windows.map(\.remainingPercent) == [48, 74])
        #expect(agy.windows.map(\.resetsAt) == [clock.addingTimeInterval(10_200), clock.addingTimeInterval(345_600)])
    }

    @Test func macOverviewFixtureShowsResourceReadingsForAllThreeAgents() throws {
        let agents = try #require(Snapshot.macOverviewReading.agents)
        #expect(agents.map(\.agent) == [.claude, .codex, .agy])
        #expect(agents.allSatisfy { ($0.cpu ?? 0) > 0 && ($0.memory ?? 0) > 0 && ($0.diskIO ?? 0) > 0 })
        #expect(agents.compactMap(\.diskIO).reduce(0, +) == 100)
    }

    @Test func storageFixtureReservesExpandedSpaceAndHonorsTheShortScreenCap() {
        let now = Snapshot.fixtureDate
        let usage = Snapshot.demoUsage(.threeLines, now: now, support: TestEnv.support)
        let expanded = Snapshot.storageShotUI(usage: usage, content: .off, reading: Snapshot.macOverviewReading,
                                              concern: .folderGrowth, sort: .growth, onGlance: false, now: now)
        #expect(expanded.destination == .macResources && expanded.usageStorageExpanded)
        #expect(expanded.usageStorageSort == .growth)
        #expect(Metrics.usageDetailHeight(expanded, now: now) == Metrics.usagePageHeight)

        expanded.availableSettingsHeight = 233
        #expect(Metrics.usageDetailHeight(expanded, now: now) == 233 - Metrics.footer)

        let glance = Snapshot.storageShotUI(usage: usage, content: .off, reading: Snapshot.macOverviewReading,
                                            concern: .folderGrowth, sort: .growth, onGlance: true, now: now)
        #expect(glance.destination == .glance && !glance.usageStorageExpanded)
        #expect(glance.usageConcern(now: now) == .folderGrowth)
    }

    /// The clock is years before both the fixture date and any real run of this test, so a sample
    /// stamped from either one lands in its future.
    @Test func everySampleTimeComesFromThePassedClock() throws {
        let fixtures = soundTempDir("snapshot-clock")
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let clock = Date(timeIntervalSince1970: 1_000_000_000)
        var shots = try Snapshot.fixtures(now: clock, root: fixtures).shots
        shots.append(Snapshot.approvalStatusItemShot(now: clock, privacy: .details))

        var strays: Set<String> = []
        var checked = (sessions: 0, history: 0, approvals: 0)
        func check(_ name: String, _ label: String, _ date: Date) {
            guard date != .distantPast, !(0...(60 * 86_400)).contains(clock.timeIntervalSince(date)) else { return }
            strays.insert("\(name): \(label)")
        }
        func check(_ name: String, _ store: SessionStore) {
            for s in store.sessions.values {
                checked.sessions += 1
                var times = [("started", s.startedAt), ("updated", s.updatedAt), ("phase", s.phaseSince)]
                times += [("prompt", s.lastPromptAt), ("questions", s.openQuestions?.since)]
                    .compactMap { label, date in date.map { (label, $0) } }
                times += s.questionRequests.map { ("question", $0.at) }
                times += s.subagents.flatMap { [("agent", $0.startedAt), ("agent seen", $0.lastSeenAt)] }
                times += s.shells.map { ("shell", $0.startedAt) }
                for (label, date) in times { check(name, "\(s.id) \(label)", date) }
            }
        }
        for shot in shots {
            let ui = IslandUI()
            shot.questions?.prepare(ui, store: shot.store, now: clock)
            _ = shot.signals?.prepare(ui, sessions: shot.store, now: clock, support: fixtures)
            check(shot.name, shot.store)
            for entry in shot.history.entries {
                checked.history += 1
                check(shot.name, "\(entry.id) history", entry.lastActive)
            }
            for (id, since) in shot.approvalDisplay().since {
                checked.approvals += 1
                check(shot.name, "\(id) approval", since)
            }
        }
        check("glance", Snapshot.glanceStore(now: clock))
        check("appearance", Snapshot.appearanceStore(now: clock))
        #expect(strays.sorted() == [])
        #expect(checked.sessions > 0 && checked.history > 0 && checked.approvals > 0)
    }

    @Test func theMenuBarClockIsWrittenOnce() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Bellhop")
        var literals: [String] = []
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            literals += text.matches(of: #/"(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) \d{1,2}:\d{2}/#).map { String($0.output) }
        }
        #expect(literals == ["\"\(Snapshot.Backdrop.clockLabel)"])
    }

    @Test(arguments: [
        ("UTC", "en_US", ["12m ago", "3h ago", "yesterday", "Tue", "Jan 3"]),
        ("Pacific/Honolulu", "en_US", ["12m ago", "3h ago", "Wed", "Tue", "Jan 3"]),
        ("Pacific/Auckland", "en_US", ["12m ago", "3h ago", "Thu", "Wed", "Jan 4"]),
        ("UTC", "fr_FR", ["12m ago", "3h ago", "yesterday", "mar.", "janv. 3"]),
    ])
    func historyDatesFollowTheZoneAndLocaleGiven(zone: String, locale: String, expected: [String]) throws {
        let timeZone = try #require(TimeZone(identifier: zone))
        let dates = Snapshot.demoHistory(now: Snapshot.fixtureDate).prefix(5).map(\.lastActive)
        #expect(dates.map {
            HistoryRow.relative($0, now: Snapshot.fixtureDate, timeZone: timeZone, locale: Locale(identifier: locale))
        } == expected)
    }

    @Test func historyDatesFollowTheMacByDefault() {
        #expect(RowLabels.dayTimeZone == .autoupdatingCurrent)
        #expect(RowLabels.dayLocale == .autoupdatingCurrent)
    }

    @Test func agentTreeShotsUseTheFixtureClockForElapsedTime() throws {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try Snapshot.demoAgentTreeStore(now: clock)
        let waitingStore = try Snapshot.demoAgentTreeStore(now: clock, wait: .live)
        let staleWaitingStore = try Snapshot.demoAgentTreeStore(now: clock, wait: .possiblyStale)
        let history = HistoryStore(preview: [])
        let shots = Snapshot.agentTreeShots(store: store, waitingStore: waitingStore, staleWaitingStore: staleWaitingStore,
                                           history: history, referenceDate: clock)
        #expect(shots.map(\.name) == [
            "15-codex-agents", "15-codex-agents-expanded", "15-codex-agents-iris", "15-codex-agents-waiting",
            "15-codex-agents-waiting-closed", "15-codex-agents-possibly-stale",
        ])
        #expect(shots.map { $0.tree?.openSessions["tree"] != nil } == [false, true, true, true, false, true])
        #expect(shots.map { $0.appearance.palette } == [.classic, .classic, .iris, .classic, .classic, .classic])

        var parentTimes: [String] = []
        for shot in shots {
            let view = shot.island(ui: IslandUI())
            let now = try #require(view.referenceDate)
            #expect(now == clock)
            let session = try #require(view.store.sessions["tree"])
            parentTimes.append(Elapsed.format(now.timeIntervalSince(session.phaseSince)))
        }
        #expect(parentTimes == ["4m", "4m", "4m", "15s", "15s", "4m"])

        let iris = try #require(shots.first { $0.name == "15-codex-agents-iris" })
        #expect(iris.mode == .expanded)
        let irisSession = try #require(iris.store.sessions["tree"])
        let irisTree = AgentTreeLayout(session: irisSession, disclosure: try #require(iris.tree))
        #expect(Set(irisTree.rows.filter(\.isOpen).map(\.id)) == ["review", "tests", "fixtures", "ux"])
        let fixtures = try #require(irisTree.rows.first { $0.id == "fixtures" })
        #expect(fixtures.detailText.contains("gpt-6.2-sol-experimental-preview-2026"))
        #expect(fixtures.name == "parser-fixtures")
        let ux = try #require(irisTree.rows.first { $0.id == "ux" })
        #expect(ux.detailText.contains("gpt-6.2-sol"))

        let waiting = try #require(shots.first { $0.name == "15-codex-agents-waiting" })
        let session = try #require(waiting.store.sessions["tree"])
        let tree = AgentTreeLayout(session: session, disclosure: try #require(waiting.tree), showsPendingReview: true)
        #expect(tree.summaryText == "1 agent pending review · 5 working")
        #expect(tree.rows.filter { $0.state == "Pending review" }.map(\.id) == ["tests"])
        #expect(RowText.activity(session).text == "test-coverage asks: Allow Bash?")

        let closed = try #require(shots.first { $0.name == "15-codex-agents-waiting-closed" })
        let closedSession = try #require(closed.store.sessions["tree"])
        let closedTree = AgentTreeLayout(session: closedSession, disclosure: .init(), showsPendingReview: true)
        #expect(closedTree.summaryText == "1 agent pending review · 5 working")
        #expect(closedTree.rows.isEmpty)

        let stale = try #require(shots.first { $0.name == "15-codex-agents-possibly-stale" })
        let staleSession = try #require(stale.store.sessions["tree"])
        let freshness = SessionReadout.freshness(at: staleSession.updatedAt, now: clock)
        #expect(RowText.sessionAge(freshness) == "31m")
        #expect(staleSession.possiblyStaleApproval && staleSession.attentionFrom == "ux")
        let staleTree = AgentTreeLayout(session: staleSession, disclosure: try #require(stale.tree),
                                        showsPendingReview: true)
        #expect(staleTree.summaryText == "1 agent pending review (1 possibly stale) · 5 working")
        let staleWorker = try #require(staleTree.rows.first { $0.id == "ux" })
        #expect(staleWorker.name == "interface-accessibility-and-keyboard-navigation-review")
        let staleWorkerStarted = try #require(staleWorker.startedAt)
        #expect(Elapsed.format(clock.timeIntervalSince(staleWorkerStarted)) == "30m")
        #expect(staleWorker.stateText == "Pending review · Possibly stale")
        #expect(staleWorker.isOpen)
    }

    @Test func signalShotsProjectOnlyTheIntendedRows() throws {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let support = soundTempDir("signal-shots")
        defer { try? FileManager.default.removeItem(at: support) }
        for demo in Snapshot.SignalDemo.allCases {
            let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
            let ui = IslandUI()
            ui.mode = demo.mode
            let external = demo.prepare(ui, sessions: store, now: clock, support: support)
            let snapshot = external.activeSnapshot()
            let signals = PinnedSignals.make(ui, snapshot: snapshot)
            let brief = ReturnBriefPresentation.make(ui, store: store, snapshot: snapshot)

            switch demo {
            case .collapsed:
                #expect(store.ordered.isEmpty && signals.count == 1)
                #expect(ui.notch == ApprovalDemo.realNotch.notch)
            case .crowded:
                #expect(demo.mode == .collapsed)
                #expect(ui.notch.width == 200 && ui.notch.height == 32)
                #expect(RowText.wingCount(store.ordered) == .init(count: 12, phase: .working, pulses: false))
                #expect(!ui.notices.isEmpty && signals.count == 12)
            case .pinned, .disclosed, .detailed:
                #expect(brief.isEmpty && signals.pinned.count == 4 && signals.hasDisclosure)
                #expect(ui.destination == .signals)
                #expect(signals.indicatorCount == 2)
                #expect(signals.shownPinned.count == (demo == .disclosed ? 4 : 3))
                #expect(signals.pinned.compactMap(\.date) == [
                    clock.addingTimeInterval(-60 * 60), clock.addingTimeInterval(-53 * 60),
                    clock.addingTimeInterval(-12 * 60), clock.addingTimeInterval(-12 * 60),
                ])
                #expect(signals.pinned.count { $0.signal.detailOpen } == (demo == .detailed ? 1 : 0))
                if demo == .detailed { #expect(ui.appearance.preferences.palette == .iris) }
            case .returnBrief, .returnClassic, .returnFocus:
                #expect(brief.duration == 47 * 60)
                #expect(store.sessions["running"]?.phase == .working)
                #expect(brief.rows.map(\.kind) == [.failed, .completed, .signal])
                #expect(brief.question?.newCount == 2 && brief.question?.openCount == 3)
                #expect(signals.pinned.map { $0.signal.receipt.key.id } == ["pr:43", "pr:44", "pr:45", "pr:42"])
                #expect(signals.indicatorCount == 2)
                let askingID = try #require(brief.question?.entry.sessionID)
                let asking = try #require(store.sessions[askingID])
                #expect(ui.taskUsage?.estimatedCostLabel(for: asking) != nil)
                #expect(brief.costSummary(ui, sessions: store.ordered)?.coverage == "1 of 5 sessions")
            case .returnSessionDetails:
                #expect(brief.isEmpty && ui.briefInspectionShowing)
                #expect(store.sessions["running"]?.phase == .working)
                #expect(ui.returnBrief.inspection?.id == "failed")
                let session = try #require(store.sessions["failed"])
                let details = try #require(ui.sessionDetails[session.id])
                #expect(SessionReadout.detailLines(for: session).first?.text.hasSuffix("The test suite never started.") == true)
                #expect(details.detailCapacity == 1)
                #expect(details == SessionDetailLayout(session: session, now: clock))
            }
        }
    }

    @Test func headerPinAccessibilityLabelIncludesActiveAndMarkedCountsIndependently() {
        var header = HeaderBar(ui: IslandUI(), sessions: [], signalCount: 4, markedSignals: 2)
        #expect(header.pinnedSignalsAccessibilityLabel == "Pinned Signals, 4 active, 2 marked")
        header.signalCount = 5
        #expect(header.pinnedSignalsAccessibilityLabel == "Pinned Signals, 5 active, 2 marked")
        header.markedSignals = 0
        #expect(header.pinnedSignalsAccessibilityLabel == "Pinned Signals, 5 active, 0 marked")
    }

    @Test func everyNewTaskShotUsesTheUsageFixtureClock() {
        let shots = Snapshot.newTaskShots(store: SessionStore(), history: HistoryStore(preview: []))
        let pickerShots = NewTaskDemo.allCases.filter { $0 != .codexDefault }.map(\.fileName)
        #expect(shots.map(\.name) == ["13-new-task", "13-new-task-recovery", "13-new-task-claude-off"] + pickerShots)
        #expect(shots.map(\.recovery) == [nil, .tabUnavailable] + Array(repeating: nil, count: 1 + pickerShots.count))
        #expect(shots.dropFirst(3).map(\.newTaskState) == NewTaskDemo.allCases.filter { $0 != .codexDefault })
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!
        formatter.dateFormat = "EEE HH:mm"
        #expect(formatter.string(from: Snapshot.fixtureDate) == Snapshot.Backdrop.clockLabel)
        #expect(shots.allSatisfy { $0.island(ui: IslandUI()).referenceDate == Snapshot.fixtureDate })
    }
}
