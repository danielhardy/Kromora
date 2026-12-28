import CoreImage
import XCTest

@testable import KromoraKit

/// Phase 2 Step 10a. The ship gate is "the inspector drives live re-render", which is a claim about
/// wiring, so most of this drives `FakeRenderEngine` and asserts on the requests it recorded.
@MainActor
final class DevelopInspectorTests: TempDirectoryTestCase {

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func openStandardImage(_ viewModel: AppViewModel) async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "shot.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }
    }

    func testHistogramVisibilityDoesNotPresentInspectorOrMaskingWorkspace() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.isInspectorPresented = false
        viewModel.inspectorState.isHistogramVisible = true
        XCTAssertTrue(viewModel.admissionInspectorPresented)
        XCTAssertFalse(viewModel.isInspectorPresented)
        XCTAssertFalse(viewModel.isMaskingWorkspaceActive)
        viewModel.inspectorState.isHistogramVisible = false
        XCTAssertFalse(viewModel.admissionInspectorPresented)
    }

    // MARK: - Probing

    func testCapabilitiesArePublishedAfterOpeningAnImage() async throws {
        // Neither `.everyGateOpen` nor `.distinctivelySeeded`: the second is
        // `FakeRenderEngine.stubbedCapabilities`' own field default, so an `AppViewModel` that
        // hardcoded it and never called the engine would pass this test just as happily, and the
        // first is a named constant in the module under test. This is the "wrote a value that
        // equals the default" weakness (`docs/architecture/engineering.md`) — use a value built here, with a
        // mixed set of flags and non-round seeds, so the test can only pass if the engine's answer
        // actually made it through.
        let distinctiveCapabilities = RAWCapabilities(
            isSharpnessSupported: true,
            isDetailSupported: true,
            isLocalToneMapSupported: false,
            asShotTemperature: 5842.2,
            asShotTint: 14.04
        )
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(distinctiveCapabilities)
        let viewModel = makeAppViewModel(engine: fake)
        XCTAssertNil(viewModel.capabilities.rawCapabilities, "nothing open yet")

        try await openStandardImage(viewModel)
        try await waitUntil("capabilities to arrive") { viewModel.capabilities.rawCapabilities != nil }

        XCTAssertEqual(viewModel.capabilities.rawCapabilities, distinctiveCapabilities)
    }

    /// The probe costs ~25 ms. Paying that once per image is fine; paying it per render would put it
    /// on every frame of a slider drag.
    func testCapabilitiesAreProbedOncePerOpenAndNotPerRender() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities to arrive") { viewModel.capabilities.rawCapabilities != nil }

        let afterOpen = await fake.capabilityProbeCount
        XCTAssertEqual(afterOpen, 1, "one open, one probe")

        // Several renders, no new image.
        viewModel.updateDocument { $0.rawDevelop.exposure = 0.5 }
        viewModel.updateDocument { $0.rawDevelop.exposure = 0.6 }
        viewModel.selectLUT(TestImages.warmLUT())
        try await Task.sleep(for: .milliseconds(200))

        let afterRenders = await fake.capabilityProbeCount
        XCTAssertEqual(afterRenders, 1, "rendering must never re-probe")
    }

    /// A standard image has no develop stage, so the panel must have nothing to offer.
    func testCapabilitiesAreClearedForAnImageWithNoDevelopStage() async throws {
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(nil)
        let viewModel = makeAppViewModel(engine: fake)

        try await openStandardImage(viewModel)
        try await Task.sleep(for: .milliseconds(200))

        // `nil` alone is also `AppViewModel.rawCapabilities`' pre-open default, so on its own this
        // assertion cannot tell "the engine was consulted and answered nil" apart from "the engine
        // was never consulted at all." Assert the probe count too, so the test can only pass if the
        // engine actually ran.
        let probeCount = await fake.capabilityProbeCount
        XCTAssertEqual(
            probeCount, 1, "the engine must still be consulted even with no develop stage")
        XCTAssertNil(viewModel.capabilities.rawCapabilities)
    }

    // MARK: - Three panel states, not two

    /// **The panel used to lie while the probe was in flight.**
    ///
    /// `DevelopInspectorView` was `if let capabilities = viewModel.capabilities.rawCapabilities { … } else {
    /// notRAW }`, and `rawCapabilities` is `nil` in two situations that mean opposite things:
    /// "this file has no develop stage" and "this file's develop stage has not been measured yet".
    /// `refreshCapabilities()` clears it **synchronously** on open and refills it 25–170 ms later, so
    /// opening a RAW with the Develop tab showing displayed *"No develop stage — Develop controls
    /// come from the RAW decoder. This image is already rendered."* for the duration of the probe —
    /// a false statement about the file, on every ←/→ step through a folder of RAWs, since
    /// `inspectorTab` is not reset on open.
    ///
    /// The mapping is asserted here rather than in the view because this repo has no SwiftUI view
    /// tests; that is the same reason `availableControls` is a value. Both inputs are exercised in
    /// both positions, so collapsing `.probing` back into `.noDevelopStage` — the regression — fails
    /// on the row that matters, and so does the mirror-image mistake of reporting `.probing` for a
    /// standard image whose answer has already arrived.
    func testThePanelStateMappingCoversAllThreeStates() {
        typealias State = AppViewModel.DevelopPanelState
        let caps = RAWCapabilities.distinctivelySeeded

        XCTAssertEqual(
            State(sourceIsRAW: true, capabilities: nil), .probing,
            "a RAW whose probe has not landed must not be told it has no develop stage — this is "
            + "the whole defect"
        )
        XCTAssertEqual(
            State(sourceIsRAW: false, capabilities: nil), .noDevelopStage,
            "a standard image genuinely has no develop stage"
        )
        XCTAssertEqual(
            State(sourceIsRAW: true, capabilities: caps), .ready(caps),
            "a probed RAW draws its own controls"
        )
        // The fourth combination is not reachable through `AppViewModel` — `RenderEngine` answers
        // `nil` for a standard image — but the mapping is a total function of two inputs and a
        // caller reading it as "capabilities win" should be able to rely on that, rather than on the
        // reachability argument holding forever.
        XCTAssertEqual(State(sourceIsRAW: false, capabilities: caps), .ready(caps))
    }

    func testInspectorTabAvailabilityCoversNoImageStandardProbingSupportedAndEmptyRAW() {
        typealias State = AppViewModel.DevelopPanelState
        let supported = RAWCapabilities.distinctivelySeeded
        let standardTabs = AppViewModel.InspectorTab.allCases.filter { $0 != .develop }

        XCTAssertEqual(
            AppViewModel.InspectorTab.availableTabs(
                hasImage: false, developPanelState: .noDevelopStage
            ),
            [],
            "no image has no inspector switcher"
        )
        XCTAssertEqual(
            AppViewModel.InspectorTab.availableTabs(
                hasImage: true, developPanelState: .noDevelopStage
            ),
            standardTabs,
            "a standard image must not offer Develop"
        )
        XCTAssertFalse(
            AppViewModel.InspectorTab.availableTabs(
                hasImage: true, developPanelState: .probing
            ).contains(.develop),
            "Develop stays out of the icon bar while showsDevelopTab is false"
        )
        XCTAssertFalse(
            AppViewModel.InspectorTab.availableTabs(
                hasImage: true, developPanelState: .ready(supported)
            ).contains(.develop),
            "Develop stays out of the icon bar while showsDevelopTab is false"
        )

        let emptyRAW = State(
            sourceIsRAW: true, capabilities: nil, probeCompleted: true
        )
        XCTAssertEqual(emptyRAW, .noSupportedControls)
        XCTAssertFalse(
            AppViewModel.InspectorTab.availableTabs(
                hasImage: true, developPanelState: emptyRAW
            ).contains(.develop),
            "a completed RAW probe with no actionable answer must hide Develop"
        )
    }

    func testOpeningAStandardImageFallsBackFromUnavailableDevelopTab() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        viewModel.inspectorTab = .develop

        XCTAssertEqual(viewModel.availableInspectorTabs, [])

        try await openStandardImage(viewModel)

        XCTAssertFalse(viewModel.availableInspectorTabs.contains(.develop))
        XCTAssertEqual(viewModel.inspectorTab, .light)
        XCTAssertEqual(viewModel.developPanelState, .noDevelopStage)
    }

    /// The wiring on the CI-reachable side: a standard image is `.noDevelopStage` once the probe has
    /// answered, and `sourceIsRAW` is what says so.
    func testAStandardImageEndsOnNoDevelopStage() async throws {
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(nil)
        let viewModel = makeAppViewModel(engine: fake)
        XCTAssertEqual(viewModel.developPanelState, .noDevelopStage, "nothing open yet")

        try await openStandardImage(viewModel)
        try await waitUntil("the probe to answer") { await fake.capabilityProbeCount == 1 }
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(viewModel.sourceIsRAW, "a PNG does not go through the RAW decoder")
        XCTAssertEqual(viewModel.developPanelState, .noDevelopStage)
    }

    /// And the `.ready` side: a completed RAW probe with controls becomes the panel's state.
    func testAProbedRAWStateEndsOnReadyCarryingTheProbedCapabilities() {
        let caps = RAWCapabilities.distinctivelySeeded
        XCTAssertEqual(
            AppViewModel.DevelopPanelState(
                sourceIsRAW: true, capabilities: caps, probeCompleted: true
            ),
            .ready(caps)
        )
    }

    /// **The state the defect was actually about, end to end on a real RAW.**
    ///
    /// The mapping test above pins `.probing` as a function of its inputs; this pins that the inputs
    /// genuinely take that combination on a real file — `sourceIsRAW` true while `rawCapabilities`
    /// is still `nil` — which is the part no synthetic value can vouch for, because
    /// `ImageSource.kind` for a URL comes from the file extension and `AppViewModel` only records a
    /// source for a file that actually decoded. The probe is gated so the window is held open rather
    /// than raced.
    ///
    /// Skips on CI, which has no DNG — read a green CI run as saying nothing about this row.
    func testARAWStaysOnProbingUntilTheProbeAnswers() async throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW; see Fixtures.localRAWURL and PHASE2_SPEC §8.9")
        }
        let caps = RAWCapabilities.distinctivelySeeded
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(caps)
        await fake.gateProbe()
        let viewModel = makeAppViewModel(engine: fake)

        viewModel.openImage(url: rawURL)
        try await waitUntil("the RAW to load") { viewModel.sourceImage != nil }
        try await waitUntil("the probe to start") { await fake.capabilityProbeCount == 1 }

        XCTAssertTrue(viewModel.sourceIsRAW, "a DNG goes through the RAW decoder")
        XCTAssertNil(viewModel.capabilities.rawCapabilities, "precondition: the probe is still parked")
        XCTAssertEqual(
            viewModel.developPanelState, .probing,
            "the panel would be telling the user this RAW has no develop stage"
        )

        await fake.releaseProbe()
        try await waitUntil("the probe to answer") { viewModel.capabilities.rawCapabilities != nil }
        XCTAssertEqual(viewModel.developPanelState, .ready(caps))
    }

    // MARK: - Debounce

    /// A slider drag is many ticks. Rendering each one would be two full renders per tick, because
    /// a develop change also re-rasterizes the side-by-side baseline.
    func testADragIssuesFarFewerRendersThanTicks() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        let atRest = await fake.previewRequests.count

        // Twenty ticks in quick succession, as a drag produces.
        for step in 1...20 {
            viewModel.updateDocument(debounced: true) {
                $0.rawDevelop.exposure = Double(step) / 20.0
            }
        }
        // Let the debounce settle and the final render land.
        try await waitUntil("the settled render") {
            await fake.previewRequests.contains { $0.document.rawDevelop.exposure == 1.0 }
        }

        let issued = await fake.previewRequests.count - atRest
        XCTAssertLessThan(
            issued, 10, "20 ticks issued \(issued) renders — the debounce is not working")
        XCTAssertGreaterThan(issued, 0)
    }

    /// ...and the value the user let go on is the one that gets rendered. A debounce that dropped
    /// the *last* event would leave the screen showing a value the slider is not on.
    func testTheFinalValueOfADragIsTheOneRendered() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        for step in 1...10 {
            viewModel.updateDocument(debounced: true) { $0.rawDevelop.exposure = Double(step) }
        }

        try await waitUntil("the final value to render") {
            await fake.previewRequests.contains { $0.document.rawDevelop.exposure == 10.0 }
        }
        XCTAssertEqual(
            viewModel.document.rawDevelop.exposure, 10.0,
                       "the document must hold the released value immediately, debounce or not")
    }

    /// Discrete controls stay immediate — a checkbox that lagged 60 ms would feel broken.
    ///
    /// The discriminator here is **sequence, not elapsed time**. Waiting up to some deadline (the
    /// previous version of this test waited up to 1 s against a 60 ms debounce) would pass even if
    /// the immediate path were secretly rerouted through the debounce, since 1 s comfortably outlasts
    /// 60 ms either way. Instead: issue a debounced edit with one value, then immediately (no
    /// `await` in between) an undebounced edit with a *different* value, then spin on `Task.yield()`
    /// — scheduling turns, not wall-clock time — until the undebounced value's render shows up.
    /// Hundreds of yields still complete in a tiny fraction of 60 ms on any real scheduler, so this
    /// only succeeds if the undebounced edit truly skipped the debounce; if it were routed through
    /// the same 60 ms sleep, the loop exhausts and the render is never seen. At that moment, the
    /// debounced edit's own value must not have rendered on its own either — that would mean its
    /// timer fired (or was never cancelled) independently of the undebounced edit, which should
    /// never happen since every call — debounced or not — cancels the prior develop task.
    func testAnUndebouncedEditRendersWithoutWaiting() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        // Debounced first — on its own this renders only ~60 ms from now.
        viewModel.updateDocument(debounced: true) { $0.rawDevelop.exposure = 0.42 }
        // Immediately after, with no suspension in between: an undebounced edit, distinct value.
        viewModel.updateDocument { $0.rawDevelop.gamutMappingEnabled = false }

        var sawUndebounced = false
        for _ in 0..<1000 {
            sawUndebounced = await fake.previewRequests.contains {
                $0.document.rawDevelop.gamutMappingEnabled == false
            }
            if sawUndebounced { break }
            await Task.yield()
        }
        XCTAssertTrue(
            sawUndebounced, "the undebounced edit must render without waiting for the debounce")

        // The debounced edit's value must never have rendered by itself (i.e. before the undebounced
        // edit's mutation had also landed) — it should have been pre-empted, not raced.
        let requestsSoFar = await fake.previewRequests
        XCTAssertFalse(
            requestsSoFar.contains {
                $0.document.rawDevelop.exposure == 0.42
                    && $0.document.rawDevelop.gamutMappingEnabled != false
            },
            "the debounced edit's own timer must not have fired independently"
        )
    }

    // MARK: - Coalesced bursts

    /// **Finding 1 regression.** A coalesced burst shares one `developTask`; only the last call's
    /// task survives to fire. Before the fix, `developChanged` was captured per call, so a burst
    /// that changed `rawDevelop` first and something else (here, `adjustments`) last would fire with
    /// the *last* call's `developChanged == false` — the comparison baseline would never re-render,
    /// leaving the side-by-side panel showing stale, pre-edit pixels indefinitely.
    func testAMixedBurstStillRendersTheComparisonBaseline() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        // First call in the burst changes rawDevelop...
        viewModel.updateDocument(debounced: true) { $0.rawDevelop.exposure = 0.8 }
        // ...a second call within the debounce window changes only adjustments. No `await` in
        // between, so both land before either's debounce timer has any chance to fire — exactly
        // what a coalesced burst of slider ticks produces.
        viewModel.updateDocument(debounced: true) { $0.adjustments = [.exposure(ev: 0.3)] }

        let expectedBaseline = viewModel.document.originalForComparison

        try await waitUntil("the comparison baseline to re-render") {
            await fake.previewRequests.contains {
                $0.document == expectedBaseline && $0.lutID == nil
            }
        }
    }

    /// **A pending develop flag describes the image being left.** `load()` clears
    /// `pendingDevelopChange` deliberately, and until now nothing checked that it did: a debounced
    /// develop edit whose 60 ms timer is cancelled by the next image opening leaves the flag set,
    /// and then the *first unrelated edit on the new image* re-rasterizes a comparison baseline for
    /// develop settings that were never touched on it — a second full render on a file the user has
    /// only just opened.
    ///
    /// Found during the historical mutation audit: deleting that one line left every other test in
    /// this file green. It is the audit's worked example of a survivor being a gap rather than an
    /// equivalence; the retired harness is preserved only in git history.
    func testAPendingDevelopFlagDoesNotSurviveOpeningAnotherImage() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        // A debounced develop edit on the first image: this sets the pending flag and arms the
        // timer...
        viewModel.updateDocument(debounced: true) { $0.rawDevelop.exposure = 0.7 }
        // ...and opening another image immediately — no `await` in between, so the timer cannot have
        // fired — cancels that task. The flag it left behind belongs to the image being closed.
        let second = try Fixtures.writeGradientPNG(
            width: 20, height: 16, named: "second.png", in: tempDirectory
        )
        viewModel.openImage(url: second)
        try await waitUntil("the second image to load") { viewModel.sourceName == "second.png" }
        try await Task.sleep(for: .milliseconds(200))

        // A comparison-baseline render is exactly a request whose document has no adjustments —
        // `originalForComparison` strips them. Counting before and after is what makes the extra
        // render visible; both images legitimately produce one on open.
        let secondSource = try XCTUnwrap(viewModel.sourceURL)
        let baselinesBefore = await fake.previewRequests.filter {
            $0.document.adjustments.isEmpty && $0.source?.backing == .url(secondSource)
        }.count

        // An edit on the new image that touches nothing in `rawDevelop`. The baseline only moves
        // with develop, so this must not re-rasterize it.
        viewModel.updateDocument(debounced: true) { $0.adjustments = [.exposure(ev: 0.3)] }
        try await waitUntil("the edited render") {
            await fake.previewRequests.contains { !$0.document.adjustments.isEmpty }
        }
        try await Task.sleep(for: .milliseconds(150))

        let baselinesAfter = await fake.previewRequests.filter {
            $0.document.adjustments.isEmpty && $0.source?.backing == .url(secondSource)
        }.count
        XCTAssertEqual(
            baselinesAfter, baselinesBefore,
            "an edit that changed no develop setting re-rasterized the comparison baseline, so the "
            + "pending develop flag from the previous image survived the open"
        )
    }

    // MARK: - The histogram stays pinned across inspector tabs

    func testDevelopAndColorEditsUpdateThePinnedHistogram() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        viewModel.inspectorTab = .develop
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening histogram") { await fake.histogramRequests.count == 1 }

        viewModel.developBinding(for: .exposure).wrappedValue = 0.9
        try await waitUntil("the Develop histogram") {
            await fake.histogramRequests.count == 2
        }
        let developRequest = await fake.histogramRequests.last
        XCTAssertEqual(developRequest?.document.rawDevelop.exposure, 0.9)

        viewModel.inspectorTab = .adjust
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 1.5
        try await waitUntil("the Color histogram") {
            await fake.histogramRequests.count == 3
        }
        let colorRequest = await fake.histogramRequests.last
        XCTAssertEqual(colorRequest?.document.adjustments, [.exposure(ev: 1.5)])
    }

    func testSwitchingTabsDoesNotCancelOrRepeatHistogramWork() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        await fake.gateHistogram()
        viewModel.isInspectorPresented = true
        try await waitUntil("the histogram renderer to start") {
            await fake.histogramRequests.count == 1
        }

        viewModel.inspectorTab = .develop
        viewModel.inspectorTab = .info
        viewModel.inspectorTab = .adjust
        try await Task.sleep(for: .milliseconds(100))
        let requestsWhileSwitching = await fake.histogramRequests.count
        XCTAssertEqual(requestsWhileSwitching, 1)

        await fake.releaseHistograms()
        try await waitUntil("the in-flight histogram to publish") {
            viewModel.info.histogram != nil
        }
        viewModel.inspectorTab = .info
        viewModel.inspectorTab = .develop
        try await Task.sleep(for: .milliseconds(100))
        let requestsAfterCompletion = await fake.histogramRequests.count
        XCTAssertEqual(requestsAfterCompletion, 1)
    }

    func testCanvasNavigationDoesNotRecomputeTheHistogram() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening histogram") { await fake.histogramRequests.count == 1 }

        let previewCount = await fake.previewRequests.count
        viewModel.zoomCanvas(by: 1.5)
        try await waitUntil("a navigation preview") {
            await fake.previewRequests.count > previewCount
        }
        let zoomedPreviewCount = await fake.previewRequests.count
        viewModel.zoomCanvas(
            by: 1.2, at: CGPoint(x: 12, y: 8), viewportSize: CGSize(width: 32, height: 24)
        )
        try await waitUntil("a pointer-zoom preview") {
            await fake.previewRequests.count > zoomedPreviewCount
        }
        viewModel.fillCanvas()
        viewModel.fitCanvas()
        try await Task.sleep(for: .milliseconds(150))

        let histogramRequests = await fake.histogramRequests
        XCTAssertEqual(histogramRequests.count, 1)
        XCTAssertNotNil(viewModel.info.histogram)
    }

    func testPendingHistogramSurvivesCanvasZoom() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        await fake.gateHistogram()
        viewModel.isInspectorPresented = true
        try await waitUntil("the histogram renderer to start") {
            await fake.histogramRequests.count == 1
        }

        viewModel.zoomCanvas(by: 1.5)
        await fake.releaseHistograms()
        try await waitUntil("the pending histogram to publish") { viewModel.info.histogram != nil }
        try await Task.sleep(for: .milliseconds(150))

        let histogramRequests = await fake.histogramRequests
        XCTAssertEqual(histogramRequests.count, 1)
    }

    func testCropChangeRecomputesTheHistogram() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening histogram") { await fake.histogramRequests.count == 1 }

        viewModel.updateDocument {
            $0.crop.normalizedRect = CGRect(x: 0, y: 0, width: 0.75, height: 1)
        }
        try await waitUntil("the cropped histogram") { await fake.histogramRequests.count == 2 }

        let request = await fake.histogramRequests.last
        XCTAssertEqual(
            request?.document.crop.normalizedRect,
            CGRect(x: 0, y: 0, width: 0.75, height: 1)
        )
    }

    /// Histogram work follows the settled preview, not every transient slider value. The gate keeps
    /// the final tally in flight so the request count can be checked before any result is published.
    func testRapidEditsCoalesceHistogramWorkAfterTheSettledPreview() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        viewModel.isInspectorPresented = true
        try await waitUntil("the opening histogram") { await fake.histogramRequests.count == 1 }
        let beforeEdits = await fake.histogramRequests.count
        await fake.gateHistogram()

        for step in 1...20 {
            viewModel.updateDocument(debounced: true) {
                $0.adjustments = [.exposure(ev: Double(step) / 20)]
            }
        }

        try await waitUntil("one histogram for the settled value") {
            await fake.histogramRequests.count == beforeEdits + 1
        }
        let requests = await fake.histogramRequests
        XCTAssertEqual(
            requests.last?.document.adjustments, [.exposure(ev: 1.0)],
                       "the coalesced tally must use the final slider value")

        await fake.releaseHistograms()
        try await waitUntil("the final histogram") { viewModel.info.histogram != nil }
    }

    /// An in-flight tally from an earlier edit is allowed to finish, but it must not publish after a
    /// newer displayed revision has taken its place.
    func testLateHistogramResultCannotReplaceANewerEdit() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        await fake.gateHistogram()
        viewModel.isInspectorPresented = true
        try await waitUntil("the first histogram") { await fake.histogramRequests.count == 1 }

        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }

        // The obsolete request ignores cancellation and keeps the editor slot until it returns,
        // so finish it first; the newer request is admitted only afterwards. Nothing may publish
        // from the old result, which is what the revision guard is for.
        await fake.releaseNextHistogram()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(viewModel.info.histogram, "an obsolete histogram must not publish")
        try await waitUntil("the newer histogram request") {
            await fake.histogramRequests.count == 2
        }

        await fake.releaseHistograms()
        try await waitUntil("the current histogram") { viewModel.info.histogram != nil }
        XCTAssertEqual(
            viewModel.info.histogram?.red[105], 1,
                       "the published tally must describe the newer 0.5 EV edit")
    }

    /// The tally receives the exact settled request used for the visible comparison image, including
    /// the temporary developed-only before state while Space comparison is active.
    func testHistogramFollowsTheDisplayedComparisonRequest() async throws {
        let fake = FakeRenderEngine()
        let reader = FakeRenderEventReader(await fake.eventStream())
        let viewModel = makeAppViewModel(engine: fake, previewFrameStoreCapBytes: 0)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening histogram") { await fake.histogramRequests.count == 1 }

        viewModel.updateDocument { $0.adjustments = [.vibrance(amount: 0.8)] }
        try await waitUntil("the edited render") {
            await fake.previewRequests.contains { !$0.document.adjustments.isEmpty }
        }
        try await waitUntil("the edited histogram") { await fake.histogramRequests.count == 2 }

        let previousDisplayRevision = viewModel.displayRevision
        XCTAssertTrue(viewModel.showOriginal(true))
        XCTAssertTrue(viewModel.isShowingOriginal)
        let comparisonBaseline = viewModel.document.comparisonBaseline
        try await waitUntil("the comparison render") {
            await fake.previewRequests.contains {
                $0.document == comparisonBaseline && $0.requestRevision > previousDisplayRevision
            }
        }
        _ = try await TestSynchronization.nextEvent(from: reader, "the displayed comparison render")
        {
            if case .previewCompleted(let request) = $0 {
                return request.document == comparisonBaseline
                    && request.requestRevision > previousDisplayRevision
            }
            return false
        } diagnostics: {
            "previews=\(await fake.previewRequests.count)"
        }
        try await waitUntil("the comparison histogram") {
            let requests = await fake.histogramRequests
            return requests.count >= 3
                && requests.last?.document == comparisonBaseline
        }
        let comparison = await fake.histogramRequests.last
        XCTAssertEqual(comparison?.document, comparisonBaseline)
        XCTAssertNil(comparison?.lutID)
    }

    // MARK: - The ship gate: edits reach the renderer

    func testADevelopEditRendersTheChangedDocument() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        viewModel.developBinding(for: .exposure).wrappedValue = 1.25

        try await waitUntil("the edited render") {
            await fake.previewRequests.contains { $0.document.rawDevelop.exposure == 1.25 }
        }
    }

    /// A control bound to a `nil` setting has to show the decoder's own value, not zero. As-shot
    /// white balance on a real file is ~5842 K; a slider opening at 0 K would be nonsense.
    func testAnUnsetControlReadsBackTheSeedRatherThanZero() async throws {
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(
            RAWCapabilities(asShotTemperature: 5842.2, asShotTint: 14.04))
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        XCTAssertNil(viewModel.document.rawDevelop.neutralTemperature, "nothing written yet")
        XCTAssertEqual(
            viewModel.developBinding(for: .whiteBalance).wrappedValue, 5842.2, accuracy: 0.01,
                       "an unset white balance must display the file's as-shot value")
        XCTAssertEqual(
            viewModel.developBinding(for: .exposure).wrappedValue, 0,
                       "exposure has a fixed decoder default of 0")
    }

    /// Presenting the panel must not write anything. `.neutral` is byte-identical to
    /// `developRAWNeutral` *because it sets nothing*; seeding every field on open would quietly end
    /// that, and the derive baseline reasons about a neutral document.
    func testReadingEveryControlWritesNothing() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        for control in DevelopControl.allCases {
            _ = viewModel.developBinding(for: control).wrappedValue
        }

        XCTAssertTrue(
            viewModel.document.rawDevelop.isNeutral,
                      "opening the panel must not write settings")
    }

    /// **Every** seeded control reads **its own** seed.
    ///
    /// The previous version of this file proved the seed path for exactly one control, white
    /// balance, and every stub left the other seeds at 0 — so for the rest, "read the seed" and
    /// "return a hardcoded 0" were the same number and eight controls were guessing. A table with a
    /// distinct value per field means a getter reading the wrong seed names itself in the failure.
    func testEverySeededControlReadsItsOwnSeed() async throws {
        let caps = RAWCapabilities.distinctivelySeeded
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(caps)
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        let seeded: [(DevelopControl, Double)] = [
            (.baselineExposure, caps.baselineExposure),
            (.shadowBias, caps.shadowBias),
            (.whiteBalance, caps.asShotTemperature),
            (.sharpness, caps.sharpnessAmount),
            (.contrast, caps.contrastAmount),
            (.detail, caps.detailAmount),
            (.moireReduction, caps.moireReductionAmount),
            (.localToneMap, caps.localToneMapAmount),
            (.luminanceNoiseReduction, caps.luminanceNoiseReductionAmount),
            (.colorNoiseReduction, caps.colorNoiseReductionAmount),
            (.lensCorrection, caps.lensCorrectionEnabled ? 1 : 0),
        ]

        // Distinctness is what gives the table its power: two rows sharing a value would let a
        // getter read the wrong field and still pass.
        XCTAssertEqual(
            Set(seeded.map(\.1)).count, seeded.count,
                       "the seed values must all differ, or a mis-wired getter can pass by accident")

        for (control, expected) in seeded {
            XCTAssertEqual(
                viewModel.developValue(for: control), expected, accuracy: 0.0001,
                "\(control.rawValue) must display the decoder's own seed, not a guessed constant"
            )
        }

        // Tint travels on its own binding, so it needs its own row.
        XCTAssertEqual(
            viewModel.developTintBinding().wrappedValue, caps.asShotTint, accuracy: 0.0001)

        // And the controls that genuinely *do* have a fixed documented default keep it — a blanket
        // "read a seed for everything" would have broken these.
        let fixedDefault: [(DevelopControl, Double)] = [
            (.exposure, 0),
            (.boost, 1),
            (.boostShadow, 1),
            (.extendedDynamicRange, 0),
            (.gamutMapping, 1),
            (.highlightRecovery, 1),
        ]
        for (control, expected) in fixedDefault {
            XCTAssertEqual(viewModel.developValue(for: control), expected)
        }

        // A new `DevelopControl` must arrive with a row in one of the two tables above, not inherit
        // no coverage by omission — the same "silently inherits" guard
        // `RAWCapabilitiesTests.testEveryControlsSliderRangeIsPinned` applies to slider ranges.
        XCTAssertEqual(
            Set(seeded.map(\.0)).union(fixedDefault.map(\.0)), Set(DevelopControl.allCases),
            "every control must be covered by either the per-image seed table or the fixed-default "
            + "table above, or a new control would ship with no seed coverage tested at all"
        )

        // Reading all of that still wrote nothing.
        XCTAssertTrue(viewModel.document.rawDevelop.isNeutral)
    }

    /// Sharpness and local-tone-map sliders have UI headroom above their documented decoder max,
    /// so even a maximum per-image seed is not parked at the track endpoint. That extra UI space
    /// must never be written through to `CIRAWFilter`, whose documented input range remains 0...1.
    func testRawAmountSliderHeadroomDoesNotExceedDecoderRange() async throws {
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(RAWCapabilities.distinctivelySeeded)
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        for control in [DevelopControl.sharpness, .localToneMap] {
            XCTAssertEqual(control.range.upperBound, 1.1)
            viewModel.developBinding(for: control).wrappedValue = 1.05
            let storedValue = control == .sharpness
                ? viewModel.document.rawDevelop.sharpnessAmount
                : viewModel.document.rawDevelop.localToneMapAmount
            XCTAssertEqual(storedValue, 1)
        }
    }

    /// **`lensCorrectionEnabled` is a `Bool`**, so `RAWCapabilities.distinctivelySeeded`'s single
    /// `false` above cannot by itself distinguish "reads the seed" from "returns a constant" — a
    /// getter hardcoded to `false` (the field's own default, and the getter's own tail fallback) would
    /// pass the table above just as happily as a correct one. Only two stubs, one `true` and one
    /// `false`, can pin the getter to the seed rather than to either constant.
    ///
    /// This is not academic: the Leica in `realworldtest/` reports `lensCorrectionEnabled == true`
    /// (`RAWCapabilitiesTests.testProbingARealRAWReportsItsDecodersSeeds`). Under the regression this
    /// guards against, that camera's toggle would show OFF while the decoder already has it ON, and
    /// the user flipping it "on" would write a value into a document that was already effectively on
    /// — no longer neutral, for no visual change at all.
    func testLensCorrectionValueFollowsTheSeedInBothDirections() async throws {
        for seedValue in [true, false] {
            let fake = FakeRenderEngine()
            await fake.setStubbedCapabilities(RAWCapabilities(lensCorrectionEnabled: seedValue))
            let viewModel = makeAppViewModel(engine: fake)
            try await openStandardImage(viewModel)
            try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

            XCTAssertEqual(
                viewModel.developValue(for: .lensCorrection), seedValue ? 1 : 0,
                "lensCorrection must track the decoder's own seed (\(seedValue)), not a hardcoded "
                + "constant"
            )
        }
    }

    // MARK: - Tint

    /// Tint is the one control with no `DevelopControl` case of its own, so nothing in the table
    /// tests reaches it. It gets the same two guarantees as the rest: reading never writes, and what
    /// you set is what you read back.
    func testTheTintBindingRoundTripsAndNeverWritesOnRead() async throws {
        let fake = FakeRenderEngine()
        await fake.setStubbedCapabilities(
            RAWCapabilities(asShotTemperature: 5842.2, asShotTint: 14.04))
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        // Read, repeatedly. `.neutral` is byte-identical to `developRAWNeutral` *because it sets
        // nothing*; a getter that seeded on read would quietly end that and move the derive baseline.
        for _ in 0..<3 {
            XCTAssertEqual(
                viewModel.developTintBinding().wrappedValue, 14.04, accuracy: 0.0001,
                           "an unset tint must display the file's as-shot value")
        }
        XCTAssertNil(viewModel.document.rawDevelop.neutralTint, "reading must not write")
        XCTAssertTrue(viewModel.document.rawDevelop.isNeutral)

        // Write, then read back — through the binding, not the document, so a getter that ignored
        // the stored value and always returned the seed fails here.
        viewModel.developTintBinding().wrappedValue = -87.5
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTint, -87.5)
        XCTAssertEqual(
            viewModel.developTintBinding().wrappedValue, -87.5, accuracy: 0.0001,
                       "a written tint must win over the seed")

        // And the write reaches the renderer.
        try await waitUntil("the tinted render") {
            await fake.previewRequests.contains { $0.document.rawDevelop.neutralTint == -87.5 }
        }
    }

    // MARK: - Toggles take the immediate path

    /// `developBinding` passes `debounced: !control.isToggle`. Nothing exercised the `false` side of
    /// that expression, so a regression to always-debounce — dropping the negation, or the whole
    /// argument — would have gone green while every checkbox in the panel picked up a 60 ms lag.
    ///
    /// Same discriminator as `testAnUndebouncedEditRendersWithoutWaiting`: **sequence, not elapsed
    /// time**. A slider write goes first with a distinct value, then, with no suspension in between,
    /// a toggle write through the same binding. Spinning on `Task.yield()` — scheduling turns, not
    /// wall-clock — hundreds of times still costs a tiny fraction of the 60 ms debounce, so the
    /// toggle's render can only appear if it truly skipped the timer. If the toggle were routed
    /// through the debounce, the loop exhausts and the render never shows.
    func testWritingAToggleThroughTheBindingSkipsTheDebounce() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        // A slider control first — this one *should* wait ~60 ms.
        viewModel.developBinding(for: .exposure).wrappedValue = 0.42
        // ...and immediately a toggle, through the same binding factory.
        XCTAssertTrue(DevelopControl.gamutMapping.isToggle, "this test needs a toggle control")
        viewModel.developBinding(for: .gamutMapping).wrappedValue = 0

        var sawToggle = false
        for _ in 0..<1000 {
            sawToggle = await fake.previewRequests.contains {
                $0.document.rawDevelop.gamutMappingEnabled == false
            }
            if sawToggle { break }
            await Task.yield()
        }
        XCTAssertTrue(
            sawToggle,
            "a toggle written through developBinding must render immediately — developBinding is "
            + "passing debounced: true for a Bool control"
        )

        // The toggle's 0 must have become `false`, not 0.0 in some numeric field.
        XCTAssertEqual(viewModel.document.rawDevelop.gamutMappingEnabled, false)
        // And the slider's debounced edit must not have fired on its own timer in the meantime.
        let soFar = await fake.previewRequests
        XCTAssertFalse(
            soFar.contains {
                $0.document.rawDevelop.exposure == 0.42
                    && $0.document.rawDevelop.gamutMappingEnabled != false
            },
            "the slider's debounce should have been pre-empted, not raced"
        )
    }

    /// The mirror image: a *slider* written through the same binding must still be debounced, or the
    /// test above could be satisfied by making everything immediate.
    func testWritingASliderThroughTheBindingStillDebounces() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        let atRest = await fake.previewRequests.count

        XCTAssertFalse(DevelopControl.exposure.isToggle)
        for step in 1...20 {
            viewModel.developBinding(for: .exposure).wrappedValue = Double(step) / 20.0
        }
        try await waitUntil("the settled render") {
            await fake.previewRequests.contains { $0.document.rawDevelop.exposure == 1.0 }
        }

        let issued = await fake.previewRequests.count - atRest
        XCTAssertLessThan(
            issued, 10,
                          "20 slider ticks issued \(issued) renders — developBinding stopped debouncing")
    }

    func testResettingAControlReturnsItToUnset() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        viewModel.developBinding(for: .exposure).wrappedValue = 2.0
        XCTAssertEqual(viewModel.document.rawDevelop.exposure, 2.0)

        viewModel.resetDevelop(.exposure)
        XCTAssertNil(viewModel.document.rawDevelop.exposure, "reset means unset, not zero")

        viewModel.developBinding(for: .exposure).wrappedValue = 2.0
        viewModel.developBinding(for: .whiteBalance).wrappedValue = 3000
        viewModel.resetAllDevelop()
        XCTAssertTrue(viewModel.document.rawDevelop.isNeutral)
    }

    /// **White balance is one control over two settings.** `resetDevelop(.whiteBalance)` has to clear
    /// `neutralTint` as well as `neutralTemperature`; there is no `.tint` case to reset it through, so
    /// a dropped line would strand the tint set forever with a reset button that appears to work.
    /// Nothing caught that before — `resetAllDevelop` clears both by replacing the whole struct.
    func testResettingWhiteBalanceClearsBothTemperatureAndTint() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        viewModel.developBinding(for: .whiteBalance).wrappedValue = 3200
        viewModel.developTintBinding().wrappedValue = -42
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTemperature, 3200)
        XCTAssertEqual(viewModel.document.rawDevelop.neutralTint, -42)

        viewModel.resetDevelop(.whiteBalance)

        XCTAssertNil(
            viewModel.document.rawDevelop.neutralTemperature, "reset means unset, not zero")
        XCTAssertNil(
            viewModel.document.rawDevelop.neutralTint,
                     "the tint half of white balance has no reset of its own — this one must clear it")
        // Both halves gone means the document is untouched again, which is the observable
        // consequence: a stranded tint would keep it non-neutral and keep the develop stage running.
        XCTAssertTrue(
            viewModel.document.rawDevelop.isNeutral,
                      "resetting the only edited control must return the document to neutral")
    }

    /// As Shot is a decoder reset, not merely a UI readout. A legacy post-render WB node must not
    /// survive it, or the RAW would still be color-cast after its `CIRAWFilter` seed is restored.
    func testAsShotClearsRAWOverridesAndLegacyPostRenderWhiteBalance() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        viewModel.updateDocument { document in
            document.rawDevelop.neutralTemperature = 3200
            document.rawDevelop.neutralTint = 40
            document.adjustments = [
                .temperatureTint(temp: 3200, tint: 40),
                .exposure(ev: 0.5),
            ]
        }

        viewModel.resetDevelop(.whiteBalance)

        XCTAssertNil(viewModel.document.rawDevelop.neutralTemperature)
        XCTAssertNil(viewModel.document.rawDevelop.neutralTint)
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.5)])
    }

    /// End-to-end RAW coverage: clearing the override must expose the *current file's* decoder seed,
    /// not a fixed D65 value. The repository intentionally keeps the camera fixture local, so this
    /// is a RAW-environment gate like the existing CIRAW direction tests.
    func testAsShotRestoresTheActualRAWDecoderSeed() async throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW; see Fixtures.localRAWURL")
        }
        let viewModel = makeAppViewModel(engine: RenderEngine())
        viewModel.openImage(url: rawURL)
        try await waitUntil("RAW image") { viewModel.sourceImage != nil }
        try await waitUntil("RAW capabilities") { viewModel.capabilities.rawCapabilities != nil }
        let seed = try XCTUnwrap(viewModel.capabilities.rawCapabilities)

        viewModel.developBinding(for: .whiteBalance).wrappedValue = 3200
        viewModel.developTintBinding().wrappedValue = -40
        viewModel.resetWhiteBalance()

        XCTAssertNil(viewModel.document.rawDevelop.neutralTemperature)
        XCTAssertNil(viewModel.document.rawDevelop.neutralTint)
        XCTAssertEqual(
            viewModel.developBinding(for: .whiteBalance).wrappedValue,
                       seed.asShotTemperature, accuracy: 0.01)
        XCTAssertEqual(
            viewModel.developTintBinding().wrappedValue,
                       seed.asShotTint, accuracy: 0.01)
    }

    /// Edit state is keyed by the asset, not by the last decoder seed. This exercises the same
    /// direct-open path used when a user steps through two different files without requiring a
    /// licensed RAW fixture in CI.
    func testWhiteBalanceOverridesDoNotTravelBetweenPhotoAssets() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "first.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "second.png", in: tempDirectory)
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)

        viewModel.openImage(url: first)
        try await waitUntil("first image") { viewModel.sourceName == "first.png" }
        viewModel.updateDocument { $0.rawDevelop.neutralTemperature = 3200 }

        viewModel.openImage(url: second)
        try await waitUntil("second image") { viewModel.sourceName == "second.png" }
        XCTAssertNil(
            viewModel.document.rawDevelop.neutralTemperature,
                     "the second asset must start from its own As Shot baseline")

        viewModel.updateDocument { $0.rawDevelop.neutralTemperature = 9000 }
        viewModel.openImage(url: first)
        try await waitUntil("first image again") { viewModel.sourceName == "first.png" }
        XCTAssertEqual(
            viewModel.document.rawDevelop.neutralTemperature, 3200,
                       "returning to the first asset must restore its own white-balance edit")
    }

    /// Reset per control, one at a time, across the whole enum: each returns to neutral on its own.
    /// The single-control test above only exercises `.exposure`, so a `resetDevelop` arm that cleared
    /// the wrong field would survive it.
    func testEveryControlResetsToUnsetOnItsOwn() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("capabilities") { viewModel.capabilities.rawCapabilities != nil }

        for control in DevelopControl.allCases {
            // A value the seed cannot coincide with, so the write genuinely changes the document.
            let written: Double = control.isToggle ? 0 : (control.range.lowerBound + 0.03)
            viewModel.developBinding(for: control).wrappedValue = written
            XCTAssertFalse(
                viewModel.document.rawDevelop.isNeutral,
                           "writing \(control.rawValue) should have left the document non-neutral")

            viewModel.resetDevelop(control)
            XCTAssertTrue(
                viewModel.document.rawDevelop.isNeutral,
                          "resetDevelop(.\(control.rawValue)) left something set — it is clearing "
                          + "the wrong field, or not every field it writes")
        }
    }

    /// A slider gesture is one history entry however many values it passes through, and the value
    /// it ended on belongs to that photo after switching away and back.
    func testOneDevelopGestureIsOneUndoStepAndSurvivesASourceSwitch() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "first.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "second.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.openImage(url: first)
        try await waitUntil("first image") { viewModel.sourceName == "first.png" }

        viewModel.beginPreviewInteraction()
        viewModel.endPreviewInteraction()
        XCTAssertFalse(viewModel.canUndo, "a touch that changes nothing records nothing")

        viewModel.beginPreviewInteraction()
        for value in [0.5, 1.0, 1.5] {
            viewModel.developBinding(for: .exposure).wrappedValue = value
        }
        viewModel.endPreviewInteraction()

        viewModel.undo()
        XCTAssertNil(viewModel.document.rawDevelop.exposure)
        XCTAssertFalse(viewModel.canUndo, "the whole gesture was one step")
        viewModel.redo()
        XCTAssertEqual(viewModel.document.rawDevelop.exposure, 1.5)

        viewModel.openImage(url: second)
        try await waitUntil("second image") { viewModel.sourceName == "second.png" }
        XCTAssertNil(viewModel.document.rawDevelop.exposure)
        viewModel.openImage(url: first)
        try await waitUntil("first image again") { viewModel.sourceName == "first.png" }
        XCTAssertEqual(viewModel.document.rawDevelop.exposure, 1.5)
    }
}
