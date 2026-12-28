import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-519 scope items 2-3: grid and filmstrip consume a windowed page-backed data source keyed
/// by PortablePhotoAssetID, with LibraryQueryController as the single filter/sort/selection
/// authority and ImageCollection as a thin visible-window adapter.
@MainActor
final class LibraryWindowedBrowsingTests: TempDirectoryTestCase {
    private func makeSession(assetCount: Int = 5, pageSize: Int = 2) throws -> PortableLibrarySession {
        let packageURL = tempDirectory.appendingPathComponent("Windowed-\(UUID().uuidString).kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("WindowedIndex-\(UUID().uuidString)/LibraryIndex.store")
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL, pageSize: pageSize)
        var sources: [URL] = []
        for ordinal in 0..<assetCount {
            sources.append(try Fixtures.writeJPEG(
                width: 16 + ordinal * 2, height: 12 + ordinal * 2, orientation: 1,
                named: "windowed-\(ordinal).jpg", in: tempDirectory
            ))
        }
        let result = try session.importURLs(sources)
        XCTAssertEqual(result.imported.count, assetCount)
        let states: [(Int, PhotoFlag)] = [(5, .pick), (3, .none), (1, .reject), (4, .pick), (2, .none)]
        for (ordinal, imported) in result.imported.enumerated() {
            let (rating, flag) = states[ordinal % states.count]
            try session.updateLibraryState(for: imported.assetID, rating: rating, flag: flag)
        }
        return session
    }

    func testWindowedLaunchBoundsRetainedItems() throws {
        let session = try makeSession(assetCount: 5, pageSize: 2)
        var reads = 0
        session.assetRecordReadObserver = { _ in reads += 1 }
        let window = try session.browsingWindow(pageIndex: 0, query: .all)
        XCTAssertEqual(reads, 0, "window must not open records")
        XCTAssertEqual(window.totalCount, 5)
        XCTAssertEqual(window.pageSize, 2)
        XCTAssertEqual(window.assets.count, 2)

        let collection = makeTestCollection()
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: 0, pageSize: window.pageSize, query: .all
        )
        XCTAssertTrue(collection.isPortableWindowed)
        XCTAssertEqual(collection.items.count, 2)
        XCTAssertEqual(collection.portableTotalCount, 5)
        XCTAssertTrue(collection.portableHasMorePages)
    }

    func testWindowedPagesPreserveStableIdentity() throws {
        let session = try makeSession(assetCount: 5, pageSize: 2)
        session.assetRecordReadObserver = { _ in
            XCTFail("paging must stay on summaries")
        }
        let first = try session.browsingWindow(pageIndex: 0, query: .all)
        let second = try session.browsingWindow(pageIndex: 1, query: .all)
        let third = try session.browsingWindow(pageIndex: 2, query: .all)
        let firstIDs = Set(first.assets.map(\.id))
        let secondIDs = Set(second.assets.map(\.id))
        let thirdIDs = Set(third.assets.map(\.id))
        XCTAssertTrue(firstIDs.intersection(secondIDs).isEmpty)
        XCTAssertTrue(firstIDs.intersection(thirdIDs).isEmpty)
        XCTAssertTrue(secondIDs.intersection(thirdIDs).isEmpty)
        XCTAssertEqual(firstIDs.count + secondIDs.count + thirdIDs.count, 5)

        // Reloading the same page yields the same stable IDs.
        let firstAgain = try session.browsingWindow(pageIndex: 0, query: .all)
        XCTAssertEqual(Set(firstAgain.assets.map(\.id)), firstIDs)
    }

    func testAppendWindowPreservesSelectionAndIdentity() throws {
        let session = try makeSession(assetCount: 5, pageSize: 2)
        let window = try session.browsingWindow(pageIndex: 0, query: .all)
        let collection = makeTestCollection()
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: 0, pageSize: window.pageSize, query: .all
        )
        // Select the first window item through the single authority, mirror into the adapter.
        let firstID = try XCTUnwrap(session.page(at: 0).items.first?.assetID)
        session.select(firstID)
        collection.syncPortableSelection(
            selectedIDs: session.portableSelectedIDs, activeID: session.portableActiveID
        )
        XCTAssertEqual(collection.selection.activeID, collection.items.first?.id)

        let next = try session.browsingWindow(pageIndex: 1, query: .all)
        XCTAssertTrue(collection.appendPortableWindow(assets: next.assets, pageIndex: 1))
        XCTAssertEqual(collection.items.count, 4)
        // Stable identity: no duplicates, selection survives the append.
        XCTAssertEqual(Set(collection.items.map(\.id)).count, 4)
        XCTAssertEqual(collection.selection.activeID, collection.items.first?.id)
        XCTAssertEqual(collection.portablePageIndex, 1)
        XCTAssertTrue(collection.portableHasMorePages)
    }

    /// Review's previous and next controls read these: a loaded page is not the end of the
    /// library, and a photo the filter hides is not a neighbour.
    func testStepAvailabilityFollowsPagingAndTheFilteredOrdering() throws {
        let session = try makeSession(assetCount: 5, pageSize: 2)
        let window = try session.browsingWindow(pageIndex: 0, query: .all)
        let collection = makeTestCollection()
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: 0, pageSize: window.pageSize, query: .all
        )
        collection.select(at: 0)
        XCTAssertFalse(collection.hasPreviousSelection)
        XCTAssertTrue(collection.hasNextSelection)
        collection.select(at: 1)
        XCTAssertTrue(collection.hasPreviousSelection)
        XCTAssertTrue(collection.hasNextSelection, "more pages follow the loaded tail")

        for page in 1...2 {
            let next = try session.browsingWindow(pageIndex: page, query: .all)
            XCTAssertTrue(collection.appendPortableWindow(assets: next.assets, pageIndex: page))
        }
        collection.select(at: 4)
        XCTAssertFalse(collection.hasNextSelection)

        collection.setFilter(LibraryFilter(flag: .picks))
        let visible = collection.filteredIndices
        XCTAssertEqual(visible.count, 2)
        let filmstripIndices = collection.thumbnailEntries.compactMap {
            collection.resolvedItem(for: $0)?.index
        }
        XCTAssertEqual(filmstripIndices, visible, "The filmstrip uses the filtered page order")
        collection.select(at: try XCTUnwrap(filmstripIndices.first))
        collection.selectNext()
        XCTAssertEqual(collection.selectedIndex, filmstripIndices.last)
        collection.selectPrevious()
        XCTAssertEqual(collection.selectedIndex, filmstripIndices.first)
        let last = try XCTUnwrap(visible.last)
        collection.select(at: last)
        XCTAssertFalse(collection.hasNextSelection, "filtered-out photos are not neighbours")
        XCTAssertEqual(collection.hasPreviousSelection, visible.count > 1)
    }

    func testPortableFilterSortWithoutMaterialization() throws {
        let session = try makeSession(assetCount: 5, pageSize: 10)
        var reads = 0
        session.assetRecordReadObserver = { _ in reads += 1 }
        let query = LibraryQuery(
            filter: LibraryFilter(flag: .all, rating: .minimum(3)),
            sort: LibraryQuerySort(key: .rating, direction: .descending)
        )
        let window = try session.browsingWindow(pageIndex: 0, query: query)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(window.assets.map(\.rating), [5, 4, 3])
        XCTAssertEqual(window.totalCount, 3)

        let collection = makeTestCollection()
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: 0, pageSize: window.pageSize, query: query
        )
        XCTAssertEqual(collection.items.count, 3)
        XCTAssertEqual(collection.portableQuery.filter, query.filter)
    }

    func testSingleSelectionAuthority() throws {
        let session = try makeSession(assetCount: 3, pageSize: 10)
        let window = try session.browsingWindow(pageIndex: 0, query: .all)
        let collection = makeTestCollection()
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: 0, pageSize: window.pageSize, query: .all
        )
        // Authority starts empty; mirror keeps adapter empty too.
        collection.syncPortableSelection(
            selectedIDs: session.portableSelectedIDs, activeID: session.portableActiveID
        )
        XCTAssertTrue(collection.selection.isEmpty)

        // Select via the controller (keyboard/culling/open path), mirror to the adapter.
        let target = try XCTUnwrap(session.page(at: 0).items.first?.assetID)
        session.select(target)
        collection.syncPortableSelection(
            selectedIDs: session.portableSelectedIDs, activeID: session.portableActiveID
        )
        XCTAssertEqual(
            collection.selection.activeID?.raw, "portable:\(target.raw)"
        )
        XCTAssertEqual(session.portableActiveID, target)

        // Toggle via the controller clears both.
        session.togglePortableSelection(target)
        collection.syncPortableSelection(
            selectedIDs: session.portableSelectedIDs, activeID: session.portableActiveID
        )
        XCTAssertTrue(collection.selection.isEmpty)
        XCTAssertNil(session.portableActiveID)
    }

    func testGridKeyboardStepsThroughSingleAuthority() throws {
        let packageURL = tempDirectory.appendingPathComponent(
            "GridKeyboard-\(UUID().uuidString).kromoralibrary"
        )
        let seed = try PortableLibrarySession(at: packageURL)
        var sources: [URL] = []
        for ordinal in 0..<3 {
            sources.append(try Fixtures.writeJPEG(
                width: 20 + ordinal * 2, height: 14, orientation: 1,
                named: "gridkey-\(ordinal).jpg", in: tempDirectory
            ))
        }
        let result = try seed.importURLs(sources)
        XCTAssertEqual(result.imported.count, 3)
        // The view model opens its own session; release the seeding lease first.
        try seed.lease.release()

        let viewModel = makeAppViewModel(portablePackageURL: packageURL)
        XCTAssertTrue(viewModel.collection.isPortableWindowed)
        XCTAssertEqual(viewModel.collection.items.count, 3)

        // Grid stepping moves the controller authority without opening the asset.
        viewModel.selectNextPortableInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 1)
        XCTAssertTrue(viewModel.navigation.isGrid)
        var activeID = try XCTUnwrap(viewModel.portableLibrary?.portableActiveID)
        XCTAssertEqual(viewModel.collection.items[1].id.raw, "portable:\(activeID.raw)")
        XCTAssertEqual(viewModel.collection.selection.activeID, viewModel.collection.items[1].id)

        viewModel.selectNextPortableInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 2)
        // Clamped at the tail of the single window; no wraparound, no open.
        viewModel.selectNextPortableInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 2)
        XCTAssertTrue(viewModel.navigation.isGrid)

        viewModel.selectPreviousPortableInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 1)
        activeID = try XCTUnwrap(viewModel.portableLibrary?.portableActiveID)
        XCTAssertEqual(viewModel.collection.items[1].id.raw, "portable:\(activeID.raw)")
    }

    func testGridVerticalKeyboardStepsByColumnCountAndStopsAtRowEdges() throws {
        let packageURL = tempDirectory.appendingPathComponent(
            "GridVertical-\(UUID().uuidString).kromoralibrary"
        )
        let seed = try PortableLibrarySession(at: packageURL)
        var sources: [URL] = []
        for ordinal in 0..<5 {
            sources.append(try Fixtures.writeJPEG(
                width: 20 + ordinal * 2, height: 14, orientation: 1,
                named: "gridvert-\(ordinal).jpg", in: tempDirectory
            ))
        }
        XCTAssertEqual(try seed.importURLs(sources).imported.count, 5)
        try seed.lease.release()

        let viewModel = makeAppViewModel(portablePackageURL: packageURL)
        XCTAssertEqual(viewModel.collection.items.count, 5)
        viewModel.collection.libraryGridColumns = 2

        // Up from the first row stays put.
        viewModel.selectPortableRowAboveInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 0)

        viewModel.selectPortableRowBelowInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 2)
        viewModel.selectPortableRowBelowInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 4)
        // The last row is the bottom edge.
        viewModel.selectPortableRowBelowInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 4)
        viewModel.selectPortableRowAboveInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 2)

        // A short last row clamps to its final item when a row exists below.
        viewModel.selectNextPortableInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 3)
        viewModel.selectPortableRowBelowInGrid()
        XCTAssertEqual(viewModel.collection.selectedIndex, 4)
        XCTAssertTrue(viewModel.navigation.isGrid)
    }
}
