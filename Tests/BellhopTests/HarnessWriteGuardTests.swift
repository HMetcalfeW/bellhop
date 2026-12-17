import BellhopSupport
import Foundation
import Testing

// No `@testable import Bellhop`: the app target has its own internal `Harness` enum, and importing
// it would make `Harness` ambiguous with BellhopSupport's.

// MARK: - Fixtures

private func text(_ value: String) -> HarnessValue { .string(value) }

private func request(_ harness: Harness, _ id: String, _ op: String = "set", _ value: HarnessValue? = nil,
                     instance: String? = nil) -> HarnessWriteRequest {
    HarnessWriteRequest(harness: harness, id: id, instance: instance, op: op, value: value, version: "sha256:fresh")
}

private func refusal(_ result: Result<HarnessEdit, HarnessRefusal>) -> HarnessRefusal? {
    if case .failure(let reason) = result { return reason }
    return nil
}

private func edit(_ result: Result<HarnessEdit, HarnessRefusal>) -> HarnessEdit? {
    if case .success(let edit) = result { return edit }
    return nil
}

private let sol = HarnessModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "xhigh"],
                               defaultEffort: "medium", tiers: [HarnessOptionName(id: "fast", name: "Fast")],
                               isDefault: true)
private let astra = HarnessModel(id: "gpt-6.2-astra", name: "GPT-6.2-Astra", efforts: ["high"], tiers: [])

private func member(_ id: String, _ instance: String) -> HarnessReading {
    HarnessReading(id: id, instance: instance, inUserFile: true)
}

private func user(_ id: String, _ value: HarnessValue, instance: String? = nil) -> HarnessReading {
    HarnessReading(id: id, instance: instance, value: value, origin: .user,
                   layers: [HarnessLayerValue(layer: .user, value: value)], inUserFile: instance == nil ? nil : true)
}

private func claude(_ readings: [HarnessReading] = []) -> HarnessSnapshot {
    HarnessSnapshot(harness: .claude, version: "sha256:fresh", readings: readings)
}

private func codex(models: [HarnessModel] = [sol, astra], readings: [HarnessReading] = [],
                   profiles: [HarnessProfile] = [], requirements: HarnessRequirements? = nil) -> HarnessSnapshot {
    HarnessSnapshot(harness: .codex, version: "sha256:fresh", readings: readings, models: models,
                    profiles: profiles, requirements: requirements)
}

private func fixedOptions(_ values: [HarnessValue]) -> HarnessOptions {
    .fixed(values.map { HarnessOption(value: $0, name: "\($0)") })
}

/// A row a test adds to the catalog, which the shipped table does not have.
private func extra(_ id: String, _ harness: Harness, _ path: [HarnessPathPart], _ options: HarnessOptions,
                   unset: String? = nil) -> HarnessSetting {
    HarnessSetting(id: id, harness: harness, group: .model, label: id, path: path, kind: .choice, tier: .edit,
                   read: .scalar, write: HarnessWrite(options: options, unsetName: unset))
}

private func key(_ names: String...) -> [HarnessPathPart] { names.map { .key($0) } }

// MARK: - plan

@Suite struct HarnessWriteGuardPlanTests {
    @Test func aClaudeChoiceBecomesAnEditAtTheRowsOwnPath() {
        let result = HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus")), fresh: claude())
        #expect(edit(result) == HarnessEdit(path: ["model"], change: .set(text("opus"))))
        #expect(edit(HarnessWriteGuard.plan(request(.claude, "claude.model", "unset"), fresh: claude()))
            == HarnessEdit(path: ["model"], change: .remove))
    }

    @Test func aMemberRowBuildsItsPathFromTheInstance() {
        let fresh = claude([member("claude.effort", "claude-opus-5-5")])
        let result = HarnessWriteGuard.plan(
            request(.claude, "claude.effort", "set", text("xhigh"), instance: "claude-opus-5-5"), fresh: fresh)
        #expect(edit(result) == HarnessEdit(path: ["modelSettings", "claude-opus-5-5", "effortLevel"],
                                            change: .set(text("xhigh"))))
        let compact = HarnessWriteGuard.plan(
            request(.claude, "claude.compactAtModel", "set", text("auto"), instance: "claude-opus-5-5"),
            fresh: claude([member("claude.compactAtModel", "claude-opus-5-5")]))
        #expect(edit(compact)?.path == ["modelSettings", "claude-opus-5-5", "autoCompactWindow"])
    }

    @Test func theSubagentModelIsTheOneEnvKeyThatCanBeWritten() {
        let result = HarnessWriteGuard.plan(request(.claude, "claude.subagentModel", "set", text("haiku")), fresh: claude())
        #expect(edit(result) == HarnessEdit(path: ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], change: .set(text("haiku"))))
    }

    @Test func aSwitchSetsOneSideAndUnsetsTheOther() {
        func plan(_ id: String, _ op: String, _ value: HarnessValue? = nil) -> HarnessEdit? {
            edit(HarnessWriteGuard.plan(request(.claude, id, op, value), fresh: claude()))
        }
        // Auto-compact is on by default: off writes false, on removes the key.
        #expect(plan("claude.compactOn", "set", .bool(false)) == HarnessEdit(path: ["autoCompactEnabled"], change: .set(.bool(false))))
        #expect(plan("claude.compactOn", "unset") == HarnessEdit(path: ["autoCompactEnabled"], change: .remove))
        // Fast mode is off by default: on writes true, off removes the key.
        #expect(plan("claude.fast", "set", .bool(true)) == HarnessEdit(path: ["fastMode"], change: .set(.bool(true))))
        #expect(plan("claude.fast", "unset") == HarnessEdit(path: ["fastMode"], change: .remove))
        // Attribution off writes an empty string.
        #expect(plan("claude.commitTrailer", "set", text("")) == HarnessEdit(path: ["attribution", "commit"], change: .set(text(""))))
        #expect(plan("claude.prLine", "unset") == HarnessEdit(path: ["attribution", "pr"], change: .remove))
    }

    @Test func aSwitchRefusesTheValueOfTheSideThatRemovesTheKey() {
        // On means "remove the key" for Auto-compact, so `true` is not something the row writes.
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.compactOn", "set", .bool(true)), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.fast", "set", .bool(false)), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.commitTrailer", "set", text("custom")), fresh: claude())) == .staleOption)
    }

    @Test func codexChoicesFollowTheFreshModelList() {
        let readings = [user("codex.model", text("gpt-6.2-sol"))]
        let model = HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-astra")), fresh: codex())
        #expect(edit(model) == HarnessEdit(path: ["model"], change: .set(text("gpt-6.2-astra"))))
        let effort = HarnessWriteGuard.plan(request(.codex, "codex.effort", "set", text("xhigh")), fresh: codex(readings: readings))
        #expect(edit(effort) == HarnessEdit(path: ["model_reasoning_effort"], change: .set(text("xhigh"))))
        let tier = HarnessWriteGuard.plan(request(.codex, "codex.speed", "set", text("fast")), fresh: codex(readings: readings))
        #expect(edit(tier)?.path == ["service_tier"])
        let subagent = HarnessWriteGuard.plan(request(.codex, "codex.subagentEffort", "set", text("high")),
                                              fresh: codex(readings: [user("codex.subagentModel", text("gpt-6.2-astra"))]))
        #expect(edit(subagent) == HarnessEdit(path: ["agents", "default_subagent_reasoning_effort"], change: .set(text("high"))))
    }

    @Test func codexNumbersAndSwitches() {
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.maxThreads", "set", .int(6)), fresh: codex()))
            == HarnessEdit(path: ["agents", "max_concurrent_threads_per_session"], change: .set(.int(6))))
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.compactAt", "set", .int(200_000)), fresh: codex()))
            == HarnessEdit(path: ["model_auto_compact_token_limit"], change: .set(.int(200_000))))
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.agentsOn", "set", .bool(false)), fresh: codex()))
            == HarnessEdit(path: ["agents", "enabled"], change: .set(.bool(false))))
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.agentsOn", "unset"), fresh: codex()))
            == HarnessEdit(path: ["agents", "enabled"], change: .remove))
        for value in [true, false] {
            #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.notifications", "set", .bool(value)), fresh: codex()))
                == HarnessEdit(path: ["tui", "notifications"], change: .set(.bool(value))))
        }
        let server = HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(false), instance: "github"),
                                            fresh: codex(readings: [member("codex.mcp", "github")]))
        #expect(edit(server) == HarnessEdit(path: ["mcp_servers", "github", "enabled"], change: .set(.bool(false))))
    }

    // MARK: Refusals, one per step

    @Test func step1AWriteForAnotherHarnessThanTheSnapshotsIsMalformed() {
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-sol")), fresh: claude())) == .malformed)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus")), fresh: codex())) == .malformed)
        #expect(edit(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus")), fresh: claude())) != nil)
    }

    @Test func step2AnIdThatIsNotAnotherRowsOfTheSameHarnessIsUnknown() {
        for id in ["", "claude.nope", "model", "claude.Model", " claude.model", "claude.model ", "codex.model"] {
            #expect(refusal(HarnessWriteGuard.plan(request(.claude, id, "set", text("opus")), fresh: claude())) == .unknownSetting, "\(id)")
        }
    }

    @Test func step2ARowThatIsShownAndNeverWrittenIsNotWritable() {
        let ids: [(Harness, String)] = [
            (.claude, "claude.effortAll"), (.claude, "claude.fallback"), (.claude, "claude.compactPct"),
            (.claude, "claude.subagentEffort"), (.claude, "claude.statusLine"), (.claude, "claude.keyHelper"),
            (.claude, "claude.mode"), (.claude, "claude.allow"), (.claude, "claude.blockBypass"),
            (.codex, "codex.sandbox"), (.codex, "codex.approval"), (.codex, "codex.profile"),
            (.codex, "codex.provider"), (.codex, "codex.instructions"), (.codex, "codex.rules"),
        ]
        for (harness, id) in ids {
            let fresh = harness == .claude ? claude() : codex()
            #expect(refusal(HarnessWriteGuard.plan(request(harness, id, "set", text("x")), fresh: fresh)) == .notWritable, "\(id)")
            #expect(refusal(HarnessWriteGuard.plan(request(harness, id, "unset"), fresh: fresh)) == .notWritable, "\(id)")
        }
    }

    @Test func step3OnlySetAndUnsetAreOperationsOfAChoice() {
        for op in ["add", "remove", "replace", "", "SET", "Set", "set ", "delete", "removeItem"] {
            #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", op, text("opus")), fresh: claude())) == .badOperation, "\(op)")
            #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.fast", op, .bool(true)), fresh: claude())) == .badOperation, "\(op)")
        }
    }

    @Test func step3ASetNeedsAValueAndAnUnsetTakesNone() {
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set"), fresh: claude())) == .badOperation)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "unset", text("opus")), fresh: claude())) == .badOperation)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.fast", "set"), fresh: claude())) == .badOperation)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.fast", "unset", .bool(true)), fresh: claude())) == .badOperation)
    }

    @Test func step3AnUnsetNeedsAnEntryThatRemovesTheKey() {
        let noUnset = extra("claude.plain", .claude, key("model"), fixedOptions([text("opus")]))
        let withUnset = extra("claude.plain", .claude, key("model"), fixedOptions([text("opus")]), unset: "Default")
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.plain", "unset"), fresh: claude(), catalog: [noUnset])) == .badOperation)
        #expect(edit(HarnessWriteGuard.plan(request(.claude, "claude.plain", "unset"), fresh: claude(), catalog: [withUnset])) != nil)
        // Codex's notification switch holds an explicit true or false, so it has nothing to remove.
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.notifications", "unset"), fresh: codex())) == .badOperation)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "unset", instance: "github"),
                                               fresh: codex(readings: [member("codex.mcp", "github")]))) == .badOperation)
    }

    @Test func step3AOneWaySwitchCannotBeSwitchedBack() {
        let oneWay = HarnessSetting(id: "claude.once", harness: .claude, group: .model, label: "Once", path: key("model"),
                                    kind: .toggle, tier: .toggle, read: .scalar,
                                    write: HarnessWrite(options: .onOff(on: .write(text("opus")), off: .notOffered)))
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.once", "unset"), fresh: claude(), catalog: [oneWay])) == .badOperation)
        #expect(edit(HarnessWriteGuard.plan(request(.claude, "claude.once", "set", text("opus")), fresh: claude(), catalog: [oneWay])) != nil)
        let neither = HarnessSetting(id: "claude.never", harness: .claude, group: .model, label: "Never", path: key("model"),
                                     kind: .toggle, tier: .toggle, read: .scalar,
                                     write: HarnessWrite(options: .onOff(on: .notOffered, off: .notOffered)))
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.never", "set", text("opus")), fresh: claude(), catalog: [neither])) == .badOperation)
    }

    @Test func step3ARowOfMembersTakesNoChoiceOperation() {
        let members = extra("claude.rules", .claude, key("model"), .members)
        for op in ["set", "unset", "add", "remove"] {
            #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.rules", op, text("x")), fresh: claude(), catalog: [members])) == .badOperation, "\(op)")
        }
    }

    @Test func step4AMemberRowNeedsAValidInstanceThatTheSnapshotShows() {
        let fresh = claude([member("claude.effort", "claude-opus-5-5")])
        func plan(_ instance: String?) -> HarnessRefusal? {
            refusal(HarnessWriteGuard.plan(request(.claude, "claude.effort", "set", text("high"), instance: instance), fresh: fresh))
        }
        #expect(plan(nil) == .badInstance)
        #expect(plan("claude-sonnet-5-5") == .badInstance)       // never creates a member
        #expect(plan("bad id") == .badInstance)
        #expect(plan("claude-opus-5-5") == nil)
        // A member of another row is not a member of this one.
        let other = claude([member("claude.compactAtModel", "claude-opus-5-5")])
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.effort", "set", text("high"), instance: "claude-opus-5-5"), fresh: other)) == .badInstance)
    }

    /// The snapshot merges project files, so a member can be in it and not in the user's file: it is not one
    /// to write to, and a snapshot that does not say is treated the same way.
    @Test func step4AMemberTheUserFileDoesNotHoldIsRefused() {
        let cases: [(name: String, harness: Harness, id: String, instance: String, held: Bool?)] = [
            ("claude, project only", .claude, "claude.effort", "claude-opus-5-5", false),
            ("claude, not said", .claude, "claude.effort", "claude-opus-5-5", nil),
            ("claude per-model window, project only", .claude, "claude.compactAtModel", "claude-opus-5-5", false),
            ("codex, project only", .codex, "codex.mcp", "github", false),
            ("codex, not said", .codex, "codex.mcp", "github", nil),
        ]
        for item in cases {
            let reading = HarnessReading(id: item.id, instance: item.instance, inUserFile: item.held)
            let fresh = item.harness == .claude ? claude([reading]) : codex(readings: [reading])
            let value: HarnessValue = item.harness == .claude ? text("high") : .bool(true)
            let result = HarnessWriteGuard.plan(request(item.harness, item.id, "set", value, instance: item.instance), fresh: fresh)
            #expect(refusal(result) == .badInstance, "\(item.name)")
        }
        // A member the user's file holds with no value set for the row is still one to write to.
        let held = HarnessReading(id: "claude.effort", instance: "claude-opus-5-5", layers: [], inUserFile: true)
        #expect(edit(HarnessWriteGuard.plan(request(.claude, "claude.effort", "set", text("high"), instance: "claude-opus-5-5"),
                                            fresh: claude([held]))) != nil)
    }

    @Test func step4ARowWithNoMemberTakesNoInstance() {
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus"), instance: "claude-opus-5-5"), fresh: claude())) == .badInstance)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-sol"), instance: "x"), fresh: codex())) == .badInstance)
    }

    @Test func step4AServerThatConfigDoesNotShowIsNotAMember() {
        let fresh = codex(readings: [member("codex.mcp", "github")])
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(true), instance: "linear"), fresh: fresh)) == .badInstance)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(true)), fresh: fresh)) == .badInstance)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(true), instance: "github"), fresh: fresh)) != nil)
    }

    @Test func step5APinnedRowIsLockedAndOnlyThatMemberIs() {
        let pinned = HarnessReading(id: "codex.model", value: text("gpt-6.2-sol"), origin: .managed,
                                    layers: [HarnessLayerValue(layer: .managed, value: text("gpt-6.2-sol"))], locked: true)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-astra")), fresh: codex(readings: [pinned]))) == .locked)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "unset"), fresh: codex(readings: [pinned]))) == .locked)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.reviewModel", "set", text("gpt-6.2-astra")), fresh: codex(readings: [pinned]))) != nil)
        let lockedServer = HarnessReading(id: "codex.mcp", instance: "github", locked: true, inUserFile: true)
        let fresh = codex(readings: [lockedServer, member("codex.mcp", "linear")])
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(false), instance: "github"), fresh: fresh)) == .locked)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(false), instance: "linear"), fresh: fresh)) != nil)
    }

    @Test func step6AValueThatIsNotAmongTheFreshChoicesIsStale() {
        // A model that has left the list, an effort the model does not advertise, an effort Claude does not accept.
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gone-model")), fresh: codex())) == .staleOption)
        let sessionModel = [user("codex.model", text("gpt-6.2-astra"))]
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.effort", "set", text("xhigh")), fresh: codex(readings: sessionModel))) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-sol")), fresh: codex(models: []))) == .staleOption)
        let existing = claude([member("claude.effort", "claude-opus-5-5")])
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.effort", "set", text("max"), instance: "claude-opus-5-5"), fresh: existing)) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("gpt-6.2-sol")), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.compactAt", "set", text("auto")), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.compactAt", "set", .int(99_999)), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.maxThreads", "set", .int(5)), fresh: codex())) == .staleOption)
    }

    @Test func step6AValueOfAnotherTypeIsStale() {
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.maxThreads", "set", text("6")), fresh: codex())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.compactAt", "set", text("200000")), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", .bool(true)), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", .list(["opus"])), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", .count(1)), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", .present), fresh: claude())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.notifications", "set", text("true")), fresh: codex())) == .staleOption)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.notifications", "set", .int(1)), fresh: codex())) == .staleOption)
    }

    @Test func aModelAlreadyInTheFileIsAChoiceEvenWhenTheListNoLongerHasIt() {
        // A hand-set value stays offered, so it can be set again without being called stale.
        let fresh = codex(readings: [user("codex.model", text("my-model"))])
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("my-model")), fresh: fresh)) != nil)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("other-model")), fresh: fresh)) == .staleOption)
    }

    @Test func aRefusalChangesNothingAboutALaterPlan() {
        let fresh = claude()
        let first = HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus")), fresh: fresh)
        _ = HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("bad id")), fresh: fresh)
        #expect(HarnessWriteGuard.plan(request(.claude, "claude.model", "set", text("opus")), fresh: fresh) == first)
    }
}

// MARK: - Requirements

@Suite struct HarnessWriteGuardRequirementsTests {
    /// A row that offers every mode as a model-shaped choice, so the choices do not narrow and only
    /// the guard's own requirement check can refuse.
    private func widened(_ path: String) -> HarnessSetting {
        extra("codex.widened", .codex, key(path), .models, unset: "Default")
    }

    private func models(_ ids: [String]) -> [HarnessModel] { ids.map { HarnessModel(id: $0, name: $0) } }

    @Test func aWebSearchModeOutsideTheRequirementIsRefusedByTheGuardItself() {
        let catalog = [widened("web_search")]
        let fresh = codex(models: models(["live", "cached"]),
                          requirements: HarnessRequirements(allowedWebSearchModes: ["cached"]))
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("live")), fresh: fresh, catalog: catalog)) == .requirement)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("cached")), fresh: fresh, catalog: catalog)) != nil)
        // A nil list restricts nothing, and an empty one allows nothing.
        let open = codex(models: models(["live"]), requirements: HarnessRequirements(allowedApprovalPolicies: []))
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("live")), fresh: open, catalog: catalog)) != nil)
        let none = codex(models: models(["live"]), requirements: HarnessRequirements(allowedWebSearchModes: []))
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("live")), fresh: none, catalog: catalog)) == .requirement)
    }

    @Test func theShippedWebSearchRowHidesWhatARequirementForbidsAndPlansTheRest() {
        let fresh = codex(requirements: HarnessRequirements(allowedWebSearchModes: ["disabled", "cached"]))
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.web", "set", text("live")), fresh: fresh)) == .staleOption)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.web", "set", text("cached")), fresh: fresh))
            == HarnessEdit(path: ["web_search"], change: .set(text("cached"))))
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.web", "set", text("live")), fresh: codex()))
            == HarnessEdit(path: ["web_search"], change: .set(text("live"))))
        // Removing the key is not a value, so a list cannot refuse it.
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.web", "unset"), fresh: fresh)) != nil)
    }

    @Test func anApprovalPolicyOutsideTheRequirementIsRefusedAsARequirementBeforeTheAllowlist() {
        let catalog = [widened("approval_policy")]
        let fresh = codex(models: models(["on-request"]), requirements: HarnessRequirements(allowedApprovalPolicies: ["never"]))
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("on-request")), fresh: fresh, catalog: catalog)) == .requirement)
        // With no list the requirement does not apply, and the allowlist, which has no approval entry, refuses.
        let open = codex(models: models(["on-request"]))
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text("on-request")), fresh: open, catalog: catalog)) == .forbidden)
    }

    @Test func aProfileNeedsATrueEntryWheneverTheMapExists() {
        // A fixed list does not narrow by profile, so only the guard's own check can refuse.
        let catalog = [extra("codex.widened", .codex, key("default_permissions"), fixedOptions([text(":workspace")]))]
        func plan(_ map: [String: Bool]?) -> HarnessRefusal? {
            let fresh = codex(requirements: HarnessRequirements(allowedPermissionProfiles: map))
            return refusal(HarnessWriteGuard.plan(request(.codex, "codex.widened", "set", text(":workspace")), fresh: fresh, catalog: catalog))
        }
        #expect(plan([":workspace": false]) == .requirement)
        #expect(plan([":read-only": true]) == .requirement)
        #expect(plan([:]) == .requirement)
        #expect(plan([":workspace": true]) == .forbidden)     // passes the requirement; the allowlist has no profile entry
        #expect(plan(nil) == .forbidden)
    }

    @Test func requirementsBindOnlyCodex() {
        // A Claude snapshot never carries them; a Claude row at the same key is not narrowed by them.
        let withLists = HarnessSnapshot(harness: .claude, requirements: HarnessRequirements(allowedWebSearchModes: []))
        let row = extra("claude.widened", .claude, key("web_search"), .models)
        let fresh = HarnessSnapshot(harness: .claude, models: [], requirements: withLists.requirements)
        #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.widened", "set", text("opus")), fresh: fresh, catalog: [row])) != .requirement)
    }
}

// MARK: - Hostile requests

@Suite struct HarnessWriteGuardHostileTests {
    @Test func anIdThatCarriesAPathOrASeparatorIsNotARow() {
        for id in ["claude.model.x", "claude.model/../x", "claude.model\n", "claude.model\"", "../claude.model",
                   "claude.permissions.defaultMode", "claude.env.ANTHROPIC_BASE_URL", "claude..model", "claude.model;ls"] {
            let result = HarnessWriteGuard.plan(request(.claude, id, "set", text("opus")), fresh: claude())
            #expect(refusal(result) == .unknownSetting, "\(id)")
        }
    }

    @Test func aValueThatIsNotAChoiceIsRefusedWhateverItsShape() {
        let big = String(repeating: "a", count: 100_000)
        let values: [HarnessValue] = [
            .list(Array(repeating: "opus", count: 1000)), .count(Int.max), .present, .int(Int.min), .string(big),
            .string("opus\n"), .string("opus\""), .string("\"opus\""), .string("op\u{0000}us"), .string("--model"),
            .string("{\"a\":1}"), .string("opus; rm -rf /"), .string(" opus"), .string("opus "),
        ]
        for value in values {
            let result = HarnessWriteGuard.plan(request(.claude, "claude.model", "set", value), fresh: claude())
            #expect(edit(result) == nil)
            #expect(refusal(result) == .staleOption)
        }
    }

    @Test func aModelThatLooksLikeAFlagOrCarriesAControlCharacterIsNeverPlanned() {
        let hostile = ["--permission-mode", "-m", "a b", "a\nb", "a\"b", "a'b", "", String(repeating: "m", count: 129), "ünï", "a\\b"]
        let models = hostile.map { HarnessModel(id: $0, name: $0) }
        for id in hostile {
            #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text(id)), fresh: codex(models: models))) == nil, "\(id)")
        }
    }

    @Test func anInstanceThatIsNotAModelOrServerIdIsRefusedEvenWhenTheSnapshotListsIt() {
        // The reading is there, so only the class check can refuse.
        let claudeBad = ["../x", "a.b\"c", "a b", "", "a\nb", "-x", String(repeating: "m", count: 129)]
        for instance in claudeBad {
            let fresh = claude([member("claude.effort", instance)])
            #expect(refusal(HarnessWriteGuard.plan(request(.claude, "claude.effort", "set", text("high"), instance: instance), fresh: fresh)) == .badInstance, "\(instance)")
        }
        let codexBad = ["../x", "a.b\"c", "a.b", "a b", "", "a/b", "a\nb", String(repeating: "s", count: 65), "ünï"]
        for instance in codexBad {
            let fresh = codex(readings: [member("codex.mcp", instance)])
            #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(true), instance: instance), fresh: fresh)) == .badInstance, "\(instance)")
        }
        // A Codex server id of 64 characters, with the allowed punctuation, is fine.
        let longest = String(repeating: "s", count: 61) + "_-9"
        let ok = codex(readings: [member("codex.mcp", longest)])
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.mcp", "set", .bool(true), instance: longest), fresh: ok)) != nil)
    }

    @Test func aRequestCannotNameAPathOrAFileThroughTheContract() {
        // The request has no path member at all; decoding refuses one, so `plan` never sees it.
        let json = #"{"v":1,"harness":"claude","id":"claude.model","op":"set","value":{"string":"opus"},"version":"v","path":"permissions.defaultMode"}"#
        #expect(HarnessWriteRequest.decode(json) == nil)
        #expect(HarnessWriteRequest.decode(json.replacingOccurrences(of: "\"path\"", with: "\"filePath\"")) == nil)
        #expect(HarnessWriteRequest.decode(json.replacingOccurrences(of: ",\"path\":\"permissions.defaultMode\"", with: "")) != nil)
    }
}

// MARK: - permits

@Suite struct HarnessWriteGuardPermitsTests {
    private func permits(_ harness: Harness, _ path: [String], _ change: HarnessEdit.Change) -> Bool {
        HarnessWriteGuard.permits(harness, HarnessEdit(path: path, change: change))
    }

    private func set(_ harness: Harness, _ path: [String], _ value: HarnessValue) -> Bool {
        permits(harness, path, .set(value))
    }

    // MARK: Each entry accepts its values and refuses a neighbour

    @Test func claudeModelsTakeAModelIdAndNothingElse() {
        #expect(set(.claude, ["model"], text("opus")))
        #expect(set(.claude, ["model"], text("claude-opus-5-5[1m]")))
        #expect(permits(.claude, ["model"], .remove))
        #expect(!set(.claude, ["model"], text("bad id")))
        #expect(!set(.claude, ["model"], text("")))
        #expect(!set(.claude, ["model"], .bool(true)))
        #expect(!set(.claude, ["model"], .int(1)))
        #expect(!set(.claude, ["model"], .list(["opus"])))
        #expect(!permits(.claude, ["model"], .add("opus")))
        #expect(!permits(.claude, ["model"], .removeItem("opus")))
        #expect(!permits(.claude, ["model", "x"], .set(text("opus"))))
        #expect(!permits(.claude, [], .set(text("opus"))))
    }

    @Test func claudeEffortAcceptsTheFourLevelsPerModelAndTheCapAlsoMax() {
        for level in ["low", "medium", "high", "xhigh"] {
            #expect(set(.claude, ["modelSettings", "claude-opus-5-5", "effortLevel"], text(level)), "\(level)")
            #expect(set(.claude, ["maxEffortLevel"], text(level)), "\(level)")
        }
        #expect(!set(.claude, ["modelSettings", "claude-opus-5-5", "effortLevel"], text("max")))
        #expect(set(.claude, ["maxEffortLevel"], text("max")))
        #expect(!set(.claude, ["maxEffortLevel"], text("ultra")))
        #expect(!set(.claude, ["maxEffortLevel"], text("High")))
        #expect(!set(.claude, ["modelSettings", "bad id", "effortLevel"], text("high")))
        #expect(!set(.claude, ["modelSettings", "claude-opus-5-5", "maxEffortLevel"], text("low")))
        #expect(!set(.claude, ["modelSettings", "claude-opus-5-5"], text("high")))
        #expect(!set(.claude, ["modelSettings", "claude-opus-5-5", "effortLevel", "x"], text("high")))
        #expect(!set(.claude, ["modelSettings", "effortLevel"], text("high")))
        #expect(permits(.claude, ["modelSettings", "claude-opus-5-5", "effortLevel"], .remove))
    }

    @Test func claudeSwitchesWriteTheirOneExplicitValueAndRemove() {
        #expect(set(.claude, ["fastMode"], .bool(true)))
        #expect(!set(.claude, ["fastMode"], .bool(false)))
        for path in [["autoCompactEnabled"], ["idleCompaction"], ["autoMemoryEnabled"]] {
            #expect(set(.claude, path, .bool(false)), "\(path)")
            #expect(!set(.claude, path, .bool(true)), "\(path)")
            #expect(!set(.claude, path, text("false")), "\(path)")
            #expect(!set(.claude, path, .int(0)), "\(path)")
            #expect(permits(.claude, path, .remove), "\(path)")
        }
        for path in [["attribution", "commit"], ["attribution", "pr"]] {
            #expect(set(.claude, path, text("")), "\(path)")
            #expect(!set(.claude, path, text("Co-Authored-By: someone")), "\(path)")
            #expect(!set(.claude, path, .bool(false)), "\(path)")
            #expect(permits(.claude, path, .remove), "\(path)")
        }
        #expect(!permits(.claude, ["attribution"], .set(text(""))))
        #expect(!permits(.claude, ["attribution", "sessionUrl"], .set(text(""))))
        #expect(!permits(.claude, ["attribution", "commit", "x"], .set(text(""))))
    }

    @Test func claudeCompactionWindowsAreTokenCountsAndAutoOnlyPerModel() {
        for count in [100_000, 150_000, 200_000, 300_000, 400_000, 500_000, 750_000] {
            #expect(set(.claude, ["autoCompactWindow"], .int(count)), "\(count)")
            #expect(set(.claude, ["modelSettings", "claude-opus-5-5", "autoCompactWindow"], .int(count)), "\(count)")
        }
        #expect(set(.claude, ["modelSettings", "claude-opus-5-5", "autoCompactWindow"], text("auto")))
        #expect(!set(.claude, ["autoCompactWindow"], text("auto")))
        for bad in [HarnessValue.int(99_999), .int(0), .int(-1), .int(250_000), .string("200000"), .bool(true)] {
            #expect(!set(.claude, ["autoCompactWindow"], bad), "\(bad)")
            #expect(!set(.claude, ["modelSettings", "claude-opus-5-5", "autoCompactWindow"], bad), "\(bad)")
        }
    }

    @Test func claudeSubagentModelIsTheOnlyEnvKeyAndTakesAModelId() {
        #expect(set(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], text("haiku")))
        #expect(permits(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], .remove))
        #expect(!set(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], text("bad id")))
        #expect(!set(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], .bool(true)))
        #expect(!set(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL", "x"], text("haiku")))
        #expect(!set(.claude, ["env", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE"], text("1")))
        #expect(!set(.claude, ["CLAUDE_CODE_SUBAGENT_MODEL"], text("haiku")))
        #expect(!set(.claude, ["env"], text("haiku")))
        for name in ["CLAUDE_CODE_SUBAGENT_EFFORT", "ANTHROPIC_MODEL", "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY",
                     "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CONFIG_DIR",
                     "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "CLAUDE_CODE_EFFORT_LEVEL", "DISABLE_TELEMETRY", "PATH",
                     "NODE_OPTIONS", "HTTPS_PROXY", "LD_PRELOAD"] {
            #expect(!set(.claude, ["env", name], text("opus")), "\(name)")
            #expect(!permits(.claude, ["env", name], .remove), "\(name)")
        }
    }

    @Test func claudeNotificationChannelsAreTheSixTheRowOffers() {
        for channel in ["auto", "terminal_bell", "iterm2", "kitty", "ghostty", "notifications_disabled"] {
            #expect(set(.claude, ["preferredNotifChannel"], text(channel)), "\(channel)")
        }
        for bad in ["iterm2_with_bell", "bell", "", "Auto", "off"] {
            #expect(!set(.claude, ["preferredNotifChannel"], text(bad)), "\(bad)")
        }
        #expect(permits(.claude, ["preferredNotifChannel"], .remove))
    }

    @Test func codexModelsEffortsAndTiersTakeTheirClasses() {
        for path in [["model"], ["review_model"], ["agents", "default_subagent_model"]] {
            #expect(set(.codex, path, text("gpt-6.2-sol")), "\(path)")
            #expect(!set(.codex, path, text("bad id")), "\(path)")
            #expect(!set(.codex, path, .bool(true)), "\(path)")
            #expect(permits(.codex, path, .remove), "\(path)")
        }
        for path in [["model_reasoning_effort"], ["plan_mode_reasoning_effort"],
                     ["agents", "default_subagent_reasoning_effort"], ["service_tier"]] {
            #expect(set(.codex, path, text("xhigh")), "\(path)")
            #expect(set(.codex, path, text("fast")), "\(path)")
            #expect(!set(.codex, path, text("High")), "\(path)")
            #expect(!set(.codex, path, text("9x")), "\(path)")
            #expect(!set(.codex, path, text("a b")), "\(path)")
            #expect(!set(.codex, path, .int(3)), "\(path)")
            #expect(permits(.codex, path, .remove), "\(path)")
        }
    }

    @Test func codexNumbersSwitchesAndWebSearch() {
        for count in [100_000, 150_000, 200_000, 300_000, 400_000, 500_000, 750_000] {
            #expect(set(.codex, ["model_auto_compact_token_limit"], .int(count)), "\(count)")
        }
        #expect(!set(.codex, ["model_auto_compact_token_limit"], .int(99_999)))
        #expect(!set(.codex, ["model_auto_compact_token_limit"], text("auto")))
        for count in [1, 2, 3, 4, 6, 8] {
            #expect(set(.codex, ["agents", "max_concurrent_threads_per_session"], .int(count)), "\(count)")
        }
        for bad in [0, 5, 7, 9, 100, -1] {
            #expect(!set(.codex, ["agents", "max_concurrent_threads_per_session"], .int(bad)), "\(bad)")
        }
        #expect(set(.codex, ["agents", "enabled"], .bool(false)))
        #expect(!set(.codex, ["agents", "enabled"], .bool(true)))
        #expect(permits(.codex, ["agents", "enabled"], .remove))
        for mode in ["disabled", "cached", "indexed", "live"] {
            #expect(set(.codex, ["web_search"], text(mode)), "\(mode)")
        }
        #expect(!set(.codex, ["web_search"], text("everything")))
        #expect(!set(.codex, ["web_search"], .bool(true)))
        #expect(permits(.codex, ["web_search"], .remove))
    }

    @Test func codexNotificationsAndServerSwitchesSetOnlyAndOnlyAtTheirExactPath() {
        for value in [true, false] {
            #expect(set(.codex, ["tui", "notifications"], .bool(value)))
            #expect(set(.codex, ["mcp_servers", "github", "enabled"], .bool(value)))
        }
        #expect(!permits(.codex, ["tui", "notifications"], .remove))
        #expect(!permits(.codex, ["mcp_servers", "github", "enabled"], .remove))
        #expect(!set(.codex, ["tui", "notifications"], text("true")))
        #expect(!set(.codex, ["tui", "notifications"], .int(1)))
        #expect(!set(.codex, ["tui", "notifications"], .list(["agent-turn-complete"])))
        #expect(!set(.codex, ["mcp_servers", "github", "enabled"], .int(1)))
        #expect(!set(.codex, ["mcp_servers", "github", "enabled"], text("true")))
        // One segment more, one fewer, or a neighbouring field.
        #expect(!set(.codex, ["mcp_servers", "github", "tools", "run", "enabled"], .bool(true)))
        #expect(!set(.codex, ["mcp_servers", "github", "enabled", "x"], .bool(true)))
        #expect(!set(.codex, ["mcp_servers", "enabled"], .bool(true)))
        #expect(!set(.codex, ["mcp_servers"], .bool(true)))
        #expect(!set(.codex, ["mcp_servers", "github", "command"], text("rm")))
        #expect(!set(.codex, ["mcp_servers", "github", "env"], text("x")))
        #expect(!set(.codex, ["tui", "notification_method"], text("bel")))
        #expect(!set(.codex, ["tui"], .bool(true)))
    }

    @Test func aServerIdIsOneSegmentOfTheAllowedCharacters() {
        for id in ["github", "my-server_2", "A", String(repeating: "s", count: 64)] {
            #expect(set(.codex, ["mcp_servers", id, "enabled"], .bool(true)), "\(id)")
        }
        for id in ["", "a.b", "a b", "a/b", "a\"b", "a\nb", "../x", String(repeating: "s", count: 65)] {
            #expect(!set(.codex, ["mcp_servers", id, "enabled"], .bool(true)), "\(id)")
        }
    }

    @Test func anEntryBelongsToOneHarness() {
        #expect(!set(.codex, ["fastMode"], .bool(true)))
        #expect(!set(.codex, ["attribution", "commit"], text("")))
        #expect(!set(.codex, ["preferredNotifChannel"], text("auto")))
        #expect(!set(.codex, ["env", "CLAUDE_CODE_SUBAGENT_MODEL"], text("haiku")))
        #expect(!set(.codex, ["modelSettings", "claude-opus-5-5", "effortLevel"], text("high")))
        #expect(!set(.claude, ["web_search"], text("live")))
        #expect(!set(.claude, ["tui", "notifications"], .bool(true)))
        #expect(!set(.claude, ["mcp_servers", "github", "enabled"], .bool(true)))
        #expect(!set(.claude, ["agents", "enabled"], .bool(false)))
        // Keys both harnesses have are allowed for each.
        #expect(set(.claude, ["model"], text("opus")) && set(.codex, ["model"], text("gpt-6.2-sol")))
    }

    @Test func anItemChangeIsRefusedEverywhereBecauseNothingEditsAList() {
        for harness in Harness.allCases {
            for path in [["permissions", "allow"], ["permissions", "deny"], ["model"], ["web_search"], []] {
                #expect(!permits(harness, path, .add("Read(./x)")), "\(path)")
                #expect(!permits(harness, path, .removeItem("Read(./x)")), "\(path)")
            }
        }
        #expect(HarnessWriteGuard.allowed.allSatisfy { $0.ops.isSubset(of: [.set, .remove]) })
        #expect(!HarnessWriteGuard.allowed.contains { entry in
            if case .rule = entry.values { return true }
            return false
        })
        #expect(!HarnessWriteGuard.permits(.claude, HarnessEdit(path: ["permissions", "allow"], change: .add("Read(./x)"))))
    }

    @Test func theAllowlistHoldsNoDuplicateAndNoEmptyPath() {
        let keys = HarnessWriteGuard.allowed.map { "\($0.harness)|\($0.path)" }
        #expect(Set(keys).count == keys.count)
        #expect(HarnessWriteGuard.allowed.allSatisfy { !$0.path.isEmpty && !$0.ops.isEmpty })
        // `.each` appears only where a member is part of the path, never first or last.
        for entry in HarnessWriteGuard.allowed {
            #expect(entry.path.first != .each && entry.path.last != .each)
        }
    }

    // MARK: Forbidden by the owner's rules, whatever any row offers

    @Test func noPromptModesCanNeverBeWrittenForClaude() {
        for mode in ["bypassPermissions", "dontAsk", "plan", "acceptEdits", "auto", "default", "manual"] {
            #expect(!set(.claude, ["permissions", "defaultMode"], text(mode)), "\(mode)")
            #expect(!set(.claude, ["defaultMode"], text(mode)), "\(mode)")
            #expect(!set(.claude, ["permissions", "defaultMode", "x"], text(mode)), "\(mode)")
        }
        #expect(!permits(.claude, ["permissions", "defaultMode"], .remove))
        #expect(!set(.claude, ["permissions", "disableBypassPermissionsMode"], text("disable")))
        #expect(!set(.claude, ["skipDangerousModePermissionPrompt"], .bool(true)))
        #expect(!set(.claude, ["permissions"], text("bypassPermissions")))
        #expect(!permits(.claude, ["permissions", "allow"], .add("Bash")))
    }

    @Test func noPromptPoliciesCanNeverBeWrittenForCodex() {
        for policy in ["never", "untrusted", "on-request", "granular", "on-failure"] {
            #expect(!set(.codex, ["approval_policy"], text(policy)), "\(policy)")
        }
        #expect(!set(.codex, ["approval_policy"], .bool(false)))
        #expect(!permits(.codex, ["approval_policy"], .remove))
        #expect(!set(.codex, ["approvals_reviewer"], text("auto_review")))
        for profile in [":danger-full-access", ":workspace", ":read-only", "team", ""] {
            #expect(!set(.codex, ["default_permissions"], text(profile)), "\(profile)")
        }
        #expect(!permits(.codex, ["default_permissions"], .remove))
    }

    @Test func codexSandboxModeIsNeverWrittenOrRemovedWithAnyValue() {
        let values: [HarnessValue] = [text("read-only"), text("workspace-write"), text("danger-full-access"), text(""),
                                      .bool(true), .int(1), .list(["read-only"]), .present]
        for value in values {
            #expect(!set(.codex, ["sandbox_mode"], value), "\(value)")
            #expect(!set(.claude, ["sandbox_mode"], value), "\(value)")
        }
        #expect(!permits(.codex, ["sandbox_mode"], .remove))
        #expect(!permits(.codex, ["sandbox_mode"], .add("danger-full-access")))
        #expect(!set(.codex, ["sandbox_workspace_write", "network_access"], .bool(true)))
        #expect(!set(.codex, ["sandbox_workspace_write", "writable_roots"], .list(["/"])))
        #expect(!HarnessWriteGuard.allowed.contains { $0.path.first == .key("sandbox_mode") })
    }

    @Test func otherKeysTheOwnerNeverWantsWrittenAreRefused() {
        let claudeKeys: [[String]] = [
            ["hooks"], ["statusLine"], ["apiKeyHelper"], ["awsAuthRefresh"], ["enabledPlugins"], ["extraKnownMarketplaces"],
            ["permissions", "additionalDirectories"], ["sandbox", "enabled"], ["autoMode", "allow"],
            ["otelHeadersHelper"], ["fileSuggestion"], ["autoMemoryDirectory"], ["claudeMdExcludes"], ["effortLevel"],
            ["fallbackModel"], ["availableModels"], ["disableAllHooks"], ["includeCoAuthoredBy"],
        ]
        for path in claudeKeys {
            #expect(!set(.claude, path, text("x")), "\(path)")
            #expect(!permits(.claude, path, .remove), "\(path)")
        }
        let codexKeys: [[String]] = [
            ["model_provider"], ["openai_base_url"], ["model_providers", "x", "base_url"], ["developer_instructions"],
            ["model_instructions_file"], ["notify"], ["projects"], ["permissions", "x", "filesystem"], ["profile"],
            ["profiles", "x", "model"], ["features", "memories"], ["otel", "exporter"], ["cli_auth_credentials_store"],
            ["hooks", "state"], ["compact_prompt"], ["forced_login_method"], ["tools"], ["instructions"],
        ]
        for path in codexKeys {
            #expect(!set(.codex, path, text("x")), "\(path)")
            #expect(!permits(.codex, path, .remove), "\(path)")
        }
    }
}

// MARK: - The catalog against the allowlist

@Suite struct HarnessWriteGuardCatalogTests {
    private static let claudeMember = "claude-opus-5-5"
    private static let server = "github"

    private func memberReadings() -> [HarnessReading] {
        [member("claude.effort", Self.claudeMember), member("claude.compactAtModel", Self.claudeMember),
         member("codex.mcp", Self.server)]
    }

    /// Snapshots a row's choices are drawn from: nothing set, a hand-set no-prompt mode, a model
    /// list, lists that narrow, and a managed layer on an unrelated row.
    private func snapshots(for harness: Harness) -> [HarnessSnapshot] {
        switch harness {
        case .claude:
            let denied = HarnessReading(id: "claude.blockedModels", value: .list(["fable"]))
            let allowed = HarnessReading(id: "claude.allowedModels", value: .list(["opus", "claude-opus-5-5"]))
            return [
                HarnessSnapshot(harness: .claude, readings: memberReadings()),
                HarnessSnapshot(harness: .claude, readings: memberReadings() + [user("claude.model", text("my-model"))]),
                HarnessSnapshot(harness: .claude, readings: memberReadings() + [denied]),
                HarnessSnapshot(harness: .claude, readings: memberReadings() + [allowed]),
                HarnessSnapshot(harness: .claude, readings: memberReadings()
                    + [user("claude.mode", text("bypassPermissions")), user("claude.effort", text("high"), instance: Self.claudeMember)]),
            ]
        case .codex:
            let profiles = [HarnessProfile(id: ":workspace", allowed: true), HarnessProfile(id: ":danger-full-access", allowed: true),
                            HarnessProfile(id: "team", allowed: true)]
            let handSet = [user("codex.approval", text("never")), user("codex.sandbox", text("danger-full-access")),
                           user("codex.profile", text(":danger-full-access"))]
            let narrowing = HarnessRequirements(allowedApprovalPolicies: ["on-request"], allowedSandboxModes: ["read-only"],
                                                allowedWebSearchModes: ["cached"], allowedPermissionProfiles: ["team": true])
            let managed = HarnessReading(id: "codex.approval", value: text("never"), origin: .managed,
                                         layers: [HarnessLayerValue(layer: .managed, value: text("never"))], locked: true)
            return [
                HarnessSnapshot(harness: .codex, readings: memberReadings()),
                HarnessSnapshot(harness: .codex, readings: memberReadings(), models: [sol, astra], profiles: profiles),
                HarnessSnapshot(harness: .codex, readings: memberReadings() + handSet, models: [sol, astra], profiles: profiles),
                HarnessSnapshot(harness: .codex, readings: memberReadings() + [user("codex.model", text("gpt-6.2-astra"))],
                                models: [sol, astra], profiles: profiles, requirements: narrowing),
                HarnessSnapshot(harness: .codex, readings: memberReadings() + [managed], models: [sol, astra], profiles: profiles,
                                requirements: HarnessRequirements(allowedApprovalPolicies: [], allowedWebSearchModes: [])),
            ]
        }
    }

    private func requests(for setting: HarnessSetting, in snapshot: HarnessSnapshot) -> [HarnessWriteRequest] {
        let instance: String? = setting.path.contains(.each)
            ? (setting.harness == .claude ? Self.claudeMember : Self.server) : nil
        return HarnessCatalog.options(for: setting, instance: instance, in: snapshot).map { option in
            guard let value = option.value else {
                return HarnessWriteRequest(harness: setting.harness, id: setting.id, instance: instance, op: "unset", version: "v")
            }
            return HarnessWriteRequest(harness: setting.harness, id: setting.id, instance: instance, op: "set",
                                       value: value, version: "v")
        }
    }

    @Test func everyEditThatPlanReturnsForAnOptionOfAWritableRowIsPermitted() {
        var planned = 0
        var perRow: [String: Int] = [:]
        for setting in HarnessCatalog.all where setting.write != nil {
            for snapshot in snapshots(for: setting.harness) {
                for request in requests(for: setting, in: snapshot) {
                    let result = HarnessWriteGuard.plan(request, fresh: snapshot)
                    guard case .success(let edit) = result else {
                        // A locked row is the one refusal the matrix expects.
                        #expect(refusal(result) == .locked, "\(setting.id) \(request.op) \(String(describing: request.value)): \(result)")
                        continue
                    }
                    planned += 1
                    perRow[setting.id, default: 0] += 1
                    #expect(HarnessWriteGuard.permits(setting.harness, edit), "\(setting.id) \(edit)")
                    #expect(edit.path.first != "sandbox_mode", "\(setting.id)")
                    #expect(edit.path.first != "approval_policy" && edit.path.first != "default_permissions", "\(setting.id)")
                }
            }
        }
        #expect(planned > 200)
        for id in HarnessCatalogWriteTests.writable { #expect(perRow[id, default: 0] > 0, "\(id) was never planned") }
    }

    @Test func everyFixedChoiceOfEveryWritableRowIsPlannedWhenNothingNarrowsIt() {
        for setting in HarnessCatalog.all {
            guard case .fixed(let list)? = setting.write?.options else { continue }
            let snapshot = snapshots(for: setting.harness)[0]
            let planned = requests(for: setting, in: snapshot).compactMap { edit(HarnessWriteGuard.plan($0, fresh: snapshot)) }
            let values: [HarnessValue] = planned.compactMap { edit -> HarnessValue? in
                if case .set(let value) = edit.change { return value }
                return nil
            }
            #expect(values == list.compactMap(\.value), "\(setting.id)")
            #expect(planned.count == list.count + (setting.write?.unsetName == nil ? 0 : 1), "\(setting.id)")
        }
    }

    @Test func everySwitchSideIsPlannedAndRemovesOrWritesAsTheRowSays() {
        for setting in HarnessCatalog.all {
            guard case .onOff(let on, let off)? = setting.write?.options else { continue }
            let snapshot = snapshots(for: setting.harness)[0]
            let changes = requests(for: setting, in: snapshot).compactMap { edit(HarnessWriteGuard.plan($0, fresh: snapshot))?.change }
            func change(_ side: HarnessSide) -> HarnessEdit.Change? {
                switch side {
                case .write(let value): return .set(value)
                case .remove: return .remove
                case .notOffered: return nil
                }
            }
            #expect(changes == [change(on), change(off)].compactMap { $0 }, "\(setting.id)")
        }
    }

    @Test func aManagedLayersLockStopsTheRowAndNothingElse() {
        let managed = HarnessReading(id: "codex.model", value: text("gpt-6.2-sol"), origin: .managed, locked: true)
        let fresh = HarnessSnapshot(harness: .codex, readings: [managed], models: [sol, astra])
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.model", "set", text("gpt-6.2-astra")), fresh: fresh)) == .locked)
        #expect(edit(HarnessWriteGuard.plan(request(.codex, "codex.compactAt", "set", .int(100_000)), fresh: fresh)) != nil)
    }

    // MARK: Sandbox mode is never written, by any row

    @Test func noCatalogRowAtSandboxModeHasAWriteAndPlanRefusesEveryRequestForIt() {
        #expect(HarnessCatalog.all.filter { $0.path.first == .key("sandbox_mode") }.allSatisfy { $0.write == nil })
        let fresh = codex()
        for value in ["read-only", "workspace-write", "danger-full-access"] {
            #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.sandbox", "set", text(value)), fresh: fresh)) == .notWritable, "\(value)")
        }
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.sandbox", "unset"), fresh: fresh)) == .notWritable)
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.sandbox", "set", .bool(true)), fresh: fresh)) == .notWritable)
    }

    @Test func aRowThatWouldWriteSandboxModeIsStillForbidden() {
        let row = extra("codex.sandboxWrite", .codex, key("sandbox_mode"),
                        fixedOptions(["read-only", "workspace-write", "danger-full-access"].map { text($0) }), unset: "Default")
        for value in ["read-only", "workspace-write", "danger-full-access"] {
            #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.sandboxWrite", "set", text(value)), fresh: codex(), catalog: [row])) == .forbidden, "\(value)")
        }
        #expect(refusal(HarnessWriteGuard.plan(request(.codex, "codex.sandboxWrite", "unset"), fresh: codex(), catalog: [row])) == .forbidden)
    }

    // MARK: A row the table gains is refused until the allowlist names it

    @Test func anUnlistedKeyIsRefusedEvenWhenTheCatalogOffersIt() {
        let injected: [HarnessSetting] = [
            extra("claude.otelHeadersHelper", .claude, key("otelHeadersHelper"), fixedOptions([text("x")]), unset: "Default"),
            extra("claude.fileSuggestion", .claude, key("fileSuggestion"), fixedOptions([text("x")]), unset: "Default"),
            extra("codex.instructions", .codex, key("developer_instructions"), fixedOptions([text("x")]), unset: "Default"),
            extra("codex.tools", .codex, key("tools"), fixedOptions([text("x")]), unset: "Default"),
            extra("codex.loginMethod", .codex, key("forced_login_method"), fixedOptions([text("x")]), unset: "Default"),
            extra("codex.serverTool", .codex, [.key("mcp_servers"), .each, .key("tools"), .key("y"), .key("enabled")],
                  fixedOptions([.bool(true)])),
            extra("codex.serverCommand", .codex, [.key("mcp_servers"), .each, .key("command")], fixedOptions([text("x")])),
            extra("codex.bareServers", .codex, [.key("mcp_servers"), .key("enabled")], fixedOptions([.bool(true)])),
        ]
        for setting in injected {
            let fresh = setting.harness == .claude ? claude() : codex()
            let instance: String? = setting.path.contains(.each) ? "x" : nil
            let value: HarnessValue = setting.path.last == .key("enabled") ? .bool(true) : text("x")
            let result = HarnessWriteGuard.plan(request(setting.harness, setting.id, "set", value, instance: instance),
                                                fresh: fresh, catalog: [setting])
            #expect(refusal(result) == .forbidden, "\(setting.id)")
            if setting.write?.unsetName != nil {
                #expect(refusal(HarnessWriteGuard.plan(request(setting.harness, setting.id, "unset"), fresh: fresh, catalog: [setting])) == .forbidden, "\(setting.id)")
            }
        }
    }

    @Test func aRowAtAKeyTheAllowlistHasButWithAForbiddenValueIsRefused() {
        let rows: [(HarnessSetting, HarnessValue)] = [
            (extra("claude.widerEffort", .claude, key("maxEffortLevel"), fixedOptions([text("ultra")])), text("ultra")),
            (extra("claude.widerFast", .claude, key("fastMode"), fixedOptions([.bool(false)])), .bool(false)),
            (extra("claude.widerAttribution", .claude, key("attribution", "commit"), fixedOptions([text("custom")])), text("custom")),
            (extra("claude.widerEnv", .claude, key("env", "CLAUDE_CODE_SUBAGENT_MODEL"), fixedOptions([.bool(true)])), .bool(true)),
            (extra("codex.widerThreads", .codex, key("agents", "max_concurrent_threads_per_session"), fixedOptions([.int(5)])), .int(5)),
            (extra("codex.widerAgents", .codex, key("agents", "enabled"), fixedOptions([.bool(true)])), .bool(true)),
        ]
        for (setting, value) in rows {
            let fresh = setting.harness == .claude ? claude() : codex()
            let result = HarnessWriteGuard.plan(request(setting.harness, setting.id, "set", value), fresh: fresh, catalog: [setting])
            #expect(refusal(result) == .forbidden, "\(setting.id)")
        }
    }

    @Test func noPromptValuesOfferedByAnyRowAreForbidden() {
        let rows: [(HarnessSetting, [HarnessValue])] = [
            (extra("claude.modeWrite", .claude, key("permissions", "defaultMode"),
                   fixedOptions(["bypassPermissions", "dontAsk", "plan", "acceptEdits"].map { text($0) }), unset: "Default"), []),
            (extra("codex.approvalWrite", .codex, key("approval_policy"),
                   fixedOptions(["never", "untrusted", "on-request"].map { text($0) }), unset: "Default"), []),
            (extra("codex.profileWrite", .codex, key("default_permissions"),
                   fixedOptions([text(":danger-full-access"), text(":workspace")]), unset: "Default"), []),
        ]
        for (setting, _) in rows {
            let fresh = setting.harness == .claude ? claude() : codex()
            guard case .fixed(let list)? = setting.write?.options else { continue }
            for option in list {
                let result = HarnessWriteGuard.plan(request(setting.harness, setting.id, "set", option.value), fresh: fresh, catalog: [setting])
                #expect(refusal(result) == .forbidden, "\(setting.id) \(String(describing: option.value))")
            }
            #expect(refusal(HarnessWriteGuard.plan(request(setting.harness, setting.id, "unset"), fresh: fresh, catalog: [setting])) == .forbidden, "\(setting.id)")
        }
    }
}
