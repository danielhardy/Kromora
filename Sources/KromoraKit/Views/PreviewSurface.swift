import CoreImage
import MetalKit
import SwiftUI

/// GPU-owned presentation state for one preview. It is separate from AppViewModel so an
/// interactive frame does not invalidate the application's broad observation graph.
struct PreviewFrameIdentity: Equatable, Sendable {
    let sourceToken: String
    /// In-memory structural identity (Auto metadata cleared); compared with `==`, never persisted.
    let document: EditDocument
    let space: WorkingSpace
}

@MainActor
@Observable
final class PreviewSurface {
    /// The settled frame stays half-float from the Core Image render through the drawable so a
    /// 16-bit render is not quantized to 8 bits (banding in skies and vignettes) before display.
    /// The layer remains tagged with the frame's SDR working space; this is independent of EDR.
    static let presentationPixelFormat: MTLPixelFormat = .rgba16Float

    private struct TransitionPolicyState {
        var digest: PerceptualDigest?
        var staleRefinementPending: Bool
        var fidelity: FrameFidelity
        var assetID: PhotoAssetID?

        static let initial = TransitionPolicyState(
            digest: nil, staleRefinementPending: false, fidelity: .settled, assetID: nil)
    }

    /// Diagnostic count used by the presentation acceptance tests. A publication evaluates the
    /// source image once; retained-texture redraws must not evaluate it again.
    private(set) var revision: UInt64 = 0
    private(set) var image: CIImage?
    /// True while the frame on screen is a deferred base whose semantic masks have not resolved.
    /// Its local adjustments that depend on those masks are pending coverage: they are absent from
    /// the frame, not applied to the whole photo, so the canvas says so until the refinement lands.
    private(set) var semanticCoveragePending = false
    /// True after a source switch cleared `image` while the departing photo is still on the
    /// drawable. `draw` returns before presenting when `image` is nil, so the layer keeps its last
    /// confirmed frame; this only tells the view to keep the canvas mounted behind the loading
    /// spinner instead of unmounting it. It is display-only: every consumer of `image` still sees
    /// no pixels for the active source. Cleared by the next publication or any full `clear()`.
    private(set) var holdsDepartingFrame = false
    @ObservationIgnored private(set) var presentationImageExtent: CGRect?
    /// When true, a smaller texture is a stand-in for the whole `presentationImageExtent`
    /// (a camera JPEG first frame, or a cropped fit preview whose ROI is the committed crop).
    /// Fit/Fill then fill the canvas instead of treating the texture as a top-left ROI of a
    /// larger virtual frame. Viewport-fragment ROI previews leave this false.
    @ObservationIgnored private(set) var coversPresentationExtent = false
    /// Navigation that produced the currently published frame. A partial ROI keeps this value so
    /// the presenter can tell pointer motion from a matching render; the ROI itself still follows
    /// the pointer, with the last complete photo filling newly exposed edges.
    @ObservationIgnored private(set) var presentationNavigation: CanvasNavigation?
    /// Planner-space rectangle for an uncovered ROI fragment. Interactive frames can decode
    /// below the planner `targetSize`, so this is not always `image.extent`.
    @ObservationIgnored private(set) var layoutImageExtent: CGRect?
    @ObservationIgnored private(set) var space: WorkingSpace = .current
    /// The last image known to have made it through the presentation command buffer. Production
    /// frames are already completed texture-backed images; the confirmation still matters because
    /// drawable acquisition/presentation can fail independently of processing.
    @ObservationIgnored private var lastValidImage: CIImage?
    /// The display-ready copy of `image`. It is materialized once when a new render revision is
    /// published and sampled directly by the Metal presenter for every drawable thereafter.
    @ObservationIgnored private(set) var presentationTexture: MTLTexture?
    @ObservationIgnored private(set) var presentationTextureExtent: CGRect?
    @ObservationIgnored private(set) var presentationTextureGeneration: UInt64 = 0
    /// A bounded sample read from the same presentation texture and command buffer. It stays
    /// attached to its surface revision even while the Info inspector is hidden.
    @ObservationIgnored private(set) var presentationHistogramSample: HistogramData.PresentationSample?
    @ObservationIgnored var onPresentationHistogramSampleChange: ((HistogramData.PresentationSample) -> Void)?
    @ObservationIgnored private var presentedDigest: PerceptualDigest?
    @ObservationIgnored private var staleRefinementPending = false
    @ObservationIgnored private var presentedFidelity: FrameFidelity = .settled
    @ObservationIgnored private var presentedAssetID: PhotoAssetID?
    @ObservationIgnored private var lastConfirmedTransitionPolicy = TransitionPolicyState.initial
    @ObservationIgnored private var transitionTexture: MTLTexture?
    @ObservationIgnored private var transitionTextureExtent: CGRect?
    @ObservationIgnored private var transitionImageExtent: CGRect?
    @ObservationIgnored private var transitionLayoutImageExtent: CGRect?
    @ObservationIgnored private var transitionSpace: WorkingSpace = .current
    @ObservationIgnored private var transitionStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var transitionTask: Task<Void, Never>?
    @ObservationIgnored private(set) var reduceMotion = false
    @ObservationIgnored private var lastValidPresentationTexture: MTLTexture?
    @ObservationIgnored private var lastValidPresentationTextureExtent: CGRect?
    @ObservationIgnored private var lastValidPresentationImageExtent: CGRect?
    @ObservationIgnored private var lastValidLayoutImageExtent: CGRect?
    @ObservationIgnored private var lastValidCoversPresentationExtent = false
    @ObservationIgnored private var lastValidPresentationNavigation: CanvasNavigation?
    @ObservationIgnored private var lastValidSpace: WorkingSpace = .current
    /// A complete frame is the gap-free backing image for live navigation while a newer ROI is
    /// being rendered. It is deliberately kept separately from the current publication: moving
    /// a partial ROI under a new transform would expose the canvas background at its edges.
    @ObservationIgnored private var retainedCompleteImage: CIImage?
    @ObservationIgnored private var retainedCompletePresentationImageExtent: CGRect?
    @ObservationIgnored private var retainedCompleteLayoutImageExtent: CGRect?
    @ObservationIgnored private var retainedCompleteTexture: MTLTexture?
    @ObservationIgnored private var retainedCompleteTextureExtent: CGRect?
    @ObservationIgnored private var retainedCompleteSpace: WorkingSpace = .current
    @ObservationIgnored private var retainedCompleteDetail: PublishedDetail?
    @ObservationIgnored private var retainedCompleteGeneration: UInt64 = 0
    /// The detail level of a published frame, plus whether that frame is the complete photo.
    /// Coverage is part of the record because a partial ROI frame is not interchangeable with a
    /// whole-photo frame of the same source and document, however sharp it is.
    private struct PublishedDetail {
        let identity: PreviewFrameIdentity
        let factor: CGFloat
        let coversPresentationExtent: Bool
    }
    @ObservationIgnored private var lastValidDetail: PublishedDetail?
    @ObservationIgnored private var currentDetail: PublishedDetail?
    @ObservationIgnored private var pendingPresentationMaterializationRevision: UInt64?
    @ObservationIgnored private var pendingPresentationMaterialization: (texture: MTLTexture, extent: CGRect)?
    @ObservationIgnored private var presentationMaterializations:
        [UInt64: (
            texture: MTLTexture, extent: CGRect, histogramReadbackBuffer: MTLBuffer
        )] = [:]
    @ObservationIgnored private var histogramRetryReadbackBuffers: [UInt64: MTLBuffer] = [:]
    @ObservationIgnored private var histogramRetryRevisions: Set<UInt64> = []
    /// The adopted frame's histogram sample, held until the presenter has committed the drawable
    /// for that revision. Only the newest publication is kept: a newer `present` replaces it.
    private struct DeferredHistogramSample {
        let surfaceRevision: UInt64
        let telemetryRevision: UInt64?
    }
    @ObservationIgnored private var deferredHistogramSample: DeferredHistogramSample?
    @ObservationIgnored private var pendingDisplayID: UInt64?
    @ObservationIgnored private var pendingGPURevision: UInt64?
    /// The paused MTKView does not continuously redraw. Keep the active destination weakly so a
    /// completed publication can invalidate it immediately, even when SwiftUI does not schedule
    /// an NSViewRepresentable update for the nested surface object.
    @ObservationIgnored private weak var displayView: MTKView?
    private struct PendingTelemetry {
        let telemetry: LiveEditTelemetry
        let source: ImageSource?
        let quality: RenderQuality
        /// True for a base frame whose semantic masks are still deferred; false once resolved.
        let semanticCoveragePending: Bool

        @MainActor
        func recordPresentation(revision: UInt64, at time: TimeInterval) {
            telemetry.markPresented(revision, at: time, semanticCoveragePending: semanticCoveragePending)
        }
    }
    @ObservationIgnored private var telemetryByRevision: [UInt64: PendingTelemetry] = [:]
    @ObservationIgnored private var submittedTelemetryRevisions: Set<UInt64> = []
    @ObservationIgnored private var skippedTelemetryRevisions: Set<UInt64> = []
    @ObservationIgnored private var presentationConfirmations: [UInt64: () -> Void] = [:]
    @ObservationIgnored private var submittedPresentationConfirmations: Set<UInt64> = []
    @ObservationIgnored private var skippedPresentationConfirmations: Set<UInt64> = []
    @ObservationIgnored private var hasManagedPresentationLifecycle = false
    @ObservationIgnored var onPresentationFailure: (() -> Void)?
    /// Optional test recorder. The production publication path has a single nil check and
    /// allocates no change records when no recorder is installed.
    @ObservationIgnored var presentationChangeLedger: PresentationChangeLedger?

    var hasPresentedDigest: Bool { staleRefinementPending && presentedDigest != nil }
    var retainsTransitionTexture: Bool { transitionTexture != nil }
    /// Number of refinements that entered the real drawable crossfade path.
    @ObservationIgnored private(set) var crossfadeAdmissionCount = 0

    func prepareStaleRefinement(using digest: PerceptualDigest) {
        presentedDigest = digest
        staleRefinementPending = true
        lastConfirmedTransitionPolicy = transitionPolicyState
    }

    /// Ends the pending-coverage state when its refinement failed. The base frame stays on screen;
    /// the failure is reported through the normal status path rather than left as a spinner.
    func clearSemanticCoveragePending() {
        semanticCoveragePending = false
    }

    private var transitionPolicyState: TransitionPolicyState {
        get {
            TransitionPolicyState(
                digest: presentedDigest, staleRefinementPending: staleRefinementPending,
                fidelity: presentedFidelity, assetID: presentedAssetID)
        }
        set {
            presentedDigest = newValue.digest
            staleRefinementPending = newValue.staleRefinementPending
            presentedFidelity = newValue.fidelity
            presentedAssetID = newValue.assetID
        }
    }

    /// Capture-host seam for hardware benchmarks: when the WindowServer reports no scan-out
    /// (`presentedTime == 0`, e.g. screen sharing or a headless capture session), a real drawable
    /// still went through the presentation lifecycle and the capture needs a timestamp. When set,
    /// such drawables are marked with this clock instead of being dropped as skipped frames.
    /// Production leaves it nil, so Metal's zero-means-skipped contract is unchanged.
    @ObservationIgnored var zeroPresentedTimeFallback: (() -> TimeInterval)?

    /// The Metal view calls this when a real presentation lifecycle exists. Headless/test callers
    /// have no drawable to confirm, so `present` confirms immediately for that compatibility seam.
    /// Called by the Metal view, and by lifecycle tests that model a drawable-managed surface.
    func attachPresentationLifecycle() {
        hasManagedPresentationLifecycle = true
    }

    /// Bind the current Metal destination and request its first draw. A render can complete before
    /// SwiftUI creates the representable, so attaching the view must replay the already-published
    /// frame as well as future publications.
    func attachDisplayView(_ view: MTKView) {
        displayView = view
        view.setNeedsDisplay(view.bounds)
    }

    func setReduceMotion(_ enabled: Bool) {
        reduceMotion = enabled
        if enabled { finishCrossfade() }
    }

    func detachDisplayView(_ view: MTKView) {
        if displayView === view {
            displayView = nil
        }
    }

    private func requestDisplay() {
        displayView?.setNeedsDisplay(displayView?.bounds ?? .zero)
    }

    @discardableResult
    func present(
        _ image: CIImage?, space: WorkingSpace = .current, revision: UInt64? = nil,
        telemetry: LiveEditTelemetry? = nil, source: ImageSource? = nil,
        quality: RenderQuality = .interactive,
        detailIdentity: PreviewFrameIdentity? = nil,
        detailFactor: CGFloat? = nil,
        presentationImageExtent: CGRect? = nil,
        coversPresentationExtent: Bool = false,
        layoutImageExtent: CGRect? = nil,
        presentationNavigation: CanvasNavigation? = nil,
        perceptualDigest: PerceptualDigest? = nil,
        presentationAssetID: PhotoAssetID? = nil,
        rasterSource: PresentationRasterSource = .settled,
        materializesPresentationTexture: Bool = true,
        semanticCoveragePending: Bool = false,
        onPresented: (() -> Void)? = nil
    ) -> Bool {
        guard let image,
            image.extent.width > 0, image.extent.height > 0,
            image.extent.width.isFinite, image.extent.height.isFinite
        else {
            // A failed render must not turn the surface into a blank candidate. The coordinator
            // reports the failure separately; retaining the current image keeps the drawable's
            // last confirmed frame available while that path recovers.
            return false
        }
        if let detailIdentity, let detailFactor, detailFactor.isFinite,
            let current = currentDetail,
            current.identity == detailIdentity,
            detailFactor + 0.000001 < current.factor,
            // A retained ROI frame only holds pixels for the region the user was zoomed into, so
            // refusing the complete photo for being less detailed would leave the rest of the
            // canvas showing that fragment — which is what made zooming back out look stuck.
            !(coversPresentationExtent && !current.coversPresentationExtent)
        {
            // Navigation can legitimately request a cheaper interactive level, but it must not
            // replace an already valid sharper frame for the same source/document. The settled
            // request will still be accepted when it reaches the coordinator.
            return false
        }
        let nextPresentationImageExtent = Self.presentationExtentMatchingPixelAxes(
            planned: presentationImageExtent, pixels: image.extent,
            covers: coversPresentationExtent
        )
        recordPresentationAssignmentIfNeeded(
            assetID: presentationAssetID, source: rasterSource, nextExtent: nextPresentationImageExtent
        )
        let nextFidelity = FrameFidelity(quality: quality, source: rasterSource)
        let transition: FrameTransition
        if staleRefinementPending && quality == .preview && coversPresentationExtent {
            transition = FrameRefinementPolicy.transition(
                from: presentedDigest, to: perceptualDigest, reduceMotion: reduceMotion
            )
        } else if coversPresentationExtent, self.coversPresentationExtent,
            let presentationAssetID, presentationAssetID == presentedAssetID,
            nextPresentationImageExtent == self.presentationImageExtent
        {
            transition = FrameRefinementPolicy.transition(
                fromFidelity: presentedFidelity, to: nextFidelity,
                from: presentedDigest, to: perceptualDigest, reduceMotion: reduceMotion
            )
        } else {
            transition = .immediate
        }
        presentedFidelity = nextFidelity
        presentedAssetID = presentationAssetID
        if case .crossfade = transition,
            let oldTexture = presentationTexture ?? lastValidPresentationTexture
        {
            recordCrossfadeIfNeeded(assetID: presentationAssetID)
            crossfadeAdmissionCount &+= 1
            transitionTexture = oldTexture
            transitionTextureExtent = presentationTextureExtent ?? lastValidPresentationTextureExtent
            transitionImageExtent = presentationImageExtent ?? lastValidPresentationImageExtent
            transitionLayoutImageExtent = layoutImageExtent ?? lastValidLayoutImageExtent
            transitionSpace = space
            transitionStartedAt = nil
        } else {
            finishCrossfade()
        }
        self.image = image
        self.semanticCoveragePending = semanticCoveragePending
        holdsDepartingFrame = false
        presentedDigest = perceptualDigest
        staleRefinementPending = false
        self.presentationImageExtent = nextPresentationImageExtent
        self.coversPresentationExtent = coversPresentationExtent
        self.layoutImageExtent = layoutImageExtent
        self.presentationNavigation = presentationNavigation
        self.space = space
        // The new publication must not sample the previous frame's texture. Until the async
        // materialization completes, draw() intentionally takes the CI fallback path for this
        // image, which keeps the first drawable responsive and preserves the non-GPU seam.
        presentationTexture = nil
        presentationTextureExtent = nil
        pendingPresentationMaterialization = nil
        if let detailIdentity, let detailFactor, detailFactor.isFinite {
            currentDetail = PublishedDetail(
                identity: detailIdentity, factor: detailFactor,
                coversPresentationExtent: coversPresentationExtent
            )
        } else {
            currentDetail = nil
        }
        self.revision &+= 1
        pendingDisplayID = self.revision
        if let revision {
            // A skipped publication has been submitted but never reached a visible drawable.
            // A newer publication supersedes it, so release its callback and diagnostic state.
            if let previous = pendingGPURevision,
                skippedTelemetryRevisions.contains(previous)
                    || skippedPresentationConfirmations.contains(previous)
            {
                telemetryByRevision.removeValue(forKey: previous)
                submittedTelemetryRevisions.remove(previous)
                skippedTelemetryRevisions.remove(previous)
                presentationConfirmations.removeValue(forKey: previous)
                submittedPresentationConfirmations.remove(previous)
                skippedPresentationConfirmations.remove(previous)
            }
            // A pending value that has not reached a drawable is obsolete once a newer value is
            // presented. Submitted values remain until Metal reports their completion/display.
            if let previous = pendingGPURevision,
                !submittedTelemetryRevisions.contains(previous)
                    && !submittedPresentationConfirmations.contains(previous)
            {
                // A base and its resolved refinement share a revision; only a different value is
                // superseded here, so the refinement never marks its own base as stale.
                if previous != revision, revision > previous {
                    telemetryByRevision[previous]?.telemetry.stale(
                        previous, age: revision - previous)
                }
                telemetryByRevision.removeValue(forKey: previous)
                presentationConfirmations.removeValue(forKey: previous)
            }
            pendingGPURevision = revision
            if let telemetry {
                telemetryByRevision[revision] = PendingTelemetry(
                    telemetry: telemetry, source: source,
                    quality: quality, semanticCoveragePending: semanticCoveragePending)
            }
            if let onPresented {
                presentationConfirmations[revision] = onPresented
            }
            if telemetry != nil { trimTelemetry() }
        } else {
            pendingGPURevision = nil
        }
        let surfaceRevision = self.revision
        pendingPresentationMaterializationRevision =
            materializesPresentationTexture
            ? surfaceRevision : nil
        presentationHistogramSample = HistogramData.PresentationSample(
            surfaceRevision: surfaceRevision,
            state: materializesPresentationTexture ? .pending : .unavailable
        )
        deferredHistogramSample = nil
        if materializesPresentationTexture, adoptCompletedFrameTexture(for: image) {
            // The engine's own texture is already drawable; no copy and no Core Image first draw.
            // When a window shows the view, the sample waits until the presenter has committed the
            // draw for this revision, so the drawable never queues behind sampling work.
            if displayViewIsInWindow {
                deferredHistogramSample = DeferredHistogramSample(
                    surfaceRevision: surfaceRevision, telemetryRevision: revision)
            } else {
                encodeCompletedFrameHistogramSample(
                    surfaceRevision: surfaceRevision, telemetryRevision: revision)
            }
        } else if materializesPresentationTexture {
            beginPresentationTextureMaterialization(
                image: image, space: space, surfaceRevision: surfaceRevision,
                telemetryRevision: revision, completeFrameIdentity: currentDetail?.identity,
                isCompleteFrame: coversPresentationExtent
            )
        } else {
            onPresentationHistogramSampleChange?(
                HistogramData.PresentationSample(
                    surfaceRevision: surfaceRevision, state: .unavailable
                ))
        }
        if let revision, let onPresented, !hasManagedPresentationLifecycle {
            presentationConfirmations.removeValue(forKey: revision)
            onPresented()
        }
        requestDisplay()
        return true
    }

    private static func geometryDescription(_ extent: CGRect) -> String {
        "\(Int(extent.width))×\(Int(extent.height))"
    }

    @inline(__always)
    private func recordPresentationAssignmentIfNeeded(
        assetID: PhotoAssetID?, source: PresentationRasterSource, nextExtent: CGRect?
    ) {
        guard let ledger = presentationChangeLedger else { return }
        let surface = assetID.map(PresentationSurface.editCanvas) ?? .unidentifiedEditCanvas
        ledger.recordRasterAssignment(on: surface, source: source)
        if let previous = presentationImageExtent, let nextExtent, previous != nextExtent {
            ledger.recordGeometryChange(
                on: surface,
                from: Self.geometryDescription(previous), to: Self.geometryDescription(nextExtent)
            )
        }
    }

    @inline(__always)
    private func recordCrossfadeIfNeeded(assetID: PhotoAssetID?) {
        guard let ledger = presentationChangeLedger else { return }
        let surface = assetID.map(PresentationSurface.editCanvas) ?? .unidentifiedEditCanvas
        ledger.recordCrossfade(on: surface)
    }
    /// A complete frame must keep the pixels' landscape/portrait axes. Stretching a 4000×6000
    /// photo onto a 3:2 planner rectangle fills the window by distorting, and Fill then has no
    /// tall frame left to zoom into.
    fileprivate static func presentationExtentMatchingPixelAxes(
        planned: CGRect?, pixels: CGRect, covers: Bool
    ) -> CGRect? {
        guard covers, let planned,
            planned.width > 1, planned.height > 1,
            pixels.width > 1, pixels.height > 1,
            planned.width.isFinite, planned.height.isFinite,
            pixels.width.isFinite, pixels.height.isFinite
        else {
            return planned
        }
        let plannedLandscape = planned.width >= planned.height
        let pixelsLandscape = pixels.width >= pixels.height
        if plannedLandscape != pixelsLandscape {
            return CGRect(origin: .zero, size: pixels.size)
        }
        return planned
    }

    /// The revision awaiting a drawable report; tests drive `markDrawablePresented` with it.
    func pendingPresentationRevision() -> UInt64? { pendingGPURevision }
    func pendingDisplayRevision() -> UInt64? { pendingDisplayID }

    fileprivate func mappedImageForPresentation(_ image: CIImage) -> CIImage {
        Self.mappedImageForPresentation(
            image, presentationImageExtent: presentationImageExtent,
            coversPresentationExtent: coversPresentationExtent,
            layoutImageExtent: layoutImageExtent
        )
    }

    fileprivate static func mappedImageForPresentation(
        _ image: CIImage, presentationImageExtent: CGRect?, coversPresentationExtent: Bool,
        layoutImageExtent: CGRect?
    ) -> CIImage {
        if coversPresentationExtent, let presentationImageExtent,
            presentationImageExtent.width > 0, presentationImageExtent.height > 0
        {
            return imageMapped(image, onto: presentationImageExtent)
        }
        if let layoutImageExtent,
            layoutImageExtent.width > 0, layoutImageExtent.height > 0,
            layoutImageExtent.width.isFinite, layoutImageExtent.height.isFinite
        {
            return imageMapped(image, onto: layoutImageExtent)
        }
        return image
    }

    /// Maps the raster the Metal texture is made from onto `target`. A texture covers the whole-pixel
    /// extent of its image, so this uses that extent too; a fractional graph extent would place the
    /// fallback a fraction of a pixel away from the drawable the Metal path draws.
    fileprivate static func imageMapped(_ image: CIImage, onto target: CGRect) -> CIImage {
        let src = image.extent.integral
        guard src.width > 0, src.height > 0,
            target.width > 0, target.height > 0,
            src.width.isFinite, src.height.isFinite,
            target.width.isFinite, target.height.isFinite
        else {
            return image
        }
        let scale = min(target.width / src.width, target.height / src.height)
        guard scale.isFinite, scale > 0 else { return image }
        let fitted = CGSize(width: src.width * scale, height: src.height * scale)
        let origin = CGPoint(
            x: target.minX + (target.width - fitted.width) / 2,
            y: target.minY + (target.height - fitted.height) / 2
        )
        return image.transformed(
            by: CGAffineTransform(
                a: scale, b: 0, c: 0, d: scale,
                tx: origin.x - src.minX * scale,
                ty: origin.y - src.minY * scale
            ))
    }

    func markPresentationSucceeded(displayRevision: UInt64) {
        guard pendingDisplayID == displayRevision else { return }
        lastConfirmedTransitionPolicy = transitionPolicyState
        lastValidImage = image
        lastValidPresentationTexture = presentationTexture
        lastValidPresentationTextureExtent = presentationTextureExtent
        lastValidPresentationImageExtent = presentationImageExtent
        lastValidLayoutImageExtent = layoutImageExtent
        lastValidCoversPresentationExtent = coversPresentationExtent
        lastValidPresentationNavigation = presentationNavigation
        lastValidSpace = space
        lastValidDetail = currentDetail
        if coversPresentationExtent, let image {
            retainedCompleteImage = image
            retainedCompletePresentationImageExtent = presentationImageExtent
            retainedCompleteLayoutImageExtent = layoutImageExtent
            retainedCompleteTexture = presentationTexture
            retainedCompleteTextureExtent = presentationTextureExtent
            retainedCompleteSpace = space
            retainedCompleteDetail = currentDetail
            retainedCompleteGeneration &+= 1
        }
        pendingDisplayID = nil
    }

    private func beginCrossfade() {
        transitionStartedAt = ContinuousClock.now
        transitionTask?.cancel()
        transitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let startedAt = self.transitionStartedAt {
                let elapsed = startedAt.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                guard seconds < FrameRefinementPolicy.crossfadeDuration else {
                    self.finishCrossfade()
                    return
                }
                self.requestDisplay()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func finishCrossfade() {
        transitionTask?.cancel()
        transitionTask = nil
        transitionStartedAt = nil
        transitionTexture = nil
        transitionTextureExtent = nil
        transitionImageExtent = nil
        transitionLayoutImageExtent = nil
        transitionSpace = .current
    }

    func crossfadeProgress(at instant: ContinuousClock.Instant = .now) -> Float? {
        guard transitionTexture != nil else { return nil }
        guard let transitionStartedAt else { return 0 }
        let elapsed = transitionStartedAt.duration(to: instant).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard seconds < FrameRefinementPolicy.crossfadeDuration else {
            finishCrossfade()
            return nil
        }
        return Float(min(1, max(0, seconds / FrameRefinementPolicy.crossfadeDuration)))
    }

    func rejectPresentation(displayRevision: UInt64) {
        guard pendingDisplayID == displayRevision else { return }
        pendingDisplayID = nil
        transitionPolicyState = lastConfirmedTransitionPolicy
        image = lastValidImage
        presentationTexture = lastValidPresentationTexture
        presentationTextureExtent = lastValidPresentationTextureExtent
        presentationImageExtent = lastValidPresentationImageExtent
        layoutImageExtent = lastValidLayoutImageExtent
        coversPresentationExtent = lastValidCoversPresentationExtent
        presentationNavigation = lastValidPresentationNavigation
        space = lastValidSpace
        currentDetail = lastValidDetail
        pendingPresentationMaterializationRevision = nil
        pendingPresentationMaterialization = nil
        revision &+= 1
        presentationHistogramSample = nil
        requestDisplay()
        onPresentationFailure?()
    }

    fileprivate func markPresentationSubmitted(revision: UInt64) {
        if telemetryByRevision[revision] != nil {
            submittedTelemetryRevisions.insert(revision)
        }
        if presentationConfirmations[revision] != nil {
            submittedPresentationConfirmations.insert(revision)
        }
        if pendingGPURevision == revision,
            telemetryByRevision[revision] != nil || presentationConfirmations[revision] != nil
        {
            pendingGPURevision = nil
        }
    }

    fileprivate func setEffectiveDimensions(revision: UInt64, width: Int, height: Int) {
        telemetryByRevision[revision]?.telemetry.setEffectiveDimensions(
            revision, width: width, height: height)
    }

    fileprivate func markPresentationEncoded(
        revision: UInt64, drawableAcquisitionMS: Double,
        presentationEncodingMS: Double
    ) {
        telemetryByRevision[revision]?.telemetry.markPresentationTimings(
            revision, drawableAcquisitionMS: drawableAcquisitionMS,
            presentationEncodingMS: presentationEncodingMS
        )
        if let pending = telemetryByRevision[revision], let source = pending.source {
            KromoraObservability.event(
                .presentationEncoded, source: source, quality: pending.quality,
                detail: "drawable_ms=\(drawableAcquisitionMS) encode_ms=\(presentationEncodingMS)"
            )
        }
    }

    private func beginPresentationTextureMaterialization(
        image: CIImage, space: WorkingSpace, surfaceRevision: UInt64,
        telemetryRevision: UInt64?, completeFrameIdentity: PreviewFrameIdentity?,
        isCompleteFrame: Bool
    ) {
        let started = LiveEditTelemetryClock.now
        guard let submission = Self.makePresentationTexture(image: image, space: space) else {
            pendingPresentationMaterializationRevision = nil
            updatePresentationHistogramSample(
                revision: surfaceRevision, state: .unavailable
            )
            return
        }
        pendingPresentationMaterialization = (submission.texture, submission.extent)
        presentationMaterializations[surfaceRevision] = (
            submission.texture, submission.extent, submission.histogramReadbackBuffer
        )

        // Keep the MTLBuffer in `presentationMaterializations` through this handler, and capture
        // only its numeric address. MTLBuffer and UnsafeMutableRawPointer are intentionally not
        // transferred across Swift's concurrent closure boundary.
        let histogramBytesAddress = UInt(
            bitPattern: submission.histogramReadbackBuffer.contents()
        )
        let histogramWidth = submission.histogramWidth
        let histogramHeight = submission.histogramHeight
        let histogramBytesPerRow = submission.histogramBytesPerRow
        let histogramByteCount = submission.histogramByteCount
        submission.commandBuffer.addCompletedHandler { [self] commandBuffer in
            let gpuMS: Double?
            if commandBuffer.gpuStartTime > 0, commandBuffer.gpuEndTime > 0 {
                gpuMS = max(0, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1_000)
            } else {
                gpuMS = nil
            }
            let succeeded = commandBuffer.status == .completed
            let histogram: HistogramData?
            if succeeded {
                histogram = Self.histogramData(
                    address: histogramBytesAddress, width: histogramWidth,
                    height: histogramHeight, bytesPerRow: histogramBytesPerRow,
                    byteCount: histogramByteCount
                )
            } else {
                histogram = nil
            }
            let histogramState: HistogramData.PresentationSampleState
            if succeeded {
                histogramState =
                    histogram.map(HistogramData.PresentationSampleState.sample)
                    ?? .failed
            } else {
                histogramState = .unavailable
            }
            Task { @MainActor in
                self.presentationTextureMaterializationCompleted(
                    surfaceRevision: surfaceRevision, telemetryRevision: telemetryRevision,
                    succeeded: succeeded, gpuMS: gpuMS,
                    completeFrameIdentity: completeFrameIdentity,
                    isCompleteFrame: isCompleteFrame
                )
                self.updatePresentationHistogramSample(
                    revision: surfaceRevision, state: histogramState
                )
            }
        }
        submission.commandBuffer.commit()
        let submitMS = max(0, (LiveEditTelemetryClock.now - started) * 1_000)
        if let telemetryRevision {
            telemetryByRevision[telemetryRevision]?.telemetry
                .markPresentationMaterializationSubmitted(telemetryRevision, submitMS: submitMS)
        }
    }

    /// True when the view that presents this surface is in a window and will therefore be drawn.
    /// A detached or hidden view never draws, so its histogram sample must be taken immediately.
    private var displayViewIsInWindow: Bool {
        displayViewInWindowOverride ?? (displayView?.window != nil)
    }

    /// Test seam for the draw-first decision. Production leaves this nil and asks the attached view
    /// whether it has a window. The headless test host cannot host a drawing MTKView in an NSWindow
    /// (creating one crashes inside AppKit), so the deferred-sample state machine is exercised here.
    @ObservationIgnored var displayViewInWindowOverride: Bool?

    /// Test seam for sample-allocation failure. Each completed-frame sample encode consumes one
    /// injected failure and then reports `.failed`, exactly as a failed buffer or texture allocation
    /// would. The retry path does not consume it. Production leaves this at zero.
    @ObservationIgnored var histogramSampleEncodeFailuresForTesting = 0

    private func consumesInjectedHistogramSampleFailure() -> Bool {
        guard histogramSampleEncodeFailuresForTesting > 0 else { return false }
        histogramSampleEncodeFailuresForTesting -= 1
        return true
    }

    /// Adopt the texture the engine already completed for `image`, so the first drawable samples it
    /// directly instead of rendering the image into a second one. Adoption depends on nothing else:
    /// mip levels are generated by the first draw that minifies the texture, and the histogram sample
    /// is encoded separately, so a failed sample never costs the frame. Returns false when `image`
    /// carries no engine texture (stored, embedded and thumbnail frames), leaving the copy path to run.
    private func adoptCompletedFrameTexture(for image: CIImage) -> Bool {
        let extent = image.extent.integral
        guard let texture = CompletedFrameTexture.texture(of: image),
            texture.width > 0, CGFloat(texture.width) == extent.width,
            CGFloat(texture.height) == extent.height
        else { return false }
        presentationTexture = texture
        presentationTextureExtent = extent
        presentationTextureGeneration &+= 1
        pendingPresentationMaterializationRevision = nil
        return true
    }

    /// Draw-first sampling. The presenter calls this after committing the drawable for the current
    /// revision, so a sample is never queued ahead of the frame it describes. A deferred sample for
    /// a superseded revision is dropped, which keeps sampling to the newest eligible frame.
    func encodeDeferredPresentationHistogramSample() {
        guard let deferred = deferredHistogramSample else { return }
        deferredHistogramSample = nil
        encodeCompletedFrameHistogramSample(
            surfaceRevision: deferred.surfaceRevision,
            telemetryRevision: deferred.telemetryRevision)
    }

    /// Sample the adopted completed frame into a small CPU-readable buffer. The buffer and texture
    /// stay in `presentationMaterializations` until the command buffer completes, and the completion
    /// publishes only if this revision is still current. An allocation failure reports `.failed`,
    /// which the admission path retries from the retained texture.
    private func encodeCompletedFrameHistogramSample(
        surfaceRevision: UInt64, telemetryRevision: UInt64?
    ) {
        guard surfaceRevision == revision, let texture = presentationTexture else { return }
        guard !consumesInjectedHistogramSampleFailure(),
            let commandBuffer = RenderEngine.presentationQueue.makeCommandBuffer(),
            let sample = Self.encodeHistogramSample(
                from: texture, space: space, commandBuffer: commandBuffer)
        else {
            updatePresentationHistogramSample(revision: surfaceRevision, state: .failed)
            return
        }
        let extent =
            presentationTextureExtent
            ?? CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        presentationMaterializations[surfaceRevision] = (texture, extent, sample.readbackBuffer)
        // As in the copy path, only the buffer's numeric address crosses the closure boundary.
        let address = UInt(bitPattern: sample.readbackBuffer.contents())
        let width = sample.width
        let height = sample.height
        let bytesPerRow = sample.bytesPerRow
        let byteCount = sample.byteCount
        let started = LiveEditTelemetryClock.now
        commandBuffer.addCompletedHandler { [self] commandBuffer in
            let gpuMS: Double?
            if commandBuffer.gpuStartTime > 0, commandBuffer.gpuEndTime > 0 {
                gpuMS = max(0, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1_000)
            } else {
                gpuMS = nil
            }
            let state: HistogramData.PresentationSampleState
            if commandBuffer.status == .completed {
                state =
                    Self.histogramData(
                        address: address, width: width, height: height,
                        bytesPerRow: bytesPerRow, byteCount: byteCount
                    ).map(HistogramData.PresentationSampleState.sample) ?? .failed
            } else {
                state = .unavailable
            }
            Task { @MainActor in
                self.presentationMaterializations.removeValue(forKey: surfaceRevision)
                if let telemetryRevision {
                    self.telemetryByRevision[telemetryRevision]?.telemetry
                        .markPresentationMaterializationCompleted(telemetryRevision, gpuMS: gpuMS)
                }
                self.updatePresentationHistogramSample(revision: surfaceRevision, state: state)
            }
        }
        commandBuffer.commit()
        if let telemetryRevision {
            telemetryByRevision[telemetryRevision]?.telemetry
                .markPresentationMaterializationSubmitted(
                    telemetryRevision,
                    submitMS: max(0, (LiveEditTelemetryClock.now - started) * 1_000))
        }
    }

    private func updatePresentationHistogramSample(
        revision: UInt64, state: HistogramData.PresentationSampleState
    ) {
        guard self.revision == revision else { return }
        let sample = HistogramData.PresentationSample(surfaceRevision: revision, state: state)
        presentationHistogramSample = sample
        onPresentationHistogramSampleChange?(sample)
    }

    /// Retry a failed sample by downsampling the retained presentation texture again. The source
    /// CIImage graph is never re-evaluated for this recovery path.
    @discardableResult
    func retryPresentationHistogramSample(surfaceRevision: UInt64) -> Bool {
        guard revision == surfaceRevision, let presentationTexture,
            !histogramRetryRevisions.contains(surfaceRevision),
            let commandBuffer = RenderEngine.presentationQueue.makeCommandBuffer(),
            let sample = Self.encodeHistogramSample(
                from: presentationTexture, space: space, commandBuffer: commandBuffer
            )
        else { return false }
        histogramRetryRevisions.insert(surfaceRevision)
        histogramRetryReadbackBuffers[surfaceRevision] = sample.readbackBuffer
        updatePresentationHistogramSample(revision: surfaceRevision, state: .pending)
        let address = UInt(bitPattern: sample.readbackBuffer.contents())
        let sampleWidth = sample.width
        let sampleHeight = sample.height
        let sampleBytesPerRow = sample.bytesPerRow
        let sampleByteCount = sample.byteCount
        commandBuffer.addCompletedHandler { [self] commandBuffer in
            let histogram: HistogramData?
            if commandBuffer.status == .completed {
                histogram = Self.histogramData(
                    address: address, width: sampleWidth, height: sampleHeight,
                    bytesPerRow: sampleBytesPerRow, byteCount: sampleByteCount
                )
            } else {
                histogram = nil
            }
            let state: HistogramData.PresentationSampleState =
                histogram.map(
                    HistogramData.PresentationSampleState.sample
                ) ?? .failed
            Task { @MainActor in
                self.histogramRetryReadbackBuffers.removeValue(forKey: surfaceRevision)
                self.histogramRetryRevisions.remove(surfaceRevision)
                self.updatePresentationHistogramSample(revision: surfaceRevision, state: state)
            }
        }
        commandBuffer.commit()
        return true
    }

    nonisolated private static func histogramData(
        address: UInt, width: Int, height: Int, bytesPerRow: Int, byteCount: Int
    ) -> HistogramData? {
        guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return nil }
        let halves = Array(
            UnsafeBufferPointer(
                start: pointer.assumingMemoryBound(to: Float16.self),
                count: byteCount / MemoryLayout<Float16>.stride
            ))
        return HistogramData(
            rgbaHalf: halves, width: width, height: height, bytesPerRow: bytesPerRow
        )
    }

    private func presentationTextureMaterializationCompleted(
        surfaceRevision: UInt64, telemetryRevision: UInt64?, succeeded: Bool, gpuMS: Double?,
        completeFrameIdentity: PreviewFrameIdentity?, isCompleteFrame: Bool
    ) {
        if let telemetryRevision {
            telemetryByRevision[telemetryRevision]?.telemetry
                .markPresentationMaterializationCompleted(telemetryRevision, gpuMS: gpuMS)
            if let pending = telemetryByRevision[telemetryRevision], let source = pending.source {
                KromoraObservability.event(
                    .presentationMaterialized, source: source, quality: pending.quality,
                    detail: "gpu_ms=\(gpuMS ?? 0)"
                )
            }
        }
        let isCurrentMaterialization =
            pendingPresentationMaterializationRevision == surfaceRevision
            && revision == surfaceRevision
        let materialization = presentationMaterializations.removeValue(forKey: surfaceRevision)
        if isCurrentMaterialization {
            pendingPresentationMaterializationRevision = nil
            pendingPresentationMaterialization = nil
        }
        if succeeded, let materialization {
            if !isCurrentMaterialization, isCompleteFrame,
                let completeFrameIdentity,
                retainedCompleteDetail?.identity == completeFrameIdentity,
                retainedCompleteImage != nil
            {
                retainedCompleteTexture = materialization.texture
                retainedCompleteTextureExtent = materialization.extent
                retainedCompleteGeneration &+= 1
            }
            guard isCurrentMaterialization else { return }
            presentationTexture = materialization.texture
            presentationTextureExtent = materialization.extent
            presentationTextureGeneration &+= 1
            if transitionTexture != nil { beginCrossfade() }
            if coversPresentationExtent, pendingDisplayID == nil {
                retainedCompleteTexture = materialization.texture
                retainedCompleteTextureExtent = materialization.extent
                retainedCompleteGeneration &+= 1
            }
            // The fallback drawable can complete before this callback's main-actor hop. Keep the
            // retained texture in rollback state if the publication was already confirmed.
            if pendingDisplayID == nil {
                lastValidPresentationTexture = materialization.texture
                lastValidPresentationTextureExtent = materialization.extent
            }
            requestDisplay()
        } else if isCurrentMaterialization, let pendingDisplayID {
            // The Core Image fallback may have skipped rollback because this texture was still
            // outstanding. Once materialization itself fails, the previous frame has to return.
            finishCrossfade()
            rejectPresentation(displayRevision: pendingDisplayID)
        }
    }

    /// True while the publication at `surfaceRevision` is waiting for its display texture.
    /// A failed drawable command buffer must not roll the canvas back until that texture lands.
    fileprivate func isAwaitingPresentationTexture(surfaceRevision: UInt64) -> Bool {
        pendingPresentationMaterializationRevision == surfaceRevision && revision == surfaceRevision
    }

    private func trimTelemetry() {
        guard telemetryByRevision.count > LiveEditTelemetry.maximumRetainedSamples else { return }
        let revisions = telemetryByRevision.keys.sorted()
        for revision in revisions.prefix(
            telemetryByRevision.count - LiveEditTelemetry.maximumRetainedSamples)
        {
            telemetryByRevision.removeValue(forKey: revision)
            submittedTelemetryRevisions.remove(revision)
            skippedTelemetryRevisions.remove(revision)
        }
    }

    fileprivate func markGPUCompletion(revision: UInt64, time: TimeInterval) {
        guard let pending = telemetryByRevision[revision] else { return }
        pending.telemetry.mark(revision, gpuCompletion: time)
        if let source = pending.source {
            KromoraObservability.liveEdit(
                .gpuComplete, source: source, quality: pending.quality,
                revision: revision)
        }
    }

    /// A draw attempt reached the surface but found no drawable or command buffer. The pending
    /// publication remains the candidate, so only the attempt is recorded here.
    func markDrawUnavailable() {
        guard let revision = pendingGPURevision else { return }
        telemetryByRevision[revision]?.telemetry.markUnavailableDraw(revision)
    }

    fileprivate func markPresentationFailed(revision: UInt64) {
        // The candidate never reached pixels, so it is discarded rather than counted as presented.
        telemetryByRevision[revision]?.telemetry.discard(revision)
        presentationConfirmations.removeValue(forKey: revision)
        submittedPresentationConfirmations.remove(revision)
        skippedPresentationConfirmations.remove(revision)
        telemetryByRevision.removeValue(forKey: revision)
        submittedTelemetryRevisions.remove(revision)
        skippedTelemetryRevisions.remove(revision)
        if pendingGPURevision == revision { pendingGPURevision = nil }
    }

    /// Presented callbacks that matched no pending record and so were not applied: a duplicate
    /// confirmation for a drawable already counted, or a late callback for a frame that a newer
    /// publication, a source switch, or `clear()` already retired.
    @ObservationIgnored private(set) var ignoredPresentationConfirmations = 0

    func ignorePresentationConfirmation() {
        ignoredPresentationConfirmations &+= 1
    }

    /// Returns `true` when Metal skipped this drawable and the caller should request another draw.
    /// A skipped drawable remains pending: it is a valid render candidate, but it has not reached
    /// visible pixels, so the producer's visible-frame confirmation must wait for a real retry.
    @discardableResult
    func markDrawablePresented(revision: UInt64, time: TimeInterval) -> Bool {
        let pending = telemetryByRevision[revision]
        guard pending != nil || presentationConfirmations[revision] != nil else {
            ignoredPresentationConfirmations &+= 1
            return false
        }
        if time > 0 {
            pending?.recordPresentation(revision: revision, at: time)
        } else if let fallback = zeroPresentedTimeFallback {
            // Capture host without drawable scan-out (screen sharing/headless session). A real
            // drawable still went through the presentation lifecycle and the capture needs a
            // timestamp; this is the same fallback clock the MetalPresentationBenchmark capture
            // procedure uses.
            pending?.recordPresentation(revision: revision, at: fallback())
        } else {
            // Metal reports zero when a drawable was skipped. Do not turn a skipped frame into a
            // false presentation sample. Keep the candidate and its confirmation pending so the
            // producer does not mistake an occluded frame for pixels the user received. Re-arm
            // the revision for the next drawable; the coordinator bounds how often that happens.
            pending?.telemetry.markSkippedDrawable(revision)
            if pending != nil { skippedTelemetryRevisions.insert(revision) }
            if presentationConfirmations[revision] != nil {
                skippedPresentationConfirmations.insert(revision)
                submittedPresentationConfirmations.remove(revision)
            }
            pendingGPURevision = revision
            return true
        }
        if let pending, let source = pending.source {
            KromoraObservability.liveEdit(
                .drawablePresented, source: source, quality: pending.quality,
                revision: revision, detail: "displayed")
        }
        telemetryByRevision.removeValue(forKey: revision)
        submittedTelemetryRevisions.remove(revision)
        skippedTelemetryRevisions.remove(revision)
        submittedPresentationConfirmations.remove(revision)
        skippedPresentationConfirmations.remove(revision)
        let confirmation = presentationConfirmations.removeValue(forKey: revision)
        confirmation?()
        return false
    }
    /// Invalidate the active source's pixels for a photo switch while leaving the departing frame
    /// visible on the drawable until the new source presents (or the view stops showing it).
    func clearForSourceSwitch() {
        let departingFrameIsOnScreen = image != nil || holdsDepartingFrame
        clear()
        holdsDepartingFrame = departingFrameIsOnScreen
    }

    /// Drop the display hint when a source switch finishes without a replacement frame.
    /// The drawable can be unmounted after failure, so carrying this hint into a later switch
    /// would claim that a frame is still retained when the layer may already be gone.
    func discardDepartingFrame() {
        holdsDepartingFrame = false
    }

    func clear() {
        holdsDepartingFrame = false
        finishCrossfade()
        presentedDigest = nil
        staleRefinementPending = false
        presentedFidelity = .settled
        presentedAssetID = nil
        lastConfirmedTransitionPolicy = .initial
        image = nil
        semanticCoveragePending = false
        presentationImageExtent = nil
        coversPresentationExtent = false
        presentationNavigation = nil
        layoutImageExtent = nil
        space = .current
        lastValidImage = nil
        presentationTexture = nil
        presentationTextureExtent = nil
        presentationHistogramSample = nil
        presentationTextureGeneration &+= 1
        lastValidPresentationTexture = nil
        lastValidPresentationTextureExtent = nil
        lastValidPresentationImageExtent = nil
        lastValidLayoutImageExtent = nil
        lastValidCoversPresentationExtent = false
        lastValidPresentationNavigation = nil
        lastValidSpace = .current
        retainedCompleteImage = nil
        retainedCompletePresentationImageExtent = nil
        retainedCompleteLayoutImageExtent = nil
        retainedCompleteTexture = nil
        retainedCompleteTextureExtent = nil
        retainedCompleteSpace = .current
        retainedCompleteDetail = nil
        retainedCompleteGeneration &+= 1
        lastValidDetail = nil
        currentDetail = nil
        revision &+= 1
        pendingDisplayID = nil
        // A source switch invalidates any telemetry attached to the previous drawable. Its
        // command buffer may still complete, but it must not be attributed to the next source.
        pendingGPURevision = nil
        telemetryByRevision.removeAll()
        submittedTelemetryRevisions.removeAll()
        skippedTelemetryRevisions.removeAll()
        presentationConfirmations.removeAll()
        submittedPresentationConfirmations.removeAll()
        skippedPresentationConfirmations.removeAll()
        pendingPresentationMaterializationRevision = nil
        pendingPresentationMaterialization = nil
        presentationMaterializations.removeAll()
    }

    /// The navigation applied to the visible photo. Live pan uses the pointer whenever a complete
    /// underlay can fill newly exposed edges; a lone partial ROI stays at its publish-time
    /// transform so it cannot uncover the canvas.
    func navigationForPresentation(
        _ current: CanvasNavigation, viewport: CGSize? = nil
    ) -> CanvasNavigation {
        presentationStack(for: current, viewport: viewport)?.detail.navigation ?? current
    }

    /// True when a confirmed complete photo is drawn under a partial ROI during pointer motion, or
    /// whenever the ROI no longer covers what `viewport` shows at `current`.
    func presentsCompleteCoverageUnderlay(
        for current: CanvasNavigation, viewport: CGSize? = nil
    ) -> Bool {
        presentationStack(for: current, viewport: viewport)?.underlay != nil
    }

    /// True when the previous partial ROI stays drawn while the newest ROI's texture is pending.
    func presentsHeldDetail(for current: CanvasNavigation) -> Bool {
        presentationStack(for: current)?.heldDetail != nil
    }

    fileprivate struct PresentationFrame {
        let image: CIImage
        let texture: MTLTexture?
        let textureExtent: CGRect?
        let presentationImageExtent: CGRect?
        let layoutImageExtent: CGRect?
        let space: WorkingSpace
        let navigation: CanvasNavigation
        let generation: UInt64
        let usesRetainedCompleteFrame: Bool
        let alpha: Float
    }

    fileprivate struct PresentationStack {
        let detail: PresentationFrame
        let underlay: PresentationFrame?
        let transition: PresentationFrame?
        /// The previous partial ROI, drawn between the underlay and `detail` while the new
        /// detail's texture is still materializing so a pan never drops to underlay-only.
        var heldDetail: PresentationFrame? = nil
    }

    /// Whether the published ROI's texture covers every part of the photo that `viewport` shows at
    /// `navigation`. Areas outside the photo are letterbox and need no coverage. A complete frame
    /// covers itself, and a missing layout or viewport is treated as covered.
    private func detailCoversViewport(_ viewport: CGSize?, navigation: CanvasNavigation) -> Bool {
        guard let viewport, viewport.width > 0, viewport.height > 0,
            let extent = presentationImageExtent, extent.width > 0, extent.height > 0,
            let layout = coversPresentationExtent ? extent : layoutImageExtent,
            layout.width > 0, layout.height > 0
        else { return true }
        let transform = navigation.transform(imageExtent: extent, viewportSize: viewport)
        guard transform.scale.isFinite, transform.scale > 0 else { return true }
        // The transform places the extent's origin at `transform.origin`; the viewport's corners
        // map back into the extent's own coordinates from there.
        let visible = CGRect(
            x: extent.minX - transform.origin.x / transform.scale,
            y: extent.minY - transform.origin.y / transform.scale,
            width: viewport.width / transform.scale,
            height: viewport.height / transform.scale
        )
        let shown = visible.intersection(extent)
        guard !shown.isNull, shown.width > 0, shown.height > 0 else { return true }
        let tolerance: CGFloat = 0.000_1
        return layout.insetBy(dx: -tolerance, dy: -tolerance).contains(shown)
    }

    /// Select the pixels that may be moved under the pointer. A partial ROI is detail: it follows
    /// the pointer so the already-visible region stays sharp. The last complete photo is coverage:
    /// it is drawn underneath at the same transform so a pan cannot expose the canvas. Only when
    /// that complete frame does not yet exist does the ROI freeze at its publish-time navigation.
    fileprivate func presentationStack(
        for current: CanvasNavigation, viewport: CGSize? = nil
    ) -> PresentationStack? {
        guard let image else { return nil }

        // The complete photo is admitted under a partial ROI when the ROI was planned for another
        // navigation, or when it does not cover what the viewport shows now. The second case is a
        // resize at an unchanged navigation: the same transform reveals more of the photo, and
        // without the underlay the newly visible edge would show the canvas until the next ROI.
        let movedSincePublication = presentationNavigation != nil
            && presentationNavigation != current
        let hasCompleteUnderlay =
            !coversPresentationExtent
            && (movedSincePublication || !detailCoversViewport(viewport, navigation: current))
            && retainedCompleteImage != nil

        let detailNavigation: CanvasNavigation
        if coversPresentationExtent || hasCompleteUnderlay {
            detailNavigation = current
        } else {
            detailNavigation = presentationNavigation ?? current
        }

        let detail = PresentationFrame(
            image: image,
            texture: presentationTexture,
            textureExtent: presentationTextureExtent,
            presentationImageExtent: presentationImageExtent,
            layoutImageExtent: coversPresentationExtent
                ? presentationImageExtent : layoutImageExtent,
            space: space,
            navigation: detailNavigation,
            generation: presentationTextureGeneration,
            usesRetainedCompleteFrame: false,
            alpha: crossfadeProgress() ?? 1
        )
        let transitionFrame: PresentationFrame? = {
            guard crossfadeProgress() != nil,
                  let texture = transitionTexture, let textureExtent = transitionTextureExtent
            else { return nil }
            return PresentationFrame(
                image: retainedCompleteImage ?? image, texture: texture,
                textureExtent: textureExtent,
                presentationImageExtent: transitionImageExtent,
                layoutImageExtent: transitionLayoutImageExtent ?? transitionImageExtent,
                space: transitionSpace, navigation: current,
                generation: presentationTextureGeneration &- 1,
                usesRetainedCompleteFrame: false, alpha: 1
            )
        }()
        // The new detail's histogram copy is asynchronous. Until it lands, keep the last confirmed
        // partial ROI of the same source on screen instead of exposing only the underlay.
        var heldDetail: PresentationFrame?
        if hasCompleteUnderlay, presentationTexture == nil,
            let texture = lastValidPresentationTexture,
            let textureExtent = lastValidPresentationTextureExtent,
            !lastValidCoversPresentationExtent,
            let held = lastValidDetail, let pending = currentDetail,
            held.identity.sourceToken == pending.identity.sourceToken
        {
            heldDetail = PresentationFrame(
                image: lastValidImage ?? image,
                texture: texture, textureExtent: textureExtent,
                presentationImageExtent: lastValidPresentationImageExtent,
                layoutImageExtent: lastValidLayoutImageExtent,
                space: lastValidSpace,
                navigation: current,
                generation: presentationTextureGeneration,
                usesRetainedCompleteFrame: false, alpha: 1
            )
        }
        guard hasCompleteUnderlay, let retainedCompleteImage else {
            return PresentationStack(detail: detail, underlay: nil, transition: transitionFrame)
        }

        let underlay = PresentationFrame(
            image: retainedCompleteImage,
            texture: retainedCompleteTexture,
            textureExtent: retainedCompleteTextureExtent,
            presentationImageExtent: retainedCompletePresentationImageExtent,
            layoutImageExtent: retainedCompleteLayoutImageExtent
                ?? retainedCompletePresentationImageExtent,
            space: retainedCompleteSpace,
            navigation: current,
            generation: retainedCompleteGeneration,
            usesRetainedCompleteFrame: true,
            alpha: 1
        )
        return PresentationStack(
            detail: detail, underlay: underlay, transition: transitionFrame, heldDetail: heldDetail)
    }

    private struct MaterializationSubmission {
        let texture: MTLTexture
        let histogramReadbackBuffer: MTLBuffer
        let histogramWidth: Int
        let histogramHeight: Int
        let histogramBytesPerRow: Int
        let histogramByteCount: Int
        let extent: CGRect
        let commandBuffer: MTLCommandBuffer
    }

    private struct HistogramReadbackSubmission {
        let readbackBuffer: MTLBuffer
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let byteCount: Int
    }

    /// Convert a completed preview image to the drawable's display format once per publication,
    /// then sample that texture into a small CPU-readable buffer in the same command buffer.
    /// The returned texture is deliberately separate from the source CIImage: the latter may
    /// retain a private render texture, while this copy owns the exact color-space conversion
    /// needed at the presentation boundary and can be sampled without Core Image evaluation.
    private static func makePresentationTexture(
        image: CIImage, space: WorkingSpace
    ) -> MaterializationSubmission? {
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0,
            extent.width.isFinite, extent.height.isFinite,
            extent.width <= CGFloat(Int32.max), extent.height <= CGFloat(Int32.max),
            let width = Int(exactly: extent.width), let height = Int(exactly: extent.height),
            width > 0, height > 0
        else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.presentationPixelFormat, width: width, height: height,
            mipmapped: true
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = RenderEngine.presentationDevice.makeTexture(descriptor: descriptor)
        else {
            return nil
        }
        let translated = image.transformed(
            by: CGAffineTransform(
                translationX: -extent.minX, y: -extent.minY
            ))
        guard let commandBuffer = RenderEngine.presentationQueue.makeCommandBuffer() else {
            return nil
        }
        RenderEngine.presentationContext.render(
            translated, to: texture, commandBuffer: commandBuffer,
            bounds: CGRect(origin: .zero, size: extent.size),
            colorSpace: space.cgColorSpace
        )
        // Mip levels are not built here. The presenter generates them on the first draw that
        // minifies this texture, so a frame drawn at 1:1 or larger never pays for them.
        guard
            let sample = encodeHistogramSample(
                from: texture, space: space, commandBuffer: commandBuffer
            )
        else { return nil }
        RenderDiagnostics.notePresentationCoreImageEvaluation()
        return MaterializationSubmission(
            texture: texture, histogramReadbackBuffer: sample.readbackBuffer,
            histogramWidth: sample.width, histogramHeight: sample.height,
            histogramBytesPerRow: sample.bytesPerRow,
            histogramByteCount: sample.byteCount, extent: extent,
            commandBuffer: commandBuffer)
    }

    private static func encodeHistogramSample(
        from texture: MTLTexture, space: WorkingSpace, commandBuffer: MTLCommandBuffer
    ) -> HistogramReadbackSubmission? {
        guard
            let sampleSize = HistogramData.presentationSampleSize(
                width: texture.width, height: texture.height
            )
        else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: sampleSize.width, height: sampleSize.height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderWrite]
        descriptor.storageMode = .shared
        guard
            let sampleTexture = RenderEngine.presentationDevice.makeTexture(
                descriptor: descriptor
            ),
            let textureImage = CIImage(
                mtlTexture: texture, options: [.colorSpace: space.cgColorSpace]
            )
        else { return nil }
        let scaleX = CGFloat(sampleSize.width) / CGFloat(texture.width)
        let scaleY = CGFloat(sampleSize.height) / CGFloat(texture.height)
        let scaledTextureImage = textureImage.transformed(
            by: CGAffineTransform(scaleX: scaleX, y: scaleY)
        )
        RenderEngine.presentationContext.render(
            scaledTextureImage, to: sampleTexture, commandBuffer: commandBuffer,
            bounds: CGRect(
                origin: .zero,
                size: CGSize(
                    width: sampleSize.width, height: sampleSize.height
                )), colorSpace: space.cgColorSpace
        )

        let bytesPerRow = ((sampleSize.width * 8 + 255) / 256) * 256
        let byteCount = bytesPerRow * sampleSize.height
        guard
            let readbackBuffer = RenderEngine.presentationDevice.makeBuffer(
                length: byteCount, options: .storageModeShared
            ), let blit = commandBuffer.makeBlitCommandEncoder()
        else { return nil }
        blit.copy(
            from: sampleTexture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: sampleSize.width, height: sampleSize.height, depth: 1),
            to: readbackBuffer, destinationOffset: 0,
            destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount
        )
        blit.endEncoding()
        return HistogramReadbackSubmission(
            readbackBuffer: readbackBuffer, width: sampleSize.width,
            height: sampleSize.height, bytesPerRow: bytesPerRow, byteCount: byteCount
        )
    }
}

/// Persistent CAMetalLayer/MTKView destination for the completed preview texture.
struct PreviewSurfaceView: NSViewRepresentable {
    let surface: PreviewSurface
    var navigation: CanvasNavigation = CanvasNavigation()
    /// Point-space visible area inside the stable, top-aligned drawable.
    var viewportSize: CGSize?
    var onScrollZoom: ((CGFloat, CGPoint, CGSize) -> Void)?
    var onDoubleClick: ((CGPoint, CGSize) -> Void)?
    var onCanvasInteractionBegan: (() -> Void)?
    var onCanvasInteractionEnded: (() -> Void)?
    var onPan: ((CGSize, CGSize) -> Void)?
    var onMagnify: ((CGFloat, CGPoint, CGSize) -> Void)?
    var isWhiteBalanceSampling = false
    var onWhiteBalanceSamplePoint: ((CGPoint, CGSize, Bool) -> Void)?
    /// The drawable reports backing pixels, which is the only reliable size across mixed-DPI
    /// windows and side-by-side panels. SwiftUI point geometry is not sufficient here.
    var onDrawableSizeChange: ((CGSize) -> Void)?
    /// Supplies the clamped navigation state after source/viewport geometry is reconciled.
    var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
    /// Crop-mode Straighten is deliberately a view-space transform. The render request remains
    /// unstraightened so the photo can turn beneath the stable, axis-aligned crop overlay.
    var viewSpaceRotationAngle: Double = 0
    /// When true, the MTKView declines AppKit hit testing so an overlay (crop) can own pointer
    /// input. SwiftUI `allowsHitTesting(false)` is not enough on its own because the representable
    /// still participates in the NSView hit-test walk.
    var ignoresHits: Bool = false
    var reduceMotion: Bool = false

    /// The canvas is sized by its surrounding SwiftUI frames. Supplying that proposal directly
    /// avoids asking AppKit to infer an intrinsic size for MTKView during layout.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MTKView, context: Context) -> CGSize? {
        Self.layoutSize(for: proposal)
    }

    static func layoutSize(for proposal: ProposedViewSize) -> CGSize {
        CGSize(width: proposedDimension(proposal.width), height: proposedDimension(proposal.height))
    }

    private static func proposedDimension(_ dimension: CGFloat?) -> CGFloat {
        guard let dimension, dimension.isFinite else { return 1 }
        return dimension
    }

    func makeNSView(context: Context) -> MTKView {
        let view = PreviewMTKView(frame: .zero, device: context.coordinator.device)
        surface.attachPresentationLifecycle()
        surface.attachDisplayView(view)
        surface.setReduceMotion(reduceMotion)
        context.coordinator.attach(surface)
        context.coordinator.navigation = navigation
        context.coordinator.viewSpaceRotationAngle = viewSpaceRotationAngle
        context.coordinator.onDrawableSizeChange = onDrawableSizeChange
        context.coordinator.onCanvasGeometryChange = onCanvasGeometryChange
        view.viewportSize = viewportSize
        view.onScrollZoom = onScrollZoom
        view.onDoubleClick = onDoubleClick
        view.onCanvasInteractionBegan = onCanvasInteractionBegan
        view.onCanvasInteractionEnded = onCanvasInteractionEnded
        view.onPan = onPan
        view.onMagnify = onMagnify
        view.isWhiteBalanceSampling = isWhiteBalanceSampling
        view.onWhiteBalanceSamplePoint = onWhiteBalanceSamplePoint
        view.ignoresHits = ignoresHits
        view.delegate = context.coordinator
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.framebufferOnly = false
        view.colorPixelFormat = PreviewSurface.presentationPixelFormat
        view.colorspace = WorkingSpace.current.cgColorSpace
        view.autoResizeDrawable = true
        view.onEffectiveAppearanceChange = { [weak coordinator = context.coordinator] appearance in
            coordinator?.appearanceDidChange(appearance)
        }
        context.coordinator.startDisplayObservation()
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        if context.coordinator.surface !== surface {
            context.coordinator.surface?.detachDisplayView(view)
            surface.attachDisplayView(view)
        }
        context.coordinator.attach(surface)
        surface.setReduceMotion(reduceMotion)
        // Reading the revision makes SwiftUI call this update for every published frame.
        _ = surface.revision
        context.coordinator.navigation = navigation
        context.coordinator.viewSpaceRotationAngle = viewSpaceRotationAngle
        context.coordinator.onDrawableSizeChange = onDrawableSizeChange
        context.coordinator.onCanvasGeometryChange = onCanvasGeometryChange
        if let view = view as? PreviewMTKView {
            view.viewportSize = viewportSize
            view.onScrollZoom = onScrollZoom
            view.onDoubleClick = onDoubleClick
            view.onCanvasInteractionBegan = onCanvasInteractionBegan
            view.onCanvasInteractionEnded = onCanvasInteractionEnded
            view.onPan = onPan
            view.onMagnify = onMagnify
            view.isWhiteBalanceSampling = isWhiteBalanceSampling
            view.onWhiteBalanceSamplePoint = onWhiteBalanceSamplePoint
            view.ignoresHits = ignoresHits
        }
        // SwiftUI may call updateNSView before the MTKView has a drawable (notably while a
        // NavigationSplitView is replacing the selected image). The delegate will retry when the
        // view is laid out and when it receives its next drawable instead of losing this revision.
        view.setNeedsDisplay(view.bounds)
    }

    static func dismantleNSView(_ view: MTKView, coordinator: Coordinator) {
        coordinator.stopDisplayObservation()
        coordinator.surface?.detachDisplayView(view)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject, MTKViewDelegate {
        let context: CIContext = RenderEngine.presentationContext
        let device: MTLDevice = RenderEngine.presentationDevice
        let commandQueue: MTLCommandQueue = RenderEngine.presentationQueue
        weak var surface: PreviewSurface?
        weak var view: MTKView?
        var navigation = CanvasNavigation()
        var viewSpaceRotationAngle: Double = 0
        var onDrawableSizeChange: ((CGSize) -> Void)?
        var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
        private var lastDrawnRevision: UInt64?
        private var lastDrawnNavigation: CanvasNavigation?
        private var lastDrawnViewSpaceRotationAngle: Double?
        private var lastDrawnTextureGeneration: UInt64?
        private var lastDrawableSize: (width: Int, height: Int)?
        private var lastDrawnViewportSize: CGSize?
        /// A drawable can be skipped after its command buffer has been submitted. Remember which
        /// draw needs replaying so the completion handler cannot mark the skipped revision as the
        /// settled frame and suppress the retry.
        private var skippedDrawNeedsRetry = false
        /// A paused MTKView is explicitly invalidated for each retry. Keep that invalidation
        /// coalesced and paced to the next main-runloop turn; otherwise an occluded view can
        /// manufacture an unbounded stream of drawable submissions.
        private var retryTask: Task<Void, Never>?
        private var retryScheduled = false
        private var skippedPresentationRevision: UInt64?
        private var consecutiveSkippedDraws = 0
        private var skippedDrawRetriesSuppressed = false
        /// Set by `stopDisplayObservation`. A draw completing after teardown must not schedule a
        /// retry for a view the representable has already dismantled.
        private var isStopped = false
        /// Identifies the surface attachment this coordinator draws now. It advances when a different
        /// surface is attached and when teardown stops the view, so a draw or presented callback
        /// captured under an earlier attachment can be recognized and kept away from current state.
        private(set) var attachmentGeneration: UInt64 = 0
        /// Presented callbacks from a replaced or stopped attachment. The submitting surface still settles
        /// its own confirmation; this coordinator's retry and redraw state ignores the callback.
        private(set) var fencedPresentationCallbacks = 0
        /// Supplies the drawable for one draw attempt. Production asks the view, which returns nil
        /// when the drawable pool is exhausted; a gated test substitutes nil to model that outage.
        var drawableSource: (MTKView) -> (any CAMetalDrawable)? = { $0.currentDrawable }
        fileprivate static let maximumConsecutiveSkippedDraws = 3
        /// Keep one drawable submission in flight and redraw only the newest surface state when it
        /// completes. Processing has already completed on RenderEngine's queue; this pacer bounds
        /// only the small transform/compositing pass and drawable submissions.
        private var isDrawing = false
        private var needsDisplayAfterInFlightDraw = false
        /// Textures whose mip chain this presenter has generated on the presentation queue. Only
        /// textures in the current stack are kept; the strong references also keep a retired
        /// texture's identity from being reused by a new allocation while it is still listed.
        private var mipmappedTextures: [MTLTexture] = []
        private var displayNotificationTokens: [NSObjectProtocol] = []
        private let pipeline: MTLRenderPipelineState?
        private let readbackPipeline: MTLRenderPipelineState?
        private let samplerState: MTLSamplerState?
        /// Test/debug seam: the drawable path needs this pipeline. A missing bundled `.metal`
        /// source must not abort process launch; the coordinator then uses the Core Image fallback.
        var hasPresentationPipeline: Bool { pipeline != nil }
        var hasReadbackPipeline: Bool { readbackPipeline != nil }

        private struct Vertex {
            var position: SIMD2<Float>
            var texcoord: SIMD2<Float>
        }

        private struct Uniforms {
            var transformOrigin: SIMD2<Float>
            var imageOrigin: SIMD2<Float>
            var imageSize: SIMD2<Float>
            var scale: Float
            var viewportSize: SIMD2<Float>
            var rotationCenter: SIMD2<Float>
            var rotationRadians: Float
            var alpha: Float
        }

        /// The fragment shader returns premultiplied color scaled by the transition alpha, so the
        /// source factor is `.one`; `.sourceAlpha` would apply coverage a second time and darken
        /// partially covered edges.
        static func configurePremultipliedBlending(_ attachment: MTLRenderPipelineColorAttachmentDescriptor) {
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        override init() {
            // The presentation shaders are precompiled by scripts/build-metal-libraries.sh into
            // KromoraPresentation.metallib. Loading library data performs no runtime source
            // compilation, keeping first-frame presentation off the Metal compiler.
            let library: MTLLibrary?
            if let url = KromoraKitResourceBundle.presentationMetallibURL() {
                library = try? RenderEngine.presentationDevice.makeLibrary(URL: url)
            } else {
                library = RenderEngine.presentationDevice.makeDefaultLibrary()
            }

            // Metal aborts in validateWithDevice when either function is nil. Keep the optional
            // pipeline and fall through to the Core Image compatibility seam instead.
            if let vertex = library?.makeFunction(name: "preview_quad_vertex"),
                let fragment = library?.makeFunction(name: "preview_quad_fragment")
            {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = fragment
                descriptor.colorAttachments[0].pixelFormat = PreviewSurface.presentationPixelFormat
                Self.configurePremultipliedBlending(descriptor.colorAttachments[0])
                pipeline = try? RenderEngine.presentationDevice.makeRenderPipelineState(
                    descriptor: descriptor)
                // Same shader into the 8-bit readback target used by the offscreen seam.
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                readbackPipeline = try? RenderEngine.presentationDevice.makeRenderPipelineState(
                    descriptor: descriptor)
            } else {
                pipeline = nil
                readbackPipeline = nil
            }

            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.mipFilter = .linear
            samplerDescriptor.maxAnisotropy = 4
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            samplerState = RenderEngine.presentationDevice.makeSamplerState(
                descriptor: samplerDescriptor)
            super.init()
        }

        /// Binds the surface this coordinator draws. A different surface starts a new attachment. The
        /// previous surface's retry budget and last-drawn marker describe its frames, and surface
        /// revisions are not unique across surfaces, so neither may carry over to this one.
        func attach(_ surface: PreviewSurface) {
            guard self.surface !== surface else { return }
            self.surface = surface
            attachmentGeneration &+= 1
            resetSkippedDrawBackoff()
            forgetLastDrawnFrame()
        }

        /// A screen move can change the drawable's backing/color space without changing the
        /// published image. Repaint the retained texture into the new drawable, while keeping the
        /// settled-frame confirmation attached to the publication rather than to each repaint.
        func startDisplayObservation() {
            isStopped = false
            guard displayNotificationTokens.isEmpty else { return }
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didChangeScreenNotification,
                NSWindow.didChangeBackingPropertiesNotification,
                NSApplication.didChangeScreenParametersNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
            ]
            displayNotificationTokens = names.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.displayConfigurationChanged() }
                }
            }
        }

        func stopDisplayObservation() {
            isStopped = true
            attachmentGeneration &+= 1
            retryTask?.cancel()
            retryTask = nil
            retryScheduled = false
            let center = NotificationCenter.default
            displayNotificationTokens.forEach(center.removeObserver)
            displayNotificationTokens.removeAll()
        }

        private func displayConfigurationChanged() {
            resetSkippedDrawBackoff()
            lastDrawableSize = nil
            if isDrawing {
                needsDisplayAfterInFlightDraw = true
            } else {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
            }
            view?.setNeedsDisplay(view?.bounds ?? .zero)
        }

        /// Explicit seam for a visibility/occlusion observer. Notification-driven display
        /// changes use the same path, and tests can model a restore without requiring a window.
        func visibilityDidChange() {
            displayConfigurationChanged()
        }

        private static func metalFrames(in stack: PreviewSurface.PresentationStack) -> [PreviewSurface.PresentationFrame] {
            var frames: [PreviewSurface.PresentationFrame] = []
            if let transition = stack.transition {
                frames.append(transition)
            }
            if let underlay = stack.underlay, underlay.texture != nil, underlay.textureExtent != nil {
                frames.append(underlay)
            }
            if stack.detail.texture != nil, stack.detail.textureExtent != nil {
                frames.append(stack.detail)
            } else if let held = stack.heldDetail {
                frames.append(held)
            }
            return frames
        }

        private static func textureGeneration(for stack: PreviewSurface.PresentationStack) -> UInt64 {
            stack.detail.generation &+ (stack.underlay?.generation ?? 0)
        }

        /// True when a draw at `scale` drawn pixels per point samples `texture` below its own
        /// resolution. Texels per drawn pixel above one is minification, the only case that reads
        /// the mip chain; at 1:1 or magnified the sampler's level of detail stays at zero.
        static func isMinified(texture: MTLTexture, imageSize: CGSize, scale: CGFloat) -> Bool {
            guard scale > 0, imageSize.width > 0, imageSize.height > 0 else { return true }
            let texelsPerPointX = CGFloat(texture.width) / imageSize.width
            let texelsPerPointY = CGFloat(texture.height) / imageSize.height
            return max(texelsPerPointX, texelsPerPointY) / scale > 1
        }

        /// Build the mip chain of each texture this draw minifies, once per texture, and return the
        /// textures it built. Textures drawn at 1:1 or larger never pay for mip generation.
        private func prepareMipmaps(
            for frames: [PreviewSurface.PresentationFrame], destination: CGRect,
            rotation: Double, commandBuffer: MTLCommandBuffer
        ) -> [MTLTexture] {
            mipmappedTextures.removeAll { cached in
                !frames.contains { $0.texture === cached }
            }
            var targets: [MTLTexture] = []
            for frame in frames {
                guard let texture = frame.texture, texture.mipmapLevelCount > 1,
                    let textureExtent = frame.textureExtent,
                    !mipmappedTextures.contains(where: { $0 === texture }),
                    !targets.contains(where: { $0 === texture }),
                    let uniforms = Self.quadGeometry(
                        imageExtent: frame.layoutImageExtent ?? textureExtent,
                        navigation: frame.navigation, destination: destination,
                        virtualExtent: frame.presentationImageExtent,
                        viewSpaceRotationAngle: rotation, alpha: frame.alpha),
                    Self.isMinified(
                        texture: texture,
                        imageSize: CGSize(
                            width: CGFloat(uniforms.imageSize.x),
                            height: CGFloat(uniforms.imageSize.y)),
                        scale: CGFloat(uniforms.scale))
                else { continue }
                targets.append(texture)
            }
            guard !targets.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() else {
                return []
            }
            for texture in targets {
                blit.generateMipmaps(for: texture)
            }
            blit.endEncoding()
            return targets
        }

        private func encode(
            _ frames: [PreviewSurface.PresentationFrame], destination: CGRect, rotation: Double,
            encoder: MTLRenderCommandEncoder, readback: Bool = false
        ) {
            guard let pipeline = readback ? readbackPipeline : pipeline, let samplerState
            else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            for frame in frames {
                guard let texture = frame.texture,
                    let textureExtent = frame.textureExtent,
                    var uniforms = Self.quadGeometry(
                        imageExtent: frame.layoutImageExtent ?? textureExtent,
                        navigation: frame.navigation,
                        destination: destination,
                        virtualExtent: frame.presentationImageExtent,
                        viewSpaceRotationAngle: rotation, alpha: frame.alpha
                    )
                else { continue }
                // Metal copies each `setBytes` payload into the encoder during the call, so the
                // quad allocates no MTLBuffer and nothing it references can be overwritten while
                // the command buffer is in flight. Each payload is far below the 4 KB limit.
                Self.quadVertices.withUnsafeBytes { rawBuffer in
                    encoder.setVertexBytes(
                        rawBuffer.baseAddress!, length: rawBuffer.count, index: 0)
                }
                encoder.setVertexBytes(
                    &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(
                    &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(
                    type: .triangleStrip, vertexStart: 0,
                    vertexCount: Self.quadVertices.count)
            }
        }

        func draw(in view: MTKView) {
            self.view = view
            guard !isDrawing else {
                // A publication or texture can arrive while the previous command buffer is still
                // committing. Dropping that display request left the new edit in `surface.image`
                // and the previous photo on the drawable.
                needsDisplayAfterInFlightDraw = true
                return
            }
            guard let surface else { return }
            // The drawable is written in the published frame's space (texture blit and the Core
            // Image fallback alike), so the layer tag must follow it rather than a global default.
            let frameColorSpace = surface.space.cgColorSpace
            if view.colorspace?.name != frameColorSpace.name { view.colorspace = frameColorSpace }
            let drawableAcquisitionStart = LiveEditTelemetryClock.now
            guard let drawable = drawableSource(view),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                drawUnavailable(surface: surface)
                return
            }

            let drawableAcquisitionMS = max(
                0, (LiveEditTelemetryClock.now - drawableAcquisitionStart) * 1_000
            )

            let drawableSize = (drawable.texture.width, drawable.texture.height)
            let backingSize = CGSize(width: drawableSize.0, height: drawableSize.1)
            let viewportBackingSize = Self.viewportBackingSize(in: view, drawableSize: backingSize)
            if let updatedNavigation = onCanvasGeometryChange?(viewportBackingSize) {
                navigation = updatedNavigation
            }
            onDrawableSizeChange?(backingSize)
            guard let stack = surface.presentationStack(
                for: navigation, viewport: viewportBackingSize
            ) else { return }
            let frame = stack.detail
            let drawNavigation = frame.navigation
            let drawTextureGeneration = Self.textureGeneration(for: stack)
            let sameDrawableSize =
                lastDrawableSize?.width == drawableSize.0
                && lastDrawableSize?.height == drawableSize.1
            let sameTextureGeneration =
                lastDrawnTextureGeneration == drawTextureGeneration
            let sameViewSpaceRotation =
                lastDrawnViewSpaceRotationAngle.map {
                    abs($0 - viewSpaceRotationAngle) <= 0.000001
                } ?? false
            // A pan/zoom/fit change does not bump `surface.revision` — it is presentation-only
            // and deliberately does not wait for a new render — so it must independently trigger
            // a redraw here, or dragging the image would have no visible effect until some other
            // change (an edit, a settled render) happened to bump the revision.
            guard
                surface.revision != lastDrawnRevision || !sameDrawableSize
                    || drawNavigation != lastDrawnNavigation || !sameTextureGeneration
                    || !sameViewSpaceRotation || viewportBackingSize != lastDrawnViewportSize
            else {
                return
            }

            let destination = CGRect(
                x: 0, y: 0,
                width: viewportBackingSize.width,
                height: viewportBackingSize.height
            )
            guard destination.width > 0, destination.height > 0,
                frame.image.extent.width > 0, frame.image.extent.height > 0,
                frame.image.extent.width.isFinite, frame.image.extent.height.isFinite
            else { return }

            let presentationRevision = surface.pendingPresentationRevision()
            if let presentationRevision {
                surface.setEffectiveDimensions(
                    revision: presentationRevision,
                    width: drawableSize.0, height: drawableSize.1)
            }
            let displayRevision = surface.pendingDisplayRevision()
            let drawRevision = surface.revision
            let drawViewSpaceRotationAngle = viewSpaceRotationAngle
            isDrawing = true
            let presentationEncodingStart = LiveEditTelemetryClock.now
            let renderPass = view.currentRenderPassDescriptor
            let appearance = view.effectiveAppearance
            let clearColor = Self.canvasBackgroundClearColor(for: appearance)
            renderPass?.colorAttachments[0].clearColor = clearColor
            renderPass?.colorAttachments[0].loadAction = .clear
            renderPass?.colorAttachments[0].storeAction = .store

            let metalFrames = Self.metalFrames(in: stack)
            // Mip levels are built only for textures this draw minifies, and before the render
            // encoder opens, because blit work cannot run inside it.
            let mipmapTargets =
                pipeline != nil && samplerState != nil
                ? prepareMipmaps(
                    for: metalFrames, destination: destination,
                    rotation: drawViewSpaceRotationAngle, commandBuffer: commandBuffer)
                : []
            // A retained complete-frame texture must not be the only thing drawn while the new
            // publication is still a Core Image image. Otherwise an edit stays on the previous
            // photo until that detail texture materializes — and never appears if it does not.
            if !metalFrames.isEmpty, pipeline != nil, samplerState != nil,
                let encoder = renderPass.flatMap({
                    commandBuffer.makeRenderCommandEncoder(descriptor: $0)
                })
            {
                Self.setViewport(destination.size, encoder: encoder)
                encode(
                    metalFrames, destination: destination, rotation: drawViewSpaceRotationAngle,
                    encoder: encoder)
                encoder.endEncoding()
            } else if let output = Self.presentationImage(
                PreviewSurface.mappedImageForPresentation(
                    frame.image, presentationImageExtent: frame.presentationImageExtent,
                    coversPresentationExtent: frame.usesRetainedCompleteFrame
                        || surface.coversPresentationExtent,
                    layoutImageExtent: frame.layoutImageExtent
                ), navigation: drawNavigation,
                destination: destination,
                virtualExtent: frame.presentationImageExtent,
                viewSpaceRotationAngle: drawViewSpaceRotationAngle,
                appearance: appearance
            ) {
                // Compatibility seam for a host without a usable Metal texture/pipeline. The
                // production path above never evaluates this graph on presentation-only redraws.
                let fullDestination = CGRect(origin: .zero, size: backingSize)
                let topAligned = output.transformed(by: CGAffineTransform(
                    translationX: 0, y: backingSize.height - destination.height))
                let background = CIImage(color: CIColor(
                    red: CGFloat(clearColor.red), green: CGFloat(clearColor.green),
                    blue: CGFloat(clearColor.blue), alpha: 1)).cropped(to: fullDestination)
                context.render(
                    topAligned.composited(over: background), to: drawable.texture,
                    commandBuffer: commandBuffer, bounds: fullDestination,
                    colorSpace: frame.space.cgColorSpace)
                RenderDiagnostics.notePresentationCoreImageEvaluation()
            } else {
                isDrawing = false
                return
            }

            // Presenting the drawable is on us. The drawable is submitted only after the complete
            // fitted frame is encoded, so a new frame cannot expose intermediate tiles.
            commandBuffer.present(drawable)
            let presentationEncodingMS = max(
                0, (LiveEditTelemetryClock.now - presentationEncodingStart) * 1_000
            )
            if let presentationRevision {
                surface.markPresentationEncoded(
                    revision: presentationRevision,
                    drawableAcquisitionMS: drawableAcquisitionMS,
                    presentationEncodingMS: presentationEncodingMS
                )
            }
            let submitted = SubmittedDraw(
                drawRevision: drawRevision, navigation: drawNavigation,
                viewSpaceRotationAngle: drawViewSpaceRotationAngle,
                drawableSize: drawableSize, viewportSize: viewportBackingSize,
                textureGeneration: drawTextureGeneration,
                presentationRevision: presentationRevision, displayRevision: displayRevision,
                attachmentGeneration: attachmentGeneration
            )
            commandBuffer.addCompletedHandler { [weak self, weak surface] commandBuffer in
                let succeeded = commandBuffer.status == .completed
                let gpuCompletion =
                    commandBuffer.gpuEndTime > 0
                    ? commandBuffer.gpuEndTime : LiveEditTelemetryClock.now
                Task { @MainActor in
                    self?.finishSubmittedDraw(
                        submitted, on: surface, succeeded: succeeded, gpuCompletion: gpuCompletion)
                }
            }
            if let revision = presentationRevision {
                let generation = attachmentGeneration
                drawable.addPresentedHandler { [weak self, weak surface] drawable in
                    let presentationTime = drawable.presentedTime
                    Task { @MainActor in
                        self?.drawableReportedPresentation(
                            revision: revision, time: presentationTime,
                            on: surface, generation: generation)
                    }
                }
            }
            commandBuffer.commit()
            // Draw first, sample second: queue the sample only after this drawable was submitted.
            // Early exits above leave it pending for the next successful draw.
            surface.encodeDeferredPresentationHistogramSample()
            // Recorded only after commit: a draw that exits before submitting must not leave a
            // texture marked as mip-mapped while its levels were never generated.
            mipmappedTextures.append(contentsOf: mipmapTargets)
            if let revision = presentationRevision {
                surface.markPresentationSubmitted(revision: revision)
            }
        }

        /// Build the bounded image graph sent to the drawable.
        ///
        /// A native-resolution candidate can be much larger than the drawable once navigation
        /// passes 100%. Leaving that transformed extent attached to the source-over graph makes
        /// Core Image's Metal destination evaluate an unnecessarily large working extent and can
        /// fail the command buffer on large sources. Clip before compositing the letterbox and
        /// clip the final result as a second explicit destination contract. The source image is
        /// never downscaled here; only pixels outside the current viewport are discarded.
        static func presentationImage(
            _ image: CIImage, navigation: CanvasNavigation, destination: CGRect,
            virtualExtent: CGRect? = nil, viewSpaceRotationAngle: Double = 0,
            appearance: NSAppearance? = nil
        ) -> CIImage? {
            guard destination.width > 0, destination.height > 0,
                destination.width.isFinite, destination.height.isFinite,
                image.extent.width > 0, image.extent.height > 0,
                image.extent.width.isFinite, image.extent.height.isFinite
            else { return nil }

            let extent = image.extent
            let transformExtent = viewSpaceExtent(
                for: virtualExtent ?? extent, angle: viewSpaceRotationAngle)
            let transform = navigation.transform(
                imageExtent: transformExtent, viewportSize: destination.size)
            guard transform.scale.isFinite, transform.scale > 0,
                transform.imageSize.width.isFinite, transform.imageSize.height.isFinite
            else {
                return nil
            }
            let presentationImage: CIImage
            if abs(viewSpaceRotationAngle) > 0.000001 {
                let radians = CGFloat(viewSpaceRotationAngle * .pi / 180)
                let center = CGPoint(x: image.extent.midX, y: image.extent.midY)
                let rotated = image.transformed(
                    by: CGAffineTransform(translationX: center.x, y: center.y)
                        .rotated(by: radians)
                        .translatedBy(x: -center.x, y: -center.y))
                let targetCenter = CGPoint(
                    x: transformExtent.midX, y: transformExtent.midY)
                presentationImage = rotated.transformed(
                    by: CGAffineTransform(
                        translationX: targetCenter.x - rotated.extent.midX,
                        y: targetCenter.y - rotated.extent.midY))
            } else {
                presentationImage = image
            }
            let transformed = presentationImage
                .transformed(by: transform.affineTransform(for: transformExtent))
            // Core Image's transformed image can sample transparent pixels just beyond its
            // finite extent while the destination compositor filters the perimeter. The Metal
            // quad clamps to the edge texel, so the fallback otherwise blends the canvas color
            // into the outer photo pixels at fractional fit scales. Extend edge samples for
            // filtering, then clip back to the original transformed bounds so framing and alpha
            // outside the image remain unchanged.
            let samplingPadding: CGFloat = 2
            let paddedExtent = presentationImage.extent.insetBy(
                dx: -samplingPadding, dy: -samplingPadding
            )
            let edgeExtended = presentationImage.clampedToExtent().cropped(to: paddedExtent)
            let displayed = edgeExtended
                .transformed(by: transform.affineTransform(for: transformExtent))
                .cropped(to: transformed.extent)
                .cropped(to: destination)
            // Resolve the dedicated canvas color against the editor view's effective appearance.
            // Resolving without that appearance is not reliable at the native presentation
            // boundary: a dark window can otherwise produce a light letterbox.
            let clear = canvasBackgroundClearColor(for: appearance)
            let background = CIImage(
                color: CIColor(
                    red: CGFloat(clear.red), green: CGFloat(clear.green),
                    blue: CGFloat(clear.blue), alpha: 1)
            ).cropped(to: destination)
            return displayed.composited(over: background).cropped(to: destination)
        }

        static func canvasBackgroundClearColor(for appearance: NSAppearance? = nil) -> MTLClearColor
        {
            let color = KromoraTheme.resolvedCanvasBackgroundColor(for: appearance)
            return MTLClearColor(
                red: Double(color.redComponent),
                green: Double(color.greenComponent),
                blue: Double(color.blueComponent), alpha: 1)
        }

        /// At an integer effective scale an unrotated quad's texels map onto whole device pixels, so
        /// the transform origin is snapped such that the quad origin lands on a pixel boundary. A
        /// fractional origin would resample 100 % half a pixel soft and shimmer while panning.
        static func pixelSnappedOrigin(
            _ origin: CGPoint, imageOrigin: CGPoint, scale: CGFloat, isRotated: Bool
        ) -> CGPoint? {
            guard !isRotated, scale >= 1, abs(scale - scale.rounded()) < 0.000_001 else {
                return nil
            }
            let quadX = origin.x + imageOrigin.x * scale
            let quadY = origin.y + imageOrigin.y * scale
            return CGPoint(
                x: origin.x + quadX.rounded() - quadX,
                y: origin.y + quadY.rounded() - quadY)
        }

        /// Every quad is the same unit square; only its uniforms vary.
        private static let quadVertices: [Vertex] = [
            Vertex(position: SIMD2(0, 0), texcoord: SIMD2(0, 0)),
            Vertex(position: SIMD2(1, 0), texcoord: SIMD2(1, 0)),
            Vertex(position: SIMD2(0, 1), texcoord: SIMD2(0, 1)),
            Vertex(position: SIMD2(1, 1), texcoord: SIMD2(1, 1)),
        ]

        private static func quadGeometry(
            imageExtent: CGRect, navigation: CanvasNavigation, destination: CGRect,
            virtualExtent: CGRect?, viewSpaceRotationAngle: Double = 0, alpha: Float = 1
        ) -> Uniforms? {
            let transformExtent = viewSpaceExtent(
                for: virtualExtent ?? imageExtent, angle: viewSpaceRotationAngle)
            let transform = navigation.transform(
                imageExtent: transformExtent, viewportSize: destination.size
            )
            guard transform.scale.isFinite, transform.scale > 0,
                transform.origin.x.isFinite, transform.origin.y.isFinite,
                imageExtent.width > 0, imageExtent.height > 0,
                imageExtent.width.isFinite, imageExtent.height.isFinite,
                destination.width > 0, destination.height > 0,
                destination.width.isFinite, destination.height.isFinite
            else { return nil }

            let isRotated = abs(viewSpaceRotationAngle) > 0.000001
            let imageOrigin = isRotated
                ? CGPoint(
                    x: (transformExtent.width - imageExtent.width) / 2,
                    y: (transformExtent.height - imageExtent.height) / 2)
                : CGPoint(
                    x: imageExtent.minX - transformExtent.minX,
                    y: imageExtent.minY - transformExtent.minY)
            var transformOrigin = transform.origin
            if let snapped = pixelSnappedOrigin(
                transformOrigin, imageOrigin: imageOrigin, scale: transform.scale,
                isRotated: isRotated)
            {
                transformOrigin = snapped
            }
            let origin = CGPoint(
                x: transformOrigin.x + imageOrigin.x * transform.scale,
                y: transformOrigin.y + imageOrigin.y * transform.scale)
            let size = CGSize(width: imageExtent.width * transform.scale,
                              height: imageExtent.height * transform.scale)
            let center = CGPoint(
                x: transformOrigin.x + transformExtent.width * transform.scale / 2,
                y: transformOrigin.y + transformExtent.height * transform.scale / 2)
            let values = [
                origin.x, origin.y, size.width, size.height,
                transform.scale, destination.width, destination.height, center.x, center.y,
                viewSpaceRotationAngle,
            ]
            guard values.allSatisfy({ $0.isFinite }) else { return nil }
            return Uniforms(
                transformOrigin: SIMD2(Float(transformOrigin.x), Float(transformOrigin.y)),
                imageOrigin: SIMD2(
                    Float(imageOrigin.x), Float(imageOrigin.y)),
                imageSize: SIMD2(Float(imageExtent.width), Float(imageExtent.height)),
                scale: Float(transform.scale),
                viewportSize: SIMD2(Float(destination.width), Float(destination.height)),
                rotationCenter: SIMD2(Float(center.x), Float(center.y)),
                // CIImage uses a y-up coordinate system while the presenter uses y-down
                // screen pixels, so the visual transform is the inverse mathematical angle.
                rotationRadians: Float(-viewSpaceRotationAngle * .pi / 180),
                alpha: alpha
            )
        }

        /// The upright crop frame is fitted against the rotated photo's AABB, while the texture
        /// itself remains an unrotated rectangle until the presentation vertex transform turns it.
        static func viewSpaceExtent(for extent: CGRect, angle: Double) -> CGRect {
            guard abs(angle) > 0.000001 else { return extent }
            return CGRect(
                origin: .zero,
                size: CropOverlayInteraction.rotatedImageExtent(of: extent.size, angle: angle))
        }

        /// What one submitted draw reports back when its command buffer completes. Captured at
        /// commit time, so a completion describes the frame it drew, not the surface's later state.
        struct SubmittedDraw: Sendable {
            let drawRevision: UInt64
            let navigation: CanvasNavigation
            let viewSpaceRotationAngle: Double
            let drawableSize: (width: Int, height: Int)
            let viewportSize: CGSize
            let textureGeneration: UInt64
            /// The publication this draw tried to present, if any, and its display confirmation.
            let presentationRevision: UInt64?
            let displayRevision: UInt64?
            /// The attachment this draw was submitted under. See `attachmentGeneration`.
            let attachmentGeneration: UInt64
        }

        /// Completion of one submitted draw, delivered on the main actor. Internal so tests can
        /// report a command-buffer failure without a GPU.
        func finishSubmittedDraw(
            _ draw: SubmittedDraw, on surface: PreviewSurface?, succeeded: Bool,
            gpuCompletion: TimeInterval
        ) {
            if let surface {
                if succeeded, let displayRevision = draw.displayRevision {
                    surface.markPresentationSucceeded(displayRevision: displayRevision)
                } else if let displayRevision = draw.displayRevision,
                    !surface.isAwaitingPresentationTexture(surfaceRevision: draw.drawRevision)
                {
                    // A failed Core Image command buffer must not poison the drawable's last valid
                    // frame. Reject only the candidate this draw attempted; a newer publication may
                    // already be waiting behind it. A texture materialization still in flight gets
                    // to draw before that rollback.
                    surface.rejectPresentation(displayRevision: displayRevision)
                }
                if let revision = draw.presentationRevision {
                    if !succeeded { surface.markPresentationFailed(revision: revision) }
                    surface.markGPUCompletion(revision: revision, time: gpuCompletion)
                }
            }
            guard isCurrentAttachment(surface, generation: draw.attachmentGeneration) else {
                finishReplacedDraw()
                return
            }
            drawingFinished(draw, succeeded: succeeded)
        }

        /// A draw submitted under an attachment this coordinator no longer shows. Its completion
        /// describes that surface, not the current one, so it only frees the in-flight slot. A draw
        /// that was deferred behind it is still owed to the current surface.
        private func finishReplacedDraw() {
            isDrawing = false
            skippedDrawNeedsRetry = false
            forgetLastDrawnFrame()
            let displayChanged = needsDisplayAfterInFlightDraw
            needsDisplayAfterInFlightDraw = false
            if displayChanged, !isStopped {
                view?.setNeedsDisplay(view?.bounds ?? .zero)
            }
        }

        private func drawingFinished(_ draw: SubmittedDraw, succeeded: Bool) {
            let retry = skippedDrawNeedsRetry
            skippedDrawNeedsRetry = false
            isDrawing = false
            let displayChanged = needsDisplayAfterInFlightDraw
            needsDisplayAfterInFlightDraw = false
            // Do not record a draw as complete until its command buffer completed successfully.
            // The surface may also have advanced while the buffer evaluated; in that case this
            // completion only frees the pacer and the newest revision is redrawn below.
            let surfaceAdvanced = surface?.revision != draw.drawRevision
            if retry || displayChanged || surfaceAdvanced || !succeeded {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
                lastDrawableSize = nil
            } else if let surface, surface.revision == draw.drawRevision, surface.image != nil {
                lastDrawnRevision = draw.drawRevision
                lastDrawnNavigation = draw.navigation
                lastDrawnViewSpaceRotationAngle = draw.viewSpaceRotationAngle
                lastDrawnTextureGeneration = draw.textureGeneration
                lastDrawableSize = draw.drawableSize
                lastDrawnViewportSize = draw.viewportSize
            } else {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
                lastDrawableSize = nil
            }
            // The surface may have advanced while this buffer evaluated. One redraw now consumes
            // that latest revision rather than replaying every superseded pointer update. A
            // skipped drawable uses the paced scheduler; ordinary presentation completion can
            // request the newest publication immediately.
            if retry {
                scheduleSkippedDrawRetry()
            } else if displayChanged || surfaceAdvanced {
                view?.setNeedsDisplay(view?.bounds ?? .zero)
            } else if !succeeded {
                // A failed buffer with no candidate to roll back leaves nothing new to show. An
                // immediate redraw would resubmit the same failing work, so it takes the bounded
                // retry path that skipped and unavailable draws use.
                handleSkippedDrawable(revision: draw.drawRevision)
            }
        }

        /// A draw attempt found no drawable or command buffer. Nothing was submitted, so the
        /// surface's pending publication is still the newest eligible frame. Without a retry,
        /// nothing wakes this paused view and the frame waits for the next input; with one, it
        /// presents as soon as the drawable pool returns. The retry shares the skipped-drawable bound.
        private func drawUnavailable(surface: PreviewSurface) {
            guard surface.image != nil else { return }
            surface.markDrawUnavailable()
            handleSkippedDrawable(
                revision: surface.pendingPresentationRevision() ?? surface.revision)
        }

        /// A presented callback for a drawable that was submitted for `revision` under `generation`.
        /// The submitting surface always hears it, because its confirmation records are its own and
        /// match by revision. The retry budget and redraw request belong to the attachment shown now,
        /// so a callback from a replaced, detached, or stopped attachment settles its surface and
        /// nothing else. Internal so tests can deliver a late callback without a live drawable.
        func drawableReportedPresentation(
            revision: UInt64, time: TimeInterval, on submitting: PreviewSurface?, generation: UInt64
        ) {
            // A skipped drawable from an older submitted revision says nothing about whether the
            // current publication reached a drawable. Do not let it replace that newer candidate
            // or spend its bounded retry budget.
            if time <= 0, let newestPending = submitting?.pendingPresentationRevision(),
                newestPending > revision
            {
                submitting?.ignorePresentationConfirmation()
                return
            }
            let skipped = submitting?.markDrawablePresented(revision: revision, time: time) == true
            guard isCurrentAttachment(submitting, generation: generation) else {
                fencedPresentationCallbacks &+= 1
                return
            }
            if skipped {
                handleSkippedDrawable(revision: revision)
            } else {
                drawableDidPresent(surface: submitting)
            }
        }

        /// True while `surface` is the surface this coordinator shows and `generation` is the
        /// attachment that is still live. A stopped view has no current attachment.
        private func isCurrentAttachment(_ surface: PreviewSurface?, generation: UInt64) -> Bool {
            !isStopped && generation == attachmentGeneration && surface != nil
                && surface === self.surface
        }

        /// A drawable reached the screen, so the pool is delivering again. A publication that has not
        /// yet reached a drawable gets a fresh retry budget and is drawn now. This is the resume path
        /// once a starved frame has spent its bounded retries.
        func drawableDidPresent(surface: PreviewSurface?) {
            guard let surface, surface === self.surface,
                surface.pendingPresentationRevision() != nil
            else { return }
            consecutiveSkippedDraws = 0
            skippedDrawRetriesSuppressed = false
            skippedPresentationRevision = nil
            view?.setNeedsDisplay(view?.bounds ?? .zero)
        }

        private func forgetLastDrawnFrame() {
            lastDrawnRevision = nil
            lastDrawnNavigation = nil
            lastDrawnViewSpaceRotationAngle = nil
            lastDrawnTextureGeneration = nil
            lastDrawableSize = nil
        }

        // Internal (not private) so PreviewSurfaceTests can drive the bounded-retry
        // contract directly without requiring a live drawable.
        func handleSkippedDrawable(revision: UInt64) {
            if skippedPresentationRevision != revision {
                skippedPresentationRevision = revision
                consecutiveSkippedDraws = 0
                skippedDrawRetriesSuppressed = false
            }
            consecutiveSkippedDraws += 1
            guard consecutiveSkippedDraws < Self.maximumConsecutiveSkippedDraws,
                !skippedDrawRetriesSuppressed
            else {
                skippedDrawRetriesSuppressed = true
                skippedDrawNeedsRetry = false
                retryTask?.cancel()
                retryTask = nil
                retryScheduled = false
                return
            }

            if isDrawing {
                // The presented handler and command-buffer completion can arrive in either order.
                // Let drawingFinished preserve the retry when completion is still pending.
                skippedDrawNeedsRetry = true
            } else {
                // Completion already recorded this revision as drawn; invalidate that marker so
                // the paused view does not reject the fresh-draw request as redundant.
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawableSize = nil
                scheduleSkippedDrawRetry()
            }
        }

        private func scheduleSkippedDrawRetry() {
            guard !retryScheduled, !skippedDrawRetriesSuppressed, !isStopped else { return }
            retryScheduled = true
            retryTask = Task { @MainActor [weak self] in
                // Yield once so multiple presented handlers/completion callbacks in the same
                // turn coalesce into this single invalidation.
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                self.retryScheduled = false
                self.retryTask = nil
                self.view?.setNeedsDisplay(self.view?.bounds ?? .zero)
            }
        }

        private func resetSkippedDrawBackoff() {
            retryTask?.cancel()
            retryTask = nil
            retryScheduled = false
            skippedDrawNeedsRetry = false
            skippedPresentationRevision = nil
            consecutiveSkippedDraws = 0
            skippedDrawRetriesSuppressed = false
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            lastDrawableSize = nil
            let backingSize = CGSize(
                width: size.width.rounded(.down), height: size.height.rounded(.down))
            if let updatedNavigation = onCanvasGeometryChange?(
                Self.viewportBackingSize(in: view, drawableSize: backingSize)
            ) {
                navigation = updatedNavigation
            }
            onDrawableSizeChange?(backingSize)
            view.setNeedsDisplay(view.bounds)
        }

        private static func viewportBackingSize(in view: MTKView, drawableSize: CGSize) -> CGSize {
            CanvasViewportGeometry(
                surfaceSize: view.bounds.size,
                viewportSize: (view as? PreviewMTKView)?.viewportSize
            ).backingSize(drawableSize: drawableSize)
        }

        private static func setViewport(_ size: CGSize, encoder: MTLRenderCommandEncoder) {
            encoder.setViewport(MTLViewport(
                originX: 0, originY: 0, width: size.width, height: size.height,
                znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(
                x: 0, y: 0, width: max(1, Int(size.width.rounded(.up))),
                height: max(1, Int(size.height.rounded(.up)))))
        }

        /// Encode and commit one retained presentation texture into an offscreen target using the
        /// same pipeline as the drawable path. This is an acceptance-test seam for geometry and
        /// repaint behavior on hosts without a logged-in display; it never evaluates Core Image.
        /// The caller owns synchronization: it receives the committed command buffer and decides
        /// whether to wait for it.
        func commitRetainedTextureRender(
            surface: PreviewSurface, navigation: CanvasNavigation, destinationSize: CGSize,
            viewSpaceRotationAngle: Double = 0,
            appearance: NSAppearance? = nil,
            viewportSize: CGSize? = nil
        ) -> (texture: MTLTexture, commandBuffer: MTLCommandBuffer)? {
            guard destinationSize.width > 0, destinationSize.height > 0,
                destinationSize.width.isFinite, destinationSize.height.isFinite,
                let stack = surface.presentationStack(for: navigation),
                pipeline != nil, samplerState != nil
            else { return nil }
            let metalFrames = Self.metalFrames(in: stack)
            guard !metalFrames.isEmpty else { return nil }

            let width = Int(destinationSize.width.rounded())
            let height = Int(destinationSize.height.rounded())
            guard width > 0, height > 0 else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .renderTarget]
            descriptor.storageMode = .shared
            let viewport = CanvasViewportGeometry(
                surfaceSize: CGSize(width: width, height: height), viewportSize: viewportSize
            ).viewportSize
            let destination = CGRect(origin: .zero, size: viewport)
            guard let target = device.makeTexture(descriptor: descriptor),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else { return nil }

            let mipmapTargets = prepareMipmaps(
                for: metalFrames, destination: destination,
                rotation: viewSpaceRotationAngle, commandBuffer: commandBuffer)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].clearColor = Self.canvasBackgroundClearColor(for: appearance)
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                return nil
            }
            Self.setViewport(viewport, encoder: encoder)
            encode(
                metalFrames, destination: destination, rotation: viewSpaceRotationAngle,
                encoder: encoder, readback: true)
            encoder.endEncoding()
            commandBuffer.commit()
            mipmappedTextures.append(contentsOf: mipmapTargets)
            return (target, commandBuffer)
        }

        func appearanceDidChange(_ _: NSAppearance) {
            displayConfigurationChanged()
        }
    }
}

/// A paused MTKView still needs a display request after it first enters a window. This subclass
/// covers the case where SwiftUI's update arrived before the view had a drawable.
// Internal so the AppKit mouse-down seam can be exercised with a real NSEvent in tests.
final class PreviewMTKView: MTKView {
    var viewportSize: CGSize?
    var effectiveViewportSize: CGSize {
        CanvasViewportGeometry(surfaceSize: bounds.size, viewportSize: viewportSize).viewportSize
    }
    var onScrollZoom: ((CGFloat, CGPoint, CGSize) -> Void)?
    var onDoubleClick: ((CGPoint, CGSize) -> Void)?
    var onCanvasInteractionBegan: (() -> Void)?
    var onCanvasInteractionEnded: (() -> Void)?
    var onPan: ((CGSize, CGSize) -> Void)?
    var onMagnify: ((CGFloat, CGPoint, CGSize) -> Void)?
    var isWhiteBalanceSampling = false {
        didSet { updateTrackingAreas() }
    }
    /// The final argument is true for the click that commits the sample.
    var onWhiteBalanceSamplePoint: ((CGPoint, CGSize, Bool) -> Void)?
    private var pointerTrackingArea: NSTrackingArea?
    var onEffectiveAppearanceChange: ((NSAppearance) -> Void)?
    var ignoresHits = false

    /// Matches the SwiftUI `DragGesture(minimumDistance: 2)` slop so a double-click does not pan.
    private static let panSlop: CGFloat = 2
    private var dragStartPoint: CGPoint?
    private var lastDragPoint: CGPoint?
    private var isPanning = false
    private var isMagnifying = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !ignoresHits else { return nil }
        var local = convert(point, from: superview)
        if !isFlipped { local.y = bounds.height - local.y }
        guard CGRect(origin: .zero, size: effectiveViewportSize).contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if isWhiteBalanceSampling {
            onWhiteBalanceSamplePoint?(canvasPoint(for: event), effectiveViewportSize, true)
            return
        }
        if event.clickCount == 2 {
            cancelPanWithoutEndingInteraction()
            onDoubleClick?(canvasPoint(for: event), effectiveViewportSize)
            return
        }
        let point = canvasPoint(for: event)
        dragStartPoint = point
        lastDragPoint = point
        isPanning = false
    }

    override func mouseDragged(with event: NSEvent) {
        if isWhiteBalanceSampling {
            onWhiteBalanceSamplePoint?(canvasPoint(for: event), effectiveViewportSize, false)
            return
        }
        let point = canvasPoint(for: event)
        guard let start = dragStartPoint else { return }
        if !isPanning {
            let distance = hypot(point.x - start.x, point.y - start.y)
            guard distance >= Self.panSlop else { return }
            isPanning = true
            onCanvasInteractionBegan?()
            publishPan(from: start, to: point)
            lastDragPoint = point
            return
        }
        if let last = lastDragPoint {
            publishPan(from: last, to: point)
        }
        lastDragPoint = point
    }

    override func mouseUp(with event: NSEvent) {
        if isWhiteBalanceSampling { return }
        // The last mouseDragged sample is the pointer position. mouseUp can arrive in a
        // different coordinate space than mouseDragged (SwiftUI hosting vs AppKit y-up), and
        // applying that delta inverts the vertical pan — landing near the start plus the
        // opposite of the drag. Do not pan here.
        if isPanning {
            onCanvasInteractionEnded?()
        }
        dragStartPoint = nil
        lastDragPoint = nil
        isPanning = false
    }

    override func magnify(with event: NSEvent) {
        let factor = 1 + event.magnification
        if event.phase == .began || (!isMagnifying && event.phase != .ended && event.phase != .cancelled)
        {
            isMagnifying = true
            onCanvasInteractionBegan?()
        }
        if factor.isFinite, factor > 0, event.phase != .ended, event.phase != .cancelled {
            onMagnify?(factor, canvasPoint(for: event), effectiveViewportSize)
        }
        if event.phase == .ended || event.phase == .cancelled {
            guard isMagnifying else { return }
            isMagnifying = false
            onCanvasInteractionEnded?()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        if delta.isFinite, abs(delta) > 0.001 {
            onScrollZoom?(pow(1.01, delta), canvasPoint(for: event), effectiveViewportSize)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTrackingAreas()
        onEffectiveAppearanceChange?(effectiveAppearance)
        setNeedsDisplay(bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEffectiveAppearanceChange?(effectiveAppearance)
        setNeedsDisplay(bounds)
    }

    override func layout() {
        super.layout()
        updateTrackingAreas()
        setNeedsDisplay(bounds)
    }

    override func updateTrackingAreas() {
        if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
        pointerTrackingArea = nil
        super.updateTrackingAreas()
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = canvasPoint(for: event)
        if isWhiteBalanceSampling { onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false) }
    }

    override func mouseExited(with event: NSEvent) {
        let point = canvasPoint(for: event)
        if isWhiteBalanceSampling { onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false) }
    }

    private func canvasPoint(for event: NSEvent) -> CGPoint {
        var point = convert(event.locationInWindow, from: nil)
        if !isFlipped {
            point.y = bounds.height - point.y
        }
        return point
    }

    private func publishPan(from last: CGPoint, to point: CGPoint) {
        let viewport = effectiveViewportSize
        guard viewport.width > 0, viewport.height > 0 else { return }
        onPan?(
            CGSize(width: point.x - last.x, height: point.y - last.y),
            viewport
        )
    }

    private func cancelPanWithoutEndingInteraction() {
        dragStartPoint = nil
        lastDragPoint = nil
        if isPanning {
            isPanning = false
            onCanvasInteractionEnded?()
        }
    }
}
