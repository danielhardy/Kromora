import Foundation

/// How the Library arranges its preview and grid, decided from the window's size alone.
struct LibraryWindowLayout: Equatable {
    /// The preview sits beside the grid in a wide window, over it otherwise.
    let isSideBySide: Bool
    let showsPreview: Bool
    let columns: Int
    /// The grid's width beside the preview; `nil` where it takes the whole width.
    let gridWidth: CGFloat?
    /// The preview's photo height over the grid; `nil` where it takes the whole height.
    let previewHeight: CGFloat?
    /// From 600 pt wide, stars, Pick and Reject sit under the preview.
    let showsRatingControls: Bool

    init(size: CGSize, showsFullGrid: Bool) {
        let isWide = size.width > size.height
        let isRoomy = size.width >= 600
        isSideBySide = isWide
        showsPreview = !showsFullGrid
        showsRatingControls = isRoomy
        if showsFullGrid {
            columns = isWide ? 7 : isRoomy ? 5 : 3
            gridWidth = nil
            previewHeight = nil
        } else if isWide {
            columns = 3
            gridWidth = min(390, (size.width * 0.42).rounded())
            previewHeight = nil
        } else {
            columns = isRoomy ? 5 : 3
            gridWidth = nil
            previewHeight = (size.height * 0.45).rounded()
        }
    }
}
