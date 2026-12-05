import Darwin
import Foundation
import Observation

enum Paths {
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
    static var socket: String { support.appendingPathComponent("bellhop.sock").path }
    static var spool: URL { support.appendingPathComponent("sessions", isDirectory: true) }
    static var hookBinary: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bellhop-hook") }

    static func spoolFile(_ id: String) -> URL? {
        let safe = !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return safe ? spool.appendingPathComponent("\(id).json") : nil
    }

    static func ensure() {
        try? FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
    }
}

@Observable
final class SessionStore {
    private(set) var sessions: [String: AgentSession] = [:]

    /// Called after a live event moves a session to a new phase.
    @ObservationIgnored var onTransition: ((AgentSession, Phase) -> Void)?
    /// Called after a session is dropped (SessionEnd, /clear, or its process vanished).
    @ObservationIgnored var onRemove: ((String) -> Void)?
    @ObservationIgnored private var timer: Timer?

    var ordered: [AgentSession] {
        sessions.values.sorted {
            $0.phase.rank != $1.phase.rank ? $0.phase.rank < $1.phase.rank : $0.startedAt < $1.startedAt
        }
    }

    func ingest(_ envelope: [String: Any], replay: Bool = false) {
        guard let ev = envelope["event"] as? [String: Any],
              let id = ev["session_id"] as? String, !id.isEmpty,
              let name = ev["hook_event_name"] as? String
        else { return }
        let ts = Date(timeIntervalSince1970: (envelope["ts"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970)

        if name == "SessionEnd" {
            remove(id)
            return
        }

        var s = sessions[id] ?? AgentSession(id: id, at: ts)
        if ts < s.updatedAt { return }  // hooks can race; drop stale ones
        let old = s.phase
        let oldCwd = s.cwd

        if let pid = (envelope["pid"] as? NSNumber)?.int32Value, pid > 0 { s.pid = pid }
        if let tty = envelope["tty"] as? String, !tty.isEmpty { s.tty = tty }
        if let env = envelope["env"] as? [String: String], !env.isEmpty { s.env = env }
        if let agent = envelope["agent"] as? String { s.agent = agent }

        s.apply(name, ev, at: ts)

        if s.cwd != oldCwd || name == "SessionStart" || name == "Stop" {
            s.branch = Git.branch(for: s.cwd)
        }

        // /clear starts a new session id in the same process; drop the old one.
        if name == "SessionStart", s.pid > 0 {
            for (otherID, other) in sessions where otherID != id && other.pid == s.pid {
                remove(otherID)
            }
        }

        sessions[id] = s
        if !replay, old != s.phase { onTransition?(s, old) }
    }

    func loadSpool() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.spool, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            ingest(obj, replay: true)
        }
        prune()
    }

    func startHousekeeping() {
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.prune() }
    }

    /// Forget sessions whose process has gone away without a SessionEnd.
    func prune() {
        let now = Date()
        for (id, s) in sessions {
            let gone: Bool
            if s.pid > 0 {
                gone = kill(s.pid, 0) != 0 && errno == ESRCH
            } else {
                gone = now.timeIntervalSince(s.updatedAt) > 6 * 3600
            }
            if gone { remove(id) }
        }
    }

    func remove(_ id: String) {
        sessions[id] = nil
        if let f = Paths.spoolFile(id) { try? FileManager.default.removeItem(at: f) }
        onRemove?(id)
    }
}

enum Git {
    /// The repository root containing `cwd`, if any.
    static func root(for cwd: String) -> URL? {
        guard !cwd.isEmpty else { return nil }
        var url = URL(fileURLWithPath: cwd)
        for _ in 0..<24 {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url }
            if url.path == "/" { return nil }
            url.deleteLastPathComponent()
        }
        return nil
    }

    static func branch(for cwd: String) -> String? {
        guard let root = root(for: cwd) else { return nil }
        let git = root.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: git.path, isDirectory: &isDir)
        var head = git.appendingPathComponent("HEAD")
        if !isDir.boolValue,  // worktree or submodule: .git is a file pointing elsewhere
           let link = try? String(contentsOf: git, encoding: .utf8),
           let r = link.range(of: "gitdir:") {
            let dir = link[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            head = URL(fileURLWithPath: dir, relativeTo: root).appendingPathComponent("HEAD")
        }
        guard let ref = try? String(contentsOf: head, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if ref.hasPrefix("ref: refs/heads/") { return String(ref.dropFirst(16)) }
        return String(ref.prefix(7))
    }
}
