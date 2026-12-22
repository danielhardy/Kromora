import XCTest
import os

@testable import KromoraKit

@MainActor
private final class PromiseReceiveGate {
    var onStart: (() -> Void)?
    private var continuation: CheckedContinuation<ImageDrop.PromiseReceiveResult, Never>?

    func wait() async -> ImageDrop.PromiseReceiveResult {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            onStart?()
        }
    }

    func resume(with result: ImageDrop.PromiseReceiveResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

@MainActor
final class PackageSourceImportCoordinatorTests: XCTestCase {
    private final class Destination: PackageSourceImportDestination {
        var isShuttingDown = false
        var isPackageAvailable = true
        var unavailableReports = 0
        var merges = 0
        var reloads = 0
        var opened: [PortablePhotoAssetID] = []
        var outcomes: [(summary: ImportOutcomeSummary, prefix: String)] = []
        var statuses: [String] = []
        var openedURLs: [URL] = []
        var openImageFences: [ImportOpenFence?] = []
        var errors: [String] = []
        var mediaFinishes: [(summary: ImportOutcomeSummary, operationID: UUID)] = []
        var mediaCancels = 0
        var onTerminal: (() -> Void)?
        var gateReload = false
        var onReloadStart: (() -> Void)?
        private var reloadContinuation: CheckedContinuation<Void, Never>?

        func reportPackageUnavailable() { unavailableReports += 1 }
        func mergeCommittedImports() { merges += 1 }
        var currentFence = ImportOpenFence(loadGeneration: 0, selectedIDs: [], activeID: nil)
        var duringReload: (() -> Void)?
        func reloadCollection() async throws {
            reloads += 1
            duringReload?()
            if gateReload {
                await withCheckedContinuation { continuation in
                    reloadContinuation = continuation
                    onReloadStart?()
                }
            }
        }
        func resumeReload() { reloadContinuation?.resume(); reloadContinuation = nil }
        func selectionFence() -> ImportOpenFence { currentFence }
        func openAsset(_ assetID: PortablePhotoAssetID, ifUnchangedSince fence: ImportOpenFence) {
            guard fence == currentFence else { return }
            opened.append(assetID)
        }
        func presentOutcome(_ summary: ImportOutcomeSummary, prefix: String) {
            outcomes.append((summary, prefix))
            onTerminal?()
        }
        func presentStatus(_ message: String) {
            statuses.append(message)
            onTerminal?()
        }
        func presentError(_ message: String) { errors.append(message) }
        func openImages(
            urls: [URL], operationID: UUID,
            selectionFence: ImportOpenFence?,
            completion: @escaping @MainActor (ImportOutcomeSummary?) -> Void
        ) {
            openedURLs.append(contentsOf: urls)
            openImageFences.append(selectionFence)
            completion(nil)
        }
        func finishMediaImport(_ summary: ImportOutcomeSummary, operationID: UUID) {
            mediaFinishes.append((summary, operationID))
            onTerminal?()
        }
        func cancelMediaImport() { mediaCancels += 1 }
    }

    private struct Harness {
        let directory: URL
        let imports: LibraryImportCoordinator
        let destination: Destination
        let coordinator: PackageSourceImportCoordinator
        let receive: ImageDrop.ItemReceiver
    }

    private func makeHarness(
        withPackage: Bool = true,
        receivePromises: @escaping ImageDrop.ItemReceiver = { _ in .init(urls: [], failures: []) }
    ) throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kromora-source-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let session = withPackage
            ? try PortableLibrarySession(
                at: directory.appendingPathComponent("Test.kromoralibrary"),
                scheduler: ImageWorkScheduler())
            : nil
        let imports = LibraryImportCoordinator(
            package: session, isShuttingDown: { false },
            publishProgress: { _ in }, publishStatus: { _ in }
        )
        let destination = Destination()
        let coordinator = PackageSourceImportCoordinator(
            imports: imports, destination: destination
        )
        return Harness(
            directory: directory, imports: imports, destination: destination,
            coordinator: coordinator, receive: receivePromises)
    }

    private func makeFolder(in directory: URL, name: String, count: Int) throws -> URL {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Real, distinct JPEGs: the managed-import entry points validate actual bytes before
        // copying, so synthetic byte stuffing would (correctly) be refused as damaged.
        for index in 0..<count {
            _ = try Fixtures.writeGradientJPEG(
                width: 48 + index * 8, height: 32, orientation: 1,
                named: "p-\(index).jpg", in: folder)
        }
        return folder
    }

    private func awaitTerminal(
        _ destination: Destination, _ body: () -> Void
    ) async {
        let done = expectation(description: "terminal")
        done.assertForOverFulfill = false
        destination.onTerminal = { done.fulfill() }
        body()
        await fulfillment(of: [done], timeout: 10)
    }

    func testFolderImportOpensFirstImportedAssetAndReportsOutcome() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "src", count: 3)

        await awaitTerminal(h.destination) { h.coordinator.openSourceFolder(url: folder) }

        XCTAssertEqual(h.destination.reloads, 1)
        XCTAssertEqual(h.destination.opened.count, 1)
        XCTAssertEqual(h.destination.outcomes.count, 1)
        XCTAssertEqual(h.destination.outcomes[0].prefix, "Folder import")
        XCTAssertEqual(h.destination.outcomes[0].summary.imported, 3)
    }

    func testFolderImportDoesNotOverrideSelectionMadeDuringRefresh() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "src", count: 2)
        h.destination.duringReload = { [destination = h.destination] in
            destination.currentFence = ImportOpenFence(
                loadGeneration: 1, selectedIDs: [], activeID: nil)
        }

        await awaitTerminal(h.destination) { h.coordinator.openSourceFolder(url: folder) }

        XCTAssertTrue(h.destination.opened.isEmpty)
        XCTAssertEqual(h.destination.outcomes.first?.summary.imported, 2)
    }

    func testFolderImportPreservesSelectionMadeWhileWorkerRuns() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "worker-selection", count: 2)
        let originalFence = h.destination.currentFence

        h.coordinator.openSourceFolder(url: folder)
        h.destination.currentFence = ImportOpenFence(
            loadGeneration: 1, selectedIDs: [], activeID: nil)
        await awaitTerminal(h.destination) { }

        XCTAssertTrue(h.destination.opened.isEmpty)
        XCTAssertEqual(h.destination.outcomes.first?.summary.imported, 2)
        XCTAssertNotEqual(originalFence, h.destination.currentFence)
    }

    func testFolderImportDoesNotOpenAfterItIsSupersededDuringRefresh() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "superseded-refresh", count: 2)
        let refreshStarted = expectation(description: "refresh started")
        let finished = expectation(description: "outcome reported")
        h.destination.gateReload = true
        h.destination.onReloadStart = { refreshStarted.fulfill() }
        h.destination.onTerminal = { finished.fulfill() }

        h.coordinator.openSourceFolder(url: folder)
        await fulfillment(of: [refreshStarted], timeout: 10)
        _ = h.imports.beginOperation()
        h.destination.resumeReload()
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertTrue(h.destination.opened.isEmpty)
        XCTAssertEqual(h.destination.outcomes.first?.summary.imported, 2)
    }

    func testAssetToOpenPrefersFirstRequestedSourceOverImportedOrder() {
        let a = URL(fileURLWithPath: "/tmp/a.dng"), b = URL(fileURLWithPath: "/tmp/b.dng")
        let dupID = PortablePhotoAssetID(), newID = PortablePhotoAssetID()
        let result = PortablePackageImportResult(
            imported: [
                .init(
                    source: .init(url: b), assetID: newID, contentHash: "n", byteCount: 1,
                    usedClonefile: false)
            ],
            duplicates: [
                .init(
                    source: .init(url: a), contentHash: "d", existingAssetID: dupID,
                    importedAssetID: nil)
            ],
            failures: [], cancelled: false)

        XCTAssertEqual(
            PackageSourceImportCoordinator.assetToOpen(from: result, requested: [a, b]), dupID)
        XCTAssertEqual(
            PackageSourceImportCoordinator.assetToOpen(from: result, requested: [b, a]), newID)
        let failed = PortablePackageImportResult(
            imported: [], duplicates: [],
            failures: [.init(source: .init(url: a), reason: "x")], cancelled: false)
        XCTAssertNil(PackageSourceImportCoordinator.assetToOpen(from: failed, requested: [a]))
        let partial = PortablePackageImportResult(
            imported: [
                .init(
                    source: .init(url: b), assetID: newID, contentHash: "n", byteCount: 1,
                    usedClonefile: false)
            ],
            duplicates: [],
            failures: [.init(source: .init(url: a), reason: "x")],
            cancelled: false)
        XCTAssertEqual(
            PackageSourceImportCoordinator.assetToOpen(from: partial, requested: [a, b]), newID)
    }

    func testDuplicateOnlyFolderImportStillOpensExistingAsset() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "src", count: 2)
        await awaitTerminal(h.destination) { h.coordinator.openSourceFolder(url: folder) }
        h.destination.opened.removeAll()
        h.destination.outcomes.removeAll()

        await awaitTerminal(h.destination) { h.coordinator.openSourceFolder(url: folder) }

        XCTAssertEqual(h.destination.opened.count, 1)
        let summary = try XCTUnwrap(h.destination.outcomes.first?.summary)
        XCTAssertEqual(summary.imported, 0)
        XCTAssertEqual(summary.duplicates, 2)
    }

    func testSupersededFolderImportReportsNothing() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "src", count: 3)

        h.coordinator.openSourceFolder(url: folder)
        _ = h.imports.beginOperation()
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertTrue(h.destination.outcomes.isEmpty)
        XCTAssertTrue(h.destination.opened.isEmpty)
        XCTAssertEqual(h.destination.reloads, 0)
    }

    func testFolderImportFailureIsReportedAndReturned() async throws {
        let h = try makeHarness(withPackage: false)
        let folder = try makeFolder(in: h.directory, name: "src", count: 2)

        let summary = h.coordinator.openSourceFolder(url: folder)

        XCTAssertEqual(summary?.imported, 0)
        XCTAssertEqual(summary?.failureReasons.count, 1)
        XCTAssertEqual(summary?.total, 2)
        XCTAssertEqual(h.destination.outcomes.count, 1)
        XCTAssertEqual(h.destination.outcomes[0].summary, summary)
        XCTAssertTrue(h.destination.opened.isEmpty)
    }

    func testUnavailablePackageReportsAndReleasesAccess() throws {
        let h = try makeHarness(withPackage: false)
        h.destination.isPackageAvailable = false
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let access = SecurityScopedResourceAccess.systemGranted(for: h.directory) { _ in stops.withLock { $0 += 1 } }

        h.coordinator.openSourceFolder(url: h.directory, access: access)

        XCTAssertEqual(h.destination.unavailableReports, 1)
        XCTAssertEqual(stops.withLock { $0 }, 1)
    }

    func testEmptyFolderReleasesSecurityScopedAccessAndReportsStatus() throws {
        let h = try makeHarness()
        let empty = try makeFolder(in: h.directory, name: "empty", count: 0)
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let access = SecurityScopedResourceAccess.systemGranted(for: empty) { _ in stops.withLock { $0 += 1 } }

        let summary = h.coordinator.openSourceFolder(url: empty, access: access)

        XCTAssertNil(summary)
        XCTAssertEqual(stops.withLock { $0 }, 1)
        XCTAssertEqual(h.destination.statuses, ["No supported images were found in empty."])
    }

    func testRemovableMediaImportFinishesWithPreflightSkipsAndOperationID() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "card", count: 2)
        let volume = MediaVolume(name: "card", url: folder)
        let files = Self.supported(in: folder).map { MediaVolumeFile(url: $0) }
        let request = RemovableMediaImportRequest(
            volume: volume, files: files, totalSelected: files.count + 1)

        await awaitTerminal(h.destination) { h.coordinator.importRemovableMedia(request) }

        XCTAssertEqual(h.destination.mediaFinishes.count, 1)
        XCTAssertEqual(h.destination.mediaFinishes[0].operationID, request.operationID)
        XCTAssertEqual(h.destination.mediaFinishes[0].summary.imported, 2)
        XCTAssertEqual(h.destination.mediaFinishes[0].summary.skipped, 1)
        XCTAssertEqual(h.destination.opened.count, 1)
    }

    func testRemovableMediaImportDoesNotOverrideSelectionMadeDuringRefresh() async throws {
        let h = try makeHarness()
        let folder = try makeFolder(in: h.directory, name: "card-selection", count: 2)
        let files = Self.supported(in: folder).map { MediaVolumeFile(url: $0) }
        let request = RemovableMediaImportRequest(
            volume: MediaVolume(name: "card-selection", url: folder), files: files)
        h.destination.duringReload = { [destination = h.destination] in
            destination.currentFence = ImportOpenFence(
                loadGeneration: 1, selectedIDs: [], activeID: nil)
        }

        await awaitTerminal(h.destination) { h.coordinator.importRemovableMedia(request) }

        XCTAssertTrue(h.destination.opened.isEmpty)
        XCTAssertEqual(h.destination.mediaFinishes.first?.summary.imported, 2)
    }

    func testRemovableMediaImportCancelsSelectorWhenPackageUnavailable() throws {
        let h = try makeHarness()
        h.destination.isPackageAvailable = false
        let request = RemovableMediaImportRequest(
            volume: MediaVolume(name: "v", url: h.directory), files: [])

        h.coordinator.importRemovableMedia(request)

        XCTAssertEqual(h.destination.unavailableReports, 1)
        XCTAssertEqual(h.destination.mediaCancels, 1)
        XCTAssertTrue(h.destination.mediaFinishes.isEmpty)
    }

    func testEmptyPhotosDropReportsZeroOutcome() async throws {
        let h = try makeHarness()

        await awaitTerminal(h.destination) { h.coordinator.importDroppedItems(receivedBy: h.receive) }

        XCTAssertEqual(
            h.destination.statuses.last,
            "Photos drop complete — 0 imported, 0 duplicate, 0 skipped, 0 failed")
    }

    func testPhotosDropKeepsSelectionFenceAcrossPromiseRedemption() async throws {
        let scratch = try Fixtures.makeTempDirectory("PhotosDropFence")
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let photo = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "promise.png", in: scratch)
        let gate = PromiseReceiveGate()
        let receiving = expectation(description: "promise redemption started")
        gate.onStart = { receiving.fulfill() }
        let h = try makeHarness(receivePromises: { _ in await gate.wait() })
        let originalFence = h.destination.currentFence
        let finished = expectation(description: "drop completed")
        h.destination.onTerminal = { finished.fulfill() }

        h.coordinator.importDroppedItems(receivedBy: h.receive)
        await fulfillment(of: [receiving], timeout: 10)
        h.destination.currentFence = ImportOpenFence(
            loadGeneration: 1, selectedIDs: [], activeID: nil)
        gate.resume(with: .init(urls: [photo], failures: []))
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertEqual(h.destination.openedURLs, [photo])
        XCTAssertEqual(h.destination.openImageFences, [originalFence])
    }

    func testPhotosDropRefusesRenderedJPEGUnderRAWName() async throws {
        let scratch = try Fixtures.makeTempDirectory("PhotosDropMismatch")
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let fake = scratch.appendingPathComponent("IMG_1558.DNG")
        try Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46, 0, 1]).write(to: fake)
        let good = scratch.appendingPathComponent("IMG_1.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46, 0, 1]).write(to: good)
        let h = try makeHarness(receivePromises: { _ in .init(urls: [fake, good], failures: []) })

        await awaitTerminal(h.destination) { h.coordinator.importDroppedItems(receivedBy: h.receive) }

        XCTAssertEqual(h.destination.openedURLs, [good])
        let summary = try XCTUnwrap(h.destination.outcomes.last?.summary)
        XCTAssertEqual(summary.failed, 1)
        XCTAssertTrue(summary.failureReasons.first?.contains("IMG_1558.DNG") == true)
    }

    func testFolderImportRefusesMalformedAndMismatchedFilesButImportsValidOnes() async throws {
        let h = try makeHarness()
        let folder = h.directory.appendingPathComponent("mixed", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let valid = try Fixtures.writeGradientJPEG(
            width: 48, height: 32, orientation: 1, named: "valid.jpg", in: folder)
        let garbage = folder.appendingPathComponent("garbage.jpg")
        try Data(repeating: 0xA5, count: 2048).write(to: garbage)
        let fakeRAW = folder.appendingPathComponent("IMG_0002.dng")
        try Data(contentsOf: valid).write(to: fakeRAW)
        let link = folder.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)
        let validBefore = try Data(contentsOf: valid)

        await awaitTerminal(h.destination) { h.coordinator.openSourceFolder(url: folder) }

        let summary = try XCTUnwrap(h.destination.outcomes.first?.summary)
        XCTAssertEqual(summary.imported, 1)
        XCTAssertEqual(summary.failed, 2)
        XCTAssertEqual(summary.total, 3)
        XCTAssertEqual(h.destination.opened.count, 1)
        // Sources are never modified, including refused ones.
        XCTAssertEqual(try Data(contentsOf: valid), validBefore)
        XCTAssertEqual(try Data(contentsOf: garbage), Data(repeating: 0xA5, count: 2048))
    }

    func testFolderImportReleasesAccessExactlyOnceWhenEveryFileIsRefused() async throws {
        let h = try makeHarness()
        let folder = h.directory.appendingPathComponent("refused", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0xA5, count: 2048)
            .write(to: folder.appendingPathComponent("only.jpg"))
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let access = SecurityScopedResourceAccess.systemGranted(for: folder) { _ in
            stops.withLock { $0 += 1 }
        }

        await awaitTerminal(h.destination) {
            h.coordinator.openSourceFolder(url: folder, access: access)
        }

        XCTAssertEqual(stops.withLock { $0 }, 1)
        XCTAssertEqual(h.destination.outcomes.first?.summary.failed, 1)
        XCTAssertTrue(h.destination.opened.isEmpty)
    }

    private static func supported(in folder: URL) -> [URL] {
        PackageSourceImportCoordinator.supportedImageURLs(in: folder)
    }
}
