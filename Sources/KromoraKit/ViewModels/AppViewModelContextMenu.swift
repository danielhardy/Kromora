#if os(macOS)
import AppKit
#endif
import Foundation

// KRMA-1080: the photo context menu's target resolution and action routing. Every action delegates
// to the existing library, edit-clipboard, export, virtual-copy, and deletion owners.
extension AppViewModel {
    /// Where the context menu was opened, which decides how selection is retargeted.
    private func contextTarget(for id: PhotoAssetID) -> LibraryContextTarget {
        .resolve(
            contextID: id, selectedIDs: collection.selection.selectedIDs,
            activeID: collection.selection.activeID)
    }

    /// Menu enablement for the photo under the pointer, as it will be once the pointer's photo has
    /// become the target.
    func libraryContextMenuState(for id: PhotoAssetID) -> LibraryContextMenuState {
        let item = collection.items.first { $0.id == id }
        var state = LibraryContextMenuState(target: contextTarget(for: id))
        state.isLibraryReady = canImportIntoPortableLibrary
        state.isGrid = navigation.isGrid
        state.isExportBusy = isExporting
        state.canPaste = canPasteEdits
        state.isPackagePhoto = portableLibrary != nil && item != nil
        state.isCreatingVirtualCopy = isCreatingVirtualCopy
        return state
    }

    /// A right-click on an unselected photo makes it the sole target; one inside the selection keeps
    /// the selection. Opening a menu never opens the photo from the Library.
    func retargetLibrarySelection(toContext id: PhotoAssetID) {
        guard contextTarget(for: id).replacesSelection,
              let index = collection.items.firstIndex(where: { $0.id == id }) else { return }
        if collection.isPortableWindowed {
            selectPortableItem(at: index)
        } else {
            collection.select(at: index)
        }
    }

    /// Restores a snapshotted Library selection by stable asset ID. Used when a selection
    /// interaction is cancelled (the mobile selection mode): the user returns to exactly
    /// the selection they had before entering it.
    func restoreLibrarySelection(_ snapshot: LibrarySelectionModel) {
        libraryBrowsingCoordinator.restoreSelection(snapshot)
    }

    /// Runs a context-menu action on the photo it was opened for. The target is resolved here, at
    /// delivery time, so an action never lands on a different photo than the one the menu named.
    func performLibraryContextAction(_ action: LibraryContextAction, on id: PhotoAssetID) {
        guard let item = collection.items.first(where: { $0.id == id }) else {
            presentError("This photo is no longer in the Library view.")
            return
        }
        let state = libraryContextMenuState(for: id)
        if let reason = state.disabledReason(for: action) {
            statusMessage = reason
            return
        }
        retargetLibrarySelection(toContext: id)
        switch action {
        case .openInEdit:
            openLibraryImageForEditing(assetID: id)
        case .copyImage:
            exportWorkflow.copySelectedImages()
        case .copyEditSettings:
            editClipboardWorkflow.presentSelectiveCopyDialog(
                for: EditSourceReference(
                    assetID: id, portableIdentity: item.asset.source.portableIdentity, url: item.url),
                name: item.displayName)
        case .pasteEditSettings:
            pasteEdits()
        case .createVirtualCopy:
            createVirtualCopy(of: item)
        case .setFlag(let flag):
            _ = setFocusedFlag(flag)
        case .setRating(let rating):
            _ = setFocusedRating(rating)
        case .export:
            exportDialog()
        case .share:
            exportWorkflow.shareSelectedPhotos()
        case .deleteFromLibrary:
            requestDeleteSelectedLibraryItems()
        }
    }

    /// The photos a Library drag that starts on `id` carries, with the context menu's targeting: the
    /// whole selection when `id` is inside it, otherwise `id` alone. With no explicit selection, the
    /// focused photo is the selection. The snapshot is taken at drag start, as Share's is.
    func libraryDragRequest(startingAt id: PhotoAssetID) -> ExportWorkflowCoordinator.BatchRequest {
        let target = contextTarget(for: id)
        guard !target.replacesSelection, !collection.selection.selectedIDs.isEmpty else {
            return makeBatchExportRequest(from: collection.items.filter { $0.id == id })
        }
        return selectedBatchExportRequest
    }

    #if os(macOS)
    /// The lazily rendered full-size JPEG files for a Library drag that starts on `id`.
    func libraryDragProviders(startingAt id: PhotoAssetID) -> [NSFilePromiseProvider] {
        appKitExportDelivery?.libraryDragProviders(
            for: exportWorkflow.libraryDragFiles(for: libraryDragRequest(startingAt: id))
        ) ?? []
    }
    #endif
}
