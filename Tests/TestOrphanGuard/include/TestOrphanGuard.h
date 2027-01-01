#ifndef TEST_ORPHAN_GUARD_H
#define TEST_ORPHAN_GUARD_H

#include <stdbool.h>

/// True once this process watches for the end of the process that started it.
bool testOrphanGuardIsWatching(void);

#endif
