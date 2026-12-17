import Foundation
import SQLite3
import Testing
@testable import Bellhop

/// Builds throwaway Codex-shaped databases; never reads ~/.codex.
final class CodexFixture {
    let dir: URL
    var db: URL { dir.appendingPathComponent("state_5.sqlite") }
    private var writer: OpaquePointer?

    static let schema = """
        CREATE TABLE threads (
          id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT, cwd TEXT,
          created_at_ms INTEGER, updated_at_ms INTEGER, updated_at INTEGER,
          archived INTEGER NOT NULL DEFAULT 0, source TEXT, model TEXT, rollout_path TEXT,
          git_branch TEXT, thread_source TEXT)
        """

    init(schema: String = CodexFixture.schema, wal: Bool = false) {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-codex-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        precondition(sqlite3_open(db.path, &writer) == SQLITE_OK)
        if wal { exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0") }
        exec(schema)
    }

    deinit {
        close()
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    }

    func close() {
        sqlite3_close(writer)
        writer = nil
    }

    /// Fully checkpoints, closes and removes the empty -wal/-shm, leaving a WAL-mode
    /// database file with no sidecars, as Codex leaves it after a clean exit.
    func closeCheckpointed() {
        exec("PRAGMA wal_checkpoint(TRUNCATE)")
        close()
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: db.path + suffix) }
    }

    func exec(_ sql: String) {
        precondition(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(writer)))
    }

    private func lit(_ s: String?) -> String { s.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL" }

    func thread(_ id: String, name: String? = nil, title: String? = nil, first: String? = nil,
                cwd: String = "/work/app", ms: Int? = nil, seconds: Int? = nil, archived: Bool = false) {
        exec("""
            INSERT INTO threads (id, name, title, first_user_message, cwd, updated_at_ms, updated_at, archived)
            VALUES (\(lit(id)), \(lit(name)), \(lit(title)), \(lit(first)), \(lit(cwd)),
                    \(ms.map(String.init) ?? "NULL"), \(seconds.map(String.init) ?? "NULL"), \(archived ? 1 : 0))
            """)
    }
}

extension CodexFixture {
    /// A thread as discovery reads it: its creation time (`created`, ms) and `source`.
    func codexThread(_ id: String, name: String? = nil, title: String? = nil, first: String? = nil,
                     cwd: String = "/work/app", created: Int, source: String = "cli", archived: Bool = false) {
        exec("""
            INSERT INTO threads (id, name, title, first_user_message, cwd, created_at_ms, updated_at_ms, archived, source)
            VALUES ('\(id)', \(name.map { "'\($0)'" } ?? "NULL"), \(title.map { "'\($0)'" } ?? "NULL"),
                    \(first.map { "'\($0)'" } ?? "NULL"), '\(cwd)',
                    \(created), \(created), \(archived ? 1 : 0), '\(source.replacingOccurrences(of: "'", with: "''"))')
            """)
    }
}

@Suite struct CodexHistoryTests {
    @Test func rowsAreNewestFirstWithMillisecondTimestamps() {
        let f = CodexFixture()
        f.thread("old", title: "Old", ms: 1_700_000_000_000)
        f.thread("new", title: "New", ms: 1_700_000_500_123, seconds: 5)
        f.thread("mid", title: "Mid", ms: 1_700_000_100_000)
        f.close()
        let rows = CodexHistory.load(db: f.db)
        #expect(rows.map(\.id) == ["new", "mid", "old"])
        #expect(rows.allSatisfy { $0.agent == "codex" })
        #expect(rows[0].lastActive == Date(timeIntervalSince1970: 1_700_000_500.123))
        #expect(rows[0].cwd == "/work/app")
        #expect(rows[0].project == "app")
    }

    @Test func secondsColumnIsTheFallbackTimestamp() {
        let f = CodexFixture()
        f.thread("a", title: "A", seconds: 1_700_000_000)
        f.close()
        #expect(CodexHistory.load(db: f.db).first?.lastActive == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func readsAnOptionalRecordedBranchWithoutAWorkingDirectory() {
        let f = CodexFixture()
        f.thread("a", title: "A", cwd: "", ms: 5)
        f.thread("b", title: "B", ms: 4)
        f.exec("UPDATE threads SET git_branch = 'feature/old' WHERE id = 'a'")
        f.close()
        let rows = CodexHistory.load(db: f.db)
        #expect(rows.map(\.branch) == ["feature/old", nil])
        #expect(rows.first?.cwd == "")
    }

    @Test func titlePrecedenceIsNameThenTitleThenFirstMessage() {
        let f = CodexFixture()
        f.thread("a", name: "Named", title: "Generated", first: "Prompt", ms: 3)
        f.thread("b", name: "", title: "Generated", first: "Prompt", ms: 2)
        f.thread("c", name: nil, title: "  ", first: "Just the prompt", ms: 1)
        f.close()
        #expect(CodexHistory.load(db: f.db).map(\.title) == ["Named", "Generated", "Just the prompt"])
    }

    @Test func titlesAreCleaned() {
        let f = CodexFixture()
        f.thread("a", first: "  Fix   the\n bug ", ms: 1)
        f.close()
        #expect(CodexHistory.load(db: f.db).first?.title == "Fix the bug")
    }

    @Test func archivedAndTitlelessRowsAreExcluded() {
        let f = CodexFixture()
        f.thread("kept", title: "Kept", ms: 4)
        f.thread("gone", title: "Archived", ms: 3, archived: true)
        f.thread("blank", name: "", title: "", first: "", ms: 2)
        f.thread("nulls", ms: 1)
        f.close()
        #expect(CodexHistory.load(db: f.db).map(\.id) == ["kept"])
    }

    @Test func limitIsApplied() {
        let f = CodexFixture()
        for i in 0..<10 { f.thread("t\(i)", title: "T\(i)", ms: i) }
        f.close()
        #expect(CodexHistory.load(db: f.db, limit: 3).map(\.id) == ["t9", "t8", "t7"])
    }

    @Test func missingFileGivesNothing() {
        let f = CodexFixture()
        #expect(CodexHistory.load(db: f.dir.appendingPathComponent("absent.sqlite")).isEmpty)
        #expect(CodexHistory.name(forThread: "x", db: f.dir.appendingPathComponent("absent.sqlite")) == nil)
        #expect(CodexHistory.generatedTitle(forThread: "x", db: f.dir.appendingPathComponent("absent.sqlite")) == nil)
    }

    @Test func nonDatabaseFileGivesNothing() throws {
        let f = CodexFixture()
        let junk = f.dir.appendingPathComponent("junk.sqlite")
        try Data(String(repeating: "this is not a database\n", count: 500).utf8).write(to: junk)
        #expect(CodexHistory.load(db: junk).isEmpty)
        #expect(CodexHistory.name(forThread: "x", db: junk) == nil)
        #expect(CodexHistory.generatedTitle(forThread: "x", db: junk) == nil)
        let empty = f.dir.appendingPathComponent("empty.sqlite")
        try Data().write(to: empty)
        #expect(CodexHistory.load(db: empty).isEmpty)
    }

    @Test func missingColumnGivesNothing() {
        let f = CodexFixture(schema: "CREATE TABLE threads (id TEXT, name TEXT, title TEXT, first_user_message TEXT, cwd TEXT, updated_at_ms INTEGER, updated_at INTEGER)")
        f.exec("INSERT INTO threads VALUES ('a', 'n', 't', 'f', '/w', 1, 1)")
        f.close()
        #expect(CodexHistory.load(db: f.db).isEmpty)
    }

    @Test func missingTableGivesNothing() {
        let f = CodexFixture(schema: "CREATE TABLE other (x INTEGER)")
        f.close()
        #expect(CodexHistory.load(db: f.db).isEmpty)
        #expect(CodexHistory.name(forThread: "a", db: f.db) == nil)
        #expect(CodexHistory.generatedTitle(forThread: "a", db: f.db) == nil)
    }

    @Test func walDatabaseWithOpenWriterReadsUncheckpointedRows() {
        let f = CodexFixture(wal: true)
        f.thread("a", title: "In the WAL", ms: 10)
        f.thread("b", name: "Second", ms: 20)
        #expect(FileManager.default.fileExists(atPath: f.db.path + "-wal"))
        #expect(CodexHistory.load(db: f.db).map(\.title) == ["Second", "In the WAL"])
        #expect(CodexHistory.generatedTitle(forThread: "a", db: f.db) == "In the WAL")
        #expect(CodexHistory.name(forThread: "b", db: f.db) == "Second")
        f.thread("c", title: "Later", ms: 30)       // the writer is still live
        #expect(CodexHistory.load(db: f.db).map(\.id) == ["c", "b", "a"])
    }

    @Test func walDatabaseInReadOnlyDirectoryReadsThroughImmutableFallback() throws {
        let f = CodexFixture(wal: true)
        f.thread("a", title: "Cold", ms: 10)
        f.thread("b", title: "Colder", ms: 5)
        f.closeCheckpointed()
        #expect(!FileManager.default.fileExists(atPath: f.db.path + "-wal"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.dir.path)
        let before = try Data(contentsOf: f.db)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.dir.path).sorted()

        #expect(CodexHistory.load(db: f.db).map(\.id) == ["a", "b"])
        #expect(CodexHistory.generatedTitle(forThread: "b", db: f.db) == "Colder")

        #expect(try Data(contentsOf: f.db) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.dir.path).sorted() == names)
    }

    @Test func loadNeverWritesToTheDatabase() throws {
        let f = CodexFixture()
        f.thread("a", title: "A", ms: 1)
        f.close()
        let before = try Data(contentsOf: f.db)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.dir.path).sorted()
        _ = CodexHistory.load(db: f.db)
        _ = CodexHistory.name(forThread: "a", db: f.db)
        _ = CodexHistory.generatedTitle(forThread: "a", db: f.db)
        #expect(try Data(contentsOf: f.db) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.dir.path).sorted() == names)
    }

    @Test func theNameAndTheGeneratedTitleAreReadApart() {
        let f = CodexFixture()
        f.thread("both", name: "Named", title: "Generated", first: "Prompt")
        f.thread("titleOnly", name: "", title: "Generated", first: "Prompt")
        f.thread("nameNull", name: nil, title: "Generated")
        f.thread("blankTitle", name: "Named", title: "   ")
        f.thread("messy", name: "  Fix   the\n bug ", title: " Generated\ttitle ")
        f.thread("promptOnly", first: "Prompt")
        f.close()
        #expect(CodexHistory.name(forThread: "both", db: f.db) == "Named")
        #expect(CodexHistory.generatedTitle(forThread: "both", db: f.db) == "Generated")
        #expect(CodexHistory.name(forThread: "titleOnly", db: f.db) == nil)   // a generated title is never a name
        #expect(CodexHistory.generatedTitle(forThread: "titleOnly", db: f.db) == "Generated")
        #expect(CodexHistory.name(forThread: "nameNull", db: f.db) == nil)
        #expect(CodexHistory.generatedTitle(forThread: "nameNull", db: f.db) == "Generated")
        #expect(CodexHistory.name(forThread: "blankTitle", db: f.db) == "Named")
        #expect(CodexHistory.generatedTitle(forThread: "blankTitle", db: f.db) == nil)
        #expect(CodexHistory.name(forThread: "messy", db: f.db) == "Fix the bug")
        #expect(CodexHistory.generatedTitle(forThread: "messy", db: f.db) == "Generated title")
        // No first_user_message fallback here, and nothing for a thread that is not there.
        for id in ["promptOnly", "unknown", ""] {
            #expect(CodexHistory.name(forThread: id, db: f.db) == nil, "\(id)")
            #expect(CodexHistory.generatedTitle(forThread: id, db: f.db) == nil, "\(id)")
        }
    }

    @Test func aDatabaseWithoutATitleColumnStillGivesTheName() {
        let f = CodexFixture(schema: "CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, first_user_message TEXT)")
        f.exec("INSERT INTO threads VALUES ('a', 'Named', 'Prompt')")
        f.close()
        #expect(CodexHistory.name(forThread: "a", db: f.db) == "Named")
        #expect(CodexHistory.generatedTitle(forThread: "a", db: f.db) == nil)
    }

    @Test func aThreadRecordKeepsTheNameAndTheGeneratedTitleApart() {
        let f = CodexFixture()
        f.codexThread("both", name: "Named", title: "Generated", first: "Prompt", created: 1)
        f.codexThread("generatedOnly", title: "Generated", first: "Prompt", created: 2)
        f.codexThread("promptOnly", first: "  Fix   the\n bug ", created: 3)
        f.close()
        let both = CodexHistory.record(forThread: "both", db: f.db)
        #expect(both?.name == "Named" && both?.generatedTitle == "Generated" && both?.firstPrompt == "Prompt")
        let generated = CodexHistory.record(forThread: "generatedOnly", db: f.db)
        #expect(generated?.name == nil && generated?.generatedTitle == "Generated")
        let prompt = CodexHistory.record(forThread: "promptOnly", db: f.db)
        #expect(prompt?.name == nil && prompt?.generatedTitle == nil && prompt?.firstPrompt == "Fix the bug")
        #expect(CodexHistory.records(createdAfter: Date(timeIntervalSince1970: 0), db: f.db).map(\.id).count == 3)
    }

    @Test(arguments: RelayedForm.allCases)
    func aThreadRecordHoldsOnlyTheUsersWordsOfItsTitleAndFirstMessage(form: RelayedForm) {
        // Longer than the 600 characters `clean` keeps, so a cut first would leave the start of the element behind.
        let long = form.message(String(repeating: "peer words ", count: 80))
        #expect(long.count > 600)
        let f = CodexFixture()
        f.codexThread("mixed", name: "Mine", title: "Fix the hover.\n" + long, first: "Fix the hover.\n" + long, created: 1)
        f.codexThread("onlyRelayed", title: form.message("review this"), first: form.message("review this"), created: 2)
        f.close()
        let mixed = CodexHistory.record(forThread: "mixed", db: f.db)
        #expect(mixed?.generatedTitle == "Fix the hover." && mixed?.firstPrompt == "Fix the hover." && mixed?.name == "Mine")
        let onlyRelayed = CodexHistory.record(forThread: "onlyRelayed", db: f.db)
        #expect(onlyRelayed?.generatedTitle == nil && onlyRelayed?.firstPrompt == nil)
        #expect(CodexHistory.generatedTitle(forThread: "mixed", db: f.db) == "Fix the hover.")
        #expect(CodexHistory.generatedTitle(forThread: "onlyRelayed", db: f.db) == nil)
    }

    @Test func aThreadNameIsTheUsersOwnAndIsNeverCutDownToItsWords() {
        let named = RelayedForm.channel.element("release notes")
        let f = CodexFixture()
        f.codexThread("named", name: named, created: 1)
        f.close()
        #expect(CodexHistory.name(forThread: "named", db: f.db) == named)
        #expect(CodexHistory.record(forThread: "named", db: f.db)?.name == named)
    }

    @Test func theLookupsAreNotSqlInjectable() {
        let f = CodexFixture()
        f.thread("a", name: "A", title: "A")
        f.close()
        #expect(CodexHistory.name(forThread: "a' OR '1'='1", db: f.db) == nil)
        #expect(CodexHistory.generatedTitle(forThread: "a' OR '1'='1", db: f.db) == nil)
    }

    @Test func defaultDatabaseIsStateFiveInCodexDirectory() {
        #expect(CodexHistory.defaultDB.lastPathComponent == "state_5.sqlite")
    }
}

@Suite struct HistoryStoreCodexTests {
    @Test func storeMergesClaudeAndCodexThroughRefresh() async throws {
        let claudeRoot = TranscriptFixture.tempDir()
        let proj = claudeRoot.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let transcript = TranscriptFixture.write(
            TranscriptFixture.text([TranscriptFixture.user("hi", cwd: "/w"), TranscriptFixture.aiTitle("Claude one")]),
            to: proj.appendingPathComponent("c1.jsonl"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: transcript.path)

        let f = CodexFixture()
        f.thread("x1", title: "Codex newer", ms: Int(Date().timeIntervalSince1970 * 1000))
        f.thread("x2", title: "Codex older", ms: Int((Date().timeIntervalSince1970 - 3600) * 1000))
        f.close()

        let store = HistoryStore(claudeRoot: claudeRoot, codexDB: f.db)
        store.refresh()
        // Generous ceiling for a slow machine; it returns as soon as the entries land.
        for _ in 0..<600 where store.entries.count < 3 { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(store.entries.map(\.title) == ["Codex newer", "Claude one", "Codex older"])
        #expect(store.entries.map(\.agent) == ["codex", "claude", "codex"])
    }

    @Test func storeWithNoCodexDatabaseStillListsClaude() async throws {
        let claudeRoot = TranscriptFixture.tempDir()
        let proj = claudeRoot.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        TranscriptFixture.write(TranscriptFixture.text([TranscriptFixture.user("hi", cwd: "/w")]),
                                to: proj.appendingPathComponent("c1.jsonl"))
        let store = HistoryStore(claudeRoot: claudeRoot, codexDB: nil)
        store.refresh()
        for _ in 0..<600 where store.entries.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(store.entries.map(\.id) == ["c1"])
    }
}

@Suite struct CodexRecordedBranchTests {
    @Test func theRecordedBranchIsReadForOneThread() {
        let f = CodexFixture()
        f.thread("a", title: "A", ms: 2)
        f.thread("b", title: "B", ms: 1)
        f.exec("UPDATE threads SET git_branch = 'feature/old' WHERE id = 'a'")
        f.close()
        #expect(CodexHistory.branch(forThread: "a", db: f.db) == "feature/old")
        #expect(CodexHistory.branch(forThread: "b", db: f.db) == nil)
        #expect(CodexHistory.branch(forThread: "missing", db: f.db) == nil)
        #expect(TitleLookup.details(agent: "codex", id: "a", transcriptPath: nil, db: f.db)?.branch == "feature/old")
    }

    @Test func aBlankBranchIsNoBranch() {
        let f = CodexFixture()
        f.thread("a", title: "A", ms: 1)
        f.exec("UPDATE threads SET git_branch = '  ' WHERE id = 'a'")
        f.close()
        #expect(CodexHistory.branch(forThread: "a", db: f.db) == nil)
        #expect(TitleLookup.details(agent: "codex", id: "a", transcriptPath: nil, db: f.db) == nil)
    }

    @Test func aDatabaseWithoutTheColumnGivesNoBranchAndNoError() {
        let f = CodexFixture(schema: """
            CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT,
              cwd TEXT, updated_at_ms INTEGER, updated_at INTEGER, archived INTEGER NOT NULL DEFAULT 0)
            """)
        f.thread("a", title: "A", ms: 1)
        f.close()
        #expect(CodexHistory.branch(forThread: "a", db: f.db) == nil)
        #expect(TitleLookup.details(agent: "codex", id: "a", transcriptPath: nil, db: f.db) == nil)
    }

    @Test func aMissingDatabaseGivesNoBranch() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-\(UUID().uuidString).sqlite")
        #expect(CodexHistory.branch(forThread: "a", db: missing) == nil)
    }
}
