import CoreGraphics
import CryptoKit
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

    func testEveryOfferedFormatReopensWithColorMetadataAndLocationPolicy() async throws {
        let sourceURL = try makeTaggedOrientationFixture()
        let request = makeRequest(sourceURL: sourceURL, document: EditDocument(), lut: nil)
        let workflow = makeWorkflow()
        defer { workflow.discardStagedSingleExport() }

        for format in ExportFormat.allCases {
            do {
                try RenderCapabilityContract.validateOutput(.encoded(format: format, quality: 1))
            } catch {
                continue  // The sheet shows this format as unavailable here.
            }
            for location in ExportLocationPolicy.allCases {
                let options = ExportOptions(
                    format: format, sizing: .longEdge(20), colorSpace: .sRGB, location: location)
                let result = await workflow.stageSingleExport(
                    request: request, options: options,
                    fileName: "Fixture.\(format.fileExtension)")
                let staged = try XCTUnwrap(result, format.rawValue)
                let image = try XCTUnwrap(
                    CGImageSourceCreateWithURL(staged.fileURL as CFURL, nil))
                let properties = try XCTUnwrap(
                    CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
                let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil))
                let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]

                XCTAssertEqual(decoded.width, 10, format.rawValue)
                XCTAssertEqual(decoded.height, 20, format.rawValue)
                XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.sRGB, format.rawValue)
                XCTAssertEqual(
                    tiff?[kCGImagePropertyTIFFMake] as? String, "Kromora Fixture", format.rawValue)
                XCTAssertEqual(
                    gps?[kCGImagePropertyGPSLatitude] != nil, location == .include,
                    "\(format.rawValue) \(location.rawValue)")
            }
        }
    }

    func testStagedBundleKeepsTheOriginalAndTheEditWithItsLookIdentity() async throws {
        let sourceURL = try makeTaggedOrientationFixture()
        let lut = try makeLook()
        var document = EditDocument()
        document.lut = LUTSettings(lutID: lut.lutID, intensity: 0.5)
        let workflow = makeWorkflow()
        defer { workflow.discardStagedSingleExport() }

        let options = ExportOptions(content: .originalBundle)
        let fileName = options.fileName(source: "Fixture", look: lut.name)
        XCTAssertEqual(fileName, "Fixture.kromora-original")
        let result = await workflow.stageSingleExport(
            request: makeRequest(sourceURL: sourceURL, document: document, lut: lut),
            options: options, fileName: fileName)
        let staged = try XCTUnwrap(result)

        try assertBundle(at: staged.fileURL, original: sourceURL, document: document)
        do {
            _ = try await workflow.deliverStagedSingleExportToPhotos(staged)
            XCTFail("Photos cannot take a bundle")
        } catch let error as ExportOptionsError {
            XCTAssertEqual(error, .originalBundleCannotGoToPhotos)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        workflow.discardStagedSingleExport()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.fileURL.path))
    }

    func testBatchBundlesEachPhotoAndFailsOneWithAMissingLook() async throws {
        let first = try makeTaggedOrientationFixture()
        let second = try makeTaggedOrientationFixture()
        var missingLook = EditDocument()
        missingLook.lut = LUTSettings(lutID: try makeLook().lutID)
        let items = [
            ExportCoordinator.BatchItem(
                url: first, data: nil, name: "fixture.jpg", document: EditDocument()),
            ExportCoordinator.BatchItem(
                url: second, data: nil, name: "other.jpg", document: missingLook),
            ExportCoordinator.BatchItem(
                url: second, data: nil, name: "fixture.jpg", document: EditDocument()),
        ]
        let workflow = makeWorkflow()
        defer { workflow.discardStagedBatchExport() }

        let result = try await workflow.stageBatchExport(
            request: ExportBatchRequest(items: items, document: EditDocument(), lut: nil),
            options: ExportOptions(content: .originalBundle))
        let staged = try XCTUnwrap(result)

        XCTAssertEqual(staged.content, .originalBundle)
        XCTAssertEqual(staged.outcome.itemResults.map(\.state), [.exported, .failed, .exported])
        XCTAssertEqual(
            staged.files.map(\.url.lastPathComponent),
            ["fixture.kromora-original", "fixture 2.kromora-original"])
        try assertBundle(at: staged.files[0].url, original: first, document: EditDocument())
        try assertBundle(at: staged.files[1].url, original: second, document: EditDocument())

        let photos = await workflow.deliverStagedBatchToPhotos(staged)
        XCTAssertTrue(photos.added.isEmpty)
        XCTAssertEqual(Set(photos.failures.keys), [0, 2])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.directory.path))
    }

    /// The bundle verifies, its original is byte-for-byte the source, the saved edit (Look ID
    /// included) decodes unchanged, and the companion reopens upright in the canvas color space.
    private func assertBundle(
        at url: URL, original: URL, document: EditDocument,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let manifest = try OriginalSettingsBundle.verify(at: url)
        XCTAssertEqual(
            manifest.originalSHA256, SHA256.hash(data: try Data(contentsOf: original)).hexString,
            file: file, line: line)
        XCTAssertTrue(manifest.locationMetadataIncluded, file: file, line: line)
        XCTAssertEqual(
            URL(fileURLWithPath: manifest.originalFilename).pathExtension, "jpg",
            file: file, line: line)
        let settings = try JSONDecoder().decode(
            EditDocument.self,
            from: Data(
                contentsOf: url.appendingPathComponent(OriginalSettingsBundle.settingsFilename)))
        XCTAssertEqual(settings, document, file: file, line: line)
        let companion = url.appendingPathComponent(try XCTUnwrap(manifest.renderedFilename))
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(companion as CFURL, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil))
        XCTAssertEqual(decoded.width, 20, file: file, line: line)
        XCTAssertEqual(decoded.height, 40, file: file, line: line)
        XCTAssertEqual(decoded.bitsPerComponent, 16, file: file, line: line)
        XCTAssertEqual(
            decoded.colorSpace?.name, WorkingSpace.current.cgColorSpace.name,
            file: file, line: line)
    }

    private func makeWorkflow() -> ExportWorkflowCoordinator {
        ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: RenderEngine(), photosDelivery: nil),
            delivery: Delivery(),
            destination: Destination()
        )
    }

    private func makeRequest(sourceURL: URL, document: EditDocument, lut: CubeLUT?)
        -> ExportSingleRequest
    {
        ExportSingleRequest(
            assetID: PhotoAssetID(rawValue: "staged-export-fixture"),
            source: ImageSource(url: sourceURL, nativeExtent: CGSize(width: 20, height: 40)),
            document: document, lut: lut, baseName: "Fixture", sourceStem: "Fixture")
    }

    private func makeLook() throws -> CubeLUT {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraBundleLook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try CubeLUT(
            url: Fixtures.writeCube(
                Fixtures.identityCubeText(size: 2), named: "look.cube", in: directory))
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
