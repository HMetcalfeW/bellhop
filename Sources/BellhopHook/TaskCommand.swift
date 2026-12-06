import BellhopSupport
import Darwin
import Foundation

enum TaskCommand {
    static func run(_ args: ArraySlice<String>) -> Int32 {
        guard args.count == 1, let token = args.first, let id = UUID(uuidString: token) else {
            return fail("Invalid launch request.")
        }
        let spec: TaskLaunch
        do {
            spec = try TaskLaunch.consume(id, in: supportDir.appendingPathComponent("launch", isDirectory: true))
        } catch TaskLaunch.Failure.folder {
            return fail("The selected folder is unavailable.")
        } catch TaskLaunch.Failure.prompt {
            return fail("The prompt is invalid.")
        } catch {
            return fail("The launch request expired, was already used, or could not be read.")
        }
        guard let binary = binary(for: spec.harness) else {
            return fail("\(spec.harness.name) CLI not found. Install it or add it to your terminal’s PATH.")
        }
        guard chdir(spec.cwd) == 0 else { return fail("Could not open the selected folder.") }
        var argv = spec.arguments.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { return fail("Could not prepare the prompt.") }
        argv.append(nil)
        execv(binary, &argv)
        return fail("Could not start \(spec.harness.name): \(String(cString: strerror(errno))).")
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
