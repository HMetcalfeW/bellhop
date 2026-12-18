import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The On-Device row on the Smart Titles page: what the keyboard and the pointer reach, and the
// pages as drawn for every system-model status. The service is a recorder; no model is called.

private final class Calls {
    var list: [String] = []
}

private let notch = CGSize(width: 200, height: 37)

private func state(_ provider: SmartProvider, _ status: OnDeviceStatus = .available, key: Bool = false) -> SmartSettingsState {
    var s = SmartSettingsState()
    s.provider = provider
    s.onDeviceStatus = status
    if key { s.keyStatus = .stored(hint: "4Fq9") }
    return s
}

@MainActor private func model(_ state: SmartSettingsState, _ calls: Calls = Calls()) -> SettingsModel {
    let smart = SmartSettingsModel(state: state)
    smart.controls = SmartControls(select: { calls.list.append("select \($0.rawValue)") },
                                   sendTest: { calls.list.append("sendTest") })
    return SettingsModel.demo(route: .smart, smart: smart)
}

private let unsupported: [OnDeviceStatus] = [.notEligible, .needsMacOS26, .notInBuild]
private let waiting: [OnDeviceStatus] = [.appleIntelligenceOff, .notReady]
private let providers: [SmartAction] = [.select(.off), .select(.claudeAPI), .select(.command)]

@MainActor @Suite struct SmartSettingsOnDeviceViewTests {
    init() { _ = TestEnv.support }

    @Test(arguments: unsupported)
    func anUnsupportedRowIsSkippedByTheArrowKeysAndTheClick(_ status: OnDeviceStatus) {
        let calls = Calls()
        let m = model(state(.off, status), calls)
        #expect(!m.keyRows.contains(.smart(.select(.onDevice))))
        #expect(m.keyRows == providers.map { .smart($0) } + [.smart(.openSent)])
        m.perform(.smart(.select(.onDevice)))
        #expect(calls.list.isEmpty, "a click on a dimmed row does nothing")
        m.perform(.smart(.select(.command)))
        #expect(calls.list == ["select command"], "the others are untouched")
    }

    @Test(arguments: unsupported)
    func anUnsupportedRowThatIsAlreadyChosenStaysReachable(_ status: OnDeviceStatus) {
        let calls = Calls()
        let m = model(state(.onDevice, status), calls)
        #expect(m.keyRows == [.smart(.select(.off)), .smart(.select(.claudeAPI)), .smart(.select(.onDevice)),
                              .smart(.select(.command)), .smart(.openSent)])
        m.perform(.smart(.select(.off)))
        #expect(calls.list == ["select off"], "settings carried from another Mac can be left")
    }

    @Test(arguments: waiting)
    func aRowThatIsOnlyWaitingCanBeChosenAndIsInTheKeyOrder(_ status: OnDeviceStatus) {
        let calls = Calls()
        let m = model(state(.off, status), calls)
        #expect(m.keyRows.contains(.smart(.select(.onDevice))))
        m.perform(.smart(.select(.onDevice)))
        #expect(calls.list == ["select onDevice"])
    }

    @Test func theRowsComeInTheOrderOffClaudeOnDeviceCommand() {
        let m = model(state(.off))
        #expect(Array(m.keyRows.prefix(4)) == [.smart(.select(.off)), .smart(.select(.claudeAPI)),
                                              .smart(.select(.onDevice)), .smart(.select(.command))])
    }

    @Test func theTestRowIsReachableOnlyWhileTheModelCanAnswerAndThereIsNoModelPage() {
        let calls = Calls()
        let ready = model(state(.onDevice), calls)
        #expect(ready.keyRows.contains(.smart(.sendTest)) && !ready.keyRows.contains(.smart(.openModel)))
        ready.perform(.smart(.sendTest))
        #expect(calls.list == ["sendTest"])
        ready.perform(.smart(.openModel))
        #expect(ready.route == .smart, "the one system model has no page to pick from")
        for status in waiting + unsupported {
            let blocked = model(state(.onDevice, status), calls)
            #expect(!blocked.keyRows.contains(.smart(.sendTest)), "\(status)")
            blocked.perform(.smart(.sendTest))
        }
        #expect(calls.list == ["sendTest"], "no test while the model cannot answer")
    }

    @Test func theRootRowCarriesTheStatusAndItsDot() {
        func row(_ line: SmartLine) -> RootRow { SystemRows.rootRows(.healthy, smart: line)[4] }
        let notReady = row(SmartCopy.rootValue(state(.onDevice, .notReady)))
        #expect(notReady.value == "Model not ready" && notReady.dot == .amber)
        var paused = state(.onDevice)
        paused.problem = .notResponding
        let stopped = row(SmartCopy.rootValue(paused))
        #expect(stopped.value == "Not responding" && stopped.dot == .red)
        let fine = row(SmartCopy.rootValue(state(.onDevice)))
        #expect(fine.value == "On-Device" && fine.dot == nil)
    }
}

// MARK: - Drawing

@MainActor private func render(_ model: SettingsModel) throws -> Shot {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    let view = SettingsIslandFrame(model: model, ui: ui)
        .environment(\.bellhopSnapshot, true)
        .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage), scale: 1)
}

@MainActor @Suite struct SmartSettingsOnDeviceDrawingTests {
    init() { _ = TestEnv.support }

    private func hue(_ shot: SmartSettingsDemoState) async throws -> [CGPoint] {
        let px = try render(shot.makeModel())
        return await px.scan { s in
            s.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(s.width), height: CGFloat(s.height)), over: 24)
        }
    }

    @Test(arguments: [SmartSettingsDemoState.onDevice, .onDeviceTested, .onDeviceIneligible, .onDeviceOldMacOS,
                      .onDeviceNotInBuild, .onDeviceNotResponding, .commandTitlesOnly])
    func aPageThatHasNothingToTellYouHasNoHueAtAll(_ shot: SmartSettingsDemoState) async throws {
        let found = try await hue(shot)
        #expect(found.isEmpty, "\(shot): \(found.prefix(3))")
    }

    @Test(arguments: [SmartSettingsDemoState.onDeviceAIOff, .onDeviceNotReady, .onDeviceIneligibleSelected, .onDeviceTooLong])
    func aPageThatNeedsYouHasOnlyItsDotAsHue(_ shot: SmartSettingsDemoState) async throws {
        let found = try await hue(shot)
        let xs = found.map(\.x), ys = found.map(\.y)
        #expect(!found.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "\(shot): one dot")
    }

    @Test(arguments: [SmartSettingsDemoState.rootOnDeviceNotReady, .rootOnDeviceNotResponding])
    func theRootRowGainsOneDotBesideItsValue(_ shot: SmartSettingsDemoState) async throws {
        let ear = Metrics.ear(.expanded)
        let tiles = [16, 56, 112, 152, 192].map { CGRect(x: ear + 20, y: notch.height + CGFloat($0), width: 24, height: 24) }
        let px = try render(shot.makeModel())
        let extra = await px.scan { s in
            s.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(s.width), height: CGFloat(s.height)), over: 24)
                .filter { p in !tiles.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        }
        let xs = extra.map(\.x), ys = extra.map(\.y)
        #expect(!extra.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "\(shot): one dot")
        #expect(abs(ys.min()! - (notch.height + 204)) < 6, "on the Smart Titles row")
    }
}
