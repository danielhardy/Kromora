import AppKit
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

/// Owns export entry points: the save/folder panels, Share, Edit in External Editor, and the
/// original + settings bundle, plus the handoff state that follows a completed render. Rendering and
/// disk writes remain in `ExportCoordinator`.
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
    private let sheets: any SheetPresenting
    private(set) var externalEditorHandoffURL: URL?
    /// The Share control the picker anchors to, registered by `ShareAnchorView`.
    weak var shareAnchorView: NSView?
    private var activeShareDirectories: Set<URL> = []
    private var sharePickerSessions: [URL: SharePickerSession] = [:]
    /// Called when a new Share session begins, so a pending review request is dropped.
    var onShareSessionStarted: (() -> Void)?
    /// Called at most once per picker session, when the first edited file representation has
    /// been rendered and handed to the requesting service. Kromora cannot observe whether the
    /// external service ultimately delivered the file, so this is the measurable Share success.
    var onShareFinished: (() -> Void)?
    /// Whether a Share picker or the service it launched is still live.
    var hasActiveShareSession: Bool { !sharePickerSessions.isEmpty }
    private let shareRoot: URL
    /// Presents the picker at the Share control. Tests replace it to observe ordering.
    var showPicker: ([Any], NSSharingServicePicker, SharePickerPlacement) -> Void = { _, picker, placement in
        picker.show(relativeTo: placement.rect, of: placement.view, preferredEdge: placement.edge)
    }

    /// The pasteboard the Share picker's Copy action writes to. Tests substitute a private one.
    var sharePasteboard: NSPasteboard = .general

    /// Titles that identify the system Copy among proposed services. Tests substitute a localized one.
    var nativeCopyTitles: Set<String> = ShareCopyPolicy.nativeTitles

    init(
        export: ExportCoordinator,
        sheets: any SheetPresenting = AppKitSheetPresenter(),
        destination: (any ExportWorkflowDestination)? = nil,
        shareRoot: URL? = nil
    ) {
        self.export = export
        self.sheets = sheets
        self.destination = destination
        self.shareRoot = shareRoot ?? FileManager.default.temporaryDirectory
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
            NSWorkspace.shared.open(url)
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
        export.batchExportDialog(items: request.items, document: request.document, lut: request.lut)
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
            guard let url = await self.sheets.chooseSaveURL(configure: { panel in
                panel.title = "Edit in External Editor"
                panel.nameFieldStringValue = request.baseName + "_external.tiff"
                panel.allowedContentTypes = [.tiff]
                panel.directoryURL = directoryURL
            }) else { return }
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
        guard await sheets.confirm(
            message: "Keep the original's embedded metadata?",
            informativeText: "The bundle preserves the original file byte-for-byte. It may contain location metadata such as GPS coordinates. The active library original will remain unchanged.",
            style: .warning,
            buttons: ["Keep Original Metadata", "Cancel"]
        ) else { return }
        let directoryURL = export.defaultFolderURL?()
        guard let parent = await sheets.chooseOpenURLs(configure: { panel in
            panel.title = "Choose Bundle Location"
            panel.prompt = "Export Bundle"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = directoryURL
        })?.first else { return }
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
        export.batchExportDialog(items: request.items, document: request.document, lut: request.lut)
    }

    // MARK: - Library drag

    /// One file promise per dragged photo: a full-size JPEG named from the source stem. Each promise
    /// renders only when the destination asks for its file, so a drag that is cancelled, or dropped
    /// nowhere, renders and writes nothing. The promises of one drag share a writer, so their renders
    /// run one at a time, and each render claims the export job gate alone.
    func libraryDragProviders(for request: ExportBatchRequest) -> [NSFilePromiseProvider] {
        let export = export
        let document = request.document
        let lut = request.lut
        let stems = request.items.map {
            ExportFilenamePolicy.sourceStem(name: $0.name, url: $0.url)
        }
        let bases = Self.disambiguatedBaseNames(stems)
        let writer = LibraryPhotoPromiseWriter()
        return zip(request.items, bases).map { item, base in
            let render: @MainActor @Sendable (URL) async throws -> Void = { url in
                try await export.runJob(.libraryDrag) {
                    let data = try await export.renderEncodedData(
                        for: item, document: document, lut: lut,
                        options: LibraryDragExportPolicy.options
                    )
                    try await Self.writePromisedFile(data, to: url)
                }
            }
            let delegate = LibraryPhotoPromiseDelegate(
                fileName: base + "." + LibraryDragExportPolicy.fileExtension,
                writer: writer,
                render: render
            )
            let provider = NSFilePromiseProvider(
                fileType: LibraryDragExportPolicy.fileType,
                delegate: delegate
            )
            // The provider holds its delegate weakly, so the provider keeps the delegate alive.
            provider.userInfo = delegate
            return provider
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
        sharePickerSessions.removeValue(forKey: directory)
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
        // The picker appears before any render. Each item is a lazy file representation that
        // renders only when the chosen service loads it, from the snapshot taken here.
        var copyItems: [ShareCopyItem] = []
        let names = Self.disambiguatedBaseNames(request.items.map { item in
            URL(fileURLWithPath: item.name).deletingPathExtension().lastPathComponent
        })
        let providers = zip(request.items, names).map { item, name -> NSItemProvider in
            copyItems.append(ShareCopyItem { [weak self] options in
                guard let self else { throw CocoaError(.userCancelled) }
                return try await self.export.renderEncodedData(
                    for: item, document: request.document, lut: request.lut, options: options
                )
            })
            let provider = NSItemProvider()
            provider.suggestedName = name
            provider.registerFileRepresentation(
                forTypeIdentifier: ShareExportPolicy.providerContentType.identifier,
                fileOptions: [],
                visibility: .all
            ) { [weak self] completion in
                let task = Task { @MainActor in
                    guard let self else {
                        completion(nil, false, CocoaError(.userCancelled))
                        return
                    }
                    do {
                        let (url, isEdited) = try await self.export.runJob(.share) {
                            var isEdited = false
                            let url = try await self.renderShareFile(
                                name: name, into: directory
                            ) { options in
                                let output = try await self.export.renderEncodedOutput(
                                    for: item, document: request.document, lut: request.lut,
                                    options: options
                                )
                                isEdited = output.isEdited
                                return output.data
                            }
                            return (url, isEdited)
                        }
                        completion(url, false, nil)
                        self.shareRepresentationSupplied(in: directory, isEdited: isEdited)
                    } catch {
                        completion(nil, false, error)
                    }
                }
                return Self.cancellationProgress(for: task)
            }
            return provider
        }
        presentSharePicker(for: providers, copyItems: copyItems, in: directory)
    }

    /// Counts the session's first edited representation once; later requests, identity output,
    /// and sessions that already ended are ignored.
    private func shareRepresentationSupplied(in directory: URL, isEdited: Bool) {
        guard isEdited, let session = sharePickerSessions[directory.standardizedFileURL],
              !session.countedFinish else { return }
        session.countedFinish = true
        onShareFinished?()
    }

    /// The handle a sharing service uses to cancel a lazy render it no longer wants.
    nonisolated private static func cancellationProgress(for task: Task<Void, Never>) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.cancellationHandler = { task.cancel() }
        return progress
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
        let provider = NSItemProvider()
        provider.suggestedName = request.baseName
        provider.registerFileRepresentation(
            forTypeIdentifier: ShareExportPolicy.providerContentType.identifier,
            fileOptions: [],
            visibility: .all
        ) { [weak self] completion in
            let task = Task { @MainActor in
                guard let self else {
                    completion(nil, false, CocoaError(.userCancelled))
                    return
                }
                do {
                    let url = try await self.export.runJob(.share) {
                        try await self.renderShareFile(
                            request, assetID: assetID, into: directory
                        )
                    }
                    completion(url, false, nil)
                    self.shareRepresentationSupplied(
                        in: directory, isEdited: !request.document.isIdentity)
                } catch {
                    completion(nil, false, error)
                }
            }
            return Self.cancellationProgress(for: task)
        }
        let copyItem = ShareCopyItem { [weak self] options in
            guard let self else { throw CocoaError(.userCancelled) }
            return try await self.export.renderEncodedData(
                source: request.source, assetID: assetID, document: request.document,
                lut: request.lut, options: options
            )
        }
        presentSharePicker(for: [provider], copyItems: [copyItem], in: directory)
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

    /// The picker's built-in Copy hands a lazy file provider to the pasteboard, which does not
    /// yield pasteable image data. This replacement renders the share image and writes the encoded
    /// bytes themselves, so they survive cleanup of the temporary share directory.
    private func makeCopyService(
        title: String, for items: [ShareCopyItem], in directory: URL
    ) -> NSSharingService {
        NSSharingService(
            title: title,
            image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) ?? NSImage(),
            alternateImage: nil
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.copyToPasteboard(items)
                self.removeShareExport(at: directory)
            }
        }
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
            guard SharePasteboardWriter.write(images, to: sharePasteboard) else {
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

    private func presentSharePicker(for items: [Any], copyItems: [ShareCopyItem], in directory: URL) {
        // Prefer the registered toolbar control, then the control that received the click; fall
        // back to the key window so a missing anchor never discards a share that is ready.
        let fallback = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView
        let placement = shareAnchorView.flatMap(SharePickerPlacement.init(anchor:))
            ?? Self.clickedControlPlacement()
            ?? fallback.map { SharePickerPlacement(view: $0, rect: $0.bounds) }
        guard let placement else {
            removeShareExport(at: directory)
            destination?.setExportStatus("Share unavailable: no window to present the sharing menu")
            return
        }
        let picker = NSSharingServicePicker(items: items)
        let delegate = SharePickerDelegate(
            copyService: { [weak self] title in
                self?.makeCopyService(title: title, for: copyItems, in: directory)
            },
            nativeCopyTitles: nativeCopyTitles,
            onFinish: { [weak self] in
                self?.removeShareExport(at: directory)
            }
        )
        picker.delegate = delegate
        sharePickerSessions[directory.standardizedFileURL] = SharePickerSession(
            picker: picker,
            delegate: delegate
        )
        showPicker(items, picker, placement)
    }

    /// The view under the mouse-up that triggered Share, which is the toolbar button itself when
    /// the registered anchor has no usable geometry.
    private static func clickedControlPlacement() -> SharePickerPlacement? {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown,
              let root = event.window?.contentView?.superview,
              let hit = root.hitTest(root.convert(event.locationInWindow, from: nil)),
              hit !== event.window?.contentView else { return nil }
        return SharePickerPlacement(anchor: hit)
    }
}

/// Where the sharing picker opens: a rect in `view`'s coordinates, and the edge it prefers.
@MainActor
struct SharePickerPlacement {
    let view: NSView
    let rect: NSRect
    var edge: NSRectEdge = .minY

    /// Nil unless `anchor` is in a window, visible, and has real bounds, so a zero-size or hidden
    /// toolbar copy never positions the picker at the window edge.
    init?(anchor: NSView) {
        guard anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor,
              anchor.bounds.width > 0, anchor.bounds.height > 0 else { return nil }
        self.view = anchor
        self.rect = anchor.bounds
    }

    init(view: NSView, rect: NSRect, edge: NSRectEdge = .minY) {
        self.view = view
        self.rect = rect
        self.edge = edge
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
    let encode: @MainActor (ExportOptions) async throws -> Data
}

/// Copy puts JPEG bytes on the pasteboard: unlike HEIC, every paste target decodes it, and the
/// working-space profile is embedded. Size and quality follow `ShareExportPolicy`.
enum ShareCopyPolicy {
    /// The Copy label the system uses in the current language, from AppKit's own strings.
    static var serviceTitle: String {
        Bundle(for: NSApplication.self).localizedString(forKey: "Copy", value: "Copy", table: "MenuCommands")
    }
    /// Titles that identify the system Copy service among the proposed ones.
    static var nativeTitles: Set<String> { [serviceTitle, "Copy"] }
    static let format: ExportFormat = .jpeg
    static let pasteboardType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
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

enum SharePasteboardWriter {
    /// Replaces the pasteboard contents with one image item per encoded photo. Several photos
    /// become several pasteboard items; targets that accept only one image take the first.
    @MainActor
    static func write(_ images: [Data], to pasteboard: NSPasteboard) -> Bool {
        guard !images.isEmpty else { return false }
        let items = images.map { data -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setData(data, forType: ShareCopyPolicy.pasteboardType)
            return item
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects(items)
    }
}

@MainActor
private final class SharePickerSession {
    let picker: NSSharingServicePicker
    let delegate: SharePickerDelegate
    /// Whether this session already contributed its one qualifying finish.
    var countedFinish = false

    init(picker: NSSharingServicePicker, delegate: SharePickerDelegate) {
        self.picker = picker
        self.delegate = delegate
    }
}

/// Keeps temporary share files alive until the chosen service finishes, fails, or the picker is
/// dismissed without a choice.
@MainActor
final class SharePickerDelegate: NSObject, @MainActor NSSharingServicePickerDelegate, @MainActor NSSharingServiceDelegate {
    private let onFinish: () -> Void
    private let copyService: (String) -> NSSharingService?
    private let nativeCopyTitles: Set<String>

    init(
        copyService: @escaping (String) -> NSSharingService? = { _ in nil },
        nativeCopyTitles: Set<String> = ShareCopyPolicy.nativeTitles,
        onFinish: @escaping () -> Void
    ) {
        self.copyService = copyService
        self.nativeCopyTitles = nativeCopyTitles
        self.onFinish = onFinish
    }

    /// Swaps the system Copy, which does not write image data, for the workflow's own.
    func sharingServicePicker(
        _ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
        proposedSharingServices proposedServices: [NSSharingService]
    ) -> [NSSharingService] {
        var services = proposedServices
        if let index = services.firstIndex(where: { nativeCopyTitles.contains($0.title) }) {
            guard let replacement = copyService(services[index].title) else { return services }
            services[index] = replacement
            return services
        }

        guard let replacement = copyService(ShareCopyPolicy.serviceTitle) else { return services }
        services.append(replacement)
        return services
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard let service else {
            onFinish()
            return
        }
        service.delegate = self
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        onFinish()
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        onFinish()
    }
}
