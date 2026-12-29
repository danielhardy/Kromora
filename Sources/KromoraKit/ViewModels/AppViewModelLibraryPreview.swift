import CoreGraphics
import Foundation

extension AppViewModel {
    /// The long edge of a Library preview render: sharp on the largest supported screen without
    /// decoding a RAW at full size.
    static let libraryPreviewMaxPixelSize: CGFloat = 2048

    /// Reads what the preview needs for `id` through the edited-thumbnail path at a larger size.
    func libraryPreviewPlan(for id: PhotoAssetID) async -> LibraryPreviewPlan? {
        guard let item = editedThumbnailItem(for: id),
            let sourceRequest = EditedThumbnailCoordinator.sourceRequest(for: item)
        else { return nil }
        let reference = EditSourceReference(
            assetID: id, portableIdentity: item.asset.source.portableIdentity, url: item.url)
        let source = await ImageSource.resolve(sourceRequest)
        let document: EditDocument
        if let open = editedThumbnailDocument(for: id) {
            document = open
        } else {
            document = await editStore.load(for: reference).document
        }
        let lut = resolvedEditedThumbnailLUT(document.lut.lutID, for: reference)
        let engine = backgroundEngine
        let edge = Self.libraryPreviewMaxPixelSize
        return LibraryPreviewPlan(
            document: document, resolvesLook: document.lut.lutID == nil || lut != nil
        ) {
            let prepared = await engine.prepareSource(source)?.source ?? source
            guard !Task.isCancelled else { return nil }
            return await engine.makeThumbnailCGImage(
                RenderRequest(
                    source: prepared, assetID: id, document: document, lut: lut,
                    targetSize: CGSize(width: edge, height: edge), quality: .preview,
                    output: .raster, space: .current))
        }
    }

    /// Rates the photo, or clears the rating when it already has that many stars.
    func toggleLibraryRating(_ stars: Int, on id: PhotoAssetID) {
        let current = editedThumbnailItem(for: id)?.asset.rating
        performLibraryContextAction(.setRating(current == stars ? 0 : stars), on: id)
    }
}
