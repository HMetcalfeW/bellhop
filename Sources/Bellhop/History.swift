import Foundation
import Observation

/// A past agent session: a Claude transcript in ~/.claude/projects or a Codex thread.
struct HistoryEntry: Identifiable, Equatable {
    let id: String          // session id (transcript file name) or Codex thread id
    var agent = "claude"
    var cwd: String
    var title: String       // Claude's ai-title, else the first prompt
    var lastActive: Date
    /// Where a Codex thread began; `.unknown` for Claude sessions and threads whose rollout is unreadable.
    var origin: CodexOrigin = .unknown
    /// The rollout's raw `originator` value, when it was read.
    var originator: String?
    /// The model id: the transcript's newest assistant message, or the Codex thread's model.
    var model: String?
    var branch: String?
    var checkout: Git.Checkout?

    var harnessLabel: String { Harness.label(agent: agent, origin: origin) }
    var modelLabel: String? { ModelNames.display(model) }

    var project: String { cwd.isEmpty ? "session" : (cwd as NSString).lastPathComponent }
}

/// Decides when a background scan may start, so a request that arrives mid-scan is
/// remembered instead of dropped. Pure, so the race is testable without timing.
struct ScanGate {
    private var scanning = false
    private var pending = false

    /// True when a scan should start now; false when one is running (the request is kept).
    mutating func request() -> Bool {
        if scanning {
            pending = true
            return false
        }
        scanning = true
        return true
    }

    /// Call when a scan ends. True when a request arrived meanwhile and a new scan is due.
    mutating func finish() -> Bool {
        scanning = false
        defer { pending = false }
        return pending
    }
}

/// What a scan remembers between runs, so it only reads what moved.
struct ScanCache {
    struct Listing {
        var mtime: Date                           // the directory's own mtime
        var files: [(url: URL, mtime: Date)]
    }
    var dirs: [String: Listing] = [:]
    var entries: [String: (mtime: Date, entry: HistoryEntry?)] = [:]
}

/// Recent sessions, newest first. Rescans in the background on start, when the island
/// opens and when a session ends; there is no polling.
@Observable
final class HistoryStore {
    private var loaded: [HistoryEntry] = []
    /// What Recent shows: the sessions on disk, less any that are still running. Clicking one of
    /// those would start a second `claude --resume` beside the open session.
    var entries: [HistoryEntry] {
        let running = hidden()
        return running.isEmpty ? loaded : loaded.filter { !running.contains($0.id) }
    }
    /// Ids to leave out of `entries`; read on every access, so what it reads is observed.
    @ObservationIgnored private var hidden: () -> Set<String> = { [] }

    @ObservationIgnored private var cache = ScanCache()
    @ObservationIgnored private let queue = DispatchQueue(label: "bellhop.history", qos: .utility)
    @ObservationIgnored private var gate = ScanGate()
    @ObservationIgnored private var touched: Set<String> = []
    @ObservationIgnored private let claudeRoot: URL
    @ObservationIgnored private let codexDB: URL?
    /// A smart title for a session id, which replaces the transcript's own title in the list. Read on
    /// the main queue; nil until the smart text service is wired.
    @ObservationIgnored var titleOverride: ((String) -> String?)?

    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    static let limit = 40
    @ObservationIgnored private var isPreview = false

    init(claudeRoot: URL = HistoryStore.root, codexDB: URL? = CodexHistory.defaultDB) {
        self.claudeRoot = claudeRoot
        self.codexDB = codexDB
    }

    /// Seeded with fixed entries and never touches disk (snapshots).
    init(preview: [HistoryEntry]) {
        claudeRoot = Self.root
        codexDB = nil
        loaded = preview
        isPreview = true
    }

    /// Leaves out the sessions the user dismissed from the island that are still running.
    func hide(whileRunningIn store: SessionStore) {
        hidden = { [weak store] in store?.runningDismissed ?? [] }
    }

    func start() {
        guard !isPreview else { return }
        refresh()
    }

    /// `touched` is the id of a session that just ended: its transcript grew without its
    /// directory's mtime changing, so that directory is re-listed regardless.
    func refresh(touched id: String? = nil) {
        guard !isPreview else { return }
        if let id { touched.insert(id) }
        guard gate.request() else { return }
        scan()
    }

    private func scan() {
        let (cache, touched, root, db) = (self.cache, self.touched, claudeRoot, codexDB)
        self.touched = []
        queue.async { [weak self] in
            let (claude, newCache) = Self.scan(root: root, cache: cache, touched: touched)
            let codex = db.map { CodexHistory.load(db: $0, limit: Self.limit) } ?? []
            let merged = Self.withCheckouts(Self.merge(claude, codex, limit: Self.limit))
            DispatchQueue.main.async {
                guard let self else { return }
                self.cache = newCache
                let shown = Self.applying(titleOverride: self.titleOverride, to: merged)
                if shown != self.loaded { self.loaded = shown }
                if self.gate.finish() { self.refresh() }
            }
        }
    }

    /// The entries with each smart title in place of the title the scan read. An entry without one keeps its own.
    static func applying(titleOverride: ((String) -> String?)?, to entries: [HistoryEntry]) -> [HistoryEntry] {
        guard let titleOverride else { return entries }
        return entries.map { entry in
            guard let title = titleOverride(entry.id) else { return entry }
            var entry = entry
            entry.title = title
            return entry
        }
    }

    /// Mixed agents, newest first, capped.
    static func merge(_ a: [HistoryEntry], _ b: [HistoryEntry], limit: Int = limit) -> [HistoryEntry] {
        Array((a + b).sorted { $0.lastActive > $1.lastActive }.prefix(limit))
    }

    private static func withCheckouts(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        var checkouts: [String: Git.Checkout?] = [:]
        return entries.map { entry in
            var entry = entry
            if let cached = checkouts[entry.cwd] {
                entry.checkout = cached
            } else {
                entry.checkout = Git.checkout(for: entry.cwd)
                checkouts[entry.cwd] = .some(entry.checkout)
            }
            return entry
        }
    }

    /// Synchronous scan of `root` (one directory per project, one `.jsonl` per session).
    /// A directory whose mtime is unchanged is not re-listed unless it holds a `touched`
    /// transcript; unchanged files are not re-parsed.
    static func scan(root: URL, cache: ScanCache, touched: Set<String> = []) -> ([HistoryEntry], ScanCache) {
        let fm = FileManager.default
        var next = ScanCache()
        var files: [(url: URL, mtime: Date)] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let dirMtime = mtime(dir) else { continue }
            let known = cache.dirs[dir.path]
            let listing: ScanCache.Listing
            if let known, known.mtime == dirMtime,
               !known.files.contains(where: { touched.contains($0.url.deletingPathExtension().lastPathComponent) }) {
                listing = known
            } else {
                listing = ScanCache.Listing(mtime: dirMtime, files: list(dir))
            }
            next.dirs[dir.path] = listing
            files += listing.files
        }
        files.sort { $0.mtime > $1.mtime }

        var out: [HistoryEntry] = []
        for (url, fileMtime) in files.prefix(limit * 2) {
            let entry: HistoryEntry?
            if let hit = cache.entries[url.path], hit.mtime == fileMtime {
                entry = hit.entry
            } else {
                entry = parse(url, mtime: fileMtime)
            }
            next.entries[url.path] = (fileMtime, entry)
            if let entry { out.append(entry) }
            if out.count >= limit { break }
        }
        return (out, next)
    }

    private static func mtime(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private static func list(_ dir: URL) -> [(url: URL, mtime: Date)] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return contents.filter { $0.pathExtension == "jsonl" }.map { ($0, mtime($0) ?? .distantPast) }
    }

    /// Pulls cwd, title and first prompt out of a transcript's head and tail chunks.
    static func parse(_ url: URL, mtime: Date) -> HistoryEntry? {
        let id = url.deletingPathExtension().lastPathComponent
        let head = Transcript.head(url)
        guard let title = Transcript.lastAITitle(url) ?? head.firstPrompt else { return nil }  // nothing was ever asked
        return HistoryEntry(id: id, cwd: head.cwd, title: AgentSession.clean(title), lastActive: mtime,
                            model: Transcript.lastModel(url), branch: head.branch)
    }
}
