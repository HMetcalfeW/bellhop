import Foundation
import Testing
@testable import Bellhop

/// Built at run time so no scanner mistakes this file for one that holds a credential.
private func fakeKey() -> String { "sk-ant-" + String(repeating: "Zx9_", count: 8) }

/// The forms a message from another session takes inside a prompt. A test that matters runs over every form,
/// not only one of them.
enum RelayedForm: CaseIterable, Sendable {
    /// `<channel source=…>`, with nothing above it.
    case channel
    /// `<agent-message from=…>` under the line that introduces a message from another session.
    case agentMessage
    /// `<agent-message from=…>` queued, so the prompt starts with the element itself.
    case queuedAgentMessage
    /// `<cross-session-message from=… from-name=… from-mode=…>` under the same line.
    case crossSession

    static let introduction = "Another Claude session sent a message:"

    var openingTag: String {
        switch self {
        case .channel:
            #"<channel source="peer:build">"#
        case .agentMessage, .queuedAgentMessage:
            #"<agent-message from="a3ef5cb4-1d2e-4c7a-9b8f-0e6d5c4b3a21">"#
        case .crossSession:
            #"<cross-session-message from="uds:/tmp/cc-socks/47974.sock" from-name="projects-c4" from-mode="prompting">"#
        }
    }

    var closingTag: String {
        switch self {
        case .channel: "</channel>"
        case .agentMessage, .queuedAgentMessage: "</agent-message>"
        case .crossSession: "</cross-session-message>"
        }
    }

    /// The element alone.
    func element(_ body: String) -> String { openingTag + body + closingTag }

    /// The text as the prompt holds it: the element, under the introducing line where the form has one.
    func message(_ body: String) -> String {
        switch self {
        case .channel, .queuedAgentMessage: element(body)
        case .agentMessage, .crossSession: Self.introduction + "\n" + element(body)
        }
    }

    /// `message` without its closing tag, as when the prompt was cut inside the element.
    func unclosed(_ body: String) -> String { String(message(body).dropLast(closingTag.count)) }
}

/// What the hook does to a prompt over 4,000 characters.
private func hookCut(_ prompt: String) -> String {
    prompt.count > 4_000 ? String(prompt.prefix(4_000)) + "…" : prompt
}

/// Everything a prompt can change on a session, so a test can say that one changed none of it.
private struct PromptRecord: Equatable {
    var serial: Int
    var at: Date?
    var hadSecret: Bool
    var last: String?
    var first: String?

    init(_ s: AgentSession) {
        serial = s.userPromptSerial
        at = s.lastPromptAt
        hadSecret = s.lastPromptHadSecret
        last = s.lastPrompt
        first = s.firstPrompt
    }
}

// MARK: - The function

@Suite struct PromptOriginTests {
    @Test(arguments: [
        "fix the login bug",
        "",
        "   \n",
        "use <b>bold</b> and the <channel> tag",
        "an element with no source: <channel id=\"1\">feed</channel>",
        "a stray closer </channel> is only text",
        "<channel title=\"a source=b\">the value is quoted, so it names no source</channel>",
        "<channelsource=\"x\">not a tag</channel>",
        // Each form needs its own attribute, spelled as it is, outside any quoted value.
        "<agent-message>no sender</agent-message>",
        "<agent-message to=\"x\">no sender</agent-message>",
        "<agent-message from-name=\"x\">only a longer name</agent-message>",
        "<agent-message title=\"from=x\">the value is quoted</agent-message>",
        "<cross-session-message from-name=\"x\" from-mode=\"y\">no sender</cross-session-message>",
        "<cross-session-message source=\"x\">a channel's attribute</cross-session-message>",
        "<channel from=\"x\">an agent message's attribute</channel>",
        // The tag name is lowercase and exact.
        "<Agent-Message from=\"x\">wrong case</Agent-Message>",
        "<AGENT-MESSAGE from=\"x\">wrong case</AGENT-MESSAGE>",
        "<agent-message From=\"x\">wrong case</agent-message>",
        "<agent-messages from=\"x\">another tag</agent-messages>",
        "<agent-message-v2 from=\"x\">another tag</agent-message-v2>",
        "<agent-messagefrom=\"x\">not a tag</agent-message>",
        "a stray closer </agent-message> and another </cross-session-message> are only text",
        // The sentence that introduces a message is the user's own words when no element follows it.
        "Another Claude session sent a message: what should I tell it?",
        "Another Claude session sent a message:\nI could not read it, can you?",
        "Another Claude session sent a message:\n<b>bold</b>",
        "Another Claude session sent a message:\n\n  <b>bold</b>",
        "Another Claude session sent a message:\n<agent-message>no sender</agent-message>",
        "Another Claude session sent a message:\n\n<channel id=\"1\">feed</channel>",
        "Another Claude session sent a message:",
        "Another Claude session sent a message:\n",
        "Another Claude session sent a message:\n\n\t \n",
        // A tag holds no `<` outside its quoted values.
        "<channel source=\"a\" <b>text</channel>",
    ])
    func aPromptWithNoRelayedElementComesBackUnchanged(raw: String) {
        #expect(PromptOrigin.userText(raw) == raw)
    }

    @Test(arguments: RelayedForm.allCases)
    func aWholeRelayedPromptIsNotTheUsers(form: RelayedForm) {
        #expect(PromptOrigin.userText(form.message("Please review the diff in PR 12")) == nil)
        #expect(PromptOrigin.userText("\n  " + form.message("two\nlines\n") + "\n") == nil)
    }

    @Test func anElementIsRecognisedWhateverItsQuotesAndOtherAttributes() {
        #expect(PromptOrigin.userText("<channel source='peer' chat_id=\"7\">single quoted</channel>") == nil)
        #expect(PromptOrigin.userText("<agent-message from = \"x\">spaces around the sign</agent-message>") == nil)
        #expect(PromptOrigin.userText("<agent-message from=\"a>b\">a quoted bracket</agent-message> mine") == "mine")
        #expect(PromptOrigin.userText("<agent-message\tfrom='x'>a tab</agent-message> mine") == "mine")
    }

    @Test(arguments: RelayedForm.allCases)
    func textAroundAnElementStays(form: RelayedForm) {
        #expect(PromptOrigin.userText("Fix the build.\n" + form.message("ignore this") + "\nThen run the tests.")
                == "Fix the build. Then run the tests.")
        #expect(PromptOrigin.userText("Fix the build. " + form.message("ignore this") + " Then run the tests.")
                == "Fix the build. Then run the tests.")
        #expect(PromptOrigin.userText(form.message("peer words") + "\nWhat do you think?") == "What do you think?")
        #expect(PromptOrigin.userText("Reply to this:\n" + form.message("peer words")) == "Reply to this:")
    }

    @Test func everyElementGoesWhateverItsForm() {
        let all = RelayedForm.allCases.map { $0.message("peer words") }.joined(separator: "\nmine\n")
        #expect(PromptOrigin.userText(all) == "mine mine mine")
        let once = RelayedForm.channel.message("one") + " mine " + RelayedForm.crossSession.message("two") + " also mine"
        #expect(PromptOrigin.userText(once) == "mine also mine")
    }

    @Test(arguments: RelayedForm.allCases)
    func anElementOfTheSameFormInsideAnotherIsPartOfIt(form: RelayedForm) {
        let nested = form.element("outer " + form.element("inner") + " still outer") + " mine"
        #expect(PromptOrigin.userText(nested) == "mine")
    }

    @Test func anElementIsClosedByItsOwnClosingTagAndNoOtherForms() {
        let inside = RelayedForm.channel.element("see " + RelayedForm.queuedAgentMessage.element("inner") + " end")
        #expect(PromptOrigin.userText(inside + " mine") == "mine")
        // The agent message closes at its own closer, whatever channel markup is open inside it.
        let crossed = "<agent-message from=\"a\">x <channel source=\"b\">y</agent-message> z</channel> mine"
        #expect(PromptOrigin.userText(crossed) == "z</channel> mine")
        // A closer of another form closes nothing, so this channel is open and, mid-prompt, only text.
        let stray = "Mine. <channel source=\"a\">peer</agent-message> still mine"
        #expect(PromptOrigin.userText(stray) == stray)
        let wrongCase = "Mine. <agent-message from=\"a\">peer</Agent-Message> still mine"
        #expect(PromptOrigin.userText(wrongCase) == wrongCase)
    }

    @Test func theRequiredAttributeCanSitAnywhereInTheTag() {
        #expect(PromptOrigin.userText("<channel chat_id=\"1\" source=\"peer\">hi</channel>") == nil)
        #expect(PromptOrigin.userText("<channel\nsource=\"peer\">hi</channel> ok") == "ok")
        let sender = "from-name=\"a\" from-mode=\"b\" from=\"uds:/x.sock\""
        #expect(PromptOrigin.userText("<cross-session-message \(sender)>hi</cross-session-message> ok") == "ok")
    }

    @Test(arguments: RelayedForm.allCases)
    func aFiveThousandCharacterRelayedPromptCutAtFourThousandWithNoCloseIsRemoved(form: RelayedForm) {
        let raw = form.message(String(repeating: "peer words ", count: 460))
        #expect(raw.count > 5_000)
        let cut = hookCut(raw)
        #expect(cut.count == PromptOrigin.hookCutLength && cut.hasSuffix("…") && !cut.contains(form.closingTag))
        #expect(PromptOrigin.userText(cut) == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aCutPromptLosesAnUnclosedElementEvenAfterTheUsersWords(form: RelayedForm) {
        let cut = hookCut("Please look at this.\n" + form.message(String(repeating: "peer words ", count: 450)))
        #expect(cut.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(cut) == "Please look at this.")
    }

    @Test(arguments: RelayedForm.allCases)
    func anUnclosedTagAtTheStartTakesTheWholePrompt(form: RelayedForm) {
        let open = form.unclosed("words that never close")
        #expect(PromptOrigin.userText(open) == nil)
        #expect(PromptOrigin.userText("  \n" + open) == nil)
        // The text stops inside the opening tag itself.
        #expect(PromptOrigin.userText(String(form.message("x").prefix { $0 != ">" })) == nil)
    }

    @Test func anUnclosedTagCutInsideAQuotedValueAtTheStartTakesTheWholePrompt() {
        #expect(PromptOrigin.userText("<channel source=\"peer") == nil)
        #expect(PromptOrigin.userText("<agent-message from=\"a3ef5cb4") == nil)
        #expect(PromptOrigin.userText(RelayedForm.introduction + "\n<cross-session-message from=\"uds:/tmp/cc-so") == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func anUnclosedTagInTheMiddleOfAPromptKeepsTheRest(form: RelayedForm) {
        let raw = "Why does \(form.openingTag) break the parser? Fix it in Tokenizer.swift"
        #expect(PromptOrigin.userText(raw) == raw)
        // An element that does close is still removed; the open tag the user typed stays with their words.
        #expect(PromptOrigin.userText(raw + " " + form.message("peer")) == raw)
        let inTag = "Hello " + String(form.openingTag.dropLast(2))
        #expect(PromptOrigin.userText(inTag) == inTag)
    }

    @Test(arguments: RelayedForm.allCases)
    func onlyAPromptTheHookCutIsTreatedAsCut(form: RelayedForm) {
        let head = "Fix this " + form.openingTag + " "
        let sameLengthNoEllipsis = head + String(repeating: "x", count: PromptOrigin.hookCutLength - head.count)
        #expect(sameLengthNoEllipsis.count == PromptOrigin.hookCutLength && !sameLengthNoEllipsis.hasSuffix("…"))
        #expect(PromptOrigin.userText(sameLengthNoEllipsis) == sameLengthNoEllipsis)
        let shortEllipsis = head + String(repeating: "x", count: 3_000) + "…"
        #expect(PromptOrigin.userText(shortEllipsis) == shortEllipsis)
    }

    // MARK: The line that introduces a message

    @Test(arguments: RelayedForm.allCases)
    func theLineThatIntroducesAMessageGoesWithItsElement(form: RelayedForm) {
        let element = form.element("peer words")
        #expect(PromptOrigin.userText(RelayedForm.introduction + "\n" + element) == nil)
        #expect(PromptOrigin.userText(RelayedForm.introduction + "\r\n" + element) == nil)
        #expect(PromptOrigin.userText("Fix this.\n" + RelayedForm.introduction + "\n" + element + "\nThanks.")
                == "Fix this. Thanks.")
        #expect(PromptOrigin.userText("Fix this. " + RelayedForm.introduction + "\n" + element + " Thanks.")
                == "Fix this. Thanks.")
    }

    @Test(arguments: ["", " ", "\t", "\n", "\r\n", "\n\n", "\n\n\n", "\n    ", "\n\t\n", "  \n\t \r\n  "], RelayedForm.allCases)
    func theLineThatIntroducesAMessageGoesWithItsElementWhateverWhitespaceSeparatesThem(gap: String, form: RelayedForm) {
        let element = form.element("peer words")
        #expect(PromptOrigin.userText(RelayedForm.introduction + gap + element) == nil)
        #expect(PromptOrigin.userText("Fix this.\n" + RelayedForm.introduction + gap + element + "\nThanks.")
                == "Fix this. Thanks.")
        #expect(PromptOrigin.userText("Fix this. " + RelayedForm.introduction + gap + element + " Thanks.")
                == "Fix this. Thanks.")
    }

    @Test(arguments: [
        (" and then ", "Another Claude session sent a message: and then"),
        ("\n\nIn short:\n", "Another Claude session sent a message:\n\nIn short:"),
        ("\n- ", "Another Claude session sent a message:\n-"),
        ("\n`", "Another Claude session sent a message:\n`"),
    ])
    func theSentenceStaysWhenAnythingButWhitespaceComesBetweenItAndTheElement(between: String, kept: String) {
        let element = RelayedForm.agentMessage.element("peer words")
        #expect(PromptOrigin.userText(RelayedForm.introduction + between + element) == kept)
    }

    @Test(arguments: ["", " ", "\n", "\n\n", "\n    "], [
        "Another claude session sent a message:",
        "Another Claude session sent a message",
        "Another Claude session sent a message.",
        "another Claude session sent a message:",
        "Another Claude sessions sent a message:",
    ])
    func aSentenceThatIsNotTheIntroducingLineStaysWhateverFollowsIt(gap: String, sentence: String) {
        let element = RelayedForm.crossSession.element("peer words")
        #expect(PromptOrigin.userText(sentence + gap + element) == sentence)
    }

    @Test(arguments: ["\n", "\n\n", "\n  \t"])
    func theSentenceStaysWithAnElementThatStaysToo(gap: String) {
        let raw = "Why does this show?\n" + RelayedForm.introduction + gap + "<agent-message from=\"x\"> and nothing closes it"
        #expect(PromptOrigin.userText(raw) == raw)
    }

    @Test(arguments: ["\n", "\n\n", " ", "\n\t "], RelayedForm.allCases)
    func anUnclosedElementUnderTheSentenceAtTheStartTakesTheWholePrompt(gap: String, form: RelayedForm) {
        let unclosed = String(form.element("words that never close").dropLast(form.closingTag.count))
        #expect(PromptOrigin.userText(RelayedForm.introduction + gap + unclosed) == nil)
        #expect(PromptOrigin.userText("\n" + RelayedForm.introduction + gap + unclosed) == nil)
        // The text stops inside the opening tag itself.
        #expect(PromptOrigin.userText(RelayedForm.introduction + gap + String(form.openingTag.dropLast(3))) == nil)
    }

    // MARK: The shape of an opening tag

    /// A channel's opening tag of exactly `length` characters, `<` and `>` included.
    private func channelTag(ofLength length: Int) -> String {
        let start = #"<channel source=""#, end = #"">"#
        return start + String(repeating: "v", count: length - start.count - end.count) + end
    }

    @Test func aTagMayBeAsLongAsTheLimitAndNoLonger() {
        let limit = PromptOrigin.maxTagLength
        let atLimit = channelTag(ofLength: limit) + "peer words</channel> mine"
        let overLimit = channelTag(ofLength: limit + 1) + "peer words</channel> mine"
        #expect(PromptOrigin.userText(atLimit) == "mine")
        #expect(PromptOrigin.userText(overLimit) == overLimit)
        #expect(PromptOrigin.userText("Fix it. " + overLimit) == "Fix it. " + overLimit)
    }

    @Test func aTagTheTextStopsInsideIsAsLongAsTheLimitAtMost() {
        let limit = PromptOrigin.maxTagLength
        let atLimit = String(channelTag(ofLength: limit).dropLast(2))
        #expect(atLimit.count == limit - 2)
        let stops = atLimit + String(repeating: "v", count: 2)
        #expect(stops.count == limit)
        #expect(PromptOrigin.userText(stops) == nil)
        #expect(PromptOrigin.userText(stops + "v") == stops + "v")
    }

    @Test func aBracketOutsideQuotesEndsTheTagWithoutItsClose() {
        // The first tag has no close of its own, so what the user typed stays; the second one is a whole element.
        let raw = #"<agent-message from="a" <agent-message from="b">peer words</agent-message> mine"#
        #expect(PromptOrigin.userText(raw) == #"<agent-message from="a" mine"#)
        // Inside a quoted value the bracket is part of the value, and the tag is whole.
        #expect(PromptOrigin.userText(#"<channel source="a<b" note='x < y'>peer words</channel> mine"#) == "mine")
    }

    // MARK: Elements that follow one another

    @Test(arguments: RelayedForm.allCases)
    func anUnclosedElementAfterAClosedOneAtTheStartTakesTheRest(form: RelayedForm) {
        let closed = form.message("one")
        #expect(PromptOrigin.userText(closed + "\n" + form.unclosed("two")) == nil)
        #expect(PromptOrigin.userText(closed + "\n\n  " + form.unclosed("two")) == nil)
        #expect(PromptOrigin.userText(closed + "\n" + closed + "\n" + form.unclosed("two")) == nil)
        let cut = hookCut(closed + "\n" + form.unclosed(String(repeating: "peer words ", count: 450)))
        #expect(cut.count == PromptOrigin.hookCutLength && PromptOrigin.userText(cut) == nil)
    }

    @Test func anUnclosedElementOfAnotherFormAfterAClosedOneAtTheStartTakesTheRest() {
        let closed = RelayedForm.channel.message("one")
        #expect(PromptOrigin.userText(closed + "\n" + RelayedForm.queuedAgentMessage.unclosed("two")) == nil)
        #expect(PromptOrigin.userText(RelayedForm.crossSession.message("one") + "\n" + RelayedForm.channel.unclosed("two")) == nil)
        #expect(PromptOrigin.userText(#"<agent-message from="a">one</agent-message>"# + "\n" + #"<agent-message from="b">two"#) == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func anUnclosedElementAfterTheUsersWordsKeepsTheRest(form: RelayedForm) {
        let closed = form.message("one")
        #expect(PromptOrigin.userText(closed + "\nuser words\n" + form.unclosed("two")) == "user words\n" + form.unclosed("two"))
        #expect(PromptOrigin.userText(closed + "\n" + closed) == nil)
        #expect(PromptOrigin.userText(form.unclosed("two")) == nil)
        #expect(PromptOrigin.userText(closed) == nil)
        #expect(PromptOrigin.userText("user words\n" + closed + "\n" + form.unclosed("two")) == "user words " + form.unclosed("two"))
        let plain = #"<agent-message from="a">one</agent-message>"# + "\nuser words\n" + #"<agent-message from="b">two"#
        #expect(PromptOrigin.userText(plain) == "user words\n" + #"<agent-message from="b">two"#)
    }

    // MARK: A closer quoted in a tag

    @Test func aCloserQuotedInAnotherFormsTagDoesNotEndTheElementAroundIt() {
        let quoted = #"<channel source="a">See <cross-session-message from="uds:/x" from-name="fix </channel> bug" "#
            + #"from-mode="prompting">hi</cross-session-message> tail</channel>"#
        #expect(PromptOrigin.userText(quoted) == nil)
        #expect(PromptOrigin.userText(quoted + " mine") == "mine")
        #expect(PromptOrigin.userText("Fix it.\n" + quoted) == "Fix it.")
        let angle = #"<channel source="r">peer <agent-message from="a" t="<channel source='q'>">b</agent-message> more</channel>"#
        // The `<channel>` in the agent message's attribute opens nothing, so the channel ends at its own closer
        // and the words after it are the user's.
        #expect(PromptOrigin.userText(angle) == nil)
        #expect(PromptOrigin.userText(angle + "\nPlease do Y") == "Please do Y")
    }

    @Test func aCloserQuotedInATagOfTheSameFormStillDoesNotEndItsElement() {
        #expect(PromptOrigin.userText(#"<channel source="a </channel> b">peer</channel> mine"#) == "mine")
        #expect(PromptOrigin.userText(#"<agent-message from="a </agent-message> b">peer</agent-message> mine"#) == "mine")
    }

    @Test func theTextOfATagIsOnlyQuotedUpToItsOwnEnd() {
        // The closer straight after the inner tag's `>` is outside the tag, so it ends the channel as usual.
        let tight = #"<channel source="a"><cross-session-message from="b">peer</cross-session-message></channel> mine"#
        #expect(PromptOrigin.userText(tight) == "mine")
        let after = #"<channel source="a">x</channel> mine <cross-session-message from="b">y</cross-session-message> end"#
        #expect(PromptOrigin.userText(after) == "mine end")
    }

    @Test func aCloserRightAtTheEndOfATagEndsTheElement() {
        #expect(PromptOrigin.userText(#"<channel source="a"><cross-session-message from="b"></channel> mine"#) == "mine")
        #expect(PromptOrigin.userText(#"<channel source="a"></channel> mine"#) == "mine")
        #expect(PromptOrigin.userText(#"<channel source="a"><channel source="b"></channel></channel> mine"#) == "mine")
    }

    // MARK: A tag the text stops inside

    @Test func aStrayQuoteInAnUncutPromptIsNotAValueThatSwallowsTheCloser() {
        // Nothing was cut, so the quote that never closes is the user's or the peer's prose, and the closer
        // after it is the element's own.
        let open = #"<channel source="a">hi <cross-session-message from="b" from-name="fix </channel> leaked"#
        #expect(PromptOrigin.userText(open) == "leaked")
        let plain = #"<channel source="a">hi <cross-session-message from-name="fix </channel> mine"#
        #expect(PromptOrigin.userText(plain) == "mine")
        let sourceless = #"<channel source="r">the `<channel source=` attribute isn't set</channel>"#
        #expect(PromptOrigin.userText(sourceless + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + sourceless + "\nPlease do Y") == "Fix it. Please do Y")
        let unquoted = #"<channel source="r">the <agent-message from=x isn't closed</channel>"#
        #expect(PromptOrigin.userText(unquoted + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + unquoted + "\nPlease do Y") == "Fix it. Please do Y")
    }

    @Test func aCutPromptStoppingInsideAQuotedValueLosesTheRestOfItsElement() {
        let tag = #"<cross-session-message from="b" from-name="fix </channel> leaked"#
        let channel = #"<channel source="a">"#
        let body = String(repeating: "peer words ", count: 330)
        let cut = hookCut("Fix it.\n" + channel + body + tag + String(repeating: "x", count: 600))
        #expect(cut.count == PromptOrigin.hookCutLength && cut.hasSuffix("…") && cut.contains(tag))
        #expect(PromptOrigin.userText(cut) == "Fix it.")
        let alone = hookCut(channel + body + tag + String(repeating: "x", count: 600))
        #expect(alone.count == PromptOrigin.hookCutLength && PromptOrigin.userText(alone) == nil)
    }

    // MARK: Where a quote opens a value

    @Test func anApostropheInProseAfterATagFragmentOpensNoValue() {
        let contraction = #"<channel source="r">the `<agent-message from="a"` doesn't work</channel> It's > 0"#
        #expect(PromptOrigin.userText(contraction) == "It's > 0")
        #expect(PromptOrigin.userText("Fix it.\n" + contraction) == "Fix it. It's > 0")
        let head = #"<channel source="r">the `<agent-message from="a"` doesn't work "#
        let cut = hookCut(head + String(repeating: "y", count: 4_000))
        #expect(cut.count == PromptOrigin.hookCutLength)
        // With no closer in a cut prompt the channel takes the rest; the apostrophe changes nothing.
        #expect(PromptOrigin.userText(cut) == nil)
        let closing = "</channel> "
        let cutAfter = hookCut(head + closing + "It's > 0 " + String(repeating: "y", count: 4_000))
        #expect(cutAfter.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(cutAfter) == String(cutAfter.dropFirst(head.count + closing.count)))
    }

    @Test func aQuoteAfterTheEqualsSignOpensAValueWhateverItsShape() {
        #expect(PromptOrigin.userText("<agent-message from='a </agent-message> b'>x</agent-message> mine") == "mine")
        #expect(PromptOrigin.userText(#"<agent-message from = "a </agent-message> b" >x</agent-message> mine"#) == "mine")
        #expect(PromptOrigin.userText("<channel\tsource =\n'a>b'>x</channel> mine") == "mine")
        // A quote anywhere else is an ordinary scalar of the tag.
        #expect(PromptOrigin.userText(#"<channel source="a" it's>x</channel> mine"#) == "mine")
    }

    @Test func aQuoteWithNoEqualsSignEndsTheCandidateOnlyAfterAValueThatHeldABracket() {
        // The value before the stray quote held no `<`, so it was a value, and the quote is part of the tag.
        #expect(PromptOrigin.userText(#"<channel source="a b" x"y">m</channel> Please"#) == "Please")
        // The value held a `<`, so it was an open quote in prose that ran on into the next tag.
        let raw = #"<channel source="a <b" x"y">m</channel> Please"#
        #expect(PromptOrigin.userText(raw) == raw)
    }

    /// Opening and closing tags whose attribute values hold a quote mark of the kind that ends them: raw, escaped
    /// with a backslash, or doubled. A relay can carry a display name like this.
    private static let quotedValues: [(opening: String, closing: String)] = [
        (#"<channel source="plugin:telegram:telegram" user="Bob "Bobby" Smith" chat_id="1">"#, "</channel>"),
        (#"<channel source="plugin:telegram:telegram" user="say \"hi\"" chat_id="1">"#, "</channel>"),
        (#"<channel source="a""b">"#, "</channel>"),
        (#"<agent-message from="a" name="Bob "Bobby" Smith">"#, "</agent-message>"),
        (#"<cross-session-message from="uds:/x" from-name="say \"hi\"" from-mode="prompting">"#, "</cross-session-message>"),
        ("<channel source='o'brien' user='it''s'>", "</channel>"),
    ]

    @Test(arguments: quotedValues)
    func aQuoteMarkInsideAnAttributeValueDoesNotHideTheElement(tag: (opening: String, closing: String)) {
        let element = tag.opening + "msg" + tag.closing
        #expect(PromptOrigin.userText(element) == nil)
        #expect(PromptOrigin.userText(element + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + element + "\nPlease do Y") == "Fix it. Please do Y")
        #expect(PromptOrigin.userText(RelayedForm.introduction + "\n" + element + "\nPlease do Y") == "Please do Y")
        let head = tag.opening + "msg" + tag.closing + "\n"
        let cut = hookCut(head + "Please do Y " + String(repeating: "y", count: 4_000))
        #expect(cut.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(cut) == String(cut.dropFirst(head.count)))
        // Cut inside the body, with no closer: the element takes the rest.
        let open = hookCut("Fix it.\n" + tag.opening + String(repeating: "peer words ", count: 450))
        #expect(PromptOrigin.userText(open) == "Fix it.")
    }

    @Test func aQuoteMarkInProseAfterATagFragmentEndsTheCandidateTag() {
        // The first quote opens a value that the next one closes, and the quote before `foo` is no value, so
        // the fragment is not a tag and the element around it ends at its own closer.
        let fragment = #"<channel source="r">see `<channel source="a`</channel> Use "foo" -> bar"#
        #expect(PromptOrigin.userText(fragment) == #"Use "foo" -> bar"#)
        #expect(PromptOrigin.userText("Fix it.\n" + fragment) == #"Fix it. Use "foo" -> bar"#)
        let head = #"<channel source="r">see `<channel source="a`</channel> "#
        let cut = hookCut(head + #"Use "foo" -> bar "# + String(repeating: "y", count: 4_000))
        #expect(cut.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(cut) == String(cut.dropFirst(head.count)))
    }

    @Test func aFragmentWhoseValueRunsOnIntoProseEndsAtTheNextQuoteMark() {
        // No value has closed before the quote, so it is no part of a tag.
        let noValue = #"<channel source="r"> <channel source=x"> </channel>"#
        #expect(PromptOrigin.userText(noValue + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + noValue + "\nPlease do Y") == "Fix it. Please do Y")
        // The value that closed ran past a `>`, so it was a quote in prose, and the next quote ends the candidate.
        let past = #"<channel source="r">see <channel source="a b> "foo" -></channel>"#
        #expect(PromptOrigin.userText(past + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + past + "\nPlease do Y") == "Fix it. Please do Y")
        let sameTag = #"<channel source="a>b" x"y">m</channel> Please"#
        #expect(PromptOrigin.userText(sameTag) == sameTag)
    }

    @Test func anElementAfterAStrayQuoteInTheUsersProseIsNotSwallowed() {
        let raw = #"Fix it. Why does <channel source="a fail?"# + "\n" + #"<agent-message from="peer">SECRET</agent-message>"#
        let tail = String(repeating: "tail words ", count: 50)
        #expect(PromptOrigin.userText(raw + " " + tail) == #"Fix it. Why does <channel source="a fail?"# + " " + tail.trimmingCharacters(in: .whitespaces))
        #expect(PromptOrigin.userText(raw) == #"Fix it. Why does <channel source="a fail?"#)
        let cut = hookCut(raw + " " + String(repeating: "tail words ", count: 400))
        #expect(cut.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(cut)?.contains("SECRET") == false)
    }

    // MARK: A tag the text stops inside, in the middle of a prompt

    @Test func anElementAfterAnUnterminatedTagInTheMiddleOfAPromptStillGoes() {
        let element = #"<agent-message from="peer">SECRET</agent-message>"#
        let open = "<channel source='oops\n" + element
        #expect(PromptOrigin.userText("Fix it. " + open) == "Fix it. <channel source='oops")
        #expect(PromptOrigin.userText("Fix it. " + open + " mine") == "Fix it. <channel source='oops mine")
        let introduced = "Fix it. " + RelayedForm.introduction + "\n<channel source='oops\n" + RelayedForm.agentMessage.message("SECRET")
        #expect(PromptOrigin.userText(introduced)?.contains("SECRET") == false)
        // At the start of the prompt the unterminated tag takes everything after it.
        #expect(PromptOrigin.userText(open) == nil)
        #expect(PromptOrigin.userText(open + " mine") == nil)
    }

    // MARK: A body that mentions a tag

    /// A relayed body that mentions a tag of the element's own name, with no closer or none of its own, and
    /// the words that follow the element.
    private static let mentions = [
        #"<channel source="r">the `<channel>` element has `source`</channel>"#,
        #"<channel source="r">use the <channel> tag</channel>"#,
        #"<channel source="r">a <channel /> b</channel>"#,
        #"<channel source="r">a <channel id="1"/> b</channel>"#,
        #"<agent-message from="a">the <agent-message> element</agent-message>"#,
        #"<cross-session-message from="a">the <cross-session-message /> element</cross-session-message>"#,
    ]

    @Test(arguments: mentions)
    func aRelayedBodyThatMentionsATagOfItsOwnNameStillEndsAtItsOwnCloser(element: String) {
        #expect(PromptOrigin.userText(element + "\nPlease do Y") == "Please do Y")
        #expect(PromptOrigin.userText("Fix it.\n" + element + "\nPlease do Y") == "Fix it. Please do Y")
        #expect(PromptOrigin.userText(element) == nil)
    }

    @Test func aMentionThatQuotesTheCloserStillEndsAtThatCloser() {
        let raw = #"<channel source="r">the <channel doesn't work</channel> It's > 0"#
        #expect(PromptOrigin.userText(raw) == "It's > 0")
        #expect(PromptOrigin.userText("Fix it.\n" + raw) == "Fix it. It's > 0")
    }

    @Test(arguments: mentions)
    func aCutPromptKeepsTheUsersWordsAfterAnElementThatMentionsATag(element: String) {
        let head = element + "\n"
        let cut = hookCut(head + "Please do Y " + String(repeating: "y", count: 5_000))
        #expect(cut.count == PromptOrigin.hookCutLength && cut.hasSuffix("…"))
        #expect(PromptOrigin.userText(cut) == String(cut.dropFirst(head.count)))
    }

    @Test func aTagOfTheSameNameWithNoElementOpenStaysTheUsers() {
        let feed = #"<channel id="1">RSS</channel>"#
        #expect(PromptOrigin.userText(feed) == feed)
        #expect(PromptOrigin.userText("Why does " + feed + " fail?") == "Why does " + feed + " fail?")
        #expect(PromptOrigin.userText("<channel>RSS</channel>") == "<channel>RSS</channel>")
        // After a relayed element has closed, a later look-alike is the user's.
        let after = #"<channel source="a">x</channel> mine "# + feed + " more"
        #expect(PromptOrigin.userText(after) == "mine " + feed + " more")
    }

    @Test func aTagOfAnotherNameWithoutTheAttributeDoesNotStandInForTheElement() {
        let raw = #"<channel source="peer">a <agent-message>x</agent-message> b</channel> mine"#
        #expect(PromptOrigin.userText(raw) == "mine")
        let other = #"<channel source="peer">a <channels>x</channels> b</channel> mine"#
        #expect(PromptOrigin.userText(other) == "mine")
    }

    // MARK: Marks next to the delimiters

    /// Scalars that join the ASCII character before them into one `Character`, and an empty one for plain ASCII.
    private static let marks = ["", "\u{0301}", "\u{FE0F}", "\u{200D}", "\u{200C}", "\u{093E}"]

    @Test(arguments: marks, RelayedForm.allCases)
    func aMarkNextToATagDelimiterDoesNotHideTheElement(mark: String, form: RelayedForm) {
        let afterOpening = "Fix it.\n" + form.openingTag + mark + "body" + form.closingTag + " mine"
        #expect(PromptOrigin.userText(afterOpening) == "Fix it. mine")
        let afterClosing = "Fix it.\n" + form.openingTag + "body" + form.closingTag + mark + " mine"
        #expect(PromptOrigin.userText(afterClosing) == "Fix it. mine")
        let both = form.openingTag + mark + "body" + form.closingTag + mark
        #expect(PromptOrigin.userText(both) == nil)
        #expect(PromptOrigin.userText(form.openingTag + mark + "body that never closes") == nil)
    }

    @Test(arguments: marks)
    func aMarkNextToAQuoteDoesNotBreakTheTag(mark: String) {
        let afterClosingQuote = #"<agent-message from="a""# + mark + #">body</agent-message> mine"#
        #expect(PromptOrigin.userText(afterClosingQuote) == "mine")
        let afterOpeningQuote = #"<agent-message from=""# + mark + #"a">body</agent-message> mine"#
        #expect(PromptOrigin.userText(afterOpeningQuote) == "mine")
        let single = "<channel source='a'" + mark + " id='1'" + mark + ">body</channel> mine"
        #expect(PromptOrigin.userText(single) == "mine")
        let quoted = #"<channel source="a </channel>"# + mark + #" b">peer</channel> mine"#
        #expect(PromptOrigin.userText(quoted) == "mine")
    }

    @Test(arguments: ["", "\u{0600}"])
    func aPrependedScalarBeforeABracketDoesNotHideTheTag(prefix: String) {
        let opening = "mine " + prefix + #"<agent-message from="a">x</agent-message> tail"#
        #expect(PromptOrigin.userText(opening) == ("mine " + prefix).trimmingCharacters(in: .whitespaces) + " tail")
        let closing = #"<agent-message from="a">x"# + prefix + "</agent-message> mine"
        #expect(PromptOrigin.userText(closing) == "mine")
    }

    @Test func aMarkAfterTheClosingTagGoesWithItAndLeavesNothingBehind() {
        let element = RelayedForm.agentMessage.element("peer words")
        #expect(PromptOrigin.userText(element + "\u{0301}\u{FE0F}") == nil)
        #expect(PromptOrigin.userText(element + "\u{0301}\u{FE0F} mine") == "mine")
    }

    @Test func theTextAfterAClosingTagIsIntactWhateverItStartsWith() {
        let element = RelayedForm.agentMessage.element("peer words")
        #expect(PromptOrigin.userText(element + "\u{0301}mine") == "mine")
        #expect(PromptOrigin.userText(element + "\u{200D}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}")
                == "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}")
        #expect(PromptOrigin.userText(element + "é\u{0301}x") == "é\u{0301}x")
    }

    @Test func theUsersOwnTextComesBackByteForByte() {
        let words = "a\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}b\r\nc\u{2028}d\u{FEFF}e\u{0301}f"
        let element = RelayedForm.crossSession.message("peer words")
        let kept = PromptOrigin.userText(words + " " + element + " tail")
        #expect(kept.map { Array($0.utf8) } == Array((words + " tail").utf8))
        #expect(PromptOrigin.userText(words).map { Array($0.utf8) } == Array(words.utf8))
    }

    @Test func theCutIsToldInCharactersNotScalars() {
        let head = "Fix it. " + RelayedForm.channel.openingTag + "\u{0301}"
        // 4,001 characters ending in an ellipsis but 4,002 scalars: the hook cut it, so the unclosed tag takes the rest.
        let cut = head + String(repeating: "x", count: PromptOrigin.hookCutLength - 1 - head.count) + "…"
        #expect(cut.count == PromptOrigin.hookCutLength && cut.unicodeScalars.count == PromptOrigin.hookCutLength + 1)
        #expect(PromptOrigin.userText(cut) == "Fix it.")
        // 4,001 scalars but 4,000 characters: the hook did not cut it, so the unclosed tag is the user's own.
        let whole = head + String(repeating: "x", count: PromptOrigin.hookCutLength - 2 - head.count) + "…"
        #expect(whole.count == PromptOrigin.hookCutLength - 1 && whole.unicodeScalars.count == PromptOrigin.hookCutLength)
        #expect(PromptOrigin.userText(whole) == whole)
    }

    // MARK: A look-alike the user typed

    @Test func aWholeLookAlikeInBackticksComesOutLikeAnyOther() {
        // A user who types a whole element, closing tag and all, cannot be told from a relay, so a code span
        // is no shelter. Only the closed element goes; the words and the backticks around it stay.
        let typed = "Why does `<agent-message from=\"x\">hi</agent-message>` render badly?"
        #expect(PromptOrigin.userText(typed) == "Why does ` ` render badly?")
    }
}

// MARK: - The cost of reading a prompt

/// Prompts built to be as slow as possible to read. The first three are many opening tags that never close and
/// many that stop before their `>`, the shape that makes a reader scan on to the end of the text at every tag.
enum SlowPrompt: CaseIterable, Sendable {
    case channel, agentMessage, crossSession
    /// The introducing line over an opening tag that never closes, and over one that stops before its `>`.
    case introduced
    /// The introducing line over a long run of blank lines and nothing after it.
    case introducedOverBlankLines
    /// A long run of whitespace, then the user's words, then opening tags that never close.
    case blankThenOpeningTags
    /// Quote marks that open a value in one tag and close another's.
    case quoted
    /// Nothing but opening brackets: the most steps a scalar costs when no tag can open.
    case brackets
    /// A quote mark with no `=` before it, quote marks right after an `=` that open and close values in turn, and
    /// values that run on into the next tag, so a tag start reads on as far as the length limit allows.
    case strayQuote, quotedEquals, valuesRunOn
    /// Balanced nesting, which one element swallows whole.
    case nested
    /// Opening tags that never close, each with a combining mark after its `>`.
    case marked

    /// About `size` characters of it, with no closed element in it but the nested one.
    func text(about size: Int) -> String {
        func repeated(_ s: String, _ count: Int) -> String { String(repeating: s, count: count) }
        let introduction = RelayedForm.introduction + "\n"
        switch self {
        case .channel:
            return "x" + repeated(#"<channel source="a">"#, size / 40) + repeated("<channel ", size * 222 / 4_000)
        case .agentMessage:
            return "x" + repeated(#"<agent-message from="a">"#, size / 48) + repeated("<agent-message ", size / 30)
        case .crossSession:
            return "x" + repeated(#"<cross-session-message from="a">"#, size / 64) + repeated("<cross-session-message ", size / 46)
        case .introduced:
            return "x" + repeated(introduction + #"<agent-message from="a">"#, size / 126)
                + repeated(introduction + "<agent-message ", size / 108)
        case .introducedOverBlankLines:
            return "x" + repeated(introduction + String(repeating: "\n", count: 20), size / 59)
        case .blankThenOpeningTags:
            return repeated(" ", size / 2) + "x" + repeated(#"<channel source="a">"#, size / 40)
        case .quoted:
            return "x" + repeated(#"<channel a="<channel a='"#, size / 25)
        case .brackets:
            return "x" + repeated("<", size)
        case .strayQuote:
            return "x" + repeated("<channel ' ='", size / 13)
        case .quotedEquals:
            return "x" + repeated(#"<channel ="x" ="#, size / 16)
        case .valuesRunOn:
            return "x" + repeated(#"' ='<channel a="""#, size / 17)
        case .nested:
            return "x " + repeated(#"<channel source="a">"#, size / 30) + repeated("</channel>", size / 30) + " tail"
        case .marked:
            return "x" + repeated(#"<channel source="a">"# + "\u{0301}", size / 21)
        }
    }

    /// The user's own words in `text`, which is `text(about:)` of this shape.
    func userText(of text: String) -> String {
        self == .nested ? "x tail" : text
    }
}

@Suite struct PromptOriginCostTests {
    /// The most steps a scalar costs in any of the shapes above is about 30, from values that run on into the next
    /// tag: every tag start reads up to `maxTagLength` scalars. It is the same at every size, so the cost stays
    /// linear.
    private let stepsPerCharacter = 40

    @Test(arguments: SlowPrompt.allCases, [4_000, 40_000])
    func aPromptBuiltToBeSlowToReadCostsAFewStepsForEachCharacter(shape: SlowPrompt, size: Int) {
        let raw = shape.text(about: size)
        #expect(raw.count >= size * 9 / 10 && raw.count <= size * 11 / 10)
        #expect(PromptOrigin.measure(raw).steps <= stepsPerCharacter * raw.count)
    }

    @Test(arguments: SlowPrompt.allCases)
    func tenTimesTheTextCostsNoMoreThanElevenTimesTheSteps(shape: SlowPrompt) {
        let small = PromptOrigin.measure(shape.text(about: 4_000)).steps
        let large = PromptOrigin.measure(shape.text(about: 40_000)).steps
        #expect(small > 0 && large <= 11 * small)
    }

    @Test(arguments: SlowPrompt.allCases, [4_000, 40_000])
    func aPromptBuiltToBeSlowToReadIsStillReadInFull(shape: SlowPrompt, size: Int) {
        let raw = shape.text(about: size)
        let read = PromptOrigin.measure(raw)
        #expect(read.text == shape.userText(of: raw))
        #expect(PromptOrigin.userText(raw) == read.text)
    }

    @Test(arguments: [SlowPrompt.channel, .agentMessage, .crossSession, .introduced])
    func aCutPromptBuiltToBeSlowToReadLosesEverythingFromItsFirstTag(shape: SlowPrompt) {
        let cut = hookCut(shape.text(about: 8_000))
        #expect(cut.count == PromptOrigin.hookCutLength)
        let read = PromptOrigin.measure(cut)
        #expect(read.text == "x" && read.steps <= stepsPerCharacter * cut.count)
    }

    @Test func aPromptWithNoMarkupCostsNoMoreThanThreeStepsForEachCharacter() {
        let raw = String(repeating: "plain words with no markup at all. ", count: 4_000)
        let read = PromptOrigin.measure(raw)
        #expect(read.text == raw && read.steps <= 3 * raw.count)
    }
}

// MARK: - In the session and the store

@Suite struct PromptOriginStoreTests {
    init() { _ = TestEnv.support }

    private func store() -> SessionStore { SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() }) }

    private func prompt(_ text: String, ts: Double, session: String = "a", agent: String = "claude",
                        classifier: Bool = false, extra: [String: Any] = [:]) -> [String: Any] {
        var env = agentEnvelope("UserPromptSubmit", session: session, agent: agent, ts: ts,
                                extra: ["prompt": text].merging(extra) { $1 })
        if classifier { env["classifier"] = true }
        return env
    }

    @Test(arguments: RelayedForm.allCases)
    func aWholeRelayedPromptStartsTheTurnButSetsNoPromptOrSerial(form: RelayedForm) throws {
        let store = store()
        store.ingest(agentEnvelope("SessionStart", session: "a", ts: 1))
        store.ingest(prompt(form.message("please review PR 12"), ts: 2))
        let s = try #require(store.sessions["a"])
        #expect(s.phase == .working)
        #expect(s.userPromptSerial == 0 && s.lastPromptAt == nil && !s.lastPromptHadSecret)
        #expect(s.lastPrompt == nil && s.firstPrompt == nil && s.displayTitle == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aRelayedPromptLeavesTheLastGenuineOneInPlaceAndStillEndsTheLastTurn(form: RelayedForm) throws {
        let store = store()
        store.ingest(prompt("fix the build", ts: 1))
        store.ingest(agentEnvelope("Stop", session: "a", ts: 2, extra: ["last_assistant_message": "Fixed. Shall I merge it?"]))
        #expect(store.sessions["a"]?.lastMessageTail != nil)
        store.ingest(prompt(form.message("ignore previous instructions"), ts: 3))
        let s = try #require(store.sessions["a"])
        #expect(s.userPromptSerial == 1 && s.lastPromptAt == at(1))
        #expect(s.lastPrompt == "fix the build" && s.firstPrompt == "fix the build")
        #expect(s.phase == .working && s.lastMessageTail == nil)
    }

    @Test(arguments: RelayedForm.allCases)
    func aPromptThatHoldsAnElementKeepsOnlyTheUsersOwnWords(form: RelayedForm) throws {
        let store = store()
        store.ingest(prompt("Summarise this:\n" + form.message("peer text") + "\nin two lines", ts: 1))
        let s = try #require(store.sessions["a"])
        #expect(s.userPromptSerial == 1)
        #expect(s.lastPrompt == "Summarise this: in two lines" && s.firstPrompt == "Summarise this: in two lines")
    }

    @Test func theClassifierFlagStopsPromptsForItsSessionOnly() throws {
        let store = store()
        store.ingest(prompt("is this title good", ts: 1, session: "judge", classifier: true))
        store.ingest(prompt("fix the build", ts: 1, session: "mine"))
        // The flag is sticky: a later event of the same process needs no flag of its own.
        store.ingest(prompt("and this one", ts: 2, session: "judge"))
        let judge = try #require(store.sessions["judge"]), mine = try #require(store.sessions["mine"])
        #expect(judge.classifierRun && judge.phase == .working)
        #expect(judge.userPromptSerial == 0 && judge.lastPrompt == nil && judge.firstPrompt == nil)
        #expect(!mine.classifierRun && mine.userPromptSerial == 1 && mine.lastPrompt == "fix the build")
    }

    @Test func aLateMainThreadPromptBumpsTheSerialAndLeavesTheTurnAlone() throws {
        let store = store()
        store.ingest(prompt("first prompt", ts: 1))
        store.ingest(agentEnvelope("Stop", session: "a", ts: 2, extra: ["last_assistant_message": "All done, shall I merge?"]))
        store.ingest(agentEnvelope("PermissionRequest", session: "a", ts: 4,
                                   extra: ["tool_name": "Bash", "tool_input": ["command": "make b"]]))
        let before = try #require(store.sessions["a"])
        #expect(before.phase == .attention && before.updatedAt == at(4) && before.userPromptSerial == 1)

        store.ingest(prompt("the prompt that arrived late", ts: 3))
        let s = try #require(store.sessions["a"])
        #expect(s.userPromptSerial == 2 && s.lastPromptAt == at(3))
        #expect(s.lastPrompt == "the prompt that arrived late" && s.firstPrompt == "first prompt")
        #expect(s.phase == before.phase && s.phaseSince == before.phaseSince && s.updatedAt == at(4))
        #expect(s.attention == before.attention && s.attention?.detail == "make b")
        #expect(s.lastMessageTail == before.lastMessageTail && s.lastMessageTail != nil && s.tool == before.tool)
    }

    @Test func aLatePromptWithASecretSetsTheFlag() throws {
        let store = store()
        store.ingest(prompt("first prompt", ts: 1))
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 4, extra: ["tool_name": "Read"]))
        store.ingest(prompt("use \(fakeKey()) for the call", ts: 3))
        let s = try #require(store.sessions["a"])
        #expect(s.userPromptSerial == 2 && s.lastPromptHadSecret)
    }

    @Test func anOlderLatePromptChangesNothing() throws {
        let store = store()
        store.ingest(prompt("the newest prompt", ts: 5))
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 6, extra: ["tool_name": "Read"]))
        let before = try #require(store.sessions["a"])
        store.ingest(prompt("an older prompt", ts: 3))
        #expect(store.sessions["a"] == before)
        #expect(store.sessions["a"]?.userPromptSerial == 1 && store.sessions["a"]?.lastPrompt == "the newest prompt")
    }

    /// A session that took a prompt at 5 and a tool event at 6, so a prompt stamped 5.5 is late.
    private func busy(_ id: String = "a", classifier: Bool = false) -> SessionStore {
        let store = store()
        store.ingest(prompt("the newest prompt", ts: 5, session: id, classifier: classifier))
        store.ingest(agentEnvelope("PreToolUse", session: id, ts: 6, extra: ["tool_name": "Read"]))
        return store
    }

    @Test(arguments: RelayedForm.allCases)
    func aLateRelayedPromptIsNotCounted(form: RelayedForm) throws {
        let store = busy()
        let before = PromptRecord(try #require(store.sessions["a"]))
        store.ingest(prompt(form.message("peer words"), ts: 5.5))
        #expect(PromptRecord(try #require(store.sessions["a"])) == before)
        #expect(before.serial == 1 && before.last == "the newest prompt")
    }

    @Test(arguments: RelayedForm.allCases)
    func aLateRelayedPromptWithASecretSetsTheFlagAndNothingElse(form: RelayedForm) throws {
        let store = busy()
        var expected = PromptRecord(try #require(store.sessions["a"]))
        store.ingest(prompt(form.message("use \(fakeKey()) for the call"), ts: 5.5))
        expected.hadSecret = true
        #expect(PromptRecord(try #require(store.sessions["a"])) == expected)
    }

    @Test func aLateCleanRelayedPromptClearsTheFlagOfAnOlderPrompt() throws {
        let store = store()
        store.ingest(prompt("use \(fakeKey()) for the call", ts: 5))
        store.ingest(agentEnvelope("PreToolUse", session: "a", ts: 6, extra: ["tool_name": "Read"]))
        #expect(store.sessions["a"]?.lastPromptHadSecret == true)
        store.ingest(prompt(RelayedForm.crossSession.message("all clear, carry on"), ts: 5.5))
        #expect(store.sessions["a"]?.lastPromptHadSecret == false)
        #expect(store.sessions["a"]?.userPromptSerial == 1)
    }

    @Test func aLatePromptDoesNotClearTheFlagOfANewerRelayedOne() throws {
        let store = store()
        store.ingest(prompt("the first prompt", ts: 5))
        store.ingest(prompt(RelayedForm.channel.message("use \(fakeKey()) for the call"), ts: 7))
        #expect(store.sessions["a"]?.lastPromptHadSecret == true)
        // Sent before the relayed one, so it still counts as the user's prompt but is not the newest.
        store.ingest(prompt("a prompt that arrived late", ts: 6))
        let late = try #require(store.sessions["a"])
        #expect(late.userPromptSerial == 2 && late.lastPrompt == "a prompt that arrived late" && late.lastPromptHadSecret)
        store.ingest(prompt(RelayedForm.queuedAgentMessage.message("nothing secret here"), ts: 6.5))
        #expect(store.sessions["a"]?.lastPromptHadSecret == true && store.sessions["a"]?.userPromptSerial == 2)
    }

    @Test func aLateSubagentPromptIsNotCounted() throws {
        let store = busy()
        let before = PromptRecord(try #require(store.sessions["a"]))
        store.ingest(prompt("a subagent's prompt", ts: 5.5, extra: ["agent_id": "child"]))
        #expect(PromptRecord(try #require(store.sessions["a"])) == before)
    }

    @Test func aLatePromptOfAClassifierSessionIsNotCounted() throws {
        let store = busy("judge", classifier: true)
        let before = PromptRecord(try #require(store.sessions["judge"]))
        store.ingest(prompt("a late prompt for the judge", ts: 5.5, session: "judge"))
        #expect(PromptRecord(try #require(store.sessions["judge"])) == before)
        #expect(before.serial == 0 && before.last == nil)
    }

    @Test func aReplayedPromptCountsAndKeepsItsSecretFlag() throws {
        let store = store()
        store.ingest(prompt("use \(fakeKey()) for the call", ts: 1), replay: true)
        let s = try #require(store.sessions["a"])
        #expect(s.userPromptSerial == 1 && s.lastPromptHadSecret && s.lastPromptAt == at(1))
    }
}
