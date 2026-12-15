import Foundation

/// Suspends until `done` holds, checking every few milliseconds. Between checks the main run loop
/// and other main-actor work run. A nested `RunLoop.main.run(until:)` would hold the main actor
/// for the whole wait; this does not, and it has no deadline: it ends on the state or when the
/// task is cancelled.
@MainActor func mainActorSettled(until done: () -> Bool) async {
    while !done() {
        // A cancelled task's sleep returns at once, so without this exit the loop would spin.
        if Task.isCancelled { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}
