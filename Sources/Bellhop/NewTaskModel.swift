import BellhopSupport
import Foundation
import Observation

enum NewTaskAction: Hashable {
    case open, back, selectHarness(TaskHarness), chooseFolder, recentFolder(Int), launch
    case modelList, effortList, pickModel(Int), pickEffort(Int), commitCustom, retryModels
}

/// The list that is open in place of the folder rows.
enum NewTaskList: Equatable { case model, effort }

/// The two text fields of the form; each reports its own focus.
enum NewTaskField: Equatable { case prompt, custom }

/// What the form reads from outside the app. Inert by default, so a form built in a test or a snapshot
/// reads no settings file, runs no subcommand and writes no memory; `App.swift` installs the live ones.
struct NewTaskSources {
    /// Claude's three model keys for the chosen folder (nil: no folder).
    var claudeSettings: (String?) -> ClaudeModelSettings = { _ in ClaudeModelSettings() }
    var codex: CodexModelCatalog?
    var memory: TaskChoiceMemory?
}

/// How the open list is laid out: up to three columns of six lines, a status line taking the sixth.
struct NewTaskListLayout: Equatable {
    struct Row: Equatable {
        enum Kind: Equatable { case model(String?), custom, effort(String?) }
        let kind: Kind
        let name: String
        let selected: Bool
    }

    struct Status: Equatable {
        let text: String
        var retry = false
    }

    static let lines = 6
    static let maxColumns = 3

    let rows: [Row]
    let status: Status?
    let rowsPerColumn: Int
    var columns: Int { rows.isEmpty ? 0 : (rows.count + rowsPerColumn - 1) / rowsPerColumn }

    /// `base` is a status the list needs anyway (loading, failed, the built-in note). A list too long
    /// for three columns shows what fits and says so, keeping Custom… reachable.
    static func make(_ all: [Row], base: Status? = nil) -> NewTaskListLayout {
        var status = base
        var capacity = (base == nil ? lines : lines - 1) * maxColumns
        var shown = all
        if all.count > capacity {
            capacity = (lines - 1) * maxColumns
            let hasCustom = all.last?.kind == .custom
            shown = hasCustom ? Array(all.prefix(capacity - 1)) + [all[all.count - 1]] : Array(all.prefix(capacity))
            let text = "Showing \(shown.count) of \(all.count)." + (hasCustom ? " Use Custom… for the rest." : "")
            status = Status(text: text)
        }
        return NewTaskListLayout(rows: shown, status: status, rowsPerColumn: status == nil ? lines : lines - 1)
    }

    /// Row `index` of column `column`, filling column by column.
    func column(_ column: Int) -> [(index: Int, row: Row)] {
        let start = column * rowsPerColumn
        guard start < rows.count else { return [] }
        return (start..<min(start + rowsPerColumn, rows.count)).map { ($0, rows[$0]) }
    }
}

@Observable
final class NewTaskModel {
    static let invalidCustomMessage = "Enter a model ID: no spaces, no leading dash."
    static let deniedCustomMessage = "That model is turned off in your Claude settings."
    static let choiceRefusedMessage = "That model or effort can't be used. Choose another."
    static let failedModelsText = "Couldn't load Codex's model list."
    static let loadingModelsText = "Loading models…"
    static let customName = "Custom…"

    private(set) var harness: TaskHarness = .claude
    private(set) var folder: String?
    private(set) var recent: [String] = []
    private(set) var message: String?
    private var launchAttempt: UUID?
    private(set) var choosing = false
    private(set) var focusedField: NewTaskField?
    var prompt = ""
    @ObservationIgnored var holdsChanged: () -> Void = {}

    // The model and effort. Each harness keeps its own while the app runs (R5). Internal so a test can
    // plant a value the form's own paths would refuse.
    var choices: [TaskHarness: TaskChoice] = [:]
    private(set) var openList: NewTaskList?
    private(set) var customEditing = false
    var customDraft = ""
    private(set) var claudeSettings = ClaudeModelSettings()
    /// Bumped when the Codex catalog changes, so a view reading the lists redraws.
    private(set) var codexRevision = 0
    @ObservationIgnored private var sources = NewTaskSources()

    var launching: Bool { launchAttempt != nil }
    var textFocused: Bool { focusedField != nil }
    var holdsOpen: Bool { launching || choosing || textFocused }

    // MARK: Sources

    /// Installs the live sources and loads what was remembered, dropping anything the launch rules refuse.
    func use(_ sources: NewTaskSources) {
        self.sources = sources
        sources.codex?.onChange = { [weak self] in self?.codexRevision += 1 }
        for (harness, stored) in sources.memory?.load() ?? [:] {
            let model = stored.model.flatMap { TaskLaunch.isModelID($0) ? $0 : nil }
            let effort = stored.effort.flatMap { TaskLaunch.isEffort($0, for: harness) ? $0 : nil }
            choices[harness] = TaskChoice(model: model, effort: effort)
        }
        claudeSettings = sources.claudeSettings(folder)
        refreshCodexIfShown()
    }

    func opened(sessions: [AgentSession], history: [HistoryEntry]) {
        recent = Self.recentFolders(sessions: sessions, history: history)
        if folder == nil { folder = recent.first }
        closeTransients()
        claudeSettings = sources.claudeSettings(folder)
        refreshCodexIfShown()
    }

    private func refreshCodexIfShown() {
        if harness == .codex { sources.codex?.refresh() }
    }

    static func recentFolders(sessions: [AgentSession], history: [HistoryEntry]) -> [String] {
        let live = sessions.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }.map(\.cwd)
        let past = history.sorted { ($0.lastActive, $0.id) > ($1.lastActive, $1.id) }.map(\.cwd)
        var seen: Set<String> = []
        var paths: [String] = []
        for path in live + past where TaskLaunch.existingDirectory(path) {
            let key = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(key).inserted { paths.append(path) }
            if paths.count == 5 { break }
        }
        return paths
    }

    func select(_ harness: TaskHarness) {
        closeTransients()
        self.harness = harness
        message = nil
        refreshCodexIfShown()
    }

    func selectRecent(_ index: Int) {
        guard recent.indices.contains(index) else { return }
        setFolder(recent[index])
    }

    private func setFolder(_ path: String) {
        folder = path
        message = nil
        claudeSettings = sources.claudeSettings(path)
    }

    func beginChoosing() -> Bool {
        guard !choosing, !launching else { return false }
        choosing = true
        holdsChanged()
        return true
    }

    func finishChoosing(_ url: URL?) {
        choosing = false
        holdsChanged()
        guard let url else { return }
        setFolder(url.path)
    }

    /// A field gained or lost focus. A blur reported by one field cannot release the hold of the
    /// other that gained it in the meantime; `field` nil (the island closing) releases whichever has it.
    func focus(_ focused: Bool, in field: NewTaskField? = nil) {
        let before = textFocused
        if focused {
            focusedField = field ?? .prompt
        } else if field == nil || field == focusedField {
            focusedField = nil
        }
        if textFocused != before { holdsChanged() }
    }

    // MARK: Current choice

    /// What would launch: the stored choice, less anything the lists no longer offer (a model that
    /// policy now hides falls back to Default (R2); an effort the model lacks falls back to Default).
    func effective(_ harness: TaskHarness) -> TaskChoice {
        let stored = choices[harness] ?? TaskChoice()
        let available = options(for: harness, stored: stored).models
        let option = available.first { $0.id == stored.model } ?? available[0]
        let effort = stored.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
        return TaskChoice(model: option.id, effort: effort)
    }

    var choice: TaskChoice { effective(harness) }

    private func options(for harness: TaskHarness, stored: TaskChoice)
        -> (models: [TaskModelOption], offersCustom: Bool) {
        switch harness {
        case .claude:
            let options = ClaudeModelCatalog.options(claudeSettings, custom: stored.model)
            return (options.models, options.offersCustom)
        case .codex:
            _ = codexRevision
            return (codexOptions(stored: stored), true)
        }
    }

    /// Default, the catalog's models whose ID and efforts pass the launch rules, then a remembered or
    /// typed ID the catalog lacks (R3, R4): the CLI is the judge of it.
    private func codexOptions(stored: TaskChoice) -> [TaskModelOption] {
        let catalog = sources.codex
        let valid = { (efforts: [String]) in efforts.allSatisfy { TaskLaunch.isEffort($0, for: .codex) } }
        var options = [TaskModelOption(id: nil, name: catalog?.defaultName ?? "Default",
                                       efforts: (catalog?.defaultEfforts ?? []).filter { TaskLaunch.isEffort($0, for: .codex) })]
        for model in catalog?.models ?? [] where TaskLaunch.isModelID(model.id) && valid(model.efforts)
            && !options.contains(where: { $0.id == model.id }) {
            options.append(TaskModelOption(id: model.id, name: model.name, efforts: model.efforts))
        }
        if let kept = stored.model, !options.contains(where: { $0.id == kept }) {
            options.append(TaskModelOption(id: kept, name: kept, efforts: stored.effort.map { [$0] } ?? []))
        }
        return options
    }

    var modelOptions: [TaskModelOption] { options(for: harness, stored: choices[harness] ?? TaskChoice()).models }

    var modelTitle: String {
        let current = choice
        return modelOptions.first { $0.id == current.model }?.name ?? "Default"
    }

    /// The efforts the current model lists; none disables the Effort button.
    var effortValues: [String] {
        let current = choice
        return modelOptions.first { $0.id == current.model }?.efforts ?? []
    }

    var effortTitle: String { Self.effortName(choice.effort) }
    var effortEnabled: Bool { !effortValues.isEmpty }

    static func effortName(_ value: String?) -> String {
        switch value {
        case nil: "Default"
        case "xhigh": "Extra high"
        case let other?: other.prefix(1).uppercased() + other.dropFirst()
        }
    }

    // MARK: Lists

    func toggleList(_ list: NewTaskList) {
        let wasCustom = customEditing
        if wasCustom { cancelCustom() }
        if list == .effort, !effortEnabled { return }
        openList = openList == list ? nil : list
        message = nil
    }

    /// The open list's rows, or nil with no list open.
    var listLayout: NewTaskListLayout? {
        guard let openList else { return nil }
        let current = choice
        switch openList {
        case .model:
            let all = modelRows(current)
            return NewTaskListLayout.make(all, base: modelStatus)
        case .effort:
            let rows = ([nil] + effortValues.map { Optional($0) }).map { value in
                NewTaskListLayout.Row(kind: .effort(value), name: Self.effortName(value), selected: current.effort == value)
            }
            return NewTaskListLayout.make(rows)
        }
    }

    private func modelRows(_ current: TaskChoice) -> [NewTaskListLayout.Row] {
        let stored = choices[harness] ?? TaskChoice()
        let available = options(for: harness, stored: stored)
        var rows = available.models.map {
            NewTaskListLayout.Row(kind: .model($0.id), name: $0.name, selected: $0.id == current.model)
        }
        if available.offersCustom { rows.append(.init(kind: .custom, name: Self.customName, selected: false)) }
        return rows
    }

    /// The loading, failed or built-in-list line of the Codex model list.
    private var modelStatus: NewTaskListLayout.Status? {
        guard harness == .codex, let catalog = sources.codex else { return nil }
        _ = codexRevision
        switch catalog.state {
        case .loading where catalog.models.isEmpty: return .init(text: Self.loadingModelsText)
        case .failed: return .init(text: Self.failedModelsText, retry: true)
        default: return catalog.statusNote.map { .init(text: $0) }
        }
    }

    /// The click targets of the open list, in list order, for the arrow keys.
    var listTargets: [IslandTarget] {
        guard let openList, let layout = listLayout else { return [] }
        let build = { (index: Int) -> IslandTarget in .newTask(openList == .model ? .pickModel(index) : .pickEffort(index)) }
        return (0..<layout.rows.count).map(build)
    }

    func pickModel(_ index: Int) {
        guard openList == .model, let layout = listLayout, layout.rows.indices.contains(index) else { return }
        switch layout.rows[index].kind {
        case .model(let id): setModel(id)
        case .custom: beginCustom()
        case .effort: return
        }
        openList = nil
    }

    func pickEffort(_ index: Int) {
        guard openList == .effort, let layout = listLayout, layout.rows.indices.contains(index),
              case .effort(let value) = layout.rows[index].kind else { return }
        choices[harness] = TaskChoice(model: choice.model, effort: value)
        openList = nil
        message = nil
    }

    /// R1: the effort stays when the new model lists it, otherwise it returns to Default.
    private func setModel(_ id: String?) {
        let efforts = options(for: harness, stored: TaskChoice(model: id)).models.first { $0.id == id }?.efforts ?? []
        choices[harness] = TaskChoice(model: id, effort: choice.effort.flatMap { efforts.contains($0) ? $0 : nil })
        message = nil
    }

    func retryModels() { sources.codex?.refresh(force: true) }

    // MARK: Custom model ID

    private func beginCustom() {
        customDraft = ""
        customEditing = true
        message = nil
    }

    /// Return in the field: keeps a valid ID, or says why not and leaves the field open.
    func commitCustom() {
        guard customEditing else { return }
        let text = customDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TaskLaunch.isModelID(text) else {
            message = Self.invalidCustomMessage
            return
        }
        if harness == .claude, !ClaudeModelCatalog.allowsCustom(text, settings: claudeSettings) {
            message = Self.deniedCustomMessage
            return
        }
        setModel(text)
        endCustom()
    }

    /// Esc: the previous choice stays.
    func cancelCustom() {
        guard customEditing else { return }
        endCustom()
    }

    private func endCustom() {
        customEditing = false
        customDraft = ""
        message = nil
        focus(false, in: .custom)
    }

    /// Esc: closes a custom field, else an open list. False when there was nothing to close, so the panel closes.
    func dismissTransient() -> Bool {
        if customEditing {
            cancelCustom()
            return true
        }
        guard openList != nil else { return false }
        openList = nil
        return true
    }

    func closeTransients() {
        cancelCustom()
        openList = nil
    }

    // MARK: Launch

    func launch(using start: (TaskLaunch, @escaping (String?) -> Void) -> Void, didLaunch: @escaping () -> Void) {
        guard !launching, !choosing else { return }
        if customEditing {
            commitCustom()
            guard !customEditing else { return }
        }
        guard let folder else {
            message = "Choose a folder to start the task in."
            return
        }
        let picked = choice
        let spec = TaskLaunch(harness: harness, cwd: folder, prompt: prompt, model: picked.model, effort: picked.effort)
        do {
            try spec.validate()
        } catch TaskLaunch.Failure.folder {
            message = "The selected folder is unavailable. Choose another folder."
            return
        } catch TaskLaunch.Failure.choice {
            message = Self.choiceRefusedMessage
            return
        } catch {
            message = prompt.hasPrefix("-") ? "Start the prompt with a word instead of a dash."
                : "Use a prompt up to \(TaskLaunch.promptLimit.formatted()) characters."
            return
        }
        let attempt = UUID()
        launchAttempt = attempt
        holdsChanged()
        message = nil
        start(spec) { [weak self] error in
            guard let self, self.launchAttempt == attempt else { return }
            self.launchAttempt = nil
            self.holdsChanged()
            self.message = error
            guard error == nil else { return }
            // The choice that launched is remembered even when the draft was edited meanwhile.
            self.sources.memory?.save(TaskChoice(model: spec.model, effort: spec.effort), for: spec.harness)
            if self.prompt == spec.prompt, self.harness == spec.harness, self.folder == spec.cwd {
                self.prompt = ""
                didLaunch()
            }
        }
    }
}

/// Fixtures for snapshot rendering: no directory lookups, no settings file, no subcommand.
enum NewTaskDemo: CaseIterable {
    case codexDefault, claudeDefault, modelList, modelPolicy, effortList, custom, customLong, invalid
    case codexAccount, codexList, codexListFull, codexBundled, codexLoading, codexFailed, exited

    var fileName: String {
        switch self {
        case .codexDefault: "13-new-task"
        case .claudeDefault: "13-new-task-model-claude"
        case .modelList: "13-new-task-model-list"
        case .modelPolicy: "13-new-task-model-policy"
        case .effortList: "13-new-task-effort-list"
        case .custom: "13-new-task-model-custom"
        case .customLong: "13-new-task-model-custom-long"
        case .invalid: "13-new-task-model-invalid"
        case .codexAccount: "13-new-task-codex-account"
        case .codexList: "13-new-task-codex-list"
        case .codexListFull: "13-new-task-codex-list-full"
        case .codexBundled: "13-new-task-codex-bundled"
        case .codexLoading: "13-new-task-codex-loading"
        case .codexFailed: "13-new-task-codex-failed"
        case .exited: "13-new-task-exited"
        }
    }

    /// The row the pointer is on, for the shots that show a hover.
    var hover: IslandTarget? { self == .modelList ? .newTask(.pickModel(2)) : nil }
}

extension NewTaskModel {
    /// A fixture for snapshot rendering with no directory lookups.
    static func demo(_ state: NewTaskDemo = .codexDefault) -> NewTaskModel {
        let model = NewTaskModel()
        model.recent = ["/work/site", "/work/atlas"]
        model.prompt = "Fix the mobile pricing table."
        var sources = NewTaskSources()
        var settings = ClaudeModelSettings(model: "fable")
        switch state {
        case .codexDefault:
            model.harness = .codex
            settings = ClaudeModelSettings()
        case .claudeDefault:
            model.recent += ["/work/docs", "/work/api", "/work/infra"]
        case .modelList:
            model.openList = .model
        case .modelPolicy:
            settings.available = ["sonnet", "haiku"]
            model.openList = .model
        case .effortList:
            model.choices[.claude] = TaskChoice(model: "opus", effort: "high")
            model.openList = .effort
        case .custom:
            model.customEditing = true
            model.customDraft = "claude-opus-5-5"
            model.focusedField = .custom
        case .customLong:
            model.choices[.claude] = TaskChoice(model: "us.anthropic.claude-sonnet-5-5-20261201-v1:0")
            model.openList = .model
        case .invalid:
            model.customEditing = true
            model.customDraft = "--permission-mode"  // check-banned: allow fixture for the refused custom model
            model.focusedField = .custom
            model.message = invalidCustomMessage
        case .codexAccount, .codexList, .codexListFull, .codexBundled, .codexLoading, .codexFailed:
            model.harness = .codex
            sources.codex = demoCatalog(state)
            if state == .codexList { model.choices[.codex] = TaskChoice(model: "gpt-6.2-sol") }
            if state != .codexAccount { model.openList = .model }
        case .exited:
            model.choices[.claude] = TaskChoice(model: "fable", effort: "max")
            model.message = "Claude exited right away. Check Terminal."
        }
        model.folder = model.recent.first
        let fixed = settings
        sources.claudeSettings = { _ in fixed }
        model.use(sources)
        return model
    }

    private static let demoNames = [
        ("gpt-6.2-sol", "GPT-6.2-Sol"), ("gpt-6.2-astra", "GPT-6.2-Astra"), ("gpt-6.1-terra", "GPT-6.1 Terra"),
        ("gpt-6.1-sol", "GPT-6.1-Sol"), ("gpt-6-astra", "GPT-6-Astra"), ("gpt-6-sol", "GPT-6-Sol"),
        ("gpt-6-luna", "GPT-6-Luna"), ("gpt-5.6-sol", "GPT-5.6-Sol"), ("gpt-5.6-terra", "GPT-5.6-Terra"),
        ("gpt-5.6-luna", "GPT-5.6-Luna"),
    ]

    private static func demoCatalog(_ state: NewTaskDemo) -> CodexModelCatalog {
        let efforts = ["low", "medium", "high"]
        var models = demoNames.map { (id: $0.0, name: $0.1) }
        if state == .codexListFull {
            models += (1...6).map { (id: "gpt-5.\($0)-sol-extended-preview", name: "GPT-5.\($0)-Sol Extended Reasoning Preview") }
        }
        let entries = models.enumerated().map { index, model -> [String: Any] in
            ["id": model.id, "name": model.name, "efforts": efforts, "isDefault": index == 0]
        }
        let source = state == .codexBundled ? "bundled" : "account"
        let answer = try? JSONSerialization.data(withJSONObject: ["v": 1, "source": source, "models": entries] as [String: Any])
        let text = answer.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let catalog = CodexModelCatalog(binary: "demo", runner: { _, _, done in
            switch state {
            case .codexLoading: break          // never answers: the list stays in its loading state
            case .codexFailed: done(4, "")
            default: done(0, text)
            }
        })
        catalog.refresh()
        return catalog
    }
}
