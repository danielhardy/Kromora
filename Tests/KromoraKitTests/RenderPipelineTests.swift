import AppKit
import CoreGraphics
import CoreImage
import XCTest

@testable import KromoraKit

/// Phase 2 Step 3. `RenderPipeline.buildImage` is the function preview and export will both call, so
/// the properties worth pinning are the ones that make that substitution safe:
///
/// - an empty document is the identity (§5), or the migration cannot ship under the old behaviour;
/// - intensity 0 and 1 are exactly "no LUT" and "full LUT", the two endpoints the slider must hit;
/// - the graph is ordered, and the order is the document's;
/// - the scale is applied *early*, which is what makes resolution-independence load-bearing.
final class RenderPipelineTests: TempDirectoryTestCase {

    private var sourceURL: URL!
    private var source: ImageSource!

    override func setUpWithError() throws {
        try super.setUpWithError()
        sourceURL = try Fixtures.writeGradientPNG(
            width: 96, height: 64, named: "src.png", in: tempDirectory)
        source = ImageSource(url: sourceURL, nativeExtent: CGSize(width: 96, height: 64))
    }

    /// The undecorated decode, for comparing a pipeline result against "the source, untouched".
    private func decodedSource() throws -> CIImage {
        try XCTUnwrap(CIImage(contentsOf: sourceURL, options: ImageDecoder.orientedLoadOptions))
    }

    private func build(
        _ document: EditDocument,
        lut: CubeLUT? = nil,
        scale: RenderScale = .full,
        space: WorkingSpace = .current,
        cache: LUTFilterCache? = nil
    ) throws -> CIImage {
        try XCTUnwrap(
            RenderPipeline.buildImage(
                source: source, document: document, lut: lut, scale: scale, space: space,
                lutCache: cache
            ))
    }

    /// A linear-light ramp kept in floating point so the EV property is measured before 8-bit
    /// encoding can hide a one-stop relationship behind gamma and rounding.
    private func linearRamp(width: Int = 256) throws -> CIImage {
        var pixels = [Float](repeating: 0, count: width * 4)
        for x in 0..<width {
            let value = Float(x) / Float(width - 1)
            pixels[x * 4] = value
            pixels[x * 4 + 1] = value
            pixels[x * 4 + 2] = value
            pixels[x * 4 + 3] = 1
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        return try XCTUnwrap(
            CIImage(
                bitmapData: data,
                bytesPerRow: width * 4 * MemoryLayout<Float>.size,
                size: CGSize(width: width, height: 1),
                format: .RGBAf,
                colorSpace: nil
            ))
    }

    private func linearSamples(of image: CIImage, width: Int = 256) throws -> [Float] {
        var pixels = [Float](repeating: 0, count: width * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            Pixels.context.render(
                image,
                toBitmap: base,
                rowBytes: width * 4 * MemoryLayout<Float>.size,
                bounds: CGRect(x: 0, y: 0, width: width, height: 1),
                format: .RGBAf,
                colorSpace: nil
            )
        }
        return stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }
    }

    /// Deterministic floating-point raster with a hard luminance edge and either luminance or
    /// chroma-only high-frequency noise. `CINoiseReduction` is measured before 8-bit encoding.
    private func noisyDetailFixture(chromaNoise: Bool, width: Int = 96, height: Int = 64) -> CIImage {
        var state: UInt32 = 0x714
        var pixels = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                let noise = (Float(state >> 8) / Float(0x00FF_FFFF) - 0.5) * 0.20
                let base: Float = x < width / 2 ? 0.32 : 0.68
                let offset = (y * width + x) * 4
                if chromaNoise {
                    pixels[offset] = base + noise
                    pixels[offset + 1] = base - noise * 0.7
                    pixels[offset + 2] = base - noise * 0.3
                } else {
                    pixels[offset] = base + noise
                    pixels[offset + 1] = base + noise
                    pixels[offset + 2] = base + noise
                }
                pixels[offset + 3] = 1
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        return CIImage(
            bitmapData: data,
            bytesPerRow: width * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: width, height: height),
            format: .RGBAf,
            colorSpace: nil
        )
    }

    private func detailPixels(_ image: CIImage, width: Int = 96, height: Int = 64) -> [Float] {
        var pixels = [Float](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            Pixels.context.render(
                image, toBitmap: base, rowBytes: width * 4 * MemoryLayout<Float>.size,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBAf, colorSpace: nil
            )
        }
        return pixels
    }

    private func detailNoiseEnergy(_ pixels: [Float], chroma: Bool, width: Int = 96, height: Int = 64) -> Double {
        var energy = 0.0
        var count = 0
        for y in 2..<(height - 2) {
            for x in 2..<(width - 2) where abs(x - width / 2) > 3 {
                let offset = (y * width + x) * 4
                let red = Double(pixels[offset])
                let green = Double(pixels[offset + 1])
                let blue = Double(pixels[offset + 2])
                if chroma {
                    energy += (red - green) * (red - green) + (blue - green) * (blue - green)
                } else {
                    let luminance = red * 0.2126 + green * 0.7152 + blue * 0.0722
                    let target = x < width / 2 ? 0.32 : 0.68
                    energy += (luminance - target) * (luminance - target)
                }
                count += 1
            }
        }
        return energy / Double(count)
    }

    private func detailEdgeContrast(_ pixels: [Float], width: Int = 96, height: Int = 64) -> Double {
        func mean(in columns: Range<Int>) -> Double {
            var total = 0.0
            var count = 0
            for y in 0..<height {
                for x in columns {
                    let offset = (y * width + x) * 4
                    total += Double(pixels[offset]) * 0.2126
                        + Double(pixels[offset + 1]) * 0.7152
                        + Double(pixels[offset + 2]) * 0.0722
                    count += 1
                }
            }
            return total / Double(count)
        }
        return mean(in: 55..<60) - mean(in: 36..<41)
    }

    private func detailHighFrequencyEnergy(_ pixels: [Float], width: Int = 96, height: Int = 64) -> Double {
        var energy = 0.0
        var count = 0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let offset = (y * width + x) * 4
                let right = offset + 4
                let below = offset + width * 4
                let centerLuma = Double(pixels[offset]) * 0.2126
                    + Double(pixels[offset + 1]) * 0.7152
                    + Double(pixels[offset + 2]) * 0.0722
                let rightLuma = Double(pixels[right]) * 0.2126
                    + Double(pixels[right + 1]) * 0.7152
                    + Double(pixels[right + 2]) * 0.0722
                let belowLuma = Double(pixels[below]) * 0.2126
                    + Double(pixels[below + 1]) * 0.7152
                    + Double(pixels[below + 2]) * 0.0722
                energy += (rightLuma - centerLuma) * (rightLuma - centerLuma)
                    + (belowLuma - centerLuma) * (belowLuma - centerLuma)
                count += 2
            }
        }
        return energy / Double(count)
    }

    private func ciImage(from thumbnail: CGImage) -> CIImage {
        CIImage(cgImage: thumbnail)
    }

    // MARK: - Identity

    /// The ship gate. `EditDocument()` must produce the source unchanged — not approximately, not
    /// "close enough to look right", but the same pixels the old path decodes.
    func testEmptyDocumentIsTheIdentity() throws {
        let built = try build(EditDocument())
        let expected = try decodedSource()

        XCTAssertEqual(built.extent, expected.extent, "the identity must not resize")
        assertPixelsEqual(
            try Pixels.bytes(of: built), try Pixels.bytes(of: expected),
            "an empty document must render the source unchanged")
    }

    func testNeutralLightIsTheIdentity() throws {
        let built = try build(EditDocument(light: .neutral))
        let expected = try decodedSource()

        assertPixelsEqual(
            try Pixels.bytes(of: built), try Pixels.bytes(of: expected),
            "neutral Light must leave the existing render untouched")
    }

    func testNoiseReductionReducesLuminanceAndChromaNoiseWithoutLosingTheEdge() throws {
        for chromaNoise in [false, true] {
            let input = noisyDetailFixture(chromaNoise: chromaNoise)
            let baseline = detailPixels(input)
            let noiseEnergy = detailNoiseEnergy(baseline, chroma: chromaNoise)
            let detail = DetailAdjustments(
                luminanceNoise: chromaNoise ? 0 : 70,
                colorNoise: chromaNoise ? 70 : 0
            )
            let output = RenderPipeline.applyDetailControls(
                detail, to: input, referenceExtent: input.extent
            )
            let reduced = detailPixels(output)
            let reducedEnergy = detailNoiseEnergy(reduced, chroma: chromaNoise)

            XCTAssertLessThan(
                reducedEnergy, noiseEnergy * 0.8,
                chromaNoise ? "Color NR should reduce chroma noise" : "Luminance NR should reduce luminance noise"
            )
            XCTAssertGreaterThan(
                detailEdgeContrast(reduced), detailEdgeContrast(baseline) * 0.8,
                "Noise reduction should retain at least 80% of the hard-edge contrast"
            )
        }

        let neutral = noisyDetailFixture(chromaNoise: false)
        let zero = RenderPipeline.applyDetailControls(
            .neutral, to: neutral, referenceExtent: neutral.extent
        )
        assertPixelsEqual(
            try Pixels.bytes(of: zero), try Pixels.bytes(of: neutral),
            "zero noise reduction must remain neutral"
        )
    }

    func testNoiseControlValuesSurviveDocumentReopenAndReachTheSharedRenderPath() throws {
        for (control, chromaNoise) in [
            (DetailControl.luminanceNoise, false),
            (DetailControl.colorNoise, true),
        ] {
            let input = noisyDetailFixture(chromaNoise: chromaNoise)
            let baseline = detailPixels(input)
            let baselineEnergy = detailNoiseEnergy(baseline, chroma: chromaNoise)
            var document = EditDocument()
            control.setting(70, in: &document.effects.detail)
            let reopenedDocument = try JSONDecoder().decode(
                EditDocument.self, from: JSONEncoder().encode(document)
            )

            let rendered = RenderPipeline.buildGradedImage(
                developed: input,
                document: reopenedDocument,
                lut: nil,
                spatialReferenceExtent: input.extent
            )
            let renderedEnergy = detailNoiseEnergy(detailPixels(rendered), chroma: chromaNoise)

            XCTAssertLessThan(
                renderedEnergy,
                baselineEnergy * 0.8,
                "\(control.title) should reduce deterministic noise through the shared render path after document reopen"
            )
        }
    }

    func testSharpeningIncreasesFineDetailMonotonicallyAndNeutralPreservesPixels() throws {
        let input = noisyDetailFixture(chromaNoise: false)
        let baseline = detailPixels(input)
        let baselineEnergy = detailHighFrequencyEnergy(baseline)
        var sharpenedEnergies: [Double] = []

        for amount in [25.0, 50.0, 100.0] {
            let output = RenderPipeline.applyDetailControls(
                DetailAdjustments(sharpeningAmount: amount), to: input,
                referenceExtent: input.extent
            )
            let outputPixels = detailPixels(output)
            let outputEnergy = detailHighFrequencyEnergy(outputPixels)
            XCTAssertNotEqual(outputPixels, baseline, "Amount \(amount) must change rendered pixels")
            XCTAssertGreaterThan(outputEnergy, baselineEnergy * 1.05,
                                 "Amount \(amount) should measurably increase fine detail")
            sharpenedEnergies.append(outputEnergy)
        }
        XCTAssertLessThan(sharpenedEnergies[0], sharpenedEnergies[1])
        XCTAssertLessThan(sharpenedEnergies[1], sharpenedEnergies[2])

        let neutral = RenderPipeline.applyDetailControls(
            .neutral, to: input, referenceExtent: input.extent
        )
        assertPixelsEqual(try Pixels.bytes(of: neutral), try Pixels.bytes(of: input),
                          "neutral sharpening must preserve the unsharpened pixels")
    }

    /// KRMA-1202: the sharpening radius is a native-pixel length. Sharpening a half-scale image with
    /// the render scale must land closer to the downsampled native result than ignoring the scale.
    func testSharpeningRadiusIsResolutionIndependentAcrossRenderScales() throws {
        let width = 192, height = 64
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = Float(0.5 + 0.25 * tanh(Double(x - width / 2) / 6))
                let offset = (y * width + x) * 4
                pixels[offset] = value
                pixels[offset + 1] = value
                pixels[offset + 2] = value
            }
        }
        let native = CIImage(
            bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
        let detail = DetailAdjustments(sharpeningRadius: 4, sharpeningAmount: 100)
        func half(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
                .cropped(to: CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        }
        func luma(_ image: CIImage, width w: Int, height h: Int) -> [Float] {
            let p = detailPixels(image, width: w, height: h)
            return (0..<(w * h)).map { p[$0 * 4] }
        }
        let reference = luma(
            half(RenderPipeline.applyDetailControls(
                detail, to: native, referenceExtent: native.extent, renderScale: 1)),
            width: width / 2, height: height / 2)
        let downsampled = half(native)
        let scaled = luma(
            RenderPipeline.applyDetailControls(
                detail, to: downsampled, referenceExtent: downsampled.extent, renderScale: 0.5),
            width: width / 2, height: height / 2)
        let unscaled = luma(
            RenderPipeline.applyDetailControls(
                detail, to: downsampled, referenceExtent: downsampled.extent, renderScale: 1),
            width: width / 2, height: height / 2)
        func maxError(_ a: [Float], _ b: [Float]) -> Float {
            zip(a, b).map { abs($0 - $1) }.max() ?? 0
        }
        XCTAssertLessThan(maxError(scaled, reference), 0.05,
                          "scaled preview sharpening should match the native result within tolerance")
        XCTAssertLessThan(maxError(scaled, reference), maxError(unscaled, reference),
                          "ignoring the render scale must be farther from the native result")
    }

    func testLocalSharpeningUsesTheRenderScale() throws {
        let width = 192, height = 64
        let native = noisyDetailFixture(chromaNoise: false, width: width, height: height)
        let layer = LocalAdjustmentLayer(
            components: [MaskComponent(source: .linear(LinearGradientDefinition()))],
            adjustments: LocalAdjustments(sharpness: 100))
        func sharpen(_ image: CIImage, scale: CGFloat) -> CIImage {
            let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
                .cropped(to: image.extent)
            return RenderPipeline.applyLocalAdjustments(
                [layer], masks: [layer.id: mask], to: image, renderScale: scale)
        }
        func half(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
                .cropped(to: CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        }
        func luma(_ image: CIImage, width w: Int, height h: Int) -> [Float] {
            let pixels = detailPixels(image, width: w, height: h)
            return (0..<(w * h)).map { pixels[$0 * 4] }
        }
        func maxError(_ a: [Float], _ b: [Float]) -> Float {
            zip(a, b).map { abs($0 - $1) }.max() ?? 0
        }

        let reference = luma(half(sharpen(native, scale: 1)), width: width / 2, height: height / 2)
        let downsampled = half(native)
        let scaled = luma(sharpen(downsampled, scale: 0.5), width: width / 2, height: height / 2)
        let unscaled = luma(sharpen(downsampled, scale: 1), width: width / 2, height: height / 2)

        XCTAssertLessThan(maxError(scaled, reference), 0.05,
                          "local sharpening should follow the same native-pixel radius as global Detail")
        XCTAssertLessThan(maxError(scaled, reference), maxError(unscaled, reference),
                          "local sharpening must not retain output-pixel sizing in a reduced render")
    }

    func testRetouchSpotChangesRenderedPixelsAndNeutralRetouchIsIdentity() throws {
        let baseline = try build(EditDocument())
        let neutral = try build(EditDocument(retouch: .neutral))
        assertPixelsEqual(try Pixels.bytes(of: baseline), try Pixels.bytes(of: neutral),
                          "neutral retouch must preserve the source")
        let spot = RetouchSpot(
            mode: .clone,
            region: RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.35, y: 0.5))], radius: 0.12),
            source: .manual(offset: CGVector(dx: 0.35, dy: 0))
        )
        let retouched = try build(EditDocument(retouch: RetouchSettings(spots: [spot])))
        XCTAssertNotEqual(try Pixels.bytes(of: retouched), try Pixels.bytes(of: baseline))
        XCTAssertEqual(retouched.extent, baseline.extent)
    }

    func testManuallySourcedHealAndCloneProduceDifferentLocalFills() throws {
        let region = RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.35, y: 0.5))], radius: 0.12)
        let source = RetouchSource.manual(offset: CGVector(dx: 0.35, dy: 0))
        let heal = RetouchSpot(mode: .heal, region: region, source: source, feather: 0.4)
        let clone = RetouchSpot(mode: .clone, region: region, source: source, feather: 0.4)
        let healed = try Pixels.bytes(of: build(EditDocument(retouch: RetouchSettings(spots: [heal]))))
        let cloned = try Pixels.bytes(of: build(EditDocument(retouch: RetouchSettings(spots: [clone]))))
        XCTAssertNotEqual(healed, cloned, "Heal must apply an exterior-ring color correction")
    }

    func testHealMembraneExcludesPixelsInsideTheHole() throws {
        let width = 96, height = 72
        var first = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 4
            first[i] = UInt8(80 + x); first[i + 1] = UInt8(90 + y); first[i + 2] = 150
        }}
        var second = first
        let centerX = 34, centerY = 36, holeRadius = 7
        for y in 0..<height { for x in 0..<width where (x-centerX)*(x-centerX)+(y-centerY)*(y-centerY) < holeRadius*holeRadius {
            let i = (y * width + x) * 4
            first[i] = 15; first[i + 1] = 20; first[i + 2] = 25
            second[i] = 235; second[i + 1] = 240; second[i + 2] = 245
        }}
        func image(_ bytes: [UInt8]) -> CIImage {
            CIImage(bitmapData: Data(bytes), bytesPerRow: width * 4,
                    size: CGSize(width: width, height: height), format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        let spot = RetouchSpot(
            mode: .heal,
            region: RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.35, y: 0.5))], radius: 0.11),
            source: .manual(offset: CGVector(dx: 0.38, dy: 0)), feather: 0.2
        )
        let renderer = LocalMaskRenderer()
        let a = RetouchRenderer.apply(RetouchSettings(spots: [spot]), to: image(first),
                                      sourceSize: CGSize(width: width, height: height), maskRenderer: renderer)
        let b = RetouchRenderer.apply(RetouchSettings(spots: [spot]), to: image(second),
                                      sourceSize: CGSize(width: width, height: height), maskRenderer: renderer)
        let outputA = try Pixels.bytes(of: a), outputB = try Pixels.bytes(of: b)
        let centerIndex = (centerY * width + centerX) * 4
        for channel in 0..<3 {
            XCTAssertLessThanOrEqual(abs(Int(outputA[centerIndex + channel]) - Int(outputB[centerIndex + channel])), 1,
                                     "Heal replacement tone must not depend on destination pixels under the hole")
        }
    }

    /// The pull/push membrane must select between the local exterior mean and the coarser
    /// propagated estimate (weighted by confidence), not sum them, or a heal over a flat region
    /// compounds across pyramid levels and blows out toward white.
    func testHealOverFlatExteriorDoesNotOvershootDestinationTone() throws {
        let width = 200, height = 160
        var combined = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 4
            let v: UInt8 = x < width / 2 ? 200 : 100
            combined[i] = v; combined[i + 1] = v; combined[i + 2] = v; combined[i + 3] = 255
        }}
        let image = CIImage(bitmapData: Data(combined), bytesPerRow: width * 4,
                             size: CGSize(width: width, height: height), format: .RGBA8,
                             colorSpace: CGColorSpaceCreateDeviceRGB())
        let spot = RetouchSpot(
            mode: .heal,
            region: RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.25, y: 0.5))], radius: 0.06),
            source: .manual(offset: CGVector(dx: 0.5, dy: 0)), feather: 0.1
        )
        let result = RetouchRenderer.apply(RetouchSettings(spots: [spot]), to: image,
                                            sourceSize: CGSize(width: width, height: height),
                                            maskRenderer: LocalMaskRenderer())
        let bytes = try Pixels.bytes(of: result)
        let centerX = Int(0.25 * Double(width)), centerY = height / 2
        let value = Int(bytes[(centerY * width + centerX) * 4])
        XCTAssertLessThan(abs(value - 200), 40,
                          "healed center value \(value) should track the flat destination/exterior tone (~200)")
    }

    func testEyeCorrectionLeavesPixelsOutsideTheEllipseUnchanged() throws {
        let width = 200, height = 160
        let image = CIImage(color: CIColor(red: 0.6, green: 0.5, blue: 0.4))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let baseline = try Pixels.bytes(of: image)
        // Off-center, so a flipped or misplaced mask cannot pass.
        let center = CGPoint(x: 0.3, y: 0.25)
        let radius = 0.1
        for kind in [EyeKind.human, .pet] {
            let eye = EyeCorrection(kind: kind, center: center, radiusX: radius, radiusY: radius,
                                    pupilSize: 100, darken: 50)
            let result = RetouchRenderer.apply(
                RetouchSettings(eyes: [eye]), to: image,
                sourceSize: image.extent.size, maskRenderer: LocalMaskRenderer()
            )
            XCTAssertEqual(result.extent, image.extent)
            let bytes = try Pixels.bytes(of: result)
            let centerX = Int(center.x * Double(width)), centerY = Int(center.y * Double(height))
            let outsideRadius = radius * Double(width) + 1
            var changedOutside = 0
            for y in 0..<height { for x in 0..<width {
                guard hypot(Double(x - centerX), Double(y - centerY)) > outsideRadius else { continue }
                let i = (y * width + x) * 4
                if (0..<4).contains(where: { abs(Int(bytes[i + $0]) - Int(baseline[i + $0])) > 1 }) {
                    changedOutside += 1
                }
            }}
            XCTAssertEqual(changedOutside, 0, "\(kind) eye correction changed pixels outside the ellipse")
            let i = (centerY * width + centerX) * 4
            XCTAssertLessThan(Int(bytes[i]), Int(baseline[i]) - 10, "\(kind) eye center must darken")
        }
    }

    func testRetouchRecipeStaysInOrientedSourceSpaceAcrossGeometry() throws {
        let source = try decodedSource()
        let spot = RetouchSpot(
            mode: .clone,
            region: RetouchRegion(samples: [BrushSample(point: CGPoint(x: 0.3, y: 0.45))], radius: 0.07),
            source: .manual(offset: CGVector(dx: 0.2, dy: -0.1))
        )
        let settings = RetouchSettings(spots: [spot])
        var document = EditDocument(rotation: .clockwise90, retouch: settings)
        document.crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.12, width: 0.72, height: 0.7),
            straightenAngle: 2.5, flipHorizontal: true
        )
        let actual = RenderPipeline.buildImage(
            developed: source, document: document, lut: nil, applyCommittedCrop: false
        )
        let retouchedSource = RetouchRenderer.apply(
            settings, to: source, sourceSize: source.extent.size, maskRenderer: LocalMaskRenderer()
        )
        document.retouch = .neutral
        let expected = RenderPipeline.buildImage(
            developed: retouchedSource, document: document, lut: nil, applyCommittedCrop: false
        )
        assertPixelsEqual(try Pixels.bytes(of: actual), try Pixels.bytes(of: expected),
                          "geometry must transform the already-retouched source")
    }

    func testMasterToneCurveChangesAllRGBChannelsAndRemainsMonotonic() throws {
        let source = try linearRamp()
        let curve = LightToneCurve(points: [
            LightCurvePoint(input: 0.25, output: 0.1),
            LightCurvePoint(input: 0.5, output: 0.7),
            LightCurvePoint(input: 0.75, output: 0.8),
        ])
        let samples = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(toneCurve: curve), to: source
            ))

        // The curve is drawn in sRGB-encoded coordinates (KRMA-1204), so compare encoded values.
        func encoded(_ linear: Float) -> Float {
            linear <= 0.0031308 ? 12.92 * linear : 1.055 * powf(linear, 1 / 2.4) - 0.055
        }
        func ramp(_ index: Int) -> Double { Double(encoded(Float(index) / 255)) }
        XCTAssertEqual(Double(encoded(samples[64])), curve.value(at: ramp(64)), accuracy: 0.01)
        XCTAssertEqual(Double(encoded(samples[128])), curve.value(at: ramp(128)), accuracy: 0.01)
        XCTAssertEqual(Double(encoded(samples[192])), curve.value(at: ramp(192)), accuracy: 0.01)
        for index in 1..<samples.count {
            XCTAssertGreaterThanOrEqual(
                samples[index], samples[index - 1] - 0.002,
                "a monotonic master curve must not reverse at sample "
                    + String(index))
        }
    }

    func testRedToneCurveChangesOnlyRedChannel() throws {
        let source = CIImage(color: CIColor(red: 0.35, green: 0.35, blue: 0.35)).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        let red = LightToneCurve(points: [
            LightCurvePoint(input: 0, output: 0), LightCurvePoint(input: 0.35, output: 0.7),
            LightCurvePoint(input: 1, output: 1)
        ])
        let adjusted = RenderPipeline.applyLight(LightAdjustments(redToneCurve: red), to: source)
        let pixel = try XCTUnwrap(CIContext().createCGImage(adjusted, from: adjusted.extent))
        let bytes = pixel.dataProvider!.data! as Data
        XCTAssertGreaterThan(bytes[0], bytes[1])
        XCTAssertEqual(bytes[1], bytes[2], accuracy: 1)
    }

    func testParametricRegionsChangeTheToneCurveTransfer() throws {
        let source = try linearRamp()
        let neutral = try linearSamples(of: RenderPipeline.applyLight(.neutral, to: source))
        let regional = ParametricToneCurve(highlights: 30, lights: 30, darks: 30, shadows: 30)
        let adjusted = try linearSamples(of: RenderPipeline.applyLight(
            LightAdjustments(parametricCurve: regional), to: source
        ))
        XCTAssertGreaterThan(adjusted[128], neutral[128] + 0.02)
        XCTAssertEqual(adjusted.first ?? -1, neutral.first ?? -2, accuracy: 0.01)
        XCTAssertEqual(adjusted.last ?? -1, neutral.last ?? -2, accuracy: 0.01)
    }

    func testMasterToneCurveDoesNotBlackOutANonZeroOriginSource() throws {
        let source = try linearRamp(width: 64)
        let curve = LightToneCurve(points: [
            LightCurvePoint(input: 0.5, output: 0.65)
        ])
        let expected = RenderPipeline.applyLight(LightAdjustments(toneCurve: curve), to: source)
        let offset = CGAffineTransform(translationX: 240, y: 160)
        let shifted = source.transformed(by: offset)
        XCTAssertGreaterThan(shifted.extent.minX, 1)
        XCTAssertGreaterThan(shifted.extent.minY, 1)

        let curved = RenderPipeline.applyLight(LightAdjustments(toneCurve: curve), to: shifted)
        XCTAssertEqual(curved.extent.minX, shifted.extent.minX, accuracy: 0.001)
        XCTAssertEqual(curved.extent.minY, shifted.extent.minY, accuracy: 0.001)

        let aligned = curved.transformed(by: offset.inverted())
        assertPixelsEqual(
            try Pixels.bytes(of: aligned), try Pixels.bytes(of: expected),
            "tone curve must sample a cropped ROI, not an empty origin-zero tile"
        )
    }

    /// A settled preview renders the visible crop of a large frame. The curve lookup is a 256×1
    /// texture at the origin, sampled by pixel value rather than by destination position. A crop
    /// that does not contain that texture must still evaluate it; otherwise the settled frame is
    /// black while the smaller interactive frame (whose render region still covers the texture)
    /// stays visible.
    func testToneCurveStaysVisibleInACropThatMissesTheLookupTexture() throws {
        let width = 900
        let height = 120
        var pixels = [Float](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            pixels[index * 4] = 0.42
            pixels[index * 4 + 1] = 0.42
            pixels[index * 4 + 2] = 0.42
            pixels[index * 4 + 3] = 1
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let source = try XCTUnwrap(CIImage(
            bitmapData: data,
            bytesPerRow: width * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: width, height: height),
            format: .RGBAf,
            colorSpace: WorkingSpace.current.linearWorkingColorSpace
        ))
        let curve = LightToneCurve(points: [
            LightCurvePoint(input: 0, output: 0),
            LightCurvePoint(input: 0.42, output: 0.82),
            LightCurvePoint(input: 1, output: 1),
        ])
        let curved = RenderPipeline.applyLight(LightAdjustments(toneCurve: curve), to: source)
        let crop = CGRect(x: 520, y: 40, width: 64, height: 32)
        let rendered = try Pixels.bytes(of: curved.cropped(to: crop))
        let red = Int(rendered[0])
        XCTAssertGreaterThan(
            red, 80,
            "a crop away from the curve texture rendered \(red), which is the settled black frame"
        )
    }

    func testToneCurveRenderIsUnchangedAtItsIdentity() throws {
        let source = try linearRamp(width: 96)
        let expected = try Pixels.bytes(of: source)
        let rendered = RenderPipeline.applyLight(
            LightAdjustments(toneCurve: .identity), to: source
        )

        assertPixelsEqual(
            try Pixels.bytes(of: rendered), expected,
            "the diagonal master curve must be an exact no-op")
    }

    // MARK: - Photographic Light properties

    func testOneStopExposureDoublesLinearMidtone() throws {
        let source = try linearRamp()
        let base = try linearSamples(of: source)
        let exposed = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(exposure: 1), to: source
            ))

        for index in [32, 64, 96, 128] {
            XCTAssertEqual(
                exposed[index], min(base[index] * 2, 1), accuracy: 0.015,
                "+1 EV should approximately double linear sample \(index)")
        }
    }

    func testHighlightsAndShadowsAreTonalInverses() throws {
        let source = try linearRamp()
        let base = try linearSamples(of: source)
        let highlights = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(highlights: 60), to: source
            ))
        let shadows = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(shadows: 60), to: source
            ))

        let low = 32
        let high = 224
        XCTAssertGreaterThan(abs(highlights[high] - base[high]), abs(highlights[low] - base[low]))
        XCTAssertGreaterThan(abs(shadows[low] - base[low]), abs(shadows[high] - base[high]))
    }

    func testWhitesAndBlacksTargetOppositeEndsWithAUsefulRolloff() throws {
        let source = try linearRamp()
        let base = try linearSamples(of: source)
        let whites = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(whites: 60), to: source
            ))
        let blacks = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(blacks: 60), to: source
            ))

        let low = 32
        let high = 224
        XCTAssertGreaterThan(
            abs(whites[high] - base[high]), abs(whites[low] - base[low]),
            "Whites should be concentrated in the high end")
        XCTAssertGreaterThan(
            abs(blacks[low] - base[low]), abs(blacks[high] - base[high]),
            "Blacks should be concentrated in the low end")
        XCTAssertGreaterThan(whites[high], base[high], "positive Whites should lift the high end")
        XCTAssertGreaterThan(blacks[low], base[low], "positive Blacks should lift the low end")
    }

    func testEndpointNeutralValuesAreExactNoOpsAndPreserveExtent() throws {
        let source = try linearRamp(width: 96)
        let expected = try Pixels.bytes(of: source)

        for light in [LightAdjustments(whites: 0), LightAdjustments(blacks: 0), .neutral] {
            let rendered = RenderPipeline.applyLight(light, to: source)
            XCTAssertEqual(rendered.extent, source.extent)
            assertPixelsEqual(
                try Pixels.bytes(of: rendered), expected,
                "neutral endpoint controls must be exact no-ops")
        }
    }

    func testEndpointExtremesRemainFiniteMonotonicAndClipAtRasterBoundary() throws {
        let source = try linearRamp()
        let lifted = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(whites: 100), to: source
            ))
        let crushed = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(blacks: -100), to: source
            ))

        for samples in [lifted, crushed] {
            XCTAssertTrue(
                samples.allSatisfy(\.isFinite), "endpoint stages must not produce NaN or infinity")
            for index in 1..<samples.count {
                XCTAssertGreaterThanOrEqual(
                    samples[index], samples[index - 1] - 0.002,
                    "endpoint rolloff must not invert the gradient")
            }
        }

        XCTAssertGreaterThan(
            lifted[224], 0.9, "strong positive Whites should reach the highlight boundary")
        XCTAssertLessThan(crushed[32], 0.1, "strong negative endpoints should crush the low end")

        let liftedBytes = try Pixels.bytes(
            of: RenderPipeline.applyLight(
                LightAdjustments(whites: 100), to: source
            ))
        let crushedBytes = try Pixels.bytes(
            of: RenderPipeline.applyLight(
                LightAdjustments(blacks: -100), to: source
            ))
        XCTAssertEqual(
            liftedBytes[(224 * 4)], 255, "positive Whites should clip only at output encoding")
        XCTAssertEqual(
            crushedBytes[(0 * 4)], 0, "negative Blacks should clip at the black output boundary")
    }

    func testModerateContrastKeepsUsableEndpoints() throws {
        let source = try linearRamp()
        let base = try linearSamples(of: source)
        let contrasted = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(contrast: 50), to: source
            ))

        XCTAssertEqual(contrasted[0], base[0], accuracy: 0.01)
        XCTAssertEqual(contrasted[255], base[255], accuracy: 0.01)
        XCTAssertLessThan(
            contrasted[64], base[64], "positive contrast should deepen the lower midtones")
        XCTAssertGreaterThan(
            contrasted[192], base[192], "positive contrast should lift the upper midtones")
    }

    /// Contrast, Highlights, and Shadows share one tone curve, so opposing values (e.g. negative
    /// Contrast pulling an interior point down while positive Shadows pulls it up) can otherwise
    /// push a lower-tone control point above a higher-tone one. `CIToneCurve` does not enforce
    /// monotonicity itself, so a crossed pair renders as a local tone inversion rather than a
    /// smooth curve. Assert the rendered ramp stays monotonically non-decreasing for the
    /// combination that reproduces the crossing (contrast -100, highlights -100, shadows +100).
    func testCombinedLightControlsStayMonotonic() throws {
        let source = try linearRamp()
        let samples = try linearSamples(
            of: RenderPipeline.applyLight(
                LightAdjustments(contrast: -100, highlights: -100, shadows: 100), to: source
            ))

        for index in stride(from: 1, to: samples.count, by: 1) {
            XCTAssertGreaterThanOrEqual(
                samples[index], samples[index - 1] - 0.002,
                "Light tone curve must not invert tones at ramp index \(index)"
            )
        }
    }

    /// Keep representative rendered samples in the XCTest result for visual inspection while the
    /// numeric properties above protect the behavior in CI. The images are generated per run and
    /// are intentionally not checked into the repository.
    func testPhotographicLightVisualSamples() throws {
        let source = try TestImages.gradient(width: 160, height: 100)
        let samples: [(String, LightAdjustments)] = [
            ("highlights-recovered", LightAdjustments(highlights: -70)),
            ("shadows-lifted", LightAdjustments(shadows: 70)),
            ("underexposed-recovered", LightAdjustments(exposure: -2, highlights: 20, shadows: 65)),
        ]

        for (name, light) in samples {
            let rendered = RenderPipeline.applyLight(light, to: source)
            guard
                let data = Pixels.context.pngRepresentation(
                    of: rendered, format: .RGBA8, colorSpace: WorkingSpace.current.cgColorSpace
                )
            else {
                XCTFail("could not render visual sample \(name)")
                continue
            }
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// **`rawDevelop` is inert for a standard image**, however loudly it is set.
    ///
    /// `developedSource` switches on `source.kind` and hands `rawDevelop` to `CIRAWFilter` on the
    /// `.raw` arm only; the `.standard` arm decodes and scales and never looks at it. That is the
    /// premise `DevelopInspectorView`'s "No develop stage — this image is already rendered" rests
    /// on: if a JPEG's render quietly *did* respond to a develop setting, withholding the controls
    /// would be hiding a real effect rather than declining to offer a missing one. It is also the
    /// premise behind keeping `document.rawDevelop` across image opens (§8.4) — a look auditioned on
    /// a RAW must not smear onto the next JPEG in the folder.
    ///
    /// Needs no RAW, which is the point: it is a claim about the *standard* branch, so it runs
    /// everywhere including CI. Written because the design doc's §6 test table listed a row for it
    /// that was never built, and nothing else in the suite asserted it.
    func testDevelopEditsAreInertForAStandardImage() throws {
        XCTAssertEqual(source.kind, .standard, "precondition: this fixture is a PNG")

        // Every develop knob the panel can reach, at a value far from its decoder default — if any
        // of it leaked into the standard path, a 2000 K white balance alone would recolour the frame.
        var loud = RAWDevelopSettings()
        loud.exposure = 3
        loud.baselineExposure = -2
        loud.shadowBias = 8
        loud.boostAmount = 0
        loud.boostShadowAmount = 2
        loud.neutralTemperature = 2000
        loud.neutralTint = -150
        loud.sharpnessAmount = 1
        loud.contrastAmount = 1
        loud.detailAmount = 3
        loud.moireReductionAmount = 1
        loud.localToneMapAmount = 1
        loud.luminanceNoiseReductionAmount = 1
        loud.colorNoiseReductionAmount = 1
        loud.lensCorrectionEnabled = true
        loud.gamutMappingEnabled = false
        loud.extendedDynamicRangeAmount = 2
        loud.highlightRecoveryEnabled = false
        XCTAssertFalse(loud.isNeutral, "precondition: this would change a RAW")

        // Interleaved rather than sequential: Core Image is not bit-reproducible across
        // time-separated runs (see `Pixels.bytes`).
        let neutral = try build(EditDocument())
        let developed = try build(EditDocument(rawDevelop: loud))

        XCTAssertEqual(developed.extent, neutral.extent, "develop must not resize a standard image")
        assertPixelsEqual(
            try Pixels.bytes(of: developed), try Pixels.bytes(of: neutral),
            "rawDevelop reached a standard image's render — the develop panel is withheld for these "
                + "files on the grounds that there is nothing for it to drive"
        )
    }

    /// The identity has to survive the stages *running* rather than only being skipped: a document
    /// whose nodes are all at their defaults, and a LUT that is the identity cube, must still come out
    /// pixel-for-pixel the same.
    func testNeutralNodesAndAnIdentityCubeAreStillTheIdentity() throws {
        let document = EditDocument(
            adjustments: [
                .neutralExposure, .neutralColorControls, .neutralHighlightShadow,
                .neutralTemperatureTint, .neutralVibrance,
            ],
            lut: LUTSettings(lutID: LUTID(raw: "identity"), intensity: 1)
        )
        let built = try build(document, lut: TestImages.identityLUT())

        assertPixelsEqual(
            try Pixels.bytes(of: built), try Pixels.bytes(of: try decodedSource()),
            "neutral nodes plus an identity cube is still a no-op")
    }

    /// Skipping identity nodes is an optimization, so it has to be invisible. If any of the five
    /// filters were not a true pass-through at its default values, this is where that would show.
    func testSkippingIdentityNodesChangesNothing() throws {
        let neutral: [AdjustmentNode] = [
            .neutralExposure, .neutralColorControls,
            .neutralHighlightShadow, .neutralTemperatureTint,
            .neutralVibrance,
        ]
        let base = try decodedSource()

        for node in neutral {
            // What the pipeline does (skip) …
            let skipped = RenderPipeline.applyAdjustments([node], to: base)
            // … versus actually building the filter, which is what a non-identity value would do.
            let applied = try XCTUnwrap(forcedFilter(for: node, input: base))

            assertPixelsEqual(
                try Pixels.bytes(of: skipped), try Pixels.bytes(of: applied),
                "\(node) is advertised as an identity but the filter changes pixels")
        }
    }

    /// Build the node's filter without the `isIdentity` short-circuit, by nudging the node off its
    /// default and back is not possible — so this reimplements the one line the pipeline skips.
    private func forcedFilter(for node: AdjustmentNode, input: CIImage) -> CIImage? {
        switch node {
        case .exposure(let ev):
            return input.applyingFilter("CIExposureAdjust", parameters: ["inputEV": ev])
        case .colorControls(let b, let c, let s):
            return input.applyingFilter(
                "CIColorControls",
                parameters: [
                    "inputBrightness": b, "inputContrast": c, "inputSaturation": s,
                ])
        case .highlightShadow(let h, let s):
            return input.applyingFilter(
                "CIHighlightShadowAdjust",
                parameters: [
                    "inputHighlightAmount": h, "inputShadowAmount": s,
                ])
        case .temperatureTint(let t, let tint):
            return input.applyingFilter(
                "CITemperatureAndTint",
                parameters: [
                    "inputNeutral": CIVector(x: 6500, y: 0),
                    "inputTargetNeutral": CIVector(x: t, y: tint),
                ])
        case .vibrance(let amount):
            return input.applyingFilter("CIVibrance", parameters: ["inputAmount": amount])
        }
    }

    // MARK: - Intensity endpoints

    /// The other half of the ship gate. Intensity 0 is *exactly* the ungraded image and intensity 1 is
    /// *exactly* the fully graded one — the endpoints have to be exact or the slider lies at its own
    /// extremes, which is where users check whether a look is doing anything.
    func testIntensityEndpointsAreExact() throws {
        let lut = TestImages.warmLUT()
        let ungraded = try Pixels.bytes(of: try build(EditDocument()))
        let fullyGraded = try Pixels.bytes(
            of: try XCTUnwrap(
                lut.apply(to: try decodedSource(), intensity: 1)
            ))

        let atZero = try Pixels.bytes(
            of: try build(
                EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 0)), lut: lut
            ))
        let atOne = try Pixels.bytes(
            of: try build(
                EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 1)), lut: lut
            ))

        assertPixelsEqual(atZero, ungraded, "intensity 0 must be the untouched image")
        assertPixelsEqual(atOne, fullyGraded, "intensity 1 must be the fully graded image")

        // And the endpoints are not the same image — otherwise both assertions above could pass
        // against a pipeline that ignored the LUT entirely.
        assertPixelsDiffer(atZero, atOne, "the LUT must actually change the image")
    }

    /// A strongly non-linear cube (per-channel cubic, with a cross-channel term) so the order of
    /// the Look and a tone edit is unmistakable in the bytes.
    private func curvedLUT() -> CubeLUT {
        let size = 8
        var cube = [SIMD3<Float>]()
        let denom = Float(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let (x, y, z) = (Float(r) / denom, Float(g) / denom, Float(b) / denom)
                    cube.append(SIMD3(x * x * x, min(1, y * y + 0.2 * x * z), sqrt(z)))
                }
            }
        }
        return CubeLUT(cube: cube, size: size, name: "curved")
    }

    /// The Look is a creative grade over the corrected photo: the render equals
    /// `finishing(Look(corrections(developed)))` and measurably differs from the previous
    /// `corrections(Look(developed))`.
    func testLookIsAppliedAfterTheCorrections() throws {
        let lut = curvedLUT()
        let settings = LUTSettings(lutID: lut.lutID, intensity: 1)
        let corrections = EditDocument(
            light: LightAdjustments(exposure: 0.8, contrast: 25),
            color: ColorAdjustments(vibrance: 30, saturation: 20),
            adjustments: [.vibrance(amount: 0.3)]
        )
        var combined = corrections
        combined.lut = settings

        let developed = try decodedSource()
        let cubeFilter = lut.makeFilter()
        let corrected = RenderPipeline.buildGradedImage(
            developed: developed, document: corrections, lut: nil)
        let expected = try XCTUnwrap(lut.apply(to: corrected, intensity: 1, using: cubeFilter))
        let oldOrder = RenderPipeline.buildGradedImage(
            developed: try XCTUnwrap(lut.apply(to: developed, intensity: 1, using: cubeFilter)),
            document: corrections, lut: nil)

        let rendered = try Pixels.bytes(of: try build(combined, lut: lut))
        assertPixelsEqual(rendered, try Pixels.bytes(of: expected),
                          "the Look must grade the corrected image: Look(corrections(developed))")
        assertPixelsDiffer(rendered, try Pixels.bytes(of: oldOrder), byAtLeast: 4,
                           "the previous corrections(Look(developed)) order must no longer be rendered")
    }

    /// Ordered persisted nodes (standard-image white balance, exposure) are core corrections, so they
    /// land before the Look rather than after it and are never skipped.
    func testOrderedNodesPrecedeTheLookAndAreNotDropped() throws {
        let lut = curvedLUT()
        let nodes: [AdjustmentNode] = [
            .temperatureTint(temp: 5200, tint: 12), .exposure(ev: 0.6),
        ]
        let document = EditDocument(
            adjustments: nodes, lut: LUTSettings(lutID: lut.lutID, intensity: 1))
        let developed = try decodedSource()
        let cubeFilter = lut.makeFilter()

        let nodesThenLook = try XCTUnwrap(lut.apply(
            to: RenderPipeline.applyAdjustments(nodes, to: developed),
            intensity: 1, using: cubeFilter))
        let lookThenNodes = RenderPipeline.applyAdjustments(
            nodes, to: try XCTUnwrap(lut.apply(to: developed, intensity: 1, using: cubeFilter)))

        let rendered = try Pixels.bytes(of: try build(document, lut: lut))
        assertPixelsEqual(rendered, try Pixels.bytes(of: nodesThenLook), "nodes feed the Look")
        assertPixelsDiffer(rendered, try Pixels.bytes(of: lookThenNodes), byAtLeast: 4,
                           "nodes must not run after the Look")
        assertPixelsDiffer(
            rendered, try Pixels.bytes(of: try build(EditDocument(lut: document.lut), lut: lut)),
            byAtLeast: 4, "the nodes must still affect the picture")
    }

    /// Light runs before Color, and the ordered nodes follow both. The fixed sub-order is part of the
    /// contract: it is the order these stages had before the Look moved.
    func testCorrectionSubOrderIsLightThenColorThenNodes() throws {
        let document = EditDocument(
            light: LightAdjustments(exposure: 0.5, contrast: 30),
            color: ColorAdjustments(vibrance: 40, saturation: 30),
            adjustments: [.temperatureTint(temp: 5000, tint: -8)]
        )
        let developed = try decodedSource()
        let manual = RenderPipeline.applyAdjustments(
            document.adjustments,
            to: RenderPipeline.applyColor(
                document.color, to: RenderPipeline.applyLight(document.light, to: developed)))
        assertPixelsEqual(
            try Pixels.bytes(of: RenderPipeline.buildCorrectedImage(developed: developed, document: document)),
            try Pixels.bytes(of: manual), "corrections run Light, Color, then the ordered nodes")
    }

    /// Intensity blends between the *corrected* image and the graded result: 0 is corrections only,
    /// 1 is the full Look over them, and an intermediate value is the same crossfade between them.
    func testIntensityBlendsFromTheCorrectedImage() throws {
        let lut = curvedLUT()
        let corrections = EditDocument(
            light: LightAdjustments(exposure: 0.6, contrast: 20), color: ColorAdjustments(saturation: 25))
        let developed = try decodedSource()
        let corrected = RenderPipeline.buildCorrectedImage(developed: developed, document: corrections)
        for intensity in [0.0, 0.35, 1.0] {
            var document = corrections
            document.lut = LUTSettings(lutID: lut.lutID, intensity: intensity)
            let expected = intensity == 0
                ? corrected
                : try XCTUnwrap(lut.apply(to: corrected, intensity: intensity, using: lut.makeFilter()))
            assertPixelsEqual(
                try Pixels.bytes(of: try build(document, lut: lut)), try Pixels.bytes(of: expected),
                "intensity \(intensity) must blend from the corrected image")
        }
    }

    /// An unresolved Look (set ID, no table) renders the corrections and finishing, never blank.
    func testUnresolvedLookRendersCorrectionsAndFinishing() throws {
        var document = EditDocument(
            light: LightAdjustments(exposure: 0.5), effects: EffectsAdjustments(texture: 30))
        let without = try Pixels.bytes(of: try build(document))
        document.lut = LUTSettings(lutID: LUTID(raw: "missing"), intensity: 1)
        assertPixelsEqual(try Pixels.bytes(of: try build(document, lut: nil)), without,
                          "an unresolved Look must render as no Look")
    }

    /// Spatial Effects and Detail finish the Look's output; they are not re-graded by it.
    func testSpatialEffectsAndDetailFollowTheLook() throws {
        let lut = curvedLUT()
        var document = EditDocument(
            light: LightAdjustments(exposure: 0.3),
            effects: EffectsAdjustments(
                texture: 60, clarity: 40, detail: DetailAdjustments(sharpeningAmount: 50)),
            lut: LUTSettings(lutID: lut.lutID, intensity: 1))
        document.effects.vignette = .neutral
        // A fine checkerboard: the smooth gradient fixture gives the spatial stages almost nothing
        // to act on, which would let a wrong order hide inside rounding.
        let checker = CIFilter.checkerboardGenerator()
        checker.color0 = CIColor(red: 0.15, green: 0.2, blue: 0.3)
        checker.color1 = CIColor(red: 0.8, green: 0.7, blue: 0.5)
        checker.width = 3
        let developed = try XCTUnwrap(checker.outputImage).cropped(to: CGRect(x: 0, y: 0, width: 96, height: 64))
        let corrected = RenderPipeline.buildCorrectedImage(developed: developed, document: document)
        let looked = try XCTUnwrap(lut.apply(to: corrected, intensity: 1, using: lut.makeFilter()))
        let finished = RenderPipeline.applyDetailControls(
            document.effects.detail,
            to: RenderPipeline.applySpatialEffects(document.effects, to: looked),
            referenceExtent: developed.extent)
        let finishedThenLook = try XCTUnwrap(lut.apply(
            to: RenderPipeline.applyDetailControls(
                document.effects.detail,
                to: RenderPipeline.applySpatialEffects(document.effects, to: corrected),
                referenceExtent: developed.extent),
            intensity: 1, using: lut.makeFilter()))

        let rendered = try Pixels.bytes(of: RenderPipeline.buildImage(
            developed: developed, document: document, lut: lut))
        assertPixelsEqual(rendered, try Pixels.bytes(of: finished),
                          "finishing is Detail(Effects(Look(corrections)))")
        assertPixelsDiffer(rendered, try Pixels.bytes(of: finishedThenLook), byAtLeast: 3,
                           "Texture/Clarity/Detail must not run before the Look")
    }

    /// The full sequence: corrections → Look → spatial Effects → Detail → ordered local layers →
    /// crop → vignette → grain, with local Exposure acting on the Look's output.
    func testFullSequenceLocalThenCropThenVignetteThenGrain() throws {
        let lut = curvedLUT()
        let crop = CropAdjustments(normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.7, height: 0.7))
        var document = EditDocument(
            light: LightAdjustments(exposure: 0.2),
            effects: EffectsAdjustments(
                texture: 20, vignette: VignetteAdjustments(amount: -40), grain: GrainAdjustments(amount: 30)),
            crop: crop, lut: LUTSettings(lutID: lut.lutID, intensity: 1))
        var localValues = LocalAdjustments.neutral
        localValues.exposure = 1.2
        let layer = LocalAdjustmentLayer(
            components: [MaskComponent(source: .linear(LinearGradientDefinition()))],
            adjustments: localValues)
        XCTAssertTrue(layer.hasVisibleLook)
        document.localAdjustments = [layer]
        let developed = try decodedSource()
        let mask = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.7)).cropped(to: developed.extent)

        let graded = RenderPipeline.buildGradedImage(developed: developed, document: document, lut: lut)
        let local = RenderPipeline.applyLocalAdjustments(
            document.localAdjustments, masks: [layer.id: mask], to: graded)
        let output = RenderStageFacade.buildFinalStages(
            graded: local, document: document, grainSeed: 7)

        // Manual chain, spelled stage by stage.
        let cropped = RenderPipeline.applyCrop(document.crop, to: local)
        let vignetted = RenderPipeline.applyVignette(
            document.effects.vignette, to: cropped, frameExtent: cropped.extent)
        let manual = RenderPipeline.applyGrain(
            document.effects.grain, to: vignetted, seed: 7, frameExtent: cropped.extent)
        assertPixelsEqual(try Pixels.bytes(of: output), try Pixels.bytes(of: manual),
                          "local → crop → vignette → grain")
        assertPixelsDiffer(
            try Pixels.bytes(of: output),
            try Pixels.bytes(of: RenderStageFacade.buildFinalStages(
                graded: graded, document: document, grainSeed: 7)),
            byAtLeast: 4, "precondition: the local layer must change the frame")

        // Local exposure is an RGB operation on the Look's output, not an input to it: a curved
        // Look distinguishes `local(Look(c))` from `Look(local(c))`.
        let corrected = RenderPipeline.buildCorrectedImage(developed: developed, document: document)
        let localAfterLook = RenderPipeline.applyLocalAdjustments(
            document.localAdjustments, masks: [layer.id: mask],
            to: try XCTUnwrap(lut.apply(to: corrected, intensity: 1, using: lut.makeFilter())))
        let localBeforeLook = try XCTUnwrap(lut.apply(
            to: RenderPipeline.applyLocalAdjustments(
                document.localAdjustments, masks: [layer.id: mask], to: corrected),
            intensity: 1, using: lut.makeFilter()))
        assertPixelsDiffer(
            try Pixels.bytes(of: localAfterLook), try Pixels.bytes(of: localBeforeLook), byAtLeast: 4,
            "precondition: the curved Look distinguishes local-before from local-after")
    }

    /// With nothing on the other side of the Look, the order is irrelevant, so a Look-only document
    /// must still equal the Look applied directly to the developed source.
    func testLookOnlyDocumentMatchesTheLookAppliedDirectly() throws {
        let lut = TestImages.warmLUT()
        let document = EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 0.6))
        let developed = try decodedSource()
        let direct = try XCTUnwrap(lut.apply(
            to: developed, intensity: 0.6, using: lut.makeFilter()))

        assertPixelsEqual(try Pixels.bytes(of: try build(document, lut: lut)),
                          try Pixels.bytes(of: direct),
                          "a Look-only document must be just the Look")
    }

    func testIntermediateIntensityLandsBetweenTheEndpoints() throws {
        let lut = TestImages.warmLUT()
        func render(_ intensity: Double) throws -> [UInt8] {
            try Pixels.bytes(
                of: try build(
                    EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: intensity)), lut: lut
                ))
        }
        let atZero = try render(0)
        let atHalf = try render(0.5)
        let atOne = try render(1)

        assertPixelsDiffer(atHalf, atZero, "half strength should differ from none")
        assertPixelsDiffer(atHalf, atOne, "half strength should differ from full")
    }

    /// Out-of-range intensities are clamped rather than extrapolated — a corrupt or hand-edited
    /// document must not be able to produce a wilder grade than the LUT itself.
    ///
    /// Note this property is over-determined, and deliberately so: `LUTSettings.isIdentity` catches
    /// `<= 0` before the LUT stage runs, `CubeLUT.apply` clamps and short-circuits at both ends, and
    /// `CIDissolveTransition` clamps its own time input (measured: 5.0 renders as 1.0, -3.0 as 0.0).
    /// No single-point mutation can break this test, which is a property of the design rather than a
    /// gap in the test.
    func testIntensityIsClamped() throws {
        let lut = TestImages.warmLUT()
        let atOne = try Pixels.bytes(
            of: try build(
                EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 1)), lut: lut
            ))
        let aboveOne = try Pixels.bytes(
            of: try build(
                EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 5)), lut: lut
            ))
        let belowZero = try Pixels.bytes(
            of: try build(
                EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: -3)), lut: lut
            ))

        assertPixelsEqual(aboveOne, atOne, "intensity above 1 should clamp to the full LUT")
        assertPixelsEqual(
            belowZero, try Pixels.bytes(of: try build(EditDocument())),
            "negative intensity should clamp to no LUT")
    }

    /// A document that names a LUT the caller could not resolve renders *without* it rather than
    /// failing. Blanking the preview because a file moved would turn a missing look into a broken app;
    /// reporting belongs at load, once, not per frame.
    func testUnresolvedLUTRendersUngradedRatherThanFailing() throws {
        let document = EditDocument(
            lut: LUTSettings(lutID: LUTID(raw: "/gone/missing.cube"), intensity: 1))
        let built = try build(document, lut: nil)

        assertPixelsEqual(
            try Pixels.bytes(of: built), try Pixels.bytes(of: try decodedSource()),
            "an unresolvable LUT should leave the image ungraded, not nil")
    }

    // MARK: - Ordering

    /// The adjustments array is a pipeline, and the graph has to reflect the document's order rather
    /// than any convenient one.
    ///
    /// The two nodes are chosen so they **cannot** commute: exposure is a multiply in linear light and
    /// `brightness` is an add, so `2x + 0.3` and `2(x + 0.3)` differ by a constant. That matters —
    /// the first draft of this test paired desaturation with brightness and failed, because
    /// desaturation is a weighted average whose weights sum to 1 and therefore
    /// `luma(rgb + k) == luma(rgb) + k`. Two commuting operations prove nothing about ordering.
    func testAdjustmentOrderReachesTheGraph() throws {
        let multiply = AdjustmentNode.exposure(ev: 1.0)
        let add = AdjustmentNode.colorControls(brightness: 0.3, contrast: 1, saturation: 1)

        let forwards = try Pixels.bytes(of: try build(EditDocument(adjustments: [multiply, add])))
        let backwards = try Pixels.bytes(of: try build(EditDocument(adjustments: [add, multiply])))

        assertPixelsDiffer(forwards, backwards, "reordering the nodes must change the render")

        // Asserting only that the two differ is not enough: a pipeline that reversed *every*
        // document would still produce two different images and sail through. So pin which one is
        // which against a graph built by hand in the document's order. (A reversing mutation
        // survived the weaker version of this test.)
        let base = try decodedSource()
        let expected =
            base
            .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.0])
            .applyingFilter(
                "CIColorControls",
                parameters: [
                    "inputBrightness": 0.3, "inputContrast": 1.0, "inputSaturation": 1.0,
                ])
        assertPixelsEqual(
            forwards, try Pixels.bytes(of: expected),
            "the graph must run the nodes in the order the document lists them")
    }

    /// The direction of `temperatureTint`, pinned deliberately.
    ///
    /// With the source neutral pinned at D65 and only `targetNeutral` moving, **raising Kelvin cools
    /// the image** — the inverse of the Lightroom convention. `docs/architecture/engineering.md` leaves the
    /// mapping open on purpose; this test records what ships today so that changing it later is a
    /// deliberate act with a failing test attached, rather than a silent look change.
    ///
    /// Measured on a mid grey: 3200 K → (158,121,74), 6500 K → (128,128,128), 9000 K → (119,128,144).
    func testRaisingKelvinCoolsTheImage() throws {
        let flat = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))

        func channels(_ temp: Double) throws -> (r: Int, g: Int, b: Int) {
            let out = RenderPipeline.applyAdjustments(
                [.temperatureTint(temp: temp, tint: 0)], to: flat)
            let bytes = try Pixels.bytes(of: out)
            return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
        }

        let warm = try channels(3200)
        let neutral = try channels(6500)
        let cool = try channels(9000)

        XCTAssertEqual(neutral.r, neutral.b, accuracy: 1, "6500 K must be the identity")
        XCTAssertGreaterThan(warm.r, warm.b, "below 6500 K should warm the image")
        XCTAssertLessThan(cool.r, cool.b, "above 6500 K should cool it — see PHASE2_SPEC §8.7")
    }

    /// Positive Tint is magenta (green decreases relative to red and blue) and negative Tint is
    /// green, matching the slider track and the RAW decoder's user-facing direction.
    func testTintDirectionMatchesGreenToMagentaTrack() throws {
        let flat = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))

        func magentaAxis(_ tint: Double) throws -> Int {
            let output = RenderPipeline.applyAdjustments(
                [.temperatureTint(temp: 6500, tint: tint)], to: flat)
            let bytes = try Pixels.bytes(of: output)
            return Int(bytes[0]) + Int(bytes[2]) - 2 * Int(bytes[1])
        }

        let neutral = try Pixels.bytes(of: flat)
        let zeroTint = try Pixels.bytes(of: RenderPipeline.applyAdjustments(
            [.temperatureTint(temp: 6500, tint: 0)], to: flat))
        XCTAssertEqual(zeroTint, neutral, "zero Tint must preserve the neutral identity")
        XCTAssertGreaterThan(
            try magentaAxis(80), try magentaAxis(-80),
            "positive Tint should move toward magenta and negative Tint toward green")
    }

    /// The source-aware render path reserves the post-render temperature/tint node for standard
    /// images. This direct graph test keeps the rule testable without requiring a RAW fixture.
    func testRAWRenderingCanIgnoreLegacyPostRenderWhiteBalance() throws {
        let developed = try decodedSource()
        let document = EditDocument(adjustments: [.temperatureTint(temp: 3200, tint: 80)])

        let withoutWhiteBalance = RenderPipeline.buildImage(
            developed: developed,
            document: document,
            lut: nil,
            includePostRenderWhiteBalance: false
        )
        let neutral = RenderPipeline.buildImage(
            developed: developed,
            document: EditDocument(),
            lut: nil,
            includePostRenderWhiteBalance: false
        )

        assertPixelsEqual(
            try Pixels.bytes(of: withoutWhiteBalance),
            try Pixels.bytes(of: neutral),
            "a RAW render must not apply a legacy post-render white-balance node"
        )
    }

    /// Standard images have no RAW decoder, so the same user-facing white-balance intent is carried
    /// by the post-render node. This is the fallback paired with the RAW-domain path above.
    func testStandardRenderingUsesThePostRenderWhiteBalanceFallback() throws {
        let document = EditDocument(adjustments: [.temperatureTint(temp: 3200, tint: 0)])
        let adjusted = try build(document)
        let neutral = try build(EditDocument())

        XCTAssertNotEqual(
            try Pixels.bytes(of: adjusted), try Pixels.bytes(of: neutral),
            "standard white balance must use the post-render fallback"
        )
    }

    func testDuplicateNodesStack() throws {
        let once = try Pixels.bytes(of: try build(EditDocument(adjustments: [.exposure(ev: 0.5)])))
        let twice = try Pixels.bytes(
            of: try build(
                EditDocument(adjustments: [.exposure(ev: 0.5), .exposure(ev: 0.5)])
            ))
        let combined = try Pixels.bytes(
            of: try build(EditDocument(adjustments: [.exposure(ev: 1.0)])))

        assertPixelsDiffer(once, twice, "two exposure nodes must not collapse into one")
        assertPixelsEqual(twice, combined, "stacking +0.5 EV twice should equal +1.0 EV")
    }

    /// Every case has to actually reach a filter. A `switch` arm that fell through to `nil` would be
    /// invisible in the tests above, which only exercise a couple of node kinds.
    func testEveryAdjustmentCaseChangesTheImage() throws {
        let nodes: [AdjustmentNode] = [
            .exposure(ev: 1.0),
            .colorControls(brightness: 0.2, contrast: 1.4, saturation: 0.3),
            .highlightShadow(highlights: 0.3, shadows: 0.8),
            .temperatureTint(temp: 3200, tint: 60),
            .vibrance(amount: 0.9),
        ]
        let base = try Pixels.bytes(of: try build(EditDocument()))

        for node in nodes {
            let rendered = try Pixels.bytes(of: try build(EditDocument(adjustments: [node])))
            assertPixelsDiffer(
                rendered, base, "\(node) should reach a CIFilter and change the image")
        }
    }

    // MARK: - Scale

    /// `.full` is native; `.preview` fits the box. Both run the *same* graph, which is the entire
    /// point — the only difference between a preview and an export is this value.
    func testPreviewScaleFitsTheBoxAndFullDoesNot() throws {
        let full = try build(EditDocument(), scale: .full)
        XCTAssertEqual(full.extent.width, 96)
        XCTAssertEqual(full.extent.height, 64)

        let preview = try build(
            EditDocument(), scale: .preview(maxSize: CGSize(width: 32, height: 32)))
        XCTAssertLessThanOrEqual(preview.extent.width, 32)
        XCTAssertLessThanOrEqual(preview.extent.height, 32)
        XCTAssertGreaterThan(preview.extent.width, 0)

        // Aspect ratio survives: 96×64 is 3:2, and a 32-box should give 32×~21.
        XCTAssertEqual(preview.extent.width / preview.extent.height, 96.0 / 64.0, accuracy: 0.05)
    }

    /// A preview box larger than the image must not magnify it — that would cost pixels for no
    /// detail and push an upscaled image through the LUT.
    func testPreviewLargerThanTheSourceDoesNotUpscale() throws {
        let preview = try build(
            EditDocument(), scale: .preview(maxSize: CGSize(width: 4096, height: 4096)))
        XCTAssertEqual(preview.extent.width, 96)
        XCTAssertEqual(preview.extent.height, 64)
    }

    /// The downscale happens *before* the adjustments, not after. If it were applied at the end, the
    /// nodes would be running on full-resolution pixels and the preview's whole reason to exist —
    /// being cheap — would be gone.
    ///
    /// Observable because a Lanczos-downscaled-then-graded image is not the same as a
    /// graded-then-downscaled one: the resample mixes neighbouring pixels, and a non-linear tone
    /// curve does not commute with that mixing.
    func testTheDownscaleHappensBeforeTheAdjustments() throws {
        let box = CGSize(width: 24, height: 24)
        let document = EditDocument(adjustments: [
            .colorControls(brightness: 0, contrast: 2.5, saturation: 1)
        ])

        let pipeline = try build(document, scale: .preview(maxSize: box))

        // Grade first at full resolution, then downscale — the order the pipeline must NOT use.
        let full = try build(document, scale: .full)
        let factor = RenderScale.preview(maxSize: box).factor(for: CGSize(width: 96, height: 64))
        let gradedThenScaled = full.applyingFilter(
            "CILanczosScaleTransform",
            parameters: [
                "inputScale": factor, "inputAspectRatio": 1.0,
            ])

        XCTAssertEqual(
            pipeline.extent.integral, gradedThenScaled.extent.integral,
            "both orders should land on the same extent, so only the pixels differ")
        assertPixelsDiffer(
            try Pixels.bytes(of: pipeline), try Pixels.bytes(of: gradedThenScaled),
            "scaling after grading would mean the downscale is not early")
    }

    func testPreviewDecodeExtentMatchesPlannerAndFullRemainsNative() throws {
        let url = try Fixtures.writeJPEG(
            width: 600, height: 400, orientation: 1, named: "preview-decode.jpg", in: tempDirectory
        )
        let nativeExtent = CGSize(width: 600, height: 400)
        let source = ImageSource(url: url, nativeExtent: nativeExtent)
        let scale = RenderScale.preview(maxSize: CGSize(width: 120, height: 120))

        let preview = try XCTUnwrap(
            RenderPipeline.developedSource(
                source, rawDevelop: RAWDevelopSettings(), scale: scale
            ))
        XCTAssertEqual(preview.extent.width, 120, accuracy: 2)
        XCTAssertEqual(preview.extent.height, 80, accuracy: 2)

        let fromData = ImageSource(data: try Data(contentsOf: url), nativeExtent: nativeExtent)
        let dataPreview = try XCTUnwrap(
            RenderPipeline.developedSource(
                fromData, rawDevelop: RAWDevelopSettings(), scale: scale
            ))
        XCTAssertEqual(dataPreview.extent.width, preview.extent.width, accuracy: 2)
        XCTAssertEqual(dataPreview.extent.height, preview.extent.height, accuracy: 2)

        let full = try XCTUnwrap(
            RenderPipeline.developedSource(
                source, rawDevelop: RAWDevelopSettings(), scale: .full
            ))
        let preChangeReference = try XCTUnwrap(CIImage(contentsOf: url))
        XCTAssertEqual(
            full.extent.size, preChangeReference.extent.size,
            "full resolution must stay on the native decode path")
        assertPixelsEqual(
            try Pixels.bytes(of: full), try Pixels.bytes(of: preChangeReference), tolerance: 0,
            "full resolution must remain pixel-identical to the pre-change CIImage decode"
        )
    }

    func testPreviewDecodeBakesOrientationLikeTheFilmstrip() throws {
        // Orientations 2 and 3 preserve the aspect ratio, so an extent-only assertion would let a
        // disagreement about mirror/rotation direction pass. The gradient is intentionally
        // asymmetric so the pixel comparison catches those transforms.
        let jpegCases: [(url: URL, orientation: Int)] = try [2, 3, 6].map { orientation in
            (
                try Fixtures.writeGradientJPEG(
                    width: 80, height: 60, orientation: orientation,
                    named: "preview-orientation-\(orientation).jpg", in: tempDirectory
                ),
                orientation
            )
        }
        var cases = jpegCases
        if let heicURL = try Fixtures.writeGradientHEIC(
            width: 80, height: 60, orientation: 6,
            named: "preview-orientation-heic.heic", in: tempDirectory
        ) {
            cases.append((heicURL, 6))
        }

        for (url, orientation) in cases {
            let displayedSize =
                [5, 6, 7, 8].contains(orientation)
                ? CGSize(width: 60, height: 80)
                : CGSize(width: 80, height: 60)
            let source = ImageSource(url: url, nativeExtent: displayedSize)
            let preview = try XCTUnwrap(
                RenderPipeline.developedSource(
                    source, rawDevelop: RAWDevelopSettings(),
                    scale: .preview(maxSize: CGSize(width: 40, height: 40))
                ))
            let thumbnail = try XCTUnwrap(Thumbnails.generateCGImage(from: url, maxPixelSize: 40))
            let thumbnailImage = ciImage(from: thumbnail)
            let commonSize = preview.extent.integral.size

            XCTAssertEqual(
                thumbnailImage.extent.size, commonSize,
                "orientation \(orientation) thumbnail geometry should match preview")
            assertPixelsEqual(
                try Pixels.bytes(of: RenderPipeline.resized(preview, to: commonSize)),
                try Pixels.bytes(of: RenderPipeline.resized(thumbnailImage, to: commonSize)),
                tolerance: 4,
                "orientation \(orientation) preview pixels should match the filmstrip thumbnail"
            )
        }
    }

    func testPreviewDecodeWithZeroDimensionNativeExtentUsesFallbackAndRejectsCorruptInput() throws {
        let validURL = try Fixtures.writeGradientPNG(
            width: 80, height: 60, named: "zero-native-extent.png", in: tempDirectory
        )
        let validSource = ImageSource(url: validURL, nativeExtent: .zero)
        let previewScale = RenderScale.preview(maxSize: CGSize(width: 40, height: 40))

        // A zero native extent disables the thumbnail fast path, but a valid source must still use
        // the established CIImage fallback and downscale successfully.
        XCTAssertNotNil(
            RenderPipeline.developedSource(
                validSource, rawDevelop: RAWDevelopSettings(), scale: previewScale
            ))

        // The same fallback must retain the old corrupt-input behavior instead of turning the
        // thumbnail guard into a successful-looking empty render.
        let corruptSource = ImageSource(
            backing: .data(Data("not an image".utf8)), kind: .standard, nativeExtent: .zero
        )
        XCTAssertNil(
            RenderPipeline.developedSource(
                corruptSource, rawDevelop: RAWDevelopSettings(), scale: previewScale
            ))
    }

    // MARK: - Colour space

    /// The cube is interpolated in its authoring space: two tables with the same numbers and different
    /// stamps must render differently, while the render target's space leaves the cube alone.
    func testAuthoringSpaceReachesTheCube() throws {
        let srgbLUT = TestImages.warmLUT(authoringSpace: .sRGB)
        let p3LUT = TestImages.warmLUT(authoringSpace: .displayP3)
        let document = EditDocument(lut: LUTSettings(lutID: srgbLUT.lutID, intensity: 1))

        // Rasterize both through the SAME space, so only the interpolation differs.
        let inSRGB = try Pixels.bytes(of: try build(document, lut: srgbLUT, space: .sRGB), space: .sRGB)
        let inP3 = try Pixels.bytes(of: try build(document, lut: p3LUT, space: .sRGB), space: .sRGB)

        assertPixelsDiffer(inSRGB, inP3, "the cube's authoring space should change the result")
    }

    // MARK: - Source backing

    /// A Photos import and the same image on disk must render identically — the `.data` case exists
    /// so those imports work at all, and it would be a poor fix if it took a different path.
    func testDataBackedAndURLBackedSourcesAgree() throws {
        let data = try Data(contentsOf: sourceURL)
        let fromData = ImageSource(data: data, nativeExtent: CGSize(width: 96, height: 64))
        let lut = TestImages.warmLUT()
        let document = EditDocument(
            adjustments: [.exposure(ev: 0.4)],
            lut: LUTSettings(lutID: lut.lutID, intensity: 0.7)
        )

        let viaURL = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: source, document: document, lut: lut, scale: .full
            ))
        let viaData = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: fromData, document: document, lut: lut, scale: .full
            ))

        assertPixelsEqual(
            try Pixels.bytes(of: viaURL), try Pixels.bytes(of: viaData),
            "the same image should render the same whether it arrived as a file or bytes")
    }

    /// B1, the worst bug this app has had, was `CIImage` ignoring the EXIF orientation tag: portrait
    /// JPEGs previewed and *exported* on their side while their thumbnails stood upright. The new
    /// pipeline is a second decode path and would reintroduce it for free if it skipped
    /// `orientedLoadOptions`. Neither the gradient PNG nor the RAW fixture carries a tag, so without
    /// this nothing in Step 3 would notice.
    func testOrientationIsBakedLikeTheOldPath() throws {
        // An 80×40 landscape buffer tagged "rotate 90° CW to display" — what a camera writes when it
        // was held on end. It must come out 40×80.
        let url = try Fixtures.writeJPEG(
            width: 80, height: 40, orientation: 6,
            named: "portrait.jpg", in: tempDirectory)
        let tagged = ImageSource(url: url, nativeExtent: CGSize(width: 40, height: 80))

        let built = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: tagged, document: EditDocument(), lut: nil, scale: .full
            ))
        XCTAssertEqual(built.extent.width, 40, "the pipeline must honour the orientation tag")
        XCTAssertEqual(built.extent.height, 80)

        // The bytes path has to agree — a Photos import of the same file is the same picture.
        let fromData = ImageSource(
            data: try Data(contentsOf: url),
            nativeExtent: CGSize(width: 40, height: 80))
        let viaData = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: fromData, document: EditDocument(), lut: nil, scale: .full
            ))
        XCTAssertEqual(viaData.extent, built.extent, "bytes and file must agree on orientation")
    }

    func testUndecodableSourceReturnsNil() throws {
        let junk = ImageSource(
            backing: .data(Data("not an image".utf8)), kind: .standard, nativeExtent: .zero)
        XCTAssertNil(
            RenderPipeline.buildImage(
                source: junk, document: EditDocument(), lut: nil, scale: .full
            ))

        let missing = ImageSource(
            url: tempDirectory.appendingPathComponent("nope.png"),
            nativeExtent: CGSize(width: 10, height: 10))
        XCTAssertNil(
            RenderPipeline.buildImage(
                source: missing, document: EditDocument(), lut: nil, scale: .full
            ))
    }

    // MARK: - Cache equivalence

    /// The cache is an optimization and must not be observable in the output.
    func testACachedFilterRendersTheSameAsAFreshOne() throws {
        let lut = TestImages.warmLUT()
        let document = EditDocument(lut: LUTSettings(lutID: lut.lutID, intensity: 0.6))
        let cache = LUTFilterCache()

        let uncached = try Pixels.bytes(of: try build(document, lut: lut))
        let cached = try Pixels.bytes(of: try build(document, lut: lut, cache: cache))
        // Second time through, the filter comes back from the cache rather than being built.
        let cachedAgain = try Pixels.bytes(of: try build(document, lut: lut, cache: cache))

        assertPixelsEqual(cached, uncached, "a cached cube filter must render identically")
        assertPixelsEqual(cachedAgain, uncached, "and still identically on the cache hit")
        XCTAssertEqual(cache.count, 1)
    }

    // MARK: - RAW

    /// RAW develop reaches the decoder through the pipeline, and the preview scale reaches
    /// `CIRAWFilter.scaleFactor` rather than being applied afterwards. Skipped without a local RAW.
    func testRAWDevelopAndScaleReachTheDecoder() throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW to develop; see Fixtures.localRAWURL")
        }
        let rawSource = ImageSource(url: rawURL, nativeExtent: .zero)
        XCTAssertEqual(rawSource.kind, .raw)

        let neutral = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: rawSource, document: EditDocument(),
                lut: nil, scale: .preview(maxSize: CGSize(width: 400, height: 400))
            ))
        let brightened = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: rawSource,
                document: EditDocument(rawDevelop: RAWDevelopSettings(exposure: 1.5)),
                lut: nil, scale: .preview(maxSize: CGSize(width: 400, height: 400))
            ))

        XCTAssertEqual(neutral.extent, brightened.extent, "develop must not change geometry")
        assertPixelsDiffer(
            try Pixels.bytes(of: neutral), try Pixels.bytes(of: brightened),
            "rawDevelop.exposure must reach CIRAWFilter through the pipeline")

        // And the scale really shrank the decode: `nativeExtent` was passed as .zero above, so this
        // can only have come from the decoder's own nativeSize.
        XCTAssertLessThanOrEqual(neutral.extent.width, 400)
        XCTAssertLessThanOrEqual(neutral.extent.height, 400)
        XCTAssertGreaterThan(neutral.extent.width, 0)
    }

    /// A neutral document over a RAW must match `developRAWNeutral` — the baseline the whole
    /// migration promises not to move.
    func testNeutralRAWMatchesTheExistingNeutralBaseline() throws {
        guard let rawURL = Fixtures.localRAWURL else {
            throw XCTSkip("no local RAW to develop; see Fixtures.localRAWURL")
        }
        let rawSource = ImageSource(url: rawURL, nativeExtent: .zero)

        // Interleaved, not sequential: Core Image is not bit-reproducible across time-separated runs.
        let viaPipeline = try XCTUnwrap(
            RenderPipeline.buildImage(
                source: rawSource, document: EditDocument(), lut: nil, scale: .full
            ))
        let viaProcessor = try XCTUnwrap(ImageDecoder.developRAWNeutral(at: rawURL))

        XCTAssertEqual(viaPipeline.extent, viaProcessor.extent)
        assertPixelsEqual(
            try Pixels.bytes(of: viaPipeline), try Pixels.bytes(of: viaProcessor),
            "a neutral document must reproduce today's neutral RAW render")
    }
}
