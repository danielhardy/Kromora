import Foundation
import UniformTypeIdentifiers

/// The values a single-photo export snapshots from the active document. Everything a render needs
/// travels in this one value, so a command that suspends for a panel renders the photo it captured
/// even if the open photo changes while the panel is up.
struct ExportSingleRequest {
    /// The photo's package identity. Mask resolution and the edit record key on it, so it must
    /// travel with the source and edit rather than be read from the live selection later.
    let assetID: PhotoAssetID?
    let source: ImageSource
    let document: EditDocument
    let lut: CubeLUT?
    let baseName: String
    /// The active edit-session revision captured beside the document and Look.
    var revision: UInt64 = 0
    /// The source stem before applying the selected naming policy.
    var sourceStem: String? = nil
}

/// A completed single-image render held until a delivery adapter consumes or cancels it.
struct StagedSingleExport: Sendable, Equatable {
    let assetID: PhotoAssetID?
    let revision: UInt64
    let lookName: String?
    let options: ExportOptions
    let fileName: String
    let fileURL: URL
}

/// The photo's edit names a Look that is not available to render.
struct UnresolvedExportLookError: LocalizedError {
    var errorDescription: String? { "the photo's Look could not be loaded" }
}

/// The values a batch export snapshots from the collection. Items carry only `Sendable` data.
struct ExportBatchRequest {
    let items: [ExportCoordinator.BatchItem]
    let document: EditDocument
    let lut: CubeLUT?
}

/// Snapshots and presentation stay at the composition root; the workflow never reads the model.
@MainActor
protocol ExportWorkflowDestination: AnyObject {
    var exportSelectionCount: Int { get }
    var exportActiveAssetID: PhotoAssetID? { get }
    var exportSourceName: String { get }
    var exportSingleRequest: ExportSingleRequest? { get }
    func exportBatchRequest(selectedOnly: Bool) -> ExportBatchRequest
    func setExportStatus(_ message: String)
    func presentExportError(_ message: String)
}

/// One rendered batch waiting for delivery. `index` is the item's position in the outcome.
struct StagedBatchExport: Identifiable {
    struct File: Equatable {
        let index: Int
        let url: URL
    }

    let id = UUID()
    let directory: URL
    let files: [File]
    let format: ExportFormat
    let outcome: ExportCoordinator.BatchOutcome
}

/// What Photos did with each staged file, keyed by item position.
struct BatchPhotosResult: Equatable {
    let added: Set<Int>
    let failures: [Int: String]
}

/// Owns export entry points: the Share, Edit in External Editor, Copy, and original + settings bundle
/// commands, plus the handoff state that follows a completed render. The workflow decides what to
/// export and from which snapshot; the platform delivery (`ExportDelivering`) presents every panel,
/// the sharing picker, and the clipboard. Rendering and disk writes remain in `ExportCoordinator`.
@MainActor
final class ExportWorkflowCoordinator {
    /// The destination flow used by the Edit toolbar's Share action. A single selected photo keeps
    /// the save-panel behavior, while a multi-selection is exported to one temporary folder.
    enum ShareDialogMode: Equatable {
        case singlePhoto
        case selectedPhotos
    }

    typealias SingleRequest = ExportSingleRequest
    typealias BatchRequest = ExportBatchRequest

    weak var destination: (any ExportWorkflowDestination)?
    private let export: ExportCoordinator
    /// The platform presentation. Internal so tests can reach the Mac delivery's test knobs.
    let delivery: any ExportDelivering
    private(set) var externalEditorHandoffURL: URL?
    private var activeShareDirectories: Set<URL> = []
    /// Share sessions whose picker is presented and has not yet ended. Each value records whether the
    /// session has already counted its first edited representation.
    private var sharePresentations: [URL: Bool] = [:]
    /// Called when a new Share session begins, so a pending review request is dropped.
    var onShareSessionStarted: (() -> Void)?
    /// Called at most once per picker session, when the first edited file representation has
    /// been rendered and handed to the requesting service. Kromora cannot observe whether the
    /// external service ultimately delivered the file, so this is the measurable Share success.
    var onShareFinished: (() -> Void)?
    /// Whether a Share picker or the service it launched is still live.
    var hasActiveShareSession: Bool { !sharePresentations.isEmpty }
    private let shareRoot: URL
    /// Holds one private directory per staged single-photo export.
    private let stagingRoot: URL
    private(set) var stagedSingleExport: StagedSingleExport?
    /// Staged files Photos is still reading. Discarding one only forgets it; the delivery removes it.
    @ObservationIgnored private var filesInPhotosDelivery: Set<URL> = []
    private(set) var stagedBatchExport: StagedBatchExport?
    /// The staged batch Photos is reading. Discarding it only forgets it; the delivery removes it.
    @ObservationIgnored private var batchInPhotosDelivery: UUID?
    /// Files of the staged batch that Photos has confirmed, so a retry does not add them twice.
    @ObservationIgnored private var batchFilesInPhotos: Set<URL> = []

    init(
        export: ExportCoordinator,
        delivery: any ExportDelivering,
        destination: (any ExportWorkflowDestination)? = nil,
        shareRoot: URL? = nil,
        stagingRoot: URL = FileManager.default.temporaryDirectory
    ) {
        self.export = export
        self.delivery = delivery
        self.destination = destination
        self.stagingRoot = stagingRoot
        self.shareRoot =
            shareRoot
            ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("Kromora Share Exports", isDirectory: true)
    }

    static func shareDialogMode(for selectionCount: Int) -> ShareDialogMode {
        selectionCount > 1 ? .selectedPhotos : .singlePhoto
    }

    // MARK: - Completion routing

    func exportFailed() {
        externalEditorHandoffURL = nil
    }

    func exportCompleted(at url: URL) {
        if externalEditorHandoffURL == url {
            externalEditorHandoffURL = nil
            delivery.openInExternalEditor(url)
        }
    }

    // MARK: - Entry points

    /// Refuses a new export, Share, or bundle command while one is running, and every such command
    /// once quit has begun. A busy refusal leaves the running job alone and tells the user why. A quit
    /// refusal is silent: the status surface is being torn down with the rest of the app.
    private func refusesNewExport() -> Bool {
        if export.isShuttingDown { return true }
        guard export.isExporting else { return false }
        destination?.setExportStatus("Another export is already running. Wait for it to finish.")
        return true
    }

    /// Quit: releases what this workflow still holds. Run it after `ExportCoordinator.shutdown()` has
    /// drained the renders, so nothing is writing into a Share directory that is removed here. New
    /// work is refused by the coordinator's latch, and a lazy representation requested after this
    /// point receives its refusal as its one terminal result.
    func shutdown() {
        externalEditorHandoffURL = nil
        discardStagedSingleExport()
        discardStagedBatchExport()
        for directory in activeShareDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        activeShareDirectories.removeAll()
        // The root is shared with any other session's exports, so it goes only once it is empty.
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: shareRoot.path)) ?? []
        if remaining.isEmpty {
            try? FileManager.default.removeItem(at: shareRoot)
        }
    }

    /// Captures and renders one photo to an owned temporary file. The snapshot is supplied before
    /// any UI suspension and remains available for the next delivery stage until it is consumed,
    /// cancelled, replaced, or the application shuts down.
    func stageSingleExport(
        request: ExportSingleRequest,
        options: ExportOptions,
        fileName: String
    ) async -> StagedSingleExport? {
        guard !refusesNewExport() else { return nil }
        do {
            try options.validate()
            // As in batch export: a Look the document names but the snapshot could not resolve
            // fails the export instead of rendering the photo without it.
            guard request.document.lut.lutID == nil || request.lut != nil else {
                throw UnresolvedExportLookError()
            }
            discardStagedSingleExport()
            let staged = try await export.runJob(.single) { [export, stagingRoot] in
                let directory =
                    stagingRoot
                    .appendingPathComponent(
                        "Kromora Export-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false)
                let url = directory.appendingPathComponent(fileName, isDirectory: false)
                do {
                    try await export.encodeRendering(
                        source: request.source,
                        assetID: request.assetID,
                        document: request.document,
                        lut: request.lut,
                        options: options,
                        to: url
                    )
                    try Task.checkCancellation()
                    return StagedSingleExport(
                        assetID: request.assetID,
                        revision: request.revision,
                        lookName: request.lut?.name,
                        options: options,
                        fileName: fileName,
                        fileURL: url
                    )
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
            }
            // The caller can be cancelled after the job finished but before this resumes. Nothing
            // would consume or discard the file then.
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: staged.fileURL.deletingLastPathComponent())
                return nil
            }
            stagedSingleExport = staged
            destination?.setExportStatus("Export ready: \(staged.fileName)")
            return staged
        } catch is CancellationError {
            return nil
        } catch {
            destination?.presentExportError("Export failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Releases the staged file after delivery or cancellation.
    func discardStagedSingleExport() {
        guard let staged = stagedSingleExport else { return }
        stagedSingleExport = nil
        if !filesInPhotosDelivery.contains(staged.fileURL) { removeStagedFile(staged) }
    }

    private func removeStagedFile(_ staged: StagedSingleExport) {
        try? FileManager.default.removeItem(at: staged.fileURL.deletingLastPathComponent())
    }

    /// A native destination's cancellation or failure leaves the staged file available for retry.
    /// Only a destination-reported success without an error consumes it. A callback for anything but
    /// the current staged export is ignored, so a late one cannot remove another job's file.
    ///
    /// Returns the failure to show. The caller presents it beside the staged result: an app-level
    /// alert would dismiss the sheet that owns the file, and with it the retry.
    func finishStagedSingleExport(
        _ export: StagedSingleExport, completed: Bool, error: (any Error)?
    ) -> String? {
        guard export == stagedSingleExport else { return nil }
        if let error {
            guard (error as? CocoaError)?.code != .userCancelled else { return nil }
            let message = "Delivery failed: \(error.localizedDescription)"
            destination?.setExportStatus(message)
            return message
        }
        if completed { discardStagedSingleExport() }
        return nil
    }

    /// Delivers a staged raster to Photos using the add-only adapter. The caller owns presentation;
    /// failures leave the staged file available for another attempt or Files/share delivery.
    func deliverStagedSingleExportToPhotos(
        _ staged: StagedSingleExport
    ) async throws -> PhotosDeliveryResult {
        guard staged == stagedSingleExport else {
            throw PhotosDeliveryError.libraryUnavailable("the staged export is no longer available")
        }
        guard filesInPhotosDelivery.insert(staged.fileURL).inserted else {
            throw PhotosDeliveryError.assetCreationFailed("This export is already being added.")
        }
        defer {
            filesInPhotosDelivery.remove(staged.fileURL)
            // Discarded or replaced while Photos was reading it.
            if staged != stagedSingleExport { removeStagedFile(staged) }
        }
        let result = try await export.deliverAddOnly(
            fileURL: staged.fileURL, filename: staged.fileName, format: staged.options.format
        )
        guard result.assetAdded else {
            throw PhotosDeliveryError.assetCreationFailed(
                "Photos did not confirm that the export was added.")
        }
        // A newer export may have replaced this one while Photos was working. Leave that one staged.
        if staged == stagedSingleExport { stagedSingleExport = nil }
        destination?.setExportStatus("Added \(staged.fileName) to Photos")
        return result
    }

    // MARK: - Staged batch delivery

    /// Renders a batch into one private directory that this workflow owns until the files are
    /// delivered, discarded, replaced, or the app shuts down. Nil when the caller was cancelled.
    /// Throws when the job is refused or the options cannot be used, so the reason can be shown.
    func stageBatchExport(
        request: BatchRequest, options: ExportOptions
    ) async throws -> StagedBatchExport? {
        try options.validate()
        guard !export.isShuttingDown, !export.isExporting else {
            throw ExportJobBusyError(isQuitting: export.isShuttingDown)
        }
        discardStagedBatchExport()
        let directory = stagingRoot.appendingPathComponent(
            "Kromora Batch Export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let outcome = await export.runBatchExport(
            request.items, document: request.document, lut: request.lut,
            options: options, to: directory)
        let files = outcome.itemResults.enumerated().compactMap { index, item in
            item.outputName.map {
                StagedBatchExport.File(index: index, url: directory.appendingPathComponent($0))
            }
        }
        let staged = StagedBatchExport(
            directory: directory, files: files, format: options.format, outcome: outcome)
        guard !Task.isCancelled, !export.isShuttingDown else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
        if files.isEmpty {
            try? FileManager.default.removeItem(at: directory)
        } else {
            stagedBatchExport = staged
            destination?.setExportStatus("Export ready: \(files.count) of \(outcome.total)")
        }
        return staged
    }

    /// Releases the staged batch after delivery or cancellation.
    func discardStagedBatchExport() {
        guard let staged = stagedBatchExport else { return }
        stagedBatchExport = nil
        batchFilesInPhotos = []
        if batchInPhotosDelivery != staged.id {
            try? FileManager.default.removeItem(at: staged.directory)
        }
    }

    /// Adds each staged file Photos does not have yet. A failure stays on its own file and the
    /// others continue. The batch is released once Photos has confirmed every file.
    func deliverStagedBatchToPhotos(_ staged: StagedBatchExport) async -> BatchPhotosResult {
        guard staged.id == stagedBatchExport?.id, batchInPhotosDelivery == nil else {
            return BatchPhotosResult(
                added: [],
                failures: Dictionary(
                    uniqueKeysWithValues: staged.files.map {
                        ($0.index, "The staged export is no longer available.")
                    }))
        }
        batchInPhotosDelivery = staged.id
        defer {
            batchInPhotosDelivery = nil
            // Discarded or replaced while Photos was reading it.
            if staged.id != stagedBatchExport?.id {
                try? FileManager.default.removeItem(at: staged.directory)
            }
        }
        var added: Set<Int> = []
        var failures: [Int: String] = [:]
        for file in staged.files {
            guard staged.id == stagedBatchExport?.id else { break }
            if batchFilesInPhotos.contains(file.url) {
                added.insert(file.index)
                continue
            }
            do {
                let result = try await export.deliverAddOnly(
                    fileURL: file.url, filename: file.url.lastPathComponent, format: staged.format)
                guard result.assetAdded else {
                    throw PhotosDeliveryError.assetCreationFailed(
                        "Photos did not confirm that the export was added.")
                }
                added.insert(file.index)
                if staged.id == stagedBatchExport?.id { batchFilesInPhotos.insert(file.url) }
            } catch {
                failures[file.index] = error.localizedDescription
            }
        }
        destination?.setExportStatus("Added \(added.count) of \(staged.files.count) to Photos")
        if failures.isEmpty, added.count == staged.files.count, staged.id == stagedBatchExport?.id {
            discardStagedBatchExport()
        }
        return BatchPhotosResult(added: added, failures: failures)
    }

    /// The Files and sharing counterpart of `finishStagedSingleExport`.
    func finishStagedBatchDelivery(
        _ staged: StagedBatchExport, completed: Bool, error: (any Error)?
    ) -> String? {
        guard staged.id == stagedBatchExport?.id else { return nil }
        if let error {
            guard (error as? CocoaError)?.code != .userCancelled else { return nil }
            let message = "Delivery failed: \(error.localizedDescription)"
            destination?.setExportStatus(message)
            return message
        }
        if completed { discardStagedBatchExport() }
        return nil
    }

    /// Share the active photo, or every selected photo when the selection has more than one item.
    func shareDialog() {
        guard let destination, !refusesNewExport() else { return }
        switch Self.shareDialogMode(for: destination.exportSelectionCount) {
        case .singlePhoto: shareCurrentExport()
        case .selectedPhotos: shareSelectedExports()
        }
    }

    /// The one edited-image export: the explicit Library selection, or the active photo when
    /// nothing is selected. Each photo renders from its own edit and Look into a chosen folder, so
    /// one photo and many share the same options. Holding Space to compare never changes it.
    func exportDialog() {
        guard !refusesNewExport() else { return }
        guard let destination else { return }
        let request = destination.exportBatchRequest(selectedOnly: true)
        guard !request.items.isEmpty else {
            destination.setExportStatus("Open an image first")
            return
        }
        export.batchExportDialog(
            items: request.items, document: request.document, lut: request.lut, using: delivery
        )
    }

    /// Render a full-resolution TIFF for the system's default TIFF editor. The active source remains
    /// read-only; the returned TIFF is imported through Open Image as a new library item.
    @discardableResult
    func editInExternalEditor() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, !self.refusesNewExport() else { return }
            guard let destination = self.destination,
                  let request = destination.exportSingleRequest else {
                self.destination?.setExportStatus("Open an image first")
                return
            }
            let directoryURL = self.export.defaultFolderURL?()
            let suggestedName = request.baseName + "_external.tiff"
            guard let url = await self.delivery.chooseExternalEditorFile(
                suggestedName: suggestedName, directory: directoryURL
            ) else { return }
            // The sheet suspended this method, so the open photo may have changed. Render only the
            // request captured before the sheet, identity included.
            self.externalEditorHandoffURL = url
            let started = self.export.performExport(
                source: request.source,
                assetID: request.assetID,
                document: request.document,
                lut: request.lut,
                options: ExternalEditorExportPolicy.options(destination: .file(url)),
                to: url,
                access: .systemGranted(for: url)
            )
            // A refused start (a job began, or Kromora is quitting) hands nothing to Edit.
            if !started { self.externalEditorHandoffURL = nil }
        }
    }

    /// Copy the untouched source and its edit recipe into a checksum-verified portable bundle.
    @discardableResult
    func exportOriginalWithSettings() -> Task<Void, Never> {
        Task { [weak self] in
            await self?.runExportOriginalWithSettings()
        }
    }

    private func runExportOriginalWithSettings() async {
        guard !refusesNewExport() else { return }
        guard let destination, let request = destination.exportSingleRequest else {
            self.destination?.setExportStatus("Open an image first")
            return
        }
        let assetID = request.assetID
        let sourceName = destination.exportSourceName
        guard await delivery.confirmOriginalBundleMetadata(
            message: "Keep the original's embedded metadata?",
            informativeText: "The bundle preserves the original file byte-for-byte. It may contain location metadata such as GPS coordinates. The active library original will remain unchanged.",
            buttons: ["Keep Original Metadata", "Cancel"]
        ) else { return }
        let directoryURL = export.defaultFolderURL?()
        guard let parent = await delivery.chooseOriginalBundleLocation(directory: directoryURL)
        else { return }
        // The sheet suspended this method, so the open photo may have changed. The snapshot taken
        // before the prompts is what the user confirmed and is what gets bundled.
        // Another export may have started while the prompts were up.
        guard !refusesNewExport() else { return }
        let access = SecurityScopedResourceAccess.systemGranted(for: parent)
        let stem = URL(fileURLWithPath: sourceName).deletingPathExtension().lastPathComponent
        let name = stem.isEmpty ? "Photo" : stem
        let bundleURL = parent.appendingPathComponent(
            "\(name).\(OriginalSettingsBundle.fileExtension)", isDirectory: true
        )
        destination.setExportStatus("Preparing original + settings bundle…")
        // Registered with the export coordinator so quit and shutdown see and cancel it.
        let source = request.source
        let document = request.document
        let lut = request.lut
        let options = OriginalBundleCompanionPolicy.options()
        let companionName = "\(name)_rendered.\(options.format.fileExtension)"
        do {
            try await export.runJob(.originalBundle) { [export] in
                defer { access.release() }
                // The companion streams into the bundle's staging folder; it is never held in memory.
                let rendered = OriginalSettingsBundle.RenderedCompanion(filename: companionName) { url in
                    try await export.encodeRendering(
                        source: source, assetID: assetID, document: document, lut: lut,
                        options: options, to: url
                    )
                }
                try await OriginalSettingsBundle.create(
                    source: source,
                    sourceName: sourceName,
                    document: document,
                    destination: bundleURL,
                    locationMetadataIncluded: true,
                    rendered: rendered
                )
            }
            self.destination?.setExportStatus(
                "Original + settings bundle exported; the original remains read-only."
            )
        } catch is ExportJobBusyError {
            access.release()
        } catch is CancellationError {
            return
        } catch {
            self.destination?.presentExportError("Bundle export failed: \(error.localizedDescription)")
        }
    }

    /// Apply the current look to every imported image and export them all to a chosen folder.
    func batchExportDialog() {
        guard let destination, !refusesNewExport() else { return }
        let request = destination.exportBatchRequest(selectedOnly: false)
        export.batchExportDialog(
            items: request.items, document: request.document, lut: request.lut, using: delivery
        )
    }

    // MARK: - Library drag

    /// One file per dragged photo: a full-size JPEG named from the source stem. Each file renders only
    /// when the destination asks for it, so a drag that is cancelled, or dropped nowhere, renders and
    /// writes nothing. The delivery runs the files of one drag through a shared writer, so their
    /// renders run one at a time, and each render claims the export job gate alone.
    func libraryDragFiles(for request: ExportBatchRequest) -> [LibraryDragFile] {
        let export = export
        let document = request.document
        let lut = request.lut
        let stems = request.items.map {
            ExportFilenamePolicy.sourceStem(name: $0.name, url: $0.url)
        }
        let bases = Self.disambiguatedBaseNames(stems)
        return zip(request.items, bases).map { item, base in
            LibraryDragFile(fileName: base + "." + LibraryDragExportPolicy.fileExtension) { url in
                try await export.runJob(.libraryDrag) {
                    let data = try await export.renderEncodedData(
                        for: item, document: document, lut: lut,
                        options: LibraryDragExportPolicy.options
                    )
                    try await Self.writePromisedFile(data, to: url)
                }
            }
        }
    }

    // MARK: - Share

    /// Removes abandoned exports from earlier launches, while keeping directories still owned by
    /// an in-flight export or sharing service, then returns a fresh directory.
    private func makeShareDirectory() -> URL {
        removeAbandonedShareExports()
        let directory = shareRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        activeShareDirectories.insert(directory)
        return directory
    }

    /// Sweeps directories left by a previous launch without disturbing live share sessions.
    private func removeAbandonedShareExports() {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(
            at: shareRoot, includingPropertiesForKeys: nil
        ) else { return }
        for url in contents where !activeShareDirectories.contains(url.standardizedFileURL) {
            try? fileManager.removeItem(at: url)
        }
        if activeShareDirectories.isEmpty {
            try? fileManager.removeItem(at: shareRoot)
        }
    }

    private func removeShareExport(at directory: URL) {
        let directory = directory.standardizedFileURL
        activeShareDirectories.remove(directory)
        sharePresentations.removeValue(forKey: directory)
        try? FileManager.default.removeItem(at: directory)
        if activeShareDirectories.isEmpty {
            try? FileManager.default.removeItem(at: shareRoot)
        }
    }

    /// Share exactly the selection (one photo included), never the open photo.
    func shareSelectedPhotos() {
        guard !refusesNewExport() else { return }
        shareSelectedExports()
    }

    /// Copy the developed output of the selection (or the open photo with no selection) to the
    /// system pasteboard.
    func copySelectedImages() {
        guard let destination, !refusesNewExport() else { return }
        let request = destination.exportBatchRequest(selectedOnly: true)
        guard !request.items.isEmpty else {
            destination.setExportStatus("Select at least one photo to copy")
            return
        }
        let items = request.items.map { item in
            ShareCopyItem { [weak self] options in
                guard let self else { throw CocoaError(.userCancelled) }
                return try await self.export.renderEncodedData(
                    for: item, document: request.document, lut: request.lut, options: options
                )
            }
        }
        Task { @MainActor [weak self] in await self?.copyToPasteboard(items) }
    }

    private func shareSelectedExports() {
        guard let destination else { return }
        let request = destination.exportBatchRequest(selectedOnly: true)
        guard !request.items.isEmpty else {
            destination.setExportStatus("Select at least one photo to share")
            return
        }
        onShareSessionStarted?()
        let directory = makeShareDirectory()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            removeShareExport(at: directory)
            destination.presentExportError("Could not prepare share exports: \(error.localizedDescription)")
            return
        }
        let names = Self.disambiguatedBaseNames(request.items.map { item in
            URL(fileURLWithPath: item.name).deletingPathExtension().lastPathComponent
        })
        // The picker appears before any render. Each item is a lazy file that renders only when the
        // chosen service loads it, from the snapshot taken here.
        let copyItems = request.items.map { item in
            ShareCopyItem { [weak self] options in
                guard let self else { throw CocoaError(.userCancelled) }
                return try await self.export.renderEncodedData(
                    for: item, document: request.document, lut: request.lut, options: options
                )
            }
        }
        let files = zip(request.items, names).map { item, name in
            ExportShareFile(name: name) { [weak self] in
                guard let self else { throw CocoaError(.userCancelled) }
                let (url, isEdited) = try await self.export.runJob(.share) {
                    var isEdited = false
                    let url = try await self.renderShareFile(name: name, into: directory) { options in
                        let output = try await self.export.renderEncodedOutput(
                            for: item, document: request.document, lut: request.lut,
                            options: options
                        )
                        isEdited = output.isEdited
                        return output.data
                    }
                    return (url, isEdited)
                }
                self.shareRepresentationSupplied(in: directory, isEdited: isEdited)
                return url
            }
        }
        presentShare(files, copyItems: copyItems, in: directory)
    }

    /// Counts the session's first edited representation once; later requests, identity output,
    /// and sessions that already ended are ignored.
    private func shareRepresentationSupplied(in directory: URL, isEdited: Bool) {
        let key = directory.standardizedFileURL
        guard isEdited, let alreadyCounted = sharePresentations[key], !alreadyCounted
        else { return }
        sharePresentations[key] = true
        onShareFinished?()
    }

    private static func shareFilenameCollisionKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    /// One distinct base name per item, in order: a later name that collides with an earlier one
    /// (case-insensitively, after Unicode canonical mapping) becomes `Name 2`, `Name 3`, and so on.
    /// Share and the Library drag both use it, because the destination volume is usually
    /// case-insensitive. An empty stem becomes `Photo`.
    static func disambiguatedBaseNames(_ stems: [String]) -> [String] {
        var usedKeys = Set<String>()
        return stems.map { stem in
            let base = stem.isEmpty ? "Photo" : stem
            var candidate = base
            var counter = 2
            while !usedKeys.insert(shareFilenameCollisionKey(candidate)).inserted {
                candidate = "\(base) \(counter)"
                counter += 1
            }
            return candidate
        }
    }

    /// Shows the picker at once. The photo renders when the user picks a service, so there is no
    /// silent delay and nothing is written for a cancelled picker.
    private func shareCurrentExport() {
        guard let destination, let request = destination.exportSingleRequest else {
            self.destination?.setExportStatus("Open an image first")
            return
        }
        onShareSessionStarted?()
        let directory = makeShareDirectory()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            removeShareExport(at: directory)
            destination.presentExportError("Could not prepare a share export: \(error.localizedDescription)")
            return
        }
        let assetID = destination.exportActiveAssetID
        let file = ExportShareFile(name: request.baseName) { [weak self] in
            guard let self else { throw CocoaError(.userCancelled) }
            let url = try await self.export.runJob(.share) {
                try await self.renderShareFile(request, assetID: assetID, into: directory)
            }
            self.shareRepresentationSupplied(in: directory, isEdited: !request.document.isIdentity)
            return url
        }
        let copyItem = ShareCopyItem { [weak self] options in
            guard let self else { throw CocoaError(.userCancelled) }
            return try await self.export.renderEncodedData(
                source: request.source, assetID: assetID, document: request.document,
                lut: request.lut, options: options
            )
        }
        presentShare([file], copyItems: [copyItem], in: directory)
    }

    /// Hands the session to the delivery. The session's directory is removed when the delivery
    /// finishes it, or at once when there is nowhere to show the picker.
    private func presentShare(
        _ files: [ExportShareFile], copyItems: [ShareCopyItem], in directory: URL
    ) {
        let directory = directory.standardizedFileURL
        let share = ExportShare(
            directory: directory,
            files: files,
            copy: { [weak self] in
                guard let self else { return }
                await self.copyToPasteboard(copyItems)
            },
            finish: { [weak self] in
                guard let self else { return }
                self.removeShareExport(at: directory)
            }
        )
        // Recorded before the delivery is handed the share, so a session that ends during presentation
        // cannot leave a stale entry behind.
        sharePresentations[directory] = false
        guard delivery.presentShare(share) else {
            removeShareExport(at: directory)
            destination?.setExportStatus("Share unavailable: no window to present the sharing menu")
            return
        }
    }

    /// Renders the share file into `directory`: HEIC, or JPEG when HEIC encoding fails.
    func renderShareFile(
        _ request: SingleRequest, assetID: PhotoAssetID?, into directory: URL
    ) async throws -> URL {
        try await renderShareFile(name: request.baseName, into: directory) { options in
            try await self.export.renderEncodedData(
                source: request.source, assetID: assetID, document: request.document,
                lut: request.lut, options: options
            )
        }
    }

    /// Encodes with the share policy, retrying as JPEG when HEIC fails so no item is dropped.
    func renderShareFile(
        name: String, into directory: URL,
        encode: (ExportOptions) async throws -> Data
    ) async throws -> URL {
        var format = ShareExportPolicy.preferredFormat
        let data: Data
        do {
            data = try await encode(ShareExportPolicy.options(format: format))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            format = ShareExportPolicy.fallbackFormat
            data = try await encode(ShareExportPolicy.options(format: format))
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name + "_share." + format.fileExtension)
        try await Self.write(data, to: url)
        return url
    }

    /// Renders every item first and writes only when all succeed, so a failure never leaves a
    /// partial clipboard or silently drops a photo. Rendering stops as soon as the encoded bytes
    /// exceed `byteLimit`, so peak memory is bounded by the limit plus one image.
    func copyToPasteboard(_ items: [ShareCopyItem], byteLimit: Int = ShareCopyPolicy.maxTotalBytes) async {
        do {
            let images = try await export.runJob(.share) {
                var images: [Data] = []
                var total = 0
                for item in items {
                    let data = try await item.encode(ShareCopyPolicy.options)
                    total += data.count
                    guard total <= byteLimit else { throw ShareCopyError.selectionTooLarge }
                    images.append(data)
                }
                return images
            }
            guard delivery.writeToPasteboard(images) else {
                destination?.setExportStatus("Could not copy to the clipboard")
                return
            }
            destination?.setExportStatus(images.count == 1 ? "Copied photo" : "Copied \(images.count) photos")
        } catch is CancellationError {
            return
        } catch ShareCopyError.selectionTooLarge {
            destination?.setExportStatus("Too many photos to copy at once. Select fewer photos and try again.")
        } catch {
            destination?.setExportStatus("Copy failed: \(error.localizedDescription)")
        }
    }

    nonisolated private static func write(_ data: Data, to url: URL) async throws {
        try data.write(to: url, options: .atomic)
    }

    /// Writes a dragged photo to the exact URL the destination granted for its file promise. The
    /// write is deliberately not atomic: an atomic write creates a sibling temporary file, and the
    /// sandbox grants a promise only for the file itself.
    nonisolated private static func writePromisedFile(_ data: Data, to url: URL) async throws {
        try data.write(to: url)
    }
}

/// What Share exports: a message-sized file, never the full-resolution 16-bit TIFF used for
/// editing handoff. All values live here so the policy has one place to change.
enum ShareExportPolicy {
    /// HEIC keeps files small with good quality; JPEG is the fallback when HEIC encoding fails.
    static let preferredFormat: ExportFormat = .heif
    static let fallbackFormat: ExportFormat = .jpeg
    /// Rendering starts after the picker is shown, so the final concrete format is not known
    /// when the provider registers. Advertise their shared image type; each returned file keeps
    /// the extension that matches the encoder that succeeded.
    static let providerContentType = UTType.image
    /// Longest side in pixels; larger photos are scaled down, smaller ones are never upscaled.
    static let longEdge = 4096
    static let quality = 0.85

    /// Encodes in the canvas target (`WorkingSpace.current`), with location metadata excluded.
    /// `space` is an internal seam for preparation tests; no caller outside tests passes it, so
    /// delivery cannot diverge from the preview.
    static func options(
        format: ExportFormat = preferredFormat, destination: ExportDestination? = nil,
        space: WorkingSpace = .current
    ) -> ExportOptions {
        ExportOptions(
            format: format,
            quality: quality,
            sizing: .longEdge(longEdge),
            colorSpace: space,
            destination: destination,
            metadata: .preserve,
            location: .exclude
        )
    }
}

/// Library drag-out: one full-size JPEG per dragged photo, with no size cap and no Look name in the
/// file name. The options are `ExportOptions.default`: canvas target, camera metadata kept, GPS
/// excluded, and quality 0.95. Share and Copy keep their own smaller policies.
enum LibraryDragExportPolicy {
    static let options = ExportOptions.default
    static let fileExtension = ExportFormat.jpeg.fileExtension
    static let fileType = ExportFormat.jpeg.utType.identifier
}

/// Edit in External Editor: the 16-bit TIFF handoff, encoded in the canvas target with its profile.
enum ExternalEditorExportPolicy {
    static func options(
        destination: ExportDestination? = nil, space: WorkingSpace = .current
    ) -> ExportOptions {
        ExportOptions(
            format: .tiff,
            colorSpace: space,
            destination: destination,
            metadata: .preserve,
            location: .exclude
        )
    }
}

/// Original + Settings bundle: the rendered companion is a full-size 16-bit TIFF in the canvas
/// target with its ICC profile embedded. The bundled original and its profile are untouched.
enum OriginalBundleCompanionPolicy {
    static func options(space: WorkingSpace = .current) -> ExportOptions {
        ExportOptions(format: .tiff, colorSpace: space, metadata: .preserve, location: .exclude)
    }
}

/// One photo's lazy renderer for the Copy service, from the snapshot taken when Share was chosen.
struct ShareCopyItem {
    let encode: @MainActor @Sendable (ExportOptions) async throws -> Data
}

/// Copy puts JPEG bytes on the pasteboard: unlike HEIC, every paste target decodes it, and the
/// working-space profile is embedded. Size and quality follow `ShareExportPolicy`.
enum ShareCopyPolicy {
    static let format: ExportFormat = .jpeg
    static var options: ExportOptions { ShareExportPolicy.options(format: format) }
    /// Internal target seam for preparation tests; production Copy follows the canvas target.
    static func options(for space: WorkingSpace) -> ExportOptions {
        ShareExportPolicy.options(format: format, space: space)
    }
    /// Cap on encoded bytes held at once for a multi-photo Copy. Measured (docs/research/measurements.md, KRMA-1048):
    /// peak footprint is about 4.6 GB regardless of selection size, set by one RAW render, and 32
    /// mixed photos copy while larger selections are rejected. The cap bounds only the part that
    /// grows with the selection, plus the pasteboard server's equal-sized copy.
    static let maxTotalBytes = 256 * 1024 * 1024
}

enum ShareCopyError: Error {
    case selectionTooLarge
}
