import Foundation
import Testing

// Swift Testing starts every test at once, so a clock that runs while a test waits also runs while
// it queues behind the others for the main actor. Under load the queue alone can use the whole
// allowance, and the test fails without anything being wrong. A test waits for the state it needs
// instead, and a run that really hangs is stopped by the run-level guard in `scripts/hang-guard.sh`.
//
// The banned constructs are built from pieces so that this file does not contain them. Each is a
// pattern over the whole file, so a call split over lines or written with spaces is still found.
private enum Banned {
    /// A pattern for the construct, a way to write it, and why it is banned.
    static let constructs: [(pattern: String, sample: String, why: String)] = [
        (#"\.time"# + #"Limit\s*\("#, ".time" + "Limit(.minutes(1))", "a per-test clock that starts when the test is queued"),
        (#"\.run\s*\(\s*"# + "until", ".run(" + "until: date)", "a nested run loop that holds the main actor while it idles"),
        (#"\.wait\s*\(\s*"# + "timeout", ".wait(" + "timeout: .now())", "a blocking wait that gives up on a clock"),
        (#"\.wait\s*\(\s*"# + "until", ".wait(" + "until: date)", "a blocking wait that gives up on a clock"),
        (#"Task\.sleep\s*\(\s*for:\s*\.sec"# + "onds", "Task.sleep(for: .sec" + "onds(1))",
         "a seconds-scale real sleep that keeps running while the test queues, and can fire in product code"),
        (#"(?:while|if|guard)\b[^\n{]*\bDa"# + #"te\s*\(\s*\)\s*[<>]=?"#, "while Da" + "te() < end",
         "a loop or branch that compares the wall clock with a deadline"),
        (#"Task\.sleep\s*\(\s*for:\s*\.milli"# + #"seconds\s*\(\s*[1-9](?:_?[0-9]){3,}\s*\)"#,
         "Task.sleep(for: .milli" + "seconds(5000))", "a seconds-scale sleep written in milliseconds"),
        (#"Task\.sleep\s*\(\s*for:\s*\.micro"# + #"seconds\s*\(\s*[1-9](?:_?[0-9]){6,}\s*\)"#,
         "Task.sleep(for: .micro" + "seconds(5_000_000))", "a seconds-scale sleep written in microseconds"),
        (#"Task\.sleep\s*\(\s*for:\s*\.nano"# + #"seconds\s*\(\s*[1-9](?:_?[0-9]){9,}\s*\)"#,
         "Task.sleep(for: .nano" + "seconds(5_000_000_000))", "a seconds-scale sleep written in nanoseconds"),
        (#"Task\.sleep\s*\(\s*nano"# + #"seconds:[^)\n]*[1-9](?:_?[0-9]){9,}"#,
         "Task.sleep(nano" + "seconds: 2 * 1_000_000_000)", "a seconds-scale sleep written in nanoseconds"),
    ]

    /// `file:line` and the reason, for every banned construct in `source`; the line is where it starts.
    static func violations(in source: String, file: String) -> [String] {
        let whole = NSRange(source.startIndex..., in: source)
        var found: [(line: Int, text: String)] = []
        for construct in constructs {
            guard let regex = try? NSRegularExpression(pattern: construct.pattern) else { continue }
            for match in regex.matches(in: source, range: whole) {
                guard let range = Range(match.range, in: source) else { continue }
                let line = source[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                let text = source[range].split(whereSeparator: \.isWhitespace).joined(separator: " ")
                found.append((line, "\(file):\(line): \(text) is \(construct.why)"))
            }
        }
        return found.sorted { $0.line < $1.line }.map(\.text)
    }

    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    /// Every test source but this one, which has to name the constructs it looks for.
    static let files: [String] = {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".swift") && $0 != URL(fileURLWithPath: #filePath).lastPathComponent }.sorted()
    }()
}

@Suite struct TestWaitRulesTests {
    @Test(arguments: Banned.files)
    func aTestSourceHasNoClockBoundWait(file: String) throws {
        let source = try String(contentsOf: Banned.directory.appendingPathComponent(file), encoding: .utf8)
        let found = Banned.violations(in: source, file: file)
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    // The scan reads the right directory and sees what it is meant to.
    @Test func theScanCoversTheTestSources() {
        #expect(Banned.files.count > 50)
        #expect(Banned.files.contains("MainActorWaiting.swift"))
        #expect(!Banned.files.contains("TestWaitRulesTests.swift"))
    }

    // The 5 ms and 10 ms polling sleeps the helpers use stay allowed: they are not a bound on anything.
    @Test(arguments: [
        "try await Task.sleep(nano" + "seconds: 5_000_000)",
        "try? await Task.sleep(nano" + "seconds: 50_000_000)",
        "try await Task.sleep(for: .milli" + "seconds(5))",
        "try await Task.sleep(for: .milli" + "seconds(999))",
        "try await Task.sleep(for: .milli" + "seconds(10 << min(attempt, 7)))",
        "#expect(started <= Da" + "te())",
    ])
    func shortPollingSleepsAndClockAssertionsAreAllowed(source: String) {
        #expect(Banned.violations(in: source, file: "Sample.swift").isEmpty)
    }

    // The helper this branch removed from the ntfy tests: a loop on the wall clock around a short sleep.
    @Test func theDeadlineLoopHelperThatWasRemovedIsStillFound() {
        let clock = "Da" + "te"
        let removed = """
            private func eventually(_ ceiling: TimeInterval = 20, _ done: () -> Bool) async throws -> Bool {
                let end = \(clock)().addingTimeInterval(ceiling)
                while \(clock)() < end {
                    if done() { return true }
                    try await Task.sleep(for: .milliseconds(20))
                }
                return done()
            }
            """
        let found = Banned.violations(in: removed, file: "Removed.swift")
        #expect(found.count == 1 && found[0].hasPrefix("Removed.swift:3: "), "\(found)")
    }

    /// The same construct, written plainly, split over two lines and with a space before the bracket.
    private static func spellings(of sample: String) -> [String] {
        let open = sample.firstIndex(of: "(")!
        let head = String(sample[..<open]), tail = String(sample[sample.index(after: open)...])
        return [sample, head + "(\n    " + tail, head + " (" + tail]
    }

    @Test(arguments: Banned.constructs.map { $0.sample })
    func eachBannedConstructIsFoundWithItsLineHoweverItIsWritten(sample: String) {
        for spelling in Self.spellings(of: sample) {
            let found = Banned.violations(in: "let a = 1\nlet b = x\(spelling))\nlet c = 3", file: "Sample.swift")
            #expect(found.count == 1 && found[0].hasPrefix("Sample.swift:2: "), "\(spelling.debugDescription): \(found)")
        }
        #expect(Banned.violations(in: "let a = 1\nlet c = 3", file: "Sample.swift").isEmpty)
    }
}

@Suite struct MainActorWaitTests {
    @MainActor @Test func aWaitThatIsCancelledThrowsInsteadOfReturningAsIfTheStateHadCome() async {
        let waiting = Task { @MainActor in try await mainActorWait { false } }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }

    @MainActor @Test func aWaitReturnsOnceTheStateHolds() async throws {
        var polls = 0
        try await mainActorWait { polls += 1; return polls >= 3 }
        #expect(polls == 3)
    }
}
