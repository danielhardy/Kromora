import Observation
import SwiftUI

/// Navigation state of the iPhone and iPad Library shell (P2-06).
///
/// Layout and touch-selection state live here; the library, its query, and its selection
/// authority stay in `AppViewModel`/`ImageCollection`. The sidebar collections are quick
/// flag filters over the same `LibraryFilter` the grid header edits, so the sidebar and
/// the header can never disagree about which photos are shown. Rotation and iPad window
/// resizing change only `compactColumn`'s presentation: the selection, the query, and
/// the scroll anchor (in the grid, by stable asset ID) are untouched by the shell.
@MainActor
@Observable
final class LibraryShellState {
    /// The sidebar quick filters. Each maps to one `LibraryFlagFilter` value; the rating,
    /// facet, search, and sort dimensions of the query are not the sidebar's to reset.
    enum Collection: String, CaseIterable, Identifiable {
        case allPhotos
        case picks
        case rejected

        var id: Self { self }

        var title: String {
            switch self {
            case .allPhotos: "All Photos"
            case .picks: "Picks"
            case .rejected: "Rejected"
            }
        }

        var symbol: String {
            switch self {
            case .allPhotos: "photo.on.rectangle"
            case .picks: "flag"
            case .rejected: "xmark.circle"
            }
        }

        var flagFilter: LibraryFlagFilter {
            switch self {
            case .allPhotos: .all
            case .picks: .picks
            case .rejected: .rejected
            }
        }

        /// The collection a flag filter came from, or `nil` when the filter is one the
        /// sidebar does not list (Unflagged): the sidebar then shows no selection rather
        /// than claiming a collection the grid is not showing.
        init?(flagFilter: LibraryFlagFilter) {
            switch flagFilter {
            case .all: self = .allPhotos
            case .picks: self = .picks
            case .rejected: self = .rejected
            case .unflagged: return nil
            }
        }

        /// `filter` with only its flag dimension replaced by this collection's. Rating,
        /// and (at the query level) facets, search, and sort, carry over untouched.
        func applying(to filter: LibraryFilter) -> LibraryFilter {
            var next = filter
            next.flag = flagFilter
            return next
        }
    }

    var selection: Collection? = .allPhotos
    /// The column a compact width (iPhone, or a narrow iPad window) presents. It opens on the Library
    /// itself; the collection list is one Back away.
    var compactColumn: NavigationSplitViewColumn = .detail

    /// The selection active when touch selection mode was entered, held so Cancel can
    /// put it back by stable asset ID. `nil` outside selection mode.
    private(set) var selectionSnapshot: LibrarySelectionModel?

    /// Whether the grid is in touch selection mode: taps toggle photos into the
    /// selection. Entering snapshots the current selection; confirming keeps the new
    /// one; cancelling restores the snapshot.
    var isSelectionMode: Bool { selectionSnapshot != nil }

    /// Enters selection mode, remembering the selection to restore on cancel. A second
    /// enter while already in the mode keeps the original snapshot.
    func beginSelectionMode(current: LibrarySelectionModel) {
        guard selectionSnapshot == nil else { return }
        selectionSnapshot = current
    }

    /// Leaves selection mode and returns the snapshot to restore. The caller applies it
    /// through the selection authority (`AppViewModel.restoreLibrarySelection`) so the
    /// portable package and the visible window stay mirrored.
    func cancelSelectionMode() -> LibrarySelectionModel? {
        defer { selectionSnapshot = nil }
        return selectionSnapshot
    }

    /// Leaves selection mode keeping the selection as it now stands.
    func endSelectionMode() {
        selectionSnapshot = nil
    }
}
