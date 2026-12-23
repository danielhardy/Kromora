import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1320: durable edit checkpoint and recovery intent. These tests drive the real package,
/// store, and coordinator; "relaunch" is a fresh store/coordinator over the same package, and
/// disk-full / failed writes are the store's injected failure seams plus the package fault
/// injector at commit boundaries.
@MainActor
final class EditPersistenceIntentTests: TempDirectoryTestCase {

    private actor WriteGate {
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

    private struct Asset {
        let container: EditPackageFixture
        let reference: EditSourceReference
        let url: URL
    }

    private func makeAsset(named name: String) throws -> Asset {
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: name, in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(url)
        return Asset(
            container: container,
            reference: EditSourceReference(assetID: .file(url), url: url),
            url: url)
    }

    private func intentURL(for asset: Asset) -> URL {
        EditPersistenceIntents.fileURL(
            for: asset.reference.portableAssetID, in: asset.container.package.rootURL)
    }

    private func conflictIntentURL(operationID: UUID, for asset: Asset) -> URL {
        asset.container.package.rootURL
            .appendingPathComponent(EditPersistenceIntents.conflictsDirectoryName, isDirectory: true)
            .appendingPathComponent("\(operationID.uuidString).json")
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

    func testEditIsPendingUntilCommitAcknowledgesAndIntentIsRemovedOnAck() async throws {
        let asset = try makeAsset(named: "pending-ack.png")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let gate = WriteGate()
        let store = asset.container.store(
            writeStartSignal: signal, writeAcknowledgementGate: { await gate.wait() })
        let coordinator = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        addTeardownBlock { await gate.release() }

        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.5)]),
            for: asset.reference, reportsStatus: true)
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .pending)

        let flush = Task { @MainActor in await coordinator.flush() }
        // The write-start signal fires after the canonical commit, before acknowledgement.
        let didStartWrite = await waitForWriteStart(started)
        XCTAssertTrue(didStartWrite, "timed out waiting for the durable write")
        XCTAssertEqual(
            coordinator.state(for: asset.reference.assetID), .pending,
            "a committed-but-unacknowledged edit is still pending, never reported saved")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: intentURL(for: asset).path),
            "the intent stays on disk until acknowledgement")

        await gate.release()
        let flushResult = await flush.value
        XCTAssertEqual(flushResult, .success)
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .acknowledged)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: intentURL(for: asset).path),
            "acknowledgement removes the intent durably")
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document.adjustments, [.exposure(ev: 0.5)])
    }

    func testFailedSaveLeavesDurableIntentThatRelaunchReplaysOnce() async throws {
        let asset = try makeAsset(named: "replay.png")
        let failingStore = asset.container.store(failuresBeforeSuccess: 1)
        let first = EditPersistenceCoordinator(store: failingStore, waitForCheckpoint: {})
        let document = EditDocument(adjustments: [.exposure(ev: 0.7)])
        first.enqueue(document, for: asset.reference, reportsStatus: true)

        guard case .failure = await first.flush() else {
            return XCTFail("the injected save failure must fail the flush")
        }
        XCTAssertEqual(first.state(for: asset.reference.assetID), .pending)
        // The accepted intent is on disk with its asset, operation, and expected base.
        let intentData = try Data(contentsOf: intentURL(for: asset))
        let intent = try EditPersistenceIntent.decoded(from: intentData)
        XCTAssertEqual(intent.assetID, asset.reference.portableAssetID)
        XCTAssertEqual(intent.expectedBaseRevision, 0)
        XCTAssertEqual(intent.document, document)
        XCTAssertTrue(intent.isIntact)
        // Nothing was acknowledged: the package still holds no revision for the asset.
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 0)

        // Relaunch: a fresh store and coordinator replay the intent exactly once.
        let second = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await second.recoverPersistedIntents()
        XCTAssertEqual(report.replayedOperationIDs, [intent.operationID])
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(second.state(for: asset.reference.assetID), .acknowledged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentURL(for: asset).path))
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document, document)
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 1)

        // A further relaunch finds no intent and writes no second revision.
        let third = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let again = await third.recoverPersistedIntents()
        XCTAssertTrue(again.replayedOperationIDs.isEmpty)
        XCTAssertTrue(again.isClean)
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 1)
    }

    func testIntentWriteFailureModelsDiskFullAndAcknowledgesNothing() async throws {
        let asset = try makeAsset(named: "disk-full.png")
        let store = asset.container.store(intentFailuresBeforeSuccess: 1)
        let coordinator = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.4)]),
            for: asset.reference, reportsStatus: true)

        guard case .failure = await coordinator.flush() else {
            return XCTFail("a failed intent write must fail the flush, not acknowledge")
        }
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .pending)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: intentURL(for: asset).path),
            "no intent was persisted, so nothing may be promised recoverable")
        let before = await asset.container.store().load(for: asset.reference)
        XCTAssertFalse(before.found, "no acknowledged revision may appear from a failed intent")

        let flushResult = await coordinator.flush()
        XCTAssertEqual(flushResult, .success)
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .acknowledged)
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document.adjustments, [.exposure(ev: 0.4)])
    }

    func testRetryAfterFailedSaveReusesOperationAndBaseAndPersistsLatestDocument() async throws {
        let asset = try makeAsset(named: "supersede.png")
        let seedStore = asset.container.store()
        try await seedStore.save(
            EditDocument(adjustments: [.exposure(ev: 0.1)]), for: asset.reference)
        let store = asset.container.store(failuresBeforeSuccess: 1)
        let coordinator = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.2)]),
            for: asset.reference, reportsStatus: true)
        guard case .failure = await coordinator.flush() else {
            return XCTFail("first attempt must fail on the injected save failure")
        }
        let firstIntent = try EditPersistenceIntent.decoded(
            from: Data(contentsOf: intentURL(for: asset)))
        XCTAssertEqual(firstIntent.expectedBaseRevision, 1)

        // A newer accepted value supersedes the failed attempt on the same base and operation.
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.3)]),
            for: asset.reference, reportsStatus: true)
        let flushResult = await coordinator.flush()
        XCTAssertEqual(flushResult, .success)

        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document.adjustments, [.exposure(ev: 0.3)])
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 2,
            "the superseded attempt and its retry produce exactly one new revision")
        let finalWriteCount = await store.writeCount
        XCTAssertEqual(finalWriteCount, 1)
    }

    func testMovedBaseTurnsRetainedEditIntoConflictAndPreservesNewerRevision() async throws {
        let asset = try makeAsset(named: "conflict-live.png")
        let seedStore = asset.container.store()
        try await seedStore.save(
            EditDocument(adjustments: [.exposure(ev: 0.1)]), for: asset.reference)

        let store = asset.container.store(failuresBeforeSuccess: 1)
        let coordinator = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.2)]),
            for: asset.reference, reportsStatus: true)
        guard case .failure = await coordinator.flush() else {
            return XCTFail("first attempt must fail on the injected save failure")
        }
        // Another writer advances the asset past the intent's base.
        try await asset.container.store().save(
            EditDocument(adjustments: [.exposure(ev: 0.9)]), for: asset.reference)

        guard case .failure = await coordinator.flush() else {
            return XCTFail("a moved base must refuse the stale save")
        }
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .conflict)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: intentURL(for: asset).path),
            "the conflicting intent is retained, not deleted or applied")
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(
            restored.document.adjustments, [.exposure(ev: 0.9)],
            "the newer acknowledged revision is preserved; no stale replay overwrote it")
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 2)

        // Explicit discard is the only way the conflicted edit leaves; its intent goes with it.
        await coordinator.discard()
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .acknowledged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentURL(for: asset).path))
        let afterDiscard = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(afterDiscard.document.adjustments, [.exposure(ev: 0.9)])
    }

    func testRelaunchReplayWithMovedBaseRetainsConflictIntent() async throws {
        let asset = try makeAsset(named: "conflict-replay.png")
        let seedStore = asset.container.store()
        try await seedStore.save(
            EditDocument(adjustments: [.exposure(ev: 0.1)]), for: asset.reference)
        let store = asset.container.store(failuresBeforeSuccess: 1)
        let first = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        first.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.2)]),
            for: asset.reference, reportsStatus: true)
        guard case .failure = await first.flush() else {
            return XCTFail("first attempt must fail on the injected save failure")
        }
        try await asset.container.store().save(
            EditDocument(adjustments: [.exposure(ev: 0.9)]), for: asset.reference)

        let relaunched = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await relaunched.recoverPersistedIntents()
        XCTAssertTrue(report.replayedOperationIDs.isEmpty)
        XCTAssertEqual(report.conflicts.count, 1)
        guard case .conflictingBase(let expected, let actual) = report.conflicts[0].reason else {
            return XCTFail(
                "expected a conflicting-base retention, got \(report.conflicts[0].reason)")
        }
        XCTAssertEqual(expected, 1)
        XCTAssertEqual(actual, 2)
        XCTAssertEqual(relaunched.state(for: asset.reference.assetID), .conflict)
        XCTAssertTrue(FileManager.default.fileExists(atPath: intentURL(for: asset).path))
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document.adjustments, [.exposure(ev: 0.9)])
    }

    func testLiveEditQuarantinesRetainedConflictBeforeReplacingAssetIntent() async throws {
        let asset = try makeAsset(named: "conflict-then-live.png")
        let seedStore = asset.container.store()
        try await seedStore.save(
            EditDocument(adjustments: [.exposure(ev: 0.1)]), for: asset.reference)

        let first = EditPersistenceCoordinator(
            store: asset.container.store(failuresBeforeSuccess: 1), waitForCheckpoint: {})
        let conflictedDocument = EditDocument(adjustments: [.exposure(ev: 0.2)])
        first.enqueue(conflictedDocument, for: asset.reference, reportsStatus: true)
        guard case .failure = await first.flush() else {
            return XCTFail("first attempt must fail on the injected save failure")
        }
        let originalIntent = try EditPersistenceIntent.decoded(
            from: Data(contentsOf: intentURL(for: asset)))
        try await asset.container.store().save(
            EditDocument(adjustments: [.exposure(ev: 0.9)]), for: asset.reference)

        let live = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let liveDocument = EditDocument(adjustments: [.exposure(ev: 0.4)])
        live.enqueue(liveDocument, for: asset.reference, reportsStatus: true)
        let liveResult = await live.flush()
        XCTAssertEqual(liveResult, .success)

        let conflictURL = conflictIntentURL(operationID: originalIntent.operationID, for: asset)
        let retained = try EditPersistenceIntent.decoded(from: Data(contentsOf: conflictURL))
        XCTAssertEqual(retained.operationID, originalIntent.operationID)
        XCTAssertEqual(retained.document, conflictedDocument)
        XCTAssertTrue(retained.isIntact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentURL(for: asset).path))

        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document, liveDocument)
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID).currentRevision, 3)
    }

    func testSupersedingOperationDoesNotQuarantineAlreadyAppliedIntent() async throws {
        let asset = try makeAsset(named: "probe.png")
        let store = asset.container.store()
        let op1 = UUID()
        _ = try await store.persistEditIntent(
            EditDocument(adjustments: [.exposure(ev: 0.6)]), for: asset.reference, operationID: op1)
        let rev = try await store.saveAcknowledged(
            EditDocument(adjustments: [.exposure(ev: 0.6)]), for: asset.reference,
            expectedBaseRevision: 0, operationID: op1)
        // KRMA-1386: in-flight supersede path: new op on committed base, slot still holds applied op1
        let op2 = UUID()
        _ = try await store.persistEditIntent(
            EditDocument(adjustments: [.exposure(ev: 0.7)]), for: asset.reference,
            operationID: op2, expectedBaseRevision: rev)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: conflictIntentURL(operationID: op1, for: asset).path),
            "applied intent was quarantined as a conflict")
    }

    func testAlreadyAppliedOperationIsAcknowledgedWithoutSecondRevision() async throws {
        let asset = try makeAsset(named: "already-applied.png")
        let store = asset.container.store()
        let document = EditDocument(adjustments: [.exposure(ev: 0.6)])
        let operationID = UUID()
        _ = try await store.persistEditIntent(
            document, for: asset.reference, operationID: operationID)
        let revision = try await store.saveAcknowledged(
            document, for: asset.reference, expectedBaseRevision: 0, operationID: operationID)
        XCTAssertEqual(revision, 1)
        // Simulate dying after the canonical commit but before intent removal: do not discard.
        let writesBeforeReplay = await store.writeCount

        // Retry through the acknowledged path is recognised as the same operation.
        let retryRevision = try await store.saveAcknowledged(
            document, for: asset.reference, expectedBaseRevision: 0, operationID: operationID)
        XCTAssertEqual(retryRevision, 1)
        let writesAfterRetry = await store.writeCount
        XCTAssertEqual(writesAfterRetry, writesBeforeReplay)

        let relaunched = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await relaunched.recoverPersistedIntents()
        XCTAssertEqual(report.alreadyAppliedOperationIDs, [operationID])
        XCTAssertTrue(report.isClean)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentURL(for: asset).path))
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 1)
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document, document)
    }

    func testInterruptedCommitAtPublishBoundaryRollsBackAndAppliesExactlyOnceAfterward()
        async throws
    {
        let asset = try makeAsset(named: "interrupted.png")
        let package = asset.container.package
        let document = EditDocument(adjustments: [.exposure(ev: 0.8)])
        let operationID = UUID()
        let injector = PortablePackageFaultInjector(failingAt: .publish)

        XCTAssertThrowsError(
            try package.commitEditRevision(
                for: asset.reference.portableAssetID, document: document,
                lease: asset.container.lease, expectedBaseRevision: 0,
                operationID: operationID, faultInjector: injector))
        XCTAssertEqual(
            try package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 0,
            "an interrupted commit must roll back to the last acknowledged revision")
        let appliedAfterInterrupt = try package.appliedRevision(
            forOperation: operationID, assetID: asset.reference.portableAssetID)
        XCTAssertNil(appliedAfterInterrupt, "the interrupted operation was never applied")

        // The same operation, persisted as an intent and retried without the fault, lands once.
        let store = asset.container.store()
        _ = try await store.persistEditIntent(
            document, for: asset.reference, operationID: operationID)
        let relaunched = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await relaunched.recoverPersistedIntents()
        XCTAssertEqual(report.replayedOperationIDs, [operationID])
        XCTAssertEqual(
            try package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 1)
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertEqual(restored.document, document)
    }

    func testTamperedIntentIsRetainedAndNeverReplayed() async throws {
        let asset = try makeAsset(named: "tampered.png")
        let store = asset.container.store()
        let intent = try await store.persistEditIntent(
            EditDocument(adjustments: [.exposure(ev: 0.5)]),
            for: asset.reference, operationID: UUID())
        // Forge a payload whose checksum no longer matches its contents.
        let encoded = try String(decoding: intent.encoded(), as: UTF8.self)
        let forged = encoded.replacingOccurrences(
            of: intent.checksum, with: String(repeating: "0", count: 64))
        XCTAssertNotEqual(forged, encoded)
        try Data(forged.utf8).write(to: intentURL(for: asset))

        let relaunched = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await relaunched.recoverPersistedIntents()
        XCTAssertTrue(report.replayedOperationIDs.isEmpty)
        XCTAssertEqual(report.conflicts.count, 1)
        guard case .checksumMismatch = report.conflicts[0].reason else {
            return XCTFail("expected checksum retention, got \(report.conflicts[0].reason)")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: intentURL(for: asset).path),
            "a damaged intent is retained for inspection, never silently dropped or applied")
        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 0)
    }

    func testLiveEditIsSavedOnlyAfterPersistedIntentReplay() async throws {
        let asset = try makeAsset(named: "ordering.png")
        let store = asset.container.store()
        // A previous process accepted this edit and died before acknowledging it.
        let pendingDocument = EditDocument(adjustments: [.exposure(ev: 0.3)])
        _ = try await store.persistEditIntent(
            pendingDocument, for: asset.reference, operationID: UUID())

        // A live edit in the new process must land on top of the replayed revision, in order.
        let coordinator = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.4)]),
            for: asset.reference, reportsStatus: true)
        let flushResult = await coordinator.flush()
        XCTAssertEqual(flushResult, .success)

        XCTAssertEqual(
            try asset.container.package.readAssetRecord(
                for: asset.reference.portableAssetID
            ).currentRevision, 2)
        let history = try asset.container.package.readEditHistory(
            for: asset.reference.portableAssetID)
        XCTAssertEqual(
            history.map(\.document.adjustments),
            [
                [.exposure(ev: 0.3)],
                [.exposure(ev: 0.4)],
            ])
        XCTAssertEqual(coordinator.state(for: asset.reference.assetID), .acknowledged)
    }

    func testDiscardRemovesIntentSoDiscardedEditDoesNotResurrectOnRelaunch() async throws {
        let asset = try makeAsset(named: "discard.png")
        let store = asset.container.store(failuresBeforeSuccess: 1)
        let coordinator = EditPersistenceCoordinator(store: store, waitForCheckpoint: {})
        coordinator.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.5)]),
            for: asset.reference, reportsStatus: true)
        guard case .failure = await coordinator.flush() else {
            return XCTFail("first attempt must fail on the injected save failure")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: intentURL(for: asset).path))

        await coordinator.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentURL(for: asset).path))

        let relaunched = EditPersistenceCoordinator(
            store: asset.container.store(), waitForCheckpoint: {})
        let report = await relaunched.recoverPersistedIntents()
        XCTAssertTrue(report.isClean)
        XCTAssertTrue(report.replayedOperationIDs.isEmpty)
        let restored = await asset.container.store().load(for: asset.reference)
        XCTAssertFalse(restored.found, "a discarded edit must not resurrect after relaunch")
    }
}
