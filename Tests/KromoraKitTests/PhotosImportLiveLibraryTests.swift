import XCTest
@testable import KromoraKit

/// Holds each transfer until the test releases it, so the Library can be observed mid-import.
@MainActor
private final class GatedPhotosImportProvider: PhotosImportProviding {
    var responses: [Int: Data] = [:]
    var released: Set<Int> = []
    private(set) var requested: [Int] = []

    func originalFilename(for selection: PhotosImportSelection) -> String? {
        "IMG_\(selection.ordinal).JPG"
    }

    func transferData(for selection: PhotosImportSelection) async throws -> Data? {
        requested.append(selection.ordinal)
        while !released.contains(selection.ordinal) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return responses[selection.ordinal]
    }
}

@MainActor
final class PhotosImportLiveLibraryTests: TempDirectoryTestCase {
    func testSkeletonsAppearAtStartAndEachPhotoPublishesBeforeTheBatchEnds() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let coordinator = viewModel.photosImportCoordinator
        let provider = try makeProvider(count: 3)

        coordinator.start(selections: selections(3), provider: provider)

        XCTAssertEqual(coordinator.pendingItems.map(\.name), ["IMG_0.JPG", "IMG_1.JPG", "IMG_2.JPG"])
        XCTAssertTrue(provider.requested.isEmpty)
        XCTAssertTrue(viewModel.collection.items.isEmpty)

        provider.released = [0]
        try await pollUntil("the first photo to replace its skeleton") {
            coordinator.pendingItems.map(\.ordinal) == [1, 2]
        }
        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["IMG_0.JPG"])
        XCTAssertTrue(coordinator.arrivedAssetIDs.contains(viewModel.collection.items[0].id))
        XCTAssertNil(viewModel.collection.selection.activeID, "nothing opens before the batch ends")
        XCTAssertNotNil(coordinator.progress)
        let firstItem = viewModel.collection.items[0]

        provider.released = [0, 1, 2]
        try await pollUntil("the import to finish") {
            coordinator.progress == nil && coordinator.pendingItems.isEmpty
                && viewModel.collection.items.count == 3
        }
        XCTAssertTrue(
            viewModel.collection.items.contains { $0 === firstItem },
            "the final refresh must keep cells already shown")
        try await pollUntil("the first photo to open") {
            viewModel.collection.selection.activeID == firstItem.id
        }
    }

    func testCancelKeepsCommittedPhotosAndClearsSkeletons() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let coordinator = viewModel.photosImportCoordinator
        let provider = try makeProvider(count: 3)
        provider.released = [0]

        coordinator.start(selections: selections(3), provider: provider)
        try await pollUntil("the first photo") {
            viewModel.collection.items.count == 1 && provider.requested.contains(1)
        }
        coordinator.cancel()

        XCTAssertTrue(coordinator.pendingItems.isEmpty)
        try await pollUntil("cancellation") { coordinator.progress == nil }
        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["IMG_0.JPG"])
        XCTAssertTrue(coordinator.pendingItems.isEmpty)
    }

    func testDuplicatesAndFailuresRemoveTheirSkeletons() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let coordinator = viewModel.photosImportCoordinator
        let provider = try makeProvider(count: 4)
        provider.responses[1] = provider.responses[0]
        provider.responses[2] = nil
        provider.released = [0, 1, 2]

        coordinator.start(selections: selections(4), provider: provider)
        try await pollUntil("only the unfinished skeleton") {
            coordinator.pendingItems.map(\.ordinal) == [3]
        }
        provider.released.insert(3)
        try await pollUntil("the import to finish") {
            coordinator.progress == nil && coordinator.pendingItems.isEmpty
        }
        XCTAssertEqual(viewModel.collection.items.count, 2)
    }

    func testSkeletonNamesItselfAsImporting() {
        XCTAssertEqual(
            LibraryImportSkeletonCell.accessibilityLabel(name: "IMG_1.JPG"), "Importing IMG_1.JPG")
    }

    private func selections(_ count: Int) -> [PhotosImportSelection] {
        (0..<count).map { PhotosImportSelection(ordinal: $0, localIdentifier: "live.\($0)") }
    }

    private func makeProvider(count: Int) throws -> GatedPhotosImportProvider {
        let provider = GatedPhotosImportProvider()
        for index in 0..<count {
            let url = try Fixtures.writeJPEG(
                width: 20 + index, height: 12, orientation: 1,
                named: "live-\(index).jpg", in: tempDirectory)
            provider.responses[index] = try Data(contentsOf: url)
        }
        return provider
    }
}
