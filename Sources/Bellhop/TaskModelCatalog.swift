import BellhopSupport
import Foundation

/// One row of the New Task model list.
struct TaskModelOption: Equatable {
    let id: String?        // nil is Default: no flag is passed
    let name: String       // "Default · Fable", "Opus", "GPT-6.2-Sol", or the ID itself
    let efforts: [String]  // valid values for this model, in order; empty disables Effort

    static func defaultName(_ value: String?) -> String { value.map { "Default · " + $0 } ?? "Agent default" }
}

/// The model, model policy and effort that the New Task form reads from Claude's settings.
struct ClaudeModelSettings: Equatable {
    var model: String?
    var available: [String]?   // nil: no allow-list
    var denied: [String] = []
    var effortLayers: [EffortLayer] = []

    struct EffortLayer: Equatable {
        var general: String?
        var byModel: [String: String] = [:]
        var environment: String?
        var cap: String?
    }

    /// Files larger than this count as absent.
    static let fileLimit = 1_000_000

    /// Merges the files, highest precedence first. `model` and `available` come from the first file
    /// that has them; `denied` is the union. A missing or unreadable file, invalid JSON, a file over
    /// 1 MB, or a key of the wrong type counts as absent.
    static func read(_ files: [URL], open: FileOpener = systemOpen) -> ClaudeModelSettings {
        var result = ClaudeModelSettings()
        var environmentModel: String?
        for file in files {
            guard let parsed = parse(file, open: open) else { continue }
            if result.model == nil { result.model = parsed.model }
            if environmentModel == nil { environmentModel = parsed.environmentModel }
            if result.available == nil { result.available = parsed.available }
            for entry in parsed.denied ?? [] where !result.denied.contains(entry) { result.denied.append(entry) }
            if parsed.effort != EffortLayer() { result.effortLayers.append(parsed.effort) }
        }
        result.model = environmentModel ?? result.model
        return result
    }

    /// Only the catalog's model and effort environment overrides are decoded.
    private struct File: Decodable {
        let model: String?
        let environmentModel: String?
        let available: [String]?
        let denied: [String]?
        let effort: EffortLayer

        private struct Model: Decodable {
            var effortLevel: String?
        }

        private enum EnvironmentKey: String, CodingKey {
            case model = "ANTHROPIC_MODEL"
            case effort = "CLAUDE_CODE_EFFORT_LEVEL"
        }

        enum Keys: String, CodingKey {
            case model, availableModels, deniedModels, effortLevel, modelSettings, env, maxEffortLevel
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            // A key of the wrong type is absent, not an error.
            model = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? nil
            available = (try? c.decodeIfPresent([String].self, forKey: .availableModels)) ?? nil
            denied = (try? c.decodeIfPresent([String].self, forKey: .deniedModels)) ?? nil
            let models = (try? c.nestedContainer(keyedBy: ModelKey.self, forKey: .modelSettings))
            var byModel: [String: String] = [:]
            for key in models?.allKeys ?? [] where TaskLaunch.isModelID(key.stringValue) {
                if let entry = try? models?.decode(Model.self, forKey: key),
                   let value = Self.savedEffort(entry.effortLevel) {
                    byModel[key.stringValue] = value
                }
            }
            let env = try? c.nestedContainer(keyedBy: EnvironmentKey.self, forKey: .env)
            environmentModel = try? env?.decode(String.self, forKey: .model)
            let environmentEffort = try? env?.decode(String.self, forKey: .effort)
            effort = EffortLayer(general: Self.savedEffort(try? c.decode(String.self, forKey: .effortLevel)),
                                 byModel: byModel, environment: Self.safeEffort(environmentEffort, allowUnset: true),
                                 cap: Self.safeEffort(try? c.decode(String.self, forKey: .maxEffortLevel)))
        }

        private struct ModelKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        private static func savedEffort(_ value: String?) -> String? {
            guard let value = safeEffort(value), value != "max" else { return nil }
            return value
        }

        private static func safeEffort(_ value: String?, allowUnset: Bool = false) -> String? {
            guard let value else { return nil }
            return TaskLaunch.isEffort(value, for: .claude) || (allowUnset && ["auto", "unset"].contains(value)) ? value : nil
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

    private static func parse(_ url: URL, open: FileOpener)
        -> (model: String?, environmentModel: String?, available: [String]?, denied: [String]?, effort: EffortLayer)? {
        guard let data = readRegularFile(url, open: open),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        let model = file.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let environmentValue = file.environmentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let environmentModel = environmentValue.flatMap { TaskLaunch.isModelID($0) ? $0 : nil }
        let trim = { (list: [String]?) in
            list?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return (model?.isEmpty == false ? model : nil, environmentModel, trim(file.available), trim(file.denied), file.effort)
    }
}

enum ClaudeModelCatalog {
    struct Options: Equatable {
        let models: [TaskModelOption]   // Default first, then what policy allows, then the kept custom ID
        let offersCustom: Bool          // false under an allow-list
    }

    /// Every value `claude --effort` lists (`claude --help`, 2.1.339).
    static let allEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// `settings.json` choices for the model, `availableModels` and `deniedModels` are documented
    /// at https://docs.claude.com/en/docs/claude-code/model-config (the value shapes of the two
    /// lists and the per-alias effort table were not re-checked against that page for this build;
    /// the matching below is Bellhop's own rule).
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
            for alias in ClaudeModelAliases.aliases where entries.contains(alias) { add(alias) }
            for entry in available where !ClaudeModelAliases.aliases.contains(normalize(entry)) { add(entry) }
        } else {
            ClaudeModelAliases.aliases.forEach(add)
        }
        if let custom, allowsCustom(custom, settings: settings) { add(custom) }
        return Options(models: models, offersCustom: settings.available == nil)
    }

    static func efforts(for id: String?, settings: ClaudeModelSettings) -> [String] {
        let supported = supportedEfforts(for: id ?? settings.model)
        let cap = settings.effortLayers.compactMap { layer in
            layer.cap.flatMap { allEfforts.firstIndex(of: $0) }
        }.min()
        guard let cap else { return supported }
        return allEfforts.prefix(through: cap).filter { supported.contains($0) }
    }

    /// Aliases and unknown IDs get the full list; Opus and Sonnet 4.6 have no `xhigh`.
    private static func supportedEfforts(for id: String?) -> [String] {
        guard let id else { return allEfforts }
        let parts = normalize(id).split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 4, parts[0] == "claude", ["opus", "sonnet"].contains(parts[1]),
           parts[2] == "4", parts[3] == "6" {
            return allEfforts.filter { $0 != "xhigh" }
        }
        return allEfforts
    }

    /// Within a file, the model's level beats the general level. Across files, folder precedence wins.
    static func inheritedEffort(for id: String?, settings: ClaudeModelSettings) -> String? {
        let model = id ?? settings.model
        let configured = settings.effortLayers.lazy.compactMap(\.environment).first
            ?? settings.effortLayers.lazy.compactMap { layer in
                model.flatMap { modelEffort($0, in: layer) } ?? layer.general
            }.first
        guard let configured, supportedEfforts(for: model).contains(configured) else { return nil }
        let allowed = efforts(for: id, settings: settings)
        return allowed.contains(configured) ? configured : allowed.last
    }

    private static func modelEffort(_ id: String, in layer: ClaudeModelSettings.EffortLayer) -> String? {
        let model = normalize(id)
        if let exact = layer.byModel[id] ?? layer.byModel[model] { return exact }
        // A dated Claude snapshot shares the setting for that model version. Aliases can change versions.
        guard ClaudeModelAliases.family(of: model) != nil, let suffix = model.split(separator: "-").last,
              suffix.count == 8, suffix.allSatisfy(\.isNumber) else { return nil }
        return layer.byModel[String(model.dropLast(suffix.count + 1))]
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
        let id = settings.model.flatMap { $0 != "default" && TaskLaunch.isModelID($0) ? $0 : nil }
        return TaskModelOption.defaultName(ModelNames.display(id))
    }

    /// Lower case, `[1m]` dropped.
    private static func normalize(_ entry: String) -> String {
        var s = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix("[1m]") { s.removeLast(4) }
        return s
    }

    /// Deny wins over allow. Denying any model of a family hides the alias, because Bellhop cannot
    /// know which version the alias resolves to.
    private static func isDenied(_ id: String, _ settings: ClaudeModelSettings) -> Bool {
        let target = normalize(id)
        let targetFamily = ClaudeModelAliases.family(of: target)
        let isAlias = ClaudeModelAliases.aliases.contains(target)
        return settings.denied.contains { entry in
            let denied = normalize(entry)
            if denied == target { return true }
            if let targetFamily, denied == targetFamily { return true }
            return isAlias && ClaudeModelAliases.family(of: denied) == target
        }
    }

    /// Entries come from settings files, including a project's, so only the shape `--model` can
    /// safely take is listed (1 to 128 ASCII characters, no leading dash).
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

    var launchable: Bool {
        TaskLaunch.isModelID(id) && efforts.allSatisfy { TaskLaunch.isEffort($0, for: .codex) }
    }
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
