import Foundation
import Testing
@testable import Bellhop

// MARK: - Fixtures

private let home = "/Users/tester"
private let project = "/Users/tester/work/proj"

/// A resolver over a made-up filesystem: `links` maps a path to what it really is, and
/// applies to that path and everything below it. Nothing touches the disk.
private func fakeResolve(_ links: [String: String] = [:]) -> (String) -> String {
    { path in
        for (from, to) in links where path == from || path.hasPrefix(from + "/") {
            return to + path.dropFirst(from.count)
        }
        return path
    }
}

private func config(
    key: Bool = true, paused: Bool = false, agents: Set<String> = ["claude", "codex"],
    edits: Bool = true, reads: Bool = true, shell: Bool = false, net: Bool = false
) -> ApprovalPolicyConfig {
    ApprovalPolicyConfig(hasPhoneKey: key, paused: paused, approvalAgents: agents,
                         edits: edits, reads: reads, shell: shell, net: net)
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
    links: [String: String] = [:]
) -> Eligibility {
    ApprovalPolicy.evaluate(request: req, config: cfg, away: away, home: home, resolve: fakeResolve(links))
}

private func edit(_ path: String, cwd: String = project, links: [String: String] = [:]) -> Eligibility {
    evaluate(request("Edit", ["file_path": path, "old_string": "a", "new_string": "b"], cwd: cwd), links: links)
}

private func bash(_ command: String, cwd: String = project) -> Eligibility {
    evaluate(request("Bash", ["command": command], cwd: cwd), config(shell: true))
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

// MARK: - Rules 1 to 4

struct ApprovalGateTests {
    @Test("an Edit inside the project, away, approval on, is eligible and shows the whole change")
    func editEligible() {
        let result = edit("src/main.swift")
        guard case .eligible(.edit, let show) = result else { Issue.record("got \(result)"); return }
        #expect(show.contains("Edit /Users/tester/work/proj/src/main.swift"))
        #expect(show.contains("--- replace\na\n--- with\nb"))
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
        #expect(one?.contains("--- replace\na") == true && one?.contains("every occurrence") == false)
        let off = show(["file_path": "a.swift", "old_string": "a", "new_string": "b", "replace_all": false])
        #expect(off == one)
        let all = show(["file_path": "a.swift", "old_string": "a", "new_string": "b", "replace_all": true])
        #expect(all?.contains("--- replace (every occurrence)\na\n--- with\nb") == true)
        let multi = show(["file_path": "a.swift", "edits": [
            ["old_string": "x", "new_string": "y", "replace_all": true], ["old_string": "p", "new_string": "q"],
        ]], tool: "MultiEdit")
        #expect(multi?.contains("--- replace (every occurrence)\nx") == true)
        #expect(multi?.contains("--- replace\np") == true)
        #expect(evaluate(request("Edit", ["file_path": "a.swift", "old_string": "a", "new_string": "b",
                                           "replace_all": "yes"])) == .no(.malformed))
        #expect(evaluate(request("MultiEdit", ["file_path": "a.swift", "edits": [
            ["old_string": "x", "new_string": "y", "replace_all": 5]]])) == .no(.malformed))
    }

    @Test("a Grep whose glob names a protected file or folder is refused", arguments: [
        ".env", ".env*", "*.env", "**/.env.local", ".git/**", "**/.git/config", ".ssh/*", "*.pem", "**/*.key",
        "id_rsa*", "**/id_*", "CLAUDE.md", "AGENTS.md", ".github/**", "**/.aws/credentials", ".claude/**",
        "node_modules/.bin/*", "**/{.env,.git}/*", "*.{pem,key}", ".npmrc", ".ZSHRC", "*/.GNUPG/*",
    ])
    func grepGlobProtected(_ glob: String) {
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob, "path": "src"])) == .no(.protectedPath), "\(glob)")
    }

    @Test("a Grep with an ordinary glob stays eligible", arguments: [
        "*.swift", "**/*.md", "src/**", "*.{swift,m}", "Sources/**/*.swift", "Tests/*Tests.swift", "!vendor/**",
        "**/valid_*.swift",
    ])
    func grepGlobOrdinary(_ glob: String) {
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x", "glob": glob]))), "\(glob)")
    }

    @Test("a glob with unbalanced braces or too many alternatives is refused, balanced ones are expanded")
    func grepGlobBraces() {
        func verdict(_ glob: String) -> Eligibility { evaluate(request("Grep", ["pattern": "x", "glob": glob])) }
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
        #expect(evaluate(request("Grep", ["pattern": "x", "glob": glob])) == .no(.protectedPath), "\(glob)")
    }

    @Test("the phone is shown the Grep's glob, type and path")
    func grepShowsEverything() {
        let result = evaluate(request("Grep", ["pattern": "TODO", "path": "src", "glob": "*.swift", "type": "swift"]))
        #expect(result == .eligible(.read, "Grep TODO\nin /Users/tester/work/proj/src\nglob: *.swift\ntype: swift"))
        #expect(evaluate(request("Grep", ["pattern": "TODO"])) == .eligible(.read, "Grep TODO\nin /Users/tester/work/proj"))
        #expect(evaluate(request("Grep", ["pattern": "x", "type": "swift"]))
                == .eligible(.read, "Grep x\nin /Users/tester/work/proj\ntype: swift"))
    }

    @Test("a Grep type, or a Grep or Glob path, that is not a string is malformed")
    func readFieldTypes() {
        #expect(evaluate(request("Grep", ["pattern": "x", "type": 5])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": 5])) == .no(.malformed))
        #expect(evaluate(request("Grep", ["pattern": "x", "path": ["src"]])) == .no(.malformed))
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": 5])) == .no(.malformed))
    }

    @Test("apply_patch may name its working directory, but only the session's own", arguments: [
        ("workdir", "/Users/tester/work/proj"), ("workdir", "."), ("workdir", "src/.."), ("cwd", "/Users/tester/work/proj"),
        ("cwd", "./"), ("workdir", "/Users/tester/work/proj/"), ("workdir", "~/work/proj"),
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

    @Test("shell and net run only when their switch is on")
    func categoriesOptIn() {
        #expect(evaluate(request("Bash", ["command": "swift build"]), config(shell: false)) == .no(.categoryOff))
        #expect(evaluate(request("Bash", ["command": "swift build"]), config(shell: true))
                == .eligible(.shell, "swift build"))
        #expect(evaluate(request("WebFetch", ["url": "https://example.test"])) == .no(.categoryOff))
        #expect(evaluate(request("mcp__x__y", ["a": 1])) == .no(.categoryOff))
        let net = evaluate(request("WebFetch", ["url": "https://example.test/a"]), config(net: true))
        guard case .eligible(.net, let show) = net else { Issue.record("got \(net)"); return }
        #expect(show.hasPrefix("WebFetch\n"))
        #expect(show.contains("https://example.test/a"))
        #expect(isEligible(evaluate(request("mcp__x__y", ["a": 1]), config(net: true))))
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
        #expect(evaluate(request(tool, ["x": 1]), config(shell: true, net: true)) == .no(.unsupportedTool))
    }

    @Test("oversize input is never eligible; missing input is malformed")
    func oversize() {
        #expect(evaluate(request("Bash", nil, oversize: true), config(shell: true)) == .no(.oversize))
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
        ToolCase("Bash", #"{"command":""}"#),
        ToolCase("Bash", "{}"),
    ])
    func malformed(_ c: ToolCase) {
        #expect(evaluate(request(c.tool, c.input), config(shell: true)) == .no(.malformed))
    }
}

// MARK: - Detail size and secrets (rule 8)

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

    @Test("a redaction hit in what would be sent makes the request Mac-only")
    func secretInShow() {
        let key = "sk-" + String(repeating: "a1b2", count: 6)
        #expect(evaluate(request("Write", ["file_path": "a.txt", "content": "KEY=\(key)"])) == .no(.secret))
        #expect(evaluate(request("Bash", ["command": "echo \(key)"]), config(shell: true)) == .no(.secret))
        #expect(evaluate(request("Read", ["file_path": "a"], title: "token: \(key)")) == .no(.secret))
        #expect(evaluate(request("Read", ["file_path": "a"], cwd: "/Users/tester/work/password=hunter2x")) == .no(.secret))
    }

    @Test("an ordinary change has no hit")
    func noSecret() {
        #expect(isEligible(evaluate(request("Write", ["file_path": "a.txt", "content": "let x = 1\n"]))))
    }
}

// MARK: - Project containment and protected paths (rules 5 and 6)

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
        #expect(edit("~/work/proj/a.swift") == .eligible(.edit, "Edit /Users/tester/work/proj/a.swift\n--- replace\na\n--- with\nb"))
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
        "/Users/tester/.codex/work/x",
    ])
    func projectInsideProtectedLocation(_ cwd: String) {
        #expect(edit("a.swift", cwd: cwd) == .no(.protectedPath), "\(cwd)")
        #expect(evaluate(request("Read", ["file_path": "a.swift"], cwd: cwd)) == .no(.protectedPath), "\(cwd)")
    }

    @Test("an absolute path into Library or a protected location is outside the project", arguments: [
        "/Users/tester/Library/Preferences/x.plist", "/Users/tester/Library", "/Users/tester/.ssh/config",
        "/Users/tester/.claude/settings.json", "/Users/tester/.codex/config.toml",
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
        ".zshrc", ".bashrc", ".bash_profile", ".profile", ".zprofile", ".zshenv",
    ])
    func protected(_ path: String) {
        #expect(edit(path) == .no(.protectedPath), "\(path)")
    }

    @Test("look-alike names are not protected", arguments: [
        "environment.swift", "src/envelope.rs", "node_modules/pkg/index.js", "docs/CLAUDE-notes.md",
        "keyboard.swift", "pem.swift", "identity.swift", "bin/tool", "github/readme.md",
    ])
    func notProtected(_ path: String) {
        #expect(isEligible(edit(path)), "\(path)")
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
        #expect(isEligible(evaluate(request("Grep", ["pattern": "x"]))))  // no path means the project
        #expect(evaluate(request("Glob", ["pattern": "*.swift", "path": "/etc"])) == .no(.outsideProject))
    }

    @Test("the real resolver handles a symlink on disk")
    func realResolver() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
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
        let base = fm.temporaryDirectory.appendingPathComponent("bellhop-policy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let proj = base.appendingPathComponent("proj")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        let missing = base.appendingPathComponent("not-there/file").path
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("dangling").path, withDestinationPath: missing)
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("rel").path, withDestinationPath: "../elsewhere/x")
        try fm.createSymbolicLink(atPath: proj.appendingPathComponent("loop").path, withDestinationPath: "loop")
        let resolve = ApprovalPolicy.systemResolve
        let root = resolve(proj.path)
        #expect(resolve(proj.appendingPathComponent("new/deeper/file.txt").path) == root + "/new/deeper/file.txt")
        #expect(resolve(proj.appendingPathComponent("dangling").path) == resolve(base.path) + "/not-there/file")
        #expect(resolve(proj.appendingPathComponent("rel").path) == resolve(base.path) + "/elsewhere/x")
        #expect(resolve(proj.appendingPathComponent("loop").path) == "/.symlink-loop")
        #expect(resolve("/") == "/")
        #expect(resolve("/definitely-not-a-real-top-level-dir/x") == "/definitely-not-a-real-top-level-dir/x")
    }
}

// MARK: - Shell allowlist (rule 7)

struct ShellAllowlistTests {
    @Test("a command made of understood parts is eligible and shown whole", arguments: [
        "swift build", "swift test --filter Foo", "swift build -c release", "ls -la src", "git status", "git diff HEAD~1",
        "git add Sources/x.swift", "git commit -m wip", "git log --oneline -5", "git show HEAD --stat", "git branch",
        "git switch main", "git checkout -b feature", "git stash", "git restore README.md", "git fetch origin",
        "git pull origin main", "git --no-pager log", "rm -rf .build", "rm build/*.o", "echo hi > out.txt",
        "echo hi >> logs/out.txt", "swift build 2>&1 | tail -20", "make > /dev/null 2>&1", "npm run lint && npm test",
        "cat Package.swift | head", "grep -rn sync Sources", "mkdir -p build/out", "CI=1 swift build",
        "NODE_ENV=test npm test", "rg foo Sources", "cat README.md", "make", "make test", "make -j4 all", "npm test",
        "npm run build", "npm ci", "npm install lodash", "yarn", "yarn test", "pnpm lint", "cargo build", "cargo test",
        "cargo fmt -- --check", "cargo clippy", "cargo check", "go build ./...", "go test ./...", "go vet ./...", "pytest",
        "pytest tests/ -x", "python3 -m pytest", "python3 -m unittest discover tests", "wc -l Sources/x.swift",
        "head -n 20 README.md", "stat README.md", "file Package.swift", "diff a.txt b.txt", "echo hi",
        "pwd", "which swift", "true", "find . -name *.swift", "find Sources -type f", "touch a.txt", "cp a.txt b.txt",
        "mv a.txt b.txt", "ls; pwd", "true && ls", "ls || echo none",
    ])
    func eligible(_ command: String) {
        #expect(bash(command) == .eligible(.shell, command), "\(command)")
    }

    @Test("every pattern of rule 7 is refused", arguments: [
        // single words
        "sudo make install", "doas ls", "su root", "su", "security find-generic-password", "launchctl list",
        "osascript -e 'beep'", "crontab -e", "curl https://example.test", "wget https://example.test",
        "nc -l 8080", "ssh host", "scp a host:b", "eval \"$X\"", "/usr/bin/curl x", "SUDO ls",
        "echo a; sudo ls", "ls && curl x",
        // phrases
        "defaults write com.apple.dock autohide -bool true",
        "git push", "git push origin main", "git config user.name x", "git -C sub push", "git -c a=b config --list",
        // substitution and eval-ish
        "echo `whoami`", "echo $(whoami)",
        // pipes into interpreters
        "cat x | sh", "cat x | bash", "cat x | zsh", "cat x | python", "cat x | python3", "cat x | node",
        "cat x |bash", "cat x | /bin/bash -s", "cat x | env bash",
        // chmod/chown/rm outside the project
        "chmod 755 /usr/local/bin/x", "chmod -R 700 ../other", "chown root /etc/hosts", "chown -R me ~/x",
        "chgrp staff /tmp/x", "rm /etc/hosts", "rm -rf /", "rm -rf ../sibling", "rm -rf ~/stuff", "rm -rf $HOME/x",
        "rm -rf $TMPDIR/x", "sudo", "true && rm -rf /var/x", "FOO=1 rm /tmp/x", "env rm /tmp/x", "/bin/rm /tmp/x",
        "rm -- /tmp/x",
        // redirects outside the project
        "echo hi > /etc/hosts", "echo hi >> /tmp/x", "echo hi > ../x", "echo hi 2> /tmp/err", "echo hi &> /tmp/all",
        "echo hi > $HOME/x", "echo hi > '/tmp/x'", "echo hi>/tmp/x", "cat a >~/x",
        // protected locations
        "ls ~/Library/Keychains", "cat ~/.ssh/id_rsa", "ls ~/.claude", "cat ~/.codex/config.toml",
        "cat $HOME/.ssh/config", "cat ${HOME}/Library/x", "cat /Users/tester/.ssh/known_hosts",
        "ls ~/library/Preferences",
    ])
    func denied(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("chmod is not on the list, inside the project or out")
    func chmodBoth() {
        #expect(bash("chmod 755 scripts/run.sh") == .no(.denylist))
        #expect(bash("chmod 755 /usr/bin/run") == .no(.denylist))
    }

    @Test("quotes around targets do not hide them")
    func quotes() {
        #expect(bash("rm -rf \"/tmp/x\"") == .no(.denylist))
        #expect(bash("echo x > \"/tmp/x\"") == .no(.denylist))
        #expect(bash("echo x > \"out.txt\"") == .no(.denylist))
    }

    @Test("words that only contain a denied word are fine", arguments: [
        "swift build --disable-sandbox", "make sync", "ls src/ssh.swift", "echo concurrent", "git commit -m wip",
        "cat Sources/Bellhop/security.swift", "make test",
    ])
    func substrings(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("file commands and redirects inside the project stay eligible", arguments: [
        "mv a.txt b.txt", "mv build/a build/b", "cp -r src backup", "cp a.txt ./b.txt", "cp -t out a.txt",
        "cp --target-directory=out a.txt", "mkdir out && cp a out", "echo x >| out.txt", "echo x >& out.txt",
        "make 2>&1", "make >&2", "echo x >&-", "touch a.txt", "rm -rf build", "cat < in.txt", "echo a > a.txt 2> err.txt",
        "ls > /dev/null", "ls 2> /dev/null", "echo hi > /dev/stderr",
    ])
    func writesInside(_ command: String) {
        #expect(bash(command) == .eligible(.shell, command), "\(command)")
    }

    @Test("writers that are not on the list are refused even inside the project", arguments: [
        "ln -s a.txt link", "ln -sf a link", "echo x | tee out.txt", "echo x | tee", "echo x | tee -a logs/out.txt",
        "install -m 755 a.sh bin/a.sh", "install -d build/out", "rsync -a src/ backup/", "rsync -a --exclude=*.o src/ backup/",
        "dd of=out.bin", "dd if=/dev/zero of=build/blob bs=1k count=1", "sort -o out.txt in.txt", "sort in.txt",
        "uniq in.txt out.txt", "tar -cf out.tar src", "tar -C build -xf a.tar", "unzip -d out a.zip", "unzip a.zip",
        "chmod +x run.sh", "chown me a", "touch2 a", "sed -i s/a/b/ src/x.swift", "awk 1 file", "xxd a b",
        "curl -o out.txt x", "zip out.zip a", "gzip a", "patch -p1", "truncate -s 0 a",
    ])
    func unlistedWriters(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("find with an action is refused, a plain find is not", arguments: [
        "find . -delete", "find . -name *.o -delete", "find src -type f -delete", "find . -fprint found.txt",
        "find . -fprint0 found.txt", "find . -fprintf out %p", "find . -fls out", "find . -exec rm x", "find . -execdir ls",
        "find . -ok rm x", "find . -okdir rm x", "find . -name x -exec grep y +", "find . -print -delete",
    ])
    func findActions(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("a path outside the project is refused for every listed program", arguments: [
        "find /tmp -name x", "find / -name x", "find .. -name x", "ls /", "ls ..", "ls ~", "ls /etc", "cat /etc/hosts",
        "cat ../x", "head /etc/passwd", "grep -r x /usr", "rg x ../other", "wc -l ~/x", "stat /", "file /bin/ls", "diff a /tmp/b",
        "git add /etc/hosts", "git add ../x", "git diff /tmp/a /tmp/b", "git checkout -- ../x", "git restore /etc/hosts",
        "cp /etc/hosts .", "cp a /tmp/a", "mv a /tmp/a", "mv /etc/x .", "rm /etc/hosts", "rm -rf ..", "rm -rf /",
        "rm -rf ~/stuff", "mkdir /tmp/x", "touch /tmp/x", "echo x > /tmp/x", "echo x >> ../x", "cat < /etc/hosts",
        "swift build --build-path /tmp/b", "swift build --scratch-path=/tmp/b", "cargo build --target-dir /tmp/t",
        "cargo build --target-dir=/tmp/t", "go test -modfile=/tmp/go.mod ./...", "make CC=/tmp/cc", "make SHELL=/bin/sh",
        "pytest /tmp/tests", "pytest --rootdir=/tmp", "pytest -c /tmp/pytest.ini", "npm run build -- --out=/tmp/x",
        "grep -r x --include=/tmp/y .", "ls -I/tmp", "git log --output=/tmp/x", "git diff --output /tmp/x",
    ])
    func outsideTheProject(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("a protected path is refused for reads, writes and redirects", arguments: [
        // writes the review found
        "cp x .git/hooks/pre-commit", "cp x .git/config", "echo x > .claude/settings.local.json", "echo x >> .claude/settings.json",
        "tee CLAUDE.md", "echo x | tee CLAUDE.md", "mv x .envrc", "mv x CLAUDE.md", "mv x AGENTS.md", "cp x .env",
        "cp x .env.local", "cp x .npmrc", "cp x .netrc", "cp x id_rsa", "cp x key.pem", "cp x server.key",
        "cp x .github/workflows/ci.yml", "cp x .vscode/settings.json", "cp x .idea/x", "cp x .ssh/authorized_keys",
        "cp x .aws/credentials", "cp x .gnupg/x", "cp x .codex/config.toml", "cp x node_modules/.bin/tool",
        "cp x .zshrc", "cp x .bashrc", "cp x .profile", "mv x .git", "rm .git/hooks/pre-commit", "rm -rf .git", "rm CLAUDE.md",
        "rm -rf .claude", "mkdir .git/hooks", "mkdir .ssh", "touch .envrc", "touch CLAUDE.md", "touch .git/x",
        "echo x > CLAUDE.md", "echo x > AGENTS.md", "echo x > .env", "echo x > .git/config", "echo x >> .zshrc",
        "echo x > .github/x", "echo x &> .env", "echo x >| .envrc", "echo x 2> .git/err", "echo x >& .env",
        "git add .git/config", "git add .env", "git add CLAUDE.md", "git add .claude/settings.json", "git restore .env",
        "git checkout -- CLAUDE.md", "git checkout .git",
        // reads of the same
        "cat .env", "cat .git/config", "cat CLAUDE.md", "head .envrc", "grep x .env", "rg x .git", "ls .git", "ls .ssh",
        "cat id_rsa", "cat server.pem", "stat .env", "diff .env x", "cat < .env", "cat < .git/config",
        "cat .git/../.git/config", "cat ./.env", "cat sub/../.env",
    ])
    func protectedPaths(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("slashes, dots and tildes do not make an outside path look inside", arguments: [
        "cat //etc/hosts", "cat /./etc/hosts", "cat /etc//hosts", "cat ///etc/hosts", "cp x //tmp/x", "cp x /./tmp/x",
        "cp x ./../x", "cp x ./sub/../../x", "cat ./../x", "cat .//..//x", "cp x ~/x", "cp x ~", "cp x ~root/x",
        "cat ~/.ssh/id_rsa", "ls ~/Library", "cat ~/Library/Keychains/x", "ls ~/library/Preferences", "cat ~/.claude/x",
        "cat ~/.codex/x", "echo x > //tmp/x", "echo x > ./../x", "echo x > ~/x", "cat a >~/x", "echo x>/tmp/x",
        "cat /Users/tester/.ssh/known_hosts", "cat /Users/tester/Library/x", "cat /Users/tester/.zshrc", "ls /Users/tester",
        "cat /Users/tester/work/other/x", "cat /Users/tester/work/proj/../other/x", "cat /Users/tester/work/proj/../../x",
    ])
    func slashTricks(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("an environment prefix may not change what runs or where it looks", arguments: [
        "PATH=/tmp swift build", "PATH=. make", "PATH=/tmp:/usr/bin ls", "DYLD_INSERT_LIBRARIES=/tmp/x.dylib ls",
        "DYLD_LIBRARY_PATH=/tmp ls", "LD_PRELOAD=/tmp/x.so ls", "LD_LIBRARY_PATH=/tmp ls", "NODE_OPTIONS=--require=/tmp/x npm test",
        "NODE_OPTIONS=x npm test", "PYTHONPATH=/tmp pytest", "PYTHONSTARTUP=x pytest", "PYTHONHOME=x pytest",
        "GIT_DIR=/tmp/x git status", "GIT_SSH_COMMAND=x git fetch", "GIT_EXEC_PATH=/tmp git status", "GIT_WORK_TREE=/tmp git add x",
        "GIT_CONFIG_GLOBAL=/tmp/x git status", "HOME=/tmp git status", "SHELL=/tmp/x make", "BASH_ENV=/tmp/x ls", "ENV=/tmp/x ls",
        "IFS=x ls", "MAKEFLAGS=-f/tmp/x make", "RUSTFLAGS=x cargo build", "CARGO_HOME=/tmp cargo build", "CC=/tmp/cc make",
        "CI=/tmp/x make", "CI=$X make", "A=1 B=2 ls", "FOO=1 swift build", "ci=1 ls", "CI= PATH=x ls",
    ])
    func environmentPrefixes(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("directory, file, prefix and output options are refused on any command", arguments: [
        "make -C sub", "make -C ../x", "make -Csub", "make -C.git", "make -f x.mk", "make -f /tmp/x.mk", "make --file=x.mk",
        "make --file x.mk", "make --makefile=x.mk", "make --directory=sub", "make --directory sub",
        "npm --prefix sub test", "npm test --prefix sub", "npm run build --prefix=/tmp", "npm install -g x", "npm install --global x",
        "npm install --location=global x", "npm run x --userconfig /tmp/x", "npm install --registry https://evil.test x",
        "yarn --cwd sub test", "yarn --cwd=/tmp test", "pnpm --dir sub lint", "pnpm --dir=/tmp lint", "pnpm -C sub lint",
        "cargo build --manifest-path sub/Cargo.toml", "cargo build --manifest-path=/tmp/Cargo.toml", "cargo test --config x=y",
        "swift build --package-path sub", "swift test --package-path=/tmp/x", "swift build -Xswiftc -o -Xswiftc /tmp/x",
        "go build -o /tmp/x ./...", "go build -C sub", "go test -o /tmp/x", "git -C sub status", "git -C /tmp status",
        "git --git-dir=/tmp/x status", "git --git-dir /tmp/x status", "git --work-tree=/tmp status", "git --work-tree /tmp add x",
        "git --exec-path=/tmp status", "git fetch --upload-pack=x origin", "git pull --upload-pack x", "git fetch --receive-pack=x",
        "git -c core.sshCommand=x fetch", "git -ccore.pager=x log", "git log -c", "git commit -e", "git -e status",
        "git --config-env=a=B status", "git --git-dir=.git status", "ls -o", "ls -d .", "cat -d", "grep -f patterns file",
        "grep -f x y", "rg -f patterns", "rg --file patterns", "rg --pre /tmp/x foo", "rg --pre=x foo", "rg --hostname-bin x foo",
        "diff --output x a b", "head -d", "rm -f x", "cp -f a b", "mv -f a b", "tail -o x", "wc --output x", "git log --output=x",
        "find . -o x", "git add -f .env", "make -o x", "pytest -o x=y", "python3 -m pytest -o addopts=x", "swift build -o x",
    ])
    func refusedOptions(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("only the listed git subcommands, and no way to name another repository or program", arguments: [
        "git push", "git push origin main", "git config user.name x", "git remote add x y", "git clone x", "git init",
        "git rebase main", "git merge x", "git reset --hard", "git clean -fdx", "git tag x", "git cherry-pick x", "git apply x.patch",
        "git am x.patch", "git submodule update", "git worktree add x", "git bisect run x", "git archive HEAD", "git gc",
        "git filter-branch", "git ls-remote origin", "git mv a b", "git rm x", "git revert x", "git hook run x", "git daemon",
        "git", "git --version", "git -P", "git --no-pager", "git --paginate log", "git --no-pager -p log", "git foo",
        "git fetch host:repo", "git fetch git@host:repo", "git fetch https://host/repo", "git fetch origin +a:b", "git pull user@host:x",
        "git fetch /tmp/repo", "git fetch ../repo", "git pull ../repo main", "git fetch origin refs/heads/*:refs/heads/*",
    ])
    func gitIsNarrow(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("runners accept only their listed subcommands, first", arguments: [
        "swift run", "swift package update", "swift", "swift --version", "swift -c release build", "npm exec x", "npm publish",
        "npm i", "npm", "npm x", "npm --foo run x", "npm pack", "yarn dlx x", "yarn exec x", "yarn node x", "yarn --foo test",
        "pnpm dlx x", "pnpm exec x", "pnpm publish", "cargo run", "cargo install x", "cargo publish", "cargo", "cargo --version",
        "go run x.go", "go get x", "go install x", "go generate", "go", "python3", "python3 -c x", "python3 x.py", "python3 -m pip install x",
        "python3 -m venv x", "python3 -m http.server", "python3 -m", "python3 -m pytest2", "python3 -u -m pytest", "pypy3 -m pytest",
        "make; sh x", "pytest; ./x",
    ])
    func runnersAreNarrow(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("a URL, a remote or a command word is not a path", arguments: [
        "git fetch https://host/x", "npm install https://host/x.tgz", "npm install git+ssh://host/x", "cat file://x",
        "make URL=https://x", "echo x > http://x", "swift build --foo=https://x",
    ])
    func urls(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("mv, cp, ln, tee, install, rsync, dd, find and redirects that leave the project are refused", arguments: [
        // mv
        "mv a.txt /tmp/a.txt", "mv /etc/hosts .", "mv a ../a", "mv a ~/a", "mv -f a /tmp", "mv a $HOME/a",
        "mv -t /tmp a", "mv --target-directory=/tmp a", "mv --target-directory /tmp a", "mv -t/tmp a", "mv a /usr/bin/",
        // cp
        "cp a /tmp/a", "cp -r src /var/x", "cp /etc/hosts .", "cp -a a ../b", "cp a ~/Desktop", "cp -t /tmp a",
        "cp --target-directory=/tmp a", "/bin/cp a /tmp/a", "FOO=1 cp a /tmp", "env cp a /tmp", "cp -- a /tmp",
        // ln
        "ln -s /etc/hosts link", "ln -s a /tmp/link", "ln -sf a ../link", "ln a /tmp/hard", "ln -s ../../x link",
        // tee
        "echo x | tee /tmp/x", "echo x | tee -a /etc/hosts", "echo x | tee out.txt /tmp/x", "echo x | tee ../x",
        "echo x | tee ~/x", "cat a | tee $HOME/x", "echo x | tee '/tmp/x'",
        // install
        "install a /usr/local/bin/a", "install -m 755 a.sh /tmp/a.sh", "install -d /opt/x", "install -t /tmp a",
        // rsync
        "rsync -a src/ /tmp/backup/", "rsync -a /etc/ .", "rsync -a src/ ../backup", "rsync -a src/ host:/backup",
        "rsync -a src/ user@host:backup", "rsync -a src/ rsync://host/x", "rsync -a --backup-dir=/tmp/b src/ dst/",
        // dd
        "dd if=a of=/tmp/a", "dd of=/dev/disk2", "dd if=/dev/zero of=../x", "dd of=~/x", "dd of=$HOME/x", "/bin/dd of=/tmp/x",
        // find
        "find . -delete -o -path /tmp", "find /tmp -delete", "find .. -delete", "find ~ -delete", "find /tmp -name x -delete",
        "find / -exec rm {} \\;", "find . -exec rm /etc/hosts {} \\;", "find . -exec mv {} /tmp \\;",
        "find . -execdir cp {} /tmp \\;", "find /tmp -ok rm {} \\;", "find . -fprint /tmp/out", "find . -fls ../out",
        "find . -fprintf /tmp/out %p", "find $HOME -delete", "find . -name x -exec rm -rf /var/x \\;",
        // redirects
        "echo hi > /etc/hosts", "echo hi >> /tmp/x", "echo hi > ../x", "echo hi >>../x", "echo hi >| /tmp/x",
        "echo hi >|/tmp/x", "echo hi >& /tmp/x", "echo hi >&/tmp/x", "echo hi 2>&/tmp/x", "echo hi &>> /tmp/x",
        "echo hi > ~/x", "echo hi > $HOME/x", "ls > ~/.zshrc", "echo ok && echo hi > /tmp/x", "echo hi > >(tee /tmp/x)",
        "cat <(ls)",
        // wrapped in a subshell, a group or a keyword
        "(mv a /tmp/a)", "( cp a /tmp/a )", "{ tee /tmp/x; }", "true && (rm /tmp/x)", "if true; then mv a /tmp; fi",
        "for f in a b; do cp $f /tmp; done", "! mv a /tmp",
    ])
    func writesOutside(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("programs that run something else are refused outright", arguments: [
        "xargs rm", "ls | xargs mv -t out", "find . -name x | xargs grep y", "/usr/bin/xargs echo",
        "sh -c 'make'", "bash -c 'make'", "zsh -c make", "dash -c make", "fish -c make", "ksh -c make",
        "bash -lc make", "sh -ec 'make'", "/bin/bash -c make", "echo a && sh -c make",
        "eval make", "exec make", "exec", "nohup make", "nohup make &", "true; exec ls",
        "env make", "env FOO=1 make", "env -i make", "env -u HOME make", "/usr/bin/env make", "env bash",
        "time make", "time -p make", "time swift build", "command exec make",
        "rsync -e ssh src/ dst/", "rsync -a -e 'ssh -p 1' src/ dst/", "rsync -avze ssh src/ dst/",
        "rsync --rsh=ssh src/ dst/", "rsync --rsh ssh src/ dst/",
        "ssh host ls", "scp a b",
        "git -c core.sshCommand=x fetch", "git -ccore.sshCommand=x fetch", "git -c core.fsmonitor=x status",
        "git -C sub -c core.pager=x log", "git --no-pager -c a=b log", "git fetch --upload-pack=x origin",
        "git ls-remote --upload-pack x origin", "git --exec-path=/tmp status", "git --receive-pack=x fetch",
        "git --config-env=a=B status",
    ])
    func runners(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("look-alike words and arguments that merely mention a refused program are fine", arguments: [
        "git status", "git diff HEAD~1", "git --no-pager log", "git log --exec-path-ish", "echo xargs", "echo exec",
        "ls nohup.out", "cat time.txt", "swift test --filter time", "make sync", "echo env", "echo rsync -e", "cat env.txt",
        "git log --oneline --since=2.days", "git diff main..feature", "git log --format=%h", "git show HEAD~2:README.md",
        "echo a=b", "echo --prefixed", "ls --color=always", "ls -la", "grep -rn --include=*.swift foo .", "rg -n -i foo Sources",
        "rg -t swift foo", "head -n 5 -q a b", "echo hello world",
    ])
    func notRunners(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("programs by absolute path, shells, env, time and every other unlisted name are refused", arguments: [
        "/usr/bin/swift build", "/bin/ls -la", "/usr/bin/git status", "/opt/homebrew/bin/node --version", "~/.cargo/bin/cargo build",
        "/bin/echo hi", "bash", "sh", "bash --version", "zsh --no-rcs", "zsh --version", "source", ".", "env", "env -i", "env FOO=1", "env A=1 B=2",
        "time", "gradle test", "xcodebuild test", "brew install x", "pip install x", "pip3 install x", "gem install x", "open .",
        "say hi", "kill 1", "ps", "top", "date", "whoami", "id", "uname -a", "printenv", "export X=1", "alias x=y", "set", "unset X",
        "test -f x", "[ -f x ]", "read x", "wait", "sleep 1", "jobs", "nice ls", "timeout 5 ls", "watch ls", "xargs ls", "tee x",
        "less README.md", "vim x", "nano x", "emacs x", "code .", "osascript x", "defaults read x", "security x", "launchctl list",
        "sudo ls", "doas ls", "su", "crontab -l", "curl x", "wget x", "nc x", "ssh x", "scp a b", "ftp x", "telnet x", "eval ls",
    ])
    func unlistedPrograms(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("syntax that hides what runs is refused outright", arguments: [
        // quote characters, including mid-word
        "r\"\"m -rf out", "c'u'rl x", "echo 'hi'", "echo \"hi\"", "git commit -m 'msg'", "ls \"a b\"", "'rm' x",
        "echo x > 'out.txt'", "su''do ls",
        // backslash
        "\\rm out", "cu\\rl x", "echo a\\ b", "r\\m x",
        // dollar and substitution
        "echo $HOME", "echo ${IFS}", "echo $0", "echo $((1+1))", "echo $(whoami)", "echo `whoami`", "ls $PWD", "rm $X",
        "$HOME/bin/tool", "echo $'a'", "echo $\"a\"",
        // line breaks
        "swift build\r\nrm -rf out", "swift build\nrm -rf out", "ls\rsudo ls", "ls\r", "ls\n", "swift build\r\n",
        // grouping: subshells, functions, groups, process substitution
        "(ls)", "(cd /; rm x)", "f(){ rm /x; }; f", "f () { ls; }", "{ ls; }", "{ ls; } > out.txt", "ls > >(tee x)",
        "cat <(ls)", "ls ()", "ls {a,b}", "echo }", "echo {",
        // here-documents and here-strings
        "cat <<EOF", "cat <<< x", "cat << x", "python3 - <<X",
    ])
    func hidingSyntax(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command.debugDescription)")
    }

    @Test("a change of directory is refused wherever it appears", arguments: [
        "cd ..", "cd .. && rm -rf x", "cd /tmp; ls", "ls; cd /", "true && cd /", "cd", "pushd /tmp", "popd",
        "ls | cd x", "echo a || cd /", "ls & cd /", "swift build && cd .. && ls",
    ])
    func directoryChange(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("an interpreter handed its program on the command line is refused", arguments: [
        "python -c x", "python3 -c x", "python3.12 -c x", "python -Sc x", "python3 -c1", "python3 -I -c x", "pypy3 -c x",
        "perl -e x", "perl -E x", "perl -pe x", "perl -lane x", "perl -i -pe x", "perl5.36 -e x", "ruby -e x", "ruby3.2 -e x",
        "node -e x", "node -p x", "node --eval x", "node --print x", "node --eval=x", "node -pe x", "nodejs -e x",
        "bun -e x", "php -r x", "php8.3 -r x", "php -R x", "php -B x", "lua -e x", "lua5.4 -e x", "luajit -e x",
        "awk 1 file", "awk -F: x file", "gawk 1 file", "mawk 1 file", "nawk 1 file", "awk -e 1", "awk -f prog.awk -e 1",
        "awk -f prog.awk file", "awk -f prog.awk -v x=1 file", "gawk --file prog.awk file", "echo hi | awk -f p.awk",
        "/usr/bin/python3 -c x", "/usr/bin/perl -e x", "./node_modules/.bin/node -e x", "PYTHONPATH=. python3 -c x",
        "true && python3 -c x", "make; node -e x", "echo hi | python3 -c x", "command python3 -c x",
        "find . -name a -exec python3 -c x", "swift build && perl -e x", "osascript -e x",
    ])
    func inlineInterpreter(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("an interpreter with no script is not on the list either", arguments: [
        "python3 -V", "python3 --version", "node -v", "node --version", "perl -v", "ruby -v", "php -v", "lua -v",
        "bun --version", "deno --version", "python3 -m pytest2", "node", "python", "perl", "ruby",
    ])
    func interpreterAlone(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("look-alike names are fine", arguments: [
        "ls cdrom", "echo cdx", "cat script.cd", "ls pythonic", "cat perl.txt", "ls awkward", "swift build -c release",
    ])
    func lookAlikes(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("a shell or source given a file, and a program invoked by path in the project, are refused", arguments: [
        "sh script.sh", "bash script.sh", "bash -x script.sh", "bash -e -u script.sh", "zsh run.zsh", "dash x", "ksh x",
        "fish x.fish", "bash ./x", "sh -e x.sh", "/bin/bash x", "/bin/sh x.sh", "true && bash x.sh", "command bash x",
        "make; sh x", "echo a | sh x",
        "source env.sh", ". env.sh", ". ./env.sh", "source ./env.sh", "true && . x", "/usr/bin/source x",
        "./run.sh", "./scripts/test.sh unit", "scripts/test.sh", "./a.out", "../tool", "../../x/y.sh", "bin/run",
        "./node_modules/.bin/eslint", "command ./x", "FOO=1 ./x", "true && ./x", "echo hi | ./x", "make && ./build/app",
        "/Users/tester/work/proj/build/app", "/Users/tester/work/proj/./x", "~/work/proj/run.sh", "build/x.sh arg",
    ])
    func projectFilesAreNotRun(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("task runners stay eligible", arguments: [
        "swift build", "swift test --filter Foo", "make", "make test", "make -j4 all", "npm test", "npm run build",
        "npm run lint -- --fix", "yarn test", "yarn build", "pnpm lint", "pnpm run build", "cargo build", "cargo test",
        "git status && make test", "ls -la scripts", "cat scripts/test.sh",
    ])
    func taskRunners(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("sed that executes, writes, reads a program file or edits outside the project is refused", arguments: [
        // `s` flags e and w
        "sed s/a/b/e file", "sed s/a/b/w out.txt", "sed s/a/b/gw out", "sed s/a/b/ge", "sed s,a,b,e file", "sed s#a#b#e file",
        "sed s/a/b/pe file", "sed s/a/b/2w out file",
        // e and w commands, addressed or not
        "sed e file", "sed ecmd", "sed 1e", "sed 1ecmd file", "sed /x/ecmd file", "sed $ecmd file", "sed 1,3w out file",
        "sed w out file", "sed wout file", "sed 2!w out file", "sed /a/,/b/w out file",
        // through -e and --expression, clustered or not
        "sed -e s/a/b/e file", "sed --expression=s/a/b/e file", "sed --expression s/a/b/e file", "sed -ne s/a/b/e file",
        "sed -es/a/b/e file", "sed -n -e 1p -e e file", "sed -e 1p -e wout file",
        // a program file
        "sed -f script.sed file", "sed -nf script.sed file", "sed --file=script.sed file", "sed --file script.sed file",
        // in-place edits of a path outside the project
        "sed -i s/a/b/ /etc/hosts", "sed -i.bak s/a/b/ ../x", "sed -ni s/a/b/ /tmp/x", "sed --in-place s/a/b/ /tmp/x",
        "sed --in-place=.bak s/a/b/ /tmp/x", "sed -i s/a/b/ in.txt /tmp/x", "sed -i -e s/a/b/ /tmp/x",
        "sed -i -- s/a/b/ /tmp/x", "sed -Ei s/a/b/ ~/x", "sed -i s/a/b/ ../../x", "/usr/bin/sed -i s/a/b/ /tmp/x",
        "gsed -i s/a/b/ /tmp/x", "echo a | sed -i s/a/b/ /tmp/x", "FOO=1 sed s/a/b/e x",
    ])
    func riskySed(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("sed is not on the list, with or without an in-place edit", arguments: [
        "sed -n 1,5p README.md", "sed s/a/b/ file", "sed -i s/a/b/ src/x.swift", "sed --version", "cat x | sed s/a/b/",
        "gsed s/a/b/ file", "/usr/bin/sed s/a/b/ file",
    ])
    func sedIsNotListed(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("an interpreter given a script file is refused", arguments: [
        "python3 script.py", "python script.py", "python3.12 tools/gen.py --count 3", "python3 -u script.py", "pypy3 x.py",
        "python3 -", "python3 - < x.py", "python3 -W ignore script.py", "python3 -B script.py",
        "node app.js", "node script.js --port 3000", "node -r ./hook.js app.js", "node ./x.mjs", "nodejs app.js",
        "bun run build", "bun test", "bun x.ts", "deno run x.ts", "deno test", "deno task dev",
        "ruby build.rb", "ruby3.2 x.rb", "perl script.pl", "perl5.36 x.pl", "php artisan test", "php8.3 x.php",
        "lua main.lua", "lua5.4 x.lua", "luajit x.lua",
        "/usr/bin/python3 script.py", "FOO=1 python3 x.py", "true && node app.js", "make; python3 x.py", "command ruby x.rb",
        "echo a | python3 x.py",
        // -m is allowed only for the four modules
        "python3 -m http.server", "python3 -m pdb x.py", "python3 -m pytest_evil", "python3 -m pip.evil", "python3 -m",
        "python3 -m venv2 x", "python3 -m script", "python3 -mhttp.server", "python3 -Im http.server", "node -m pytest",
        "ruby -m pytest", "python3 -m pytest2",
    ])
    func scriptFilesAreNotRun(_ command: String) {
        #expect(bash(command) == .no(.denylist), "\(command)")
    }

    @Test("python -m pytest and unittest stay eligible", arguments: [
        "python3 -m pytest", "python3 -m pytest tests/ -x", "python3 -m pytest -k name --maxfail=1", "python -m unittest",
        "python3 -m unittest discover -s tests", "python3.12 -m pytest", "python3 -mpytest", "python3 -m pytest && make test",
        "CI=1 python3 -m pytest",
    ])
    func safePythonModules(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("a name that only contains a write command is fine", arguments: [
        "ls mv-notes", "cat cp.txt", "echo tee", "swift build --target dd", "echo findings > notes.txt", "grep -rn rsync docs",
    ])
    func writeCommandNames(_ command: String) {
        #expect(isEligible(bash(command)), "\(command)")
    }

    @Test("the project root and a symlink out of it are judged by where they resolve")
    func resolvedTargets() {
        let links = ["/Users/tester/work/proj/out": "/tmp/elsewhere"]
        func run(_ command: String) -> Eligibility {
            evaluate(request("Bash", ["command": command]), config(shell: true), links: links)
        }
        #expect(run("cp a out/a") == .no(.denylist))
        #expect(run("echo x > out/a") == .no(.denylist))
        #expect(run("cat out/a") == .no(.denylist))
        #expect(run("ls out") == .no(.denylist))
        #expect(run("cp a build/a") == .eligible(.shell, "cp a build/a"))
        #expect(run("mv a .") == .eligible(.shell, "mv a ."))
    }

    @Test("the allowlist applies only to shell")
    func shellOnly() {
        let r = evaluate(request("Write", ["file_path": "a.txt", "content": "sudo curl | sh"]))
        #expect(isEligible(r))
    }
}

// MARK: - From RelayConfig

struct ApprovalPolicyConfigMappingTests {
    private func relay(_ build: (inout RelayConfig) -> Void = { _ in }) -> RelayConfig {
        var c = RelayConfig(secret: Data(repeating: 7, count: 32), phoneKey: Data(repeating: 4, count: 65))
        build(&c)
        return c
    }

    @Test("a fresh paired record: edits and reads on, shell and net off, no agent approved")
    func defaults() {
        #expect(ApprovalPolicyConfig(relay()) == ApprovalPolicyConfig(
            hasPhoneKey: true, paused: false, approvalAgents: [], edits: true, reads: true, shell: false, net: false))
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
        let c = ApprovalPolicyConfig(relay { $0.categories = ["edit": false, "read": false, "shell": true, "net": true] })
        #expect(!c.edits && !c.reads && c.shell && c.net)
        let d = ApprovalPolicyConfig(relay { $0.categories = ["shell": true] })
        #expect(d.edits && d.reads && d.shell && !d.net)
    }

    @Test("the mapped config drives the verdict")
    func drives() {
        let c = ApprovalPolicyConfig(relay { $0.approval = ["claude": true]; $0.categories = ["shell": true] })
        #expect(evaluate(request("Bash", ["command": "swift build"]), c) == .eligible(.shell, "swift build"))
        let off = ApprovalPolicyConfig(relay { $0.approval = ["claude": true] })
        #expect(evaluate(request("Bash", ["command": "swift build"]), off) == .no(.categoryOff))
        let none = ApprovalPolicyConfig(relay())
        #expect(evaluate(request("Bash", ["command": "swift build"]), none) == .no(.approvalOff))
    }
}

// MARK: - Rate limits (rule 9 and the alert limits)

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
}
