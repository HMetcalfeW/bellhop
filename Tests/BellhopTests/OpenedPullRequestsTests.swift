import Foundation
import Testing
@testable import BellhopSupport

@Suite struct OpenedPullRequestsTests {
    private static let link = "https://github.com/example/widgets/pull/42"
    private static let other = "https://github.com/example/widgets/pull/43"
    private static let exists = "a pull request for branch \"x\" into branch \"main\" already exists:"

    /// How a Bash call's output arrives: Claude Code's object without a record of its own, or Codex's string.
    enum Agent: CaseIterable { case claude, codex }

    /// Through JSON, so the values have the types the hook reads them as.
    private func parsed(_ event: [String: Any]) -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }

    private func event(command: Any = "gh pr create --fill", response: Any,
                       name: String = "PostToolUse", tool: String = "Bash") -> [String: Any] {
        parsed(["session_id": "s", "hook_event_name": name, "tool_name": tool,
                "tool_input": ["command": command], "tool_response": response])
    }

    private func claudeResponse(_ stdout: String, interrupted: Bool = false,
                                gitOperation: Any? = nil) -> [String: Any] {
        var response: [String: Any] = ["stdout": stdout, "stderr": "", "interrupted": interrupted,
                                       "isImage": false, "noOutputExpected": false]
        if let gitOperation { response["gitOperation"] = gitOperation }
        return response
    }

    private func links(_ agent: Agent, command: String = "gh pr create --fill", output: String) -> [String] {
        let response: Any = agent == .claude ? claudeResponse(output) : output
        return OpenedPullRequests.links(in: event(command: command, response: response))
    }

    // MARK: Claude Code's record

    @Test func claudesRecordOfACreatedPullRequestGivesItsLink() throws {
        let raw = """
        {"session_id": "s", "hook_event_name": "PostToolUse", "tool_name": "Bash",
         "tool_input": {"command": "gh pr create --fill"},
         "tool_response": {"stdout": "https://github.com/example/widgets/pull/42", "stderr": "",
          "interrupted": false, "isImage": false, "noOutputExpected": false,
          "gitOperation": {"pr": {"number": 42, "url": "https://github.com/example/widgets/pull/42",
                                  "action": "created"}}}}
        """
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        #expect(OpenedPullRequests.links(in: payload) == [Self.link])
    }

    @Test func theRecordIsUsedInsteadOfThePrintedText() {
        let operation: [String: Any] = ["pr": ["number": 42, "url": Self.link, "action": "created"],
                                        "push": ["branch": "x"]]
        let response = claudeResponse(Self.other + "\n", gitOperation: operation)
        #expect(OpenedPullRequests.links(in: event(response: response)) == [Self.link])
    }

    enum Record: CaseIterable {
        case edited, commented, merged, pushOnly, otherNumber, noNumber, noURL, issueURL, otherHost, noPullRequest, null

        var operation: Any {
            let url = "https://github.com/example/widgets/pull/42"
            func request(_ members: [String: Any]) -> [String: Any] { ["pr": members] }
            return switch self {
            case .edited: request(["number": 42, "url": url, "action": "edited"])
            case .commented: request(["number": 42, "url": url, "action": "commented"])
            case .merged: request(["number": 42, "action": "merged"])
            case .pushOnly: ["push": ["branch": "x"]]
            case .otherNumber: request(["number": 41, "url": url, "action": "created"])
            case .noNumber: request(["url": url, "action": "created"])
            case .noURL: request(["number": 42, "action": "created"])
            case .issueURL:
                request(["number": 42, "url": "https://github.com/example/widgets/issues/42", "action": "created"])
            case .otherHost:
                request(["number": 42, "url": "https://example.com/example/widgets/pull/42", "action": "created"])
            case .noPullRequest: [String: Any]()
            case .null: NSNull()
            }
        }
    }

    @Test(arguments: Record.allCases)
    func aRecordThatShowsNoCreationNeverFallsBackToTheText(record: Record) {
        let response = claudeResponse(Self.link + "\n", gitOperation: record.operation)
        #expect(OpenedPullRequests.links(in: event(response: response)) == [])
    }

    @Test func claudesTextIsReadWithoutARecordUnlessTheCommandWasInterrupted() {
        #expect(OpenedPullRequests.links(in: event(response: claudeResponse(Self.link))) == [Self.link])
        #expect(OpenedPullRequests.links(in: event(response: claudeResponse(Self.link, interrupted: true))) == [])
    }

    // MARK: Which events

    @Test(arguments: ["PreToolUse", "PostToolUseFailure", "PermissionRequest", "Stop"])
    func onlyAFinishedCallIsRead(name: String) {
        #expect(OpenedPullRequests.links(in: event(response: Self.link, name: name)) == [])
    }

    @Test func onlyBashIsRead() {
        #expect(OpenedPullRequests.links(in: event(response: Self.link, tool: "Read")) == [])
    }

    @Test func aCommandThatIsNotAStringIsNotRead() {
        #expect(OpenedPullRequests.links(in: event(command: ["gh", "pr", "create"], response: Self.link)) == [])
        #expect(OpenedPullRequests.links(in: event(command: 5, response: Self.link)) == [])
        #expect(OpenedPullRequests.links(in: ["hook_event_name": "PostToolUse", "tool_name": "Bash",
                                              "tool_response": Self.link]) == [])
    }

    @Test func aResponseOfAnotherShapeGivesNothing() {
        #expect(OpenedPullRequests.links(in: event(response: [Self.link])) == [])
        #expect(OpenedPullRequests.links(in: event(response: ["output": Self.link])) == [])
    }

    // MARK: The command

    @Test(arguments: [
        "gh pr create",
        "gh pr new --fill",
        "  gh pr create --title t --body b",
        "GH_TOKEN=x gh pr create",
        "GH_HOST=github.com GH_PROMPT_DISABLED=1 gh pr create",
        "/opt/homebrew/bin/gh pr create",
        "cd x && gh pr create",
        "cd x; gh pr create;",
        "cat body.md | gh pr create -F -",
        "(cd x && gh pr create)",
        "url=$(gh pr create --fill); echo \"$url\"",
        "git push -u origin topic\ngh pr create --fill",
        "git push &&\r\ngh pr create\r\n",
        "gh pr create \\\n  --title t \\\n  --body b",
        "gh pr create>out.txt",
        "(gh pr create)",
        "gh pr create)",
        "GH_TOKEN=$(gh auth token) gh pr create",
        "case x in x) gh pr create;; esac",
        "if x; then gh pr create; fi",
        "for i in a b; do gh pr create; done",
        "if x; then :; else gh pr create; fi",
        "{ gh pr create; }",
        "! gh pr create",
        "then GH_TOKEN=x ! { /usr/bin/gh pr new",
    ])
    func aCommandThatRunsCreateCounts(command: String) {
        #expect(links(.codex, command: command, output: Self.link + "\n") == [Self.link])
    }

    @Test(arguments: [
        "echo gh pr create",
        "gh pr view --json url -q .url",
        "gh pr list",
        "gh issue create",
        "gh pr create-draft",
        "agh pr create",
        "/usr/bin/ghx pr create",
        "git commit -m 'gh pr create'",
        "1X=y gh pr create",
        "gh pr",
        "",
        "then gh pr view",
        "do gh pr list",
        "dogh pr create",
        "thence gh pr create",
        "if x; then echo gh pr create; fi",
        "(gh pr view)",
        "GH_TOKEN=$(gh auth token) gh pr view",
        "env gh pr create",
        "gh -R example/widgets pr create",
    ])
    func aCommandThatDoesNotRunCreateGivesNothing(command: String) {
        #expect(links(.codex, command: command, output: Self.link + "\n") == [])
        #expect(links(.claude, command: command, output: Self.link + "\n") == [])
    }

    // MARK: The printed text

    @Test(arguments: Agent.allCases)
    func aLinkAloneOnALineCounts(agent: Agent) {
        for output in [Self.link, "Creating pull request\n\n\(Self.link)\n", "one\r\n  \(Self.link)  \r\ntwo\r\n"] {
            #expect(links(agent, output: output) == [Self.link], "\(output.debugDescription)")
        }
    }

    @Test(arguments: [
        "see https://github.com/example/widgets/pull/42",
        "https://github.com/example/widgets/pull/42 is open",
        "remote:      https://github.com/example/widgets/pull/new/topic",
        "https://github.com/example/widgets/pull/new/topic",
        "https://github.com/example/widgets/issues/42",
        "https://github.com/example/widgets/pull/42?draft=1",
        "https://github.com/example/widgets/pull/42/",
        "http://github.com/example/widgets/pull/42",
        "https://example.com/example/widgets/pull/42",
        "https://user@github.com/example/widgets/pull/42",
        "\thttps://github.com/example/widgets/pull/42",
    ])
    func anythingElseOnALineDoesNot(line: String) {
        for agent in Agent.allCases {
            #expect(links(agent, output: "Creating pull request\n\(line)\n") == [])
        }
    }

    @Test(arguments: Agent.allCases)
    func theLinkOfAPullRequestThatAlreadyExistsDoesNotCount(agent: Agent) {
        for output in ["\(Self.exists)\n\(Self.link)\n", "\(Self.exists)\r\n\r\n\(Self.link)\r\n",
                       "\(Self.exists)  \n  \n\(Self.link)"] {
            #expect(links(agent, output: output) == [], "\(output.debugDescription)")
        }
    }

    @Test func onlyTheLineRightUnderThoseWordsIsTheExistingOne() {
        let command = "gh pr create; gh pr create --head y"
        let output = "\(Self.exists)\n\(Self.link)\n\(Self.other)\n"
        #expect(links(.codex, command: command, output: output) == [Self.other])
    }

    @Test(arguments: Agent.allCases)
    func anExistingLinkDoesNotCountWhereverElseItIsPrinted(agent: Agent) {
        let command = "gh pr create || gh pr view --json url -q .url"
        for output in ["\(Self.exists)\n\(Self.link)\n\(Self.link)\n", "\(Self.link)\n\(Self.exists)\n\(Self.link)\n"] {
            #expect(links(agent, command: command, output: output) == [], "\(output.debugDescription)")
        }
        let output = "\(Self.link)\n\(Self.exists)\n\(Self.link)\n\(Self.other)\n"
        #expect(links(agent, command: command, output: output) == [Self.other])
    }

    @Test(arguments: Agent.allCases)
    func aRepeatedLinkIsOneLink(agent: Agent) {
        #expect(links(agent, output: "\(Self.link)\n\(Self.link)\n") == [Self.link])
    }

    @Test(arguments: Agent.allCases)
    func moreLinksThanCreateCommandsGivesNone(agent: Agent) {
        let output = "\(Self.link)\n\(Self.other)\n"
        #expect(links(agent, output: output) == [])
        #expect(links(agent, command: "gh pr create && cd ../y && gh pr create", output: output)
            == [Self.link, Self.other])
    }

    @Test func noMoreThanFiveLinksComeBack() {
        let all = (1...6).map { "https://github.com/example/widgets/pull/\($0)" }
        let command = Array(repeating: "gh pr create", count: 6).joined(separator: "; ")
        #expect(links(.codex, command: command, output: all.joined(separator: "\n")) == Array(all.prefix(5)))
    }

    // MARK: Long output

    private static let window = 64 * 1024

    @Test(arguments: Agent.allCases)
    func theEndOfALongOutputIsRead(agent: Agent) {
        let filler = String(repeating: "progress é\n", count: 20_000)
        #expect(links(agent, output: filler + Self.link + "\n") == [Self.link])
        #expect(links(agent, output: Self.link + "\n" + filler) == [])
    }

    /// `head`, then the link and enough after it that the two fill the part of the output that is read.
    private func atTheStartOfTheWindow(after head: String) -> String {
        head + Self.link + "\n" + String(repeating: "x", count: Self.window - Self.link.utf8.count - 1)
    }

    @Test func theEndOfACutLineIsNotALineOfItsOwn() {
        #expect(links(.codex, output: atTheStartOfTheWindow(after: "one\nsee ")) == [])
    }

    @Test func theFirstWholeLineOfTheWindowIsNotCountedBecauseTheLineAboveItIsUnread() {
        #expect(links(.codex, output: atTheStartOfTheWindow(after: Self.exists + "\n")) == [])
        #expect(links(.codex, output: atTheStartOfTheWindow(after: "one\n")) == [])
    }

    @Test func anUnreadLineAboveDoesNotRuleOutALaterCopyOfTheLink() {
        let output = "one\n" + Self.link + "\n" + Self.link + "\n"
            + String(repeating: "x", count: Self.window - 2 * (Self.link.utf8.count + 1))
        #expect(links(.codex, output: output) == [Self.link])
    }

    @Test func outputThatFitsTheWindowExactlyIsReadFromItsFirstByte() {
        #expect(links(.codex, output: atTheStartOfTheWindow(after: "")) == [Self.link])
    }
}
