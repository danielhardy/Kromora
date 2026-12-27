#if os(iOS)
    import SwiftUI
    import UIKit

    /// One presentation of the export sheet and the request captured when it was opened.
    struct ExportPresentation: Identifiable {
        let id = UUID()
        let request: ExportSingleRequest
    }

    struct BatchExportPresentation: Identifiable {
        let id = UUID()
        let request: ExportWorkflowCoordinator.BatchRequest
    }

    /// Shared batch options and per-item results. The request is captured before destination
    /// selection, and the existing coordinator owns admission, rendering, naming and cleanup.
    @MainActor
    struct MobileBatchExportSheet: View {
        let request: ExportWorkflowCoordinator.BatchRequest
        let export: ExportCoordinator
        @Environment(\.dismiss) private var dismiss
        @State private var format: ExportFormat
        @State private var quality: Double
        @State private var colorSpace: WorkingSpace = .current
        @State private var preserveMetadata = true
        @State private var includeLocation = false
        @State private var limitSize = false
        @State private var longEdge = 2048
        @State private var appendsLook: Bool
        @State private var filenamePrefix: String
        @State private var filenameSuffix: String
        @State private var isFolderPickerPresented = false
        @State private var folder: URL?
        @State private var isRunning = false
        @State private var outcome: ExportCoordinator.BatchOutcome?
        @State private var failure: String?

        init(
            request: ExportWorkflowCoordinator.BatchRequest,
            export: ExportCoordinator,
            initialFormat: ExportFormat,
            initialQuality: Double,
            initialFilenamePolicy: ExportFilenamePolicy
        ) {
            self.request = request
            self.export = export
            _format = State(initialValue: initialFormat)
            _quality = State(initialValue: initialQuality)
            _appendsLook = State(initialValue: initialFilenamePolicy.appendsLook)
            _filenamePrefix = State(initialValue: initialFilenamePolicy.prefix)
            _filenameSuffix = State(initialValue: initialFilenamePolicy.suffix)
        }

        private var options: ExportOptions {
            ExportOptions(
                format: format,
                quality: quality,
                sizing: limitSize ? .longEdge(longEdge) : .fullSize,
                colorSpace: colorSpace,
                filenamePolicy: ExportFilenamePolicy(
                    appendsLook: appendsLook, prefix: filenamePrefix, suffix: filenameSuffix),
                destination: folder.map(ExportDestination.folder),
                metadata: preserveMetadata ? .preserve : .strip,
                location: preserveMetadata && includeLocation ? .include : .exclude
            )
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let outcome {
                        results(outcome)
                    } else {
                        optionsForm
                    }
                }
                .navigationTitle(
                    outcome == nil ? "Export \(request.items.count) Photos" : "Batch Results"
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isRunning ? "Cancel Export" : "Close") {
                            if isRunning {
                                export.cancelBatchExport()
                            } else {
                                dismiss()
                            }
                        }
                    }
                    if outcome == nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(isRunning ? "Exporting…" : "Export") { startExport() }
                                .disabled(isRunning || folder == nil || request.items.isEmpty)
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
                }
            }
            .fileImporter(
                isPresented: $isFolderPickerPresented,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls): folder = urls.first
                case .failure(let error): failure = error.localizedDescription
                }
            }
            .interactiveDismissDisabled(isRunning)
        }

        private var optionsForm: some View {
            Form {
                Section("Destination") {
                    Button(folder.map { "Folder: \($0.lastPathComponent)" } ?? "Choose Folder…") {
                        isFolderPickerPresented = true
                    }
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
                Section("File") {
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { value in Text(value.rawValue).tag(value) }
                    }
                    if format.supportsQuality {
                        VStack(alignment: .leading) {
                            LabeledContent("Quality", value: "\(Int(quality * 100))%")
                            Slider(value: $quality, in: 0.5...1, step: 0.01)
                        }
                    }
                    Picker("Color Space", selection: $colorSpace) {
                        ForEach(WorkingSpace.allCases, id: \.self) { value in
                            Text(value == .displayP3 ? "Display P3" : "sRGB").tag(value)
                        }
                    }
                }
                Section("Size") {
                    Toggle("Resize Long Edge", isOn: $limitSize)
                    if limitSize {
                        Picker("Long Edge", selection: $longEdge) {
                            ForEach([1024, 2048, 4096, 8192], id: \.self) { edge in
                                Text("\(edge) px").tag(edge)
                            }
                        }
                    }
                }
                Section("Naming") {
                    Toggle("Append Look Name", isOn: $appendsLook)
                    TextField("Prefix", text: $filenamePrefix)
                        .textInputAutocapitalization(.never)
                    TextField("Suffix", text: $filenameSuffix)
                        .textInputAutocapitalization(.never)
                }
                Section("Metadata") {
                    Toggle("Preserve Camera Metadata", isOn: $preserveMetadata)
                    Toggle("Include Location (GPS)", isOn: $includeLocation)
                        .disabled(!preserveMetadata)
                }
                if isRunning {
                    Section("Progress") {
                        ProgressView(value: export.batchProgress)
                        Text("\(export.batchCompleted) of \(export.batchTotal) complete")
                        if let current = export.batchCurrentItem { Text(current) }
                    }
                }
            }
        }

        private func results(_ outcome: ExportCoordinator.BatchOutcome) -> some View {
            List {
                Section {
                    Text(
                        outcome.cancelled
                            ? "Cancelled: \(outcome.exported) exported, \(outcome.failed) failed"
                            : "\(outcome.exported) exported, \(outcome.failed) failed")
                }
                Section("Photos") {
                    ForEach(Array(outcome.itemResults.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 3) {
                            Label(
                                item.name,
                                systemImage: item.state == .exported
                                    ? "checkmark.circle.fill" : "exclamationmark.circle")
                            if let outputName = item.outputName {
                                Text(outputName).font(.caption).foregroundStyle(.secondary)
                            } else if let reason = item.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }

        private func startExport() {
            guard let folder, !isRunning else { return }
            let capturedOptions = options
            let capturedRequest = request
            isRunning = true
            failure = nil
            Task { @MainActor in
                // The importer returns the folder without starting its security scope; the
                // coordinator starts and stops it around the job.
                let result = await export.runBatchExport(
                    capturedRequest.items,
                    document: capturedRequest.document,
                    lut: capturedRequest.lut,
                    options: capturedOptions,
                    to: folder
                )
                outcome = result
                isRunning = false
            }
        }
    }

    /// Shared, adaptive options and staged-result surface for one photo. Naming and format rules
    /// come from the same value policies used by the Mac export path.
    @MainActor
    struct MobileSingleExportSheet: View {
        let request: ExportSingleRequest
        let prepare: (ExportOptions, String) async -> StagedSingleExport?
        let cancelStagedExport: () -> Void
        let deliverToPhotos: (StagedSingleExport) async throws -> PhotosDeliveryResult
        let finishDelivery: (StagedSingleExport, Bool, (any Error)?) -> String?
        @Environment(\.dismiss) private var dismiss
        @State private var format: ExportFormat
        @State private var quality: Double
        @State private var colorSpace: WorkingSpace = .current
        @State private var preserveMetadata = true
        @State private var includeLocation = false
        @State private var limitSize = false
        @State private var longEdge = 2048
        @State private var appendsLook: Bool
        @State private var filenamePrefix: String
        @State private var filenameSuffix: String
        @State private var isPreparing = false
        @State private var staged: StagedSingleExport?
        @State private var preparationTask: Task<Void, Never>?
        @State private var isDeliveryPresented = false
        @State private var deliveryFailure: String?
        @State private var isDeliveringToPhotos = false

        init(
            request: ExportSingleRequest,
            initialFormat: ExportFormat,
            initialQuality: Double,
            initialFilenamePolicy: ExportFilenamePolicy,
            prepare: @escaping (ExportOptions, String) async -> StagedSingleExport?,
            cancelStagedExport: @escaping () -> Void,
            deliverToPhotos: @escaping (StagedSingleExport) async throws -> PhotosDeliveryResult,
            finishDelivery: @escaping (StagedSingleExport, Bool, (any Error)?) -> String?
        ) {
            self.request = request
            self.prepare = prepare
            self.cancelStagedExport = cancelStagedExport
            self.deliverToPhotos = deliverToPhotos
            self.finishDelivery = finishDelivery
            _format = State(initialValue: initialFormat)
            _quality = State(initialValue: initialQuality)
            _appendsLook = State(initialValue: initialFilenamePolicy.appendsLook)
            _filenamePrefix = State(initialValue: initialFilenamePolicy.prefix)
            _filenameSuffix = State(initialValue: initialFilenamePolicy.suffix)
        }

        private var sourceStem: String { request.sourceStem ?? request.baseName }
        private var generatedName: String {
            filenamePolicy.baseName(source: sourceStem, look: request.lut?.name)
                + "." + format.fileExtension
        }
        private var filenamePolicy: ExportFilenamePolicy {
            ExportFilenamePolicy(
                appendsLook: appendsLook, prefix: filenamePrefix, suffix: filenameSuffix
            )
        }
        private var options: ExportOptions {
            ExportOptions(
                format: format,
                quality: quality,
                sizing: limitSize ? .longEdge(longEdge) : .fullSize,
                colorSpace: colorSpace,
                filenamePolicy: filenamePolicy,
                metadata: preserveMetadata ? .preserve : .strip,
                // Location travels inside the metadata, so stripping it excludes location too.
                location: preserveMetadata && includeLocation ? .include : .exclude
            )
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let staged {
                        stagedResult(staged)
                    } else {
                        optionsForm
                    }
                }
                .navigationTitle(staged == nil ? "Export Photo" : "Export Ready")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(staged == nil ? "Cancel" : "Discard") {
                            preparationTask?.cancel()
                            cancelStagedExport()
                            dismiss()
                        }
                        .disabled(isDeliveringToPhotos)
                    }
                    if staged == nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(isPreparing ? "Preparing…" : "Prepare") {
                                beginPreparation()
                            }
                            .disabled(isPreparing || (limitSize && longEdge <= 0))
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                                .disabled(isDeliveringToPhotos)
                        }
                    }
                }
            }
            // The outcome, and any retry, can only be shown while this sheet is up.
            .interactiveDismissDisabled(isDeliveringToPhotos)
            .sheet(isPresented: $isDeliveryPresented) {
                if let staged {
                    MobileExportActivitySheet(fileURL: staged.fileURL) { completed, error in
                        isDeliveryPresented = false
                        deliveryFailure = finishDelivery(staged, completed, error)
                        if completed, error == nil {
                            self.staged = nil
                            dismiss()
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            .onDisappear {
                preparationTask?.cancel()
                if staged != nil { cancelStagedExport() }
            }
        }

        private var optionsForm: some View {
            Form {
                Section("File") {
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    if format.supportsQuality {
                        VStack(alignment: .leading) {
                            LabeledContent("Quality", value: "\(Int(quality * 100))%")
                            Slider(value: $quality, in: 0.5...1, step: 0.01)
                                .accessibilityLabel("Export quality")
                        }
                    }
                    Picker("Color Space", selection: $colorSpace) {
                        ForEach(WorkingSpace.allCases, id: \.self) { value in
                            Text(value == .displayP3 ? "Display P3" : "sRGB").tag(value)
                        }
                    }
                }

                Section("Size") {
                    Toggle("Resize Long Edge", isOn: $limitSize)
                    if limitSize {
                        Picker("Long Edge", selection: $longEdge) {
                            ForEach([1024, 2048, 4096, 8192], id: \.self) { edge in
                                Text("\(edge) px").tag(edge)
                            }
                        }
                    }
                }

                Section("Naming") {
                    Toggle("Append Look Name", isOn: $appendsLook)
                    TextField("Prefix", text: $filenamePrefix)
                        .textInputAutocapitalization(.never)
                    TextField("Suffix", text: $filenameSuffix)
                        .textInputAutocapitalization(.never)
                    LabeledContent("File Name", value: generatedName)
                        .lineLimit(1)
                }

                Section("Metadata") {
                    Toggle("Preserve Camera Metadata", isOn: $preserveMetadata)
                    Toggle("Include Location (GPS)", isOn: $includeLocation)
                        .disabled(!preserveMetadata)
                }

                if isPreparing {
                    Section { ProgressView("Rendering full resolution…") }
                }
            }
        }

        private func stagedResult(_ result: StagedSingleExport) -> some View {
            Form {
                // The actions and any failure come before the details, so retry and the Files
                // alternative stay on screen in the half-height sheet.
                Section("Ready for delivery") {
                    Label(result.fileName, systemImage: "photo")
                    #if DEBUG
                        if MobileUITestLaunch.current != nil {
                            Text("Reopened image")
                                .accessibilityElement()
                                .accessibilityIdentifier("mobile-export-reopened-image")
                                .accessibilityValue(reopenedImageDescription(result))
                        }
                    #endif
                    if let deliveryFailure {
                        Label(deliveryFailure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("mobile-single-image-delivery-failure")
                    }
                    Button(
                        isDeliveringToPhotos ? "Adding to Photos…" : "Add to Photos",
                        systemImage: "photo.badge.plus"
                    ) {
                        addToPhotos(result)
                    }
                    .disabled(isDeliveringToPhotos)
                    .accessibilityIdentifier("mobile-single-image-add-to-photos")
                    Button("Save or Share…", systemImage: "square.and.arrow.up") {
                        deliveryFailure = nil
                        isDeliveryPresented = true
                    }
                    .disabled(isDeliveringToPhotos)
                    .accessibilityIdentifier("mobile-single-image-deliver")
                }

                Section {
                    LabeledContent("Format", value: result.options.format.rawValue)
                    LabeledContent("Revision", value: String(result.revision))
                    if let lookName = result.lookName {
                        LabeledContent("Look", value: lookName)
                    }
                    if let attributes = try? FileManager.default.attributesOfItem(
                        atPath: result.fileURL.path),
                        let size = attributes[.size] as? Int64
                    {
                        LabeledContent(
                            "File Size",
                            value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                        )
                    }
                } footer: {
                    Text(
                        "Add the rendered file to Photos, or save it to Files and share it with another app."
                    )
                }
            }
        }

        #if DEBUG
            /// Reopen the staged file through UIKit so the app-level test checks the real encoded
            /// output without exposing the app container's temporary file URL to XCTest. The
            /// average green level shows whether the edit reached the pixels.
            private func reopenedImageDescription(_ result: StagedSingleExport) -> String {
                guard let cgImage = UIImage(contentsOfFile: result.fileURL.path)?.cgImage,
                    let space = CGColorSpace(name: CGColorSpace.sRGB)
                else { return "Unreadable" }
                var pixel = [UInt8](repeating: 0, count: 4)
                let sampled = pixel.withUnsafeMutableBytes { bytes -> Bool in
                    guard
                        let context = CGContext(
                            data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                            bytesPerRow: 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    else { return false }
                    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    return true
                }
                guard sampled else { return "Unreadable" }
                return [
                    "\(cgImage.width) × \(cgImage.height) pixels",
                    "green \(pixel[1])",
                    "asset \(result.assetID.map { "\($0)" } ?? "none")",
                    "revision \(result.revision)",
                ].joined(separator: ", ")
            }
        #endif

        private func beginPreparation() {
            guard !isPreparing else { return }
            isPreparing = true
            let currentOptions = options
            let currentName = generatedName
            preparationTask = Task { @MainActor in
                staged = await prepare(currentOptions, currentName)
                isPreparing = false
                preparationTask = nil
            }
        }

        private func addToPhotos(_ result: StagedSingleExport) {
            guard !isDeliveringToPhotos else { return }
            deliveryFailure = nil
            isDeliveringToPhotos = true
            Task { @MainActor in
                do {
                    // Returns only once Photos confirms the asset was added.
                    _ = try await deliverToPhotos(result)
                    staged = nil
                    dismiss()
                } catch {
                    deliveryFailure = "Photos delivery failed: \(error.localizedDescription)"
                }
                isDeliveringToPhotos = false
            }
        }
    }

    /// Presents the system's Files and sharing destinations for one already rendered file. The
    /// completion callback is the lifetime boundary: the owner keeps the source file until UIKit
    /// reports completion, cancellation, or provider failure.
    @MainActor
    struct MobileExportActivitySheet: UIViewControllerRepresentable {
        let fileURL: URL
        let completion: @MainActor (Bool, (any Error)?) -> Void

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(
                activityItems: [fileURL], applicationActivities: nil)
            controller.completionWithItemsHandler = { _, completed, _, error in
                Task { @MainActor in completion(completed, error) }
            }
            return controller
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
#endif
