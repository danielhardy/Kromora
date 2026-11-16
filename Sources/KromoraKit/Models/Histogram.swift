import CoreGraphics
import Foundation

/// Per-channel tonal distribution of a bounded rendered-image sample, in 256 bins (one per
/// 8-bit level). The bins use quantized values; retained spatial scope samples use Float16.
///
/// `Sendable` because the tally result crosses from a presentation-queue completion to the main
/// actor for publication.
struct HistogramData: Equatable, Sendable {

    struct PixelSize: Equatable, Sendable {
        let width: Int
        let height: Int
    }

    /// The current preview UI may consume a retained sample when the Info inspector opens.
    /// `unavailable` means the presentation texture path could not be built and the engine
    /// histogram fallback should be used.
    enum PresentationSampleState: Equatable, Sendable {
        case pending
        case sample(HistogramData)
        case unavailable
        /// Texture materialization succeeded, but its first precision tally failed; retry from that
        /// retained texture instead of asking the render engine to evaluate the source graph.
        case failed
    }

    struct PresentationSample: Equatable, Sendable {
        let surfaceRevision: UInt64
        let state: PresentationSampleState
    }

    /// Bounded row-major RGB samples from the exact rendered preview represented by this
    /// histogram. Half-float values preserve the source range for spatial scopes without retaining
    /// framework objects or asking the renderer for another image.
    let samples: [Float16]
    let sampleWidth: Int
    let sampleHeight: Int

    /// Content identity of the sample set, so sample-based scopes can crossfade between photos.
    /// Cache it at construction instead of hashing the full sample buffer on every view update.
    let sampleIdentity: Int

    private static func identity(samples: [Float16], width: Int, height: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(samples)
        return hasher.finalize()
    }

    /// Channels a histogram view can draw.
    enum Channel: CaseIterable {
        case red, green, blue, luma
    }

    let red: [Int]
    let green: [Int]
    let blue: [Int]
    /// Rec. 709 luminance (0.2126R + 0.7152G + 0.0722B).
    let luma: [Int]

    let clippedHighlights: Int
    let clippedShadows: Int
    let clippedRed: Int
    let clippedGreen: Int
    let clippedBlue: Int

    var binCount: Int { red.count }

    /// Pixels represented by the bins; every pixel lands in exactly one luma bin.
    var totalPixelCount: Int { luma.reduce(0, +) }

    /// Share of pixels with any RGB channel at 255, in 0...1.
    var clippedHighlightsFraction: Double { Self.fraction(clippedHighlights, of: totalPixelCount) }

    /// Share of pixels with all RGB channels at 0, in 0...1.
    var clippedShadowsFraction: Double { Self.fraction(clippedShadows, of: totalPixelCount) }

    private static func fraction(_ count: Int, of total: Int) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(count) / Double(total)))
    }

    init(red: [Int], green: [Int], blue: [Int], luma: [Int],
         samples: [Float16] = [], sampleWidth: Int = 0, sampleHeight: Int = 0,
         clippedHighlights: Int = 0, clippedShadows: Int = 0,
         clippedRed: Int = 0, clippedGreen: Int = 0, clippedBlue: Int = 0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.luma = luma
        self.samples = samples
        self.sampleWidth = sampleWidth
        self.sampleHeight = sampleHeight
        sampleIdentity = Self.identity(samples: samples, width: sampleWidth, height: sampleHeight)
        self.clippedHighlights = clippedHighlights
        self.clippedShadows = clippedShadows
        self.clippedRed = clippedRed
        self.clippedGreen = clippedGreen
        self.clippedBlue = clippedBlue
    }

    /// Tally an already-rasterized RGBA8 buffer.
    ///
    /// Pure — no `CIContext`, no `CGImage`, no framework at all. Rasterizing is the caller's job
    /// (`RenderEngine`, which owns the one context); counting bytes is not, and keeping the two apart
    /// is what lets the arithmetic below be tested against a hand-built buffer rather than against
    /// whatever a decoder happened to produce.
    ///
    /// Returns `nil` for a buffer that cannot hold `height` rows of `bytesPerRow`.
    init?(rgba8 bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int? = nil) {
        let stride = bytesPerRow ?? width * 4
        guard width > 0, height > 0, stride >= width * 4, bytes.count >= height * stride else {
            return nil
        }

        var red = [Int](repeating: 0, count: 256)
        var green = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256)
        var luma = [Int](repeating: 0, count: 256)
        var clippedHighlights = 0
        var clippedShadows = 0
        var clippedRed = 0
        var clippedGreen = 0
        var clippedBlue = 0

        bytes.withUnsafeBufferPointer { buf in
            for y in 0..<height {
                let row = y * stride
                for x in 0..<width {
                    let off = row + x * 4
                    let r = Int(buf[off])
                    let g = Int(buf[off + 1])
                    let b = Int(buf[off + 2])
                    if r == 255 { clippedRed += 1 }
                    if g == 255 { clippedGreen += 1 }
                    if b == 255 { clippedBlue += 1 }
                    if r == 255 || g == 255 || b == 255 { clippedHighlights += 1 }
                    if r == 0 && g == 0 && b == 0 { clippedShadows += 1 }
                    red[r] += 1
                    green[g] += 1
                    blue[b] += 1
                    // Rec.709 luma, rounded to nearest bin.
                    let l = (2126 * r + 7152 * g + 722 * b + 5000) / 10000
                    luma[min(255, l)] += 1
                }
            }
        }

        var samples = [Float16]()
        samples.reserveCapacity(width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let from = y * stride + x * 4
                samples.append(Float16(Float(bytes[from]) / 255))
                samples.append(Float16(Float(bytes[from + 1]) / 255))
                samples.append(Float16(Float(bytes[from + 2]) / 255))
            }
        }
        self.init(red: red, green: green, blue: blue, luma: luma,
                  samples: samples, sampleWidth: width, sampleHeight: height,
                  clippedHighlights: clippedHighlights, clippedShadows: clippedShadows,
                  clippedRed: clippedRed, clippedGreen: clippedGreen, clippedBlue: clippedBlue)
    }

    /// Tally a float RGBA buffer in the measured space's transfer encoding (working space for the
    /// engine tally, presented delivery space for the live sample), nominally 0...1 but allowed to
    /// leave that range (extended and out-of-gamut values).
    ///
    /// Semantics (see `docs/architecture/engineering.md`, "Histogram and scope semantics"):
    /// - A channel bins at `round(clamp(v, 0, 1) * 255)`, so in-range values match the 8-bit tally.
    /// - A channel is clipped high when `v >= 1 - 0.5/255`, which is exactly where the 8-bit tally
    ///   reaches 255, and also when `v > 1`, so above-range values are counted rather than hidden.
    /// - A pixel is a clipped shadow when every channel is `< 0.5/255`, matching values that round
    ///   to 8-bit level 0 and including negative, out-of-gamut channels.
    /// - NaN channels are treated as 0.
    /// The retained spatial samples keep the unclamped values in half-float form.
    init?(rgbaFloat floats: [Float], width: Int, height: Int, bytesPerRow: Int? = nil) {
        let rowBytes = bytesPerRow ?? width * 4 * MemoryLayout<Float>.stride
        guard width > 0, height > 0, rowBytes.isMultiple(of: MemoryLayout<Float>.stride) else {
            return nil
        }
        let stride = rowBytes / MemoryLayout<Float>.stride
        guard stride >= width * 4, floats.count >= height * stride else { return nil }
        var red = [Int](repeating: 0, count: 256)
        var green = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256)
        var luma = [Int](repeating: 0, count: 256)
        var samples = [Float16]()
        samples.reserveCapacity(width * height * 3)
        var clippedHighlights = 0
        var clippedShadows = 0
        var clippedRed = 0
        var clippedGreen = 0
        var clippedBlue = 0
        let threshold: Float = 0.5 / 255
        for y in 0..<height {
            for x in 0..<width {
                let from = y * stride + x * 4
                let rv = floats[from].isNaN ? 0 : floats[from]
                let gv = floats[from + 1].isNaN ? 0 : floats[from + 1]
                let bv = floats[from + 2].isNaN ? 0 : floats[from + 2]
                samples.append(Float16(rv))
                samples.append(Float16(gv))
                samples.append(Float16(bv))

                let r = Int((min(max(rv, 0), 1) * 255).rounded())
                let g = Int((min(max(gv, 0), 1) * 255).rounded())
                let b = Int((min(max(bv, 0), 1) * 255).rounded())
                red[r] += 1
                green[g] += 1
                blue[b] += 1
                // Rec.709 luma, rounded to nearest bin from the encoded channel bins.
                let l = (2126 * r + 7152 * g + 722 * b + 5000) / 10000
                luma[min(255, l)] += 1
                if rv >= 1 - threshold { clippedRed += 1 }
                if gv >= 1 - threshold { clippedGreen += 1 }
                if bv >= 1 - threshold { clippedBlue += 1 }
                if rv >= 1 - threshold || gv >= 1 - threshold || bv >= 1 - threshold {
                    clippedHighlights += 1
                }
                if rv < threshold, gv < threshold, bv < threshold { clippedShadows += 1 }
            }
        }
        self.init(red: red, green: green, blue: blue, luma: luma,
                  samples: samples, sampleWidth: width, sampleHeight: height,
                  clippedHighlights: clippedHighlights, clippedShadows: clippedShadows,
                  clippedRed: clippedRed, clippedGreen: clippedGreen, clippedBlue: clippedBlue)
    }

    /// Tally the half-float RGBA presentation sample read back before any 8-bit quantization.
    /// Widening Float16 to Float is exact, so this shares `init(rgbaFloat:)`'s semantics.
    init?(rgbaHalf halves: [Float16], width: Int, height: Int, bytesPerRow: Int? = nil) {
        let rowBytes = bytesPerRow ?? width * 4 * MemoryLayout<Float16>.stride
        guard width > 0, height > 0, rowBytes.isMultiple(of: MemoryLayout<Float16>.stride) else {
            return nil
        }
        let stride = rowBytes / MemoryLayout<Float16>.stride
        guard stride >= width * 4, halves.count >= height * stride else { return nil }
        // Repack to tight rows so the float tally sees exactly width * 4 values per row.
        var floats = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for i in 0..<(width * 4) { floats[y * width * 4 + i] = Float(halves[y * stride + i]) }
        }
        self.init(rgbaFloat: floats, width: width, height: height)
    }

    /// Tally bytes read from the BGRA presentation texture. The histogram and spatial samples
    /// retain RGBA ordering so all consumers share the same channel contract.
    init?(bgra8 bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int? = nil) {
        let stride = bytesPerRow ?? width * 4
        guard width > 0, height > 0, stride >= width * 4, bytes.count >= height * stride else {
            return nil
        }
        var rgba = [UInt8](repeating: 0, count: bytes.count)
        for y in 0..<height {
            let row = y * stride
            for x in 0..<width {
                let offset = row + x * 4
                rgba[offset] = bytes[offset + 2]
                rgba[offset + 1] = bytes[offset + 1]
                rgba[offset + 2] = bytes[offset]
                rgba[offset + 3] = bytes[offset + 3]
            }
        }
        self.init(rgba8: rgba, width: width, height: height, bytesPerRow: stride)
    }

    /// Preserve aspect ratio while bounding both dimensions by the histogram's sampling limit.
    static func presentationSampleSize(
        width: Int, height: Int, maxDimension: Int = 512
    ) -> PixelSize? {
        guard width > 0, height > 0, maxDimension > 0 else { return nil }
        let factor = min(1, Double(maxDimension) / Double(max(width, height)))
        return PixelSize(
            width: max(1, Int((Double(width) * factor).rounded(.down))),
            height: max(1, Int((Double(height) * factor).rounded(.down)))
        )
    }

    func bins(for channel: Channel) -> [Int] {
        switch channel {
        case .red: return red
        case .green: return green
        case .blue: return blue
        case .luma:  return luma
        }
    }

    /// Display ceiling used to scale bar heights. The pure-black (0) and
    /// pure-white (255) bins are excluded so a single clipping spike doesn't
    /// flatten the rest of the curve into the floor. Falls back to the absolute
    /// max if the interior is empty.
    private static func displayMax(_ channels: [[Int]]) -> Int {
        var interior = 0
        var absolute = 0
        for bins in channels {
            guard bins.count > 2 else { continue }
            for (i, v) in bins.enumerated() {
                absolute = max(absolute, v)
                if i > 0 && i < bins.count - 1 { interior = max(interior, v) }
            }
        }
        return interior > 0 ? interior : absolute
    }

    /// Bars normalized to 0...1 for drawing, scaled by the appropriate ceiling.
    func normalized(_ channel: Channel) -> [CGFloat] {
        let ceiling = channel == .luma ? HistogramData.displayMax([luma])
                                        : HistogramData.displayMax([red, green, blue])
        guard ceiling > 0 else { return Array(repeating: 0, count: binCount) }
        let denom = CGFloat(ceiling)
        return bins(for: channel).map { min(1, CGFloat($0) / denom) }
    }
}

/// A histogram whose bins retain fractional weights. The renderer uses this for soft semantic
/// masks: a pixel at the edge of a feathered mask contributes proportionally instead of being
/// rounded to an all-or-nothing inclusion.
struct WeightedHistogramData: Equatable, Sendable {
    let red: [Double]
    let green: [Double]
    let blue: [Double]
    let luma: [Double]

    init(red: [Double], green: [Double], blue: [Double], luma: [Double]) {
        self.red = red
        self.green = green
        self.blue = blue
        self.luma = luma
    }

    var totalWeight: Double { luma.reduce(0, +) }

    /// Tally a rendered RGBA8 image against a canonical-resolution mask. This is the one raster
    /// boundary where pixels and mask values meet; all downstream statistics operate on bins only.
    init?(
        rgba8 bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int? = nil,
        mask: NormalizedMask
    ) {
        let stride = bytesPerRow ?? width * 4
        guard width > 0, height > 0, stride >= width * 4,
              bytes.count >= height * stride, mask.size.width == width,
              mask.size.height == height else { return nil }

        var red = [Double](repeating: 0, count: 256)
        var green = [Double](repeating: 0, count: 256)
        var blue = [Double](repeating: 0, count: 256)
        var luma = [Double](repeating: 0, count: 256)

        bytes.withUnsafeBufferPointer { buffer in
            for y in 0..<height {
                let row = y * stride
                let maskRow = y * width
                for x in 0..<width {
                    let weight = Double(mask.values[maskRow + x])
                    guard weight > 0 else { continue }
                    let offset = row + x * 4
                    let r = Int(buffer[offset])
                    let g = Int(buffer[offset + 1])
                    let b = Int(buffer[offset + 2])
                    red[r] += weight
                    green[g] += weight
                    blue[b] += weight
                    let level = min(255, (2126 * r + 7152 * g + 722 * b + 5000) / 10000)
                    luma[level] += weight
                }
            }
        }

        self.init(red: red, green: green, blue: blue, luma: luma)
    }
}
