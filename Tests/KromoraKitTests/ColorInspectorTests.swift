import AppKit
import SwiftUI
import XCTest

@testable import KromoraKit

@MainActor
final class ColorInspectorTests: TempDirectoryTestCase {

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
            width: 32, height: 24, named: "color.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }
    }

    func testColorControlsRoundTripThroughBindingsWithoutDrift() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.colorBinding(for: .vibrance).wrappedValue = 37.5
        viewModel.colorBinding(for: .saturation).wrappedValue = -42.25

        XCTAssertEqual(viewModel.colorValue(for: .vibrance), 37.5, accuracy: 1e-12)
        XCTAssertEqual(viewModel.colorValue(for: .saturation), -42.25, accuracy: 1e-12)
        XCTAssertEqual(viewModel.document.color.vibrance, 37.5, accuracy: 1e-12)
        XCTAssertEqual(viewModel.document.color.saturation, -42.25, accuracy: 1e-12)
    }

    func testCoreColorGestureCreatesOneUndoStep() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.beginPreviewInteraction()
        for value in stride(from: 0.0, through: 50.0, by: 5.0) {
            viewModel.colorBinding(for: .vibrance).wrappedValue = value
        }
        viewModel.endPreviewInteraction()

        XCTAssertEqual(viewModel.colorValue(for: .vibrance), 50)
        viewModel.undo()
        XCTAssertEqual(viewModel.colorValue(for: .vibrance), 0)
        XCTAssertFalse(viewModel.canUndo)
    }

    func testColorAdjustmentDocumentRoundTripPreservesCoreValues() throws {
        let document = EditDocument(
            color: ColorAdjustments(vibrance: 37, saturation: -42),
            adjustments: [
                .temperatureTint(temp: 9100, tint: -24),
            ]
        )

        let reopened = try JSONDecoder().decode(
            EditDocument.self,
            from: JSONEncoder().encode(document)
        )

        XCTAssertEqual(reopened, document)
        XCTAssertEqual(reopened.adjustments, document.adjustments)
        XCTAssertEqual(reopened.color, document.color)
    }

    func testCoreColorValuesFollowTheirPhotoAcrossSourceSwitches() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "color-first.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "color-second.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())

        viewModel.openImage(url: first)
        try await waitUntil("the first image to load") { viewModel.sourceName == "color-first.png" }
        viewModel.colorBinding(for: .vibrance).wrappedValue = 37
        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9100

        viewModel.openImage(url: second)
        try await waitUntil("the second image to load") { viewModel.sourceName == "color-second.png" }
        XCTAssertEqual(viewModel.colorValue(for: .vibrance), 0)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 6500)

        viewModel.openImage(url: first)
        try await waitUntil("the first image to reopen") { viewModel.sourceName == "color-first.png" }
        XCTAssertEqual(viewModel.colorValue(for: .vibrance), 37)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9100)
    }

    func testMixerAndGradingValuesFollowTheirPhotoAcrossSourceSwitches() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "color-mixer-first.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "color-mixer-second.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())

        viewModel.openImage(url: first)
        try await waitUntil("the first image to load") {
            viewModel.sourceName == "color-mixer-first.png"
        }
        viewModel.mixerBinding(for: .blue, control: .hue).wrappedValue = -18
        viewModel.gradingBinding(for: .shadows, control: .saturation).wrappedValue = 42

        viewModel.openImage(url: second)
        try await waitUntil("the second image to load") {
            viewModel.sourceName == "color-mixer-second.png"
        }
        XCTAssertEqual(viewModel.mixerChannelValue(.blue), .neutral)
        XCTAssertEqual(viewModel.gradingWheelValue(.shadows), .neutral)

        viewModel.mixerBinding(for: .red, control: .luminance).wrappedValue = 15
        viewModel.openImage(url: first)
        try await waitUntil("the first image to reopen") {
            viewModel.sourceName == "color-mixer-first.png"
        }
        XCTAssertEqual(viewModel.mixerChannelValue(.blue), ColorMixerChannel(hue: -18))
        XCTAssertEqual(viewModel.mixerChannelValue(.red), .neutral)
        XCTAssertEqual(viewModel.gradingWheelValue(.shadows), ColorGradingWheel(saturation: 42))
    }

    func testMixerAndGradingGestureCreatesOneUndoStep() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        let startingUndoDepth = viewModel.undoDepth

        viewModel.beginPreviewInteraction()
        for value in stride(from: 0.0, through: 40.0, by: 5.0) {
            viewModel.mixerBinding(for: .cyan, control: .saturation).wrappedValue = value
            viewModel.gradingBinding(for: .highlights, control: .hue).wrappedValue = value * 2
        }
        viewModel.endPreviewInteraction()

        XCTAssertEqual(viewModel.mixerChannelValue(.cyan).saturation, 40)
        XCTAssertEqual(viewModel.gradingWheelValue(.highlights).hue, 80)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth + 1)
        viewModel.undo()
        XCTAssertEqual(viewModel.mixerChannelValue(.cyan), .neutral)
        XCTAssertEqual(viewModel.gradingWheelValue(.highlights), .neutral)
    }

    func testCancelledGradingDragRestoresTheDocumentAndRecordsNoUndoStep() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        viewModel.gradingBinding(for: .midtones, control: .saturation).wrappedValue = 20
        let original = viewModel.document
        let startingUndoDepth = viewModel.undoDepth

        viewModel.beginPreviewInteraction()
        viewModel.gradingWheelBinding(for: .midtones).wrappedValue =
            ColorGradingWheel(hue: 210, saturation: 70)
        viewModel.restoreGradingAfterCancelledDrag(from: original)
        viewModel.endPreviewInteraction()

        XCTAssertEqual(viewModel.document.color.grading, original.color.grading)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth)
    }

    func testWhiteBalancePresetsUseTheEditableDocumentAndUndoHistory() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        viewModel.whiteBalanceBinding(for: .tint).wrappedValue = 24

        viewModel.applyWhiteBalancePreset(.tungsten)

        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 3200, accuracy: 0.001)
        XCTAssertEqual(viewModel.adjustmentValue(for: .tint), 0, accuracy: 0.001)
        viewModel.undo()
        XCTAssertEqual(viewModel.adjustmentValue(for: .tint), 24, accuracy: 0.001)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 6500, accuracy: 0.001)

        viewModel.applyWhiteBalancePreset(.asShot)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 6500, accuracy: 0.001)
        XCTAssertEqual(viewModel.adjustmentValue(for: .tint), 0, accuracy: 0.001)
    }

    func testWhiteBalanceSamplingStaysTransientUntilDoneAndUndoesAsOneEdit() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        try await waitUntil("the preview frame to be ready") {
            viewModel.previewSurface.image != nil
                && viewModel.previewSurface.presentationImageExtent != nil
        }
        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9100
        viewModel.endUndoGrouping()
        let startingUndoDepth = viewModel.undoDepth

        viewModel.beginWhiteBalanceSampling()
        viewModel.updateWhiteBalanceSample(
            at: CGPoint(x: 16, y: 12), viewportSize: CGSize(width: 32, height: 24), commit: false)

        XCTAssertTrue(viewModel.whiteBalance.isSampling)
        XCTAssertEqual(viewModel.whiteBalance.samplerPoint, CGPoint(x: 16, y: 12))
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9100, accuracy: 0.001)

        viewModel.commitWhiteBalanceSampling()

        XCTAssertFalse(viewModel.whiteBalance.isSampling)
        XCTAssertNotEqual(viewModel.adjustmentValue(for: .temperature), 9100)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth + 1)
        viewModel.undo()
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9100, accuracy: 0.001)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth)
    }

    func testWhiteBalanceDoneAppliesTheSampleTheLoupeShowsNotTheStoredScreenPoint() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        viewModel.beginWhiteBalanceSampling()
        // A point that no longer lies on the photo stands for one a later zoom or resize moved off
        // the sampled pixels.
        let sample = WhiteBalanceSample(red: 0.7, green: 0.5, blue: 0.3)
        viewModel.whiteBalance.sample = sample
        viewModel.whiteBalance.samplerPoint = CGPoint(x: -500, y: -500)

        viewModel.commitWhiteBalanceSampling()

        let estimate = WhiteBalanceEstimator.correction(
            red: sample.red, green: sample.green, blue: sample.blue)
        // The slider shows photographic Kelvin, the estimator's own axis.
        XCTAssertEqual(
            viewModel.adjustmentValue(for: .temperature), estimate.temperature, accuracy: 0.001)
        XCTAssertFalse(viewModel.whiteBalance.isSampling)
    }

    func testWhiteBalanceSamplingCancelAndUnavailablePointPreserveTheDocument() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9100
        viewModel.endUndoGrouping()
        let startingUndoDepth = viewModel.undoDepth

        viewModel.beginWhiteBalanceSampling()
        viewModel.updateWhiteBalanceSample(
            at: CGPoint(x: 16, y: 12), viewportSize: CGSize(width: 32, height: 24), commit: false)
        viewModel.cancelWhiteBalanceSampling()

        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9100, accuracy: 0.001)
        XCTAssertNil(viewModel.whiteBalance.samplerPoint)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth)

        viewModel.beginWhiteBalanceSampling()
        viewModel.updateWhiteBalanceSample(
            at: CGPoint(x: -1, y: 12), viewportSize: CGSize(width: 32, height: 24), commit: true)

        viewModel.commitWhiteBalanceSampling()

        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9100, accuracy: 0.001)
        XCTAssertEqual(viewModel.undoDepth, startingUndoDepth)
        XCTAssertTrue(viewModel.whiteBalance.isSampling)
    }

    func testWhiteBalanceSamplingIsCancelledWhenTheSourceChanges() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "white-balance-first.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "white-balance-second.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.openImage(url: first)
        try await waitUntil("the first image to load") {
            viewModel.sourceName == "white-balance-first.png"
        }
        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9100
        viewModel.endUndoGrouping()
        viewModel.beginWhiteBalanceSampling()

        viewModel.openImage(url: second)
        try await waitUntil("the second image to load") {
            viewModel.sourceName == "white-balance-second.png"
        }

        XCTAssertFalse(viewModel.whiteBalance.isSampling)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 6500, accuracy: 0.001)
    }

    func testMixerAndGradingBindingsEditOnlyTheirNestedValues() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.mixerBinding(for: .blue, control: .hue).wrappedValue = -18
        viewModel.mixerBinding(for: .blue, control: .luminance).wrappedValue = 23
        viewModel.gradingBinding(for: .shadows, control: .hue).wrappedValue = 220
        viewModel.gradingBinding(for: .shadows, control: .saturation).wrappedValue = 40
        viewModel.gradingGlobalBinding(for: .balance).wrappedValue = -15

        XCTAssertEqual(
            viewModel.mixerChannelValue(.blue), ColorMixerChannel(hue: -18, luminance: 23))
        XCTAssertEqual(viewModel.mixerChannelValue(.red), .neutral)
        XCTAssertEqual(
            viewModel.gradingWheelValue(.shadows), ColorGradingWheel(hue: 220, saturation: 40))
        XCTAssertEqual(viewModel.gradingWheelValue(.highlights), .neutral)
        XCTAssertEqual(viewModel.gradingGlobalValue(for: .balance), -15, accuracy: 1e-12)
    }

    func testSectionResetsPreserveOtherColorSections() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.colorBinding(for: .vibrance).wrappedValue = 25
        viewModel.mixerBinding(for: .green, control: .saturation).wrappedValue = 45
        viewModel.gradingBinding(for: .highlights, control: .saturation).wrappedValue = 35
        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9000
        viewModel.adjustmentBinding(for: .tint).wrappedValue = 18

        viewModel.resetAllMixer()
        viewModel.resetAllGrading()
        viewModel.resetAllColor()

        XCTAssertTrue(viewModel.document.color.isIdentity)
        XCTAssertEqual(viewModel.adjustmentValue(for: .temperature), 9000, accuracy: 1e-12)
        XCTAssertEqual(viewModel.adjustmentValue(for: .tint), 18, accuracy: 1e-12)
        XCTAssertFalse(viewModel.document.adjustments.isEmpty)
    }

    func testColorResetsPreserveLegacyAdjustmentNodes() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)
        let legacyNodes: [AdjustmentNode] = [
            .exposure(ev: 0.8),
            .colorControls(brightness: 0.1, contrast: 1.35, saturation: 0.75),
            .highlightShadow(highlights: 0.65, shadows: 0.3),
            .temperatureTint(temp: 7200, tint: 14),
            .vibrance(amount: 0.25),
        ]

        viewModel.updateDocument {
            $0.adjustments = legacyNodes
            $0.color.vibrance = 35
            $0.color.saturation = -20
        }

        viewModel.resetAllMixer()
        viewModel.resetAllGrading()
        viewModel.resetAllColor()

        XCTAssertEqual(
            viewModel.document.adjustments,
            legacyNodes,
            "resetting supported Color state must not discard hidden legacy adjustment nodes"
        )
    }

    func testRowResetsPreserveSiblingMixerAndGradingValues() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.mixerBinding(for: .red, control: .hue).wrappedValue = 20
        viewModel.mixerBinding(for: .red, control: .saturation).wrappedValue = 45
        viewModel.gradingBinding(for: .midtones, control: .hue).wrappedValue = 120
        viewModel.gradingBinding(for: .midtones, control: .saturation).wrappedValue = 30

        viewModel.resetMixer(.red, .hue)
        viewModel.resetGrading(.midtones, .saturation)

        XCTAssertEqual(viewModel.mixerChannelValue(.red), ColorMixerChannel(saturation: 45))
        XCTAssertEqual(viewModel.gradingWheelValue(.midtones), ColorGradingWheel(hue: 120))
    }

    func testVisualWheelBindingMapsGestureValuesAndUsesInteractivePreview() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }

        viewModel.beginPreviewInteraction()
        let wheel = ColorGradingWheelMapping.wheel(at: .init(x: 0, y: 0.6))
        viewModel.gradingWheelBinding(for: .midtones).wrappedValue = wheel
        viewModel.endPreviewInteraction()

        try await waitUntil("the wheel preview") {
            await fake.previewRequests.contains {
                $0.document.color.grading.midtones == ColorGradingWheel(hue: 90, saturation: 60)
            }
        }
        XCTAssertEqual(viewModel.gradingWheelValue(.midtones), wheel)
        viewModel.resetGrading(.midtones)
        XCTAssertEqual(viewModel.gradingWheelValue(.midtones), .neutral)
    }

    func testRenderedGradingWheelDiscMatchesStoredHueDirections() throws {
        let side = 256
        let hostingView = NSHostingView(
            rootView: ColorGradingWheelDisc()
                .frame(width: CGFloat(side), height: CGFloat(side))
        )
        hostingView.frame = CGRect(x: 0, y: 0, width: side, height: side)
        hostingView.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(
            hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let pixelsPerPointX = Double(bitmap.pixelsWide) / Double(side)
        let pixelsPerPointY = Double(bitmap.pixelsHigh) / Double(side)

        let samples: [(hue: Double, expected: String)] = [
            (0, "red"),
            (120, "green"),
            (180, "cyan"),
            (240, "blue"),
        ]

        for sample in samples {
            let radians = sample.hue * .pi / 180
            let point = ColorGradingWheelPoint(x: cos(radians), y: sin(radians))
            let radius = Double(side) * 0.42
            let x = Int(((Double(side) / 2 + point.x * radius) * pixelsPerPointX).rounded())
            let topOriginY = Int(
                ((Double(side) / 2 - point.y * radius) * pixelsPerPointY).rounded())
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: topOriginY))
                .usingColorSpace(.deviceRGB)
            let red = try XCTUnwrap(color?.redComponent)
            let green = try XCTUnwrap(color?.greenComponent)
            let blue = try XCTUnwrap(color?.blueComponent)

            switch sample.expected {
            case "red":
                XCTAssertGreaterThan(red, green + 0.35)
                XCTAssertGreaterThan(red, blue + 0.35)
            case "green":
                XCTAssertGreaterThan(green, red + 0.35)
                XCTAssertGreaterThan(green, blue + 0.35)
            case "blue":
                XCTAssertGreaterThan(blue, red + 0.35)
                XCTAssertGreaterThan(blue, green + 0.35)
            default:
                XCTAssertLessThan(red, 0.2)
                XCTAssertGreaterThan(green, 0.8)
                XCTAssertGreaterThan(blue, 0.8)
            }
        }

        let greenHandle = ColorGradingWheelMapping.point(
            for: ColorGradingWheel(hue: 120, saturation: 100)
        )
        let greenSample = ColorGradingWheelPoint(
            x: cos(120 * .pi / 180),
            y: sin(120 * .pi / 180)
        )
        XCTAssertEqual(greenHandle.x, greenSample.x, accuracy: 1e-12)
        XCTAssertEqual(greenHandle.y, greenSample.y, accuracy: 1e-12)
    }

    func testColorSliderUsesInteractiveRenderAndSettlesLatestValue() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        try await openStandardImage(viewModel)
        try await waitUntil("the opening render") { await !fake.previewRequests.isEmpty }
        let atRest = await fake.previewRequests.count

        viewModel.beginPreviewInteraction()
        for value in stride(from: 0.0, through: 50.0, by: 5.0) {
            viewModel.colorBinding(for: .vibrance).wrappedValue = value
        }
        viewModel.endPreviewInteraction()

        try await waitUntil("the settled color render") {
            await fake.previewRequests.contains { $0.document.color.vibrance == 50 }
        }
        let issued = await fake.previewRequests.count - atRest
        XCTAssertLessThan(issued, 8, "interactive color edits should be coalesced")
    }

    func testWhiteBalanceResetRestoresBothRowsAsOneNeutralOperation() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openStandardImage(viewModel)

        viewModel.adjustmentBinding(for: .temperature).wrappedValue = 9000
        viewModel.adjustmentBinding(for: .tint).wrappedValue = 22
        XCTAssertTrue(viewModel.hasWhiteBalanceAdjustments)

        viewModel.resetWhiteBalance()

        XCTAssertFalse(viewModel.hasWhiteBalanceAdjustments)
        XCTAssertEqual(
            viewModel.adjustmentValue(for: .temperature), AdjustmentControl.temperature.neutral)
        XCTAssertEqual(viewModel.adjustmentValue(for: .tint), AdjustmentControl.tint.neutral)
    }
}
