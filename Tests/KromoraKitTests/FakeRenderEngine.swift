import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import KromoraKit

extension RAWCapabilities {

    /// Every gate open, and **every seed a different value that is not the field default**.
    ///
    /// `.everyGateOpen` cannot serve as the stub for seed tests: it leaves all twelve seeds at
    /// 0/false, which is exactly what a getter falling back to a hardcoded constant returns, so
    /// "the seed was read" and "a constant was guessed" are literally the same number. Every value
    /// here is distinct from every other, so a getter wired to the *wrong* seed field also fails
    /// rather than coincidentally matching its neighbour.
    ///
    /// `lensCorrectionEnabled` is deliberately `false` while every other flag is on: the getter it
    /// replaced returned a hardcoded `true`, so `false` is the only value that can catch a
    /// regression to it. Likewise the numbers below avoid 0 and 1.
    static let distinctivelySeeded = RAWCapabilities(
        isSharpnessSupported: true,
        isContrastSupported: true,
        isDetailSupported: true,
        isMoireReductionSupported: true,
        isLocalToneMapSupported: true,
        isLuminanceNoiseReductionSupported: true,
        isColorNoiseReductionSupported: true,
        isLensCorrectionSupported: true,
        isHighlightRecoverySupported: true,
        asShotTemperature: 5842.2,
        asShotTint: 14.04,
        baselineExposure: 0.37,
        shadowBias: -0.21,
        sharpnessAmount: 0.11,
        contrastAmount: 0.22,
        detailAmount: 1.33,
        moireReductionAmount: 0.44,
        localToneMapAmount: 0.55,
        luminanceNoiseReductionAmount: 0.66,
        colorNoiseReductionAmount: 0.77,
        lensCorrectionEnabled: false
    )
}

/// A `RenderEngining` that never touches the GPU.
///
/// This is the deliverable of Step 4 that is easy to overlook: once the view model renders through
/// the protocol (Step 5), its tests should be able to assert *what was asked for* — which document,
/// which scale, how many times — without a Metal device and without comparing pixels. That is only
/// possible if the protocol is genuinely conformable by something trivial, which is what this proves.
///
/// An `actor` for the same reason the real one is: the protocol is `Sendable`, and recording calls is
/// mutable state.
actor FakeRenderEngine: RenderEngining {
    nonisolated let materializesPresentationTextures = false

    /// Lifecycle signals emitted at the same actor-isolated points as the recorded calls. Tests
    /// consume these through `FakeRenderEventReader` instead of polling the arrays with sleeps.
    enum Event: Sendable, Equatable {
        case sourcePreparationStarted(ImageSource)
        case sourcePreparationCompleted(ImageSource, ImageSourcePreparation?)
        case textureRequested(Request)
        case previewRequested(Request)
        case previewCompleted(Request)
        case thumbnailRequested(Request)
        case thumbnailCompleted(Request)
        case histogramRequested(Request)
        case histogramCompleted(Request, HistogramData?)
        case encodeRequested(Request)
        case encodeCompleted(Request)
    }

    /// Every request sent through the UI-independent renderer API, in order.
    private(set) var renderRequests: [RenderRequest] = []
    /// Browsing thumbnails have a separate recording seam so support renders do not look like
    /// additional visible canvas frames in lifecycle tests.
    private(set) var thumbnailRequests: [RenderRequest] = []

    /// Every `makeCGImage` call, in order.
    private(set) var previewRequests: [Request] = []
    /// Every `makeCIImage` call, in order. Prefetch uses this seam to warm the renderer without
    /// entering the PNG-producing `render(.raster)` path.
    private(set) var textureRequests: [Request] = []
    /// Preview requests that ask the renderer to resolve semantic masks. This is an admission
    /// counter, not a Vision invocation counter; cache/provider reuse is covered by resolver tests.
    private(set) var semanticMaskRequests: [Request] = []
    /// Every `encode` call, in order.
    private(set) var encodeRequests: [Request] = []
    /// Every `histogram` call, in order.
    private(set) var histogramRequests: [Request] = []
    /// The latest completed preview request, used by the presented-image tally seam. The fake does
    /// not inspect CIImage pixels; it preserves the existing request/event assertions while
    /// modeling the production lifecycle where the image itself is already complete.
    private var lastPreviewRecord: Request?
    /// Whether histogram calls should pause before returning. This makes cancellation and
    /// revision guards observable instead of letting a synchronous fake hide a late-result race.
    private var histogramIsGated = false
    private var parkedHistograms: [CheckedContinuation<Void, Never>] = []
    private var shouldFailHistogram = false
    private var histogramMarkersByURL: [URL: Int] = [:]
    private var previewIsGated = false
    /// Whether a parked preview observes cancellation. See `gatePreviews(honoringCancellation:)`.
    private var previewParksHonorCancellation = true
    private var textureIsGated = false
    private var parkedTextures: [CheckedContinuation<Void, Never>] = []
    private var parkedPreviews: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancelledPreviewParks: Set<UUID> = []
    private var thumbnailIsGated = false
    private var parkedThumbnails: [CheckedContinuation<Void, Never>] = []
    private var eventContinuation: AsyncStream<Event>.Continuation?

    struct Request: Sendable, Equatable {
        let document: EditDocument
        let lutID: LUTID?
        let scale: RenderScale
        let maskResolution: MaskResolutionPolicy
        let space: WorkingSpace
        let format: ExportFormat?
        let sourceROI: CGRect?
        let presentationImageExtent: CGRect?
        let presentationNavigation: CanvasNavigation
        let requestRevision: UInt64
        let assetID: PhotoAssetID?
        /// The `ImageSource` the call named. Recorded so a test can tell *which* image was asked
        /// for — a batch export issues one request per file and they differ only here.
        var source: ImageSource?

        init(
            document: EditDocument,
            lutID: LUTID?,
            scale: RenderScale,
            space: WorkingSpace,
            format: ExportFormat?,
            source: ImageSource?,
            maskResolution: MaskResolutionPolicy,
            sourceROI: CGRect? = nil,
            presentationImageExtent: CGRect? = nil,
            presentationNavigation: CanvasNavigation = CanvasNavigation(),
            requestRevision: UInt64 = 0,
            assetID: PhotoAssetID? = nil
        ) {
            self.document = document
            self.lutID = lutID
            self.scale = scale
            self.maskResolution = maskResolution
            self.space = space
            self.format = format
            self.sourceROI = sourceROI
            self.presentationImageExtent = presentationImageExtent
            self.presentationNavigation = presentationNavigation
            self.requestRevision = requestRevision
            self.assetID = assetID
            self.source = source
        }

        init(request: RenderRequest) {
            document = request.document
            lutID = request.lut?.lutID
            scale = request.renderScale
            maskResolution = request.maskResolution
            space = request.space
            switch request.output {
            case .raster:
                format = nil
            case .encoded(let format, _):
                self.format = format
            }
            source = request.source
            sourceROI = request.sourceROI
            presentationImageExtent = request.presentationImageExtent
            presentationNavigation = request.presentationNavigation
            requestRevision = request.requestRevision
            assetID = request.assetID
        }
    }

    /// Swap in a failure to exercise the caller's error path.
    var shouldFailEncode = false

    func failEncoding(_ fails: Bool) { shouldFailEncode = fails }
    private var encodedDataByFormat: [ExportFormat: Data] = [:]
    /// Test-only paths that create a staging file before failing or being cancelled.
    private var failAfterWritingPartialStagingFile = false
    private var waitForCancellationAfterWritingPartialStagingFile = false
    private var parkedPartialStagedEncodes: [CheckedContinuation<Void, Never>] = []
    private(set) var didWritePartialStagingFile = false
    /// Formats whose encode throws while others succeed, to exercise format fallback.
    var failingEncodeFormats: Set<ExportFormat> = []
    /// Optional gates used by export lifecycle tests. The real engine owns one serial export lane;
    /// these counters make that bound observable without allocating full-resolution images.
    private var encodeGateAfterFirst = false
    private var encodeGateNext = false
    private var parkedEncodes: [CheckedContinuation<Void, Never>] = []
    private(set) var activeEncodes = 0
    private(set) var maxConcurrentEncodes = 0
    var previewResult: CGImage?
    /// Per-photo raster results (keyed by file URL) so a test can tell which photo a pane shows.
    private var previewResultsByURL: [URL: CGImage] = [:]
    func setPreviewResult(_ image: CGImage, for url: URL) { previewResultsByURL[url] = image }
    var shouldFailPreview = false

    init(previewResult: CGImage? = FakeRenderEngine.solidImage()) {
        self.previewResult = previewResult
    }

    /// Create the stream before starting the operation under test. The stream is deliberately
    /// single-consumer: a reader preserves event order while allowing unrelated milestones to be
    /// skipped without accidentally re-reading or losing events between awaits.
    func eventStream() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        eventContinuation = continuation
        return stream
    }

    private func emit(_ event: Event) {
        eventContinuation?.yield(event)
    }

    func render(_ request: RenderRequest) async throws -> RenderResult {
        try Task.checkCancellation()
        renderRequests.append(request)
        let record = Request(request: request)
        switch request.output {
        case .raster:
            previewRequests.append(record)
            lastPreviewRecord = record
            if request.quality == .preview,
               request.maskResolution == .resolved,
               request.document.hasSemanticMasks {
                semanticMaskRequests.append(record)
            }
            emit(.previewRequested(record))
            if previewIsGated, !previewParksHonorCancellation {
                // A render stuck in a non-cancellable wait (a GPU commit, a Vision call). It returns
                // only when the test releases it, whatever the caller has since cancelled.
                await withCheckedContinuation { parkedPreviews.append((UUID(), $0)) }
            } else if previewIsGated {
                // By default a parked render observes cancellation, so the scheduler's draining
                // slot is returned as soon as the caller cancels.
                let parkID = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        // Cancellation can win the race to the actor before the park registers.
                        if cancelledPreviewParks.remove(parkID) != nil {
                            continuation.resume()
                        } else {
                            parkedPreviews.append((parkID, continuation))
                        }
                    }
                } onCancel: {
                    Task { await self.unparkPreview(parkID) }
                }
            }
            if shouldFailPreview { throw ImageError.processingFailed }
            var perSource: CGImage?
            if case .url(let url) = request.source.backing { perSource = previewResultsByURL[url] }
            guard let image = perSource ?? previewResult ?? Self.solidImage(),
                  let data = Self.pngData(for: image)
            else { throw ImageError.processingFailed }
            try Task.checkCancellation()
            emit(.previewCompleted(record))
            return RenderResult(
                data: data, extent: CGSize(width: image.width, height: image.height),
                colorSpace: request.space, quality: request.quality, output: request.output
            )

        case .encoded(let format, _):
            encodeRequests.append(record)
            emit(.encodeRequested(record))
            activeEncodes += 1
            maxConcurrentEncodes = max(maxConcurrentEncodes, activeEncodes)
            defer { activeEncodes -= 1 }
            if encodeGateNext {
                encodeGateNext = false
                await withCheckedContinuation { parkedEncodes.append($0) }
            }
            if encodeGateAfterFirst, encodeRequests.count >= 2 {
                await withCheckedContinuation { parkedEncodes.append($0) }
            }
            try Task.checkCancellation()
            if shouldFailEncode || failingEncodeFormats.contains(format) { throw ImageError.exportFailed }
            emit(.encodeCompleted(record))
            return RenderResult(
                data: encodedDataByFormat[format] ?? Data("fake-\(format.rawValue)".utf8), extent: .zero,
                colorSpace: request.space, quality: request.quality, output: request.output
            )
        }
    }

    func encode(_ request: RenderRequest, to stagingURL: URL) async throws {
        if failAfterWritingPartialStagingFile || waitForCancellationAfterWritingPartialStagingFile {
            _ = try await render(request)
            try Data("incomplete-export".utf8).write(to: stagingURL)
            didWritePartialStagingFile = true
            if waitForCancellationAfterWritingPartialStagingFile {
                await withCheckedContinuation { parkedPartialStagedEncodes.append($0) }
                return
            }
            throw ImageError.exportFailed
        }

        let data = try await render(request).data
        try data.write(to: stagingURL, options: .atomic)
    }

    func makeCIImage(_ request: RenderRequest) async -> sending CIImage? {
        guard !Task.isCancelled else { return nil }
        let record = Request(request: request)
        textureRequests.append(record)
        emit(.textureRequested(record))
        if textureIsGated {
            await withCheckedContinuation { parkedTextures.append($0) }
        }
        // Keep visible-preview tests on the established CGImage seam. RenderEngine returns a
        // completed texture here; nil makes the protocol's compatibility fallback exercise the
        // existing fake raster result without conflating the two call types.
        return nil
    }

    func renderThumbnail(_ request: RenderRequest) async throws -> RenderResult {
        try Task.checkCancellation()
        thumbnailRequests.append(request)
        let record = Request(request: request)
        emit(.thumbnailRequested(record))
        if thumbnailIsGated {
            await withCheckedContinuation { parkedThumbnails.append($0) }
        }
        guard request.output == .raster,
              let image = previewResult ?? Self.solidImage(),
              let data = Self.pngData(for: image)
        else { throw ImageError.processingFailed }
        emit(.thumbnailCompleted(record))
        return RenderResult(
            data: data, extent: CGSize(width: image.width, height: image.height),
            colorSpace: request.space, quality: request.quality, output: request.output
        )
    }

    func histogram(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace,
        maxDimension: Int
    ) async -> HistogramData? {
        let record = Request(
            document: document, lutID: lut?.lutID, scale: scale, space: space, format: nil,
            source: source, maskResolution: .resolved
        )
        return await histogram(for: record)
    }

    func histogram(
        presentedImage: sending CIImage,
        space: WorkingSpace,
        maxDimension: Int
    ) async -> HistogramData? {
        guard let record = lastPreviewRecord else { return nil }
        return await histogram(for: record)
    }

    private func histogram(for record: Request) async -> HistogramData? {
        histogramRequests.append(record)
        emit(.histogramRequested(record))
        if histogramIsGated {
            await withCheckedContinuation { parkedHistograms.append($0) }
        }
        if shouldFailHistogram {
            emit(.histogramCompleted(record, nil))
            return nil
        }
        // A recognisable tally rather than `nil`: a caller that drops the result would otherwise be
        // indistinguishable from one that publishes it.
        var bins = [Int](repeating: 0, count: 256)
        let adjustmentExposure = record.document.adjustments.reduce(0.0) { partial, node in
            guard case .exposure(let ev) = node else { return partial }
            return partial + ev
        }
        let sourceMarker: Int
        if case .url(let url)? = record.source?.backing {
            sourceMarker = histogramMarkersByURL[url] ?? 0
        } else {
            sourceMarker = 0
        }
        let marker = max(
            0,
            min(
                255,
                Int(((record.document.rawDevelop.exposure ?? 0) + adjustmentExposure + 10) * 10)
                    + sourceMarker
            )
        )
        bins[marker] = 1
        let result = HistogramData(red: bins, green: bins, blue: bins, luma: bins)
        emit(.histogramCompleted(record, result))
        return result
    }

    /// Hold histogram responses until the test has arranged a newer display revision.
    func gateHistogram() { histogramIsGated = true }

    func setShouldFailHistogram(_ value: Bool) { shouldFailHistogram = value }

    func setHistogramMarker(_ marker: Int, for url: URL) {
        histogramMarkersByURL[url] = marker
    }

    /// Release only the oldest parked response while leaving the gate closed. This is useful for
    /// proving that an obsolete response cannot publish over a newer request that is still running.
    func releaseNextHistogram() {
        guard !parkedHistograms.isEmpty else { return }
        parkedHistograms.removeFirst().resume()
    }

    /// Release every response currently parked in the fake. New calls proceed immediately after
    /// this point, so a test can release stale and current work together and inspect publication.
    func releaseHistograms() {
        histogramIsGated = false
        let parked = parkedHistograms
        parkedHistograms.removeAll()
        parked.forEach { $0.resume() }
    }

    /// Hold raster preview requests so comparison tests can release an obsolete baseline after a
    /// source switch and prove its generation guard rejects the late result.
    ///
    /// `honoringCancellation: false` models a render that cannot be interrupted: cancelling its
    /// caller does not release it, so only `releasePreviews()` returns it.
    func gatePreviews(honoringCancellation: Bool = true) {
        previewIsGated = true
        previewParksHonorCancellation = honoringCancellation
    }

    /// Hold `makeCIImage` (adjacent prefetch) so a test can prove it does not block a visible
    /// preview or that a late completion is fenced.
    func gateTextures() { textureIsGated = true }

    func releaseTextures() {
        textureIsGated = false
        let parked = parkedTextures
        parkedTextures.removeAll()
        parked.forEach { $0.resume() }
    }

    func failPreviews() { shouldFailPreview = true }

    func releaseNextPreview() {
        guard !parkedPreviews.isEmpty else { return }
        parkedPreviews.removeFirst().continuation.resume()
    }

    func releasePreviews() {
        previewIsGated = false
        let parked = parkedPreviews
        parkedPreviews.removeAll()
        parked.forEach { $0.continuation.resume() }
    }

    private func unparkPreview(_ id: UUID) {
        guard let index = parkedPreviews.firstIndex(where: { $0.id == id }) else {
            cancelledPreviewParks.insert(id)
            return
        }
        parkedPreviews.remove(at: index).continuation.resume()
    }

    /// Hold edited-thumbnail responses so a test can advance the document or source before the
    /// renderer returns. The fake deliberately resumes cancelled calls too; the caller's
    /// asset/revision fence, rather than cooperative cancellation alone, must reject them.
    func gateThumbnails() { thumbnailIsGated = true }

    func releaseThumbnails() {
        thumbnailIsGated = false
        let parked = parkedThumbnails
        parkedThumbnails.removeAll()
        parked.forEach { $0.resume() }
    }

    /// How many times the app asked for the cube-filter cache to be dropped.
    ///
    /// A count rather than a flag: the interesting failures are "never" and "on every render", and a
    /// Bool cannot tell those apart from "once, when the library was rescanned".
    private(set) var invalidateCount = 0

    func invalidateLUTCache() { invalidateCount += 1 }

    /// Targeted invalidations, one entry per request. Kept apart from `invalidateCount` so a test
    /// can tell "the app flushed everything" from "the app released only the Looks that changed".
    private(set) var invalidatedLUTIDs: [Set<LUTID>] = []

    func invalidateLUTCache(ids: Set<LUTID>) { invalidatedLUTIDs.append(ids) }

    /// How many times the app asked for capabilities. The probe costs ~25 ms, so "once per image
    /// open" is a requirement, not a detail — a count is the only way to see it.
    private(set) var capabilityProbeCount = 0

    /// A controllable preparation seam for navigation tests. It stands in for a decoder operation
    /// that cannot be interrupted after it has entered the framework.
    private(set) var sourcePreparationCount = 0
    private var sourcePreparationIsGated = false
    private var parkedSourcePreparations: [UUID: CheckedContinuation<Void, Never>] = [:]

    func gateSourcePreparation() {
        sourcePreparationIsGated = true
    }

    func releaseSourcePreparation() {
        sourcePreparationIsGated = false
        let parked = parkedSourcePreparations.values
        parkedSourcePreparations.removeAll()
        parked.forEach { $0.resume() }
    }

    func prepareSource(_ source: ImageSource) async -> ImageSourcePreparation? {
        sourcePreparationCount += 1
        emit(.sourcePreparationStarted(source))
        if sourcePreparationIsGated {
            let gateID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    parkedSourcePreparations[gateID] = continuation
                    if Task.isCancelled {
                        parkedSourcePreparations.removeValue(forKey: gateID)?.resume()
                    }
                }
            } onCancel: {
                Task { await self.cancelParkedSourcePreparation(gateID) }
            }
        }
        let preparation: ImageSourcePreparation?
        if source.kind == .raw {
            // The fake has no decoder, but it still needs to model the value-state transition that
            // production performs with CIRAWFilter.nativeSize.
            let extent = source.nativeExtent == .zero
                ? CGSize(width: 4_000, height: 3_000) : source.nativeExtent
            preparation = ImageSourcePreparation(source: ImageSource(
                backing: source.backing, kind: .raw, isDNG: source.isDNG, nativeExtent: extent,
                portableIdentity: source.cacheIdentity.with(
                    geometry: PhotoPixelDimensions(width: Int(extent.width), height: Int(extent.height))
                )
            ))
        } else {
            let extent: CGSize?
            switch source.backing {
            case .url(let url): extent = try? ImageDecoder.prepareStandard(from: url)
            case .data(let data): extent = try? ImageDecoder.prepareStandard(from: data, name: "fake")
            }
            guard let extent else {
                emit(.sourcePreparationCompleted(source, nil))
                return nil
            }
            preparation = ImageSourcePreparation(source: ImageSource(
                backing: source.backing, kind: source.kind, isDNG: source.isDNG,
                nativeExtent: extent,
                portableIdentity: source.cacheIdentity.with(
                    geometry: PhotoPixelDimensions(width: Int(extent.width), height: Int(extent.height))
                )
            ))
        }
        emit(.sourcePreparationCompleted(source, preparation))
        return preparation
    }

    private func cancelParkedSourcePreparation(_ gateID: UUID) {
        parkedSourcePreparations.removeValue(forKey: gateID)?.resume()
    }

    /// What the fake reports. `nil` models a standard image.
    ///
    /// Distinctively seeded rather than `.everyGateOpen`: that value leaves every seed at its
    /// field default, so a getter reading a seed and a getter returning a hardcoded constant produce
    /// the same number and no test can tell them apart. See `RAWCapabilities.distinctivelySeeded`.
    var stubbedCapabilities: RAWCapabilities? = .distinctivelySeeded

    /// Whether an incoming probe should park until `releaseProbe()` is called.
    ///
    /// **The in-flight state is a real state, and a state you cannot hold still is a state you
    /// cannot assert.** `AppViewModel.developPanelState` is `.probing` between "the image opened"
    /// and "the probe answered" — 25–170 ms in the app, and effectively zero against this fake, so a
    /// test racing it would be a flake either way it landed. Gating the probe makes that window last
    /// as long as the test needs.
    private var probeIsGated = false
    private var parkedProbes: [CheckedContinuation<Void, Never>] = []

    func gateProbe() { probeIsGated = true }

    /// Let a parked probe finish, and stop parking new ones.
    ///
    /// Ordering note for callers: wait until `capabilityProbeCount` has moved before releasing. The
    /// count is incremented and the continuation stored in the same actor-synchronous run as the
    /// suspension, so an *external* read of the count can only be serviced after the continuation
    /// has been stored. Keeping all parked probes lets lifecycle tests hold both an old probe and a
    /// replacement probe at the same time.
    func releaseProbe() {
        probeIsGated = false
        let parked = parkedProbes
        parkedProbes.removeAll()
        parked.forEach { $0.resume() }
    }

    func rawCapabilities(for source: ImageSource) async -> RAWCapabilities? {
        capabilityProbeCount += 1
        if probeIsGated {
            await withCheckedContinuation { parkedProbes.append($0) }
        }
        return stubbedCapabilities
    }

    func setStubbedCapabilities(_ value: RAWCapabilities?) { stubbedCapabilities = value }

    // MARK: - CurrentEditSampling (KRMA-343)

    /// Stubbed analysis-scale pixels returned by the sampling seam. `nil` models an
    /// unsupported renderer, in which case measurement must report unavailable, not guess.
    var sampledStub: RenderedPixelSamples?
    /// Every `renderedSamples` call, in order, so tests can assert *which* document was measured.
    private(set) var sampleRequests: [Request] = []
    /// Stubbed native patch rasters, aligned with the requested specs. `nil` models unsupported.
    var nativeStub: [NativePatchPixels]?
    private(set) var nativeRequests: [[NativePatchSpec]] = []

    func setShouldFailEncode(_ value: Bool) { shouldFailEncode = value }
    func setEncodedData(_ data: Data, for format: ExportFormat) { encodedDataByFormat[format] = data }
    func setFailAfterWritingPartialStagingFile(_ value: Bool) {
        failAfterWritingPartialStagingFile = value
    }
    func setWaitForCancellationAfterWritingPartialStagingFile(_ value: Bool) {
        waitForCancellationAfterWritingPartialStagingFile = value
        didWritePartialStagingFile = false
    }
    func releasePartialStagedEncode() {
        let parked = parkedPartialStagedEncodes
        parkedPartialStagedEncodes.removeAll()
        parked.forEach { $0.resume() }
    }
    func setFailingEncodeFormats(_ value: Set<ExportFormat>) { failingEncodeFormats = value }

    /// Let the first encode finish but hold the second until the test chooses to release it.
    func gateEncodeAfterFirst() { encodeGateAfterFirst = true }

    /// Hold the next encode, and only that one, until `releaseEncode()`. Later encodes run normally,
    /// so a request that wrongly starts fails its assertions instead of parking the test forever.
    func gateNextEncode() { encodeGateNext = true }

    func releaseEncode() {
        encodeGateAfterFirst = false
        encodeGateNext = false
        let parked = parkedEncodes
        parkedEncodes.removeAll()
        parked.forEach { $0.resume() }
    }

    /// A 2×2 opaque image — enough to be a real `CGImage`, cheap enough to make per call.
    static func solidImage() -> CGImage? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(red: 0.5, green: 0.25, blue: 0.75, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        return ctx.makeImage()
    }

    static func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        return ctx.makeImage()
    }

    private static func pngData(for image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

extension FakeRenderEngine: CurrentEditSampling {
    func renderedSamples(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        targetLongEdge: Int,
        space: WorkingSpace
    ) async -> RenderedPixelSamples? {
        sampleRequests.append(Request(
            document: document, lutID: lut?.lutID,
            scale: .preview(maxSize: CGSize(width: targetLongEdge, height: targetLongEdge)),
            space: space, format: nil, source: source, maskResolution: .resolved
        ))
        return sampledStub
    }

    func nativeDetailPatches(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        specs: [NativePatchSpec],
        space: WorkingSpace
    ) async -> [NativePatchPixels]? {
        nativeRequests.append(specs)
        return nativeStub
    }
}
