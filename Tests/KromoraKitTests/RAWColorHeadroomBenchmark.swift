import CoreImage
import XCTest

@testable import KromoraKit

/// Opt-in characterization behind the KRMA-1179 decision on RAW colour headroom. For each local RAW
/// it develops the same 800-pixel frame with exposure, white balance, recovery, boost and lens
/// correction at their decoder defaults and varies only gamut mapping and EDR, then reads back float
/// **extended-linear Display P3** (the app's working space) and reports, per variant:
///
/// - frame-wide out-of-range channel fractions (`neg` below -0.001, `hi` above 1), *before* any
///   delivery conversion;
/// - a **saturated-subject region**: the most chromatic 0.5% of pixels (by `(max-min)/max`, among
///   pixels with a channel ≥ 0.25) in the neutral decode, compared at the same pixel indices after one
///   global gain returns the variant's whole-frame median luminance to the neutral's. Reported are the
///   mean chromaticity, the mean absolute hue shift versus neutral (an HSV-style hue of linear P3, so
///   only differences mean anything), the share of channels at/above 1, and the share of channels that
///   clamp to 0 or 255 after one identical output transform (clamp, encode as 8-bit Display P3);
/// - a **neutral reference region**: the 0.5% least chromatic pixels with luminance 0.1…0.6, whose
///   mean `|R-G|/G` and `|B-G|/G` shows whether a variant tints greys.
///
/// With `RAWColorHeadroomDownstream` it then applies Saturation, Vibrance, a mixer move and grading
/// through the production `RenderPipeline.applyColor`, with the Look off and with starter Looks on,
/// and reports the same region's hue shift and clipping relative to that variant's own un-edited
/// render, plus the same measurements at extreme decoder white balance.
///
/// There is no bracketed or sensor-clipped ground truth in `realworldtest/`. A boundary at 1 is an
/// output reference, not proof of sensor clipping, and a wider range or higher chromaticity is a tone
/// and gamut statement, not recovered detail. Needs `KROMORA_RAW_FIXTURE_DIR` or `realworldtest/`.
final class RAWColorHeadroomBenchmark: XCTestCase {
    private let space = WorkingSpace.displayP3.linearWorkingColorSpace
    private lazy var context = CIContext(options: [
        .workingColorSpace: space, .workingFormat: CIFormat.RGBAf,
    ])

    private struct Pixels {
        var width = 0
        var height = 0
        var rgba: [Float] = []
        var count: Int { width * height }
        func r(_ i: Int) -> Float { rgba[i * 4] }
        func channel(_ i: Int, _ c: Int) -> Float { rgba[i * 4 + c] }
        func g(_ i: Int) -> Float { rgba[i * 4 + 1] }
        func b(_ i: Int) -> Float { rgba[i * 4 + 2] }
        func luma(_ i: Int) -> Float { 0.2290 * r(i) + 0.6917 * g(i) + 0.0793 * b(i) }
        func maxChannel(_ i: Int) -> Float { max(r(i), g(i), b(i)) }
        func chromaticity(_ i: Int) -> Float {
            let m = maxChannel(i)
            return m > 1e-6 ? (m - min(r(i), g(i), b(i))) / m : 0
        }
        /// HSV-style hue of the linear triple, in degrees. Only differences are interpreted.
        func hue(_ i: Int) -> Float {
            atan2(Float(3).squareRoot() * (g(i) - b(i)), 2 * r(i) - g(i) - b(i)) * 180 / .pi
        }
    }

    private func read(_ image: CIImage) -> Pixels {
        let extent = image.extent.integral
        var p = Pixels(width: Int(extent.width), height: Int(extent.height))
        p.rgba = [Float](repeating: 0, count: p.width * p.height * 4)
        context.render(
            image, toBitmap: &p.rgba, rowBytes: p.width * 16, bounds: extent, format: .RGBAf,
            colorSpace: space)
        return p
    }

    private func median(_ p: Pixels) -> Float {
        var l = (0..<p.count).map { p.luma($0) }
        l.sort()
        return l[l.count / 2]
    }

    private func hueDelta(_ a: Float, _ b: Float) -> Float {
        var d = abs(a - b).truncatingRemainder(dividingBy: 360)
        if d > 180 { d = 360 - d }
        return d
    }

    /// The identical output transform: clamp the extended-linear P3 value, encode with the sRGB
    /// transfer curve (Display P3 shares it), quantize to 8 bits. Returns true when the channel
    /// lands on a rail (0 or 255).
    private func onRail(_ linear: Float, gain: Float) -> Bool {
        let v = max(0, min(1, linear * gain))
        let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        let q = Int((encoded * 255).rounded())
        return q <= 0 || q >= 255
    }

    private struct Regions {
        var saturated: [Int]
        var neutral: [Int]
    }

    private func regions(of p: Pixels) -> Regions {
        let candidates = (0..<p.count).filter { p.maxChannel($0) >= 0.25 }
        let take = max(50, p.count / 200)
        let saturated = Array(candidates.sorted { p.chromaticity($0) > p.chromaticity($1) }.prefix(take))
        let greys = (0..<p.count).filter { p.luma($0) >= 0.1 && p.luma($0) <= 0.6 }
        let neutral = Array(greys.sorted { p.chromaticity($0) < p.chromaticity($1) }.prefix(take))
        return Regions(saturated: saturated, neutral: neutral)
    }

    private func line(
        _ name: String, _ p: Pixels, reference: Pixels, regions: Regions, referenceMedian: Float
    ) -> String {
        let gain = referenceMedian / max(median(p), 1e-6)
        var neg = 0, hi = 0
        for i in 0..<p.count {
            if min(p.r(i), p.g(i), p.b(i)) < -0.001 { neg += 1 }
            if p.maxChannel(i) > 1 { hi += 1 }
        }
        let n = Float(max(regions.saturated.count, 1))
        var chroma: Float = 0, hue: Float = 0, atOne = 0, rails = 0, negRegion = 0
        for i in regions.saturated {
            let scaled = (p.r(i) * gain, p.g(i) * gain, p.b(i) * gain)
            let m = max(scaled.0, scaled.1, scaled.2)
            chroma += m > 1e-6 ? (m - min(scaled.0, scaled.1, scaled.2)) / m : 0
            hue += hueDelta(p.hue(i), reference.hue(i))
            for c in [p.r(i), p.g(i), p.b(i)] {
                if c * gain >= 1 { atOne += 1 }
                if c < -0.001 { negRegion += 1 }
                if onRail(c, gain: gain) { rails += 1 }
            }
        }
        let g = Float(max(regions.neutral.count, 1))
        var cast: Float = 0
        for i in regions.neutral {
            let green = max(p.g(i), 1e-6)
            cast += (abs(p.r(i) - p.g(i)) + abs(p.b(i) - p.g(i))) / (2 * green)
        }
        return String(
            format:
                "  %-26@ frame neg=%.4f hi=%.4f | sat chroma=%.3f hueΔ=%5.2f° ≥1=%.3f rails=%.3f neg=%.3f | grey cast=%.4f",
            name as NSString, Float(neg) / Float(p.count), Float(hi) / Float(p.count), chroma / n,
            hue / n, Float(atOne) / (3 * n), Float(rails) / (3 * n), Float(negRegion) / (3 * n),
            cast / g)
    }

    private func starterLook(_ name: String) throws -> CubeLUT {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try CubeLUT(
            url: root.appendingPathComponent("Sources/KromoraKit/KromoraResources/StarterLooks/\(name).cube"))
    }

    private func encoded8(_ linear: Float) -> Float {
        let v = max(0, min(1, linear))
        return (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) * 255
    }

    /// What gamut mapping off actually changes: the pixels that leave Display P3 (any channel below
    /// -0.001) in the gamut-off decode, compared with the same pixels in the gamut-mapped decode after
    /// the identical output transform, and again after a -50 Saturation pull-in (the one downstream
    /// control that could bring a negative channel back into range).
    func testPrintGamutOffOutOfGamutRegion() throws {
        let urls = Fixtures.localRAWURLs
        guard !urls.isEmpty else { throw XCTSkip("no local RAWs") }
        let scale = RenderScale.preview(maxSize: CGSize(width: 800, height: 800))
        for url in urls {
            let source = ImageSource(url: url, nativeExtent: CGSize(width: 4000, height: 3000))
            func develop(_ s: RAWDevelopSettings) -> CIImage? {
                RenderPipeline.developedSource(source, rawDevelop: s, scale: scale)
            }
            guard let on = develop(.neutral),
                let off = develop(RAWDevelopSettings(gamutMappingEnabled: false))
            else { continue }
            let onPixels = read(on), offPixels = read(off)
            let region = (0..<offPixels.count).filter {
                min(offPixels.r($0), offPixels.g($0), offPixels.b($0)) < -0.001
            }
            guard !region.isEmpty else {
                print("GAMUTOFF \(url.lastPathComponent) no out-of-gamut pixels")
                continue
            }
            func report(_ label: String, _ a: Pixels, _ b: Pixels) {
                var deltaSum: Float = 0, deltaMax: Float = 0, hueSum: Float = 0
                var chromaA: Float = 0, chromaB: Float = 0
                for i in region {
                    let ea = [a.r(i), a.g(i), a.b(i)].map(encoded8)
                    let eb = [b.r(i), b.g(i), b.b(i)].map(encoded8)
                    let d = zip(ea, eb).map { abs($0 - $1) }.reduce(0, +) / 3
                    deltaSum += d
                    deltaMax = max(deltaMax, zip(ea, eb).map { abs($0 - $1) }.max() ?? 0)
                    chromaA += ((ea.max() ?? 0) - (ea.min() ?? 0)) / max(ea.max() ?? 1, 1)
                    chromaB += ((eb.max() ?? 0) - (eb.min() ?? 0)) / max(eb.max() ?? 1, 1)
                    let ha = atan2(Float(3).squareRoot() * (ea[1] - ea[2]), 2 * ea[0] - ea[1] - ea[2]) * 180 / .pi
                    let hb = atan2(Float(3).squareRoot() * (eb[1] - eb[2]), 2 * eb[0] - eb[1] - eb[2]) * 180 / .pi
                    hueSum += hueDelta(ha, hb)
                }
                let n = Float(region.count)
                print(String(
                    format: "  %-22@ delivered |Δ| mean=%5.2f max=%6.2f /255 | hueΔ=%5.2f° | chroma off=%.3f on=%.3f",
                    label as NSString, deltaSum / n, deltaMax, hueSum / n, chromaA / n, chromaB / n))
            }
            let worst = region.map { min(offPixels.r($0), offPixels.g($0), offPixels.b($0)) }.min() ?? 0
            print(String(format: "GAMUTOFF %@ out-of-P3 pixels=%d (%.2f%% of frame) most-negative channel=%.4f",
                url.lastPathComponent as NSString, region.count, 100 * Double(region.count) / Double(offPixels.count), worst))
            report("as developed", offPixels, onPixels)
            let desat = ColorAdjustments(saturation: -50)
            report("both, saturation -50",
                read(RenderPipeline.applyColor(desat, to: off)), read(RenderPipeline.applyColor(desat, to: on)))
            let mixer = ColorAdjustments(mixer: ColorMixerAdjustments(
                red: ColorMixerChannel(saturation: -60), orange: ColorMixerChannel(saturation: -60),
                yellow: ColorMixerChannel(saturation: -60), green: ColorMixerChannel(saturation: -60),
                cyan: ColorMixerChannel(saturation: -60), blue: ColorMixerChannel(saturation: -60),
                purple: ColorMixerChannel(saturation: -60), magenta: ColorMixerChannel(saturation: -60)))
            report("both, mixer all sat -60",
                read(RenderPipeline.applyColor(mixer, to: off)), read(RenderPipeline.applyColor(mixer, to: on)))
        }
    }

    func testPrintColorHeadroomCharacterization() throws {
        let urls = Fixtures.localRAWURLs
        guard !urls.isEmpty else { throw XCTSkip("no local RAWs") }
        let scale = RenderScale.preview(maxSize: CGSize(width: 800, height: 800))
        let looks = [("vivid-slide", try starterLook("vivid-slide")), ("cine-flat", try starterLook("cine-flat"))]

        let decoderVariants: [(String, RAWDevelopSettings)] = [
            ("neutral (gamut on, EDR 0)", .neutral),
            ("gamut off", RAWDevelopSettings(gamutMappingEnabled: false)),
            ("EDR 1", RAWDevelopSettings(extendedDynamicRangeAmount: 1)),
            ("EDR 2", RAWDevelopSettings(extendedDynamicRangeAmount: 2)),
            ("gamut off + EDR 1", RAWDevelopSettings(gamutMappingEnabled: false, extendedDynamicRangeAmount: 1)),
            ("gamut off + EDR 2", RAWDevelopSettings(gamutMappingEnabled: false, extendedDynamicRangeAmount: 2)),
        ]
        let colorEdits: [(String, ColorAdjustments)] = [
            ("saturation +50", ColorAdjustments(saturation: 50)),
            ("saturation +100", ColorAdjustments(saturation: 100)),
            ("vibrance +50", ColorAdjustments(vibrance: 50)),
            ("vibrance +100", ColorAdjustments(vibrance: 100)),
            ("mixer red sat +60", ColorAdjustments(mixer: ColorMixerAdjustments(red: ColorMixerChannel(saturation: 60)))),
            ("grading highlights", ColorAdjustments(grading: ColorGradingAdjustments(highlights: ColorGradingWheel(hue: 40, saturation: 60)))),
        ]

        for url in urls {
            let source = ImageSource(url: url, nativeExtent: CGSize(width: 4000, height: 3000))
            func develop(_ s: RAWDevelopSettings) -> CIImage? {
                RenderPipeline.developedSource(source, rawDevelop: s, scale: scale)
            }
            guard let neutralImage = develop(.neutral) else { continue }
            let neutral = read(neutralImage)
            let m0 = median(neutral)
            let regs = regions(of: neutral)
            print("COLORHEADROOM \(url.lastPathComponent) \(neutral.width)x\(neutral.height) satRegion=\(regs.saturated.count) neutralRegion=\(regs.neutral.count)")
            if let f = CIRAWFilter(imageURL: url) {
                print("  decoder=\(f.decoderVersion) supported=\(f.supportedDecoderVersions.map(\.rawValue)) gamutMap=\(f.isGamutMappingEnabled) edr=\(f.extendedDynamicRangeAmount) boost=\(f.boostAmount) recovery=\(f.isHighlightRecoverySupported ? "\(f.isHighlightRecoveryEnabled)" : "unsupported") lens=\(f.isLensCorrectionSupported ? "\(f.isLensCorrectionEnabled)" : "unsupported")")
            }

            // 1. Decoder variants, extended-linear float, no RGB edit.
            var developed: [(String, CIImage, Pixels)] = []
            for (name, settings) in decoderVariants {
                guard let image = develop(settings) else { continue }
                let pixels = read(image)
                developed.append((name, image, pixels))
                print(line(name, pixels, reference: neutral, regions: regs, referenceMedian: m0))
            }

            // 2. Downstream RGB colour edits across the decoder variants, Look off and on. Hue shift
            // and clipping are measured against the same variant's un-edited (same Look) render.
            for (variantName, image, _) in developed where ["neutral (gamut on, EDR 0)", "gamut off", "EDR 1"].contains(variantName) {
                for lookCase in [("no Look", CubeLUT?.none)] + looks.map({ ($0.0, Optional($0.1)) }) {
                    func lit(_ base: CIImage) -> CIImage {
                        guard let lut = lookCase.1 else { return base }
                        return lut.apply(to: base, intensity: 1) ?? base
                    }
                    let baseline = read(lit(image))
                    let baselineMedian = median(baseline)
                    print("  [\(variantName) | \(lookCase.0)]")
                    for (editName, edit) in colorEdits {
                        let edited = read(lit(RenderPipeline.applyColor(edit, to: image)))
                        print(line(editName, edited, reference: baseline, regions: regs, referenceMedian: baselineMedian))
                    }
                }
            }

            // 3. Extreme decoder white balance (the existing RAW WB path) with and without gamut mapping.
            for (kelvin, tint) in [(2500.0, 0.0), (12000.0, 0.0), (6500.0, 120.0)] {
                for gamut in [true, false] {
                    let settings = RAWDevelopSettings(
                        neutralTemperature: kelvin, neutralTint: tint, gamutMappingEnabled: gamut)
                    guard let image = develop(settings) else { continue }
                    print(line("WB \(Int(kelvin))K/\(Int(tint)) gamut \(gamut ? "on" : "off")", read(image), reference: neutral, regions: regs, referenceMedian: m0))
                }
            }
        }
    }

    // MARK: - KRMA-1185: Saturation at delivery

    /// Candidate that keeps the production chroma law, `Y + k·(c − Y)` with the same `k` that
    /// `CIColorControls` applies, but when a channel leaves 0…1 it moves back toward luma along that
    /// same line until every channel is inside the gamut. Luma and hue are preserved by construction;
    /// only chroma is given up, and only where the result would otherwise be clamped.
    private func gamutPreserving(
        _ p: Pixels, multiplier k: Float, luma w: (Float, Float, Float)
    ) -> Pixels {
        var out = p
        for i in 0..<p.count {
            let r = p.r(i), g = p.g(i), b = p.b(i)
            let y = w.0 * r + w.1 * g + w.2 * b
            let t = (y + k * (r - y), y + k * (g - y), y + k * (b - y))
            var m: Float = 1
            if y <= 0 || y >= 1 {
                m = 0
            } else {
                func limit(_ v: Float) {
                    if v > 1 { m = min(m, (1 - y) / (v - y)) }
                    if v < 0 { m = min(m, y / (y - v)) }
                }
                limit(t.0)
                limit(t.1)
                limit(t.2)
            }
            out.rgba[i * 4] = y + m * (t.0 - y)
            out.rgba[i * 4 + 1] = y + m * (t.1 - y)
            out.rgba[i * 4 + 2] = y + m * (t.2 - y)
        }
        return out
    }

    /// The identical output transform as `onRail`, returning the encoded value in 0…1 (before 8-bit
    /// quantization). Gain is applied first, as the matched-brightness normalization does.
    private func encodedDelivered(_ linear: Float, gain: Float) -> Float {
        let v = max(0, min(1, linear * gain))
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// The linear triple after gain and the output clamp, which is where clipping acts. The Saturation
    /// law leaves an in-gamut pixel's linear hue unchanged (`Y + k·(c − Y)` is `k·c` plus a neutral, and
    /// hue ignores both), so any linear hue change measured here is the clamp's doing. The sRGB encoding
    /// is not applied: it bends hue even where nothing clips.
    private func clampedLinear(_ p: Pixels, _ i: Int, gain: Float) -> (Float, Float, Float) {
        (max(0, min(1, p.r(i) * gain)), max(0, min(1, p.g(i) * gain)), max(0, min(1, p.b(i) * gain)))
    }

    private func linearHue(_ p: Pixels, _ i: Int, gain: Float) -> Float {
        let (r, g, b) = clampedLinear(p, i, gain: gain)
        return atan2(Float(3).squareRoot() * (g - b), 2 * r - g - b) * 180 / .pi
    }


    private struct DeliveryStats {
        /// Whole-frame median luminance of the rendered image against the same Look without the edit.
        var gain: Float
        /// Share of sampled frame channels that land on 0 or 255 after the output transform. A channel
        /// that reaches exactly 1 in gamut also lands on 255, so this is not a clipping count.
        var frameRails: Float
        /// Share of sampled frame channels outside 0…1 before the output clamp, on the image that
        /// feeds the Look (`corrected`).
        var frameClip: Float
        /// Share of saturated-region channels that land on 0 or 255 after the output transform.
        var regionRails: Float
        /// Saturated-region channels above 1 and below 0 on the image that feeds the Look. These are
        /// the values the output transform (or the Look's bounded table) has to discard.
        var regionOver: Float
        /// Saturated-region channels below 0 on the same image. For the most chromatic pixels this is
        /// usually the minimum channel, which Saturation pushes under zero.
        var regionUnder: Float
        /// Saturated-region channels already ≥ 0.999 in the neutral decode, before any RGB edit. These
        /// reflect the decoder's (or the sensor's) ceiling, and are the baseline for "created by the edit".
        var ceilingBefore: Float
        /// Of the over-1 channels, the share that were already at that ceiling before the edit.
        var overAtCeiling: Float
        /// Mean linear excess over 1 across region channels on the Look input: discarded energy.
        var excess: Float
        /// Mean absolute hue shift of the region's clamped linear triple against the same Look without
        /// the edit, in degrees.
        var hueShift: Float
        /// Chroma the control asked for that survives the clamp to 0…1 on the Look input: the Euclidean
        /// distance of the clamped output from the pixel's own luma, over the distance the unclipped
        /// `Y + k·(c − Y)` gives. 1 means the requested chroma arrived in gamut.
        var chromaDelivered: Float
        /// Mean relative luma error of the clamped output against the requested luma, Rec. 709, in the
        /// saturated region: `|Y_out − Y_requested| / Y_requested`. The Saturation law keeps luma exactly.
        var lumaError: Float
    }

    /// Values this far outside 0…1 are counted as clipped. Float rounding leaves a boundary value a
    /// few ULP past its limit, and those are not clipping.
    private static let clipTolerance: Float = 1e-4

    /// `corrected` is the image that feeds the Look (the Saturation output, or the neutral decode for
    /// the reference row). `rendered` is what is delivered: `corrected` through the Look. `before` is
    /// the neutral decode with no RGB edit. `reference` is the same Look without the edit, and
    /// `referenceMedian` its whole-frame median luminance, so `gain` matches brightness.
    /// Clipping shares are read from `corrected` with gain 1, because the Look's input is not gain-scaled.
    /// `multiplier` is the Saturation multiplier the control requested (1 for the reference rows).
    private func deliveryStats(
        _ rendered: Pixels, corrected: Pixels, before: Pixels, reference: Pixels,
        regions: Regions, referenceMedian: Float, multiplier k: Float
    ) -> DeliveryStats {
        let gain = referenceMedian / max(median(rendered), 1e-6)
        let tol = Self.clipTolerance

        // Frame-wide shares sample every fourth pixel; the proportions are what is compared.
        var railed = 0, clipped = 0, sampled = 0
        for i in stride(from: 0, to: rendered.count, by: 4) {
            sampled += 1
            for c in 0..<3 {
                if onRail(rendered.channel(i, c), gain: gain) { railed += 1 }
                let v = corrected.channel(i, c)
                if v < -tol || v > 1 + tol { clipped += 1 }
            }
        }
        let frameChannels = Float(max(sampled * 3, 1))

        var rails = 0, over = 0, under = 0, ceiling = 0, overAtCeiling = 0
        var excess: Float = 0, hue: Float = 0, chromaDelivered: Float = 0, lumaError: Float = 0
        for i in regions.saturated {
            for c in 0..<3 {
                if onRail(rendered.channel(i, c), gain: gain) { rails += 1 }
                let v = corrected.channel(i, c)
                let wasAtCeiling = before.channel(i, c) >= 0.999
                if wasAtCeiling { ceiling += 1 }
                if v > 1 + tol {
                    over += 1
                    excess += v - 1
                    if wasAtCeiling { overAtCeiling += 1 }
                }
                if v < -tol { under += 1 }
            }
            hue += hueDelta(
                linearHue(rendered, i, gain: gain), linearHue(reference, i, gain: 1))

            // Requested chroma: the unclipped `Y + k·(c − Y)` from the neutral decode, on Rec. 709 luma.
            let c0 = (before.r(i), before.g(i), before.b(i))
            let y = 0.2126 * c0.0 + 0.7152 * c0.1 + 0.0722 * c0.2
            let requested = k * (
                pow(c0.0 - y, 2) + pow(c0.1 - y, 2) + pow(c0.2 - y, 2)
            ).squareRoot()
            let v = (
                min(max(corrected.r(i), 0), 1), min(max(corrected.g(i), 0), 1),
                min(max(corrected.b(i), 0), 1)
            )
            let delivered = (
                pow(v.0 - y, 2) + pow(v.1 - y, 2) + pow(v.2 - y, 2)
            ).squareRoot()
            if requested > 1e-6 { chromaDelivered += delivered / requested }
            if y > 1e-6 {
                let yOut = 0.2126 * v.0 + 0.7152 * v.1 + 0.0722 * v.2
                lumaError += abs(yOut - y) / y
            }
        }
        let channels = Float(max(3 * regions.saturated.count, 1))
        let n = Float(max(regions.saturated.count, 1))
        return DeliveryStats(
            gain: gain,
            frameRails: Float(railed) / frameChannels,
            frameClip: Float(clipped) / frameChannels,
            regionRails: Float(rails) / channels,
            regionOver: Float(over) / channels,
            regionUnder: Float(under) / channels,
            ceilingBefore: Float(ceiling) / channels,
            overAtCeiling: over == 0 ? 0 : Float(overAtCeiling) / Float(over),
            excess: excess / channels,
            hueShift: hue / n,
            chromaDelivered: chromaDelivered / n,
            lumaError: lumaError / n)
    }

    private func deliveryLine(_ method: String, sat: Double, look: String, _ s: DeliveryStats) -> String {
        String(
            format:
                "  %-11@ sat%+4.0f look=%-11@ gain=%.3f | frame rails=%.4f clip=%.4f | region rails=%.3f over=%.3f under=%.3f ceilBefore=%.3f overAtCeil=%.2f excess=%.3f | hueΔ=%5.2f° chromaReq=%.3f lumaErr=%.4f",
            method as NSString, sat, look as NSString, s.gain, s.frameRails, s.frameClip,
            s.regionRails, s.regionOver, s.regionUnder, s.ceilingBefore, s.overAtCeiling, s.excess,
            s.hueShift, s.chromaDelivered, s.lumaError)
    }

    /// Where the production result has no channel outside 0…1, the candidate should match it
    /// exactly. This measures how far apart they are in 8-bit encoded units, which is how a luma
    /// weight mismatch would show up.
    private func unclippedAgreement(production: Pixels, candidate: Pixels) -> (share: Float, mean: Float, peak: Float) {
        var sum: Float = 0, peak: Float = 0, count = 0, pixels = 0
        for i in 0..<production.count {
            let inRange = (0..<3).allSatisfy { c in
                let v = production.channel(i, c)
                return v >= 0 && v <= 1
            }
            guard inRange else { continue }
            pixels += 1
            for c in 0..<3 {
                let d = abs(encoded8(production.channel(i, c)) - encoded8(candidate.channel(i, c)))
                sum += d
                peak = max(peak, d)
                count += 1
            }
        }
        return (
            Float(pixels) / Float(max(production.count, 1)),
            count > 0 ? sum / Float(count) : 0,
            peak
        )
    }

    private func ciImage(from p: Pixels) -> CIImage {
        let data = p.rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(
            bitmapData: data, bytesPerRow: p.width * 16,
            size: CGSize(width: p.width, height: p.height), format: .RGBAf, colorSpace: space)
    }

    /// 32 × 32 tiles of 8 px. The first 1,000 tiles are every (r, g, b) in {0, 0.1, …, 0.9}³, so no
    /// channel exceeds 0.9 and nothing upstream can clip. Any rail that appears after Saturation was
    /// created by Saturation.
    private func patchGrid() -> CIImage {
        let edge = 8, tiles = 32, size = edge * tiles
        var rgba = [Float](repeating: 0.5, count: size * size * 4)
        for i in 0..<(size * size) { rgba[i * 4 + 3] = 1 }
        for patch in 0..<1000 {
            let level = (Float(patch / 100) / 10, Float(patch / 10 % 10) / 10, Float(patch % 10) / 10)
            let x0 = (patch % tiles) * edge, y0 = (patch / tiles) * edge
            for y in y0..<(y0 + edge) {
                for x in x0..<(x0 + edge) {
                    let i = (y * size + x) * 4
                    rgba[i] = level.0
                    rgba[i + 1] = level.1
                    rgba[i + 2] = level.2
                }
            }
        }
        return CIImage(
            bitmapData: rgba.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: size * 16,
            size: CGSize(width: size, height: size), format: .RGBAf, colorSpace: space)
    }

    /// Writes the output transform's 8-bit Display P3 encoding, so the image can be inspected as
    /// delivered. Only used when `KROMORA_SATURATION_PREVIEW_DIR` is set.
    private func writePNG(_ p: Pixels, gain: Float, to url: URL) throws {
        var bytes = [UInt8](repeating: 255, count: p.count * 4)
        for i in 0..<p.count {
            for c in 0..<3 {
                bytes[i * 4 + c] = UInt8((encodedDelivered(p.channel(i, c), gain: gain) * 255).rounded())
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try XCTUnwrap(CGImage(
            width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: p.width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "PNG write failed for \(url.path)")
    }

    /// KRMA-1185. Saturation +50 and +100 through the production `RenderPipeline.applyColor`
    /// (CIColorControls on extended linear Display P3, then the output transform), against a candidate
    /// that keeps the same chroma law and resolves out-of-range results along the luma line. Looks off,
    /// `vivid-slide` and `cine-flat`. Sources: the local RAWs, the local standard JPEG, and the
    /// generated patch grid. Every row is compared with the same Look and no edit, at matched
    /// whole-frame brightness, after one identical output transform.
    func testPrintSaturationDeliveryClipping() throws {
        let scale = RenderScale.preview(maxSize: CGSize(width: 800, height: 800))

        var sources: [(name: String, image: CIImage)] = []
        for url in Fixtures.localRAWURLs {
            let source = ImageSource(url: url, nativeExtent: CGSize(width: 4000, height: 3000))
            if let image = RenderPipeline.developedSource(source, rawDevelop: .neutral, scale: scale) {
                sources.append((url.lastPathComponent, image))
            }
        }
        if let raw = Fixtures.localRAWURLs.first {
            let jpg = raw.deletingLastPathComponent().appendingPathComponent("DSC00366.JPG")
            if FileManager.default.fileExists(atPath: jpg.path),
                let native = CIImage(contentsOf: jpg)?.extent.size,
                let image = RenderPipeline.developedSource(
                    ImageSource(url: jpg, nativeExtent: native), rawDevelop: .neutral, scale: scale)
            {
                sources.append(("DSC00366.JPG (standard)", image))
            }
        }
        sources.append(("generated patch grid", patchGrid()))

        var looks: [(name: String, lut: CubeLUT?)] = [("off", nil)]
        for name in ["vivid-slide", "cine-flat"] {
            looks.append((name, try starterLook(name)))
        }
        let previewDirectory = ProcessInfo.processInfo.environment["KROMORA_SATURATION_PREVIEW_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Rec. 709 luma, the weighting `CIColorControls` applies. A Display P3 luma is not a candidate:
        // on unclipped pixels it moves colour where the control does not (see the AGREE lines).
        let luma709: (Float, Float, Float) = (0.2126, 0.7152, 0.0722)
        let satValues = [50.0, 100.0]

        for (sourceIndex, source) in sources.enumerated() {
            let baseP = read(source.image)
            let regs = regions(of: baseP)
            print("SATDELIVERY source\(sourceIndex) \(source.name) \(baseP.width)x\(baseP.height) satRegion=\(regs.saturated.count)")

            // Pre-Look images per Saturation value and method. Both start from the same neutral decode.
            var corrected: [(sat: Double, method: String, pixels: Pixels)] = []
            for sat in satValues {
                let production = read(RenderPipeline.applyColor(
                    ColorAdjustments(saturation: sat), to: source.image))
                let candidate = gamutPreserving(baseP, multiplier: Float(1 + sat / 100), luma: luma709)
                let agree = unclippedAgreement(production: production, candidate: candidate)
                print(String(
                    format: "  AGREE sat%+.0f candidate vs production: unclipped share=%.4f mean|Δ|=%.3f/255 peak=%.2f/255",
                    sat, agree.share, agree.mean, agree.peak))
                corrected.append((sat, "production", production))
                corrected.append((sat, "candidate", candidate))
            }

            for look in looks {
                func lit(_ image: CIImage) -> CIImage {
                    guard let lut = look.lut else { return image }
                    return lut.apply(to: image, intensity: 1) ?? image
                }
                let reference = read(lit(source.image))
                let referenceMedian = median(reference)
                print(deliveryLine(
                    "base", sat: 0, look: look.name,
                    deliveryStats(
                        reference, corrected: baseP, before: baseP, reference: reference,
                        regions: regs, referenceMedian: referenceMedian, multiplier: 1)))

                for item in corrected {
                    let rendered = read(lit(ciImage(from: item.pixels)))
                    let stats = deliveryStats(
                        rendered, corrected: item.pixels, before: baseP, reference: reference,
                        regions: regs, referenceMedian: referenceMedian,
                        multiplier: Float(1 + item.sat / 100))
                    print(deliveryLine(item.method, sat: item.sat, look: look.name, stats))

                    if let previewDirectory, look.name == "off", item.sat == 100 {
                        try FileManager.default.createDirectory(
                            at: previewDirectory, withIntermediateDirectories: true)
                        try writePNG(rendered, gain: stats.gain, to: previewDirectory
                            .appendingPathComponent("source\(sourceIndex)-\(item.method).png"))
                        if item.method == "production" {
                            try writePNG(reference, gain: 1, to: previewDirectory
                                .appendingPathComponent("source\(sourceIndex)-base.png"))
                        }
                    }
                }
            }
        }
    }
}
