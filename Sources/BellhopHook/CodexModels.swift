import BellhopSupport
import Darwin
import Foundation

/// `bellhop-hook codex-models`: the models Codex offers for a new task, as one JSON object.
///
/// The account's own list comes first (`model/list` on `codex app-server`); if that fails, times
/// out or is empty, the catalog built into the installed Codex answers (`codex debug models
/// --bundled`, offline). Both children get the allow-listed environment and a time limit, and
/// neither is ever asked for a credential. Nothing is written anywhere and no file in the Codex
/// home is opened here.
///
///   stdout  {"v":1,"source":"account"|"bundled","models":[{"id","name","efforts"[,"isDefault"]}]}
///   exit    0 printed a list; 4 no Codex, or neither source gave a list (stdout is empty)
enum CodexModels {
    static let failureExit: Int32 = 4
    /// The app-server's whole budget, handshake included. The bundled dump follows it on failure.
    static let appServerLimit: TimeInterval = 4
    static let bundledLimit: TimeInterval = 5
    /// The bundled catalog is about 920 KB because each entry carries its instructions.
    static let bundledCap = 2 * 1024 * 1024

    struct Entry: Equatable {
        let id: String
        let name: String
        let efforts: [String]
        /// `true` on the account's default model, as the app-server says; nil everywhere else (the
        /// bundled catalog names no default), and then the key is left out of the output.
        let isDefault: Bool?
    }

    enum Source: String { case account, bundled }

    static func run() -> Int32 {
        guard let codex = CodexInstaller.findCodex() else { return fail("codex not found") }
        let home = CodexInstaller.codexHome
        var source = Source.account
        var entries = accountModels(codex: codex, home: home)
        if entries == nil {
            source = .bundled
            entries = bundledModels(codex: codex, home: home)
        }
        guard let entries, let json = render(entries, source: source) else {
            return fail("no model list from the account or the bundled catalog")
        }
        print(String(decoding: json, as: UTF8.self))
        return 0
    }

    private static func fail(_ reason: String) -> Int32 {
        FileHandle.standardError.write(Data("bellhop-hook codex-models: \(reason)\n".utf8))
        return failureExit
    }

    // MARK: The account's list

    private static func accountModels(codex: URL, home: URL) -> [Entry]? {
        do {
            let raw = try CodexRPC.modelList(codex: codex, home: home, overall: appServerLimit)
            let entries = parseAccount(raw)
            if entries.isEmpty { note("app-server returned no models; using the bundled catalog") }
            return entries.isEmpty ? nil : entries
        } catch {
            note("app-server: \(error); using the bundled catalog")
            return nil
        }
    }

    /// `model/list` entries. `model` is the value for `-m`; hidden entries are dropped again here
    /// in case the server sends them anyway. The server's order is kept.
    static func parseAccount(_ raw: [[String: Any]]) -> [Entry] {
        raw.compactMap { m in
            guard m["hidden"] as? Bool != true,
                  let id = (m["model"] as? String) ?? (m["id"] as? String), !id.isEmpty
            else { return nil }
            let efforts = (m["supportedReasoningEfforts"] as? [Any] ?? []).compactMap { item -> String? in
                if let s = item as? String { return s }
                return (item as? [String: Any])?["reasoningEffort"] as? String
            }
            return Entry(id: id, name: nonEmpty(m["displayName"] as? String) ?? id, efforts: efforts,
                         isDefault: m["isDefault"] as? Bool == true ? true : nil)
        }
    }

    // MARK: The bundled catalog

    private static func bundledModels(codex: URL, home: URL) -> [Entry]? {
        switch bundledOutput(codex: codex, home: home, limit: bundledLimit, cap: bundledCap) {
        case .failure(let failure):
            note("codex debug models --bundled: \(failure.reason)")
            return nil
        case .success(let data):
            guard let entries = parseBundled(data), !entries.isEmpty else {
                note("codex debug models --bundled: no usable models in the output")
                return nil
            }
            return entries
        }
    }

    /// Entries whose `visibility` is `list`, ordered by `priority` (file order breaks a tie).
    static func parseBundled(_ data: Data) -> [Entry]? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = object["models"] as? [[String: Any]]
        else { return nil }
        var listed: [(priority: Double, index: Int, entry: Entry)] = []
        for (index, m) in models.enumerated() {
            guard m["visibility"] as? String == "list", let slug = m["slug"] as? String, !slug.isEmpty else { continue }
            let levels = m["supported_reasoning_levels"] as? [[String: Any]] ?? []
            let entry = Entry(id: slug, name: nonEmpty(m["display_name"] as? String) ?? slug,
                              efforts: levels.compactMap { $0["effort"] as? String }, isDefault: nil)
            listed.append(((m["priority"] as? NSNumber)?.doubleValue ?? .infinity, index, entry))
        }
        listed.sort { ($0.priority, $0.index) < ($1.priority, $1.index) }
        return listed.map(\.entry)
    }

    struct Failure: Error { let reason: String }

    /// What the reader thread has gathered. The child's output is far larger than a pipe holds, so
    /// it is read while the child runs; a reader that waited for the exit would deadlock against a
    /// child blocked on a full pipe.
    private final class Collector {
        private let lock = NSLock()
        private var bytes = Data()
        private var over = false
        let finished = DispatchSemaphore(value: 0)

        var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
        var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return over }

        func read(fd: Int32, cap: Int) {
            defer { finished.signal() }
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return }
                lock.lock()
                bytes.append(contentsOf: chunk[0..<n])
                let tooBig = bytes.count > cap
                if tooBig { over = true }
                lock.unlock()
                if tooBig { return }
            }
        }
    }

    /// `codex debug models --bundled`'s stdout. The child is killed when the limit passes or the
    /// output goes over `cap`; a non-zero exit is a failure whatever it printed.
    static func bundledOutput(codex: URL, home: URL, limit: TimeInterval, cap: Int) -> Result<Data, Failure> {
        let process = Process()
        process.executableURL = codex
        process.arguments = ["debug", "models", "--bundled"]
        process.environment = ChildEnvironment.codexAppServer(from: ProcessInfo.processInfo.environment, codexHome: home.path)
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let deadline = Date().addingTimeInterval(limit)
        do { try process.run() } catch { return .failure(Failure(reason: "could not start: \(error)")) }
        // Without this the parent's copy of the write end keeps the pipe open and EOF never comes.
        try? pipe.fileHandleForWriting.close()

        let collector = Collector()
        let fd = pipe.fileHandleForReading.fileDescriptor
        // The closure holds the pipe, so its descriptor stays valid for as long as the reader runs.
        DispatchQueue.global().async { withExtendedLifetime(pipe) { collector.read(fd: fd, cap: cap) } }

        let reached = collector.finished.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .success
        if reached, collector.overflowed {
            stop(process)
            return .failure(Failure(reason: "output is over \(cap) bytes"))
        }
        while reached, process.isRunning, Date() < deadline { usleep(10_000) }
        guard reached, !process.isRunning else {
            stop(process)
            return .failure(Failure(reason: "did not finish within \(Int(limit)) seconds"))
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            return .failure(Failure(reason: "exited with status \(process.terminationStatus)"))
        }
        return .success(collector.data)
    }

    /// SIGTERM first, so a launcher can pass it on, then SIGKILL; returns once the child is gone.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        var limit = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < limit { usleep(10_000) }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        limit = Date().addingTimeInterval(2)
        while process.isRunning && Date() < limit { usleep(10_000) }
    }

    // MARK: Output

    static func render(_ entries: [Entry], source: Source) -> Data? {
        let models: [[String: Any]] = entries.map { entry in
            var model: [String: Any] = ["id": entry.id, "name": entry.name, "efforts": entry.efforts]
            if let isDefault = entry.isDefault { model["isDefault"] = isDefault }
            return model
        }
        let document: [String: Any] = ["v": 1, "source": source.rawValue, "models": models]
        return try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    private static func note(_ message: String) {
        FileHandle.standardError.write(Data("bellhop-hook codex-models: \(message)\n".utf8))
    }
}
