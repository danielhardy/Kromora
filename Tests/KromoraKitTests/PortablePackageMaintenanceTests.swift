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
        XCTAssertLessThan(result.bytesAfter, before)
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

        XCTAssertThrowsError(
            try PortablePackageMaintenance.run(
                at: packageURL,
                options: .init(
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

        let result = try PortablePackageMaintenance.run(at: packageURL)
        XCTAssertEqual(result.thumbnails.indexedEntriesAfter, 1)
        XCTAssertLessThan(result.thumbnails.bytesAfter, oldBytes)
        let retried = try PortablePackagePackedThumbnailStore(
            at: packageURL.appendingPathComponent("Derived/Thumbnails")
        )
        XCTAssertEqual(try retried.lookup("00-live"), .found(Data(repeating: 0x6b, count: 53)))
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
            options: .init(faultInjector: PortablePackageFaultInjector(failingAt: .stage)),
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
