import Darwin
import Foundation
import XCTest
import os.lock

@testable import KromoraKit

/// KRMA-1316 (P2-02): session-lifetime OS-lock lease policy for app-local instances.
/// Actual suspension semantics remain B5-03; these pin ownership rules deterministically.
@MainActor
final class PortablePackageSessionLeaseTests: TempDirectoryTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let instanceID = UUID()

    private func lockURL(at packageURL: URL) -> URL {
        packageURL.appendingPathComponent("manifest.lock")
    }

    private func makePackage() throws -> URL {
        let url = tempDirectory.appendingPathComponent(
            "Library-\(UUID().uuidString).kromoralibrary")
        _ = try PortableLibraryPackage.create(at: url)
        return url
    }

    private func acquireSession(
        at packageURL: URL, instanceID: UUID? = nil,
        ownerID: UUID = UUID(), at date: Date? = nil,
        available: OSAllocatedUnfairLock<Bool>? = nil
    ) throws -> PortablePackageLease {
        try PortablePackageLease.acquire(
            at: packageURL, ownerID: ownerID, now: date ?? now,
            leasePolicy: .sessionLifetime(
                instanceID: instanceID ?? self.instanceID,
                isAvailable: { available?.withLock { $0 } ?? true }))
    }

    private func watchState(at packageURL: URL, _ text: String = "old") throws -> URL {
        let url = packageURL.appendingPathComponent("State/value.txt")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func leaseError(_ body: () throws -> Void) -> PortablePackageLeaseError? {
        do {
            try body()
            return nil
        } catch let error as PortablePackageLeaseError {
            return error
        } catch {
            XCTFail("expected a lease error, got \(error)")
            return nil
        }
    }

    private func witness(at packageURL: URL) throws -> PortablePackageSessionWitness {
        try PackageJSONCoder.decode(
            PortablePackageSessionWitness.self, from: Data(contentsOf: lockURL(at: packageURL)))
    }
    func testSecondWriterIsDeniedWhileFirstHoldsTheOSLock() throws {
        let packageURL = try makePackage()
        let first = try acquireSession(at: packageURL)
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .sessionLockHeld)
        XCTAssertEqual(
            leaseError {
                _ = try self.acquireSession(at: packageURL, instanceID: UUID())
            },
            .sessionLockHeld)
        // The denied attempts did not disturb the holder.
        XCTAssertNoThrow(try first.assertOwnership(at: now))
        XCTAssertEqual(try witness(at: packageURL).ownerID, first.ownerID)
        try first.release()
    }

    func testExternallyHeldDirectoryLockDeniesUntilReleased() throws {
        let packageURL = try makePackage()
        let descriptor = open(packageURL.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .sessionLockHeld)
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        close(descriptor)
        let lease = try acquireSession(at: packageURL)
        try lease.release()
    }

    func testHeartbeatAcquireDuringSessionAcquisitionFailsClosedBeforeWitness() throws {
        let packageURL = try makePackage()
        let witnessURL = lockURL(at: packageURL)
        let acquisitionTime = now
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let outcome = OSAllocatedUnfairLock<PortablePackageLeaseError?>(initialState: nil)
        // The second availability probe runs after the session holds the directory lock and
        // before it publishes its witness.
        let session = try PortablePackageLease.acquire(
            at: packageURL, now: now,
            leasePolicy: .sessionLifetime(
                instanceID: instanceID,
                isAvailable: {
                    let probe = probes.withLock { count in
                        count += 1
                        return count
                    }
                    guard probe == 2 else { return true }
                    XCTAssertFalse(FileManager.default.fileExists(atPath: witnessURL.path))
                    let finished = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async {
                        do {
                            _ = try PortablePackageLease.acquire(
                                at: packageURL, now: acquisitionTime)
                        } catch {
                            outcome.withLock { $0 = error as? PortablePackageLeaseError }
                        }
                        finished.signal()
                    }
                    XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
                    return true
                }))
        XCTAssertEqual(outcome.withLock { $0 }, .sessionLockHeld)
        XCTAssertNoThrow(try session.assertOwnership(at: now))
        try session.release()
    }

    func testHeartbeatAcquireNeverWaitsOutAHeldDirectoryLock() throws {
        let packageURL = try makePackage()
        let descriptor = open(packageURL.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        // Safety net: an acquisition that blocks succeeds after this and fails the assertion.
        let unlock = DispatchWorkItem { flock(descriptor, LOCK_UN) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: unlock)
        defer { unlock.cancel() }
        XCTAssertEqual(
            leaseError { _ = try PortablePackageLease.acquire(at: packageURL, now: self.now) },
            .sessionLockHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(at: packageURL).path))
    }

    func testHeartbeatAcquireStillWaitsOutABriefFenceHold() throws {
        let packageURL = try makePackage()
        let descriptor = open(packageURL.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let unlocked = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            close(descriptor)
            unlocked.signal()
        }
        let lease = try PortablePackageLease.acquire(at: packageURL, now: now)
        XCTAssertEqual(unlocked.wait(timeout: .now() + 30), .success)
        try lease.release()
    }

    func testHeartbeatExpiryNeverRevokesSessionLifetimeOwnership() throws {
        let packageURL = try makePackage()
        let stateURL = try watchState(at: packageURL)
        let first = try acquireSession(at: packageURL)
        let later = now.addingTimeInterval(24 * 3600)
        XCTAssertFalse(first.isExpired(at: later))
        XCTAssertNoThrow(try first.assertOwnership(at: later))
        XCTAssertNoThrow(try first.renew(now: later))
        var transaction = try PortablePackageTransaction.begin(
            at: packageURL, lease: first, now: later)
        try transaction.stage(data: Data("new".utf8), at: "State/value.txt")
        XCTAssertNoThrow(try transaction.commit(now: later))
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "new")
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL, at: later) },
            .sessionLockHeld)
        try first.release()
    }
    func testRestartReacquiresWithFreshTokenAndRecoversInterruptedTransaction() throws {
        let packageURL = try makePackage()
        let stateURL = try watchState(at: packageURL)
        let first = try acquireSession(at: packageURL)
        let injector = PortablePackageFaultInjector(failingAt: .publish)
        var transaction = try PortablePackageTransaction.begin(
            at: packageURL, lease: first, now: now, faultInjector: injector)
        try transaction.stage(data: Data("new".utf8), at: "State/value.txt")
        XCTAssertThrowsError(try transaction.commit(now: now)) { error in
            XCTAssertEqual(
                error as? PortablePackageTransactionError, .injectedFailure(.publish))
        }
        try first.release()
        // Clean release removes the witness; restore the crash leftover a killed process
        // would have left, so reacquisition must reclaim it under the OS lock.
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(at: packageURL).path))
        let leftover = PortablePackageSessionWitness(
            version: 1, instanceID: instanceID, ownerID: first.ownerID, acquiredAt: now)
        try PackageJSONCoder.encode(leftover).write(to: lockURL(at: packageURL))

        let second = try acquireSession(at: packageURL, at: now.addingTimeInterval(60))
        XCTAssertNotEqual(second.ownerID, first.ownerID)
        XCTAssertEqual(try witness(at: packageURL).ownerID, second.ownerID)
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "old")
        var next = try PortablePackageTransaction.begin(
            at: packageURL, lease: second, now: now)
        try next.stage(data: Data("committed".utf8), at: "State/value.txt")
        XCTAssertNoThrow(try next.commit(now: now))
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "committed")
        try second.release()
    }

    func testStaleTransactionCannotStageCommitOrAbortAfterReacquisition() throws {
        let packageURL = try makePackage()
        let stateURL = try watchState(at: packageURL)
        let first = try acquireSession(at: packageURL)
        var stale = try PortablePackageTransaction.begin(at: packageURL, lease: first, now: now)
        try stale.stage(data: Data("stale".utf8), at: "State/value.txt")
        try first.release()

        let second = try acquireSession(at: packageURL)
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "old")
        XCTAssertEqual(
            leaseError { try stale.stage(data: Data("x".utf8), at: "State/other.txt") },
            .notOwner)
        XCTAssertEqual(leaseError { try stale.commit(now: now) }, .notOwner)
        XCTAssertEqual(leaseError { try stale.abort(now: now) }, .notOwner)
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "old")
        XCTAssertEqual(try witness(at: packageURL).ownerID, second.ownerID)
        try second.release()
    }
    func testForcedFailuresAtMutationBoundariesRecoverUnderSessionLease() throws {
        for boundary in [
            PortablePackageTransactionBoundary.stage,
            .flush,
            .checksum,
            .publish,
            .leaseLoss,
        ] {
            let packageURL = try makePackage()
            let stateURL = try watchState(at: packageURL)
            let first = try acquireSession(at: packageURL)
            let injector = PortablePackageFaultInjector(failingAt: boundary)
            var transaction = try PortablePackageTransaction.begin(
                at: packageURL, lease: first, now: now, faultInjector: injector)
            if boundary == .stage {
                XCTAssertThrowsError(
                    try transaction.stage(data: Data("new".utf8), at: "State/value.txt"))
            } else {
                try transaction.stage(data: Data("new".utf8), at: "State/value.txt")
                XCTAssertThrowsError(try transaction.commit(now: now)) { error in
                    XCTAssertEqual(
                        error as? PortablePackageTransactionError,
                        .injectedFailure(boundary), "boundary \(boundary)")
                }
            }
            try first.release()
            let second = try acquireSession(at: packageURL)
            XCTAssertEqual(
                try String(contentsOf: stateURL, encoding: .utf8), "old", "boundary \(boundary)")
            var next = try PortablePackageTransaction.begin(
                at: packageURL, lease: second, now: now)
            try next.stage(data: Data("recovered".utf8), at: "State/value.txt")
            XCTAssertNoThrow(try next.commit(now: now))
            try second.release()
        }
    }

    func testMacHeartbeatLeaseInteroperabilityBothDirections() throws {
        let packageURL = try makePackage()
        let macLease = try PortablePackageLease.acquire(
            at: packageURL, now: now, duration: 10)
        // A Mac witness is a recovery stop for the session policy at any age: expiry alone
        // never authorizes the session lock to take over a heartbeat lease.
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .ownershipUncertain)
        XCTAssertEqual(
            leaseError {
                _ = try self.acquireSession(at: packageURL, at: self.now.addingTimeInterval(3600))
            },
            .ownershipUncertain)
        try macLease.release()

        let sessionLease = try acquireSession(at: packageURL)
        XCTAssertNil(PortablePackageLease.existingInfo(at: packageURL))
        XCTAssertEqual(
            leaseError {
                _ = try PortablePackageLease.acquire(at: packageURL, now: self.now)
            },
            .sessionLockHeld)
        XCTAssertThrowsError(
            try PortablePackageLease.recoverExpiredWriter(at: packageURL, now: now))
        try sessionLease.release()

        // After clean session release (witness removed), the Mac route opens normally.
        let reopened = try PortablePackageLease.acquire(at: packageURL, now: now)
        try reopened.release()
    }
    func testMalformedAndForeignWitnessHaltAcquisition() throws {
        let packageURL = try makePackage()
        try Data("not a witness".utf8).write(to: lockURL(at: packageURL))
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .ownershipUncertain)
        XCTAssertEqual(
            try String(contentsOf: lockURL(at: packageURL), encoding: .utf8), "not a witness")

        let foreign = PortablePackageSessionWitness(
            version: 1, instanceID: UUID(), ownerID: UUID(), acquiredAt: now)
        try PackageJSONCoder.encode(foreign).write(to: lockURL(at: packageURL))
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .ownershipUncertain)

        let wrongVersion = PortablePackageSessionWitness(
            version: 99, instanceID: instanceID, ownerID: UUID(), acquiredAt: now)
        try PackageJSONCoder.encode(wrongVersion).write(to: lockURL(at: packageURL))
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL) }, .ownershipUncertain)
    }

    func testRootReplacementIsDetectedAndSymlinkedRootIsRefused() throws {
        let packageURL = try makePackage()
        let lease = try acquireSession(at: packageURL)
        let movedURL = packageURL.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: packageURL, to: movedURL)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        XCTAssertEqual(leaseError { try lease.assertOwnership(at: self.now) }, .lostDuringSession)
        try? lease.release()

        let realURL = try makePackage()
        let linkURL = tempDirectory.appendingPathComponent(
            "Link-\(UUID().uuidString).kromoralibrary")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realURL)
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: linkURL) }, .ownershipUncertain)
        let legit = try acquireSession(at: realURL)
        try legit.release()
    }

    func testStorageAvailabilityGateHaltsWritesAndValidationResumes() throws {
        let packageURL = try makePackage()
        let stateURL = try watchState(at: packageURL)
        let available = OSAllocatedUnfairLock(initialState: false)
        XCTAssertEqual(
            leaseError { _ = try self.acquireSession(at: packageURL, available: available) },
            .ownershipUncertain)
        available.withLock { $0 = true }
        let lease = try acquireSession(at: packageURL, available: available)
        var transaction = try PortablePackageTransaction.begin(
            at: packageURL, lease: lease, now: now)
        try transaction.stage(data: Data("new".utf8), at: "State/value.txt")

        available.withLock { $0 = false }
        XCTAssertEqual(
            leaseError { try transaction.stage(data: Data("x".utf8), at: "State/other.txt") },
            .ownershipUncertain)
        XCTAssertEqual(leaseError { try transaction.commit(now: self.now) }, .ownershipUncertain)
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "old")

        available.withLock { $0 = true }
        XCTAssertNoThrow(try lease.assertOwnership(at: now))
        XCTAssertNoThrow(try transaction.commit(now: now))
        XCTAssertEqual(try String(contentsOf: stateURL, encoding: .utf8), "new")
        try lease.release()
    }
    func testRelocatedDirtyPackageRecoversWithRelativeBackupPaths() throws {
        let packageURL = try makePackage()
        let stateURL = try watchState(at: packageURL)
        let package = try PortableLibraryPackage.open(at: packageURL)
        let first = try acquireSession(at: packageURL)
        let injector = PortablePackageFaultInjector(failingAt: .publish)
        var transaction = try package.beginTransaction(
            lease: first, now: now, faultInjector: injector)
        try transaction.stage(data: Data("new".utf8), at: "State/value.txt")
        XCTAssertThrowsError(try transaction.commit(now: now))
        try first.release()

        // The persisted journal must not embed the absolute package path: a dirty package
        // relocated as a unit (app-container move) has to recover at its new location.
        let journalsURL = packageURL.appendingPathComponent("Recovery/Transactions")
        let journalFiles = try FileManager.default.contentsOfDirectory(atPath: journalsURL.path)
        XCTAssertEqual(journalFiles.count, 1)
        let journalText = try String(
            contentsOf: journalsURL.appendingPathComponent(journalFiles[0]), encoding: .utf8)
        XCTAssertFalse(journalText.contains(packageURL.path))
        let journal = try PackageJSONCoder.decode(
            PortablePackageTransactionJournal.self,
            from: Data(contentsOf: journalsURL.appendingPathComponent(journalFiles[0])))
        XCTAssertEqual(journal.files.first?.backupPath?.hasPrefix("Recovery/Staging/"), true)
        _ = journalText

        let relocatedURL = tempDirectory.appendingPathComponent(
            "Relocated-\(UUID().uuidString).kromoralibrary")
        try FileManager.default.moveItem(at: packageURL, to: relocatedURL)
        let second = try acquireSession(at: relocatedURL)
        let relocatedState = relocatedURL.appendingPathComponent("State/value.txt")
        XCTAssertEqual(try String(contentsOf: relocatedState, encoding: .utf8), "old")
        _ = stateURL
        try second.release()
    }
    func testLibrarySessionUsesSessionLifetimePolicyWhenSelected() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("projections", isDirectory: true))
        let entry = try registry.createInstance()
        let session = try PortableLibrarySession(
            instanceID: entry.instanceID, registry: registry,
            leasePolicy: .sessionLifetime(instanceID: entry.instanceID))
        XCTAssertEqual(session.instanceID, entry.instanceID)
        XCTAssertTrue(session.lease.isSessionLifetime)
        let packageURL = registry.packageURL(forInstanceID: entry.instanceID)
        XCTAssertEqual(
            leaseError {
                _ = try self.acquireSession(at: packageURL, instanceID: entry.instanceID)
            },
            .sessionLockHeld)
        let firstOwnerID = session.lease.ownerID
        await session.shutdown()
        let reacquired = try acquireSession(at: packageURL, instanceID: entry.instanceID)
        XCTAssertNotEqual(reacquired.ownerID, firstOwnerID)
        try reacquired.release()
    }

    func testPackageOpenerInstanceRouteKeepsHeartbeatLeaseOnMac() async throws {
        #if os(macOS)
            let registry = LocalLibraryRegistry(
                rootURL: tempDirectory.appendingPathComponent("projections", isDirectory: true))
            let entry = try registry.createInstance()
            let opened = try await PortablePackageOpener().open(
                instanceID: entry.instanceID, in: registry, allowsExpiredLeaseTakeover: false)
            XCTAssertEqual(opened.instanceID, entry.instanceID)
            XCTAssertFalse(opened.lease.isSessionLifetime)
            opened.releaseUnbound()
        #endif
    }
}
