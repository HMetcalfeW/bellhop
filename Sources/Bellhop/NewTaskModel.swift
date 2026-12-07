import BellhopSupport
import Foundation
import Observation

enum NewTaskAction: Hashable {
    case open, back, selectHarness(TaskHarness), chooseFolder, recentFolder(Int), launch, toggleClaudeUsage
}

@Observable
final class NewTaskModel {
    private(set) var harness: TaskHarness = .claude
    private(set) var folder: String?
    private(set) var recent: [String] = []
    private(set) var message: String?
    private var launchAttempt: UUID?
    private(set) var choosing = false
    private(set) var textFocused = false
    var prompt = ""
    @ObservationIgnored var holdsChanged: () -> Void = {}

    var launching: Bool { launchAttempt != nil }
    var holdsOpen: Bool { launching || choosing || textFocused }

    func opened(sessions: [AgentSession], history: [HistoryEntry]) {
        recent = Self.recentFolders(sessions: sessions, history: history)
        if folder == nil { folder = recent.first }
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
        self.harness = harness
        message = nil
    }

    func selectRecent(_ index: Int) {
        guard recent.indices.contains(index) else { return }
        folder = recent[index]
        message = nil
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
        folder = url.path
        message = nil
    }

    func focus(_ focused: Bool) {
        guard textFocused != focused else { return }
        textFocused = focused
        holdsChanged()
    }

    func launch(using start: (TaskLaunch, @escaping (String?) -> Void) -> Void, didLaunch: @escaping () -> Void) {
        guard !launching, !choosing else { return }
        guard let folder else {
            message = "Choose a folder to start the task in."
            return
        }
        let spec = TaskLaunch(harness: harness, cwd: folder, prompt: prompt)
        do {
            try spec.validate()
        } catch TaskLaunch.Failure.folder {
            message = "The selected folder is unavailable. Choose another folder."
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
            if error == nil, self.prompt == spec.prompt, self.harness == spec.harness, self.folder == spec.cwd {
                self.prompt = ""
                didLaunch()
            }
        }
    }
}

extension NewTaskModel {
    /// A fixture for snapshot rendering with no directory lookups.
    static func demo() -> NewTaskModel {
        let model = NewTaskModel()
        model.harness = .codex
        model.recent = ["/work/site", "/work/atlas"]
        model.folder = model.recent.first
        model.prompt = "Fix the mobile pricing table."
        return model
    }
}
