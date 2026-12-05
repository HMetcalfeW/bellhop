import Foundation
import Observation

/// A past Claude Code session, read from its transcript in ~/.claude/projects.
struct HistoryEntry: Identifiable, Equatable {
    let id: String          // session id (transcript file name)
    var cwd: String
    var title: String       // Claude's ai-title, else the first prompt
    var lastActive: Date

    var project: String { cwd.isEmpty ? "session" : (cwd as NSString).lastPathComponent }
}

/// Recent sessions, newest first. Rescans in the background when transcripts change;
/// parsed results are cached by (path, mtime) so a rescan only reads what moved.
@Observable
final class HistoryStore {
    private(set) var entries: [HistoryEntry] = []

    @ObservationIgnored private var cache: [String: (mtime: Date, entry: HistoryEntry?)] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "bellhop.history", qos: .utility)
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var timer: Timer?

    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    static let limit = 40
    @ObservationIgnored private var isPreview = false

    init() {}

    /// Seeded with fixed entries and never touches disk (snapshots).
    init(preview: [HistoryEntry]) {
        entries = preview
        isPreview = true
    }

    func start() {
        guard !isPreview else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        guard !isPreview, !scanning else { return }
        scanning = true
        let cache = self.cache
        queue.async { [weak self] in
            let (entries, newCache) = Self.scan(cache: cache)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cache = newCache
                if entries != self.entries { self.entries = entries }
                self.scanning = false
            }
        }
    }

    private static func scan(cache: [String: (mtime: Date, entry: HistoryEntry?)]) -> ([HistoryEntry], [String: (mtime: Date, entry: HistoryEntry?)]) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        var files: [(URL, Date)] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] where f.pathExtension == "jsonl" {
                let m = (try? f.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                files.append((f, m))
            }
        }
        files.sort { $0.1 > $1.1 }

        var newCache: [String: (mtime: Date, entry: HistoryEntry?)] = [:]
        var out: [HistoryEntry] = []
        for (url, mtime) in files.prefix(limit * 2) {
            let entry: HistoryEntry?
            if let hit = cache[url.path], hit.mtime == mtime {
                entry = hit.entry
            } else {
                entry = parse(url, mtime: mtime)
            }
            newCache[url.path] = (mtime, entry)
            if let entry { out.append(entry) }
            if out.count >= limit { break }
        }
        return (out, newCache)
    }

    /// Pulls cwd, title and first prompt out of a transcript without decoding every line.
    static func parse(_ url: URL, mtime: Date) -> HistoryEntry? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        let id = url.deletingPathExtension().lastPathComponent
        var cwd = ""
        var aiTitle: String?
        var firstPrompt: String?

        let aiMarker = Data(#""type":"ai-title""#.utf8)
        let userMarker = Data(#""type":"user""#.utf8)
        let cwdMarker = Data(#""cwd":""#.utf8)

        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            start = end < data.endIndex ? data.index(after: end) : end

            let isTitle = line.range(of: aiMarker) != nil
            let wantUser = firstPrompt == nil && line.range(of: userMarker) != nil
            let wantCwd = cwd.isEmpty && line.range(of: cwdMarker) != nil
            guard isTitle || wantUser || wantCwd,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            else { continue }

            if isTitle, let t = obj["aiTitle"] as? String, !t.isEmpty { aiTitle = t }  // last one wins
            if wantCwd, let c = obj["cwd"] as? String { cwd = c }
            if wantUser, obj["isMeta"] as? Bool != true, let text = promptText(obj), !text.isEmpty {
                firstPrompt = text
            }
        }
        guard let title = aiTitle ?? firstPrompt else { return nil }  // nothing was ever asked
        return HistoryEntry(id: id, cwd: cwd, title: AgentSession.clean(title), lastActive: mtime)
    }

    private static func promptText(_ obj: [String: Any]) -> String? {
        guard let msg = obj["message"] as? [String: Any] else { return nil }
        var text: String?
        if let s = msg["content"] as? String {
            text = s
        } else if let parts = msg["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
        }
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.hasPrefix("<") else { return nil }
        return t
    }
}
