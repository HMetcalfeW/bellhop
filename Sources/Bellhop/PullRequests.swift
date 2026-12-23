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
        PullRequestList(data, started: .distantPast).byBranch
    }

    /// An element's pull request by its number and link alone, whatever branch it is on. A draft mark
    /// that cannot be read is left off.
    fileprivate static func listed(_ element: [String: Any]) -> PullRequest? {
        guard let number = integer(element["number"]), number > 0,
              let text = element["url"] as? String, let url = validated(text, number: number) else { return nil }
        return PullRequest(number: number, isDraft: element["isDraft"].flatMap(bool) ?? false, url: url,
                           checkStatus: checkStatus(element["statusCheckRollup"]))
    }

    /// The branch `element`'s pull request may be shown for: nil for a fork's, and when a mark that
    /// would tell cannot be read.
    fileprivate static func ownBranch(_ element: [String: Any]) -> String? {
        guard let branch = element["headRefName"] as? String, !branch.isEmpty else { return nil }
        if let cross = element["isCrossRepository"], !(cross is NSNull) {
            guard let cross = bool(cross), !cross else { return nil }
        }
        if let draft = element["isDraft"], !(draft is NSNull), bool(draft) == nil { return nil }
        return branch
    }

    private enum CheckResult {
        case failure, cancelled, pending, success, neutral
        /// Finished, with a conclusion Bellhop does not know.
        case unknown
        /// Of a kind or in a state Bellhop does not know, so it may not have finished.
        case unreadable

        /// A cancelled run reads as a failure when nothing replaces it.
        var settled: CheckResult { self == .cancelled ? .failure : self }
    }

    /// One entry of the rollup: a single run of a check.
    private struct CheckEntry {
        /// What its runs share; nil when gh names nothing to group it by.
        let check: [String]?
        let result: CheckResult
        /// Nil when missing, unreadable or gh's zero time.
        let started: Date?
    }

    /// gh lists at most this many checks of a pull request and does not say whether there are more.
    private static let checkLimit = 100

    /// A list that may be cut off gives no verdict: the runs it leaves out may have failed, or have
    /// replaced a failure it shows. In a whole one a failure stands, then a run that has not finished,
    /// and "passed" needs every check understood, since one that cannot be read may have failed.
    private static func checkStatus(_ rollup: Any?) -> CheckStatus? {
        guard let list = rollup as? [Any], !list.isEmpty, list.count < checkLimit else { return nil }
        var runs: [[String]: [CheckEntry]] = [:]
        var results = Set<CheckResult>()
        for entry in list.map(checkEntry) {
            if let check = entry.check {
                runs[check, default: []].append(entry)
            } else {
                results.insert(result(of: [entry]))
            }
        }
        results.formUnion(runs.values.map(result(of:)))
        if results.contains(.failure) { return .failure }
        if results.contains(.pending) { return .pending }
        guard !results.contains(.unknown) else { return nil }
        return results.contains(.success) ? .success : nil
    }

    /// gh lists every run of a check, superseded ones included, and does not say which run replaced
    /// which. An unfinished run makes the check pending whatever its date; otherwise the newest run
    /// decides. An older failure behind a newer run that did not fail may have been re-run, or may be
    /// a separate run that still stands, so the check is left undecided.
    private static func result(of runs: [CheckEntry]) -> CheckResult {
        if runs.contains(where: { $0.result == .pending }) { return .pending }
        guard !runs.contains(where: { $0.result == .unreadable }) else { return .unknown }
        let all = Set(runs.map(\.result.settled))
        if all.count == 1, let only = all.first { return only }
        let dates = runs.compactMap(\.started)
        guard dates.count == runs.count, let latest = dates.max() else { return .unknown }
        let newest = Set(runs.filter { $0.started == latest }.map(\.result.settled))
        guard newest.count == 1, let decided = newest.first else { return .unknown }
        if decided != .failure, runs.contains(where: { $0.result == .failure }) { return .unknown }
        return decided
    }

    /// GitHub's two kinds of check: an Actions or app check run, and a commit status.
    private static func checkEntry(_ value: Any) -> CheckEntry {
        guard let check = value as? [String: Any] else {
            return CheckEntry(check: nil, result: .unreadable, started: nil)
        }
        func text(_ key: String) -> String? {
            (check[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        let started = text("startedAt").flatMap { try? Date($0, strategy: .iso8601) }
            .flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        switch text("__typename") {
        case "CheckRun":
            return CheckEntry(check: text("name").map { ["CheckRun", text("workflowName") ?? "", $0] },
                              result: checkRunResult(check), started: started)
        case "StatusContext":
            return CheckEntry(check: text("context").map { ["StatusContext", $0] },
                              result: statusResult(check), started: started)
        default:
            return CheckEntry(check: nil, result: .unreadable, started: started)
        }
    }

    private static func statusResult(_ status: [String: Any]) -> CheckResult {
        switch status["state"] as? String {
        case "FAILURE", "ERROR": return .failure
        case "PENDING", "EXPECTED": return .pending
        case "SUCCESS": return .success
        default: return .unreadable
        }
    }

    private static func checkRunResult(_ check: [String: Any]) -> CheckResult {
        switch check["status"] as? String {
        case "QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING":
            return .pending
        case "COMPLETED":
            switch check["conclusion"] as? String {
            case "FAILURE", "ACTION_REQUIRED", "STARTUP_FAILURE", "TIMED_OUT": return .failure
            case "CANCELLED": return .cancelled
            case "SUCCESS": return .success
            case "NEUTRAL", "SKIPPED": return .neutral
            default: return .unknown
            }
        default:
            return .unreadable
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

/// One repository's open pull requests, as one gh run listed them.
struct PullRequestList {
    /// What a session on a branch shows for it.
    private(set) var byBranch: [String: PullRequest] = [:]
    /// Every github.com pull request listed, forks and a branch's other pull requests included, by
    /// `OpenedPullRequestLink.key`.
    private(set) var open: [String: PullRequest] = [:]
    /// The `owner/repo` names in those links, lowercased.
    private(set) var repositories: Set<String> = []
    /// Shorter than gh's limit and readable throughout, so a pull request it lacks is not open.
    private(set) var isComplete = false
    let started: Date

    /// Numbers for branches with nothing known about the rest of the repository.
    init(byBranch: [String: PullRequest]) {
        started = .distantPast
        self.byBranch = byBranch
        byBranch.values.forEach { add($0) }
    }

    init(_ data: Data, started: Date) {
        self.started = started
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return }
        var unread = false
        for element in list {
            guard let element = element as? [String: Any], let pull = PullRequest.listed(element) else {
                unread = true
                continue
            }
            add(pull)
            guard let branch = PullRequest.ownBranch(element) else { continue }
            if let existing = byBranch[branch], existing.number >= pull.number { continue }
            byBranch[branch] = pull
        }
        isComplete = !unread && list.count < GitHubCLI.listLimit
    }

    private mutating func add(_ pull: PullRequest) {
        guard let link = OpenedPullRequestLink(pull.url.absoluteString, observed: .distantPast) else { return }
        open[link.key] = pull
        repositories.insert(link.repository)
    }

    mutating func clearChecks() {
        byBranch = byBranch.mapValues(Self.unchecked)
        open = open.mapValues(Self.unchecked)
    }

    private static func unchecked(_ pull: PullRequest) -> PullRequest {
        var pull = pull
        pull.checkStatus = nil
        return pull
    }
}

/// A link the hook reported for a `gh pr create` that a session ran.
struct OpenedPullRequestLink: Equatable {
    /// The most links a session keeps.
    static let limit = 20

    let url: URL
    /// `owner/repo`, lowercased: GitHub reads neither by case.
    let repository: String
    let number: Int
    let observed: Date
    /// When the run that proved the pull request closed started; nil while nothing has.
    var closed: Date?

    /// The same for one pull request however its link is spelled.
    var key: String { "\(repository)#\(number)" }

    init?(_ raw: String, observed: Date) {
        guard let link = GitHubURL.publicPullRequest(raw) else { return nil }
        url = link.url
        repository = link.repository.lowercased()
        number = link.number
        self.observed = observed
    }

    /// This sighting and another of the same pull request: the later one, with a proof made after it.
    func joined(with other: Self) -> Self {
        var later = other.observed > observed ? other : self
        later.closed = [closed, other.closed].compactMap { $0 }.max().flatMap { $0 > later.observed ? $0 : nil }
        return later
    }
}

/// What a row says of the pull requests it lists: a single one as it is, several by number.
struct PullRequestSummary: Equatable {
    static let numberLimit = 3

    /// "#27 draft" alone; "#27, #211, #210 +2" for several.
    let label: String
    /// For several: failed if any failed, else pending if any is, else passed only if all passed.
    let checkStatus: PullRequest.CheckStatus?

    var labelWithChecks: String {
        [label, checkStatus?.label].compactMap { $0 }.joined(separator: RowText.metaSeparator)
    }

    init?(_ pulls: [PullRequest]) {
        guard let first = pulls.first else { return nil }
        guard pulls.count > 1 else {
            label = first.label
            checkStatus = first.checkStatus
            return
        }
        let numbers = pulls.prefix(Self.numberLimit).map { "#\($0.number)" }.joined(separator: ", ")
        label = pulls.count > Self.numberLimit ? "\(numbers) +\(pulls.count - Self.numberLimit)" : numbers
        let verdicts = pulls.map(\.checkStatus)
        if verdicts.contains(.failure) {
            checkStatus = .failure
        } else if verdicts.contains(.pending) {
            checkStatus = .pending
        } else {
            checkStatus = verdicts.allSatisfy { $0 == .success } ? .success : nil
        }
    }
}

/// The GitHub CLI as Bellhop uses it. Tests replace both closures. Bellhop never reads gh's
/// configuration or tokens: gh finds its own sign-in through `HOME`.
struct GitHubCLI {
    var isInstalled: () -> Bool
    /// Lists `directory`'s open pull requests; `completion` runs on the main queue with gh's
    /// standard output, or nil when gh is missing, exits non-zero or runs out of time.
    var list: (_ directory: String, _ completion: @escaping (Data?) -> Void) -> Void
    /// `list` without asking for checks, which some tokens cannot read and a server can time out
    /// on. Nil: `list` serves for both.
    var listWithoutChecks: ((_ directory: String, _ completion: @escaping (Data?) -> Void) -> Void)? = nil
    /// Ends the gh process that `list` or `listWithoutChecks` started, if it is still running:
    /// SIGTERM, then SIGKILL. Its completion still arrives, with nil.
    var cancel: () -> Void = {}

    /// Constant: nothing about a session is ever given to gh. The only input is the directory it runs in.
    static let arguments = listing(fields + ",statusCheckRollup")
    static let argumentsWithoutChecks = listing(fields)
    private static let fields = "number,headRefName,isDraft,url,isCrossRepository"
    private static func listing(_ fields: String) -> [String] {
        ["pr", "list", "--state", "open", "--json", fields, "--limit", String(listLimit)]
    }
    /// The most pull requests one run lists.
    static let listLimit = 100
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
        func run(_ arguments: [String], in directory: String, completion: @escaping (Data?) -> Void) {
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
        }
        return GitHubCLI(
            isInstalled: { locate() != nil },
            list: { run(arguments, in: $0, completion: $1) },
            listWithoutChecks: { run(argumentsWithoutChecks, in: $0, completion: $1) },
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
    /// How long the checks stay out of a repository's calls once they have gone wrong twice.
    static let withoutChecksInterval: TimeInterval = 3600

    /// How a repository whose call with checks failed is asked, until such a call works. One
    /// failure is not held against the checks, since a moment without a network looks the same.
    private enum Fallback {
        /// The call with checks failed: the next one leaves them out.
        case firstFailure
        /// That one worked: the next asks for the checks once more.
        case retry
        /// The call with checks failed again: the next one leaves them out.
        case secondFailure
        /// That one worked too, so the checks stay out for `withoutChecksInterval`.
        case withoutChecks(since: TimeInterval)
    }

    private let store: SessionStore
    private let cli: GitHubCLI
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    /// Per repository, when gh was last started for it. Counts attempts, not successes.
    private var attempts: [String: TimeInterval] = [:]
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
    /// Per repository, when the fetch behind the check verdicts in the store started.
    private var checksStarted: [String: TimeInterval] = [:]
    /// Per repository; absent while nothing is held against its checks.
    private var fallbacks: [String: Fallback] = [:]

    /// The General switch. Off: nothing runs, no number is shown. On: the floor is forgotten.
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            if enabled {
                attempts = [:]
                refresh()
            } else {
                store.setShowsOpenedPullRequests(false)
                queue = []
                running = nil
                generation += 1
                cli.cancel()
                for repository in loaded { store.setPullRequests(nil, forRepository: repository) }
                loaded = []
                checksStarted = [:]
                fallbacks = [:]
            }
        }
    }

    /// Set by the controller when the island is expanded (a peek is not).
    var expanded = false {
        didSet { if expanded && !oldValue { refresh() } }
    }

    /// Ages are measured by `uptime`, not the date: setting the Mac's clock must not stretch or cut
    /// them, and time asleep has to count.
    init(store: SessionStore, cli: GitHubCLI = .live(), now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = { SystemRelayClock().uptime }) {
        self.store = store
        self.cli = cli
        self.now = now
        self.uptime = uptime
        store.onCheckoutSweep = { [weak self] in self?.refresh() }
    }

    func refresh() {
        guard enabled else { return }
        let time = uptime()
        // A verdict ages out even when gh can no longer be run.
        expireChecks(at: time)
        let installed = cli.isInstalled()
        store.setShowsOpenedPullRequests(installed)
        guard installed else { return }
        let sessions = store.sessions.values.filter { $0.checkout != nil }
        let live = Set(sessions.compactMap { $0.checkout?.repository })
        let ids = Set(sessions.map(\.id))
        let fresh = Set(sessions.filter { !seen.contains($0.id) }.compactMap { $0.checkout?.repository })
        seen = ids

        for repository in loaded.subtracting(live) {
            store.setPullRequests(nil, forRepository: repository)
            loaded.remove(repository)
            checksStarted[repository] = nil
        }
        attempts = attempts.filter { live.contains($0.key) || Self.isWithin(Self.interval, of: $0.value, at: time) }
        queue.removeAll { !live.contains($0) }

        let due = live.filter { repository in
            guard repository != running, !queue.contains(repository) else { return false }
            if let last = attempts[repository], Self.isWithin(Self.interval, of: last, at: time) { return false }
            return expanded || fresh.contains(repository)
        }
        queue.append(contentsOf: due.sorted())
        startNext()
    }

    private func startNext() {
        guard !inFlight, enabled, !queue.isEmpty else { return }
        let repository = queue.removeFirst()
        let started = uptime()
        // The list's own start is a date, to compare with the hook's timestamps.
        let startedDate = now()
        attempts[repository] = started
        inFlight = true
        running = repository
        let wanted = generation
        let checked: Bool
        switch fallbacks[repository] {
        case nil, .retry: checked = true
        case .firstFailure, .secondFailure: checked = false
        case .withoutChecks(let since):
            checked = !Self.isWithin(Self.withoutChecksInterval, of: since, at: started)
        }
        let list = checked ? cli.list : cli.listWithoutChecks ?? cli.list
        list(repository) { [weak self] data in
            guard let self else { return }
            self.inFlight = false
            self.running = nil
            if wanted == self.generation, self.enabled {
                self.receive(data, for: repository, checked: checked, started: started, startedDate: startedDate)
            }
            self.startNext()
        }
    }

    private func receive(_ data: Data?, for repository: String, checked: Bool, started: TimeInterval,
                         startedDate: Date) {
        fallbacks[repository] = fallback(after: fallbacks[repository], checked: checked, worked: data != nil)
        if checked, data == nil {
            // The checks may be all gh could not read, so the numbers stay.
            checksStarted[repository] = nil
            store.clearPullRequestChecks(forRepository: repository)
            return
        }
        // A failed fetch clears the numbers rather than leave a stale one on screen.
        store.setPullRequestList(data.map { PullRequestList($0, started: startedDate) }, forRepository: repository)
        if data != nil { loaded.insert(repository) } else { loaded.remove(repository) }
        checksStarted[repository] = data == nil ? nil : started
        expireChecks(at: uptime())
    }

    private func fallback(after previous: Fallback?, checked: Bool, worked: Bool) -> Fallback? {
        if checked {
            if worked { return nil }
            return previous == nil ? .firstFailure : .secondFailure
        }
        // A failure without the checks too says nothing against them.
        switch previous {
        case .firstFailure: return worked ? .retry : nil
        case .secondFailure: return worked ? .withoutChecks(since: uptime()) : nil
        case nil, .retry, .withoutChecks: return previous
        }
    }

    private func expireChecks(at time: TimeInterval) {
        for (repository, started) in checksStarted
        where !Self.isWithin(Self.checksLifetime, of: started, at: time) {
            checksStarted[repository] = nil
            store.clearPullRequestChecks(forRepository: repository)
        }
    }

    /// Whether `time` is less than `limit` after `start`, both read from `uptime`.
    private static func isWithin(_ limit: TimeInterval, of start: TimeInterval, at time: TimeInterval) -> Bool {
        time - start < limit
    }
}
