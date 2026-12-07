import Foundation
import Testing
@testable import Bellhop

@Suite struct SessionFinderTests {
    @Test func matchesTitlePathRepositoryBranchAndHarnessTogether() {
        var current = session("current")
        current.title = "Café page"
        current.cwd = "/work/checkouts/hotfix/Sources"
        current.checkout = Git.Checkout(path: "/work/checkouts/hotfix", repository: "/repos/website", head: .branch("fix/unicode"))
        let recent = HistoryEntry(id: "recent", agent: "codex", cwd: "/old/checkouts/review", title: "Café page", lastActive: t0,
                                  branch: "fix/historical")
        let live = [current]
        let history = [recent]
        #expect(SessionMatch.find("CAFE website hotfix fix/unicode claude", live: live, history: history).map(\.target)
                == [.jump("current")])
        #expect(SessionMatch.find("codex historical /old/checkouts", live: live, history: history).map(\.target)
                == [.resume("recent")])
        #expect(SessionMatch.find("codex website", live: live, history: history).isEmpty)
        #expect(SessionMatch.find("claude imaginary", live: live, history: history).isEmpty)
    }

    @Test func findsNoCwdNonGitAndDeletedCwdAndDeduplicatesLiveSessionsBeforeFiltering() {
        var live = session("duplicate")
        live.title = "Current title"
        let history = [
            HistoryEntry(id: live.id, cwd: "/where/duplicate", title: "Stale title", lastActive: t0),
            HistoryEntry(id: "plain", cwd: "/folder/notes", title: "One note", lastActive: t0),
            HistoryEntry(id: "deleted", cwd: "/gone/archive", title: "Deleted checkout", lastActive: t0),
        ]
        let all = SessionMatch.find("", live: [live], history: history)
        #expect(all.map(\.target) == [.jump("duplicate"), .resume("plain"), .resume("deleted")])
        #expect(all[0].context.contains("No working directory"))
        #expect(SessionMatch.find("stale title", live: [live], history: history).isEmpty)
        #expect(SessionMatch.find("folder/notes", live: [live], history: history).map(\.target) == [.resume("plain")])
        #expect(SessionMatch.find("gone archive", live: [live], history: history).map(\.target) == [.resume("deleted")])
    }

    @Test func sameTitleAndLeafShowTheShortestDistinguishingPath() {
        let entries = ["/a/shared/site", "/b/shared/site", "/x/build/site", "/x/build/style"].enumerated().map {
            HistoryEntry(id: "\($0.offset)", cwd: $0.element, title: "Same title", lastActive: t0)
        }
        #expect(SessionMatch.find("", live: [], history: entries).map(\.location)
                == ["a/shared/site", "b/shared/site", "build/site", "style"])
    }

    @Test(arguments: ["", "/work/same-folder"])
    func disambiguatesSameFolderOrUnknownCwdSessionsWithAnIDHint(cwd: String) {
        let entries = ["abc-123456", "def-123456"].map {
            HistoryEntry(id: $0, cwd: cwd, title: "Same title", lastActive: t0)
        }
        let matches = SessionMatch.find("same title", live: [], history: entries)
        #expect(matches[0].context.hasSuffix("c-123456"))
        #expect(matches[1].context.hasSuffix("f-123456"))
        #expect(!SessionMatch.find("same title", live: [], history: [entries[0]])[0].context.contains("123456"))
    }

    @Test func recordedHistoryBranchWinsOverCurrentCheckoutBranch() {
        let checkout = Git.Checkout(path: "/work/reused", repository: "/repos/project", head: .branch("now"))
        let entry = HistoryEntry(id: "old", cwd: checkout.path, title: "Old work", lastActive: t0,
                                 branch: "back-then", checkout: checkout)
        #expect(SessionMatch.find("back-then project", live: [], history: [entry]).map(\.target) == [.resume("old")])
        #expect(SessionMatch.find("now", live: [], history: [entry]).isEmpty)
    }

    @Test func gitMetadataFollowsAnOutOfTreeWorktreeAndItsOwnHead() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appendingPathComponent("named-repository")
        let git = project.appendingPathComponent(".git")
        let metadata = git.appendingPathComponent("worktrees/local-name")
        let checkout = base.appendingPathComponent("elsewhere/local-name")
        let cwd = checkout.appendingPathComponent("nested/folder")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        try "gitdir: ../../named-repository/.git/worktrees/local-name\n".write(to: checkout.appendingPathComponent(".git"),
                                                                            atomically: true, encoding: .utf8)
        try "../..\n".write(to: metadata.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feature/the-branch\n".write(to: metadata.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        #expect(Git.checkout(for: cwd.path) == Git.Checkout(path: checkout.path, repository: project.path, head: .branch("feature/the-branch")))
        #expect(Git.checkout(for: project.path) == Git.Checkout(path: project.path, repository: project.path, head: .branch("main")))
        #expect(Git.checkout(for: checkout.appendingPathComponent("deleted").path) == nil)
        #expect(Git.checkout(for: base.path) == nil)
        #expect(Git.checkout(for: "") == nil)

        _ = TestEnv.support
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.ingest(envelope("SessionStart", cwd: cwd.path))
        #expect(SessionMatch.find("named-repository feature/the-branch", live: store.ordered, history: []).map(\.target)
                == [.jump("s1")])

        let movedProject = base.appendingPathComponent("moved-repository")
        let movedGit = movedProject.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: movedGit, withIntermediateDirectories: true)
        try movedGit.path.write(to: metadata.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        store.ingest(envelope("Stop", cwd: cwd.path))
        #expect(store.sessions["s1"]?.branch == "feature/the-branch")
        #expect(store.sessions["s1"]?.checkout?.repository == movedProject.path)

        store.ingest(envelope("Stop", cwd: base.path))
        #expect(SessionMatch.find("moved-repository", live: store.ordered, history: []).isEmpty)
    }
}
