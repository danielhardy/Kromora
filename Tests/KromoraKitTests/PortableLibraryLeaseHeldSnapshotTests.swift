import Foundation
import XCTest
import os.lock

@testable import KromoraKit

/// A verified snapshot of a library whose writer lease the caller already owns
/// (the open session), as opposed to `PortableLibraryBackup.run(package:to:)`, which acquires its own
/// lease and so reports `sourceBusy` against an open library.
@MainActor
final class PortableLibraryLeaseHeldSnapshotTests: TempDirectoryTestCase {
    private var seededAsset: PortablePhotoAssetID?

    private func makeSession(
        policy: PortablePackageLeasePolicy? = nil, instanceID: UUID? = nil
    ) throws -> PortableLibrarySession {
        let seedURL = tempDirectory.appendingPathComponent(
            "seed-\(UUID().uuidString).kromoralibrary")
        let seed = try PortableLibraryPackage.create(at: seedURL)
        let lease = try PortablePackageLease.acquire(at: seed.rootURL)
        let inputs = try (1...2).map { index in
            let url = tempDirectory.appendingPathComponent("src-\(UUID().uuidString)-\(index).jpg")
            try Data(repeating: UInt8(index), count: 50_000).write(to: url)
            return PortablePackageImportSource(url: url)
        }
        let imported = try seed.importSources(inputs, lease: lease)
        seededAsset = imported.imported.first?.assetID
        try lease.release()
        return try PortableLibrarySession(
            at: seedURL,
            indexURL: tempDirectory.appendingPathComponent("\(UUID().uuidString).index"),
            projectionRoot: tempDirectory.appendingPathComponent("projection"),
            instanceID: instanceID, leasePolicy: policy)
    }

    private func firstAsset(_ package: PortableLibraryPackage) throws -> PortablePhotoAssetID {
        _ = package
        return try XCTUnwrap(seededAsset)
    }

    func testOwnLeaseOverloadAlsoRefusesOpenSessionTodayAndHoldingOverloadSucceeds() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let asset = try firstAsset(session.package)
        _ = try session.package.appendEditRevision(
            for: asset, document: EditDocument(light: .init(exposure: 0.5)), lease: session.lease)

        // The acquiring overload cannot work against an open library.
        XCTAssertThrowsError(
            try PortableLibraryBackup.run(
                package: session.package,
                to: tempDirectory.appendingPathComponent("acquiring.kromoralibrary"))
        ) { error in
            guard case .sourceBusy = error as? PortableLibraryBackupError else {
                return XCTFail("expected sourceBusy, got \(error)")
            }
        }

        let destination = tempDirectory.appendingPathComponent("held.kromoralibrary")
        let result = try PortableLibraryBackup.run(
            package: session.package, holding: session.lease, to: destination)
        let identity = try PortableLibraryBackup.identity(at: destination)
        XCTAssertEqual(identity.checkpointDigest, result.checkpointDigest)
        XCTAssertEqual(result.editRevisionCount, 1)

        // Ownership is intact and the session keeps writing afterwards.
        try session.lease.assertOwnership()
        _ = try session.package.appendEditRevision(
            for: asset, document: EditDocument(light: .init(exposure: 0.9)), lease: session.lease)
        // The snapshot is a point in time: it does not move when the source does.
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: destination).checkpointDigest,
            result.checkpointDigest)
    }

    func testFencedWriterIsExcludedForTheWholeCaptureAndNotLostAfterwards() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let asset = try firstAsset(session.package)
        let destination = tempDirectory.appendingPathComponent("fenced.kromoralibrary")
        let writerDone = OSAllocatedUnfairLock(initialState: false)
        let writerFinishedDuringCapture = OSAllocatedUnfairLock(initialState: false)
        let started = OSAllocatedUnfairLock(initialState: false)
        let package = session.package
        let lease = session.lease
        let writerQueue = DispatchQueue(label: "snapshot-spike-writer")
        let startWriter: @Sendable () -> Void = {
            writerQueue.async {
                _ = try? package.appendEditRevision(
                    for: asset, document: EditDocument(light: .init(exposure: 1.5)), lease: lease)
                writerDone.withLock { $0 = true }
            }
        }

        let result = try PortableLibraryBackup.run(
            package: session.package, holding: session.lease, to: destination,
            progress: { update in
                guard update.phase == .copying,
                    !started.withLock({
                        let was = $0
                        $0 = true
                        return was
                    })
                else { return }
                startWriter()
                // Give the writer ample time to commit if it were not excluded.
                Thread.sleep(forTimeInterval: 0.5)
                writerFinishedDuringCapture.withLock { $0 = writerDone.withLock { $0 } }
            })

        XCTAssertTrue(started.withLock { $0 })
        XCTAssertFalse(
            writerFinishedDuringCapture.withLock { $0 },
            "a fenced writer committed while the snapshot held the mutation lock")
        let deadline = Date().addingTimeInterval(10)
        while !writerDone.withLock({ $0 }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(writerDone.withLock { $0 }, "the queued writer must run after the capture")

        // The snapshot excludes the write that was queued behind it; the source includes it.
        XCTAssertEqual(result.editRevisionCount, 0)
        let live = try PortableLibraryBackup.identity(at: session.package.rootURL)
        XCTAssertNotEqual(live.checkpointDigest, result.checkpointDigest)
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: destination).checkpointDigest,
            result.checkpointDigest)
    }

    /// Control for the exclusion test: without a capture the same write finishes well inside the
    /// 0.5 s window, so the exclusion result is caused by the held mutation lock, not slowness.
    func testControlWriteCompletesQuicklyWithoutCapture() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let asset = try firstAsset(session.package)
        let started = Date()
        _ = try session.package.appendEditRevision(
            for: asset, document: EditDocument(light: .init(exposure: 1.5)), lease: session.lease)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testUnfencedWriterDuringCaptureIsDetectedNotPublished() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let destination = tempDirectory.appendingPathComponent("mutated.kromoralibrary")
        let manifest = session.package.rootURL.appendingPathComponent("manifest.json")
        let mutated = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try PortableLibraryBackup.run(
                package: session.package, holding: session.lease, to: destination,
                progress: { update in
                    if update.phase == .copying,
                        !mutated.withLock({
                            let was = $0
                            $0 = true
                            return was
                        })
                    {
                        var bytes = try! Data(contentsOf: manifest)
                        bytes.append(0x20)
                        try! bytes.write(to: manifest)
                    }
                })
        ) { error in
            guard case .sourceChanged = error as? PortableLibraryBackupError else {
                return XCTFail("expected sourceChanged, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try session.lease.assertOwnership()
    }

    func testRefusesALeaseForAnotherPackageAndLeavesNoDestination() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let otherURL = tempDirectory.appendingPathComponent("other.kromoralibrary")
        let other = try PortableLibraryPackage.create(at: otherURL)
        let otherLease = try PortablePackageLease.acquire(at: other.rootURL)
        defer { try? otherLease.release() }
        let destination = tempDirectory.appendingPathComponent("wrong.kromoralibrary")
        XCTAssertThrowsError(
            try PortableLibraryBackup.run(
                package: session.package, holding: otherLease, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testSessionLifetimeLeasePolicyAlsoSnapshotsAndKeepsOwnership() throws {
        let instanceID = UUID()
        let session = try makeSession(
            policy: .sessionLifetimeOSLock(
                instanceID: instanceID, allowsLegacyHeartbeatRecovery: false, isAvailable: { true }),
            instanceID: instanceID)
        defer { try? session.lease.release() }
        XCTAssertTrue(session.lease.isSessionLifetime)
        let destination = tempDirectory.appendingPathComponent("lifetime.kromoralibrary")
        let result = try PortableLibraryBackup.run(
            package: session.package, holding: session.lease, to: destination)
        XCTAssertEqual(
            try PortableLibraryBackup.identity(at: destination).checkpointDigest,
            result.checkpointDigest)
        try session.lease.assertOwnership()
        // A second owner is still refused: the capture never released or shared the lock.
        XCTAssertThrowsError(try PortablePackageLease.acquire(at: session.package.rootURL))
    }

    func testCancellationLeavesSourceWritableAndNoDestination() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let asset = try firstAsset(session.package)
        let destination = tempDirectory.appendingPathComponent("cancelled.kromoralibrary")
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try PortableLibraryBackup.run(
                package: session.package, holding: session.lease, to: destination,
                isCancelled: { cancelled.withLock { $0 } },
                progress: { update in
                    if update.phase == .copying { cancelled.withLock { $0 = true } }
                }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        // The mutation lock was released on the error path: a writer is not left blocked.
        _ = try session.package.appendEditRevision(
            for: asset, document: EditDocument(light: .init(exposure: 0.3)), lease: session.lease)
    }

    /// Under the writer lock, cloning each canonical root yields a private copy whose inventory
    /// matches the source, so a later two-phase capture can hash after the lock is released.
    func testDirectoryCloneCapturesCanonicalRootsAndEqualsSourceInventory() throws {
        let session = try makeSession()
        defer { try? session.lease.release() }
        let source = session.package.rootURL
        let staging = tempDirectory.appendingPathComponent("clone-staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try session.lease.withWriterMutationLock {
            for path in PortablePackageSnapshotCopy.canonicalRoots {
                let from = source.appendingPathComponent(path)
                guard FileManager.default.fileExists(atPath: from.path) else { continue }
                let to = staging.appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                XCTAssertEqual(
                    clonefile(from.path, to.path, 0), 0, "clonefile \(path) errno \(errno)")
            }
        }
        let expected = try PortablePackageSnapshotCopy.inventory(at: source, chunkSize: 1 << 20)
        let cloned = try PortablePackageSnapshotCopy.inventory(at: staging, chunkSize: 1 << 20)
        XCTAssertEqual(cloned, expected)
    }
}
