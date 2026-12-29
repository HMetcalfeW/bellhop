import BellhopSupport
import Darwin
import Foundation

/// `bellhop-hook harness-config write '<JSON request>'`: one guarded change to a harness's settings.
///
/// `HarnessWriteGuard.plan` decides the edit from a fresh read and `permits` checks it again before any
/// byte moves. A request carries no path. File text, Codex replies, secrets and Codex's error text (it
/// can quote the config) are never printed. A result holds only a status, a reason, fixed phrases, the
/// file's name and version, and the overriding layer and value.
///
///   stdout  the result; nothing for exit 2
///   stderr  one fixed line for `failed`, `backupFailed` or exit 2
///   exit    0 written or already so (`ok`, `overridden`); 1 refused or failed, with nothing written
///           unless it is `failed` after a Codex write was sent; 2 not exactly one argument
///
/// Claude's file is edited as text, changing only the one value, and checked by parse before it is
/// replaced. Codex's is written only through its app-server, which keeps comments and validates values.
enum HarnessConfigWrite {
    /// The whole Codex exchange, handshake included.
    static let codexLimit: TimeInterval = 20

    /// A result and the one fixed line that explains a failure; `note` is nil for every other status.
    struct Outcome {
        var result: HarnessWriteResult
        var note: String?

        init(_ status: String, reason: HarnessRefusal? = nil, message: String? = nil, note: String? = nil) {
            result = HarnessWriteResult(status: status, reason: reason, message: message)
            self.note = note
        }

        var succeeded: Bool { result.status == "ok" || result.status == "overridden" }
    }

    static func run(_ arguments: ArraySlice<String>) -> Int32 {
        guard arguments.count == 1, let argument = arguments.first else {
            return HarnessConfig.fail(HarnessConfig.badArguments, "write takes one JSON request")
        }
        let outcome = perform(argument)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(outcome.result) else { return 1 }
        data.append(0x0A)
        // `write(contentsOf:)` throws on a closed pipe where `write(_:)` raises.
        try? FileHandle.standardOutput.write(contentsOf: data)
        if let note = outcome.note { HarnessConfig.note(note) }
        return outcome.succeeded ? 0 : 1
    }

    static func perform(_ argument: String) -> Outcome {
        guard let request = HarnessWriteRequest.decode(argument) else { return Outcome("refused", reason: .malformed) }
        var folder: String?
        if let cwd = request.cwd {
            guard let real = HarnessConfig.resolvedFolder(cwd) else { return Outcome("refused", reason: .badCwd) }
            folder = real
        }
        switch request.harness {
        case .claude: return writeClaude(request, folder: folder)
        case .codex: return writeCodex(request, folder: folder)
        }
    }

    private static func failed(_ phrase: String) -> Outcome { Outcome("failed", note: phrase) }

    private static func outcome(for refusal: HarnessRefusal) -> Outcome {
        switch refusal {
        case .staleOption: return Outcome("invalid", reason: refusal)
        case .locked, .requirement: return Outcome("readonly", reason: refusal)
        default: return Outcome("refused", reason: refusal)
        }
    }

    private static func setting(_ request: HarnessWriteRequest) -> HarnessSetting? {
        HarnessCatalog.all.first { $0.id == request.id && $0.harness == request.harness }
    }

    /// For a row that never creates a member: the merged snapshot also holds project files' members, and
    /// writing one of those would create it in the user's file.
    private static func needsMemberInUserFile(_ request: HarnessWriteRequest) -> Bool {
        guard let setting = setting(request), setting.path.contains(.each) else { return false }
        return setting.write?.existingMembersOnly == true
    }

    private static func existingDepth(of request: HarnessWriteRequest) -> Int {
        guard needsMemberInUserFile(request), let split = setting(request)?.path.firstIndex(of: .each) else { return 0 }
        return split + 1
    }

    // MARK: Claude

    private static func writeClaude(_ request: HarnessWriteRequest, folder: String?) -> Outcome {
        let loadRequest = HarnessConfig.Request(harness: .claude, cwd: request.cwd, folder: folder, models: false)
        guard let load = HarnessConfig.loadClaude(loadRequest) else { return failed("the settings file cannot be read") }
        guard load.snapshot.version == request.version else { return Outcome("conflict") }
        guard load.userState != "invalid" else { return Outcome("unparsable") }

        let edit: HarnessEdit
        switch HarnessWriteGuard.plan(request, fresh: load.snapshot) {
        case .failure(let refusal): return outcome(for: refusal)
        case .success(let planned): edit = planned
        }
        if needsMemberInUserFile(request), !userFileHolds(request, in: load.userData) {
            return Outcome("refused", reason: .badInstance)
        }

        guard let change = textChange(edit.change) else { return failed("the change cannot be written as text") }
        let before = load.userData
        let document = before ?? Data()
        let after: Data
        do {
            // The editor matches exact keys, so a row limited to existing members cannot create a missing one.
            after = try JSONTextEdit.apply(change, at: edit.path, to: document, existing: existingDepth(of: request))
        } catch let failure as JSONTextEdit.Failure {
            if failure == .missing { return Outcome("refused", reason: .badInstance) }
            let notJSON = failure == .notJSON || failure == .rootNotObject
            return notJSON ? Outcome("unparsable") : failed("the settings file cannot take that change")
        } catch {
            return failed("the settings file cannot take that change")
        }
        guard JSONTextEdit.verify(before: document, after: after, change: change, at: edit.path) else {
            return failed("the edited text did not check out")
        }

        let name = load.userTarget.lastPathComponent
        // Where the strictest value wins, whether another file decides depends on the value just saved.
        let saved = load.layers.map { $0.layer == .user ? (layer: $0.layer, data: after) : $0 }
        let winner = beaten(request, in: ClaudeSettingsProjection.readings(layers: saved, fileNames: [:]).readings)
        if after == document {
            return finished(Outcome("ok"), file: name, version: load.snapshot.version,
                            beaten: winner)
        }
        switch commit(to: load.userTarget, before: before, after: after, harness: .claude, edit: edit) {
        case .written:
            return finished(Outcome("ok"), file: name, version: ClaudeSettingsProjection.version(of: after),
                            beaten: winner)
        case .conflict: return Outcome("conflict")
        case .forbidden: return Outcome("refused", reason: .forbidden)
        case .backupFailed: return Outcome("backupFailed", note: "could not keep or back up the settings file")
        case .failed(let phrase): return failed(phrase)
        }
    }

    private static func userFileHolds(_ request: HarnessWriteRequest, in data: Data?) -> Bool {
        guard let member = request.instance else { return false }
        let user = ClaudeSettingsProjection.readings(layers: [(.user, data)], fileNames: [:]).readings
        return user.contains { $0.id == request.id && $0.instance == member }
    }

    /// The layer and value in effect for this row, when they are not the user's own.
    private static func beaten(_ request: HarnessWriteRequest, in readings: [HarnessReading]) -> (HarnessLayer, HarnessValue)? {
        let reading = readings.first { $0.id == request.id && $0.instance == request.instance }
        guard let layer = reading?.origin, layer != .user, let value = reading?.value else { return nil }
        return (layer, value)
    }

    private static func finished(_ outcome: Outcome, file: String, version: String,
                                 beaten: (HarnessLayer, HarnessValue)?) -> Outcome {
        var result = outcome
        result.result.file = file
        result.result.version = version
        markOverridden(&result.result, by: beaten)
        return result
    }

    private static func markOverridden(_ result: inout HarnessWriteResult, by beaten: (HarnessLayer, HarnessValue)?) {
        guard let (layer, value) = beaten else { return }
        result.status = "overridden"
        result.overriddenBy = layer
        result.effective = value
    }

    private static func textChange(_ change: HarnessEdit.Change) -> JSONTextEdit.Change? {
        switch change {
        case .remove:
            return .remove
        case .set(let value):
            return jsonText(value).map { .set(json: $0) }
        case .add(let item):
            return .appendString(item)
        case .removeItem(let item):
            return .removeString(item)
        }
    }

    private static func jsonText(_ value: HarnessValue) -> String? {
        switch value {
        case .string(let text):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return (try? encoder.encode(text)).flatMap { String(data: $0, encoding: .utf8) }
        case .int(let number): return String(number)
        case .bool(let flag): return flag ? "true" : "false"
        case .list, .count, .present: return nil
        }
    }

    // MARK: Replacing a file

    private enum Commit {
        case written, conflict, forbidden, backupFailed
        case failed(String)
    }

    private enum Reread { case same, changed, unreadable }

    /// Claude Code takes no lock, so the file is compared with the bytes the edit came from both before and
    /// after the backup, and a change in between is refused.
    private static func reread(_ target: URL, expecting before: Data?) -> Reread {
        switch HarnessConfig.readSettings(target) {
        case .missing: return before == nil ? .same : .changed
        case .unreadable: return .unreadable
        case .bytes(let data): return data == before ? .same : .changed
        }
    }

    private static func commit(to target: URL, before: Data?, after: Data, harness: Harness, edit: HarnessEdit) -> Commit {
        guard HarnessWriteGuard.permits(harness, edit) else { return .forbidden }
        switch reread(target, expecting: before) {
        case .same: break
        case .changed: return .conflict
        case .unreadable: return .failed("the settings file cannot be read")
        }
        if let before, !keepOriginalAndBackUp(target, bytes: before) { return .backupFailed }
        holdAfterBackup()
        switch reread(target, expecting: before) {
        case .same: break
        case .changed: return .conflict
        case .unreadable: return .failed("the settings file cannot be read")
        }
        guard replace(target, with: after) else { return .failed("could not write the settings file") }
        return .written
    }

    /// Test seam for `scripts/test-hook.sh`, in debug builds only so no environment can stall a release
    /// write. With `BELLHOP_HOME` set it creates `<file>.held`, exclusively so nothing is truncated, then
    /// waits for `<file>` (named by `BELLHOP_HARNESS_WRITE_HOLD`) before the last comparison.
    private static func holdAfterBackup() {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard env["BELLHOP_HOME"]?.isEmpty == false, let hold = env["BELLHOP_HARNESS_WRITE_HOLD"],
              hold.hasPrefix("/") else { return }
        let marker = open(hold + ".held", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else { return }
        close(marker)
        let limit = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: hold), Date() < limit { usleep(20_000) }
        #endif
    }

    /// Keeps the file as it was the first time this command changed an existing one (created exclusively, never
    /// rewritten, and unstamped so rotation never prunes it), then a rotating backup. An original that is not a plain file
    /// counts as failing: a write must not go ahead without a real copy.
    private static func keepOriginalAndBackUp(_ target: URL, bytes: Data) -> Bool {
        let original = target.deletingLastPathComponent()
            .appendingPathComponent(target.lastPathComponent + ".bellhop-original")
        guard keepOriginal(original, bytes: bytes, mode: modeOf(target) ?? 0o600) else { return false }
        return ConfigFile.backUp(target)
    }

    private static func keepOriginal(_ original: URL, bytes: Data, mode: mode_t) -> Bool {
        let fd = open(original.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            guard errno == EEXIST else { return false }
            var info = stat()
            return lstat(original.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
        }
        defer { close(fd) }
        // A copy that stops halfway would pass for the original from then on, so it is removed.
        guard fchmod(fd, mode) == 0, writeAll(fd, bytes), fsync(fd) == 0 else {
            unlink(original.path)
            return false
        }
        return true
    }

    private static func modeOf(_ url: URL) -> mode_t? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Temp file and rename, so a reader never sees half a file. Keeps the old mode, else 0600. `target` is
    /// already resolved, so a symlink stays.
    private static func replace(_ target: URL, with data: Data) -> Bool {
        let directory = target.deletingLastPathComponent()
        let mode = modeOf(target) ?? 0o600
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else {
            return false
        }
        let temporary = directory.appendingPathComponent(".\(target.lastPathComponent).bellhop-tmp-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let written = fchmod(fd, mode) == 0 && writeAll(fd, data) && fsync(fd) == 0
        close(fd)
        guard written, rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }

    // MARK: Codex

    /// Rows whose allowed values an admin's requirements can narrow; the guard checks them directly.
    private static let constrainedPaths: [[String]] = [["approval_policy"], ["web_search"], ["default_permissions"]]

    private static func writeCodex(_ request: HarnessWriteRequest, folder: String?) -> Outcome {
        guard let codex = HarnessConfig.locateCodex() else { return failed("no codex program found") }
        let home = CodexInstaller.codexHome
        // Starting the app-server would create the Codex home and its databases, so don't start it when
        // the home is missing.
        if HarnessConfig.isMissing(home.path) { return failed("there is no codex home to write to") }
        let rpc: CodexRPC
        do { rpc = try CodexRPC(codex: codex, home: home, overall: codexLimit) } catch {
            return failed("could not start codex app-server")
        }
        defer { rpc.close() }
        rpc.rejectsUnparseableLines = true

        let config: [String: Any]
        let snapshot: HarnessSnapshot
        do {
            try rpc.handshake()
            config = try rpc.readConfig(cwd: folder)
            snapshot = try freshSnapshot(rpc, config: config, request: request, folder: folder)
        } catch {
            return failed(HarnessConfig.reason(error))
        }
        guard !snapshot.version.isEmpty, snapshot.version == request.version else { return Outcome("conflict") }

        let edit: HarnessEdit
        switch HarnessWriteGuard.plan(request, fresh: snapshot) {
        case .failure(let refusal): return outcome(for: refusal)
        case .success(let planned): edit = planned
        }
        guard let row = setting(request) else { return Outcome("refused", reason: .unknownSetting) }
        if needsMemberInUserFile(request), !userLayerHolds(request, row: row, in: config) {
            return Outcome("refused", reason: .badInstance)
        }
        guard HarnessWriteGuard.permits(.codex, edit) else { return Outcome("refused", reason: .forbidden) }

        let file = ConfigFile.resolvedTarget(home.appendingPathComponent("config.toml"))
        switch HarnessConfig.readSettings(file) {
        case .missing: break
        case .unreadable: return Outcome("backupFailed", note: "could not keep or back up config.toml")
        case .bytes(let bytes):
            guard keepOriginalAndBackUp(file, bytes: bytes) else {
                return Outcome("backupFailed", note: "could not keep or back up config.toml")
            }
        }

        guard let wire = codexEdit(edit, row: row) else { return failed("the change cannot be sent") }
        do {
            let reply = try rpc.writeConfig(edits: [wire], expectedVersion: request.version, reload: row.applies == .reload)
            return codexResult(reply, beaten: beaten(request, in: snapshot.readings))
        } catch {
            return codexFailure(error)
        }
    }

    /// Calls past `config/read` are made only when needed, and any failure fails the write, because the guard
    /// cannot vouch for a value it cannot check.
    private static func freshSnapshot(_ rpc: CodexRPC, config: [String: Any], request: HarnessWriteRequest,
                                      folder: String?) throws -> HarnessSnapshot {
        var models: [[String: Any]] = []
        var profiles: [[String: Any]] = []
        var requirements: [String: Any]?
        if let row = setting(request), let write = row.write {
            switch write.options {
            case .models, .efforts, .serviceTiers: models = try rpc.listModels()
            case .profiles: profiles = try rpc.listProfiles(cwd: folder)
            case .fixed, .onOff, .members: break
            }
            let keys = row.path.compactMap { part -> String? in
                if case .key(let key) = part { return key }
                return nil
            }
            if keys.count == row.path.count, constrainedPaths.contains(keys) { requirements = try rpc.readRequirements() }
        }
        guard let snapshot = CodexConfigProjection.snapshot(
            configRead: config, models: models, profiles: profiles, requirements: requirements,
            fileNames: [:], cwd: request.cwd)
        else { throw CodexRPCError.malformed("config/read") }
        return snapshot
    }

    /// The user layer, not the merged config: a project's member must not be created in the user's file.
    private static func userLayerHolds(_ request: HarnessWriteRequest, row: HarnessSetting,
                                       in config: [String: Any]) -> Bool {
        guard let member = request.instance, let split = row.path.firstIndex(of: .each),
              let layers = config["layers"] as? [[String: Any]] else { return false }
        let table = row.path[..<split].compactMap { part -> String? in
            if case .key(let key) = part { return key }
            return nil
        }
        for layer in layers where (layer["name"] as? [String: Any])?["type"] as? String == "user" {
            guard layer["disabledReason"] == nil || layer["disabledReason"] is NSNull else { continue }
            var node: Any? = layer["config"]
            for key in table { node = (node as? [String: Any])?[key] }
            if (node as? [String: Any])?[member] is [String: Any] { return true }
        }
        return false
    }

    /// A `config/batchWrite` edit: the member segment is quoted and a removal is null.
    private static func codexEdit(_ edit: HarnessEdit, row: HarnessSetting) -> [String: Any]? {
        guard row.path.count == edit.path.count else { return nil }
        let segments = zip(row.path, edit.path).map { part, segment -> String in
            guard part == .each else { return segment }
            let escaped = segment.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        let value: Any
        switch edit.change {
        case .remove: value = NSNull()
        case .set(.string(let text)): value = text
        case .set(.int(let number)): value = number
        case .set(.bool(let flag)): value = flag
        default: return nil
        }
        return ["keyPath": segments.joined(separator: "."), "mergeStrategy": "replace", "value": value]
    }

    /// Maps the error to fixed phrases. Codex's own message is never used.
    private static func codexFailure(_ error: Error) -> Outcome {
        guard case .configWrite(let code, _)? = error as? CodexRPCError else {
            // After a timeout or closed connection the outcome is unknown. The app reads again.
            return failed(HarnessConfig.reason(error))
        }
        switch code {
        case "configVersionConflict": return Outcome("conflict")
        case "configValidationError": return Outcome("invalid", message: HarnessContract.codexValueRefused)
        case "configSchemaUnknownKey": return Outcome("invalid", message: HarnessContract.codexSettingUnknown)
        case "configPathNotFound": return Outcome("invalid", message: HarnessContract.codexSettingNotFound)
        case "configRequirementReadonly", "configLayerReadonly": return Outcome("readonly")
        default: return failed("codex app-server refused the write")
        }
    }

    /// The write carries no folder, so Codex's `okOverridden` cannot name a project layer. `beaten`, from
    /// the folder's read, covers a plain `ok`.
    private static func codexResult(_ reply: [String: Any], beaten: (HarnessLayer, HarnessValue)?) -> Outcome {
        var outcome = Outcome("ok")
        outcome.result.file = "config.toml"
        outcome.result.version = cleanVersion(reply["version"])
        switch reply["status"] as? String {
        case "ok"?:
            markOverridden(&outcome.result, by: beaten)
            return outcome
        case "okOverridden"?:
            outcome.result.status = "overridden"
            if let metadata = reply["overriddenMetadata"] as? [String: Any] {
                let layer = (metadata["overridingLayer"] as? [String: Any])?["name"] as? [String: Any]
                outcome.result.overriddenBy = harnessLayer(layer?["type"] as? String)
                outcome.result.effective = harnessValue(metadata["effectiveValue"])
            }
            return outcome
        default:
            return failed("codex app-server answered with a status this version does not read")
        }
    }

    private static func harnessLayer(_ type: String?) -> HarnessLayer? {
        switch type {
        case "user"?: return .user
        case "project"?: return .project
        case "system"?, "mdm"?, "enterpriseManaged"?, "legacyManagedConfigTomlFromFile"?,
             "legacyManagedConfigTomlFromMdm"?: return .managed
        case "sessionFlags"?: return .flags
        default: return nil
        }
    }

    /// Only a string, integer or boolean, with strings cleaned as the snapshot's are.
    private static func harnessValue(_ raw: Any?) -> HarnessValue? {
        if let text = raw as? String { return .string(clean(text)) }
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        guard !CFNumberIsFloatType(number), number.compare(NSNumber(value: Int.max)) != .orderedDescending else { return nil }
        return .int(number.intValue)
    }

    private static func clean(_ text: String) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        return String(kept.prefix(512))
    }

    /// A version is an opaque hash; one that holds anything but ordinary characters is not passed on.
    private static func cleanVersion(_ raw: Any?) -> String? {
        guard let text = raw as? String, (1...128).contains(text.utf8.count),
              text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ":-_.".unicodeScalars.contains($0) })
        else { return nil }
        return text
    }
}
