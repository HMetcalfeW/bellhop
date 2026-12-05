import Foundation

/// Finds a live session's title outside the hook stream. Installed as `SessionStore.titleLookup`.
enum TitleLookup {
    /// Claude: the newest `ai-title` in the transcript (only a `.jsonl` path is read).
    /// Codex: the thread's `name`, else `title`, from Codex's state database.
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
            found = CodexHistory.title(forThread: id, db: db)
        default:
            return nil
        }
        guard let found, !found.isEmpty else { return nil }
        return found
    }
}
