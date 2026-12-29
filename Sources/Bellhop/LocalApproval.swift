import AppKit
import BellhopSupport
import CoreText
import Foundation

// What a local approval card shows and when a decision counts.
//
// Pure: no I/O, no `UserDefaults`, no view. The one system call is Core Text measuring text in
// `ApprovalDetail.font`. The safety rule of the whole file: when anything is unsure, the request
// can still be denied or answered in the terminal, but it cannot be allowed (`canAllow`).

// MARK: - What a request shows

/// Everything on the card that says what is being allowed, built from the waiter's own request
/// line and nothing else. Only an allowlist of characters is drawn as itself; every other
/// scalar is an escape that the view draws as a chip. Every row is wrapped by its measured width
/// in `font` and is forced left to right, in the measurement and in the view.
struct ApprovalDetail: Equatable {
    /// One piece of a row. (Nested because `Run` is the name of the process runner.)
    enum Run: Equatable {
        /// Drawn as itself: printable ASCII, left-to-right letters and digits, and up to two
        /// combining marks after one.
        case text(String)
        /// A field's name, with its colon and space, which the view draws in a Theme grey. It is made
        /// only from an input's key, so a line of a command that reads like a field does not look like
        /// one.
        case label(String)
        /// A scalar that is not drawn as itself; the view draws a chip with its code.
        case escape(UInt32)
        /// The first run of a row that is the rest of a line that did not fit: the view draws
        /// `wrapGlyph` in a Theme grey. A real newline starts a row without it, so a wrapped line
        /// can never pass for a new command.
        case wrap
    }

    /// `Allow <tool>?` on one row. Drawn in `font`: `isComplete` measures it there.
    let question: [Run]
    /// `in <cwd>`, the home folder written `~`, on at most two rows.
    let directory: [[Run]]
    /// The detail box: one row per drawn line, at most `maxRows`.
    let rows: [[Run]]
    /// True only when the request is shown whole: nothing cut, nothing wider than the box.
    /// `LocalRequest.canAllow` is this flag.
    let complete: Bool

    // MARK: Constants shared by the measurement and the view

    static let fontSize: CGFloat = 10.5
    /// The mono face and size the view draws every row in. The view uses `Font(ApprovalDetail.font)`.
    static let font: NSFont = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
    /// The widest a row may be: the detail box's inner width inside the 560 pt island.
    static let boxWidth: CGFloat = 464
    /// As many rows as fit `ApprovalLayout.maxDetailHeight`, so a smaller row gives more rows and
    /// never a taller card.
    static let maxRows = Int(ApprovalLayout.maxDetailHeight / ApprovalLayout.rowHeight)
    static let maxDirectoryRows = 2
    /// An escape chip is its code in `font`, `chipInset` of padding inside the cap and `chipGap`
    /// outside it, on each side. `width(of:)` adds them and the view draws with the same two
    /// constants, so a row of chips cannot measure as fitting and draw wider.
    static let chipInset: CGFloat = 3
    static let chipGap: CGFloat = 1
    /// The mark at the start of a continuation row, and the gap after it. Part of the row's width.
    static let wrapGlyph = "\u{21B3}"
    static let wrapGap: CGFloat = 4

    /// The code a chip shows, and what VoiceOver says after "escaped character".
    static func chipLabel(_ code: UInt32) -> String { String(format: "U+%04X", code) }

    /// A row as VoiceOver reads it: text as it is, a field's name after "field", each escape as
    /// "escaped character U+200B".
    static func spoken(_ runs: [Run]) -> String {
        var named = false
        return runs.map { run -> String in
            switch run {
            case .text(let s): return s
            case .label(let s):
                // An escape splits a name into two runs; it is still one field.
                defer { named = true }
                return named ? s : "field " + s
            case .escape(let c): return " escaped character \(chipLabel(c)) "
            case .wrap: return " continued "
            }
        }.joined()
    }

    // MARK: Measuring

    private static let writingDirection = NSAttributedString.Key(kCTWritingDirectionAttributeName as String)

    /// The width of `text` in `font`, left to right whatever it holds (a left-to-right override).
    static func textWidth(_ text: String) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed(text)), nil, nil, nil))
    }

    private static func attributed(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font,
            writingDirection: [NSNumber(value: CTWritingDirection.leftToRight.rawValue | 2)],
        ])
    }

    /// The width of a row as the view draws it: each text run through Core Text, each escape as its
    /// code plus the chip padding on both sides.
    static func width(of runs: [Run]) -> CGFloat {
        runs.reduce(0) { total, run in
            switch run {
            case .text(let s), .label(let s): total + textWidth(s)
            case .escape(let c): total + chipWidth(c)
            case .wrap: total + wrapWidth
            }
        }
    }

    static var wrapWidth: CGFloat { textWidth(wrapGlyph) + wrapGap }

    /// Where a row draws, left to right: the advance and the ink of every text run, so a glyph
    /// that reaches past its advance (or a mark that reaches left of the start) is seen.
    static func extent(of runs: [Run]) -> ClosedRange<CGFloat> {
        var x: CGFloat = 0
        var low: CGFloat = 0
        var high: CGFloat = 0
        for run in runs {
            switch run {
            case .text(let s), .label(let s):
                let line = CTLineCreateWithAttributedString(attributed(s))
                let ink = CTLineGetImageBounds(line, nil)
                if !ink.isNull, !ink.isEmpty {
                    low = min(low, x + ink.minX)
                    high = max(high, x + ink.maxX)
                }
                x += CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            case .escape(let c): x += chipWidth(c)
            case .wrap: x += wrapWidth
            }
            high = max(high, x)
        }
        return low...high
    }

    /// How far a glyph's ink may reach past [0, boxWidth]: the rounding of a letter's side
    /// bearing, not a glyph that is drawn outside its cell.
    static let inkSlack: CGFloat = 0.5

    /// A row fits when both its advance and its ink lie inside [0, boxWidth].
    static func fits(_ runs: [Run]) -> Bool {
        let e = extent(of: runs)
        return e.lowerBound >= -inkSlack && e.upperBound <= boxWidth + inkSlack
            && width(of: runs) <= boxWidth
    }

    static func chipWidth(_ code: UInt32) -> CGFloat {
        textWidth(chipLabel(code)) + 2 * (chipInset + chipGap)
    }

    /// The completeness check, run on rows after layout: every row measured once more, whole.
    /// `overflow` is any cut already made (more than `maxRows` rows, a directory of more than two
    /// rows, an oversize request, a directory that is not absolute, an unreadable input).
    static func isComplete(question: [Run], directory: [[Run]], rows: [[Run]], overflow: Bool) -> Bool {
        guard !overflow, directory.count <= maxDirectoryRows, rows.count <= maxRows else { return false }
        return ([question] + directory + rows).allSatisfy(fits)
    }

    // MARK: Render

    /// Never throws. One field of a readable input can be left out: for Claude Code, a known
    /// tool's `description`, which is the agent's own prose and could be written to persuade. For
    /// every other `agent`, and for nil, it is a row like any other key the tool's shape does not
    /// use, because Codex names the host of a network request only there. Input that is not the
    /// known shape of its tool is shown as sorted, pretty-printed JSON, `description` included,
    /// and an input that cannot be read at all is not allowable. `home` is written `~` at the
    /// front of the directory.
    static func render(tool: String, input: [String: Any]?, cwd: String, oversize: Bool, agent: AgentID? = nil,
                       home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ApprovalDetail {
        var measure = Measurer()
        var overflow = oversize
        // No input at all, and no oversize flag to explain it, is not a request that was shown.
        if input == nil { overflow = true }
        let asciiOnly = isCommandLike(tool: tool, input: input)

        let question = questionRuns(tool, asciiOnly: asciiOnly)

        var directoryBuilder = Builder(limit: maxDirectoryRows, asciiOnly: asciiOnly)
        directoryBuilder.add(prefix: "in ", abbreviated(cwd, home: home), measure: &measure)
        // A directory that does not start at the root (a literal "~/x", say) would read like a real
        // one, so it is not allowable.
        if !cwd.hasPrefix("/") { overflow = true }

        var detail = Builder(limit: maxRows, asciiOnly: asciiOnly)
        if let input, !oversize {
            if !fill(&detail, tool: tool, input: input, agent: agent, measure: &measure) { overflow = true }
        }

        overflow = overflow || detail.overflow || directoryBuilder.overflow
        let complete = isComplete(question: question, directory: directoryBuilder.rows,
                                  rows: detail.rows, overflow: overflow)
        return ApprovalDetail(question: question, directory: directoryBuilder.rows,
                              rows: detail.rows, complete: complete)
    }

    private init(question: [Run], directory: [[Run]], rows: [[Run]], complete: Bool) {
        self.question = question
        self.directory = directory
        self.rows = rows
        self.complete = complete
    }

    private static let commandKeys = ["command", "cmd", "argv", "script", "code", "cmdline", "sql", "query", "shell", "exec"]

    /// A tool that runs a command or code: by name, or by an input with one of `commandKeys` at
    /// the top level (an MCP shell too). Everything shown for it that is not ASCII is a chip.
    static func isCommandLike(tool: String, input: [String: Any]?) -> Bool {
        if ApprovalPolicy.isShellTool(tool) { return true }
        return commandKeys.contains { input?[$0] != nil }
    }

    private static func abbreviated(_ cwd: String, home: String) -> String {
        var root = home
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        guard root.count > 1, root.hasPrefix("/") else { return cwd }
        if cwd == root { return "~" }
        return cwd.hasPrefix(root + "/") ? "~" + cwd.dropFirst(root.count) : cwd
    }

    /// `Allow <tool>?`; an MCP tool reads `server · tool`, as the sessions list writes it. The
    /// separator is Bellhop's own and the parts around it are escaped like everything else, so a
    /// middle dot in a request's tool name is a chip.
    private static func questionRuns(_ tool: String, asciiOnly: Bool) -> [Run] {
        var units: [Unit] = [.text("Allow ")]
        let parts = tool.hasPrefix("mcp__") ? tool.components(separatedBy: "__").dropFirst().map { $0 } : [tool]
        let named = parts.contains { !$0.isEmpty } ? parts : [tool]
        for (i, part) in named.enumerated() {
            if i > 0 { units.append(.text(" · ")) }
            units.append(contentsOf: Self.units(part, asciiOnly: asciiOnly))
        }
        units.append(.text("?"))
        return runs(units[...])
    }

    // MARK: The allowlist

    /// Drawn as itself: printable ASCII, or a letter or decimal digit that is left to
    /// right and not default-ignorable. That second case is limited to the Basic Multilingual
    /// Plane, so rare scripts and symbols in the other planes (cuneiform, emoji, mathematical
    /// alphabets) are escapes and a request using them can be denied or
    /// answered in the terminal, not allowed from the island.
    static func isDrawnAsItself(_ s: Unicode.Scalar) -> Bool {
        if (0x20...0x7E).contains(s.value) { return true }
        guard s.value > 0x7F, s.value <= 0xFFFF, !s.properties.isDefaultIgnorableCodePoint,
              allowedScripts.contains(where: { $0.contains(s.value) }), !excludedLetters.contains(s.value),
              !(0x1C0...0x1C3).contains(s.value) else { return false }
        return isLetterOrDigit(s) && Bidi.isLeftToRight(s.value) && !decomposesToAnOddMark(s)
    }

    /// The scripts a non-ASCII letter or digit may be drawn from: Latin, Greek, Cyrillic, kana, Han
    /// and Hangul. Every other block fails closed, because glyphs in blocks such as Canadian
    /// Syllabics read as quotes, slashes and bars and no skeleton table lists them all. A request
    /// using other scripts can be denied or answered in the terminal.
    private static let allowedScripts: [ClosedRange<UInt32>] = [
        0x00C0...0x00FF,  // Latin-1 Supplement letters
        0x0100...0x017F,  // Latin Extended-A
        0x0180...0x024F,  // Latin Extended-B (minus the clicks, below)
        0x1E00...0x1EFF,  // Latin Extended Additional
        0x0370...0x03FF,  // Greek and Coptic
        0x0400...0x04FF,  // Cyrillic
        0x3040...0x309F,  // Hiragana
        0x30A0...0x30FF,  // Katakana
        0x3400...0x4DBF,  // CJK Unified Ideographs Extension A
        0x4E00...0x9FFF,  // CJK Unified Ideographs
        0xAC00...0xD7AF,  // Hangul Syllables
    ]
    /// The two signs in Latin-1 that are not letters, and the clicks `|` `||` `!` in Latin Extended-B.
    private static let excludedLetters: Set<UInt32> = [0xD7, 0xF7]

    /// A letter whose compatibility decomposition holds a mark that is not directly below or above
    /// and that its canonical decomposition does not (Thai and Lao SARA AM, which hide a nikhahit).
    /// Voiced kana, which decompose to a base and U+3099 canonically, are not caught.
    private static func decomposesToAnOddMark(_ s: Unicode.Scalar) -> Bool {
        func odd(_ text: String) -> Int {
            text.unicodeScalars.filter { part in
                switch part.properties.generalCategory {
                case .nonspacingMark, .spacingMark, .enclosingMark:
                    let cls = ICU.combiningClass?(Int32(part.value))
                    return cls != 220 && cls != 230
                default:
                    return false
                }
            }.count
        }
        let text = String(s)
        return odd(text.decomposedStringWithCompatibilityMapping) > odd(text.decomposedStringWithCanonicalMapping)
    }

    private static func isLetterOrDigit(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .decimalNumber:
            true
        default:
            false
        }
    }

    /// A nonspacing mark that sits directly below or above its letter (combining class 220
    /// or 230). Enclosing and overlay marks, and marks that rearrange a syllable (U+0E33, U+0EB3),
    /// are escapes.
    private static func isDrawableMark(_ s: Unicode.Scalar) -> Bool {
        guard (0x300...0x36F).contains(s.value), !s.properties.isDefaultIgnorableCodePoint,
              s.properties.generalCategory == .nonspacingMark,
              let cls = ICU.combiningClass?(Int32(s.value)), cls == 220 || cls == 230 else { return false }
        return Bidi.isLeftToRightOrMark(s.value)
    }

    /// The bidirectional class from ICU, which the Swift standard library does not expose and
    /// the app does not link directly. If it cannot be found no non-ASCII scalar is drawn as itself.
    private enum ICU {
        static let handle = dlopen("/usr/lib/libicucore.dylib", RTLD_LAZY) ?? UnsafeMutableRawPointer(bitPattern: -2)
        static func symbol(_ name: String) -> UnsafeMutableRawPointer? { dlsym(handle, name) }

        typealias CombiningClass = @convention(c) (Int32) -> UInt8
        static let combiningClass: CombiningClass? = symbol("u_getCombiningClass").map { unsafeBitCast($0, to: CombiningClass.self) }
    }

    private enum Bidi {
        typealias CharDirection = @convention(c) (Int32) -> Int32
        static let charDirection: CharDirection? = ICU.symbol("u_charDirection").map { unsafeBitCast($0, to: CharDirection.self) }
        static let leftToRight: Int32 = 0
        static let nonspacingMark: Int32 = 17

        static func isLeftToRight(_ value: UInt32) -> Bool { charDirection?(Int32(value)) == leftToRight }
        static func isLeftToRightOrMark(_ value: UInt32) -> Bool {
            guard let direction = charDirection?(Int32(value)) else { return false }
            return direction == leftToRight || direction == nonspacingMark
        }
    }

    /// Look-alikes (UTS #39): ICU's confusable skeleton of a string. A scalar or a token whose
    /// skeleton is all ASCII is something that can read as ASCII, so it is never drawn as itself.
    /// If the checker cannot be had, no non-ASCII scalar is drawn as itself.
    private enum Spoof {
        typealias Open = @convention(c) (UnsafeMutablePointer<Int32>) -> OpaquePointer?
        typealias Skeleton = @convention(c) (OpaquePointer?, UInt32, UnsafePointer<CChar>?, Int32,
                                             UnsafeMutablePointer<CChar>?, Int32, UnsafeMutablePointer<Int32>) -> Int32

        private static let skeleton: Skeleton? = ICU.symbol("uspoof_getSkeletonUTF8").map { unsafeBitCast($0, to: Skeleton.self) }
        /// Opened once and never closed; ICU allows concurrent skeleton calls on one checker.
        private static let checker: OpaquePointer? = {
            guard let open = ICU.symbol("uspoof_open").map({ unsafeBitCast($0, to: Open.self) }) else { return nil }
            var status: Int32 = 0
            let made = open(&status)
            return status <= 0 ? made : nil
        }()

        /// True or false when ICU answered; nil when it could not (treated as unsafe by the caller).
        static func skeletonIsASCII(_ text: String) -> Bool? {
            guard let skeleton, let checker else { return nil }
            let capacity = text.utf8.count * 24 + 64
            var out = [CChar](repeating: 0, count: capacity)
            var status: Int32 = 0
            let written = text.withCString { skeleton(checker, 0, $0, Int32(text.utf8.count), &out, Int32(capacity), &status) }
            guard status <= 0, written >= 0, Int(written) <= capacity else { return nil }
            return out.prefix(Int(written)).allSatisfy { $0 >= 0 }
        }
    }

    // MARK: Units, rows and wrapping

    /// What layout places: a cluster of text drawn as itself (in a field's name or not), or one escape.
    enum Unit: Hashable {
        case text(String)
        case label(String)
        case escape(UInt32)
    }

    private static func runs(_ units: ArraySlice<Unit>) -> [Run] {
        var out: [Run] = []
        for unit in units {
            switch unit {
            case .text(let s):
                if case .text(let before)? = out.last {
                    out[out.count - 1] = .text(before + s)
                } else {
                    out.append(.text(s))
                }
            case .label(let s):
                if case .label(let before)? = out.last {
                    out[out.count - 1] = .label(before + s)
                } else {
                    out.append(.label(s))
                }
            case .escape(let c):
                out.append(.escape(c))
            }
        }
        return out
    }

    /// Splits one line into units. Everything that is not allowlisted is an escape, a newline, a
    /// carriage return and a tab included: the caller splits lines before it gets here. Tokens
    /// are the runs between spaces.
    static func units(_ line: String, asciiOnly: Bool) -> [Unit] {
        var out: [Unit] = []
        var token: [Unicode.Scalar] = []
        for scalar in line.unicodeScalars {
            if scalar.value == 0x20 {
                out.append(contentsOf: tokenUnits(token, asciiOnly: asciiOnly))
                token = []
                out.append(.text(" "))
            } else {
                token.append(scalar)
            }
        }
        out.append(contentsOf: tokenUnits(token, asciiOnly: asciiOnly))
        return out
    }

    /// Which scalars of a token may not be drawn as themselves because they can pass for ASCII.
    /// Scalars that are escapes already take no part.
    private static func lookAlikes(_ token: [Unicode.Scalar], asciiOnly: Bool) -> [Bool] {
        var forced = token.map { asciiOnly && $0.value > 0x7F }
        let candidates = token.indices.filter { !forced[$0] && (isDrawnAsItself(token[$0]) || isDrawableMark(token[$0])) }
        let foreign = candidates.filter { token[$0].value > 0x7F }
        guard !foreign.isEmpty else { return forced }
        let whole = String(String.UnicodeScalarView(candidates.map { token[$0] }))
        switch Spoof.skeletonIsASCII(whole) {
        case nil:
            for i in foreign { forced[i] = true }
            return forced
        case true?:
            for i in candidates { forced[i] = true }
            return forced
        case false?:
            break
        }
        for i in foreign where Spoof.skeletonIsASCII(String(token[i])) != false { forced[i] = true }
        return forced
    }

    private static func tokenUnits(_ token: [Unicode.Scalar], asciiOnly: Bool) -> [Unit] {
        guard !token.isEmpty else { return [] }
        let forced = lookAlikes(token, asciiOnly: asciiOnly)
        var out: [Unit] = []
        var takesMarks = false
        var marks = 0
        for (i, scalar) in token.enumerated() {
            if !forced[i], isDrawnAsItself(scalar) {
                out.append(.text(String(scalar)))
                takesMarks = isLetterOrDigit(scalar)
                marks = 0
            } else if !forced[i], takesMarks, marks < 2, isDrawableMark(scalar), case .text(let base)? = out.last {
                out[out.count - 1] = .text(base + String(scalar))
                marks += 1
            } else {
                out.append(.escape(scalar.value))
                takesMarks = false
            }
        }
        return out
    }

    /// The runs one line gives, before any wrapping. For tests.
    static func lineRuns(_ line: String, asciiOnly: Bool = false) -> [Run] {
        runs(units(line, asciiOnly: asciiOnly)[...])
    }

    /// Unit widths for one render, so a long line is measured per distinct unit.
    private struct Measurer {
        private var cache: [Unit: CGFloat] = [:]

        mutating func width(_ unit: Unit) -> CGFloat {
            if let known = cache[unit] { return known }
            let w: CGFloat
            switch unit {
            case .text(let s), .label(let s): w = ApprovalDetail.textWidth(s)
            case .escape(let c): w = ApprovalDetail.chipWidth(c)
            }
            cache[unit] = w
            return w
        }
    }

    /// Rows so far, capped at `limit`; anything past it sets `overflow` and is dropped.
    private struct Builder {
        let limit: Int
        let asciiOnly: Bool
        private(set) var rows: [[Run]] = []
        private(set) var overflow = false

        init(limit: Int, asciiOnly: Bool) {
            self.limit = limit
            self.asciiOnly = asciiOnly
        }

        /// One line of text, wrapped into rows. `prefix` is Bellhop's own ASCII (`+ `, `in `);
        /// `field` is an input's key, drawn as a label before the text; spaces at the end of `text`
        /// are chips, so a line cannot end in blank that looks empty.
        mutating func add(prefix: String = "", field: String? = nil, _ text: String, measure: inout Measurer) {
            if overflow { return }
            var units = ApprovalDetail.units(text, asciiOnly: asciiOnly)
            var end = units.count
            while end > 0, units[end - 1] == .text(" ") {
                end -= 1
                units[end] = .escape(0x20)
            }
            // The name goes through the same allowlist as the text, so an odd character in it is a chip.
            let name: [Unit] = field.map { key in
                ApprovalDetail.units(key + ": ", asciiOnly: asciiOnly).map { unit -> Unit in
                    if case .text(let s) = unit { .label(s) } else { unit }
                }
            } ?? []
            layout(prefix.unicodeScalars.map { .text(String($0)) } + name + units, measure: &measure)
        }

        /// Fills a row until the next cluster would pass the box, by the sum of the clusters'
        /// own widths, then measures the row whole and gives clusters back until it fits. Rows
        /// after the first start with `.wrap`, which is part of what is measured. A single cluster
        /// wider than the box stays alone on its row and makes the request incomplete when the
        /// rows are checked. Nothing is trimmed or collapsed.
        private mutating func layout(_ units: [Unit], measure: inout Measurer) {
            var start = 0
            repeat {
                let lead: [Run] = start == 0 ? [] : [.wrap]
                var end = start
                var sum: CGFloat = start == 0 ? 0 : ApprovalDetail.wrapWidth
                while end < units.count {
                    let w = measure.width(units[end])
                    if end > start, sum + w > ApprovalDetail.boxWidth { break }
                    sum += w
                    end += 1
                }
                while end > start + 1, !ApprovalDetail.fits(lead + ApprovalDetail.runs(units[start..<end])) {
                    end -= 1
                }
                if rows.count >= limit {
                    overflow = true
                    return
                }
                rows.append(lead + ApprovalDetail.runs(units[start..<end]))
                start = end
            } while start < units.count
        }
    }

    // MARK: The tools

    /// A piece of text for the detail box. `prefix` starts every line of it; `field` is the key of a
    /// field row.
    private struct Piece {
        let prefix: String
        let field: String?
        let text: String
        let multiline: Bool

        init(_ text: String, prefix: String = "", field: String? = nil, multiline: Bool = false) {
            self.prefix = prefix
            self.field = field
            self.text = text
            self.multiline = multiline
        }
    }

    /// The pieces a tool's known shape gives, and the keys they used; nil for any other shape.
    private struct Plan {
        var pieces: [Piece] = []
        var used: Set<String> = []
    }

    /// Writes the detail rows; false when the input cannot be shown whole.
    private static func fill(_ builder: inout Builder, tool: String, input: [String: Any], agent: AgentID?,
                             measure: inout Measurer) -> Bool {
        var pieces: [Piece]
        if let plan = plan(tool: tool, input: input) {
            pieces = plan.pieces
            for key in input.keys.sorted()
            where !plan.used.contains(key) && !(key == "description" && agent == .claude) {
                guard let json = compactJSON(input[key]) else { return false }
                pieces.append(Piece(json, field: key))
            }
        } else {
            guard let json = prettyJSON(input) else { return false }
            pieces = [Piece(json, multiline: true)]
        }
        for piece in pieces {
            var lines = [piece.text]
            if piece.multiline {
                lines = piece.text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { String(String.UnicodeScalarView($0)) }
            }
            for line in lines { builder.add(prefix: piece.prefix, field: piece.field, line, measure: &measure) }
        }
        return true
    }

    private static func plan(tool: String, input: [String: Any]) -> Plan? {
        func string(_ key: String) -> String? { input[key] as? String }
        switch tool {
        case "Read":
            return single(input, "file_path")
        case "Glob", "Grep":
            return single(input, "pattern")
        case "WebFetch":
            return single(input, "url")
        case "WebSearch":
            return single(input, "query")
        case "Edit":
            guard let path = string("file_path"), var plan = replacement(input) else { return nil }
            plan.pieces.insert(Piece(path), at: 0)
            plan.used.insert("file_path")
            return plan
        case "MultiEdit":
            return multiEdit(input)
        case "Write":
            guard let path = string("file_path"), let content = string("content") else { return nil }
            return Plan(pieces: [Piece(path), Piece(content, prefix: "+ ", multiline: true)],
                        used: ["file_path", "content"])
        case "NotebookEdit":
            guard let path = string("notebook_path") else { return nil }
            var plan = Plan(pieces: [Piece(path)], used: ["notebook_path"])
            if input["new_source"] != nil {
                guard let source = string("new_source") else { return nil }
                plan.pieces.append(Piece(source, prefix: "+ ", multiline: true))
                plan.used.insert("new_source")
            }
            return plan
        case "apply_patch":
            guard let key = ["command", "input", "patch"].first(where: { input[$0] != nil }),
                  let patch = string(key) else { return nil }
            return Plan(pieces: [Piece(patch, multiline: true)], used: [key])
        default:
            // A shell tool by name (Claude's Bash, Codex's shell family): its command first.
            guard ApprovalPolicy.isShellTool(tool), let command = string("command") else { return nil }
            return Plan(pieces: [Piece(command, multiline: true)], used: ["command"])
        }
    }

    private static func single(_ input: [String: Any], _ key: String) -> Plan? {
        guard let value = input[key] as? String else { return nil }
        return Plan(pieces: [Piece(value)], used: [key])
    }

    /// The `-` and `+` lines of one replacement, and "every occurrence" when `replace_all` is set.
    /// A `replace_all` that is not a boolean is not the known shape.
    private static func replacement(_ edit: [String: Any]) -> Plan? {
        guard let old = edit["old_string"] as? String, let new = edit["new_string"] as? String else { return nil }
        var plan = Plan(pieces: [Piece(old, prefix: "- ", multiline: true), Piece(new, prefix: "+ ", multiline: true)],
                        used: ["old_string", "new_string"])
        if let flag = edit["replace_all"] {
            guard let all = boolean(flag) else { return nil }
            if all { plan.pieces.append(Piece("every occurrence")) }
            plan.used.insert("replace_all")
        }
        return plan
    }

    private static func multiEdit(_ input: [String: Any]) -> Plan? {
        guard let path = input["file_path"] as? String, let edits = input["edits"] as? [[String: Any]] else { return nil }
        var plan = Plan(pieces: [Piece(path)], used: ["file_path", "edits"])
        for edit in edits {
            // An edit with a key this renderer does not draw is not the known shape.
            guard Set(edit.keys).isSubset(of: ["old_string", "new_string", "replace_all"]),
                  let one = replacement(edit) else { return nil }
            plan.pieces.append(contentsOf: one.pieces)
        }
        return plan
    }

    private static func boolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func compactJSON(_ value: Any?) -> String? {
        guard let value, JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func prettyJSON(_ input: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - A request waiting in the island

struct LocalRequest: Identifiable, Equatable {
    /// The request id the coordinator made for this waiter.
    let id: String
    let agent: String
    let sessionID: String
    let agentID: String?
    /// The agent's own transcript for the request, which only Codex's hook sends. A Codex worker sends
    /// no `agent_id`, so this is what tells the store whose request it was. It defaults to nil: a
    /// request without a transcript is built without naming one.
    private(set) var transcriptPath: String? = nil
    let tool: String
    let cwd: String
    let detail: ApprovalDetail
    /// Seconds on the coordinator's clock.
    let offeredAt: TimeInterval
    var inputDigest: String? = nil

    /// False whenever the request is not shown whole; then the card offers Deny and Answer in
    /// Terminal only, and the coordinator refuses `allow` for it.
    var canAllow: Bool { detail.complete }
}

// MARK: - Which requests are offered

enum LocalApprovalRules {
    /// Tools the island never offers: their answer is not an allow or a deny.
    static let excludedTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    static let sessionCap = 4

    /// The audit reason a request is not offered, or nil when it is. The per-agent switch is
    /// the caller's check.
    static func refusal(tool: String, sessionKnown: Bool, waitingInSession: Int) -> String? {
        if !sessionKnown { return "local_unknown_session" }
        if excludedTools.contains(where: { $0.lowercased() == tool.lowercased() }) { return "local_interaction_tool" }
        if waitingInSession >= sessionCap { return "local_session_cap" }
        return nil
    }
}

// MARK: - When a decision counts

enum ApprovalInput: Equatable {
    case buttonClick, chord, accessibilityPress
}

/// Whether a decision for one request is allowed now. Pure: the controller feeds it events with
/// the time, and never island coordinates. Whether the island is the user's and the click count
/// are the controller's checks; this answers the rest.
struct ApprovalArming: Equatable {
    /// How long a request is on screen, with its buttons in the same place, before it can be answered.
    static let delay: TimeInterval = 1.0

    /// What made a touch. The system can move the pointer by itself, and VoiceOver can follow it there,
    /// but no key is pressed and nothing is clicked by itself, so a displaced pointer takes back only a
    /// `pointer` touch.
    private enum Touch: Equatable { case pointer, press }

    private var shownID: String?
    private var shownFrame: CGRect?
    private var shownSince: TimeInterval?
    private var touch: Touch?
    private var focusOnCard = false
    /// The pointer's screen position at the open; nil until a first sample when none was known.
    private var keptPointer: CGPoint?
    private var hasBaseline = false
    /// Where the user last had the pointer, by their own move or at the open: a pointer still there has
    /// not moved, whatever has moved under it.
    private var lastMove: CGPoint?

    init() {}

    /// The open card was drawn, with its buttons at `frame`. The clock restarts when the request
    /// or the frame is not the one already shown. A card for another request starts with no touch
    /// and no pointer baseline: what the user did on the last one is not this request's
    /// interaction, and the pointer's next sample is its baseline, so a pointer resting under the
    /// new card is not a touch either. Focus follows the highlight and is left alone.
    mutating func shown(id: String, frame: CGRect, at time: TimeInterval) {
        if shownID != id || shownFrame != frame || shownSince == nil { shownSince = time }
        if shownID != id {
            touch = nil
            keptPointer = nil
            hasBaseline = false
        }
        shownID = id
        shownFrame = frame
    }

    /// The card is not on screen (no request, another page, a hover-opened island). The next
    /// `shown` starts the clock afresh.
    mutating func hidden() {
        shownID = nil
        shownFrame = nil
        shownSince = nil
    }

    /// The island opened or was claimed by the user: the clock restarts, touch and focus are
    /// cleared and the pointer's screen position is kept. Opening is not an interaction.
    mutating func opened(at time: TimeInterval, pointerOnScreen: CGPoint?) {
        if shownID != nil { shownSince = time }
        touch = nil
        focusOnCard = false
        keptPointer = pointerOnScreen
        lastMove = pointerOnScreen
        hasBaseline = pointerOnScreen != nil
    }

    /// The island grew, shrank or moved: it may now cover a pointer that moved outside it, and that is
    /// the island moving under the pointer, not the pointer moving. The next sample is the baseline.
    mutating func islandResized() { hasBaseline = false }

    /// The system may have put the pointer somewhere else, as it can when the displays change. A
    /// pointer read where the user's last sample left it was not moved. Otherwise, or with no position
    /// given, the user's last position is forgotten, so their next move is no touch, and a touch by the
    /// pointer or VoiceOver is dropped. A key, or a click on a card outside a review, stays (the user
    /// pressed something) but still needs the highlight there.
    mutating func pointerDisplaced(pointerOnScreen point: CGPoint? = nil) {
        if let point, point == lastMove { return }
        lastMove = nil
        if touch == .pointer { touch = nil }
    }

    /// The island or a display moved, so the request shown has not stayed put and starts its second again.
    mutating func islandMoved(at time: TimeInterval) {
        if shownID != nil { shownSince = time }
        pointerDisplaced()
    }

    /// A pointer sample; `byUser` only when a mouse move or a click of the user's asked for the read.
    /// The island also reads the pointer after layouts, updates and timers, and what it finds then may
    /// be where the system or the island put it, so only the user's sample can be a touch. It is one
    /// with the pointer's own hit target on the open card (`onCard`; the highlight can be there with the
    /// pointer elsewhere), at a screen position other than both the one kept at the open and the user's
    /// previous one. With no position kept, the first sample of either kind is the baseline and is no
    /// touch, and so is the first one after the island changed size (`islandResized`).
    mutating func pointer(onScreen point: CGPoint, onCard: Bool, byUser: Bool) {
        let previous = lastMove
        if byUser { lastMove = point }
        guard hasBaseline else {
            keptPointer = point
            hasBaseline = true
            return
        }
        guard byUser, onCard, point != keptPointer, let previous, point != previous else { return }
        if touch != .press { touch = .pointer }
    }

    /// A click on the card, a key that moved the highlight onto it, or a VoiceOver move by the user. A
    /// VoiceOver move counts as the pointer's does, and does not turn an earlier press into one.
    mutating func touched(at time: TimeInterval, byVoiceOver: Bool = false) {
        if touch != .press { touch = byVoiceOver ? .pointer : .press }
    }

    /// Whether the island's one highlight (or the VoiceOver cursor) is on the card now. A touch is a
    /// move to the card, so focus anywhere else drops it.
    mutating func focus(onCard: Bool) {
        focusOnCard = onCard
        if !onCard { touch = nil }
    }

    /// When the open card arms, for the one redraw timer; nil when no card is shown.
    var armsAt: TimeInterval? { shownSince.map { $0 + Self.delay } }

    func isArmed(id: String, at time: TimeInterval) -> Bool {
        guard id == shownID, let since = shownSince else { return false }
        return time - since >= Self.delay
    }

    /// The request id is the one the card was armed for, it has been on screen for `delay`, and a
    /// chord also needs a touch and focus on the card. A button click and an accessibility press
    /// need neither.
    func permits(id: String, input: ApprovalInput, at time: TimeInterval) -> Bool {
        guard isArmed(id: id, at: time) else { return false }
        switch input {
        case .buttonClick, .accessibilityPress: return true
        case .chord: return touch != nil && focusOnCard
        }
    }
}

// MARK: - One queue per session

/// One card is open at a time, the oldest request of one session. Every other session with a
/// request waiting is a stub, shown oldest first.
struct ApprovalQueues: Equatable {
    struct Position: Equatable {
        /// 1-based, within the open card's session.
        let index: Int
        let count: Int
    }

    let open: LocalRequest?
    let position: Position?
    let stubs: [LocalRequest]

    /// `chosen` is the request id the user opened by clicking a stub (the head of its session at
    /// that time). It holds only while that request still waits and is still its session's head;
    /// when it ends, the session with the oldest waiting request opens.
    init(requests: [LocalRequest], chosen: String? = nil) {
        let ordered = requests.enumerated()
            .sorted { ($0.element.offeredAt, $0.offset) < ($1.element.offeredAt, $1.offset) }
            .map(\.element)
        var queues: [String: [LocalRequest]] = [:]
        var heads: [LocalRequest] = []
        for request in ordered {
            if queues[request.sessionID] == nil { heads.append(request) }
            queues[request.sessionID, default: []].append(request)
        }
        let opened = chosen.flatMap { id in heads.first { $0.id == id } } ?? heads.first
        open = opened
        position = opened.flatMap { request in
            queues[request.sessionID].map { Position(index: 1, count: $0.count) }
        }
        stubs = heads.filter { $0.id != opened?.id }
    }
}

// MARK: - The seam the island holds

struct LocalApprovals {
    var requests: () -> [LocalRequest] = { [] }
    /// The request id and the decision; false when it was refused (not waiting, or not allowable).
    var decide: (String, ReplyDecision) -> Bool = { _, _ in false }
    /// A session id: hands that session's requests back to the agent's own prompt.
    var handBack: (String) -> Void = { _ in }

    /// No requests, and every decision refused.
    static let none = LocalApprovals()
}
