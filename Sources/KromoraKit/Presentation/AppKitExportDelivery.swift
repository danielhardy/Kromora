#if os(macOS)
    import AppKit
    import Foundation
    import UniformTypeIdentifiers

    /// The Mac presentation of export: save and folder panels, the batch setup with its accessories,
    /// the bundle prompts, the Share picker, the pasteboard, and library-drag file promises. It decides
    /// nothing about what is exported; `ExportWorkflowCoordinator` and `ExportCoordinator` own that.
    @MainActor
    final class AppKitExportDelivery: ExportDelivering {
        private let sheets: any AppKitPanelPresenting
        /// The Share control the picker anchors to, registered by `ShareAnchorView`.
        weak var shareAnchorView: NSView?
        /// Presents the picker at the Share control. Tests replace it to observe ordering.
        var showPicker: ([Any], NSSharingServicePicker, SharePickerPlacement) -> Void = {
            _, picker, placement in
            picker.show(
                relativeTo: placement.rect, of: placement.view, preferredEdge: placement.edge)
        }
        /// The pasteboard the Copy action writes to. Tests substitute a private one.
        var sharePasteboard: NSPasteboard = .general
        /// Titles that identify the system Copy among proposed services. Tests substitute a localized one.
        var nativeCopyTitles: Set<String> = ShareCopyPolicy.nativeTitles
        /// The live pickers, keyed by their share session's directory.
        private var sharePickerSessions: [URL: SharePickerSession] = [:]

        init(sheets: any AppKitPanelPresenting = AppKitSheetPresenter()) {
            self.sheets = sheets
        }

        // MARK: - Batch setup

        func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice? {
            let items = setup.items
            let formatPicker = ExportFormatAccessoryView(
                selectedFormat: setup.format,
                quality: setup.quality,
                photosAvailable: setup.photosAvailable,
                batchNaming: setup.batchNaming.map { ($0.policy, $0.exampleStem, $0.exampleLook) },
                singleName: setup.singleName
            )
            let setupView = ExportSetupAccessoryView(
                entries: items.map { ExportSetupEntry(name: $0.name, url: $0.url, data: $0.data) },
                settings: formatPicker
            )
            let title = items.count == 1 ? "Export 1 Photo" : "Export \(items.count) Photos"
            // Step 1 (settings) then Step 2 (folder). Back from Step 2 reopens Step 1 with the same
            // accessory, so nothing the user chose is lost. Nothing is confirmed until a folder is chosen.
            while true {
                guard
                    await sheets.confirmExportSetup(
                        title: title,
                        message: ExportSetupAccessoryView.countText(for: items.count)
                            + ". Choose the output settings, then pick a folder.",
                        accessory: setupView
                    )
                else { return nil }
                let back = ExportBackAccessoryView()
                let chosen = await sheets.chooseOpenURLs { panel in
                    panel.title = title
                    panel.message =
                        items.count == 1
                        ? "Choose a folder for the exported photo."
                        : "Choose a folder for \(items.count) exported photos."
                    panel.prompt = "Export Here"
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.directoryURL = setup.defaultFolderURL
                    panel.accessoryView = back
                }
                if let folder = chosen?.first {
                    return BatchExportChoice(
                        folder: folder,
                        options: formatPicker.exportOptions(destination: .folder(folder)),
                        singleOutputName: formatPicker.singleOutputName
                    )
                }
                guard back.didRequestBack else { return nil }
            }
        }

        // MARK: - Single photo and bundle

        func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL? {
            await sheets.chooseSaveURL { panel in
                panel.title = "Edit in External Editor"
                panel.nameFieldStringValue = suggestedName
                panel.allowedContentTypes = [.tiff]
                panel.directoryURL = directory
            }
        }

        func confirmOriginalBundleMetadata(
            message: String, informativeText: String, buttons: [String]
        ) async -> Bool {
            await sheets.confirm(
                message: message, informativeText: informativeText, style: .warning,
                buttons: buttons
            )
        }

        func chooseOriginalBundleLocation(directory: URL?) async -> URL? {
            let chosen = await sheets.chooseOpenURLs { panel in
                panel.title = "Choose Bundle Location"
                panel.prompt = "Export Bundle"
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                panel.allowsMultipleSelection = false
                panel.directoryURL = directory
            }
            return chosen?.first
        }

        func openInExternalEditor(_ url: URL) {
            NSWorkspace.shared.open(url)
        }

        // MARK: - Pasteboard

        func writeToPasteboard(_ images: [Data]) -> Bool {
            SharePasteboardWriter.write(images, to: sharePasteboard)
        }

        // MARK: - Share

        func presentShare(_ share: ExportShare) -> Bool {
            // Prefer the registered toolbar control, then the control that received the click; fall
            // back to the key window so a missing anchor never discards a share that is ready.
            let fallback = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView
            let placement =
                shareAnchorView.flatMap(SharePickerPlacement.init(anchor:))
                ?? Self.clickedControlPlacement()
                ?? fallback.map { SharePickerPlacement(view: $0, rect: $0.bounds) }
            guard let placement else { return false }
            let providers = share.files.map(Self.makeProvider)
            let picker = NSSharingServicePicker(items: providers)
            let delegate = SharePickerDelegate(
                copyService: { [weak self] title in self?.makeCopyService(title: title, for: share)
                },
                nativeCopyTitles: nativeCopyTitles,
                onFinish: { [weak self] in
                    guard let self else { return }
                    self.endSession(share)
                }
            )
            picker.delegate = delegate
            sharePickerSessions[share.directory] = SharePickerSession(
                picker: picker, delegate: delegate)
            showPicker(providers, picker, placement)
            return true
        }

        /// Ends a picker session: releases the picker, then lets the workflow remove the share directory.
        private func endSession(_ share: ExportShare) {
            sharePickerSessions.removeValue(forKey: share.directory)
            share.finish()
        }

        /// The system Copy is replaced by a service that writes the encoded images itself, so they
        /// survive the cleanup of the temporary share directory.
        private func makeCopyService(title: String, for share: ExportShare) -> NSSharingService {
            NSSharingService(
                title: title,
                image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
                    ?? NSImage(),
                alternateImage: nil
            ) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await share.copy()
                    self.endSession(share)
                }
            }
        }

        /// One file provider per item. Its file renders only when the chosen service asks for it, and
        /// cancelling the service's progress cancels that render.
        private static func makeProvider(for file: ExportShareFile) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.suggestedName = file.name
            provider.registerFileRepresentation(
                forTypeIdentifier: ShareExportPolicy.providerContentType.identifier,
                fileOptions: [],
                visibility: .all
            ) { completion in
                let task = Task { @MainActor in
                    do {
                        completion(try await file.render(), false, nil)
                    } catch {
                        completion(nil, false, error)
                    }
                }
                return cancellationProgress(for: task)
            }
            return provider
        }

        /// The handle a sharing service uses to cancel a lazy render it no longer wants.
        nonisolated private static func cancellationProgress(for task: Task<Void, Never>)
            -> Progress
        {
            let progress = Progress(totalUnitCount: 1)
            progress.cancellationHandler = { task.cancel() }
            return progress
        }

        /// The view under the mouse-up that triggered Share, which is the toolbar button itself when
        /// the registered anchor has no usable geometry.
        private static func clickedControlPlacement() -> SharePickerPlacement? {
            guard let event = NSApp.currentEvent,
                event.type == .leftMouseUp || event.type == .leftMouseDown,
                let root = event.window?.contentView?.superview,
                let hit = root.hitTest(root.convert(event.locationInWindow, from: nil)),
                hit !== event.window?.contentView
            else { return nil }
            return SharePickerPlacement(anchor: hit)
        }

        // MARK: - Library drag

        /// One file promise per dragged photo. The promises of one drag share a writer, so their renders
        /// run one at a time.
        func libraryDragProviders(for files: [LibraryDragFile]) -> [NSFilePromiseProvider] {
            let writer = LibraryPhotoPromiseWriter()
            return files.map { file in
                let delegate = LibraryPhotoPromiseDelegate(
                    fileName: file.fileName,
                    writer: writer,
                    render: file.write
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
    }

    extension AppViewModel {
        /// The Mac export delivery behind `exportDelivery`, for the Share anchor, library drags and
        /// the pasteboard. Nil when the composition supplied another delivery.
        var appKitExportDelivery: AppKitExportDelivery? { exportDelivery as? AppKitExportDelivery }
    }
#endif
