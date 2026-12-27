import Foundation

private struct ContextMenuStoredEditsUnavailable: LocalizedError {
    let status: EditDocumentStore.Status

    var errorDescription: String? {
        switch status {
        case .ready, .relinked:
            nil
        case .opening:
            "The library is still opening."
        case .corrupt(let detail):
            "Could not read this photo's saved edits (\(detail))."
        case .packageFailure(let detail):
            "Could not read this photo's saved edits from the library (\(detail))."
        case .writeFailure(let detail):
            "Could not verify this photo's saved edits (\(detail))."
        }
    }
}

/// Virtual-copy entry points: the history section copies the open photo, the Library context menu
/// copies the photo under the pointer. `EditHistoryCoordinator` owns the sequence.
extension AppViewModel {
    /// Copies the open photo. `reportFailure` replaces the history section's failure report for
    /// entry points that are not on that surface.
    func createVirtualCopy(reportFailure: (@MainActor (String) -> Void)? = nil) {
        guard let portableLibrary, let reference = activeSourceReference,
              (try? portableLibrary.package.readAssetRecord(for: reference.portableAssetID)) != nil else {
            statusMessage = "Virtual copies are available for photos in a Kromora library"
            return
        }
        editHistory.createVirtualCopy(
            of: reference,
            makeCopy: { try await portableLibrary.historyVirtualCopy(of: reference.portableAssetID) },
            discardCopy: { _ = try portableLibrary.removeFromLibrary($0.assetID) },
            reportFailure: reportFailure,
            didCreate: { [weak self] copy in
                guard let self else { return }
                try await self.libraryBrowsingCoordinator.reloadPortableCollectionPrepared()
                self.statusMessage = "Created virtual copy ‘\(copy.displayName)’"
                self.libraryBrowsingCoordinator.openPortableAsset(copy.assetID)
            }
        )
    }

    /// Duplicates the photo under the pointer. The open photo uses its live document; any other
    /// photo is copied from its durable edit, and the library is reloaded without opening the copy.
    func createVirtualCopy(of item: ImageCollection.Item) {
        guard let portableLibrary else {
            statusMessage = "Virtual copies are available for photos in a Kromora library"
            return
        }
        let reference = EditSourceReference(
            assetID: item.id, portableIdentity: item.asset.source.portableIdentity, url: item.url)
        if reference == activeSourceReference {
            createVirtualCopy(reportFailure: gridCopyFailureReporter)
            return
        }
        editHistory.createVirtualCopy(
            of: reference,
            storedDocument: { [editStore] in
                let result = await editStore.load(for: reference)
                switch result.status {
                case .ready, .relinked:
                    return result.document
                default:
                    throw ContextMenuStoredEditsUnavailable(status: result.status)
                }
            },
            makeCopy: { try await portableLibrary.historyVirtualCopy(of: reference.portableAssetID) },
            discardCopy: { _ = try portableLibrary.removeFromLibrary($0.assetID) },
            reportFailure: gridCopyFailureReporter,
            didCreate: { [weak self] copy in
                guard let self else { return }
                try await self.libraryBrowsingCoordinator.reloadPortableCollectionPrepared()
                self.statusMessage = "Created virtual copy ‘\(copy.displayName)’"
            }
        )
    }

    /// The iOS Library grid has neither the history section nor a status bar, so a failed copy
    /// goes to the root alert. The Mac keeps reporting in the status bar.
    private var gridCopyFailureReporter: (@MainActor (String) -> Void)? {
        #if os(iOS)
        { [weak self] in self?.presentError($0) }
        #else
        nil
        #endif
    }
}

extension PortableLibrarySession {
    /// A new package copy of `sourceID`, described the way the history coordinator needs it.
    fileprivate func historyVirtualCopy(
        of sourceID: PortablePhotoAssetID
    ) async throws -> EditHistoryCoordinator.VirtualCopy {
        let copy = try await createVirtualCopy(of: sourceID)
        return .init(
            sourceReference: EditSourceReference(
                portableIdentity: copy.identity,
                assetID: PhotoAssetID(rawValue: "portable:\(copy.assetID.raw)")
            ),
            displayName: copy.displayName,
            assetID: copy.assetID
        )
    }
}
