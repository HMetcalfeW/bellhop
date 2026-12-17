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
        let deadline = timeout == nil ? nil : DispatchWorkItem { stop(process, grace: killGrace) }

        do {
            let capture = try makeCapture()
            process.standardOutput = capture.writer
            process.standardError = discardStderr ? FileHandle.nullDevice : capture.writer
            process.terminationHandler = { finished in
                deadline?.cancel()
                let captured = capturedText(from: capture.reader, limit: outputLimit)
                let exit = finished.terminationStatus
                let status = captured.overLimit && exit == 0 ? outputTooLarge : exit
                queue.async { completion?(status, captured.text) }
            }
            try process.run()
            handle?.attach(process, grace: killGrace)
            try? capture.writer.close()
            if let deadline, let timeout {
                if let schedule { schedule.arm(timeout, deadline) }
                else { watchdog.asyncAfter(deadline: .now() + timeout, execute: deadline) }
            }
            return true
        } catch {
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

    /// Lets a caller end a process it started with `detached`: SIGTERM now, SIGKILL after the grace
    /// if the process ignored it. Safe from any thread, and a no-op once the process has exited.
    final class Handle {
        private let lock = NSLock()
        private var process: Process?
        private var grace = Run.defaultKillGrace

        func terminate() {
            lock.lock()
            let target = process
            let wait = grace
            lock.unlock()
            if let target { Run.stop(target, grace: wait) }
        }

        fileprivate func attach(_ started: Process, grace seconds: TimeInterval) {
            lock.lock()
            process = started
            grace = seconds
            lock.unlock()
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
        do {
            let reader = try FileHandle(forReadingFrom: url)
            try FileManager.default.removeItem(at: url)
            return (reader, writer)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func capturedText(from reader: FileHandle, limit: Int?) -> (text: String, overLimit: Bool) {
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
