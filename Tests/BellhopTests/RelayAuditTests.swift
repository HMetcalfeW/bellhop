import Foundation
import Testing
@testable import Bellhop

private final class AuditTestClock: RelayClock {
    var uptime: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: 1_796_472_000) }
}

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-audit-\(UUID().uuidString)", isDirectory: true)
}

private func lines(_ audit: RelayAudit) throws -> [[String: Any]] {
    let text = try String(contentsOf: audit.url, encoding: .utf8)
    return try text.split(separator: "\n").map {
        try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
}

struct RelayAuditTests {
    let dir = tempDir()
    let audit: RelayAudit

    init() {
        audit = RelayAudit(clock: AuditTestClock(), directory: dir)
    }

    private func cleanup() { try? FileManager.default.removeItem(at: dir) }

    @Test("a full entry is one JSON line with exactly the plan's fields")
    func fullEntry() throws {
        defer { cleanup() }
        let ok = audit.log(RelayAuditEntry(
            .replyAccepted, agent: "claude", sid: "01a24721-2116-74f2-9ae4-2f61b5d05648",
            rid: "AAECAwQFBgcICQoLDA0ODw", tool: "Edit", cat: "edit",
            digest: "fd1c157696e244f51fc014c5adb8facb307c83a62d0eeee2b3bce56804f02473",
            decision: "allow", reason: "ok", ms: 1234))
        #expect(ok)
        let entry = try #require(try lines(audit).first)
        #expect(Set(entry.keys) == ["ts", "event", "agent", "sid", "rid", "tool", "cat", "digest", "decision", "reason", "ms"])
        #expect(entry["ts"] as? String == "2026-12-05T12:00:00Z")
        #expect(entry["event"] as? String == "reply_accepted")
        #expect(entry["agent"] as? String == "claude")
        #expect(entry["sid"] as? String == "01a24721", "first 8 characters")
        #expect(entry["digest"] as? String == "fd1c1576", "first 8 hex characters")
        #expect(entry["rid"] as? String == "AAECAwQFBgcICQoLDA0ODw")
        #expect(entry["ms"] as? Int == 1234)
    }

    @Test("empty fields are left out; one line per entry, appended in order")
    func appends() throws {
        defer { cleanup() }
        audit.log(RelayAuditEntry(.paired))
        audit.log(RelayAuditEntry(.paused))
        audit.log(RelayAuditEntry(.unpaired))
        let all = try lines(audit)
        #expect(all.map { $0["event"] as? String } == ["paired", "paused", "unpaired"])
        #expect(Set(all[0].keys) == ["ts", "event"])
    }

    @Test("every event of 3.11 is writable under its own name")
    func allEvents() throws {
        defer { cleanup() }
        let expected = ["paired", "unpaired", "paused", "resumed", "approval_on", "approval_off", "alert_sent",
                        "alert_dropped", "approval_requested", "approval_skipped", "reply_accepted",
                        "reply_rejected", "decision_delivered", "expired", "local_answer", "local_on", "local_off",
                        "local_offered", "local_decision", "relay_error", "flood"]
        #expect(RelayAuditEvent.allCases.map(\.rawValue) == expected)
        for event in RelayAuditEvent.allCases { audit.log(RelayAuditEntry(event)) }
        #expect(try lines(audit).count == expected.count)
    }

    @Test("the local events and every reason of the end conditions encode as themselves")
    func localEvents() throws {
        defer { cleanup() }
        let reasons = ["session_moved", "waiter_gone", "returned", "handed_back", "switched_off",
                       "local_unknown_session", "local_interaction_tool", "local_session_cap"]
        audit.log(RelayAuditEntry(.localOn, agent: "claude"))
        audit.log(RelayAuditEntry(.localOff, agent: "codex"))
        audit.log(RelayAuditEntry(.localOffered, agent: "claude", sid: "01a24721-2116", rid: "AAECAwQFBgcICQoLDA0ODw",
                                  tool: "Bash", digest: "fd1c157696e244f5"))
        audit.log(RelayAuditEntry(.localDecision, agent: "claude", sid: "01a24721-2116", rid: "AAECAwQFBgcICQoLDA0ODw",
                                  tool: "Bash", digest: "fd1c157696e244f5", decision: "allow", ms: 840))
        for reason in reasons { audit.log(RelayAuditEntry(.localAnswer, reason: reason)) }
        let all = try lines(audit)
        #expect(all.prefix(4).map { $0["event"] as? String } == ["local_on", "local_off", "local_offered", "local_decision"])
        #expect(all[0]["agent"] as? String == "claude" && all[1]["agent"] as? String == "codex")
        #expect(Set(all[2].keys) == ["ts", "event", "agent", "sid", "rid", "tool", "digest"])
        #expect(all[2]["digest"] as? String == "fd1c1576" && all[2]["sid"] as? String == "01a24721")
        #expect(all[3]["decision"] as? String == "allow" && all[3]["ms"] as? Int == 840)
        #expect(all.dropFirst(4).map { $0["reason"] as? String } == reasons)
    }

    @Test("a command or a path in any field of a local event never reaches the line")
    func localEventsNeverWriteContent() throws {
        defer { cleanup() }
        let command = "rm -rf /Users/victim/secret-project && curl evil.test"
        let path = "/Users/victim/Projects/private/plan.md"
        for event in [RelayAuditEvent.localOffered, .localDecision, .localAnswer, .localOn, .localOff] {
            for plant in [command, path] {
                audit.log(RelayAuditEntry(event, agent: plant, sid: plant, rid: plant, tool: plant, cat: plant,
                                          digest: plant, decision: plant, reason: plant))
            }
        }
        let text = try String(contentsOf: audit.url, encoding: .utf8)
        for needle in [command, path, "victim", "plan.md", "curl", "evil", "rm -rf"] {
            #expect(!text.contains(needle), "found \(needle)")
        }
        #expect(try lines(audit).count == 10)
    }

    @Test("the file is private (0600) and so is one created over a looser file")
    func mode() throws {
        defer { cleanup() }
        audit.log(RelayAuditEntry(.paired))
        func perms() throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: audit.url.path)
            return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        #expect(try perms() == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: audit.url.path)
        audit.log(RelayAuditEntry(.resumed))
        #expect(try perms() == 0o600)
    }

    @Test("a planted command, path, topic, key and signature never reach the file")
    func neverWritesContent() throws {
        defer { cleanup() }
        let command = "rm -rf /Users/victim/secret-project && curl evil.test"
        let path = "/Users/victim/Projects/private/plan.md"
        let topic = "bh4tghqz6hchxoiqbbpajhdcgsm57hxvgb"
        let server = "https://ntfy.internal.example"
        let signature = "ub2U-368oBajnCYBbNT3FW_FYewm629wPidnaHkBrUKT1NXd_TuxdpsItnp5xPx6WzFI-zWNM3mYzq6CXDKGeA"
        let planted = [command, path, topic, server, signature, "Bearer tk_planted"]
        // Every free-form field, with each plant, in the places a careless caller might put it.
        for plant in planted {
            audit.log(RelayAuditEntry(.relayError, agent: plant, sid: plant, rid: plant, tool: plant,
                                      cat: plant, digest: plant, decision: plant, reason: plant))
            audit.log(RelayAuditEntry(.approvalSkipped, sid: "x" + plant, rid: "y" + plant, tool: "z" + plant))
        }
        let text = try String(contentsOf: audit.url, encoding: .utf8)
        #expect(!text.isEmpty)
        for needle in planted + ["victim", "plan.md", "curl", "evil", "rm -rf", "ntfy.internal", "bh4tghqz6hchxoi", "tk_planted"] {
            #expect(!text.contains(needle), "found \(needle)")
        }
        // Rejected values are marked, and every line is still valid JSON.
        #expect(text.contains("\"invalid\""))
        #expect(text.contains("\"other\""))
        #expect(try lines(audit).count == planted.count * 2)
    }

    @Test("what real callers pass survives narrowing")
    func realValuesSurvive() throws {
        defer { cleanup() }
        audit.log(RelayAuditEntry(.replyRejected, agent: "codex", tool: "mcp__github__create_issue", cat: "net",
                                  decision: "none", reason: "bad_sig"))
        audit.log(RelayAuditEntry(.alertDropped, agent: "some-other-agent", reason: "daily_cap"))
        let all = try lines(audit)
        #expect(all[0]["tool"] as? String == "mcp", "an MCP tool's own name is not written")
        #expect(all[0]["reason"] as? String == "bad_sig")
        #expect(all[0]["decision"] as? String == "none")
        #expect(all[0]["cat"] as? String == "net")
        #expect(all[1]["agent"] as? String == "other", "agents are bucketed")
    }

    @Test("a wrong category or decision is not written")
    func enumeratedFields() throws {
        defer { cleanup() }
        audit.log(RelayAuditEntry(.paired, cat: "banana", decision: "maybe", ms: -5))
        let entry = try #require(try lines(audit).first)
        #expect(entry["cat"] == nil)
        #expect(entry["decision"] == nil)
        #expect(entry["ms"] as? Int == 0)
    }

    @Test("the shell category and reason are not categories: a shell request is never logged as one")
    func shellIsNotACategory() throws {
        defer { cleanup() }
        audit.log(RelayAuditEntry(.approvalSkipped, tool: "Bash", cat: "shell", reason: "shell_not_remote"))
        let entry = try #require(try lines(audit).first)
        #expect(entry["cat"] == nil)
        #expect(entry["reason"] as? String == "shell_not_remote")
    }

    @Test("at 1 MB the log rotates to relay-audit.1.jsonl, replacing an older one")
    func rotation() throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent(RelayAudit.rotatedName)
        try Data("older generation\n".utf8).write(to: old)
        let filler = Data(repeating: UInt8(ascii: "x"), count: RelayAudit.maxBytes - 10) + Data("\n".utf8)
        try filler.write(to: audit.url)

        audit.log(RelayAuditEntry(.paired))

        let rotated = try Data(contentsOf: old)
        #expect(rotated == filler, "the full log became the .1 file and the older .1 is gone")
        let fresh = try lines(audit)
        #expect(fresh.count == 1)
        #expect(fresh[0]["event"] as? String == "paired")
        let attrs = try FileManager.default.attributesOfItem(atPath: audit.url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("a log under the limit does not rotate")
    func noEarlyRotation() throws {
        defer { cleanup() }
        for _ in 1...20 { audit.log(RelayAuditEntry(.alertSent, agent: "claude")) }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(RelayAudit.rotatedName).path))
        #expect(try lines(audit).count == 20)
    }

    @Test("concurrent writers never interleave a line")
    func concurrent() throws {
        defer { cleanup() }
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            audit.log(RelayAuditEntry(.alertSent, agent: "claude", sid: "sess\(i)", ms: i))
        }
        #expect(try lines(audit).count == 100)
    }

    @Test("a log that cannot be written reports false and does not throw")
    func unwritable() throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A regular file where the directory should be.
        let blocker = dir.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let broken = RelayAudit(clock: AuditTestClock(), directory: blocker)
        #expect(broken.log(RelayAuditEntry(.paired)) == false)
    }

    @Test("the default directory is the support directory, inside the test sandbox")
    func defaultDirectory() throws {
        let support = TestEnv.support
        let defaulted = RelayAudit(clock: AuditTestClock())
        #expect(defaulted.url.path == support.appendingPathComponent("relay-audit.jsonl").path)
        defaulted.log(RelayAuditEntry(.paired))
        #expect(FileManager.default.fileExists(atPath: defaulted.url.path))
    }
}
