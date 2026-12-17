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
    /// The current time of the wall clock or of either system clock, in the forms a test writes it.
    static let clockNow = #"(?:\bDa"# + #"te\s*\(\s*\)|\bDa"# + #"te\s*\.\s*no"# + #"w\b|\b(?:Continuous|Suspending)Cl"# + #"ock\s*(?:\(\s*\))?\s*\.no"# + #"w\b)"#

    /// A pattern for the construct, a way to write it, and why it is banned.
    static let constructs: [(pattern: String, sample: String, why: String)] = [
        (#"\.time"# + #"Limit\s*\("#, ".time" + "Limit(.minutes(1))", "a per-test clock that starts when the test is queued"),
        (#"\.run\s*\(\s*"# + "until", ".run(" + "until: date)", "a nested run loop that holds the main actor while it idles"),
        (#"\.wait\s*\(\s*"# + "timeout", ".wait(" + "timeout: .now())", "a blocking wait that gives up on a clock"),
        (#"\.wait\s*\(\s*"# + "until", ".wait(" + "until: date)", "a blocking wait that gives up on a clock"),
        (#"Task\.sleep\s*\(\s*for:\s*\.sec"# + "onds", "Task.sleep(for: .sec" + "onds(1))",
         "a seconds-scale real sleep that keeps running while the test queues, and can fire in product code"),
        (#"(?:while|if|guard)\b[^\n]*"# + clockNow + #"\s*[<>]=?"#, "while Da" + "te() < end",
         "a loop or branch that compares the wall clock with a deadline"),
        (#"(?:while|if|guard)\b[^\n]*[<>]=?\s*"# + clockNow, "while end > Da" + "te()",
         "a loop or branch that compares a deadline with the wall clock"),
        (#"(?:while|if|guard)\b[^\n]*"# + clockNow + #"\s*[<>]=?"#, "while Continuous" + "Clock().now < end",
         "a loop or branch that compares a clock's current time with a deadline"),
        (#"while\b[^\n]*\.no"# + #"w\b(?:\s*\(\s*\))?\s*[<>]=?"#, "while clock.no" + "w() < end",
         "a loop that compares a clock's current time with a deadline"),
        (#"while\b[^\n]*[<>]=?\s*[\w.]+\.no"# + #"w\b"#, "while end > clock.no" + "w()",
         "a loop that compares a deadline with a clock's current time"),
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
        // One report per line, so a form that two patterns describe is not counted twice.
        var seen = Set<Int>()
        return found.sorted { $0.line < $1.line }.filter { seen.insert($0.line).inserted }.map(\.text)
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

    // A loop on a clock around a short sleep, which gives up when the clock passes a deadline.
    @Test func aDeadlineLoopAroundAShortSleepIsFound() {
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

    // The same loop on the monotonic clock, as a second condition behind a closure, and with the deadline first.
    @Test(arguments: [
        "while !commands.contains(where: { $0.contains(marker) }), Continuous" + "Clock.no" + "w < end {",
        "while !found, Suspending" + "Clock().no" + "w < end {",
        "while Da" + "te.no" + "w < end {",
        "while end > Da" + "te() {",
        "while end > Continuous" + "Clock.no" + "w {",
        "if end <= Da" + "te() { return }",
        "guard Continuous" + "Clock.no" + "w < end else { return }",
        "while clock.no" + "w < end {",
        "while end > clock.no" + "w() {",
    ])
    func aLoopOrBranchOnAClocksCurrentTimeIsFound(line: String) {
        let found = Banned.violations(in: "let end = x\n\(line)\n}", file: "Sample.swift")
        #expect(found.count == 1 && found[0].hasPrefix("Sample.swift:2: "), "\(line): \(found)")
    }

    // Ordinary code around a clock stays allowed: reading it, subtracting it, asserting on it, and loops that
    // do not compare it.
    @Test(arguments: [
        "let start = Continuous" + "Clock.no" + "w",
        "let end = Continuous" + "Clock.no" + "w + .seconds(1)",
        "let elapsed = Continuous" + "Clock.no" + "w - start",
        "#expect(clock.no" + "w >= start)",
        "#expect(Da" + "te() > started)",
        "let stamp = Da" + "te.no" + "w",
        "while queue.count > 0 {",
        "while !done { await Task.yield() }",
        "if retries < limit { retry() }",
        "guard let next = items.first, next.count > 3 else { return }",
        "for await value in stream { total += value }",
    ])
    func ordinaryCodeAroundAClockIsAllowed(source: String) {
        #expect(Banned.violations(in: source, file: "Sample.swift").isEmpty)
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
