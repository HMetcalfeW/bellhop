import BellhopSupport
import Foundation

// Smart Titles settings as data: the provider, the model table and its cost line, the key and
// model-id checks, the stored preferences, the state the pages draw and every string on them. No
// views, and no shared defaults object: the defaults are injected, so a test never touches the
// owner's settings.

enum SmartProvider: String, CaseIterable {
    case off
    case claudeAPI
    case onDevice
    case command
}

struct SmartBuiltInModel: Equatable {
    let id: String
    let name: String
    /// List price in dollars per million tokens.
    let inputPerMTok: Double
    let outputPerMTok: Double

    /// "Haiku 5.5": the name without the vendor.
    var shortName: String { name.replacingOccurrences(of: "Claude ", with: "") }
}

enum SmartModels {
    static let defaultID = ClaudeAPI.defaultModel
    /// A typical title request: 650 tokens in, 80 out.
    static let typicalInputTokens = 650.0
    static let typicalOutputTokens = 80.0

    static let builtIn: [SmartBuiltInModel] = [
        SmartBuiltInModel(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", inputPerMTok: 0.10, outputPerMTok: 0.50),
        SmartBuiltInModel(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", inputPerMTok: 2, outputPerMTok: 10),
        SmartBuiltInModel(id: "claude-opus-5-5", name: "Claude Opus 5.5", inputPerMTok: 4, outputPerMTok: 20),
    ]

    /// Dollars per 1,000 typical requests.
    static func dollarsPer1000(_ model: SmartBuiltInModel) -> Double {
        (typicalInputTokens * model.inputPerMTok + typicalOutputTokens * model.outputPerMTok) / 1_000
    }

    /// "Recommended · about 10¢ per 1,000 titles", "About $2 per 1,000 titles": one significant figure.
    static func costLine(_ model: SmartBuiltInModel) -> String {
        let dollars = dollarsPer1000(model)
        let phrase: String
        if dollars < 1 {
            let cents = oneSignificantFigure(dollars * 100)
            phrase = cents < 1 ? "under 1¢" : "about \(Int(cents.rounded()))¢"
        } else {
            phrase = "about $\(Int(oneSignificantFigure(dollars).rounded()))"
        }
        let line = phrase + " per 1,000 titles"
        if model.id == defaultID { return "Recommended · " + line }
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    private static func oneSignificantFigure(_ value: Double) -> Double {
        guard value > 0 else { return 0 }
        let magnitude = pow(10, floor(log10(value)))
        return (value / magnitude).rounded() * magnitude
    }

    /// `^[A-Za-z0-9][A-Za-z0-9._:@-]{0,79}$`, checked by hand because `$` in a regex also matches before a final newline.
    static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard (1...80).contains(bytes.count), ASCIIName.isAlphanumeric(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { ASCIIName.isAlphanumeric($0) || ".:_@-".utf8.contains($0) }
    }

    static func builtIn(id: String) -> SmartBuiltInModel? { builtIn.first { $0.id == id } }

    /// The root row's value: "Haiku 5.5" for a built-in model, the id itself for any other.
    static func shortName(_ id: String) -> String { builtIn(id: id)?.shortName ?? id }
}

enum SmartKey {
    static let prefix = "sk-ant-"
    static let lengths = 40...256

    /// The shape of an Anthropic key: the prefix, 40 to 256 printable ASCII characters, no whitespace.
    /// Only the shape: it says nothing about whether the key works.
    static func isPlausible(_ text: String) -> Bool {
        text.hasPrefix(prefix) && lengths.contains(text.utf8.count)
            && text.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    /// The last four characters: all that is ever kept outside the Keychain.
    static func hint(_ key: String) -> String { String(key.suffix(4)) }
}

/// What is kept in defaults: choices and a four-character key hint, never the key itself.
struct SmartPrefs {
    static let providerKey = "smart.provider"
    static let modelKey = "smart.model"
    static let commandPathKey = "smart.commandPath"
    static let pendingCommandPathKey = "smart.pendingCommandPath"
    static let commandModelKey = "smart.commandModel"
    static let keyHintKey = "smart.keyHint"
    static let keyUseKey = "smart.keyUse"
    static let commandModelLimit = 80

    let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    /// Off until the user chooses; an unknown stored value is Off too.
    var provider: SmartProvider {
        get { defaults.string(forKey: Self.providerKey).flatMap(SmartProvider.init(rawValue:)) ?? .off }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.providerKey) }
    }

    /// The Claude model id; Haiku 5.5 when nothing valid is stored.
    var model: String {
        get {
            guard let stored = defaults.string(forKey: Self.modelKey), SmartModels.isValidID(stored) else {
                return SmartModels.defaultID
            }
            return stored
        }
        nonmutating set {
            guard SmartModels.isValidID(newValue) else { return }
            defaults.set(newValue, forKey: Self.modelKey)
        }
    }

    var commandPath: String? {
        get { defaults.string(forKey: Self.commandPathKey).flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set {
            guard let newValue, !newValue.isEmpty else { return defaults.removeObject(forKey: Self.commandPathKey) }
            defaults.set(newValue, forKey: Self.commandPathKey)
        }
    }

    var pendingCommandPath: String? {
        get { defaults.string(forKey: Self.pendingCommandPathKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.pendingCommandPathKey) }
    }

    var keyUse: SmartKeyUse {
        get { defaults.string(forKey: Self.keyUseKey).flatMap(SmartKeyUse.init(rawValue:)) ?? .allowed }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.keyUseKey) }
    }

    /// The free text passed to the command as `model`: trimmed, one line, at most 80 characters.
    var commandModel: String {
        get { defaults.string(forKey: Self.commandModelKey) ?? "" }
        nonmutating set {
            let line = newValue.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            defaults.set(String(line.prefix(Self.commandModelLimit)), forKey: Self.commandModelKey)
        }
    }

    /// Setting it keeps only the last four characters, so a full key handed in by mistake is not stored.
    var keyHint: String? {
        get { defaults.string(forKey: Self.keyHintKey).flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set {
            guard let newValue, !newValue.isEmpty else { return defaults.removeObject(forKey: Self.keyHintKey) }
            defaults.set(SmartKey.hint(newValue), forKey: Self.keyHintKey)
        }
    }
}

// MARK: - State

enum SmartKeyStatus: Equatable {
    case none
    case stored(hint: String)
}

enum SmartKeyUse: String {
    case allowed, pendingActivation, removalFailed
}

enum SmartCommandStatus: Equatable {
    case none
    case chosen(fileName: String)
    case notFound(fileName: String)
    case notExecutable(fileName: String)
}

/// Why requests stopped, as the service reports it.
enum SmartProblem: Equatable {
    case keyRejected, keyUnreadable, keyAccessDenied, modelNotFound, modelRejected, notResponding, dailyLimit
}

enum SmartTestState: Equatable {
    case idle
    case running
    case passed(title: String, seconds: Double)
    case failed(reason: String)
}

enum SmartModelListState: Equatable {
    case notLoaded
    case loaded([ClaudeModel])
    case failed
    /// The Keychain did not give the key up, so the API was not asked.
    case keyUnavailable
}

struct SmartSettingsState: Equatable {
    static let dailyCap = 500
    static let otherModelCount = 4

    var provider: SmartProvider = .off
    var model: String = SmartModels.defaultID
    var commandModel: String = ""
    var keyStatus: SmartKeyStatus = .none
    var keyUse: SmartKeyUse = .allowed
    var commandStatus: SmartCommandStatus = .none
    var pendingCommandStatus: SmartCommandStatus?
    var commandSetupFailure: SmartCommandStatus?
    var problem: SmartProblem?
    var test: SmartTestState = .idle
    var requestsToday: Int = 0
    var modelList: SmartModelListState = .notLoaded
    /// True for a few seconds after "Paste Key" found no key on the clipboard.
    var clipboardHadNoKey = false
    var keySaveFailed = false
    /// What the system model said when the service last looked. It changes on its own (a download
    /// finishes, the user turns Apple Intelligence on), so it is read again at every send.
    var onDeviceStatus: OnDeviceStatus = .available
    /// Custom Command only: the task the command keeps failing while it answers the other one.
    var refusedTask: SmartTask?

    init() {}

    /// The stored choices; the key and command are read from `hasKey`-style facts by the caller.
    init(prefs: SmartPrefs, commandStatus: (String) -> SmartCommandStatus = SmartSettingsState.checkCommand) {
        provider = prefs.provider
        model = prefs.model
        commandModel = prefs.commandModel
        keyStatus = prefs.keyHint.map { .stored(hint: $0) } ?? .none
        keyUse = prefs.keyUse
        self.commandStatus = prefs.commandPath.map(commandStatus) ?? .none
    }

    /// Looks at the file the same way a run does: it exists, is a regular file, is executable.
    static func checkCommand(_ path: String) -> SmartCommandStatus {
        let name = (path as NSString).lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .notFound(fileName: name)
        }
        return FileManager.default.isExecutableFile(atPath: path) ? .chosen(fileName: name) : .notExecutable(fileName: name)
    }

    var hasKey: Bool { if case .stored = keyStatus { return true } else { return false } }

    var hasUsableCommand: Bool { if case .chosen = commandStatus { return true } else { return false } }

    /// The chosen provider has what it needs: nothing is sent until this is true.
    var isReady: Bool {
        switch provider {
        case .off: return false
        case .claudeAPI: return hasKey && keyUse == .allowed
        case .onDevice: return onDeviceStatus == .available
        case .command: return hasUsableCommand
        }
    }

    /// Sources that can be activated, including a replacement for the selected source.
    func canSelect(_ choice: SmartProvider) -> Bool {
        switch choice {
        case .off: return provider != .off
        case .claudeAPI: return hasKey && keyUse != .removalFailed && (provider != .claudeAPI || keyUse == .pendingActivation)
        case .onDevice: return provider != .onDevice && !onDeviceStatus.isUnsupported
        case .command:
            guard commandSetupFailure == nil else { return false }
            guard provider != .command || pendingCommandStatus != nil else { return false }
            if case .chosen = pendingCommandStatus ?? commandStatus { return true }
            return false
        }
    }

    /// The service's problem, or the daily cap once it is reached.
    var effectiveProblem: SmartProblem? {
        problem ?? (requestsToday >= Self.dailyCap ? .dailyLimit : nil)
    }

    var isCustomModel: Bool { SmartModels.builtIn(id: model) == nil }

    /// Models the key offers beyond the three built in: newest first, at most four.
    var otherModels: [ClaudeModel] {
        guard case .loaded(let models) = modelList else { return [] }
        return Array(models.filter { SmartModels.builtIn(id: $0.id) == nil }
            .sorted { $0.created > $1.created }.prefix(Self.otherModelCount))
    }
}

extension OnDeviceStatus {
    /// No wait or setting on this Mac changes the answer.
    var isUnsupported: Bool {
        switch self {
        case .notEligible, .needsMacOS26, .notInBuild: return true
        case .available, .appleIntelligenceOff, .notReady: return false
        }
    }
}

// MARK: - Copy

enum SmartTone: Equatable {
    case neutral
    case warning
    case error
}

struct SmartLine: Equatable {
    let text: String
    let tone: SmartTone
    init(_ text: String, _ tone: SmartTone = .neutral) {
        self.text = text
        self.tone = tone
    }
}

struct SmartProviderRow: Equatable {
    let provider: SmartProvider
    let title: String
    let disclosure: String
    let detail: SmartLine?
    let selected: Bool
    let setup: SmartProviderButton?
    let activation: SmartProviderButton?
}

struct SmartProviderButton: Equatable {
    let label: String
    let accessibilityLabel: String
    let action: SmartAction
}

enum SmartModelFieldKind: Equatable {
    /// Claude API: the model's short name and a chevron to the Model page.
    case picker(value: String)
    /// Custom Command: free text passed to the command as `model`.
    case field(placeholder: String, text: String)
    /// On-Device: the one system model, named and not changeable.
    case fixed(value: String)
}

struct SmartModelFieldRow: Equatable {
    let label: String
    let kind: SmartModelFieldKind
    /// Set when the API refused the model: shown beside the value.
    let problem: SmartLine?
}

struct SmartActionRow: Equatable {
    let label: String
    let value: SmartLine?
    let enabled: Bool
}

struct SmartModelOptionRow: Equatable {
    let id: String
    let title: String
    let detail: String
    let selected: Bool
    let dimmed: Bool
}

struct SmartModelIDRow: Equatable {
    let label: String
    let placeholder: String
    let text: String
    let status: SmartLine?
}

struct SmartSentRow: Equatable {
    let title: String
    let detail: String
}

/// Every string on the root row and the three pages, derived from one state.
enum SmartCopy {
    static let pageTitle = "Smart Titles"
    static let onDeviceModelName = "Apple on-device model"
    static let todayLabel = "Today"
    static let whatGetsSentLabel = "Data & Privacy"
    static let modelPageTitle = "Model"
    static let otherModelsHeader = "Other models"
    static let modelFooter = "Costs are rough, at list prices. Other models are billed at their own rates, which Bellhop doesn't know."
    static let modelListFailedFooter = "Couldn't load the models for your key. The three above still work, or enter a model ID."
    static let modelKeyUnavailableFooter = "Bellhop couldn't read your API key from Keychain. Claude models won't work until it can."
    static let modelKeyDeniedFooter = "Bellhop was refused access to your API key. To try again, use Send Test Request."
    static let noKeyOnClipboard = "No key on the clipboard"
    static let sentHeader = "Text used by Smart Titles"
    static let neverSentHeader = "Never sent"
    static let sentFooter = """
        Bellhop may send code from your prompts and inline code from agent replies.
        Tests use samples. Model lists use your key without session text.
        """

    static let sent: [SmartSentRow] = [
        SmartSentRow(title: "First Codex prompt", detail: "Up to \(SmartText.firstPromptLimit) characters for a title."),
        SmartSentRow(title: "Latest Codex prompt", detail: "Up to \(SmartText.latestPromptLimit) characters to update a title."),
        SmartSentRow(title: "Current Smart Title",
                     detail: "Up to \(SmartText.currentTitleLimit) characters with Claude API or Custom Command."),
        SmartSentRow(title: "Agent’s last message", detail: "1,200 characters max for Claude API or Custom Command turn lines."),
    ]

    static let neverSent: [SmartSentRow] = [
        SmartSentRow(title: "Tool output, files, plans and code blocks in agent messages", detail: ""),
        SmartSentRow(title: "Text that looks like a secret", detail: "Bellhop skips the request."),
        SmartSentRow(title: "Protected paths", detail: "Bellhop replaces them with [path]."),
    ]

    // MARK: Root row

    /// The Settings root row's value: a name, or a dot's reason.
    static func rootValue(_ state: SmartSettingsState) -> SmartLine {
        switch state.provider {
        case .off:
            return SmartLine("Off")
        case .claudeAPI:
            guard state.hasKey else { return SmartLine("Needs a key", .warning) }
            if state.keyUse == .pendingActivation { return SmartLine("Key ready to use", .warning) }
            if state.keyUse == .removalFailed { return SmartLine("Key removal failed", .error) }
            if let problem = state.effectiveProblem { return SmartLine(problemText(problem), .error) }
            return SmartLine(SmartModels.shortName(state.model))
        case .onDevice:
            if let words = onDeviceWords(state.onDeviceStatus) { return SmartLine(words, .warning) }
            if let problem = state.effectiveProblem { return SmartLine(problemText(problem), .error) }
            return SmartLine("On-Device")
        case .command:
            switch state.commandStatus {
            case .none: return SmartLine("Needs a command", .warning)
            case .notFound: return SmartLine("Not found", .error)
            case .notExecutable: return SmartLine("Not executable", .error)
            case .chosen:
                if let problem = state.effectiveProblem { return SmartLine(problemText(problem), .error) }
                return SmartLine("Custom")
            }
        }
    }

    /// Why On-Device cannot write a title right now; nil when it can.
    static func onDeviceWords(_ status: OnDeviceStatus) -> String? {
        switch status {
        case .available: return nil
        case .appleIntelligenceOff: return "Apple Intelligence is off"
        case .notReady: return "Model not ready"
        case .notEligible: return "This Mac is not eligible"
        case .needsMacOS26: return "Needs macOS 26"
        case .notInBuild: return "Not available in this build"
        }
    }

    static func problemText(_ problem: SmartProblem) -> String {
        switch problem {
        case .keyRejected: return "Key rejected"
        case .keyUnreadable: return "Couldn’t read Keychain key"
        case .keyAccessDenied: return "Keychain access denied"
        case .modelNotFound: return "Model not found"
        case .modelRejected: return "Model can't take this request"
        case .notResponding: return "Not responding"
        case .dailyLimit: return "Daily limit reached"
        }
    }

    // MARK: The page

    static func sourceName(_ provider: SmartProvider) -> String {
        switch provider {
        case .off: "Off"
        case .claudeAPI: "Claude API"
        case .onDevice: "On-Device"
        case .command: "Custom Command"
        }
    }

    static func disclosure(_ provider: SmartProvider) -> String {
        switch provider {
        case .off: "Uses the agent’s title or your first prompt."
        case .claudeAPI: "Sends session text to Anthropic with your key."
        case .onDevice: "Apple Intelligence · titles only · stays on this Mac"
        case .command: "Your program can share session text."
        }
    }

    static func privacyDetail(_ provider: SmartProvider) -> String {
        switch provider {
        case .off: "Bellhop makes no Smart Titles requests."
        case .claudeAPI: "Text goes to api.anthropic.com with your API key and model, and can incur charges."
        case .onDevice: "Apple’s on-device model uses prompts to write titles. Inference stays on this Mac."
        case .command: "Your program gets text and the agent name. It can send that data elsewhere."
        }
    }

    static func activeSource(_ state: SmartSettingsState) -> String {
        if state.provider == .off { return "Smart Titles is off" }
        let name = sourceName(state.provider)
        let activeCommand: String?
        if state.provider == .command, state.pendingCommandStatus != nil,
           case .chosen(let filename) = state.commandStatus {
            activeCommand = filename
        } else {
            activeCommand = nil
        }
        let problem = state.effectiveProblem
        if state.isReady, let problem, problem == .notResponding || problem == .dailyLimit {
            if let activeCommand { return "Paused · \(problemText(problem)) · \(activeCommand)" }
            return "\(name) is paused · \(problemText(problem))"
        }
        if let activeCommand { return "Active command · \(activeCommand)" }
        return state.isReady && problem == nil ? name + " is on" : name + " is paused"
    }

    static func providerRows(_ state: SmartSettingsState) -> [SmartProviderRow] {
        SmartProvider.allCases.map { provider in
            let selected = state.provider == provider
            let title = sourceName(provider)
            let detail: SmartLine?
            let setup: SmartProviderButton?
            switch provider {
            case .off:
                detail = nil
                setup = nil
            case .claudeAPI:
                detail = claudeDetail(state, selected: selected)
                setup = keySetupButton(state)
            case .onDevice:
                detail = onDeviceWords(state.onDeviceStatus).map { SmartLine($0, selected ? .warning : .neutral) }
                setup = nil
            case .command:
                detail = commandDetail(state, selected: selected)
                let choosing = state.commandStatus == .none && state.pendingCommandStatus == nil
                setup = SmartProviderButton(label: choosing ? "Choose…" : "Change…",
                                            accessibilityLabel: choosing ? "Choose command" : "Change command",
                                            action: .chooseCommand)
            }
            return SmartProviderRow(provider: provider, title: title, disclosure: disclosure(provider),
                                    detail: detail, selected: selected, setup: setup,
                                    activation: activationButton(provider, state: state))
        }
    }

    private static func activationButton(_ provider: SmartProvider, state: SmartSettingsState) -> SmartProviderButton? {
        guard state.canSelect(provider) else { return nil }
        let label: String
        let name: String
        switch provider {
        case .off:
            label = "Turn Off"
            name = "Turn off Smart Titles"
        case .claudeAPI where state.keyUse == .pendingActivation && state.provider == .claudeAPI:
            label = "Use Key"
            name = "Activate the saved API key"
        case .command where state.provider == .command:
            label = "Use New Command"
            if case .chosen(let program)? = state.pendingCommandStatus { name = "Activate \(program)" }
            else { name = "Activate the new command" }
        default:
            label = "Turn On"
            name = "Activate \(sourceName(provider))"
        }
        return SmartProviderButton(label: label, accessibilityLabel: name, action: .select(provider))
    }

    private static func keySetupButton(_ state: SmartSettingsState) -> SmartProviderButton {
        if state.keyUse == .removalFailed {
            return SmartProviderButton(label: "Retry Removal", accessibilityLabel: "Retry removing API key", action: .removeKey)
        }
        return state.hasKey
            ? SmartProviderButton(label: "Remove Key", accessibilityLabel: "Remove API key", action: .removeKey)
            : SmartProviderButton(label: "Paste Key", accessibilityLabel: "Paste API key", action: .pasteKey)
    }

    private static func claudeDetail(_ state: SmartSettingsState, selected: Bool) -> SmartLine {
        if state.keyUse == .removalFailed { return SmartLine("Key still saved", .error) }
        if state.clipboardHadNoKey { return SmartLine(noKeyOnClipboard, .warning) }
        if state.keySaveFailed { return SmartLine("Couldn’t save API key", .error) }
        guard case .stored(let hint) = state.keyStatus else {
            return selected ? SmartLine("Needs an API key", .warning) : SmartLine("No API key")
        }
        if selected, let problem = state.problem, [.keyRejected, .keyUnreadable, .keyAccessDenied].contains(problem) {
            return SmartLine(problemText(problem), .error)
        }
        return SmartLine(selected && state.keyUse == .allowed ? "Key ends in \(hint)" : "Key saved · ends in \(hint)")
    }

    private static func commandDetail(_ state: SmartSettingsState, selected: Bool) -> SmartLine {
        switch state.commandSetupFailure ?? state.pendingCommandStatus {
        case .chosen(let name)?: return SmartLine("Saved: \(name)")
        case .notFound?: return SmartLine("New program not found", .error)
        case .notExecutable?: return SmartLine("New program isn’t executable", .error)
        default: break
        }
        switch state.commandStatus {
        case .none: return selected ? SmartLine("Needs a command", .warning) : SmartLine("None chosen")
        case .chosen(let name):
            switch state.refusedTask {
            case .turnSummary?: return SmartLine("\(name) · titles only")
            case .title?: return SmartLine("\(name) · turn lines only")
            case nil: return SmartLine(selected ? name : "Saved: \(name)")
            }
        case .notFound: return SmartLine("Not found", .error)
        case .notExecutable: return SmartLine("Not executable", .error)
        }
    }

    static func modelRow(_ state: SmartSettingsState) -> SmartModelFieldRow? {
        guard state.isReady else { return nil }
        switch state.provider {
        case .command:
            return SmartModelFieldRow(label: "Model", kind: .field(placeholder: "Optional", text: state.commandModel),
                                      problem: nil)
        case .onDevice:
            return SmartModelFieldRow(label: "Model", kind: .fixed(value: onDeviceModelName), problem: nil)
        case .off:
            return nil
        case .claudeAPI:
            let problem: SmartLine?
            switch state.problem {
            case .modelNotFound?, .modelRejected?:
                problem = state.problem.map { SmartLine(problemText($0), .error) }
            default: problem = nil
            }
            return SmartModelFieldRow(label: "Model", kind: .picker(value: SmartModels.shortName(state.model)),
                                      problem: problem)
        }
    }

    static func sendTestRow(_ state: SmartSettingsState) -> SmartActionRow {
        let enabled = state.isReady && state.test != .running
        switch state.test {
        case .idle: return SmartActionRow(label: "Send Test Request", value: nil, enabled: enabled)
        case .running: return SmartActionRow(label: "Send Test Request", value: SmartLine("Sending…"), enabled: false)
        case .passed(let title, let seconds):
            return SmartActionRow(label: "Send Test Request",
                                  value: SmartLine("\"\(title)\" · \(String(format: "%.1f", seconds)) s"), enabled: enabled)
        case .failed(let reason):
            return SmartActionRow(label: "Send Test Request", value: SmartLine(reason, .error), enabled: enabled)
        }
    }

    static func todayRow(_ state: SmartSettingsState) -> SmartActionRow {
        let tone: SmartTone = state.requestsToday >= SmartSettingsState.dailyCap ? .error : .neutral
        return SmartActionRow(label: todayLabel,
                              value: SmartLine("\(state.requestsToday) of \(SmartSettingsState.dailyCap) requests", tone),
                              enabled: false)
    }

    /// The Test row's reason for a reply that came back but is not a usable title.
    static func reason(for problem: SmartReplyProblem) -> String {
        switch problem {
        case .empty: return "Reply was empty"
        case .overLimit: return "Answer over 60 characters or 8 words"
        case .notATitle: return "Answer wasn't a title"
        }
    }

    /// The Test row's short reason for a failed request.
    static func reason(for failure: SmartFailure, timeout: Int, provider: SmartProvider = .claudeAPI) -> String {
        // The system model is local: a server it never talks to cannot be the cause.
        if provider == .onDevice, failure == .server { return "Model assets unavailable" }
        switch failure {
        case .keyRejected: return "Key rejected"
        case .keyUnreadable: return problemText(.keyUnreadable)
        case .keyAccessDenied: return problemText(.keyAccessDenied)
        case .modelNotFound: return "Model not found"
        case .modelRejected: return "Model can't take this request"
        case .rateLimited: return "Rate limited"
        case .server: return "Server error"
        case .timedOut: return "Timed out after \(timeout) s"
        case .transport: return "Couldn't reach the server"
        case .badReply: return "Reply was not JSON"
        case .refused: return "Request was declined"
        case .truncated: return "Reply was cut off"
        case .commandMissing: return "Command not found"
        case .commandFailed: return "Command failed"
        case .tooMuchOutput: return "Reply was too long"
        case .commandError(let message): return String(message.prefix(CommandClassifier.errorLimit))
        }
    }

    // MARK: The Model page

    /// The three built-in rows. When a list loaded and lacks one, that row is dimmed.
    static func builtInModelRows(_ state: SmartSettingsState) -> [SmartModelOptionRow] {
        let listed: Set<String>? = {
            guard case .loaded(let models) = state.modelList else { return nil }
            return Set(models.map(\.id))
        }()
        return SmartModels.builtIn.map { model in
            let missing = listed.map { !$0.contains(model.id) } ?? false
            return SmartModelOptionRow(
                id: model.id, title: model.name,
                detail: missing ? "Not available to this key" : SmartModels.costLine(model),
                selected: state.model == model.id, dimmed: missing)
        }
    }

    static func otherModelRows(_ state: SmartSettingsState) -> [SmartModelOptionRow] {
        state.otherModels.map {
            SmartModelOptionRow(id: $0.id, title: $0.name, detail: $0.id, selected: state.model == $0.id, dimmed: false)
        }
    }

    /// The Model ID field holds a typed id, not a built-in one or one the list shows.
    static func modelIDRow(_ state: SmartSettingsState) -> SmartModelIDRow {
        let listed = state.otherModels.contains { $0.id == state.model }
        let typed = state.isCustomModel && !listed
        var status: SmartLine?
        if typed, state.problem == .modelNotFound { status = SmartLine("Not found", .error) }
        if typed, state.problem == .modelRejected { status = SmartLine("Can't take this request", .error) }
        return SmartModelIDRow(label: "Model ID", placeholder: "claude-…", text: typed ? state.model : "", status: status)
    }

    static func modelFooter(_ state: SmartSettingsState) -> String {
        // A refusal met by a title request stops the list too, so it is said here as well.
        if state.problem == .keyAccessDenied { return modelKeyDeniedFooter }
        switch state.modelList {
        case .keyUnavailable: return modelKeyUnavailableFooter
        case .failed: return modelListFailedFooter
        case .notLoaded, .loaded: return modelFooter
        }
    }
}

/// What the pages call. The default closures do nothing, so a view can be built and rendered alone.
struct SmartControls {
    var select: (SmartProvider) -> Void = { _ in }
    var pasteKey: () -> Void = {}
    var removeKey: () -> Void = {}
    var chooseCommand: (@escaping (URL?) -> Void) -> Void = { $0(nil) }
    var setCommand: (URL) -> Void = { _ in }
    var setModel: (String) -> Void = { _ in }
    var setCommandModel: (String) -> Void = { _ in }
    var sendTest: () -> Void = {}
    var loadModels: () -> Void = {}
}
