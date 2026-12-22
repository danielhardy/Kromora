import SwiftUI
import XCTest

@testable import KromoraKit

/// The iPhone and iPad Library shell state (KRMA-1310, P2-06). The shell view itself is
/// iOS-only and is exercised on the simulators; this covers the navigation state the
/// shell and the shared grid agree on: quick-filter collections, the compact column,
/// and the touch selection-mode snapshot used for cancellation.
@MainActor
final class LibraryShellStateTests: XCTestCase {
    func testTheShellOpensOnTheLibraryItselfAtACompactWidth() {
        let state = LibraryShellState()
        XCTAssertEqual(state.selection, .allPhotos)
        XCTAssertEqual(
            state.compactColumn, .detail,
            "A compact width opens on the Library, not the collection list.")
    }

    func testEveryCollectionHasADistinctTitleSymbolAndFlagFilter() {
        let collections = LibraryShellState.Collection.allCases
        XCTAssertEqual(collections.map(\.title), ["All Photos", "Picks", "Rejected"])
        XCTAssertEqual(Set(collections.map(\.symbol)).count, collections.count)
        XCTAssertEqual(Set(collections.map(\.id)).count, collections.count)
        XCTAssertEqual(
            collections.map(\.flagFilter), [.all, .picks, .rejected],
            "Each sidebar collection is exactly one flag filter value.")
    }

    func testFlagFilterRoundTripsToItsCollection() {
        for collection in LibraryShellState.Collection.allCases {
            XCTAssertEqual(
                LibraryShellState.Collection(flagFilter: collection.flagFilter), collection)
        }
        XCTAssertNil(
            LibraryShellState.Collection(flagFilter: .unflagged),
            "Unflagged has no sidebar collection; the sidebar shows no selection for it.")
    }

    func testApplyingACollectionReplacesOnlyTheFlag() {
        var filter = LibraryFilter()
        filter.rating = .minimum(3)
        let applied = LibraryShellState.Collection.picks.applying(to: filter)
        XCTAssertEqual(applied.flag, .picks)
        XCTAssertEqual(applied.rating, .minimum(3), "Rating survives a collection change.")
    }

    func testSelectionAndColumnChangeIndependentlyOfAnyLibrary() {
        let state = LibraryShellState()
        state.selection = .picks
        state.compactColumn = .sidebar
        XCTAssertEqual(state.selection, .picks)
        XCTAssertEqual(state.compactColumn, .sidebar)
        state.selection = nil
        XCTAssertNil(
            state.selection, "Deselecting is a layout change; the detail falls back to All Photos.")
    }

    /// Selection cancellation, at the state level the simulator UI test drives: entering
    /// the mode snapshots the selection, toggling photos changes the live selection, and
    /// Cancel hands the snapshot back unchanged so the shell can restore it by stable ID.
    func testSelectionModeCancelReturnsTheEntrySnapshot() {
        let state = LibraryShellState()
        let first = PhotoAssetID(rawValue: "portable:11111111-1111-1111-1111-111111111111")
        let second = PhotoAssetID(rawValue: "portable:22222222-2222-2222-2222-222222222222")
        let ordered = [first, second]
        var selection = LibrarySelectionModel()
        selection.click(first, in: ordered)

        state.beginSelectionMode(current: selection)
        XCTAssertTrue(state.isSelectionMode)

        var toggled = selection
        toggled.click(second, in: ordered, modifiers: [.command])
        XCTAssertEqual(toggled.selectedIDs, [first, second])

        let restored = state.cancelSelectionMode()
        XCTAssertEqual(restored, selection, "Cancel restores the selection as it was on entry.")
        XCTAssertFalse(state.isSelectionMode)
        XCTAssertNil(state.cancelSelectionMode(), "A second cancel has nothing to restore.")
    }

    func testSelectionModeDoneKeepsTheNewSelectionAndReentryResnapshots() {
        let state = LibraryShellState()
        let first = PhotoAssetID(rawValue: "portable:11111111-1111-1111-1111-111111111111")
        var selection = LibrarySelectionModel()
        selection.click(first, in: [first])

        state.beginSelectionMode(current: selection)
        // Re-entering while already in the mode must not overwrite the entry snapshot.
        state.beginSelectionMode(current: LibrarySelectionModel())
        XCTAssertEqual(state.selectionSnapshot, selection)

        state.endSelectionMode()
        XCTAssertNil(state.selectionSnapshot)
        XCTAssertFalse(state.isSelectionMode)
    }

    /// The shell state alone never opens a library: only `AppLaunch.open()` builds the
    /// composition root and starts a package open, and the mobile scene calls it on mount.
    func testConstructingTheSharedLaunchOpensNoLibrary() throws {
        let suiteName = "LibraryShellStateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let directory = try Fixtures.makeTempDirectory("LibraryShellStateTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let settings = KromoraSettings(preferences: defaults, userLookFolderURL: directory)
        let launch = AppLaunch(settings: settings, native: .unavailable)
        XCTAssertNil(launch.viewModel)
        _ = LibraryShellState()
        XCTAssertNil(
            launch.viewModel, "Only open() builds the composition root and starts a library open.")
    }
}
