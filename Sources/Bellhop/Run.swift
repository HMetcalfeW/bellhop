import Foundation

/// The one way Bellhop starts an external program. Nothing here blocks the calling thread:
/// the process is launched and a termination handler reports back.
enum Run {
    /// Launches `executable` and returns at once. When the process ends, `completion` gets the exit
    /// status and the combined stdout and stderr, on `queue` (the main queue unless told otherwise).
    /// A launch failure (no such executable, not executable) completes with status -1 and no output.
    /// Returns whether the process was started.
    @discardableResult
    static func detached(_ executable: String, _ args: [String], queue: DispatchQueue = .main,
                         completion: ((Int32, String) -> Void)? = nil) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // The pipe is drained on its own thread so a chatty child can never fill it and stall.
        let drained = DispatchGroup()
        let output = Output()
        process.terminationHandler = { finished in
            // A grandchild that inherited the pipe can keep it open; do not wait for it forever.
            _ = drained.wait(timeout: .now() + 1)
            let status = finished.terminationStatus
            let text = output.text
            queue.async { completion?(status, text) }
        }

        drained.enter()
        do {
            try process.run()
        } catch {
            drained.leave()
            NSLog("Bellhop: could not start \(executable): \(error)")
            queue.async { completion?(-1, "") }
            return false
        }
        // Our copy of the write end must close or the reader never sees end of file.
        try? pipe.fileHandleForWriting.close()
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            output.set(reader.readDataToEndOfFile())
            drained.leave()
        }
        return true
    }

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ new: Data) {
            lock.lock()
            data = new
            lock.unlock()
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
