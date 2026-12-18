import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// Marker lines: `CODELINE_` text is code and must never reach the tail, `PROSE_` text is prose.

/// A message as the app receives it from the hook: the real cut of `HookDialect`, so the join and its offset are
/// the production ones.
private func received(_ message: String) throws -> String {
    let event = try #require(HookDialect.claudeV1.event(from: ["session_id": "s1", "hook_event_name": "Stop",
                                                                "last_assistant_message": message]))
    return try #require(event["last_assistant_message"] as? String)
}

/// Lines of `marker`-numbered filler, each `width` characters plus its line break.
private func filler(_ marker: String, characters: Int) -> String {
    guard characters > 0 else { return "" }
    var out = "", index = 0
    var remaining = characters
    while remaining > 0 {
        let width = remaining >= 100 ? 50 : remaining
        let stem = "\(marker)_\(index)"
        let line = width > stem.count + 1 ? stem + String(repeating: "x", count: width - stem.count - 1) : String(stem.prefix(max(width - 1, 0)))
        out += line + "\n"
        remaining -= width
        index += 1
    }
    return out
}

/// A message over 4,000 characters whose last 2,500 (the tail the hook keeps) are `first` (a piece of a line),
/// then `pad` lines in whatever state the tail starts in, then `content`. The head is plain prose.
private func cutMessage(first: String, pad: String, content: [String]) throws -> String {
    let body = content.joined(separator: "\n")
    let padLength = 2_500 - first.count - 1 - body.count
    try #require(padLength >= 0)
    let tail = first + "\n" + filler(pad, characters: padLength) + body
    try #require(tail.count == 2_500)
    let head = "Intro prose.\n" + filler("PROSE_head", characters: 1_700)
    let message = head + tail
    let kept = try received(message)
    try #require(kept.count == 4_003)
    try #require(kept.hasSuffix(tail))
    return kept
}

private struct Shape: CustomTestStringConvertible {
    let name: String
    let first: String
    let pad: String
    let content: [String]
    let keeps: [String]
    let loses: [String]
    var testDescription: String { name }
}

private let tailShapes: [Shape] = [
    // The tail starts inside a ```md block; the `~~~` line is code, and the block closes at the later ``` line.
    Shape(name: "inside a block holding a tilde fence line", first: "CODELINE_first", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "~~~", "CODELINE_c2", "```", "PROSE_after"], keeps: ["PROSE_after"], loses: []),
    // The tail starts inside a four-backtick block holding a bare three-backtick pair.
    Shape(name: "inside a four-backtick block holding an inner pair", first: "CODELINE_first", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "```", "CODELINE_c2", "```", "CODELINE_c3", "````", "PROSE_after"],
          keeps: ["PROSE_after"], loses: []),
    // The first line is an opening fence line cut from a four-backtick one, so the inner three-backtick pair is code.
    Shape(name: "first line is an opener cut short of its length", first: "```", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "```json", "CODELINE_c2", "```", "CODELINE_c3", "````", "PROSE_after"],
          keeps: ["PROSE_after"], loses: []),
    // Two readings fit and disagree: the tail began in prose before a ```swift block, or inside a block that the
    // closing fence ends. Every line up to that fence is dropped, PROSE_before with it.
    Shape(name: "prose before a block with a language", first: "PROSE_first piece", pad: "PROSE_pad",
          content: ["PROSE_before", "```swift", "CODELINE_c1", "```", "PROSE_after"],
          keeps: ["PROSE_after"], loses: ["PROSE_before"]),
    Shape(name: "the first line is an opening fence", first: "```swift", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "```", "PROSE_after"], keeps: ["PROSE_after"], loses: []),
    Shape(name: "the first line is a bare opening fence", first: "```", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "```", "PROSE_after"], keeps: ["PROSE_after"], loses: []),
    Shape(name: "starts in prose with a balanced block", first: "PROSE_first piece", pad: "PROSE_pad",
          content: ["PROSE_a", "```", "CODELINE_c1", "```", "PROSE_b"], keeps: ["PROSE_a", "PROSE_b"], loses: []),
    Shape(name: "starts in prose with a tilde block", first: "PROSE_first piece", pad: "PROSE_pad",
          content: ["PROSE_a", "~~~", "CODELINE_c1", "~~~", "PROSE_b"], keeps: ["PROSE_a", "PROSE_b"], loses: []),
    Shape(name: "starts inside a block that closes in the tail", first: "CODELINE_first", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "```", "PROSE_a"], keeps: ["PROSE_a"], loses: []),
    Shape(name: "starts inside a tilde block that closes in the tail", first: "CODELINE_first", pad: "CODELINE_pad",
          content: ["CODELINE_c1", "~~~", "PROSE_a"], keeps: ["PROSE_a"], loses: []),
    Shape(name: "two blocks of different marks", first: "PROSE_first piece", pad: "PROSE_pad",
          content: ["PROSE_a", "```", "CODELINE_1", "```", "PROSE_b", "~~~", "CODELINE_2", "~~~", "PROSE_c"],
          keeps: ["PROSE_a", "PROSE_b", "PROSE_c"], loses: []),
    Shape(name: "an indented block", first: "PROSE_first piece", pad: "PROSE_pad",
          content: ["PROSE_a", "   ```", "CODELINE_c1", "   ```", "PROSE_b"], keeps: ["PROSE_a", "PROSE_b"], loses: []),
]

@Suite struct LastMessageFenceShapeTests {
    @Test(arguments: tailShapes)
    fileprivate func aCutTailKeepsNoCodeAndTheProseTheReadingsAgreeOn(_ shape: Shape) throws {
        let tail = try LastMessageTail(message: cutMessage(first: shape.first, pad: shape.pad, content: shape.content))
        #expect(!tail.text.contains("CODELINE"), "\(tail.text)")
        #expect(!tail.text.contains("```") && !tail.text.contains("~~~"))
        let tokens = Set(tail.text.split(separator: " ").map(String.init))
        for marker in shape.keeps { #expect(tokens.contains(marker), "\(marker) lost from \(tail.text)") }
        for marker in shape.loses { #expect(!tokens.contains(marker), "\(marker) kept in \(tail.text)") }
    }

    // A cut that falls on a run of marks inside a line makes the tail's first line look like a fence line.

    @Test func aTailThatBeginsAtARunOfMarksInsideALineOfProseKeepsNoCode() throws {
        // The message was "... Use ``` for blocks" and the cut fell before the backticks: the first line is the
        // end of a prose line, so the later pair is the block that holds SECRET.
        let message = try cutMessage(first: "``` for blocks", pad: "PROSE_pad",
                                     content: ["Prose", "```", "SECRET", "```", "Done."])
        let text = LastMessageTail(message: message).text
        #expect(!text.contains("SECRET"), "\(text)")
        #expect(text.hasSuffix("Prose Done."))
    }

    @Test func aTailThatBeginsAtALongerRunOfMarksInsideALineOfCodeKeepsNoCode() throws {
        // The cut fell inside a three-backtick block, before a four-backtick run in one of its code lines. That
        // first line must not stop the block's real three-backtick closer from being one.
        let message = try cutMessage(first: "````", pad: "CODELINE_pad",
                                     content: ["SECRET_1", "```", "Prose_1", "```swift", "SECRET_2", "```", "Prose_2"])
        let text = LastMessageTail(message: message).text
        #expect(!text.contains("SECRET") && !text.contains("CODELINE"), "\(text)")
        #expect(text.hasSuffix("Prose_2"))
        // Known loss: the readings disagree on Prose_1, so it is dropped with the code.
        #expect(!text.contains("Prose_1"))
    }

    @Test func knownLimitAMessageThatEndsInsideAnUnclosedBlockInACutTailKeepsItsCode() throws {
        // A message that ends inside an unclosed block cannot be told from prose followed by a block: code may be
        // kept, because both readings are judged by where the message ends. Changing this is a decision.
        let message = try cutMessage(first: "PROSE_first piece", pad: "PROSE_pad",
                                     content: ["PROSE_0", "```", "SECRET_1", "SECRET_2"])
        let text = LastMessageTail(message: message).text
        #expect(text.hasSuffix("SECRET_1 SECRET_2"))
        #expect(!text.contains("PROSE_0"))
    }

    @Test func knownLimitAFirstLineThatOpensABlockTheMessageNeverClosesIsReadAsProse() throws {
        // Code lines with no fence after a fence-shaped first line look the same as prose that follows the end
        // of a prose line, and the tail ends outside a block only under that reading, so the code is kept.
        let message = try cutMessage(first: "```swift", pad: "CODELINE_pad", content: ["CODELINE_c1", "CODELINE_c2"])
        #expect(LastMessageTail(message: message).text.hasSuffix("CODELINE_c1 CODELINE_c2"))
        // The same with a block that closes and a second one left open: only the prose reading ends outside, and
        // it takes the first closed pair for a block around PROSE_mid.
        let two = try cutMessage(first: "```swift", pad: "CODELINE_pad",
                                 content: ["CODELINE_c1", "```", "PROSE_mid", "```", "CODELINE_c2"])
        #expect(LastMessageTail(message: two).text.hasSuffix("CODELINE_c1 CODELINE_c2"))
    }

    @Test func anUncutMessageIsReadExactlyFromItsStartSoANestedFenceStaysCode() throws {
        let message = "PROSE_a\n```md\nCODELINE_1\n~~~\nCODELINE_2\n~~~\nCODELINE_3\n```\nPROSE_b\n"
            + "````\nCODELINE_4\n```\nCODELINE_5\n```\nCODELINE_6\n````\nPROSE_c"
        #expect(LastMessageTail(message: message).text == "PROSE_a PROSE_b PROSE_c")
    }

    @Test func anUncutMessageWithAnUnclosedBlockLosesTheBlockOnly() throws {
        let message = "PROSE_a\n~~~\nCODELINE_1\n```\nCODELINE_2\n"
        #expect(LastMessageTail(message: message).text == "PROSE_a")
    }

    @Test func aMessageOfExactlyFourThousandCharactersIsNotCutSoNoLineIsGuessed() throws {
        let body = "PROSE_a\n```swift\nCODELINE_1\n```\nPROSE_b"
        let message = String(repeating: "x", count: 4_000 - body.count - 1) + "\n" + body
        #expect(message.count == 4_000)
        #expect(try received(message) == message)
        let text = LastMessageTail(message: message).text
        #expect(text.hasSuffix("PROSE_a PROSE_b") && !text.contains("CODELINE"))
    }
}

// MARK: - A seeded corpus with the answer known

/// SplitMix64: a fixed seed gives the same corpus on every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private struct TaggedLine {
    let text: String
    let isCode: Bool
    /// True when the line is the opener, closer or an inner fence line of a block: its text is fence markup.
    let isFenceMarkup: Bool
    /// True for a block whose opener has a language, whose body holds a fence line or whose closer is longer than its
    /// opener: shapes a tail that starts in the middle cannot always tell apart from a block that began earlier.
    let blockIsIrregular: Bool
}

private struct CorpusMessage {
    enum Kind { case ordinary, aimed, unclosed }

    let kind: Kind
    let lines: [TaggedLine]
    let text: String
    init(kind: Kind, lines: [TaggedLine]) {
        self.kind = kind
        self.lines = lines
        text = lines.map(\.text).joined(separator: "\n")
    }

    /// A message the model finished: every block is closed and the last line is prose.
    var isWellFormed: Bool { kind != .unclosed }
}

private struct CorpusBuilder {
    var rng: SeededGenerator
    var nextID = 0

    mutating func id() -> Int { defer { nextID += 1 }; return nextID }

    mutating func proseLine() -> TaggedLine {
        if Int.random(in: 0..<12, using: &rng) == 0 { return TaggedLine(text: "", isCode: false, isFenceMarkup: false, blockIsIrregular: false) }
        let words = (0..<Int.random(in: 2...9, using: &rng)).map { _ in
            String((0..<Int.random(in: 2...8, using: &rng)).map { _ in Character(UnicodeScalar(Int.random(in: 97...122, using: &rng))!) })
        }
        let indent = String(repeating: " ", count: Int.random(in: 0..<3, using: &rng))
        let inline = Int.random(in: 0..<5, using: &rng) == 0 ? " `inline`" : ""
        return TaggedLine(text: indent + "PROSE_\(id()) " + words.joined(separator: " ") + inline, isCode: false,
                          isFenceMarkup: false, blockIsIrregular: false)
    }

    mutating func fenceText(mark: Character, length: Int, info: String?) -> String {
        String(repeating: " ", count: Int.random(in: 0...6, using: &rng)) + String(repeating: mark, count: length) + (info.map { " " + $0 } ?? "")
    }

    /// A closed block; `aimed`, when given, is one more line of its body.
    mutating func block(including aimed: String? = nil) -> [TaggedLine] {
        let mark: Character = Bool.random(using: &rng) ? "`" : "~"
        let other: Character = mark == "`" ? "~" : "`"
        let length = Int.random(in: 3...5, using: &rng)
        let info = Int.random(in: 0..<5, using: &rng) < 2 ? ["swift", "md", "sh title=\"a\""].randomElement(using: &rng) : nil
        let nesting = Int.random(in: 0..<3, using: &rng) == 0
        var body: [(String, Bool)] = []
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            switch nesting ? Int.random(in: 0..<8, using: &rng) : 7 {
            case 0:
                body.append((fenceText(mark: other, length: Int.random(in: 3...5, using: &rng), info: Bool.random(using: &rng) ? "x" : nil), true))
            case 1 where length > 3:
                body.append((fenceText(mark: mark, length: Int.random(in: 3..<length, using: &rng), info: Bool.random(using: &rng) ? "x" : nil), true))
            case 2:
                body.append((fenceText(mark: mark, length: Int.random(in: length...5, using: &rng), info: "x"), true))
            default:
                body.append((String(repeating: " ", count: Int.random(in: 0..<5, using: &rng)) + "CODELINE_\(id()) let a = 1", false))
            }
        }
        if let aimed { body.insert((aimed, false), at: Int.random(in: 0...body.count, using: &rng)) }
        let closerLength = length + (Int.random(in: 0..<8, using: &rng) == 0 ? 1 : 0)
        let irregular = info != nil || body.contains { $0.1 } || closerLength != length
        var lines = [TaggedLine(text: fenceText(mark: mark, length: length, info: info), isCode: true, isFenceMarkup: true, blockIsIrregular: irregular)]
        lines += body.map { TaggedLine(text: $0.0, isCode: true, isFenceMarkup: $0.1, blockIsIrregular: irregular) }
        lines.append(TaggedLine(text: fenceText(mark: mark, length: closerLength, info: nil),
                                isCode: true, isFenceMarkup: true, blockIsIrregular: irregular))
        return lines
    }

    private mutating func someLines() -> [TaggedLine] {
        Int.random(in: 0..<25, using: &rng) == 0 ? block() : [proseLine()]
    }

    private static func length(of lines: [TaggedLine]) -> Int { lines.reduce(0) { $0 + $1.text.count + 1 } }

    /// A message the model finished, or one that stops inside a block it never closed.
    mutating func message(atLeast characters: Int, unclosedFinal: Bool = false) -> CorpusMessage {
        var lines: [TaggedLine] = []
        while Self.length(of: lines) < characters { lines += someLines() }
        if unclosedFinal {
            lines += block().dropLast()
            return CorpusMessage(kind: .unclosed, lines: lines)
        }
        // A message ends in prose: the last block, if any, is closed and a prose line follows it.
        lines.append(proseLine())
        return CorpusMessage(kind: .ordinary, lines: lines)
    }

    /// A finished message over 4,000 characters whose cut falls exactly on a run of three to five marks inside a
    /// line, one of prose ("Use ``` for blocks") or of code, so the tail's first line looks like a fence line.
    mutating func aimedMessage() -> CorpusMessage {
        var lines: [TaggedLine] = []
        while Self.length(of: lines) < 1_600 { lines += someLines() }
        let run = String(repeating: Bool.random(using: &rng) ? "`" : "~", count: Int.random(in: 3...5, using: &rng))
        let aim: String, runOffset: Int
        if Bool.random(using: &rng) {
            let lead = "PROSE_\(id()) use "
            aim = lead + run + " for blocks"
            runOffset = lead.count
            lines.append(TaggedLine(text: aim, isCode: false, isFenceMarkup: false, blockIsIrregular: false))
        } else {
            let lead = "CODELINE_\(id()) x "
            aim = lead + run + " y"
            runOffset = lead.count
            lines += block(including: aim)
        }
        func distance() -> Int {
            let index = lines.firstIndex { $0.text == aim }!
            return aim.count - runOffset + Self.length(of: Array(lines[(index + 1)...]))
        }
        while distance() < 2_380 { lines += distance() < 2_000 ? someLines() : [proseLine()] }
        // The last line is prose of the one length that puts the first mark 2,500 characters from the end.
        let width = 2_500 - distance() - 1
        let lead = "PROSE_\(id()) "
        lines.append(TaggedLine(text: lead + String(repeating: "x", count: width - lead.count), isCode: false,
                                isFenceMarkup: false, blockIsIrregular: false))
        return CorpusMessage(kind: .aimed, lines: lines)
    }
}

private func tokens(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

@Suite struct LastMessageFenceCorpusTests {
    /// What the tail should hold when nothing is lost: the flat prose of the lines the hook kept, less the piece
    /// the cut left of the first one, cut to the 1,200-character window. nil when the window reaches the head.
    private func expectedMarkers(_ message: CorpusMessage) -> Set<String>? {
        let start = message.text.count - 2_500
        var offset = 0
        var kept: [String] = []
        for line in message.lines {
            defer { offset += line.text.count + 1 }
            guard !line.isCode, offset > start else { continue }
            kept += tokens(line.text)
        }
        let flat = kept.joined(separator: " ")
        guard flat.count > LastMessageTail.limit + 50 else { return nil }
        let window = tokens(String(flat.suffix(LastMessageTail.limit))).dropFirst()
        return Set(window.filter { $0.hasPrefix("PROSE_") })
    }

    /// True when a block that the tail touches has a language on its opener or a fence line in its body.
    private func tailHasIrregularBlock(_ message: CorpusMessage, from start: Int) -> Bool {
        var offset = 0
        for line in message.lines {
            defer { offset += line.text.count + 1 }
            if offset + line.text.count >= start, line.isCode, line.blockIsIrregular { return true }
        }
        return false
    }

    /// The line the cut fell in.
    private func lineHoldingTailStart(_ message: CorpusMessage) -> TaggedLine? {
        var offset = 0
        let start = message.text.count - 2_500
        for line in message.lines {
            if offset + line.text.count >= start { return line }
            offset += line.text.count + 1
        }
        return nil
    }

    @Test func noCodeReachesTheTailOfAFinishedMessageAndAPlainShapeLosesNoProse() throws {
        var builder = CorpusBuilder(rng: SeededGenerator(state: 0x5EED_F00D))
        var cutCount = 0, aimedCount = 0, unclosedCount = 0, plainCut = 0
        var leaks: [String] = [], wholeMismatches: [String] = [], plainLosses: [String] = []
        for index in 0..<800 {
            let message: CorpusMessage
            switch index % 8 {
            case 5, 6: message = builder.aimedMessage()
            case 7: message = builder.message(atLeast: Int.random(in: 2_500...7_500, using: &builder.rng), unclosedFinal: true)
            default: message = builder.message(atLeast: Int.random(in: 2_500...7_500, using: &builder.rng))
            }
            let tail = LastMessageTail(message: try received(message.text))
            let leaked = tail.text.contains("CODELINE") || tail.text.contains("```") || tail.text.contains("~~~")
            let cut = message.text.count > 4_000

            guard cut else {
                // A message the app receives whole is read exactly from its first line, closed or not.
                let prose = message.lines.filter { !$0.isCode }.flatMap { tokens($0.text) }.joined(separator: " ")
                let expected = prose.count > LastMessageTail.limit ? String(prose.suffix(LastMessageTail.limit)) : prose
                if tail.text != expected { wholeMismatches.append(message.text) }
                continue
            }
            cutCount += 1
            switch message.kind {
            case .aimed: aimedCount += 1
            case .unclosed: unclosedCount += 1
            case .ordinary: break
            }
            // A message that ends inside a block it never closes is the documented limit: not asserted.
            if leaked, message.isWellFormed { leaks.append(message.text) }

            guard message.kind == .ordinary, let expected = expectedMarkers(message) else { continue }
            let start = message.text.count - 2_500
            guard let startLine = lineHoldingTailStart(message), !startLine.isCode,
                  !tailHasIrregularBlock(message, from: start) else { continue }
            plainCut += 1
            if !expected.isSubset(of: Set(tokens(tail.text))) { plainLosses.append(message.text) }
        }
        #expect(cutCount > 400 && aimedCount > 150 && unclosedCount > 30 && plainCut > 50,
                "cut \(cutCount), aimed \(aimedCount), unclosed \(unclosedCount), plain \(plainCut)")
        #expect(leaks.isEmpty, "\(leaks.count) finished messages leaked code")
        #expect(wholeMismatches.isEmpty, "\(wholeMismatches.count) whole messages differ from the exact reading")
        #expect(plainLosses.isEmpty, "\(plainLosses.count) plain-shape tails lost prose")
    }
}
