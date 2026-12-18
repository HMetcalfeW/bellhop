import Foundation

// The signals behind a working row's second line. Everything here is pure: a clock, a turn
// start or a transcript read is always passed in, so a caller decides when and where it runs.

// MARK: - Plan steps

/// One to-do (Claude `TodoWrite`) or plan step (Codex `update_plan`). The full text is kept, so a
/// scrubber can see all of it; only a row cuts it.
struct PlanStep: Equatable, Sendable {
    enum Status: Equatable, Sendable { case pending, inProgress, completed }

    static let maxSteps = 20
    static let maxLength = 1_500

    var content: String
    /// The present-tense form Claude writes beside `content`. Codex steps have none.
    var activeForm: String?
    var status: Status

    /// What a row says while the step is in progress.
    var rowText: String { activeForm ?? content }
}

/// The steps one `TodoWrite` or `update_plan` call carried, and when it happened.
struct PlanSnapshot: Equatable, Sendable {
    var steps: [PlanStep]
    var at: Date

    /// Nil for any other tool, for a call made inside a subagent (its steps are not the session's),
    /// and for an input with no readable step.
    init?(tool: String, input: [String: Any], agentID: String?, at: Date) {
        guard agentID.map(\.isEmpty) ?? true else { return nil }
        let steps: [PlanStep]
        switch tool {
        case "TodoWrite": steps = Self.steps(input["todos"], text: "content", activeForm: "activeForm")
        case "update_plan": steps = Self.steps(input["plan"], text: "step", activeForm: nil)
        default: return nil
        }
        guard !steps.isEmpty else { return nil }
        self.steps = steps
        self.at = at
    }

    /// The in-progress step, only when the call was made at or after `turnStart`. A plan from an
    /// earlier turn describes work the agent has since left. A nil `turnStart` accepts any plan.
    func activeStep(since turnStart: Date?) -> PlanStep? {
        if let turnStart, at < turnStart { return nil }
        return steps.first { $0.status == .inProgress }
    }

    private static func steps(_ raw: Any?, text textKey: String, activeForm formKey: String?) -> [PlanStep] {
        guard let items = raw as? [[String: Any]] else { return [] }
        return items.prefix(PlanStep.maxSteps).compactMap { item in
            guard let content = clipped(item[textKey] as? String) else { return nil }
            let form = formKey.flatMap { clipped(item[$0] as? String) }
            return PlanStep(content: content, activeForm: form, status: status(item["status"] as? String))
        }
    }

    private static func clipped(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(PlanStep.maxLength))
    }

    private static func status(_ raw: String?) -> PlanStep.Status {
        switch raw {
        case "in_progress": .inProgress
        case "completed": .completed
        default: .pending
        }
    }
}

// MARK: - Tool ledger

/// Which main-thread tools are running. The hooks can arrive out of order and an event can lack
/// its id, so a start and a finish are matched by id, with two fallbacks: a finish seen before its
/// start is remembered so the late start never opens, and an event without an id opens or closes
/// an anonymous slot.
struct ToolLedger: Equatable, Sendable {
    /// The label of the newest tool start, kept after the tool finishes.
    struct Label: Equatable, Sendable {
        var text: String
        var at: Date
    }

    /// Finishes remembered ahead of their start. Bounded so a stream of ids that never start
    /// cannot grow it.
    static let rememberedFinishes = 64

    private var open: [String: Date] = [:]
    private var anonymous: [Date] = []
    private var finishedEarly: [String] = []
    private var clearedAt: Date?
    private(set) var latest: Label?

    var isRunning: Bool { !open.isEmpty || !anonymous.isEmpty }

    mutating func start(id: String?, label: String, at: Date) {
        guard isAfterClear(at) else { return }
        if !label.isEmpty, latest.map({ at >= $0.at }) ?? true { latest = Label(text: label, at: at) }
        guard let id, !id.isEmpty else {
            anonymous.append(at)
            return
        }
        if let early = finishedEarly.firstIndex(of: id) {
            finishedEarly.remove(at: early)
            return
        }
        open[id] = at
    }

    mutating func finish(id: String?, at: Date) {
        guard isAfterClear(at) else { return }
        guard let id, !id.isEmpty else {
            if !anonymous.isEmpty { anonymous.removeFirst() }
            return
        }
        if open.removeValue(forKey: id) != nil { return }
        finishedEarly.append(id)
        if finishedEarly.count > Self.rememberedFinishes { finishedEarly.removeFirst() }
    }

    /// Forgets every tool, its label and its remembered finishes. Events at or before `at` that
    /// arrive afterwards belong to the work being cleared, so they are ignored.
    mutating func clear(at: Date) {
        open = [:]
        anonymous = []
        finishedEarly = []
        latest = nil
        clearedAt = at
    }

    private func isAfterClear(_ at: Date) -> Bool { clearedAt.map { at > $0 } ?? true }
}

// MARK: - Message text

enum ActivitySignals {
    /// The longest sentence a row line shows, ellipsis included.
    static let sentenceLimit = 120

    /// The last sentence of an agent message, at most `sentenceLimit` characters, with markdown
    /// markers removed. Nil when the message has no prose (empty, or only a fenced block).
    static func lastSentence(_ message: String) -> String? {
        let scan = MessageScan(message)
        guard let range = scan.lastSentence() else { return nil }
        var text = String(scan.chars[range])
        for marker in ["**", "__", "`"] { text = text.replacingOccurrences(of: marker, with: "") }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber) else { return nil }
        return clip(text)
    }

    /// The question an agent ends a message with: the last sentence, when the message ends with a
    /// `?` outside a code span or a fenced block once trailing markdown is set aside. The text is
    /// not shortened, so the row can show it word for word.
    static func closingQuestion(_ message: String) -> String? {
        let scan = MessageScan(message)
        guard let range = scan.lastSentence(), scan.chars[range.upperBound - 1] == "?",
              !scan.isCode[range.upperBound - 1]
        else { return nil }
        let text = String(scan.chars[range])
        guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber) else { return nil }
        return text
    }

    /// A message's sentence for a turn that began at `turnStart`. A message written before the
    /// turn belongs to the previous one. A nil `turnStart` (unknown after a restart) accepts it.
    static func sentence(from message: (text: String, at: Date)?, since turnStart: Date?) -> ActivityHold.Signal? {
        guard let message else { return nil }
        if let turnStart, message.at < turnStart { return nil }
        guard let text = lastSentence(message.text) else { return nil }
        return ActivityHold.Signal(text: text, at: message.at)
    }

    private static func clip(_ text: String) -> String {
        guard text.count > sentenceLimit else { return text }
        var cut = String(text.prefix(sentenceLimit - 1))
        // Break at a word boundary unless that would discard most of the line.
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > sentenceLimit / 2 {
            cut = String(cut[..<space])
        }
        while let last = cut.last, last.isWhitespace || ",;:-".contains(last) { cut.removeLast() }
        return cut + "…"
    }
}

/// A message as characters with a parallel mask of the ones inside a code span, after fenced
/// blocks are dropped. Sentence boundaries and the closing `?` are read from it, so a `.` or `?`
/// inside code never counts.
private struct MessageScan {
    let chars: [Character]
    let isCode: [Bool]

    init(_ message: String) {
        chars = Array(Self.withoutFences(message))
        isCode = Self.codeMask(chars)
    }

    /// The range of the last sentence, leading list and heading markers and trailing markdown
    /// excluded. Every newline ends a sentence, as does `.`, `!` or `?` followed by whitespace.
    /// A closing bracket or quote is trimmed only with its opener, never from inside the sentence.
    func lastSentence() -> Range<Int>? {
        var end = chars.count
        var openers: Set<Character> = []
        while end > 0 {
            let c = chars[end - 1]
            if c.isWhitespace || (!isCode[end - 1] && Self.emphasis.contains(c)) {
                end -= 1
            } else if !isCode[end - 1], let opener = Self.closers[c], isOpenedAtStart(opener, before: end - 1) {
                openers.insert(opener)
                end -= 1
            } else if !isCode[end - 1], let opener = Self.closers[c], !hasOpener(opener, before: end - 1) {
                end -= 1
            } else {
                break
            }
        }
        guard end > 0 else { return nil }
        let start = skipLeadingMarkup(from: sentenceStart(before: end), to: end, openers: openers)
        return start < end ? start..<end : nil
    }

    private static let terminators: Set<Character> = [".", "!", "?"]
    private static let emphasis: Set<Character> = ["*", "_", "~"]
    private static let bullets: Set<Character> = ["-", "*", "+"]
    private static let closers: [Character: Character] = [")": "(", "]": "[", "\"": "\"", "”": "“", "’": "‘"]

    /// Where the sentence ending at `end` begins, before leading markers are skipped.
    private func sentenceStart(before end: Int) -> Int {
        var i = end - 2
        while i >= 0 {
            if !isCode[i], chars[i].isNewline || (Self.terminators.contains(chars[i]) && chars[i + 1].isWhitespace) {
                return i + 1
            }
            i -= 1
        }
        return 0
    }

    private func hasOpener(_ opener: Character, before end: Int) -> Bool {
        let start = sentenceStart(before: end + 1)
        return (start..<end).contains { chars[$0] == opener && !isCode[$0] }
    }

    /// True when the sentence ending at `end` begins with `opener`, so a closer after it can go too.
    private func isOpenedAtStart(_ opener: Character, before end: Int) -> Bool {
        let first = skipLeadingMarkup(from: sentenceStart(before: end + 1), to: end, openers: [])
        return first < end && chars[first] == opener
    }

    private func skipLeadingMarkup(from first: Int, to end: Int, openers: Set<Character>) -> Int {
        var i = first
        while i < end {
            let c = chars[i]
            let next = i + 1 < end ? chars[i + 1] : nil
            if c.isWhitespace || c == ">" || c == "#" || Self.emphasis.contains(c) || openers.contains(c) {
                i += 1
            } else if Self.bullets.contains(c), next?.isWhitespace == true {
                i += 1
            } else {
                break
            }
        }
        return i
    }

    /// Drops lines from an opening fence through its closing fence (or the end of the message).
    private static func withoutFences(_ message: String) -> String {
        var kept: [Substring] = []
        var fence: Character?
        for line in message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let indent = line.drop { $0 == " " }
            let marker = indent.first
            let isFence = line.count - indent.count <= 3 && (indent.hasPrefix("```") || indent.hasPrefix("~~~"))
            if let open = fence {
                if isFence, marker == open { fence = nil }
            } else if isFence {
                fence = marker
            } else {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }

    /// Marks each backtick run and the text up to the next run of the same length. A run with no
    /// partner is literal text.
    private static func codeMask(_ chars: [Character]) -> [Bool] {
        var mask = [Bool](repeating: false, count: chars.count)
        var i = 0
        while i < chars.count {
            guard chars[i] == "`" else {
                i += 1
                continue
            }
            let length = run(chars, at: i)
            var j = i + length
            var close: Int?
            while j < chars.count {
                if chars[j] == "`" {
                    let other = run(chars, at: j)
                    if other == length {
                        close = j
                        break
                    }
                    j += other
                } else {
                    j += 1
                }
            }
            guard let close else {
                i += length
                continue
            }
            for k in i..<(close + length) { mask[k] = true }
            i = close + length
        }
        return mask
    }

    private static func run(_ chars: [Character], at start: Int) -> Int {
        var n = 0
        while start + n < chars.count, chars[start + n] == "`" { n += 1 }
        return n
    }
}

// MARK: - Hold

/// The line a working row shows, kept steady between model-written changes.
struct ActivityHold: Equatable, Sendable {
    /// A text and the time of the event behind it.
    struct Signal: Equatable, Sendable {
        var text: String
        var at: Date
    }

    /// What the row would show at once, and the turn it belongs to (a prompt serial).
    struct Candidate: Equatable, Sendable {
        var text: String
        var turn: Int
    }

    /// The rungs 1 to 3 change at most this often. Rung 0 (background work) and rung 4 (the
    /// fallback) follow the session live.
    static let holdInterval: TimeInterval = 15
    /// Without a tool running or an event for this long, a held rung dims.
    static let dimAfter: TimeInterval = 120

    var text: String
    var rung: Int
    var turn: Int
    /// When `text` was last replaced.
    var changedAt: Date
    var dim: Bool

    static func isHeld(rung: Int) -> Bool { (1...3).contains(rung) }

    /// The newer of the last sentence and the newest tool label by event time. A tie goes to the
    /// sentence: a label only wins by happening after the agent last spoke.
    static func newer(sentence: Signal?, tool: Signal?) -> Signal? {
        guard let sentence else { return tool }
        guard let tool else { return sentence }
        return tool.at > sentence.at ? tool : sentence
    }

    /// The line to show. `previous` is what the last call returned (nil after a phase change, so
    /// the new phase applies at once). A held rung keeps its text until `holdInterval` has passed,
    /// except across a turn, where the candidate applies at once. `lastEventAt` is the newest
    /// main-thread or subagent event, so the next one clears a dim.
    static func choose(
        previous: ActivityHold?, candidate: Candidate, now: Date,
        toolRunning: Bool, lastEventAt: Date, rung: Int
    ) -> ActivityHold {
        var shown = settle(previous: previous, candidate: candidate, now: now, rung: rung)
        shown.dim = isHeld(rung: shown.rung) && !toolRunning && now.timeIntervalSince(lastEventAt) >= dimAfter
        return shown
    }

    private static func settle(previous: ActivityHold?, candidate: Candidate, now: Date, rung: Int) -> ActivityHold {
        let fresh = ActivityHold(text: candidate.text, rung: rung, turn: candidate.turn, changedAt: now, dim: false)
        guard var previous, previous.turn == candidate.turn else { return fresh }
        if previous.text == candidate.text {
            previous.rung = rung
            return previous
        }
        let holding = isHeld(rung: rung) && isHeld(rung: previous.rung)
        return holding && now.timeIntervalSince(previous.changedAt) < holdInterval ? previous : fresh
    }
}
