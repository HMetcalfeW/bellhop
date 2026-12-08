import Foundation
import Testing
@testable import Bellhop

// Every `IslandController` a test builds is checked on the test sources for the four seams that
// would otherwise reach this machine: `taskUsage` (a temp root, else `warmUsage` lists the real
// ~/.codex/sessions), `codexHooks` (a fake with its own `hooksURL`, else opening settings reads the
// real ~/.codex/hooks.json), and fakes for `runHooks` and `general` (else settings spawns the hook and
// reads the login item and preferences). The right-click menu still reads `Prefs` and the login-item
// status directly in Sources, so that path is not covered here.

enum RigIsolation {
    /// If a string literal starts at `i`, the index just past it; otherwise nil. Handles escapes and
    /// `"""` blocks, so a paren inside a string does not count.
    private static func stringEnd(_ chars: [Character], at i: Int) -> Int? {
        guard chars[i] == "\"" else { return nil }
        let triple = i + 2 < chars.count && chars[i + 1] == "\"" && chars[i + 2] == "\""
        var j = i + (triple ? 3 : 1)
        while j < chars.count {
            if chars[j] == "\\" { j += 2; continue }
            if triple {
                if chars[j] == "\"", j + 2 < chars.count, chars[j + 1] == "\"", chars[j + 2] == "\"" { return j + 3 }
            } else if chars[j] == "\"" {
                return j + 1
            }
            j += 1
        }
        return chars.count
    }

    /// The index of the `)` that closes the `(` at `open`, or the last index if it never closes.
    private static func closingParen(_ chars: [Character], from open: Int) -> Int {
        var depth = 0, i = open
        while i < chars.count {
            if let end = stringEnd(chars, at: i) { i = end; continue }
            if chars[i] == "(" { depth += 1 }
            if chars[i] == ")" { depth -= 1; if depth == 0 { return i } }
            i += 1
        }
        return chars.count - 1
    }

    /// The text of the argument labelled `label` in `call`, up to the comma or paren that ends it.
    private static func argument(_ label: String, in call: [Character]) -> String? {
        let text = String(call)
        guard let range = text.range(of: label + ":") else { return nil }
        let rest = Array(text[range.upperBound...])
        var depth = 0, i = 0
        while i < rest.count {
            if let end = stringEnd(rest, at: i) { i = end; continue }
            if rest[i] == "(" || rest[i] == "[" || rest[i] == "{" { depth += 1 }
            if rest[i] == ")" || rest[i] == "]" || rest[i] == "}" { depth -= 1; if depth < 0 { break } }
            if rest[i] == ",", depth == 0 { break }
            i += 1
        }
        return String(rest[..<min(i, rest.count)]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What each `IslandController(` or `IslandController.init(` call in `text` lacks, as "line N: missing X".
    /// The closing paren is found with string literals skipped; the start of a call is found by text,
    /// so a string that merely contains the call is still read as one. The `runHooks =` and `general =`
    /// checks are text-based over the region up to the next construction (or the end of the file).
    /// The rule is deliberately blanket: every rig is held to it, including ones that never open settings.
    static func problems(in text: String) -> [String] {
        let chars = Array(text)
        var starts: [(offset: Int, open: Int, line: Int)] = []
        var line = 1, lineStart = 0
        let needles = [Array("IslandController("), Array("IslandController.init(")]
        for i in chars.indices {
            if chars[i] == "\n" { line += 1; lineStart = i + 1 }
            guard chars[i] == "I", let needle = needles.first(where: { i + $0.count <= chars.count && Array(chars[i..<i + $0.count]) == $0 })
            else { continue }
            let prefix = String(chars[lineStart..<i]).trimmingCharacters(in: .whitespaces)
            if !prefix.hasPrefix("//") { starts.append((i, i + needle.count - 1, line)) }
        }
        var found: [String] = []
        for (n, start) in starts.enumerated() {
            let call = Array(chars[start.offset...closingParen(chars, from: start.open)])
            let rest = String(chars[start.offset..<(n + 1 < starts.count ? starts[n + 1].offset : chars.count)])
            let at = "line \(start.line): "
            if let usage = argument("taskUsage", in: call) {
                if usage.range(of: #"(?<![A-Za-z])TaskUsage\("#, options: .regularExpression) != nil
                    && !usage.contains("codexRoot:") { found.append(at + "taskUsage: has the default Codex root") }
            } else {
                found.append(at + "missing taskUsage:")
            }
            if let hooks = argument("codexHooks", in: call) {
                if hooks.range(of: #"(?<![A-Za-z])CodexHooks\("#, options: .regularExpression) != nil
                    && !hooks.contains("hooksURL:") { found.append(at + "codexHooks: has the default hooks URL") }
            } else {
                found.append(at + "missing codexHooks:")
            }
            if !rest.contains("runHooks =") { found.append(at + "missing runHooks fake") }
            if !rest.contains("general =") { found.append(at + "missing general fake") }
        }
        return found
    }
}

@Suite struct TestRigIsolationTests {
    /// A rig as a test file would write it, split across lines, with each part optional.
    private func rig(taskUsage: Bool = true, codexHooks: Bool = true, runHooks: Bool = true, general: Bool = true) -> String {
        var args = ["store: SessionStore()", "history: HistoryStore(preview: [])"]
        if codexHooks { args.append("codexHooks: fakeCodexHooks()") }
        if taskUsage { args.append("taskUsage: tempTaskUsage()") }
        var lines = ["let c = IslandController(" + args.joined(separator: ",\n    ") + ")"]
        if runHooks { lines.append("c.runHooks = { _, _ in }") }
        if general { lines.append("c.general = fakeGeneralControls()") }
        return lines.joined(separator: "\n")
    }

    @Test func everyControllerTheTestsBuildIsIsolatedFromTheMachine() throws {
        let file = URL(fileURLWithPath: #filePath)
        let files = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != file.lastPathComponent }
        #expect(files.count > 50, "the scan found the test sources")
        var built = 0
        for source in files {
            let text = try String(contentsOf: source, encoding: .utf8)
            built += text.components(separatedBy: "IslandController(").count - 1
            let found = RigIsolation.problems(in: text)
            #expect(found.isEmpty, "\(source.lastPathComponent): \(found.joined(separator: "; "))")
        }
        #expect(built > 20, "the scan saw the controllers")
    }

    @Test func aWellFormedRigPasses() {
        #expect(RigIsolation.problems(in: rig()).isEmpty)
    }

    @Test func aCallWithoutTaskUsageFailsEvenWhenSplitAcrossLines() {
        #expect(RigIsolation.problems(in: rig(taskUsage: false)) == ["line 1: missing taskUsage:"])
    }

    @Test func aCallWithoutFakeCodexHooksFails() {
        #expect(RigIsolation.problems(in: rig(codexHooks: false)) == ["line 1: missing codexHooks:"])
    }

    @Test func aRigThatNeverStubsTheClosuresFails() {
        #expect(RigIsolation.problems(in: rig(runHooks: false, general: false))
                == ["line 1: missing runHooks fake", "line 1: missing general fake"])
    }

    @Test func aDefaultRootTaskUsageFails() {
        let bad = rig(taskUsage: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                              with: "history: HistoryStore(preview: []),\n    taskUsage: TaskUsage()")
        #expect(RigIsolation.problems(in: bad) == ["line 1: taskUsage: has the default Codex root"])
        let named = rig(taskUsage: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                                with: "history: HistoryStore(preview: []),\n    taskUsage: TaskUsage(codexRoot: dir, support: dir)")
        #expect(RigIsolation.problems(in: named).isEmpty, "a root of the test's own is fine")
    }

    @Test func aLiveCodexHooksFails() {
        let live = rig(codexHooks: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                                with: "history: HistoryStore(preview: []),\n    codexHooks: CodexHooks()")
        #expect(RigIsolation.problems(in: live) == ["line 1: codexHooks: has the default hooks URL"])
        let own = rig(codexHooks: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                               with: "history: HistoryStore(preview: []),\n    codexHooks: CodexHooks(binary: \"/x\", hooksURL: { file }, runner: { _, _, done in done(0, \"\") })")
        #expect(RigIsolation.problems(in: own).isEmpty, "a checker with its own hooksURL is fine")
    }

    @Test func theExplicitInitSpellingIsScannedToo() {
        let bad = rig(taskUsage: false).replacingOccurrences(of: "IslandController(", with: "IslandController.init(")
        #expect(RigIsolation.problems(in: bad) == ["line 1: missing taskUsage:"])
    }

    @Test func aParenInAStringDoesNotEndTheCall() {
        let bad = rig(taskUsage: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                              with: "history: HistoryStore(preview: []), title: \")\"")
        #expect(RigIsolation.problems(in: bad) == ["line 1: missing taskUsage:"])
        let good = rig().replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                               with: "title: \")(\", history: HistoryStore(preview: [])")
        #expect(RigIsolation.problems(in: good).isEmpty)
    }

    @Test func aCommentedOutCallIsIgnoredAndASecondBadCallIsFoundByLine() {
        let first = rig()
        let text = "// IslandController(store: x)\n" + first + "\nlet d = IslandController(store: SessionStore())\n"
        let lines = first.split(separator: "\n", omittingEmptySubsequences: false).count
        let found = RigIsolation.problems(in: text)
        #expect(found.contains("line \(lines + 2): missing taskUsage:"))
        #expect(!found.contains { $0.hasPrefix("line 1:") })
    }
}
