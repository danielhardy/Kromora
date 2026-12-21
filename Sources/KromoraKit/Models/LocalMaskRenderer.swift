import CoreImage
import CoreGraphics
import Foundation

struct LocalMaskRendererDiagnosticsSnapshot: Sendable, Equatable {
    let cachedBrushStrokeCount: Int
    let cachedBrushStrokeCostBytes: Int
}

/// Actor-confined conversion of sendable mask payloads into Core Image. The resolver never sees
/// this type and no `CIContext` is created here; RenderEngineResources owns the instance and the
/// engine's one processing context evaluates the returned graphs.
final class LocalMaskRenderer {
    static let version = 8
    private let maxBrushStrokeCacheEntries = 8
    private let maxBrushStrokeCacheCostBytes: Int
    private struct BrushRasterRegion: Equatable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var isEmpty: Bool { width <= 0 || height <= 0 }
    }

    private struct CachedBrushStroke {
        let region: BrushRasterRegion
        let values: [Float]
    }

    private struct BrushStrokeCacheEntry {
        let raster: CachedBrushStroke
        let cost: Int
        var older: String?
        var newer: String?
    }

    private var brushStrokeCache: [String: BrushStrokeCacheEntry] = [:]
    private var brushStrokeCacheOldest: String?
    private var brushStrokeCacheNewest: String?
    private var brushStrokeCacheCostBytes = 0

    /// Which kernels loaded. Composition steps consult it so an unavailable kernel throws instead
    /// of returning the unmodified mask, which would apply a local adjustment to the wrong region.
    private let kernelStatus: CIKernelLibraryStatus

    init(
        maxBrushStrokeCacheCostBytes: Int = 64 * 1024 * 1024,
        kernelStatus: CIKernelLibraryStatus = .bundled
    ) {
        self.maxBrushStrokeCacheCostBytes = max(0, maxBrushStrokeCacheCostBytes)
        self.kernelStatus = kernelStatus
    }

    /// One value-only diagnostics boundary for the bounded brush cache. Callers do not receive
    /// access to the cache's mutable counters individually.
    var diagnosticsSnapshot: LocalMaskRendererDiagnosticsSnapshot {
        LocalMaskRendererDiagnosticsSnapshot(
            cachedBrushStrokeCount: brushStrokeCache.count,
            cachedBrushStrokeCostBytes: brushStrokeCacheCostBytes
        )
    }

    // Precompiled Metal kernels (Sources/KromoraKit/KromoraResources/KromoraCIKernels.ci.metal).
    private let analyticKernel: CIKernel? = CIKernelLibrary.kernel(named: "localAnalyticMask")

    private let invertKernel: CIKernel? = CIKernelLibrary.kernel(named: "localInvertMask")

    private let combineKernel: CIKernel? = CIKernelLibrary.kernel(named: "localCombineMask")

    /// Pixel dimensions for a render extent, or nil when the extent cannot describe a non-empty
    /// pixel grid. Every check runs on the floating-point extent before any `Int` conversion,
    /// because `Int(_:)` traps on NaN, infinity, and out-of-range values.
    private static func pixelDimensions(for extent: CGRect) -> PixelDimensions? {
        let width = extent.width
        let height = extent.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        // Brush staging holds one Float per pixel, so the pixel count's byte size must fit in Int.
        // Each product is compared in Double space; `CGFloat(Int.max)` is exactly 2^63, and a
        // rounded product below 2^63 can only come from an exact product below 2^63.
        guard width * height * CGFloat(MemoryLayout<Float>.size) < CGFloat(Int.max) else {
            return nil
        }
        guard let pixelWidth = Int(exactly: width.rounded(.towardZero)),
              let pixelHeight = Int(exactly: height.rounded(.towardZero)) else { return nil }
        return PixelDimensions(width: pixelWidth, height: pixelHeight)
    }

    func image(
        for payload: LocalMaskPayload,
        extent: CGRect,
        transform: LocalMaskRenderTransform
    ) -> CIImage? {
        guard let dimensions = Self.pixelDimensions(for: extent) else { return nil }

        switch payload.descriptor {
        case .raster(let mask):
            guard payload.targetSize == mask.size else { return nil }
            return rasterImage(mask, extent: extent)
        case .brush(let brush):
            guard payload.targetSize == dimensions else { return nil }
            return brushImage(brush, dimensions: dimensions, extent: extent, transform: transform)
        case .linear(let definition):
            guard payload.targetSize == dimensions else { return nil }
            let points = [transformPoint(definition.zeroStrengthPoint, transform),
                          transformPoint(definition.fullStrengthPoint, transform)]
            return analyticImage(
                extent: extent, firstPoint: points[0], secondPoint: points[1],
                transform: .identity, radial: CIVector(x: 0, y: 0, z: 0, w: 0),
                controls: CIVector(x: 0, y: definition.density, z: 1, w: 0)
            )
        case .radial(let definition):
            guard payload.targetSize == dimensions else { return nil }
            let center = transformPoint(definition.center, transform)
            let radii = CGSize(
                width: max(0.0001, definition.horizontalRadius * abs(transform.scaleX) * extent.width),
                height: max(0.0001, definition.verticalRadius * abs(transform.scaleY) * extent.height)
            )
            return analyticImage(
                extent: extent, firstPoint: center, secondPoint: .zero,
                transform: .identity,
                radial: CIVector(
                    x: radii.width, y: radii.height,
                    z: definition.rotation + transform.rotation, w: definition.feather),
                controls: CIVector(x: 1, y: definition.density, z: definition.isInside ? 1 : 0, w: 0)
            )
        }
    }

    /// A source-derived raster payload resolved over `frame` (the oriented source), carried through
    /// the same rotation and geometry stages as the photograph so it lands in `extent`.
    func geometryImage(
        for payload: LocalMaskPayload,
        frame: CGRect,
        geometry: MaskSourceGeometry,
        extent: CGRect
    ) -> CIImage? {
        guard case .raster(let mask) = payload.descriptor,
              payload.targetSize == mask.size,
              let base = rasterImage(mask, extent: frame) else { return nil }
        let projected = RenderPipeline.applyingGeometry(
            geometry.crop, to: RenderPipeline.applyingRotation(geometry.rotation, to: base)
        )
        let actual = projected.extent
        guard actual.width > 0, actual.height > 0,
              actual.width.isFinite, actual.height.isFinite else { return nil }
        // Rounding the frame to whole pixels can leave a sub-pixel difference from the planned
        // extent; normalize so every mask component shares the render extent exactly.
        return projected
            .transformed(by: CGAffineTransform(
                a: extent.width / actual.width, b: 0, c: 0, d: extent.height / actual.height,
                tx: extent.minX - actual.minX * extent.width / actual.width,
                ty: extent.minY - actual.minY * extent.height / actual.height
            ))
            .cropped(to: extent)
    }

    func inverted(_ image: CIImage, extent: CGRect) throws -> CIImage {
        try kernelStatus.require(["localInvertMask"])
        guard let result = invertKernel?.apply(
            extent: extent, roiCallback: { _, rect in rect }, arguments: [image]
        ) else { throw CIKernelLibraryError.kernelUnavailable(name: "localInvertMask", underlying: nil) }
        return result.cropped(to: extent)
    }

    func combined(
        _ current: CIImage, with next: CIImage, mode: MaskCombineMode, extent: CGRect
    ) throws -> CIImage {
        try kernelStatus.require(["localCombineMask"])
        let value: CGFloat
        switch mode {
        case .replace: value = 0
        case .add: value = 1
        case .subtract: value = 2
        case .intersect: value = 3
        }
        guard let result = combineKernel?.apply(
            extent: extent,
            roiCallback: { _, rect in rect },
            arguments: [current, next, CIVector(x: value, y: 0, z: 0, w: 0)]
        ) else { throw CIKernelLibraryError.kernelUnavailable(name: "localCombineMask", underlying: nil) }
        return result.cropped(to: extent)
    }

    func emptyMask(extent: CGRect) -> CIImage {
        CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
    }

    func removeAllCachedBrushStrokes() {
        brushStrokeCache.removeAll(keepingCapacity: true)
        brushStrokeCacheOldest = nil
        brushStrokeCacheNewest = nil
        brushStrokeCacheCostBytes = 0
    }

    private func analyticImage(
        extent: CGRect,
        firstPoint: CGPoint,
        secondPoint: CGPoint,
        transform: LocalMaskRenderTransform,
        radial: CIVector,
        controls: CIVector
    ) -> CIImage? {
        // A nil result is "no mask": the caller reports an invalid payload. The engine's kernel
        // preflight reports the unavailable kernel itself before this is reached.
        guard kernelStatus.failures["localAnalyticMask"] == nil else { return nil }
        return analyticKernel?.apply(
            extent: extent,
            roiCallback: { _, rect in rect },
            arguments: [
                CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent),
                CIVector(x: extent.minX, y: extent.minY, z: extent.width, w: extent.height),
                CIVector(x: firstPoint.x, y: firstPoint.y, z: 0, w: 0),
                CIVector(x: secondPoint.x, y: secondPoint.y, z: 0, w: 0),
                CIVector(x: transform.scaleX, y: transform.scaleY,
                         z: transform.rotation, w: transform.translationY),
                radial,
                controls,
            ]
        )?.cropped(to: extent)
    }

    private func rasterImage(
        _ mask: NormalizedMask,
        extent: CGRect,
        pixelOrigin: CGPoint = .zero,
        fullDimensions: PixelDimensions? = nil
    ) -> CIImage? {
        guard mask.size.width > 0, mask.size.height > 0,
              mask.size.width <= Int.max / 4,
              mask.values.count <= Int.max / 4 else { return nil }
        let width = mask.size.width
        let bytesPerRow = width * 4
        let byteCount = mask.values.count * 4

        // The mask is consumed only through the alpha channel by blendWithAlphaMask. Keeping
        // that channel in RGBA8 avoids the old 4x Float staging buffer (and its Data copy): a
        // 60MP mask now needs 60MB for bitmap data, or 120MB if Core Image makes its own copy.
        var data = Data(count: byteCount)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
            for index in mask.values.indices {
                // Persisted mask rows and `CIImage(bitmapData:)` memory rows are both upper-left
                // oriented as consumed by `CIContext.createCGImage`: memory row 0 renders as the
                // top output row. No row flip belongs here.
                let value = min(max(mask.values[index], 0), 1)
                bytes[index * 4 + 3] = UInt8((value * 255).rounded())
            }
        }
        let image = CIImage(
            bitmapData: data, bytesPerRow: bytesPerRow,
            size: CGSize(width: width, height: mask.size.height), format: .RGBA8, colorSpace: nil
        )
        let sourceDimensions = fullDimensions ?? mask.size
        guard sourceDimensions.width > 0, sourceDimensions.height > 0 else { return nil }
        let scale = CGAffineTransform(
            scaleX: extent.width / CGFloat(sourceDimensions.width),
            y: extent.height / CGFloat(sourceDimensions.height)
        )
        // Preserve hard semantic definitions when a binary raster is enlarged. Smooth sampling
        // is correct for Vision's soft person boundaries, but it would introduce a visible
        // one-pixel transition into density-1/no-feather definitions.
        let sampled = mask.isBinary ? image.samplingNearest() : image.samplingLinear()
        // `pixelOrigin` is a top-down row offset (like the raster rows themselves), while Core
        // Image's y axis points up. A tile therefore sits `origin + tile height` rows below the
        // top of the frame; using the top-down offset directly mirrored tile rows vertically
        // whenever a brush spanned more than one output tile.
        let bottomRow =
            CGFloat(sourceDimensions.height) - pixelOrigin.y - CGFloat(mask.size.height)
        return sampled
            .transformed(by: scale)
            .transformed(by: CGAffineTransform(
                translationX: extent.minX + pixelOrigin.x * scale.a,
                y: extent.minY + bottomRow * scale.d
            ))
            .cropped(to: extent)
    }

    private func brushImage(
        _ definition: BrushMaskDefinition,
        dimensions: PixelDimensions,
        extent: CGRect,
        transform: LocalMaskRenderTransform
    ) -> CIImage? {
        guard dimensions.width > 0, dimensions.height > 0 else { return nil }
        guard !Task.isCancelled else { return nil }
        let width = Double(dimensions.width)
        let height = Double(dimensions.height)
        let shorterSide = max(min(width, height), 1)
        var outputTiles: [BrushOutputTileKey: BrushOutputTile] = [:]
        for stroke in definition.strokes where !stroke.samples.isEmpty && stroke.radius > 0 {
            guard !Task.isCancelled else { return nil }
            let key = BrushStrokeDigest.digest(of: stroke)
                + ":\(dimensions.width)x\(dimensions.height):\(RenderCacheHash.digest(transform))"
            guard let strokeRaster = cachedStrokeRaster(
                for: stroke, key: key, dimensions: dimensions, width: width,
                height: height, shorterSide: shorterSide, transform: transform
            ) else { return nil }
            mergeBrushStroke(
                strokeRaster, density: stroke.density, into: &outputTiles,
                dimensions: dimensions
            )
        }
        guard !Task.isCancelled else { return nil }
        var resultImage: CIImage?
        for tile in outputTiles.values {
            guard let tileImage = rasterImage(
                values: tile.values, tileSize: PixelDimensions(
                    width: tile.region.width, height: tile.region.height),
                pixelOrigin: CGPoint(x: tile.region.x, y: tile.region.y),
                fullDimensions: dimensions, extent: extent
            ) else { return nil }
            resultImage = resultImage.map { tileImage.composited(over: $0) } ?? tileImage
        }
        guard let resultImage else { return emptyMask(extent: extent) }
        // A crop cannot enlarge an image extent. Put the touched tile over a transparent full
        // frame so downstream mask composition keeps the established full-frame coordinate
        // contract without allocating a full-frame CPU raster here.
        return resultImage.composited(over: emptyMask(extent: extent)).cropped(to: extent)
    }

    private static let brushOutputTileSize = 256

    private struct BrushOutputTileKey: Hashable {
        let x: Int
        let y: Int
    }

    private struct BrushOutputTile {
        let region: BrushRasterRegion
        var values: [Float]
    }

    private func mergeBrushStroke(
        _ strokeRaster: CachedBrushStroke, density: Double,
        into outputTiles: inout [BrushOutputTileKey: BrushOutputTile],
        dimensions: PixelDimensions
    ) {
        let region = strokeRaster.region
        let firstTileX = region.x / Self.brushOutputTileSize
        let lastTileX = (region.x + region.width - 1) / Self.brushOutputTileSize
        let firstTileY = region.y / Self.brushOutputTileSize
        let lastTileY = (region.y + region.height - 1) / Self.brushOutputTileSize
        let cap = min(max(density.isFinite ? density : 1, 0), 1)

        for tileY in firstTileY...lastTileY {
            for tileX in firstTileX...lastTileX {
                if Task.isCancelled { return }
                let originX = tileX * Self.brushOutputTileSize
                let originY = tileY * Self.brushOutputTileSize
                let tileRegion = BrushRasterRegion(
                    x: originX, y: originY,
                    width: min(Self.brushOutputTileSize, dimensions.width - originX),
                    height: min(Self.brushOutputTileSize, dimensions.height - originY)
                )
                let key = BrushOutputTileKey(x: tileX, y: tileY)
                if outputTiles[key] == nil {
                    outputTiles[key] = BrushOutputTile(
                        region: tileRegion,
                        values: [Float](repeating: 0, count: tileRegion.width * tileRegion.height)
                    )
                }
                guard var tile = outputTiles[key] else { continue }
                let overlap = BrushRasterRegion(
                    x: max(region.x, tile.region.x), y: max(region.y, tile.region.y),
                    width: min(region.x + region.width, tile.region.x + tile.region.width)
                        - max(region.x, tile.region.x),
                    height: min(region.y + region.height, tile.region.y + tile.region.height)
                        - max(region.y, tile.region.y)
                )
                guard !overlap.isEmpty else { continue }
                for y in 0..<overlap.height {
                    if Task.isCancelled { return }
                    for x in 0..<overlap.width {
                        let globalX = overlap.x + x
                        let globalY = overlap.y + y
                        let sourceIndex = (globalY - region.y) * region.width
                            + (globalX - region.x)
                        let tileIndex = (globalY - tile.region.y) * tile.region.width
                            + (globalX - tile.region.x)
                        tile.values[tileIndex] = Float(BrushMaskMath.accumulatedOpacity(
                            current: Double(tile.values[tileIndex]),
                            stamp: Double(strokeRaster.values[sourceIndex]), density: cap
                        ))
                    }
                }
                outputTiles[key] = tile
            }
        }
    }

    private func cachedStrokeRaster(
        for stroke: BrushStroke, key: String, dimensions: PixelDimensions,
        width: Double, height: Double, shorterSide: Double,
        transform: LocalMaskRenderTransform
    ) -> CachedBrushStroke? {
        if let cached = brushStrokeCache[key] {
            touchBrushStrokeCache(key)
            return cached.raster
        }
        let sourceSize = CGSize(width: width, height: height)
        let resampled = BrushMaskMath.resampledAndSimplified(
            stroke.samples, sourceSize: sourceSize, radius: stroke.radius)
        guard !Task.isCancelled, !resampled.isEmpty else { return nil }
        let transformed = resampled.map { sample in
            BrushSample(point: transformPoint(sample.point, transform), pressure: sample.pressure)
        }
        let region = brushRasterRegion(
            for: transformed, stroke: stroke, dimensions: dimensions,
            width: width, height: height, shorterSide: shorterSide
        )
        guard !region.isEmpty else { return nil }
        let resultCount = region.width.multipliedReportingOverflow(by: region.height)
        guard !resultCount.overflow else {
            return nil
        }
        // Stamp each dab over only the pixels it can reach, in sample order. Every pixel sees the
        // same deposits in the same order as a per-pixel walk over all samples (a dab outside its
        // radius deposits nothing, and coverage saturates at the stroke's density), but the cost
        // is samples × dab area instead of region area × samples — the difference between
        // milliseconds and many seconds for a long stroke on a preview-sized frame.
        var opacity = [Double](repeating: 0, count: resultCount.partialValue)
        let pixelRadius = stroke.radius * shorterSide
        let pixelRadiusSquared = pixelRadius * pixelRadius
        let lastColumn = region.x + region.width - 1
        let lastRow = region.y + region.height - 1
        for (sampleIndex, sample) in transformed.enumerated() {
            if sampleIndex % 16 == 0 && Task.isCancelled { return nil }
            // Pixel x is centered at x + 0.5, so it is within the radius only when
            // |x + 0.5 - sampleX| < pixelRadius.
            let centerX = sample.point.x * width - 0.5
            let centerY = sample.point.y * height - 0.5
            guard centerX.isFinite, centerY.isFinite else { continue }
            let firstX = max(region.x, Int(max(floor(centerX - pixelRadius), -1)))
            let finalX = min(lastColumn, Int(min(ceil(centerX + pixelRadius), Double(lastColumn))))
            let firstY = max(region.y, Int(max(floor(centerY - pixelRadius), -1)))
            let finalY = min(lastRow, Int(min(ceil(centerY + pixelRadius), Double(lastRow))))
            guard firstX <= finalX, firstY <= finalY else { continue }
            for globalY in firstY...finalY {
                let pointY = (Double(globalY) + 0.5) / height
                let rowStart = (globalY - region.y) * region.width - region.x
                let offsetY = (pointY - sample.point.y) * height
                for globalX in firstX...finalX {
                    let offsetX = ((Double(globalX) + 0.5) / width - sample.point.x) * width
                    // The dab's bounding square includes corners outside its circle; skip them
                    // before the square root and falloff.
                    guard offsetX * offsetX + offsetY * offsetY < pixelRadiusSquared else {
                        continue
                    }
                    let distance = hypot(offsetX, offsetY) / shorterSide
                    let deposited = BrushMaskMath.stampAlpha(
                        distance: distance, radius: stroke.radius, feather: stroke.feather,
                        flow: stroke.flow, pressure: sample.pressure
                    )
                    guard deposited > 0 else { continue }
                    let index = rowStart + globalX
                    opacity[index] = BrushMaskMath.accumulatedOpacity(
                        current: opacity[index], stamp: deposited, density: stroke.density
                    )
                }
            }
        }
        let result = opacity.map(Float.init)
        let cost = result.count.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
        let raster = CachedBrushStroke(region: region, values: result)
        guard !cost.overflow, maxBrushStrokeCacheCostBytes > 0,
              cost.partialValue <= maxBrushStrokeCacheCostBytes else {
            return raster
        }
        insertBrushStroke(raster, for: key, cost: cost.partialValue)
        return raster
    }

    private func brushRasterRegion(
        for samples: [BrushSample], stroke: BrushStroke, dimensions: PixelDimensions,
        width: Double, height: Double, shorterSide: Double
    ) -> BrushRasterRegion {
        guard let first = samples.first else {
            return BrushRasterRegion(x: 0, y: 0, width: 0, height: 0)
        }
        var minX = first.point.x
        var maxX = first.point.x
        var minY = first.point.y
        var maxY = first.point.y
        for sample in samples.dropFirst() {
            minX = min(minX, sample.point.x)
            maxX = max(maxX, sample.point.x)
            minY = min(minY, sample.point.y)
            maxY = max(maxY, sample.point.y)
        }
        let radius = stroke.radius * shorterSide
        let normalizedRadiusX = radius / width
        let normalizedRadiusY = radius / height
        let lowerX = minX - normalizedRadiusX
        let upperX = maxX + normalizedRadiusX
        let lowerY = minY - normalizedRadiusY
        let upperY = maxY + normalizedRadiusY

        // Include a one-pixel halo around the mathematical dab bounds. This keeps pixel-center
        // rounding and Core Image's later sampling from clipping a feather at a tile edge.
        let xRange = pixelRange(lower: lowerX, upper: upperX, count: dimensions.width)
        let yRange = pixelRange(lower: lowerY, upper: upperY, count: dimensions.height)
        guard let xRange, let yRange else {
            return BrushRasterRegion(x: 0, y: 0, width: 0, height: 0)
        }
        return BrushRasterRegion(
            x: xRange.lowerBound, y: yRange.lowerBound,
            width: xRange.count, height: yRange.count
        )
    }

    private func pixelRange(lower: Double, upper: Double, count: Int) -> ClosedRange<Int>? {
        guard count > 0, lower < Double(count), upper >= 0 else { return nil }
        let lowerPixel = lower * Double(count) - 0.5
        let upperPixel = upper * Double(count) - 0.5
        let lowerIndex = lowerPixel.isFinite
            ? max(0, Int(floor(lowerPixel)) - 1)
            : 0
        let upperIndex = upperPixel.isFinite
            ? min(count - 1, Int(ceil(upperPixel)) + 1)
            : count - 1
        guard upperIndex >= lowerIndex else { return nil }
        return lowerIndex...upperIndex
    }

    private func rasterImage(
        values: [Float], tileSize: PixelDimensions, pixelOrigin: CGPoint,
        fullDimensions: PixelDimensions, extent: CGRect
    ) -> CIImage? {
        guard let mask = try? NormalizedMask(size: tileSize, values: values) else { return nil }
        return rasterImage(
            mask, extent: extent, pixelOrigin: pixelOrigin, fullDimensions: fullDimensions
        )
    }

    private func touchBrushStrokeCache(_ key: String) {
        guard let entry = brushStrokeCache[key], brushStrokeCacheNewest != key else { return }
        unlinkBrushStrokeCache(key, entry: entry)
        appendBrushStrokeCache(key, entry: entry)
    }

    private func insertBrushStroke(_ raster: CachedBrushStroke, for key: String, cost: Int) {
        if let existing = brushStrokeCache[key] {
            removeBrushStrokeCache(key, entry: existing)
        }
        while brushStrokeCache.count >= maxBrushStrokeCacheEntries
                || brushStrokeCacheCostBytes > maxBrushStrokeCacheCostBytes - cost {
            guard let oldest = brushStrokeCacheOldest,
                  let entry = brushStrokeCache[oldest] else { break }
            removeBrushStrokeCache(oldest, entry: entry)
        }
        let entry = BrushStrokeCacheEntry(
            raster: raster, cost: cost, older: brushStrokeCacheNewest, newer: nil
        )
        brushStrokeCache[key] = entry
        if let newest = brushStrokeCacheNewest {
            brushStrokeCache[newest]?.newer = key
        } else {
            brushStrokeCacheOldest = key
        }
        brushStrokeCacheNewest = key
        brushStrokeCacheCostBytes += cost
    }

    private func removeBrushStrokeCache(_ key: String, entry: BrushStrokeCacheEntry) {
        unlinkBrushStrokeCache(key, entry: entry)
        brushStrokeCache.removeValue(forKey: key)
        brushStrokeCacheCostBytes -= entry.cost
    }

    private func unlinkBrushStrokeCache(_ key: String, entry: BrushStrokeCacheEntry) {
        if let older = entry.older {
            brushStrokeCache[older]?.newer = entry.newer
        } else {
            brushStrokeCacheOldest = entry.newer
        }
        if let newer = entry.newer {
            brushStrokeCache[newer]?.older = entry.older
        } else {
            brushStrokeCacheNewest = entry.older
        }
    }

    private func appendBrushStrokeCache(_ key: String, entry: BrushStrokeCacheEntry) {
        var updated = entry
        updated.older = brushStrokeCacheNewest
        updated.newer = nil
        brushStrokeCache[key] = updated
        if let newest = brushStrokeCacheNewest {
            brushStrokeCache[newest]?.newer = key
        } else {
            brushStrokeCacheOldest = key
        }
        brushStrokeCacheNewest = key
    }

    private func transformPoint(_ point: CGPoint, _ transform: LocalMaskRenderTransform) -> CGPoint {
        let shifted = CGPoint(x: (point.x - 0.5) * transform.scaleX,
                              y: (point.y - 0.5) * transform.scaleY)
        let cosine = cos(transform.rotation)
        let sine = sin(transform.rotation)
        return CGPoint(
            x: shifted.x * cosine - shifted.y * sine + 0.5 + transform.translationX,
            y: shifted.x * sine + shifted.y * cosine + 0.5 + transform.translationY
        )
    }

}
