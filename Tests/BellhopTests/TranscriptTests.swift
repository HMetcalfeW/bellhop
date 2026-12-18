import Foundation
import Testing
@testable import Bellhop

/// Builds throwaway transcripts under the system temp dir; never reads ~/.claude.
enum TranscriptFixture {
    static func tempDir() -> URL {
        let dir = TestEnv.temporaryDirectory
            .appendingPathComponent("bellhop-transcript-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func user(_ text: String, cwd: String? = nil, meta: Bool = false) -> String {
        var obj: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        if let cwd { obj["cwd"] = cwd }
        if meta { obj["isMeta"] = true }
        return json(obj)
    }

    static func aiTitle(_ title: String) -> String {
        json(["type": "ai-title", "aiTitle": title, "sessionId": "s"])
    }

    static func assistant(_ text: String, at stamp: String? = nil, sidechain: Bool = false) -> String {
        var obj: [String: Any] = [
            "type": "assistant",
            "message": ["role": "assistant", "content": [["type": "text", "text": text]]],
        ]
        if let stamp { obj["timestamp"] = stamp }
        if sidechain { obj["isSidechain"] = true }
        return json(obj)
    }

    /// An assistant record that calls a tool and says nothing.
    static func toolCall(at stamp: String) -> String {
        json([
            "type": "assistant", "timestamp": stamp,
            "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "ls"]],
            ]],
        ])
    }

    /// The user record that carries a tool's output back to the model.
    static func toolResult(_ output: String, at stamp: String? = nil) -> String {
        var obj: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_1", "content": output],
            ]],
        ]
        if let stamp { obj["timestamp"] = stamp }
        return json(obj)
    }

    /// 2026-12-17 at the given UTC time of day.
    static func instant(_ hour: Int, _ minute: Int, _ second: Int, millis: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = DateComponents(year: 2026, month: 12, day: 17, hour: hour, minute: minute, second: second)
        return calendar.date(from: parts)!.addingTimeInterval(Double(millis) / 1000)
    }

    static func json(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Lines joined with newlines, each terminated.
    static func text(_ lines: [String]) -> String { lines.map { $0 + "\n" }.joined() }

    @discardableResult
    static func write(_ content: String, to url: URL) -> URL {
        try! Data(content.utf8).write(to: url)
        return url
    }

    static func append(_ content: String, to url: URL) {
        let fh = try! FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try! fh.seekToEnd()
        try! fh.write(contentsOf: Data(content.utf8))
    }

    /// A newline-terminated garbage line of exactly `bytes` bytes in total.
    static func filler(_ bytes: Int) -> String { String(repeating: "x", count: bytes - 1) + "\n" }
}

@Suite struct TranscriptTests {
    typealias F = TranscriptFixture
    let dir = F.tempDir()

    func file(_ lines: [String], name: String = "s.jsonl") -> URL {
        F.write(F.text(lines), to: dir.appendingPathComponent(name))
    }

    // MARK: title

    @Test func lastAITitleWins() {
        let url = file([F.aiTitle("First"), F.user("hi"), F.aiTitle("Second"), F.aiTitle("Third")])
        #expect(Transcript.lastAITitle(url) == "Third")
    }

    @Test func emptyTitlesAreSkipped() {
        let url = file([F.aiTitle("Real"), F.aiTitle("")])
        #expect(Transcript.lastAITitle(url) == "Real")
    }

    @Test func noTitleIsNil() {
        #expect(Transcript.lastAITitle(file([F.user("hi"), F.assistant("yo")])) == nil)
    }

    // MARK: head

    @Test func headGivesCwdAndFirstPrompt() {
        let url = file([F.user("Fix the bug", cwd: "/work/app"), F.user("second prompt")])
        let h = Transcript.head(url)
        #expect(h.cwd == "/work/app")
        #expect(h.firstPrompt == "Fix the bug")
    }

    @Test func metaAndAngleBracketPromptsAreSkipped() {
        let url = file([
            F.user("meta note", cwd: "/w", meta: true),
            F.user("<command-name>/clear</command-name>"),
            F.user("The real prompt"),
        ])
        let h = Transcript.head(url)
        #expect(h.firstPrompt == "The real prompt")
        #expect(h.cwd == "/w")
    }

    @Test func promptFromContentParts() {
        let line = F.json(["type": "user", "cwd": "/w", "message": ["content": [
            ["type": "text", "text": "part one"], ["type": "image"], ["type": "text", "text": "part two"],
        ]]])
        #expect(Transcript.head(file([line])).firstPrompt == "part one part two")
    }

    @Test func promptlessFileHasNoPrompt() {
        let h = Transcript.head(file([F.user("x", cwd: "/w", meta: true), F.assistant("hello")]))
        #expect(h.firstPrompt == nil)
        #expect(h.cwd == "/w")
    }

    // MARK: chunk boundaries

    @Test func titleBeyondHeadChunkIsFoundInTail() {
        let url = file([F.user("hello", cwd: "/w")])
        F.append(F.filler(Transcript.headSize + 1000), to: url)
        F.append(F.text([F.aiTitle("Late title")]), to: url)
        #expect(Transcript.lastAITitle(url) == "Late title")
        #expect(Transcript.head(url).firstPrompt == "hello")
    }

    @Test func hugeFileWithGarbageInTheMiddle() {
        let url = file([F.user("start", cwd: "/w"), F.aiTitle("Ancient")])
        F.append(F.filler(Transcript.tailSize * 2 + 12345), to: url)   // garbage, no JSON at all
        F.append(F.text([F.assistant("late"), F.aiTitle("Recent")]), to: url)
        #expect(Transcript.lastAITitle(url) == "Recent")
        let h = Transcript.head(url)
        #expect(h.firstPrompt == "start")
        #expect(h.cwd == "/w")
    }

    @Test func titleOutsideTailIsNotRead() {
        let url = file([F.aiTitle("Ancient")])
        F.append(F.filler(Transcript.tailSize * 2), to: url)
        #expect(Transcript.lastAITitle(url) == nil)
    }

    @Test func lineCutAtTailEdgeIsIgnored() {
        // The only title line straddles the tail start: its fragment has the marker but is not
        // valid JSON.
        let pad = String(repeating: "p", count: 60)
        let title = #"{"pad":"\#(pad)","type":"ai-title","aiTitle":"Cut"}"# + "\n"
        let size = Transcript.tailSize - 40
        let url = F.write(title + F.filler(size), to: dir.appendingPathComponent("cut.jsonl"))
        let total = title.utf8.count + size
        let tailStart = total - Transcript.tailSize
        #expect(tailStart > 0 && tailStart < title.utf8.count)   // the cut really lands inside the title line
        #expect(Transcript.lastAITitle(url) == nil)
    }

    @Test func lineCutAtHeadEdgeIsIgnored() {
        // A prompt line that begins inside the head chunk and ends beyond it.
        let lead = F.filler(Transcript.headSize - 30)
        let url = F.write(lead + F.text([F.user("Straddles", cwd: "/w")]), to: dir.appendingPathComponent("h.jsonl"))
        let h = Transcript.head(url)
        #expect(h.firstPrompt == nil)
        #expect(h.cwd == "")
    }

    @Test func promptJustInsideHeadChunkIsRead() {
        let line = F.text([F.user("Fits", cwd: "/w")])
        let lead = F.filler(Transcript.headSize - line.utf8.count)
        let url = F.write(lead + line + F.filler(5000), to: dir.appendingPathComponent("h2.jsonl"))
        #expect(Transcript.head(url).firstPrompt == "Fits")
    }

    // MARK: degenerate files

    @Test func emptyFile() {
        let url = F.write("", to: dir.appendingPathComponent("e.jsonl"))
        #expect(Transcript.lastAITitle(url) == nil)
        let h = Transcript.head(url)
        #expect(h.firstPrompt == nil)
        #expect(h.cwd == "")
    }

    @Test func missingFile() {
        let url = dir.appendingPathComponent("nope.jsonl")
        #expect(Transcript.lastAITitle(url) == nil)
        #expect(Transcript.head(url).firstPrompt == nil)
        #expect(Transcript.head(url).cwd == "")
    }

    @Test func garbageOnlyFile() {
        let url = file(["not json", "{broken", ##"{"type":"ai-title","aiTitle":"##])
        #expect(Transcript.lastAITitle(url) == nil)
        #expect(Transcript.head(url).firstPrompt == nil)
    }

    // MARK: growing and shrinking files

    @Test func growingFileGivesNewerTitle() {
        let url = file([F.user("hi", cwd: "/w"), F.aiTitle("Old")])
        #expect(Transcript.lastAITitle(url) == "Old")
        F.append(F.text([F.assistant("more"), F.aiTitle("New")]), to: url)
        #expect(Transcript.lastAITitle(url) == "New")
    }

    @Test func halfWrittenLineIsIgnored() {
        let url = file([F.aiTitle("Complete")])
        let partial = String(F.aiTitle("Half").dropLast(10))
        F.append(partial, to: url)   // no newline: still being written
        #expect(Transcript.lastAITitle(url) == "Complete")
        F.append(String(F.aiTitle("Half").suffix(10)) + "\n", to: url)
        #expect(Transcript.lastAITitle(url) == "Half")
    }

    @Test func unterminatedCompleteLookingLineIsIgnored() {
        let url = F.write(F.aiTitle("Done") + "\n" + F.aiTitle("Racing"), to: dir.appendingPathComponent("r.jsonl"))
        #expect(Transcript.lastAITitle(url) == "Done")
        #expect(Transcript.head(F.write(F.user("only", cwd: "/w"), to: dir.appendingPathComponent("r2.jsonl"))).firstPrompt == nil)
    }

    @Test func truncatedBetweenReadsDoesNotCrash() throws {
        let url = file([F.user("hi", cwd: "/w"), F.aiTitle("Before")])
        #expect(Transcript.lastAITitle(url) == "Before")
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: 0)
        try fh.close()
        #expect(Transcript.lastAITitle(url) == nil)
        #expect(Transcript.head(url).firstPrompt == nil)
        F.append(F.text([F.aiTitle("After")]), to: url)
        #expect(Transcript.lastAITitle(url) == "After")
    }

    // MARK: last assistant text

    @Test func lastAssistantTextIsTheNewestMainThreadTextWithItsTime() {
        let url = file([
            F.assistant("Older", at: "2026-12-17T10:00:00.000Z"),
            F.assistant("Reading the store now.", at: "2026-12-17T10:00:05.250Z"),
        ])
        let found = Transcript.lastAssistantText(url)
        #expect(found?.text == "Reading the store now.")
        #expect(found?.at == F.instant(10, 0, 5, millis: 250))
    }

    @Test func aTimestampWithoutFractionalSecondsIsRead() {
        let url = file([F.assistant("Whole seconds", at: "2026-12-17T10:00:05Z")])
        #expect(Transcript.lastAssistantText(url)?.at == F.instant(10, 0, 5))
    }

    @Test func aSidechainRecordIsSkipped() {
        let url = file([
            F.assistant("The main thread's words", at: "2026-12-17T10:00:00Z"),
            F.assistant("A subagent's words", at: "2026-12-17T10:00:09Z", sidechain: true),
        ])
        #expect(Transcript.lastAssistantText(url)?.text == "The main thread's words")
    }

    @Test func aTailOfOnlySidechainRecordsHasNoText() {
        let url = file([F.assistant("A subagent's words", at: "2026-12-17T10:00:09Z", sidechain: true)])
        #expect(Transcript.lastAssistantText(url) == nil)
    }

    @Test func aToolCallAfterTheTextDoesNotHideIt() {
        let url = file([
            F.assistant("Checking the build.", at: "2026-12-17T10:00:00Z"),
            F.toolCall(at: "2026-12-17T10:00:01Z"),
            F.toolResult("ok", at: "2026-12-17T10:00:02Z"),
        ])
        #expect(Transcript.lastAssistantText(url)?.text == "Checking the build.")
    }

    @Test func theLastTextBlockOfARecordWins() {
        let line = F.json([
            "type": "assistant", "timestamp": "2026-12-17T10:00:00Z",
            "message": ["content": [
                ["type": "text", "text": "First block"],
                ["type": "tool_use", "id": "t", "name": "Bash", "input": [:]],
                ["type": "text", "text": "Second block"],
            ]],
        ])
        #expect(Transcript.lastAssistantText(file([line]))?.text == "Second block")
    }

    @Test func aRecordWithoutATimestampIsSkipped() {
        let url = file([
            F.assistant("Stamped", at: "2026-12-17T10:00:00Z"),
            F.assistant("Unstamped"),
        ])
        #expect(Transcript.lastAssistantText(url)?.text == "Stamped")
    }

    @Test func aTailOfToolOutputHasNoSentence() {
        // The assistant's words sit before the tail; everything inside it is tool output.
        let url = file([F.assistant("Far behind the tail", at: "2026-12-17T10:00:00Z")])
        let output = F.toolResult(String(repeating: "assistant output line ", count: 64), at: "2026-12-17T10:00:01Z")
        let record = output + "\n"
        var padding = ""
        while padding.utf8.count < Transcript.tailSize + 1024 { padding += record }
        F.append(padding, to: url)
        #expect(Transcript.lastAssistantText(url) == nil)
    }

    @Test func textBeyondTheTailIsNotRead() {
        let url = file([F.assistant("Ancient", at: "2026-12-17T10:00:00Z")])
        F.append(F.filler(Transcript.tailSize * 2), to: url)
        #expect(Transcript.lastAssistantText(url) == nil)
    }

    @Test func assistantTextOnAMissingOrEmptyFileIsNil() {
        #expect(Transcript.lastAssistantText(dir.appendingPathComponent("nope.jsonl")) == nil)
        #expect(Transcript.lastAssistantText(F.write("", to: dir.appendingPathComponent("e2.jsonl"))) == nil)
    }

    @Test func aHalfWrittenAssistantLineIsIgnored() {
        let url = file([F.assistant("Complete", at: "2026-12-17T10:00:00Z")])
        F.append(String(F.assistant("Half", at: "2026-12-17T10:00:09Z").dropLast(10)), to: url)
        #expect(Transcript.lastAssistantText(url)?.text == "Complete")
    }
}
