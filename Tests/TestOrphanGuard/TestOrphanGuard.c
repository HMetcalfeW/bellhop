#include "TestOrphanGuard.h"

#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Ends the test process when `swift test` is gone. SwiftPM runs the tests in a process group of their own, so
// stopping `swift test` leaves them running, and a hung or spinning test then uses a core until someone notices.
// scripts/hang-guard.sh stops them too, but only where it may run `ps` and signal them, which a sandbox can deny.

#ifndef ORPHAN_POLL_MICROSECONDS
#define ORPHAN_POLL_MICROSECONDS 1000000
#endif

static atomic_bool watching;

static void *watchParent(void *unused) {
    (void)unused;
    // Only launchd counts: a debugger that attaches also becomes the parent.
    while (getppid() != 1) usleep(ORPHAN_POLL_MICROSECONDS);
    static const char message[] = "test process stopped: the process that started it has ended\n";
    // Only if it cannot block: a full pipe that nobody reads would keep the process here.
    struct pollfd err = {.fd = STDERR_FILENO, .events = POLLOUT};
    if (poll(&err, 1, 0) == 1 && err.revents == POLLOUT) (void)!write(STDERR_FILENO, message, sizeof message - 1);
    // Not exit(): a stuck test may hold a lock that an exit handler needs.
    _exit(1);
}

bool testOrphanGuardIsInSwiftPMHelper(void) { return strcmp(getprogname(), "swiftpm-testing-helper") == 0; }

// A thread of its own, so tests that fill Swift's thread pool cannot hold it up.
__attribute__((constructor)) static void startWatching(void) {
    // The parent is launchd. For SwiftPM's helper that means `swift test` ended before this bundle had loaded,
    // and the thread ends the process at once. Any other program was started by launchd and has no parent to lose.
    if (getppid() == 1 && !testOrphanGuardIsInSwiftPMHelper()) return;
    pthread_t thread;
    if (pthread_create(&thread, NULL, watchParent, NULL) != 0) return;
    pthread_detach(thread);
    atomic_store(&watching, true);
}

bool testOrphanGuardIsWatching(void) { return atomic_load(&watching); }
