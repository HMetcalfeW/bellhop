import Foundation
import Testing

// A test that waits for a socket, a child process, a semaphore or the main queue holds a thread of
// Swift's cooperative pool for the whole wait. Several of them at once on a runner with few cores leave
// the pool that Swift Testing itself runs on with no free thread, and the whole run goes silent.
// `scripts/test.sh` therefore runs the suites that block in a second `swift test` process, one test at
// a time, and reads their names from `scripts/blocking-test-suites.txt`.
//
// This file keeps that list true: a test source that contains a blocking call must have every suite it
// holds in the list, and every name in the list must be a suite that exists. The scan is per file, not
// per suite, because a helper type in the file that holds the blocking call can serve any suite in it.
// A suite declared inside another type is listed by its outermost type: the filter that runs the list is
// not known to match a nested suite by its own name.
// A false positive is resolved by listing the suite, never by weakening a pattern.
//
// Out of scope: blocking that is reached only through product code (a test that calls a function in
// Sources/ that itself waits), and blocking in a helper defined in another test file. Neither is
// visible in the file of the suite that triggers it.
//
// The constructs are built from pieces so that this file does not contain them, and the scan skips
// this file as well. A blocking call inside `Task.detached` or a dispatch closure is found like any
// other: the scan is over the whole file, not over the cooperative context.
private enum Blocking {
    /// A pattern for the construct, a statement that holds it, and why it blocks.
    static let constructs: [(pattern: String, sample: String, why: String)] = [
        (#"\bDispatchSema"# + #"phore\b"#, "let gate = DispatchSema" + "phore(value: 0)", "a semaphore wait parks the thread"),
        (#"\bDispatchGr"# + #"oup\b"#, "let group = DispatchGr" + "oup()", "a group wait parks the thread"),
        (#"\bNSCondi"# + #"tion"#, "let lock = NSCondi" + "tion()", "a condition wait parks the thread"),
        // An awaited wait suspends instead of parking, so `await gate.wait()` is not a thread block.
        (#"(?<!\bawait\s{1,4}[\w.\[\]()]{0,80})\.\s*wai"# + #"t\s*\(\s*\)"#, "gate.wai" + "t()", "a wait parks the thread"),
        (#"\.\s*waitUnti"# + #"lExit\s*\("#, "child.waitUnti" + "lExit()", "waiting for a child process parks the thread"),
        (#"\bwait"# + #"pid\s*\("#, "wait" + "pid(pid, &status, 0)", "waiting for a child process parks the thread"),
        // The arguments are matched without crossing the call's own parenthesis, so that a message after a
        // `poll(..., 0)` in an `#expect` is not mistaken for its timeout.
        (#"(?<![\w.])po"# + #"ll\s*\((?:[^()\n]|\([^()\n]*\))*,(?!\s*0\s*\))(?:[^(),\n]|\([^()\n]*\))*\)"#,
         "let ready = po" + "ll(&pfd, 1, -1)", "a poll that can wait parks the thread"),
        (#"(?<![\w.])po"# + #"ll\s*\((?:[^()\n]|\([^()\n]*\))*,(?!\s*0\s*\))(?:[^(),\n]|\([^()\n]*\))*\)"#,
         "let ready = po" + "ll(&pfd, 1, 50)", "a poll that can wait parks the thread"),
        (#"(?<![\w.])po"# + #"ll\s*\((?:[^()\n]|\([^()\n]*\))*,(?!\s*0\s*\))(?:[^(),\n]|\([^()\n]*\))*\)"#,
         "let ready = po" + "ll(&fds, nfds_t(fds.count), timeoutMilliseconds)", "a poll that can wait parks the thread"),
        (#"(?<![\w.])(?:Darwin\s*\.\s*)?acc"# + #"ept\s*\("#, "let fd = acc" + "ept(listener, nil, nil)", "accepting a connection parks the thread"),
        (#"(?<![\w.])(?:Darwin\s*\.\s*)?acc"# + #"ept\s*\("#, "let fd = Darwin.acc" + "ept(listener, nil, nil)", "accepting a connection parks the thread"),
        (#"\bDispatchQu"# + #"eue\s*\.\s*(?:main|global\s*\([^)]*\))\s*\.\s*sync\b"#, "DispatchQu" + "eue.main.sync { done() }",
         "a synchronous hop parks the thread until the queue runs"),
        (#"\bDispatchQu"# + #"eue\s*\.\s*(?:main|global\s*\([^)]*\))\s*\.\s*sync\b"#, "DispatchQu" + "eue.global().sync { done() }",
         "a synchronous hop parks the thread until the queue runs"),
        (#"[Qq]ue"# + #"ue\s*\.\s*sync\s*[({]"#, "server.que" + "ue.sync {}", "a synchronous hop parks the thread until the queue runs"),
        // A synchronous hop on any queue: a stored queue, a queue built in place or a trailing closure.
        // An awaited call is not one, and a method that happens to be called `sync` on a fake takes its
        // arguments before the closure (`.sync(agent) { ... }`), which none of these match. A call on a
        // variable called `queue` is the entry above, so that it is reported once, at the variable.
        (#"(?<!\bawait\s{1,4}[\w.\[\]()]{0,80})(?<![Qq]ueue\s{0,80})\.\s*syn"# + #"c\s*\{"#, "let value = lock.syn" + "c { counter }",
         "a synchronous hop parks the thread until the queue runs"),
        (#"\.\s*syn"# + #"c\s*\(\s*(?:flags|execute|group)\s*:"#, "serial.syn" + "c(flags: .barrier) { counter += 1 }",
         "a synchronous hop parks the thread until the queue runs"),
        (#"\bDispatchQu"# + #"eue\s*\((?:[^()\n]|\([^()\n]*\))*\)\s*\.\s*syn"# + #"c\b"#, "DispatchQu" + "eue(label: \"x\").syn" + "c(execute: work)",
         "a synchronous hop parks the thread until the queue runs"),
        (#"\.\s*asyncAndWai"# + #"t\s*[({]"#, "queue.asyncAndWai" + "t { work() }", "a synchronous hop parks the thread until the queue runs"),
        (#"\bThread\s*\.\s*sle"# + #"ep\b"#, "Thread.sle" + "ep(forTimeInterval: 0.01)", "a thread sleep parks the thread"),
        (#"\bus"# + #"leep\s*\("#, "us" + "leep(1_000)", "a thread sleep parks the thread"),
        (#"\.\s*readTo"# + #"End\s*\("#, "let text = try handle.readTo" + "End()", "reading to the end of a pipe parks the thread until it closes"),
        (#"\.\s*readDataTo"# + #"EndOfFile\s*\("#, "let data = handle.readDataTo" + "EndOfFile()", "reading to the end of a pipe parks the thread until it closes"),
        (#"\.\s*read\s*\(\s*upToCoun"# + #"t\b"#, "let data = try handle.read(upToCoun" + "t: 4096)", "reading a pipe parks the thread until data comes"),
        (#"\.\s*readData\s*\(\s*ofLengt"# + #"h\b"#, "let data = handle.readData(ofLengt" + "h: 4096)", "reading a pipe parks the thread until data comes"),
        (#"\bDarwin\s*\.\s*rea"# + #"d\s*\("#, "let n = Darwin.rea" + "d(fd, &buf, buf.count)", "reading a descriptor parks the thread until data comes"),
        // A bare `read` is a descriptor and a buffer pointer. A method (`reader.read(from:)`), a declaration and a
        // `read(s)` of a helper take other arguments, so they stay allowed.
        (#"(?<![\w.])(?<!\bfunc\s{1,4})rea"# + #"d\s*\(\s*[\w.]+\s*,\s*&"#, "let n = rea" + "d(fd, &buf, buf.count)",
         "reading a descriptor parks the thread until data comes"),
        // A bare or `Darwin.` `connect` is the socket call, with a descriptor first. A helper that takes `to:` is not.
        (#"(?<![\w.])(?<!\bfunc\s{1,4})(?:Darwin\s*\.\s*)?connec"# + #"t\s*\(\s*[\w.]+\s*,"#, "let rc = connec" + "t(fd, pointer, length)",
         "connecting a socket can park the thread until the peer answers"),
        (#"(?<![\w.])(?<!\bfunc\s{1,4})(?:Darwin\s*\.\s*)?connec"# + #"t\s*\(\s*[\w.]+\s*,"#, "let rc = Darwin.connec" + "t(fd, $0, socklen_t(size))",
         "connecting a socket can park the thread until the peer answers"),
        (#"(?<![\w.])(?:Darwin\s*\.\s*)?rec"# + #"v\s*\("#, "let n = rec" + "v(fd, &byte, 1, 0)", "receiving from a socket parks the thread until data comes"),
        (#"(?<![\w.])(?:Darwin\s*\.\s*)?rec"# + #"v\s*\("#, "let n = Darwin.rec" + "v(fd, &byte, 1, 0)", "receiving from a socket parks the thread until data comes"),
        // A `func sleep` declaration, an awaited `sleep` of a fake clock and a mention in a comment are not a thread sleep.
        (#"(?<![\w.`])(?<!\bawait\s{1,4})(?<!\bfunc\s{1,4})sle"# + #"ep\s*\("#, "sle" + "ep(1)", "a thread sleep parks the thread"),
        (#"\.\s*availableD"# + #"ata\b"#, "let data = handle.availableD" + "ata", "reading a pipe parks the thread until data comes"),
    ]

    /// Every blocking call in `source` as its line and text; one entry per line.
    static func calls(in source: String) -> [(line: Int, text: String)] {
        let whole = NSRange(source.startIndex..., in: source)
        var found: [(line: Int, text: String)] = []
        for construct in constructs {
            guard let regex = try? NSRegularExpression(pattern: construct.pattern) else { continue }
            for match in regex.matches(in: source, range: whole) {
                guard let range = Range(match.range, in: source) else { continue }
                let line = source[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                found.append((line, source[range].split(whereSeparator: \.isWhitespace).joined(separator: " ")))
            }
        }
        var seen = Set<Int>()
        return found.sorted { $0.line < $1.line }.filter { seen.insert($0.line).inserted }
    }

    private static let declaration = try! NSRegularExpression(pattern:
        #"^(\s*)(?:@\w+(?:\([^\n]*?\))?\s+)*(?:(?:final|private|fileprivate|internal|public|open|indirect)\s+)*"#
        + #"(?:struct|class|enum|actor|extension)\s+(\w+)"#)
    private static let testAttribute = try! NSRegularExpression(pattern: #"(?:^|\s)@Test\b"#)
    private static let keywordNames: Set<String> = ["func", "var", "let", "init"]

    private static func indent(of line: String) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }

    private static func declared(_ line: String) -> (indent: Int, name: String)? {
        let whole = NSRange(line.startIndex..., in: line)
        guard let match = declaration.firstMatch(in: line, range: whole),
              let name = Range(match.range(at: 2), in: line).map({ String(line[$0]) }),
              !keywordNames.contains(name) else { return nil }
        return (indent(of: line), name)
    }

    /// The types that enclose line `index`, innermost first.
    private static func enclosing(_ index: Int, lines: [String], code: [Int]) -> [String] {
        var threshold = indent(of: lines[index])
        var chain: [String] = []
        for earlier in code.reversed() where earlier < index && indent(of: lines[earlier]) < threshold {
            if let type = declared(lines[earlier]) { chain.append(type.name) }
            threshold = indent(of: lines[earlier])
        }
        return chain
    }

    /// The suites in `source`: types marked `@Suite`, and the type, or extended type, that holds each
    /// `@Test` (an implicit suite). `strays` are the lines of tests that sit outside every type. `nested`
    /// maps each type declared inside another, and not also declared at the top level of the file, to the
    /// outermost type around it.
    static func suites(in source: String) -> (names: Set<String>, strays: [Int], nested: [String: String]) {
        let lines = source.components(separatedBy: "\n")
        var names = Set<String>()
        var strays: [Int] = []
        var nested: [String: String] = [:]
        var topLevel = Set<String>()
        let code = lines.indices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty
            && !lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        for index in code {
            if let type = declared(lines[index]) {
                if let outermost = enclosing(index, lines: lines, code: code).last {
                    nested[type.name] = outermost
                } else {
                    topLevel.insert(type.name)
                }
                var attribute = index
                while true {
                    if lines[attribute].contains("@Suite") { names.insert(type.name); break }
                    attribute -= 1
                    guard attribute >= 0, lines[attribute].trimmingCharacters(in: .whitespaces).hasPrefix("@"),
                          declared(lines[attribute]) == nil else { break }
                }
            }
            let text = lines[index]
            guard testAttribute.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { continue }
            if let holder = enclosing(index, lines: lines, code: code).first { names.insert(holder) } else { strays.append(index + 1) }
        }
        return (names, strays, nested.filter { !topLevel.contains($0.key) })
    }

    /// The names a list has to hold for the suites in `source`: a nested suite is run through its outermost type.
    static func listable(in source: String) -> Set<String> {
        let held = suites(in: source)
        return Set(held.names.map { held.nested[$0] ?? $0 })
    }

    /// One report per suite of a file that blocks and is not listed, and one per test outside any type.
    static func problems(in source: String, file: String, listed: Set<String>) -> [String] {
        guard let first = calls(in: source).first else { return [] }
        let held = suites(in: source)
        let cause = "the file blocks a thread at line \(first.line) (\(first.text))"
        return listable(in: source).subtracting(listed).sorted().map {
            "\(file): suite \($0) is not in scripts/blocking-test-suites.txt, but \(cause)"
        } + held.strays.map {
            "\(file):\($0): a test outside any type cannot be listed, but \(cause); put it in a suite and list the suite"
        }
    }

    /// The suite names in the text of `scripts/blocking-test-suites.txt`: one per line, `#` starts a comment.
    static func names(inList text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { ($0.components(separatedBy: "#").first ?? "").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let list = directory.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/blocking-test-suites.txt")

    /// Every test source but this one, which has to name the constructs it looks for.
    static let files: [String] = {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".swift") && $0 != URL(fileURLWithPath: #filePath).lastPathComponent }.sorted()
    }()

    static func source(of file: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
    }

    static func listedNames() throws -> [String] {
        names(inList: try String(contentsOf: list, encoding: .utf8))
    }

    /// The suites of every test source, by name.
    static func existingSuites() throws -> Set<String> {
        try files.reduce(into: Set<String>()) { $0.formUnion(suites(in: try source(of: $1)).names) }
    }

    /// The listed names that are not a suite of any source in `sources` (file name to text), and those
    /// that are a suite only of files with no blocking call, so a file that stops blocking has to leave the list.
    static func staleNames(listed: [String], sources: [String: String]) -> (absent: [String], notBlocking: [String]) {
        var existing = Set<String>()
        var blocking = Set<String>()
        for source in sources.values {
            let held = suites(in: source).names.union(listable(in: source))
            existing.formUnion(held)
            if !calls(in: source).isEmpty { blocking.formUnion(held) }
        }
        return (listed.filter { !existing.contains($0) }, listed.filter { existing.contains($0) && !blocking.contains($0) })
    }

    /// The listed names that are nested in another type in `sources` and declared at the top level of none:
    /// the scripts/test.sh filter is not known to match a nested suite by its own name, so the outermost type is listed.
    static func nestedNames(listed: [String], sources: [String: String]) -> [String: String] {
        var nested: [String: String] = [:]
        var topLevel = Set<String>()
        for source in sources.values {
            let held = suites(in: source)
            nested.merge(held.nested) { first, _ in first }
            topLevel.formUnion(held.names.subtracting(held.nested.keys))
        }
        return listed.reduce(into: [String: String]()) { found, name in
            if let outermost = nested[name], !topLevel.contains(name) { found[name] = outermost }
        }
    }

    static func allSources() throws -> [String: String] {
        try files.reduce(into: [String: String]()) { $0[$1] = try source(of: $1) }
    }
}

@Suite struct BlockingTestRulesTests {
    @Test(arguments: Blocking.files)
    func aTestSourceThatBlocksListsEverySuiteItHolds(file: String) throws {
        let listed = Set(try Blocking.listedNames())
        let found = Blocking.problems(in: try Blocking.source(of: file), file: file, listed: listed)
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    @Test func everyListedNameIsASuiteInTheTestSources() throws {
        let stale = Blocking.staleNames(listed: try Blocking.listedNames(), sources: try Blocking.allSources())
        #expect(stale.absent.isEmpty, "not a suite in Tests/BellhopTests: \(stale.absent.joined(separator: ", "))")
    }

    @Test func everyListedSuiteIsInATestSourceThatStillBlocks() throws {
        let stale = Blocking.staleNames(listed: try Blocking.listedNames(), sources: try Blocking.allSources())
        #expect(stale.notBlocking.isEmpty,
                "in a file with no blocking call, so take it out of scripts/blocking-test-suites.txt: \(stale.notBlocking.joined(separator: ", "))")
    }

    @Test func noListedSuiteIsNested() throws {
        let nested = Blocking.nestedNames(listed: try Blocking.listedNames(), sources: try Blocking.allSources())
        #expect(nested.isEmpty, "\(nested.sorted { $0.key < $1.key }.map { "\($0.key) is nested in \($0.value): list \($0.value) instead" }.joined(separator: "; "))")
    }

    @Test func theListHoldsPlainUniqueSuiteNames() throws {
        let names = try Blocking.listedNames()
        #expect(!names.isEmpty)
        #expect(names.allSatisfy { $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil },
                "\(names.filter { $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) == nil })")
        let repeated = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
        #expect(repeated.isEmpty, "listed more than once: \(repeated.joined(separator: ", "))")
    }

    // The scan reads the right directory and finds what it is meant to find.
    @Test func theScanCoversTheTestSourcesAndFlagsTheKnownBlockingOnes() throws {
        #expect(Blocking.files.count > 50)
        #expect(Blocking.files.contains("MainActorWaiting.swift"))
        #expect(!Blocking.files.contains("BlockingTestRulesTests.swift"))
        let flagged = try Blocking.files.filter { !Blocking.calls(in: try Blocking.source(of: $0)).isEmpty }
        for known in ["DecisionServerTests.swift", "EventServerTests.swift", "ExternalNotifyCLITests.swift", "UnixSocketAddressTests.swift"] {
            #expect(flagged.contains(known), "\(known) blocks and was not flagged")
        }
        #expect(!flagged.contains("TestWaitRulesTests.swift"))
        #expect(try Blocking.listedNames().contains("DecisionServerTests"))
    }

    @Test(arguments: Blocking.constructs.map { $0.sample })
    func eachBlockingConstructIsFoundWithItsLine(sample: String) {
        let found = Blocking.calls(in: "let a = 1\n    \(sample)\nlet c = 3")
        #expect(found.count == 1 && found[0].line == 2, "\(sample): \(found)")
        #expect(Blocking.calls(in: "let a = 1\nlet c = 3").isEmpty)
    }

    @Test func aCallSplitOverLinesIsFoundAtTheDot() {
        #expect(Blocking.calls(in: "let a = 1\ngate\n    .wai" + "t()\n").map(\.line) == [3])
        #expect(Blocking.calls(in: "let a = 1\nserver.que" + "ue\n    .sync {\n}").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nchild . waitUnti" + "lExit ()").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nDispatchQu" + "eue.global(qos: .utility).sync {}").map(\.line) == [2])
    }

    // Written out here as well as in the table, so that dropping a pattern from the table fails a test.
    @Test func aBareReadOfADescriptorAndASocketConnectAreFound() {
        #expect(Blocking.calls(in: "let a = 1\nlet n = rea\("d")(fd, &buf, buf.count)").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nif hungUp { #expect(rea\("d")(silent, &byte, 1) == 0) }").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nlet rc = connec\("t")(fd, pointer, length)").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nlet rc = Darwin.connec\("t")(fd, $0, size)").map(\.line) == [2])
        #expect(Blocking.calls(in: "let a = 1\nlet client = try #require(connec\("t")(to: path))").isEmpty)
        #expect(Blocking.calls(in: "let a = 1\nlet row = try rea\("d")(s, now: at(600))").isEmpty)
    }

    // Waiting that suspends, polling that cannot park, and names that only look alike stay allowed.
    @Test(arguments: [
        "await timer.wai" + "t()",
        "try await gates[index].wai" + "t()",
        "if gates.indices.contains(index), let gate = gates[index] { await gate.wai" + "t() }",
        "let name = \"waitUnti" + "lExit\"",
        "#expect(!text.contains(\"waitUnti" + "lExit\"))",
        "#expect(po" + "ll(&pending, 1, 0) == 0)",
        "let hungUp = po" + "ll(&pending, 1, 0) == 1",
        "#expect(po" + "ll(&pending, 1, 0) == 0, \"nothing closes the client before the deadline\")",
        "#expect(check(line) == .acc" + "ept(rid: id, decision: .allow))",
        "#expect(SmartText.acc" + "ept(reply, for: .title) == nil)",
        "func acceptsTheRequest() {}",
        "try await Task.sleep(for: .milliseconds(5))",
        "await store.syn" + "c { value }",
        "try await store.syn" + "c()",
        "queue.async { done() }",
        "DispatchQueue(label: \"x\").async { done() }",
        "let data = try handle.read(upTo: marker)",
        "let data = reader.rea" + "d(from: stream)",
        "try store.rea" + "d(key)",
        "let count = rec" + "vCount + 1",
        "let n = Darwin.readd" + "ir(handle)",
        "func rea" + "d(fd: Int32, into buffer: inout [UInt8]) {}",
        "func rea" + "d(_ fd: Int32, _ buffer: UnsafeMutableRawPointer) {}",
        "let row = try rea" + "d(s, now: at(600))",
        "#expect(try rea" + "d(s).state == .ready)",
        "let n = stream.rea" + "d(fd, &buf, 1)",
        "let client = try #require(connec" + "t(to: path))",
        "let client = try #require(connec" + "t(to: path, timeout: 1))",
        "func connec" + "t(to path: String) -> Int32? { nil }",
        "func connec" + "t(_ fd: Int32, _ address: Address) {}",
        "try await session.connec" + "t(fd, address)",
        "let reconnected = reconnec" + "t(fd, address)",
        "let disconnected = disconnec" + "t(fd, address)",
        "func sle" + "ep(_ seconds: TimeInterval) async throws {}",
        "try await sle" + "ep(pause)",
        "/// calling `sle" + "ep(pause)` between reads",
        "let asleep = false",

        "DispatchQueue.global().async { done() }",
        "hooks(runs, hooks: true).sync(.agy) { result = $0 }",
        "let handle = FileHandle(forReadingAtPath: path)",
        "try handle.write(contentsOf: data)",
        "let wait" + "pidName = 3",
    ])
    func waitingThatDoesNotParkAThreadIsAllowed(source: String) {
        #expect(Blocking.calls(in: source).isEmpty, "\(source): \(Blocking.calls(in: source))")
    }

    // MARK: suites

    private static let sample = """
        @Suite struct Alpha {
            @Test func a() {}
        }
        @MainActor @Suite(.serialized, .tags(.slow)) struct Beta {
            @Test func b() {}
        }
        struct Gamma {
            @Test func c() {}
        }
        @Suite
        final class Delta {}
        extension Alpha {
            @MainActor @Test func d() {}
        }
        @Suite struct Outer {
            struct Helper {
                func help() {}
            }
            @Suite struct Inner {
                @Test(arguments: [1, 2]) func e(_ n: Int) {
                    let nested = { (x: Int) in x }
                    _ = nested(n)
                }
            }
        }
        struct NoTests {
            func helper() {}
        }
        """

    @Test func explicitImplicitAndExtendedSuitesAreAllFound() {
        let held = Blocking.suites(in: Self.sample)
        #expect(held.names == ["Alpha", "Beta", "Gamma", "Delta", "Outer", "Inner"], "\(held.names.sorted())")
        #expect(held.strays.isEmpty)
        #expect(!held.names.contains("NoTests") && !held.names.contains("Helper"))
    }

    @Test func aTypeInsideAnotherIsNestedAndNamesItsOutermostType() {
        let held = Blocking.suites(in: Self.sample)
        #expect(held.nested == ["Helper": "Outer", "Inner": "Outer"], "\(held.nested)")
        #expect(Blocking.listable(in: Self.sample) == ["Alpha", "Beta", "Gamma", "Delta", "Outer"])
        let deeper = "struct Top {\n    struct Middle {\n        @Test func t() {}\n    }\n}\n"
        #expect(Blocking.suites(in: deeper).nested == ["Middle": "Top"])
        #expect(Blocking.listable(in: deeper) == ["Top"])
    }

    @Test func aTypeAlsoDeclaredAtTheTopLevelOfTheFileIsNotNested() {
        let source = "@Suite struct Shared {\n    @Test func a() {}\n}\nstruct Holder {\n    struct Shared {}\n}\n"
        #expect(Blocking.suites(in: source).nested.isEmpty)
    }

    @Test func aTestOutsideEveryTypeIsAStray() {
        let held = Blocking.suites(in: "import Testing\n\n@Test func loose() {}\n\n@Suite struct Tidy {\n    @Test func t() {}\n}\n")
        #expect(held.names == ["Tidy"])
        #expect(held.strays == [3])
    }

    @Test func aCommentedTestIsNotATest() {
        #expect(Blocking.suites(in: "struct Quiet {\n    // @Test func gone() {}\n    func real() {}\n}\n").names.isEmpty)
    }

    // MARK: the rule on samples

    private static let blockingSuite = """
        @Suite struct Waits {
            @Test func waits() {
                let gate = DispatchSema\("phore")(value: 0)
                gate.wai\("t()")
            }
        }
        struct Quiet {
            @Test func quiet() {}
        }
        """

    @Test func everySuiteOfABlockingFileMustBeListed() {
        let found = Blocking.problems(in: Self.blockingSuite, file: "Sample.swift", listed: [])
        #expect(found.count == 2, "\(found)")
        #expect(found.contains { $0.hasPrefix("Sample.swift: suite Quiet is not in scripts/blocking-test-suites.txt") })
        #expect(found.contains { $0.hasPrefix("Sample.swift: suite Waits is not in scripts/blocking-test-suites.txt") })
        #expect(found.allSatisfy { $0.contains("at line 3 (") })
    }

    @Test func aSuiteThatSharesAFileWithABlockingOneIsNamedEvenWhenItDoesNotBlock() {
        let found = Blocking.problems(in: Self.blockingSuite, file: "Sample.swift", listed: ["Waits"])
        #expect(found.count == 1 && found[0].contains("suite Quiet "), "\(found)")
    }

    private static let nestedBlocking = """
        struct Outer {
            @Suite struct Inner {
                @Test func waits() { usle\("ep")(10) }
            }
        }
        """

    @Test func aNestedSuiteOfABlockingFileIsListedThroughItsOutermostType() {
        #expect(Blocking.problems(in: Self.nestedBlocking, file: "Sample.swift", listed: ["Outer"]).isEmpty)
        let found = Blocking.problems(in: Self.nestedBlocking, file: "Sample.swift", listed: ["Inner"])
        #expect(found.count == 1 && found[0].hasPrefix("Sample.swift: suite Outer is not in scripts/blocking-test-suites.txt"), "\(found)")
    }

    @Test func aFileWithEverySuiteListedHasNoProblem() {
        #expect(Blocking.problems(in: Self.blockingSuite, file: "Sample.swift", listed: ["Waits", "Quiet", "Extra"]).isEmpty)
    }

    @Test func aFileWithNoBlockingCallNeedsNoListing() {
        #expect(Blocking.problems(in: "@Suite struct Calm {\n    @Test func calm() {}\n}\n", file: "Sample.swift", listed: []).isEmpty)
    }

    @Test func aBlockingFileWithNoSuiteIsAHelperAndNeedsNoListing() {
        #expect(Blocking.problems(in: "final class Helper {\n    let gate = DispatchSema\("phore")(value: 0)\n}\n",
                                  file: "Helper.swift", listed: []).isEmpty)
    }

    @Test func aTestOutsideEveryTypeInABlockingFileIsReported() {
        let source = "@Test func loose() {\n    usle\("ep")(10)\n}\n"
        let found = Blocking.problems(in: source, file: "Sample.swift", listed: ["Anything"])
        #expect(found.count == 1 && found[0].hasPrefix("Sample.swift:1: a test outside any type"), "\(found)")
    }

    @Test func aBlockingCallInsideADetachedTaskIsStillFound() {
        let source = "@Suite struct Hook {\n    @Test func run() {\n        Task.detached {\n            _ = try? pipe.readTo\("End()")\n        }\n    }\n}\n"
        let found = Blocking.problems(in: source, file: "Sample.swift", listed: [])
        #expect(found.count == 1 && found[0].contains("suite Hook") && found[0].contains("at line 4"), "\(found)")
    }

    // MARK: the list

    @Test func theListIgnoresCommentsAndBlankLines() {
        let text = "# heading\n\nAlpha\n  Beta  # trailing\n   \n#Gamma\nDelta\n"
        #expect(Blocking.names(inList: text) == ["Alpha", "Beta", "Delta"])
    }

    @Test func aListedNameThatIsNotASuiteIsFound() throws {
        let existing = try Blocking.existingSuites()
        #expect(existing.contains("DecisionServerTests"))
        #expect(!existing.contains("NoSuchSuiteTests"))
    }

    private static let listedSources = [
        "Blocks.swift": "@Suite struct Waits {\n    @Test func w() {\n        usle\("ep")(10)\n    }\n}\n@Suite struct Sibling {\n    @Test func s() {}\n}\n",
        "Calm.swift": "@Suite struct Quiet {\n    @Test func q() {}\n}\n",
    ]

    @Test func aListedNameInAFileThatBlocksIsNotStale() {
        let stale = Blocking.staleNames(listed: ["Waits", "Sibling"], sources: Self.listedSources)
        #expect(stale.absent.isEmpty && stale.notBlocking.isEmpty, "\(stale)")
    }

    @Test func aListedNameThatIsNotASuiteIsAbsent() {
        let stale = Blocking.staleNames(listed: ["Waits", "NoSuchSuiteTests"], sources: Self.listedSources)
        #expect(stale.absent == ["NoSuchSuiteTests"] && stale.notBlocking.isEmpty, "\(stale)")
    }

    @Test func aListedSuiteOfAFileThatDoesNotBlockIsStale() {
        let stale = Blocking.staleNames(listed: ["Waits", "Quiet"], sources: Self.listedSources)
        #expect(stale.notBlocking == ["Quiet"] && stale.absent.isEmpty, "\(stale)")
    }

    @Test func aListedNestedSuiteIsRejectedWithItsOutermostType() {
        let sources = ["Nested.swift": Self.nestedBlocking]
        #expect(Blocking.nestedNames(listed: ["Inner"], sources: sources) == ["Inner": "Outer"])
    }

    @Test func aListedOutermostTypeOrATopLevelSuiteIsNotNested() {
        let sources = ["Nested.swift": Self.nestedBlocking, "Blocks.swift": Self.listedSources["Blocks.swift"] ?? ""]
        #expect(Blocking.nestedNames(listed: ["Outer", "Waits", "Sibling", "NoSuchSuiteTests"], sources: sources).isEmpty)
        let stale = Blocking.staleNames(listed: ["Outer"], sources: sources)
        #expect(stale.absent.isEmpty && stale.notBlocking.isEmpty, "\(stale)")
    }

    @Test func aSuiteThatBlocksInAnotherFileKeepsItsListing() {
        let sources = ["A.swift": "@Suite struct Shared {\n    @Test func a() {}\n}\n",
                       "B.swift": "extension Shared {\n    @Test func b() { usle\("ep")(1) }\n}\n"]
        #expect(Blocking.staleNames(listed: ["Shared"], sources: sources).notBlocking.isEmpty)
    }
}
