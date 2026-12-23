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

}
