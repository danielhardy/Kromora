import CoreImage
import ImageIO
import SwiftUI
import XCTest

@testable import KromoraKit

/// Regression coverage for B1 — EXIF orientation being ignored on every non-RAW
/// load, so a portrait photo previewed and exported on its side while its own
/// filmstrip thumbnail stood upright.
///
/// The trap is that `CIImage(contentsOf:)` does not honor the orientation tag
/// but `CIRAWFilter` and `CGImageSourceCreateThumbnailAtIndex(…WithTransform)`
/// both do — so the bug only shows when two paths are compared, which is
/// exactly what these tests do.
final class ImageLoadingTests: TempDirectoryTestCase {

    /// Every quarter-turn orientation, and one that isn't.
    private let quarterTurns = [5, 6, 7, 8]
    private let upright = 1

    func testLoadFromURLAppliesOrientation() throws {
        // A landscape 80×60 buffer tagged "rotate to portrait".
        for orientation in quarterTurns {
            let url = try Fixtures.writeJPEG(
                width: 80, height: 60, orientation: orientation,
                named: "portrait-\(orientation).jpg", in: tempDirectory
            )
            XCTAssertEqual(
                Fixtures.storedSize(of: url), CGSize(width: 80, height: 60),
                "fixture should keep a landscape pixel buffer")

            let image = try ImageDecoder.load(from: url)
            XCTAssertEqual(
                image.extent.width, 60,
                "orientation \(orientation) should display 60 wide")
            XCTAssertEqual(
                image.extent.height, 80,
                "orientation \(orientation) should display 80 tall")
        }
    }

    func testLoadFromURLLeavesUprightImagesAlone() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: upright,
            named: "landscape.jpg", in: tempDirectory
        )
        let image = try ImageDecoder.load(from: url)
        XCTAssertEqual(image.extent.width, 80)
        XCTAssertEqual(image.extent.height, 60)
    }

    func testStandardPreparationReturnsOrientedGeometryWithoutDecodingPixels() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6,
            named: "prepared-portrait.jpg", in: tempDirectory
        )

        XCTAssertEqual(try ImageDecoder.prepareStandard(from: url), CGSize(width: 60, height: 80))
    }

    /// The Photos-import path decodes from `Data`, not a URL, and had the same
    /// defect independently.
    func testLoadFromDataAppliesOrientation() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "fromdata.jpg", in: tempDirectory
        )
        let data = try Data(contentsOf: url)
        let image = try ImageDecoder.load(from: data, name: "fromdata.jpg")
        XCTAssertEqual(image.extent.width, 60)
        XCTAssertEqual(image.extent.height, 80)
    }

    func testLoadFromDataThrowsOnGarbage() {
        let garbage = Data("not an image".utf8)
        XCTAssertThrowsError(try ImageDecoder.load(from: garbage, name: "bad.txt"))
    }

    func testLoadFromDataThrowsOnTruncatedImage() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 1, named: "truncated-source.jpg", in: tempDirectory
        )
        let complete = try Data(contentsOf: url)
        let truncated = complete.prefix(max(1, complete.count / 2))

        XCTAssertThrowsError(
            try ImageDecoder.load(
                from: Data(truncated), name: "truncated-source.jpg"
            ))
    }

    func testLoadFromURLThrowsOnMissingFile() {
        let missing = tempDirectory.appendingPathComponent("nope.jpg")
        XCTAssertThrowsError(try ImageDecoder.load(from: missing))
    }

    func testRawNamedGarbageFailsDecodeAndPreparation() async throws {
        let url = tempDirectory.appendingPathComponent("not-really-raw.dng")
        try Data("not a camera raw file".utf8).write(to: url)

        XCTAssertThrowsError(try ImageDecoder.load(from: url))

        let source = ImageSource(url: url, nativeExtent: .zero)
        let preparation = await RenderEngine().prepareSource(source)
        XCTAssertNil(preparation, "a non-rasterizable RAW output must fail at preparation")
    }

    /// The heart of the bug: preview and thumbnail disagreed. They must agree
    /// on which way is up, or the filmstrip contradicts the canvas.
    func testPreviewAndThumbnailAgreeOnOrientation() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "agree.jpg", in: tempDirectory
        )
        let loaded = try ImageDecoder.load(from: url)
        let thumbnail = try XCTUnwrap(Thumbnails.generateCGImage(from: url))

        let loadedIsPortrait = loaded.extent.height > loaded.extent.width
        let thumbIsPortrait = thumbnail.rasterSize.height > thumbnail.rasterSize.width
        XCTAssertEqual(
            loadedIsPortrait, thumbIsPortrait,
            "canvas and filmstrip must not disagree about orientation")
        XCTAssertTrue(loadedIsPortrait, "both should be portrait for orientation 6")
    }

    /// Exports were written sideways too, which is the part a user can't undo.
    ///
    /// Driven through `RenderEngine` since Step 7 deleted `ImageProcessor.export`. That matters for
    /// what this covers: the encoder no longer receives an already-decoded image, it decodes the
    /// source itself through `RenderPipeline.developedSource`, so this now pins that *that* decode
    /// bakes the orientation too.
    func testExportPreservesDisplayOrientation() async throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "toexport.jpg", in: tempDirectory
        )
        let source = ImageSource(url: url, nativeExtent: CGSize(width: 60, height: 80))
        let engine = RenderEngine()

        for format in ExportFormat.allCases {
            let out = tempDirectory.appendingPathComponent("out.\(format.fileExtension)")
            let data = try await engine.encode(
                source: source, document: EditDocument(), lut: nil, scale: .full,
                format: format, quality: 0.95, space: .current
            )
            try data.write(to: out)
            XCTAssertEqual(
                Fixtures.storedSize(of: out), CGSize(width: 60, height: 80),
                "\(format.rawValue) export should be written upright")
        }
    }

    func testMetadataReportsDisplayDimensions() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "meta.jpg", in: tempDirectory
        )
        let metadata = ImageMetadata.read(from: url)
        XCTAssertEqual(metadata.pixelWidth, 60, "inspector should report what's on screen")
        XCTAssertEqual(metadata.pixelHeight, 80)
    }

    func testMetadataFromDataMatchesMetadataFromURL() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "both.jpg", in: tempDirectory
        )
        let fromURL = ImageMetadata.read(from: url)
        let fromData = ImageMetadata.read(from: try Data(contentsOf: url))
        XCTAssertEqual(fromURL.pixelWidth, fromData.pixelWidth)
        XCTAssertEqual(fromURL.pixelHeight, fromData.pixelHeight)
    }

    func testMetadataRoundsValidGPSAndIgnoresOutOfRangeCoordinates() throws {
        let validURL = try Fixtures.writeJPEG(
            named: "valid-gps.jpg", in: tempDirectory,
            gps: [
                kCGImagePropertyGPSLatitude: 43.615,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 116.2023,
                kCGImagePropertyGPSLongitudeRef: "W",
            ]
        )
        let validMetadata = ImageMetadata.read(from: validURL)
        let validCoordinate = try XCTUnwrap(validMetadata.gpsCoordinate)
        XCTAssertEqual(validMetadata.coarseLocation, "≈44° N, 116° W")
        XCTAssertEqual(validCoordinate.latitude, 43.615, accuracy: 1e-9)
        XCTAssertEqual(validCoordinate.longitude, -116.2023, accuracy: 1e-9)

        let invalidURL = try Fixtures.writeJPEG(
            named: "invalid-gps.jpg", in: tempDirectory,
            gps: [
                kCGImagePropertyGPSLatitude: 91.0,
                kCGImagePropertyGPSLongitude: 116.2023,
            ]
        )
        XCTAssertEqual(ImageMetadata.read(from: invalidURL).coarseLocation, "")
    }

    /// Opening a RAW must produce the neutral baseline — the render that the whole migration
    /// promises not to move, and the one `RecipeExtractor` fits its cubes against.
    ///
    /// **What this cannot tell you, measured rather than assumed.** `ImageDecoder.load` routes RAW
    /// through `CIRAWFilter` and everything else through `CIImage(contentsOf:)`, and a mutation that
    /// deleted that branch *survived* this test. Probing the two decoders directly on the local
    /// Leica DNG explains why: they produce the same demosaic, with a worst per-byte delta of **1**
    /// and 3.3% of bytes off by one — inside the house tolerance. ImageIO reads a DNG through the
    /// same RAW pipeline at default settings.
    ///
    /// So the branch is not load-bearing for DNG at neutral. It is load-bearing for RAW formats
    /// ImageIO will not open bare (`CIImage(contentsOf:)` returns nil and `load` would throw
    /// `cannotLoad`), and no fixture in this repo can exercise that — the same limitation
    /// `docs/architecture/engineering.md` records for the `is*Supported` gates. What this test *does* pin is
    /// that `load` and `developRAWNeutral` stay in agreement, which is what would break if someone
    /// taught the eager decode to apply develop settings.
    ///
    /// Skipped without a local RAW, like every other `CIRAWFilter` test here.
    func testLoadingARAWGoesThroughCIRAWFilter() async throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW to decode; see Fixtures.localRAWURL")
        }
        // Interleaved rather than sequential: Core Image is not bit-reproducible across
        // time-separated runs, so the two renders are taken next to each other.
        let viaLoad = try ImageDecoder.load(from: rawURL)
        let viaNeutral = try XCTUnwrap(ImageDecoder.developRAWNeutral(at: rawURL))
        let prepared = await RenderEngine().prepareSource(
            ImageSource(url: rawURL, nativeExtent: .zero)
        )
        XCTAssertNotNil(prepared, "a known-good RAW must remain admissible")

        XCTAssertEqual(viaLoad.extent, viaNeutral.extent)
        assertPixelsEqual(
            try Pixels.bytes(of: viaLoad), try Pixels.bytes(of: viaNeutral),
            "opening a RAW must demosaic it, not hand it to the standard decoder")
    }

    // MARK: - Format routing

    /// `supportedExtensions` is the single source of truth shared by the open
    /// panel and the folder scanner; RAW and standard sets must stay disjoint
    /// or `loadImage` would route a file down the wrong decoder.
    func testSupportedExtensionsCoverRAWAndStandard() {
        XCTAssertTrue(ImageDecoder.supportedExtensions.contains("dng"))
        XCTAssertTrue(ImageDecoder.supportedExtensions.contains("jpg"))
        XCTAssertTrue(ImageDecoder.supportedExtensions.contains("heic"))
        XCTAssertFalse(ImageDecoder.supportedExtensions.contains("cube"))
        XCTAssertFalse(ImageDecoder.supportedExtensions.contains("pdf"))

        XCTAssertTrue(ImageDecoder.rawExtensions.isSubset(of: ImageDecoder.supportedExtensions))
        XCTAssertFalse(
            ImageDecoder.rawExtensions.contains("jpg"),
            "a RAW/standard overlap would send JPEGs through CIRAWFilter")
        XCTAssertTrue(
            ImageDecoder.supportedExtensions.allSatisfy { $0 == $0.lowercased() },
            "extensions are matched lowercased at the call sites")
    }

    func testSupportedTypesIncludeRawAndAreUnique() {
        let identifiers = ImageDecoder.supportedTypes.map(\.identifier)
        XCTAssertTrue(identifiers.contains("public.camera-raw-image"))
        XCTAssertEqual(
            identifiers.count, Set(identifiers).count, "open panel types should not repeat")
    }

    // MARK: - Where the preview-scaling tests went
    //
    // `testRenderPreviewCapsSizeAndPreservesAspect` and `testRenderPreviewDoesNotUpscale` drove
    // `ImageProcessor.renderPreview`, which Step 7 deleted. Downscaling is `RenderScale`'s job now
    // and happens *before* the filter graph rather than after it, so the properties are pinned where
    // that decision is made: `RenderPipelineTests.testPreviewScaleFitsTheBoxAndFullDoesNot` and
    // `testPreviewLargerThanTheSourceDoesNotUpscale`, plus
    // `RenderEngineTests.testScaleIsTheOnlyDifferenceBetweenPreviewAndFull` at the rasterizer.
}

final class GPSCoordinateTests: XCTestCase {
    private func gps(
        _ lat: Double,
        _ latRef: String?,
        _ lon: Double,
        _ lonRef: String?
    ) -> [CFString: Any] {
        var d: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: lat,
            kCGImagePropertyGPSLongitude: lon,
        ]
        if let latRef { d[kCGImagePropertyGPSLatitudeRef] = latRef }
        if let lonRef { d[kCGImagePropertyGPSLongitudeRef] = lonRef }
        return d
    }

    func testEachHemisphereYieldsSignedCoordinateAndLabels() throws {
        let cases: [(Double, String, Double, String, Double, Double, String, String)] = [
            (37.7749, "N", 122.4194, "W", 37.7749, -122.4194, "37.77490° N", "122.41940° W"),
            (33.8688, "S", 151.2093, "E", -33.8688, 151.2093, "33.86880° S", "151.20930° E"),
            (10, "S", 20, "W", -10, -20, "10.00000° S", "20.00000° W"),
            (10, "N", 20, "E", 10, 20, "10.00000° N", "20.00000° E"),
        ]
        for c in cases {
            let coordinate = try XCTUnwrap(GPSCoordinate(gps: gps(c.0, c.1, c.2, c.3)))
            XCTAssertEqual(coordinate.latitude, c.4, accuracy: 1e-9)
            XCTAssertEqual(coordinate.longitude, c.5, accuracy: 1e-9)
            XCTAssertEqual(coordinate.latitudeLabel, c.6)
            XCTAssertEqual(coordinate.longitudeLabel, c.7)
        }
    }

    func testMissingRefsFallBackToValueSign() throws {
        let coordinate = try XCTUnwrap(GPSCoordinate(gps: gps(-12.5, nil, -70.25, nil)))
        XCTAssertEqual(coordinate.latitudeLabel, "12.50000° S")
        XCTAssertEqual(coordinate.longitudeLabel, "70.25000° W")
    }

    func testInvalidOrMissingCoordinatesAreRejected() {
        XCTAssertNil(GPSCoordinate(gps: gps(91, "N", 10, "E")))
        XCTAssertNil(GPSCoordinate(gps: gps(10, "N", 181, "E")))
        XCTAssertNil(GPSCoordinate(gps: gps(.nan, "N", 10, "E")))
        XCTAssertNil(GPSCoordinate(gps: gps(10, "X", 20, "E")))
        XCTAssertNil(GPSCoordinate(gps: gps(10, "N", 20, "Q")))
        XCTAssertNil(GPSCoordinate(gps: [kCGImagePropertyGPSLatitude: 10.0]))
        XCTAssertNil(GPSCoordinate(gps: [:]))
    }

    func testLocationSectionOnlyExistsWithValidGPS() {
        XCTAssertNil(ImageMetadata().sections.first { $0.title == "Location" })
        var m = ImageMetadata()
        m.gpsCoordinate = GPSCoordinate(latitude: 1, longitude: 2)
        XCTAssertEqual(
            m.sections.first { $0.title == "Location" }?.rows.map(\.label),
            ["Latitude", "Longitude"]
        )
        XCTAssertEqual(PhotoAssetMetadata(imageMetadata: m), PhotoAssetMetadata.empty)
    }

    #if os(macOS)
        @MainActor
        func testLocationCardHostsMapAndMonospacedSelectableCoordinates() throws {
            let card = InfoLocationCard(
                coordinate: try XCTUnwrap(GPSCoordinate(latitude: 37.7749, longitude: -122.4194))
            )
            let host = NSHostingView(rootView: card)
            host.frame = NSRect(x: 0, y: 0, width: 280, height: 220)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 120)

            let packageRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let views = packageRoot.appendingPathComponent("Sources/KromoraKit/Views")
            let source = try String(
                contentsOf: views.appendingPathComponent("Shared/PhotoInfoView.swift"),
                encoding: .utf8
            )
            let inspector = try String(
                contentsOf: views.appendingPathComponent("InfoInspectorView.swift"),
                encoding: .utf8
            )
            let cardStart = try XCTUnwrap(source.range(of: "struct InfoLocationCard: View {"))
            let cardSource = String(source[cardStart.lowerBound...])

            // SwiftUI's opaque child tree does not expose these modifier values to the test host.
            // Keep structural assertions alongside the host check so the important presentation
            // behavior cannot disappear while the card still occupies space.
            XCTAssertTrue(cardSource.contains("Map("))
            XCTAssertTrue(cardSource.contains("Marker(\"\", coordinate: position)"))
            XCTAssertTrue(cardSource.contains("Text(coordinate.latitudeLabel)"))
            XCTAssertTrue(cardSource.contains("Text(coordinate.longitudeLabel)"))
            XCTAssertTrue(cardSource.contains(".monospaced()"))
            XCTAssertTrue(cardSource.contains(".textSelection(.enabled)"))
            XCTAssertTrue(inspector.contains("let coordinate = viewModel.info.metadata.gpsCoordinate"))
        }
    #endif
}
