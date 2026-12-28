import SwiftUI
import XCTest

@testable import KromoraKit

/// The touch Looks picker's intensity and the shared crop dial, ratios and frame adjustments.
@MainActor
final class LookCropControlsTests: TempDirectoryTestCase {
    func testFrameAdjustmentsKeepTheShapeAndStayInsideThePhoto() {
        let frame = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.2)
        XCTAssertEqual(CropFrameAdjustment.moveRight.applied(to: frame).minX, 0.25, accuracy: 1e-9)
        // The origin is at the bottom left, so up raises y.
        XCTAssertEqual(CropFrameAdjustment.moveUp.applied(to: frame).minY, 0.35, accuracy: 1e-9)
        let larger = CropFrameAdjustment.enlarge.applied(to: frame)
        XCTAssertEqual(larger.width / larger.height, 2, accuracy: 1e-9)
        XCTAssertEqual(larger.midX, frame.midX, accuracy: 1e-9)

        var full = CropAdjustments.unitRect
        for adjustment in [CropFrameAdjustment.moveLeft, .moveDown, .enlarge] {
            full = adjustment.applied(to: full)
        }
        XCTAssertEqual(full, CropAdjustments.unitRect)

        var small = frame
        for _ in 0..<60 { small = CropFrameAdjustment.shrink.applied(to: small) }
        XCTAssertEqual(small.height, CropFrameAdjustment.minimumSide, accuracy: 1e-9)
        XCTAssertEqual(small.width / small.height, 2, accuracy: 1e-9)
    }

    func testOrientationResolvesFromTheFrameTheRatioMakes() {
        let portrait = CGSize(width: 300, height: 400)
        XCTAssertEqual(
            CropAspectRatioOrientation.automatic.resolved(for: .fourToFive, imageSize: portrait),
            .portrait)
        XCTAssertEqual(
            CropAspectRatioOrientation.landscape.resolved(for: .fourToFive, imageSize: portrait),
            .landscape)
        XCTAssertEqual(Set(CropControls.ratios), Set(CropAspectRatio.allCases))
    }

    // `makeAppViewModel` is a Mac fixture; the touch flow is a UI test.
    #if os(macOS)
    private func openedViewModel(_ name: String) async throws -> AppViewModel {
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: name, in: tempDirectory)
        viewModel.openImage(url: url)
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceImage == nil {
            if Date() > deadline { XCTFail("timed out opening \(name)"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return viewModel
    }

    private func importedLook(into viewModel: AppViewModel) async throws -> CubeLUT {
        let folder = tempDirectory.appendingPathComponent("looks", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Mine.cube", in: folder)
        viewModel.library.setFolder(folder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(viewModel.library.myLooks.first { $0.name == "Mine" })
    }

    func testIntensityDialIsOneUndoStepAndNeedsALook() async throws {
        let viewModel = try await openedViewModel("intensity.png")
        XCTAssertFalse(AdjustmentValue.lookIntensity(in: viewModel).isEnabled)
        XCTAssertEqual(AdjustmentValue.lookIntensity(in: viewModel).title, "Original")

        let look = try await importedLook(into: viewModel)
        viewModel.selectLook(id: look.lutID)
        let depth = viewModel.undoDepth
        let control = AdjustmentValue.lookIntensity(in: viewModel)
        XCTAssertTrue(control.isEnabled)
        XCTAssertEqual(control.title, "Mine")
        XCTAssertEqual(control.readout, "100%")
        var drag = AdjustmentDrag()
        drag.move(control, to: 60)
        drag.move(control, to: 45)
        drag.end()
        XCTAssertEqual(viewModel.lookIntensity, 0.45, accuracy: 1e-9)
        XCTAssertEqual(viewModel.undoDepth, depth + 1)

        drag.move(control, to: 10)
        drag.cancel()
        XCTAssertEqual(viewModel.lookIntensity, 0.45, accuracy: 1e-9)

        control.reset()
        XCTAssertEqual(viewModel.lookIntensity, 1, accuracy: 1e-9)
        XCTAssertEqual(viewModel.selectedLookID, look.lutID)
    }

    func testPickerListsStarterLooksBeforeImportedOnesAndRemovalUnlists() async throws {
        let suite = "look-picker-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = LUTLibrary(
            preferences: preferences,
            userLookFolderURL: tempDirectory.appendingPathComponent("managed"),
            includeBundled: true)
        _ = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Mine.cube", in: tempDirectory)
        library.setFolder(tempDirectory)
        while library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        let mine = try XCTUnwrap(library.myLooks.first { $0.name == "Mine" })

        XCTAssertEqual(LookPickerContents.looks(in: library).first?.source, .bundled)
        XCTAssertEqual(LookPickerContents.looks(in: library).last, mine)
        library.removeLookFromLibrary(mine.lutID)
        XCTAssertFalse(LookPickerContents.looks(in: library).contains(mine))
    }

    func testCropDialWritesTheDraftAndDoneIsOneUndoStep() async throws {
        let viewModel = try await openedViewModel("crop.png")
        viewModel.beginCrop()
        let straighten = AdjustmentValue.crop(.straighten, in: viewModel)
        XCTAssertEqual(straighten.readout, "0.0°")
        // Half a degree off level is reachable by drag.
        let width: CGFloat = 360
        XCTAssertNotEqual(
            straighten.value(atPosition: straighten.markerPosition(of: 0.5, width: width),
                             width: width), 0)
        var drag = AdjustmentDrag()
        drag.move(straighten, to: 3.24)
        drag.end()
        let vertical = AdjustmentValue.crop(.vertical, in: viewModel)
        vertical.valueBinding.wrappedValue = 25
        XCTAssertEqual(viewModel.canvasState.cropStraightenAngle, 3.2, accuracy: 1e-9)
        XCTAssertEqual(viewModel.canvasState.cropVerticalPerspective, 0.25, accuracy: 1e-9)
        XCTAssertEqual(vertical.readout, "+25%")
        XCTAssertTrue(viewModel.document.crop.isIdentity, "a draft must not change the document")

        viewModel.commitCrop()
        XCTAssertEqual(viewModel.document.crop.straightenAngle, 3.2, accuracy: 1e-9)
        XCTAssertEqual(viewModel.undoDepth, 1)

        // A control held after Done writes nothing.
        straighten.valueBinding.wrappedValue = 10
        XCTAssertEqual(viewModel.document.crop.straightenAngle, 3.2, accuracy: 1e-9)

        viewModel.beginCrop()
        AdjustmentValue.crop(.straighten, in: viewModel).valueBinding.wrappedValue = -8
        viewModel.cancelCrop()
        XCTAssertEqual(viewModel.document.crop.straightenAngle, 3.2, accuracy: 1e-9)
        XCTAssertEqual(viewModel.undoDepth, 1)
    }

    func testLooksAndCropControlsFitTheSidePanel() async throws {
        let viewModel = try await openedViewModel("panel.png")
        viewModel.beginCrop()
        for view in [
            AnyView(LookEditorControls(
                viewModel: viewModel, layout: .grid(columns: 3), showMore: {})),
            AnyView(CropControls(viewModel: viewModel, wraps: true)),
        ] {
            let host = NSHostingView(rootView: view.frame(width: 276))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 276, accuracy: 0.5)
            XCTAssertGreaterThan(host.fittingSize.height, 150)
        }
    }
    #endif
}
