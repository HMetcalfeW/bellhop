import Foundation

/// Finds `codex`, from a CLI install or the VS Code or Cursor extension. A GUI app does not inherit the
/// shell PATH, so install locations are spelled out.
public enum CodexLocator {
    public struct Found: Equatable {
        public let url: URL
        /// Which rule matched: "BELLHOP_CODEX", a directory, or "VS Code extension" / "Cursor extension".
        public let source: String
    }

    public static let overrideVariable = "BELLHOP_CODEX"
    public static let systemBinDirs = ["/opt/homebrew/bin", "/usr/local/bin"]
    /// Relative to the home directory, after the system directories.
    public static let homeBinDirs = [".local/bin", ".npm-global/bin", ".bun/bin"]
    static let extensionDirs: [(name: String, path: String)] = [
        ("VS Code extension", ".vscode/extensions"), ("Cursor extension", ".cursor/extensions"),
    ]

    /// The first executable in this order: `$BELLHOP_CODEX`, the system and home bin
    /// directories, then the VS Code extension's newest bundled codex, then Cursor's.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        systemBinDirs: [String] = CodexLocator.systemBinDirs,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> Found? {
        if let custom = environment[overrideVariable], !custom.isEmpty, isExecutable(custom) {
            return Found(url: URL(fileURLWithPath: custom), source: overrideVariable)
        }
        let dirs = systemBinDirs + homeBinDirs.map { home.appendingPathComponent($0).path }
        for dir in dirs {
            let path = (dir as NSString).appendingPathComponent("codex")
            if isExecutable(path) { return Found(url: URL(fileURLWithPath: path), source: dir) }
        }
        for (name, path) in extensionDirs {
            let root = home.appendingPathComponent(path, isDirectory: true)
            if let url = bundled(in: root) { return Found(url: url, source: name) }
        }
        return nil
    }

    /// None under `BELLHOP_HOME`: a redirected home is a sandboxed run, so the machine's installs stay out.
    /// Only the hook uses this. The app always searches `systemBinDirs`.
    public static func systemBinDirs(forHook environment: [String: String]) -> [String] {
        (environment["BELLHOP_HOME"] ?? "").isEmpty ? systemBinDirs : []
    }

    /// The newest executable one in the `openai.chatgpt-*` extensions, by number, so 26.10 beats 26.9.
    public static func bundled(in extensions: URL) -> URL? {
        let fm = FileManager.default
        let prefix = "openai.chatgpt-"
        let dirs = ((try? fm.contentsOfDirectory(atPath: extensions.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }
            .sorted { versionLess(String($0.dropFirst(prefix.count)), String($1.dropFirst(prefix.count))) }
        for dir in dirs.reversed() {
            let bin = extensions.appendingPathComponent(dir).appendingPathComponent("bin", isDirectory: true)
            for arch in ((try? fm.contentsOfDirectory(atPath: bin.path)) ?? []).sorted() {
                let candidate = bin.appendingPathComponent(arch).appendingPathComponent("codex")
                if fm.isExecutableFile(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    /// Numeric comparison of the leading dotted number ("26.1201.41126-darwin-arm64"), name order as tiebreak.
    public static func versionLess(_ a: String, _ b: String) -> Bool {
        func numbers(_ s: String) -> [Int] {
            s.prefix { $0.isNumber || $0 == "." }.split(separator: ".").compactMap { Int($0) }
        }
        let (x, y) = (numbers(a), numbers(b))
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p < q }
        }
        return a < b
    }
}
