import BellhopSupport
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
    /// Agent names (`claude`, `codex`) that have remote approval switched on.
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

    /// The real location of a path, or nil when it cannot be settled. Eligibility uses only this.
    static let resolvePath: (String) -> String? = { realPath($0) }

    /// `realpath(3)` for a path that may not exist yet (a `Write` creates its file). Foundation's
    /// `resolvingSymlinksInPath` leaves a missing leaf's symlinked parent unresolved, which would
    /// let `link/new.txt` through, so this resolves the deepest ancestor that exists and appends
    /// the rest. A dangling symlink is followed to where it points: writing through it would
    /// create the target, wherever that is. Nil whenever the answer is uncertain: an answer the
    /// kernel does not agree with, any failure but a missing name (below a regular file, ENOTDIR,
    /// the path names nothing a tool could create; a loop or a denied lookup hides where it leads),
    /// a missing `.` or `..` (what it steps out of is unknown), or a dangling link whose target has
    /// a `.` or `..` name or a trailing slash (a link's `..` is its target's parent, not the text's,
    /// and a trailing slash needs a directory), or a NUL in the path.
    static func realPath(_ path: String, depth: Int = 0) -> String? {
        guard depth < 16, !path.containsNUL else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(path, &buffer) != nil {
            // realpath(3) drops `.` and `..` by text, so a link to `file.txt/.` comes back as
            // `file.txt` though opening it fails. Its answer counts only when the kernel, following
            // the path itself, reaches the same file.
            let real = String(cString: buffer)
            return isSameFile(path, real) ? real : nil
        }
        guard errno == ENOENT, path != "/", let name = ProjectPaths.components(of: path).last,
              !ProjectPaths.isDotName(name) else { return nil }
        var info = stat()
        guard lstat(path, &info) != 0 else {
            // It exists, yet a name is missing: a dangling link explains that, and nothing else is trusted.
            guard info.st_mode & S_IFMT == S_IFLNK, let target = linkTarget(path),
                  !ProjectPaths.components(of: target).contains(where: ProjectPaths.isDotName),
                  !target.scalarEnds(with: "/") else { return nil }
            // A relative target is read from the link's real directory, as the kernel reads it.
            guard let directory = realPath(ProjectPaths.parent(of: path), depth: depth + 1) else { return nil }
            let absolute = target.scalarStarts(with: "/") ? target : directory + "/" + target
            return realPath("/" + ProjectPaths.components(of: absolute).joined(separator: "/"), depth: depth + 1)
        }
        // A missing name is appended to its resolved parent.
        guard errno == ENOENT, let parent = realPath(ProjectPaths.parent(of: path), depth: depth) else { return nil }
        return (parent == "/" ? "" : parent) + "/" + name
    }

    /// True when `path` exists and is a directory, following links. The session's working
    /// directory must be one: `realPath` settles a missing name too, for targets a tool will create.
    static let isExistingDirectory: (String) -> Bool = { path in
        var info = stat()
        return !path.containsNUL && stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// True when both paths, links followed, are one file on one device.
    private static func isSameFile(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        guard stat(a, &first) == 0, stat(b, &second) == 0 else { return false }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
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
        resolve: @escaping (String) -> String? = resolvePath,
        isDirectory: @escaping (String) -> Bool = isExistingDirectory
    ) -> Eligibility {
        screen(request: request, config: config, away: away, home: home, resolve: resolve,
               isDirectory: isDirectory).verdict
    }

    /// `evaluate`, with the project folder's name and the title as the phone is shown them when the request is
    /// eligible. Both were checked for secrets and counted in the size, so they are the only ones the phone may
    /// be shown; neither is read a second time for it.
    static func screen(
        request: ApprovalRequest, config: ApprovalPolicyConfig, away: Bool,
        home: String = NSHomeDirectory(),
        resolve: @escaping (String) -> String? = resolvePath,
        isDirectory: @escaping (String) -> Bool = isExistingDirectory
    ) -> (verdict: Eligibility, place: String?, title: String?) {
        var paths: ProjectPaths?
        let verdict = judge(request, config, away, home, resolve, isDirectory, paths: &paths)
        guard case .eligible = verdict, let paths else { return (verdict, nil, nil) }
        let written = heading(request, folder: paths.folder)
        return (verdict, written.place, written.title)
    }

    private static func judge(
        _ request: ApprovalRequest, _ config: ApprovalPolicyConfig, _ away: Bool, _ home: String,
        _ resolve: @escaping (String) -> String?, _ isDirectory: @escaping (String) -> Bool,
        paths screened: inout ProjectPaths?
    ) -> Eligibility {
        if let reason = gate(request, config, away) { return .no(reason) }
        if isShellTool(request.toolName) { return .no(.shellNotRemote) }
        guard let category = category(for: request.toolName) else { return .no(.unsupportedTool) }
        guard config.allows(category) else { return .no(.categoryOff) }
        guard !request.oversize else { return .no(.oversize) }
        guard let input = request.toolInput else { return .no(.malformed) }
        guard let paths = ProjectPaths(cwd: request.cwd, home: home, resolve: resolve, isDirectory: isDirectory) else {
            return .no(.badCwd)
        }
        screened = paths
        let target: ToolTarget
        switch ToolTarget.extract(tool: request.toolName, category: category, input: input,
                              paths: paths) {
        case .failure(let reason): return .no(reason)
        case .success(let t): target = t
        }
        return finish(category, target, request, paths)
    }

    /// Pairing, pause, per-agent switch, away and permission mode.
    private static func gate(_ r: ApprovalRequest, _ c: ApprovalPolicyConfig, _ away: Bool) -> IneligibleReason? {
        if !c.hasPhoneKey { return .notPaired }
        if c.paused { return .paused }
        let agent = AgentID(rawValue: r.agent)
        if !agent.support(.phoneApprovals).isAvailable || !c.approvalAgents.contains(r.agent) { return .approvalOff }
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

    /// The detail must fit whole, with no redaction hit.
    private static func finish(_ category: ApprovalCategory, _ target: ToolTarget,
                               _ request: ApprovalRequest, _ paths: ProjectPaths) -> Eligibility {
        let folder = paths.folder
        let show = target.text.shown()
        // The size test goes first, which also bounds what the secret rules are run over.
        guard detailBytes(category, show, request, folder: folder) <= RequestDetail.maxPlaintext else {
            return .no(.tooLarge)
        }
        // The rules read each text as the request holds it, never as it is marked for the phone.
        for text in [target.text.raw, request.title, folder] + target.alsoRead where holdsSecret(text) {
            return .no(.secret)
        }
        return .eligible(category, show)
    }

    /// True when a secret rule matches `text` in any of three readings: as it is; as `Redactor.prepared` gives
    /// it (format characters out, control characters and line breaks turned into spaces, runs of space closed
    /// up); and as `prepared` gives it once every default-ignorable scalar is out. A hidden character can split
    /// a token or a keyword so that no rule matches it, and `prepared` keeps those that are not format
    /// characters (U+034F, U+3164, a variation selector).
    private static func holdsSecret(_ text: String) -> Bool {
        let visible = String(text.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        return [text, Redactor.prepared(text), Redactor.prepared(visible)].contains { Redactor.scrub($0).hits > 0 }
    }

    static let maxTitle = 40

    /// The title and the folder's name as the phone shows them. A space at the end of the title says nothing
    /// (the cut can leave one), so it goes; one that ends the folder's name is part of the name.
    static func heading(_ request: ApprovalRequest, folder: String) -> (title: String, place: String) {
        var title = String(request.title.prefix(maxTitle)).unicodeScalars
        while title.last == " " { title.removeLast() }
        return (marked(String(title)), markedToEnd(folder))
    }

    /// Size of the encrypted request plaintext with its fixed-width fields at their real widths: `rid`
    /// is 22 base64url characters, `digest` 64 hex, `exp` ten digits, the title and folder as written.
    /// `.max` when it is over `RequestDetail.maxPlaintext`.
    static func detailBytes(_ category: ApprovalCategory, _ show: String,
                            _ request: ApprovalRequest, folder: String) -> Int {
        let written = heading(request, folder: folder)
        let detail = RequestDetail(
            rid: String(repeating: "A", count: 22), sid: request.sessionId, agent: request.agent,
            title: written.title, place: written.place, tool: request.toolName,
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
    /// Nil when a path cannot be settled; every such path is ineligible.
    let resolve: (String) -> String?
    /// True when a path is an existing directory, links followed.
    private let isDirectory: (String) -> Bool
    /// `cwd` with symlinks resolved: the real project root.
    let root: String
    /// `cwd` as written, with empty names and a trailing slash removed.
    private let lexicalRoot: String
    /// The home directory as written and as it resolves; the protected locations sit below both.
    private let homes: Set<String>

    /// Nil when `cwd` is not absolute, has a `.` or `..` component (a working directory is reported
    /// plainly, and `..` below a missing name, a file or a link lands somewhere the text does not
    /// say), cannot be resolved, is not an existing directory as written and as resolved, or is the
    /// home directory, any ancestor of it (`/`, `/Users`), or a direct child of home. Nil too when
    /// home cannot be resolved, since its protected locations could not be placed, and when either
    /// holds a NUL.
    init?(cwd: String, home: String, resolve: @escaping (String) -> String?,
          isDirectory: @escaping (String) -> Bool) {
        guard !cwd.containsNUL, !home.containsNUL else { return nil }
        let cwdNames = ProjectPaths.components(of: cwd)
        guard cwd.scalarStarts(with: "/"), !ProjectPaths.hasDotName(cwd),
              let home = ProjectPaths.lexical(home, base: "/", home: home),
              isDirectory(cwd) else { return nil }
        let lexicalRoot = "/" + cwdNames.joined(separator: "/")
        guard let root = resolve(lexicalRoot), isDirectory(root), let realHome = resolve(home) else { return nil }
        self.home = home
        self.resolve = resolve
        self.isDirectory = isDirectory
        self.lexicalRoot = lexicalRoot
        self.root = root
        homes = [home, realHome]
        // By folded name, as the volume compares them, and by whole name: a character-level prefix
        // test misses a home whose name starts with a combining mark.
        let homeNames = homes.map { ProjectPaths.components(of: $0).map(ProtectedPaths.fold) }
        for dir in [lexicalRoot, root] {
            let names = ProjectPaths.components(of: dir).map(ProtectedPaths.fold)
            let tooBroad = homeNames.contains { home in home.starts(with: names) || Array(names.dropLast()) == home }
            if tooBroad { return nil }
        }
    }

    /// The project folder's name, as the phone shows it.
    var folder: String { (root as NSString).lastPathComponent }

    /// `.` or `..`, compared by scalars: only these exact names step in place or up.
    static func isDotName(_ name: String) -> Bool {
        name.unicodeScalars.elementsEqual(".".unicodeScalars) || name.unicodeScalars.elementsEqual("..".unicodeScalars)
    }

    /// True when any name in `path` is `.` or `..`.
    static func hasDotName(_ path: String) -> Bool {
        components(of: path).contains(where: isDotName)
    }

    static func parent(of path: String) -> String {
        "/" + components(of: path).dropLast().joined(separator: "/")
    }

    /// Makes `raw` absolute against `base` and removes `.` and `..` without touching the disk.
    /// Nil when a `..` steps out of a directory that `canStepOut` rejects: a symlinked directory's
    /// `..` is its target's parent, somewhere other than the text says. Nil when a `.` or `..`
    /// follows a name that `isDirectory` rejects: below a file it fails, yet the text would
    /// show the file's own path or its parent's. Nil too when either path holds a NUL, before
    /// any lookup.
    static func lexical(_ raw: String, base: String, home: String,
                        canStepOut: ((String) -> Bool)? = nil, isDirectory: ((String) -> Bool)? = nil) -> String? {
        guard !raw.containsNUL, !base.containsNUL else { return nil }
        var text = raw
        if text == "~" || text.scalarStarts(with: "~/") { text = home + String(text.unicodeScalars.dropFirst()) }
        if !text.scalarStarts(with: "/") { text = base + "/" + text }
        var stack: [String] = []
        for part in components(of: text) {
            guard part == "." || part == ".." else { stack.append(part); continue }
            if let isDirectory, !stack.isEmpty, !isDirectory("/" + stack.joined(separator: "/")) { return nil }
            if part == "." { continue }
            guard !stack.isEmpty else { continue }
            if let canStepOut, !canStepOut("/" + stack.joined(separator: "/")) { return nil }
            stack.removeLast()
        }
        return "/" + stack.joined(separator: "/")
    }

    /// `raw` made absolute against `base`, with this project's home and `..` test.
    func normalize(_ raw: String, base: String) -> String? {
        ProjectPaths.lexical(raw, base: base, home: home, canStepOut: ProjectPaths.stepOutTest(resolve),
                             isDirectory: isDirectory)
    }

    /// The names in a path, split on the `/` scalar. `String.split(separator:)` works on grapheme
    /// clusters, so a combining mark after a slash (`/\u{301}`) would fuse with it and hide the
    /// boundary the filesystem honours.
    ///
    /// A leading `/System/Volumes/Data` of an absolute path is dropped: the firmlink spells every
    /// user path a second way (`/System/Volumes/Data/Users/x` is `/Users/x`), and a name that
    /// differs only there would slip past every comparison with the home folder or the project
    /// root. A relative text (a glob `System/Volumes/Data/**`) names a folder of the project and
    /// stays as written.
    static func components(of path: String) -> [String] {
        let names = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)) }
        guard path.scalarStarts(with: "/"), names.count >= 3,
              names.prefix(3).map(ProtectedPaths.fold) == ["system", "volumes", "data"] else { return names }
        return Array(names.dropFirst(3))
    }

    /// The names in a path as the default macOS volume compares them.
    static func foldedComponents(of path: String) -> [String] {
        components(of: path).map(ProtectedPaths.fold)
    }

    /// The `..` test for a resolver: `..` out of `dir` lands on its textual parent when `dir`
    /// resolves to its resolved parent plus its own name. A name that does not resolve fails.
    static func stepOutTest(_ resolve: @escaping (String) -> String?) -> (String) -> Bool {
        { dir in
            guard let name = components(of: dir).last, let real = resolve(dir),
                  let above = resolve(parent(of: dir)) else { return false }
            return real == (above == "/" ? "" : above) + "/" + name
        }
    }

    /// Everything below `~/Library` or any dot-folder of home (`~/.ssh`, `~/.config`, `~/.oh-my-zsh`),
    /// whatever the project: those hold the user's own tool and shell setup.
    private func inProtectedLocation(_ path: String) -> Bool {
        let names = ProjectPaths.components(of: path).map(ProtectedPaths.fold)
        return homes.contains { home in
            let homeNames = ProjectPaths.components(of: home).map(ProtectedPaths.fold)
            guard names.count > homeNames.count, names.starts(with: homeNames) else { return false }
            return ProtectedPaths.protectsHomeEntry(names[homeNames.count])
        }
    }

    /// Exact names: the resolver answers with the spelling on disk, and on a case-sensitive volume
    /// `Proj` and `proj` are two folders, so a name that only folds alike is not inside.
    func isInside(_ resolved: String) -> Bool {
        ProjectPaths.components(of: resolved).starts(with: ProjectPaths.components(of: root))
    }

    /// The root as resolved and as written. A path below either is checked against that spelling.
    private var rootSpellings: [String] { [root, lexicalRoot] }

    /// Where `.claude` sits when the root is a Claude Code worktree, `<repo>/.claude/worktrees/<name>`,
    /// or any folder inside one. A repository name must come before it (a worktree at `/` is no
    /// repository's), and no `node_modules` anywhere above it: such a `.claude` belongs to a package,
    /// not to the user. The exemption needs the marker's exact names, ASCII case aside; the volume's
    /// wider folding would also accept `worktreeſ`, which on a case-sensitive volume is another
    /// folder inside the protected `.claude`.
    static func worktreeMarker(_ rootParts: [String]) -> Int? {
        guard rootParts.count >= 4 else { return nil }
        for at in stride(from: rootParts.count - 3, through: 1, by: -1)
        where asciiLowercased(rootParts[at]) == ".claude" && asciiLowercased(rootParts[at + 1]) == "worktrees" {
            let above = rootParts[..<at].map(ProtectedPaths.fold)
            return above.contains("node_modules") ? nil : at
        }
        return nil
    }

    /// `name` with ASCII letters lowercased, or nil when it holds anything but ASCII.
    private static func asciiLowercased(_ name: String) -> String? {
        guard name.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        return name.lowercased()
    }

    /// True when a protected directory sits anywhere in `full`, above the root or below it. A
    /// Claude Code worktree sits below a protected `.claude` through no choice of the user, so
    /// for a path under a worktree root, in either spelling, `.claude/worktrees` does not count.
    /// The names on each side of it are checked apart, so dropping it cannot join two names into
    /// a protected pair such as `node_modules/.bin`.
    private func hasProtectedDirectory(_ full: String) -> Bool {
        let parts = ProjectPaths.components(of: full)
        for base in rootSpellings {
            let baseParts = ProjectPaths.components(of: base)
            guard parts.starts(with: baseParts), let at = ProjectPaths.worktreeMarker(baseParts) else { continue }
            return ProtectedPaths.hasProtectedDirectory(components: Array(parts[..<at]))
                || ProtectedPaths.hasProtectedDirectory(components: Array(parts[(at + 2)...]))
        }
        return ProtectedPaths.hasProtectedDirectory(components: parts)
    }

    /// `pattern` without the worktree root it begins with, so the worktree's own `.claude` is not
    /// taken for the pattern's target. Any other root stays, so a protected name in its path (a
    /// project named `demo.env`) still counts. A root spelled with glob syntax is never removed,
    /// because the pattern could then match more than the root.
    func belowRoot(_ pattern: String) -> String {
        var text = pattern
        if text.scalarStarts(with: "~/") { text = home + String(text.unicodeScalars.dropFirst()) }
        for spelling in rootSpellings where !spelling.hasScalar(in: ProtectedPaths.globSyntax)
            && ProjectPaths.worktreeMarker(ProjectPaths.components(of: spelling)) != nil {
            guard text.scalarStarts(with: spelling) else { continue }
            let rest = text.unicodeScalars.dropFirst(spelling.unicodeScalars.count)
            guard rest.isEmpty || rest.first == "/" else { continue }
            var below = ""
            below.unicodeScalars.append(contentsOf: rest.dropFirst())
            return below
        }
        return pattern
    }

    /// True when the root, as written or as resolved, is itself protected. A session started in a
    /// protected folder, or in a link to one, may touch nothing: not a path below the resolved
    /// target, and not a search that names no path.
    ///
    /// Known limit: a protected name inside the project that is a link elsewhere (`.husky ->
    /// tools/hooks`) protects the link, not its target, so `tools/hooks/pre-commit` is an ordinary
    /// project file.
    private var rootIsProtected: Bool {
        rootSpellings.contains { hasProtectedDirectory($0) || inProtectedLocation($0) }
    }

    /// Resolves `raw` against the project and applies the containment and protected-path checks.
    ///
    /// `forWrite` adds one rule: nothing under a `node_modules` folder may be changed. A package's
    /// files run through the `.bin` links on install and on every `npm run`, so an edit of
    /// `node_modules/pkg/bin/x.js` is an edit of a command. Reading the folder is ordinary.
    func check(_ raw: String, forWrite: Bool = false) -> Verdict {
        guard !raw.scalarStarts(with: "~") || raw == "~" || raw.scalarStarts(with: "~/") else { return .outside }
        // A path whose `..` or links cannot be settled is never approved.
        guard let path = normalize(raw, base: lexicalRoot), let resolved = resolve(path) else { return .outside }
        guard isInside(resolved) else { return .outside }
        if rootIsProtected { return .protected }
        for full in [resolved, path] {
            let parts = ProjectPaths.components(of: full)
            let foldedParts = parts.map(ProtectedPaths.fold)
            var below = false
            for base in rootSpellings {
                let baseParts = ProjectPaths.components(of: base)
                guard foldedParts.starts(with: baseParts.map(ProtectedPaths.fold)) else { continue }
                below = true
                if ProtectedPaths.contains(Array(parts.dropFirst(baseParts.count))) { return .protected }
            }
            // A path spelled through a linked ancestor (`/tmp/proj` for `/private/tmp/proj`) matches no
            // root spelling, but the name it ends in is still the one that was asked for.
            if !below, let last = parts.last, ProtectedPaths.contains([last]) { return .protected }
        }
        // The resolved path, set under the root as written: a root that is a link splits a pair
        // (`proj/mise` -> `real`, then `config.toml`) that neither spelling holds whole.
        let rootParts = ProjectPaths.components(of: root)
        let mixed = "/" + (ProjectPaths.components(of: lexicalRoot)
            + ProjectPaths.components(of: resolved).dropFirst(rootParts.count)).joined(separator: "/")
        if [resolved, path].contains(where: inProtectedLocation) { return .protected }
        // The project root can itself sit inside a protected directory (a session started in
        // `.agents/skills/x`), which the checks below the root never see, so the whole path counts.
        if [resolved, path, mixed].contains(where: hasProtectedDirectory) { return .protected }
        if forWrite, [resolved, path, mixed].contains(where: { ProjectPaths.foldedComponents(of: $0).contains("node_modules") }) {
            return .protected
        }
        return .ok(resolved)
    }
}

extension String {
    /// `hasPrefix` compares grapheme clusters, so `/` followed by a combining mark is not the
    /// prefix `/`. A path's syntax is made of scalars.
    func scalarStarts(with prefix: String) -> Bool {
        unicodeScalars.starts(with: prefix.unicodeScalars)
    }

    /// The scalar counterpart of `hasSuffix`: a prepended mark (`\u{600}`) joins the `.` after it
    /// into one Character, so `hasSuffix(".pem")` misses a name the filesystem ends in `.pem`.
    func scalarEnds(with suffix: String) -> Bool {
        unicodeScalars.reversed().starts(with: suffix.unicodeScalars.reversed())
    }

    /// The scalar counterpart of `contains`: true when `needle`'s scalars appear in order here.
    func scalarContains(_ needle: String) -> Bool {
        !scalarOffsets(of: needle).isEmpty
    }

    /// Every scalar offset at which `needle` starts.
    func scalarOffsets(of needle: String) -> [Int] {
        let text = Array(unicodeScalars), part = Array(needle.unicodeScalars)
        guard !part.isEmpty, part.count <= text.count else { return [] }
        return (0...(text.count - part.count)).filter { text[$0..<($0 + part.count)].elementsEqual(part) }
    }

    /// True when any scalar of the text is one of `set`.
    func hasScalar(in set: String) -> Bool {
        unicodeScalars.contains { set.unicodeScalars.contains($0) }
    }

    /// A C path call stops at the first NUL, so a path holding one names only its prefix to the
    /// filesystem while the policy would judge the whole text.
    var containsNUL: Bool {
        unicodeScalars.contains("\u{0}")
    }
}

enum ProtectedPaths {
    private static let directories: Set<String> = [
        ".git", ".claude", ".codex", ".gemini", ".agents", ".ssh", ".aws", ".gnupg", ".github", ".vscode",
        ".idea", ".husky", ".cargo", ".bundle",
        ".githooks", ".lefthook", ".venv", ".yarn", ".mvn", ".mise", ".devcontainer", ".cursor",
        ".circleci", ".buildkite",
        ".lefthook-local", ".git-hooks", ".direnv", ".tox", ".virtualenv", ".env", ".windsurf", ".zed", ".opencode",
        ".kiro", ".cline", ".roo", ".continue", ".gitlab", ".gitea", ".forgejo", ".woodpecker",
        ".clinerules", ".helix", "mise-tasks", ".mise-tasks", ".semaphore", ".amazonq", ".amp", ".junie", ".goose",
        ".nox", ".gradle", ".flox",
    ]
    /// The folders `mentions` has always matched anywhere in a search pattern. The others match at
    /// the start of a name, so `*.room.ts` and `**/*.zed.rs` are not mistaken for `.roo` and `.zed`.
    private static let anywhereDirectories: Set<String> = [
        ".git", ".claude", ".codex", ".gemini", ".agents", ".ssh", ".aws", ".gnupg", ".github", ".vscode",
        ".idea", ".husky", ".cargo", ".bundle",
    ]
    private static let names: Set<String> = [
        ".envrc", ".npmrc", ".netrc", "claude.md", "agents.md", "gemini.md",
        ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile", ".zshrc", ".zshenv",
        ".zprofile", ".zlogin", ".zlogout", ".cshrc", ".tcshrc", ".kshrc", ".inputrc",
        ".mcp.json", ".yarnrc.yml", ".pre-commit-config.yaml", "build.rs", "claude.local.md", ".mise.toml",
        "mise.toml", "mise.local.toml", ".mise.local.toml", ".tool-versions", ".overcommit.yml", ".yarnrc",
        ".pnpmfile.cjs", ".pnp.cjs", ".pnp.loader.mjs", "bunfig.toml", "rust-toolchain", "rust-toolchain.toml",
        "gradle-wrapper.properties", ".devcontainer.json", ".gitlab-ci.yml", "flake.nix", "shell.nix",
        "devenv.nix",
        "agents.override.md", ".cursorrules", ".windsurfrules", ".clinerules", ".roorules", ".roomodes",
        ".aider.conf.yml", "opencode.json", "opencode.jsonc", "sitecustomize.py", "usercustomize.py",
        "gradlew", "gradlew.bat", "mvnw", "mvnw.cmd", "gradle-wrapper.jar", "hk.pkl", "hk.local.pkl", ".hk.pkl",
        ".pnp.js", ".pnp.mjs", "yarn.config.cjs", "jenkinsfile", "azure-pipelines.yml", "bitbucket-pipelines.yml",
        ".travis.yml",
        ".nvim.lua", ".nvimrc", ".exrc", ".vimrc", ".dir-locals.el", ".dir-locals-2.el", ".hk.local.pkl",
        ".bunfig.toml", ".pre-commit-config.yml", "prek.toml", ".gdbinit", ".lldbinit", ".irbrc", ".pryrc", ".rvmrc",
        ".woodpecker.yml", ".woodpecker.yaml", ".azure-pipelines.yml", ".drone.yml", "buildspec.yml",
        "cloudbuild.yaml", "cloudbuild.json", ".cirrus.yml", ".cirrus.star", ".goosehints", "devbox.json",
    ]

    /// Tools that read one config under several extensions: the file name minus its last extension
    /// (the stem) maps to the extensions that count, `""` being the bare name.
    private static let stemConfigs: [String: [String]] = {
        let rc = ["", "js", "cjs", "mjs", "json", "yaml", "yml"]
        var out = [".huskyrc": rc, ".lintstagedrc": rc, "lint-staged.config": ["js", "cjs", "mjs", "ts", "cts", "mts"]]
        for stem in ["lefthook", ".lefthook", "lefthook-local", ".lefthook-local"] {
            out[stem] = ["yml", "yaml", "toml", "json", "jsonc"]
        }
        for stem in [".simple-git-hooks", "simple-git-hooks"] { out[stem] = ["js", "cjs", "mjs", "json"] }
        return out
    }()

    /// True for the first name below home that no remote approval may touch: `Library` and every
    /// dot-folder, since shell, tool and credential setup all lives in hidden entries.
    static func protectsHomeEntry(_ first: String) -> Bool {
        let name = fold(first)
        return name.scalarStarts(with: ".") || name == "library"
    }

    /// Glob syntax in any engine a tool may use, extended globs included.
    static let globSyntax = "*?[]{}()!@+|\\"

    /// A name as the default macOS volume compares it: canonically decomposed and case-folded,
    /// so `.SSH`, `.ſsh` (long s) and `.ssh` are one name. Every protected-name test uses this.
    static func fold(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    /// True when the components of a path hold a protected directory, or two neighbours that are
    /// protected together: `node_modules/.bin`, `.config/mise*`, `.config/lefthook*`, `mise/conf.d`, `mise/tasks`,
    /// `mise/config*.toml`, `venv/bin`, `venv/lib` and `venv/pip.conf`. Pairs are what let a folder
    /// be harmless alone (`.config`, `mise`, `venv`). A name that starts `.env` is protected at any
    /// depth: a folder of that name holds a virtualenv or secrets (`.env/bin`, `.envs/.local`).
    static func hasProtectedDirectory(components parts: [String]) -> Bool {
        let folded = parts.map(fold)
        if folded.contains(where: { directories.contains($0) || isEnvName($0) }) { return true }
        return zip(folded, folded.dropFirst()).contains { first, second in
            switch first {
            case "node_modules": return second == ".bin"
            case ".config": return second.scalarStarts(with: "mise") || second.scalarStarts(with: "lefthook")
            case "mise":
                return second == "conf.d" || second == "tasks"
                    || (second.scalarStarts(with: "config") && second.scalarEnds(with: ".toml"))
            case "venv": return second == "bin" || second == "lib" || second == "pip.conf"
            default: return false
            }
        }
    }

    /// Every name that starts `.env` (`.env.local`, `.envlocal`, `.env1`, `.envs`, `.envrc.d`, and `.env`
    /// followed by a combining mark), except the three ordinary words `.environment`, `.environ` and
    /// `.envoy`. A name is exempt only when it is exactly one of them.
    private static let envLookAlikes: Set<String> = [".environment", ".environ", ".envoy"]

    private static func isEnvName(_ name: String) -> Bool {
        name.scalarStarts(with: ".env") && !envLookAlikes.contains(name)
    }

    /// True for a file name that is a stem config (`stemConfigs`) under an extension its tool reads.
    private static func isStemConfig(_ name: String) -> Bool {
        if stemConfigs[name]?.contains("") == true { return true }
        guard let dot = name.unicodeScalars.lastIndex(of: ".") else { return false }
        let stem = String(name.unicodeScalars[..<dot])
        let ext = String(name.unicodeScalars[name.unicodeScalars.index(after: dot)...])
        return stemConfigs[stem]?.contains(ext) == true
    }

    /// True when a Grep `glob` names a protected directory or file, so a search cannot be aimed at
    /// one by pattern. Search patterns are matched conservatively by substring on purpose, so
    /// `src/x.agents` is refused as a glob although the same path is an eligible edit target.
    static func mentions(_ glob: String) -> Bool {
        readings(of: glob).contains(where: mentionsReading)
    }

    private static func mentionsReading(_ glob: String) -> Bool {
        guard let variants = expandedVariants(glob) else { return true }
        let spelled = anywhereDirectories.union(names).union(stemConfigs.keys).union([
            ".env", ".pem", ".key", ".pth", ".config/mise", "mise/conf", "mise/tasks", "mise/config", "venv/bin",
            "venv/lib", "venv/pip.conf", "lefthook",
        ])
        let atNameStart = directories.subtracting(anywhereDirectories)
        return variants.contains { variant in
            if spelled.contains(where: variant.scalarContains) { return true }
            let scalars = Array(variant.unicodeScalars)
            // A folder name counts only where a name starts, after a separator: `*.room.ts` is not `.roo`.
            if atNameStart.contains(where: { name in
                variant.scalarOffsets(of: name).contains { $0 == 0 || scalars[$0 - 1] == "/" }
            }) { return true }
            // `id_` and `mise.` only where a name can start: the beginning, after a separator, a
            // wildcard or a brace. `Promise.swift` is not a mise config.
            return ["id_", "mise."].contains { prefix in
                variant.scalarOffsets(of: prefix).contains { $0 == 0 || "/*?[{,".unicodeScalars.contains(scalars[$0 - 1]) }
            }
        }
    }

    /// What a wildcard segment is tried against: the hidden names (`.env*`, `.npmrc`, `.netrc`, the
    /// credential and tool folders), the instruction files, and an example of each secret pattern
    /// (`*.pem`, `*.key`, `id_*`). Auto-run names that are not hidden (`sitecustomize.py`,
    /// `gradlew`, `flake.nix`) are refused when a glob spells them, not when a wildcard could reach
    /// them, or `*.py` and `*.js` could never be searched. `.js` and `.py` hidden names stay off
    /// the list for the same reason.
    private static let globExamples: [String] = (Array(directories) + Array(names)).filter { name in
        (name.scalarStarts(with: ".") && ![".js", ".py", ".cjs", ".mjs"].contains(where: name.scalarEnds))
            || name.scalarEnds(with: ".md")
    } + [".env", ".env.local", ".pem", "a.pem", ".key", "a.key", "id_rsa"]

    /// True when a segment made of literals and `*` can end `.pem` or `.key` (what follows its last
    /// `*` and the suffix overlap at their ends: `server.p*m`) or can start `id_` (what precedes its
    /// first `*` is a non-empty start of it: `i*_ed25519`). `*.swift`, `*.ts` and `*promise.ts` cannot.
    /// A segment that ends in `*` (`Relay*`, `src/*`) has no tail to overlap: a search with no glob
    /// reaches a non-hidden `.pem` file anyway.
    private static func wildcardReachesSecret(_ segment: String) -> Bool {
        let scalars = Array(segment.unicodeScalars)
        guard let first = scalars.firstIndex(of: "*"), let last = scalars.lastIndex(of: "*") else { return false }
        var tail = ""
        tail.unicodeScalars.append(contentsOf: scalars[(last + 1)...])
        if !tail.isEmpty, [".pem", ".key"].contains(where: { $0.scalarEnds(with: tail) || tail.scalarEnds(with: $0) }) {
            return true
        }
        var head = ""
        head.unicodeScalars.append(contentsOf: scalars[..<first])
        // Only a head that is `i`, `id` or starts `id_`, and a tail with no extension: `i*.swift` is a
        // source file, `i*_ed25519` is a key.
        return (head == "i" || head == "id" || head.scalarStarts(with: "id_")) && !tail.scalarContains(".")
    }

    /// True when a Grep `glob` or Glob `pattern` could select a protected name without spelling it.
    /// A glob is refused when it
    /// - holds `!` anywhere (`bangRefused`);
    /// - uses `\`, `?`, `[`, `(` or `)`, or does not brace-expand to at most 64 variants;
    /// - has a segment that starts with `.` and holds `*`, `?`, `[` or `{`, since such a segment
    ///   chooses a hidden name by pattern;
    /// - is empty of names (only `**` segments), so it reaches everything;
    /// - has a segment that, as an `fnmatch` pattern with the leading dot not special, matches an
    ///   example name (`globExamples`: `*` matches `.env`, `*.pe*` matches `.pem`), or that can end
    ///   `.pem` or `.key` or start `id_` (`wildcardReachesSecret`). A bare `**` segment only
    ///   recurses and is skipped, so `Sources/**/*.swift` stays eligible; or
    /// - mentions a protected name (`mentions`).
    ///
    /// Two reads stay open: a Grep `type` is not looked at, and a pair split by a plain `*` inside a
    /// segment (`mi*/config.toml`) is not found. Both reach config that holds no secret, and a Grep
    /// with no glob reads the same files.
    static func globRefused(_ raw: String) -> Bool {
        bangRefused(raw) || readings(of: raw).contains(where: refusedReading)
    }

    /// Engines disagree on what a `!` means and where (negation at the start, after a `/` or inside
    /// a brace, a class negation, or a literal name), so a search pattern holding one is never
    /// approved.
    static func bangRefused(_ glob: String) -> Bool {
        glob.hasScalar(in: "!")
    }

    /// A pattern as written and as folded, each with `//` and `/./` collapsed to `/`, which an
    /// engine reads as one separator. Folding can change what a pattern selects (`[^ſ]` lets
    /// `s` through, folded `[^s]` does not), so a test refuses when either reading would. Both are
    /// always kept: `==` on strings treats canonically equivalent spellings as equal, so a precomposed
    /// `.enṽ` would lose the folded reading whose scalars begin `.env`.
    private static func readings(of raw: String) -> [String] {
        [collapsed(raw), collapsed(fold(raw))]
    }

    /// `glob` with empty and `.` names dropped, so `mise//config.toml` and `venv/./bin/x` read as the
    /// paths they are. A leading `/` stays.
    private static func collapsed(_ glob: String) -> String {
        let names = glob.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)) }.filter { $0 != "." }
        return (glob.scalarStarts(with: "/") ? "/" : "") + names.joined(separator: "/")
    }

    private static func refusedReading(_ glob: String) -> Bool {
        if glob.hasScalar(in: unspellable) || hasExtglob(glob) || bracedParenthesis(glob) || mentions(glob) { return true }
        guard let variants = expandedVariants(glob) else { return true }
        if variants.contains(where: hasExtglob) { return true }
        if variants.contains(where: { segments(of: $0).allSatisfy { $0 == "**" } }) { return true }
        if variants.contains(where: reachesNodeModulesBin) { return true }
        for candidate in [glob] + variants {
            for segment in segments(of: candidate) where segment != "**" {
                if segment.scalarStarts(with: "."), segment.hasScalar(in: "*?[{") { return true }
                if globExamples.contains(where: { fnmatch(segment, $0, FNM_CASEFOLD) == 0 }) { return true }
                if wildcardReachesSecret(segment) { return true }
            }
        }
        return false
    }

    /// Characters that let a pattern spell a name without writing it: an escape, a single-character
    /// wildcard and a class. An extended-glob group is `hasExtglob`; the operators and parentheses
    /// alone are ordinary in a name (`NSString+Ext.h`, `@scope`, a route group `(auth)`).
    private static let unspellable = "\\?["

    /// True when a Glob `pattern` holds `!`, names a protected path, spells one with an
    /// `unspellable` character, or aims at hidden names with a wildcard dot segment (`.e*`, `.*`).
    /// A Glob lists file names only, so `**`, `*` and `*.md` pass; `globRefused` is the stricter test
    /// for what reads contents.
    static func globTargetsProtected(_ raw: String) -> Bool {
        bangRefused(raw) || readings(of: raw).contains(where: targetsProtectedReading)
    }

    private static func targetsProtectedReading(_ glob: String) -> Bool {
        if glob.hasScalar(in: unspellable) || hasExtglob(glob) || bracedParenthesis(glob) || mentions(glob) { return true }
        guard let variants = expandedVariants(glob) else { return true }
        if variants.contains(where: hasExtglob) || variants.contains(where: reachesNodeModulesBin) { return true }
        for candidate in [glob] + variants {
            for segment in segments(of: candidate) where segment != "**" {
                if segment.scalarStarts(with: "."), segment.hasScalar(in: "*{") { return true }
            }
        }
        return false
    }

    /// True when a brace-free glob has a segment that could be `node_modules` and, after it with
    /// only `**` segments between, one that could be `.bin`: either may be a wildcard, so
    /// `node_modules/*/tool`, `**/node_module*/.bin/x` and `**/.bin/x` all reach the protected pair.
    /// The exemption covers only a pair where both segments are bare wildcards (`**/*`, `*/*`): it
    /// names nothing in particular, and only a Glob, which lists names, lets it through (a Grep
    /// glob refuses a bare `*` anyway). Spellings such as `**/*/tool` stay eligible for a Glob
    /// as an accepted residual; `**/*.*` is not exempt, since `*.*` matches `.bin`.
    private static func reachesNodeModulesBin(_ variant: String) -> Bool {
        func bare(_ segment: String) -> Bool { segment.unicodeScalars.allSatisfy { $0 == "*" } }
        func could(_ segment: String, be name: String) -> Bool {
            hasExtglob(segment) || fnmatch(segment, name, FNM_CASEFOLD) == 0
        }
        let names = segments(of: variant)
        for (at, modules) in names.enumerated() where could(modules, be: "node_modules") {
            for bin in names[(at + 1)...] {
                if could(bin, be: ".bin"), !(bare(modules) && bare(bin)) { return true }
                if bin != "**" { break }
            }
        }
        return false
    }

    /// An extended-glob group (`@(`, `+(`, `*(`, `?(` or `!(`), which an engine that honours them
    /// reads as a choice of names. fnmatch here reads the `(` literally, so such a segment is treated
    /// as matching anything. A bare `(` (a route group such as `(auth)`) or an `@` not followed by
    /// `(` (`@types`) is a literal name.
    private static func hasExtglob(_ segment: String) -> Bool {
        ["@(", "+(", "*(", "?(", "!("].contains(where: segment.scalarContains)
    }

    /// A glob name that picks names by pattern.
    private static func isWildcard(_ segment: String) -> Bool {
        segment.hasScalar(in: "*?[{") || hasExtglob(segment)
    }

    /// True when a search below a `node_modules` folder (in `places`, as written or resolved) uses a
    /// glob whose first name holds a wildcard, since that name could be `.bin`. A literal first
    /// name (`pkg/index.js`) cannot, so it keeps its verdict. `**` counts as a wildcard. A Grep with
    /// no `glob` is not judged here: it searches contents below the folder, as a Grep of any folder does.
    static func wildcardBelowNodeModules(_ glob: String, searchPaths places: [String]) -> Bool {
        let inside = places.contains { ProjectPaths.components(of: $0).map(fold).contains("node_modules") }
        guard inside else { return false }
        return readings(of: glob).contains { reading in
            guard let variants = expandBraces(reading) else { return true }
            return ([reading] + variants).contains { segments(of: $0).first.map(isWildcard) == true }
        }
    }

    /// For each brace variant that has a wildcard name, the literal directory before it as written
    /// (`link/*/x` gives `link`, `/a/b/**` gives `/a/b`, `*/x` gives an empty one). A variant with no
    /// wildcard names one path and is not listed. Nil when the braces cannot be expanded.
    static func wildcardPrefixes(_ glob: String) -> [String]? {
        var prefixes: [String] = []
        for reading in readings(of: glob) {
            guard let variants = expandBraces(reading) else { return nil }
            for candidate in [reading] + variants {
                let names = ProjectPaths.components(of: candidate)
                guard let wildcard = names.firstIndex(where: isWildcard) else { continue }
                prefixes.append((candidate.scalarStarts(with: "/") ? "/" : "") + names[..<wildcard].joined(separator: "/"))
            }
        }
        return prefixes
    }

    /// The names of a glob. `.` and empty segments select nothing, so `./**` and `**/.` are as
    /// bare as `**`.
    private static func segments(of glob: String) -> [String] {
        ProjectPaths.components(of: glob).filter { $0 != "." }
    }

    /// The brace variants of `glob`, each with `//` and `/./` collapsed: a brace can build a separator
    /// pair (`mise/{.,a}/config.toml`, `mise/{/,a}config.toml`) that the raw text does not hold.
    private static func expandedVariants(_ glob: String) -> [String]? {
        expandBraces(glob).map { $0.map(collapsed) }
    }

    /// True when a `(` follows `{`, `}` or `,`: a brace that supplies the operator in front of a group
    /// (`{@,x}(a|b)`, `@{(a|b),c}`) is an extended-glob group in the engines that expand braces first.
    private static func bracedParenthesis(_ glob: String) -> Bool {
        let scalars = Array(glob.unicodeScalars)
        return scalars.indices.contains { scalars[$0] == "(" && $0 > 0 && "{},".unicodeScalars.contains(scalars[$0 - 1]) }
    }

    /// `a{b,c}d` becomes `abd`, `acd`. Nil when the braces do not balance, nesting passes 8 levels,
    /// a brace holds no comma (`{a}` and the range `{1..3}`, which engines read literally or as a
    /// sequence, not as one alternative), or the result would pass 64 variants: such a glob is
    /// refused, not guessed at. Nil too when the text holds both `{` and `[`: a bracket class can
    /// hold `{`, `,` or `}`, which an engine reads as class members but this expansion would split on.
    static func expandBraces(_ text: String) -> [String]? {
        if text.hasScalar(in: "{"), text.hasScalar(in: "[") { return nil }
        let maxDepth = 8
        let maxVariants = 64
        let glob = Array(text.unicodeScalars)
        var index = 0
        func sequence(insideBraces: Bool, depth: Int) -> [String]? {
            guard depth <= maxDepth else { return nil }
            var out = [""]
            while index < glob.count {
                let c = glob[index]
                if c == "}" { return insideBraces ? out : nil }
                if insideBraces && c == "," { return out }
                index += 1
                guard c == "{" else { out = out.map { $0 + String(c) }; continue }
                var alternatives: [String] = []
                var parts = 0
                while true {
                    guard let part = sequence(insideBraces: true, depth: depth + 1), index < glob.count else { return nil }
                    alternatives += part
                    if alternatives.count > maxVariants { return nil }
                    parts += 1
                    let closer = glob[index]
                    index += 1
                    if closer == "}" { break }
                }
                guard parts > 1, out.count * alternatives.count <= maxVariants else { return nil }
                out = out.flatMap { head in alternatives.map { head + $0 } }
            }
            return insideBraces ? nil : out
        }
        return sequence(insideBraces: false, depth: 0)
    }

    /// `relative` are the path components below the project root.
    static func contains(_ relative: [String]) -> Bool {
        if hasProtectedDirectory(components: relative) { return true }
        guard let last = relative.last else { return false }
        let name = fold(last)
        return names.contains(name) || name.scalarStarts(with: "id_")
            || name.scalarEnds(with: ".pem") || name.scalarEnds(with: ".key") || name.scalarEnds(with: ".pth") || name.scalarEnds(with: ".code-workspace")
            || (name.scalarEnds(with: ".toml") && (name.scalarStarts(with: "mise.") || name.scalarStarts(with: ".mise.")))
            || isStemConfig(name)
    }
}

// MARK: - Text for the phone

private func chip(_ code: UInt32) -> String {
    "‹\(ApprovalDetail.chipLabel(code))›"
}

/// One line by the allowlist and look-alike check of the Mac's card, with an escape written `‹U+XXXX›`. A
/// newline or tab is an escape here, and so is a typed `‹`, so no text passes for a mark. The card's
/// ASCII-only mode is for commands, and the phone takes none.
private func marked(_ line: String) -> String {
    ApprovalDetail.units(line, asciiOnly: false).map { unit in
        switch unit {
        case .text(let text), .label(let text): text
        case .escape(let code): chip(code)
        }
    }.joined()
}

/// `text` with the run of `blanks` at its end written as codes, and what comes before as `written` gives it. A
/// blank that ends a line is drawn as nothing, so the text would read like one without it.
private func codingEnd(_ text: String, _ blanks: Set<Unicode.Scalar>, _ written: (String) -> String) -> String {
    let scalars = Array(text.unicodeScalars)
    var end = scalars.count
    while end > 0, blanks.contains(scalars[end - 1]) { end -= 1 }
    var head = String.UnicodeScalarView()
    head.append(contentsOf: scalars[..<end])
    return written(String(head)) + scalars[end...].map { chip($0.value) }.joined()
}

/// A value that belongs on one line. Its own trailing spaces are codes wherever it stands, since Bellhop's text
/// may follow it on the line.
private func markedToEnd(_ value: String) -> String {
    codingEnd(value, [" "], marked)
}

/// `text` split at every `separator`, over unicode scalars: Swift reads `\r\n` as one Character.
private func pieces(of text: String, at separator: Unicode.Scalar) -> [String] {
    text.unicodeScalars.split(separator: separator, omittingEmptySubsequences: false)
        .map { String(String.UnicodeScalarView($0)) }
}

/// Text for the phone: `raw` is it as the request holds it, which the secret rules read, and `shown` is it
/// as the phone draws it. A value goes in only as `\(line:)`, `\(quoted:)` or `\(json:)`, so that none goes
/// in unmarked.
struct PhoneText: ExpressibleByStringInterpolation {
    /// `own` is Bellhop's; the others are the request's.
    private enum Kind { case own, line, quoted, json }
    private var parts: [(kind: Kind, value: String)] = []
    var raw: String { parts.map(\.value).joined() }
    var isEmpty: Bool { parts.isEmpty }

    init(stringLiteral text: String) {
        if !text.isEmpty { parts = [(.own, text)] }
    }

    init(stringInterpolation: StringInterpolation) { self = stringInterpolation.text }

    static func += (text: inout PhoneText, more: PhoneText) { text.parts += more.parts }

    func shown() -> String {
        func each(_ text: String, at separator: Unicode.Scalar, _ written: (String) -> String) -> String {
            pieces(of: text, at: separator).map(written).joined(separator: String(separator))
        }
        return parts.map { part in
            switch part.kind {
            case .own: part.value
            case .line: markedToEnd(part.value)
            // No line of JSON ends in a blank: a string ends in its quote and an empty line holds nothing.
            case .json: each(part.value, at: "\n", marked)
            // Every line of free text starts `> `, so a line that does not is Bellhop's.
            case .quoted: each(part.value, at: "\n") { line in
                "> " + codingEnd(line, [" ", "\t"]) { each($0, at: "\t", marked) }
            }
            }
        }.joined()
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var text: PhoneText = ""

        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) { text += PhoneText(stringLiteral: literal) }

        mutating func appendInterpolation(_ part: PhoneText) { text += part }

        /// A value that belongs on one line, so a newline or a tab in it is marked too.
        mutating func appendInterpolation(line value: String) { text.parts.append((.line, value)) }

        /// Free text, which must begin a line: each of its lines is quoted, and its tabs stay.
        mutating func appendInterpolation(quoted value: String) { text.parts.append((.quoted, value)) }

        /// JSON over several lines. Its newlines are its layout, as JSON escapes those of its strings.
        mutating func appendInterpolation(json value: String) { text.parts.append((.json, value)) }
    }
}

// MARK: - What the tool wants to touch

struct ToolTarget {
    var text: PhoneText
    /// What the secret rules read besides `text`: the strings `text` writes as JSON, unescaped, because an
    /// escape (`\n`, `\"`) can hide a token or a `password` value from them; and, where the call's field lines
    /// part an edit's header from its text, the two without them, for a rule that matches across the parting.
    var alsoRead: [String] = []

    static func extract(tool: String, category: ApprovalCategory, input: [String: Any],
                        paths: ProjectPaths) -> Result<ToolTarget, IneligibleReason> {
        switch category {
        case .edit: return edit(tool, input, paths)
        case .read: return read(tool, input, paths)
        case .net:
            return .success(ToolTarget(text: "\(line: tool)\n\(json: canonical(input))", alsoRead: [plainText(input)]))
        }
    }

    private static func canonical(_ input: [String: Any]) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Checks one path; on success returns its resolved form.
    private static func resolved(_ raw: String?, _ paths: ProjectPaths, write: Bool = false)
        -> Result<String, IneligibleReason> {
        guard let raw, !raw.isEmpty else { return .failure(.malformed) }
        switch paths.check(raw, forWrite: write) {
        case .ok(let path): return .success(path)
        case .outside: return .failure(.outsideProject)
        case .protected: return .failure(.protectedPath)
        }
    }

    // MARK: every other field

    /// A line, `key: value`, for each field of `input` whose key is not in `shown`, so that none is
    /// left out without saying so. Each line starts with a newline. Nil when a value cannot be
    /// written as JSON.
    private static func otherLines(_ input: [String: Any], shown: Set<String>,
                                   alsoRead: inout [String]) -> PhoneText? {
        var lines: PhoneText = ""
        for key in input.keys.sorted() where !shown.contains(key) {
            guard let value = input[key], let json = oneLineJSON(value),
                  let name = isPlainKey(key) ? key : oneLineJSON(key) else { return nil }
            lines += "\n\(line: name): \(line: json)"
            alsoRead.append("\(key): \(plainText(value))")
        }
        return lines
    }

    /// Any other key is written as a JSON string, so it cannot start a line or pass for another key.
    private static func isPlainKey(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_" || $0 == "-")
        }
    }

    /// `value` as JSON on one line, or nil when it cannot be written as JSON.
    private static func oneLineJSON(_ value: Any) -> String? {
        // `data(withJSONObject:)` raises an exception, which `try?` does not catch, for a value JSON
        // cannot hold. The validity test takes only a container, hence the array.
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(
                  withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// `value` with its strings as they are, for the secret rules.
    private static func plainText(_ value: Any) -> String {
        switch value {
        case let object as [String: Any]:
            object.keys.sorted().map { "\($0): \(plainText(object[$0] ?? ""))" }.joined(separator: "\n")
        case let list as [Any]: list.map(plainText).joined(separator: "\n")
        default: "\(value)"
        }
    }

    // MARK: edit

    private static func edit(_ tool: String, _ input: [String: Any], _ paths: ProjectPaths)
        -> Result<ToolTarget, IneligibleReason> {
        if tool == "apply_patch" { return patch(input, paths) }
        let key = tool == "NotebookEdit" ? "notebook_path" : "file_path"
        let path: String
        switch resolved(input[key] as? String, paths, write: true) {
        case .failure(let reason): return .failure(reason)
        case .success(let p): path = p
        }
        var alsoRead: [String] = []
        guard let body = editBody(tool, input, alsoRead: &alsoRead),
              let others = otherLines(input, shown: body.shown.union([key]), alsoRead: &alsoRead)
        else { return .failure(.malformed) }
        return .success(assembled(header: "\(line: tool) \(line: path)\(body.header)", fields: others,
                                  text: body.text, alsoRead: alsoRead))
    }

    /// The header, the field lines, then the text.
    private static func assembled(header: PhoneText, fields: PhoneText, text: PhoneText,
                                  alsoRead: [String]) -> ToolTarget {
        let whole: PhoneText = "\(header)\(fields)\(text)"
        let unparted: PhoneText = "\(header)\(text)"
        // A rule can match across what field lines part (`-u`, then `user:password`).
        return ToolTarget(text: whole, alsoRead: whole.raw == unparted.raw ? alsoRead : alsoRead + [unparted.raw])
    }

    private struct EditBody {
        /// What the header says after the path.
        var header: PhoneText = ""
        /// Everything below the call's field lines, from its first newline.
        var text: PhoneText
        /// The keys of the input that this accounts for.
        var shown: Set<String>
    }

    private static let notebookModes: Set<String> = ["replace", "insert", "delete"]

    private static func editBody(_ tool: String, _ input: [String: Any], alsoRead: inout [String]) -> EditBody? {
        switch tool {
        case "Write":
            return (input["content"] as? String).map { EditBody(text: "\n\(quoted: $0)", shown: ["content"]) }
        case "Edit":
            return replacement(input).map { EditBody(text: "\n\($0)", shown: replacementKeys) }
        case "MultiEdit":
            guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else { return nil }
            var text: PhoneText = ""
            for edit in edits {
                guard let part = replacement(edit),
                      let others = otherLines(edit, shown: replacementKeys, alsoRead: &alsoRead) else { return nil }
                // Without a line of their own above them, an edit's fields would read as the call's.
                if !others.isEmpty { text += "\n--- edit\(others)" }
                text += "\n\(part)"
            }
            return EditBody(text: text, shown: ["edits"])
        case "NotebookEdit":
            guard let source = input["new_source"] as? String else { return nil }
            let mode = input["edit_mode"] as? String, cell = input["cell_id"] as? String
            // The header writes both with nothing around them, so another word for the mode, or a cell named
            // like the placeholder, could make two requests read alike.
            guard mode.map(notebookModes.contains) ?? true, cell != "?" else { return nil }
            // Only a string is written here; any other value gets a line of its own.
            var shown: Set<String> = ["new_source"]
            if mode != nil { shown.insert("edit_mode") }
            if cell != nil { shown.insert("cell_id") }
            return EditBody(header: "\n\(line: mode ?? "replace") cell \(line: cell ?? "?")",
                            text: "\n\(quoted: source)", shown: shown)
        default:
            return nil
        }
    }

    private static let replacementKeys: Set<String> = ["old_string", "new_string", "replace_all"]

    /// One replacement as the phone shows it. `replace_all` changes what the edit does, so it is
    /// part of the text; a value that is not a true JSON boolean (including integers `0`/`1`) is malformed.
    private static func replacement(_ edit: [String: Any]) -> PhoneText? {
        guard let old = edit["old_string"] as? String, let new = edit["new_string"] as? String else { return nil }
        var all = false
        if let flag = edit["replace_all"] {
            guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            all = number.boolValue
        }
        let every: PhoneText = all ? " (every occurrence)" : ""
        return "--- replace\(every)\n\(quoted: old)\n--- with\n\(quoted: new)"
    }

    private static let patchKeys = ["command", "input", "patch"]
    private static let patchDirectoryKeys = ["workdir", "cwd"]
    private static let patchHeaders = ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "]
    private static let patchMarkers: Set<String> = ["*** Begin Patch", "*** End Patch", "*** End of File"]

    /// Codex `apply_patch`: every `*** Add/Update/Delete File:` and `*** Move to:` target must pass.
    /// Exactly one of `command`, `input` or `patch` must be present; providing more than one is
    /// malformed so no second payload can hide behind the first. Lines split on `\n` alone, over
    /// unicode scalars (Swift reads `\r\n` as one Character, which would hide a header behind a
    /// carriage return), and each is trimmed of whitespace and `\r`. A line that contains `***` and
    /// is not exactly a header or marker is refused, so no header can slip past by being indented,
    /// mis-spaced or run together with other text.
    private static func patch(_ input: [String: Any], _ paths: ProjectPaths) -> Result<ToolTarget, IneligibleReason> {
        let present = Self.patchKeys.compactMap { input[$0] }
        guard present.count == 1, let text = patchText(present[0]) else { return .failure(.malformed) }
        // Targets are resolved against the working directory the patch will run in. It may be named,
        // but only as the session's own directory: any other would need its own project check.
        for key in patchDirectoryKeys {
            guard let value = input[key] else { continue }
            guard let dir = value as? String, !dir.isEmpty else { return .failure(.malformed) }
            guard plainDirectory(dir), let named = paths.normalize(dir, base: paths.root), let real = paths.resolve(named),
                  real == paths.root else { return .failure(.outsideProject) }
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
            switch resolved(target, paths, write: true) {
            case .failure(let reason): return .failure(reason)
            case .success(let p): shown.append(p)
            }
        }
        // The directory keys add no line: each was checked above to be the project folder.
        var alsoRead: [String] = []
        guard let others = otherLines(input, shown: Set(patchKeys + patchDirectoryKeys), alsoRead: &alsoRead)
        else { return .failure(.malformed) }
        // Each path is a value of its own, so one that ends in a space shows it before the comma.
        var header: PhoneText = "apply_patch "
        for (index, path) in shown.enumerated() {
            if index > 0 { header += ", " }
            header += "\(line: path)"
        }
        return .success(assembled(header: header, fields: others, text: "\n\(quoted: text)", alsoRead: alsoRead))
    }

    private static func patchText(_ value: Any) -> String? {
        if let s = value as? String { return s }
        if let parts = value as? [String] { return parts.joined(separator: "\n") }
        return nil
    }

    /// A patch workdir or search path with a `.` or `..` name is refused, as the session folder is:
    /// `..` below a missing name or a file lands where the text does not say.
    private static func plainDirectory(_ dir: String) -> Bool {
        !ProjectPaths.hasDotName(dir)
    }

    /// A Glob pattern or Grep glob with a NUL is malformed (C calls would read only its prefix),
    /// and one with a `!` is refused (`ProtectedPaths.bangRefused`).
    private static func patternRefusal(_ pattern: String) -> IneligibleReason? {
        if pattern.containsNUL { return .malformed }
        return ProtectedPaths.bangRefused(pattern) ? .protectedPath : nil
    }

    // MARK: read

    private static func read(_ tool: String, _ input: [String: Any], _ paths: ProjectPaths)
        -> Result<ToolTarget, IneligibleReason> {
        if tool == "Read" {
            switch resolved(input["file_path"] as? String, paths) {
            case .failure(let reason): return .failure(reason)
            case .success(let p): return readTarget("Read \(line: p)", input, shown: ["file_path"])
            }
        }
        guard let pattern = input["pattern"] as? String, !pattern.isEmpty else { return .failure(.malformed) }
        // A Grep pattern is a regex, not a place, yet it is shown to the phone as one string: a NUL
        // would end it early in a C string, so what is shown is not what runs.
        if tool == "Grep", pattern.containsNUL { return .failure(.malformed) }
        if tool == "Glob", let reason = patternRefusal(pattern) { return .failure(reason) }
        var extras: PhoneText = ""
        var grepGlob: String?
        if tool == "Grep" {
            for key in ["glob", "type"] {
                guard let value = input[key] else { continue }
                guard let text = value as? String, !text.containsNUL else { return .failure(.malformed) }
                if key == "glob" {
                    if let reason = patternRefusal(text) { return .failure(reason) }
                    // A glob can spell a protected name without writing it: see `globRefused`.
                    if ProtectedPaths.globRefused(text) { return .failure(.protectedPath) }
                    grepGlob = text
                }
                extras += "\n\(line: key): \(line: text)"
            }
        }
        // The default search is the project as written, so its protected names count as well as the
        // resolved root's.
        var searchPath = "."
        if let value = input["path"] {
            guard let text = value as? String else { return .failure(.malformed) }
            guard plainDirectory(text) else { return .failure(.outsideProject) }
            searchPath = text
        }
        let base: String
        switch resolved(searchPath, paths) {
        case .failure(let reason): return .failure(reason)
        case .success(let p): base = p
        }
        if let selector = tool == "Glob" ? pattern : grepGlob,
           ProtectedPaths.wildcardBelowNodeModules(selector, searchPaths: [searchPath, base]) {
            return .failure(.protectedPath)
        }
        // Grep patterns are regexes, not places; a Glob pattern and a Grep glob name directories.
        let problem = tool == "Glob" ? globProblem(pattern, in: searchPath, paths)
            : grepGlob.flatMap { grepGlobProblem($0, in: searchPath, paths) }
        if let problem { return .failure(problem) }
        if let selector = tool == "Glob" ? pattern : grepGlob,
           prefixLeadsIntoNodeModules(selector, grep: tool == "Grep", base: base, paths) {
            return .failure(.protectedPath)
        }
        let shown: Set<String> = tool == "Grep" ? ["pattern", "path", "glob", "type"] : ["pattern", "path"]
        return readTarget("\(line: tool) \(line: pattern)\nin \(line: base)\(extras)", input, shown: shown)
    }

    /// A read's text followed by the lines for its other fields.
    private static func readTarget(_ text: PhoneText, _ input: [String: Any], shown: Set<String>)
        -> Result<ToolTarget, IneligibleReason> {
        var alsoRead: [String] = []
        guard let others = otherLines(input, shown: shown, alsoRead: &alsoRead) else { return .failure(.malformed) }
        return .success(ToolTarget(text: "\(text)\(others)", alsoRead: alsoRead))
    }

    /// A glob whose literal directory goes through a `node_modules` below the search path only once
    /// resolved (a link inside the project can point at one) and then picks names by pattern: the
    /// pattern could name `.bin`. A prefix that cannot be settled is refused. A `node_modules` written
    /// in the prefix is left to the pattern rules, unless the prefix resolves to the end of another
    /// `node_modules`. Only the prefix before the first wildcard name is resolved: a link met after
    /// it is not followed, and neither is a wildcard inside the link's own name (`node_modules/link*/.bin/x`),
    /// which relies on the search engines not following links while they match.
    private static func prefixLeadsIntoNodeModules(_ glob: String, grep: Bool, base: String,
                                                   _ paths: ProjectPaths) -> Bool {
        guard let prefixes = ProtectedPaths.wildcardPrefixes(glob) else { return true }
        let above = ProjectPaths.components(of: base).map(ProtectedPaths.fold)
        for prefix in prefixes where !prefix.isEmpty {
            let text = grep ? dropLeading("/", from: prefix) : prefix
            let anchored = !grep && (text.scalarStarts(with: "/") || text.scalarStarts(with: "~"))
            guard let named = paths.normalize(anchored ? text : base + "/" + text, base: paths.root),
                  let real = paths.resolve(named) else { return true }
            // The names as written are judged by the pattern rules; a `node_modules` that only the
            // resolved path has came through a link.
            func below(_ path: String) -> [String] {
                let names = ProjectPaths.components(of: path).map(ProtectedPaths.fold)
                return names.starts(with: above) ? Array(names.dropFirst(above.count)) : names
            }
            if below(real).contains("node_modules"), !below(named).contains("node_modules") { return true }
            // A link inside a `node_modules` can end at another one: the wildcard then sits directly in
            // a `node_modules` folder and could name `.bin`. A prefix that itself ends in the written
            // name is the pair rules' case.
            let ends = { (path: String) in ProjectPaths.components(of: path).last.map(ProtectedPaths.fold) }
            if ends(real) == "node_modules", ends(named) != "node_modules" { return true }
        }
        return false
    }

    /// A Glob lists names and never contents, so a broad pattern is fine; one that aims at a
    /// protected path or leaves the project is not. Each brace alternative is a pattern of its own,
    /// so each one's directory is checked whole, below `base`, the search path as the tool got it.
    private static func globProblem(_ pattern: String, in base: String, _ paths: ProjectPaths) -> IneligibleReason? {
        if ProjectPaths.components(of: pattern).contains("..") { return .outsideProject }
        guard let variants = ProtectedPaths.expandBraces(pattern) else { return .protectedPath }
        for variant in variants {
            if let reason = directoryProblem(variant, in: base, belowBaseOnly: false, paths) { return reason }
        }
        // Each alternative is judged without the worktree root it begins with. The pattern is always
        // judged whole as well, for what only its unexpanded form shows (`.{a,b}` picks hidden names
        // by pattern), so a brace of absolute paths inside a worktree, which spells `.claude`
        // whole, is refused rather than trusted to expand as the engine would.
        let below = variants.map(paths.belowRoot)
        if below.contains(where: ProtectedPaths.globTargetsProtected) { return .protectedPath }
        return ProtectedPaths.globTargetsProtected(paths.belowRoot(pattern)) ? .protectedPath : nil
    }

    /// A Grep `glob` filters what the search finds, so its directories are checked below the search path.
    private static func grepGlobProblem(_ glob: String, in base: String, _ paths: ProjectPaths) -> IneligibleReason? {
        guard let variants = ProtectedPaths.expandBraces(glob) else { return .protectedPath }
        for variant in variants {
            if let reason = directoryProblem(variant, in: base, belowBaseOnly: true, paths) { return reason }
        }
        return nil
    }

    /// The directory one brace alternative names before its first wildcard, through the same check
    /// as any path; a pattern with `!` never gets here (`patternRefusal`). A Glob reads an absolute
    /// or `~/` pattern as written and any other below `base`. A Grep glob (`belowBaseOnly`) only
    /// filters what ripgrep finds below the search path already checked (it walks `path` alone and
    /// follows no symlink unless asked), so this is defence in depth: every directory it names is
    /// checked below `base`, a leading `/` included, and `~` is never expanded.
    private static func directoryProblem(_ variant: String, in base: String, belowBaseOnly: Bool,
                                         _ paths: ProjectPaths) -> IneligibleReason? {
        var text = variant
        if ProjectPaths.components(of: text).contains("..") { return .outsideProject }
        var anchored = false
        if belowBaseOnly {
            text = dropLeading("/", from: text)
        } else if text.scalarStarts(with: "~") {
            // Only `~` and `~/` name the home folder; `~user`, `~*` and the like name other places.
            guard text == "~" || text.scalarStarts(with: "~/") else { return .outsideProject }
            anchored = true
        } else {
            anchored = text.scalarStarts(with: "/")
        }
        guard let literal = literalDirectory(text) else { return nil }
        switch paths.check(anchored ? literal : base + "/" + literal) {
        case .ok: return nil
        case .outside: return .outsideProject
        case .protected: return .protectedPath
        }
    }

    private static func dropLeading(_ scalar: Unicode.Scalar, from text: String) -> String {
        var out = ""
        out.unicodeScalars.append(contentsOf: text.unicodeScalars.drop { $0 == scalar })
        return out
    }

    /// The directory a glob names without any wildcard, or nil when it names none. A glob with no
    /// wildcard names its whole text. Otherwise the last `/` before the first wildcard ends the
    /// directory, so `/work/proj*/x` names `/work`, not the project `/work/proj` that the
    /// wildcard may extend to `/work/proj2`.
    private static func literalDirectory(_ glob: String) -> String? {
        var scalars = Array(glob.unicodeScalars)
        // An extended-glob group (`@(`, `+(`, `!(`) starts at its `(`; a bare `(` is a name.
        let wildcard = scalars.indices.first { at in
            "*?[{".unicodeScalars.contains(scalars[at])
                || (scalars[at] == "(" && at > 0 && "@+!".unicodeScalars.contains(scalars[at - 1]))
        }
        if let wildcard {
            guard let slash = scalars[..<wildcard].lastIndex(of: "/") else { return nil }
            scalars = Array(scalars[...slash])
        }
        while scalars.count > 1, scalars.last == "/" { scalars.removeLast() }
        var dir = ""
        dir.unicodeScalars.append(contentsOf: scalars)
        return dir.isEmpty ? nil : dir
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
    static let externalBucketSize = 4.0
    static let externalBucketRefill: TimeInterval = 60
    static let externalDailyCap = 30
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
    private var externalTokens = RateLimiter.externalBucketSize
    private var externalTokensAt: TimeInterval
    private var externalPublishes: [TimeInterval] = []

    init(clock: RelayClock) {
        self.clock = clock
        let start = clock.uptime
        tokensAt = start
        externalTokensAt = start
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

    /// Admits one external-signal alert under the shared non-approval daily budget (`< 150`),
    /// the external daily cap (`< 30`), and the external burst bucket (`4`, `60 s` refill).
    /// Mutates nothing when dropped.
    func admitExternal() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock.uptime
        let activePublishes = publishes.filter { now - $0 < Self.day }
        guard activePublishes.count < Self.dailyCap - Self.approvalReserve else { return false }
        let activeExternal = externalPublishes.filter { now - $0 < Self.day }
        guard activeExternal.count < Self.externalDailyCap else { return false }
        let refilled = min(Self.externalBucketSize,
                           externalTokens + max(0, now - externalTokensAt) / Self.externalBucketRefill)
        guard refilled >= 1 else { return false }
        publishes = activePublishes + [now]
        externalPublishes = activeExternal + [now]
        externalTokens = refilled - 1
        externalTokensAt = now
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
