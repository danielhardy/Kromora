import SwiftUI
import XCTest

@testable import KromoraKit

/// The shared Retouch controls and circles: dial values, selecting, nudging and red eye.
@MainActor
final class RetouchControlsTests: TempDirectoryTestCase {
    func testATouchBecomesADragOnlyPastTheSlop() {
        var stroke = RetouchTouchStroke()
        XCTAssertFalse(stroke.drags(to: .zero))
        stroke.begin(at: CGPoint(x: 10, y: 10))
        XCTAssertFalse(stroke.drags(to: CGPoint(x: 12, y: 12)))
        XCTAssertTrue(stroke.drags(to: CGPoint(x: 20, y: 10)))
        XCTAssertTrue(stroke.drags(to: CGPoint(x: 10, y: 10)), "A drag back is still a drag.")
    }

    // `makeAppViewModel` is a Mac fixture; the touch flow is a UI test.
    #if os(macOS)
    private func openedViewModel(_ name: String) async throws -> AppViewModel {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await open(name, in: viewModel)
        viewModel.retouchWorkflow.setArmed(true)
        return viewModel
    }

    private func open(_ name: String, in viewModel: AppViewModel) async throws {
        let url = try Fixtures.writeGradientPNG(width: 32, height: 24, named: name, in: tempDirectory)
        viewModel.openImage(url: url)
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceImage == nil || viewModel.collection.selectedItem?.displayName != name {
            if Date() > deadline { return XCTFail("timed out opening \(name)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func cloneSpot(at point: CGPoint) -> RetouchSpot {
        RetouchSpot(
            mode: .clone,
            region: RetouchRegion(samples: [BrushSample(point: point)], radius: 0.05),
            source: .manual(offset: CGVector(dx: 0.2, dy: 0)))
    }

    private func geometry(_ state: AppViewModel) -> RetouchCircleGeometry {
        RetouchCircleGeometry(
            sourceSize: state.sourceSize, mapping: GeometryPointMapping(sourceSize: state.sourceSize),
            navigation: CanvasNavigation(), viewportSize: CGSize(width: 320, height: 240),
            backingScale: 1)
    }

    func testSpotValuesEditTheBrushThenTheSelectedSpot() async throws {
        let viewModel = try await openedViewModel("values.png")
        let state = viewModel.retouchInteractionState
        let brushSize = AdjustmentValue.retouch(.size, in: viewModel)
        XCTAssertEqual(brushSize.readout, "6")
        brushSize.value = 25
        XCTAssertEqual(state.radius, 0.05, accuracy: 1e-9)
        XCTAssertTrue(viewModel.document.retouch.spots.isEmpty)

        viewModel.updateDocument { $0.retouch.spots = [self.cloneSpot(at: CGPoint(x: 0.3, y: 0.5))] }
        state.select(viewModel.document.retouch.spots[0].id)
        let feather = AdjustmentValue.retouch(.feather, in: viewModel)
        let undoDepth = viewModel.undoDepth
        var drag = AdjustmentDrag()
        drag.move(feather, to: 60)
        drag.move(feather, to: 80)
        drag.end()
        XCTAssertEqual(viewModel.document.retouch.spots[0].feather, 0.8, accuracy: 1e-9)
        XCTAssertEqual(viewModel.undoDepth, undoDepth + 1)

        drag.move(feather, to: 10)
        drag.cancel()
        XCTAssertEqual(viewModel.document.retouch.spots[0].feather, 0.8, accuracy: 1e-9)

        // A value held over a change of selection writes nothing.
        state.select(nil)
        feather.value = 5
        XCTAssertEqual(viewModel.document.retouch.spots[0].feather, 0.8, accuracy: 1e-9)
    }

    func testSizeScaleGivesSmallSpotsRoom() async throws {
        let viewModel = try await openedViewModel("scale.png")
        let size = AdjustmentValue.retouch(.size, in: viewModel)
        let width: CGFloat = 314
        XCTAssertEqual(size.markerPosition(of: 1, width: width), 7, accuracy: 1e-9)
        XCTAssertEqual(size.markerPosition(of: 32, width: width), 157, accuracy: 1e-9)
        XCTAssertEqual(size.value(atPosition: 157, width: width), 32, accuracy: 1e-9)
    }

    /// VoiceOver and typed entry both reach every whole size, not a fraction of the slider track.
    func testSizeCanBeSetExactlyByAdjustingAndTyping() async throws {
        let viewModel = try await openedViewModel("exact.png")
        let state = viewModel.retouchInteractionState
        let size = AdjustmentValue.retouch(.size, in: viewModel)
        size.adjust(increment: true)
        XCTAssertEqual(size.readout, "7")
        size.adjust(increment: false)
        size.adjust(increment: false)
        XCTAssertEqual(size.readout, "5")
        size.value = try size.entry.parse("93").get()
        XCTAssertEqual(size.readout, "93")
        XCTAssertEqual(state.radius, 93.0 / 500, accuracy: 1e-9)
    }

    /// On iPhone and iPad the editor owns the histogram gate. Retouch leaves the inspector marked
    /// presented, which must not turn histogram work back on.
    func testLeavingRetouchLeavesTheHistogramToItsVisibleSurface() async throws {
        let viewModel = try await openedViewModel("histogram.png")
        viewModel.inspectorState.isHistogramVisible = false
        viewModel.retouchWorkflow.setArmed(false)
        XCTAssertTrue(viewModel.isInspectorPresented)
        XCTAssertFalse(viewModel.admissionInspectorPresented)
    }

    func testTappingSelectsWithoutEditingAndNudgingMoves() async throws {
        let viewModel = try await openedViewModel("select.png")
        let workflow = viewModel.retouchWorkflow
        let spot = RetouchSpot(
            region: RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.3, y: 0.5))], radius: 0.05),
            source: .auto(offset: CGVector(dx: 0.2, dy: 0), rank: 3))
        viewModel.updateDocument { $0.retouch.spots = [spot] }
        let undoDepth = viewModel.undoDepth

        workflow.beginGesture(at: CGPoint(x: 0.31, y: 0.5), hitSlop: 0.05)
        workflow.endGesture()
        XCTAssertEqual(viewModel.retouchInteractionState.selectedSpotID, spot.id)
        XCTAssertEqual(viewModel.document.retouch.spots, [spot], "A tap keeps the chosen source.")
        XCTAssertEqual(viewModel.undoDepth, undoDepth)

        workflow.nudgeSelectedSource(dx: 1, dy: 0)
        XCTAssertEqual(
            viewModel.document.retouch.spots[0].source?.offset.dx ?? 0, 0.2 + 0.005 * 24 / 32,
            accuracy: 1e-9)

        workflow.toggleSelectedVisibility()
        XCTAssertFalse(viewModel.document.retouch.spots[0].isVisible)
        let circle = try XCTUnwrap(
            geometry(viewModel).circles(
                settings: viewModel.document.retouch, state: viewModel.retouchInteractionState).first)
        XCTAssertEqual(circle.name, "Heal spot 1")
        XCTAssertEqual(circle.state, "Hidden, Selected")
        XCTAssertNotNil(circle.sourceCenter)

        // A hidden spot's faint circle can still be picked up to show it again.
        viewModel.retouchInteractionState.select(nil)
        workflow.beginGesture(at: CGPoint(x: 0.3, y: 0.5), hitSlop: 0.05)
        workflow.endGesture()
        XCTAssertEqual(viewModel.retouchInteractionState.selectedSpotID, spot.id)
    }

    func testRedEyeTapAddsSelectsDragsAndDeletes() async throws {
        let viewModel = try await openedViewModel("eyes.png")
        let workflow = viewModel.retouchWorkflow
        let state = viewModel.retouchInteractionState
        workflow.selectTool(.redEye)
        workflow.setEyeKind(.pet)

        workflow.beginGesture(at: CGPoint(x: 0.4, y: 0.4), hitSlop: 0.05)
        XCTAssertTrue(viewModel.document.retouch.eyes.isEmpty, "Nothing is added until release.")
        workflow.endGesture()
        XCTAssertEqual(viewModel.document.retouch.eyes.map(\.kind), [.pet])
        XCTAssertEqual(state.selectedEyeID, viewModel.document.retouch.eyes[0].id)
        XCTAssertTrue(viewModel.document.retouch.spots.isEmpty)

        let undoDepth = viewModel.undoDepth
        workflow.beginGesture(at: CGPoint(x: 0.4, y: 0.4), hitSlop: 0.05)
        workflow.updateGesture(to: CGPoint(x: 0.5, y: 0.45))
        workflow.updateGesture(to: CGPoint(x: 0.6, y: 0.5))
        XCTAssertEqual(viewModel.document.retouch.eyes[0].center.x, 0.4, accuracy: 1e-9)
        workflow.cancelGesture()
        XCTAssertEqual(viewModel.undoDepth, undoDepth, "A cancelled drag writes nothing.")

        workflow.beginGesture(at: CGPoint(x: 0.4, y: 0.4), hitSlop: 0.05)
        workflow.updateGesture(to: CGPoint(x: 0.6, y: 0.5))
        workflow.endGesture()
        XCTAssertEqual(viewModel.document.retouch.eyes.count, 1)
        XCTAssertEqual(viewModel.document.retouch.eyes[0].center.x, 0.6, accuracy: 1e-9)
        XCTAssertEqual(viewModel.undoDepth, undoDepth + 1)

        workflow.nudgeSelectedEye(dx: -1, dy: 0)
        XCTAssertLessThan(viewModel.document.retouch.eyes[0].center.x, 0.6)

        let pupil = AdjustmentValue.retouch(.pupilSize, in: viewModel)
        pupil.value = 80
        XCTAssertEqual(viewModel.document.retouch.eyes[0].pupilSize, 80)
        let width = AdjustmentValue.retouch(.width, in: viewModel)
        width.value = 40
        XCTAssertEqual(viewModel.document.retouch.eyes[0].radiusX, 0.04, accuracy: 1e-9)
        workflow.setEyeKind(.human)
        XCTAssertEqual(viewModel.document.retouch.eyes[0].kind, .human)

        workflow.deleteSelectedItem()
        XCTAssertTrue(viewModel.document.retouch.eyes.isEmpty)
        XCTAssertNil(state.selectedEyeID)
        XCTAssertFalse(AdjustmentValue.retouch(.pupilSize, in: viewModel).isEnabled)
    }

    func testAPhotoChangeDuringAStrokeWritesNothing() async throws {
        let viewModel = try await openedViewModel("first.png")
        let workflow = viewModel.retouchWorkflow
        workflow.beginGesture(at: CGPoint(x: 0.4, y: 0.4))
        workflow.updateGesture(to: CGPoint(x: 0.5, y: 0.5))
        try await open("second.png", in: viewModel)
        workflow.updateGesture(to: CGPoint(x: 0.6, y: 0.6))
        workflow.endGesture()
        XCTAssertTrue(viewModel.document.retouch.spots.isEmpty)
        XCTAssertTrue(viewModel.retouchInteractionState.isArmed)

        workflow.setArmed(false)
        workflow.beginGesture(at: CGPoint(x: 0.4, y: 0.4))
        workflow.endGesture()
        XCTAssertTrue(viewModel.document.retouch.spots.isEmpty, "Leaving Retouch stops painting.")
    }
    #endif
}
