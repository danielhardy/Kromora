import Foundation
import XCTest
import os.lock

@testable import KromoraKit

/// P2-10: verified point-in-time package snapshots (`PortableLibraryBackup`) and verified
/// restore as a new registered instance (`PortableLibraryRestore`).
final class PortableLibraryBackupRestoreTests: TempDirectoryTestCase {
    /// A package with two embedded assets: one live asset with a named snapshot, a second
    /// revision and an embedded Look, and one asset in retained trash (quarantine).
    private func fixture() throws -> (
        package: PortableLibraryPackage, live: PortablePhotoAssetID, trashed: PortablePhotoAssetID
    ) {
        let package = try PortableLibraryPackage.create(
            at: tempDirectory.appendingPathComponent("source.kromoralibrary"))
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        let inputs = try (1...2).map { index in
            let url = tempDirectory.appendingPathComponent("source-\(index).jpg")
            try Data(repeating: UInt8(index), count: 100_000).write(to: url)
            return PortablePackageImportSource(url: url)
        }
        let result = try package.importSources(inputs, lease: lease)
        let live = try XCTUnwrap(result.imported.first?.assetID)
        let trashed = try XCTUnwrap(result.imported.last?.assetID)
        _ = try package.appendEditRevision(
            for: live, document: EditDocument(light: .init(exposure: 0.75)),
            snapshotName: "Travel", lookBytes: [Data("# fixture LUT".utf8)], lease: lease)
        _ = try package.appendEditRevision(
            for: live, document: EditDocument(light: .init(exposure: 1.25)), lease: lease)
        _ = try package.appendEditRevision(
            for: trashed, document: EditDocument(light: .init(exposure: -0.5)), lease: lease)
        _ = try package.removeFromLibrary(trashed, lease: lease)
        // A disposable projection that must never travel into a snapshot.
        let cache = package.rootURL.appendingPathComponent("Derived/Previews")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("discardable".utf8).write(to: cache.appendingPathComponent("old.jpg"))
        return (package, live, trashed)
    }

    private func registry() -> LocalLibraryRegistry {
        LocalLibraryRegistry(rootURL: tempDirectory.appendingPathComponent("registry"))
    }

    // MARK: - Backup

    func testBackupPublishesVerifiedCopyPreservingIDsHistoryTrashAndLooks() throws {
        let (source, live, trashed) = try fixture()
        let destination = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        var flushes = 0
        let result = try source.backup(to: destination, flushPendingEdits: { flushes += 1 })
        XCTAssertEqual(flushes, 1)
        XCTAssertEqual(result.destinationURL, destination)
        XCTAssertEqual(result.sourceLibraryID, source.manifest.libraryID)
        XCTAssertEqual(result.liveAssetCount, 1)
        XCTAssertEqual(result.editRevisionCount, 3)

        // Disposable projections and the transient writer lock never travel.
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: destination.appendingPathComponent("Derived").path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: destination.appendingPathComponent("manifest.lock").path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: destination.appendingPathComponent(PortableLibraryBackup.stagingMarkerName)
                    .path))

        // The copy is a checkpoint of the same bytes: recomputing its identity from disk
        // reproduces the capture-time digest exactly.
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: destination).checkpointDigest,
            result.checkpointDigest)
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: source.rootURL).checkpointDigest,
            result.checkpointDigest)
        XCTAssertTrue(PortableLibraryBackup.isVerifiedSnapshot(at: destination))

        let copy = try PortableLibraryPackage.open(at: destination)
        XCTAssertEqual(copy.manifest.libraryID, source.manifest.libraryID)
        XCTAssertEqual(try copy.readAssetRecord(for: live), try source.readAssetRecord(for: live))
        XCTAssertEqual(try copy.readEditHistory(for: live), try source.readEditHistory(for: live))
        XCTAssertTrue(try copy.readEditHistory(for: live).contains { $0.snapshotName == "Travel" })
        let sidecar1 = try copy.readEditSidecar(for: live, revision: 1)
        XCTAssertEqual(sidecar1, try source.readEditSidecar(for: live, revision: 1))
        XCTAssertEqual(sidecar1.native.lookReferences.count, 1)
        // Retained trash restores from the copy's quarantine.
        let lease = try PortablePackageLease.acquire(at: destination)
        _ = try copy.restoreFromQuarantine(trashed, lease: lease)
        try lease.release()
        XCTAssertEqual(
            try copy.readEditSidecar(for: trashed).native.document.light.exposure, -0.5)
    }

    func testBackupRefusesWhileWriterLeaseIsHeld() throws {
        let (source, _, _) = try fixture()
        let lease = try PortablePackageLease.acquire(at: source.rootURL)
        defer { try? lease.release() }
        let destination = tempDirectory.appendingPathComponent("busy.kromoralibrary")
        XCTAssertThrowsError(try source.backup(to: destination)) { error in
            guard case .sourceBusy = error as? PortableLibraryBackupError else {
                return XCTFail("expected sourceBusy, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBackupDetectsSourceMutationDuringCapture() throws {
        let (source, live, _) = try fixture()
        let destination = tempDirectory.appendingPathComponent("mutated.kromoralibrary")
        let mutated = OSAllocatedUnfairLock(initialState: false)
        // A lease-ignoring writer edits a canonical file after capture has begun: the
        // finished copy would mix checkpoints, so publication must be refused.
        XCTAssertThrowsError(
            try source.backup(
                to: destination,
                progress: { update in
                    _ = live
                    if update.phase == .copying, !mutated.withLock({ $0 }) {
                        mutated.withLock { $0 = true }
                        let manifest = source.rootURL.appendingPathComponent("manifest.json")
                        var bytes = try! Data(contentsOf: manifest)
                        bytes.append(0x20)
                        try! bytes.write(to: manifest)
                    }
                })
        ) { error in
            XCTAssertTrue(
                (error as? PortableLibraryBackupError) == .sourceChanged(path: "manifest.json")
                    || "\(error)".contains("changed while"),
                "expected sourceChanged, got \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBackupRefusesDirtyStagingAndUnrecoverableRecoveryState() throws {
        let (source, _, _) = try fixture()
        let destination = tempDirectory.appendingPathComponent("dirty.kromoralibrary")
        // Transaction recovery owns (and cleans) orphaned staging, so dirty state it cannot
        // resolve is what a snapshot must refuse: contents recovery does not interpret.
        let junk = source.rootURL.appendingPathComponent("Recovery/Transactions/leftover.txt")
        try FileManager.default.createDirectory(
            at: junk.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: junk)
        XCTAssertThrowsError(try source.backup(to: destination)) { error in
            guard case .dirtyStaging = error as? PortableLibraryBackupError else {
                return XCTFail("expected dirtyStaging, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testInterruptedCopyLeavesOwnedStagingThatNextCaptureReplaces() throws {
        let (source, _, _) = try fixture()
        let destination = tempDirectory.appendingPathComponent("resumed.kromoralibrary")
        let injector = PortablePackageFaultInjector(failingAt: .diskFull)
        XCTAssertThrowsError(
            try source.backup(to: destination, options: .init(faultInjector: injector))
        ) { error in
            XCTAssertEqual(
                error as? PortablePackageTransactionError, .injectedFailure(.diskFull))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let staging = PortableLibraryBackup.stagingURL(for: destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))

        // A later capture recognizes and replaces only its own marked staging.
        let result = try source.backup(to: destination, options: .init(copyMode: .streamed))
        XCTAssertEqual(
            result.checkpointDigest,
            try PortableLibraryBackup.identity(at: source.rootURL).checkpointDigest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testForeignStagingIsNeverDeleted() throws {
        let (source, _, _) = try fixture()
        let destination = tempDirectory.appendingPathComponent("foreign.kromoralibrary")
        let staging = PortableLibraryBackup.stagingURL(for: destination)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let keep = staging.appendingPathComponent("keep.txt")
        try Data("not ours".utf8).write(to: keep)
        XCTAssertThrowsError(try source.backup(to: destination)) { error in
            guard case .stagingConflict = error as? PortableLibraryBackupError else {
                return XCTFail("expected stagingConflict, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data("not ours".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBackupRefusesExistingAndInsideSourceDestinations() throws {
        let (source, _, _) = try fixture()
        let existing = tempDirectory.appendingPathComponent("existing.kromoralibrary")
        _ = try source.backup(to: existing)
        XCTAssertThrowsError(try source.backup(to: existing)) { error in
            guard case .destinationExists = error as? PortableLibraryBackupError else {
                return XCTFail("expected destinationExists, got \(error)")
            }
        }
        let inside = source.rootURL.appendingPathComponent("nested.kromoralibrary")
        XCTAssertThrowsError(try source.backup(to: inside)) { error in
            guard case .invalidDestination = error as? PortableLibraryBackupError else {
                return XCTFail("expected invalidDestination, got \(error)")
            }
        }
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: existing).checkpointDigest,
            try PortableLibraryBackup.identity(at: source.rootURL).checkpointDigest)
    }

    func testBackupRefusesDestinationCreatedBeforePublish() throws {
        let (source, _, _) = try fixture()
        let destination = tempDirectory.appendingPathComponent("raced.kromoralibrary")
        let injector = PortablePackageFaultInjector { boundary in
            if boundary == .publish {
                try FileManager.default.createDirectory(
                    at: destination, withIntermediateDirectories: true)
            }
        }
        XCTAssertThrowsError(
            try source.backup(to: destination, options: .init(faultInjector: injector))
        ) { error in
            guard case .destinationExists = error as? PortableLibraryBackupError else {
                return XCTFail("expected destinationExists, got \(error)")
            }
        }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testRefusedBackupDoesNotCreateMissingParentDirectories() throws {
        let (source, _, _) = try fixture()
        let parent = source.rootURL.appendingPathComponent("missing/nested", isDirectory: true)
        let destination = parent.appendingPathComponent("snapshot.kromoralibrary")

        XCTAssertThrowsError(try PortableLibraryBackup.run(package: source, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    }

    // MARK: - Restore

    func testRestoreRegistersDistinctInstanceWithoutTouchingSelectionOrExisting() throws {
        let (source, live, trashed) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        let backup = try source.backup(to: snapshotURL)
        let registry = self.registry()
        let existing = try registry.createInstance(displayName: "Existing")
        _ = try registry.setActiveInstance(existing.instanceID)

        let restored = try PortableLibraryRestore.run(
            from: snapshotURL, into: registry, options: .init(copyMode: .streamed))
        XCTAssertNotEqual(restored.instanceID, existing.instanceID)
        XCTAssertEqual(restored.entry.logicalLibraryID, source.manifest.libraryID)
        XCTAssertEqual(restored.entry.provenance?.checkpointDigest, backup.checkpointDigest)
        XCTAssertEqual(restored.liveAssetCount, 1)
        XCTAssertEqual(restored.indexEntryCount, 1)
        // Selection is a separate, explicit act: registering never selects.
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, existing.instanceID)

        let restoredRoot = registry.packageURL(forInstanceID: restored.instanceID)
        let copy = try PortableLibraryPackage.open(at: restoredRoot)
        XCTAssertEqual(copy.manifest.libraryID, source.manifest.libraryID)
        XCTAssertEqual(try copy.readEditHistory(for: live), try source.readEditHistory(for: live))
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: restoredRoot).checkpointDigest,
            backup.checkpointDigest)

        // The rebuilt index lives under the new instance's own projection path.
        let index = try LibraryIndexProjection.load(
            from: registry.indexURL(forInstanceID: restored.instanceID))
        XCTAssertEqual(index.entries.map(\.assetID), [live])

        // Retained trash survived the restore.
        let lease = try PortablePackageLease.acquire(at: restoredRoot)
        _ = try copy.restoreFromQuarantine(trashed, lease: lease)
        try lease.release()
        XCTAssertEqual(
            try copy.readEditSidecar(for: trashed).native.document.light.exposure, -0.5)
    }

    func testRestoreOfSameSnapshotTwiceAllocatesDistinctInstances() throws {
        let (source, _, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        let backup = try source.backup(to: snapshotURL)
        let registry = self.registry()
        let first = try PortableLibraryRestore.run(from: snapshotURL, into: registry)
        let second = try PortableLibraryRestore.run(from: snapshotURL, into: registry)
        XCTAssertNotEqual(first.instanceID, second.instanceID)
        let snapshot = try PortableLibraryBackup.identity(at: snapshotURL)
        let comparisons = try PortableLibraryBackup.comparisons(for: snapshot, in: registry)
        XCTAssertEqual(comparisons.count, 2)
        XCTAssertTrue(comparisons.allSatisfy { $0.relation == .identical })
        XCTAssertEqual(backup.checkpointDigest, snapshot.checkpointDigest)
    }

    func testCancelledRestoreRollsBackCompletely() throws {
        let (source, _, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        _ = try source.backup(to: snapshotURL)
        let registry = self.registry()
        let before = try registry.loadSnapshot()
        let instanceID = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try PortableLibraryRestore.run(
                from: snapshotURL, into: registry,
                options: .init(chunkSize: 97, copyMode: .streamed, instanceID: instanceID),
                isCancelled: { cancelled.withLock { $0 } },
                progress: { update in
                    if update.phase == .staging { cancelled.withLock { $0 = true } }
                })
        ) { error in
            XCTAssertTrue(error is CancellationError, "expected cancellation, got \(error)")
        }
        // A never-persisted registry mints a fresh installation ID per load; compare the
        // durable facts a rolled-back restore must not change.
        let after = try registry.loadSnapshot()
        XCTAssertEqual(after.entries, before.entries)
        XCTAssertEqual(after.activeInstanceID, before.activeInstanceID)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: registry.packageURL(forInstanceID: instanceID).path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: registry.indexURL(forInstanceID: instanceID).path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: PortableLibraryRestore.intentURL(for: instanceID, in: registry).path))
        let libraries = try FileManager.default.contentsOfDirectory(
            atPath: registry.librariesRootURL.path)
        XCTAssertTrue(
            libraries.allSatisfy { !$0.hasPrefix(".restore-") }, "staging leaked: \(libraries)")
        XCTAssertTrue(PortableLibraryBackup.isVerifiedSnapshot(at: snapshotURL))
    }

    func testRestoreRetryReconcilesInterruptedIntentBeforeCreatingNewStaging() throws {
        let (source, _, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        _ = try source.backup(to: snapshotURL)
        let registry = self.registry()
        let instanceID = UUID()
        let oldStagingName =
            ".restore-\(instanceID.uuidString.lowercased())-\(UUID().uuidString).staging"
        let oldStaging = registry.librariesRootURL.appendingPathComponent(oldStagingName)
        try FileManager.default.createDirectory(at: oldStaging, withIntermediateDirectories: true)
        try PortableLibraryRestore.writeIntent(
            .init(
                version: PortableLibraryRestoreIntent.currentVersion, instanceID: instanceID,
                libraryID: source.manifest.libraryID,
                checkpointDigest: try PortableLibraryBackup.identity(at: snapshotURL).checkpointDigest,
                stagingName: oldStagingName, createdAt: Date()),
            in: registry)

        let restored = try PortableLibraryRestore.run(
            from: snapshotURL, into: registry,
            options: .init(copyMode: .streamed, instanceID: instanceID))
        XCTAssertEqual(restored.instanceID, instanceID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldStaging.path))
        let stagingNames = try FileManager.default.contentsOfDirectory(
            atPath: registry.librariesRootURL.path).filter { $0.hasPrefix(".restore-") }
        XCTAssertTrue(stagingNames.isEmpty, "staging leaked: \(stagingNames)")
    }

    func testCorruptSnapshotRestorePublishesNothing() throws {
        let (source, live, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        _ = try source.backup(to: snapshotURL)
        // Flip a byte in an embedded original: hashes no longer match the recorded fingerprint.
        let record = try source.readAssetRecord(for: live)
        let original = try PortableLibraryPackage.open(at: snapshotURL).embeddedSourceURL(
            for: record)
        var bytes = try Data(contentsOf: original)
        bytes[0] ^= 0xFF
        try bytes.write(to: original)

        let registry = self.registry()
        XCTAssertThrowsError(try PortableLibraryRestore.run(from: snapshotURL, into: registry)) {
            error in
            guard case .invalidSource = error as? PortableLibraryRestoreError else {
                return XCTFail("expected invalidSource, got \(error)")
            }
        }
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registry.librariesRootURL.path))
    }

    func testPendingIntentRecoveryCompletesPublishedCandidate() throws {
        let (source, _, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        let backup = try source.backup(to: snapshotURL)
        let registry = self.registry()
        // Simulate a crash after publication but before registration: the candidate sits at
        // the instance root, the intent is on disk, the registry knows nothing.
        let instanceID = UUID()
        let destination = registry.packageURL(forInstanceID: instanceID)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: snapshotURL, to: destination)
        let stagingName =
            ".restore-\(instanceID.uuidString.lowercased())-\(UUID().uuidString).staging"
        let staging = registry.librariesRootURL.appendingPathComponent(stagingName)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try PortableLibraryRestore.writeIntent(
            .init(
                version: PortableLibraryRestoreIntent.currentVersion, instanceID: instanceID,
                libraryID: source.manifest.libraryID, checkpointDigest: backup.checkpointDigest,
                stagingName: stagingName, createdAt: Date()),
            in: registry)

        let outcomes = try PortableLibraryRestore.recoverPendingRestores(in: registry)
        XCTAssertEqual(outcomes.map(\.instanceID), [instanceID])
        XCTAssertEqual(outcomes.first?.kind, .registered)
        XCTAssertEqual(
            try registry.loadSnapshot().entry(for: instanceID)?.logicalLibraryID,
            source.manifest.libraryID)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: PortableLibraryRestore.intentURL(for: instanceID, in: registry).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        // Recovery is idempotent.
        XCTAssertTrue(try PortableLibraryRestore.recoverPendingRestores(in: registry).isEmpty)
    }

    func testPendingIntentRecoveryRollsBackUnpublishedAndPreservesMismatched() throws {
        let (source, _, _) = try fixture()
        let snapshotURL = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        _ = try source.backup(to: snapshotURL)
        let registry = self.registry()
        try FileManager.default.createDirectory(
            at: registry.librariesRootURL, withIntermediateDirectories: true)

        // Unpublished: intent + owned staging only.
        let unpublishedID = UUID()
        let unpublishedStagingName =
            ".restore-\(unpublishedID.uuidString.lowercased())-\(UUID().uuidString).staging"
        let unpublishedStaging = registry.librariesRootURL.appendingPathComponent(
            unpublishedStagingName)
        try FileManager.default.createDirectory(
            at: unpublishedStaging, withIntermediateDirectories: true)
        try PortableLibraryRestore.writeIntent(
            .init(
                version: 1, instanceID: unpublishedID, libraryID: source.manifest.libraryID,
                checkpointDigest: "00", stagingName: unpublishedStagingName, createdAt: Date()),
            in: registry)

        // Published but mismatched: candidate bytes no longer match the intent checkpoint.
        let mismatchedID = UUID()
        let mismatchedDestination = registry.packageURL(forInstanceID: mismatchedID)
        try FileManager.default.copyItem(at: snapshotURL, to: mismatchedDestination)
        try PortableLibraryRestore.writeIntent(
            .init(
                version: 1, instanceID: mismatchedID, libraryID: source.manifest.libraryID,
                checkpointDigest: String(repeating: "f", count: 64),
                stagingName: ".restore-\(mismatchedID.uuidString.lowercased())-x.staging",
                createdAt: Date()),
            in: registry)

        let outcomes = try PortableLibraryRestore.recoverPendingRestores(in: registry)
        let byID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.instanceID, $0.kind) })
        XCTAssertEqual(byID[unpublishedID], .rolledBack)
        guard case .needsAttention = byID[mismatchedID] ?? .rolledBack else {
            return XCTFail(
                "expected needsAttention for mismatched candidate, got \(String(describing: byID[mismatchedID]))"
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: unpublishedStaging.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: PortableLibraryRestore.intentURL(for: unpublishedID, in: registry).path))
        // The mismatched candidate and its intent are preserved untouched for a human.
        XCTAssertTrue(FileManager.default.fileExists(atPath: mismatchedDestination.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: PortableLibraryRestore.intentURL(for: mismatchedID, in: registry).path))
        XCTAssertNil(try registry.loadSnapshot().entry(for: mismatchedID))
    }

    // MARK: - Checkpoint relations (same-ID / divergent detection)

    func testSnapshotRelationMatrix() {
        let libraryID = UUID()
        func identity(_ digest: String) -> PortableLibrarySnapshotIdentity {
            .init(libraryID: libraryID, checkpointDigest: digest, fileCount: 1, totalBytes: 1)
        }
        let base = "base"
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity("a"), local: identity("a"), commonBaseDigest: base),
            .identical)
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity("a"), local: identity(base), commonBaseDigest: base),
            .changedFromCommonBase)
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity(base), local: identity("b"), commonBaseDigest: base),
            .changedFromCommonBase)
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity("a"), local: identity("b"), commonBaseDigest: base),
            .bothChangedFromCommonBase)
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity("a"), local: identity("b"), commonBaseDigest: nil),
            .noCommonBaseline)
        XCTAssertEqual(
            PortableLibrarySnapshotRelation.evaluate(
                candidate: identity("a"),
                local: .init(libraryID: UUID(), checkpointDigest: "a", fileCount: 1, totalBytes: 1),
                commonBaseDigest: base),
            .differentLibrary)
    }

    func testDivergentCopiesAreDetectedAgainstCommonBase() throws {
        let (source, live, _) = try fixture()
        let registry = self.registry()
        let firstSnapshot = tempDirectory.appendingPathComponent("first.kromoralibrary")
        let firstBackup = try source.backup(to: firstSnapshot)

        // Both copies start from the verified common checkpoint.
        let left = try PortableLibraryRestore.run(from: firstSnapshot, into: registry)
        let right = try PortableLibraryRestore.run(from: firstSnapshot, into: registry)

        // The source advances independently.
        let lease = try PortablePackageLease.acquire(at: source.rootURL)
        _ = try source.appendEditRevision(
            for: live, document: EditDocument(light: .init(exposure: 1.75)), lease: lease)
        try lease.release()
        let secondSnapshot = tempDirectory.appendingPathComponent("second.kromoralibrary")
        let secondBackup = try source.backup(to: secondSnapshot)
        XCTAssertNotEqual(secondBackup.checkpointDigest, firstBackup.checkpointDigest)

        // Left copy edits independently too: now both sides diverged from the base.
        let leftRoot = registry.packageURL(forInstanceID: left.instanceID)
        let leftPackage = try PortableLibraryPackage.open(at: leftRoot)
        let leftLease = try PortablePackageLease.acquire(at: leftRoot)
        _ = try leftPackage.appendEditRevision(
            for: live, document: EditDocument(light: .init(exposure: 2.5)), lease: leftLease)
        try leftLease.release()

        let incoming = try PortableLibraryBackup.identity(at: secondSnapshot)
        let comparisons = try PortableLibraryBackup.comparisons(for: incoming, in: registry)
        let byID = Dictionary(
            uniqueKeysWithValues: comparisons.map { ($0.instanceID, $0.relation) })
        XCTAssertEqual(byID[right.instanceID], .changedFromCommonBase)
        XCTAssertEqual(byID[left.instanceID], .bothChangedFromCommonBase)
    }
}
