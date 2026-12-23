import Foundation
import Testing

/// Shell for a fixture child that has to keep running until its test is done with it.
///
/// A run that is killed or crashes never ends its children, so the child watches the test process itself
/// and ends once that is gone. It looks every 20 ms, so a reused pid would need the whole pid range to be
/// handed out between two looks. There is no deadline: while the test process lives, only `release` or a
/// signal ends the child, however slow the machine is. The pid is written into the script, because
/// `$PPID` would be wrong for a grandchild or a child that is orphaned on purpose. No named pipe is
/// involved: a child still on its way to opening one when the test dies would block there for ever.
///
/// - Parameters:
///   - release: a shell word naming a file; the child also ends, with status 0, once that file exists.
///   - pid: the process whose end ends the child.
///   - each: a command run at every look, for a test that has to see the child still looking.
func fixtureWait(release: String? = nil, watching pid: Int32 = getpid(), each: String? = nil) -> String {
    let unreleased = release.map { " && [ ! -e \($0) ]" } ?? ""
    let beat = each.map { "\($0); " } ?? ""
    return "while kill -0 \(pid) 2>/dev/null\(unreleased); do \(beat)/bin/sleep 0.02; done"
}

@Suite struct FixtureChildTests {
    private let directory = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-fixture-child-\(UUID().uuidString)")
    private var ticks: URL { directory.appendingPathComponent("ticks") }
    private var beat: String { "echo >> '\(ticks.path)'" }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// How many times the child has looked and decided to stay.
    private var looks: Int { (try? Data(contentsOf: ticks).count) ?? 0 }

    private func child(_ script: String, _ arguments: [String] = []) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", script] + arguments
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        return child
    }

    private func waitUntil(_ condition: () -> Bool) async {
        while !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Ends a child that a failed expectation left running, and no other process.
    private func stop(_ child: Process) {
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }

    @Test func aChildStaysWhileTheWatchedProcessLivesAndEndsOnceItIsGone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The stand-in for a test process: it lives until its input is closed.
        let standIn = Process()
        let input = Pipe()
        standIn.executableURL = URL(fileURLWithPath: "/bin/cat")
        standIn.standardInput = input
        standIn.standardOutput = FileHandle.nullDevice
        try standIn.run()
        defer { try? input.fileHandleForWriting.close() }
        let waiting = try child("trap '' TERM; " + fixtureWait(watching: standIn.processIdentifier, each: beat))
        defer { stop(waiting) }

        await waitUntil { looks >= 3 || !waiting.isRunning }
        try #require(waiting.isRunning, "the child stays while the watched process lives")

        try input.fileHandleForWriting.close()
        await waitUntil { !standIn.isRunning }
        // A look already under way can add one more tick. A child that goes on adding them did not notice.
        let seen = looks
        await waitUntil { !waiting.isRunning || looks > seen + 100 }
        try #require(!waiting.isRunning, "the child is still looking after the watched process went")
        #expect(waiting.terminationStatus == 0)
    }

    @Test func aChildEndsOnItsReleaseWhileThisProcessLivesAndNotBefore() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = directory.appendingPathComponent("release")
        let waiting = try child(fixtureWait(release: "\"$1\"", each: beat), ["sh", release.path])
        defer { stop(waiting) }

        await waitUntil { looks >= 3 || !waiting.isRunning }
        try #require(waiting.isRunning, "the child stays until it is released")

        try #require(FileManager.default.createFile(atPath: release.path, contents: nil))
        await waitUntil { !waiting.isRunning }
        #expect(waiting.terminationStatus == 0)
    }
}
