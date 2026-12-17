import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

@Suite struct HookDialectTests {
    private func object(_ raw: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
    }

    private func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        NSDictionary(dictionary: a).isEqual(to: b)
    }

    private func text(_ value: Any?) -> String { value as? String ?? "" }

    // MARK: Lookup

    @Test func claudeAndCodexSpeakTheCanonicalDialect() {
        #expect(HookDialect.of(.claude) == .claudeV1)
        #expect(HookDialect.of(.codex) == .claudeV1)
    }

    @Test func anAgentWithoutADialectHasNone() {
        #expect(HookDialect.of(AgentID(rawValue: "agy")) == nil)
        #expect(HookDialect.of(AgentID(rawValue: "")) == nil)
    }

    // MARK: Mapping

    @Test func theCanonicalDialectLeavesEveryFixtureEventAsItIs() {
        let fixtures = claudeScenarioFixtures + codexScenarioFixtures
        var seen = 0
        for fixture in fixtures {
            for raw in fixture.events {
                let event = object(raw)
                #expect(same(HookDialect.claudeV1.canonical(event), event), "\(fixture.testDescription)")
                seen += 1
            }
        }
        #expect(seen > 0)
    }

    @Test func fixtureEventsComeOutOfTheDialectUnchanged() {
        for fixture in claudeScenarioFixtures + codexScenarioFixtures {
            let dialect = HookDialect.of(fixture.agent)
            for raw in fixture.events {
                let event = object(raw)
                #expect(dialect.map { same($0.event(from: event), event) } == true, "\(fixture.testDescription)")
            }
        }
    }

    // MARK: Trimming

    @Test func toolResponseIsRemoved() {
        let out = HookDialect.claudeV1.event(from: ["tool_response": ["stdout": "huge"], "session_id": "a"])
        #expect(out["tool_response"] == nil)
        #expect(out["session_id"] as? String == "a")
    }

    @Test func toolResponseIsNotAddedWhenAbsent() {
        let out = HookDialect.claudeV1.event(from: ["session_id": "a"])
        #expect(Set(out.keys) == ["session_id"])
    }

    @Test(arguments: [(1500, 1500), (1501, 1501), (1499, 1499), (5000, 1501)])
    func aToolInputStringIsClippedPastTheLimit(length: Int, expected: Int) {
        let out = HookDialect.claudeV1.event(from: ["tool_input": ["command": String(repeating: "x", count: length)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command.count == expected)
        #expect(command.hasSuffix("…") == (length > 1500))
    }

    @Test func aClippedStringCountsCharactersNotBytes() {
        let out = HookDialect.claudeV1.event(from: ["tool_input": ["command": String(repeating: "😀", count: 1501)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command == String(repeating: "😀", count: 1500) + "…")
    }

    @Test(arguments: ["e\u{301}", "🇺🇸", "👨\u{200D}👩\u{200D}👧"])
    func aClippedStringCountsGraphemesNotScalars(grapheme: String) {
        let out = HookDialect.claudeV1.event(from: ["tool_input": ["command": String(repeating: grapheme, count: 1501)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command == String(repeating: grapheme, count: 1500) + "…")
        let exact = HookDialect.claudeV1.event(from: ["tool_input": ["command": String(repeating: grapheme, count: 1500)]])
        #expect(text((exact["tool_input"] as? [String: Any])?["command"]) == String(repeating: grapheme, count: 1500))
    }

    @Test func aListKeepsItsFirstTwentyItems() {
        let out = HookDialect.claudeV1.event(from: ["tool_input": ["list": Array(0..<25)]])
        let list = (out["tool_input"] as? [String: Any])?["list"] as? [Int]
        #expect(list == Array(0..<20))
        let short = HookDialect.claudeV1.event(from: ["tool_input": ["list": Array(0..<20)]])
        #expect(((short["tool_input"] as? [String: Any])?["list"] as? [Int])?.count == 20)
    }

    @Test func nestingPastFourLevelsBecomesAnEllipsis() {
        let input = object(#"{"a":{"b":{"c":{"d":{"e":"deep"}}}}}"#)
        let out = HookDialect.claudeV1.event(from: ["tool_input": input])
        let a = (out["tool_input"] as? [String: Any])?["a"] as? [String: Any]
        let d = ((a?["b"] as? [String: Any])?["c"] as? [String: Any])?["d"] as? [String: Any]
        #expect(d?["e"] as? String == "deep")
        let deeper = HookDialect.claudeV1.event(from: ["tool_input": ["a": ["b": ["c": ["d": ["e": ["f": "x"]]]]]]])
        let e = ((((deeper["tool_input"] as? [String: Any])?["a"] as? [String: Any])?["b"] as? [String: Any])?["c"]
            as? [String: Any])?["d"] as? [String: Any]
        #expect(e?["e"] as? String == "…")
    }

    @Test(arguments: ["prompt", "message", "error"])
    func aMessageKeyIsClippedPastFourThousand(key: String) {
        let long = HookDialect.claudeV1.event(from: [key: String(repeating: "m", count: 4001)])
        #expect(text(long[key]) == String(repeating: "m", count: 4000) + "…")
        let exact = HookDialect.claudeV1.event(from: [key: String(repeating: "m", count: 4000)])
        #expect(text(exact[key]) == String(repeating: "m", count: 4000))
    }

    @Test(arguments: [1, 1000])
    func aFinalMessagePastFourThousandKeepsItsHeadAndItsTail(middle: Int) {
        let message = String(repeating: "h", count: 1500) + String(repeating: "x", count: middle)
            + String(repeating: "t", count: 2500)
        let cut = text(HookDialect.claudeV1.event(from: ["last_assistant_message": message])["last_assistant_message"])
        #expect(cut == String(repeating: "h", count: 1500) + " … " + String(repeating: "t", count: 2500))
        #expect(cut.count == 4003)
    }

    @Test func aFinalMessageOfExactlyFourThousandIsUntouched() {
        let message = String(repeating: "a", count: 4000)
        let kept = HookDialect.claudeV1.event(from: ["last_assistant_message": message])["last_assistant_message"]
        #expect(text(kept) == message)
    }

    @Test func valuesTrimmingDoesNotOwnAreUntouched() {
        let error: [String: Any] = ["code": 7, "text": String(repeating: "e", count: 5000)]
        let input: [String: Any] = ["count": 3, "flag": true, "ratio": 1.5]
        let id = String(repeating: "s", count: 5000)
        let out = HookDialect.claudeV1.event(from: [
            "error": error, "tool_input": input, "session_id": id, "unknown": String(repeating: "u", count: 5000),
        ])
        #expect(same(out["error"] as? [String: Any] ?? [:], error))
        #expect(same(out["tool_input"] as? [String: Any] ?? [:], input))
        #expect(text(out["session_id"]).count == 5000)
        #expect(text(out["unknown"]).count == 5000)
    }

    // MARK: Spool

    @Test func aSafeSessionWritesItsFile() {
        let event: [String: Any] = ["session_id": "sess-1", "hook_event_name": "Stop"]
        #expect(HookDialect.spool(for: event) == .write("sess-1.json"))
        #expect(HookDialect.spool(for: ["session_id": "a_B-9"]) == .write("a_B-9.json"))
    }

    @Test func sessionEndRemovesItsFile() {
        #expect(HookDialect.spool(for: ["session_id": "sess-1", "hook_event_name": "SessionEnd"]) == .remove("sess-1.json"))
    }

    @Test func aUnicodeLetterIdIsStillAccepted() {
        #expect(HookDialect.spool(for: ["session_id": "ключ-é", "hook_event_name": "Stop"]) == .write("ключ-é.json"))
    }

    @Test(arguments: ["Stop", "SessionEnd"])
    func anUnsafeOrMissingIdHasNoFile(name: String) {
        let ids: [Any] = ["", 7, "../evil", "a/b", "a.b", "a b", "a\nb"]
        for id in ids {
            #expect(HookDialect.spool(for: ["session_id": id, "hook_event_name": name]) == .skip, "\(id)")
        }
        #expect(HookDialect.spool(for: ["hook_event_name": name]) == .skip)
    }
}
