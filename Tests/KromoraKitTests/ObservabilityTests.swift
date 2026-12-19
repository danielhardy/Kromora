import os
import XCTest
@testable import KromoraKit

final class ObservabilityTests: XCTestCase {

    func testDiagnosticLogDoesNotBuildDetailWhenDisabled() {
        let emitted = OSAllocatedUnfairLock(initialState: [String]())
        let log = KromoraDiagnosticLog(isEnabled: { false }, emit: { line in emitted.withLock { $0.append(line) } })
        var evaluations = 0
        log.debug(.maskResolutionState, detail: { evaluations += 1; return "expensive" }())

        XCTAssertEqual(evaluations, 0)
        XCTAssertTrue(emitted.withLock { $0.isEmpty })
    }

    func testDiagnosticLogBuildsDetailOnceWhenEnabled() {
        let emitted = OSAllocatedUnfairLock(initialState: [String]())
        let log = KromoraDiagnosticLog(isEnabled: { true }, emit: { line in emitted.withLock { $0.append(line) } })
        var evaluations = 0
        log.debug(.maskResolutionState, detail: { evaluations += 1; return "loading" }())

        XCTAssertEqual(evaluations, 1)
        XCTAssertEqual(emitted.withLock { $0 }, ["MaskResolutionState loading"])
    }

    func testWorkflowVocabularyHasStableNamesForEveryRequiredStage() {
        let names = KromoraWorkflowStage.allCases.map { String(describing: $0.name) }

        XCTAssertEqual(names, [
            "Launch", "LibraryIndex", "LaunchHints", "Scan", "Decode", "Render", "Cache", "PhotoSwitch", "Histogram", "Export", "LiveEdit",
            "PhotoTransfer", "PhotoThumbnail", "PhotoCollectionInsert", "PhotoAnalysisImagePreparation",
            "PhotoAnalysisGlobalTone", "PhotoAnalysisSubjectMask", "PhotoAnalysisFaceMask",
            "PhotoAnalysisForegroundMask", "PhotoAnalysisBackgroundMask", "PhotoAnalysisPersonMask",
            "PhotoAnalysisMaskedStatistics", "PhotoAnalysisAssembly", "PhotoAnalysisTotal",
            "AutoTotal", "AutoAnalysis", "AutoCandidateRender",
            "MaskOverlayResolve", "MaskSemanticResolve", "MaskSemanticApply",
        ])
    }

    func testWorkflowEventsCoverCacheAndSupersededWork() {
        let names = KromoraWorkflowEvent.allCases.map { String(describing: $0.name) }

        XCTAssertEqual(names, ["CacheHit", "CacheMiss", "Cancellation", "Coalesced", "PointerInput", "RenderStart", "RenderEnd", "GPUComplete", "PresentationMaterialized", "PresentationEncoded", "DrawablePresented", "StaleRevision", "MaskOverlayPointerInput", "MaskOverlayPresentationEncoded", "MaskOverlayGPUComplete", "MaskOverlayDrawablePresented", "LibraryIndexWarm", "LibraryIndexRebuild", "LibraryIndexRepaired", "LibraryIndexWriteFailed", "LaunchHintsValidation", "LaunchFirstIndexPage", "LaunchHintsSuperseded", "LaunchHydrationComplete", "FrameLookupSummary", "FrameWriteSkippedPlaceholder", "FrameWriteFailed", "CellGeometryReflow", "MaskResolutionState", "MaskResolveTiming", "ThumbnailFrameRead", "ThumbnailOriginalLoad", "ThumbnailFrameWriteFailed", "PhotoSwitchPhase"])
    }

    func testSourceTokensAreStablePrivateSafeAndDistinct() {
        let privatePath = "/Users/example/Private Photos/holiday/raw-001.dng"
        let first = KromoraTraceContext(sourceFingerprint: privatePath, quality: "preview")
        let second = KromoraTraceContext(sourceFingerprint: privatePath, quality: "preview")
        let different = KromoraTraceContext(
            sourceFingerprint: "/Users/example/Private Photos/holiday/raw-002.dng",
            quality: "preview"
        )

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first.sourceToken, different.sourceToken)
        XCTAssertFalse(first.sourceToken.contains("Private"))
        XCTAssertFalse(first.sourceToken.contains("raw-001"))
        XCTAssertEqual(first.sourceToken.count, 16)
    }

    func testEndingAnIntervalMoreThanOnceIsSafe() {
        var interval = KromoraSignpostInterval(.render, context: .unknown)
        interval.end()
        interval.end()
    }

    @MainActor
    func testLiveEditReportJoinsInputToPresentationAndQuantiles() {
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/telemetry.png"),
                                 nativeExtent: CGSize(width: 4000, height: 3000))
        let request = RenderRequest(source: source, document: EditDocument(), quality: .interactive, output: .raster)
        let telemetry = LiveEditTelemetry()
        telemetry.input(source: source, request: request, revision: 7, time: 10)
        telemetry.mark(7, renderStart: 10.001, renderEnd: 10.008,
                       gpuCompletion: 10.009, drawablePresentation: 10.020)

        let sample = telemetry.report().samples[0]
        XCTAssertEqual(sample.inputToPresent ?? -1, 20, accuracy: 0.0001)
        XCTAssertEqual(telemetry.report().p50InputToPresentMS ?? -1, 20, accuracy: 0.0001)
        XCTAssertEqual(sample.renderWidth, 4000)
        XCTAssertEqual(sample.renderHeight, 3000)
    }

    @MainActor
    func testStageTimingsKeepDeferredAndResolvedFramesWithTheirControlValue() {
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/stage-trace.png"),
                                 nativeExtent: CGSize(width: 100, height: 100))
        let request = RenderRequest(source: source, document: EditDocument(), quality: .interactive)
        let telemetry = LiveEditTelemetry()
        telemetry.input(source: source, request: request, revision: 42, time: 10,
                        action: LiveEditAction(time: 9.9, value: 0.4))
        var base = RenderStageTimings(revision: 3)
        base.developmentStart = 10.01
        base.development = 0.002
        var resolved = RenderStageTimings(revision: 3)
        resolved.masksStart = 10.04
        resolved.masks = 0.006
        telemetry.markStages(42, timings: base, semanticCoveragePending: true)
        telemetry.markStages(42, timings: resolved, semanticCoveragePending: false)
        let sample = telemetry.measurements[0]
        XCTAssertEqual(sample.action?.value, 0.4)
        XCTAssertEqual(sample.baseStageTimings?.developmentStart, 10.01)
        XCTAssertEqual(sample.resolvedStageTimings?.masksStart, 10.04)
        XCTAssertNil(sample.baseStageTimings?.masks)
    }

    @MainActor
    func testLiveEditReportDoesNotTreatGPUCompletionAsPresentation() {
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/telemetry.png"),
                                 nativeExtent: CGSize(width: 4000, height: 3000))
        let request = RenderRequest(source: source, document: EditDocument(), quality: .interactive,
                                    output: .raster)
        let telemetry = LiveEditTelemetry()
        telemetry.input(source: source, request: request, revision: 8, time: 10)
        telemetry.mark(8, gpuCompletion: 10.010)

        XCTAssertNil(telemetry.report().samples[0].inputToPresent)
        XCTAssertNil(telemetry.report().p50InputToPresentMS)
        XCTAssertEqual(telemetry.report().deliveredFPS, 0)
    }

    @MainActor
    func testLiveEditRetentionIsBoundedAndEffectiveDimensionsAreRecorded() {
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/telemetry.png"),
                                 nativeExtent: CGSize(width: 4000, height: 3000))
        let request = RenderRequest(source: source, document: EditDocument(),
                                    targetSize: CGSize(width: 640, height: 480),
                                    quality: .interactive, output: .raster)
        let telemetry = LiveEditTelemetry()
        for revision in 1...300 {
            telemetry.input(source: source, request: request, revision: UInt64(revision), time: 10)
        }
        telemetry.setEffectiveDimensions(300, width: 1280, height: 720)

        let samples = telemetry.report().samples
        XCTAssertEqual(samples.count, LiveEditTelemetry.maximumRetainedSamples)
        XCTAssertNil(samples.first(where: { $0.revision == 1 }))
        XCTAssertEqual(samples.last?.requestedWidth, 640)
        XCTAssertEqual(samples.last?.requestedHeight, 480)
        XCTAssertEqual(samples.last?.effectiveWidth, 1280)
        XCTAssertEqual(samples.last?.effectiveHeight, 720)
    }

    /// Deterministic live-edit timelines. Every timestamp is supplied, so the summaries below are
    /// exact and never depend on how fast the machine rendered.
    @MainActor
    private struct LiveEditTimeline {
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/telemetry.png"),
                                 nativeExtent: CGSize(width: 4000, height: 3000))

        private var plain: RenderRequest {
            RenderRequest(source: source, document: EditDocument(), quality: .interactive, output: .raster)
        }

        private var masked: RenderRequest {
            let layer = LocalAdjustmentLayer(
                components: [MaskComponent(source: .semantic(SemanticMaskDefinition(target: .subject)))],
                adjustments: LocalAdjustments(exposure: 0.5)
            )
            return RenderRequest(source: source, document: EditDocument(localAdjustments: [layer]),
                                 quality: .interactive, output: .raster)
        }

        /// Admits one control value. `admittedAt` is when the coordinator accepted it, which may be
        /// later than the control action and must not change the value age.
        func action(_ revision: UInt64, value: Double, at time: TimeInterval,
                    admittedAt: TimeInterval? = nil, masked isMasked: Bool = false,
                    previousValue: Double? = nil) {
            telemetry.input(source: source, request: isMasked ? masked : plain, revision: revision,
                            time: admittedAt ?? time,
                            action: LiveEditAction(time: time, value: value, previousValue: previousValue))
        }

        func rendered(_ revision: UInt64, start: TimeInterval) {
            telemetry.mark(revision, renderStart: start, renderEnd: start + 0.001)
        }

        func shown(_ revision: UInt64, at time: TimeInterval, base: Bool = false) {
            telemetry.markPresented(revision, at: time, semanticCoveragePending: base)
        }
    }

    @MainActor
    func testValueAgeStartsAtTheControlActionNotAtCoordinatorAdmission() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0, at: 0, admittedAt: 0)
        timeline.action(2, value: 1, at: 0.010, admittedAt: 0.018)
        timeline.rendered(2, start: 0.019)
        timeline.shown(2, at: 0.030)
        timeline.telemetry.endGesture(time: 0.030)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.valueAgeMS.p50MS ?? -1, 20, accuracy: 1e-6)
        XCTAssertEqual(summary.firstChangeMS.p50MS ?? -1, 20, accuracy: 1e-6)
    }

    @MainActor
    func testSingleChangedActionMeasuresFirstChangeAndIsNotAnEmptyGesture() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0.5, at: 0.010, previousValue: 0)
        timeline.shown(1, at: 0.030)
        timeline.telemetry.endGesture(time: 0.040)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.firstChangeMS.p50MS ?? -1, 20, accuracy: 1e-6)
        XCTAssertEqual(summary.emptyGestureCount, 0)
    }

    @MainActor
    func testHeldInputReportsFirstChangeFromTheFirstDifferentValue() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0, at: 0)
        timeline.shown(1, at: 0.016)
        // The pointer is held still at value 0 until 100 ms, then moves once and rests.
        timeline.action(2, value: 1, at: 0.100)
        timeline.rendered(2, start: 0.101)
        timeline.shown(2, at: 0.120)
        timeline.telemetry.endGesture(time: 0.200)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.firstChangeMS.count, 1)
        XCTAssertEqual(summary.firstChangeMS.p50MS ?? -1, 20, accuracy: 1e-6)
        XCTAssertEqual(summary.emptyGestureCount, 0)
        XCTAssertEqual(summary.gestureCount, 1)
    }

    @MainActor
    func testFasterThanRenderBurstSeparatesUnrenderedCoalescedAndPresentedValues() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        // Five values arrive 10 ms apart while each render takes about 40 ms. Only the first and
        // the last reach a render; the three between are superseded before they start.
        for revision in UInt64(1)...5 {
            timeline.action(revision, value: Double(revision), at: Double(revision - 1) * 0.010)
        }
        for revision in UInt64(2)...5 { timeline.telemetry.coalesced(revision) }
        timeline.rendered(1, start: 0)
        timeline.shown(1, at: 0.040)
        timeline.rendered(5, start: 0.040)
        timeline.shown(5, at: 0.080)
        timeline.telemetry.endGesture(time: 0.080)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.coalescedValues, 4)
        XCTAssertEqual(summary.unrenderedValues, 3)
        XCTAssertEqual(summary.absentPresentations, 0)
        XCTAssertEqual(summary.interactiveCorrectFrames, 2)
        // Value ages are per presented value: value 1 is shown 40 ms after its action, and value 5
        // is shown 40 ms after its action at 40 ms.
        XCTAssertEqual(summary.valueAgeMS.count, 2)
        XCTAssertEqual(summary.valueAgeMS.maximumMS ?? -1, 40, accuracy: 1e-6)
        XCTAssertEqual(summary.valueAgeMS.p50MS ?? -1, 40, accuracy: 1e-6)
    }

    @MainActor
    func testReversalLagIsTheTimeToTheFirstFrameShowingTheNewDirection() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0, at: 0.000)
        timeline.action(2, value: 1, at: 0.010)
        timeline.action(3, value: 2, at: 0.020)
        timeline.action(4, value: 1, at: 0.030)
        timeline.shown(1, at: 0.016)
        timeline.shown(2, at: 0.033)
        timeline.shown(3, at: 0.050)
        timeline.shown(4, at: 0.083)
        timeline.telemetry.endGesture(time: 0.083)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.reversalLagMS.count, 1)
        XCTAssertEqual(summary.reversalLagMS.p50MS ?? -1, 53, accuracy: 1e-6)
    }

    @MainActor
    func testMaskedValueIsCorrectOnlyAfterItsResolvedUpgradeAndRepeatedDrawsKeepTheFirstTime() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0, at: 0, masked: true)
        timeline.rendered(1, start: 0.001)
        timeline.shown(1, at: 0.020, base: true)
        // The same frame is drawn again later and the resolved upgrade lands for the same value.
        timeline.shown(1, at: 0.030, base: true)
        timeline.shown(1, at: 0.080)
        timeline.shown(1, at: 0.085)
        timeline.telemetry.endGesture(time: 0.090)

        let measurement = timeline.telemetry.measurements[0]
        XCTAssertEqual(measurement.basePresentation ?? -1, 0.020, accuracy: 1e-9)
        XCTAssertEqual(measurement.resolvedPresentation ?? -1, 0.080, accuracy: 1e-9)
        XCTAssertEqual(measurement.drawablePresentation ?? -1, 0.020, accuracy: 1e-9)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.interactiveBaseFrames, 1)
        XCTAssertEqual(summary.interactiveCorrectFrames, 1)
        XCTAssertEqual(summary.firstCorrectMaskedMS.p50MS ?? -1, 80, accuracy: 1e-6)
        // The value age uses the first frame the user saw, the base at 20 ms, not the resolved one.
        XCTAssertEqual(summary.valueAgeMS.p50MS ?? -1, 20, accuracy: 1e-6)
    }

    @MainActor
    func testFrameGapsCountOnlyCorrectFramesWithinAGesture() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 0, at: 0)
        timeline.action(2, value: 1, at: 0.010)
        timeline.action(3, value: 2, at: 0.040)
        timeline.action(4, value: 3, at: 0.050, masked: true)
        timeline.shown(1, at: 0.016)
        timeline.shown(2, at: 0.033)
        timeline.shown(3, at: 0.100)
        // A base frame that lacks the masked edit is not a correct frame and creates no gap.
        timeline.shown(4, at: 0.060, base: true)
        timeline.telemetry.endGesture(time: 0.100)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.correctFrameGapMS.count, 2)
        XCTAssertEqual(summary.correctFrameGapMS.p50MS ?? -1, 17, accuracy: 1e-6)
        XCTAssertEqual(summary.correctFrameGapMS.maximumMS ?? -1, 67, accuracy: 1e-6)
    }

    @MainActor
    func testAbsentStaleAndDiscardedValuesAreReportedSeparately() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 1, at: 0)
        timeline.action(2, value: 2, at: 0.010)
        timeline.action(3, value: 3, at: 0.020)
        timeline.action(4, value: 4, at: 0.030)
        timeline.rendered(1, start: 0.001)   // rendered, but the drawable never presented it
        timeline.telemetry.markSkippedDrawable(1)
        timeline.rendered(2, start: 0.011)
        timeline.telemetry.stale(2, age: 2)  // refused by the publication fence
        timeline.rendered(3, start: 0.021)
        timeline.telemetry.discard(3)        // the render produced nothing to publish
        timeline.telemetry.endGesture(time: 0.040)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.absentPresentations, 1)
        XCTAssertEqual(summary.staleValues, 1)
        XCTAssertEqual(summary.discardedValues, 1)
        XCTAssertEqual(summary.unrenderedValues, 1)
        XCTAssertEqual(summary.interactiveCorrectFrames, 0)
        XCTAssertEqual(summary.emptyGestureCount, 1)
    }

    @MainActor
    func testEmptyGestureHasActionsButNoCorrectFrameAndIdleGesturesAreNotCounted() {
        let timeline = LiveEditTimeline()
        // A canvas pinch: a gesture that admits no control action at all.
        timeline.telemetry.beginGesture(time: 0)
        timeline.telemetry.endGesture(time: 0.5)

        timeline.telemetry.beginGesture(time: 1)
        timeline.action(10, value: 0, at: 1.0)
        timeline.action(11, value: 1, at: 1.01)
        timeline.telemetry.endGesture(time: 1.02)

        timeline.telemetry.beginGesture(time: 2)
        timeline.action(20, value: 0, at: 2.0)
        timeline.action(21, value: 1, at: 2.01)
        timeline.shown(21, at: 2.03)
        timeline.telemetry.endGesture(time: 2.03)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.gestureCount, 2)
        XCTAssertEqual(summary.emptyGestureCount, 1)
    }

    @MainActor
    func testReleaseToSettleIsMeasuredFromTheReleaseNotTheLastValue() {
        let timeline = LiveEditTimeline()
        timeline.telemetry.beginGesture(time: 0)
        timeline.action(1, value: 1, at: 0.000)
        timeline.shown(1, at: 0.016)
        timeline.telemetry.endGesture(time: 0.050)
        timeline.telemetry.promote(from: 1, to: 2, source: timeline.source,
                                   request: RenderRequest(source: timeline.source, document: EditDocument(),
                                                          quality: .preview, output: .raster),
                                   release: 0.050)
        timeline.shown(2, at: 0.130)

        let summary = timeline.telemetry.summary()
        XCTAssertEqual(summary.releaseToSettleMS.count, 1)
        XCTAssertEqual(summary.releaseToSettleMS.p50MS ?? -1, 80, accuracy: 1e-6)
        // Settled work is not part of the interactive value age.
        XCTAssertEqual(summary.valueAgeMS.count, 1)
        XCTAssertEqual(summary.valueAgeMS.p50MS ?? -1, 16, accuracy: 1e-6)
    }

    func testDistributionUsesNearestRankPercentiles() {
        let distribution = LiveEditSummary.Distribution((1...100).map { Double($0) })

        XCTAssertEqual(distribution.count, 100)
        XCTAssertEqual(distribution.p50MS, 50)
        XCTAssertEqual(distribution.p95MS, 95)
        XCTAssertEqual(distribution.p99MS, 99)
        XCTAssertEqual(distribution.maximumMS, 100)
        XCTAssertNil(LiveEditSummary.Distribution([]).p50MS)
    }

    @MainActor
    func testControlActionStampIsScopedToItsBindingWrite() {
        XCTAssertNil(LiveEditControlAction.pending)
        var seen: LiveEditAction?
        LiveEditControlAction.performing(value: 0.5) {
            seen = LiveEditControlAction.pending
            LiveEditControlAction.performing(value: 0.75) {
                XCTAssertEqual(LiveEditControlAction.pending?.value, 0.75)
            }
            XCTAssertEqual(LiveEditControlAction.pending?.value, 0.5)
        }
        XCTAssertEqual(seen?.value, 0.5)
        XCTAssertNil(LiveEditControlAction.pending)
    }

    @MainActor
    func testGestureRetentionIsBounded() {
        let telemetry = LiveEditTelemetry()
        for index in 0..<300 {
            telemetry.beginGesture(time: Double(index))
            telemetry.endGesture(time: Double(index) + 0.5)
        }

        XCTAssertEqual(telemetry.gestures.count, LiveEditTelemetry.maximumRetainedSamples)
        XCTAssertEqual(telemetry.gestures.last?.index, 299)
    }
}
