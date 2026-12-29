import Foundation

/// What a library grid lets its host choose: cell size, caption space and chrome.
struct LibraryGridStyle: Equatable, Sendable {
    var layout = LibraryGridLayout()
    var contentPadding: Double = 16
    var cellStyle = LibraryGridCell.Style.captioned
    /// The culling, filter and Delete bar above the grid.
    var showsHeader = true
    /// Room after the last row, so a bar floating over the grid never covers it.
    var bottomInset: Double = 0

    /// The Mac grid.
    static let standard = LibraryGridStyle()

    /// Edge to edge, a set number of columns and nothing under a photo.
    static func compact(columns: Int, bottomInset: Double) -> LibraryGridStyle {
        LibraryGridStyle(
            layout: LibraryGridLayout(spacing: 2, captionHeight: 0, fixedColumns: columns),
            contentPadding: 0, cellStyle: .overlaid, showsHeader: false,
            bottomInset: bottomInset)
    }
}
