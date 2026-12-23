import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import Bellhop

// MARK: - Click

@Suite struct ClickPolicyTests {
    private func input(_ shown: IslandMode, target: IslandTarget? = nil, count: Int = 1,
                       since: TimeInterval? = nil) -> ClickInput {
        ClickInput(shown: shown, target: target, clickCount: count, sinceOpen: since)
    }

    @Test(arguments: [1, 2, 3])
    func collapsedAlwaysExpands(count: Int) {
        #expect(InteractionPolicy.click(input(.collapsed, count: count)) == .expand)
        #expect(InteractionPolicy.click(input(.collapsed, count: count, since: 0.01)) == .expand)
    }

    @Test(arguments: [IslandMode.peek, .expanded], [0.0, 0.1, 5.0])
    func openTargetExpandsAtAnyTime(mode: IslandMode, since: TimeInterval) {
        #expect(InteractionPolicy.click(input(mode, target: .open, since: since)) == .expand)
        #expect(InteractionPolicy.click(input(mode, target: .open, count: 2, since: since)) == .expand)
    }

    @Test(arguments: [IslandMode.peek, .expanded], [nil, 0.0, 0.05, 2.0] as [TimeInterval?])
    func headerAndEmptyAreaAreInert(mode: IslandMode, since: TimeInterval?) {
        #expect(InteractionPolicy.click(input(mode, target: nil, since: since)) == .none)
        #expect(InteractionPolicy.click(input(mode, target: nil, count: 2, since: since)) == .none)
    }

    @Test func rowIsIgnoredInsideTheGuardWindow() {
        let row = IslandTarget.jump("a")
        #expect(InteractionPolicy.click(input(.expanded, target: row, since: 0.24)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: row, since: 0)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: row, since: -0.1)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: row, since: 0.26)) == .perform(row))
        #expect(InteractionPolicy.click(input(.peek, target: row, since: 0.1)) == .none)
    }

    @Test(arguments: [IslandTarget.jump("a"), .resume("b"), .settings(.openHooks), .showMore, .historyToggle, .dismiss("a"), .settings(.open)])
    func everyRowKindPerformsAfterTheGuard(target: IslandTarget) {
        #expect(InteractionPolicy.click(input(.expanded, target: target, since: 0.3)) == .perform(target))
        #expect(InteractionPolicy.click(input(.expanded, target: target, since: nil)) == .perform(target))
    }

    /// The gear is a target, not a toggle: no click on it expands or closes anything.
    @Test(arguments: [IslandMode.peek, .expanded], [1, 2, 3])
    func settingsNeverExpandsOrCloses(mode: IslandMode, count: Int) {
        for since in [nil, 0.0, 0.1, 0.3, 5.0] as [TimeInterval?] {
            let action = InteractionPolicy.click(input(mode, target: .settings(.open), count: count, since: since))
            #expect(action != .expand)
            #expect(action == .none || action == .perform(.settings(.open)))
        }
    }

    @Test func settingsFollowsTheRowGuardAndTheGearRepeats() {
        #expect(InteractionPolicy.click(input(.expanded, target: .settings(.open), since: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: .settings(.open), since: 0.3)) == .perform(.settings(.open)))
        #expect(InteractionPolicy.click(input(.expanded, target: .settings(.open), count: 2, since: 5)) == .perform(.settings(.open)))
    }

    @Test func theDismissButtonFollowsTheRowGuardAndTheClickCount() {
        let x = IslandTarget.dismiss("a")
        #expect(InteractionPolicy.click(input(.expanded, target: x, since: 0.1)) == .none)  // the 250 ms open guard
        #expect(InteractionPolicy.click(input(.expanded, target: x, since: 0.24)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: x, count: 2, since: 5)) == .none)  // a double click
        #expect(InteractionPolicy.click(input(.expanded, target: x, count: 3, since: 5)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: x, since: 0.26)) == .perform(x))
        #expect(InteractionPolicy.click(input(.peek, target: x, since: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(.collapsed, target: x, since: 5)) == .expand)  // collapsed, any click opens
    }

    @Test func theHistoryToggleFollowsTheRowGuardAndTheClickCount() {
        let t = IslandTarget.historyToggle
        #expect(InteractionPolicy.click(input(.expanded, target: t, since: 0.1)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: t, count: 2, since: 5)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: t, since: 0.3)) == .perform(t))
    }

    @Test func doubleClickOnARowIsIgnored() {
        let row = IslandTarget.resume("h")
        #expect(InteractionPolicy.click(input(.expanded, target: row, count: 2, since: 5)) == .none)
        #expect(InteractionPolicy.click(input(.expanded, target: row, count: 3, since: 5)) == .none)
    }

    /// Hover opens the island, a click on the header must not close it.
    @Test func hoverOpenThenHeaderClickLeavesItOpen() {
        for since in [0.05, 2.0] {
            let action = InteractionPolicy.click(input(.expanded, target: nil, since: since))
            #expect(action == .none, "header click at +\(since)s must do nothing")
        }
    }

    @Test func doubleClickOnTheNotchEndsOpen() {
        #expect(InteractionPolicy.click(input(.collapsed, count: 1)) == .expand)
        // The second click lands on the now-open island's header or gap.
        #expect(InteractionPolicy.click(input(.expanded, target: nil, count: 2, since: 0.1)) == .none)
    }

    @Test func menuClicks() {
        #expect(InteractionPolicy.isMenuClick(type: .rightMouseDown, modifiers: []))
        #expect(InteractionPolicy.isMenuClick(type: .leftMouseDown, modifiers: .control))
        #expect(InteractionPolicy.isMenuClick(type: .leftMouseDown, modifiers: [.control, .shift]))
        #expect(!InteractionPolicy.isMenuClick(type: .leftMouseDown, modifiers: []))
        #expect(!InteractionPolicy.isMenuClick(type: .leftMouseDown, modifiers: [.command, .shift]))
        #expect(!InteractionPolicy.isMenuClick(type: .leftMouseUp, modifiers: .control))
        #expect(!InteractionPolicy.isMenuClick(type: .mouseMoved, modifiers: []))
    }

    @Test func hitRegionHysteresis() {
        let body = CGRect(x: 100, y: 0, width: 200, height: 40)
        let inside = CGPoint(x: 200, y: 20)
        #expect(InteractionPolicy.inHitRegion(inside, body: body, wasInside: false))
        #expect(InteractionPolicy.inHitRegion(inside, body: body, wasInside: true))
        let three = CGPoint(x: 97, y: 20)
        #expect(InteractionPolicy.inHitRegion(three, body: body, wasInside: true))
        #expect(!InteractionPolicy.inHitRegion(three, body: body, wasInside: false))
        let five = CGPoint(x: 95, y: 20)
        #expect(!InteractionPolicy.inHitRegion(five, body: body, wasInside: true))
        #expect(!InteractionPolicy.inHitRegion(CGPoint(x: 200, y: 45), body: body, wasInside: true))
        #expect(InteractionPolicy.inHitRegion(CGPoint(x: 200, y: 43), body: body, wasInside: true))
    }
}

// MARK: - Hover

@Suite struct HoverPolicyTests {
    private let spot = CGPoint(x: 100, y: 10)

    private func sample(_ h: inout HoverPolicy, _ t: TimeInterval, _ p: CGPoint? = CGPoint(x: 100, y: 10),
                        inside: Bool = true, eligible: Bool = true, pinned: Bool = false) -> HoverPolicy.Timer {
        h.sample(at: t, point: p, inside: inside, eligible: eligible, pinnedTop: pinned)
    }

    @Test func dwellFiresOnlyAfterStillness() {
        var h = HoverPolicy()
        #expect(sample(&h, 10) == .schedule(Motion.dwell))
        #expect(!h.shouldOpen(at: 10.119))
        #expect(h.shouldOpen(at: 10 + Motion.dwell))
        #expect(h.shouldOpen(at: 11))
    }

    @Test func nothingOpensWithoutASample() {
        let h = HoverPolicy()
        #expect(!h.shouldOpen(at: 100))
    }

    @Test func smallMoveKeepsAndBigMoveRestarts() {
        var h = HoverPolicy()
        _ = sample(&h, 0)
        #expect(sample(&h, 0.05, CGPoint(x: 106, y: 10)) == .keep)
        #expect(h.shouldOpen(at: Motion.dwell))
        #expect(sample(&h, 0.08, CGPoint(x: 106.1, y: 10)) == .schedule(Motion.dwell))
        #expect(!h.shouldOpen(at: Motion.dwell))
        #expect(h.shouldOpen(at: 0.08 + Motion.dwell))
    }

    @Test func diagonalSlopUsesDistance() {
        var h = HoverPolicy()
        _ = sample(&h, 0)
        #expect(sample(&h, 0.01, CGPoint(x: 104, y: 14)) == .keep)  // 5.66 pt, though 8 pt by Manhattan distance
        #expect(sample(&h, 0.02, CGPoint(x: 105, y: 15)) == .schedule(Motion.dwell))  // 7.07 pt
    }

    @Test func pinnedTopKeepsWhateverTheMove() {
        var h = HoverPolicy()
        _ = sample(&h, 0, CGPoint(x: 100, y: 1), pinned: true)
        #expect(sample(&h, 0.05, CGPoint(x: 140, y: 0.5), pinned: true) == .keep)
        #expect(h.shouldOpen(at: Motion.dwell))
        // The same move away from the top restarts.
        var g = HoverPolicy()
        _ = sample(&g, 0, CGPoint(x: 100, y: 10))
        #expect(sample(&g, 0.05, CGPoint(x: 140, y: 10)) == .schedule(Motion.dwell))
    }

    @Test func ineligibleCancelsAndNeverOpens() {
        var h = HoverPolicy()
        _ = sample(&h, 0)
        #expect(sample(&h, 0.05, eligible: false) == .cancel)
        #expect(!h.shouldOpen(at: 5))
    }

    @Test func leavingCancelsAndDropsTheAnchor() {
        var h = HoverPolicy()
        _ = sample(&h, 0)
        #expect(sample(&h, 0.05, nil, inside: false) == .cancel)
        #expect(!h.shouldOpen(at: 5))
        #expect(sample(&h, 1, spot) == .schedule(Motion.dwell))  // fresh dwell on return
    }

    @Test func rearmNeedsTheFullOutsideTime() {
        var h = HoverPolicy()
        h.collapsed(byLeave: false, at: 0)
        #expect(!h.armed)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.15, spot) == .schedule(Motion.dwell))
        #expect(h.armed)

        var early = HoverPolicy()
        early.collapsed(byLeave: false, at: 0)
        _ = early.sample(at: 0, point: nil, inside: false, eligible: true, pinnedTop: false)
        #expect(early.sample(at: 0.14, point: spot, inside: true, eligible: true, pinnedTop: false) == .cancel)
        #expect(!early.armed)
    }

    @Test func earlyReentryResetsTheOutsideClock() {
        var h = HoverPolicy()
        h.collapsed(byLeave: false, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.14, spot) == .cancel)
        // Out again at 0.2, back at 0.3: only 0.1 s outside, so still disarmed even though 0.3 s have passed.
        _ = sample(&h, 0.2, nil, inside: false)
        #expect(sample(&h, 0.3, spot) == .cancel)
        #expect(!h.armed)
        _ = sample(&h, 0.4, nil, inside: false)
        #expect(sample(&h, 0.55, spot) == .schedule(Motion.dwell))
    }

    @Test func staysDisarmedWhileThePointerNeverLeft() {
        var h = HoverPolicy()
        h.collapsed(byLeave: false, at: 0)
        for t in stride(from: 0.0, through: 3.0, by: 0.5) {
            #expect(sample(&h, t, spot) == .cancel)
        }
        #expect(!h.armed)
        #expect(!h.shouldOpen(at: 10))
    }

    @Test func quickReentryAfterALeaveCloseOpensWithNoDwell() {
        var h = HoverPolicy()
        h.collapsed(byLeave: true, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.9, spot) == .schedule(0))
        #expect(h.shouldOpen(at: 0.9))
    }

    @Test func lateReentryGetsTheFullDwell() {
        var h = HoverPolicy()
        h.collapsed(byLeave: true, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 1.1, spot) == .schedule(Motion.dwell))
        #expect(!h.shouldOpen(at: 1.1))
    }

    @Test func aNonLeaveCloseNeverGetsZeroDwell() {
        var h = HoverPolicy()
        h.collapsed(byLeave: false, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.5, spot) == .schedule(Motion.dwell))
    }

    @Test func quickReentryStillNeedsTheRearmTime() {
        var h = HoverPolicy()
        h.collapsed(byLeave: true, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.1, spot) == .cancel)
    }

    @Test func quickReentryNeedsEligibility() {
        var h = HoverPolicy()
        h.collapsed(byLeave: true, at: 0)
        _ = sample(&h, 0, nil, inside: false)
        #expect(sample(&h, 0.5, spot, eligible: false) == .cancel)
        #expect(!h.shouldOpen(at: 0.5))
    }
}

// MARK: - Peek clock

@Suite struct PeekClockTests {
    @Test(arguments: [
        (Phase.attention, 6.0), (.error, 6.0), (.yourTurn, 3.0), (.working, 3.0), (.idle, 3.0),
    ])
    func durationPerPhase(phase: Phase, seconds: TimeInterval) {
        #expect(PeekClock.duration(for: phase) == seconds)
    }

    @Test func pauseThenResumeKeepsTheRemainder() {
        var c = PeekClock()
        c.start(duration: 6, at: 0)
        c.pause(at: 2)
        #expect(c.resume(at: 30) == 4)
    }

    @Test func resumeNeverGoesBelowTheFloor() {
        var c = PeekClock()
        c.start(duration: 6, at: 0)
        c.pause(at: 5.5)
        #expect(c.resume(at: 30) == 1.5)
    }

    @Test func resumeAfterExpiryStillGivesTheFloor() {
        var c = PeekClock()
        c.start(duration: 3, at: 0)
        c.pause(at: 10)
        #expect(c.resume(at: 11) == Motion.peekResumeMin)
    }

    @Test func resumeWithoutPauseCountsDown() {
        var c = PeekClock()
        c.start(duration: 6, at: 0)
        #expect(c.resume(at: 2) == 4)
        var d = PeekClock()
        #expect(d.resume(at: 0) == Motion.peekResumeMin)
    }

    @Test func pauseIsIdempotent() {
        var c = PeekClock()
        c.start(duration: 6, at: 0)
        c.pause(at: 2)
        c.pause(at: 4)  // a second pause must not eat more of the time
        #expect(c.resume(at: 9) == 4)
    }

    @Test func coalescesOnlyInsideTheWindow() {
        var c = PeekClock()
        #expect(!c.coalesces(at: 0))
        c.start(duration: 6, at: 0)
        #expect(c.coalesces(at: 0.9))
        #expect(!c.coalesces(at: 1.1))
        #expect(!c.coalesces(at: 1.0))
        c.stop()
        #expect(!c.coalesces(at: 0.5))
    }
}

// MARK: - Motion

@Suite struct MotionTests {
    /// The values written out once more so a casual edit of `Motion` fails here.
    @Test func constantsMatchTheTable() {
        #expect(Motion.hoverAckOpacityFrom == 0.8)
        #expect(Motion.hoverAckOpacityTo == 1.0)
        #expect(Motion.hoverGrow == 4)
        #expect(Motion.hitHysteresis == 4)
        #expect(Motion.dwell == 0.12)
        #expect(Motion.dwellSlop == 6)
        #expect(Motion.topPin == 2)
        #expect(Motion.rearmOutside == 0.15)
        #expect(Motion.quickReentry == 1)
        #expect(Motion.openResponse == 0.30)
        #expect(Motion.openDamping == 0.80)
        #expect(Motion.earCollapsed == 6)
        #expect(Motion.earOpen == 12)
        #expect(Motion.radiusCollapsed == 9)
        #expect(Motion.radiusOpen == 22)
        #expect(Motion.contentInDuration == 0.14)
        #expect(Motion.contentInScale == 0.97)
        #expect(Motion.contentInOffset == -4)
        #expect(Motion.rowStagger == 0.018)
        #expect(Motion.rowStaggerLast == 5)
        #expect(Motion.rowFade == 0.16)
        #expect(Motion.closeDuration == 0.30)
        #expect(Motion.contentOutDuration == 0.08)
        #expect(Motion.collapseExpanded == 0.3)
        #expect(Motion.rowClickGuard == 0.25)
        #expect(Motion.peekNeedsYou == 6)
        #expect(Motion.peekError == 6)
        #expect(Motion.peekDone == 3)
        #expect(Motion.peekResumeMin == 1.5)
        #expect(Motion.peekCoalesce == 1)
        #expect(Motion.menuExitCollapse == 0.3)
        #expect(Motion.rowHoverFade == 0.12)
        #expect(Motion.reorderDuration == 0.25)
        #expect(Motion.subagentFade == 0.3)
        #expect(Motion.breatheLow == 0.5)
        #expect(Motion.breatheHigh == 1.0)
        #expect(Motion.breathePeriod == 1.6)
        #expect(Motion.quietAge == 900)
    }

    @Test func closeEasesIntoTravelAndDeceleratesWithoutOvershooting() {
        let curve = Motion.closeCurve
        #expect(abs(curve.velocity(at: 0)) < 0.001)
        #expect(abs(curve.velocity(at: 1)) < 0.001)
        #expect(curve.velocity(at: 0.4) > curve.velocity(at: 0.1))
        #expect(curve.velocity(at: 0.4) > curve.velocity(at: 0.8))
        let samples = (0...20).map { curve.value(at: Double($0) / 20) }
        #expect(samples.allSatisfy { (0...1).contains($0) })
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test func closeFadesTheRowsEarlyAndRevealsTheCompactContentNearArrival() {
        let curve = Motion.closeCurve
        #expect(curve.value(at: Motion.closeContentEnd) < 0.5)
        #expect(curve.value(at: Motion.closeCompactStart) > 0.85)
        #expect(Motion.closeContentEnd < Motion.closeCompactStart && Motion.closeCompactStart < 1)
    }

    @Test func islandMotionRespectsSnapshotsReduceMotionAndOccludedCloses() {
        func check(_ mode: IslandMode, snapshot: Bool = false, reduceMotion: Bool = false,
                   occluded: Bool = false, suppressed: Bool, source: SourceLocation = #_sourceLocation) {
            let inherited = Motion.open
            var transaction = Transaction(animation: inherited)
            Motion.suppressIslandAnimation(&transaction, mode: mode, snapshot: snapshot,
                                           reduceMotion: reduceMotion, occluded: occluded)
            #expect(transaction.animation == (suppressed ? nil : inherited), sourceLocation: source)
            #expect(transaction.disablesAnimations == suppressed, sourceLocation: source)
        }

        check(.expanded, suppressed: false)
        check(.collapsed, suppressed: false)
        check(.expanded, occluded: true, suppressed: false)
        check(.expanded, snapshot: true, suppressed: true)
        check(.collapsed, snapshot: true, suppressed: true)
        check(.expanded, reduceMotion: true, suppressed: true)
        check(.collapsed, reduceMotion: true, suppressed: true)
        check(.collapsed, occluded: true, suppressed: true)
    }

    @Test func staggerRule() {
        #expect(Motion.staggerDelay(row: 0) == 0)
        #expect(Motion.staggerDelay(row: 1) == 0.018)
        #expect(Motion.staggerDelay(row: 5) == 0.018 * 5)
        #expect(Motion.staggerDelay(row: 6) == Motion.staggerDelay(row: 5))
        #expect(Motion.staggerDelay(row: 40) == Motion.staggerDelay(row: 5))
        #expect(Motion.staggerDelay(row: -3) == 0)
    }
}

@Suite struct PeekUrgencyTests {
    @Test(arguments: [true, false])
    func urgentAlertsReplaceFinishes(coalescing: Bool) {
        for phase in [Phase.attention, .error] {
            #expect(PeekPolicy.replaces(current: .yourTurn, incoming: phase, coalescing: coalescing))
            #expect(!PeekPolicy.replaces(current: phase, incoming: .yourTurn, coalescing: coalescing))
        }
        #expect(PeekPolicy.replaces(current: .error, incoming: .attention, coalescing: coalescing))
        #expect(!PeekPolicy.replaces(current: .attention, incoming: .error, coalescing: coalescing))
    }

    @Test func equalPriorityCoalescesWithoutRestarting() {
        #expect(!PeekPolicy.replaces(current: .attention, incoming: .attention, coalescing: true))
        #expect(PeekPolicy.replaces(current: .attention, incoming: .attention, coalescing: false))
    }

    @Test func replacementGetsItsFullDurationEvenAfterHover() {
        var clock = PeekClock()
        clock.start(duration: PeekClock.duration(for: .yourTurn), at: 0)
        clock.pause(at: 0.1)
        clock.start(duration: PeekClock.duration(for: .attention), at: 0.2)
        clock.pause(at: 0.2)
        #expect(clock.resume(at: 10) == Motion.peekNeedsYou)
        #expect(clock.coalesces(at: 0.3))
        clock.stop()
        #expect(!clock.coalesces(at: 0.3))
    }

    @Test func changedDisplayedAlertPrefersRemainingQuestion() {
        var changed = AgentSession(id: "changed", at: Date())
        changed.phase = .error
        var question = AgentSession(id: "question", at: Date())
        question.phase = .attention
        #expect(PeekPolicy.replacement(for: changed, sessions: [changed, question]).id == question.id)
        #expect(PeekPolicy.replacement(for: changed, sessions: [changed]).id == changed.id)
        changed.phase = .attention
        #expect(PeekPolicy.replacement(for: changed, sessions: [question, changed]).id == changed.id)
    }

    @Test func countTracksDistinctCurrentAttentionRatherThanTransitions() {
        var question = AgentSession(id: "q", at: Date())
        question.phase = .attention
        var error = AgentSession(id: "e", at: Date())
        error.phase = .error
        var finish = AgentSession(id: "f", at: Date())
        finish.phase = .yourTurn
        #expect(PeekPolicy.attentionCount([question, question, error, finish]) == 2)
        question.phase = .working
        #expect(PeekPolicy.attentionCount([question, error, finish]) == 1)
        #expect(PeekPolicy.attentionCount([finish]) == 0)
    }
}


@MainActor
@Suite struct PeekFuseTests {
    @Test func replacementUnderHoverWaitsAtFullScaleUntilResume() throws {
        let view = FuseLayer.FuseView(frame: CGRect(x: 0, y: 0, width: 200, height: 2))
        var input = FuseLayer(hex: "FFFFFF", duration: Motion.peekNeedsYou, paused: true)
        view.configure(input)
        let bar = try #require(view.layer?.sublayers?.first)
        #expect(bar.animation(forKey: "fuse") == nil)
        #expect(bar.transform.m11 == 1)
        view.configure(input)
        #expect(bar.animation(forKey: "fuse") == nil)
        #expect(bar.transform.m11 == 1)

        var clock = PeekClock()
        clock.start(duration: input.duration, at: 0)
        clock.pause(at: 0)
        let remaining = clock.resume(at: 10)
        input.paused = false
        view.configure(input)
        let animation = try #require(bar.animation(forKey: "fuse") as? CABasicAnimation)
        #expect(animation.duration == remaining)
        #expect((animation.fromValue as? NSNumber)?.doubleValue == 1)
        #expect((animation.toValue as? NSNumber)?.doubleValue == 0)
    }

    /// The layer's grey as 0...255 when all three channels agree, else nil.
    private static func grey(_ layer: CALayer) -> Int? {
        guard let c = layer.backgroundColor?.components, c.count >= 3 else { return nil }
        let r = Int((c[0] * 255).rounded()), g = Int((c[1] * 255).rounded()), b = Int((c[2] * 255).rounded())
        return r == g && g == b ? r : nil
    }

    @Test func theFuseIsOneFlatColourAndFollowsItsHex() throws {
        let view = FuseLayer.FuseView(frame: CGRect(x: 0, y: 0, width: 200, height: 2))
        var input = FuseLayer(hex: Theme.text4.hexOnBlack(increased: false), duration: Motion.peekNeedsYou, paused: false)
        view.configure(input)
        let bar = try #require(view.layer?.sublayers?.first)
        #expect(!(bar is CAGradientLayer))
        #expect(Self.grey(bar) == 0x47)
        // Increase Contrast lifts the colour without restarting the countdown.
        let running = bar.animation(forKey: "fuse")
        input.hex = Theme.text4.hexOnBlack(increased: true)
        view.configure(input)
        #expect(Self.grey(bar) == 0x75)
        #expect(bar.animation(forKey: "fuse") === running)
    }
}

/// The collapsed island's needs-you or error dot is the one thing in the island that moves.
@MainActor
@Suite struct PulseTests {
    private func dot(_ c: SignalDot) throws -> CALayer {
        let view = SignalDot.SignalDotView(frame: CGRect(x: 0, y: 0, width: 6, height: 6))
        view.configure(c)
        return try #require(view.layer?.sublayers?.first)
    }

    @Test func aPulsingDotThatMayAnimateFadesBetweenOneAndHalf() throws {
        let layer = try dot(SignalDot(hex: Phase.attention.tintHex, diameter: 6, pulses: true, animating: true))
        let a = try #require(layer.animation(forKey: "pulse") as? CABasicAnimation)
        #expect(a.keyPath == "opacity")
        #expect((a.fromValue as? NSNumber)?.doubleValue == Motion.breatheHigh)
        #expect((a.toValue as? NSNumber)?.doubleValue == Motion.breatheLow)
        #expect(a.autoreverses)
        #expect(a.repeatCount == .infinity)
        #expect(a.duration * 2 == Motion.breathePeriod)
    }

    @Test func aDotThatDoesNotPulseHasNoAnimation() throws {
        let layer = try dot(SignalDot(hex: Phase.working.tintHex, diameter: 6, pulses: false, animating: true))
        #expect(layer.animationKeys() == nil)
    }

    @Test func aPulsingDotIsStaticWhenAnimationIsOff() throws {
        let view = SignalDot.SignalDotView(frame: CGRect(x: 0, y: 0, width: 6, height: 6))
        var input = SignalDot(hex: Phase.error.tintHex, diameter: 6, pulses: true, animating: true)
        view.configure(input)
        let layer = try #require(view.layer?.sublayers?.first)
        #expect(layer.animation(forKey: "pulse") != nil)
        // Reduce Motion, or an occluded window, switches animation off: the dot stays at full opacity.
        input.animating = false
        view.configure(input)
        #expect(layer.animationKeys() == nil)
        #expect(layer.opacity == 1)
    }
}

// MARK: - Approval card clicks

extension ClickPolicyTests {
    private static let cardTargets: [IslandTarget] = [
        .approval(.allow("r1")), .approval(.deny("r1")), .approval(.claim), .approval(.terminal("s1")),
        .approval(.show("s2")), .approvalCard,
    ]

    private func approval(_ target: IslandTarget, count: Int = 1, since: TimeInterval? = 5,
                          change: TimeInterval? = nil) -> ClickInput {
        ClickInput(shown: .expanded, target: target, clickCount: count, sinceOpen: since, sinceApprovalChange: change)
    }

    @Test(arguments: ClickPolicyTests.cardTargets)
    func aCardControlPerformsOnASingleSettledClick(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target)) == .perform(target))
    }

    @Test(arguments: ClickPolicyTests.cardTargets)
    func aSecondClickNeverActsOnACardControl(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target, count: 2)) == .none)
        #expect(InteractionPolicy.click(approval(target, count: 3)) == .none)
    }

    @Test(arguments: ClickPolicyTests.cardTargets)
    func aCardControlIsHeldBackInsideTheOpenGuard(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target, since: 0.1)) == .none)
        #expect(InteractionPolicy.click(approval(target, since: 0.26)) == .perform(target))
    }

    @Test(arguments: ClickPolicyTests.cardTargets)
    func aCardControlIsHeldBackWhileTheCardMovesTheList(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target, change: 0.1)) == .none)
        #expect(InteractionPolicy.click(approval(target, change: Motion.rowClickGuard)) == .perform(target))
        #expect(InteractionPolicy.click(approval(target, change: nil)) == .perform(target))
    }

    /// The list has just moved under the pointer when the card or a stub appears, disappears or changes
    /// height: a click aimed at what was there before is dropped for the guard window.
    @Test(arguments: [IslandTarget.jump("a"), .resume("h"), .dismiss("a"), .historyToggle, .showMore])
    func aListRowIsHeldBackJustAfterTheCardChangedHeight(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target, change: 0.0)) == .none)
        #expect(InteractionPolicy.click(approval(target, change: 0.24)) == .none)
        #expect(InteractionPolicy.click(approval(target, change: 0.26)) == .perform(target))
        #expect(InteractionPolicy.click(approval(target, change: nil)) == .perform(target))
    }

    @Test(arguments: [IslandTarget.find, .notice(.restart), .settings(.open), .newTask(.open)])
    func controlsOutsideTheListAreNotHeldBackByTheCard(target: IslandTarget) {
        #expect(InteractionPolicy.click(approval(target, change: 0.0)) == .perform(target))
    }

    @Test func noCardTargetIsAListRowOrNamesASession() {
        for target in Self.cardTargets {
            #expect(!target.inList)
            #expect(!target.namesSession)
            #expect(target.sessionID == nil, "Delete and the right-click menu cannot reach a session through the card")
            #expect(target.isApprovalSurface)
        }
        #expect(!IslandTarget.jump("a").isApprovalSurface)
    }

    @Test func collapsedStillJustExpands() {
        let click = ClickInput(shown: .collapsed, target: .approval(.allow("r1")), clickCount: 1, sinceOpen: 5)
        #expect(InteractionPolicy.click(click) == .expand)
    }

    @Test func aPeekChangingDestinationsRequiresANewAimEvenForTheSameSession() {
        let review = IslandTarget.reviewPeek("b")
        let jump = IslandTarget.jump("b")
        var click = ClickInput(shown: .peek, target: jump, clickCount: 1, sinceOpen: 5, highlighted: review)
        #expect(InteractionPolicy.click(click) == .none)
        click.target = review
        click.highlighted = jump
        #expect(InteractionPolicy.click(click) == .none)
        click.pointerMoved = true
        #expect(InteractionPolicy.click(click) == .perform(review))
    }
}
