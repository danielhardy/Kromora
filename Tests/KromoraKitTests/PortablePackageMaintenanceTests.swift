import Foundation
import XCTest
import os.lock

@testable import KromoraKit

final class PortablePackageMaintenanceTests: TempDirectoryTestCase {

    private actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var waitingObservers: [CheckedContinuation<Void, Never>] = []
        private var hasEnteredWait = false
        private var isReleased = false

        func wait() async {
            hasEnteredWait = true
            let observers = waitingObservers
            waitingObservers.removeAll()
            for observer in observers { observer.resume() }

            guard !isReleased else { return }
            await withCheckedContinuation { waiter in
                if isReleased {
                    waiter.resume()
                } else {
                    waiters.append(waiter)
                }
            }
        }

        func waitUntilEntered() async {
            guard !hasEnteredWait else { return }
            await withCheckedContinuation { observer in
                if hasEnteredWait {
                    observer.resume()
                } else {
                    waitingObservers.append(observer)
                }
            }
        }

        func releaseAll() {
            isReleased = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    func testPackedThumbnailCompactionReclaimsStaleBytesAndKeepsLiveOffsets() throws {
        let packageURL = tempDirectory.appendingPathComponent("PackedMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let store = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        try store.append(records: [
            .init(key: "10-live", data: Data(repeating: 0x11, count: 17)),
            .init(key: "20-deleted", data: Data(repeating: 0x22, count: 19)),
            .init(key: "30-live", data: Data(repeating: 0x33, count: 23)),
        ])
        try store.append(.init(key: "10-live", data: Data(repeating: 0x44, count: 31)))
        try store.remove(keys: ["20-deleted"])
        try injectStalePackedThumbnailEntry(
            at: packageURL.appendingPathComponent("Derived/Thumbnails/index.json"),
            key: "40-stale"
        )
        let compactionStore = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )

        let lease = try PortablePackageLease.acquire(at: packageURL)
        defer { try? lease.release() }
        let before = compactionStore.physicalByteCount
        let result = try compactionStore.compact(
            package: try PortableLibraryPackage.open(at: packageURL), lease: lease
        )

        XCTAssertEqual(result.indexedEntriesBefore, 3)
        XCTAssertEqual(result.indexedEntriesAfter, 2)
        XCTAssertEqual(result.staleEntriesRemoved, 1)
        XCTAssertTrue(result.rewritten)
        XCTAssertLessThan(result.bytesAfter, before)
        // Measured, not estimated: the two live payloads read from the old packs, and every staged
        // byte is exactly what remains on disk (live packs plus the index).
        XCTAssertEqual(result.bytesRead, 31 + 23)
        XCTAssertEqual(result.bytesWritten, result.bytesAfter)
        XCTAssertEqual(
            try compactionStore.lookup("10-live"),
            .found(Data(repeating: 0x44, count: 31))
        )
        XCTAssertEqual(
            try compactionStore.lookup("30-live"),
            .found(Data(repeating: 0x33, count: 23))
        )
        XCTAssertEqual(try compactionStore.lookup("20-deleted"), .missing)
        XCTAssertEqual(try compactionStore.lookup("40-stale"), .missing)
        XCTAssertEqual(try compactionStore.coldScan(), .init(indexedEntries: 2, validEntries: 2, staleEntries: 0))
    }

    func testRevisionCompactionRetainsCurrentNewestAndProtectedRevisions() throws {
        let packageURL = tempDirectory.appendingPathComponent("RevisionMaintenance.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = tempDirectory.appendingPathComponent("revision-source.jpg")
        try Data("revision source".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        let assetID = try XCTUnwrap(imported.imported.first?.assetID)
        for index in 0..<4 {
            _ = try package.appendEditRevision(
                for: assetID,
                document: EditDocument(light: .init(exposure: Double(index))),
                lease: lease
            )
        }
        try lease.release()

        let policy = PortablePackageMaintenancePolicy(
            maximumEditRevisions: 2,
            protectedRevisions: [assetID.raw: [1]]
        )
        let result = try PortablePackageMaintenance.run(
            at: packageURL, options: .init(policy: policy)
        )

        XCTAssertEqual(result.revisions.revisionsBefore, 4)
        XCTAssertEqual(result.revisions.revisionsAfter, 3)
        XCTAssertEqual(result.revisions.revisionsRemoved, 1)
        let compacted = try PortableLibraryPackage.open(at: packageURL)
        let record = try compacted.readAssetRecord(for: assetID)
        XCTAssertEqual(record.editHistory.currentRevision, 4)
        XCTAssertEqual(record.editHistory.edits.map(\.revision), [1, 3, 4])
        XCTAssertEqual(try compacted.readEditRevision(for: assetID, revision: 1).revision, 1)
        XCTAssertEqual(try compacted.readEditRevision(for: assetID, revision: 4).revision, 4)
        XCTAssertThrowsError(try compacted.readEditRevision(for: assetID, revision: 2))
    }

    func testRevisionCompactionRetainsNamedSnapshotsAndPrunesOtherStaleRevisions() throws {
        let packageURL = tempDirectory.appendingPathComponent("NamedSnapshotMaintenance.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = tempDirectory.appendingPathComponent("named-snapshot-source.jpg")
        try Data("revision source".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        let assetID = try XCTUnwrap(imported.imported.first?.assetID)
        for revision in 1...5 {
            _ = try package.appendEditRevision(
                for: assetID,
                document: EditDocument(light: .init(exposure: Double(revision))),
                snapshotName: revision == 2 ? "Saved look" : nil,
                lease: lease
            )
        }
        try lease.release()

        let result = try PortablePackageMaintenance.run(
            at: packageURL,
            options: .init(policy: PortablePackageMaintenancePolicy(maximumEditRevisions: 2))
        )

        XCTAssertEqual(result.revisions.revisionsBefore, 5)
        XCTAssertEqual(result.revisions.revisionsAfter, 3)
        XCTAssertEqual(result.revisions.revisionsRemoved, 2)
        let compacted = try PortableLibraryPackage.open(at: packageURL)
        let record = try compacted.readAssetRecord(for: assetID)
        XCTAssertEqual(record.editHistory.edits.map(\.revision), [2, 4, 5])
        XCTAssertEqual(record.editHistory.edits.first?.isNamedSnapshot, true)
        XCTAssertEqual(
            try compacted.readEditRevision(for: assetID, revision: 2).snapshotName,
            "Saved look"
        )
        XCTAssertThrowsError(try compacted.readEditRevision(for: assetID, revision: 1))
        XCTAssertThrowsError(try compacted.readEditRevision(for: assetID, revision: 3))
    }

    func testInterruptedMaintenanceRollsBackAndCanBeRetried() throws {
        let packageURL = tempDirectory.appendingPathComponent("RetryMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let store = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        let liveData = Data(repeating: 0x5a, count: 41)
        try store.append(.init(key: "00-live", data: liveData))
        try store.append(.init(key: "00-live", data: Data(repeating: 0x6b, count: 53)))
        let oldBytes = store.physicalByteCount
        // A 41-byte replacement is far below the production reclaim threshold, so these passes
        // disable the gate to reach the publication boundary they are testing.
        let rewriteAnyway = PortablePackageMaintenancePolicy(
            minimumReclaimableThumbnailBytes: 0, minimumReclaimableThumbnailFraction: 0
        )

        XCTAssertThrowsError(
            try PortablePackageMaintenance.run(
                at: packageURL,
                options: .init(
                    policy: rewriteAnyway,
                    faultInjector: PortablePackageFaultInjector(failingAt: .publish)
                )
            )
        )
        let afterInterruption = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        XCTAssertEqual(try afterInterruption.lookup("00-live"), .found(Data(repeating: 0x6b, count: 53)))
        XCTAssertEqual(try PortablePackageTransaction.recover(at: packageURL).recoveredTransactionIDs.count, 0)
        XCTAssertEqual(afterInterruption.physicalByteCount, oldBytes)

        let result = try PortablePackageMaintenance.run(
            at: packageURL, options: .init(policy: rewriteAnyway)
        )
        XCTAssertEqual(result.thumbnails.indexedEntriesAfter, 1)
        XCTAssertLessThan(result.thumbnails.bytesAfter, oldBytes)
        let retried = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        XCTAssertEqual(try retried.lookup("00-live"), .found(Data(repeating: 0x6b, count: 53)))
    }

    func testCleanThumbnailStoreIsNeverRewrittenByMaintenance() throws {
        let packageURL = tempDirectory.appendingPathComponent("CleanThumbnailMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let thumbnails = packageURL.appendingPathComponent("Derived/Thumbnails")
        let store = try PortablePackagePackedThumbnailStore(at: thumbnails)
        try store.append(records: (0..<4).map {
            .init(key: String(format: "%02x-live", $0 * 16), data: Data(repeating: UInt8($0), count: 512))
        })
        let packsBefore = try packContents(in: thumbnails)
        XCTAssertEqual(store.spaceAccounting.reclaimableBytes, 0)

        let result = try PortablePackageMaintenance.run(at: packageURL)

        XCTAssertFalse(result.thumbnails.rewritten)
        XCTAssertEqual(result.thumbnails.bytesAfter, result.thumbnails.bytesBefore)
        XCTAssertEqual(try packContents(in: thumbnails), packsBefore)
        XCTAssertEqual(try store.lookup("00-live"), .found(Data(repeating: 0, count: 512)))
    }

    func testReclaimThresholdDeclinesSmallChurnAndAdmitsLargeChurn() throws {
        let packageURL = tempDirectory.appendingPathComponent("ThresholdMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let thumbnails = packageURL.appendingPathComponent("Derived/Thumbnails")
        let store = try PortablePackagePackedThumbnailStore(at: thumbnails)
        try store.append(records: (0..<10).map {
            .init(key: String(format: "%02x-live", $0 * 16), data: Data(repeating: UInt8($0), count: 1_000))
        })
        // Replacing one value leaves its 1,000 original bytes unaddressed in the same pack.
        try store.append(.init(key: "00-live", data: Data(repeating: 0xEE, count: 1_000)))
        let accounting = store.spaceAccounting
        XCTAssertEqual(accounting, .init(packBytes: 11_000, liveBytes: 10_000))
        XCTAssertEqual(accounting.reclaimableBytes, 1_000)

        // About 9% of the pack is reclaimable, so a 25% bound declines it, and so does a 2,000-byte
        // floor. The rewrite needs both bounds to hold.
        XCTAssertFalse(PortablePackagePackedThumbnailStore.RewriteThreshold(
            minimumBytes: 0, minimumFraction: 0.25
        ).admits(accounting))
        XCTAssertFalse(PortablePackagePackedThumbnailStore.RewriteThreshold(
            minimumBytes: 2_000, minimumFraction: 0
        ).admits(accounting))
        XCTAssertTrue(PortablePackagePackedThumbnailStore.RewriteThreshold(
            minimumBytes: 1_000, minimumFraction: 0.05
        ).admits(accounting))

        let packsBefore = try packContents(in: thumbnails)
        // Zero byte floor, so only the 25% fraction bound can be what declines this pass.
        let declined = try PortablePackageMaintenance.run(
            at: packageURL,
            options: .init(policy: .init(
                minimumReclaimableThumbnailBytes: 0, minimumReclaimableThumbnailFraction: 0.25
            ))
        )
        XCTAssertFalse(declined.thumbnails.rewritten)
        XCTAssertEqual(try packContents(in: thumbnails), packsBefore)

        let bytesBeforeRewrite = store.physicalByteCount
        let admitted = try PortablePackageMaintenance.run(
            at: packageURL,
            options: .init(policy: .init(
                minimumReclaimableThumbnailBytes: 1_000, minimumReclaimableThumbnailFraction: 0.05
            ))
        )
        XCTAssertTrue(admitted.thumbnails.rewritten)
        XCTAssertEqual(admitted.thumbnails.bytesBefore, bytesBeforeRewrite)
        XCTAssertLessThan(admitted.thumbnails.bytesAfter, admitted.thumbnails.bytesBefore)
        let reopened = try PortablePackagePackedThumbnailStore(at: thumbnails)
        XCTAssertEqual(try reopened.lookup("00-live"), .found(Data(repeating: 0xEE, count: 1_000)))
        XCTAssertEqual(try reopened.lookup("90-live"), .found(Data(repeating: 9, count: 1_000)))
        XCTAssertEqual(reopened.spaceAccounting.reclaimableBytes, 0)
    }

    func testCancelledThumbnailRewriteLeavesEveryLiveRecordReadable() throws {
        let packageURL = tempDirectory.appendingPathComponent("CancelledThumbnailMaintenance.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let thumbnails = packageURL.appendingPathComponent("Derived/Thumbnails")
        let store = try PortablePackagePackedThumbnailStore(at: thumbnails)
        var expected: [String: Data] = [:]
        for shard in 0..<6 {
            for slot in 0..<3 {
                let key = String(format: "%02x-slot%d", shard * 16, slot)
                expected[key] = Data(repeating: UInt8(shard * 3 + slot), count: 2_048)
            }
        }
        try store.append(records: expected.map { .init(key: $0.key, data: $0.value) })
        // Replace one value per shard so every pack has stale bytes for the rewrite to reclaim.
        for shard in 0..<6 {
            let key = String(format: "%02x-slot0", shard * 16)
            let replacement = Data(repeating: 0xAB, count: 2_048)
            try store.append(.init(key: key, data: replacement))
            expected[key] = replacement
        }
        let bytesBefore = store.physicalByteCount

        let lease = try PortablePackageLease.acquire(at: packageURL)
        // Cancel after a few records, so the pass is interrupted in the middle of one shard's stream.
        let checks = OSAllocatedUnfairLock(initialState: 0)
        XCTAssertThrowsError(try store.compact(
            package: package, lease: lease, threshold: .any,
            isCancelled: { checks.withLock { $0 += 1; return $0 > 4 } }
        )) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try lease.release()

        let reopened = try PortablePackagePackedThumbnailStore(at: thumbnails)
        for (key, data) in expected {
            XCTAssertEqual(try reopened.lookup(key), .found(data), key)
        }
        XCTAssertEqual(reopened.physicalByteCount, bytesBefore)
        XCTAssertTrue(
            try PortablePackageTransaction.recover(at: packageURL).recoveredTransactionIDs.isEmpty
        )

        // The interrupted pass left nothing published, so the next pass rewrites from the same state.
        let retryLease = try PortablePackageLease.acquire(at: packageURL)
        defer { try? retryLease.release() }
        let retried = try reopened.compact(
            package: try PortableLibraryPackage.open(at: packageURL), lease: retryLease
        )
        XCTAssertTrue(retried.rewritten)
        XCTAssertEqual(retried.indexedEntriesAfter, expected.count)
        for (key, data) in expected {
            XCTAssertEqual(try reopened.lookup(key), .found(data), key)
        }
    }

    func testMaintenanceHonorsCancellationBeforeTouchingThePackage() throws {
        let packageURL = tempDirectory.appendingPathComponent("PreCancelledMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let store = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        try store.append(.init(key: "00-live", data: Data(repeating: 1, count: 64)))
        try store.append(.init(key: "00-live", data: Data(repeating: 2, count: 64)))

        XCTAssertThrowsError(try PortablePackageMaintenance.run(
            at: packageURL,
            options: .init(policy: .init(minimumReclaimableThumbnailBytes: 0, minimumReclaimableThumbnailFraction: 0)),
            isCancelled: { true }
        )) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        // Nothing was staged and the lease was not left behind, so an exclusive owner can take it.
        let lease = try PortablePackageLease.acquire(at: packageURL)
        try lease.release()
        XCTAssertEqual(try store.lookup("00-live"), .found(Data(repeating: 2, count: 64)))
    }

    private func packContents(in directory: URL) throws -> [String: Data] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: urls.filter { $0.pathExtension == "pack" }.map {
            ($0.lastPathComponent, try Data(contentsOf: $0))
        })
    }

    // MARK: Packed thumbnails beside a live writer

    /// Two instances on one package, as in the app: the runtime store that appends, removes and reads,
    /// and the separate compactor that maintenance opens.
    private func makePackedThumbnailPair(named name: String) throws -> (
        packageURL: URL,
        runtime: PortablePackagePackedThumbnailStore,
        compactor: PortablePackagePackedThumbnailStore
    ) {
        let packageURL = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let runtime = try reopenPackedThumbnails(packageURL)
        // The first "10-kept" is superseded by the second, leaving nine reclaimable bytes so the
        // maintenance gate admits a rewrite; a clean store is never compacted.
        try runtime.append(records: [
            .init(key: "10-kept", data: Data(repeating: 0x0f, count: 9)),
            .init(key: "10-kept", data: Data(repeating: 0x10, count: 13)),
            .init(key: "20-removed", data: Data(repeating: 0x20, count: 17)),
        ])
        return (packageURL, runtime, try reopenPackedThumbnails(packageURL))
    }

    private func reopenPackedThumbnails(_ packageURL: URL) throws -> PortablePackagePackedThumbnailStore {
        try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
    }

    private func compactThumbnails(
        _ compactor: PortablePackagePackedThumbnailStore,
        at packageURL: URL,
        faultInjector: PortablePackageFaultInjector? = nil,
        afterPlanning: (() throws -> Void)? = nil
    ) throws -> PortablePackagePackedThumbnailStore.CompactionResult {
        let lease = try PortablePackageLease.acquire(at: packageURL)
        defer { try? lease.release() }
        return try compactor.compact(
            package: try PortableLibraryPackage.open(at: packageURL), lease: lease,
            faultInjector: faultInjector, afterPlanning: afterPlanning
        )
    }

    func testCompactionPublishesWritesThatLandAfterPlanning() throws {
        let fixture = try makePackedThumbnailPair(named: "PlanningWriter")
        var planningPasses = 0
        let result = try compactThumbnails(fixture.compactor, at: fixture.packageURL) {
            // The first pass plans without "30-late"; that append invalidates its publication, so
            // the second pass plans again and publishes. The hook appends only once.
            planningPasses += 1
            guard planningPasses == 1 else { return }
            try fixture.runtime.append(records: [
                .init(key: "30-late", data: Data(repeating: 0x30, count: 19)),
            ])
        }

        XCTAssertEqual(planningPasses, 2)
        XCTAssertEqual(result.indexedEntriesAfter, 3)
        let reopened = try reopenPackedThumbnails(fixture.packageURL)
        XCTAssertEqual(try reopened.lookup("10-kept"), .found(Data(repeating: 0x10, count: 13)))
        XCTAssertEqual(try reopened.lookup("20-removed"), .found(Data(repeating: 0x20, count: 17)))
        XCTAssertEqual(try reopened.lookup("30-late"), .found(Data(repeating: 0x30, count: 19)))

        // The live instance still holds the pre-compaction index. Its next write must refresh first,
        // or it would publish stale offsets over the compacted index and drop the new record.
        try fixture.runtime.append(records: [
            .init(key: "40-after", data: Data(repeating: 0x40, count: 23)),
        ])
        let afterWrite = try reopenPackedThumbnails(fixture.packageURL)
        XCTAssertEqual(try afterWrite.lookup("10-kept"), .found(Data(repeating: 0x10, count: 13)))
        XCTAssertEqual(try afterWrite.lookup("30-late"), .found(Data(repeating: 0x30, count: 19)))
        XCTAssertEqual(try afterWrite.lookup("40-after"), .found(Data(repeating: 0x40, count: 23)))
        XCTAssertEqual(try afterWrite.coldScan().staleEntries, 0)
    }

    func testCompactionDoesNotResurrectRecordRemovedAfterPlanning() throws {
        let fixture = try makePackedThumbnailPair(named: "PlanningRemoval")
        var removed = false
        _ = try compactThumbnails(fixture.compactor, at: fixture.packageURL) {
            guard !removed else { return }
            removed = true
            try fixture.runtime.remove(keys: ["20-removed"])
        }

        XCTAssertTrue(removed)
        let reopened = try reopenPackedThumbnails(fixture.packageURL)
        XCTAssertEqual(try reopened.lookup("20-removed"), .missing)
        XCTAssertEqual(try reopened.lookup("10-kept"), .found(Data(repeating: 0x10, count: 13)))
        XCTAssertEqual(try reopened.coldScan(), .init(indexedEntries: 1, validEntries: 1, staleEntries: 0))
    }

    func testCompactionFinishesWhenWritersKeepWinning() throws {
        let fixture = try makePackedThumbnailPair(named: "ChurningWriters")
        var churnKeys: [String] = []
        let result = try compactThumbnails(fixture.compactor, at: fixture.packageURL) {
            // Every optimistic attempt sees a new record, so the pass must fall back to publishing
            // under the lock instead of looping.
            let key = "5\(churnKeys.count)-churn"
            churnKeys.append(key)
            try fixture.runtime.append(records: [
                .init(key: key, data: Data(repeating: 0x50, count: 11)),
            ])
        }

        XCTAssertFalse(churnKeys.isEmpty)
        XCTAssertEqual(result.indexedEntriesAfter, 2 + churnKeys.count)
        let reopened = try reopenPackedThumbnails(fixture.packageURL)
        for key in churnKeys {
            XCTAssertEqual(try reopened.lookup(key), .found(Data(repeating: 0x50, count: 11)))
        }
        XCTAssertEqual(try reopened.lookup("10-kept"), .found(Data(repeating: 0x10, count: 13)))
    }

    func testReadsDuringPlanningReturnThePriorGeneration() throws {
        let fixture = try makePackedThumbnailPair(named: "PlanningReads")
        var observed: PortablePackagePackedThumbnailStore.LookupResult?
        _ = try compactThumbnails(fixture.compactor, at: fixture.packageURL) {
            guard observed == nil else { return }
            observed = try fixture.runtime.lookup("10-kept")
        }

        XCTAssertEqual(observed, .found(Data(repeating: 0x10, count: 13)))
    }

    func testFailedPublicationLeavesThePriorGenerationUsableForLiveWriters() throws {
        let fixture = try makePackedThumbnailPair(named: "FailedPublication")
        XCTAssertThrowsError(
            try compactThumbnails(
                fixture.compactor, at: fixture.packageURL,
                faultInjector: PortablePackageFaultInjector(failingAt: .publish)
            )
        )

        try fixture.runtime.append(records: [
            .init(key: "30-late", data: Data(repeating: 0x30, count: 19)),
        ])
        XCTAssertEqual(try fixture.runtime.lookup("10-kept"), .found(Data(repeating: 0x10, count: 13)))
        XCTAssertEqual(try fixture.runtime.lookup("30-late"), .found(Data(repeating: 0x30, count: 19)))

        _ = try compactThumbnails(fixture.compactor, at: fixture.packageURL)
        let reopened = try reopenPackedThumbnails(fixture.packageURL)
        XCTAssertEqual(try reopened.lookup("20-removed"), .found(Data(repeating: 0x20, count: 17)))
        XCTAssertEqual(try reopened.lookup("30-late"), .found(Data(repeating: 0x30, count: 19)))
        XCTAssertEqual(try reopened.coldScan().staleEntries, 0)
    }

    func testMaintenanceSweepsOrphanedQuarantineDirectoryFromAnInterruptedPass() throws {
        let packageURL = tempDirectory.appendingPathComponent("OrphanMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let orphanURL = packageURL.appendingPathComponent(
            "Recovery/Quarantine/Maintenance/interrupted-pass", isDirectory: true
        )
        try FileManager.default.createDirectory(at: orphanURL, withIntermediateDirectories: true)
        try Data("orphaned sidecar".utf8).write(
            to: orphanURL.appendingPathComponent("stale.json")
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanURL.path))
        _ = try PortablePackageMaintenance.run(at: packageURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
    }

    // MARK: Maintenance beside live transactions

    private struct RevisionedAsset: Sendable {
        let url: URL
        let package: PortableLibraryPackage
        let assetID: PortablePhotoAssetID
        let lease: PortablePackageLease
    }

    /// Parks an operation the first time it reaches one transaction boundary, until the test releases
    /// it. A competing writer can then run while the parked transaction holds its staged or
    /// half-published state.
    private final class BoundaryPark: Sendable {
        let injector: PortablePackageFaultInjector
        private let reached: DispatchSemaphore
        private let resume: DispatchSemaphore

        init(_ boundary: PortablePackageTransactionBoundary) {
            let reached = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let parkedOnce = OSAllocatedUnfairLock(initialState: false)
            self.reached = reached
            self.resume = resume
            injector = PortablePackageFaultInjector(hook: { reachedBoundary in
                guard reachedBoundary == boundary else { return }
                let isFirst = parkedOnce.withLock { parked -> Bool in
                    guard !parked else { return false }
                    parked = true
                    return true
                }
                guard isFirst else { return }
                reached.signal()
                _ = resume.wait(timeout: .now() + 30)
            })
        }

        func waitUntilParked(timeout: TimeInterval = 10) -> Bool {
            reached.wait(timeout: .now() + timeout) == .success
        }

        func release() { resume.signal() }
    }

    /// Runs blocking package work off the test thread so the test can interleave another writer.
    private final class BackgroundOperation<Value: Sendable>: Sendable {
        private let finished = DispatchGroup()
        private let outcome = OSAllocatedUnfairLock<Result<Value, any Error>?>(initialState: nil)

        init(_ work: @escaping @Sendable () throws -> Value) {
            finished.enter()
            DispatchQueue.global().async { [self] in
                let result: Result<Value, any Error> = Result { try work() }
                outcome.withLock { $0 = result }
                finished.leave()
            }
        }

        func hasFinished(within timeout: TimeInterval) -> Bool {
            finished.wait(timeout: .now() + timeout) == .success
        }

        func value(timeout: TimeInterval = 30) throws -> Value {
            guard hasFinished(within: timeout), let result = outcome.withLock({ $0 }) else {
                throw BackgroundTimeout()
            }
            return try result.get()
        }
    }

    private struct BackgroundTimeout: Error {}

    private func makeRevisionedAsset(named name: String, revisions: Int) throws -> RevisionedAsset {
        let url = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: url)
        let sourceURL = tempDirectory.appendingPathComponent("\(name)-source.jpg")
        try Data("revision source \(name)".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: url)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        let assetID = try XCTUnwrap(imported.imported.first?.assetID)
        for index in 0..<revisions {
            _ = try package.appendEditRevision(
                for: assetID, document: EditDocument(light: .init(exposure: Double(index))),
                lease: lease
            )
        }
        return RevisionedAsset(url: url, package: package, assetID: assetID, lease: lease)
    }

    private func assertEveryPointerReadable(
        _ package: PortableLibraryPackage, _ assetID: PortablePhotoAssetID
    ) throws {
        for pointer in try package.readAssetRecord(for: assetID).editHistory.edits {
            _ = try package.readEditRevision(for: assetID, revision: pointer.revision)
        }
    }

    /// An edit parked mid-transaction under the same live lease as maintenance must not be rolled back
    /// by that maintenance, and maintenance must not publish a plan over it. The edit lands at the
    /// next revision, and a later pass compacts from the new head.
    private func assertEditParkedDuringMaintenanceSettles(
        at boundary: PortablePackageTransactionBoundary
    ) throws {
        let asset = try makeRevisionedAsset(named: "ParkedEdit-\(boundary.rawValue)", revisions: 4)
        defer { try? asset.lease.release() }
        let policy = PortablePackageMaintenancePolicy(maximumEditRevisions: 2)
        let park = BoundaryPark(boundary)
        let edit = BackgroundOperation {
            try asset.package.appendEditRevision(
                for: asset.assetID, document: EditDocument(light: .init(exposure: 9)),
                lease: asset.lease, faultInjector: park.injector
            )
        }
        XCTAssertTrue(park.waitUntilParked(), "the edit should reach \(boundary.rawValue)")

        let maintenance = BackgroundOperation {
            try PortablePackageMaintenance.run(
                at: asset.url, options: .init(policy: policy), lease: asset.lease
            )
        }
        // Maintenance plans, then waits for the writer lock. Giving it time to reach the lock only
        // makes a regression more likely to show; the assertions hold whatever the timing.
        Thread.sleep(forTimeInterval: 0.2)
        park.release()

        let sidecar = try edit.value()
        XCTAssertEqual(sidecar.native.revision, 5)
        _ = try maintenance.value()

        let package = try PortableLibraryPackage.open(at: asset.url)
        let record = try package.readAssetRecord(for: asset.assetID)
        XCTAssertEqual(record.editHistory.currentRevision, 5)
        XCTAssertEqual(
            try package.readEditSidecar(for: asset.assetID, revision: 5).native, sidecar.native
        )
        try assertEveryPointerReadable(package, asset.assetID)

        _ = try PortablePackageMaintenance.run(
            at: asset.url, options: .init(policy: policy), lease: asset.lease
        )
        let edits = try package.readAssetRecord(for: asset.assetID).editHistory.edits
        XCTAssertEqual(edits.map(\.revision), [4, 5])
        try assertEveryPointerReadable(package, asset.assetID)
    }

    func testEditParkedAtStagingSettlesWhileMaintenanceRuns() throws {
        try assertEditParkedDuringMaintenanceSettles(at: .stage)
    }

    func testEditParkedDuringPublicationSettlesWhileMaintenanceRuns() throws {
        try assertEditParkedDuringMaintenanceSettles(at: .publish)
    }

    /// Compaction plans from the history it scanned, then revalidates and publishes under the writer lock.
    /// An edit gated into the gap between scan and publication must wait for that publication, so it
    /// lands after the compacted history rather than being dropped by it.
    func testEditGatedBetweenCompactionScanAndPublicationLandsAfterIt() throws {
        let asset = try makeRevisionedAsset(named: "GatedCompaction", revisions: 4)
        defer { try? asset.lease.release() }
        let policy = PortablePackageMaintenancePolicy(maximumEditRevisions: 2)
        let park = BoundaryPark(.stage)
        let maintenance = BackgroundOperation {
            try PortablePackageMaintenance.run(
                at: asset.url,
                options: .init(policy: policy, faultInjector: park.injector),
                lease: asset.lease
            )
        }
        XCTAssertTrue(park.waitUntilParked(), "compaction should reach its publication")

        let edit = BackgroundOperation {
            try asset.package.appendEditRevision(
                for: asset.assetID, document: EditDocument(light: .init(exposure: 9)),
                lease: asset.lease
            )
        }
        XCTAssertFalse(
            edit.hasFinished(within: 0.3),
            "an edit must wait for the compaction publication it would otherwise land between"
        )
        park.release()

        XCTAssertEqual(try maintenance.value().revisions.revisionsRemoved, 2)
        XCTAssertEqual(try edit.value().native.revision, 5)

        let package = try PortableLibraryPackage.open(at: asset.url)
        let record = try package.readAssetRecord(for: asset.assetID)
        XCTAssertEqual(record.editHistory.currentRevision, 5)
        XCTAssertEqual(record.editHistory.edits.map(\.revision), [3, 4, 5])
        try assertEveryPointerReadable(package, asset.assetID)
        for revision: UInt64 in [1, 2] {
            XCTAssertThrowsError(
                try package.readEditRevision(for: asset.assetID, revision: revision)
            )
        }
    }

    func testInterruptedRevisionCompactionRollsBackAndRetries() throws {
        let asset = try makeRevisionedAsset(named: "InterruptedCompaction", revisions: 4)
        defer { try? asset.lease.release() }
        let policy = PortablePackageMaintenancePolicy(maximumEditRevisions: 2)
        let before = try asset.package.readAssetRecord(for: asset.assetID)

        XCTAssertThrowsError(
            try PortablePackageMaintenance.run(
                at: asset.url,
                options: .init(
                    policy: policy,
                    faultInjector: PortablePackageFaultInjector(failingAt: .publish)
                ),
                lease: asset.lease
            )
        )
        let afterInterruption = try PortableLibraryPackage.open(at: asset.url)
        XCTAssertEqual(try afterInterruption.readAssetRecord(for: asset.assetID), before)
        try assertEveryPointerReadable(afterInterruption, asset.assetID)
        XCTAssertTrue(
            try PortablePackageTransaction.recover(at: asset.url).recoveredTransactionIDs.isEmpty
        )

        let result = try PortablePackageMaintenance.run(
            at: asset.url, options: .init(policy: policy), lease: asset.lease
        )
        XCTAssertEqual(result.revisions.revisionsRemoved, 2)
    }

    /// A writer that stopped after publishing, without rolling back, leaves a journal on disk once its
    /// lock is gone. The next exclusive open must replay it before the session trusts the package.
    func testReopeningAfterAnInterruptedWriterReplaysItsJournal() throws {
        let asset = try makeRevisionedAsset(named: "RestartRecovery", revisions: 1)
        let probe = "Derived/Probe/interrupted.json"
        var transaction = try asset.package.beginTransaction(
            lease: asset.lease,
            faultInjector: PortablePackageFaultInjector(failingAt: .publish)
        )
        try transaction.stage(data: Data("interrupted".utf8), at: probe)
        XCTAssertThrowsError(try transaction.commit())
        try asset.lease.release()
        let probeURL = asset.url.appendingPathComponent(probe)
        XCTAssertTrue(FileManager.default.fileExists(atPath: probeURL.path))

        let reopened = try PortableLibrarySession.acquire(at: asset.url, now: Date())
        defer { try? reopened.lease.release() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: probeURL.path))
        XCTAssertTrue(
            try PortablePackageTransaction.recover(at: asset.url).recoveredTransactionIDs.isEmpty
        )
    }

    @MainActor
    func testMaintenanceCoordinatorRetriesFailureOnTheMaintenanceLane() async throws {
        let packageURL = tempDirectory.appendingPathComponent("ScheduledMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        // One replaced thumbnail gives the pass reclaimable bytes, so the rewrite the fault sits
        // behind is actually reached.
        let thumbnails = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        try thumbnails.append(.init(key: "00-live", data: Data(repeating: 1, count: 64)))
        try thumbnails.append(.init(key: "00-live", data: Data(repeating: 2, count: 64)))
        let scheduler = ImageWorkScheduler(configuration: .init(
            maxConcurrentThumbnails: 1,
            maxQueuedThumbnails: 1,
            maxConcurrentPackageIO: 1,
            maxQueuedPackageIO: 2
        ))
        let maintenance = PortablePackageMaintenance(scheduler: scheduler)
        let outcomes = OutcomeProbe()
        let admitted = maintenance.enqueue(
            packageURL: packageURL,
            // The fault sits behind a real rewrite, so the gate must admit one even for this package.
            options: .init(
                policy: .init(minimumReclaimableThumbnailBytes: 0, minimumReclaimableThumbnailFraction: 0),
                faultInjector: PortablePackageFaultInjector(failingAt: .stage)
            ),
            retryLimit: 1
        ) { result in
            switch result {
            case .success: outcomes.record("success")
            case .failure: outcomes.record("failure")
            }
        }

        XCTAssertTrue(admitted)
        try await waitUntil("maintenance retry", timeout: 10) {
            scheduler.isIdle && outcomes.events.count == 2
        }
        XCTAssertEqual(outcomes.events, ["failure", "success"])
        XCTAssertEqual(
            scheduler.admissionLog.filter { $0.lane == .packageIO && $0.priority == .background }.count,
            2
        )
    }

    @MainActor
    func testMaintenanceCoordinatorRetriesSchedulerRejectionAfterQueueDrains() async throws {
        let packageURL = tempDirectory.appendingPathComponent("RejectedMaintenance.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let scheduler = ImageWorkScheduler(configuration: .init(
            maxConcurrentThumbnails: 1,
            maxQueuedThumbnails: 1,
            maxConcurrentPackageIO: 1,
            maxQueuedPackageIO: 0
        ))
        let gate = Gate()
        scheduler.enqueuePackageIO(
            id: .init("package-blocker"), lane: .importCopyHash,
            operation: { await gate.wait() }
        )
        await gate.waitUntilEntered()

        let maintenance = PortablePackageMaintenance(scheduler: scheduler)
        let outcomes = OutcomeProbe()
        XCTAssertFalse(
            maintenance.enqueue(packageURL: packageURL, retryLimit: 1) { result in
                switch result {
                case .success: outcomes.record("success")
                case .failure: outcomes.record("failure")
                }
            }
        )
        XCTAssertEqual(outcomes.events, ["failure"])
        XCTAssertEqual(maintenance.failureLog.count, 1)

        await gate.releaseAll()
        try await waitUntil("rejected maintenance retry", timeout: 10) {
            scheduler.isIdle && outcomes.events == ["failure", "success"]
        }
    }

    func testMaintenancePassResumesFromItsCursorWithTheSameResult() throws {
        let stepped = try makeRevisionedAsset(named: "SteppedMaintenance", revisions: 25)
        let reference = try makeRevisionedAsset(named: "ReferenceMaintenance", revisions: 25)
        let expected = try PortablePackageMaintenance.run(at: reference.url, lease: reference.lease)
        XCTAssertGreaterThan(expected.revisions.revisionsRemoved, 0)

        // Stop after the sweep and two membership shards, then resume from the cursor in a fresh run.
        let first = try PortablePackageMaintenanceRun(at: stepped.url, lease: stepped.lease)
        for _ in 0..<3 {
            XCTAssertEqual(try first.advance(isCancelled: { false }), .unit)
        }
        let cursor = first.cursor
        first.finish()

        let resumed = try PortablePackageMaintenanceRun(
            at: stepped.url, lease: stepped.lease, cursor: cursor
        )
        defer { resumed.finish() }
        var result: PortablePackageMaintenanceResult?
        while result == nil {
            if case .finished(let finished) = try resumed.advance(isCancelled: { false }) {
                result = finished
            }
        }
        XCTAssertEqual(result?.revisions, expected.revisions)
        try assertEveryPointerReadable(stepped.package, stepped.assetID)
    }

    func testCancellationStopsAPassBeforeItsNextUnit() throws {
        let asset = try makeRevisionedAsset(named: "CancelledBetweenUnits", revisions: 0)
        let pass = try PortablePackageMaintenanceRun(at: asset.url, lease: asset.lease)
        defer { pass.finish() }
        XCTAssertEqual(try pass.advance(isCancelled: { false }), .unit)
        let cursor = pass.cursor

        XCTAssertThrowsError(try pass.advance(isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(pass.cursor, cursor)
    }

    @MainActor
    func testPendingPackageJobRunsBetweenUnitsOfALongMaintenancePass() async throws {
        let reference = try makeRevisionedAsset(named: "UninterruptedMaintenance", revisions: 25)
        let expectedRemoved = try PortablePackageMaintenance.run(
            at: reference.url, lease: reference.lease
        ).revisions.revisionsRemoved
        let asset = try makeRevisionedAsset(named: "YieldingMaintenance", revisions: 25)

        let scheduler = ImageWorkScheduler(configuration: .init(
            maxConcurrentPackageIO: 1, maxQueuedPackageIO: 4
        ))
        let maintenance = PortablePackageMaintenance(scheduler: scheduler)
        let events = OutcomeProbe()
        maintenance.enqueue(packageURL: asset.url, lease: asset.lease) { result in
            switch result {
            case .success(let pass):
                events.record("maintenance removed \(pass.revisions.revisionsRemoved)")
            case .failure:
                events.record("failure")
            }
        }
        // Queued while the pass holds the lane. It can run only if the pass gives the lane up between units.
        _ = scheduler.enqueuePackageIO(id: .init("pending-import"), lane: .importCopyHash) {
            await MainActor.run { events.record("import") }
        }

        try await waitUntil("interrupted maintenance finishes", timeout: 30) {
            scheduler.isIdle && events.events.count == 2
        }
        XCTAssertGreaterThan(expectedRemoved, 0)
        XCTAssertEqual(events.events, ["import", "maintenance removed \(expectedRemoved)"])
        XCTAssertEqual(maintenance.yieldCount, 1)
        XCTAssertEqual(
            scheduler.admissionLog.map(\.id.rawValue),
            ["portable-package-maintenance", "pending-import", "portable-package-maintenance"]
        )
        // Three package-I/O starts: the pass, the import, and the pass resumed after the import.
        XCTAssertEqual(scheduler.packageIOQueueWait.admissions, 3)
        try assertEveryPointerReadable(asset.package, asset.assetID)
    }

    @MainActor
    func testPassWithoutWaitingPackageWorkNeverYieldsTheLane() async throws {
        let asset = try makeRevisionedAsset(named: "UnyieldedMaintenance", revisions: 0)
        let scheduler = ImageWorkScheduler()
        let maintenance = PortablePackageMaintenance(scheduler: scheduler)
        let events = OutcomeProbe()
        maintenance.enqueue(packageURL: asset.url, lease: asset.lease) { result in
            if case .success = result { events.record("success") }
        }

        try await waitUntil("maintenance finishes", timeout: 30) {
            scheduler.isIdle && events.events == ["success"]
        }
        XCTAssertEqual(maintenance.yieldCount, 0)
        XCTAssertEqual(scheduler.admissionLog.count, 1)
    }

    @MainActor
    func testShutdownReportsAYieldedPassAsCancelledInsteadOfResuming() async throws {
        let asset = try makeRevisionedAsset(named: "ShutdownYield", revisions: 0)
        let scheduler = ImageWorkScheduler()
        let maintenance = PortablePackageMaintenance(scheduler: scheduler)
        let events = OutcomeProbe()
        maintenance.enqueue(packageURL: asset.url, lease: asset.lease) { result in
            switch result {
            case .success: events.record("success")
            case .failure(let error): events.record("failure \(type(of: error))")
            }
        }
        _ = scheduler.enqueuePackageIO(id: .init("pending-import"), lane: .importCopyHash) {
            await MainActor.run { events.record("import") }
        }
        // The pass still yields to the queued import, but its continuation is refused.
        maintenance.shutdown()

        try await waitUntil("refused continuation is reported", timeout: 30) {
            scheduler.isIdle && events.events.count == 2
        }
        XCTAssertEqual(events.events, ["failure CancellationError", "import"])
        XCTAssertEqual(scheduler.admissionLog.map(\.id.rawValue), ["portable-package-maintenance", "pending-import"])
    }

    private final class OutcomeProbe: @unchecked Sendable {
        var events: [String] = []
        func record(_ event: String) { events.append(event) }
    }

    @MainActor
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private func injectStalePackedThumbnailEntry(at indexURL: URL, key: String) throws {
    struct Entry: Codable {
        let key: String
        let shard: Int
        let offset: UInt64
        let length: UInt64
    }
    struct IndexFile: Codable {
        let schemaVersion: Int
        var entries: [Entry]
    }

    let data = try Data(contentsOf: indexURL)
    var index = try JSONDecoder().decode(IndexFile.self, from: data)
    index.entries.append(Entry(key: key, shard: 0x40, offset: UInt64.max, length: 1))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(index).write(to: indexURL, options: .atomic)
}
