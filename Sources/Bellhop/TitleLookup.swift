import Foundation

/// Finds a live session's title outside the hook stream. Installed as `SessionStore.titleLookup`.
enum TitleLookup {
    /// Claude: the newest `ai-title` in the transcript (only a `.jsonl` path is read).
    /// Codex: the thread's `name` from Codex's state database; the title Codex generated is `generated`.
    static func resolve(agent: String, id: String, transcriptPath: String?) -> String? {
        resolve(agent: agent, id: id, transcriptPath: transcriptPath, db: CodexHistory.defaultDB)
    }

    static func resolve(agent: String, id: String, transcriptPath: String?, db: URL) -> String? {
        let found: String?
        switch agent {
        case "claude":
            guard let path = transcriptPath, path.hasSuffix(".jsonl") else { return nil }
            found = Transcript.lastAITitle(URL(fileURLWithPath: path))
        case CodexHistory.agent:
            guard !id.isEmpty else { return nil }
            found = CodexHistory.name(forThread: id, db: db)
        default:
            return nil
        }
        guard let found, !found.isEmpty else { return nil }
        return found
    }

    /// Codex: the title the agent generated for the thread, unless it is a message another program relayed.
    /// Installed as `SessionStore.generatedTitleLookup`. Claude has none: its `ai-title` is a title.
    static func generated(agent: String, id: String, transcriptPath: String?) -> String? {
        generated(agent: agent, id: id, transcriptPath: transcriptPath, db: CodexHistory.defaultDB)
    }

    static func generated(agent: String, id: String, transcriptPath: String?, db: URL) -> String? {
        guard agent == CodexHistory.agent, !id.isEmpty else { return nil }
        return CodexHistory.generatedTitle(forThread: id, db: db)
    }

    /// What a live session shows besides its title.
    struct Details: Equatable {
        var model: String?
        var originator: String?
        /// The directory the Codex TUI was launched in, from the rollout's `session_meta`.
        var launchCwd: String?
        /// The branch the transcript's first entry or Codex's database recorded: where the session
        /// started. The fallback when the live checkout cannot be read.
        var branch: String?
    }

    /// Claude: the newest assistant model in the transcript tail. Codex: the thread's model and
    /// the rollout's originator and launch directory (the hook's own rollout path first, else the database's).
    /// Installed as `SessionStore.detailsLookup`.
    static func details(agent: String, id: String, transcriptPath: String?) -> Details? {
        details(agent: agent, id: id, transcriptPath: transcriptPath, db: CodexHistory.defaultDB)
    }

    static func details(agent: String, id: String, transcriptPath: String?, db: URL) -> Details? {
        switch agent {
        case "claude":
            guard let path = transcriptPath, path.hasSuffix(".jsonl") else { return nil }
            let url = URL(fileURLWithPath: path)
            let model = Transcript.lastModel(url)
            let branch = Transcript.head(url).branch
            guard model != nil || branch != nil else { return nil }
            return Details(model: model, branch: branch)
        case CodexHistory.agent:
            guard !id.isEmpty else { return nil }
            let row = CodexHistory.details(forThread: id, db: db)
            let hooked = transcriptPath.flatMap { $0.hasSuffix(".jsonl") ? $0 : nil }
            let metas = [CodexHistory.rolloutMeta(path: hooked), CodexHistory.rolloutMeta(path: row?.rollout)]
            let originator = metas.lazy.compactMap(\.originator).first
            let launchCwd = metas.lazy.compactMap(\.launchCwd).first
            let branch = CodexHistory.branch(forThread: id, db: db)
            guard row?.model != nil || originator != nil || launchCwd != nil || branch != nil else { return nil }
            return Details(model: row?.model, originator: originator, launchCwd: launchCwd, branch: branch)
        default:
            return nil
        }
    }
}
