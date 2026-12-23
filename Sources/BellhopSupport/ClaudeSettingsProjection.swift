import CryptoKit
import Foundation

// Reading Claude Code's settings: the contents of its three settings files in, a list of
// readings out. Pure: no file or process I/O, and nothing here names a path on disk.
//
// These files hold secrets (an `env` block can hold API keys, hooks hold commands, `apiKeyHelper` a
// command). So nothing here builds a tree of the document. A narrow `Decodable` type walks the
// catalog's own key paths through a dynamic coding key and takes one leaf at a time: a string,
// integer or boolean as a `HarnessValue`; a presence flag; a count; or a list of names. No `env`
// member is looked at but the ones the catalog names, and a hook's command is compared with
// `bellhop-hook` inside one initialiser and dropped there.

/// Claude Code's documented exceptions to "the highest file wins", for the files Bellhop reads.
public enum ClaudePrecedence {
    /// The strictest value in any file applies, so no file can relax what another one sets.
    public static let strictestWins: Set<String> = [
        "claude.effortCap", "claude.blockReads", "claude.blockWrites", "claude.remoteOff", "claude.crossSession",
    ]
    /// An ordered chain: the whole list comes from one file.
    public static let oneFileOnly: Set<String> = ["claude.fallback"]

    /// `env` members of a settings file that settle a switch: the value `1` gives it, and the one `0` does
    /// where the variable works both ways.
    static let switchVariables: [String: (name: String, one: Bool, zero: Bool?)] = [
        "claude.compactOn": ("DISABLE_AUTO_COMPACT", false, nil),
        "claude.idleCompact": ("DISABLE_AUTO_COMPACT", false, nil),
        "claude.memory": ("CLAUDE_CODE_DISABLE_AUTO_MEMORY", false, true),
        "claude.fast": ("CLAUDE_CODE_DISABLE_FAST_MODE", false, nil),
        "claude.agentView": ("CLAUDE_CODE_DISABLE_AGENT_VIEW", true, nil),
    ]
    static let windowVariable = "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

    private static let caps = ["max", "xhigh", "high", "medium", "low"]
    private static let projectIgnoredModes: [HarnessValue] = [.string("auto"), .string("bypassPermissions")]

    /// How strict a value is where the file's rank does not decide; nil where it does.
    static func strictness(_ id: String, _ value: HarnessValue) -> Int? {
        switch id {
        case "claude.effortCap":
            // A word that is no effort level caps nothing, so it never beats one that is.
            guard case .string(let word) = value else { return -1 }
            return caps.firstIndex(of: word) ?? -1
        case "claude.crossSession":
            switch value {
            case .string("accept"): return 0
            case .string("refuse"): return 2
            default: return 1   // Claude Code holds messages on a word it does not know
            }
        // The bypass warning stays hidden when any file that counts hides it.
        case "claude.blockReads", "claude.blockWrites", "claude.remoteOff", "claude.warningHidden":
            return value == .bool(true) ? 1 : 0
        default:
            return nil
        }
    }

    /// Whether Claude Code skips this value because of the file it is in.
    static func isIgnored(_ id: String, _ value: HarnessValue, in layer: HarnessLayer, attributionSet: Bool) -> Bool {
        let fromProject = layer == .project || layer == .local
        switch id {
        case "claude.mode": return fromProject && projectIgnoredModes.contains(value)
        case "claude.crossSession": return fromProject && value == .string("accept")
        case "claude.remoteStart": return fromProject && value == .bool(true)
        case "claude.denyNoPrompt", "claude.autoRules": return fromProject
        case "claude.warningHidden": return layer == .project
        case "claude.blockedModels": return layer != .managed
        case "claude.coAuthored": return attributionSet
        default: return false
        }
    }

    /// The `env` member that settles a row's key, and its value as the row would hold it.
    static func variable(for row: HarnessSetting, _ member: (String) -> String?) -> (key: String, value: HarnessValue)? {
        if let key = row.envOverride { return member(key).map { (key, .string($0)) } }
        if row.id == "claude.compactAt" {
            // Claude Code ignores a window it cannot use.
            guard let tokens = member(windowVariable).flatMap(Int.init), tokens >= 100_000 else { return nil }
            return (windowVariable, .int(tokens))
        }
        guard let variable = switchVariables[row.id] else { return nil }
        switch member(variable.name) {
        case "1", "true": return (variable.name, .bool(variable.one))
        case "0", "false": return variable.zero.map { (variable.name, .bool($0)) }
        default: return nil
        }
    }

    /// The entry that decides, from those that count, highest file first: the highest file's, or the
    /// strictest where strictness decides, and then the user's own file keeps a tie.
    static func winner<Entry>(_ id: String, _ live: [Entry], layer: (Entry) -> HarnessLayer,
                              value: (Entry) -> HarnessValue) -> Entry? {
        guard var best = live.first else { return nil }
        for entry in live.dropFirst() {
            guard let rank = strictness(id, value(entry)), let top = strictness(id, value(best)) else { break }
            if rank > top || (rank == top && layer(entry) == .user) { best = entry }
        }
        return best
    }
}

public enum ClaudeSettingsProjection {
    /// The readings for every Claude row of the catalog, and one state per layer, in `layers`' order:
    /// "ok", "missing" (nil bytes), "invalid" (not RFC 8259 JSON, nested deeper than `JSONTextEdit.maxDepth`,
    /// or not an object) or "unreadable" (over 1 MB). A file with no bytes, or only JSON whitespace, is "ok" and sets nothing, as if it
    /// held `{}`: it has no settings and nothing in it is wrong, so failing the whole read over it would
    /// help no one. (The installer reads only a zero-byte file this way.) A layer that is not "ok"
    /// contributes nothing; it never hides a lower one.
    ///
    /// - Parameters:
    ///   - layers: each settings file's bytes, highest precedence first; nil bytes is a missing file.
    ///   - fileNames: bare file names, suffix included, found in the `agents` folder of a layer,
    ///     keyed by the layer's raw value: "user" for `<home>/.claude/agents` and "project" for
    ///     `<cwd>/.claude/agents`. Nothing here opens a folder.
    public static func readings(layers: [(layer: HarnessLayer, data: Data?)],
                                fileNames: [String: [String]]) -> (readings: [HarnessReading], states: [String]) {
        readings(layers: layers, fileNames: fileNames, repeats: { JSONTextEdit.repeatedMembers(in: $0, rows: $1) })
    }

    /// `repeats` finds the repeated keys in the user file; a test counts its calls.
    static func readings(layers: [(layer: HarnessLayer, data: Data?)], fileNames: [String: [String]],
                         repeats: RepeatFinder) -> (readings: [HarnessReading], states: [String]) {
        var states: [String] = []
        var parsed: [ParsedLayer] = []
        for (layer, data) in layers {
            let (state, facts) = parse(data, findRepeats: layer == .user, repeats: repeats)
            states.append(state)
            parsed.append(ParsedLayer(layer: layer, facts: facts))
        }
        var readings: [HarnessReading] = []
        for row in ProbePlan.rows {
            if row.path.contains(.each) {
                let members = Set(parsed.flatMap { $0.facts?.members[row.id] ?? [] }).sorted()
                for member in members {
                    if let reading = reading(for: row, instance: member, in: parsed, fileNames: fileNames) {
                        readings.append(reading)
                    }
                }
            } else if let reading = reading(for: row, instance: nil, in: parsed, fileNames: fileNames) {
                readings.append(reading)
            }
        }
        return (readings, states)
    }

    /// `"sha256:<hex>"` of the user file's bytes, or "" when there is no file. A write echoes it back
    /// and the hook refuses a write when the file's version has moved.
    public static func version(of userFile: Data?) -> String {
        guard let userFile else { return "" }
        return "sha256:" + SHA256.hash(data: userFile).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Limits

    package static let maxStringCharacters = 512
    package static let maxListItems = 500

    /// A string at most 512 characters, with control characters and line separators removed.
    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: kept)
        return String(String(view).prefix(maxStringCharacters))
    }

    // MARK: - Parsing one file

    private struct ParsedLayer {
        let layer: HarnessLayer
        let facts: LayerFacts?   // nil: the layer contributes nothing
    }

    private static func parse(_ data: Data?, findRepeats: Bool,
                              repeats: RepeatFinder) -> (state: String, facts: LayerFacts?) {
        guard let data else { return ("missing", nil) }
        guard data.count <= HarnessContract.maxSnapshotBytes else { return ("unreadable", nil) }
        // The editor treats a byte-order mark with only whitespace after it as `{}`, so the reader does too.
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let body = data.starts(with: bom) ? data.dropFirst(bom.count) : data[...]
        if body.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return ("ok", LayerFacts()) }
        // `JSONDecoder` checks numbers only when a key asks for one, and takes `{"a":1,}`, so the
        // syntax is checked here first.
        guard JSONSyntax.isValid(data),
              let probe = try? JSONDecoder().decode(SettingsProbe.self, from: data) else { return ("invalid", nil) }
        var facts = probe.facts
        if findRepeats { facts.repeated = repeatedMembers(in: data, facts, repeats) }
        return ("ok", facts)
    }

    typealias RepeatFinder = (Data, [JSONTextEdit.MemberRow]) -> [JSONTextEdit.RepeatedMembers]?

    /// The members of each `each` table that the editor cannot address because a key on the way to the row's
    /// leaf appears more than once in the file. `JSONDecoder` keeps one of two equal keys, but the editor
    /// refuses the file there, so such a member reads but cannot be written. One pass over the file's tokens,
    /// by the editor's own notion of an equal key, answers for every row; a file with no members is not parsed.
    private static func repeatedMembers(in data: Data, _ facts: LayerFacts,
                                        _ find: RepeatFinder) -> [String: JSONTextEdit.RepeatedMembers] {
        let rows = ProbePlan.rows.filter { row in row.path.contains(.each) && facts.members[row.id] != nil }
        guard !rows.isEmpty else { return [:] }
        let shapes = rows.map { row -> JSONTextEdit.MemberRow in
            let split = row.path.firstIndex(of: .each) ?? row.path.count
            func keys(_ parts: ArraySlice<HarnessPathPart>) -> [String] {
                parts.compactMap { if case .key(let name) = $0 { return name } else { return nil } }
            }
            return (table: keys(row.path[..<split]), suffix: keys(row.path[min(split + 1, row.path.count)...]))
        }
        guard let found = find(data, shapes), found.count == rows.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(rows.map(\.id), found))
    }

    // MARK: - Assembling a reading

    private struct Entry {
        let layer: HarnessLayer
        var detail: String?   // the key a derived value comes from
        let value: HarnessValue
        let ignored: Bool
    }

    private static func reading(for row: HarnessSetting, instance: String?, in layers: [ParsedLayer],
                               fileNames: [String: [String]]) -> HarnessReading? {
        var entries: [Entry] = []
        switch row.read {
        case .fixed:
            return nil
        case .fileNames(_, let suffix):
            var seen = Set<HarnessLayer>()
            for parsed in layers where seen.insert(parsed.layer).inserted {
                let names = agentNames(fileNames[parsed.layer.rawValue] ?? [], suffix: suffix)
                if !names.isEmpty { entries.append(Entry(layer: parsed.layer, value: .list(names), ignored: false)) }
            }
        default:
            let slot = Slot(id: row.id, instance: instance)
            let attributionSet = layers.contains { parsed in
                ["claude.commitTrailer", "claude.prLine"].contains {
                    parsed.facts?.values[Slot(id: $0, instance: nil)] != nil
                }
            }
            for parsed in layers {
                let set = parsed.facts?.values[slot] ?? sharedEffort(for: row, in: parsed)
                let offKey = set == nil
                    ? attributionOffKey(for: row, in: parsed, of: layers, attributionSet: attributionSet) : nil
                guard let value = set ?? offKey.map({ _ in .string("") }) else { continue }
                let ignored = ClaudePrecedence.isIgnored(row.id, value, in: parsed.layer, attributionSet: attributionSet)
                entries.append(Entry(layer: parsed.layer, detail: offKey, value: value, ignored: ignored))
            }
        }

        let combined = combine(row, entries.filter { !$0.ignored }, in: layers)
        var environment = ClaudePrecedence.variable(for: row) { name in
            layers.lazy.compactMap { $0.facts?.environment[name] }.first
        }
        // A file that already holds what the variable would force decides for itself.
        if ClaudePrecedence.switchVariables[row.id] != nil, environment?.value == combined?.value { environment = nil }
        var layerValues = entries.map {
            HarnessLayerValue(layer: $0.layer, detail: $0.detail, value: $0.value, ignored: $0.ignored)
        }
        if let environment {
            layerValues.insert(HarnessLayerValue(layer: .environment, detail: environment.key,
                                                 value: environment.value), at: 0)
        }
        guard instance != nil || row.shownWhenUnset || !layerValues.isEmpty else { return nil }

        var reading = HarnessReading(id: row.id, instance: instance, layers: layerValues)
        if let instance {
            let user = layers.first { $0.layer == .user }
            // Held only when the editor can address the member: its name passes the writer's member check,
            // and its key (or the one under it that the row sets) appears once in the file.
            let repeated = user?.facts?.repeated[row.id].map { $0.everyMember || $0.members.contains(instance) } ?? false
            reading.inUserFile = (user?.facts?.members[row.id]?.contains(instance) ?? false)
                && !repeated && HarnessWriteGuard.isMember(instance, of: .claude)
        }
        if let environment {
            reading.value = environment.value
            reading.origin = .environment
            reading.originDetail = environment.key
        } else if let combined {
            reading.value = combined.value
            reading.origin = combined.origin
        }
        return reading
    }

    /// The top-level `effortLevel` a project's file gives a model it has no entry for. Current models ignore
    /// that key in the user's own file.
    private static func sharedEffort(for row: HarnessSetting, in parsed: ParsedLayer) -> HarnessValue? {
        guard row.id == "claude.effort", parsed.layer == .project || parsed.layer == .local else { return nil }
        return parsed.facts?.values[Slot(id: "claude.effortAll", instance: nil)]
    }

    /// The key that empties an attribution text a file does not name: `attribution` set to `false`, or the
    /// old `includeCoAuthoredBy: false` while no file sets either text.
    private static func attributionOffKey(for row: HarnessSetting, in parsed: ParsedLayer, of layers: [ParsedLayer],
                                          attributionSet: Bool) -> String? {
        guard row.id == "claude.commitTrailer" || row.id == "claude.prLine", let facts = parsed.facts else { return nil }
        if facts.attributionOff { return "attribution" }
        let old = Slot(id: "claude.coAuthored", instance: nil)
        guard !attributionSet, facts.values[old] == .bool(false),
              layers.first(where: { $0.facts?.values[old] != nil })?.layer == parsed.layer else { return nil }
        return "includeCoAuthoredBy"
    }

    /// What is in effect, from the layers that count, highest first. A scalar or a presence comes from the
    /// layer `ClaudePrecedence` names. A list is the union, in layer order, without the
    /// project servers a file rejects; counts add up, except that a marketplace two files name is one; plugin
    /// switches merge by name with the highest layer's on or off.
    private static func combine(_ row: HarnessSetting, _ live: [Entry],
                                in layers: [ParsedLayer]) -> (value: HarnessValue, origin: HarnessLayer)? {
        guard let top = live.first else { return nil }
        switch row.read {
        case .names, .merged, .fileNames:
            if ClaudePrecedence.oneFileOnly.contains(row.id) { return (top.value, top.layer) }
            var seen = Set<String>()
            var items: [String] = []
            if row.id == "claude.mcpOn" {
                for parsed in layers {
                    guard case .list(let rejected)? = parsed.facts?.values[Slot(id: "claude.mcpOff", instance: nil)]
                    else { continue }
                    seen.formUnion(rejected)
                }
            }
            for entry in live {
                guard case .list(let list) = entry.value else { continue }
                for item in list where seen.insert(item).inserted { items.append(item) }
            }
            if items.isEmpty, !seen.isEmpty { return nil }
            return (.list(Array(items.prefix(maxListItems))), top.layer)
        case .count:
            if row.id == "claude.marketplaces" {
                let names = layers.reduce(into: Set<String>()) { $0.formUnion($1.facts?.marketplaces ?? []) }
                return (.count(names.count), top.layer)
            }
            let total = live.reduce(0) { sum, entry in
                if case .count(let number) = entry.value { return sum + number }
                return sum
            }
            return (.count(total), top.layer)
        case .enabledMembers:
            var state: [String: String] = [:]
            for entry in live.reversed() {
                guard case .list(let list) = entry.value else { continue }
                for item in list {
                    if item.hasPrefix("on:") { state[String(item.dropFirst(3))] = "on" }
                    else if item.hasPrefix("off:") { state[String(item.dropFirst(4))] = "off" }
                }
            }
            let merged = state.keys.sorted().prefix(maxListItems).map { "\(state[$0] ?? "off"):\($0)" }
            return (.list(Array(merged)), top.layer)
        default:
            return ClaudePrecedence.winner(row.id, live, layer: \.layer, value: \.value).map { ($0.value, $0.layer) }
        }
    }

    /// File names that end in the row's suffix, without a path, hidden-file or control character in
    /// them, sorted and without repeats.
    private static func agentNames(_ names: [String], suffix: String) -> [String] {
        let kept = names.filter { name in
            name.hasSuffix(suffix) && name.count > suffix.count && !name.hasPrefix(".") && !name.contains("/")
        }
        return Array(Set(kept.map(clean)).sorted().prefix(maxListItems))
    }
}

// MARK: - What one file says

private struct Slot: Hashable {
    let id: String
    let instance: String?
}

/// What one valid settings file holds for the catalog's rows and nothing else.
private struct LayerFacts {
    var values: [Slot: HarnessValue] = [:]
    var members: [String: [String]] = [:]       // row id: the members of an `each` table, as written
    var repeated: [String: JSONTextEdit.RepeatedMembers] = [:]   // row id: members the editor cannot address
    var environment: [String: String] = [:]     // the `env` members in `ProbePlan.environmentKeys` that this file sets
    var marketplaces: Set<String> = []          // names, only to count one that two files share once
    var attributionOff = false                  // `attribution` is `false`, not a table
}

/// The catalog's Claude rows that are read from a file, and the `env` members that override them.
private enum ProbePlan {
    static let rows: [HarnessSetting] = HarnessCatalog.all.filter { $0.harness == .claude }

    static let environmentKeys: [String] = {
        var seen = Set<String>()
        return (rows.compactMap(\.envOverride) + ClaudePrecedence.switchVariables.values.map(\.name)
            + [ClaudePrecedence.windowVariable]).filter { seen.insert($0).inserted }
    }()
}

private struct DynamicKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private typealias Table = KeyedDecodingContainer<DynamicKey>

/// Decodes a document into `LayerFacts`. Every read is `try?`: a wrong type makes that one key
/// absent, and only a document that is not an object fails.
private struct SettingsProbe: Decodable {
    let facts: LayerFacts

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: DynamicKey.self)
        var facts = LayerFacts()
        for row in ProbePlan.rows where !row.path.isEmpty {
            if let split = row.path.firstIndex(of: .each) {
                Self.probeMembers(of: row, splitAt: split, root: root, into: &facts)
            } else if let value = Self.value(of: row, paths: [row.path] + row.alsoPaths, root: root) {
                facts.values[Slot(id: row.id, instance: nil)] = value
            }
        }
        if let table = Self.table(root, ["extraKnownMarketplaces"]) {
            facts.marketplaces = Set(table.allKeys.map(\.stringValue))
        }
        facts.attributionOff = (try? root.decode(Bool.self, forKey: DynamicKey("attribution"))) == false
        if let env = Self.table(root, ["env"]) {
            for key in ProbePlan.environmentKeys {
                // Only the members the catalog names; never `allKeys` on `env`.
                if let text = try? env.decode(String.self, forKey: DynamicKey(key)), !text.isEmpty {
                    facts.environment[key] = ClaudeSettingsProjection.clean(text)
                }
            }
        }
        self.facts = facts
    }

    private static func names(_ parts: ArraySlice<HarnessPathPart>) -> [String] {
        parts.compactMap { part in
            if case .key(let name) = part { return name }
            return nil
        }
    }

    private static func table(_ container: Table, _ keys: [String]) -> Table? {
        var current = container
        for key in keys {
            guard let next = try? current.nestedContainer(keyedBy: DynamicKey.self, forKey: DynamicKey(key)) else {
                return nil
            }
            current = next
        }
        return current
    }

    /// `modelSettings.*.effortLevel`: the members that are tables, and the leaf under each.
    private static func probeMembers(of row: HarnessSetting, splitAt split: Int, root: Table, into facts: inout LayerFacts) {
        let suffix = names(row.path[(split + 1)...])
        guard let leaf = suffix.last,
              let parent = table(root, names(row.path[..<split])) else { return }
        var members: [String] = []
        for key in parent.allKeys.map(\.stringValue).sorted().prefix(ClaudeSettingsProjection.maxListItems) {
            guard let member = try? parent.nestedContainer(keyedBy: DynamicKey.self, forKey: DynamicKey(key)) else { continue }
            // A name the cleaning would alter cannot be written back, because the editor matches the file's
            // raw keys, so it is not offered.
            let name = ClaudeSettingsProjection.clean(key)
            guard name == key else { continue }
            members.append(name)
            if let holder = table(member, Array(suffix.dropLast())),
               let value = value(of: row, in: holder, key: leaf) {
                facts.values[Slot(id: row.id, instance: name)] = value
            }
        }
        if !members.isEmpty { facts.members[row.id] = members }
    }

    /// One row's value in this file. A row with several keys takes the first scalar that is set and
    /// adds up the counts.
    private static func value(of row: HarnessSetting, paths: [[HarnessPathPart]], root: Table) -> HarnessValue? {
        var found: [HarnessValue] = []
        for path in paths {
            let keys = names(path[...])
            guard let leaf = keys.last, let holder = table(root, Array(keys.dropLast())),
                  let value = value(of: row, in: holder, key: leaf) else { continue }
            found.append(value)
        }
        guard let first = found.first else { return nil }
        guard case .count = row.read else { return first }
        let total = found.reduce(0) { sum, value in
            if case .count(let number) = value { return sum + number }
            return sum
        }
        return .count(total)
    }

    private static func value(of row: HarnessSetting, in holder: Table, key: String) -> HarnessValue? {
        let name = DynamicKey(key)
        switch row.read {
        case .scalar:
            if let text = try? holder.decode(String.self, forKey: name) { return .string(ClaudeSettingsProjection.clean(text)) }
            if let flag = try? holder.decode(Bool.self, forKey: name) { return .bool(flag) }
            if let number = try? holder.decode(Int.self, forKey: name) { return .int(number) }
            return nil
        case .presence:
            // The value is never decoded: a command or a URL stays in the file.
            guard holder.contains(name), (try? holder.decodeNil(forKey: name)) == false else { return nil }
            return .present
        case .names, .merged:
            guard let items = try? holder.decode([String].self, forKey: name) else { return nil }
            return .list(items.prefix(ClaudeSettingsProjection.maxListItems).map(ClaudeSettingsProjection.clean))
        case .count:
            return count(of: row, in: holder, name: name).map { .count($0) }
        case .enabledMembers:
            guard let switches = try? holder.decode([String: Bool].self, forKey: name) else { return nil }
            // "on:<name>" and "off:<name>", the encoding the Codex projection uses. A decoded table has
            // no order, so the names are sorted.
            let items = switches.keys.sorted().prefix(ClaudeSettingsProjection.maxListItems).map {
                (switches[$0] == true ? "on:" : "off:") + ClaudeSettingsProjection.clean($0)
            }
            return .list(Array(items))
        case .fileNames, .fixed:
            return nil
        }
    }

    private static func count(of row: HarnessSetting, in holder: Table, name: DynamicKey) -> Int? {
        if row.id == "claude.hooks" { return (try? holder.decode(HookEvents.self, forKey: name))?.others }
        if let items = try? holder.decode([Skipped].self, forKey: name) { return items.count }
        if let members = try? holder.nestedContainer(keyedBy: DynamicKey.self, forKey: name) { return members.allKeys.count }
        return nil
    }
}

/// Reads nothing: it only lets an array be counted.
private struct Skipped: Decodable {
    init(from decoder: Decoder) throws {}
}

/// `hooks`: how many entries are not Bellhop's own. The only code that looks at a hook's command.
private struct HookEvents: Decodable {
    let others: Int

    init(from decoder: Decoder) throws {
        let events = try decoder.container(keyedBy: DynamicKey.self)
        var total = 0
        for event in events.allKeys {
            guard let groups = try? events.decode([HookGroup].self, forKey: event) else { continue }
            total += groups.reduce(0) { $0 + $1.others }
        }
        others = total
    }
}

private struct HookGroup: Decodable {
    let others: Int

    init(from decoder: Decoder) throws {
        let group = try decoder.container(keyedBy: DynamicKey.self)
        if let entries = try? group.decode([HookEntry].self, forKey: DynamicKey("hooks")) {
            others = entries.filter { !$0.isBellhop }.count
        } else {
            others = try HookEntry(from: decoder).isBellhop ? 0 : 1
        }
    }
}

private struct HookEntry: Decodable {
    let isBellhop: Bool

    init(from decoder: Decoder) throws {
        let entry = try decoder.container(keyedBy: DynamicKey.self)
        // The command is compared and dropped here. It is never stored, logged or returned.
        let command = try? entry.decode(String.self, forKey: DynamicKey("command"))
        isBellhop = command?.contains("bellhop-hook") ?? false
    }
}

// MARK: - Syntax

/// RFC 8259, and nothing more: no comments, no trailing commas, `-` and `01` are not numbers. It
/// builds nothing. A leading UTF-8 byte-order mark is skipped, and the bytes must be UTF-8.
private struct JSONSyntax {
    private let bytes: [UInt8]
    private var index = 0
    /// The editor's own limit: a file the reader accepts must be one the writer can edit.
    private static let maxDepth = JSONTextEdit.maxDepth

    static func isValid(_ data: Data) -> Bool {
        var syntax = JSONSyntax(bytes: [UInt8](data))
        return syntax.isUTF8() && syntax.document()
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private func isUTF8() -> Bool {
        var iterator = bytes.makeIterator()
        var parser = UTF8()
        while true {
            switch parser.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    private mutating func document() -> Bool {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
        skipSpace()
        guard value(depth: 0) else { return false }
        skipSpace()
        return index == bytes.count
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func skipSpace() {
        while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
    }

    private mutating func value(depth: Int) -> Bool {
        guard depth <= Self.maxDepth, let byte = current else { return false }
        switch byte {
        case UInt8(ascii: "{"): return object(depth: depth)
        case UInt8(ascii: "["): return array(depth: depth)
        case UInt8(ascii: "\""): return string()
        case UInt8(ascii: "t"): return literal("true")
        case UInt8(ascii: "f"): return literal("false")
        case UInt8(ascii: "n"): return literal("null")
        default: return number()
        }
    }

    private mutating func literal(_ word: StaticString) -> Bool {
        let expected = Array(word.withUTF8Buffer { Array($0) })
        guard index + expected.count <= bytes.count,
              Array(bytes[index..<index + expected.count]) == expected else { return false }
        index += expected.count
        return true
    }

    private mutating func object(depth: Int) -> Bool {
        index += 1
        skipSpace()
        if current == UInt8(ascii: "}") { index += 1; return true }
        while true {
            skipSpace()
            guard current == UInt8(ascii: "\""), string() else { return false }
            skipSpace()
            guard current == UInt8(ascii: ":") else { return false }
            index += 1
            skipSpace()
            guard value(depth: depth + 1) else { return false }
            skipSpace()
            switch current {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "}"): index += 1; return true
            default: return false
            }
        }
    }

    private mutating func array(depth: Int) -> Bool {
        index += 1
        skipSpace()
        if current == UInt8(ascii: "]") { index += 1; return true }
        while true {
            skipSpace()
            guard value(depth: depth + 1) else { return false }
            skipSpace()
            switch current {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "]"): index += 1; return true
            default: return false
            }
        }
    }

    private mutating func string() -> Bool {
        index += 1
        while let byte = current {
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return true
            case 0..<0x20:
                return false
            case UInt8(ascii: "\\"):
                index += 1
                guard let escape = current else { return false }
                if escape == UInt8(ascii: "u") {
                    index += 1
                    for _ in 0..<4 {
                        guard let digit = current, Self.isHex(digit) else { return false }
                        index += 1
                    }
                } else if "\"\\/bfnrt".utf8.contains(escape) {
                    index += 1
                } else {
                    return false
                }
            default:
                index += 1
            }
        }
        return false
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    private func isDigit(_ byte: UInt8?) -> Bool {
        guard let byte else { return false }
        return (0x30...0x39).contains(byte)
    }

    private mutating func digits() -> Bool {
        guard isDigit(current) else { return false }
        while isDigit(current) { index += 1 }
        return true
    }

    private mutating func number() -> Bool {
        if current == UInt8(ascii: "-") { index += 1 }
        guard let first = current, isDigit(first) else { return false }
        if first == UInt8(ascii: "0") { index += 1 } else { _ = digits() }
        if current == UInt8(ascii: ".") {
            index += 1
            guard digits() else { return false }
        }
        if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
            index += 1
            if current == UInt8(ascii: "+") || current == UInt8(ascii: "-") { index += 1 }
            guard digits() else { return false }
        }
        return true
    }
}
