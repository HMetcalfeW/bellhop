import Foundation
import SQLite3

/// Which Codex host a thread began in. The database `source` column says "vscode" even for
/// terminal threads, so it is not used; the rollout file's `session_meta.originator` is
/// ("codex-tui" for the terminal client, "codex_vscode" for the extension, "codex_exec" for
/// `codex exec`, which is a terminal tool and resumes like the CLI).
enum CodexOrigin: Equatable {
    case cli, vscode, unknown

    init(originator: String?) {
        let o = originator?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if o.contains("vscode") {
            self = .vscode
        } else if o.hasPrefix("codex_cli") || o.hasPrefix("codex-cli") || o.hasSuffix("-tui") || o.hasSuffix("_tui")
            || o.hasPrefix("codex_exec") || o.hasPrefix("codex-exec") {
            self = .cli
        } else {
            self = .unknown
        }
    }
}

/// Past Codex threads, read straight from Codex's own state database. Strictly read-only:
/// nothing here ever issues a write, and every failure degrades to "no history".
enum CodexHistory {
    static let agent = "codex"

    /// `($CODEX_HOME or ~/.codex)/state_5.sqlite`
    static var defaultDB: URL {
        let env = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? ""
        let dir = env.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
            : URL(fileURLWithPath: env, isDirectory: true)
        return dir.appendingPathComponent("state_5.sqlite")
    }

    /// The first line of a rollout is never read past this many bytes.
    static let rolloutHeadSize = 16 * 1024

    private static let columnsSQL = "PRAGMA table_info(threads)"
    private static let nameSQL = "SELECT name FROM threads WHERE id = ? LIMIT 1"
    private static let generatedTitleSQL = "SELECT title FROM threads WHERE id = ? LIMIT 1"

    /// Optional columns are read only when they exist, so an older database still lists its threads.
    private static func listSQL(_ columns: Set<String>) -> String {
        let model = columns.contains("model") ? "model" : "NULL"
        let rollout = columns.contains("rollout_path") ? "rollout_path" : "NULL"
        let branch = columns.contains("git_branch") ? "git_branch" : "NULL"
        return """
        SELECT id, name, title, first_user_message, cwd, COALESCE(updated_at_ms, updated_at * 1000), \
        \(model), \(rollout), \(branch) \
        FROM threads WHERE archived = 0 ORDER BY 6 DESC LIMIT ?
        """
    }

    private static func detailsSQL(_ columns: Set<String>) -> String {
        let model = columns.contains("model") ? "model" : "NULL"
        let rollout = columns.contains("rollout_path") ? "rollout_path" : "NULL"
        return "SELECT \(model), \(rollout) FROM threads WHERE id = ? LIMIT 1"
    }

    private static func columns(_ db: URL) -> Set<String> {
        Set(query(db, columnsSQL, bind: { _ in }) { text($0, 1) })
    }

    /// Newest non-archived threads that have something to show as a title.
    static func load(db: URL = defaultDB, limit: Int = HistoryStore.limit) -> [HistoryEntry] {
        query(db, listSQL(columns(db)), bind: { sqlite3_bind_int64($0, 1, Int64(limit)) }) { stmt in
            let id = text(stmt, 0)
            guard !id.isEmpty,
                  let raw = [text(stmt, 1), text(stmt, 2), text(stmt, 3)].first(where: { !blank($0) })
            else { return nil }
            let ms = sqlite3_column_double(stmt, 5)
            let originator = rolloutOriginator(path: text(stmt, 7))
            let branch = text(stmt, 8)
            return HistoryEntry(id: id, agent: agent, cwd: text(stmt, 4), title: AgentSession.clean(raw),
                                lastActive: Date(timeIntervalSince1970: ms / 1000),
                                origin: CodexOrigin(originator: originator), originator: originator,
                                model: blank(text(stmt, 6)) ? nil : text(stmt, 6), branch: blank(branch) ? nil : branch)
        }
    }

    /// The thread's own name, for live Codex rows; nil when it has none.
    static func name(forThread id: String, db: URL = defaultDB) -> String? {
        oneText(nameSQL, id, db)
    }

    /// The title Codex generated for the thread, for live Codex rows; nil when it has none or it is only a
    /// message another program relayed. It may be the thread's first message, so a row shows it below every
    /// other title.
    static func generatedTitle(forThread id: String, db: URL = defaultDB) -> String? {
        oneText(generatedTitleSQL, id, db, ownWordsOnly: true)
    }

    private static func oneText(_ sql: String, _ id: String, _ db: URL, ownWordsOnly: Bool = false) -> String? {
        let rows = query(db, sql, bind: { bindText($0, 1, id) }) { stmt -> String? in
            line(text(stmt, 0), ownWordsOnly: ownWordsOnly)
        }
        return rows.first
    }

    /// A column's text as one clean line; nil when nothing is left. A column Codex fills from what the user
    /// typed is cut to the user's own words first: `clean` keeps only the start of a long text, which can strand
    /// the opening of a relayed element that runs past the cut.
    private static func line(_ raw: String, ownWordsOnly: Bool = false) -> String? {
        guard let kept = ownWordsOnly ? PromptOrigin.userText(raw) : raw, !blank(kept) else { return nil }
        return AgentSession.clean(kept)
    }

    /// The thread's model (nil when empty) and rollout file path, for live Codex rows.
    static func details(forThread id: String, db: URL = defaultDB) -> (model: String?, rollout: String?)? {
        let rows = query(db, detailsSQL(columns(db)), bind: { bindText($0, 1, id) }) { stmt in
            (model: blank(text(stmt, 0)) ? nil : text(stmt, 0), rollout: blank(text(stmt, 1)) ? nil : text(stmt, 1))
        }
        return rows.first
    }

    /// The branch Codex recorded for the thread, nil when the column is missing or empty.
    static func branch(forThread id: String, db: URL = defaultDB) -> String? {
        let columns = columns(db)
        guard columns.contains("git_branch") else { return nil }
        let rows = query(db, "SELECT git_branch FROM threads WHERE id = ? LIMIT 1", bind: { bindText($0, 1, id) }) { stmt -> String? in
            let value = text(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return rows.first
    }

    /// One thread's record, as far as finding its TUI needs it.
    struct ThreadRecord: Equatable {
        var id: String
        var cwd: String
        /// The thread's own name; nil when it has none.
        var name: String?
        /// The title Codex generated, without relayed text; nil when it has none or nothing else.
        var generatedTitle: String?
        /// The thread's first message, without relayed text; nil when it has none or nothing else.
        var firstPrompt: String?
        var createdAt: Date?
        /// The raw `source`: "cli", "vscode" or a JSON spec for a subagent thread.
        var source: String

        /// A thread a subagent runs; the subagent tree is Codex's own workstream.
        var isSubagent: Bool { source.lowercased().contains("subagent") }
    }

    private static func recordSQL(_ columns: Set<String>) -> String {
        let created = columns.contains("created_at_ms") ? "created_at_ms"
            : columns.contains("created_at") ? "created_at * 1000" : "NULL"
        let source = columns.contains("source") ? "source" : "''"
        return "SELECT id, name, title, first_user_message, cwd, \(created), \(source) FROM threads WHERE archived = 0"
    }

    private static func recordRow(_ stmt: OpaquePointer) -> ThreadRecord? {
        let id = text(stmt, 0)
        guard !id.isEmpty else { return nil }
        let created = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5) / 1000)
        return ThreadRecord(id: id, cwd: text(stmt, 4), name: line(text(stmt, 1)),
                            generatedTitle: line(text(stmt, 2), ownWordsOnly: true),
                            firstPrompt: line(text(stmt, 3), ownWordsOnly: true),
                            createdAt: created, source: text(stmt, 6))
    }

    /// The non-archived thread with this id; nil when it is missing or the database cannot be read.
    static func record(forThread id: String, db: URL = defaultDB) -> ThreadRecord? {
        query(db, recordSQL(columns(db)) + " AND id = ? LIMIT 1", bind: { bindText($0, 1, id) }, row: recordRow).first
    }

    /// The newest non-archived threads created after `date`; empty when none exist or the database
    /// cannot be read. A database without a creation time yields none.
    static func records(createdAfter date: Date, limit: Int = 100, db: URL = defaultDB) -> [ThreadRecord] {
        let columns = columns(db)
        guard columns.contains("created_at_ms") || columns.contains("created_at") else { return [] }
        let created = columns.contains("created_at_ms") ? "created_at_ms" : "created_at * 1000"
        let sql = recordSQL(columns) + " AND \(created) > ? ORDER BY \(created) DESC LIMIT ?"
        return query(db, sql, bind: {
            sqlite3_bind_int64($0, 1, Int64(date.timeIntervalSince1970 * 1000))
            sqlite3_bind_int64($0, 2, Int64(limit))
        }, row: recordRow)
    }

    /// What a rollout's `session_meta` line says about where its thread began.
    struct RolloutMeta: Equatable {
        /// The raw `originator`.
        var originator: String?
        /// `payload.cwd`: the directory the thread's TUI was launched in. The hook envelope's `cwd`
        /// follows the agent into other directories, so only this one says where the TUI runs.
        var launchCwd: String?
    }

    static let maxLaunchCwdLength = 1024

    /// The raw `originator` of a rollout's `session_meta` line. Only the first
    /// `rolloutHeadSize` bytes, up to the first newline, are read, so the value is found by
    /// marker rather than by parsing: real first lines run past 28 KB (they embed the base
    /// instructions) with the originator in the first few hundred bytes. A missing file, a
    /// first line that is not `session_meta`, or an originator beyond the cap is nil.
    static func rolloutOriginator(path: String?) -> String? {
        rolloutMeta(path: path).originator
    }

    /// The originator and launch directory of a rollout's `session_meta` line, each found by marker
    /// in the same bounded first-line read. A value that is missing, empty, over its cap or holds a
    /// JSON escape is nil, and so is a launch directory that is not an absolute path.
    static func rolloutMeta(path: String?) -> RolloutMeta {
        guard let path, !path.isEmpty,
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return RolloutMeta() }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: rolloutHeadSize), !data.isEmpty else { return RolloutMeta() }
        let line = data.prefix { $0 != UInt8(ascii: "\n") }
        guard let type = line.range(of: Data(#""type":"session_meta""#.utf8)) else { return RolloutMeta() }
        return RolloutMeta(originator: stringValue(of: "originator", in: line, after: type, limit: 64),
                           launchCwd: stringValue(of: "cwd", in: line, after: type, limit: maxLaunchCwdLength)
                               .flatMap { $0.hasPrefix("/") ? $0 : nil })
    }

    private static func stringValue(of key: String, in line: Data, after type: Range<Data.Index>, limit: Int) -> String? {
        guard let marker = line.range(of: Data("\"\(key)\":\"".utf8)), type.lowerBound < marker.lowerBound
        else { return nil }
        let value = line[marker.upperBound...].prefix { $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }
        guard line[value.endIndex...].first == UInt8(ascii: "\""), !value.isEmpty, value.count <= limit else { return nil }
        return String(data: value, encoding: .utf8)
    }

    // MARK: - Read-only access

    private struct Failure: Error { var code: Int32 }

    /// Opens read-only with a short busy timeout. If the open or the first statement reports
    /// CANTOPEN and there is no `-wal` (a WAL database in a directory we cannot write to
    /// cannot create its `-shm`), retries once with `immutable=1`, which skips locking
    /// entirely. Any other failure is an empty result.
    private static func query<T>(_ db: URL, _ sql: String, bind: (OpaquePointer) -> Void,
                                 row: (OpaquePointer) -> T?) -> [T] {
        do {
            return try run(path: db.path, flags: SQLITE_OPEN_READONLY, sql, bind, row)
        } catch let f as Failure where f.code == SQLITE_CANTOPEN
                    && !FileManager.default.fileExists(atPath: db.path + "-wal") {
            let uri = URL(fileURLWithPath: db.path).absoluteString + "?immutable=1"
            return (try? run(path: uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, sql, bind, row)) ?? []
        } catch {
            return []
        }
    }

    private static func run<T>(path: String, flags: Int32, _ sql: String, _ bind: (OpaquePointer) -> Void,
                               _ row: (OpaquePointer) -> T?) throws -> [T] {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else { throw Failure(code: opened) }
        sqlite3_busy_timeout(handle, 250)

        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard prepared == SQLITE_OK, let stmt else { throw Failure(code: prepared) }
        bind(stmt)

        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { throw Failure(code: rc) }
            if let value = row(stmt) { out.append(value) }
        }
    }

    private static func text(_ stmt: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
    }

    private static func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        // SQLITE_TRANSIENT: sqlite copies the bytes before this call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, idx, value, -1, transient)
    }

    private static func blank(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
