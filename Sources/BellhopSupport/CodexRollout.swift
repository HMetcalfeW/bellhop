import Darwin
import Foundation

public enum CodexRollout {
    public struct SubagentMeta {
        public let id: String
        public let parentID: String
        public let rootID: String?
        public let taskName: String?
        public let nickname: String?
        public let role: String?
    }

    // Session metadata can embed the launch instructions in the same JSON record.
    public static let subagentHeaderLimit = 256 * 1024

    public static func subagentMeta(path: String?, id: String, home: URL) -> SubagentMeta? {
        guard let path, path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let directory = home.appendingPathComponent("sessions").resolvingSymlinksInPath()
        guard file.path.hasPrefix(directory.path + "/"), file.lastPathComponent.hasPrefix("rollout-"),
              file.pathExtension == "jsonl" else { return nil }
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let line = firstRolloutLine(handle),
              let value = try? JSONSerialization.jsonObject(with: line),
              let record = value as? [String: Any], record["type"] as? String == "session_meta",
              let meta = record["payload"] as? [String: Any], meta["id"] as? String == id
        else { return nil }
        let source = meta["source"] as? [String: Any]
        let subagent = source?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        let rootID = (meta["session_id"] as? String).flatMap { $0.isEmpty || $0 == id ? nil : $0 }
        let hostedParent = rootID == nil ? nil : meta["parent_thread_id"] as? String
        guard let parentID = spawn?["parent_thread_id"] as? String ?? hostedParent,
              !parentID.isEmpty, parentID != id else { return nil }
        let agentPath = meta["agent_path"] as? String ?? spawn?["agent_path"] as? String
        let nickname = meta["agent_nickname"] as? String ?? spawn?["agent_nickname"] as? String
        let role = meta["agent_role"] as? String ?? spawn?["agent_role"] as? String ?? spawn?["agent_type"] as? String
        return SubagentMeta(id: id, parentID: parentID, rootID: rootID,
                            taskName: taskName(in: agentPath),
                            nickname: nickname, role: role)
    }

    private static func taskName(in path: String?) -> String? {
        guard let path else { return nil }
        for (index, component) in path.split(separator: "/").enumerated().reversed() {
            let label = component.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = label.lowercased()
            if ["", "default", "subagent"].contains(key) || (index == 0 && key == "root") { continue }
            return label
        }
        return nil
    }

    private static func firstRolloutLine(_ handle: FileHandle) -> Data? {
        var line = Data()
        while line.count < subagentHeaderLimit {
            let nextSize = min(4096, subagentHeaderLimit - line.count)
            guard let chunk = try? handle.read(upToCount: nextSize), !chunk.isEmpty else { return nil }
            if let end = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                line.append(chunk.prefix(upTo: end))
                return line
            }
            line.append(chunk)
        }
        return nil
    }

    public static func inferredSubagent(path: String?, sessionID: String, home: URL) -> SubagentMeta? {
        guard let meta = subagentMeta(path: path, home: home), meta.belongs(to: sessionID) else { return nil }
        return meta
    }

    static func subagentMeta(path: String?, home: URL) -> SubagentMeta? {
        guard let id = rolloutThreadID(path) else { return nil }
        return subagentMeta(path: path, id: id, home: home)
    }

    public static func blocksUnclassifiedRootEvent(_ event: [String: Any], sessionID: String,
                                                   lookupPending: Bool = false) -> Bool {
        let name = event["hook_event_name"] as? String
        // A legacy worker can report the host session ID. A different rollout thread is insufficient
        // evidence to mutate that host while waiting for classification, or to end its worker runs.
        guard lookupPending || name == "SessionEnd" || name == "Interrupt",
              let id = rolloutThreadID(transcriptPath(in: event)) else { return false }
        return id.caseInsensitiveCompare(sessionID) != .orderedSame
    }

    public static func transcriptPath(in event: [String: Any]) -> String? {
        let field = event["hook_event_name"] as? String == "SubagentStop" ? "agent_transcript_path" : "transcript_path"
        return event[field] as? String
    }

    public static func rolloutThreadID(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard file.lastPathComponent.hasPrefix("rollout-"), file.pathExtension == "jsonl" else { return nil }
        let suffix = String(file.deletingPathExtension().lastPathComponent.suffix(36))
        return UUID(uuidString: suffix) == nil ? nil : suffix
    }
}

extension CodexRollout.SubagentMeta {
    func belongs(to sessionID: String) -> Bool {
        id == sessionID || (rootID ?? parentID) == sessionID
    }
}
