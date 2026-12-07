import Foundation

/// An open pull request for a branch of the repository itself.
struct PullRequest: Equatable {
    let number: Int
    let isDraft: Bool
    let url: URL

    /// "#27", or "#27 draft".
    var label: String { isDraft ? "#\(number) draft" : "#\(number)" }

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
        return PullRequest(number: number, isDraft: draft, url: url)
    }

    /// `https://<host>/<owner>/<repo>/pull/<number>`: no user, no password, the same number.
    private static func validated(_ text: String, number: Int) -> URL? {
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.hasSuffix("/pull/\(number)"), let url = parts.url
        else { return nil }
        return url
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
                            "--json", "number,headRefName,isDraft,url,isCrossRepository", "--limit", "100"]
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
    /// `deadline` is a test seam: it is handed a closure that ends the lookup that just started the way
    /// the timeout would (SIGTERM, then SIGKILL after `killGrace`), so a test fires the deadline
    /// itself instead of waiting for `timeout`. The app passes nothing.
    static func live(locate: @escaping () -> String? = { GitHubCLI.locate() },
                     timeout: TimeInterval = GitHubCLI.timeout,
                     killGrace: TimeInterval = GitHubCLI.killGrace,
                     deadline: ((_ fire: @escaping () -> Void) -> Void)? = nil) -> GitHubCLI {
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
                deadline?({ handle.terminate() })
                Run.detached(gh, arguments, queue: .main,
                             environment: environment(gh: gh, home: home),
                             directory: URL(fileURLWithPath: directory, isDirectory: true),
                             timeout: timeout, killGrace: killGrace, handle: handle,
                             discardStderr: true) { status, output in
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

    /// The General switch. Off: nothing runs, no number is shown. On: the floor is forgotten.
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            if enabled {
                attempts = [:]
                refresh()
            } else {
                queue = []
                generation += 1
                cli.cancel()
                for repository in loaded { store.setPullRequests(nil, forRepository: repository) }
                loaded = []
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
        guard enabled, cli.isInstalled() else { return }
        let sessions = store.sessions.values.filter { $0.checkout != nil }
        let live = Set(sessions.compactMap { $0.checkout?.repository })
        let ids = Set(sessions.map(\.id))
        let fresh = Set(sessions.filter { !seen.contains($0.id) }.compactMap { $0.checkout?.repository })
        seen = ids

        for repository in loaded.subtracting(live) {
            store.setPullRequests(nil, forRepository: repository)
            loaded.remove(repository)
        }
        let time = now()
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
        guard !inFlight, !queue.isEmpty else { return }
        let repository = queue.removeFirst()
        attempts[repository] = now()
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
            }
            self.startNext()
        }
    }
}
