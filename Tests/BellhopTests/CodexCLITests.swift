import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// A throwaway home directory plus stand-in system bin directories, so the lookup order can be
/// tested with fakes. Nothing here reads or writes the real home or /opt/homebrew.
private final class CodexLayout {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("bellhop-cli-\(UUID().uuidString)", isDirectory: true)
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var homebrew: URL { root.appendingPathComponent("opt-homebrew-bin", isDirectory: true) }
    var usrLocal: URL { root.appendingPathComponent("usr-local-bin", isDirectory: true) }
    var systemDirs: [String] { [homebrew.path, usrLocal.path] }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func fake(_ file: URL, executable: Bool = true) -> URL {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("#!/bin/sh\n".utf8).write(to: file)
        try? FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path)
        return file
    }

    func inHome(_ path: String) -> URL { home.appendingPathComponent(path).appendingPathComponent("codex") }

    @discardableResult
    func bundled(_ extensions: String, version: String, executable: Bool = true) -> URL {
        fake(home.appendingPathComponent(extensions)
            .appendingPathComponent("openai.chatgpt-\(version)-darwin-arm64/bin/darwin-arm64/codex"), executable: executable)
    }

    func resolve(_ env: [String: String] = [:]) -> CodexLocator.Found? {
        CodexLocator.resolve(environment: env, home: home, systemBinDirs: systemDirs)
    }
}

@Suite struct CodexLookupOrderTests {
    @Test func nothingInstalledFindsNothing() {
        #expect(CodexLayout().resolve() == nil)
    }

    @Test func theOrderIsEnvironmentThenSystemThenHomeThenExtensions() {
        let l = CodexLayout()
        let env = l.fake(l.root.appendingPathComponent("elsewhere/my-codex"))
        let ordered: [(URL, String)] = [
            (env, "BELLHOP_CODEX"),
            (l.fake(l.homebrew.appendingPathComponent("codex")), l.homebrew.path),
            (l.fake(l.usrLocal.appendingPathComponent("codex")), l.usrLocal.path),
            (l.fake(l.inHome(".local/bin")), l.home.appendingPathComponent(".local/bin").path),
            (l.fake(l.inHome(".npm-global/bin")), l.home.appendingPathComponent(".npm-global/bin").path),
            (l.fake(l.inHome(".bun/bin")), l.home.appendingPathComponent(".bun/bin").path),
            (l.bundled(".vscode/extensions", version: "26.9.1"), "VS Code extension"),
            (l.bundled(".cursor/extensions", version: "26.9.1"), "Cursor extension"),
        ]
        let environment = ["BELLHOP_CODEX": env.path]
        // Remove the front-runner each round: the next candidate must take over, in this order.
        for (index, (url, source)) in ordered.enumerated() {
            let found = l.resolve(environment)
            #expect(found?.url.path == url.path, "round \(index)")
            #expect(found?.source == source, "round \(index)")
            try? FileManager.default.removeItem(at: url)
        }
        #expect(l.resolve(environment) == nil)
    }

    @Test func aNonExecutableCandidateIsSkipped() {
        let l = CodexLayout()
        l.fake(l.homebrew.appendingPathComponent("codex"), executable: false)
        let usrLocal = l.fake(l.usrLocal.appendingPathComponent("codex"))
        #expect(l.resolve()?.url.path == usrLocal.path)

        let l2 = CodexLayout()
        l2.fake(l2.inHome(".local/bin"), executable: false)
        let bundled = l2.bundled(".vscode/extensions", version: "1.0.0")
        #expect(l2.resolve()?.url.path == bundled.path)
        #expect(l2.resolve()?.source == "VS Code extension")

        let l3 = CodexLayout()
        l3.fake(l3.inHome(".bun/bin"), executable: false)
        l3.bundled(".vscode/extensions", version: "1.0.0", executable: false)
        #expect(l3.resolve() == nil)
    }

    @Test func theEnvironmentOverrideWinsOverAnInstall() {
        let l = CodexLayout()
        l.fake(l.homebrew.appendingPathComponent("codex"))
        let mine = l.fake(l.root.appendingPathComponent("custom dir/codex"))
        let found = l.resolve(["BELLHOP_CODEX": mine.path])
        #expect(found?.url.path == mine.path)
        #expect(found?.source == "BELLHOP_CODEX")
    }

    @Test func aBrokenOrEmptyOverrideFallsThrough() {
        let l = CodexLayout()
        let installed = l.fake(l.homebrew.appendingPathComponent("codex"))
        for value in ["", l.root.appendingPathComponent("missing").path, l.fake(l.root.appendingPathComponent("plain"), executable: false).path] {
            #expect(l.resolve(["BELLHOP_CODEX": value])?.url.path == installed.path, "value \(value)")
        }
    }

    @Test func theNewestExtensionWinsAndVSCodeBeatsCursor() {
        let l = CodexLayout()
        l.bundled(".vscode/extensions", version: "26.9.1")
        let newest = l.bundled(".vscode/extensions", version: "26.10.0")
        l.bundled(".cursor/extensions", version: "99.0.0")
        #expect(l.resolve()?.url.path == newest.path)

        let l2 = CodexLayout()
        l2.bundled(".cursor/extensions", version: "26.9.1")
        let cursorNewest = l2.bundled(".cursor/extensions", version: "26.10.0")
        #expect(l2.resolve()?.url.path == cursorNewest.path)
        #expect(l2.resolve()?.source == "Cursor extension")
    }

    @Test func theJumperKeepsItsExtensionLookup() {
        let l = CodexLayout()
        let url = l.bundled(".vscode/extensions", version: "26.9.1")
        #expect(Jumper.codexBinary(extensions: l.home.appendingPathComponent(".vscode/extensions"))?.path == url.path)
    }
}

@Suite struct CodexOriginTests {
    @Test func nilOriginatorIsUnknown() {
        #expect(CodexOrigin(originator: nil) == .unknown)
    }

    @Test func theSourceColumnIsNotConsulted() {
        let f = CodexFixture()
        f.thread("v", title: "V", ms: 4)
        f.thread("c", title: "C", ms: 3)
        f.exec("UPDATE threads SET source = 'vscode' WHERE id = 'v'")
        f.exec("UPDATE threads SET source = 'cli' WHERE id = 'c'")
        f.close()
        let origins = Dictionary(uniqueKeysWithValues: CodexHistory.load(db: f.db).map { ($0.id, $0.origin) })
        #expect(origins == ["v": .unknown, "c": .unknown])  // no rollout, so nothing to go on; see ModelHarnessTests
    }

    @Test func aDatabaseWithoutASourceColumnStillListsItsThreads() {
        let f = CodexFixture(schema: """
            CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT,
              cwd TEXT, updated_at_ms INTEGER, updated_at INTEGER, archived INTEGER NOT NULL DEFAULT 0)
            """)
        f.thread("a", title: "A", ms: 1)
        f.close()
        let rows = CodexHistory.load(db: f.db)
        #expect(rows.map(\.id) == ["a"])
        #expect(rows.first?.origin == .unknown)
    }

    @Test func aClaudeEntryHasNoOrigin() {
        #expect(HistoryEntry(id: "ab", cwd: "/w", title: "t", lastActive: t0).origin == .unknown)
    }
}

private func past(_ origin: CodexOrigin, id: String = "019a-b", cwd: String = "/work/app") -> HistoryEntry {
    HistoryEntry(id: id, agent: "codex", cwd: cwd, title: "t", lastActive: t0, origin: origin)
}

@Suite struct CodexResumeByOriginTests {
    private let codex = URL(fileURLWithPath: "/opt/homebrew/bin/codex")

    private func recorder(handler: Bool, binary: Bool) -> JumpRecorder {
        let rec = JumpRecorder()
        if handler { rec.handlers = ["vscode"] }
        if binary { rec.codex = codex }
        return rec
    }

    private func opensTerminal(_ rec: JumpRecorder, containing command: String) -> Bool {
        rec.urls.isEmpty && rec.runs.count == 1 && rec.runs[0].args[1].contains(command)
    }

    @Test(arguments: [true, false])
    func aCLIThreadResumesInTerminalWhetherOrNotVSCodeIsInstalled(_ handler: Bool) {
        let rec = recorder(handler: handler, binary: true)
        Jumper.resume(past(.cli), io: rec.io)
        #expect(opensTerminal(rec, containing: "cd -- '/work/app' && '/opt/homebrew/bin/codex' resume 019a-b"))
    }

    @Test(arguments: [true, false])
    func aVSCodeThreadResumesInTerminalNotTheExtension(_ handler: Bool) {
        let rec = recorder(handler: handler, binary: true)
        Jumper.resume(past(.vscode, cwd: "/work/my app"), io: rec.io)
        #expect(opensTerminal(rec, containing: "cd -- '/work/my app' && '/opt/homebrew/bin/codex' resume 019a-b"))
        #expect(rec.apps.isEmpty)
    }

    @Test func aVSCodeThreadWithNoBinaryIsReportedAndNeverOpensTheExtension() {
        let rec = recorder(handler: true, binary: false)
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past(.vscode), io: rec.io) { outcomes.append($0) }
        #expect(rec.untouched)
        #expect(outcomes == [.codexCommandMissing])
    }

    @Test func anUnknownOriginResumesInTerminalWhenACodexBinaryExistsEvenWithAHandler() {
        let rec = recorder(handler: true, binary: true)
        Jumper.resume(past(.unknown), io: rec.io)
        #expect(opensTerminal(rec, containing: "'/opt/homebrew/bin/codex' resume 019a-b"))
    }

    @Test func anUnknownOriginWithAHandlerButNoBinaryIsReportedNotSentToVSCode() {
        let rec = recorder(handler: true, binary: false)
        var outcomes: [JumpIssue?] = []
        Jumper.resume(past(.unknown), io: rec.io) { outcomes.append($0) }
        #expect(rec.untouched)
        #expect(outcomes == [.codexCommandMissing])
    }

    @Test func anExecThreadResumesInTerminalNotVSCode() {
        let origin = CodexOrigin(originator: "codex_exec")
        #expect(origin == .cli)
        let rec = recorder(handler: true, binary: true)
        Jumper.resume(past(origin), io: rec.io)
        #expect(opensTerminal(rec, containing: "'/opt/homebrew/bin/codex' resume 019a-b"))
    }

    @Test func anUnknownOriginWithoutAHandlerUsesTheCLI() {
        let rec = recorder(handler: false, binary: true)
        Jumper.resume(past(.unknown), io: rec.io)
        #expect(opensTerminal(rec, containing: "'/opt/homebrew/bin/codex' resume 019a-b"))
    }

    @Test func aCLIThreadWithNoBinaryLogsAndDoesNotFallBackToVSCode() {
        let rec = recorder(handler: true, binary: false)
        Jumper.resume(past(.cli), io: rec.io)
        #expect(rec.untouched)
        #expect(rec.logs.count == 1)
    }

    @Test func anUnknownOriginWithNeitherLogsAndStops() {
        let rec = recorder(handler: false, binary: false)
        Jumper.resume(past(.unknown), io: rec.io)
        #expect(rec.untouched)
        #expect(rec.logs.count == 1)
    }

    @Test func theCLICommandQuotesBothThePathAndTheDirectory() {
        let bin = URL(fileURLWithPath: "/Users/me/bin dir/it's/codex")
        let command = Jumper.codexResumeCommand(cwd: "/work/it's", id: "019a-b", codex: bin)
        #expect(command == #"cd -- '/work/it'\''s' && '/Users/me/bin dir/it'\''s/codex' resume 019a-b"#)
        #expect(Jumper.codexResumeCommand(cwd: "", id: "ab", codex: codex)
            == "cd -- '\(NSHomeDirectory())' && '/opt/homebrew/bin/codex' resume ab")
    }

    @Test func aBadIDNeverReachesTheCLI() {
        let rec = recorder(handler: false, binary: true)
        Jumper.resume(past(.cli, id: "ab;rm -rf"), io: rec.io)
        #expect(rec.untouched)
    }
}

@Suite struct CodexLiveJumpTests {
    private func codexSession(tty: String?, env: [String: String]) -> AgentSession {
        var s = AgentSession(id: "019a-b", at: t0)
        s.agent = "codex"
        s.cwd = "/work/app"
        s.tty = tty
        s.env = env
        return s
    }

    @Test func aCodexSessionWithATtyJumpsToItsTerminalNotVSCode() {
        let rec = JumpRecorder()
        rec.handlers = ["vscode"]
        var io = rec.io
        io.findLiveCodex = { _, done in
            done(.found(.init(pid: 9, tty: "ttys007", bundle: "com.googlecode.iterm2"), evidence: .exact))
        }
        Jumper.jump(to: codexSession(tty: "ttys007", env: ["TERM_PROGRAM": "iTerm.app"]), io: io)
        #expect(rec.urls.isEmpty)
        #expect(rec.runs.count == 1)
        #expect(rec.runs[0].args[1].contains("/dev/ttys007"))
        #expect(rec.runs[0].args[1].contains("iTerm"))
    }

    @Test func aLiveCodexExecSessionWithoutATUIActivatesTheTerminalNotVSCode() {
        var s = codexSession(tty: nil, env: [:])
        s.originator = "codex_exec"
        let rec = JumpRecorder()
        rec.handlers = ["vscode"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: s, io: rec.io) { outcomes.append($0) }
        #expect(rec.urls.isEmpty)
        #expect(rec.apps.map(\.bundle) == ["com.apple.Terminal"])
        #expect(outcomes == [nil])
    }

    @Test func aCodexSessionWithAnEmptyTtyAndNoRolloutDoesNotOpenTheExtension() {
        let rec = JumpRecorder()
        rec.handlers = ["vscode"]
        var outcomes: [JumpIssue?] = []
        Jumper.jump(to: codexSession(tty: "", env: [:]), io: rec.io) { outcomes.append($0) }
        #expect(outcomes == [.codexNoTerminal])
        #expect(rec.untouched)
    }
}
