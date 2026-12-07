import Foundation
import Testing
@testable import Bellhop

@Suite @MainActor struct SnapshotClockTests {
    @Test func bothAgentTreeShotsUseTheFixtureClockForElapsedTime() throws {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try Snapshot.demoAgentTreeStore(now: clock)
        let history = HistoryStore(preview: [])
        let shots = Snapshot.agentTreeShots(store: store, history: history, referenceDate: clock)
        #expect(shots.map(\.name) == ["15-codex-agents", "15-codex-agents-expanded"])
        #expect(shots.map { $0.tree?.openSessions["tree"] != nil } == [false, true])

        var parentTimes: [String] = []
        for shot in shots {
            let view = shot.island(ui: IslandUI())
            let now = try #require(view.referenceDate)
            #expect(now == clock)
            let session = try #require(view.store.sessions["tree"])
            parentTimes.append(Elapsed.format(now.timeIntervalSince(session.phaseSince)))
        }
        #expect(parentTimes == ["4m", "4m"])
    }

    @Test func everyNewTaskShotUsesTheUsageFixtureClock() {
        let shots = Snapshot.newTaskShots(store: SessionStore(), history: HistoryStore(preview: []))
        #expect(shots.map(\.name) == ["13-new-task", "13-new-task-recovery", "13-new-task-claude-off"])
        #expect(shots.map(\.recovery) == [nil, .tabUnavailable, nil])
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        for shot in shots {
            #expect(shot.island(ui: IslandUI()).referenceDate == clock)
        }
    }
}
