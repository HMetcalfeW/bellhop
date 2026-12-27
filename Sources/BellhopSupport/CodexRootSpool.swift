import Darwin
import Foundation

public enum CodexRootSpool {
    private static let cutoffKey = "codex_request_cutoff"
    private static let interruptKey = "codex_worker_interrupt"

    public static func requestCutoff(in envelope: [String: Any]) -> Date? {
        guard envelope["agent"] as? String == "codex",
              let event = envelope["event"] as? [String: Any],
              let time = CodexSpool.timestamp(envelope) else { return nil }
        let name = event["hook_event_name"] as? String
        let startsSession = name == "SessionStart" && event["source"] as? String != "compact"
        if startsSession || name == "UserPromptSubmit" { return time }
        return persistedCutoff(in: envelope, key: cutoffKey, at: time)
    }

    public static func interruptCutoff(in envelope: [String: Any]) -> Date? {
        guard envelope["agent"] as? String == "codex",
              let event = envelope["event"] as? [String: Any],
              let time = CodexSpool.timestamp(envelope) else { return nil }
        let name = event["hook_event_name"] as? String
        if name == "Interrupt" || (name == "StopFailure" && !isOtherThreadFailure(event)) { return time }
        return persistedCutoff(in: envelope, key: interruptKey, at: time)
    }

    private static func isOtherThreadFailure(_ event: [String: Any]) -> Bool {
        guard event["hook_event_name"] as? String == "StopFailure",
              let session = event["session_id"] as? String,
              let thread = CodexRollout.rolloutThreadID(CodexRollout.transcriptPath(in: event)) else { return false }
        return thread.caseInsensitiveCompare(session) != .orderedSame
    }

    private static func persistedCutoff(in envelope: [String: Any], key: String, at time: Date) -> Date? {
        guard let timestamp = (envelope[key] as? NSNumber)?.doubleValue,
              timestamp.isFinite, timestamp <= time.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    /// Serializes root spool replacements across independent hook processes. An older prompt
    /// can still dismiss a worker request after a newer tool envelope has reached disk.
    public static func save(_ envelope: [String: Any], at file: URL, wait: Duration = .milliseconds(25)) throws {
        guard let time = CodexSpool.timestamp(envelope), let event = envelope["event"] as? [String: Any],
              let session = event["session_id"] as? String,
              !CodexRollout.blocksUnclassifiedRootEvent(event, sessionID: session),
              !isOtherThreadFailure(event) else { return }
        try CodexSpool.withLock(for: file, wait: wait) {
            let id = file.deletingPathExtension().lastPathComponent
            let ends = CodexSpoolEnds(in: file.deletingLastPathComponent(), id: id, worker: false)
            let previous = CodexSpool.read(file).flatMap { previous -> [String: Any]? in
                let oldEvent = previous["event"] as? [String: Any]
                return oldEvent?["session_id"] as? String == session ? previous : nil
            }
            let previousIsNewer = previous.flatMap(CodexSpool.timestamp).map { $0 > time } ?? false
            if event["hook_event_name"] as? String == "SessionEnd" {
                guard !previousIsNewer else { return }
                try ends.remember(at: time)
                if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
                return
            }
            guard time.timeIntervalSince1970 > ends.timestamp else { return }
            var next = previousIsNewer ? previous ?? envelope : envelope
            let cutoff = [requestCutoff(in: envelope), previous.flatMap(requestCutoff(in:))].compactMap { $0 }.max()
            next[cutoffKey] = cutoff?.timeIntervalSince1970
            let interruption = [interruptCutoff(in: envelope), previous.flatMap(interruptCutoff(in:))]
                .compactMap { $0 }.max()
            next[interruptKey] = interruption?.timeIntervalSince1970
            try CodexSpool.write(next, to: file)
        }
    }
}

public enum CodexSpool {
    /// `wait` is what the try that found the lock taken was given.
    public enum Failure: Error { case busy(wait: Duration) }

    private static let pendingDirectory = ".codex-pending"
    /// Locked shared by every write, so ids do not wait on each other. A hook or app still running that
    /// locks it exclusively for its writes, and these, shut each other out.
    private static let folderLock = ".codex-root-spool.lock"
    /// A fixed set: a lock file cannot be removed safely, so one per id would pile up.
    private static let lockSlots: UInt32 = 32

    public static func save(_ envelope: [String: Any], in directory: URL, home: URL) throws {
        guard envelope["agent"] as? String == "codex",
              let event = envelope["event"] as? [String: Any],
              let session = event["session_id"] as? String, !session.isEmpty else { return }
        var workers = CodexWorkerSpool(home: home)
        let child = workers.workerID(in: envelope)
        let id = child ?? session
        guard safeID(id) else { return }
        let file = directory.appendingPathComponent("\(id).json")
        try save(envelope, at: file, child: child, with: &workers)
    }

    private static func save(_ envelope: [String: Any], at file: URL, child: String?,
                             with workers: inout CodexWorkerSpool, wait: Duration = .milliseconds(25)) throws {
        do {
            if let child {
                try workers.save(envelope, workerID: child, at: file, wait: wait)
            } else {
                try CodexRootSpool.save(envelope, at: file, wait: wait)
            }
        } catch Failure.busy {
            let id = file.deletingPathExtension().lastPathComponent
            var pending: [String: Any] = ["id": id, "envelope": envelope]
            if let child, let event = envelope["event"] as? [String: Any], let session = event["session_id"] as? String {
                pending["worker"] = true
                pending["session_hint"] = workers.sessionHint(in: event, session: session, workerID: child)
            }
            try writePending(pending, in: file.deletingLastPathComponent())
        }
    }

    /// The existing spool can be replayed immediately when no writes were deferred.
    public static func hasPending(in directory: URL) -> Bool {
        !pendingFiles(in: directory).isEmpty
    }

    /// Dismissal must also supersede hook events that already reached the journal.
    public static func discard(_ id: String, worker: Bool, in directory: URL, home: URL, at time: Date) throws {
        guard safeID(id) else { return }
        let envelope: [String: Any] = [
            "agent": "codex", "ts": time.timeIntervalSince1970,
            "event": ["hook_event_name": "SessionEnd", "session_id": id],
        ]
        var workers = CodexWorkerSpool(home: home)
        let file = directory.appendingPathComponent("\(id).json")
        try save(envelope, at: file, child: worker ? id : nil, with: &workers, wait: .zero)
    }

    /// Applies the deferred events, oldest first. One that fails stays on disk and holds back the later
    /// ones for its id, so they keep their order; other ids carry on. Throws `busy` if any id was locked,
    /// else the first other failure. `foundBusy` is a seam for tests, run as an id is found locked, with
    /// the time that try was given.
    public static func recover(in directory: URL, home: URL, foundBusy: (Duration) -> Void = { _ in }) throws {
        let pending = pendingRecords(in: directory).sorted {
            ($0.time, $0.endsSession ? 1 : 0, $0.file.lastPathComponent) <
                ($1.time, $1.endsSession ? 1 : 0, $1.file.lastPathComponent)
        }
        var held: Set<String> = []
        var busy: Failure?
        var failure: Error?
        // After one busy id the rest get a single try each, or the waits add up on a queue other work shares.
        var wait = Duration.milliseconds(25)
        for next in pending where !held.contains(next.id.lowercased()) {
            do {
                let target = directory.appendingPathComponent("\(next.id).json")
                if next.worker {
                    var workers = CodexWorkerSpool(home: home)
                    try workers.save(next.envelope, workerID: next.id, at: target,
                                     sessionHint: next.sessionHint, wait: wait)
                } else {
                    try CodexRootSpool.save(next.envelope, at: target, wait: wait)
                }
                try FileManager.default.removeItem(at: next.file)
            } catch let Failure.busy(used) {
                held.insert(next.id.lowercased())
                busy = .busy(wait: used)
                foundBusy(used)
                wait = .zero
            } catch {
                held.insert(next.id.lowercased())
                failure = failure ?? error
            }
        }
        if let busy { throw busy }
        if let failure { throw failure }
    }

    private static func pendingRecords(in directory: URL) -> [Pending] {
        pendingFiles(in: directory).compactMap { file in
            // A file that could not be read may be next time. Bytes that make no record never will.
            guard let bytes = try? Data(contentsOf: file) else { return nil }
            let record = Pending(file: file, bytes: bytes)
            if record == nil { try? FileManager.default.removeItem(at: file) }
            return record
        }
    }

    public static func pruneEndMarks(in directory: URL) {
        // An old end can still supersede a deferred write. Only collect it after recovery,
        // and keep marks longer than the maximum age of a restorable session.
        guard !hasPending(in: directory) else { return }
        CodexSpoolEnds.prune(in: directory)
    }

    public static func rootEnds(in directory: URL) -> [String: Date] {
        endMarks(in: directory, worker: false)
    }

    public static func workerEnds(in directory: URL) -> [String: Date] {
        endMarks(in: directory, worker: true)
    }

    private static func endMarks(in directory: URL, worker: Bool) -> [String: Date] {
        let folder = directory.appendingPathComponent(worker ? CodexSpoolEnds.workerFolder : CodexSpoolEnds.rootFolder)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var ends = files.reduce(into: [String: Date]()) { ends, file in
            let id = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", safeID(id) else { return }
            let timestamp = CodexSpoolEnds(in: directory, id: id, worker: worker).timestamp
            guard timestamp.isFinite else { return }
            ends[id] = Date(timeIntervalSince1970: timestamp)
        }
        if worker, let legacy = try? Data(contentsOf: directory.appendingPathComponent(".codex-worker-ends")),
           let timestamps = try? JSONDecoder().decode([String: Double].self, from: legacy) {
            for (id, timestamp) in timestamps where timestamp.isFinite && safeID(id) && ends[id] == nil {
                ends[id] = Date(timeIntervalSince1970: timestamp)
            }
        }
        return ends
    }

    private struct Pending {
        let file: URL
        let envelope: [String: Any]
        let id: String
        let worker: Bool
        let sessionHint: String?
        let time: Date
        let endsSession: Bool

        init?(file: URL, bytes: Data) {
            guard let record = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
                  let id = record["id"] as? String, safeID(id),
                  let envelope = record["envelope"] as? [String: Any],
                  envelope["agent"] as? String == "codex",
                  let event = envelope["event"] as? [String: Any], let time = timestamp(envelope) else { return nil }
            self.file = file
            self.id = id
            self.envelope = envelope
            self.time = time
            worker = record["worker"] as? Bool == true
            sessionHint = record["session_hint"] as? String
            endsSession = event["hook_event_name"] as? String == "SessionEnd"
        }
    }

    private static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private static func pendingFiles(in directory: URL) -> [URL] {
        let folder = directory.appendingPathComponent(pendingDirectory)
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
    }

    private static func writePending(_ pending: [String: Any], in directory: URL) throws {
        let folder = directory.appendingPathComponent(pendingDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(pending, to: folder.appendingPathComponent("\(UUID().uuidString).json"))
    }

    /// FNV-1a, because `Hasher` is seeded differently in each process. The id is lowercased because the
    /// file system usually ignores case, so two spellings can name one spool file.
    static func lockSlot(_ id: String) -> Int {
        let hash = id.lowercased().utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Int(hash % lockSlots)
    }

    /// The lock a write of the spool file `file` holds; ids in one slot share it.
    static func lockFile(for file: URL) -> URL {
        let slot = lockSlot(file.deletingPathExtension().lastPathComponent)
        return file.deletingLastPathComponent().appendingPathComponent(".codex-spool-\(slot).lock")
    }

    static func withLock(for file: URL, wait: Duration = .milliseconds(25), _ body: () throws -> Void) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Give concurrent hooks a chance to finish their write without using up the time
        // the hook has to forward the event to the running app. One deadline covers both locks.
        let deadline = ContinuousClock.now + wait
        let folder = try lock(directory.appendingPathComponent(folderLock), LOCK_SH, until: deadline, wait: wait)
        defer { unlock(folder) }
        let slot = try lock(lockFile(for: file), LOCK_EX, until: deadline, wait: wait)
        defer { unlock(slot) }
        try body()
    }

    /// The caller passes the returned descriptor to `unlock`.
    private static func lock(_ file: URL, _ operation: Int32, until deadline: ContinuousClock.Instant,
                             wait: Duration) throws -> Int32 {
        let descriptor = open(file.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(descriptor, operation | LOCK_NB) != 0 {
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EINTR else {
                close(descriptor)
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            guard ContinuousClock.now < deadline else {
                close(descriptor)
                throw Failure.busy(wait: wait)
            }
            usleep(2_000)
        }
        return descriptor
    }

    /// Closing alone can leave the lock taken: a process being spawned shares the descriptor until it execs.
    private static func unlock(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    static func write(_ envelope: [String: Any], to file: URL) throws {
        try JSONSerialization.data(withJSONObject: envelope).write(to: file, options: .atomic)
    }

    static func timestamp(_ envelope: [String: Any]) -> Date? {
        guard let time = (envelope["ts"] as? NSNumber)?.doubleValue, time.isFinite else { return nil }
        return Date(timeIntervalSince1970: time)
    }

    static func read(_ file: URL) -> [String: Any]? {
        guard let bytes = try? Data(contentsOf: file),
              let envelope = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              envelope["agent"] as? String == "codex",
              envelope["event"] is [String: Any]
        else { return nil }
        return envelope
    }
}

struct CodexSpoolEnds {
    fileprivate static let rootFolder = ".codex-ended-roots"
    fileprivate static let workerFolder = ".codex-ended-workers"
    private let file: URL
    let timestamp: Double

    init(in directory: URL, id: String, worker: Bool) {
        let folder = directory.appendingPathComponent(worker ? Self.workerFolder : Self.rootFolder)
        file = folder.appendingPathComponent("\(id).json")
        if let data = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(Double.self, from: data) {
            timestamp = value
        } else if worker,
                  let data = try? Data(contentsOf: directory.appendingPathComponent(".codex-worker-ends")),
                  let previous = try? JSONDecoder().decode([String: Double].self, from: data) {
            timestamp = previous[id] ?? -.infinity
        } else {
            timestamp = -.infinity
        }
    }

    func remember(at time: Date) throws {
        guard time.timeIntervalSince1970 > timestamp else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(time.timeIntervalSince1970).write(to: file, options: .atomic)
    }

    static func prune(in directory: URL) {
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        func expired(_ file: URL) -> Bool {
            guard let modified = try? file.resourceValues(forKeys: keys).contentModificationDate else { return false }
            return modified < cutoff
        }
        for name in [rootFolder, workerFolder] {
            let folder = directory.appendingPathComponent(name)
            let candidates = (try? FileManager.default.contentsOfDirectory(at: folder,
                                                                           includingPropertiesForKeys: Array(keys))) ?? []
            for file in candidates where expired(file) {
                let spool = directory.appendingPathComponent(file.lastPathComponent)
                try? CodexSpool.withLock(for: spool, wait: .zero) {
                    // Recheck a fresh URL under the lock in case a concurrent end replaced the mark.
                    if expired(URL(fileURLWithPath: file.path)) { try FileManager.default.removeItem(at: file) }
                }
            }
        }
    }
}
