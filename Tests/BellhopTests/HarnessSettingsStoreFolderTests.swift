import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The app target declares its own `Harness`, so these tests use `AgentHarness`, which is
// `BellhopSupport.Harness` under a name that cannot clash.

private func snapshot(_ harness: AgentHarness, _ model: String) -> HarnessSnapshot {
    HarnessSnapshot(harness: harness, version: "sha256:\(model)",
                    readings: [HarnessReading(id: "\(harness.rawValue).model", value: .string(model), origin: .user)])
}

/// What the store keeps is keyed by harness and folder (L2): a snapshot read for a project folder is
/// not "Your defaults".
@Suite struct HarnessSettingsStoreFolderTests {
    private func store(_ fake: FakeHarnessRunner) -> HarnessSettingsStore {
        HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: fake.runner)
    }

    @Test func aSnapshotIsKeptForTheFolderItWasReadFor() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.claude, cwd: "/work")
        fake.answer(0, 0, harnessJSON(snapshot(.claude, "folder")))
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

    @Test func aFolderIsKeyedByTheFolderAskedForNotByWhatTheReplyClaims() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.codex, cwd: "/work")
        var reply = snapshot(.codex, "x")
        reply.cwd = "/somewhere/else"
        fake.answer(0, 0, harnessJSON(reply))
        #expect(store.snapshot(.codex, cwd: "/work") != nil)
        #expect(store.snapshot(.codex, cwd: "/somewhere/else") == nil)
    }

    @Test func aFailureKeepsEachFoldersLastGoodSnapshot() {
        let fake = FakeHarnessRunner()
        let store = store(fake)
        store.refresh(.codex, cwd: "/work")
        fake.answer(0, 0, harnessJSON(snapshot(.codex, "folder")))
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
        fake.answer(1, 0, harnessJSON(snapshot(.claude, "a")))
        store.refresh(.claude, cwd: "/b")
        fake.answer(2, 0, harnessJSON(snapshot(.claude, "b")))
        #expect(store.kept.count == 2)
        #expect(store.snapshot(.claude, cwd: "/a") == nil)
        #expect(store.snapshot(.claude, cwd: "/b")?.version == "sha256:b")
        #expect(store.snapshot(.claude, cwd: nil)?.version == "sha256:defaults")
        store.refresh(.codex, cwd: "/a")
        fake.answer(3, 0, harnessJSON(snapshot(.codex, "a")))
        #expect(store.snapshot(.claude, cwd: "/b") != nil, "another harness's folder does not evict it")
    }

    @Test func aDemoStoreKeysEachSnapshotByTheFolderItNames() {
        var inFolder = snapshot(.codex, "folder")
        inFolder.cwd = "/work"
        let store = HarnessSettingsStore(demo: [.claude: .loaded(snapshot(.claude, "c")), .codex: .loaded(inFolder)],
                                         kept: [:])
        #expect(store.snapshot(.claude, cwd: nil)?.version == "sha256:c")
        #expect(store.snapshot(.codex, cwd: "/work")?.version == "sha256:folder")
        #expect(store.snapshot(.codex, cwd: nil) == nil)
        #expect(store.last[.codex] == nil && store.last[.claude] != nil)
    }
}
