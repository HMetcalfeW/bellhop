import TestOrphanGuard
import Testing

/// scripts/test-hang-guard.sh checks what the guard does; this checks that the test bundle carries it.
@Suite struct TestOrphanGuardTests {
    @Test func theTestProcessWatchesForTheEndOfItsParent() {
        #expect(testOrphanGuardIsWatching())
    }

    /// Under another name, tests whose parent ended before the bundle loaded would run on for good.
    @Test func theTestProcessHasTheNameTheGuardExpects() {
        #expect(testOrphanGuardIsInSwiftPMHelper())
    }
}
