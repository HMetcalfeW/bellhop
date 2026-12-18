import Foundation
import Testing
@testable import Bellhop

@Suite("RestartTypes")
struct RestartTypesTests {
    private let early = Date(timeIntervalSince1970: 1_000)
    private let late = Date(timeIntervalSince1970: 2_000)

    @Test("a recorded start wins, then the pin's, else none")
    func processStart() {
        let pin = CodexTerminals.Identity(pid: 7, started: late)
        let base = RestartContext(pid: 7, recordedStart: nil, pin: nil, tty: nil, jumpHints: .init())
        #expect(base.processStart == nil)

        var pinned = base
        pinned.pin = pin
        #expect(pinned.processStart == late)

        var recorded = pinned
        recorded.recordedStart = early
        #expect(recorded.processStart == early)
    }
}
