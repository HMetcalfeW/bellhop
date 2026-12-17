import Foundation

/// Tells what the user typed from text another program put in the same prompt.
///
/// A message another Claude session sends reaches this one wrapped in an element, and a title or a summary
/// made from it would describe somebody else's words. So these elements come out and only the user's own text
/// is kept. The forms below are the ones seen in session transcripts; the exact `UserPromptSubmit.prompt` text
/// of each is still to be captured, so a prompt shaped differently is treated as the user's own.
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

    /// `raw` without its relayed elements and with the text around them kept, `raw` itself when it holds
    /// none, and nil when the elements were all there was.
    ///
    /// An element runs from its opening tag to the closing tag of the same name, nested ones of that name
    /// included. An opening tag with no closer counts only at the start of the prompt, or in a prompt the hook
    /// cut, where the closer may be among the dropped characters. Anywhere else the user typed it, and what
    /// follows is theirs. The same holds for the introducing line: it goes only when an element follows it
    /// at once, so the sentence in the user's own prose stays. A user who types a whole element, closer and
    /// all, cannot be told from a relay, so it comes out wherever it stands, inside a code span too.
    static func userText(_ raw: String) -> String? {
        let chars = Array(raw)
        let cut = chars.count == hookCutLength && chars.last == "…"
        var pieces: [String] = []
        var current = ""
        var removed = false
        var i = 0
        while i < chars.count {
            guard let tag = relayedTag(chars, at: i) else {
                current.append(chars[i])
                i += 1
                continue
            }
            if tag.terminated, let end = elementEnd(chars, from: tag.end, form: tag.form) {
                removed = true
                pieces.append(current)
                current = ""
                i = end
            } else if cut || chars[..<i].allSatisfy(\.isWhitespace) {
                removed = true
                i = chars.count
            } else {
                current.append(contentsOf: chars[i..<tag.end])
                i = tag.end
            }
        }
        guard removed else { return raw }
        pieces.append(current)
        let text = pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    // MARK: The forms

    /// A relayed element's tag name and the attribute that makes a tag of that name one. A `channel` without
    /// a `source` is other markup, such as an RSS feed's.
    private struct Form {
        let opening: [Character]
        let closing: [Character]
        let attribute: String

        init(_ name: String, attribute: String) {
            opening = Array("<" + name)
            closing = Array("</" + name + ">")
            self.attribute = attribute
        }

        /// Whether `attributes`, a tag's text with its quoted values taken out, names the attribute on its
        /// own: `from-name=` is not `from=`.
        func names(_ attributes: String) -> Bool {
            attributes.range(of: "(^|\\s)" + attribute + "\\s*=", options: .regularExpression) != nil
        }
    }

    private static let forms = [
        Form("channel", attribute: "source"),
        Form("cross-session-message", attribute: "from"),
        Form("agent-message", attribute: "from"),
    ]

    /// The line that introduces a message another session sent.
    private static let introduction = Array("Another Claude session sent a message:")

    /// A relayed element's opening tag: the form it opens, the index after its `>` (or the end of the text
    /// when the text stops inside the tag), and whether the `>` was there.
    private struct Tag {
        let form: Int
        let end: Int
        let terminated: Bool
    }

    // MARK: Reading the elements

    /// The relayed element that starts at `i`, given as its opening tag. It starts at the introducing line
    /// when `i` is where that line starts and an opening tag follows its line break at once.
    private static func relayedTag(_ c: [Character], at i: Int) -> Tag? {
        if c[i] == "<" { return openingTag(c, at: i) }
        guard c[i] == introduction[0], matches(introduction, in: c, at: i) else { return nil }
        let lineEnd = i + introduction.count
        guard lineEnd + 1 < c.count, c[lineEnd].isNewline else { return nil }
        return openingTag(c, at: lineEnd + 1)
    }

    /// The opening tag at `i` of one of the forms: its name, whitespace and an attribute list that names the
    /// form's attribute.
    private static func openingTag(_ c: [Character], at i: Int) -> Tag? {
        for (index, form) in forms.enumerated() where matches(form.opening, in: c, at: i) {
            let nameEnd = i + form.opening.count
            guard nameEnd < c.count, c[nameEnd].isWhitespace else { return nil }
            var quote: Character?
            var attributes = ""
            var j = nameEnd
            while j < c.count {
                let ch = c[j]
                j += 1
                if let open = quote {
                    if ch == open { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == ">" {
                    return form.names(attributes) ? Tag(form: index, end: j, terminated: true) : nil
                } else {
                    attributes.append(ch)
                }
            }
            return form.names(attributes) ? Tag(form: index, end: c.count, terminated: false) : nil
        }
        return nil
    }

    /// The index after the closer that matches an element of form `index` whose body starts at `bodyStart`;
    /// nil when there is none. Only that form's own tags count: another form's closer closes nothing here.
    private static func elementEnd(_ c: [Character], from bodyStart: Int, form index: Int) -> Int? {
        let closing = forms[index].closing
        var depth = 1
        var j = bodyStart
        while j < c.count {
            guard c[j] == "<" else {
                j += 1
                continue
            }
            if matches(closing, in: c, at: j) {
                depth -= 1
                j += closing.count
                if depth == 0 { return j }
            } else if let nested = openingTag(c, at: j), nested.form == index, nested.terminated {
                depth += 1
                j = nested.end
            } else {
                j += 1
            }
        }
        return nil
    }

    private static func matches(_ pattern: [Character], in c: [Character], at i: Int) -> Bool {
        i + pattern.count <= c.count && c[i..<(i + pattern.count)].elementsEqual(pattern)
    }
}
