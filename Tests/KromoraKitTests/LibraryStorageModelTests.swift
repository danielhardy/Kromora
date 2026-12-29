import XCTest

@testable import KromoraKit

/// The logic behind the Libraries and storage screens and the Photos-denied explanation, with the
/// registry, the preview cache and Photos access injected.
@MainActor
final class LibraryStorageModelTests: XCTestCase {
    private var root: URL!
    private var caches: URL!
    private var registry: LocalLibraryRegistry!
    private var launch: AppLaunch!

    override func setUp() async throws {
        try await super.setUp()
        root = try Fixtures.makeTempDirectory("LibraryStorageModelTests")
        caches = root.appendingPathComponent("caches", isDirectory: true)
        registry = LocalLibraryRegistry(rootURL: root.appendingPathComponent("libraries"))
        let defaults = UserDefaults(suiteName: "LibraryStorageModelTests-\(UUID().uuidString)")!
        launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            native: .platform, instanceRegistry: registry)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func makeModel() -> LibraryStorageModel {
        LibraryStorageModel(launch: launch, cachesRoot: caches, availableCapacity: { 1_000 })
    }

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
    }

    func testClearingThePreviewCacheLeavesTheLibraryPackage() async throws {
        let entry = try registry.createInstance(displayName: "Trip")
        let original = registry.managedPackageURL(for: entry).appendingPathComponent("original.raw")
        try write(64, to: original)
        try write(32, to: caches.appendingPathComponent("previews/a.bin"))
        let model = makeModel()

        await model.refresh()
        XCTAssertEqual(model.previewCacheBytes, 32)
        XCTAssertEqual(model.availableBytes, 1_000)
        XCTAssertGreaterThanOrEqual(model.bytes(of: entry), 64)

        await model.clearPreviewCache()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.previewCacheBytes, 0)
        XCTAssertEqual(try Data(contentsOf: original).count, 64)

        // Clearing an already empty cache is not an error.
        await model.clearPreviewCache()
        XCTAssertNil(model.errorMessage)
    }

    func testDeletingRemovesOnlyALibraryThatIsNotOpen() async throws {
        let open = try registry.createInstance(displayName: "Open")
        let other = try registry.createInstance(displayName: "Other")
        _ = try registry.setActiveInstance(open.instanceID)
        let model = makeModel()
        await model.refresh()

        XCTAssertFalse(model.canDelete(open))
        XCTAssertTrue(model.canDelete(other))

        await model.delete(open.instanceID)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.entries.count, 2)

        model.errorMessage = nil
        await model.delete(other.instanceID)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.entries.map(\.instanceID), [open.instanceID])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: registry.managedPackageURL(for: other).path))
    }

    func testDeletionWarningSaysWhatIsLost() throws {
        let entry = try registry.createInstance(displayName: "Trip")
        XCTAssertEqual(LibraryStorageList.deleteTitle(of: entry), "Delete “Trip”?")
        let message = LibraryStorageList.deleteMessage(deviceName: "iPhone")
        for word in ["photos", "originals", "edits", "permanently", "iPhone", "Export"] {
            XCTAssertTrue(message.contains(word), word)
        }
    }

    func testDeniedPhotosAccessHoldsTheSelectionUntilARetrySucceeds() async throws {
        let review = PhotosImportReviewCoordinator()
        let provider = AccessPhotosProvider()
        let selections = [PhotosImportSelection(ordinal: 0, localIdentifier: "a")]

        await review.beginRequiringAccess(selections: selections, provider: provider)
        XCTAssertTrue(review.isAccessDenied)
        XCTAssertFalse(review.isPresented, "Nothing can be read, so there is nothing to review.")

        await review.retryDeniedRequest()
        XCTAssertTrue(review.isAccessDenied)

        provider.isAccessDenied = false
        await review.retryDeniedRequest()
        XCTAssertFalse(review.isAccessDenied)
        XCTAssertTrue(review.isPresented)
        XCTAssertEqual(review.items.count, 1)
        XCTAssertEqual(provider.requests, 3)
    }

    func testDismissingDeniedAccessForgetsTheSelection() async {
        let review = PhotosImportReviewCoordinator()
        let provider = AccessPhotosProvider()
        await review.beginRequiringAccess(
            selections: [PhotosImportSelection(ordinal: 0, localIdentifier: "a")],
            provider: provider)

        review.dismissAccessDenied()
        provider.isAccessDenied = false
        await review.retryDeniedRequest()

        XCTAssertFalse(review.isAccessDenied)
        XCTAssertFalse(review.isPresented)
    }

    func testEmptyLibraryCopyNamesTheSampleCount() {
        XCTAssertEqual(EmptyLibraryContents.samplesTitle, "Try 3 sample photos")
    }
}

@MainActor
private final class AccessPhotosProvider: PhotosImportProviding {
    var isAccessDenied = true
    private(set) var requests = 0

    func prepareForNaming() async { requests += 1 }
    func originalFilename(for selection: PhotosImportSelection) -> String? { "IMG_1.HEIC" }
    func transferData(for selection: PhotosImportSelection) async throws -> Data? { nil }
}
