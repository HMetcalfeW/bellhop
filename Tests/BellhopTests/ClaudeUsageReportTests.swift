import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@Suite struct ClaudeUsageReportTests {
    private let now = Date(timeIntervalSince1970: 1_787_686_200) // 2026-08-25 19:30 UTC

    private func read(_ text: String, now: Date? = nil, overriding fields: [String: Any] = [:]) throws -> UsageReading? {
        let envelope: [String: Any] = [
            "type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "total_cost_usd": 0,
            "duration_api_ms": 0, "duration_ms": 3300, "usage": ["input_tokens": 0, "output_tokens": 0],
            "result": text,
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope.merging(fields) { _, override in override })
        return ClaudeUsageReport.reading(from: data, now: now ?? self.now)
    }

    private func date(_ timestamp: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: timestamp))
    }

    @Test func readsGenericWindowsWithOrWithoutMinutesOnTheClock() throws {
        let observed = try date("2026-08-25T19:30:00Z")
        let reading = try #require(try read("""
            Current session: 8% used · resets Aug 25, 2:29pm (America/Los_Angeles)
            Current week (all models): 85% used · resets Aug 26, 7pm (America/Los_Angeles)
            Current week (Fable): 5% used
            """, now: observed))
        #expect(reading.seenAt == observed)
        #expect(reading.windows.map(\.minutes) == [300, 10_080])
        #expect(reading.windows.map(\.used) == [8, 85])
        let sessionReset = try date("2026-08-25T21:29:00Z")
        let weeklyReset = try date("2026-08-27T02:00:00Z")
        #expect(reading.windows.map(\.resetsAt) == [sessionReset, weeklyReset])
    }

    @Test func readsOneWindowWithNoResetAndDoesNotInventTheOtherWindow() throws {
        let empty = try #require(try read("Current session: 0% used"))
        #expect(empty.windows.map(\.minutes) == [300])
        #expect(empty.windows.map(\.used) == [0])
        #expect(empty.windows.first?.resetsAt == nil)
        let full = try #require(try read("Current week (all models): 100% used"))
        #expect(full.windows.map(\.minutes) == [10_080])
        #expect(full.windows.map(\.used) == [100])
        #expect(full.windows.first?.resetsAt == nil)
    }

    @Test func rollsTheResetIntoTheNextYearInItsOwnTimeZone() throws {
        let observed = try date("2027-01-01T00:30:00Z")
        let reading = try #require(try read("Current session: 24% used · resets Jan 1, 12am (America/New_York)", now: observed))
        let expected = try date("2027-01-01T05:00:00Z")
        #expect(reading.windows.first?.resetsAt == expected)
    }

    @Test(arguments: [
        "As of Aug 25, 10am", "(usage as of 10:05am)", "Showing last-known usage",
        "Usage endpoint is rate-limited", "Usage endpoint returned HTTP 429", "Rate limit exceeded", "Showing cached quota data",
        "Warning: usage is stale", "Showing previous values from the cache",
    ])
    func refusesAStaleUsageNoteAlongsideValidQuotaRows(note: String) throws {
        let quotas = "Current session: 8% used\nCurrent week (all models): 85% used"
        #expect(try read("\(note)\n\(quotas)") == nil)
        #expect(try read("\(quotas)\n\(note)") == nil)
    }

    @Test func readsGenericUsageWithModelNamesAndActivitySummaries() throws {
        let reading = try #require(try read("""
            Current session: 8% used
            Current week (Fable as of August): 5% used
            Current week (Rate-Limited Test): 11% used
            Current week (all models): 85% used
            Cached input tokens: 42
            """))
        #expect(reading.windows.map(\.used) == [8, 85])
    }

    @Test(arguments: [
        "Current session: 101% used",
        "Current session: -1% used",
        "Current session: 8% used · resets Aug 25, 12pm (America/Los_Angeles)",
        "Current session: 8% used · resets Aug 27, 7pm (America/Los_Angeles)",
        "Current session: 8% used · resets Aug 26, 7pm (Unknown/Zone)",
        "Current session: 8% used · resets Aug 25, 13pm (UTC)",
        "Current session: 8% used · resets Aug 25, 7:60pm (UTC)",
        "Current week (all models): 8% used · resets Aug 32, 7pm (UTC)",
        "Current session: 8% used · resets in 2 hours",
        "Current session: 8% used\nCurrent session: 9% used",
        "Current session: 8% used\nCurrent week (all models): missing",
    ])
    func rejectsMalformedStaleOrDuplicateGenericWindows(text: String) throws {
        #expect(try read(text) == nil)
    }

    @Test(arguments: [false, true])
    func refusesAmbiguousOrNonexistentLocalTimes(spring: Bool) throws {
        let observed = try date(spring ? "2026-03-08T06:00:00Z" : "2026-11-01T04:00:00Z")
        let reset = spring ? "Mar 8, 2:30am" : "Nov 1, 1:30am"
        #expect(try read("Current session: 13% used · resets \(reset) (America/New_York)", now: observed) == nil)
    }

    @Test func rejectsFailureAndAnyReportedModelWork() throws {
        let text = "Current session: 30% used"
        for fields: [String: Any] in [
            ["type": "assistant"], ["subtype": "error"], ["is_error": true], ["is_error": 0],
            ["num_turns": 1], ["num_turns": false], ["total_cost_usd": 0.01], ["total_cost_usd": "0"],
            ["duration_api_ms": 1], ["usage": ["input_tokens": 37]], ["usage": ["output_tokens": 4]],
        ] {
            #expect(try read(text, overriding: fields) == nil, "\(fields.keys.sorted())")
        }
    }

    @Test(arguments: [
        "", "Your activity: Writing 72% · Research 28%", "Session token usage: 61% used",
        "Current week (Fable): 9% used", "Prefix Current session: 25% used", "Session: 24% used",
    ])
    func aSuccessWithoutAnExactGenericQuotaIsNotAReading(text: String) throws {
        #expect(try read(text) == nil)
    }

    @Test func rejectsMalformedMissingOrOversizedEnvelope() throws {
        let oversized = try read("Current session: 8% used\n" + String(repeating: "x", count: 65_536))
        #expect(oversized == nil)
        for raw in ["[", "[]", #"{"result":"Current session: 15% used"}"#] {
            #expect(ClaudeUsageReport.reading(from: Data(raw.utf8), now: now) == nil)
        }
    }
}
