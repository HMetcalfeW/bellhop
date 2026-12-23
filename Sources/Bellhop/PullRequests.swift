import BellhopSupport
import Foundation

/// An open pull request for a branch of the repository itself.
struct PullRequest: Equatable {
    enum CheckStatus: CaseIterable {
        case failure, pending, success

        var label: String {
            switch self {
            case .failure: "Checks failed"
            case .pending: "Checks pending"
            case .success: "Checks passed"
            }
        }
    }

    let number: Int
    let isDraft: Bool
    let url: URL
    /// Nil when gh's answer does not settle it, or once the answer is too old to say.
    var checkStatus: CheckStatus? = nil

    /// "#27", or "#27 draft".
    var label: String { isDraft ? "#\(number) draft" : "#\(number)" }

    /// "#27 draft · Checks failed", or `label` alone when there is no verdict.
    var labelWithChecks: String {
        [label, checkStatus?.label].compactMap { $0 }.joined(separator: RowText.metaSeparator)
    }

    /// gh's JSON, by head branch: same-repository pull requests only (a fork's `main` must not put
    /// its number on every row sitting on `main`). An element that is malformed is skipped by
    /// itself, and anything that is not a JSON array is an empty list. Two pull requests from one
    /// branch: the higher number.
    static func parse(_ data: Data) -> [String: PullRequest] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [:] }
        var byBranch: [String: PullRequest] = [:]
        for case let element as [String: Any] in list {
            guard let branch = element["headRefName"] as? String, !branch.isEmpty,
                  let pull = pullRequest(from: element)
            else { continue }
            if let existing = byBranch[branch], existing.number >= pull.number { continue }
            byBranch[branch] = pull
        }
        return byBranch
    }

    private static func pullRequest(from element: [String: Any]) -> PullRequest? {
        guard let number = integer(element["number"]), number > 0 else { return nil }
        if let cross = element["isCrossRepository"], !(cross is NSNull) {
            guard let cross = bool(cross), !cross else { return nil }
        }
        var draft = false
        if let value = element["isDraft"], !(value is NSNull) {
            guard let parsed = bool(value) else { return nil }
            draft = parsed
        }
        guard let text = element["url"] as? String, let url = validated(text, number: number) else { return nil }
        return PullRequest(number: number, isDraft: draft, url: url,
                           checkStatus: checkStatus(element["statusCheckRollup"]))
    }

    private enum CheckResult { case failure, pending, success, neutral, unknown }

    /// gh lists at most this many checks of a pull request and does not say whether there are more.
    private static let checkLimit = 100

    /// A known failure stands whatever else the list holds. Any other verdict needs a list that is
    /// whole and understood, since a check that was cut off or cannot be read may have failed.
    private static func checkStatus(_ rollup: Any?) -> CheckStatus? {
        guard let checks = rollup as? [Any], !checks.isEmpty else { return nil }
        let results = Set(checks.map(checkResult))
        if results.contains(.failure) { return .failure }
        guard checks.count < checkLimit, !results.contains(.unknown) else { return nil }
        if results.contains(.pending) { return .pending }
        return results.contains(.success) ? .success : nil
    }

    /// GitHub's two kinds of check: an Actions or app check run, and a commit status.
    private static func checkResult(_ value: Any) -> CheckResult {
        guard let check = value as? [String: Any] else { return .unknown }
        switch check["__typename"] as? String {
        case "CheckRun":
            return checkRunResult(check)
        case "StatusContext":
            switch check["state"] as? String {
            case "FAILURE", "ERROR": return .failure
            case "PENDING", "EXPECTED": return .pending
            case "SUCCESS": return .success
            default: return .unknown
            }
        default:
            return .unknown
        }
    }

    private static func checkRunResult(_ check: [String: Any]) -> CheckResult {
        switch check["status"] as? String {
        case "QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING":
            return .pending
        case "COMPLETED":
            switch check["conclusion"] as? String {
            case "FAILURE", "ACTION_REQUIRED", "CANCELLED", "STARTUP_FAILURE", "TIMED_OUT": return .failure
            case "SUCCESS": return .success
            case "NEUTRAL", "SKIPPED": return .neutral
            default: return .unknown
            }
        default:
            return .unknown
        }
    }

    /// `https://<host>[:<port>]/<owner>/<repo>/pull/<number>`: enterprise-compatible HTTPS PR URL.
    private static func validated(_ text: String, number: Int) -> URL? {
        GitHubURL.enterprisePullRequest(text, number: number)
    }

    /// A JSON number that is a whole number; never a string and never a boolean.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue)
        else { return nil }
        return number.intValue
    }

    private static func bool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

/// The GitHub CLI as Bellhop uses it. Tests replace both closures. Bellhop never reads gh's
/// configuration or tokens: gh finds its own sign-in through `HOME`.
struct GitHubCLI {
    var isInstalled: () -> Bool
    /// Lists `directory`'s open pull requests; `completion` runs on the main queue with gh's
    /// standard output, or nil when gh is missing, exits non-zero or runs out of time.
    var list: (_ directory: String, _ completion: @escaping (Data?) -> Void) -> Void
    /// Ends the gh process that `list` started, if it is still running: SIGTERM, then SIGKILL. Its
    /// completion still arrives, with nil.
    var cancel: () -> Void = {}

    /// Constant: nothing about a session is ever given to gh. The only input is the directory it runs in.
    static let arguments = ["pr", "list", "--state", "open",
                            "--json", "number,headRefName,isDraft,url,isCrossRepository,statusCheckRollup",
                            "--limit", "100"]
    static let timeout: TimeInterval = 10
    /// How long gh gets to exit after SIGTERM before it is killed.
    static let killGrace: TimeInterval = 2

    /// gh shells out to `git` to read the remotes, and a GUI app's own `PATH` has no Homebrew.
    private static let childPath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    /// Homebrew's gh, then `/usr/local`, then each absolute directory of `PATH`: the first
    /// executable file. A GUI app's `PATH` rarely has Homebrew, as with `CodexLocator`.
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                       isExecutable: (String) -> Bool = isExecutableFile) -> String? {
        let fixed = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        let searched = (environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init).filter { $0.hasPrefix("/") }
            .map { ($0 as NSString).appendingPathComponent("gh") }
        return (fixed + searched).first(where: isExecutable)
    }

    static func isExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// The child's whole environment: `HOME` and a fixed `PATH` that starts with gh's own directory.
    static func environment(gh: String, home: String) -> [String: String] {
        let directory = (gh as NSString).deletingLastPathComponent
        return ["HOME": home, "PATH": ([directory] + childPath).joined(separator: ":")]
    }

    /// gh is looked up again on every call, so one installed later is found.
    static func live(locate: @escaping () -> String? = { GitHubCLI.locate() },
                     timeout: TimeInterval = GitHubCLI.timeout,
                     killGrace: TimeInterval = GitHubCLI.killGrace,
                     schedule: Run.Schedule? = nil) -> GitHubCLI {
        let current = CurrentRun()
        return GitHubCLI(
            isInstalled: { locate() != nil },
            list: { directory, completion in
                guard let gh = locate() else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let handle = Run.Handle()
                current.set(handle)
                Run.detached(gh, arguments, queue: .main,
                             environment: environment(gh: gh, home: home),
                             directory: URL(fileURLWithPath: directory, isDirectory: true),
                             timeout: timeout, killGrace: killGrace, handle: handle,
                             discardStderr: true, schedule: schedule) { status, output in
                    completion(status == 0 ? Data(output.utf8) : nil)
                }
            },
            cancel: { current.handle?.terminate() })
    }

    /// The handle of the gh process most recently started by one `live` value.
    private final class CurrentRun {
        private let lock = NSLock()
        private var latest: Run.Handle?

        var handle: Run.Handle? {
            lock.lock()
            defer { lock.unlock() }
            return latest
        }

        func set(_ handle: Run.Handle) {
            lock.lock()
            latest = handle
            lock.unlock()
        }
    }
}

/// Keeps each live repository's open pull requests current. Main thread only. It asks gh for
/// one repository at a time, at most every two minutes per repository, and only while the island
/// is expanded or a repository has a row that was not there on the last look.
final class PullRequestWatcher {
    static let interval: TimeInterval = 120

    private let store: SessionStore
    private let cli: GitHubCLI
    private let now: () -> Date
    /// Per repository, when gh was last started for it. Counts attempts, not successes.
    private var attempts: [String: Date] = [:]
    private var queue: [String] = []
    /// A gh process is running, even one whose answer is no longer wanted.
    private var inFlight = false
    private var running: String?
    /// Bumped when the switch goes off, so an answer already on its way is ignored.
    private var generation = 0
    /// Session ids with a checkout on the last refresh.
    private var seen: Set<String> = []
    /// Repositories whose list this watcher put in the store.
    private var loaded: Set<String> = []
    /// How long after its fetch started a check verdict may show: the refresh interval, then long
    /// enough for the sweep to start the next fetch and for gh to answer or be killed, so that a
    /// verdict being replaced does not blink out.
    static let checksLifetime = interval + SessionStore.housekeepingInterval
        + GitHubCLI.timeout + GitHubCLI.killGrace
    /// Per repository, when the check verdicts in the store become too old to show.
    private var checksExpiry: [String: Date] = [:]

    /// The General switch. Off: nothing runs, no number is shown. On: the floor is forgotten.
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            if enabled {
                attempts = [:]
                refresh()
            } else {
                queue = []
                running = nil
                generation += 1
                cli.cancel()
                for repository in loaded { store.setPullRequests(nil, forRepository: repository) }
                loaded = []
                checksExpiry = [:]
            }
        }
    }

    /// Set by the controller when the island is expanded (a peek is not).
    var expanded = false {
        didSet { if expanded && !oldValue { refresh() } }
    }

    init(store: SessionStore, cli: GitHubCLI = .live(), now: @escaping () -> Date = Date.init) {
        self.store = store
        self.cli = cli
        self.now = now
        store.onCheckoutSweep = { [weak self] in self?.refresh() }
    }

    func refresh() {
        guard enabled else { return }
        let time = now()
        // A verdict ages out even when gh can no longer be run.
        expireChecks(at: time)
        guard cli.isInstalled() else { return }
        let sessions = store.sessions.values.filter { $0.checkout != nil }
        let live = Set(sessions.compactMap { $0.checkout?.repository })
        let ids = Set(sessions.map(\.id))
        let fresh = Set(sessions.filter { !seen.contains($0.id) }.compactMap { $0.checkout?.repository })
        seen = ids

        for repository in loaded.subtracting(live) {
            store.setPullRequests(nil, forRepository: repository)
            loaded.remove(repository)
            checksExpiry[repository] = nil
        }
        attempts = attempts.filter { live.contains($0.key) || time.timeIntervalSince($0.value) < Self.interval }
        queue.removeAll { !live.contains($0) }

        let due = live.filter { repository in
            guard repository != running, !queue.contains(repository) else { return false }
            if let last = attempts[repository], time.timeIntervalSince(last) < Self.interval { return false }
            return expanded || fresh.contains(repository)
        }
        queue.append(contentsOf: due.sorted())
        startNext()
    }

    private func startNext() {
        guard !inFlight, enabled, !queue.isEmpty else { return }
        let repository = queue.removeFirst()
        let started = now()
        attempts[repository] = started
        inFlight = true
        running = repository
        let wanted = generation
        cli.list(repository) { [weak self] data in
            guard let self else { return }
            self.inFlight = false
            self.running = nil
            if wanted == self.generation, self.enabled {
                // A failed fetch clears the numbers rather than leave a stale one on screen.
                self.store.setPullRequests(data.map(PullRequest.parse), forRepository: repository)
                if data != nil { self.loaded.insert(repository) } else { self.loaded.remove(repository) }
                self.checksExpiry[repository] = data == nil ? nil : started.addingTimeInterval(Self.checksLifetime)
                self.expireChecks(at: self.now())
            }
            self.startNext()
        }
    }

    private func expireChecks(at time: Date) {
        for (repository, expiry) in checksExpiry where time >= expiry {
            checksExpiry[repository] = nil
            store.clearPullRequestChecks(forRepository: repository)
        }
    }
}
