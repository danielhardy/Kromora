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
    static func presentationExtentMatchingPixelAxes(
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

    func mappedImageForPresentation(_ image: CIImage) -> CIImage {
        Self.mappedImageForPresentation(
            image, presentationImageExtent: presentationImageExtent,
            coversPresentationExtent: coversPresentationExtent,
            layoutImageExtent: layoutImageExtent
        )
    }

    static func mappedImageForPresentation(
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
    static func imageMapped(_ image: CIImage, onto target: CGRect) -> CIImage {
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

    func markPresentationSubmitted(revision: UInt64) {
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

    func setEffectiveDimensions(revision: UInt64, width: Int, height: Int) {
        telemetryByRevision[revision]?.telemetry.setEffectiveDimensions(
            revision, width: width, height: height)
    }

    func markPresentationEncoded(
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
    func isAwaitingPresentationTexture(surfaceRevision: UInt64) -> Bool {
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

    func markGPUCompletion(revision: UInt64, time: TimeInterval) {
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

    func markPresentationFailed(revision: UInt64) {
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

    /// Whether the canvas may be shown. A departing photo stays visible only while its replacement
    /// is loading; once loading ends without a new frame, the old pixels must not be presented.
    func showsCanvas(isLoading: Bool) -> Bool {
        image != nil || (holdsDepartingFrame && isLoading)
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

    struct PresentationFrame {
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

    struct PresentationStack {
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
    func presentationStack(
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
