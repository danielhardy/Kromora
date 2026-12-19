import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import ImageIO
import simd

/// Derives a 3D LUT from a (RAW, JPG) pair by sampling pixel correspondences
/// after rendering the RAW through the same default `CIRAWFilter` pipeline that
/// the rest of Kromora uses to render RAWs. The derived LUT therefore drops back
/// into the existing `CIColorCubeWithColorSpace` apply path with no baseline
/// mismatch.
///
/// Pipeline:
///   1. Render RAW with default CIRAWFilter → CIImage (the "neutral baseline"
///      that Kromora itself would feed to a cube filter)
///   2. Decode JPG → CIImage
///   3. Lanczos-scale the RAW render down to JPG dimensions
///   4. Box-blur the JPG to compute an edge mask (sharpening contaminates
///      chroma at high frequencies)
///   5. Render all three to RGBA8 byte buffers in the authoring space
///   6. Find integer-pixel alignment via brute-force normalized cross-correlation on
///      a center patch, and refuse the pair when the best match falls below the gate
///   7. Sample N random pixels; keep ones in smooth (low-edge) regions
///   8. Accumulate samples into an N³ cube (sum + count per cell)
///   9. Fit the cube as a confidence-weighted, 3D-smoothed offset from identity, so cells
///      with few or no samples fade toward identity instead of being trusted or anchored
///  10. Build the report: tone curve, saturation ratio, sharpening estimate,
///      coverage %, alignment shift, EXIF camera info
struct RecipeExtractor {

    struct Options {
        var cubeSize: Int = 33
        var blurRadius: Float = 3
        /// Edge-mask threshold in 0…1 luma-difference space.
        /// 2/255 ≈ 0.0078 — anything sharper than that is an edge.
        var edgeThreshold: Float = 2.0 / 255.0
        /// Number of random pixel coordinates to draw before edge-masking.
        /// A 5-10x oversample factor leaves ~200k usable samples.
        var randomDrawCount: Int = 2_000_000
        /// Maximum smooth-region samples to actually accumulate.
        var samplesTarget: Int = 200_000
        /// How the sparse per-cell means become a continuous cube.
        var regularization = Regularization()
        /// Half-window for the alignment search (±N pixels).
        var alignmentSearchRadius: Int = 4
        /// Lowest normalized cross-correlation (−1…1) the best alignment may reach before the pair is
        /// rejected as not showing the same frame. A pair that is cropped, scaled or rotated relative
        /// to the RAW cannot be registered by an integer shift, so it correlates poorly everywhere.
        /// Measured on the center patch: the same-frame street pair (DSC03293) reaches 0.89 and the
        /// cropped pair (DSC03161) 0.38, so 0.6 sits between them. Set to −1 to disable the gate.
        var minimumAlignmentCorrelation: Float = 0.6
        /// Longest side, in pixels, that the pair is analyzed at. Sampling is
        /// statistical — 200k samples off a 3000px render describe the color
        /// mapping just as well as 200k off a 9000px one, and three
        /// full-resolution RGBA8 buffers (raw + jpg + blurred) cost ~700 MB on a
        /// 60 MP pair. Set to 0 to analyze at native resolution.
        var workingLongEdge: Int = 3000
        /// Largest relative aspect-ratio difference tolerated between the RAW
        /// and the JPG before the pair is rejected as mismatched.
        var aspectTolerance: CGFloat = 0.01
        /// The space the pair is compared in and the cube is stamped with. Defaults to Display P3
        /// (`WorkingSpace.current`); an sRGB fit renders both images in sRGB.
        var authoringSpace: WorkingSpace = .current
    }

    /// Parameters of the regularized cube fit (see `buildCube`).
    ///
    /// The fit estimates, per cell, the offset from identity as a Gaussian-weighted mean of
    /// nearby cells' offsets, each cell counted by its sample count (capped at `saturationSamples`),
    /// plus `priorWeight` of pseudo-evidence that the offset is zero. A color backed by little
    /// evidence therefore stays near identity, and the offset fades continuously to zero away from
    /// sampled colors.
    struct Regularization: Equatable {
        /// Most samples a single cell may contribute as evidence. Bounds how far one heavily
        /// sampled color can push its offset into its neighbors.
        var saturationSamples: Float = 128
        /// Standard deviation of the 3D Gaussian, in cube cells. Sets how far a sampled color's
        /// offset reaches and how gradually it fades.
        var sigma: Float = 1.5
        /// Pseudo-evidence for "no offset", in the same units as the blurred sample count.
        /// The Gaussian is normalized over a 3D window, so one isolated sample contributes only
        /// about 0.02 after blurring; at 0.4 a lone sample keeps under 5% of its offset, while a
        /// cell with tens of samples or neighbors keeps nearly all of it. A prior scaled to a
        /// fully trusted neighborhood instead (0.1 in units of a 0…1 confidence) shrank real
        /// offsets too, because photographs populate only a thin surface of the color cube: it
        /// raised the DSC03293 round-trip error from 6.6 to 13.4/255.
        var priorWeight: Float = 0.4
    }

    /// How the accepted samples were distributed, kept to explain a low coverage figure.
    struct SamplingSummary: Equatable {
        /// Random pixel coordinates drawn before edge masking.
        var draws: Int
        /// Draws discarded by the edge mask.
        var edgeRejected: Int
        /// Share (0…1) of accepted samples that fell in the 16 most-populated cells.
        var topCellShare: Float

        var edgeRejectedFraction: Float { draws > 0 ? Float(edgeRejected) / Float(draws) : 0 }
    }

    enum ExtractorError: LocalizedError {
        case cannotLoadRAW(String)
        case cannotLoadJPG(String)
        case renderFailed(String)
        case zeroSamples
        case geometryMismatch(raw: CGSize, jpg: CGSize)
        /// The best alignment correlates below `minimumAlignmentCorrelation`: the JPG does not show
        /// the RAW's frame at the same scale and position.
        case alignmentFailed(correlation: Float)

        var errorDescription: String? {
            switch self {
            case .cannotLoadRAW(let n): return "Cannot load RAW: \(n)"
            case .cannotLoadJPG(let n): return "Cannot load JPG: \(n)"
            case .renderFailed(let s):  return "Render failed: \(s)"
            case .zeroSamples:          return "No usable samples found in the smooth regions of the image"
            case .geometryMismatch(let raw, let jpg):
                return """
                    RAW and JPG have different shapes \
                    (\(Int(raw.width))×\(Int(raw.height)) vs \(Int(jpg.width))×\(Int(jpg.height))). \
                    They must be the same frame at the same aspect ratio — check for an in-camera \
                    crop mode, a rotated JPG, or a mismatched pair.
                    """
            case .alignmentFailed(let correlation):
                return """
                    The JPG does not line up with the RAW (match \(String(format: "%.2f", correlation)), \
                    where 1.00 is a perfect match). It is probably cropped, scaled or rotated relative \
                    to the RAW, or it is a different frame. Export the JPG from the same uncropped frame \
                    and try again.
                    """
            }
        }
    }

    /// The integer shift that registers the JPG onto the RAW render, and how well it matched.
    struct Alignment {
        var dx: Int
        var dy: Int
        /// Normalized cross-correlation of the center patch at this shift, −1…1.
        var correlation: Float
    }

    struct Result {
        let cube: [SIMD3<Float>]   // size³ entries, R fastest
        let size: Int
        let report: RecipeReport
        /// The space `cube` was fit in; the Look must be stamped and interpolated in it.
        var authoringSpace: WorkingSpace = .current
        var sampling = SamplingSummary(draws: 0, edgeRejected: 0, topCellShare: 0)
    }

    /// Run the full extraction pipeline. Safe to call from a background task.
    /// `progress` is invoked with values in [0,1] and a short stage label.
    /// `isCancelled` is polled between stages and inside the sample loop; when
    /// it returns true the pipeline throws `CancellationError`.
    static func derive(
        rawURL: URL,
        jpgURL: URL,
        options: Options = Options(),
        progress: ((Double, String) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> Result {

        let context = RenderEngineResources.makeOneShotContext(preferMetal: true)

        func checkCancelled() throws {
            if isCancelled?() == true { throw CancellationError() }
        }

        progress?(0.05, "Loading RAW…")

        // 1. RAW → CIImage at neutral CIRAWFilter defaults. Routed through the
        //    single shared helper on ImageDecoder so the derive baseline
        //    can't drift from the render path — and stays independent of any
        //    user develop settings.
        guard let rawImage = ImageDecoder.developRAWNeutral(at: rawURL) else {
            throw ExtractorError.cannotLoadRAW(rawURL.lastPathComponent)
        }

        progress?(0.15, "Loading JPG…")
        try checkCancelled()

        // 2. JPG → CIImage. CIImage interprets the embedded color space, and
        //    `orientedLoadOptions` bakes in the EXIF orientation so a portrait
        //    JPG isn't compared sideways against the RAW render — `developRAWNeutral`
        //    uses the same display-oriented `CIRAWFilter` output, without baking
        //    the tag a second time.
        guard let jpgImage = CIImage(contentsOf: jpgURL, options: ImageDecoder.orientedLoadOptions) else {
            throw ExtractorError.cannotLoadJPG(jpgURL.lastPathComponent)
        }

        // The two files must describe the same frame. If they don't — an
        // in-camera crop mode, a rotated JPG, or simply the wrong file picked —
        // the Lanczos step below would silently stretch one onto the other and
        // produce a garbage cube behind a plausible-looking report. Reject it.
        let rawSize = rawImage.extent.size
        let jpgSize = jpgImage.extent.size
        guard rawSize.width > 0, rawSize.height > 0, jpgSize.width > 0, jpgSize.height > 0 else {
            throw ExtractorError.geometryMismatch(raw: rawSize, jpg: jpgSize)
        }
        let rawAspect = rawSize.width / rawSize.height
        let jpgAspect = jpgSize.width / jpgSize.height
        guard abs(rawAspect - jpgAspect) / jpgAspect <= options.aspectTolerance else {
            throw ExtractorError.geometryMismatch(raw: rawSize, jpg: jpgSize)
        }

        // 3–6. Scale both frames onto one analysis extent, render the measurement buffers and
        //      register the JPG onto the RAW. Refuses a pair that does not line up.
        let registration = try register(
            raw: rawImage, jpg: jpgImage, options: options, context: context,
            progress: progress, isCancelled: isCancelled
        )
        let alignment = registration.alignment

        progress?(0.60, "Sampling…")
        try checkCancelled()

        // 7. Random-sample then keep smooth regions.
        // The actual loop lives in `runSampleLoop` so the type-checker doesn't
        // have to chew through 100+ lines of arithmetic in one expression.
        let stats = runSampleLoop(
            rawBuf: registration.rawBuf,
            jpgBuf: registration.jpgBuf,
            blurBuf: registration.blurBuf,
            alignment: alignment,
            options: options,
            isCancelled: isCancelled
        )

        try checkCancelled()

        guard stats.sampleCount > 0 else {
            throw ExtractorError.zeroSamples
        }
        let sampleCount = stats.sampleCount
        let sums = stats.sums
        let counts = stats.counts
        let cubeN = options.cubeSize
        let cubeCells = cubeN * cubeN * cubeN
        let dx = alignment.dx
        let dy = alignment.dy

        progress?(0.80, "Building cube…")

        try checkCancelled()
        // 8 + 9. Average, then fit the confidence-weighted, smoothed offset from identity
        let cube = buildCube(
            sums: sums,
            counts: counts,
            size: cubeN,
            regularization: options.regularization
        )

        // Coverage: % of cells that received any direct samples
        var directlyFilled = 0
        for c in counts where c > 0 { directlyFilled += 1 }
        let coverage = Float(directlyFilled) / Float(cubeCells) * 100

        // Sharpening ratio: mean high-frequency energy in the JPG over the same
        // in the neutral RAW render. Both sums come from the SAME accepted
        // samples using the SAME operator (squared horizontal neighbor
        // difference on the aligned pair), so the quotient is a real ratio.
        // A small floor avoids divide-by-zero on a flat frame.
        let sharpRatio: Float
        if stats.rawHFEnergy > 1 {
            sharpRatio = Float(stats.jpgHFEnergy / stats.rawHFEnergy)
        } else {
            sharpRatio = 1
        }

        // Saturation ratio (smooth-region chroma)
        let satRatio: Float
        if stats.rawChromaSum > 0.001 {
            satRatio = Float(stats.jpgChromaSum / stats.rawChromaSum)
        } else {
            satRatio = 1
        }

        try checkCancelled()
        progress?(0.92, "Reading EXIF…")
        let cameraInfo = readCameraInfo(from: jpgURL)

        // Build tone curve points
        var tonePoints: [RecipeReport.ToneCurvePoint] = []
        let toneBins = stats.toneCounts.count
        for b in 0..<toneBins where stats.toneCounts[b] > 0 {
            let n = Float(stats.toneCounts[b])
            tonePoints.append(.init(
                input:   stats.toneSumIn[b] / n,
                outputR: stats.toneSumR[b]  / n,
                outputG: stats.toneSumG[b]  / n,
                outputB: stats.toneSumB[b]  / n
            ))
        }

        let report = RecipeReport(
            toneCurve: tonePoints,
            saturationRatio: satRatio,
            sharpeningRatio: sharpRatio,
            sampleCount: sampleCount,
            cubeCoveragePercent: coverage,
            alignmentShift: (dx: dx, dy: dy),
            alignmentCorrelation: alignment.correlation,
            cameraInfo: cameraInfo
        )

        try checkCancelled()
        progress?(1.0, "Done")

        let topShare = counts.sorted(by: >).prefix(16).reduce(0) { $0 + Int($1) }
        let sampling = SamplingSummary(
            draws: stats.drawCount,
            edgeRejected: stats.edgeRejected,
            topCellShare: Float(topShare) / Float(sampleCount)
        )

        return Result(
            cube: cube, size: cubeN, report: report,
            authoringSpace: options.authoringSpace, sampling: sampling
        )
    }

    /// The measurement buffers for one pair, with the JPG registered onto the RAW.
    struct Registration {
        let rawBuf: ByteBuffer
        let jpgBuf: ByteBuffer
        /// Box-blurred JPG; |jpg − blurred| is the edge proxy.
        let blurBuf: ByteBuffer
        let alignment: Alignment
    }

    /// Scale both decoded frames onto one analysis extent, render the measurement buffers, and find
    /// the integer shift that registers the JPG onto the RAW. Throws `alignmentFailed` when that best
    /// shift still correlates below `options.minimumAlignmentCorrelation`: a pair that is cropped,
    /// scaled or rotated relative to the RAW, or a different frame altogether.
    ///
    /// Internal rather than private so `RecipeExtractorTests` can drive the gate with generated
    /// frames; deriving from a real pair would need a RAW fixture in the repo.
    static func register(
        raw rawImage: CIImage,
        jpg jpgImage: CIImage,
        options: Options,
        context: CIContext,
        progress: ((Double, String) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> Registration {

        // The fit space IS the authoring space the result is stamped with, so the cube is applied
        // in the space it was fit in. Both images are color-matched into it when rendered to the
        // measurement buffers below; the neutral RAW baseline is a color-managed `CIImage`, not an
        // sRGB-encoded one, so no stage is pinned to sRGB.
        let fitSpace = options.authoringSpace.cgColorSpace

        func checkCancelled() throws {
            if isCancelled?() == true { throw CancellationError() }
        }

        // Both images get aligned to a common extent, in JPG pixel space,
        // optionally capped at a working resolution (see Options.workingLongEdge).
        // CIImage extents from RAW filters can have a non-zero origin — we
        // normalize everything into a (0,0)-origin output rectangle.
        let outputSize = workingSize(for: jpgImage.extent.size, longEdge: options.workingLongEdge)
        let outputRect = CGRect(origin: .zero, size: outputSize)

        progress?(0.25, "Scaling RAW to JPG resolution…")
        try checkCancelled()

        // 3. Lanczos-scale both renders onto the common working extent, each
        //    normalized to a (0,0) origin.
        let rawTranslated = originNormalized(lanczosScale(rawImage, to: outputSize))
        let jpgTranslated = originNormalized(lanczosScale(jpgImage, to: outputSize))

        progress?(0.35, "Computing edge mask…")
        try checkCancelled()

        // 4. Box-blur the JPG; |jpg − blurred| becomes the edge proxy
        let jpgBlurred = boxBlur(jpgTranslated, radius: options.blurRadius)
            .cropped(to: outputRect)

        // 5. Render all three to RGBA8 byte buffers
        guard let rawBuf = render(rawTranslated, to: outputRect, context: context, colorSpace: fitSpace) else {
            throw ExtractorError.renderFailed("neutral RAW")
        }
        guard let jpgBuf = render(jpgTranslated, to: outputRect, context: context, colorSpace: fitSpace) else {
            throw ExtractorError.renderFailed("JPG")
        }
        guard let blurBuf = render(jpgBlurred, to: outputRect, context: context, colorSpace: fitSpace) else {
            throw ExtractorError.renderFailed("blurred JPG")
        }

        progress?(0.50, "Aligning…")
        try checkCancelled()

        // 6. Integer-pixel alignment via brute-force cross-correlation. A pair whose best shift
        //    still correlates poorly is a crop, scale or rotation the search cannot undo; sampling
        //    it would pair each RAW color with an unrelated JPG pixel and return a plausible but
        //    wrong Look, so refuse it here.
        let alignment = computeAlignment(
            rawBuf: rawBuf,
            jpgBuf: jpgBuf,
            radius: options.alignmentSearchRadius
        )
        guard alignment.correlation >= options.minimumAlignmentCorrelation else {
            throw ExtractorError.alignmentFailed(correlation: alignment.correlation)
        }

        return Registration(rawBuf: rawBuf, jpgBuf: jpgBuf, blurBuf: blurBuf, alignment: alignment)
    }

    // MARK: - Sampling

    /// Accumulators returned by the inner sample loop. Lifted into a struct so
    /// the loop body can live in its own function (the type-checker can't
    /// handle 100+ lines of arithmetic in a single expression).
    private struct SampleStats {
        var sums: [SIMD3<Float>]
        var counts: [Int32]
        var sampleCount: Int
        var drawCount = 0
        var edgeRejected = 0
        var jpgChromaSum: Double
        var rawChromaSum: Double
        var jpgHFEnergy: Double
        var rawHFEnergy: Double
        var toneSumIn: [Float]
        var toneSumR: [Float]
        var toneSumG: [Float]
        var toneSumB: [Float]
        var toneCounts: [Int]
    }

    private static func runSampleLoop(
        rawBuf: ByteBuffer,
        jpgBuf: ByteBuffer,
        blurBuf: ByteBuffer,
        alignment: Alignment,
        options: Options,
        isCancelled: (() -> Bool)?
    ) -> SampleStats {
        let cubeN = options.cubeSize
        let cubeCells = cubeN * cubeN * cubeN
        let toneBins = 16

        var stats = SampleStats(
            sums:        [SIMD3<Float>](repeating: .zero, count: cubeCells),
            counts:      [Int32](repeating: 0, count: cubeCells),
            sampleCount: 0,
            jpgChromaSum: 0,
            rawChromaSum: 0,
            jpgHFEnergy: 0,
            rawHFEnergy: 0,
            toneSumIn:   [Float](repeating: 0, count: toneBins),
            toneSumR:    [Float](repeating: 0, count: toneBins),
            toneSumG:    [Float](repeating: 0, count: toneBins),
            toneSumB:    [Float](repeating: 0, count: toneBins),
            toneCounts:  [Int](repeating: 0, count: toneBins)
        )

        let width = rawBuf.width
        let height = rawBuf.height
        let bpr = rawBuf.bytesPerRow

        let dx = alignment.dx
        let dy = alignment.dy
        let xMin = max(0, -dx) + 1
        let xMax = min(width, width - dx) - 1
        let yMin = max(0, -dy) + 1
        let yMax = min(height, height - dy) - 1
        guard xMax > xMin, yMax > yMin else { return stats }

        // Open the three byte buffers once, then delegate the loop to a
        // top-level helper so the type-checker isn't asked to infer anything
        // through three nested closures + 80 lines of arithmetic.
        rawBuf.bytes.withUnsafeBufferPointer { rawBP in
            jpgBuf.bytes.withUnsafeBufferPointer { jpgBP in
                blurBuf.bytes.withUnsafeBufferPointer { blurBP in
                    accumulateSamples(
                        rawBase: rawBP.baseAddress!,
                        jpgBase: jpgBP.baseAddress!,
                        blurBase: blurBP.baseAddress!,
                        width: width,
                        bpr: bpr,
                        xMin: xMin, xMax: xMax,
                        yMin: yMin, yMax: yMax,
                        dx: dx, dy: dy,
                        cubeN: cubeN,
                        toneBins: toneBins,
                        options: options,
                        isCancelled: isCancelled,
                        stats: &stats
                    )
                }
            }
        }

        return stats
    }

    /// Inner per-pixel sample loop. Lives at function scope (not nested in
    /// closures) so the Swift type checker has explicit types for every
    /// variable and doesn't try to infer through the surrounding closures.
    private static func accumulateSamples(
        rawBase: UnsafePointer<UInt8>,
        jpgBase: UnsafePointer<UInt8>,
        blurBase: UnsafePointer<UInt8>,
        width: Int,
        bpr: Int,
        xMin: Int, xMax: Int,
        yMin: Int, yMax: Int,
        dx: Int, dy: Int,
        cubeN: Int,
        toneBins: Int,
        options: Options,
        isCancelled: (() -> Bool)?,
        stats: inout SampleStats
    ) {
        let cubeNF = Float(cubeN - 1)
        let edgeThreshU8 = UInt8(min(255, max(1, Int(options.edgeThreshold * 255))))
        var rng = SystemRandomNumberGenerator()

        for draw in 0..<options.randomDrawCount {
            if stats.sampleCount >= options.samplesTarget { break }
            stats.drawCount += 1
            // Polling every draw would cost more than the sample itself.
            if draw & 0xFFFF == 0, isCancelled?() == true { break }

            let x = Int.random(in: xMin..<xMax, using: &rng)
            let y = Int.random(in: yMin..<yMax, using: &rng)
            let off = y * bpr + x * 4

            let jr: UInt8 = jpgBase[off + 0]
            let jg: UInt8 = jpgBase[off + 1]
            let jb: UInt8 = jpgBase[off + 2]
            let br: UInt8 = blurBase[off + 0]
            let bg: UInt8 = blurBase[off + 1]
            let bb: UInt8 = blurBase[off + 2]

            let dRed: UInt8 = jr > br ? jr - br : br - jr
            let dGrn: UInt8 = jg > bg ? jg - bg : bg - jg
            let dBlu: UInt8 = jb > bb ? jb - bb : bb - jb
            let edge: UInt8 = max(dRed, max(dGrn, dBlu))

            // Aligned position in the neutral RAW render.
            let rawOff = (y + dy) * bpr + (x + dx) * 4

            // Sharpening estimator. Accumulated over EVERY draw — edges
            // included, since that is precisely where sharpening lives — and
            // measured on both images with the SAME operator (squared
            // horizontal neighbor difference in red) at the SAME aligned pixel.
            // Previously the JPG term was |jpg − blur| over every draw while
            // the RAW term was a neighbor difference over accepted samples
            // only: two different operators over two different pixel sets, so
            // the reported ratio meant nothing.
            if x > 0 && x < width - 1 {
                let jLeft = Int(jpgBase[off - 4])
                let jRight = Int(jpgBase[off + 4])
                let jDiff = jLeft - jRight
                stats.jpgHFEnergy += Double(jDiff * jDiff)

                let nLeft = Int(rawBase[rawOff - 4])
                let nRight = Int(rawBase[rawOff + 4])
                let nDiff = nLeft - nRight
                stats.rawHFEnergy += Double(nDiff * nDiff)
            }

            if edge > edgeThreshU8 {
                stats.edgeRejected += 1
                continue
            }

            let nr: UInt8 = rawBase[rawOff + 0]
            let ng: UInt8 = rawBase[rawOff + 1]
            let nb: UInt8 = rawBase[rawOff + 2]

            let nrF = Float(nr) / 255.0
            let ngF = Float(ng) / 255.0
            let nbF = Float(nb) / 255.0
            let cr = min(cubeN - 1, max(0, Int(nrF * cubeNF + 0.5)))
            let cg = min(cubeN - 1, max(0, Int(ngF * cubeNF + 0.5)))
            let cb = min(cubeN - 1, max(0, Int(nbF * cubeNF + 0.5)))
            let idx = cr + cg * cubeN + cb * cubeN * cubeN

            let jrF = Float(jr) / 255.0
            let jgF = Float(jg) / 255.0
            let jbF = Float(jb) / 255.0

            stats.sums[idx] += SIMD3<Float>(jrF, jgF, jbF)
            stats.counts[idx] += 1
            stats.sampleCount += 1

            // Tone-curve histogram
            let neutralLuma = (nrF + ngF + nbF) / 3
            let bin = min(toneBins - 1, max(0, Int(neutralLuma * Float(toneBins))))
            stats.toneSumIn[bin] += neutralLuma
            stats.toneSumR[bin]  += jrF
            stats.toneSumG[bin]  += jgF
            stats.toneSumB[bin]  += jbF
            stats.toneCounts[bin] += 1

            // Chroma (smooth-region saturation)
            let jLuma = (jrF + jgF + jbF) / 3
            let nChroma = sqrt((nrF - neutralLuma) * (nrF - neutralLuma) +
                               (ngF - neutralLuma) * (ngF - neutralLuma) +
                               (nbF - neutralLuma) * (nbF - neutralLuma))
            let jChroma = sqrt((jrF - jLuma) * (jrF - jLuma) +
                               (jgF - jLuma) * (jgF - jLuma) +
                               (jbF - jLuma) * (jbF - jLuma))
            stats.rawChromaSum += Double(nChroma)
            stats.jpgChromaSum += Double(jChroma)
        }
    }

    // MARK: - Internals

    /// The extent both images are analyzed at: `size`, capped so its longest
    /// side is at most `longEdge`. `longEdge <= 0` means "analyze natively".
    ///
    /// Internal rather than private so `RecipeExtractorTests` can cover it
    /// without needing a RAW fixture in the repo.
    static func workingSize(for size: CGSize, longEdge: Int) -> CGSize {
        guard longEdge > 0 else { return size }
        let longest = max(size.width, size.height)
        guard longest > CGFloat(longEdge) else { return size }
        let scale = CGFloat(longEdge) / longest
        return CGSize(
            width: (size.width * scale).rounded(),
            height: (size.height * scale).rounded()
        )
    }

    /// Shift an image so its extent starts at (0,0). RAW filter output and
    /// scaled images can carry a non-zero origin; every buffer here is indexed
    /// from zero.
    private static func originNormalized(_ image: CIImage) -> CIImage {
        let origin = image.extent.origin
        guard origin != .zero else { return image }
        return image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
    }

    private static func lanczosScale(_ image: CIImage, to size: CGSize) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scaleX = size.width / extent.width
        let scaleY = size.height / extent.height
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = image
        lanczos.scale = Float(scaleY)
        lanczos.aspectRatio = Float(scaleX / scaleY)
        return lanczos.outputImage ?? image
    }

    private static func boxBlur(_ image: CIImage, radius: Float) -> CIImage {
        // Box blur expands the extent; we crop back to the source rect at the
        // call site. `clampedToExtent` avoids darkened edges.
        return image.clampedToExtent()
            .applyingFilter("CIBoxBlur", parameters: ["inputRadius": radius])
    }

    /// Render a CIImage into a contiguous RGBA8 byte buffer in sRGB.
    ///
    /// `CIContext.render(toBitmap:)` reports nothing, so the only failure this
    /// can detect is a degenerate destination — which is worth catching, since
    /// otherwise the pipeline would sample a silently all-black buffer.
    private static func render(
        _ image: CIImage,
        to rect: CGRect,
        context: CIContext,
        colorSpace: CGColorSpace
    ) -> ByteBuffer? {
        let width = Int(rect.width)
        let height = Int(rect.height)
        guard width > 0, height > 0, image.extent.intersects(rect) else { return nil }

        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        bytes.withUnsafeMutableBytes { ptr in
            context.render(
                image,
                toBitmap: ptr.baseAddress!,
                rowBytes: bytesPerRow,
                bounds: rect,
                format: .RGBA8,
                colorSpace: colorSpace
            )
        }
        return ByteBuffer(bytes: bytes, width: width, height: height, bytesPerRow: bytesPerRow)
    }

    /// Brute-force ±radius integer-pixel alignment search over a center patch of luma, scored by
    /// normalized cross-correlation. Normalizing makes the best score comparable across pairs: a
    /// raw dot product grows with contrast and patch size, so it cannot be gated on.
    private static func computeAlignment(
        rawBuf: ByteBuffer,
        jpgBuf: ByteBuffer,
        radius: Int
    ) -> Alignment {
        let w = rawBuf.width
        let h = rawBuf.height
        let p = min(256, min(w, h) / 4)
        let cx = w / 2
        let cy = h / 2

        // Pre-compute luma means in the center patch
        func patchLuma(_ buf: ByteBuffer, ox: Int, oy: Int) -> [Float] {
            var out = [Float](repeating: 0, count: p * p * 4)
            buf.withUnsafeBytes { ptr in
                let base = ptr.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for j in 0..<(p * 2) {
                    let yy = cy - p + j + oy
                    if yy < 0 || yy >= h { continue }
                    for i in 0..<(p * 2) {
                        let xx = cx - p + i + ox
                        if xx < 0 || xx >= w { continue }
                        let off = yy * buf.bytesPerRow + xx * 4
                        let r = Float(base[off + 0])
                        let g = Float(base[off + 1])
                        let b = Float(base[off + 2])
                        out[j * (p * 2) + i] = (r + g + b) / 3
                    }
                }
            }
            // Center the values (subtract mean) for cross-correlation
            let mean = out.reduce(0, +) / Float(out.count)
            return out.map { $0 - mean }
        }

        let ref = patchLuma(jpgBuf, ox: 0, oy: 0)
        let refNorm = sqrt(ref.reduce(0) { $0 + $1 * $1 })
        var best = Alignment(dx: 0, dy: 0, correlation: -1)
        for dy in -radius...radius {
            for dx in -radius...radius {
                let cmp = patchLuma(rawBuf, ox: dx, oy: dy)
                var dot: Float = 0
                var cmpSquares: Float = 0
                for i in 0..<ref.count {
                    dot += ref[i] * cmp[i]
                    cmpSquares += cmp[i] * cmp[i]
                }
                // A flat patch has no structure to correlate; it scores 0, never a spurious match.
                let norm = refNorm * sqrt(cmpSquares)
                let correlation = norm > 0 ? dot / norm : 0
                if correlation > best.correlation {
                    best = Alignment(dx: dx, dy: dy, correlation: correlation)
                }
            }
        }
        return best
    }

    /// Fit the cube as a regularized, evidence-weighted offset from identity.
    ///
    /// Every sampled cell's measured mean `m` becomes an offset `δ = m − identity`, counted with
    /// weight `W = min(n, saturationSamples)`. The weighted offsets `W·δ` and the weights `W` are
    /// blurred with the same separable 3D Gaussian, and the cube offset is
    /// `blur(W·δ) / (blur(W) + λ)`: the posterior mean of the offset when each sample is evidence
    /// for it and `λ = priorWeight` is pseudo-evidence for zero.
    ///
    /// The two parts of the denominator do separate jobs. Where sampled colors are near,
    /// `blur(W) ≫ λ` and the offset is their local weighted average, so a well-sampled color
    /// reproduces its measured mean. Where the evidence is thin or distant, `blur(W)` falls toward
    /// zero and the offset eases into identity instead of switching off at a cliff: a lone sample is
    /// shrunk to a few percent of its offset, and the influence of a sampled color dies out a couple
    /// of cells beyond it. Every term is a smooth function of position, so the result is continuous
    /// everywhere.
    ///
    /// This replaces an 8-pass neighbor pull that spread sampled colors up to 8 cells into
    /// unsampled territory and then hard-anchored the rest to identity (KRMA-1154). A regularized
    /// fit was chosen over a low-order color transform plus residual because the pairs this serves
    /// sample a narrow color range, where a global transform extrapolates unpredictably outside it
    /// while a prior toward identity degrades to "leave the color alone".
    ///
    /// Internal rather than private so `RecipeExtractorTests` can drive it with
    /// hand-built sample distributions — deriving from real files would need a
    /// RAW fixture in the repo and would test the whole pipeline at once.
    static func buildCube(
        sums: [SIMD3<Float>],
        counts: [Int32],
        size: Int,
        regularization: Regularization = Regularization()
    ) -> [SIMD3<Float>] {
        let total = size * size * size
        let denom = Float(max(1, size - 1))
        func identity(_ i: Int) -> SIMD3<Float> {
            SIMD3(Float(i % size), Float((i / size) % size), Float(i / (size * size))) / denom
        }

        // xyz = W·δ, w channel = W
        var field = [SIMD4<Float>](repeating: .zero, count: total)
        for i in 0..<total where counts[i] > 0 {
            let n = Float(counts[i])
            let w = min(n, regularization.saturationSamples)
            let delta = sums[i] / n - identity(i)
            field[i] = SIMD4(delta * w, w)
        }

        let kernel = gaussianKernel(sigma: regularization.sigma)
        if kernel.count > 1 {
            for axis in 0..<3 { blur(&field, size: size, axis: axis, kernel: kernel) }
        }

        var cube = [SIMD3<Float>](repeating: .zero, count: total)
        for i in 0..<total {
            let f = field[i]
            let offset = SIMD3(f.x, f.y, f.z) / (f.w + regularization.priorWeight)
            cube[i] = simd_clamp(identity(i) + offset, .zero, .one)
        }
        return cube
    }

    /// One-sided Gaussian taps `[g(0), g(1), … g(r)]`, normalized so the symmetric kernel sums to
    /// 1. A non-positive sigma yields the single tap `[1]` (no smoothing).
    private static func gaussianKernel(sigma: Float) -> [Float] {
        guard sigma > 0 else { return [1] }
        let radius = max(1, Int((3 * sigma).rounded(.up)))
        var taps = (0...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = taps[0] + 2 * taps.dropFirst().reduce(0, +)
        taps = taps.map { $0 / sum }
        return taps
    }

    /// In-place 1D convolution along `axis` (0 = r, 1 = g, 2 = b) with edge replication.
    private static func blur(
        _ field: inout [SIMD4<Float>],
        size: Int,
        axis: Int,
        kernel: [Float]
    ) {
        let stride = [1, size, size * size][axis]
        let source = field
        let radius = kernel.count - 1
        for i in 0..<field.count {
            let coordinate = (i / stride) % size
            var acc = source[i] * kernel[0]
            for t in 1...radius {
                let lo = max(0, coordinate - t)
                let hi = min(size - 1, coordinate + t)
                acc += (source[i + (lo - coordinate) * stride] + source[i + (hi - coordinate) * stride]) * kernel[t]
            }
            field[i] = acc
        }
    }

    /// Pull the EXIF tags we want for the report card. ImageIO doesn't decode
    /// Ricoh maker notes, so the proprietary "Image Control" name is absent —
    /// that's OK, the pixel-derived LUT is the actual output.
    private static func readCameraInfo(from url: URL) -> RecipeReport.CameraInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]

        let make = (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let software = (tiff[kCGImagePropertyTIFFSoftware] as? String).map { $0.trimmingCharacters(in: .whitespaces) }

        // EXIF enums → human-readable strings
        func contrastLabel(_ v: Int?) -> String? {
            switch v { case 0: return "Normal"; case 1: return "Soft"; case 2: return "Hard"; default: return nil }
        }
        func saturationLabel(_ v: Int?) -> String? {
            switch v { case 0: return "Normal"; case 1: return "Low"; case 2: return "High"; default: return nil }
        }
        func sharpnessLabel(_ v: Int?) -> String? {
            switch v { case 0: return "Normal"; case 1: return "Soft"; case 2: return "Hard"; default: return nil }
        }
        func wbLabel(_ v: Int?) -> String? {
            switch v { case 0: return "Auto"; case 1: return "Manual"; default: return nil }
        }
        func customRenderedLabel(_ v: Int?) -> String? {
            switch v { case 0: return "Normal"; case 1: return "Custom"; default: return nil }
        }

        return RecipeReport.CameraInfo(
            make: make,
            model: model,
            software: software?.isEmpty == false ? software : nil,
            exifContrast: contrastLabel(exif[kCGImagePropertyExifContrast] as? Int),
            exifSaturation: saturationLabel(exif[kCGImagePropertyExifSaturation] as? Int),
            exifSharpness: sharpnessLabel(exif[kCGImagePropertyExifSharpness] as? Int),
            exifWhiteBalance: wbLabel(exif[kCGImagePropertyExifWhiteBalance] as? Int),
            exifCustomRendered: customRenderedLabel(exif[kCGImagePropertyExifCustomRendered] as? Int)
        )
    }
}

// MARK: - Byte buffer helper

/// Backing storage for a rendered RGBA8 image, with helpers for byte-level access.
final class ByteBuffer {
    let bytes: [UInt8]
    let width: Int
    let height: Int
    let bytesPerRow: Int

    init(bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int) {
        self.bytes = bytes
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
    }

    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        return bytes.withUnsafeBytes { body($0) }
    }
}
