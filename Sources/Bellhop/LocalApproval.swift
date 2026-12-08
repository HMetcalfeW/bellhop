import AppKit
import CoreText
import Foundation

// What a local approval card shows and when a decision counts
// (docs/plans/bellhop-notch-approvals.md 5.3, 5.4 and 5.5 rules 2 to 5; WP-A1).
//
// Pure: no I/O, no `UserDefaults`, no view. The one system call is Core Text measuring text in
// `ApprovalDetail.font`. The safety rule of the whole file: when anything is unsure, the request
// can still be denied or answered in the terminal, but it cannot be allowed (`canAllow`).

// MARK: - What a request shows

/// Everything on the card that says what is being allowed, built from the waiter's own request
/// line and nothing else (plan L5). Only an allowlist of characters is drawn as itself; every other
/// scalar is an escape that the view draws as a chip. Every row is wrapped by its measured width
/// in `font` and is forced left to right, in the measurement and in the view.
struct ApprovalDetail: Equatable {
    /// One piece of a row. (Nested because `Run` is the name of the process runner.)
    enum Run: Equatable {
        /// Drawn as itself: printable ASCII, left-to-right letters and digits, and up to two
        /// combining marks after one.
        case text(String)
        /// A scalar that is not drawn as itself; the view draws a chip with its code.
        case escape(UInt32)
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

    static let fontSize: CGFloat = 12
    /// The mono face and size the view draws every row in. The view uses `Font(ApprovalDetail.font)`.
    static let font: NSFont = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
    /// The widest a row may be: the detail box's inner width inside the 560 pt island.
    static let boxWidth: CGFloat = 464
    static let maxRows = 20
    static let maxDirectoryRows = 2
    /// An escape chip is its code in `font`, `chipInset` of padding inside the cap and `chipGap`
    /// outside it, on each side. `width(of:)` adds them and the view draws with the same two
    /// constants, so a row of chips cannot measure as fitting and draw wider.
    static let chipInset: CGFloat = 3
    static let chipGap: CGFloat = 1

    /// The code a chip shows, and what VoiceOver says after "escaped character".
    static func chipLabel(_ code: UInt32) -> String { String(format: "U+%04X", code) }

    /// A row as VoiceOver reads it: text as it is, each escape as "escaped character U+200B".
    static func spoken(_ runs: [Run]) -> String {
        runs.map { run -> String in
            switch run {
            case .text(let s): s
            case .escape(let c): " escaped character \(chipLabel(c)) "
            }
        }.joined()
    }

    // MARK: Measuring

    private static let writingDirection = NSAttributedString.Key(kCTWritingDirectionAttributeName as String)

    /// The width of `text` in `font`, left to right whatever it holds (a left-to-right override).
    static func textWidth(_ text: String) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            writingDirection: [NSNumber(value: CTWritingDirection.leftToRight.rawValue | 2)],
        ])
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil))
    }

    /// The width of a row as the view draws it: each text run through Core Text, each escape as its
    /// code plus the chip padding on both sides.
    static func width(of runs: [Run]) -> CGFloat {
        runs.reduce(0) { total, run in
            switch run {
            case .text(let s): total + textWidth(s)
            case .escape(let c): total + chipWidth(c)
            }
        }
    }

    static func chipWidth(_ code: UInt32) -> CGFloat {
        textWidth(chipLabel(code)) + 2 * (chipInset + chipGap)
    }

    /// The completeness check, run on rows after layout: every row measured once more, whole.
    /// `overflow` is any cut already made (more than `maxRows` rows, a directory of more than two
    /// rows, an oversize request, a directory that is not absolute, an unreadable input).
    static func isComplete(question: [Run], directory: [[Run]], rows: [[Run]], overflow: Bool) -> Bool {
        guard !overflow, directory.count <= maxDirectoryRows, rows.count <= maxRows else { return false }
        return ([question] + directory + rows).allSatisfy { width(of: $0) <= boxWidth }
    }

    // MARK: Render

    /// Never throws and never drops a field. Input that is not the known shape of its tool is
    /// shown as sorted, pretty-printed JSON, and an input that cannot be read at all is not
    /// allowable. `home` is written `~` at the front of the directory.
    static func render(tool: String, input: [String: Any]?, cwd: String, oversize: Bool,
                       home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> ApprovalDetail {
        var measure = Measurer()
        var overflow = oversize

        let question = questionRuns(tool)

        var directoryBuilder = Builder(limit: maxDirectoryRows)
        directoryBuilder.add("in " + abbreviated(cwd, home: home), measure: &measure)
        // A directory that does not start at the root (a literal "~/x", say) would read like a real
        // one, so it is not allowable.
        if !cwd.hasPrefix("/") { overflow = true }

        var detail = Builder(limit: maxRows)
        if let input, !oversize {
            if !fill(&detail, tool: tool, input: input, measure: &measure) { overflow = true }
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
    private static func questionRuns(_ tool: String) -> [Run] {
        var units: [Unit] = [.text("Allow ")]
        let parts = tool.hasPrefix("mcp__") ? tool.components(separatedBy: "__").dropFirst().map { $0 } : [tool]
        let named = parts.contains { !$0.isEmpty } ? parts : [tool]
        for (i, part) in named.enumerated() {
            if i > 0 { units.append(.text(" · ")) }
            units.append(contentsOf: Self.units(part))
        }
        units.append(.text("?"))
        return runs(units[...])
    }

    // MARK: The allowlist

    /// Drawn as itself: printable ASCII (rule 1), or a letter or decimal digit that is left to
    /// right and not default-ignorable (rule 2). Rule 2 is narrower than the plan in one way: only
    /// the Basic Multilingual Plane, so rare scripts and symbols in the other planes (cuneiform,
    /// emoji, mathematical alphabets) are escapes and a request using them can be denied or
    /// answered in the terminal, not allowed from the island.
    static func isDrawnAsItself(_ s: Unicode.Scalar) -> Bool {
        if (0x20...0x7E).contains(s.value) { return true }
        guard s.value > 0x7F, s.value <= 0xFFFF, !s.properties.isDefaultIgnorableCodePoint else { return false }
        return isLetterOrDigit(s) && Bidi.isLeftToRight(s.value)
    }

    private static func isLetterOrDigit(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
            true
        default:
            false
        }
    }

    /// Rule 3: a combining mark that does not hide or reorder anything.
    private static func isDrawableMark(_ s: Unicode.Scalar) -> Bool {
        guard s.value > 0x7F, s.value <= 0xFFFF, !s.properties.isDefaultIgnorableCodePoint else { return false }
        switch s.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return Bidi.isLeftToRightOrMark(s.value)
        default:
            return false
        }
    }

    /// The bidirectional class from ICU, which the Swift standard library does not expose and
    /// the app does not link directly. If it cannot be found no non-ASCII scalar is drawn as itself.
    private enum Bidi {
        typealias CharDirection = @convention(c) (Int32) -> Int32
        static let charDirection: CharDirection? = {
            let handle = dlopen("/usr/lib/libicucore.dylib", RTLD_LAZY) ?? UnsafeMutableRawPointer(bitPattern: -2)
            guard let symbol = dlsym(handle, "u_charDirection") else { return nil }
            return unsafeBitCast(symbol, to: CharDirection.self)
        }()
        static let leftToRight: Int32 = 0
        static let nonspacingMark: Int32 = 17

        static func isLeftToRight(_ value: UInt32) -> Bool { charDirection?(Int32(value)) == leftToRight }
        static func isLeftToRightOrMark(_ value: UInt32) -> Bool {
            guard let direction = charDirection?(Int32(value)) else { return false }
            return direction == leftToRight || direction == nonspacingMark
        }
    }

    // MARK: Units, rows and wrapping

    /// What layout places: a cluster of text drawn as itself, or one escape.
    private enum Unit: Hashable {
        case text(String)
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
            case .escape(let c):
                out.append(.escape(c))
            }
        }
        return out
    }

    /// Splits one line into units. Everything that is not allowlisted is an escape, a newline, a
    /// carriage return and a tab included: the caller splits lines before it gets here.
    private static func units(_ line: String) -> [Unit] {
        var out: [Unit] = []
        var takesMarks = false
        var marks = 0
        for scalar in line.unicodeScalars {
            if isDrawnAsItself(scalar) {
                out.append(.text(String(scalar)))
                takesMarks = isLetterOrDigit(scalar)
                marks = 0
            } else if takesMarks, marks < 2, isDrawableMark(scalar), case .text(let base)? = out.last {
                out[out.count - 1] = .text(base + String(scalar))
                marks += 1
            } else {
                out.append(.escape(scalar.value))
                takesMarks = false
            }
        }
        return out
    }

    /// Unit widths for one render, so a long line is measured per distinct unit.
    private struct Measurer {
        private var cache: [Unit: CGFloat] = [:]

        mutating func width(_ unit: Unit) -> CGFloat {
            if let known = cache[unit] { return known }
            let w: CGFloat
            switch unit {
            case .text(let s): w = ApprovalDetail.textWidth(s)
            case .escape(let c): w = ApprovalDetail.chipWidth(c)
            }
            cache[unit] = w
            return w
        }
    }

    /// Rows so far, capped at `limit`; anything past it sets `overflow` and is dropped.
    private struct Builder {
        let limit: Int
        private(set) var rows: [[Run]] = []
        private(set) var overflow = false

        init(limit: Int) { self.limit = limit }

        /// One line of text, wrapped into rows.
        mutating func add(_ line: String, measure: inout Measurer) {
            if overflow { return }
            layout(ApprovalDetail.units(line), measure: &measure)
        }

        /// Fills a row until the next cluster would pass the box, by the sum of the clusters'
        /// own widths, then measures the row whole and gives clusters back until it fits. A
        /// single cluster wider than the box stays alone on its row and makes the request
        /// incomplete when the rows are checked. Nothing is trimmed or collapsed.
        private mutating func layout(_ units: [Unit], measure: inout Measurer) {
            var start = 0
            repeat {
                var end = start
                var sum: CGFloat = 0
                while end < units.count {
                    let w = measure.width(units[end])
                    if end > start, sum + w > ApprovalDetail.boxWidth { break }
                    sum += w
                    end += 1
                }
                while end > start + 1, ApprovalDetail.width(of: ApprovalDetail.runs(units[start..<end])) > ApprovalDetail.boxWidth {
                    end -= 1
                }
                if rows.count >= limit {
                    overflow = true
                    return
                }
                rows.append(ApprovalDetail.runs(units[start..<end]))
                start = end
            } while start < units.count
        }
    }

    // MARK: The tools

    /// A piece of text for the detail box. `prefix` starts every line of it.
    private struct Piece {
        let prefix: String
        let text: String
        let multiline: Bool

        init(_ text: String, prefix: String = "", multiline: Bool = false) {
            self.prefix = prefix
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
    private static func fill(_ builder: inout Builder, tool: String, input: [String: Any],
                             measure: inout Measurer) -> Bool {
        var pieces: [Piece]
        if let plan = plan(tool: tool, input: input) {
            pieces = plan.pieces
            for key in input.keys.sorted() where !plan.used.contains(key) && key != "description" {
                guard let json = compactJSON(input[key]) else { return false }
                pieces.append(Piece("\(key): \(json)"))
            }
        } else {
            guard let json = prettyJSON(input) else { return false }
            pieces = [Piece(json, multiline: true)]
        }
        for piece in pieces {
            var lines = [piece.prefix + piece.text]
            if piece.multiline {
                lines = piece.text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { piece.prefix + String(String.UnicodeScalarView($0)) }
            }
            for line in lines { builder.add(line, measure: &measure) }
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
    let tool: String
    let cwd: String
    let detail: ApprovalDetail
    /// Seconds on the coordinator's clock.
    let offeredAt: TimeInterval

    /// False whenever the request is not shown whole; then the card offers Deny and Answer in
    /// Terminal only, and the coordinator refuses `allow` for it.
    var canAllow: Bool { detail.complete }
}

// MARK: - Which requests are offered (5.3 rules 2 to 4)

enum LocalApprovalRules {
    /// Tools the island never offers: their answer is not an allow or a deny.
    static let excludedTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    static let sessionCap = 4

    /// The audit reason a request is not offered, or nil when it is. Rule 1 (the switch for the
    /// agent) is the caller's.
    static func refusal(tool: String, sessionKnown: Bool, waitingInSession: Int) -> String? {
        if !sessionKnown { return "local_unknown_session" }
        if excludedTools.contains(where: { $0.lowercased() == tool.lowercased() }) { return "local_interaction_tool" }
        if waitingInSession >= sessionCap { return "local_session_cap" }
        return nil
    }
}

// MARK: - When a decision counts (5.5 rules 2 to 5)

enum ApprovalInput: Equatable {
    case buttonClick, chord, accessibilityPress
}

/// Whether a decision for one request is allowed now. Pure: the controller feeds it events with
/// the time, and never island coordinates. Rule 1 (the island is the user's) and the click count
/// are the controller's checks; this answers rules 2 to 5.
struct ApprovalArming: Equatable {
    /// How long a request is on screen, with its buttons in the same place, before it can be answered.
    static let delay: TimeInterval = 1.0

    private var shownID: String?
    private var shownFrame: CGRect?
    private var shownSince: TimeInterval?
    private var touch = false
    private var focusOnCard = false
    /// The pointer's screen position at the open; nil until a first sample when none was known.
    private var keptPointer: CGPoint?
    private var hasBaseline = false

    init() {}

    /// The open card was drawn, with its buttons at `frame`. The clock restarts when the request
    /// or the frame is not the one already shown.
    mutating func shown(id: String, frame: CGRect, at time: TimeInterval) {
        if shownID != id || shownFrame != frame || shownSince == nil { shownSince = time }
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
        touch = false
        focusOnCard = false
        keptPointer = pointerOnScreen
        hasBaseline = pointerOnScreen != nil
    }

    /// A pointer sample. A touch only when it is inside the island at a screen position other than
    /// the one kept at the open: the island opening, growing or moving under a still pointer
    /// changes the position in its own coordinates, never on screen. With no position kept, the
    /// first sample is the baseline and is no touch.
    mutating func pointer(onScreen point: CGPoint, insideIsland: Bool) {
        guard hasBaseline else {
            keptPointer = point
            hasBaseline = true
            return
        }
        if insideIsland, point != keptPointer { touch = true }
    }

    /// A click in the island, a key that moved the highlight, or a VoiceOver move by the user.
    mutating func touched(at time: TimeInterval) { touch = true }

    /// Whether the island's one highlight (or the VoiceOver cursor) is on the card now.
    mutating func focus(onCard: Bool) { focusOnCard = onCard }

    /// When the open card arms, for the one redraw timer; nil when no card is shown.
    var armsAt: TimeInterval? { shownSince.map { $0 + Self.delay } }

    func isArmed(id: String, at time: TimeInterval) -> Bool {
        guard id == shownID, let since = shownSince else { return false }
        return time - since >= Self.delay
    }

    /// The request id is the one the card was armed for, it has been on screen for `delay`, and a
    /// chord also needs a touch in this open and focus on the card. A button click and an
    /// accessibility press need neither.
    func permits(id: String, input: ApprovalInput, at time: TimeInterval) -> Bool {
        guard isArmed(id: id, at: time) else { return false }
        switch input {
        case .buttonClick, .accessibilityPress: return true
        case .chord: return touch && focusOnCard
        }
    }
}

// MARK: - One queue per session (5.4)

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
