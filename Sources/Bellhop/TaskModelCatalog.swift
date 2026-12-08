import Foundation

/// One row of the New Task model list.
struct TaskModelOption: Equatable {
    let id: String?        // nil is Default: no flag is passed
    let name: String       // "Default · Fable", "Opus", "GPT-6.2-Sol", or the ID itself
    let efforts: [String]  // valid values for this model, in order; empty disables Effort
}

/// The three keys Bellhop reads from Claude's settings files, and nothing else.
struct ClaudeModelSettings: Equatable {
    var model: String?
    var available: [String]?   // nil: no allow-list
    var denied: [String] = []

    /// Files larger than this count as absent.
    static let fileLimit = 1_000_000

    /// Merges the files, highest precedence first. `model` and `available` come from the first file
    /// that has them; `denied` is the union. A missing or unreadable file, invalid JSON, a file over
    /// 1 MB, or a key of the wrong type counts as absent.
    static func read(_ files: [URL], open: FileOpener = systemOpen) -> ClaudeModelSettings {
        var result = ClaudeModelSettings()
        for file in files {
            guard let parsed = parse(file, open: open) else { continue }
            if result.model == nil { result.model = parsed.model }
            if result.available == nil { result.available = parsed.available }
            for entry in parsed.denied ?? [] where !result.denied.contains(entry) { result.denied.append(entry) }
        }
        return result
    }

    /// Only these keys are decoded, so an `env` block (which can hold secrets) is never held.
    private struct File: Decodable {
        let model: String?
        let available: [String]?
        let denied: [String]?

        enum Keys: String, CodingKey { case model, availableModels, deniedModels }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            // A key of the wrong type is absent, not an error.
            model = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? nil
            available = (try? c.decodeIfPresent([String].self, forKey: .availableModels)) ?? nil
            denied = (try? c.decodeIfPresent([String].self, forKey: .deniedModels)) ?? nil
        }
    }

    /// `open(2)`, taken as a parameter so a test can see the flags the reader asks for.
    typealias FileOpener = (_ path: String, _ flags: Int32) -> Int32
    static let systemOpen: FileOpener = { Darwin.open($0, $1) }

    /// Opens without blocking and reads only a regular file: a project's `.claude/settings.json` can
    /// be a FIFO (or a link to one), and a blocking open or read would stop the main thread for good.
    private static func readRegularFile(_ url: URL, open: FileOpener) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= fileLimit,
              let data = try? handle.read(upToCount: fileLimit + 1), data.count <= fileLimit else { return nil }
        return data
    }

    private static func parse(_ url: URL, open: FileOpener) -> (model: String?, available: [String]?, denied: [String]?)? {
        guard let data = readRegularFile(url, open: open),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        let model = file.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trim = { (list: [String]?) in
            list?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return (model?.isEmpty == false ? model : nil, trim(file.available), trim(file.denied))
    }
}

enum ClaudeModelCatalog {
    struct Options: Equatable {
        let models: [TaskModelOption]   // Default first, then what policy allows, then the kept custom ID
        let offersCustom: Bool          // false under an allow-list
    }

    static let aliases = ["opus", "sonnet", "haiku", "fable"]

    /// Every value `claude --effort` lists (`claude --help`, 2.1.339).
    static let allEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// `settings.json` choices for the model, `availableModels` and `deniedModels` are documented
    /// at https://docs.claude.com/en/docs/claude-code/model-config (V1 and V2 were not re-checked
    /// against that page for this build; the matching below is the plan's rule).
    static func options(_ settings: ClaudeModelSettings, custom: String?) -> Options {
        var models = [TaskModelOption(id: nil, name: defaultName(settings), efforts: efforts(for: nil, settings: settings))]
        var seen = Set<String>()
        func add(_ id: String) {
            let key = normalize(id)
            guard !seen.contains(key), !isDenied(id, settings), isSafeID(id) else { return }
            seen.insert(key)
            models.append(TaskModelOption(id: id, name: ModelNames.display(id) ?? id,
                                          efforts: efforts(for: id, settings: settings)))
        }
        if let available = settings.available {
            let entries = Set(available.map(normalize))
            for alias in aliases where entries.contains(alias) { add(alias) }
            for entry in available where !aliases.contains(normalize(entry)) { add(entry) }
        } else {
            aliases.forEach(add)
        }
        if let custom, allowsCustom(custom, settings: settings) { add(custom) }
        return Options(models: models, offersCustom: settings.available == nil)
    }

    /// The one effort table. Aliases and unknown IDs get the full list; Opus and Sonnet 4.6 have no
    /// `xhigh`. Default follows the settings model, else the full list.
    static func efforts(for id: String?, settings: ClaudeModelSettings) -> [String] {
        guard let id else {
            guard let model = settings.model else { return allEfforts }
            return efforts(for: model, settings: ClaudeModelSettings())
        }
        let parts = normalize(id).split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 4, parts[0] == "claude", ["opus", "sonnet"].contains(parts[1]),
           parts[2] == "4", parts[3] == "6" {
            return allEfforts.filter { $0 != "xhigh" }
        }
        return allEfforts
    }

    /// Whether a typed or remembered ID may be used: not denied, and under an allow-list only if it
    /// is one of the entries.
    static func allowsCustom(_ id: String, settings: ClaudeModelSettings) -> Bool {
        if isDenied(id, settings) { return false }
        guard let available = settings.available else { return true }
        return available.contains { normalize($0) == normalize(id) }
    }

    /// Highest precedence first: the folder's `.claude/settings.local.json`, its
    /// `.claude/settings.json`, then the user's. The user's file is under `BELLHOP_HOME` when that
    /// is set and not empty, else under `home`; the same rule as the hook installer, which lives in
    /// the hook target and cannot be imported here. `BELLHOP_HOME` is the only key read.
    static func settingsFiles(folder: String?, environment: [String: String], home: URL) -> [URL] {
        let override = environment["BELLHOP_HOME"] ?? ""
        let base = override.isEmpty ? home : URL(fileURLWithPath: override, isDirectory: true)
        let user = base.appendingPathComponent(".claude/settings.json")
        guard let folder, !folder.isEmpty else { return [user] }
        let project = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude", isDirectory: true)
        return [project.appendingPathComponent("settings.local.json"),
                project.appendingPathComponent("settings.json"), user]
    }

    // MARK: - Matching

    private static func defaultName(_ settings: ClaudeModelSettings) -> String {
        guard let name = ModelNames.display(settings.model) else { return "Default" }
        return "Default · " + name
    }

    /// Lower case, `[1m]` dropped.
    private static func normalize(_ entry: String) -> String {
        var s = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix("[1m]") { s.removeLast(4) }
        return s
    }

    /// The alias itself, or the family of a `claude-<family>-…` ID.
    private static func family(_ normalized: String) -> String? {
        if aliases.contains(normalized) { return normalized }
        let parts = normalized.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude", aliases.contains(String(parts[1])) else { return nil }
        return String(parts[1])
    }

    /// Deny wins over allow. Denying any model of a family hides the alias, because Bellhop cannot
    /// know which version the alias resolves to.
    private static func isDenied(_ id: String, _ settings: ClaudeModelSettings) -> Bool {
        let target = normalize(id)
        let targetFamily = family(target)
        let isAlias = aliases.contains(target)
        return settings.denied.contains { entry in
            let denied = normalize(entry)
            if denied == target { return true }
            if let targetFamily, denied == targetFamily { return true }
            return isAlias && family(denied) == target
        }
    }

    /// Entries come from settings files, including a project's, so only the shape `--model` can
    /// safely take is listed (the plan's model-ID rule: 1 to 128 ASCII characters, no leading dash).
    private static func isSafeID(_ id: String) -> Bool {
        guard (1...128).contains(id.utf8.count), let first = id.unicodeScalars.first,
              first.isASCII, first.properties.isAlphabetic || ("0"..."9").contains(first) else { return false }
        return id.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || ".-_:/@[]".unicodeScalars.contains($0))
        }
    }
}

// MARK: - Codex

struct CodexModel: Equatable {
    let id: String
    let name: String
    let efforts: [String]
    /// The account's own default; only ever set on an `account` answer.
    var isDefault = false
}

/// The models of the signed-in account (from `model/list`) or, when that did not answer, the
/// catalog built into the installed Codex, read through `bellhop-hook codex-models`.
/// Everything is reported on the queue the runner delivers on (the main queue in the app).
final class CodexModelCatalog {
    typealias Runner = (_ executable: String, _ args: [String],
                        _ completion: @escaping (Int32, String) -> Void) -> Void
    enum State: Equatable { case idle, loading, loaded, failed }
    /// Which list answered: the account's own, or the built-in fallback.
    enum Source: Equatable { case account, bundled }

    /// Shown with the list when the built-in fallback answered.
    static let bundledNote = "Built-in list. Your account's models didn't load."

    /// A loaded list changes only when the CLI is updated.
    static let freshFor: TimeInterval = 10 * 60
    static let retryAfter: TimeInterval = 60

    private(set) var state: State = .idle
    /// The last good list; kept through a refresh or a failure.
    private(set) var models: [CodexModel] = []
    /// Where `models` came from; nil before the first good answer.
    private(set) var source: Source?
    /// Called after `state` or `models` changes.
    var onChange: (() -> Void)?

    private let binary: String
    private let runner: Runner
    private let now: () -> Date
    /// Bumped by every run, so a slow older reply cannot replace a newer one.
    private var generation = 0
    /// When the current `loaded` or `failed` state was reached.
    private var settledAt: Date?

    init(binary: String, runner: @escaping Runner, now: @escaping () -> Date = Date.init) {
        self.binary = binary
        self.runner = runner
        self.now = now
    }

    /// Runs `<binary> codex-models` unless a run is in flight (and not forced) or the cache is fresh.
    func refresh(force: Bool = false) {
        if !force {
            if state == .loading { return }
            if let settledAt {
                let age = now().timeIntervalSince(settledAt)
                if state == .loaded, age >= 0, age < Self.freshFor { return }
                if state == .failed, age >= 0, age < Self.retryAfter { return }
            }
        }
        generation += 1
        let mine = generation
        state = .loading
        onChange?()
        runner(binary, ["codex-models"]) { [weak self] code, output in
            self?.finish(code: code, output: output, generation: mine)
        }
    }

    private func finish(code: Int32, output: String, generation mine: Int) {
        guard mine == generation else { return }
        settledAt = now()
        if code == 0, let decoded = Self.decodeAnswer(output) {
            models = decoded.models
            source = decoded.source
            state = .loaded
        } else {
            state = .failed
        }
        onChange?()
    }

    /// The account's default model. Only an `account` answer names one: the built-in catalog does
    /// not say which model the user's configuration selects, so Default stays whatever the CLI resolves.
    var defaultModel: CodexModel? {
        source == .account ? models.first(where: \.isDefault) : nil
    }

    /// "Default · GPT-6.2-Sol" when the account names a default, else "Default".
    var defaultName: String { defaultModel.map { "Default · " + $0.name } ?? "Default" }

    /// The efforts Default can take: the default model's, or none (Effort is disabled, no `-c`).
    var defaultEfforts: [String] { defaultModel?.efforts ?? [] }

    /// The status line for a list that is showing the fallback; nil otherwise.
    var statusNote: String? { state != .loading && source == .bundled ? Self.bundledNote : nil }

    private struct Contract: Decodable {
        struct Entry: Decodable {
            let id: String
            let name: String
            let efforts: [String]
            let isDefault: Bool

            enum Keys: String, CodingKey { case id, name, efforts, isDefault, `default` }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                id = try c.decode(String.self, forKey: .id)
                name = try c.decode(String.self, forKey: .name)
                efforts = try c.decodeIfPresent([String].self, forKey: .efforts) ?? []
                let flag = try c.decodeIfPresent(Bool.self, forKey: .isDefault)
                    ?? c.decodeIfPresent(Bool.self, forKey: .default)
                isDefault = flag ?? false
            }
        }
        let v: Int
        let source: String?
        let models: [Entry]
    }

    /// `{"v": 1, "source": "account" | "bundled", "models": [{"id", "name", "efforts", "isDefault"?}]}`.
    /// Nil when it is not version 1 or does not parse. A missing or unknown source counts as
    /// `bundled`, and `isDefault` is honoured only for `account`; the first flagged entry wins.
    static func decodeAnswer(_ output: String) -> (source: Source, models: [CodexModel])? {
        guard let contract = try? JSONDecoder().decode(Contract.self, from: Data(output.utf8)),
              contract.v == 1 else { return nil }
        let source: Source = contract.source == "account" ? .account : .bundled
        var taken = false
        let models = contract.models.map { entry -> CodexModel in
            let isDefault = source == .account && entry.isDefault && !taken
            taken = taken || isDefault
            return CodexModel(id: entry.id, name: entry.name, efforts: entry.efforts, isDefault: isDefault)
        }
        return (source, models)
    }

    static func decode(_ output: String) -> [CodexModel]? { decodeAnswer(output)?.models }
}
