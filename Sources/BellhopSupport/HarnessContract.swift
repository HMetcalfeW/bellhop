import Foundation

// The contract between the app and `bellhop-hook harness-config`. Types and
// their JSON only: the hook fills them in, the app decodes them, and neither side shares more.
// Nil optionals are omitted from the JSON, and `HarnessValue` and the request are Codable by hand.

public enum HarnessContract {
    /// The most a snapshot may be, and the app refuses a larger one.
    public static let maxSnapshotBytes = 1_048_576
    /// The most a write request may be; the hook answers a larger one `malformed`.
    public static let maxRequestBytes = 16 * 1024

    /// The only texts the hook sends for a value Codex refused. Codex's own message is never relayed, so the
    /// app and its tests name these and not copies.
    public static let codexValueRefused = "Codex did not accept that value."
    public static let codexSettingUnknown = "Codex does not know that setting."
    public static let codexSettingNotFound = "Codex could not find that setting."
    public static let codexRefusalPhrases = [codexValueRefused, codexSettingUnknown, codexSettingNotFound]
}

public enum HarnessLayer: String, Codable, Sendable { case user, project, local, environment, managed, flags }

/// The guard's refusal, by name. It is declared here because `HarnessWriteResult` carries it.
public enum HarnessRefusal: String, Error, Codable, Sendable {
    case malformed, badCwd, unknownSetting, notWritable, badOperation, badInstance, staleOption, locked,
         requirement, forbidden, ruleSyntax, ruleTooBroad, ruleNotInUserFile
}

/// A JSON object member name known only at run time, for the strict decoders below.
private struct ContractKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
    init(_ name: String) { stringValue = name }
}

// MARK: - HarnessValue

/// Written as an object with exactly one member: `{"string":"x"}`, `{"int":3}`, `{"bool":true}`,
/// `{"list":["a"]}`, `{"count":3}`, `{"present":true}`. Decoding accepts exactly one member with the
/// JSON type shown, so `{"int":true}`, `{"bool":1}`, two members and an unknown member all fail.
extension HarnessValue: Codable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ContractKey.self)
        switch self {
        case .string(let value): try container.encode(value, forKey: ContractKey("string"))
        case .int(let value): try container.encode(value, forKey: ContractKey("int"))
        case .bool(let value): try container.encode(value, forKey: ContractKey("bool"))
        case .list(let value): try container.encode(value, forKey: ContractKey("list"))
        case .count(let value): try container.encode(value, forKey: ContractKey("count"))
        case .present: try container.encode(true, forKey: ContractKey("present"))
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ContractKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "A value has exactly one member."))
        }
        switch key.stringValue {
        case "string": self = .string(try container.decode(String.self, forKey: key))
        case "int": self = .int(try container.decode(Int.self, forKey: key))
        case "bool": self = .bool(try container.decode(Bool.self, forKey: key))
        case "list": self = .list(try container.decode([String].self, forKey: key))
        case "count": self = .count(try container.decode(Int.self, forKey: key))
        case "present":
            guard try container.decode(Bool.self, forKey: key) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "present is true or absent."))
            }
            self = .present
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown value member \(key.stringValue)."))
        }
    }
}

// MARK: - Snapshot

public struct HarnessFile: Codable, Equatable, Sendable {
    public var layer: HarnessLayer
    public var path: String                  // absolute
    public var state: String                 // "ok", "missing", "invalid", "unreadable", "disabled"

    public init(layer: HarnessLayer, path: String, state: String) {
        self.layer = layer
        self.path = path
        self.state = state
    }
}

public struct HarnessLayerValue: Codable, Equatable, Sendable {
    public var layer: HarnessLayer
    public var detail: String?               // the key it comes from, when that is not the setting's own
    public var value: HarnessValue
    public var ignored: Bool

    public init(layer: HarnessLayer, detail: String? = nil, value: HarnessValue, ignored: Bool = false) {
        self.layer = layer
        self.detail = detail
        self.value = value
        self.ignored = ignored
    }
}

public struct HarnessReading: Codable, Equatable, Sendable {
    public var id: String                    // a catalog id
    public var instance: String?             // the member for an `each` path: a model ID or a server id
    public var value: HarnessValue?          // what is in effect; nil when unset
    public var origin: HarnessLayer?         // the layer that value comes from; nil when unset
    public var originDetail: String?         // the `env` key, for an `environment` origin
    public var layers: [HarnessLayerValue]   // every layer that sets it, highest first
    public var locked: Bool                  // a managed layer pins it
    /// For an `each` row: whether the user's own file holds the member, even when it sets no value for the
    /// row. Absent means unknown, and nothing treats unknown as yes: a write never creates a member.
    public var inUserFile: Bool?

    public init(id: String, instance: String? = nil, value: HarnessValue? = nil, origin: HarnessLayer? = nil,
                originDetail: String? = nil, layers: [HarnessLayerValue] = [], locked: Bool = false,
                inUserFile: Bool? = nil) {
        self.id = id
        self.instance = instance
        self.value = value
        self.origin = origin
        self.originDetail = originDetail
        self.layers = layers
        self.locked = locked
        self.inUserFile = inUserFile
    }
}

/// Each member: nil (absent in the JSON) means no restriction; an empty list allows nothing.
public struct HarnessRequirements: Codable, Equatable, Sendable {
    public var allowedApprovalPolicies: [String]?        // string policies; a granular entry becomes "granular"
    public var allowedSandboxModes: [String]?            // shown only: sandbox_mode is never written
    public var allowedWebSearchModes: [String]?
    public var allowedPermissionProfiles: [String: Bool]? // a profile is allowed only when its entry is true

    public init(allowedApprovalPolicies: [String]? = nil, allowedSandboxModes: [String]? = nil,
                allowedWebSearchModes: [String]? = nil, allowedPermissionProfiles: [String: Bool]? = nil) {
        self.allowedApprovalPolicies = allowedApprovalPolicies
        self.allowedSandboxModes = allowedSandboxModes
        self.allowedWebSearchModes = allowedWebSearchModes
        self.allowedPermissionProfiles = allowedPermissionProfiles
    }
}

public struct HarnessOptionName: Codable, Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct HarnessModel: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var efforts: [String]
    public var defaultEffort: String?
    public var tiers: [HarnessOptionName]
    public var isDefault: Bool

    public init(id: String, name: String, efforts: [String] = [], defaultEffort: String? = nil,
                tiers: [HarnessOptionName] = [], isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.tiers = tiers
        self.isDefault = isDefault
    }
}

public struct HarnessProfile: Codable, Equatable, Sendable {
    public var id: String
    public var note: String?
    public var allowed: Bool

    public init(id: String, note: String? = nil, allowed: Bool) {
        self.id = id
        self.note = note
        self.allowed = allowed
    }
}

public struct HarnessSnapshot: Codable, Equatable, Sendable {
    public var v: Int                        // 1
    public var harness: Harness
    public var version: String               // opaque; a write echoes it back. "" when there is no user file
    public var cwd: String?
    public var files: [HarnessFile]          // the layers looked at, highest precedence first
    public var readings: [HarnessReading]    // one per catalog row that some layer sets, or that is always shown
    public var models: [HarnessModel]        // Codex with --models: model/list. Otherwise empty
    public var profiles: [HarnessProfile]    // Codex: permissionProfile/list. Claude: empty
    public var requirements: HarnessRequirements?   // Codex: configRequirements/read's allow-lists only. nil: none, or Claude
    public var blind: [String]               // what this read cannot see: "managed", "shellEnvironment", "settingsFlag",
                                             // "requirements" (Codex did not answer; nil `requirements` alone means none)

    public init(v: Int = 1, harness: Harness, version: String = "", cwd: String? = nil, files: [HarnessFile] = [],
                readings: [HarnessReading] = [], models: [HarnessModel] = [], profiles: [HarnessProfile] = [],
                requirements: HarnessRequirements? = nil, blind: [String] = []) {
        self.v = v
        self.harness = harness
        self.version = version
        self.cwd = cwd
        self.files = files
        self.readings = readings
        self.models = models
        self.profiles = profiles
        self.requirements = requirements
        self.blind = blind
    }

    /// The snapshot the app accepts, or nil: at most 1 MB, a JSON object that decodes, `v` 1, and
    /// the harness the app asked for.
    public static func decode(_ data: Data, expecting harness: Harness) -> HarnessSnapshot? {
        guard data.count <= HarnessContract.maxSnapshotBytes,
              let snapshot = try? JSONDecoder().decode(HarnessSnapshot.self, from: data),
              snapshot.v == 1, snapshot.harness == harness else { return nil }
        return snapshot
    }

    public static func decode(_ output: String, expecting harness: Harness) -> HarnessSnapshot? {
        decode(Data(output.utf8), expecting: harness)
    }
}

// MARK: - Write

/// Decoded strictly: a member that is not one of the eight below (`path`, `filePath` and `keyPath`
/// included), a missing `v`, `harness`, `id`, `op` or `version`, a member of the wrong JSON type,
/// and a `v` other than 1 each fail. The request carries no path: the guard builds it from the
/// catalog row.
public struct HarnessWriteRequest: Codable, Equatable, Sendable {
    public var v: Int                        // 1
    public var harness: Harness
    public var id: String                    // a catalog id
    public var instance: String?
    public var op: String                    // "set" or "unset"
    public var value: HarnessValue?
    public var version: String               // the snapshot's, as the user saw it
    public var cwd: String?                  // the folder the page was showing, so "overridden" can name it

    public init(v: Int = 1, harness: Harness, id: String, instance: String? = nil, op: String,
                value: HarnessValue? = nil, version: String, cwd: String? = nil) {
        self.v = v
        self.harness = harness
        self.id = id
        self.instance = instance
        self.op = op
        self.value = value
        self.version = version
        self.cwd = cwd
    }

    private enum Member: String, CaseIterable {
        case v, harness, id, instance, op, value, version, cwd
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ContractKey.self)
        let known = Set(Member.allCases.map(\.rawValue))
        if let extra = container.allKeys.first(where: { !known.contains($0.stringValue) }) {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown request member \(extra.stringValue)."))
        }
        func key(_ member: Member) -> ContractKey { ContractKey(member.rawValue) }
        let version = try container.decode(Int.self, forKey: key(.v))
        guard version == 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unsupported request version \(version)."))
        }
        v = version
        harness = try container.decode(Harness.self, forKey: key(.harness))
        id = try container.decode(String.self, forKey: key(.id))
        instance = try container.decodeIfPresent(String.self, forKey: key(.instance))
        op = try container.decode(String.self, forKey: key(.op))
        value = try container.decodeIfPresent(HarnessValue.self, forKey: key(.value))
        self.version = try container.decode(String.self, forKey: key(.version))
        cwd = try container.decodeIfPresent(String.self, forKey: key(.cwd))
    }

    /// The request in an argument of at most 16 KB that decodes strictly, or nil (`malformed`).
    public static func decode(_ data: Data) -> HarnessWriteRequest? {
        guard data.count <= HarnessContract.maxRequestBytes else { return nil }
        return try? JSONDecoder().decode(HarnessWriteRequest.self, from: data)
    }

    public static func decode(_ argument: String) -> HarnessWriteRequest? {
        decode(Data(argument.utf8))
    }
}

public struct HarnessWriteResult: Codable, Equatable, Sendable {
    public var v: Int
    public var status: String                // ok, overridden, refused, conflict, unparsable, invalid, readonly, backupFailed, failed
    public var reason: HarnessRefusal?       // the guard's refusal, by name
    public var message: String?              // Codex's own message for an invalid value, cut to 160 characters
    public var overriddenBy: HarnessLayer?
    public var effective: HarnessValue?
    public var file: String?                 // the file's name: "settings.json" or "config.toml"
    public var version: String?              // the new version after a write

    public init(v: Int = 1, status: String, reason: HarnessRefusal? = nil, message: String? = nil,
                overriddenBy: HarnessLayer? = nil, effective: HarnessValue? = nil, file: String? = nil,
                version: String? = nil) {
        self.v = v
        self.status = status
        self.reason = reason
        self.message = message
        self.overriddenBy = overriddenBy
        self.effective = effective
        self.file = file
        self.version = version
    }
}
