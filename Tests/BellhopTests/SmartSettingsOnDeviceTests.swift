import Foundation
import Testing
@testable import Bellhop

// The On-Device provider as settings data: each system-model status's row, dot, root value and
// readiness, the footers, the Test row's reasons, and the stopped-task line of a Custom Command.

private func state(_ provider: SmartProvider, _ status: OnDeviceStatus = .available, problem: SmartProblem? = nil,
                   today: Int = 0) -> SmartSettingsState {
    var value = SmartSettingsState()
    value.provider = provider
    value.onDeviceStatus = status
    value.problem = problem
    value.requestsToday = today
    return value
}

private func onDeviceRow(_ s: SmartSettingsState) -> SmartProviderRow? {
    SmartCopy.providerRows(s).first { $0.provider == .onDevice }
}

private struct StatusCase: CustomTestStringConvertible, Sendable {
    let status: OnDeviceStatus
    /// The row's detail line; it is also the root value when this provider is the chosen one and cannot run.
    let detail: String
    let ready: Bool
    /// An unsupported status: the row is dimmed and skipped unless it is already the chosen one.
    let unsupported: Bool
    var testDescription: String { "\(status)" }
}

private let statusCases = [
    StatusCase(status: .available, detail: "Apple Intelligence · titles only · stays on this Mac", ready: true, unsupported: false),
    StatusCase(status: .appleIntelligenceOff, detail: "Apple Intelligence is off", ready: false, unsupported: false),
    StatusCase(status: .notReady, detail: "Model not ready", ready: false, unsupported: false),
    StatusCase(status: .notEligible, detail: "This Mac is not eligible", ready: false, unsupported: true),
    StatusCase(status: .needsMacOS26, detail: "Needs macOS 26", ready: false, unsupported: true),
    StatusCase(status: .notInBuild, detail: "Not available in this build", ready: false, unsupported: true),
]

struct SmartSettingsOnDeviceTests {
    @Test func theTableCoversEveryStatus() {
        #expect(Set(statusCases.map(\.status)) == Set(OnDeviceStatus.allCases))
    }

    @Test(arguments: statusCases)
    private func theChosenRowShowsItsStatusWithAnAmberDotWhenItCannotRun(_ item: StatusCase) {
        let chosen = state(.onDevice, item.status)
        let row = onDeviceRow(chosen)
        #expect(row?.title == "On-Device")
        #expect(row?.selected == true)
        #expect(row?.button == nil)
        #expect(row?.detail == SmartLine(item.detail, item.ready ? .neutral : .warning))
        #expect(row?.dimmed == false, "the chosen row is always reachable, so it can be left")
        #expect(chosen.isReady == item.ready)
        #expect(chosen.canSelect(.onDevice))
    }

    @Test(arguments: statusCases)
    private func theRootValueIsTheNameOrTheReasonItCannotRun(_ item: StatusCase) {
        let root = SmartCopy.rootValue(state(.onDevice, item.status))
        #expect(root == (item.ready ? SmartLine("On-Device") : SmartLine(item.detail, .warning)))
        // Another provider's root never mentions the system model.
        #expect(SmartCopy.rootValue(state(.off, item.status)) == SmartLine("Off"))
        #expect(SmartCopy.rootValue(state(.command, item.status)) == SmartLine("Needs a command", .warning))
    }

    @Test(arguments: statusCases)
    private func anUnchosenRowIsPlainAndOnlyAnUnsupportedOneIsDimmed(_ item: StatusCase) {
        let other = state(.off, item.status)
        let row = onDeviceRow(other)
        #expect(row?.selected == false)
        #expect(row?.detail == SmartLine(item.detail, .neutral), "no dot until it is the one in use")
        #expect(row?.dimmed == item.unsupported)
        #expect(other.canSelect(.onDevice) == !item.unsupported)
        #expect(!other.isReady)
    }

    @Test func aPausedProviderKeepsItsRowAndTheRootSaysNotResponding() {
        let paused = state(.onDevice, .available, problem: .notResponding)
        #expect(onDeviceRow(paused)?.detail == SmartLine("Apple Intelligence · titles only · stays on this Mac"))
        #expect(onDeviceRow(paused)?.dimmed == false)
        #expect(SmartCopy.rootValue(paused) == SmartLine("Not responding", .error))
        #expect(paused.isReady, "the pause belongs to the service; the model itself is fine")
    }

    @Test func theDailyLimitShowsOnTheRootAndAStatusThatBlocksOutranksIt() {
        #expect(SmartCopy.rootValue(state(.onDevice, .available, today: 500)) == SmartLine("Daily limit reached", .error))
        #expect(SmartCopy.rootValue(state(.onDevice, .notReady, problem: .notResponding)) == SmartLine("Model not ready", .warning))
    }

    @Test func theModelRowNamesTheOneSystemModelAndHasNothingToPick() {
        let row = SmartCopy.modelRow(state(.onDevice))
        #expect(row == SmartModelFieldRow(label: "Model", kind: .fixed(value: "Apple on-device model"), dimmed: false, problem: nil))
        #expect(SmartCopy.modelRow(state(.off)).kind == .picker(value: "Haiku 5.5"), "the other providers are unchanged")
    }

    @Test(arguments: statusCases)
    private func theTestRowIsEnabledOnlyWhileTheModelCanAnswer(_ item: StatusCase) {
        #expect(SmartCopy.sendTestRow(state(.onDevice, item.status)).enabled == item.ready)
        var tested = state(.onDevice, item.status)
        tested.test = .passed(title: "Speed up hover", seconds: 0.7)
        #expect(SmartCopy.sendTestRow(tested).value == SmartLine("\"Speed up hover\" · 0.7 s"))
    }

    @Test func eachProviderHasItsOwnFooterAndOffKeepsTheGeneralOne() {
        #expect(SmartCopy.providerFooter(state(.off)) == SmartCopy.providerFooter)
        #expect(SmartCopy.providerFooter(state(.claudeAPI)) == "Sent to api.anthropic.com with your key.")
        #expect(SmartCopy.providerFooter(state(.command)) == "Given to the program you chose, on this Mac.")
        #expect(SmartCopy.providerFooter(state(.onDevice))
                == "Names sessions only, on this Mac, with Apple's model: no key and no network. The model changes with macOS updates.")
        #expect(Set(SmartProvider.allCases.map { SmartCopy.providerFooter(state($0)) }).count == SmartProvider.allCases.count)
    }

    @Test func everyOnDeviceStringSaysTitlesOnlyAndNothingLeavesTheMac() {
        #expect(SmartCopy.onDeviceReady.contains("titles only"))
        #expect(SmartCopy.onDeviceFooter.contains("Names sessions only"))
        #expect(SmartCopy.onDeviceFooter.contains("no key") && SmartCopy.onDeviceFooter.contains("no network"))
        #expect(SmartCopy.sentFooter.contains("On-Device: runs on this Mac and sends nothing."))
        // It offers no turn line, so no On-Device string promises one.
        let strings = [SmartCopy.onDeviceReady, SmartCopy.onDeviceFooter] + statusCases.map(\.detail)
        #expect(!strings.contains { $0.localizedCaseInsensitiveContains("turn") || $0.localizedCaseInsensitiveContains("summar") })
    }

    @Test func theTestRowSaysWhyAReplyWasRefusedInWordsOfItsOwn() {
        let reasons = [SmartReplyProblem.empty, .overLimit, .notATitle].map(SmartCopy.reason(for:))
        #expect(reasons == ["Reply was empty", "Answer over 60 characters or 8 words", "Answer wasn't a title"])
        #expect(!reasons.contains(SmartCopy.reason(for: .tooMuchOutput, timeout: 10)), "stdout over the cap is another reason")
        #expect(Set(reasons).count == 3)
        #expect(reasons.allSatisfy { $0.count <= 40 })
    }

    @Test func aCommandThatLostATaskSaysWhichOneStillWorks() {
        func line(_ refused: SmartTask?) -> SmartLine? {
            var value = state(.command)
            value.commandStatus = .chosen(fileName: "ollama-classifier")
            value.refusedTask = refused
            return SmartCopy.providerRows(value).first { $0.provider == .command }?.detail
        }
        #expect(line(nil) == SmartLine("ollama-classifier"))
        #expect(line(.turnSummary) == SmartLine("ollama-classifier · titles only"))
        #expect(line(.title) == SmartLine("ollama-classifier · turn lines only"))
        var refused = state(.command)
        refused.commandStatus = .chosen(fileName: "ollama-classifier")
        refused.refusedTask = .turnSummary
        #expect(SmartCopy.rootValue(refused) == SmartLine("Custom"), "a stopped task is not a problem: no dot")
    }

    @Test func theChoiceIsStoredAndAnUnknownOneStaysOff() {
        let suite = "bellhop-smart-on-device-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = SmartPrefs(defaults: defaults)
        prefs.provider = .onDevice
        #expect(SmartPrefs(defaults: defaults).provider == .onDevice)
        defaults.set("onDevices", forKey: SmartPrefs.providerKey)
        #expect(prefs.provider == .off)
    }
}
