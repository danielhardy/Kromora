import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

@MainActor
final class SingleImageExportStagingTests: XCTestCase {
    private final class Destination: ExportWorkflowDestination {
        var exportSelectionCount = 0
        var exportActiveAssetID: PhotoAssetID?
        var exportSourceName = ""
        var exportSingleRequest: ExportSingleRequest?
        var statuses: [String] = []
        var errors: [String] = []

        func exportBatchRequest(selectedOnly: Bool) -> ExportBatchRequest {
            ExportBatchRequest(items: [], document: EditDocument(), lut: nil)
        }
        func setExportStatus(_ message: String) { statuses.append(message) }
        func presentExportError(_ message: String) { errors.append(message) }
    }

    private final class Delivery: ExportDelivering {
        func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice? { nil }
        func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL? { nil }
        func confirmOriginalBundleMetadata(
            message: String, informativeText: String, buttons: [String]
        ) async -> Bool { false }
        func chooseOriginalBundleLocation(directory: URL?) async -> URL? { nil }
        func openInExternalEditor(_ url: URL) {}
        func presentShare(_ share: ExportShare) -> Bool { false }
        func writeToPasteboard(_ images: [Data]) -> Bool { false }
    }

    func testStagedOutputReopensWithOrientationColorMetadataAndGPSPolicy() async throws {
        let sourceURL = try makeTaggedOrientationFixture()
        let source = ImageSource(url: sourceURL, nativeExtent: CGSize(width: 40, height: 20))
        let assetID = PhotoAssetID(rawValue: "staged-export-fixture")
        let request = ExportSingleRequest(
            assetID: assetID,
            source: source,
            document: EditDocument(),
            lut: nil,
            baseName: "Fixture",
            revision: 17,
            sourceStem: "Fixture"
        )
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: RenderEngine(), photosDelivery: nil),
            delivery: Delivery(),
            destination: destination
        )
        let options = ExportOptions(format: .jpeg, colorSpace: .displayP3, metadata: .preserve)

        let stageResult = await awaitStage(
            workflow: workflow, request: request, options: options
        )
        let staged = try XCTUnwrap(stageResult)
        defer { workflow.discardStagedSingleExport() }

        let imageSource = try XCTUnwrap(CGImageSourceCreateWithURL(staged.fileURL as CFURL, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]

        XCTAssertEqual(staged.assetID, assetID)
        XCTAssertEqual(staged.revision, 17)
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 20)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 40)
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake] as? String, "Kromora Fixture")
        XCTAssertNil(gps?[kCGImagePropertyGPSLatitude])
        XCTAssertNil(gps?[kCGImagePropertyGPSLongitude])
        XCTAssertEqual(staged.options.location, .exclude)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertTrue(destination.errors.isEmpty)
    }

    private func awaitStage(
        workflow: ExportWorkflowCoordinator,
        request: ExportSingleRequest,
        options: ExportOptions
    ) async -> StagedSingleExport? {
        await workflow.stageSingleExport(
            request: request, options: options, fileName: "Fixture.jpg")
    }

    private func makeTaggedOrientationFixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KromoraSingleExportFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.jpg")
        let image = try Fixtures.makeCGImage(width: 40, height: 20)
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(
                url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
            ))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Kromora Fixture",
                kCGImagePropertyTIFFOrientation: 6,
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.3317,
                kCGImagePropertyGPSLongitude: -122.0301,
            ] as [CFString: Any],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }
}
