import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct SnapshotClockTests {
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
        let tree = AgentTreeLayout(session: session, disclosure: try #require(waiting.tree))
        #expect(tree.summaryText == "1 waiting · 5 working")
        #expect(tree.rows.filter { $0.state == "Waiting" }.map(\.id) == ["tests"])
        #expect(RowText.activity(session).text == "test-coverage asks: Allow Bash?")

        let closed = try #require(shots.first { $0.name == "15-codex-agents-waiting-closed" })
        let closedSession = try #require(closed.store.sessions["tree"])
        let closedTree = AgentTreeLayout(session: closedSession, disclosure: .init())
        #expect(closedTree.summaryText == "1 waiting · 5 working")
        #expect(closedTree.rows.isEmpty)

        let stale = try #require(shots.first { $0.name == "15-codex-agents-possibly-stale" })
        let staleSession = try #require(stale.store.sessions["tree"])
        let freshness = SessionReadout.freshness(at: staleSession.updatedAt, now: clock)
        #expect(RowText.sessionAge(freshness) == "31m")
        #expect(staleSession.possiblyStaleApproval && staleSession.attentionFrom == "ux")
        let staleTree = AgentTreeLayout(session: staleSession, disclosure: try #require(stale.tree))
        #expect(staleTree.summaryText == "1 waiting (1 possibly stale) · 5 working")
        let staleWorker = try #require(staleTree.rows.first { $0.id == "ux" })
        #expect(staleWorker.name == "interface-accessibility-and-keyboard-navigation-review")
        let staleWorkerStarted = try #require(staleWorker.startedAt)
        #expect(Elapsed.format(clock.timeIntervalSince(staleWorkerStarted)) == "30m")
        #expect(staleWorker.stateText == "Waiting · Possibly stale")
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
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        for shot in shots {
            #expect(shot.island(ui: IslandUI()).referenceDate == clock)
        }
    }
}
