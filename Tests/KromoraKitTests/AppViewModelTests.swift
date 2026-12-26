import AppKit
import CoreImage
import XCTest
import simd

@testable import KromoraKit

private actor FrameStoreFlushGate {
    private var started = Set<String>()
    private var completed = Set<String>()
    private var continuations: [String: CheckedContinuation<Void, Never>] = [:]

    func wait(for store: String) async {
        started.insert(store)
        await withCheckedContinuation { continuations[store] = $0 }
        completed.insert(store)
    }

    func release(_ store: String) {
        continuations.removeValue(forKey: store)?.resume()
    }

    func didStart(_ store: String) -> Bool { started.contains(store) }
    func didComplete(_ store: String) -> Bool { completed.contains(store) }
}

private actor TerminationFlushResultProbe {
    private(set) var result: PersistenceFlushResult?

    func record(_ result: PersistenceFlushResult) { self.result = result }
}

private actor FrameStoreFailureProbe {
    private var failedStores = Set<String>()

    func recordFailure(_ store: String) { failedStores.insert(store) }
    func failures() -> Set<String> { failedStores }
}

private enum FrameStoreFlushTestError: Error {
    case writeFailed
}

/// The coordinators report *what* happened; `AppViewModel` decides how it's
/// shown. That wiring is a set of closures assigned in `init`, and a closure
/// left unassigned fails silently — the status bar simply stops updating and
/// errors never reach the alert. These tests pin it down.
@MainActor
final class AppViewModelTests: TempDirectoryTestCase {

    private func waitUntil(
        _ description: String, _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() >= deadline {
                throw TestSynchronizationError.timedOut(
                    description, "published state did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Same wait, for conditions that must ask an actor (the fake engine) a question.
    private func waitUntilAsync(
        _ description: String, _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await !condition() {
            if Date() >= deadline {
                throw TestSynchronizationError.timedOut(
                    description, "published state did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testLegacySourceBookmarkIsIgnoredByThePackageLibrary() throws {
        let libraryFolder = tempDirectory.appendingPathComponent(
            "managed-library", isDirectory: true)
        try FileManager.default.createDirectory(
            at: libraryFolder, withIntermediateDirectories: true)
        _ = try Fixtures.writeGradientPNG(
            width: 12, height: 8, named: "managed.png", in: libraryFolder
        )
        let defaults = makeTestUserDefaults()
        defaults.set(
            Data("sandboxed-bookmark-from-another-process".utf8),
            forKey: "imageSourceFolderBookmark")

        let viewModel = makeAppViewModel(
            preferences: defaults,
            libraryFolderURL: libraryFolder
        )

        XCTAssertTrue(viewModel.collection.items.isEmpty)
        XCTAssertEqual(viewModel.statusMessage, "Open an image to get started")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testStaleLibraryIndexRepairReachesStatusBarOnBothOpenPaths() async throws {
        let packageURL = tempDirectory.appendingPathComponent("StaleIndex.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("StaleIndex.store")
        let source = try Fixtures.writeGradientPNG(
            width: 12, height: 8, named: "stale-index-photo.png", in: tempDirectory
        )
        let seed = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        _ = try seed.importURLs([source])
        try seed.lease.release()
        let package = try PortableLibraryPackage.open(at: packageURL)
        try LibraryIndexProjection(libraryID: package.manifest.libraryID, entries: [])
            .write(to: indexURL)

        let synchronousSession = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let synchronousViewModel = makeAppViewModel(
            portableLibrarySession: synchronousSession
        )
        XCTAssertEqual(
            synchronousViewModel.statusMessage,
            "Rebuilt the library index from package membership."
        )
        await synchronousViewModel.shutdown()
        try LibraryIndexProjection(libraryID: package.manifest.libraryID, entries: [])
            .write(to: indexURL)

        let asyncSession = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, asynchronousIndexLoading: true
        )
        let asyncViewModel = makeAppViewModel(
            portableLibrarySession: asyncSession,
            asynchronousPortableLibraryIndexLoading: true
        )
        try await waitUntil("the asynchronous library index repair status") {
            asyncViewModel.statusMessage == "Rebuilt the library index from package membership."
        }
        await asyncViewModel.shutdown()
    }

    func testLibraryIndexWriteFailureReachesStatusBar() async throws {
        let packageURL = tempDirectory.appendingPathComponent("IndexWriteFailure.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("IndexWriteFailure.store")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, scheduler: scheduler
        )
        let viewModel = makeAppViewModel(portableLibrarySession: session)
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)
        let source = try Fixtures.writeGradientPNG(
            width: 12, height: 8, named: "index-write-failure.png", in: tempDirectory
        )

        let handle = try session.startImportURLs([source])
        let result = try await handle.value()
        XCTAssertEqual(result.imported.count, 1)
        try await waitUntil("the failed library index write status") {
            viewModel.statusMessage.hasPrefix("Could not save the library index:")
        }
        await viewModel.shutdown()
    }

    func testOpeningUnsupportedSourceURLReportsNoSupportedImages() {
        let viewModel = makeAppViewModel()

        // Package import accepts image files and does not persist source-folder bookmarks.
        viewModel.openSourceFolder(url: URL(string: "https://example.com")!)

        XCTAssertEqual(viewModel.statusMessage, "No supported images were found in .")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testImportOutcomeWaitsForPreviewAndRetainsPartialFailures() async throws {
        let importedURL = try Fixtures.writeGradientPNG(
            width: 12, height: 8, named: "imported.png", in: tempDirectory
        )
        let missingURL = tempDirectory.appendingPathComponent("zz-missing.png")

        let engine = FakeRenderEngine()
        await engine.gateSourcePreparation()
        let viewModel = makeAppViewModel(engine: engine)

        let importSummary = await viewModel.openImagesAndWait(urls: [importedURL, missingURL])
        let summary = try XCTUnwrap(importSummary)

        XCTAssertEqual(summary.imported, 1)
        XCTAssertEqual(summary.failed, 1)
        XCTAssertTrue(viewModel.statusMessage.hasPrefix("Loading "))
        let preparationDeadline = Date().addingTimeInterval(5)
        while await engine.sourcePreparationCount == 0 {
            XCTAssertLessThan(Date(), preparationDeadline, "source preparation did not start")
            try await Task.sleep(for: .milliseconds(10))
        }

        await engine.releaseSourcePreparation()
        try await waitUntil("settled imported preview") {
            viewModel.previewState == .ready
        }

        XCTAssertEqual(viewModel.statusMessage, summary.status(prefix: "Photo import"))
        XCTAssertTrue(viewModel.statusMessage.contains("1 failed"))
    }

    func testTerminationFlushWaitsForBothFrameStores() async throws {
        let viewModel = makeAppViewModel()
        let gate = FrameStoreFlushGate()
        let terminationReply = TerminationFlushResultProbe()
        viewModel.frameStoreFlushOperationsForTesting = FrameStoreFlushOperations(
            flushThumbnails: { await gate.wait(for: "thumbnails") },
            flushPreviews: { await gate.wait(for: "previews") }
        )

        let termination = Task { @MainActor in
            let result = await viewModel.flushPendingWrites()
            await terminationReply.record(result)
        }
        try await waitUntilAsync("both cache flushes start") {
            let thumbnailsStarted = await gate.didStart("thumbnails")
            let previewsStarted = await gate.didStart("previews")
            return thumbnailsStarted && previewsStarted
        }

        let beforeEitherStoreFinishes = await terminationReply.result
        XCTAssertNil(beforeEitherStoreFinishes)

        await gate.release("thumbnails")
        try await waitUntilAsync("thumbnail cache flush finishes") {
            await gate.didComplete("thumbnails")
        }
        let beforePreviewStoreFinishes = await terminationReply.result
        XCTAssertNil(beforePreviewStoreFinishes)

        await gate.release("previews")
        await termination.value
        let finalResult = await terminationReply.result
        XCTAssertEqual(finalResult, .success)
        await viewModel.shutdown()
    }

    func testFrameStoreFailuresDoNotPreventSuccessfulTerminationFlush() async throws {
        let viewModel = makeAppViewModel()
        let failures = FrameStoreFailureProbe()
        // Cache flush failures become misses; they do not participate in the edit persistence
        // result returned to the termination decision.
        viewModel.frameStoreFlushOperationsForTesting = FrameStoreFlushOperations(
            flushThumbnails: {
                await failures.recordFailure("thumbnails")
                throw FrameStoreFlushTestError.writeFailed
            },
            flushPreviews: {
                await failures.recordFailure("previews")
                throw FrameStoreFlushTestError.writeFailed
            }
        )

        let result = await viewModel.flushPendingWrites()

        XCTAssertEqual(result, .success)
        let failedStores = await failures.failures()
        XCTAssertEqual(failedStores, ["thumbnails", "previews"])
        await viewModel.shutdown()
    }

    func testApplicationDeactivationRequestsBothCacheFlushesAsynchronously() async throws {
        let applicationCenter = NotificationCenter()
        let viewModel = makeAppViewModel(applicationNotificationCenter: applicationCenter)
        let gate = FrameStoreFlushGate()
        viewModel.frameStoreFlushOperationsForTesting = FrameStoreFlushOperations(
            flushThumbnails: { await gate.wait(for: "thumbnails") },
            flushPreviews: { await gate.wait(for: "previews") }
        )

        applicationCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
        try await waitUntilAsync("deactivation starts both cache flushes") {
            let thumbnailsStarted = await gate.didStart("thumbnails")
            let previewsStarted = await gate.didStart("previews")
            return thumbnailsStarted && previewsStarted
        }

        await gate.release("thumbnails")
        await gate.release("previews")
        try await waitUntilAsync("deactivation cache flushes finish") {
            let thumbnailsFinished = await gate.didComplete("thumbnails")
            let previewsFinished = await gate.didComplete("previews")
            return thumbnailsFinished && previewsFinished
        }
        await viewModel.shutdown()
    }

    func testOpeningSourceFolderWithoutLibraryReportsUnavailableErrorWithoutImportSummary() throws {
        let unavailablePackageURL = tempDirectory.appendingPathComponent("not-a-package")
        try Data("not a library package".utf8).write(to: unavailablePackageURL)
        let emptyFolder = tempDirectory.appendingPathComponent("empty-source", isDirectory: true)
        let populatedFolder = tempDirectory.appendingPathComponent(
            "populated-source", isDirectory: true
        )
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: populatedFolder, withIntermediateDirectories: true)
        let imageURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "source.jpg", in: populatedFolder
        )
        let viewModel = makeAppViewModel(portablePackageURL: unavailablePackageURL)
        let startupReason = try XCTUnwrap(viewModel.errorMessage)

        for folder in [emptyFolder, populatedFolder] {
            viewModel.errorMessage = nil

            let result = viewModel.openSourceFolder(url: folder)

            XCTAssertNil(result)
            let message = try XCTUnwrap(viewModel.errorMessage)
            XCTAssertTrue(message.contains(startupReason))
            XCTAssertTrue(message.contains("relaunch Kromora before importing"))
            XCTAssertEqual(viewModel.statusMessage, message)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("complete"))
            XCTAssertFalse(message.contains("0 imported"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
            XCTAssertTrue(viewModel.collection.items.isEmpty)
        }
    }

    func testImportEntryPointsAreGatedWhenLibraryFailedToOpen() throws {
        let unavailablePackageURL = tempDirectory.appendingPathComponent("not-a-package")
        try Data("not a library package".utf8).write(to: unavailablePackageURL)
        let viewModel = makeAppViewModel(portablePackageURL: unavailablePackageURL)
        let startupReason = try XCTUnwrap(viewModel.errorMessage)

        XCTAssertFalse(viewModel.canImportIntoPortableLibrary)
        viewModel.importFromPhotos()
        XCTAssertFalse(viewModel.isPhotosPickerPresented)
        XCTAssertTrue(try XCTUnwrap(viewModel.errorMessage).contains(startupReason))

        viewModel.errorMessage = nil
        viewModel.importFromRemovableMedia()
        XCTAssertTrue(try XCTUnwrap(viewModel.errorMessage).contains(startupReason))

        viewModel.errorMessage = nil
        viewModel.openRemovableMedia(MediaVolume(name: "Camera Card", url: tempDirectory))
        XCTAssertFalse(viewModel.isRemovableMediaSelectorPresented)
        XCTAssertTrue(try XCTUnwrap(viewModel.errorMessage).contains(startupReason))

        viewModel.errorMessage = nil
        viewModel.handleDrop(.urls([tempDirectory]))
        XCTAssertTrue(try XCTUnwrap(viewModel.errorMessage).contains(startupReason))
    }

    func testPackageBackedStoreDoesNotExposeASeparateEditDatabase() async {
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(),
            editStore: makeInMemoryEditStore()
        )

        let editDatabaseURL = await viewModel.editDatabaseURL
        XCTAssertNil(editDatabaseURL)
    }

    func testAppActivationTriggersConfiguredPortableMaintenance() async throws {
        let packageURL = tempDirectory.appendingPathComponent("AppMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let orphanURL = packageURL.appendingPathComponent(
            "Recovery/Quarantine/Maintenance/from-previous-launch", isDirectory: true
        )
        try FileManager.default.createDirectory(at: orphanURL, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanURL.appendingPathComponent("stale.json"))

        let notificationCenter = NotificationCenter()
        let viewModel = makeAppViewModel(
            applicationNotificationCenter: notificationCenter,
            portablePackageURL: packageURL,
            portableMaintenanceIdleDelay: .milliseconds(1)
        )
        notificationCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        let deadline = Date().addingTimeInterval(10)
        while FileManager.default.fileExists(atPath: orphanURL.path) {
            XCTAssertLessThan(Date(), deadline, "portable maintenance was not triggered")
            try await Task.sleep(for: .milliseconds(10))
        }
        while !viewModel.workScheduler.isIdle {
            XCTAssertLessThan(Date(), deadline, "portable maintenance did not finish")
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(viewModel.workScheduler.isIdle)
        XCTAssertEqual(viewModel.portablePackageMaintenance.failureLog, [])
    }

    func testExpiredWriterLeaseOpensLibraryAfterTakeoverConfirmation() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Takeover.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "keep.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(
            at: packageURL, projectionRoot: fixtureProjectionRoot)
        _ = try session.importURLs([sourceURL])
        let libraryID = session.package.manifest.libraryID
        try session.lease.release()

        let stale = try PortablePackageLease.acquire(
            at: packageURL, deviceName: "killed-swift-run", processID: .max,
            writerHostID: "another-host", processStartedAt: "1:0", duration: -1
        )
        let viewModel = makeAppViewModel(
            portablePackageURL: packageURL,
            leaseRecoveryConfirmer: ImmediatePortablePackageLeaseRecoveryConfirmer(allowBreak: true)
        )

        await viewModel.libraryBrowsingCoordinator.waitForIndexUpdate()
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertEqual(viewModel.portableLibrary?.package.manifest.libraryID, libraryID)
        _ = stale
    }

    func testExpiredWriterLeaseFromDeadProcessOpensWithoutPrompt() async throws {
        let packageURL = tempDirectory.appendingPathComponent("DeadOwner.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "keep.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(
            at: packageURL, projectionRoot: fixtureProjectionRoot)
        _ = try session.importURLs([sourceURL])
        try session.lease.release()

        let stale = try PortablePackageLease.acquire(
            at: packageURL, deviceName: "killed-swift-run", processID: .max,
            writerHostID: try XCTUnwrap(PortablePackageLeaseInfo.currentProcessIdentity.hostID),
            processStartedAt: "1:0", duration: -1
        )
        let viewModel = makeAppViewModel(
            portablePackageURL: packageURL,
            leaseRecoveryConfirmer: ImmediatePortablePackageLeaseRecoveryConfirmer(
                allowBreak: false)
        )

        await viewModel.libraryBrowsingCoordinator.waitForIndexUpdate()
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertEqual(
            viewModel.statusMessage,
            "Recovered interrupted writes from the previous library session."
        )
        _ = stale
    }

    func testDeadLocalWriterWithUnexpiredLeaseOpensImmediately() async throws {
        let packageURL = tempDirectory.appendingPathComponent("RecentlyKilled.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "keep.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(
            at: packageURL, projectionRoot: fixtureProjectionRoot)
        _ = try session.importURLs([sourceURL])
        try session.lease.release()

        let stale = try PortablePackageLease.acquire(
            at: packageURL, deviceName: "same-mac", processID: .max,
            writerHostID: try XCTUnwrap(PortablePackageLeaseInfo.currentProcessIdentity.hostID),
            processStartedAt: "1:0", duration: 180
        )
        XCTAssertGreaterThan(stale.info.expiresAt, Date())
        let viewModel = makeAppViewModel(
            portablePackageURL: packageURL,
            leaseRecoveryConfirmer: ImmediatePortablePackageLeaseRecoveryConfirmer(
                allowBreak: false)
        )

        await viewModel.libraryBrowsingCoordinator.waitForIndexUpdate()
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.collection.items.count, 1)
        XCTAssertEqual(
            viewModel.statusMessage,
            "Recovered interrupted writes from the previous library session."
        )
        _ = stale
    }

    func testExpiredWriterLeaseStaysClosedWhenTakeoverIsDeclined() throws {
        let packageURL = tempDirectory.appendingPathComponent("Declined.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "hidden.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(
            at: packageURL, projectionRoot: fixtureProjectionRoot)
        _ = try session.importURLs([sourceURL])
        try session.lease.release()

        let stale = try PortablePackageLease.acquire(
            at: packageURL, deviceName: "killed-swift-run", processID: .max,
            writerHostID: "another-host", processStartedAt: "1:0", duration: -1
        )
        let viewModel = makeAppViewModel(
            portablePackageURL: packageURL,
            leaseRecoveryConfirmer: ImmediatePortablePackageLeaseRecoveryConfirmer(
                allowBreak: false)
        )

        XCTAssertTrue(viewModel.collection.items.isEmpty)
        let message = try XCTUnwrap(viewModel.errorMessage)
        XCTAssertTrue(message.contains(packageURL.path), message)
        XCTAssertTrue(message.contains("did not close cleanly"), message)
        XCTAssertTrue(message.contains("killed-swift-run"), message)
        _ = stale
    }

    func testExportStatusReachesTheStatusBar() {
        let viewModel = makeAppViewModel()
        viewModel.export.onStatus?("Exported: photo.jpg")
        XCTAssertEqual(viewModel.statusMessage, "Exported: photo.jpg")
    }

    func testExportErrorReachesBothTheAlertAndTheStatusBar() {
        let viewModel = makeAppViewModel()
        XCTAssertNil(viewModel.errorMessage)

        viewModel.export.onError?("Export failed: disk full")

        XCTAssertEqual(
            viewModel.errorMessage, "Export failed: disk full",
            "a hard failure should raise the alert")
        XCTAssertEqual(
            viewModel.statusMessage, "Export failed: disk full",
            "...and also land in the status bar")
    }

    /// A cancelled source preparation may only observe cancellation after the decoder framework
    /// returns. Shutdown must await that boundary before the fixture is deleted, and its generation
    /// invalidation must keep the completed preparation from installing a source into the retired
    /// model that a later test could otherwise still retain.
    func testShutdownQuiescesCancelledSourceLoadBeforeFixtureCleanup() async throws {
        let fake = FakeRenderEngine()
        await fake.gateSourcePreparation()
        let viewModel = makeAppViewModel(engine: fake)
        let sourceURL = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "shutdown.png", in: tempDirectory
        )

        viewModel.openImage(url: sourceURL)
        let deadline = Date().addingTimeInterval(5)
        while await fake.sourcePreparationCount == 0 {
            guard Date() < deadline else {
                XCTFail("source preparation did not start")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let shutdown = Task { @MainActor in await viewModel.shutdown() }
        try await Task.sleep(for: .milliseconds(20))
        await fake.releaseSourcePreparation()
        await shutdown.value

        // Removing the source now is safe: the cancelled load has crossed its non-cancellable
        // preparation boundary and shutdown has awaited every dependent task.
        try FileManager.default.removeItem(at: sourceURL)
        XCTAssertNil(viewModel.sourceImage)

        // Idempotence is part of the seam used by the base teardown, which also calls shutdown.
        await viewModel.shutdown()
    }

    func testDeriveStatusAndErrorAreWired() {
        let viewModel = makeAppViewModel()

        viewModel.derive.onStatus?("Deriving recipe…")
        XCTAssertEqual(viewModel.statusMessage, "Deriving recipe…")

        viewModel.derive.onError?("Derive failed: bad pair")
        XCTAssertEqual(viewModel.errorMessage, "Derive failed: bad pair")
    }

    func testPreviewPresentationFailureLeavesAnActionableStatus() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.sourceImage = CIImage(color: .gray)
        viewModel.sourceName = "photo.png"

        viewModel.previewSurface.onPresentationFailure?()

        XCTAssertEqual(
            viewModel.statusMessage,
            "Could not display photo.png. Try Fit or reload the photo."
        )
    }

    /// Build a derived LUT **the way `DeriveCoordinator` does**, scratch file and all.
    ///
    /// Going through `makeDerivedLUT` is the point. The version of this suite that used
    /// `CubeLUT(cube:size:name:)` directly was green against a live resolution bug, purely because
    /// its fixture produced a `derived://` ID where production produced a temp-file path.
    private func makeProductionShapedDerive(named name: String = "shot_recipe_2_Rec709") throws
        -> CubeLUT
    {
        let cube = [SIMD3<Float>](repeating: SIMD3(0.25, 0.5, 0.75), count: 8)
        // The scratch file is written because production writes one, and because the save path
        // copies it. It is deliberately not what names the LUT.
        let scratch = tempDirectory.appendingPathComponent("\(name).cube")
        try CubeLUT.write(cube: cube, size: 2, title: name, to: scratch)
        return DeriveCoordinator.makeDerivedLUT(cube: cube, size: 2, name: name)
    }

    /// A finished derive should preview itself immediately — but only when
    /// there's an image on screen to preview it against.
    func testDerivedLUTIsSelectedWhenAnImageIsOpen() throws {
        let viewModel = makeAppViewModel()
        let lut = try makeProductionShapedDerive()

        viewModel.derive.onDerived?(lut)
        XCTAssertNil(viewModel.selectedLUT, "nothing to preview against yet")

        viewModel.sourceImage = CIImage(color: .gray)
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        viewModel.derive.onDerived?(lut)
        XCTAssertEqual(viewModel.selectedLUT, lut, "a derived LUT should preview on the open image")
    }

    /// **The Step 9 regression test.** A successful derive must leave the preview graded and the LUT
    /// selected.
    ///
    /// This was broken on `main`: `derive` named its result after the scratch temp file, so
    /// `LUTID.isDerived` read false, `selectLUT` filed it under nothing, and `resolvedLUT` fell
    /// through to a library lookup for a path no library contains. The user saw a finished derive and
    /// an ungraded image.
    ///
    /// Asserted on the *resolved LUT*, not on `document.lut.lutID` — the document held the right
    /// reference the whole time. It was resolution that failed, so resolution is what to assert.
    func testAFreshlyDerivedLUTResolvesAndGradesThePreview() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        viewModel.sourceImage = CIImage(color: .gray)
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))

        let lut = try makeProductionShapedDerive()
        viewModel.derive.onDerived?(lut)

        XCTAssertEqual(
            viewModel.selectedLUT, lut,
            "a fresh derive must resolve; it is in no library, so only the registry can")
        XCTAssertEqual(viewModel.document.lut.lutID, lut.lutID)
        XCTAssertTrue(
            lut.lutID.isDerived,
            "the derived LUT must carry a derived:// identity, not a temp-file path")
    }

    func testLookResetIsScopedAndUndoable() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let lut = TestImages.warmLUT()

        viewModel.updateDocument { document in
            document.adjustments = [.exposure(ev: 0.75)]
        }
        viewModel.selectLUT(lut)
        viewModel.setLUTIntensity(0.4)

        viewModel.resetLook()

        XCTAssertTrue(viewModel.isLookNoneSelected)
        XCTAssertEqual(viewModel.document.lut, .none)
        XCTAssertEqual(
            viewModel.document.adjustments, [.exposure(ev: 0.75)],
            "resetting Look must not reset an unrelated panel")

        viewModel.undo()
        XCTAssertEqual(
            viewModel.document.lut.lutID, lut.lutID,
            "a Look reset should be one reversible operation")
        XCTAssertEqual(viewModel.document.lut.intensity, 0.4)
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.75)])
    }

    func testBundledLookIntensityDragIsOneUndoStepAndSurvivesReopen() async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 8, height: 8, named: "bundled-look.png", in: tempDirectory
        )
        let editFixture = makeEditPackageFixture()
        try editFixture.register(url)
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), editStore: editFixture.store(), includeBundledLooks: true
        )
        let starter = try XCTUnwrap(viewModel.library.starterLooks.first)

        viewModel.openImage(url: url)
        try await waitUntil("the photo") { viewModel.sourceImage != nil }
        try editFixture.register(assetID: try XCTUnwrap(viewModel.maskingAssetID), url: url)
        for item in viewModel.collection.items { try editFixture.register(item) }
        viewModel.selectLook(id: starter.lutID)

        // One slider gesture reports many values and must undo as one step.
        viewModel.beginPreviewInteraction()
        for intensity in [0.8, 0.6, 0.4] { viewModel.setLookIntensity(intensity) }
        viewModel.endPreviewInteraction()
        viewModel.undo()
        XCTAssertEqual(viewModel.selectedLookID, starter.lutID)
        XCTAssertEqual(viewModel.lookIntensity, 1)
        viewModel.redo()
        XCTAssertEqual(viewModel.lookIntensity, 0.4)

        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        // A fresh store never saw the browser's bytes, so this Look comes from the package.
        let restored = editFixture.store()
        let item = try XCTUnwrap(viewModel.collection.items.first)
        let reference = EditSourceReference(assetID: item.id, url: item.url)
        let result = await restored.load(for: reference)
        XCTAssertEqual(result.document.lut, LUTSettings(lutID: starter.lutID, intensity: 0.4))
        let stored = try XCTUnwrap(restored.storedLooks.storedLook(for: reference.portableAssetID))
        guard case .embedded(let embedded) = stored else { return XCTFail("expected embedded Look") }
        XCTAssertEqual(embedded.contentHash, starter.contentHash)
    }

    func testLookSelectionAndIntensityStayWithTheirPhoto() async throws {
        let first = try Fixtures.writeGradientPNG(
            width: 8, height: 8, named: "first.png", in: tempDirectory
        )
        let second = try Fixtures.writeGradientPNG(
            width: 8, height: 8, named: "second.png", in: tempDirectory
        )
        let editFixture = makeEditPackageFixture()
        try editFixture.register(first)
        try editFixture.register(second)
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), editStore: editFixture.store()
        )
        let lut = TestImages.warmLUT()

        viewModel.openImage(url: first)
        try await waitUntil("first photo") { viewModel.sourceURL == first }
        viewModel.selectLUT(lut)
        viewModel.setLUTIntensity(0.35)

        viewModel.openImage(url: second)
        try await waitUntil("second photo") { viewModel.sourceURL == second }
        XCTAssertTrue(
            viewModel.isLookNoneSelected,
            "a new photo must start without the previous photo's Look")

        viewModel.openImage(url: first)
        try await waitUntil("first photo again") { viewModel.sourceURL == first }
        XCTAssertEqual(viewModel.selectedLUT, lut)
        XCTAssertEqual(viewModel.lutIntensity, 0.35)
    }

    func testDeriveSavePanelDefaultsToTheLUTFolder() async throws {
        let viewModel = makeAppViewModel()
        XCTAssertNil(viewModel.derive.libraryFolder?(), "no folder configured yet")

        viewModel.library.setFolder(tempDirectory)
        XCTAssertEqual(
            viewModel.derive.libraryFolder?(), tempDirectory,
            "Save should open in the user's LUT folder")
    }

    /// Saving a derived LUT into the library folder has to trigger a re-scan,
    /// or the new file won't appear in the sidebar until relaunch.
    func testSavingADerivedLUTRescansTheLibrary() async throws {
        let viewModel = makeAppViewModel()
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(viewModel.library.allLUTs.isEmpty)

        // Drop a cube in and fire the saved hook the way DeriveCoordinator does.
        let saved = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Derived.cube", in: tempDirectory
        )
        viewModel.derive.onSaved?(saved)

        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(
            viewModel.library.allLUTs.map(\.name), ["Derived"],
            "the sidebar should pick up a just-saved LUT without a relaunch")
    }

    // MARK: - Saving a derive

    /// Install a completed derive and select it, the way a real derive does.
    private func deriveAndSelect(
        on viewModel: AppViewModel, named name: String = "shot_recipe_2_Rec709"
    ) throws -> (lut: CubeLUT, scratch: URL) {
        let cube = [SIMD3<Float>](repeating: SIMD3(0.25, 0.5, 0.75), count: 8)
        let scratch = tempDirectory.appendingPathComponent("scratch-\(name).cube")
        try CubeLUT.write(cube: cube, size: 2, title: name, to: scratch)
        let lut = DeriveCoordinator.makeDerivedLUT(cube: cube, size: 2, name: name)
        viewModel.derive.setScratchResult(lut: lut, report: nil, scratchURL: scratch)
        viewModel.selectLUT(lut)
        return (lut, scratch)
    }

    /// Saving makes the LUT durable, so the document's reference to it should become durable in the
    /// same moment.
    ///
    /// A `derived://` ID resolves only through the in-memory registry: it cannot survive a relaunch,
    /// and it says nothing about where the file went. Once the user has chosen a path, that path is
    /// the honest reference — it is what a fresh launch would resolve, and it is what a rescan puts
    /// in the library.
    func testSavingADerivedLUTRepointsTheDocumentAtTheSavedFile() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        let (lut, _) = try deriveAndSelect(on: viewModel)
        XCTAssertTrue(try XCTUnwrap(viewModel.document.lut.lutID).isDerived)

        let destination = tempDirectory.appendingPathComponent("Keeper.cube")
        try viewModel.derive.performSave(to: destination)
        viewModel.derive.onSaved?(destination)

        XCTAssertEqual(
            viewModel.document.lut.lutID?.raw, destination.path,
            "after the save the document should reference the file, not the scratch identity")
        XCTAssertNotEqual(viewModel.document.lut.lutID, lut.lutID)
        XCTAssertEqual(
            viewModel.selectedLUT?.id, destination.path,
            "and it must still resolve — to the saved file")
    }

    /// The Save panel does not force the LUT folder, so a save can land somewhere the library never
    /// scans. The document is re-pointed either way, which means the registry — not the rescan — is
    /// what has to keep it resolving.
    func testSavingOutsideTheLibraryFolderStillResolves() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let libraryFolder = tempDirectory.appendingPathComponent("luts")
        let elsewhere = tempDirectory.appendingPathComponent("elsewhere")
        for folder in [libraryFolder, elsewhere] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Other.cube", in: libraryFolder)
        viewModel.library.setFolder(libraryFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        _ = try deriveAndSelect(on: viewModel)
        let destination = elsewhere.appendingPathComponent("Outside.cube")
        try viewModel.derive.performSave(to: destination)
        viewModel.derive.onSaved?(destination)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNil(
            viewModel.library.allLUTs.first(matching: LUTID(raw: destination.path)),
            "precondition: the library does not scan this folder")
        XCTAssertEqual(
            viewModel.selectedLUT?.id, destination.path,
            "the registry has to cover the save the rescan cannot see")
    }

    func testARescanReplacesARegisteredSavedCubeAtTheSamePath() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        _ = try deriveAndSelect(on: viewModel)
        let destination = tempDirectory.appendingPathComponent("Keeper.cube")
        try viewModel.derive.performSave(to: destination)
        viewModel.derive.onSaved?(destination)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        let oldContents = try XCTUnwrap(viewModel.selectedLUT?.tableFloats)
        try CubeLUT.write(
            cube: TestImages.toBlackCube(size: 2), size: 2, title: "Keeper", to: destination
        )
        viewModel.library.scan(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        let newContents = try XCTUnwrap(viewModel.selectedLUT?.tableFloats)
        XCTAssertNotEqual(
            oldContents, newContents,
            "a rescanned file must replace the registry's earlier saved value")
        XCTAssertEqual(newContents[0], 0)
        XCTAssertEqual(newContents[1], 0)
        XCTAssertEqual(newContents[2], 0)
    }

    /// Re-pointing has to reach the screen.
    ///
    /// The saved file is the `%.6f`-rounded copy of the in-memory cube, so the moment the document
    /// starts referencing the file is the moment the preview should start showing what the file
    /// actually holds. Found by mutation: dropping `schedulePreview()` from `adoptSavedLUT` left the
    /// whole suite green, because every other assertion reads state rather than renders.
    ///
    /// Matched on the *saved* ID rather than on "the last request" — several renders are in flight
    /// after a save (the scan fires too), and a loose match would be satisfied by the pre-save one.
    func testRepointingAfterASaveRendersAgain() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory
            ))
        let opened = Date().addingTimeInterval(5)
        while await fake.previewRequests.isEmpty {
            if Date() > opened { return XCTFail("the image never rendered") }
            try await Task.sleep(for: .milliseconds(10))
        }

        _ = try deriveAndSelect(on: viewModel)
        let destination = tempDirectory.appendingPathComponent("Keeper.cube")
        try viewModel.derive.performSave(to: destination)
        viewModel.derive.onSaved?(destination)

        let savedID = LUTID(raw: destination.path)
        let deadline = Date().addingTimeInterval(5)
        while await !fake.previewRequests.contains(where: { $0.lutID == savedID }) {
            if Date() > deadline {
                let seen = await fake.previewRequests.map { $0.lutID?.raw ?? "nil" }
                return XCTFail("no render used the saved LUT; saw \(seen)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A scan that finds nothing means every Look the folder held is gone. If the open document
    /// references one, that is a real change and must reach the renderer — as a targeted release of
    /// that Look, not a blanket flush.
    ///
    /// Found by mutation: gating `onScanned` on `scanError == nil` left everything green. The
    /// failure path is exactly the one that must not be skipped.
    func testAFailedScanReleasesTheLookTheOpenDocumentLostWithoutABlanketFlush() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let lookFolder = tempDirectory.appendingPathComponent("looks")
        try FileManager.default.createDirectory(at: lookFolder, withIntermediateDirectories: true)
        let cube = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "A.cube", in: lookFolder)
        viewModel.library.setFolder(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        let lutID = try CubeLUT(url: cube).lutID

        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory))
        try await waitUntil("the source photo") { viewModel.sourceName == "shot.png" }
        viewModel.updateDocument { $0.lut = LUTSettings(lutID: lutID, intensity: 1) }
        try await waitUntilAsync("the first graded preview") {
            await fake.previewRequests.contains { $0.lutID == lutID }
        }

        try FileManager.default.removeItem(at: cube)
        viewModel.library.scan(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(
            viewModel.library.scanError, "precondition: an empty folder is a scan failure")

        try await waitUntilAsync("the vanished Look's targeted release") {
            await fake.invalidatedLUTIDs == [[lutID]]
        }
        let flushes = await fake.invalidateCount
        XCTAssertEqual(flushes, 0)
    }

    func testACompletedScanReResolvesTheOpenDocumentAndReportsMissingLUTsOnce() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 8, height: 8, named: "source.png", in: tempDirectory
            ))
        try await waitUntil("the source photo") { viewModel.sourceImage != nil }

        let missing = LUTID(raw: tempDirectory.appendingPathComponent("Gone.cube").path)
        viewModel.updateDocument { $0.lut.lutID = missing }
        XCTAssertEqual(
            viewModel.autoLook.lutResolutionStatus,
            "Look “Gone.cube” is unavailable; the stored reference was kept.")
        let requestsBeforeRescan = await fake.previewRequests.count

        let url = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Gone.cube", in: tempDirectory
        )
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(
            viewModel.document.lut.lutID, LUTID(raw: url.path),
            "resolving a missing LUT must not rewrite its stored reference")
        XCTAssertNil(viewModel.autoLook.lutResolutionStatus)
        let deadline = Date().addingTimeInterval(2)
        while await fake.previewRequests.count <= requestsBeforeRescan {
            if Date() > deadline { return XCTFail("the scan did not trigger a resolved preview") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewModel.selectedLUT?.id, url.path)
    }

    /// Saving one derive must not re-point a document that is showing a *different* LUT. The user
    /// can derive, select something else from the sidebar, then save the derive from the still-open
    /// sheet.
    func testSavingDoesNotRepointADocumentShowingADifferentLUT() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Library.cube", in: tempDirectory)
        viewModel.library.setFolder(tempDirectory)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        _ = try deriveAndSelect(on: viewModel)
        let fromLibrary = try XCTUnwrap(viewModel.library.allLUTs.first)
        viewModel.selectLUT(fromLibrary)

        let destination = tempDirectory.appendingPathComponent("Keeper.cube")
        try viewModel.derive.performSave(to: destination)
        viewModel.derive.onSaved?(destination)

        XCTAssertEqual(
            viewModel.document.lut.lutID, fromLibrary.lutID,
            "saving the derive must not steal the selection from the LUT on screen")
    }

    // MARK: - LUT filter cache

    /// A `LUTID` is a file path, so a `.cube` replaced in place keeps its identity. A scan that finds
    /// new bytes behind an ID the open document references must release that Look's engine
    /// resources and re-render — and must not do so with a blanket flush.
    func testAScanThatReplacesAReferencedLookReleasesOnlyThatLook() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let lookFolder = tempDirectory.appendingPathComponent("looks")
        try FileManager.default.createDirectory(at: lookFolder, withIntermediateDirectories: true)
        let cube = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "A.cube", in: lookFolder)
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Other.cube", in: lookFolder)
        viewModel.library.setFolder(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory))
        try await waitUntil("the source photo") { viewModel.sourceName == "shot.png" }
        let lutID = try CubeLUT(url: cube).lutID
        viewModel.updateDocument { $0.lut = LUTSettings(lutID: lutID, intensity: 1) }
        try await waitUntilAsync("the first graded preview") {
            await fake.previewRequests.contains { $0.lutID == lutID }
        }
        let rendersBefore = await fake.previewRequests.count

        // Same path, different bytes: same LUTID, new content.
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 3), named: "A.cube", in: lookFolder)
        viewModel.library.scan(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        try await waitUntilAsync("the replaced Look's targeted invalidation") {
            await fake.invalidatedLUTIDs == [[lutID]]
        }
        try await waitUntilAsync("a re-render with the new bytes") {
            await fake.previewRequests.count > rendersBefore
        }
        let flushes = await fake.invalidateCount
        XCTAssertEqual(flushes, 0, "a scan must never fall back to a blanket cache flush")
    }

    /// The launch scan of an unchanged folder — the common case — is a rescan that finds every byte
    /// where it was. It must not reach the renderer at all.
    func testAByteIdenticalScanDoesNoRenderWork() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let lookFolder = tempDirectory.appendingPathComponent("looks")
        try FileManager.default.createDirectory(at: lookFolder, withIntermediateDirectories: true)
        let cube = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "A.cube", in: lookFolder)
        viewModel.library.setFolder(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory))
        try await waitUntil("the source photo") { viewModel.sourceName == "shot.png" }
        let lutID = try CubeLUT(url: cube).lutID
        viewModel.updateDocument { $0.lut = LUTSettings(lutID: lutID, intensity: 1) }
        try await waitUntilAsync("the first graded preview") {
            await fake.previewRequests.contains { $0.lutID == lutID }
        }
        try await waitUntil("the edited thumbnail") {
            viewModel.collection.items[0].editedThumbnailRevision != nil
        }
        // Let in-flight work drain so the counters below are stable.
        try await Task.sleep(for: .milliseconds(300))
        let previews = await fake.previewRequests.count
        let thumbnails = await fake.thumbnailRequests.count

        viewModel.library.scan(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))

        let previewsAfter = await fake.previewRequests.count
        let thumbnailsAfter = await fake.thumbnailRequests.count
        let flushes = await fake.invalidateCount
        let targeted = await fake.invalidatedLUTIDs
        XCTAssertEqual(previewsAfter, previews, "an unchanged scan must not admit a preview render")
        XCTAssertEqual(
            thumbnailsAfter, thumbnails, "an unchanged scan must not admit a thumbnail render")
        XCTAssertEqual(flushes, 0)
        XCTAssertTrue(targeted.isEmpty, "an unchanged scan must not touch engine caches")
    }

    /// A change to a Look nothing references updates the browser and nothing else.
    func testAScanChangingAnUnreferencedLookDoesNoRenderWork() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let lookFolder = tempDirectory.appendingPathComponent("looks")
        try FileManager.default.createDirectory(at: lookFolder, withIntermediateDirectories: true)
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "Unused.cube", in: lookFolder)
        viewModel.library.setFolder(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }

        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory))
        try await waitUntil("the source photo") { viewModel.sourceName == "shot.png" }
        try await waitUntilAsync("the first preview") { await !fake.previewRequests.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        let previews = await fake.previewRequests.count

        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 3), named: "Unused.cube", in: lookFolder)
        try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "New.cube", in: lookFolder)
        viewModel.library.scan(lookFolder)
        while viewModel.library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))

        let previewsAfter = await fake.previewRequests.count
        let flushes = await fake.invalidateCount
        let targeted = await fake.invalidatedLUTIDs
        XCTAssertEqual(previewsAfter, previews)
        XCTAssertEqual(flushes, 0)
        XCTAssertTrue(targeted.isEmpty)
        XCTAssertEqual(viewModel.library.allLUTs.count, 2, "the browser still reflects the scan")
    }

    /// ...but not on every render, which would make the cache pointless. The cache exists because a
    /// 65³ cube is ~4.4 MB to hand Core Image, and an intensity drag is many renders.
    func testRenderingDoesNotInvalidateTheLUTCache() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        viewModel.openImage(
            url: try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "shot.png", in: tempDirectory
            ))
        let deadline = Date().addingTimeInterval(5)
        while await fake.previewRequests.isEmpty {
            if Date() > deadline { return XCTFail("no render happened") }
            try await Task.sleep(for: .milliseconds(10))
        }
        viewModel.selectLUT(TestImages.warmLUT())
        try await Task.sleep(for: .milliseconds(50))

        let invalidations = await fake.invalidateCount
        XCTAssertEqual(invalidations, 0, "rendering must not drop the cube-filter cache")
    }

    // MARK: - Passthroughs

    func testIsExportingReflectsTheCoordinator() {
        let viewModel = makeAppViewModel()
        XCTAssertFalse(viewModel.isExporting)
        XCTAssertEqual(viewModel.isExporting, viewModel.export.isExporting)
    }

    // MARK: - Export naming

    func testShareUsesSinglePhotoFlowUntilThereIsARealMultiSelection() {
        XCTAssertEqual(AppViewModel.shareDialogMode(for: 0), .singlePhoto)
        XCTAssertEqual(AppViewModel.shareDialogMode(for: 1), .singlePhoto)
        XCTAssertEqual(AppViewModel.shareDialogMode(for: 2), .selectedPhotos)
        XCTAssertEqual(AppViewModel.shareDialogMode(for: 12), .selectedPhotos)
    }

    func testExportDialogNameUsesSourceAndLUT() throws {
        // Exercises the naming the export panel is seeded with, without the panel.
        let url = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2), named: "My Look.cube", in: tempDirectory
        )
        let lut = try CubeLUT(url: url)
        XCTAssertEqual(
            ExportCoordinator.defaultFileName(source: "R0010966", lut: lut, format: .jpeg),
            "R0010966_My_Look.jpg"
        )
    }

    // MARK: - Menu forwarding

    /// The menu bar reaches the app through notifications, so these forwards
    /// are the only thing connecting File ▸ Derive to the sheet.
    func testPresentAndDismissRecipeExtractorForwardToTheCoordinator() {
        let viewModel = makeAppViewModel()

        viewModel.presentRecipeExtractor()
        XCTAssertTrue(viewModel.derive.isSheetPresented)

        viewModel.derive.dismiss()
        XCTAssertFalse(viewModel.derive.isSheetPresented)
    }

    func testExportDialogWithNoImageTellsTheUserInsteadOfOpeningAPanel() {
        let viewModel = makeAppViewModel()
        XCTAssertNil(viewModel.sourceImage)

        // Must return without ever constructing a panel — if this hangs, the
        // guard has regressed and a modal is up.
        viewModel.exportDialog()
        XCTAssertEqual(viewModel.statusMessage, "Open an image first")
    }

    func testBatchExportWithNoImagesTellsTheUserInsteadOfOpeningAPanel() {
        let viewModel = makeAppViewModel()
        XCTAssertTrue(viewModel.collection.items.isEmpty)

        viewModel.batchExportDialog()
        XCTAssertEqual(
            viewModel.statusMessage,
            "Import a set of images first (Export All works on the filmstrip)"
        )
    }
}
