import BellhopSupport
import Foundation
import Observation

enum NewTaskAction: Hashable {
    case open, back, selectHarness(TaskHarness), chooseFolder, recentFolder(Int), launch
    case folderList, modelList, effortList, pickChoice(NewTaskListLayout.Row.Kind), commitCustom, retryModels
}

enum NewTaskList: Equatable { case folder, model, effort }

/// The two text fields of the form; each reports its own focus.
enum NewTaskField: Equatable { case prompt, custom }

/// What the form reads from outside the app. Inert by default, so a form built in a test or a snapshot
/// reads no settings file, runs no subcommand and writes no memory; `App.swift` installs the live ones.
struct NewTaskSources {
    /// Claude's model settings for the chosen folder (nil: user defaults).
    var claudeSettings: (String?) -> ClaudeModelSettings = { _ in ClaudeModelSettings() }
    var codex: CodexModelCatalog?
    var memory: TaskChoiceMemory?
    var codexSettings: HarnessSettingsStore?
}

/// How the open list is laid out: up to three columns of six lines, a status line taking the sixth.
struct NewTaskListLayout: Equatable {
    struct Row: Equatable {
        enum Kind: Hashable { case model(String?), remembered, custom, effort(String?) }
        let kind: Kind
        let name: String
        let selected: Bool
        var target: IslandTarget { .newTask(.pickChoice(kind)) }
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

/// An agent the launcher cannot start, drawn as one dimmed line under the tiles and named by no action.
struct NewTaskNote: Equatable, Identifiable {
    let id: AgentID
    let agent: String
    let reason: String

    var text: String { "\(agent) · \(reason)" }
    /// What VoiceOver reads after the agent's name.
    var accessibilityValue: String { SettingsUnavailable.spoken(reason) }
}

@Observable
final class NewTaskModel {
    static let invalidCustomMessage = "Enter a model ID: no spaces, no leading dash."
    static let deniedCustomMessage = "That model is turned off in your Claude settings."
    static let choiceRefusedMessage = "That model or effort can't be used. Choose another."
    static let choiceFallbackMessage = "A model or effort override is unavailable. Using the agent default."
    static let checkingCodexEffortMessage = "Checking Codex effort for this folder. Try Launch again shortly."
    static let failedModelsText = "Couldn't load Codex's model list."
    static let loadingModelsText = "Loading models…"
    static let customName = "Custom…"
    static let recentFolderLimit = NewTaskListLayout.lines - 1

    private(set) var harness: TaskHarness = .claude
    private(set) var folder: String?
    private(set) var recent: [String] = []
    private(set) var message: String?
    private var launchAttempt: UUID?
    private(set) var choosing = false
    private(set) var focusedField: NewTaskField?
    var prompt = ""
    @ObservationIgnored var holdsChanged: () -> Void = {}

    // Each harness keeps its own explicit choices for this draft. Internal so a test can
    // plant a value the form's own paths would refuse.
    var choices: [TaskHarness: TaskChoice] = [:]
    private(set) var remembered: [TaskHarness: TaskChoice] = [:]
    private(set) var openList: NewTaskList?
    private var rememberedForList: TaskChoice?
    private(set) var customEditing = false
    var customDraft = ""
    private(set) var claudeSettings = ClaudeModelSettings()
    /// Bumped when the Codex catalog changes, so a view reading the lists redraws.
    private(set) var codexRevision = 0
    @ObservationIgnored private var sources = NewTaskSources()
    @ObservationIgnored private var seededForOpen = false

    @ObservationIgnored private let roster: [AgentDescriptor]

    init(roster: [AgentDescriptor] = AgentDescriptor.all) {
        self.roster = roster
    }

    /// The agents that get a tile: the registry offers launch and the wire has a case, in roster order.
    var liveHarnesses: [TaskHarness] {
        Self.listings(in: roster).compactMap { $0.isAvailable ? TaskHarness(rawValue: $0.id.rawValue) : nil }
    }

    /// The agents that get a note line instead, in roster order.
    var notes: [NewTaskNote] { Self.notes(in: roster) }

    static func notes(in roster: [AgentDescriptor] = AgentDescriptor.all) -> [NewTaskNote] {
        listings(in: roster).compactMap { listing in
            listing.unavailable.map { NewTaskNote(id: listing.id, agent: listing.descriptor.shortName, reason: $0) }
        }
    }

    private static func listings(in roster: [AgentDescriptor]) -> [AgentListing] {
        AgentMenu.listings(.launch, in: roster, built: { TaskHarness(rawValue: $0.rawValue) != nil })
    }

    var launching: Bool { launchAttempt != nil }
    var textFocused: Bool { focusedField != nil }
    var holdsOpen: Bool { launching || choosing || textFocused }

    // MARK: Sources

    /// Loads suggestions without making them part of the current draft.
    func use(_ sources: NewTaskSources) {
        self.sources.codex?.onChange = nil
        self.sources.codexSettings?.onChange = nil
        self.sources = sources
        sources.codex?.onChange = { [weak self] in
            self?.codexRevision += 1
            self?.reconcileCodexChoice()
        }
        sources.codexSettings?.onChange = { [weak self] in self?.reconcileCodexChoice() }
        remembered = (sources.memory?.load() ?? [:]).reduce(into: [:]) { result, entry in
            let (harness, stored) = entry
            let model = stored.model.flatMap { TaskLaunch.isModelID($0) ? $0 : nil }
            let effort = stored.effort.flatMap { TaskLaunch.isEffort($0, for: harness) ? $0 : nil }
            result[harness] = TaskChoice(model: model, effort: effort)
        }
    }

    func opened(sessions: [AgentSession], history: [HistoryEntry]) {
        recent = Self.recentFolders(sessions: sessions, history: history)
        if folder == nil { folder = recent.first }
        let needsRefresh = !seededForOpen
        closeTransients()
        guard needsRefresh else { return }
        refreshDefaults(opening: true)
        if harness == .codex { sources.codex?.refresh() }
    }

    private func refreshDefaults(opening: Bool = false) {
        switch harness {
        case .claude:
            claudeSettings = sources.claudeSettings(folder)
            reconcileChoice()
        case .codex:
            // Read fresh defaults at opening, sharing an existing read for this folder.
            if let settings = sources.codexSettings, !settings.hasPendingRead(.codex, cwd: folder) {
                settings.refresh(.codex, cwd: folder, force: opening)
            }
            reconcileCodexChoice()
        }
    }

    /// Seeds an existing draft before displaying it. The caller still presents the launch form.
    func seedTask(folder: String, harness: TaskHarness) {
        guard TaskLaunch.existingDirectory(folder), !launching, !choosing else { return }
        self.folder = folder
        select(harness, opening: true)
        seededForOpen = true
    }

    static func recentFolders(sessions: [AgentSession], history: [HistoryEntry]) -> [String] {
        let live = sessions.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }.map(\.cwd)
        let past = history.sorted { ($0.lastActive, $0.id) > ($1.lastActive, $1.id) }.map(\.cwd)
        var seen: Set<String> = []
        var paths: [String] = []
        for path in live + past where TaskLaunch.existingDirectory(path) {
            let key = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(key).inserted { paths.append(path) }
            if paths.count == recentFolderLimit { break }
        }
        return paths
    }

    func select(_ harness: TaskHarness, opening: Bool = false) {
        closeTransients()
        self.harness = harness
        message = nil
        refreshDefaults(opening: opening)
        if harness == .codex { sources.codex?.refresh() }
    }

    func selectRecent(_ index: Int) {
        guard openList == .folder, !choosing, recent.indices.contains(index) else { return }
        setFolder(recent[index])
    }

    private func setFolder(_ path: String) {
        seededForOpen = false
        folder = path
        if openList == .folder { openList = nil }
        message = nil
        refreshDefaults()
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
    /// policy now hides falls back to Default; an effort the model lacks falls back to Default).
    func effective(_ harness: TaskHarness) -> TaskChoice {
        let stored = choices[harness] ?? TaskChoice()
        return effective(harness, stored: stored)
    }

    private func effective(_ harness: TaskHarness, stored: TaskChoice) -> TaskChoice {
        effective(stored, using: options(for: harness, stored: stored).models)
    }

    private func effective(_ stored: TaskChoice, using models: [TaskModelOption]) -> TaskChoice {
        let option = models.first { $0.id == stored.model } ?? models[0]
        let effort = stored.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
        return TaskChoice(model: option.id, effort: effort)
    }

    var choice: TaskChoice { effective(harness) }

    private func reconcileChoice() {
        guard let stored = choices[harness] else { return }
        let resolved = effective(harness, stored: stored)
        guard resolved != stored else { return }
        choices[harness] = resolved
        message = Self.choiceFallbackMessage
    }

    private func reconcileCodexChoice() {
        guard harness == .codex, let stored = choices[.codex], stored.effort != nil else { return }
        if stored.model == nil {
            guard !checkingCodexEffort else { return }
        } else {
            guard codexModel(stored.model) != nil else { return }
        }
        reconcileChoice()
        if message == Self.checkingCodexEffortMessage { message = nil }
    }

    private var checkingCodexEffort: Bool {
        guard harness == .codex, let stored = choices[.codex], stored.model == nil, stored.effort != nil else { return false }
        if sources.codexSettings?.load(.codex) == .loading { return true }
        guard sources.codexSettings == nil || codexSnapshot != nil,
              let catalog = sources.codex, codexModel(codexDefaultID) == nil else { return false }
        return catalog.state == .idle || catalog.state == .loading
    }

    private func options(for harness: TaskHarness, stored: TaskChoice)
        -> (models: [TaskModelOption], offersCustom: Bool) {
        switch harness {
        case .claude:
            let options = ClaudeModelCatalog.options(claudeSettings, custom: stored.model)
            return (options.models, options.offersCustom)
        case .codex:
            _ = codexRevision
            return (codexOptions(stored: stored, snapshot: codexSnapshot), true)
        }
    }

    /// Default, the valid catalog entries, then an explicit custom ID the catalog lacks.
    private func codexOptions(stored: TaskChoice, snapshot: HarnessSnapshot?) -> [TaskModelOption] {
        let defaultID = codexDefaultID(in: snapshot)
        let inherited = codexModel(defaultID)
        var options = [TaskModelOption(id: nil, name: TaskModelOption.defaultName(inherited?.name ?? defaultID),
                                       efforts: inherited?.efforts ?? [])]
        for model in sources.codex?.models ?? [] where model.launchable && !options.contains(where: { $0.id == model.id }) {
            options.append(TaskModelOption(id: model.id, name: model.name, efforts: model.efforts))
        }
        if let kept = stored.model, !options.contains(where: { $0.id == kept }) {
            options.append(TaskModelOption(id: kept, name: kept, efforts: stored.effort.map { [$0] } ?? []))
        }
        return options
    }

    private func codexModel(_ id: String?) -> CodexModel? {
        guard let id else { return nil }
        return sources.codex?.models.first { $0.id == id && $0.launchable }
    }

    private var codexSnapshot: HarnessSnapshot? {
        guard let reader = sources.codexSettings, case .loaded(let snapshot) = reader.load(.codex),
              snapshot.cwd == folder else { return nil }
        return snapshot
    }

    private var codexDefaultID: String? { codexDefaultID(in: codexSnapshot) }

    private func codexDefaultID(in snapshot: HarnessSnapshot?) -> String? {
        // Use the account's default only after a folder-aware read confirms no configured model.
        if let value = snapshot?.readings.first(where: { $0.id == "codex.model" })?.value {
            guard case .string(let id) = value, TaskLaunch.isModelID(id) else { return nil }
            return id
        }
        guard sources.codexSettings == nil || snapshot != nil,
              let advertised = sources.codex?.defaultModel, advertised.launchable else { return nil }
        return advertised.id
    }

    var modelOptions: [TaskModelOption] { options(for: harness, stored: choices[harness] ?? TaskChoice()).models }

    var modelTitle: String {
        let current = choice
        return modelOptions.first { $0.id == current.model }?.name ?? TaskModelOption.defaultName(nil)
    }

    /// The efforts the current model lists; none disables the Effort button.
    var effortValues: [String] {
        let current = choice
        let efforts = modelOptions.first { $0.id == current.model }?.efforts ?? []
        var seen = Set<String>()
        return efforts.filter { seen.insert($0).inserted }
    }

    var effortTitle: String { effortTitle(choice.effort) }
    var effortEnabled: Bool { !effortValues.isEmpty }

    private func effortTitle(_ effort: String?) -> String {
        guard let effort else { return TaskModelOption.defaultName(inheritedEffort.map(Self.effortName)) }
        return Self.effortName(effort)
    }

    private var inheritedEffort: String? {
        switch harness {
        case .claude:
            return ClaudeModelCatalog.inheritedEffort(for: choice.model, settings: claudeSettings)
        case .codex:
            guard case .string(let effort) = codexSnapshot?.readings.first(where: { $0.id == "codex.effort" })?.value,
                  TaskLaunch.isEffort(effort, for: .codex) else { return nil }
            if let model = codexModel(choice.model ?? codexDefaultID), !model.efforts.contains(effort) { return nil }
            return effort
        }
    }

    static func effortName(_ value: String) -> String {
        switch value {
        case "xhigh": "Extra high"
        default: value.prefix(1).uppercased() + value.dropFirst()
        }
    }

    // MARK: Lists

    func toggleList(_ list: NewTaskList) {
        guard list != .folder || !choosing else { return }
        let wasCustom = customEditing
        if wasCustom { cancelCustom() }
        if list == .effort, !effortEnabled { return }
        openList = openList == list ? nil : list
        // Last used stays visible for this opening of the list. Picking it still checks current settings.
        rememberedForList = openList == .model ? rememberedChoiceForList : nil
        message = nil
    }

    /// The open model or effort list's rows.
    var listLayout: NewTaskListLayout? {
        guard let openList else { return nil }
        let current = choice
        switch openList {
        case .folder: return nil
        case .model:
            let all = modelRows(current)
            return NewTaskListLayout.make(all, base: modelStatus)
        case .effort:
            let rows = ([nil] + effortValues.map { Optional($0) }).map { value in
                NewTaskListLayout.Row(kind: .effort(value), name: effortTitle(value), selected: current.effort == value)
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
        if let saved = rememberedForList {
            let name = options(for: harness, stored: saved).models.first { $0.id == saved.model }?.name
            let parts = [saved.model == nil ? nil : name, saved.effort.map(Self.effortName)].compactMap { $0 }
            rows.insert(.init(kind: .remembered, name: (["Last used"] + parts).joined(separator: " · "), selected: false), at: 1)
        }
        if available.offersCustom { rows.append(.init(kind: .custom, name: Self.customName, selected: false)) }
        return rows
    }

    private var rememberedChoiceForList: TaskChoice? {
        guard let saved = remembered[harness], saved.model != nil || saved.effort != nil else { return nil }
        let models: [TaskModelOption]
        // A same-folder refresh keeps the familiar row visible. Picking it still checks current settings.
        if harness == .codex, let reader = sources.codexSettings, reader.hasPendingRead(.codex, cwd: folder),
           let snapshot = reader.snapshot(.codex, cwd: folder), snapshot.cwd == folder {
            models = codexOptions(stored: saved, snapshot: snapshot)
        } else {
            models = options(for: harness, stored: saved).models
        }
        return effective(saved, using: models) == saved ? saved : nil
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

    /// The click targets in list order. A highlight follows its choice when rows move.
    var listTargets: [IslandTarget] {
        if openList == .folder {
            return recent.indices.map { .newTask(.recentFolder($0)) } + [.newTask(.chooseFolder)]
        }
        return listLayout?.rows.map(\.target) ?? []
    }

    func pick(_ kind: NewTaskListLayout.Row.Kind) {
        guard listLayout?.rows.contains(where: { $0.kind == kind }) == true else { return }
        switch kind {
        case .model(let id): setModel(id)
        case .remembered:
            if let saved = rememberedForList, effective(harness, stored: saved) == saved {
                choices[harness] = saved
                message = nil
            } else {
                message = Self.choiceRefusedMessage
            }
        case .custom: beginCustom()
        case .effort(let value):
            choices[harness] = TaskChoice(model: choice.model, effort: value)
            message = nil
        }
        openList = nil
    }

    /// The effort stays when the new model lists it, otherwise it returns to Default.
    private func setModel(_ id: String?) {
        let efforts = options(for: harness, stored: TaskChoice(model: id)).models.first { $0.id == id }?.efforts ?? []
        let previous = choices[harness]?.effort
        let effort = previous.flatMap { efforts.contains($0) ? $0 : nil }
        choices[harness] = TaskChoice(model: id, effort: effort)
        message = previous == effort ? nil : Self.choiceFallbackMessage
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
        endCustom()
        setModel(text)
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
        seededForOpen = false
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
        if checkingCodexEffort {
            message = Self.checkingCodexEffortMessage
            return
        }
        let picked = choice
        let draftChoices = choices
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
            if picked.model != nil || picked.effort != nil {
                self.remembered[spec.harness] = picked
                self.sources.memory?.save(picked, for: spec.harness)
            }
            if self.prompt == spec.prompt, self.harness == spec.harness, self.folder == spec.cwd, self.choices == draftChoices {
                self.prompt = ""
                self.choices = [:]
                didLaunch()
            }
        }
    }
}

/// Fixtures for snapshot rendering: no directory lookups, no settings file, no subcommand.
enum NewTaskDemo: CaseIterable {
    case codexDefault, claudeDefault, modelList, modelPolicy, effortList, custom, customLong, invalid
    case codexAccount, codexList, codexListFull, codexBundled, codexLoading, codexFailed, exited
    case foldersEmpty, foldersRecent, foldersLong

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
        case .foldersEmpty: "13-new-task-folders-empty"
        case .foldersRecent: "13-new-task-folders-recent"
        case .foldersLong: "13-new-task-folders-long"
        }
    }

    /// The row the pointer is on, for the shots that show a hover.
    var hover: IslandTarget? { self == .modelList ? .newTask(.pickChoice(.model("sonnet"))) : nil }
}

extension NewTaskModel {
    /// A fixture for snapshot rendering with no directory lookups.
    static func demo(_ state: NewTaskDemo = .codexDefault) -> NewTaskModel {
        let model = NewTaskModel()
        model.recent = ["/work/site", "/work/atlas"]
        model.prompt = "Fix the mobile pricing table."
        var sources = NewTaskSources()
        var settings = ClaudeModelSettings(model: "fable", effortLayers: [.init(byModel: ["fable": "high", "opus": "low"])])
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
        case .foldersEmpty:
            model.recent = []
            model.prompt = ""
            model.openList = .folder
        case .foldersRecent:
            model.openList = .folder
        case .foldersLong:
            let directory = "/work/clients/customer-experience/experiments/\(String(repeating: "international-checkout/", count: 5))"
            model.recent = [directory + "pricing", directory + "billing", "/work/atlas", "/work/api", "/work/infra"]
            model.openList = .folder
        }
        model.folder = model.recent.first
        let fixed = settings
        sources.claudeSettings = { _ in fixed }
        model.use(sources)
        model.refreshDefaults()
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
