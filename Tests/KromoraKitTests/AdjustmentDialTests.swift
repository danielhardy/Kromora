import SwiftUI
import XCTest
@testable import KromoraKit

@MainActor
final class AdjustmentDialTests: TempDirectoryTestCase {
    func testFixedRangePositionMappingAndNeutralSnap() {
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 0, width: 200, in: -5...5, neutral: 0), -5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 200, width: 200, in: -5...5, neutral: 0), 5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 98, width: 200, in: -5...5, neutral: 0), 0
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 120, width: 200, in: -5...5, neutral: 0), 1
        )
    }

    func testZeroWidthMapsToNeutralAndPositionIsClamped() {
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 10, width: 0, in: -5...5, neutral: 0), 0
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: -10, width: 100, in: -5...5, neutral: 0), -5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 110, width: 100, in: -5...5, neutral: 0), 5
        )
    }

    func testExistingControlListsSupplyRangeNeutralAndTitles() {
        XCTAssertEqual(LightControl.allCases.map(\.title),
                       ["Exposure", "Contrast", "Highlights", "Shadows", "Whites", "Blacks"])
        XCTAssertTrue(LightControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
        XCTAssertTrue(ColorGlobalControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
        XCTAssertTrue(EffectsControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
    }

    #if os(macOS)
    func testSharedEditorDialListsFollowTheExistingAdjustmentModels() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())

        XCTAssertEqual(AdjustmentValue.lightControls(in: viewModel).map(\.id), [
            "light.exposure", "light.contrast", "light.highlights", "light.shadows",
            "light.whites", "light.blacks",
        ])
        XCTAssertEqual(AdjustmentValue.colorControls(in: viewModel).map(\.title), [
            "Temperature", "Tint", "Vibrance", "Saturation",
        ])
        XCTAssertEqual(AdjustmentValue.effectsControls(in: viewModel).map(\.title), [
            "Texture", "Clarity", "Dehaze",
        ])
        XCTAssertTrue(AdjustmentValue.lightControls(in: viewModel).allSatisfy {
            $0.range.contains($0.neutral) && $0.value == $0.neutral
        })
    }
    #endif

    #if os(macOS)
    func testTemperatureDialUsesTheKelvinScaleAndCancelRestoresTheDocument() async throws {
        let viewModel = try await openedViewModel("temperature.png")
        let original = viewModel.document
        let control = AdjustmentValue.whiteBalance(.temperature, in: viewModel)
        let scale = try XCTUnwrap(control.temperatureScale)

        XCTAssertEqual(control.neutral, 6500)
        XCTAssertEqual(
            control.value(atPosition: control.markerPosition(of: 6500, width: 400), width: 400),
            6500)
        XCTAssertEqual(
            control.markerPosition(of: 4000, width: 400),
            AdjustmentDialMapping.position(
                of: scale.sliderPosition(for: 4000), width: 400,
                in: TemperatureSliderMapping.sliderRange),
            accuracy: 0.001)

        var drag = AdjustmentDrag()
        drag.move(control, to: 4000)
        XCTAssertEqual(AdjustmentValue.whiteBalance(.temperature, in: viewModel).value, 4000)
        drag.cancel()
        XCTAssertEqual(viewModel.document, original)
    }
    #endif

    func testTypedEntryRejectsOutOfRangeAndLeavesUnchangedInputAlone() {
        let entry = SliderValueEntry(range: -5...5, fractionDigits: 2)
        XCTAssertEqual(entry.change(from: "5.1", startingText: "0", current: 0),
                       .failure(.outOfRange(lower: "-5", upper: "5")))
        XCTAssertEqual(entry.change(from: "0", startingText: "0", current: 0), .success(nil))
        XCTAssertEqual(entry.change(from: "2.5", startingText: "0", current: 0), .success(2.5))
    }

    func testMarkerAndFingerShareOneMapping() {
        for range in [-100.0...100.0, 0.0...100.0] {
            for value in [range.lowerBound, 25, range.upperBound] {
                let x = AdjustmentDialMapping.position(of: value, width: 358, in: range)
                XCTAssertEqual(
                    AdjustmentDialMapping.value(atPosition: x, width: 358, in: range, neutral: 0),
                    value, accuracy: 1e-9)
            }
        }
    }

    func testWheelIsOneToOneAtTheCenterCompressesTowardTheEdgesAndFillsTheWidth() {
        let wheel = AdjustmentWheel(width: 358)
        XCTAssertEqual(wheel.screenPosition(ofOffset: 0), 179)
        XCTAssertEqual(wheel.screenPosition(ofOffset: 1), 180, accuracy: 1e-3)
        XCTAssertEqual(wheel.screenPosition(ofOffset: -wheel.reach), 0, accuracy: 1e-9)
        XCTAssertEqual(wheel.screenPosition(ofOffset: wheel.reach), 358, accuracy: 1e-9)
        let edge = wheel.screenPosition(ofOffset: wheel.reach)
            - wheel.screenPosition(ofOffset: wheel.reach - 8)
        XCTAssertLessThan(edge, 6)
        XCTAssertEqual(wheel.tickCoordinate(ofStripPosition: AdjustmentDialMapping.inset), 0)
        XCTAssertEqual(
            wheel.tickCoordinate(ofStripPosition: 358 - AdjustmentDialMapping.inset),
            CGFloat(wheel.lastTick))
    }

    // 214 wide puts a tick every 8 points, which is every 8 units on a -100...100 dial.
    func testAClickFollowsEachTickNeutralAndRangeEndTheFingerPasses() {
        let control = dialValue(range: -100...100, neutral: 0)
        func click(_ old: Double, _ new: Double) -> AdjustmentClick? {
            var clicks = AdjustmentClicks()
            return clicks.click(for: control, from: old, to: new, width: 214, at: 0)
        }
        // Ticks sit at 4, 12, 20 and so on.
        XCTAssertNil(click(5, 11), "between ticks")
        XCTAssertEqual(click(11, 13), .tick)
        XCTAssertEqual(click(11, 12), .tick, "arriving on a tick")
        XCTAssertNil(click(12, 13), "leaving it again")
        XCTAssertEqual(click(13, 11), .tick)
        XCTAssertNil(click(12, 12))
        XCTAssertEqual(click(3, 0), .neutral)
        XCTAssertEqual(click(-30, 30), .neutral, "jumped without snapping")
        XCTAssertNil(click(0, 1), "leaving neutral")
        XCTAssertEqual(click(90, 100), .end)
        XCTAssertEqual(click(-90, -100), .end)
        XCTAssertNil(click(100, 100), "pushing past the end")
    }

    func testFastMovementThinsTickClicksButNeverDropsNeutralOrTheEnds() {
        let control = dialValue(range: -100...100, neutral: 0)
        var clicks = AdjustmentClicks()
        func click(_ old: Double, _ new: Double, at time: TimeInterval) -> AdjustmentClick? {
            clicks.click(for: control, from: old, to: new, width: 214, at: time)
        }
        XCTAssertEqual(click(-60, -50, at: 0), .tick)
        XCTAssertNil(click(-50, -40, at: 0.01))
        XCTAssertNil(click(-40, -30, at: 0.04))
        XCTAssertEqual(click(-30, -20, at: 0.06), .tick)
        XCTAssertEqual(click(-20, 20, at: 0.061), .neutral)
        XCTAssertEqual(click(20, 100, at: 0.062), .end)
        XCTAssertNil(click(100, 80, at: 0.07), "a tick just after an end click is thinned")
    }

    func testDragIsRelativeToTheStartingValueAndClampsAtBothEnds() {
        // 214 wide leaves 200 points between the insets.
        let width: CGFloat = 214
        let control = dialValue(range: -100...100, neutral: 0)
        XCTAssertEqual(control.value(draggedBy: 0, from: 40, width: width), 40, accuracy: 1e-9)
        XCTAssertEqual(control.value(draggedBy: 20, from: 40, width: width), 60, accuracy: 1e-9)
        XCTAssertEqual(control.value(draggedBy: -20, from: 40, width: width), 20, accuracy: 1e-9)
        XCTAssertEqual(control.value(draggedBy: 200, from: -100, width: width), 100, accuracy: 1e-9)
        XCTAssertEqual(control.value(draggedBy: 500, from: 40, width: width), 100)
        XCTAssertEqual(control.value(draggedBy: -500, from: 40, width: width), -100)
        XCTAssertEqual(control.value(draggedBy: -38, from: 40, width: width), 0, "snaps to neutral")
    }

    func testRelativeDragFollowsTheKelvinAndSquareRootScales() {
        let width: CGFloat = 214
        let kelvin = TemperatureSliderMapping(kelvinRange: 2000...50000)
        let temperature = dialValue(range: 2000...50000, neutral: 6500, temperatureScale: kelvin)
        XCTAssertEqual(
            temperature.value(draggedBy: 20, from: 4000, width: width),
            kelvin.kelvinValue(for: kelvin.sliderPosition(for: 4000)
                + 0.1 * (TemperatureSliderMapping.sliderRange.upperBound
                    - TemperatureSliderMapping.sliderRange.lowerBound)),
            accuracy: 1e-6)

        var size = dialValue(range: 0...100, neutral: 0)
        size.isSquareRootScale = true
        // Halfway along the scale is a quarter of the range.
        XCTAssertEqual(size.value(draggedBy: 100, from: 0, width: width), 25, accuracy: 1e-9)
        XCTAssertEqual(size.value(draggedBy: 100, from: 25, width: width), 100, accuracy: 1e-9)
    }

    func testDragMovesFromTheValueItStartedOnUntilItEnds() {
        final class Box { var value = 40.0 }
        let box = Box()
        let control = dialValue(
            range: -100...100, neutral: 0,
            value: Binding(get: { box.value }, set: { box.value = $0 }))
        var drag = AdjustmentDrag()

        drag.move(control, by: 20, width: 214)
        XCTAssertEqual(box.value, 60)
        // Travel is measured from the start, so it does not accumulate.
        drag.move(control, by: 20, width: 214)
        XCTAssertEqual(box.value, 60)
        XCTAssertTrue(drag.move(control, by: -40, width: 214), "reaching neutral")
        XCTAssertEqual(box.value, 0)
        drag.end()

        drag.move(control, by: -10, width: 214)
        XCTAssertEqual(box.value, -10, "the next drag starts from where the last one ended")
    }

    private func dialValue(
        range: ClosedRange<Double>, neutral: Double,
        temperatureScale: TemperatureSliderMapping? = nil,
        value: Binding<Double> = .constant(0)
    ) -> AdjustmentValue {
        AdjustmentValue(
            id: "test", title: "Test", range: range, neutral: neutral,
            temperatureScale: temperatureScale, value: value, reset: {}, beginInteraction: {},
            endInteraction: {}, captureRestore: { {} })
    }

    // `makeAppViewModel` is a Mac fixture; `MobileDocumentOwnershipTests` drives a drag on iOS.
    #if os(macOS)
    func testOneDragIsOneUndoStepAndReportsReachingNeutralOnce() async throws {
        let viewModel = try await openedViewModel("drag.png")
        let control = AdjustmentValue.light(.contrast, in: viewModel)
        var drag = AdjustmentDrag()

        XCTAssertFalse(drag.move(control, to: 12.4))
        XCTAssertTrue(viewModel.isPreviewInteractionActive)
        XCTAssertEqual(viewModel.document.light.contrast, 12, "saved at the readout's precision")
        XCTAssertEqual(control.readout, "+12")
        XCTAssertTrue(drag.move(control, to: 0))
        XCTAssertFalse(drag.move(control, to: 0))
        drag.move(control, to: -30)
        drag.end()

        XCTAssertEqual(viewModel.document.light.contrast, -30)
        XCTAssertFalse(viewModel.isPreviewInteractionActive)
        XCTAssertEqual(viewModel.undoDepth, 1)
    }

    func testCancelledDragRestoresTheStartingValueWithoutAnUndoStep() async throws {
        let viewModel = try await openedViewModel("cancel.png")
        viewModel.updateDocument {
            $0.light.exposure = 0.5
            $0.color.saturation = 10
            $0.effects.clarity = 20
        }
        let before = viewModel.document
        let depth = viewModel.undoDepth

        for control in [
            AdjustmentValue.light(.exposure, in: viewModel),
            AdjustmentValue.color(.saturation, in: viewModel),
            AdjustmentValue.effects(.clarity, in: viewModel),
        ] {
            var drag = AdjustmentDrag()
            drag.move(control, to: -2)
            XCTAssertNotEqual(viewModel.document, before)
            drag.cancel()
            XCTAssertFalse(drag.isActive)
            XCTAssertEqual(viewModel.document, before, control.title)
        }
        XCTAssertFalse(viewModel.isPreviewInteractionActive)
        XCTAssertEqual(viewModel.undoDepth, depth)
    }

    func testResetAndVoiceOverAdjustmentsAreOneUndoStepEach() async throws {
        let viewModel = try await openedViewModel("voiceover.png")
        let control = AdjustmentValue.light(.contrast, in: viewModel)

        control.adjust(increment: true)
        XCTAssertEqual(viewModel.document.light.contrast, 2)
        XCTAssertEqual(viewModel.undoDepth, 1)
        control.reset()
        XCTAssertEqual(viewModel.document.light.contrast, 0)
        XCTAssertEqual(viewModel.undoDepth, 2)

        viewModel.updateDocument { $0.light.contrast = 1 }
        control.adjust(increment: false)
        XCTAssertEqual(viewModel.document.light.contrast, 0, "a step stops on neutral")
        XCTAssertFalse(viewModel.isPreviewInteractionActive)
    }

    func testDragHeldAcrossAPhotoSwitchWritesToNeitherPhoto() async throws {
        let viewModel = try await openedViewModel("held-a.png")
        let outgoing = AdjustmentValue.light(.exposure, in: viewModel)
        var drag = AdjustmentDrag()
        drag.move(outgoing, to: 0.5)
        let sourceA = try XCTUnwrap(viewModel.activeAssetID)

        try await open("held-b.png", in: viewModel)
        let incoming = AdjustmentValue.light(.exposure, in: viewModel)
        XCTAssertNotEqual(incoming.identity, outgoing.identity)
        drag.move(outgoing, to: 1.5)
        drag.move(incoming, to: 2)
        drag.end()

        XCTAssertEqual(viewModel.document, EditDocument())
        XCTAssertEqual(viewModel.editedThumbnailDocument(for: sourceA)?.light.exposure, 0.5)
        XCTAssertFalse(viewModel.isPreviewInteractionActive)

        // The next drag belongs to the new photo and is one step of its own.
        drag.move(incoming, to: 1)
        drag.move(incoming, to: 1.25)
        drag.end()
        XCTAssertEqual(viewModel.document.light.exposure, 1.25)
        XCTAssertEqual(viewModel.undoDepth, 1)
    }

    #endif

    func testRampDropsTheSideANeutralAtTheEndDoesNotHave() {
        let style = SliderTrackStyle.temperature
        XCTAssertEqual(style.rampStops(neutralFraction: 0).map(\.location), [0, 1])
        XCTAssertEqual(style.rampStops(neutralFraction: 0.25).map(\.location), [0, 0.25, 1])
        XCTAssertTrue(SliderTrackStyle.neutral.rampStops(neutralFraction: 0.5).isEmpty)
    }

    func testHueRampSpansTheChannelAndWrapsRed() {
        let stops = SliderTrackStyle.localizedHue(center: 0, halfSpan: 0.1)
            .gradientStops(neutralFraction: 0.5)
        XCTAssertEqual(stops.map(\.location), [0, 0.25, 0.5, 0.75, 1])
        XCTAssertEqual(stops.first?.color, Color(hue: 0.9, saturation: 0.9, brightness: 0.92))
        XCTAssertEqual(stops.last?.color, Color(hue: 0.1, saturation: 0.9, brightness: 0.92))
    }

    #if os(macOS)
    private func openedViewModel(_ name: String) async throws -> AppViewModel {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        addTeardownBlock { await viewModel.shutdown() }
        try await open(name, in: viewModel)
        return viewModel
    }

    private func open(_ name: String, in viewModel: AppViewModel) async throws {
        let url = try Fixtures.writeGradientPNG(width: 32, height: 24, named: name, in: tempDirectory)
        let previous = viewModel.activeAssetID
        viewModel.openImage(url: url)
        let deadline = Date().addingTimeInterval(20)
        while viewModel.activeAssetID == previous || viewModel.sourceImage == nil {
            guard Date() < deadline else { return XCTFail("\(name) did not open") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    #endif
}
