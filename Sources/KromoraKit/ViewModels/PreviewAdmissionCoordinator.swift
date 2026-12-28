import CoreImage
import Foundation

/// The narrow values and publication hooks used by preview admission. The application model
/// remains the owner of its document, collection, and preview surfaces.
@MainActor
protocol PreviewAdmissionDestination: AnyObject {
    var admissionIsShuttingDown: Bool { get }
    var admissionImageSource: ImageSource? { get }
    var admissionSourceRevision: UInt64 { get }
    var admissionDisplayRevision: UInt64 { get }
    var admissionDisplayDocument: EditDocument { get }
    var admissionDisplayLUT: CubeLUT? { get }
    var admissionActiveAssetID: PhotoAssetID? { get }
    var admissionLastPresentedRequest: RenderRequest? { get }
    var admissionLastPresentedImage: CIImage? { get }
    /// True once the active photo's stored edit document has been adopted (or declined), which is
    /// when a settled request names the edit that will actually be shown.
    var admissionStoredEditsResolved: Bool { get }
    /// The current revision's own Look identity when `lutID` is the Look that revision names.
    func admissionStoredLookSignature(for lutID: LUTID?) -> LookSignature?
    var admissionInspectorPresented: Bool { get }
    var admissionHistogramLoading: Bool { get }
    var admissionHistogram: HistogramData? { get }
    var admissionPresentationHistogramSample: HistogramData.PresentationSample? { get }
    var admissionPresentationSurfaceRevision: UInt64? { get }
    func admissionRetryPresentationHistogramSample(surfaceRevision: UInt64) -> Bool
    var admissionOriginalPreviewImage: CIImage? { get }
    var admissionHistogramErrorMessage: String? { get }
    var admissionSourceName: String { get }
    var admissionCollection: ImageCollection { get }
    var admissionEditStore: EditDocumentStore { get }
    var admissionCanWarmAdjacentDocuments: Bool { get }
    var admissionNavigationIsEdit: Bool { get }
    func admissionResolveBrowsingAsset(for assetID: PortablePhotoAssetID) async throws -> PhotoAsset
    var admissionPresentation: PreviewPresentationCoordinator { get }
    var admissionSourceSessionIsBusy: Bool { get }
    var admissionPreviewDebouncing: Bool { get }
    var admissionPreviewInteractionActive: Bool { get }
    var admissionPreviewBackingSize: CGSize { get }
    var admissionDocument: EditDocument { get }
    var admissionComparisonBaselineDocument: EditDocument { get }
    var admissionComparisonRevision: UInt64 { get }
    var admissionActiveSourceReference: EditSourceReference? { get }
    var admissionIsShowingOriginal: Bool { get }
    var admissionIsSideBySideVisible: Bool { get }
    var admissionHasOriginalPreview: Bool { get }
    func admissionScheduleOriginalPreview()
    var admissionHasComparisonPreviewCandidate: Bool { get }
    var admissionSelectedLook: CubeLUT? { get }
    var admissionCropToolActive: Bool { get }
    var admissionCanvasNavigation: CanvasNavigation { get }
    var admissionCropRotation: ImageRotation { get }
    var admissionCropFlipHorizontal: Bool { get }
    var admissionCropFlipVertical: Bool { get }
    var admissionCropVerticalPerspective: Double { get }
    var admissionCropHorizontalPerspective: Double { get }
    var admissionPreviewCoordinator: PreviewCoordinator { get }
    var pendingEditedThumbnailAssetID: PhotoAssetID? { get }
    func admitSettledEditedThumbnail(_ assetID: PhotoAssetID)
    func admitDeferredEditedThumbnails()
    func admissionClearPreview()
    func admissionPresentCacheRaster(
        _ image: CIImage, request: RenderRequest, assetID: PhotoAssetID?,
        sourceRevision: UInt64, displayRevision: UInt64
    )
    func admissionConfirmExistingStoredFrame(
        _ image: CIImage, request: RenderRequest, assetID: PhotoAssetID?,
        sourceRevision: UInt64, displayRevision: UInt64
    ) -> Bool
    func admissionPrepareStaleRefinement(using digest: PerceptualDigest)
    func admissionDocument(for assetID: PhotoAssetID) -> EditDocument?
    func admissionSourceReference(for item: ImageCollection.Item) -> EditSourceReference
    func admissionResolvedLUT(_ id: LUTID?, for reference: EditSourceReference) -> CubeLUT?
    func admissionAdjacentPlan(for document: EditDocument, nativeExtent: CGSize) -> ResolutionPlan
    func admissionCanonicalPlan(for document: EditDocument, nativeExtent: CGSize) -> ResolutionPlan
    func admissionSettledRequest(
        source: ImageSource, assetID: PhotoAssetID?, document: EditDocument, lut: CubeLUT?,
        plan: ResolutionPlan, canonical: Bool
    ) -> RenderRequest
    func publishAdmissionHistogram(_ histogram: HistogramData?)
    func publishAdmissionHistogramLoading(_ isLoading: Bool)
    func publishAdmissionHistogramError(_ message: String?)
    func publishAdmissionStatus(_ message: String)
    func admissionPresentOriginalPreview(_ image: CIImage, request: RenderRequest) -> Bool
    func admissionClearOriginalPreview()
    func admissionScheduleIdleFrameWarmup()
    func admissionCancelIdleFrameWarmup(resetProgress: Bool)
}

extension PreviewAdmissionDestination {
    var admissionPresentationHistogramSample: HistogramData.PresentationSample? { nil }
    var admissionPresentationSurfaceRevision: UInt64? {
        admissionPresentationHistogramSample?.surfaceRevision
    }
    func admissionRetryPresentationHistogramSample(surfaceRevision: UInt64) -> Bool { false }
    func admissionScheduleIdleFrameWarmup() {}
    func admissionCancelIdleFrameWarmup(resetProgress: Bool) {}
}

/// Admission policy for preview and supporting work. Render execution remains in
/// `PreviewCoordinator`, and request generations/cache state remain in
/// `PreviewPresentationCoordinator`.
@MainActor
final class PreviewAdmissionCoordinator {
    private struct HistogramIdentity: Sendable {
        let source: PortablePhotoIdentity
        let document: EditDocument
        let look: LookSignature
        let space: WorkingSpace

        func hasSameImageContent(as other: Self) -> Bool {
            source.assetID == other.source.assetID
                && source.sourceFingerprint.matches(other.source.sourceFingerprint)
                && document == other.document
                && look == other.look
                && space == other.space
        }
    }

    private enum HistogramValidation: Sendable {
        case prepared(RenderRequest, surfaceRevision: UInt64?)
        case exactStoredFrame(PortablePhotoIdentity)
    }

    private struct PendingPresentationHistogram {
        let image: CIImage
        let identity: HistogramIdentity
        let assetID: PhotoAssetID?
        let sourceRevision: UInt64
        let request: RenderRequest
        let surfaceRevision: UInt64
        var retryAttempted = false
    }

    private var histogramTaskIdentity: HistogramIdentity?
    private var histogramTaskAssetID: PhotoAssetID?
    private var histogramTaskSourceRevision: UInt64?
    private var completedHistogramIdentity: HistogramIdentity?
    private var completedHistogramAssetID: PhotoAssetID?
    private var completedHistogramSourceRevision: UInt64?
    private var pendingPresentationHistogram: PendingPresentationHistogram?
    private let histogramJobID = ImageWorkScheduler.JobID("histogram")
    private struct AdjacentPreviewCandidate: Sendable {
        let sourceRequest: ImageSource.Request
        let inMemoryDocument: EditDocument?
        let reference: EditSourceReference
    }
    private struct BrowsingDocumentCandidate: Sendable {
        let assetID: PhotoAssetID
        let portableAssetID: PortablePhotoAssetID
    }
    let idlePreviewBuildJobID = ImageWorkScheduler.JobID("idle-preview-build")
    let adjacentPreviewPrefetchJobID = ImageWorkScheduler.JobID("adjacent-preview-prefetch")
    private var prefetchDelayTask: Task<Void, Never>?
    private var adjacentPrefetchGeneration: UInt64 = 0
    /// A settled submission held back while a stored frame might make the render unnecessary. The
    /// value is the submission's `preemptsPredecessor`. It is released by the lookup finishing or
    /// the stored edits resolving, whichever leaves the request able to be judged.
    private var deferredSettledPreview: Bool?
    private var previewScheduledSourceRevision: UInt64?
    private let comparisonPreviewJobID = ImageWorkScheduler.JobID("comparison-preview")
    private var comparisonPreviewScheduledRevision: UInt64?
    private var comparisonPreviewScheduledPlan: ResolutionPlan?
    private var comparisonPreviewRetriedRevision: UInt64?
    private var comparisonPreviewRetryTask: Task<Void, Never>?
    var previewBackingSize = CGSize(width: 1600, height: 1200)
    private var viewportBackingSize: CGSize?
    /// Fit needs a complete frame sized for the largest canvas, so crop chrome cannot change
    /// its detail level. Zoom/fill requests need the actual visible viewport for correct ROI.
    var planningViewportSize: CGSize {
        destination?.admissionCanvasNavigation.mode == .fit
            ? previewBackingSize : viewportBackingSize ?? previewBackingSize
    }
    private static let intensityDebounceMs = 60
    private var previewDebounceTask: Task<Void, Never>?
    private var previewDebounceGeneration: UInt64 = 0
    var isPreviewInteractionActive = false

    private let workScheduler: ImageWorkScheduler
    private let engine: any RenderEngining
    /// Serves speculative adjacent-photo prefetch. Production injects the background engine so a
    /// RAW cache-miss development never occupies the actor that serves the visible preview.
    private let prefetchEngine: any RenderEngining
    weak var destination: (any PreviewAdmissionDestination)?

    init(
        workScheduler: ImageWorkScheduler,
        engine: any RenderEngining,
        prefetchEngine: (any RenderEngining)? = nil,
        destination: (any PreviewAdmissionDestination)? = nil
    ) {
        self.workScheduler = workScheduler
        self.engine = engine
        self.prefetchEngine = prefetchEngine ?? engine
        self.destination = destination
    }

    /// Recompute the histogram from the frame that was actually presented. It never rebuilds the
    /// source graph, so the pinned chart describes the same comparison or edited request on screen.
    func updateHistogram(
        for displayedRequest: RenderRequest? = nil,
        presentedImage: CIImage? = nil,
        forceRefresh: Bool = false
    ) {
        guard let destination else { return }
        guard destination.admissionInspectorPresented else {
            cancelHistogram(clear: true)
            return
        }
        guard let imageSource = destination.admissionImageSource else {
            admitExactStoredFrameHistogramIfAvailable()
            return
        }
        guard let request = displayedRequest ?? destination.admissionLastPresentedRequest else {
            return
        }
        guard request.source == imageSource,
            request.document == destination.admissionDisplayDocument,
            request.lut == destination.admissionDisplayLUT
        else {
            cancelHistogram(clear: true)
            return
        }
        guard let image = presentedImage ?? destination.admissionLastPresentedImage else { return }

        let identity = Self.histogramIdentity(for: request, destination: destination)
        let assetID = destination.admissionActiveAssetID
        let sourceRevision = destination.admissionSourceRevision
        // Zoom and pan re-present the same edit through a new surface or region of interest. The
        // histogram describes the edit, so identical image content never resamples it.
        if !forceRefresh,
            completedHistogramAssetID == assetID,
            completedHistogramSourceRevision == sourceRevision,
            completedHistogramIdentity?.hasSameImageContent(as: identity) == true,
            destination.admissionHistogram != nil
        {
            pendingPresentationHistogram = nil
            if destination.admissionHistogramLoading {
                destination.publishAdmissionHistogramLoading(false)
            }
            return
        }
        if let presentationSample = destination.admissionPresentationHistogramSample,
            presentationSample.surfaceRevision == destination.admissionPresentationSurfaceRevision
        {
            switch presentationSample.state {
            case .sample(let histogram):
                pendingPresentationHistogram = nil
                publishPresentationHistogram(
                    histogram, identity: identity, assetID: assetID,
                    sourceRevision: sourceRevision, request: request,
                    surfaceRevision: presentationSample.surfaceRevision,
                    destination: destination
                )
            case .pending:
                cancelHistogram(clear: false)
                pendingPresentationHistogram = PendingPresentationHistogram(
                    image: image, identity: identity, assetID: assetID,
                    sourceRevision: sourceRevision, request: request,
                    surfaceRevision: presentationSample.surfaceRevision
                )
                destination.publishAdmissionHistogramLoading(true)
                destination.publishAdmissionHistogramError(nil)
            case .unavailable:
                pendingPresentationHistogram = nil
                scheduleHistogram(
                    from: image, identity: identity, assetID: assetID,
                    sourceRevision: sourceRevision,
                    validation: .prepared(
                        request, surfaceRevision: presentationSample.surfaceRevision),
                    forceRefresh: forceRefresh
                )
            case .failed:
                retryPresentationHistogramSample(
                    PendingPresentationHistogram(
                        image: image, identity: identity, assetID: assetID,
                        sourceRevision: sourceRevision, request: request,
                        surfaceRevision: presentationSample.surfaceRevision
                    ), destination: destination
                )
            }
        } else {
            // Headless tests and hosts without a presentation texture retain the original path.
            pendingPresentationHistogram = nil
            scheduleHistogram(
                from: image, identity: identity, assetID: assetID,
                sourceRevision: sourceRevision,
                validation: .prepared(request, surfaceRevision: nil)
            )
        }
    }

    func presentationHistogramSampleDidChange(_ sample: HistogramData.PresentationSample) {
        guard let destination,
            let pending = pendingPresentationHistogram,
            pending.surfaceRevision == sample.surfaceRevision,
            destination.admissionPresentationHistogramSample?.surfaceRevision
                == sample.surfaceRevision,
            destination.admissionPresentationSurfaceRevision == sample.surfaceRevision
        else { return }
        switch sample.state {
        case .pending:
            return
        case .sample(let histogram):
            pendingPresentationHistogram = nil
            publishPresentationHistogram(
                histogram, identity: pending.identity, assetID: pending.assetID,
                sourceRevision: pending.sourceRevision, request: pending.request,
                surfaceRevision: pending.surfaceRevision, destination: destination
            )
        case .unavailable:
            pendingPresentationHistogram = nil
            scheduleHistogram(
                from: pending.image, identity: pending.identity, assetID: pending.assetID,
                sourceRevision: pending.sourceRevision,
                validation: .prepared(pending.request, surfaceRevision: pending.surfaceRevision)
            )
        case .failed:
            if pending.retryAttempted {
                pendingPresentationHistogram = nil
                publishPresentationHistogramFailure(pending, destination: destination)
            } else {
                retryPresentationHistogramSample(pending, destination: destination)
            }
        }
    }

    private func retryPresentationHistogramSample(
        _ pending: PendingPresentationHistogram,
        destination: any PreviewAdmissionDestination
    ) {
        pendingPresentationHistogram = pending
        destination.publishAdmissionHistogramLoading(true)
        destination.publishAdmissionHistogramError(nil)
        guard
            destination.admissionRetryPresentationHistogramSample(
                surfaceRevision: pending.surfaceRevision
            )
        else {
            pendingPresentationHistogram = nil
            publishPresentationHistogramFailure(pending, destination: destination)
            return
        }
        var retry = pending
        retry.retryAttempted = true
        pendingPresentationHistogram = retry
    }

    private func publishPresentationHistogramFailure(
        _ pending: PendingPresentationHistogram,
        destination: any PreviewAdmissionDestination
    ) {
        let validation = HistogramValidation.prepared(
            pending.request, surfaceRevision: pending.surfaceRevision
        )
        guard
            isCurrentHistogram(
                pending.identity, assetID: pending.assetID,
                sourceRevision: pending.sourceRevision, validation: validation,
                destination: destination
            )
        else { return }
        destination.publishAdmissionHistogram(nil)
        destination.publishAdmissionHistogramLoading(false)
        let message = "Histogram unavailable for \(destination.admissionSourceName)."
        destination.publishAdmissionHistogramError(message)
        destination.publishAdmissionStatus(message)
    }

    /// Start the histogram from a cached raster only after source, edit, and Look identities prove
    /// that it is exact. The same key is used after source preparation, so the confirmed-frame tail
    /// does not enqueue duplicate work.
    func admitExactStoredFrameHistogramIfAvailable() {
        guard let destination,
            destination.admissionInspectorPresented,
            destination.admissionStoredEditsResolved,
            !destination.admissionIsShowingOriginal,
            !destination.admissionCropToolActive,
            let session = destination.admissionPresentation.presentationSession,
            session.assetID == destination.admissionActiveAssetID,
            session.generation == destination.admissionSourceRevision
        else { return }
        let document = destination.admissionDisplayDocument
        let look = Self.lookSignature(
            for: document, resolved: destination.admissionDisplayLUT,
            destination: destination
        )
        guard
            let candidate = destination.admissionPresentation.exactStoredFrameCandidate(
                identity: session.identity, document: document, look: look,
                sourceRevision: session.generation
            )
        else { return }
        let identity = HistogramIdentity(
            source: session.identity, document: document, look: look, space: .current
        )
        scheduleHistogram(
            from: CIImage(cgImage: candidate.image), identity: identity,
            assetID: session.assetID, sourceRevision: session.generation,
            validation: .exactStoredFrame(session.identity)
        )
    }

    func cancelHistogram(clear: Bool, pump: Bool = true) {
        workScheduler.cancel(id: histogramJobID, pump: pump)
        histogramTaskIdentity = nil
        histogramTaskAssetID = nil
        histogramTaskSourceRevision = nil
        guard let destination else { return }
        if destination.admissionHistogramLoading {
            destination.publishAdmissionHistogramLoading(false)
        }
        if destination.admissionHistogramErrorMessage != nil {
            destination.publishAdmissionHistogramError(nil)
        }
        if clear, destination.admissionHistogram != nil {
            destination.publishAdmissionHistogram(nil)
        }
        if clear {
            pendingPresentationHistogram = nil
            completedHistogramIdentity = nil
            completedHistogramAssetID = nil
            completedHistogramSourceRevision = nil
        }
    }

    private func publishPresentationHistogram(
        _ result: HistogramData, identity: HistogramIdentity, assetID: PhotoAssetID?,
        sourceRevision: UInt64, request: RenderRequest, surfaceRevision: UInt64,
        destination: any PreviewAdmissionDestination
    ) {
        cancelHistogram(clear: false)
        let validation = HistogramValidation.prepared(request, surfaceRevision: surfaceRevision)
        guard
            isCurrentHistogram(
                identity, assetID: assetID, sourceRevision: sourceRevision,
                validation: validation, destination: destination
            )
        else { return }
        completedHistogramIdentity = identity
        completedHistogramAssetID = assetID
        completedHistogramSourceRevision = sourceRevision
        destination.publishAdmissionHistogram(result)
        destination.publishAdmissionHistogramLoading(false)
        destination.publishAdmissionHistogramError(nil)
    }

    private func scheduleHistogram(
        from image: CIImage, identity: HistogramIdentity, assetID: PhotoAssetID?,
        sourceRevision: UInt64, validation: HistogramValidation,
        forceRefresh: Bool = false
    ) {
        guard let destination else { return }
        if !forceRefresh, workScheduler.contains(histogramJobID),
            histogramTaskAssetID == assetID,
            histogramTaskSourceRevision == sourceRevision,
            histogramTaskIdentity?.hasSameImageContent(as: identity) == true
        {
            return
        }
        if !forceRefresh,
            completedHistogramAssetID == assetID,
            completedHistogramSourceRevision == sourceRevision,
            completedHistogramIdentity?.hasSameImageContent(as: identity) == true
        {
            return
        }
        cancelHistogram(clear: false)
        histogramTaskIdentity = identity
        histogramTaskAssetID = assetID
        histogramTaskSourceRevision = sourceRevision
        destination.publishAdmissionHistogramLoading(true)
        destination.publishAdmissionHistogramError(nil)
        let engine = self.engine
        workScheduler.enqueue(id: histogramJobID, lane: .editor, priority: .histogram) {
            [weak self, weak destination, engine] in
            guard !Task.isCancelled, let self, let destination,
                !destination.admissionIsShuttingDown
            else { return }
            let result = await engine.histogram(
                presentedImage: image, space: identity.space, maxDimension: 512
            )
            guard !Task.isCancelled, !destination.admissionIsShuttingDown,
                self.isCurrentHistogram(
                    identity, assetID: assetID, sourceRevision: sourceRevision,
                    validation: validation, destination: destination
                )
            else { return }
            self.completedHistogramIdentity = identity
            self.completedHistogramAssetID = assetID
            self.completedHistogramSourceRevision = sourceRevision
            destination.publishAdmissionHistogram(result)
            destination.publishAdmissionHistogramLoading(false)
            if result == nil {
                let message = "Histogram unavailable for \(destination.admissionSourceName)."
                destination.publishAdmissionHistogramError(message)
                destination.publishAdmissionStatus(message)
            } else {
                destination.publishAdmissionHistogramError(nil)
            }
        }
    }

    private func isCurrentHistogram(
        _ identity: HistogramIdentity, assetID: PhotoAssetID?, sourceRevision: UInt64,
        validation: HistogramValidation, destination: any PreviewAdmissionDestination
    ) -> Bool {
        guard destination.admissionInspectorPresented,
            assetID == destination.admissionActiveAssetID,
            sourceRevision == destination.admissionSourceRevision,
            destination.admissionDisplayDocument == identity.document,
            Self.lookSignature(
                for: identity.document, resolved: destination.admissionDisplayLUT,
                destination: destination
            ) == identity.look
        else { return false }

        switch validation {
        case .prepared(let request, let surfaceRevision):
            guard
                surfaceRevision == nil
                    || (destination.admissionPresentationHistogramSample?.surfaceRevision
                        == surfaceRevision
                        && destination.admissionPresentationSurfaceRevision == surfaceRevision)
            else { return false }
            return destination.admissionImageSource == request.source
                && destination.admissionDisplayLUT == request.lut
                && request.source.portableIdentity.sourceFingerprint.matches(
                    identity.source.sourceFingerprint
                )
        case .exactStoredFrame(let sourceIdentity):
            guard !destination.admissionIsShowingOriginal,
                !destination.admissionCropToolActive,
                let session = destination.admissionPresentation.presentationSession,
                session.assetID == assetID,
                session.generation == sourceRevision,
                session.identity.sourceFingerprint.matches(sourceIdentity.sourceFingerprint),
                sourceIdentity.sourceFingerprint.matches(identity.source.sourceFingerprint)
            else { return false }
            if let imageSource = destination.admissionImageSource {
                return imageSource.portableIdentity.sourceFingerprint.matches(
                    sourceIdentity.sourceFingerprint
                )
            }
            return true
        }
    }

    private static func histogramIdentity(
        for request: RenderRequest, destination: any PreviewAdmissionDestination
    ) -> HistogramIdentity {
        HistogramIdentity(
            source: request.source.portableIdentity,
            document: request.document,
            look: lookSignature(
                for: request.document, resolved: request.lut, destination: destination
            ),
            space: request.space
        )
    }

    private static func lookSignature(
        for document: EditDocument, resolved lut: CubeLUT?,
        destination: any PreviewAdmissionDestination
    ) -> LookSignature {
        let live = LookSignature(settings: document.lut, resolved: lut)
        guard !live.permitsExactReuse,
            let stored = destination.admissionStoredLookSignature(for: document.lut.lutID),
            stored.lutID == live.lutID,
            stored.permitsExactReuse
        else { return live }
        return stored
    }

    func shutdown() {
        cancelHistogram(clear: false, pump: false)
        cancelIdlePreviewBuild(resetCursor: true)
        workScheduler.cancel(id: adjacentPreviewPrefetchJobID, pump: false)
        prefetchDelayTask?.cancel()
        prefetchDelayTask = nil
        previewDebounceGeneration &+= 1
        previewDebounceTask?.cancel()
        previewDebounceTask = nil
        deferredSettledPreview = nil
        comparisonPreviewRetryTask?.cancel()
        comparisonPreviewRetryTask = nil
        destination = nil
    }

    func cancelComparisonRetry() {
        comparisonPreviewRetryTask?.cancel()
        comparisonPreviewRetryTask = nil
    }

    func resetComparisonPreviewAdmission() {
        comparisonPreviewScheduledRevision = nil
        comparisonPreviewScheduledPlan = nil
        cancelComparisonRetry()
    }

    func scheduleOriginalPreview(
        allowHiddenPreparation: Bool = false,
        allowBeforePresentationConfirmation: Bool = false
    ) {
        guard let destination else { return }
        let hasCurrentPreviewCandidate = allowBeforePresentationConfirmation
            && destination.admissionHasComparisonPreviewCandidate
        guard destination.admissionLastPresentedRequest != nil || hasCurrentPreviewCandidate,
            destination.admissionIsSideBySideVisible || allowHiddenPreparation,
            let imageSource = destination.admissionImageSource
        else {
            comparisonPreviewScheduledRevision = nil
            comparisonPreviewScheduledPlan = nil
            cancelComparisonPreview()
            destination.admissionClearOriginalPreview()
            return
        }
        let comparisonRevision = destination.admissionComparisonRevision
        let navigation = destination.admissionCanvasNavigation
        let baseline = destination.admissionComparisonBaselineDocument
        let plan = destination.admissionPresentation.plan(
            for: baseline,
            nativeExtent: imageSource.nativeExtent,
            viewportSize: destination.admissionPreviewBackingSize,
            surface: .comparisonBaseline,
            navigation: navigation
        )
        guard comparisonPreviewScheduledRevision != comparisonRevision
                || comparisonPreviewScheduledPlan != plan
        else { return }
        if comparisonPreviewScheduledRevision != nil {
            cancelComparisonPreview(pump: false)
        }
        let sourceRevision = destination.admissionSourceRevision
        let assetID = destination.admissionActiveAssetID
        let sourceReference = destination.admissionActiveSourceReference
        comparisonPreviewScheduledRevision = comparisonRevision
        comparisonPreviewScheduledPlan = plan

        // An empty Original pane is a visible blank, not background support: keep its render from
        // being evicted by the settled Adjusted render and let it start first.
        let accepted = workScheduler.enqueue(
            id: comparisonPreviewJobID, lane: .editor, priority: .comparison,
            pinned: destination.admissionIsSideBySideVisible && !destination.admissionHasOriginalPreview,
            onTerminal: { [weak self, weak destination] outcome in
                guard let self, let destination,
                    assetID == destination.admissionActiveAssetID,
                    sourceReference == destination.admissionActiveSourceReference,
                    sourceRevision == destination.admissionSourceRevision,
                    comparisonRevision == destination.admissionComparisonRevision,
                    self.comparisonPreviewScheduledRevision == comparisonRevision,
                    self.comparisonPreviewScheduledPlan == plan
                else { return }
                if outcome == .completed {
                    // The render discards itself when the canvas moves under it, as it does when
                    // the split panes first report their size. A small photo keeps the same plan,
                    // so nothing else would queue it again and the Original pane would stay blank.
                    guard !destination.admissionHasOriginalPreview,
                        destination.admissionIsSideBySideVisible,
                        navigation != destination.admissionCanvasNavigation
                    else { return }
                    self.comparisonPreviewScheduledRevision = nil
                    self.comparisonPreviewScheduledPlan = nil
                    self.scheduleOriginalPreview(allowBeforePresentationConfirmation: true)
                    return
                }
                // An already displayed baseline remains correct when a redundant request is
                // evicted. Keep this revision admitted so a later Adjusted publication cannot
                // enqueue the same Original render again.
                if destination.admissionHasOriginalPreview { return }
                // A queued comparison can be evicted by a newer active-editor render. Leave the
                // revision retryable so the next settled publication can re-admit it.
                self.comparisonPreviewScheduledRevision = nil
                self.comparisonPreviewScheduledPlan = nil
            },
            operation: { [weak self, weak destination, engine] in
                guard !Task.isCancelled, let self, let destination,
                    assetID == destination.admissionActiveAssetID,
                    sourceReference == destination.admissionActiveSourceReference,
                    sourceRevision == destination.admissionSourceRevision,
                    comparisonRevision == destination.admissionComparisonRevision,
                    navigation == destination.admissionCanvasNavigation,
                    destination.admissionImageSource == imageSource
                else { return }
                let request = destination.admissionSettledRequest(
                    source: imageSource, assetID: assetID, document: baseline, lut: nil,
                    plan: plan, canonical: false
                )
                let gpuImage = await engine.makeCIImage(request)
                if let gpuImage {
                    guard !Task.isCancelled,
                        assetID == destination.admissionActiveAssetID,
                        sourceReference == destination.admissionActiveSourceReference,
                        sourceRevision == destination.admissionSourceRevision,
                        comparisonRevision == destination.admissionComparisonRevision,
                        navigation == destination.admissionCanvasNavigation,
                        destination.admissionImageSource == imageSource
                    else { return }
                    if !destination.admissionPresentOriginalPreview(gpuImage, request: request) {
                        self.comparisonPreviewDidFail(
                            sourceReference: sourceReference,
                            sourceRevision: sourceRevision, comparisonRevision: comparisonRevision
                        )
                    }
                    return
                }
                let cgImage = await engine.makeCGImage(request)
                guard !Task.isCancelled,
                    assetID == destination.admissionActiveAssetID,
                    sourceReference == destination.admissionActiveSourceReference,
                    sourceRevision == destination.admissionSourceRevision,
                    comparisonRevision == destination.admissionComparisonRevision,
                    navigation == destination.admissionCanvasNavigation,
                    destination.admissionImageSource == imageSource,
                    let cgImage
                else { return }
                if !destination.admissionPresentOriginalPreview(CIImage(cgImage: cgImage), request: request) {
                    self.comparisonPreviewDidFail(
                        sourceReference: sourceReference,
                        sourceRevision: sourceRevision, comparisonRevision: comparisonRevision
                    )
                }
            }
        )
        if !accepted, comparisonPreviewScheduledRevision == comparisonRevision {
            comparisonPreviewScheduledRevision = nil
            comparisonPreviewScheduledPlan = nil
        }
    }

    func comparisonPreviewDidFail(
        sourceReference: EditSourceReference?,
        sourceRevision: UInt64, comparisonRevision: UInt64
    ) {
        guard let destination, destination.admissionActiveAssetID != nil,
            sourceReference == destination.admissionActiveSourceReference,
            sourceRevision == destination.admissionSourceRevision,
            comparisonRevision == destination.admissionComparisonRevision,
            destination.admissionIsSideBySideVisible,
            comparisonPreviewScheduledRevision == comparisonRevision
        else { return }
        if destination.admissionHasOriginalPreview {
            // The current baseline is still displayed. A failed redundant refresh must not blank
            // it or create a retry loop for pixels that have not changed.
            return
        }
        comparisonPreviewScheduledRevision = nil
        comparisonPreviewScheduledPlan = nil
        destination.admissionClearOriginalPreview()
        destination.publishAdmissionStatus("Could not display the comparison preview. Retrying…")
        guard comparisonPreviewRetriedRevision != comparisonRevision else { return }
        comparisonPreviewRetriedRevision = comparisonRevision
        comparisonPreviewRetryTask?.cancel()
        comparisonPreviewRetryTask = Task { [weak self, weak destination] in
            try? await Task.sleep(for: .milliseconds(25))
            guard !Task.isCancelled, let self, let destination,
                sourceReference == destination.admissionActiveSourceReference,
                sourceRevision == destination.admissionSourceRevision,
                comparisonRevision == destination.admissionComparisonRevision,
                destination.admissionIsSideBySideVisible,
                self.comparisonPreviewScheduledRevision != comparisonRevision
            else { return }
            self.comparisonPreviewRetryTask = nil
            self.scheduleOriginalPreview(allowBeforePresentationConfirmation: true)
        }
    }

    func cancelComparisonPreview(pump: Bool = true) {
        workScheduler.cancel(id: comparisonPreviewJobID, pump: pump)
    }

    var isPreviewDebouncing: Bool { previewDebounceTask != nil }
    var scheduledSourceRevision: UInt64? { previewScheduledSourceRevision }

    func resetScheduledSourceRevision() { previewScheduledSourceRevision = nil }

    func cancelPreviewDebounce() {
        previewDebounceGeneration &+= 1
        previewDebounceTask?.cancel()
        previewDebounceTask = nil
    }

    func cancelPendingPreviewWork() {
        cancelPreviewDebounce()
        deferredSettledPreview = nil
        destination?.admissionPreviewCoordinator.cancel()
    }

    var displayRequest: (document: EditDocument, lut: CubeLUT?) {
        guard let destination else { return (EditDocument(), nil) }
        var requested = destination.admissionIsShowingOriginal
            ? destination.admissionComparisonBaselineDocument : destination.admissionDocument
        if destination.admissionCropToolActive {
            requested.rotation = requested.rotation.addingClockwiseQuarterTurns(
                destination.admissionCropRotation.rawValue / 90
            )
            requested.crop = CropAdjustments(
                straightenAngle: 0,
                flipHorizontal: destination.admissionCropFlipHorizontal,
                flipVertical: destination.admissionCropFlipVertical,
                verticalPerspective: destination.admissionCropVerticalPerspective,
                horizontalPerspective: destination.admissionCropHorizontalPerspective
            )
        }
        return destination.admissionIsShowingOriginal ? (requested, nil)
            : (requested, destination.admissionSelectedLook)
    }

    func schedulePreview() {
        cancelIdlePreviewBuild()
        submitSettledPreview(preemptsPredecessor: true)
    }

    func scheduleCropEntryPreview() {
        cancelIdlePreviewBuild()
        scheduleInteractivePreview()
    }

    func scheduleCorrectivePreview() {
        cancelIdlePreviewBuild()
        submitSettledPreview(preemptsPredecessor: false)
    }

    /// Re-run a submission that was held for the stored frame. Safe to call at any time: it does
    /// nothing unless something is deferred, and a still-undecidable request defers again.
    func resumeDeferredSettledPreview() {
        guard let preemptsPredecessor = deferredSettledPreview else { return }
        submitSettledPreview(preemptsPredecessor: preemptsPredecessor)
    }

    func resetDeferredSettledPreview() { deferredSettledPreview = nil }
    var hasDeferredSettledPreview: Bool { deferredSettledPreview != nil }

    private func submitSettledPreview(preemptsPredecessor: Bool) {
        guard let destination else { return }
        cancelIdlePreviewBuild()
        deferredSettledPreview = nil
        guard !destination.admissionIsShuttingDown,
            let source = destination.admissionImageSource
        else { destination.admissionClearPreview(); return }
        destination.admissionPresentation.advanceDisplayRevision()
        let (requested, look) = displayRequest
        let plan = destination.admissionPresentation.plan(
            for: requested, nativeExtent: source.nativeExtent, viewportSize: planningViewportSize,
            surface: .mainPreview, navigation: destination.admissionCanvasNavigation
        )
        previewScheduledSourceRevision = destination.admissionSourceRevision
        let request = makeSettledRequest(
            source: source, assetID: destination.admissionActiveAssetID,
            document: requested, lut: look, plan: plan,
            cropInteractionActive: destination.admissionCropToolActive,
            requestRevision: destination.admissionDisplayRevision
        )
        let assetID = destination.admissionActiveAssetID
        let sourceRevision = destination.admissionSourceRevision
        let displayRevision = destination.admissionDisplayRevision
        let histogramIdentity = Self.histogramIdentity(for: request, destination: destination)
        let keepsExactStoredFrameHistogram = workScheduler.contains(histogramJobID)
            && histogramTaskAssetID == assetID
            && histogramTaskSourceRevision == sourceRevision
            && histogramTaskIdentity?.hasSameImageContent(as: histogramIdentity) == true
        if !keepsExactStoredFrameHistogram {
            cancelHistogram(clear: false, pump: false)
        }

        // The stored frame describes the photo's own edit at canvas size. A region of interest,
        // the original/comparison baseline, and the crop tool's transient geometry are all
        // different pixels and always render.
        let mayUseStoredFrame = request.sourceROI == nil
            && !destination.admissionIsShowingOriginal && !destination.admissionCropToolActive
        if mayUseStoredFrame {
            let presentation = destination.admissionPresentation
            let editsResolved = destination.admissionStoredEditsResolved
            if !editsResolved {
                // A miss is not permission to render the identity document before the package
                // edit read completes. The stored frame may be unusable for a replaced source,
                // but the one settled render still needs the current saved edit.
                deferredSettledPreview = preemptsPredecessor
                return
            }
            let storedLook = destination.admissionStoredLookSignature(for: request.document.lut.lutID)
            if let stored = presentation.classifyStoredFrame(
                for: request, sourceRevision: sourceRevision, editsResolved: editsResolved,
                storedLook: storedLook
            ) {
                // The stored raster is capped at `FrameClassifier.previewLongEdge`. On a canvas
                // that needs more pixels it is only a provisional frame: show it and render once.
                let storedCoversCanvas = plan.isCovered(
                    byRasterWidth: stored.candidate.image.width,
                    height: stored.candidate.image.height
                )
                switch stored.classification {
                case .exact where !storedCoversCanvas:
                    destination.admissionPrepareStaleRefinement(
                        using: stored.candidate.metadata.perceptualDigest
                    )
                case .exact:
                    destination.admissionPreviewCoordinator.cancel()
                    let image = CIImage(cgImage: stored.candidate.image)
                    if presentation.hasStoredFrameCandidate(generation: sourceRevision) {
                        _ = destination.admissionConfirmExistingStoredFrame(
                            image, request: request, assetID: assetID,
                            sourceRevision: sourceRevision, displayRevision: displayRevision
                        )
                    } else {
                        destination.admissionPresentCacheRaster(
                            image, request: request, assetID: assetID,
                            sourceRevision: sourceRevision, displayRevision: displayRevision
                        )
                    }
                    return
                case .provisionalOnly where !editsResolved:
                    // Rendering now would use the speculative identity document and then
                    // render again once the stored edit arrives.
                    deferredSettledPreview = preemptsPredecessor
                    return
                case .staleCompatible:
                    destination.admissionPrepareStaleRefinement(
                        using: stored.candidate.metadata.perceptualDigest
                    )
                default:
                    break
                }
            } else if presentation.isStoredFrameLookupLoading {
                deferredSettledPreview = preemptsPredecessor
                return
            }
        }
        // An unresolved Look renders ungraded, and an ungraded frame must never replace the
        // stored frame that was drawn with it. Keep the stored frame on screen; the Look
        // catalog resolving reschedules the preview, which then renders graded.
        if request.lut == nil, request.document.lut.lutID != nil, !request.document.lut.isIdentity,
            !destination.admissionIsShowingOriginal,
            destination.admissionPresentation.hasPresentedStoredFrame(generation: sourceRevision)
        {
            deferredSettledPreview = preemptsPredecessor
            return
        }
        submit(request, preemptsPredecessor: preemptsPredecessor,
            assetID: assetID, sourceRevision: sourceRevision, displayRevision: displayRevision)
    }

    private func submit(
        _ request: RenderRequest, preemptsPredecessor: Bool, assetID: PhotoAssetID?,
        sourceRevision: UInt64, displayRevision: UInt64
    ) {
        guard let destination else { return }
        if preemptsPredecessor {
            destination.admissionPreviewCoordinator.submit(
                request, phase: .settled, assetID: assetID,
                sourceRevision: sourceRevision, displayRevision: displayRevision
            )
        } else {
            destination.admissionPreviewCoordinator.submitCorrective(
                request, assetID: assetID, sourceRevision: sourceRevision,
                displayRevision: displayRevision
            )
        }
    }

    private func makeSettledRequest(
        source: ImageSource, assetID: PhotoAssetID?, document: EditDocument, lut: CubeLUT?,
        plan: ResolutionPlan, canonical: Bool = false, cropInteractionActive: Bool = false,
        requestRevision: UInt64 = 0
    ) -> RenderRequest {
        RenderRequest(
            source: source, assetID: assetID, document: document, lut: lut,
            targetSize: plan.sourceSize,
            sourceROI: canonical || cropInteractionActive ? nil : plan.previewSourceROI(
                nativeExtent: document.rotation.orientedExtent(source.nativeExtent)
            ),
            presentationROI: canonical || cropInteractionActive ? nil : plan.renderPresentationROI,
            presentationImageExtent: plan.presentationImageExtent,
            presentationNavigation: destination?.admissionCanvasNavigation ?? CanvasNavigation(),
            quality: .preview, output: .raster, space: .current, requestRevision: requestRevision
        )
    }

    func scheduleInteractivePreview(action: LiveEditAction? = nil) {
        guard let destination, let source = destination.admissionImageSource else { return }
        cancelIdlePreviewBuild()
        // This revision is also RenderEngine's source-wide supersession fence. Advance it when an
        // interactive burst starts, but not for each value inside a drag: older in-flight frames
        // must stay publishable so a render slower than the input cadence still shows progress.
        // `beginInteraction` advances for a tracked drag; this covers untracked callers.
        if !isPreviewInteractionActive { destination.admissionPresentation.advanceDisplayRevision() }
        cancelHistogram(clear: false, pump: false)
        let (requested, lut) = displayRequest
        let plan = destination.admissionPresentation.plan(
            for: requested, nativeExtent: source.nativeExtent, viewportSize: planningViewportSize,
            surface: .mainPreview, navigation: destination.admissionCanvasNavigation
        )
        let request = RenderRequest(
            source: source, assetID: destination.admissionActiveAssetID, document: requested,
            lut: lut, targetSize: plan.sourceSize,
            sourceROI: destination.admissionCropToolActive ? nil : plan.previewSourceROI(
                nativeExtent: requested.rotation.orientedExtent(source.nativeExtent)
            ),
            presentationROI: destination.admissionCropToolActive ? nil : plan.renderPresentationROI,
            presentationImageExtent: plan.presentationImageExtent,
            presentationNavigation: destination.admissionCanvasNavigation,
            quality: .interactive, output: .raster, space: .current,
            requestRevision: destination.admissionDisplayRevision
        )
        destination.admissionPreviewCoordinator.submit(
            request, phase: .interactive, assetID: destination.admissionActiveAssetID,
            sourceRevision: destination.admissionSourceRevision,
            displayRevision: destination.admissionDisplayRevision, action: action
        )
    }

    /// Presentation geometry can change at animation frequency without admitting engine work.
    func updateViewportBackingSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return }
        viewportBackingSize = size
    }

    func updatePreviewBackingSize(_ size: CGSize) {
        guard let destination else { return }
        let width = size.width.rounded(.down), height = size.height.rounded(.down)
        guard width >= 1, height >= 1, width.isFinite, height.isFinite,
            abs(width - previewBackingSize.width) > 1 || abs(height - previewBackingSize.height) > 1
        else { return }
        previewBackingSize = CGSize(width: width, height: height)
        guard destination.admissionImageSource != nil else { return }
        if isPreviewInteractionActive { scheduleInteractivePreview() } else { schedulePreview() }
    }

    func scheduleSettledPreviewAfterDebounce() {
        guard let destination else { return }
        cancelIdlePreviewBuild()
        previewDebounceTask?.cancel()
        previewDebounceGeneration &+= 1
        let generation = previewDebounceGeneration
        let revision = destination.admissionSourceRevision
        previewDebounceTask = Task { [weak self, weak destination] in
            try? await Task.sleep(for: .milliseconds(Self.intensityDebounceMs))
            guard !Task.isCancelled, let self, let destination,
                self.previewDebounceGeneration == generation,
                destination.admissionSourceRevision == revision
            else { return }
            self.previewDebounceTask = nil
            self.schedulePreview()
            destination.admissionScheduleOriginalPreview()
            destination.admitDeferredEditedThumbnails()
            if let assetID = destination.pendingEditedThumbnailAssetID {
                destination.admitSettledEditedThumbnail(assetID)
            }
        }
    }

    func beginInteraction() {
        cancelIdlePreviewBuild()
        // AppKit reports tracking start before a slider press's first action (pinned by
        // `NeutralOriginSliderTests`), so this runs before any value of the gesture is admitted and
        // the first value takes the interactive path. A settled debounce queued before the press,
        // such as from a key edit, is cancelled here: if it fired mid-drag it would advance the
        // display revision and the engine would discard every interactive frame for the gesture.
        cancelPreviewDebounce()
        deferredSettledPreview = nil
        destination?.admissionPresentation.advanceDisplayRevision()
        isPreviewInteractionActive = true
        destination?.admissionPreviewCoordinator.beginInteraction()
    }

    func endInteraction() {
        isPreviewInteractionActive = false
        previewDebounceTask?.cancel()
        previewDebounceTask = nil
        destination?.admissionPreviewCoordinator.endInteraction()
    }

    func cancelIdlePreviewBuild(resetCursor: Bool = false) {
        workScheduler.cancel(id: idlePreviewBuildJobID, pump: false)
        destination?.admissionCancelIdleFrameWarmup(resetProgress: resetCursor)
    }

    func cancelAdjacentPreviewPrefetch() {
        adjacentPrefetchGeneration &+= 1
        workScheduler.cancel(id: adjacentPreviewPrefetchJobID, pump: false)
        prefetchDelayTask?.cancel()
        prefetchDelayTask = nil
    }

    func scheduleAdjacentPreviewPrefetch() {
        guard let destination else { return }
        adjacentPrefetchGeneration &+= 1
        let generation = adjacentPrefetchGeneration
        let collection = destination.admissionCollection
        workScheduler.cancel(id: adjacentPreviewPrefetchJobID)
        prefetchDelayTask?.cancel()
        prefetchDelayTask = nil
        guard collection.isActive else { return }
        let selected = collection.selectedIndex
        let candidates = collection.filteredIndices
            .filter { $0 != selected && abs($0 - selected) <= 2 }
            .sorted { abs($0 - selected) < abs($1 - selected) }
            .prefix(2)
            .compactMap { index -> AdjacentPreviewCandidate? in
                let item = collection.items[index]
                guard let dimensions = item.asset.dimensions,
                    dimensions.width > 0, dimensions.height > 0
                else { return nil }
                let extent = CGSize(width: dimensions.width, height: dimensions.height)
                let sourceRequest: ImageSource.Request
                if let url = item.url {
                    sourceRequest = ImageSource.Request(
                        url: url, nativeExtent: extent,
                        portableIdentity: item.asset.source.portableIdentity,
                        existingFileChangeSignature: item.asset.source.fingerprint)
                } else if let data = item.imageData {
                    sourceRequest = ImageSource.Request(
                        data: data, nativeExtent: extent,
                        dataFingerprint: item.dataFingerprint,
                        portableIdentity: item.asset.source.portableIdentity)
                } else {
                    return nil
                }
                return AdjacentPreviewCandidate(
                    sourceRequest: sourceRequest,
                    inMemoryDocument: destination.admissionDocument(for: item.id),
                    reference: destination.admissionSourceReference(for: item)
                )
            }
        guard !candidates.isEmpty else { return }
        let revision = destination.admissionSourceRevision
        let assetID = destination.admissionActiveAssetID
        let editStore = destination.admissionEditStore
        let browsingCandidates = collection.filteredIndices
            .filter { $0 != selected && abs($0 - selected) <= 2 }
            .sorted { abs($0 - selected) < abs($1 - selected) }
            .prefix(2)
            .compactMap { index -> BrowsingDocumentCandidate? in
                let item = collection.items[index]
                let identity = item.asset.source.portableIdentity
                guard identity.sourceFingerprint.isBrowsingPlaceholder else {
                    return nil
                }
                return BrowsingDocumentCandidate(
                    assetID: item.id, portableAssetID: identity.assetID
                )
            }
        prefetchDelayTask = Task { [weak self, weak destination, candidates] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let destination,
                self.adjacentPrefetchGeneration == generation,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision
            else { return }
            while !Task.isCancelled, self.adjacentPrefetchGeneration == generation,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision,
                destination.admissionCollection.isActive,
                !destination.admissionCanWarmAdjacentDocuments
            {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled, self.adjacentPrefetchGeneration == generation,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision,
                destination.admissionCollection.isActive,
                destination.admissionCanWarmAdjacentDocuments
            else { return }
            await self.warmBrowsingNeighbourDocuments(
                browsingCandidates, destination: destination, editStore: editStore,
                selectedAssetID: assetID, sourceRevision: revision, generation: generation
            )
            guard !Task.isCancelled, self.adjacentPrefetchGeneration == generation,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision
            else { return }
            let coldCandidates = candidates.filter { $0.inMemoryDocument == nil }
            let storedResults = await editStore.load(for: coldCandidates.map(\.reference))
            var sources: [ImageSource] = []
            sources.reserveCapacity(candidates.count)
            for candidate in candidates {
                sources.append(await ImageSource.resolve(candidate.sourceRequest))
            }
            guard !Task.isCancelled,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision
            else { return }
            var storedResultIndex = 0
            var requests: [RenderRequest] = []
            requests.reserveCapacity(candidates.count)
            for (candidate, source) in zip(candidates, sources) {
                let document: EditDocument
                if let inMemory = candidate.inMemoryDocument {
                    document = inMemory
                } else {
                    let stored = storedResults[storedResultIndex]
                    storedResultIndex += 1
                    guard stored.isUsableForPrefetch else { continue }
                    document = stored.document
                }
                requests.append(
                    destination.admissionSettledRequest(
                        source: source, assetID: candidate.reference.assetID,
                        document: document,
                        lut: destination.admissionResolvedLUT(document.lut.lutID, for: candidate.reference),
                        plan: destination.admissionAdjacentPlan(
                            for: document, nativeExtent: source.nativeExtent
                        ), canonical: false
                    ))
            }
            guard !requests.isEmpty, !Task.isCancelled,
                destination.admissionActiveAssetID == assetID,
                destination.admissionSourceRevision == revision
            else { return }
            let engine = self.prefetchEngine
            self.workScheduler.enqueue(
                id: self.adjacentPreviewPrefetchJobID, lane: .editor, priority: .background,
                speculative: true
            ) { [weak destination, engine] in
                guard !Task.isCancelled, let destination,
                    destination.admissionActiveAssetID == assetID,
                    destination.admissionSourceRevision == revision
                else { return }
                for request in requests {
                    guard !Task.isCancelled,
                        destination.admissionActiveAssetID == assetID,
                        destination.admissionSourceRevision == revision
                    else { return }
                    _ = await engine.makeCIImage(request)
                }
            }
        }
    }

    private func warmBrowsingNeighbourDocuments(
        _ candidates: [BrowsingDocumentCandidate],
        destination: any PreviewAdmissionDestination, editStore: EditDocumentStore,
        selectedAssetID: PhotoAssetID?, sourceRevision: UInt64, generation: UInt64
    ) async {
        // Each warm load validates the neighbour's package revision and publishes its stored Look.
        // The store keeps no decoded documents, so the admitted count is the only bound here.
        // Only the two nearest filtered neighbours are admitted in this idle session.
        for candidate in candidates {
            guard
                isCurrentNeighbourWarm(
                    candidate.assetID, destination: destination,
                    selectedAssetID: selectedAssetID, sourceRevision: sourceRevision,
                    generation: generation
                ),
                let item = destination.admissionCollection.items.first(where: {
                    $0.id == candidate.assetID
                }),
                item.asset.source.portableIdentity.sourceFingerprint.isBrowsingPlaceholder
            else { continue }

            do {
                let resolved = try await destination.admissionResolveBrowsingAsset(
                    for: candidate.portableAssetID
                )
                guard
                    isCurrentNeighbourWarm(
                        candidate.assetID, destination: destination,
                        selectedAssetID: selectedAssetID, sourceRevision: sourceRevision,
                        generation: generation
                    ),
                    let current = destination.admissionCollection.items.first(where: {
                        $0.id == candidate.assetID
                    }),
                    current.asset.source.portableIdentity.sourceFingerprint.isBrowsingPlaceholder
                else { continue }

                current.asset = resolved
                let reference = destination.admissionSourceReference(for: current)
                _ = await editStore.load(for: reference)
            } catch {
                // A failed speculative read is harmless; opening the photo will report its normal
                // package status and retry through the active source path.
            }
        }
    }

    private func isCurrentNeighbourWarm(
        _ assetID: PhotoAssetID, destination: any PreviewAdmissionDestination,
        selectedAssetID: PhotoAssetID?, sourceRevision: UInt64, generation: UInt64
    ) -> Bool {
        guard !Task.isCancelled, adjacentPrefetchGeneration == generation,
            !destination.admissionIsShuttingDown,
            destination.admissionCollection.isActive,
            destination.admissionNavigationIsEdit,
            destination.admissionCanWarmAdjacentDocuments,
            destination.admissionActiveAssetID == selectedAssetID,
            destination.admissionSourceRevision == sourceRevision
        else { return false }
        let collection = destination.admissionCollection
        let selected = collection.selectedIndex
        return collection.filteredIndices
            .filter { $0 != selected && abs($0 - selected) <= 2 }
            .sorted { abs($0 - selected) < abs($1 - selected) }
            .prefix(2)
            .contains { collection.items[$0].id == assetID }
    }

    func scheduleIdlePreviewBuild() {
        destination?.admissionScheduleIdleFrameWarmup()
    }
}
