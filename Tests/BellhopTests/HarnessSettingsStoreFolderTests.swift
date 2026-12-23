import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The app target declares its own `Harness`, so these tests use `AgentHarness`, which is
// `BellhopSupport.Harness` under a name that cannot clash.

private func snapshot(_ harness: AgentHarness, _ model: String, cwd: String? = nil) -> HarnessSnapshot {
    HarnessSnapshot(harness: harness, version: "sha256:\(model)", cwd: cwd,
                    readings: [HarnessReading(id: "\(harness.rawValue).model", value: .string(model), origin: .user)])
}

/// What the store keeps is keyed by harness and folder: a snapshot read for a project folder is
/// not "Your defaults".
@Suite struct HarnessSettingsStoreFolderTests {
    private func store(_ fake: FakeHarnessRunner) -> HarnessSettingsStore {
        HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
    }

    @Test func aSnapshotIsKeptForTheFolderItWasReadFor() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.claude, cwd: "/work")
        fake.answer(0, 0, harnessJSON(snapshot(.claude, "folder", cwd: "/work")))
        #expect(store.snapshot(.claude, cwd: "/work")?.version == "sha256:folder")
        #expect(store.snapshot(.claude, cwd: nil) == nil)
        #expect(store.snapshot(.claude, cwd: "/elsewhere") == nil)
        #expect(store.snapshot(.codex, cwd: "/work") == nil)
        #expect(store.last[.claude] == nil, "`last` is Your defaults only")
        store.refresh(.claude, cwd: nil)
        fake.answer(1, 0, harnessJSON(snapshot(.claude, "defaults")))
        #expect(store.last[.claude]?.version == "sha256:defaults")
        #expect(store.snapshot(.claude, cwd: "/work")?.version == "sha256:folder", "the defaults did not replace it")
        #expect(store.last.count == 1)
    }

    @Test func aReplyForADifferentFolderIsNeverKept() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.codex, cwd: "/work")
        fake.answer(0, 0, harnessJSON(snapshot(.codex, "other", cwd: "/elsewhere")))
        #expect(store.load(.codex) == .failed(.other))
        #expect(store.kept.isEmpty)
        #expect(!store.isSnapshotStale(.codex, cwd: "/work"))
    }

    @Test(arguments: [(String?("/work"), String?("/elsewhere")), ("/work", nil), (nil, "/work")])
    func aMismatchedReplyKeepsTheRequestedSnapshotStaleUntilAMatchingRetry(cwd: String?, replyCwd: String?) {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        let defaults = snapshot(.codex, "defaults")
        let folder = snapshot(.codex, "folder", cwd: "/work")
        store.refresh(.codex, cwd: nil)
        fake.answer(0, 0, harnessJSON(defaults))
        store.refresh(.codex, cwd: "/work")
        fake.answer(1, 0, harnessJSON(folder))

        let other = cwd == nil ? folder : defaults
        let kept = cwd == nil ? defaults : folder
        store.refresh(.codex, cwd: cwd, force: true)
        fake.answer(2, 0, harnessJSON(snapshot(.codex, "mismatched", cwd: replyCwd)))
        #expect(store.load(.codex) == .failed(.other))
        #expect(store.snapshot(.codex, cwd: cwd) == kept)
        #expect(store.isSnapshotStale(.codex, cwd: cwd))
        #expect(store.snapshot(.codex, cwd: other.cwd) == other)
        #expect(!store.isSnapshotStale(.codex, cwd: other.cwd))

        store.refresh(.codex, cwd: cwd, force: true)
        #expect(store.load(.codex) == .loading)
        #expect(store.snapshot(.codex, cwd: cwd) == kept)
        #expect(store.isSnapshotStale(.codex, cwd: cwd))
        let recovered = snapshot(.codex, "recovered", cwd: cwd)
        fake.answer(3, 0, harnessJSON(recovered))
        #expect(store.load(.codex) == .loaded(recovered))
        #expect(store.snapshot(.codex, cwd: cwd) == recovered)
        #expect(!store.isSnapshotStale(.codex, cwd: cwd))
        #expect(store.snapshot(.codex, cwd: other.cwd) == other)
    }

    @Test func aFailureKeepsEachFoldersLastGoodSnapshot() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.codex, cwd: "/work")
        fake.answer(0, 0, harnessJSON(snapshot(.codex, "folder", cwd: "/work")))
        store.refresh(.codex, cwd: "/work", force: true)
        fake.answer(1, 5)
        #expect(store.load(.codex) == .failed(.noAnswer))
        #expect(store.snapshot(.codex, cwd: "/work")?.version == "sha256:folder")
    }

    @Test func onlyTheLatestFolderBesidesTheDefaultsIsKeptPerHarness() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.claude, cwd: nil)
        fake.answer(0, 0, harnessJSON(snapshot(.claude, "defaults")))
        store.refresh(.claude, cwd: "/a")
        fake.answer(1, 0, harnessJSON(snapshot(.claude, "a", cwd: "/a")))
        store.refresh(.claude, cwd: "/b")
        fake.answer(2, 0, harnessJSON(snapshot(.claude, "b", cwd: "/b")))
        #expect(store.kept.count == 2)
        #expect(store.snapshot(.claude, cwd: "/a") == nil)
        #expect(store.snapshot(.claude, cwd: "/b")?.version == "sha256:b")
        #expect(store.snapshot(.claude, cwd: nil)?.version == "sha256:defaults")
        store.refresh(.codex, cwd: "/a")
        fake.answer(3, 0, harnessJSON(snapshot(.codex, "a", cwd: "/a")))
        #expect(store.snapshot(.claude, cwd: "/b") != nil, "another harness's folder does not evict it")
    }

    @Test func aDemoStoreKeysEachSnapshotByTheFolderItNames() {
        let inFolder = snapshot(.codex, "folder", cwd: "/work")
        let store = HarnessSettingsStore(demo: [.claude: .loaded(snapshot(.claude, "c")), .codex: .loaded(inFolder)],
                                         kept: [:])
        #expect(store.snapshot(.claude, cwd: nil)?.version == "sha256:c")
        #expect(store.snapshot(.codex, cwd: "/work")?.version == "sha256:folder")
        #expect(store.snapshot(.codex, cwd: nil) == nil)
        #expect(store.last[.codex] == nil && store.last[.claude] != nil)
    }
}
