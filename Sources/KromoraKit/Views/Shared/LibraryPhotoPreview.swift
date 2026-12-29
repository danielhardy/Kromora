import SwiftUI

/// The selected photo, large. Its thumbnail shows at once, then a larger render with the same
/// edits replaces it.
struct LibraryPhotoPreview: View {
    let item: ImageCollection.Item
    let model: LibraryPreviewModel

    var body: some View {
        // Model pixels are used only for the photo they were rendered from.
        let isCurrent = model.assetID == item.id
        let shown =
            (isCurrent ? model.image : nil) ?? thumbnail(isUnedited: isCurrent && model.isUnedited)
        ZStack {
            if let shown {
                Image(decorative: shown, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else if isCurrent && !model.isLoading {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KromoraTheme.canvasBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(item.displayName)
        .accessibilityValue(shown == nil || (isCurrent && model.isLoading) ? "Loading" : "Ready")
        .accessibilityIdentifier("library-preview")
        .onChange(of: item.id, initial: true) { show() }
        .onChange(of: item.editedThumbnailRevision) { show() }
    }

    private func show() {
        model.show(item.id, revision: item.editedThumbnailRevision)
    }

    /// The thumbnail, only when it is known to carry the photo's edit: the grid shows an original
    /// until the edited render arrives, and the preview must not.
    private func thumbnail(isUnedited: Bool) -> CGImage? {
        if isUnedited || item.editedThumbnailRevision != nil { return item.thumbnail }
        return item.editedThumbnailForPresentation
    }
}
