import UIKit
import XCTest

/// Tests the same state/policy source compiled into the prototype. These need no device input.
@MainActor
final class StateTests: XCTestCase {
    func testFilteredSelectionAndRestore() {
        let workspace = Workspace()
        workspace.filter = .landscape
        workspace.open(SamplePhoto.all[0])
        XCTAssertEqual(workspace.path, [.review])
        XCTAssertEqual(workspace.reviewIDs, SamplePhoto.all.prefix(2).map(\.id))
        workspace.setExposure(1.25)
        workspace.move(1)
        XCTAssertEqual(workspace.selectedID, SamplePhoto.all[1].id)
        XCTAssertEqual(workspace.edit.exposure, 0)
        XCTAssertFalse(workspace.canMove(1))
        workspace.move(-1)
        XCTAssertEqual(workspace.edit.exposure, 1.25)
        XCTAssertEqual(workspace.gridAnchor, SamplePhoto.all[0].id)

        let restored = Workspace()
        restored.restore(
            id: SamplePhoto.all[1].id, stage: "edit", category: "Landscapes", search: "")
        XCTAssertEqual(restored.path, [.review, .edit])
        XCTAssertEqual(restored.selectedID, SamplePhoto.all[1].id)
        XCTAssertEqual(restored.gridAnchor, restored.selectedID)
        XCTAssertEqual(restored.reviewIDs, workspace.reviewIDs)
    }

    func testExposureGroupingClampAndFineStep() {
        let workspace = Workspace()
        workspace.startExposure()
        workspace.setExposure(0.1)
        workspace.setExposure(0.345)
        workspace.setExposure(1.25)
        workspace.finishExposure()
        XCTAssertEqual(workspace.edit.exposure, 1.25)
        workspace.undo()
        XCTAssertEqual(workspace.edit.exposure, 0)
        XCTAssertFalse(workspace.canUndo)
        workspace.redo()
        XCTAssertEqual(workspace.edit.exposure, 1.25)
        workspace.setExposure(999)
        XCTAssertEqual(workspace.edit.exposure, 5)
        workspace.setExposure(.nan)
        XCTAssertEqual(workspace.edit.exposure, 5)
        workspace.setExposure(-1.234)
        XCTAssertEqual(workspace.edit.exposure, -1.23, accuracy: 0.0001)
    }

    func testCentroidZoomAndResize() {
        let source = CGSize(width: 6000, height: 4000)
        let portrait = CGRect(x: 0, y: 0, width: 380, height: 500)
        let landscape = CGRect(x: 0, y: 0, width: 800, height: 350)
        let start = CGPoint(x: 145, y: 230)
        let end = CGPoint(x: 165, y: 240)
        var viewport = Viewport()
        let anchor = viewport.sourcePoint(at: start, in: portrait, imageSize: source)
        viewport.magnify(by: 2, from: start, to: end, in: portrait, imageSize: source)
        let result = viewport.sourcePoint(at: end, in: portrait, imageSize: source)
        XCTAssertEqual(anchor.x, result.x, accuracy: 0.0001)
        XCTAssertEqual(anchor.y, result.y, accuracy: 0.0001)
        let center = viewport.sourcePoint(
            at: CGPoint(x: landscape.midX, y: landscape.midY), in: landscape, imageSize: source)
        XCTAssertEqual(center.x, viewport.focus.x, accuracy: 0.0001)
        XCTAssertEqual(center.y, viewport.focus.y, accuracy: 0.0001)
        let focusBeforePan = viewport.focus
        viewport.pan(by: CGPoint(x: 30, y: 0), in: landscape, imageSize: source)
        XCTAssertLessThan(viewport.focus.x, focusBeforePan.x)
        XCTAssertEqual(viewport.focus.y, focusBeforePan.y)
        viewport.magnify(by: 0.1, from: end, to: start, in: portrait, imageSize: source)
        XCTAssertEqual(viewport, Viewport())
    }

    func testInputPolicyAndPredictionCancellation() {
        var policy = CanvasInputPolicy(
            editing: true, tool: .mask, compare: .edited, drawingInput: .pencil)
        XCTAssertTrue(policy.acceptsDrawing(.pencil))
        XCTAssertFalse(policy.acceptsDrawing(.direct))
        XCTAssertFalse(policy.acceptsDrawing(.indirectPointer))
        XCTAssertEqual(policy.panMinimumTouches, 1)
        XCTAssertFalse(policy.canReviewSwipe)
        policy.drawingInput = .finger
        XCTAssertTrue(policy.acceptsDrawing(.direct))
        XCTAssertTrue(policy.acceptsDrawing(.pencil))
        XCTAssertFalse(policy.acceptsDrawing(.indirectPointer))
        XCTAssertEqual(policy.panMinimumTouches, 2)
        policy.compare = .original
        XCTAssertFalse(policy.acceptsDrawing(.pencil))
        policy.compare = .edited
        policy.editing = false
        XCTAssertTrue(policy.canReviewSwipe)
        XCTAssertFalse(policy.acceptsDrawing(.direct))

        let first = CGPoint(x: 0.2, y: 0.3)
        let actual = CGPoint(x: 0.3, y: 0.4)
        let prediction = CGPoint(x: 0.4, y: 0.5)
        var buffer = StrokeBuffer()
        buffer.begin(at: first)
        buffer.append(real: [actual], predicted: [prediction])
        XCTAssertEqual(buffer.predictedPoints, [prediction])
        buffer.append(real: [actual], predicted: [])
        XCTAssertTrue(buffer.predictedPoints.isEmpty)
        XCTAssertEqual(buffer.finish().points, [first, actual, actual])
        buffer.begin(at: first)
        buffer.append(real: [], predicted: [prediction])
        buffer.cancel()
        XCTAssertTrue(buffer.finish().points.isEmpty)
        XCTAssertTrue(buffer.predictedPoints.isEmpty)
    }
}
