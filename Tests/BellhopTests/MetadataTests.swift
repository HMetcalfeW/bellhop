import Foundation
import Testing
@testable import Bellhop

@Suite struct MetadataTests {
    init() { _ = TestEnv.support }

    @Test @MainActor func defaultWorkerRunsLookupsOffMainThread() async {
        var store: SessionStore!
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            store = SessionStore(metadataDelivery: { work in
                DispatchQueue.main.async {
                    work()
                    done.resume()
                }
            })
            store.titleLookup = { _, _, _ in
                #expect(!Thread.isMainThread)
                return "Background title"
            }
            store.branchLookup = { _ in
                #expect(!Thread.isMainThread)
                return "background-branch"
            }
            store.ingest(envelope("SessionStart", session: "a", ts: 1))
            #expect(store.sessions["a"]?.foundTitle == nil)
        }
        #expect(store.sessions["a"]?.foundTitle == "Background title")
        #expect(store.sessions["a"]?.branch == "background-branch")
    }

    @Test func pendingMetadataDoesNotDelayPhaseOrLoseUnrelatedUpdates() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        var transitions = 0
        store.onTransition = { session, _ in
            transitions += 1
            #expect(session.phase == .working)
            #expect(session.foundTitle == nil)
        }
        store.titleLookup = { _, _, _ in "Found" }
        store.branchLookup = { _ in "feature" }
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1, cwd: "/repo"))
        #expect(store.sessions["a"]?.phase == .working)
        #expect(transitions == 1)
        #expect(jobs.count == 1)
        store.ingest(envelope("PostToolUse", session: "a", ts: 2))
        jobs[0]()
        #expect(store.sessions["a"]?.updatedAt == at(2))
        #expect(store.sessions["a"]?.foundTitle == "Found")
        #expect(store.sessions["a"]?.branch == "feature")
        #expect(transitions == 1)
    }

    @Test func resultsRespectFieldOrderingAndSessionLifetime() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.titleLookup = { _, _, path in path }
        store.branchLookup = { $0 }
        store.ingest(envelope("SessionStart", session: "a", ts: 1, cwd: "/old", extra: ["transcript_path": "Old"]))
        store.ingest(envelope("Stop", session: "a", ts: 2, cwd: "/new", extra: ["transcript_path": "New"]))
        jobs[1](); jobs[0]()
        #expect(store.sessions["a"]?.foundTitle == "New")
        #expect(store.sessions["a"]?.branch == "/new")
        store.ingest(envelope("Stop", session: "a", ts: 3, extra: ["transcript_path": "Removed"]))
        store.remove("a")
        store.ingest(envelope("SessionStart", session: "a", ts: 4, cwd: "/recreated"))
        jobs[2]()
        #expect(store.sessions["a"]?.foundTitle == nil)
        #expect(store.sessions["a"]?.branch == nil)
        jobs[3]()
        #expect(store.sessions["a"]?.branch == "/recreated")
    }

    @Test func reentrantTransitionCannotAttachOldWorkToReplacement() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.titleLookup = { _, _, path in path }
        store.branchLookup = { $0 }
        store.onTransition = { _, _ in
            store.onTransition = nil
            store.remove("a")
            store.ingest(envelope("SessionStart", session: "a", ts: 2, cwd: "/new"))
        }
        store.ingest(envelope("UserPromptSubmit", session: "a", ts: 1, cwd: "/old", extra: ["transcript_path": "Old"]))
        jobs[0]()
        #expect(store.sessions["a"]?.foundTitle == nil)
        #expect(store.sessions["a"]?.branch == nil)
        jobs[1]()
        #expect(store.sessions["a"]?.branch == "/new")
    }

    @Test func cwdChangeClearsOldBranchWhileSameCwdRefreshKeepsIt() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.branchLookup = { $0 }
        store.ingest(envelope("SessionStart", session: "a", ts: 1, cwd: "/old"))
        jobs[0]()
        store.ingest(envelope("Stop", session: "a", ts: 2))
        #expect(store.sessions["a"]?.branch == "/old")
        store.ingest(envelope("PostToolUse", session: "a", ts: 3, cwd: "/new"))
        #expect(store.sessions["a"]?.branch == nil)
        jobs[1]()
        #expect(store.sessions["a"]?.branch == nil)
        jobs[2]()
        #expect(store.sessions["a"]?.branch == "/new")
    }

    @Test func newerEmptyTitleDoesNotDiscardUsefulPendingTitle() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.titleLookup = { _, _, path in path }
        store.ingest(envelope("SessionStart", session: "a", ts: 1, extra: ["transcript_path": "Useful"]))
        store.ingest(envelope("Stop", session: "a", ts: 2))
        jobs[1](); jobs[0]()
        #expect(store.sessions["a"]?.foundTitle == "Useful")
    }

    @Test func replayPublishesImmediatelyWithoutTransitionsAndLiveMetadataSupersedesIt() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.titleLookup = { _, _, path in path }
        store.branchLookup = { $0 }
        var transitions = 0
        store.onTransition = { _, _ in transitions += 1 }
        store.ingest(envelope("PostToolUse", session: "a", ts: 1, cwd: "/replay", extra: ["transcript_path": "Replay"]), replay: true)
        #expect(jobs.count == 1)
        #expect(store.sessions["a"]?.foundTitle == nil)
        #expect(store.sessions["a"]?.updatedAt == at(1))
        #expect(transitions == 0)
        store.ingest(envelope("Stop", session: "a", ts: 2, cwd: "/live", extra: ["transcript_path": "Live"]))
        #expect(transitions == 1)
        jobs[1](); jobs[0]()
        #expect(store.sessions["a"]?.foundTitle == "Live")
        #expect(store.sessions["a"]?.branch == "/live")
        #expect(store.sessions["a"]?.updatedAt == at(2))
        #expect(transitions == 1)
    }
}
