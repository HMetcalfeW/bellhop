import Foundation

/// What Claude Code records about a subagent when it starts: the file next to the session
/// transcript, `<session>/subagents/agent-<id>.meta.json`. The format is undocumented, so every
/// failure is silent and only two values are ever kept: the model id and the effort.
enum ClaudeSubagentMeta {
    struct Info: Equatable {
        var model: String?
        var effort: String?
    }

    static let maxBytes = 64 * 1024
    static let maxModelLength = 100
    static let maxEffortLength = 16

    /// The model and effort for subagent `agentID` of the session whose transcript is
    /// `transcriptPath`, or nil when there is no such file, it is not what it should be, or it
    /// holds neither value. The file is read only at its exact expected location: a symlink
    /// anywhere under the session directory, a special file or a big file is refused, because
    /// another process of the user could have put it there.
    static func read(transcriptPath: String, agentID: String) -> Info? {
        guard transcriptPath.hasPrefix("/"), transcriptPath.hasSuffix(".jsonl"), validID(agentID) else { return nil }
        let session = String(transcriptPath.dropLast(".jsonl".count))
        let tail = "/subagents/agent-\(agentID).meta.json"
        // realpath spells a /var temp directory as /private/var, the same way the descriptor check
        // below does; both sides of the comparison go through it.
        guard let resolved = realPath(session + tail), let resolvedSession = realPath(session),
              resolved == resolvedSession + tail, let data = contents(of: resolved) else { return nil }
        return parse(data)
    }

    private static func realPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return nil }
        return String(cString: buffer)
    }

    static func validID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && isWord(id)
    }

    static func parse(_ data: Data) -> Info? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let info = Info(model: (object["model"] as? String).flatMap(cleanModel),
                        effort: (object["effort"] as? String).flatMap(cleanEffort))
        return info.model == nil && info.effort == nil ? nil : info
    }

    /// Opens `path`, already resolved, and checks on the descriptor that it names that exact file and
    /// is a single-link regular file: a hard link is another name for a file that may be elsewhere.
    private static func contents(of path: String) -> Data? {
        // The resolved-path equality in `read` already refuses a symlink; O_NOFOLLOW and the F_GETPATH
        // comparison only matter if the path is swapped between that check and this open.
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        var named = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= maxBytes,
              fcntl(fd, F_GETPATH, &named) == 0, String(cString: named) == path,
              let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else { return nil }
        return data
    }

    /// A model id is one word of printable ASCII; anything else (prose, a placeholder such as
    /// `<synthetic>`) is not shown. Codex worker models pass through it too.
    static func cleanModel(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= maxModelLength, !value.hasPrefix("<"),
              value.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
        return value
    }

    private static func cleanEffort(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= maxEffortLength, isWord(value) else { return nil }
        return value
    }

    /// Only `[A-Za-z0-9_-]`: no separator, dot or space.
    private static func isWord(_ value: String) -> Bool {
        value.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D
        }
    }
}
