import Foundation
import Testing
@testable import Bellhop

@Suite struct TitleLookupResolveTests {
    private typealias F = TranscriptFixture

    private func transcript(_ lines: [String], name: String = "t.jsonl") -> String {
        F.write(F.text(lines), to: F.tempDir().appendingPathComponent(name)).path
    }

    private let noDB = URL(fileURLWithPath: "/nonexistent/bellhop/state_5.sqlite")

    @Test func claudeReadsTheLastAITitle() {
        let path = transcript([F.user("hi"), F.aiTitle("First"), F.assistant("x"), F.aiTitle("Second")])
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: path, db: noDB) == "Second")
    }

    @Test func claudeWithNothingToFindGivesNil() {
        let path = transcript([F.user("hi"), F.assistant("yo")])
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: path, db: noDB) == nil)
    }

    @Test func claudeNeedsAJSONLPath() {
        let dir = F.tempDir()
        let txt = F.write(F.text([F.aiTitle("Hidden")]), to: dir.appendingPathComponent("t.txt")).path
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: txt, db: noDB) == nil)
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: "", db: noDB) == nil)
    }

    @Test func claudeMissingFileOrNilPathGivesNil() {
        let missing = F.tempDir().appendingPathComponent("gone.jsonl").path
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: missing, db: noDB) == nil)
        #expect(TitleLookup.resolve(agent: "claude", id: "s1", transcriptPath: nil, db: noDB) == nil)
    }

    @Test func codexReadsOnlyTheThreadName() {
        let f = CodexFixture()
        f.thread("named", name: "Mine", title: "Generated")
        f.thread("titled", title: "Generated")
        f.thread("bare", first: "only a prompt")
        f.close()
        #expect(TitleLookup.resolve(agent: "codex", id: "named", transcriptPath: nil, db: f.db) == "Mine")
        #expect(TitleLookup.resolve(agent: "codex", id: "titled", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.resolve(agent: "codex", id: "bare", transcriptPath: nil, db: f.db) == nil)
    }

    @Test func codexGeneratedReadsTheTitleCodexWroteAndNothingElse() {
        let f = CodexFixture()
        f.thread("named", name: "Mine", title: "Generated")
        f.thread("titled", title: "Generated")
        f.thread("nameOnly", name: "Mine")
        f.thread("bare", first: "only a prompt")
        f.close()
        #expect(TitleLookup.generated(agent: "codex", id: "named", transcriptPath: nil, db: f.db) == "Generated")
        #expect(TitleLookup.generated(agent: "codex", id: "titled", transcriptPath: nil, db: f.db) == "Generated")
        #expect(TitleLookup.generated(agent: "codex", id: "nameOnly", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "codex", id: "bare", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "codex", id: "nope", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "codex", id: "", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "codex", id: "titled", transcriptPath: nil, db: noDB) == nil)
    }

    @Test func claudeAndUnknownAgentsHaveNoGeneratedTitle() {
        let path = transcript([F.aiTitle("From the transcript")])
        let f = CodexFixture()
        f.thread("t1", title: "Generated")
        f.close()
        #expect(TitleLookup.generated(agent: "claude", id: "t1", transcriptPath: path, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "gemini", id: "t1", transcriptPath: path, db: f.db) == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedGeneratedTitleIsNotATitleAndNeverBecomesTheName(form: RelayedForm) {
        let relayedTitle = form.message("please review the diff")
        let f = CodexFixture()
        f.thread("relayed", title: relayedTitle)
        f.thread("mixed", name: "Mine", title: "Fix this\n" + relayedTitle)
        f.close()
        #expect(TitleLookup.generated(agent: "codex", id: "relayed", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.resolve(agent: "codex", id: "relayed", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.generated(agent: "codex", id: "mixed", transcriptPath: nil, db: f.db) == "Fix this")
        #expect(TitleLookup.resolve(agent: "codex", id: "mixed", transcriptPath: nil, db: f.db) == "Mine")
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedElementLongerThanTheCutLeavesNoOpenTagInTheGeneratedTitle(form: RelayedForm) {
        let relayed = form.message(String(repeating: "peer words ", count: 80))
        #expect(relayed.count > 600, "longer than the 600 characters `clean` keeps")
        let f = CodexFixture()
        f.thread("long", title: "Fix the hover.\n" + relayed)
        f.close()
        #expect(TitleLookup.generated(agent: "codex", id: "long", transcriptPath: nil, db: f.db) == "Fix the hover.")
    }

    @Test func codexIgnoresTheTranscriptPath() {
        let f = CodexFixture()
        f.thread("t1", name: "From db")
        f.close()
        let path = transcript([F.aiTitle("From transcript")])
        #expect(TitleLookup.resolve(agent: "codex", id: "t1", transcriptPath: path, db: f.db) == "From db")
    }

    @Test func codexUnknownThreadEmptyIDOrMissingDatabaseGivesNil() {
        let f = CodexFixture()
        f.thread("t1", name: "Known")
        f.close()
        #expect(TitleLookup.resolve(agent: "codex", id: "nope", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.resolve(agent: "codex", id: "", transcriptPath: nil, db: f.db) == nil)
        #expect(TitleLookup.resolve(agent: "codex", id: "t1", transcriptPath: nil, db: noDB) == nil)
    }

    @Test func unknownAgentGivesNil() {
        let path = transcript([F.aiTitle("T")])
        #expect(TitleLookup.resolve(agent: "gemini", id: "s1", transcriptPath: path, db: noDB) == nil)
    }

    @Test func fitsTheStoresClosureSlot() {
        // App.swift assigns `TitleLookup.resolve` directly; this fails to compile if the shape drifts.
        let lookup: (String, String, String?) -> String? = TitleLookup.resolve
        let path = transcript([F.aiTitle("Via the slot")])
        #expect(lookup("claude", "s1", path) == "Via the slot")
        #expect(lookup("claude", "s1", nil) == nil)
        let generated: (String, String, String?) -> String? = TitleLookup.generated
        #expect(generated("claude", "s1", path) == nil)
    }
}
