import SwiftUI
import XCTest

@testable import KromoraKit

/// The touch Color tool's swatches, wheels and dial values.
@MainActor
final class ColorToolControlsTests: TempDirectoryTestCase {
    func testPhotoColorPicksTheNearestSwatch() {
        // A mid-strength color at each swatch's own hue picks that swatch.
        for channel in ColorMixerChannelName.allCases {
            let sector = channel.hueCenter * 6
            func component(_ offset: Double) -> Double {
                let k = (offset + sector).truncatingRemainder(dividingBy: 6)
                return 0.8 - 0.56 * max(0, min(k, 4 - k, 1))
            }
            XCTAssertEqual(
                ColorMixerChannelName.nearest(
                    red: component(5), green: component(3), blue: component(1)),
                channel, channel.title)
        }
        XCTAssertEqual(ColorMixerChannelName.nearest(red: 0.8, green: 0.2, blue: 0.22), .red,
                       "hue wraps around red")
        XCTAssertNil(ColorMixerChannelName.nearest(red: 0.5, green: 0.5, blue: 0.51))
        XCTAssertNil(ColorMixerChannelName.nearest(red: 0.01, green: 0, blue: 0))
    }

    // `makeAppViewModel` is a Mac fixture; the touch flow is a UI test.
    #if os(macOS)
    private func openedViewModel(_ name: String) async throws -> AppViewModel {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await open(name, in: viewModel)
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

    func testMixerDialDragSavesTheOldPanelValueAsOneUndoStep() async throws {
        let viewModel = try await openedViewModel("mixer.png")
        let control = AdjustmentValue.mixer(.orange, .saturation, in: viewModel)
        XCTAssertEqual(control.fullTitle, "Orange Saturation")
        var drag = AdjustmentDrag()
        drag.move(control, to: -20)
        drag.move(control, to: -38.4)
        drag.end()

        XCTAssertEqual(viewModel.document.color.mixer.orange, ColorMixerChannel(saturation: -38))
        XCTAssertTrue(control.isChanged)
        XCTAssertEqual(viewModel.undoDepth, 1)

        drag.move(control, to: 50)
        drag.cancel()
        XCTAssertEqual(viewModel.document.color.mixer.orange.saturation, -38)
        XCTAssertEqual(viewModel.undoDepth, 1)

        control.reset()
        XCTAssertTrue(viewModel.document.color.mixer.isIdentity)
    }

    func testGradingDialCoversTheWheelAndSharedValues() async throws {
        let viewModel = try await openedViewModel("grading.png")
        let controls = ColorToolState.GradingItem.allCases.map {
            AdjustmentValue.grading($0, zone: .shadows, in: viewModel)
        }
        XCTAssertEqual(controls.map(\.title), ["Hue", "Saturation", "Blending", "Balance"])
        XCTAssertEqual(controls.map(\.fullTitle),
                       ["Shadows Hue", "Shadows Saturation", "Blending", "Balance"])
        XCTAssertEqual(controls[2].neutral, 50)
        XCTAssertFalse(controls[2].isChanged)

        for (index, value) in [212.0, 40, 70, -15].enumerated() {
            var drag = AdjustmentDrag()
            drag.move(controls[index], to: value)
            drag.end()
        }
        XCTAssertEqual(
            viewModel.document.color.grading,
            ColorGradingAdjustments(
                shadows: ColorGradingWheel(hue: 212, saturation: 40), blending: 70, balance: -15))
        XCTAssertEqual(viewModel.undoDepth, 4)

        controls[0].reset()
        XCTAssertEqual(viewModel.gradingWheelValue(.shadows), ColorGradingWheel(saturation: 40))
        viewModel.resetAllGrading()
        XCTAssertTrue(viewModel.document.color.grading.isIdentity)
    }

    func testControlHeldAcrossAPhotoSwitchWritesToNeitherPhoto() async throws {
        let viewModel = try await openedViewModel("held-a.png")
        let outgoing = AdjustmentValue.mixer(.red, .hue, in: viewModel)
        try await open("held-b.png", in: viewModel)
        outgoing.valueBinding.wrappedValue = 30
        XCTAssertEqual(viewModel.document, EditDocument())
    }

    func testMixerAndGradingEditorsFitTheSidePanel() async throws {
        let viewModel = try await openedViewModel("panel.png")
        let state = ColorToolState()
        for view in [
            AnyView(ColorMixerEditor(viewModel: viewModel, state: state, wraps: true)),
            AnyView(ColorGradingEditor(
                viewModel: viewModel, state: state, wheelDiameter: 84, isNarrow: true)),
        ] {
            let host = NSHostingView(rootView: view.frame(width: 276))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 276, accuracy: 0.5)
            XCTAssertGreaterThan(host.fittingSize.height, 150)
        }
    }
    #endif
}
