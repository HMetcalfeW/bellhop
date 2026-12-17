import BellhopSupport
import Foundation
import Testing

private typealias Edit = JSONTextEdit

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

private func run(_ change: Edit.Change, _ path: [String], _ document: String) throws -> [UInt8] {
    Array(try Edit.apply(change, at: path, to: Data(document.utf8)))
}

/// Applies the change, expects exactly `expected`, and expects `verify` to agree with the result.
private func expectEdit(
    _ change: Edit.Change, _ path: [String], _ document: String, _ expected: String,
    _ name: String = "", sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let result = try run(change, path, document)
    #expect(result == bytes(expected), "\(name) \(String(decoding: result, as: UTF8.self).debugDescription)", sourceLocation: sourceLocation)
    #expect(Edit.verify(before: Data(document.utf8), after: Data(result), change: change, at: path), "\(name) verify", sourceLocation: sourceLocation)
}

private func expectFailure(
    _ failure: Edit.Failure, _ change: Edit.Change, _ path: [String], _ document: Data,
    _ name: String = "", existing: Int = 0, sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(throws: failure, "\(name)", sourceLocation: sourceLocation) {
        try Edit.apply(change, at: path, to: document, existing: existing)
    }
}

@Suite struct JSONTextEditSetTests {
    @Test func aValueIsReplacedWhereItStandsInEveryLayout() throws {
        let cases: [(name: String, document: String, path: [String], json: String, expected: String)] = [
            ("two spaces", "{\n  \"model\": \"opus\",\n  \"x\": 1\n}\n", ["model"], "\"sonnet\"",
             "{\n  \"model\": \"sonnet\",\n  \"x\": 1\n}\n"),
            ("tabs", "{\n\t\"model\": \"opus\"\n}\n", ["model"], "\"sonnet\"", "{\n\t\"model\": \"sonnet\"\n}\n"),
            ("four spaces", "{\n    \"model\": \"opus\"\n}", ["model"], "\"sonnet\"", "{\n    \"model\": \"sonnet\"\n}"),
            ("one line", "{\"model\":\"opus\",\"x\":1}", ["model"], "\"sonnet\"", "{\"model\":\"sonnet\",\"x\":1}"),
            ("CRLF", "{\r\n  \"model\": \"opus\"\r\n}\r\n", ["model"], "\"sonnet\"", "{\r\n  \"model\": \"sonnet\"\r\n}\r\n"),
            ("byte-order mark", "\u{FEFF}{\n  \"model\": \"opus\"\n}\n", ["model"], "\"sonnet\"",
             "\u{FEFF}{\n  \"model\": \"sonnet\"\n}\n"),
            ("escapes", #"{"model": "a\"b\\c \u00e9\ud83c\udf89 \/", "x": 1}"#, ["model"], #""new""#, #"{"model": "new", "x": 1}"#),
            ("braces and quotes in strings", #"{"note": "{ \"model\": 1 } ]", "model": "opus"}"#, ["model"], "2",
             #"{"note": "{ \"model\": 1 } ]", "model": 2}"#),
            ("object value to scalar", "{\"env\": {\"A\": \"1\", \"B\": {\"c\": 2}}, \"m\": 1}", ["env"], "\"x\"",
             "{\"env\": \"x\", \"m\": 1}"),
            ("scalar to object value", "{\"a\": 1}", ["a"], "{\"b\":[1,2]}", "{\"a\": {\"b\":[1,2]}}"),
            ("the same value", "{\n  \"a\": \"x\"\n}\n", ["a"], "\"x\"", "{\n  \"a\": \"x\"\n}\n"),
            ("surrounding whitespace is trimmed", "{\"a\": 1}", ["a"], "  true\n", "{\"a\": true}"),
            ("null", "{\"a\": 1}", ["a"], "null", "{\"a\": null}"),
            ("a number no parser holds", "{\"a\": 1}", ["a"], "1e400", "{\"a\": 1e400}"),
            ("a 20-digit integer", "{\"a\": 1}", ["a"], "12345678901234567890", "{\"a\": 12345678901234567890}"),
        ]
        for item in cases {
            try expectEdit(.set(json: item.json), item.path, item.document, item.expected, item.name)
        }
    }

    @Test func aKeyIsMatchedByItsUnescapedScalars() throws {
        try expectEdit(.set(json: "2"), ["model"], #"{"mod\u0065l": 1}"#, #"{"mod\u0065l": 2}"#, "escaped key")
        try expectEdit(.set(json: "2"), ["café 🎉"], #"{"café 🎉": 1, "x": 0}"#, #"{"café 🎉": 2, "x": 0}"#, "unicode key")
        try expectEdit(.set(json: "2"), [#"a"b"#], #"{"a\"b": 1}"#, #"{"a\"b": 2}"#, "key with a quote")
        try expectEdit(.set(json: "2"), ["é"], "{\"e\u{301}\": 0, \"\u{E9}\": 1}", "{\"e\u{301}\": 0, \"\u{E9}\": 2}", "canonically equal keys are two keys")
    }

    @Test func aKeyWithDotsIsOneKeyAndNeverAPath() throws {
        let document = "{\"a.b\": 1, \"a\": {\"b\": 2}}"
        try expectEdit(.set(json: "9"), ["a.b"], document, "{\"a.b\": 9, \"a\": {\"b\": 2}}")
        try expectEdit(.set(json: "9"), ["a", "b"], document, "{\"a.b\": 1, \"a\": {\"b\": 9}}")
        try expectEdit(.set(json: "9"), ["a.b", "c"], "{\"a.b\": {\"c\": 1}}", "{\"a.b\": {\"c\": 9}}")
    }

    @Test func aSameNamedKeyElsewhereIsNotTouched() throws {
        try expectEdit(.set(json: "\"z\""), ["model"], "{\"env\": {\"model\": \"x\"}, \"model\": \"y\"}",
                       "{\"env\": {\"model\": \"x\"}, \"model\": \"z\"}", "nested first")
        try expectEdit(.set(json: "\"z\""), ["model"], "{\"model\": \"y\", \"env\": {\"model\": \"x\"}}",
                       "{\"model\": \"z\", \"env\": {\"model\": \"x\"}}", "nested last")
        try expectEdit(.set(json: "\"z\""), ["env", "model"], "{\"model\": \"y\", \"env\": {\"model\": \"x\"}}",
                       "{\"model\": \"y\", \"env\": {\"model\": \"z\"}}", "the path picks the nested one")
    }

    @Test func aValueThatIsNotJSONIsRefused() {
        let bad = ["", "  ", "{", "01", "{\"a\":1,}", "[1,]", "'a'", "1 2", "NaN", "+1", ".5", "1.", "tru", "\"\\x\"",
                   "// c\n1", "{\"a\":1} x"]
        for json in bad {
            expectFailure(.notJSON, .set(json: json), ["a"], Data("{\"a\": 1}".utf8), json.debugDescription)
        }
    }
}

@Suite struct JSONTextEditInsertRemoveTests {
    @Test func aNewMemberGoesAtTheEndInTheFilesOwnStyle() throws {
        let cases: [(name: String, document: String, path: [String], json: String, expected: String)] = [
            ("two spaces", "{\n  \"a\": 1,\n  \"b\": 2\n}\n", ["k"], "\"v\"", "{\n  \"a\": 1,\n  \"b\": 2,\n  \"k\": \"v\"\n}\n"),
            ("tabs", "{\n\t\"a\": 1\n}", ["k"], "true", "{\n\t\"a\": 1,\n\t\"k\": true\n}"),
            ("four spaces", "{\n    \"a\": 1\n}\n", ["k"], "2", "{\n    \"a\": 1,\n    \"k\": 2\n}\n"),
            ("CRLF", "{\r\n  \"a\": 1\r\n}\r\n", ["k"], "2", "{\r\n  \"a\": 1,\r\n  \"k\": 2\r\n}\r\n"),
            ("compact one line", "{\"a\":1}", ["k"], "2", "{\"a\":1,\"k\":2}"),
            ("spaced one line", "{\"a\": 1, \"b\": 2}", ["k"], "3", "{\"a\": 1, \"b\": 2, \"k\": 3}"),
            ("padded one line", "{ \"a\": 1 }", ["k"], "2", "{ \"a\": 1, \"k\": 2 }"),
            ("byte-order mark", "\u{FEFF}{\n  \"a\": 1\n}\n", ["k"], "2", "\u{FEFF}{\n  \"a\": 1,\n  \"k\": 2\n}\n"),
            ("a value spanning lines before it", "{\n  \"a\": {\n    \"b\": 1\n  }\n}\n", ["k"], "2",
             "{\n  \"a\": {\n    \"b\": 1\n  },\n  \"k\": 2\n}\n"),
            ("into a nested object", "{\n  \"permissions\": {\n    \"deny\": [\"x\"]\n  }\n}\n", ["permissions", "ask"], "[\"y\"]",
             "{\n  \"permissions\": {\n    \"deny\": [\"x\"],\n    \"ask\": [\"y\"]\n  }\n}\n"),
            ("a key with a dot beside a nested one", "{\"a\": {\"b\": 1}}", ["a.b"], "2", "{\"a\": {\"b\": 1}, \"a.b\": 2}"),
            ("a key that needs escaping", "{\"a\": 1}", ["q\"\\\n"], "2", "{\"a\": 1, \"q\\\"\\\\\\n\": 2}"),
            ("a key with a control character", "{\"a\": 1}", ["\u{1}"], "2", "{\"a\": 1, \"\\u0001\": 2}"),
        ]
        for item in cases {
            try expectEdit(.set(json: item.json), item.path, item.document, item.expected, item.name)
        }
    }

    @Test func anEmptyObjectIsOpenedInTheStyleAround() throws {
        try expectEdit(.set(json: "1"), ["k"], "{}", "{\n  \"k\": 1\n}", "empty root")
        try expectEdit(.set(json: "1"), ["k"], "{}\n", "{\n  \"k\": 1\n}\n", "empty root with a newline")
        try expectEdit(.set(json: "1"), ["k"], "{\n}\n", "{\n  \"k\": 1\n}\n", "empty root already on two lines")
        try expectEdit(.set(json: "1"), ["k"], "{\r\n}\r\n", "{\r\n  \"k\": 1\r\n}\r\n", "empty root, CRLF")
        try expectEdit(.set(json: "\"v\""), ["env", "K"], "{\n  \"env\": {},\n  \"a\": 1\n}\n",
                       "{\n  \"env\": {\n    \"K\": \"v\"\n  },\n  \"a\": 1\n}\n", "an empty nested object in a multi-line file")
        try expectEdit(.set(json: "\"v\""), ["env", "K"], "{\"env\": {}}", "{\"env\": {\"K\": \"v\"}}",
                       "an empty nested object in a one-line file")
        try expectEdit(.set(json: "\"v\""), ["env", "K"], "{\n\t\"env\": {\n\t}\n}\n", "{\n\t\"env\": {\n\t\t\"K\": \"v\"\n\t}\n}\n",
                       "an empty nested object already on two lines, tabs")
    }

    @Test func aMissingOrEmptyDocumentBecomesAnObjectWithOneMember() throws {
        let expected = "{\n  \"k\": 1\n}\n"
        try expectEdit(.set(json: "1"), ["k"], "", expected, "empty")
        try expectEdit(.set(json: "1"), ["k"], "\u{FEFF}", "\u{FEFF}" + expected, "byte-order mark only")
        try expectEdit(.set(json: "1"), ["a", "k"], "", "{\n  \"a\": {\n    \"k\": 1\n  }\n}\n", "with a parent")
        #expect(try Edit.apply(.remove, at: ["k"], to: Data()) == Data(), "nothing to remove leaves the file empty")
        #expect(Edit.verify(before: Data(), after: Data(), change: .remove, at: ["k"]))
    }

    /// The reader takes a file of only JSON whitespace as `{}`, so the writer must as well: a file that reads
    /// "ok" is never one every write calls unparsable.
    @Test func aDocumentOfOnlyWhitespaceIsAnEmptyObject() throws {
        let cases: [(document: String, expected: String)] = [
            ("\n", "\n{\n  \"k\": 1\n}\n"),
            ("  \n", "  \n{\n  \"k\": 1\n}\n"),
            ("\r\n", "\r\n{\r\n  \"k\": 1\r\n}\r\n"),
            ("\u{FEFF}\n", "\u{FEFF}\n{\n  \"k\": 1\n}\n"),
        ]
        for item in cases {
            try expectEdit(.set(json: "1"), ["k"], item.document, item.expected, item.document.debugDescription)
        }
        for text in [" ", "\n", " \t\r\n \n"] {
            let result = try run(.set(json: "1"), ["a", "k"], text)
            #expect(Edit.verify(before: Data(text.utf8), after: Data(result), change: .set(json: "1"), at: ["a", "k"]),
                    Comment(rawValue: text.debugDescription))
            #expect(try run(.remove, ["k"], text) == bytes(text), "nothing to remove leaves \(text.debugDescription) as it was")
        }
    }

    @Test func missingParentsAreCreatedInTheSameStyle() throws {
        try expectEdit(.set(json: "\"1\""), ["env", "A"], "{\n  \"model\": \"x\"\n}\n",
                       "{\n  \"model\": \"x\",\n  \"env\": {\n    \"A\": \"1\"\n  }\n}\n", "multi-line")
        try expectEdit(.set(json: "\"1\""), ["env", "A"], "{\"model\":\"x\"}", "{\"model\":\"x\",\"env\":{\"A\":\"1\"}}", "compact")
        try expectEdit(.set(json: "\"1\""), ["env", "A"], "{\"model\": \"x\"}", "{\"model\": \"x\", \"env\": {\"A\": \"1\"}}", "spaced")
        try expectEdit(.set(json: "1"), ["a", "b", "c"], "{\n\t\"m\": 1\n}\n",
                       "{\n\t\"m\": 1,\n\t\"a\": {\n\t\t\"b\": {\n\t\t\t\"c\": 1\n\t\t}\n\t}\n}\n", "three deep, tabs")
        try expectEdit(.set(json: "1"), ["x", "y"], "{\r\n    \"m\": 1\r\n}\r\n",
                       "{\r\n    \"m\": 1,\r\n    \"x\": {\r\n        \"y\": 1\r\n    }\r\n}\r\n", "four spaces, CRLF")
    }

    @Test func aMemberIsRemovedWithItsCommaAndItsLine() throws {
        let three = "{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n"
        try expectEdit(.remove, ["a"], three, "{\n  \"b\": 2,\n  \"c\": 3\n}\n", "first")
        try expectEdit(.remove, ["b"], three, "{\n  \"a\": 1,\n  \"c\": 3\n}\n", "middle")
        try expectEdit(.remove, ["c"], three, "{\n  \"a\": 1,\n  \"b\": 2\n}\n", "last")
        try expectEdit(.remove, ["c"], "{\r\n  \"a\": 1,\r\n  \"c\": 3\r\n}\r\n", "{\r\n  \"a\": 1\r\n}\r\n", "last, CRLF")
        try expectEdit(.remove, ["a"], "{\"a\": 1, \"b\": 2}", "{\"b\": 2}", "one line, first")
        try expectEdit(.remove, ["b"], "{\"a\": 1, \"b\": 2}", "{\"a\": 1}", "one line, last")
        try expectEdit(.remove, ["b"], "{\n  \"a\": 1, \"b\": 2\n}\n", "{\n  \"a\": 1\n}\n", "two members on one line")
        try expectEdit(.remove, ["env"], "{\n  \"env\": {\n    \"A\": [1, 2]\n  },\n  \"m\": 1\n}\n", "{\n  \"m\": 1\n}\n",
                       "a member whose value is an object")
        try expectEdit(.remove, ["a.b"], "{\"a.b\": 1, \"a\": {\"b\": 2}}", "{\"a\": {\"b\": 2}}", "a dotted key")
        try expectEdit(.remove, ["env", "model"], "{\"model\": 1, \"env\": {\"model\": 2, \"x\": 3}}",
                       "{\"model\": 1, \"env\": {\"x\": 3}}", "a same-named key elsewhere stays")
    }

    @Test func anObjectLeftEmptyStaysAsAnEmptyObject() throws {
        try expectEdit(.remove, ["a"], "{\n  \"a\": 1\n}\n", "{}\n", "the root")
        try expectEdit(.remove, ["a"], "{\"a\": 1}", "{}", "one line")
        try expectEdit(.remove, ["env", "A"], "{\n  \"env\": {\n    \"A\": \"1\"\n  },\n  \"m\": 1\n}\n",
                       "{\n  \"env\": {},\n  \"m\": 1\n}\n", "nested")
    }

    @Test func removingWhatIsNotThereChangesNothing() throws {
        let document = "{\n  \"a\": 1\n}\n"
        for path in [["zzz"], ["zzz", "y"]] {
            try expectEdit(.remove, path, document, document, "\(path)")
        }
        expectFailure(.wrongType, .remove, ["a", "x"], Data(document.utf8), "under a number")
    }

    @Test func anEmptyPathNamesNoMember() {
        for change in [Edit.Change.set(json: "1"), .remove, .appendString("x"), .removeString("x")] {
            expectFailure(.missing, change, [], Data("{}".utf8), "\(change)")
            #expect(!Edit.verify(before: Data("{}".utf8), after: Data("{}".utf8), change: change, at: []))
        }
    }
}

@Suite struct JSONTextEditPreservationTests {
    private static let rules = (0..<170).map { "      \"Bash(cmd\($0) *)\"" }.joined(separator: ",\n")
    private static let head = #"""
    {
      "$schema": "https://example.invalid/settings.json",
      "unknownKey": {"big": 12345678901234567890, "huge": 1e400, "neg": -0.0E+00, "esc": "\u00e9\ud83c\udf89 \/ \u0041"},
      "list": [1, 2.50, true, null, {"deep": ["\u0000", "a\tb"]}],
      "permissions": {
        "allow": [
    \#(rules)
        ],
        "deny": ["Read(./.env)"]
      }
    """#
    private static let tail = "\n}\n"
    private static let model = ",\n  \"model\": \"opus\""

    private var document: String { Self.head + Self.model + Self.tail }

    @Test func aSetChangesOnlyTheNamedValue() throws {
        let expected = document.replacingOccurrences(of: "\"model\": \"opus\"", with: "\"model\": \"sonnet\"")
        #expect(expected != document)
        try expectEdit(.set(json: "\"sonnet\""), ["model"], document, expected)
    }

    @Test func anInsertChangesOnlyTheEndOfItsObject() throws {
        try expectEdit(.set(json: "\"high\""), ["effort"], document, Self.head + Self.model + ",\n  \"effort\": \"high\"" + Self.tail)
        try expectEdit(.set(json: "\"1\""), ["env", "X"], document,
                       Self.head + Self.model + ",\n  \"env\": {\n    \"X\": \"1\"\n  }" + Self.tail)
    }

    @Test func aRemoveChangesOnlyTheNamedMember() throws {
        try expectEdit(.remove, ["model"], document, Self.head + Self.tail)
        let withoutUnknown = document.replacingOccurrences(of: "\n  \"list\": [1, 2.50, true, null, {\"deep\": [\"\\u0000\", \"a\\tb\"]}],", with: "")
        try expectEdit(.remove, ["list"], document, withoutUnknown)
    }

    @Test func aRuleIsAppendedToAndRemovedFromTheBigArrayOnly() throws {
        let last = "\"Bash(cmd169 *)\"\n    ]"
        try expectEdit(.appendString("Read(./x)"), ["permissions", "allow"], document,
                       document.replacingOccurrences(of: last, with: "\"Bash(cmd169 *)\",\n      \"Read(./x)\"\n    ]"))
        try expectEdit(.removeString("Bash(cmd0 *)"), ["permissions", "allow"], document,
                       document.replacingOccurrences(of: "\"Bash(cmd0 *)\",\n      ", with: ""))
        try expectEdit(.removeString("Bash(cmd169 *)"), ["permissions", "allow"], document,
                       document.replacingOccurrences(of: ",\n      \"Bash(cmd169 *)\"", with: ""))
        try expectEdit(.removeString("Bash(cmd77 *)"), ["permissions", "allow"], document,
                       document.replacingOccurrences(of: "\"Bash(cmd77 *)\",\n      ", with: ""))
        try expectEdit(.appendString("Read(./x)"), ["permissions", "ask"], document,
                       document.replacingOccurrences(of: "\"deny\": [\"Read(./.env)\"]", with: "\"deny\": [\"Read(./.env)\"],\n    \"ask\": [\n      \"Read(./x)\"\n    ]"))
    }

    @Test func aNumberNoParserHoldsSurvivesEveryEdit() throws {
        let path = ["model"]
        for change in [Edit.Change.set(json: "\"x\""), .remove] {
            let result = String(decoding: try run(change, path, document), as: UTF8.self)
            #expect(result.contains("\"huge\": 1e400"))
            #expect(result.contains("12345678901234567890"))
            #expect(result.contains("-0.0E+00"))
            #expect(result.contains(#""esc": "\u00e9\ud83c\udf89 \/ \u0041""#))
        }
    }

    @Test func theTopLevelKeyOrderSurvives() throws {
        let result = String(decoding: try run(.set(json: "1"), ["effort"], document), as: UTF8.self)
        let order = ["$schema", "unknownKey", "list", "permissions", "model", "effort"].compactMap { result.range(of: "\"\($0)\": ")?.lowerBound }
        #expect(order.count == 6)
        #expect(order == order.sorted())
    }
}

@Suite struct JSONTextEditRefusalTests {
    private func doc(_ text: String) -> Data { Data(text.utf8) }

    @Test func textThatIsNotStrictJSONIsRefused() {
        let cases = [
            "not json", "{\"a\":}", "{\"a\":1,}", "{,}", "{\"a\" 1}", "{\"a\":1 \"b\":2}", "{a: 1}", "{'a': 1}", "{\"a\": 'x'}",
            "// note\n{}", "{} // note", "/* c */ {}", "{\"a\": 1 /* c */}", "# c\n{}",
            "{\"a\": 01}", "{\"a\": +1}", "{\"a\": .5}", "{\"a\": 1.}", "{\"a\": 1e}", "{\"a\": NaN}", "{\"a\": Infinity}", "{\"a\": -}",
            "{\"a\": tru}", "{\"a\": True}", "{\"a\": nul}", "{\"a\": 0x10}",
            "{\"a\": \"\\x\"}", "{\"a\": \"\\u12\"}", "{\"a\": \"\\u12G4\"}", "{\"a\": \"line\nbreak\"}", "{\"a\": \"tab\there\"}",
            "{\"a\": \"unterminated}", "{\"a\": [1, 2}", "{\"a\": {\"b\": 1]}",
            "{\"a\": 1}{}", "{\"a\": 1} x", "{\"a\": 1}\n{\"b\": 2}", "{\"a\": 1}}", "{\"a\": 1",
            "\u{FEFF}\u{FEFF}{}", "\u{A0}{}", "\u{A0}", "\u{2028}", "\u{2028}{}",
        ]
        for text in cases {
            expectFailure(.notJSON, .set(json: "1"), ["k"], doc(text), text.debugDescription)
            #expect(!Edit.verify(before: doc("{}"), after: doc(text), change: .set(json: "1"), at: ["k"]), "verify \(text.debugDescription)")
        }
    }

    @Test func invalidUTF8InAStringIsRefused() {
        let cases: [(String, [UInt8])] = [
            ("a stray continuation byte", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0x80, 0x22, 0x7D]),
            ("0xFF", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D]),
            ("an overlong NUL", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC0, 0x80, 0x22, 0x7D]),
            ("an overlong slash", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xE0, 0x80, 0xAF, 0x22, 0x7D]),
            ("an encoded surrogate", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xED, 0xA0, 0x80, 0x22, 0x7D]),
            ("above U+10FFFF", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xF4, 0x90, 0x80, 0x80, 0x22, 0x7D]),
            ("a truncated scalar", [0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xE2, 0x82, 0x22, 0x7D]),
            ("in a key", [0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]),
        ]
        for (name, content) in cases { expectFailure(.notJSON, .remove, ["k"], Data(content), name) }
    }

    @Test func aRootThatIsNotAnObjectIsRefused() {
        for text in ["[]", "[{\"a\": 1}]", "1", "\"s\"", "null", "true", "  [1]  "] {
            expectFailure(.rootNotObject, .set(json: "1"), ["k"], doc(text), text)
            #expect(!Edit.verify(before: doc("{}"), after: doc(text), change: .set(json: "1"), at: ["k"]))
            #expect(!Edit.verify(before: doc(text), after: doc("{\"k\": 1}"), change: .set(json: "1"), at: ["k"]))
        }
    }

    @Test func nestingPastTheLimitIsRefusedWithoutRecursingFar() throws {
        func nested(_ levels: Int) -> String { "{\"a\": " + String(repeating: "[", count: levels) + String(repeating: "]", count: levels) + "}" }
        #expect(try run(.set(json: "1"), ["k"], nested(Edit.maxDepth - 1)).count > 0)
        expectFailure(.notJSON, .set(json: "1"), ["k"], doc(nested(Edit.maxDepth + 1)), "just past")
        expectFailure(.notJSON, .set(json: "1"), ["k"], doc(nested(100_000)), "100,000 deep")
        let deepJSON = String(repeating: "[", count: Edit.maxDepth + 2) + String(repeating: "]", count: Edit.maxDepth + 2)
        expectFailure(.notJSON, .set(json: deepJSON), ["k"], doc("{}"), "a deep value to set")
    }

    /// `existing` is for a caller that may change a member but never make one. It compares raw keys, so a key
    /// that only reads like the member (the same text with a control character in it) is not the member.
    @Test func aRequiredMemberIsNeverCreated() throws {
        let path = ["modelSettings", "claude-opus-4", "effortLevel"]
        let set = Edit.Change.set(json: "\"low\"")
        let notThere: [(name: String, document: String)] = [
            ("an empty object", "{}"), ("an empty file", ""), ("no table", "{\"model\": \"opus\"}"),
            ("an empty table", "{\"modelSettings\": {}}"),
            ("another member", "{\"modelSettings\": {\"claude-haiku-4\": {}}}"),
            ("a key with a control character after it", "{\"modelSettings\": {\"claude-opus-4\\u0007\": {\"effortLevel\": \"high\"}}}"),
            ("a key with a line separator in it", "{\"modelSettings\": {\"claude-opus\\u20284\": {}}}"),
            ("a key that differs only in case", "{\"modelSettings\": {\"Claude-Opus-4\": {}}}"),
        ]
        for item in notThere {
            expectFailure(.missing, set, path, doc(item.document), item.name, existing: 2)
            expectFailure(.missing, .remove, path, doc(item.document), "remove from " + item.name, existing: 2)
            // Without the requirement the same edit makes the member, which is why the hook asks for it.
            #expect(throws: Never.self) { try Edit.apply(set, at: path, to: doc(item.document)) }
        }
        let there = "{\"modelSettings\": {\"claude-opus-4\": {\"autoCompactWindow\": 100000}}}"
        let written = try Edit.apply(set, at: path, to: doc(there), existing: 2)
        #expect(String(decoding: written, as: UTF8.self) ==
                "{\"modelSettings\": {\"claude-opus-4\": {\"autoCompactWindow\": 100000, \"effortLevel\": \"low\"}}}")
        #expect(Edit.verify(before: doc(there), after: written, change: set, at: path))
        // The key written with an escape is the same member, and the leaf may be new.
        let escaped = "{\"modelSettings\": {\"claude-opus-\\u0034\": {}}}"
        #expect(try Edit.apply(set, at: path, to: doc(escaped), existing: 2).count > escaped.utf8.count)
        // The requirement stops at the member: a missing leaf is made, and a missing member is not.
        #expect(try Edit.apply(.remove, at: path, to: doc(there), existing: 2) == doc(there))
    }

    @Test func aDuplicateKeyOnThePathIsRefused() {
        let cases: [(name: String, document: String, path: [String])] = [
            ("the last key", "{\"a\": 1, \"a\": 2}", ["a"]),
            ("a parent", "{\"env\": {}, \"env\": {}}", ["env", "X"]),
            ("a parent that has the key", "{\"env\": {\"X\": 1}, \"env\": {\"X\": 2}}", ["env", "X"]),
            ("inside the object the path ends in", "{\"env\": {\"X\": 1, \"X\": 2}}", ["env", "X"]),
            ("a key spelled with an escape", "{\"a\": 1, \"\\u0061\": 2}", ["a"]),
            ("the key to be inserted twice", "{\"x\": 1, \"k\": 1, \"k\": 2}", ["k", "z"]),
        ]
        for item in cases {
            for change in [Edit.Change.set(json: "1"), .remove, .appendString("x"), .removeString("x")] {
                expectFailure(.duplicateKey, change, item.path, doc(item.document), "\(item.name) \(change)")
            }
        }
    }

    @Test func aDuplicateKeyOffThePathIsLeftAlone() throws {
        try expectEdit(.set(json: "9"), ["a"], "{\"x\": 1, \"x\": 2, \"a\": 1}", "{\"x\": 1, \"x\": 2, \"a\": 9}")
        try expectEdit(.set(json: "9"), ["a", "b"], "{\"a\": {\"b\": 1, \"y\": 1, \"y\": 2}}", "{\"a\": {\"b\": 9, \"y\": 1, \"y\": 2}}")
        try expectEdit(.set(json: "9"), ["k"], "{\"x\": 1, \"x\": 2}", "{\"x\": 1, \"x\": 2, \"k\": 9}")
    }

    @Test func aPathThroughAValueThatIsNotAnObjectIsRefused() {
        for value in ["\"s\"", "1", "null", "true", "[1]", "[{\"b\": 1}]"] {
            for change in [Edit.Change.set(json: "1"), .remove, .appendString("x"), .removeString("x")] {
                expectFailure(.wrongType, change, ["a", "b"], doc("{\"a\": \(value)}"), "\(value) \(change)")
            }
        }
        expectFailure(.wrongType, .set(json: "1"), ["a", "b", "c"], doc("{\"a\": {\"b\": \"s\"}}"), "two deep")
        #expect(Edit.verify(before: doc("{\"a\": \"s\"}"), after: doc("{\"a\": \"s\"}"), change: .set(json: "1"), at: ["a", "b"]) == false)
    }

    @Test func aDocumentOverOneMegabyteIsRefusedAndOneAtTheLimitIsNot() throws {
        func padded(_ size: Int) -> Data {
            let fixed = "{\"a\": \"\"}".utf8.count
            return Data("{\"a\": \"" .utf8) + Data(repeating: 0x78, count: size - fixed) + Data("\"}".utf8)
        }
        let atLimit = padded(Edit.maxDocumentBytes)
        #expect(atLimit.count == 1_048_576)
        let shrunk = try Edit.apply(.set(json: "\"y\""), at: ["a"], to: atLimit)
        #expect(shrunk == Data("{\"a\": \"y\"}".utf8))
        expectFailure(.tooLarge, .set(json: "1"), ["a"], padded(Edit.maxDocumentBytes + 1), "one byte over")
        expectFailure(.tooLarge, .set(json: "1"), ["k"], atLimit, "an edit that would grow it past the limit")
        expectFailure(.tooLarge, .set(json: "\"\(String(repeating: "x", count: 100))\""), ["k"], padded(Edit.maxDocumentBytes - 10), "a bigger value")
        #expect(!Edit.verify(before: atLimit, after: padded(Edit.maxDocumentBytes + 1), change: .remove, at: ["zz"]))
    }
}

@Suite struct JSONTextEditArrayTests {
    @Test func aStringIsAppendedToAnExistingArrayInItsStyle() throws {
        let add = Edit.Change.appendString("x")
        try expectEdit(add, ["l"], "{\"l\": []}", "{\"l\": [\"x\"]}", "empty")
        try expectEdit(add, ["l"], "{\"l\":[]}", "{\"l\":[\"x\"]}", "empty, compact")
        try expectEdit(add, ["l"], "{\"l\": [\"a\"]}", "{\"l\": [\"a\", \"x\"]}", "one item on a line")
        try expectEdit(add, ["l"], "{\"l\":[\"a\",\"b\"]}", "{\"l\":[\"a\",\"b\",\"x\"]}", "compact")
        try expectEdit(add, ["l"], "{\"l\": [ \"a\", \"b\" ]}", "{\"l\": [ \"a\", \"b\", \"x\" ]}", "padded")
        try expectEdit(add, ["l"], "{\n  \"l\": [\n    \"a\",\n    \"b\"\n  ]\n}\n", "{\n  \"l\": [\n    \"a\",\n    \"b\",\n    \"x\"\n  ]\n}\n", "several lines")
        try expectEdit(add, ["l"], "{\r\n\t\"l\": [\r\n\t\t\"a\"\r\n\t]\r\n}\r\n", "{\r\n\t\"l\": [\r\n\t\t\"a\",\r\n\t\t\"x\"\r\n\t]\r\n}\r\n", "tabs, CRLF")
        try expectEdit(add, ["l"], "{\n  \"l\": [\n  ]\n}\n", "{\n  \"l\": [\n    \"x\"\n  ]\n}\n", "an empty array on two lines")
        try expectEdit(add, ["l"], "{\"l\": [1, {\"b\": 2}]}", "{\"l\": [1, {\"b\": 2}, \"x\"]}", "after items that are not strings")
        try expectEdit(add, ["p", "l"], "{\"p\": {\"l\": [\"a\"]}}", "{\"p\": {\"l\": [\"a\", \"x\"]}}", "nested")
    }

    @Test func aStringIsAppendedToAMissingArrayWithOrWithoutItsParent() throws {
        let add = Edit.Change.appendString("Read(./x)")
        let path = ["permissions", "allow"]
        try expectEdit(add, path, "{\n  \"permissions\": {\n    \"deny\": [\"x\"]\n  }\n}\n",
                       "{\n  \"permissions\": {\n    \"deny\": [\"x\"],\n    \"allow\": [\n      \"Read(./x)\"\n    ]\n  }\n}\n",
                       "multi-line, parent present")
        try expectEdit(add, path, "{\n  \"model\": \"x\"\n}\n",
                       "{\n  \"model\": \"x\",\n  \"permissions\": {\n    \"allow\": [\n      \"Read(./x)\"\n    ]\n  }\n}\n",
                       "multi-line, parent absent")
        try expectEdit(add, path, "{\n  \"permissions\": {}\n}\n",
                       "{\n  \"permissions\": {\n    \"allow\": [\n      \"Read(./x)\"\n    ]\n  }\n}\n", "multi-line, parent empty")
        try expectEdit(add, path, "{\"permissions\":{\"deny\":[\"x\"]}}", "{\"permissions\":{\"deny\":[\"x\"],\"allow\":[\"Read(./x)\"]}}",
                       "one line, parent present")
        try expectEdit(add, path, "{\"permissions\": {\"deny\": [\"x\"]}}",
                       "{\"permissions\": {\"deny\": [\"x\"], \"allow\": [\"Read(./x)\"]}}", "one line, spaced")
        try expectEdit(add, path, "{\"model\":\"x\"}", "{\"model\":\"x\",\"permissions\":{\"allow\":[\"Read(./x)\"]}}", "one line, parent absent")
        try expectEdit(add, path, "{\"permissions\": {}}", "{\"permissions\": {\"allow\": [\"Read(./x)\"]}}", "one line, parent empty")
        try expectEdit(add, path, "", "{\n  \"permissions\": {\n    \"allow\": [\n      \"Read(./x)\"\n    ]\n  }\n}\n", "an empty file")
        try expectEdit(add, path, "{}", "{\n  \"permissions\": {\n    \"allow\": [\n      \"Read(./x)\"\n    ]\n  }\n}", "an empty object")
        try expectEdit(add, path, "{\r\n\t\"m\": 1\r\n}\r\n",
                       "{\r\n\t\"m\": 1,\r\n\t\"permissions\": {\r\n\t\t\"allow\": [\r\n\t\t\t\"Read(./x)\"\r\n\t\t]\r\n\t}\r\n}\r\n", "tabs, CRLF")
        try expectEdit(add, ["allow"], "{\n  \"m\": 1\n}\n", "{\n  \"m\": 1,\n  \"allow\": [\n    \"Read(./x)\"\n  ]\n}\n", "no parent needed")
    }

    @Test func anItemIsEscapedLikeAnyJSONString() throws {
        try expectEdit(.appendString("a\"b\\c\nd"), ["l"], "{\"l\": []}", #"{"l": ["a\"b\\c\nd"]}"#, "quote, backslash, newline")
        try expectEdit(.appendString("\u{1}\t\u{1F}"), ["l"], "{\"l\": []}", #"{"l": ["\u0001\t\u001f"]}"#, "control characters")
        try expectEdit(.appendString("é🎉 </script>"), ["l"], "{\"l\": []}", "{\"l\": [\"é🎉 </script>\"]}", "unicode as it is")
    }

    @Test func aStringAlreadyInTheArrayIsNotAppendedAgain() throws {
        let document = "{\"l\": [\"a\", \"\\u0062\"]}"
        try expectEdit(.appendString("a"), ["l"], document, document)
        try expectEdit(.appendString("b"), ["l"], document, document, "equal by unescaped scalars")
        try expectEdit(.appendString("1"), ["l"], "{\"l\": [1]}", "{\"l\": [1, \"1\"]}", "the number 1 is not the string 1")
    }

    @Test func aStringIsRemovedFromAnArray() throws {
        let remove = { (item: String) in Edit.Change.removeString(item) }
        let lines = "{\n  \"l\": [\n    \"a\",\n    \"b\",\n    \"c\"\n  ]\n}\n"
        try expectEdit(remove("a"), ["l"], lines, "{\n  \"l\": [\n    \"b\",\n    \"c\"\n  ]\n}\n", "first")
        try expectEdit(remove("b"), ["l"], lines, "{\n  \"l\": [\n    \"a\",\n    \"c\"\n  ]\n}\n", "middle")
        try expectEdit(remove("c"), ["l"], lines, "{\n  \"l\": [\n    \"a\",\n    \"b\"\n  ]\n}\n", "last")
        try expectEdit(remove("a"), ["l"], "{\n  \"l\": [\n    \"a\"\n  ]\n}\n", "{\n  \"l\": []\n}\n", "the only item leaves an empty array")
        try expectEdit(remove("a"), ["l"], "{\"l\": [\"a\"]}", "{\"l\": []}", "the only item, one line")
        try expectEdit(remove("a"), ["l"], "{\"l\": [\"a\", \"b\"]}", "{\"l\": [\"b\"]}", "one line, first")
        try expectEdit(remove("b"), ["l"], "{\"l\": [\"a\", \"b\"]}", "{\"l\": [\"a\"]}", "one line, last")
        try expectEdit(remove("a"), ["l"], "{\"l\": [\"a\", \"a\"]}", "{\"l\": [\"a\"]}", "only the first of two equal items")
        try expectEdit(remove("a"), ["l"], "{\"l\": [1, \"a\", {\"b\": 1}]}", "{\"l\": [1, {\"b\": 1}]}", "among other types")
        try expectEdit(remove("A"), ["l"], "{\"l\": [\"\\u0041\", \"B\"]}", "{\"l\": [\"B\"]}", "an escaped item matches its scalars")
        try expectEdit(remove("1"), ["l"], "{\"l\": [1]}", "{\"l\": [1]}", "a number is not a string")
    }

    @Test func removingAMissingItemOrArrayChangesNothing() throws {
        let document = "{\"l\": [\"a\"], \"m\": 1}"
        try expectEdit(.removeString("zzz"), ["l"], document, document, "missing item")
        try expectEdit(.removeString("a"), ["nope"], document, document, "missing array")
        try expectEdit(.removeString("a"), ["nope", "l"], document, document, "missing parent")
        try expectEdit(.removeString("a"), ["l"], "{\"l\": []}", "{\"l\": []}", "empty array")
    }

    @Test func anArrayChangeOnAValueThatIsNotAnArrayIsWrongType() {
        for value in ["\"s\"", "1", "null", "true", "{\"x\": []}"] {
            for change in [Edit.Change.appendString("x"), .removeString("x")] {
                expectFailure(.wrongType, change, ["l"], Data("{\"l\": \(value)}".utf8), "\(value) \(change)")
            }
        }
    }

    @Test func verifyIsFalseForAResultWithAnyOtherDifference() throws {
        let before = Data("{\n  \"l\": [\"a\"],\n  \"m\": 1\n}\n".utf8)
        let change = Edit.Change.appendString("x")
        let good = try Edit.apply(change, at: ["l"], to: before)
        #expect(Edit.verify(before: before, after: good, change: change, at: ["l"]))
        let tampered = [
            ("the item changed", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"x\"", with: "\"y\"")),
            ("another value changed", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"m\": 1", with: "\"m\": 2")),
            ("a member was added", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"m\": 1", with: "\"m\": 1, \"n\": 1")),
            ("the item was added twice", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"x\"", with: "\"x\", \"x\"")),
            ("the item went to the front", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "[\"a\", \"x\"]", with: "[\"x\", \"a\"]")),
            ("an item was lost", String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"a\", ", with: "")),
        ]
        for (name, text) in tampered {
            #expect(text != String(decoding: good, as: UTF8.self), "\(name) changed the text")
            #expect(!Edit.verify(before: before, after: Data(text.utf8), change: change, at: ["l"]), "\(name)")
        }
        #expect(!Edit.verify(before: before, after: before, change: change, at: ["l"]), "no change at all")
        #expect(!Edit.verify(before: Data("{\"l\": 1}".utf8), after: Data("{\"l\": 1}".utf8), change: change, at: ["l"]), "a non-array")
    }
}

@Suite struct JSONTextEditVerifyTests {
    private func verify(_ before: String, _ after: String, _ change: Edit.Change, _ path: [String]) -> Bool {
        Edit.verify(before: Data(before.utf8), after: Data(after.utf8), change: change, at: path)
    }

    @Test func aDocumentWithNumbersNoParserHoldsIsWritableAndVerified() throws {
        let document = "{\n  \"big\": 12345678901234567890,\n  \"huge\": 1e400,\n  \"m\": \"a\"\n}\n"
        let after = try run(.set(json: "\"b\""), ["m"], document)
        #expect(String(decoding: after, as: UTF8.self) == document.replacingOccurrences(of: "\"a\"", with: "\"b\""))
        #expect(Edit.verify(before: Data(document.utf8), after: Data(after), change: .set(json: "\"b\""), at: ["m"]))
        #expect(verify(document, document.replacingOccurrences(of: "1e400", with: "1e401"), .set(json: "\"a\""), ["m"]) == false)
        #expect(verify(document, document.replacingOccurrences(of: "12345678901234567890", with: "12345678901234567891"), .set(json: "\"a\""), ["m"]) == false)
    }

    @Test func trueIsNeverOne() {
        #expect(!verify("{\"a\":false}", "{\"a\":1}", .set(json: "true"), ["a"]))
        #expect(!verify("{\"a\":true}", "{\"a\":1}", .set(json: "true"), ["a"]))
        #expect(!verify("{\"a\":0}", "{\"a\":false}", .set(json: "0"), ["a"]))
        #expect(!verify("{\"a\":1}", "{\"a\":\"1\"}", .set(json: "1"), ["a"]))
        #expect(!verify("{\"a\":1}", "{\"a\":null}", .set(json: "1"), ["a"]))
        #expect(verify("{\"a\":1}", "{\"a\":true}", .set(json: "true"), ["a"]))
        #expect(verify("{\"a\":1}", "{\"a\":null}", .set(json: "null"), ["a"]))
        #expect(!verify("{\"a\":{}}", "{\"a\":[]}", .set(json: "{}"), ["a"]))
    }

    @Test func aNumberIsItsSourceText() {
        #expect(!verify("{\"a\":0}", "{\"a\":1}", .set(json: "1.0"), ["a"]), "1.0 against 1")
        #expect(verify("{\"a\":0}", "{\"a\":1.0}", .set(json: "1.0"), ["a"]))
        #expect(!verify("{\"a\":0}", "{\"a\":1E400}", .set(json: "1e400"), ["a"]))
        #expect(!verify("{\"a\":0}", "{\"a\":1.0e0}", .set(json: "1"), ["a"]))
        #expect(!verify("{\"a\":0}", "{\"a\":-0}", .set(json: "0"), ["a"]))
        #expect(verify("{\"a\":0}", "{\"a\":1e400}", .set(json: "1e400"), ["a"]))
    }

    @Test func aStringIsItsUnescapedScalars() {
        #expect(verify("{\"a\":\"x\"}", "{\"a\":\"\\u0041\"}", .set(json: "\"A\""), ["a"]), "\"A\" against \"\\u0041\"")
        #expect(verify("{\"a\":\"x\"}", "{\"a\":\"A\"}", .set(json: "\"\\u0041\""), ["a"]))
        #expect(verify("{\"a\":\"x\"}", "{\"a\":\"\\ud83c\\udf89\"}", .set(json: "\"🎉\""), ["a"]), "a surrogate pair against the scalar")
        #expect(verify("{\"a\":\"x\"}", "{\"a\":\"\\/\"}", .set(json: "\"/\""), ["a"]))
        #expect(verify("{\"a\":\"x\"}", "{\"a\":\"\\ud800\"}", .set(json: "\"\\ud800\""), ["a"]), "a lone surrogate is a value")
        #expect(!verify("{\"a\":\"x\"}", "{\"a\":\"\\ud801\"}", .set(json: "\"\\ud800\""), ["a"]))
        #expect(!verify("{\"a\":\"x\"}", "{\"a\":\"a\"}", .set(json: "\"A\""), ["a"]))
        #expect(!verify("{\"a\":\"x\"}", "{\"a\":\"e\u{301}\"}", .set(json: "\"\u{E9}\""), ["a"]), "composed and decomposed are different strings")
    }

    @Test func theSameMembersInAnotherOrderAreADifference() {
        #expect(!verify("{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":1}", .set(json: "1"), ["a"]))
        #expect(!verify("{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":3}", .set(json: "3"), ["a"]))
        #expect(!verify("{\"a\":{\"x\":1,\"y\":2}}", "{\"a\":{\"y\":2,\"x\":1}}", .set(json: "{\"x\":1,\"y\":2}"), ["a"]))
        #expect(!verify("{\"a\":[1,2]}", "{\"a\":[2,1]}", .set(json: "[1,2]"), ["a"]))
        #expect(verify("{\"a\":1,\"b\":2}", "{\"a\":1,\"b\":2}", .set(json: "1"), ["a"]))
    }

    @Test func aResultMustBeStrictJSONWithTheChangeAndNothingElse() {
        let before = "{\"a\": 1, \"b\": 2}"
        #expect(verify(before, "{\"a\": 9, \"b\": 2}", .set(json: "9"), ["a"]))
        #expect(!verify(before, "{\"a\": 9, \"b\": 3}", .set(json: "9"), ["a"]), "another value changed")
        #expect(!verify(before, "{\"a\": 9}", .set(json: "9"), ["a"]), "a member was lost")
        #expect(!verify(before, "{\"a\": 9, \"b\": 2, \"c\": 0}", .set(json: "9"), ["a"]), "a member was added")
        #expect(!verify(before, "{\"a\": 9, \"b\": 2,}", .set(json: "9"), ["a"]), "a trailing comma")
        #expect(!verify(before, "{\"a\": 9, \"a\": 9, \"b\": 2}", .set(json: "9"), ["a"]), "a duplicate")
        #expect(!verify(before, "{\"a\": 9, \"b\": 2} x", .set(json: "9"), ["a"]), "text after the root")
        #expect(!verify(before, "[9]", .set(json: "9"), ["a"]), "a root array")
        #expect(!verify(before, "", .set(json: "9"), ["a"]), "an empty result")
        #expect(!verify("not json", "{\"a\": 9}", .set(json: "9"), ["a"]), "an unparsable before")
        #expect(!verify(before, before, .set(json: "9"), ["a"]), "the change was not made")
        #expect(!verify(before, "{\"a\": 9, \"b\": 2}", .set(json: "9 9"), ["a"]), "the change is not one value")
        #expect(verify("{\"a\": 1}", "{\"a\": 1,\n  \"b\": {\"c\": 2}}", .set(json: "2"), ["b", "c"]), "a created parent")
        #expect(!verify("{\"a\": 1}", "{\"a\": 1, \"b.c\": 2}", .set(json: "2"), ["b", "c"]), "a dotted key is not a path")
    }

    @Test func aRemoveIsVerifiedAgainstTheTree() {
        #expect(verify("{\"a\": 1, \"b\": 2}", "{\"b\": 2}", .remove, ["a"]))
        #expect(verify("{\"a\": 1}", "{}", .remove, ["a"]))
        #expect(verify("{\"a\": 1}", "{\"a\": 1}", .remove, ["zz"]), "removing what is not there")
        #expect(!verify("{\"a\": 1, \"b\": 2}", "{\"a\": 1}", .remove, ["a"]), "the wrong member")
        #expect(!verify("{\"a\": 1, \"b\": 2}", "{\"a\": 1, \"b\": 2}", .remove, ["a"]), "nothing removed")
        #expect(!verify("{\"a\": 1, \"b\": 2}", "{}", .remove, ["a"]), "too much removed")
        #expect(verify("{\"e\": {\"x\": 1, \"y\": 2}}", "{\"e\": {\"y\": 2}}", .remove, ["e", "x"]))
    }

    @Test func aByteOrderMarkMustBeKept() {
        #expect(verify("\u{FEFF}{\"a\": 1}", "\u{FEFF}{\"a\": 2}", .set(json: "2"), ["a"]))
        #expect(!verify("\u{FEFF}{\"a\": 1}", "{\"a\": 2}", .set(json: "2"), ["a"]), "dropped")
        #expect(!verify("{\"a\": 1}", "\u{FEFF}{\"a\": 2}", .set(json: "2"), ["a"]), "added")
    }

    @Test func anEmptyBeforeIsAnEmptyObject() {
        #expect(verify("", "{\n  \"k\": 1\n}\n", .set(json: "1"), ["k"]))
        #expect(verify("", "{\"k\": {\"j\": 1}}", .set(json: "1"), ["k", "j"]))
        #expect(!verify("", "{\"k\": 2}", .set(json: "1"), ["k"]))
    }

    @Test func everyChangeOnEveryLayoutVerifies() throws {
        let documents = [
            "", "{}", "{\n}\n", "\u{FEFF}{\n  \"a\": 1\n}\n", "{\"a\":1,\"l\":[\"x\"],\"e\":{\"K\":\"v\"}}",
            "{\r\n\t\"a\": 1,\r\n\t\"l\": [\r\n\t\t\"x\",\r\n\t\t\"y\"\r\n\t],\r\n\t\"e\": {\r\n\t\t\"K\": \"v\"\r\n\t}\r\n}\r\n",
            "{ \"a\": 1, \"l\": [ \"x\" ], \"e\": { \"K\": \"v\" } }", "{\n  \"a\": 1e400,\n  \"l\": [],\n  \"e\": {}\n}\n",
            "{\n  \"a\": 12345678901234567890, \"l\": [\"x\", 1, null], \"e\": {\"K\": {\"d\": [1]}}\n}\n",
        ]
        let paths = [["a"], ["new"], ["l"], ["e"], ["e", "K"], ["e", "new"], ["p", "q"], ["p", "q", "r"], ["a.b"], ["l", "z"]]
        let changes: [Edit.Change] = [
            .set(json: "true"), .set(json: "{\"n\": [1, 2e400]}"), .set(json: "\"é\""), .remove, .appendString("x"),
            .appendString("new \"item\""), .removeString("x"), .removeString("nothing"),
        ]
        var applied = 0
        for document in documents {
            for path in paths {
                for change in changes {
                    guard let after = try? Edit.apply(change, at: path, to: Data(document.utf8)) else { continue }
                    applied += 1
                    #expect(Edit.verify(before: Data(document.utf8), after: after, change: change, at: path),
                            "\(document.debugDescription) \(path) \(change) -> \(String(decoding: after, as: UTF8.self).debugDescription)")
                }
            }
        }
        #expect(applied > 200)
    }
}
