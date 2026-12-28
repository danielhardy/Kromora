import Foundation
import XCTest

@testable import KromoraKit

@MainActor
final class LibraryTransferServiceTests: TempDirectoryTestCase {
    func testPrepareImportReportsIdenticalRegisteredCopyAndRestoreCreatesNewInstance() async throws
    {
        let package = try PortableLibraryPackage.create(
            at: tempDirectory.appendingPathComponent("source.kromoralibrary"))
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        let sourceFile = tempDirectory.appendingPathComponent("source.jpg")
        try Data(repeating: 0x34, count: 1024).write(to: sourceFile)
        _ = try package.importSources([PortablePackageImportSource(url: sourceFile)], lease: lease)
        try lease.release()
        let snapshot = tempDirectory.appendingPathComponent("snapshot.kromoralibrary")
        _ = try PortableLibraryBackup.run(package: package, to: snapshot)
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let original = try PortableLibraryRestore.run(from: snapshot, into: registry)
        let archive = tempDirectory.appendingPathComponent("chosen.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: snapshot, to: archive)

        let service = LibraryTransferService(registry: registry)
        let prepared = try await service.prepareImport(archive: archive)
        XCTAssertEqual(
            prepared.comparisons,
            [
                .init(instanceID: original.instanceID, relation: .identical)
            ])
        let restored = try await service.completeImport(prepared)
        XCTAssertNotEqual(restored.instanceID, original.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().entries.count, 2)
    }

    // MARK: - Recorded transfers

    private func ledgerDirectory() -> URL { tempDirectory.appendingPathComponent("Jobs") }

    private func copyLedger(_ label: String) throws -> URL {
        let copy = tempDirectory.appendingPathComponent("crash-\(label)")
        try FileManager.default.copyItem(at: ledgerDirectory(), to: copy)
        return copy
    }

    func testRestoreInterruptedAtEveryReceiptCreatesExactlyOneCopy() async throws {
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let registryRoot = tempDirectory.appendingPathComponent("registry")
        let registry = LocalLibraryRegistry(rootURL: registryRoot)
        let ledger = ExportJobLedger(directory: ledgerDirectory())
        var crashes: [URL] = []
        ledger.didPersist = { [unowned self] in
            do { crashes.append(try copyLedger("\(crashes.count)")) } catch { XCTFail("\(error)") }
        }
        let service = LibraryTransferService(registry: registry, ledger: ledger)
        let prepared = try await service.prepareImport(archive: archive)
        let beforeRestore = try copyLedger("confirm")
        _ = try await service.completeImport(prepared)
        XCTAssertTrue(ledger.transfers.isEmpty)
        XCTAssertEqual(try registry.loadSnapshot().entries.count, 1)

        // The restore published; a crash before the record was removed must not repeat it.
        let finished = LibraryTransferService(
            registry: registry, ledger: ExportJobLedger(directory: beforeRestore))
        finished.reconcileInterrupted()
        XCTAssertTrue(finished.interrupted.isEmpty)
        XCTAssertEqual(try registry.loadSnapshot().entries.count, 1)

        // Every earlier boundary retries into an empty registry and ends with one copy.
        for (index, disk) in crashes.dropLast().enumerated() {
            let fresh = LocalLibraryRegistry(
                rootURL: tempDirectory.appendingPathComponent("fresh-\(index)"))
            let next = ExportJobLedger(directory: disk)
            let retrying = LibraryTransferService(registry: fresh, ledger: next)
            retrying.reconcileInterrupted()
            let job = try XCTUnwrap(retrying.interrupted.first)
            if let again = try await retrying.retry(job.id) {
                _ = try await retrying.completeImport(again)
            }
            XCTAssertEqual(try fresh.loadSnapshot().entries.count, 1)
            XCTAssertTrue(next.transfers.isEmpty)
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: next.stagingRoot.path), [])
        }
    }

    func testInterruptedExportRemovesPartialsAndRevokedAccessStaysRetryable() async throws {
        let package = try makeLibrary(named: "source")
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let folder = tempDirectory.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent("out.kromoratransfer")
        let ledger = ExportJobLedger(directory: ledgerDirectory())
        var job = LedgerTransferJob(
            kind: .export, accessURL: folder, fileName: destination.lastPathComponent)
        job.libraryID = package.manifest.libraryID
        try ledger.save(job)
        for partial in PortableLibraryTransferArchive.partialURLs(
            for: job.id, destination: destination)
        {
            try Data("partial".utf8).write(to: partial)
        }

        let revoked = LibraryTransferService(
            registry: registry, ledger: ledger, accessProvider: { _ in nil })
        revoked.reconcileInterrupted()
        XCTAssertEqual(revoked.interrupted.map(\.id), [job.id])
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        do {
            try await revoked.retry(job.id, package: package, lease: lease)
            XCTFail("A revoked destination cannot be written")
        } catch {
            XCTAssertEqual(error as? PortableLibraryTransferError, .accessLost)
        }
        XCTAssertEqual(revoked.interrupted.map(\.id), [job.id], "still retryable")

        let granted = LibraryTransferService(registry: registry, ledger: ledger)
        granted.reconcileInterrupted()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try await granted.retry(job.id, package: package, lease: lease)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path),
            ["out.kromoratransfer"])
        XCTAssertTrue(ledger.transfers.isEmpty)

        // A crash after publication is recognized and nothing is exported again.
        try ledger.save(job)
        let published = try Data(contentsOf: destination)
        granted.reconcileInterrupted()
        XCTAssertTrue(ledger.transfers.isEmpty)
        XCTAssertTrue(granted.interrupted.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destination), published)
    }

    func testTransferDoesNotStartWhenItsLedgerAdmissionCannotBePersisted() async throws {
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let package = try makeLibrary(named: "local")
        let jobs = ledgerDirectory()
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        // A directory at the ledger filename makes the atomic ledger write fail deterministically.
        try FileManager.default.createDirectory(
            at: jobs.appendingPathComponent("ExportJobLedger.json"),
            withIntermediateDirectories: false)
        let ledger = ExportJobLedger(directory: jobs)
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let service = LibraryTransferService(registry: registry, ledger: ledger)

        do {
            _ = try await service.prepareImport(archive: archive)
            XCTFail("An import without a durable job record must not start")
        } catch {}

        XCTAssertTrue(ledger.transfers.isEmpty)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: ledger.stagingRoot.path), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))

        let destinationFolder = tempDirectory.appendingPathComponent(
            "destination", isDirectory: true)
        try FileManager.default.createDirectory(
            at: destinationFolder, withIntermediateDirectories: true)
        let destination = destinationFolder.appendingPathComponent("out.kromoratransfer")
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        do {
            _ = try await service.exportLibrary(package: package, lease: lease, to: destination)
            XCTFail("An export without a durable job record must not start")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(ledger.transfers.isEmpty)
    }

    private func makeLibrary(named name: String, payload: UInt8 = 0x34) throws
        -> PortableLibraryPackage
    {
        let package = try PortableLibraryPackage.create(
            at: tempDirectory.appendingPathComponent("\(name).kromoralibrary"))
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        let file = tempDirectory.appendingPathComponent("\(name).jpg")
        try Data(repeating: payload, count: 1024).write(to: file)
        _ = try package.importSources([PortablePackageImportSource(url: file)], lease: lease)
        return package
    }

    private func transferArchive(of package: PortableLibraryPackage, named name: String) throws
        -> URL
    {
        let archive = tempDirectory.appendingPathComponent("\(name).kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: package.rootURL, to: archive)
        return archive
    }

    func testOtherLibraryIsNeverTreatedAsAMatchingCopy() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let local = try makeLibrary(named: "local", payload: 0x11)
        let localSnapshot = tempDirectory.appendingPathComponent("local-snapshot.kromoralibrary")
        _ = try PortableLibraryBackup.run(package: local, to: localSnapshot)
        _ = try PortableLibraryRestore.run(from: localSnapshot, into: registry)
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")

        let service = LibraryTransferService(registry: registry)
        let prepared = try await service.prepareImport(archive: archive)

        XCTAssertEqual(prepared.comparisons.map(\.relation), [.differentLibrary])
        XCTAssertNil(prepared.matchingInstanceID)
        XCTAssertFalse(prepared.isIdenticalToRegisteredCopy)
        _ = try await service.completeImport(prepared)
        XCTAssertEqual(try registry.loadSnapshot().entries.count, 2)
    }

    func testChangedCopyOfSameLibraryIsPresentedAsDivergentAndImportsAsNewInstance() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let source = try makeLibrary(named: "source")
        let base = tempDirectory.appendingPathComponent("base.kromoralibrary")
        _ = try PortableLibraryBackup.run(package: source, to: base)
        let original = try PortableLibraryRestore.run(from: base, into: registry)
        // The local source library moves on after the archive's checkpoint was taken.
        let lease = try PortablePackageLease.acquire(at: source.rootURL)
        let extra = tempDirectory.appendingPathComponent("extra.jpg")
        try Data(repeating: 0x77, count: 2048).write(to: extra)
        _ = try source.importSources([PortablePackageImportSource(url: extra)], lease: lease)
        try lease.release()
        let changed = tempDirectory.appendingPathComponent("changed.kromoralibrary")
        _ = try PortableLibraryBackup.run(package: source, to: changed)
        let archive = tempDirectory.appendingPathComponent("changed.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: changed, to: archive)

        let service = LibraryTransferService(registry: registry)
        let prepared = try await service.prepareImport(archive: archive)

        XCTAssertEqual(prepared.comparisons.map(\.instanceID), [original.instanceID])
        XCTAssertNotEqual(prepared.comparisons.first?.relation, .identical)
        XCTAssertNotEqual(prepared.comparisons.first?.relation, .differentLibrary)
        XCTAssertEqual(prepared.matchingInstanceID, original.instanceID)
        XCTAssertFalse(prepared.isIdenticalToRegisteredCopy)
        let restored = try await service.completeImport(prepared)
        XCTAssertNotEqual(restored.instanceID, original.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().entries.count, 2)
    }

    func testCorruptArchiveLeavesRegistryAndStagingUnchanged() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        var bytes = try Data(contentsOf: archive)
        bytes[bytes.count - 1] ^= 0xff
        try bytes.write(to: archive)

        let service = LibraryTransferService(registry: registry)
        do {
            _ = try await service.prepareImport(archive: archive)
            XCTFail("A corrupt archive must be rejected")
        } catch {}

        XCTAssertNotNil(service.errorMessage)
        XCTAssertFalse(service.isBusy)
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testCancelledImportPreparationStagesNothing() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let service = LibraryTransferService(registry: registry)
        do {
            _ = try await service.prepareImport(archive: archive, isCancelled: { true })
            XCTFail("A cancelled import must not produce a prepared import")
        } catch {}
        XCTAssertFalse(service.isBusy)
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testInsufficientImportSpaceRejectsBeforeStagingAndRemovesTemporaryDirectory() async throws
    {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let stagingBefore = try FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
        )
        .filter { $0.lastPathComponent.hasPrefix("KromoraTransfer-") }
        let service = LibraryTransferService(registry: registry, availableSpace: { _ in 1 })

        do {
            _ = try await service.prepareImport(archive: archive)
            XCTFail("Insufficient space must reject the import")
        } catch {
            XCTAssertEqual(error as? PortableLibraryTransferArchive.Failure, .insufficientSpace)
        }
        XCTAssertEqual(
            service.errorMessage, "There is not enough free space to complete this transfer.")

        let stagingAfter = try FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
        )
        .filter { $0.lastPathComponent.hasPrefix("KromoraTransfer-") }
        XCTAssertEqual(stagingAfter, stagingBefore)
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testExportSpaceEstimateUsesDestinationCapacityAndSnapshotTwice() async throws {
        let package = try makeLibrary(named: "estimate")
        let destination = tempDirectory.appendingPathComponent("external")
        let service = LibraryTransferService(
            registry: LocalLibraryRegistry(
                rootURL: tempDirectory.appendingPathComponent("registry")),
            availableSpace: { url in
                XCTAssertEqual(url, destination)
                return 1234
            })

        let estimate = try await service.exportSpaceEstimate(
            for: package.rootURL, destination: destination)
        let derived = package.rootURL.appendingPathComponent("Derived/Thumbnails")
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1 << 20).write(
            to: derived.appendingPathComponent("00.pack"))
        let withCaches = try await service.exportSpaceEstimate(
            for: package.rootURL, destination: destination)

        XCTAssertEqual(withCaches.snapshot, estimate.snapshot)
        let inventory = try PortableLibraryBackup.verifiedInventory(at: package.rootURL)
        XCTAssertGreaterThanOrEqual(estimate.snapshot, Int64(inventory.identity.totalBytes))
        XCTAssertGreaterThan(estimate.snapshot, 0)
        XCTAssertEqual(estimate.peak, estimate.snapshot * 2)
        XCTAssertEqual(estimate.available, 1234)
    }

    func testExportOfOpenSessionKeepsLeaseAndNeverOverwritesDestination() async throws {
        let package = try makeLibrary(named: "open")
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let service = LibraryTransferService(registry: registry)
        let destination = tempDirectory.appendingPathComponent("out.kromoratransfer")

        let identity = try await service.exportLibrary(
            package: package, lease: lease, to: destination)
        XCTAssertEqual(identity.libraryID, package.manifest.libraryID)
        XCTAssertNoThrow(try lease.assertOwnership())

        let existing = try Data(contentsOf: destination)
        do {
            _ = try await service.exportLibrary(package: package, lease: lease, to: destination)
            XCTFail("An existing destination must not be replaced")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        XCTAssertFalse(service.isBusy)
    }

    func testUniqueExportNameIncludesLibraryPrefixAndTimestamp() {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let first = LibraryTransferService.uniqueExportName(
            for: id, now: Date(timeIntervalSince1970: 1_700_000_000))
        let second = LibraryTransferService.uniqueExportName(
            for: id, now: Date(timeIntervalSince1970: 1_700_000_001))
        XCTAssertTrue(first.hasPrefix("Kromora-Library-AAAAAAAA-"))
        XCTAssertTrue(first.hasSuffix(".kromoratransfer"))
        XCTAssertNotEqual(first, second)
    }

    func testExportRefusesWhenDestinationLacksPeakSpace() async throws {
        let package = try makeLibrary(named: "tight")
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let service = LibraryTransferService(registry: registry, availableSpace: { _ in 1 })
        let destination = tempDirectory.appendingPathComponent("tight.kromoratransfer")

        do {
            _ = try await service.exportLibrary(package: package, lease: lease, to: destination)
            XCTFail("Export must refuse a destination without peak space")
        } catch {
            guard
                case .insufficientExportSpace(let required, let available) =
                    error as? PortableLibraryTransferError
            else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertGreaterThan(required, available)
            XCTAssertEqual(available, 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(service.isBusy)
    }

    func testCancelPreparedImportRemovesStagingAndLeavesRegistryUnchanged() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let service = LibraryTransferService(registry: registry)
        let prepared = try await service.prepareImport(archive: archive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.stagingRoot.path))

        service.cancel(prepared)

        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.stagingRoot.path))
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testRetryAfterFailedImportCanPrepareAgain() async throws {
        let registry = LocalLibraryRegistry(
            rootURL: tempDirectory.appendingPathComponent("registry"))
        let archive = try transferArchive(of: try makeLibrary(named: "remote"), named: "remote")
        let failing = LibraryTransferService(registry: registry, availableSpace: { _ in 1 })

        do {
            _ = try await failing.prepareImport(archive: archive)
            XCTFail("The first import must fail the space check")
        } catch {
            XCTAssertEqual(error as? PortableLibraryTransferArchive.Failure, .insufficientSpace)
        }

        let succeeding = LibraryTransferService(registry: registry)
        let prepared = try await succeeding.prepareImport(archive: archive)
        XCTAssertFalse(prepared.isIdenticalToRegisteredCopy)
        succeeding.cancel(prepared)
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

}
