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
            store.detailsLookup = { _, _, _ in
                #expect(!Thread.isMainThread)
                return .init(model: "background-model", originator: "background-origin")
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
        #expect(store.sessions["a"]?.model == "background-model")
        #expect(store.sessions["a"]?.originator == "background-origin")
    }

    @Test func hookModelSupersedesPendingLookupEvenWhenUnchangedOnToolEvent() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, _ in .init(model: "lookup", originator: "codex-tui") }
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["model": "hook"]))
        store.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 3, extra: ["model": "hook"]))
        jobs[1](); jobs[0]()
        #expect(store.sessions["a"]?.model == "hook")
        #expect(store.sessions["a"]?.originator == "codex-tui")
        // A later model-less refresh can supply a new model.
        store.ingest(agentEnvelope("Stop", session: "a", ts: 4))
        jobs[2]()
        #expect(store.sessions["a"]?.model == "lookup")
    }

    @Test func partialDetailsRemainIndependentAcrossReverseDelivery() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, path in
            path == "model" ? .init(model: "old-model") : .init(originator: "new-origin")
        }
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["transcript_path": "model"]))
        store.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        jobs[1](); jobs[0]()
        #expect(store.sessions["a"]?.model == "old-model")
        #expect(store.sessions["a"]?.originator == "new-origin")
        store.detailsLookup = { _, _, path in
            path == "origin" ? .init(originator: "later-origin") : .init(model: "later-model")
        }
        store.ingest(agentEnvelope("Stop", session: "a", ts: 3, extra: ["transcript_path": "origin"]))
        store.ingest(agentEnvelope("Stop", session: "a", ts: 4))
        jobs[3](); jobs[2]()
        #expect(store.sessions["a"]?.model == "later-model")
        #expect(store.sessions["a"]?.originator == "later-origin")
    }

    @Test func detailsRespectSameEventHookAndSessionLifetime() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, _ in .init(model: "lookup", originator: "old-origin") }
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 1, extra: ["model": "hook"]))
        jobs[0]()
        #expect(store.sessions["a"]?.model == "hook")
        #expect(store.sessions["a"]?.originator == "old-origin")
        store.ingest(agentEnvelope("Stop", session: "a", ts: 2))
        store.remove("a")
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 3))
        jobs[1]()
        #expect(store.sessions["a"]?.model == nil)
        #expect(store.sessions["a"]?.originator == nil)
        jobs[2]()
        #expect(store.sessions["a"]?.model == "lookup")
    }

    // The deferral's fallback timer fires on the main queue, so the test runs there too.
    @Test @MainActor func ambiguousCodexJumpWaitsForPendingOriginAndUsesCurrentSession() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, _ in .init(originator: "codex-tui") }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        var jumped: AgentSession?
        #expect(store.deferJumpIfNeeded("a") { jumped = $0 })
        #expect(jumped == nil)
        store.ingest(agentEnvelope("PostToolUse", session: "a", agent: "codex", ts: 2))
        jobs[0](); jobs[1]()
        #expect(jumped?.originator == "codex-tui")
        #expect(jumped?.updatedAt == at(2))
        #expect(!store.deferJumpIfNeeded("a") { _ in Issue.record("Unexpected deferral") })
    }

    // The deferral's fallback timer fires on the main queue, so the test runs there too.
    @Test @MainActor func ambiguousJumpFallsBackAfterNilAndCancelsAfterReplacement() {
        var jobs: [() -> Void] = []
        let store = SessionStore(metadataWork: { jobs.append($0) }, metadataDelivery: { $0() })
        store.detailsLookup = { _, _, _ in nil }
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 1))
        var calls = 0
        let deferred = store.deferJumpIfNeeded("a") { session in
            calls += 1
            #expect(session.originator == nil)
        }
        #expect(deferred)
        jobs[0](); jobs[1]()
        #expect(calls == 1)
        // A Codex run with no terminal and no originator is read again on each click.
        #expect(store.deferJumpIfNeeded("a") { _ in calls += 1 })
        jobs[2](); jobs[3]()
        #expect(calls == 2)
        store.ingest(agentEnvelope("Stop", session: "a", agent: "codex", ts: 2))
        #expect(store.deferJumpIfNeeded("a") { _ in calls += 1 })
        store.remove("a")
        store.ingest(agentEnvelope("SessionStart", session: "a", agent: "codex", ts: 3))
        jobs[4](); jobs[5]()
        #expect(calls == 2)
        jobs[6]()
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

    /// The demo fixtures are built on whatever thread a test runs on. With the default worker they
    /// would hand their branch lookups to the metadata queue and write the results back on the
    /// main queue, racing the test thread's own reads of the store (the CI crash in
    /// `refreshMetadata`'s delivery block). Built inline, the branch is there on return.
    @Test func demoStoresResolveMetadataInlineSoNothingLandsOnTheMainQueueLater() {
        for _ in 0..<20 {
            let store = Snapshot.demoLongTitleStore()
            #expect(store.sessions["l1"]?.branch == "hero-motion")
            #expect(store.sessions["l3"]?.branch == "hero-motion")
            #expect(store.ordered.count == 3)
        }
        for build in [Snapshot.demoQuietStore, Snapshot.demoMatchingFolders, Snapshot.demoLongFolders] {
            let store = build()
            #expect(!store.ordered.isEmpty)
        }
    }
}
