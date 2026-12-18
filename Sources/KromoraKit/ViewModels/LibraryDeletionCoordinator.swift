import Foundation

/// Cross-feature cleanup a deletion fans out to. The root implements it with the stores it owns;
/// the coordinator never sees `AppViewModel`.
@MainActor
protocol LibraryDeletionCleanupDestination: AnyObject {
    var activeDeletionAssetID: PhotoAssetID? { get }
    func removeEditedThumbnails(for assetIDs: Set<PhotoAssetID>)
    func removeThumbnailFrames(for assetIDs: Set<PortablePhotoAssetID>)
    func removeEditorSessions(for assetIDs: Set<PhotoAssetID>)
    func syncPortableSelectionAfterDeletion()
    func invalidatePreviewIdentities(_ identities: Set<PortablePhotoIdentity>) async
    func invalidateRenderCaches() async
}

/// What the root applies to the active photo after a deletion.
enum LibraryDeletionActivePhotoAction: Equatable, Sendable {
    case none
    case openSelection
    case clearSource
}

/// What the root presents after a deletion.
enum LibraryDeletionMessage: Equatable, Sendable {
    case none
    case status(String)
    case error(String)
}

struct LibraryDeletionOutcome: Equatable, Sendable {
    let result: LibraryDeletionResult
    let activePhoto: LibraryDeletionActivePhotoAction
    let message: LibraryDeletionMessage
}

/// Owns library deletion: the destructive half (flush edits, then per photo: the package tombstone
/// that decides membership, best-effort cache cleanup, and the edit-record removal) and the cleanup
/// fan-out after it. The active-photo decision and messaging are returned as values to the root.
@MainActor
final class LibraryDeletionCoordinator {
    weak var destination: (any LibraryDeletionCleanupDestination)?
    private let collection: ImageCollection
    private let persistence: EditPersistenceCoordinator
    private let editStore: EditDocumentStore
    private let photoAnalysis: PhotoAnalysisCoordinator
    private var portableLibrary: PortableLibrarySession?
    private let persistenceIdentity: (ImageCollection.Item) -> PortablePhotoIdentity?
    private let allowsUnregisteredSourceDeletion: Bool
    private var inFlightIDs: Set<PhotoAssetID> = []

    /// True while a deletion batch is running; the root rejects overlapping requests.
    var isDeleting: Bool { !inFlightIDs.isEmpty }

    init(
        collection: ImageCollection,
        persistence: EditPersistenceCoordinator,
        editStore: EditDocumentStore,
        photoAnalysis: PhotoAnalysisCoordinator,
        portableLibrary: PortableLibrarySession?,
        persistenceIdentity: @escaping (ImageCollection.Item) -> PortablePhotoIdentity?,
        allowsUnregisteredSourceDeletion: Bool = false
    ) {
        self.collection = collection
        self.persistence = persistence
        self.editStore = editStore
        self.photoAnalysis = photoAnalysis
        self.portableLibrary = portableLibrary
        self.persistenceIdentity = persistenceIdentity
        self.allowsUnregisteredSourceDeletion = allowsUnregisteredSourceDeletion
    }

    /// Supplies the opened session to a coordinator composed before the package was open.
    func bind(portableLibrary: PortableLibrarySession) { self.portableLibrary = portableLibrary }

    /// Delete, then clean up dependent state in a fixed order: per-asset stores and sessions,
    /// collection removal, then awaited preview/render cache invalidation before the caller
    /// decides what to do with the active photo.
    func deleteAndCleanUp(
        _ candidates: [ImageCollection.DeletionCandidate]
    ) async -> LibraryDeletionOutcome {
        let loadedItems = loadedItemsByID()
        let identitiesByID: [PhotoAssetID: PortablePhotoIdentity] = Dictionary(
            uniqueKeysWithValues: candidates.compactMap { candidate in
                guard let identity = identity(of: candidate, loadedItems: loadedItems) else {
                    return nil
                }
                return (candidate.id, identity)
            }
        )
        let result = await delete(candidates)
        guard !result.deletedIDs.isEmpty else {
            return LibraryDeletionOutcome(
                result: result,
                activePhoto: .none,
                message: result.failures.first.map { .error($0) } ?? .none
            )
        }

        let deletedSet = Set(result.deletedIDs)
        destination?.removeEditedThumbnails(for: deletedSet)
        destination?.removeThumbnailFrames(
            for: Set(deletedSet.map { PortablePhotoAssetID.compatibility(from: $0) })
        )
        // Deletion is the lifecycle boundary for editor sessions, so removed photos cannot leave
        // their undo snapshots retained.
        destination?.removeEditorSessions(for: deletedSet)
        _ = collection.removeItems(with: deletedSet)
        if collection.isPortableWindowed {
            // Query controller already dropped tombstones via index delta; mirror the single
            // authority back into the window adapter so selection never points at a deleted ID.
            destination?.syncPortableSelectionAfterDeletion()
        }
        await destination?.invalidatePreviewIdentities(
            Set(result.deletedIDs.compactMap { identitiesByID[$0] })
        )
        await destination?.invalidateRenderCaches()

        var activePhoto = LibraryDeletionActivePhotoAction.none
        if let active = destination?.activeDeletionAssetID, deletedSet.contains(active) {
            activePhoto = collection.selectedItem != nil ? .openSelection : .clearSource
        }

        let message: LibraryDeletionMessage
        if !result.failures.isEmpty {
            message = .error(
                "Removed \(result.deletedIDs.count) photo(s), but some photos could not be removed: "
                    + result.failures.joined(separator: " ")
            )
        } else {
            message = .status(
                result.deletedIDs.count == 1
                    ? "Photo removed from Library"
                    : "Removed \(result.deletedIDs.count) photos from Library"
            )
        }
        return LibraryDeletionOutcome(result: result, activePhoto: activePhoto, message: message)
    }

    func delete(_ candidates: [ImageCollection.DeletionCandidate]) async -> LibraryDeletionResult {
        guard !candidates.isEmpty else {
            return LibraryDeletionResult(deletedIDs: [], failures: [])
        }
        let ids = Set(candidates.map(\.id))
        // PortableLibrarySession serializes removals through one replaceable scheduler job ID.
        // Letting a disjoint batch enter would cancel the active job and could report a committed
        // tombstone as a failure, so keep the entire deletion workflow single-flight.
        guard !isDeleting else {
            return LibraryDeletionResult(
                deletedIDs: [],
                failures: ["A photo removal is already in progress."]
            )
        }
        inFlightIDs.formUnion(ids)
        defer { inFlightIDs.subtract(ids) }

        let flushResult = await persistence.flush()
        guard flushResult.succeeded else {
            let detail: String
            if case .failure(let message) = flushResult {
                detail = message
            } else {
                detail = "pending edits were not saved"
            }
            return LibraryDeletionResult(
                deletedIDs: [],
                failures: ["Could not remove photos because their edits could not be saved: \(detail)"]
            )
        }

        var deletedIDs: [PhotoAssetID] = []
        var failures: [String] = []
        guard let portableLibrary else {
            return LibraryDeletionResult(
                deletedIDs: [],
                failures: ["Could not remove photos because the library package is unavailable."]
            )
        }
        let loadedItems = loadedItemsByID()
        var pending = PendingRemovals()
        for candidate in candidates {
            // Cancellation is observed only between photos, never inside a package transaction.
            // Every tombstone committed so far is still published below, and each photo not yet
            // started keeps a per-photo outcome.
            guard !Task.isCancelled else {
                failures.append(
                    "Not removed, because the removal was cancelled: \(candidate.displayName)"
                )
                continue
            }
            guard let identity = identity(of: candidate, loadedItems: loadedItems) else { continue }
            do {
                do {
                    try await portableLibrary.commitRemovalOffMain(identity.assetID)
                    pending.tombstones.append(identity.assetID)
                } catch PortablePackageTrashError.alreadyRemoved {
                    // Membership is already tombstoned by an earlier, partially completed removal.
                    // Removal is idempotent: publish that tombstone and finish the edit-record
                    // cleanup so the item leaves the grid instead of failing on every retry.
                    pending.tombstones.append(identity.assetID)
                } catch let error as PortablePackageTrashError
                    where allowsUnregisteredSourceDeletion && isAssetNotFound(error)
                {
                    // Tests and headless clients can inject a legacy/current-folder projection
                    // while the package session remains a separate, empty package. In that
                    // compatibility boundary there is no package membership to tombstone: remove
                    // only the caller-owned edit record and leave the referenced source untouched.
                }
                // The tombstone is the removal's truth, so the rebuildable caches are cleaned only
                // after it commits. A cache failure is logged inside `removeCaches` and never fails
                // the removal, and a failed tombstone above never evicts them.
                await photoAnalysis.removeCaches(for: identity.assetID)
                try await editStore.delete(
                    for: EditSourceReference(
                        assetID: candidate.id,
                        portableIdentity: identity,
                        url: candidate.url
                    )
                )
                deletedIDs.append(candidate.id)
                pending.rows.append(candidate.id)
            } catch {
                failures.append(
                    "Could not remove \(candidate.displayName): " + error.localizedDescription
                )
            }
            if pending.count >= Self.publicationBatchSize {
                await publish(&pending, to: portableLibrary)
            }
        }
        await publish(&pending, to: portableLibrary)
        return LibraryDeletionResult(deletedIDs: deletedIDs, failures: failures)
    }

    /// Publishes pending removals in one projection replacement, then drops their loaded rows in
    /// one collection update. Committed tombstones always reach the projection, even when the
    /// photo's edit-record cleanup failed, because the package has already removed them.
    private func publish(
        _ pending: inout PendingRemovals, to portableLibrary: PortableLibrarySession
    ) async {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = PendingRemovals()
        await portableLibrary.publishRemovals(batch.tombstones)
        if !batch.rows.isEmpty {
            _ = collection.removeItems(with: Set(batch.rows))
        }
    }

    /// Removals a batch has committed or finished but not yet published.
    private struct PendingRemovals {
        /// Assets whose package tombstone is committed; the projection must drop them.
        var tombstones: [PortablePhotoAssetID] = []
        /// Photos whose removal fully succeeded; their loaded rows leave the collection.
        var rows: [PhotoAssetID] = []

        var isEmpty: Bool { tombstones.isEmpty && rows.isEmpty }
        var count: Int { max(tombstones.count, rows.count) }
    }

    /// Projection and loaded-row updates are published once per this many photos.
    static let publicationBatchSize = 32

    private func loadedItemsByID() -> [PhotoAssetID: ImageCollection.Item] {
        Dictionary(
            collection.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
    }

    /// A loaded row's identity, or the one the candidate carries when its row is not loaded.
    private func identity(
        of candidate: ImageCollection.DeletionCandidate,
        loadedItems: [PhotoAssetID: ImageCollection.Item]
    ) -> PortablePhotoIdentity? {
        if let item = loadedItems[candidate.id] {
            return persistenceIdentity(item)
        }
        return candidate.portableIdentity
    }

    private func isAssetNotFound(_ error: PortablePackageTrashError) -> Bool {
        if case .assetNotFound = error { return true }
        return false
    }
}
