import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

/// The harness mark and the colour rules of the quiet style.
@Suite struct MarkTests {
    init() { _ = TestEnv.support }

    @Test func gradientStateTintsDistinguishRoutineStatesAndKeepSemanticMarks() throws {
        let iris = AppearancePreferences(palette: .iris)
        let turn = try #require(Theme.sessionStateTint(.yourTurn, preferences: iris))
        let working = try #require(Theme.sessionStateTint(.working, preferences: iris))
        let ready = try #require(Theme.sessionStateTint(.idle, preferences: iris))
        #expect(Set([turn.label, working.label, ready.label]).count == 3)
        #expect(ColorMath.rgb(working.label).r < ColorMath.rgb(working.label).b)
        #expect(ColorMath.luminance(ColorMath.rgb(ready.label)) < ColorMath.luminance(ColorMath.rgb(turn.label)))
        #expect(Theme.sessionStateTint(.attention, preferences: iris)?.dot == Theme.needsYouHex)
        #expect(Theme.sessionStateTint(.error, preferences: iris)?.dot == Theme.errorHex)
        #expect(Theme.sessionStateTint(.working, preferences: .classic) == nil)
        #expect(Theme.sessionStateTint(.working, preferences: AppearancePreferences(palette: .focus)) == nil)
    }

    @Test func shortStatusLabelsPassContrastOverTheirBackingEvenForExtremeCustomColors() throws {
        let custom = ["000000", "FFFFFF", "FF0000", "0000FF"].map { hex in
            AppearancePreferences(palette: .custom, customStops: .init(base: hex, light: hex, shadow: hex)!)
        }
        let palettes = AppearancePreferences.Palette.allCases.map { AppearancePreferences(palette: $0) }
        let backdrop = ColorMath.luminance(ColorMath.rgb(Theme.sessionStateBackingHex))
        for appearance in palettes + custom where appearance.gradientStops != nil {
            for phase in Phase.allCases {
                let tint = try #require(Theme.sessionStateTint(phase, preferences: appearance))
                #expect((ColorMath.luminance(ColorMath.rgb(tint.label)) + 0.05) / (backdrop + 0.05) >= 4.5)
                #expect((ColorMath.luminance(ColorMath.rgb(tint.dot)) + 0.05) / 0.05 >= 3)
            }
        }
    }

    // MARK: Agent icon lookup

    /// Stubs `AgentIcon.Lookup` and records what was asked, in order.
    private final class Stub {
        var asked: [String] = []
        var apps: Set<String>
        var extensions: Set<String>

        init(apps: Set<String> = [], extensions: Set<String> = []) {
            self.apps = apps
            self.extensions = extensions
        }

        var lookup: AgentIcon.Lookup {
            AgentIcon.Lookup(
                app: { [self] in asked.append("app:\($0)"); return apps.contains($0) ? NSImage(size: NSSize(width: 4, height: 4)) : nil },
                extensionIcon: { [self] in asked.append("ext:\($0)"); return extensions.contains($0) ? NSImage(size: NSSize(width: 4, height: 4)) : nil }
            )
        }
    }

    @Test func theLookupOrderIsTheAppsThenTheExtensionAndNeverTheHost() {
        #expect(AgentIcon.order(agent: "claude") == [.app("com.anthropic.claudefordesktop"), .extensionIcon("anthropic.claude-code-")])
        #expect(AgentIcon.order(agent: "codex")
                == [.app("com.openai.codex"), .app("com.openai.chat"), .extensionIcon("openai.chatgpt-")])
        #expect(AgentIcon.order(agent: "agy") == [.app("com.google.antigravity")])
        #expect(AgentIcon.order(agent: "other").isEmpty)
        #expect(AgentIcon.order(agent: "").isEmpty)
    }

    @Test func claudeTriesItsDesktopAppFirstAndStopsAtTheFirstHit() throws {
        let stub = Stub(apps: ["com.anthropic.claudefordesktop", "com.apple.Terminal"], extensions: ["anthropic.claude-code-"])
        let found = try #require(AgentIcon.resolve(agent: "claude", lookup: stub.lookup))
        #expect(!found.fullBleed)
        #expect(stub.asked == ["app:com.anthropic.claudefordesktop"])
    }

    @Test func claudeFallsToTheExtensionAndNotToTheHost() throws {
        let ext = Stub(extensions: ["anthropic.claude-code-"])
        let viaExt = try #require(AgentIcon.resolve(agent: "claude", lookup: ext.lookup))
        #expect(viaExt.fullBleed)  // extension icons are full-bleed squares
        #expect(ext.asked == ["app:com.anthropic.claudefordesktop", "ext:anthropic.claude-code-"])

        // A Terminal icon on a Claude row would mislabel the harness, so an installed host is not used.
        let host = Stub(apps: ["com.apple.Terminal"])
        #expect(AgentIcon.resolve(agent: "claude", lookup: host.lookup) == nil)
        #expect(host.asked == ["app:com.anthropic.claudefordesktop", "ext:anthropic.claude-code-"])
        #expect(!host.asked.contains("app:com.apple.Terminal"))
    }

    @Test func codexTriesBothOpenAIAppsBeforeItsExtension() throws {
        let chat = Stub(apps: ["com.openai.chat"])
        _ = try #require(AgentIcon.resolve(agent: "codex", lookup: chat.lookup))
        #expect(chat.asked == ["app:com.openai.codex", "app:com.openai.chat"])

        let none = Stub()
        #expect(AgentIcon.resolve(agent: "codex", lookup: none.lookup) == nil)
        #expect(none.asked == ["app:com.openai.codex", "app:com.openai.chat", "ext:openai.chatgpt-"])
    }

    @Test func anUnknownAgentAsksForNothingAndNothingFoundMeansTheFallbackGlyph() {
        let all = Stub(apps: ["com.apple.Terminal", "com.anthropic.claudefordesktop"])
        #expect(AgentIcon.resolve(agent: "other", lookup: all.lookup) == nil)
        #expect(all.asked.isEmpty)
        let none = Stub()
        #expect(AgentIcon.resolve(agent: "claude", lookup: none.lookup) == nil)
        #expect(AgentIcon.fallbackSymbol(agent: "claude") == "asterisk")
        #expect(AgentIcon.fallbackSymbol(agent: "codex") == "chevron.left.forwardslash.chevron.right")
        #expect(AgentIcon.fallbackSymbol(agent: "anything") == "terminal")
    }

    @Test func disabledIconsNeverResolveSoSnapshotsStayFree() {
        let icons = AgentIcons()
        icons.enabled = false
        #expect(icons.found(agent: "claude") == nil)
        icons.resolveNow(agent: "none")  // an agent nobody knows resolves to "nothing", not a crash
        icons.enabled = true
        #expect(icons.found(agent: "none") == nil)
    }

    @Test func anExtensionIconComesFromItsPackageJSON() throws {
        let home = TestEnv.temporaryDirectory.appendingPathComponent("icons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let ext = home.appendingPathComponent(".vscode/extensions/anthropic.claude-code-1.0.0")
        try FileManager.default.createDirectory(at: ext.appendingPathComponent("res"), withIntermediateDirectories: true)
        try Data(#"{"icon": "res/icon.png"}"#.utf8).write(to: ext.appendingPathComponent("package.json"))
        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try #require(png.representation(using: .png, properties: [:])).write(to: ext.appendingPathComponent("res/icon.png"))

        #expect(AgentIcon.extensionIcon(prefix: "anthropic.claude-code-", home: home.path) != nil)
        #expect(AgentIcon.extensionIcon(prefix: "openai.chatgpt-", home: home.path) == nil)
        #expect(AgentIcon.extensionIcon(prefix: "anthropic.claude-code-", home: home.appendingPathComponent("nowhere").path) == nil)
    }

    // MARK: Tokens

    @Test func theFiveStateColoursAreTheTablesAndAllDistinct() {
        #expect(Phase.attention.tintHex == "FF9F0A")
        #expect(Phase.yourTurn.tintHex == "3CE480")
        #expect(Phase.working.tintHex == "0A84FF")
        #expect(Phase.error.tintHex == "FF453A")
        #expect(Phase.idle.tintHex == "8E8E93")
        #expect(Set(Phase.allCases.map(\.tintHex)).count == 5)
    }

    private func contrastOnBlack(_ alpha: Double) -> Double {
        (ColorMath.luminance((alpha, alpha, alpha)) + 0.05) / 0.05
    }

    @Test func eachTextLevelIsLegibleOnBlack() {
        #expect(contrastOnBlack(Theme.text1.normal) >= 7)
        #expect(contrastOnBlack(Theme.text2.normal) >= 7)
        #expect(contrastOnBlack(Theme.text3.normal) >= 4.5)
        // Increase Contrast lifts every level and brings tertiary to 7:1.
        for level in [Theme.text1, Theme.text2, Theme.text3, Theme.text4] {
            #expect(level.increased > level.normal)
        }
        #expect(contrastOnBlack(Theme.text3.increased) >= 7)
        #expect(Theme.text1.normal > Theme.text2.normal && Theme.text2.normal > Theme.text3.normal
                && Theme.text3.normal > Theme.text4.normal)
    }

    @Test func aTextLevelPicksItsValueByContrast() {
        #expect(Theme.text2.alpha(increased: false) == 0.60)
        #expect(Theme.text2.alpha(increased: true) == 0.75)
        #expect(Theme.text4.hexOnBlack(increased: false) == "474747")
        #expect(Theme.text4.hexOnBlack(increased: true) == "757575")
    }

    @Test func activeGradientsKeepTitlesSecondaryTextAndMetadataDistinct() {
        let levels = [Theme.text1, Theme.text2, Theme.text3, Theme.text4]
        var environment = EnvironmentValues()
        func opacities() -> [Float] {
            levels.map { $0.resolve(in: environment).resolve(in: environment).opacity }
        }

        #expect(opacities() == levels.map { Float($0.normal) })
        environment.islandGradientActive = true
        let gradient = opacities()
        #expect(gradient[0] - gradient[1] >= 0.07)
        #expect(gradient[1] - gradient[2] >= 0.06)
        #expect(gradient[2] > Float(Theme.text3.normal))
        #expect(gradient[3] == Float(Theme.text4.normal))

        environment.bellhopSnapshotContrast = true
        #expect(opacities() == levels.map { Float($0.increased) })
    }

    @Test func systemGreenWouldNotSeparateFromRed() {
        // The reason the green is moved: Apple's own green sits too near the red once colour is lost.
        let dE = ColorMath.deltaE(ColorMath.deuteranopia(ColorMath.rgb("30D158")), ColorMath.deuteranopia(ColorMath.rgb("FF453A")))
        #expect(dE < 25, "systemGreen vs red under deuteranopia: \(dE)")
        #expect(Self.deuteranopiaDeltaE(.yourTurn, .error) >= 25)
    }

    @Test func colourMathMatchesKnownValues() {
        #expect(ColorMath.luminance((1, 1, 1)) == 1)
        #expect(ColorMath.luminance((0, 0, 0)) == 0)
        #expect(abs(ColorMath.luminance(ColorMath.rgb("808080")) - 0.2159) < 0.001)
        #expect(ColorMath.deltaE((0, 0, 0), (0, 0, 0)) == 0)
        #expect(abs(ColorMath.deltaE((1, 1, 1), (0, 0, 0)) - 100) < 0.5)
        // Deuteranopia leaves greys alone.
        let grey = ColorMath.deuteranopia((0.5, 0.5, 0.5))
        #expect(abs(grey.r - 0.5) < 0.01 && abs(grey.g - 0.5) < 0.01 && abs(grey.b - 0.5) < 0.01)
    }

    // MARK: Colour blindness

    /// Every pair of state tints, as the 5 pt wing dots draw them over black.
    private static let tintPairs: [(Phase, Phase)] = {
        let all = Phase.allCases
        return all.indices.flatMap { i in all.indices.filter { $0 > i }.map { (all[i], all[$0]) } }
    }()

    static func deuteranopiaDeltaE(_ a: Phase, _ b: Phase) -> Double {
        ColorMath.deltaE(ColorMath.deuteranopia(ColorMath.rgb(a.tintHex)), ColorMath.deuteranopia(ColorMath.rgb(b.tintHex)))
    }

    @Test func everyPairOfTintsStaysApartUnderDeuteranopia() {
        #expect(Self.tintPairs.count == 10)
        for (a, b) in Self.tintPairs {
            let normal = ColorMath.deltaE(ColorMath.rgb(a.tintHex), ColorMath.rgb(b.tintHex))
            let deut = Self.deuteranopiaDeltaE(a, b)
            #expect(deut >= 25, "\(a) vs \(b): ΔE \(deut) under deuteranopia (\(normal) normally)")
        }
    }

    @Test func theTintsAreWellApartForNormalVision() {
        for (a, b) in Self.tintPairs {
            #expect(ColorMath.deltaE(ColorMath.rgb(a.tintHex), ColorMath.rgb(b.tintHex)) >= 30, "\(a) vs \(b)")
        }
    }

    @Test func tintsReadOnBlack() {
        for phase in Phase.allCases {
            let l = ColorMath.luminance(ColorMath.rgb(phase.tintHex))
            #expect((l + 0.05) / 0.05 >= 4.5, "\(phase) tint contrast on black")
        }
    }
}
