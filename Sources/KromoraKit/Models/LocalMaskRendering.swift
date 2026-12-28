import CoreGraphics
import Foundation
import ImageIO

/// The normalized transform used when a persisted mask definition is projected into a render.
/// Mask definitions remain in oriented source coordinates; this value belongs to the render request
/// and is therefore also part of derived-mask cache identity.
struct LocalMaskRenderTransform: Codable, Hashable, Sendable, Equatable {
    var scaleX: Double
    var scaleY: Double
    var translationX: Double
    var translationY: Double
    var rotation: Double

    static let identity = LocalMaskRenderTransform()

    init(
        scaleX: Double = 1, scaleY: Double = 1,
        translationX: Double = 0, translationY: Double = 0,
        rotation: Double = 0
    ) {
        self.scaleX = Self.finite(scaleX, fallback: 1)
        self.scaleY = Self.finite(scaleY, fallback: 1)
        self.translationX = Self.finite(translationX, fallback: 0)
        self.translationY = Self.finite(translationY, fallback: 0)
        self.rotation = Self.finite(rotation, fallback: 0)
    }

    private static func finite(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? value : fallback
    }
}

/// Places a source-derived raster (semantic, luminance, colour, depth) into the post-geometry frame.
/// Those mattes are computed from the EXIF-oriented source, so they must follow the photograph
/// through the document's quarter-turn, flip, straighten, and perspective stages. Brush and
/// gradient definitions are authored directly in the post-geometry frame and never use this.
struct MaskSourceGeometry: Sendable, Equatable {
    /// EXIF-oriented source size, before the document's quarter-turn.
    let nativeSize: CGSize
    let rotation: ImageRotation
    let crop: CropAdjustments

    init(nativeSize: CGSize, rotation: ImageRotation, crop: CropAdjustments) {
        self.nativeSize = nativeSize
        self.rotation = rotation
        self.crop = crop
    }

    var isIdentity: Bool { rotation == .zero && !crop.hasGeometryTransform }

    /// The oriented-source frame whose geometry projection fills `output`. Nil when the source
    /// size is unusable, in which case callers fall back to the unwarped frame.
    func sourceFrame(forOutput output: CGRect) -> CGRect? {
        guard nativeSize.width.isFinite, nativeSize.height.isFinite,
              nativeSize.width > 0, nativeSize.height > 0,
              output.width > 0, output.height > 0 else { return nil }
        let projected = RenderPipeline.geometryExtent(
            of: rotation.orientedExtent(nativeSize), for: crop
        )
        guard projected.width > 0, projected.height > 0 else { return nil }
        let scale = output.width / projected.width
        let size = CGSize(width: (nativeSize.width * scale).rounded(),
                          height: (nativeSize.height * scale).rounded())
        guard size.width >= 1, size.height >= 1 else { return nil }
        return CGRect(origin: .zero, size: size)
    }
}

extension MaskSource {
    /// True when the matte is derived from photograph pixels in the oriented source frame.
    var isSourceDerived: Bool {
        switch self {
        case .semantic, .luminance, .color, .depth: return true
        case .brush, .linear, .radial: return false
        }
    }
}

/// The value-only request crossing from `RenderEngine` to a mask resolver. No Core Image or Metal
/// object is allowed here. A resolver may use a semantic cache, a Vision provider, or simply return
/// the analytic/brush descriptor already present in the request. Request revisions stay in the
/// engine's supersession checks rather than crossing into reusable resolver payloads.
struct LocalMaskResolveRequest: Sendable, Equatable {
    let source: ImageSource
    let assetID: PhotoAssetID
    let component: MaskComponent
    /// The working extent for this component. Preview semantic rasters may be smaller than the
    /// display extent; `LocalMaskRenderer` upscales those values when building the CI graph.
    let targetSize: PixelDimensions
    let quality: RenderQuality
    let transform: LocalMaskRenderTransform
    /// Definition digest of `component.source`. `RenderEngine` passes the memoized
    /// `RenderDocumentIdentity.maskComponents` value so resolvers never hash the source again.
    /// Every caller supplies it so resolver requests never re-encode the component source.
    let definitionHash: String

    init(
        source: ImageSource,
        assetID: PhotoAssetID? = nil,
        component: MaskComponent,
        targetSize: PixelDimensions,
        quality: RenderQuality,
        transform: LocalMaskRenderTransform = .identity,
        definitionHash: String
    ) {
        self.source = source
        self.assetID = assetID ?? PhotoAnalysisCoordinator.assetID(for: source)
        self.component = component
        self.targetSize = targetSize
        self.quality = quality
        self.transform = transform
        self.definitionHash = definitionHash
    }
}

/// Preview semantic masks carry low-frequency information, so resolving them at the full display
/// extent wastes memory and CPU when the canvas is zoomed to a large source. The raster remains
/// smooth when Core Image samples it at the display extent. Full-resolution/export requests do
/// not use this policy.
enum SemanticMaskPreviewResolution {
    static let maximumPixelCount = 4_000_000
    static let maximumLongEdge = 2_560
    static let defaultCap = PixelDimensions(width: maximumLongEdge, height: maximumLongEdge)

    static func targetSize(for size: PixelDimensions, cap: PixelDimensions?) -> PixelDimensions {
        guard let cap,
              size.width > 0, size.height > 0,
              cap.width > 0, cap.height > 0 else { return size }

        let width = Double(size.width)
        let height = Double(size.height)
        let pixelScale = sqrt(Double(maximumPixelCount) / (width * height))
        let longEdgeScale = Double(maximumLongEdge) / max(width, height)
        let scale = min(1, pixelScale, longEdgeScale,
                        Double(cap.width) / width, Double(cap.height) / height)
        guard scale < 1 else { return size }

        var resultWidth = max(1, Int((width * scale).rounded(.down)))
        var resultHeight = max(1, Int((height * scale).rounded(.down)))
        while resultWidth * resultHeight > maximumPixelCount {
            if resultWidth >= resultHeight {
                resultWidth -= 1
            } else {
                resultHeight -= 1
            }
        }
        return PixelDimensions(width: resultWidth, height: resultHeight)
    }
}

/// Presentation-only styling for the mask inspection surface. These values never enter an
/// `EditDocument` or a normal `RenderRequest`; they only describe how resolved alpha is displayed.
struct MaskOverlayStyle: Sendable, Equatable {
    enum Inspection: String, Sendable, Equatable {
        case colorWash
        case grayscale
    }

    let inspection: Inspection
    let red: Double
    let green: Double
    let blue: Double

    init(inspection: Inspection = .colorWash, red: Double, green: Double, blue: Double) {
        self.inspection = inspection
        self.red = red.clamped(to: 0...1, default: 0)
        self.green = green.clamped(to: 0...1, default: 0)
        self.blue = blue.clamped(to: 0...1, default: 0)
    }

}

/// Presentation opacity policy for the inspection surface. Coverage is intentionally the only
/// value controlled by the overlay opacity slider; guides are composited separately by the view
/// and remain fully opaque so they do not disappear into the photo while coverage is softened.
struct MaskOverlayPresentation: Sendable, Equatable {
    let coverageOpacity: Double
    let toolingOpacity: Double

    init(coverageOpacity: Double) {
        self.coverageOpacity = min(max(coverageOpacity.isFinite ? coverageOpacity : 0, 0), 1)
        toolingOpacity = 1
    }
}

/// Value-only request for the presentation mask inspection image. It deliberately carries layers,
/// selection, and solo state instead of a document mutation: rendering this image must never alter
/// edit history, exported pixels, or the normal preview request.
struct MaskOverlayRequest: Sendable, Equatable {
    let source: ImageSource
    let assetID: PhotoAssetID?
    let layers: [LocalAdjustmentLayer]
    let selectedLayerID: UUID?
    let selectedComponentID: UUID?
    let soloLayerID: UUID?
    let soloComponentID: UUID?
    let targetSize: PixelDimensions
    let quality: RenderQuality
    let transform: LocalMaskRenderTransform
    /// Projects source-derived mattes into the post-geometry frame the overlay is drawn in.
    let geometry: MaskSourceGeometry?
    /// RenderEngine-local supersession token; it is not part of the resolved payload identity.
    let requestRevision: UInt64
    let style: MaskOverlayStyle

    init(
        source: ImageSource,
        assetID: PhotoAssetID? = nil,
        layers: [LocalAdjustmentLayer],
        selectedLayerID: UUID?,
        soloLayerID: UUID?,
        targetSize: PixelDimensions,
        quality: RenderQuality = .preview,
        transform: LocalMaskRenderTransform = .identity,
        geometry: MaskSourceGeometry? = nil,
        style: MaskOverlayStyle,
        requestRevision: UInt64 = 0,
        selectedComponentID: UUID? = nil,
        soloComponentID: UUID? = nil
    ) {
        self.source = source
        self.assetID = assetID
        self.layers = layers
        self.selectedLayerID = selectedLayerID
        self.selectedComponentID = selectedComponentID
        self.soloLayerID = soloLayerID
        self.soloComponentID = soloComponentID
        self.targetSize = targetSize
        self.quality = quality
        self.transform = transform
        self.geometry = geometry
        self.requestRevision = requestRevision
        self.style = style
    }
}

/// A resolved mask is still a sendable value. Raster payloads use upper-left row order, matching
/// the persisted brush/analytic coordinate contract. Procedural payloads are evaluated by the
/// renderer at the requested extent, so they do not need a semantic cache or a pixel buffer.
/// Staleness is checked by `RenderEngine` before this value is cached or rendered, and by
/// `AppViewModel`/`PreviewCoordinator` before a completed frame is published.
struct LocalMaskPayload: Sendable, Equatable, Codable {
    enum Descriptor: Sendable, Equatable, Codable {
        case raster(NormalizedMask)
        case linear(LinearGradientDefinition)
        case radial(RadialGradientDefinition)
        case brush(BrushMaskDefinition)
    }

    let assetID: PhotoAssetID?
    let sourceFingerprint: String
    let definitionHash: String
    /// The descriptor's working extent. A preview semantic raster may be smaller than the render
    /// extent and is upscaled only at the Core Image boundary.
    let targetSize: PixelDimensions
    let quality: RenderQuality
    let providerVersion: String
    let descriptor: Descriptor

    init(
        sourceFingerprint: String,
        definitionHash: String = "",
        targetSize: PixelDimensions,
        quality: RenderQuality,
        assetID: PhotoAssetID? = nil,
        providerVersion: String = "local-1",
        descriptor: Descriptor
    ) {
        self.assetID = assetID
        self.sourceFingerprint = sourceFingerprint
        self.definitionHash = definitionHash
        self.targetSize = targetSize
        self.quality = quality
        self.providerVersion = providerVersion
        self.descriptor = descriptor
    }

    /// Stable identity for the pixels supplied by a semantic provider. The descriptor is included
    /// deliberately: a provider may retain its version while replacing a mask after a re-resolve.
    /// This value is used only after resolution, never as mutable shared cache state.
    var cacheFingerprint: String {
        RenderCacheHash.digest(self)
    }

    var estimatedCostBytes: Int {
        switch descriptor {
        case .raster(let mask):
            let cost = mask.values.count.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            return cost.overflow ? Int.max : cost.partialValue
        case .linear, .radial, .brush:
            return 1024
        }
    }
}

enum LocalMaskResolutionError: Error, Sendable, Equatable, CustomStringConvertible {
    case semanticMaskUnavailable(target: SemanticTarget, quality: MaskQuality)
    case depthUnavailable
    case incompatibleDefinition(target: SemanticTarget, version: Int)
    case providerFailure(target: SemanticTarget, reason: String)
    case sourceMismatch
    case invalidPayload
    case cancelled

    var description: String {
        switch self {
        case .semanticMaskUnavailable(let target, let quality):
            return "The \(target.rawValue) mask is not available at \(quality.rawValue) quality for this source. Resolve it or choose an explicit lower-quality export."
        case .depthUnavailable:
            return "Depth range masks require embedded depth data. This photo has no supported depth data."
        case .incompatibleDefinition(let target, let version):
            return "The saved \(target.rawValue) mask was created by an incompatible generation version (\(version)). Retry regeneration after updating the definition."
        case .providerFailure(let target, let reason):
            return "The \(target.rawValue) mask could not be regenerated: \(reason)"
        case .sourceMismatch:
            return "The resolved mask belongs to a different source and was rejected."
        case .invalidPayload:
            return "The mask resolver returned an invalid payload for the requested render."
        case .cancelled:
            return "Mask resolution was cancelled."
        }
    }
}

/// Boundary for semantic-mask providers and procedural mask renderers. Implementations are actors
/// when they own mutable caches; the protocol itself remains safe to call from RenderEngine.
protocol LocalMaskResolving: Sendable {
    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload
}

/// The built-in resolver handles masks that are already portable recipes. Semantic masks are
/// intentionally not guessed: a production provider must validate the active source fingerprint
/// before returning pixels.
struct DefaultLocalMaskResolver: LocalMaskResolving {
    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload {
        try Task.checkCancellation()
        let sourceFingerprint = request.source.cacheFingerprint
        let definitionHash = request.definitionHash
        let descriptor: LocalMaskPayload.Descriptor
        switch request.component.source {
        case .semantic(let definition):
            throw LocalMaskResolutionError.semanticMaskUnavailable(
                target: definition.target, quality: request.quality.maskQuality
            )
        case .luminance(let definition):
            descriptor = .raster(try RangeMaskRasterizer.luminance(
                source: request.source, size: request.targetSize, definition: definition
            ))
        case .color(let definition):
            descriptor = .raster(try RangeMaskRasterizer.color(
                source: request.source, size: request.targetSize, definition: definition
            ))
        case .depth:
            throw LocalMaskResolutionError.depthUnavailable
        case .brush(let definition):
            descriptor = .brush(definition)
        case .linear(let definition):
            descriptor = .linear(definition)
        case .radial(let definition):
            descriptor = .radial(definition)
        }
        return LocalMaskPayload(
            sourceFingerprint: sourceFingerprint,
            definitionHash: definitionHash,
            targetSize: request.targetSize,
            quality: request.quality,
            assetID: request.assetID,
            descriptor: descriptor
        )
    }
}

/// Builds range mattes at the render tier's requested size. The ImageIO thumbnail keeps memory
/// bounded for large originals; recipes and generated pixels stay separate from edit documents.
private enum RangeMaskRasterizer {
    static func luminance(
        source: ImageSource, size: PixelDimensions, definition: LuminanceRangeDefinition
    ) throws -> NormalizedMask {
        try build(source: source, size: size) { red, green, blue in
            let value = 0.2126 * red + 0.7152 * green + 0.0722 * blue
            return band(value, lower: definition.lower, upper: definition.upper,
                        softness: definition.smoothness)
        }
    }

    static func color(
        source: ImageSource, size: PixelDimensions, definition: ColorRangeDefinition
    ) throws -> NormalizedMask {
        guard !definition.samples.isEmpty else {
            throw LocalMaskResolutionError.invalidPayload
        }
        return try build(source: source, size: size) { red, green, blue in
            let nearest = definition.samples.map { sample in
                sqrt(pow(red - sample.red, 2) + pow(green - sample.green, 2) + pow(blue - sample.blue, 2))
            }.min() ?? 1
            let core = 1 - min(1, nearest / definition.falloff)
            return band(core, lower: definition.refinement, upper: 1,
                        softness: min(0.5, definition.refinement))
        }
    }

    private static func build(
        source: ImageSource, size: PixelDimensions,
        coverage: (Double, Double, Double) -> Double
    ) throws -> NormalizedMask {
        guard size.width > 0, size.height > 0,
              size.width <= Int.max / 4, size.height <= Int.max / (size.width * 4),
              let cgSource = imageSource(source), CGImageSourceGetCount(cgSource) > 0 else {
            throw LocalMaskResolutionError.invalidPayload
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(cgSource, 0, options as CFDictionary) else {
            throw LocalMaskResolutionError.invalidPayload
        }
        let width = size.width
        let height = size.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress,
                  let context = CGContext(data: base, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .medium
            context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw LocalMaskResolutionError.invalidPayload }
        let values = stride(from: 0, to: rgba.count, by: 4).map { index in
            let alpha = Double(rgba[index + 3]) / 255
            guard alpha > 0 else { return Float(0) }
            let red = Double(rgba[index]) / 255 / alpha
            let green = Double(rgba[index + 1]) / 255 / alpha
            let blue = Double(rgba[index + 2]) / 255 / alpha
            return Float(coverage(red, green, blue).clamped(to: 0...1, default: 0))
        }
        return try NormalizedMask(size: size, values: values)
    }

    static func imageSource(_ source: ImageSource) -> CGImageSource? {
        switch source.backing {
        case .url(let url): return CGImageSourceCreateWithURL(url as CFURL, nil)
        case .data(let data): return CGImageSourceCreateWithData(data as CFData, nil)
        }
    }

    private static func band(_ value: Double, lower: Double, upper: Double, softness: Double) -> Double {
        func smooth(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
            guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
            let t = min(1, max(0, (value - edge0) / (edge1 - edge0)))
            return t * t * (3 - 2 * t)
        }
        guard softness > 0 else { return value >= lower && value <= upper ? 1 : 0 }
        return smooth(lower - softness, lower + softness, value)
            * (1 - smooth(upper - softness, upper + softness, value))
    }
}

/// Reads one color the way color range parts are matched: from the unedited, EXIF-oriented source,
/// encoded as the rasterizer compares it.
enum MaskColorSampler {
    /// The average of a small patch around an upper-left normalized source point.
    @concurrent static func sample(source: ImageSource, at point: CGPoint) async
        -> ColorRangeSample?
    {
        guard (0...1).contains(point.x), (0...1).contains(point.y),
            let cgSource = RangeMaskRasterizer.imageSource(source),
            let image = CGImageSourceCreateThumbnailAtIndex(
                cgSource, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1024,
                ] as CFDictionary)
        else { return nil }
        let patch = CGRect(
            x: (point.x * CGFloat(image.width)).rounded(.down) - 2,
            y: (point.y * CGFloat(image.height)).rounded(.down) - 2, width: 5, height: 5
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let cropped = image.cropping(to: patch) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn, pixel[3] > 0 else { return nil }
        let alpha = Double(pixel[3])
        return ColorRangeSample(
            red: Double(pixel[0]) / alpha, green: Double(pixel[1]) / alpha,
            blue: Double(pixel[2]) / alpha)
    }
}

/// Semantic providers can use this small adapter when they have already loaded a validated raster
/// from `MaskStore`. Keeping the source and definition checks in the payload means RenderEngine
/// still rejects stale pixels even if an adapter is accidentally reused across image switches.
struct ResolvedSemanticMask: LocalMaskResolving {
    let mask: NormalizedMask
    let assetID: PhotoAssetID
    let sourceFingerprint: String
    let definitionHash: String
    let quality: RenderQuality

    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload {
        try Task.checkCancellation()
        guard sourceFingerprint == request.source.cacheFingerprint,
              assetID == request.assetID,
              definitionHash == request.definitionHash,
              mask.size == request.targetSize else {
            throw LocalMaskResolutionError.sourceMismatch
        }
        return LocalMaskPayload(
            sourceFingerprint: sourceFingerprint,
            definitionHash: definitionHash,
            targetSize: mask.size,
            quality: quality,
            assetID: assetID,
            descriptor: .raster(mask)
        )
    }
}

/// Resolves durable semantic recipes through the existing coordinator/provider/store path. The
/// resolver deliberately returns values only; Core Image construction remains in RenderEngine.
actor CoordinatorLocalMaskResolver: LocalMaskResolving {
    private let coordinator: PhotoAnalysisCoordinator

    init(coordinator: PhotoAnalysisCoordinator) {
        self.coordinator = coordinator
    }

    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload {
        try Task.checkCancellation()
        guard case .semantic(let definition) = request.component.source else {
            return try await DefaultLocalMaskResolver().resolve(request)
        }
        guard definition.generationVersion <= SemanticMaskDefinition.currentGenerationVersion else {
            throw LocalMaskResolutionError.incompatibleDefinition(
                target: definition.target, version: definition.generationVersion
            )
        }

        let kind = definition.semanticMaskKind
        let requestedQuality = request.quality.maskQuality
        let clock = ContinuousClock()
        let started = clock.now
        var resolveInterval = KromoraObservability.begin(
            .maskSemanticResolve, source: request.source, quality: request.quality
        )
        defer { resolveInterval.end() }
        let mask: RegionMask
        do {
            mask = try await resolveMask(
                assetID: request.assetID, source: request.source, kind: kind,
                quality: requestedQuality, targetSize: request.targetSize
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LocalMaskResolutionError {
            throw error
        } catch {
            throw LocalMaskResolutionError.providerFailure(
                target: definition.target, reason: String(describing: error)
            )
        }

        guard mask.reference.cacheKey.identity.assetID
                == PortablePhotoAssetID.compatibility(from: request.assetID),
              mask.reference.cacheKey.identity.sourceFingerprint
                .matches(request.source.cacheIdentity.sourceFingerprint),
              mask.reference.cacheKey.kind == kind,
              mask.reference.cacheKey.quality == mask.quality,
              !mask.reference.cacheKey.providerVersion.isEmpty,
              mask.quality == requestedQuality || requestedQuality == .render else {
            throw LocalMaskResolutionError.sourceMismatch
        }
        guard let pixels = await coordinator.pixels(for: mask.reference) else {
            throw LocalMaskResolutionError.semanticMaskUnavailable(
                target: definition.target, quality: requestedQuality
            )
        }
        let loaded = clock.now
        resolveInterval.end()
        var applyInterval = KromoraObservability.begin(
            .maskSemanticApply, source: request.source, quality: request.quality
        )
        defer { applyInterval.end() }
        // Soften, shift and strength run on the matte at its own (small) resolution, then it is
        // resized once. The feather radius is a fraction of the mask's shorter side, so the result
        // is resolution-independent, and these passes cost a few hundred thousand pixels instead
        // of every pixel of the zoomed target. A refined render-quality matte is already at the
        // target size, where the order makes no difference.
        let adjustedSource = try Self.apply(definition, to: pixels)
        let appliedAt = clock.now
        let adjusted = try MaskOperations.resized(adjustedSource, to: request.targetSize)
        let finished = clock.now
        KromoraObservability.maskDiagnostic(
            .maskResolveTiming, source: request.source, quality: request.quality,
            detail: "target=\(definition.target) src=\(pixels.size.width)x\(pixels.size.height) "
                + "dst=\(request.targetSize.width)x\(request.targetSize.height) "
                + "feather=\(definition.edgeFeather) "
                + "lookupMs=\((loaded - started).milliseconds) "
                + "applyMs=\((appliedAt - loaded).milliseconds) "
                + "resizeMs=\((finished - appliedAt).milliseconds)"
        )
        return LocalMaskPayload(
            sourceFingerprint: request.source.cacheFingerprint,
            definitionHash: request.definitionHash,
            targetSize: request.targetSize,
            quality: request.quality,
            assetID: request.assetID,
            providerVersion: mask.reference.cacheKey.providerVersion,
            descriptor: .raster(adjusted)
        )
    }

    private func resolveMask(
        assetID: PhotoAssetID, source: ImageSource, kind: SemanticMaskKind,
        quality: MaskQuality, targetSize: PixelDimensions
    ) async throws -> RegionMask {
        do {
            let mask = try await coordinator.mask(
                assetID: assetID, source: source, kind: kind, quality: quality
            )
            if quality == .render, mask.quality != .render {
                return try await coordinator.refineMask(
                    mask, source: source, targetDimensions: targetSize
                )
            }
            return mask
        } catch {
            guard quality == .render else { throw error }
            // A provider may expose only preview quality. Upgrade that validated seed through the
            // shared refinement service rather than silently exporting the preview pixels.
            let preview = try await coordinator.mask(
                assetID: assetID, source: source, kind: kind, quality: .preview
            )
            return try await coordinator.refineMask(
                preview, source: source, targetDimensions: targetSize
            )
        }
    }

    static func apply(
        _ definition: SemanticMaskDefinition,
        to mask: NormalizedMask,
        feather: (NormalizedMask, Int) throws -> NormalizedMask = MaskOperations.feather
    ) throws -> NormalizedMask {
        // An untouched definition must not pay for a full-resample pass: at render quality this
        // maps tens of millions of values for no change.
        if definition.edgeFeather <= 0 && definition.edgeShift == 0 && definition.density == 1 {
            return mask
        }
        var result = mask
        if definition.edgeFeather > 0 {
            let radius = max(1, Int((definition.edgeFeather * Double(min(mask.size.width, mask.size.height)) * 0.05).rounded()))
            result = try feather(result, radius)
        }
        let values = result.values.map { value in
            let shifted = min(max(Double(value) + definition.edgeShift, 0), 1)
            return Float(shifted * definition.density)
        }
        return try NormalizedMask(size: result.size, values: values)
    }
}

extension SemanticMaskDefinition {
    static let currentGenerationVersion = 1

    var semanticMaskKind: SemanticMaskKind {
        guard target == .face else { return target.semanticMaskKind }
        return faceIndex == 0 ? .face : .faceInstance(faceIndex)
    }
}

extension SemanticTarget {
    var semanticMaskKind: SemanticMaskKind {
        switch self {
        case .foreground: return .foreground
        case .background: return .background
        case .subject: return .subject
        case .person: return .person
        case .face: return .face
        }
    }
}

extension RenderQuality {
    var maskQuality: MaskQuality {
        switch self {
        case .thumbnail, .interactive, .preview: return .preview
        case .fullResolution, .export: return .render
        }
    }
}

private extension Duration {
    var milliseconds: Int {
        let parts = components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
