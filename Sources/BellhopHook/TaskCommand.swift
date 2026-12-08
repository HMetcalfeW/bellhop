import BellhopSupport
import Darwin
import Foundation

enum TaskCommand {
    static func run(_ args: ArraySlice<String>) -> Int32 {
        guard args.count == 1, let token = args.first, let id = UUID(uuidString: token) else {
            return fail("Invalid launch request.")
        }
        let directory = supportDir.appendingPathComponent("launch", isDirectory: true)
        func report(_ receipt: TaskLaunch.Receipt, _ message: String) -> Int32 {
            TaskLaunch.acknowledge(receipt, for: id, in: directory)
            return fail(message)
        }
        let spec: TaskLaunch
        do {
            spec = try TaskLaunch.consume(id, in: directory)
        } catch TaskLaunch.Failure.folder {
            return report(.folder, "The selected folder is unavailable.")
        } catch TaskLaunch.Failure.prompt {
            return report(.prompt, "The prompt is invalid.")
        } catch TaskLaunch.Failure.invalid, TaskLaunch.Failure.expired, TaskLaunch.Failure.choice {
            return report(.request, "The launch request expired or could not be read.")
        } catch {
            return fail("The launch request expired, was already used, or could not be read.")
        }
        guard let binary = binary(for: spec.harness) else {
            return report(.missingCLI, "\(spec.harness.name) CLI not found. Install it or add it to your terminal’s PATH.")
        }
        guard chdir(spec.cwd) == 0 else { return report(.folder, "Could not open the selected folder.") }
        do {
            let child = try spawn(binary, arguments: spec.arguments)
            TaskLaunch.acknowledge(.started, for: id, in: directory)
            let status = wait(for: child)
            // The app decides on its own clock whether this was an exit right after the start.
            if status != 0 { TaskLaunch.acknowledgeExit(status, for: id, in: directory) }
            return status
        } catch {
            return report(.executable, "Could not start \(spec.harness.name): \(error.localizedDescription).")
        }
    }

    private static func spawn(_ binary: String, arguments: [String]) throws -> pid_t {
        func check(_ result: Int32) throws {
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        var argv = arguments.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)

        // Keep the shell’s foreground process group and standard streams. Forward terminal
        // interrupts to the CLI through the group and keep the launcher alive to reap it.
        var terminalSignals = sigset_t()
        sigemptyset(&terminalSignals)
        sigaddset(&terminalSignals, SIGINT)
        sigaddset(&terminalSignals, SIGQUIT)
        var originalMask = sigset_t()
        try check(pthread_sigmask(SIG_BLOCK, &terminalSignals, &originalMask))
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setsigmask(&attributes, &originalMask))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK)))
        var child: pid_t = 0
        // Preserve the shell configuration the interactive CLI expects when invoked directly.
        try check(posix_spawn(&child, binary, nil, &attributes, &argv, environ))
        return child
    }

    private static func wait(for child: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 {
            guard errno == EINTR else { return fail("Could not get the CLI’s exit status.") }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    private static func binary(for harness: TaskHarness) -> String? {
        let env = ProcessInfo.processInfo.environment
        let home = Installer.home
        let system = (env["BELLHOP_HOME"] ?? "").isEmpty ? CodexInstaller.systemBinDirs : []
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let fm = FileManager.default
        let executable: (String) -> Bool = { candidate in
            let url = URL(fileURLWithPath: candidate).resolvingSymlinksInPath()
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && fm.isExecutableFile(atPath: candidate)
        }
        let search = path.map { ($0 as NSString).appendingPathComponent(harness.rawValue) }
        if let candidate = search.first(where: executable) { return candidate }
        switch harness {
        case .claude:
            return ([home.appendingPathComponent(".local/bin").path] + system)
                .map { ($0 as NSString).appendingPathComponent("claude") }.first(where: executable)
        case .codex:
            let absolute = env.filter { $0.key != "BELLHOP_CODEX" || $0.value.hasPrefix("/") }
            let located = CodexInstaller.locateCodex(environment: absolute, home: home, systemBinDirs: system,
                                                    isExecutable: executable)?.url.path
            return located.flatMap { executable($0) ? $0 : nil }
        }
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("Bellhop: \(message)\n".utf8))
        return 1
    }
}
