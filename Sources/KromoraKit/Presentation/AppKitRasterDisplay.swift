import AppKit
import CoreGraphics

/// The Mac bridge between the shared raster publication (`CGImage`, tagged by its own colour space)
/// and AppKit display objects. Shared models, coordinators and SwiftUI views never name `NSImage`
/// for thumbnails or first frames; they hand `CGImage` values here only when an AppKit surface needs
/// one (a drag preview) or when a PhotoKit callback delivers its native image.
///
/// P1-03 (KRMA-1303) owns this boundary. The iOS counterpart is a `UIImage` bridge in the same
/// shape, added with the mobile presentation tickets.
enum AppKitRasterDisplay {
    /// Wraps published pixels without copying. The size is the pixel extent at 1×, which is the same
    /// intrinsic size SwiftUI's `Image(decorative:scale: 1)` reports for the shared views.
    static func nsImage(_ raster: CGImage) -> NSImage {
        NSImage(cgImage: raster, size: NSSize(width: raster.width, height: raster.height))
    }

    /// The bitmap behind a native image delivered by PhotoKit, or nil when AppKit supplies none.
    static func cgImage(_ image: NSImage) -> CGImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
