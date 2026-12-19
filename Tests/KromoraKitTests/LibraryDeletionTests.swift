import XCTest

@testable import KromoraKit

@MainActor
final class LibraryDeletionTests: TempDirectoryTestCase {
    func testCancellationLeavesSelectionAndSourceUntouched() async throws {
        let defaults = makeTestUserDefaults()
        let sourceFolder = tempDirectory.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "keep.jpg", in: sourceFolder
        )
        let viewModel = makeAppViewModel(
            preferences: defaults,
            libraryFolderURL: tempDirectory.appendingPathComponent("managed", isDirectory: true)
        )
        viewModel.collection.loadFromFolder(sourceFolder)
        await viewModel.collection.scanCompletion()
        XCTAssertTrue(viewModel.navigate(to: .grid))

        viewModel.requestDeleteSelectedLibraryItems()
        XCTAssertNotNil(viewModel.libraryDeletionConfirmation)
        viewModel.libraryDeletionConfirmation = nil

        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testReferencedDeletionRetainsImmutableEditsAcrossCollectionRescan() async throws {
        let defaults = makeTestUserDefaults()
        let sourceFolder = tempDirectory.appendingPathComponent("source", isDirectory: true)
        let managedFolder = tempDirectory.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "referenced.jpg", in: sourceFolder
        )
        let editFixture = makeEditPackageFixture()
        let store = editFixture.store()
        let viewModel = makeAppViewModel(
            editStore: store,
            preferences: defaults,
            libraryFolderURL: managedFolder,
            photoAnalysisCoordinator: PhotoAnalysisCoordinator(
                engine: FakeRenderEngine(),
                maskStore: MaskStore(directory: tempDirectory.appendingPathComponent("masks")),
                cache: PhotoAnalysisCache(
                    directory: tempDirectory.appendingPathComponent("analysis")
                )
            )
        )
        viewModel.collection.loadFromFolder(sourceFolder)
        await viewModel.collection.scanCompletion()
        let item = try XCTUnwrap(viewModel.collection.items.first)
        try editFixture.register(item)
        try await store.save(
            EditDocument(adjustments: [.exposure(ev: 0.5)]),
            for: EditSourceReference(assetID: item.id, url: source)
        )

        let result = await viewModel.deleteSelectedLibraryItems()
        XCTAssertEqual(result.deletedIDs, [item.id])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(viewModel.collection.items.isEmpty)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.path), "external originals survive"
        )
        let storedAfterDelete = await store.load(
            for: EditSourceReference(assetID: item.id, url: source)
        )
        XCTAssertTrue(storedAfterDelete.found, "immutable package revisions remain recoverable")
        XCTAssertEqual(storedAfterDelete.document.adjustments, [.exposure(ev: 0.5)])

        let relaunchedCollection = ImageCollection()
        relaunchedCollection.loadFromFolder(sourceFolder)
        await relaunchedCollection.scanCompletion()
        XCTAssertEqual(
            relaunchedCollection.items.count, 1, "folder projections do not own package membership")
        await relaunchedCollection.shutdown()
    }

    func testMultiSelectionDeletesOnlyTheSelectedPhotos() async throws {
        let defaults = makeTestUserDefaults()
        let sourceFolder = tempDirectory.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let first = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "first.jpg", in: sourceFolder
        )
        let second = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "second.jpg", in: sourceFolder
        )
        try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "untouched.jpg", in: sourceFolder
        )
        let viewModel = makeAppViewModel(
            preferences: defaults,
            libraryFolderURL: tempDirectory.appendingPathComponent("managed", isDirectory: true),
            photoAnalysisCoordinator: PhotoAnalysisCoordinator(
                engine: FakeRenderEngine(),
                maskStore: MaskStore(directory: tempDirectory.appendingPathComponent("masks")),
                cache: PhotoAnalysisCache(
                    directory: tempDirectory.appendingPathComponent("analysis")
                )
            )
        )
        viewModel.collection.loadFromFolder(sourceFolder)
        await viewModel.collection.scanCompletion()
        let firstIndex = try XCTUnwrap(viewModel.collection.items.firstIndex { $0.url == first })
        let secondIndex = try XCTUnwrap(viewModel.collection.items.firstIndex { $0.url == second })
        viewModel.collection.select(at: firstIndex)
        viewModel.collection.select(at: secondIndex, modifiers: [.command])
        let deletedIDs = Set(viewModel.collection.deletionCandidates.map(\.id))

        let result = await viewModel.deleteSelectedLibraryItems()
        XCTAssertEqual(Set(result.deletedIDs), deletedIDs)
        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["untouched"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testManagedCopyIsMovedOutOfLibraryWhileExternalSourceSurvives() async throws {
        let viewModel = makeAppViewModel(
            libraryFolderURL: tempDirectory.appendingPathComponent("managed", isDirectory: true),
            photoAnalysisCoordinator: PhotoAnalysisCoordinator(
                engine: FakeRenderEngine(),
                maskStore: MaskStore(directory: tempDirectory.appendingPathComponent("masks")),
                cache: PhotoAnalysisCache(
                    directory: tempDirectory.appendingPathComponent("analysis")
                )
            )
        )
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "managed-source.jpg", in: tempDirectory
        )
        let library = try XCTUnwrap(viewModel.portableLibrary)
        _ = try library.importURLs([source])
        viewModel.collection.loadPortableAssets(try library.materializedAssets())
        viewModel.collection.select(at: 0)
        let importedID = try XCTUnwrap(viewModel.collection.items.first?.id)
        let managedURL = try XCTUnwrap(
            viewModel.collection.items.first(where: { $0.id == importedID })?.url
        )
        XCTAssertEqual(
            viewModel.collection.sourceKind(for: viewModel.collection.items[0]), .managed
        )

        let result = await viewModel.deleteSelectedLibraryItems()
        XCTAssertEqual(result.deletedIDs, [importedID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: managedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    /// The package and its disposable index must both stay under the fixture root. The index once
    /// defaulted to the user's Application Support folder, so these tests wrote outside their root
    /// and failed outright wherever that folder was unavailable.
    func testPackageAndIndexStayInsideFixtureRoot() async throws {
        let viewModel = makeAppViewModel()
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "projected.jpg", in: tempDirectory
        )
        let library = try XCTUnwrap(viewModel.portableLibrary)
        _ = try library.importURLs([source])
        viewModel.collection.loadPortableAssets(try library.materializedAssets())
        viewModel.collection.select(at: 0)
        let fixtureRoot = tempDirectory.standardizedFileURL.path + "/"
        XCTAssertTrue(library.rootURL.standardizedFileURL.path.hasPrefix(fixtureRoot))
        XCTAssertTrue(library.indexURL.standardizedFileURL.path.hasPrefix(fixtureRoot))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.indexURL.path))

        let result = await viewModel.deleteSelectedLibraryItems()
        XCTAssertEqual(result.deletedIDs.count, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.indexURL.path))
    }

    func testPersistenceFailureLeavesTheReferencedItemAndOriginalIntact() async throws {
        let defaults = makeTestUserDefaults()
        let sourceFolder = tempDirectory.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "blocked.jpg", in: sourceFolder
        )
        let id = PhotoAssetID.file(source)
        let reference = EditSourceReference(assetID: id, url: source)
        let editFixture = makeEditPackageFixture()
        try editFixture.register(reference)
        let initialStore = editFixture.store()
        try await initialStore.save(
            EditDocument(adjustments: [.exposure(ev: 0.2)]),
            for: reference
        )
        let failingStore = editFixture.store(failuresBeforeSuccess: 1)
        let viewModel = makeAppViewModel(
            editStore: failingStore,
            preferences: defaults,
            libraryFolderURL: tempDirectory.appendingPathComponent("managed", isDirectory: true),
            photoAnalysisCoordinator: PhotoAnalysisCoordinator(
                engine: FakeRenderEngine(),
                maskStore: MaskStore(directory: tempDirectory.appendingPathComponent("masks")),
                cache: PhotoAnalysisCache(
                    directory: tempDirectory.appendingPathComponent("analysis")
                )
            )
        )
        viewModel.collection.loadFromFolder(sourceFolder)
        await viewModel.collection.scanCompletion()
        viewModel.openImage(url: source)
        // Opening yields once before the new source session begins; edit only after it installs.
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceURL != source {
            guard Date() < deadline else {
                throw TestSynchronizationError.timedOut(
                    "the opened source", "published state did not settle")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.8)] }

        let result = await viewModel.deleteSelectedLibraryItems()
        XCTAssertTrue(result.deletedIDs.isEmpty)
        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertNotNil(viewModel.errorMessage)
    }
}
