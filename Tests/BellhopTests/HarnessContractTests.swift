import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum, and
// importing it would make `Harness` ambiguous with BellhopSupport's.

private func decodeValue(_ json: String) -> HarnessValue? {
    try? JSONDecoder().decode(HarnessValue.self, from: Data(json.utf8))
}

private func encoded<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

/// The contract's text as an object tree, serialised with sorted keys so that two documents with the
/// same members compare equal and `1` never equals `true`.
private func canonical(_ json: Data) throws -> String {
    let object = try JSONSerialization.jsonObject(with: json)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func canonical(_ json: String) throws -> String { try canonical(Data(json.utf8)) }

private func roundTripped<T: Codable>(_ json: String, as type: T.Type) throws -> String {
    let value = try JSONDecoder().decode(T.self, from: Data(json.utf8))
    return try canonical(JSONEncoder().encode(value))
}

@Suite struct HarnessContractValueTests {
    @Test(arguments: [
        (HarnessValue.string("x"), #"{"string":"x"}"#),
        (HarnessValue.string(""), #"{"string":""}"#),
        (HarnessValue.int(3), #"{"int":3}"#),
        (HarnessValue.int(-1), #"{"int":-1}"#),
        (HarnessValue.bool(true), #"{"bool":true}"#),
        (HarnessValue.bool(false), #"{"bool":false}"#),
        (HarnessValue.list(["a", "b"]), #"{"list":["a","b"]}"#),
        (HarnessValue.list([]), #"{"list":[]}"#),
        (HarnessValue.count(3), #"{"count":3}"#),
        (HarnessValue.present, #"{"present":true}"#),
    ]) func everyCaseEncodesExactlyAsTheContractSaysAndDecodesBack(value: HarnessValue, json: String) throws {
        #expect(try encoded(value) == json)
        #expect(decodeValue(json) == value)
    }

    @Test(arguments: [
        #"{"int":true}"#, #"{"bool":1}"#, #"{"bool":"true"}"#, #"{"int":"3"}"#, #"{"int":1.5}"#,
        #"{"string":3}"#, #"{"string":null}"#, #"{"list":[1]}"#, #"{"list":"a"}"#, #"{"count":"1"}"#,
        #"{"present":false}"#, #"{"present":1}"#,
        // two members, an unknown member, none, and the wrong shape altogether
        #"{"int":1,"bool":true}"#, #"{"string":"a","string2":"b"}"#, #"{"float":1}"#, #"{"String":"x"}"#,
        #"{}"#, #"[]"#, #""x""#, #"3"#, #"true"#, #"null"#,
    ]) func aMalformedValueFailsToDecode(json: String) {
        #expect(decodeValue(json) == nil, "\(json)")
    }

    @Test func rawStringTypesAreTheirRawStrings() throws {
        #expect(try encoded([Harness.claude, .codex]) == #"["claude","codex"]"#)
        #expect(try encoded([HarnessLayer.user, .project, .local, .environment, .managed, .flags])
            == #"["user","project","local","environment","managed","flags"]"#)
        #expect(try encoded([HarnessRefusal.badCwd, .ruleNotInUserFile]) == #"["badCwd","ruleNotInUserFile"]"#)
        #expect(try JSONDecoder().decode([Harness].self, from: Data(#"["codex"]"#.utf8)) == [.codex])
        #expect(throws: (any Error).self) { try JSONDecoder().decode([Harness].self, from: Data(#"["gemini"]"#.utf8)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode([HarnessLayer].self, from: Data(#"["profile"]"#.utf8)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode([HarnessRefusal].self, from: Data(#"["nope"]"#.utf8)) }
        for refusal in [HarnessRefusal.malformed, .badCwd, .unknownSetting, .notWritable, .badOperation, .badInstance,
                        .staleOption, .locked, .requirement, .forbidden, .ruleSyntax, .ruleTooBroad, .ruleNotInUserFile] {
            #expect(HarnessRefusal(rawValue: refusal.rawValue) == refusal)
        }
    }
}

@Suite struct HarnessContractSnapshotTests {
    /// The contract's example, member for member.
    static let example = """
    {"v":1,"harness":"codex","version":"sha256:9f2c…","cwd":"/Users/you/work/site",
     "files":[{"layer":"project","path":"/Users/you/work/site/.codex/config.toml","state":"ok"},
              {"layer":"user","path":"/Users/you/.codex/config.toml","state":"ok"}],
     "readings":[{"id":"codex.model","value":{"string":"gpt-6.2-sol"},"origin":"project",
                  "layers":[{"layer":"project","value":{"string":"gpt-6.2-sol"},"ignored":false},
                            {"layer":"user","value":{"string":"gpt-6.2-astra"},"ignored":false}],"locked":false}],
     "models":[{"id":"gpt-6.2-sol","name":"GPT-6.2-Sol","efforts":["low","medium","high"],
                "defaultEffort":"medium","tiers":[{"id":"fast","name":"Fast"}],"isDefault":true}],
     "profiles":[{"id":":workspace","allowed":true}],
     "requirements":{"allowedWebSearchModes":["disabled","cached"],"allowedPermissionProfiles":{":workspace":true}},
     "blind":[]}
    """

    @Test func theExampleDecodesAndReEncodesToTheSameMembers() throws {
        let snapshot = try #require(HarnessSnapshot.decode(Self.example, expecting: .codex))
        #expect(snapshot.version == "sha256:9f2c…")
        #expect(snapshot.cwd == "/Users/you/work/site")
        #expect(snapshot.files.map(\.layer) == [.project, .user])
        #expect(snapshot.readings.first?.value == .string("gpt-6.2-sol"))
        #expect(snapshot.readings.first?.origin == .project)
        #expect(snapshot.readings.first?.layers.map(\.layer) == [.project, .user])
        #expect(snapshot.models.first?.tiers == [HarnessOptionName(id: "fast", name: "Fast")])
        #expect(snapshot.models.first?.isDefault == true)
        #expect(snapshot.profiles == [HarnessProfile(id: ":workspace", allowed: true)])
        #expect(snapshot.requirements?.allowedWebSearchModes == ["disabled", "cached"])
        #expect(snapshot.requirements?.allowedPermissionProfiles == [":workspace": true])
        #expect(snapshot.requirements?.allowedApprovalPolicies == nil)
        #expect(try roundTripped(Self.example, as: HarnessSnapshot.self) == canonical(Self.example))
    }

    @Test func nilOptionalsAreOmittedAndAnEmptyListIsNot() throws {
        let bare = HarnessSnapshot(harness: .claude)
        let json = try encoded(bare)
        for absent in ["cwd", "requirements"] { #expect(!json.contains(absent), "\(absent) in \(json)") }
        #expect(try canonical(json) == canonical(#"{"v":1,"harness":"claude","version":"","files":[],"readings":[],"models":[],"profiles":[],"blind":[]}"#))

        let reading = try encoded(HarnessReading(id: "claude.model"))
        for absent in ["instance", "value", "origin", "originDetail"] { #expect(!reading.contains(absent), "\(absent)") }
        #expect(try canonical(reading) == canonical(#"{"id":"claude.model","layers":[],"locked":false}"#))

        let layer = try encoded(HarnessLayerValue(layer: .user, value: .present))
        #expect(!layer.contains("detail"))
        #expect(try encoded(HarnessProfile(id: ":workspace", allowed: true)) == #"{"allowed":true,"id":":workspace"}"#)

        let narrow = HarnessRequirements(allowedApprovalPolicies: [])
        #expect(try encoded(narrow) == #"{"allowedApprovalPolicies":[]}"#)
        let decoded = try JSONDecoder().decode(HarnessRequirements.self, from: Data(#"{"allowedApprovalPolicies":[]}"#.utf8))
        #expect(decoded.allowedApprovalPolicies == [])
        #expect(decoded.allowedWebSearchModes == nil)
        #expect(decoded.allowedSandboxModes == nil)
        #expect(decoded.allowedPermissionProfiles == nil)
    }

    /// A snapshot from before the field existed decodes, and its readings say nothing about the user's file.
    @Test func aReadingWithoutInUserFileDecodesAsUnknown() throws {
        let old = #"{"v":1,"harness":"codex","version":"","files":[],"readings":[{"id":"codex.mcp","instance":"a","layers":[],"locked":false}],"models":[],"profiles":[],"blind":[]}"#
        let snapshot = try #require(HarnessSnapshot.decode(old, expecting: .codex))
        #expect(snapshot.readings.first?.inUserFile == nil)
        let reading = try encoded(HarnessReading(id: "codex.mcp", instance: "a"))
        #expect(!reading.contains("inUserFile"))
        for held in [true, false] {
            let text = try encoded(HarnessReading(id: "codex.mcp", instance: "a", inUserFile: held))
            #expect(text.contains(#""inUserFile":\#(held)"#))
            let back = try JSONDecoder().decode(HarnessReading.self, from: Data(text.utf8))
            #expect(back.inUserFile == held)
        }
    }

    @Test func aFullSnapshotSurvivesARoundTrip() throws {
        let snapshot = HarnessSnapshot(
            harness: .claude, version: "sha256:ab", cwd: "/Users/you/site",
            files: [HarnessFile(layer: .local, path: "/Users/you/site/.claude/settings.local.json", state: "missing")],
            readings: [HarnessReading(id: "claude.effort", instance: "claude-opus-5-5", value: .string("high"),
                                      origin: .environment, originDetail: "CLAUDE_CODE_EFFORT_LEVEL",
                                      layers: [HarnessLayerValue(layer: .project, detail: "d", value: .int(2), ignored: true)],
                                      locked: true, inUserFile: false)],
            models: [HarnessModel(id: "m", name: "M", efforts: ["low"], defaultEffort: "low",
                                  tiers: [HarnessOptionName(id: "t", name: "T")], isDefault: true)],
            profiles: [HarnessProfile(id: "p", note: "n", allowed: false)],
            requirements: HarnessRequirements(allowedApprovalPolicies: ["on-request", "granular"],
                                              allowedSandboxModes: ["read-only"], allowedWebSearchModes: [],
                                              allowedPermissionProfiles: ["p": false]),
            blind: ["managed", "shellEnvironment", "settingsFlag"])
        let data = try JSONEncoder().encode(snapshot)
        #expect(HarnessSnapshot.decode(data, expecting: .claude) == snapshot)
    }

    @Test func theAppRefusesWhatItDidNotAskFor() throws {
        let good = Self.example
        #expect(HarnessSnapshot.decode(good, expecting: .codex) != nil)
        #expect(HarnessSnapshot.decode(good, expecting: .claude) == nil, "a wrong harness")
        #expect(HarnessSnapshot.decode(good.replacingOccurrences(of: #""v":1"#, with: #""v":2"#), expecting: .codex) == nil)
        #expect(HarnessSnapshot.decode(good.replacingOccurrences(of: #""v":1,"#, with: ""), expecting: .codex) == nil)
        #expect(HarnessSnapshot.decode(good.replacingOccurrences(of: #""harness":"codex""#, with: #""harness":"gemini""#),
                                       expecting: .codex) == nil)
        for junk in ["", "not json", "[]", "{}", "null", "{\"v\":1}", "\u{0}"] {
            #expect(HarnessSnapshot.decode(junk, expecting: .codex) == nil, "\(junk)")
        }
    }

    @Test func aTwoMegabyteBodyDecodesToNilEvenWhenItIsOtherwiseValid() throws {
        let big = String(repeating: "a", count: 2 * 1_048_576)
        let json = try encoded(HarnessSnapshot(harness: .claude, version: big))
        #expect(json.utf8.count > HarnessContract.maxSnapshotBytes)
        #expect(HarnessSnapshot.decode(json, expecting: .claude) == nil)
        #expect(HarnessSnapshot.decode(Data(json.utf8), expecting: .claude) == nil)
        let small = try encoded(HarnessSnapshot(harness: .claude, version: String(repeating: "a", count: 1_000)))
        #expect(HarnessSnapshot.decode(small, expecting: .claude) != nil)
    }

    @Test func aMemberOfTheWrongTypeFailsTheWholeSnapshot() {
        let bad = Self.example.replacingOccurrences(of: #""ignored":false"#, with: #""ignored":"no""#)
        #expect(HarnessSnapshot.decode(bad, expecting: .codex) == nil)
        let badValue = Self.example.replacingOccurrences(of: #"{"string":"gpt-6.2-sol"},"origin""#, with: #"{"int":true},"origin""#)
        #expect(HarnessSnapshot.decode(badValue, expecting: .codex) == nil)
        let badLayer = Self.example.replacingOccurrences(of: #""layer":"user""#, with: #""layer":"profile""#)
        #expect(HarnessSnapshot.decode(badLayer, expecting: .codex) == nil)
    }
}

@Suite struct HarnessContractRequestTests {
    static let example = #"{"v":1,"harness":"claude","id":"claude.model","op":"set","value":{"string":"opus"},"version":"sha256:41ab…"}"#

    @Test func theExampleDecodesAndReEncodesToTheSameMembers() throws {
        let request = try #require(HarnessWriteRequest.decode(Self.example))
        #expect(request == HarnessWriteRequest(harness: .claude, id: "claude.model", op: "set", value: .string("opus"),
                                               version: "sha256:41ab…"))
        #expect(request.instance == nil && request.cwd == nil)
        #expect(try roundTripped(Self.example, as: HarnessWriteRequest.self) == canonical(Self.example))
    }

    @Test func everyMemberRoundTrips() throws {
        let request = HarnessWriteRequest(harness: .codex, id: "codex.mcp", instance: "linear", op: "set",
                                          value: .bool(false), version: "sha256:1", cwd: "/Users/you/site")
        let data = try JSONEncoder().encode(request)
        #expect(HarnessWriteRequest.decode(data) == request)
        let unset = HarnessWriteRequest(harness: .claude, id: "claude.model", op: "unset", version: "")
        #expect(HarnessWriteRequest.decode(try JSONEncoder().encode(unset)) == unset)
        #expect(!(try encoded(unset)).contains("value"))
    }

    @Test(arguments: ["path", "filePath", "keyPath", "file_path", "key", "extra", "V", "Version", ""])
    func anExtraMemberFailsToDecode(member: String) {
        let json = #"{"v":1,"harness":"claude","id":"claude.model","op":"unset","version":"s","\#(member)":"/etc/passwd"}"#
        #expect(HarnessWriteRequest.decode(json) == nil, "\(member)")
        // The same request without it decodes, so the member is what failed.
        #expect(HarnessWriteRequest.decode(#"{"v":1,"harness":"claude","id":"claude.model","op":"unset","version":"s"}"#) != nil)
    }

    @Test(arguments: ["v", "harness", "id", "op", "version"]) func aMissingRequiredMemberFailsToDecode(member: String) throws {
        var members: [String: Any] = ["v": 1, "harness": "claude", "id": "claude.model", "op": "unset", "version": "s"]
        members[member] = nil
        let data = try JSONSerialization.data(withJSONObject: members)
        #expect(HarnessWriteRequest.decode(data) == nil, "\(member)")
    }

    @Test(arguments: [
        // a version other than 1, in every form
        #"{"v":2,"harness":"claude","id":"a","op":"unset","version":"s"}"#,
        #"{"v":0,"harness":"claude","id":"a","op":"unset","version":"s"}"#,
        #"{"v":"1","harness":"claude","id":"a","op":"unset","version":"s"}"#,
        #"{"v":true,"harness":"claude","id":"a","op":"unset","version":"s"}"#,
        // members of the wrong JSON type
        #"{"v":1,"harness":"gemini","id":"a","op":"unset","version":"s"}"#,
        #"{"v":1,"harness":3,"id":"a","op":"unset","version":"s"}"#,
        #"{"v":1,"harness":"claude","id":5,"op":"unset","version":"s"}"#,
        #"{"v":1,"harness":"claude","id":"a","op":["set"],"version":"s"}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"unset","version":null}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"unset","version":"s","instance":3}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"unset","version":"s","cwd":["/"]}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"set","version":"s","value":"opus"}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"set","version":"s","value":{"int":true}}"#,
        #"{"v":1,"harness":"claude","id":"a","op":"set","version":"s","value":{"string":"a","int":1}}"#,
        // not an object at all
        #"[]"#, #""x""#, "3", "null", "", "junk", "{",
    ]) func aMalformedRequestFailsToDecode(json: String) {
        #expect(HarnessWriteRequest.decode(json) == nil, "\(json)")
    }

    @Test func theArgumentIsLimitedToSixteenKilobytes() {
        let head = #"{"v":1,"harness":"claude","id":"claude.model","op":"unset","version":"s","cwd":""#
        let tail = #""}"#
        let fixed = head.utf8.count + tail.utf8.count
        let atLimit = head + String(repeating: "a", count: HarnessContract.maxRequestBytes - fixed) + tail
        #expect(atLimit.utf8.count == HarnessContract.maxRequestBytes)
        #expect(HarnessWriteRequest.decode(atLimit) != nil)
        #expect(HarnessWriteRequest.decode(atLimit + " ") == nil)
        let hundredKilobytes = head + String(repeating: "a", count: 100_000) + tail
        #expect(HarnessWriteRequest.decode(hundredKilobytes) == nil)
    }

    @Test func aHostileValueDecodesAsDataAndIsLeftToTheGuard() throws {
        // Strict decoding fixes the shape, not the content: the guard refuses a model ID with a quote in it.
        let json = #"{"v":1,"harness":"claude","id":"claude.model","op":"set","value":{"string":"a\"b\nc"},"version":"s","instance":"../x"}"#
        let request = try #require(HarnessWriteRequest.decode(json))
        #expect(request.value == .string("a\"b\nc"))
        #expect(request.instance == "../x")
    }
}

@Suite struct HarnessContractResultTests {
    @Test func theExampleDecodesAndReEncodesToTheSameMembers() throws {
        let json = #"{"v":1,"status":"refused","reason":"forbidden"}"#
        let result = try JSONDecoder().decode(HarnessWriteResult.self, from: Data(json.utf8))
        #expect(result == HarnessWriteResult(status: "refused", reason: .forbidden))
        #expect(try roundTripped(json, as: HarnessWriteResult.self) == canonical(json))
        #expect(try encoded(result) == #"{"reason":"forbidden","status":"refused","v":1}"#)
    }

    @Test func everyMemberRoundTripsAndNilsAreOmitted() throws {
        let full = HarnessWriteResult(status: "overridden", reason: nil, message: "m", overriddenBy: .project,
                                      effective: .string("opus"), file: "settings.json", version: "sha256:2")
        #expect(try JSONDecoder().decode(HarnessWriteResult.self, from: JSONEncoder().encode(full)) == full)
        let bare = try encoded(HarnessWriteResult(status: "ok"))
        #expect(bare == #"{"status":"ok","v":1}"#)
    }

    @Test(arguments: [
        #"{"status":"ok"}"#, #"{"v":1}"#, #"{"v":1,"status":"refused","reason":"nope"}"#,
        #"{"v":1,"status":"ok","overriddenBy":"profile"}"#, #"{"v":1,"status":"ok","effective":{"int":true}}"#, "[]",
    ]) func aMalformedResultFailsToDecode(json: String) {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HarnessWriteResult.self, from: Data(json.utf8)) }
    }
}
