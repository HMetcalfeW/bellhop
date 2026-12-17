import Foundation

/// Suspends until `done` holds, checking every few milliseconds. Between checks the main run loop
/// and other main-actor work run. Spinning the main run loop from inside a test would hold the
/// main actor for the whole wait; this does not, and it has no deadline: it ends on the state or
/// when the task is cancelled.
@MainActor func mainActorSettled(until done: () -> Bool) async {
    while !done() {
        // A cancelled task's sleep returns at once, so without this exit the loop would spin.
        if Task.isCancelled { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}
