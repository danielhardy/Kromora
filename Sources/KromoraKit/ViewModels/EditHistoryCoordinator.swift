import Foundation
import Observation

/// The package edit-history operations the coordinator needs. `EditDocumentStore` conforms; tests
/// supply a fake.
protocol EditHistoryStore: Sendable {
    /// History and the selected revision from one read, so the pair describes a single moment.
    func historySnapshot(for source: EditSourceReference) async throws -> PortablePackageEditHistorySnapshot
    func currentRevision(for source: EditSourceReference) async throws -> UInt64
    func selectRevision(_ revision: UInt64, for source: EditSourceReference) async throws
    func saveSnapshot(_ document: EditDocument, named name: String, for source: EditSourceReference) async throws
    func save(_ document: EditDocument, for source: EditSourceReference) async throws
    /// The first edit of a virtual copy created from `source`; the copy pins the source's Look.
    func saveVirtualCopy(
        _ document: EditDocument,
        for copy: EditSourceReference,
        copiedFrom source: EditSourceReference
    ) async throws
}

extension EditDocumentStore: EditHistoryStore {}

/// The edits could not be saved and the copy could not be removed either.
private struct UnremovedVirtualCopy: LocalizedError {
    let name: String
    let reason: String
    var errorDescription: String? {
        "its edits could not be saved (\(reason)), and ‘\(name)’ remains in the library without them"
    }
}

/// Main-actor owner of the durable (package-backed) edit history of the active photo and of the
/// store I/O that browses, restores, snapshots and branches it.
///
/// Every async store call is fenced: its result is applied only if the active source reference is
/// still the one it was issued for. Refreshes carry a generation as well; a newer refresh, a write
/// reaching the store, or a cleared source supersedes every older refresh, success or failure, and
/// a refresh publishes history and current revision as one store snapshot. Restores and snapshots
/// run one at a time in call order, so completion order never decides which command wins. Writes
/// (restore, snapshot, virtual copy) first end the open undo gesture and wait for the persistence
/// flush, so the package sees the latest document.
/// `AppViewModel` stays the sole owner of the published `EditDocument`; it supplies narrow closures
/// and applies the restored document itself. The coordinator never holds the view model.
@MainActor
@Observable
final class EditHistoryCoordinator {

    /// The root's side of the boundary.
    struct Environment {
        var activeSourceReference: @MainActor () -> EditSourceReference?
        var currentDocument: @MainActor () -> EditDocument
        var endUndoGrouping: @MainActor () -> Void
        /// Wait for pending edits to reach the package. `false` aborts the operation silently; the
        /// persistence coordinator reports its own failure.
        var flushPersistence: @MainActor () async -> Bool
        /// Flush pending edits, then park later saves of this photo until `releasePersistence`, so
        /// nothing commits against a revision pointer that is being moved. `false` holds nothing.
        var holdPersistence: @MainActor (EditSourceReference) async -> Bool
        /// Resume the parked saves. Safe to call without a hold.
        var releasePersistence: @MainActor (EditSourceReference) -> Void = { _ in }
        /// Whether an accepted edit of this photo has not reached the package yet.
        var hasPendingEdit: @MainActor (EditSourceReference) -> Bool = { _ in false }
        /// Requeue the latest live document after a durable selection raced a newer edit.
        var persistCurrentDocument: @MainActor () -> Void = {}
        var isDurableNavigationCurrent:
            @MainActor (UInt64, EditorDocumentCoordinator.DurableNavigationDirection) -> Bool = {
                _, _ in true
            }
        /// Move the in-memory session and document to a restored revision. The revision pair records
        /// the durable link carried by the resident undo entry.
        var adoptRestoredRevision:
            @MainActor (
                _ document: EditDocument, _ currentDocument: EditDocument,
                _ previousRevision: UInt64, _ restoredRevision: UInt64
            ) -> Void
        var adoptNavigatedRevision:
            @MainActor (
                _ document: EditDocument,
                _ direction: EditorDocumentCoordinator.DurableNavigationDirection
            ) -> Void
        /// Undo or redo from the resident document because the linked revision no longer exists.
        var navigateWithoutRevision:
            @MainActor (EditorDocumentCoordinator.DurableNavigationDirection) -> Void = { _ in }
        var reportStatus: @MainActor (String) -> Void
    }

    /// A virtual copy the root has created in the package, ready to receive the current edits.
    struct VirtualCopy {
        let sourceReference: EditSourceReference
        let displayName: String
        let assetID: PortablePhotoAssetID
    }

    private(set) var history: [PortablePackageEditRevision] = []
    private(set) var currentRevision: UInt64 = 0

    /// True while a virtual copy is being written; a second request is rejected until it clears.
    private(set) var isCreatingVirtualCopy = false

    private struct Failure {
        let reference: EditSourceReference
        let message: String
    }
    private var failure: Failure?

    /// The last restore, snapshot or virtual-copy failure, for surfaces that have no status bar. It belongs to the
    /// photo it happened on and never follows the selection to another one.
    var failureMessage: String? {
        guard let failure, failure.reference == environment.activeSourceReference() else { return nil }
        return failure.message
    }

    func dismissFailure() {
        failure = nil
    }

    @ObservationIgnored private let store: any EditHistoryStore
    @ObservationIgnored private let environment: Environment

    init(store: any EditHistoryStore, environment: Environment) {
        self.store = store
        self.environment = environment
    }

    @ObservationIgnored private var isShutDown = false
    private struct Operation {
        let task: Task<Void, Never>
        let cancelOnShutdown: Bool
    }
    private var operations: [UInt64: Operation] = [:]
    private var nextOperationID: UInt64 = 0

    /// Bumped by every refresh, clear, and write that reaches the store; a refresh publishes only
    /// while its own generation is still the latest.
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    /// The most recently accepted restore or snapshot; the next one starts only after it finishes.
    @ObservationIgnored private var writeTail: Task<Void, Never>?

    private func clear() {
        refreshGeneration &+= 1
        history = []
        currentRevision = 0
    }

    private func isCurrent(_ reference: EditSourceReference, generation: UInt64) -> Bool {
        isCurrent(reference) && generation == refreshGeneration
    }

    /// Own a conflicting write (restore or snapshot) that runs after every earlier one has finished.
    private func spawnWrite(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        let previous = writeTail
        let task = spawn {
            await previous?.value
            await body()
        }
        writeTail = task
        return task
    }

    /// Publication fence: the lifecycle is live and the active photo is still the one the operation
    /// was issued for.
    private func isCurrent(_ reference: EditSourceReference) -> Bool {
        !isShutDown && environment.activeSourceReference() == reference
    }

    /// Own `body` until it finishes. Rejected once shutdown has begun, so no operation (nested
    /// refreshes included) can start behind the barrier.
    private func spawn(
        cancelOnShutdown: Bool = false,
        _ body: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard !isShutDown else { return nil }
        nextOperationID &+= 1
        let id = nextOperationID
        let task = Task { [weak self] in
            await body()
            self?.operations[id] = nil
        }
        operations[id] = Operation(task: task, cancelOnShutdown: cancelOnShutdown)
        return task
    }

    /// Flush pending edits ahead of a restore or snapshot. The persistence coordinator reports its own
    /// failure; this also records that the history command did not run.
    private func flush(for reference: EditSourceReference, abandoning message: String) async -> Bool {
        if await environment.flushPersistence() { return true }
        if isCurrent(reference) { failure = Failure(reference: reference, message: message) }
        return false
    }

    private static let unsavedNavigationMessage =
        "Could not navigate edit history: pending edits could not be saved"

    /// Flush and park saves ahead of a revision selection; the caller releases.
    private func hold(_ reference: EditSourceReference) async -> Bool {
        if await environment.holdPersistence(reference) { return true }
        if isCurrent(reference) {
            failure = Failure(reference: reference, message: Self.unsavedNavigationMessage)
        }
        return false
    }

    /// Whether the photo is still selected and unedited since `document` was captured.
    private func isUndisturbed(_ reference: EditSourceReference, document: EditDocument) -> Bool {
        environment.activeSourceReference() == reference && environment.currentDocument() == document
            && !environment.hasPendingEdit(reference)
    }

    /// Select `revision` while the photo's saves are parked. An edit or photo switch made during
    /// the selection wins: the pointer goes back to `previousRevision` before the parked edit is
    /// saved, so it neither prunes later revisions nor leaves the stored document behind the
    /// resident one. Returns `true` when the selection stands.
    private func select(
        _ revision: UInt64, replacing previousRevision: UInt64,
        for reference: EditSourceReference, document: EditDocument
    ) async throws -> Bool {
        try await store.selectRevision(revision, for: reference)
        if isUndisturbed(reference, document: document) { return true }
        do {
            try await store.selectRevision(previousRevision, for: reference)
        } catch {
            // Reported even after a photo switch: the stored pointer is now ahead of the session.
            report("Could not navigate edit history: \(error.localizedDescription)", for: reference)
            return false
        }
        environment.releasePersistence(reference)
        if environment.activeSourceReference() == reference { environment.persistCurrentDocument() }
        _ = await environment.flushPersistence()
        refresh()
        return false
    }

    private func report(_ message: String, for reference: EditSourceReference) {
        failure = Failure(reference: reference, message: message)
        environment.reportStatus(message)
    }

    /// Stop publishing and reject new work, synchronously. Obsolete reads are cancelled; accepted
    /// restore/snapshot/copy writes keep running so they settle before the package lease goes.
    func beginShutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        for operation in operations.values where operation.cancelOnShutdown {
            operation.task.cancel()
        }
    }

    /// Idempotent barrier: returns once every owned operation, including cancellation-oblivious
    /// store calls, has finished. Call while the store, persistence and package lease are usable.
    func shutdown() async {
        beginShutdown()
        while let operation = operations.values.first { await operation.task.value }
    }

    /// Reload the active photo's history. Clears it when no photo is active or the read fails.
    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard !isShutDown else { return nil }
        guard let reference = environment.activeSourceReference() else {
            clear()
            return nil
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        return spawn(cancelOnShutdown: true) { [self, store] in
            do {
                let snapshot = try await store.historySnapshot(for: reference)
                guard isCurrent(reference, generation: generation) else { return }
                history = snapshot.revisions
                currentRevision = snapshot.currentRevision
            } catch {
                guard isCurrent(reference, generation: generation) else { return }
                clear()
            }
        }
    }

    /// Navigate to a durable edit state without creating a new revision.
    @discardableResult
    func restore(_ revision: UInt64) -> Task<Void, Never>? {
        guard !isShutDown, let value = history.first(where: { $0.revision == revision }) else {
            return nil
        }
        guard revision != currentRevision else { return nil }
        environment.endUndoGrouping()
        guard let reference = environment.activeSourceReference() else { return nil }
        return spawnWrite { [self, store, environment] in
            guard revision != currentRevision else { return }
            guard await hold(reference) else { return }
            defer { environment.releasePersistence(reference) }
            let documentBeforeSelection = environment.currentDocument()
            refreshGeneration &+= 1
            do {
                // The cached history is refreshed asynchronously after each durable write, so it can
                // lag the flush above. The undo link must name the revision the package holds now.
                let previousRevision = try await store.currentRevision(for: reference)
                // An edit or photo switch since the flush wins: select nothing, so nothing branches.
                guard previousRevision != revision,
                    isUndisturbed(reference, document: documentBeforeSelection)
                else {
                    refresh()
                    return
                }
                guard try await select(
                    revision, replacing: previousRevision, for: reference,
                    document: documentBeforeSelection
                ), isCurrent(reference) else { return }
                currentRevision = revision
                environment.adoptRestoredRevision(
                    value.document, environment.currentDocument(), previousRevision, revision
                )
                refresh()
            } catch {
                guard isCurrent(reference) else { return }
                report(
                    "Could not navigate edit history: \(error.localizedDescription)", for: reference
                )
            }
        }
    }

    /// Select a revision for the undo/redo step created by a durable restore. This operation never
    /// writes a revision, and a failed selection leaves the resident timeline unchanged.
    @discardableResult
    func navigate(
        _ revision: UInt64, direction: EditorDocumentCoordinator.DurableNavigationDirection
    ) -> Task<Void, Never>? {
        guard !isShutDown, let reference = environment.activeSourceReference() else { return nil }
        return spawnWrite { [self, store, environment] in
            guard environment.isDurableNavigationCurrent(revision, direction) else { return }
            guard await hold(reference) else { return }
            defer { environment.releasePersistence(reference) }
            guard environment.isDurableNavigationCurrent(revision, direction) else { return }
            let documentBeforeSelection = environment.currentDocument()
            refreshGeneration &+= 1
            do {
                // Read the target from the package: right after a photo switch the cached list can
                // still be empty or belong to the other photo.
                let stored = try await store.historySnapshot(for: reference)
                guard isUndisturbed(reference, document: documentBeforeSelection),
                    environment.isDurableNavigationCurrent(revision, direction)
                else {
                    refresh()
                    return
                }
                guard let value = stored.revisions.first(where: { $0.revision == revision }) else {
                    environment.navigateWithoutRevision(direction)
                    refresh()
                    return
                }
                guard try await select(
                    revision, replacing: stored.currentRevision, for: reference,
                    document: documentBeforeSelection
                ), isCurrent(reference) else { return }
                currentRevision = revision
                environment.adoptNavigatedRevision(value.document, direction)
                refresh()
            } catch {
                guard isCurrent(reference) else { return }
                report("Could not navigate edit history: \(error.localizedDescription)", for: reference)
            }
        }
    }

    @discardableResult
    func saveSnapshot(named name: String) -> Task<Void, Never>? {
        guard !isShutDown, let reference = environment.activeSourceReference() else { return nil }
        environment.endUndoGrouping()
        let document = environment.currentDocument()
        return spawnWrite { [self, store, environment] in
            let abandoned = "Could not save snapshot: pending edits could not be saved"
            guard await flush(for: reference, abandoning: abandoned) else { return }
            refreshGeneration &+= 1
            do {
                try await store.saveSnapshot(document, named: name, for: reference)
                guard isCurrent(reference) else { return }
                environment.reportStatus("Saved snapshot ‘\(name)’")
                refresh()
            } catch {
                guard isCurrent(reference) else { return }
                report("Could not save snapshot: \(error.localizedDescription)", for: reference)
            }
        }
    }

    /// Flush, create the copy through `makeCopy`, give it the current edits, then hand it to
    /// `didCreate` (which reloads the collection, reports and opens it). A throw from any step is
    /// reported once. Shutdown lets an accepted copy finish writing but suppresses `didCreate`.
    /// `makeCopy` is awaited, so the copy's file I/O can run off the main actor; a request made
    /// while one is in flight returns nil. A copy whose edits cannot be saved is handed to
    /// `discardCopy`, so no partial copy stays in the library. A failure is recorded in
    /// `failureMessage` unless `reportFailure` routes it to another surface.
    @discardableResult
    func createVirtualCopy(
        of reference: EditSourceReference,
        storedDocument: (@MainActor () async throws -> EditDocument)? = nil,
        makeCopy: @escaping @MainActor () async throws -> VirtualCopy,
        discardCopy: @escaping @MainActor (VirtualCopy) async throws -> Void = { _ in },
        reportFailure: (@MainActor (String) -> Void)? = nil,
        didCreate: @escaping @MainActor (VirtualCopy) async throws -> Void
    ) -> Task<Void, Never>? {
        guard !isShutDown, !isCreatingVirtualCopy else { return nil }
        isCreatingVirtualCopy = true
        environment.endUndoGrouping()
        // A photo that is not the open one is copied from its durable edit, so the active
        // document is never mistaken for it and the active-photo fence does not apply.
        let isInactive = storedDocument != nil
        let activeDocument = environment.currentDocument()
        return spawn { [self, store, environment] in
            defer { isCreatingVirtualCopy = false }
            guard await environment.flushPersistence() else {
                // Persistence reports its own status; this says the copy did not happen.
                let message = "Could not create virtual copy: pending edits could not be saved"
                if let reportFailure {
                    reportFailure(message)
                } else {
                    failure = Failure(reference: reference, message: message)
                }
                return
            }
            if !isInactive, environment.activeSourceReference() != reference { return }
            @MainActor func isStillValid() -> Bool { isInactive ? !isShutDown : isCurrent(reference) }
            do {
                let document: EditDocument
                if let storedDocument { document = try await storedDocument() } else { document = activeDocument }
                let copy = try await makeCopy()
                do {
                    try await store.saveVirtualCopy(
                        document, for: copy.sourceReference, copiedFrom: reference
                    )
                } catch let saveError {
                    do {
                        try await discardCopy(copy)
                    } catch {
                        throw UnremovedVirtualCopy(
                            name: copy.displayName, reason: saveError.localizedDescription)
                    }
                    throw saveError
                }
                guard isStillValid() else { return }
                try await didCreate(copy)
            } catch {
                guard isStillValid() else { return }
                let message = "Could not create virtual copy: \(error.localizedDescription)"
                if let reportFailure {
                    reportFailure(message)
                } else {
                    report(message, for: reference)
                }
            }
        }
    }
}
