import Darwin
import Foundation

/// Starts external programs and reports their results without waiting on the caller’s thread.
enum Run {
    /// Launches the executable and delivers its exit status and combined stdout and stderr on
    /// the requested queue when the process exits. Returns false if it could not start.
    @discardableResult
    static func detached(_ executable: String, _ args: [String], queue: DispatchQueue = .main,
                         completion: ((Int32, String) -> Void)? = nil) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice

        do {
            let capture = try makeCapture()
            process.standardOutput = capture.writer
            process.standardError = capture.writer
            process.terminationHandler = { finished in
                let status = finished.terminationStatus
                let text = capturedText(from: capture.reader)
                queue.async { completion?(status, text) }
            }
            try process.run()
            try? capture.writer.close()
            return true
        } catch {
            NSLog("Bellhop: could not start \(executable): \(error)")
            queue.async { completion?(-1, "") }
            return false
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

    private static func capturedText(from reader: FileHandle) -> String {
        do {
            // Snapshot the size before reading, in case a descendant is still writing.
            let size = try reader.seekToEnd()
            guard size > 0 else { return "" }
            try reader.seek(toOffset: 0)
            let data = try reader.read(upToCount: Int(clamping: size)) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch {
            NSLog("Bellhop: could not read process output: \(error)")
            return ""
        }
    }
}
