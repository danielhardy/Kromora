#if os(macOS)
    import AppKit
#endif
import SwiftUI
import XCTest
@testable import KromoraKit

/// The curve rules the Mac inspector and the touch curve share, and the touch curve's values.
@MainActor
final class ToneCurveEditingTests: TempDirectoryTestCase {
    func testPanelStateSelectsAnInteriorPointAndForgetsItOnAnotherChannel() {
        let state = ToneCurvePanelState()
        XCTAssertEqual(state.selectedPointIndex(count: 2), 0)
        XCTAssertEqual(state.selectedPointIndex(count: 4), 1)
        state.pointIndex = 3
        XCTAssertEqual(state.selectedPointIndex(count: 3), 2)
        state.channel = .red
        XCTAssertNil(state.pointIndex)
    }

    // Portable suites cannot build an `AppViewModel`; see `makeAppViewModel`.
#if os(macOS)
    private let plot = CGSize(width: 200, height: 200)

    private func makeModel() -> AppViewModel { makeAppViewModel(engine: FakeRenderEngine()) }

    /// Dial values only write to the photo they were made for, so they need one open.
    private func makeModelWithPhoto() async throws -> AppViewModel {
        let url = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "curve-\(UUID().uuidString).png", in: tempDirectory)
        let model = makeModel()
        model.openImage(url: url)
        try await waitUntil { model.activeAssetID != nil && model.sourceImage != nil }
        return model
    }

    private func points(_ model: AppViewModel, _ channel: ToneCurveChannel = .master)
        -> [LightCurvePoint]
    {
        model.document.light.toneCurve(for: channel).points
    }

    private func drag(
        _ drag: inout ToneCurveDrag, to input: Double, _ output: Double,
        moved: Bool, channel: ToneCurveChannel = .master, in model: AppViewModel
    ) {
        drag.update(
            at: CGPoint(x: input * plot.width, y: (1 - output) * plot.height),
            translation: moved ? CGSize(width: 1, height: 1) : .zero, plotSize: plot,
            channel: channel, hitRadius: 22, in: model)
    }

    private func assertOneUndoStep(
        _ model: AppViewModel, restores original: EditDocument,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertNotEqual(model.document, original, file: file, line: line)
        model.undo()
        XCTAssertEqual(model.document, original, file: file, line: line)
        XCTAssertFalse(model.canUndo, file: file, line: line)
    }

    func testPressOnTheCurveAddsAndMovesAPointInOneUndoStepPerChannel() {
        for channel in ToneCurveChannel.allCases {
            let model = makeModel()
            let original = model.document
            var press = ToneCurveDrag()

            drag(&press, to: 0.5, 0.5, moved: false, channel: channel, in: model)
            drag(&press, to: 0.5, 0.7, moved: true, channel: channel, in: model)
            drag(&press, to: 0.55, 0.75, moved: true, channel: channel, in: model)
            press.end(in: model)

            XCTAssertEqual(points(model, channel).count, 3, "\(channel)")
            XCTAssertEqual(points(model, channel)[1].input, 0.55, accuracy: 1e-9)
            XCTAssertEqual(points(model, channel)[1].output, 0.75, accuracy: 1e-9)
            assertOneUndoStep(model, restores: original)
        }
    }

    func testPressAwayFromTheCurveWritesNothing() {
        let model = makeModel()
        let original = model.document
        var press = ToneCurveDrag()

        drag(&press, to: 0.2, 0.8, moved: false, in: model)
        drag(&press, to: 0.5, 0.5, moved: true, in: model)
        press.end(in: model)

        XCTAssertEqual(model.document, original)
        XCTAssertFalse(model.canUndo)
    }

    func testCancelledDragRestoresTheCurveAndRecordsNothing() {
        let model = makeModel()
        let original = model.document
        var press = ToneCurveDrag()

        drag(&press, to: 0.5, 0.5, moved: false, in: model)
        drag(&press, to: 0.5, 0.8, moved: true, in: model)
        press.cancel(in: model)

        XCTAssertEqual(model.document, original)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(press.isActive)
    }

    func testDeleteAndDoubleTapRules() {
        let model = makeModel()
        model.updateDocument {
            $0.light.toneCurve = LightToneCurve(points: [
                LightCurvePoint(input: 0.1, output: 0.2),
                LightCurvePoint(input: 0.5, output: 0.6),
                LightCurvePoint(input: 1, output: 1),
            ], preserveEndpointPositions: true)
        }
        let edited = model.document

        model.resetOrDeleteToneCurvePoint(points(model)[0], channel: .master)
        XCTAssertEqual(points(model)[0], LightCurvePoint(input: 0, output: 0))
        model.undo()
        XCTAssertEqual(model.document, edited)

        model.resetOrDeleteToneCurvePoint(points(model)[1], channel: .master)
        XCTAssertEqual(points(model).count, 2)
        model.undo()
        XCTAssertEqual(model.document, edited)
    }

    func testRegionAmountDialSplitHandleAndResetsAreEachOneUndoStep() async throws {
        for region in ToneCurveRegion.allCases {
            let model = try await makeModelWithPhoto()
            var original = model.document
            var hold = AdjustmentDrag()

            let amount = AdjustmentValue.toneRegion(region, in: model)
            hold.move(amount, to: 20)
            hold.move(amount, to: 45)
            hold.end()
            XCTAssertEqual(model.document.light.parametricCurve[keyPath: region.amountKeyPath], 45)
            assertOneUndoStep(model, restores: original)

            model.redo()
            original = model.document
            model.resetToneRegionAmount(region)
            XCTAssertTrue(model.document.light.parametricCurve.isIdentity)
            model.undo()
            XCTAssertEqual(model.document, original)

            let fresh = try await makeModelWithPhoto()
            let start = fresh.document
            let split = AdjustmentValue.toneSplit(region, in: fresh)
            let moved = split.value + 0.05
            hold.move(split, to: moved)
            hold.end()
            XCTAssertEqual(split.value, moved, accuracy: 0.001, "\(region)")
            let movedDocument = fresh.document
            fresh.resetToneRegionSplit(region)
            XCTAssertEqual(split.value, split.neutral, accuracy: 1e-9)
            fresh.undo()
            XCTAssertEqual(fresh.document, movedDocument)
            assertOneUndoStep(fresh, restores: start)
        }
    }

    func testSplitsStayInOrder() {
        let model = makeModel()
        model.toneRegionSplitBinding(.shadows).wrappedValue = 0.9
        let curve = model.document.light.parametricCurve
        XCTAssertEqual(curve.shadowSplit, curve.darkSplit - ToneCurveRegion.splitGap, accuracy: 1e-9)
    }

    func testPointDialsKeepNeighborsAndUndoAsOneStep() async throws {
        let model = try await makeModelWithPhoto()
        model.addToneCurvePoint(input: 0.5)
        let original = model.document
        var hold = AdjustmentDrag()

        let output = AdjustmentValue.tonePoint(at: 1, isInput: false, channel: .master, in: model)
        hold.move(output, to: 0.6)
        hold.move(output, to: 0.7)
        hold.end()
        XCTAssertEqual(points(model)[1].output, 0.7, accuracy: 1e-9)
        model.undo()
        XCTAssertEqual(model.document, original)

        let input = AdjustmentValue.tonePoint(at: 1, isInput: true, channel: .master, in: model)
        hold.move(input, to: 1)
        hold.cancel()
        XCTAssertEqual(model.document, original)
        XCTAssertEqual(
            ToneCurveEditing.range(forPointAt: 1, isInput: true, in: model.document.light.toneCurve),
            0.001...0.999)
    }

    func testSharedCurveViewsLayOutInBothWidthsAndModes() {
        let model = makeModel()
        let state = ToneCurvePanelState()
        for showsRegions in [false, true] {
            state.showsRegions = showsRegions
            for wraps in [false, true] {
                let hosting = NSHostingView(rootView: VStack {
                    ToneCurveGraph(viewModel: model, state: state).frame(height: 220)
                    ToneCurveControls(viewModel: model, state: state, wraps: wraps)
                }.frame(width: wraps ? 276 : 390))
                hosting.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(hosting.fittingSize.height, 300)
                XCTAssertEqual(hosting.fittingSize.width, wraps ? 276 : 390, accuracy: 1)
            }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() >= deadline { return XCTFail("timed out waiting for the photo to open") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
#endif
}
