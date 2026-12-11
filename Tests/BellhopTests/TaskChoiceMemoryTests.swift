import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

private func memoryFile() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("bellhop-memory-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("new-task.json")
}

private func cleanup(_ file: URL) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

@Suite struct TaskChoiceMemoryTests {
    @Test func roundTripKeepsTheOtherHarnessAndNilsStayNil() {
        let file = memoryFile()
        defer { cleanup(file) }
        let memory = TaskChoiceMemory(file: file)
        #expect(memory.load().isEmpty)
        memory.save(TaskChoice(model: "opus", effort: "high"), for: .claude)
        memory.save(TaskChoice(model: "gpt-6.2-sol", effort: nil), for: .codex)
        let loaded = TaskChoiceMemory(file: file).load()
        #expect(loaded[.claude] == TaskChoice(model: "opus", effort: "high"))
        #expect(loaded[.codex] == TaskChoice(model: "gpt-6.2-sol", effort: nil))
        memory.save(TaskChoice(model: nil, effort: nil), for: .claude)
        let after = memory.load()
        #expect(after[.claude] == TaskChoice(model: nil, effort: nil))
        #expect(after[.codex]?.model == "gpt-6.2-sol")
    }

    @Test func theFileIsPrivateAndHasTheDocumentedShape() throws {
        let file = memoryFile()
        defer { cleanup(file) }
        let memory = TaskChoiceMemory(file: file)
        memory.save(TaskChoice(model: "opus", effort: "high"), for: .claude)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(json["v"] as? Int == 1)
        let claude = (json["choices"] as? [String: Any])?["claude"] as? [String: String]
        #expect(claude == ["model": "opus", "effort": "high"])
    }

    @Test func aLooserExistingFileIsTightenedAndNoTempFileIsLeft() throws {
        let file = memoryFile()
        defer { cleanup(file) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"v":1,"choices":{}}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        TaskChoiceMemory(file: file).save(TaskChoice(model: "opus", effort: nil), for: .claude)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["new-task.json"])
    }

    @Test(arguments: ["", "not json", "[]", "{}", #"{"v":2,"choices":{"claude":{"model":"opus"}}}"#,
                      #"{"v":1,"choices":"x"}"#, #"{"v":1,"choices":{"claude":{"model":7}}}"#])
    func aCorruptOrForeignFileIsEmpty(_ contents: String) throws {
        let file = memoryFile()
        defer { cleanup(file) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
        #expect(TaskChoiceMemory(file: file).load().isEmpty)
    }

    @Test func saveOverACorruptFileStartsFresh() throws {
        let file = memoryFile()
        defer { cleanup(file) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: file)
        let memory = TaskChoiceMemory(file: file)
        memory.save(TaskChoice(model: "opus", effort: nil), for: .claude)
        #expect(memory.load() == [.claude: TaskChoice(model: "opus", effort: nil)])
    }

    @Test func unknownHarnessesInTheFileAreIgnoredAndOversizedFilesAreEmpty() throws {
        let file = memoryFile()
        defer { cleanup(file) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"v":1,"choices":{"gemini":{"model":"x"},"codex":{"model":"gpt-6"}}}"#.utf8).write(to: file)
        #expect(TaskChoiceMemory(file: file).load() == [.codex: TaskChoice(model: "gpt-6", effort: nil)])
        let pad = String(repeating: "x", count: 70_000)
        try Data(#"{"v":1,"choices":{"codex":{"model":"\#(pad)"}}}"#.utf8).write(to: file)
        #expect(TaskChoiceMemory(file: file).load().isEmpty)
    }

    @Test func aRememberedModelPolicyNowHidesIsDroppedByTheCatalog() {
        let file = memoryFile()
        defer { cleanup(file) }
        let memory = TaskChoiceMemory(file: file)
        memory.save(TaskChoice(model: "opus", effort: "high"), for: .claude)
        memory.save(TaskChoice(model: "claude-opus-5-5", effort: nil), for: .claude)
        let remembered = memory.load()[.claude]?.model
        let denied = ClaudeModelSettings(model: nil, available: nil, denied: ["opus"])
        #expect(remembered != nil)
        #expect(ClaudeModelCatalog.allowsCustom(remembered ?? "", settings: denied) == false)
        #expect(!ClaudeModelCatalog.options(denied, custom: nil).models.contains { $0.id == remembered })
        let allowList = ClaudeModelSettings(model: nil, available: ["sonnet"], denied: [])
        #expect(ClaudeModelCatalog.allowsCustom(remembered ?? "", settings: allowList) == false)
        #expect(ClaudeModelCatalog.allowsCustom(remembered ?? "", settings: ClaudeModelSettings()) == true)
    }
}
