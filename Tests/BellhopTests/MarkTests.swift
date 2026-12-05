import AppKit
import Foundation
import Testing
@testable import Bellhop

/// The identity mark (task emoji, agent icon) and the colour rules of design C.
@Suite struct MarkTests {
    init() { _ = TestEnv.support }

    // MARK: Task emoji

    @Test func theRuleTableKeepsTheDesignOrder() {
        #expect(TaskEmoji.rules.map(\.emoji)
                == ["🔒", "🧪", "⚡", "🔧", "🚀", "♻️", "🎨", "📝", "🗄️", "🔌", "🧰", "🔍", "🔀", "🧠", "📱"])
    }

    @Test func theFirstMatchingRowWins() {
        let cases: [(String, String)] = [
            ("fix the flaky test", "🧪"),         // test before fix
            ("rename the hook installer", "♻️"),  // rename before hook
            ("why is the build slow", "⚡"),       // slow before build and why
            ("stuck open after the menu", "🔧"),
            ("secure the login token", "🔒"),     // security before everything
            ("deploy the api server", "🚀"),      // deploy before api
            ("landing page hero animation", "🎨"),
            ("bump the toolchain", "🧰"),
            ("merge the branch", "🔀"),
            ("tighten the layout on mobile", "🎨"),  // layout (ui) before mobile
            ("pricing table on mobile", "📱"),
        ]
        for (text, emoji) in cases { #expect(TaskEmoji.match(text) == emoji, "\(text)") }
    }

    @Test func keywordsMatchOnlyAtTheStartOfAWord() {
        #expect(TaskEmoji.match("build the thing") == "🧰")        // "ui" inside "build" is not a match
        #expect(TaskEmoji.match("ui polish") == "🎨")
        #expect(TaskEmoji.match("the UI looks off") == "🎨")       // case-insensitive
        #expect(TaskEmoji.match("run the tests") == "🧪")          // "test" prefixes "tests"
        #expect(TaskEmoji.match("attestation") == nil)            // but "test" inside a word does not match
        #expect(TaskEmoji.match("quick") == nil)
        #expect(TaskEmoji.match("(fix) it") == "🔧")               // punctuation counts as a boundary
        #expect(TaskEmoji.match("2fast") == nil)                  // a digit is part of a word
        #expect(TaskEmoji.matchesWordStart(" a test", "test"))
        #expect(!TaskEmoji.matchesWordStart(" latest", "test"))
        #expect(TaskEmoji.matchesWordStart(" latest test", "test"))  // a later word start still counts
    }

    @Test func noMatchFallsBackToAStableHashOfTheId() {
        #expect(TaskEmoji.stableHash("session-1") == 898_042)
        #expect(TaskEmoji.stableHash("abc") == 544_136)
        #expect(TaskEmoji.stableHash("") == 580_144)
        #expect(TaskEmoji.fallbackEmoji("session-1") == TaskEmoji.fallback[2])
        #expect(TaskEmoji.fallbackEmoji("abc") == TaskEmoji.fallback[0])
        #expect(TaskEmoji.pick(title: nil, prompt: nil, id: "session-1") == TaskEmoji.fallback[2])
        #expect(TaskEmoji.pick(title: "hello", prompt: "world", id: "session-1") == TaskEmoji.fallback[2])
        for _ in 0..<3 { #expect(TaskEmoji.fallbackEmoji("0a1b2c3d") == TaskEmoji.fallback[5]) }
        #expect(Set((0..<200).map { TaskEmoji.fallbackEmoji("id\($0)") }).count > 4)  // it spreads
        #expect(TaskEmoji.fallback.count == 8)
    }

    @Test func aMatchBeatsTheFallbackWhateverTheId() {
        #expect(TaskEmoji.pick(title: "Fix flaky test", prompt: nil, id: "session-1") == "🧪")
        #expect(TaskEmoji.pick(title: nil, prompt: "deploy it", id: "abc") == "🚀")
        #expect(TaskEmoji.pick(title: "nothing", prompt: "ship it", id: "abc") == "🚀")  // title plus prompt
    }

    @Test func theFirstRealPickIsPinnedForTheSession() {
        let pins = EmojiPins()
        #expect(pins.emoji(title: "Fix flaky test", prompt: nil, id: "s1") == "🧪")
        // The title is refined to something that would pick another emoji; the pin holds.
        #expect(pins.emoji(title: "Refactor the parser", prompt: nil, id: "s1") == "🧪")
        #expect(pins.emoji(title: nil, prompt: nil, id: "s1") == "🧪")
        // Another session is its own pin.
        #expect(pins.emoji(title: "Refactor the parser", prompt: nil, id: "s2") == "♻️")
    }

    @Test func aFallbackIsNotPinned() {
        let pins = EmojiPins()
        #expect(pins.emoji(title: nil, prompt: nil, id: "s1") == TaskEmoji.fallbackEmoji("s1"))
        #expect(pins.emoji(title: "Deploy it", prompt: nil, id: "s1") == "🚀")  // the title arrived later
        #expect(pins.emoji(title: "Fix it", prompt: nil, id: "s1") == "🚀")
    }

    @Test func aSessionMatchesItsTitlesAndFirstPrompt() {
        var s = AgentSession(id: "emoji-test-1", at: at(0))
        #expect(s.emoji == TaskEmoji.fallbackEmoji("emoji-test-1"))
        s.foundTitle = "Investigate p99 latency"
        #expect(s.emoji == "⚡")
        var t = AgentSession(id: "emoji-test-2", at: at(0))
        t.firstPrompt = "please rename the flags"
        #expect(t.emoji == "♻️")
    }

    @Test func aHistoryEntryNeverPins() {
        let e = HistoryEntry(id: "h1", cwd: "/tmp", title: "Why is it stuck", lastActive: at(0))
        #expect(e.emoji == "🔧")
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

    @Test func theLookupOrderIsAppThenExtensionThenHost() {
        #expect(AgentIcon.order(agent: "claude", host: "com.apple.Terminal")
                == [.app("com.anthropic.claudefordesktop"), .extensionIcon("anthropic.claude-code-"), .app("com.apple.Terminal")])
        #expect(AgentIcon.order(agent: "codex", host: "com.microsoft.VSCode")
                == [.app("com.openai.codex"), .app("com.openai.chat"), .extensionIcon("openai.chatgpt-"), .app("com.microsoft.VSCode")])
        #expect(AgentIcon.order(agent: "claude", host: nil).count == 2)
        #expect(AgentIcon.order(agent: "other", host: "h") == [.app("h")])
        #expect(AgentIcon.order(agent: "other", host: nil).isEmpty)
        #expect(AgentIcon.order(agent: "claude", host: "").count == 2)
    }

    @Test func claudeTriesItsDesktopAppFirstAndStopsAtTheFirstHit() throws {
        let stub = Stub(apps: ["com.anthropic.claudefordesktop", "com.apple.Terminal"], extensions: ["anthropic.claude-code-"])
        let found = try #require(AgentIcon.resolve(agent: "claude", host: "com.apple.Terminal", lookup: stub.lookup))
        #expect(!found.fullBleed)
        #expect(stub.asked == ["app:com.anthropic.claudefordesktop"])
    }

    @Test func claudeFallsToTheExtensionThenTheHost() throws {
        let ext = Stub(extensions: ["anthropic.claude-code-"])
        let viaExt = try #require(AgentIcon.resolve(agent: "claude", host: "com.apple.Terminal", lookup: ext.lookup))
        #expect(viaExt.fullBleed)  // extension icons are full-bleed squares
        #expect(ext.asked == ["app:com.anthropic.claudefordesktop", "ext:anthropic.claude-code-"])

        let host = Stub(apps: ["com.apple.Terminal"])
        let viaHost = try #require(AgentIcon.resolve(agent: "claude", host: "com.apple.Terminal", lookup: host.lookup))
        #expect(!viaHost.fullBleed)
        #expect(host.asked == ["app:com.anthropic.claudefordesktop", "ext:anthropic.claude-code-", "app:com.apple.Terminal"])
    }

    @Test func codexTriesBothOpenAIAppsBeforeItsExtension() throws {
        let chat = Stub(apps: ["com.openai.chat"])
        _ = try #require(AgentIcon.resolve(agent: "codex", host: "h", lookup: chat.lookup))
        #expect(chat.asked == ["app:com.openai.codex", "app:com.openai.chat"])

        let none = Stub()
        #expect(AgentIcon.resolve(agent: "codex", host: "h", lookup: none.lookup) == nil)
        #expect(none.asked == ["app:com.openai.codex", "app:com.openai.chat", "ext:openai.chatgpt-", "app:h"])
    }

    @Test func nothingFoundMeansTheFallbackGlyph() {
        let none = Stub()
        #expect(AgentIcon.resolve(agent: "claude", host: nil, lookup: none.lookup) == nil)
        #expect(AgentIcon.fallbackSymbol(agent: "claude") == "sparkle")
        #expect(AgentIcon.fallbackSymbol(agent: "codex") == "chevron.left.forwardslash.chevron.right")
        #expect(AgentIcon.fallbackSymbol(agent: "anything") == "sparkle")
    }

    @Test func theHostIsTheBundleIdOrTheTermProgram() {
        #expect(AgentIcon.host(env: ["__CFBundleIdentifier": "com.apple.Terminal", "TERM_PROGRAM": "vscode"]) == "com.apple.Terminal")
        #expect(AgentIcon.host(env: ["TERM_PROGRAM": "Apple_Terminal"]) == Jumper.bundleID(forTermProgram: "Apple_Terminal"))
        #expect(AgentIcon.host(env: [:]) == nil)
    }

    @Test func disabledIconsNeverResolveSoSnapshotsStayFree() {
        let icons = AgentIcons()
        icons.enabled = false
        #expect(icons.found(agent: "claude", env: ["__CFBundleIdentifier": "com.apple.Terminal"]) == nil)
        icons.resolveNow(agent: "none", env: [:])  // an agent nobody knows resolves to "nothing", not a crash
        icons.enabled = true
        #expect(icons.found(agent: "none", env: [:]) == nil)
    }

    @Test func anExtensionIconComesFromItsPackageJSON() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("icons-\(UUID().uuidString)")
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

    // MARK: Dominant state

    private func list(_ phases: [Phase]) -> [AgentSession] {
        phases.enumerated().map { i, p in
            var s = AgentSession(id: "s\(i)", at: at(0))
            s.phase = p
            return s
        }
    }

    @Test func theDominantStateFollowsTheRightWingPriority() {
        let cases: [([Phase], Phase?)] = [
            ([.idle, .working, .yourTurn, .error, .attention], .attention),
            ([.idle, .working, .yourTurn, .error], .error),
            ([.idle, .working, .yourTurn], .yourTurn),
            ([.idle, .working], .working),
            ([.idle], .idle),
            ([], nil),
        ]
        for (phases, expected) in cases { #expect(Metrics.dominant(list(phases)) == expected, "\(phases)") }
    }

    @Test func eachStateHasItsOwnPaletteAndTint() {
        #expect(Phase.allCases.map { $0.swatch.name } == ["Kyoto amber", "Ember", "Jade", "Blue hour", "Graphite"])
        #expect(Set(Phase.allCases.map(\.tintHex)).count == 5)
        #expect(Phase.working.tintHex == "5CB8F2")
        #expect(Phase.attention.tintHex == "F5A23A")
        #expect(Phase.yourTurn.tintHex == "7ED9A2")
        #expect(Phase.error.tintHex == "E5484D")
        #expect(Phase.idle.tintHex == "8C939D")
        #expect(Phase.attention.swatch.texture == .digits)
        #expect(Phase.working.swatch.texture == .hatching)
        #expect(Phase.error.swatch.texture == .crossHatch)
        #expect(Phase.yourTurn.swatch.texture == .filmGrain)
        #expect(Phase.idle.swatch.texture == .flowLines)
    }

    @Test func swatchStopsAreDerivedFromTheFiveColours() {
        let s = Theme.kyotoAmber
        #expect(s.hex.count == 5)
        #expect(s.glowHex == ["F7C47E", "F08A2B", "C2561A", "5C2C0A", "1C1006"])
        #expect(s.washHex == ["F08A2B", "C2561A", "5C2C0A"])
        #expect(s.markStops.count == 4)
        #expect(s.markTextureStrength == 0.4)
        #expect(Theme.blueHour.markTextureStrength == 0.6)
        #expect(Theme.graphite.markTextureStrength == 0.7)
        #expect(Theme.jade.markTextureStrength == 0.2)
    }

    // MARK: Contrast

    @Test(arguments: Phase.allCases)
    func textOverTheHorizonStaysLegible(phase: Phase) {
        let s = phase.swatch
        let l = ColorMath.luminance(SurfaceModel.horizonRGB(s, fromBottom: SurfaceModel.lastTextRowInset))
        #expect(l <= 0.04, "\(s.name) horizon \(l)")
        // Nowhere text can sit (from the last row up) is brighter.
        for up in stride(from: SurfaceModel.lastTextRowInset, through: 240, by: 4) {
            let there = ColorMath.luminance(SurfaceModel.horizonRGB(s, fromBottom: up))
            #expect(there <= 0.04, "\(s.name) horizon at \(up) pt: \(there)")
        }
    }

    @Test(arguments: Phase.allCases)
    func textOverARowWashStaysLegibleAtRestAndOnHover(phase: Phase) {
        let s = phase.swatch
        let rest = ColorMath.luminance(SurfaceModel.washRGB(s, dx: SurfaceModel.textSampleDX, hot: false))
        let hot = ColorMath.luminance(SurfaceModel.washRGB(s, dx: SurfaceModel.textSampleDX, hot: true))
        #expect(rest <= 0.04, "\(s.name) wash at rest \(rest)")
        #expect(hot <= 0.055, "\(s.name) wash on hover \(hot)")
        #expect(hot > rest)
    }

    @Test func theTopOfTheIslandIsBlackWhereItMeetsTheCamera() {
        for phase in Phase.allCases {
            let top = SurfaceModel.horizonRGB(phase.swatch, fromBottom: SurfaceModel.horizonBandMax)
            #expect(ColorMath.luminance(top) == 0, "\(phase)")
        }
        // A short list's band is shorter: it still starts clear at its own top.
        let band = SurfaceModel.bandHeight(body: 200)
        #expect(band == 90)
        #expect(ColorMath.luminance(SurfaceModel.horizonRGB(Theme.jade, fromBottom: band, band: band)) == 0)
        #expect(SurfaceModel.bandHeight(body: 1000) == 240)
    }

    @Test func aWashFadesToNothingWithDistance() {
        let near = ColorMath.luminance(SurfaceModel.washRGB(Theme.blueHour, dx: 0, hot: false))
        let mid = ColorMath.luminance(SurfaceModel.washRGB(Theme.blueHour, dx: 150, hot: false))
        let far = ColorMath.luminance(SurfaceModel.washRGB(Theme.blueHour, dx: 400, hot: false))
        #expect(near > mid)
        #expect(mid > far)
        #expect(far == 0)
    }

    @Test func theHoverWashIsOneAndAQuarterTimesStronger() {
        #expect(SurfaceModel.washHotBoost == 1.25)
        #expect(SurfaceModel.increasedContrastStrength == 0.5)
        #expect(SurfaceModel.grainAmount <= 0.12)  // grain is the only texture allowed under text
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

    // MARK: Wing rim

    @Test func theRimStopsRunFromBrightEndsToNothingBeforeTheNotch() {
        let wing = Metrics.wing, width = 288 + 2 * wing
        let stops = WingRimLayer.stops(wing: wing, width: width)
        #expect(stops.count == 8)
        #expect(stops.map(\.location) == stops.map(\.location).sorted())
        #expect(stops.first?.location == 0 && stops.last?.location == 1)
        #expect(stops.first?.tint == true && stops.first?.alpha == 0.9)
        // Gone by wing + 4 pt in from either end.
        let gone = stops.first { $0.alpha == 0 }
        #expect(abs((gone?.location ?? 0) * Double(width) - Double(wing + 4)) < 0.01)
        let mirrored = stops.reversed().map { 1 - $0.location }
        #expect(zip(stops.map(\.location), mirrored).allSatisfy { abs($0 - $1) < 1e-9 })
        // A body narrower than two wings never lets the halves cross.
        #expect(WingRimLayer.stops(wing: wing, width: 10).allSatisfy { (0...1).contains($0.location) })
    }

    // MARK: Contrast of the panel

    @Test func theFooterIsEighteenPointsAndHoldsOnlyTexture() {
        #expect(Metrics.footer == 18)
        #expect(SurfaceModel.floorHeight == 22)
        // No row text can sit lower than the floor: the last text row's glyphs start above it.
        #expect(SurfaceModel.lastTextRowInset > Metrics.footer)
    }
}
