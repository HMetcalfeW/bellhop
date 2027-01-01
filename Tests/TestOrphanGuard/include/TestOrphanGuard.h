#ifndef TEST_ORPHAN_GUARD_H
#define TEST_ORPHAN_GUARD_H

#include <stdbool.h>

/// True once this process watches for the end of the process that started it.
bool testOrphanGuardIsWatching(void);

/// True if this process has the name of the program in which `swift test` runs Swift Testing.
bool testOrphanGuardIsInSwiftPMHelper(void);

#endif
