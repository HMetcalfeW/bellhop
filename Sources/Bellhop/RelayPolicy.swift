import Foundation

// MARK: - Eligibility

enum ApprovalCategory: String, Equatable {
    case edit, read, net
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
    case shellNotRemote = "shell_not_remote"
    case secret
    case tooLarge = "too_large"
}

enum Eligibility: Equatable {
    /// `show` is the complete decision-relevant text the phone will display.
    case eligible(ApprovalCategory, String)
    case no(IneligibleReason)
}

/// The slice of the relay posture that the policy reads. `init(_: RelayConfig)` below builds it.
struct ApprovalPolicyConfig: Equatable {
    var hasPhoneKey = false
    var paused = false
    /// `SoundAgent` buckets (`claude`, `codex`) that have remote approval switched on.
    var approvalAgents: Set<String> = []
    var edits = true
    var reads = true
    var net = false

    func allows(_ category: ApprovalCategory) -> Bool {
        switch category {
        case .edit: edits
        case .read: reads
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
            net: c.categoryEnabled("net"))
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

    /// Pure: every outside fact is a parameter. Rate limits live in
    /// `RateLimiter` because they need state.
    static func evaluate(
        request: ApprovalRequest, config: ApprovalPolicyConfig, away: Bool,
        home: String = NSHomeDirectory(),
        resolve: @escaping (String) -> String = systemResolve
    ) -> Eligibility {
        if let reason = gate(request, config, away) { return .no(reason) }
        if isShellTool(request.toolName) { return .no(.shellNotRemote) }
        guard let category = category(for: request.toolName) else { return .no(.unsupportedTool) }
        guard config.allows(category) else { return .no(.categoryOff) }
        guard !request.oversize else { return .no(.oversize) }
        guard let input = request.toolInput else { return .no(.malformed) }
        guard let paths = ProjectPaths(cwd: request.cwd, home: home, resolve: resolve) else {
            return .no(.badCwd)
        }
        let target: ToolTarget
        switch ToolTarget.extract(tool: request.toolName, category: category, input: input,
                              paths: paths) {
        case .failure(let reason): return .no(reason)
        case .success(let t): target = t
        }
        return finish(category, target.show, request, paths)
    }

    /// Pairing, pause, per-agent switch, away and permission mode.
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
        case "WebFetch", "WebSearch": .net
        default: nil
        }
    }

    /// A tool that runs a command is never approved from the phone. No static check of a
    /// command line held up (globs, option abbreviation and combined flags each defeated one), so
    /// the user answers on the Mac. Matching is by name and errs wide: Claude `Bash`, `BashOutput`,
    /// `KillShell`; Codex `shell`, `shell_command`, `exec_command`, `local_shell`, `write_stdin`,
    /// unified exec; and anything else whose name says it runs or drives a command. An `mcp__` tool
    /// is not judged by name: its meaning is unknown, so every one is `unsupportedTool`.
    static func isShellTool(_ tool: String) -> Bool {
        guard !tool.hasPrefix("mcp__") else { return false }
        let name = tool.lowercased()
        return ["bash", "shell", "exec", "command", "terminal", "stdin", "pty", "cmd"].contains { name.contains($0) }
    }

    /// No redaction hit, and the detail must fit whole.
    private static func finish(_ category: ApprovalCategory, _ show: String,
                               _ request: ApprovalRequest, _ paths: ProjectPaths) -> Eligibility {
        let folder = (paths.root as NSString).lastPathComponent
        for text in [show, request.title, folder] where Redactor.scrub(text).hits > 0 {
            return .no(.secret)
        }
        guard detailBytes(category, show, request, folder: folder) <= RequestDetail.maxPlaintext else {
            return .no(.tooLarge)
        }
        return .eligible(category, show)
    }

    /// Size of the encrypted request plaintext with its fixed-width fields at their real widths: `rid`
    /// is 22 base64url characters, `digest` 64 hex, `exp` ten digits, the title at most 40. `.max`
    /// when it is over `RequestDetail.maxPlaintext`.
    static func detailBytes(_ category: ApprovalCategory, _ show: String,
                            _ request: ApprovalRequest, folder: String) -> Int {
        let detail = RequestDetail(
            rid: String(repeating: "A", count: 22), sid: request.sessionId, agent: request.agent,
            title: String(request.title.prefix(40)), place: folder, tool: request.toolName,
            cat: category.rawValue, show: show, digest: String(repeating: "0", count: 64), exp: 1_796_472_000)
        return (try? detail.plaintext().count) ?? .max
    }
}

// MARK: - Paths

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
    /// True when the root sits in or below a protected folder (`proj/.git`, `proj/.husky`): every
    /// file under such a root is a hook or config that runs later, whatever its own name.
    private let rootProtected: Bool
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
        rootProtected = [normalized, root].contains { dir in
            ProtectedPaths.containsDirectory(dir.split(separator: "/").map(String.init))
        }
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

    /// Everything below `~/Library` or any dot-folder of home (`~/.ssh`, `~/.config`, `~/.oh-my-zsh`),
    /// whatever the project: those hold the user's own tool and shell setup.
    private func inProtectedLocation(_ path: String) -> Bool {
        let lower = path.lowercased()
        return homes.contains { home in
            let prefix = home.lowercased() + "/"
            guard lower.hasPrefix(prefix),
                  let first = lower.dropFirst(prefix.count).split(separator: "/").first else { return false }
            return ProtectedPaths.protectsHomeEntry(String(first))
        }
    }

    func isInside(_ resolved: String) -> Bool {
        resolved == root || resolved.hasPrefix(root + "/")
    }

    /// Resolves `raw` against the project and applies the containment and protected-path checks.
    func check(_ raw: String) -> Verdict {
        guard !raw.hasPrefix("~") || raw == "~" || raw.hasPrefix("~/") else { return .outside }
        let (path, leftSymlink) = ProjectPaths.lexical(raw, base: lexicalRoot, home: home, resolve: resolve)
        guard !leftSymlink else { return .outside }
        let resolved = resolve(path)
        guard isInside(resolved) else { return .outside }
        if rootProtected { return .protected }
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
        ".husky", ".cargo", ".bundle",
        ".githooks", ".lefthook", ".venv", ".yarn", ".mvn", ".mise", ".devcontainer", ".cursor", ".gemini",
        ".agents", ".circleci", ".buildkite",
    ]
    private static let names: Set<String> = [
        ".envrc", ".npmrc", ".netrc", "claude.md", "agents.md",
        ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile", ".zshrc", ".zshenv",
        ".zprofile", ".zlogin", ".zlogout", ".cshrc", ".tcshrc", ".kshrc", ".inputrc",
        ".mcp.json", ".yarnrc.yml", ".pre-commit-config.yaml", "build.rs", "claude.local.md", ".mise.toml",
        "mise.toml", "mise.local.toml", ".mise.local.toml", ".tool-versions", "lefthook.yml", ".lefthook.yml",
        "lefthook-local.yml", ".lefthook-local.yml", ".overcommit.yml", ".yarnrc", ".pnpmfile.cjs", ".pnp.cjs",
        ".pnp.loader.mjs", "bunfig.toml", "rust-toolchain", "rust-toolchain.toml", "gradle-wrapper.properties",
        ".devcontainer.json", ".gitlab-ci.yml", "gemini.md", "flake.nix", "shell.nix", "devenv.nix",
    ]

    /// True for the first component below home that no remote approval may touch: `Library` and
    /// every dot-folder, since shell, tool and credential setup all lives in hidden entries.
    static func protectsHomeEntry(_ first: String) -> Bool {
        first.hasPrefix(".") || first.caseInsensitiveCompare("Library") == .orderedSame
    }

    /// True when a Grep `glob` names a protected directory or file, so a search cannot be aimed at
    /// one by pattern. Substring-based on purpose: it errs towards refusing.
    static func mentions(_ glob: String) -> Bool {
        guard let variants = expandBraces(glob.lowercased()) else { return true }
        return variants.contains { variant in
            if directories.contains(where: { variant.contains($0) }) { return true }
            if variant.contains("node_modules/.bin") || variant.contains(".config/mise") { return true }
            if names.contains(where: { variant.contains($0) }) { return true }
            if [".env", ".pem", ".key", ".pth", "mise."].contains(where: { variant.contains($0) }) { return true }
            return variant.range(of: #"(?:^|[/*?\[{,!])id_"#, options: .regularExpression) != nil
        }
    }

    /// What a glob segment is tried against: each protected name, and an example of each protected
    /// pattern (`.env*`, `id_*`, `*.pem`, `*.key`).
    private static let globExamples: [String] =
        Array(directories) + Array(names) + [".env", ".env.local", ".pem", "a.pem", ".key", "a.key", "id_rsa", "a.pth", "mise.dev.toml"]

    /// True when a Grep `glob` or Glob `pattern` could select a protected name without spelling it.
    /// A glob is refused when it
    /// - uses `\`, `?` or `[`, or does not brace-expand to at most 64 variants;
    /// - has a segment that starts with `.` and holds `*`, `?`, `[` or `{`, since such a segment
    ///   chooses a hidden name by pattern;
    /// - is empty of names (only `**` segments), so it reaches everything;
    /// - has a segment that, as an `fnmatch` pattern with the leading dot not special, matches a
    ///   protected name (`*` matches `.env`, `*.pe*` matches `.pem`). A bare `**` segment only
    ///   recurses and is skipped, so `Sources/**/*.swift` stays eligible; or
    /// - mentions a protected name (`mentions`).
    static func globRefused(_ glob: String) -> Bool {
        if glob.contains(where: { "\\?[".contains($0) }) || mentions(glob) { return true }
        guard let variants = expandBraces(glob) else { return true }
        if variants.contains(where: { segments(of: $0).allSatisfy { $0 == "**" } }) { return true }
        for candidate in [glob] + variants {
            for segment in segments(of: candidate) where segment != "**" {
                if segment.hasPrefix("."), segment.contains(where: { "*?[{".contains($0) }) { return true }
                if globExamples.contains(where: { fnmatch(segment, $0, FNM_CASEFOLD) == 0 }) { return true }
            }
        }
        return false
    }

    /// True when a Glob `pattern` names a protected path, or spells one with `\`, `?` or `[`, or
    /// aims at hidden names with a wildcard dot segment (`.e*`, `.*`). A Glob lists file names only,
    /// so `**`, `*` and `*.md` pass; `globRefused` is the stricter test for what reads contents.
    static func globTargetsProtected(_ glob: String) -> Bool {
        if glob.contains("\\") || mentions(glob) { return true }
        guard let variants = expandBraces(glob) else { return true }
        for candidate in [glob] + variants {
            for segment in segments(of: candidate) where segment != "**" {
                if segment.hasPrefix("."), segment.contains(where: { "*?[{".contains($0) }) { return true }
                guard segment.contains(where: { "?[".contains($0) }) else { continue }
                if globExamples.contains(where: { fnmatch(segment, $0, FNM_CASEFOLD) == 0 }) { return true }
            }
        }
        return false
    }

    private static func segments(of glob: String) -> [String] {
        var text = Substring(glob)
        while text.hasPrefix("!") { text = text.dropFirst() }
        // `.` and empty segments select nothing, so `./**` and `**/.` are as bare as `**`.
        return text.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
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

    /// True when any of `parts` is a protected folder, or a pair of them is: `node_modules/.bin`, and
    /// `.config/mise*` (the rest of `.config` is not protected). Names compare lower-case: the default
    /// macOS volume is case-insensitive.
    static func containsDirectory(_ parts: [String]) -> Bool {
        let parts = parts.map { $0.lowercased() }
        if parts.contains(where: directories.contains) { return true }
        return zip(parts, parts.dropFirst()).contains { a, b in
            (a == "node_modules" && b == ".bin") || (a == ".config" && b.hasPrefix("mise"))
        }
    }

    /// `relative` are the path components below the project root.
    static func contains(_ relative: [String]) -> Bool {
        if containsDirectory(relative) { return true }
        guard let name = relative.last?.lowercased() else { return false }
        return names.contains(name) || name.hasPrefix(".env") || name.hasPrefix("id_")
            || name.hasSuffix(".pem") || name.hasSuffix(".key") || name.hasSuffix(".pth")
            || (name.hasSuffix(".toml") && (name.hasPrefix("mise.") || name.hasPrefix(".mise.")))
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
                // A glob can spell a protected name without writing it: see `globRefused`.
                if key == "glob", ProtectedPaths.globRefused(text) { return .failure(.protectedPath) }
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

    /// A Glob pattern can name a place itself. Grep patterns are regexes, not places. A Glob lists
    /// names and never contents, so a broad pattern is fine; one that aims at a protected path is not.
    private static func patternProblem(_ pattern: String, tool: String, _ paths: ProjectPaths) -> IneligibleReason? {
        guard tool == "Glob" else { return nil }
        if pattern.split(separator: "/").contains("..") { return .outsideProject }
        if pattern.hasPrefix("/") || pattern.hasPrefix("~") {
            let literal = pattern.prefix { !"*?[{".contains($0) }
            let dir = literal.hasSuffix("/") ? String(literal.dropLast()) : String(literal)
            switch paths.check(dir.isEmpty ? "/" : dir) {
            case .ok: break
            case .outside: return .outsideProject
            case .protected: return .protectedPath
            }
        }
        return ProtectedPaths.globTargetsProtected(pattern) ? .protectedPath : nil
    }
}

// MARK: - Rate limits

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

    /// The flood cut-out: no approvals for `seconds`.
    func blockApprovals(for seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        blockedUntil = clock.uptime + seconds
    }

    // MARK: alerts

    /// Decides one alert. `.send` and `.coalesced` count as a publish. Approval traffic
    /// skips the per-key and bucket limits (the approval limits bound it) but counts against the daily cap.
    func admitAlert(session: String, moment: String, approval: Bool = false) -> AlertDecision {
        lock.lock(); defer { lock.unlock() }
        let now = clock.uptime
        guard hasPublishBudget(at: now, approval: approval) else { return .dropped }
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

    /// User-initiated tests share the notification budget and keep any held session alerts intact.
    func admitTestAlert() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock.uptime
        guard hasPublishBudget(at: now, approval: false) else { return false }
        refill(now)
        guard tokens >= 1 else { return false }
        tokens -= 1
        record(now)
        return true
    }

    func forgetHeldAlert(session: String) {
        lock.lock(); defer { lock.unlock() }
        held.remove(session)
    }

    func clearHeldAlerts() {
        lock.lock(); defer { lock.unlock() }
        held.removeAll()
    }

    private func hasPublishBudget(at now: TimeInterval, approval: Bool) -> Bool {
        publishes.removeAll { now - $0 >= Self.day }
        return publishes.count < (approval ? Self.dailyCap : Self.dailyCap - Self.approvalReserve)
    }

    private func record(_ now: TimeInterval) {
        publishes.append(now)
    }

    private func refill(_ now: TimeInterval) {
        tokens = min(Self.bucketSize, tokens + (now - tokensAt) / Self.bucketRefill)
        tokensAt = now
    }
}
