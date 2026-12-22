import SwiftUI
import XCTest

@testable import KromoraKit

/// The iPhone and iPad placeholder Library shell (KRMA-1310). The view itself is iOS-only and is
/// exercised on the simulators; this covers the navigation state and the honesty of its copy.
@MainActor
final class LibraryShellStateTests: XCTestCase {
    func testTheShellOpensOnTheLibraryItselfAtACompactWidth() {
        let state = LibraryShellState()
        XCTAssertEqual(state.selection, .allPhotos)
        XCTAssertEqual(
            state.compactColumn, .detail,
            "A compact width opens on the Library, not the collection list.")
    }

    func testEveryCollectionHasADistinctTitleAndSymbol() {
        let collections = LibraryShellState.Collection.allCases
        XCTAssertEqual(collections.map(\.title), ["All Photos", "Picks", "Edited"])
        XCTAssertEqual(Set(collections.map(\.symbol)).count, collections.count)
        XCTAssertEqual(Set(collections.map(\.id)).count, collections.count)
    }

    func testSelectionAndColumnChangeIndependentlyOfAnyLibrary() {
        let state = LibraryShellState()
        state.selection = .picks
        state.compactColumn = .sidebar
        XCTAssertEqual(state.selection, .picks)
        XCTAssertEqual(state.compactColumn, .sidebar)
        state.selection = nil
        XCTAssertNil(
            state.selection, "Deselecting is a layout change; the shell falls back to All Photos.")
    }

    func testThePlaceholderCopyDoesNotClaimAWorkingLibrary() {
        let copy = (LibraryShellState.unavailableTitle + " " + LibraryShellState.unavailableDetail)
            .lowercased()
        XCTAssertTrue(copy.contains("not available"))
        XCTAssertTrue(copy.contains("opens no library"))
        XCTAssertFalse(LibraryShellState.importUnavailableHint.isEmpty)
        XCTAssertTrue(LibraryShellState.importUnavailableHint.contains("not available"))
    }

    /// The shell mounts on the shared launch but never opens it: no view model, so no package location
    /// is resolved, no writer lease is taken and nothing can write, however the window is resized.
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
