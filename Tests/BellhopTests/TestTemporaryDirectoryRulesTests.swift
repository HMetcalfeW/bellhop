import Foundation
import Testing

// A test makes its files and fakes under `TestEnv.temporaryDirectory`. Foundation's own temporary
// directory ignores TMPDIR on macOS, and the run-level guard (`scripts/hang-guard.sh`) finds a fake that
// outlives its test by the run's TMPDIR in its arguments, so a fake made anywhere else cannot be found.
//
// The banned constructs are built from pieces so that this file does not contain them.
private enum BannedTemporaryDirectory {
    /// A pattern for the construct, a way to write it, and why it is banned.
    static let constructs: [(pattern: String, sample: String, why: String)] = [
        (#"(?<!TestEnv)\.temporary"# + "Directory", "FileManager.default.temporary" + "Directory",
         "Foundation's temporary directory, which ignores TMPDIR"),
        (#"NSTemporary"# + "Directory", "NSTemporary" + "Directory()", "Foundation's temporary directory, which ignores TMPDIR"),
        (#"environment\[\s*"TM"# + #"PDIR"\s*\]"#, "ProcessInfo.processInfo.environment[\"TM" + "PDIR\"]",
         "a private read of TMPDIR that the shared helper already does"),
    ]

    /// The file that holds the helpers, and the only one whose helper lines are exempt.
    static let helperFile = "Support.swift"

    /// The helpers' own lines; they are the only places that name Foundation's directory.
    static let helperFallback = "return FileManager.default.temporary" + "Directory"
    static let foundationHelper = "static var foundationTemporary" + "Directory: URL { FileManager.default.temporary" + "Directory }"
    static let helperRead = #"guard let value = ProcessInfo.processInfo.environment["TM"# + #"PDIR"], !value.isEmpty else {"#

    /// `file:line` and the reason, for every banned construct in `source`; the line is where it starts.
    static func violations(in source: String, file: String) -> [String] {
        let allowed = file == helperFile ? [helperFallback, helperRead, foundationHelper] : []
        let kept = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { allowed.contains($0.trimmingCharacters(in: .whitespaces)) ? "" : String($0) }
            .joined(separator: "\n")
        let whole = NSRange(kept.startIndex..., in: kept)
        var found: [(line: Int, text: String)] = []
        for construct in constructs {
            guard let regex = try? NSRegularExpression(pattern: construct.pattern) else { continue }
            for match in regex.matches(in: kept, range: whole) {
                guard let range = Range(match.range, in: kept) else { continue }
                let line = kept[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                found.append((line, "\(file):\(line): \(kept[range]) is \(construct.why)"))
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

@Suite struct TestTemporaryDirectoryRulesTests {
    @Test(arguments: BannedTemporaryDirectory.files)
    func aTestSourceMakesItsFilesUnderTheRunsTemporaryDirectory(file: String) throws {
        let source = try String(contentsOf: BannedTemporaryDirectory.directory.appendingPathComponent(file), encoding: .utf8)
        let found = BannedTemporaryDirectory.violations(in: source, file: file)
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    // The scan reads the right directory, and the helper is the one place that names Foundation's directory.
    @Test func theScanCoversTheTestSourcesAndTheHelperPasses() throws {
        #expect(BannedTemporaryDirectory.files.count > 50)
        #expect(BannedTemporaryDirectory.files.contains("Support.swift"))
        let support = try String(contentsOf: BannedTemporaryDirectory.directory.appendingPathComponent("Support.swift"), encoding: .utf8)
        #expect(support.contains(BannedTemporaryDirectory.helperFallback))
        #expect(support.contains(BannedTemporaryDirectory.helperRead))
        #expect(support.contains(BannedTemporaryDirectory.foundationHelper))
        #expect(BannedTemporaryDirectory.violations(in: support, file: BannedTemporaryDirectory.helperFile).isEmpty)
    }

    @Test(arguments: BannedTemporaryDirectory.constructs.map { $0.sample })
    func eachBannedConstructIsFoundWithItsLine(sample: String) {
        let found = BannedTemporaryDirectory.violations(in: "let a = 1\nlet b = \(sample)\nlet c = 3", file: "Sample.swift")
        #expect(found.count == 1 && found[0].hasPrefix("Sample.swift:2: "), "\(sample): \(found)")
        #expect(BannedTemporaryDirectory.violations(in: "let a = 1\nlet c = 3", file: "Sample.swift").isEmpty)
    }

    @Test func theHelperIsAllowedAndOtherUsesOfItAre() {
        #expect(BannedTemporaryDirectory.violations(in: "let root = TestEnv.temporary" + "Directory", file: "Sample.swift").isEmpty)
        let other = "let root = x ?? FileManager.default.temporary" + "Directory"
        #expect(BannedTemporaryDirectory.violations(in: other, file: "Sample.swift").count == 1)
    }

    // The helper's lines are exempt in the file that holds the helper and nowhere else.
    @Test(arguments: [BannedTemporaryDirectory.helperFallback, BannedTemporaryDirectory.foundationHelper])
    func theHelpersOwnLinesAreFlaggedInAnyOtherFile(line: String) {
        let source = "func f() -> URL {\n    \(line)\n}"
        #expect(BannedTemporaryDirectory.violations(in: source, file: BannedTemporaryDirectory.helperFile).isEmpty)
        let found = BannedTemporaryDirectory.violations(in: source, file: "Other.swift")
        #expect(found.count == 1 && found[0].hasPrefix("Other.swift:2: "), "\(found)")
    }

    // The helper follows TMPDIR, which Foundation's directory does not.
    @Test func theHelperFollowsTheEnvironmentsTemporaryDirectory() {
        let value = ProcessInfo.processInfo.environment["TM" + "PDIR"] ?? ""
        guard !value.isEmpty else { return }
        #expect(TestEnv.temporaryDirectory.path == URL(fileURLWithPath: value, isDirectory: true).path)
    }
}
