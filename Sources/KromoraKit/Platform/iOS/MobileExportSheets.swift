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
        /// Set to finish an export an earlier launch left behind; the request is then unused.
        var resume: LedgerExportJob? = nil
    }

    /// The option state of both export sheets, so their formats, sizes, naming and metadata
    /// rules cannot drift apart.
    struct ExportFormFields {
        var content: ExportContent = .image
        var format: ExportFormat
        var quality: Double
        var colorSpace: WorkingSpace = .current
        var bitDepth: ExportBitDepth
        var alpha: ExportAlpha
        var sharpeningMedium: OutputSharpeningMedium = .none
        var sharpeningStrength: OutputSharpeningStrength = .standard
        var preserveMetadata = true
        var includeLocation = false
        var limitSize = false
        var longEdge = 2048
        var appendsLook: Bool
        var filenamePrefix: String
        var filenameSuffix: String

        init(format: ExportFormat, quality: Double, filenamePolicy: ExportFilenamePolicy) {
            self.format = format
            self.quality = quality
            bitDepth = format.defaultBitDepth
            alpha = format.defaultAlpha
            appendsLook = filenamePolicy.appendsLook
            filenamePrefix = filenamePolicy.prefix
            filenameSuffix = filenamePolicy.suffix
        }

        var filenamePolicy: ExportFilenamePolicy {
            ExportFilenamePolicy(
                appendsLook: appendsLook, prefix: filenamePrefix, suffix: filenameSuffix)
        }

        var options: ExportOptions {
            ExportOptions(
                format: format,
                quality: quality,
                sizing: limitSize ? .longEdge(longEdge) : .fullSize,
                colorSpace: colorSpace,
                bitDepth: bitDepth,
                alpha: alpha,
                filenamePolicy: filenamePolicy,
                metadata: preserveMetadata ? .preserve : .strip,
                // Location travels inside the metadata, so stripping it excludes location too.
                location: preserveMetadata && includeLocation ? .include : .exclude,
                outputSharpening: OutputSharpening(
                    medium: sharpeningMedium, strength: sharpeningStrength),
                content: content
            )
        }

        /// The name `source` would get under these options.
        func fileName(source: String, look: String?) -> String {
            options.fileName(source: source, look: look)
        }
    }

    /// The option sections both export forms share.
    struct ExportOptionSections: View {
        @Binding var fields: ExportFormFields
        let nameLabel: String
        let exampleName: String

        private func encoderAvailable(_ format: ExportFormat) -> Bool {
            (try? RenderCapabilityContract.validateOutput(.encoded(format: format, quality: 1))) != nil
        }

        var body: some View {
            Section("Content") {
                Picker("Export", selection: $fields.content) {
                    Text("Image").tag(ExportContent.image)
                    Text("Original + Settings").tag(ExportContent.originalBundle)
                }
                .accessibilityIdentifier("mobile-export-content")
            }
            if fields.content == .originalBundle {
                Section {
                    LabeledContent(nameLabel, value: exampleName)
                        .lineLimit(1)
                } footer: {
                    Text(
                        """
                        The bundle holds your original file unchanged, including any location (GPS) \
                        metadata, with its edit settings and a full-size TIFF rendering.
                        """
                    )
                }
            } else {
                imageSections
            }
        }

        @ViewBuilder
        private var imageSections: some View {
            Section("File") {
                Picker("Format", selection: $fields.format) {
                    ForEach(ExportFormat.allCases) { value in
                        Text(encoderAvailable(value) ? value.rawValue : "\(value.rawValue) (Unavailable)")
                            .tag(value)
                            .disabled(!encoderAvailable(value))
                    }
                }
                .onChange(of: fields.format) { _, format in
                    fields.bitDepth = format.defaultBitDepth
                    fields.alpha = format.defaultAlpha
                }
                if fields.format.supportsQuality {
                    VStack(alignment: .leading) {
                        LabeledContent("Quality", value: "\(Int(fields.quality * 100))%")
                        Slider(value: $fields.quality, in: 0.5...1, step: 0.01)
                            .accessibilityLabel("Export quality")
                    }
                }
                Picker("Bit Depth", selection: $fields.bitDepth) {
                    ForEach(fields.format.capabilities.bitDepths, id: \.self) { value in
                        Text("\(value.rawValue)-bit").tag(value)
                    }
                }
                Picker("Alpha", selection: $fields.alpha) {
                    ForEach(fields.format.capabilities.alphaModes, id: \.self) { value in
                        Text(value == .opaque ? "Opaque" : "Preserve").tag(value)
                    }
                }
                Picker("Color Space", selection: $fields.colorSpace) {
                    ForEach(WorkingSpace.allCases, id: \.self) { value in
                        Text(value == .displayP3 ? "Display P3" : "sRGB").tag(value)
                    }
                }
            }

            Section("Size") {
                Toggle("Resize Long Edge", isOn: $fields.limitSize)
                if fields.limitSize {
                    Picker("Long Edge", selection: $fields.longEdge) {
                        ForEach([1024, 2048, 4096, 8192], id: \.self) { edge in
                            Text("\(edge) px").tag(edge)
                        }
                    }
                }
            }

            Section("Naming") {
                Toggle("Append Look Name", isOn: $fields.appendsLook)
                TextField("Prefix", text: $fields.filenamePrefix)
                    .textInputAutocapitalization(.never)
                TextField("Suffix", text: $fields.filenameSuffix)
                    .textInputAutocapitalization(.never)
                LabeledContent(nameLabel, value: exampleName)
                    .lineLimit(1)
            }

            Section("Output Sharpening") {
                Picker("Medium", selection: $fields.sharpeningMedium) {
                    ForEach(OutputSharpeningMedium.allCases, id: \.self) { value in
                        Text(value.rawValue.capitalized).tag(value)
                    }
                }
                if fields.sharpeningMedium != .none {
                    Picker("Strength", selection: $fields.sharpeningStrength) {
                        ForEach(OutputSharpeningStrength.allCases, id: \.self) { value in
                            Text(value.rawValue.capitalized).tag(value)
                        }
                    }
                }
            }

            Section("Metadata") {
                Toggle("Preserve Camera Metadata", isOn: $fields.preserveMetadata)
                Toggle("Include Location (GPS)", isOn: $fields.includeLocation)
                    .disabled(!fields.preserveMetadata)
            }
        }
    }

    /// Batch options, progress and per-item results. The request is captured before the sheet
    /// opens; the workflow owns the rendered files until Photos, Files or sharing has them.
    @MainActor
    struct MobileBatchExportSheet: View {
        let request: ExportWorkflowCoordinator.BatchRequest
        let export: ExportCoordinator
        let workflow: ExportWorkflowCoordinator
        var resume: LedgerExportJob? = nil
        @Environment(\.dismiss) private var dismiss
        @State private var fields: ExportFormFields
        @State private var isRunning = false
        @State private var exportTask: Task<Void, Never>?
        @State private var staged: StagedBatchExport?
        @State private var failure: String?
        @State private var deliveryFailure: String?
        @State private var photos: BatchPhotosResult?
        @State private var isDeliveringToPhotos = false
        @State private var isDeliveryPresented = false
        @State private var isDelivered = false

        init(
            request: ExportWorkflowCoordinator.BatchRequest,
            export: ExportCoordinator,
            workflow: ExportWorkflowCoordinator,
            resume: LedgerExportJob? = nil
        ) {
            self.request = request
            self.export = export
            self.workflow = workflow
            self.resume = resume
            _fields = State(
                initialValue: ExportFormFields(
                    format: export.lastUsedFormat,
                    quality: export.lastUsedQuality,
                    filenamePolicy: export.lastUsedFilenamePolicy))
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let staged {
                        results(staged)
                    } else if isRunning || (resume != nil && failure == nil) {
                        progress
                    } else if resume != nil {
                        resumeFailure
                    } else {
                        optionsForm
                    }
                }
                .navigationTitle(
                    staged == nil ? sheetTitle : "Batch Results"
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if staged == nil {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(isRunning ? "Cancel Export" : "Close") {
                                if isRunning {
                                    export.cancelBatchExport()
                                } else {
                                    dismiss()
                                }
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            if let resume {
                                Button(isRunning ? "Exporting…" : "Retry") {
                                    startResume(resume.id)
                                }
                                .disabled(isRunning)
                            } else {
                                Button(isRunning ? "Exporting…" : "Export") { startExport() }
                                    .disabled(isRunning || request.items.isEmpty)
                            }
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                                .disabled(isDeliveringToPhotos)
                        }
                    }
                }
            }
            .interactiveDismissDisabled(isRunning || isDeliveringToPhotos)
            .sheet(isPresented: $isDeliveryPresented) {
                if let staged {
                    MobileExportActivitySheet(fileURLs: staged.files.map(\.url)) { completed, error in
                        isDeliveryPresented = false
                        deliveryFailure = workflow.finishStagedBatchDelivery(
                            staged, completed: completed, error: error)
                        if completed, error == nil { isDelivered = true }
                    }
                    .ignoresSafeArea()
                }
            }
            .task {
                if let resume, staged == nil { startResume(resume.id) }
            }
            .onDisappear {
                exportTask?.cancel()
                if staged != nil { workflow.discardStagedBatchExport() }
            }
        }

        private var resumeFailure: some View {
            Form {
                Section {
                    Label(failure ?? "", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Button("Discard Export", role: .destructive) {
                        if let resume { workflow.discardResumableExport(resume.id) }
                        dismiss()
                    }
                }
            }
        }

        private var sheetTitle: String {
            let count = resume?.items.count ?? request.items.count
            return count == 1 ? "Export 1 Photo" : "Export \(count) Photos"
        }

        private var optionsForm: some View {
            Form {
                if let failure {
                    Section {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
                ExportOptionSections(
                    fields: $fields, nameLabel: "Example Name", exampleName: exampleName)
            }
        }

        private var exampleName: String {
            guard let first = request.items.first else { return "" }
            return fields.fileName(
                source: ExportFilenamePolicy.sourceStem(name: first.name, url: first.url),
                look: (first.lut ?? request.lut)?.name)
        }

        private var progress: some View {
            Form {
                Section("Progress") {
                    ProgressView(value: export.batchProgress)
                    Text("\(export.batchCompleted) of \(export.batchTotal) complete")
                    if let current = export.batchCurrentItem { Text(current) }
                }
            }
        }

        private func results(_ result: StagedBatchExport) -> some View {
            let outcome = result.outcome
            let counts = "\(outcome.exported) exported, \(outcome.failed) failed"
            return List {
                Section {
                    Text(outcome.cancelled ? "Cancelled: \(counts)" : counts)
                        .accessibilityIdentifier("mobile-batch-summary")
                    if let deliveryFailure {
                        Label(deliveryFailure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    unconfirmedRows(result)
                    if isDelivered {
                        Label("Delivered", systemImage: "checkmark.circle")
                    } else if !result.files.isEmpty {
                        if result.content == .image {
                            Button(photosTitle, systemImage: "photo.badge.plus") {
                                addToPhotos(result)
                            }
                            .disabled(isDeliveringToPhotos)
                            .accessibilityIdentifier("mobile-batch-add-to-photos")
                        }
                        Button("Save or Share…", systemImage: "square.and.arrow.up") {
                            deliveryFailure = nil
                            isDeliveryPresented = true
                        }
                        .disabled(isDeliveringToPhotos)
                        .accessibilityIdentifier("mobile-batch-deliver")
                    }
                }
                if !isDelivered, outcome.failed > 0 || outcome.cancelled,
                    let jobID = result.jobID
                {
                    Section {
                        Button("Retry Unfinished Photos", systemImage: "arrow.clockwise") {
                            startResume(jobID, retryingFailed: true)
                        }
                        .disabled(isDeliveringToPhotos)
                        .accessibilityIdentifier("mobile-batch-retry")
                    }
                }
                Section("Photos") {
                    ForEach(Array(outcome.itemResults.enumerated()), id: \.offset) { index, item in
                        row(item, at: index)
                    }
                }
            }
        }

        private func row(_ item: ExportCoordinator.BatchItemResult, at index: Int) -> some View {
            let photosError = photos?.failures[index]
            let succeeded = item.state == .exported && photosError == nil
            var detail = item.outputName ?? item.reason ?? ""
            if let photosError {
                detail += " — not added to Photos: \(photosError)"
            } else if photos?.added.contains(index) == true {
                detail += " — added to Photos"
            } else if photos?.unconfirmed.contains(index) == true {
                detail += " — needs confirmation"
            } else if photos?.skipped.contains(index) == true {
                detail += " — skipped for Photos"
            }
            return VStack(alignment: .leading, spacing: 3) {
                Label(
                    item.name,
                    systemImage: succeeded ? "checkmark.circle.fill" : "exclamationmark.circle")
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("mobile-batch-item-\(index)")
        }

        /// Items whose Photos delivery was interrupted. Only the user can have them added again.
        @ViewBuilder
        private func unconfirmedRows(_ result: StagedBatchExport) -> some View {
            ForEach((photos?.unconfirmed ?? []).sorted(), id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        "\(result.outcome.itemResults[index].name) needs confirmation",
                        systemImage: "questionmark.circle")
                    Text("It may already be in Photos. Check there before adding it again.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Add Again") { resolve(result, index, retry: true) }
                            .accessibilityIdentifier("mobile-batch-confirm-retry-\(index)")
                        Button("Skip") { resolve(result, index, retry: false) }
                            .accessibilityIdentifier("mobile-batch-confirm-skip-\(index)")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isDeliveringToPhotos)
                }
            }
        }

        private func resolve(_ result: StagedBatchExport, _ index: Int, retry: Bool) {
            workflow.resolveUnconfirmedPhotos(result, item: index, retry: retry)
            photos?.unconfirmed.remove(index)
            if retry { addToPhotos(result) } else { photos?.skipped.insert(index) }
        }

        private func startResume(_ jobID: UUID, retryingFailed: Bool = false) {
            guard !isRunning else { return }
            isRunning = true
            failure = nil
            // The results give way to progress; the files stay with the workflow.
            staged = nil
            exportTask = Task { @MainActor in
                do {
                    let resumed = try await workflow.resumeExport(
                        jobID, retryingFailed: retryingFailed)
                    staged = resumed?.staged
                    photos = resumed?.photos
                    isDelivered = false
                    if resumed == nil, !Task.isCancelled {
                        failure = "This export is no longer available."
                    }
                } catch {
                    failure = error.localizedDescription
                }
                isRunning = false
                exportTask = nil
            }
        }

        private var photosTitle: String {
            if isDeliveringToPhotos { return "Adding to Photos…" }
            let failed = photos?.failures.count ?? 0
            return failed == 0 ? "Add to Photos" : "Retry \(failed) in Photos"
        }

        private func startExport() {
            guard !isRunning else { return }
            let options = fields.options
            isRunning = true
            failure = nil
            exportTask = Task { @MainActor in
                do {
                    staged = try await workflow.stageBatchExport(request: request, options: options)
                } catch {
                    failure = error.localizedDescription
                }
                isRunning = false
                exportTask = nil
            }
        }

        private func addToPhotos(_ result: StagedBatchExport) {
            guard !isDeliveringToPhotos else { return }
            deliveryFailure = nil
            isDeliveringToPhotos = true
            Task { @MainActor in
                let delivered = await workflow.deliverStagedBatchToPhotos(result)
                photos = delivered
                // With every file in Photos the workflow has released them.
                isDelivered = delivered.failures.isEmpty && delivered.unconfirmed.isEmpty
                isDeliveringToPhotos = false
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
        @State private var fields: ExportFormFields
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
            _fields = State(
                initialValue: ExportFormFields(
                    format: initialFormat, quality: initialQuality,
                    filenamePolicy: initialFilenamePolicy))
        }

        private var generatedName: String {
            fields.fileName(
                source: request.sourceStem ?? request.baseName, look: request.lut?.name)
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
                            .disabled(isPreparing || (fields.limitSize && fields.longEdge <= 0))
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
                    MobileExportActivitySheet(fileURLs: [staged.fileURL]) { completed, error in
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
                ExportOptionSections(
                    fields: $fields, nameLabel: "File Name", exampleName: generatedName)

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
                    if result.options.content == .image {
                        Button(
                            isDeliveringToPhotos ? "Adding to Photos…" : "Add to Photos",
                            systemImage: "photo.badge.plus"
                        ) {
                            addToPhotos(result)
                        }
                        .disabled(isDeliveringToPhotos)
                        .accessibilityIdentifier("mobile-single-image-add-to-photos")
                    }
                    Button("Save or Share…", systemImage: "square.and.arrow.up") {
                        deliveryFailure = nil
                        isDeliveryPresented = true
                    }
                    .disabled(isDeliveringToPhotos)
                    .accessibilityIdentifier("mobile-single-image-deliver")
                }

                Section {
                    LabeledContent(
                        "Format",
                        value: result.options.content == .originalBundle
                            ? "Original + Settings" : result.options.format.rawValue)
                    LabeledContent("Revision", value: String(result.revision))
                    if let lookName = result.lookName {
                        LabeledContent("Look", value: lookName)
                    }
                    if let size = stagedSize(of: result.fileURL) {
                        LabeledContent(
                            "File Size",
                            value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                        )
                    }
                } footer: {
                    Text(
                        result.options.content == .originalBundle
                            ? "Save the bundle to Files or share it with another app."
                            : """
                            Add the rendered file to Photos, or save it to Files and share it with \
                            another app.
                            """
                    )
                }
            }
        }

        /// The staged bytes: one file, or everything inside a bundle directory.
        private func stagedSize(of url: URL) -> Int64? {
            let files =
                (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil)) ?? [url]
            let sizes = files.compactMap {
                (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int64
            }
            return sizes.isEmpty ? nil : sizes.reduce(0, +)
        }

        #if DEBUG
            /// Reopen the staged file through UIKit so the app-level test checks the real encoded
            /// output without exposing the app container's temporary file URL to XCTest. The
            /// average green level shows whether the edit reached the pixels.
            private func reopenedImageDescription(_ result: StagedSingleExport) -> String {
                if result.options.content == .originalBundle {
                    return (try? OriginalSettingsBundle.verify(at: result.fileURL)) == nil
                        ? "Unreadable" : "Verified bundle"
                }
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
            let currentOptions = fields.options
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

    /// Presents the system's Files and sharing destinations for already rendered files, or for plain
    /// text. The completion callback is the lifetime boundary: the owner keeps the source files
    /// until UIKit reports completion, cancellation, or provider failure.
    @MainActor
    struct MobileExportActivitySheet: UIViewControllerRepresentable {
        private let items: [Any]
        private let completion: @MainActor (Bool, (any Error)?) -> Void

        init(fileURLs: [URL], completion: @escaping @MainActor (Bool, (any Error)?) -> Void) {
            items = fileURLs
            self.completion = completion
        }

        init(text: String, completion: @escaping @MainActor () -> Void) {
            items = [text]
            self.completion = { _, _ in completion() }
        }

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(
                activityItems: items, applicationActivities: nil)
            controller.completionWithItemsHandler = { _, completed, _, error in
                Task { @MainActor in completion(completed, error) }
            }
            return controller
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
#endif
