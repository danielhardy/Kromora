import XCTest
import os
@testable import KromoraKit

private extension URL {
    /// The compatibility `libraryFolderURL` fixture is keyed by object identity and can go stale
    /// when addresses are reused across tests, so assert the package-embedded location directly.
    var isEmbeddedInPackage: Bool {
        pathComponents.contains { $0.hasSuffix(".kromoralibrary") }
    }
}

extension AppViewModel {
    /// Starts an Open Image import and suspends until its terminal summary is published.
    @discardableResult
    func openImagesAndWait(urls: [URL]) async -> ImportOutcomeSummary? {
        await withCheckedContinuation { continuation in
            openImages(urls: urls) { continuation.resume(returning: $0) }
        }
    }
}

@MainActor
final class OpenImageDialogTests: TempDirectoryTestCase {

    private struct PackageIOGate: Sendable {
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = OSAllocatedUnfairLock(initialState: false)
    }

    private struct SelectionHarness {
        let viewModel: AppViewModel
        let scheduler: ImageWorkScheduler
        let selectedURL: URL
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                return XCTFail("timed out waiting for \(description)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeSelectionHarness() async throws -> SelectionHarness {
        let first = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "aaa-selection.png", in: tempDirectory)
        let selected = try Fixtures.writeClarityPNG(
            width: 20, height: 18, named: "bbb-selection.png", in: tempDirectory)
        let scheduler = ImageWorkScheduler()
        let packageURL = tempDirectory.appendingPathComponent(
            "SelectionFence-\(UUID().uuidString).kromoralibrary", isDirectory: true)
        let session = try PortableLibrarySession(
            at: packageURL, pageSize: 500, scheduler: scheduler)
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), portablePackageURL: packageURL,
            portableLibrarySession: session)
        await viewModel.openImagesAndWait(urls: [first, selected])
        try await waitUntil("the initial photo") {
            viewModel.sourceName == first.lastPathComponent && viewModel.sourceImage != nil
        }
        return SelectionHarness(
            viewModel: viewModel, scheduler: scheduler, selectedURL: selected)
    }

    private func blockPackageIO(
        on scheduler: ImageWorkScheduler, id: String
    ) async throws -> PackageIOGate {
        let gate = PackageIOGate()
        XCTAssertTrue(scheduler.enqueuePackageIO(id: .init(id), lane: .maintenance) {
            gate.started.withLock { $0 = true }
            await holdUntilReleased { gate.release.withLock { $0 } }
        })
        try await pollUntil("package IO blocker to start") { gate.started.withLock { $0 } }
        return gate
    }

    private func selectExistingPhoto(in harness: SelectionHarness) throws -> PortablePhotoAssetID {
        let index = try XCTUnwrap(harness.viewModel.collection.items.firstIndex {
            $0.url?.lastPathComponent == harness.selectedURL.lastPathComponent
        })
        let assetID = harness.viewModel.collection.items[index]
            .asset.source.portableIdentity.assetID
        harness.viewModel.selectCollectionImage(at: index)
        XCTAssertEqual(harness.viewModel.portableLibrary?.portableActiveID, assetID)
        return assetID
    }

    private func assertSelectionSurvivesImport(
        in harness: SelectionHarness, assetID: PortablePhotoAssetID, expectedCount: Int
    ) async throws {
        try await waitUntil("the new package member") {
            harness.viewModel.collection.portableTotalCount == expectedCount
        }
        try await waitUntil("the selected photo preview") {
            harness.viewModel.sourceName == harness.selectedURL.lastPathComponent
                && harness.viewModel.sourceImage != nil
        }
        XCTAssertEqual(harness.viewModel.portableLibrary?.portableActiveID, assetID)
    }

    func testOpenImagesAddsSortedURLBackedAssetsAndLoadsTheFirstRequested() async throws {
        let later = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "later.png", in: tempDirectory
        )
        let first = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "first.png", in: tempDirectory
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())

        await viewModel.openImagesAndWait(urls: [later, first])

        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["first", "later"])
        XCTAssertTrue(viewModel.collection.items.allSatisfy {
            $0.url?.isEmbeddedInPackage == true
        })
        XCTAssertTrue(viewModel.collection.items.allSatisfy { $0.imageData == nil })
        XCTAssertTrue(viewModel.navigation.isEdit)
        try await waitUntil("the first requested image") {
            viewModel.sourceName == later.lastPathComponent && viewModel.sourceImage != nil
        }
    }

    func testOpenImagesOpensRequestedFileThatSortsAfterExistingPhoto() async throws {
        let existing = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "aaa.png", in: tempDirectory)
        let requested = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "zzz.png", in: tempDirectory)
        let packageURL = tempDirectory.appendingPathComponent(
            "SingleItemPages-\(UUID().uuidString).kromoralibrary", isDirectory: true)
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, pageSize: 1, scheduler: scheduler)
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), portablePackageURL: packageURL,
            portableLibrarySession: session)
        await viewModel.openImagesAndWait(urls: [existing])
        try await waitUntil("the existing image") { viewModel.sourceImage != nil }

        let summary = await viewModel.openImagesAndWait(urls: [requested])
        XCTAssertEqual(summary?.imported, 1)

        XCTAssertEqual(viewModel.collection.portableTotalCount, 2)
        XCTAssertEqual(viewModel.collection.portablePageIndex, 1)
        XCTAssertEqual(viewModel.collection.items.map(\.displayName), ["zzz.png"])
        XCTAssertEqual(
            viewModel.portableLibrary?.portableActiveID,
            viewModel.collection.items.first?.asset.source.portableIdentity.assetID)
        try await waitUntil("the requested image") {
            viewModel.sourceName == requested.lastPathComponent && viewModel.sourceImage != nil
        }
    }

    /// A new import and a duplicate that the active search hides both open: the filter clears so the
    /// grid shows the photo, which becomes the selected library photo and the edited source.
    func testOpeningPhotoHiddenByActiveFilterClearsTheFilterAndOpensIt() async throws {
        let existing = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "aaa.png", in: tempDirectory)
        let requested = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "zzz.png", in: tempDirectory)
        let packageURL = tempDirectory.appendingPathComponent(
            "HiddenOpen-\(UUID().uuidString).kromoralibrary", isDirectory: true)
        let session = try PortableLibrarySession(
            at: packageURL, pageSize: 500, scheduler: ImageWorkScheduler())
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), portablePackageURL: packageURL,
            portableLibrarySession: session)
        await viewModel.openImagesAndWait(urls: [existing])
        try await waitUntil("the existing image") { viewModel.sourceImage != nil }

        // A new photo the search hides.
        viewModel.portableQuery = LibraryQuery(searchText: "aaa")
        let summary = await viewModel.openImagesAndWait(urls: [requested])
        XCTAssertEqual(summary?.imported, 1)
        try await waitUntil("the hidden new photo") {
            viewModel.sourceName == requested.lastPathComponent && viewModel.sourceImage != nil
        }
        XCTAssertFalse(viewModel.portableQuery.hasActiveFilters, "the filter that hid it clears")
        let requestedID = try XCTUnwrap(viewModel.portableLibrary?.portableActiveID)
        XCTAssertTrue(viewModel.collection.items.contains {
            $0.asset.source.portableIdentity.assetID == requestedID
        }, "the grid shows the opened photo")

        // A duplicate of the photo the search hides, opened from a different current photo.
        await viewModel.openImagesAndWait(urls: [existing])
        try await waitUntil("the visible photo") {
            viewModel.sourceName == existing.lastPathComponent && viewModel.sourceImage != nil
        }
        viewModel.portableQuery = LibraryQuery(searchText: "aaa")
        await viewModel.openImagesAndWait(urls: [requested])
        try await waitUntil("the hidden duplicate") {
            viewModel.sourceName == requested.lastPathComponent && viewModel.sourceImage != nil
        }
        XCTAssertFalse(viewModel.portableQuery.hasActiveFilters)
        XCTAssertEqual(viewModel.portableLibrary?.portableActiveID, requestedID)
    }

    func testOpenEntryPointsPreserveSelectionMadeWhileWorkerIsBlocked() async throws {
        let harness = try await makeSelectionHarness()
        let requested = [
            try Fixtures.writeClarityPNG(
                width: 24, height: 16, named: "zzz-dialog.png", in: tempDirectory),
            try Fixtures.writeClarityPNG(
                width: 26, height: 17, named: "zzz-url.png", in: tempDirectory),
            try Fixtures.writeClarityPNG(
                width: 28, height: 19, named: "zzz-data.png", in: tempDirectory),
        ]

        for (index, url) in requested.enumerated() {
            let gate = try await blockPackageIO(
                on: harness.scheduler, id: "open-entry-selection-gate-\(index)")
            do {
                defer { gate.release.withLock { $0 = true } }
                var completed = false
                var summary: ImportOutcomeSummary?
                switch index {
                case 0:
                    harness.viewModel.openImages(urls: [url]) {
                        summary = $0
                        completed = true
                    }
                case 1:
                    harness.viewModel.openImage(url: url)
                default:
                    harness.viewModel.openImage(
                        data: try Data(contentsOf: url), name: url.lastPathComponent)
                }
                let selectedID = try selectExistingPhoto(in: harness)
                gate.release.withLock { $0 = true }
                if index == 0 {
                    try await waitUntil("the file-open outcome") { completed }
                    XCTAssertEqual(summary?.imported, 1)
                }
                try await assertSelectionSurvivesImport(
                    in: harness, assetID: selectedID, expectedCount: index + 3)
            }
        }
    }

    func testOpeningDuplicateSelectsExistingAssetNotFirstItem() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "aaa.png", in: tempDirectory)
        let second = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "zzz.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        await viewModel.openImagesAndWait(urls: [first, second])
        await viewModel.openImagesAndWait(urls: [second])

        XCTAssertEqual(viewModel.collection.items.count, 2)
        try await waitUntil("the duplicate's existing asset") {
            viewModel.sourceName == second.lastPathComponent && viewModel.sourceImage != nil
        }
    }

    func testOpenImagesOpensRequestedDuplicateBeforeLaterNewFile() async throws {
        let dup = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "zzz.png", in: tempDirectory)
        let fresh = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "aaa.png", in: tempDirectory)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        await viewModel.openImagesAndWait(urls: [dup])

        await viewModel.openImagesAndWait(urls: [dup, fresh])

        try await waitUntil("the requested duplicate") {
            viewModel.sourceName == dup.lastPathComponent && viewModel.sourceImage != nil
        }
    }

    func testTotalFailureOpensNothingAndKeepsSelection() async throws {
        let existing = try Fixtures.writeGradientPNG(
            width: 16, height: 24, named: "aaa.png", in: tempDirectory)
        let missing = tempDirectory.appendingPathComponent("missing.png")
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        await viewModel.openImagesAndWait(urls: [existing])
        try await waitUntil("the existing image") { viewModel.sourceImage != nil }
        let active = viewModel.portableLibrary?.portableActiveID

        await viewModel.openImagesAndWait(urls: [missing])

        XCTAssertEqual(viewModel.portableLibrary?.portableActiveID, active)
        XCTAssertEqual(viewModel.collection.items.count, 1)
    }

    func testOpenImagesKeepsSingleFileBehaviorAndDeduplicatesRepeatedURLs() async throws {
        let image = try Fixtures.writeGradientPNG(
            width: 20, height: 12, named: "single.png", in: tempDirectory
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())

        await viewModel.openImagesAndWait(urls: [image, image])

        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertTrue(viewModel.collection.items.first?.url?.isEmbeddedInPackage == true)
        XCTAssertTrue(viewModel.navigation.isEdit)
        try await waitUntil("the single image") {
            viewModel.sourceName == image.lastPathComponent && viewModel.sourceImage != nil
        }
    }

    func testEmptyOpenResultLeavesCurrentCollectionAndEditUntouched() async throws {
        let image = try Fixtures.writeGradientPNG(
            width: 20, height: 12, named: "existing.png", in: tempDirectory
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        await viewModel.openImagesAndWait(urls: [image])
        try await waitUntil("the existing image") { viewModel.sourceImage != nil }

        let existingIDs = viewModel.collection.items.map(\.id)
        let existingSource = viewModel.sourceName
        await viewModel.openImagesAndWait(urls: [])

        XCTAssertEqual(viewModel.collection.items.map(\.id), existingIDs)
        XCTAssertEqual(viewModel.sourceName, existingSource)
        XCTAssertTrue(viewModel.navigation.isEdit)
    }

    func testOpenImagesReturnsBeforePublishingAndReportsOneTerminalSummary() async throws {
        let image = try Fixtures.writeGradientPNG(
            width: 20, height: 12, named: "async.png", in: tempDirectory
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        var completions: [ImportOutcomeSummary?] = []

        viewModel.openImages(urls: [image]) { completions.append($0) }

        // Publication needs a main-actor turn, so nothing can have been admitted yet.
        XCTAssertTrue(viewModel.collection.items.isEmpty)
        XCTAssertTrue(completions.isEmpty)
        try await waitUntil("the terminal summary") { !completions.isEmpty }
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions.first??.imported, 1)
        XCTAssertEqual(viewModel.collection.items.count, 1)
    }

    func testOpenImagesReturnsWhilePackageWorkerIsGated() async throws {
        let image = try Fixtures.writeGradientPNG(
            width: 20, height: 12, named: "gated.png", in: tempDirectory
        )
        let scheduler = ImageWorkScheduler()
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseBlocker = OSAllocatedUnfairLock(initialState: false)
        defer { releaseBlocker.withLock { $0 = true } }
        XCTAssertTrue(scheduler.enqueuePackageIO(
            id: .init("open-image-dialog-worker-gate"), lane: .maintenance
        ) {
            blockerStarted.withLock { $0 = true }
            await holdUntilReleased { releaseBlocker.withLock { $0 } }
        })
        try await pollUntil("package IO blocker to start") { blockerStarted.withLock { $0 } }
        XCTAssertTrue(blockerStarted.withLock { $0 })

        let packageURL = tempDirectory.appendingPathComponent(
            "Gated Library.kromoralibrary", isDirectory: true
        )
        let session = try PortableLibrarySession(at: packageURL, scheduler: scheduler)
        let viewModel = makeAppViewModel(
            portablePackageURL: packageURL, portableLibrarySession: session
        )
        var completed = false
        viewModel.openImages(urls: [image]) { _ in completed = true }

        var sentinelRan = false
        await Task { @MainActor in sentinelRan = true }.value
        XCTAssertTrue(sentinelRan)
        XCTAssertFalse(completed)
        XCTAssertTrue(viewModel.collection.items.isEmpty)

        releaseBlocker.withLock { $0 = true }
        try await waitUntil("the gated import completion") { completed }
        XCTAssertEqual(viewModel.collection.items.count, 1)
    }

    func testSupersededOpenImagesDoesNotPublishOrComplete() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 20, height: 12, named: "first-superseded.png", in: tempDirectory
        )
        let second = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "second-winner.png", in: tempDirectory
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        var supersededCompleted = false

        viewModel.openImages(urls: [first]) { _ in supersededCompleted = true }
        let summary = await viewModel.openImagesAndWait(urls: [second])

        XCTAssertEqual(summary?.imported, 1)
        XCTAssertFalse(supersededCompleted)
    }

    func testOpenImagesCompletesNilForEmptyInput() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let summary = await viewModel.openImagesAndWait(urls: [])
        XCTAssertNil(summary)
    }
}
