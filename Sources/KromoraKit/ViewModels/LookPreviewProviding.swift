import CoreGraphics

/// What a Look browser needs to show a row's preview: a revision that changes whenever a preview
/// can change, and the rendered image. The composition root conforms; views take the protocol.
@MainActor
protocol LookPreviewProviding: AnyObject {
    var lookPreviewRevision: UInt64 { get }
    func lookPreview(for look: CubeLUT) async -> CGImage?
}
