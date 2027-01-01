#include "TestOrphanGuard.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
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
    (void)!write(STDERR_FILENO, message, sizeof message - 1);
    // Not exit(): a stuck test may hold a lock that an exit handler needs.
    _exit(1);
}

// A thread of its own, so tests that fill Swift's thread pool cannot hold it up.
__attribute__((constructor)) static void startWatching(void) {
    // Started by launchd itself: there is no parent to lose.
    if (getppid() == 1) return;
    pthread_t thread;
    if (pthread_create(&thread, NULL, watchParent, NULL) != 0) return;
    pthread_detach(thread);
    atomic_store(&watching, true);
}

bool testOrphanGuardIsWatching(void) { return atomic_load(&watching); }
