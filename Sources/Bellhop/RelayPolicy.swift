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
        if category == .shell, !ShellAllowlist.permits(target.show, paths: paths) {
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
    /// The home directory as written and as it resolves; the protected locations sit below both.
    private let homes: Set<String>

    /// Nil when `cwd` is not absolute, or is the home directory, any ancestor of it (`/`,
    /// `/Users`), or a direct child of home.
    init?(cwd: String, home: String, resolve: @escaping (String) -> String) {
        guard cwd.hasPrefix("/") else { return nil }
        self.home = ProjectPaths.lexical(home, base: "/", home: home).path
        self.resolve = resolve
        let normalized = ProjectPaths.lexical(cwd, base: "/", home: home).path
        lexicalRoot = normalized
        root = resolve(normalized)
        homes = [self.home, resolve(self.home)]
        for dir in [normalized, root] {
            if dir == "/" || homes.contains(dir) { return nil }
            if homes.contains(where: { $0.hasPrefix(dir + "/") }) { return nil }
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

    /// `~/Library`, `~/.ssh`, `~/.claude`, `~/.codex` and everything below them, whatever the project.
    private func inProtectedLocation(_ path: String) -> Bool {
        let lower = path.lowercased()
        return homes.contains { home in
            ProtectedPaths.homeLocations.contains { location in
                let place = (home + "/" + location).lowercased()
                return lower == place || lower.hasPrefix(place + "/")
            }
        }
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
        if [resolved, path].contains(where: inProtectedLocation) { return .protected }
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

    /// Directories of the home folder that no remote approval may touch.
    static let homeLocations = ["Library", ".ssh", ".claude", ".codex"]

    /// True when a Grep `glob` names a protected directory or file, so a search cannot be aimed at
    /// one by pattern. Substring-based on purpose: it errs towards refusing.
    static func mentions(_ glob: String) -> Bool {
        guard let variants = expandBraces(glob.lowercased()) else { return true }
        return variants.contains { variant in
            if directories.contains(where: { variant.contains($0) }) { return true }
            if variant.contains("node_modules/.bin") { return true }
            if names.contains(where: { variant.contains($0) }) { return true }
            if [".env", ".pem", ".key"].contains(where: { variant.contains($0) }) { return true }
            return variant.range(of: #"(?:^|[/*?\[{,!])id_"#, options: .regularExpression) != nil
        }
    }

    /// `a{b,c}d` becomes `abd`, `acd`. Nil when the braces do not balance or the result would pass
    /// 64 variants: such a glob is refused rather than guessed at.
    private static func expandBraces(_ glob: String) -> [String]? {
        var index = glob.startIndex
        func sequence(insideBraces: Bool) -> [String]? {
            var out = [""]
            while index < glob.endIndex {
                let c = glob[index]
                if insideBraces && (c == "," || c == "}") { return out }
                index = glob.index(after: index)
                guard c == "{" else { out = out.map { $0 + String(c) }; continue }
                var alternatives: [String] = []
                while true {
                    guard let part = sequence(insideBraces: true), index < glob.endIndex else { return nil }
                    alternatives += part
                    let closer = glob[index]
                    index = glob.index(after: index)
                    if closer == "}" { break }
                }
                out = out.flatMap { head in alternatives.map { head + $0 } }
                if out.count > 64 { return nil }
            }
            return insideBraces ? nil : out
        }
        return sequence(insideBraces: false)
    }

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
            return replacement(input)
        case "MultiEdit":
            guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else { return nil }
            var parts: [String] = []
            for edit in edits {
                guard let part = replacement(edit) else { return nil }
                parts.append(part)
            }
            return parts.joined(separator: "\n")
        case "NotebookEdit":
            guard let source = input["new_source"] as? String else { return nil }
            return "\(input["edit_mode"] as? String ?? "replace") cell \(input["cell_id"] as? String ?? "?")\n\(source)"
        default:
            return nil
        }
    }

    /// One replacement as the phone shows it. `replace_all` changes what the edit does, so it is
    /// part of the text; a value that is not a boolean is malformed.
    private static func replacement(_ edit: [String: Any]) -> String? {
        guard let old = edit["old_string"] as? String, let new = edit["new_string"] as? String else { return nil }
        var all = false
        if let flag = edit["replace_all"] {
            guard let value = flag as? Bool else { return nil }
            all = value
        }
        return "--- replace\(all ? " (every occurrence)" : "")\n\(old)\n--- with\n\(new)"
    }

    private static let patchHeaders = ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "]
    private static let patchMarkers: Set<String> = ["*** Begin Patch", "*** End Patch", "*** End of File"]

    /// Codex `apply_patch`: every `*** Add/Update/Delete File:` and `*** Move to:` target must pass.
    /// Lines split on `\n` alone, over unicode scalars (Swift reads `\r\n` as one Character, which
    /// would hide a header behind a carriage return), and each is trimmed of whitespace and `\r`.
    /// A line that contains `***` and is not exactly a header or marker is refused, so no header
    /// can slip past by being indented, mis-spaced or run together with other text.
    private static func patch(_ input: [String: Any], _ paths: ProjectPaths) -> Result<ToolTarget, IneligibleReason> {
        let text = (input["command"] ?? input["input"] ?? input["patch"]).flatMap(patchText)
        guard let text else { return .failure(.malformed) }
        // Targets are resolved against the working directory the patch will run in. It may be named,
        // but only as the session's own directory: any other would need its own project check.
        for key in ["workdir", "cwd"] {
            guard let value = input[key] else { continue }
            guard let dir = value as? String, !dir.isEmpty else { return .failure(.malformed) }
            let named = ProjectPaths.lexical(dir, base: paths.root, home: paths.home).path
            guard paths.resolve(named) == paths.root else { return .failure(.outsideProject) }
        }
        var targets: [String] = []
        for scalars in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.contains("***"), !patchMarkers.contains(line) else { continue }
            guard let marker = patchHeaders.first(where: line.hasPrefix) else { return .failure(.malformed) }
            let target = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty, !target.contains("***"),
                  !target.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
                return .failure(.malformed)
            }
            targets.append(target)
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
        var extras = ""
        if tool == "Grep" {
            for key in ["glob", "type"] {
                guard let value = input[key] else { continue }
                guard let text = value as? String else { return .failure(.malformed) }
                // A glob with a character class or `?` can spell a protected name without writing it.
                if key == "glob", text.contains("?") || text.contains("[") || ProtectedPaths.mentions(text) {
                    return .failure(.protectedPath)
                }
                extras += "\n\(key): \(text)"
            }
        }
        var searchPath = paths.root
        if let value = input["path"] {
            guard let text = value as? String else { return .failure(.malformed) }
            searchPath = text
        }
        let base: String
        switch resolved(searchPath, paths) {
        case .failure(let reason): return .failure(reason)
        case .success(let p): base = p
        }
        if let reason = patternProblem(pattern, tool: tool, paths) { return .failure(reason) }
        return .success(ToolTarget(show: "\(tool) \(pattern)\nin \(base)\(extras)"))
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

// MARK: - Shell allowlist (rule 7)

/// A command is eligible only if every part of it is understood here; anything else is walked to
/// the Mac. Shell is off by default, and this still is a seat belt, not a guarantee: `make` and
/// `npm run` run whatever the project says. What it does guarantee is that nothing outside the
/// listed programs runs, that no path operand, option value or redirect leaves the project or
/// touches a protected path, and that nothing hides what runs (quotes, expansion, grouping).
enum ShellAllowlist {
    /// Quoting, escaping, expansion, substitution and grouping are how a command hides what it runs
    /// from a text check. A command that needs any of them is walked to the Mac.
    private static let forbiddenCharacters: Set<Character> = ["'", "\"", "\\", "$", "`", "(", ")", "{", "}"]

    private static let readers: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "rg", "stat", "file", "diff", "echo", "pwd", "which", "true", "find",
    ]
    /// Operands of these are all paths that change; each must be inside the project and not protected.
    private static let fileCommands: Set<String> = ["mkdir", "touch", "cp", "mv", "rm"]
    private static let gitSubcommands: Set<String> = [
        "status", "diff", "log", "show", "branch", "add", "commit", "restore", "switch", "checkout", "stash", "fetch", "pull",
    ]
    private static let gitGlobalFlags: Set<String> = ["--no-pager", "-P", "--no-optional-locks"]
    private static let runnerSubcommands: [String: Set<String>] = [
        "swift": ["build", "test"],
        "npm": ["test", "run", "ci", "install"],
        "yarn": ["test", "run", "install", "build", "lint", "check"],
        "pnpm": ["test", "run", "install", "build", "lint", "check", "ci"],
        "cargo": ["build", "test", "check", "clippy", "fmt"],
        "go": ["build", "test", "vet"],
    ]
    /// Runners that also work with no subcommand (`yarn` installs).
    private static let bareRunners: Set<String> = ["yarn", "pnpm"]
    private static let plainRunners: Set<String> = ["make", "pytest"]
    private static let pythonModules: Set<String> = ["pytest", "unittest"]
    /// The only `VAR=value` prefixes: none of them changes which program runs or where it looks.
    private static let allowedVariables: Set<String> = [
        "CI", "DEBUG", "NODE_ENV", "FORCE_COLOR", "NO_COLOR", "RUST_BACKTRACE", "RUST_LOG", "TERM", "LANG", "LC_ALL",
        "V", "VERBOSE",
    ]
    /// Options that name a directory, a file to read as a program or config, or an output, on any
    /// command. Refused outright rather than judged one by one.
    private static let refusedShortFlags: Set<String> = ["-f", "-o", "-d", "-g"]
    private static let refusedLongFlags = [
        "--file", "--prefix", "--manifest-path", "--package-path", "--cwd", "--dir", "--directory", "--makefile",
        "--output", "--git-dir", "--work-tree", "--exec-path", "--upload-pack", "--receive-pack", "--config-env",
        "--config", "--pre", "--hostname-bin", "--global", "--location", "--userconfig", "--globalconfig",
        "--registry", "--exec",
    ]
    /// `find` actions that delete, run something, or write a file.
    private static let findActions: Set<String> = [
        "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls",
    ]

    /// `>`, `>>`, `>|`, `&>`, `&>>`, `>&word` (stdout and stderr to a file), and `<` input.
    private static let redirects: [NSRegularExpression] = [
        #"(?:\d*|&)>>?\|?\s*([^\s;|&<>()]+)"#,
        #"\d*>&\s*([^\s;|&<>()0-9-][^\s;|&<>()]*)"#,
        #"\d*<\s*([^\s;|&<>()]+)"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    /// `2>&1`, `>&2`, `>&-`: duplicating a descriptor is not a file.
    private static let descriptorDuplicate = try! NSRegularExpression(pattern: #"\d*>&(?:[0-9]+|-)"#)
    private static let assignment = try! NSRegularExpression(pattern: #"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$"#)
    private static let nullSinks: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr"]

    static func permits(_ command: String, paths: ProjectPaths) -> Bool {
        if command.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) { return false }
        if command.contains(where: forbiddenCharacters.contains) || command.contains("<<") { return false }
        guard let (bare, targets) = strippingRedirects(command) else { return false }
        guard targets.allSatisfy({ nullSinks.contains($0) || operandStaysInProject($0, paths) }) else { return false }
        let segments = bare.split(whereSeparator: { ";|&".contains($0) }).map {
            $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        }.filter { !$0.isEmpty }
        return !segments.isEmpty && segments.allSatisfy { permits(segment: $0, paths: paths) }
    }

    /// The command with every redirect cut out, and the file each one names. Nil if a `<` or `>`
    /// is left over, which means a form this does not understand.
    private static func strippingRedirects(_ command: String) -> (String, [String])? {
        let text = NSMutableString(string: command)
        var targets: [String] = []
        func cut(_ regex: NSRegularExpression, captures: Bool) {
            let matches = regex.matches(in: text as String, range: NSRange(location: 0, length: text.length))
            for match in matches.reversed() {
                if captures { targets.append(text.substring(with: match.range(at: 1))) }
                text.replaceCharacters(in: match.range, with: " ")
            }
        }
        cut(descriptorDuplicate, captures: false)
        redirects.forEach { cut($0, captures: true) }
        let bare = text as String
        return bare.contains("<") || bare.contains(">") ? nil : (bare, targets)
    }

    private static func isProjectFile(_ raw: String, _ paths: ProjectPaths) -> Bool {
        if case .ok = paths.check(raw) { return true }
        return false
    }

    private static func permits(segment tokens: [String], paths: ProjectPaths) -> Bool {
        var words = tokens[...]
        while let first = words.first, let match = assignment.firstMatch(
            in: first, range: NSRange(location: 0, length: first.utf16.count)) {
            let name = (first as NSString).substring(with: match.range(at: 1))
            let value = (first as NSString).substring(with: match.range(at: 2))
            guard allowedVariables.contains(name), value.isEmpty || operandStaysInProject(value, paths) else { return false }
            words = words.dropFirst()
        }
        guard let head = words.first, !head.contains("/") else { return false }
        let args = Array(words.dropFirst())
        guard argumentsStayInProject(args, paths) else { return false }
        return headIsUnderstood(head, args)
    }

    /// Every operand, and the value inside every option, must be a path in the project that is not
    /// protected; the options in `refused*Flags` are refused whatever they hold.
    private static func argumentsStayInProject(_ args: [String], _ paths: ProjectPaths) -> Bool {
        var options = true
        for arg in args {
            if arg == "--" { options = false; continue }
            if arg == "-" { continue }
            if options, arg.hasPrefix("-") {
                if refused(flag: arg) { return false }
                if let value = optionValue(arg), !operandStaysInProject(value, paths) { return false }
                continue
            }
            if !operandStaysInProject(arg, paths) { return false }
        }
        return true
    }

    private static func refused(flag: String) -> Bool {
        if refusedShortFlags.contains(flag) { return true }
        if flag.hasPrefix("-C") && !flag.hasPrefix("--") { return true }
        return refusedLongFlags.contains { flag == $0 || flag.hasPrefix($0 + "=") }
    }

    /// `--out=x` gives `x`; `-I/x` gives `/x`; a plain flag has no value of its own (a value that
    /// follows it is the next operand and is checked there).
    private static func optionValue(_ flag: String) -> String? {
        if let eq = flag.firstIndex(of: "=") { return String(flag[flag.index(after: eq)...]) }
        if let at = flag.firstIndex(where: { "/~".contains($0) }) { return String(flag[at...]) }
        return nil
    }

    private static func operandStaysInProject(_ operand: String, _ paths: ProjectPaths) -> Bool {
        if operand.isEmpty { return true }
        if operand.contains("://") { return false }
        if let eq = operand.firstIndex(of: "="), operand.first != "=" {
            // `CC=/tmp/x`: the part after `=` is what the program will use.
            guard operandStaysInProject(String(operand[operand.index(after: eq)...]), paths) else { return false }
        }
        return isProjectFile(operand, paths)
    }

    private static func headIsUnderstood(_ head: String, _ args: [String]) -> Bool {
        if readers.contains(head) {
            if head == "find" { return !args.contains(where: findActions.contains) }
            return true
        }
        if fileCommands.contains(head) || plainRunners.contains(head) { return true }
        if head == "git" { return gitIsUnderstood(args) }
        if head.range(of: "^python[0-9.]*$", options: .regularExpression) != nil { return pythonIsUnderstood(args) }
        guard let subcommands = runnerSubcommands[head] else { return false }
        guard let sub = args.first(where: { !$0.hasPrefix("-") }) else { return bareRunners.contains(head) }
        // The subcommand must come first: `npm --foo run` would hide what `--foo` takes.
        return args.first == sub && subcommands.contains(sub)
    }

    private static func pythonIsUnderstood(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        if first == "-m" { return args.count >= 2 && pythonModules.contains(args[1]) }
        return first.hasPrefix("-m") && pythonModules.contains(String(first.dropFirst(2)))
    }

    /// `git <sub> ...` with no way to name another repository, config, program or hook path.
    private static func gitIsUnderstood(_ args: [String]) -> Bool {
        var rest = args[...]
        while let flag = rest.first, flag.hasPrefix("-") {
            guard gitGlobalFlags.contains(flag) else { return false }
            rest = rest.dropFirst()
        }
        guard let sub = rest.first, gitSubcommands.contains(sub) else { return false }
        let tail = rest.dropFirst()
        if tail.contains(where: { $0 == "-e" || $0.hasPrefix("-c") }) { return false }
        // A remote operand (`host:path`, `user@host`, a refspec) could name any place.
        if ["fetch", "pull"].contains(sub), tail.contains(where: { !$0.hasPrefix("-") && ($0.contains(":") || $0.contains("@")) }) {
            return false
        }
        return true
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
