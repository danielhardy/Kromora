import Foundation

extension AppViewModel {
    func adoptRestoredEditRevision(
        _ restored: EditDocument, currentDocument: EditDocument,
        previousRevision: UInt64, restoredRevision: UInt64
    ) {
        if let documentAssetID {
            editorDocument.adoptHistoryPosition(
                restored, currentDocument: currentDocument,
                previousRevision: previousRevision, restoredRevision: restoredRevision,
                for: documentAssetID
            )
        }
        applyHistoryDocument(restored, persist: false)
    }

    /// Undo or redo from the resident document when the revision a durable restore step links to
    /// has been pruned, so the command still does something.
    func navigateResidentHistory(_ direction: EditorDocumentCoordinator.DurableNavigationDirection) {
        editorDocument.discardDurableRestoreLinks()
        switch direction {
        case .undo: undo()
        case .redo: redo()
        }
    }
}
