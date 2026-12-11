import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The app target declares its own `Harness`, so these tests use `AgentHarness`, which is
// `BellhopSupport.Harness` under a name that cannot clash.

/// Stands in for the hook binary: records every read and lets the test answer it.
final class FakeHarnessRunner {
    var calls: [(executable: String, args: [String])] = []
    private var pending: [(Int32, String) -> Void] = []

    var runner: HarnessSettingsStore.Runner {
        { executable, args, completion in
            self.calls.append((executable, args))
            self.pending.append(completion)
        }
    }

    func answer(_ index: Int, _ code: Int32, _ output: String = "") {
        guard pending.indices.contains(index) else {
            Issue.record("no read \(index): the store started \(pending.count)")
            return
        }
        pending[index](code, output)
    }
}

/// A clock the test moves by hand.
final class StoreClock {
    var date = Date(timeIntervalSince1970: 2_000_000)
    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
}

func harnessJSON(_ snapshot: HarnessSnapshot) -> String {
    String(decoding: (try? JSONEncoder().encode(snapshot)) ?? Data(), as: UTF8.self)
}

private func makeStore(_ fake: FakeHarnessRunner, _ clock: StoreClock = StoreClock()) -> HarnessSettingsStore {
    HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner, now: { clock.date })
}

private func snapshot(_ harness: AgentHarness, version: String = "sha256:one") -> HarnessSnapshot {
    HarnessSnapshot(harness: harness, version: version,
                    readings: [HarnessReading(id: "\(harness.rawValue).model", value: .string("m"), origin: .user)])
}

@Suite struct HarnessSettingsStoreInertTests {
    @Test func aStoreBuiltWithNoRunnerRunsNothingAndStaysIdle() {
        let store = HarnessSettingsStore()
        var changes = 0
        store.onChange = { changes += 1 }
        for harness in AgentHarness.allCases {
            store.refresh(harness, cwd: "/work", force: true, models: true)
            store.refresh(harness, cwd: nil)
            #expect(store.load(harness) == .idle)
        }
        #expect(store.loads.isEmpty)
        #expect(store.last.isEmpty)
        #expect(changes == 0)
    }

    @Test func eachInertStoreIsItsOwnSoOnChangeIsNotShared() {
        let one = HarnessSettingsStore.inert, two = HarnessSettingsStore.inert
        #expect(one !== two)
    }

    @Test func aDemoStoreHoldsItsLoadsAndStillRunsNothing() {
        let claude = snapshot(.claude), codex = snapshot(.codex, version: "sha256:two")
        let store = HarnessSettingsStore(demo: [.claude: .loaded(claude), .codex: .failed(.noAnswer)],
                                         kept: [.codex: codex])
        #expect(store.load(.claude) == .loaded(claude))
        #expect(store.load(.codex) == .failed(.noAnswer))
        #expect(store.last[.claude] == claude)
        #expect(store.last[.codex] == codex)
        store.refresh(.codex, cwd: nil, force: true, models: true)
        #expect(store.load(.codex) == .failed(.noAnswer), "a demo store has no runner")
    }

    @Test func aDemoLoadOfLoadingOrFailedHoldsNoSnapshot() {
        let store = HarnessSettingsStore(demo: [.claude: .loading, .codex: .failed(.noProgram)])
        #expect(store.last.isEmpty)
    }
}

@Suite struct HarnessSettingsStoreReadTests {
    @Test func aRefreshRunsTheHookBinaryAndPublishesTheSnapshot() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        var changes = 0
        store.onChange = { changes += 1 }
        #expect(store.load(.claude) == .idle)
        store.refresh(.claude, cwd: nil)
        #expect(fake.calls.count == 1)
        #expect(fake.calls[0].executable == "/fake/bellhop-hook")
        #expect(fake.calls[0].args == ["harness-config", "read", "claude"])
        #expect(store.load(.claude) == .loading)
        #expect(store.last[.claude] == nil)
        let good = snapshot(.claude)
        fake.answer(0, 0, harnessJSON(good))
        #expect(store.load(.claude) == .loaded(good))
        #expect(store.last[.claude] == good)
        #expect(changes == 2, "loading, then loaded")
    }

    @Test(arguments: [
        (AgentHarness.claude, String?.none, false, ["harness-config", "read", "claude"]),
        (.claude, "/Users/you/work", false, ["harness-config", "read", "claude", "--cwd", "/Users/you/work"]),
        (.codex, nil, false, ["harness-config", "read", "codex"]),
        (.codex, nil, true, ["harness-config", "read", "codex", "--models"]),
        (.codex, "/Users/you/work", true, ["harness-config", "read", "codex", "--cwd", "/Users/you/work", "--models"]),
        // Claude has no model list, so `--models` is never sent for it.
        (.claude, nil, true, ["harness-config", "read", "claude"]),
    ])
    func theArgumentsFollowTheReadContract(_ harness: AgentHarness, _ cwd: String?, _ models: Bool, _ expected: [String]) {
        let fake = FakeHarnessRunner()
        makeStore(fake).refresh(harness, cwd: cwd, force: true, models: models)
        #expect(fake.calls.map(\.args) == [expected])
    }

    @Test(arguments: [
        (Int32(3), HarnessSettingsStore.Failure.unparsable), (4, .noProgram), (5, .noAnswer), (6, .unreadable),
        (1, .other), (2, .other), (9, .other), (127, .other), (-1, .other),
    ])
    func eachExitMapsToItsFailure(_ code: Int32, _ failure: HarnessSettingsStore.Failure) {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.codex, cwd: nil)
        fake.answer(0, code, "ignored")
        #expect(store.load(.codex) == .failed(failure))
    }

    @Test func exitZeroWithOutputThatDoesNotDecodeFails() {
        let good = harnessJSON(snapshot(.claude))
        let wrongHarness = harnessJSON(snapshot(.codex))
        var wrongVersion = snapshot(.claude)
        wrongVersion.v = 2
        let outputs = ["", "not json", "{}", wrongHarness, harnessJSON(wrongVersion),
                       String(repeating: " ", count: HarnessContract.maxSnapshotBytes) + good]
        for output in outputs {
            let fake = FakeHarnessRunner()
            let store = makeStore(fake)
            store.refresh(.claude, cwd: nil)
            fake.answer(0, 0, output)
            #expect(store.load(.claude) == .failed(.other))
            #expect(store.last[.claude] == nil)
        }
    }

    @Test func aFailureKeepsTheLastGoodSnapshot() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        let good = snapshot(.codex)
        store.refresh(.codex, cwd: nil)
        fake.answer(0, 0, harnessJSON(good))
        store.refresh(.codex, cwd: nil, force: true)
        #expect(store.load(.codex) == .loading)
        #expect(store.last[.codex] == good, "kept through a refresh")
        fake.answer(1, 5)
        #expect(store.load(.codex) == .failed(.noAnswer))
        #expect(store.last[.codex] == good, "kept through a failure")
    }

    @Test func eachHarnessKeepsItsOwnState() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.claude, cwd: nil)
        store.refresh(.codex, cwd: nil)
        fake.answer(1, 4)
        #expect(store.load(.claude) == .loading)
        #expect(store.load(.codex) == .failed(.noProgram))
        fake.answer(0, 0, harnessJSON(snapshot(.claude)))
        #expect(store.load(.codex) == .failed(.noProgram))
        #expect(store.last[.claude]?.harness == .claude)
    }

    @Test func aSlowOlderReplyIsDropped() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.claude, cwd: nil)
        store.refresh(.claude, cwd: "/work", force: true)
        let old = snapshot(.claude, version: "sha256:old"), fresh = snapshot(.claude, version: "sha256:fresh")
        fake.answer(0, 0, harnessJSON(old))
        #expect(store.load(.claude) == .loading, "the first read was superseded")
        #expect(store.last[.claude] == nil)
        fake.answer(1, 0, harnessJSON(fresh))
        #expect(store.load(.claude) == .loaded(fresh))
        fake.answer(0, 6)
        #expect(store.load(.claude) == .loaded(fresh), "a late failure of the old read changes nothing")
    }

    @Test func aReplyAfterTheStoreIsGoneIsHarmless() {
        let fake = FakeHarnessRunner()
        var store: HarnessSettingsStore? = makeStore(fake)
        store?.refresh(.claude, cwd: nil)
        store = nil
        fake.answer(0, 0, harnessJSON(snapshot(.claude)))
        #expect(store == nil)
    }

    @Test func decodeAcceptsOnlyTheHarnessAskedFor() {
        let text = harnessJSON(snapshot(.codex))
        #expect(HarnessSettingsStore.decode(text, expecting: .codex)?.harness == .codex)
        #expect(HarnessSettingsStore.decode(text, expecting: .claude) == nil)
        #expect(HarnessSettingsStore.decode("[]", expecting: .codex) == nil)
    }

    @Test func theSnapshotOfTheContractsExampleDecodes() {
        let text = #"""
        {"v":1,"harness":"codex","version":"sha256:9f2c","cwd":"/Users/you/work/site",
         "files":[{"layer":"project","path":"/Users/you/work/site/.codex/config.toml","state":"ok"}],
         "readings":[{"id":"codex.model","value":{"string":"gpt-6.2-sol"},"origin":"project",
                      "layers":[{"layer":"project","value":{"string":"gpt-6.2-sol"},"ignored":false}],"locked":false}],
         "models":[{"id":"gpt-6.2-sol","name":"GPT-6.2-Sol","efforts":["low"],"defaultEffort":"low",
                    "tiers":[{"id":"fast","name":"Fast"}],"isDefault":true}],
         "profiles":[{"id":":workspace","allowed":true}],
         "requirements":{"allowedWebSearchModes":["disabled"]},"blind":[]}
        """#
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.codex, cwd: nil, force: true, models: true)
        fake.answer(0, 0, text)
        guard case .loaded(let loaded) = store.load(.codex) else { Issue.record("not loaded"); return }
        #expect(loaded.models.first?.name == "GPT-6.2-Sol")
        #expect(loaded.requirements?.allowedWebSearchModes == ["disabled"])
    }
}

@Suite struct HarnessSettingsStoreThrottleTests {
    @Test func anUnforcedRefreshInsideFiveMinutesIsReusedAndAForcedOneIsNot() {
        let fake = FakeHarnessRunner(), clock = StoreClock()
        let store = makeStore(fake, clock)
        store.refresh(.claude, cwd: nil)
        fake.answer(0, 0, harnessJSON(snapshot(.claude)))
        clock.advance(HarnessSettingsStore.refreshInterval - 1)
        store.refresh(.claude, cwd: nil)
        #expect(fake.calls.count == 1, "299 s old: reused")
        store.refresh(.claude, cwd: nil, force: true)
        #expect(fake.calls.count == 2, "forced: always runs")
        fake.answer(1, 0, harnessJSON(snapshot(.claude)))
        clock.advance(HarnessSettingsStore.refreshInterval)
        store.refresh(.claude, cwd: nil)
        #expect(fake.calls.count == 3, "300 s after the last start: runs again")
    }

    @Test func theIntervalIsFiveMinutes() {
        #expect(HarnessSettingsStore.refreshInterval == 300)
    }

    @Test func aDifferentFolderIsNeverReused() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.codex, cwd: nil)
        fake.answer(0, 0, harnessJSON(snapshot(.codex)))
        store.refresh(.codex, cwd: "/work")
        store.refresh(.codex, cwd: "/work")
        store.refresh(.codex, cwd: nil)
        #expect(fake.calls.map(\.args.count) == [3, 5, 3], "folder, same folder reused, then back to defaults")
    }

    @Test func aReadWithoutModelsDoesNotServeAnUnforcedReadThatWantsThem() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.codex, cwd: nil)
        store.refresh(.codex, cwd: nil, models: true)
        #expect(fake.calls.map(\.args) == [["harness-config", "read", "codex"],
                                          ["harness-config", "read", "codex", "--models"]])
        store.refresh(.codex, cwd: nil, models: false)
        #expect(fake.calls.count == 2, "a read that had the models serves one that does not need them")
    }

    @Test func claudeNeverNeedsModelsSoTheFlagDoesNotDefeatTheThrottle() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.claude, cwd: nil)
        store.refresh(.claude, cwd: nil, models: true)
        #expect(fake.calls.count == 1)
    }

    @Test func aReadStillRunningIsNotStartedTwice() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.claude, cwd: nil)
        store.refresh(.claude, cwd: nil)
        #expect(fake.calls.count == 1)
    }

    @Test func aFailedReadIsThrottledToo() {
        let fake = FakeHarnessRunner(), clock = StoreClock()
        let store = makeStore(fake, clock)
        store.refresh(.codex, cwd: nil)
        fake.answer(0, 4)
        store.refresh(.codex, cwd: nil)
        #expect(fake.calls.count == 1, "no process per gear press while Codex is missing")
        store.refresh(.codex, cwd: nil, force: true)
        #expect(fake.calls.count == 2, "Try Again is forced")
    }

    @Test func eachHarnessIsThrottledOnItsOwn() {
        let fake = FakeHarnessRunner()
        let store = makeStore(fake)
        store.refresh(.claude, cwd: nil)
        store.refresh(.codex, cwd: nil)
        #expect(fake.calls.count == 2)
    }
}
