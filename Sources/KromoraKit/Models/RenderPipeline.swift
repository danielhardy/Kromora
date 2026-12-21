import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

/// Turns an `EditDocument` into one lazy `CIImage`. A pure function — no `CIContext`, no rasterizing,
/// no state.
///
/// This is the middle layer of Phase 2: the document describes the look, this folds it into a filter
/// graph, and `actor RenderEngine` (Step 4) evaluates that graph at one of two scales. **Preview and
/// export call this same function and differ only in `scale`**, which is what makes their agreement
/// structural rather than a coincidence that two code paths currently maintain. See
/// `docs/architecture/engineering.md`.
///
/// Nothing here is rasterized. Every stage hands the next a lazy `CIImage`, so no pixels are produced
/// until the engine renders the graph. How many GPU passes that takes is Core Image's decision (it may
/// fuse kernels or split the graph at stages that need intermediates) and is not asserted here;
/// measure it with a profile rather than inferring it from the graph being lazy.
enum RenderPipeline {

    /// Increment whenever the pixels produced by the graph can change without a cache-key input
    /// changing. This makes cache invalidation explicit when the pipeline evolves.
    ///
    /// This is the *pixel* epoch only. Persisted presentation frames keep it in their
    /// `FrameSignature`, so a bump demotes them to stale-compatible (shown, then refined once)
    /// instead of wiping them. The frame container's own layout is versioned independently by
    /// `PresentationFrameEnvelope.storageFormatVersion`.
    /// v2 added the Light stage to the graph. v3 refines its non-neutral mapping to the native EV
    /// plus tonal-curve implementation. v4 clamps the tone curve's interior points to stay
    /// monotonic; some Contrast/Highlights/Shadows combinations previously produced a curve that
    /// inverted tones locally, so affected documents render different pixels even though the
    /// document schema is unchanged. v5 adds the Whites and Blacks endpoint stages. v6 adds the
    /// editable master RGB curve. v7 adds the global Color stage. v8 adds the GPU HSL mixer stage.
    /// v9 adds three-way color grading. v10 replaces the master curve's 64³ cube with a sampled
    /// 1D Core Image kernel while preserving the piecewise-linear transfer function. v11 adds the
    /// GPU-backed Texture, Clarity, and Dehaze Effects stage. v12 adds the post-LUT vignette stage.
    /// v13 adds deterministic, resolution-aware post-LUT grain. v14 preserves the grain seed's
    /// full 32-bit entropy when passing it to the GPU kernel. v15 adds the post-LUT crop stage.
    /// v16 formalizes the reusable prefix boundary (then pre-LUT, renamed graded in v36).
    /// v17 bounds and sanitizes the Dehaze output before it can be reused or presented. v18 applies
    /// the same finite-input and exact-
    /// extent contract to Clarity's spatial stage. v19 adds the ordered local-mask boundary.
    /// v20 evaluates the vignette as a destination-coordinate color kernel so tiled GPU evaluation
    /// cannot reinterpret the full-frame geometry through a sampler tile.
    /// v21 evaluates the grain field as a destination-coordinate color kernel for the same reason.
    /// v23 bakes the EXIF orientation into every RAW decode. `CIRAWFilter.outputImage` is
    /// sensor-native, so an orientation-3 ARW rendered upside-down while its ImageIO thumbnail
    /// (transform baked) stood upright.
    /// v24 adds the durable quarter-turn image rotation stage.
    /// v25 stops re-baking that tag: `CIRAWFilter` already orients `outputImage`, and a second
    /// bake turned portrait RAWs (EXIF 5–8) back into landscape. v26 preserves full-source local
    /// mask coordinates when a preview is evaluated from a non-nil source ROI. v27 makes thumbnail
    /// source sizing crop-aware so a settled crop is not enlarged from an under-sized raster.
    /// v28 adds the non-destructive flip/straighten geometry stage before crop. v29 adds the
    /// bounded vertical/horizontal perspective stage. v30 normalizes straighten output onto its
    /// geometry AABB so post-geometry ROI previews share the planner's frame. v31 aligns the
    /// standard-image Tint sign with the green-to-magenta UI track; previously positive values
    /// rendered greener while RAW positive values rendered magenta. v34 gives luminance and colour
    /// noise reduction independent filter passes; the previous max-based mapping made them aliases.
    /// v35 widens HSL mixer hue endpoints from ±30° to ±60° so channel Hue travel matches a
    /// more visible photographic shift (tracks share ``ColorMixerChannel.hueEndpointDegrees``).
    /// v36 moved the Look (LUT) to the head of the adjustment chain (superseded by v41).
    /// v37 is the Display P3 release (KRMA-1121): the engine evaluates the graph in extended linear
    /// Display P3 and every raster and export is encoded in Display P3, so frames and caches written
    /// by an sRGB-era build are stale.
    /// v38 uses a true affine straighten rotation and its uncropped analytic AABB. Frames produced
    /// with v37's straighten filter and compensating stretch contain different pixels and must be
    /// refined against the corrected geometry.
    /// v39 samples the tone-curve lookup from its own 256×1 extent. Settled crops that missed that
    /// texture rendered black and must be refined against the corrected region.
    /// v40 routes global Exposure through `CIRAWFilter.exposure` for RAW sources
    /// (`RAWExposureRouting`), so RAW frames and caches rendered with RGB exposure are stale.
    /// v41 (KRMA-1178) moves the Look after the core corrections: ordered nodes, Light, and Color
    /// now run before it, and spatial Effects and Detail after it (v36's Look-first order is
    /// superseded). Any document combining a Look with non-neutral sliders renders different pixels.
    /// v42 (KRMA-1180) calibrates RAW Exposure per decoder family: a local-tone-map decoder (Apple
    /// ProRAW) now maps one slider stop to one decoder stop instead of 0.75, so those frames differ.
    /// v43 (KRMA-1204, KRMA-1202) evaluates tone curves in sRGB-encoded coordinates through a
    /// 1024-texel table without clamping extended values, and scales Detail to native-source pixels.
    /// Active curves and Detail now change rendered frames; this single accuracy-batch bump
    /// invalidates frames produced by the previous pixel pipeline.
    /// v44 (KRMA-1184) keeps Luminance noise reduction in RGB for DNG sources, where the decoder's
    /// response is non-monotonic. RAW DNG frames rendered with decoder Luminance NR are stale.
    static let pixelEpoch = 44

    /// Build the graph for `document` over `source`.
    ///
    /// - Parameters:
    ///   - source: how to reproduce the source. A RAW is re-developed here, from the bytes, because
    ///     `CIRAWFilter` must be configured before it yields an image (§4.2).
    ///   - document: the look.
    ///   - lut: the LUT `document.lut.lutID` resolves to, or `nil`.
    ///   - scale: preview or full. Applied **early** — see `developedSource`.
    ///   - space: the LUT interpolation space. Output *encoding* is the engine's half of the seam;
    ///     both read one `WorkingSpace` so they cannot drift (§4.4).
    ///   - lutCache: reusable cube filters. `nil` builds one per call, which is correct but wasteful.
    ///
    /// - Returns: the graph, or `nil` if the source could not be decoded.
    ///
    /// **An unresolved LUT renders without the LUT rather than failing.** If `document.lut.lutID` is
    /// set but `lut` is `nil` — the file was deleted, the library has not finished scanning — this
    /// returns the ungraded image. Resolution is the caller's job and the caller is the layer that can
    /// report it; blanking the preview on every render would turn a missing file into a broken app,
    /// and reporting it per render would mean reporting it sixty times a second. Validate at load and
    /// report there (§7).
    static func buildImage(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT?,
        scale: RenderScale,
        space: WorkingSpace = .current,
        lutCache: LUTFilterCache? = nil,
        sourceROI: CGRect? = nil
    ) -> CIImage? {
        let document = document.routedForRendering(
            source: source.kind, isDNG: source.isDNG,
            decoder: source.kind == .raw
                && RAWExposureRouting.needsDecoderState(document, isDNG: source.isDNG)
                ? rawFilter(for: source.backing).map(
                    RenderEngine.InteractiveRAWFilterSession.captureCapabilities)
                : nil)
        guard
            let developed = developedSource(
                source, rawDevelop: document.rawDevelop, scale: scale, rotation: document.rotation
            )
        else {
            return nil
        }
        let orientedNativeExtent = document.rotation.orientedExtent(source.nativeExtent)
        let retouchedSource = RetouchRenderer.apply(
            document.retouch, to: developed, sourceSize: developed.extent.size,
            maskRenderer: LocalMaskRenderer()
        )
        let orientedDeveloped = applyingRotation(document.rotation, to: retouchedSource)
        let geometricallyDeveloped = applyingGeometry(document.crop, to: orientedDeveloped)
        let geometryNativeExtent = geometryExtent(of: orientedNativeExtent, for: document.crop)
        let fullFrame = scaledSourceExtent(
            nativeExtent: geometryNativeExtent,
            imageExtent: geometricallyDeveloped.extent,
            scale: scale.factor(for: geometryNativeExtent)
        )
        // A mirror or deskew changes the source coordinate space. Disable the viewport ROI for
        // that case so it cannot be applied in pre-transform coordinates and clip the wrong pixels.
        let visibleROI = (!scale.isFull && !document.crop.hasGeometryTransform ? sourceROI : nil)
        let processingROI = visibleROI.map {
            expandedSourceROI(
                $0, nativeExtent: orientedNativeExtent,
                needsSpatialSupport: document.hasSpatialWork)
        }
        let working =
            processingROI.map {
                cropSourceROI($0, nativeExtent: orientedNativeExtent, in: geometricallyDeveloped)
            } ?? geometricallyDeveloped
        let earlyCrop = visibleROI != nil
        let finalFrame: CGRect? = {
            guard earlyCrop, let crop = document.crop.normalizedRect else {
                return earlyCrop ? fullFrame : nil
            }
            return CGRect(
                x: fullFrame.minX + crop.minX * fullFrame.width,
                y: fullFrame.minY + crop.minY * fullFrame.height,
                width: crop.width * fullFrame.width,
                height: crop.height * fullFrame.height
            )
        }()
        let result = buildImage(
            developed: working, document: document, lut: lut, space: space, lutCache: lutCache,
            includePostRenderWhiteBalance: source.kind == .standard,
            grainSeed: grainSeed(for: source), applyCommittedCrop: !earlyCrop,
            spatialReferenceExtent: earlyCrop ? fullFrame : nil,
            finalFrameExtent: finalFrame, applyRotation: false,
            retouchSourceSize: source.nativeExtent.hasUsableArea ? source.nativeExtent : nil,
            retouchSourceAlreadyApplied: true,
            renderScale: scale.factor(for: geometryNativeExtent)
        )
        guard let visibleROI, earlyCrop else { return result }
        return result.cropped(
            to: scaledSourceRect(
                visibleROI, nativeExtent: orientedNativeExtent, imageExtent: fullFrame
            ))
    }

    /// The graph from an **already-developed** source onwards — global corrections, the Look,
    /// global finishing, local adjustments, then post-crop composition effects.
    ///
    /// Split out so a caller that already holds the developed image can skip the source stage.
    /// `RenderEngine` does exactly that, and it is not a micro-optimization: Core Image caches decoded
    /// intermediates **per `CIImage` instance**, so rebuilding the source image on every render throws
    /// that cache away and re-decodes the file. Measured on a 6000×4000 source, rebuilding it per
    /// render cost 156 ms against 0.6 ms for reusing one — a 272× regression on every intensity tick.
    ///
    /// This stays pure; the memo lives on the actor, where mutable state belongs.
    static func buildImage(
        developed: CIImage,
        document: EditDocument,
        lut: CubeLUT?,
        space: WorkingSpace = .current,
        lutCache: LUTFilterCache? = nil,
        toneCurveCache: ToneCurveFilterCache? = nil,
        includePostRenderWhiteBalance: Bool = true,
        grainSeed: UInt32 = 0,
        applyCommittedCrop: Bool = true,
        spatialReferenceExtent: CGRect? = nil,
        finalFrameExtent: CGRect? = nil,
        applyRotation: Bool = true,
        retouchSourceSize: CGSize? = nil,
        retouchSourceAlreadyApplied: Bool = false,
        renderScale: CGFloat = 1
    ) -> CIImage {
        let orientedSource = developed
        let retouchedSource =
            retouchSourceAlreadyApplied
            ? orientedSource
            : RetouchRenderer.apply(
                document.retouch, to: orientedSource,
                sourceSize: retouchSourceSize ?? orientedSource.extent.size,
                maskRenderer: LocalMaskRenderer()
            )
        let developed =
            applyRotation
            ? applyingGeometry(
                document.crop, to: applyingRotation(document.rotation, to: retouchedSource))
            : retouchedSource
        let sourceSize = developed.extent.size
        let adjusted = buildGradedImage(
            developed: developed, document: document, lut: lut, space: space, lutCache: lutCache,
            toneCurveCache: toneCurveCache,
            includePostRenderWhiteBalance: includePostRenderWhiteBalance,
            spatialReferenceExtent: spatialReferenceExtent, renderScale: renderScale
        )
        return buildImage(
            graded: adjusted, document: document,
            grainSeed: grainSeed, applyCommittedCrop: applyCommittedCrop,
            finalFrameExtent: finalFrameExtent, sourceSize: retouchSourceSize ?? sourceSize
        )
    }

    /// Finish a graph from a reusable image after global corrections, the Look, and global finishing.
    static func buildImage(
        graded: CIImage,
        document: EditDocument,
        grainSeed: UInt32 = 0,
        applyCommittedCrop: Bool = true,
        finalFrameExtent: CGRect? = nil,
        sourceSize: CGSize? = nil
    ) -> CIImage {
        // Crop is a composition stage: all look work above is evaluated over the source, while
        // vignette and grain below describe the final cropped frame. This also keeps preview,
        // comparison, and full-resolution export on one extent-changing path.
        let cropped = applyCommittedCrop ? applyCrop(document.crop, to: graded) : graded
        let frame = finalFrameExtent ?? cropped.extent
        let vignetted = applyVignette(document.effects.vignette, to: cropped, frameExtent: frame)
        return applyGrain(
            document.effects.grain, to: vignetted, seed: grainSeed,
            frameExtent: frame)
    }

    /// Build the one intentionally materializable expensive prefix, in the product's canonical
    /// order (KRMA-1178): **corrections → Look → global finishing**. Keeping it as one graph
    /// preserves Core Image fusion within the prefix while allowing a caller to complete it once
    /// and reuse the result when local layers/crop/vignette/grain change.
    ///
    /// 1. Core global corrections (`buildCorrectedImage`): Light, then Color (vibrance, saturation,
    ///    mixer, grading), then the ordered adjustment nodes (standard-image white balance and any
    ///    exposure/highlight-shadow/colour/vibrance nodes). RAW white balance and exposure were
    ///    already applied by the decoder and are not applied again here.
    /// 2. The Look, a distinct creative grade over that corrected image, in its declared
    ///    authoring space. Intensity crossfades between the corrected image and the graded result.
    /// 3. Global spatial Effects (Texture, Clarity, Dehaze), then Detail. Local layers, crop,
    ///    vignette, and grain follow outside the prefix.
    static func buildGradedImage(
        developed: CIImage,
        document: EditDocument,
        lut: CubeLUT?,
        space: WorkingSpace = .current,
        lutCache: LUTFilterCache? = nil,
        toneCurveCache: ToneCurveFilterCache? = nil,
        includePostRenderWhiteBalance: Bool = true,
        spatialReferenceExtent: CGRect? = nil,
        renderScale: CGFloat = 1
    ) -> CIImage {
        let corrected = buildCorrectedImage(
            developed: developed, document: document, toneCurveCache: toneCurveCache,
            includePostRenderWhiteBalance: includePostRenderWhiteBalance
        )
        let looked = applyLUT(document.lut, lut: lut, to: corrected, cache: lutCache)
        // Vignette is deliberately held until after crop because it is a final composition effect
        // and its mask must describe the post-crop frame.
        let effectsAdjusted = applySpatialEffects(
            document.effects, to: looked, spatialReferenceExtent: spatialReferenceExtent
        )
        return applyDetailControls(
            document.effects.detail, to: effectsAdjusted,
            referenceExtent: spatialReferenceExtent ?? developed.extent, renderScale: renderScale)
    }

    /// The core global photographic corrections that precede the Look.
    ///
    /// Light runs its fixed sub-order, Color its own (see `applyLight` and `applyColor`), and the
    /// ordered nodes (the persisted standard-image white balance and any other node) follow in array
    /// order. That is the relative order these stages already had; only the Look moved, so the
    /// corrections keep their calibration (Auto's white-balance node is tuned against it). No node is
    /// dropped or deferred past the Look.
    static func buildCorrectedImage(
        developed: CIImage,
        document: EditDocument,
        toneCurveCache: ToneCurveFilterCache? = nil,
        includePostRenderWhiteBalance: Bool = true
    ) -> CIImage {
        let adjustmentNodes =
            includePostRenderWhiteBalance
            ? document.adjustments
            : document.adjustments.filter { $0.slot != .temperatureTint }
        let lightAdjusted = applyLight(document.light, to: developed, cache: toneCurveCache)
        let colorAdjusted = applyColor(document.color, to: lightAdjusted)
        return applyAdjustments(adjustmentNodes, to: colorAdjusted)
    }

    /// Apply ordered local layers after all global work (corrections, the Look, and finishing). `masks` contains
    /// renderer-owned, already-composited soft alpha images; keeping resolution and Core Image
    /// types out of `LocalMaskResolving` makes this function usable for both preview and export.
    /// Each adjusted variant is derived from the layer's input, then blended back over that exact
    /// input before the next layer is visited.
    static func applyLocalAdjustments(
        _ layers: [LocalAdjustmentLayer],
        masks: [UUID: CIImage],
        to image: CIImage,
        spatialReferenceExtent: CGRect? = nil,
        renderScale: CGFloat = 1
    ) -> CIImage {
        layers.reduce(image) { input, layer in
            guard layer.hasVisibleLook, let mask = masks[layer.id],
                input.extent.width.isFinite, input.extent.height.isFinite,
                input.extent.width > 0, input.extent.height > 0
            else { return input }
            var adjusted = applyLight(
                LightAdjustments(
                    exposure: layer.adjustments.exposure,
                    contrast: layer.adjustments.contrast,
                    highlights: layer.adjustments.highlights,
                    shadows: layer.adjustments.shadows,
                    whites: layer.adjustments.whites,
                    blacks: layer.adjustments.blacks
                ), to: input)
            adjusted = applyColor(
                ColorAdjustments(
                    vibrance: layer.adjustments.vibrance,
                    saturation: layer.adjustments.saturation
                ), to: adjusted)
            adjusted = applySpatialEffects(
                EffectsAdjustments(
                    texture: layer.adjustments.texture,
                    clarity: layer.adjustments.clarity,
                    dehaze: layer.adjustments.dehaze
                ), to: adjusted, spatialReferenceExtent: spatialReferenceExtent ?? input.extent)
            adjusted = applyDetailControls(
                DetailAdjustments(
                    sharpeningAmount: layer.adjustments.sharpness,
                    // A local layer has one Noise Reduction control. Route it through the luminance
                    // path once; setting both global controls would apply two full filter passes.
                    luminanceNoise: layer.adjustments.noiseReduction
                ), to: adjusted, referenceExtent: spatialReferenceExtent ?? input.extent,
                renderScale: renderScale)
            if layer.adjustments.moireReduction > 0 {
                let softened = clampedFilter(adjusted, "CIMedianFilter", parameters: [:])
                adjusted = blend(
                    effect: softened, over: adjusted,
                    amount: CGFloat(layer.adjustments.moireReduction / 100),
                    mask: nil, extent: adjusted.extent)
            }
            if layer.adjustments.temperature != 6500 || layer.adjustments.tint != 0 {
                adjusted = applyAdjustments(
                    [
                        .temperatureTint(
                            temp: layer.adjustments.temperature, tint: layer.adjustments.tint
                        )
                    ], to: adjusted)
            }
            return blend(
                effect: adjusted, over: input,
                amount: CGFloat(layer.amount), mask: mask, extent: input.extent
            )
        }
    }

    /// Only cache a prefix when it contains work beyond the developed source. A neutral prefix is
    /// intentionally left lazy so a normal image still benefits from Core Image's graph fusion.
    /// An active, resolved Look counts as work.
    static func hasPrefixWork(
        _ document: EditDocument,
        lut: CubeLUT?,
        includePostRenderWhiteBalance: Bool = true
    ) -> Bool {
        if lut != nil, !document.lut.isIdentity { return true }
        let hasAdjustment = document.adjustments.contains { node in
            if !includePostRenderWhiteBalance, case .temperatureTint = node { return false }
            return !node.isIdentity
        }
        return !document.light.isIdentity || !document.color.isIdentity
            || document.effects.texture != 0 || document.effects.clarity != 0
            || document.effects.dehaze != 0 || !document.effects.detail.isIdentity || hasAdjustment
    }

    /// Apply a normalized freeform crop without rasterizing. The rectangle is bottom-left based,
    /// like Core Image; the editor converts its top-left screen coordinates before committing it.
    static func applyCrop(_ crop: CropAdjustments, to image: CIImage) -> CIImage {
        guard let normalizedRect = crop.normalizedRect,
            !crop.isIdentity,
            image.extent.width.isFinite, image.extent.height.isFinite,
            image.extent.width > 0, image.extent.height > 0
        else { return image }

        let extent = image.extent
        let cropRect = CGRect(
            x: extent.minX + normalizedRect.minX * extent.width,
            y: extent.minY + normalizedRect.minY * extent.height,
            width: normalizedRect.width * extent.width,
            height: normalizedRect.height * extent.height
        )
        return image.cropped(to: wholePixelCropRect(cropRect, within: extent))
    }

    /// Snap a fractional crop rectangle inward to whole pixels. Core Image reports a cropped
    /// extent rounded outward but keeps the fractional edge in the pixels, so the outermost
    /// row/column on the top and right of a fractional crop was only partially covered. That
    /// partial alpha presented as a thin light stroke on those edges (KRMA-689). Whole-pixel
    /// edges cost at most one source pixel per side and keep every output pixel fully covered.
    static func wholePixelCropRect(_ rect: CGRect, within extent: CGRect) -> CGRect {
        let minX = max(extent.minX, rect.minX.rounded(.up))
        let minY = max(extent.minY, rect.minY.rounded(.up))
        let maxX = min(extent.maxX, rect.maxX.rounded(.down))
        let maxY = min(extent.maxY, rect.maxY.rounded(.down))
        guard maxX - minX >= 1, maxY - minY >= 1 else { return rect }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Apply a canonical quarter-turn while keeping the result in Core Image's finite image
    /// extent. `CIImage.oriented` also performs the required translation, so the returned image
    /// starts at the same zero-based coordinate convention used by the source decoder.
    static func applyingRotation(_ rotation: ImageRotation, to image: CIImage) -> CIImage {
        guard let orientation = rotation.coreImageOrientation else { return image }
        return image.oriented(orientation)
    }

    /// Apply the continuous crop geometry in the same oriented coordinate space used by the crop
    /// rectangle. The stage order is quarter-turn rotation (at the call site), mirror, straighten,
    /// perspective, then crop. Core Image keeps this lazy, so preview and export receive the same graph.
    static func applyingGeometry(_ crop: CropAdjustments, to image: CIImage) -> CIImage {
        var result = image
        if crop.flipHorizontal || crop.flipVertical {
            let extent = result.extent
            let transform = CGAffineTransform(
                a: crop.flipHorizontal ? -1 : 1, b: 0,
                c: 0, d: crop.flipVertical ? -1 : 1,
                tx: crop.flipHorizontal ? 2 * extent.midX : 0,
                ty: crop.flipVertical ? 2 * extent.midY : 0
            )
            result = result.transformed(by: transform)
        }
        if crop.straightenAngle != 0 {
            // Rotate about the image centre with a plain affine transform. `CIStraightenFilter`
            // keeps the source extent, clips the rotated corners, and zooms the pixels, so it
            // cannot produce the full rotated bounding box the crop workspace and
            // ResolutionPlanner describe (KRMA-1149). Core Image computes the exact rotated AABB
            // for the affine path; rebase it to a zero origin to match the decoder convention.
            let sourceExtent = result.extent
            let radians = CGFloat(crop.straightenAngle * .pi / 180)
            let center = CGPoint(x: sourceExtent.midX, y: sourceExtent.midY)
            let rotated = result.transformed(
                by: CGAffineTransform(translationX: center.x, y: center.y)
                    .rotated(by: radians)
                    .translatedBy(x: -center.x, y: -center.y))
            // Core Image rounds the rotated extent outward, which can add a pixel or two of
            // transparent fringe per side. Crop to the analytic bounding box (nearest whole
            // pixel) around the same centre so the extent matches `geometryExtent`.
            let aabb = geometryExtent(of: sourceExtent.size, for: crop)
            let width = max(1, aabb.width.rounded())
            let height = max(1, aabb.height.rounded())
            result =
                rotated
                .transformed(
                    by: CGAffineTransform(
                        translationX: width / 2 - center.x, y: height / 2 - center.y
                    )
                )
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return applyingPerspective(crop, to: result)
    }

    /// Correct a bounded source trapezoid into the current image frame. Using
    /// `CIPerspectiveCorrection` keeps the output fully populated, unlike a destination
    /// quadrilateral transform that can expose transparent wedges at the crop boundary.
    static func applyingPerspective(_ crop: CropAdjustments, to image: CIImage) -> CIImage {
        guard crop.verticalPerspective != 0 || crop.horizontalPerspective != 0,
            image.extent.width.isFinite, image.extent.height.isFinite,
            image.extent.width > 0, image.extent.height > 0
        else { return image }

        let extent = image.extent
        let vertical = CGFloat(crop.verticalPerspective) * 0.45 * extent.width
        let horizontal = CGFloat(crop.horizontalPerspective) * 0.45 * extent.height
        func bounded(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(point.x, extent.minX), extent.maxX),
                y: min(max(point.y, extent.minY), extent.maxY)
            )
        }

        // Positive values narrow the top/left side of the source quadrilateral. The clamp is
        // intentional: even malformed persisted values cannot create a reversed quadrilateral.
        let topLeft = bounded(CGPoint(x: extent.minX + vertical, y: extent.maxY - horizontal))
        let topRight = bounded(CGPoint(x: extent.maxX - vertical, y: extent.maxY + horizontal))
        let bottomRight = bounded(CGPoint(x: extent.maxX + vertical, y: extent.minY - horizontal))
        let bottomLeft = bounded(CGPoint(x: extent.minX - vertical, y: extent.minY + horizontal))
        guard topLeft.x < topRight.x, bottomLeft.x < bottomRight.x,
            bottomLeft.y < topLeft.y, bottomRight.y < topRight.y
        else { return image }

        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: topLeft), forKey: "inputTopLeft")
        filter.setValue(CIVector(cgPoint: topRight), forKey: "inputTopRight")
        filter.setValue(CIVector(cgPoint: bottomRight), forKey: "inputBottomRight")
        filter.setValue(CIVector(cgPoint: bottomLeft), forKey: "inputBottomLeft")
        guard let corrected = filter.outputImage,
            corrected.extent.width.isFinite, corrected.extent.height.isFinite,
            corrected.extent.width > 0, corrected.extent.height > 0
        else {
            return image
        }

        // CIPerspectiveCorrection chooses the output rectangle from the source trapezoid. That
        // rectangle can be taller/wider than the source (for example, correcting a narrowed top
        // edge), while the crop workspace's presentation surface is deliberately planned against
        // the unchanged full-source frame. Rebase the corrected pixels into that frame so a
        // retained Metal texture and its presentation extent continue to describe the same photo
        // coordinate system. The projective correction remains intact; only its output canvas is
        // normalized to the geometry stage's source extent.
        let correctedExtent = corrected.extent
        let scaleX = extent.width / correctedExtent.width
        let scaleY = extent.height / correctedExtent.height
        guard scaleX.isFinite, scaleX > 0, scaleY.isFinite, scaleY > 0 else { return image }
        return
            corrected
            .transformed(
                by: CGAffineTransform(
                    a: scaleX, b: 0, c: 0, d: scaleY,
                    tx: extent.minX - correctedExtent.minX * scaleX,
                    ty: extent.minY - correctedExtent.minY * scaleY
                )
            )
            .cropped(to: extent)
    }

    static func geometryExtent(of size: CGSize, for crop: CropAdjustments) -> CGSize {
        guard crop.straightenAngle != 0 else { return size }
        return CropOverlayInteraction.rotatedImageExtent(
            of: size, angle: crop.straightenAngle
        )
    }

    /// Conservatively maps a post-geometry presentation rectangle back into native source space.
    ///
    /// `sourceROI` is consumed before `applyingGeometry`, so passing the presentation rectangle
    /// directly would clip the wrong pixels as soon as a committed crop contains a flip,
    /// straighten, or perspective correction. The inverse is deliberately an enclosure rather
    /// than a tight polygon: Core Image can evaluate the geometry graph over this rectangle while
    /// the final output is cropped back to the post-geometry presentation rectangle.
    static func sourceROI(
        forPresentationROI presentationROI: CGRect,
        nativeExtent: CGSize,
        crop: CropAdjustments
    ) -> CGRect {
        guard nativeExtent.width > 0, nativeExtent.height > 0,
            nativeExtent.width.isFinite, nativeExtent.height.isFinite,
            presentationROI.width > 0, presentationROI.height > 0,
            presentationROI.minX.isFinite, presentationROI.minY.isFinite,
            presentationROI.width.isFinite, presentationROI.height.isFinite
        else { return CGRect(origin: .zero, size: nativeExtent) }

        let geometry = CGRect(origin: .zero, size: geometryExtent(of: nativeExtent, for: crop))
        let clamped = presentationROI.intersection(geometry)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            return CGRect(origin: .zero, size: nativeExtent)
        }

        let corners = [
            CGPoint(x: clamped.minX, y: clamped.minY),
            CGPoint(x: clamped.maxX, y: clamped.minY),
            CGPoint(x: clamped.maxX, y: clamped.maxY),
            CGPoint(x: clamped.minX, y: clamped.maxY),
        ]
        let inverseAngles: [CGFloat] =
            crop.straightenAngle == 0
            ? [0]
            // Both angle directions are kept as a conservative enclosure; it is cheap at a
            // zoomed viewport and guarantees that the optimization cannot discard a corner.
            : [
                -CGFloat(crop.straightenAngle * .pi / 180),
                CGFloat(crop.straightenAngle * .pi / 180),
            ]
        let center = CGPoint(x: nativeExtent.width / 2, y: nativeExtent.height / 2)
        var mapped: [CGPoint] = []
        mapped.reserveCapacity(corners.count * inverseAngles.count)
        for angle in inverseAngles {
            for corner in corners {
                let beforeStraighten = inversePerspectivePoint(
                    corner, extent: geometry, crop: crop
                )
                mapped.append(
                    beforeStraighten.applying(
                        CGAffineTransform(translationX: center.x, y: center.y)
                            .rotated(by: angle)
                            .translatedBy(x: -center.x, y: -center.y)
                    )
                )
            }
        }

        if crop.flipHorizontal || crop.flipVertical {
            mapped = mapped.map { point in
                CGPoint(
                    x: crop.flipHorizontal ? nativeExtent.width - point.x : point.x,
                    y: crop.flipVertical ? nativeExtent.height - point.y : point.y
                )
            }
        }
        guard
            let bounds = mapped.reduce(
                nil,
                { partial, point in
                    let pointRect = CGRect(origin: point, size: .zero)
                    return partial.map { $0.union(pointRect) } ?? pointRect
                })
        else {
            return CGRect(origin: .zero, size: nativeExtent)
        }

        // Include a small source-space edge margin for interpolation at the geometry boundary.
        // Spatial effects receive their larger, independent support margin in expandedSourceROI.
        let margin = max(2, min(nativeExtent.width, nativeExtent.height) * 0.001)
        return bounds.insetBy(dx: -margin, dy: -margin)
            .intersection(CGRect(origin: .zero, size: nativeExtent))
    }

    private static func inversePerspectivePoint(
        _ point: CGPoint, extent: CGRect, crop: CropAdjustments
    ) -> CGPoint {
        guard crop.verticalPerspective != 0 || crop.horizontalPerspective != 0,
            extent.width > 0, extent.height > 0
        else { return point }

        let vertical = CGFloat(crop.verticalPerspective) * 0.45 * extent.width
        let horizontal = CGFloat(crop.horizontalPerspective) * 0.45 * extent.height
        func bounded(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(point.x, extent.minX), extent.maxX),
                y: min(max(point.y, extent.minY), extent.maxY)
            )
        }
        let topLeft = bounded(CGPoint(x: extent.minX + vertical, y: extent.maxY - horizontal))
        let topRight = bounded(CGPoint(x: extent.maxX - vertical, y: extent.maxY + horizontal))
        let bottomRight = bounded(CGPoint(x: extent.maxX + vertical, y: extent.minY - horizontal))
        let bottomLeft = bounded(CGPoint(x: extent.minX - vertical, y: extent.minY + horizontal))
        let u = min(max((point.x - extent.minX) / extent.width, 0), 1)
        let v = min(max((point.y - extent.minY) / extent.height, 0), 1)
        // Homography from the corrected rectangle to the source quadrilateral. Mapping the
        // viewport's four corners through the actual projective transform keeps the enclosure
        // valid for perspective correction; a bilinear interpolation would be close but can miss
        // an edge of the projective quad.
        let dx1 = bottomRight.x - topRight.x + topLeft.x - bottomLeft.x
        let dy1 = bottomRight.y - topRight.y + topLeft.y - bottomLeft.y
        let dx2 = topRight.x - bottomRight.x
        let dy2 = topRight.y - bottomRight.y
        let dx3 = topLeft.x - bottomRight.x
        let dy3 = topLeft.y - bottomRight.y
        let determinant = dx2 * dy3 - dx3 * dy2
        guard abs(determinant) > 0.0000001 else {
            let bottom = CGPoint(
                x: bottomLeft.x + (bottomRight.x - bottomLeft.x) * u,
                y: bottomLeft.y + (bottomRight.y - bottomLeft.y) * u
            )
            let top = CGPoint(
                x: topLeft.x + (topRight.x - topLeft.x) * u,
                y: topLeft.y + (topRight.y - topLeft.y) * u
            )
            return CGPoint(
                x: bottom.x + (top.x - bottom.x) * v,
                y: bottom.y + (top.y - bottom.y) * v
            )
        }
        let g = (dx1 * dy3 - dx3 * dy1) / determinant
        let h = (dx2 * dy1 - dx1 * dy2) / determinant
        let a = CGPoint(
            x: bottomRight.x - bottomLeft.x + g * bottomRight.x,
            y: bottomRight.y - bottomLeft.y + g * bottomRight.y
        )
        let b = CGPoint(
            x: topLeft.x - bottomLeft.x + h * topLeft.x,
            y: topLeft.y - bottomLeft.y + h * topLeft.y
        )
        let denominator = g * u + h * v + 1
        guard abs(denominator) > 0.0000001 else { return bottomLeft }
        return CGPoint(
            x: (a.x * u + b.x * v + bottomLeft.x) / denominator,
            y: (a.y * u + b.y * v + bottomLeft.y) / denominator
        )
    }

    /// Map a native-source ROI into a decoded image's coordinates without rasterizing it. The
    /// decoded image remains the cacheable planner-sized source; only the stages after this seam
    /// see the smaller extent.
    static func cropSourceROI(_ roi: CGRect, nativeExtent: CGSize, in image: CIImage) -> CIImage {
        guard nativeExtent.width.isFinite, nativeExtent.height.isFinite,
            nativeExtent.width > 0, nativeExtent.height > 0,
            image.extent.width.isFinite, image.extent.height.isFinite,
            image.extent.width > 0, image.extent.height > 0,
            roi.width.isFinite, roi.height.isFinite, roi.width > 0, roi.height > 0
        else { return image }

        let clamped = roi.intersection(CGRect(origin: .zero, size: nativeExtent))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return image }
        let extent = image.extent
        let mapped = scaledSourceRect(clamped, nativeExtent: nativeExtent, imageExtent: extent)
        return image.cropped(to: mapped)
    }

    static func scaledSourceRect(
        _ sourceRect: CGRect, nativeExtent: CGSize, imageExtent: CGRect
    ) -> CGRect {
        CGRect(
            x: imageExtent.minX + sourceRect.minX / nativeExtent.width * imageExtent.width,
            y: imageExtent.minY + sourceRect.minY / nativeExtent.height * imageExtent.height,
            width: sourceRect.width / nativeExtent.width * imageExtent.width,
            height: sourceRect.height / nativeExtent.height * imageExtent.height
        )
    }

    /// Source support, as a fraction of the shortest side, that a spatial stage needs around the
    /// visible ROI so edge pixels match the uncropped graph. The largest spatial radius is 2.8% of
    /// the full frame's shortest side and its Gaussian footprint reaches about three radii.
    static let spatialSupportFraction: CGFloat = 0.084

    /// Edge support, as a fraction of the shortest side, that a geometry ROI keeps when no spatial
    /// stage is active. It covers only the resampling at the geometry boundary.
    static let geometryEdgeSupportFraction: CGFloat = 0.001

    /// The post-geometry rectangle the geometry-ROI path evaluates, normalized to the post-geometry
    /// full frame. The presentation rectangle is padded by one source-pixel distance on every side,
    /// clipped to that frame.
    ///
    /// The distance is the support fraction times the shortest side of the post-geometry frame, the
    /// same reference the spatial radii use (`applySpatialEffects`). It is divided by each axis to
    /// get normalized margins, so every side is padded by the same number of source pixels. The long
    /// axis of a landscape or panorama frame gets no more padding than the short axis.
    static func geometryProcessingROI(
        presentationROI: CGRect,
        nativeExtent: CGSize,
        crop: CropAdjustments,
        needsSpatialSupport: Bool
    ) -> CGRect {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let frame = geometryExtent(of: nativeExtent, for: crop)
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0 else {
            return unit
        }
        let fraction = needsSpatialSupport ? spatialSupportFraction : geometryEdgeSupportFraction
        let distance = min(frame.width, frame.height) * fraction
        let padded = presentationROI
            .insetBy(dx: -distance / frame.width, dy: -distance / frame.height)
            .intersection(unit)
        return padded.isNull ? unit : padded
    }

    static func expandedSourceROI(
        _ roi: CGRect, nativeExtent: CGSize, needsSpatialSupport: Bool
    ) -> CGRect {
        guard needsSpatialSupport, nativeExtent.width > 0, nativeExtent.height > 0 else {
            return roi
        }
        // The final visible crop is restored after all shared Look/slider stages.
        let margin = min(nativeExtent.width, nativeExtent.height) * spatialSupportFraction
        return roi.insetBy(dx: -margin, dy: -margin)
            .intersection(CGRect(origin: .zero, size: nativeExtent))
    }

    /// The full source frame at a decoded scale. It is used as the reference for spatial radii;
    /// recomputing those fractions from a small ROI would make a zoomed preview visibly diverge
    /// from the same pixels in a full-resolution export.
    static func scaledSourceExtent(nativeExtent: CGSize, imageExtent: CGRect, scale: CGFloat)
        -> CGRect
    {
        guard scale.isFinite, scale > 0, nativeExtent.width > 0, nativeExtent.height > 0 else {
            return imageExtent
        }
        return CGRect(
            origin: imageExtent.origin,
            size: CGSize(
                width: nativeExtent.width * scale,
                height: nativeExtent.height * scale))
    }

    // MARK: - Source

    /// Decode the source at the requested scale.
    ///
    /// **Downscaling happens here, before anything else touches the pixels.** For RAW that means
    /// `CIRAWFilter.scaleFactor`, set before `outputImage`, so the decoder itself demosaics small; for
    /// a standard image it is an ImageIO thumbnail decode. Either way the adjustment and LUT stages
    /// then operate on a preview-sized image rather than a 60-megapixel one.
    ///
    /// That is the whole reason every `AdjustmentNode` must use normalized units (§5): the graph a
    /// preview runs is the graph an export runs, at a different number of pixels.
    ///
    /// The scale is computed from the **decoder's** idea of the source size — `CIRAWFilter.nativeSize`
    /// or the decoded extent — not from `ImageSource.nativeExtent`. Both should agree, but only one of
    /// them is authoritative, and a caller that measured wrong should not be able to produce a
    /// mis-scaled render.
    static func developedSource(
        _ source: ImageSource,
        rawDevelop: RAWDevelopSettings,
        scale: RenderScale,
        rotation: ImageRotation = .zero
    ) -> CIImage? {
        switch source.kind {
        case .raw:
            guard let filter = rawFilter(for: source.backing) else { return nil }
            rawDevelop.apply(to: filter)

            // `nativeSize` is sensor-native; `outputImage` is already display-oriented via
            // `CIRAWFilter.orientation`. Display geometry still swaps axes for tags 5–8 so
            // the preview scale matches the filmstrip. Do not re-bake the tag onto pixels —
            // that turns a portrait RAW back into landscape.
            let orientation = rawOrientation(for: source.backing)
            let orientedSize = ImageDecoder.orientedDimensions(filter.nativeSize, for: orientation)
            let factor = scale.factor(for: rotation.orientedExtent(orientedSize))
            if factor < 1 {
                filter.scaleFactor = Float(factor)
            }
            return ImageDecoder.developedImage(from: filter, orientation: orientation)

        case .standard:
            // ImageIO can ask the codec for a reduced-resolution decode, which avoids allocating
            // the native pixel buffer just to throw it away in the Lanczos filter below. Keep the
            // old CIImage path as a compatibility fallback for formats/codecs that cannot produce
            // a thumbnail (and for malformed inputs, where it remains the normal nil failure).
            if !scale.isFull,
                let preview = previewStandardImage(
                    for: source.backing,
                    nativeExtent: rotation.orientedExtent(source.nativeExtent), scale: scale
                )
            {
                return preview
            }

            guard let image = standardImage(for: source.backing) else { return nil }
            let factor = scale.factor(for: rotation.orientedExtent(image.extent.size))
            guard factor < 1 else { return image }
            return lanczosScaled(image, by: factor)
        }
    }

    /// The display orientation recorded for a RAW source, read via ImageIO without
    /// developing pixels. Internal for the engine session, which needs the same answer
    /// without touching `outputImage`, and for tests. Falls back to `.up`.
    static func rawOrientation(for backing: ImageSource.Backing) -> CGImagePropertyOrientation {
        switch backing {
        case .url(let url):
            return ImageDecoder.exifOrientation(at: url)
        case .data(let data):
            return ImageDecoder.exifOrientation(of: data)
        }
    }
    /// Internal rather than private since Step 10a: `RenderEngine.rawCapabilities` builds a filter
    /// purely to read its `is*Supported` flags, and duplicating the two-case construction would be
    /// two places for the `identifierHint` decision to drift.
    static func rawFilter(for backing: ImageSource.Backing) -> CIRAWFilter? {
        switch backing {
        case .url(let url):
            return CIRAWFilter(imageURL: url)
        case .data(let data):
            // No filename to hint with — the decoder identifies the format from the bytes, which is
            // the same thing `ImageSource.kind(forData:)` already did to classify it as RAW.
            return CIRAWFilter(imageData: data, identifierHint: nil)
        }
    }

    private static func standardImage(for backing: ImageSource.Backing) -> CIImage? {
        // `orientedLoadOptions` is shared with `ImageDecoder` on purpose: a portrait JPEG has to
        // come out of this pipeline the same way up as it comes out of the eager decode the view
        // model does at open, and `CIImage` ignores the EXIF tag unless asked.
        switch backing {
        case .url(let url):
            return CIImage(contentsOf: url, options: ImageDecoder.orientedLoadOptions)
        case .data(let data):
            return CIImage(data: data, options: ImageDecoder.orientedLoadOptions)
        }
    }

    /// Decode a standard image directly at the preview's planned long edge.
    ///
    /// `CGImageSourceCreateThumbnailAtIndex` performs the reduction inside ImageIO/the image
    /// codec, before a full-resolution `CGImage` or `CIImage` exists. The transform flag is the
    /// ImageIO equivalent of `ImageDecoder.orientedLoadOptions`: both paths bake EXIF orientation
    /// into the image's geometry. The resulting `CGImage` retains the decoder-provided color space
    /// when it is wrapped in Core Image.
    ///
    /// A nil result is deliberately not an error here. The caller falls back to the established
    /// `CIImage` loader so a codec that does not support thumbnail creation still renders normally.
    private static func previewStandardImage(
        for backing: ImageSource.Backing,
        nativeExtent: CGSize,
        scale: RenderScale
    ) -> CIImage? {
        guard let sourceSize = validSourceSize(nativeExtent),
            let targetSize = scale.targetSize,
            targetSize.width > 0, targetSize.height > 0,
            targetSize.width.isFinite, targetSize.height.isFinite
        else {
            return nil
        }

        let factor = scale.factor(for: sourceSize)
        // The normal loader is already the best path when no reduction is needed. This also
        // guarantees that a tiny source is never sent to ImageIO with an upscaling request.
        guard factor < 1 else { return nil }

        let requestedLongEdge = max(sourceSize.width, sourceSize.height) * factor
        guard requestedLongEdge.isFinite,
            requestedLongEdge >= 1,
            requestedLongEdge <= CGFloat(Int.max)
        else {
            return nil
        }
        let maxPixelSize = max(1, Int(ceil(requestedLongEdge)))

        guard let imageSource = imageSource(for: backing),
            CGImageSourceGetCount(imageSource) > 0
        else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard
            let cgImage = CGImageSourceCreateThumbnailAtIndex(
                imageSource, 0, options as CFDictionary
            )
        else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    private static func imageSource(for backing: ImageSource.Backing) -> CGImageSource? {
        switch backing {
        case .url(let url):
            return CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data):
            return CGImageSourceCreateWithData(data as CFData, nil)
        }
    }

    private static func validSourceSize(_ size: CGSize) -> CGSize? {
        guard size.width >= 1, size.height >= 1,
            size.width.isFinite, size.height.isFinite
        else {
            return nil
        }
        return size
    }

    private static func lanczosScaled(_ image: CIImage, by factor: CGFloat) -> CIImage {
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = image
        lanczos.scale = Float(factor)
        lanczos.aspectRatio = 1
        return lanczos.outputImage ?? image
    }

    /// Give an export its planned integral dimensions after the graph has been rendered at the
    /// single unrounded long-edge factor. This is deliberately a final geometric correction: the
    /// source stage remains isotropic and the plan's independently rounded dimensions are applied
    /// exactly once at the output boundary.
    static func resized(_ image: CIImage, to targetSize: CGSize) -> CIImage {
        guard targetSize.width >= 1, targetSize.height >= 1,
            targetSize.width.isFinite, targetSize.height.isFinite,
            image.extent.width > 0, image.extent.height > 0,
            image.extent.width.isFinite, image.extent.height.isFinite
        else {
            return image
        }

        let extent = image.extent
        let translated = image.transformed(
            by: CGAffineTransform(
                translationX: -extent.minX, y: -extent.minY
            ))
        let scaled = translated.transformed(
            by: CGAffineTransform(
                scaleX: targetSize.width / extent.width,
                y: targetSize.height / extent.height
            ))
        return scaled.cropped(to: CGRect(origin: .zero, size: targetSize))
    }

    // MARK: - Adjustments

    /// Apply the photographer-facing Light model first among the core corrections, before Color, the
    /// ordered adjustment nodes, and the Look.
    ///
    /// Exposure remains a native EV operation. The other Light controls share one five-point tone
    /// curve so their weights are tonal rather than spatial: contrast changes separation around the
    /// middle, highlights have most of their throw in the upper quarter, and shadows have the
    /// inverse shape. `CIToneCurve` is a Core Image node, so this stays in the same GPU-backed graph
    /// as the rest of the pipeline and does not require a CPU per-pixel pass.
    ///
    /// The editable master RGB curve is sampled into a small 1D texture and evaluated by one Core
    /// Image kernel. All three channels use the same transfer function; channel-specific curves can
    /// be added to the model without changing this stage's shape. The engine owns the reusable
    /// kernel/texture resource, while this overload remains stateless for callers and tests.
    ///
    /// Whites and Blacks are separate endpoint stages after the shared tonal curve. Keeping them
    /// separate gives each control an independent high- or low-end rolloff rather than making them
    /// aliases for Contrast.
    static func applyLight(
        _ light: LightAdjustments,
        to image: CIImage,
        cache: ToneCurveFilterCache? = nil
    ) -> CIImage {
        var result = image

        if light.exposure != 0 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = result
            filter.ev = Float(light.exposure)
            result = filter.outputImage ?? result
        }

        if light.contrast != 0 || light.highlights != 0 || light.shadows != 0 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = result

            let contrast = CGFloat(light.contrast / 100)
            let highlights = CGFloat(light.highlights / 100)
            let shadows = CGFloat(light.shadows / 100)

            // Fixed endpoints keep a moderate contrast move from clipping usable blacks and whites.
            // The slider deltas are deliberately bounded well inside the endpoint interval, and the
            // interior weights taper toward the opposite tonal region.
            //
            // Opposing controls (e.g. negative Contrast with positive Shadows and negative Highlights)
            // can otherwise push an interior point below its lower neighbor, which makes CIToneCurve's
            // spline invert tones locally instead of just changing separation. Clamp each interior point
            // to be no lower than the previous one so the curve stays monotonic for every slider
            // combination.
            var output1 = clampedToneValue(0.25 - 0.12 * contrast + 0.15 * shadows)
            var output2 = clampedToneValue(0.5 + 0.025 * (highlights + shadows))
            var output3 = clampedToneValue(0.75 + 0.12 * contrast + 0.15 * highlights)
            output1 = max(output1, 0)
            output2 = max(output2, output1)
            output3 = max(output3, output2)

            curve.point0 = toneCurvePoint(input: 0, output: 0)
            curve.point1 = toneCurvePoint(input: 0.25, output: output1)
            curve.point2 = toneCurvePoint(input: 0.5, output: output2)
            curve.point3 = toneCurvePoint(input: 0.75, output: output3)
            curve.point4 = toneCurvePoint(input: 1, output: 1)

            result = curve.outputImage ?? result
        }

        if !light.toneCurve.isIdentity || !light.redToneCurve.isIdentity
            || !light.greenToneCurve.isIdentity || !light.blueToneCurve.isIdentity
            || !light.parametricCurve.isIdentity
        {
            result = applyToneCurve(light, to: result, cache: cache)
        }

        // Endpoint controls intentionally run in a stable order after the shared tonal curve:
        // high-end Whites first, low-end Blacks second. Each is a distinct GPU stage, so changing
        // one endpoint does not silently change the other control's curve.
        if light.whites != 0 {
            result = applyWhitePoint(light.whites, to: result)
        }
        if light.blacks != 0 {
            result = applyBlackPoint(light.blacks, to: result)
        }
        return result
    }

    // MARK: - Color

    /// Apply global colour controls after Light and before the ordered nodes and the Look.
    ///
    /// Core Image owns the per-pixel work for both controls. Vibrance runs first so it can protect
    /// already-colourful pixels before the final global saturation multiplier is applied. At the
    /// photographer-facing endpoints, saturation -100 maps to `inputSaturation = 0` (near
    /// monochrome after the filter's luminance weighting), 0 maps to the exact filter identity, and
    /// +100 maps to 2×. Vibrance -100...+100 maps linearly to `inputAmount` -1...+1.
    ///
    /// Core Image preserves input alpha and colour-space metadata; output encoding is still
    /// performed by the caller with the request's `WorkingSpace`, so preview and export use the
    /// same gamut boundary. Values are finite and clamped by `ColorAdjustments` before reaching
    /// this stage. The fixed order is global vibrance, global saturation, HSL mixer, and three-way
    /// grading; the Look and the spatial finishing stages follow in `buildGradedImage`.
    static func applyColor(_ color: ColorAdjustments, to image: CIImage) -> CIImage {
        guard !color.isIdentity else { return image }
        var result = image

        if color.vibrance != 0 {
            let filter = CIFilter.vibrance()
            filter.inputImage = result
            filter.amount = Float(color.normalizedVibrance)
            result = filter.outputImage ?? result
        }

        if color.saturation != 0 {
            let filter = CIFilter.colorControls()
            filter.inputImage = result
            filter.brightness = 0
            filter.contrast = 1
            filter.saturation = Float(color.normalizedSaturation)
            result = filter.outputImage ?? result
        }

        if !color.mixer.isIdentity {
            result = applyColorMixer(color.mixer, to: result)
        }

        if !color.grading.isIdentity {
            result = applyColorGrading(color.grading, to: result)
        }

        return result
    }

    // MARK: - HSL mixer

    // MARK: - Effects

    /// Apply the global photographic Effects controls as one lazy Core Image graph.
    ///
    /// Texture and Clarity use different spatial scales: Texture is a small-radius luminance
    /// detail operation, while Clarity uses a broader local operation and a smooth midtone mask.
    /// Dehaze is intentionally not another sharpen slider: it combines a broader local operation
    /// with contrast, saturation, and a restrained S-curve so positive values reduce the veiled
    /// appearance of low-contrast colour, while negative values produce the inverse haze-like look.
    ///
    /// All radii are fractions of the current image's shortest side. Since source downscaling is
    /// performed before this stage, preview and export use the same photographic radius relative to
    /// the image rather than accidentally using the same number of pixels.
    static func applyEffects(_ effects: EffectsAdjustments, to image: CIImage) -> CIImage {
        let spatial = applySpatialEffects(effects, to: image)
        let vignetted = applyVignette(effects.vignette, to: spatial)
        return applyGrain(effects.grain, to: vignetted, seed: 0)
    }

    /// A source-scoped seed for the noise field. It intentionally excludes the document and render
    /// quality: moving any edit slider, including Grain itself, must not make the existing pattern
    /// jump, and normalized coordinates let preview and export use the same field at different
    /// pixel dimensions. The source fingerprint still changes when a file is replaced in place.
    static func grainSeed(for source: ImageSource) -> UInt32 {
        let digest = RenderCacheHash.digest(
            Data("Kromora.grain.v1:\(source.cacheFingerprint)".utf8))
        return UInt32(String(digest.prefix(8)), radix: 16) ?? 0
    }

    /// Apply photographic grain with a deterministic, GPU-generated multi-octave value-noise
    /// field. The field is correlated rather than independently random per pixel, and its blended
    /// octaves give Roughness a measurable effect beyond uniform digital noise.
    ///
    /// Size is expressed as grain cells per shortest output side, not source pixels. This keeps a
    /// preview representative of export: a full-resolution export contains proportionally more
    /// pixels per grain clump, while the viewed image has the same relative grain scale.
    static func applyGrain(
        _ grain: GrainAdjustments,
        to image: CIImage,
        seed: UInt32 = 0,
        frameExtent: CGRect? = nil
    ) -> CIImage {
        guard !grain.isIdentity,
            let kernel = grainKernel,
            image.extent.width.isFinite,
            image.extent.height.isFinite,
            image.extent.width > 0,
            image.extent.height > 0
        else { return image }

        let extent = image.extent
        let frame = frameExtent ?? extent
        let shortestSide = min(abs(frame.width), abs(frame.height))
        guard shortestSide.isFinite, shortestSide > 0 else { return image }

        let controls = CIVector(
            x: 48 + (1 - grain.size / 100) * 144,
            y: grain.roughness / 100,
            z: grain.amount / 100,
            w: 0
        )
        let geometry = CIVector(x: frame.midX, y: frame.midY, z: shortestSide, w: 0)
        // UInt16 values are exactly representable by Float. Passing the halves independently keeps
        // the low 16 bits from being rounded away when the original UInt32 is near 2^32.
        let seedHigh = Float(seed >> 16)
        let seedLow = Float(seed & 0xffff)
        return kernel.apply(
            extent: extent,
            arguments: [image, geometry, controls, seedHigh, seedLow]
        )?.cropped(to: extent) ?? image
    }

    /// Apply Texture, Clarity, and Dehaze to the current image. In the global graph these follow
    /// the Look, Light, and Color stages and precede Detail and ordered adjustments.
    static func applySpatialEffects(_ effects: EffectsAdjustments, to image: CIImage) -> CIImage {
        applySpatialEffects(effects, to: image, spatialReferenceExtent: nil)
    }

    /// Apply spatial effects to an ROI while retaining the full decoded frame as their scale
    /// reference. Recomputing these fractions from a small ROI would make a zoomed preview
    /// visibly diverge from the same pixels in a full-resolution export.
    static func applySpatialEffects(
        _ effects: EffectsAdjustments,
        to image: CIImage,
        spatialReferenceExtent: CGRect?
    ) -> CIImage {
        let clarity = sanitizedClarity(effects.clarity)
        let dehaze = sanitizedDehaze(effects.dehaze)
        guard effects.texture != 0 || clarity != 0 || dehaze != 0 else { return image }
        var result = image
        let reference = spatialReferenceExtent ?? image.extent

        if effects.texture != 0 {
            result = applyTexture(effects.texture, to: result, referenceExtent: reference)
        }
        if clarity != 0 {
            result = applyClarity(clarity, to: result, referenceExtent: reference)
        }
        if dehaze != 0 {
            result = applyDehaze(dehaze, to: result, referenceExtent: reference)
        }
        return result
    }

    /// Smallest sharpening radius, in output pixels, that Core Image resolves usefully.
    private static let minimumSharpeningRadius: CGFloat = 0.5

    /// Detail controls share this stage across preview, comparison, and export. Masking derives an
    /// edge-protection matte from the source luminance; high settings suppress sharpening in flat
    /// regions while retaining fine detail at strong edges.
    ///
    /// **Resolution independence (KRMA-1202).** `renderScale` is the factor by which the image was
    /// downsampled from native source pixels (1 at export and 1:1). The sharpening radius is a
    /// native-pixel length, so the radius applied is `sharpeningRadius * renderScale`; a preview
    /// then sharpens the same fraction of the photograph as the export. A scaled radius under
    /// `minimumSharpeningRadius` output pixels cannot be resolved, so the radius holds at that floor
    /// and the amount is attenuated in proportion (`radius / floor`): a documented fit-preview
    /// approximation that never over-sharpens. `CINoiseReduction` thresholds per-pixel noise, which
    /// downsampling averages down by roughly the linear scale, so its threshold scales by
    /// `renderScale` too. Native-scale rendering is unchanged.
    static func applyDetailControls(
        _ detail: DetailAdjustments, to image: CIImage, referenceExtent: CGRect,
        renderScale: CGFloat = 1
    ) -> CIImage {
        guard !detail.isIdentity else { return image }
        let scale = renderScale.isFinite && renderScale > 0 ? min(renderScale, 1) : 1
        let extent = image.extent
        var result = image
        // Keep these controls independent. CINoiseReduction's noiseLevel is the actual threshold;
        // scaling the same filter by max(luminance, colour) made the sliders aliases, and the old
        // 0.1 ceiling plus a second blend attenuation left moderate settings barely visible.
        // Apple's filter example uses 0.2, so map the full control range to that threshold and use
        // each control's Contrast setting only to retain more of the unfiltered source.
        if detail.luminanceNoise > 0 {
            let amount = CGFloat(detail.luminanceNoise / 100)
            let denoised = clampedFilter(
                result,
                "CINoiseReduction",
                parameters: [
                    "inputNoiseLevel": amount * 0.2 * scale,
                    "inputSharpness": CGFloat(detail.luminanceDetail / 100),
                ]
            ).cropped(to: extent)
            result = blend(
                effect: denoised, over: result,
                amount: amount * (1 - CGFloat(detail.luminanceContrast / 100) * 0.65),
                mask: nil, extent: extent
            )
        }
        if detail.colorNoise > 0 {
            let amount = CGFloat(detail.colorNoise / 100)
            let denoised = clampedFilter(
                result,
                "CINoiseReduction",
                parameters: [
                    "inputNoiseLevel": amount * 0.2 * scale,
                    "inputSharpness": CGFloat(detail.colorDetail / 100),
                ]
            ).cropped(to: extent)
            result = blend(
                effect: denoised, over: result,
                amount: amount * (1 - CGFloat(detail.colorContrast / 100) * 0.65),
                mask: nil, extent: extent
            )
        }
        if detail.sharpeningAmount > 0 {
            let scaledRadius = CGFloat(detail.sharpeningRadius) * scale
            let radius = max(minimumSharpeningRadius, scaledRadius)
            let radiusAttenuation = min(1, scaledRadius / minimumSharpeningRadius)
            let amount =
                CGFloat(detail.sharpeningAmount / 100 * (0.5 + detail.sharpeningDetail / 100))
                * radiusAttenuation
            let sharpened = clampedFilter(
                result,
                "CIUnsharpMask",
                parameters: [
                    "inputRadius": radius,
                    "inputIntensity": amount,
                ])
            if detail.sharpeningMasking > 0,
                let edges = CIFilter(
                    name: "CIEdges",
                    parameters: [
                        kCIInputImageKey: image, "inputIntensity": 1.0,
                    ])?.outputImage?.cropped(to: extent)
            {
                let threshold = CGFloat(detail.sharpeningMasking / 100)
                let mask = edges.applyingFilter(
                    "CIColorMatrix",
                    parameters: [
                        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputBiasVector": CIVector(
                            x: -threshold, y: -threshold, z: -threshold, w: 1),
                    ]
                ).applyingFilter(
                    "CIColorClamp",
                    parameters: [
                        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
                    ]
                ).cropped(to: extent)
                result = blend(
                    effect: sharpened, over: result, amount: 1, mask: mask, extent: extent)
            } else {
                result = sharpened
            }
        }
        return result
    }

    static func applyOutputSharpening(_ settings: OutputSharpening, to image: CIImage) -> CIImage {
        guard settings.isEnabled else { return image }
        let mediumFactor: Double =
            settings.medium == .glossy ? 0.8 : settings.medium == .matte ? 1.2 : 1
        let radiusFactor: Double = settings.medium == .screen ? 0.65 : 1
        return clampedFilter(
            image,
            "CIUnsharpMask",
            parameters: [
                "inputRadius": max(
                    0.3, min(image.extent.width, image.extent.height) * 0.001 * radiusFactor),
                "inputIntensity": settings.strength.amount * mediumFactor,
            ])
    }

    /// Apply a vignette over the current (post-crop) image extent. The mask uses normalized
    /// coordinates in both axes, so a 4:3 image gets an ellipse that reaches its left/right and
    /// top/bottom edges at the same normalized distance rather than a circle stretched by pixels.
    /// Every operation is clipped back to that extent; vignette never changes output dimensions.
    static func applyVignette(
        _ vignette: VignetteAdjustments, to image: CIImage, frameExtent: CGRect? = nil
    ) -> CIImage {
        guard !vignette.isIdentity,
            let kernel = vignetteKernel,
            image.extent.width.isFinite,
            image.extent.height.isFinite,
            image.extent.width > 0,
            image.extent.height > 0
        else { return image }

        let extent = image.extent
        let frame = frameExtent ?? extent
        let geometry = CIVector(
            x: frame.midX,
            y: frame.midY,
            z: frame.width / 2,
            w: frame.height / 2
        )
        let shape = CIVector(
            x: vignette.midpoint / 100,
            y: vignette.roundness / 100,
            z: vignette.feather / 100,
            w: vignette.amount / 100
        )
        let highlight = CIVector(x: vignette.highlights / 100, y: 0, z: 0, w: 0)
        return kernel.apply(
            extent: extent,
            arguments: [image, geometry, shape, highlight]
        )?.cropped(to: extent) ?? image
    }

    /// Texture is a small-radius luminance detail operation. Negative Texture uses the same
    /// narrow neighbourhood as a softening operation, so its inverse does not become a global blur.
    private static func applyTexture(
        _ value: Double, to image: CIImage, referenceExtent: CGRect
    ) -> CIImage {
        let amount = CGFloat(abs(value) / EffectsAdjustments.textureRange.upperBound)
        let radius = normalizedRadius(0.004, for: referenceExtent)
        let effect: CIImage
        if value > 0 {
            effect = clampedFilter(
                image,
                "CISharpenLuminance",
                parameters: [
                    "inputSharpness": 0.85 * amount,
                    "inputRadius": radius,
                ])
        } else {
            effect = croppedBlur(image, radius: radius * 0.7)
        }
        return blend(effect: effect, over: image, amount: amount, mask: nil, extent: image.extent)
    }

    /// Clarity is broader local contrast, restricted by a smooth midtone weighting. The mask keeps
    /// skies and deep shadows from receiving the same edge emphasis as photographic midtones. The
    /// stage is deliberately bounded before blending: Core Image's spatial filters are lazy and
    /// may advertise an implementation-defined extent, but Clarity is an in-frame adjustment and
    /// must never hand a transformed or unbounded image to the next stage.
    private static func applyClarity(
        _ value: Double, to image: CIImage, referenceExtent: CGRect
    ) -> CIImage {
        let value = sanitizedClarity(value)
        guard value != 0,
            image.extent.width.isFinite,
            image.extent.height.isFinite,
            image.extent.width > 0,
            image.extent.height > 0
        else { return image }

        let inputExtent = image.extent
        let amount = CGFloat(abs(value) / EffectsAdjustments.clarityRange.upperBound)
        let radius = normalizedRadius(0.028, for: referenceExtent)
        let candidate =
            value > 0
            ? clampedFilter(
                image,
                "CISharpenLuminance",
                parameters: [
                    "inputRadius": radius,
                    "inputSharpness": 0.95 * amount,
                ])
            : croppedBlur(image, radius: radius * 0.7)
        let effect = boundedOutput(candidate, to: inputExtent, fallback: image)
        let mask = boundedOutput(
            midtoneMask(for: image, amount: amount),
            to: inputExtent,
            fallback: image)
        return blend(effect: effect, over: image, amount: 1, mask: mask, extent: inputExtent)
    }

    /// Dehaze combines broad local contrast with global tone and colour separation. The global
    /// terms are intentionally restrained: at moderate settings the operation remains reversible
    /// and avoids making clipped highlights or artificial halos the primary visual effect.
    private static func applyDehaze(
        _ value: Double, to image: CIImage, referenceExtent: CGRect
    ) -> CIImage {
        let value = sanitizedDehaze(value)
        guard value != 0,
            image.extent.width.isFinite,
            image.extent.height.isFinite,
            image.extent.width > 0,
            image.extent.height > 0
        else { return image }

        let inputExtent = image.extent
        let amount = CGFloat(abs(value) / EffectsAdjustments.dehazeRange.upperBound)
        let radius = normalizedRadius(0.026, for: referenceExtent)
        let local: CIImage
        if value > 0 {
            local = clampedFilter(
                image,
                "CIUnsharpMask",
                parameters: [
                    "inputRadius": radius,
                    "inputIntensity": 0.65 * amount,
                ])
        } else {
            local = croppedBlur(image, radius: radius * 0.8)
        }

        var result = blend(
            effect: local, over: image, amount: amount, mask: nil, extent: image.extent)
        let controls = CIFilter.colorControls()
        controls.inputImage = result
        controls.brightness = 0
        controls.contrast = Float(1 + (value > 0 ? 0.28 : -0.22) * amount)
        controls.saturation = Float(1 + (value > 0 ? 0.16 : -0.14) * amount)
        result = boundedOutput(controls.outputImage, to: inputExtent, fallback: result)
        return boundedOutput(
            applyDehazeTone(value, amount: amount, to: result),
            to: inputExtent, fallback: image)
    }

    /// A shallow S-curve supplies the tonal part of Dehaze without reusing the Clarity midtone
    /// mask. It is kept as a dedicated GPU tone node so the three controls remain independently
    /// observable on both frequency patterns and smooth tonal regions.
    private static func applyDehazeTone(_ value: Double, amount: CGFloat, to image: CIImage)
        -> CIImage
    {
        let curve = CIFilter.toneCurve()
        curve.inputImage = image
        let direction: CGFloat = value > 0 ? 1 : -1
        let safeAmount = min(max(amount.isFinite ? amount : 0, 0), 1)
        curve.point0 = toneCurvePoint(input: 0, output: 0)
        curve.point1 = toneCurvePoint(
            input: 0.25,
            output: clampedToneValue(0.25 - 0.035 * direction * safeAmount)
        )
        curve.point2 = toneCurvePoint(input: 0.5, output: 0.5)
        curve.point3 = toneCurvePoint(
            input: 0.75,
            output: clampedToneValue(0.75 + 0.035 * direction * safeAmount)
        )
        curve.point4 = toneCurvePoint(input: 1, output: 1)
        return curve.outputImage?.cropped(to: image.extent) ?? image
    }

    /// The model clamps normal UI edits, but the renderer is also a public value boundary used by
    /// decoded documents, tests, and future callers. Keep malformed values from becoming NaN or
    /// infinity in Core Image parameters even if a caller bypasses model construction.
    private static func sanitizedClarity(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(
            max(value, EffectsAdjustments.clarityRange.lowerBound),
            EffectsAdjustments.clarityRange.upperBound)
    }

    private static func sanitizedDehaze(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(
            max(value, EffectsAdjustments.dehazeRange.lowerBound),
            EffectsAdjustments.dehazeRange.upperBound)
    }

    /// Spatial filters may advertise an unbounded or implementation-defined extent. Clarity and
    /// Dehaze are tonal/detail operations, so their output must remain in the exact input frame
    /// before the graph is materialized for preview or passed to the full-resolution/export
    /// rasterizer.
    private static func boundedOutput(
        _ candidate: CIImage?, to extent: CGRect,
        fallback: CIImage
    ) -> CIImage {
        guard let candidate,
            candidate.extent.width.isFinite,
            candidate.extent.height.isFinite,
            candidate.extent.width > 0,
            candidate.extent.height > 0
        else { return fallback }
        return candidate.cropped(to: extent)
    }

    private static func normalizedRadius(_ fraction: CGFloat, for extent: CGRect) -> CGFloat {
        let shortestSide = min(abs(extent.width), abs(extent.height))
        guard shortestSide.isFinite, shortestSide > 0 else { return 1 }
        return max(0.5, shortestSide * fraction)
    }

    /// Core Image treats pixels outside an extent as clear, so a neighbourhood filter fed the raw
    /// image darkens and over-sharpens its border. Replicate the edge pixels, filter, and crop back.
    private static func clampedFilter(
        _ image: CIImage, _ name: String, parameters: [String: Any]
    ) -> CIImage {
        image.clampedToExtent()
            .applyingFilter(name, parameters: parameters)
            .cropped(to: image.extent)
    }

    private static func croppedBlur(_ image: CIImage, radius: CGFloat) -> CIImage {
        image.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
            .cropped(to: image.extent)
    }

    private static func blend(
        effect: CIImage,
        over image: CIImage,
        amount: CGFloat,
        mask: CIImage?,
        extent: CGRect
    ) -> CIImage {
        let baseMask = mask ?? CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
        let maskImage: CIImage
        if amount == 1 {
            maskImage = baseMask.cropped(to: extent)
        } else {
            // Scale only the mask alpha. CIBlendWithAlphaMask handles the coordinate mapping
            // between a filtered effect and the original image; the old custom kernel sampled
            // those two samplers in one coordinate space and could vertically reverse Dehaze at
            // full amount.
            maskImage = baseMask.applyingFilter(
                "CIColorMatrix",
                parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: amount)
                ]
            ).cropped(to: extent)
        }
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = effect.cropped(to: extent)
        blend.backgroundImage = image
        blend.maskImage = maskImage
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    // Internal (not private) so the Metal-kernel golden tests can cover the mask kernel
    // directly instead of only through the clarity blend that owns it.
    static func midtoneMask(for image: CIImage, amount: CGFloat) -> CIImage {
        midtoneMaskKernel?.apply(
            extent: image.extent,
            arguments: [image, CIVector(x: amount, y: 0, z: 0, w: 0)]
        ) ?? image
    }

    // Precompiled Metal kernels (Sources/KromoraKit/KromoraResources/KromoraCIKernels.ci.metal).
    private static let midtoneMaskKernel = CIKernelLibrary.colorKernel(named: "effectsMidtoneMask")

    /// Vignette is pointwise, and its mask is defined in the complete output frame. A color kernel
    /// keeps `destCoord()` in that frame when Core Image splits a large render into tiles; a
    /// sampler kernel's `samplerCoord(image)` can be reinterpreted in the sampler tile/transform
    /// coordinate space and produce rectangular seams in the completed Metal presentation path.
    private static let vignetteKernel = CIKernelLibrary.colorKernel(named: "effectsVignette")

    /// Grain is a pointwise transform whose noise field is defined in the complete output frame.
    /// Keeping the source pixel as a color-kernel input makes `destCoord()` remain in that frame
    /// when Core Image tiles a large render; `samplerCoord(image)` can instead be reinterpreted in
    /// a sampler tile/transform coordinate space and create rectangular seams in the completed
    /// Metal presentation path.
    private static let grainKernel = CIKernelLibrary.colorKernel(named: "effectsGrain")

    /// Apply the eight-channel mixer in one Core Image color kernel.
    ///
    /// Neighboring band centers are joined by raised-cosine interpolation across the full hue
    /// circle. At most two adjacent channels contribute and their weights sum to one, including
    /// the magenta-to-red interval across hue zero. The kernel computes all weights from the
    /// original pixel hue, then applies one combined HSL adjustment; there are no CPU per-pixel
    /// operations and no sequence of hard channel masks that could leave seams.
    ///
    /// Hue is limited to ±``ColorMixerChannel.hueEndpointDegrees`` at the UI endpoints, while
    /// Saturation is a ±1 HSL delta and Luminance is a ±0.5 lightness delta. HSL is used only as
    /// the local mixer coordinate system; the surrounding image remains in the request's working
    /// color space and alpha is copied through unchanged.
    static func applyColorMixer(_ mixer: ColorMixerAdjustments, to image: CIImage) -> CIImage {
        guard !mixer.isIdentity,
            let kernel = hslMixerKernel
        else { return image }

        let parameters: [Any] = [
            mixerKernelVector(mixer.red), mixerKernelVector(mixer.orange),
            mixerKernelVector(mixer.yellow), mixerKernelVector(mixer.green),
            mixerKernelVector(mixer.cyan), mixerKernelVector(mixer.blue),
            mixerKernelVector(mixer.purple), mixerKernelVector(mixer.magenta),
        ]

        // `__sample` supplies the image argument first. The eight following vec4s are a compact
        // value payload, which keeps the kernel signature fixed and avoids allocating a filter per
        // channel or touching pixels on the CPU.
        return kernel.apply(extent: image.extent, arguments: [image] + parameters) ?? image
    }

    private static func mixerKernelVector(_ channel: ColorMixerChannel) -> CIVector {
        // 100 mixer hue units map to ±hueEndpointDegrees so the inspector track and pixels agree.
        CIVector(
            x: channel.hue / 100 * (ColorMixerChannel.hueEndpointDegrees / 360.0),
            y: channel.saturation / 100,
            z: channel.luminance / 100,
            w: 0
        )
    }

    private static let hslMixerKernel: CIColorKernel? =
        CIKernelLibrary.colorKernel(named: "hslMixer")

    // MARK: - Three-way color grading

    /// Apply shadows, midtones, and highlights in one GPU color kernel.
    ///
    /// The tonal masks are smooth partitions of luminance. At zero blending their boundaries
    /// meet; increasing blending moves the boundaries toward one another, creating a predictable
    /// overlap that is normalized before the wheel colors are combined. Balance shifts the sampled
    /// luminance before those masks are evaluated, so it moves a pixel between regions without
    /// changing the overlap width. The kernel colorizes the source luminance toward each wheel's
    /// hue and mixes by saturation, which also means neutral grayscale pixels can be graded.
    static func applyColorGrading(_ grading: ColorGradingAdjustments, to image: CIImage) -> CIImage
    {
        guard !grading.isIdentity,
            let kernel = colorGradingKernel
        else { return image }

        let parameters: [Any] = [
            gradingKernelVector(grading.shadows),
            gradingKernelVector(grading.midtones),
            gradingKernelVector(grading.highlights),
            CIVector(
                x: grading.blending / 100,
                y: grading.balance / 100,
                z: 0,
                w: 0
            ),
        ]
        return kernel.apply(extent: image.extent, arguments: [image] + parameters) ?? image
    }

    private static func gradingKernelVector(_ wheel: ColorGradingWheel) -> CIVector {
        CIVector(x: wheel.hue / 360, y: wheel.saturation / 100, z: 0, w: 0)
    }

    private static let colorGradingKernel: CIColorKernel? =
        CIKernelLibrary.colorKernel(named: "colorGrading")

    private static func applyToneCurve(
        _ light: LightAdjustments,
        to image: CIImage,
        cache: ToneCurveFilterCache?
    ) -> CIImage {
        if let cache {
            return cache.apply(
                light.toneCurve, red: light.redToneCurve, green: light.greenToneCurve,
                blue: light.blueToneCurve, parametric: light.parametricCurve, to: image)
        }
        return ToneCurveFilterCache().apply(
            light.toneCurve, red: light.redToneCurve,
            green: light.greenToneCurve, blue: light.blueToneCurve,
            parametric: light.parametricCurve, to: image)
    }

    /// Move the white point with a smooth high-end rolloff. The first three control points stay on
    /// the diagonal, while the upper quarter and endpoint carry the edit. Values above 1 are
    /// intentional for positive Whites: Core Image clips them at a raster output while retaining
    /// highlight headroom in the lazy graph.
    private static func applyWhitePoint(_ value: Double, to image: CIImage) -> CIImage {
        let amount = CGFloat(value / LightAdjustments.whitesRange.upperBound)
        let curve = CIFilter.toneCurve()
        curve.inputImage = image
        curve.point0 = toneCurvePoint(input: 0, output: 0)
        curve.point1 = toneCurvePoint(input: 0.25, output: 0.25)
        curve.point2 = toneCurvePoint(input: 0.5, output: 0.5)
        curve.point3 = toneCurvePoint(input: 0.75, output: 0.75 + 0.10 * amount)
        curve.point4 = toneCurvePoint(input: 1, output: 1 + 0.20 * amount)
        return curve.outputImage ?? image
    }

    /// Move the black point with a smooth low-end rolloff. The endpoint receives the strongest
    /// movement and the quarter-tone point receives a smaller share, leaving the upper half alone.
    private static func applyBlackPoint(_ value: Double, to image: CIImage) -> CIImage {
        let amount = CGFloat(value / LightAdjustments.blacksRange.upperBound)
        let curve = CIFilter.toneCurve()
        curve.inputImage = image
        curve.point0 = endpointToneCurvePoint(input: 0, output: 0.16 * amount)
        curve.point1 = endpointToneCurvePoint(input: 0.25, output: 0.25 + 0.10 * amount)
        curve.point2 = endpointToneCurvePoint(input: 0.5, output: 0.5)
        curve.point3 = endpointToneCurvePoint(input: 0.75, output: 0.75)
        curve.point4 = endpointToneCurvePoint(input: 1, output: 1)
        return curve.outputImage ?? image
    }

    private static func clampedToneValue(_ value: CGFloat) -> CGFloat {
        value.clamped(to: 0...1, default: 0)
    }

    /// `CIToneCurve` interpolates in a gamma-2/perceptual domain. Specify the curve in linear-light
    /// coordinates so the photographer-facing weights above retain their intended meaning for a
    /// linear ramp as well as for normal encoded photographs.
    private static func toneCurvePoint(input: CGFloat, output: CGFloat) -> CGPoint {
        CGPoint(x: sqrt(input), y: sqrt(output))
    }

    /// Endpoint controls can intentionally request a negative black point. Core Image clips the
    /// resulting tone at zero, but the perceptual-coordinate conversion itself must never receive a
    /// negative value (sqrt would create a NaN before Core Image can do that clipping).
    private static func endpointToneCurvePoint(input: CGFloat, output: CGFloat) -> CGPoint {
        CGPoint(x: sqrt(max(input, 0)), y: sqrt(max(output, 0)))
    }

    /// Fold the ordered nodes over the image.
    ///
    /// Nodes at their identity values are skipped. That is an optimization, not a behaviour change:
    /// all five filters are bit-exact pass-throughs at the values `AdjustmentNode.isIdentity` names —
    /// measured, and pinned by `testSkippingIdentityNodesChangesNothing`.
    static func applyAdjustments(_ nodes: [AdjustmentNode], to image: CIImage) -> CIImage {
        nodes.reduce(image) { partial, node in
            node.isIdentity ? partial : (filter(for: node, input: partial) ?? partial)
        }
    }

    /// The node → `CIFilter` mapping. Built through `CIFilterBuiltins`, so the parameter names are
    /// checked by the compiler rather than spelled as strings.
    private static func filter(for node: AdjustmentNode, input: CIImage) -> CIImage? {
        switch node {
        case .exposure(let ev):
            let f = CIFilter.exposureAdjust()
            f.inputImage = input
            f.ev = Float(ev)
            return f.outputImage

        case .colorControls(let brightness, let contrast, let saturation):
            let f = CIFilter.colorControls()
            f.inputImage = input
            f.brightness = Float(brightness)
            f.contrast = Float(contrast)
            f.saturation = Float(saturation)
            return f.outputImage

        case .highlightShadow(let highlights, let shadows):
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = input
            f.highlightAmount = Float(highlights)
            f.shadowAmount = Float(shadows)
            return f.outputImage

        case .temperatureTint(let temp, let tint):
            let f = CIFilter.temperatureAndTint()
            f.inputImage = input
            // Source neutral is pinned at D65; only the target moves. This is what makes identity
            // land at (6500, 0). Its Kelvin axis runs backwards: raising Kelvin cools the image,
            // held by testRaisingKelvinCoolsTheImage. AdjustmentControl.sliderMapped(_:) reflects
            // the standard-image Kelvin slider about D65, so both Kelvin sliders in the inspector
            // warm rightward. Tint has its own sign conversion below.
            f.neutral = CIVector(x: 6500, y: 0)
            // CITemperatureAndTint's tint axis runs green-positive, unlike the RAW decoder's
            // neutralTint axis and our user-facing track (negative green, positive magenta).
            // Reflect only tint at this renderer boundary so saved edits and Auto proposals keep
            // the same sign on both source kinds.
            f.targetNeutral = CIVector(x: temp, y: -tint)
            return f.outputImage

        case .vibrance(let amount):
            let f = CIFilter.vibrance()
            f.inputImage = input
            f.amount = Float(amount)
            return f.outputImage
        }
    }

    // MARK: - LUT

    private static func applyLUT(
        _ settings: LUTSettings,
        lut: CubeLUT?,
        to image: CIImage,
        cache: LUTFilterCache?
    ) -> CIImage {
        guard !settings.isIdentity, let lut else { return image }

        let cubeFilter = cache?.filter(for: lut) ?? lut.makeFilter()
        return lut.apply(to: image, intensity: settings.intensity, using: cubeFilter) ?? image
    }
}

extension CGSize {
    /// A declared source size the pipeline may trust; `.zero` means "not declared", not "empty".
    fileprivate var hasUsableArea: Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
    }
}
