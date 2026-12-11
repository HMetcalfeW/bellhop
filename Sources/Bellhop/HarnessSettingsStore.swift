import BellhopSupport
import Foundation
import Observation

/// The app target declares its own internal `Harness` (`ModelNames.swift`), which shadows
/// `BellhopSupport.Harness` here. This is the support library's type under a name that cannot clash.
typealias AgentHarness = BellhopSupport.Harness

/// Runs `bellhop-hook harness-config read` through an injectable runner and keeps the last
/// snapshot per harness (plan 8.1). Inert by default: `HarnessSettingsStore()` never calls a runner
/// and never reads a file, so a test or a snapshot cannot touch a real home. Call it from the queue
/// the runner reports on (the main queue in the app).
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
        for (harness, snapshot) in snapshots { self.kept[Kept(harness: harness, cwd: snapshot.cwd)] = snapshot }
    }

    func load(_ harness: AgentHarness) -> Load { loads[harness] ?? .idle }

    /// The last good snapshot of `harness` read for `cwd` (nil: "Your defaults"), or nil.
    func snapshot(_ harness: AgentHarness, cwd: String?) -> HarnessSnapshot? {
        kept[Kept(harness: harness, cwd: cwd)]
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

    /// The snapshot the app accepts, or nil: `HarnessSnapshot.decode` (at most 1 MB, `v` 1, the
    /// harness that was asked for).
    static func decode(_ output: String, expecting harness: AgentHarness) -> HarnessSnapshot? {
        HarnessSnapshot.decode(output, expecting: harness)
    }

    private func finish(_ harness: AgentHarness, cwd: String?, token: Int, code: Int32, output: String) {
        guard token == generation[harness] else { return }
        if code == 0, let snapshot = Self.decode(output, expecting: harness) {
            // One folder per harness besides the defaults, so a long session cannot pile up megabytes.
            if cwd != nil { kept = kept.filter { $0.key.harness != harness || $0.key.cwd == nil } }
            kept[Kept(harness: harness, cwd: cwd)] = snapshot
            loads[harness] = .loaded(snapshot)
        } else {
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
