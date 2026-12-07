import Foundation

/// Finds Codex TUIs that have no row yet. Bellhop learns of a Codex thread from its hooks, but a
/// resumed thread sends none until its first prompt, so a TUI that is running and idle is invisible.
/// The process table says which TUIs run and Codex's own state database says which thread each
/// holds. Read-only: nothing is signalled and nothing is written.
enum CodexDiscovery {
    /// What discovery reads from Codex's state database; tests feed a temp database.
    struct Threads {
        var thread: (_ id: String) -> CodexHistory.ThreadRecord?
        var createdAfter: (_ date: Date) -> [CodexHistory.ThreadRecord]

        static func reading(db: URL) -> Threads {
            Threads(thread: { CodexHistory.record(forThread: $0, db: db) },
                    createdAfter: { CodexHistory.records(createdAfter: $0, db: db) })
        }

        static var live: Threads { reading(db: CodexHistory.defaultDB) }
    }

    /// A TUI and the thread it holds.
    struct Found: Equatable {
        var record: CodexHistory.ThreadRecord
        var proc: CodexTerminals.Proc
    }

    /// Arguments that make a `codex` process something other than the interactive TUI of one thread.
    private static let subcommands: Set<String> = [
        "exec", "e", "review", "login", "logout", "mcp", "mcp-server", "app-server", "proto", "completion",
        "debug", "apply", "a", "cloud", "sandbox", "fork", "features", "help",
    ]

    private enum Kind: Equatable {
        /// `codex resume <id>`.
        case resume(String)
        /// `codex resume` with no single id (the picker, `--last`): nothing says which thread.
        case resumeUnnamed
        /// `codex`, a new session.
        case plain
        case other
    }

    private static func kind(of tui: CodexTerminals.Proc) -> Kind {
        let args = Array(tui.argv.dropFirst())
        if args.contains("resume") {
            let ids = Set(args.filter(CodexTerminals.isUUID).map { $0.lowercased() })
            return ids.count == 1 ? .resume(ids.first!) : .resumeUnnamed
        }
        return args.contains(where: subcommands.contains) ? .other : .plain
    }

    /// The TUIs among `processes` that hold a thread nobody has a row for. `taken` holds the lowercased
    /// ids that already have a row or that the owner removed; `handled` the processes that already made
    /// one, so a row that goes away (superseded, removed) is not made again while its process runs.
    /// A resume names its thread. A plain `codex` gets the newest thread of its directory created after
    /// it started, and only when nothing else could own it: a thread that is missing, or that two
    /// TUIs could each have made, is skipped rather than guessed.
    static func discover(processes: [CodexTerminals.Proc], taken: Set<String>,
                         handled: Set<CodexTerminals.Identity>, threads: Threads) -> [Found] {
        let tuis = CodexTerminals.distinctTUIs(in: processes).sorted { $0.started > $1.started }
        var claimed = taken
        for tui in tuis {
            if case .resume(let id) = kind(of: tui) { claimed.insert(id) }
        }
        var found: [Found] = []
        var recent: [CodexHistory.ThreadRecord]?
        for tui in tuis where !handled.contains(tui.identity) {
            switch kind(of: tui) {
            case .resume(let id):
                guard !taken.contains(id), !found.contains(where: { $0.record.id.lowercased() == id }),
                      let record = threads.thread(id), !record.isSubagent else { continue }
                found.append(Found(record: record, proc: tui))
            case .plain:
                // Without its rollout open there is no proof which thread this TUI holds, so no database read either.
                guard holdsAnyRollout(tui) else { continue }
                if recent == nil {
                    let earliest = tuis.filter { kind(of: $0) == .plain && holdsAnyRollout($0) }.map(\.started).min() ?? tui.started
                    recent = threads.createdAfter(earliest)
                }
                guard let record = newThread(for: tui, among: tuis, in: recent ?? [], claimed: claimed),
                      !found.contains(where: { $0.record.id == record.id }) else { continue }
                claimed.insert(record.id.lowercased())
                found.append(Found(record: record, proc: tui))
            case .resumeUnnamed, .other:
                continue
            }
        }
        return found
    }

    private static func holdsAnyRollout(_ tui: CodexTerminals.Proc) -> Bool {
        tui.openFiles.contains { path in
            let name = (path as NSString).lastPathComponent.lowercased()
            return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
        }
    }

    /// The one thread a plain `codex` made, or nil when none can be told. The TUI must hold the
    /// thread's rollout open: a thread made by a TUI that has since exited sits in the same
    /// directory and would otherwise go to whichever older TUI is idle there.
    private static func newThread(for tui: CodexTerminals.Proc, among tuis: [CodexTerminals.Proc],
                                  in recent: [CodexHistory.ThreadRecord], claimed: Set<String>) -> CodexHistory.ThreadRecord? {
        let directory = CodexTerminals.normalized(CodexTerminals.launchDirectory(of: tui) ?? tui.cwd)
        guard !directory.isEmpty else { return nil }
        let candidates = recent.filter { record in
            guard let created = record.createdAt, created > tui.started, !record.isSubagent,
                  record.source.lowercased() == "cli", !claimed.contains(record.id.lowercased()),
                  CodexTerminals.holdsRollout(tui, thread: record.id.lowercased()) else { return false }
            return CodexTerminals.normalized(record.cwd) == directory
        }
        guard let newest = candidates.max(by: { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }),
              let created = newest.createdAt,
              candidates.filter({ $0.createdAt == created }).count == 1 else { return nil }
        // Another TUI in the directory that was already running could have made it just as well.
        let rivals = tuis.filter { other in
            guard other.identity != tui.identity, other.started < created else { return false }
            let here = CodexTerminals.normalized(CodexTerminals.launchDirectory(of: other) ?? other.cwd)
            switch kind(of: other) {
            case .plain, .resumeUnnamed: return here == directory || other.cwd.isEmpty
            case .resume: return here == directory
            case .other: return false
            }
        }
        return rivals.isEmpty ? newest : nil
    }
}
