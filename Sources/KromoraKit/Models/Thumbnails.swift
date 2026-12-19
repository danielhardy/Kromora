import Foundation
import AppKit
import ImageIO
import CoreGraphics
import os.lock
import Darwin

/// Filmstrip and file-browser thumbnails.
///
/// **Not part of the render stack, and deliberately not on `RenderEngine`.** These go through
/// `CGImageSource`, with no `CIImage`, filter graph or `CIContext` anywhere in here. Routing them
/// through the engine would buy nothing and cost something: thumbnails for a folder would then queue
/// behind every preview render on the actor's single execution context.
///
/// The decode is ImageIO's full-image path, not an embedded-preview read. The
/// `kCGImageSourceCreateThumbnailFromImageAlways` option in `thumbnail(from:maxPixelSize:cacheKey:)`
/// makes ImageIO decode the full image before scaling it down; for camera RAW that is the full
/// sensor decode. Without the option, ImageIO returns the camera's embedded JPEG preview where the
/// file has one. That is faster and smaller, but it is a different rendering, so switching would
/// change thumbnail pixels and frame-store signatures. The measurements are in
/// `docs/research/measurements.md`.
///
/// The providers are stateless statics on a caseless `enum`, so a detached task captures no
/// non-`Sendable` object and nothing crosses the boundary but a `URL` or a `Data`
/// (see `docs/architecture/engineering.md`).
///
/// `NSImage` is the return type because the filmstrip is AppKit and that is where these land. It is
/// not `Sendable`, so the *call* belongs off the main actor and the result is published on it —
/// which is exactly what `ImageCollection` does.
/// AppKit/ImageIO adapter used by the library presentation model and render-side first-frame path.
///
/// The adapter returns `NSImage` because its consumers are AppKit presentation surfaces. No
/// durable model stores this type, and no Core Image/render-engine object crosses this boundary.
enum PlatformThumbnailProvider {

    /// The filmstrip's thumbnail size, in pixels on the long edge.
    static let defaultMaxPixelSize = 240

    /// Library grid cells are squares of up to 300 pt that `.fill`-crop the thumbnail, so a 2×
    /// display needs 600 px on the short side. A 2:1 frame has a short side of half its long edge,
    /// hence 1200 px on the long edge. The full frame is retained for fitted/editor first frames;
    /// ImageIO and the render engine cap small sources at their available pixels. Packed-frame keys
    /// embed this value, so older undersized records become cache misses.
    static let libraryMaxPixelSize = 1_200

    /// Long-edge cap for the RAW-open first frame. Large enough to fill a Retina editor
    /// canvas at Fit, small enough that it is not a native 24–60MP GPU upload. ImageIO
    /// will not invent pixels: a camera JPEG that is already 1616px stays 1616px.
    static let firstFrameMaxPixelSize = 2880

    /// Thumbnails are small, but a long folder navigation session can otherwise retain one image per
    /// file forever. The cache stores the decoded `CGImage` behind its lock, so a cache hit only has
    /// to wrap the retained bitmap for AppKit instead of encoding and decoding a PNG.
    private static let cache = ThumbnailImageCache(maxEntries: 256, maxCostBytes: 32 * 1024 * 1024)

    static func cacheStatistics() -> CacheStatistics { cache.statistics }

    /// Used by the render engine's memory-pressure observer and by deterministic tests.
    static func evictForMemoryPressure() { cache.removeAll(countAsEviction: true) }

    /// Clears entries while retaining cumulative counters. This is useful when a source folder is
    /// rescanned and also prevents tests from depending on another test's cache contents.
    static func invalidateCache() { cache.removeAll(countAsEviction: false) }

    /// Generate a thumbnail from a file by decoding the full image (see the type documentation).
    static func generate(
        from url: URL,
        maxPixelSize: Int = defaultMaxPixelSize,
        portableIdentity: PortablePhotoIdentity? = nil
    ) -> NSImage? {
        generateCGImage(from: url, maxPixelSize: maxPixelSize, portableIdentity: portableIdentity)
            .map(nsImage(from:))
    }

    /// `generate(from:)` for callers that need the bitmap itself (the packed frame store), which is
    /// also what crosses task boundaries: `CGImage` is `Sendable`, `NSImage` is not.
    static func generateCGImage(
        from url: URL,
        maxPixelSize: Int = defaultMaxPixelSize,
        portableIdentity: PortablePhotoIdentity? = nil
    ) -> CGImage? {
        guard maxPixelSize > 0 else { return nil }
        let identity = portableIdentity
            ?? ImageSource.resolveBlocking(url: url, nativeExtent: .zero).cacheIdentity
        let key = cacheKey(identity: identity, maxPixelSize: maxPixelSize)
        if let image = cache.value(for: key) {
            KromoraObservability.event(.cacheHit, quality: .thumbnail, detail: "layer=thumbnail")
            return image
        }
        KromoraObservability.event(.cacheMiss, quality: .thumbnail, detail: "layer=thumbnail")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(from: source, maxPixelSize: maxPixelSize, cacheKey: key)
    }

    /// The bounded in-memory front tier, without falling through to a decode. Packed frames and
    /// source decodes both feed it, so a revisit within a session never touches disk.
    static func memoryCachedImage(
        identity: PortablePhotoIdentity, maxPixelSize: Int
    ) -> CGImage? {
        cache.value(for: cacheKey(identity: identity, maxPixelSize: maxPixelSize))
    }

    /// Admit a bitmap obtained elsewhere (a packed frame) to the in-memory front tier.
    static func primeMemoryCache(
        _ image: CGImage, identity: PortablePhotoIdentity, maxPixelSize: Int
    ) {
        cache.insert(image, for: cacheKey(identity: identity, maxPixelSize: maxPixelSize))
    }

    /// Generate a thumbnail from in-memory data (Photos imports).
    ///
    /// `dataFingerprint` is supplied by the import record when available. The fallback keeps this
    /// API useful for one-off data opens, while streamed Photos imports avoid hashing the same RAW
    /// again merely to form the thumbnail-cache key.
    static func generate(
        from data: Data,
        maxPixelSize: Int = defaultMaxPixelSize,
        dataFingerprint: String? = nil,
        portableIdentity: PortablePhotoIdentity? = nil
    ) -> NSImage? {
        generateCGImage(
            from: data, maxPixelSize: maxPixelSize, dataFingerprint: dataFingerprint,
            portableIdentity: portableIdentity
        ).map(nsImage(from:))
    }

    static func generateCGImage(
        from data: Data,
        maxPixelSize: Int = defaultMaxPixelSize,
        dataFingerprint: String? = nil,
        portableIdentity: PortablePhotoIdentity? = nil
    ) -> CGImage? {
        var interval = KromoraSignpostInterval(
            .photoThumbnail,
            context: KromoraTraceContext(sourceFingerprint: "data:" + String(data.count), quality: "thumbnail")
        )
        defer { interval.end() }
        guard maxPixelSize > 0 else { return nil }
        // Supplying the digest lets ImageSource build the same cache identity without walking the
        // full payload again. The zero extent is intentional: thumbnails do not depend on the
        // source's full pixel dimensions.
        let sourceIdentity = ImageSource(
            data: data, nativeExtent: .zero, dataFingerprint: dataFingerprint,
            portableIdentity: portableIdentity
        )
        let key = cacheKey(
            identity: portableIdentity ?? sourceIdentity.cacheIdentity,
            maxPixelSize: maxPixelSize
        )
        if let image = cache.value(for: key) {
            KromoraObservability.event(.cacheHit, quality: .thumbnail, detail: "layer=thumbnail")
            return image
        }
        KromoraObservability.event(.cacheMiss, quality: .thumbnail, detail: "layer=thumbnail")
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, maxPixelSize: maxPixelSize, cacheKey: key)
    }

    private static func thumbnail(
        from source: CGImageSource, maxPixelSize: Int, cacheKey: String?
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            // Bakes the EXIF orientation into the thumbnail, matching
            // `ImageDecoder.orientedLoadOptions` on the canvas side. Without it the filmstrip
            // contradicts the preview for every portrait JPEG.
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        if let cacheKey {
            cache.insert(cgImage, for: cacheKey)
        }
        return cgImage
    }

    private static func cacheKey(
        identity: PortablePhotoIdentity, maxPixelSize: Int
    ) -> String {
        "thumbnail-v\(RenderPipeline.pixelEpoch):\(identity.cacheKey):\(maxPixelSize)"
    }

    private static func nsImage(from image: CGImage) -> NSImage {
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// Source-compatible spelling retained for existing library and test seams.
typealias Thumbnails = PlatformThumbnailProvider

/// A small synchronous, lock-protected image cache for the thumbnail API. `CGImage` is `Sendable`, so
/// the state uses the checked lock API; the cache is shared by detached thumbnail workers and must
/// not rely on unsynchronized dictionary access.
private final class ThumbnailImageCache: Sendable {
    private struct State {
        var entries: [String: CGImage] = [:]
        var costs: [String: Int] = [:]
        var recency: [String] = []
        var totalCost = 0
        var hits = 0
        var misses = 0
        var evictions = 0
    }

    private let maxEntries: Int
    private let maxCostBytes: Int
    private let state: OSAllocatedUnfairLock<State>

    init(maxEntries: Int, maxCostBytes: Int) {
        self.maxEntries = max(0, maxEntries)
        self.maxCostBytes = max(0, maxCostBytes)
        self.state = OSAllocatedUnfairLock(initialState: State())
    }

    func value(for key: String) -> CGImage? {
        state.withLock { state in
            guard let value = state.entries[key] else {
                state.misses += 1
                return nil
            }
            state.hits += 1
            state.recency.removeAll { $0 == key }
            state.recency.append(key)
            return value
        }
    }

    func insert(_ image: CGImage, for key: String) {
        state.withLock { state in
            if let oldCost = state.costs.removeValue(forKey: key) {
                state.totalCost -= oldCost
                state.entries.removeValue(forKey: key)
                state.recency.removeAll { $0 == key }
            }
            let cost = imageCost(of: image)
            guard maxEntries > 0, maxCostBytes > 0, cost <= maxCostBytes else {
                if cost > maxCostBytes { state.evictions += 1 }
                return
            }
            state.entries[key] = image
            state.costs[key] = cost
            state.recency.append(key)
            state.totalCost += cost
            while state.entries.count > maxEntries || state.totalCost > maxCostBytes {
                guard let oldest = state.recency.first else { break }
                state.recency.removeFirst()
                state.totalCost -= state.costs.removeValue(forKey: oldest) ?? 0
                state.entries.removeValue(forKey: oldest)
                state.evictions += 1
            }
        }
    }

    func removeAll(countAsEviction: Bool) {
        state.withLock { state in
            if countAsEviction { state.evictions += state.entries.count }
            state.entries.removeAll(keepingCapacity: true)
            state.costs.removeAll(keepingCapacity: true)
            state.recency.removeAll(keepingCapacity: true)
            state.totalCost = 0
        }
    }

    var statistics: CacheStatistics {
        state.withLock { state in
            CacheStatistics(
                hits: state.hits, misses: state.misses, evictions: state.evictions,
                count: state.entries.count, costBytes: state.totalCost
            )
        }
    }

    private func imageCost(of image: CGImage) -> Int {
        let (cost, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow ? Int.max : cost
    }
}
