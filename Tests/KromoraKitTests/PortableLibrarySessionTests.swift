import Foundation
import XCTest
import os.lock

@testable import KromoraKit

@MainActor
final class PortableLibrarySessionTests: TempDirectoryTestCase {
    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(10),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw TestSynchronizationError.timedOut(description, "condition did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class TestLeaseClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date

        init(_ value: Date) { self.value = value }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            value = value.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    func testDefaultPackageLivesInUserContentWithCanonicalName() {
        let packageURL = KromoraStorage.defaultPortableLibraryPackageURL
        XCTAssertEqual(packageURL.lastPathComponent, KromoraStorage.portableLibraryPackageName)
        XCTAssertEqual(
            packageURL.deletingLastPathComponent().lastPathComponent,
            KromoraStorage.userContentDirectory().lastPathComponent
        )
    }

    func testSourceFingerprintBackfillRetryGateBoundsFailuresAndResetsOnProgress() {
        var gate = SourceFingerprintBackfillRetryGate()

        XCTAssertTrue(gate.permitsAttempt)
        for failure in 1..<SourceFingerprintBackfillRetryGate.maximumConsecutiveFailures {
            gate.recordFailure()
            XCTAssertTrue(gate.permitsAttempt, "failure \(failure) should still permit a retry")
        }

        gate.recordFailure()
        XCTAssertFalse(gate.permitsAttempt, "repeated failures must stop retries for this session")

        gate.recordProgress()
        XCTAssertTrue(gate.permitsAttempt, "a committed batch allows retrying a later failure")
        XCTAssertEqual(gate.consecutiveFailures, 0)
    }

    func testStoragePolicyKeepsProjectionAndCachesOutsidePackage() {
        let packageURL = tempDirectory.appendingPathComponent("Library.kromoralibrary")
        let indexURL = KromoraStorage.indexURL(
            for: UUID(uuidString: "D90B0CF5-85E5-4E5E-AD66-3E3B44F9B8B0")!
        )
        XCTAssertTrue(indexURL.path.contains("Application Support/Kromora/Indexes"))
        XCTAssertFalse(indexURL.path.hasPrefix(packageURL.path))
        XCTAssertTrue(
            KromoraStorage.cacheDirectory(named: "Masks").path.contains("Caches/Kromora/Masks")
        )
        XCTAssertTrue(
            LatestPreviewFrameStore.packageDirectory(for: packageURL).path.hasPrefix(
                packageURL.path)
        )
        XCTAssertEqual(
            LatestPreviewFrameStore.packageDirectory(for: packageURL).deletingLastPathComponent(),
            packageURL.appendingPathComponent("Derived", isDirectory: true)
        )
    }

    func testBrowsingProjectionUsesPersistedSourceFingerprintWithoutOpeningRecords() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Fingerprint.kromoralibrary")
        let sourceURLs = try (0..<3).map { index in
            try Fixtures.writeJPEG(
                width: 16 + index, height: 12, orientation: 1,
                named: "fingerprint-\(index).jpg", in: tempDirectory
            )
        }
        let session = try PortableLibrarySession(at: packageURL)
        _ = try session.importURLs(sourceURLs, duplicatePolicy: .importAnyway)
        var reads: [PortablePhotoAssetID] = []
        session.assetRecordReadObserver = { reads.append($0) }

        let assets = try session.browsingAssets()
        XCTAssertTrue(reads.isEmpty, "fingerprinted browsing projections must not open records")
        XCTAssertEqual(assets.count, 3)
        for asset in assets {
            let record = try session.package.readAssetRecord(
                for: asset.source.portableIdentity.assetID
            )
            XCTAssertEqual(asset.source.portableIdentity, record.identity)
            XCTAssertFalse(asset.source.portableIdentity.sourceFingerprint.isBrowsingPlaceholder)
            let editAsset = try await session.materializedAsset(for: record.identity.assetID)
            XCTAssertEqual(editAsset.source.portableIdentity, asset.source.portableIdentity)
        }

        let storedIndex = try LibraryIndexProjection.load(from: session.indexURL)
        for entry in storedIndex.entries {
            XCTAssertEqual(
                entry.summary.sourceFingerprint,
                try session.package.readAssetRecord(for: entry.assetID).identity.sourceFingerprint
            )
        }
        try session.lease.release()
    }

    func testSourceFingerprintBackfillResumesAfterCommittedBatch() async throws {
        let packageURL = tempDirectory.appendingPathComponent("LegacyFingerprints.kromoralibrary")
        let sources = try (0..<3).map { index in
            try Fixtures.writeJPEG(
                width: 16 + index, height: 12, orientation: 1,
                named: "legacy-\(index).jpg", in: tempDirectory
            )
        }
        let session = try PortableLibrarySession(at: packageURL)
        _ = try session.importURLs(sources)
        let ids = session.queryController.index.entries.map(\.assetID)
        await session.shutdown()

        let package = try PortableLibraryPackage.open(at: packageURL)
        for shardName in PortableLibraryPackage.allShards {
            var shard = try package.readMembershipShard(shardName)
            for index in shard.entries.indices where ids.contains(shard.entries[index].assetID) {
                shard.entries[index].summary.sourceFingerprint = nil
            }
            try package.writeMembershipShard(shard)
        }
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let committedBatches = OSAllocatedUnfairLock(initialState: 0)
        let legacyEntry = try XCTUnwrap(
            package.readMembershipShard(PortableLibraryPackage.shard(for: ids[0])).entries
                .first { $0.assetID == ids[0] }
        )
        let browsingSource = PhotoAssetSource(
            browsingPortableAsset: ids[0],
            embeddedURL: try package.browsingOriginalURL(
                for: ids[0], displayName: legacyEntry.summary.displayName
            ),
            summary: legacyEntry.summary
        )
        XCTAssertTrue(browsingSource.portableIdentity.sourceFingerprint.isBrowsingPlaceholder)
        let legacySummaryJSON = try PackageJSONCoder.encode(legacyEntry.summary)
        XCTAssertNil(
            (try JSONSerialization.jsonObject(with: legacySummaryJSON) as? [String: Any])?[
                "sourceFingerprint"
            ],
            "nil optional summary fields remain omitted in old package encodings"
        )

        do {
            _ = try await package.repairSourceFingerprints(
                lease: lease,
                batchSize: 1,
                isCancelled: { committedBatches.withLock { $0 > 0 } },
                onBatch: { _ in committedBatches.withLock { $0 += 1 } }
            )
            XCTFail("the controlled cancellation should stop after one durable batch")
        } catch is CancellationError {
            XCTAssertEqual(committedBatches.withLock { $0 }, 1)
        }
        try lease.release()
        _ = try PortableLibraryPackage.open(at: packageURL)

        let resumedLease = try PortablePackageLease.acquire(at: packageURL)
        _ = try await package.repairSourceFingerprints(lease: resumedLease, batchSize: 1)
        for id in ids {
            let entry = try XCTUnwrap(
                package.readMembershipShard(PortableLibraryPackage.shard(for: id)).entries
                    .first { $0.assetID == id }
            )
            let record = try package.readAssetRecord(for: id)
            XCTAssertEqual(entry.summary.sourceFingerprint, record.identity.sourceFingerprint)
        }
        try resumedLease.release()
    }

    func testAsynchronousLaunchBrowsingDoesNotSuppressSessionFingerprintBackfill() async throws {
        let packageURL = tempDirectory.appendingPathComponent("LaunchFingerprint.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("LaunchFingerprint.index")
        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1,
            named: "launch-fingerprint.jpg", in: tempDirectory
        )
        let initial = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        _ = try initial.importURLs([source])
        let assetID = try XCTUnwrap(initial.queryController.index.entries.first?.assetID)
        await initial.shutdown()

        let package = try PortableLibraryPackage.open(at: packageURL)
        let shardName = PortableLibraryPackage.shard(for: assetID)
        var shard = try package.readMembershipShard(shardName)
        let entryIndex = try XCTUnwrap(shard.entries.firstIndex { $0.assetID == assetID })
        shard.entries[entryIndex].summary.sourceFingerprint = nil
        try package.writeMembershipShard(shard)
        try? FileManager.default.removeItem(at: indexURL)

        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, asynchronousIndexLoading: true
        )
        var launchPublishedBrowsingWindow = false
        session.onIndexLoadingStateChange = { state in
            guard state.isComplete else { return }
            _ = try? session.browsingWindow(pageIndex: 0)
            launchPublishedBrowsingWindow = true
        }

        for _ in 0..<20_000 {
            let current = (try? package.readMembershipShard(shardName))?
                .entries.first { $0.assetID == assetID }?.summary.sourceFingerprint
            if current != nil { break }
            await Task.yield()
        }

        XCTAssertTrue(launchPublishedBrowsingWindow)
        let repaired = try XCTUnwrap(
            package.readMembershipShard(shardName).entries
                .first { $0.assetID == assetID }?.summary.sourceFingerprint
        )
        XCTAssertEqual(
            repaired, try package.readAssetRecord(for: assetID).identity.sourceFingerprint)
        await session.shutdown()
    }

    func testColdRelaunchPublishesLegacyUneditedFirstPageWithFinalRatio() async throws {
        let packageURL = tempDirectory.appendingPathComponent("ColdLegacy.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("ColdLegacy.index")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let setupLease = try PortablePackageLease.acquire(at: packageURL)
        let sourceURL = try Fixtures.writeJPEG(
            width: 40, height: 20, orientation: 1, named: "cold-legacy.jpg", in: tempDirectory
        )
        let imported = try package.importSources([.init(url: sourceURL)], lease: setupLease)
        let assetID = try XCTUnwrap(imported.imported.first?.assetID)
        let shardName = PortableLibraryPackage.shard(for: assetID)
        var shard = try package.readMembershipShard(shardName)
        let entryIndex = try XCTUnwrap(shard.entries.firstIndex { $0.assetID == assetID })
        shard.entries[entryIndex].summary.dimensions = nil
        shard.entries[entryIndex].summary.aspectRatio = nil
        shard.entries[entryIndex].summary.presentedAspectRatio = nil
        try package.writeMembershipShard(shard)
        try setupLease.release()
        try? FileManager.default.removeItem(at: indexURL)

        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, asynchronousIndexLoading: true
        )
        var firstPublishedRatio: Double?
        session.onIndexLoadingStateChange = { state in
            guard state.isComplete, firstPublishedRatio == nil else { return }
            firstPublishedRatio =
                session.queryController.index.entries
                .first { $0.assetID == assetID }?.summary.presentedAspectRatio
        }
        for _ in 0..<20_000 where session.isLoadingIndex { await Task.yield() }

        XCTAssertEqual(try XCTUnwrap(firstPublishedRatio), 2, accuracy: 1e-9)
        let asset = try XCTUnwrap(session.browsingAssets().first)
        XCTAssertEqual(try XCTUnwrap(asset.presentedAspectRatio), 2, accuracy: 1e-9)

        // The in-memory hydration is not durable; the repair pass still writes the summary.
        for _ in 0..<20_000 {
            let durable = (try? package.readMembershipShard(shardName))?
                .entries.first { $0.assetID == assetID }?.summary.presentedAspectRatio
            if durable != nil { break }
            await Task.yield()
        }
        let durable = try XCTUnwrap(
            package.readMembershipShard(shardName).entries
                .first { $0.assetID == assetID }?.summary
        )
        XCTAssertEqual(durable.dimensions, PhotoPixelDimensions(width: 40, height: 20))
        await session.shutdown()
    }

    func testPackageOpenRepairsLegacyPresentedGeometryAndSecondOpenSkipsTheGate() async throws {
        let packageURL = tempDirectory.appendingPathComponent(
            "LegacyPresentedGeometry.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("LegacyPresentedGeometry.index")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let setupLease = try PortablePackageLease.acquire(at: packageURL)
        let sourceURLs = try (0..<3).map { index in
            try Fixtures.writeJPEG(
                width: 30 + index * 2, height: 12, orientation: 1,
                named: "legacy-presented-\(index).jpg", in: tempDirectory
            )
        }
        let imported = try package.importSources(
            sourceURLs.map { .init(url: $0) }, lease: setupLease
        )
        let documents = [
            EditDocument(
                crop: CropAdjustments(normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1))
            ),
            EditDocument(
                crop: CropAdjustments(normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 0.5)),
                rotation: .clockwise90
            ),
            EditDocument(
                crop: CropAdjustments(
                    normalizedRect: CGRect(x: 0.1, y: 0, width: 0.75, height: 0.5)),
                rotation: .counterClockwise90
            ),
        ]
        var expectedRatios: [PortablePhotoAssetID: Double] = [:]
        for (index, pair) in zip(imported.imported, documents).enumerated() {
            let (asset, document) = pair
            let shardName = PortableLibraryPackage.shard(for: asset.assetID)
            var shard = try package.readMembershipShard(shardName)
            let entryIndex = try XCTUnwrap(
                shard.entries.firstIndex { $0.assetID == asset.assetID }
            )
            let width = 30 + index * 2
            shard.entries[entryIndex].summary.dimensions = PhotoPixelDimensions(
                width: width, height: 12)
            shard.entries[entryIndex].summary.aspectRatio = Double(width) / 12
            try package.writeMembershipShard(shard)
            let commit = try package.commitEditRevision(
                for: asset.assetID, document: document, lease: setupLease
            )
            expectedRatios[asset.assetID] = try XCTUnwrap(
                commit.membership?.summary.presentedAspectRatio
            )
        }
        for shardName in Set(
            imported.imported.map {
                PortableLibraryPackage.shard(for: $0.assetID)
            })
        {
            var shard = try package.readMembershipShard(shardName)
            for index in shard.entries.indices
            where expectedRatios[shard.entries[index].assetID] != nil {
                shard.entries[index].summary.presentedAspectRatio = nil
            }
            try package.writeMembershipShard(shard)
        }
        try setupLease.release()

        let scheduler = ImageWorkScheduler()
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let blockerRelease = OSAllocatedUnfairLock(initialState: false)
        XCTAssertTrue(
            scheduler.enqueuePackageIO(
                id: .init("presented-geometry-test-blocker"), lane: .maintenance
            ) {
                blockerStarted.withLock { $0 = true }
                await holdUntilReleased { blockerRelease.withLock { $0 } }
            })
        try await pollUntil("package IO blocker to start") { blockerStarted.withLock { $0 } }
        XCTAssertTrue(blockerStarted.withLock { $0 })

        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, scheduler: scheduler
        )
        XCTAssertEqual(
            session.queryController.index.entries.filter {
                $0.summary.presentedAspectRatio == nil
            }.count,
            expectedRatios.count
        )
        let collection = ImageCollection()
        var mainActorRecordReads: [PortablePhotoAssetID] = []
        var publishedUpdates: [PortablePhotoAssetID: Double] = [:]
        session.assetRecordReadObserver = { assetID in
            if Thread.isMainThread { mainActorRecordReads.append(assetID) }
        }
        collection.items = try session.browsingAssets().map { ImageCollection.Item(asset: $0) }
        XCTAssertTrue(collection.items.allSatisfy { $0.asset.presentedAspectRatio == nil })
        session.onPresentedAspectRatioUpdates = { updates in
            publishedUpdates.merge(updates) { _, latest in latest }
            collection.applyPresentedAspectRatioUpdates(updates)
        }

        blockerRelease.withLock { $0 = true }
        let repairJobID = ImageWorkScheduler.JobID(
            "portable-package-presented-aspect-ratio-repair-\(session.lease.ownerID.uuidString)"
        )
        let indexWriteJobID = ImageWorkScheduler.JobID(
            "portable-package-index-write-\(session.lease.ownerID.uuidString)"
        )
        try await waitUntil("presented aspect ratio repair and index publication") {
            expectedRatios.allSatisfy { assetID, ratio in
                session.queryController.index.entry(for: assetID)?.summary.presentedAspectRatio
                    == ratio
                    && collection.items.first(where: {
                        $0.asset.source.portableIdentity.assetID == assetID
                    })?.libraryAspectRatio == ratio
            }
                && !scheduler.contains(repairJobID)
                && !scheduler.contains(indexWriteJobID)
        }

        XCTAssertEqual(publishedUpdates, expectedRatios)
        XCTAssertEqual(
            scheduler.admissionLog.filter {
                $0.id.rawValue.hasPrefix("portable-package-presented-aspect-ratio-repair-")
            }.count,
            Set(expectedRatios.keys.map(PortableLibraryPackage.shard(for:))).count
        )
        XCTAssertEqual(mainActorRecordReads, [])
        for (assetID, ratio) in expectedRatios {
            XCTAssertEqual(
                session.queryController.index.entry(for: assetID)?.summary.presentedAspectRatio,
                ratio
            )
            XCTAssertEqual(
                collection.items.first {
                    $0.asset.source.portableIdentity.assetID == assetID
                }?.libraryAspectRatio,
                ratio
            )
        }
        await collection.shutdown()
        await session.shutdown()

        let secondScheduler = ImageWorkScheduler()
        let secondSession = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, scheduler: secondScheduler
        )
        XCTAssertFalse(
            secondScheduler.admissionLog.contains {
                $0.id.rawValue.hasPrefix("portable-package-presented-aspect-ratio-repair-")
            }, "a complete projection must skip ratio repair on the next open")
        await secondSession.shutdown()
    }

    func testSourceReplacementUpdatesRecordAndMembershipInOneTransaction() throws {
        let packageURL = tempDirectory.appendingPathComponent("ReplaceFingerprint.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "replace.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(at: packageURL)
        _ = try session.importURLs([sourceURL])
        let id = try XCTUnwrap(session.queryController.index.entries.first?.assetID)
        let prior = try session.package.readAssetRecord(for: id).identity
        let replacement = PortablePhotoSourceFingerprint.data(
            Data("replacement bytes".utf8),
            sourceRevision: prior.sourceFingerprint.sourceRevision + 1,
            decoderVersion: prior.sourceFingerprint.decoderVersion,
            geometry: prior.sourceFingerprint.geometry
        )

        let updated = try XCTUnwrap(
            session.replaceSourceFingerprint(for: id, with: replacement)
        )
        let record = try session.package.readAssetRecord(for: id)
        XCTAssertEqual(record.identity.sourceFingerprint, replacement)
        XCTAssertEqual(updated.summary.sourceFingerprint, replacement)
        XCTAssertNotEqual(updated.summary.sourceFingerprint, prior.sourceFingerprint)
        let repairedIndex = try session.queryController.index
            .reconcilingMembership(with: session.package)
        XCTAssertEqual(
            repairedIndex.entry(for: id)?.summary.sourceFingerprint,
            replacement,
            "a stale disposable index recovers the committed fingerprint from membership"
        )
        XCTAssertEqual(
            try XCTUnwrap(session.browsingAssets().first).source.portableIdentity,
            PortablePhotoIdentity(assetID: id, sourceFingerprint: replacement)
        )
        try session.lease.release()
    }

    func testPackageReopensAfterDisposableProjectionAndDerivedDataAreRemoved() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Disposable.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("Index/LibraryIndex.store")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "source.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let result = try session.importURLs([sourceURL])
        let assetID = try XCTUnwrap(result.imported.first?.assetID)
        let materialized = try XCTUnwrap(session.materializedAssets().first)
        let store = EditDocumentStore(package: session.package, lease: session.lease)
        try await store.save(
            EditDocument(adjustments: [.exposure(ev: 0.5)]),
            for: EditSourceReference(
                assetID: .file(try XCTUnwrap(materialized.url)),
                portableIdentity: materialized.source.portableIdentity,
                url: materialized.url
            )
        )
        try session.lease.release()

        try? FileManager.default.removeItem(at: packageURL.appendingPathComponent("Derived"))
        try FileManager.default.removeItem(at: indexURL)

        let reopened = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let restored = try XCTUnwrap(reopened.materializedAssets().first)
        XCTAssertEqual(restored.source.portableIdentity.assetID, assetID)
        let reopenedStore = EditDocumentStore(package: reopened.package, lease: reopened.lease)
        let loaded = await reopenedStore.load(
            for: EditSourceReference(
                assetID: .file(try XCTUnwrap(restored.url)),
                portableIdentity: restored.source.portableIdentity,
                url: restored.url
            ))
        XCTAssertEqual(loaded.document.adjustments, [.exposure(ev: 0.5)])
        XCTAssertTrue(loaded.found)
        try reopened.lease.release()
    }

    /// KRMA-1161: an edit acknowledgement whose summary matches the projection must not rebuild,
    /// re-sort, or rewrite the library index; a real geometry change still must.
    func testEditAcknowledgementPublishesOnlyWhenTheSummaryChanges() throws {
        let packageURL = tempDirectory.appendingPathComponent("Acknowledge.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("Index/LibraryIndex.store")
        let sourceURL = try Fixtures.writeJPEG(
            width: 40, height: 20, orientation: 1, named: "acknowledge.jpg", in: tempDirectory
        )
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let assetID = try XCTUnwrap(session.importURLs([sourceURL]).imported.first?.assetID)
        let halfWidth = EditDocument(
            crop: CropAdjustments(normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        )
        func commit(_ document: EditDocument) throws -> PortablePackageMembershipEntry {
            try XCTUnwrap(
                session.package.commitEditRevision(
                    for: assetID, document: document, lease: session.lease
                ).membership
            )
        }

        session.applyCommittedMembership(try commit(halfWidth))
        let cropped = try XCTUnwrap(session.queryController.index.entry(for: assetID))
        XCTAssertEqual(try XCTUnwrap(cropped.summary.presentedAspectRatio), 0.5 * 40 / 20, accuracy: 1e-9)
        _ = session.queryController.page(at: 0)
        let controller = session.queryController
        XCTAssertEqual(controller.orderedEntriesBuildCount, 1)
        let generation = session.indexGeneration
        try FileManager.default.removeItem(at: indexURL)

        for exposure in [0.25, 0.5, 0.75] {
            var toneOnly = halfWidth
            toneOnly.adjustments = [.exposure(ev: exposure)]
            session.applyCommittedMembership(try commit(toneOnly))
        }

        XCTAssertEqual(session.indexGeneration, generation)
        _ = session.queryController.page(at: 0)
        XCTAssertEqual(session.queryController.orderedEntriesBuildCount, 1)
        XCTAssertEqual(session.queryController.index, controller.index)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))

        let fullFrame = try commit(EditDocument())
        session.applyCommittedMembership(fullFrame)
        XCTAssertEqual(session.indexGeneration, generation &+ 1)
        XCTAssertEqual(
            try XCTUnwrap(session.queryController.index.entry(for: assetID)?.summary.presentedAspectRatio),
            2, accuracy: 1e-9
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        try session.lease.release()
    }

    /// KRMA-842: an index that is missing photos the package committed (a lost or interrupted
    /// index write) must be repaired from membership on open, not trusted because the library ID
    /// matches. A persisted index that still lists a removed photo must drop it too.
    func testReopenRepairsPersistedIndexMissingCommittedAssetsAndListingRemovedOnes() throws {
        let packageURL = tempDirectory.appendingPathComponent("Stale.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("Index/LibraryIndex.store")
        let sources = try (0..<4).map {
            try Fixtures.writeJPEG(
                width: 16 + $0, height: 12, orientation: 1, named: "photo\($0).jpg",
                in: tempDirectory)
        }
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let imported = try session.importURLs(sources).imported.map(\.assetID)
        XCTAssertEqual(imported.count, 4)
        let removedID = imported[3]
        _ = try session.removeFromLibrary(removedID)

        // Persist an index that predates the last two imports and still lists the removed photo.
        let stale = try LibraryIndexProjection(
            libraryID: session.package.manifest.libraryID,
            entries: session.queryController.index.entries.filter {
                imported[0...1].contains($0.assetID)
            }
                + [
                    LibraryIndexEntry(
                        from: try XCTUnwrap(
                            try session.package.readMembershipShard(
                                PortableLibraryPackage.shard(for: removedID)
                            ).entries.first { $0.assetID == removedID }))
                ]
        )
        try stale.write(to: indexURL)
        try session.lease.release()

        let reopened = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        XCTAssertTrue(reopened.didRepairIndexOnOpen)
        let ids = Set(reopened.queryController.index.entries.map(\.assetID))
        XCTAssertEqual(ids, Set(imported[0...2]), "index matches live package membership")
        XCTAssertFalse(ids.contains(removedID))
        let persisted = try LibraryIndexProjection.load(from: indexURL)
        XCTAssertEqual(Set(persisted.entries.map(\.assetID)), ids, "repair is persisted")
        try reopened.lease.release()
    }

    func testOffMainRepairFollowsMembershipAndSelectionRevisionIgnoresQueryNarrowing() async throws {
        let packageURL = tempDirectory.appendingPathComponent("MembershipRepair.kromoralibrary")
        let session = try PortableLibrarySession(at: packageURL, scheduler: nil)
        try session.importURLs(try threeSources(named: "membership-repair"))
        let ids = session.queryController.index.entries.map(\.assetID)
        let (kept, second, removed) = (ids[0], ids[1], ids[2])
        try await session.commitRemovalOffMain(removed)

        let unknown = PortablePhotoAssetID()
        let keptIsMember = await session.packageContainsMember(kept)
        let removedIsMember = await session.packageContainsMember(removed)
        let unknownIsMember = await session.packageContainsMember(unknown)
        XCTAssertTrue(keptIsMember)
        XCTAssertFalse(removedIsMember, "a tombstone is not membership")
        XCTAssertFalse(unknownIsMember)

        try await session.rebuildIndexOffMain()
        XCTAssertTrue(session.indexContains(kept))
        XCTAssertFalse(session.indexContains(removed))
        XCTAssertFalse(session.indexContains(unknown))
        XCTAssertEqual(Set(session.queryController.index.entries.map(\.assetID)), Set([kept, second]))

        session.select(kept)
        let revision = session.portableSelectionRevision
        session.restrictPortableSelection(to: LibraryQuery(searchText: "no-such-photo-name"))
        XCTAssertEqual(
            session.portableSelectionRevision, revision, "query narrowing is not a user selection"
        )
        XCTAssertTrue(session.portableSelectedIDs.isEmpty)
        session.select(second)
        XCTAssertGreaterThan(session.portableSelectionRevision, revision)
        try session.lease.release()
    }

    /// KRMA-1245: package-side culling and geometry commits whose disposable index write was lost
    /// must not survive a warm reopen. The reopened projection must equal a cold rebuild, and a later
    /// one-field culling action must keep the field it does not change from the package.
    func testReopenAfterInterruptedIndexWriteMatchesColdRebuildAndKeepsOneFieldCulling() throws {
        let packageURL = tempDirectory.appendingPathComponent("InterruptedIndex.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("Index/LibraryIndex.store")
        // Distinct sizes keep the imports from de-duplicating by content; every size is 2:1.
        let sources = try (1...3).map {
            try Fixtures.writeJPEG(
                width: 40 * $0, height: 20 * $0, orientation: 1, named: "interrupted\($0).jpg",
                in: tempDirectory)
        }
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let ids = try session.importURLs(sources).imported.map(\.assetID)
        XCTAssertEqual(ids.count, 3)
        try session.updateLibraryState(for: ids[1], rating: 4, flag: .reject)

        // The index file as the last successful write left it.
        let persistedIndex = try Data(contentsOf: indexURL)

        try session.updateLibraryState(for: ids[0], rating: 5, flag: .pick)
        try session.updateLibraryState(for: ids[1], rating: 0, flag: .none)
        let halfWidth = EditDocument(
            crop: CropAdjustments(normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        )
        _ = try session.package.commitEditRevision(
            for: ids[2], document: halfWidth, lease: session.lease
        )
        // Simulate the lost disposable write: the package moved on, the index file did not.
        try persistedIndex.write(to: indexURL)
        try session.lease.release()

        let reopened = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        XCTAssertTrue(reopened.didRepairIndexOnOpen)
        let cold = try LibraryIndexProjection(package: reopened.package)
        XCTAssertEqual(reopened.queryController.index, cold)
        XCTAssertEqual(reopened.queryController.index.entry(for: ids[0])?.summary.rating, 5)
        XCTAssertEqual(reopened.queryController.index.entry(for: ids[1])?.summary.flag, PhotoFlag.none.rawValue)
        XCTAssertEqual(
            try XCTUnwrap(reopened.queryController.index.entry(for: ids[2])?.summary.presentedAspectRatio),
            1.0, accuracy: 1e-9
        )

        // A one-field culling action fills the other field from the reopened projection, which must
        // now carry the package's value rather than the lost index write's.
        let flag = try XCTUnwrap(reopened.queryController.index.entry(for: ids[0])?.summary.flag)
        try reopened.updateLibraryState(
            for: ids[0], rating: 2, flag: PhotoFlag(rawValue: flag) ?? .none
        )
        let membership = try reopened.package.readMembershipShard(
            PortableLibraryPackage.shard(for: ids[0])
        )
        let summary = try XCTUnwrap(membership.entries.first { $0.assetID == ids[0] }?.summary)
        XCTAssertEqual(summary.rating, 2)
        XCTAssertEqual(summary.flag, PhotoFlag.pick.rawValue)
        XCTAssertEqual(reopened.queryController.index, try LibraryIndexProjection(package: reopened.package))
        try reopened.lease.release()
    }

    func testFirstLaunchReopenAndPackageCopyPreserveImportedOriginals() async throws {
        let packageURL = tempDirectory.appendingPathComponent(
            KromoraStorage.portableLibraryPackageName
        )
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "imported.jpg", in: tempDirectory
        )
        let assetID: PortablePhotoAssetID

        do {
            let session = try PortableLibrarySession(at: packageURL)
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: packageURL.appendingPathComponent("manifest.json").path))
            let result = try session.importURLs([sourceURL])
            assetID = try XCTUnwrap(result.imported.first?.assetID)
            XCTAssertEqual(session.assetCount, 1)
            let materialized = try XCTUnwrap(session.materializedAssets().first)
            let materializedURL = try XCTUnwrap(materialized.url)
            XCTAssertTrue(materializedURL.path.hasPrefix(packageURL.path))
            XCTAssertNotEqual(materializedURL, sourceURL)
            try session.updateLibraryState(for: assetID, rating: 4, flag: .pick)
            let store = EditDocumentStore(
                package: session.package,
                lease: session.lease
            )
            let reference = EditSourceReference(
                assetID: .file(materializedURL),
                portableIdentity: materialized.source.portableIdentity,
                url: materializedURL
            )
            try await store.save(
                EditDocument(adjustments: [.exposure(ev: 0.75)]),
                for: reference
            )
            try session.lease.release()
        }

        let reopened = try PortableLibrarySession(at: packageURL)
        XCTAssertEqual(reopened.assetCount, 1)
        XCTAssertEqual(reopened.page(at: 0).items.first?.assetID, assetID)
        let reopenedAssets = try reopened.materializedAssets()
        XCTAssertEqual(reopenedAssets.first?.rating, 4)
        XCTAssertEqual(reopenedAssets.first?.flag, .pick)
        let reopenedAsset = try XCTUnwrap(reopenedAssets.first)
        let reopenedURL = try XCTUnwrap(reopenedAsset.url)
        let reopenedReference = EditSourceReference(
            assetID: .file(reopenedURL),
            portableIdentity: reopenedAsset.source.portableIdentity,
            url: reopenedURL
        )
        let reopenedStore = EditDocumentStore(
            package: reopened.package,
            lease: reopened.lease
        )
        let loaded = await reopenedStore.load(for: reopenedReference)
        XCTAssertEqual(loaded.document.adjustments, [.exposure(ev: 0.75)])
        XCTAssertTrue(loaded.found)
        try reopened.lease.release()

        let copyURL = tempDirectory.appendingPathComponent("Copied.kromoralibrary")
        try FileManager.default.copyItem(at: packageURL, to: copyURL)
        let copied = try PortableLibrarySession(at: copyURL)
        let copiedAsset = try XCTUnwrap(copied.materializedAssets().first)
        let copiedURL = try XCTUnwrap(copiedAsset.url)
        XCTAssertTrue(copiedURL.path.hasPrefix(copyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedURL.path))
        try copied.lease.release()
    }

    func testExistingInvalidPackageFailsClosedWithoutReplacement() throws {
        let packageURL = tempDirectory.appendingPathComponent("Broken.kromoralibrary")
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        let sentinelURL = packageURL.appendingPathComponent("do-not-replace")
        try Data("preserve me".utf8).write(to: sentinelURL)

        XCTAssertThrowsError(try PortableLibrarySession(at: packageURL))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), Data("preserve me".utf8))
    }

    func testExpiredWriterLeaseStaysClosedUntilRecoveryIsRequested() throws {
        let packageURL = tempDirectory.appendingPathComponent("Expired.kromoralibrary")
        let sourceURL = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "keep.jpg", in: tempDirectory
        )
        let indexURL = tempDirectory.appendingPathComponent("ExpiredIndex/LibraryIndex.store")
        let session = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        _ = try session.importURLs([sourceURL])
        try session.lease.release()

        let stale = try PortablePackageLease.acquire(
            at: packageURL, deviceName: "killed-swift-run", processID: .max,
            writerHostID: "another-host", processStartedAt: "1:0", duration: -1
        )
        XCTAssertThrowsError(
            try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        ) { error in
            guard case .expired(let info) = error as? PortablePackageLeaseError else {
                return XCTFail("expected expired lease, got \(error)")
            }
            XCTAssertEqual(info.deviceName, "killed-swift-run")
            XCTAssertEqual(
                (error as Error).localizedDescription,
                "The previous session on killed-swift-run (pid \(info.processID)) did not close cleanly, so the package writer lease has expired"
            )
        }

        let recovered = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, recoverExpiredLease: true
        )
        XCTAssertEqual(recovered.assetCount, 1)
        try recovered.lease.release()
        _ = stale
    }

    func testShortLeaseHeartbeatKeepsImportsWritablePastTwoDurations() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Heartbeat.kromoralibrary")
        let clock = TestLeaseClock(Date(timeIntervalSince1970: 10_000))
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL,
            leaseDuration: 3,
            clock: .init(
                now: { clock.now() },
                // Keep the production heartbeat suspended; renewAfterWake drives the same
                // package-I/O operation deterministically in this test.
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
            ),
            scheduler: scheduler
        )
        let heartbeatID = ImageWorkScheduler.JobID(
            "portable-package-lease-heartbeat-\(session.lease.ownerID.uuidString)"
        )
        for _ in 0..<7 {
            clock.advance(1)
            session.renewAfterWake()
            for _ in 0..<5_000 {
                if !scheduler.contains(heartbeatID) { break }
                await Task.yield()
            }
            XCTAssertGreaterThanOrEqual(session.lease.info.heartbeatAt, clock.now())
        }
        XCTAssertGreaterThan(
            clock.now().timeIntervalSince1970,
            session.lease.info.acquiredAt.timeIntervalSince1970 + 6
        )

        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "long-session.jpg", in: tempDirectory
        )
        let result = try session.importURLs([source])
        XCTAssertEqual(result.imported.count, 1)
        XCTAssertTrue(result.failures.isEmpty)
        await session.shutdown()
    }

    func testLeaseLossDuringSessionStopsWritesWithDistinctError() async throws {
        let packageURL = tempDirectory.appendingPathComponent("LostHeartbeat.kromoralibrary")
        let clock = TestLeaseClock(Date(timeIntervalSince1970: 20_000))
        let session = try PortableLibrarySession(
            at: packageURL,
            leaseDuration: 2,
            clock: .init(now: { clock.now() }),
            scheduler: nil
        )
        clock.advance(3)
        try FileManager.default.removeItem(at: packageURL.appendingPathComponent("manifest.lock"))

        XCTAssertThrowsError(try session.importData(Data("dirty snapshot".utf8), name: "lost.jpg"))
        {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .lostDuringSession)
        }
        await session.shutdown()
    }

    /// Three distinct PNGs, so an import yields three assets with separate identities.
    private func threeSources(named name: String) throws -> [URL] {
        try (0..<3).map {
            try Fixtures.writeGradientPNG(
                width: 20 + $0, height: 16, named: "\(name)-\($0).png", in: tempDirectory
            )
        }
    }

    /// A session over a package holding one imported PNG, opened without a scheduler so the
    /// mutation runs inline and the lease check is the only thing that can fail it.
    private func makeSessionWithOneAsset(named name: String) throws
        -> (session: PortableLibrarySession, assetID: PortablePhotoAssetID, packageURL: URL)
    {
        let packageURL = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let source = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "\(name).png", in: tempDirectory
        )
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: source)], lease: lease)
        try lease.release()
        let asset = try XCTUnwrap(imported.imported.first)
        let session = try PortableLibrarySession(at: packageURL, scheduler: nil)
        return (session, asset.assetID, packageURL)
    }

    func testRemovalRenewsLeaseAtTheWriteAndSucceeds() async throws {
        let (session, assetID, packageURL) = try makeSessionWithOneAsset(named: "RemoveOK")
        let removal = try await session.removeFromLibraryOffMain(assetID)
        XCTAssertEqual(removal.assetID, assetID)
        let reopened = try PortableLibraryPackage.open(at: packageURL)
        XCTAssertThrowsError(try reopened.readAssetRecord(for: assetID))
        await session.shutdown()
    }

    func testCommittedRemovalStaysInTheProjectionUntilPublished() async throws {
        let packageURL = tempDirectory.appendingPathComponent("CommitThenPublish.kromoralibrary")
        let session = try PortableLibrarySession(at: packageURL, scheduler: nil)
        try session.importURLs(try threeSources(named: "commit-then-publish"))
        let ids = session.queryController.index.entries.map(\.assetID)

        try await session.commitRemovalOffMain(ids[0])
        XCTAssertEqual(session.assetCount, 3, "a commit alone does not replace the projection")
        XCTAssertThrowsError(
            try PortableLibraryPackage.open(at: packageURL).readAssetRecord(for: ids[0])
        )

        await session.publishRemovals([ids[0]])
        XCTAssertEqual(session.assetCount, 2)
        XCTAssertNil(session.queryController.index.entry(for: ids[0]))
        await session.shutdown()
    }

    func testPublishRemovalsRebuildsAgainstANewerSnapshotWhenTheIndexChanges() async throws {
        let packageURL = tempDirectory.appendingPathComponent("VersionedRemoval.kromoralibrary")
        let session = try PortableLibrarySession(at: packageURL, scheduler: nil)
        try session.importURLs(try threeSources(named: "versioned-removal"))
        let ids = session.queryController.index.entries.map(\.assetID)
        let (first, second, third) = (ids[0], ids[1], ids[2])
        try await session.commitRemovalOffMain(first)

        var interleaved = false
        session.projectionPreparationGate = { _ in
            guard !interleaved else { return }
            interleaved = true
            // Another projection change lands while the off-main build for `first` is running.
            // The build's snapshot still lists `second`, so applying it without a rebuild would
            // resurrect the stale state.
            _ = try? session.removeFromLibrary(second)
        }
        await session.publishRemovals([first])
        session.projectionPreparationGate = nil

        XCTAssertTrue(interleaved)
        XCTAssertEqual(session.queryController.index.entries.map(\.assetID), [third])
        await session.shutdown()
    }

    func testRemovalWithLostLeaseFailsAndLeavesTheAssetInTheLibrary() async throws {
        let (session, assetID, packageURL) = try makeSessionWithOneAsset(named: "RemoveLost")
        try FileManager.default.removeItem(at: packageURL.appendingPathComponent("manifest.lock"))
        do {
            _ = try await session.removeFromLibraryOffMain(assetID)
            XCTFail("a lost lease must not report a successful removal")
        } catch {
            XCTAssertEqual(error as? PortablePackageLeaseError, .lostDuringSession)
        }
        XCTAssertNoThrow(
            try PortableLibraryPackage.open(at: packageURL).readAssetRecord(for: assetID))
        do {
            _ = try await session.removeFromLibraryOffMain(assetID)
            XCTFail("the session stays read-only after the loss")
        } catch {
            XCTAssertEqual(error as? PortablePackageLeaseError, .lostDuringSession)
        }
        await session.shutdown()
    }

    func testVirtualCopyWithLostLeaseFailsWithoutCreatingACopy() async throws {
        let (session, assetID, packageURL) = try makeSessionWithOneAsset(named: "CopyLost")
        let before = session.assetCount
        try FileManager.default.removeItem(at: packageURL.appendingPathComponent("manifest.lock"))
        do {
            _ = try await session.createVirtualCopy(of: assetID)
            XCTFail("a lost lease must not report a successful copy")
        } catch {
            XCTAssertEqual(error as? PortablePackageLeaseError, .lostDuringSession)
        }
        XCTAssertEqual(session.assetCount, before)
        await session.shutdown()
    }

    func testShutdownWaitsForHeartbeatBeforeReleasingLease() async throws {
        let packageURL = tempDirectory.appendingPathComponent("ShutdownHeartbeat.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL,
            leaseDuration: 3,
            scheduler: scheduler
        )

        await session.shutdown()
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: packageURL.appendingPathComponent("manifest.lock").path
            )
        )
        session.renewAfterWake()
        XCTAssertFalse(
            scheduler.contains(
                .init("portable-package-lease-heartbeat-\(session.lease.ownerID.uuidString)")))
    }

    func testAsyncImportPublishesProgressAndAppliesMembershipDelta() async throws {
        let packageURL = tempDirectory.appendingPathComponent("AsyncImport.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("AsyncImport.index")
        let sourceURL = try Fixtures.writeJPEG(
            width: 24, height: 16, orientation: 1, named: "async.jpg", in: tempDirectory
        )
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, scheduler: scheduler
        )

        let stoppedScopes = OSAllocatedUnfairLock(initialState: 0)
        let access = SecurityScopedResourceAccess.systemGranted(for: sourceURL) { _ in
            stoppedScopes.withLock { $0 += 1 }
        }
        let handle = try session.startImportURLs([sourceURL], access: [access])
        var progress: [PortablePackageImportProgress] = []
        for await value in handle.progress { progress.append(value) }
        let result = try await handle.value()

        XCTAssertEqual(result.imported.count, 1)
        XCTAssertEqual(result.indexDelta.upserts.count, 1)
        XCTAssertEqual(progress.first?.phase, .preparing)
        XCTAssertEqual(progress.last?.phase, .finished)
        XCTAssertEqual(stoppedScopes.withLock { $0 }, 1)
        XCTAssertEqual(session.assetCount, 1)
        for _ in 0..<5_000 {
            if !scheduler.contains(
                .init("portable-package-index-write-\(session.lease.ownerID.uuidString)"))
            {
                break
            }
            await Task.yield()
        }
        XCTAssertEqual(try LibraryIndexProjection.load(from: indexURL).count, 1)
        await session.shutdown()
    }

    func testCommittedSourcesBecomeQueryableMidImportAndSurviveCancellation() async throws {
        let packageURL = tempDirectory.appendingPathComponent("LiveImport.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(at: packageURL, scheduler: scheduler)
        let urls = try (0..<6).map { index in
            let url = tempDirectory.appendingPathComponent("live-\(index).raw")
            try Data(repeating: UInt8(index + 1), count: 256 * 1024).write(to: url)
            return url
        }
        let handle = try session.startImportURLs(urls)

        // Publish what has committed so far each time progress arrives; cancel once at least
        // one source is queryable while others remain.
        var publishedMidImport = 0
        for await value in handle.progress where value.phase != .preparing {
            publishedMidImport += handle.publishCommitted()
            if publishedMidImport > 0 {
                XCTAssertEqual(session.assetCount, publishedMidImport)
                handle.cancel()
                break
            }
        }
        _ = try? await handle.value()
        await scheduler.cancelAllAndWait()

        // Everything the package committed is in the index, with no duplicates, whether or not
        // the final result reached the caller.
        var committed = 0
        for shard in PortableLibraryPackage.allShards {
            committed += try session.package.readMembershipShard(shard).entries
                .filter { !$0.isTombstone }.count
        }
        XCTAssertGreaterThan(committed, 0)
        XCTAssertEqual(session.assetCount, committed)
        await session.shutdown()
    }

    func testAsyncImportCancellationLeavesNoPublishedAsset() async throws {
        let packageURL = tempDirectory.appendingPathComponent("AsyncCancelled.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(at: packageURL, scheduler: scheduler)
        let handle = try session.startImportData(
            Data(repeating: 0x5a, count: 8 * 1024 * 1024), name: "cancelled.raw"
        )

        let cancellation = Task { @MainActor in
            for await value in handle.progress where value.phase != .preparing {
                if value.phase == .staging {
                    handle.cancel()
                    return
                }
            }
        }
        do {
            _ = try await handle.value()
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await cancellation.value
        await scheduler.cancelAllAndWait()
        XCTAssertEqual(session.assetCount, 0)
        for shard in PortableLibraryPackage.allShards {
            XCTAssertTrue(try session.package.readMembershipShard(shard).entries.isEmpty)
        }
        await session.shutdown()
    }

    func testCancellingQueuedImportTerminatesProgressStream() async throws {
        // A job cancelled while still queued never runs its operation body, so the progress
        // sink must be finished from the terminal callback. Otherwise a `for await` consumer
        // (including LibraryImportCoordinator.shutdown) would wait on the stream forever.
        let packageURL = tempDirectory.appendingPathComponent("QueuedCancel.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(at: packageURL, scheduler: scheduler)

        // Occupy the single package-I/O slot so the import below stays queued.
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let blockerRelease = OSAllocatedUnfairLock(initialState: false)
        XCTAssertTrue(
            scheduler.enqueuePackageIO(id: .init("verification-blocker"), lane: .maintenance) {
                blockerStarted.withLock { $0 = true }
                await holdUntilReleased { blockerRelease.withLock { $0 } }
            })
        for _ in 0..<1_000 {
            if blockerStarted.withLock({ $0 }) { break }
            await Task.yield()
        }
        XCTAssertTrue(blockerStarted.withLock { $0 })
        XCTAssertEqual(scheduler.runningPackageIOCount, 1)

        let sourceURL = try Fixtures.writeJPEG(
            width: 24, height: 16, orientation: 1, named: "queued.jpg", in: tempDirectory
        )
        let stoppedScopes = OSAllocatedUnfairLock(initialState: 0)
        let access = SecurityScopedResourceAccess.systemGranted(for: sourceURL) { _ in
            stoppedScopes.withLock { $0 += 1 }
        }
        let handle = try session.startImportURLs([sourceURL], access: [access])
        for _ in 0..<1_000 {
            if scheduler.pendingPackageIOCount > 0 { break }
            await Task.yield()
        }
        XCTAssertEqual(scheduler.runningPackageIOCount, 1)
        XCTAssertGreaterThanOrEqual(scheduler.pendingPackageIOCount, 1)
        XCTAssertEqual(stoppedScopes.withLock { $0 }, 0)

        handle.cancel()

        var progressCount = 0
        for await _ in handle.progress { progressCount += 1 }
        // The queued operation never ran, so no phase was ever yielded; the stream still
        // has to terminate instead of suspending the loop above forever.
        XCTAssertEqual(progressCount, 0)
        do {
            _ = try await handle.value()
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(session.assetCount, 0)
        XCTAssertEqual(stoppedScopes.withLock { $0 }, 1)
        access.release()
        XCTAssertEqual(stoppedScopes.withLock { $0 }, 1)

        blockerRelease.withLock { $0 = true }
        await scheduler.cancelAllAndWait()
        await session.shutdown()
    }

    func testAsynchronousStartupRebuildPublishesFirstPageAndReleasesLeaseOnShutdown() async throws {
        let packageURL = tempDirectory.appendingPathComponent("AsyncStartup.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("AsyncStartup.index")
        let initial = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        let generatedPackage = initial.package
        await initial.shutdown()

        // Make a representative cold catalog without generating hundreds of image files. The
        // query projection only reads these canonical membership summaries.
        var generatedEntries: [String: [PortablePackageMembershipEntry]] = [:]
        for number in 0..<550 {
            let assetID = PortablePhotoAssetID()
            let shard = PortableLibraryPackage.shard(for: assetID)
            generatedEntries[shard, default: []].append(
                PortablePackageMembershipEntry(
                    assetID: assetID,
                    recordPath: "Assets/\(shard)/\(assetID.raw)/asset.json",
                    summary: PortablePackageAssetSummary(displayName: "generated-\(number)")
                )
            )
        }
        for shard in PortableLibraryPackage.allShards {
            try generatedPackage.writeMembershipShard(
                try PortablePackageMembershipShard(
                    shard: shard, entries: generatedEntries[shard, default: []]
                )
            )
        }
        try Data("broken index".utf8).write(to: indexURL)

        let scheduler = ImageWorkScheduler()
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let blockerRelease = OSAllocatedUnfairLock(initialState: false)
        XCTAssertTrue(
            scheduler.enqueuePackageIO(id: .init("startup-test-blocker"), lane: .maintenance) {
                blockerStarted.withLock { $0 = true }
                await holdUntilReleased { blockerRelease.withLock { $0 } }
            })
        try await pollUntil("package IO blocker to start") { blockerStarted.withLock { $0 } }
        XCTAssertTrue(blockerStarted.withLock { $0 })

        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, pageSize: 25,
            scheduler: scheduler, asynchronousIndexLoading: true
        )
        XCTAssertEqual(session.assetCount, 0)
        var states: [LibraryIndexLoadingState] = []
        session.onIndexLoadingStateChange = { states.append($0) }
        blockerRelease.withLock { $0 = true }

        try await waitUntil("asynchronous startup index rebuild") {
            session.indexLoadingState?.isComplete == true
        }
        XCTAssertTrue(states.contains { !$0.isComplete })
        XCTAssertEqual(session.assetCount, 550)
        XCTAssertEqual(session.page(at: 0).items.count, 25)
        XCTAssertEqual(session.indexLoadingState?.errorMessage, nil)
        XCTAssertTrue(session.didRepairIndexOnOpen, "a corrupt persisted index was rebuilt")

        await session.shutdown()
        let reopened = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        XCTAssertEqual(reopened.assetCount, 550)
        await reopened.shutdown()

        let warm = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, pageSize: 25,
            asynchronousIndexLoading: true
        )
        try await waitUntil("warm asynchronous index load") { !warm.isLoadingIndex }
        XCTAssertFalse(warm.isLoadingIndex)
        XCTAssertEqual(warm.assetCount, 550)
        XCTAssertEqual(warm.indexLoadingState?.errorMessage, nil)
        await warm.shutdown()
    }

    func testAsynchronousStartupShutdownCancelsQueuedIndexWorkAndReleasesLease() async throws {
        let packageURL = tempDirectory.appendingPathComponent("CancelledStartup.kromoralibrary")
        let indexURL = tempDirectory.appendingPathComponent("CancelledStartup.index")
        let initial = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        await initial.shutdown()
        try? FileManager.default.removeItem(at: indexURL)

        let scheduler = ImageWorkScheduler()
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let blockerRelease = OSAllocatedUnfairLock(initialState: false)
        XCTAssertTrue(
            scheduler.enqueuePackageIO(id: .init("cancel-startup-blocker"), lane: .maintenance) {
                blockerStarted.withLock { $0 = true }
                await holdUntilReleased { blockerRelease.withLock { $0 } }
            })
        try await pollUntil("package IO blocker to start") { blockerStarted.withLock { $0 } }
        XCTAssertTrue(blockerStarted.withLock { $0 })
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: indexURL, scheduler: scheduler,
            asynchronousIndexLoading: true
        )

        let shutdown = Task { await session.shutdown() }
        blockerRelease.withLock { $0 = true }
        await shutdown.value

        let reopened = try PortableLibrarySession(at: packageURL, indexURL: indexURL)
        try reopened.lease.release()
    }
}
