import Foundation
import CoreImage
import Darwin

/// Owns everything about writing images to disk: the single export, the batch
/// run, and the naming rules both share.
///
/// Each operation is split in two — a `perform…` core that takes an explicit
/// destination, and a thin `…Dialog` wrapper that runs the panel and calls it.
/// The panels can't run headless, so that seam is what makes export testable
/// at all.
///
/// Status and error text goes out through `onStatus`/`onError` rather than
/// being written here: the status bar and the alert belong to `AppViewModel`,
/// and this type has no business deciding how a failure is presented.
///
/// **Both the single and batch paths render through `RenderEngine`.** Neither takes a `CIImage`: they
/// take the `ImageSource` and the `EditDocument` and ask the engine to encode at `.full`. That is
/// what makes an export honour develop and adjustments, and it keeps grading in one funnel instead
/// of two loops that could each forget a step. No non-`Sendable` object is captured into a detached
/// task; the work happens inside the actor that owns the context.
///
/// Batch progress publishes through this object's own Observation boundary. The status bar observes the coordinator directly through `@Bindable` so export
/// progress never passes through AppViewModel's former root notification fan-in.
@MainActor
@Observable
final class ExportCoordinator {

    /// Every accepted single export, batch, Share render, and original bundle, by id. A job's
    /// completion removes only its own entry, so `isExporting` is "a job exists", never a flag an
    /// older job can clear under a newer one.
    private(set) var jobs: [ExportJobID: ExportJob] = [:] {
        didSet {
            if oldValue.isEmpty != jobs.isEmpty { onActivityChanged?(!jobs.isEmpty) }
        }
    }
    /// The most recent job to reach a terminal state.
    private(set) var lastFinishedJob: ExportJobRecord?
    var isExporting: Bool { !jobs.isEmpty }
    /// Holds or continues accepted exports across backgrounding. The Mac never backgrounds.
    @ObservationIgnored var backgroundJobs = BackgroundJobCoordinator()
    /// Set when shutdown begins and never cleared. A sheet that returns after this point must not
    /// start a job, because shutdown has already drained the registry and would not await it.
    private(set) var isShuttingDown = false
    /// Progress (0...1) during a multi-image "Export All" run.
    private(set) var batchProgress: Double = 0
    /// Number of items that have reached a terminal state in the current batch.
    private(set) var batchCompleted: Int = 0
    /// Total number of items in the current batch. Zero means that no batch is active.
    private(set) var batchTotal: Int = 0
    /// The source currently in the expensive decode/render/commit section.
    private(set) var batchCurrentItem: String?
    /// The format used by the most recently started export in this session.
    /// Both export dialogs use this to seed their accessory view.
    private(set) var lastUsedFormat: ExportFormat
    /// The compression quality of the most recently started export in this session.
    private(set) var lastUsedQuality: Double = 0.95
    /// Supplied by the app's settings owner at panel presentation time. It is a default only: the
    /// chosen export destination is never written back into the setting automatically.
    var defaultFolderURL: (() -> URL?)?

    var onStatus: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onExportCompleted: ((URL) -> Void)?
    /// Called after a batch has finished and its summary status is posted.
    var onBatchSettled: ((BatchOutcome) -> Void)?
    var onActivityChanged: ((Bool) -> Void)?

    /// The renderer. `any RenderEngining` rather than the concrete actor for the same reason
    /// `AppViewModel` holds one: a test can then assert *what was asked to be encoded* — which
    /// document, at which scale, in which format — without a GPU or a file on disk.
    /// Production exports use a second RenderEngine actor/context/queue. A full-resolution encode
    /// is non-preemptible once Core Image enters it, so a batch cannot monopolize the display actor.
    /// The batch loop remains serial, retaining only one full-size result at a time.
    private let exportEngine: any RenderEngining
    /// Optional post-commit Photos delivery. Keeping this injectable leaves core export tests
    /// independent of PhotoKit authorization and the user's library.
    private let photosDelivery: (any PhotosDelivering)?
    /// True while the batch setup is up, so a repeated command cannot stack a second setup.
    private var isPresentingSheet = false

    /// The edit store is used for batch items that have not been opened in the current session.
    /// `lutResolver` is deliberately a value-returning main-actor seam: the store owns edit values,
    /// while the app's Look library owns the non-Codable LUT table.
    var lutResolver: ((LUTID?, EditSourceReference?) -> CubeLUT?)?
    private let editStore: EditDocumentStore?

    func deliverAddOnly(
        fileURL: URL, filename: String, format: ExportFormat
    ) async throws -> PhotosDeliveryResult {
        guard let photosDelivery else {
            throw PhotosDeliveryError.libraryUnavailable("Photos delivery is unavailable")
        }
        return try await photosDelivery.deliverAddOnly(
            fileURL: fileURL, filename: filename, format: format
        )
    }

    init(
        engine: any RenderEngining = RenderEngine.shared,
        exportEngine: (any RenderEngining)? = nil,
        maskResolver: (any LocalMaskResolving)? = nil,
        editStore: EditDocumentStore? = nil,
        lutResolver: ((LUTID?, EditSourceReference?) -> CubeLUT?)? = nil,
        photosDelivery: (any PhotosDelivering)? = PhotoKitDelivery(),
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.lastUsedFilenamePolicy = defaults.data(forKey: Self.filenamePolicyKey)
            .flatMap { try? JSONDecoder().decode(ExportFilenamePolicy.self, from: $0) }
            ?? .sourceNameWithLook
        // Test renderers are deliberately shared so request assertions remain simple. The real
        // renderer gets isolated mutable Core Image state for export work.
        self.exportEngine = exportEngine ?? (engine is RenderEngine
            ? RenderEngine(maskResolver: maskResolver ?? DefaultLocalMaskResolver()) : engine)
        self.photosDelivery = photosDelivery
        self.editStore = editStore
        self.lutResolver = lutResolver
        self.lastUsedFormat = Self.defaultFormat
    }

    private static let defaultFormat: ExportFormat = .jpeg

    private static let filenamePolicyKey = "export.batchFilenamePolicy"

    /// The batch naming last used, persisted so the next Export All starts from it.
    private(set) var lastUsedFilenamePolicy: ExportFilenamePolicy {
        didSet {
            guard let data = try? JSONEncoder().encode(lastUsedFilenamePolicy) else { return }
            defaults.set(data, forKey: Self.filenamePolicyKey)
        }
    }
    private let defaults: UserDefaults

    // MARK: - Jobs

    func activeJobCount(of kind: ExportJobKind) -> Int {
        jobs.values.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) }
    }

    /// Accepts a job unless one is already running or shutdown has begun. A refused command gets a
    /// visible status and the running job is left alone; Share renders of one picker may overlap
    /// each other, but not a running export.
    func admitJob(_ kind: ExportJobKind, itemCount: Int = 1, announce: Bool = true) -> ExportJobID? {
        guard !isShuttingDown else {
            if announce { onStatus?(ExportJobBusyError(isQuitting: true).localizedDescription) }
            return nil
        }
        let conflicts = jobs.values.contains { !(kind == .share && $0.kind == .share) }
        guard !conflicts else {
            if announce { onStatus?(ExportJobBusyError().localizedDescription + " Wait for it to finish.") }
            return nil
        }
        let id = ExportJobID()
        var job = ExportJob(id: id, kind: kind, itemCount: itemCount)
        switch kind {
        case .single, .batch, .originalBundle:
            job.background = backgroundJobs.begin(
                ContinuedProcessingRequest(
                    title: itemCount == 1 ? "Exporting 1 photo" : "Exporting \(itemCount) photos",
                    itemCount: itemCount))
        case .share, .libraryDrag:
            break
        }
        jobs[id] = job
        return id
    }

    /// Hands the job's task to the registry so cancellation and shutdown reach it.
    func attach<Success: Sendable, Failure: Error>(
        _ task: Task<Success, Failure>, to id: ExportJobID
    ) {
        jobs[id]?.cancel = { task.cancel() }
        jobs[id]?.settled = { _ = await task.result }
    }

    /// Removes exactly this job. Calling it again, or for a job shutdown already cleared, is a no-op.
    func finishJob(_ id: ExportJobID, outcome: ExportJobOutcome = .completed) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        if outcome == .completed { job.background?.report(completed: job.itemCount) }
        job.background?.finish(success: outcome == .completed)
        lastFinishedJob = ExportJobRecord(id: id, kind: job.kind, outcome: outcome)
    }

    /// A job missing from the registry (cleared by shutdown) counts as cancelled.
    private func isCancellationRequested(_ id: ExportJobID) -> Bool {
        jobs[id]?.cancellationRequested ?? true
    }

    private func requestCancellation(of id: ExportJobID) {
        jobs[id]?.cancellationRequested = true
        jobs[id]?.cancel?()
    }

    /// Runs `operation` as a registered job and returns its result. A suspension that breaks an
    /// export runs it again in the foreground, so it must leave nothing behind when it throws. Cancelling the caller cancels
    /// the job, and shutdown cancels and awaits it. Throws `ExportJobBusyError` when refused; the
    /// refusal's status (busy, or quitting) is announced by `admitJob`.
    func runJob<Result: Sendable>(
        _ kind: ExportJobKind,
        itemCount: Int = 1,
        operation: @escaping @MainActor @Sendable () async throws -> Result
    ) async throws -> Result {
        guard let id = admitJob(kind, itemCount: itemCount) else {
            throw ExportJobBusyError(isQuitting: isShuttingDown)
        }
        let background = jobs[id]?.background
        let work = Task { @MainActor [weak self] in
            do {
                let value =
                    if let background {
                        try await background.run(operation)
                    } else {
                        try await operation()
                    }
                try Task.checkCancellation()
                self?.finishJob(id)
                return value
            } catch {
                self?.finishJob(id, outcome: error is CancellationError ? .cancelled : .failed)
                throw error
            }
        }
        attach(work, to: id)
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    // MARK: - Types

    /// One image to export, reduced to the `Sendable` bits. Deliberately not
    /// `ImageCollection.Item`: that carries an `NSImage` thumbnail we don't
    /// want crossing an actor boundary.
    struct BatchItem: Sendable {
        let url: URL?
        let data: Data?
        let name: String
        /// Stable identity used to find the item's persisted edit record. It is optional so the
        /// original panel-free API remains source-compatible for callers that only have a URL/data
        /// pair.
        /// A URL with no supplied identity stays `nil` here so construction does no file I/O; use
        /// `resolvedAssetID()` where the identity is needed.
        let assetID: PhotoAssetID?
        /// Opaque identity carried by the library source when available. The legacy `assetID` is
        /// retained for source compatibility, but it is never used as the persistence key.
        let portableIdentity: PortablePhotoIdentity?
        /// A source bookmark can outlive the folder scope that was active when the item was scanned.
        /// It is kept as data, never as an open security scope.
        let bookmarkData: Data?
        /// A live session snapshot wins over disk when the user edited this photo moments ago.
        /// `nil` means the coordinator should resolve the durable record.
        let document: EditDocument?
        /// An optional pre-resolved table for `document.lut`. When absent, the coordinator resolves
        /// the document's Look ID; a missing per-asset Look causes that item to fail.
        let lut: CubeLUT?

        init(
            url: URL?, data: Data?, name: String,
            assetID: PhotoAssetID? = nil,
            portableIdentity: PortablePhotoIdentity? = nil,
            bookmarkData: Data? = nil,
            document: EditDocument? = nil,
            lut: CubeLUT? = nil
        ) {
            self.url = url
            self.data = data
            self.name = name
            self.assetID = assetID ?? (url == nil ? data.map(PhotoAssetID.data) : nil)
            self.portableIdentity = portableIdentity
            self.bookmarkData = bookmarkData
            self.document = document
            self.lut = lut
        }

        /// The supplied identity, or the file-backed identity resolved off the calling actor.
        func resolvedAssetID() async -> PhotoAssetID? {
            if let assetID { return assetID }
            guard let url else { return nil }
            return await PhotoAssetID.resolveFile(url)
        }
    }

    /// Why one batch item was not written. Kept on the outcome because the live "Skipped …" status
    /// is replaced by the final summary a moment later.
    struct ItemFailure: Equatable, Sendable {
        let name: String
        let reason: String
    }

    /// The terminal state of one admitted batch item, in selection order.
    struct BatchItemResult: Equatable, Sendable {
        enum State: Equatable, Sendable { case exported, failed, notStarted }
        let name: String
        let state: State
        let outputName: String?
        let reason: String?
    }

    /// Equality compares the counts and flags only; `failures` is diagnostic text, so two outcomes
    /// that failed the same items for different reasons are still the same outcome.
    struct BatchOutcome: Equatable {
        let exported: Int
        let failed: Int
        let total: Int
        let cancelled: Bool
        let photosFailed: Int
        /// Written items whose document had edits (`isIdentity == false`).
        let editedExportCount: Int
        /// One entry per failed item, in batch order.
        let failures: [ItemFailure]
        /// Per-item terminal results, including items skipped after cancellation.
        let itemResults: [BatchItemResult]

        init(
            exported: Int, failed: Int, total: Int, cancelled: Bool = false,
            photosFailed: Int = 0, editedExportCount: Int = 0, failures: [ItemFailure] = [],
            itemResults: [BatchItemResult] = []
        ) {
            self.failures = failures
            self.itemResults = itemResults
            self.editedExportCount = editedExportCount
            self.exported = exported
            self.failed = failed
            self.total = total
            self.cancelled = cancelled
            self.photosFailed = photosFailed
        }

        var isCancelled: Bool { cancelled }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.exported == rhs.exported && lhs.failed == rhs.failed && lhs.total == rhs.total
                && lhs.cancelled == rhs.cancelled && lhs.photosFailed == rhs.photosFailed
                && lhs.editedExportCount == rhs.editedExportCount
        }
    }

    /// Receipts a resumable batch records while it runs.
    struct BatchJournal {
        /// The revisions resolved at admission, reported before the first render. A nil document is
        /// an item whose edit or Look could not be resolved.
        let admitted: @MainActor ([(assetID: PhotoAssetID?, document: EditDocument?)]) -> Void
        /// An item was written or failed, by its position in the batch.
        let settled: @MainActor (Int, BatchItemResult) -> Void
    }

    // MARK: - Naming

    // Pure and `nonisolated`: the batch loop needs them off the main actor.

    /// `‹photo›_‹LUT name›` — the shared stem for both export paths. Spaces in
    /// the LUT name become underscores so the result is shell-friendly.
    nonisolated static func exportBaseName(source: String, lut: CubeLUT?) -> String {
        let suffix = lut.map { "_" + $0.name.replacingOccurrences(of: " ", with: "_") } ?? ""
        return source + suffix
    }

    nonisolated static func defaultFileName(
        source: String,
        lut: CubeLUT?,
        format: ExportFormat
    ) -> String {
        exportBaseName(source: source, lut: lut) + "." + format.fileExtension
    }

    // MARK: - Single export

    /// Encode `document` over `source` at full resolution and write it to `url`.
    /// Panel-free, so tests can drive it directly.
    ///
    /// The encode happens inside the engine; the *write* deliberately does not. File I/O is not the
    /// GPU's business, and keeping it out here means the actor never touches the sandbox or a
    /// half-written file (the engine encodes to a staging URL the coordinator then commits).
    func performExport(
        source: ImageSource,
        assetID: PhotoAssetID? = nil,
        document: EditDocument,
        lut: CubeLUT?,
        format: ExportFormat,
        to url: URL
    ) {
        performExport(
            source: source, assetID: assetID, document: document, lut: lut,
            options: ExportOptions(format: format, destination: .file(url)), to: url
        )
    }

    /// Validate and start one export from a complete, panel-independent policy. Returns `false`
    /// when nothing started, so the caller can drop any state it set for this export.
    @discardableResult
    func performExport(
        source: ImageSource,
        assetID: PhotoAssetID? = nil,
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions,
        to url: URL,
        access: SecurityScopedResourceAccess? = nil
    ) -> Bool {
        do {
            try options.validate()
        } catch {
            access?.release()
            onError?("Export failed: \(error.localizedDescription)")
            return false
        }
        guard let jobID = admitJob(.single) else {
            access?.release()
            return false
        }
        lastUsedFormat = options.format
        onStatus?("Exporting...")

        let task = Task { [weak self, exportEngine, options, access] in
            var outcome = ExportJobOutcome.completed
            defer { self?.finishJob(jobID, outcome: outcome) }
            let destinationAccess = access ?? SecurityScopedResourceAccess.startAccessing(url)
            defer { destinationAccess?.release() }
            var interval = KromoraObservability.begin(.export, source: source, quality: .export)
            defer { interval.end() }
            do {
                try Task.checkCancellation()
                try await Self.export(RenderRequest(
                    source: source, assetID: assetID, document: document, lut: lut,
                    quality: .export,
                    output: .encoded(
                        format: options.format, quality: CGFloat(options.quality)
                    ),
                    space: options.colorSpace,
                    exportOptions: options
                ), using: exportEngine, to: url, scopedFileURL: destinationAccess != nil)
                self?.onExportCompleted?(url)
                if let photos = options.photos, let delivery = self?.photosDelivery {
                    do {
                        let result = try await delivery.deliver(
                            fileURL: url,
                            filename: url.lastPathComponent,
                            format: options.format,
                            options: photos
                        )
                        self?.reportPhotosSuccess(result, filename: url.lastPathComponent)
                    } catch {
                        self?.onStatus?("Exported: \(url.lastPathComponent)")
                        self?.onError?("Photos delivery failed; the file is safe at \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                } else {
                    self?.onStatus?("Exported: \(url.lastPathComponent)")
                }
            } catch {
                outcome = error is CancellationError ? .cancelled : .failed
                self?.onError?("Export failed: \(error.localizedDescription)")
            }
        }
        attach(task, to: jobID)
        return true
    }

    /// Render and encode one image without writing it or touching export status. Share uses this to
    /// render lazily, when the user picks a service.
    func renderEncodedData(
        source: ImageSource,
        assetID: PhotoAssetID?,
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions
    ) async throws -> Data {
        try options.validate()
        return try await exportEngine.render(encodedRequest(
            source: source, assetID: assetID, document: document, lut: lut, options: options
        )).data
    }

    /// Encode one full-size rendering straight into `stagingURL`, so the bytes never sit in memory.
    /// Original + settings bundles use this for their companion. The caller owns `stagingURL` and
    /// removes it on failure; the engine's own encode also removes what it wrote when it throws.
    func encodeRendering(
        source: ImageSource,
        assetID: PhotoAssetID?,
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions,
        to stagingURL: URL
    ) async throws {
        try options.validate()
        try await exportEngine.encode(encodedRequest(
            source: source, assetID: assetID, document: document, lut: lut, options: options
        ), to: stagingURL)
    }

    /// Writes `source`, its edit and a rendered companion as one checksum-verified bundle directory.
    /// The original is copied byte for byte, so its embedded metadata (location included) travels
    /// with it; the companion excludes location. The directory is published atomically.
    func writeOriginalBundle(
        source: ImageSource,
        assetID: PhotoAssetID?,
        document: EditDocument,
        lut: CubeLUT?,
        sourceName: String,
        to destination: URL
    ) async throws {
        let options = OriginalBundleCompanionPolicy.options()
        let stem = URL(fileURLWithPath: sourceName).deletingPathExtension().lastPathComponent
        let companionName =
            "\(stem.isEmpty ? "Photo" : stem)_rendered.\(options.format.fileExtension)"
        // The companion streams into the bundle's staging folder; it is never held in memory.
        let rendered = OriginalSettingsBundle.RenderedCompanion(filename: companionName) { url in
            try await self.encodeRendering(
                source: source, assetID: assetID, document: document, lut: lut,
                options: options, to: url
            )
        }
        try await OriginalSettingsBundle.create(
            source: source,
            sourceName: sourceName,
            document: document,
            destination: destination,
            locationMetadataIncluded: true,
            rendered: rendered
        )
    }

    /// The full-size export request both the in-memory and streamed encodes render, so the same
    /// options always produce the same pixels and metadata.
    private func encodedRequest(
        source: ImageSource,
        assetID: PhotoAssetID?,
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions
    ) -> RenderRequest {
        RenderRequest(
            source: source, assetID: assetID, document: document, lut: lut,
            quality: .export,
            output: .encoded(format: options.format, quality: CGFloat(options.quality)),
            space: options.colorSpace,
            exportOptions: options
        )
    }

    /// Renders one batch item to encoded data without writing it, for lazy Share. The item's own
    /// edit snapshot wins; `document` and `lut` apply only when the item carries none.
    func renderEncodedData(
        for item: BatchItem, document: EditDocument, lut: CubeLUT?, options: ExportOptions
    ) async throws -> Data {
        try await renderEncodedOutput(for: item, document: document, lut: lut, options: options).data
    }

    /// As `renderEncodedData(for:...)`, also reporting whether the resolved document changes the
    /// image (identity output is not an edited finish).
    func renderEncodedOutput(
        for item: BatchItem, document: EditDocument, lut: CubeLUT?, options: ExportOptions
    ) async throws -> (data: Data, isEdited: Bool) {
        try options.validate()
        guard let sourceAccess = await Self.sourceAccess(for: item, using: exportEngine) else {
            throw ImageError.exportFailed
        }
        let itemAssetID = await item.resolvedAssetID()
        let resolution = try await resolvedDocument(for: item, assetID: itemAssetID, fallback: document)
        let itemLUT = try resolvedLUT(for: item, resolution: resolution, fallback: lut)
        let hasSourceScope = sourceAccess.url?.startAccessingSecurityScopedResource() ?? false
        defer {
            if hasSourceScope { sourceAccess.url?.stopAccessingSecurityScopedResource() }
        }
        let data = try await exportEngine.render(RenderRequest(
            source: sourceAccess.source, assetID: itemAssetID, document: resolution.document,
            lut: itemLUT, quality: .export,
            output: .encoded(format: options.format, quality: CGFloat(options.quality)),
            space: options.colorSpace,
            exportOptions: options
        )).data
        return (data, !resolution.document.isIdentity)
    }

    /// Start a single export using the file destination embedded in options.
    func performExport(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions
    ) {
        guard case .file(let url)? = options.destination else {
            onError?("Export failed: a file destination is required.")
            return
        }
        performExport(source: source, document: document, lut: lut, options: options, to: url)
    }

    // MARK: - Batch export

    /// Ask `delivery` for the batch setup (settings, then a folder), then render `document` over every
    /// item and write the results into the confirmed folder. Nothing starts until the delivery
    /// confirms a choice.
    func batchExportDialog(
        items: [BatchItem], document: EditDocument, lut: CubeLUT?,
        using delivery: any ExportDelivering
    ) {
        guard !items.isEmpty else {
            onStatus?("Import a set of images first (Export All works on the filmstrip)")
            return
        }

        guard !isPresentingSheet else { return }
        guard !isShuttingDown else {
            onStatus?(ExportJobBusyError(isQuitting: true).localizedDescription)
            return
        }
        guard !isExporting else {
            onStatus?(ExportJobBusyError().localizedDescription + " Wait for it to finish.")
            return
        }
        isPresentingSheet = true
        let defaultFolder = defaultFolderURL?()
        Task { [weak self] in
            guard let self else { return }
            defer { self.isPresentingSheet = false }
            let firstItem = items[0]
            let exampleLook: String?
            do {
                let resolution = try await self.resolvedDocument(
                    for: firstItem, assetID: firstItem.assetID, fallback: document
                )
                exampleLook = try self.resolvedLUT(
                    for: firstItem, resolution: resolution, fallback: lut
                )?.name
            } catch {
                exampleLook = nil
            }
            let exampleStem = ExportFilenamePolicy.sourceStem(name: firstItem.name, url: firstItem.url)
            let isSingle = items.count == 1
            let naming = isSingle ? nil : BatchExportNaming(
                policy: self.lastUsedFilenamePolicy,
                exampleStem: exampleStem,
                exampleLook: exampleLook
            )
            let setup = BatchExportSetup(
                items: items,
                defaultFolderURL: defaultFolder,
                format: self.lastUsedFormat,
                quality: self.lastUsedQuality,
                photosAvailable: self.photosDelivery != nil,
                batchNaming: naming,
                // The default honors the remembered prefix/suffix/Look rule, but the typed name
                // itself is one-off and never becomes the batch rule.
                singleName: isSingle
                    ? self.lastUsedFilenamePolicy.baseName(source: exampleStem, look: exampleLook) : nil
            )
            // Step 1 (settings) then Step 2 (folder) belong to the delivery; Back is its concern too.
            // Nothing starts without a confirmed folder.
            guard let choice = await delivery.chooseBatchExport(setup) else { return }
            self.startBatchExport(items: items, document: document, lut: lut, choice: choice)
        }
    }

    private func startBatchExport(
        items: [BatchItem], document: EditDocument, lut: CubeLUT?, choice: BatchExportChoice
    ) {
        let folder = choice.folder
        let access = SecurityScopedResourceAccess.systemGranted(for: folder)
        // A job may have started while the setup was up.
        guard let jobID = admitJob(.batch, itemCount: items.count) else {
            access.release()
            return
        }
        // Record the choice as soon as the dialog completes, before the async batch starts.
        let options = choice.options
        lastUsedFormat = options.format
        lastUsedQuality = options.quality
        // A single photo's typed name is one-off; only a batch rule is remembered.
        let singleOutputName = choice.singleOutputName
        if singleOutputName == nil { lastUsedFilenamePolicy = options.filenamePolicy }
        let task = Task { [weak self, access] in
            guard let self else {
                access.release()
                return BatchOutcome(exported: 0, failed: items.count, total: items.count)
            }
            return await self.performBatchExport(
                items, document: document, lut: lut, options: options, to: folder,
                access: access, jobID: jobID, singleOutputName: singleOutputName
            )
        }
        attach(task, to: jobID)
    }

    /// Stop starting new items. If the renderer is at a cooperative cancellation point it also
    /// stops the current render; otherwise the current item finishes without being committed and
    /// the loop exits before another source is touched.
    func cancelBatchExport() {
        guard batchTotal > 0,
              let id = jobs.values.first(where: { $0.kind == .batch })?.id else { return }
        requestCancellation(of: id)
        onStatus?("Cancelling export…")
    }

    /// Closes job admission without suspending. The app's teardown suspends many times before it
    /// reaches `shutdown()`, so it calls this first: a command or sheet that returns in the meantime
    /// is refused instead of admitted into a drain that has not started.
    func beginShutdown() {
        isShuttingDown = true
    }

    /// Cancel single and batch export work and wait for any renderer or disk operation to finish.
    /// This is intentionally separate from the user-facing batch cancellation status flow.
    func shutdown() async {
        beginShutdown()
        // Admission is closed, so this snapshot is every job that will ever need draining.
        let active = Array(jobs.keys)
        for id in active { requestCancellation(of: id) }
        for id in active { await jobs[id]?.settled?() }
        for id in active { finishJob(id, outcome: .cancelled) }
        batchProgress = 0
        batchCompleted = 0
        batchTotal = 0
        batchCurrentItem = nil
    }

    /// The batch core. Renders each item through the engine with progress; an
    /// image that fails to decode or encode is counted and skipped, never
    /// aborting the run. Returns the tally so callers (and tests) can assert on it.
    ///
    /// The fallback `document`/`lut` arguments are retained for callers that intentionally want to
    /// apply one look to a set. A `BatchItem` with a live snapshot or a durable record always wins,
    /// which is what current/selected export uses.
    ///
    /// **Not memoized, deliberately.** The engine's developed-source memo only covers preview
    /// scales; a batch renders N *different* images at `.full`, so a memo would hold one
    /// full-resolution intermediate per item and never see a hit. See §6.
    @discardableResult
    func performBatchExport(
        _ items: [BatchItem],
        document: EditDocument,
        lut: CubeLUT?,
        format: ExportFormat,
        to folder: URL
    ) async -> BatchOutcome {
        await performBatchExport(
            items, document: document, lut: lut,
            options: ExportOptions(format: format, destination: .folder(folder)), to: folder
        )
    }

    /// Start a batch export using the folder destination embedded in options.
    @discardableResult
    func performBatchExport(
        _ items: [BatchItem],
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions
    ) async -> BatchOutcome {
        guard case .folder(let folder)? = options.destination else {
            onError?("Export failed: a folder destination is required.")
            return BatchOutcome(exported: 0, failed: items.count, total: items.count)
        }
        return await performBatchExport(
            items, document: document, lut: lut, options: options, to: folder
        )
    }

    /// Admits a batch and runs it as an attached task, so cancellation interrupts the current
    /// render and shutdown awaits the job, as for a batch started from the setup panel.
    func runBatchExport(
        _ items: [BatchItem],
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions,
        to folder: URL,
        journal: BatchJournal? = nil
    ) async -> BatchOutcome {
        guard let jobID = admitJob(.batch, itemCount: items.count) else {
            return BatchOutcome(exported: 0, failed: items.count, total: items.count)
        }
        let task = Task {
            await performBatchExport(
                items, document: document, lut: lut, options: options, to: folder, jobID: jobID,
                journal: journal
            )
        }
        attach(task, to: jobID)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Batch export using a complete, panel-independent policy.
    @discardableResult
    func performBatchExport(
        _ items: [BatchItem],
        document: EditDocument,
        lut: CubeLUT?,
        options: ExportOptions,
        to folder: URL,
        access: SecurityScopedResourceAccess? = nil,
        jobID admittedJob: ExportJobID? = nil,
        singleOutputName: String? = nil,
        journal: BatchJournal? = nil
    ) async -> BatchOutcome {
        defer { access?.release() }
        do {
            try options.validate()
        } catch {
            if let admittedJob { finishJob(admittedJob, outcome: .failed) }
            onError?("Export failed: \(error.localizedDescription)")
            return BatchOutcome(exported: 0, failed: items.count, total: items.count)
        }

        // The panel path admits the job before its task starts; a direct caller is admitted here.
        guard let jobID = admittedJob ?? admitJob(.batch, itemCount: items.count) else {
            return BatchOutcome(exported: 0, failed: items.count, total: items.count)
        }
        lastUsedFormat = options.format
        lastUsedQuality = options.quality
        if singleOutputName == nil { lastUsedFilenamePolicy = options.filenamePolicy }
        batchProgress = 0
        batchCompleted = 0
        batchTotal = items.count
        batchCurrentItem = nil
        // Copy the value-only work list before any async suspension. The caller may continue
        // changing its live library selection while the panel-free operation is running, but that
        // must never add, remove, or reorder work in this batch.
        let operationItems = Array(items)
        // Resolve every durable revision and Look before rendering the first item. A queued
        // photo may be edited while an earlier encode is running, but this job must retain
        // the revisions it admitted. Keep resolution failures attached to their own items.
        var snapshots: [(PhotoAssetID?, Result<(EditDocument, CubeLUT?), any Error>)] = []
        for item in operationItems {
            let assetID = await item.resolvedAssetID()
            do {
                let resolution = try await resolvedDocument(
                    for: item, assetID: assetID, fallback: document)
                let itemLUT = try resolvedLUT(for: item, resolution: resolution, fallback: lut)
                snapshots.append((assetID, .success((resolution.document, itemLUT))))
            } catch {
                snapshots.append((assetID, .failure(error)))
            }
        }
        journal?.admitted(
            snapshots.map { (assetID: $0.0, document: try? $0.1.get().0) })
        let total = operationItems.count
        onStatus?("Exporting 0 of \(total)…")

        var exported = 0
        var failed = 0
        var photosFailed = 0
        var editedExportCount = 0
        var failures: [ItemFailure] = []
        var cancelled = false
        var itemResults: [BatchItemResult] = [] {
            didSet {
                guard itemResults.count > oldValue.count, let result = itemResults.last,
                    result.state != .notStarted
                else { return }
                journal?.settled(itemResults.count - 1, result)
            }
        }

        // Reserve destinations in selection order before each render starts. The batch remains
        // serial to keep at most one full-resolution raster and encoded Data alive, while the
        // reservation set makes duplicate names deterministic and collision-free.
        var reservedPaths = Set<String>()

        let hasDestinationScope = access == nil && folder.startAccessingSecurityScopedResource()
        defer {
            if hasDestinationScope { folder.stopAccessingSecurityScopedResource() }
        }

        let background = jobs[jobID]?.background

        for (item, snapshot) in zip(operationItems, snapshots) {
            // Held here while backgrounded without a grant; a cancellation is seen just below.
            try? await background?.waitUntilRunnable()
            guard !Task.isCancelled, !isCancellationRequested(jobID) else {
                cancelled = true
                break
            }
            batchCurrentItem = item.name
            onStatus?("Exporting \(batchCompleted) of \(total)… \(item.name)")
            if let sourceAccess = await Self.sourceAccess(for: item, using: exportEngine) {
                let source = sourceAccess.source
                let itemAssetID = snapshot.0
                let itemDocument: EditDocument
                let itemLUT: CubeLUT?
                do {
                    (itemDocument, itemLUT) = try snapshot.1.get()
                } catch {
                    failed += 1
                    failures.append(ItemFailure(name: item.name, reason: error.localizedDescription))
                    itemResults.append(
                        BatchItemResult(
                            name: item.name, state: .failed, outputName: nil,
                            reason: error.localizedDescription))
                    onStatus?("Skipped \(item.name): \(error.localizedDescription)")
                    let done = exported + failed
                    batchCompleted = done
                    batchProgress = Double(done) / Double(total)
                    continue
                }
                guard !Task.isCancelled, !isCancellationRequested(jobID) else {
                    cancelled = true
                    break
                }
                // A typed single-photo name is used as written; otherwise derive it from the source
                // name without its file extension (`DSC001.ARW` -> `DSC001`).
                let base = (operationItems.count == 1 ? singleOutputName : nil)
                    ?? options.baseName(
                        source: ExportFilenamePolicy.sourceStem(name: item.name, url: item.url),
                        look: itemLUT?.name
                    )
                let dest = uniqueExportURL(
                    in: folder, base: base, ext: options.fileExtension,
                    reservedPaths: reservedPaths
                )
                reservedPaths.insert(dest.standardizedFileURL.path)
                var committed = false
                do {
                    try Task.checkCancellation()
                    guard !isCancellationRequested(jobID) else { throw CancellationError() }
                    let hasSourceScope = sourceAccess.url?.startAccessingSecurityScopedResource() ?? false
                    defer {
                        if hasSourceScope { sourceAccess.url?.stopAccessingSecurityScopedResource() }
                    }
                    var interval = KromoraObservability.begin(.export, source: source, quality: .export)
                    defer { interval.end() }
                    // Leaves nothing at `dest` when it throws, so a suspended item can be redone.
                    let render: @MainActor @Sendable () async throws -> Void = {
                        [self, exportEngine] in
                        if options.content == .originalBundle {
                            try await writeOriginalBundle(
                                source: source, assetID: itemAssetID, document: itemDocument,
                                lut: itemLUT,
                                sourceName: OriginalSettingsBundle.originalName(item.name, source: source),
                                to: dest)
                        } else {
                            try await Self.export(RenderRequest(
                                source: source, assetID: itemAssetID, document: itemDocument,
                                lut: itemLUT, quality: .export,
                                output: .encoded(
                                    format: options.format, quality: CGFloat(options.quality)
                                ),
                                space: options.colorSpace,
                                exportOptions: options
                            ), using: exportEngine, to: dest, beforeCommit: {
                                guard !self.isCancellationRequested(jobID) else {
                                    throw CancellationError()
                                }
                            })
                        }
                    }
                    if let background {
                        try await background.run(render)
                    } else {
                        try await render()
                    }
                    committed = true
                    try Task.checkCancellation()
                    guard !isCancellationRequested(jobID) else { throw CancellationError() }
                    exported += 1
                    itemResults.append(
                        BatchItemResult(
                            name: item.name, state: .exported, outputName: dest.lastPathComponent,
                            reason: nil))
                    if !itemDocument.isIdentity { editedExportCount += 1 }
                    if let photos = options.photos, let delivery = photosDelivery {
                        do {
                            let result = try await delivery.deliver(
                                fileURL: dest,
                                filename: dest.lastPathComponent,
                                format: options.format,
                                options: photos
                            )
                            if let warning = result.warning {
                                photosFailed += 1
                                onStatus?("Exported \(item.name); Photos warning: \(warning)")
                            }
                        } catch {
                            photosFailed += 1
                            onStatus?("Exported \(item.name); Photos delivery failed: \(error.localizedDescription)")
                        }
                    }
                } catch is CancellationError {
                    // Cancellation can arrive after the atomic move but before the caller resumes.
                    // That output was never reported as a completed item, so do not leave it behind.
                    // Before the move, anything at `dest` belongs to someone else.
                    if committed { try? FileManager.default.removeItem(at: dest) }
                    cancelled = true
                    break
                } catch {
                    failed += 1
                    failures.append(ItemFailure(name: item.name, reason: error.localizedDescription))
                    itemResults.append(
                        BatchItemResult(
                            name: item.name, state: .failed, outputName: nil,
                            reason: error.localizedDescription))
                    onStatus?("Skipped \(item.name): \(error.localizedDescription)")
                }
            } else {
                failed += 1
                failures.append(ItemFailure(name: item.name, reason: "source unavailable"))
                itemResults.append(
                    BatchItemResult(
                        name: item.name, state: .failed, outputName: nil,
                        reason: "source unavailable"))
                onStatus?("Skipped \(item.name): source unavailable")
            }

            let done = exported + failed
            batchCompleted = done
            batchProgress = Double(done) / Double(total)
            background?.report(completed: done)
            onStatus?("Exporting \(done) of \(total)…")
        }

        cancelled = cancelled || Task.isCancelled || isCancellationRequested(jobID)
        if cancelled {
            for item in operationItems.dropFirst(itemResults.count) {
                itemResults.append(
                    BatchItemResult(
                        name: item.name, state: .notStarted, outputName: nil,
                        reason: "Cancelled"))
            }
        }
        let outcome = BatchOutcome(
            exported: exported,
            failed: failed,
            total: total,
            cancelled: cancelled,
            photosFailed: photosFailed,
            editedExportCount: editedExportCount,
            failures: failures,
            itemResults: itemResults
        )
        batchProgress = 0
        batchCompleted = 0
        batchTotal = 0
        batchCurrentItem = nil
        finishJob(jobID, outcome: cancelled ? .cancelled : .completed)
        onStatus?(Self.summary(for: outcome, folder: folder))
        onBatchSettled?(outcome)
        return outcome
    }

    /// Encode `request` straight to a staging file, then commit it to `url`.
    ///
    /// The engine streams the encoded bytes to disk (`CGImageDestinationCreateWithURL`), so no
    /// encoded `Data` is held in memory. A normal destination is staged beside itself as a
    /// `.partial` file and moved into place; the move does not replace an existing destination, which
    /// protects an already-exported file even if another process creates the same name after
    /// reservation. A panel-selected file (`scopedFileURL`) only grants access to that exact URL, so
    /// the encode stages in the temporary directory and the bytes are then streamed into the
    /// exclusively created selection. Cancellation or failure removes the staging file.
    private static func export(
        _ request: RenderRequest,
        using engine: any RenderEngining,
        to url: URL,
        scopedFileURL: Bool = false,
        beforeCommit: () throws -> Void = {}
    ) async throws {
        let stagingURL: URL
        if scopedFileURL {
            stagingURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                "\(UUID().uuidString).partial"
            )
        } else {
            stagingURL = url.deletingLastPathComponent().appendingPathComponent(
                ".\(url.lastPathComponent).\(UUID().uuidString).partial"
            )
        }
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: stagingURL) }
        }

        try Task.checkCancellation()
        try await engine.encode(request, to: stagingURL)
        try Task.checkCancellation()
        try beforeCommit()
        if scopedFileURL {
            try await Self.copyStagedFile(at: stagingURL, toSelectedFile: url)
            // The copy leaves the staging file behind; the deferred cleanup removes it.
            try Task.checkCancellation()
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: url)
            committed = true
        }
    }

    /// Create a panel-selected file without touching its parent directory. The save-panel grant
    /// authorizes this exact URL; the exclusive create also preserves the export path's
    /// no-overwrite behavior while ensuring a failed write removes only the file we created.
    /// The bytes are copied in bounded chunks so a large TIFF is never resident.
    @concurrent private static func copyStagedFile(at stagingURL: URL, toSelectedFile url: URL) async throws {
        let descriptor = url.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o666))
        }
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            let reader = try FileHandle(forReadingFrom: stagingURL)
            defer { try? reader.close() }
            while let chunk = try reader.read(upToCount: 4 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                try handle.write(contentsOf: chunk)
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// A resolved source plus the URL that may need a temporary security scope. The source itself
    /// always points at the original URL/data; it never points at a thumbnail or preview bitmap.
    private struct SourceAccess: Sendable {
        let source: ImageSource
        let url: URL?
    }

    /// How to reproduce a batch item, as an `ImageSource`.
    ///
    /// The source is admitted through the export engine so `nativeExtent` is the decoder's real,
    /// oriented size, as it is for the editor. Anything that regenerates a semantic mask at export
    /// sizes its analysis image from that extent (`AnalysisImageFactory.make` rejects `.zero`), and
    /// the extent is part of the source's cache identity, so an editor-resolved mask is only reused
    /// when both sides agree on it. Preparation reads the header (standard) or opens the renderer's
    /// RAW session without touching `outputImage`; the session is reused by the render that follows.
    /// If the engine cannot prepare the source, the unmeasured source is kept and the render reports
    /// its own failure.
    private static func sourceAccess(
        for item: BatchItem, using engine: any RenderEngining
    ) async -> SourceAccess? {
        if let url = item.url {
            let resolved = resolveScopedURL(url: url, bookmarkData: item.bookmarkData)
            let hasScope = resolved.startAccessingSecurityScopedResource()
            defer { if hasScope { resolved.stopAccessingSecurityScopedResource() } }
            let source = await ImageSource.resolve(url: resolved, nativeExtent: .zero)
            let prepared = await engine.prepareSource(source)?.source ?? source
            return SourceAccess(source: prepared, url: resolved)
        }
        if let data = item.data {
            let source = ImageSource(data: data, nativeExtent: .zero)
            let prepared = await engine.prepareSource(source)?.source ?? source
            return SourceAccess(source: prepared, url: nil)
        }
        return nil
    }

    private static func resolveScopedURL(url: URL, bookmarkData: Data?) -> URL {
        guard let bookmarkData else { return url }
        var isStale = false
        guard let resolved = try? SecurityScopedBookmark.resolve(bookmarkData, isStale: &isStale) else {
            return url
        }
        return resolved
    }

    /// Which edit one batch item exports, and whether it is that item's own.
    ///
    /// An item with a live snapshot or a durable record always exports that edit. A healthy package
    /// asset with no saved edit exports neutral. Only an item with no store identity at all (a
    /// caller exporting loose files) takes the caller's `fallback`; the active photo's edit is never
    /// substituted for a package asset whose own edit could not be established.
    private struct DocumentResolution {
        let document: EditDocument
        let isPerAsset: Bool
        /// The item's package identity, so its Look resolves from its own saved revision.
        var reference: EditSourceReference? = nil
    }

    private struct ItemExportError: LocalizedError {
        let errorDescription: String?
    }

    private func resolvedDocument(
        for item: BatchItem, assetID: PhotoAssetID?, fallback: EditDocument
    ) async throws -> DocumentResolution {
        let reference = assetID.map {
            EditSourceReference(assetID: $0, portableIdentity: item.portableIdentity, url: item.url)
        }
        if let document = item.document {
            return DocumentResolution(document: document, isPerAsset: true, reference: reference)
        }
        guard let editStore, let reference else {
            return DocumentResolution(document: fallback, isPerAsset: false)
        }
        let result = await editStore.load(for: reference)
        guard result.isUsableForPrefetch else {
            throw ItemExportError(
                errorDescription: "its saved edit could not be read (\(result.status.message ?? "unreadable"))"
            )
        }
        return DocumentResolution(
            document: result.found ? result.document : EditDocument(), isPerAsset: true,
            reference: reference
        )
    }

    /// The Look for one item. A per-asset document that names a Look which cannot be loaded fails
    /// the item rather than exporting without it and reporting a fully reproduced edit.
    private func resolvedLUT(
        for item: BatchItem, resolution: DocumentResolution, fallback lut: CubeLUT?
    ) throws -> CubeLUT? {
        if let itemLUT = item.lut { return itemLUT }
        let lutID = resolution.document.lut.lutID
        let resolved = lutResolver?(lutID, resolution.reference)
        if resolution.isPerAsset {
            if lutID != nil, resolved == nil {
                throw ItemExportError(errorDescription: "its Look could not be loaded")
            }
            return resolved
        }
        return resolved ?? lut
    }

    /// The line shown when a batch finishes.
    nonisolated static func summary(for outcome: BatchOutcome, folder: URL) -> String {
        let destination = folder.lastPathComponent
        if outcome.cancelled {
            let processed = outcome.exported + outcome.failed
            let remaining = max(0, outcome.total - processed)
            return "Export cancelled after \(processed) of \(outcome.total) (\(outcome.exported) exported, \(outcome.failed) failed\(failureDetail(for: outcome)), \(remaining) not started)\(photosSummary(for: outcome)) to \(destination)"
        }
        if outcome.failed == 0 {
            let plural = outcome.exported == 1 ? "" : "s"
            return "Exported \(outcome.exported) image\(plural)\(photosSummary(for: outcome)) to \(destination)"
        }
        return "Exported \(outcome.exported) of \(outcome.total) (\(outcome.failed) failed\(failureDetail(for: outcome)))\(photosSummary(for: outcome)) to \(destination)"
    }

    /// The first failure's reason, so the final status line says why rather than only how many.
    nonisolated private static func failureDetail(for outcome: BatchOutcome) -> String {
        guard let first = outcome.failures.first else { return "" }
        let more = outcome.failures.count > 1 ? "; first" : ""
        return "\(more): \(first.name): \(first.reason)"
    }

    private func reportPhotosSuccess(_ result: PhotosDeliveryResult, filename: String) {
        if let warning = result.warning {
            onStatus?("Exported: \(filename); Photos warning: \(warning)")
        } else if result.albumAdded {
            onStatus?("Exported: \(filename) and added to Photos album")
        } else {
            onStatus?("Exported: \(filename) and added to Photos")
        }
    }

    nonisolated private static func photosSummary(for outcome: BatchOutcome) -> String {
        guard outcome.photosFailed > 0 else { return "" }
        return " (Photos: \(outcome.photosFailed) failed)"
    }
}

// MARK: - Naming helpers

/// A non-colliding `base.ext` URL inside `folder`, appending " 2", " 3", …
/// when a file of that name already exists. Free function (not `@MainActor`)
/// so it can be called from the off-actor batch export task.
func uniqueExportURL(
    in folder: URL, base: String, ext: String, reservedPaths: Set<String> = []
) -> URL {
    let fm = FileManager.default
    var number = 1
    while true {
        let name = number == 1 ? "\(base).\(ext)" : "\(base) \(number).\(ext)"
        let candidate = folder.appendingPathComponent(name)
        let path = candidate.standardizedFileURL.path
        if !fm.fileExists(atPath: path), !reservedPaths.contains(path) {
            return candidate
        }
        number += 1
    }
}
