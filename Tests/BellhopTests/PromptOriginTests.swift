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
    /// Nothing but opening brackets: the most steps a single character can cost.
    case brackets
    /// Balanced nesting, which one element swallows whole.
    case nested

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
        case .nested:
            return "x " + repeated(#"<channel source="a">"#, size / 30) + repeated("</channel>", size / 30) + " tail"
        }
    }

    /// The user's own words in `text`, which is `text(about:)` of this shape.
    func userText(of text: String) -> String {
        self == .nested ? "x tail" : text
    }
}

@Suite struct PromptOriginCostTests {
    /// The most steps a character costs in any of the shapes above is 8, from a prompt of nothing but `<`.
    private let stepsPerCharacter = 16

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
