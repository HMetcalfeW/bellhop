import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

/// `Run.detached(outputLimit:)`: output over the limit is a failure and is never read into memory.
@Suite struct RunOutputLimitTests {
    private let queue = DispatchQueue(label: "bellhop.tests.run.limit")

    /// A shell command that prints `bytes` bytes of `a` and exits with `code`.
    private func printing(_ bytes: Int, exit code: Int = 0) -> [String] {
        ["-c", "head -c \(bytes) /dev/zero | tr '\\0' a; exit \(code)"]
    }

    private func result(_ args: [String], limit: Int?) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            Run.detached("/bin/sh", args, queue: queue, outputLimit: limit) { cont.resume(returning: ($0, $1)) }
        }
    }

    @Test func outputAtTheLimitIsDeliveredWhole() async {
        let at = await result(printing(1000), limit: 1000)
        #expect(at.0 == 0)
        #expect(at.1.utf8.count == 1000)
    }

    @Test func outputOneByteOverTheLimitIsAFailureWithNoText() async {
        let over = await result(printing(1001), limit: 1000)
        #expect(over.0 == Run.outputTooLarge)
        #expect(over.0 != 0)
        #expect(over.1.isEmpty, "never a truncated parse")
    }

    @Test func aProcessThatAlreadyFailedKeepsItsOwnStatus() async {
        let failed = await result(printing(5000, exit: 4), limit: 1000)
        #expect(failed.0 == 4)
        #expect(failed.1.isEmpty)
    }

    @Test func noLimitDeliversEverythingAsBefore() async {
        let big = await result(printing(200_000), limit: nil)
        #expect(big.0 == 0)
        #expect(big.1.utf8.count == 200_000)
        let none = await result(["-c", "exit 0"], limit: 0)
        #expect(none.0 == 0 && none.1.isEmpty, "no output is never over a limit of zero")
        let one = await result(printing(1), limit: 0)
        #expect(one.0 == Run.outputTooLarge)
    }

    @Test func otherCallersKeepTheirDefaults() async {
        let echoed: (Int32, String) = await withCheckedContinuation { cont in
            Run.detached("/bin/echo", ["hello"], queue: queue) { cont.resume(returning: ($0, $1)) }
        }
        #expect(echoed.0 == 0 && echoed.1 == "hello\n")
    }
}

/// The app's store runs the hook through `Run.detached` with the contract's 1 MB limit.
@Suite struct HarnessSettingsStoreLiveLimitTests {
    private func hook(_ body: String) throws -> (url: URL, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("bellhop-hook")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, dir)
    }

    private func finish(_ store: HarnessSettingsStore) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var changes = 0
            store.onChange = {
                changes += 1
                if changes == 2 { done.resume() }
            }
            store.refresh(.claude, cwd: nil)
        }
    }

    /// A snapshot padded with spaces to exactly `bytes` bytes.
    private func padded(to bytes: Int) -> String {
        let json = harnessJSON(HarnessSnapshot(harness: .claude, version: "sha256:live"))
        return json + String(repeating: " ", count: bytes - json.utf8.count)
    }

    /// The runner the app uses, run against a stand-in hook. Without its output limit the process exits 0 and
    /// the whole text is held in memory, and only the decoder's own size check would reject it later.
    @Test func theLiveRunnerRefusesMoreThanTheContractsLimitAtTheSource() async throws {
        let limit = HarnessContract.maxSnapshotBytes
        for (bytes, refused) in [(limit, false), (limit + 1, true)] {
            let (url, dir) = try hook("head -c \(bytes) /dev/zero | tr '\\0' a")
            defer { try? FileManager.default.removeItem(at: dir) }
            let (code, text): (Int32, String) = await withCheckedContinuation { cont in
                HarnessSettingsStore.liveRunner(url.path, []) { cont.resume(returning: ($0, $1)) }
            }
            if refused {
                #expect(code == Run.outputTooLarge)
                #expect(text.isEmpty, "never a truncated parse")
            } else {
                #expect(code == 0)
                #expect(text.utf8.count == limit)
            }
        }
    }

    @Test func aSnapshotAtTheContractsLimitLoadsAndOneByteMoreFails() async throws {
        let limit = HarnessContract.maxSnapshotBytes
        for (bytes, loads) in [(limit, true), (limit + 1, false)] {
            let (url, dir) = try hook("head -c \(bytes) \"$0.out\"")
            defer { try? FileManager.default.removeItem(at: dir) }
            try Data(padded(to: bytes).utf8).write(to: URL(fileURLWithPath: url.path + ".out"))
            let store = HarnessSettingsStore.live(binary: url.path)
            await finish(store)
            if loads {
                #expect(store.load(.claude) == .loaded(HarnessSnapshot(harness: .claude, version: "sha256:live")))
            } else {
                #expect(store.load(.claude) == .failed(.other))
                #expect(store.last[.claude] == nil)
            }
        }
    }
}
