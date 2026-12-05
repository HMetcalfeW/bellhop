import Foundation

// MARK: - Eligibility (plan 3.8)

enum ApprovalCategory: String, Equatable {
    case edit, read, shell, net
}

/// Why a request cannot be approved from the phone. The raw values are the audit `reason`s.
enum IneligibleReason: String, Error, Equatable {
    case notPaired = "not_paired"
    case paused
    case approvalOff = "approval_off"
    case notAway = "not_away"
    case mode
    case unsupportedTool = "unsupported_tool"
    case categoryOff = "category_off"
    case oversize
    case malformed
    case badCwd = "bad_cwd"
    case outsideProject = "outside_project"
    case protectedPath = "protected_path"
    case denylist
    case secret
    case tooLarge = "too_large"
}

enum Eligibility: Equatable {
    /// `show` is the complete decision-relevant text the phone will display.
    case eligible(ApprovalCategory, String)
    case no(IneligibleReason)
}

/// The slice of the relay posture that the policy reads. R6 builds it from `RelayConfig`.
struct ApprovalPolicyConfig: Equatable {
    var hasPhoneKey = false
    var paused = false
    /// `SoundAgent` buckets (`claude`, `codex`) that have remote approval switched on.
    var approvalAgents: Set<String> = []
    var edits = true
    var reads = true
    var shell = false
    var net = false

    func allows(_ category: ApprovalCategory) -> Bool {
        switch category {
        case .edit: edits
        case .read: reads
        case .shell: shell
        case .net: net
        }
    }
}

extension ApprovalPolicyConfig {
    /// The policy's view of the stored relay record.
    init(_ c: RelayConfig) {
        self.init(
            hasPhoneKey: c.phoneKey != nil, paused: c.paused,
            approvalAgents: Set(c.approval.filter { $0.value }.keys),
            edits: c.categoryEnabled("edit"), reads: c.categoryEnabled("read"),
            shell: c.categoryEnabled("shell"), net: c.categoryEnabled("net"))
    }
}

/// What the waiter sent, reduced to what the policy needs. `toolInput` is nil when it was
/// over 64 KB (`oversize`); such a request is never eligible.
struct ApprovalRequest {
    var agent: String
    var sessionId: String
    var cwd: String
    var permissionMode: String
    var toolName: String
    var toolInput: [String: Any]?
    var oversize = false
    /// The session's display title; scrubbed before it can leave the Mac.
    var title = ""
}

enum ApprovalPolicy {
    static let allowedModes: Set<String> = ["default", "acceptEdits"]
    /// Plaintext budget of the encrypted request detail (3.4).
    static let detailLimit = 2_600

    static let systemResolve: (String) -> String = { realPath($0, depth: 0) }

    /// `realpath(3)` for a path that may not exist yet (a `Write` creates its file). Foundation's
    /// `resolvingSymlinksInPath` leaves a missing leaf's symlinked parent unresolved, which would
    /// let `link/new.txt` through, so this resolves the deepest ancestor that exists and appends
    /// the rest. A dangling symlink is followed to where it points: writing through it would
    /// create the target, wherever that is.
    static func realPath(_ path: String, depth: Int) -> String {
        guard depth < 16 else { return "/.symlink-loop" }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(path, &buffer) != nil { return String(cString: buffer) }
        if let target = linkTarget(path) {
            let absolute = target.hasPrefix("/") ? target : ProjectPaths.parent(of: path) + "/" + target
            return realPath(ProjectPaths.lexical(absolute, base: "/", home: "/").path, depth: depth + 1)
        }
        guard path != "/" else { return path }
        let parent = realPath(ProjectPaths.parent(of: path), depth: depth)
        return (parent == "/" ? "" : parent) + "/" + (path as NSString).lastPathComponent
    }

    private static func linkTarget(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = readlink(path, &buffer, buffer.count - 1)
        guard n > 0 else { return nil }
        buffer[n] = 0
        return String(cString: buffer)
    }

    /// Pure: every outside fact is a parameter. Rule numbers are those of plan 3.8; rule 9
    /// (rate limits) lives in `RateLimiter` because it needs state.
    static func evaluate(
        request: ApprovalRequest, config: ApprovalPolicyConfig, away: Bool,
        home: String = NSHomeDirectory(),
        resolve: @escaping (String) -> String = systemResolve
    ) -> Eligibility {
        if let reason = gate(request, config, away) { return .no(reason) }
        guard let category = category(for: request.toolName) else { return .no(.unsupportedTool) }
        guard config.allows(category) else { return .no(.categoryOff) }
        guard !request.oversize else { return .no(.oversize) }
        guard let input = request.toolInput else { return .no(.malformed) }
        guard let paths = ProjectPaths(cwd: request.cwd, home: home, resolve: resolve) else {
            return .no(.badCwd)
        }
        let target: ToolTarget
        switch ToolTarget.extract(tool: request.toolName, category: category, input: input, paths: paths) {
        case .failure(let reason): return .no(reason)
        case .success(let t): target = t
        }
        if category == .shell, ShellDenylist.denies(target.show, paths: paths, home: home) {
            return .no(.denylist)
        }
        return finish(category, target.show, request, paths)
    }

    /// Rules 1 to 3.
    private static func gate(_ r: ApprovalRequest, _ c: ApprovalPolicyConfig, _ away: Bool) -> IneligibleReason? {
        if !c.hasPhoneKey { return .notPaired }
        if c.paused { return .paused }
        if !c.approvalAgents.contains(SoundAgent.bucket(r.agent)) { return .approvalOff }
        if !away { return .notAway }
        if !allowedModes.contains(r.permissionMode) { return .mode }
        return nil
    }

    static func category(for tool: String) -> ApprovalCategory? {
        switch tool {
        case "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch": .edit
        case "Read", "Glob", "Grep": .read
        case "Bash": .shell
        case "WebFetch", "WebSearch": .net
        default: tool.hasPrefix("mcp__") ? .net : nil
        }
    }

    /// Rule 8: no redaction hit, and the detail must fit whole.
    private static func finish(_ category: ApprovalCategory, _ show: String,
                               _ request: ApprovalRequest, _ paths: ProjectPaths) -> Eligibility {
        let folder = (paths.root as NSString).lastPathComponent
        for text in [show, request.title, folder] where Redactor.scrub(text).hits > 0 {
            return .no(.secret)
        }
        guard detailBytes(category, show, request, folder: folder) <= detailLimit else {
            return .no(.tooLarge)
        }
        return .eligible(category, show)
    }

    /// Size of the plaintext in 3.4 with its fixed-width fields at their real widths: `rid`
    /// is 22 base64url characters, `digest` 64 hex, `exp` ten digits, the title at most 40.
    static func detailBytes(_ category: ApprovalCategory, _ show: String,
                            _ request: ApprovalRequest, folder: String) -> Int {
        let plaintext: [String: Any] = [
            "v": 1, "t": "req", "rid": String(repeating: "A", count: 22),
            "sid": request.sessionId, "agent": request.agent,
            "title": String(request.title.prefix(40)), "where": folder,
            "tool": request.toolName, "cat": category.rawValue, "show": show,
            "digest": String(repeating: "0", count: 64), "exp": 1_796_472_000,
        ]
        let data = try? JSONSerialization.data(
            withJSONObject: plaintext, options: [.sortedKeys, .withoutEscapingSlashes])
        return data?.count ?? .max
    }
}

// MARK: - Paths (rules 5 and 6)

/// The project directory and the tests every path must pass: inside it after symlinks are
/// resolved, and not protected.
struct ProjectPaths {
    enum Verdict: Equatable {
        case ok(String)
        case outside
        case protected
    }

    let home: String
    let resolve: (String) -> String
    /// `cwd` with symlinks resolved: the real project root.
    let root: String
    private let lexicalRoot: String

    /// Nil when `cwd` is not absolute, is `/`, the home directory, or a direct child of home.
    init?(cwd: String, home: String, resolve: @escaping (String) -> String) {
        guard cwd.hasPrefix("/") else { return nil }
        self.home = ProjectPaths.lexical(home, base: "/", home: home).path
        self.resolve = resolve
        let normalized = ProjectPaths.lexical(cwd, base: "/", home: home).path
        lexicalRoot = normalized
        root = resolve(normalized)
        let homes: Set = [self.home, resolve(self.home)]
        for dir in [normalized, root] {
            if dir == "/" || homes.contains(dir) { return nil }
            if homes.contains(ProjectPaths.parent(of: dir)) { return nil }
        }
    }

    static func parent(of path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    /// Makes `raw` absolute against `base` and removes `.` and `..` without touching the disk.
    /// `leftSymlink` is true when a `..` stepped out of a directory that is itself a symlink:
    /// lexically that lands somewhere other than the real parent, so nothing can be trusted.
    static func lexical(_ raw: String, base: String, home: String,
                        resolve: ((String) -> String)? = nil) -> (path: String, leftSymlink: Bool) {
        var text = raw
        if text == "~" || text.hasPrefix("~/") { text = home + text.dropFirst() }
        if !text.hasPrefix("/") { text = base + "/" + text }
        var stack: [String] = []
        var leftSymlink = false
        for part in text.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            guard part == ".." else { stack.append(String(part)); continue }
            guard let last = stack.last else { continue }
            if let resolve, isSymlink(stack, last, resolve) { leftSymlink = true }
            stack.removeLast()
        }
        return ("/" + stack.joined(separator: "/"), leftSymlink)
    }

    private static func isSymlink(_ stack: [String], _ last: String, _ resolve: (String) -> String) -> Bool {
        let here = "/" + stack.joined(separator: "/")
        let above = stack.count > 1 ? "/" + stack.dropLast().joined(separator: "/") : "/"
        let expected = resolve(above) == "/" ? "/" + last : resolve(above) + "/" + last
        return resolve(here) != expected
    }

    func isInside(_ resolved: String) -> Bool {
        resolved == root || resolved.hasPrefix(root + "/")
    }

    /// Resolves `raw` against the project and applies rules 5 and 6.
    func check(_ raw: String) -> Verdict {
        guard !raw.hasPrefix("~") || raw == "~" || raw.hasPrefix("~/") else { return .outside }
        let (path, leftSymlink) = ProjectPaths.lexical(raw, base: lexicalRoot, home: home, resolve: resolve)
        guard !leftSymlink else { return .outside }
        let resolved = resolve(path)
        guard isInside(resolved) else { return .outside }
        let candidates = [(resolved, root), (path, lexicalRoot)]
        for (full, base) in candidates where full == base || full.hasPrefix(base + "/") {
            let relative = full.dropFirst(base.count).split(separator: "/").map(String.init)
            if ProtectedPaths.contains(relative) { return .protected }
        }
        return .ok(resolved)
    }
}

enum ProtectedPaths {
    private static let directories: Set<String> = [
        ".git", ".claude", ".codex", ".ssh", ".aws", ".gnupg", ".github", ".vscode", ".idea",
    ]
    private static let names: Set<String> = [
        ".envrc", ".npmrc", ".netrc", "claude.md", "agents.md",
        ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile", ".zshrc", ".zshenv",
        ".zprofile", ".zlogin", ".zlogout", ".cshrc", ".tcshrc", ".kshrc", ".inputrc",
    ]

    /// `relative` are the path components below the project root. Names compare lower-case:
    /// the default macOS volume is case-insensitive.
    static func contains(_ relative: [String]) -> Bool {
        let parts = relative.map { $0.lowercased() }
        if parts.contains(where: directories.contains) { return true }
        for (a, b) in zip(parts, parts.dropFirst()) where a == "node_modules" && b == ".bin" { return true }
        guard let name = parts.last else { return false }
        return names.contains(name) || name.hasPrefix(".env") || name.hasPrefix("id_")
            || name.hasSuffix(".pem") || name.hasSuffix(".key")
    }
}

// MARK: - What the tool wants to touch

struct ToolTarget {
    var show: String

    static func extract(tool: String, category: ApprovalCategory, input: [String: Any],
                        paths: ProjectPaths) -> Result<ToolTarget, IneligibleReason> {
        switch category {
        case .edit: return edit(tool, input, paths)
        case .read: return read(tool, input, paths)
        case .shell:
            guard let command = input["command"] as? String, !command.isEmpty else { return .failure(.malformed) }
            return .success(ToolTarget(show: command))
        case .net:
            return .success(ToolTarget(show: tool + "\n" + canonical(input)))
        }
    }

    private static func canonical(_ input: [String: Any]) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Checks one path; on success returns its resolved form.
    private static func resolved(_ raw: String?, _ paths: ProjectPaths) -> Result<String, IneligibleReason> {
        guard let raw, !raw.isEmpty else { return .failure(.malformed) }
        switch paths.check(raw) {
        case .ok(let path): return .success(path)
        case .outside: return .failure(.outsideProject)
        case .protected: return .failure(.protectedPath)
        }
    }

    // MARK: edit

    private static func edit(_ tool: String, _ input: [String: Any], _ paths: ProjectPaths)
        -> Result<ToolTarget, IneligibleReason> {
        if tool == "apply_patch" { return patch(input, paths) }
        let key = tool == "NotebookEdit" ? "notebook_path" : "file_path"
        let path: String
        switch resolved(input[key] as? String, paths) {
        case .failure(let reason): return .failure(reason)
        case .success(let p): path = p
        }
        guard let body = editBody(tool, input) else { return .failure(.malformed) }
        return .success(ToolTarget(show: "\(tool) \(path)\n\(body)"))
    }

    private static func editBody(_ tool: String, _ input: [String: Any]) -> String? {
        switch tool {
        case "Write":
            return input["content"] as? String
        case "Edit":
            guard let old = input["old_string"] as? String, let new = input["new_string"] as? String else { return nil }
            return replacement(old, new)
        case "MultiEdit":
            guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else { return nil }
            var parts: [String] = []
            for edit in edits {
                guard let old = edit["old_string"] as? String, let new = edit["new_string"] as? String else { return nil }
                parts.append(replacement(old, new))
            }
            return parts.joined(separator: "\n")
        case "NotebookEdit":
            guard let source = input["new_source"] as? String else { return nil }
            return "\(input["edit_mode"] as? String ?? "replace") cell \(input["cell_id"] as? String ?? "?")\n\(source)"
        default:
            return nil
        }
    }

    private static func replacement(_ old: String, _ new: String) -> String {
        "--- replace\n\(old)\n--- with\n\(new)"
    }

    /// Codex `apply_patch`: every `*** Add/Update/Delete File:` and `*** Move to:` target must pass.
    private static func patch(_ input: [String: Any], _ paths: ProjectPaths) -> Result<ToolTarget, IneligibleReason> {
        let text = (input["command"] ?? input["input"] ?? input["patch"]).flatMap(patchText)
        guard let text else { return .failure(.malformed) }
        var targets: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            for marker in ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "]
            where line.hasPrefix(marker) {
                targets.append(String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces))
            }
        }
        guard !targets.isEmpty else { return .failure(.malformed) }
        var shown: [String] = []
        for target in targets {
            switch resolved(target, paths) {
            case .failure(let reason): return .failure(reason)
            case .success(let p): shown.append(p)
            }
        }
        return .success(ToolTarget(show: "apply_patch \(shown.joined(separator: ", "))\n\(text)"))
    }

    private static func patchText(_ value: Any) -> String? {
        if let s = value as? String { return s }
        if let parts = value as? [String] { return parts.joined(separator: "\n") }
        return nil
    }

    // MARK: read

    private static func read(_ tool: String, _ input: [String: Any], _ paths: ProjectPaths)
        -> Result<ToolTarget, IneligibleReason> {
        if tool == "Read" {
            switch resolved(input["file_path"] as? String, paths) {
            case .failure(let reason): return .failure(reason)
            case .success(let p): return .success(ToolTarget(show: "Read \(p)"))
            }
        }
        guard let pattern = input["pattern"] as? String, !pattern.isEmpty else { return .failure(.malformed) }
        let base: String
        switch resolved((input["path"] as? String) ?? paths.root, paths) {
        case .failure(let reason): return .failure(reason)
        case .success(let p): base = p
        }
        if let reason = patternProblem(pattern, tool: tool, paths) { return .failure(reason) }
        return .success(ToolTarget(show: "\(tool) \(pattern)\nin \(base)"))
    }

    /// A Glob pattern can name a place itself. Grep patterns are regexes, not places.
    private static func patternProblem(_ pattern: String, tool: String, _ paths: ProjectPaths) -> IneligibleReason? {
        guard tool == "Glob" else { return nil }
        if pattern.split(separator: "/").contains("..") { return .outsideProject }
        guard pattern.hasPrefix("/") || pattern.hasPrefix("~") else { return nil }
        let literal = pattern.prefix { !"*?[{".contains($0) }
        let dir = literal.hasSuffix("/") ? String(literal.dropLast()) : String(literal)
        switch paths.check(dir.isEmpty ? "/" : dir) {
        case .ok: return nil
        case .outside: return .outsideProject
        case .protected: return .protectedPath
        }
    }
}

// MARK: - Shell denylist (rule 7)

/// A seat belt, not a guarantee: it only ever removes eligibility. It errs towards refusing.
enum ShellDenylist {
    private static let wordPattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_.-])(?:sudo|doas|su|security|launchctl|osascript|crontab|curl|wget|nc|ssh|scp|eval)(?=\s|$|[;|&()"'])"#)
    private static let others: [NSRegularExpression] = [
        #"(?i)(?<![A-Za-z0-9_.-])defaults\s+write(?![A-Za-z0-9_])"#,
        #"(?i)\|\s*(?:\S*/)?(?:env\s+)?(?:sh|bash|zsh|dash|ksh|python[0-9.]*|node)(?=\s|$|[;|&)])"#,
        #"(?i)(?<![A-Za-z0-9_.-])git\b[^;|&\n]*?\s(?:push|config)(?=\s|$|[;|&])"#,
        // `git -c key=value` before the subcommand can name a program to run (core.sshCommand, core.fsmonitor, ...).
        #"(?<![A-Za-z0-9_.-])git\s+(?:-C\s+\S+\s+|--[^\s=]+(?:=\S*)?\s+|-[^cC\s]\S*\s+)*-c"#,
        #"(?i)(?<![A-Za-z0-9_.-])git\b[^;|&\n]*?\s--(?:upload-pack|receive-pack|exec-path|config-env)(?=[=\s]|$)"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    /// `>`, `>>`, `>|`, `&>`, `&>>`, and `>&word` (stdout and stderr to a file). `>&1` and `>&-` are
    /// descriptor duplication, not files.
    private static let redirects: [NSRegularExpression] = [
        #"(?:\d*|&)>>?\|?\s*([^\s;|&<>()]+)"#,
        #"\d*>&\s*([^\s;|&<>()0-9-][^\s;|&<>()]*)"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let protectedLocations = ["Library", ".ssh", ".claude", ".codex"]
    /// Commands whose operands (after the mode or owner) are all paths that change.
    private static let pathCommands: Set<String> = ["rm", "chmod", "chown", "chgrp"]
    /// Commands that write, move or link: every path operand, and every path inside an option,
    /// must stay in the project. Reading from outside is refused too; it errs towards refusing.
    private static let writeCommands: Set<String> = ["mv", "cp", "ln", "tee", "install", "rsync"]
    /// `find` actions that delete, run something, or write a file.
    private static let findActions: Set<String> = [
        "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls",
    ]
    private static let wrappers: Set<String> = [
        "command", "builtin", "{", "!", "then", "do", "else", "if", "while", "until",
    ]
    /// Programs that run whatever they are handed, so what they run cannot be checked here.
    private static let runners: Set<String> = ["xargs", "exec", "nohup", "eval", "ssh", "scp"]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh"]

    static func denies(_ command: String, paths: ProjectPaths, home: String) -> Bool {
        if ["`", "$(", ">(", "<("].contains(where: command.contains) { return true }
        let whole = NSRange(location: 0, length: command.utf16.count)
        if wordPattern.firstMatch(in: command, range: whole) != nil { return true }
        if others.contains(where: { $0.firstMatch(in: command, range: whole) != nil }) { return true }
        if touchesProtectedLocation(command, home: home) { return true }
        if redirectTargets(command).contains(where: { leavesProject($0, paths) }) { return true }
        return commandSegments(command).contains { segmentLeavesProject($0, paths) }
    }

    private static func touchesProtectedLocation(_ command: String, home: String) -> Bool {
        let lower = command.lowercased()
        for dir in protectedLocations {
            for prefix in ["~/", "$home/", "${home}/", home.lowercased() + "/"]
            where lower.contains(prefix + dir.lowercased()) { return true }
        }
        return false
    }

    private static func redirectTargets(_ command: String) -> [String] {
        let ns = command as NSString
        let whole = NSRange(location: 0, length: ns.length)
        return redirects.flatMap { $0.matches(in: command, range: whole) }.map {
            unquote(ns.substring(with: $0.range(at: 1)))
        }
    }

    /// Allowed sinks are the null device and the standard streams; anything else must be a
    /// path inside the project that expands to itself.
    private static func leavesProject(_ target: String, _ paths: ProjectPaths) -> Bool {
        if ["/dev/null", "/dev/stdout", "/dev/stderr"].contains(target) { return false }
        if target.contains("$") { return true }
        if case .outside = paths.check(target) { return true }
        return false
    }

    private static func commandSegments(_ command: String) -> [[String]] {
        command.split(whereSeparator: { ";|&\n".contains($0) }).map {
            $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { unquote(String($0)) }
        }
    }

    private static func segmentLeavesProject(_ tokens: [String], _ paths: ProjectPaths) -> Bool {
        var words = tokens[...]
        while let first = words.first {
            // A subshell's opening parenthesis sticks to the command: `(mv a /tmp)`.
            let bare = String(first.drop { $0 == "(" })
            if bare != first { words = words.dropFirst(); if !bare.isEmpty { words = ([bare] + words)[...] }; continue }
            guard wrappers.contains(first)
                    || first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil else { break }
            words = words.dropFirst()
        }
        guard let head = words.first else { return false }
        let name = (head as NSString).lastPathComponent
        let rest = Array(words.dropFirst())
        if runsAnother(name, rest) { return true }
        if pathCommands.contains(name) {
            var args = rest.filter { !$0.hasPrefix("-") || $0 == "-" }
            // chmod's first operand is the mode, chown's and chgrp's the owner or group.
            if name != "rm" { args = Array(args.dropFirst()) }
            return args.contains { leavesProject($0, paths) }
        }
        if writeCommands.contains(name) { return writesOutside(name, rest, paths) }
        if name == "dd" { return rest.contains { $0.hasPrefix("of=") && leavesProject(String($0.dropFirst(3)), paths) } }
        if name == "find" { return findLeavesProject(rest, paths) }
        return false
    }

    /// `env` and `time` followed by a command, a shell given `-c`, `rsync -e` or `--rsh`, and the
    /// `runners`. A bare `env` (or `env A=1`) only prints the environment.
    private static func runsAnother(_ name: String, _ args: [String]) -> Bool {
        if runners.contains(name) { return true }
        switch name {
        case "time":
            return !args.isEmpty
        case "env":
            return args.contains { !$0.hasPrefix("-") && $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) == nil }
        case "rsync":
            return args.contains { $0.hasPrefix("--rsh") || $0.range(of: #"^-[A-Za-z]*e"#, options: .regularExpression) != nil }
        default:
            return shells.contains(name)
                && args.contains { $0.range(of: #"^-[A-Za-z]*c"#, options: .regularExpression) != nil }
        }
    }

    /// Every operand, and the value inside every option (`--target-directory=/x`, `-t/x`).
    /// A bare `-t /x` shows up as the operand `/x`. `rsync` is also refused for a remote operand.
    private static func writesOutside(_ name: String, _ args: [String], _ paths: ProjectPaths) -> Bool {
        for arg in args {
            var operand = arg
            if arg.hasPrefix("-") {
                if let eq = arg.firstIndex(of: "=") {
                    operand = String(arg[arg.index(after: eq)...])
                } else if let slash = arg.firstIndex(where: { "/~".contains($0) }) {
                    operand = String(arg[slash...])
                } else {
                    continue
                }
            } else if name == "rsync", operand.contains(":") {
                return true
            }
            if leavesProject(operand, paths) { return true }
        }
        return false
    }

    /// A plain `find` only reads. With an action, the start paths and every path it is given
    /// must stay in the project; `-exec rm /etc/x {} \;` is covered by the same sweep.
    private static func findLeavesProject(_ args: [String], _ paths: ProjectPaths) -> Bool {
        guard args.contains(where: findActions.contains) else { return false }
        return args.contains { !$0.hasPrefix("-") && leavesProject($0, paths) }
    }

    private static func unquote(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }
}

// MARK: - Rate limits (rule 9 and the alert limits of 3.8)

enum RateRefusal: String, Equatable {
    case tooManyPending = "too_many_pending"
    case sessionLimit = "session_limit"
    case hourlyLimit = "hourly_limit"
    case blocked = "flood_block"
}

enum AlertDecision: Equatable {
    case send
    /// Several sessions asked while the bucket was empty: send "<n> sessions need you".
    case coalesced(sessions: Int)
    /// Held back by a per-key or bucket limit; the caller audits `alert_dropped`.
    case held
    /// Over the daily cap; the caller audits `alert_dropped`.
    case dropped
}

/// Approval admission and alert throttling. Every window runs on `RelayClock.uptime`, which
/// the system clock cannot move. Thread-safe.
final class RateLimiter: @unchecked Sendable {
    static let maxPending = 4
    static let sessionLimit = 6
    static let sessionWindow: TimeInterval = 600
    static let hourlyLimit = 30
    static let hour: TimeInterval = 3_600
    static let alertKeyInterval: TimeInterval = 30
    static let bucketSize = 10.0
    static let bucketRefill: TimeInterval = 30
    static let dailyCap = 200
    static let approvalReserve = 50
    static let day: TimeInterval = 86_400

    private let clock: RelayClock
    private let lock = NSLock()
    private var pending = 0
    private var sessionStarts: [String: [TimeInterval]] = [:]
    private var hourStarts: [TimeInterval] = []
    private var blockedUntil: TimeInterval = -.infinity

    private var lastAlert: [String: TimeInterval] = [:]
    private var tokens = RateLimiter.bucketSize
    private var tokensAt: TimeInterval
    private var held: Set<String> = []
    private var publishes: [TimeInterval] = []

    init(clock: RelayClock) {
        self.clock = clock
        tokensAt = clock.uptime
    }

    // MARK: approvals

    /// Counts the request when admitted. Pair every admit with `finishApproval()`.
    func admitApproval(session: String) -> RateRefusal? {
        lock.lock(); defer { lock.unlock() }
        let now = clock.uptime
        if now < blockedUntil { return .blocked }
        if pending >= Self.maxPending { return .tooManyPending }
        let recent = (sessionStarts[session] ?? []).filter { now - $0 < Self.sessionWindow }
        sessionStarts[session] = recent
        if recent.count >= Self.sessionLimit { return .sessionLimit }
        hourStarts.removeAll { now - $0 >= Self.hour }
        if hourStarts.count >= Self.hourlyLimit { return .hourlyLimit }
        pending += 1
        sessionStarts[session] = recent + [now]
        hourStarts.append(now)
        return nil
    }

    func finishApproval() {
        lock.lock(); defer { lock.unlock() }
        pending = max(0, pending - 1)
    }

    /// The flood cut-out of 3.5: no approvals for `seconds`.
    func blockApprovals(for seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        blockedUntil = clock.uptime + seconds
    }

    // MARK: alerts

    /// Decides one alert. `.send` and `.coalesced` count as a publish. Approval traffic
    /// skips the per-key and bucket limits (rule 9 bounds it) but counts against the daily cap.
    func admitAlert(session: String, moment: String, approval: Bool = false) -> AlertDecision {
        lock.lock(); defer { lock.unlock() }
        let now = clock.uptime
        publishes.removeAll { now - $0 >= Self.day }
        if publishes.count >= (approval ? Self.dailyCap : Self.dailyCap - Self.approvalReserve) {
            return .dropped
        }
        if approval {
            record(now)
            return .send
        }
        let key = session + "\u{1F}" + moment
        if let last = lastAlert[key], now - last < Self.alertKeyInterval { return .held }
        refill(now)
        guard tokens >= 1 else {
            held.insert(session)
            return .held
        }
        tokens -= 1
        lastAlert[key] = now
        lastAlert = lastAlert.filter { now - $0.value < Self.alertKeyInterval }
        record(now)
        let sessions = held.union([session]).count
        held.removeAll()
        return sessions > 1 ? .coalesced(sessions: sessions) : .send
    }

    private func record(_ now: TimeInterval) {
        publishes.append(now)
    }

    private func refill(_ now: TimeInterval) {
        tokens = min(Self.bucketSize, tokens + (now - tokensAt) / Self.bucketRefill)
        tokensAt = now
    }
}
