import Foundation

extension AppViewModel: PackageSourceImportDestination {
    var isPackageAvailable: Bool { portableLibrary != nil }

    func reportPackageUnavailable() { reportPortableLibraryUnavailable() }

    func mergeCommittedImports() { libraryBrowsingCoordinator.publishMergedImports() }

    func reloadCollection() async throws { try await reloadPortableCollectionPrepared() }

    func presentOutcome(_ summary: ImportOutcomeSummary, prefix: String) {
        presentImportOutcome(summary, prefix: prefix)
    }

    func presentStatus(_ message: String) { statusMessage = message }

    func openImages(
        urls: [URL], operationID: UUID, selectionFence: ImportOpenFence?,
        completion: @escaping @MainActor (ImportOutcomeSummary?) -> Void
    ) {
        openImages(
            urls: urls, operationID: operationID, access: [], selectionFence: selectionFence,
            completion: completion)
    }

    func finishMediaImport(_ summary: ImportOutcomeSummary, operationID: UUID) {
        libraryMediaWorkflow.finishImport(summary: summary, operationID: operationID)
    }

    func cancelMediaImport() { libraryMediaWorkflow.cancelRemovableMediaImport() }
}
