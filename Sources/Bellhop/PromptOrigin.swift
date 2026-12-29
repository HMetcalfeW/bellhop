import Foundation

/// Tells what the user typed from text another program put in the same prompt. A message from another Claude
/// session arrives wrapped in an element, and a title made from it would describe somebody else's words. Only
/// these forms are recognised. Any other shape is taken as the user's own.
///
///     <channel source="…">…</channel>
///     <agent-message from="…">…</agent-message>
///     <cross-session-message from="…" from-name="…" from-mode="…">…</cross-session-message>
///
/// A message from another session is also introduced by the line `Another Claude session sent a message:`,
/// which goes with the element. A queued `agent-message` can start the prompt without it.
enum PromptOrigin {
    /// A prompt's length once the hook has cut it: 4,000 characters and an ellipsis.
    static let hookCutLength = 4_001

    /// The longest opening tag, in Unicode scalars with `<` and `>`. Reading on for a `>` that may never come
    /// would make the cost grow with the text that follows.
    static let maxTagLength = 512

    /// `raw` without its relayed elements: `raw` itself when it has none, nil when they were all there was.
    ///
    /// An element runs to the closing tag of the same name, nested ones included. An opening tag with no closer
    /// counts only at the start (after only whitespace and whole elements) or in a prompt the hook cut, where
    /// the closer may be gone. Anywhere else, it is text the user typed. The introducing line goes only when an
    /// opening tag follows it after only whitespace. A whole element the user typed cannot be told from a relay, so
    /// it comes out even inside a code span.
    static func userText(_ raw: String) -> String? { measure(raw).text }

    /// `userText` and its step count, so a test can hold the cost to the prompt's length. One pass finds and
    /// pairs the tags, reading each for at most `maxTagLength` scalars, and the pass that builds the text only
    /// looks them up.
    static func measure(_ raw: String) -> (text: String?, steps: Int) {
        // The hook clips by `String.count`, so the cut is told in characters, not scalars.
        let cut = raw.count == hookCutLength && raw.last == "…"
        // Read as Unicode scalars: a combining mark, joiner or prepended scalar beside a delimiter would
        // otherwise fuse with it into one character, and the element would go unseen.
        var scan = Scan(Array(raw.unicodeScalars), cut: cut)
        let chars = scan.chars
        var pieces: [String] = []
        var current = String.UnicodeScalarView()
        var removed = false
        var leading = true
        var i = 0
        while i < chars.count {
            scan.steps += 1
            guard let tag = scan.relayedTag(at: i) else {
                current.append(chars[i])
                leading = leading && chars[i].properties.isWhitespace
                i += 1
                continue
            }
            if let end = tag.closedAt {
                removed = true
                pieces.append(String(current))
                current = String.UnicodeScalarView()
                i = end
                // A mark right after the closing `>` is part of that character, so it goes with the element.
                while i < chars.count, extendsClosingBracket(chars[i]) {
                    scan.steps += 1
                    i += 1
                }
            } else if cut || leading {
                removed = true
                i = chars.count
            } else if tag.terminated {
                current.append(contentsOf: chars[i..<tag.end])
                i = tag.end
                leading = false
            } else {
                // The text stops inside this tag, so there is no end to jump to. An element inside that unclosed
                // value still counts, so read on from the next scalar.
                current.append(chars[i])
                i += 1
                leading = false
            }
        }
        guard removed else { return (raw, scan.steps) }
        pieces.append(String(current))
        let text = pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return (text.isEmpty ? nil : text, scan.steps)
    }

    private static func extendsClosingBracket(_ scalar: Unicode.Scalar) -> Bool {
        String(">" + String(scalar)).count == 1
    }

    // MARK: The forms

    /// A relayed element's tag name and the attribute that makes a tag of that name one. A `channel` without
    /// a `source` is other markup, such as an RSS feed's.
    private struct Form {
        let opening: [Unicode.Scalar]
        let closing: [Unicode.Scalar]
        let attribute: [Unicode.Scalar]

        init(_ name: String, attribute: String) {
            opening = Array(("<" + name).unicodeScalars)
            closing = Array(("</" + name + ">").unicodeScalars)
            self.attribute = Array(attribute.unicodeScalars)
        }
    }

    private static let forms = [
        Form("channel", attribute: "source"),
        Form("cross-session-message", attribute: "from"),
        Form("agent-message", attribute: "from"),
    ]

    private static let introduction = Array("Another Claude session sent a message:".unicodeScalars)

    /// A relayed element's opening tag. `end` is after its `>`, or the text's end when the text stops inside the
    /// tag (`terminated` false). `closedAt` is after the element's closing tag.
    private struct Tag {
        let form: Int
        let end: Int
        let terminated: Bool
        var closedAt: Int?
    }

    // MARK: Reading the elements

    /// The relayed opening tags of a prompt, found in one pass and each paired with its closing tag.
    private struct Scan {
        let chars: [Unicode.Scalar]
        /// Whether the hook cut the prompt, so that a tag the text stops inside may have lost its end.
        private let cut: Bool
        var steps = 0
        private var tags: [Int: Tag] = [:]

        init(_ chars: [Unicode.Scalar], cut: Bool) {
            self.chars = chars
            self.cut = cut
            findTags()
        }

        /// The tag whose element starts at `i`: an opening tag there, or the line that introduces one when an
        /// opening tag follows it after nothing but whitespace.
        mutating func relayedTag(at i: Int) -> Tag? {
            if chars[i] == "<" { return tags[i] }
            guard chars[i] == introduction[0], matches(introduction, at: i) else { return nil }
            var next = i + introduction.count
            while next < chars.count, chars[next].properties.isWhitespace {
                steps += 1
                next += 1
            }
            return tags[next]
        }

        /// A closing tag ends the latest open element of its own form, so nested ones pair off. Whatever a
        /// recognised tag holds in quotes is ignored, so a closer in one form's attribute ends no element of
        /// another. In a hook-cut prompt, a tag that the text stops inside reaches to the end, so a closer in its
        /// unfinished value ends nothing either. In any other prompt, a quote that never closes is a stray one in
        /// prose, and a closer after it counts.
        ///
        /// A tag without the required attribute does not count toward depth: a relayed body is likelier to
        /// mention one in prose, with no closer, than to hold a balanced pair, and counting it would swallow the
        /// element's own closer.
        private mutating func findTags() {
            var open = Array(repeating: [Int](), count: forms.count)
            var insideTag = 0
            for i in chars.indices {
                steps += 1
                guard chars[i] == "<", i >= insideTag else { continue }
                if let form = closedForm(at: i) {
                    if let start = open[form].popLast() {
                        tags[start]?.closedAt = i + forms[form].closing.count
                    }
                } else if let tag = openingTag(at: i) {
                    tags[i] = tag
                    if tag.terminated || cut { insideTag = tag.end }
                    if tag.terminated { open[tag.form].append(i) }
                }
            }
        }

        private mutating func closedForm(at i: Int) -> Int? {
            for (index, form) in forms.enumerated() where matches(form.closing, at: i) { return index }
            return nil
        }

        /// The opening tag of a form at `i`: its name, whitespace and attributes, one of them the form's own, up
        /// to the first `>` outside quotes. The text may stop inside it, but it cannot pass `maxTagLength` or
        /// hold a `<` outside quotes. A quote opens a value only straight after `=`. Another quote is part of the
        /// tag once a value has closed, since a value may hold a raw, escaped or doubled quote
        /// (`Bob "Bobby" Smith`). It ends the candidate when no value has closed (`source=x">`) or the last one
        /// held `<` or `>`: that was an open quote in prose that ran into the next tag, and a later `isn't` must
        /// not swallow the closer or the element that follows.
        private mutating func openingTag(at i: Int) -> Tag? {
            for (index, form) in forms.enumerated() where matches(form.opening, at: i) {
                let nameEnd = i + form.opening.count
                guard nameEnd < chars.count, chars[nameEnd].properties.isWhitespace else { return nil }
                let limit = min(chars.count, i + maxTagLength)
                var quote: Unicode.Scalar?
                var attributes: [Unicode.Scalar] = []
                var valueNext = false
                var strayQuoteIsPartOfValue = false
                var j = nameEnd
                while j < limit {
                    steps += 1
                    let ch = chars[j]
                    j += 1
                    if let open = quote {
                        if ch == open { quote = nil } else if ch == "<" || ch == ">" { strayQuoteIsPartOfValue = false }
                    } else if ch == "\"" || ch == "'" {
                        if valueNext {
                            quote = ch
                            valueNext = false
                            strayQuoteIsPartOfValue = true
                        } else if strayQuoteIsPartOfValue {
                            attributes.append(ch)
                        } else {
                            return nil
                        }
                    } else if ch == ">" {
                        return names(form.attribute, in: attributes) ? Tag(form: index, end: j, terminated: true) : nil
                    } else if ch == "<" {
                        return nil
                    } else {
                        attributes.append(ch)
                        if !ch.properties.isWhitespace { valueNext = ch == "=" }
                    }
                }
                guard limit == chars.count else { return nil }
                return names(form.attribute, in: attributes) ? Tag(form: index, end: j, terminated: false) : nil
            }
            return nil
        }

        /// Whether `attributes`, a tag's text with its quoted values taken out, names `attribute` on its own:
        /// whitespace before it, then optional whitespace and `=`, so `from-name=` is not `from=`.
        private mutating func names(_ attribute: [Unicode.Scalar], in attributes: [Unicode.Scalar]) -> Bool {
            var start = 0
            while start + attribute.count < attributes.count {
                steps += 1
                if start == 0 || attributes[start - 1].properties.isWhitespace,
                   attributes[start...].starts(with: attribute) {
                    var after = start + attribute.count
                    while after < attributes.count, attributes[after].properties.isWhitespace {
                        steps += 1
                        after += 1
                    }
                    if after < attributes.count, attributes[after] == "=" { return true }
                }
                start += 1
            }
            return false
        }

        private mutating func matches(_ pattern: [Unicode.Scalar], at i: Int) -> Bool {
            steps += 1
            return i + pattern.count <= chars.count && chars[i..<(i + pattern.count)].elementsEqual(pattern)
        }
    }
}
