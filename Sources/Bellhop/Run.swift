import Darwin
import Foundation

/// Starts external programs and reports their results without waiting on the caller’s thread.
enum Run {
    /// Launches the executable and delivers its exit status and combined stdout and stderr on
    /// the requested queue when the process exits. Returns false if it could not start.
    ///
    /// By default the child inherits the app's environment and working directory and may run
    /// forever. `environment` replaces the child's whole environment; `directory` is its working
    /// directory; `timeout` sends it SIGTERM after that many seconds and SIGKILL `killGrace` seconds
    /// after that if it is still running (the completion still arrives, with a non-zero status);
    /// `handle` lets the caller end it early the same way; `discardStderr` sends stderr to the null device instead of the
    /// captured text, so a caller that parses stdout never sees diagnostics in it. `outputLimit` is the most
    /// bytes of output the caller will read (nil: no limit). Output over it is never read into memory and never
    /// truncated: the completion gets no text and `outputTooLarge` as its status, unless the process already
    /// failed, and then its own status. `schedule` arms the
    /// `timeout` deadline (the default runs it on the watchdog queue after the delay); a test passes its
    /// own to decide when the deadline fires.
    @discardableResult
    static func detached(_ executable: String, _ args: [String], queue: DispatchQueue = .main,
                         environment: [String: String]? = nil, directory: URL? = nil,
                         timeout: TimeInterval? = nil, killGrace: TimeInterval = defaultKillGrace,
                         handle: Handle? = nil, discardStderr: Bool = false, outputLimit: Int? = nil,
                         schedule: Schedule? = nil,
                         completion: ((Int32, String) -> Void)? = nil) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }
        let deadline = timeout == nil ? nil : DispatchWorkItem { [weak process] in
            if let process { stop(process, grace: killGrace) }
        }

        var capture: (reader: FileHandle, writer: FileHandle)?
        do {
            let pipes = try makeCapture()
            capture = pipes
            process.standardOutput = pipes.writer
            process.standardError = discardStderr ? FileHandle.nullDevice : pipes.writer
            process.terminationHandler = { finished in
                deadline?.cancel()
                handle?.finish()
                let captured = capturedText(from: pipes.reader, limit: outputLimit)
                let exit = finished.terminationStatus
                let status = captured.overLimit && exit == 0 ? outputTooLarge : exit
                queue.async { completion?(status, captured.text) }
            }
            try process.run()
            try? pipes.writer.close()
            handle?.attach(process, grace: killGrace)
            if let deadline, let timeout {
                if let schedule { schedule.arm(timeout, deadline) }
                else { watchdog.asyncAfter(deadline: .now() + timeout, execute: deadline) }
            }
            return true
        } catch {
            deadline?.cancel()
            process.terminationHandler = nil
            if let capture {
                try? capture.writer.close()
                try? capture.reader.close()
            }
            handle?.finish()
            NSLog("Bellhop: could not start \(executable): \(error)")
            queue.async { completion?(-1, "") }
            return false
        }
    }

    static let defaultKillGrace: TimeInterval = 2

    /// The status a completion gets for a process that exited 0 with more output than `outputLimit`.
    static let outputTooLarge: Int32 = -2

    /// How a `timeout` deadline is armed. A struct and not a bare closure, so a trailing completion
    /// closure at a call site still binds to `completion`.
    struct Schedule {
        let arm: (TimeInterval, DispatchWorkItem) -> Void
    }

    /// Runs every timeout and SIGKILL escalation. Its own serial queue, never the main queue and
    /// never a shared global one, so a stuck process is ended on time however busy the app is.
    private static let watchdog = DispatchQueue(label: "bellhop.run.watchdog", qos: .userInitiated)

    /// Lets a caller end a process it started with `detached`: SIGTERM first, then SIGKILL after the
    /// grace if the process ignored it. Safe from any thread, before attachment, and after exit.
    final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var grace = Run.defaultKillGrace
        private var cancelled = false
        private var finished = false

        var hasAttachedProcess: Bool { lock.withLock { process != nil } }

        func terminate() { cancel() }

        func cancel() {
            let target: (Process, TimeInterval)? = lock.withLock {
                cancelled = true
                guard !finished, let current = process else { return nil }
                process = nil
                return (current, grace)
            }
            if let (current, wait) = target { Run.stop(current, grace: wait) }
        }

        fileprivate func attach(_ started: Process, grace seconds: TimeInterval) {
            let stopImmediately: Bool = lock.withLock {
                guard !finished else { return false }
                if cancelled { return true }
                process = started
                grace = seconds
                return false
            }
            if stopImmediately { Run.stop(started, grace: seconds) }
        }

        fileprivate func finish() {
            lock.withLock {
                finished = true
                process = nil
            }
        }
    }

    /// SIGTERM, then SIGKILL after `grace` seconds if the process is still there.
    fileprivate static func stop(_ process: Process, grace: TimeInterval) {
        guard process.isRunning else { return }
        process.terminate()
        watchdog.asyncAfter(deadline: .now() + grace) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Use an unlinked, owner-only file so output can be read at process exit even if a
    /// descendant still has stdout open. The reader and writer have independent offsets.
    private static func makeCapture() throws -> (reader: FileHandle, writer: FileHandle) {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-output.XXXXXX")
        var path = Array(template.path.utf8CString)
        let descriptor = mkostemp(&path, O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let writer = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let url = URL(fileURLWithPath: String(cString: path))
        var reader: FileHandle?
        do {
            let opened = try FileHandle(forReadingFrom: url)
            reader = opened
            try FileManager.default.removeItem(at: url)
            return (opened, writer)
        } catch {
            try? reader?.close()
            try? writer.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static func capturedText(from reader: FileHandle, limit: Int?) -> (text: String, overLimit: Bool) {
        defer { try? reader.close() }
        do {
            // Snapshot the size before reading, in case a descendant is still writing.
            let size = try reader.seekToEnd()
            guard size > 0 else { return ("", false) }
            if let limit, size > UInt64(max(limit, 0)) { return ("", true) }
            try reader.seek(toOffset: 0)
            let data = try reader.read(upToCount: Int(clamping: size)) ?? Data()
            return (String(decoding: data, as: UTF8.self), false)
        } catch {
            NSLog("Bellhop: could not read process output: \(error)")
            return ("", false)
        }
    }
}
