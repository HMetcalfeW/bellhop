import Foundation
import Testing
@testable import Bellhop

/// The real key set of a meta file, as Claude Code writes it.
private func metaFile(model: Any? = "claude-haiku-5-5", effort: Any? = NSNull(),
                      extra: [String: Any] = [:]) -> [String: Any] {
    var object: [String: Any] = [
        "agentType": "Explore", "description": "Map the click timing in the island", "finished": false,
        "isBuiltIn": true, "launchedOnNamedModel": true, "pickedEffortModel": NSNull(),
        "requestNonInteractive": false, "requestShape": "foreground", "spawnDepth": 1,
        "toolUseId": "toolu_01",
    ]
    object["model"] = model ?? NSNull()
    object["effort"] = effort ?? NSNull()
    for (key, value) in extra { object[key] = value }
    return object
}

private struct MetaTree {
    let root: URL
    let transcript: String
    let session: URL
    var subagents: URL { session.appendingPathComponent("subagents") }

    init() throws {
        root = TestEnv.temporaryDirectory.appendingPathComponent("claude-meta-\(UUID().uuidString)", isDirectory: true)
        session = root.appendingPathComponent("project/session-1", isDirectory: true)
        transcript = root.appendingPathComponent("project/session-1.jsonl").path
        try FileManager.default.createDirectory(at: session.appendingPathComponent("subagents"),
                                                withIntermediateDirectories: true)
    }

    func file(_ id: String) -> URL { subagents.appendingPathComponent("agent-\(id).meta.json") }

    @discardableResult
    func write(_ id: String, _ object: Any) throws -> URL {
        let url = file(id)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    func read(_ id: String) -> ClaudeSubagentMeta.Info? {
        ClaudeSubagentMeta.read(transcriptPath: transcript, agentID: id)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct ClaudeSubagentMetaTests {
    @Test func readsTheModelAndAnEffortSetToAString() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(model: "claude-haiku-5-5", effort: "high"))
        #expect(tree.read("a1") == .init(model: "claude-haiku-5-5", effort: "high"))
    }

    @Test func aNullEffortLeavesOnlyTheModel() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile())
        #expect(tree.read("a1") == .init(model: "claude-haiku-5-5", effort: nil))
    }

    @Test func nothingUsableIsNil() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(model: nil, effort: nil))
        #expect(tree.read("a1") == nil)
        #expect(tree.read("missing") == nil)
    }

    @Test func malformedAndNonObjectJSONIsNil() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try Data("{\"model\": \"claude-haiku-5-5\"".utf8).write(to: tree.file("a1"))
        #expect(tree.read("a1") == nil)
        try Data().write(to: tree.file("a2"))
        #expect(tree.read("a2") == nil)
        try tree.write("a3", ["claude-haiku-5-5", "high"])
        #expect(tree.read("a3") == nil)
    }

    @Test func wrongTypesAreIgnoredPerKey() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(model: 5, effort: ["level": "high"]))
        #expect(tree.read("a1") == nil)
        try tree.write("a2", metaFile(model: 5, effort: "high"))
        #expect(tree.read("a2") == .init(model: nil, effort: "high"))
        try tree.write("a3", metaFile(model: "claude-haiku-5-5", effort: 3))
        #expect(tree.read("a3") == .init(model: "claude-haiku-5-5", effort: nil))
    }

    @Test func oddOrOverlongValuesAreDropped() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        let overlongModel = String(repeating: "m", count: ClaudeSubagentMeta.maxModelLength + 1)
        let overlongEffort = String(repeating: "e", count: ClaudeSubagentMeta.maxEffortLength + 1)
        for (index, model) in ["", "<synthetic>", "two words", "line\nbreak", "esc\u{1b}[31m", overlongModel].enumerated() {
            try tree.write("m\(index)", metaFile(model: model, effort: "low"))
            #expect(tree.read("m\(index)") == .init(model: nil, effort: "low"), "model \(index)")
        }
        for (index, effort) in ["", "very high!", "a/b", "hi\nlow", overlongEffort].enumerated() {
            try tree.write("e\(index)", metaFile(effort: effort))
            #expect(tree.read("e\(index)") == .init(model: "claude-haiku-5-5", effort: nil), "effort \(index)")
        }
        let longestModel = String(repeating: "m", count: ClaudeSubagentMeta.maxModelLength)
        try tree.write("edge", metaFile(model: longestModel, effort: String(repeating: "e", count: 16)))
        #expect(tree.read("edge") == .init(model: longestModel, effort: String(repeating: "e", count: 16)))
    }

    @Test func otherKeysAreNeverReturned() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(effort: "high", extra: ["prompt": "secret instructions", "cwd": "/Users/x"]))
        let info = try #require(tree.read("a1"))
        #expect(Mirror(reflecting: info).children.count == 2)
        #expect(!"\(info)".contains("Map the click timing"))
        #expect(!"\(info)".contains("secret"))
    }

    @Test func aFileOverTheCapIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("small", metaFile(extra: ["pad": String(repeating: "x", count: 1000)]))
        #expect(tree.read("small") != nil)
        let padding = String(repeating: "x", count: ClaudeSubagentMeta.maxBytes)
        try tree.write("big", metaFile(extra: ["pad": padding]))
        #expect(try FileManager.default.attributesOfItem(atPath: tree.file("big").path)[.size] as? Int ?? 0
                > ClaudeSubagentMeta.maxBytes)
        #expect(tree.read("big") == nil)
    }

    @Test func aSymlinkedMetaFileIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        let elsewhere = tree.root.appendingPathComponent("elsewhere.json")
        try JSONSerialization.data(withJSONObject: metaFile(model: "claude-opus-5-5")).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: tree.file("a1"), withDestinationURL: elsewhere)
        #expect(tree.read("a1") == nil)
    }

    @Test func aSymlinkedSubagentsDirectoryIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        let other = tree.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: metaFile(model: "claude-opus-5-5"))
            .write(to: other.appendingPathComponent("agent-a1.meta.json"))
        try FileManager.default.removeItem(at: tree.subagents)
        try FileManager.default.createSymbolicLink(at: tree.subagents, withDestinationURL: other)
        #expect(tree.read("a1") == nil)
    }

    @Test func aSymlinkedSessionDirectoryStillResolvesToItself() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(effort: "high"))
        // The resolved path equals the resolved session directory plus the expected tail, so a
        // directory reached through a link (or a /var versus /private/var spelling) still reads.
        let link = tree.root.appendingPathComponent("project/linked-session")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tree.session)
        let linkedTranscript = tree.root.appendingPathComponent("project/linked-session.jsonl").path
        #expect(ClaudeSubagentMeta.read(transcriptPath: linkedTranscript, agentID: "a1")?.effort == "high")
    }

    @Test func anAgentIDThatCouldLeaveTheDirectoryIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile())
        // `agent-x/../../evil` steps out of `subagents` through a real directory to a file that exists.
        try FileManager.default.createDirectory(at: tree.subagents.appendingPathComponent("agent-x"),
                                                withIntermediateDirectories: true)
        let outside = tree.session.appendingPathComponent("evil.meta.json")
        try JSONSerialization.data(withJSONObject: metaFile(model: "claude-opus-5-5")).write(to: outside)
        #expect(FileManager.default.fileExists(atPath: tree.subagents.path + "/agent-x/../../evil.meta.json"))
        for id in ["x/../../evil", "x/..", "a/b", "a1/", "a.1", "", "a b", "a\u{0}", String(repeating: "a", count: 65)] {
            #expect(tree.read(id) == nil, "id \(id.debugDescription)")
            #expect(!ClaudeSubagentMeta.validID(id), "id \(id.debugDescription)")
        }
        #expect(tree.read("a1") != nil)
        #expect(ClaudeSubagentMeta.validID("agent_1-X"))
        #expect(ClaudeSubagentMeta.validID(String(repeating: "a", count: 64)))
    }

    @Test func theTranscriptPathMustBeAbsoluteAndEndInJsonl() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile())
        let relative = String(tree.transcript.dropFirst())
        #expect(ClaudeSubagentMeta.read(transcriptPath: relative, agentID: "a1") == nil)
        #expect(ClaudeSubagentMeta.read(transcriptPath: tree.session.path, agentID: "a1") == nil)
        #expect(ClaudeSubagentMeta.read(transcriptPath: tree.transcript + ".txt", agentID: "a1") == nil)
        #expect(ClaudeSubagentMeta.read(transcriptPath: "", agentID: "a1") == nil)
        #expect(ClaudeSubagentMeta.read(transcriptPath: tree.transcript, agentID: "a1") != nil)
    }

    @Test func aDirectoryWhereTheFileShouldBeIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try FileManager.default.createDirectory(at: tree.file("a1"), withIntermediateDirectories: true)
        #expect(tree.read("a1") == nil)
    }

    @Test func aHardLinkedMetaFileIsRefused() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        let original = tree.root.appendingPathComponent("original.json")
        try JSONSerialization.data(withJSONObject: metaFile(model: "claude-opus-5-5")).write(to: original)
        try FileManager.default.linkItem(at: original, to: tree.file("a1"))
        #expect(tree.read("a1") == nil)
        try tree.write("a2", metaFile())
        #expect(tree.read("a2") != nil)
    }

    @Test func theSameDirectoryReadsWhicheverWayTheTempPrefixIsSpelled() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        try tree.write("a1", metaFile(effort: "high"))
        // macOS keeps temp directories under /var, which is a link to /private/var.
        let spelled = tree.transcript
        let other = spelled.hasPrefix("/private/") ? String(spelled.dropFirst("/private".count))
            : "/private" + spelled
        #expect(ClaudeSubagentMeta.read(transcriptPath: spelled, agentID: "a1")?.effort == "high")
        if FileManager.default.fileExists(atPath: other) {
            #expect(ClaudeSubagentMeta.read(transcriptPath: other, agentID: "a1")?.effort == "high")
        }
    }

    @Test func aFIFOIsRefusedWithoutBlocking() throws {
        let tree = try MetaTree()
        defer { tree.remove() }
        let path = tree.file("a1").path
        try #require(mkfifo(path, 0o600) == 0)
        // Every open is non-blocking and a writer already holds the pipe with JSON written, so a
        // blocking read would hang here. The regular-file check is not the only thing that refuses a
        // FIFO: a second descriptor reads nothing from it, so this guards against a hang, not that check.
        let writer = open(path, O_RDWR | O_NONBLOCK)
        try #require(writer >= 0)
        defer { close(writer) }
        let json = try JSONSerialization.data(withJSONObject: metaFile(model: "claude-opus-5-5"))
        try #require(json.withUnsafeBytes { write(writer, $0.baseAddress, json.count) } == json.count)
        #expect(tree.read("a1") == nil)
    }
}
