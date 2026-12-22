import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop` here: the app target has its own internal `Harness` enum.
//
// The fixtures have the shape of codex-cli 0.174.0's replies (the generated schema, and a real
// `config/read` run against a scratch home): `origins` has one entry per leaf, a layer is
// `{name, version, config, disabledReason}`, and the layers come highest precedence first. Every
// value is synthetic.

private func object(_ json: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
}

private func array(_ json: String) -> [[String: Any]] {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] ?? []
}

private let userFile = "/Users/you/.codex/config.toml"
private let userVersion = "sha256:user0001"

private func user(_ config: String, file: String = userFile, version: String = userVersion,
                  extra: String = "") -> String {
    #"{"name":{"type":"user","file":"\#(file)","profile":null},"version":"\#(version)","config":\#(config)\#(extra)}"#
}

private func origin(_ name: String, version: String = userVersion) -> String {
    #"{"name":\#(name),"version":"\#(version)"}"#
}

private let userName = #"{"type":"user","file":"\#(userFile)","profile":null}"#
private let flagsName = #"{"type":"sessionFlags"}"#

/// A `config/read` result: `layers` is the member's JSON text, or nil for a read without layers.
private func read(config: String, origins: String = "{}", layers: String? = "[]") -> [String: Any] {
    let layerMember = layers.map { #","layers":\#($0)"# } ?? ""
    return object(#"{"config":\#(config),"origins":\#(origins)\#(layerMember)}"#)
}

private func project(_ read: [String: Any], models: [[String: Any]] = [], profiles: [[String: Any]] = [],
                     requirements: [String: Any]? = nil, fileNames: [String: [String]] = [:],
                     cwd: String? = nil, fileExists: (String) -> Bool = { _ in true }) -> HarnessSnapshot? {
    CodexConfigProjection.snapshot(configRead: read, models: models, profiles: profiles,
                                   requirements: requirements, fileNames: fileNames, cwd: cwd,
                                   fileExists: fileExists)
}

private func reading(_ snapshot: HarnessSnapshot?, _ id: String, instance: String? = nil) -> HarnessReading? {
    snapshot?.readings.first { $0.id == id && $0.instance == instance }
}

private func encoded(_ snapshot: HarnessSnapshot) throws -> String {
    String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
}

// MARK: - Values, origins and layers

@Suite struct CodexConfigProjectionValueTests {
    /// The reply a real Codex run printed for a scratch home, with a trusted project folder added.
    private func twoLayers() -> [String: Any] {
        read(
            config: #"{"model":"gpt-project","model_reasoning_effort":"high","approval_policy":"on-request","agents":{"max_concurrent_threads_per_session":3},"tui":{"notifications":true}}"#,
            origins: """
            {"model":\(origin(#"{"type":"project","dotCodexFolder":"/Users/you/work/site/.codex"}"#, version: "sha256:proj")),
             "model_reasoning_effort":\(origin(userName)),
             "approval_policy":\(origin(userName)),
             "agents.max_concurrent_threads_per_session":\(origin(userName)),
             "tui.notifications":\(origin(userName))}
            """,
            layers: """
            [{"name":{"type":"project","dotCodexFolder":"/Users/you/work/site/.codex"},"version":"sha256:proj","config":{"model":"gpt-project"}},
             \(user(#"{"model":"gpt-user","model_reasoning_effort":"high","approval_policy":"on-request","agents":{"max_concurrent_threads_per_session":3},"tui":{"notifications":true}}"#)),
             {"name":{"type":"system","file":"/etc/codex/config.toml"},"version":"sha256:sys","config":{}}]
            """)
    }

    @Test func projectsValuesOriginsAndLayersFromASchemaShapedReply() throws {
        let snapshot = try #require(project(twoLayers(), requirements: ["requirements": NSNull()], cwd: "/Users/you/work/site"))
        #expect(snapshot.v == 1)
        #expect(snapshot.harness == .codex)
        #expect(snapshot.cwd == "/Users/you/work/site")
        #expect(snapshot.blind == [])
        #expect(snapshot.version == userVersion)

        let model = try #require(reading(snapshot, "codex.model"))
        #expect(model.value == .string("gpt-project"))
        #expect(model.origin == .project)
        #expect(model.layers.map(\.layer) == [.project, .user])
        #expect(model.layers.map(\.value) == [.string("gpt-project"), .string("gpt-user")])
        #expect(model.layers.allSatisfy { !$0.ignored })
        #expect(!model.locked)

        let effort = try #require(reading(snapshot, "codex.effort"))
        #expect(effort.value == .string("high"))
        #expect(effort.origin == .user)
        #expect(effort.layers.map(\.layer) == [.user])

        #expect(reading(snapshot, "codex.approval")?.value == .string("on-request"))
        #expect(reading(snapshot, "codex.maxThreads")?.value == .int(3))
        #expect(reading(snapshot, "codex.notifications")?.value == .bool(true))
    }

    @Test func onlyAReadWithNoAnswerAboutRequirementsIsBlindToThem() throws {
        let unanswered = try #require(project(twoLayers(), requirements: nil))
        #expect(unanswered.blind == ["requirements"])
        #expect(unanswered.requirements == nil)
        for reply in [["requirements": NSNull()], [:], ["requirements": ["allowedWebSearchModes": ["cached"]]]] as [[String: Any]] {
            #expect(try #require(project(twoLayers(), requirements: reply)).blind == [], "\(reply)")
        }
    }

    @Test func filesListEachLayerThatHasAFileHighestFirst() throws {
        let snapshot = try #require(project(twoLayers()))
        #expect(snapshot.files == [
            HarnessFile(layer: .project, path: "/Users/you/work/site/.codex/config.toml", state: "ok"),
            HarnessFile(layer: .user, path: userFile, state: "ok"),
            HarnessFile(layer: .managed, path: "/etc/codex/config.toml", state: "ok"),
        ])
    }

    @Test func aLayerFileThatIsNotThereIsMissingAndTheOthersStayOk() throws {
        let there: Set<String> = [userFile]
        let snapshot = try #require(project(twoLayers(), fileExists: { there.contains($0) }))
        #expect(snapshot.files == [
            HarnessFile(layer: .project, path: "/Users/you/work/site/.codex/config.toml", state: "missing"),
            HarnessFile(layer: .user, path: userFile, state: "ok"),
            HarnessFile(layer: .managed, path: "/etc/codex/config.toml", state: "missing"),
        ])
        #expect(reading(snapshot, "codex.model")?.value != nil, "a missing file changes no reading")
    }

    @Test func aDisabledLayerStaysDisabledWhetherOrNotItsFileIsThere() throws {
        let off = #"{"name":{"type":"system","file":"/etc/codex/config.toml"},"version":"sha256:x","config":{},"disabledReason":"untrusted"}"#
        for exists in [true, false] {
            let snapshot = try #require(project(read(config: "{}", layers: "[\(off)]"), fileExists: { _ in exists }))
            #expect(snapshot.files.map(\.state) == ["disabled"])
        }
    }

    @Test func aHomeThatDoesNotExistReadsAsNotSetUp() throws {
        let snapshot = CodexConfigProjection.notSetUp(userFile: userFile, cwd: "/Users/you/work/site")
        #expect(snapshot.harness == .codex)
        #expect(snapshot.cwd == "/Users/you/work/site")
        #expect(snapshot.files == [HarnessFile(layer: .user, path: userFile, state: "missing")])
        #expect(snapshot.version == "")
        #expect(snapshot.blind == ["managed"], "no system or managed layer and no requirements were asked for")
        #expect(snapshot.readings.allSatisfy { $0.value == nil && $0.layers.isEmpty })
        #expect(snapshot.models.isEmpty && snapshot.profiles.isEmpty && snapshot.requirements == nil)
        #expect(HarnessSnapshot.decode(try JSONEncoder().encode(snapshot), expecting: .codex) == snapshot)
    }

    @Test func aRowNobodySetsIsAlwaysShownOnlyWhenTheCatalogSaysSo() throws {
        let snapshot = try #require(project(twoLayers()))
        let speed = try #require(reading(snapshot, "codex.speed"))   // shownWhenUnset
        #expect(speed.value == nil)
        #expect(speed.origin == nil)
        #expect(speed.layers.isEmpty)
        #expect(reading(snapshot, "codex.summary") == nil)           // an information row, shown only when set
        let ids = snapshot.readings.map(\.id)
        #expect(Set(ids).count == ids.count)
        let catalogOrder = HarnessCatalog.all.filter { $0.harness == .codex }.map(\.id)
        #expect(ids == catalogOrder.filter(Set(ids).contains))
    }

    @Test(arguments: [
        (#"{"type":"user","file":"/Users/you/.codex/config.toml","profile":null}"#, HarnessLayer.user),
        (#"{"type":"user","file":"/Users/you/.codex/config.toml"}"#, HarnessLayer.user),
        (#"{"type":"project","dotCodexFolder":"/Users/you/work/.codex"}"#, HarnessLayer.project),
        (#"{"type":"system","file":"/etc/codex/config.toml"}"#, HarnessLayer.managed),
        (#"{"type":"mdm","domain":"com.example.codex","key":"config"}"#, HarnessLayer.managed),
        (#"{"type":"enterpriseManaged","id":"layer-1","name":"Team policy"}"#, HarnessLayer.managed),
        (#"{"type":"legacyManagedConfigTomlFromFile","file":"/etc/codex/managed_config.toml"}"#, HarnessLayer.managed),
        (#"{"type":"legacyManagedConfigTomlFromMdm"}"#, HarnessLayer.managed),
        (#"{"type":"sessionFlags"}"#, HarnessLayer.flags),
    ])
    func everyLayerTypeMapsToItsHarnessLayer(name: String, expected: HarnessLayer) throws {
        let layers = #"[{"name":\#(name),"version":"sha256:v","config":{"model":"m"}}]"#
        let snapshot = try #require(project(read(config: #"{"model":"m"}"#,
                                                 origins: #"{"model":\#(origin(name))}"#, layers: layers)))
        let model = try #require(reading(snapshot, "codex.model"))
        #expect(model.origin == expected)
        #expect(model.layers.map(\.layer) == [expected])
        #expect(model.locked == (expected == .managed))
    }

    @Test func aManagedOriginLocksTheRow() throws {
        let name = #"{"type":"system","file":"/etc/codex/config.toml"}"#
        let snapshot = try #require(project(read(
            config: #"{"model":"pinned","approval_policy":"on-request"}"#,
            origins: #"{"model":\#(origin(name, version: "sha256:sys")),"approval_policy":\#(origin(userName))}"#,
            layers: #"[{"name":\#(name),"version":"sha256:sys","config":{"model":"pinned"}},\#(user(#"{"model":"mine","approval_policy":"on-request"}"#))]"#)))
        #expect(reading(snapshot, "codex.model")?.locked == true)
        #expect(reading(snapshot, "codex.model")?.layers.map(\.layer) == [.managed, .user])
        #expect(reading(snapshot, "codex.approval")?.locked == false)
    }

    @Test func aDisabledLayerContributesNothingAndIsListedAsDisabled() throws {
        // What `config/read` printed for an untrusted project folder: the layer is there with a reason.
        let layers = """
        [{"name":{"type":"project","dotCodexFolder":"/Users/you/work/site/.codex"},"version":"sha256:proj",
          "config":{"model":"gpt-project","approval_policy":"never"},
          "disabledReason":"To load project-local config, add /Users/you/work/site as a trusted project."},
         \(user(#"{"model":"gpt-user"}"#))]
        """
        let snapshot = try #require(project(read(config: #"{"model":"gpt-user"}"#,
                                                 origins: #"{"model":\#(origin(userName))}"#, layers: layers)))
        #expect(snapshot.files.first == HarnessFile(layer: .project, path: "/Users/you/work/site/.codex/config.toml",
                                                    state: "disabled"))
        let model = try #require(reading(snapshot, "codex.model"))
        #expect(model.layers.map(\.layer) == [.user])
        #expect(model.value == .string("gpt-user"))
        #expect(reading(snapshot, "codex.approval")?.layers.isEmpty == true)
        #expect(reading(snapshot, "codex.approval")?.value == nil)
    }

    @Test func aLeafWithoutAnOriginUsesTheLongestPrefixThatHasOne() throws {
        let name = #"{"type":"system","file":"/etc/codex/config.toml"}"#
        // `origins` names `agents`, not the leaf under it.
        let snapshot = try #require(project(read(
            config: #"{"agents":{"max_concurrent_threads_per_session":2}}"#,
            origins: #"{"agents":\#(origin(name))}"#,
            layers: #"[\#(user(#"{"agents":{"max_concurrent_threads_per_session":2}}"#))]"#)))
        #expect(reading(snapshot, "codex.maxThreads")?.origin == .managed)
    }

    @Test func aTableRowWithNoOriginTakesTheHighestLayerThatSetsIt() throws {
        // `origins` has an entry per leaf (`features.memories`), none for the table `features`.
        let snapshot = try #require(project(read(
            config: #"{"features":{"memories":true,"fast":false}}"#,
            origins: #"{"features.memories":\#(origin(userName)),"features.fast":\#(origin(userName))}"#,
            layers: #"[\#(user(#"{"features":{"memories":true,"fast":false}}"#))]"#)))
        let features = try #require(reading(snapshot, "codex.features"))
        #expect(features.origin == .user)
        #expect(features.value == .list(["off:fast", "on:memories"]))
        #expect(reading(snapshot, "codex.memories")?.origin == .user)
    }

    @Test func aValueOnlyThePackagedDefaultsSetIsNoValue() throws {
        let defaults = #"{"type":"packagedDefaults","file":"/opt/codex/defaults.toml"}"#
        let snapshot = try #require(project(read(
            config: #"{"model":"builtin"}"#, origins: #"{"model":\#(origin(defaults, version: "sha256:d"))}"#,
            layers: #"[{"name":\#(defaults),"version":"sha256:d","config":{"model":"builtin"}}]"#)))
        let model = try #require(reading(snapshot, "codex.model"))
        #expect(model.value == nil)
        #expect(model.origin == nil)
        #expect(model.layers.isEmpty)
        #expect(snapshot.files.isEmpty)
    }

    @Test func aReadWithoutLayersStillGivesValuesAndOrigins() throws {
        for layers in [nil, "null"] {
            let snapshot = try #require(project(read(config: #"{"model":"m"}"#,
                                                     origins: #"{"model":\#(origin(userName))}"#, layers: layers)))
            let model = try #require(reading(snapshot, "codex.model"))
            #expect(model.value == .string("m"))
            #expect(model.origin == .user)
            #expect(model.layers.isEmpty)
            #expect(snapshot.version == "")
            #expect(snapshot.files.isEmpty)
        }
    }

    @Test func theVersionIsTheUserLayersAndEmptyWithoutOne() throws {
        let flags = #"{"name":\#(flagsName),"version":"sha256:flags","config":{}}"#
        #expect(project(read(config: "{}", layers: "[\(flags)]"))?.version == "")
        #expect(project(read(config: "{}", layers: "[\(flags),\(user("{}", version: "sha256:abc"))]"))?.version == "sha256:abc")
    }

    @Test func aMissingConfigTomlStillHasAUserLayer() throws {
        // With no config.toml `config/read` returns the user layer with `{}` and the hash of
        // nothing; a write then creates the file.
        let layers = """
        [{"name":\(flagsName),"version":"sha256:flags","config":{"analytics":{"enabled":false}}},
         \(user("{}", version: "sha256:empty")),
         {"name":{"type":"system","file":"/etc/codex/config.toml"},"version":"sha256:empty","config":{}}]
        """
        let snapshot = try #require(project(read(config: #"{"analytics":{"enabled":false}}"#,
                                                 origins: #"{"analytics.enabled":\#(origin(flagsName, version: "sha256:flags"))}"#,
                                                 layers: layers)))
        #expect(snapshot.version == "sha256:empty")
        #expect(snapshot.files.map(\.layer) == [.user, .managed])
        #expect(reading(snapshot, "codex.model")?.value == nil)
        #expect(reading(snapshot, "codex.analytics")?.origin == .flags)
    }
}

// MARK: - A reply the projection does not understand (tests 12 and 14)

@Suite struct CodexConfigProjectionMalformedTests {
    @Test(arguments: [
        #"{"origins":{}}"#,
        #"{"config":{}}"#,
        #"{"config":"text","origins":{}}"#,
        #"{"config":{},"origins":["model"]}"#,
        #"{"config":{},"origins":{},"layers":"x"}"#,
        #"{"config":{},"origins":{},"layers":[{"version":"v"}]}"#,
        #"{"config":{},"origins":{},"layers":[{"name":{"type":"sessionFlags"},"version":"v"}]}"#,
        #"{"config":{},"origins":{},"layers":[{"name":{"type":"sessionFlags"},"version":"v","config":"x"}]}"#,
    ])
    func aReplyOfAnotherShapeIsNil(_ reply: String) {
        #expect(project(object(reply)) == nil)
    }

    @Test func anEmptyReplyIsNil() {
        #expect(project([:]) == nil)
    }

    @Test func aUserLayerNamingAProfileIsNotUnderstood() {
        // Bellhop's app-server never gets `--profile`, so Codex reports no profile layer.
        let named = #"{"type":"user","file":"/Users/you/.codex/work.toml","profile":"work"}"#
        let layers = #"[{"name":\#(named),"version":"sha256:p","config":{"model":"m"}}]"#
        #expect(project(read(config: #"{"model":"m"}"#, layers: layers)) == nil)
    }

    @Test func anOriginNamingAProfileIsNotUnderstood() {
        let named = #"{"type":"user","file":"/Users/you/.codex/work.toml","profile":"work"}"#
        #expect(project(read(config: #"{"model":"m"}"#, origins: #"{"model":\#(origin(named))}"#)) == nil)
    }

    @Test func aNullProfileIsTheUserLayer() {
        #expect(project(read(config: "{}", layers: "[\(user("{}"))]")) != nil)
    }

    @Test func anUnknownLayerTypeIsNotUnderstood() {
        let layers = #"[{"name":{"type":"cloudSomething"},"version":"v","config":{}}]"#
        #expect(project(read(config: "{}", layers: layers)) == nil)
        #expect(project(read(config: #"{"model":"m"}"#,
                             origins: #"{"model":\#(origin(#"{"type":"cloudSomething"}"#))}"#)) == nil)
    }

    @Test(arguments: [
        #"{"type":"user"}"#,
        #"{"type":"project"}"#,
        #"{"type":"system"}"#,
        #"{"type":7}"#,
        #"{}"#,
        #""user""#,
    ])
    func aLayerNameMissingItsFileIsNotUnderstood(name: String) {
        let layers = #"[{"name":\#(name),"version":"v","config":{}}]"#
        #expect(project(read(config: "{}", layers: layers)) == nil)
    }

    @Test func aWrongTypeMakesOneKeyAbsentNotTheReply() throws {
        let snapshot = try #require(project(read(
            config: #"{"model":["a"],"model_reasoning_effort":"low","model_auto_compact_token_limit":1.5,"approval_policy":{"unknown":true}}"#)))
        #expect(reading(snapshot, "codex.model")?.value == nil)
        #expect(reading(snapshot, "codex.effort")?.value == .string("low"))
        #expect(reading(snapshot, "codex.compactAt")?.value == nil)
        #expect(reading(snapshot, "codex.approval")?.value == nil)
    }
}

// MARK: - Kinds of reading

@Suite struct CodexConfigProjectionKindTests {
    private func snapshot(_ config: String, fileNames: [String: [String]] = [:]) throws -> HarnessSnapshot {
        try #require(project(read(config: config, layers: "[\(user(config))]"), fileNames: fileNames))
    }

    @Test func scalarsKeepTheirJSONType() throws {
        let shot = try snapshot(#"{"model":"m","model_auto_compact_token_limit":200000,"agents":{"enabled":false},"tui":{"notifications":true}}"#)
        #expect(reading(shot, "codex.model")?.value == .string("m"))
        #expect(reading(shot, "codex.compactAt")?.value == .int(200_000))
        #expect(reading(shot, "codex.agentsOn")?.value == .bool(false))
        #expect(reading(shot, "codex.notifications")?.value == .bool(true))
    }

    @Test func aBooleanIsNeverAnIntegerAndAnIntegerNeverABoolean() throws {
        let shot = try snapshot(#"{"model_auto_compact_token_limit":true,"agents":{"enabled":1}}"#)
        #expect(reading(shot, "codex.compactAt")?.value == .bool(true))
        #expect(reading(shot, "codex.agentsOn")?.value == .int(1))
    }

    @Test func aNumberThatIsNotAnIntegerOrDoesNotFitIsAbsent() throws {
        let shot = try snapshot(#"{"model_auto_compact_token_limit":-1.5e3,"model_context_window":18446744073709551615,"tool_output_token_limit":2.5,"project_doc_max_bytes":32768}"#)
        #expect(reading(shot, "codex.compactAt")?.value == nil)
        #expect(reading(shot, "codex.window") == nil)
        #expect(reading(shot, "codex.toolOutput") == nil)
        #expect(reading(shot, "codex.docBytes")?.value == .int(32_768))
    }

    @Test func swiftValuesInTheReplyReadTheSameAsParsedJSON() throws {
        let config: [String: Any] = ["model_auto_compact_token_limit": 150_000, "agents": ["enabled": true]]
        let snapshot = try #require(project(["config": config, "origins": [String: Any]()]))
        #expect(reading(snapshot, "codex.compactAt")?.value == .int(150_000))
        #expect(reading(snapshot, "codex.agentsOn")?.value == .bool(true))
    }

    @Test func aGranularApprovalPolicyReadsAsGranular() throws {
        let shot = try snapshot(#"{"approval_policy":{"granular":{"mcp_elicitations":true,"rules":false,"sandbox_approval":true}}}"#)
        #expect(reading(shot, "codex.approval")?.value == .string("granular"))
    }

    @Test func aListOfNotificationEventsReadsAsAList() throws {
        let shot = try snapshot(#"{"tui":{"notifications":["agent-turn-complete","approval-requested",3]}}"#)
        #expect(reading(shot, "codex.notifications")?.value == .list(["agent-turn-complete", "approval-requested"]))
    }

    @Test func presenceAndCountRowsNeverCarryTheValue() throws {
        let shot = try snapshot(#"{"developer_instructions":"be terse","openai_base_url":"https://example.invalid","model_providers":{"a":{},"b":{}},"projects":{"/x":{"trust_level":"trusted"}},"sandbox_workspace_write":{"writable_roots":["/a","/b","/c"]}}"#)
        #expect(reading(shot, "codex.instructions")?.value == .present)
        #expect(reading(shot, "codex.endpoint")?.value == .present)
        #expect(reading(shot, "codex.providers")?.value == .count(2))
        #expect(reading(shot, "codex.trusted")?.value == .count(1))
        #expect(reading(shot, "codex.sandboxFolders")?.value == .count(3))
    }

    @Test func namesReadAnArrayAsItsStringsAndATableAsItsKeys() throws {
        let shot = try snapshot(#"{"project_doc_fallback_filenames":["CLAUDE.md",1,"TEAM.md"],"otel":{"exporter":{"otlp-http":{"endpoint":"https://example.invalid","headers":{"x":"y"}}}}}"#)
        #expect(reading(shot, "codex.docNames")?.value == .list(["CLAUDE.md", "TEAM.md"]))
        #expect(reading(shot, "codex.telemetryExport")?.value == .list(["otlp-http"]))
        let named = try snapshot(#"{"otel":{"exporter":"none"}}"#)
        #expect(reading(named, "codex.telemetryExport")?.value == .list(["none"]))
    }

    @Test func enabledMembersReadOnAndOffAndNothingElse() throws {
        let shot = try snapshot(#"{"plugins":{"b@market":{"enabled":false,"secret":"x"},"a@market":{},"c@market":"text"},"features":{"memories":true,"fast":false},"apps":{"z":{"enabled":true}}}"#)
        #expect(reading(shot, "codex.plugins")?.value == .list(["on:a@market", "off:b@market"]))
        #expect(reading(shot, "codex.features")?.value == .list(["off:fast", "on:memories"]))
        #expect(reading(shot, "codex.apps")?.value == .list(["on:z"]))
        #expect(reading(shot, "codex.memories")?.value == .bool(true))
    }

    @Test func aRowPerMemberForAnEachPath() throws {
        let shot = try snapshot(#"{"mcp_servers":{"zeta":{"command":"c","enabled":false},"alpha":{"command":"c"},"bad":"text"}}"#)
        let rows = shot.readings.filter { $0.id == "codex.mcp" }
        #expect(rows.map(\.instance) == ["alpha", "zeta"])
        #expect(rows.map(\.value) == [nil, .bool(false)])
        #expect(rows.last?.origin == .user)
        #expect(rows.first?.origin == nil)
        #expect(reading(shot, "codex.mcp", instance: "bad") == nil)
    }

    /// A member counts as the user's when the user layer has its table, with or without a value for the row;
    /// the merged config also holds project layers and a disabled layer holds nothing.
    @Test func aMemberIsMarkedWhenTheUserLayerHoldsItsTable() throws {
        let userLayer = user(#"{"mcp_servers":{"mine":{"command":"c"},"both":{"command":"c","enabled":true},"str":"text"}}"#)
        let projectLayer = #"{"name":{"type":"project","dotCodexFolder":"/Users/you/work/.codex"},"version":"v","config":{"mcp_servers":{"theirs":{"command":"c","enabled":true},"both":{"command":"c"}}}}"#
        let off = #"{"name":{"type":"user","file":"/other/config.toml","profile":null},"version":"v","disabledReason":"x","config":{"mcp_servers":{"hidden":{"command":"c"}}}}"#
        let merged = #"{"mcp_servers":{"mine":{"command":"c"},"both":{"command":"c","enabled":true},"theirs":{"command":"c","enabled":true},"hidden":{"command":"c"}}}"#
        let shot = try #require(project(read(config: merged, layers: "[\(projectLayer),\(userLayer),\(off)]")))
        func held(_ name: String) -> Bool? { reading(shot, "codex.mcp", instance: name)?.inUserFile }
        #expect(held("mine") == true, "a table with no `enabled`")
        #expect(held("both") == true)
        #expect(held("theirs") == false, "only a project file has it")
        #expect(held("hidden") == false, "only a disabled layer has it")
        #expect(reading(shot, "codex.mcp", instance: "mine")?.value == nil)
        #expect(reading(shot, "codex.model")?.inUserFile == nil)
        // A read with no layers cannot say that the user's file holds anything.
        let bare = try #require(project(read(config: merged, layers: nil)))
        #expect(bare.readings.filter { $0.id == "codex.mcp" }.allSatisfy { $0.inUserFile == false })
    }

    /// A name the writer would refuse reads but is not held, so the page offers no control for it.
    @Test(arguments: [("good-1_A", true), ("a.b", false), ("sp ace", false),
                      (String(repeating: "x", count: 64), true), (String(repeating: "x", count: 65), false),
                      ("caf\u{E9}", false)])
    func aMemberNameTheWriterWouldRefuseIsNotHeld(name: String, held: Bool) throws {
        let userLayer = user(#"{"mcp_servers":{"\#(name)":{"command":"c"}}}"#)
        let merged = #"{"mcp_servers":{"\#(name)":{"command":"c"}}}"#
        let shot = try #require(project(read(config: merged, layers: "[\(userLayer)]")))
        #expect(reading(shot, "codex.mcp", instance: name)?.inUserFile == held, "\(name.debugDescription)")
    }

    @Test func noMembersMeansNoRowsAndANameTheContractWouldAlterIsLeftOut() throws {
        #expect(try snapshot("{}").readings.contains { $0.id == "codex.mcp" } == false)
        let shot = try snapshot(#"{"mcp_servers":{"ok":{},"bad\nname":{}}}"#)
        #expect(shot.readings.filter { $0.id == "codex.mcp" }.map(\.instance) == ["ok"])
    }

    @Test func fileNamesComeFromTheCallerKeyedByDirectoryAndFilteredBySuffix() throws {
        let shot = try snapshot("{}", fileNames: [
            "agents": ["reviewer.toml", "notes.md", "a.toml", "a.toml", "sub/x.toml"],
            "rules": ["default.rules"],
        ])
        #expect(reading(shot, "codex.agentFiles")?.value == .list(["a.toml", "reviewer.toml"]))
        #expect(reading(shot, "codex.agentFiles")?.origin == .user)
        #expect(reading(shot, "codex.rules")?.value == .list(["default.rules"]))
        let none = try snapshot("{}")
        #expect(reading(none, "codex.agentFiles")?.value == nil)
        #expect(reading(none, "codex.agentFiles")?.origin == nil)
    }

    @Test func aFixedRowHasAReadingAndNoValue() throws {
        let reading = try #require(reading(try snapshot("{}"), "codex.attribution"))
        #expect(reading.value == nil)
        #expect(reading.layers.isEmpty)
    }

    @Test func everyReadingBelongsToACodexCatalogRow() throws {
        let shot = try snapshot(#"{"model":"m","mcp_servers":{"a":{}}}"#)
        for item in shot.readings {
            let row = try #require(HarnessCatalog.setting(item.id))
            #expect(row.harness == .codex)
            #expect((item.instance != nil) == row.path.contains(.each))
        }
    }
}

// MARK: - Limits

@Suite struct CodexConfigProjectionLimitTests {
    @Test func controlCharactersAreRemovedAndAStringIsCutAt512() throws {
        let long = String(repeating: "a", count: 600)
        let reply = read(config: #"{"model":"gpt\u0007-x\u001b[31m","model_reasoning_effort":"\#(long)"}"#)
        let snapshot = try #require(project(reply))
        #expect(reading(snapshot, "codex.model")?.value == .string("gpt-x[31m"))
        guard case .string(let effort)? = reading(snapshot, "codex.effort")?.value else {
            Issue.record("effort missing")
            return
        }
        #expect(effort.count == 512)
    }

    @Test func aListIsCutAt500Items() throws {
        let names = (0..<700).map { "\"f\($0).md\"" }.joined(separator: ",")
        let snapshot = try #require(project(read(config: #"{"project_doc_fallback_filenames":[\#(names)]}"#)))
        guard case .list(let items)? = reading(snapshot, "codex.docNames")?.value else {
            Issue.record("docNames missing")
            return
        }
        #expect(items.count == 500)
    }

    @Test func fileNamesAndMembersAreCutAt500() throws {
        let many = (0..<700).map { "a\($0).toml" }
        let servers = (0..<700).map { "\"s\($0)\":{}" }.joined(separator: ",")
        let snapshot = try #require(project(read(config: #"{"mcp_servers":{\#(servers)}}"#), fileNames: ["agents": many]))
        guard case .list(let names)? = reading(snapshot, "codex.agentFiles")?.value else {
            Issue.record("agentFiles missing")
            return
        }
        #expect(names.count == 500)
        #expect(snapshot.readings.filter { $0.id == "codex.mcp" }.count == 500)
    }

    @Test func theEncodedSnapshotStaysUnderTheContractsLimit() throws {
        let snapshot = try #require(project(read(config: #"{"model":"m"}"#)))
        #expect(try encoded(snapshot).utf8.count < HarnessContract.maxSnapshotBytes)
        #expect(HarnessSnapshot.decode(try encoded(snapshot), expecting: .codex) == snapshot)
    }
}

// MARK: - Secrecy (tests 13 and 60)

@Suite struct CodexConfigProjectionSecrecyTests {
    private let secrets = ["SYNTH-ENV-TOKEN", "SYNTH-HEADER-VALUE", "SYNTH-INSTRUCTIONS", "SYNTH-PROVIDER-KEY",
                           "SYNTH-BASE-URL", "SYNTH-ARGS", "SYNTH-OTEL-HEADER", "SYNTH-COMPACT-PROMPT",
                           "SYNTH-PROJECT-PATH"]

    private func leaks(in snapshot: HarnessSnapshot) throws -> [String] {
        let text = try encoded(snapshot)
        return secrets.filter(text.contains)
    }

    @Test func aReplyHoldingSecretsYieldsASnapshotWithNoneOfThem() throws {
        let config = """
        {"model":"gpt-x",
         "developer_instructions":"SYNTH-INSTRUCTIONS",
         "compact_prompt":"SYNTH-COMPACT-PROMPT",
         "openai_base_url":"https://SYNTH-BASE-URL.invalid",
         "model_providers":{"p1":{"name":"P","env_key":"SYNTH-PROVIDER-KEY","http_headers":{"x":"SYNTH-HEADER-VALUE"}}},
         "otel":{"exporter":{"otlp-http":{"endpoint":"https://e.invalid","headers":{"authorization":"SYNTH-OTEL-HEADER"}}}},
         "projects":{"/Users/you/SYNTH-PROJECT-PATH":{"trust_level":"trusted"}},
         "mcp_servers":{"x":{"command":"run","args":["--key","SYNTH-ARGS"],"enabled":true,
                              "env":{"API_TOKEN":"SYNTH-ENV-TOKEN"},
                              "http_headers":{"authorization":"SYNTH-HEADER-VALUE"},
                              "bearer_token_env_var":"SYNTH-ENV-TOKEN"}}}
        """
        let origins = #"{"model":\#(origin(userName)),"mcp_servers.x.env.API_TOKEN":\#(origin(userName)),"mcp_servers.x.enabled":\#(origin(userName))}"#
        let snapshot = try #require(project(read(config: config, origins: origins, layers: "[\(user(config))]")))
        #expect(try leaks(in: snapshot) == [])
        #expect(reading(snapshot, "codex.instructions")?.value == .present)
        #expect(reading(snapshot, "codex.compactPrompt")?.value == .present)
        #expect(reading(snapshot, "codex.endpoint")?.value == .present)
        #expect(reading(snapshot, "codex.providers")?.value == .count(1))
        #expect(reading(snapshot, "codex.trusted")?.value == .count(1))
        #expect(reading(snapshot, "codex.telemetryExport")?.value == .list(["otlp-http"]))
        #expect(reading(snapshot, "codex.mcp", instance: "x")?.value == .bool(true))
        // Only catalog rows are read: no reading names the secret-bearing paths.
        #expect(snapshot.readings.allSatisfy { HarnessCatalog.setting($0.id) != nil })
    }

    @Test func aSecretInADisabledLayerOrAnUnreadKeyNeverAppears() throws {
        let layers = """
        [{"name":{"type":"project","dotCodexFolder":"/Users/you/work/.codex"},"version":"v",
          "disabledReason":"untrusted","config":{"developer_instructions":"SYNTH-INSTRUCTIONS","mcp_servers":{"y":{"env":{"K":"SYNTH-ENV-TOKEN"}}}}}]
        """
        let snapshot = try #require(project(read(config: "{}", layers: layers)))
        #expect(try leaks(in: snapshot) == [])
        #expect(reading(snapshot, "codex.instructions") == nil)
    }

    @Test func requirementsCopyTheFourListsAndNothingElse() throws {
        let reply = object("""
        {"requirements":{
           "allowedApprovalPolicies":["on-request"],
           "allowedSandboxModes":["read-only"],
           "allowedWebSearchModes":["cached"],
           "allowedPermissionProfiles":{":workspace":true},
           "additionalDeveloperInstructions":"SYNTH-INSTRUCTIONS",
           "modelProviders":{"p":{"apiKey":"SYNTH-PROVIDER-KEY"}},
           "chatgptBaseUrl":"https://SYNTH-BASE-URL.invalid"},
         "supportsIndependentSpeedModes":true}
        """)
        let snapshot = try #require(project(read(config: "{}"), requirements: reply))
        #expect(try leaks(in: snapshot) == [])
        #expect(snapshot.requirements == HarnessRequirements(
            allowedApprovalPolicies: ["on-request"], allowedSandboxModes: ["read-only"],
            allowedWebSearchModes: ["cached"], allowedPermissionProfiles: [":workspace": true]))
        let members = try #require(try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(snapshot.requirements)) as? [String: Any])
        #expect(Set(members.keys) == ["allowedApprovalPolicies", "allowedSandboxModes",
                                      "allowedWebSearchModes", "allowedPermissionProfiles"])
    }

    @Test func requirementsWithSecretsAndNoListsAreNilAndLeakNothing() throws {
        let reply = object(#"{"requirements":{"additionalDeveloperInstructions":"SYNTH-INSTRUCTIONS","chatgptBaseUrl":"https://SYNTH-BASE-URL.invalid"}}"#)
        let snapshot = try #require(project(read(config: "{}"), requirements: reply))
        #expect(snapshot.requirements == nil)
        #expect(try leaks(in: snapshot) == [])
    }

    @Test func modelsAndProfilesCarryOnlyTheirNamedFields() throws {
        let models = array(#"[{"model":"m1","id":"m1","displayName":"M One","description":"SYNTH-INSTRUCTIONS","hidden":false,"isDefault":true,"upgradeInfo":{"upgradeCopy":"SYNTH-PROVIDER-KEY"},"defaultReasoningEffort":"low","supportedReasoningEfforts":[{"reasoningEffort":"low","description":"SYNTH-ARGS"}],"serviceTiers":[{"id":"fast","name":"Fast","description":"SYNTH-OTEL-HEADER"}]}]"#)
        let snapshot = try #require(project(read(config: "{}"), models: models))
        #expect(snapshot.models.count == 1)
        #expect(try leaks(in: snapshot) == [])
    }
}

// MARK: - Models, profiles and requirements

@Suite struct CodexConfigProjectionListTests {
    private let emptyRead = read(config: "{}")

    private let modelList = array("""
    [{"id":"gpt-6.2-sol","model":"gpt-6.2-sol","displayName":"GPT-6.2-Sol","description":"d","hidden":false,"isDefault":true,
      "defaultReasoningEffort":"medium",
      "supportedReasoningEfforts":[{"reasoningEffort":"low","description":"l"},{"reasoningEffort":"medium","description":"m"},{"reasoningEffort":"high","description":"h"}],
      "serviceTiers":[{"id":"fast","name":"Fast","description":"f"}]},
     {"id":"gpt-hidden","model":"gpt-hidden","displayName":"Hidden","description":"d","hidden":true,"isDefault":false,
      "defaultReasoningEffort":"low","supportedReasoningEfforts":[]},
     {"id":"gpt-6.2-astra","model":"gpt-6.2-astra","displayName":"","description":"d","hidden":false,"isDefault":false,
      "defaultReasoningEffort":"low","supportedReasoningEfforts":[{"reasoningEffort":"low","description":"l"}]}]
    """)

    @Test func modelsAreParsedAndHiddenOnesDropped() throws {
        let snapshot = try #require(project(emptyRead, models: modelList))
        #expect(snapshot.models == [
            HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "high"],
                         defaultEffort: "medium", tiers: [HarnessOptionName(id: "fast", name: "Fast")], isDefault: true),
            HarnessModel(id: "gpt-6.2-astra", name: "gpt-6.2-astra", efforts: ["low"], defaultEffort: "low",
                         tiers: [], isDefault: false),
        ])
    }

    @Test func aModelEntryWithoutAnIdIsSkipped() throws {
        let entries = array(#"[{"displayName":"No id","hidden":false},{"model":"","id":"","hidden":false},{"id":"only-id","hidden":false}]"#)
        let snapshot = try #require(project(emptyRead, models: entries))
        #expect(snapshot.models.map(\.id) == ["only-id"])
    }

    @Test func profilesAreParsedWithTheirAllowedFlag() throws {
        let entries = array(#"[{"id":":read-only","description":null,"allowed":true},{"id":":workspace","description":"Edits in the folder","allowed":false},{"id":":danger-full-access","allowed":true},{"id":"team","allowed":"yes"},{"description":"no id","allowed":true}]"#)
        let snapshot = try #require(project(emptyRead, profiles: entries))
        #expect(snapshot.profiles == [
            HarnessProfile(id: ":read-only", note: nil, allowed: true),
            HarnessProfile(id: ":workspace", note: "Edits in the folder", allowed: false),
            HarnessProfile(id: ":danger-full-access", note: nil, allowed: true),
            HarnessProfile(id: "team", note: nil, allowed: false),
        ])
    }

    @Test func aMissingModelOrProfileReplyLeavesTheListEmptyAndTheReadWhole() throws {
        let snapshot = try #require(project(read(config: #"{"model":"m"}"#)))
        #expect(snapshot.models.isEmpty)
        #expect(snapshot.profiles.isEmpty)
        #expect(snapshot.requirements == nil)
        #expect(reading(snapshot, "codex.model")?.value == .string("m"))
    }

    @Test func requirementsCopyStringsAndWriteAGranularPolicyAsGranular() throws {
        let reply = object("""
        {"requirements":{"allowedApprovalPolicies":["untrusted","on-request",{"granular":{"mcp_elicitations":true,"rules":true,"sandbox_approval":false}},"never"],
          "allowedSandboxModes":["read-only","workspace-write"],"allowedWebSearchModes":["disabled","cached"],
          "allowedPermissionProfiles":{":read-only":true,":workspace":false,"team":true}}}
        """)
        let requirements = try #require(project(emptyRead, requirements: reply)?.requirements)
        #expect(requirements.allowedApprovalPolicies == ["untrusted", "on-request", "granular", "never"])
        #expect(requirements.allowedSandboxModes == ["read-only", "workspace-write"])
        #expect(requirements.allowedWebSearchModes == ["disabled", "cached"])
        #expect(requirements.allowedPermissionProfiles == [":read-only": true, ":workspace": false, "team": true])
    }

    @Test func aNullListIsNilAndAnEmptyListStaysEmpty() throws {
        let reply = object(#"{"requirements":{"allowedApprovalPolicies":null,"allowedSandboxModes":[],"allowedWebSearchModes":null,"allowedPermissionProfiles":{}}}"#)
        let requirements = try #require(project(emptyRead, requirements: reply)?.requirements)
        #expect(requirements.allowedApprovalPolicies == nil)
        #expect(requirements.allowedSandboxModes == [])
        #expect(requirements.allowedWebSearchModes == nil)
        #expect(requirements.allowedPermissionProfiles == [:])
    }

    @Test func aNullRequirementsReplyAndAFailedCallGiveNil() throws {
        #expect(try #require(project(emptyRead, requirements: object(#"{"requirements":null,"supportsIndependentSpeedModes":true}"#))).requirements == nil)
        #expect(try #require(project(emptyRead, requirements: nil)).requirements == nil)
        #expect(try #require(project(emptyRead, requirements: [:])).requirements == nil)
    }

    @Test func theRequirementsObjectItselfIsReadWhenTheCallerUnwrappedTheReply() throws {
        let inner = object(#"{"allowedWebSearchModes":["disabled"]}"#)
        #expect(try #require(project(emptyRead, requirements: inner)).requirements
                == HarnessRequirements(allowedWebSearchModes: ["disabled"]))
    }

    @Test func aWronglyTypedListRestrictsMoreNeverLess() throws {
        let reply = object(#"{"requirements":{"allowedApprovalPolicies":"on-request","allowedWebSearchModes":{"a":1},"allowedPermissionProfiles":["x"],"allowedSandboxModes":["read-only",7]}}"#)
        let requirements = try #require(project(emptyRead, requirements: reply)?.requirements)
        #expect(requirements.allowedApprovalPolicies == [])
        #expect(requirements.allowedWebSearchModes == [])
        #expect(requirements.allowedPermissionProfiles == [:])
        #expect(requirements.allowedSandboxModes == ["read-only"])
    }

    @Test func aNonBooleanProfileAllowanceIsNotAnAllowance() throws {
        let reply = object(#"{"requirements":{"allowedPermissionProfiles":{"a":true,"b":"true","c":1}}}"#)
        let requirements = try #require(project(emptyRead, requirements: reply)?.requirements)
        #expect(requirements.allowedPermissionProfiles == ["a": true, "b": false, "c": false])
    }
}
