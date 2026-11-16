import XCTest
import AppKit
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import KromoraKit

/// Thumbnails, and the two `ImageCollection` sites that produce them.
///
/// `docs/architecture/engineering.md` names both sites explicitly — `generateThumbnails` and `addFromData` —
/// because they are independent code paths that happen to want the same thing, and the second one is
/// easy to miss. Before Step 7 only the first had any coverage at all: `addFromData` built its
/// thumbnails inline and nothing tested it, so pointing one site at a new helper and forgetting the
/// other would have been a silent, green change.
@MainActor
final class ThumbnailTests: TempDirectoryTestCase {
    func testOriginalThumbnailLookupRecordsExactlyOneEntryForMissingAndCorruptFrames() async {
        let ledger = FrameLookupLedger()
        let store = ThumbnailFrameStore(
            directory: tempDirectory.appendingPathComponent("original-ledger-\(UUID().uuidString)")
        )
        let missingIdentity = FrameFixtures.identity()

        let missing = await OriginalThumbnailLoader.load(
            url: nil, data: nil, dataFingerprint: nil, identity: missingIdentity,
            store: store, ledger: ledger, surface: .filmstrip
        )
        XCTAssertNil(missing)
        var records = await ledger.snapshot()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].surface, .filmstrip)
        XCTAssertEqual(records[0].outcome, .missingFile)

        let corruptIdentity = FrameFixtures.identity()
        let corruptFrame = PresentationFrame(
            metadata: FrameFixtures.metadata(
                identity: corruptIdentity, kind: .originalThumbnail480
            ),
            rasterData: Data("damaged raster".utf8)
        )
        await store.enqueueWrite(corruptFrame)
        let corrupt = await OriginalThumbnailLoader.load(
            url: nil, data: nil, dataFingerprint: nil, identity: corruptIdentity,
            store: store, ledger: ledger, surface: .gridOriginal
        )
        XCTAssertNil(corrupt)
        records = await ledger.snapshot()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.surface), [.filmstrip, .gridOriginal])
        XCTAssertEqual(records.map(\.outcome), [.missingFile, .corrupt])
    }


    private func waitUntil(
        _ description: String, timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - The helper

    func testGenerateCapsTheLongEdge() throws {
        let url = try Fixtures.writeJPEG(
            width: 800, height: 600, orientation: 1, named: "big.jpg", in: tempDirectory
        )
        let thumb = try XCTUnwrap(Thumbnails.generate(from: url, maxPixelSize: 64))

        XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height), 64)
        XCTAssertEqual(thumb.size.width / thumb.size.height, 800.0 / 600.0, accuracy: 0.05,
                       "the aspect ratio should survive")
        // A size other than the default on purpose: `defaultMaxPixelSize` would pass against a
        // helper that ignored its argument.
        XCTAssertNotEqual(max(thumb.size.width, thumb.size.height),
                          CGFloat(Thumbnails.defaultMaxPixelSize))
    }

    func testLibraryOriginalThumbnailsRetainRetinaSquareCropPixelsWithoutUpscaling() async throws {
        let cases: [(String, Int, Int, Int)] = [
            ("wide-16x9", 2_400, 1_350, 675),
            ("wide-2x1", 2_400, 1_200, 600),
            ("tall-9x16", 1_350, 2_400, 675),
            ("tall-1x2", 1_200, 2_400, 600),
            ("small-2x1", 320, 160, 160),
        ]

        for (name, width, height, expectedShortEdge) in cases {
            let url = try Fixtures.writeJPEG(
                width: width, height: height, orientation: 1, named: "\(name).jpg",
                in: tempDirectory
            )
            let loadedImage = await OriginalThumbnailLoader.load(
                url: url, data: nil, dataFingerprint: nil, identity: FrameFixtures.identity(),
                store: nil
            )
            let image = try XCTUnwrap(loadedImage, "the original path should decode \(name)")

            XCTAssertEqual(min(image.width, image.height), expectedShortEdge, name)
            XCTAssertLessThanOrEqual(max(image.width, image.height), Thumbnails.libraryMaxPixelSize)
            XCTAssertEqual(
                Double(image.width) / Double(image.height), Double(width) / Double(height),
                accuracy: 0.002, "the uncropped source geometry must remain intact for \(name)"
            )
        }
    }

    /// ImageIO returns library thumbnails in Display P3. A P3 raster is only lossless in a Display P3
    /// working space, so a stored original must be normalized into `WorkingSpace.current`. A stored
    /// original must be acceptable to the classifier that will read it back, or every launch
    /// re-decodes every unedited photo from its source file.
    func testOriginalFramesFromDisplayP3RastersAreStoredInTheWorkingSpaceAndClassifyExact() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let image = try XCTUnwrap(context.makeImage())
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)

        let identity = FrameFixtures.identity()
        let frame = try XCTUnwrap(ThumbnailFrameEncoder.originalFrame(image: image, identity: identity))

        XCTAssertEqual(frame.metadata.rasterColorSpace, RasterColorSpace(WorkingSpace.current))
        let result = FrameClassifier.classifyWithReason(
            frame.metadata, against: OriginalThumbnailSignature.currentInputs(for: identity)
        )
        XCTAssertEqual(result.classification, .exact, "reason: \(String(describing: result.reason))")

        // The loader shows these same pixels, so a cold decode and a warm read agree.
        let shown = try XCTUnwrap(ThumbnailFrameEncoder.normalizedRaster(image)).image
        XCTAssertEqual(shown.colorSpace?.name, WorkingSpace.current.cgColorSpace.name)
        XCTAssertEqual(shown.width, 120)
        XCTAssertEqual(shown.height, 80)
    }

    func testEditedThumbnailEncodesTheExplicitP3RenderSpace() throws {
        let space = WorkingSpace.displayP3
        let colorSpace = space.cgColorSpace
        let extent = CGRect(x: 0, y: 0, width: 16, height: 16)
        let primary = try XCTUnwrap(CIColor(red: 1, green: 0, blue: 0, colorSpace: colorSpace))
        let patch = CIImage(color: primary)
            .cropped(to: extent)
        let directRender = try XCTUnwrap(CIContext(options: [.workingColorSpace: colorSpace])
            .createCGImage(patch, from: extent, format: .RGBA8, colorSpace: colorSpace))
        let identity = FrameFixtures.identity()
        let signature = FrameSignature(
            source: identity, editHash: "p3-thumbnail", look: .none,
            workingSpace: space, pixelEpoch: RenderPipeline.pixelEpoch
        )

        let frame = try XCTUnwrap(ThumbnailFrameEncoder.editedFrame(
            image: directRender, identity: identity, signature: signature,
            crop: .neutral, rotation: .zero
        ))
        let decoded = try Pixels.decode(frame.rasterData)

        XCTAssertEqual(frame.metadata.rasterColorSpace, RasterColorSpace(space))
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
        assertPixelsEqual(
            try Pixels.bytes(of: decoded), try Pixels.bytes(of: directRender),
            tolerance: 4, "the P3 thumbnail should preserve its direct P3 primary"
        )
    }

    func testPackedThumbnailKeysRetireInsufficient900PixelFrames() throws {
        let assetID = PortablePhotoAssetID()
        XCTAssertTrue(
            try XCTUnwrap(ThumbnailFrameStore.key(.original, for: assetID)).hasSuffix("-o1200")
        )
        XCTAssertTrue(
            try XCTUnwrap(ThumbnailFrameStore.key(.edited, for: assetID)).hasSuffix("-e1200")
        )
    }

    /// B1's regression, on the thumbnail side. A portrait JPEG must come back portrait, or the
    /// filmstrip contradicts the canvas — which is exactly what shipped before the orientation fix.
    func testGenerateBakesEXIFOrientation() throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "portrait.jpg", in: tempDirectory
        )
        let thumb = try XCTUnwrap(Thumbnails.generate(from: url))
        XCTAssertGreaterThan(thumb.size.height, thumb.size.width,
                             "orientation 6 is portrait; the thumbnail must agree with the canvas")
    }

    func testOrientationTest() throws {
        let url = try Fixtures.writeJPEG(
            width: 800, height: 600, orientation: 6, named: "portrait-reference.jpg", in: tempDirectory
        )
        let cached = try XCTUnwrap(Thumbnails.generate(from: url, maxPixelSize: 240))
        let cachedAgain = try XCTUnwrap(Thumbnails.generate(from: url, maxPixelSize: 240))

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        let reference = try XCTUnwrap(
            CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        )

        XCTAssertEqual(try pixels(of: cachedAgain), try Pixels.bytes(of: reference))
        XCTAssertEqual(try pixels(of: cached), try Pixels.bytes(of: reference))
    }

    func testNoCodecOnHitTest() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit/Models/Thumbnails.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertFalse(source.contains("pngData"), "thumbnail cache misses must not encode PNG data")
        XCTAssertFalse(source.contains("image(fromPNG"), "thumbnail cache hits must not decode PNG data")

        let url = try Fixtures.writeGradientPNG(
            width: 240, height: 160, named: "codec-free-hit.png", in: tempDirectory
        )
        Thumbnails.invalidateCache()
        let before = Thumbnails.cacheStatistics()
        XCTAssertNotNil(Thumbnails.generate(from: url))
        XCTAssertNotNil(Thumbnails.generate(from: url))
        let after = Thumbnails.cacheStatistics()

        XCTAssertEqual(after.hits - before.hits, 1)
        XCTAssertEqual(after.misses - before.misses, 1)
    }

    func testBudgetEnforcementTest() throws {
        Thumbnails.invalidateCache()
        var urls: [URL] = []
        for index in 0..<150 {
            urls.append(try writeSolidPNG(
                named: "budget-\(index).png", width: 240, height: 240,
                red: CGFloat(index % 10) / 10.0,
                green: CGFloat((index / 10) % 10) / 10.0,
                blue: CGFloat(index % 7) / 7.0
            ))
        }
        for url in urls {
            XCTAssertNotNil(Thumbnails.generate(from: url, maxPixelSize: 240))
        }

        let filled = Thumbnails.cacheStatistics()
        XCTAssertGreaterThan(filled.evictions, 0, "the 32 MiB byte budget must bind before 256 entries")
        XCTAssertLessThanOrEqual(filled.count, 256)
        XCTAssertLessThanOrEqual(filled.costBytes, 32 * 1024 * 1024)

        let missesBeforeOldestProbe = filled.misses
        XCTAssertNotNil(Thumbnails.generate(from: urls[0], maxPixelSize: 240))
        XCTAssertEqual(
            Thumbnails.cacheStatistics().misses,
            missesBeforeOldestProbe + 1,
            "the oldest entry should be evicted first"
        )
    }

    /// The URL and Data entry points are separate `CGImageSource` constructors, and the app reaches
    /// each from a different `ImageCollection` site. They must not disagree.
    ///
    /// The fixture is deliberately **larger than the cap**. A first draft used an 80×60 image, which
    /// is under `defaultMaxPixelSize` and so came back at native size through both paths — the
    /// comparison held even against a data path that halved its `maxPixelSize`, because neither side
    /// was downscaling at all. A mutation caught that.
    func testTheDataAndURLEntryPointsAgree() throws {
        let url = try Fixtures.writeJPEG(
            width: 800, height: 600, orientation: 6, named: "both.jpg", in: tempDirectory
        )
        let fromURL = try XCTUnwrap(Thumbnails.generate(from: url))
        let fromData = try XCTUnwrap(Thumbnails.generate(from: try Data(contentsOf: url)))

        XCTAssertEqual(fromURL.size, fromData.size,
                       "a Photos import and a file import must produce the same thumbnail")
        XCTAssertEqual(max(fromURL.size.width, fromURL.size.height),
                       CGFloat(Thumbnails.defaultMaxPixelSize),
                       "the source is bigger than the cap, so both paths must actually downscale")
        XCTAssertGreaterThan(fromData.size.height, fromData.size.width,
                             "the data path must bake orientation too, not just the URL path")
    }

    /// B11's invariant, which had no test: a thumbnail must land on the row for **its own file**.
    ///
    /// A refresh can replace `items` while decodes are in flight, and the fix was to match on the
    /// item's `id` rather than trust the index. Today every site that replaces `items` cancels the
    /// thumbnail task first, so the id lookup is defence in depth and a mutation to index-matching
    /// is not observable — which is exactly why the *behaviour* is worth pinning rather than the
    /// implementation. Distinct solid colours make a mislabelled thumbnail visible.
    func testARefreshThatReordersNeverMislabelsAThumbnail() async throws {
        // "b" and "c" first; "a" arrives later and sorts ahead of both, shifting every index.
        try writeSolidPNG(named: "b.png", red: 0.9, green: 0.1, blue: 0.1)
        try writeSolidPNG(named: "c.png", red: 0.1, green: 0.9, blue: 0.1)

        let collection = makeTestCollection()
        collection.loadFromFolder(tempDirectory)
        try await waitUntil("the first scan") { collection.items.count == 2 }

        try writeSolidPNG(named: "a.png", red: 0.1, green: 0.1, blue: 0.9)
        // `refresh()` reads `sourceFolderURL`, which only `setSourceFolder` sets — and that writes a
        // security-scoped bookmark into `UserDefaults`, which a test has no business doing. Calling
        // `loadFromFolder` again is the same rescan without the side effect.
        collection.loadFromFolder(tempDirectory)

        try await waitUntil("thumbnails after the reorder") {
            collection.items.count == 3 && collection.items.allSatisfy { $0.thumbnail != nil }
        }
        XCTAssertEqual(collection.items.map(\.displayName), ["a", "b", "c"],
                       "the rescan should have reordered")

        let expected: [String: (Int, Int, Int)] = [
            "a": (0, 0, 2), "b": (2, 0, 0), "c": (0, 2, 0),   // dominant channel per file
        ]
        for item in collection.items {
            let thumb = try XCTUnwrap(item.thumbnail)
            let (r, g, b) = try dominantChannel(of: thumb)
            let want = try XCTUnwrap(expected[item.displayName])
            XCTAssertEqual([r, g, b].firstIndex(of: [r, g, b].max()!),
                           [want.0, want.1, want.2].firstIndex(of: [want.0, want.1, want.2].max()!),
                           "\(item.displayName) is showing another file's thumbnail")
        }
    }

    func testGenerateReturnsNilForUndecodableInput() throws {
        let junk = tempDirectory.appendingPathComponent("junk.jpg")
        try Data("not an image".utf8).write(to: junk)

        XCTAssertNil(Thumbnails.generate(from: junk))
        XCTAssertNil(Thumbnails.generate(from: Data("not an image".utf8)))
        XCTAssertNil(Thumbnails.generate(from: tempDirectory.appendingPathComponent("missing.jpg")))
    }

    // MARK: - Both collection sites

    /// Site one: a scanned folder fills thumbnails in asynchronously.
    func testScanningAFolderFillsInThumbnails() async throws {
        for name in ["a", "b"] {
            try Fixtures.writeJPEG(
                width: 64, height: 48, orientation: 1, named: "\(name).jpg", in: tempDirectory
            )
        }
        let collection = makeTestCollection()
        collection.loadFromFolder(tempDirectory)

        try await waitUntil("thumbnails for every scanned file") {
            collection.items.count == 2 && collection.items.allSatisfy { $0.thumbnail != nil }
        }
        for item in collection.items {
            let thumb = try XCTUnwrap(item.thumbnail)
            XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height),
                                     CGFloat(Thumbnails.defaultMaxPixelSize))
        }
    }

    /// Site two: a Photos import builds its thumbnails asynchronously from the transferred bytes,
    /// while retaining a managed URL for relaunch durability.
    func testImportingFromDataAlsoProducesThumbnails() async throws {
        let url = try Fixtures.writeJPEG(
            width: 80, height: 60, orientation: 6, named: "photo.jpg", in: tempDirectory
        )
        let data = try Data(contentsOf: url)

        let libraryFolder = try Fixtures.makeTempDirectory("KromoraImportLibrary")
        let collection = makeTestCollection(libraryFolderURL: libraryFolder)
        collection.addFromData([(name: "photo", data: data)])

        XCTAssertEqual(collection.items.count, 1)
        let item = try XCTUnwrap(collection.items.first)
        XCTAssertEqual(
            item.url?.deletingLastPathComponent().standardizedFileURL,
            libraryFolder.standardizedFileURL
        )
        try await waitUntil("the imported thumbnail") {
            collection.items.first?.thumbnail != nil
        }
        let thumb = try XCTUnwrap(collection.items.first?.thumbnail,
                                  "the data import must produce a thumbnail too")
        XCTAssertGreaterThan(thumb.size.height, thumb.size.width,
                             "and it must be upright, like the folder path's")
        XCTAssertTrue(collection.isActive)
    }

    // MARK: - Helpers

    @discardableResult
    private func writeSolidPNG(
        named name: String,
        width: Int = 64,
        height: Int = 64,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) throws -> URL {
        let url = tempDirectory.appendingPathComponent(name)
        let image = try Fixtures.makeCGImage(
            width: width, height: height, red: red, green: green, blue: blue
        )
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func pixels(of image: NSImage) throws -> [UInt8] {
        var rect = CGRect(origin: .zero, size: image.size)
        return try Pixels.bytes(of: XCTUnwrap(
            image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        ))
    }

    /// The mean RGB of a thumbnail, so a mislabelled one is visible.
    private func dominantChannel(of image: NSImage) throws -> (Int, Int, Int) {
        var rect = CGRect(origin: .zero, size: image.size)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let bytes = try Pixels.bytes(of: cg)
        var r = 0, g = 0, b = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            r += Int(bytes[i]); g += Int(bytes[i + 1]); b += Int(bytes[i + 2])
        }
        let n = max(1, bytes.count / 4)
        return (r / n, g / n, b / n)
    }
}
