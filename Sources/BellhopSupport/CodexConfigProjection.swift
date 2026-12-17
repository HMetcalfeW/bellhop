import Foundation

// Codex's app-server replies, projected onto the catalog. Pure: parsed replies in,
// a `HarnessSnapshot` out. No file is opened and no process started; the RPC calls belong to the hook.
//
// A `config/read` reply carries MCP server `env` and headers, instructions and provider definitions.
// This code reads only the paths the catalog names, and a `presence` or `count` row yields `.present`
// or `.count` and never the value. Nothing else from a reply is held, so there is nothing to leak.

public enum CodexConfigProjection {
    /// `configRead`: the `result` of `config/read` called with `includeLayers`. `models`: the `data`
    /// of `model/list`, or empty. `profiles`: the `data` of `permissionProfile/list`, or empty.
    /// `requirements`: the `result` of `configRequirements/read`, or nil when the call failed. A
    /// dictionary with no `requirements` member is taken as the requirements object itself, so a
    /// caller that unwraps the reply cannot silently drop the restrictions. `fileNames`: names found
    /// in a folder of the Codex home, keyed by the directory the catalog row names (`agents`,
    /// `rules`); the hook lists them and this code opens nothing.
    ///
    /// Nil when `configRead` is not the documented shape, including a `user` layer or origin that
    /// carries a profile: Bellhop's app-server never gets `--profile`, so Codex reports none (exit 5).
    ///
    /// Encodings a reader of the snapshot needs: an `enabledMembers` row is a `.list` of
    /// `"on:<name>"` and `"off:<name>"`; a granular `approval_policy` reads `.string("granular")`;
    /// `tui.notifications` set to a list of events reads `.list`.
    public static func snapshot(configRead: [String: Any], models: [[String: Any]], profiles: [[String: Any]],
                                requirements: [String: Any]?, fileNames: [String: [String]],
                                cwd: String?, fileExists: (String) -> Bool = { _ in true }) -> HarnessSnapshot? {
        guard let reply = try? Reply(configRead) else { return nil }
        let rows = HarnessCatalog.all.filter { $0.harness == .codex }
        guard let readings = try? rows.flatMap({ try reply.readings(for: $0, fileNames: fileNames) }) else { return nil }
        return HarnessSnapshot(
            harness: .codex,
            version: reply.userVersion,
            cwd: cwd,
            files: reply.files(fileExists: fileExists),
            readings: readings,
            models: models.compactMap(model),
            profiles: profiles.compactMap(profile),
            requirements: requirements.flatMap(self.requirements),
            blind: [])
    }

    /// What a Codex home that does not exist reads as: its `config.toml` is missing and nothing is
    /// set. Starting `codex app-server` would create the home and its databases, so the hook builds
    /// this instead when it finds no home folder. No system or managed layer and no requirements were
    /// asked for, so the snapshot says it is blind to "managed" (requirements are managed settings,
    /// and the contract has no separate word for them).
    public static func notSetUp(userFile: String, cwd: String?) -> HarnessSnapshot {
        let empty: [String: Any] = ["config": [String: Any](), "origins": [String: Any]()]
        var result = snapshot(configRead: empty, models: [], profiles: [], requirements: nil,
                              fileNames: [:], cwd: cwd) ?? HarnessSnapshot(harness: .codex, cwd: cwd)
        result.files = [HarnessFile(layer: .user, path: clean(userFile), state: "missing")]
        result.blind = ["managed"]
        return result
    }

    // MARK: - Limits

    static let maxString = 512
    static let maxItems = 500

    /// Control characters removed and at most 512 characters, as the contract requires of a printed string.
    static func clean(_ text: String) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        return kept.count > maxString ? String(kept.prefix(maxString)) : kept
    }

    /// A JSON boolean and nothing else: Foundation bridges the numbers 0 and 1 to `Bool`, which would
    /// make `"allowed": 1` an allowance.
    static func boolean(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    // MARK: - Models, profiles, requirements

    private static func model(_ entry: [String: Any]) -> HarnessModel? {
        guard boolean(entry["hidden"]) != true else { return nil }
        let named = (entry["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (entry["id"] as? String)
        guard let id = named, !id.isEmpty else { return nil }
        var efforts: [String] = []
        for option in entry["supportedReasoningEfforts"] as? [Any] ?? [] {
            let word = (option as? [String: Any])?["reasoningEffort"] as? String ?? option as? String
            if let word, !word.isEmpty, !efforts.contains(clean(word)) { efforts.append(clean(word)) }
        }
        var tiers: [HarnessOptionName] = []
        for item in entry["serviceTiers"] as? [[String: Any]] ?? [] {
            guard let tier = item["id"] as? String, !tier.isEmpty else { continue }
            let label = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tier
            tiers.append(HarnessOptionName(id: clean(tier), name: clean(label)))
        }
        let display = (entry["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        return HarnessModel(id: clean(id), name: clean(display), efforts: Array(efforts.prefix(maxItems)),
                            defaultEffort: (entry["defaultReasoningEffort"] as? String).flatMap { $0.isEmpty ? nil : clean($0) },
                            tiers: Array(tiers.prefix(maxItems)), isDefault: boolean(entry["isDefault"]) == true)
    }

    private static func profile(_ entry: [String: Any]) -> HarnessProfile? {
        guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
        // A missing or non-boolean `allowed` is not an allowance.
        return HarnessProfile(id: clean(id), note: (entry["description"] as? String).map(clean),
                              allowed: boolean(entry["allowed"]) == true)
    }

    /// Only the four allow-lists are copied. A wrongly typed list reads as an empty one, which allows
    /// nothing, so a reply Bellhop misreads restricts more and never less. With none of the four set
    /// there is nothing to apply, and the result is nil.
    private static func requirements(_ reply: [String: Any]) -> HarnessRequirements? {
        let object: Any? = reply.keys.contains("requirements") ? reply["requirements"] : reply
        guard let object = object as? [String: Any] else { return nil }

        func strings(_ key: String) -> [String]? {
            guard let raw = object[key], !(raw is NSNull) else { return nil }
            guard let items = raw as? [Any] else { return [] }
            return Array(items.compactMap { $0 as? String }.map(clean).prefix(maxItems))
        }
        var approvals: [String]?
        if let raw = object["allowedApprovalPolicies"], !(raw is NSNull) {
            let items = raw as? [Any] ?? []
            approvals = Array(items.compactMap { item -> String? in
                if let policy = item as? String { return clean(policy) }
                return (item as? [String: Any])?["granular"] != nil ? "granular" : nil
            }.prefix(maxItems))
        }
        var profiles: [String: Bool]?
        if let raw = object["allowedPermissionProfiles"], !(raw is NSNull) {
            var map: [String: Bool] = [:]
            for (name, flag) in (raw as? [String: Any] ?? [:]).prefix(maxItems) { map[clean(name)] = boolean(flag) == true }
            profiles = map
        }
        let result = HarnessRequirements(allowedApprovalPolicies: approvals,
                                         allowedSandboxModes: strings("allowedSandboxModes"),
                                         allowedWebSearchModes: strings("allowedWebSearchModes"),
                                         allowedPermissionProfiles: profiles)
        return result == HarnessRequirements() ? nil : result
    }
}

// MARK: - One config/read reply

private struct NotUnderstood: Error {}

private struct Source {
    /// Nil for the packaged defaults, which are what "unset" means.
    let layer: HarnessLayer?
    let file: String?

    /// Each layer name maps to one `HarnessLayer`. A `user` name with a profile is refused: Bellhop never passes `--profile`.
    init(_ name: Any?) throws {
        guard let name = name as? [String: Any], let type = name["type"] as? String else { throw NotUnderstood() }
        func file(_ key: String) throws -> String {
            guard let path = name[key] as? String else { throw NotUnderstood() }
            return path
        }
        switch type {
        case "user":
            if let profile = name["profile"], !(profile is NSNull) { throw NotUnderstood() }
            (layer, self.file) = (.user, try file("file"))
        case "project":
            (layer, self.file) = (.project, (try file("dotCodexFolder") as NSString).appendingPathComponent("config.toml"))
        case "system", "legacyManagedConfigTomlFromFile":
            (layer, self.file) = (.managed, try file("file"))
        case "mdm", "enterpriseManaged", "legacyManagedConfigTomlFromMdm":
            (layer, self.file) = (.managed, nil)
        case "sessionFlags":
            (layer, self.file) = (.flags, nil)
        case "packagedDefaults":
            (layer, self.file) = (nil, nil)
        default:
            throw NotUnderstood()
        }
    }
}

private struct ReplyLayer {
    let source: Source
    let config: [String: Any]
    let enabled: Bool
    let version: String?
}

private struct Reply {
    let config: [String: Any]
    let origins: [String: Any]
    let layers: [ReplyLayer]

    init(_ reply: [String: Any]) throws {
        guard let config = reply["config"] as? [String: Any], let origins = reply["origins"] as? [String: Any]
        else { throw NotUnderstood() }
        self.config = config
        self.origins = origins
        var layers: [ReplyLayer] = []
        if let raw = reply["layers"], !(raw is NSNull) {
            guard let items = raw as? [[String: Any]] else { throw NotUnderstood() }
            for item in items {
                guard let layerConfig = item["config"] as? [String: Any] else { throw NotUnderstood() }
                let off = item["disabledReason"].map { !($0 is NSNull) } ?? false
                layers.append(ReplyLayer(source: try Source(item["name"]), config: layerConfig, enabled: !off,
                                         version: item["version"] as? String))
            }
        }
        self.layers = layers
    }

    /// The user layer's version; "" with no user layer.
    var userVersion: String {
        let user = layers.first { $0.source.layer == .user }
        return user?.version.map(CodexConfigProjection.clean) ?? ""
    }

    /// The layers that have a file, as `files`. A layer with a `disabledReason` is listed as disabled;
    /// otherwise a file that is not there is "missing".
    func files(fileExists: (String) -> Bool) -> [HarnessFile] {
        layers.compactMap { layer in
            guard let kind = layer.source.layer, let path = layer.source.file, path.hasPrefix("/") else { return nil }
            let state = !layer.enabled ? "disabled" : fileExists(path) ? "ok" : "missing"
            return HarnessFile(layer: kind, path: CodexConfigProjection.clean(path), state: state)
        }
    }

    // MARK: Readings

    func readings(for setting: HarnessSetting, fileNames: [String: [String]]) throws -> [HarnessReading] {
        switch setting.read {
        case .fixed:
            return [HarnessReading(id: setting.id)]
        case .fileNames(let directory, let suffix):
            let names = Self.fileList(fileNames[directory] ?? [], suffix: suffix)
            return [HarnessReading(id: setting.id, value: names.isEmpty ? nil : .list(names),
                                   origin: names.isEmpty ? nil : .user)]
        default:
            break
        }
        guard let split = setting.path.firstIndex(of: .each) else {
            return try reading(setting, instance: nil).map { [$0] } ?? []
        }
        let table = Array(setting.path[..<split])
        guard let members = Self.lookup(table, instance: nil, in: config) as? [String: Any] else { return [] }
        let instances = members.compactMap { name, member -> String? in
            // A name the contract would have to alter cannot be written back, so it is not offered.
            member is [String: Any] && CodexConfigProjection.clean(name) == name ? name : nil
        }.sorted().prefix(CodexConfigProjection.maxItems)
        let held = userMembers(of: table)
        return try instances.compactMap { instance in
            var found = try reading(setting, instance: instance)
            found?.inUserFile = held.contains(instance) && Self.isServerID(instance)
            return found
        }
    }

    /// A member the writer would accept: an MCP server id of 1 to 64 letters, digits, `_` or `-`. A name with
    /// anything else, a zero-width space for one, reads but is refused on write, so it is not held. This
    /// repeats the rule in `HarnessWriteGuard`.
    private static func isServerID(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                || $0 == "_" || $0 == "-"
        }
    }

    /// The members of the table that the user layer holds, by raw key; a layer that is off holds none.
    private func userMembers(of table: [HarnessPathPart]) -> Set<String> {
        var held = Set<String>()
        for layer in layers where layer.enabled && layer.source.layer == .user {
            guard let members = Self.lookup(table, instance: nil, in: layer.config) as? [String: Any] else { continue }
            for (name, member) in members where member is [String: Any] { held.insert(name) }
        }
        return held
    }

    private func reading(_ setting: HarnessSetting, instance: String?) throws -> HarnessReading? {
        let paths = [setting.path] + setting.alsoPaths
        func value(in root: [String: Any]) -> (path: [HarnessPathPart], value: HarnessValue)? {
            for path in paths {
                if let raw = Self.lookup(path, instance: instance, in: root),
                   let read = Self.value(raw, setting: setting) { return (path, read) }
            }
            return nil
        }
        let effective = value(in: config)
        var source: HarnessLayer?
        var unset = effective == nil
        if let effective {
            switch try origin(of: effective.path, instance: instance) {
            case .layer(let layer): source = layer
            // The packaged defaults are what "unset" means: a value only they set is no value.
            case .defaults: unset = true
            case .unknown: source = nil
            }
        }
        var layerValues: [HarnessLayerValue] = []
        if !unset {
            for layer in layers where layer.enabled {
                guard let kind = layer.source.layer, let found = value(in: layer.config) else { continue }
                layerValues.append(HarnessLayerValue(layer: kind, value: found.value))
            }
        }
        // `origins` names a leaf; a row that is a table has none, so the highest layer that sets it speaks.
        if !unset, source == nil { source = layerValues.first?.layer }
        let shown = !unset ? effective?.value : nil
        guard shown != nil || setting.shownWhenUnset else { return nil }
        return HarnessReading(id: setting.id, instance: instance, value: shown, origin: shown == nil ? nil : source,
                              layers: layerValues, locked: shown != nil && source == .managed)
    }

    private enum Origin { case layer(HarnessLayer), defaults, unknown }

    /// The layer `origins` names for the path, or for the longest prefix of it that has an entry.
    /// `origins` has one entry per leaf, so a path that is a table has none and is `.unknown`.
    private func origin(of path: [HarnessPathPart], instance: String?) throws -> Origin {
        var keys = path.map { part -> String in
            switch part {
            case .key(let key): return key
            case .each: return instance ?? ""
            }
        }
        while !keys.isEmpty {
            if let entry = origins[keys.joined(separator: ".")] as? [String: Any] {
                return try Source(entry["name"]).layer.map(Origin.layer) ?? .defaults
            }
            keys.removeLast()
        }
        return .unknown
    }

    // MARK: Values

    private static func lookup(_ path: [HarnessPathPart], instance: String?, in root: [String: Any]) -> Any? {
        var node: Any = root
        for part in path {
            guard let table = node as? [String: Any] else { return nil }
            let key: String
            switch part {
            case .key(let name): key = name
            case .each:
                guard let instance else { return nil }
                key = instance
            }
            guard let next = table[key], !(next is NSNull) else { return nil }
            node = next
        }
        return node
    }

    /// What a row's `read` keeps of a raw value. A wrong type is nil, so one bad key is one absent row.
    private static func value(_ raw: Any, setting: HarnessSetting) -> HarnessValue? {
        let limit = CodexConfigProjection.maxItems
        switch setting.read {
        case .presence:
            return .present
        case .count:
            if let items = raw as? [Any] { return .count(items.count) }
            if let table = raw as? [String: Any] { return .count(table.count) }
            return nil
        case .names, .merged:
            if let items = raw as? [Any] {
                return .list(Array(items.compactMap { $0 as? String }.map(CodexConfigProjection.clean).prefix(limit)))
            }
            if let table = raw as? [String: Any] {
                return .list(Array(table.keys.sorted().map(CodexConfigProjection.clean).prefix(limit)))
            }
            return (raw as? String).map { .list([CodexConfigProjection.clean($0)]) }
        case .enabledMembers:
            guard let table = raw as? [String: Any] else { return nil }
            let members = table.keys.sorted().compactMap { name -> String? in
                switch table[name] {
                case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID():
                    return (flag.boolValue ? "on:" : "off:") + CodexConfigProjection.clean(name)
                case let member as [String: Any]:
                    let off = (member["enabled"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && !$0.boolValue } ?? false
                    return (off ? "off:" : "on:") + CodexConfigProjection.clean(name)
                default:
                    return nil
                }
            }
            return .list(Array(members.prefix(limit)))
        case .scalar:
            // Two rows hold more than a scalar: the granular approval policy, and a list of events.
            if setting.id == "codex.approval", let table = raw as? [String: Any] {
                return table["granular"] == nil ? nil : .string("granular")
            }
            if setting.id == "codex.notifications", let items = raw as? [Any] {
                return .list(Array(items.compactMap { $0 as? String }.map(CodexConfigProjection.clean).prefix(limit)))
            }
            return scalar(raw)
        case .fileNames, .fixed:
            return nil
        }
    }

    private static func scalar(_ raw: Any) -> HarnessValue? {
        if let text = raw as? String { return .string(CodexConfigProjection.clean(text)) }
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        guard !CFNumberIsFloatType(number), number.compare(NSNumber(value: Int.max)) != .orderedDescending
        else { return nil }
        return .int(number.intValue)
    }

    private static func fileList(_ names: [String], suffix: String) -> [String] {
        let kept = names.filter { $0.hasSuffix(suffix) && !$0.contains("/") }.map(CodexConfigProjection.clean)
        return Array(Set(kept).sorted().prefix(CodexConfigProjection.maxItems))
    }
}
