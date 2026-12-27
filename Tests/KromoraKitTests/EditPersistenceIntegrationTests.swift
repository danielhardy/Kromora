import Foundation
import XCTest

@testable import KromoraKit

@MainActor
final class EditPersistenceIntegrationTests: TempDirectoryTestCase {

    private actor WriteAcknowledgementGate {
        private var isReleased = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isReleased else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            isReleased = true
            let waiting = waiters
            waiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    private func waitForWriteStart(_ stream: AsyncStream<Void>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let didStart = await group.next() ?? false
            group.cancelAll()
            return didStart
        }
    }

    private func registerLoadedPhotos(
        in viewModel: AppViewModel, url: URL, with fixture: EditPackageFixture
    ) throws {
        if let assetID = viewModel.maskingAssetID {
            try fixture.register(assetID: assetID, url: url)
        }
        for item in viewModel.collection.items {
            try fixture.register(item)
        }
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

    func testEditedPhotoSurvivesAViewModelRelaunch() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "relaunch.png", in: tempDirectory
        )
        let packageURL = tempDirectory.appendingPathComponent("Relaunch.kromoralibrary")
        let firstSession = try PortableLibrarySession(at: packageURL)
        _ = try firstSession.importURLs([imageURL])

        let firstLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: firstSession
        )
        firstLaunch.collection.loadPortableAssets(try firstSession.materializedAssets())
        await firstLaunch.collection.scanCompletion()
        firstLaunch.collection.setSelection(at: 0)
        firstLaunch.openActiveCollectionImage()
        try await waitUntil("the first image") {
            firstLaunch.sourceName == imageURL.lastPathComponent
        }
        firstLaunch.updateDocument { $0.adjustments = [.exposure(ev: 0.8)] }
        let flushResult = await firstLaunch.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        await firstLaunch.shutdown()

        let secondSession = try PortableLibrarySession(at: packageURL)
        let secondLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: secondSession
        )
        secondLaunch.collection.loadPortableAssets(try secondSession.materializedAssets())
        await secondLaunch.collection.scanCompletion()
        secondLaunch.collection.setSelection(at: 0)
        secondLaunch.openActiveCollectionImage()
        try await waitUntil("the restored image") {
            secondLaunch.sourceName == imageURL.lastPathComponent
                && secondLaunch.document.adjustments == [.exposure(ev: 0.8)]
        }
    }

    func testNoiseInspectorEditsSurviveAPackageRelaunch() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "noise-relaunch.png", in: tempDirectory
        )
        let packageURL = tempDirectory.appendingPathComponent("NoiseRelaunch.kromoralibrary")
        let firstSession = try PortableLibrarySession(at: packageURL)
        _ = try firstSession.importURLs([imageURL])

        let firstLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: firstSession
        )
        firstLaunch.collection.loadPortableAssets(try firstSession.materializedAssets())
        await firstLaunch.collection.scanCompletion()
        firstLaunch.collection.setSelection(at: 0)
        firstLaunch.openActiveCollectionImage()
        try await waitUntil("the first image") { firstLaunch.sourceImage != nil }
        firstLaunch.detailBinding(for: .luminanceNoise).wrappedValue = 70
        firstLaunch.detailBinding(for: .colorNoise).wrappedValue = 35
        let flushResult = await firstLaunch.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        await firstLaunch.shutdown()

        let secondSession = try PortableLibrarySession(at: packageURL)
        let secondLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: secondSession
        )
        secondLaunch.collection.loadPortableAssets(try secondSession.materializedAssets())
        await secondLaunch.collection.scanCompletion()
        secondLaunch.collection.setSelection(at: 0)
        secondLaunch.openActiveCollectionImage()
        try await waitUntil("the restored Noise Reduction edit") {
            secondLaunch.sourceName == imageURL.lastPathComponent
                && secondLaunch.document.effects.detail.luminanceNoise == 70
                && secondLaunch.document.effects.detail.colorNoise == 35
        }
    }

    func testImmediateEditCanBeFlushedBeforeRelaunch() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "immediate.png", in: tempDirectory
        )
        let packageURL = tempDirectory.appendingPathComponent("Immediate.kromoralibrary")
        let firstSession = try PortableLibrarySession(at: packageURL)
        _ = try firstSession.importURLs([imageURL])
        let firstLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: firstSession
        )
        firstLaunch.collection.loadPortableAssets(try firstSession.materializedAssets())
        await firstLaunch.collection.scanCompletion()
        firstLaunch.collection.setSelection(at: 0)
        firstLaunch.openActiveCollectionImage()
        try await waitUntil("the first image") { firstLaunch.sourceImage != nil }
        firstLaunch.updateDocument {
            $0.lut = LUTSettings(lutID: LUTID(raw: "look.cube"), intensity: 0.42)
        }

        // This intentionally does not wait for editStore.status. Clean termination must provide
        // the ordering guarantee even when the edit is made immediately before Cmd-Q.
        let flushResult = await firstLaunch.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        await firstLaunch.shutdown()

        let secondSession = try PortableLibrarySession(at: packageURL)
        let secondLaunch = makeAppViewModel(
            engine: FakeRenderEngine(),
            portablePackageURL: packageURL,
            portableLibrarySession: secondSession
        )
        secondLaunch.collection.loadPortableAssets(try secondSession.materializedAssets())
        await secondLaunch.collection.scanCompletion()
        secondLaunch.collection.setSelection(at: 0)
        secondLaunch.openActiveCollectionImage()
        try await waitUntil("the flushed Look") {
            secondLaunch.sourceName == imageURL.lastPathComponent
                && secondLaunch.document.lut.intensity == 0.42
                && secondLaunch.document.lut.lutID?.raw == "look.cube"
        }
    }

    func testRapidEditsCoalesceToOneLatestSnapshotPerAsset() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "coalesced.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store()
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the coalesced image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)

        for value in stride(from: 0.0, through: 1.0, by: 0.05) {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: value)] }
        }

        XCTAssertLessThanOrEqual(viewModel.pendingPersistenceCount, 1)
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)

        let restored = container.store()
        let item = try XCTUnwrap(viewModel.collection.items.first)
        let result = await restored.load(
            for: EditSourceReference(assetID: item.id, url: item.url)
        )
        XCTAssertEqual(result.document.adjustments, [.exposure(ev: 1.0)])
        let writeCount = await store.writeCount
        XCTAssertEqual(writeCount, 1)
    }

    func testForcedFlushWaitsForAnInFlightSlowWrite() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "slow-flush.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = makeInMemoryEditStore(
            container: container, artificialWriteDelay: .milliseconds(400)
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the slow-flush image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.6)] }
        // The normal worker waits 250 ms before its first checkpoint. Yield just after that
        // checkpoint so the forced flush has to chain behind the deliberately slow write.
        try await Task.sleep(for: .milliseconds(270))

        let started = Date()
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertGreaterThanOrEqual(elapsed, 0.25)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
        let writeCount = await store.writeCount
        XCTAssertEqual(writeCount, 1)
        let restored = container.store()
        let item = try XCTUnwrap(viewModel.collection.items.first)
        let result = await restored.load(for: EditSourceReference(assetID: item.id, url: item.url))
        XCTAssertEqual(result.document.adjustments, [.exposure(ev: 0.6)])
    }

    func testFailedPersistenceRemainsDirtyUntilAForcedRetrySucceeds() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "retry.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store(failuresBeforeSuccess: 1)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the retry image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.7)] }
        let firstFlushResult = await viewModel.flushPendingWrites()
        guard case .failure = firstFlushResult else {
            return XCTFail("the configured first persistence attempt must fail")
        }
        XCTAssertEqual(viewModel.pendingPersistenceCount, 1)
        let failedWriteCount = await store.writeCount
        XCTAssertEqual(failedWriteCount, 0)

        let retryResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(retryResult, .success)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
        let writeCount = await store.writeCount
        XCTAssertEqual(writeCount, 1)
    }

    func testFailedTerminationFlushCannotApproveQuitSilently() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "failed-termination.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store(failuresBeforeSuccess: 1)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the failed-termination image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.8)] }

        let result = await viewModel.flushPendingWrites()

        guard case .failure = result else {
            return XCTFail("a failed termination flush must report failure")
        }
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(
            viewModel.pendingPersistenceCount, 1,
            "failed edits must remain dirty instead of being approved as saved")

        let retry = await viewModel.flushPendingWrites()
        XCTAssertTrue(retry.succeeded)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
    }

    /// KRMA-1065: switching away from a photo whose save failed must neither drop its edit nor
    /// leak it into the incoming photo; the retained session stays dirty until a retry lands.
    func testFailedSaveOfPhotoAIsRetainedAcrossSwitchToBAndRetrySavesOnlyA() async throws {
        let urlA = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "switch-a.png", in: tempDirectory)
        let urlB = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "switch-b.png", in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(urlA)
        try container.register(urlB)
        let store = container.store(failuresBeforeSuccess: 1)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: urlA)
        try await waitUntil("photo A") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: urlA, with: container)
        let idA = try XCTUnwrap(viewModel.maskingAssetID)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }

        // The switch is a flush barrier; the configured first write fails and A stays dirty.
        viewModel.openImage(url: urlB)
        try await waitUntil("photo B") {
            viewModel.sourceImage != nil && viewModel.document.adjustments.isEmpty
        }
        try registerLoadedPhotos(in: viewModel, url: urlB, with: container)

        XCTAssertEqual(viewModel.document, EditDocument(), "A's edit must not leak into B")
        XCTAssertEqual(
            viewModel.editedThumbnailDocument(for: idA)?.adjustments, [.exposure(ev: 0.5)],
            "A's unsaved session stays resident")

        // The background worker may already have retried; a forced flush is idempotent either way.
        let retry = await viewModel.flushPendingWrites()
        XCTAssertEqual(retry, .success)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
        let storedA = await container.store().load(
            for: EditSourceReference(assetID: idA, url: urlA))
        XCTAssertEqual(storedA.document.adjustments, [.exposure(ev: 0.5)])
        let writes = await store.writeCount
        XCTAssertEqual(writes, 1, "only A is written; B was never edited")
    }

    /// KRMA-1068: A's save is acknowledged late, after the user has navigated to B. The write-start
    /// signal proves A's snapshot is committed but unacknowledged, so A stays pinned while dirty,
    /// the late acknowledgement cannot touch B, and A's durable edit is exactly what was saved.
    func testLateAcknowledgementOfPhotoACannotChangePhotoBAndKeepsAResident() async throws {
        let urlA = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "ack-a.png", in: tempDirectory)
        let urlB = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "ack-b.png", in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(urlA)
        try container.register(urlB)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let gate = WriteAcknowledgementGate()
        let store = container.store(
            writeStartSignal: signal,
            writeAcknowledgementGate: { await gate.wait() })
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        addTeardownBlock {
            await gate.release()
            await viewModel.shutdown()
        }
        viewModel.openImage(url: urlA)
        try await waitUntil("photo A") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: urlA, with: container)
        let idA = try XCTUnwrap(viewModel.maskingAssetID)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }
        let revisionA = viewModel.editorDocument.revision(for: idA)

        // Navigation forces A's save. B's stored read queues behind that barrier.
        viewModel.openImage(url: urlB)
        let didStartWrite = await waitForWriteStart(started)
        XCTAssertTrue(didStartWrite, "timed out waiting for A's durable write")

        XCTAssertEqual(viewModel.pendingPersistenceCount, 1, "A is committed but unacknowledged")
        XCTAssertEqual(
            viewModel.editorDocument.session(for: idA)?.document.adjustments,
            [.exposure(ev: 0.5)], "A stays pinned while dirty")
        XCTAssertEqual(viewModel.editorDocument.revision(for: idA), revisionA)

        try await waitUntil("photo B while A's write is unacknowledged") {
            viewModel.sourceImage != nil && viewModel.sourceName == urlB.lastPathComponent
                && !viewModel.admissionStoredEditsResolved
        }
        try registerLoadedPhotos(in: viewModel, url: urlB, with: container)
        let idB = try XCTUnwrap(viewModel.maskingAssetID)
        XCTAssertNotEqual(idA, idB)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 1)
        XCTAssertEqual(viewModel.document, EditDocument(), "A's pending acknowledgement must not change B")

        await gate.release()
        try await waitUntil("B's stored edit adoption") {
            viewModel.admissionStoredEditsResolved
        }
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0, "the acknowledgement has landed")
        XCTAssertEqual(viewModel.document, EditDocument(), "A's acknowledgement must not change B")
        XCTAssertEqual(
            viewModel.editorDocument.revision(for: idA), revisionA,
            "an acknowledgement is not an edit and must not advance A's revision fence")
        XCTAssertEqual(viewModel.editorDocument.session(for: idB)?.document, EditDocument())

        let storedA = await container.store().load(for: EditSourceReference(assetID: idA, url: urlA))
        XCTAssertEqual(storedA.document.adjustments, [.exposure(ev: 0.5)])
        let storedB = await container.store().load(for: EditSourceReference(assetID: idB, url: urlB))
        XCTAssertEqual(storedB.document, EditDocument())
        let writes = await store.writeCount
        XCTAssertEqual(writes, 1, "only A is written")
    }

    /// KRMA-1068: a category-limited paste lands on a cold photo while its stored read is still
    /// queued behind another photo's held save. The stored read, when it arrives, is fenced out by
    /// the revision the paste advanced, so the pasted document wins and only the copied category
    /// was transferred.
    func testCategoryPasteDuringPendingStoredAdoptionSurvivesTheLateRead() async throws {
        let urlA = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "paste-a.png", in: tempDirectory)
        let urlB = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "paste-b.png", in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(urlA)
        try container.register(urlB)

        // Give B a durable edit, then relaunch so B is cold (no resident session).
        let seed = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        seed.openImage(url: urlB)
        try await waitUntil("seed photo B") { seed.sourceImage != nil }
        try registerLoadedPhotos(in: seed, url: urlB, with: container)
        let idB = try XCTUnwrap(seed.maskingAssetID)
        seed.updateDocument { $0.adjustments = [.vibrance(amount: 0.2)] }
        let seeded = await seed.flushPendingWrites()
        XCTAssertEqual(seeded, .success)
        await seed.shutdown()

        let (started, signal) = AsyncStream<Void>.makeStream()
        let gate = WriteAcknowledgementGate()
        let store = container.store(
            writeStartSignal: signal,
            writeAcknowledgementGate: { await gate.wait() })
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        addTeardownBlock {
            await gate.release()
            await viewModel.shutdown()
        }
        viewModel.openImage(url: urlA)
        try await waitUntil("photo A") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: urlA, with: container)
        let idA = try XCTUnwrap(viewModel.maskingAssetID)
        viewModel.updateDocument {
            $0.adjustments = [.exposure(ev: 0.5), .vibrance(amount: 0.9)]
        }
        viewModel.selectiveCopyCategories = [.light]
        viewModel.confirmSelectiveCopy()
        XCTAssertNil(viewModel.editorDocument.session(for: idB), "B starts cold")

        // A's save is committed but unacknowledged, so B's stored read cannot have completed.
        viewModel.openImage(url: urlB)
        let didStartWrite = await waitForWriteStart(started)
        XCTAssertTrue(didStartWrite, "timed out waiting for A's durable write")
        try await waitUntil("photo B to begin loading") {
            viewModel.sourceName == urlB.lastPathComponent
        }
        XCTAssertFalse(viewModel.admissionStoredEditsResolved, "B's stored adoption is pending")
        XCTAssertEqual(viewModel.pendingPersistenceCount, 1)
        XCTAssertNotNil(viewModel.editorDocument.session(for: idA), "A stays pinned while dirty")
        let revisionBeforePaste = viewModel.editorDocument.revision(for: idB)

        // The paste reads B's saved document as its base, so B keeps its color category and gains
        // only the copied Light category.
        let expected = EditDocument(adjustments: [.exposure(ev: 0.5), .vibrance(amount: 0.2)])
        viewModel.pasteEdits()
        await viewModel.editClipboardWorkflow.waitForPendingPaste()
        XCTAssertEqual(viewModel.editorDocument.session(for: idB)?.document, expected)
        XCTAssertGreaterThan(viewModel.editorDocument.revision(for: idB), revisionBeforePaste)
        let revisionAfterPaste = viewModel.editorDocument.revision(for: idB)
        XCTAssertFalse(viewModel.admissionStoredEditsResolved, "the stored adoption remains pending")

        // Release the explicit write gate: B's late stored read now arrives and must be fenced out.
        await gate.release()
        try await waitUntil("B's stored adoption to resolve") {
            viewModel.admissionStoredEditsResolved
        }
        XCTAssertEqual(viewModel.editorDocument.session(for: idB)?.document, expected)
        XCTAssertEqual(
            viewModel.editorDocument.revision(for: idB), revisionAfterPaste,
            "the late read must not re-adopt over the pasted session")
        XCTAssertEqual(
            viewModel.document, expected,
            "the Edit panel reflects the merged saved document and pasted category")

        // A separate edit composes on the merged document instead of replacing it with identity.
        viewModel.updateDocument { $0.color.saturation = 12 }
        let composed = EditDocument(
            color: .init(saturation: 12),
            adjustments: [.exposure(ev: 0.5), .vibrance(amount: 0.2)]
        )
        XCTAssertEqual(viewModel.document, composed)

        let flushed = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushed, .success)
        let storedB = await container.store().load(for: EditSourceReference(assetID: idB, url: urlB))
        XCTAssertEqual(storedB.document, composed)
        let storedA = await container.store().load(for: EditSourceReference(assetID: idA, url: urlA))
        XCTAssertEqual(
            storedA.document.adjustments, [.exposure(ev: 0.5), .vibrance(amount: 0.9)],
            "the copy source keeps every category")
    }

    func testCancelledFlushIsReportedDistinctly() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "cancelled-flush.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store(artificialWriteDelay: .milliseconds(250))
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the cancelled-flush image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.2)] }

        let flush = Task { @MainActor in await viewModel.flushPendingWrites() }
        try await Task.sleep(for: .milliseconds(20))
        flush.cancel()
        let result = await flush.value

        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(viewModel.pendingPersistenceCount <= 1)
    }

    func testRacedFlushReportsSuccessAfterReplacementDrainsQueue() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "raced-flush.png", in: tempDirectory
        )
        let (writeStarted, writeStartedContinuation) = AsyncStream<Void>.makeStream()
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store(
            artificialWriteDelay: .milliseconds(100),
            writeStartSignal: writeStartedContinuation
        )
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: store)
        viewModel.openImage(url: imageURL)
        try await waitUntil("the raced-flush image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.4)] }

        let firstFlush = Task { @MainActor in await viewModel.flushPendingWrites() }
        // The store signals after the atomic write and before its non-blocking test delay, so this
        // synchronization point proves the first worker is in flight and its snapshot is durable.
        let didStart = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                var iterator = writeStarted.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        XCTAssertTrue(didStart, "timed out waiting for the first durable write")
        let writesBeforeReplacement = await store.writeCount
        XCTAssertEqual(writesBeforeReplacement, 1)

        // The first flush is awaiting an in-flight write. The second flush cancels and replaces
        // that worker. The first worker has already made the snapshot durable, so its cancellation
        // result arrives with an empty queue; flush must map that result to success.
        let replacementFlush = Task { @MainActor in await viewModel.flushPendingWrites() }
        let replacementResult = await replacementFlush.value
        let firstResult = await firstFlush.value

        XCTAssertTrue(replacementResult.succeeded)
        XCTAssertEqual(firstResult, .success)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
        let writeCount = await store.writeCount
        XCTAssertEqual(writeCount, 1)
    }

    func testLongGestureCheckpointsIntermediateSnapshotsBeforeFinalFlush() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "long-gesture.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store()
        let gate = CheckpointGate()
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(), editStore: store,
            persistenceCheckpointWait: { await gate.wait() }
        )
        viewModel.openImage(url: imageURL)
        try await waitUntil("the long-gesture image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        let reference = try XCTUnwrap(viewModel.admissionActiveSourceReference)

        viewModel.beginUndoGrouping()
        // Each checkpoint is released explicitly, so scheduling load cannot change the count.
        for (index, value) in [0.1, 0.2, 0.3].enumerated() {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: value)] }
            try await pollUntil("checkpoint \(index + 1) to be waiting") { await gate.waiterCount == 1 }
            await gate.release()
            try await pollUntil("intermediate write \(index + 1)") { await store.writeCount == index + 1 }
        }

        let intermediateWriteCount = await store.writeCount
        XCTAssertGreaterThan(intermediateWriteCount, 1, "intermediate checkpoints must be durable before mouse-up")

        // The last drag value is only durable after the undo group ends and forces its final snapshot.
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.4)] }
        try await pollUntil("the final checkpoint wait") { await gate.waiterCount == 1 }
        let beforeFlush = await store.writeCount
        XCTAssertEqual(beforeFlush, 3)
        viewModel.endUndoGrouping()
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        XCTAssertEqual(viewModel.pendingPersistenceCount, 0)
        let finalWriteCount = await store.writeCount
        XCTAssertEqual(finalWriteCount, 4)
        let restored = await store.load(for: reference)
        XCTAssertEqual(restored.document.adjustments, [.exposure(ev: 0.4)])
    }

    func testContinuousGestureIsOneUndoAndRedoStep() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "gesture-history.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        addTeardownBlock { await viewModel.shutdown() }
        viewModel.openImage(url: imageURL)
        try await waitUntil("the gesture-history image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)

        let initialDepth = viewModel.undoDepth
        viewModel.beginUndoGrouping()
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.1)] }
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.2)] }
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.3)] }
        viewModel.endUndoGrouping()

        XCTAssertEqual(viewModel.undoDepth, initialDepth + 1)
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.3)])
        viewModel.undo()
        XCTAssertEqual(viewModel.document, EditDocument())
        XCTAssertFalse(viewModel.canUndo)
        XCTAssertTrue(viewModel.canRedo)

        viewModel.redo()
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.3)])
        XCTAssertTrue(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)

        let id = try XCTUnwrap(viewModel.maskingAssetID)
        let stored = await container.store().load(for: EditSourceReference(assetID: id, url: imageURL))
        XCTAssertEqual(stored.document.adjustments, [.exposure(ev: 0.3)])
    }

    /// Two photos opened through the grid's open action, the path the mobile shell uses.
    private func makeTwoPhotoLibrary(
        prefix: String
    ) async throws -> (AppViewModel, EditPackageFixture, ImageCollection.Item, ImageCollection.Item) {
        for suffix in ["a", "b"] {
            _ = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "\(prefix)-\(suffix).png", in: tempDirectory)
        }
        let container = makeEditPackageFixture()
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        addTeardownBlock { await viewModel.shutdown() }
        viewModel.collection.loadFromFolder(tempDirectory)
        await viewModel.collection.scanCompletion()
        let items = viewModel.collection.items.sorted { $0.displayName < $1.displayName }
        XCTAssertEqual(items.count, 2)
        for item in items { try container.register(item) }
        viewModel.openLibraryImageForEditing(assetID: items[0].id)
        try await waitUntil("photo A") { viewModel.sourceImage != nil }
        return (viewModel, container, items[0], items[1])
    }

    private func storedDocument(
        for item: ImageCollection.Item, in container: EditPackageFixture
    ) async throws -> EditDocument {
        let url = try XCTUnwrap(item.url)
        return await container.store().load(
            for: EditSourceReference(
                assetID: item.id, portableIdentity: item.asset.source.portableIdentity, url: url)
        ).document
    }

    /// KRMA-1335: a touch device can open another photo while a slider drag is still active.
    func testSwitchingDuringAnOpenGestureKeepsTheEditAndItsUndoOnTheOldPhoto() async throws {
        let (viewModel, container, itemA, itemB) = try await makeTwoPhotoLibrary(prefix: "gesture")

        viewModel.beginUndoGrouping()
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }
        viewModel.openLibraryImageForEditing(assetID: itemB.id)
        try await waitUntil("photo B") {
            viewModel.activeSourceReference?.assetID == itemB.id && viewModel.sourceImage != nil
        }

        XCTAssertEqual(viewModel.document, EditDocument(), "A's gesture must not leak into B")
        XCTAssertFalse(viewModel.canUndo, "B has no history")
        // The control releases after the switch.
        viewModel.endUndoGrouping()
        XCTAssertEqual(viewModel.document, EditDocument())
        XCTAssertEqual(
            viewModel.editorDocument.session(for: itemA.id)?.history.undoCount, 1,
            "A keeps the gesture as one undo step")
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        let storedA = try await storedDocument(for: itemA, in: container)
        let storedB = try await storedDocument(for: itemB, in: container)
        XCTAssertEqual(storedA.adjustments, [.exposure(ev: 0.5)])
        XCTAssertEqual(storedB, EditDocument())
    }

    /// KRMA-1335: the outgoing document stays published until the incoming source resolves, so an
    /// edit arriving in that window belongs to the outgoing photo.
    func testLateEditBeforeTheIncomingSourceResolvesStaysOnTheOldPhoto() async throws {
        let (viewModel, container, itemA, itemB) = try await makeTwoPhotoLibrary(prefix: "late")

        viewModel.openLibraryImageForEditing(assetID: itemB.id)
        XCTAssertEqual(
            viewModel.activeSourceReference?.assetID, itemA.id,
            "the edit below must arrive before B's document replaces A's")
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.7)] }
        try await waitUntil("photo B") {
            viewModel.activeSourceReference?.assetID == itemB.id && viewModel.sourceImage != nil
        }

        XCTAssertEqual(viewModel.document, EditDocument(), "a late edit must not reach B")
        XCTAssertNotEqual(
            viewModel.editorDocument.session(for: itemB.id)?.document.adjustments,
            [.exposure(ev: 0.7)])
        XCTAssertEqual(
            viewModel.editorDocument.session(for: itemA.id)?.document.adjustments,
            [.exposure(ev: 0.7)])
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        let storedA = try await storedDocument(for: itemA, in: container)
        let storedB = try await storedDocument(for: itemB, in: container)
        XCTAssertEqual(storedA.adjustments, [.exposure(ev: 0.7)])
        XCTAssertEqual(storedB, EditDocument())
    }

    func testMissingSourceStillReportsAnActionableLoadError() async throws {
        let viewModel = makeAppViewModel(
            engine: FakeRenderEngine(),
            editStore: makeInMemoryEditStore()
        )
        let missing = tempDirectory.appendingPathComponent("gone.png")
        viewModel.openImage(url: missing)

        try await waitUntil("the missing-source error") {
            viewModel.errorMessage != nil
        }
        XCTAssertTrue(viewModel.errorMessage?.contains("gone.png") == true)
    }

    func testLateEditStoreResultCannotOverwriteAnInMemoryEdit() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "late-store.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let store = container.store()
        try await store.save(
            EditDocument(adjustments: [.exposure(ev: 0.1)]),
            for: EditSourceReference(assetID: .file(imageURL), url: imageURL)
        )
        let engine = FakeRenderEngine()
        await engine.gateSourcePreparation()
        let viewModel = makeAppViewModel(engine: engine, editStore: store)

        viewModel.openImage(url: imageURL)
        try await pollUntil("source preparation to start") { await engine.sourcePreparationCount >= 1 }
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.9)] }
        await engine.releaseSourcePreparation()

        try await waitUntil("the prepared source") { viewModel.sourceImage != nil }
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.9)])
    }

    func testDurableRestoreUndoRedoPreservesSkippedRevisionsAndSurvivesReopen() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "durable-restore.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        viewModel.openImage(url: imageURL)
        try await waitUntil("the durable restore image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)

        var revisions: [UInt64] = []
        for exposure in [0.1] {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: exposure)] }
            let flushResult = await viewModel.flushPendingWrites()
            XCTAssertEqual(flushResult, .success)
            await viewModel.editHistory.refresh()?.value
            revisions.append(viewModel.durableCurrentEditRevision)
        }
        viewModel.saveEditSnapshot(named: "Checkpoint")
        try await waitUntil("saving the named checkpoint") {
            viewModel.durableEditHistory.contains { $0.snapshotName == "Checkpoint" }
        }
        revisions.append(viewModel.durableCurrentEditRevision)
        for exposure in [0.2, 0.3, 0.4] {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: exposure)] }
            let flushResult = await viewModel.flushPendingWrites()
            XCTAssertEqual(flushResult, .success)
            await viewModel.editHistory.refresh()?.value
            revisions.append(viewModel.durableCurrentEditRevision)
        }
        let originalHistory = viewModel.durableEditHistory
        let selectedRevision = revisions[1]
        let expectedCurrent = originalHistory.last!.document
        viewModel.restoreEditRevision(selectedRevision)
        try await waitUntil("restoring the named checkpoint") {
            viewModel.durableCurrentEditRevision == selectedRevision
        }
        XCTAssertEqual(viewModel.document, originalHistory.first!.document)
        XCTAssertTrue(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)

        viewModel.undo()
        try await waitUntil("undo selecting the pre-restore revision") {
            viewModel.durableCurrentEditRevision == revisions[4]
        }
        XCTAssertEqual(viewModel.document, expectedCurrent)
        XCTAssertTrue(viewModel.canRedo)
        XCTAssertEqual(
            viewModel.durableEditHistory.map(\.revision), originalHistory.map(\.revision))
        viewModel.redo()
        try await waitUntil("redo selecting the restored revision") {
            viewModel.durableCurrentEditRevision == selectedRevision
        }
        XCTAssertEqual(viewModel.document, originalHistory.first!.document)
        XCTAssertTrue(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)
        XCTAssertEqual(
            viewModel.durableEditHistory.map(\.revision), originalHistory.map(\.revision))
        let finalFlushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(finalFlushResult, .success)
        await viewModel.shutdown()

        let reopened = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        reopened.openImage(url: imageURL)
        try await waitUntil("reopening the restored durable revision") {
            reopened.sourceImage != nil && reopened.document == originalHistory.first!.document
        }
        await reopened.editHistory.refresh()?.value
        XCTAssertEqual(reopened.durableCurrentEditRevision, selectedRevision)
        XCTAssertEqual(reopened.durableEditHistory.map(\.revision), originalHistory.map(\.revision))
        XCTAssertEqual(reopened.durableEditHistory.map(\.document), originalHistory.map(\.document))
    }

    func testRestoringCurrentRevisionDoesNotCreateUndoStepOrRevision() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "current-restore.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        viewModel.openImage(url: imageURL)
        try await waitUntil("the current restore image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }
        let flushResult = await viewModel.flushPendingWrites()
        XCTAssertEqual(flushResult, .success)
        await viewModel.editHistory.refresh()?.value
        let revision = viewModel.durableCurrentEditRevision
        let history = viewModel.durableEditHistory
        let undoDepth = viewModel.undoDepth

        viewModel.restoreEditRevision(revision)
        await Task.yield()
        XCTAssertEqual(viewModel.durableCurrentEditRevision, revision)
        XCTAssertEqual(viewModel.durableEditHistory.map(\.revision), history.map(\.revision))
        XCTAssertEqual(viewModel.undoDepth, undoDepth)
        await viewModel.shutdown()
    }

    func testDurableRestoreUndoKeepsLinkWhenSwitchingPhotos() async throws {
        let (viewModel, _, first, second) = try await makeTwoPhotoLibrary(
            prefix: "restore-switch"
        )
        for exposure in [0.1, 0.2, 0.3, 0.4] {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: exposure)] }
            let flush = await viewModel.flushPendingWrites()
            XCTAssertEqual(flush, .success)
            await viewModel.editHistory.refresh()?.value
        }
        let originalRevisions = viewModel.durableEditHistory.map(\.revision)
        let oldest = try XCTUnwrap(originalRevisions.first)
        viewModel.restoreEditRevision(oldest)
        try await waitUntil("restoring before switching photos") {
            viewModel.durableCurrentEditRevision == oldest
        }

        viewModel.openLibraryImageForEditing(assetID: second.id)
        try await waitUntil("opening the second photo") {
            viewModel.activeEditedThumbnailAssetID == second.id && viewModel.sourceImage != nil
        }
        viewModel.openLibraryImageForEditing(assetID: first.id)
        try await waitUntil("returning to the restored photo") {
            viewModel.activeEditedThumbnailAssetID == first.id && viewModel.sourceImage != nil
        }
        await viewModel.editHistory.refresh()?.value
        XCTAssertTrue(viewModel.canUndo)
        viewModel.undo()
        try await waitUntil("undo after returning to the restored photo") {
            viewModel.durableCurrentEditRevision == originalRevisions.last
        }
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.4)])
        XCTAssertEqual(viewModel.durableEditHistory.map(\.revision), originalRevisions)
        await viewModel.shutdown()
    }

    func testTwoDurableRestoresKeepEarlierUndoEntries() async throws {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "two-durable-restores.png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        viewModel.openImage(url: imageURL)
        try await waitUntil("the two-restore image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        var revisions: [UInt64] = []
        for exposure in [0.1, 0.2, 0.3, 0.4] {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: exposure)] }
            let flush = await viewModel.flushPendingWrites()
            XCTAssertEqual(flush, .success)
            await viewModel.editHistory.refresh()?.value
            revisions.append(viewModel.durableCurrentEditRevision)
        }

        viewModel.restoreEditRevision(revisions[0])
        try await waitUntil("the first restore") {
            viewModel.durableCurrentEditRevision == revisions[0]
        }
        viewModel.restoreEditRevision(revisions[2])
        try await waitUntil("the second restore") {
            viewModel.durableCurrentEditRevision == revisions[2]
        }
        viewModel.undo()
        try await waitUntil("undoing the second restore") {
            viewModel.durableCurrentEditRevision == revisions[0]
        }
        viewModel.undo()
        try await waitUntil("undoing the first restore") {
            viewModel.durableCurrentEditRevision == revisions[3]
        }
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.4)])
        XCTAssertEqual(viewModel.durableEditHistory.map(\.revision), revisions)
        await viewModel.shutdown()
    }

    /// A photo with three flushed exposure revisions (0.1, 0.2, 0.3) and a refreshed history.
    private func makeRestorableLibrary(prefix: String) async throws -> (AppViewModel, [UInt64]) {
        let imageURL = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "\(prefix).png", in: tempDirectory
        )
        let container = makeEditPackageFixture()
        try container.register(imageURL)
        let viewModel = makeAppViewModel(engine: FakeRenderEngine(), editStore: container.store())
        viewModel.openImage(url: imageURL)
        try await waitUntil("the restorable image") { viewModel.sourceImage != nil }
        try registerLoadedPhotos(in: viewModel, url: imageURL, with: container)
        var revisions: [UInt64] = []
        for exposure in [0.1, 0.2, 0.3] {
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: exposure)] }
            let flush = await viewModel.flushPendingWrites()
            XCTAssertEqual(flush, .success)
            await viewModel.editHistory.refresh()?.value
            revisions.append(viewModel.durableCurrentEditRevision)
        }
        return (viewModel, revisions)
    }

    func testUndoOfRestoreReturnsAnEditThatWasStillUnsaved() async throws {
        let (viewModel, revisions) = try await makeRestorableLibrary(prefix: "restore-unsaved")
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.4)] }
        viewModel.restoreEditRevision(revisions[0])
        try await waitUntil("restoring over an unsaved edit") {
            viewModel.durableCurrentEditRevision == revisions[0]
        }
        await viewModel.editHistory.refresh()?.value
        let listed = viewModel.durableEditHistory.map(\.revision)
        XCTAssertEqual(listed.count, 4)

        viewModel.undo()
        try await waitUntil("undo selecting the unsaved edit's revision") {
            viewModel.durableCurrentEditRevision == listed.last
        }
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.4)])
        XCTAssertEqual(viewModel.durableEditHistory.map(\.revision), listed)
        await viewModel.shutdown()
    }

    func testAnUntouchedGestureAfterRestoreWritesNothingAndKeepsTheDurableUndo() async throws {
        let (viewModel, revisions) = try await makeRestorableLibrary(prefix: "restore-idle-gesture")
        viewModel.restoreEditRevision(revisions[0])
        try await waitUntil("restoring before an idle gesture") {
            viewModel.durableCurrentEditRevision == revisions[0]
        }
        viewModel.beginUndoGrouping()
        viewModel.endUndoGrouping()
        let flush = await viewModel.flushPendingWrites()
        XCTAssertEqual(flush, .success)
        await viewModel.editHistory.refresh()?.value
        XCTAssertEqual(viewModel.durableEditHistory.map(\.revision), revisions)

        viewModel.undo()
        try await waitUntil("undo after an idle gesture") {
            viewModel.durableCurrentEditRevision == revisions[2]
        }
        XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.3)])
        await viewModel.shutdown()
    }

    func testUndoAfterAThereAndBackGestureStillReturnsThePreRestoreEdit() async throws {
        let (viewModel, revisions) = try await makeRestorableLibrary(prefix: "restore-round-trip")
        viewModel.restoreEditRevision(revisions[0])
        try await waitUntil("restoring before a round-trip gesture") {
            viewModel.durableCurrentEditRevision == revisions[0]
        }
        let restored = viewModel.document
        viewModel.beginUndoGrouping()
        viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.7)] }
        viewModel.updateDocument { $0 = restored }
        viewModel.endUndoGrouping()
        let flush = await viewModel.flushPendingWrites()
        XCTAssertEqual(flush, .success)
        await viewModel.editHistory.refresh()?.value

        XCTAssertTrue(viewModel.canUndo)
        viewModel.undo()
        try await waitUntil("undo after a round-trip gesture") {
            viewModel.document.adjustments == [.exposure(ev: 0.3)]
        }
        await viewModel.shutdown()
    }
}

/// Manually released stand-in for the persistence checkpoint interval. A cancelled waiter returns
/// immediately, matching `Task.sleep` as used by the production worker.
private actor CheckpointGate {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var waiterCount: Int { waiters.count }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        for (id, continuation) in waiters {
            waiters[id] = nil
            continuation.resume()
        }
    }

    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }
}
