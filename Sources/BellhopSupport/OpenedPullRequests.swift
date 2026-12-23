import Foundation

/// The pull requests a finished `gh pr create` command opened, worked out in the hook from the tool's
/// payload. Only validated links come back: no other text of the command or of its output does.
public enum OpenedPullRequests {
    private static let linkLimit = 5
    /// The most output read, from the end: gh prints the link last, and the hook has three seconds.
    private static let outputLimit = 64 * 1024
    private static let newline = UInt8(ascii: "\n")
    private static let commandStarts = Array("\n;&|()".utf8)
    private static let wordBreaks = Array(" \t\r".utf8)
    /// What can follow a subcommand with no space between them.
    private static let verbEnds = Array("<>".utf8)
    /// Shell words that a command follows.
    private static let leadingWords = ["then", "do", "else", "{", "!"].map { Array($0.utf8) }
    /// `gh pr create` fails with the link of the pull request the branch already has on the line under
    /// these words, and Codex reports no exit code. A link seen there was not created, wherever else the
    /// output prints it.
    private static let alreadyExists = Array("already exists:".utf8)

    public static func links(in event: [String: Any]) -> [String] {
        guard event["tool_name"] as? String == "Bash",
              event["hook_event_name"] as? String == "PostToolUse",
              let command = (event["tool_input"] as? [String: Any])?["command"] as? String else { return [] }
        if let output = event["tool_response"] as? String { return printed(output, by: command) }
        guard let response = event["tool_response"] as? [String: Any] else { return [] }
        // Claude Code's record of what gh did settles it, even when it says nothing was created; printed
        // text is read only without one.
        if let operation = response["gitOperation"] { return recorded(operation) }
        guard response["interrupted"] as? Bool != true, let output = response["stdout"] as? String else { return [] }
        return printed(output, by: command)
    }

    private static func recorded(_ operation: Any) -> [String] {
        guard let request = (operation as? [String: Any])?["pr"] as? [String: Any],
              request["action"] as? String == "created",
              let url = request["url"] as? String,
              let link = GitHubURL.publicPullRequest(url),
              request["number"] as? Int == link.number else { return [] }
        return [url]
    }

    /// The links that stand alone on a line of `output`, when `command` can have created all of them.
    private static func printed(_ output: String, by command: String) -> [String] {
        // One byte more than is read tells whether the window starts on a line of its own.
        var tail = output.utf8.suffix(outputLimit + 1)[...]
        var followsUnread = false
        if tail.count > outputLimit {
            // The cut can leave the end of a longer line that reads as a link, and it hides the line
            // above the first whole one, so neither is counted.
            tail = tail.drop { $0 != newline }
            followsUnread = true
        }
        var followsExisting = false
        var existing: Set<String> = []
        var links: [String] = []
        for line in tail.split(separator: newline) {
            var text = line.drop(while: isPadding)
            while let last = text.last, isPadding(last) { text = text.dropLast() }
            guard !text.isEmpty else { continue }
            let link = String(decoding: text, as: UTF8.self)
            if followsExisting {
                existing.insert(link)
            } else if !followsUnread, GitHubURL.publicPullRequest(link) != nil, !links.contains(link) {
                links.append(link)
            }
            followsUnread = false
            followsExisting = text.suffix(alreadyExists.count).elementsEqual(alreadyExists)
        }
        links.removeAll(where: existing.contains)
        // The command is read only for output that holds a link. More links than create commands leaves it
        // unclear which were created.
        guard !links.isEmpty, links.count <= createCommandCount(in: command) else { return [] }
        return Array(links.prefix(linkLimit))
    }

    private static func isPadding(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\r")
    }

    /// How many times `command` runs `gh pr create` or its alias `gh pr new`: at the start or after a
    /// newline, `;`, `&`, `|`, `(` or `)`, past any `then`, `do`, `else`, `{`, `!` and `NAME=value` words
    /// and a path to gh. Quoting is not read, which keeps this to one pass that a long command cannot stall.
    private static func createCommandCount(in command: String) -> Int {
        // A string bridged from the payload's JSON is many times slower to walk byte by byte.
        var command = command
        command.makeContiguousUTF8()
        return command.utf8.split(whereSeparator: commandStarts.contains).filter(runsCreate).count
    }

    private static func runsCreate(_ segment: Substring.UTF8View) -> Bool {
        let words = Array(segment.split(whereSeparator: wordBreaks.contains)
            .drop { word in isAssignment(word) || leadingWords.contains { word.elementsEqual($0) } }
            .prefix(3))
        guard words.count == 3 else { return false }
        let verb = words[2].prefix { !verbEnds.contains($0) }
        return (words[0].elementsEqual("gh".utf8) || words[0].suffix(3).elementsEqual("/gh".utf8))
            && words[1].elementsEqual("pr".utf8)
            && (verb.elementsEqual("create".utf8) || verb.elementsEqual("new".utf8))
    }

    private static func isAssignment(_ word: Substring.UTF8View) -> Bool {
        guard let equals = word.firstIndex(of: UInt8(ascii: "=")) else { return false }
        let name = word[..<equals]
        guard let first = name.first, !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first) else { return false }
        return name.allSatisfy { ASCIIName.isAlphanumeric($0) || $0 == UInt8(ascii: "_") }
    }
}
