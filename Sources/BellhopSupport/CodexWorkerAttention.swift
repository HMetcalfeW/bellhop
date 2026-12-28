import Foundation

enum WorkerAttentionKind: String, Codable, ToolAttentionContent {
    case permission, blocking

    var isPermission: Bool { self == .permission }
    var hasDetail: Bool { false }
}

package struct CodexWorkerAttention {
    private static let key = "attention"
    static let events: Set<String> = ["PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure",
                                      "UserPromptSubmit"]
    private var requests = ToolAttentionRequests<WorkerAttentionKind>()

    init() {}

    package static func legacyThreadKey(for path: String?) -> String? {
        guard let path, CodexRollout.rolloutThreadID(path) != nil else { return nil }
        return AttentionTool.digest(["transcript_path": path])
    }

    package static func legacyThread(in event: [String: Any]) -> String? {
        guard (event["agent_id"] as? String ?? "").isEmpty else { return nil }
        return legacyThreadKey(for: CodexRollout.transcriptPath(in: event))
    }

    mutating func record(_ name: String, event: [String: Any], at time: Date) {
        switch name {
        case "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure":
            let tool = AttentionTool(event, isRequest: name == "PermissionRequest", codexWorker: true)
            let blocking = tool.name == "AskUserQuestion" || tool.name == "ExitPlanMode"
            let attention: WorkerAttentionKind? = blocking ? .blocking : (tool.isRequest ? .permission : nil)
            _ = requests.apply(name, tool: tool, attention: attention, from: nil,
                               thread: Self.legacyThread(in: event), at: time)
        case "UserPromptSubmit":
            requests.clearRequests(from: nil, at: time)
        default:
            break
        }
    }

    package func restore<Content>(into requests: inout ToolAttentionRequests<Content>, after cutoff: Date,
                                  latestTool: AttentionTool?, present: (AttentionTool, Bool) -> Content) {
        let visibleTool = latestTool.flatMap { toolWithDetails(from: $0, after: cutoff) }
        requests.restoreWorker(self.requests, after: cutoff) { tool, _ in
            present(tool, tool == visibleTool)
        }
    }

    private func toolWithDetails(from latest: AttentionTool, after cutoff: Date) -> AttentionTool? {
        let pending = requests.pending.filter { $0.at > cutoff }.compactMap(\.tool)
        // A digest can match several anonymous calls. Prefer the exact signature when available.
        let exact = pending.filter { $0 == latest }
        if !exact.isEmpty { return exact.count == 1 ? exact.first : nil }
        let compatible = pending.filter { $0.canShowInput(from: latest) }
        return compatible.count == 1 ? compatible.first : nil
    }

    static func snapshot(in fields: [String: Any], through time: Date) -> Self? {
        guard let value = fields[key] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: value),
              let requests = try? JSONDecoder().decode(ToolAttentionRequests<WorkerAttentionKind>.self, from: data),
              requests.isWorkerState(through: time) else { return nil }
        var saved = Self()
        saved.requests = requests
        return saved
    }

    func save(in fields: inout [String: Any]) throws {
        let bytes = try JSONEncoder().encode(requests)
        fields[Self.key] = try JSONSerialization.jsonObject(with: bytes)
    }
}
