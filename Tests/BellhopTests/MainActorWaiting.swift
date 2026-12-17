import Foundation

/// Suspends until `done` holds, checking every few milliseconds. Between checks the main run loop
/// and other main-actor work run. Spinning the main run loop from inside a test would hold the
/// main actor for the whole wait; this does not, and it has no deadline: it ends on the state, or
/// throws `CancellationError` when the task is cancelled, so a cancelled wait never reads as the
/// state having arrived.
@MainActor func mainActorWait(until done: () -> Bool) async throws {
    while !done() {
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

/// `mainActorWait` for a caller that treats a cancelled wait as a normal return. A caller that goes
/// on to read what it waited for uses `mainActorWait`, because this returns early on cancellation.
@MainActor func mainActorSettled(until done: () -> Bool) async {
    try? await mainActorWait(until: done)
}
