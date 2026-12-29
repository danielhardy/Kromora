import XCTest

@testable import KromoraKit

/// KRMA-1470: the Library preview reads the photo's edit without opening an editing session.
@MainActor
final class LibraryPreviewPlanTests: TempDirectoryTestCase {
    private func makeViewModel(engine: FakeRenderEngine = FakeRenderEngine()) throws -> AppViewModel
    {
        let session = try PortableLibrarySession(
            at: tempDirectory.appendingPathComponent("Preview.kromoralibrary"), pageSize: 10)
        let url = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "one.jpg", in: tempDirectory)
        _ = try session.importURLs([url])
        return makeAppViewModel(engine: engine, portableLibrarySession: session)
    }

    func testPlanReadsTheSelectedPhotoWithoutOpeningIt() async throws {
        let viewModel = try makeViewModel()
        let id = try XCTUnwrap(viewModel.collection.items.first).id

        let plan = await viewModel.libraryPreviewPlan(for: id)

        XCTAssertEqual(plan?.document.isIdentity, true)
        XCTAssertEqual(plan?.resolvesLook, true)
        XCTAssertNil(viewModel.activeAssetID, "No editing session is started for a preview.")
    }

    func testRatingTheSameStarsAgainClearsThem() throws {
        let viewModel = try makeViewModel()
        let id = try XCTUnwrap(viewModel.collection.items.first).id

        viewModel.toggleLibraryRating(4, on: id)
        XCTAssertEqual(viewModel.collection.items.first?.asset.rating, 4)
        viewModel.toggleLibraryRating(4, on: id)
        XCTAssertEqual(viewModel.collection.items.first?.asset.rating, 0)
    }
}
