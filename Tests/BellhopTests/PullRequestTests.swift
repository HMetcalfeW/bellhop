import Foundation
import Testing
@testable import Bellhop

/// gh's `--json` output for the given pull requests.
func ghJSON(_ pulls: [(number: Int, branch: String, draft: Bool)], extra: String = "") -> Data {
    let items = pulls.map { pull in
        #"{"number":\#(pull.number),"headRefName":"\#(pull.branch)","isDraft":\#(pull.draft),"#
            + #""url":"https://github.com/o/r/pull/\#(pull.number)","isCrossRepository":false\#(extra)}"#
    }
    return Data("[\(items.joined(separator: ","))]".utf8)
}

/// The kernel's spelling of a path (`/private/var/...`), as a child's `pwd -P` prints it.
private func realPath(_ url: URL) -> String {
    guard let resolved = realpath(url.path, nil) else { return url.path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Resumes a callback's continuation once. A second call is a product bug, and it is reported as an issue
/// instead of resuming twice, which would crash the whole test process and lose every other result.
private final class SingleDelivery<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var repeats = 0
    private var returned = false

    private enum Outcome { case first(CheckedContinuation<Value, Never>), early, late }

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func deliver(_ value: Value) {
        let outcome = lock.withLock { () -> Outcome in
            if let continuation { self.continuation = nil; return .first(continuation) }
            repeats += 1
            return returned ? .late : .early
        }
        switch outcome {
        case .first(let continuation): continuation.resume(returning: value)
        case .early: break  // reported by `finish()`, in the test's own task
        case .late: Issue.record("the completion was called more than once")
        }
    }

    /// Called by the waiting test after it resumed: reports a repeat that came before that.
    func finish() {
        let early = lock.withLock { () -> Int in returned = true; return repeats }
        if early > 0 { Issue.record("the completion was called more than once") }
    }
}

/// Waits for the callback `start` arranges, however long the event takes: a time bound would count
/// the time the test spent queued behind other suites.
private func awaitEvent<T>(_ start: (@escaping (T) -> Void) -> Void) async -> T {
    var delivery: SingleDelivery<T>?
    let value: T = await withCheckedContinuation { continuation in
        let once = SingleDelivery(continuation)
        delivery = once
        start { once.deliver($0) }
    }
    delivery?.finish()
    return value
}

/// True once nothing is running under `pid` any more.
private func processIsGone(_ pid: Int32) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

@Suite struct PullRequestParserTests {
    private func parse(_ text: String) -> [String: PullRequest] { PullRequest.parse(Data(text.utf8)) }

    private func element(number: String = "27", branch: String = #""feat/x""#, draft: String = "false",
                         url: String = #""https://github.com/o/r/pull/27""#, cross: String = "false") -> String {
        "[{\"number\":\(number),\"headRefName\":\(branch),\"isDraft\":\(draft),\"url\":\(url),\"isCrossRepository\":\(cross)}]"
    }

    @Test func twoPullRequestsOneADraft() throws {
        let parsed = PullRequest.parse(ghJSON([(27, "feat/x", true), (131, "feat/y", false)]))
        #expect(parsed.count == 2)
        let draft = try #require(parsed["feat/x"])
        #expect(draft.number == 27)
        #expect(draft.isDraft)
        #expect(draft.label == "#27 draft")
        #expect(draft.url.absoluteString == "https://github.com/o/r/pull/27")
        #expect(try #require(parsed["feat/y"]).label == "#131")
    }

    @Test func aMissingIsDraftMeansNotADraft() {
        let parsed = parse(#"[{"number":3,"headRefName":"b","url":"https://github.com/o/r/pull/3"}]"#)
        #expect(parsed["b"]?.isDraft == false)
        #expect(parsed["b"]?.label == "#3")
    }

    @Test(arguments: ["", "not json", #"{"number":1}"#, "[]", "null", "42", #""text""#])
    func nothingThatIsNotAnArrayOfPullRequestsParses(text: String) {
        #expect(parse(text).isEmpty)
    }

    @Test func invalidUTF8IsAnEmptyList() {
        #expect(PullRequest.parse(Data([0xFF, 0xFE, 0x5B, 0x5D, 0xC3])).isEmpty)
    }

    @Test(arguments: [
        #"[{"headRefName":"b","url":"https://github.com/o/r/pull/1"}]"#,                                       // no number
        #"[{"number":0,"headRefName":"b","url":"https://github.com/o/r/pull/0"}]"#,                            // zero
        #"[{"number":-4,"headRefName":"b","url":"https://github.com/o/r/pull/-4"}]"#,                          // negative
        #"[{"number":"4","headRefName":"b","url":"https://github.com/o/r/pull/4"}]"#,                          // string
        #"[{"number":true,"headRefName":"b","url":"https://github.com/o/r/pull/1"}]"#,                         // boolean
        #"[{"number":4.5,"headRefName":"b","url":"https://github.com/o/r/pull/4"}]"#,                          // fraction
        #"[{"number":1,"url":"https://github.com/o/r/pull/1"}]"#,                                              // no branch
        #"[{"number":1,"headRefName":"","url":"https://github.com/o/r/pull/1"}]"#,                             // empty branch
        #"[{"number":1,"headRefName":7,"url":"https://github.com/o/r/pull/1"}]"#,                              // branch not text
        #"[{"number":1,"headRefName":"b"}]"#,                                                                  // no url
        #"[{"number":1,"headRefName":"b","url":"http://github.com/o/r/pull/1"}]"#,                             // http
        #"[{"number":1,"headRefName":"b","url":"https://user@github.com/o/r/pull/1"}]"#,                       // user
        #"[{"number":1,"headRefName":"b","url":"https://user:pw@github.com/o/r/pull/1"}]"#,                    // password
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/issues/1"}]"#,                          // not /pull/
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/pull/2"}]"#,                            // other number
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/pull/11"}]"#,                           // suffix of another
        #"[{"number":1,"headRefName":"b","url":"https:///o/r/pull/1"}]"#,                                      // no host
        #"[{"number":1,"headRefName":"b","url":"file:///o/r/pull/1"}]"#,                                       // not https
        #"[{"number":1,"headRefName":"b","url":42}]"#,                                                         // url not text
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/pull/1","isCrossRepository":true}]"#,    // a fork's
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/pull/1","isDraft":"yes"}]"#,             // draft not boolean
        #"[{"number":1,"headRefName":"b","url":"https://github.com/o/r/pull/1","isCrossRepository":"no"}]"#,    // cross not boolean
        #"["text", 5, null, [1]]"#,                                                                            // not objects
    ])
    func aMalformedElementIsSkipped(text: String) {
        #expect(parse(text).isEmpty)
    }

    @Test func oneBadElementDoesNotDropTheGoodOnes() {
        let text = """
        [{"number":1,"headRefName":"a","url":"https://github.com/o/r/pull/1"},
         {"number":"x","headRefName":"bad","url":"https://github.com/o/r/pull/2"},
         {"number":3,"headRefName":"fork","url":"https://github.com/o/r/pull/3","isCrossRepository":true},
         {"number":4,"headRefName":"c","url":"https://github.com/o/r/pull/4","isDraft":true}]
        """
        let parsed = parse(text)
        #expect(Set(parsed.keys) == ["a", "c"])
        #expect(parsed["c"]?.isDraft == true)
    }

    @Test func aForkWithTheSameBranchNameDoesNotShadowTheOwnPullRequest() {
        let text = """
        [{"number":50,"headRefName":"main","url":"https://github.com/o/r/pull/50","isCrossRepository":true},
         {"number":12,"headRefName":"main","url":"https://github.com/o/r/pull/12","isCrossRepository":false}]
        """
        #expect(parse(text)["main"]?.number == 12)
    }

    @Test func twoPullRequestsFromOneBranchTheHigherNumberWinsInEitherOrder() {
        #expect(PullRequest.parse(ghJSON([(5, "b", false), (9, "b", true)]))["b"]?.number == 9)
        #expect(PullRequest.parse(ghJSON([(9, "b", true), (5, "b", false)]))["b"]?.number == 9)
    }

    @Test func nullIsDraftAndNullCrossRepositoryAreTreatedAsAbsent() {
        let text = #"[{"number":8,"headRefName":"b","isDraft":null,"isCrossRepository":null,"url":"https://github.com/o/r/pull/8"}]"#
        #expect(parse(text)["b"]?.number == 8)
    }

    @Test func aHostWithAPortOrEnterpriseHostIsAccepted() {
        let text = #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/r/pull/8"}]"#
        #expect(parse(text)["b"]?.url.host == "ghe.example.com")
    }

    @Test func anEnterpriseHostWithAnExplicitHttpsPortIsAccepted() {
        let text = #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com:8443/team/r/pull/8"}]"#
        let pull = parse(text)["b"]
        #expect(pull?.url.host == "ghe.example.com")
        #expect(pull?.url.port == 8443)
    }

    @Test(arguments: [
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com:0/team/r/pull/8"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com:65536/team/r/pull/8"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com:/team/r/pull/8"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/r/pull/8?w=1"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/r/pull/8#diff"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/r/pull/8/"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/r/pull/8/files"}]"#,
        #"[{"number":8,"headRefName":"b","url":"https://ghe.example.com/team/../r/pull/8"}]"#,
    ])
    func aMalformedEnterpriseURLIsSkipped(text: String) {
        #expect(parse(text).isEmpty)
    }
}

@Suite struct GitHubCLILocateTests {
    private let brew = "/opt/homebrew/bin/gh"
    private let local = "/usr/local/bin/gh"

    @Test func homebrewFirstThenUsrLocalThenPath() {
        let env = ["PATH": "/x/bin:/y/bin"]
        let all: Set<String> = [brew, local, "/x/bin/gh", "/y/bin/gh"]
        #expect(GitHubCLI.locate(environment: env, isExecutable: { all.contains($0) }) == brew)
        #expect(GitHubCLI.locate(environment: env, isExecutable: { all.subtracting([brew]).contains($0) }) == local)
        #expect(GitHubCLI.locate(environment: env, isExecutable: { ["/x/bin/gh", "/y/bin/gh"].contains($0) }) == "/x/bin/gh")
        #expect(GitHubCLI.locate(environment: env, isExecutable: { $0 == "/y/bin/gh" }) == "/y/bin/gh")
    }

    @Test func nothingFoundIsNil() {
        #expect(GitHubCLI.locate(environment: ["PATH": "/x/bin"], isExecutable: { _ in false }) == nil)
        #expect(GitHubCLI.locate(environment: [:], isExecutable: { _ in false }) == nil)
    }

    @Test func emptyAndRelativePathEntriesAreNeverTried() {
        var tried: [String] = []
        let found = GitHubCLI.locate(environment: ["PATH": ":relative/bin::./here:/abs/bin:"],
                                     isExecutable: { tried.append($0); return $0 == "/abs/bin/gh" })
        #expect(found == "/abs/bin/gh")
        #expect(!tried.contains { !$0.hasPrefix("/") })
        #expect(!tried.contains("relative/bin/gh"))
        #expect(!tried.contains("/gh"))
    }

    @Test func aNonExecutableFileAndADirectoryAreNotGh() throws {
        let f = GitFixture()
        let plain = f.write("#!/bin/sh\n", "plain/gh")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plain.path)
        f.dir("dir/gh")
        let searched = GitHubCLI.locate(environment: ["PATH": "\(f.base.path)/plain:\(f.base.path)/dir"],
                                        isExecutable: { $0.hasPrefix(f.base.path) && GitHubCLI.isExecutableFile($0) })
        #expect(searched == nil)
        #expect(!GitHubCLI.isExecutableFile(plain.path))
        #expect(!GitHubCLI.isExecutableFile(f.base.appendingPathComponent("dir/gh").path))
        #expect(!GitHubCLI.isExecutableFile(f.base.appendingPathComponent("absent").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plain.path)
        #expect(GitHubCLI.isExecutableFile(plain.path))
    }

    @Test func environmentHasExactlyHomeAndAFixedPathStartingAtGhsDirectory() {
        let env = GitHubCLI.environment(gh: "/somewhere/bin/gh", home: "/Users/someone")
        #expect(Set(env.keys) == ["HOME", "PATH"])
        #expect(env["HOME"] == "/Users/someone")
        let path = env["PATH"] ?? ""
        #expect(path.hasPrefix("/somewhere/bin:"))
        #expect(path.split(separator: ":").map(String.init) == ["/somewhere/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
    }

    @Test func theArgumentsAreExactlyTheConstantListFromThePlan() {
        #expect(GitHubCLI.arguments == ["pr", "list", "--state", "open", "--json",
                                        "number,headRefName,isDraft,url,isCrossRepository", "--limit", "100"])
        #expect(GitHubCLI.timeout == 10)
    }
}

/// `GitHubCLI.live` against a fake `gh` script in a temp directory. The real gh is never run.
@Suite struct GitHubCLILiveTests {
    /// A deadline that is armed and never fires: the fake calls that end by themselves are not timed
    /// by a real watchdog, which could otherwise fire on a starved machine.
    private let neverFires = Run.Schedule { _, _ in }

    private func gh(_ f: GitFixture, _ body: String) throws -> String {
        let script = f.write("#!/bin/sh\n" + body + "\n", "bin/gh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func list(_ cli: GitHubCLI, in directory: String) async -> Data? {
        await awaitEvent { done in cli.list(directory, done) }
    }

    @Test func receivesTheExactArgumentsInTheRepositoryWithOnlyHomeAndPath() async throws {
        let f = GitFixture()
        let repo = f.dir("repo")
        let path = try gh(f, #"for a in "$@"; do echo "ARG:$a"; done; echo "PWD:$(pwd -P)"; echo ENV:; /usr/bin/env"#)
        setenv("BELLHOP_TEST_MARK", "leaked", 1)
        defer { unsetenv("BELLHOP_TEST_MARK") }
        let cli = GitHubCLI.live(locate: { path }, schedule: neverFires)
        #expect(cli.isInstalled())
        let data = try #require(await list(cli, in: repo.path))
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.filter { $0.hasPrefix("ARG:") }.map { String($0.dropFirst(4)) } == GitHubCLI.arguments)
        #expect(lines.contains("PWD:" + realPath(repo)))
        let env = Array(lines.drop { $0 != "ENV:" }.dropFirst())
        let keys = Set(env.compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        #expect(keys.contains("HOME"))
        #expect(keys.contains("PATH"))
        #expect(!keys.contains("BELLHOP_TEST_MARK"))
        #expect(!env.contains { $0.contains("leaked") })
        #expect(keys.subtracting(["HOME", "PATH", "PWD", "OLDPWD", "SHLVL", "_", "__CF_USER_TEXT_ENCODING"]).isEmpty)
        let childPath = env.first { $0.hasPrefix("PATH=") } ?? ""
        #expect(childPath.hasPrefix("PATH=\(f.base.path)/bin:"))
    }

    @Test func standardOutputComesBackAndStandardErrorIsDiscarded() async throws {
        let f = GitFixture()
        let path = try gh(f, #"echo noise >&2; echo '[]'; echo more-noise >&2"#)
        let data = try #require(await list(.live(locate: { path }, schedule: neverFires), in: f.dir("repo").path))
        #expect(String(decoding: data, as: UTF8.self) == "[]\n")
    }

    @Test func aNonZeroExitIsNil() async throws {
        let f = GitFixture()
        let path = try gh(f, #"echo '[{"number":1}]'; exit 1"#)
        #expect(await list(.live(locate: { path }, schedule: neverFires), in: f.dir("repo").path) == nil)
    }

    private func pid(_ f: GitFixture) -> Int32? {
        (try? String(contentsOf: f.base.appendingPathComponent("pid"), encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    @Test func aRunPastTheTimeoutIsNilAndTheProcessIsEnded() async throws {
        let f = GitFixture()
        let path = try gh(f, "echo $$ > \"\(f.base.path)/pid\"\nexec /bin/sleep 600")
        let data = await list(.live(locate: { path }, timeout: 0.5), in: f.dir("repo").path)
        #expect(data == nil)
        // Under heavy load the timeout can fire before the script writes its pid; then there is nothing to check.
        if let child = pid(f) { #expect(processIsGone(child)) }   // `exec` keeps the pid for sleep
    }

    @Test func aGhThatIgnoresSigtermIsKilledAndTheLookupEndsWithNil() async throws {
        let f = GitFixture()
        let path = try gh(f, "echo $$ > \"\(f.base.path)/pid\"\ntrap '' TERM\nwhile :; do /bin/sleep 0.1; done")
        let data = await list(.live(locate: { path }, timeout: 0.5, killGrace: 0.3), in: f.dir("repo").path)
        #expect(data == nil)
        // The loop never ends on its own, so the process can only be gone because it was ended from outside.
        if let child = pid(f) { #expect(processIsGone(child)) }
    }

    @Test func noGhMeansNilAndNothingLaunched() async throws {
        let f = GitFixture()
        let marker = f.base.appendingPathComponent("launched")
        let cli = GitHubCLI.live(locate: { nil })
        #expect(!cli.isInstalled())
        #expect(await list(cli, in: f.dir("repo").path) == nil)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func aMissingRepositoryDirectoryIsNilNotACrash() async throws {
        let f = GitFixture()
        let path = try gh(f, "echo '[]'")
        #expect(await list(.live(locate: { path }), in: f.base.appendingPathComponent("gone").path) == nil)
    }

    @Test func theLookupIsRepeatedOnEveryCallSoALaterInstallIsFound() async throws {
        let f = GitFixture()
        var found: String?
        let cli = GitHubCLI.live(locate: { found }, schedule: neverFires)
        #expect(!cli.isInstalled())
        found = try gh(f, "echo '[]'")
        #expect(cli.isInstalled())
        #expect(await list(cli, in: f.dir("repo").path) != nil)
    }
}

@Suite struct RunDetachedOptionTests {
    private func run(_ exe: String, _ args: [String], environment: [String: String]? = nil, directory: URL? = nil,
                     timeout: TimeInterval? = nil, schedule: Run.Schedule? = nil,
                     discardStderr: Bool = false) async -> (Int32, String) {
        await awaitEvent { done in
            Run.detached(exe, args, queue: .main, environment: environment, directory: directory, timeout: timeout,
                         discardStderr: discardStderr, schedule: schedule) { done(($0, $1)) }
        }
    }

    @Test func environmentReplacesTheChildsWholeEnvironment() async {
        let result = await run("/usr/bin/env", [], environment: ["ONLY_THIS": "1"])
        #expect(result.0 == 0)
        #expect(result.1 == "ONLY_THIS=1\n")
    }

    @Test func withoutAnEnvironmentTheChildInheritsOurs() async {
        setenv("BELLHOP_RUN_INHERIT", "yes", 1)
        defer { unsetenv("BELLHOP_RUN_INHERIT") }
        let result = await run("/usr/bin/env", [])
        #expect(result.1.contains("BELLHOP_RUN_INHERIT=yes"))
    }

    @Test func directoryIsTheChildsWorkingDirectory() async {
        let f = GitFixture()
        let result = await run("/bin/pwd", ["-P"], directory: f.dir("work"))
        #expect(result.1.trimmingCharacters(in: .whitespacesAndNewlines) == realPath(f.base.appendingPathComponent("work")))
    }

    @Test func aMissingDirectoryFailsToStart() async {
        let f = GitFixture()
        let result = await run("/bin/pwd", [], directory: f.base.appendingPathComponent("gone"))
        #expect(result.0 == -1)
    }

    @Test func timeoutEndsALongRun() async {
        let result = await run("/bin/sleep", ["600"], timeout: 0.3)
        #expect(result.0 != 0)
        #expect(result.0 != -99)   // the completion arrived; the hang guard did not
    }

    private func trapScript(_ f: GitFixture) throws -> String {
        let script = f.write("#!/bin/sh\ntrap '' TERM\necho up > \"\(f.base.path)/ready\"\nwhile :; do /bin/sleep 0.1; done\n", "trap.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    @Test func aChildThatIgnoresSigtermIsKilledAfterTheGrace() async throws {
        let f = GitFixture()
        let script = try trapScript(f)
        let result = await awaitEvent { done in
            Run.detached(script, [], queue: .main, timeout: 0.3, killGrace: 0.3) { done(($0, $1)) }
        }
        // The script writes `ready` only after its trap is set. If it did, the SIGTERM was ignored and only
        // SIGKILL could end it. If not, the SIGTERM landed first and may have ended it, or the SIGKILL did.
        let trapWasSet = FileManager.default.fileExists(atPath: f.base.appendingPathComponent("ready").path)
        if trapWasSet {
            #expect(result.0 == SIGKILL)
        } else {
            #expect(result.0 == SIGTERM || result.0 == SIGKILL)
        }
    }

    @Test func aChildThatExitsOnSigtermIsNotKilled() async {
        let result = await run("/bin/sleep", ["600"], timeout: 0.2)
        #expect(result.0 == SIGTERM)
    }

    @Test func theHandleEndsAChildEarlyAndDoesNothingOnceItHasExited() async throws {
        let f = GitFixture()
        let handle = Run.Handle()
        let script = try trapScript(f)
        let ready = f.base.appendingPathComponent("ready")
        let result = await awaitEvent { done in
            Run.detached(script, [], queue: .main, killGrace: 0.3, handle: handle) { done(($0, $1)) }
            // The trap is set once the script says so; only then does a SIGTERM prove the escalation.
            func whenReady() {
                if FileManager.default.fileExists(atPath: ready.path) { return handle.terminate() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { whenReady() }
            }
            whenReady()
        }
        #expect(result.0 == SIGKILL)
        handle.terminate()                 // already gone: no crash, no signal to a stranger
        Run.Handle().terminate()           // never attached
    }

    @Test func aRunThatFinishesBeforeTheTimeoutKeepsItsStatus() async {
        // The deadline is armed and held, so only the exit can end the run.
        let result = await run("/bin/sh", ["-c", "echo done; exit 3"], timeout: 30, schedule: Run.Schedule { _, _ in })
        #expect(result.0 == 3)
        #expect(result.1 == "done\n")
    }

    @Test func discardStderrDropsItAndByDefaultItIsMerged() async {
        let script = ["-c", "echo out; echo err >&2"]
        #expect(await run("/bin/sh", script, discardStderr: true).1 == "out\n")
        let merged = await run("/bin/sh", script).1
        #expect(merged.contains("out") && merged.contains("err"))
    }
}

// MARK: - Watcher

/// A gh that records its calls and is answered by hand.
private final class FakeGH {
    var installed = true
    var calls: [String] = []
    var cancels = 0
    var pending: [(directory: String, done: (Data?) -> Void)] = []

    var cli: GitHubCLI {
        GitHubCLI(isInstalled: { self.installed },
                  list: { directory, done in
                      self.calls.append(directory)
                      self.pending.append((directory, done))
                  },
                  cancel: { self.cancels += 1 })
    }

    func answer(_ index: Int = 0, _ data: Data?) {
        pending[index].done(data)
    }

    /// Answers the oldest unanswered call.
    func answerNext(_ data: Data?) {
        pending.removeFirst().done(data)
    }
}

@Suite @MainActor struct PullRequestWatcherTests {
    private let f = GitFixture()
    private let gh = FakeGH()
    private let store: SessionStore
    private let main1: URL
    private let main2: URL

    init() {
        _ = TestEnv.support
        store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        main1 = f.repo("one")
        main2 = f.repo("two")
    }

    private final class Clock { var now = t0 }

    private func makeWatcher(_ clock: Clock = Clock()) -> (PullRequestWatcher, Clock) {
        (PullRequestWatcher(store: store, cli: gh.cli, now: { clock.now }), clock)
    }

    private func start(_ id: String, in cwd: URL) {
        store.ingest(envelope("SessionStart", session: id, cwd: cwd.path))
    }

    @Test func openingTheIslandMakesOneCallPerRepositoryAndTheSecondWaitsForTheFirst() {
        let trees = (1...3).map { f.worktree("trees/w\($0)", of: main1, name: "w\($0)", head: "ref: refs/heads/b\($0)\n") }
        for (i, tree) in trees.enumerated() { start("s\(i)", in: tree) }
        start("other", in: main2)
        let (watcher, _) = makeWatcher()
        #expect(gh.calls.isEmpty)
        watcher.expanded = true
        #expect(gh.calls == [main1.path])
        watcher.refresh()
        #expect(gh.calls == [main1.path])
        gh.answerNext(ghJSON([(1, "b1", false), (2, "b2", true)]))
        #expect(gh.calls == [main1.path, main2.path])
        #expect(store.sessions["s0"]?.pullRequest?.number == 1)
        #expect(store.sessions["s1"]?.pullRequest?.label == "#2 draft")
        #expect(store.sessions["s2"]?.pullRequest == nil)
        #expect(store.sessions["other"]?.pullRequest == nil)
        gh.answerNext(ghJSON([(5, "main", false)]))
        #expect(store.sessions["other"]?.pullRequest?.number == 5)
        #expect(gh.calls.count == 2)
    }

    @Test func theAnswerReachesEverySessionOfTheRepositoryOnTheBranch() {
        start("a", in: main1)
        start("b", in: f.dir("one/sub"))
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        gh.answerNext(ghJSON([(8, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 8)
        #expect(store.sessions["b"]?.pullRequest?.number == 8)
    }

    @Test func aRowAddedWhileCollapsedWarmsItsRepositoryOnce() {
        let (watcher, clock) = makeWatcher()
        store.refreshCheckouts()
        #expect(gh.calls.isEmpty)
        start("a", in: main1)
        store.refreshCheckouts()          // the sweep asks the watcher
        #expect(gh.calls == [main1.path])
        gh.answerNext(ghJSON([]))
        store.refreshCheckouts()
        watcher.refresh()
        #expect(gh.calls.count == 1)
        clock.now = clock.now.addingTimeInterval(500)
        watcher.refresh()
        #expect(gh.calls.count == 1)      // collapsed and nothing new: nothing runs, however old
    }

    @Test func aSecondRowInAKnownRepositoryDoesNotCallAgain() {
        let (watcher, _) = makeWatcher()
        start("a", in: main1)
        watcher.refresh()
        gh.answerNext(ghJSON([]))
        start("b", in: f.dir("one/sub"))
        watcher.refresh()
        #expect(gh.calls.count == 1)
    }

    @Test func atTheFloorAnExpandedIslandCallsAgainAndInsideItDoesNot() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(ghJSON([]))
        clock.now = clock.now.addingTimeInterval(119)
        watcher.refresh()
        #expect(gh.calls.count == 1)
        clock.now = clock.now.addingTimeInterval(1)
        watcher.refresh()
        #expect(gh.calls.count == 2)
        gh.answerNext(ghJSON([]))
        watcher.expanded = false
        watcher.expanded = true           // reopening inside the floor
        #expect(gh.calls.count == 2)
    }

    @Test func aFailedFetchClearsTheNumbersAndIsNotRetriedInsideTheFloor() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(ghJSON([(8, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 8)
        clock.now = clock.now.addingTimeInterval(121)
        watcher.refresh()
        #expect(gh.calls.count == 2)
        gh.answerNext(nil)
        #expect(store.sessions["a"]?.pullRequest == nil)
        clock.now = clock.now.addingTimeInterval(10)
        watcher.refresh()
        watcher.refresh()
        #expect(gh.calls.count == 2)
        clock.now = clock.now.addingTimeInterval(111)
        watcher.refresh()
        #expect(gh.calls.count == 3)
    }

    @Test func offMakesNoCall() {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.enabled = false
        watcher.expanded = true
        watcher.refresh()
        store.refreshCheckouts()
        #expect(gh.calls.isEmpty)
    }

    @Test func ghNotInstalledMakesNoCallUntilItIs() {
        start("a", in: main1)
        gh.installed = false
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        watcher.refresh()
        #expect(gh.calls.isEmpty)
        gh.installed = true
        watcher.refresh()
        #expect(gh.calls == [main1.path])
    }

    @Test func turningOffClearsNumbersEmptiesTheQueueAndIgnoresTheAnswerInFlight() {
        start("a", in: main1)
        start("b", in: main2)
        let (watcher, clock) = makeWatcher()
        watcher.expanded = true
        gh.answerNext(ghJSON([(1, "main", false)]))
        gh.answerNext(ghJSON([(2, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 1)
        #expect(store.sessions["b"]?.pullRequest?.number == 2)

        clock.now = clock.now.addingTimeInterval(130)
        watcher.refresh()                  // one in flight, the other queued
        #expect(gh.calls.count == 3)
        watcher.enabled = false
        #expect(store.sessions["a"]?.pullRequest == nil)
        #expect(store.sessions["b"]?.pullRequest == nil)
        gh.answerNext(ghJSON([(9, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest == nil)
        #expect(gh.calls.count == 3)       // the queued one never started

        watcher.enabled = true             // the floor is forgotten
        #expect(gh.calls.count == 4)
    }

    @Test func aNewCallWaitsForAStaleOneStillRunning() {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        #expect(gh.calls.count == 1)
        watcher.enabled = false
        watcher.enabled = true
        #expect(gh.calls.count == 1)       // one gh process at a time, even a stale one
        gh.answerNext(ghJSON([(3, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest == nil)   // the stale answer is ignored
        watcher.refresh()
        #expect(gh.calls.count == 2)
    }

    @Test func reenablingWhileAStaleCallIsRunningStartsTheNextCallAutomatically() throws {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        #expect(gh.calls == [main1.path])
        watcher.enabled = false
        watcher.enabled = true
        #expect(gh.calls == [main1.path])
        // Once the cancelled call finishes, the re-enabled refresh runs without another manual refresh.
        gh.answerNext(ghJSON([(3, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest == nil)
        try #require(gh.calls == [main1.path, main1.path])
        gh.answerNext(ghJSON([(9, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 9)
    }

    @Test func reenablingWithMultipleRepositoriesRefreshesBothThePreviouslyRunningAndQueuedOnes() throws {
        start("a", in: main1)
        start("b", in: main2)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        #expect(gh.calls == [main1.path])
        watcher.enabled = false
        watcher.enabled = true
        #expect(gh.calls == [main1.path])
        gh.answerNext(ghJSON([(1, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest == nil)
        try #require(gh.calls == [main1.path, main1.path])
        gh.answerNext(ghJSON([(11, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 11)
        try #require(gh.calls == [main1.path, main1.path, main2.path])
        gh.answerNext(ghJSON([(22, "main", false)]))
        #expect(store.sessions["b"]?.pullRequest?.number == 22)
    }

    @Test func disablingAgainBeforeAStaleCallFinishesPreventsTheQueuedRefreshFromStarting() {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        #expect(gh.calls == [main1.path])
        watcher.enabled = false
        watcher.enabled = true
        watcher.enabled = false
        gh.answerNext(ghJSON([(3, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest == nil)
        #expect(gh.calls == [main1.path])
    }

    @Test func turningOffAsksTheCliToCancelWhatIsRunning() {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        #expect(gh.cancels == 0)
        watcher.enabled = false
        #expect(gh.cancels == 1)
        watcher.enabled = false
        #expect(gh.cancels == 1)
    }

    @Test func aRepositoryWhoseLastSessionEndedHasItsListDropped() {
        start("a", in: main1)
        let (watcher, _) = makeWatcher()
        watcher.expanded = true
        gh.answerNext(ghJSON([(4, "main", false)]))
        store.remove("a")
        watcher.refresh()
        start("again", in: main1)          // inside the floor: no call, and the old list is gone
        #expect(store.sessions["again"]?.pullRequest == nil)
        watcher.refresh()
        #expect(gh.calls.count == 1)
    }

    @Test func theWatcherIsAskedByTheStoresSweep() {
        let (watcher, _) = makeWatcher()
        start("a", in: main1)
        #expect(gh.calls.isEmpty)
        store.refreshCheckouts()
        #expect(gh.calls == [main1.path])
        _ = watcher
    }

    @Test func aRowWithNoCheckoutCausesNoCall() {
        let (watcher, _) = makeWatcher()
        start("a", in: f.dir("plain"))
        watcher.expanded = true
        #expect(gh.calls.isEmpty)
    }
}

/// The watcher with the real `GitHubCLI.live` and a fake `gh` that ignores SIGTERM. The real gh is never run.
@Suite @MainActor struct PullRequestWatcherProcessTests {
    private let f = GitFixture()
    private let store: SessionStore
    private let repo: URL

    init() {
        _ = TestEnv.support
        store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        repo = f.repo("one")
    }

    /// The first run records its pid and traps SIGTERM; every later run answers at once.
    private func fakeGH() throws -> String {
        let script = f.write("""
            #!/bin/sh
            echo $$ >> "\(f.base.path)/pids"
            if [ "$(wc -l < "\(f.base.path)/pids")" -gt 1 ]; then echo '[{"number":7,"headRefName":"main","isDraft":false,"url":"https://github.com/o/r/pull/7","isCrossRepository":false}]'; exit 0; fi
            trap '' TERM
            echo up > "\(f.base.path)/ready"
            while :; do /bin/sleep 0.1; done

            """, "bin/gh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    /// Returns true once the condition holds, and false only when the task is cancelled.
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        while !condition() {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    private func pids() -> [Int32] {
        ((try? String(contentsOf: f.base.appendingPathComponent("pids"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { Int32($0) }
    }

    /// The process is gone a beat before its completion reaches the main queue and frees the slot.
    private func refreshUntilSecondRun(_ watcher: PullRequestWatcher) async -> Bool {
        await waitUntil {
            watcher.refresh()
            return pids().count == 2
        }
    }

    private func isGone(_ pid: Int32) -> Bool { processIsGone(pid) }

    private var ready: Bool { FileManager.default.fileExists(atPath: f.base.appendingPathComponent("ready").path) }

    private func watcher(_ path: String, _ clock: ClockBox, timeout: TimeInterval = 3600,
                         schedule: Run.Schedule? = nil) -> PullRequestWatcher {
        PullRequestWatcher(store: store, cli: .live(locate: { path }, timeout: timeout, killGrace: 0.3, schedule: schedule),
                           now: { clock.value })
    }

    @Test func turningOffWhileRunningKillsAGhThatIgnoresSigterm() async throws {
        store.ingest(envelope("SessionStart", session: "a", cwd: repo.path))
        let clock = ClockBox(t0)
        let watcher = watcher(try fakeGH(), clock)
        watcher.expanded = true
        #expect(await waitUntil { ready })
        let pid = try #require(pids().first)
        #expect(!isGone(pid))
        watcher.enabled = false
        #expect(await waitUntil { isGone(pid) })

        // The lookup slot is free again: a later one starts and its answer is used.
        watcher.enabled = true
        #expect(await refreshUntilSecondRun(watcher))
        #expect(await waitUntil { store.sessions["a"]?.pullRequest?.number == 7 })
    }

    @Test func aTimedOutGhThatIgnoresSigtermIsKilledAndALaterLookupProceeds() async throws {
        store.ingest(envelope("SessionStart", session: "a", cwd: repo.path))
        let clock = ClockBox(t0)
        // The deadline is held until the script has trapped SIGTERM: a timer started with the process
        // could fire before the shell ran its first line, and then no pid was ever recorded.
        var deadline: DispatchWorkItem?
        let watcher = watcher(try fakeGH(), clock, timeout: 1, schedule: Run.Schedule { _, work in deadline = work })
        watcher.expanded = true
        #expect(await waitUntil { ready })
        let pid = try #require(pids().first)
        #expect(!isGone(pid))
        try #require(deadline).perform()
        #expect(await waitUntil { isGone(pid) })

        clock.value = clock.value.addingTimeInterval(121)
        #expect(await refreshUntilSecondRun(watcher))
        #expect(await waitUntil { store.sessions["a"]?.pullRequest?.number == 7 })
    }
}

private final class ClockBox {
    var value: Date
    init(_ value: Date) { self.value = value }
}
