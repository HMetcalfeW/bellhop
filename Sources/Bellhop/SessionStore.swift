import Darwin
import Foundation
import Observation

enum Paths {
    static var support = FileManager.default.homeDirectoryForCurrentUser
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
    /// Finds a title outside the hook stream: (agent, session id, transcript path) -> title.
    @ObservationIgnored var titleLookup: ((_ agent: String, _ id: String, _ transcriptPath: String?) -> String?)?
    /// Finds a model and a Codex originator outside the hook stream, same arguments as `titleLookup`.
    @ObservationIgnored var detailsLookup: ((_ agent: String, _ id: String, _ transcriptPath: String?) -> TitleLookup.Details?)?
    @ObservationIgnored private var timer: Timer?
    /// Replayed from the spool and not yet confirmed by a live event.
    @ObservationIgnored private var restored: Set<String> = []
    /// Per session, per background shell: consecutive prune ticks its process was not found.
    @ObservationIgnored private var shellMisses: [String: [String: Int]] = [:]

    // Store access, scheduling, and result delivery share the caller's UI thread. Workers
    // receive value snapshots only; never read observable state from the utility queue.
    @ObservationIgnored private static let metadataQueue = DispatchQueue(label: "bellhop.metadata", qos: .utility)
    @ObservationIgnored private let metadataWork: (@escaping () -> Void) -> Void
    @ObservationIgnored private let metadataDelivery: (@escaping () -> Void) -> Void
    @ObservationIgnored var branchLookup: (String) -> String? = Git.branch
    @ObservationIgnored private var branchRequests: [String: UUID] = [:]
    @ObservationIgnored private var titleContexts: [String: UUID] = [:]
    @ObservationIgnored private var titleApplied: [String: Int] = [:]
    @ObservationIgnored private var metadataRevision = 0
    @ObservationIgnored private var modelRevision: [String: Int] = [:]
    @ObservationIgnored private var originatorRevision: [String: Int] = [:]
    @ObservationIgnored private var pendingDetails: [String: Int] = [:]

    init(metadataWork: @escaping (@escaping () -> Void) -> Void = { SessionStore.metadataQueue.async(execute: $0) },
         metadataDelivery: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.metadataWork = metadataWork
        self.metadataDelivery = metadataDelivery
    }

    /// Subagents running across all live sessions.
    var runningSubagentTotal: Int {
        sessions.values.reduce(0) { $0 + $1.runningSubagentCount }
    }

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
        if ts < s.updatedAt {  // hooks can race; drop stale ones
            if name == "SubagentStop" { endOvertakenSubagent(&s, ev) }
            return
        }
        metadataRevision += 1
        let revision = metadataRevision
        let old = s.phase
        let oldCwd = s.cwd

        if let pid = (envelope["pid"] as? NSNumber)?.int32Value, pid > 0 { s.pid = pid }
        if let tty = envelope["tty"] as? String, !tty.isEmpty { s.tty = tty }
        if let env = envelope["env"] as? [String: String], !env.isEmpty { s.env = env }
        if let agent = envelope["agent"] as? String { s.agent = agent }

        s.apply(name, ev, at: ts)

        if s.cwd != oldCwd { s.branch = nil }
        let refreshBranch = s.cwd != oldCwd || name == "SessionStart" || name == "Stop"
        let refreshTitle = replay || ["SessionStart", "UserPromptSubmit", "Stop"].contains(name)
        if sessions[id]?.agent != s.agent || titleContexts[id] == nil {
            titleContexts[id] = UUID()
            titleApplied[id] = nil
            modelRevision[id] = nil
            originatorRevision[id] = nil
            pendingDetails[id] = nil
        }
        // Even a repeated hook model on a non-refresh event supersedes older work.
        if let model = ev["model"] as? String, !model.isEmpty { modelRevision[id] = revision }
        if refreshBranch { branchRequests[id] = UUID() }

        // Claude's /clear starts a new session id in the same process; drop the old one. A Codex
        // host process serves many threads, so a shared pid says nothing there.
        if name == "SessionStart", s.pid > 0, s.agent == "claude" {
            for (otherID, other) in sessions where otherID != id && other.pid == s.pid && other.agent == "claude" {
                remove(otherID)
            }
        }

        sessions[id] = s
        if replay { restored.insert(id) } else { restored.remove(id) }
        refreshMetadata(s, revision: revision, branch: refreshBranch, title: refreshTitle,
                        transcriptPath: ev["transcript_path"] as? String)
        if !replay, old != s.phase { onTransition?(s, old) }
    }

    private func refreshMetadata(_ session: AgentSession, revision: Int, branch: Bool, title: Bool, transcriptPath: String?) {
        let id = session.id, cwd = session.cwd, agent = session.agent
        let branchToken = branch ? branchRequests[id] : nil
        let titleContext = titleContexts[id]
        let lookup = title ? titleLookup : nil
        let details = title ? detailsLookup : nil
        guard branch || lookup != nil || details != nil else { return }
        let branchLookup = self.branchLookup
        let deliver = metadataDelivery
        if details != nil { pendingDetails[id] = revision }
        metadataWork { [weak self] in
            let foundBranch = branch ? branchLookup(cwd) : nil
            let foundTitle = lookup?(agent, id, transcriptPath)
            let foundDetails = details?(agent, id, transcriptPath)
            deliver { [weak self] in
                guard let self, var current = self.sessions[id] else { return }
                if self.titleContexts[id] == titleContext, self.pendingDetails[id] == revision {
                    self.pendingDetails[id] = nil
                }
                if let branchToken, self.branchRequests[id] == branchToken, current.cwd == cwd {
                    current.branch = foundBranch
                }
                // An unrelated hook must not throw away a useful title. A newer nil or
                // empty lookup also leaves the last successful lookup intact.
                if lookup != nil, self.titleContexts[id] == titleContext,
                   revision > (self.titleApplied[id] ?? 0), let foundTitle, !foundTitle.isEmpty {
                    current.foundTitle = foundTitle
                    self.titleApplied[id] = revision
                }
                if self.titleContexts[id] == titleContext, let foundDetails {
                    if let model = foundDetails.model, !model.isEmpty,
                       revision > (self.modelRevision[id] ?? 0) {
                        current.model = model
                        self.modelRevision[id] = revision
                    }
                    if let originator = foundDetails.originator,
                       revision > (self.originatorRevision[id] ?? 0) {
                        current.originator = originator
                        self.originatorRevision[id] = revision
                    }
                }
                if current.branch != self.sessions[id]?.branch || current.foundTitle != self.sessions[id]?.foundTitle ||
                    current.model != self.sessions[id]?.model || current.originator != self.sessions[id]?.originator {
                    self.sessions[id] = current
                }
            }
        }
    }

    /// How long a deferred jump waits for origin metadata before it goes ahead without it.
    @ObservationIgnored var jumpDeferralLimit: TimeInterval = 1

    /// Wait behind already submitted origin metadata before choosing a Codex jump route.
    /// The fence performs no I/O and cancels if the session was replaced in the meantime. If the
    /// metadata queue has not got there within `jumpDeferralLimit`, the jump goes ahead with
    /// what is known, so a click is never swallowed by a slow lookup.
    func deferJumpIfNeeded(_ id: String, completion: @escaping (AgentSession) -> Void) -> Bool {
        guard let session = sessions[id], session.agent == "codex", session.originator == nil,
              pendingDetails[id] != nil, let context = titleContexts[id] else { return false }
        let deliver = metadataDelivery
        let settled = Flag()
        let finish: (SessionStore?) -> Void = { store in
            guard !settled.value else { return }
            settled.value = true
            guard let store, store.titleContexts[id] == context, let current = store.sessions[id] else { return }
            completion(current)
        }
        metadataWork { [weak self] in
            deliver { finish(self) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + jumpDeferralLimit) { [weak self] in finish(self) }
        return true
    }

    private final class Flag: @unchecked Sendable { var value = false }

    /// A subagent's `SubagentStop` comes from its own loop and can arrive after the main thread's
    /// `Stop`, whose snapshot still lists it. Dropping it would leave the session held at working
    /// with no sound until the subagent expires, so it is applied even though it is older.
    private func endOvertakenSubagent(_ s: inout AgentSession, _ ev: [String: Any]) {
        guard let agent = AgentSession.agentID(ev), let id = ev["session_id"] as? String else { return }
        let old = s.phase
        guard s.endSubagent(agent) else { return }
        sessions[id] = s
        if !restored.contains(id), old != s.phase { onTransition?(s, old) }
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

    /// Forget sessions whose process has gone away without a SessionEnd, drop background
    /// shells whose process is gone, then expire silent subagents. `descendants` lists the command lines under a pid.
    func prune(now: Date = Date(), alive: (Int32) -> Bool = Liveness.processExists,
               descendants: (Int32) -> [String] = ProcessTree.descendantCommands) {
        for (id, s) in sessions where Liveness.isGone(s, restored: restored.contains(id), now: now, alive: alive) {
            remove(id)
        }
        for (id, s) in sessions {
            guard s.agent == "claude", s.pid > 0, !s.shells.isEmpty else {
                shellMisses[id] = nil
                continue
            }
            // A command queued behind a permission prompt has no process yet: hold every shell
            // while the session waits on the human.
            if s.phase == .attention {
                shellMisses[id] = nil
                continue
            }
            let result = ShellLiveness.step(shells: s.shells, misses: shellMisses[id] ?? [:], commands: descendants(s.pid))
            shellMisses[id] = result.misses.isEmpty ? nil : result.misses
            if result.shells != s.shells { sessions[id]?.shells = result.shells }
        }
        expireSubagents(now: now)
    }

    /// A subagent that never sent `SubagentStop` must not hold a session at working forever.
    /// This is housekeeping, not a your-turn moment: it is late by up to the expiry, so it neither
    /// sounds nor peeks.
    private func expireSubagents(now: Date) {
        for (id, s) in sessions where !s.subagents.isEmpty {
            var next = s
            guard next.expireSubagents(now: now) else { continue }
            sessions[id] = next
        }
    }

    func remove(_ id: String) {
        sessions[id] = nil
        restored.remove(id)
        shellMisses[id] = nil
        branchRequests[id] = nil
        titleContexts[id] = nil
        titleApplied[id] = nil
        modelRevision[id] = nil
        originatorRevision[id] = nil
        pendingDetails[id] = nil
        if let f = Paths.spoolFile(id) { try? FileManager.default.removeItem(at: f) }
        onRemove?(id)
    }
}

enum Liveness {
    static let idleExpiry: TimeInterval = 6 * 3600

    /// Claude's pid is the session's own process. Codex's pid is a host shared by many threads,
    /// so a live host cannot vouch for a thread that was only restored from the spool.
    static func isGone(_ s: AgentSession, restored: Bool, now: Date,
                       alive: (Int32) -> Bool) -> Bool {
        let idle = now.timeIntervalSince(s.updatedAt) > idleExpiry
        if s.pid <= 0 { return idle }
        if !alive(s.pid) { return true }
        return s.agent == "codex" && restored && idle
    }

    static func processExists(_ pid: Int32) -> Bool {
        !(kill(pid, 0) != 0 && errno == ESRCH)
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
