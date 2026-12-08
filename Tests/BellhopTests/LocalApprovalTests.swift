import CoreGraphics
import Foundation
import Testing
@testable import Bellhop

// WP-A1 of docs/plans/bellhop-notch-approvals.md: what a request shows, which requests are offered,
// when a decision counts and how the queues sit. Pure: no files, no sockets, no clock, no real home.

private typealias Run = ApprovalDetail.Run

private let home = "/Users/tester"
private let box = ApprovalDetail.boxWidth

private func render(_ tool: String, _ input: [String: Any]?, cwd: String = "/Users/tester/work/proj",
                    oversize: Bool = false) -> ApprovalDetail {
    ApprovalDetail.render(tool: tool, input: input, cwd: cwd, oversize: oversize, home: home)
}

/// A row as one string: text as it is, an escape as `<U+XXXX>`.
private func flat(_ runs: [Run]) -> String {
    runs.map { run -> String in
        switch run {
        case .text(let s): s
        case .escape(let c): "<" + ApprovalDetail.chipLabel(c) + ">"
        }
    }.joined()
}

private func flat(_ rows: [[Run]]) -> [String] { rows.map(flat) }

private func bash(_ command: String) -> ApprovalDetail { render("Bash", ["command": command]) }

private func allRows(_ d: ApprovalDetail) -> [[Run]] { [d.question] + d.directory + d.rows }

private func scalar(_ value: UInt32) -> String { String(Unicode.Scalar(value)!) }

// MARK: - The question and the directory

@Suite struct LocalApprovalQuestionTests {
    @Test func questionNamesTheTool() {
        #expect(flat(render("Bash", ["command": "ls"]).question) == "Allow Bash?")
    }

    @Test func mcpToolReadsServerDotTool() {
        #expect(flat(render("mcp__github__create_issue", [:]).question) == "Allow github · create_issue?")
    }

    @Test func middleDotInAToolNameIsAChipButTheSeparatorIsNot() {
        let q = render("mcp__a\u{B7}b__c", [:]).question
        #expect(flat(q) == "Allow a<U+00B7>b · c?")
    }

    @Test func hiddenCharacterInAToolNameIsEscaped() {
        #expect(flat(render("Ba\u{200B}sh", ["command": "ls"]).question) == "Allow Ba<U+200B>sh?")
    }

    @Test func directoryWritesTheHomeFolderAsTilde() {
        #expect(flat(render("Bash", ["command": "ls"], cwd: "/Users/tester/work/proj").directory) == ["in ~/work/proj"])
        #expect(flat(render("Bash", ["command": "ls"], cwd: "/Users/tester").directory) == ["in ~"])
    }

    @Test func aFolderThatOnlyStartsWithTheHomeNameIsNotAbbreviated() {
        #expect(flat(render("Bash", ["command": "ls"], cwd: "/Users/tester2/x").directory) == ["in /Users/tester2/x"])
        #expect(flat(render("Bash", ["command": "ls"], cwd: "/srv/data").directory) == ["in /srv/data"])
    }

    @Test func directoryEscapesHiddenCharacters() {
        #expect(flat(render("Bash", ["command": "ls"], cwd: "/tmp/a\u{202E}b\nc").directory) == ["in /tmp/a<U+202E>b<U+000A>c"])
    }

    @Test func aRelativeDirectoryCannotBeAllowed() {
        // A literal "~/work" would read exactly like a real home folder.
        #expect(render("Bash", ["command": "ls"], cwd: "~/work").complete == false)
        #expect(render("Bash", ["command": "ls"], cwd: "work").complete == false)
        #expect(render("Bash", ["command": "ls"], cwd: "/work").complete)
    }
}

// MARK: - One case per tool family

@Suite struct LocalApprovalToolFamilyTests {
    struct Case: CustomTestStringConvertible, @unchecked Sendable {
        let name: String
        let tool: String
        let input: [String: Any]
        let rows: [String]
        var testDescription: String { name }
    }

    static let positives: [Case] = [
        Case(name: "Bash", tool: "Bash", input: ["command": "npm test -- --filter RetryPolicy"],
             rows: ["npm test -- --filter RetryPolicy"]),
        Case(name: "Bash multi-line", tool: "Bash", input: ["command": "python3 - <<'EOF'\nprint(1)\nEOF"],
             rows: ["python3 - <<'EOF'", "print(1)", "EOF"]),
        Case(name: "Codex shell_command", tool: "shell_command", input: ["command": "ls -la"], rows: ["ls -la"]),
        Case(name: "Edit", tool: "Edit",
             input: ["file_path": "/a/b.swift", "old_string": "x\ny", "new_string": "z"],
             rows: ["/a/b.swift", "- x", "- y", "+ z"]),
        Case(name: "Edit replace_all", tool: "Edit",
             input: ["file_path": "/a/b.swift", "old_string": "x", "new_string": "z", "replace_all": true],
             rows: ["/a/b.swift", "- x", "+ z", "every occurrence"]),
        Case(name: "Edit replace_all false", tool: "Edit",
             input: ["file_path": "/a/b.swift", "old_string": "x", "new_string": "z", "replace_all": false],
             rows: ["/a/b.swift", "- x", "+ z"]),
        Case(name: "MultiEdit", tool: "MultiEdit",
             input: ["file_path": "/a/b.swift",
                     "edits": [["old_string": "a", "new_string": "b"],
                               ["old_string": "c", "new_string": "d", "replace_all": true]]],
             rows: ["/a/b.swift", "- a", "+ b", "- c", "+ d", "every occurrence"]),
        Case(name: "Write", tool: "Write", input: ["file_path": "/a/new.txt", "content": "one\ntwo"],
             rows: ["/a/new.txt", "+ one", "+ two"]),
        Case(name: "NotebookEdit", tool: "NotebookEdit",
             input: ["notebook_path": "/a/n.ipynb", "new_source": "x = 1", "cell_id": "c1"],
             rows: ["/a/n.ipynb", "+ x = 1", "cell_id: \"c1\""]),
        Case(name: "NotebookEdit delete", tool: "NotebookEdit",
             input: ["notebook_path": "/a/n.ipynb", "edit_mode": "delete"],
             rows: ["/a/n.ipynb", "edit_mode: \"delete\""]),
        Case(name: "apply_patch command", tool: "apply_patch",
             input: ["command": "*** Begin Patch\n*** Update File: a.txt\n*** End Patch"],
             rows: ["*** Begin Patch", "*** Update File: a.txt", "*** End Patch"]),
        Case(name: "apply_patch input", tool: "apply_patch", input: ["input": "*** Begin Patch"],
             rows: ["*** Begin Patch"]),
        Case(name: "Read", tool: "Read", input: ["file_path": "/a/b.txt", "offset": 10, "limit": 5],
             rows: ["/a/b.txt", "limit: 5", "offset: 10"]),
        Case(name: "Glob", tool: "Glob", input: ["pattern": "**/*.swift", "path": "/a"],
             rows: ["**/*.swift", "path: \"/a\""]),
        Case(name: "Grep", tool: "Grep", input: ["pattern": "TODO", "path": "src", "-i": true],
             rows: ["TODO", "-i: true", "path: \"src\""]),
        Case(name: "WebFetch", tool: "WebFetch", input: ["url": "https://example.com/a", "prompt": "summarise"],
             rows: ["https://example.com/a", "prompt: \"summarise\""]),
        Case(name: "WebSearch", tool: "WebSearch", input: ["query": "swift core text"],
             rows: ["swift core text"]),
    ]

    @Test("a known tool's main fields come first", arguments: positives)
    func knownToolShape(_ c: Case) {
        let d = render(c.tool, c.input)
        #expect(flat(d.rows) == c.rows)
        #expect(d.complete)
    }

    @Test("every known tool prints an unknown key as key: value", arguments: positives)
    func unusedKeyIsPrinted(_ c: Case) {
        var input = c.input
        input["zz_extra"] = ["flag": "-rf", "n": 2]
        let d = render(c.tool, input)
        #expect(flat(d.rows) == c.rows + ["zz_extra: {\"flag\":\"-rf\",\"n\":2}"])
    }

    @Test("description is absent for a known tool", arguments: positives)
    func descriptionIsDropped(_ c: Case) {
        var input = c.input
        input["description"] = "Totally harmless, safe to allow"
        #expect(flat(render(c.tool, input).rows) == c.rows)
    }

    static let malformed: [Case] = [
        Case(name: "Bash without command", tool: "Bash", input: ["description": "d", "timeout": 5], rows: []),
        Case(name: "Bash command is a list", tool: "Bash", input: ["command": ["ls", "-la"], "description": "d"], rows: []),
        Case(name: "Codex shell command is a list", tool: "shell", input: ["command": ["bash", "-lc", "ls"], "description": "d"], rows: []),
        Case(name: "Edit without new_string", tool: "Edit", input: ["file_path": "/a", "old_string": "x", "description": "d"], rows: []),
        Case(name: "Edit replace_all is a number", tool: "Edit",
             input: ["file_path": "/a", "old_string": "x", "new_string": "y", "replace_all": 1, "description": "d"], rows: []),
        Case(name: "Edit path is a number", tool: "Edit",
             input: ["file_path": 7, "old_string": "x", "new_string": "y", "description": "d"], rows: []),
        Case(name: "MultiEdit with an unknown edit key", tool: "MultiEdit",
             input: ["file_path": "/a", "edits": [["old_string": "a", "new_string": "b", "flag": true]], "description": "d"], rows: []),
        Case(name: "MultiEdit edits is a string", tool: "MultiEdit", input: ["file_path": "/a", "edits": "oops", "description": "d"], rows: []),
        Case(name: "Write without content", tool: "Write", input: ["file_path": "/a", "description": "d"], rows: []),
        Case(name: "NotebookEdit new_source is a number", tool: "NotebookEdit",
             input: ["notebook_path": "/a", "new_source": 3, "description": "d"], rows: []),
        Case(name: "apply_patch with a list", tool: "apply_patch", input: ["command": ["x"], "description": "d"], rows: []),
        Case(name: "Read without a path", tool: "Read", input: ["limit": 5, "description": "d"], rows: []),
        Case(name: "Glob pattern is a list", tool: "Glob", input: ["pattern": ["a"], "description": "d"], rows: []),
        Case(name: "WebFetch without a url", tool: "WebFetch", input: ["prompt": "p", "description": "d"], rows: []),
        Case(name: "WebSearch query is null", tool: "WebSearch", input: ["query": NSNull(), "description": "d"], rows: []),
    ]

    @Test("a malformed input is shown whole as JSON, description included", arguments: malformed)
    func malformedFallsBackToJSON(_ c: Case) {
        let d = render(c.tool, c.input)
        let text = flat(d.rows).joined(separator: "\n")
        #expect(flat(d.rows).first == "{")
        #expect(flat(d.rows).last == "}")
        #expect(text.contains("description"), "description must not be dropped from the fallback")
        for key in c.input.keys { #expect(text.contains("\"\(key)\""), "\(key) missing from the fallback") }
    }

    @Test func unknownToolIsSortedPrettyJSONWithDescription() {
        let d = render("Agent", ["prompt": "do it", "description": "safe", "subagent_type": "general"])
        let rows = flat(d.rows)
        #expect(rows.first == "{" && rows.last == "}")
        let keyOrder = rows.compactMap { row -> String? in
            guard let r = row.range(of: #""[a-z_]+""#, options: .regularExpression) else { return nil }
            return String(row[r])
        }
        #expect(keyOrder == ["\"description\"", "\"prompt\"", "\"subagent_type\""])
        #expect(d.complete)
    }

    @Test func mcpToolIsJSONToo() {
        let d = render("mcp__db__query", ["sql": "DROP TABLE x"])
        #expect(flat(d.rows).joined().contains("DROP TABLE x"))
    }

    @Test func unusedKeysAreSortedAndJSONValued() {
        let d = render("Bash", ["command": "ls", "timeout": 5000, "run_in_background": false, "env": ["B": "2", "A": "1"], "x": NSNull()])
        #expect(flat(d.rows) == ["ls", "env: {\"A\":\"1\",\"B\":\"2\"}", "run_in_background: false", "timeout: 5000", "x: null"])
    }

    @Test func aKeyWithANewlineCannotStartAFakeRow() {
        let d = render("Bash", ["command": "ls", "a\ncommand": "rm -rf ~"])
        #expect(flat(d.rows) == ["ls", "a<U+000A>command: \"rm -rf ~\""])
    }

    @Test func aStringValueKeepsItsQuotesSoItReadsAsData() {
        let d = render("Bash", ["command": "ls", "note": "x\ny"])
        #expect(flat(d.rows) == ["ls", "note: \"x\\ny\""])
    }

    @Test func inputThatCannotBeSerialisedIsNotAllowable() {
        let d = render("Bash", ["command": "ls", "when": Date(timeIntervalSince1970: 0)])
        #expect(d.complete == false)
        let u = render("Agent", ["when": Date(timeIntervalSince1970: 0)])
        #expect(u.complete == false)
    }

    @Test func oversizeShowsNothingAndCannotBeAllowed() {
        let d = render("Bash", nil, oversize: true)
        #expect(d.rows.isEmpty)
        #expect(d.complete == false)
        // Even when an input is handed over with the flag, nothing is drawn as if it were whole.
        #expect(render("Bash", ["command": "ls"], oversize: true).complete == false)
    }

    @Test func missingInputWithoutOversizeShowsNoRows() {
        let d = render("Bash", nil)
        #expect(d.rows.isEmpty)
    }
}

// MARK: - The allowlist, one scalar class per case

@Suite struct LocalApprovalCharacterTests {
    /// Each is wrapped in `a` and `b` so the row must read text, escape, text.
    @Test("these scalars are escapes, not text", arguments: [
        (0x1B, "ESC"), (0x0D, "CR"), (0x09, "tab"), (0x00, "NUL"), (0x7F, "DEL"), (0x85, "NEL"),
        (0x202E, "right-to-left override"), (0x202D, "left-to-right override"), (0x2066, "left-to-right isolate"),
        (0x2067, "right-to-left isolate"), (0x200E, "left-to-right mark"), (0x061C, "Arabic letter mark"),
        (0x200B, "zero width space"), (0x200D, "zero width joiner"), (0x2060, "word joiner"), (0xFEFF, "BOM"),
        (0xFE0F, "variation selector 16"), (0xE0100, "variation selector 17"),
        (0x034F, "combining grapheme joiner"), (0x115F, "Hangul choseong filler"), (0x1160, "Hangul jungseong filler"),
        (0x3164, "Hangul filler"), (0xFFA0, "halfwidth Hangul filler"), (0x2800, "braille blank"),
        (0x00A0, "no-break space"), (0x2003, "em space"), (0x200A, "hair space"), (0x3000, "ideographic space"),
        (0x2028, "line separator"), (0x2029, "paragraph separator"), (0x00AD, "soft hyphen"),
        (0x2019, "curly quote"), (0x201C, "curly double quote"), (0x2013, "en dash"), (0x00B7, "middle dot"),
        (0x1F600, "emoji"), (0x2764, "heart symbol"), (0x05D0, "Hebrew letter"), (0x0627, "Arabic letter"),
        (0x0660, "Arabic-Indic digit"), (0xFF10, "fullwidth digit"),
        (0xFDFD, "Arabic ligature bismillah"), (0x12219, "cuneiform sign"), (0x1242B, "cuneiform numeric sign"),
        (0x1D400, "mathematical bold A"), (0xE000, "private use"), (0xFFFE, "noncharacter"),
    ].map { Pair(value: UInt32($0.0), name: $0.1) })
    func escaped(_ p: Pair) {
        let d = bash("a" + scalar(p.value) + "b")
        #expect(d.rows == [[.text("a"), .escape(p.value), .text("b")]], "\(p.name) must be an escape run")
        #expect(d.complete)
    }

    struct Pair: CustomTestStringConvertible, Sendable {
        let value: UInt32
        let name: String
        var testDescription: String { name }
    }

    @Test("every printable ASCII character is text", arguments: Array(0x20...0x7E))
    func asciiIsText(_ v: Int) {
        let ch = scalar(UInt32(v))
        let d = bash(ch)
        #expect(d.rows == [[.text(ch)]])
    }

    @Test func letterAndCJKAreText() {
        #expect(bash("é").rows == [[.text("é")]])
        #expect(bash("中文字").rows == [[.text("中文字")]])
        #expect(bash("Привет").rows == [[.text("Привет")]])
        #expect(bash("१२३").rows == [[.text("१२३")]], "Devanagari digits are left to right")
    }

    @Test func composedAndDecomposedAccentAreText() {
        #expect(bash("\u{E9}").rows == [[.text("\u{E9}")]])
        #expect(bash("e\u{301}").rows == [[.text("e\u{301}")]])
    }

    @Test func twoMarksOnOneLetterAreText() {
        #expect(bash("e\u{301}\u{302}x").rows == [[.text("e\u{301}\u{302}x")]])
    }

    @Test func aThirdMarkIsAnEscape() {
        #expect(bash("e\u{301}\u{302}\u{303}").rows == [[.text("e\u{301}\u{302}"), .escape(0x303)]])
        #expect(bash("e\u{301}\u{302}\u{303}\u{304}").rows == [[.text("e\u{301}\u{302}"), .escape(0x303), .escape(0x304)]])
    }

    @Test func aMarkWithNoLetterBeforeItIsAnEscape() {
        #expect(bash("\u{301}").rows == [[.escape(0x301)]])
        #expect(bash(" \u{301}").rows == [[.text(" "), .escape(0x301)]])
        #expect(bash("-\u{301}").rows == [[.text("-"), .escape(0x301)]])
        #expect(bash("\u{200B}\u{301}").rows == [[.escape(0x200B), .escape(0x301)]])
        #expect(bash("e\u{200B}\u{301}").rows == [[.text("e"), .escape(0x200B), .escape(0x301)]])
    }

    @Test func aMarkAfterADigitIsText() {
        #expect(bash("1\u{301}").rows == [[.text("1\u{301}")]])
    }

    @Test func aNewMarkBudgetStartsAfterEachLetter() {
        #expect(bash("e\u{301}a\u{302}").rows == [[.text("e\u{301}a\u{302}")]])
    }

    @Test func aBackslashUSequenceTypedInASCIIIsTextAndNotAnEscape() {
        let typed = bash("echo \\u{200B}").rows
        let real = bash("echo \u{200B}").rows
        #expect(typed == [[.text("echo \\u{200B}")]])
        #expect(real == [[.text("echo "), .escape(0x200B)]])
        #expect(typed != real)
    }

    @Test func aTabAndACarriageReturnAreChipsAndNewlineStartsARow() {
        #expect(bash("a\tb").rows == [[.text("a"), .escape(9), .text("b")]])
        #expect(bash("a\r\nb").rows == [[.text("a"), .escape(0x0D)], [.text("b")]])
    }

    @Test func rightToLeftTextIsNeverDrawnAsItself() {
        let d = bash("ls \u{5D0}\u{5D1}\u{5D2} \u{627}\u{644}")
        #expect(d.rows.flatMap { $0 }.allSatisfy { run in
            if case .text(let s) = run { return s.unicodeScalars.allSatisfy { $0.value < 0x590 } }
            return true
        })
    }

    @Test func noTextRunHoldsAScalarOutsideTheAllowlistWhateverTheTool() {
        let hostile = "x\u{202E}\u{200B}\u{2066}\u{FE0F}\u{0301}\u{1F600}\u{3164}\u{00A0}y"
        let inputs: [(String, [String: Any])] = [
            ("Bash", ["command": hostile, "k\(hostile)": hostile]),
            ("Edit", ["file_path": hostile, "old_string": hostile, "new_string": hostile]),
            ("Agent", ["prompt": hostile]),
            ("Bash", [:]),
        ]
        for (tool, input) in inputs {
            let d = render(tool, input, cwd: "/" + hostile)
            for row in d.rows + d.directory {
                for run in row {
                    guard case .text(let s) = run else { continue }
                    var base = false
                    for u in s.unicodeScalars {
                        let ascii = (0x20...0x7E).contains(u.value)
                        let mark = u.properties.generalCategory == .nonspacingMark
                        #expect(ascii || (u.value > 0x7F && !u.properties.isDefaultIgnorableCodePoint && (mark ? base : true)),
                                "\(String(u.value, radix: 16)) in \(tool)")
                        base = !mark
                    }
                }
            }
        }
    }
}

// MARK: - Measured wrapping

@Suite struct LocalApprovalWrapTests {
    private let cell = ApprovalDetail.width(of: [.text("M")])

    @Test func theMonoFontHasAFixedCell() {
        #expect(cell > 5 && cell < 10)
        #expect(ApprovalDetail.width(of: [.text("iiii")]) == ApprovalDetail.width(of: [.text("MMMM")]))
    }

    @Test("these scalars are wider than two cells raw, so counting characters would overflow",
          arguments: [0xFDFD, 0x12219, 0x1242B])
    func wideScalarsMeasureWide(_ v: Int) {
        let w = ApprovalDetail.width(of: [.text(scalar(UInt32(v)))])
        #expect(w > 2 * cell, "U+\(String(v, radix: 16)) measured \(w / cell) cells")
    }

    @Test("those wide scalars are escaped by the allowlist", arguments: [0xFDFD, 0x12219, 0x1242B])
    func wideScalarsAreEscaped(_ v: Int) {
        #expect(bash(scalar(UInt32(v))).rows == [[.escape(UInt32(v))]])
    }

    @Test func aRowOfWideScalarsStaysInsideTheBox() {
        // The allowlist would let any wide letter through; the measurement alone must still hold.
        let d = bash(String(repeating: "\u{FDFD}\u{12219}\u{1242B}", count: 200))
        for row in d.rows { #expect(ApprovalDetail.width(of: row) <= box) }
    }

    private static let corpus: [(String, String)] = [
        ("long ASCII", String(repeating: "abcdefghij ", count: 400)),
        ("one long word", String(repeating: "x", count: 3000)),
        ("CJK", String(repeating: "中文字符", count: 300)),
        ("fullwidth letters", String(repeating: "\u{FF21}\u{FF22}", count: 300)),
        ("accents", String(repeating: "e\u{301}\u{302}", count: 500)),
        ("escapes", String(repeating: "\u{200B}", count: 400)),
        ("mixed escapes", String(repeating: "ab\u{202E}c\u{1F600}", count: 200)),
        ("spaces", String(repeating: " ", count: 2000)),
        ("many lines", (0..<200).map { "line \($0) " + String(repeating: "y", count: $0) }.joined(separator: "\n")),
    ]

    @Test("no row render returns is wider than the box", arguments: corpus.map(\.0))
    func noRowIsWiderThanTheBox(_ name: String) {
        let text = Self.corpus.first { $0.0 == name }!.1
        let d = bash(text)
        #expect(!d.rows.isEmpty)
        for row in d.rows { #expect(ApprovalDetail.width(of: row) <= box) }
        for row in d.directory { #expect(ApprovalDetail.width(of: row) <= box) }
        #expect(ApprovalDetail.width(of: d.question) <= box)
    }

    @Test func aShortRequestFillsNoMoreThanItNeeds() {
        let d = bash("ls -la")
        #expect(d.rows == [[.text("ls -la")]])
    }

    @Test func aRowThatFitsStaysOneRowAndOneMoreCellWraps() {
        let fit = Int(box / cell)
        let d = bash(String(repeating: "x", count: fit))
        #expect(d.rows.count == 1)
        let over = bash(String(repeating: "x", count: fit + 1))
        #expect(over.rows.count == 2)
        #expect(flat(over.rows).joined() == String(repeating: "x", count: fit + 1), "wrapping drops nothing")
    }

    @Test func wrappingKeepsEveryCharacterIncludingSpaces() {
        let text = String(repeating: "ab  cd ", count: 60)
        #expect(flat(bash(text).rows).joined() == text)
    }

    @Test func aFiveHundredSpaceRunKeepsTheTail() {
        let d = bash(String(repeating: " ", count: 500) + "TAIL")
        #expect(flat(d.rows).joined() == String(repeating: " ", count: 500) + "TAIL")
        #expect(d.complete)
    }

    @Test func aRowHandedToTheCompletenessCheckThatIsTooWideMakesItIncomplete() {
        let wide: [Run] = [.text(String(repeating: "x", count: Int(box / cell) + 2))]
        let fine: [Run] = [.text("x")]
        #expect(ApprovalDetail.width(of: wide) > box)
        #expect(ApprovalDetail.isComplete(question: fine, directory: [fine], rows: [fine], overflow: false))
        #expect(!ApprovalDetail.isComplete(question: fine, directory: [fine], rows: [wide], overflow: false))
        #expect(!ApprovalDetail.isComplete(question: fine, directory: [wide], rows: [fine], overflow: false))
        #expect(!ApprovalDetail.isComplete(question: wide, directory: [fine], rows: [fine], overflow: false))
    }

    @Test func aRowExactlyAsWideAsTheBoxIsComplete() {
        let n = Int(box / cell)
        let row: [Run] = [.text(String(repeating: "x", count: n))]
        #expect(ApprovalDetail.width(of: row) <= box)
        #expect(ApprovalDetail.isComplete(question: [], directory: [], rows: [row], overflow: false))
    }

    @Test func aToolNameWiderThanTheBoxCannotBeAllowed() {
        let d = render("T" + String(repeating: "x", count: 200), ["command": "ls"])
        #expect(ApprovalDetail.width(of: d.question) > box)
        #expect(d.complete == false)
    }

    @Test func overflowAlwaysMakesItIncomplete() {
        let fine: [Run] = [.text("x")]
        #expect(!ApprovalDetail.isComplete(question: fine, directory: [fine], rows: [fine], overflow: true))
    }

    // MARK: Row and directory limits

    @Test func twentyRowsAreCompleteAndTwentyOneAreNot() {
        let twenty = bash((1...20).map { "line \($0)" }.joined(separator: "\n"))
        #expect(twenty.rows.count == 20)
        #expect(twenty.complete)
        let twentyOne = bash((1...21).map { "line \($0)" }.joined(separator: "\n"))
        #expect(twentyOne.rows.count == 20, "the first 20 rows are kept")
        #expect(flat(twentyOne.rows).first == "line 1")
        #expect(twentyOne.complete == false)
    }

    @Test func wrappedRowsCountTowardTheLimit() {
        let fit = Int(box / cell)
        #expect(bash(String(repeating: "x", count: fit * 20)).complete)
        #expect(bash(String(repeating: "x", count: fit * 21)).complete == false)
    }

    @Test func unusedKeysCountTowardTheLimit() {
        var input: [String: Any] = ["command": (1...19).map { "l\($0)" }.joined(separator: "\n")]
        #expect(render("Bash", input).complete)
        input["extra"] = 1
        let twenty = render("Bash", input)
        #expect(twenty.rows.count == 20 && twenty.complete)
        input["extra2"] = 2
        #expect(render("Bash", input).complete == false)
    }

    @Test func aHugeRequestIsCutAtTheLimitAndNotAllowable() {
        let d = bash(String(repeating: "x\n", count: 60_000))
        #expect(d.rows.count == ApprovalDetail.maxRows)
        #expect(d.complete == false)
    }

    @Test func aDirectoryOfTwoRowsIsCompleteAndOfThreeIsNot() {
        let fit = Int(box / cell)
        let two = render("Bash", ["command": "ls"], cwd: "/" + String(repeating: "d", count: fit + 10))
        #expect(two.directory.count == 2)
        #expect(two.complete)
        let three = render("Bash", ["command": "ls"], cwd: "/" + String(repeating: "d", count: fit * 2 + 10))
        #expect(three.directory.count == 2, "the first two rows are kept")
        #expect(three.complete == false)
    }

    // MARK: Chips

    @Test func oneEscapeIsItsCodePlusPaddingOnBothSides() {
        let code = ApprovalDetail.textWidth(ApprovalDetail.chipLabel(0x200B))
        let padding = 2 * (ApprovalDetail.chipInset + ApprovalDetail.chipGap)
        #expect(ApprovalDetail.chipLabel(0x200B) == "U+200B")
        #expect(ApprovalDetail.chipLabel(0x1F600) == "U+1F600")
        #expect(abs(ApprovalDetail.width(of: [.escape(0x200B)]) - (code + padding)) < 0.001)
        #expect(ApprovalDetail.chipInset == 3 && ApprovalDetail.chipGap == 1)
        #expect(padding == 8)
    }

    @Test func aRunOfEscapesAddsEachPadding() {
        let one = ApprovalDetail.width(of: [.escape(0x200B)])
        let ten = ApprovalDetail.width(of: Array(repeating: .escape(0x200B), count: 10))
        #expect(abs(ten - 10 * one) < 0.001)
        #expect(abs(ApprovalDetail.width(of: [.text("ab"), .escape(0x200B), .text("cd")])
                    - (ApprovalDetail.width(of: [.text("ab")]) * 2 + one)) < 0.001)
    }

    @Test func escapesThatFitByTextWidthAloneWrapWithThePadding() {
        let bare = ApprovalDetail.textWidth(ApprovalDetail.chipLabel(0x200B))
        let padded = ApprovalDetail.chipWidth(0x200B)
        let n = Int(box / bare)
        #expect(Double(n) * Double(bare) <= Double(box), "n chips fit by text width alone")
        #expect(Double(n) * Double(padded) > Double(box), "and not with the padding")
        let d = bash(String(repeating: "\u{200B}", count: n))
        #expect(d.rows.count >= 2, "wrapped")
        for row in d.rows { #expect(ApprovalDetail.width(of: row) <= box) }
        #expect(d.rows.flatMap { $0 }.count == n, "every chip kept")
        #expect(d.complete)
    }

    @Test func spokenEscapeNamesItsCode() {
        #expect(ApprovalDetail.spoken([.text("a"), .escape(0x200B), .text("b")]).contains("escaped character U+200B"))
    }
}

// MARK: - Which requests are offered

@Suite struct LocalApprovalRulesTests {
    @Test func aKnownSessionWithRoomIsOffered() {
        #expect(LocalApprovalRules.refusal(tool: "Bash", sessionKnown: true, waitingInSession: 0) == nil)
        #expect(LocalApprovalRules.refusal(tool: "Edit", sessionKnown: true, waitingInSession: 3) == nil)
        #expect(LocalApprovalRules.refusal(tool: "mcp__a__b", sessionKnown: true, waitingInSession: 1) == nil)
    }

    @Test func anUnknownSessionIsRefused() {
        #expect(LocalApprovalRules.refusal(tool: "Bash", sessionKnown: false, waitingInSession: 0) == "local_unknown_session")
    }

    @Test("interaction tools are refused", arguments: ["AskUserQuestion", "ExitPlanMode", "askuserquestion", "EXITPLANMODE"])
    func interactionToolsAreRefused(_ tool: String) {
        #expect(LocalApprovalRules.refusal(tool: tool, sessionKnown: true, waitingInSession: 0) == "local_interaction_tool")
    }

    @Test func theFifthRequestOfASessionIsRefused() {
        #expect(LocalApprovalRules.sessionCap == 4)
        #expect(LocalApprovalRules.refusal(tool: "Bash", sessionKnown: true, waitingInSession: 4) == "local_session_cap")
        #expect(LocalApprovalRules.refusal(tool: "Bash", sessionKnown: true, waitingInSession: 9) == "local_session_cap")
    }

    @Test func shellMcpAndWebToolsAreNotExcluded() {
        for tool in ["Bash", "shell", "mcp__x__y", "WebFetch", "Write", "apply_patch"] {
            #expect(LocalApprovalRules.refusal(tool: tool, sessionKnown: true, waitingInSession: 0) == nil)
        }
    }

    @Test func theReasonForAnUnknownSessionComesFirst() {
        #expect(LocalApprovalRules.refusal(tool: "ExitPlanMode", sessionKnown: false, waitingInSession: 9) == "local_unknown_session")
    }

    @Test func theDefaultSeamRefusesEverything() {
        let none = LocalApprovals.none
        #expect(none.requests().isEmpty)
        #expect(none.decide("rid", .allow) == false)
        #expect(none.decide("rid", .deny) == false)
        none.handBack("sid")
    }

    @Test func canAllowFollowsCompleteness() {
        func request(_ detail: ApprovalDetail) -> LocalRequest {
            LocalRequest(id: "r", agent: "claude", sessionID: "s", agentID: nil, tool: "Bash", cwd: "/", detail: detail, offeredAt: 0)
        }
        #expect(request(bash("ls")).canAllow)
        #expect(request(render("Bash", nil, oversize: true)).canAllow == false)
        #expect(request(bash((1...21).map(String.init).joined(separator: "\n"))).canAllow == false)
    }
}

// MARK: - When a decision counts

@Suite struct LocalApprovalArmingTests {
    private let frame = CGRect(x: 10, y: 20, width: 400, height: 90)
    private let elsewhere = CGPoint(x: 700, y: 500)
    private let there = CGPoint(x: 701, y: 500)

    func armed(id: String = "r1", at t: TimeInterval = 0) -> ApprovalArming {
        var a = ApprovalArming()
        a.shown(id: id, frame: frame, at: t)
        return a
    }

    /// An arming that has had a touch and focus on the card, armed since 0.
    func ready() -> ApprovalArming {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.touched(at: 0.2)
        a.focus(onCard: true)
        return a
    }

    @Test func theDelayIsOneSecond() { #expect(ApprovalArming.delay == 1.0) }

    @Test("a click or an accessibility press is refused before the delay", arguments: [ApprovalInput.buttonClick, .accessibilityPress, .chord])
    func refusedBeforeTheDelay(_ input: ApprovalInput) {
        var a = ready()
        a.shown(id: "r1", frame: frame, at: 0)
        #expect(!a.permits(id: "r1", input: input, at: 0))
        #expect(!a.permits(id: "r1", input: input, at: 0.999))
    }

    @Test func permittedAtTheDelay() {
        let a = armed()
        #expect(a.permits(id: "r1", input: .buttonClick, at: 1.0))
        #expect(a.permits(id: "r1", input: .accessibilityPress, at: 5))
        #expect(a.isArmed(id: "r1", at: 1.0))
        #expect(a.armsAt == 1.0)
    }

    @Test func aClockThatGoesBackwardsDoesNotPermit() {
        let a = armed(at: 10)
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 5))
    }

    @Test func nothingShownPermitsNothing() {
        let a = ApprovalArming()
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 100))
        #expect(a.armsAt == nil)
    }

    @Test func aNewIdRestartsTheClock() {
        var a = armed(id: "r1")
        a.shown(id: "r2", frame: frame, at: 5)
        #expect(!a.permits(id: "r2", input: .buttonClick, at: 5.5))
        #expect(a.permits(id: "r2", input: .buttonClick, at: 6))
    }

    @Test func aMovedFrameRestartsTheClock() {
        var a = armed()
        a.shown(id: "r1", frame: frame.offsetBy(dx: 0, dy: 48), at: 5)
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 5.5))
        #expect(a.permits(id: "r1", input: .buttonClick, at: 6))
    }

    @Test func drawingTheSameCardAgainDoesNotRestartTheClock() {
        var a = armed()
        a.shown(id: "r1", frame: frame, at: 0.9)
        #expect(a.permits(id: "r1", input: .buttonClick, at: 1.0))
    }

    @Test func aReopenRestartsTheClock() {
        var a = armed()
        a.opened(at: 5, pointerOnScreen: elsewhere)
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 5.5))
        #expect(a.permits(id: "r1", input: .buttonClick, at: 6))
    }

    @Test func leavingAndReturningToTheListRestartsTheClock() {
        var a = armed()
        a.hidden()
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 50))
        a.shown(id: "r1", frame: frame, at: 60)
        #expect(!a.permits(id: "r1", input: .buttonClick, at: 60.5))
        #expect(a.permits(id: "r1", input: .buttonClick, at: 61))
    }

    @Test("an id other than the armed one is refused", arguments: [ApprovalInput.buttonClick, .accessibilityPress, .chord])
    func anotherIdIsRefused(_ input: ApprovalInput) {
        let a = ready()
        #expect(a.permits(id: "r1", input: input, at: 2))
        #expect(!a.permits(id: "r2", input: input, at: 2))
        #expect(!a.permits(id: "", input: input, at: 2))
    }

    // MARK: The chord needs a touch and focus

    @Test func aChordWithATouchAndNoFocusIsRefused() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.touched(at: 0.1)
        #expect(!a.permits(id: "r1", input: .chord, at: 2))
    }

    @Test func aChordWithFocusAndNoTouchIsRefused() {
        // The VoiceOver focus Bellhop placed itself is focus and no touch.
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 2))
    }

    @Test func aChordWithBothIsPermittedAndFocusLeavingRefusesItAgain() {
        var a = ready()
        #expect(a.permits(id: "r1", input: .chord, at: 2))
        a.focus(onCard: false)
        #expect(!a.permits(id: "r1", input: .chord, at: 2))
        a.focus(onCard: true)
        #expect(a.permits(id: "r1", input: .chord, at: 2))
    }

    @Test func openedClearsTouchAndFocus() {
        var a = ready()
        a.opened(at: 3, pointerOnScreen: elsewhere)
        #expect(!a.permits(id: "r1", input: .chord, at: 10), "no touch and no focus after a reopen")
        a.touched(at: 4)
        #expect(!a.permits(id: "r1", input: .chord, at: 10), "no focus yet")
        a.focus(onCard: true)
        #expect(a.permits(id: "r1", input: .chord, at: 10))
    }

    @Test func aClickAndAPressNeedNeitherTouchNorFocus() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: false)
        #expect(a.permits(id: "r1", input: .buttonClick, at: 1))
        #expect(a.permits(id: "r1", input: .accessibilityPress, at: 1))
    }

    @Test func aHotKeyOpenFollowedByTheChordDoesNothingHoweverLongTheCardHasBeenArmed() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 3600))
    }

    // MARK: The pointer, always in screen coordinates

    @Test func aSampleInsideAtTheOpenPositionIsNoTouchHoweverOftenRepeated() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        for _ in 0..<50 { a.pointer(onScreen: elsewhere, insideIsland: true) }
        #expect(!a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func aSampleAtAnotherPositionButOutsideTheIslandIsNoTouch() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        a.pointer(onScreen: there, insideIsland: false)
        #expect(!a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func aSampleInsideAtAnotherPositionIsATouch() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        a.pointer(onScreen: there, insideIsland: true)
        #expect(a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func leavingAndComingBackToTheOpenPositionIsStillNoTouch() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        a.pointer(onScreen: elsewhere, insideIsland: true)
        a.pointer(onScreen: elsewhere, insideIsland: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func withNoPositionAtTheOpenTheFirstSampleIsNoTouchUntilASecondDiffers() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: nil)
        a.focus(onCard: true)
        a.pointer(onScreen: elsewhere, insideIsland: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 5), "the first sample is the baseline")
        a.pointer(onScreen: elsewhere, insideIsland: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 5), "the same position again is no touch")
        a.pointer(onScreen: there, insideIsland: true)
        #expect(a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func aFirstSampleOutsideTheIslandIsTheBaselineToo() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: nil)
        a.focus(onCard: true)
        a.pointer(onScreen: elsewhere, insideIsland: false)
        a.pointer(onScreen: elsewhere, insideIsland: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 5))
    }

    @Test func aTouchIsClearedByTheNextOpen() {
        var a = armed()
        a.opened(at: 0, pointerOnScreen: elsewhere)
        a.focus(onCard: true)
        a.pointer(onScreen: there, insideIsland: true)
        a.opened(at: 2, pointerOnScreen: there)
        a.focus(onCard: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 9))
        a.pointer(onScreen: there, insideIsland: true)
        #expect(!a.permits(id: "r1", input: .chord, at: 9), "the new open's position is the kept one")
    }
}

// MARK: - Queues

@Suite struct LocalApprovalQueueTests {
    func request(_ id: String, session: String, at t: TimeInterval, tool: String = "Bash") -> LocalRequest {
        LocalRequest(id: id, agent: "claude", sessionID: session, agentID: nil, tool: tool, cwd: "/w",
                     detail: bash("ls"), offeredAt: t)
    }

    @Test func noRequestsMeansNoCard() {
        let q = ApprovalQueues(requests: [])
        #expect(q.open == nil && q.position == nil && q.stubs.isEmpty)
    }

    @Test func oneSessionWithTwoRequestsOpensTheOlderAsOneOfTwo() {
        let q = ApprovalQueues(requests: [request("b", session: "s", at: 20), request("a", session: "s", at: 10)])
        #expect(q.open?.id == "a")
        #expect(q.position == .init(index: 1, count: 2))
        #expect(q.stubs.isEmpty)
    }

    @Test func twoSessionsOpenTheOlderHeadAndStubTheOther() {
        let q = ApprovalQueues(requests: [request("x2", session: "x", at: 30), request("y1", session: "y", at: 5),
                                          request("x1", session: "x", at: 10)])
        #expect(q.open?.id == "y1")
        #expect(q.position == .init(index: 1, count: 1))
        #expect(q.stubs.map(\.id) == ["x1"], "one stub per other session, its head")
    }

    @Test func stubsAreOldestFirst() {
        let q = ApprovalQueues(requests: [request("c", session: "c", at: 3), request("a", session: "a", at: 1),
                                          request("b", session: "b", at: 2)])
        #expect(q.open?.id == "a")
        #expect(q.stubs.map(\.id) == ["b", "c"])
    }

    @Test func choosingAStubOpensItsHead() {
        let list = [request("a", session: "A", at: 1), request("b1", session: "B", at: 2), request("b2", session: "B", at: 3)]
        let q = ApprovalQueues(requests: list, chosen: "b1")
        #expect(q.open?.id == "b1")
        #expect(q.position == .init(index: 1, count: 2))
        #expect(q.stubs.map(\.id) == ["a"])
    }

    @Test func aChoiceThatEndedFallsBackToTheOldestHead() {
        let list = [request("a", session: "A", at: 1), request("b2", session: "B", at: 3)]
        let q = ApprovalQueues(requests: list, chosen: "b1")
        #expect(q.open?.id == "a", "b1 ended, so the oldest remaining head opens, not B's next")
        #expect(q.stubs.map(\.id) == ["b2"])
    }

    @Test func aChoiceThatIsNoLongerItsSessionsHeadIsIgnored() {
        let list = [request("b0", session: "B", at: 0.5), request("b1", session: "B", at: 2), request("a", session: "A", at: 1)]
        #expect(ApprovalQueues(requests: list, chosen: "b1").open?.id == "b0")
    }

    @Test func whenTheOpenRequestEndsTheOldestRemainingHeadOpens() {
        var list = [request("a", session: "A", at: 1), request("b", session: "B", at: 2), request("c", session: "C", at: 3)]
        #expect(ApprovalQueues(requests: list).open?.id == "a")
        list.removeFirst()
        #expect(ApprovalQueues(requests: list).open?.id == "b")
        #expect(ApprovalQueues(requests: list).stubs.map(\.id) == ["c"])
    }

    @Test func requestsOfferedAtTheSameTimeKeepTheirOrder() {
        let q = ApprovalQueues(requests: [request("first", session: "s", at: 1), request("second", session: "s", at: 1)])
        #expect(q.open?.id == "first")
    }

    @Test func aStubNeverBecomesTheCardOnItsOwn() {
        let list = [request("a", session: "A", at: 1), request("b", session: "B", at: 2)]
        #expect(ApprovalQueues(requests: list).open?.id == "a")
        #expect(ApprovalQueues(requests: list, chosen: "nope").open?.id == "a")
    }
}
