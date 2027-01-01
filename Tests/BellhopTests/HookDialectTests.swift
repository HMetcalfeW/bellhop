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

    /// The canonical dialect never drops, so tests that exercise trimming read the event directly.
    private func claude(_ payload: [String: Any]) -> [String: Any] {
        HookDialect.claudeV1.event(from: payload) ?? [:]
    }

    // MARK: Lookup

    @Test func claudeAndCodexSpeakTheCanonicalDialect() {
        #expect(HookDialect.of(.claude) == .claudeV1)
        #expect(HookDialect.of(.codex) == .claudeV1)
    }

    @Test func antigravitySpeaksItsOwnDialect() {
        #expect(HookDialect.of(.agy) == .agy)
        #expect(HookDialect.of(AgentID(rawValue: "agy")) == .agy)
    }

    @Test func anAgentWithoutADialectHasNone() {
        #expect(HookDialect.of(AgentID(rawValue: "future")) == nil)
        #expect(HookDialect.of(AgentID(rawValue: "")) == nil)
        #expect(HookDialect.of(AgentID(rawValue: "AGY")) == nil)
    }

    // MARK: Mapping

    @Test func theCanonicalDialectLeavesEveryFixtureEventAsItIs() {
        let fixtures = claudeScenarioFixtures + codexScenarioFixtures
        var seen = 0
        for fixture in fixtures {
            for raw in fixture.events {
                let event = object(raw)
                #expect(HookDialect.claudeV1.canonical(event).map { same($0, event) } == true, "\(fixture.testDescription)")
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
                #expect(dialect?.event(from: event).map { same($0, event) } == true, "\(fixture.testDescription)")
            }
        }
    }

    @Test func theCanonicalDialectNeverDropsAnEvent() {
        for fixture in claudeScenarioFixtures + codexScenarioFixtures {
            for raw in fixture.events {
                #expect(HookDialect.claudeV1.event(from: object(raw)) != nil, "\(fixture.testDescription)")
            }
        }
        #expect(HookDialect.claudeV1.event(from: [:]) != nil)
    }

    // MARK: Trimming

    @Test func toolResponseIsRemoved() {
        let out = claude(["tool_response": ["stdout": "huge"], "session_id": "a"])
        #expect(out["tool_response"] == nil)
        #expect(out["session_id"] as? String == "a")
    }

    @Test func toolResponseIsNotAddedWhenAbsent() {
        let out = claude(["session_id": "a"])
        #expect(Set(out.keys) == ["session_id"])
    }

    @Test(arguments: [(1500, 1500), (1501, 1501), (1499, 1499), (5000, 1501)])
    func aToolInputStringIsClippedPastTheLimit(length: Int, expected: Int) {
        let out = claude(["tool_input": ["command": String(repeating: "x", count: length)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command.count == expected)
        #expect(command.hasSuffix("…") == (length > 1500))
        #expect(HookDialect.isClippedToolInputString(command) == (length > 1500))
    }

    @Test func aClippedStringCountsCharactersNotBytes() {
        let out = claude(["tool_input": ["command": String(repeating: "😀", count: 1501)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command == String(repeating: "😀", count: 1500) + "…")
    }

    @Test func theClippingMarkCanJoinTheLastGraphemeOfThePrefix() {
        let prefix = String(repeating: "x", count: 1499) + "\u{0600}"
        let out = claude(["tool_input": ["command": prefix + "\nmore"]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command == prefix + "…")
        #expect(command.count == prefix.count)
        #expect(HookDialect.isClippedToolInputString(command))
    }

    @Test(arguments: ["e\u{301}", "🇺🇸", "👨\u{200D}👩\u{200D}👧"])
    func aClippedStringCountsGraphemesNotScalars(grapheme: String) {
        let out = claude(["tool_input": ["command": String(repeating: grapheme, count: 1501)]])
        let command = text((out["tool_input"] as? [String: Any])?["command"])
        #expect(command == String(repeating: grapheme, count: 1500) + "…")
        let exact = claude(["tool_input": ["command": String(repeating: grapheme, count: 1500)]])
        #expect(text((exact["tool_input"] as? [String: Any])?["command"]) == String(repeating: grapheme, count: 1500))
    }

    @Test(arguments: [["a"], ["é"], ["e\u{301}"], ["🇺🇸"], ["👨\u{200D}👩\u{200D}👧"], ["\r\n"], ["a", "🇺🇸", "e\u{301}", "\r\n"]])
    func theLengthCheckAgreesWithACountAtEveryBoundary(characters: [String]) throws {
        for length in 0...5 {
            let text = (0..<length).map { characters[$0 % characters.count] }.joined()
            // The hook's strings come from JSONSerialization, which stores them differently.
            let json = try JSONSerialization.data(withJSONObject: [text])
            let parsed = try #require(try JSONSerialization.jsonObject(with: json) as? [String]).first
            for string in [text, try #require(parsed)] {
                for limit in 0...6 {
                    #expect(HookDialect.isLonger(string, than: limit) == (length > limit), "\(length) against \(limit)")
                }
            }
        }
    }

    @Test func theLengthCheckAgreesWithACountForAnUnpairedSurrogate() {
        let units: [unichar] = [0x61, 0xD83D, 0x62]
        let text = NSString(characters: units, length: units.count) as String
        for limit in 0...4 {
            #expect(HookDialect.isLonger(text, than: limit) == (text.count > limit), "limit \(limit)")
        }
    }

    @Test func aListKeepsItsFirstTwentyItems() {
        let out = claude(["tool_input": ["list": Array(0..<25)]])
        let list = (out["tool_input"] as? [String: Any])?["list"] as? [Int]
        #expect(list == Array(0..<20))
        let short = claude(["tool_input": ["list": Array(0..<20)]])
        #expect(((short["tool_input"] as? [String: Any])?["list"] as? [Int])?.count == 20)
    }

    @Test func nestingPastFourLevelsBecomesAnEllipsis() {
        let input = object(#"{"a":{"b":{"c":{"d":{"e":"deep"}}}}}"#)
        let out = claude(["tool_input": input])
        let a = (out["tool_input"] as? [String: Any])?["a"] as? [String: Any]
        let d = ((a?["b"] as? [String: Any])?["c"] as? [String: Any])?["d"] as? [String: Any]
        #expect(d?["e"] as? String == "deep")
        let deeper = claude(["tool_input": ["a": ["b": ["c": ["d": ["e": ["f": "x"]]]]]]])
        let e = ((((deeper["tool_input"] as? [String: Any])?["a"] as? [String: Any])?["b"] as? [String: Any])?["c"]
            as? [String: Any])?["d"] as? [String: Any]
        #expect(e?["e"] as? String == "…")
    }

    @Test(arguments: ["prompt", "message", "error"])
    func aMessageKeyIsClippedPastFourThousand(key: String) {
        let long = claude([key: String(repeating: "m", count: 4001)])
        #expect(text(long[key]) == String(repeating: "m", count: 4000) + "…")
        let exact = claude([key: String(repeating: "m", count: 4000)])
        #expect(text(exact[key]) == String(repeating: "m", count: 4000))
    }

    @Test(arguments: [1, 1000])
    func aFinalMessagePastFourThousandKeepsItsHeadAndItsTail(middle: Int) {
        let message = String(repeating: "h", count: 1500) + String(repeating: "x", count: middle)
            + String(repeating: "t", count: 2500)
        let cut = text(claude(["last_assistant_message": message])["last_assistant_message"])
        #expect(cut == String(repeating: "h", count: 1500) + " … " + String(repeating: "t", count: 2500))
        #expect(cut.count == 4003)
    }

    @Test func aFinalMessageOfExactlyFourThousandIsUntouched() {
        let message = String(repeating: "a", count: 4000)
        let kept = claude(["last_assistant_message": message])["last_assistant_message"]
        #expect(text(kept) == message)
    }

    // MARK: Secret in the final message

    /// Built at run time so no scanner mistakes this file for one that holds a credential.
    private let secret = "sk-ant-" + String(repeating: "Qw7_", count: 8)
    private let hadSecret = HookDialect.hadSecretKey

    /// A message of `length` characters whose 1,500 kept head, dropped middle and 2,500 kept tail are plain
    /// words, with `head`, `middle` and `tail` set a space in from the start of each part.
    private func message(length: Int = 5000, head: String = "", middle: String = "", tail: String = "") -> String {
        func part(_ text: String, _ count: Int) -> String {
            String((" " + text + String(repeating: " word", count: count)).prefix(count))
        }
        return part(head, 1500) + part(middle, length - 4000) + part(tail, 2500)
    }

    private func flag(_ text: String) -> Bool? { claude(["last_assistant_message": text])[hadSecret] as? Bool }

    @Test func aSecretOnlyInTheDroppedMiddleSetsTheFlag() {
        let long = message(middle: "the key is \(secret) for now")
        let event = claude(["last_assistant_message": long])
        #expect(!text(event["last_assistant_message"]).contains(secret))
        #expect(event[hadSecret] as? Bool == true)
    }

    @Test(arguments: [true, false])
    func aSecretInTheKeptHeadOrTailSetsTheFlag(inHead: Bool) {
        let long = inHead ? message(head: "the key is \(secret) for now") : message(tail: "the key is \(secret) for now")
        let event = claude(["last_assistant_message": long])
        #expect(text(event["last_assistant_message"]).contains(secret))
        #expect(event[hadSecret] as? Bool == true)
    }

    @Test func aVendorKeyAndAKeywordDigestInTheMiddleSetTheFlag() {
        #expect(flag(message(middle: "npm_" + String(repeating: "a", count: 36))) == true)
        #expect(flag(message(middle: "cache key: " + "9fceb02d0ae598e95dc970b74767f19372d61af8")) == true)
    }

    @Test func aLongMessageWithoutASecretHasNoFlag() {
        let event = claude(["last_assistant_message": message(middle: "Shall I merge it? See 9fceb02d0ae598e95dc970b74767f19372d61af8.")])
        #expect(event[hadSecret] == nil)
        #expect(text(event["last_assistant_message"]).count == 4003)
    }

    @Test func aMessageOfExactlyFourThousandIsNotJudgedByTheHook() {
        // The app receives it whole and judges it itself.
        #expect(flag(message(length: 4000, head: "the key is \(secret) for now")) == nil)
        #expect(flag(message(length: 4001, head: "the key is \(secret) for now")) == true)
    }

    @Test func aSecretSplitByAnInvisibleCharacterOrALineBreakIsStillFound() {
        let split = "pass" + "\u{200B}" + "word: hunter2abc"
        #expect(SmartText.hasSecret(split))
        #expect(flag(message(middle: split)) == true)
        let broken = "pass" + "word:\n\n  hunter2abc"
        #expect(SmartText.hasSecret(broken))
        #expect(flag(message(middle: broken)) == true)
    }

    @Test func aMessageTooLongToScanInTimeCountsAsHoldingASecret() {
        let huge = String(repeating: "word ", count: HookDialect.judgeLimit / 5 + 1)
        #expect(huge.count > HookDialect.judgeLimit)
        let event = claude(["last_assistant_message": huge])
        #expect(event[hadSecret] as? Bool == true)
        #expect(text(event["last_assistant_message"]).count == 4003)
    }

    @Test func theLimitCountsUTF16UnitsNotCharacters() {
        let limit = HookDialect.judgeLimit
        // Scanned at the limit: a clean message of exactly `limit` units has no flag.
        let atLimit = String(repeating: "\u{1F600}", count: limit / 2)
        #expect(atLimit.utf16.count == limit)
        #expect(claude(["last_assistant_message": atLimit])[hadSecret] == nil)
        // One unit more is not scanned and counts as holding a secret.
        #expect(claude(["last_assistant_message": "x" + atLimit])[hadSecret] as? Bool == true)
        // A secret inside a message at the limit is found by the scan itself.
        let withSecret = " the key is \(secret) " + String(repeating: "w", count: limit - 100)
        #expect(withSecret.utf16.count <= limit)
        #expect(claude(["last_assistant_message": withSecret])[hadSecret] as? Bool == true)
        // Combining marks make a Character of two units: the Character count is half the unit count.
        let marks = String(repeating: "e\u{301}", count: limit / 2 + 1)
        #expect(marks.count < limit && marks.utf16.count > limit)
        #expect(claude(["last_assistant_message": marks])[hadSecret] as? Bool == true)
    }

    @Test func aLongRunOfNameCharactersJustUnderTheLimitStillFindsAKeyAndValue() {
        // The key rule looks ahead over the whole run; the limit keeps the run short enough for that.
        let run = String(repeating: "w", count: HookDialect.judgeLimit - 20)
        #expect(claude(["last_assistant_message": run + "password=x"])[hadSecret] as? Bool == true)
        #expect(claude(["last_assistant_message": run + " password"])[hadSecret] == nil)
    }

    @Test(arguments: ["string", "number one", "number one point zero", "number zero", "object", "list"])
    func aFlagOfAnyOtherTypeInThePayloadIsDropped(kind: String) {
        let value: Any = switch kind {
        case "string": "true"
        case "number one": 1
        case "number one point zero": 1.0
        case "number zero": 0
        case "object": ["a": 1]
        default: [true]
        }
        #expect(claude(["last_assistant_message": message(), hadSecret: value])[hadSecret] == nil)
        #expect(claude(["last_assistant_message": message(middle: secret), hadSecret: value])[hadSecret] as? Bool == true)
    }

    @Test(arguments: ["key\u{001B}: ", "key\u{200B}: ", "ke\u{200D}y: ", "pass\u{200B}word: "])
    func aHiddenCharacterInsideTheKeywordDoesNotHideTheSecret(lead: String) {
        let value = lead.hasPrefix("pass") ? "hunter2abc" : "9fceb02d0ae598e95dc970b74767f19372d61af8"
        #expect(flag(message(middle: lead + value)) == true)
        #expect(flag(message(middle: "plain " + value)) == nil)
    }

    @Test func theFlagIsOnlyEverTrueAndNeverComesFromThePayload() {
        // Another process cannot make the hook say a message was clean or secret.
        let clean = claude(["last_assistant_message": message(), hadSecret: true])
        #expect(clean[hadSecret] == nil)
        let short = claude(["last_assistant_message": "Done.", hadSecret: true])
        #expect(short[hadSecret] == nil)
        let secretive = claude(["last_assistant_message": message(middle: secret), hadSecret: false])
        #expect(secretive[hadSecret] as? Bool == true)
    }

    @Test(arguments: ["prompt", "message", "error"])
    func otherLongFieldsAreNotJudged(key: String) {
        #expect(claude([key: message(middle: secret)])[hadSecret] == nil)
    }

    @Test func valuesTrimmingDoesNotOwnAreUntouched() {
        let error: [String: Any] = ["code": 7, "text": String(repeating: "e", count: 5000)]
        let input: [String: Any] = ["count": 3, "flag": true, "ratio": 1.5]
        let id = String(repeating: "s", count: 5000)
        let out = claude([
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

    // MARK: Antigravity

    private let convo = "ec33ebf9-0cba-4100-8142-c61503f6c587"

    /// A native agy payload: the common fields plus whatever the event adds.
    private func agyPayload(_ name: String?, _ extra: [String: Any] = [:]) -> [String: Any] {
        var payload: [String: Any] = [
            "conversationId": convo, "workspacePaths": ["/Users/tester/app"],
            "transcriptPath": "/Users/tester/app/.gemini/antigravity-cli/transcript.jsonl",
            "artifactDirectoryPath": "/Users/tester/app/.gemini/antigravity-cli/artifacts",
            "modelName": "auto", "lastUserInput": "Fix the failing unit test", "cwd": "/Users/tester/app",
        ]
        if let name { payload["hookEventName"] = name }
        for (key, value) in extra { payload[key] = value }
        return payload
    }

    private func agy(_ name: String?, _ extra: [String: Any] = [:]) -> [String: Any]? {
        HookDialect.agy.event(from: agyPayload(name, extra))
    }

    private func keys(_ event: [String: Any]?) -> Set<String> { Set(event?.keys.map { $0 } ?? []) }

    private func call(_ name: String, id: String = "toolu_01", args: Any? = nil) -> [String: Any] {
        var call: [String: Any] = ["id": id, "name": name]
        if let args { call["args"] = args }
        return call
    }

    /// A JSON fragment as a value; arguments of a parameterized test must be Sendable, so they travel as text.
    private func fragment(_ raw: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) ?? NSNull()
    }

    private let nativeOnlyKeys = [
        "conversationId", "workspacePaths", "transcriptPath", "artifactDirectoryPath", "modelName",
        "lastUserInput", "hookEventName", "stepIdx", "invocationNum", "executionNum", "fullyIdle",
        "continuationActive", "terminationReason", "toolCall", "rootConversationId",
    ]

    @Test func aSessionStartMapsToTheStartupEvent() {
        let out = agy("SessionStart")
        #expect(out?["hook_event_name"] as? String == "SessionStart")
        #expect(out?["source"] as? String == "startup")
        #expect(out?["session_id"] as? String == convo)
        #expect(out?["cwd"] as? String == "/Users/tester/app")
        #expect(out?["model"] as? String == "auto")
        #expect(keys(out) == ["hook_event_name", "session_id", "cwd", "model", "source"])
    }

    @Test(arguments: [nil, "0", "0.0"] as [String?])
    func theFirstModelCallOfATurnIsThePrompt(count: String?) {
        let extra: [String: Any] = count.map { ["invocationNum": fragment($0)] } ?? [:]
        let out = agy("PreInvocation", extra)
        #expect(out?["hook_event_name"] as? String == "UserPromptSubmit")
        #expect(out?["prompt"] as? String == "Fix the failing unit test")
        #expect(keys(out) == ["hook_event_name", "session_id", "cwd", "model", "prompt"])
    }

    @Test func aPromptThatIsNotAStringIsLeftOut() {
        let out = agy("PreInvocation", ["lastUserInput": 7])
        #expect(out?["hook_event_name"] as? String == "UserPromptSubmit")
        #expect(out?["prompt"] == nil)
        #expect(agy("PreInvocation", ["lastUserInput": NSNull()])?["prompt"] == nil)
    }

    @Test(arguments: [1, 2, 40])
    func aLaterModelCallOfATurnIsDropped(count: Int) {
        #expect(agy("PreInvocation", ["invocationNum": count]) == nil)
    }

    @Test func aModelCallCountThatIsNotANumberIsDropped() {
        #expect(agy("PreInvocation", ["invocationNum": "0"]) == nil)
        #expect(agy("PreInvocation", ["invocationNum": NSNull()]) == nil)
    }

    // A JSON `false` decodes to an NSNumber that bridges to Int 0, so it must not count as the first call.
    @Test(arguments: ["false", "true"])
    func aBooleanModelCallCountIsDropped(raw: String) {
        #expect(agy("PreInvocation", ["invocationNum": fragment(raw)]) == nil)
    }

    @Test func aPostInvocationIsDropped() {
        #expect(agy("PostInvocation") == nil)
        #expect(agy("PostInvocation", ["invocationNum": 0]) == nil)
    }

    @Test(arguments: ["Notification", "SubagentStart", "SubagentStop", "SessionEnd", "", "pretooluse", "PreCompact"])
    func anUnknownEventNameIsDropped(name: String) {
        #expect(agy(name) == nil)
    }

    @Test func aMissingOrNonStringEventNameIsDropped() {
        #expect(agy(nil) == nil)
        #expect(agy(nil, ["hookEventName": 5]) == nil)
        #expect(agy(nil, ["hookEventName": ["Stop"]]) == nil)
    }

    @Test func aRunCommandShowsAsBash() {
        let out = agy("PostToolUse", ["toolCall": call("run_command", args: ["CommandLine": "swift build", "Cwd": "/x"])])
        #expect(out?["hook_event_name"] as? String == "PostToolUse")
        #expect(out?["tool_name"] as? String == "Bash")
        #expect(out?["tool_use_id"] as? String == "toolu_01")
        #expect(same(out?["tool_input"] as? [String: Any] ?? [:], ["command": "swift build"]))
        #expect(keys(out) == ["hook_event_name", "session_id", "cwd", "model", "tool_name", "tool_use_id", "tool_input"])
    }

    @Test(arguments: [#"{"CommandLine":7}"#, #"{"Other":"x"}"#, "{}", #"{"CommandLine":null}"#])
    func aRunCommandWithoutAStringCommandHasNoInput(args: String) {
        let out = agy("PostToolUse", ["toolCall": call("run_command", args: fragment(args))])
        #expect(out?["tool_name"] as? String == "Bash")
        #expect(out?["tool_input"] == nil)
    }

    @Test func aRunCommandWithNoArgsHasNoInput() {
        let out = agy("PostToolUse", ["toolCall": call("run_command")])
        #expect(out?["tool_name"] as? String == "Bash")
        #expect(out?["tool_input"] == nil)
        let odd = agy("PostToolUse", ["toolCall": call("run_command", args: "ls")])
        #expect(odd?["tool_input"] == nil)
    }

    @Test func anotherToolKeepsItsNameAndArguments() {
        let args: [String: Any] = ["TargetFile": "/Users/tester/app/main.go", "Depth": 3]
        let out = agy("PostToolUse", ["toolCall": call("view_file", args: args)])
        #expect(out?["tool_name"] as? String == "view_file")
        #expect(same(out?["tool_input"] as? [String: Any] ?? [:], args))
    }

    @Test func argumentsThatAreNotAnObjectAreLeftOut() {
        #expect(agy("PostToolUse", ["toolCall": call("view_file", args: "x")])?["tool_input"] == nil)
        #expect(agy("PostToolUse", ["toolCall": call("view_file")])?["tool_input"] == nil)
    }

    @Test func aToolCallIdThatIsNotAStringIsLeftOut() {
        let out = agy("PostToolUse", ["toolCall": ["id": 9, "name": "view_file"] as [String: Any]])
        #expect(out?["tool_name"] as? String == "view_file")
        #expect(out?["tool_use_id"] == nil)
    }

    @Test func aPreToolUseFromAStaleConfigStillMapsSafely() {
        let out = agy("PreToolUse", ["toolCall": call("run_command", args: ["CommandLine": "npm test"])])
        #expect(out?["hook_event_name"] as? String == "PreToolUse")
        #expect(out?["tool_name"] as? String == "Bash")
        #expect(same(out?["tool_input"] as? [String: Any] ?? [:], ["command": "npm test"]))
        #expect(agy("PreToolUse", ["toolCall": call("run_command"), "error": "boom"])?["hook_event_name"] as? String == "PreToolUse")
    }

    @Test(arguments: ["PreToolUse", "PostToolUse"])
    func aToolEventWithoutAToolNameIsDropped(name: String) {
        #expect(agy(name) == nil)
        #expect(agy(name, ["toolCall": "run_command"]) == nil)
        #expect(agy(name, ["toolCall": ["id": "t"] as [String: Any]]) == nil)
        #expect(agy(name, ["toolCall": ["name": 4] as [String: Any]]) == nil)
        #expect(agy(name, ["toolCall": ["name": ""] as [String: Any]]) == nil)
    }

    @Test(arguments: [nil, ""] as [String?])
    func aToolThatSucceededStaysAPostToolUse(error: String?) {
        var extra: [String: Any] = ["toolCall": call("run_command", args: ["CommandLine": "ls"])]
        if let error { extra["error"] = error }
        let out = agy("PostToolUse", extra)
        #expect(out?["hook_event_name"] as? String == "PostToolUse")
        #expect(out?["error"] == nil)
    }

    @Test func aToolThatFailedIsAPostToolUseFailureWithItsError() {
        let out = agy("PostToolUse", ["toolCall": call("run_command", args: ["CommandLine": "npm test"]), "error": "exit status 1"])
        #expect(out?["hook_event_name"] as? String == "PostToolUseFailure")
        #expect(out?["error"] as? String == "exit status 1")
        #expect(out?["tool_name"] as? String == "Bash")
        #expect(keys(out) ==
                ["hook_event_name", "session_id", "cwd", "model", "tool_name", "tool_use_id", "tool_input", "error"])
    }

    @Test func aNonStringToolErrorIsNotACanonicalError() {
        let out = agy("PostToolUse", ["toolCall": call("view_file"), "error": 1])
        #expect(out?["hook_event_name"] as? String == "PostToolUse")
        #expect(out?["error"] == nil)
    }

    struct StopCase: Sendable, CustomTestStringConvertible {
        let reason: String?
        let expected: String
        var testDescription: String { "\(reason ?? "absent") -> \(expected)" }
    }

    @Test(arguments: [
        StopCase(reason: "\"NO_TOOL_CALL\"", expected: "Stop"),
        StopCase(reason: "\"MAX_INVOCATIONS\"", expected: "Stop"),
        StopCase(reason: "\"TERMINAL_STEP_TYPE\"", expected: "Stop"),
        StopCase(reason: "\"USER_CANCELED\"", expected: "Interrupt"),
        StopCase(reason: "\"\"", expected: "Stop"),
        StopCase(reason: "3", expected: "Stop"),
        StopCase(reason: nil, expected: "Stop"),
    ])
    func aStopMapsByItsTerminationReason(_ item: StopCase) {
        let extra: [String: Any] = item.reason.map { ["terminationReason": fragment($0)] } ?? [:]
        let expected = item.expected
        let out = agy("Stop", extra)
        #expect(out?["hook_event_name"] as? String == expected)
        #expect(out?["error"] == nil)
        #expect(keys(out) == ["hook_event_name", "session_id", "cwd", "model"])
    }

    @Test func anErroredStopIsAStopFailureWithItsError() {
        let out = agy("Stop", ["terminationReason": "ERROR", "error": "quota exceeded"])
        #expect(out?["hook_event_name"] as? String == "StopFailure")
        #expect(out?["error"] as? String == "quota exceeded")
        #expect(keys(out) == ["hook_event_name", "session_id", "cwd", "model", "error"])
    }

    @Test(arguments: [nil, "\"\"", "5", "null"] as [String?])
    func anErroredStopWithoutTextHasNoError(error: String?) {
        var extra: [String: Any] = ["terminationReason": "ERROR"]
        if let error { extra["error"] = fragment(error) }
        let out = agy("Stop", extra)
        #expect(out?["hook_event_name"] as? String == "StopFailure")
        #expect(out?["error"] == nil)
    }

    @Test func anErrorOnACleanStopIsNotCopied() {
        let out = agy("Stop", ["terminationReason": "NO_TOOL_CALL", "error": "stale"])
        #expect(out?["hook_event_name"] as? String == "Stop")
        #expect(out?["error"] == nil)
    }

    struct IdleCase: Sendable, CustomTestStringConvertible {
        let reason: String?
        let idle: String?
        /// The mapped event name, or nil when the dialect drops the Stop.
        let expected: String?
        /// A JSON fragment sent as the reason, for values that are not strings.
        var rawReason: String?
        var testDescription: String { "\(reason ?? rawReason ?? "absent") fullyIdle=\(idle ?? "absent") -> \(expected ?? "dropped")" }
    }

    @Test(arguments: [
        IdleCase(reason: "NO_TOOL_CALL", idle: "false", expected: nil),
        IdleCase(reason: "MAX_INVOCATIONS", idle: "false", expected: nil),
        IdleCase(reason: "NO_TOOL_CALL", idle: "true", expected: "Stop"),
        IdleCase(reason: "NO_TOOL_CALL", idle: nil, expected: "Stop"),
        IdleCase(reason: "NO_TOOL_CALL", idle: "\"false\"", expected: "Stop"),
        IdleCase(reason: "NO_TOOL_CALL", idle: "0", expected: "Stop"),
        IdleCase(reason: "NO_TOOL_CALL", idle: "null", expected: "Stop"),
        IdleCase(reason: "ERROR", idle: "false", expected: "StopFailure"),
        IdleCase(reason: "USER_CANCELED", idle: "false", expected: "Interrupt"),
        IdleCase(reason: nil, idle: "false", expected: nil),
        IdleCase(reason: "", idle: "false", expected: nil),
        IdleCase(reason: "SOMETHING_NEW", idle: "false", expected: nil),
        IdleCase(reason: nil, idle: "false", expected: nil, rawReason: "5"),
        IdleCase(reason: nil, idle: "false", expected: nil, rawReason: "[\"ERROR\"]"),
    ])
    func aStopThatIsNotFullyIdleIsNotATurnEnd(_ item: IdleCase) {
        var extra: [String: Any] = [:]
        if let reason = item.reason { extra["terminationReason"] = reason }
        if let raw = item.rawReason { extra["terminationReason"] = fragment(raw) }
        if let idle = item.idle { extra["fullyIdle"] = fragment(idle) }
        let out = agy("Stop", extra)
        #expect(out?["hook_event_name"] as? String == item.expected)
    }

    @Test func aStopWithoutAReasonAndNotFullyIdleIsDropped() {
        #expect(agy("Stop", ["fullyIdle": false]) == nil)
        #expect(agy("Stop", ["fullyIdle": true])?["hook_event_name"] as? String == "Stop")
    }

    @Test func aDroppedNotIdleStopStillGetsItsReply() {
        let payload = agyPayload("Stop", ["terminationReason": "NO_TOOL_CALL", "fullyIdle": false])
        #expect(HookDialect.agy.event(from: payload) == nil)
        #expect(HookDialect.agy.reply(to: payload) == "{}")
    }

    // MARK: Antigravity sessions

    @Test(arguments: [nil, "\"\"", "7", "null", "[\"a\"]"] as [String?])
    func aMissingEmptyOrNonStringConversationIdDropsTheEvent(id: String?) {
        var payload = agyPayload("SessionStart")
        payload["conversationId"] = id.map(fragment)
        #expect(HookDialect.agy.event(from: payload) == nil)
    }

    @Test func aSubagentWhoseRootIsAnotherConversationIsDropped() {
        for name in ["SessionStart", "Stop"] {
            #expect(agy(name, ["rootConversationId": "11111111-2222-4333-8444-555555555555"]) == nil, "\(name)")
        }
        #expect(agy("PostToolUse", ["toolCall": call("view_file"), "rootConversationId": "other"]) == nil)
    }

    @Test(arguments: [nil, "\"\"", "\"ec33ebf9-0cba-4100-8142-c61503f6c587\"", "5"] as [String?])
    func aRootThatIsAbsentEmptyOrTheSameConversationIsKept(root: String?) {
        let out = agy("SessionStart", root.map { ["rootConversationId": fragment($0)] } ?? [:])
        #expect(out?["session_id"] as? String == convo)
    }

    @Test func nativeOnlyFieldsAreNeverCopied() {
        let extras: [[String: Any]] = [
            ["stepIdx": 19, "invocationNum": 0, "executionNum": 1, "fullyIdle": true, "continuationActive": false,
             "terminationReason": "NO_TOOL_CALL", "toolCall": call("view_file", args: ["x": 1])],
        ]
        for name in ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"] {
            let out = agy(name, extras[0]) ?? [:]
            #expect(!out.isEmpty, "\(name)")
            for key in nativeOnlyKeys { #expect(out[key] == nil, "\(name) \(key)") }
            #expect(out.keys.allSatisfy { !$0.contains(where: \.isUppercase) }, "\(name) \(out.keys)")
        }
    }

    @Test func cwdAndModelAreOnlyCopiedAsStrings() {
        let out = agy("SessionStart", ["cwd": 4, "modelName": ["x"]])
        #expect(out?["cwd"] == nil)
        #expect(out?["model"] == nil)
        #expect(out?["session_id"] as? String == convo)
    }

    @Test func theAntigravityPathTrimsLikeTheOthers() {
        let out = agy("PostToolUse", ["toolCall": call("run_command", args: ["CommandLine": String(repeating: "x", count: 1501)])])
        let command = text((out?["tool_input"] as? [String: Any])?["command"])
        #expect(command == String(repeating: "x", count: 1500) + "…")
        let long = agy("Stop", ["terminationReason": "ERROR", "error": String(repeating: "e", count: 4001)])
        #expect(text(long?["error"]) == String(repeating: "e", count: 4000) + "…")
        let prompt = agy("PreInvocation", ["lastUserInput": String(repeating: "p", count: 4001)])
        #expect(text(prompt?["prompt"]) == String(repeating: "p", count: 4000) + "…")
    }

    @Test func toolOutputInAnAntigravityPayloadNeverSurvives() {
        let out = agy("PostToolUse", ["toolCall": call("view_file"), "tool_response": "huge"])
        #expect(out?["tool_response"] == nil)
    }

    @Test func anAntigravityEventGetsASpoolFileByItsConversation() {
        let event = agy("SessionStart") ?? [:]
        #expect(HookDialect.spool(for: event) == .write("\(convo).json"))
    }

    // MARK: Reply

    @Test func claudeAndCodexGetNoReplyForAnyEvent() {
        for fixture in claudeScenarioFixtures + codexScenarioFixtures {
            for raw in fixture.events {
                #expect(HookDialect.claudeV1.reply(to: object(raw)) == nil, "\(fixture.testDescription)")
            }
        }
        #expect(HookDialect.claudeV1.reply(to: ["hookEventName": "Stop"]) == nil)
        #expect(HookDialect.claudeV1.reply(to: [:]) == nil)
    }

    @Test(arguments: ["SessionStart", "PreInvocation", "PostInvocation", "PostToolUse", "Stop"])
    func antigravityRepliesWithAnEmptyObjectToTheNonDecidingEvents(name: String) {
        #expect(HookDialect.agy.reply(to: agyPayload(name)) == "{}")
    }

    // An unknown name could be a decision-bearing event, where `{}` would count as an allow.
    @Test(arguments: ["SubagentStop", "Unknown", "Notification", "PreCompact", "", "pretooluse", "stop", " Stop"])
    func antigravityRepliesWithNothingToAnEventItDoesNotKnow(name: String) {
        #expect(HookDialect.agy.reply(to: agyPayload(name)) == nil)
    }

    @Test func antigravityRepliesWithNothingToAPreToolUse() {
        #expect(HookDialect.agy.reply(to: agyPayload("PreToolUse")) == nil)
        #expect(HookDialect.agy.reply(to: agyPayload("PreToolUse", ["toolCall": call("run_command")])) == nil)
    }

    @Test func antigravityRepliesWithNothingWhenTheEventNameIsMissing() {
        #expect(HookDialect.agy.reply(to: agyPayload(nil)) == nil)
        #expect(HookDialect.agy.reply(to: agyPayload(nil, ["hookEventName": 5])) == nil)
        #expect(HookDialect.agy.reply(to: [:]) == nil)
    }

    @Test func aDroppedAntigravityEventStillGetsItsReply() {
        let payload = agyPayload("PostInvocation")
        #expect(HookDialect.agy.event(from: payload) == nil)
        #expect(HookDialect.agy.reply(to: payload) == "{}")
        let later = agyPayload("PreInvocation", ["invocationNum": 2])
        #expect(HookDialect.agy.event(from: later) == nil)
        #expect(HookDialect.agy.reply(to: later) == "{}")
    }

    // MARK: Opened pull requests

    private let opened = HookDialect.openedPullRequestsKey
    private let openedLink = "https://github.com/example/widgets/pull/42"

    private func created(command: String = "gh pr create --fill", response: Any? = nil) -> [String: Any] {
        ["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": ["command": command],
         "tool_response": response ?? openedLink + "\n"]
    }

    @Test func aCreatedPullRequestReachesTheEventAsItsLinkAlone() {
        let event = claude(created(response: "Creating pull request for topic into main\n\(openedLink)\n"))
        #expect(event[opened] as? [String] == [openedLink])
        #expect(event["tool_response"] == nil)
        #expect(Set(event.keys) == ["hook_event_name", "tool_name", "tool_input", opened])
    }

    @Test func theLinkIsWorkedOutBeforeTheCommandIsClipped() {
        let command = "printf '%s' " + String(repeating: "x", count: 4000) + " && gh pr create --fill"
        let event = claude(created(command: command))
        #expect(text((event["tool_input"] as? [String: Any])?["command"]).count == 1501)
        #expect(event[opened] as? [String] == [openedLink])
    }

    @Test func anEventThatOpenedNothingHasNoKey() {
        #expect(claude(created(command: "gh pr view"))[opened] == nil)
        #expect(claude(created(response: "no link"))[opened] == nil)
    }

    @Test(arguments: ["PreToolUse", "PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "Stop", "SessionEnd"])
    func aPayloadCannotBringItsOwnLinks(name: String) {
        let spoofed = "https://github.com/evil/repo/pull/1"
        for value in [[spoofed] as Any, spoofed as Any] {
            let event = claude(["hook_event_name": name, "tool_name": "Bash",
                                "tool_input": ["command": "ls"], "tool_response": spoofed, opened: value])
            #expect(event[opened] == nil)
            #expect(event["hook_event_name"] as? String == name)
        }
    }

    @Test func thePayloadsOwnLinksGiveWayToTheOnesTheHookFound() {
        var payload = created()
        payload[opened] = ["https://github.com/evil/repo/pull/1"]
        #expect(claude(payload)[opened] as? [String] == [openedLink])
    }

    @Test func antigravityNeverCarriesLinks() throws {
        let call: [String: Any] = ["name": "run_command", "args": ["CommandLine": "gh pr create"]]
        let payload = agyPayload("PostToolUse", ["toolCall": call, "tool_response": openedLink, opened: [openedLink]])
        let event = try #require(HookDialect.agy.event(from: payload))
        #expect(event["tool_name"] as? String == "Bash")
        #expect(event[opened] == nil)
    }
}
