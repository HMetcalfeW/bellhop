import Foundation
import Testing
@testable import Bellhop

/// A log over a temp file with a clock the test moves by hand.
@MainActor
private final class LogFixture {
    let directory: URL
    var url: URL { directory.appendingPathComponent("smart-log.json") }
    var asideURL: URL { directory.appendingPathComponent("smart-log.json.bad") }
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var log: SmartLog!

    init(seed: ((URL) throws -> Void)? = nil) throws {
        directory = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-smart-log-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try seed?(url)
        reopen()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// A second log over the same file, as after a restart.
    func reopen() {
        log = SmartLog(url: url, clock: { [unowned self] in self.now })
    }

    func advance(days: Double) { now = now.addingTimeInterval(days * 86_400) }

    func session(_ id: String, agent: String = "claude", subject: String = "Fix the parser", project: String = "bellhop") -> SmartLogSession {
        SmartLogSession(agent: agent, nativeID: id, subject: subject, project: project)
    }

    /// A session that has edited a file, so it is worth writing.
    func edited(_ id: String, file: String = "Sources/Bellhop/Parser.swift") {
        log.noteEdit(session(id), path: file)
    }

    var fileText: String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    var fileExists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func fileJSON() throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

/// Built at run time so no complete key-shaped string sits in the source.
private enum Synthetic {
    static var token: String { ["gh", "p_", String(repeating: "Ab3x", count: 6)].joined() }
    static var assignment: String { ["pass", "word=", "correct-horse-battery"].joined() }
}

private func utc() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func instant(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

// MARK: - What is kept and how it is edited

@Suite @MainActor struct SmartLogEntryTests {
    @Test func oneEntryHoldsEverySection() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordTurn(session, line: "Fixed the chunk-edge parse")
        fixture.log.recordDone(session, text: "Reproduce the failure", source: .todo)
        fixture.log.noteEdit(session, path: "Sources/Bellhop/Parser.swift")
        fixture.log.recordQuestion(session, text: "Install hooks globally or per project?")
        fixture.log.setNext(session, ["Run CI", "Open the pull request"])
        fixture.log.notePullRequest(session, SmartLogPullRequest(number: 81, isDraft: true, url: "https://github.com/example/repo/pull/81"))

        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.agent == "claude")
        #expect(entry.nativeID == "s1")
        #expect(entry.subject == "Fix the parser")
        #expect(entry.project == "bellhop")
        #expect(entry.done.map(\.text) == ["Fixed the chunk-edge parse", "Reproduce the failure"])
        #expect(entry.done.map(\.source) == [.model, .todo])
        #expect(entry.openQuestion?.text == "Install hooks globally or per project?")
        #expect(entry.openQuestion?.acknowledged == false)
        #expect(entry.next == ["Run CI", "Open the pull request"])
        #expect(entry.files == ["Sources/Bellhop/Parser.swift"])
        #expect(entry.pullRequest?.number == 81)
        #expect(entry.started == fixture.now)
    }

    @Test func aSessionWithNoFilePullRequestOrQuestionIsNeverWrittenOrShown() throws {
        let fixture = try LogFixture()
        let session = fixture.session("readonly")
        fixture.log.recordTurn(session, line: "Read the parser and explained it")
        fixture.log.recordDone(session, text: "Look around", source: .todo)
        fixture.log.setNext(session, ["Nothing"])

        #expect(!fixture.fileExists)
        #expect(fixture.log.entry(for: "claude:readonly") == nil)
        #expect(fixture.log.entries(byDay: fixture.now, calendar: utc()).isEmpty)
        #expect(fixture.log.days(calendar: utc()).isEmpty)
    }

    @Test func aReadOnlySessionsItemsAppearOnceItEditsAFile() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordTurn(session, line: "Traced the failure")
        #expect(!fixture.fileExists)
        fixture.log.noteEdit(session, path: "Sources/A.swift")

        #expect(fixture.fileExists)
        #expect(fixture.log.entry(for: "claude:s1")?.done.map(\.text) == ["Traced the failure"])
    }

    @Test func aPullRequestAloneOrAQuestionAloneIsEnoughToBeWritten() throws {
        let fixture = try LogFixture()
        fixture.log.notePullRequest(fixture.session("pr"), SmartLogPullRequest(number: 5, isDraft: false, url: "https://github.com/example/repo/pull/5"))
        fixture.log.recordQuestion(fixture.session("q"), text: "Which branch should I use?")

        #expect(fixture.log.entry(for: "claude:pr") != nil)
        #expect(fixture.log.entry(for: "claude:q") != nil)
    }

    @Test func aMalformedPullRequestIsIgnored() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.notePullRequest(session, SmartLogPullRequest(number: 0, isDraft: false, url: "https://github.com/example/repo/pull/1"))
        fixture.log.notePullRequest(session, SmartLogPullRequest(number: 3, isDraft: false, url: "javascript:alert(1)"))
        fixture.log.notePullRequest(session, SmartLogPullRequest(number: 4, isDraft: false, url: "https://github.com/x?token=" + Synthetic.token))

        #expect(!fixture.fileExists)
    }

    @Test func listsAreCutToTheirLimits() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        for index in 0..<30 { fixture.log.noteEdit(session, path: "Sources/File\(index).swift") }
        fixture.log.setNext(session, (0..<9).map { "step \($0)" })
        for index in 0..<70 { fixture.log.recordDone(session, text: "item \(index)", source: .todo) }

        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.files.count == SmartLog.maxFiles)
        #expect(entry.files.last == "Sources/File29.swift")
        #expect(entry.files.first == "Sources/File10.swift")
        #expect(entry.next == (0..<5).map { "step \($0)" })
        #expect(entry.done.count == SmartLog.maxDone)
        #expect(entry.done.last?.text == "item 69")
    }

    @Test func repeatedFilesAndRepeatedDoneItemsAppearOnce() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.noteEdit(session, path: "A.swift")
        fixture.log.noteEdit(session, path: "B.swift")
        fixture.log.noteEdit(session, path: "A.swift")
        fixture.log.recordDone(session, text: "Fixed it", source: .model)
        fixture.log.recordDone(session, text: "Fixed it", source: .todo)

        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.files == ["B.swift", "A.swift"])
        #expect(entry.done.count == 1)
    }

    @Test func anEditToAProtectedPlaceIsNotLogged() throws {
        let fixture = try LogFixture()
        fixture.log.noteEdit(fixture.session("s1"), path: "~/.ssh/config")
        fixture.log.noteEdit(fixture.session("s2"), path: "/Users/someone/.codex/config.toml")

        #expect(!fixture.fileExists)
    }

    @Test func aHomePathIsStoredWithoutTheAccountName() throws {
        let fixture = try LogFixture()
        fixture.log.noteEdit(fixture.session("s1"), path: "/Users/someone/Projects/bellhop/Sources/A.swift")

        #expect(fixture.log.entry(for: "claude:s1")?.files == ["~/Projects/bellhop/Sources/A.swift"])
    }

    @Test func aSessionWithABadIdentityIsRefused() throws {
        let fixture = try LogFixture()
        fixture.log.noteEdit(SmartLogSession(agent: "Claude", nativeID: "s1", subject: "", project: ""), path: "A.swift")
        fixture.log.noteEdit(SmartLogSession(agent: "claude", nativeID: "", subject: "", project: ""), path: "A.swift")
        fixture.log.noteEdit(SmartLogSession(agent: "claude", nativeID: "has space", subject: "", project: ""), path: "A.swift")
        fixture.log.noteEdit(SmartLogSession(agent: "claude", nativeID: Synthetic.token, subject: "", project: ""), path: "A.swift")

        #expect(!fixture.fileExists)
    }

    @Test func aLaterEmptySubjectKeepsTheEarlierOne() throws {
        let fixture = try LogFixture()
        fixture.log.noteEdit(fixture.session("s1", subject: "Fix the parser"), path: "A.swift")
        fixture.log.recordTurn(fixture.session("s1", subject: "", project: ""), line: nil)
        #expect(fixture.log.entry(for: "claude:s1")?.subject == "Fix the parser")
        #expect(fixture.log.entry(for: "claude:s1")?.project == "bellhop")

        fixture.log.recordTurn(fixture.session("s1", subject: "Rewrite the parser"), line: nil)
        #expect(fixture.log.entry(for: "claude:s1")?.subject == "Rewrite the parser")
    }

    @Test func repeatingACallChangesNothing() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.noteEdit(session, path: "A.swift")
        let first = try #require(fixture.log.entry(for: "claude:s1"))
        fixture.advance(days: 1)
        fixture.log.noteEdit(session, path: "A.swift")

        #expect(fixture.log.entry(for: "claude:s1") == first)
    }

    // MARK: Questions

    @Test func acknowledgeClearsAQuestionFromTheOpenListButKeepsTheEntry() throws {
        let fixture = try LogFixture()
        fixture.log.recordQuestion(fixture.session("s1"), text: "Which branch?")
        #expect(fixture.log.openQuestions.map(\.key) == ["claude:s1"])
        let updated = try #require(fixture.log.entry(for: "claude:s1")).updated
        fixture.advance(days: 1)
        fixture.log.acknowledge(key: "claude:s1")

        #expect(fixture.log.openQuestions.isEmpty)
        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.openQuestion?.acknowledged == true)
        #expect(entry.openQuestion?.text == "Which branch?")
        #expect(entry.updated == updated)
    }

    @Test func acknowledgingAnUnknownKeyChangesNothing() throws {
        let fixture = try LogFixture()
        fixture.log.recordQuestion(fixture.session("s1"), text: "Which branch?")
        fixture.log.acknowledge(key: "claude:other")
        fixture.log.acknowledge(key: "")

        #expect(fixture.log.openQuestions.count == 1)
    }

    @Test func aGenuinePromptResolvesTheQuestionAndRecordsNothingElse() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordQuestion(session, text: "Which branch?")
        fixture.log.userPrompted(session)

        #expect(fixture.log.openQuestions.isEmpty)
        #expect(fixture.log.entry(for: "claude:s1")?.openQuestion?.acknowledged == true)
    }

    @Test func aPromptFromASessionWithNoEntryCreatesNone() throws {
        let fixture = try LogFixture()
        fixture.log.userPrompted(fixture.session("new"))

        #expect(!fixture.fileExists)
        #expect(fixture.log.entry(for: "claude:new") == nil)
    }

    @Test func aNewQuestionAfterAnAcknowledgedOneIsOpenAgain() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordQuestion(session, text: "Which branch?")
        fixture.log.acknowledge(key: "claude:s1")
        fixture.log.recordQuestion(session, text: "Which branch?")

        #expect(fixture.log.openQuestions.count == 1)
    }

    @Test func theSameOpenQuestionAskedAgainKeepsItsTime() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordQuestion(session, text: "Which branch?")
        let first = try #require(fixture.log.entry(for: "claude:s1")?.openQuestion)
        fixture.advance(days: 1)
        fixture.log.recordQuestion(session, text: "Which branch?")

        #expect(fixture.log.entry(for: "claude:s1")?.openQuestion == first)
    }

    @Test func openQuestionsAreNewestFirstAndSkipArchivedEntries() throws {
        let fixture = try LogFixture()
        fixture.log.recordQuestion(fixture.session("old"), text: "First?")
        fixture.advance(days: 1)
        fixture.log.recordQuestion(fixture.session("new"), text: "Second?")
        fixture.advance(days: 1)
        fixture.log.recordQuestion(fixture.session("gone"), text: "Third?")
        fixture.log.archive(key: "claude:gone")

        #expect(fixture.log.openQuestions.map(\.key) == ["claude:new", "claude:old"])
    }

    @Test func aQuestionThatHoldsASecretClearsTheOldOne() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordQuestion(session, text: "Which branch?")
        fixture.log.recordQuestion(session, text: "Use " + Synthetic.assignment + " for it?")

        #expect(fixture.log.openQuestions.isEmpty)
        #expect(fixture.log.entry(for: "claude:s1") == nil)
    }

    // MARK: Archive

    @Test func archiveMovesAnEntryOutOfTheDayListsAndIntoArchived() throws {
        let fixture = try LogFixture()
        fixture.edited("s1")
        fixture.edited("s2")
        fixture.log.archive(key: "claude:s1")

        #expect(fixture.log.archived.map(\.key) == ["claude:s1"])
        #expect(fixture.log.entries(byDay: fixture.now, calendar: utc()).map(\.key) == ["claude:s2"])
    }

    // MARK: Provider off

    @Test func dropModelLinesRemovesModelLinesAndKeepsToDoItems() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.noteEdit(session, path: "A.swift")
        fixture.log.recordTurn(session, line: "Fixed the chunk-edge parse")
        fixture.log.recordDone(session, text: "Add a regression test", source: .todo)
        fixture.log.dropModelLines()

        #expect(fixture.log.entry(for: "claude:s1")?.done.map(\.text) == ["Add a regression test"])
        fixture.reopen()
        #expect(fixture.log.entry(for: "claude:s1")?.done.map(\.text) == ["Add a regression test"])
        #expect(!fixture.fileText.contains("chunk-edge"))
    }

    // MARK: Days

    @Test func entriesGroupByTheCallersDayAcrossABoundary() throws {
        let fixture = try LogFixture()
        fixture.now = instant("2027-01-15T23:30:00Z")
        fixture.edited("late")
        fixture.now = instant("2027-01-16T00:30:00Z")
        fixture.edited("early")
        let reference = fixture.now

        let utcDays = utc().startOfDay(for: reference)
        #expect(fixture.log.days(calendar: utc()) == [utcDays, utcDays.addingTimeInterval(-86_400)])
        #expect(fixture.log.entries(byDay: reference, calendar: utc()).map(\.key) == ["claude:early"])
        #expect(fixture.log.entries(byDay: reference.addingTimeInterval(-86_400), calendar: utc()).map(\.key) == ["claude:late"])
    }

    @Test func theSameEntriesLandOnOneDayOrTwoDependingOnTheTimeZone() throws {
        let fixture = try LogFixture()
        fixture.now = instant("2027-01-15T23:30:00Z")
        fixture.edited("late")
        fixture.now = instant("2027-01-16T00:30:00Z")
        fixture.edited("early")
        let reference = fixture.now

        // 18:30 and 19:30 on the 15th in New York: one day, newest first.
        let newYork = calendar("America/New_York")
        #expect(fixture.log.days(calendar: newYork).count == 1)
        #expect(fixture.log.entries(byDay: reference, calendar: newYork).map(\.key) == ["claude:early", "claude:late"])

        // 08:30 and 09:30 on the 16th in Tokyo: one day as well.
        let tokyo = calendar("Asia/Tokyo")
        #expect(fixture.log.days(calendar: tokyo).count == 1)
        #expect(fixture.log.entries(byDay: reference, calendar: tokyo).count == 2)

        // UTC puts them on two different days.
        #expect(fixture.log.days(calendar: utc()).count == 2)
    }

    // MARK: No prompt

    /// No `SmartLog` method takes a user's prompt: `userPrompted` carries only the session, and every
    /// string parameter is a turn line, a done item, a question, a path or a next step. What could be
    /// stored is pinned here, so a field for a prompt cannot appear without this test changing.
    @Test func theStoredShapeHasNoFieldForAPrompt() throws {
        func labels(_ value: Any) -> [String] { Mirror(reflecting: value).children.compactMap(\.label).sorted() }
        let now = Date(timeIntervalSince1970: 0)
        let entry = SmartLogEntry(key: "a:b", agent: "a", nativeID: "b", subject: "", project: "", done: [], openQuestion: nil,
                                  next: [], files: [], pullRequest: nil, started: now, updated: now, archived: false)

        #expect(labels(entry) == ["agent", "archived", "done", "files", "key", "nativeID", "next", "openQuestion",
                                  "project", "pullRequest", "started", "subject", "updated"])
        #expect(labels(SmartLogDone(text: "", at: now, source: .model)) == ["at", "source", "text"])
        #expect(labels(SmartLogQuestion(text: "", at: now, acknowledged: false)) == ["acknowledged", "at", "text"])
        #expect(labels(SmartLogPullRequest(number: 1, isDraft: false, url: "")) == ["isDraft", "number", "url"])
        #expect(labels(SmartLogFile()) == ["entries", "version"])
    }
}

// MARK: - The file

@Suite @MainActor struct SmartLogFileTests {
    @Test func roundTripsThroughTheFile() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1")
        fixture.log.recordTurn(session, line: "Fixed the chunk-edge parse")
        fixture.log.recordDone(session, text: "Reproduce the failure", source: .todo)
        fixture.log.noteEdit(session, path: "Sources/Bellhop/Parser.swift")
        fixture.log.recordQuestion(session, text: "Install hooks globally or per project?")
        fixture.log.setNext(session, ["Run CI"])
        fixture.log.notePullRequest(session, SmartLogPullRequest(number: 81, isDraft: false, url: "https://github.com/example/repo/pull/81"))
        fixture.advance(days: 1)
        fixture.edited("s2")
        let expected = [try #require(fixture.log.entry(for: "claude:s1")), try #require(fixture.log.entry(for: "claude:s2"))]

        fixture.reopen()
        #expect([fixture.log.entry(for: "claude:s1"), fixture.log.entry(for: "claude:s2")] == expected)
    }

    @Test func theFileIsVersionOneWithAnEntriesList() throws {
        let fixture = try LogFixture()
        fixture.edited("s1")
        let json = try fixture.fileJSON()

        #expect(json["version"] as? Int == 1)
        let entries = try #require(json["entries"] as? [[String: Any]])
        #expect(entries.first?["key"] as? String == "claude:s1")
    }

    @Test func theFileIsPrivateAndLeavesNoTemporaryFile() throws {
        let fixture = try LogFixture()
        fixture.edited("s1")
        fixture.edited("s2")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.url.path)

        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(names == ["smart-log.json"])
    }

    @Test func aLooserExistingFileIsReplacedByAPrivateOne() throws {
        let fixture = try LogFixture { url in
            try Data("{\"version\":1,\"entries\":[]}".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
        fixture.edited("s1")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.url.path)

        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func aMissingFileIsAnEmptyLogAndWritesNothingUntilThereIsSomething() throws {
        let fixture = try LogFixture()

        #expect(fixture.log.openQuestions.isEmpty)
        #expect(fixture.log.archived.isEmpty)
        #expect(!fixture.fileExists)
        #expect(!FileManager.default.fileExists(atPath: fixture.asideURL.path))
    }

    // MARK: Secrets

    @Test func aSecretIsDroppedOnWriteNotMasked() throws {
        let fixture = try LogFixture()
        let session = fixture.session("s1", subject: "Rotate " + Synthetic.token, project: "bellhop")
        fixture.log.noteEdit(session, path: "Sources/A.swift")
        fixture.log.noteEdit(session, path: "Sources/" + Synthetic.token + ".swift")
        fixture.log.recordTurn(session, line: "Set " + Synthetic.assignment + " in the config")
        fixture.log.recordDone(session, text: "Used " + Synthetic.token, source: .todo)
        fixture.log.recordDone(session, text: "Wrote the migration", source: .todo)
        fixture.log.setNext(session, ["Export " + Synthetic.assignment, "Run CI"])
        fixture.log.recordQuestion(session, text: "Is " + Synthetic.token + " the right one?")

        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.subject.isEmpty)
        #expect(entry.files == ["Sources/A.swift"])
        #expect(entry.done.map(\.text) == ["Wrote the migration"])
        #expect(entry.next == ["Run CI"])
        #expect(entry.openQuestion == nil)
        #expect(!fixture.fileText.contains(Synthetic.token))
        #expect(!fixture.fileText.contains("correct-horse"))
        #expect(!fixture.fileText.contains("[redacted]"))
    }

    @Test func aSecretInAFileIsDroppedOnLoadAndTheFileIsCleaned() throws {
        let fixture = try LogFixture { url in
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            let dirty = SmartLogEntry(
                key: "claude:s1", agent: "claude", nativeID: "s1", subject: "Rotate " + Synthetic.token, project: "bellhop",
                done: [SmartLogDone(text: "Used " + Synthetic.token, at: at, source: .model),
                       SmartLogDone(text: "Wrote the migration", at: at, source: .todo)],
                openQuestion: SmartLogQuestion(text: "Use " + Synthetic.assignment + "?", at: at, acknowledged: false),
                next: ["Export " + Synthetic.assignment, "Run CI"], files: ["Sources/A.swift", "Sources/" + Synthetic.token],
                pullRequest: SmartLogPullRequest(number: 3, isDraft: false, url: "https://github.com/x?t=" + Synthetic.token),
                started: at, updated: at, archived: false)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(SmartLogFile(entries: [dirty])).write(to: url)
        }

        let entry = try #require(fixture.log.entry(for: "claude:s1"))
        #expect(entry.subject.isEmpty)
        #expect(entry.done.map(\.text) == ["Wrote the migration"])
        #expect(entry.openQuestion == nil)
        #expect(entry.next == ["Run CI"])
        #expect(entry.files == ["Sources/A.swift"])
        #expect(entry.pullRequest == nil)
        #expect(!fixture.fileText.contains(Synthetic.token))
        #expect(!fixture.fileText.contains("correct-horse"))
    }

    @Test func anEntryWhoseKeyDoesNotMatchItsIdentityIsDroppedOnLoad() throws {
        let fixture = try LogFixture { url in
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            let entry = SmartLogEntry(
                key: "claude:other", agent: "claude", nativeID: "s1", subject: "", project: "", done: [], openQuestion: nil,
                next: [], files: ["A.swift"], pullRequest: nil, started: at, updated: at, archived: false)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(SmartLogFile(entries: [entry])).write(to: url)
        }

        #expect(fixture.log.entry(for: "claude:other") == nil)
        #expect(fixture.log.entry(for: "claude:s1") == nil)
    }

    // MARK: Retention

    @Test func entriesOlderThanFourteenDaysAreDropped() throws {
        let fixture = try LogFixture()
        fixture.edited("old")
        fixture.advance(days: 13)
        fixture.edited("recent")
        fixture.advance(days: 1.5)

        // "old" is now 14.5 days old and "recent" 1.5: a write prunes, and so does a restart.
        fixture.edited("recent", file: "Sources/B.swift")
        #expect(fixture.log.entry(for: "claude:old") == nil)
        #expect(fixture.log.entry(for: "claude:recent") != nil)
        fixture.reopen()
        #expect(fixture.log.entry(for: "claude:old") == nil)
        #expect(!fixture.fileText.contains("claude:old"))
    }

    @Test func anEntryExactlyFourteenDaysOldIsKept() throws {
        let fixture = try LogFixture()
        fixture.edited("edge")
        fixture.advance(days: 14)
        fixture.reopen()

        #expect(fixture.log.entry(for: "claude:edge") != nil)
    }

    @Test func anOldFileIsPrunedOnLoadAndDeletedWhenNothingIsLeft() throws {
        let fixture = try LogFixture()
        fixture.edited("s1")
        fixture.advance(days: 20)
        fixture.reopen()

        #expect(fixture.log.entry(for: "claude:s1") == nil)
        #expect(!fixture.fileExists)
    }

    @Test func atMostThreeHundredEntriesAreKeptAndTheOldestGoFirst() throws {
        let fixture = try LogFixture()
        for index in 0..<(SmartLog.maxEntries + 5) {
            fixture.now = fixture.now.addingTimeInterval(60)
            fixture.edited(String(format: "s%03d", index))
        }

        #expect(fixture.log.entry(for: "claude:s000") == nil)
        #expect(fixture.log.entry(for: "claude:s004") == nil)
        #expect(fixture.log.entry(for: "claude:s005") != nil)
        #expect(fixture.log.entry(for: String(format: "claude:s%03d", SmartLog.maxEntries + 4)) != nil)
        fixture.reopen()
        let json = try fixture.fileJSON()
        #expect((json["entries"] as? [Any])?.count == SmartLog.maxEntries)
    }

    @Test func entriesAreCountedByLastUpdateNotByCreation() throws {
        let fixture = try LogFixture()
        for index in 0..<SmartLog.maxEntries {
            fixture.now = fixture.now.addingTimeInterval(60)
            fixture.edited(String(format: "s%03d", index))
        }
        fixture.now = fixture.now.addingTimeInterval(60)
        fixture.edited("s000", file: "Sources/Again.swift")
        fixture.now = fixture.now.addingTimeInterval(60)
        fixture.edited("extra")

        #expect(fixture.log.entry(for: "claude:s000") != nil)
        #expect(fixture.log.entry(for: "claude:s001") == nil)
    }

    @Test func sessionsWithNothingToShowDoNotPushOutRealEntries() throws {
        let fixture = try LogFixture()
        fixture.edited("keeper")
        for index in 0..<(SmartLog.maxEntries + 10) {
            fixture.now = fixture.now.addingTimeInterval(60)
            fixture.log.recordTurn(fixture.session("quiet\(index)"), line: "Looked around")
        }

        #expect(fixture.log.entry(for: "claude:keeper") != nil)
    }

    // MARK: Corrupt and newer files

    @Test func aCorruptFileIsKeptAsideAndTheLogStartsEmpty() throws {
        let junk = Data("{\"version\": 1, \"entries\": [oops".utf8)
        let fixture = try LogFixture { try junk.write(to: $0) }

        #expect(fixture.log.openQuestions.isEmpty)
        #expect(fixture.log.archived.isEmpty)
        #expect(try Data(contentsOf: fixture.asideURL) == junk)
        #expect(!fixture.fileExists)

        fixture.edited("s1")
        #expect(fixture.fileExists)
        #expect(try Data(contentsOf: fixture.asideURL) == junk)
        fixture.reopen()
        #expect(fixture.log.entry(for: "claude:s1") != nil)
    }

    @Test func aFileNewerThanThisVersionIsKeptAsideUntouched() throws {
        let future = Data("{\"version\": 2, \"entries\": \"a shape this version does not know\", \"extra\": true}".utf8)
        let fixture = try LogFixture { try future.write(to: $0) }

        #expect(fixture.log.entry(for: "claude:s1") == nil)
        #expect(try Data(contentsOf: fixture.asideURL) == future)
        #expect(!fixture.fileExists)
        fixture.edited("s1")
        #expect(fixture.log.entry(for: "claude:s1") != nil)
        #expect(try Data(contentsOf: fixture.asideURL) == future)
    }

    @Test func aFileWithNoVersionOrTheWrongShapeIsKeptAside() throws {
        for text in ["[]", "{}", "{\"version\": 1}", "{\"version\": \"1\", \"entries\": []}", ""] {
            let fixture = try LogFixture { try Data(text.utf8).write(to: $0) }
            #expect(FileManager.default.fileExists(atPath: fixture.asideURL.path), "\(text)")
            #expect(!fixture.fileExists, "\(text)")
        }
    }

    @Test func aSecondBadFileReplacesTheEarlierAsideCopy() throws {
        let second = Data("second".utf8)
        let fixture = try LogFixture { url in
            try Data("first".utf8).write(to: url.appendingPathExtension("bad"))
            try second.write(to: url)
        }

        #expect(try Data(contentsOf: fixture.asideURL) == second)
    }

    // MARK: Clear

    @Test func clearDeletesTheFileAndEmptiesTheLog() throws {
        let fixture = try LogFixture()
        fixture.edited("s1")
        fixture.log.recordQuestion(fixture.session("s2"), text: "Which branch?")
        #expect(fixture.fileExists)
        fixture.log.clear()

        #expect(!fixture.fileExists)
        #expect(fixture.log.openQuestions.isEmpty)
        #expect(fixture.log.entry(for: "claude:s1") == nil)
        fixture.reopen()
        #expect(fixture.log.entry(for: "claude:s1") == nil)
    }

    @Test func clearAlsoDeletesTheAsideCopyAndAWriteAfterwardsStartsAFreshFile() throws {
        let fixture = try LogFixture { try Data("junk".utf8).write(to: $0) }
        #expect(FileManager.default.fileExists(atPath: fixture.asideURL.path))
        fixture.log.clear()
        #expect(!FileManager.default.fileExists(atPath: fixture.asideURL.path))

        fixture.edited("s1")
        #expect(fixture.fileExists)
    }

    @Test func clearOnAnEmptyLogIsHarmless() throws {
        let fixture = try LogFixture()
        fixture.log.clear()

        #expect(!fixture.fileExists)
    }
}
