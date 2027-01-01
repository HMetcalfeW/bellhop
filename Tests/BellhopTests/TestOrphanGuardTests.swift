import TestOrphanGuard
import Testing

/// scripts/test-hang-guard.sh checks what the guard does; this checks that the test bundle carries it.
@Suite struct TestOrphanGuardTests {
    @Test func theTestProcessWatchesForTheEndOfItsParent() {
        #expect(testOrphanGuardIsWatching())
    }
}
