import Foundation
import SQLite3

/// Which Codex host a thread began in, from the `source` column of Codex's `threads` table
/// ("vscode" for the extension, "cli" for the terminal client).
enum CodexOrigin: Equatable {
    case cli, vscode, unknown

    init(source: String?) {
        switch source?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "cli": self = .cli
        case "vscode": self = .vscode
        default: self = .unknown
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

    /// `source` is read only when the column exists, so an older database still lists its threads.
    private static func listSQL(withSource: Bool) -> String {
        """
        SELECT id, name, title, first_user_message, cwd, COALESCE(updated_at_ms, updated_at * 1000), \
        \(withSource ? "source" : "NULL") \
        FROM threads WHERE archived = 0 ORDER BY 6 DESC LIMIT ?
        """
    }
    private static let titleSQL = "SELECT name, title FROM threads WHERE id = ? LIMIT 1"

    /// Newest non-archived threads that have something to show as a title.
    static func load(db: URL = defaultDB, limit: Int = HistoryStore.limit) -> [HistoryEntry] {
        let columns = query(db, "PRAGMA table_info(threads)", bind: { _ in }) { text($0, 1) }
        return query(db, listSQL(withSource: columns.contains("source")), bind: { sqlite3_bind_int64($0, 1, Int64(limit)) }) { stmt in
            let id = text(stmt, 0)
            guard !id.isEmpty,
                  let raw = [text(stmt, 1), text(stmt, 2), text(stmt, 3)].first(where: { !blank($0) })
            else { return nil }
            let ms = sqlite3_column_double(stmt, 5)
            return HistoryEntry(id: id, agent: agent, cwd: text(stmt, 4), title: AgentSession.clean(raw),
                                lastActive: Date(timeIntervalSince1970: ms / 1000),
                                origin: CodexOrigin(source: text(stmt, 6)))
        }
    }

    /// The thread's own name, else its generated title, for live Codex rows.
    static func title(forThread id: String, db: URL = defaultDB) -> String? {
        let rows = query(db, titleSQL, bind: { bindText($0, 1, id) }) { stmt -> String? in
            [text(stmt, 0), text(stmt, 1)].first(where: { !blank($0) }).map(AgentSession.clean)
        }
        return rows.first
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
