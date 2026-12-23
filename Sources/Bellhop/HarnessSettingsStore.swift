import BellhopSupport
import Foundation
import Observation

/// The app target declares its own internal `Harness` (`ModelNames.swift`), which shadows
/// `BellhopSupport.Harness` here. This is the support library's type under a name that cannot clash.
typealias AgentHarness = BellhopSupport.Harness

/// Runs `bellhop-hook harness-config read` and `write` through an injectable runner and keeps the
/// last snapshot per harness. Inert by default: `HarnessSettingsStore()` never calls a runner
/// and never reads or writes a file, so a test or a snapshot cannot touch a real home. Call it from
/// the queue the runner reports on (the main queue in the app).
@Observable
final class HarnessSettingsStore {
    typealias Runner = (_ executable: String, _ args: [String], _ completion: @escaping (Int32, String) -> Void) -> Void

    /// Exits 3, 4, 5 and 6 of the read contract; any other exit, and output that does not decode.
    enum Failure: Equatable { case unparsable, noProgram, noAnswer, unreadable, other }
    enum Load: Equatable { case idle, loading, loaded(HarnessSnapshot), failed(Failure) }

    /// A Codex read starts `codex app-server`, so an unforced refresh reuses a result this long.
    static let refreshInterval: TimeInterval = 5 * 60

    /// A store whose runner is never called and whose loads stay `.idle`. Each call is a new one:
    /// `onChange` belongs to whoever holds it.
    static var inert: HarnessSettingsStore { HarnessSettingsStore() }

    /// Where each harness stands. A harness never read is `.idle`.
    private(set) var loads: [AgentHarness: Load] = [:]
    /// What was read, and for which folder: a snapshot read for a project folder is not "Your defaults".
    struct Kept: Hashable {
        let harness: AgentHarness
        let cwd: String?
    }

    /// The last good snapshot of each harness and folder, kept through a refresh or a failure. Besides
    /// "Your defaults", only the latest folder of a harness is kept.
    private(set) var kept: [Kept: HarnessSnapshot] = [:]
    /// Retained snapshots whose latest completed read failed, even while a retry is pending.
    private var staleSnapshots: Set<Kept> = []
    /// The last good snapshot of each harness for "Your defaults" (the root row reads these).
    var last: [AgentHarness: HarnessSnapshot] {
        var defaults: [AgentHarness: HarnessSnapshot] = [:]
        for (key, snapshot) in kept where key.cwd == nil { defaults[key.harness] = snapshot }
        return defaults
    }
    /// Called after `loads` changes.
    @ObservationIgnored var onChange: (() -> Void)?

    private let binary: String
    private let runner: Runner?
    private let now: () -> Date
    /// Bumped by every read of a harness, so a slow older reply cannot overwrite a newer state.
    @ObservationIgnored private var generation: [AgentHarness: Int] = [:]
    /// What the last read asked for and when it started, to throttle an unforced refresh.
    @ObservationIgnored private var started: [AgentHarness: (cwd: String?, models: Bool, at: Date)] = [:]

    init(binary: String, runner: @escaping Runner, now: @escaping () -> Date = Date.init) {
        self.binary = binary
        self.runner = runner
        self.now = now
    }

    /// The inert store: no runner at all.
    init() {
        binary = ""
        runner = nil
        now = Date.init
    }

    /// An inert store that already holds `loads`, for demo states and tests. Every loaded snapshot is
    /// kept, plus `kept` for a harness that failed over an earlier good read, each under the folder
    /// the snapshot names (`cwd`).
    convenience init(demo loads: [AgentHarness: Load], kept: [AgentHarness: HarnessSnapshot] = [:]) {
        self.init()
        self.loads = loads
        var snapshots = kept
        for (harness, load) in loads {
            if case .loaded(let snapshot) = load { snapshots[harness] = snapshot }
        }
        for (harness, snapshot) in snapshots {
            let key = Kept(harness: harness, cwd: snapshot.cwd)
            self.kept[key] = snapshot
            if case .failed? = loads[harness] { staleSnapshots.insert(key) }
        }
    }

    func load(_ harness: AgentHarness) -> Load { loads[harness] ?? .idle }

    func hasPendingRead(_ harness: AgentHarness, cwd: String?) -> Bool {
        guard let request = started[harness], request.cwd == cwd else { return false }
        return load(harness) == .loading
    }

    /// The last good snapshot of `harness` read for `cwd` (nil: "Your defaults"), or nil.
    func snapshot(_ harness: AgentHarness, cwd: String?) -> HarnessSnapshot? {
        kept[Kept(harness: harness, cwd: cwd)]
    }

    func isSnapshotStale(_ harness: AgentHarness, cwd: String?) -> Bool {
        staleSnapshots.contains(Kept(harness: harness, cwd: cwd))
    }

    /// Reads `harness`. `models` passes `--models` (Codex's `model/list`, which may go online), so
    /// only the open Agents page asks for it. Unless `force`, a read that started under
    /// `refreshInterval` ago for the same folder, and that did not need models the earlier one
    /// lacked, is reused, a failed or a still-running one included. A forced read supersedes one in flight.
    func refresh(_ harness: AgentHarness, cwd: String?, force: Bool = false, models: Bool = false) {
        guard let runner else { return }
        let wantModels = models && harness == .codex
        if !force, let earlier = started[harness], earlier.cwd == cwd, earlier.models || !wantModels,
           now().timeIntervalSince(earlier.at) < Self.refreshInterval {
            return
        }
        let token = (generation[harness] ?? 0) + 1
        generation[harness] = token
        started[harness] = (cwd, wantModels, now())
        loads[harness] = .loading
        onChange?()
        var args = ["harness-config", "read", harness.rawValue]
        if let cwd { args += ["--cwd", cwd] }
        if wantModels { args.append("--models") }
        runner(binary, args) { [weak self] code, output in
            self?.finish(harness, cwd: cwd, token: token, code: code, output: output)
        }
    }

    /// Asks the hook to write one setting. The request travels as one JSON argument: a child started
    /// by `Run.detached` has no stdin, and nothing in a request is secret. An inert store, or a
    /// request that cannot be encoded, answers `failed` at once so a page never waits on a write
    /// that was not sent. The caller reads again after every result: the store never edits a snapshot.
    func write(_ request: HarnessWriteRequest, completion: @escaping (HarnessWriteResult) -> Void) {
        guard let runner, let argument = Self.argument(for: request) else {
            completion(HarnessWriteResult(status: "failed"))
            return
        }
        runner(binary, ["harness-config", "write", argument]) { code, output in
            completion(Self.result(exit: code, output: output))
        }
    }

    /// The snapshot the app accepts, or nil: `HarnessSnapshot.decode` (at most 1 MB, `v` 1, the
    /// harness that was asked for).
    static func decode(_ output: String, expecting harness: AgentHarness) -> HarnessSnapshot? {
        HarnessSnapshot.decode(output, expecting: harness)
    }

    /// The request as the one argument of `harness-config write`; nil when it is over the 16 KB the
    /// hook accepts.
    static func argument(for request: HarnessWriteRequest) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(request), data.count <= HarnessContract.maxRequestBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Every status the contract names. The success pair comes with exit 0 and the others with exit 1.
    private static let successStatuses: Set<String> = ["ok", "overridden"]
    private static let failureStatuses: Set<String> = [
        "refused", "conflict", "unparsable", "invalid", "readonly", "backupFailed", "failed",
    ]

    /// What a write's exit and output mean. Exit 2, any other exit, output that does not decode, a
    /// version other than 1, an unknown status, and a status that disagrees with the exit are all
    /// `failed`: the write is then treated as not done, and the page reads again.
    static func result(exit code: Int32, output: String) -> HarnessWriteResult {
        let failed = HarnessWriteResult(status: "failed")
        guard code == 0 || code == 1, output.utf8.count <= 64 * 1024,
              let result = try? JSONDecoder().decode(HarnessWriteResult.self, from: Data(output.utf8)),
              result.v == 1 else { return failed }
        let known = code == 0 ? successStatuses : failureStatuses
        return known.contains(result.status) ? result : failed
    }

    private func finish(_ harness: AgentHarness, cwd: String?, token: Int, code: Int32, output: String) {
        guard token == generation[harness] else { return }
        let key = Kept(harness: harness, cwd: cwd)
        if code == 0, let snapshot = Self.decode(output, expecting: harness) {
            // One folder per harness besides the defaults, so a long session cannot pile up megabytes.
            if cwd != nil { kept = kept.filter { $0.key.harness != harness || $0.key.cwd == nil } }
            kept[key] = snapshot
            staleSnapshots.remove(key)
            staleSnapshots.formIntersection(kept.keys)
            loads[harness] = .loaded(snapshot)
        } else {
            if kept[key] != nil { staleSnapshots.insert(key) }
            loads[harness] = .failed(Self.failure(forExit: code))
        }
        onChange?()
    }

    /// Exit 0 with output that does not decode is `.other` as well.
    private static func failure(forExit code: Int32) -> Failure {
        switch code {
        case 3: .unparsable
        case 4: .noProgram
        case 5: .noAnswer
        case 6: .unreadable
        default: .other
        }
    }
}
