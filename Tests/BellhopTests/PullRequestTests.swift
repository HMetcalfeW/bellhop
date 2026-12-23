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

private let early = "2027-01-05T09:00:00Z"
private let late = "2027-01-05T09:30:00Z"
/// gh's zero time, which a queued run can carry.
private let zeroTime = "0001-01-01T00:00:00Z"

/// One `statusCheckRollup` entry for an Actions or app check, as `gh` prints it. Entries with one
/// workflow and name are runs of one check.
private func checkRun(_ status: String, _ conclusion: String = "", name: String = "test",
                      workflow: String = "CI", started: String? = early) -> String {
    #"{"__typename":"CheckRun","completedAt":"2027-01-05T10:00:00Z","conclusion":"\#(conclusion)","#
        + #""detailsUrl":"https://github.com/o/r/actions/runs/1/job/2","name":"\#(name)","#
        + (started.map { #""startedAt":"\#($0)","# } ?? "")
        + #""status":"\#(status)","workflowName":"\#(workflow)"}"#
}

/// The same for a commit status.
private func statusContext(_ state: String, context: String = "local-gate", started: String = early) -> String {
    #"{"__typename":"StatusContext","context":"\#(context)","startedAt":"\#(started)","#
        + #""state":"\#(state)","targetUrl":""}"#
}

private func rollup(_ checks: [String]) -> String { #","statusCheckRollup":[\#(checks.joined(separator: ","))]"# }

private let passedRun = checkRun("COMPLETED", "SUCCESS")
private let failedRun = checkRun("COMPLETED", "FAILURE", name: "lint")
private let runningRun = checkRun("IN_PROGRESS", name: "build")

/// `count` different checks that passed.
private func passedRuns(_ count: Int) -> [String] {
    (0..<count).map { checkRun("COMPLETED", "SUCCESS", name: "job \($0)") }
}

@Suite struct PullRequestCheckTests {
    private func pull(_ checks: [String]) throws -> PullRequest {
        try #require(PullRequest.parse(ghJSON([(1, "b", false)], extra: rollup(checks)))["b"])
    }

    private func verdict(_ checks: [String]) throws -> PullRequest.CheckStatus? { try pull(checks).checkStatus }

    @Test func successfulRunsAndStatusesPassTogether() throws {
        #expect(try verdict([passedRun, statusContext("SUCCESS")]) == .success)
        #expect(try verdict([passedRun]) == .success)
        #expect(try verdict([statusContext("SUCCESS")]) == .success)
    }

    @Test(arguments: ["FAILURE", "ACTION_REQUIRED", "CANCELLED", "STARTUP_FAILURE", "TIMED_OUT"])
    func aCheckRunThatDidNotSucceedFails(conclusion: String) throws {
        #expect(try verdict([passedRun, checkRun("COMPLETED", conclusion, name: "other")]) == .failure)
    }

    @Test(arguments: ["FAILURE", "ERROR"])
    func aFailingCommitStatusFails(state: String) throws {
        #expect(try verdict([passedRun, statusContext(state)]) == .failure)
    }

    @Test(arguments: ["QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING"])
    func anUnfinishedCheckRunIsPending(status: String) throws {
        #expect(try verdict([passedRun, checkRun(status, name: "other")]) == .pending)
    }

    @Test(arguments: ["PENDING", "EXPECTED"])
    func anUnfinishedCommitStatusIsPending(state: String) throws {
        #expect(try verdict([passedRun, statusContext(state)]) == .pending)
    }

    @Test func aFailureBeatsPendingAndAnythingUnreadable() throws {
        #expect(try verdict([runningRun, failedRun, passedRun]) == .failure)
        #expect(try verdict([statusContext("PENDING"), statusContext("ERROR", context: "other")]) == .failure)
        #expect(try verdict([#"{"__typename":"Mystery"}"#, failedRun]) == .failure)
        #expect(try verdict(["7", failedRun]) == .failure)
    }

    @Test func skippedAndNeutralChecksAreNeitherPassNorFail() throws {
        let skipped = checkRun("COMPLETED", "SKIPPED", name: "skipped")
        let neutral = checkRun("COMPLETED", "NEUTRAL", name: "neutral")
        #expect(try verdict([skipped, skipped]) == nil)
        #expect(try verdict([neutral, skipped]) == nil)
        #expect(try verdict([neutral, skipped, passedRun]) == .success)
        #expect(try verdict([skipped, runningRun]) == .pending)
        #expect(try verdict([skipped, failedRun]) == .failure)
    }

    @Test(arguments: [
        #"{"__typename":"Mystery","state":"SUCCESS"}"#,
        #"{"state":"SUCCESS"}"#,
        #"{"__typename":"CheckRun"}"#,
        #"{"__typename":"CheckRun","status":"COMPLETED","conclusion":""}"#,
        #"{"__typename":"CheckRun","status":"COMPLETED","conclusion":"STALE"}"#,
        #"{"__typename":"CheckRun","status":"ASLEEP","conclusion":"SUCCESS"}"#,
        #"{"__typename":"StatusContext"}"#,
        #"{"__typename":"StatusContext","state":"MAYBE"}"#,
        #""SUCCESS""#, "7", "null", "[]", "{}",
    ])
    func anEntryThatCannotBeReadWithholdsPassedButNotPending(entry: String) throws {
        #expect(try verdict([entry]) == nil)
        #expect(try verdict([passedRun, entry]) == nil)
        #expect(try verdict([runningRun, entry]) == .pending)
    }

    @Test(arguments: ["", #","statusCheckRollup":null"#, #","statusCheckRollup":[]"#,
                      #","statusCheckRollup":{}"#, #","statusCheckRollup":"SUCCESS""#, #","statusCheckRollup":1"#])
    func aMissingEmptyOrMalformedRollupKeepsThePullRequestAndSaysNothing(extra: String) throws {
        let pull = try #require(PullRequest.parse(ghJSON([(1, "b", true)], extra: extra))["b"])
        #expect(pull.checkStatus == nil)
        #expect(pull.labelWithChecks == "#1 draft")
    }

    @Test func aListThatMayBeCutOffSaysNothing() throws {
        #expect(try verdict(passedRuns(99)) == .success)
        #expect(try verdict(passedRuns(100)) == nil)
        #expect(try verdict(passedRuns(99) + [runningRun]) == nil)
        #expect(try verdict(passedRuns(98) + [runningRun]) == .pending)
        #expect(try verdict(passedRuns(99) + [failedRun]) == nil)
        #expect(try verdict(passedRuns(98) + [failedRun]) == .failure)
        #expect(try verdict(Array(repeating: passedRun, count: 100)) == nil,
                "the limit counts gh's entries, not the checks they group into")
    }

    // MARK: Runs of one check

    /// The verdict, which must not depend on the order gh lists the runs in.
    private func bothOrders(_ first: String, _ second: String) throws -> PullRequest.CheckStatus? {
        let forward = try verdict([first, second])
        #expect(try verdict([second, first]) == forward, "gh's order changed the verdict")
        return forward
    }

    @Test(arguments: ["CANCELLED", "SKIPPED", "NEUTRAL"])
    func aNewerPassReplacesARunThatWasNoRealFailure(conclusion: String) throws {
        let older = checkRun("COMPLETED", conclusion, started: early)
        let newer = checkRun("COMPLETED", "SUCCESS", started: late)
        #expect(try bothOrders(older, newer) == .success)
    }

    @Test(arguments: ["FAILURE", "CANCELLED", "TIMED_OUT"])
    func aNewerFailureReplacesAPass(conclusion: String) throws {
        let older = checkRun("COMPLETED", "SUCCESS", started: early)
        let newer = checkRun("COMPLETED", conclusion, started: late)
        #expect(try bothOrders(older, newer) == .failure)
    }

    @Test(arguments: ["FAILURE", "ACTION_REQUIRED", "STARTUP_FAILURE", "TIMED_OUT"])
    func aRealFailureBehindANewerRunThatDidNotFailIsUndecided(conclusion: String) throws {
        let older = checkRun("COMPLETED", conclusion, started: early)
        for newer in ["SUCCESS", "SKIPPED"] {
            #expect(try bothOrders(older, checkRun("COMPLETED", newer, started: late)) == nil)
        }
        #expect(try bothOrders(older, checkRun("COMPLETED", "CANCELLED", started: late)) == .failure,
                "the newest is itself a failure")
    }

    @Test func anUndecidedCheckYieldsToAnotherCheckThatFailedOrIsUnfinished() throws {
        let undecided = [checkRun("COMPLETED", "FAILURE", started: early),
                         checkRun("COMPLETED", "SUCCESS", started: late)]
        #expect(try verdict(undecided + [checkRun("COMPLETED", "SUCCESS", name: "docs")]) == nil)
        #expect(try verdict(undecided + [runningRun]) == .pending)
        #expect(try verdict(undecided + [failedRun]) == .failure)
    }

    @Test(arguments: ["QUEUED", "IN_PROGRESS", "PENDING", "REQUESTED", "WAITING"])
    func anUnfinishedRunMakesItsCheckPendingWhateverTheDates(status: String) throws {
        for started in [zeroTime, early, late, nil] {
            let unfinished = checkRun(status, started: started)
            for conclusion in ["SUCCESS", "FAILURE", "CANCELLED"] {
                let finished = checkRun("COMPLETED", conclusion, started: late)
                #expect(try bothOrders(unfinished, finished) == .pending)
            }
        }
    }

    @Test(arguments: [nil, "", "yesterday", "0001-01-01T00:00:00Z", "2027-01-05T09:30:00Z"])
    func runsThatDisagreeNeedDistinctReadableDates(started: String?) throws {
        let passed = checkRun("COMPLETED", "SUCCESS", started: late)
        for conclusion in ["CANCELLED", "FAILURE", "SKIPPED"] {
            #expect(try bothOrders(passed, checkRun("COMPLETED", conclusion, started: started)) == nil)
        }
    }

    @Test(arguments: [nil, "", "yesterday", "0001-01-01T00:00:00Z", "2027-01-05T09:30:00Z"])
    func runsThatAgreeNeedNoDates(started: String?) throws {
        let passed = checkRun("COMPLETED", "SUCCESS", started: late)
        #expect(try bothOrders(passed, checkRun("COMPLETED", "SUCCESS", started: started)) == .success)
        let cancelled = checkRun("COMPLETED", "CANCELLED", started: late)
        #expect(try bothOrders(cancelled, checkRun("COMPLETED", "FAILURE", started: started)) == .failure)
    }

    @Test func equalDatesBehindAUniqueNewestRunDoNotMatter() throws {
        let older = [checkRun("COMPLETED", "CANCELLED"), checkRun("COMPLETED", "SKIPPED")]
        let newest = checkRun("COMPLETED", "SUCCESS", started: late)
        #expect(try verdict(older + [newest]) == .success)
        #expect(try verdict([newest] + older.reversed()) == .success)
    }

    @Test func aCommitStatusIsGroupedByItsContext() throws {
        let older = statusContext("FAILURE", started: early)
        #expect(try bothOrders(older, statusContext("SUCCESS", started: late)) == nil)
        #expect(try bothOrders(statusContext("SUCCESS", started: early), statusContext("FAILURE", started: late))
                == .failure)
        #expect(try bothOrders(older, statusContext("PENDING", started: zeroTime)) == .pending)
        #expect(try bothOrders(older, statusContext("SUCCESS", context: "other", started: late)) == .failure)
    }

    @Test func runsThatDifferInNameOrWorkflowOrKindAreSeparateChecks() throws {
        let cancelled = checkRun("COMPLETED", "CANCELLED", started: early)
        for other in [checkRun("COMPLETED", "SUCCESS", name: "other", started: late),
                      checkRun("COMPLETED", "SUCCESS", workflow: "Nightly", started: late),
                      statusContext("SUCCESS", context: "test", started: late),
                      checkRun("COMPLETED", "SUCCESS", name: "", started: late)] {
            #expect(try bothOrders(cancelled, other) == .failure)
        }
        let unnamed = checkRun("COMPLETED", "CANCELLED", name: "", started: early)
        #expect(try bothOrders(unnamed, checkRun("COMPLETED", "SUCCESS", name: "", started: late)) == .failure,
                "runs gh does not name are never taken for one check")
    }

    @Test func aRunInAnUnknownStateLeavesItsCheckUndecided() throws {
        let unknown = checkRun("ASLEEP", started: early)
        #expect(try bothOrders(unknown, checkRun("COMPLETED", "SUCCESS", started: late)) == nil)
        let stale = checkRun("COMPLETED", "STALE", started: early)
        #expect(try bothOrders(stale, checkRun("COMPLETED", "SUCCESS", started: late)) == .success,
                "a finished run is replaced whatever it concluded")
        #expect(try bothOrders(checkRun("COMPLETED", "STALE", started: late), passedRun) == nil)
    }

    @Test func theLabelAddsTheVerdictAfterTheNumber() throws {
        #expect(try pull([failedRun]).labelWithChecks == "#1 · Checks failed")
        #expect(try pull([runningRun]).labelWithChecks == "#1 · Checks pending")
        #expect(try pull([passedRun]).labelWithChecks == "#1 · Checks passed")
        #expect(try pull([passedRun]).label == "#1", "the menu's label carries no verdict")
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
                                        "number,headRefName,isDraft,url,isCrossRepository,statusCheckRollup",
                                        "--limit", "100"])
        #expect(GitHubCLI.argumentsWithoutChecks == ["pr", "list", "--state", "open", "--json",
                                                     "number,headRefName,isDraft,url,isCrossRepository",
                                                     "--limit", "100"])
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

    @Test func theCallWithoutChecksDiffersOnlyInItsFields() async throws {
        let f = GitFixture()
        let script = try gh(f, #"printf '%s\n' "$@""#)
        let cli = GitHubCLI.live(locate: { script })
        let plain = try #require(cli.listWithoutChecks)
        let printed: Data? = await awaitEvent { done in plain(f.base.path, done) }
        let output = String(decoding: try #require(printed), as: UTF8.self)
        #expect(output.split(separator: "\n").map(String.init) == GitHubCLI.argumentsWithoutChecks)
        #expect(!output.contains("statusCheckRollup"))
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
    /// For each call in `calls`, whether it asked for checks.
    var checked: [Bool] = []
    var cancels = 0
    var pending: [(directory: String, done: (Data?) -> Void)] = []

    var cli: GitHubCLI {
        GitHubCLI(isInstalled: { self.installed },
                  list: { self.record($0, checked: true, done: $1) },
                  listWithoutChecks: { self.record($0, checked: false, done: $1) },
                  cancel: { self.cancels += 1 })
    }

    private func record(_ directory: String, checked: Bool, done: @escaping (Data?) -> Void) {
        calls.append(directory)
        self.checked.append(checked)
        pending.append((directory, done))
    }

    func answer(_ index: Int = 0, _ data: Data?) {
        pending[index].done(data)
    }

    /// Answers the oldest unanswered call.
    func answerNext(_ data: Data?, sourceLocation: SourceLocation = #_sourceLocation) {
        guard !pending.isEmpty else {
            Issue.record("no call is waiting for an answer", sourceLocation: sourceLocation)
            return
        }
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

    @Test func aFailedFetchKeepsTheNumbersAndIsNotRetriedInsideTheFloor() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(ghJSON([(8, "main", false)]))
        #expect(store.sessions["a"]?.pullRequest?.number == 8)
        clock.now = clock.now.addingTimeInterval(121)
        watcher.refresh()
        #expect(gh.calls.count == 2)
        gh.answerNext(nil)
        #expect(store.sessions["a"]?.pullRequest?.number == 8)
        clock.now = clock.now.addingTimeInterval(10)
        watcher.refresh()
        watcher.refresh()
        #expect(gh.calls.count == 2, "the call without checks waits for the floor too")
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

    private func checkedJSON(_ checks: [String], number: Int = 8, branch: String = "main") -> Data {
        ghJSON([(number, branch, false)], extra: rollup(checks))
    }

    private func checks(_ id: String = "a") -> PullRequest.CheckStatus? {
        store.sessions[id]?.pullRequest?.checkStatus
    }

    private func number(_ id: String = "a") -> Int? { store.sessions[id]?.pullRequest?.number }

    private var bound: Date { t0.addingTimeInterval(PullRequestWatcher.checksLifetime) }
    private var due: Date { t0.addingTimeInterval(PullRequestWatcher.interval) }

    /// An answered fetch at `t0` with the island open.
    private func loadedWatcher(_ first: String) -> (PullRequestWatcher, Clock) {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(checkedJSON([first]))
        return (watcher, clock)
    }

    @Test func theLifetimeOutlastsAReplacementThatGhNeverAnswers() {
        #expect(PullRequestWatcher.checksLifetime >= PullRequestWatcher.interval
            + SessionStore.housekeepingInterval + GitHubCLI.timeout + GitHubCLI.killGrace)
        #expect(PullRequestWatcher.checksLifetime < 150, "the README's bound, with a sweep to spare")
    }

    @Test func aVerdictStaysWhileItsReplacementIsOnTheWayAndTheAnswerReplacesIt() {
        let (watcher, clock) = loadedWatcher(passedRun)
        clock.now = due
        store.refreshCheckouts()          // the housekeeping sweep, with the island open
        #expect(gh.calls.count == 2)
        #expect(checks() == .success, "no blink while gh is asked again")
        gh.answerNext(checkedJSON([failedRun]))
        #expect(checks() == .failure)
        _ = watcher
    }

    @Test func aFailedReplacementClearsTheVerdictAndKeepsTheNumber() {
        let (watcher, clock) = loadedWatcher(passedRun)
        clock.now = due
        watcher.refresh()
        #expect(checks() == .success)
        gh.answerNext(nil)
        #expect(checks() == nil)
        #expect(number() == 8)
    }

    @Test func aReplacementThatNeverAnswersDoesNotKeepTheVerdictPastTheBound() {
        let (watcher, clock) = loadedWatcher(passedRun)
        clock.now = due
        watcher.refresh()
        clock.now = bound.addingTimeInterval(-1)
        store.refreshCheckouts()
        #expect(checks() == .success)
        clock.now = bound
        store.refreshCheckouts()
        #expect(checks() == nil)
        #expect(number() == 8)
        #expect(gh.calls.count == 2, "still waiting on the second call")
    }

    /// A closed island and a peek both leave `expanded` false, so only the sweep reaches the watcher.
    @Test func inAClosedIslandOrAPeekTheSweepExpiresTheVerdictAtTheBound() {
        let (watcher, clock) = loadedWatcher(passedRun)
        watcher.expanded = false
        clock.now = bound.addingTimeInterval(-1)
        store.refreshCheckouts()
        #expect(checks() == .success)
        clock.now = bound
        store.refreshCheckouts()
        #expect(checks() == nil)
        #expect(number() == 8)
        start("b", in: f.dir("one/sub"))
        store.refreshCheckouts()
        #expect(number("b") == 8)
        #expect(checks("b") == nil, "a later row does not bring the old verdict back")
    }

    @Test func aVerdictExpiresEvenWhenGhCanNoLongerBeRun() {
        let (watcher, clock) = loadedWatcher(failedRun)
        gh.installed = false
        clock.now = bound.addingTimeInterval(-1)
        store.refreshCheckouts()
        #expect(checks() == .failure)
        clock.now = bound
        store.refreshCheckouts()
        #expect(checks() == nil)
        #expect(gh.calls.count == 1)
        _ = watcher
    }

    @Test func anAnswerAlreadyPastTheBoundHasNoVerdict() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        watcher.expanded = false
        clock.now = bound
        gh.answerNext(checkedJSON([passedRun]))
        #expect(number() == 8)
        #expect(checks() == nil)
    }

    @Test func aNewAnswerReplacesTheVerdict() {
        let (watcher, clock) = loadedWatcher(runningRun)
        #expect(checks() == .pending)
        clock.now = due
        watcher.refresh()
        gh.answerNext(checkedJSON([passedRun]))
        #expect(checks() == .success)
        clock.now = clock.now.addingTimeInterval(PullRequestWatcher.interval)
        watcher.refresh()
        gh.answerNext(checkedJSON([checkRun("COMPLETED", "SKIPPED")]))
        #expect(number() == 8)
        #expect(checks() == nil)
    }

    // MARK: A clock that goes back

    @Test(arguments: [(0.0, PullRequest.CheckStatus.success), (-1.0, nil), (-86400.0, nil)])
    func aVerdictFromAFetchThatStartsAfterNowIsDropped(seconds: Double, verdict: PullRequest.CheckStatus?) {
        let (watcher, clock) = loadedWatcher(passedRun)
        watcher.expanded = false
        clock.now = t0.addingTimeInterval(seconds)
        store.refreshCheckouts()
        #expect(checks() == verdict)
        #expect(number() == 8)
        #expect(gh.calls.count == 1)
        clock.now = t0
        store.refreshCheckouts()
        #expect(checks() == verdict, "a dropped verdict does not come back with the clock")
    }

    @Test func anAnswerToAFetchThatStartsAfterNowHasNoVerdict() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        watcher.expanded = false
        clock.now = t0.addingTimeInterval(-1)
        gh.answerNext(checkedJSON([passedRun]))
        #expect(number() == 8)
        #expect(checks() == nil)
    }

    @Test func aClockSetBackAllowsTheNextLookAndTheFloorCountsFromThere() {
        let (watcher, clock) = loadedWatcher(passedRun)
        clock.now = t0.addingTimeInterval(-86400)
        watcher.refresh()
        #expect(gh.calls.count == 2)
        #expect(checks() == nil)
        gh.answerNext(checkedJSON([failedRun]))
        #expect(checks() == .failure)
        next(watcher, clock, after: PullRequestWatcher.interval - 1)
        #expect(gh.calls.count == 2)
        next(watcher, clock, after: 1)
        #expect(gh.calls.count == 3)
    }

    // MARK: A repository whose checks cannot be listed

    private var plainList: Data { ghJSON([(8, "main", false)]) }

    /// Moves the clock and lets the watcher make whatever call is due.
    private func next(_ watcher: PullRequestWatcher, _ clock: Clock,
                      after seconds: TimeInterval = PullRequestWatcher.interval) {
        clock.now = clock.now.addingTimeInterval(seconds)
        watcher.refresh()
    }

    /// One look whose call with checks fails and the next, whose call without them works.
    private func failChecks(_ watcher: PullRequestWatcher, _ clock: Clock) {
        next(watcher, clock)
        gh.answerNext(nil)
        next(watcher, clock)
        gh.answerNext(plainList)
    }

    /// A loaded watcher whose checks then failed twice, so the hour without them started at `from`.
    private func plainWatcher() -> (PullRequestWatcher, Clock, from: Date) {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        failChecks(watcher, clock)
        return (watcher, clock, clock.now)
    }

    /// For each call made for `repository`, whether it asked for checks.
    private func asked(_ repository: URL) -> [Bool] {
        zip(gh.calls, gh.checked).filter { $0.0 == repository.path }.map(\.1)
    }

    @Test func callsThatWorkKeepAskingForChecks() {
        let (watcher, clock) = loadedWatcher(passedRun)
        for _ in 1...3 {
            next(watcher, clock)
            gh.answerNext(checkedJSON([passedRun]))
        }
        #expect(gh.checked == [true, true, true, true])
        #expect(checks() == .success)
    }

    @Test func aFailedCallWithChecksIsFollowedByOneWithoutThem() {
        let (watcher, clock) = loadedWatcher(passedRun)
        next(watcher, clock)
        gh.answerNext(nil)
        #expect(number() == 8)
        #expect(checks() == nil)
        #expect(gh.calls.count == 2, "no extra call")
        next(watcher, clock, after: PullRequestWatcher.interval - 1)
        #expect(gh.calls.count == 2)
        next(watcher, clock, after: 1)
        #expect(gh.checked == [true, true, false])
        #expect(number() == 8, "the number stays while gh is asked again")
        gh.answerNext(ghJSON([(9, "main", false)]))
        #expect(number() == 9)
        #expect(checks() == nil)
    }

    @Test func aRowStartedAfterAFailedCallWithChecksSeesTheKeptNumber() {
        let (watcher, clock) = loadedWatcher(passedRun)
        next(watcher, clock)
        gh.answerNext(nil)
        start("b", in: f.dir("one/sub"))
        watcher.refresh()
        #expect(number("b") == 8)
        #expect(checks("b") == nil)
    }

    @Test func aFailedCallWithoutChecksClearsTheNumbersAndAsksForChecksAgain() {
        let (watcher, clock) = loadedWatcher(passedRun)
        next(watcher, clock)
        gh.answerNext(nil)
        next(watcher, clock)
        gh.answerNext(nil)
        #expect(store.sessions["a"]?.pullRequest == nil)
        next(watcher, clock)
        #expect(gh.checked == [true, true, false, true])
        gh.answerNext(checkedJSON([failedRun]))
        #expect(checks() == .failure, "a failure without the checks too is not held against them")
    }

    @Test func oneFailureThenRecoveryAsksForTheChecksAgainAndTheVerdictReturns() {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        #expect(checks() == nil)
        next(watcher, clock, after: PullRequestWatcher.interval - 1)
        #expect(gh.calls.count == 3, "the retry waits for the floor")
        next(watcher, clock, after: 1)
        #expect(gh.checked == [true, true, false, true])
        #expect(number() == 8)
        #expect(checks() == nil, "no verdict until the retry answers")
        gh.answerNext(checkedJSON([failedRun]))
        #expect(checks() == .failure)
    }

    @Test func aSecondFailureLeavesTheChecksOutForTheHour() {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        failChecks(watcher, clock)
        #expect(number() == 8)
        #expect(checks() == nil)
        next(watcher, clock)
        #expect(gh.checked == [true, true, false, true, false, false])
    }

    @Test func aCallWithChecksThatWorksForgetsTheEarlierFailure() {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        next(watcher, clock)
        gh.answerNext(checkedJSON([passedRun]))
        failChecks(watcher, clock)
        next(watcher, clock)
        #expect(gh.checked == [true, true, false, true, true, false, true])
    }

    @Test func aFailureWithoutChecksAfterTheRetryForgetsBothFailures() {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        next(watcher, clock)
        gh.answerNext(nil)
        #expect(number() == 8)
        next(watcher, clock)
        gh.answerNext(nil)
        #expect(store.sessions["a"]?.pullRequest == nil)
        failChecks(watcher, clock)
        next(watcher, clock)
        #expect(gh.checked == [true, true, false, true, false, true, false, true])
    }

    @Test func aRepositoryThatAnswersOnlyWithoutChecksIsAskedThatWayForAnHour() {
        let (watcher, clock, from) = plainWatcher()
        #expect(PullRequestWatcher.withoutChecksInterval == 3600)
        // Stops far enough short of the hour for the floor to allow a call a second before it ends.
        while clock.now.addingTimeInterval(2 * PullRequestWatcher.interval) < from.addingTimeInterval(3599) {
            next(watcher, clock)
            #expect(gh.checked.last == false)
            gh.answerNext(plainList)
            #expect(number() == 8)
        }
        clock.now = from.addingTimeInterval(3599)
        watcher.refresh()
        #expect(gh.checked.last == false, "a later success does not restart the hour")
        gh.answerNext(plainList)
        next(watcher, clock)
        #expect(gh.checked.last == true)
        gh.answerNext(checkedJSON([failedRun]))
        #expect(checks() == .failure)
        next(watcher, clock)
        #expect(gh.checked.last == true)
    }

    @Test(arguments: [(3599.0, false), (3600.0, true)])
    func theHourEndsExactlyOnTheHour(seconds: Double, asksForChecks: Bool) {
        let (watcher, clock, _) = plainWatcher()
        next(watcher, clock, after: seconds)
        #expect(gh.checked == [true, true, false, true, false, asksForChecks])
    }

    @Test(arguments: [(3599.0, false), (3600.0, true)])
    func afterTheHourOneFailureStartsTheHourAgain(seconds: Double, asksForChecks: Bool) {
        let (watcher, clock, _) = plainWatcher()
        next(watcher, clock, after: PullRequestWatcher.withoutChecksInterval)
        gh.answerNext(nil)
        next(watcher, clock)
        gh.answerNext(plainList)
        #expect(checks() == nil)
        next(watcher, clock, after: seconds)
        #expect(gh.checked.suffix(3) == [true, false, asksForChecks])
    }

    @Test func afterTheHourACallWithChecksThatWorksForgetsTheFailures() {
        let (watcher, clock, _) = plainWatcher()
        next(watcher, clock, after: PullRequestWatcher.withoutChecksInterval)
        gh.answerNext(checkedJSON([passedRun]))
        #expect(checks() == .success)
        failChecks(watcher, clock)
        next(watcher, clock)
        #expect(gh.checked.suffix(3) == [true, false, true])
    }

    @Test func aClockSetBackEndsTheHourAndTheNextOneCountsFromThere() {
        let (watcher, clock, from) = plainWatcher()
        clock.now = from.addingTimeInterval(-86400)
        watcher.refresh()
        #expect(gh.checked.last == true)
        gh.answerNext(nil)
        next(watcher, clock)
        #expect(gh.checked.last == false)
        gh.answerNext(plainList)
        #expect(checks() == nil)
        next(watcher, clock, after: PullRequestWatcher.withoutChecksInterval - 1)
        #expect(gh.checked.last == false)
        gh.answerNext(plainList)
        next(watcher, clock)
        #expect(gh.checked.last == true, "an hour after the new start, long before the old one")
    }

    @Test func theNumbersDoNotBlinkWhenTheChecksStillFailAfterTheHour() {
        let (watcher, clock, _) = plainWatcher()
        next(watcher, clock, after: PullRequestWatcher.withoutChecksInterval)
        #expect(gh.checked.last == true)
        #expect(number() == 8)
        gh.answerNext(nil)
        #expect(number() == 8)
        next(watcher, clock)
        #expect(gh.checked.last == false)
        #expect(number() == 8)
    }

    @Test func aFailureInsideTheHourClearsTheNumbersAndStaysWithoutChecks() {
        let (watcher, clock, _) = plainWatcher()
        next(watcher, clock)
        gh.answerNext(nil)
        #expect(store.sessions["a"]?.pullRequest == nil)
        next(watcher, clock)
        #expect(gh.checked.last == false)
        gh.answerNext(plainList)
        #expect(number() == 8)
    }

    @Test func switchingOffAndOnForgetsThatARepositoryFailedWithChecks() {
        let (watcher, _, _) = plainWatcher()
        watcher.enabled = false
        watcher.enabled = true
        #expect(gh.checked == [true, true, false, true, false, true])

        gh.answerNext(nil)                 // now only "the next call leaves them out"
        watcher.enabled = false
        watcher.enabled = true
        #expect(gh.checked == [true, true, false, true, false, true, true])
    }

    @Test func switchingOffAndOnForgetsOneEarlierFailure() {
        let (watcher, clock) = loadedWatcher(passedRun)
        failChecks(watcher, clock)
        watcher.enabled = false
        watcher.enabled = true
        gh.answerNext(nil)
        next(watcher, clock)
        gh.answerNext(plainList)
        next(watcher, clock)
        #expect(gh.checked == [true, true, false, true, false, true], "that failure was the first again")
    }

    @Test func eachRepositoryCountsItsOwnFailures() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        start("b", in: main2)
        watcher.expanded = true
        gh.answerNext(nil)                             // one: first failure
        gh.answerNext(checkedJSON([passedRun]))        // two
        next(watcher, clock)
        gh.answerNext(plainList)
        gh.answerNext(nil)                             // two: first failure
        next(watcher, clock)
        gh.answerNext(nil)                             // one: second failure
        gh.answerNext(plainList)
        next(watcher, clock)
        gh.answerNext(plainList)                       // one: the hour starts
        gh.answerNext(checkedJSON([failedRun]))        // two: recovers
        #expect(checks("a") == nil)
        #expect(checks("b") == .failure)
        next(watcher, clock)
        gh.answerNext(plainList)                       // one, inside its hour
        #expect(asked(main1) == [true, false, true, false, false])
        #expect(asked(main2) == [true, true, false, true, true])
    }

    @Test func onlyTheRepositoryThatFailedIsAskedWithoutChecks() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        start("b", in: main2)
        watcher.expanded = true
        gh.answerNext(nil)
        gh.answerNext(plainList)
        next(watcher, clock)
        gh.answerNext(plainList)
        gh.answerNext(plainList)
        #expect(gh.calls == [main1.path, main2.path, main1.path, main2.path])
        #expect(gh.checked == [true, true, false, true])
    }

    @Test func aBranchChangeShowsOnlyTheNewBranchsVerdict() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(ghJSON([(8, "main", false)], extra: rollup([failedRun])))
        watcher.expanded = false
        #expect(checks() == .failure)
        f.write("ref: refs/heads/other\n", "one/.git/HEAD")
        store.refreshCheckouts()
        #expect(store.sessions["a"]?.branch == "other")
        #expect(store.sessions["a"]?.pullRequest == nil)
        f.write("ref: refs/heads/main\n", "one/.git/HEAD")
        store.refreshCheckouts()
        #expect(checks() == .failure)
        clock.now = bound
        f.write("ref: refs/heads/other\n", "one/.git/HEAD")
        store.refreshCheckouts()
        f.write("ref: refs/heads/main\n", "one/.git/HEAD")
        store.refreshCheckouts()
        watcher.refresh()
        #expect(number() == 8)
        #expect(checks() == nil, "switching back does not revive an expired verdict")
    }

    @Test func switchingOffDuringARequestKeepsItsVerdictOut() {
        let (watcher, clock) = makeWatcher()
        start("a", in: main1)
        watcher.expanded = true
        gh.answerNext(checkedJSON([passedRun]))
        clock.now = t0.addingTimeInterval(PullRequestWatcher.interval)
        watcher.refresh()
        #expect(gh.calls.count == 2)
        watcher.enabled = false
        #expect(store.sessions["a"]?.pullRequest == nil)
        gh.answerNext(checkedJSON([failedRun]))
        #expect(store.sessions["a"]?.pullRequest == nil)
        #expect(gh.calls.count == 2)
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

    /// The first run records its pid after ignoring SIGTERM. Later runs answer at once.
    private func fakeGH() throws -> String {
        let script = f.write("""
            #!/bin/sh
            if [ -s "\(f.base.path)/ready" ]; then
                echo '[{"number":7,"headRefName":"main","isDraft":false,"url":"https://github.com/o/r/pull/7","isCrossRepository":false}]'
                exit 0
            fi
            trap '' TERM
            echo $$ > "\(f.base.path)/ready"
            exec /bin/sleep 600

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

    private var readyPID: Int32? {
        (try? String(contentsOf: f.base.appendingPathComponent("ready"), encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// The process is gone a beat before its completion reaches the main queue and frees the slot.
    private func refreshUntilPullRequest(_ watcher: PullRequestWatcher) async -> Bool {
        await waitUntil {
            watcher.refresh()
            return store.sessions["a"]?.pullRequest?.number == 7
        }
    }

    @Test func turningOffWhileRunningKillsAGhThatIgnoresSigterm() async throws {
        store.ingest(envelope("SessionStart", session: "a", cwd: repo.path))
        let clock = ClockBox(t0)
        let path = try fakeGH()
        let cli = GitHubCLI.live(locate: { path }, timeout: 3600, killGrace: 0.3)
        let watcher = PullRequestWatcher(store: store, cli: cli, now: { clock.value })
        defer { cli.cancel() }
        watcher.expanded = true
        try #require(await waitUntil { readyPID != nil })
        let pid = try #require(readyPID)
        #expect(!processIsGone(pid))
        watcher.enabled = false
        try #require(await waitUntil { processIsGone(pid) })

        // The lookup slot is free again: a later one starts and its answer is used.
        watcher.enabled = true
        #expect(await refreshUntilPullRequest(watcher))
    }

    @Test func aTimedOutGhThatIgnoresSigtermIsKilledAndALaterLookupProceeds() async throws {
        store.ingest(envelope("SessionStart", session: "a", cwd: repo.path))
        let clock = ClockBox(t0)
        let path = try fakeGH()
        var expiry: DispatchWorkItem?
        let schedule = Run.Schedule { _, work in expiry = work }
        let cli = GitHubCLI.live(locate: { path }, killGrace: 0.3, schedule: schedule)
        let watcher = PullRequestWatcher(store: store, cli: cli, now: { clock.value })
        defer { cli.cancel() }
        watcher.expanded = true
        let timeout = try #require(expiry)
        try #require(await waitUntil { readyPID != nil })
        let pid = try #require(readyPID)
        try #require(!processIsGone(pid))

        // Fire the real timeout only after the child has ignored SIGTERM, even on a loaded machine.
        timeout.perform()
        try #require(await waitUntil { processIsGone(pid) })
        #expect(store.sessions["a"]?.pullRequest == nil)

        clock.value = clock.value.addingTimeInterval(121)
        #expect(await refreshUntilPullRequest(watcher))
    }
}

private final class ClockBox {
    var value: Date
    init(_ value: Date) { self.value = value }
}
