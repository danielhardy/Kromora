import Foundation

/// How the global Luminance noise reduction control reaches the pixels of a RAW source (KRMA-1175).
///
/// **What moves.** Luminance noise reduction is routed to `CIRAWFilter.luminanceNoiseReductionAmount`
/// where the file's decoder supports it. The decoder denoises sensor data before the tone curve and
/// the Look. Measured 1:1 on four Sony ARWs at matched flat-field noise it keeps 98–100% of edge
/// contrast where `CINoiseReduction` keeps 53–83% on the files where both reach the match, and it
/// shows no overshoot (`docs/research/measurements.md`). A routed channel is **removed from the RGB stage
/// entirely** (its Amount, Detail and Contrast are reset on the derived document), so it is applied
/// once.
///
/// **What stays RGB, and why.**
/// - **Colour noise reduction.** Raising `colorNoiseReductionAmount` from its 0.5 default to 1.0
///   changed flat-patch chroma noise by under 2% on all four files, while the RGB control reaches
///   large reductions. The decoder's upward range does not serve the control's intent.
/// - **Sharpening** (Amount, Radius, Detail, Masking). `CIRAWFilter.sharpnessAmount` has no radius or
///   edge mask, and the decoder's default sits at 0.83–1.0 on the measured Sony files, leaving at most
///   0.17 of headroom and none on two of four. Routing would make the control a near no-op on exactly
///   the files that need it.
/// - **DNG sources (KRMA-1184).** The decoder's Luminance response is not monotonic on DNG. Writing the
///   amount directly, below 0.5 it removes flat noise smoothly with no edge loss, at exactly 0.5 it is
///   noisier than doing nothing (+43%, +7%, +25% on the three DNGs measured), and above 0.5 it loses
///   15–33% of edge contrast at 0.51 while removing *less* noise as the amount rises. The Sony ARWs
///   show none of this. The DNG default is 0, so the slider reached this step directly: slider 50 made
///   a DNG noisier than slider 0. Below 0.5 the decoder is monotonic on all three files, so a cap is a
///   real option, but it was rejected: capped at 0.49 the decoder removes 81% of flat noise on the
///   Samsung and 3% and 20% on the two iPhone ProRAWs, so on phone files the slider would be nearly
///   inert. The RGB path removes 50% on the iPhone files and is monotonic on all three, so DNG stays in
///   RGB, which renders the same as a standard image. The cost is the RGB edge softening on the Samsung
///   at high amounts, where the decoder kept edges (the trade-off is in `docs/research/measurements.md`).
///   The decoder flag is still reported truthfully (`RAWCapabilities.isLuminanceNoiseReductionSupported`).
/// - Standard images; local-mask noise reduction and sharpness; and any RAW whose decoder reports
///   luminance noise reduction unsupported.
///
/// **Mapping.** The decoder's default is a per-image value (0.0015 on a low-ISO frame, 0.71 at ISO
/// 2000), so slider 0 must leave it alone and the control must only ever add noise reduction on top
/// of it:
///
///     amount = base + (1 − base) × strength
///     strength = (noise / 100) × (1 − 0.65 × contrast / 100) × (1.5 − detail / 100)
///
/// `base` is an explicit `rawDevelop` amount if the document has one, else the decoder's default.
/// `contrast` keeps the RGB meaning (retain part of the unfiltered source), at the same 0.65 weight.
/// `detail` is the RGB "recover detail after smoothing" knob: the decoder has no sharpness inside its
/// noise reduction, so the equivalent intent is to smooth less (×1.0 at the default 50, ×0.5 at 100,
/// ×1.5 at 0). `strength` is clamped to 1. This is a stable, monotonic mapping into the decoder's
/// remaining headroom, **not** a claim that decoder and RGB amounts are equivalent — the matched
/// comparison in `docs/research/measurements.md` shows they are not. The Apple default is the floor and the control
/// scales the same decoder parameter, so the two never stack.
///
/// Like exposure routing this happens on a derived document; the stored document, undo history,
/// clipboard and package are untouched, and routing a routed document changes nothing (the routed
/// channel's amount is zero).
enum RAWDetailRouting {
    /// The decoder amount the Luminance controls ask for on top of `base`.
    static func decoderAmount(base: Double, noise: Double, detail: Double, contrast: Double) -> Double {
        let strength = min(1, noise / 100 * (1 - contrast / 100 * 0.65) * (1.5 - detail / 100))
        return min(1, base + (1 - base) * strength)
    }

    /// Whether routing `document` needs the decoder's support flag and default. False for a DNG, which
    /// never routes Luminance noise reduction (see above), so its decoder state is not read for this.
    static func needsDecoderState(_ document: EditDocument, isDNG: Bool = false) -> Bool {
        !isDNG && document.effects.detail.luminanceNoise > 0
    }
}

extension EditDocument {
    /// Fold supported global Luminance noise reduction into `rawDevelop`; see `RAWDetailRouting`.
    /// Reached only for a non-DNG RAW: the caller has already checked `needsDecoderState`.
    func routingNoiseReduction(decoder: RAWCapabilities) -> EditDocument {
        var routed = self
        let detail = effects.detail
        if detail.luminanceNoise > 0, decoder.isLuminanceNoiseReductionSupported {
            routed.rawDevelop.luminanceNoiseReductionAmount = RAWDetailRouting.decoderAmount(
                base: rawDevelop.luminanceNoiseReductionAmount
                    ?? decoder.luminanceNoiseReductionAmount,
                noise: detail.luminanceNoise, detail: detail.luminanceDetail,
                contrast: detail.luminanceContrast)
            routed.effects.detail.luminanceNoise = 0
            routed.effects.detail.luminanceDetail = DetailAdjustments.neutral.luminanceDetail
            routed.effects.detail.luminanceContrast = DetailAdjustments.neutral.luminanceContrast
        }
        return routed
    }
}
