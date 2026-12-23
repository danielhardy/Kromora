import Foundation
import XCTest
import os.lock

@testable import KromoraKit

/// KRMA-1324 (P2-13): writer-lease suspension for backgrounding and foreground
/// revalidation, per lease policy. Expiry, conflicting-owner and unavailable-storage
/// (protected-data analogue) cases are simulated with injected clocks and availability;
/// actual suspension semantics remain the physical B5-03 qualification.
@MainActor
final class PortableLibrarySessionLifecycleTests: TempDirectoryTestCase {

    private final class TestClock: @unchecked Sendable {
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
            defer { lock.unlock() }
            value = value.addingTimeInterval(seconds)
        }
    }

    private func makeHeartbeatSession(
        named name: String, clock: TestClock, duration: TimeInterval = 180
    ) throws -> (session: PortableLibrarySession, packageURL: URL) {
        let packageURL = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let session = try PortableLibrarySession(
            at: packageURL,
            leaseDuration: duration,
            clock: .init(now: { clock.now() }),
            scheduler: nil
        )
        return (session, packageURL)
    }

    private func writeJPEG(named name: String) throws -> URL {
        // Distinct widths keep the deterministic fixture bytes distinct, so the managed
        // import's duplicate policy does not collapse separate test imports into one.
        try Fixtures.writeJPEG(
            width: 16 + name.count, height: 12, orientation: 1, named: name, in: tempDirectory)
    }

    func testHeartbeatSuspensionReleasesLeasePausesWritesAndForegroundReacquires() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 30_000))
        let (session, packageURL) = try makeHeartbeatSession(named: "Suspend", clock: clock)
        let lockURL = packageURL.appendingPathComponent("manifest.lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))

        await session.suspendLeaseForBackground()
        XCTAssertTrue(session.isWriteAdmissionPaused)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: lockURL.path),
            "the heartbeat lease is released once the checkpoint has drained")
        XCTAssertThrowsError(try session.importURLs([writeJPEG(named: "while-suspended.jpg")])) {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .suspendedForBackground)
        }

        let verified = await session.verifyLeaseForForeground()
        XCTAssertTrue(verified)
        XCTAssertFalse(session.isWriteAdmissionPaused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        let result = try session.importURLs([writeJPEG(named: "after-foreground.jpg")])
        XCTAssertEqual(result.imported.count, 1)
        await session.shutdown()
    }

    func testConflictingOwnerWhileSuspendedKeepsWritesPausedAndAcknowledgedDataIntact() async throws
    {
        let clock = TestClock(Date(timeIntervalSince1970: 40_000))
        let (session, packageURL) = try makeHeartbeatSession(named: "Conflict", clock: clock)
        let kept = try session.importURLs([writeJPEG(named: "acknowledged.jpg")])
        XCTAssertEqual(kept.imported.count, 1)

        await session.suspendLeaseForBackground()
        // A conflicting writer takes the released lock while this session is suspended.
        let rival = try PortablePackageLease.acquire(at: packageURL, now: clock.now())
        let verifiedAgainstRival = await session.verifyLeaseForForeground()
        XCTAssertFalse(verifiedAgainstRival, "a taken lease must never be stolen back")
        XCTAssertTrue(session.isWriteAdmissionPaused)
        XCTAssertThrowsError(try session.importURLs([writeJPEG(named: "blocked.jpg")])) {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .suspendedForBackground)
        }
        // The acknowledged import is untouched by the suspension and the failed reacquire.
        let record = try session.package.readAssetRecord(for: kept.imported[0].assetID)
        XCTAssertEqual(record.identity.assetID, kept.imported[0].assetID)

        try rival.release()
        let verifiedAfterRelease = await session.verifyLeaseForForeground()
        XCTAssertTrue(verifiedAfterRelease, "suspension is retryable, not latched as loss")
        let result = try session.importURLs([writeJPEG(named: "resumed.jpg")])
        XCTAssertEqual(result.imported.count, 1)
        await session.shutdown()
    }

    func testWakePastExpiryWithNoOtherWriterRecoversOwnLease() async throws {
        // The Mac-sleep analogue: never suspended, heartbeat expiry passes, wake renews.
        let clock = TestClock(Date(timeIntervalSince1970: 60_000))
        let (session, _) = try makeHeartbeatSession(
            named: "WakeExpired", clock: clock, duration: 60)
        clock.advance(3_600)
        let verified = await session.verifyLeaseForForeground()
        XCTAssertTrue(verified)
        XCTAssertFalse(session.isWriteAdmissionPaused)
        XCTAssertEqual(
            try session.importURLs([writeJPEG(named: "after-wake.jpg")]).imported.count, 1)
        await session.shutdown()
    }

    func testSessionLifetimeLeaseIsHeldThroughSuspensionAndUnavailableStorageDoesNotLatch()
        async throws
    {
        let packageURL = tempDirectory.appendingPathComponent("SessionLifetime.kromoralibrary")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let instanceID = UUID()
        let available = OSAllocatedUnfairLock(initialState: true)
        let session = try PortableLibrarySession(
            at: packageURL,
            instanceID: instanceID,
            leasePolicy: .sessionLifetime(
                instanceID: instanceID,
                isAvailable: { available.withLock { $0 } })
        )
        await session.suspendLeaseForBackground()
        XCTAssertTrue(session.isWriteAdmissionPaused, "writes pause even though the lock is held")
        XCTAssertThrowsError(
            try PortablePackageLease.acquire(
                at: packageURL, leasePolicy: .sessionLifetime(instanceID: instanceID))
        ) {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .sessionLockHeld)
        }

        available.withLock { $0 = false }
        let protectedData = await session.verifyLeaseForForeground()
        XCTAssertFalse(
            protectedData, "unavailable storage pauses writes without guessing ownership")
        XCTAssertThrowsError(try session.importURLs([writeJPEG(named: "protected.jpg")])) {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .suspendedForBackground)
        }

        available.withLock { $0 = true }
        let verified = await session.verifyLeaseForForeground()
        XCTAssertTrue(
            verified, "the lock survived suspension and protection; verification resumes writes")
        XCTAssertEqual(
            try session.importURLs([writeJPEG(named: "unprotected.jpg")]).imported.count, 1)
        await session.shutdown()
    }

    func testCullingChangesHeldWhileSuspendedDrainAfterForegroundVerification() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 70_000))
        let (session, packageURL) = try makeHeartbeatSession(named: "Culling", clock: clock)
        let imported = try session.importURLs([writeJPEG(named: "rate-me.jpg")])
        let assetID = imported.imported[0].assetID

        await session.suspendLeaseForBackground()
        session.enqueueLibraryStateUpdates(
            [.init(assetID: assetID, rating: 5, flag: .pick)],
            onFailure: { _ in })
        let suspendedFlush = await session.flushPendingLibraryState()
        XCTAssertEqual(suspendedFlush.succeeded, false, "no drain runs against a suspended lease")

        let verified = await session.verifyLeaseForForeground()
        XCTAssertTrue(verified)
        let resumedFlush = await session.flushPendingLibraryState()
        XCTAssertEqual(resumedFlush, .success)
        let reopened = try PortableLibraryPackage.open(at: packageURL)
        let shard = try reopened.readMembershipShard(
            PortableLibraryPackage.shard(for: assetID))
        let entry = try XCTUnwrap(shard.entries.first { $0.assetID == assetID })
        XCTAssertEqual(entry.summary.rating, 5)
        await session.shutdown()
    }

    func testRivalMembershipCommitDuringSuspensionRequiresReopenAndPreservesRivalChange() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 80_000))
        let (session, packageURL) = try makeHeartbeatSession(named: "RivalCommit", clock: clock)
        let imported = try session.importURLs([writeJPEG(named: "rival-flag.jpg")])
        let assetID = imported.imported[0].assetID
        await session.suspendLeaseForBackground()

        let rival = try PortablePackageLease.acquire(at: packageURL, now: clock.now())
        let rivalPackage = try PortableLibraryPackage.open(at: packageURL)
        _ = try PortableLibrarySession.writeLibraryState(
            [.init(assetID: assetID, rating: 4, flag: .pick)],
            package: rivalPackage, lease: rival, now: clock.now())
        try rival.release()

        let verified = await session.verifyLeaseForForeground()
        XCTAssertFalse(verified, "a clean rival commit invalidates the suspended projection")
        XCTAssertTrue(session.isWriteAdmissionPaused)
        XCTAssertTrue(session.requiresLibraryReopen)
        let retried = await session.verifyLeaseForForeground()
        XCTAssertFalse(retried, "a stale projection stays fenced until the library is reopened")
        XCTAssertThrowsError(try session.updateLibraryState(
            for: assetID, rating: 1, flag: .reject)) {
            XCTAssertEqual($0 as? PortablePackageLeaseError, .suspendedForBackground)
        }

        let reopened = try PortableLibraryPackage.open(at: packageURL)
        let shard = try reopened.readMembershipShard(PortableLibraryPackage.shard(for: assetID))
        let entry = try XCTUnwrap(shard.entries.first { $0.assetID == assetID })
        XCTAssertEqual(entry.summary.rating, 4)
        XCTAssertEqual(entry.summary.flag, PhotoFlag.pick.rawValue)
        await session.shutdown()
    }
}
