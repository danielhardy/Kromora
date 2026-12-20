import CoreImage
import XCTest

@testable import KromoraKit

@MainActor
final class PreviewAdmissionCoordinatorTests: TempDirectoryTestCase {
    private actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { waiters.append($0) }
        }

        func releaseAll() {
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    func testViewportAnimationDoesNotAdmitRendersAndZoomPlansTheVisibleROI() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let full = CGSize(width: 900, height: 700)
        coordinator.previewBackingSize = full
        for height in stride(from: CGFloat(570), through: 700, by: 5) {
            coordinator.updateViewportBackingSize(CGSize(width: 900, height: height))
            coordinator.updatePreviewBackingSize(full)
            XCTAssertEqual(coordinator.planningViewportSize, full,
                           "fit keeps the largest canvas detail budget through the animation")
        }
        try await Task.sleep(for: .milliseconds(80))
        let renders = await engine.renderRequests
        XCTAssertTrue(renders.isEmpty)

        let visible = CGSize(width: 900, height: 570)
        coordinator.updateViewportBackingSize(visible)
        destination.admissionCanvasNavigation.setZoom(8)
        XCTAssertEqual(coordinator.planningViewportSize, visible)
        var planner = ResolutionPlanner()
        let expected = planner.plan(
            nativeExtent: destination.source.nativeExtent, viewportSize: visible,
            navigation: destination.admissionCanvasNavigation)
        coordinator.scheduleInteractivePreview()
        try await waitUntil("visible-viewport ROI") { await engine.renderRequests.count == 1 }
        let requests = await engine.renderRequests
        let request = try XCTUnwrap(requests.first)
        // The render covers the visible rectangle plus its sampling support, never less.
        XCTAssertEqual(request.presentationROI, expected.renderPresentationROI)
        XCTAssertTrue(expected.renderPresentationROI.contains(expected.visiblePresentationRect))
        XCTAssertEqual(request.sourceROI, expected.previewSourceROI(nativeExtent: destination.source.nativeExtent))
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testPresentedTextureSamplePublishesWithoutAnEngineHistogram() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let sample = try makeHistogram(red: 220, green: 90, blue: 30)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = request
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 8, state: .sample(sample)
        )

        coordinator.updateHistogram(for: request, presentedImage: CIImage(color: .black))

        XCTAssertEqual(destination.admissionHistogram, sample)
        XCTAssertEqual(destination.histogramPublicationCount, 1)
        XCTAssertFalse(destination.admissionHistogramLoading)
        let histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testRePresentingTheSameEditDoesNotRepublishTheHistogram() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let first = try makeHistogram(red: 220, green: 90, blue: 30)
        let zoomed = try makeHistogram(red: 10, green: 200, blue: 90)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = request
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 1, state: .sample(first)
        )
        coordinator.updateHistogram(for: request, presentedImage: CIImage(color: .black))
        XCTAssertEqual(destination.histogramPublicationCount, 1)

        // Zooming re-presents the same document through a new surface with different pixels.
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 2, state: .sample(zoomed)
        )
        coordinator.updateHistogram(for: request, presentedImage: CIImage(color: .white))

        XCTAssertEqual(destination.admissionHistogram, first)
        XCTAssertEqual(destination.histogramPublicationCount, 1)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testSettledEditedFrameReplacesItsInteractiveHistogramSample() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let initialRequest = makeRequest(source: destination.source)
        let initialSample = try makeHistogram(red: 50, green: 40, blue: 30)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = initialRequest
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 1, state: .sample(initialSample)
        )
        coordinator.updateHistogram(for: initialRequest, presentedImage: CIImage(color: .black))

        let editedDocument = EditDocument(adjustments: [.exposure(ev: 1)])
        let interactiveRequest = RenderRequest(
            source: destination.source, document: editedDocument, quality: .interactive
        )
        let interactiveSample = try makeHistogram(red: 120, green: 110, blue: 100)
        destination.admissionLastPresentedRequest = interactiveRequest
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 2, state: .sample(interactiveSample)
        )
        coordinator.updateHistogram(
            for: interactiveRequest, presentedImage: CIImage(color: .white)
        )
        XCTAssertEqual(destination.admissionHistogram, interactiveSample)

        let settledRequest = RenderRequest(
            source: destination.source, document: editedDocument, quality: .preview
        )
        let settledSample = try makeHistogram(red: 200, green: 190, blue: 180)
        destination.admissionLastPresentedRequest = settledRequest
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 3, state: .sample(settledSample)
        )
        coordinator.updateHistogram(
            for: settledRequest, presentedImage: CIImage(color: .gray), forceRefresh: true
        )

        XCTAssertEqual(destination.admissionHistogram, settledSample)
        XCTAssertEqual(destination.histogramPublicationCount, 3)
        let histogramRequests = await engine.histogramRequests
        XCTAssertTrue(histogramRequests.isEmpty)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testNewerInteractiveTextureSampleWinsAndOlderCompletionIsIgnored() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let firstRequest = makeRequest(source: destination.source)
        let secondDocument = EditDocument(adjustments: [.exposure(ev: 1)])
        let secondRequest = RenderRequest(
            source: destination.source, document: secondDocument, quality: .interactive
        )
        let firstSample = try makeHistogram(red: 70, green: 20, blue: 10)
        let secondSample = try makeHistogram(red: 180, green: 120, blue: 40)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = firstRequest
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 1, state: .pending
        )
        coordinator.updateHistogram(for: firstRequest, presentedImage: CIImage(color: .black))
        XCTAssertTrue(destination.admissionHistogramLoading)
        let requestsWhilePending = await engine.histogramRequests
        XCTAssertEqual(requestsWhilePending.count, 0)

        destination.admissionLastPresentedRequest = secondRequest
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 2, state: .pending
        )
        coordinator.updateHistogram(for: secondRequest, presentedImage: CIImage(color: .white))
        coordinator.presentationHistogramSampleDidChange(
            .init(
                surfaceRevision: 2, state: .sample(secondSample)
            ))
        coordinator.presentationHistogramSampleDidChange(
            .init(
                surfaceRevision: 1, state: .sample(firstSample)
            ))

        XCTAssertEqual(destination.admissionHistogram, secondSample)
        XCTAssertEqual(destination.histogramPublicationCount, 1)
        XCTAssertFalse(destination.admissionHistogramLoading)
        let histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testOpeningInspectorUsesRetainedMatchingTextureSample() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let sample = try makeHistogram(red: 140, green: 90, blue: 45)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionLastPresentedRequest = request
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 11, state: .sample(sample)
        )
        destination.admissionLastPresentedImage = CIImage(color: .black)
        destination.admissionInspectorPresented = true

        coordinator.updateHistogram()

        XCTAssertEqual(destination.admissionHistogram, sample)
        let histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testSampleArrivingWhileInspectorIsHiddenPublishesOnOpenWithoutResampling() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let sample = try makeHistogram(red: 60, green: 150, blue: 90)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = false
        destination.admissionLastPresentedRequest = request
        destination.admissionLastPresentedImage = CIImage(color: .black)
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 21, state: .pending
        )

        // Hidden: nothing waits on the drawn frame's sample, and its arrival publishes nothing.
        coordinator.updateHistogram(
            for: request, presentedImage: destination.admissionLastPresentedImage)
        XCTAssertFalse(destination.admissionHistogramLoading)
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 21, state: .sample(sample)
        )
        coordinator.presentationHistogramSampleDidChange(
            .init(surfaceRevision: 21, state: .sample(sample))
        )
        XCTAssertEqual(destination.histogramPublicationCount, 0)

        // Opening the inspector reads the retained sample for that revision, with no new sample.
        destination.admissionInspectorPresented = true
        coordinator.updateHistogram()

        XCTAssertEqual(destination.admissionHistogram, sample)
        XCTAssertEqual(destination.histogramPublicationCount, 1)
        let histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testFailedTextureSampleRetriesWithoutUsingTheSourceHistogramFallback() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let sample = try makeHistogram(red: 200, green: 100, blue: 50)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = request
        destination.admissionLastPresentedImage = CIImage(color: .black)
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 12, state: .failed
        )

        coordinator.updateHistogram(
            for: request, presentedImage: destination.admissionLastPresentedImage)

        XCTAssertEqual(destination.presentationHistogramRetryCount, 1)
        XCTAssertTrue(destination.admissionHistogramLoading)
        var histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)

        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 12, state: .sample(sample)
        )
        coordinator.presentationHistogramSampleDidChange(
            .init(
                surfaceRevision: 12, state: .sample(sample)
            ))

        XCTAssertEqual(destination.admissionHistogram, sample)
        XCTAssertFalse(destination.admissionHistogramLoading)
        histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testUnavailablePresentationTextureUsesEngineHistogramFallbackOnce() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let request = makeRequest(source: destination.source)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionInspectorPresented = true
        destination.admissionLastPresentedRequest = request
        destination.admissionPresentationHistogramSample = .init(
            surfaceRevision: 13, state: .unavailable
        )
        _ = try await engine.render(request)

        coordinator.updateHistogram(for: request, presentedImage: CIImage(color: .black))
        try await waitUntil("the engine fallback histogram") {
            await engine.histogramRequests.count == 1
        }
        coordinator.updateHistogram(for: request, presentedImage: CIImage(color: .black))

        let histogramRequests = await engine.histogramRequests
        XCTAssertEqual(histogramRequests.count, 1)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    private func makeHistogram(red: UInt8, green: UInt8, blue: UInt8) throws -> HistogramData {
        try XCTUnwrap(HistogramData(rgba8: [red, green, blue, 255], width: 1, height: 1))
    }

    func testIdleAndAdjacentPrefetchJobsHaveIndependentCancellationIDs() async {
        let scheduler = ImageWorkScheduler()
        let coordinator = PreviewAdmissionCoordinator(
            workScheduler: scheduler, engine: RenderEngine.shared
        )
        XCTAssertNotEqual(coordinator.idlePreviewBuildJobID, coordinator.adjacentPreviewPrefetchJobID)

        let wait: ImageWorkScheduler.Operation = {
            try? await Task.sleep(for: .seconds(30))
        }
        scheduler.enqueue(
            id: coordinator.idlePreviewBuildJobID, lane: .editor, priority: .background,
            operation: wait
        )
        scheduler.enqueue(
            id: coordinator.adjacentPreviewPrefetchJobID, lane: .editor, priority: .background,
            operation: wait
        )
        coordinator.cancelIdlePreviewBuild()
        XCTAssertTrue(scheduler.contains(coordinator.adjacentPreviewPrefetchJobID))
        XCTAssertFalse(scheduler.contains(coordinator.idlePreviewBuildJobID))

        coordinator.cancelAdjacentPreviewPrefetch()
        await scheduler.cancelAllAndWait()
    }

    func testNeighbourWithIndexedFingerprintDoesNotResolveItsRecord() async throws {
        let urls = try ["a.png", "b.png", "c.png"].map {
            try Fixtures.writeGradientPNG(width: 16, height: 12, named: $0, in: tempDirectory)
        }
        let session = try PortableLibrarySession(
            at: tempDirectory.appendingPathComponent("NeighbourWarm.kromoralibrary"))
        _ = try session.importURLs(urls, duplicatePolicy: .importAnyway)
        let browsingAssets = try session.browsingAssets()
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        destination.admissionCollection.loadPortableAssets(browsingAssets)
        await destination.admissionCollection.scanCompletion()
        destination.admissionCollection.setSelection(at: 0)
        let activeItem = destination.admissionCollection.items[0]
        destination.assetID = activeItem.id
        destination.admissionNavigationIsEdit = true
        destination.admissionCanWarmAdjacentDocuments = true
        let neighbor = destination.admissionCollection.items[1]

        let coordinator = makeCoordinator(destination: destination, engine: engine)
        coordinator.scheduleAdjacentPreviewPrefetch()
        try await Task.sleep(for: .milliseconds(450))

        let currentNeighbor = try XCTUnwrap(
            destination.admissionCollection.items.first { $0.id == neighbor.id })
        XCTAssertFalse(destination.resolutionStarted)
        XCTAssertFalse(
            currentNeighbor.asset.source.portableIdentity.sourceFingerprint.isBrowsingPlaceholder
        )
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
        await session.shutdown()
    }

    // MARK: Adjacent prefetch isolation (KRMA-1219)

    private struct PrefetchHarness {
        let visible: FakeRenderEngine
        let previewEngine: any RenderEngining
        let prefetch: FakeRenderEngine
        let destination: FakePreviewAdmissionDestination
        let coordinator: PreviewAdmissionCoordinator
        let session: PortableLibrarySession
    }

    private func makePrefetchHarness(
        using previewEngineOverride: (any RenderEngining)? = nil
    ) async throws -> PrefetchHarness {
        let urls = try ["a.png", "b.png", "c.png"].map {
            try Fixtures.writeGradientPNG(width: 16, height: 12, named: $0, in: tempDirectory)
        }
        let session = try PortableLibrarySession(
            at: tempDirectory.appendingPathComponent("Prefetch-\(UUID().uuidString).kromoralibrary"))
        _ = try session.importURLs(urls, duplicatePolicy: .importAnyway)
        let visible = FakeRenderEngine()
        let prefetch = FakeRenderEngine()
        let destination = makeDestination(engine: visible)
        let previewEngine = previewEngineOverride ?? visible
        destination.admissionCollection.loadPortableAssets(try session.browsingAssets())
        await destination.admissionCollection.scanCompletion()
        destination.admissionCollection.setSelection(at: 0)
        destination.assetID = destination.admissionCollection.items[0].id
        destination.admissionNavigationIsEdit = true
        destination.admissionCanWarmAdjacentDocuments = true
        destination.adjacentInMemoryDocument = EditDocument()
        let coordinator = PreviewAdmissionCoordinator(
            workScheduler: destination.scheduler, engine: previewEngine, prefetchEngine: prefetch,
            destination: destination)
        return PrefetchHarness(
            visible: visible, previewEngine: previewEngine, prefetch: prefetch, destination: destination,
            coordinator: coordinator, session: session)
    }

    private func finish(_ harness: PrefetchHarness) async {
        harness.coordinator.shutdown()
        await harness.destination.scheduler.cancelAllAndWait()
        await harness.session.shutdown()
    }

    func testAdjacentPrefetchRunsOnPrefetchEngineAndNeverTheVisibleEngine() async throws {
        let harness = try await makePrefetchHarness()
        harness.coordinator.scheduleAdjacentPreviewPrefetch()
        try await waitUntil("prefetch requests reach the prefetch engine") {
            await harness.prefetch.textureRequests.count >= 1
        }
        let visibleTextures = await harness.visible.textureRequests
        XCTAssertTrue(visibleTextures.isEmpty, "the visible preview engine receives no prefetch")
        await finish(harness)
    }

    func testVisiblePreviewCompletesWithPixelParityWhileAdjacentPrefetchIsHeld() async throws {
        let harness = try await makePrefetchHarness(using: RenderEngine())
        let url = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "visible.png", in: tempDirectory)
        let source = ImageSource(
            backing: .url(url), kind: .standard, nativeExtent: CGSize(width: 16, height: 12))
        let request = RenderRequest(
            source: source, document: EditDocument(adjustments: [.exposure(ev: 0.3)]),
            lut: nil, quality: .interactive, output: .raster, space: .sRGB, requestRevision: 1)
        let reference = await RenderEngine().makeCGImage(request)
        await harness.prefetch.gateTextures()
        harness.coordinator.scheduleAdjacentPreviewPrefetch()
        try await waitUntil("gated prefetch request") {
            await harness.prefetch.textureRequests.count == 1
        }

        let preview = await harness.previewEngine.makeCGImage(request)
        XCTAssertNotNil(preview, "the preview completes while prefetch is held")
        XCTAssertEqual(
            preview?.dataProvider?.data as Data?, reference?.dataProvider?.data as Data?)

        await harness.prefetch.releaseTextures()
        await finish(harness)
    }

    func testCancellingHeldAdjacentPrefetchStopsFurtherRequests() async throws {
        let harness = try await makePrefetchHarness()
        await harness.prefetch.gateTextures()
        harness.coordinator.scheduleAdjacentPreviewPrefetch()
        try await waitUntil("gated prefetch request") {
            await harness.prefetch.textureRequests.count == 1
        }
        harness.coordinator.cancelAdjacentPreviewPrefetch()
        await harness.prefetch.releaseTextures()
        await harness.destination.scheduler.cancelAllAndWait()
        let count = await harness.prefetch.textureRequests.count
        XCTAssertEqual(count, 1, "a cancelled job issues no request after the held one returns")
        await finish(harness)
    }

    func testStaleSourceRevisionRejectsRemainingAdjacentPrefetch() async throws {
        let harness = try await makePrefetchHarness()
        await harness.prefetch.gateTextures()
        harness.coordinator.scheduleAdjacentPreviewPrefetch()
        try await waitUntil("gated prefetch request") {
            await harness.prefetch.textureRequests.count == 1
        }
        harness.destination.admissionSourceRevision += 1
        await harness.prefetch.releaseTextures()
        await harness.destination.scheduler.cancelAllAndWait()
        let count = await harness.prefetch.textureRequests.count
        XCTAssertEqual(count, 1, "a stale revision stops the remaining neighbours")
        await finish(harness)
    }

    func testStaleDisplayRevisionAndAssetDropStoredFrameHit() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        destination.admissionLastPresentedRequest = makeRequest(source: destination.source)
        destination.admissionLastPresentedImage = CIImage(color: .black)
        let request = makeRequest(source: destination.source)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        try await seedStoredFrame(destination, edit: request.document.editHash)

        // The selection moved on before the submission: the session no longer owns this
        // revision, so the stored frame must neither present nor suppress the render.
        destination.assetID = PhotoAssetID.imported(UUID())
        destination.admissionSourceRevision += 1
        coordinator.schedulePreview()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(destination.cachePublicationCount, 0)

        _ = try await engine.render(request)
        destination.admissionInspectorPresented = true
        await engine.gateHistogram()
        coordinator.updateHistogram(
            for: request, presentedImage: destination.admissionLastPresentedImage
        )
        try await waitUntil("histogram renderer admission") {
            await engine.histogramRequests.count == 1
        }
        destination.admissionPresentation.advanceDisplayRevision()
        destination.assetID = PhotoAssetID.imported(UUID())
        await engine.releaseHistograms()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(destination.histogramPublicationCount, 0)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testComparisonRetryRunsOncePerComparisonRevision() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        destination.admissionLastPresentedRequest = makeRequest(source: destination.source)
        destination.admissionIsSideBySideVisible = true
        destination.admissionHasComparisonPreviewCandidate = true
        let coordinator = makeCoordinator(destination: destination, engine: engine)

        coordinator.scheduleOriginalPreview()
        coordinator.comparisonPreviewDidFail(
            sourceReference: destination.admissionActiveSourceReference,
            sourceRevision: destination.admissionSourceRevision,
            comparisonRevision: destination.admissionComparisonRevision
        )
        try await Task.sleep(for: .milliseconds(50))
        coordinator.scheduleOriginalPreview()
        coordinator.comparisonPreviewDidFail(
            sourceReference: destination.admissionActiveSourceReference,
            sourceRevision: destination.admissionSourceRevision,
            comparisonRevision: destination.admissionComparisonRevision
        )
        try await Task.sleep(for: .milliseconds(60))

        let requests = await engine.renderRequests
        XCTAssertEqual(requests.filter { $0.document == destination.admissionComparisonBaselineDocument }.count, 2)
        coordinator.cancelComparisonRetry()
        await destination.scheduler.cancelAllAndWait()
    }

    func testVisibleEmptyOriginalIsPinnedAheadOfSettledAdjustedPreview() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        destination.admissionLastPresentedRequest = makeRequest(source: destination.source)
        destination.admissionIsSideBySideVisible = true
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let gate = Gate()
        var runningEditStarted = false

        destination.scheduler.enqueue(
            id: .init("running-edit"), lane: .editor, priority: .activeEditor
        ) {
            runningEditStarted = true
            await gate.wait()
        }
        try await waitUntil("the active editor render to start") {
            runningEditStarted
        }

        coordinator.scheduleOriginalPreview()
        destination.scheduler.enqueue(
            id: .init("settled-adjusted"), lane: .editor, priority: .activeEditor
        ) {
            destination.admissionRenderOrder.append("adjusted")
        }

        await gate.releaseAll()
        try await waitUntil("the comparison and adjusted renders to finish") {
            destination.scheduler.isIdle
        }

        XCTAssertEqual(destination.admissionRenderOrder, ["original", "adjusted"])
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testROIRequestDoesNotAdoptCanonicalStoredFrame() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        destination.admissionPreviewBackingSize = CGSize(width: 12, height: 12)
        destination.admissionCanvasNavigation.setZoom(8)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        try await seedStoredFrame(destination, edit: EditDocument().editHash)

        coordinator.schedulePreview()
        try await waitUntil("ROI render admission") {
            await engine.renderRequests.count == 1
        }

        XCTAssertEqual(destination.cachePublicationCount, 0)
        let requests = await engine.renderRequests
        XCTAssertNotNil(requests.first?.sourceROI)
        await destination.scheduler.cancelAllAndWait()
    }

    func testExactStoredFrameSkipsTheRendererAndPresentsThroughTheConfirmedTail() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        try await seedStoredFrame(destination, edit: EditDocument().editHash)
        destination.admissionStoredEditsResolved = true

        coordinator.schedulePreview()

        XCTAssertEqual(destination.cachePublicationCount, 1)
        try await Task.sleep(for: .milliseconds(80))
        let renders = await engine.renderRequests.count + engine.previewRequests.count
        XCTAssertEqual(renders, 0, "an exact stored frame must not submit a preview render")
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testExactStoredFrameSmallerThanTheCanvasIsProvisionalAndRefinesOnce() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        // The fake source is 32×24 and the viewport covers it, so the canvas needs 32×24 pixels.
        try await seedStoredFrame(
            destination, edit: EditDocument().editHash, width: 16, height: 12
        )
        destination.admissionStoredEditsResolved = true

        coordinator.schedulePreview()

        try await waitUntil("the settled refinement render") {
            await engine.previewRequests.count == 1
        }
        XCTAssertEqual(destination.cachePublicationCount, 0, "an undersized frame is never final")
        XCTAssertEqual(destination.staleRefinementPreparationCount, 1)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testStaleStoredFrameWaitsForStoredEditsThenRendersOnce() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        try await seedStoredFrame(destination, edit: "an-older-edit")
        destination.admissionStoredEditsResolved = false

        coordinator.schedulePreview()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(coordinator.hasDeferredSettledPreview)
        let deferredRenders = await engine.previewRequests.count
        XCTAssertEqual(deferredRenders, 0, "no speculative render while the stored frame can cover")
        XCTAssertEqual(destination.cachePublicationCount, 0)

        destination.admissionStoredEditsResolved = true
        coordinator.resumeDeferredSettledPreview()
        try await waitUntil("the single settled render") {
            await engine.previewRequests.count == 1
        }
        XCTAssertFalse(coordinator.hasDeferredSettledPreview)
        XCTAssertEqual(destination.cachePublicationCount, 0, "a stale frame never stands in")
        XCTAssertEqual(destination.staleRefinementPreparationCount, 1)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testPendingStoredFrameLookupDefersTheRenderUntilItFinishes() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionStoredEditsResolved = true
        let session = destination.beginSession()
        var finished = false
        destination.admissionPresentation.beginStoredFrameLookup(
            assetID: session.assetID, identity: session.identity, generation: session.generation
        ) { _ in finished = true }

        coordinator.schedulePreview()
        XCTAssertTrue(coordinator.hasDeferredSettledPreview)
        try await waitUntil("lookup completion") { finished }
        coordinator.resumeDeferredSettledPreview()
        try await waitUntil("render after a miss") { await engine.previewRequests.count == 1 }
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testMissedStoredFrameStillWaitsForStoredEditsBeforeOneRender() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        destination.admissionStoredEditsResolved = false
        let session = destination.beginSession()
        var finished = false
        destination.admissionPresentation.beginStoredFrameLookup(
            assetID: session.assetID, identity: session.identity, generation: session.generation
        ) { _ in finished = true }

        coordinator.schedulePreview()
        try await waitUntil("missing stored-frame lookup") { finished }
        coordinator.resumeDeferredSettledPreview()
        XCTAssertTrue(coordinator.hasDeferredSettledPreview)
        let prematureRenders = await engine.previewRequests.count
        XCTAssertEqual(prematureRenders, 0,
                       "a cache miss cannot admit an identity-document render")

        destination.admissionStoredEditsResolved = true
        coordinator.resumeDeferredSettledPreview()
        try await waitUntil("one saved-edit render") { await engine.previewRequests.count == 1 }
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testStoredLookIdentityMakesAWarmOpenExactBeforeTheLookScanFinishes() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let lutID = LUTID(raw: "warm-look")
        destination.admissionDocument = EditDocument(lut: LUTSettings(lutID: lutID, intensity: 1))
        let look = LookSignature.resolved(id: lutID, contentHash: "bytes-1")
        try await seedStoredFrame(
            destination, edit: destination.admissionDocument.editHash, look: look
        )
        destination.admissionStoredEditsResolved = true
        // The Look browser has not resolved the table: the request itself is unresolved.
        XCTAssertNil(destination.admissionSelectedLook)

        destination.storedLookSignature = nil
        coordinator.schedulePreview()
        XCTAssertEqual(destination.cachePublicationCount, 0, "without the stored identity it renders")
        try await waitUntil("provisional render") { await engine.previewRequests.count == 1 }

        destination.storedLookSignature = look
        coordinator.schedulePreview()
        XCTAssertEqual(destination.cachePublicationCount, 1)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testStoredFrameOfAReplacedSourceIsNeverACandidate() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let replaced = FrameFixtures.identity(
            asset: destination.source.portableIdentity.assetID, content: "the-old-source"
        )
        try await seedStoredFrame(
            destination, edit: EditDocument().editHash, identity: replaced, expectCandidate: false
        )
        destination.admissionStoredEditsResolved = true

        coordinator.schedulePreview()

        XCTAssertEqual(destination.cachePublicationCount, 0)
        try await waitUntil("render of the current source") {
            await engine.previewRequests.count == 1
        }
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testComparisonAndCropFramesNeverConsultTheStoredFrame() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        try await seedStoredFrame(destination, edit: EditDocument().editHash)
        destination.admissionStoredEditsResolved = true
        destination.admissionIsShowingOriginal = true

        coordinator.schedulePreview()

        XCTAssertEqual(destination.cachePublicationCount, 0)
        try await waitUntil("original render") { await engine.previewRequests.count == 1 }
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    func testUnresolvedLookKeepsThePresentedGradedStoredFrameInsteadOfRenderingUngraded() async throws {
        let engine = FakeRenderEngine()
        let destination = makeDestination(engine: engine)
        let coordinator = makeCoordinator(destination: destination, engine: engine)
        let lutID = LUTID(raw: "missing-look")
        destination.admissionDocument = EditDocument(lut: LUTSettings(lutID: lutID, intensity: 1))
        let look = LookSignature.resolved(id: lutID, contentHash: "bytes-1")
        try await seedStoredFrame(
            destination, edit: destination.admissionDocument.editHash, look: look
        )
        destination.admissionStoredEditsResolved = true
        destination.storedLookSignature = nil
        XCTAssertNil(destination.admissionSelectedLook)
        let session = destination.beginSession()
        XCTAssertTrue(destination.admissionPresentation.presentProvisional(
            .storedFrame, assetID: session.assetID, identity: session.identity,
            generation: session.generation
        ))
        destination.admissionPresentation.confirmProvisionalPresentation(
            .storedFrame, assetID: session.assetID, identity: session.identity,
            generation: session.generation
        )

        coordinator.schedulePreview()
        try await Task.sleep(for: .milliseconds(80))

        let renders = await engine.renderRequests.count + engine.previewRequests.count
        XCTAssertEqual(renders, 0, "an ungraded render must not replace the graded stored frame")
        XCTAssertTrue(coordinator.hasDeferredSettledPreview)
        coordinator.shutdown()
        await destination.scheduler.cancelAllAndWait()
    }

    /// Stores a preview for the destination's photo and runs the selection-time lookup, so the
    /// presentation coordinator holds it as the session's candidate.
    private func seedStoredFrame(
        _ destination: FakePreviewAdmissionDestination, edit: String,
        look: LookSignature = .none,
        identity: PortablePhotoIdentity? = nil, expectCandidate: Bool = true,
        width: Int = 64, height: Int = 48
    ) async throws {
        let frameIdentity = identity ?? destination.source.portableIdentity
        let store = destination.admissionPresentation.store
        await store.enqueueWrite(
            try FrameFixtures.frame(
                identity: frameIdentity, edit: edit, look: look, width: width, height: height
            )
        )
        await store.waitForPendingWrites()
        let session = destination.beginSession()
        var finished: Bool?
        destination.admissionPresentation.beginStoredFrameLookup(
            assetID: session.assetID, identity: session.identity, generation: session.generation
        ) { candidate in finished = candidate != nil }
        try await waitUntil("stored frame lookup") { finished != nil }
        XCTAssertEqual(finished, expectCandidate)
    }

    private func makeCoordinator(
        destination: FakePreviewAdmissionDestination,
        engine: FakeRenderEngine
    ) -> PreviewAdmissionCoordinator {
        PreviewAdmissionCoordinator(
            workScheduler: destination.scheduler,
            engine: engine,
            destination: destination
        )
    }

    private func makeDestination(engine: FakeRenderEngine) -> FakePreviewAdmissionDestination {
        let scheduler = ImageWorkScheduler()
        let store = LatestPreviewFrameStore(
            directory: tempDirectory.appendingPathComponent("admission-frames-\(UUID().uuidString)"),
            capBytes: 10_000_000
        )
        let presentation = PreviewPresentationCoordinator(store: store, engine: engine)
        let renderCoordinator = PreviewCoordinator(engine: engine, scheduler: scheduler)
        return FakePreviewAdmissionDestination(
            scheduler: scheduler,
            engine: engine,
            presentation: presentation,
            renderCoordinator: renderCoordinator
        )
    }

    private func makeRequest(source: ImageSource) -> RenderRequest {
        RenderRequest(source: source, document: EditDocument(), quality: .preview)
    }

    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(5),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                throw TestSynchronizationError.timedOut(description, "condition did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class FakePreviewAdmissionDestination: PreviewAdmissionDestination {
    let scheduler: ImageWorkScheduler
    let admissionPreviewCoordinator: PreviewCoordinator
    let admissionPresentation: PreviewPresentationCoordinator
    let admissionCollection = ImageCollection()
    let admissionEditStore = EditDocumentStore.makeInMemoryProjectionStore()
    var admissionPortableLibrary: PortableLibrarySession? { nil }
    var admissionCanWarmAdjacentDocuments = false
    var admissionNavigationIsEdit = false
    var resolutionStarted = false
    var pendingResolution: CheckedContinuation<PhotoAsset, Error>?
    let admissionImageSource: ImageSource?
    var admissionSourceRevision: UInt64 = 1
    var admissionDisplayRevision: UInt64 { admissionPresentation.displayRevision }
    var admissionDisplayDocument: EditDocument {
        admissionLastPresentedRequest?.document ?? admissionDocument
    }
    var admissionDisplayLUT: CubeLUT? { admissionLastPresentedRequest?.lut ?? admissionSelectedLook }
    var assetID = PhotoAssetID.imported(UUID())
    var admissionActiveAssetID: PhotoAssetID? { assetID }
    var admissionLastPresentedRequest: RenderRequest?
    var admissionLastPresentedImage: CIImage?
    var admissionInspectorPresented = false
    var admissionHistogramLoading = false
    var admissionHistogram: HistogramData?
    var admissionPresentationHistogramSample: HistogramData.PresentationSample?
    var admissionOriginalPreviewImage: CIImage?
    var admissionRenderOrder: [String] = []
    var admissionHistogramErrorMessage: String?
    var admissionSourceName = "test"
    var admissionSourceSessionIsBusy = false
    var admissionPreviewDebouncing = false
    var admissionPreviewInteractionActive = false
    var admissionPreviewBackingSize = CGSize(width: 1600, height: 1200)
    var admissionStoredEditsResolved = false
    var storedLookSignature: LookSignature?
    func admissionStoredLookSignature(for lutID: LUTID?) -> LookSignature? {
        storedLookSignature?.lutID == lutID ? storedLookSignature : nil
    }
    var admissionDocument = EditDocument()
    var admissionComparisonBaselineDocument = EditDocument()
    var admissionComparisonRevision: UInt64 { admissionPresentation.comparisonRevision }
    var admissionActiveSourceReference: EditSourceReference? {
        EditSourceReference(assetID: assetID, url: nil)
    }
    var admissionIsShowingOriginal = false
    var admissionIsSideBySideVisible = false
    var admissionHasOriginalPreview = false
    var admissionHasComparisonPreviewCandidate = false
    var admissionSelectedLook: CubeLUT?
    var admissionCropToolActive = false
    var admissionCanvasNavigation = CanvasNavigation()
    var admissionCropRotation = ImageRotation(rawValue: 0)!
    var admissionCropFlipHorizontal = false
    var admissionCropFlipVertical = false
    var admissionCropVerticalPerspective = 0.0
    var admissionCropHorizontalPerspective = 0.0
    var pendingEditedThumbnailAssetID: PhotoAssetID?
    var admissionIsShuttingDown = false
    var cachePublicationCount = 0
    var staleRefinementPreparationCount = 0
    var histogramPublicationCount = 0
    var presentationHistogramRetryCount = 0
    var statusMessage: String?

    init(
        scheduler: ImageWorkScheduler,
        engine: FakeRenderEngine,
        presentation: PreviewPresentationCoordinator,
        renderCoordinator: PreviewCoordinator
    ) {
        self.scheduler = scheduler
        self.admissionPresentation = presentation
        self.admissionPreviewCoordinator = renderCoordinator
        admissionImageSource = ImageSource(
            backing: .data(Data("preview-admission-test".utf8)),
            kind: .standard,
            nativeExtent: CGSize(width: 32, height: 24)
        )
    }

    var source: ImageSource { admissionImageSource! }

    func admissionResolveBrowsingAsset(for assetID: PortablePhotoAssetID) async throws -> PhotoAsset
    {
        _ = assetID
        resolutionStarted = true
        return try await withCheckedThrowingContinuation { continuation in
            pendingResolution = continuation
        }
    }

    /// Start the presentation session a real selection would have begun for this photo.
    func beginSession() -> (
        assetID: PhotoAssetID, identity: PortablePhotoIdentity, generation: UInt64
    ) {
        let identity = source.portableIdentity
        admissionPresentation.beginPresentationSession(
            assetID: assetID, identity: identity, generation: admissionSourceRevision
        )
        return (assetID, identity, admissionSourceRevision)
    }
    func admitSettledEditedThumbnail(_ assetID: PhotoAssetID) {}
    func admitDeferredEditedThumbnails() {}
    func admissionClearPreview() {}
    func admissionScheduleOriginalPreview() {}
    func admissionPresentCacheRaster(
        _ image: CIImage, request: RenderRequest, assetID: PhotoAssetID?,
        sourceRevision: UInt64, displayRevision: UInt64
    ) { cachePublicationCount += 1 }
    func admissionConfirmExistingStoredFrame(
        _ image: CIImage, request: RenderRequest, assetID: PhotoAssetID?,
        sourceRevision: UInt64, displayRevision: UInt64
    ) -> Bool { false }
    func admissionPrepareStaleRefinement(using digest: PerceptualDigest) {
        staleRefinementPreparationCount += 1
    }
    var adjacentInMemoryDocument: EditDocument?
    func admissionDocument(for assetID: PhotoAssetID) -> EditDocument? { adjacentInMemoryDocument }
    func admissionSourceReference(for item: ImageCollection.Item) -> EditSourceReference {
        EditSourceReference(assetID: item.id, url: item.url)
    }
    func admissionResolvedLUT(_ id: LUTID?, for reference: EditSourceReference) -> CubeLUT? { nil }
    func admissionAdjacentPlan(for document: EditDocument, nativeExtent: CGSize) -> ResolutionPlan {
        admissionPresentation.plan(
            for: document, nativeExtent: nativeExtent,
            viewportSize: admissionPreviewBackingSize, surface: .mainPreview,
            navigation: admissionCanvasNavigation
        )
    }
    func admissionCanonicalPlan(for document: EditDocument, nativeExtent: CGSize) -> ResolutionPlan {
        admissionAdjacentPlan(for: document, nativeExtent: nativeExtent)
    }
    func admissionSettledRequest(
        source: ImageSource, assetID: PhotoAssetID?, document: EditDocument, lut: CubeLUT?,
        plan: ResolutionPlan, canonical: Bool
    ) -> RenderRequest {
        RenderRequest(
            source: source, assetID: assetID, document: document, lut: lut,
            targetSize: plan.sourceSize,
            sourceROI: canonical ? nil : plan.previewSourceROI(
                nativeExtent: document.rotation.orientedExtent(source.nativeExtent)
            ),
            presentationROI: canonical ? nil : plan.visiblePresentationRect,
            presentationImageExtent: plan.presentationImageExtent,
            quality: .preview, output: .raster
        )
    }
    func publishAdmissionHistogram(_ histogram: HistogramData?) {
        histogramPublicationCount += 1
        self.admissionHistogram = histogram
    }
    func admissionRetryPresentationHistogramSample(surfaceRevision: UInt64) -> Bool {
        _ = surfaceRevision
        presentationHistogramRetryCount += 1
        return true
    }
    func publishAdmissionHistogramLoading(_ isLoading: Bool) {
        admissionHistogramLoading = isLoading
    }
    func publishAdmissionHistogramError(_ message: String?) { admissionHistogramErrorMessage = message }
    func publishAdmissionStatus(_ message: String) { statusMessage = message }
    func admissionPresentOriginalPreview(_ image: CIImage, request: RenderRequest) -> Bool {
        admissionRenderOrder.append("original")
        admissionHasOriginalPreview = true
        return true
    }
    func admissionClearOriginalPreview() {}
}
