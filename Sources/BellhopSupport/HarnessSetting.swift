import Foundation

// The catalog of harness settings Bellhop shows: one declarative table. Pure data and pure
// functions; nothing here opens a file or starts a process.

public enum Harness: String, Codable, CaseIterable, Sendable { case claude, codex }
public enum HarnessGroup: String, CaseIterable, Sendable {
    case model, context, subagents, permissions, tools, git, notifications, privacy, provider
}
public enum HarnessKind: Sendable { case choice, toggle, list, info }
public enum HarnessTier: String, Sendable { case edit, toggle, view, perm, never }
public enum HarnessApplies: Sendable { case newSessions, live, reload, restart, unknown }
public enum HarnessPathPart: Equatable, Sendable { case key(String), each }   // `each`: one row per member

public enum HarnessRead: Equatable, Sendable {
    case scalar            // a string, an integer or a boolean, as written
    case presence          // "Set" or nothing: the value never leaves the hook
    case names             // an array of strings, or the keys of a table
    case count             // how many members, and nothing else
    case enabledMembers    // the keys of a table with each member's on or off
    case merged            // a Claude list that merges across layers: the items and each one's layer
    case fileNames(directory: String, suffix: String)   // names in a folder of the harness home; no file is opened
    case fixed(String)     // a note; nothing is read
}

public enum HarnessValue: Equatable, Sendable {   // Codable by hand: HarnessContract.swift
    case string(String), int(Int), bool(Bool), list([String]), count(Int), present
}
public struct HarnessOption: Equatable, Sendable {
    public let value: HarnessValue?   // nil: remove the key
    public let name: String
    public init(value: HarnessValue?, name: String) {
        self.value = value
        self.name = name
    }
}
public enum HarnessSide: Equatable, Sendable { case write(HarnessValue), remove, notOffered }
public enum HarnessOptions: Equatable, Sendable {
    case fixed([HarnessOption])              // a closed list in the table
    case models                              // Codex: model/list. Claude: the aliases and the known model IDs
    case efforts(ofModel: String)            // what the model named by that setting id advertises
    case serviceTiers(ofModel: String)
    case profiles                            // permissionProfile/list, minus `:danger-full-access` and what requirements forbid
    case onOff(on: HarnessSide, off: HarnessSide)
    case members                             // add or remove one validated list item
}
/// `byRank`: a raw value's rank, lower is more careful. A value missing from the map, and the
/// unset state when `unset` is nil, cannot be ranked.
/// `toValue`: the one value that widens what the agent can reach outside the machine. Moving to it
/// from any other value loosens. So does removing the user's value (Default), because another layer or
/// the harness's own default may then supply that widest value; Bellhop cannot rule it out. Moving to
/// another value, or staying on the widest one, does not.
public enum HarnessLoosens: Equatable, Sendable { case never, byRank([String: Int], unset: Int?), toValue(HarnessValue) }

public struct HarnessWrite: Equatable, Sendable {
    public let options: HarnessOptions
    public let unsetName: String?            // the name of the entry that removes the key ("Default"), or nil
    public let loosens: HarnessLoosens
    public let existingMembersOnly: Bool     // for an `each` path: never create a member

    public init(options: HarnessOptions, unsetName: String? = nil, loosens: HarnessLoosens = .never,
                existingMembersOnly: Bool = false) {
        self.options = options
        self.unsetName = unsetName
        self.loosens = loosens
        self.existingMembersOnly = existingMembersOnly
    }
}

public struct HarnessSetting: Equatable, Sendable {
    public let id: String                    // "claude.model": unique, stable, the contract's key
    public let harness: Harness
    public let group: HarnessGroup
    public let label: String                 // the row's exact label; an `each` row appends " · <member>"
    public let path: [HarnessPathPart]
    public let kind: HarnessKind
    public let tier: HarnessTier
    public let read: HarnessRead
    public let write: HarnessWrite?          // nil: Bellhop never writes it
    public let applies: HarnessApplies
    public let consequence: String?          // the confirm line's first sentence, when the default is not enough
    public let shownWhenUnset: Bool          // false: the row appears only when a layer sets it
    public let envOverride: String?          // Claude: the `env` member that beats this key, shown as "Environment"
    /// Further keys the same row reads, after `path`. Two Claude rows (`autoModeOff`, `autoRules`)
    /// read several keys; the defaulted member leaves the other rows' declarations as they are.
    public let alsoPaths: [[HarnessPathPart]]
    /// What the page says for a row nothing sets, when "Default" would mislead: a toggle's default
    /// state ("On", "Off"), "None", "Same as session", "30 days".
    /// Display only, apart from `write`: its `unsetName` is the entry that removes the key and
    /// must read the same.
    public let unsetText: String?
    public let explanation: String           // one sentence: what the setting does

    public init(id: String, harness: Harness, group: HarnessGroup, label: String, path: [HarnessPathPart],
                kind: HarnessKind, tier: HarnessTier, read: HarnessRead, write: HarnessWrite? = nil,
                applies: HarnessApplies = .unknown, consequence: String? = nil, shownWhenUnset: Bool = true,
                envOverride: String? = nil, alsoPaths: [[HarnessPathPart]] = [], unsetText: String? = nil,
                explanation: String = "") {
        self.id = id
        self.harness = harness
        self.group = group
        self.label = label
        self.path = path
        self.kind = kind
        self.tier = tier
        self.read = read
        self.write = write
        self.applies = applies
        self.consequence = consequence
        self.shownWhenUnset = shownWhenUnset
        self.envOverride = envOverride
        self.alsoPaths = alsoPaths
        self.unsetText = unsetText
        self.explanation = explanation
    }
}

public enum HarnessCatalog {
    /// Every row, Claude Code first, each harness in the order the Agents page shows its rows.
    public static let all: [HarnessSetting] = HarnessTable.claude + HarnessTable.codex

    private static let byID: [String: HarnessSetting] = Dictionary(all.map { ($0.id, $0) },
                                                                    uniquingKeysWith: { first, _ in first })

    public static func setting(_ id: String) -> HarnessSetting? { byID[id] }

    public static func settings(_ harness: Harness, _ group: HarnessGroup) -> [HarnessSetting] {
        all.filter { $0.harness == harness && $0.group == group }
    }

    /// The choices for one row, from the table and the snapshot, with the snapshot's `requirements`
    /// applied. The app draws from it and the hook validates a write against it with a fresh
    /// snapshot, so the two cannot disagree.
    ///
    /// A row with no `write` has no choices. The entry that removes the key (`unsetName`) comes
    /// first, with a nil value; a toggle's two sides stand in for it. A value already in the user's
    /// layer that is a model, effort or service tier the lists do not offer is kept at the end, so a
    /// hand-set value is never silently lost.
    public static func options(for setting: HarnessSetting, instance: String?, in snapshot: HarnessSnapshot) -> [HarnessOption] {
        guard let write = setting.write else { return [] }
        let unset = write.unsetName.map { [HarnessOption(value: nil, name: $0)] } ?? []
        let current = userValue(of: setting.id, instance: instance, in: snapshot)
        switch write.options {
        case .fixed(let list):
            return unset + narrow(list, for: setting, requirements: snapshot.requirements)
        case .models:
            let models = setting.harness == .claude
                ? claudeModels(current: current, in: snapshot)
                : codexModels(current: current, in: snapshot)
            return unset + models
        case .efforts(let ofModel):
            let model = resolvedModel(ofModel, in: snapshot)
            let efforts = (model?.efforts ?? []).filter(isEffortWord)
            let named = efforts.map { HarnessOption(value: .string($0), name: effortName($0)) }
            return unset + keepCurrent(named, current: current, valid: isEffortWord, name: effortName)
        case .serviceTiers(let ofModel):
            let model = resolvedModel(ofModel, in: snapshot)
            let tiers = (model?.tiers ?? []).filter { isEffortWord($0.id) }
            let named = tiers.map { HarnessOption(value: .string($0.id), name: $0.name.isEmpty ? $0.id : $0.name) }
            return unset + keepCurrent(named, current: current, valid: isEffortWord, name: { $0 })
        case .profiles:
            return unset + profiles(in: snapshot)
        case .onOff(let on, let off):
            return side(on, name: "On") + side(off, name: "Off")
        case .members:
            return []
        }
    }

    /// For a `byRank` row, true unless the change is a tightening one: both ends have a rank and the
    /// target's is lower. Anything else loosens, an unchanged value included, because a change from
    /// or to a value Bellhop cannot rank is never a tightening one. For a `toValue` row, true when
    /// the user's value is not already that value and the target is that value or the unset state.
    /// `.never` rows, and rows with no `write`, return false.
    public static func loosens(_ setting: HarnessSetting, from current: HarnessValue?, to target: HarnessValue?) -> Bool {
        guard let write = setting.write else { return false }
        switch write.loosens {
        case .never:
            return false
        case .byRank(let ranks, let unset):
            func rank(_ value: HarnessValue?) -> Int? {
                guard let value else { return unset }
                guard case .string(let raw) = value else { return nil }
                return ranks[raw]
            }
            guard let from = rank(current), let to = rank(target) else { return true }
            return !(to < from)
        case .toValue(let widest):
            guard current != widest else { return false }
            return target == widest || target == nil
        }
    }

    // MARK: - Readings

    /// What the user's own layer holds for a row: the one value a write replaces.
    private static func userValue(of id: String, instance: String?, in snapshot: HarnessSnapshot) -> String? {
        let reading = snapshot.readings.first { $0.id == id && $0.instance == instance }
        guard let layer = reading?.layers.first(where: { $0.layer == .user }), case .string(let value) = layer.value
        else { return nil }
        return value
    }

    /// What is in effect for a row with no member.
    private static func effectiveString(_ id: String, in snapshot: HarnessSnapshot) -> String? {
        guard let reading = snapshot.readings.first(where: { $0.id == id && $0.instance == nil }),
              case .string(let value)? = reading.value else { return nil }
        return value
    }

    private static func effectiveList(_ id: String, in snapshot: HarnessSnapshot) -> [String]? {
        guard let reading = snapshot.readings.first(where: { $0.id == id && $0.instance == nil }),
              let value = reading.value else { return nil }
        switch value {
        case .list(let items): return items
        case .string(let item): return [item]
        default: return nil
        }
    }

    // MARK: - Models

    /// The Codex model that a row's choices follow: the one the named setting holds, else the
    /// session's model, else the one `model/list` marks as the default.
    private static func resolvedModel(_ ofModel: String, in snapshot: HarnessSnapshot) -> HarnessModel? {
        let id = effectiveString(ofModel, in: snapshot) ?? effectiveString("codex.model", in: snapshot)
        if let id, let known = snapshot.models.first(where: { $0.id == id }) { return known }
        guard id == nil else { return nil }
        return snapshot.models.first { $0.isDefault }
    }

    private static func codexModels(current: String?, in snapshot: HarnessSnapshot) -> [HarnessOption] {
        let listed = snapshot.models.filter { isModelID($0.id) }
            .map { HarnessOption(value: .string($0.id), name: $0.name.isEmpty ? $0.id : $0.name) }
        return keepCurrent(listed, current: current, valid: isModelID, name: { $0 })
    }

    /// The four aliases, then the model IDs already under `modelSettings`, then the current
    /// value, with the task model picker's matching: case and `[1m]` ignored, deny beats allow, and denying any model
    /// of a family hides its alias.
    private static func claudeModels(current: String?, in snapshot: HarnessSnapshot) -> [HarnessOption] {
        func entries(_ id: String) -> [String]? {
            effectiveList(id, in: snapshot)?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let allowed = entries(ClaudeKeys.allowed)
        let allowedKeys = allowed.map { Set($0.map(normalize)) }
        // Claude Code reads its deny list from managed settings alone, so one in a file Bellhop reads has no
        // value in effect. Its models are still not offered.
        let listed = snapshot.readings.first { $0.id == ClaudeKeys.denied && $0.value == nil }?.layers ?? []
        let denied = (entries(ClaudeKeys.denied) ?? listed.flatMap { layer -> [String] in
            if case .list(let items) = layer.value { return items } else { return [] }
        }).map(normalize)
        var seen = Set<String>()
        var result: [HarnessOption] = []
        func add(_ id: String) {
            let key = normalize(id)
            guard !seen.contains(key), isModelID(id), !isDenied(key, denied) else { return }
            seen.insert(key)
            let name = ClaudeModelAliases.aliases.contains(key) ? key.capitalized : id
            result.append(HarnessOption(value: .string(id), name: name))
        }
        func admitted(_ id: String) -> Bool { allowedKeys?.contains(normalize(id)) ?? true }

        if let allowed, let allowedKeys {
            for alias in ClaudeModelAliases.aliases where allowedKeys.contains(alias) { add(alias) }
            for entry in allowed where !ClaudeModelAliases.aliases.contains(normalize(entry)) { add(entry) }
        } else {
            ClaudeModelAliases.aliases.forEach(add)
        }
        let members = snapshot.readings.compactMap { reading -> String? in
            reading.instance != nil && ClaudeKeys.perModel.contains(reading.id) ? reading.instance : nil
        }
        for member in members where admitted(member) { add(member) }
        if let current, admitted(current) { add(current) }
        return result
    }

    private enum ClaudeKeys {
        static let allowed = "claude.allowedModels"
        static let denied = "claude.blockedModels"
        static let perModel: Set<String> = ["claude.effort", "claude.compactAtModel"]
    }

    private static func normalize(_ entry: String) -> String {
        var text = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix("[1m]") { text.removeLast(4) }
        return text
    }

    private static func isDenied(_ target: String, _ denied: [String]) -> Bool {
        let family = ClaudeModelAliases.family(of: target)
        let isAlias = ClaudeModelAliases.aliases.contains(target)
        return denied.contains { entry in
            if entry == target { return true }
            if let family, entry == family { return true }
            return isAlias && ClaudeModelAliases.family(of: entry) == target
        }
    }

    // MARK: - Profiles, sides, requirements

    private static func profiles(in snapshot: HarnessSnapshot) -> [HarnessOption] {
        let permitted = snapshot.requirements?.allowedPermissionProfiles
        let kept = snapshot.profiles.filter { profile in
            profile.allowed && profile.id != ":danger-full-access" && isProfileID(profile.id)
                && (permitted == nil || permitted?[profile.id] == true)
        }
        let builtIn = kept.filter { $0.id.hasPrefix(":") }
        return (builtIn + kept.filter { !$0.id.hasPrefix(":") })
            .map { HarnessOption(value: .string($0.id), name: profileName($0.id)) }
    }

    private static func side(_ side: HarnessSide, name: String) -> [HarnessOption] {
        switch side {
        case .write(let value): return [HarnessOption(value: value, name: name)]
        case .remove: return [HarnessOption(value: nil, name: name)]
        case .notOffered: return []
        }
    }

    /// A requirement that lists values narrows the rows it names; a nil list restricts nothing.
    /// `sandbox_mode` is never written, so its list narrows nothing here.
    private static func narrow(_ options: [HarnessOption], for setting: HarnessSetting,
                               requirements: HarnessRequirements?) -> [HarnessOption] {
        guard setting.harness == .codex, let requirements else { return options }
        let allowed: [String]?
        switch setting.path {
        case [.key("approval_policy")]: allowed = requirements.allowedApprovalPolicies
        case [.key("web_search")]: allowed = requirements.allowedWebSearchModes
        default: allowed = nil
        }
        guard let allowed else { return options }
        return options.filter { option in
            guard case .string(let value)? = option.value else { return true }
            return allowed.contains(value)
        }
    }

    private static func keepCurrent(_ options: [HarnessOption], current: String?, valid: (String) -> Bool,
                                    name: (String) -> String) -> [HarnessOption] {
        guard let current, valid(current), !options.contains(where: { $0.value == .string(current) })
        else { return options }
        return options + [HarnessOption(value: .string(current), name: name(current))]
    }

    // MARK: - Names and value classes

    private static func effortName(_ word: String) -> String {
        switch word {
        case "xhigh": return "Extra high"
        default: return word.prefix(1).uppercased() + word.dropFirst()
        }
    }

    private static func profileName(_ id: String) -> String {
        switch id {
        case ":read-only": return "Read only"
        case ":workspace": return "Workspace"
        default: return id
        }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    /// 1 to 128 characters, the first a letter or digit, the rest letters, digits or `. _ - : / @ [ ]`.
    static func isModelID(_ text: String) -> Bool {
        guard (1...128).contains(text.utf8.count), let first = text.unicodeScalars.first,
              isLetter(first) || isDigit(first) else { return false }
        return text.unicodeScalars.allSatisfy { isLetter($0) || isDigit($0) || ".-_:/@[]".unicodeScalars.contains($0) }
    }

    /// 1 to 32 characters, a lowercase letter, then lowercase letters, digits, `_` or `-`.
    static func isEffortWord(_ text: String) -> Bool {
        guard (1...32).contains(text.utf8.count), let first = text.unicodeScalars.first,
              ("a"..."z").contains(first) else { return false }
        return text.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || isDigit($0) || $0 == "_" || $0 == "-" }
    }

    /// An optional leading `:`, then 1 to 64 letters, digits, `_`, `-` or `.`.
    static func isProfileID(_ text: String) -> Bool {
        let body = text.hasPrefix(":") ? String(text.dropFirst()) : text
        guard (1...64).contains(body.utf8.count), text != ":danger-full-access" else { return false }
        return body.unicodeScalars.allSatisfy { isLetter($0) || isDigit($0) || "_-.".unicodeScalars.contains($0) }
    }
}

// MARK: - The table

/// Rows with no `write` are shown and never edited. `*` in a path is the `each` part.
private enum HarnessTable {
    static func keys(_ parts: String...) -> [HarnessPathPart] {
        parts.map { $0 == "*" ? .each : .key($0) }
    }

    // MARK: Writes

    static func texts(_ pairs: (String, String)...) -> [HarnessOption] {
        pairs.map { HarnessOption(value: .string($0.0), name: $0.1) }
    }

    static let efforts = texts(("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Extra high"))

    /// The token counts offered for compaction. Every one is a multiple of 1,000, so its name is
    /// the thousands and ",000".
    static let tokenCounts = [100_000, 150_000, 200_000, 300_000, 400_000, 500_000, 750_000]

    static func tokens(auto: Bool = false) -> [HarnessOption] {
        (auto ? [HarnessOption(value: .string("auto"), name: "Auto")] : [])
            + tokenCounts.map { HarnessOption(value: .int($0), name: "\($0 / 1000),000") }
    }

    /// A choice among fixed values, with the entry that removes the key.
    static func choice(_ options: [HarnessOption], unset: String, loosens: HarnessLoosens = .never,
                       existingMembersOnly: Bool = false) -> HarnessWrite {
        HarnessWrite(options: .fixed(options), unsetName: unset, loosens: loosens,
                     existingMembersOnly: existingMembersOnly)
    }

    /// A switch whose "on" is the harness's default: off writes `false`, on removes the key.
    static let defaultOn = HarnessWrite(options: .onOff(on: .remove, off: .write(.bool(false))))
    /// A switch that is off by default: on writes `true`, off removes the key.
    static let defaultOff = HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .remove))
    /// Attribution: on removes the key and gets the harness's own text, off writes an empty string.
    static let noTrailer = HarnessWrite(options: .onOff(on: .remove, off: .write(.string(""))))
    /// A switch that always holds an explicit `true` or `false`.
    static let explicitBool = HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .write(.bool(false))))

    static func row(_ harness: Harness, _ id: String, _ label: String, _ group: HarnessGroup,
                    _ path: [HarnessPathPart], _ kind: HarnessKind, _ tier: HarnessTier, _ read: HarnessRead,
                    applies: HarnessApplies = .unknown, shown: Bool = true, env: String? = nil,
                    also: [[HarnessPathPart]] = [], unset: String? = nil,
                    write: HarnessWrite? = nil) -> HarnessSetting {
        HarnessSetting(id: "\(harness.rawValue).\(id)", harness: harness, group: group, label: label, path: path,
                       kind: kind, tier: tier, read: read, write: write, applies: applies, consequence: nil,
                       shownWhenUnset: shown, envOverride: env, alsoPaths: also, unsetText: unset,
                       explanation: HarnessExplanation.byID["\(harness.rawValue).\(id)"] ?? "")
    }

    static let claude: [HarnessSetting] = {
        func r(_ id: String, _ label: String, _ group: HarnessGroup, _ path: [HarnessPathPart],
               _ kind: HarnessKind, _ tier: HarnessTier, _ read: HarnessRead, applies: HarnessApplies = .unknown,
               shown: Bool = true, env: String? = nil, also: [[HarnessPathPart]] = [],
               unset: String? = nil, write: HarnessWrite? = nil) -> HarnessSetting {
            row(.claude, id, label, group, path, kind, tier, read, applies: applies, shown: shown, env: env,
                also: also, unset: unset, write: write)
        }
        return [
            // Model
            r("model", "Model", .model, keys("model"), .choice, .edit, .scalar, applies: .newSessions,
              env: "ANTHROPIC_MODEL", write: HarnessWrite(options: .models, unsetName: "Default")),
            r("effort", "Effort", .model, keys("modelSettings", "*", "effortLevel"), .choice, .edit, .scalar,
              applies: .newSessions, env: "CLAUDE_CODE_EFFORT_LEVEL",
              write: choice(efforts, unset: "Default", existingMembersOnly: true)),
            r("effortAll", "Effort (all models)", .model, keys("effortLevel"), .info, .view, .scalar, shown: false,
              env: "CLAUDE_CODE_EFFORT_LEVEL"),
            r("effortCap", "Effort cap", .model, keys("maxEffortLevel"), .choice, .edit, .scalar, unset: "None",
              write: choice(efforts + texts(("max", "Max")), unset: "None")),
            r("fast", "Fast mode", .model, keys("fastMode"), .toggle, .toggle, .scalar, unset: "Off",
              write: defaultOff),
            r("fallback", "Fallback models", .model, keys("fallbackModel"), .list, .view, .names),
            r("allowedModels", "Allowed models", .model, keys("availableModels"), .list, .view, .names, shown: false),
            r("blockedModels", "Blocked models", .model, keys("deniedModels"), .list, .view, .names, shown: false),
            // Context
            // Compact at comes before Auto-compact; the per-model rows follow their own row.
            r("compactAt", "Compact at", .context, keys("autoCompactWindow"), .choice, .edit, .scalar,
              write: choice(tokens(), unset: "Default")),
            r("compactAtModel", "Compact at", .context, keys("modelSettings", "*", "autoCompactWindow"),
              .choice, .edit, .scalar, write: choice(tokens(auto: true), unset: "Default", existingMembersOnly: true)),
            r("compactOn", "Auto-compact", .context, keys("autoCompactEnabled"), .toggle, .toggle, .scalar,
              unset: "On", write: defaultOn),
            r("compactPct", "Compact at percent", .context, keys("env", "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"),
              .info, .view, .scalar, shown: false),
            r("idleCompact", "Idle compaction", .context, keys("idleCompaction"), .toggle, .toggle, .scalar,
              applies: .live, unset: "On", write: defaultOn),
            r("memory", "Auto memory", .context, keys("autoMemoryEnabled"), .toggle, .toggle, .scalar,
              unset: "On", write: defaultOn),
            r("memoryFolder", "Memory folder", .context, keys("autoMemoryDirectory"), .info, .never, .presence,
              shown: false),
            r("mdExcludes", "Excluded CLAUDE.md files", .context, keys("claudeMdExcludes"), .list, .never, .count,
              shown: false),
            // Subagents
            r("subagentModel", "Subagent model", .subagents, keys("env", "CLAUDE_CODE_SUBAGENT_MODEL"), .choice,
              .edit, .scalar, applies: .newSessions, unset: "Same as session",
              write: HarnessWrite(options: .models, unsetName: "Same as session")),
            r("subagentEffort", "Subagent effort", .subagents, keys("env", "CLAUDE_CODE_SUBAGENT_EFFORT"), .info,
              .view, .scalar, shown: false),
            r("agentFiles", "Custom agents", .subagents, [], .list, .view, .fileNames(directory: "agents", suffix: ".md")),
            r("startAgent", "Starts as", .subagents, keys("agent"), .info, .view, .scalar, shown: false),
            r("teammate", "Teammate mode", .subagents, keys("teammateMode"), .info, .view, .scalar, shown: false),
            r("bgIsolation", "Background isolation", .subagents, keys("worktree", "bgIsolation"), .info, .view,
              .scalar, shown: false),
            r("crossSession", "Cross-session messages", .subagents, keys("crossSessionInbound"), .info, .view,
              .scalar, shown: false),
            r("agentView", "Agent view off", .subagents, keys("disableAgentView"), .info, .view, .scalar, shown: false),
            // Permissions
            r("mode", "Mode", .permissions, keys("permissions", "defaultMode"), .choice, .perm, .scalar,
              applies: .newSessions),
            r("allow", "Allow", .permissions, keys("permissions", "allow"), .list, .perm, .merged, applies: .live),
            r("ask", "Ask", .permissions, keys("permissions", "ask"), .list, .perm, .merged, applies: .live),
            r("deny", "Deny", .permissions, keys("permissions", "deny"), .list, .perm, .merged, applies: .live),
            r("extraFolders", "Extra folders", .permissions, keys("permissions", "additionalDirectories"), .list,
              .perm, .names),
            r("blockBypass", "Block bypass mode", .permissions, keys("permissions", "disableBypassPermissionsMode"),
              .toggle, .perm, .scalar, unset: "Off"),
            r("autoModeOff", "Auto mode off", .permissions, keys("disableAutoMode"), .info, .view, .scalar,
              shown: false, also: [keys("permissions", "disableAutoMode")]),
            r("denyNoPrompt", "Deny instead of asking", .permissions, keys("permissions", "denyInsteadOfPrompting"),
              .info, .view, .scalar, shown: false),
            r("blockReads", "Block reads outside the folder", .permissions,
              keys("permissions", "blockReadsOutsideWorkingDirectories"), .info, .view, .scalar, shown: false),
            r("blockWrites", "Block writes outside the folder", .permissions,
              keys("permissions", "blockWritesOutsideWorkingDirectories"), .info, .view, .scalar, shown: false),
            r("warningHidden", "Bypass warning hidden", .permissions, keys("skipDangerousModePermissionPrompt"),
              .info, .never, .scalar, shown: false),
            r("autoRules", "Auto mode rules", .permissions, keys("autoMode", "environment"), .list, .perm, .count,
              also: [keys("autoMode", "allow"), keys("autoMode", "soft_deny"), keys("autoMode", "hard_deny")]),
            r("sandbox", "Sandbox", .permissions, keys("sandbox", "enabled"), .info, .view, .scalar),
            r("sandboxNetwork", "Sandbox network rules", .permissions, keys("sandbox", "network"), .list, .perm,
              .count, shown: false),
            r("sandboxFiles", "Sandbox file rules", .permissions, keys("sandbox", "filesystem"), .list, .perm,
              .count, shown: false),
            // Tools
            r("plugins", "Plugins", .tools, keys("enabledPlugins"), .list, .view, .enabledMembers),
            r("marketplaces", "Extra marketplaces", .tools, keys("extraKnownMarketplaces"), .list, .never, .count,
              shown: false),
            r("projectMcp", "All project MCP servers", .tools, keys("enableAllProjectMcpServers"), .info, .view,
              .scalar, shown: false),
            r("mcpOn", "Approved project servers", .tools, keys("enabledMcpjsonServers"), .list, .view, .names,
              shown: false),
            r("mcpOff", "Blocked project servers", .tools, keys("disabledMcpjsonServers"), .list, .view, .names,
              shown: false),
            r("hooks", "Hooks", .tools, keys("hooks"), .list, .view, .count),
            r("hooksOff", "All hooks off", .tools, keys("disableAllHooks"), .info, .view, .scalar, shown: false),
            r("statusLine", "Status line", .tools, keys("statusLine"), .info, .never, .presence, unset: "None"),
            // Git
            r("commitTrailer", "Add Claude to commits", .git, keys("attribution", "commit"), .toggle, .toggle, .scalar,
              unset: "On", write: noTrailer),
            r("prLine", "Add Claude to pull requests", .git, keys("attribution", "pr"), .toggle, .toggle, .scalar,
              unset: "On", write: noTrailer),
            r("coAuthored", "Co-authored-by (old key)", .git, keys("includeCoAuthoredBy"), .info, .view, .scalar,
              shown: false),
            // Notifications
            r("notify", "Notifications", .notifications, keys("preferredNotifChannel"), .choice, .edit, .scalar,
              write: choice(texts(("auto", "Automatic"), ("terminal_bell", "Terminal bell"), ("iterm2", "iTerm2"),
                                  ("kitty", "Kitty"), ("ghostty", "Ghostty"), ("notifications_disabled", "Off")),
                            unset: "Default")),
            r("outputStyle", "Output style", .notifications, keys("outputStyle"), .info, .view, .scalar, shown: false),
            // Privacy and updates
            r("remoteStart", "Remote Control at startup", .privacy, keys("remoteControlAtStartup"), .info, .view,
              .scalar, shown: false),
            r("remoteOff", "Remote Control off", .privacy, keys("disableRemoteControl"), .info, .view, .scalar,
              shown: false),
            r("retention", "Keep transcripts", .privacy, keys("cleanupPeriodDays"), .info, .view, .scalar,
              unset: "30 days"),
            r("telemetryOff", "Telemetry off", .privacy, keys("env", "DISABLE_TELEMETRY"), .info, .view, .presence,
              shown: false),
            r("doNotTrack", "Do not track", .privacy, keys("env", "DO_NOT_TRACK"), .info, .view, .presence,
              shown: false),
            r("errorsOff", "Error reports off", .privacy, keys("env", "DISABLE_ERROR_REPORTING"), .info, .view,
              .presence, shown: false),
            r("quietNetwork", "Non-essential traffic off", .privacy,
              keys("env", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"), .info, .view, .presence, shown: false),
            r("updates", "Update channel", .privacy, keys("autoUpdatesChannel"), .info, .view, .scalar),
            // Provider
            r("bedrock", "Bedrock", .provider, keys("env", "CLAUDE_CODE_USE_BEDROCK"), .info, .never, .presence,
              shown: false),
            r("vertex", "Vertex", .provider, keys("env", "CLAUDE_CODE_USE_VERTEX"), .info, .never, .presence,
              shown: false),
            r("endpoint", "Custom endpoint", .provider, keys("env", "ANTHROPIC_BASE_URL"), .info, .never, .presence,
              shown: false),
            r("keyHelper", "API key helper", .provider, keys("apiKeyHelper"), .info, .never, .presence, shown: false),
        ]
    }()

    static let codex: [HarnessSetting] = {
        func r(_ id: String, _ label: String, _ group: HarnessGroup, _ path: [HarnessPathPart],
               _ kind: HarnessKind, _ tier: HarnessTier, _ read: HarnessRead, applies: HarnessApplies = .unknown,
               shown: Bool = true, unset: String? = nil, write: HarnessWrite? = nil) -> HarnessSetting {
            row(.codex, id, label, group, path, kind, tier, read, applies: applies, shown: shown, unset: unset,
                write: write)
        }
        return [
            // Model
            r("model", "Model", .model, keys("model"), .choice, .edit, .scalar, applies: .newSessions,
              write: HarnessWrite(options: .models, unsetName: "Default")),
            r("effort", "Effort", .model, keys("model_reasoning_effort"), .choice, .edit, .scalar,
              applies: .newSessions,
              write: HarnessWrite(options: .efforts(ofModel: "codex.model"), unsetName: "Default")),
            r("planEffort", "Plan mode effort", .model, keys("plan_mode_reasoning_effort"), .choice, .edit, .scalar,
              applies: .newSessions,
              write: HarnessWrite(options: .efforts(ofModel: "codex.model"), unsetName: "Default")),
            r("speed", "Speed", .model, keys("service_tier"), .choice, .edit, .scalar, applies: .newSessions,
              write: HarnessWrite(options: .serviceTiers(ofModel: "codex.model"), unsetName: "Default")),
            r("reviewModel", "Review model", .model, keys("review_model"), .choice, .edit, .scalar,
              applies: .newSessions, unset: "Same as session",
              write: HarnessWrite(options: .models, unsetName: "Same as session")),
            r("summary", "Reasoning summary", .model, keys("model_reasoning_summary"), .info, .view, .scalar,
              shown: false),
            r("verbosity", "Verbosity", .model, keys("model_verbosity"), .info, .view, .scalar, shown: false),
            // Context
            r("compactAt", "Compact at", .context, keys("model_auto_compact_token_limit"), .choice, .edit, .scalar,
              applies: .newSessions, write: choice(tokens(), unset: "Default")),
            r("compactScope", "Compaction counts", .context, keys("model_auto_compact_token_limit_scope"), .info,
              .view, .scalar, shown: false),
            r("turnCompact", "Compact after a turn", .context, keys("model_post_turn_compact_threshold_percent"),
              .info, .view, .scalar, shown: false),
            r("window", "Context window", .context, keys("model_context_window"), .info, .view, .scalar, shown: false),
            r("toolOutput", "Tool output limit", .context, keys("tool_output_token_limit"), .info, .view, .scalar,
              shown: false),
            r("docBytes", "Project doc limit", .context, keys("project_doc_max_bytes"), .info, .view, .scalar,
              shown: false),
            r("docNames", "Project doc names", .context, keys("project_doc_fallback_filenames"), .list, .view,
              .names, shown: false),
            r("memories", "Memories", .context, keys("features", "memories"), .info, .view, .scalar, shown: false),
            r("instructions", "Custom instructions", .context, keys("developer_instructions"), .info, .never,
              .presence, shown: false),
            r("instructionsFile", "Instructions file", .context, keys("model_instructions_file"), .info, .never,
              .presence, shown: false),
            r("compactPrompt", "Compaction prompt", .context, keys("compact_prompt"), .info, .never, .presence,
              shown: false),
            // Subagents
            r("subagentModel", "Subagent model", .subagents, keys("agents", "default_subagent_model"), .choice, .edit,
              .scalar, applies: .newSessions, unset: "Same as session",
              write: HarnessWrite(options: .models, unsetName: "Same as session")),
            r("subagentEffort", "Subagent effort", .subagents, keys("agents", "default_subagent_reasoning_effort"),
              .choice, .edit, .scalar, applies: .newSessions, unset: "Same as session",
              write: HarnessWrite(options: .efforts(ofModel: "codex.subagentModel"), unsetName: "Same as session")),
            r("maxThreads", "Threads at once", .subagents, keys("agents", "max_concurrent_threads_per_session"),
              .choice, .edit, .scalar, applies: .newSessions, unset: "Codex decides",
              write: choice([1, 2, 3, 4, 6, 8].map { HarnessOption(value: .int($0), name: "\($0)") },
                            unset: "Codex decides")),
            r("agentsOn", "Subagents", .subagents, keys("agents", "enabled"), .toggle, .toggle, .scalar,
              applies: .newSessions, unset: "On", write: defaultOn),
            r("agentFiles", "Custom agents", .subagents, [], .list, .view, .fileNames(directory: "agents", suffix: ".toml")),
            // Permissions
            r("approval", "Ask before acting", .permissions, keys("approval_policy"), .choice, .perm, .scalar,
              applies: .newSessions),
            r("reviewer", "Reviewed by", .permissions, keys("approvals_reviewer"), .choice, .perm, .scalar,
              applies: .newSessions),
            r("profile", "Permission profile", .permissions, keys("default_permissions"), .choice, .perm, .scalar,
              applies: .newSessions),
            r("sandbox", "Sandbox", .permissions, keys("sandbox_mode"), .info, .view, .scalar),
            r("sandboxNetwork", "Network in the sandbox", .permissions,
              keys("sandbox_workspace_write", "network_access"), .info, .perm, .scalar),
            r("sandboxFolders", "Extra writable folders", .permissions,
              keys("sandbox_workspace_write", "writable_roots"), .list, .perm, .count),
            r("rules", "Rule files", .permissions, [], .list, .perm, .fileNames(directory: "rules", suffix: ".rules")),
            r("trusted", "Folders with a trust setting", .permissions, keys("projects"), .list, .view, .count),
            r("autoReview", "Auto review policy", .permissions, keys("auto_review", "policy"), .info, .view,
              .presence, shown: false),
            r("shellEnv", "Shell environment", .permissions, keys("shell_environment_policy", "inherit"), .info,
              .view, .scalar, shown: false),
            r("loginShell", "Login shell", .permissions, keys("allow_login_shell"), .info, .view, .scalar,
              shown: false),
            // Tools
            r("web", "Web search", .tools, keys("web_search"), .choice, .edit, .scalar, applies: .newSessions,
              write: choice(texts(("disabled", "Off"), ("cached", "Cached"), ("indexed", "Indexed"), ("live", "Live")),
                            unset: "Default", loosens: .toValue(.string("live")))),
            r("mcp", "MCP server", .tools, keys("mcp_servers", "*", "enabled"), .toggle, .toggle, .scalar,
              applies: .reload,
              write: HarnessWrite(options: .onOff(on: .write(.bool(true)), off: .write(.bool(false))),
                                  loosens: .toValue(.bool(true)), existingMembersOnly: true)),
            r("plugins", "Plugins", .tools, keys("plugins"), .list, .view, .enabledMembers),
            r("apps", "Apps", .tools, keys("apps"), .list, .view, .enabledMembers),
            r("features", "Feature flags", .tools, keys("features"), .list, .view, .enabledMembers),
            r("notifyProgram", "Notify program", .tools, keys("notify"), .info, .never, .presence, shown: false),
            // Git
            r("attribution", "Commit attribution", .git, [], .info, .view,
              .fixed("Set in your ChatGPT account. Bellhop can't read it.")),
            // Notifications
            r("notifications", "Notifications", .notifications, keys("tui", "notifications"), .toggle, .toggle,
              .scalar, applies: .restart, unset: "On", write: explicitBool),
            r("notifyMethod", "Notification method", .notifications, keys("tui", "notification_method"), .info,
              .view, .scalar, shown: false),
            r("notifyWhen", "Notify when", .notifications, keys("tui", "notification_condition"), .info, .view,
              .scalar, shown: false),
            // Privacy and updates
            r("history", "History", .privacy, keys("history", "persistence"), .info, .view, .scalar),
            r("analytics", "Analytics", .privacy, keys("analytics", "enabled"), .info, .view, .scalar),
            r("feedback", "Feedback", .privacy, keys("feedback", "enabled"), .info, .view, .scalar),
            r("updateCheck", "Update check", .privacy, keys("check_for_update_on_startup"), .info, .view, .scalar),
            // The exporter's kind is the key of its table, so `names` reads the kind and nothing else.
            r("telemetryExport", "Telemetry export", .privacy, keys("otel", "exporter"), .info, .view, .names,
              shown: false),
            // Provider
            r("provider", "Provider", .provider, keys("model_provider"), .info, .never, .scalar, unset: "OpenAI"),
            r("endpoint", "Custom endpoint", .provider, keys("openai_base_url"), .info, .never, .presence,
              shown: false),
            r("providers", "Custom providers", .provider, keys("model_providers"), .list, .never, .count,
              shown: false),
        ]
    }()
}
