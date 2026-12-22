import Foundation

/// Background/foreground library lifecycle (KRMA-1324, P2-13).
///
/// The shell (`ApplicationShellCoordinator`) owns admission timing; this coordinator owns
/// what a lifecycle transition does to the library, in order:
///
/// - Background: flush launch hints unconditionally (device-local navigation state,
///   independent of durable edits), then drain pending edits/culling. Only a drained
///   checkpoint suspends edit admission and the writer lease; a failed checkpoint leaves
///   the lease held so the foreground return only renews it, with the failure surfaced by
///   `onCheckpointFailure`. Acknowledged revisions stand either way.
/// - Foreground: verify or reacquire writer ownership before admission reopens. Failure
///   keeps edit admission suspended (`onWritePause` surfaces why); success rebinds the
///   possibly reacquired lease (`onForegroundVerified`) and retries retained snapshots.
///
/// Collaborators arrive as closures so the coordinator never reaches back into the
/// composition root; `AppViewModel` wires them once, next to the other coordinator seams.
@MainActor
final class LibraryLifecycleCoordinator {
    private let persistence: EditPersistenceCoordinator

    /// Drains queued edits, frame stores and culling state (the model's flush).
    var flushPendingWrites: (@MainActor () async -> PersistenceFlushResult)?
    /// Writes debounced launch hints now, whatever the edit flush decides.
    var flushLaunchHints: (@MainActor () async -> Void)?
    /// Suspends writer ownership after a successful checkpoint; a no-op without a library.
    var suspendLeaseForBackground: (@MainActor () async -> Void)?
    /// Verifies or reacquires writer ownership; answers `true` when there is no library to own.
    var verifyLeaseForForeground: (@MainActor () async -> Bool)?
    /// The checkpoint failed; the model surfaces the result in its status. The lease and
    /// permission to retry stay with the foreground return.
    var onCheckpointFailure: (@MainActor (PersistenceFlushResult) -> Void)?
    /// Ownership could not be verified; the model states the write pause in its status.
    var onWritePause: (@MainActor () -> Void)?
    /// Ownership verified; the model rebinds the current lease for shell maintenance.
    var onForegroundVerified: (@MainActor () -> Void)?

    init(persistence: EditPersistenceCoordinator) {
        self.persistence = persistence
    }

    /// The background checkpoint. Returns whether the drain succeeded; the shell keeps
    /// admission closed either way until a foreground verification.
    func checkpointForBackground() async -> Bool {
        await flushLaunchHints?()
        let result = await flushPendingWrites?() ?? .success
        // Admission suspends whatever the outcome: nothing new is attempted while
        // backgrounded. The lease, though, suspends only behind a drained checkpoint.
        persistence.isMutationAdmissionSuspended = true
        guard result.succeeded else {
            onCheckpointFailure?(result)
            return false
        }
        await suspendLeaseForBackground?()
        return true
    }

    /// The foreground return. `false` keeps writes paused for uncertain ownership.
    @discardableResult
    func enterForeground() async -> Bool {
        let verified = await verifyLeaseForForeground?() ?? true
        persistence.isMutationAdmissionSuspended = !verified
        guard verified else {
            onWritePause?()
            return false
        }
        onForegroundVerified?()
        // Retry anything retained while writes were paused, off the lifecycle critical path:
        // verification already reopened admission, and the flush reports its own failure.
        if persistence.pendingCount > 0, let flush = flushPendingWrites {
            Task { @MainActor in _ = await flush() }
        }
        return true
    }
}
