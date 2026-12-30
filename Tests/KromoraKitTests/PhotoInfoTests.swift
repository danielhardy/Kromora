import CoreImage
import XCTest

@testable import KromoraKit

/// The shared information logic.
@MainActor
final class PhotoInfoTests: XCTestCase {
    func testDemandCoversTheEditorAndInformationButNotTheBackground() {
        func visible(_ editor: Bool, _ info: Bool, _ background: Bool) -> Bool {
            HistogramDemand(
                showsEditor: editor, showsInformation: info, isInBackground: background
            ).isVisible
        }
        XCTAssertTrue(visible(true, false, false))
        XCTAssertTrue(visible(false, true, false))
        XCTAssertFalse(visible(false, false, false))
        XCTAssertFalse(visible(true, true, true))
    }

    func testHistogramPanelPlotsOnlyAnOfferedMode() {
        XCTAssertEqual(HistogramPanelText.mode(.luma, offeredIn: HistogramChart.Mode.allCases), .luma)
        XCTAssertEqual(HistogramPanelText.mode(.rgb, offeredIn: [.luma, .red]), .luma)
    }

    func testIdentityRowsNameTheFileAndItsType() {
        let rows = ImageMetadata.identityRows(name: "shot.jpg", fileType: "JPEG")
        XCTAssertEqual(rows.map(\.label), ["Name", "File Type"])
        XCTAssertEqual(rows.map(\.value), ["shot.jpg", "JPEG"])
    }

    func testSummaryRowsLeadWithCameraDetailsAndOmitAbsentFields() {
        var metadata = ImageMetadata()
        XCTAssertEqual(metadata.summaryRows(fileType: "").map(\.label), [])
        metadata.make = "Make"
        metadata.model = "Model"
        metadata.shutterSpeed = "1/250 s"
        metadata.iso = "ISO 400"
        metadata.pixelWidth = 3335
        metadata.pixelHeight = 5000
        let rows = metadata.summaryRows(fileType: "JPEG")
        XCTAssertEqual(rows.map(\.label), ["Camera", "Exposure", "Dimensions", "File type"])
        XCTAssertEqual(
            rows.map(\.value), ["Make Model", "1/250 s · ISO 400", "3335 × 5000", "JPEG"])
    }
}

#if os(macOS)
/// The mobile editor's histogram signal, driven through the view model.
@MainActor
final class HistogramVisibilityTests: TempDirectoryTestCase {
    private func waitUntil(
        _ description: String, _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func openImage(_ viewModel: AppViewModel) async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "shot.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }
        try await waitUntil("the preview") { viewModel.previewSurface.image != nil }
    }

    /// Commit an edit, wait for its frame, then allow any histogram work it admitted to start.
    private func editExposure(_ viewModel: AppViewModel, to value: Double) async throws {
        let before = viewModel.previewSurface.image
        viewModel.lightBinding(for: .exposure).wrappedValue = value
        try await waitUntil("the edited preview") { viewModel.previewSurface.image !== before }
        try await Task.sleep(for: .milliseconds(100))
    }

    func testHistogramIsComputedOnlyWhileItsSurfaceIsShown() async throws {
        let engine = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: engine)
        // The mobile shell owns the signal and starts in the Library.
        viewModel.inspectorState.isHistogramVisible = false
        try await openImage(viewModel)
        // Masks and crop leave the inspector flag set, which must not reopen the gate.
        viewModel.isInspectorPresented = true
        try await editExposure(viewModel, to: 0.5)
        var count = await engine.histogramRequests.count
        XCTAssertEqual(count, 0, "never in the Library")

        viewModel.inspectorState.isHistogramVisible = true
        try await waitUntil("the editor histogram") { viewModel.info.histogram != nil }

        // The background is the shell dropping the signal.
        viewModel.inspectorState.isHistogramVisible = false
        XCTAssertNil(viewModel.info.histogram)
        count = await engine.histogramRequests.count
        try await editExposure(viewModel, to: 1)
        var after = await engine.histogramRequests.count
        XCTAssertEqual(after, count, "never while hidden")

        viewModel.inspectorState.isHistogramVisible = true
        try await waitUntil("the returning histogram") { viewModel.info.histogram != nil }

        viewModel.beginCrop()
        XCTAssertTrue(viewModel.isCropToolActive)
        XCTAssertFalse(viewModel.admissionInspectorPresented, "never in crop")
        count = await engine.histogramRequests.count
        viewModel.setCropStraightenAngle(3)
        try await Task.sleep(for: .milliseconds(300))
        after = await engine.histogramRequests.count
        XCTAssertEqual(after, count)

        viewModel.cancelCrop()
        try await waitUntil("the histogram after crop") { viewModel.info.histogram != nil }
    }

    func testHistogramSignalLeavesMaskingStateAlone() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try await openImage(viewModel)
        for presented in [false, true] {
            viewModel.isInspectorPresented = presented
            if presented { viewModel.openMaskingWorkspace() }
            let masking = viewModel.isMaskingWorkspaceActive
            let tab = viewModel.inspectorTab
            for visible in [true, false] {
                viewModel.inspectorState.isHistogramVisible = visible
                XCTAssertEqual(viewModel.isInspectorPresented, presented)
                XCTAssertEqual(viewModel.isMaskingWorkspaceActive, masking)
                XCTAssertEqual(viewModel.inspectorTab, tab)
            }
        }
    }
}
#endif
