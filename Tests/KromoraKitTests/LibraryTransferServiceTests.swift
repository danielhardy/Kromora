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

}
