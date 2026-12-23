import CoreGraphics
import CoreImage
import XCTest

@testable import KromoraKit

/// The histogram moved in Step 6.
///
/// It used to be `ImageProcessor.histogram(of:)`, fed by `AppViewModel.processedImage` — a
/// full-resolution neutral decode with only the LUT on it. Deleting `processedImage` forced the
/// question, and the answer was to render it through the engine like everything else, so the panel
/// describes the pixels on screen rather than a differently-graded copy of them.
///
/// That split the work in two, and the tests follow the split: the **tally** is pure arithmetic over
/// a byte buffer and is checked against a buffer built by hand; the **render** belongs to the engine
/// and is checked there.
final class HistogramTests: TempDirectoryTestCase {

    // MARK: - The tally, against a hand-built buffer

    /// Known float patches: mid grey bins at its rounded level, 1.0 and above-range values clip
    /// high, negative (out-of-gamut) channels clip as shadows, and NaN reads as 0.
    func testFloatTallyBinsAndClipsKnownPatches() throws {
        let patches: [[Float]] = [
            [0.5, 0.5, 0.5, 1],  // mid grey → bin 128, no clipping
            [1.0, 0.2, 0.2, 1],  // exactly 1.0 → red clipped
            [1.4, 0.2, 0.2, 1],  // extended above 1.0 → red clipped, bins at 255
            [-0.1, -0.2, 0, 1],  // negative → shadow clip
            [.nan, 0, 0, 1],  // NaN → 0, shadow clip
        ]
        let floats = patches.flatMap { $0 }
        let h = try XCTUnwrap(HistogramData(rgbaFloat: floats, width: patches.count, height: 1))

        XCTAssertEqual(h.totalPixelCount, 5)
        XCTAssertEqual(h.red[128], 1)
        XCTAssertEqual(h.red[255], 2)
        XCTAssertEqual(h.clippedRed, 2)
        XCTAssertEqual(h.clippedGreen, 0)
        XCTAssertEqual(h.clippedHighlights, 2)
        XCTAssertEqual(h.clippedShadows, 2)
        XCTAssertEqual(h.samples[0], Float16(0.5))
        XCTAssertEqual(h.samples[3], Float16(1))
        XCTAssertEqual(h.samples[6], Float16(1.4))
        XCTAssertEqual(h.samples[9], Float16(-0.1))
        XCTAssertEqual(h.samples[12], Float16(0), "NaN scope samples use the documented zero value")
    }

    func testHalfTallyMatchesFloatTallyAndHonorsRowPadding() throws {
        // Two pixels per row plus one padding pixel per row.
        let row: [Float16] = [-0.2, 0, 0, 1, 1.3, 0.5, 0.5, 1, 9, 9, 9, 9]
        let h = try XCTUnwrap(
            HistogramData(
                rgbaHalf: row + row, width: 2, height: 2,
                bytesPerRow: 12 * MemoryLayout<Float16>.stride))
        XCTAssertEqual(h.totalPixelCount, 4)
        XCTAssertEqual(h.clippedRed, 2)
        XCTAssertEqual(h.clippedShadows, 2)
        XCTAssertEqual(h.red[255], 2)
        XCTAssertEqual(h.green[128], 2)
    }

    func testShadowClippingBoundaryMatchesRoundedBlackBin() throws {
        let threshold: Float = 0.5 / 255
        let patches: [[Float]] = [
            [threshold.nextDown, threshold.nextDown, threshold.nextDown, 1],
            [threshold, threshold, threshold, 1],
            [threshold.nextUp, threshold.nextUp, threshold.nextUp, 1],
        ]
        let histogram = try XCTUnwrap(
            HistogramData(rgbaFloat: patches.flatMap { $0 }, width: patches.count, height: 1))

        XCTAssertEqual(histogram.red[0], 1)
        XCTAssertEqual(histogram.red[1], 2)
        XCTAssertEqual(histogram.clippedShadows, 1)
    }

    func testFloatTallyRejectsShortBuffer() {
        XCTAssertNil(HistogramData(rgbaFloat: [0, 0, 0, 1], width: 2, height: 1))
    }

    /// Pure red, 32×16. Every pixel counted once per channel, and the Rec.709 luma of pure red
    /// (0.2126) landing in bin 54.
    ///
    /// Built here rather than rendered: a decoder can only be asked for approximately the pixels you
    /// wanted, so an assertion on exact bin *indices* was always partly measuring Core Image. This
    /// measures the arithmetic.
    func testTallyCountsEveryPixelAndComputesRec709Luma() throws {
        let width = 32
        let height = 16
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = 255  // R
            bytes[i + 3] = 255  // A
        }

        let histogram = try XCTUnwrap(HistogramData(rgba8: bytes, width: width, height: height))

        XCTAssertEqual(histogram.binCount, 256)
        XCTAssertEqual(histogram.red.reduce(0, +), width * height)
        XCTAssertEqual(histogram.green.reduce(0, +), width * height)

        XCTAssertEqual(histogram.red[255], width * height)
        XCTAssertEqual(histogram.green[0], width * height)
        XCTAssertEqual(histogram.blue[0], width * height)

        // Rec.709 luma of pure red is 0.2126 → bin 54.
        XCTAssertEqual(histogram.luma.firstIndex { $0 > 0 }, 54)
        XCTAssertEqual(histogram.luma[54], width * height)
        XCTAssertEqual(histogram.clippedHighlights, width * height)
        XCTAssertEqual(histogram.clippedRed, width * height)
        XCTAssertEqual(histogram.clippedGreen, 0)
        XCTAssertEqual(histogram.clippedShadows, 0)
        XCTAssertEqual(histogram.clippedHighlightsFraction, 1)
        XCTAssertEqual(histogram.clippedShadowsFraction, 0)
        XCTAssertEqual(histogram.sampleWidth, width)
        XCTAssertEqual(histogram.sampleHeight, height)
    }

    func testClippingFractionsCountEachPixelOnceAgainstTheSampleTotal() throws {
        let pixels: [[UInt8]] = [
            [255, 255, 255, 255],  // Multiple clipped channels still count once.
            [255, 17, 0, 255],
            [0, 0, 0, 255],
            [0, 0, 255, 255],
            [1, 2, 3, 255],
        ]
        let bytes = pixels.flatMap { $0 }
        let histogram = try XCTUnwrap(HistogramData(rgba8: bytes, width: pixels.count, height: 1))

        XCTAssertEqual(histogram.totalPixelCount, pixels.count)
        XCTAssertEqual(histogram.clippedHighlights, 3)
        XCTAssertEqual(histogram.clippedShadows, 1)
        XCTAssertEqual(histogram.clippedHighlightsFraction, 0.6, accuracy: 0.0001)
        XCTAssertEqual(histogram.clippedShadowsFraction, 0.2, accuracy: 0.0001)
    }

    /// Rows can be padded, and reading past the end of a row would silently tally the wrong bytes.
    /// Two distinct rows plus padding bytes that must never be counted.
    func testTallyHonorsBytesPerRow() throws {
        let width = 2
        let height = 2
        let bytesPerRow = 16  // 8 bytes of pixels + 8 of padding
        var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        // Row 0: two mid-grey pixels. Row 1: two white pixels. Padding: 0x77, which is neither.
        for x in 0..<width {
            bytes[x * 4] = 128
            bytes[x * 4 + 1] = 128
            bytes[x * 4 + 2] = 128
            let row1 = bytesPerRow + x * 4
            bytes[row1] = 255
            bytes[row1 + 1] = 255
            bytes[row1 + 2] = 255
        }
        for row in 0..<height {
            for pad in (width * 4)..<bytesPerRow { bytes[row * bytesPerRow + pad] = 0x77 }
        }

        let histogram = try XCTUnwrap(
            HistogramData(rgba8: bytes, width: width, height: height, bytesPerRow: bytesPerRow)
        )
        XCTAssertEqual(histogram.red[128], 2)
        XCTAssertEqual(histogram.red[255], 2)
        XCTAssertEqual(histogram.red[0x77], 0, "padding bytes must not be tallied")
        XCTAssertEqual(histogram.red.reduce(0, +), 4)
    }

    func testBGRATallySwapsChannelsAndKeepsSpatialSamplesInRGBOrder() throws {
        let histogram = try XCTUnwrap(
            HistogramData(bgra8: [12, 34, 240, 255], width: 1, height: 1)
        )

        XCTAssertEqual(histogram.red[240], 1)
        XCTAssertEqual(histogram.green[34], 1)
        XCTAssertEqual(histogram.blue[12], 1)
        XCTAssertEqual(
            Array(histogram.samples),
            [
                Float16(240.0 / 255), Float16(34.0 / 255), Float16(12.0 / 255),
            ])
    }

    func testPresentationSampleSizePreservesAspectRatioAndCapsLongEdgeAt512() throws {
        let size = try XCTUnwrap(
            HistogramData.presentationSampleSize(width: 4096, height: 2048)
        )

        XCTAssertEqual(size.width, 512)
        XCTAssertEqual(size.height, 256)
        XCTAssertLessThanOrEqual(max(size.width, size.height), 512)
        XCTAssertNil(HistogramData.presentationSampleSize(width: 0, height: 10))
    }

    func testTallyRejectsABufferTooSmallForItsGeometry() {
        let bytes = [UInt8](repeating: 0, count: 4 * 4)  // enough for 4 pixels
        XCTAssertNil(
            HistogramData(rgba8: bytes, width: 4, height: 4),
            "16 bytes cannot hold a 4×4 RGBA8 image")
        XCTAssertNil(HistogramData(rgba8: bytes, width: 0, height: 4))
        XCTAssertNil(
            HistogramData(rgba8: bytes, width: 2, height: 2, bytesPerRow: 4),
            "a row stride narrower than the row itself is not a valid buffer")
    }

    func testNormalizationIgnoresClippingSpikes() {
        // One enormous spike at pure black must not flatten the interior.
        var red = [Int](repeating: 10, count: 256)
        red[0] = 1_000_000
        let data = HistogramData(red: red, green: red, blue: red, luma: red)
        let normalized = data.normalized(.red)
        XCTAssertEqual(
            normalized[1], 1.0, accuracy: 0.001,
            "interior bins should scale to the interior max, not the clipping spike")
        XCTAssertEqual(normalized[0], 1.0, "the spike itself clamps to full height")
    }

    // MARK: - The render, through the engine

    private func makeSource(width: Int, height: Int, named name: String) throws -> ImageSource {
        let url = try Fixtures.writeGradientPNG(
            width: width, height: height, named: name, in: tempDirectory)
        return ImageSource(url: url, nativeExtent: CGSize(width: width, height: height))
    }

    /// `XCTUnwrap` takes an autoclosure, which cannot contain `await` — so the actor hop happens here
    /// and the unwrap happens after it. Same shape as `RenderEngineTests.render`.
    private func tally(
        _ engine: RenderEngine,
        _ source: ImageSource,
        _ document: EditDocument,
        lut: CubeLUT? = nil,
        space: WorkingSpace = .current,
        maxDimension: Int = 64
    ) async throws -> HistogramData {
        let result = await engine.histogram(
            source: source, document: document, lut: lut, scale: .full,
            space: space, maxDimension: maxDimension
        )
        return try XCTUnwrap(result)
    }

    /// `maxDimension` caps the tally buffer, so a big image does not mean a big allocation.
    func testTheEngineTalliesADownscaledRender() async throws {
        let engine = RenderEngine()
        let source = try makeSource(width: 900, height: 600, named: "big.png")

        let histogram = try await tally(engine, source, EditDocument())
        let total = histogram.red.reduce(0, +)
        XCTAssertGreaterThan(total, 0)
        XCTAssertLessThanOrEqual(total, 64 * 64, "the tally should cap at maxDimension²")
        XCTAssertLessThan(total, 900 * 600, "a 900×600 source must not be tallied at full size")
    }

    /// A completed preview image is sufficient input for the Info tally. In particular, the source
    /// is intentionally invalid here: the presented-image overload must not fall back to building
    /// a graph from a source/document pair.
    func testTheEngineTalliesThePresentedImageWithoutRebuildingTheSource() async throws {
        let engine = RenderEngine()
        let image = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(
            to: CGRect(x: 0, y: 0, width: 900, height: 600)
        )

        let result = await engine.histogram(presentedImage: image, space: .sRGB, maxDimension: 64)
        let histogram = try XCTUnwrap(result)

        let total = histogram.red.reduce(0, +)
        XCTAssertGreaterThan(total, 0)
        XCTAssertGreaterThan(
            histogram.red[255], 0,
            "the completed frame should be the tally input")
        XCTAssertGreaterThan(histogram.green[0], 0)
        XCTAssertLessThanOrEqual(total, 64 * 64)
    }

    /// The document reaches the tally. An adjustment that visibly moves the tone must move the
    /// histogram — this is the whole reason the histogram was cut over rather than left reading a
    /// LUT-only image.
    func testTheDocumentReachesTheHistogram() async throws {
        let engine = RenderEngine()
        let source = try makeSource(width: 96, height: 64, named: "src.png")

        let warm = TestImages.warmLUT()
        let neutral = try await tally(engine, source, EditDocument())
        let brightened = try await tally(
            engine, source, EditDocument(adjustments: [.exposure(ev: 1.5)])
        )
        let graded = try await tally(
            engine, source, EditDocument(lut: LUTSettings(lutID: warm.lutID, intensity: 1)),
            lut: warm
        )

        XCTAssertEqual(
            neutral.red.reduce(0, +), brightened.red.reduce(0, +),
            "both should still tally every pixel")
        XCTAssertNotEqual(neutral.red, brightened.red, "an adjustment must move the histogram")
        XCTAssertNotEqual(neutral.red, graded.red, "the LUT must move the histogram")
        XCTAssertNotEqual(
            brightened.red, graded.red,
            "…and the two must not be collapsing to the same render")
    }

    /// The Info histogram consumes the completed preview texture, while the engine's standalone
    /// histogram API rebuilds the graph from the source/document pair. Keep those paths in lockstep
    /// on the edits most likely to expose a precision or working-space mismatch.
    func testPresentedFrameHistogramMatchesRebuildOnExposureAndWhiteBalanceFixtures() async throws {
        let engine = RenderEngine()
        let source = try makeSource(width: 192, height: 128, named: "parity.png")
        let targetSize = CGSize(width: 96, height: 64)
        let maxDimension = 64

        struct Fixture {
            let name: String
            let document: EditDocument
        }

        let fixtures = [
            Fixture(
                name: "high-exposure",
                document: EditDocument(light: LightAdjustments(exposure: 2.5))
            ),
            Fixture(
                name: "warm-white-balance",
                document: EditDocument(
                    adjustments: [.temperatureTint(temp: 3200, tint: -100)]
                )
            ),
            Fixture(
                name: "high-exposure-and-cool-white-balance",
                document: EditDocument(
                    light: LightAdjustments(exposure: 2.5),
                    adjustments: [.temperatureTint(temp: 9000, tint: 100)]
                )
            ),
        ]

        // Recorded against the RGBA16F completed preview texture being re-tallied as RGBA8. The
        // comparison is intentionally per bin rather than a whole-histogram aggregate so a single
        // quantization shift cannot be hidden by cancellation elsewhere in the distribution.
        let recordedMaximumPerBinDistance = 4

        for fixture in fixtures {
            let request = RenderRequest(
                source: source,
                document: fixture.document,
                targetSize: targetSize,
                quality: .preview,
                output: .raster,
                space: .sRGB
            )
            let renderedImage = await engine.makeCIImage(request)
            let presentedImage = try XCTUnwrap(renderedImage)
            let presentedResult = await engine.histogram(
                presentedImage: presentedImage, space: .sRGB, maxDimension: maxDimension
            )
            let presented = try XCTUnwrap(presentedResult)
            let rebuiltResult = await engine.histogram(
                source: source,
                document: fixture.document,
                lut: nil,
                scale: request.renderScale,
                space: .sRGB,
                maxDimension: maxDimension
            )
            let rebuilt = try XCTUnwrap(rebuiltResult)

            let channels: [(name: String, presented: [Int], rebuilt: [Int])] = [
                ("red", presented.red, rebuilt.red),
                ("green", presented.green, rebuilt.green),
                ("blue", presented.blue, rebuilt.blue),
                ("luma", presented.luma, rebuilt.luma),
            ]
            for channel in channels {
                XCTAssertEqual(channel.presented.count, channel.rebuilt.count, fixture.name)
                for (bin, values) in zip(channel.presented, channel.rebuilt).enumerated() {
                    let distance = abs(values.0 - values.1)
                    XCTAssertLessThanOrEqual(
                        distance,
                        recordedMaximumPerBinDistance,
                        "\(fixture.name) \(channel.name) bin \(bin): presented=\(values.0), rebuilt=\(values.1)"
                    )
                }
            }
        }
    }

    /// The histogram is rendered in the working space, like the preview raster it describes. A fixed
    /// sRGB tally would be identical in both.
    func testTheHistogramFollowsTheWorkingSpace() async throws {
        let engine = RenderEngine()
        let source = try makeSource(width: 64, height: 64, named: "space.png")

        let inSRGB = try await tally(engine, source, EditDocument(), space: .sRGB)
        let inP3 = try await tally(engine, source, EditDocument(), space: .displayP3)

        XCTAssertEqual(
            inSRGB.red.reduce(0, +), inP3.red.reduce(0, +), "both should tally every pixel")
        XCTAssertNotEqual(inSRGB.red, inP3.red, "the histogram should follow the render space")
    }

    /// A saturated Display P3 primary is outside sRGB. Tallied in P3 it lands exactly in the top red
    /// bin with empty green/blue; tallied in sRGB it would clip and smear the other channels.
    func testAKnownP3PatchBinsExactlyInP3() async throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let color = try XCTUnwrap(CIColor(red: 1, green: 0, blue: 0, colorSpace: p3))
        let patch = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))

        let tallied = await RenderEngine().histogram(
            presentedImage: patch, space: .displayP3, maxDimension: 16)
        let histogram = try XCTUnwrap(tallied)
        XCTAssertEqual(histogram.red[255], 256)
        XCTAssertEqual(histogram.green[0], 256)
        XCTAssertEqual(histogram.blue[0], 256)
    }

    func testAnUndecodableSourceHasNoHistogram() async {
        let engine = RenderEngine()
        let junk = ImageSource(
            backing: .data(Data("not an image".utf8)), kind: .standard, nativeExtent: .zero)
        let histogram = await engine.histogram(
            source: junk, document: EditDocument(), lut: nil, scale: .full,
            space: .current, maxDimension: 64
        )
        XCTAssertNil(histogram)
    }

    #if os(macOS)
        func testClippingPercentText() {
            XCTAssertEqual(InfoInspectorView.clippingPercentText(0), "0%")
            XCTAssertEqual(InfoInspectorView.clippingPercentText(0.00001), "<0.01%")
            XCTAssertEqual(InfoInspectorView.clippingPercentText(0.0025), "0.25%")
            XCTAssertEqual(InfoInspectorView.clippingPercentText(1.5), "100%")
        }
    #endif
}
