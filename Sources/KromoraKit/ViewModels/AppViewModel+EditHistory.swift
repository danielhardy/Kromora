import Foundation

extension AppViewModel {
    func adoptRestoredEditRevision(
        _ restored: EditDocument, priorDocuments: [EditDocument], currentDocument: EditDocument,
        previousRevision: UInt64, restoredRevision: UInt64
    ) {
        if let documentAssetID {
            editorDocument.adoptHistoryPosition(
                restored, priorDocuments: priorDocuments, currentDocument: currentDocument,
                previousRevision: previousRevision, restoredRevision: restoredRevision,
                for: documentAssetID
            )
        }
        applyHistoryDocument(restored, persist: false)
    }
}
