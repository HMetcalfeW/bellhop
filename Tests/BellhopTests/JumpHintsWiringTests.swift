import Foundation
import Testing
@testable import Bellhop

// The island's jump, resume and resume-closed actions hand the store's routing hints to Jumper.

private final class Table { var procs: [CodexTerminals.Proc]? = [] }

private func thread(at date: Date, _ tail: Int = 0) -> String {
    let hex = String(UInt64(date.timeIntervalSince1970 * 1000), radix: 16)
    let padded = String(repeating: "0", count: 12 - hex.count) + hex
    return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012d", tail))"
}

@Suite struct JumpHintsWiringTests {
    private let older = thread(at: at(-86_400), 1)
    private let newer = thread(at: at(600), 2)
    private let x = CodexTerminals.Proc(pid: 500, tty: "ttys500", started: at(-3600), argv: ["codex", "resume", thread(at: at(-86_400), 1)],
                                        cwd: "/work/app")

    private struct Rig {
        let controller: IslandController
        let store: SessionStore
        let recorder = JumpRecorder()
        let seen = Seen()
    }

    private final class Seen {
        var live: [CodexTerminals.JumpHints] = []
        var proof: [CodexTerminals.JumpHints] = []
    }

    private func codexEvent(_ name: String, _ id: String, ts: Double) -> [String: Any] {
        agentEnvelope(name, session: id, agent: "codex", ts: ts, pid: 900, cwd: "/work/app")
    }

    /// `older` was resumed in a TUI and `/new` made `newer` there; both rows exist and `older` is working.
    private func rig(withNewer: Bool = true) -> Rig {
        _ = TestEnv.support
        let table = Table()
        table.procs = [x]
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexSources = CodexTerminals.Sources(processes: { table.procs }, parents: { [:] }, appBundle: { _ in nil },
                                                    environment: { _ in nil })
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex_cli_rs") }
        store.ingest(codexEvent("UserPromptSubmit", older, ts: 1))
        if withNewer { store.ingest(codexEvent("UserPromptSubmit", newer, ts: 700)) }
        store.sweepCodexTerminals(now: at(701))
        let controller = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                          taskUsage: tempTaskUsage())
        controller.runHooks = { _, _ in }
        controller.approvalHooks = fakeApprovalHooks()
        controller.localApproval = fakeLocalApproval()
        controller.general = fakeGeneralControls()
        let rig = Rig(controller: controller, store: store)
        var io = rig.recorder.io
        let seen = rig.seen
        io.findLiveCodexHinted = { _, hints, done in seen.live.append(hints); done(.unjudged) }
        io.findCodexByProofHinted = { _, hints, done in seen.proof.append(hints); done(.missing) }
        controller.jumpIO = io
        return rig
    }

    @Test func aRowsJumpAndResumeClosedCarryTheStoresHints() throws {
        let r = rig()
        let row = try #require(r.store.sessions[older])
        r.controller.runJump(row) { _ in }
        r.controller.runResumeClosed(row) { _ in }
        #expect(r.seen.live.map(\.movedOn) == [[x.identity], [x.identity]])
    }

    @Test func aHistoryEntrysResumeCarriesTheStoresHints() {
        let r = rig()
        let entry = HistoryEntry(id: older, agent: "codex", cwd: "/work/app", title: "t", lastActive: at(1), origin: .cli)
        r.controller.runResume(entry) { _ in }
        #expect(r.seen.proof.map(\.movedOn) == [[x.identity]])
        // An entry used after the newer thread moved back: nothing to say.
        let later = HistoryEntry(id: older, agent: "codex", cwd: "/work/app", title: "t", lastActive: at(900), origin: .cli)
        r.controller.runResume(later) { _ in }
        #expect(r.seen.proof.last?.movedOn.isEmpty == true)
    }

    @Test func withNoNewerThreadTheHintsAreEmpty() throws {
        let r = rig(withNewer: false)
        r.controller.runJump(try #require(r.store.sessions[older])) { _ in }
        #expect(r.seen.live.map(\.movedOn) == [[]])
    }
}
