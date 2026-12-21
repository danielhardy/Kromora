import CoreGraphics
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Unwraps the image PhotoKit delivers into the shared raster value.
///
/// PhotoKit's result type is `NSImage` on macOS and `UIImage` on iOS. This is the only place that
/// names either type for Photos thumbnails: shared loaders (`Models/PhotosThumbnailLoader.swift`)
/// receive a `CGImage`, so the same loader compiles for both destinations. The Mac presentation
/// adapter (`Presentation/AppKitRasterDisplay.swift`) goes the other way, from raster to `NSImage`.
///
/// P1-09 (KRMA-1304) moved this conversion out of the shared loader, which had called the AppKit
/// presentation adapter. The macOS conversion is unchanged. The iOS conversion returns nil when
/// UIKit holds only a `CIImage`; that is reported as an unavailable asset, not rendered here, because
/// Core Image graphs and contexts belong to `RenderEngine`.
enum PhotoKitRasterBridge {
    #if os(macOS)
    static func cgImage(_ image: NSImage) -> CGImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    #else
    static func cgImage(_ image: UIImage) -> CGImage? {
        image.cgImage
    }
    #endif
}
