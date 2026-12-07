import Foundation
import Observation
import Testing
@testable import Bellhop

/// Fake repositories and worktrees under a throwaway directory. Nothing here reads a real checkout.
final class GitFixture {
    let base: URL

    init() {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-gitctx-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    func dir(_ relative: String) -> URL {
        let url = base.appendingPathComponent(relative, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func write(_ text: String, _ relative: String) -> URL {
        let url = base.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A main checkout: `<relative>/.git/HEAD`.
    @discardableResult
    func repo(_ relative: String, head: String = "ref: refs/heads/main\n") -> URL {
        write(head, "\(relative)/.git/HEAD")
        return dir(relative)
    }

    /// A linked worktree of `main` with git's own layout: `<git dir>/worktrees/<name>/{HEAD,commondir}`
    /// and a `.git` file in the checkout. `pointer` replaces the `gitdir:` path (to write a relative one).
    @discardableResult
    func worktree(_ relative: String, of main: URL, name: String, head: String, bare: Bool = false,
                  pointer: String? = nil) -> URL {
        let common = bare ? main : main.appendingPathComponent(".git", isDirectory: true)
        let metadata = common.appendingPathComponent("worktrees/\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try? "../..\n".write(to: metadata.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try? head.write(to: metadata.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        write("gitdir: \(pointer ?? metadata.path)\n", "\(relative)/.git")
        return dir(relative)
    }

    func headFile(_ checkoutRoot: URL) -> URL { checkoutRoot.appendingPathComponent(".git/HEAD") }
}

func setModified(_ url: URL, _ date: Date) {
    try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

func modified(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

private let commit40 = "0123456789abcdef0123456789abcdef01234567"
private let commit64 = String(repeating: "ab12", count: 16)

@Suite struct GitReaderTests {
    // MARK: Positive

    @Test func mainCheckoutIsReadFromANestedCwd() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feature/x\n")
        let nested = f.dir("proj/a/b/c")
        let checkout = try #require(Git.checkout(for: nested.path))
        #expect(checkout == Git.Checkout(path: repo.path, repository: repo.path, head: .branch("feature/x")))
        #expect(!checkout.isLinked)
        #expect(checkout.branch == "feature/x")
    }

    @Test func linkedWorktreeWithAnAbsoluteGitdirOwnsItsHead() throws {
        let f = GitFixture()
        let main = f.repo("main")
        let tree = f.worktree("trees/fix", of: main, name: "fix", head: "ref: refs/heads/fix/it\n")
        let checkout = try #require(Git.checkout(for: f.dir("trees/fix/src").path))
        #expect(checkout.path == tree.path)
        #expect(checkout.repository == main.path)
        #expect(checkout.head == .branch("fix/it"))
        #expect(checkout.isLinked)
    }

    @Test func linkedWorktreeWithARelativeGitdir() throws {
        let f = GitFixture()
        let main = f.repo("main")
        let tree = f.worktree("trees/rel", of: main, name: "rel", head: "ref: refs/heads/rel\n",
                              pointer: "../../main/.git/worktrees/rel")
        let checkout = try #require(Git.checkout(for: tree.path))
        #expect(checkout.path == tree.path)
        #expect(checkout.repository == main.path)
        #expect(checkout.head == .branch("rel"))
        #expect(checkout.isLinked)
    }

    @Test(arguments: [commit40, commit64])
    func detachedHeadKeepsTheFirstSevenDigits(commit: String) throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: commit + "\n")
        let checkout = try #require(Git.checkout(for: repo.path))
        #expect(checkout.head == .detached(String(commit.prefix(7))))
        #expect(checkout.branch == nil)
        #expect(checkout.head.label == "detached " + String(commit.prefix(7)))
        #expect(checkout.head.branch == nil)
    }

    @Test func detachedLabelReadsDetachedAndTheShortCommit() {
        #expect(Git.Head.detached("0123456").label == "detached 0123456")
        #expect(Git.Head.branch("main").label == "main")
    }

    @Test func anUnbornBranchIsStillABranch() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/unborn\n")   // no refs/ directory at all
        #expect(try #require(Git.checkout(for: repo.path)).head == .branch("unborn"))
    }

    @Test func branchNamesKeepSlashesAndNonASCIILetters() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feat/café-日本語/x\n")
        #expect(try #require(Git.checkout(for: repo.path)).head == .branch("feat/café-日本語/x"))
    }

    @Test func aWorktreeOfABareRepositoryIsLinkedToTheBareDirectory() throws {
        let f = GitFixture()
        let bare = f.dir("store.git")
        f.write("ref: refs/heads/main\n", "store.git/HEAD")
        f.dir("store.git/objects")
        f.dir("store.git/refs")
        let tree = f.worktree("trees/w", of: bare, name: "w", head: "ref: refs/heads/w\n", bare: true)
        let checkout = try #require(Git.checkout(for: tree.path))
        #expect(checkout.repository == bare.path)
        #expect(checkout.isLinked)
        #expect(checkout.head == .branch("w"))
    }

    @Test func aSubmoduleIsNotLinkedAndHasItsOwnHead() throws {
        let f = GitFixture()
        let outer = f.repo("outer")
        let modules = f.dir("outer/.git/modules/sub")
        f.write("ref: refs/heads/sub-branch\n", "outer/.git/modules/sub/HEAD")
        let sub = f.dir("outer/sub")
        f.write("gitdir: \(modules.path)\n", "outer/sub/.git")
        let checkout = try #require(Git.checkout(for: sub.path))
        #expect(checkout == Git.Checkout(path: sub.path, repository: sub.path, head: .branch("sub-branch")))
        #expect(!checkout.isLinked)
        #expect(try #require(Git.checkout(for: outer.path)).head == .branch("main"))
    }

    @Test func aSymlinkedCwdIsFoundThroughTheSymlink() throws {
        let f = GitFixture()
        f.repo("real")
        f.dir("real/sub")
        let link = f.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.base.appendingPathComponent("real"))
        let checkout = try #require(Git.checkout(for: link.appendingPathComponent("sub").path))
        #expect(checkout.path == link.path)
        #expect(checkout.repository == link.path)
    }

    @Test func trailingWhitespaceAndCRLFAreTrimmed() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/crlf  \r\n")
        #expect(try #require(Git.checkout(for: repo.path)).head == .branch("crlf"))
        f.write(commit40 + "\r\n", "proj/.git/HEAD")
        #expect(try #require(Git.checkout(for: repo.path)).head == .detached("0123456"))
    }

    @Test func onlyTheFirstLineOfHeadCounts() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/first\nref: refs/heads/second\n")
        #expect(try #require(Git.checkout(for: repo.path)).head == .branch("first"))
    }

    @Test func branchHelperKeepsItsSignature() {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/b\n")
        #expect(Git.branch(for: repo.path) == "b")
        f.write(commit40, "proj/.git/HEAD")
        #expect(Git.branch(for: repo.path) == nil)
    }

    // MARK: Negative: no checkout

    @Test func anEmptyRelativeMissingOrNonDirectoryCwdHasNoCheckout() {
        let f = GitFixture()
        let repo = f.repo("proj")
        let file = f.write("x", "proj/file.txt")
        #expect(Git.checkout(for: "") == nil)
        #expect(Git.checkout(for: "proj") == nil)
        #expect(Git.checkout(for: "relative/path") == nil)
        #expect(Git.checkout(for: repo.appendingPathComponent("missing").path) == nil)
        #expect(Git.checkout(for: file.path) == nil)
    }

    @Test func noDotGitAnywhereAboveMeansNoCheckout() {
        let f = GitFixture()
        #expect(Git.checkout(for: f.dir("plain/deeper").path) == nil)
    }

    @Test func aBareRepositoryIsNotACheckoutOfItself() {
        let f = GitFixture()
        let bare = f.dir("store.git")
        f.write("ref: refs/heads/main\n", "store.git/HEAD")
        f.dir("store.git/objects")
        #expect(Git.checkout(for: bare.path) == nil)
        #expect(Git.checkout(for: f.dir("store.git/objects").path) == nil)
    }

    @Test func aGitFileWithoutAUsablePointerHasNoCheckout() {
        let f = GitFixture()
        let missing = f.dir("trees/missing")
        f.write("gitdir: \(f.base.path)/no/such/dir\n", "trees/missing/.git")
        #expect(Git.checkout(for: missing.path) == nil)
        let empty = f.dir("trees/empty")
        f.write("gitdir:   \n", "trees/empty/.git")
        #expect(Git.checkout(for: empty.path) == nil)
        let noKey = f.dir("trees/nokey")
        f.write("\(f.base.path)/anything\n", "trees/nokey/.git")
        #expect(Git.checkout(for: noKey.path) == nil)
        let blank = f.dir("trees/blank")
        f.write("", "trees/blank/.git")
        #expect(Git.checkout(for: blank.path) == nil)
    }

    @Test func aCraftedGitdirPointingAtADirectoryWithoutGitStructureHasNoRepository() {
        let f = GitFixture()
        let elsewhere = f.dir("elsewhere")
        let metadata = f.dir("meta")
        f.write("ref: refs/heads/x\n", "meta/HEAD")
        f.write("\(elsewhere.path)\n", "meta/commondir")
        let tree = f.dir("trees/evil")
        f.write("gitdir: \(metadata.path)\n", "trees/evil/.git")
        #expect(Git.checkout(for: tree.path) == nil)
        // A HEAD alone does not make a bare repository; objects and refs both must be there.
        f.write("ref: refs/heads/main\n", "elsewhere/HEAD")
        #expect(Git.checkout(for: tree.path) == nil)
        f.dir("elsewhere/objects")
        #expect(Git.checkout(for: tree.path) == nil)
        f.dir("elsewhere/refs")
        #expect(Git.checkout(for: tree.path)?.repository == elsewhere.path)
    }

    @Test func aCommondirEndingInDotGitNeedsItsParentToBeARepository() {
        let f = GitFixture()
        let metadata = f.dir("meta")
        f.write("ref: refs/heads/x\n", "meta/HEAD")
        let fakeParent = f.dir("fake")
        f.write("\(fakeParent.path)/.git\n", "meta/commondir")
        let tree = f.dir("trees/evil")
        f.write("gitdir: \(metadata.path)\n", "trees/evil/.git")
        #expect(Git.checkout(for: tree.path) == nil)   // `fake` exists but holds no `.git`
        f.write("ref: refs/heads/main\n", "fake/.git/HEAD")
        #expect(Git.checkout(for: tree.path)?.repository == fakeParent.path)
    }

    @Test func aMissingHeadFileHasNoCheckout() {
        let f = GitFixture()
        f.dir("proj/.git")
        #expect(Git.checkout(for: f.base.appendingPathComponent("proj").path) == nil)
    }

    @Test(arguments: [
        "", "\n", "hello", "0123456789abcdef", "ref: refs/tags/v1", "ref: refs/remotes/origin/x",
        "ref: refs/heads/", "ref: refs/heads/bad\u{01}name", "ref: refs/heads/bad\u{7f}name",
        "ref: refs/heads/" + String(repeating: "a", count: 256),
        String(repeating: "g", count: 40), String(repeating: "a", count: 41), String(repeating: "a", count: 39),
    ])
    func anUnreadableHeadHasNoCheckout(content: String) {
        let f = GitFixture()
        let repo = f.repo("proj", head: content)
        #expect(Git.checkout(for: repo.path) == nil)
    }

    @Test func aBranchNameOfExactlyTheLimitIsKept() throws {
        let f = GitFixture()
        let name = String(repeating: "a", count: 255)
        let repo = f.repo("proj", head: "ref: refs/heads/\(name)\n")
        #expect(try #require(Git.checkout(for: repo.path)).head == .branch(name))
    }

    @Test func aHeadWithoutReadPermissionHasNoCheckout() throws {
        let f = GitFixture()
        let repo = f.repo("proj")
        let head = f.headFile(repo)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: head.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: head.path) }
        #expect(Git.checkout(for: repo.path) == nil)
    }
}

@Suite struct HeadCacheTests {
    private let early = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func theOldAnswerIsReturnedWhileTheModificationDateIsUnchanged() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/old\n")
        let head = f.headFile(repo)
        setModified(head, early)
        let first = Git.checkouts(for: [repo.path], cache: Git.HeadCache())
        #expect(first.found[repo.path]?.head == .branch("old"))

        f.write("ref: refs/heads/new\n", "proj/.git/HEAD")
        setModified(head, early)
        let same = Git.checkouts(for: [repo.path], cache: first.cache)
        #expect(same.found[repo.path]?.head == .branch("old"))

        setModified(head, early.addingTimeInterval(10))
        let moved = Git.checkouts(for: [repo.path], cache: same.cache)
        #expect(moved.found[repo.path]?.head == .branch("new"))
    }

    @Test func aCachedHeadStopsShowingOnceItIsUnreadable() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/cached\n")
        let head = f.headFile(repo)
        setModified(head, early)
        let first = Git.checkouts(for: [repo.path], cache: Git.HeadCache())
        #expect(first.found[repo.path]?.head == .branch("cached"))

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: head.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: head.path) }
        #expect(modified(head) == early)   // chmod leaves the date alone, so the old key still matches
        let locked = Git.checkouts(for: [repo.path], cache: first.cache)
        #expect(locked.found.isEmpty)
        #expect(locked.cache.entries.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: head.path)
        #expect(Git.checkouts(for: [repo.path], cache: locked.cache).found[repo.path]?.head == .branch("cached"))
    }

    @Test func theReturnedCacheHoldsOnlyWhatThisCallUsed() {
        let f = GitFixture()
        let a = f.repo("a")
        let b = f.repo("b")
        let both = Git.checkouts(for: [a.path, b.path], cache: Git.HeadCache())
        #expect(Set(both.cache.entries.keys) == [f.headFile(a).path, f.headFile(b).path])
        let onlyB = Git.checkouts(for: [b.path], cache: both.cache)
        #expect(Set(onlyB.cache.entries.keys) == [f.headFile(b).path])
        #expect(Git.checkouts(for: [], cache: both.cache).cache.entries.isEmpty)
    }

    @Test func twoCwdsInOneCheckoutShareOneEntry() {
        let f = GitFixture()
        let repo = f.repo("proj")
        let nested = f.dir("proj/sub")
        let result = Git.checkouts(for: [repo.path, nested.path], cache: Git.HeadCache())
        #expect(result.found.count == 2)
        #expect(result.cache.entries.count == 1)
    }

    @Test func aCwdWithNoCheckoutLeavesNoEntry() {
        let f = GitFixture()
        let result = Git.checkouts(for: [f.dir("plain").path, "/", ""], cache: Git.HeadCache())
        #expect(result.found.isEmpty)
        #expect(result.cache.entries.isEmpty)
    }

    @Test func anUnparseableHeadIsCachedAsNoCheckoutUntilItChanges() {
        let f = GitFixture()
        let repo = f.repo("proj", head: "hello\n")
        let head = f.headFile(repo)
        setModified(head, early)
        let first = Git.checkouts(for: [repo.path], cache: Git.HeadCache())
        #expect(first.found.isEmpty)
        f.write("ref: refs/heads/fixed\n", "proj/.git/HEAD")
        setModified(head, early.addingTimeInterval(5))
        #expect(Git.checkouts(for: [repo.path], cache: first.cache).found[repo.path]?.head == .branch("fixed"))
    }

    @Test func commondirRewrittenWithHeadUntouchedMovesTheRepository() throws {
        let f = GitFixture()
        let main = f.repo("main")
        let tree = f.worktree("trees/w", of: main, name: "w", head: "ref: refs/heads/w\n")
        let head = f.base.appendingPathComponent("main/.git/worktrees/w/HEAD")
        setModified(head, early)
        let first = Git.checkouts(for: [tree.path], cache: Git.HeadCache())
        #expect(first.found[tree.path]?.repository == main.path)

        let moved = f.repo("moved")
        f.write(moved.appendingPathComponent(".git").path + "\n", "main/.git/worktrees/w/commondir")
        let second = Git.checkouts(for: [tree.path], cache: first.cache)
        #expect(second.found[tree.path]?.repository == moved.path)
        #expect(second.found[tree.path]?.head == .branch("w"))
        #expect(modified(head) == early)
    }
}

private func syncStore() -> SessionStore {
    _ = TestEnv.support
    return SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
}

/// A Claude transcript whose first entry records `gitBranch`; the live branch must never come from it.
private func transcript(_ f: GitFixture, branch: String?, name: String = "t") -> String {
    let field = branch.map { #","gitBranch":"\#($0)""# } ?? ""
    return f.write(#"{"type":"user","cwd":"/x"\#(field),"message":{"role":"user","content":"hi"}}"# + "\n",
                   "transcripts/\(name).jsonl").path
}

@Suite struct CheckoutSweepTests {
    @Test func aRewrittenHeadReachesTheRowWithNoHookEvent() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/one\n")
        let store = syncStore()
        var sweeps = 0
        store.onCheckoutSweep = { sweeps += 1 }
        store.ingest(envelope("SessionStart", cwd: repo.path))
        #expect(store.sessions["s1"]?.branch == "one")

        f.write("ref: refs/heads/two\n", "proj/.git/HEAD")
        setModified(f.headFile(repo), Date().addingTimeInterval(30))
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.branch == "two")
        #expect(store.sessions["s1"]?.checkout == Git.Checkout(path: repo.path, repository: repo.path, head: .branch("two")))
        #expect(sweeps == 1)
        store.refreshCheckouts()
        #expect(sweeps == 2)
        #expect(store.sessions["s1"]?.branch == "two")
    }

    @Test func aSwitchToADetachedCommitClearsTheBranchAndKeepsTheCheckout() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/one\n")
        let store = syncStore()
        store.ingest(envelope("SessionStart", cwd: repo.path))
        f.write("7d7d3fe" + String(repeating: "0", count: 33) + "\n", "proj/.git/HEAD")
        setModified(f.headFile(repo), Date().addingTimeInterval(30))
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.branch == nil)
        #expect(store.sessions["s1"]?.checkout?.head == .detached("7d7d3fe"))
    }

    @Test func aSweepWithNoSessionsStillCallsTheHook() {
        let store = syncStore()
        var sweeps = 0
        store.onCheckoutSweep = { sweeps += 1 }
        store.refreshCheckouts()
        #expect(sweeps == 1)
    }

    @Test func aSecondSweepWhileOneIsInFlightStartsNothing() {
        let f = GitFixture()
        let repo = f.repo("proj")
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        _ = TestEnv.support
        var sweeps = 0
        store.onCheckoutSweep = { sweeps += 1 }
        store.ingest(envelope("SessionStart", cwd: repo.path))
        jobs.removeAll()
        store.refreshCheckouts()
        store.refreshCheckouts()
        #expect(jobs.count == 1)
        jobs[0]()
        #expect(sweeps == 1)
        store.refreshCheckouts()
        #expect(jobs.count == 2)
    }

    @Test func aSweepAnswerForAChangedCwdIsDropped() {
        let f = GitFixture()
        let a = f.repo("a", head: "ref: refs/heads/in-a\n")
        let b = f.repo("b", head: "ref: refs/heads/in-b\n")
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        _ = TestEnv.support
        store.ingest(envelope("SessionStart", cwd: a.path))
        jobs.removeFirst()()
        #expect(store.sessions["s1"]?.branch == "in-a")
        store.refreshCheckouts()
        store.ingest(envelope("PostToolUse", ts: 2, cwd: b.path))
        #expect(store.sessions["s1"]?.checkout == nil)
        jobs[0]()   // the sweep, which read `a`
        #expect(store.sessions["s1"]?.checkout == nil)
        #expect(store.sessions["s1"]?.branch == nil)
        jobs[1]()   // the event refresh for `b`
        #expect(store.sessions["s1"]?.branch == "in-b")
    }

    @Test func theLiveBranchBeatsAStaleTranscript() {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/new\n")
        let path = transcript(f, branch: "old")
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: f.base.appendingPathComponent("none.sqlite"))
        }
        store.ingest(envelope("SessionStart", cwd: repo.path, extra: ["transcript_path": path]))
        #expect(store.sessions["s1"]?.recordedBranch == "old")
        #expect(store.sessions["s1"]?.branch == "new")
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.branch == "new")
    }

    @Test func aClaudeRowFallsBackToTheTranscriptBranchWhenItsCwdCannotBeReadAndReturnsToLive() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/live\n")
        let path = transcript(f, branch: "recorded")
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: f.base.appendingPathComponent("none.sqlite"))
        }
        store.ingest(envelope("SessionStart", cwd: repo.path, extra: ["transcript_path": path]))
        #expect(store.sessions["s1"]?.branch == "live")

        let moved = f.base.appendingPathComponent("proj-moved")
        try FileManager.default.moveItem(at: repo, to: moved)
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.checkout == nil)
        #expect(store.sessions["s1"]?.branch == "recorded")

        try FileManager.default.moveItem(at: moved, to: repo)
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.branch == "live")
        #expect(store.sessions["s1"]?.checkout?.path == repo.path)
    }

    @Test func aCodexRowFallsBackToTheDatabaseBranchWhenItsCwdCannotBeRead() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/live\n")
        let db = CodexFixture()
        db.thread("c1", title: "T", cwd: repo.path, ms: 1)
        db.exec("UPDATE threads SET git_branch = 'recorded' WHERE id = 'c1'")
        db.close()
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: db.db)
        }
        store.ingest(agentEnvelope("SessionStart", session: "c1", agent: "codex", cwd: repo.path))
        #expect(store.sessions["c1"]?.recordedBranch == "recorded")
        #expect(store.sessions["c1"]?.branch == "live")

        let moved = f.base.appendingPathComponent("proj-moved")
        try FileManager.default.moveItem(at: repo, to: moved)
        store.refreshCheckouts()
        #expect(store.sessions["c1"]?.branch == "recorded")
        try FileManager.default.moveItem(at: moved, to: repo)
        store.refreshCheckouts()
        #expect(store.sessions["c1"]?.branch == "live")
    }

    @Test func aRowWithNoCheckoutYetShowsTheRecordedBranchAtOnce() {
        let f = GitFixture()
        let path = transcript(f, branch: "recorded")
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: f.base.appendingPathComponent("none.sqlite"))
        }
        store.ingest(envelope("SessionStart", cwd: f.dir("plain").path, extra: ["transcript_path": path]))
        #expect(store.sessions["s1"]?.checkout == nil)
        #expect(store.sessions["s1"]?.branch == "recorded")
        #expect(store.sessions["s1"]?.pullRequest == nil)
    }

    @Test func aDetachedRowDoesNotFallBackToTheRecordedBranch() {
        let f = GitFixture()
        let repo = f.repo("proj", head: commit40 + "\n")
        let path = transcript(f, branch: "recorded")
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: f.base.appendingPathComponent("none.sqlite"))
        }
        store.ingest(envelope("SessionStart", cwd: repo.path, extra: ["transcript_path": path]))
        #expect(store.sessions["s1"]?.branch == nil)
        #expect(store.sessions["s1"]?.checkout?.head == .detached("0123456"))
        #expect(store.sessions["s1"]?.recordedBranch == "recorded")
    }

    @Test func aCwdChangeClearsBranchCheckoutAndPullRequestButKeepsTheRecordedBranch() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feat\n")
        let path = transcript(f, branch: "recorded")
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        _ = TestEnv.support
        store.detailsLookup = { agent, id, path in
            TitleLookup.details(agent: agent, id: id, transcriptPath: path, db: f.base.appendingPathComponent("none.sqlite"))
        }
        store.ingest(envelope("SessionStart", cwd: repo.path, extra: ["transcript_path": path]))
        jobs.removeFirst()()
        store.setPullRequests(["feat": try pull(7, "feat")], forRepository: repo.path)
        #expect(store.sessions["s1"]?.pullRequest?.number == 7)

        store.ingest(envelope("PostToolUse", ts: 2, cwd: f.dir("elsewhere").path))
        let after = try #require(store.sessions["s1"])
        #expect(after.branch == nil)
        #expect(after.checkout == nil)
        #expect(after.pullRequest == nil)
        #expect(after.recordedBranch == "recorded")
    }

    @Test func branchLookupStillWinsOverEverything() {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/disk\n")
        let store = syncStore()
        store.branchLookup = { _ in "seam" }
        store.ingest(envelope("SessionStart", cwd: repo.path))
        #expect(store.sessions["s1"]?.branch == "seam")
        #expect(store.sessions["s1"]?.checkout?.branch == "disk")
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.branch == "seam")
    }

    // MARK: Pull requests on rows

    private func pull(_ number: Int, _ branch: String, draft: Bool = false) throws -> PullRequest {
        PullRequest(number: number, isDraft: draft,
                    url: try #require(URL(string: "https://github.com/o/r/pull/\(number)")))
    }

    @Test func aSessionOnTheBranchGetsThePullRequestAndLosesItWhenTheListGoes() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feat\n")
        let store = syncStore()
        store.ingest(envelope("SessionStart", cwd: repo.path))
        #expect(store.sessions["s1"]?.pullRequest == nil)
        store.setPullRequests(["feat": try pull(27, "feat", draft: true), "other": try pull(28, "other")],
                              forRepository: repo.path)
        #expect(store.sessions["s1"]?.pullRequest?.label == "#27 draft")
        store.setPullRequests(nil, forRepository: repo.path)
        #expect(store.sessions["s1"]?.pullRequest == nil)
    }

    @Test func aSweepOntoAnotherBranchTakesThatBranchsPullRequestOrNone() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feat\n")
        let store = syncStore()
        store.ingest(envelope("SessionStart", cwd: repo.path))
        store.setPullRequests(["feat": try pull(27, "feat"), "other": try pull(28, "other")], forRepository: repo.path)
        f.write("ref: refs/heads/other\n", "proj/.git/HEAD")
        setModified(f.headFile(repo), Date().addingTimeInterval(30))
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.pullRequest?.number == 28)
        f.write("ref: refs/heads/nobody\n", "proj/.git/HEAD")
        setModified(f.headFile(repo), Date().addingTimeInterval(60))
        store.refreshCheckouts()
        #expect(store.sessions["s1"]?.pullRequest == nil)
    }

    @Test func noPullRequestForDetachedRecordedOnlyOrAnotherRepository() throws {
        let f = GitFixture()
        let mine = f.repo("mine", head: "ref: refs/heads/feat\n")
        let theirs = f.repo("theirs", head: "ref: refs/heads/feat\n")
        let detached = f.repo("detached", head: commit40 + "\n")
        let path = transcript(f, branch: "feat")
        let store = syncStore()
        store.detailsLookup = { agent, id, path in
            id == "recorded" ? TitleLookup.details(agent: agent, id: id, transcriptPath: path,
                                                   db: f.base.appendingPathComponent("none.sqlite")) : nil
        }
        store.ingest(envelope("SessionStart", session: "mine", cwd: mine.path))
        store.ingest(envelope("SessionStart", session: "theirs", cwd: theirs.path))
        store.ingest(envelope("SessionStart", session: "detached", cwd: detached.path))
        store.ingest(envelope("SessionStart", session: "recorded", cwd: f.dir("plain").path,
                              extra: ["transcript_path": path]))
        store.setPullRequests(["feat": try pull(27, "feat")], forRepository: mine.path)
        #expect(store.sessions["mine"]?.pullRequest?.number == 27)
        #expect(store.sessions["theirs"]?.pullRequest == nil)
        #expect(store.sessions["detached"]?.pullRequest == nil)
        #expect(store.sessions["recorded"]?.branch == "feat")
        #expect(store.sessions["recorded"]?.pullRequest == nil)
    }

    @Test func aWorktreeIsMatchedThroughItsMainRepository() throws {
        let f = GitFixture()
        let main = f.repo("main")
        let tree = f.worktree("trees/w", of: main, name: "w", head: "ref: refs/heads/feat\n")
        let store = syncStore()
        store.ingest(envelope("SessionStart", cwd: tree.path))
        store.setPullRequests(["feat": try pull(9, "feat")], forRepository: main.path)
        #expect(store.sessions["s1"]?.pullRequest?.number == 9)
    }

    @Test func aSessionWhosePullRequestIsUnchangedIsNotRewritten() throws {
        let f = GitFixture()
        let repo = f.repo("proj", head: "ref: refs/heads/feat\n")
        let store = syncStore()
        store.ingest(envelope("SessionStart", cwd: repo.path))
        final class Counter: @unchecked Sendable { var value = 0 }
        let changes = Counter()
        withObservationTracking({ _ = store.sessions }, onChange: { changes.value += 1 })
        store.setPullRequests([:], forRepository: repo.path)
        store.refreshCheckouts()
        #expect(changes.value == 0)
        store.setPullRequests(["feat": PullRequest(number: 1, isDraft: false, url: URL(string: "https://github.com/o/r/pull/1")!)],
                              forRepository: repo.path)
        #expect(changes.value == 1)
    }
}
