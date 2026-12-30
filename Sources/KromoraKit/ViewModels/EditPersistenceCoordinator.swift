import Foundation

/// The durable-edit state of one asset as this coordinator knows it (KRMA-1320).
enum EditPersistenceAssetState: Equatable, Sendable {
    /// No accepted edit is outstanding: the last snapshot committed, or none was accepted. A
    /// snapshot is only ever reported acknowledged after its canonical package commit succeeded.
    case acknowledged
    /// An accepted snapshot is queued, in flight, persisted as a recoverable intent, or retained
    /// after a failed save. It is not yet a durable revision.
    case pending
    /// The accepted edit could not be applied without overwriting a newer revision (or its
    /// persisted intent failed recovery validation). The intent is retained on disk and the
    /// newer acknowledged revision stands; nothing was silently replayed over it.
    case conflict
}

/// Main-actor orchestration for durable edit snapshots.
///
/// `EditDocumentStore` owns file I/O and actor isolation. This collaborator owns the application
/// policy around that store: coalescing edits by asset, checkpointing normal edits, serializing a
/// forced flush behind an in-flight write, and retaining failed snapshots for retry. Keeping that
/// policy here makes persistence independently testable and prevents `AppViewModel` from becoming
/// the second persistence implementation.
///
/// Durability (KRMA-1320): before the worker attempts a snapshot's canonical save it persists a
/// recoverable intent (`EditPersistenceIntent`) carrying the asset ID, the operation ID, and the
/// expected base revision the document was derived from. The commit re-validates that base inside
/// the package writer lock and stamps the operation ID into the revision it writes, so:
/// - a failed save or an interrupted attempt leaves the intent on disk for replay;
/// - replay after relaunch applies the intent exactly once, or — if its operation already
///   committed before the crash — acknowledges and removes it without a second revision;
/// - an intent whose base has moved is a retained conflict, never a stale replay over the
///   newer revision.
/// Only the canonical commit acknowledges an edit: queueing, intent persistence, and in-memory
/// retention all leave the asset `pending`.
@MainActor
final class EditPersistenceCoordinator {
    private struct PendingSnapshot: Equatable {
        let document: EditDocument
        let reference: EditSourceReference
        let reportsStatus: Bool
        let force: Bool
        /// Stable across coalescing supersedes and retries of one accepted operation, so a
        /// retry after an ambiguous failure is recognised by the store as already applied.
        var operationID = UUID()
        /// The package revision the document was derived from, resolved when the intent is
        /// persisted. Nil until then (or inherited from the superseded snapshot).
        var expectedBaseRevision: UInt64?
        /// Whether `document` (not an earlier superseded one) is written in the intent file.
        var intentPersisted = false
        /// Set when a save was refused because the base moved. Sticky until the snapshot is
        /// discarded or superseded by an explicit rebase after an acknowledged save.
        var conflictMessage: String? = nil

        /// Bookkeeping fields (resolved base, intent state, conflict) do not make a snapshot a
        /// different accepted edit; the document and operation identity do.
        static func == (lhs: PendingSnapshot, rhs: PendingSnapshot) -> Bool {
            lhs.document == rhs.document && lhs.reference == rhs.reference
                && lhs.reportsStatus == rhs.reportsStatus && lhs.force == rhs.force
                && lhs.operationID == rhs.operationID
        }
    }

    private static let checkpoint: Duration = .milliseconds(250)

    /// Suspends between checkpoint writes; returns early when the worker is cancelled.
    typealias CheckpointWait = @Sendable () async -> Void

    let store: EditDocumentStore
    private let waitForCheckpoint: CheckpointWait
    private var task: Task<PersistenceFlushResult, Never>?
    private var generation = 0
    private var pending: [PhotoAssetID: PendingSnapshot] = [:]
    private var peakPending = 0
    private var lastFailureMessage: String?
    private var recoveryTask: Task<(report: EditIntentReplayReport, bound: Bool), Never>?
    private var recoveryCompleted = false
    private var lastRecoveryReport = EditIntentReplayReport()
    /// Recovery conflicts retained from the last replay pass, by editor asset ID where known.
    private var retainedConflicts: [EditIntentConflict] = []
    /// Assets whose saves are parked, with the workers waiting on each.
    private var holds: [PhotoAssetID: [CheckedContinuation<Void, Never>]] = [:]

    /// Lifecycle admission (KRMA-1324): while the app is backgrounded or writer ownership
    /// is unverified, accepted snapshots are still recorded by `enqueue` — an accepted edit
    /// is never dropped — but the worker does not persist intents, replay recovery, or
    /// attempt canonical saves. The background checkpoint clears the queue before this is
    /// set; clearing it on foreground return reopens the drain and retries retained work.
    var isMutationAdmissionSuspended = false

    /// Called on the main actor when a user-facing store error changes.
    var onStatusChange: ((String?) -> Void)?
    var onDurableWrite: ((EditSourceReference) -> Void)?
    /// Called on the main actor for a failed write, without making the coordinator depend on the
    /// view model's status-bar policy.
    var onFailure: ((String) -> Void)?

    /// `waitForCheckpoint` is a test seam; production keeps the real 250 ms interval.
    init(
        store: EditDocumentStore,
        waitForCheckpoint: CheckpointWait? = nil
    ) {
        self.store = store
        self.waitForCheckpoint =
            waitForCheckpoint ?? {
                try? await Task.sleep(for: EditPersistenceCoordinator.checkpoint)
            }
    }

    var pendingCount: Int { pending.count }
    var peakPendingCount: Int { peakPending }

    /// Conflicts retained by the most recent intent replay. Their intent files remain on disk;
    /// resolving one (a newer build, a repaired file, an explicit discard) happens outside this
    /// coordinator's save path.
    var intentConflicts: [EditIntentConflict] { retainedConflicts }

    /// True while any snapshot for the asset is queued, in flight, or retained after a failed
    /// save. An acknowledgement of an older snapshot leaves a newer queued one dirty.
    func isDirty(_ assetID: PhotoAssetID) -> Bool { pending[assetID] != nil }

    /// The coordinator's durable-edit state for one asset: acknowledged only when no accepted
    /// snapshot is outstanding and no recovered intent is retained in conflict for it.
    func state(for assetID: PhotoAssetID) -> EditPersistenceAssetState {
        if let snapshot = pending[assetID] {
            return snapshot.conflictMessage == nil ? .pending : .conflict
        }
        if retainedConflicts.contains(where: { $0.editorAssetID == assetID }) {
            return .conflict
        }
        return .acknowledged
    }

    /// Drain this asset, then park its later saves until `release`. Snapshots are still accepted
    /// while held; a worker that reaches one waits, so `flush()` cannot report it saved early.
    /// Returns `false`, holding nothing, if the drain fails. Holds do not nest.
    func hold(_ assetID: PhotoAssetID) async -> Bool {
        repeat {
            guard await flush() == .success else { return false }
            // No suspension between this check and the hold, so no save of the asset is in flight.
        } while pending[assetID] != nil
        holds[assetID] = []
        return true
    }

    func release(_ assetID: PhotoAssetID) {
        holds.removeValue(forKey: assetID)?.forEach { $0.resume() }
    }

    /// Queue the newest value for an asset. The latest snapshot wins, while a force request (used
    /// for multi-photo paste and termination) is sticky until its snapshot is durable.
    ///
    /// A superseding snapshot inherits the operation ID and expected base of the snapshot it
    /// replaces — it is the same accepted operation with a newer document — but never its
    /// persisted-intent flag: the intent file still holds the older document until the worker
    /// re-persists this one, and a crash must not replay the superseded value.
    func enqueue(
        _ document: EditDocument,
        for reference: EditSourceReference,
        reportsStatus: Bool,
        force: Bool = false
    ) {
        let assetID = reference.assetID
        let prior = pending[assetID]
        pending[assetID] = PendingSnapshot(
            document: document,
            reference: reference,
            reportsStatus: reportsStatus || (prior?.reportsStatus ?? false),
            force: force || (prior?.force ?? false),
            operationID: prior?.operationID ?? UUID(),
            expectedBaseRevision: prior?.expectedBaseRevision,
            intentPersisted: false,
            conflictMessage: prior?.conflictMessage
        )
        peakPending = max(peakPending, pending.count)

        guard task == nil || force else { return }
        let previous = task
        if force { previous?.cancel() }
        startWorker(force: force, after: previous)
    }

    private func startWorker(
        force: Bool,
        after previous: Task<PersistenceFlushResult, Never>?
    ) {
        generation &+= 1
        let workerGeneration = generation
        task = Task { [weak self] in
            _ = await previous?.value
            guard let self else { return .cancelled }
            if !force { await self.waitForCheckpoint() }
            return await self.drain(generation: workerGeneration)
        }
    }

    /// Replays persisted edit intents once the store is bound to a package, before any new save
    /// is attempted. Safe to call repeatedly and concurrently: concurrent callers share one pass,
    /// later callers get the completed report. An unbound store reports no intents without
    /// consuming the pass, so binding later still recovers.
    @discardableResult
    func recoverPersistedIntents() async -> EditIntentReplayReport {
        if recoveryCompleted { return lastRecoveryReport }
        if let recoveryTask { return await recoveryTask.value.report }
        // The bound check lives inside the shared pass: checking it before creating the task
        // would let two concurrent callers (library bind and the first drain) each start a
        // replay. An unbound pass reports nothing and does not consume the one recovery.
        let pass = Task { [weak self] () -> (report: EditIntentReplayReport, bound: Bool) in
            guard let self, await self.store.isBoundToPackage else {
                return (EditIntentReplayReport(), false)
            }
            return (await self.store.replayPersistedEditIntents(), true)
        }
        recoveryTask = pass
        let (report, bound) = await pass.value
        recoveryTask = nil
        guard bound, !recoveryCompleted else { return lastRecoveryReport }
        recoveryCompleted = true
        lastRecoveryReport = report
        retainedConflicts = report.conflicts
        let resolvedAny =
            !report.replayedOperationIDs.isEmpty || !report.alreadyAppliedOperationIDs.isEmpty
        if !report.conflicts.isEmpty {
            let message =
                "Recovered edit intent conflict: \(report.conflicts.count) pending edit(s) could not be replayed without overwriting newer saved work and were kept for review."
            lastFailureMessage = message
            onStatusChange?(message)
            onFailure?(message)
        } else if resolvedAny {
            onStatusChange?(nil)
        }
        return report
    }

    /// Persist the snapshot's intent (resolving its expected base on first attempt), reporting
    /// failure without acknowledging anything. Returns the updated snapshot to save.
    private func persistIntent(for assetID: PhotoAssetID, snapshot: PendingSnapshot) async throws
        -> PendingSnapshot
    {
        // An unbound store has no durability authority: fail the attempt (retaining the
        // snapshot unpersisted) rather than recording a base revision that was never read
        // from the package and is not actually recoverable.
        guard await store.isBoundToPackage else {
            throw EditDocumentStore.StoreError.cannotWrite("the library is still opening")
        }
        var snapshot = snapshot
        let intent = try await store.persistEditIntent(
            snapshot.document, for: snapshot.reference,
            operationID: snapshot.operationID,
            expectedBaseRevision: snapshot.expectedBaseRevision)
        snapshot.expectedBaseRevision = intent.expectedBaseRevision
        snapshot.intentPersisted = true
        if var current = pending[assetID], current.operationID == snapshot.operationID {
            current.expectedBaseRevision = intent.expectedBaseRevision
            // Only the document actually written to the intent file counts as persisted; a
            // superseding document enqueued during the await still needs its own persist.
            current.intentPersisted = current.document == snapshot.document
            pending[assetID] = current
        }
        return snapshot
    }

    private func markConflict(_ assetID: PhotoAssetID, message: String) {
        pending[assetID]?.conflictMessage = message
        lastFailureMessage = message
        onStatusChange?(message)
        onFailure?(message)
    }

    private func reportFailure(_ message: String, reportsStatus: Bool) {
        lastFailureMessage = message
        if reportsStatus { onStatusChange?(message) }
        onFailure?(message)
    }

    private func drain(generation workerGeneration: Int) async -> PersistenceFlushResult {
        defer {
            if generation == workerGeneration { task = nil }
        }

        // Suspended admission neither replays intents nor saves: both write canonical
        // revisions, and ownership is exactly what a backgrounding or unverified foreground
        // return has not yet established. Snapshots stay pending and retry on reopening.
        guard !isMutationAdmissionSuspended else {
            return .failure(lastFailureMessage ?? "Saving is paused until the library writer is verified.")
        }

        // Replay precedes every save this process attempts, so a stale intent can never be
        // applied after (or instead of) a newer live edit, and a live edit's base is resolved
        // against the replayed package state.
        _ = await recoverPersistedIntents()

        while let assetID = pending.keys.sorted(by: { $0.description < $1.description }).first,
            let snapshot = pending[assetID]
        {
            guard !Task.isCancelled else { return .cancelled }
            if holds[assetID] != nil {
                await withCheckedContinuation { holds[assetID]?.append($0) }
                continue
            }
            if let conflictMessage = snapshot.conflictMessage {
                return .failure(conflictMessage)
            }
            do {
                // 1. The accepted intent reaches disk before the canonical save is attempted.
                //    A persistence failure (disk full, protection) retains the in-memory
                //    snapshot as pending and acknowledges nothing.
                let intentSnapshot =
                    snapshot.intentPersisted
                    ? snapshot
                    : try await persistIntent(for: assetID, snapshot: snapshot)
                guard !Task.isCancelled else { return .cancelled }

                // 2. The canonical commit — base-fenced and operation-stamped — is the only
                //    acknowledgement.
                let committedRevision = try await store.saveAcknowledged(
                    intentSnapshot.document, for: intentSnapshot.reference,
                    expectedBaseRevision: intentSnapshot.expectedBaseRevision ?? 0,
                    operationID: intentSnapshot.operationID)

                if pending[assetID] == intentSnapshot {
                    pending.removeValue(forKey: assetID)
                    // The intent has done its job. A removal failure leaves it behind, where
                    // replay recognises the applied operation and cleans up; it never fails an
                    // acknowledgement the canonical commit already earned.
                    try? await store.discardEditIntent(
                        for: intentSnapshot.reference.portableAssetID)
                    retainedConflicts.removeAll { $0.editorAssetID == assetID }
                } else if var newer = pending[assetID] {
                    // A newer snapshot superseded this one while the save was in flight. It is a
                    // new operation on top of the revision just acknowledged: fresh operation
                    // ID, the committed revision as its expected base, intent not yet persisted.
                    newer.operationID = UUID()
                    newer.expectedBaseRevision = committedRevision
                    newer.intentPersisted = false
                    newer.conflictMessage = nil
                    pending[assetID] = newer
                }
                onDurableWrite?(intentSnapshot.reference)
                if intentSnapshot.reportsStatus {
                    lastFailureMessage = nil
                    onStatusChange?(nil)
                }
            } catch is CancellationError {
                return .cancelled
            } catch let error as EditDocumentStore.StoreError {
                if case .conflictingBase = error {
                    // The base moved under this accepted edit. Retain the snapshot and its
                    // intent as a visible conflict; never retry into an overwrite.
                    markConflict(assetID, message: error.localizedDescription)
                    return .failure(error.localizedDescription)
                }
                reportFailure(error.localizedDescription, reportsStatus: snapshot.reportsStatus)
                return .failure(error.localizedDescription)
            } catch {
                let message = error.localizedDescription
                reportFailure(message, reportsStatus: snapshot.reportsStatus)
                // Keep the snapshot dirty. A later edit or termination flush retries it rather than
                // presenting a durable state that never reached disk.
                return .failure(message)
            }
            if !snapshot.force, !pending.isEmpty {
                await waitForCheckpoint()
            }
        }
        return Task.isCancelled ? .cancelled : .success
    }

    /// Replace a checkpoint worker with a serialized, immediate worker. The old worker is awaited
    /// by the replacement so an already-started actor write cannot be orphaned.
    func requestFlush() {
        guard !pending.isEmpty else { return }
        let previous = task
        previous?.cancel()
        startWorker(force: true, after: previous)
    }

    /// Wait until all queued snapshots are durable or return the actionable failure.
    func flush() async -> PersistenceFlushResult {
        guard !Task.isCancelled else { return .cancelled }
        // Recovery is part of draining: a flush is also the moment a relaunched process proves
        // no persisted intent is stranded. With nothing pending this still runs recovery (when
        // bound) but does not turn a retained recovery conflict into a quit failure — the
        // intent stays on disk, recoverable, and the conflict is reported through status.
        if pending.isEmpty, !isMutationAdmissionSuspended { _ = await recoverPersistedIntents() }
        requestFlush()
        while let current = task {
            let result = await current.value
            if Task.isCancelled { return .cancelled }

            // A concurrent forced flush may have replaced the worker we just awaited. Internal
            // cancellation is not the final result while dirty snapshots remain.
            if task != nil, !pending.isEmpty { continue }
            if result == .cancelled, pending.isEmpty { return .success }
            return result
        }

        return pending.isEmpty
            ? .success
            : .failure(lastFailureMessage ?? "Could not save pending edit records")
    }

    /// Abandon snapshots only after the user explicitly chose Quit Without Saving. Their intent
    /// files are removed with them: discarding means the edits must not resurrect on relaunch.
    func discard() async {
        let current = task
        current?.cancel()
        let abandoned = pending
        pending.removeAll()
        retainedConflicts.removeAll { conflict in
            guard let editorAssetID = conflict.editorAssetID else { return false }
            return abandoned[editorAssetID] != nil
        }
        if let current { _ = await current.value }
        for snapshot in abandoned.values {
            try? await store.discardEditIntent(for: snapshot.reference.portableAssetID)
        }
    }
}
