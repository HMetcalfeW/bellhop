import BellhopSupport
import Darwin
import Foundation

/// `bellhop-hook notify`: publishes one level-triggered `bellhop.external.v1` snapshot
/// (either a single notice or `--clear` with `notices: []`) to Bellhop's `external.sock`.
enum ExternalNotify {
    static var socketPath: String {
        let support = Installer.home.appendingPathComponent("Library/Application Support/Bellhop", isDirectory: true)
        return SocketPaths.externalSocket(in: support).path
    }

    static func run(_ arguments: ArraySlice<String>) -> Int32 {
        // Ignore SIGPIPE before writing to stdout/stderr or external.sock so closed pipes fail cleanly.
        signal(SIGPIPE, SIG_IGN)

        let nowUnix = Int64(Date().timeIntervalSince1970)
        let command: ExternalNotifyCLI.Command
        switch ExternalNotifyCLI.parse(arguments, nowUnix: nowUnix) {
        case .success(.help):
            print(ExternalNotifyCLI.usageText)
            fflush(stdout)
            return 0
        case .success(.send(let parsed)):
            command = parsed
        case .failure(let error):
            return fail(error.message)
        }

        guard let address = UnixSocketAddress(path: socketPath) else {
            return fail("external.sock path exceeds the Unix socket path limit")
        }

        // Bound the whole socket exchange with SIGALRM exiting 124 so a stalled peer can never
        // hang a calling script, unblocking SIGALRM first in case a parent masked it.
        signal(SIGALRM) { _ in _exit(124) }
        var alarmMask = sigset_t()
        _ = sigemptyset(&alarmMask)
        _ = sigaddset(&alarmMask, SIGALRM)
        _ = sigprocmask(SIG_UNBLOCK, &alarmMask, nil)
        alarm(UInt32(command.timeoutSeconds))
        defer { alarm(0) }

        let fd: Int32
        switch connectSocket(to: address) {
        case .success(let connected):
            fd = connected
        case .failure(let failure):
            alarm(0)
            return fail(failure.message)
        }
        defer { close(fd) }

        let result = ExternalNotifyCLI.exchange(fd: fd, frame: command.encodedFrame)
        alarm(0)

        switch result {
        case .success:
            return 0
        case .failure(let failure):
            return fail(failure.message)
        }
    }

    private enum ConnectFailure: Error {
        case create(Int32)
        case configure(Int32)
        case connect(Int32)

        var message: String {
            switch self {
            case .create(let code):
                return "could not create Unix socket (\(posixError(code)))"
            case .configure(let code):
                return "could not configure Unix socket (\(posixError(code)))"
            case .connect(let code):
                return "could not connect to external.sock (\(posixError(code)))"
            }
        }
    }

    /// Opens and connects a fresh `AF_UNIX` stream socket. On `EINTR`, `connect(2)` leaves the
    /// descriptor's connection state unspecified in POSIX, so the interrupted descriptor is
    /// closed and retried on a new socket until the active `SIGALRM` deadline fires.
    private static func connectSocket(to address: UnixSocketAddress) -> Result<Int32, ConnectFailure> {
        while true {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                return .failure(.create(errno))
            }
            guard UnixSocketIO.setCloseOnExec(fd), UnixSocketIO.setNoSigPipe(fd) else {
                let code = errno
                close(fd)
                return .failure(.configure(code))
            }
            if address.connect(fd) == 0 {
                return .success(fd)
            }
            let code = errno
            close(fd)
            if code == EINTR {
                continue
            }
            return .failure(.connect(code))
        }
    }

    private static func posixError(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let rc = buffer.withUnsafeMutableBufferPointer { ptr in
            strerror_r(code, ptr.baseAddress, ptr.count)
        }
        buffer[buffer.count - 1] = 0
        guard rc == 0 || buffer[0] != 0 else {
            return "errno \(code)"
        }
        let clean = UnicodeSanitizer.filter(String(cString: buffer))
        return clean.isEmpty ? "errno \(code)" : clean
    }

    private static func fail(_ message: String) -> Int32 {
        let clean = UnicodeSanitizer.filter(message)
        try? FileHandle.standardError.write(contentsOf: Data("bellhop-hook notify: \(clean)\n".utf8))
        return 1
    }
}
