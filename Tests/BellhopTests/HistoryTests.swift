import Foundation
import Testing
@testable import Bellhop

@Suite struct ScanGateTests {
    @Test func requestWhileIdleStarts() {
        var g = ScanGate()
        let started = g.request()
        #expect(started)
    }

    @Test func requestWhileScanningDefers() {
        var g = ScanGate()
        _ = g.request()
        let second = g.request()
        let third = g.request()
        #expect(!second)
        #expect(!third)
    }

    @Test func finishReportsDeferredRequestExactlyOnce() {
        var g = ScanGate()
        _ = g.request()
        _ = g.request()
        _ = g.request()
        let deferred = g.finish()      // something arrived meanwhile
        let restarted = g.request()    // the follow-up scan starts
        let again = g.finish()         // nothing arrived during it
        #expect(deferred)
        #expect(restarted)
        #expect(!again)
    }

    @Test func finishWithoutRequestsIsFalseAndReopensTheGate() {
        var g = ScanGate()
        _ = g.request()
        let deferred = g.finish()
        let restarted = g.request()
        #expect(!deferred)
        #expect(restarted)
    }

    @Test func finishWhenNeverStartedIsFalse() {
        var g = ScanGate()
        let deferred = g.finish()
        #expect(!deferred)
    }
}

@Suite struct HistoryParseTests {
    typealias F = TranscriptFixture
    let dir = F.tempDir()

    func parse(_ lines: [String], mtime: Date = at(0)) -> HistoryEntry? {
        let url = F.write(F.text(lines), to: dir.appendingPathComponent("abc-123.jsonl"))
        return HistoryStore.parse(url, mtime: mtime)
    }

    @Test func aiTitleWinsOverPrompt() {
        let e = parse([F.user("First prompt", cwd: "/work/app"), F.aiTitle("Nice title")], mtime: at(5))
        #expect(e == HistoryEntry(id: "abc-123", cwd: "/work/app", title: "Nice title", lastActive: at(5)))
        #expect(e?.agent == "claude")
        #expect(e?.project == "app")
    }

    @Test func promptIsTheFallbackAndIsCleaned() {
        let e = parse([F.user("  Fix   the\nbug  ", cwd: "/w")])
        #expect(e?.title == "Fix the bug")
    }

    @Test func recordedBranchSurvivesADeletedWorkingDirectory() {
        let entry = parse([F.user("Fix it", cwd: "/gone/worktree"), #"{"gitBranch":"feature/old"}"#])
        #expect(entry?.cwd == "/gone/worktree")
        #expect(entry?.branch == "feature/old")
        #expect(entry?.checkout == nil)
    }

    @Test func lastTitleWins() {
        #expect(parse([F.user("p", cwd: "/w"), F.aiTitle("A"), F.aiTitle("B")])?.title == "B")
    }

    @Test func promptlessAndEmptyFilesAreNil() {
        #expect(parse([F.user("meta", cwd: "/w", meta: true), F.assistant("hi")]) == nil)
        #expect(parse([]) == nil)
    }

    @Test func missingFileIsNil() {
        #expect(HistoryStore.parse(dir.appendingPathComponent("nope.jsonl"), mtime: at(0)) == nil)
    }

    @Test func largeFileTitleFromTail() {
        let url = F.write(F.text([F.user("p", cwd: "/w")]), to: dir.appendingPathComponent("big.jsonl"))
        F.append(F.filler(Transcript.headSize + Transcript.tailSize), to: url)
        F.append(F.text([F.aiTitle("From the tail")]), to: url)
        #expect(HistoryStore.parse(url, mtime: at(0))?.title == "From the tail")
    }
}

@Suite struct HistoryScanTests {
    typealias F = TranscriptFixture
    let root = F.tempDir()

    /// Writes `<root>/<project>/<id>.jsonl` and pins its mtime.
    @discardableResult
    func transcript(_ project: String, _ id: String, title: String, cwd: String = "/w",
                    age: Double) -> URL {
        let dir = root.appendingPathComponent(project, isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = F.write(F.text([F.user("prompt", cwd: cwd), F.aiTitle(title)]), to: dir.appendingPathComponent("\(id).jsonl"))
        pin(url, at(-age))
        return url
    }

    func pin(_ url: URL, _ date: Date) {
        try! FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func pinDir(_ project: String, _ date: Date) {
        pin(root.appendingPathComponent(project, isDirectory: true), date)
    }

    @Test func listsNewestFirstAcrossProjects() {
        transcript("p1", "old", title: "Old", age: 300)
        transcript("p2", "new", title: "New", age: 10)
        transcript("p1", "mid", title: "Mid", age: 100)
        let (entries, _) = HistoryStore.scan(root: root, cache: ScanCache())
        #expect(entries.map(\.title) == ["New", "Mid", "Old"])
        #expect(entries.map(\.id) == ["new", "mid", "old"])
        #expect(entries.allSatisfy { $0.agent == "claude" })
    }

    @Test func skipsNonTranscriptsAndPromptlessFiles() {
        transcript("p1", "good", title: "Good", age: 1)
        let dir = root.appendingPathComponent("p1")
        F.write("hello", to: dir.appendingPathComponent("notes.txt"))
        F.write(F.text([F.assistant("no prompt")]), to: dir.appendingPathComponent("empty.jsonl"))
        let (entries, _) = HistoryStore.scan(root: root, cache: ScanCache())
        #expect(entries.map(\.id) == ["good"])
    }

    @Test func emptyOrMissingRoot() {
        #expect(HistoryStore.scan(root: root, cache: ScanCache()).0.isEmpty)
        #expect(HistoryStore.scan(root: root.appendingPathComponent("gone"), cache: ScanCache()).0.isEmpty)
    }

    @Test func capsAtLimit() {
        for i in 0..<(HistoryStore.limit + 10) { transcript("p", "s\(i)", title: "T\(i)", age: Double(i)) }
        let (entries, _) = HistoryStore.scan(root: root, cache: ScanCache())
        #expect(entries.count == HistoryStore.limit)
        #expect(entries.first?.id == "s0")
    }

    @Test func newFileInProjectIsPickedUp() {
        transcript("p", "a", title: "A", age: 100)
        pinDir("p", at(-100))
        let (first, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        #expect(first.map(\.id) == ["a"])

        transcript("p", "b", title: "B", age: 5)
        pinDir("p", at(-5))                       // adding a file moves the directory mtime
        let (second, _) = HistoryStore.scan(root: root, cache: cache)
        #expect(second.map(\.id) == ["b", "a"])
    }

    @Test func newProjectDirectoryIsPickedUp() {
        transcript("p", "a", title: "A", age: 100)
        let (_, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        transcript("q", "b", title: "B", age: 5)
        #expect(HistoryStore.scan(root: root, cache: cache).0.map(\.id) == ["b", "a"])
    }

    @Test func removedFileDisappears() throws {
        let a = transcript("p", "a", title: "A", age: 100)
        transcript("p", "b", title: "B", age: 50)
        pinDir("p", at(-100))
        let (_, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        try FileManager.default.removeItem(at: a)
        pinDir("p", at(-1))
        #expect(HistoryStore.scan(root: root, cache: cache).0.map(\.id) == ["b"])
    }

    @Test func appendedFileInUnchangedDirectoryIsStaleWithoutTouchedAndFreshWith() {
        let a = transcript("p", "a", title: "One", age: 100)
        transcript("p", "other", title: "Other", age: 200)
        pinDir("p", at(-100))
        let (first, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        #expect(first.first?.title == "One")

        // The session keeps writing: the file grows and its mtime moves, the directory's does not.
        F.append(F.text([F.aiTitle("Two")]), to: a)
        pin(a, at(-1))
        pinDir("p", at(-100))

        let (stale, staleCache) = HistoryStore.scan(root: root, cache: cache)
        #expect(stale.first?.title == "One")
        #expect(stale.first?.lastActive == at(-100))

        let (fresh, _) = HistoryStore.scan(root: root, cache: staleCache, touched: ["a"])
        #expect(fresh.first?.title == "Two")
        #expect(fresh.first?.lastActive == at(-1))
    }

    @Test func touchedElsewhereDoesNotRelistOtherDirectories() {
        let a = transcript("p", "a", title: "One", age: 100)
        pinDir("p", at(-100))
        let (_, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        F.append(F.text([F.aiTitle("Two")]), to: a)
        pin(a, at(-1))
        pinDir("p", at(-100))
        let (entries, _) = HistoryStore.scan(root: root, cache: cache, touched: ["unrelated"])
        #expect(entries.first?.title == "One")
    }

    @Test func unchangedFilesAreNotReparsed() {
        let a = transcript("p", "a", title: "One", age: 100)
        pinDir("p", at(-100))
        let (_, cache) = HistoryStore.scan(root: root, cache: ScanCache())
        // Rewrite the content but keep the mtime: only the (path, mtime) cache can explain a stale title.
        F.write(F.text([F.user("prompt", cwd: "/w"), F.aiTitle("Changed")]), to: a)
        pin(a, at(-100))
        pinDir("p", at(-100))
        let (entries, _) = HistoryStore.scan(root: root, cache: cache, touched: ["a"])
        #expect(entries.first?.title == "One")
    }

    @Test func mergeSortsMixedAgentsAndCaps() {
        func e(_ id: String, _ agent: String, _ t: Double) -> HistoryEntry {
            HistoryEntry(id: id, agent: agent, cwd: "/w", title: id, lastActive: at(t))
        }
        let claude = [e("c1", "claude", 50), e("c2", "claude", 10)]
        let codex = [e("x1", "codex", 40), e("x2", "codex", 20), e("x3", "codex", 5)]
        #expect(HistoryStore.merge(claude, codex, limit: 10).map(\.id) == ["c1", "x1", "x2", "c2", "x3"])
        let capped = HistoryStore.merge(claude, codex, limit: 3)
        #expect(capped.map(\.id) == ["c1", "x1", "x2"])
        #expect(capped.map(\.agent) == ["claude", "codex", "codex"])
        #expect(HistoryStore.merge([], [], limit: 3).isEmpty)
    }

    @Test func previewStoreNeverTouchesDisk() {
        let preview = [HistoryEntry(id: "p", cwd: "/w", title: "T", lastActive: at(0))]
        let store = HistoryStore(preview: preview)
        store.start()
        store.refresh()
        store.refresh(touched: "p")
        #expect(store.entries == preview)
    }
}

// MARK: - Smart titles in Recents

@Suite @MainActor struct HistorySmartTitleTests {
    private func entry(_ id: String, _ title: String) -> HistoryEntry {
        HistoryEntry(id: id, cwd: "/work/app", title: title, lastActive: at(0))
    }

    @Test func aFinishedSessionShowsItsSmartTitleAndOneWithoutKeepsItsOwn() {
        let entries = [entry("a", "Why does the island get stuck open after the menu closes"), entry("b", "Rename the hook installer flags")]
        let shown = HistoryStore.applying(titleOverride: { $0 == "a" ? "Fix island stuck open" : nil }, to: entries)
        #expect(shown.map(\.title) == ["Fix island stuck open", "Rename the hook installer flags"])
        #expect(shown.map(\.id) == ["a", "b"])
    }

    @Test func noOverrideLeavesTheEntriesAlone() {
        let entries = [entry("a", "Title one"), entry("b", "Title two")]
        #expect(HistoryStore.applying(titleOverride: nil, to: entries) == entries)
        #expect(HistoryStore.applying(titleOverride: { _ in nil }, to: entries) == entries)
    }

    @Test func onlyTheTitleChanges() {
        var original = entry("a", "Old")
        original.agent = "codex"
        original.model = "gpt-6.2-sol"
        original.branch = "main"
        let shown = HistoryStore.applying(titleOverride: { _ in "New title here" }, to: [original])
        var expected = original
        expected.title = "New title here"
        #expect(shown == [expected])
    }

    @Test func theServiceAnswersWithItsCachedTitleAndNothingWhileOff() {
        _ = TestEnv.support
        let suite = "bellhop-history-smart-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smart-history-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = SmartTitleFile(titles: ["a": .init(title: "Fix island stuck open", at: at(0).timeIntervalSince1970, prompts: 0)])
        try? JSONEncoder().encode(file).write(to: url)
        let prefs = SmartPrefs(defaults: defaults)
        prefs.provider = .command
        let service = SmartTextService(store: SessionStore(), prefs: prefs, secrets: MemorySecretStore(),
                                       http: NeverHTTP(), cacheURL: url, clock: { at(0) })
        #expect(service.cachedTitle(for: "a") == "Fix island stuck open")
        #expect(service.cachedTitle(for: "b") == nil)
        service.select(.off)
        #expect(service.cachedTitle(for: "a") == nil)
    }
}

private struct NeverHTTP: SmartHTTP {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}
