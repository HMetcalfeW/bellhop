import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct AgyUsageTests {
    private let now = Date(timeIntervalSince1970: 1_797_560_000)

    private func parse(_ json: String) -> UsageReading? {
        AgyUsage.reading(from: Data(json.utf8), now: now)
    }

    private func quota(_ buckets: String, extra: String = "") -> String {
        "{\"cwd\":\"/work/example\",\(extra)\"quota\":{\(buckets)}}"
    }

    private let fiveHour =
        #""gemini-5h":{"remaining_fraction":0.9183118,"reset_time":"2026-12-18T05:33:57Z","reset_in_seconds":16197}"#
    private let weekly =
        #""gemini-weekly":{"remaining_fraction":0.51367384,"reset_time":"2026-12-24T04:33:57Z","reset_in_seconds":530997}"#

    // MARK: Mapping

    @Test func bothGeminiBucketsBecomeA5hAndAWeekWindow() throws {
        let reading = try #require(parse(quota("\(fiveHour),\(weekly)")))
        #expect(reading.seenAt == now)
        #expect(reading.windows.map(\.minutes) == [300, 10_080])
        let used = reading.windows.map(\.used)
        #expect(abs(used[0] - 8.16882) < 0.0001)
        #expect(abs(used[1] - 48.632616) < 0.0001)
        #expect(reading.windows[0].resetsAt == Date(timeIntervalSince1970: 1_797_572_037))
        #expect(reading.windows[1].resetsAt == Date(timeIntervalSince1970: 1_798_086_837))
    }

    @Test func theLabelShowsTheRemainingPercentToTheNearestPoint() throws {
        for hundredths in 0...100 {
            let fraction = Double(hundredths) / 100
            let reading = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":\#(fraction)}"#)))
            let label = UsageLabel.window(reading.windows[0], now: now)
            #expect(label.remaining == "5h \(hundredths)% left", "\(fraction)")
        }
        let real = try #require(parse(quota(fiveHour)))
        #expect(UsageLabel.window(real.windows[0], now: now).remaining == "5h 91% left")
    }

    @Test func aPlanWithOnlyTheFiveHourBucketGivesOneWindow() throws {
        let reading = try #require(parse(quota(fiveHour)))
        #expect(reading.windows.map(\.minutes) == [300])
    }

    @Test func aPlanWithOnlyTheWeeklyBucketGivesOneWindow() throws {
        let reading = try #require(parse(quota(weekly)))
        #expect(reading.windows.map(\.minutes) == [10_080])
    }

    @Test func thirdPartyBucketsAreIgnored() throws {
        let third = #""3p-5h":{"remaining_fraction":0.1,"reset_in_seconds":60},"3p-weekly":{"remaining_fraction":0.2,"reset_in_seconds":60}"#
        let both = try #require(parse(quota("\(third),\(fiveHour)")))
        #expect(both.windows.map(\.minutes) == [300])
        #expect(abs(both.windows[0].used - 8.16882) < 0.0001)
        #expect(parse(quota(third)) == nil)
    }

    @Test func aFractionOutsideZeroToOneIsClamped() throws {
        let spent = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":-0.5}"#)))
        #expect(spent.windows[0].used == 100)
        let over = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":1.5}"#)))
        #expect(over.windows[0].used == 0)
        let none = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":0}"#)))
        #expect(none.windows[0].used == 100)
        let full = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":1}"#)))
        #expect(full.windows[0].used == 0)
    }

    // MARK: A bucket without a usable fraction

    @Test(arguments: [
        #""gemini-5h":{"reset_in_seconds":60}"#,
        #""gemini-5h":{"remaining_fraction":null}"#,
        #""gemini-5h":{"remaining_fraction":"0.5"}"#,
        #""gemini-5h":{"remaining_fraction":"NaN"}"#,
        #""gemini-5h":{"remaining_fraction":true}"#,
        #""gemini-5h":{"remaining_fraction":false}"#,
        #""gemini-5h":{"remaining_fraction":[0.5]}"#,
        #""gemini-5h":"0.5""#,
        #""gemini-5h":null"#,
    ])
    func aBucketWithoutAFiniteFractionIsSkippedNotCountedAsEmpty(bucket: String) {
        #expect(parse(quota(bucket)) == nil)
    }

    @Test func aBrokenBucketDoesNotHideTheGoodOne() throws {
        let reading = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":true},"#.appending(weekly))))
        #expect(reading.windows.map(\.minutes) == [10_080])
    }

    // MARK: Reset time

    @Test func aResetTimeWithFractionalSecondsParses() throws {
        let reading = try #require(parse(quota(#""gemini-5h":{"remaining_fraction":0.5,"reset_time":"2026-12-18T05:33:57.250Z"}"#)))
        #expect(reading.windows[0].resetsAt == Date(timeIntervalSince1970: 1_797_572_037.25))
    }

    @Test func aBadResetTimeFallsBackToTheSecondsLeft() throws {
        for text in [#""reset_time":"soon""#, #""reset_time":42"#, #""reset_time":null"#, #""reset_time":"""#] {
            let reading = try #require(parse(quota("\"gemini-5h\":{\"remaining_fraction\":0.5,\(text),\"reset_in_seconds\":600}")))
            #expect(reading.windows[0].resetsAt == now.addingTimeInterval(600), "\(text)")
        }
    }

    @Test func aResetTimeWinsOverTheSecondsLeft() throws {
        let reading = try #require(parse(quota(fiveHour)))
        #expect(reading.windows[0].resetsAt == Date(timeIntervalSince1970: 1_797_572_037))
    }

    @Test(arguments: [
        #""reset_in_seconds":-5"#,
        #""reset_in_seconds":"600""#,
        #""reset_in_seconds":true"#,
        #""reset_time":"soon""#,
        #""other":1"#,
    ])
    func noUsableResetLeavesTheWindowWithoutOne(extra: String) throws {
        let reading = try #require(parse(quota("\"gemini-5h\":{\"remaining_fraction\":0.5,\(extra)}")))
        #expect(reading.windows[0].resetsAt == nil)
        #expect(abs(reading.windows[0].used - 50) < 0.0001)
    }

    // MARK: Input that is not a payload

    @Test(arguments: [
        "{}",
        #"{"quota":null}"#,
        #"{"quota":{}}"#,
        #"{"quota":[]}"#,
        #"{"quota":"gemini-5h"}"#,
        "[]",
        #""quota""#,
        "42",
        "null",
        "",
        "not json",
        #"{"quota":{"gemini-5h":{"remaining_fraction":0.5}"#,
    ])
    func inputWithoutBucketsGivesNoReading(json: String) {
        #expect(parse(json) == nil)
    }

    // MARK: Privacy

    @Test func nothingFromThePayloadButTheWindowsIsKept() throws {
        let extra = #"""
        "email":"someone@example.test","plan_tier":"example-plan-tier","session_id":"s-fake-1",
        "transcript_path":"/Users/someone/fake/transcript.jsonl","model":{"id":"Example Model","display_name":"Example"},
        """#
        let reading = try #require(parse(quota("\(fiveHour),\(weekly)", extra: extra)))
        let encoded = try String(decoding: JSONEncoder().encode(reading), as: UTF8.self)
        for secret in ["someone@example.test", "example-plan-tier", "s-fake-1", "transcript", "Example Model", "/work/example"] {
            #expect(!encoded.contains(secret), "\(secret)")
        }
    }

    // MARK: The stored file

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func store(_ reading: UsageReading, as name: String, in dir: URL, mode: Int = 0o600) throws {
        let data = try JSONEncoder().encode(reading)
        #expect(FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: data,
                                               attributes: [.posixPermissions: mode]))
    }

    private func sample() throws -> UsageReading {
        UsageReading(windows: [try #require(LimitWindow(minutes: 300, used: 12, reset: nil))], seenAt: now)
    }

    @Test func readAgyReadsItsOwnFileAndHonoursTheDisabledMarker() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reading = try sample()
        try store(reading, as: "agy.json", in: dir)
        #expect(UsageReading.readAgy(in: dir) == reading)
        let marker = UsageReading.agyDisabled(in: dir)
        #expect(marker.lastPathComponent == "agy-disabled")
        try Data().write(to: marker)
        #expect(UsageReading.readAgy(in: dir) == nil)
        try FileManager.default.removeItem(at: marker)
        #expect(UsageReading.readAgy(in: dir) == reading)
    }

    @Test func agyAndClaudeReadingsAreIndependent() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reading = try sample()
        try store(reading, as: "agy.json", in: dir)
        #expect(UsageReading.readClaude(in: dir) == nil)
        try Data().write(to: UsageReading.claudeDisabled(in: dir))
        #expect(UsageReading.readAgy(in: dir) == reading)
        try store(reading, as: "claude.json", in: dir)
        try Data().write(to: UsageReading.agyDisabled(in: dir))
        #expect(UsageReading.readAgy(in: dir) == nil)
        #expect(UsageReading.readClaude(in: dir) == nil)
        try FileManager.default.removeItem(at: UsageReading.claudeDisabled(in: dir))
        #expect(UsageReading.readClaude(in: dir) == reading)
    }

    @Test func readAgyRefusesAFileOthersCouldHaveWritten() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(UsageReading.readAgy(in: dir) == nil)
        let reading = try sample()
        for mode in [0o644, 0o640, 0o602, 0o666] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("agy.json"))
            try store(reading, as: "agy.json", in: dir, mode: mode)
            #expect(UsageReading.readAgy(in: dir) == nil, "mode \(String(mode, radix: 8))")
        }
    }

    @Test func readAgyRefusesALinkAnOversizedFileAndGarbage() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agy.json")
        let real = dir.appendingPathComponent("real.json")
        try store(try sample(), as: "real.json", in: dir)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        #expect(UsageReading.readAgy(in: dir) == nil)
        try FileManager.default.removeItem(at: file)

        let padded = try JSONEncoder().encode(try sample()) + Data(repeating: 0x20, count: 5000)
        #expect(FileManager.default.createFile(atPath: file.path, contents: padded, attributes: [.posixPermissions: 0o600]))
        #expect(UsageReading.readAgy(in: dir) == nil)
        try FileManager.default.removeItem(at: file)

        #expect(FileManager.default.createFile(atPath: file.path, contents: Data("{\"quota\":1}".utf8),
                                               attributes: [.posixPermissions: 0o600]))
        #expect(UsageReading.readAgy(in: dir) == nil)
    }
}
