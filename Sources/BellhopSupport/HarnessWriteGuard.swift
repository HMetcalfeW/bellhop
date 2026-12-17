import Foundation

// The write guard for harness settings. Every write, for both harnesses, goes through `plan`, and
// the hook writes nothing `plan` did not return. Pure: it reads a request, a fresh snapshot and
// the catalog, and opens nothing.
//
// There are two checks on purpose. `plan` validates a request against the row and the fresh
// choices; `permits` then checks the finished edit against a list of exact (harness, key path,
// operation, value) entries that does not consult the catalog. A row someone adds to the table
// later is therefore refused until an entry is added here too, and an edit that no entry names
// (an unlisted key, one segment more or fewer, another operation, another type) never passes.

public struct HarnessEdit: Equatable, Sendable {
    public let path: [String]
    public let change: Change
    public enum Change: Equatable, Sendable { case set(HarnessValue), remove, add(String), removeItem(String) }

    public init(path: [String], change: Change) {
        self.path = path
        self.change = change
    }
}

public enum HarnessEditOp: String, Hashable, Sendable { case set, remove, add, removeItem }

public enum HarnessAllowedValues: Equatable, Sendable {
    case exactly([HarnessValue])             // the value's case and content must equal one entry
    case modelID, effortWord, profileID      // the classes in `HarnessCatalog`
    /// A permission rule for one list. Nothing can edit a rule yet, so no entry uses it and it
    /// accepts nothing.
    case rule(list: String)
}

public struct HarnessAllowedEdit: Equatable, Sendable {
    public let harness: Harness
    public let path: [HarnessPathPart]       // `.each` matches exactly one segment that is a valid member
    public let ops: Set<HarnessEditOp>
    public let values: HarnessAllowedValues  // checked for set, add and removeItem; remove carries no value

    public init(harness: Harness, path: [HarnessPathPart], ops: Set<HarnessEditOp>, values: HarnessAllowedValues) {
        self.harness = harness
        self.path = path
        self.ops = ops
        self.values = values
    }
}

public enum HarnessWriteGuard {
    /// The edit a request asks for, or the one reason it is refused. Checks run in order and the
    /// first that applies ends it.
    public static func plan(_ request: HarnessWriteRequest, fresh: HarnessSnapshot,
                            catalog: [HarnessSetting] = HarnessCatalog.all) -> Result<HarnessEdit, HarnessRefusal> {
        guard request.harness == fresh.harness else { return .failure(.malformed) }
        guard let setting = catalog.first(where: { $0.id == request.id && $0.harness == request.harness })
        else { return .failure(.unknownSetting) }
        guard let write = setting.write else { return .failure(.notWritable) }
        guard let operation = operation(of: request, write: write) else { return .failure(.badOperation) }
        guard instanceIsValid(request.instance, for: setting, write: write, in: fresh) else {
            return .failure(.badInstance)
        }
        let reading = fresh.readings.first { $0.id == setting.id && $0.instance == request.instance }
        if reading?.locked == true { return .failure(.locked) }

        if case .set(let value) = operation {
            let offered = HarnessCatalog.options(for: setting, instance: request.instance, in: fresh)
            guard offered.contains(where: { $0.value == value }) else { return .failure(.staleOption) }
        }
        guard let path = segments(of: setting.path, instance: request.instance) else {
            return .failure(.badInstance)
        }
        if case .set(let value) = operation, violatesRequirements(path, value, harness: request.harness, in: fresh) {
            return .failure(.requirement)
        }

        let edit: HarnessEdit
        switch operation {
        case .set(let value): edit = HarnessEdit(path: path, change: .set(value))
        case .unset: edit = HarnessEdit(path: path, change: .remove)
        }
        return permits(request.harness, edit) ? .success(edit) : .failure(.forbidden)
    }

    /// The second check. It does not consult the catalog.
    public static func permits(_ harness: Harness, _ edit: HarnessEdit) -> Bool {
        allowed.contains { entry in
            entry.harness == harness && matches(entry, edit, harness: harness)
        }
    }

    // MARK: - plan's steps

    private enum Operation { case set(HarnessValue), unset }

    /// `set` needs a value. `unset` takes none, and needs a way to remove the key: the row's
    /// `unsetName`, or a toggle side that removes. A toggle with no `set` side to offer cannot be set.
    /// Anything else, `add` and `remove` included, is not an operation of a row that has a choice.
    private static func operation(of request: HarnessWriteRequest, write: HarnessWrite) -> Operation? {
        switch write.options {
        case .members:
            return nil
        case .onOff(let on, let off):
            switch request.op {
            case "set":
                guard let value = request.value, [on, off].contains(where: { $0.writesValue }) else { return nil }
                return .set(value)
            case "unset":
                guard request.value == nil, [on, off].contains(.remove) else { return nil }
                return .unset
            default:
                return nil
            }
        default:
            switch request.op {
            case "set":
                guard let value = request.value else { return nil }
                return .set(value)
            case "unset":
                guard request.value == nil, write.unsetName != nil else { return nil }
                return .unset
            default:
                return nil
            }
        }
    }

    /// A row with a member in its path needs a valid member, and a row without one takes none.
    /// A row that never creates a member also needs the member to be one the user's own file holds: the
    /// snapshot merges project files too, and a member only they have would be created in the user's file.
    private static func instanceIsValid(_ instance: String?, for setting: HarnessSetting, write: HarnessWrite,
                                        in snapshot: HarnessSnapshot) -> Bool {
        guard setting.path.contains(.each) else { return instance == nil }
        guard let instance, isMember(instance, of: setting.harness) else { return false }
        guard write.existingMembersOnly else { return true }
        return snapshot.readings.contains { $0.id == setting.id && $0.instance == instance && $0.inUserFile == true }
    }

    private static func segments(of path: [HarnessPathPart], instance: String?) -> [String]? {
        var result: [String] = []
        for part in path {
            switch part {
            case .key(let key): result.append(key)
            case .each:
                guard let instance else { return nil }
                result.append(instance)
            }
        }
        return result
    }

    /// Requirements, read straight from the snapshot and not through the choices, so a row whose
    /// choices forgot to narrow still cannot write a value an admin ruled out. A nil list
    /// restricts nothing.
    private static func violatesRequirements(_ path: [String], _ value: HarnessValue, harness: Harness,
                                             in snapshot: HarnessSnapshot) -> Bool {
        guard harness == .codex, let requirements = snapshot.requirements, case .string(let text) = value else {
            return false
        }
        switch path {
        case ["approval_policy"]: return requirements.allowedApprovalPolicies.map { !$0.contains(text) } ?? false
        case ["web_search"]: return requirements.allowedWebSearchModes.map { !$0.contains(text) } ?? false
        case ["default_permissions"]: return requirements.allowedPermissionProfiles.map { $0[text] != true } ?? false
        default: return false
        }
    }

    // MARK: - permits

    private static func matches(_ entry: HarnessAllowedEdit, _ edit: HarnessEdit, harness: Harness) -> Bool {
        guard entry.path.count == edit.path.count else { return false }
        for (part, segment) in zip(entry.path, edit.path) {
            switch part {
            case .key(let key): if key != segment { return false }
            case .each: if !isMember(segment, of: harness) { return false }
            }
        }
        switch edit.change {
        case .remove:
            return entry.ops.contains(.remove)
        case .set(let value):
            return entry.ops.contains(.set) && accepts(entry.values, value)
        case .add(let item):
            return entry.ops.contains(.add) && accepts(entry.values, .string(item))
        case .removeItem(let item):
            return entry.ops.contains(.removeItem) && accepts(entry.values, .string(item))
        }
    }

    private static func accepts(_ values: HarnessAllowedValues, _ value: HarnessValue) -> Bool {
        switch values {
        case .exactly(let list):
            return list.contains(value)
        case .modelID:
            guard case .string(let text) = value else { return false }
            return HarnessCatalog.isModelID(text)
        case .effortWord:
            guard case .string(let text) = value else { return false }
            return HarnessCatalog.isEffortWord(text)
        case .profileID:
            guard case .string(let text) = value else { return false }
            return HarnessCatalog.isProfileID(text)
        case .rule:
            return false
        }
    }

    /// A Claude member is a model ID. A Codex member is an MCP server id: 1 to 64 letters, digits,
    /// `_` or `-`.
    private static func isMember(_ text: String, of harness: Harness) -> Bool {
        switch harness {
        case .claude:
            return HarnessCatalog.isModelID(text)
        case .codex:
            return (1...64).contains(text.utf8.count) && text.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                    || $0 == "_" || $0 == "-"
            }
        }
    }

    // MARK: - The allowlist

    private static func strings(_ texts: String...) -> HarnessAllowedValues {
        .exactly(texts.map { .string($0) })
    }

    private static func ints(_ numbers: [Int]) -> HarnessAllowedValues {
        .exactly(numbers.map { .int($0) })
    }

    private static func claude(_ path: [String], _ ops: Set<HarnessEditOp>, _ values: HarnessAllowedValues) -> HarnessAllowedEdit {
        HarnessAllowedEdit(harness: .claude, path: path.map(part), ops: ops, values: values)
    }

    private static func codex(_ path: [String], _ ops: Set<HarnessEditOp>, _ values: HarnessAllowedValues) -> HarnessAllowedEdit {
        HarnessAllowedEdit(harness: .codex, path: path.map(part), ops: ops, values: values)
    }

    /// `*` stands for the member of an `each` path.
    private static func part(_ text: String) -> HarnessPathPart { text == "*" ? .each : .key(text) }

    private static let tokenWindows = [100_000, 150_000, 200_000, 300_000, 400_000, 500_000, 750_000]
    private static let setOrRemove: Set<HarnessEditOp> = [.set, .remove]

    /// Every key Bellhop may write, and nothing else. Claude's `bypassPermissions` and `dontAsk`,
    /// every `env` member but one, and Codex's `approval_policy`, `sandbox_mode` and
    /// `default_permissions` are not here: those paths are refused with any value and any operation.
    public static let allowed: [HarnessAllowedEdit] = [
        // Claude Code
        claude(["model"], setOrRemove, .modelID),
        claude(["modelSettings", "*", "effortLevel"], setOrRemove, strings("low", "medium", "high", "xhigh")),
        claude(["maxEffortLevel"], setOrRemove, strings("low", "medium", "high", "xhigh", "max")),
        claude(["fastMode"], setOrRemove, .exactly([.bool(true)])),
        claude(["autoCompactEnabled"], setOrRemove, .exactly([.bool(false)])),
        claude(["idleCompaction"], setOrRemove, .exactly([.bool(false)])),
        claude(["autoMemoryEnabled"], setOrRemove, .exactly([.bool(false)])),
        // "auto" is documented for a model's window, and a plain token count for the top-level one.
        claude(["autoCompactWindow"], setOrRemove, ints(tokenWindows)),
        claude(["modelSettings", "*", "autoCompactWindow"], setOrRemove,
               .exactly([.string("auto")] + tokenWindows.map { .int($0) })),
        claude(["env", "CLAUDE_CODE_SUBAGENT_MODEL"], setOrRemove, .modelID),
        claude(["attribution", "commit"], setOrRemove, strings("")),
        claude(["attribution", "pr"], setOrRemove, strings("")),
        claude(["preferredNotifChannel"], setOrRemove,
               strings("auto", "terminal_bell", "iterm2", "kitty", "ghostty", "notifications_disabled")),
        // Codex
        codex(["model"], setOrRemove, .modelID),
        codex(["review_model"], setOrRemove, .modelID),
        codex(["agents", "default_subagent_model"], setOrRemove, .modelID),
        codex(["model_reasoning_effort"], setOrRemove, .effortWord),
        codex(["plan_mode_reasoning_effort"], setOrRemove, .effortWord),
        codex(["agents", "default_subagent_reasoning_effort"], setOrRemove, .effortWord),
        codex(["service_tier"], setOrRemove, .effortWord),
        codex(["model_auto_compact_token_limit"], setOrRemove, ints(tokenWindows)),
        codex(["agents", "max_concurrent_threads_per_session"], setOrRemove, ints([1, 2, 3, 4, 6, 8])),
        codex(["agents", "enabled"], setOrRemove, .exactly([.bool(false)])),
        codex(["web_search"], setOrRemove, strings("disabled", "cached", "indexed", "live")),
        codex(["mcp_servers", "*", "enabled"], [.set], .exactly([.bool(true), .bool(false)])),
        codex(["tui", "notifications"], [.set], .exactly([.bool(true), .bool(false)])),
    ]
}

private extension HarnessSide {
    /// True when choosing this side writes a value; false when it removes the key or is not offered.
    var writesValue: Bool {
        if case .write = self { return true }
        return false
    }
}
