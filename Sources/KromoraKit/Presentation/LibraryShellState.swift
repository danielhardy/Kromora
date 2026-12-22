import Observation
import SwiftUI

/// Navigation state of the iPhone and iPad placeholder Library shell.
///
/// Only layout and navigation live here: which collection is selected and which column a compact
/// width shows. The shell reads no library and holds no writer, so rotating the device or resizing an
/// iPad window changes this value's presentation but never the composition behind it. Durable
/// selection restoration is scoped to an opened package and arrives with the Library (P2).
@MainActor
@Observable
final class LibraryShellState {
    /// The facets the sidebar lists. They name the places the Library will show; none has content yet.
    enum Collection: String, CaseIterable, Identifiable {
        case allPhotos
        case picks
        case edited

        var id: Self { self }

        var title: String {
            switch self {
            case .allPhotos: "All Photos"
            case .picks: "Picks"
            case .edited: "Edited"
            }
        }

        var symbol: String {
            switch self {
            case .allPhotos: "photo.on.rectangle"
            case .picks: "flag"
            case .edited: "slider.horizontal.3"
            }
        }
    }

    var selection: Collection? = .allPhotos
    /// The column a compact width (iPhone, or a narrow iPad window) presents. It opens on the Library
    /// itself; the collection list is one Back away.
    var compactColumn: NavigationSplitViewColumn = .detail

    /// What the Library detail says while no library can be opened on this platform yet. It is shown
    /// instead of an empty grid so nothing reads as an empty-but-working library.
    static let unavailableTitle = "Library Not Available Yet"
    static let unavailableDetail =
        "Storing, importing and editing photos on iPhone and iPad arrives in a later release. This shell shows the app layout only; it opens no library and changes nothing."

    /// The label VoiceOver gives the disabled Import control, which states why it does nothing.
    static let importUnavailableHint = "Importing photos is not available yet."
}
