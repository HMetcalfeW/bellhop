import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// MARK: - Fixtures

private let home = "/Users/tester"
private let project = "/Users/tester/work/proj"

/// A resolver over a made-up filesystem: `links` maps a path to what it really is, and
/// applies to that path and everything below it. An empty target stands for a path that cannot
/// be resolved (a link loop). Nothing touches the disk, and every cwd a test names is taken for
/// an existing directory; the on-disk tests cover a missing one.
private func fakeResolve(_ links: [String: String] = [:]) -> (String) -> String? {
    { path in
        for (from, to) in links where path == from || path.hasPrefix(from + "/") {
            return to.isEmpty ? nil : to + path.dropFirst(from.count)
        }
        return path
    }
}

private func config(
    key: Bool = true, paused: Bool = false, agents: Set<String> = ["claude", "codex"],
    edits: Bool = true, reads: Bool = true, net: Bool = false
) -> ApprovalPolicyConfig {
    ApprovalPolicyConfig(hasPhoneKey: key, paused: paused, approvalAgents: agents,
                         edits: edits, reads: reads, net: net)
}

private func request(
    _ tool: String, _ input: [String: Any]?, cwd: String = project, mode: String = "default",
    agent: String = "claude", oversize: Bool = false, title: String = "Fix the build"
) -> ApprovalRequest {
    ApprovalRequest(agent: agent, sessionId: "01a24721-2116-74f2-9ae4-2f61b5d05648", cwd: cwd,
                    permissionMode: mode, toolName: tool, toolInput: input, oversize: oversize, title: title)
}

private func evaluate(
    _ req: ApprovalRequest, _ cfg: ApprovalPolicyConfig = config(), away: Bool = true,
    links: [String: String] = [:], home: String = home
) -> Eligibility {
    ApprovalPolicy.evaluate(request: req, config: cfg, away: away, home: home, resolve: fakeResolve(links),
                            isDirectory: { _ in true })
}

/// A fresh directory under the temporary folder, spelled as it resolves, so a test can compare
/// resolved paths with the ones it built.
private func realTempDirectory() throws -> URL {
    let fm = FileManager.default
    let base = try #require(ApprovalPolicy.resolvePath(TestEnv.temporaryDirectory.path))
    let dir = URL(fileURLWithPath: base).appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func edit(_ path: String, cwd: String = project, links: [String: String] = [:]) -> Eligibility {
    evaluate(request("Edit", ["file_path": path, "old_string": "a", "new_string": "b"], cwd: cwd), links: links)
}

private func bash(_ command: String, cwd: String = project) -> Eligibility {
    evaluate(request("Bash", ["command": command], cwd: cwd))
}

private func isEligible(_ e: Eligibility) -> Bool {
    if case .eligible = e { return true }
    return false
}

/// A tool call written as JSON text, so it can be a (Sendable) test argument.
struct ToolCase: CustomTestStringConvertible, Sendable {
    let tool: String
    let json: String
    let category: ApprovalCategory?
    init(_ tool: String, _ json: String, _ category: ApprovalCategory? = nil) {
        self.tool = tool; self.json = json; self.category = category
    }
    var input: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }
    var testDescription: String { "\(tool) \(json)" }
}

// MARK: - Gate

struct ApprovalGateTests {
    @Test("an Edit inside the project, away, approval on, is eligible and shows the whole change")
    func editEligible() {
        let result = edit("src/main.swift")
        guard case .eligible(.edit, let show) = result else { Issue.record("got \(result)"); return }
        #expect(show.contains("Edit /Users/tester/work/proj/src/main.swift"))
        #expect(show.contains("--- replace\n> a\n--- with\n> b"))
    }

    @Test("a Read inside the project is eligible")
    func readEligible() {
        let result = evaluate(request("Read", ["file_path": "\(project)/README.md"]))
        #expect(result == .eligible(.read, "Read /Users/tester/work/proj/README.md"))
    }

    @Test("each tool of each enabled category maps and is eligible", arguments: [
        ToolCase("Write", #"{"file_path":"a.txt","content":"hello"}"#, .edit),
        ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"x","new_string":"y"}]}"#, .edit),
        ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","new_source":"print(1)","cell_id":"c1"}"#, .edit),
        ToolCase("Glob", #"{"pattern":"**/*.swift"}"#, .read),
        ToolCase("Grep", #"{"pattern":"TODO","path":"src"}"#, .read),
    ])
    func toolsMap(_ c: ToolCase) {
        let result = evaluate(request(c.tool, c.input))
        guard case .eligible(let got, _) = result else { Issue.record("\(c.tool): \(result)"); return }
        #expect(got == c.category)
    }

    @Test("Codex apply_patch is an edit and every target is checked")
    func applyPatch() {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n@@\n-x\n+y\n*** Add File: src/b.swift\n+z\n*** End Patch"
        let ok = evaluate(request("apply_patch", ["command": patch], agent: "codex"))
        guard case .eligible(.edit, let show) = ok else { Issue.record("got \(ok)"); return }
        #expect(show.hasPrefix("apply_patch /Users/tester/work/proj/src/a.swift, /Users/tester/work/proj/src/b.swift\n"))
        #expect(show.contains("+y"))

        let moved = "*** Begin Patch\n*** Update File: a.swift\n*** Move to: ../elsewhere/a.swift\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["input": moved], agent: "codex")) == .no(.outsideProject))
        let git = "*** Update File: ok.swift\n*** Update File: .git/config"
        #expect(evaluate(request("apply_patch", ["patch": [git]], agent: "codex")) == .no(.protectedPath))
        #expect(evaluate(request("apply_patch", ["command": "no targets here"], agent: "codex")) == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["command": 5], agent: "codex")) == .no(.malformed))
    }

    @Test("apply_patch with more than one payload key is malformed")
    func applyPatchDuplicateKeysRejected() {
        let benign = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        let protected = "*** Begin Patch\n*** Update File: .git/config\n*** End Patch"
        #expect(isEligible(evaluate(request("apply_patch", ["command": benign], agent: "codex"))))
        #expect(isEligible(evaluate(request("apply_patch", ["input": benign], agent: "codex"))))
        #expect(isEligible(evaluate(request("apply_patch", ["patch": benign], agent: "codex"))))
        #expect(evaluate(request("apply_patch", ["command": benign, "patch": protected], agent: "codex")) == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["command": benign, "patch": benign], agent: "codex")) == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["input": benign, "patch": protected], agent: "codex")) == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["command": benign, "input": benign], agent: "codex")) == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["command": benign, "input": benign, "patch": benign], agent: "codex"))
                == .no(.malformed))
        #expect(evaluate(request("apply_patch", ["command": benign, "patch": NSNull()], agent: "codex")) == .no(.malformed))
    }

    @Test("apply_patch headers cannot hide behind CRLF, indentation or odd spacing", arguments: [
        // CRLF line endings: Swift reads "\r\n" as one Character, so a split on "\n" misses them
        "*** Begin Patch\r\n*** Update File: ok.swift\r\n*** Update File: ../outside.swift\r\n*** End Patch",
        "*** Begin Patch\r\n*** Add File: /etc/hosts\r\n+x\r\n*** End Patch",
        "*** Begin Patch\r\n*** Update File: a.swift\r\n*** Move to: ../elsewhere/a.swift\r\n*** End Patch",
        // indented headers
        "*** Begin Patch\n  *** Add File: ../x.swift\n+x\n*** End Patch",
        "*** Begin Patch\n\t*** Delete File: /etc/hosts\n*** End Patch",
        "*** Begin Patch\n *** Update File: ../x\n*** End Patch",
        // trailing whitespace and carriage returns around the path are trimmed, not trusted
        "*** Update File: ../x.swift \r\n",
        "*** Update File:   ../x.swift\t\n",
    ])
    func patchHeadersAreFound(_ patch: String) {
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.outsideProject),
                "\(patch.debugDescription)")
    }

    @Test("apply_patch with a protected target is refused whatever the line ending")
    func patchProtectedCRLF() {
        let patch = "*** Begin Patch\r\n*** Update File: ok.swift\r\n*** Update File: .git/config\r\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath))
        let indented = "*** Begin Patch\n   *** Update File: CLAUDE.md\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": indented], agent: "codex")) == .no(.protectedPath))
    }

    @Test("apply_patch refuses any line with *** that is not exactly a header", arguments: [
        "*** Begin Patch\n*** Update File:a.swift\n*** End Patch",
        "*** Begin Patch\n*** update file: a.swift\n*** End Patch",
        "*** Begin Patch\n***Update File: a.swift\n*** End Patch",
        "*** Begin Patch\n*** Add File: a.swift *** Add File: ../x\n*** End Patch",
        "*** Begin Patch\n*** Rename File: a.swift\n*** End Patch",
        "*** Begin Patch\n*** Update File: a.swift\n+text *** Add File: ../x\n*** End Patch",
        "*** Begin Patch\n*** Add File: \n*** End Patch",
        "*** Begin Patch\n*** Update File: a.swift\r*** Add File: ../x\n*** End Patch",
        "*** Begin Patch\n***\n*** End Patch",
    ])
    func patchStrayStars(_ patch: String) {
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.malformed),
                "\(patch.debugDescription)")
    }

    @Test("apply_patch with CRLF and well-formed in-project headers stays eligible and checks every target")
    func patchCRLFEligible() {
        let patch = "*** Begin Patch\r\n*** Update File: src/a.swift\r\n@@\r\n-x\r\n+y\r\n  *** Add File: src/b.swift\r\n"
            + "+z\r\n*** End of File\r\n*** End Patch\r\n"
        let result = evaluate(request("apply_patch", ["command": patch], agent: "codex"))
        guard case .eligible(.edit, let show) = result else { Issue.record("got \(result)"); return }
        #expect(show.hasPrefix("apply_patch /Users/tester/work/proj/src/a.swift, /Users/tester/work/proj/src/b.swift\n"))
    }

    @Test("an Edit that replaces every occurrence says so; MultiEdit says it per edit")
    func replaceAllIsShown() {
        func show(_ input: [String: Any], tool: String = "Edit") -> String? {
            guard case .eligible(_, let text) = evaluate(request(tool, input)) else { return nil }
            return text
        }
        let one = show(["file_path": "a.swift", "old_string": "a", "new_string": "b"])
        #expect(one?.contains("--- replace\n> a") == true && one?.contains("every occurrence") == false)
        let off = show(["file_path": "a.swift", "old_string": "a", "new_string": "b", "replace_all": false])
        #expect(off == one)
        let all = show(["file_path": "a.swift", "old_string": "a", "new_string": "b", "replace_all": true])
        #expect(all?.contains("--- replace (every occurrence)\n> a\n--- with\n> b") == true)
        let multi = show(["file_path": "a.swift", "edits": [
            ["old_string": "x", "new_string": "y", "replace_all": true], ["old_string": "p", "new_string": "q"],
        ]], tool: "MultiEdit")
        #expect(multi?.contains("--- replace (every occurrence)\n> x") == true)
        #expect(multi?.contains("--- replace\n> p") == true)
        #expect(evaluate(request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b",
                                           "replace_all": "yes"])) == .no(.malformed))
        #expect(evaluate(request("MultiEdit", ["file_path": "a.swift", "edits": [
            ["old_string": "x", "new_string": "y", "replace_all": 5]]])) == .no(.malformed))
        // JSON numbers 0 and 1 bridge to Bool via NSNumber; only true JSON booleans are accepted.
        for bad: Any in [0, 1] {
            #expect(evaluate(request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b",
                                               "replace_all": bad])) == .no(.malformed))
            #expect(evaluate(request("MultiEdit", ["file_path": "a.swift", "edits": [
                ["old_string": "x", "new_string": "y", "replace_all": bad]]])) == .no(.malformed))
        }
        let jsonZero = ToolCase("Edit", #"{"file_path":"a.swift","old_string":"a","new_string":"b","replace_all":0}"#)
        let jsonOne = ToolCase("Edit", #"{"file_path":"a.swift","old_string":"a","new_string":"b","replace_all":1}"#)
        let jsonTrue = ToolCase("Edit", #"{"file_path":"a.swift","old_string":"a","new_string":"b","replace_all":true}"#)
        let jsonFalse = ToolCase("Edit", #"{"file_path":"a.swift","old_string":"a","new_string":"b","replace_all":false}"#)
        #expect(evaluate(request(jsonZero.tool, jsonZero.input)) == .no(.malformed))
        #expect(evaluate(request(jsonOne.tool, jsonOne.input)) == .no(.malformed))
        #expect(show(jsonTrue.input)?.contains("--- replace (every occurrence)") == true)
        #expect(show(jsonFalse.input)?.contains("every occurrence") == false)
    }

    @Test("a Grep whose glob names a protected file or folder is refused", arguments: [
        ".env", ".env*", "*.env", "**/.env.local", ".git/**", "**/.git/config", ".ssh/*", "*.pem", "**/*.key",
        "id_rsa*", "**/id_*", "CLAUDE.md", "AGENTS.md", ".github/**", "**/.aws/credentials", ".claude/**",
        "node_modules/.bin/*", "**/{.env,.git}/*", "*.{pem,key}", ".npmrc", ".ZSHRC", "*/.GNUPG/*",
        ".gemini/**", "**/.gemini/*", "**/{.gemini,x}/*", ".GEMINI/*", "GEMINI.md", "**/gemini.md",
        ".agents/**", "**/.agents/*", "**/{.agents,x}/*", ".AGENTS/*", ".agents/skills/**",
    ])
    func grepGlobProtected(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Grep with an ordinary glob stays eligible", arguments: [
        "*.swift", "**/*.txt", "src/**", "*.html", "docs/**/*.html", "*.{swift,m}", "Sources/**/*.swift", "Tests/*Tests.swift",
        "**/valid_*.swift",
    ])
    func grepGlobOrdinary(_ glob: String) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"]))), "\(glob)")
    }

    @Test("a glob with unbalanced braces or too many alternatives is refused, balanced ones are expanded")
    func grepGlobBraces() {
        func verdict(_ glob: String) -> Eligibility { evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) }
        for glob in ["*.{swift", "{a,b", "a{", "{{a,b}", "{a,b}}x,{", String(repeating: "{a,b}", count: 7)] {
            #expect(verdict(glob) == .no(.protectedPath), "\(glob)")
        }
        #expect(isEligible(verdict(String(repeating: "{a,b}", count: 6))))
        #expect(isEligible(verdict("{src,Sources}/**/*.{swift,m}")))
        #expect(isEligible(verdict("a,b")))                       // a literal comma outside braces
        #expect(isEligible(verdict("{a,{b,c}}.swift")))           // nested braces
        #expect(verdict("{src,{.git,lib}}/**") == .no(.protectedPath))
        #expect(verdict("src/{a,b}/{c,.env}") == .no(.protectedPath))
    }

    @Test("brace expansion enforces nesting depth and comma-branch bounds")
    func braceExpansionBounds() {
        #expect(ProtectedPaths.expandBraces("{{{{{{{{{a,b}}}}}}}}}") == nil)
        #expect(ProtectedPaths.expandBraces("{a,b}}") == nil)
        #expect(ProtectedPaths.expandBraces("a}") == nil)
        #expect(ProtectedPaths.expandBraces("{a,{b,{c,{d,{e,{f,{g,{h,i}}}}}}}}")?.count == 9)
        #expect(ProtectedPaths.expandBraces("{a,{b,{c,{d,{e,{f,{g,{h,{i,j}}}}}}}}}") == nil)
        let veryDeep = String(repeating: "{", count: 1000) + "a,b" + String(repeating: "}", count: 1000)
        #expect(ProtectedPaths.expandBraces(veryDeep) == nil)

        let maxBranches = "{" + (1...64).map(String.init).joined(separator: ",") + "}"
        let overBranches = "{" + (1...65).map(String.init).joined(separator: ",") + "}"
        let hugeBranches = "{" + (1...5000).map(String.init).joined(separator: ",") + "}"
        #expect(ProtectedPaths.expandBraces(maxBranches)?.count == 64)
        #expect(ProtectedPaths.expandBraces(overBranches) == nil)
        #expect(ProtectedPaths.expandBraces(hugeBranches) == nil)

        for pattern in ["{{{{{{{{{a,b}}}}}}}}}", "{a,b}}", "a}", "{a,{b,{c,{d,{e,{f,{g,{h,{i,j}}}}}}}}}", overBranches, hugeBranches] {
            #expect(evaluate(request("Grep", ["pattern": "x", "glob": pattern, "path": "a.swift"])) == .no(.protectedPath),
                    "\(pattern.prefix(40))")
            #expect(evaluate(request("Glob", ["pattern": pattern])) == .no(.protectedPath), "\(pattern.prefix(40))")
        }
    }

    @Test("an apply_patch target with a control character is malformed")
    func patchControlCharacter() {
        for bad in ["a.swift\u{1}b", "a.swift\u{7f}", "a\u{0}.swift"] {
            let patch = "*** Begin Patch\n*** Update File: \(bad)\n*** End Patch"
            #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.malformed), "\(bad.debugDescription)")
        }
    }

    @Test("a Grep glob with ? or a character class is refused, so it cannot spell a protected name", arguments: [
        ".e?v", "**/.en[v]", ".gi[t]/config", "**/.ss?/*", "*.?em", "[.]env", ".env?", "*.sw[i]ft", "a?", "[a-z]*",
        "**/.[g]it/**", "id_rs?", "CLAUDE.m?", ".clau[d]e/*", "*.p[e]m",
    ])
    func grepGlobWildcards(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a glob with a wildcard in a dot segment is refused, for Grep and for Glob", arguments: [
        ".e*", ".gi*/config", ".en*", ".git/**", "**/.ss*/*", ".*", "**/.*/x", "src/.c*", ".{g}it",
        "**/.[gG]it/**", "{.g*,x}/y", "!.gi*", "x/.cl*/x",
    ])
    func dotWildcards(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Grep glob with a wildcard that reaches a protected extension is refused")
    func grepGlobProtectedExtensionWildcard() {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "*.pe*", "path": "a.swift"])) == .no(.protectedPath))
    }

    @Test("a glob segment that matches a protected name is refused, whatever its spelling", arguments: [
        "*", "src/*", "**/*", "*.md", "*rc", "*.pem", "*gi*", "*it", "*ssh", "*claude*", "*env", "*.pe*", "*_rsa",
        "*.ke*", "*GIT", "*.MD", "id_*", "*git*/x", "**/*/config", "a/**/*.{md,txt}",
    ])
    func segmentMatchesProtected(_ glob: String) {
        // A Grep glob would read the contents of what it matches; a Glob lists names only (below).
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a plain extension glob stays eligible for Grep and for Glob", arguments: [
        "*.swift", "Sources/**/*.swift", "**/*.swift", "src/**/*.{swift,m}", "Tests/**/*Tests.swift", "*.html",
        "**/*.html", "docs/**",
    ])
    func plainGlobs(_ glob: String) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"]))), "\(glob)")
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("a backslash cannot hide a protected name in a glob", arguments: [#"\.git/**"#, #"\.g*"#, #"src/\.env"#])
    func backslashGlob(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Grep is remote with no path, a directory path or a file path, and the phone sees where")
    func grepAnywhereInTheProject() {
        func grep(_ input: [String: Any]) -> Eligibility { evaluate(request("Grep", input)) }
        #expect(grep(["pattern": "TOKEN"]) == .eligible(.read, "Grep TOKEN\nin /Users/tester/work/proj"))
        #expect(grep(["pattern": "TOKEN", "path": "src"]) == .eligible(.read, "Grep TOKEN\nin /Users/tester/work/proj/src"))
        #expect(grep(["pattern": "TOKEN", "path": "a.swift"]) == .eligible(.read, "Grep TOKEN\nin /Users/tester/work/proj/a.swift"))
        #expect(grep(["pattern": "TOKEN", "type": "json"]) == .eligible(.read, "Grep TOKEN\nin /Users/tester/work/proj\ntype: json"))
        #expect(isEligible(grep(["pattern": "TOKEN", "path": "src", "glob": "*.swift"])))
    }

    @Test("a Grep aimed at a protected path or outside the project is refused", arguments: [
        ".envrc", ".env", ".env.local", "src/.env", ".npmrc", ".claude/settings.json", ".claude", ".git", ".ssh",
        "~/.ssh", "~/.ssh/id_ed25519", "~/.claude", "~/Library", "id_rsa", "server.pem",
        ".gemini", "~/.gemini", ".gemini/settings.json", ".agents", "~/.agents", ".agents/skills",
    ])
    func grepProtectedPath(_ path: String) {
        let verdict = evaluate(request("Grep", ["pattern": "TOKEN", "path": path]))
        #expect(!isEligible(verdict), "\(path)")
        #expect(verdict == .no(.protectedPath) || verdict == .no(.outsideProject), "\(path)")
    }

    @Test("a Grep outside the project is refused")
    func grepOutside() {
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "/etc/hosts"])) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "/"])) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "../other"])) == .no(.outsideProject))
    }

    @Test("a Grep project-wide whose glob would read a protected file stays refused", arguments: [
        ".env", "**/.env.local", ".git/**", "*", "**", "**/*.json",
    ])
    func grepProjectWideProtectedGlob(_ glob: String) {
        #expect(!isEligible(evaluate(request("Grep", ["pattern": "TOKEN", "glob": glob]))), "\(glob)")
        #expect(!isEligible(evaluate(request("Grep", ["pattern": "TOKEN", "glob": glob, "path": "src"]))), "\(glob)")
    }

    @Test("a Grep without a pattern is malformed, and Bash and every MCP tool are still refused")
    func otherToolsStayRefused() {
        #expect(evaluate(request("Grep", ["path": "src"])) == .no(.malformed))
        #expect(evaluate(request("Grep", nil)) == .no(.malformed))
        #expect(evaluate(request("Grep", [:])) == .no(.malformed))
        #expect(evaluate(request("Bash", ["command": "rg TOKEN"])) == .no(.shellNotRemote))
        #expect(evaluate(request("Bash", ["command": "ls"])) == .no(.shellNotRemote))
        #expect(evaluate(request("mcp__fs__search", ["pattern": "x"])) == .no(.unsupportedTool))
        #expect(evaluate(request("mcp__x__grep", ["pattern": "x", "path": "src"])) == .no(.unsupportedTool))
    }

    @Test("a Glob of any breadth is eligible: it lists names only", arguments: [
        "**", "**/**", "**/", "**/**/**", "{**,**}", "./**", "**/.", "**/./**", ".", "./", "./.",
        "**/./**/.", "{./**,**/.}", "*", "*.md", "src/*", "**/*", "*.json", "*.toml", "*rc", "*env", "*.MD",
        "a/**/*.{md,txt}", "*git*/x",
    ])
    func globAnyBreadth(_ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("a Glob that could spell a name with ?, [ or an extended-glob operator is refused", arguments: [
        "[a-b]*.swift", "file?.swift", "Foo?.swift", "@(.en|x)vrc", "@(.gi|x)t/**", "+(a|b).swift", "!(a).swift", "*(node_modules)/.bin/x",
    ])
    func globCannotSpellANameByOperator(_ glob: String) {
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Glob that starts outside the project is refused, even a bare ** there", arguments: [
        "/**", "//**//", "/etc/*", "~/**", "../**", "src/../../*",
    ])
    func globOutside(_ glob: String) {
        #expect(!isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("a Glob that targets a protected path is refused, however it is spelled", arguments: [
        "**/.env", ".env", "**/.env.*", "**/*.pem", "**/id_rsa", "id_*", ".ssh/**", "**/.ssh/*", ".git/**",
        "**/.git/config", ".claude/*", "CLAUDE.md", "**/AGENTS.md", ".npmrc", "**/.aws/credentials",
        ".gemini/*", "**/.gemini/*", ".GEMINI/**", "GEMINI.md", ".agents/*", "**/.agents/skills/*", ".AGENTS/**",
        "node_modules/.bin/*", "**/{.env,x}", ".*", ".e*", "**/.*/x", "**/.e?v", "[.]env*", "*.?em", "id_rs?",
        "CLAUDE.m?", #"src/\.env"#, "*.{swift", String(repeating: "{a,b}", count: 7),
    ])
    func globProtected(_ glob: String) {
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Glob whose path is protected or outside the project is refused", arguments: [
        ".ssh", ".git", ".claude", "~/.ssh", "/etc", "src/.env", ".gemini", "~/.gemini", ".agents", "~/.agents",
    ])
    func globPath(_ path: String) {
        #expect(!isEligible(evaluate(request("Glob", ["pattern": "**", "path": path]))), "\(path)")
    }

    @Test("a Glob with a name beside the ** is eligible", arguments: [
        "src/**", "**/*.swift", "**/Package.swift", "Sources/**/*.swift",
        "./src/**", "src/./*.swift", "./**/*.swift", "**/./Package.swift",
    ])
    func globWithNames(_ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("the phone is shown the Grep's glob, type and path")
    func grepShowsEverything() {
        let result = evaluate(request("Grep", ["pattern": "TODO", "path": "src/a.swift", "glob": "*.swift", "type": "swift"]))
        #expect(result == .eligible(.read, "Grep TODO\nin /Users/tester/work/proj/src/a.swift\nglob: *.swift\ntype: swift"))
        #expect(evaluate(request("Grep", ["pattern": "TODO", "path": "a.swift"]))
                == .eligible(.read, "Grep TODO\nin /Users/tester/work/proj/a.swift"))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "a.swift", "type": "swift"]))
                == .eligible(.read, "Grep x\nin /Users/tester/work/proj/a.swift\ntype: swift"))
    }

    @Test("a Grep type, or a Grep or Glob path, that is not a string is malformed")
    func readFieldTypes() {
        #expect(evaluate(request("Grep", ["pattern": "x", "type": 5])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": 5])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": ["src"]])) == .no(.malformed))
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": 5])) == .no(.malformed))
    }

    @Test("apply_patch may name its working directory, but only the session's own", arguments: [
        ("workdir", "/Users/tester/work/proj"), ("cwd", "/Users/tester/work/proj"), ("workdir", "/Users/tester/work/proj/"),
        ("workdir", "~/work/proj"),
    ])
    func patchWorkdirSame(_ field: String, _ dir: String) {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        let result = evaluate(request("apply_patch", ["command": patch, field: dir], agent: "codex"))
        guard case .eligible(.edit, _) = result else { Issue.record("\(field)=\(dir): \(result)"); return }
    }

    @Test("apply_patch with a different working directory is refused", arguments: [
        ("workdir", "/tmp"), ("workdir", "/"), ("workdir", ".."), ("workdir", "src"), ("workdir", "/Users/tester"),
        ("workdir", "/Users/tester/work/other"), ("cwd", "/tmp"), ("cwd", "sub"), ("workdir", "~"),
        ("workdir", "/Users/tester/work/proj/.."),
    ])
    func patchWorkdirDifferent(_ field: String, _ dir: String) {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch, field: dir], agent: "codex")) == .no(.outsideProject),
                "\(field)=\(dir)")
    }

    @Test("apply_patch workdir that is not a string, or is empty, is malformed; one that is a link to the project is fine")
    func patchWorkdirShapes() {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        for bad: Any in [5, "", ["a"], NSNull()] {
            #expect(evaluate(request("apply_patch", ["command": patch, "workdir": bad], agent: "codex")) == .no(.malformed))
        }
        let linked = evaluate(request("apply_patch", ["command": patch, "workdir": "/tmp/link"], agent: "codex"),
                              links: ["/tmp/link": project])
        guard case .eligible(.edit, _) = linked else { Issue.record("got \(linked)"); return }
        // The same patch, with the link going somewhere else, is refused.
        #expect(evaluate(request("apply_patch", ["command": patch, "workdir": "/tmp/link"], agent: "codex"),
                         links: ["/tmp/link": "/elsewhere"]) == .no(.outsideProject))
    }

    @Test("a Grep glob that is not a string is malformed")
    func grepGlobType() {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": 5])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": ["*.swift"]])) == .no(.malformed))
    }

    @Test("net runs only when its switch is on")
    func categoriesOptIn() {
        #expect(evaluate(request("WebFetch", ["url": "https://example.test"])) == .no(.categoryOff))
        let net = evaluate(request("WebFetch", ["url": "https://example.test/a"]), config(net: true))
        guard case .eligible(.net, let show) = net else { Issue.record("got \(net)"); return }
        #expect(show.hasPrefix("WebFetch\n"))
        #expect(show.contains("https://example.test/a"))
    }

    @Test("edits and reads can be switched off")
    func editReadOff() {
        let e = request("Edit", ["file_path": "a", "old_string": "a", "new_string": "b"])
        #expect(evaluate(e, config(edits: false)) == .no(.categoryOff))
        #expect(evaluate(request("Read", ["file_path": "a"]), config(reads: false)) == .no(.categoryOff))
    }

    @Test("negative gate cases carry their reason")
    func gateNegatives() {
        let e = request("Edit", ["file_path": "a", "old_string": "a", "new_string": "b"])
        #expect(evaluate(e, away: false) == .no(.notAway))
        #expect(evaluate(e, config(agents: [])) == .no(.approvalOff))
        #expect(evaluate(e, config(agents: ["codex"])) == .no(.approvalOff))
        #expect(evaluate(e, config(paused: true)) == .no(.paused))
        #expect(evaluate(e, config(key: false)) == .no(.notPaired))
        #expect(evaluate(request("Edit", e.toolInput, mode: "plan")) == .no(.mode))
        #expect(evaluate(request("Edit", e.toolInput, mode: "bypassPermissions")) == .no(.mode))
        #expect(evaluate(request("Edit", e.toolInput, agent: "mystery")) == .no(.approvalOff))
    }

    @Test("acceptEdits mode is allowed")
    func acceptEdits() {
        let e = request("Edit", ["file_path": "a", "old_string": "a", "new_string": "b"], mode: "acceptEdits")
        #expect(isEligible(evaluate(e)))
    }

    @Test("rules run in order: not paired beats everything", arguments: ["AskUserQuestion", "Edit"])
    func order(_ tool: String) {
        #expect(evaluate(request(tool, [:]), config(key: false), away: false) == .no(.notPaired))
    }

    @Test("tools that are never remote", arguments: ["AskUserQuestion", "ExitPlanMode", "Agent", "Task", "TodoWrite", ""])
    func neverTools(_ tool: String) {
        #expect(evaluate(request(tool, ["x": 1]), config(net: true)) == .no(.unsupportedTool))
    }

    @Test("oversize input is never eligible; missing input is malformed")
    func oversize() {
        #expect(evaluate(request("Read", nil, oversize: true)) == .no(.oversize))
        #expect(evaluate(request("Edit", nil)) == .no(.malformed))
    }

    @Test("malformed tool input is refused", arguments: [
        ToolCase("Edit", #"{"old_string":"a","new_string":"b"}"#),
        ToolCase("Edit", #"{"file_path":"a.txt","old_string":"a"}"#),
        ToolCase("Edit", #"{"file_path":"","old_string":"a","new_string":"b"}"#),
        ToolCase("Write", #"{"file_path":"a.txt"}"#),
        ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[]}"#),
        ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"x"}]}"#),
        ToolCase("NotebookEdit", #"{"notebook_path":"a.ipynb"}"#),
        ToolCase("Read", "{}"),
        ToolCase("Grep", #"{"path":"src"}"#),
        ToolCase("Glob", "{}"),
    ])
    func malformed(_ c: ToolCase) {
        #expect(evaluate(request(c.tool, c.input)) == .no(.malformed))
    }
}

// MARK: - Detail size and secrets

struct ApprovalDetailTests {
    private func write(bytes: Int) -> Eligibility {
        evaluate(request("Write", ["file_path": "a.txt", "content": String(repeating: "x", count: bytes)]))
    }

    @Test("detail over 2,600 bytes is not remotely approvable; the boundary is exact")
    func tooLarge() {
        #expect(write(bytes: 3_000) == .no(.tooLarge))
        var lo = 0, hi = 3_000
        while lo < hi {  // find the largest content that still fits
            let mid = (lo + hi + 1) / 2
            if isEligible(write(bytes: mid)) { lo = mid } else { hi = mid - 1 }
        }
        #expect(isEligible(write(bytes: lo)))
        #expect(write(bytes: lo + 1) == .no(.tooLarge))
        #expect(lo > 2_000 && lo < 2_600)
    }

    @Test("the size check counts the plaintext's other fields")
    func sizeCountsEnvelope() {
        let req = request("Write", ["file_path": "a.txt", "content": "x"])
        let small = ApprovalPolicy.detailBytes(.edit, "x", req, folder: "proj")
        let big = ApprovalPolicy.detailBytes(.edit, "x", request("Write", nil, title: String(repeating: "t", count: 90)),
                                             folder: "proj")
        #expect(small > 250)
        #expect(big - small == 40 - "Fix the build".count)  // the title is cut to 40
    }

    @Test("the size check is the length of the request detail that would really be sealed")
    func sizeIsTheRealPlaintext() throws {
        let req = request("Write", ["file_path": "a.txt", "content": "x"], title: "Fix the build")
        let detail = RequestDetail(
            rid: Base64URL.encode(Data(repeating: 7, count: 16)), sid: req.sessionId, agent: req.agent,
            title: req.title, place: "proj", tool: req.toolName, cat: ApprovalCategory.edit.rawValue, show: "x",
            digest: String(repeating: "f", count: 64), exp: 1_800_000_000)
        #expect(ApprovalPolicy.detailBytes(.edit, "x", req, folder: "proj") == (try detail.plaintext()).count)
    }

    @Test("a request whose detail cannot be sealed has no size, so it is never eligible")
    func overTheLimitHasNoSize() {
        let huge = String(repeating: "x", count: RequestDetail.maxPlaintext)
        #expect(ApprovalPolicy.detailBytes(.edit, huge, request("Write", nil), folder: "proj") == .max)
    }

    @Test("a redaction hit in what would be sent makes the request Mac-only")
    func secretInShow() {
        let key = "sk-" + String(repeating: "a1b2", count: 6)
        #expect(evaluate(request("Write", ["file_path": "a.txt", "content": "KEY=\(key)"])) == .no(.secret))
        #expect(evaluate(request("WebFetch", ["url": "https://x.test/?k=\(key)"]), config(net: true)) == .no(.secret))
        #expect(evaluate(request("Read", ["file_path": "a"], title: "token: \(key)")) == .no(.secret))
        #expect(evaluate(request("Read", ["file_path": "a"], cwd: "/Users/tester/work/password=hunter2x")) == .no(.secret))
    }

    @Test("an ordinary change has no hit")
    func noSecret() {
        #expect(isEligible(evaluate(request("Write", ["file_path": "a.txt", "content": "let x = 1\n"]))))
    }
}

// MARK: - Fields nothing else shows

struct ApprovalExtraFieldTests {
    private let root = "/Users/tester/work/proj"
    private let patch = "*** Begin Patch\n*** Update File: a.txt\n*** End Patch"

    private func verdict(_ tool: String, _ input: [String: Any]) -> Eligibility {
        evaluate(request(tool, input, agent: tool == "apply_patch" ? "codex" : "claude"))
    }

    private func show(_ tool: String, _ input: [String: Any]) -> String? {
        guard case .eligible(_, let text) = verdict(tool, input) else { return nil }
        return text
    }

    /// One eligible call of each tool that takes its own text, and of a MultiEdit.
    private var calls: [(tool: String, input: [String: Any])] {
        [("Read", ["file_path": "a.txt"]),
         ("Glob", ["pattern": "**/*.swift"]),
         ("Grep", ["pattern": "TODO"]),
         ("Write", ["file_path": "a.txt", "content": "hello"]),
         ("Edit", ["file_path": "a.txt", "old_string": "a", "new_string": "b"]),
         ("MultiEdit", ["file_path": "a.txt", "edits": [["old_string": "a", "new_string": "b"]]]),
         ("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "print(1)"]),
         ("apply_patch", ["command": patch])]
    }

    /// The same calls with `extra` added: to each call's input, and inside a MultiEdit's one edit.
    private func calls(adding extra: [String: Any]) -> [(tool: String, input: [String: Any])] {
        func adding(to input: [String: Any]) -> [String: Any] { input.merging(extra) { _, new in new } }
        let inEdit: [String: Any] = ["file_path": "a.txt",
                                     "edits": [adding(to: ["old_string": "a", "new_string": "b"])]]
        return calls.map { ($0.tool, adding(to: $0.input)) } + [("MultiEdit", inEdit)]
    }

    @Test("a field nothing else shows gets its own line, above any free text; without it there is none", arguments: [
        (ToolCase("Read", #"{"file_path":"a.txt"}"#), #""offset":10"#,
         "Read /Users/tester/work/proj/a.txt",
         "Read /Users/tester/work/proj/a.txt\noffset: 10"),
        (ToolCase("Glob", #"{"pattern":"**/*.swift","path":"src"}"#), #""limit":5"#,
         "Glob **/*.swift\nin /Users/tester/work/proj/src",
         "Glob **/*.swift\nin /Users/tester/work/proj/src\nlimit: 5"),
        (ToolCase("Grep", #"{"pattern":"TODO","glob":"*.swift","type":"swift"}"#), #""-i":true"#,
         "Grep TODO\nin /Users/tester/work/proj\nglob: *.swift\ntype: swift",
         "Grep TODO\nin /Users/tester/work/proj\nglob: *.swift\ntype: swift\n-i: true"),
        (ToolCase("Write", #"{"file_path":"a.txt","content":"hello"}"#), #""mode":"append""#,
         "Write /Users/tester/work/proj/a.txt\n> hello",
         "Write /Users/tester/work/proj/a.txt\nmode: \"append\"\n> hello"),
        (ToolCase("Edit", #"{"file_path":"a.txt","old_string":"a","new_string":"b","replace_all":false}"#),
         #""dry_run":false"#,
         "Edit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b",
         "Edit /Users/tester/work/proj/a.txt\ndry_run: false\n--- replace\n> a\n--- with\n> b"),
        (ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b"}]}"#),
         #""atomic":false"#,
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b",
         "MultiEdit /Users/tester/work/proj/a.txt\natomic: false\n--- replace\n> a\n--- with\n> b"),
        (ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","new_source":"print(1)","cell_id":"c1","edit_mode":"insert"}"#),
         #""cell_type":"markdown""#,
         "NotebookEdit /Users/tester/work/proj/n.ipynb\ninsert cell c1\n> print(1)",
         "NotebookEdit /Users/tester/work/proj/n.ipynb\ninsert cell c1\ncell_type: \"markdown\"\n> print(1)"),
        (ToolCase("apply_patch", #"{"command":"*** Begin Patch\n*** Update File: a.txt\n*** End Patch"}"#),
         #""justification":"tidy""#,
         "apply_patch /Users/tester/work/proj/a.txt\n> *** Begin Patch\n> *** Update File: a.txt\n> *** End Patch",
         "apply_patch /Users/tester/work/proj/a.txt\njustification: \"tidy\"\n> *** Begin Patch\n> *** Update File: a.txt\n> *** End Patch"),
    ])
    func everyField(_ call: ToolCase, _ extra: String, _ bare: String, _ full: String) {
        #expect(show(call.tool, call.input) == bare)
        let added = ToolCase(call.tool, "{\(extra)}").input
        #expect(!added.isEmpty)
        #expect(show(call.tool, call.input.merging(added) { _, new in new }) == full)
    }

    @Test("an extra field of one MultiEdit edit is under `--- edit` above that edit; the call's own go above all")
    func multiEditExtras() {
        func multi(first: [String: Any] = [:], second: [String: Any] = [:], call: [String: Any] = [:]) -> String? {
            let edits: [[String: Any]] = [
                ["old_string": "a", "new_string": "b"].merging(first) { _, new in new },
                ["old_string": "c", "new_string": "d"].merging(second) { _, new in new },
            ]
            return show("MultiEdit", ["file_path": "a.txt", "edits": edits].merging(call) { _, new in new })
        }
        let head = "MultiEdit \(root)/a.txt"
        let one = "\n--- replace\n> a\n--- with\n> b", two = "\n--- replace\n> c\n--- with\n> d"
        let own = "\n--- edit\nline: 3"
        #expect(multi() == head + one + two)
        #expect(multi(first: ["line": 3]) == head + own + one + two)
        #expect(multi(second: ["line": 3]) == head + one + own + two)
        #expect(multi(call: ["line": 3]) == head + "\nline: 3" + one + two)
        #expect(multi(first: ["line": 3], call: ["line": 3]) == head + "\nline: 3" + own + one + two)
        #expect(multi(first: ["file_path": "b.txt"], second: ["edits": [1]])
                == head + "\n--- edit\nfile_path: \"b.txt\"" + one + "\n--- edit\nedits: [1]" + two)
    }

    @Test("neither a key nor a value can start a line of its own", arguments: [
        "\n", "\r", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}",
    ])
    func noFakeLine(_ lineBreak: String) throws {
        let text = try #require(show("Read", ["file_path": "a.txt",
                                              "a\(lineBreak)--- with": "5\(lineBreak)--- replace"]))
        let lines = text.components(separatedBy: .newlines)
        #expect(lines.count == 2, "\(text.debugDescription)")
        #expect(lines.last?.hasPrefix("\"a") == true && lines.last?.hasSuffix("--- replace\"") == true)
    }

    @Test("a key that is not plain is written as a JSON string, and what JSON leaves as it is gets marked")
    func oddKeysAndValues() {
        func line(_ key: String, _ value: Any) -> String? {
            show("Read", ["file_path": "a.txt", key: value])?.components(separatedBy: "\n").last
        }
        #expect(line("head_limit-2", 1) == "head_limit-2: 1")
        #expect(line("-n", "a/b \"c\"") == #"-n: "a/b \"c\"""#)
        #expect(line("a: b", 1) == #""a: b": 1"#)
        #expect(line("", 1) == #""": 1"#)
        #expect(line("a\nb", "c\nd") == #""a\nb": "c\nd""#)
        // A Cyrillic letter that looks like `i` makes its word pass for ASCII, so the whole word is codes.
        let word = ["0022", "006C", "0456", "006D", "0069", "0074", "0022"].map(chip).joined()
        #expect(line("l\u{456}mit", 1) == "\(word): 1")
        #expect(line("x", "a\u{202E}b\u{200B}c\u{7F}d\u{2028}e")
                == "x: \"a\(chip("202E"))b\(chip("200B"))c\(chip("007F"))d\(chip("2028"))e\"")
        #expect(line("x", "\u{E0041}") == "x: \"\(chip("E0041"))\"")
        #expect(line("x\u{2066}", 1) == "\"x\(chip("2066"))\": 1")
        #expect(line("x", "café") == "x: \"café\"")
    }

    @Test("a nested value is written whole with sorted keys, and the lines are in key order")
    func nestedValues() {
        let input = ToolCase("Grep", #"""
            {"pattern":"x","path":"a.txt","output_mode":"content","-A":2,"multiline":true,
             "options":{"z":[1,"p/q\nr",false,null],"a":{}}}
            """#).input
        #expect(show("Grep", input) == "Grep x\nin \(root)/a.txt\n-A: 2\nmultiline: true\n"
                + #"options: {"a":{},"z":[1,"p/q\nr",false,null]}"# + "\noutput_mode: \"content\"")
    }

    @Test("a NotebookEdit cell_id or edit_mode that the header does not show gets its own line")
    func notebookHeader() {
        #expect(show("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "x",
                                      "cell_id": 7, "edit_mode": ["delete"]])
                == "NotebookEdit \(root)/n.ipynb\nreplace cell ?\ncell_id: 7\nedit_mode: [\"delete\"]\n> x")
    }

    @Test("a NotebookEdit header writes the tool's own modes, and any other word or a `?` cell is refused")
    func notebookHeaderWords() {
        func input(_ extra: [String: Any]) -> [String: Any] {
            ["notebook_path": "n.ipynb", "new_source": "x"].merging(extra) { _, new in new }
        }
        for mode in ["replace", "insert", "delete"] {
            #expect(show("NotebookEdit", input(["edit_mode": mode, "cell_id": "c1"]))
                    == "NotebookEdit \(root)/n.ipynb\n\(mode) cell c1\n> x", "\(mode)")
        }
        for mode in ["", "Replace", "replace cell a", "--- edit", "> x", "password:"] {
            #expect(verdict("NotebookEdit", input(["edit_mode": mode])) == .no(.malformed), "\(mode)")
        }
        #expect(verdict("NotebookEdit", input(["cell_id": "?"])) == .no(.malformed))
        #expect(show("NotebookEdit", input(["cell_id": "??"])) != nil)
    }

    @Test("apply_patch's working directory adds no line: it was checked to be the project folder")
    func patchDirectory() {
        let bare = "apply_patch \(root)/a.txt\n" + quoted(patch)
        for key in ["workdir", "cwd"] {
            #expect(show("apply_patch", ["command": patch, key: root]) == bare, "\(key)")
        }
    }

    @Test("an extra field that takes a request over the size limit makes it Mac-only")
    func overTheLimit() {
        for call in calls { #expect(show(call.tool, call.input) != nil, "\(call.tool)") }
        for call in calls(adding: ["note": String(repeating: "x", count: 3_000)]) {
            #expect(verdict(call.tool, call.input) == .no(.tooLarge), "\(call.tool)")
        }
    }

    @Test("a secret in an extra field keeps the request on the Mac, however JSON would write it")
    func secretInExtraField() {
        let key = "sk-" + String(repeating: "a1b2", count: 6)
        let extras: [[String: Any]] = [
            ["note": key],
            ["password": "hunter2"],
            // Written as JSON, each of these no longer matches its rule.
            ["note": "first line\n\(key)"],
            ["note": "id\tAKIA" + String(repeating: "Q", count: 16)],
            ["note": #"{"password": "hunter2"}"#],
            ["note": "--password\nhunter2"],
            ["env": ["A": ["x\n\(key)"]]],
            ["env": [["x\n\(key)": 1]]],
            ["x\n\(key)": true],
        ]
        for call in calls { #expect(show(call.tool, call.input) != nil, "\(call.tool)") }
        for extra in extras {
            for call in calls(adding: extra) {
                #expect(verdict(call.tool, call.input) == .no(.secret), "\(call.tool) \(extra)")
            }
        }
    }

    @Test("an extra field that cannot be written as JSON makes the request malformed")
    func unwritable() {
        let values: [Any] = [Double.nan, Double.infinity, Date(timeIntervalSince1970: 0), Data(),
                             ["a": Double.nan] as [String: Any]]
        for value in values {
            for call in calls(adding: ["extra": value]) {
                #expect(verdict(call.tool, call.input) == .no(.malformed), "\(call.tool) \(value)")
            }
        }
    }

    @Test("a refusal that stands without the extra field keeps its reason")
    func existingRefusalsComeFirst() {
        let extra: [String: Any] = ["a": Double.nan, "b": "sk-" + String(repeating: "a1b2", count: 6)]
        func refusal(_ tool: String, _ input: [String: Any]) -> Eligibility {
            verdict(tool, input.merging(extra) { _, new in new })
        }
        #expect(refusal("Read", ["file_path": ".ssh/config"]) == .no(.protectedPath))
        #expect(refusal("Write", ["file_path": "/etc/hosts", "content": "x"]) == .no(.outsideProject))
        #expect(refusal("Grep", ["pattern": "x", "glob": ".env"]) == .no(.protectedPath))
        #expect(refusal("apply_patch", ["command": patch, "workdir": "/tmp"]) == .no(.outsideProject))
    }
}

// MARK: - What the phone draws

/// A character the phone is shown by its code.
private func chip(_ code: String) -> String { "\u{2039}U+\(code)\u{203A}" }

/// Free text as the phone is shown it: every line of it after `> `.
private func quoted(_ text: String) -> String {
    text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
}

struct ApprovalShowTests {
    private let root = "/Users/tester/work/proj"

    private func verdict(_ tool: String, _ input: [String: Any], cwd: String = project,
                         title: String = "Fix the build") -> Eligibility {
        evaluate(request(tool, input, cwd: cwd, agent: tool == "apply_patch" ? "codex" : "claude", title: title),
                 config(net: true))
    }

    private func show(_ tool: String, _ input: [String: Any]) -> String? {
        guard case .eligible(_, let text) = verdict(tool, input) else { return nil }
        return text
    }

    /// `value` in each place a request carries text, one call per place.
    private func placements(_ value: String) -> [(place: String, tool: String, input: [String: Any])] {
        let edit: [String: Any] = ["old_string": "a", "new_string": "b"]
        return [
            ("content", "Write", ["file_path": "a.txt", "content": value]),
            ("old_string", "Edit", ["file_path": "a.txt", "old_string": value, "new_string": "b"]),
            ("new_string", "Edit", ["file_path": "a.txt", "old_string": "a", "new_string": value]),
            ("second edit", "MultiEdit",
             ["file_path": "a.txt", "edits": [edit, ["old_string": "c", "new_string": value]]]),
            ("new_source", "NotebookEdit", ["notebook_path": "n.ipynb", "new_source": value]),
            ("cell_id", "NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "x", "cell_id": value]),
            ("patch", "apply_patch",
             ["command": "*** Begin Patch\n*** Update File: a.txt\n+\(value)\n*** End Patch"]),
            ("file_path", "Read", ["file_path": value]),
            ("pattern", "Glob", ["pattern": value]),
            ("pattern", "Grep", ["pattern": value]),
            ("glob", "Grep", ["pattern": "x", "glob": value]),
            ("type", "Grep", ["pattern": "x", "type": value]),
            ("url", "WebFetch", ["url": "https://x.test/?q=\(value)"]),
            ("prompt", "WebFetch", ["url": "https://x.test/", "prompt": value]),
            ("query", "WebSearch", ["query": value]),
            ("extra value", "Read", ["file_path": "a.txt", "note": value]),
            ("extra key", "Read", ["file_path": "a.txt", value: 1]),
        ]
    }

    @Test("each tool's text is laid out with every line of free text after `> `", arguments: [
        (ToolCase("Write", #"{"file_path":"a.txt","content":"\tcaf\u00e9 e\u0301 \u65e5\nlimit: 5\n"}"#),
         "Write /Users/tester/work/proj/a.txt\n> \tcaf\u{E9} e\u{301} \u{65E5}\n> limit: 5\n> "),
        (ToolCase("Edit", #"{"file_path":"a.txt","old_string":"\told","new_string":"\tnew\n","replace_all":true}"#),
         "Edit /Users/tester/work/proj/a.txt\n--- replace (every occurrence)\n> \told\n--- with\n> \tnew\n> "),
        (ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b"},{"old_string":"c","new_string":"d","replace_all":true}]}"#),
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n--- replace (every occurrence)\n> c\n--- with\n> d"),
        (ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","new_source":"x\n\ty"}"#),
         "NotebookEdit /Users/tester/work/proj/n.ipynb\nreplace cell ?\n> x\n> \ty"),
        (ToolCase("apply_patch", #"{"command":["*** Begin Patch","*** Update File: a.txt","@@","-\told","+\tnew","*** End Patch"]}"#),
         "apply_patch /Users/tester/work/proj/a.txt\n> *** Begin Patch\n> *** Update File: a.txt\n> @@\n> -\told\n> +\tnew\n> *** End Patch"),
        (ToolCase("Read", #"{"file_path":"src/caf\u00e9.swift"}"#),
         "Read /Users/tester/work/proj/src/caf\u{E9}.swift"),
        (ToolCase("Glob", #"{"pattern":"src/**/*.swift"}"#),
         "Glob src/**/*.swift\nin /Users/tester/work/proj"),
        (ToolCase("Grep", #"{"pattern":"a\\s+b","path":"src","glob":"*.swift","type":"swift"}"#),
         "Grep a\\s+b\nin /Users/tester/work/proj/src\nglob: *.swift\ntype: swift"),
        (ToolCase("WebFetch", #"{"url":"https://x.test/a/b","prompt":"two\nlines\tand \"caf\u00e9\""}"#),
         "WebFetch\n{\n  \"prompt\" : \"two\\nlines\\tand \\\"caf\u{E9}\\\"\",\n  \"url\" : \"https://x.test/a/b\"\n}"),
        (ToolCase("WebSearch", #"{"query":"swift","allowed_domains":["a.test","b.test"]}"#),
         "WebSearch\n{\n  \"allowed_domains\" : [\n    \"a.test\",\n    \"b.test\"\n  ],\n  \"query\" : \"swift\"\n}"),
    ])
    func layout(_ call: ToolCase, _ expected: String) throws {
        let text = try #require(show(call.tool, call.input))
        // By bytes: `==` on strings takes two spellings of one letter for the same text.
        #expect(Array(text.utf8) == Array(expected.utf8), "\(text.debugDescription)")
    }

    @Test("blank lines, line ends, empty strings and a text that starts `> ` are all quoted line by line", arguments: [
        ("", "> "),
        ("a", "> a"),
        ("a\n", "> a\n> "),
        ("\n\n", "> \n> \n> "),
        ("a\n\nb", "> a\n> \n> b"),
        ("a\r\nb\r\n", "> a\u{2039}U+000D\u{203A}\n> b\u{2039}U+000D\u{203A}\n> "),
        ("\r", "> \u{2039}U+000D\u{203A}"),
        ("> a\n>b", "> > a\n> >b"),
    ])
    func lineByLine(_ text: String, _ drawn: String) {
        #expect(show("Write", ["file_path": "a.txt", "content": text]) == "Write \(root)/a.txt\n\(drawn)")
        #expect(show("Edit", ["file_path": "a.txt", "old_string": text, "new_string": text])
                == "Edit \(root)/a.txt\n--- replace\n\(drawn)\n--- with\n\(drawn)")
        #expect(show("MultiEdit", ["file_path": "a.txt", "edits": [["old_string": text, "new_string": "b"]]])
                == "MultiEdit \(root)/a.txt\n--- replace\n\(drawn)\n--- with\n> b")
        #expect(show("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": text])
                == "NotebookEdit \(root)/n.ipynb\nreplace cell ?\n\(drawn)")
        #expect(show("apply_patch", ["command": "*** Update File: a.txt\n\(text)"])
                == "apply_patch \(root)/a.txt\n> *** Update File: a.txt\n\(drawn)")
    }

    @Test("free text that imitates one of Bellhop's lines is quoted, wherever it is in the text", arguments: [
        "limit: 5", "\"a b\": 1", "--- content", "--- source", "--- patch", "--- edit", "--- replace",
        "--- replace (every occurrence)", "--- with", "Write /etc/hosts", "Edit /etc/hosts", "MultiEdit /etc/hosts",
        "NotebookEdit /etc/hosts", "apply_patch /etc/hosts", "replace cell ?", "in /etc", "glob: *",
    ])
    func textThatImitatesBellhop(_ line: String) {
        for text in ["\(line)\nb\nc", "a\n\(line)\nc", "a\nb\n\(line)"] {
            let drawn = quoted(text)
            #expect(show("Write", ["file_path": "a.txt", "content": text]) == "Write \(root)/a.txt\n\(drawn)")
            #expect(show("Edit", ["file_path": "a.txt", "old_string": text, "new_string": "b"])
                    == "Edit \(root)/a.txt\n--- replace\n\(drawn)\n--- with\n> b")
            #expect(show("Edit", ["file_path": "a.txt", "old_string": "a", "new_string": text])
                    == "Edit \(root)/a.txt\n--- replace\n> a\n--- with\n\(drawn)")
            let edit = ["old_string": text, "new_string": text]
            let block = "\n--- replace\n\(drawn)\n--- with\n\(drawn)"
            #expect(show("MultiEdit", ["file_path": "a.txt", "edits": [edit, edit]])
                    == "MultiEdit \(root)/a.txt\(block)\(block)")
            #expect(show("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": text])
                    == "NotebookEdit \(root)/n.ipynb\nreplace cell ?\n\(drawn)")
            #expect(show("apply_patch", ["command": "*** Update File: a.txt\n\(text)"])
                    == "apply_patch \(root)/a.txt\n> *** Update File: a.txt\n\(drawn)")
        }
    }

    @Test("two requests that differ in where their lines come from read differently", arguments: [
        (ToolCase("Write", #"{"file_path":"a.txt","content":"hello","limit":5}"#),
         ToolCase("Write", #"{"file_path":"a.txt","content":"limit: 5\n--- content\nhello"}"#),
         "Write /Users/tester/work/proj/a.txt\nlimit: 5\n> hello",
         "Write /Users/tester/work/proj/a.txt\n> limit: 5\n> --- content\n> hello"),
        (ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","new_source":"x","limit":5}"#),
         ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","new_source":"limit: 5\n--- source\nx"}"#),
         "NotebookEdit /Users/tester/work/proj/n.ipynb\nreplace cell ?\nlimit: 5\n> x",
         "NotebookEdit /Users/tester/work/proj/n.ipynb\nreplace cell ?\n> limit: 5\n> --- source\n> x"),
        (ToolCase("apply_patch", #"{"command":"*** Update File: a.txt","limit":5}"#),
         ToolCase("apply_patch", #"{"command":"limit: 5\n--- patch\n*** Update File: a.txt"}"#),
         "apply_patch /Users/tester/work/proj/a.txt\nlimit: 5\n> *** Update File: a.txt",
         "apply_patch /Users/tester/work/proj/a.txt\n> limit: 5\n> --- patch\n> *** Update File: a.txt"),
        (ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b"},{"old_string":"c","new_string":"d","line":3}]}"#),
         ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b\nline: 3"},{"old_string":"c","new_string":"d"}]}"#),
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n--- edit\nline: 3\n--- replace\n> c\n--- with\n> d",
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n> line: 3\n--- replace\n> c\n--- with\n> d"),
        (ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b"},{"old_string":"c","new_string":"d"}]}"#),
         ToolCase("MultiEdit", #"{"file_path":"a.txt","edits":[{"old_string":"a","new_string":"b\n--- replace\nc\n--- with\nd"}]}"#),
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n--- replace\n> c\n--- with\n> d",
         "MultiEdit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n> --- replace\n> c\n> --- with\n> d"),
        (ToolCase("Edit", #"{"file_path":"a.txt","old_string":"a\n--- with\nb","new_string":"c"}"#),
         ToolCase("Edit", #"{"file_path":"a.txt","old_string":"a","new_string":"b\n--- with\nc"}"#),
         "Edit /Users/tester/work/proj/a.txt\n--- replace\n> a\n> --- with\n> b\n--- with\n> c",
         "Edit /Users/tester/work/proj/a.txt\n--- replace\n> a\n--- with\n> b\n> --- with\n> c"),
    ])
    func imitation(_ first: ToolCase, _ second: ToolCase, _ drawnFirst: String, _ drawnSecond: String) {
        #expect(show(first.tool, first.input) == drawnFirst)
        #expect(show(second.tool, second.input) == drawnSecond)
    }

    /// What the phone is shown for `value` in each kind of place: the text that holds it, or the title or
    /// folder name it was screened with.
    private func written(_ value: String) -> (free: String?, field: String?, path: String?, pattern: String?,
                                              url: String?, title: String?, place: String?) {
        func screen(cwd: String = project, title: String = "Fix the build") -> (place: String?, title: String?) {
            let req = request("Read", ["file_path": "a.txt"], cwd: cwd, title: title)
            let screened = ApprovalPolicy.screen(request: req, config: config(), away: true, home: home,
                                                 resolve: fakeResolve(), isDirectory: { _ in true })
            return (screened.place, screened.title)
        }
        return (show("Write", ["file_path": "a.txt", "content": value]),
                show("Read", ["file_path": "a.txt", "note": value]),
                show("Read", ["file_path": value]),
                show("Glob", ["pattern": value]),
                show("WebFetch", ["url": "https://x.test/\(value)"]),
                screen(title: value).title,
                screen(cwd: "/Users/tester/work/\(value)").place)
    }

    private func expectWritten(_ value: String, as drawn: String, _ location: SourceLocation = #_sourceLocation) {
        let got = written(value)
        #expect(got.free == "Write \(root)/a.txt\n> \(drawn)", sourceLocation: location)
        #expect(got.field == "Read \(root)/a.txt\nnote: \"\(drawn)\"", sourceLocation: location)
        #expect(got.path == "Read \(root)/\(drawn)", sourceLocation: location)
        #expect(got.pattern == "Glob \(drawn)\nin \(root)", sourceLocation: location)
        #expect(got.url == "WebFetch\n{\n  \"url\" : \"https://x.test/\(drawn)\"\n}", sourceLocation: location)
        #expect(got.title == drawn, sourceLocation: location)
        #expect(got.place == drawn, sourceLocation: location)
    }

    @Test("a character the Mac's card escapes is written with its code, in every value of a request", arguments: [
        ("\u{34F}", "034F"), ("\u{115F}", "115F"), ("\u{3164}", "3164"), ("\u{FFA0}", "FFA0"),
        ("\u{2800}", "2800"), ("\u{FE0F}", "FE0F"), ("\u{E0100}", "E0100"), ("\u{180B}", "180B"),
        ("\u{A0}", "00A0"), ("\u{2003}", "2003"), ("\u{3000}", "3000"), ("\u{E000}", "E000"),
        ("\u{202E}", "202E"), ("\u{FFF9}", "FFF9"), ("\u{435}", "0435"), ("\u{5E9}", "05E9"),
        ("\u{1F600}", "1F600"), ("\u{2019}", "2019"),
    ])
    func escapedEverywhere(_ character: String, _ code: String) {
        expectWritten("a \(character) b", as: "a \(chip(code)) b")
    }

    @Test("a typed mark is itself written with codes, so it cannot pass for one")
    func typedMark() {
        expectWritten("a \u{2039}U+202E\u{203A} b", as: "a \(chip("2039"))U+202E\(chip("203A")) b")
    }

    @Test("plain ASCII, an accented letter and Japanese text are written as they are")
    func drawnAsItself() {
        let value = "a ~ caf\u{E9} \u{65E5}\u{672C}\u{8A9E} b"
        expectWritten(value, as: value)
    }

    @Test("a `command` patch and a `query` search show the letters outside ASCII, save what can pass for ASCII")
    func commandAndQueryKeys() {
        // The Cyrillic р and е pass for `p` and `e`, and its а makes the whole of `pаy` pass for ASCII.
        let value = "caf\u{E9} p\u{430}y \u{6771}\u{4EAC} \u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}"
        let drawn = "caf\u{E9} \(chip("0070"))\(chip("0430"))\(chip("0079")) \u{6771}\u{4EAC} "
            + "\u{41F}\(chip("0440"))\u{438}\u{432}\(chip("0435"))\u{442}"
        let patch = "*** Update File: a.txt\n+\(value)"
        #expect(show("apply_patch", ["command": patch])
                == "apply_patch \(root)/a.txt\n> *** Update File: a.txt\n> +\(drawn)")
        #expect(show("WebSearch", ["query": value]) == "WebSearch\n{\n  \"query\" : \"\(drawn)\"\n}")
        for (tool, input) in [("apply_patch", ["command": patch]), ("WebSearch", ["query": value])] {
            let req = request(tool, input, cwd: "/Users/tester/work/\(value)", title: value)
            let screened = ApprovalPolicy.screen(request: req, config: config(net: true), away: true, home: home,
                                                 resolve: fakeResolve(), isDirectory: { _ in true })
            #expect(screened.title == drawn && screened.place == drawn, "\(tool)")
        }
    }

    @Test("the title is cut to 40 characters and then written, and the size counts what is written")
    func titleAndFolderAsWritten() {
        func screened(_ title: String) -> String? {
            ApprovalPolicy.screen(request: request("Read", ["file_path": "a.txt"], title: title), config: config(),
                                  away: true, home: home, resolve: fakeResolve(), isDirectory: { _ in true }).title
        }
        let start = String(repeating: "t", count: 39)
        #expect(screened(start + "\u{202E}tail") == start + chip("202E"))
        let marked = String(repeating: "\u{200B}", count: 40), plain = String(repeating: "t", count: 40)
        func bytes(_ title: String, _ folder: String) -> Int {
            ApprovalPolicy.detailBytes(.edit, "x", request("Write", nil, title: title), folder: folder)
        }
        let growth = chip("200B").utf8.count - 1
        #expect(bytes(marked, "proj") - bytes(plain, "proj") == 40 * growth)
        #expect(bytes(plain, "p\u{200B}") - bytes(plain, "pr") == growth)
    }

    @Test("the size is tested before the secret rules")
    func sizeBeforeSecrets() {
        let key = "sk-" + String(repeating: "a1b2", count: 6)
        #expect(verdict("Write", ["file_path": "a.txt", "content": key]) == .no(.secret))
        #expect(verdict("Write", ["file_path": "a.txt", "content": key + String(repeating: " x", count: 2_000)])
                == .no(.tooLarge))
    }

    @Test("a hidden character does not carry a split secret past the rules", arguments: [
        "\u{AD}", "\u{200B}", "\u{200D}", "\u{202E}", "\u{2066}", "\u{FEFF}", "\u{E0041}",
    ])
    func splitSecret(_ hidden: String) {
        let split = "sk-a1b2a1b2" + hidden + "a1b2a1b2a1b2a1b2"
        #expect(Redactor.scrub(split).hits == 0, "the rules alone must not see it")
        for call in placements(split) {
            #expect(verdict(call.tool, call.input) == .no(.secret), "\(call.tool) \(call.place)")
        }
        for call in placements("zero" + hidden + "width") {
            #expect(show(call.tool, call.input) != nil, "\(call.tool) \(call.place)")
        }
    }

    @Test("a title or folder name with a split keyword keeps the request on the Mac")
    func splitKeywordAroundTheText() {
        let input: [String: Any] = ["file_path": "a.txt"]
        let split = "pass\u{200B}word=hunter2x"
        #expect(Redactor.scrub(split).hits == 0, "the rules alone must not see it")
        #expect(verdict("Read", input, title: split) == .no(.secret))
        #expect(verdict("Read", input, cwd: "/Users/tester/work/\(split)") == .no(.secret))
        #expect(verdict("Read", input, title: "pass\u{200B}ing tests") != .no(.secret))
        #expect(verdict("Read", input, cwd: "/Users/tester/work/pro\u{200B}j") != .no(.secret))
    }

    @Test("a secret that JSON escaping hides in a net request keeps it on the Mac")
    func secretInEscapedNetString() {
        let key = "sk-" + String(repeating: "a1b2", count: 6)
        let inputs: [[String: Any]] = [
            ["prompt": "first line\n\(key)"],
            ["prompt": "id\tAKIA" + String(repeating: "Q", count: 16)],
            ["prompt": #"{"password": "hunter2"}"#],
            ["query": "--password\nhunter2"],
            ["options": ["a": ["x\n\(key)"]]],
            ["x\n\(key)": true],
        ]
        for input in inputs {
            #expect(verdict("WebFetch", input) == .no(.secret), "\(input)")
            #expect(verdict("WebSearch", input) == .no(.secret), "\(input)")
        }
        #expect(show("WebFetch", ["url": "https://x.test/", "prompt": "first line\nsecond"]) != nil)
        #expect(show("WebSearch", ["query": #"{"user": "hunter2"}"#]) != nil)
    }

    @Test("field lines do not part a header from the text a rule reads together with it", arguments: [
        (ToolCase("Write", #"{"file_path":"a -u","content":"bob:pw12345"}"#), "hello"),
        (ToolCase("NotebookEdit", #"{"notebook_path":"n.ipynb","cell_id":"-u","new_source":"bob:pw12345"}"#), "hello"),
        (ToolCase("apply_patch", #"{"command":"bob:pw12345\n*** Update File: a -u"}"#), "hello"),
    ])
    func secretAcrossHeaderAndText(_ call: ToolCase, _ extra: String) {
        #expect(verdict(call.tool, call.input) == .no(.secret))
        #expect(verdict(call.tool, call.input.merging(["limit": extra]) { _, new in new }) == .no(.secret))
        let harmless = call.json.replacingOccurrences(of: "bob:pw12345", with: "bob")
        let input = ToolCase(call.tool, harmless).input.merging(["limit": extra]) { _, new in new }
        #expect(show(call.tool, input) != nil, "\(harmless)")
    }

    @Test("a hidden character is written with its code", arguments: [
        ("\u{0}", "0000"), ("\u{7}", "0007"), ("\u{B}", "000B"), ("\u{C}", "000C"), ("\r", "000D"),
        ("\u{1B}", "001B"), ("\u{7F}", "007F"), ("\u{85}", "0085"), ("\u{AD}", "00AD"), ("\u{61C}", "061C"),
        ("\u{200B}", "200B"), ("\u{200F}", "200F"), ("\u{2028}", "2028"), ("\u{2029}", "2029"),
        ("\u{202A}", "202A"), ("\u{202E}", "202E"), ("\u{2066}", "2066"), ("\u{2069}", "2069"),
        ("\u{FEFF}", "FEFF"), ("\u{E0041}", "E0041"),
    ])
    func everyHiddenCharacter(_ hidden: String, _ code: String) {
        #expect(show("Write", ["file_path": "a.txt", "content": "a\(hidden)b"])
                == "Write \(root)/a.txt\n> a\(chip(code))b")
    }

    @Test("free text keeps its newlines and tabs, and marks a carriage return and a direction override")
    func freeText() {
        let value = "\tone\r\ntwo \u{202E}owt\n"
        let drawn = "> \tone\(chip("000D"))\n> two \(chip("202E"))owt\n> "
        let pair: [String: Any] = ["old_string": value, "new_string": value]
        let replaced = "\n--- replace\n\(drawn)\n--- with\n\(drawn)"
        #expect(show("Write", ["file_path": "a.txt", "content": value]) == "Write \(root)/a.txt\n\(drawn)")
        #expect(show("Edit", pair.merging(["file_path": "a.txt"]) { _, new in new })
                == "Edit \(root)/a.txt\(replaced)")
        #expect(show("MultiEdit", ["file_path": "a.txt", "edits": [pair, pair]])
                == "MultiEdit \(root)/a.txt\(replaced)\(replaced)")
        #expect(show("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": value])
                == "NotebookEdit \(root)/n.ipynb\nreplace cell ?\n\(drawn)")
        let cr = chip("000D")
        #expect(show("apply_patch", ["command": "*** Begin Patch\r\n*** Update File: a.txt\r\n+\(value)*** End Patch"])
                == "apply_patch \(root)/a.txt\n> *** Begin Patch\(cr)\n> *** Update File: a.txt\(cr)\n"
                + "> +\tone\(cr)\n> two \(chip("202E"))owt\n> *** End Patch")
    }

    @Test("a one-line value cannot break or reorder its line: a newline or tab there is marked too")
    func oneLineValues() {
        let value = "a\n\t\u{202E}b"
        let drawn = "a\(chip("000A"))\(chip("0009"))\(chip("202E"))b"
        func check(_ tool: String, _ input: [String: Any], _ expected: String,
                   _ location: SourceLocation = #_sourceLocation) {
            #expect(show(tool, input) == expected, sourceLocation: location)
        }
        check("Read", ["file_path": value], "Read \(root)/\(drawn)")
        check("Write", ["file_path": value, "content": "x"], "Write \(root)/\(drawn)\n> x")
        check("Edit", ["file_path": value, "old_string": "a", "new_string": "b"],
              "Edit \(root)/\(drawn)\n--- replace\n> a\n--- with\n> b")
        check("MultiEdit", ["file_path": value, "edits": [["old_string": "a", "new_string": "b"]]],
              "MultiEdit \(root)/\(drawn)\n--- replace\n> a\n--- with\n> b")
        check("NotebookEdit", ["notebook_path": value, "new_source": "x"],
              "NotebookEdit \(root)/\(drawn)\nreplace cell ?\n> x")
        check("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "x", "cell_id": value],
              "NotebookEdit \(root)/n.ipynb\nreplace cell \(drawn)\n> x")
        check("Glob", ["pattern": value], "Glob \(drawn)\nin \(root)")
        check("Glob", ["pattern": "*", "path": value], "Glob *\nin \(root)/\(drawn)")
        check("Grep", ["pattern": value, "path": value], "Grep \(drawn)\nin \(root)/\(drawn)")
        check("Grep", ["pattern": "x", "glob": value, "type": value],
              "Grep x\nin \(root)\nglob: \(drawn)\ntype: \(drawn)")
    }

    @Test("an apply_patch target is marked in the header and in the patch")
    func patchTarget() {
        for (hidden, code) in [("\u{202E}", "202E"), ("\u{2028}", "2028")] {
            let drawn = "a\(chip(code))b"
            #expect(show("apply_patch", ["command": "*** Update File: a\(hidden)b"])
                    == "apply_patch \(root)/\(drawn)\n> *** Update File: \(drawn)", "\(code)")
        }
    }

    @Test("a net request keeps the lines of its JSON and marks what JSON leaves as it is")
    func netMarks() {
        let input: [String: Any] = ["url": "https://x.test/\u{202E}gpj.exe", "prompt": "a\nb\u{7F}\u{200B}"]
        let json = "{\n  \"prompt\" : \"a\\nb\(chip("007F"))\(chip("200B"))\",\n"
            + "  \"url\" : \"https://x.test/\(chip("202E"))gpj.exe\"\n}"
        #expect(show("WebFetch", input) == "WebFetch\n" + json)
        #expect(show("WebSearch", ["query": "a\u{2066}b"])
                == "WebSearch\n{\n  \"query\" : \"a\(chip("2066"))b\"\n}")
    }

    @Test("the size limit counts the marked text: the same bytes in visible characters still fit")
    func marksCountToTheSize() {
        let visible = String(repeating: "\u{4E00}", count: 300)
        let hidden = String(repeating: "\u{200B}", count: 300)
        #expect(visible.utf8.count == hidden.utf8.count)
        for call in placements(visible) {
            #expect(show(call.tool, call.input) != nil, "\(call.tool) \(call.place)")
        }
        for call in placements(hidden) {
            #expect(verdict(call.tool, call.input) == .no(.tooLarge), "\(call.tool) \(call.place)")
        }
    }

    @Test("the largest request that fits is the one measured as the phone draws it")
    func markedBoundary() {
        func input(_ count: Int) -> [String: Any] {
            ["file_path": "a.txt", "content": String(repeating: "\u{200B}", count: count)]
        }
        var lo = 0, hi = 800
        while lo < hi {  // find the largest content that still fits
            let mid = (lo + hi + 1) / 2
            if show("Write", input(mid)) != nil { lo = mid } else { hi = mid - 1 }
        }
        let drawn = "Write \(root)/a.txt\n> " + String(repeating: chip("200B"), count: lo)
        #expect(show("Write", input(lo)) == drawn)
        #expect(ApprovalPolicy.detailBytes(.edit, drawn, request("Write", nil), folder: "proj")
                <= RequestDetail.maxPlaintext)
        #expect(verdict("Write", input(lo + 1)) == .no(.tooLarge))
        #expect(lo > 100 && lo < 250)
    }

    @Test("what decides eligibility reads the values as they are, not as they are marked")
    func checksReadRawValues() {
        #expect(verdict("Grep", ["pattern": "a\u{0}"]) == .no(.malformed))
        #expect(verdict("Glob", ["pattern": "a\u{0}"]) == .no(.malformed))
        #expect(verdict("Grep", ["pattern": "x", "glob": "a\u{0}"]) == .no(.malformed))
        #expect(verdict("Grep", ["pattern": "x", "type": "a\u{0}"]) == .no(.malformed))
        #expect(verdict("apply_patch", ["command": "*** Update File: a\u{7}b"]) == .no(.malformed))
        #expect(show("Read", ["file_path": "a\u{0}"]) == nil)
        #expect(show("Write", ["file_path": "a\u{0}", "content": "x"]) == nil)
    }

    // MARK: Blanks that end a line

    @Test("a space that ends a one-line value is written as a code, wherever the value stands")
    func spaceEndingAValue() {
        let space = chip("0020")
        func check(_ tool: String, _ input: [String: Any], _ expected: String,
                   _ location: SourceLocation = #_sourceLocation) {
            #expect(show(tool, input) == expected, sourceLocation: location)
        }
        check("Write", ["file_path": "a.txt ", "content": "x"], "Write \(root)/a.txt\(space)\n> x")
        check("Write", ["file_path": "a.txt", "content": "x"], "Write \(root)/a.txt\n> x")
        check("Read", ["file_path": "a.txt  "], "Read \(root)/a.txt\(space)\(space)")
        check("Read", ["file_path": " my  notes.txt"], "Read \(root)/ my  notes.txt")
        check("Grep", ["pattern": "TODO "], "Grep TODO\(space)\nin \(root)")
        check("Grep", ["pattern": "  a  b "], "Grep   a  b\(space)\nin \(root)")
        check("Grep", ["pattern": " "], "Grep \(space)\nin \(root)")
        check("Grep", ["pattern": "a \t"], "Grep a \(chip("0009"))\nin \(root)")
        check("Grep", ["pattern": "x", "path": "src ", "glob": "*.swift ", "type": "swift "],
              "Grep x\nin \(root)/src\(space)\nglob: *.swift\(space)\ntype: swift\(space)")
        check("Glob", ["pattern": "*.swift "], "Glob *.swift\(space)\nin \(root)")
        check("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "x", "cell_id": "c1 "],
              "NotebookEdit \(root)/n.ipynb\nreplace cell c1\(space)\n> x")
        check("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "x", "cell_id": "c 1"],
              "NotebookEdit \(root)/n.ipynb\nreplace cell c 1\n> x")
        // A JSON string ends in its quote, so its spaces need no code.
        check("Read", ["file_path": "a.txt", "note": "a "], "Read \(root)/a.txt\nnote: \"a \"")
        check("WebSearch", ["query": "a "], "WebSearch\n{\n  \"query\" : \"a \"\n}")
        #expect(verdict("Glob", ["pattern": "*"], cwd: "/Users/tester/work/proj ")
                == .eligible(.read, "Glob *\nin /Users/tester/work/proj\(space)"))
    }

    @Test("each apply_patch path shows its own trailing space, before the comma too")
    func patchPathEndingInASpace() {
        let patch = "*** Update File: link\n*** Update File: b.txt"
        let got = evaluate(request("apply_patch", ["command": patch], agent: "codex"),
                           links: ["\(root)/link": "\(root)/a "])
        #expect(got == .eligible(.edit, "apply_patch \(root)/a\(chip("0020")), \(root)/b.txt\n"
                                 + "> *** Update File: link\n> *** Update File: b.txt"))
    }

    @Test("in free text the blanks that end a line are written as codes, and every other blank stays", arguments: [
        ("a ", "> a\(chip("0020"))"),
        ("a   ", "> a\(chip("0020"))\(chip("0020"))\(chip("0020"))"),
        ("a\t", "> a\(chip("0009"))"),
        ("a \t ", "> a\(chip("0020"))\(chip("0009"))\(chip("0020"))"),
        ("a \nb\t\n", "> a\(chip("0020"))\n> b\(chip("0009"))\n> "),
        ("   ", "> \(chip("0020"))\(chip("0020"))\(chip("0020"))"),
        ("\t\n \n\nx", "> \(chip("0009"))\n> \(chip("0020"))\n> \n> x"),
        ("a \tb", "> a \tb"),
        ("\t\ta  b\tc", "> \t\ta  b\tc"),
        ("  a \t b ", "> " + "  a \t b\(chip("0020"))"),
        ("a \r", "> a \(chip("000D"))"),
        ("a\r ", "> a\(chip("000D"))\(chip("0020"))"),
    ])
    func blanksEndingALine(_ text: String, _ drawn: String) {
        #expect(show("Write", ["file_path": "a.txt", "content": text]) == "Write \(root)/a.txt\n\(drawn)")
        #expect(show("Edit", ["file_path": "a.txt", "old_string": text, "new_string": text])
                == "Edit \(root)/a.txt\n--- replace\n\(drawn)\n--- with\n\(drawn)")
        #expect(show("MultiEdit", ["file_path": "a.txt", "edits": [["old_string": text, "new_string": "b"]]])
                == "MultiEdit \(root)/a.txt\n--- replace\n\(drawn)\n--- with\n> b")
        #expect(show("NotebookEdit", ["notebook_path": "n.ipynb", "new_source": text])
                == "NotebookEdit \(root)/n.ipynb\nreplace cell ?\n\(drawn)")
        #expect(show("apply_patch", ["command": "*** Update File: a.txt\n\(text)"])
                == "apply_patch \(root)/a.txt\n> *** Update File: a.txt\n\(drawn)")
    }

    @Test("the size limit counts the codes of trailing blanks")
    func trailingBlanksCountToTheSize() {
        let blanks = String(repeating: " \t", count: 150)
        #expect(ApprovalPolicy.detailBytes(.edit, "Write \(root)/a.txt\n> \(blanks)", request("Write", nil),
                                           folder: "proj") <= RequestDetail.maxPlaintext, "unmarked, it would fit")
        #expect(verdict("Write", ["file_path": "a.txt", "content": blanks]) == .no(.tooLarge))
        #expect(show("Write", ["file_path": "a.txt", "content": blanks + "x"])
                == "Write \(root)/a.txt\n> \(blanks)x")
        let spaces = String(repeating: " ", count: 300)
        #expect(verdict("Grep", ["pattern": spaces]) == .no(.tooLarge))
        #expect(show("Grep", ["pattern": spaces + "x"]) == "Grep \(spaces)x\nin \(root)")
    }

    @Test("the title's trailing spaces are dropped, and a folder name's are written as codes")
    func endsOfTitleAndFolder() {
        func screened(title: String = "t", cwd: String = project) -> (place: String?, title: String?) {
            let req = request("Read", ["file_path": "a.txt"], cwd: cwd, title: title)
            let out = ApprovalPolicy.screen(request: req, config: config(), away: true, home: home,
                                            resolve: fakeResolve(), isDirectory: { _ in true })
            return (out.place, out.title)
        }
        let start = String(repeating: "t", count: 38)
        #expect(screened(title: start + "t tail").title == start + "t")  // cut right after a space
        #expect(screened(title: start + "  tail").title == start)        // and after two
        #expect(screened(title: "Fix the build  ").title == "Fix the build")
        #expect(screened(title: "   ").title == "")
        #expect(screened(title: " Fix  the build").title == " Fix  the build")
        #expect(screened(title: "a\t ").title == "a\(chip("0009"))")
        #expect(screened(cwd: "/Users/tester/work/proj ").place == "proj\(chip("0020"))")
        #expect(screened(cwd: "/Users/tester/work/my proj").place == "my proj")
        func bytes(_ title: String) -> Int {
            ApprovalPolicy.detailBytes(.read, "x", request("Read", nil, title: title), folder: "proj")
        }
        #expect(bytes("t   ") == bytes("t"))
    }

    // MARK: Characters that draw nothing

    @Test("a default-ignorable character that is no format character does not carry a split secret past the rules",
          arguments: ["\u{34F}", "\u{3164}", "\u{FE0F}"])
    func splitByAnIgnorable(_ hidden: String) {
        let split = "sk-a1b2a1b2" + hidden + "a1b2a1b2a1b2a1b2"
        #expect(Redactor.scrub(split).hits == 0, "the text as it is must not show it")
        #expect(Redactor.scrub(Redactor.prepared(split)).hits == 0, "nor the prepared text")
        for call in placements(split) {
            #expect(verdict(call.tool, call.input) == .no(.secret), "\(call.tool) \(call.place)")
        }
        // Behind JSON's `\n`, only the unescaped string starts a token.
        #expect(verdict("WebFetch", ["url": "https://x.test/", "prompt": "first\n" + split]) == .no(.secret))
        #expect(verdict("Read", ["file_path": "a.txt", "note": "first\n" + split]) == .no(.secret))
        // A WebFetch writes neither the title nor the folder, so only their own readings can see them.
        let fetch: [String: Any] = ["url": "https://x.test/"]
        #expect(verdict("WebFetch", fetch, title: split) == .no(.secret))
        #expect(verdict("WebFetch", fetch, cwd: "/Users/tester/work/\(split)") == .no(.secret))
        #expect(verdict("WebFetch", fetch, title: "pass\(hidden)word=hunter2x") == .no(.secret))
        for call in placements("zero" + hidden + "width") {
            #expect(show(call.tool, call.input) != nil, "\(call.tool) \(call.place)")
        }
        #expect(verdict("WebFetch", fetch, cwd: "/Users/tester/work/pro\(hidden)j",
                        title: "pass\(hidden)ing tests") != .no(.secret))
    }

    @Test("ordinary text with emoji and variation selectors is still eligible")
    func emojiStaysEligible() {
        let value = "ok \u{2764}\u{FE0F} \u{1F469}\u{200D}\u{1F4BB} 1\u{FE0F}\u{20E3}"
        for call in placements(value) {
            #expect(show(call.tool, call.input) != nil, "\(call.tool) \(call.place)")
        }
        let got = verdict("WebFetch", ["url": "https://x.test/"], cwd: "/Users/tester/work/\(value)", title: value)
        guard case .eligible = got else { Issue.record("\(got)"); return }
    }
}

// MARK: - Project containment and protected paths

struct ApprovalPathTests {
    @Test("paths inside the project are eligible", arguments: [
        "a.swift", "./a.swift", "src/deep/er/a.swift", "\(project)/a.swift",
        "src/../a.swift",             // `..` that lands back inside
        "src/./x/../../a.swift",
    ])
    func inside(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }

    @Test("a path with `..` that lands back inside shows the clean path")
    func dotDotInside() {
        guard case .eligible(_, let show) = edit("src/../lib/a.swift") else { Issue.record("not eligible"); return }
        #expect(show.contains("Edit /Users/tester/work/proj/lib/a.swift\n"))
    }

    @Test("paths outside the project are refused", arguments: [
        "../outside", "../../etc/passwd", "/etc/passwd", "/Users/tester/work/other/a.swift",
        "/Users/tester/work/proj-evil/a.swift",  // shares a name prefix with the project
        "~/notes.txt", "~root/x", "/", "src/../../x",
    ])
    func outside(_ path: String) {
        #expect(edit(path) == .no(.outsideProject), "\(path)")
    }

    @Test("~ is the home directory, not the project")
    func tilde() {
        #expect(edit("~/work/proj/a.swift") == .eligible(.edit, "Edit /Users/tester/work/proj/a.swift\n--- replace\n> a\n--- with\n> b"))
    }

    @Test("a symlink inside the project that points out is refused")
    func symlinkOut() {
        let links = ["\(project)/link": "/etc/outside"]
        #expect(edit("link/file", links: links) == .no(.outsideProject))
        #expect(edit("link", links: links) == .no(.outsideProject))
        #expect(edit("\(project)/link/file", links: links) == .no(.outsideProject))
    }

    @Test("`..` after a symlink does not lead where the text suggests")
    func symlinkThenDotDot() {
        // link -> /etc/deep/dir, so link/../x is really /etc/deep/x, not project/x.
        let links = ["\(project)/link": "/etc/deep/dir"]
        #expect(edit("link/../x", links: links) == .no(.outsideProject))
    }

    @Test("a symlink that stays inside is fine, and the resolved path is shown")
    func symlinkIn() {
        let links = ["\(project)/alias": "\(project)/real"]
        guard case .eligible(_, let show) = edit("alias/a.swift", links: links) else { Issue.record("not eligible"); return }
        #expect(show.contains("Edit /Users/tester/work/proj/real/a.swift"))
    }

    @Test("a symlinked project root still works")
    func symlinkedRoot() {
        let links = ["/Users/tester/work": "/Volumes/data/work"]
        guard case .eligible(_, let show) = edit("a.swift", links: links) else { Issue.record("not eligible"); return }
        #expect(show.contains("/Volumes/data/work/proj/a.swift"))
        #expect(isEligible(edit("src/../a.swift", links: links)))
        #expect(edit("../x.swift", links: links) == .no(.outsideProject))
    }

    @Test("a symlink in the project that points at a protected folder is refused")
    func symlinkToProtected() {
        let links = ["\(project)/hooks": "\(project)/.git/hooks"]
        #expect(edit("hooks/pre-commit", links: links) == .no(.protectedPath))
    }

    @Test("a protected name that is itself a symlink to somewhere harmless is still refused")
    func protectedLexical() {
        let links = ["\(project)/.github": "\(project)/ci"]
        #expect(edit(".github/workflows/ci.yml", links: links) == .no(.protectedPath))
    }

    @Test("cwd that is too broad is refused", arguments: [
        "/", "/Users", "/Users/", "/Users/tester", "/Users/tester/", "/Users/tester/proj", "relative/dir", "",
        "/Users/tester/work/..", "/Users/tester/work/../../../",
    ])
    func badCwd(_ cwd: String) {
        #expect(edit("a.swift", cwd: cwd) == .no(.badCwd), "\(cwd)")
    }

    @Test("cwd whose real path is the home directory is refused")
    func badCwdViaSymlink() {
        #expect(edit("a.swift", cwd: "/tmp/linkhome", links: ["/tmp/linkhome": home]) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "/tmp/linkchild", links: ["/tmp/linkchild": "\(home)/proj"]) == .no(.badCwd))
    }

    @Test("a cwd above home is refused even when it is reached through a symlink")
    func ancestorViaSymlink() {
        #expect(edit("a.swift", cwd: "/tmp/up", links: ["/tmp/up": "/Users"]) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "/tmp/root", links: ["/tmp/root": "/"]) == .no(.badCwd))
        // A home that is itself a link: its real location counts as home too.
        let links = [home: "/Volumes/data/tester"]
        #expect(edit("a.swift", cwd: "/Volumes/data", links: links) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "/Volumes", links: links) == .no(.badCwd))
    }

    @Test("a sibling of an ancestor of home is fine")
    func notAnAncestor() {
        #expect(isEligible(edit("a.swift", cwd: "/Users/other/code/proj")))
        #expect(isEligible(edit("a.swift", cwd: "/Users/testerx/code/proj")))
        #expect(isEligible(edit("a.swift", cwd: "/opt/code/proj")))
    }

    @Test("home's Library and the other protected locations are protected whatever the project", arguments: [
        "/Users/tester/Library/Application Support/Proj", "/Users/tester/Library/Mobile Documents/x",
        "/Users/tester/library/Caches/x", "/Users/tester/.ssh/keys/x", "/Users/tester/.claude/projects/x",
        "/Users/tester/.codex/work/x", "/Users/tester/.gemini/antigravity-cli/x",
        "/Users/tester/.GEMINI/antigravity-cli/x", "/Users/tester/.agents/skills/x",
        "/Users/tester/.config/git", "/Users/tester/.oh-my-zsh/custom", "/Users/tester/.Kube/x",
    ])
    func projectInsideProtectedLocation(_ cwd: String) {
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Read", ["file_path": "a.swift"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
    }

    @Test("a project root inside a protected folder is refused, whatever it is asked for", arguments: [
        "/Users/tester/work/proj/.git", "/Users/tester/work/proj/.husky", "/Users/tester/work/proj/node_modules/.bin",
        "/Users/tester/work/proj/.GIT/hooks", "/Users/tester/work/proj/.config/mise",
    ])
    func projectRootInsideProtectedFolder(_ cwd: String) {
        #expect(edit("hooks/pre-commit", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Read", ["file_path": "a.swift"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Write", ["file_path": "a.swift", "content": "x"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
    }

    @Test("a project root that reaches a protected folder only through a symlink is refused")
    func projectRootProtectedViaSymlink() {
        let links = ["/Users/tester/work/hooks": "/Users/tester/work/proj/.git/hooks"]
        #expect(edit("pre-commit", cwd: "/Users/tester/work/hooks", links: links) == .no(.protectedPath))
    }

    /// The pair spans the root and the path below it, and a spelling the volume would fold.
    @Test("a pair of protected names that straddles the project root is refused", arguments: [
        ("/Users/tester/work/proj/.config", "mise/config.toml"), ("/Users/tester/work/proj/.config", "mise.toml"),
        ("/Users/tester/work/proj/.CONFIG", "Mise/x.toml"), ("/Users/tester/work/proj/node_modules", ".bin/tsc"),
        ("/Users/tester/work/proj/Node_Modules", ".BIN/x"), ("/Users/tester/work/proj/.config", "lefthook.yml"),
        ("/Users/tester/work/proj/.config", "lefthook/x.yml"), ("/Users/tester/work/proj/mise", "config.toml"),
        ("/Users/tester/work/proj/mise", "config.local.toml"), ("/Users/tester/work/proj/mise", "conf.d/x.toml"),
        ("/Users/tester/work/proj/MISE", "Tasks/build"), ("/Users/tester/work/proj/.config", "mise/conf.d/x.toml"),
        ("/Users/tester/work/proj/venv", "bin/activate"), ("/Users/tester/work/proj/Venv", "LIB/python3.12/x.py"),
        ("/Users/tester/work/proj/.config", ".lefthook-local.yml"), ("/Users/tester/work/proj", ".lefthook-local/x.sh"),
        ("/Users/tester/work/proj/.lefthook-local", "x.sh"),
    ])
    func pairAcrossTheRootBoundary(_ cwd: String, _ relative: String) {
        #expect(edit(relative, cwd: cwd) == .no(.protectedPath), "\(cwd) \(relative)")
        #expect(evaluate(request("Read", ["file_path": relative], cwd: cwd)) == .no(.protectedPath), "\(cwd) \(relative)")
        #expect(evaluate(request("Write", ["file_path": relative, "content": "x"], cwd: cwd)) == .no(.protectedPath),
                "\(cwd) \(relative)")
    }

    /// The relative parts are harmless alone, so only the full path in the spelling that holds the
    /// protected folder can refuse them.
    @Test("the pair is found in the resolved root and in the root as written")
    func pairAcrossTheRootBoundaryBothSpellings() {
        let work = "/Users/tester/work"
        // Written root is harmless; it resolves to the first half of the pair.
        for (resolved, relative) in [(".config", "mise/x.toml"), ("mise", "config.toml"), ("mise", "conf.d/x"),
                                     ("venv", "bin/x"), (".config", ".lefthook-local.yml")] {
            let links = ["\(work)/cfg": "\(work)/proj/\(resolved)"]
            #expect(edit(relative, cwd: "\(work)/cfg", links: links) == .no(.protectedPath), "\(resolved) \(relative)")
        }
        // Written root holds the first half of the pair; it resolves somewhere harmless.
        for (written, relative) in [(".config", "mise/x.toml"), ("mise", "config.toml"), ("mise", "conf.d/x"),
                                    ("venv", "lib/x"), ("node_modules", ".bin/x")] {
            let links = ["\(work)/proj/\(written)": "\(work)/real"]
            #expect(edit(relative, cwd: "\(work)/proj/\(written)", links: links) == .no(.protectedPath),
                    "\(written) \(relative)")
        }
    }

    @Test("a root and a path that only look like a pair are fine", arguments: [
        ("/Users/tester/work/proj/.config", "app/config.toml"), ("/Users/tester/work/proj/config", "mise/x.toml"),
        ("/Users/tester/work/proj/node_module", "pkg/x.js"), ("/Users/tester/work/proj/mise", "readme.md"),
        ("/Users/tester/work/proj/mise", "config.json"), ("/Users/tester/work/proj/.config", "app/lefthook.md"),
        ("/Users/tester/work/proj/bin", "x"), ("/Users/tester/work/proj/mise", "conf/x.toml"),
        ("/Users/tester/work/proj/venv", "src/x.py"), ("/Users/tester/work/proj/venvs", "bin/x"),
        ("/Users/tester/work/proj/lefthook-local", "x.sh"),
    ])
    func notAPairAcrossTheRootBoundary(_ cwd: String, _ relative: String) {
        #expect(isEligible(edit(relative, cwd: cwd)), "\(cwd) \(relative)")
    }

    @Test("a project root beside protected folders, or in another .config folder, is fine", arguments: [
        "/Users/tester/code/proj", "/Users/tester/code/git", "/Users/tester/code/modules/pkg",
        "/Users/tester/code/.config/app", "/Users/tester/code/github/proj",
    ])
    func projectRootNotProtected(_ cwd: String) {
        #expect(isEligible(edit("a.swift", cwd: cwd)), "\(cwd)")
    }

    @Test("an absolute path into Library or a protected location is outside the project", arguments: [
        "/Users/tester/Library/Preferences/x.plist", "/Users/tester/Library", "/Users/tester/.ssh/config",
        "/Users/tester/.claude/settings.json", "/Users/tester/.codex/config.toml",
        "/Users/tester/.gemini/config/hooks.json", "/Users/tester/.agents/hooks.json",
    ])
    func absoluteIntoProtectedLocation(_ path: String) {
        #expect(edit(path) == .no(.outsideProject), "\(path)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.outsideProject), "\(path)")
    }

    @Test("a symlink in the project that points into Library is refused")
    func symlinkIntoLibrary() {
        let links = ["\(project)/lib": "\(home)/Library/Preferences"]
        #expect(edit("lib/x.plist", links: links) == .no(.outsideProject))
    }

    @Test("a symlink in the project that points into the home's agent folders is refused", arguments: [".gemini", ".agents"])
    func symlinkIntoHomeAgentFolder(_ folder: String) {
        let links = ["\(project)/cfg": "\(home)/\(folder)"]
        #expect(edit("cfg/hooks.json", links: links) == .no(.outsideProject), "\(folder)")
    }

    @Test("a symlink named for something harmless that points at the project's own agent folder is refused",
          arguments: [".gemini", ".agents"])
    func symlinkToProjectAgentFolder(_ folder: String) {
        let links = ["\(project)/cfg": "\(project)/\(folder)"]
        #expect(edit("cfg/hooks.json", links: links) == .no(.protectedPath), "\(folder)")
    }

    @Test("a grandchild of home is fine")
    func goodCwd() {
        #expect(isEligible(edit("a.swift", cwd: "/Users/tester/code/proj")))
    }

    @Test("protected paths are never remotely approvable", arguments: [
        "./.git/hooks/pre-commit", ".git/config", "sub/.git/HEAD", ".GIT/config",
        ".env", ".env.local", "config/.env.production", ".envrc",
        ".github/workflows/ci.yml", ".claude/settings.json", ".codex/config.toml", ".ssh/id_rsa",
        ".aws/credentials", ".gnupg/pubring.kbx", ".vscode/tasks.json", ".idea/workspace.xml",
        "node_modules/.bin/tsc", "Node_Modules/.BIN/x",
        ".npmrc", ".netrc", "certs/server.pem", "certs/server.KEY", "keys/id_ed25519", "id_rsa.pub",
        "CLAUDE.md", "docs/claude.md", "AGENTS.md", "sub/agents.md",
        ".gemini/settings.json", ".GEMINI/config/hooks.json", "sub/.gemini/x", "GEMINI.md", "docs/gemini.md",
        ".agents/hooks.json", ".AGENTS/hooks.json", "sub/.agents/x", ".agents/skills/bellhop-grade-pr/SKILL.md",
        ".zshrc", ".bashrc", ".bash_profile", ".profile", ".zprofile", ".zshenv",
    ])
    func protected(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
    }

    @Test("build, hook and tool config that runs later is protected, for edits, reads and globs", arguments: [
        ".mcp.json", ".husky/pre-commit", ".husky/_/husky.sh", ".cargo/config.toml", ".yarnrc.yml",
        ".pre-commit-config.yaml", "build.rs", "crates/x/build.rs", "CLAUDE.local.md", "sub/claude.local.md",
        ".mise.toml", ".bundle/config", ".MCP.JSON", ".Husky/pre-push", "BUILD.RS",
        ".GitHooks/pre-commit", ".Lefthook/x.sh", ".VENV/bin/activate", ".Yarn/releases/yarn.cjs", ".MVN/wrapper/x",
        ".Mise/config.toml", ".DevContainer/devcontainer.json", ".Cursor/rules/x.mdc", ".GEMINI/settings.json",
        ".Agents/skills/x.md", ".CircleCI/config.yml", ".Buildkite/pipeline.yml",
        "MISE.TOML", "mise.local.toml", ".Mise.Local.Toml", ".Tool-Versions", "Lefthook.yml",
        ".lefthook.yml", "Lefthook-Local.yml", ".lefthook-local.yml", ".Overcommit.yml", ".YARNRC", ".pnpmfile.cjs",
        ".PNP.cjs", ".pnp.loader.mjs", "BUNFIG.toml", "Rust-Toolchain", "rust-toolchain.toml",
        "gradle/wrapper/gradle-wrapper.properties", "Gradle/Wrapper/Gradle-Wrapper.Properties",
        ".devcontainer.json", ".GitLab-CI.yml", "GEMINI.md", "docs/gemini.md", "Flake.nix", "sub/shell.nix",
        "DevEnv.nix", ".venv/lib/python3.12/site-packages/x.pth", "pkgs/a/X.PTH", "pkgs/a/mise.dev.toml",
        "pkgs/.mise.ci.toml", ".config/mise/config.toml", ".Config/Mise/conf.d/x.toml", ".config/mise.toml",
        "lefthook.yaml", "Lefthook.TOML", "lefthook.json", "sub/lefthook.jsonc", ".lefthook.yaml", ".Lefthook.toml",
        ".lefthook.json", ".lefthook.jsonc", "lefthook-local.yaml", "lefthook-local.toml", "LEFTHOOK-LOCAL.json",
        ".lefthook-local.toml", ".lefthook-local.jsonc", ".config/lefthook.yml", ".Config/Lefthook/x.yml",
        ".config/lefthook-local.yml", "mise/config.toml", "Mise/Config.toml", "sub/mise/config.local.toml",
        "mise/config.dev.TOML",
        ".Lefthook-Local/x.sh", ".GIT-HOOKS/pre-commit", ".Direnv/x", ".TOX/py/bin/x", ".Virtualenv/bin/x",
        ".ENV/bin/activate", ".Windsurf/rules/x.md", ".Zed/settings.json", ".OpenCode/x.json", ".Kiro/steering/x.md",
        ".Cline/x.md", ".Roo/rules/x.md", ".Continue/config.json", ".GitLab/ci/x.yml", ".Gitea/workflows/x.yml",
        ".Forgejo/workflows/x.yml", ".Woodpecker/x.yml", "Node_Modules/.bin/tsc",
        "mise/conf.d/x.toml", "Mise/Conf.D/x.toml", "sub/mise/tasks/build", "MISE/TASKS/x", ".config/mise/tasks/x",
        "venv/bin/activate", "Venv/Lib/python3.12/site-packages/x.py", "sub/venv/bin/python",
        "AGENTS.override.md", "sub/agents.override.md", ".CursorRules", ".windsurfrules", ".ClineRules", ".roorules",
        ".RooModes", ".aider.conf.yml", "opencode.json",
        "OpenCode.JSONC", "sitecustomize.py", "lib/UserCustomize.py", "gradlew", "GRADLEW.BAT", "mvnw", "sub/mvnw.cmd",
        "gradle/wrapper/gradle-wrapper.jar", ".huskyrc", ".HuskyRC.js", ".huskyrc.cjs", ".huskyrc.mjs", ".huskyrc.json",
        ".huskyrc.yaml", ".huskyrc.yml", ".lintstagedrc", ".LintStagedRC.json", ".lintstagedrc.js", ".lintstagedrc.cjs",
        ".lintstagedrc.mjs", ".lintstagedrc.yaml", ".lintstagedrc.yml", "lint-staged.config.js",
        "Lint-Staged.Config.CJS", "lint-staged.config.mjs", "hk.pkl", "HK.local.pkl", ".hk.pkl",
        ".simple-git-hooks.js", ".simple-git-hooks.cjs", ".Simple-Git-Hooks.json", "simple-git-hooks.js",
        "simple-git-hooks.cjs", "simple-git-hooks.json", ".pnp.js", ".pnp.mjs", "yarn.config.cjs", "Jenkinsfile",
        "ci/JENKINSFILE", "azure-pipelines.yml", "bitbucket-pipelines.yml", ".travis.yml",
        ".ClineRules/x.md", ".Helix/languages.toml", "mise-tasks/build", "Mise-Tasks/x", ".MISE-TASKS/x", ".Semaphore/semaphore.yml",
        ".AmazonQ/rules/x.md", ".Amp/x", ".Junie/x", ".Goose/x", ".Nox/x", ".Gradle/gradle.properties", ".Flox/env/x",
        ".nvim.lua", ".NVIMRC", ".exrc", ".vimrc", "sub/.dir-locals.el", ".dir-locals-2.el", ".hk.local.pkl",
        ".bunfig.toml", ".pre-commit-config.yml", "prek.toml", ".gdbinit", ".lldbinit", ".irbrc", ".pryrc", ".rvmrc",
        ".woodpecker.yml", ".woodpecker.yaml", ".azure-pipelines.yml", ".drone.yml", "buildspec.yml", "cloudbuild.yaml",
        "cloudbuild.json", ".cirrus.yml", ".cirrus.star", ".goosehints", "devbox.json", "proj.code-workspace",
        "sub/My.Code-Workspace", "lint-staged.config.ts", "lint-staged.config.cts", "Lint-Staged.Config.MTS",
        ".simple-git-hooks.mjs", "simple-git-hooks.mjs", "venv/pip.conf", "Venv/Pip.Conf",
    ])
    func moreProtected(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Write", ["file_path": path, "content": "x"])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Grep", ["pattern": "x", "path": path])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Glob", ["pattern": path])) == .no(.protectedPath), "\(path)")
        let patch = "*** Begin Patch\n*** Update File: \(path)\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath), "\(path)")
    }

    @Test("names that only resemble the new protected ones are fine", arguments: [
        "mcp.json", "src/husky.swift", "cargo.toml", "Cargo.toml", "build.rs.txt", "rebuild.swift",
        "bundle/x.rb", "yarnrc.yml", "claude.local.txt",
        "src/venv.py", "pth.swift", "toolchain.rs", "lefthook.md", "config/app.yml", "yarn.lock", "gitlab/ci.yml",
        "flake.lock", ".config/app/config.toml", "misery.toml", "src/mise/readme.md",
        "lefthook.txt", "lefthook.yml.bak", "lefthook-x.yml", "lefthooks.yml", "src/lefthook.swift", "lefthook",
        "my-lefthook.yml", ".config/app/lefthook.md", "config/lefthook.md", "mise/readme.md", "mise/config.json",
        "mise/xconfig.toml", "mise/src/config.md", "config/mise/x.toml", "src/config.toml", "config/mise.md",
        "src/direnv.py", "tox.ini", "src/zed/x.rs", "continue.swift", "src/roo.swift", "gitlab.md", "src/gitea.go",
        "venv.md", "venvs/bin/x", "env/x.sh", "src/envelope/x.swift", "mise/conf/x.toml", "mise/readme.md",
        "huskyrc.js", ".huskyrc.txt", "lint-staged.md", "lintstagedrc.json", ".lintstagedrc.toml", "lint-staged.config.tsx",
        "hk.md", "src/hk.swift", "gradlew.txt", "mvnw.sh", "jenkinsfile.md", "opencode.md", "opencode.toml", ".pnp.txt",
        "agents.override.txt", "usercustomize.pyc", "simple-git-hooks.md", ".simple-git-hooks.toml", "Promise.swift",
        "src/compromise.js", "yarn.config.ts", ".cursorrules.md", "lefthook-local", ".lefthook-local.md",
        "mise.d/readme.md",
        "venv/readme.md", "venv/src/pip.py", "src/helix.swift", "gradle.properties", "src/amp.swift", "nox.py",
        "mise-tasks.md", "lint-staged.config.tsx", ".simple-git-hooks.toml", "workspace.code", "x.code-workspaces",
    ])
    func newLookAlikes(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }

    @Test("ordinary source globs stay eligible next to the new protected patterns")
    func ordinaryGlobsStayEligible() {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "*.swift"]))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "**/*.config.ts"]))))
        for glob in ["*.swift", "**/*.config.ts", "src/**", "**/*.{ts,tsx}", "**/Promise.swift", "*promise.ts",
                     "**/compromise.js", "src/**/*.swift"] {
            #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))), "\(glob)")
            #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
        }
        // A Grep reads contents, so `*.toml` could reach a mise config; a Glob only lists names.
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "src/**/*.toml"])) == .no(.protectedPath))
        for glob in ["*.pth", "**/mise.*.toml", ".config/mise/**", "lefthook.*", "**/lefthook*.yml",
                     ".lefthook-local.json", "mise/config.toml", "**/mise/config*.toml", ".config/lefthook/**", "mise/conf.d/**", "mise/tasks/**",
                     "venv/bin/**", "**/.huskyrc*", "lint-staged.config.*", "**/simple-git-hooks.json",
                     "node_modules/**", "**/mise.toml", "mise.*", "**/.mise.*", "*mise.toml"] {
            #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
            #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
        }
    }

    /// Wildcards that could land on a protected name are caught by trying the segment against an
    /// example of each protected name, not only by spotting the spelled name.
    @Test("a wildcard that can reach a protected name is refused as a search glob", arguments: [
        "lefthook.y*", "**/mise.d*.toml", "*.pth", "src/**/*.toml", "*.json", "*.yml", "*.md",
        "*.lua", ".pnp.*", "src/**/.huskyrc.*", "*rc", "*env", "*.pe*", "*.ke*", "server.p*m", "private.k*y",
        "i*_ed25519", "id*ed25519", "id_*",
    ])
    func wildcardReachesProtectedName(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
    }

    /// Hidden names and secrets are reached by wildcard; plain auto-run names (`flake.nix`, `gradlew`,
    /// `sitecustomize.py`) are refused only when a glob spells them, so source globs stay usable.
    @Test("a wildcard no longer reaches a plain auto-run name", arguments: [
        "*.py", "**/*.py", "*.js", "*.{js,jsx}", "*.nix", "l*hook.yml", "*.swift", "*.ts", "*promise.ts", "**/*.rs",
        "src/**/*.go", "*.h", "*.m", "**/*+*.swift", "NSString+*.h", "libs/@scope/**/*.ts",
        "src/routes/**/+page.svelte", "a@b.swift", "a|b.swift", "src/x+.swift", "*.room.ts", "**/*.root.js",
        "**/*.zed.rs", "**/*.tox.py", "src/**/*.nox.ts", "*.cjs", "*.mjs", "*.{js,mjs}", "i*.swift", "**/i*.swift",
        "id*.ts", "I*.ts", "app/(auth)/**", "src/{a,b}/(group)/*.tsx",
    ])
    func wildcardSparesPlainAutoRunNames(_ glob: String) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))), "\(glob)")
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    /// A segment that ends in `*` has no tail to compare with `.pem` or `.key`, so it is not refused
    /// for that. (A Grep glob that is a bare `*` segment still is, since `*` reaches hidden names.)
    @Test("a segment that ends in a star is not refused as a secret suffix", arguments: [
        "Relay*", "Sources/Bellhop/Relay*", "foo*", "src/Relay*/**", "{Relay*,Smart*}",
    ])
    func trailingStarIsNotASecretSuffix(_ glob: String) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))), "\(glob)")
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("a Glob lists names only, so src/* and docs/* are eligible; a Grep glob is refused where a secret suffix is split")
    func trailingStarGlobs() {
        for glob in ["src/*", "docs/*", "Relay*"] {
            #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
        }
        for glob in ["server.p*m", "private.k*y"] {
            #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
        }
    }

    @Test("a plain auto-run name spelled in a glob is refused", arguments: [
        "sitecustomize.py", "**/sitecustomize.py", "lint-staged.config.js", "gradlew", "**/gradlew", "flake.nix",
        "**/Jenkinsfile", "devbox.json", "src/**/mvnw", ".roo/**", "**/.zed/x", "x/.tox/**", "{a,.nox}/**", ".helix/**",
        "mise-tasks/**", "**/node_modules/**",
    ])
    func spellingAPlainAutoRunNameIsRefused(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a glob with `//` or `/./` reads as the path it is", arguments: [
        "**/mise//config.toml", "**/venv/./bin/x", "mise///tasks/x", "./venv//./lib/**", ".//.config//mise/**",
        "**/.git//hooks", "src//.husky/x", "**/mise/{.,a}/config.toml", "**/mise/{/,a}config.toml",
        "**/venv/{.,a}/bin/activate", "**/venv/{/,a}pip.conf", "**/.config/{.,a}/mise/x.toml", "{.,x}/.git/hooks",
    ])
    func collapsedSeparators(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "src//./a/**/*.swift"]))))
    }

    @Test("a glob under System/Volumes/Data is the project's own folder, not the firmlink")
    func firmlinkNameInAGlob() {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "System/Volumes/Data/**"]))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "System/Volumes/Data/*.swift"]))))
        #expect(isEligible(edit("System/Volumes/Data/a.swift")))
        #expect(isEligible(edit("System/Volumes/Data/Users/tester/a.swift")))
    }

    @Test("a glob with an extended-glob operator is refused", arguments: [
        "@(.en|x)vrc", "@(.gi|x)t/**", "+(.en)vrc", "src/!(a)", "**/@(a|b).swift", "*(a|b).swift", "?(a).swift", "@(a)", "x/!(a)/y",
        "{@,x}(.en|x)vrc", "@{(.en|x)vrc,y}", "{{@,y},x}(.en|x)vrc", "{*,a}(.g|x)it/config", "{+,x}(.en)vrc", "a{(b),c}",
    ])
    func extglobRefused(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("look-alike names are not protected", arguments: [
        "environment.swift", "src/envelope.rs", "node_module/pkg/index.js", "docs/CLAUDE-notes.md",
        "keyboard.swift", "pem.swift", "identity.swift", "bin/tool", "github/readme.md",
        "gemini/notes.md", "src/x.gemini", "gemini.swift", "agents/readme.md", "src/x.agents", "docs/agents-guide.md",
    ])
    func notProtected(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }

    @Test("search globs are matched by substring on purpose, so a name an edit may touch is still refused",
          arguments: ["src/x.agents", "src/x.gemini", "**/x.agents/**", "x.gemini"])
    func globsAreMatchedConservatively(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "a.swift"])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("the same look-alike names are eligible edit targets", arguments: ["src/x.agents", "src/x.gemini"])
    func lookAlikeEditsAreEligible(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }

    @Test("a session started inside a protected directory cannot edit, read or search there", arguments: [
        "/Users/tester/work/proj/.agents/skills/example", "/Users/tester/work/proj/.agents",
        "/Users/tester/work/proj/.gemini/sub", "/Users/tester/work/proj/.claude/x",
        "/Users/tester/work/proj/.git/hooks", "/Users/tester/work/proj/.GIT/hooks",
        "/Users/tester/work/.agents/proj", "/Users/tester/work/proj/.github/workflows",
    ])
    func protectedCwd(_ cwd: String) {
        #expect(edit("SKILL.md", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(edit("\(cwd)/SKILL.md", cwd: cwd) == .no(.protectedPath), "\(cwd) absolute")
        #expect(edit("sub/../SKILL.md", cwd: cwd) == .no(.protectedPath), "\(cwd) dotdot")
        #expect(evaluate(request("Read", ["file_path": "SKILL.md"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Write", ["file_path": "SKILL.md", "content": "x"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Grep", ["pattern": "x"], cwd: cwd)) == .no(.protectedPath), "\(cwd) default path")
        #expect(evaluate(request("Grep", ["pattern": "x", "path": cwd], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Glob", ["pattern": "*.md"], cwd: cwd)) == .no(.protectedPath), "\(cwd) default path")
        #expect(evaluate(request("Glob", ["pattern": "\(cwd)/*.md"], cwd: cwd)) == .no(.protectedPath), "\(cwd) absolute")
        let patch = "*** Begin Patch\n*** Update File: SKILL.md\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], cwd: cwd, agent: "codex")) == .no(.protectedPath), "\(cwd)")
    }

    @Test("a cwd that is a symlink into a protected directory is refused")
    func cwdSymlinkIntoProtected() {
        let links = ["/Users/tester/work/skills": "\(project)/.agents/skills"]
        #expect(edit("SKILL.md", cwd: "/Users/tester/work/skills", links: links) == .no(.protectedPath))
        #expect(edit("a/SKILL.md", cwd: "/Users/tester/work/skills", links: links) == .no(.protectedPath))
    }

    @Test("a link whose target has a protected component is refused, wherever the component sits")
    func linkTargetWithProtectedComponent() {
        #expect(edit("link/SKILL.md", links: ["\(project)/link": "\(project)/.gemini/skills"]) == .no(.protectedPath))
        #expect(edit("link/x", links: ["\(project)/link": "\(project)/docs/.claude/deeper"]) == .no(.protectedPath))
        #expect(edit("link", links: ["\(project)/link": "\(project)/.git"]) == .no(.protectedPath))
    }

    @Test("a cwd whose own name only resembles a protected directory stays eligible", arguments: [
        "/Users/tester/work/agents/proj", "/Users/tester/work/gemini/proj", "/Users/tester/work/proj/agents",
        "/Users/tester/work/x.agents/proj", "/Users/tester/work/proj/x.gemini", "/Users/tester/work/proj/claude/sub",
        "/Users/tester/work/proj/git/hooks",
    ])
    func lookAlikeCwd(_ cwd: String) {
        #expect(isEligible(edit("SKILL.md", cwd: cwd)), "\(cwd)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x"], cwd: cwd))), "\(cwd)")
        #expect(isEligible(evaluate(request("Glob", ["pattern": "*.md"], cwd: cwd))), "\(cwd)")
    }

    @Test("a cwd inside a protected directory on disk is refused after the real resolver runs")
    func protectedCwdOnDisk() throws {
        let fm = FileManager.default
        let base = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let skills = base.appendingPathComponent("a/proj/.agents/skills/example")
        let plain = base.appendingPathComponent("a/proj/docs")
        try fm.createDirectory(at: skills, withIntermediateDirectories: true)
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: base.appendingPathComponent("a/proj/via"), withDestinationURL: skills)
        let fakeHome = base.appendingPathComponent("home").path
        func check(cwd: String) -> Eligibility {
            let req = request("Edit", ["file_path": "SKILL.md", "old_string": "a", "new_string": "b"], cwd: cwd)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        #expect(check(cwd: skills.path) == .no(.protectedPath))
        #expect(check(cwd: base.appendingPathComponent("a/proj/via").path) == .no(.protectedPath))
        #expect(isEligible(check(cwd: plain.path)))
    }

    @Test("a project's agent skills are protected for edits, reads, searches and patches", arguments: [
        ".agents/skills/bellhop-grade-pr/SKILL.md", ".agents/skills", ".agents/skills/x/scripts/run.sh",
    ])
    func agentSkillsAreProtected(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Write", ["file_path": path, "content": "x"])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Grep", ["pattern": "x", "path": path])) == .no(.protectedPath), "\(path)")
        let patch = "*** Begin Patch\n*** Update File: \(path)\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath), "\(path)")
        #expect(edit("\(project)/\(path)") == .no(.protectedPath), "absolute \(path)")
    }

    @Test("reads obey the same containment and protection")
    func readPaths() {
        #expect(evaluate(request("Read", ["file_path": "/etc/passwd"])) == .no(.outsideProject))
        #expect(evaluate(request("Read", ["file_path": ".env"])) == .no(.protectedPath))
        #expect(evaluate(request("Read", ["file_path": "../x"])) == .no(.outsideProject))
    }

    @Test("Glob and Grep look at their path and, for Glob, at the pattern itself")
    func searchPaths() {
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "/etc"])) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": ".git"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "../**/*.swift"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "src/../../*"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "/etc/**"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "~/**"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "/**"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "\(project)/.git/**"])) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "\(project)/src/**/*.swift"]))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "\(project)"]))))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "(a|b)../", "path": "src"]))))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "path": "src/a.swift"]))))
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": "/etc"])) == .no(.outsideProject))
    }

    @Test("the real resolver handles a symlink on disk")
    func realResolver() throws {
        let fm = FileManager.default
        let base = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("a/b/proj")
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: proj.appendingPathComponent("link"), withDestinationURL: outside)
        let req = { (path: String) in
            request("Edit", ["file_path": path, "old_string": "a", "new_string": "b"], cwd: proj.path)
        }
        let fakeHome = base.appendingPathComponent("home").path
        func check(_ path: String) -> Eligibility {
            ApprovalPolicy.evaluate(request: req(path), config: config(), away: true, home: fakeHome)
        }
        #expect(isEligible(check("ok.txt")))
        #expect(check("link/escape.txt") == .no(.outsideProject))
        #expect(check("link/../ok.txt") == .no(.outsideProject))
        #expect(check("../../etc/passwd") == .no(.outsideProject))
    }

    @Test("the real resolver follows dangling and looping symlinks")
    func realResolverEdges() throws {
        let fm = FileManager.default
        let base = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        let missing = base.appendingPathComponent("not-there/file").path
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("dangling").path, withDestinationPath: missing)
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("rel").path, withDestinationPath: "../elsewhere/x")
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("loop").path, withDestinationPath: "loop")
        let resolve = ApprovalPolicy.resolvePath
        let root = try #require(resolve(proj.path))
        let realBase = try #require(resolve(base.path))
        #expect(resolve(proj.appendingPathComponent("new/deeper/file.txt").path) == root + "/new/deeper/file.txt")
        #expect(resolve(proj.appendingPathComponent("dangling").path) == realBase + "/not-there/file")
        // A dangling target with `..` is not rebuilt: what it steps out of is not settled.
        #expect(resolve(proj.appendingPathComponent("rel").path) == nil)
        #expect(resolve(proj.appendingPathComponent("loop").path) == nil)
        #expect(resolve(proj.appendingPathComponent("loop/below").path) == nil)
        #expect(resolve("/") == "/")
        #expect(resolve("/definitely-not-a-real-top-level-dir/x") == "/definitely-not-a-real-top-level-dir/x")
    }

    // MARK: Path syntax is made of scalars, not grapheme clusters

    /// A slash followed by a combining mark is one `Character`, so a split on `"/"` loses the boundary
    /// the filesystem still honours.
    private static let hidden = "/\u{301}"

    @Test("a protected directory hidden behind a combining mark after its slash is still refused", arguments: [
        ".git\(hidden)config", ".claude\(hidden)settings.json", "node_modules/.bin\(hidden)tsc", "src/.ssh\(hidden)id",
    ])
    func hiddenSeparatorEdit(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        #expect(edit("\(project)/\(path)") == .no(.protectedPath), "absolute \(path)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.protectedPath), "\(path)")
        let patch = "*** Begin Patch\n*** Update File: \(path)\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath), "\(path)")
    }

    @Test("a cwd or a search path that hides a protected directory behind a combining mark is refused")
    func hiddenSeparatorCwdAndSearch() {
        let cwd = "\(project)/.git\(Self.hidden)hooks"
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x"], cwd: cwd)) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": ".git\(Self.hidden)hooks"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "\(project)/.git\(Self.hidden)hooks"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "*.md", "path": ".claude\(Self.hidden)x"])) == .no(.protectedPath))
    }

    @Test("a Glob or Grep glob that hides a protected name or a `..` behind a combining mark is refused")
    func hiddenSeparatorPattern() {
        // `??it` and `*it` match `.git`; the segment is only visible once the split is on scalars.
        #expect(evaluate(request("Glob", ["pattern": "??it\(Self.hidden)x"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "*it\(Self.hidden)x"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "../\u{301}x"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "src/../..\(Self.hidden)x"])) == .no(.outsideProject))
    }

    @Test("a wildcard or brace followed by a combining mark is still a wildcard")
    func combiningMarkAfterWildcard() {
        #expect(evaluate(request("Glob", ["pattern": ".e*\u{301}"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "{.env\u{301},x}"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "{\u{301}.env,x}/y"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "src/?\u{301}.swift"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "/etc/*\u{301}"])) == .no(.outsideProject))
    }

    @Test("a path that begins with a slash and a combining mark is not the project's, and `~` likewise")
    func slashThenMarkIsNotRelative() {
        #expect(edit("/\u{301}etc/passwd") == .no(.outsideProject))
        #expect(edit("~/\u{301}x") == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "/\u{301}etc/*"])) == .no(.outsideProject))
    }

    @Test("a project below the home Library is refused when a combining mark follows the slash")
    func hiddenSeparatorBelowProtectedHomeLocation() {
        #expect(edit("a.swift", cwd: "\(home)/Library/\u{301}proj/x") == .no(.protectedPath))
        #expect(edit("a.swift", cwd: "\(home)/.ssh\(Self.hidden)proj") == .no(.protectedPath))
    }

    @Test("a combining mark on an ordinary name changes nothing")
    func combiningMarkOnOrdinaryName() {
        #expect(isEligible(edit("src/\u{301}notes.swift")))
        #expect(isEligible(edit("src\(Self.hidden)notes.swift")))
        #expect(isEligible(edit("a.swift", cwd: "\(project)/caf\u{e9}")))
    }

    // MARK: `..` out of a symlinked directory

    @Test("a cwd with `..` is refused, through a symlinked directory or not")
    func cwdDotDotThroughSymlink() {
        let links = ["\(project)/link": "/etc/deep/dir"]
        #expect(edit("a.swift", cwd: "\(project)/link/..", links: links) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "\(project)/link/../src", links: links) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "\(project)/src/..", links: links) == .no(.badCwd))
        #expect(edit("a.swift", cwd: "\(project)/link2/..", links: links) == .no(.badCwd))
        #expect(isEligible(edit("a.swift", cwd: "\(project)/src", links: links)))
    }

    @Test("an apply_patch working directory with `..` is refused, through a symlinked directory or not")
    func patchWorkdirDotDotThroughSymlink() {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        let links = ["\(project)/link": "/etc/deep/dir"]
        for field in ["workdir", "cwd"] {
            #expect(evaluate(request("apply_patch", ["command": patch, field: "link/.."], agent: "codex"), links: links)
                    == .no(.outsideProject), "\(field)")
            #expect(evaluate(request("apply_patch", ["command": patch, field: "src/.."], agent: "codex"), links: links)
                    == .no(.outsideProject), "\(field)")
            #expect(isEligible(evaluate(request("apply_patch", ["command": patch, field: project], agent: "codex"),
                                        links: links)), "\(field)")
        }
    }

    @Test("on disk: a cwd, a dangling link target and a patch workdir that step out of a symlinked directory are refused")
    func dotDotThroughSymlinkOnDisk() throws {
        let fm = FileManager.default
        let base = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        let deep = base.appendingPathComponent("real/deep")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try fm.createDirectory(at: proj.appendingPathComponent("sub"), withIntermediateDirectories: true)
        // link/.. is `real`, not `proj`.
        try fm.createSymbolicLink(at: proj.appendingPathComponent("link"), withDestinationURL: deep)
        // The target reads as `proj/x` but the filesystem lands in `real/x`.
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("dang").path, withDestinationPath: "link/../x")
        // A dangling link's `..` is refused even with no symlink in the way.
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("plain").path, withDestinationPath: "sub/../x")
        let fakeHome = base.appendingPathComponent("home").path
        func evaluateHere(_ req: ApprovalRequest) -> Eligibility {
            ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        func edit(_ path: String, cwd: String) -> Eligibility {
            evaluateHere(request("Edit", ["file_path": path, "old_string": "a", "new_string": "b"], cwd: cwd))
        }
        #expect(edit("a.swift", cwd: proj.path + "/link/..") == .no(.badCwd))
        #expect(edit("a.swift", cwd: proj.path + "/sub/..") == .no(.badCwd))
        #expect(isEligible(edit("a.swift", cwd: proj.path + "/sub")))
        #expect(edit("dang", cwd: proj.path) == .no(.outsideProject))
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("dang").path) == nil)
        #expect(edit("plain", cwd: proj.path) == .no(.outsideProject))
        let patch = "*** Begin Patch\n*** Update File: sub/a.swift\n*** End Patch"
        #expect(evaluateHere(request("apply_patch", ["command": patch, "workdir": "link/.."], cwd: proj.path,
                                     agent: "codex")) == .no(.outsideProject))
        #expect(evaluateHere(request("apply_patch", ["command": patch, "workdir": "sub/.."], cwd: proj.path,
                                     agent: "codex")) == .no(.outsideProject))
        #expect(isEligible(evaluateHere(request("apply_patch", ["command": patch, "workdir": proj.path], cwd: proj.path,
                                                agent: "codex"))))
    }

    // MARK: `node_modules/.bin` across the whole path

    @Test("a cwd inside node_modules/.bin, or one level above it, cannot reach it")
    func nodeModulesBinCwd() {
        let bin = "\(project)/node_modules/.bin"
        #expect(edit("tsc", cwd: bin) == .no(.protectedPath))
        #expect(edit("\(bin)/tsc", cwd: bin) == .no(.protectedPath))
        #expect(evaluate(request("Read", ["file_path": "tsc"], cwd: bin)) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x"], cwd: bin)) == .no(.protectedPath))
        let modules = "\(project)/node_modules"
        #expect(edit(".bin/tsc", cwd: modules) == .no(.protectedPath))
        #expect(edit("sub/../.bin/tsc", cwd: modules) == .no(.protectedPath))
        #expect(edit("Node_Modules/.BIN/x", cwd: project) == .no(.protectedPath))
        // A write under node_modules is refused (see `writesUnderNodeModules`); a read is not.
        #expect(edit("pkg/index.js", cwd: modules) == .no(.protectedPath))
        #expect(isEligible(edit("a.js", cwd: "\(project)/bin")))
    }

    // MARK: Glob prefix containment

    @Test("a Glob whose wildcard follows part of the project's own path is refused", arguments: [
        "/Users/tester/work/proj*/x", "/Users/tester/work/pro?/x", "~/work/proj{,2}/x", "/Users/tester/work/proj[2]/x",
        "/Users/tester/work/pr*", "~/work/proj*", "{/etc,src}/x",
    ])
    func globPrefixMustBeInside(_ pattern: String) {
        #expect(evaluate(request("Glob", ["pattern": pattern])) == .no(.outsideProject), "\(pattern)")
    }

    @Test("a Glob under the project's own directory stays eligible", arguments: [
        "/Users/tester/work/proj/src/*.swift", "/Users/tester/work/proj/*", "~/work/proj/**/*.swift",
        "/Users/tester/work/proj/{src,lib}/*.swift", "src/*.swift", "./**", "a/**/*.{md,txt}",
    ])
    func globPrefixInside(_ pattern: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": pattern]))), "\(pattern)")
    }

    @Test("a relative Glob whose literal directory is a symlink is resolved like any path")
    func globRelativeDirectorySymlink() {
        let out = ["\(project)/link": "/etc/outside"]
        #expect(evaluate(request("Glob", ["pattern": "link/*.swift"]), links: out) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "link/deeper/**"]), links: out) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "{link,src}/*.swift"]), links: out) == .no(.outsideProject))
        let hooks = ["\(project)/hooks": "\(project)/.git/hooks"]
        #expect(evaluate(request("Glob", ["pattern": "hooks/*"]), links: hooks) == .no(.protectedPath))
        let inside = ["\(project)/alias": "\(project)/real"]
        #expect(isEligible(evaluate(request("Glob", ["pattern": "alias/*.swift"]), links: inside)))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "src/*.swift"]), links: out)))
    }

    // MARK: Claude Code worktrees

    private static let repo = "/Users/tester/work/repo"
    private static let worktree = "\(repo)/.claude/worktrees/feature"

    @Test("a session in a Claude Code worktree is eligible, and the worktree's own protected names still count")
    func claudeWorktree() {
        let wt = Self.worktree
        #expect(isEligible(edit("src/a.swift", cwd: wt)))
        #expect(isEligible(edit("\(wt)/src/a.swift", cwd: wt)))
        #expect(isEligible(evaluate(request("Read", ["file_path": "a.swift"], cwd: wt))))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x"], cwd: wt))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "*.md"], cwd: wt))))
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        #expect(isEligible(evaluate(request("apply_patch", ["command": patch], cwd: wt, agent: "codex"))))
        for path in [".claude/settings.json", ".git/config", ".agents/skills/x", "docs/.claude/y", "CLAUDE.md", ".env"] {
            #expect(edit(path, cwd: wt) == .no(.protectedPath), "\(path)")
            #expect(edit("\(wt)/\(path)", cwd: wt) == .no(.protectedPath), "absolute \(path)")
        }
        #expect(edit(".claude/worktrees/other/a.swift", cwd: wt) == .no(.protectedPath))
        #expect(isEligible(edit("src/a.swift", cwd: "\(Self.repo)/.Claude/Worktrees/feature")))
    }

    @Test("only the worktree layout is exempt", arguments: [
        "/Users/tester/work/repo/.claude/worktrees", "/Users/tester/work/repo/.claude/other/x",
        "/Users/tester/work/repo/.claude/x/worktrees/feature",
        "/Users/tester/work/repo/.claude/worktrees/.git", "/Users/tester/work/.git/.claude/worktrees/feature",
        "/Users/tester/work/.agents/repo/.claude/worktrees/feature", "/Users/tester/work/repo/.claude",
        "/Users/tester/.claude/worktrees/feature", "/Users/tester/.codex/worktrees/feature",
        "/Users/tester/work/repo/.codex/worktrees/feature", "/Users/tester/work/repo/.claude/.claude/feature",
        // No repository before `.claude`, or a package's `.claude`, is not a worktree.
        "/.claude/worktrees/feature", "/.claude/worktrees/feature/sub",
        "/Users/tester/work/repo/node_modules/.claude/worktrees/feature",
        "/Users/tester/work/repo/node_modules/.claude/worktrees/.bin",
        "/Users/tester/work/repo/.claude/worktrees/feature/.claude/worktrees/inner",
        "/Users/tester/.claude/worktrees/feature/sub",
    ])
    func otherClaudeLayouts(_ cwd: String) {
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Grep", ["pattern": "x"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
    }

    @Test("a session in a folder inside a Claude Code worktree is eligible, and still checked there")
    func claudeWorktreeSubfolder() {
        let sub = "\(Self.worktree)/Sources/App"
        #expect(isEligible(edit("a.swift", cwd: sub)))
        #expect(isEligible(edit("\(sub)/a.swift", cwd: sub)))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x"], cwd: sub))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "*.swift"], cwd: sub))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "\(sub)/*.swift"], cwd: sub))))
        for path in [".git/config", ".claude/settings.json", "CLAUDE.md", ".env", "node_modules/.bin/x"] {
            #expect(edit(path, cwd: sub) == .no(.protectedPath), "\(path)")
        }
        #expect(edit("a.swift", cwd: "\(Self.worktree)/sub/.git/hooks") == .no(.protectedPath))
        #expect(edit("../../CLAUDE.md", cwd: sub) == .no(.outsideProject))
    }

    @Test("a worktree reached through a link gives the same answer whichever spelling a path uses")
    func claudeWorktreeSpellings() {
        let alias = "/Users/tester/work/quick"
        let links = [alias: Self.worktree]
        func check(_ req: ApprovalRequest) -> Eligibility { evaluate(req, links: links) }
        #expect(isEligible(edit("src/a.swift", cwd: alias, links: links)))
        #expect(isEligible(edit("\(Self.worktree)/src/a.swift", cwd: alias, links: links)))
        #expect(isEligible(edit("\(alias)/src/a.swift", cwd: alias, links: links)))
        #expect(isEligible(check(request("Grep", ["pattern": "x"], cwd: alias))))
        #expect(isEligible(check(request("Glob", ["pattern": "*.md"], cwd: alias))))
        #expect(isEligible(check(request("Glob", ["pattern": "\(Self.worktree)/src/*.swift"], cwd: alias))))
        #expect(isEligible(check(request("Read", ["file_path": "\(Self.worktree)/a.swift"], cwd: alias))))
        #expect(edit("\(Self.worktree)/.claude/settings.json", cwd: alias, links: links) == .no(.protectedPath))
        #expect(edit("\(Self.worktree)/.git/config", cwd: alias, links: links) == .no(.protectedPath))
        // The worktree's own spelling, with a link elsewhere into it.
        #expect(isEligible(edit("\(alias)/src/a.swift", cwd: Self.worktree, links: links)))
    }

    @Test("an absolute Glob inside a worktree is eligible, and what follows the root is still checked")
    func claudeWorktreeAbsoluteGlob() {
        let wt = Self.worktree
        func glob(_ pattern: String) -> Eligibility { evaluate(request("Glob", ["pattern": pattern], cwd: wt)) }
        #expect(isEligible(glob("\(wt)/src/*.swift")))
        #expect(isEligible(glob("\(wt)/**/*.swift")))
        #expect(isEligible(glob("~/work/repo/.claude/worktrees/feature/{src,lib}/*.swift")))
        #expect(isEligible(glob(wt)))
        for pattern in ["\(wt)/.claude/*", "\(wt)/**/.env", "\(wt)/CLAUDE.md", "\(wt)/.git/**", "\(wt)/src/.e*",
                        "\(wt)/**/id_*", "\(Self.repo)/.claude/*", "\(Self.repo)/.claude/worktrees/other/*"] {
            #expect(!isEligible(glob(pattern)), "\(pattern)")
        }
    }

    @Test("a worktree cannot reach the repository's own .claude through a link or `..`")
    func claudeWorktreeCannotReachRepoConfig() {
        let wt = Self.worktree
        let links = ["\(wt)/link": "\(Self.repo)/.claude/settings.json", "\(wt)/dir": "\(Self.repo)/.claude"]
        #expect(edit("link", cwd: wt, links: links) == .no(.outsideProject))
        #expect(edit("dir/settings.json", cwd: wt, links: links) == .no(.outsideProject))
        #expect(edit("../../settings.json", cwd: wt) == .no(.outsideProject))
        #expect(edit("\(Self.repo)/.claude/settings.json", cwd: wt) == .no(.outsideProject))
        // A link that stays inside the worktree and lands on its own .claude is protected.
        let inner = ["\(wt)/cfg": "\(wt)/.claude"]
        #expect(edit("cfg/settings.json", cwd: wt, links: inner) == .no(.protectedPath))
    }

    @Test("the worktree exemption needs the marker's exact names, and no node_modules anywhere above it", arguments: [
        "/Users/tester/work/repo/.claude/worktree\u{17F}/feature", "/Users/tester/work/repo/.claude/wor\u{212A}trees/feature",
        "/Users/tester/work/repo/.claude/worktree\u{17F}/feature/sub",
        "/Users/tester/work/repo/node_modules/pkg/.claude/worktrees/feature/sub",
        "/Users/tester/work/repo/node_modules/pkg/.claude/worktrees/feature",
        "/Users/tester/work/Node_Modules/a/b/.claude/worktrees/feature",
    ])
    func claudeWorktreeMarkerIsExact(_ cwd: String) {
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Glob", ["pattern": "\(cwd)/*.swift"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
    }

    @Test("the worktree marker matches ASCII case-insensitively, and node_modules below the worktree is protected")
    func claudeWorktreeMarkerAsciiCase() {
        #expect(isEligible(edit("a.swift", cwd: "\(Self.repo)/.CLAUDE/WORKTREES/feature")))
        #expect(edit("a.swift", cwd: "\(Self.worktree)/node_modules/pkg") == .no(.protectedPath))
    }

    @Test("an absolute Glob keeps the project root's own protected names unless the root is a worktree")
    func absoluteGlobRootStripping() {
        let demo = "/Users/tester/work/demo.env"
        func glob(_ pattern: String, cwd: String) -> Eligibility { evaluate(request("Glob", ["pattern": pattern], cwd: cwd)) }
        #expect(glob("\(demo)/src/*.swift", cwd: demo) == .no(.protectedPath))
        #expect(glob("/Users/tester/work/id_tool/src/*.swift", cwd: "/Users/tester/work/id_tool") == .no(.protectedPath))
        #expect(isEligible(glob("src/*.swift", cwd: demo)))
        let wt = Self.worktree
        let named = "\(Self.repo)/.claude/worktrees/demo.env"
        #expect(isEligible(glob("\(named)/src/*.swift", cwd: named)))
        #expect(isEligible(glob("\(wt)/src/*.swift", cwd: wt)))
        #expect(isEligible(glob("\(wt)/{src,lib}/*.swift", cwd: wt)))
        // Judged whole, a brace of absolute worktree paths spells `.claude`, so it is refused.
        #expect(glob("{\(wt)/src/*.swift,\(wt)/lib/*.swift}", cwd: wt) == .no(.protectedPath))
        #expect(glob("{\(wt)/src/*.swift,lib/*.swift}", cwd: wt) == .no(.protectedPath))
        #expect(glob("{\(wt)/src/*.swift,/etc/*.conf}", cwd: wt) == .no(.outsideProject))
        #expect(glob("{\(wt)/src/*.swift,\(wt)/.git/*}", cwd: wt) == .no(.protectedPath))
        #expect(glob("{\(wt)/src/*.swift,\(wt)/**/.env}", cwd: wt) == .no(.protectedPath))
        #expect(!isEligible(glob("{\(wt)/src/*.swift,\(Self.repo)/.claude/*}", cwd: wt)))
        #expect(glob("\(wt)/.{a,b}", cwd: wt) == .no(.protectedPath))
        // A root that only looks like a worktree is not stripped.
        let lookAlike = "\(Self.repo)/.claude/worktree\u{17F}/feature"
        #expect(glob("{\(lookAlike)/src/*.swift,\(lookAlike)/lib/*.swift}", cwd: lookAlike) == .no(.protectedPath))
    }

    @Test("a brace of worktree paths whose alternatives each pass is refused when only the whole pattern picks hidden names")
    func worktreeBraceJudgedWhole() {
        let wt = Self.worktree
        // Expanded, the alternatives are `.a`, `.b` and `src/x`; only the unexpanded `.{a,b}` shows
        // a segment that picks hidden names by pattern.
        #expect(evaluate(request("Glob", ["pattern": "{\(wt)/.{a,b},\(wt)/src/x}"], cwd: wt)) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "{src,lib}/*.swift"], cwd: wt))))
    }

    @Test("a bracket class holding `,` or `}` inside braces cannot split an alternative to hide `.env`", arguments: [
        // An engine reads `[.,]env` as one alternative matching `.env`; split on its comma, the
        // pieces `[.` and `]env` name nothing protected.
        "{[.,]env,x}", "{src/[.,]env,lib/x}",
        // An engine reads `[.}]env` as one alternative; closed at its `}`, the pieces are `a]env}` and `[.]env}`.
        "{a,[.}]env}",
    ])
    func bracketClassInsideBraces(_ pattern: String) {
        #expect(evaluate(request("Glob", ["pattern": pattern])) == .no(.protectedPath), "\(pattern)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": pattern, "path": "src"])) == .no(.protectedPath), "\(pattern)")
    }

    @Test("a brace without a bracket class, and a bracket class without braces, stay eligible for Glob", arguments: [
        "{a,b}/*.swift", "{src,Sources}/**/*.{swift,m}",
    ])
    func braceOrBracketAlone(_ pattern: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": pattern]))), "\(pattern)")
    }

    @Test("a worktree reached through a symlink to the real repository is exempt by its real layout")
    func claudeWorktreeThroughLink() {
        let links = ["/Users/tester/work/quick": Self.worktree]
        #expect(isEligible(edit("src/a.swift", cwd: "/Users/tester/work/quick", links: links)))
        #expect(edit(".claude/settings.json", cwd: "/Users/tester/work/quick", links: links) == .no(.protectedPath))
    }

    // MARK: Search patterns are checked below the search path

    @Test("a Glob pattern's or Grep glob's directories are checked below the search path")
    func patternDirectoriesBelowSearchPath() {
        let out = ["\(project)/src/link": "/etc/outside"]
        #expect(evaluate(request("Glob", ["pattern": "link/*.swift", "path": "src"]), links: out) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "{x,link}/**", "path": "src"]), links: out) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "link/a.swift", "path": "\(project)/src"]), links: out)
                == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "link/*.swift", "path": "src"]), links: out)
                == .no(.outsideProject))
        // A Grep glob filters below the checked search path; a leading `/` is checked there too.
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "/link/*.swift", "path": "src"]), links: out)
                == .no(.outsideProject))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "/lib/*.swift", "path": "src"]), links: out)))
        let hooks = ["\(project)/src/hooks": "\(project)/.git/hooks"]
        #expect(evaluate(request("Glob", ["pattern": "hooks/*", "path": "src"]), links: hooks) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "hooks/*.sample", "path": "src"]), links: hooks)
                == .no(.protectedPath))
    }

    @Test("a search in node_modules cannot reach .bin by naming it in the pattern")
    func patternJoinsNodeModulesBin() {
        #expect(evaluate(request("Glob", ["pattern": ".bin/tool", "path": "node_modules"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": ".bin/*", "path": "node_modules"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": ".bin/tsc", "path": "node_modules"])) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "pkg/*.js", "path": "node_modules"]))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": ".bin/tool", "path": "src"]))))
    }

    @Test("a Glob or Grep glob that could spell node_modules before .bin, wildcards included, is refused", arguments: [
        "**/node_module*/.bin/tool", "**/node_modules/**/.bin/tool", "node_modules/*/tool",
        "node_modules/**", "node_modules/*", "*/.bin/tool", "**/.bin/tool", "**/{node_modules,x}/**/.bin/x",
        "src/**/node_modules/**/.bin/*", "**/NODE_MODULES/**/.BIN/x", "**/node_module?/.bin/x", "**/[n]ode_modules/.bin/x",
        "**/*modules/**/**/.bin/x", "**/node_modules/*bin/x", "**/*.*", "src/**/*.*", "*/*.*",
        "node_modules/./*/tool", "node_modules//*/tool", "**/./node_modules//**/./.bin/x", "./node_modules/./.bin/x",
        "**/node_module\u{17F}/.bin/x",
    ])
    func globNodeModulesBinSpellings(_ glob: String) {
        #expect(evaluate(request("Glob", ["pattern": glob])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Glob or Grep glob that cannot reach node_modules/.bin stays eligible", arguments: [
        "src/**/*.swift", "**/*.swift", "**/*.{swift,m}", "node_modules/pkg/index.js",
        "node_modules/pkg/.bin/x", "**/node_modules/pkg/*.js", "**/bin/*.sh", "tools/node/*.js",
    ])
    func globNodeModulesBinOrdinary(_ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"]))), "\(glob)")
    }

    @Test("a Glob, which lists names, may use a bare wildcard pair or an .md file", arguments: [
        "**/*", "*", "*/*", "**/**/*", "docs/*.md",
    ])
    func globBareWildcards(_ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
    }

    @Test("a NUL in a Grep pattern is refused before anything is shown")
    func grepPatternNUL() {
        #expect(evaluate(request("Grep", ["pattern": "foo\u{0}bar", "path": "src"])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "\u{0}", "path": "src"])) == .no(.malformed))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "foo\\x00bar", "path": "src"]))))
    }

    @Test("a NUL in a Grep type or glob is refused, since the type is shown to the phone")
    func grepTypeNUL() {
        #expect(evaluate(request("Grep", ["pattern": "x", "type": "sw\u{0}ift", "path": "src"])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "type": "swift\u{0}", "path": "src"])) == .no(.malformed))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "type": "swift", "path": "src"]))))
    }

    @Test("a . or .. after a name that is not a directory is refused, since opening that path fails")
    func dotBelowAFile() {
        let notADirectory = "\(project)/file.txt"
        func verdict(_ path: String) -> Eligibility {
            ApprovalPolicy.evaluate(request: request("Write", ["file_path": path, "content": "x"]), config: config(),
                                    away: true, home: home, resolve: fakeResolve(), isDirectory: { $0 != notADirectory })
        }
        for path in ["file.txt/.", "file.txt/./x", "file.txt/..", "file.txt/../x", "\(notADirectory)/../x"] {
            #expect(verdict(path) == .no(.outsideProject), "\(path)")
        }
        // Folders stay usable, and so does a file named without a dot step.
        for path in ["src/./a.swift", "src/../a.swift", "./a.swift", "../proj/a.swift", "file.txt"] {
            #expect(isEligible(verdict(path)), "\(path)")
        }
    }

    @Test("on disk: a . or .. below a regular file is refused, below a directory it is eligible")
    func dotBelowAFileOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("file.txt"))
        let fakeHome = base.appendingPathComponent("home").path
        func write(_ path: String) -> Eligibility {
            ApprovalPolicy.evaluate(request: request("Write", ["file_path": path, "content": "x"], cwd: proj.path),
                                    config: config(), away: true, home: fakeHome)
        }
        for path in ["file.txt/.", "file.txt/./x", "file.txt/..", "file.txt/../x"] {
            #expect(write(path) == .no(.outsideProject), "\(path)")
        }
        #expect(isEligible(write("src/./a.swift")))
        #expect(isEligible(write("src/../file.txt")))
    }

    @Test("a wildcard first name under a node_modules search path could be .bin, so it is refused", arguments: [
        ("node_modules", "*/tool"), ("node_modules", "**/tool"),
        ("node_modules", "{a,b}/tool"), ("packages/app/node_modules", "*/tool"), ("packages/app/node_modules", "**"),
        ("node_modules", "./*/tool"), ("node_modules", "?bin/x"), ("node_modules", "[.]bin/x"),
        ("packages/app/node_modules/pkg", "**/*.js"), ("NODE_MODULES", "*/tool"),
    ])
    func wildcardUnderNodeModules(_ path: String, _ glob: String) {
        #expect(evaluate(request("Glob", ["pattern": glob, "path": path])) == .no(.protectedPath), "\(path) \(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": path])) == .no(.protectedPath), "\(path) \(glob)")
    }

    @Test("a literal first name under node_modules, or a wildcard elsewhere, keeps its verdict", arguments: [
        ("node_modules", "pkg/index.js"), ("node_modules", "pkg/.bin/x"), ("node_modules", "pkg/**/*.js"),
        ("packages/app/node_modules", "pkg/*.js"), ("src", "**/*.swift"), ("src", "Tests/*Tests.swift"),
    ])
    func literalUnderNodeModules(_ path: String, _ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob, "path": path]))), "\(path) \(glob)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": path]))), "\(path) \(glob)")
    }

    @Test("an extended-glob group could spell node_modules or .bin, so a glob using one there is refused", arguments: [
        ("", "node_modules/@(.bin)/tool"), ("", "**/node_modules/+(.bin)/x"), ("", "@(node_modules)/.bin/x"),
        ("", "**/@(node_modules|x)/**/@(.bin|.y)/z"), ("", "node_modules/*(.bin)/tool"), ("", "*(node_modules)/.bin/x"),
        ("", "node_modules/?(.bin)/tool"), ("node_modules", "*(a|b)/tool"), ("node_modules", "?(a)/tool"), ("node_modules", "@(*)/tool"), ("node_modules", "+(a|b)/tool"),
        ("node_modules", "@(.bin)/tool"),
    ])
    func extglobNodeModulesBin(_ path: String, _ glob: String) {
        var glob_input: [String: Any] = ["pattern": glob]
        var grep_input: [String: Any] = ["pattern": "x", "glob": glob]
        if !path.isEmpty { glob_input["path"] = path; grep_input["path"] = path }
        #expect(evaluate(request("Glob", glob_input)) == .no(.protectedPath), "\(path) \(glob)")
        #expect(evaluate(request("Grep", grep_input)) == .no(.protectedPath), "\(path) \(glob)")
    }

    @Test("route-group parentheses and a scoped-package @ are plain names, so those globs stay eligible", arguments: [
        "app/(auth)/**/*.tsx", "app/(auth)/page.tsx", "@types/**", "node_modules/@types/**/*.d.ts", "src/(a)b/**/*.swift",
    ])
    func parenthesesStayEligible(_ glob: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))), "\(glob)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"]))), "\(glob)")
    }

    @Test("a link inside the project that leads into node_modules, then a wildcard name, is refused", arguments: [
        ("", "link/*/tool"), ("", "link/**/x"), ("", "link/.*/x"), ("", "link/{a,b}/x"), ("", "link/@(.bin)/x"),
        ("", "link/pkg/**/*.js"), ("", "./link/*/tool"), ("", "{link,src}/*/tool"),
    ])
    func linkIntoNodeModules(_ path: String, _ glob: String) {
        let links = ["\(project)/link": "\(project)/node_modules"]
        #expect(evaluate(request("Glob", ["pattern": glob]), links: links) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob]), links: links) == .no(.protectedPath), "\(glob)")
    }

    @Test("the same link below a relative search path, or reached through a link to a folder in node_modules")
    func linkIntoNodeModulesBelowSearchPath() {
        let below = ["\(project)/sub/link": "\(project)/node_modules"]
        #expect(evaluate(request("Glob", ["pattern": "link/*/tool", "path": "sub"]), links: below) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "link/**/x", "path": "sub"]), links: below)
                == .no(.protectedPath))
        let deeper = ["\(project)/link": "\(project)/packages/app/node_modules/pkg"]
        #expect(evaluate(request("Glob", ["pattern": "link/**/*.js"]), links: deeper) == .no(.protectedPath))
    }

    @Test("a link to an ordinary folder, a literal name below a link into node_modules, and src/** stay eligible")
    func linkToOrdinaryFolder() {
        let ordinary = ["\(project)/link": "\(project)/lib"]
        for glob in ["link/*/tool", "link/**/*.swift", "link/*.swift", "src/**/*.swift"] {
            #expect(isEligible(evaluate(request("Glob", ["pattern": glob]), links: ordinary)), "\(glob)")
        }
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "link/**/*.swift"]), links: ordinary)))
        let modules = ["\(project)/link": "\(project)/node_modules"]
        for glob in ["link/pkg/index.js", "link/pkg/.bin/x"] {
            #expect(isEligible(evaluate(request("Glob", ["pattern": glob]), links: modules)), "\(glob)")
        }
        // A search from inside node_modules is judged by its search path, and a literal first name passes.
        #expect(isEligible(evaluate(request("Glob", ["pattern": "pkg/**/*.js", "path": "node_modules"]))))
    }

    @Test("on disk: a link to node_modules is followed, so a wildcard below it is refused; a link to a folder is not")
    func linkIntoNodeModulesOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        for dir in ["node_modules/.bin", "lib/x"] {
            try fm.createDirectory(at: proj.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("modules").path,
                                  withDestinationPath: proj.appendingPathComponent("node_modules").path)
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("libs").path,
                                  withDestinationPath: proj.appendingPathComponent("lib").path)
        let fakeHome = base.appendingPathComponent("home").path
        func glob(_ pattern: String) -> Eligibility {
            ApprovalPolicy.evaluate(request: request("Glob", ["pattern": pattern], cwd: proj.path), config: config(),
                                    away: true, home: fakeHome)
        }
        #expect(glob("modules/*/tool") == .no(.protectedPath))
        #expect(glob("modules/**/x") == .no(.protectedPath))
        #expect(isEligible(glob("libs/*/tool")))
        #expect(isEligible(glob("modules/pkg/index.js")))
    }

    @Test("a link inside node_modules that leads to another node_modules, then a wildcard name, is refused", arguments: [
        "node_modules/link/*/tool", "node_modules/link/**/x", "node_modules/link/**/*.js", "node_modules/link/?/x",
        "node_modules/link/{a,b}/x", "node_modules/link/@(.bin)/x", "./node_modules/link/*/tool", "Node_Modules/link/*/tool",
    ])
    func nodeModulesLinkToNodeModules(_ glob: String) {
        let links = ["\(project)/node_modules/link": "\(project)/vendor/node_modules"]
        #expect(evaluate(request("Glob", ["pattern": glob]), links: links) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob]), links: links) == .no(.protectedPath), "\(glob)")
    }

    @Test("a literal node_modules prefix that resolves to itself, then a plain wildcard name, stays eligible")
    func writtenNodeModulesPrefixStaysEligible() {
        for (glob, path) in [("node_modules/*.js", ""), ("node_modules/*.js", "sub"), ("packages/node_modules/*.js", "")] {
            var globInput: [String: Any] = ["pattern": glob]
            var grepInput: [String: Any] = ["pattern": "x", "glob": glob]
            if !path.isEmpty { globInput["path"] = path; grepInput["path"] = path }
            #expect(isEligible(evaluate(request("Glob", globInput))), "\(path) \(glob)")
            #expect(isEligible(evaluate(request("Grep", grepInput))), "\(path) \(glob)")
        }
    }

    @Test("a link in node_modules back to its own folder, searched from inside it, is refused below a wildcard")
    func nodeModulesSelfLink() {
        let links = ["\(project)/node_modules/self": "\(project)/node_modules"]
        for tool in ["Glob", "Grep"] {
            var input: [String: Any] = tool == "Glob" ? ["pattern": "self/*/tool"]
                : ["pattern": "x", "glob": "self/*/tool"]
            input["path"] = "node_modules"
            #expect(evaluate(request(tool, input), links: links) == .no(.protectedPath), Comment(rawValue: tool))
        }
    }

    @Test("a link inside node_modules to an ordinary folder, a pnpm-style package link, and scoped types stay eligible")
    func nodeModulesLinkToOrdinaryFolder() {
        let pnpm = "\(project)/node_modules/.pnpm/pkg@1/node_modules/pkg"
        let links = ["\(project)/node_modules/pkg": pnpm, "\(project)/node_modules/lib": "\(project)/vendor/lib",
                     "\(project)/link": "\(project)/vendor/lib"]
        let globs = ["node_modules/pkg/**/*.js", "node_modules/pkg/index.js", "node_modules/lib/*.js",
                     "node_modules/@types/**/*.d.ts", "link/pkg/**/*.js"]
        for glob in globs {
            #expect(isEligible(evaluate(request("Glob", ["pattern": glob]), links: links)), "\(glob)")
            #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]), links: links)), "\(glob)")
        }
    }

    @Test("on disk: a link in node_modules to another node_modules is refused below a wildcard; a package link is not")
    func nodeModulesLinkOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        for dir in ["node_modules", "vendor/node_modules/.bin", "vendor/pkg"] {
            try fm.createDirectory(at: proj.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("node_modules/link").path,
                                  withDestinationPath: proj.appendingPathComponent("vendor/node_modules").path)
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("node_modules/pkg").path,
                                  withDestinationPath: proj.appendingPathComponent("vendor/pkg").path)
        let fakeHome = base.appendingPathComponent("home").path
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("node_modules/self").path,
                                  withDestinationPath: proj.appendingPathComponent("node_modules").path)
        func glob(_ pattern: String, in path: String? = nil) -> Eligibility {
            var input: [String: Any] = ["pattern": pattern]
            if let path { input["path"] = path }
            return ApprovalPolicy.evaluate(request: request("Glob", input, cwd: proj.path), config: config(),
                                           away: true, home: fakeHome)
        }
        func grep(_ pattern: String) -> Eligibility {
            ApprovalPolicy.evaluate(request: request("Grep", ["pattern": "x", "glob": pattern], cwd: proj.path),
                                    config: config(), away: true, home: fakeHome)
        }
        #expect(glob("node_modules/link/*/tool") == .no(.protectedPath))
        #expect(glob("node_modules/link/**/x") == .no(.protectedPath))
        #expect(grep("node_modules/link/*/tool") == .no(.protectedPath))
        #expect(isEligible(grep("node_modules/pkg/**/*.js")))
        #expect(glob("self/*/tool", in: "node_modules") == .no(.protectedPath))
        #expect(isEligible(glob("node_modules/pkg/**/*.js")))
        #expect(isEligible(glob("node_modules/link/pkg/index.js")))
    }

    @Test("a link at the project root does not concern a search below another folder")
    func unrelatedRootLink() {
        let out = ["\(project)/link": "/etc/outside"]
        #expect(isEligible(evaluate(request("Glob", ["pattern": "link/*.swift", "path": "src"]), links: out)))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "link/*.swift", "path": "src"]), links: out)))
        #expect(evaluate(request("Glob", ["pattern": "link/*.swift"]), links: out) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "link/*.swift"]), links: out) == .no(.outsideProject))
    }

    // MARK: A path that cannot be resolved is never approved

    @Test("a cwd, target, search path or patch workdir the resolver cannot settle is refused")
    func unresolvable() {
        let broken = "/Users/tester/work/broken"
        #expect(edit("a.swift", cwd: broken, links: [broken: ""]) == .no(.badCwd))
        #expect(evaluate(request("Grep", ["pattern": "x"], cwd: broken), links: [broken: ""]) == .no(.badCwd))
        let gone = ["\(project)/gone": ""]
        #expect(edit("gone/a.swift", links: gone) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "gone"]), links: gone) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "gone/*.swift"]), links: gone) == .no(.outsideProject))
        #expect(edit("gone/../a.swift", links: gone) == .no(.outsideProject))
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch, "workdir": "gone"], agent: "codex"), links: gone)
                == .no(.outsideProject))
        // An absolute workdir that cannot be settled is not the session's directory either.
        #expect(evaluate(request("apply_patch", ["command": patch, "workdir": "/Users/tester/work/other"], agent: "codex"),
                         links: ["/Users/tester/work/other": ""]) == .no(.outsideProject))
        // A home whose real location is unknown leaves its protected folders unplaced.
        #expect(edit("a.swift", cwd: "/opt/code/proj", links: [home: ""]) == .no(.badCwd))
        #expect(isEligible(edit("a.swift", cwd: "/opt/code/proj")))
        #expect(isEligible(edit("ok/a.swift", links: gone)))
    }

    @Test("on disk: a cwd that is a link loop is not a project, and nothing below it is approved")
    func loopCwdOnDisk() throws {
        let base = try realTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let loop = proj.appendingPathComponent("loop").path
        try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: "loop")
        let fakeHome = base.appendingPathComponent("home").path
        let req = request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b"], cwd: loop)
        #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome) == .no(.badCwd))
        let inside = request("Edit", ["file_path": "loop/a.swift", "old_string": "a", "new_string": "b"], cwd: proj.path)
        #expect(ApprovalPolicy.evaluate(request: inside, config: config(), away: true, home: fakeHome) == .no(.outsideProject))
        #expect(ApprovalPolicy.resolvePath(loop + "/a.swift") == nil)
    }

    @Test("on disk: a link whose target steps `..` out of a dangling link is not followed")
    func nestedDanglingOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("sub"), withIntermediateDirectories: true)
        // inner dangles; outer's `inner/..` is the parent of wherever inner comes to point, not proj.
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("inner").path,
                                  withDestinationPath: base.appendingPathComponent("elsewhere/missing").path)
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("outer").path, withDestinationPath: "inner/../new")
        // The same shape through a real directory is refused too: a dangling target never has `..`.
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("plain").path, withDestinationPath: "sub/../new")
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("direct").path, withDestinationPath: "sub/new")
        let fakeHome = base.appendingPathComponent("home").path
        func edit(_ path: String) -> Eligibility {
            let req = request("Edit", ["file_path": path, "old_string": "a", "new_string": "b"], cwd: proj.path)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("outer").path) == nil)
        #expect(edit("outer") == .no(.outsideProject))
        #expect(edit("outer/x") == .no(.outsideProject))
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("plain").path) == nil)
        #expect(edit("plain") == .no(.outsideProject))
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("direct").path) == proj.path + "/sub/new")
        #expect(isEligible(edit("direct")))
    }

    @Test("on disk: a dangling relative symlink inside a symlinked directory resolves from the real directory and rejects traversal")
    func danglingRelativeSymlinkInsideSymlinkedDirectoryOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        let realSub = proj.appendingPathComponent("real_dir")
        let gitDir = proj.appendingPathComponent(".git")
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: realSub, withIntermediateDirectories: true)
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        try fm.createSymbolicLink(at: proj.appendingPathComponent("dir_link"), withDestinationURL: outside)
        try fm.createSymbolicLink(atPath: outside.appendingPathComponent("dangling").path, withDestinationPath: "secret.txt")
        try fm.createSymbolicLink(atPath: outside.appendingPathComponent("escape").path, withDestinationPath: "../other.txt")

        try fm.createSymbolicLink(at: proj.appendingPathComponent("in_link"), withDestinationURL: realSub)
        try fm.createSymbolicLink(atPath: realSub.appendingPathComponent("dangling").path, withDestinationPath: "new.txt")
        try fm.createSymbolicLink(atPath: realSub.appendingPathComponent("escape").path, withDestinationPath: "../escape.txt")

        try fm.createSymbolicLink(at: proj.appendingPathComponent("git_link"), withDestinationURL: gitDir)
        try fm.createSymbolicLink(atPath: gitDir.appendingPathComponent("dangling").path, withDestinationPath: "hooks/pre-commit")

        let fakeHome = base.appendingPathComponent("home").path
        func write(_ path: String) -> Eligibility {
            let req = request("Write", ["file_path": path, "content": "x"], cwd: proj.path)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }

        #expect(ApprovalPolicy.realPath(proj.appendingPathComponent("dir_link/dangling").path)
                == outside.path + "/secret.txt")
        #expect(write("dir_link/dangling") == .no(.outsideProject))
        #expect(ApprovalPolicy.realPath(proj.appendingPathComponent("dir_link/escape").path) == nil)
        #expect(write("dir_link/escape") == .no(.outsideProject))

        #expect(ApprovalPolicy.realPath(proj.appendingPathComponent("in_link/dangling").path)
                == realSub.path + "/new.txt")
        guard case .eligible(.edit, let show) = write("in_link/dangling") else {
            Issue.record("expected in_link/dangling inside real_dir to stay eligible")
            return
        }
        #expect(show.contains("Write \(realSub.path)/new.txt"))
        #expect(ApprovalPolicy.realPath(proj.appendingPathComponent("in_link/escape").path) == nil)
        #expect(write("in_link/escape") == .no(.outsideProject))

        #expect(ApprovalPolicy.realPath(proj.appendingPathComponent("git_link/dangling").path)
                == gitDir.path + "/hooks/pre-commit")
        #expect(write("git_link/dangling") == .no(.protectedPath))
    }

    @Test("on disk: a path below a regular file is refused, the cwd must be an existing folder, a new file is fine")
    func notADirectoryOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("file.txt"))
        let fakeHome = base.appendingPathComponent("home").path
        func evaluateHere(_ req: ApprovalRequest) -> Eligibility {
            ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        func write(_ path: String, cwd: String) -> Eligibility {
            evaluateHere(request("Write", ["file_path": path, "content": "x"], cwd: cwd))
        }
        #expect(ApprovalPolicy.resolvePath(proj.path + "/file.txt/x") == nil)
        #expect(write("file.txt/x", cwd: proj.path) == .no(.outsideProject))
        #expect(write("file.txt/x/y", cwd: proj.path) == .no(.outsideProject))
        #expect(evaluateHere(request("Grep", ["pattern": "x", "path": "file.txt/x"], cwd: proj.path)) == .no(.outsideProject))
        #expect(write("a.swift", cwd: proj.path + "/missing") == .no(.badCwd))
        #expect(write("a.swift", cwd: proj.path + "/missing/deeper") == .no(.badCwd))
        #expect(write("a.swift", cwd: proj.path + "/file.txt") == .no(.badCwd))
        #expect(isEligible(write("src/new.swift", cwd: proj.path)))
        #expect(isEligible(write("src/new/deeper.swift", cwd: proj.path)))
        #expect(isEligible(write("file.txt", cwd: proj.path)))
    }

    // MARK: Glob syntax around `~`, `..` and braces

    @Test("a Glob that starts with `~` must name the home folder exactly", arguments: [
        "~*/x", "~user?/*.swift", "~*", "~root/*", "~?", "{~root,src}/x", "~[a-z]*/x",
    ])
    func globTildeForms(_ pattern: String) {
        #expect(evaluate(request("Glob", ["pattern": pattern])) == .no(.outsideProject), "\(pattern)")
    }

    @Test("`..` in any brace alternative is refused, for Glob and for a Grep glob", arguments: [
        "**/{..,src}/x", "*/{..}/{..}/x", "src/{a,..}/**", "{src,lib/..}/*.swift", "{**/..,x}/y",
    ])
    func dotDotInBraces(_ pattern: String) {
        #expect(!isEligible(evaluate(request("Glob", ["pattern": pattern]))), "\(pattern)")
        #expect(!isEligible(evaluate(request("Grep", ["pattern": "x", "glob": pattern, "path": "src"]))), "\(pattern)")
    }

    @Test("a Glob whose brace alternatives each stay inside the project is eligible", arguments: [
        "/Users/tester/work/proj{/,/src/}*.swift", "/Users/tester/work/proj{/src,/lib}/*.swift",
        "~/work/proj{/src,/lib}/**",
    ])
    func bracesInsideTheProject(_ pattern: String) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": pattern]))), "\(pattern)")
    }

    @Test("a Glob with any brace alternative outside the project, or a brace that is not a list, is refused", arguments: [
        "/Users/tester/work/proj{/,2/}*.swift", "/Users/tester/work/pro{j}/x.swift", "/Users/tester/work/proj{1..3}/x",
        "/Users/tester/work/{proj/src,other}/*.swift",
    ])
    func bracesLeavingTheProject(_ pattern: String) {
        #expect(!isEligible(evaluate(request("Glob", ["pattern": pattern]))), "\(pattern)")
    }

    // MARK: Names compare by scalar and by the volume's case folding

    @Test("a home whose name starts with a combining mark still has its ancestors refused as a project")
    func homeAncestorByComponents() {
        let odd = "/Users/\u{301}alice"
        func check(cwd: String) -> Eligibility {
            evaluate(request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b"], cwd: cwd), home: odd)
        }
        #expect(check(cwd: "/Users") == .no(.badCwd))
        #expect(check(cwd: "/users") == .no(.badCwd))
        #expect(check(cwd: odd) == .no(.badCwd))
        #expect(check(cwd: "\(odd)/proj") == .no(.badCwd))
        #expect(isEligible(check(cwd: "\(odd)/work/proj")))
        #expect(isEligible(check(cwd: "/Users/other/proj")))
    }

    @Test("a protected extension after a prepended mark is still protected", arguments: [
        "certs/server\u{600}.pem", "a\u{600}.key", "x/\u{600}.pem", "keys/b\u{600}.KEY",
    ])
    func protectedExtensionByScalars(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path.debugDescription)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.protectedPath), "\(path.debugDescription)")
    }

    @Test("a Grep glob that spells a protected name with a combining mark after it is refused", arguments: [
        ".env\u{301}.prod", "**/.env\u{301}", "src/.npmrc\u{301}",
    ])
    func globMentionsByScalars(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"])) == .no(.protectedPath),
                "\(glob.debugDescription)")
    }

    @Test("protected names compare as the volume folds them, long s included", arguments: [
        ".agent\u{17F}/x", ".\u{17F}sh/config", ".git/x", ".GIT/x", "a/.ba\u{17F}hrc", "build.r\u{17F}",
        "src/.hu\u{17F}ky/pre-commit", "a.\u{212A}ey",
    ])
    func protectedByCaseFolding(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        let patch = "*** Begin Patch\n*** Update File: \(path)\n*** End Patch"
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath), "\(path)")
    }

    @Test("searches and session folders fold names the same way")
    func searchesFoldNames() {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": ".agent\u{17F}/**", "path": "src"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "**/.\u{17F}sh/*", "path": "src"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": ".agent\u{17F}/*"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": ".agent\u{17F}"])) == .no(.protectedPath))
        #expect(edit("a.swift", cwd: "\(project)/.agent\u{17F}/skills/x") == .no(.protectedPath))
        #expect(edit("a.swift", cwd: "\(home)/.\u{17F}sh/x") == .no(.protectedPath))
        #expect(isEligible(edit("src/agent\u{17F}.swift")))
    }

    @Test("a Glob is judged as written and as folded, so folding cannot change what a class excludes")
    func globJudgedRawAndFolded() {
        // Folded, `[^ſ]` becomes `[^s]` and no longer matches `agents.md`; as written it does.
        #expect(evaluate(request("Glob", ["pattern": "agent[^\u{17F}].md"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "docs/AGENT[^\u{17F}].MD"])) == .no(.protectedPath))
        #expect(evaluate(request("Glob", ["pattern": "claude[^\u{17F}]md"])) == .no(.protectedPath))
        // A class is never approved for a Glob, so these fail closed rather than depend on the reading.
        #expect(evaluate(request("Glob", ["pattern": "agent[^\u{17F}].swift"])) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "src/*.swift"]))))
        #expect(evaluate(request("Glob", ["pattern": "file[^x].swift"])) == .no(.protectedPath))
    }

    // MARK: Wildcards and braces next to combining marks

    @Test("a brace followed by a combining mark is still a brace")
    func braceThenCombiningMark() {
        // Only the expansion spells `.git`; read as literal text, the pattern names nothing protected.
        #expect(evaluate(request("Glob", ["pattern": "x/{\u{301}a,.gi}t"])) == .no(.protectedPath))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "x/{\u{301}a,.gi}t", "path": "src"])) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "x/{\u{301}a,b}t"]))))
    }

    @Test("a wildcard followed by a combining mark is still a wildcard, even in the project's own name")
    func wildcardThenCombiningMark() {
        // The project's folder is really named `proj*` plus a mark; as a pattern the `*` reaches its siblings.
        let odd = "/Users/tester/work/proj*\u{301}"
        #expect(evaluate(request("Glob", ["pattern": "\(odd)/x.swift"], cwd: odd)) == .no(.outsideProject))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "x.swift"], cwd: odd))))
        #expect(isEligible(edit("\(odd)/x.swift", cwd: odd)))
    }

    // MARK: Every reading of a pattern is judged

    @Test("a glob naming a protected file with a precomposed letter is refused, as a Read of it is", arguments: [
        ".en\u{1E7D}", ".en\u{1E7D}.prod", "src/.en\u{1E7D}",
    ])
    func precomposedProtectedName(_ name: String) {
        // Folded, `ṽ` is `v` and a combining tilde, so the name begins `.env` as the volume compares it.
        #expect(evaluate(request("Read", ["file_path": name])) == .no(.protectedPath), "\(name.debugDescription)")
        #expect(evaluate(request("Glob", ["pattern": "**/\(name)"])) == .no(.protectedPath), "\(name.debugDescription)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "**/\(name)", "path": "src"])) == .no(.protectedPath),
                "\(name.debugDescription)")
    }

    @Test("a precomposed letter in an ordinary glob changes nothing")
    func precomposedOrdinaryName() {
        #expect(isEligible(evaluate(request("Glob", ["pattern": "**/caf\u{E9}.swift"]))))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "**/caf\u{E9}.swift", "path": "src"]))))
    }

    // MARK: The session folder is named plainly and exists

    @Test("on disk: a cwd with a `.` or `..` component is refused, whatever it steps through")
    func cwdDotComponentsOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("file.txt"))
        let fakeHome = base.appendingPathComponent("home").path
        func write(cwd: String) -> Eligibility {
            let req = request("Write", ["file_path": "a.swift", "content": "x"], cwd: cwd)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        for suffix in ["/missing/..", "/file.txt/..", "/src/..", "/.", "/./src", "/src/./"] {
            #expect(write(cwd: proj.path + suffix) == .no(.badCwd), "\(suffix)")
        }
        #expect(isEligible(write(cwd: proj.path)))
        #expect(isEligible(write(cwd: proj.path + "/src")))
        #expect(isEligible(write(cwd: proj.path + "/src/")))
    }

    @Test("the cwd as written must be a directory, not only the folder it resolves to")
    func cwdAsWrittenMustBeADirectory() {
        let alias = "/Users/tester/work/alias"
        func check(_ isDirectory: @escaping (String) -> Bool) -> Eligibility {
            let req = request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b"], cwd: alias)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: home,
                                           resolve: fakeResolve([alias: project]), isDirectory: isDirectory)
        }
        #expect(check { $0 == project } == .no(.badCwd))
        #expect(check { $0 == alias } == .no(.badCwd))
        #expect(isEligible(check { $0 == project || $0 == alias }))
    }

    // MARK: A dangling link is followed only through a plain target

    @Test("on disk: a link is rebuilt only for a missing name, through a target with no `.`, `..` or trailing slash")
    func danglingLinkTargetsOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("file.txt"))
        // realpath(3) settles `file.txt/.` and `file.txt/..` by text; opening either fails.
        let targets = ["dotted": "file.txt/.", "fileUp": "file.txt/..", "below": "file.txt/x", "slashed": "new/",
                       "dot": "./new", "dotdot": "src/../new", "plain": "src/new.swift", "srcDot": "src/."]
        for (name, target) in targets {
            try fm.createSymbolicLink(atPath: proj.appendingPathComponent(name).path, withDestinationPath: target)
        }
        let fakeHome = base.appendingPathComponent("home").path
        func write(_ path: String) -> Eligibility {
            let req = request("Write", ["file_path": path, "content": "x"], cwd: proj.path)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        for name in ["dotted", "fileUp", "below", "slashed", "dot", "dotdot"] {
            #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent(name).path) == nil, "\(name)")
            #expect(write(name) == .no(.outsideProject), "\(name)")
        }
        #expect(ApprovalPolicy.resolvePath(proj.path + "/file.txt/.") == nil)
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("plain").path) == proj.path + "/src/new.swift")
        #expect(isEligible(write("plain")))
        #expect(ApprovalPolicy.resolvePath(proj.appendingPathComponent("srcDot").path) == proj.path + "/src")
        #expect(isEligible(write("srcDot/new.swift")))
    }

    @Test("a missing path is never rebuilt through a `.` or `..` the lookup could not settle")
    func missingPathWithDotsIsUnsettled() throws {
        let base = try realTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(ApprovalPolicy.resolvePath(base.path + "/missing/../x") == nil)
        #expect(ApprovalPolicy.resolvePath(base.path + "/missing/./x") == nil)
        #expect(ApprovalPolicy.resolvePath(base.path + "/missing/x") == base.path + "/missing/x")
    }

    // MARK: The phone's folder label is the folder the policy screened

    @Test("the folder the phone is shown is the screened root, never a cwd the lookup could not settle")
    func placeIsTheScreenedRoot() {
        // The raw spelling cannot be looked up; its plain form resolves to the project.
        let raw = "/Users/tester/work//alias"
        let links = [raw: "", "/Users/tester/work/alias": project]
        func screen(cwd: String) -> (verdict: Eligibility, place: String?, title: String?) {
            let req = request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b"], cwd: cwd)
            return ApprovalPolicy.screen(request: req, config: config(), away: true, home: home,
                                         resolve: fakeResolve(links), isDirectory: { _ in true })
        }
        let aliased = screen(cwd: raw)
        #expect(isEligible(aliased.verdict))
        #expect(aliased.place == "proj" && aliased.title == "Fix the build")
        #expect(screen(cwd: project).place == "proj")
        let refused = screen(cwd: "\(project)/src/..")
        #expect(refused.verdict == .no(.badCwd))
        #expect(refused.place == nil && refused.title == nil)
        #expect(screen(cwd: project).verdict == evaluate(request("Edit", ["file_path": "a.swift", "old_string": "a",
                                                                           "new_string": "b"])))
    }

    // MARK: A `!` anywhere in a search pattern is refused

    @Test("a Glob pattern or Grep glob with a `!` anywhere is refused, wherever it searches", arguments: [
        "!vendor/**", "!**", "!.gi*", "!!src/!link/*.swift", "**/node_modules/!.bin/tool", "src/!link/*.swift",
        "{!lib,app}/*.swift", "{!link,lib}/*.swift", "/!lib/*.swift", "!/lib/*.swift", "file[!x].swift",
        "src/a!.swift", "!~*/x", "/Users/tester/work/proj/!src/*.swift", "a.swift!",
    ])
    func bangIsRefused(_ pattern: String) {
        #expect(evaluate(request("Glob", ["pattern": pattern])) == .no(.protectedPath), "\(pattern)")
        #expect(evaluate(request("Glob", ["pattern": pattern, "path": "src"])) == .no(.protectedPath), "\(pattern)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": pattern])) == .no(.protectedPath), "\(pattern)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": pattern, "path": "src"])) == .no(.protectedPath),
                "\(pattern)")
    }

    @Test("a `!` is refused whatever the links below the search path, and is fine where it is not a pattern")
    func bangOnlyMattersInPatterns() {
        let bangOut = ["\(project)/!src/!link": "/etc/outside", "\(project)/src/!link": "/etc/outside"]
        let inside = ["\(project)/!src/!link": "\(project)/src", "\(project)/src/!link": "\(project)/src/real"]
        for links in [bangOut, inside] {
            #expect(evaluate(request("Grep", ["pattern": "x", "glob": "!!src/!link/*.swift"]), links: links)
                    == .no(.protectedPath))
            #expect(evaluate(request("Glob", ["pattern": "!!src/!link/*.swift"]), links: links) == .no(.protectedPath))
        }
        // A Grep pattern is a regex, and a target is a name: neither is read as a glob.
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x != y", "glob": "*.swift", "path": "src"]))))
        #expect(isEligible(edit("src/!notes.swift")))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "src/*.swift"]))))
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": "src/**/*.swift", "path": "src"]))))
    }

    // MARK: A NUL is refused before any lookup

    @Test("a NUL in the cwd, a target, a search path, a pattern or a patch workdir is refused")
    func nulIsRefused() {
        #expect(edit("a.swift", cwd: "\(project)\u{0}/missing") == .no(.badCwd))
        #expect(evaluate(request("Read", ["file_path": "a.swift"]), home: "\(home)\u{0}x") == .no(.badCwd))
        #expect(evaluate(request("Write", ["file_path": "src/a.swift\u{0}x", "content": "x"])) == .no(.outsideProject))
        #expect(evaluate(request("Read", ["file_path": "\(project)/a\u{0}"])) == .no(.outsideProject))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": "src\u{0}x"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": "src\u{0}x"])) == .no(.outsideProject))
        #expect(evaluate(request("Glob", ["pattern": "src/*.swift\u{0}"])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": "*.swift\u{0}", "path": "src"])) == .no(.malformed))
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        let nulDir = "\(project)\u{0}/x"
        // The link stands in for the C lookup, which reads the workdir only up to its NUL: the project.
        #expect(evaluate(request("apply_patch", ["command": patch, "workdir": nulDir], agent: "codex"),
                         links: [nulDir: project]) == .no(.outsideProject))
        // The same requests without the NUL are eligible.
        #expect(isEligible(edit("a.swift", cwd: "\(project)/missing")))
        #expect(isEligible(evaluate(request("Write", ["file_path": "src/a.swiftx", "content": "x"]))))
        #expect(isEligible(evaluate(request("Glob", ["pattern": "src/*.swift"]))))
        #expect(isEligible(evaluate(request("apply_patch", ["command": patch, "workdir": project], agent: "codex"))))
    }

    @Test("on disk: a NUL cuts a path short for the C calls, so a cwd, target or workdir holding one is refused")
    func nulOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        let fakeHome = base.appendingPathComponent("home").path
        func evaluateHere(_ req: ApprovalRequest) -> Eligibility {
            ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        let cut = proj.path + "\u{0}/missing"
        #expect(ApprovalPolicy.resolvePath(cut) == nil)
        #expect(!ApprovalPolicy.isExistingDirectory(cut))
        #expect(evaluateHere(request("Write", ["file_path": "a.swift", "content": "x"], cwd: cut)) == .no(.badCwd))
        #expect(evaluateHere(request("Write", ["file_path": "src\u{0}/../../x", "content": "x"], cwd: proj.path))
                == .no(.outsideProject))
        // A file that exists: the C calls would read `src/a.swift\0x` as that file, so only the NUL refuses it.
        try Data("x".utf8).write(to: proj.appendingPathComponent("src/a.swift"))
        #expect(isEligible(evaluateHere(request("Write", ["file_path": "src/a.swift", "content": "x"], cwd: proj.path))))
        #expect(ApprovalPolicy.resolvePath(proj.path + "/src/a.swift\u{0}x") == nil)
        #expect(evaluateHere(request("Write", ["file_path": "src/a.swift\u{0}x", "content": "x"], cwd: proj.path))
                == .no(.outsideProject))
        #expect(evaluateHere(request("apply_patch", ["command": patch, "workdir": cut], cwd: proj.path, agent: "codex"))
                == .no(.outsideProject))
        #expect(ApprovalPolicy.resolvePath(proj.path) == proj.path)
        #expect(ApprovalPolicy.isExistingDirectory(proj.path))
        #expect(isEligible(evaluateHere(request("Write", ["file_path": "a.swift", "content": "x"], cwd: proj.path))))
        #expect(isEligible(evaluateHere(request("apply_patch", ["command": patch, "workdir": proj.path], cwd: proj.path,
                                                agent: "codex"))))
    }

    // MARK: A patch workdir and a search path are named plainly

    @Test("an apply_patch workdir or a Grep or Glob path with a `.` or `..` component is refused", arguments: [
        ".", "./", "./src", "src/.", "src/..", "missing/..", "a.swift/..", "src/../src", "..",
        "/Users/tester/work/proj/.", "/Users/tester/work/proj/src/..", "~/work/proj/src/..",
    ])
    func dottedWorkdirAndSearchPath(_ dir: String) {
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        for field in ["workdir", "cwd"] {
            #expect(evaluate(request("apply_patch", ["command": patch, field: dir], agent: "codex")) == .no(.outsideProject),
                    "\(field)=\(dir)")
        }
        #expect(evaluate(request("Grep", ["pattern": "x", "path": dir])) == .no(.outsideProject), "\(dir)")
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": dir])) == .no(.outsideProject), "\(dir)")
    }

    @Test("on disk: a patch workdir or search path that steps out of a missing name or a file is refused")
    func dottedWorkdirOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("file.txt"))
        let fakeHome = base.appendingPathComponent("home").path
        func evaluateHere(_ req: ApprovalRequest) -> Eligibility {
            ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        let patch = "*** Begin Patch\n*** Update File: src/a.swift\n*** End Patch"
        for dir in ["missing/..", "file.txt/..", proj.path + "/src/.."] {
            #expect(evaluateHere(request("apply_patch", ["command": patch, "workdir": dir], cwd: proj.path, agent: "codex"))
                    == .no(.outsideProject), "\(dir)")
            #expect(evaluateHere(request("Grep", ["pattern": "x", "path": dir], cwd: proj.path)) == .no(.outsideProject),
                    "\(dir)")
        }
        #expect(isEligible(evaluateHere(request("apply_patch", ["command": patch, "workdir": proj.path], cwd: proj.path,
                                                agent: "codex"))))
        #expect(isEligible(evaluateHere(request("Grep", ["pattern": "x", "path": "src"], cwd: proj.path))))
    }

    // MARK: A protected root reached through a link, case, the firmlink, and `.env` folders

    /// Every tool, with its input, that could touch `file` (or search the project) from the cwd.
    private func everyTool(_ file: String) -> [(String, [String: Any], String)] {
        [("Edit", ["file_path": file, "old_string": "a", "new_string": "b"], "claude"),
         ("Write", ["file_path": file, "content": "x"], "claude"), ("Read", ["file_path": file], "claude"),
         ("MultiEdit", ["file_path": file, "edits": [["old_string": "a", "new_string": "b"]]], "claude"),
         ("NotebookEdit", ["notebook_path": file, "new_source": "x"], "claude"),
         ("apply_patch", ["command": "*** Begin Patch\n*** Update File: \(file)\n*** End Patch"], "codex"),
         ("Grep", ["pattern": "x"], "claude"), ("Grep", ["pattern": "x", "glob": "*.sh"], "claude"),
         ("Glob", ["pattern": "**/*"], "claude")]
    }

    @Test("a session started in a link to a protected folder may touch nothing, however it names the target")
    func protectedRootThroughALink() {
        let links = ["/Users/tester/work/proj/.husky": "/Users/tester/work/shared-husky"]
        let cwd = "/Users/tester/work/proj/.husky"
        for file in ["pre-commit", "/Users/tester/work/shared-husky/pre-commit", "/Users/tester/work/shared-husky/new-hook"] {
            for (tool, input, agent) in everyTool(file) {
                #expect(evaluate(request(tool, input, cwd: cwd, agent: agent), links: links) == .no(.protectedPath), "\(tool) \(file)")
            }
        }
        // The same session in an ordinary folder is fine, so the refusal is the root's.
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x"], cwd: "/Users/tester/work/proj"))))
    }

    @Test("on disk: a session started in a link to a protected folder may touch nothing")
    func protectedRootThroughALinkOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let work = base.appendingPathComponent("work")
        try fm.createDirectory(at: work.appendingPathComponent("shared-husky"), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent("proj"), withIntermediateDirectories: true)
        fm.createFile(atPath: work.appendingPathComponent("shared-husky/pre-commit").path, contents: Data("x".utf8))
        let cwd = work.appendingPathComponent("proj/.husky").path
        try fm.createSymbolicLink(atPath: cwd, withDestinationPath: "../shared-husky")
        let fakeHome = base.appendingPathComponent("home").path
        for file in ["pre-commit", work.appendingPathComponent("shared-husky/pre-commit").path,
                     work.appendingPathComponent("shared-husky/new-hook").path] {
            for (tool, input, agent) in everyTool(file) {
                let req = request(tool, input, cwd: cwd, agent: agent)
                #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
                        == .no(.protectedPath), "\(tool) \(file)")
            }
        }
        // The real folder, with no link, was already refused.
        let real = work.appendingPathComponent("proj3/.husky")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let direct = request("Grep", ["pattern": "x"], cwd: real.path)
        #expect(ApprovalPolicy.evaluate(request: direct, config: config(), away: true, home: fakeHome) == .no(.protectedPath))
    }

    @Test("on disk: a session started in a link inside a protected home folder may touch nothing")
    func protectedHomeRootThroughALinkOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let fakeHome = base.appendingPathComponent("home")
        try fm.createDirectory(at: fakeHome.appendingPathComponent("dotfiles/fish"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeHome.appendingPathComponent(".config"), withIntermediateDirectories: true)
        let cwd = fakeHome.appendingPathComponent(".config/fish").path
        try fm.createSymbolicLink(atPath: cwd, withDestinationPath: "../dotfiles/fish")
        for file in ["config.fish", fakeHome.appendingPathComponent("dotfiles/fish/config.fish").path] {
            for (tool, input, agent) in everyTool(file) {
                let req = request(tool, input, cwd: cwd, agent: agent)
                #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome.path)
                        == .no(.protectedPath), "\(tool) \(file)")
            }
        }
    }

    /// A protected-named link inside a project protects the link, not its target: a known limit.
    @Test("a protected-named link in the project protects the link and not its target")
    func protectedNamedLinkDoesNotProtectItsTarget() {
        let links = ["\(project)/.husky": "\(project)/tools/hooks"]
        #expect(edit(".husky/pre-commit", links: links) == .no(.protectedPath))
        #expect(isEligible(edit("tools/hooks/pre-commit", links: links)))
    }

    /// A resolver that answers with the spelling on disk, as `realpath` does: a path written in another
    /// case comes back as the folder it names, and the link `.envrc` still points at `ok.txt`.
    private func caseFoldingResolver(spelling: String) -> (String) -> String? {
        { path in
            if path == "\(spelling)/.envrc" || path == "\(project)/.envrc" { return "\(project)/ok.txt" }
            if path == spelling || path.hasPrefix(spelling + "/") { return project + path.dropFirst(spelling.count) }
            return path
        }
    }

    @Test("a path respelled in another case is judged as the folder it names", arguments: [
        "/USERS/TESTER/WORK/PROJ", "/users/tester/work/proj", "/Users/Tester/Work/Proj",
    ])
    func respelledInAnotherCase(_ spelling: String) {
        func verdict(_ file: String) -> Eligibility {
            let req = request("Edit", ["file_path": file, "old_string": "a", "new_string": "b"])
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: home,
                                           resolve: caseFoldingResolver(spelling: spelling), isDirectory: { _ in true })
        }
        for file in [".envrc", ".npmrc", ".husky/x"] {
            #expect(verdict("\(spelling)/\(file)") == .no(.protectedPath), "\(spelling) \(file)")
        }
        #expect(isEligible(verdict("\(spelling)/ok.txt")), "\(spelling)")
    }

    @Test("a name that only folds like the project's folder is another folder", arguments: [
        ("/Users/tester/work/Proj", "/Users/tester/work/proj/x"),
        ("/Users/tester/work/pass", "/Users/tester/work/pa\u{DF}/x"),
        ("/Users/tester/work/proj", "/Users/tester/work/PROJ/x"),
        ("/Users/tester/work/stra\u{DF}e", "/Users/tester/work/STRASSE/x"),
    ])
    func foldedNameIsNotInside(_ cwd: String, _ file: String) {
        // The resolver answers with the spelling it was given, as a case-sensitive volume does.
        #expect(edit(file, cwd: cwd) == .no(.outsideProject), "\(cwd) \(file)")
        #expect(evaluate(request("Read", ["file_path": file], cwd: cwd)) == .no(.outsideProject), "\(cwd) \(file)")
    }

    @Test("a respelled worktree marker is not the worktree the root is", arguments: [
        "/Users/tester/work/repo/.claude/WORKTREES/feature/x", "/Users/tester/work/repo/.claude/worktree\u{17F}/feature/x",
        "/Users/tester/work/repo/.CLAUDE/worktrees/feature/x", "/Users/tester/work/repo/.claude/worktrees/FEATURE/x",
    ])
    func respelledWorktreeIsOutside(_ file: String) {
        let cwd = "\(Self.repo)/.claude/worktrees/feature"
        #expect(edit(file, cwd: cwd) == .no(.outsideProject), "\(file)")
        #expect(evaluate(request("Read", ["file_path": file], cwd: cwd)) == .no(.outsideProject), "\(file)")
        #expect(isEligible(edit("x", cwd: cwd)))
    }

    @Test("a worktree marker spelled in another case is not exempt, even when it resolves into the worktree")
    func respelledWorktreeMarkerThatResolvesInside() {
        let cwd = "\(Self.repo)/.claude/worktrees/feature"
        // The resolver answers with the spelling on disk, as `realpath` does.
        let resolve: (String) -> String? = { $0.replacingOccurrences(of: "/.CLAUDE/", with: "/.claude/") }
        func verdict(_ file: String) -> Eligibility {
            let req = request("Edit", ["file_path": file, "old_string": "a", "new_string": "b"], cwd: cwd)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: home, resolve: resolve,
                                           isDirectory: { _ in true })
        }
        #expect(verdict("\(Self.repo)/.CLAUDE/worktrees/feature/x") == .no(.protectedPath))
        #expect(isEligible(verdict("\(Self.repo)/.claude/worktrees/feature/x")))
    }

    @Test("on disk, on a case-sensitive volume: a folder named in another case is outside the project")
    func respelledFolderOnACaseSensitiveVolume() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("Proj")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        // A case-insensitive volume has no second folder to be outside to.
        guard !fm.fileExists(atPath: base.appendingPathComponent("proj").path) else { return }
        try fm.createDirectory(at: base.appendingPathComponent("proj"), withIntermediateDirectories: true)
        let fakeHome = base.appendingPathComponent("home").path
        for tool in ["Edit", "Read"] {
            let file = base.appendingPathComponent("proj/x").path
            let input: [String: Any] = tool == "Edit"
                ? ["file_path": file, "old_string": "a", "new_string": "b"] : ["file_path": file]
            let req = request(tool, input, cwd: proj.path)
            #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
                    == .no(.outsideProject), "\(tool)")
        }
    }

    @Test("a protected leaf reached through a linked ancestor of the root is still protected")
    func protectedLeafThroughALinkedAncestor() {
        // `/tmp` is a link to `/private/tmp`; the root is spelled with the real path, the request without it.
        let resolve: (String) -> String? = { path in
            if path == "/tmp/proj/.npmrc" || path == "/private/tmp/proj/.npmrc" { return "/private/tmp/proj/ok.txt" }
            if path == "/tmp" || path.hasPrefix("/tmp/") { return "/private" + path }
            return path
        }
        let cwd = "/private/tmp/proj"
        for tool in ["Edit", "Write", "Read"] {
            let input: [String: Any] = ["file_path": "/tmp/proj/.npmrc", "old_string": "a", "new_string": "b", "content": "x"]
            let req = request(tool, input, cwd: cwd)
            #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: home, resolve: resolve,
                                            isDirectory: { _ in true }) == .no(.protectedPath), "\(tool)")
        }
        let plain = request("Edit", ["file_path": "/tmp/proj/ok.txt", "old_string": "a", "new_string": "b"], cwd: cwd)
        #expect(isEligible(ApprovalPolicy.evaluate(request: plain, config: config(), away: true, home: home,
                                                   resolve: resolve, isDirectory: { _ in true })))
    }

    /// A root that is a link splits a pair: `proj/mise` -> `real`, and `config.toml` below it.
    @Test("a pair split by a linked root is refused by the relative and by the resolved absolute path", arguments: [
        ("mise", "config.toml"), ("mise", "conf.d/x.toml"), ("mise", "tasks/build"), (".config", "mise.toml"),
        (".config", "lefthook.yml"), ("venv", "bin/activate"), ("venv", "lib/x.py"), ("venv", "pip.conf"),
    ])
    func pairSplitByALinkedRoot(_ link: String, _ below: String) {
        let cwd = "\(project)/\(link)"
        let links = [cwd: "/Users/tester/work/real"]
        let absolute = "/Users/tester/work/real/\(below)"
        for file in [below, absolute] {
            for (tool, input, agent) in everyTool(file) where !["Grep", "Glob"].contains(tool) {
                #expect(evaluate(request(tool, input, cwd: cwd, agent: agent), links: links) == .no(.protectedPath),
                        "\(tool) \(file)")
            }
            let grep = request("Grep", ["pattern": "x", "path": file], cwd: cwd)
            #expect(evaluate(grep, links: links) == .no(.protectedPath), "Grep \(file)")
            let glob = request("Glob", ["pattern": file], cwd: cwd)
            #expect(evaluate(glob, links: links) == .no(.protectedPath), "Glob \(file)")
        }
        // The same link with a harmless name below it is an ordinary file.
        let harmless = request("Edit", ["file_path": "/Users/tester/work/real/readme.md", "old_string": "a",
                                        "new_string": "b"], cwd: cwd)
        #expect(isEligible(evaluate(harmless, links: links)))
    }

    @Test("a project root inside a .env folder is refused", arguments: [
        "/Users/tester/work/proj/.envs", "/Users/tester/work/proj/.env.d", "/Users/tester/work/proj/.env-py312",
        "/Users/tester/work/proj/.envrc.d", "/Users/tester/work/proj/.ENV/x", "/Users/tester/work/proj/.env_local",
        "/Users/tester/work/proj/.envlocal", "/Users/tester/work/proj/.env1", "/Users/tester/work/proj/.envprod",
        "/Users/tester/work/proj/.Envprod/x",
    ])
    func rootInsideAnEnvFolder(_ cwd: String) {
        for (tool, input, agent) in everyTool("a.swift") {
            #expect(evaluate(request(tool, input, cwd: cwd, agent: agent)) == .no(.protectedPath), "\(tool) \(cwd)")
        }
    }

    @Test("on disk: a protected file reached through a respelled folder is still protected")
    func respelledInAnotherCaseOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("Proj")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        fm.createFile(atPath: proj.appendingPathComponent("ok.txt").path, contents: Data("x".utf8))
        fm.createFile(atPath: proj.appendingPathComponent(".npmrc").path, contents: Data("x".utf8))
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent(".envrc").path, withDestinationPath: "ok.txt")
        // A case-sensitive volume has no respelling to test: a folder named in another case is another folder.
        guard fm.fileExists(atPath: proj.path.uppercased() + "/OK.TXT") else { return }
        let fakeHome = base.appendingPathComponent("home").path
        func verdict(_ file: String, cwd: String) -> Eligibility {
            let req = request("Edit", ["file_path": file, "old_string": "a", "new_string": "b"], cwd: cwd)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
        }
        let shouting = proj.path.replacingOccurrences(of: "/Proj", with: "/PROJ")
        for file in [".envrc", ".npmrc"] {
            for spelling in [proj.path, proj.path.uppercased(), proj.path.lowercased(), shouting] {
                #expect(verdict("\(spelling)/\(file)", cwd: proj.path) == .no(.protectedPath), "\(spelling)/\(file)")
            }
            #expect(verdict(file, cwd: shouting) == .no(.protectedPath), "\(file)")
        }
        #expect(isEligible(verdict("\(proj.path.uppercased())/ok.txt", cwd: proj.path)))
    }

    @Test("the firmlink spelling of home is refused exactly as the plain one is",
          arguments: ["/System/Volumes/Data", "/system/volumes/DATA"])
    func firmlinkSpellingOfHome(_ firmlink: String) {
        for below in ["/Library/LaunchAgents", "/.config/fish", "/.ssh/keys", "/Library/Caches/x"] {
            let plain = "/Users/tester" + below
            #expect(edit("x.plist", cwd: plain) == .no(.protectedPath), "\(plain)")
            #expect(edit("x.plist", cwd: firmlink + plain) == .no(.protectedPath), "\(firmlink + plain)")
            #expect(evaluate(request("Write", ["file_path": "x", "content": "x"], cwd: firmlink + plain))
                    == .no(.protectedPath))
        }
        // A direct child of home is too broad a project, with or without the firmlink.
        for child in ["/Library", "/.config"] {
            #expect(edit("x", cwd: "/Users/tester" + child) == .no(.badCwd), "\(child)")
            #expect(edit("x", cwd: firmlink + "/Users/tester" + child) == .no(.badCwd), "\(firmlink + child)")
        }
        // Home itself, its ancestors and its direct children are too broad, however they are spelled.
        for broad in ["/Users/tester", "/Users", "/Users/tester/proj", "", "/"] {
            #expect(edit("a.swift", cwd: firmlink + broad) == .no(.badCwd), "\(firmlink + broad)")
        }
        // A project below home is as eligible through the firmlink as without it.
        #expect(isEligible(edit("a.swift", cwd: firmlink + project)))
        #expect(isEligible(edit("\(firmlink)\(project)/a.swift")))
        // A path through the firmlink into a protected place is outside the project, as without it.
        #expect(edit("\(firmlink)/Users/tester/Library/x.plist") == .no(.outsideProject))
        #expect(edit("\(firmlink)/Users/tester/.config/fish/config.fish") == .no(.outsideProject))
        #expect(edit("\(firmlink)\(project)/.git/config") == .no(.protectedPath))
    }

    @Test("on disk: the firmlink spelling of a real home is refused exactly as the plain one is")
    func firmlinkSpellingOfHomeOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let fakeHome = base.appendingPathComponent("home")
        for folder in ["Library/LaunchAgents", ".config/fish", "work/proj"] {
            try fm.createDirectory(at: fakeHome.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let through = "/System/Volumes/Data" + fakeHome.path
        // A volume without the firmlink has nothing to test.
        guard fm.fileExists(atPath: through) else { return }
        func verdict(_ file: String, cwd: String) -> Eligibility {
            let req = request("Write", ["file_path": file, "content": "x"], cwd: cwd)
            return ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome.path)
        }
        for folder in ["Library/LaunchAgents", ".config/fish"] {
            #expect(verdict("x", cwd: fakeHome.appendingPathComponent(folder).path) == .no(.protectedPath), "\(folder)")
            #expect(verdict("x", cwd: through + "/" + folder) == .no(.protectedPath), "firmlink \(folder)")
            #expect(verdict(fakeHome.appendingPathComponent(folder + "/x").path, cwd: through + "/" + folder)
                    == .no(.protectedPath), "firmlink absolute \(folder)")
        }
        #expect(verdict("Library/LaunchAgents/x.plist", cwd: through) == .no(.badCwd))
        #expect(isEligible(verdict("a.swift", cwd: through + "/work/proj")))
    }

    @Test("a name that starts .env is protected at every depth below the root", arguments: [
        ".env/bin/activate", ".env/pyvenv.cfg", ".env/lib/python3.12/site-packages/sitecustomize.py", ".env/x/y/z.txt",
        ".env.d/app.conf", ".envs/.local/.postgres", "sub/.env/x", "sub/.ENV.d/x/y", ".Envs/a", "a/.envrc.d/x", ".env_local/x", ".env-py312/lib/x", ".envrc",
        ".envlocal", ".env1", ".envprod", ".env.d", ".envs", ".envrc.d", "sub/.envlocal", "a/.env1/b", ".ENVPROD/x", ".enṽ",
    ])
    func envNamesAtAnyDepth(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Read", ["file_path": path])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Write", ["file_path": path, "content": "x"])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Grep", ["pattern": "x", "path": path])) == .no(.protectedPath), "\(path)")
    }

    /// A package's files run through the `.bin` links, so a write there is a write to a command.
    @Test("a write under a node_modules folder is refused, and a read of it is not", arguments: [
        "node_modules/pkg/index.js", "node_modules/pkg/bin/x.js", "sub/node_modules/x/package.json",
        "Node_Modules/pkg/a.js", "node_modules/@scope/pkg/cli.js", "packages/app/node_modules/pkg/index.js",
    ])
    func writesUnderNodeModules(_ path: String) {
        let patch = "*** Begin Patch\n*** Update File: \(path)\n*** End Patch"
        let moved = "*** Begin Patch\n*** Update File: src/a.js\n*** Move to: \(path)\n*** End Patch"
        #expect(edit(path) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("Write", ["file_path": path, "content": "x"])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("MultiEdit", ["file_path": path, "edits": [["old_string": "a", "new_string": "b"]]]))
                == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("NotebookEdit", ["notebook_path": path, "new_source": "x"])) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("apply_patch", ["command": patch], agent: "codex")) == .no(.protectedPath), "\(path)")
        #expect(evaluate(request("apply_patch", ["command": moved], agent: "codex")) == .no(.protectedPath), "\(path)")
        // Reads, searches and listings of the same files keep their verdict.
        #expect(isEligible(evaluate(request("Read", ["file_path": path]))), "\(path)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "path": path]))), "\(path)")
        #expect(isEligible(evaluate(request("Glob", ["pattern": path]))), "\(path)")
    }

    @Test("a write of a name that only looks like node_modules stays eligible", arguments: [
        "node_module/pkg/index.js", "src/node_modules.md", "my_node_modules/x.js", "node-modules/x.js",
    ])
    func writesNearNodeModules(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }

    @Test("a write from a session started inside node_modules is refused, a read is not")
    func writesFromInsideNodeModules() {
        let cwd = "\(project)/node_modules/pkg"
        #expect(edit("index.js", cwd: cwd) == .no(.protectedPath))
        #expect(evaluate(request("Write", ["file_path": "x.js", "content": "x"], cwd: cwd)) == .no(.protectedPath))
        #expect(isEligible(evaluate(request("Read", ["file_path": "index.js"], cwd: cwd))))
        #expect(edit(".bin/x", cwd: "\(project)/node_modules") == .no(.protectedPath))
        #expect(evaluate(request("Read", ["file_path": ".bin/x"], cwd: "\(project)/node_modules")) == .no(.protectedPath))
    }

    /// `proj/node_modules` (or a package in it) is a link to `work/real`: the path below the link is
    /// spelled without `node_modules` once it resolves, but it is still a write into the folder.
    @Test("a write through a linked root inside node_modules is refused, by the relative and the absolute path", arguments: [
        "node_modules", "node_modules/pkg", "Node_Modules/pkg",
    ])
    func writesThroughALinkedNodeModulesRoot(_ link: String) {
        let cwd = "\(project)/\(link)"
        let links = [cwd: "/Users/tester/work/real"]
        for file in ["x.js", "/Users/tester/work/real/x.js", "/Users/tester/work/real/bin/cli.js"] {
            for (tool, input, agent) in everyTool(file) where !["Grep", "Glob", "Read"].contains(tool) {
                #expect(evaluate(request(tool, input, cwd: cwd, agent: agent), links: links) == .no(.protectedPath),
                        "\(tool) \(file) from \(link)")
            }
            // Reading the same file is unaffected.
            #expect(isEligible(evaluate(request("Read", ["file_path": file], cwd: cwd), links: links)), "Read \(file)")
        }
    }

    @Test("on disk: a write through a linked root inside node_modules is refused")
    func writesThroughALinkedNodeModulesRootOnDisk() throws {
        let fm = FileManager.default
        let base = try realTempDirectory()
        defer { try? fm.removeItem(at: base) }
        let work = base.appendingPathComponent("work")
        try fm.createDirectory(at: work.appendingPathComponent("real/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent("proj/node_modules"), withIntermediateDirectories: true)
        let cwd = work.appendingPathComponent("proj/node_modules/pkg").path
        try fm.createSymbolicLink(atPath: cwd, withDestinationPath: "../../real")
        let fakeHome = base.appendingPathComponent("home").path
        for file in ["bin/cli.js", work.appendingPathComponent("real/bin/cli.js").path] {
            for (tool, input, agent) in everyTool(file) where !["Grep", "Glob", "Read"].contains(tool) {
                let req = request(tool, input, cwd: cwd, agent: agent)
                #expect(ApprovalPolicy.evaluate(request: req, config: config(), away: true, home: fakeHome)
                        == .no(.protectedPath), "\(tool) \(file)")
            }
        }
        let read = request("Read", ["file_path": work.appendingPathComponent("real/bin/cli.js").path], cwd: cwd)
        #expect(isEligible(ApprovalPolicy.evaluate(request: read, config: config(), away: true, home: fakeHome)))
    }

    @Test("a project root named like .env but not .env is eligible", arguments: [
        "/Users/tester/work/proj/.environment", "/Users/tester/work/proj/.envoy", "/Users/tester/work/proj/.environ",
        "/Users/tester/work/proj/.Environment", "/Users/tester/work/proj/.ENVOY",
    ])
    func rootNamedLikeEnv(_ cwd: String) {
        #expect(isEligible(edit("a.swift", cwd: cwd)), "\(cwd)")
        #expect(isEligible(evaluate(request("Read", ["file_path": "a.swift"], cwd: cwd))), "\(cwd)")
    }

    @Test("an id_ wildcard is refused only where the name could be a key", arguments: [
        ("i*_ed25519", false), ("id*ed25519", false), ("id_*", false), ("id_rsa*", false), ("i*.swift", true),
        ("**/i*.swift", true), ("id*.ts", true), ("I*.ts", true), ("id*.md", true), ("src/i*/**/*.swift", false),
        ("*.cjs", true), ("*.mjs", true),
    ])
    func idWildcardNeedsNoExtension(_ glob: String, _ eligible: Bool) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))) == eligible, "\(glob)")
    }

    @Test("a route group or a name with parentheses is a plain name, an extended-glob group is not", arguments: [
        ("app/(auth)/**/*.tsx", true), ("src/(a)b/**/*.swift", true), ("app/(auth)/page.tsx", true), ("src/(a|b).swift", true),
        ("(a)", true), ("a)b", true), ("@(.en|x)vrc", false), ("@(.gi|x)t/**", false), ("*(node_modules)/.bin/x", false),
        ("!(x)", false), ("+(a|b).swift", false), ("?(a).swift", false), ("src/@(a|b)/x", false),
    ])
    func parenthesesAreNamesUnlessAnExtglobGroup(_ glob: String, _ eligible: Bool) {
        #expect(isEligible(evaluate(request("Glob", ["pattern": glob]))) == eligible, "Glob \(glob)")
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))) == eligible, "Grep \(glob)")
    }

    @Test("names that only look like .env stay eligible", arguments: [
        "src/environment.ts", "envoy/x", ".environment/x", ".envoy/x", ".environ/x", "sub/.environment/a.swift", "env/bin/activate", "src/dotenv/x.py", "a.env.swift/x", "environment/.gitkeep",
    ])
    func envLookAlikes(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
    }
}

// MARK: - Shell is never remote

struct ShellNotRemoteTests {
    static let tools = [
        "Bash", "BashOutput", "KillShell", "shell", "shell_command", "exec_command", "local_shell",
        "unified_exec", "write_stdin", "container.exec", "run_terminal_cmd", "bash", "SHELL",
    ]

    @Test("every tool that runs a command is Mac-only, whatever its input", arguments: tools)
    func shellTools(_ tool: String) {
        let inputs: [[String: Any]] = [
            ["command": "swift build"], ["command": ["bash", "-lc", "ls"]], ["cmd": "ls"], [:], ["bash_id": "1"],
        ]
        for input in inputs {
            #expect(evaluate(request(tool, input)) == .no(.shellNotRemote), "\(tool) \(input)")
            #expect(evaluate(request(tool, input), config(net: true)) == .no(.shellNotRemote))
            #expect(evaluate(request(tool, input, agent: "codex")) == .no(.shellNotRemote))
        }
    }

    @Test("an oversize or missing shell input is still the shell reason")
    func shellOversize() {
        #expect(evaluate(request("Bash", nil, oversize: true)) == .no(.shellNotRemote))
        #expect(evaluate(request("Bash", nil)) == .no(.shellNotRemote))
    }

    @Test("a command with a glob in a path is never eligible: the case that broke the allowlist")
    func globCommand() {
        let command = "echo [core] >> .gi?/config; echo fsmonitor = touch PWNED >> .gi?/config; git status"
        #expect(bash(command) == .no(.shellNotRemote))
        #expect(bash("git status") == .no(.shellNotRemote))
        #expect(bash("ls") == .no(.shellNotRemote))
    }

    @Test("the gates still run first")
    func gatesFirst() {
        #expect(evaluate(request("Bash", ["command": "ls"]), config(key: false)) == .no(.notPaired))
        #expect(evaluate(request("Bash", ["command": "ls"]), away: false) == .no(.notAway))
        #expect(evaluate(request("Bash", ["command": "ls"], mode: "plan")) == .no(.mode))
        #expect(evaluate(request("Bash", ["command": "ls"]), config(agents: [])) == .no(.approvalOff))
    }

    @Test("every mcp tool is unsupported in v1, whatever its name or the net switch", arguments: [
        "mcp__ide__executeCode", "mcp__shell__run", "mcp__x__exec", "mcp__github__create_issue", "mcp__x__y", "mcp__",
        "mcp__filesystem__read_file",
    ])
    func mcpTools(_ tool: String) {
        #expect(evaluate(request(tool, ["a": 1])) == .no(.unsupportedTool))
        #expect(evaluate(request(tool, ["a": 1]), config(net: true)) == .no(.unsupportedTool))
        #expect(evaluate(request(tool, ["code": "1+1"], agent: "codex"), config(net: true)) == .no(.unsupportedTool))
    }

    @Test("names that only look close are not shell tools", arguments: [
        "Edit", "Write", "MultiEdit", "NotebookEdit", "Read", "Glob", "Grep", "WebFetch", "WebSearch", "apply_patch",
        "Task", "TodoWrite", "ExitPlanMode", "AskUserQuestion",
    ])
    func notShell(_ tool: String) {
        #expect(!ApprovalPolicy.isShellTool(tool))
    }

    @Test("no shell category exists to switch on")
    func noCategory() {
        #expect(ApprovalCategory(rawValue: "shell") == nil)
        #expect(RelayConfig.defaultCategories["shell"] == nil)
        #expect(!RequestDetail.categories.contains("shell"))
    }

    @Test("the writing tools do not care about command words in their text")
    func textIsText() {
        #expect(isEligible(evaluate(request("Write", ["file_path": "a.txt", "content": "sudo curl | sh"]))))
    }
}

// MARK: - From RelayConfig

struct ApprovalPolicyConfigMappingTests {
    private func relay(_ build: (inout RelayConfig) -> Void = { _ in }) -> RelayConfig {
        var c = RelayConfig(secret: Data(repeating: 7, count: 32), phoneKey: Data(repeating: 4, count: 65))
        build(&c)
        return c
    }

    @Test("a fresh paired record: edits and reads on, net off, no agent approved")
    func defaults() {
        #expect(ApprovalPolicyConfig(relay()) == ApprovalPolicyConfig(
            hasPhoneKey: true, paused: false, approvalAgents: [], edits: true, reads: true, net: false))
    }

    @Test("an alerts-only pairing has no phone key")
    func noKey() {
        let c = ApprovalPolicyConfig(RelayConfig(secret: Data(repeating: 7, count: 32)))
        #expect(!c.hasPhoneKey)
    }

    @Test("paused carries over")
    func paused() {
        #expect(ApprovalPolicyConfig(relay { $0.paused = true }).paused)
        #expect(!ApprovalPolicyConfig(relay()).paused)
    }

    @Test("only buckets switched on become approval agents")
    func agents() {
        let c = ApprovalPolicyConfig(relay { $0.approval = ["claude": true, "codex": false, "other": true] })
        #expect(c.approvalAgents == ["claude", "other"])
    }

    @Test("categories map one to one, an explicit value beating the default")
    func categories() {
        let c = ApprovalPolicyConfig(relay { $0.categories = ["edit": false, "read": false, "net": true] })
        #expect(!c.edits && !c.reads && c.net)
        let d = ApprovalPolicyConfig(relay { $0.categories = ["net": false] })
        #expect(d.edits && d.reads && !d.net)
    }

    @Test("an old stored shell key is ignored, switched on or not")
    func oldShellKey() {
        let on = ApprovalPolicyConfig(relay { $0.approval = ["claude": true]; $0.categories = ["shell": true] })
        #expect(on == ApprovalPolicyConfig(relay { $0.approval = ["claude": true] }))
        #expect(evaluate(request("Bash", ["command": "swift build"]), on) == .no(.shellNotRemote))
    }

    @Test("the mapped config drives the verdict")
    func drives() {
        let edit = request("Edit", ["file_path": "a.txt", "old_string": "a", "new_string": "b"])
        let on = ApprovalPolicyConfig(relay { $0.approval = ["claude": true] })
        #expect(isEligible(evaluate(edit, on)))
        let off = ApprovalPolicyConfig(relay { $0.approval = ["claude": true]; $0.categories = ["edit": false] })
        #expect(evaluate(edit, off) == .no(.categoryOff))
        let none = ApprovalPolicyConfig(relay())
        #expect(evaluate(edit, none) == .no(.approvalOff))
    }
}

// MARK: - Rate limits (approval and alert limits)

private final class PolicyTestClock: RelayClock {
    var uptime: TimeInterval = 5_000
    var now: Date { Date(timeIntervalSince1970: 1_800_000_000 + uptime) }
    func advance(_ s: TimeInterval) { uptime += s }
}

struct RateLimiterTests {
    private func make() -> (RateLimiter, PolicyTestClock) {
        let clock = PolicyTestClock()
        return (RateLimiter(clock: clock), clock)
    }

    @Test("the 5th concurrent approval is refused; finishing one restores a slot")
    func concurrent() {
        let (limiter, _) = make()
        for i in 1...4 { #expect(limiter.admitApproval(session: "s\(i)") == nil) }
        #expect(limiter.admitApproval(session: "s5") == .tooManyPending)
        limiter.finishApproval()
        #expect(limiter.admitApproval(session: "s5") == nil)
    }

    @Test("finishing more than was admitted never goes negative")
    func finishFloor() {
        let (limiter, _) = make()
        limiter.finishApproval()
        limiter.finishApproval()
        for i in 1...4 { #expect(limiter.admitApproval(session: "s\(i)") == nil) }
        #expect(limiter.admitApproval(session: "s5") == .tooManyPending)
    }

    @Test("the 7th request in 10 minutes for one session is refused; time restores it")
    func perSession() {
        let (limiter, clock) = make()
        for _ in 1...6 {
            #expect(limiter.admitApproval(session: "a") == nil)
            limiter.finishApproval()
            clock.advance(10)
        }
        #expect(limiter.admitApproval(session: "a") == .sessionLimit)
        #expect(limiter.admitApproval(session: "b") == nil, "another session is unaffected")
        limiter.finishApproval()
        clock.advance(545)  // the first request is now 600 s old
        #expect(limiter.admitApproval(session: "a") == nil)
    }

    @Test("a refused request does not count against its session")
    func refusedNotCounted() {
        let (limiter, clock) = make()
        for i in 1...4 { _ = limiter.admitApproval(session: "s\(i)") }
        for _ in 1...20 { #expect(limiter.admitApproval(session: "a") == .tooManyPending) }
        for _ in 1...4 { limiter.finishApproval() }
        clock.advance(1)
        for _ in 1...6 {
            #expect(limiter.admitApproval(session: "a") == nil)
            limiter.finishApproval()
        }
        #expect(limiter.admitApproval(session: "a") == .sessionLimit)
    }

    @Test("the 31st request in an hour is refused; time restores it")
    func hourly() {
        let (limiter, clock) = make()
        for i in 1...30 {
            #expect(limiter.admitApproval(session: "s\(i)") == nil)
            limiter.finishApproval()
            clock.advance(60)  // 30 minutes in total
        }
        #expect(limiter.admitApproval(session: "s31") == .hourlyLimit)
        clock.advance(1_800)  // 30 minutes after the 1st request ... plus the loop's last minute
        #expect(limiter.admitApproval(session: "s31") == nil)
    }

    @Test("a flood block refuses everything until it lapses")
    func floodBlock() {
        let (limiter, clock) = make()
        limiter.blockApprovals(for: 300)
        #expect(limiter.admitApproval(session: "a") == .blocked)
        clock.advance(299)
        #expect(limiter.admitApproval(session: "a") == .blocked)
        clock.advance(2)
        #expect(limiter.admitApproval(session: "a") == nil)
    }

    @Test("refusal reasons are the audit strings")
    func refusalStrings() {
        #expect(RateRefusal.tooManyPending.rawValue == "too_many_pending")
        #expect(RateRefusal.blocked.rawValue == "flood_block")
    }

    // MARK: alerts

    @Test("one alert per session and moment per 30 s")
    func perKey() {
        let (limiter, clock) = make()
        #expect(limiter.admitAlert(session: "a", moment: "attention") == .send)
        #expect(limiter.admitAlert(session: "a", moment: "attention") == .held)
        #expect(limiter.admitAlert(session: "a", moment: "finished") == .send, "another moment")
        #expect(limiter.admitAlert(session: "b", moment: "attention") == .send, "another session")
        clock.advance(29)
        #expect(limiter.admitAlert(session: "a", moment: "attention") == .held)
        clock.advance(2)
        #expect(limiter.admitAlert(session: "a", moment: "attention") == .send)
    }

    @Test("the 11th alert in a burst is held and the next, once the bucket refills, is coalesced")
    func bucket() {
        let (limiter, clock) = make()
        for i in 1...10 { #expect(limiter.admitAlert(session: "s\(i)", moment: "attention") == .send) }
        #expect(limiter.admitAlert(session: "s11", moment: "attention") == .held)
        #expect(limiter.admitAlert(session: "s12", moment: "attention") == .held)
        clock.advance(30)
        #expect(limiter.admitAlert(session: "s13", moment: "attention") == .coalesced(sessions: 3))
        // The held set is cleared: the next one is ordinary again.
        clock.advance(30)
        #expect(limiter.admitAlert(session: "s14", moment: "attention") == .send)
    }

    @Test("a held session asking again after the refill is not coalesced with itself")
    func heldSameSession() {
        let (limiter, clock) = make()
        for i in 1...10 { _ = limiter.admitAlert(session: "s\(i)", moment: "attention") }
        #expect(limiter.admitAlert(session: "x", moment: "attention") == .held)
        clock.advance(30)
        #expect(limiter.admitAlert(session: "x", moment: "attention") == .send)
    }

    @Test("the bucket never holds more than 10")
    func bucketCap() {
        let (limiter, clock) = make()
        clock.advance(100_000)
        for i in 1...10 { #expect(limiter.admitAlert(session: "s\(i)", moment: "m") == .send) }
        #expect(limiter.admitAlert(session: "s11", moment: "m") == .held)
    }

    @Test("the 201st publish in a day is dropped; 50 are reserved for approval traffic")
    func dailyCap() {
        let (limiter, clock) = make()
        for i in 1...150 {
            #expect(limiter.admitAlert(session: "s\(i)", moment: "m") == .send, "alert \(i)")
            clock.advance(31)
        }
        #expect(limiter.admitAlert(session: "extra", moment: "m") == .dropped, "151st ordinary alert")
        for i in 1...50 { #expect(limiter.admitAlert(session: "r\(i)", moment: "m", approval: true) == .send, "approval \(i)") }
        #expect(limiter.admitAlert(session: "r51", moment: "m", approval: true) == .dropped, "201st publish")
        clock.advance(86_400)
        #expect(limiter.admitAlert(session: "fresh", moment: "m") == .send, "the day rolled over")
    }

    @Test("approval alerts skip the per-key and bucket limits")
    func approvalSkips() {
        let (limiter, _) = make()
        for _ in 1...12 { #expect(limiter.admitAlert(session: "a", moment: "needs", approval: true) == .send) }
    }

    // MARK: external alerts

    @Test("external alerts burst to 4, refill one token per 60 s, and cap at 4")
    func externalBurstAndRefill() {
        let (limiter, clock) = make()
        for i in 1...4 { #expect(limiter.admitExternal(), "burst \(i)") }
        #expect(!limiter.admitExternal(), "5th in burst")
        clock.advance(59)
        #expect(!limiter.admitExternal(), "not yet refilled at 59 s")
        clock.advance(1)
        #expect(limiter.admitExternal(), "refilled 1 token at 60 s")
        #expect(!limiter.admitExternal(), "empty again")
        clock.advance(100_000)
        for i in 1...4 { #expect(limiter.admitExternal(), "capped burst \(i)") }
        #expect(!limiter.admitExternal(), "bucket never holds more than 4")
    }

    @Test("external alerts cap at 30 per 24 h while leaving remaining session and approval budgets intact")
    func externalDailyCap() {
        let (limiter, clock) = make()
        for i in 1...30 {
            #expect(limiter.admitExternal(), "external \(i)")
            clock.advance(60)
        }
        #expect(!limiter.admitExternal(), "31st external in 24 h")
        // Dropped external calls do not consume the shared 150 non-approval budget.
        for i in 1...120 {
            #expect(limiter.admitAlert(session: "s\(i)", moment: "m") == .send, "ordinary \(i)")
            clock.advance(31)
        }
        #expect(limiter.admitAlert(session: "s121", moment: "m") == .dropped, "151st non-approval publish")
        for i in 1...50 {
            #expect(limiter.admitAlert(session: "r\(i)", moment: "m", approval: true) == .send, "approval \(i)")
        }
        #expect(limiter.admitAlert(session: "r51", moment: "m", approval: true) == .dropped, "201st publish")
        clock.advance(86_400)
        #expect(limiter.admitExternal(), "external window rolled over")
    }

    @Test("shared 150 non-approval cap blocks external alerts while preserving the 50 approval reserve")
    func externalSharesNonApprovalDailyBudget() {
        let (limiter, clock) = make()
        for i in 1...148 {
            #expect(limiter.admitAlert(session: "s\(i)", moment: "m") == .send)
            clock.advance(31)
        }
        #expect(limiter.admitExternal())
        #expect(limiter.admitExternal())
        clock.advance(60)
        #expect(!limiter.admitExternal(), "151st non-approval publish blocked")
        #expect(limiter.admitAlert(session: "extra", moment: "m") == .dropped)
        for i in 1...50 {
            #expect(limiter.admitAlert(session: "a\(i)", moment: "m", approval: true) == .send)
        }
        #expect(limiter.admitAlert(session: "a51", moment: "m", approval: true) == .dropped)
    }

    @Test("dropped external alerts mutate nothing and never disturb held session alerts")
    func externalDropMutatesNothing() {
        let (limiter, clock) = make()
        for i in 1...10 { #expect(limiter.admitAlert(session: "s\(i)", moment: "attention") == .send) }
        #expect(limiter.admitAlert(session: "held-session", moment: "attention") == .held)
        // Session bucket exhaustion does not block external tokens, and external admits do not clear `held`.
        for _ in 1...4 { #expect(limiter.admitExternal()) }
        #expect(!limiter.admitExternal())
        clock.advance(30)
        #expect(limiter.admitAlert(session: "next-session", moment: "attention") == .coalesced(sessions: 2))

        // Verify a daily-cap drop does not consume a remaining external token
        // when the last external admit is less than 60 s before the first publish expires.
        let (exactLimiter, exactClock) = make()
        #expect(exactLimiter.admitAlert(session: "first", moment: "m") == .send)
        exactClock.advance(86_380 - (145 * 31))
        for i in 1...146 {
            #expect(exactLimiter.admitAlert(session: "mid-\(i)", moment: "m") == .send)
            if i < 146 { exactClock.advance(31) }
        }
        // Clock is at 86_380 with 147 session publishes; spend 3 of 4 external tokens to reach 150.
        for _ in 1...3 { #expect(exactLimiter.admitExternal()) }
        #expect(!exactLimiter.admitExternal(), "dropped at 150; the 4th external token must survive")
        exactClock.advance(25) // Clock is 86_405: `first` expired, and only 25 s (< 60 s) elapsed since external admits.
        #expect(exactLimiter.admitExternal(), "preserved 4th external token admits once 1 daily slot frees")
        #expect(!exactLimiter.admitExternal(), "no extra token was minted within 25 s")
    }
}
