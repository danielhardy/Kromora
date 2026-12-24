import XCTest

@testable import KromoraKit

/// P2-06 (KRMA-1325): the adaptive Library browsing contract the iPhone/iPad shell
/// shares with the Mac grid -- stable filters/search/order over stable asset IDs, the
/// scroll anchor across widths (rotation and iPad resizing re-pack the grid), and the
/// accessible labels a touch cell speaks. These run in the portable bundle, so the same
/// checks execute on the macOS host and on the iOS simulators; the shell UI itself is
/// covered by the mobile UI smoke tests.
final class MobileLibraryBrowsingTests: XCTestCase {

    private func assetIDs(_ count: Int) -> [PhotoAssetID] {
        (0..<count).map {
            PhotoAssetID(
                rawValue: "portable:00000000-0000-0000-0000-\(String(format: "%012d", $0))")
        }
    }

    private func thumbnailEntries(_ ids: [PhotoAssetID]) -> [ImageCollection.ThumbnailEntry] {
        ids.enumerated().map {
            ImageCollection.ThumbnailEntry(id: $0.element, itemIndex: $0.offset)
        }
    }

    // MARK: - Scroll anchor across rotation / resize

    /// The return scroll anchor: anchored to a photo's stable ID, the same photo stays in
    /// the visible window at every width, and its row resolves to the row containing it.
    func testScrollAnchorKeepsTheSamePhotoInViewAtEveryWidth() {
        let layout = LibraryGridLayout()
        let ids = assetIDs(1_000)
        let anchorIndex = 37
        let anchorID = ids[anchorIndex]
        for width in [320.0, 390.0, 744.0, 834.0, 1_024.0, 1_366.0] {
            let metrics = layout.metrics(for: width)
            let pitch = layout.rowHeight(for: metrics) + layout.spacing
            let row = layout.row(containingItemIndex: anchorIndex, columns: metrics.columns)
            // The offset the grid derives from the anchored row (half a row past the
            // boundary, as visibleThumbnailIDs computes it).
            let offset = 16 + (Double(row) + 0.5) * pitch
            let visible = layout.visibleIndices(
                itemCount: ids.count, width: width, viewportHeight: 800,
                scrollOffset: offset, contentOrigin: 16)
            XCTAssertTrue(
                visible.contains(anchorIndex),
                "width \(width): anchored photo must stay in the admitted window")
            XCTAssertTrue(visible.map { ids[$0] }.contains(anchorID), "width \(width)")
            // The anchored row's model is rooted at its first photo and contains the anchor.
            let rows = LibraryGridRowModel.rows(
                in: row..<(row + 1), itemCount: ids.count, columns: metrics.columns,
                entries: thumbnailEntries(ids))
            XCTAssertEqual(rows.count, 1, "width \(width)")
            XCTAssertEqual(rows.first?.id.firstAsset, ids[row * metrics.columns])
            XCTAssertTrue(rows.first?.indices.contains(anchorIndex) == true, "width \(width)")
        }
    }

    func testRowContainingItemIndexStaysWithinTheItemRange() {
        let layout = LibraryGridLayout()
        XCTAssertEqual(layout.row(containingItemIndex: 0, columns: 3), 0)
        XCTAssertEqual(layout.row(containingItemIndex: 5, columns: 3), 1)
        XCTAssertEqual(layout.row(containingItemIndex: 37, columns: 1), 37)
        XCTAssertEqual(
            layout.row(containingItemIndex: 37, columns: 0), 0,
            "Degenerate columns never divide by zero.")
    }

    /// Row identity is the first photo's stable ID plus the column count: inserting or
    /// removing photos elsewhere does not rebuild a row, and the anchor photo's row keeps
    /// its identity across a column change apart from the count itself.
    /// A remount restores the persisted photo's row, waits while entries are still empty,
    /// and treats a missing ID as stale only after the library has published photos.
    func testPersistedAnchorResolvesToItsRowAndClearsOnlyWhenStale() {
        let layout = LibraryGridLayout()
        let ids = assetIDs(100)
        let entries = thumbnailEntries(ids)
        let persisted = ids[37]
        XCTAssertEqual(
            LibraryGridScrollAnchor.resolvedID(current: nil, persistedRaw: persisted.raw),
            persisted)
        XCTAssertNil(LibraryGridScrollAnchor.resolvedID(current: nil, persistedRaw: ""))
        XCTAssertEqual(
            LibraryGridScrollAnchor.rowID(
                for: persisted, entries: entries, columns: 3, layout: layout)?.firstAsset,
            ids[36])
        XCTAssertNil(
            LibraryGridScrollAnchor.rowID(
                for: persisted, entries: [], columns: 3, layout: layout))
        XCTAssertFalse(
            LibraryGridScrollAnchor.shouldClearMissingAnchor(persisted, entryIDs: []),
            "an unloaded library must keep the saved photo until entries arrive")
        XCTAssertFalse(
            LibraryGridScrollAnchor.shouldClearMissingAnchor(persisted, entryIDs: ids))
        XCTAssertTrue(
            LibraryGridScrollAnchor.shouldClearMissingAnchor(
                persisted, entryIDs: Array(ids.prefix(10))),
            "a filter or library change that drops the photo falls back to row 0")
    }

    func testRowIdentityIsStableByFirstAssetID() {
        let ids = assetIDs(100)
        let entries = thumbnailEntries(ids)
        let portrait = LibraryGridRowModel.rows(
            in: 12..<13, itemCount: ids.count, columns: 3, entries: entries)
        let landscape = LibraryGridRowModel.rows(
            in: 6..<7, itemCount: ids.count, columns: 6, entries: entries)
        XCTAssertEqual(portrait.first?.indices.first, 36)
        XCTAssertEqual(landscape.first?.indices.first, 36)
        XCTAssertEqual(
            portrait.first?.id.firstAsset, landscape.first?.id.firstAsset,
            "The same first photo roots the anchored row at both column counts.")
        XCTAssertEqual(portrait.first?.id.firstAsset, ids[36])
    }

    // MARK: - Filters, search, order over stable IDs

    /// A sidebar collection change replaces only the flag dimension: rating, search text,
    /// and sort order survive, and clearing filters keeps the sort (the shared query rules
    /// the mobile header and sidebar both drive).
    func testCollectionChangePreservesSearchRatingAndOrder() {
        var query = LibraryQuery(
            filter: LibraryFilter(flag: .all, rating: .minimum(2)),
            searchText: "  harbor  ",
            sort: .captureDateDescending,
            facets: .none)
        query.filter = LibraryShellState.Collection.picks.applying(to: query.filter)
        XCTAssertEqual(query.searchText, "harbor", "Search text is trimmed once, on the query.")
        XCTAssertEqual(query.filter.rating, .minimum(2))
        XCTAssertEqual(query.sort, .captureDateDescending)
        let cleared = query.clearingFilters()
        XCTAssertEqual(cleared.sort, .captureDateDescending, "Clearing filters keeps the order.")
        XCTAssertNil(cleared.searchText)
        XCTAssertEqual(cleared.filter, .all)
    }

    /// Search and sort presets the mobile toolbar offers are the query's own values, so
    /// the shell's Sort menu and Search field drive the same authority as the Mac query.
    func testMobileSortPresetsAreStableQueryValues() {
        XCTAssertEqual(LibraryQuerySort.displayNameAscending.key, .displayName)
        XCTAssertEqual(LibraryQuerySort.captureDateDescending.direction, .descending)
        XCTAssertEqual(LibraryQuerySort.ratingDescending.key, .rating)
        let newestFirst = LibraryQuerySort(key: .captureDate, direction: .descending)
        XCTAssertNotEqual(newestFirst, LibraryQuerySort.displayNameAscending)
    }

    /// Selection survives a filter change by stable ID: a selected photo hidden by the
    /// new filter is narrowed out, and one still matching stays selected with the same ID.
    @MainActor
    func testSelectionIsTrackedByStableIDAcrossCollectionChanges() {
        let ids = assetIDs(3)
        var selection = LibrarySelectionModel()
        selection.click(ids[1], in: ids)
        // Picks collection: only the middle photo is a pick, so it alone survives.
        selection.reconcile(with: [ids[1]])
        XCTAssertEqual(selection.selectedIDs, [ids[1]])
        XCTAssertEqual(selection.activeID, ids[1])
        selection.reconcile(with: [ids[0], ids[2]])
        XCTAssertEqual(selection.selectedIDs, [], "Hidden selections narrow out, by ID.")
        XCTAssertNil(selection.activeID, "No surviving selection means no active photo.")
    }

    // MARK: - Accessible labels

    @MainActor
    func testCellAccessibilityLabelSpeaksNameRatingFlagAndSelection() {
        let label = LibraryGridCell.accessibilityLabel(
            displayName: "harbor.jpg", rating: 4, flag: .pick,
            isSelected: false, isActive: true, isSelectionMode: false)
        XCTAssertEqual(label, "harbor.jpg, rated 4 of 5, picked, current photo")

        let rejected = LibraryGridCell.accessibilityLabel(
            displayName: "blur.jpg", rating: 0, flag: .reject,
            isSelected: true, isActive: false, isSelectionMode: true)
        XCTAssertEqual(rejected, "blur.jpg, rejected, selected, tap to deselect")

        let plain = LibraryGridCell.accessibilityLabel(
            displayName: "dunes.jpg", rating: 0, flag: .none,
            isSelected: false, isActive: false, isSelectionMode: true)
        XCTAssertEqual(plain, "dunes.jpg, tap to select")

        let multiSelect = LibraryGridCell.accessibilityLabel(
            displayName: "dunes.jpg", rating: 2, flag: .none,
            isSelected: false, isActive: false, isSelectionMode: false)
        XCTAssertEqual(multiSelect, "dunes.jpg, rated 2 of 5")
    }
}
