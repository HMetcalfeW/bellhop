import Foundation
import Testing
@testable import Bellhop

// What a test builds must read nothing from the machine running it. Two rules hold over every test
// source, and two over every `IslandController` a test builds. Whole file: each `TaskUsage(` names its
// own `codexRoot:` (else it lists the real ~/.codex/sessions) and each `CodexHooks(` names its own
// `hooksURL:` (else it reads the real ~/.codex/hooks.json); `.init(` spellings count, and so does a
// value passed to a controller through a variable. Per controller: it is given `taskUsage:` and
// `codexHooks:`, and the rig assigns `.runHooks =`, `.general =`, `.approvalHooks =` and `.localApproval =`
// (else settings spawns the hook, reads the login item and preferences, and a switch or a hooks change
// launches the approval installer and writes the real defaults). The right-click menu still reads `Prefs` and the login-item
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

    private static func isIdentifier(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Every `Type(` or `Type.init(` call in `chars` that is not on a comment line and not the tail of a longer
    /// name (so `fakeCodexHooks(` is not a `CodexHooks(`). The start is found by text, so a string that
    /// merely contains the call is still read as one.
    private static func calls(of type: String, in chars: [Character]) -> [(offset: Int, open: Int, line: Int)] {
        let needles = [Array(type + "("), Array(type + ".init(")]
        var found: [(offset: Int, open: Int, line: Int)] = []
        var line = 1, lineStart = 0
        for i in chars.indices {
            if chars[i] == "\n" { line += 1; lineStart = i + 1 }
            guard chars[i] == needles[0][0], i == 0 || !isIdentifier(chars[i - 1]),
                  let needle = needles.first(where: { i + $0.count <= chars.count && Array(chars[i..<i + $0.count]) == $0 })
            else { continue }
            let prefix = String(chars[lineStart..<i]).trimmingCharacters(in: .whitespaces)
            if !prefix.hasPrefix("//") { found.append((i, i + needle.count - 1, line)) }
        }
        return found
    }

    /// What `text` breaks, as "line N: ..." entries.
    ///
    /// Whole file: every `TaskUsage(` / `TaskUsage.init(` includes `codexRoot:`, and every `CodexHooks(` /
    /// `CodexHooks.init(` includes `hooksURL:`. This is what catches a value built in a variable and passed
    /// on. A value built with the type inferred, such as `let usage: TaskUsage = .init()`, is not seen;
    /// only the shorthand written straight into the argument (`taskUsage: .init(`) is.
    ///
    /// Per `IslandController(` / `.init(` call: `taskUsage:` and `codexHooks:` are present, and the text
    /// from the call to the next construction (or the end of the file) assigns `.runHooks =` and
    /// `.general =`, `.approvalHooks =` and `.localApproval =` as members, so a local named `general` does not count. That region check is
    /// text-based. The rule is deliberately blanket: every rig is held to it, including ones that never
    /// open settings. Parens inside string literals are skipped when finding the end of a call.
    static func problems(in text: String) -> [String] {
        let chars = Array(text)
        var found: [String] = []
        for call in calls(of: "TaskUsage", in: chars)
        where !String(chars[call.offset...closingParen(chars, from: call.open)]).contains("codexRoot:") {
            found.append("line \(call.line): TaskUsage without codexRoot:")
        }
        for call in calls(of: "CodexHooks", in: chars)
        where !String(chars[call.offset...closingParen(chars, from: call.open)]).contains("hooksURL:") {
            found.append("line \(call.line): CodexHooks without hooksURL:")
        }
        let starts = calls(of: "IslandController", in: chars)
        for (n, start) in starts.enumerated() {
            let call = Array(chars[start.offset...closingParen(chars, from: start.open)])
            let rest = String(chars[start.offset..<(n + 1 < starts.count ? starts[n + 1].offset : chars.count)])
            let at = "line \(start.line): "
            if let usage = argument("taskUsage", in: call) {
                if usage.hasPrefix(".init(") && !usage.contains("codexRoot:") { found.append(at + "taskUsage: .init( without codexRoot:") }
            } else {
                found.append(at + "missing taskUsage:")
            }
            if let hooks = argument("codexHooks", in: call) {
                if hooks.hasPrefix(".init(") && !hooks.contains("hooksURL:") { found.append(at + "codexHooks: .init( without hooksURL:") }
            } else {
                found.append(at + "missing codexHooks:")
            }
            if rest.range(of: #"\.runHooks\s*=(?!=)"#, options: .regularExpression) == nil { found.append(at + "missing runHooks fake") }
            if rest.range(of: #"\.general\s*=(?!=)"#, options: .regularExpression) == nil { found.append(at + "missing general fake") }
            if rest.range(of: #"\.approvalHooks\s*=(?!=)"#, options: .regularExpression) == nil { found.append(at + "missing approvalHooks fake") }
            if rest.range(of: #"\.localApproval\s*=(?!=)"#, options: .regularExpression) == nil { found.append(at + "missing localApproval fake") }
        }
        return found
    }
}

@Suite struct TestRigIsolationTests {
    /// A rig as a test file would write it, split across lines, with each part optional.
    private func rig(taskUsage: Bool = true, codexHooks: Bool = true, runHooks: Bool = true, general: Bool = true,
                     approvalHooks: Bool = true, localApproval: Bool = true) -> String {
        var args = ["store: SessionStore()", "history: HistoryStore(preview: [])"]
        if codexHooks { args.append("codexHooks: fakeCodexHooks()") }
        if taskUsage { args.append("taskUsage: tempTaskUsage()") }
        var lines = ["let c = IslandController(" + args.joined(separator: ",\n    ") + ")"]
        if runHooks { lines.append("c.runHooks = { _, _ in }") }
        if general { lines.append("c.general = fakeGeneralControls()") }
        if approvalHooks { lines.append("c.approvalHooks = fakeApprovalHooks()") }
        if localApproval { lines.append("c.localApproval = fakeLocalApproval()") }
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

    @Test func aRigThatNeverFakesTheApprovalSeamsFails() {
        #expect(RigIsolation.problems(in: rig(approvalHooks: false, localApproval: false))
                == ["line 1: missing approvalHooks fake", "line 1: missing localApproval fake"])
        #expect(RigIsolation.problems(in: rig(approvalHooks: false)) == ["line 1: missing approvalHooks fake"])
        #expect(RigIsolation.problems(in: rig(localApproval: false)) == ["line 1: missing localApproval fake"])
        let local = rig(approvalHooks: false) + "\nlet approvalHooks = 1\nlet same = c.approvalHooks == nil"
        #expect(RigIsolation.problems(in: local) == ["line 1: missing approvalHooks fake"], "a local or a read is not a fake")
    }

    @Test func aDefaultRootTaskUsageFails() {
        let bad = rig(taskUsage: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                              with: "history: HistoryStore(preview: []),\n    taskUsage: TaskUsage()")
        #expect(RigIsolation.problems(in: bad) == ["line 3: TaskUsage without codexRoot:"])
        let named = rig(taskUsage: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                                with: "history: HistoryStore(preview: []),\n    taskUsage: TaskUsage(codexRoot: dir, support: dir)")
        #expect(RigIsolation.problems(in: named).isEmpty, "a root of the test's own is fine")
    }

    @Test func aLiveCodexHooksFails() {
        let live = rig(codexHooks: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                                with: "history: HistoryStore(preview: []),\n    codexHooks: CodexHooks()")
        #expect(RigIsolation.problems(in: live) == ["line 3: CodexHooks without hooksURL:"])
        let own = rig(codexHooks: false).replacingOccurrences(of: "history: HistoryStore(preview: [])",
                                                               with: "history: HistoryStore(preview: []),\n    codexHooks: CodexHooks(binary: \"/x\", hooksURL: { file }, runner: { _, _, done in done(0, \"\") })")
        #expect(RigIsolation.problems(in: own).isEmpty, "a checker with its own hooksURL is fine")
    }

    @Test func aDefaultRootTaskUsageHeldInAVariableFails() {
        let viaVariable = rig().replacingOccurrences(of: "tempTaskUsage()", with: "usage")
        #expect(RigIsolation.problems(in: "let usage = TaskUsage()\n" + viaVariable) == ["line 1: TaskUsage without codexRoot:"])
        #expect(RigIsolation.problems(in: "let usage = TaskUsage.init()\n" + viaVariable) == ["line 1: TaskUsage without codexRoot:"])
        #expect(RigIsolation.problems(in: "let usage = TaskUsage(codexRoot: dir, support: dir)\n" + viaVariable).isEmpty)
    }

    @Test func aLiveCodexHooksHeldInAVariableFails() {
        let viaVariable = rig().replacingOccurrences(of: "fakeCodexHooks()", with: "codex")
        #expect(RigIsolation.problems(in: "let codex = CodexHooks()\n" + viaVariable) == ["line 1: CodexHooks without hooksURL:"])
        #expect(RigIsolation.problems(in: "let codex = CodexHooks.init(binary: \"/x\")\n" + viaVariable) == ["line 1: CodexHooks without hooksURL:"])
        #expect(RigIsolation.problems(in: "let codex = CodexHooks(binary: \"/x\", hooksURL: { file })\n" + viaVariable).isEmpty)
    }

    @Test func aShorthandInitWithoutTheOwnRootOrURLFails() {
        let usage = rig().replacingOccurrences(of: "tempTaskUsage()", with: ".init()")
        #expect(RigIsolation.problems(in: usage) == ["line 1: taskUsage: .init( without codexRoot:"])
        #expect(RigIsolation.problems(in: rig().replacingOccurrences(of: "tempTaskUsage()", with: ".init(codexRoot: dir, support: dir)")).isEmpty)
        let hooks = rig().replacingOccurrences(of: "fakeCodexHooks()", with: ".init()")
        #expect(RigIsolation.problems(in: hooks) == ["line 1: codexHooks: .init( without hooksURL:"])
        #expect(RigIsolation.problems(in: rig().replacingOccurrences(of: "fakeCodexHooks()", with: ".init(binary: \"/x\", hooksURL: { file })")).isEmpty)
    }

    @Test func aLocalNamedGeneralDoesNotStubTheControllersProperty() {
        let local = rig(general: false) + "\nvar general = fakeGeneralControls()\nlet same = c.general == general"
        #expect(RigIsolation.problems(in: local) == ["line 1: missing general fake"])
        #expect(RigIsolation.problems(in: rig(general: false) + "\nvar general = fakeGeneralControls()\nc.general = general").isEmpty)
        let hooks = rig(runHooks: false) + "\nlet runHooks = 1"
        #expect(RigIsolation.problems(in: hooks) == ["line 1: missing runHooks fake"])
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
        let text = "// IslandController(store: x) TaskUsage() CodexHooks()\n" + first + "\nlet d = IslandController(store: SessionStore())\n"
        let lines = first.split(separator: "\n", omittingEmptySubsequences: false).count
        let found = RigIsolation.problems(in: text)
        #expect(found.contains("line \(lines + 2): missing taskUsage:"))
        #expect(!found.contains { $0.hasPrefix("line 1:") })
    }
}
