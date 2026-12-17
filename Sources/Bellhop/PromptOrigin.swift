import Foundation

/// Tells what the user typed from text another program put in the same prompt.
///
/// A message another Claude session sends reaches this one wrapped in an element, and a title or a summary
/// made from it would describe somebody else's words. So these elements come out and only the user's own text
/// is kept. These are the forms it recognises; a prompt shaped any other way is taken as the user's own.
///
///     <channel source="…">…</channel>
///     <agent-message from="…">…</agent-message>
///     <cross-session-message from="…" from-name="…" from-mode="…">…</cross-session-message>
///
/// A message from another session is also introduced by the line `Another Claude session sent a message:`,
/// which goes with the element; a queued `agent-message` can start the prompt without it.
enum PromptOrigin {
    /// A prompt's length once the hook has cut it: 4,000 characters and an ellipsis.
    static let hookCutLength = 4_001

    /// The longest an opening tag can be in Unicode scalars, `<` and `>` included. A relayed tag holds a few
    /// short attributes, and reading on for a `>` that may never come would make the cost grow with the text
    /// that follows.
    static let maxTagLength = 512

    /// `raw` without its relayed elements and with the text around them kept, `raw` itself when it holds
    /// none, and nil when the elements were all there was.
    ///
    /// An element runs from its opening tag to the closing tag of the same name, nested ones of that name
    /// included. An opening tag with no closer counts only at the start of the prompt, which stays so while
    /// nothing but whitespace and whole elements come before it, or in a prompt the hook cut, where the closer
    /// may be among the dropped characters. Anywhere else the user typed it, and what follows is theirs. The
    /// same holds for the introducing line: it goes only when an opening tag follows it after nothing but
    /// whitespace, so the sentence in the user's own prose stays. A user who types a whole element, closer and
    /// all, cannot be told from a relay, so it comes out wherever it stands, inside a code span too.
    ///
    /// The prompt is read as Unicode scalars, not characters: a combining mark or joiner right after a `>`, a
    /// quote or a closing tag, or a prepended scalar before a `<`, would otherwise join it into one character
    /// that is no delimiter, and the element would go unseen.
    static func userText(_ raw: String) -> String? { measure(raw).text }

    /// `userText` and the number of steps it took, so a test can hold the cost to the length of the prompt.
    /// One pass finds the tags and pairs each with its closer, a tag is read for at most `maxTagLength`
    /// scalars, and the pass that builds the text only looks tags up: a scalar is read a bounded number
    /// of times, whatever the prompt holds.
    static func measure(_ raw: String) -> (text: String?, steps: Int) {
        // The hook clips by `String.count`, so the cut is told in characters, not scalars.
        let cut = raw.count == hookCutLength && raw.last == "…"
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
                // The text stops inside this tag, so it has no end to jump to; an element inside the value that
                // never closes is an element all the same, so read on from the next scalar.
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

    /// Whether `scalar` joins a preceding `>` into one character, as a combining mark or a joiner does.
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

    /// The line that introduces a message another session sent.
    private static let introduction = Array("Another Claude session sent a message:".unicodeScalars)

    /// A relayed element's opening tag: the form it opens, the index after its `>` (or the end of the text
    /// when the text stops inside the tag), whether the `>` was there, and the index after the closing tag
    /// that ends its element, when there is one.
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

        /// A closing tag ends the latest element of its own form still open, so nested ones of that form pair
        /// off and another form's closer ends nothing; one with no element open ends nothing. The text of a
        /// recognised tag counts for nothing of any form, since a `<` quoted inside it is part of it: a closer
        /// quoted in one form's attribute must not end an element of another form. In a prompt the hook cut, a
        /// tag the text stops inside reaches to the end of the text, so what is quoted in its open value ends
        /// nothing either. In any other prompt a quote that never closes is a stray one in prose, and the
        /// closer after it is the element's own.
        ///
        /// A tag of an element's name that lacks the required attribute is not counted toward its depth. A relayed
        /// body that mentions such a tag in prose, with no closer, is likelier than a balanced pair, and counting
        /// it would swallow the element's own closer.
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

        /// The opening tag at `i` of one of the forms: its name, whitespace and an attribute list that names the
        /// form's attribute, ending at the first `>` outside quotes. The text may stop inside it, but not run
        /// past `maxTagLength` scalars or reach a `<` outside quotes. A quote opens a value only straight after
        /// `=`. Any other quote is an ordinary scalar of the tag when a value has closed before it, since a value
        /// may hold a raw, escaped or doubled quote, as in a display name `Bob "Bobby" Smith`. It ends the
        /// candidate when no value has closed yet, as in `source=x">`, or when the last one held a `<` or `>`:
        /// that was an open quote in prose that ran on into the next tag, and a quote mark after it, as in
        /// `isn't` or `"foo"`, must not swallow the closer or the element that follows.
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
