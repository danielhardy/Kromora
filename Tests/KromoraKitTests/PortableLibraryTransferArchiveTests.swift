import CryptoKit
import Foundation
import XCTest
import os

@testable import KromoraKit

private struct CrossPlatformTransferExpectation: Codable {
    let libraryID: UUID
    let originals: [PortableLibrarySnapshotFile]
    let assetIDs: Set<PortablePhotoAssetID>
    let culledAssetID: PortablePhotoAssetID
}

final class PortableLibraryTransferArchiveTests: TempDirectoryTestCase {
    private func package() throws -> PortableLibraryPackage {
        let root = tempDirectory.appendingPathComponent("library.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: root)
        let lease = try PortablePackageLease.acquire(at: root)
        defer { try? lease.release() }
        let original = tempDirectory.appendingPathComponent("original.jpg")
        try Data(repeating: 0x5a, count: 200_000).write(to: original)
        _ = try package.importSources([PortablePackageImportSource(url: original)], lease: lease)
        return package
    }

    /// Cross-platform round trip driven by scripts/ci-mobile.sh: `prepare` and `verify` run on
    /// the Mac, `simulator` on an iOS destination, all sharing one fresh host directory.
    @MainActor
    func testCrossPlatformTransferRoundTripWhenConfigured() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let exchangePath = environment["KROMORA_TRANSFER_EXCHANGE"],
            let stage = environment["KROMORA_TRANSFER_STAGE"]
        else { throw XCTSkip("Driven by scripts/ci-mobile.sh smoke") }
        let exchange = URL(fileURLWithPath: exchangePath, isDirectory: true)
        let sourceArchive = exchange.appendingPathComponent("source.kromoratransfer")
        let returnedArchive = exchange.appendingPathComponent("returned.kromoratransfer")
        let expectationURL = exchange.appendingPathComponent("expected.json")
        func expectation() throws -> CrossPlatformTransferExpectation {
            try JSONDecoder().decode(
                CrossPlatformTransferExpectation.self, from: Data(contentsOf: expectationURL))
        }
        func originals(at root: URL) throws -> [PortableLibrarySnapshotFile] {
            try PortableLibraryBackup.verifiedInventory(at: root).files
                .filter {
                    $0.relativePath.hasPrefix("Assets/") && $0.relativePath.hasSuffix(".jpg")
                }
        }
        func assertCulled(
            _ session: PortableLibrarySession, _ expected: CrossPlatformTransferExpectation
        ) {
            let entries = session.queryController.index.entries
            XCTAssertEqual(Set(entries.map(\.assetID)), expected.assetIDs)
            for entry in entries {
                let isCulled = entry.assetID == expected.culledAssetID
                XCTAssertEqual(entry.summary.rating ?? 0, isCulled ? 4 : 0)
                XCTAssertEqual(entry.summary.flag == "pick", isCulled)
            }
        }

        switch stage {
        case "prepare":
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceArchive.path))
            let root = tempDirectory.appendingPathComponent("source.kromoralibrary")
            let source = try PortableLibraryPackage.create(at: root)
            let images = try [19, 23].map { width in
                try Fixtures.writeJPEG(
                    width: width, height: 13, orientation: 1,
                    named: "transfer-\(width).jpg", in: tempDirectory)
            }
            let lease = try PortablePackageLease.acquire(at: root)
            defer { try? lease.release() }
            _ = try source.importSources(
                images.map { PortablePackageImportSource(url: $0) }, lease: lease)
            try lease.release()
            let session = try PortableLibrarySession(at: root)
            let assetIDs = session.queryController.index.entries.map(\.assetID)
            await session.shutdown()
            XCTAssertEqual(assetIDs.count, 2)
            let files = try originals(at: root)
            XCTAssertEqual(files.count, 2)
            let expected = CrossPlatformTransferExpectation(
                libraryID: try PortableLibraryBackup.verifiedInventory(at: root).identity.libraryID,
                originals: files, assetIDs: Set(assetIDs),
                culledAssetID: try XCTUnwrap(assetIDs.last))
            _ = try PortableLibraryTransferArchive.export(snapshotAt: root, to: sourceArchive)
            try JSONEncoder().encode(expected).write(to: expectationURL, options: .atomic)
        case "simulator":
            let expected = try expectation()
            let root = tempDirectory.appendingPathComponent("imported.kromoralibrary")
            _ = try PortableLibraryTransferArchive.importArchive(at: sourceArchive, to: root)
            let session = try PortableLibrarySession(at: root)
            try session.updateLibraryState(for: expected.culledAssetID, rating: 4, flag: .pick)
            assertCulled(session, expected)
            await session.shutdown()
            let reopened = try PortableLibrarySession(at: root)
            assertCulled(reopened, expected)
            await reopened.shutdown()
            _ = try PortableLibraryTransferArchive.export(snapshotAt: root, to: returnedArchive)
        case "verify":
            let expected = try expectation()
            let root = tempDirectory.appendingPathComponent("returned.kromoralibrary")
            _ = try PortableLibraryTransferArchive.importArchive(at: returnedArchive, to: root)
            XCTAssertEqual(
                try PortableLibraryBackup.verifiedInventory(at: root).identity.libraryID,
                expected.libraryID)
            XCTAssertEqual(try originals(at: root), expected.originals)
            let session = try PortableLibrarySession(at: root)
            assertCulled(session, expected)
            await session.shutdown()
        default:
            XCTFail("Unknown transfer stage: \(stage)")
        }
    }

    func testArchiveRoundTripPreservesVerifiedCheckpointAndOmitsDerivedData() throws {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("library.kromoratransfer")
        let before = try PortableLibraryBackup.identity(at: source.rootURL)
        XCTAssertEqual(
            try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: archive),
            before)
        let unpacked = tempDirectory.appendingPathComponent("unpacked.kromoralibrary")
        let result = try PortableLibraryTransferArchive.importArchive(at: archive, to: unpacked)
        XCTAssertEqual(try PortableLibraryBackup.identity(at: unpacked), before)
        XCTAssertEqual(result.libraryID, source.manifest.libraryID)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("Derived").path))
    }

    func testActiveLibraryCanExportUnderItsExistingLease() throws {
        let source = try package()
        let expected = try PortableLibraryBackup.identity(at: source.rootURL)
        let lease = try PortablePackageLease.acquire(at: source.rootURL)
        defer { try? lease.release() }
        let archive = tempDirectory.appendingPathComponent("active.kromoratransfer")

        let identity = try PortableLibraryTransferArchive.export(
            package: source, holding: lease, to: archive)

        XCTAssertEqual(identity, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertNoThrow(try lease.assertOwnership())
    }

    func testRejectsCorruptionTrailingBytesAndInsufficientSpaceWithoutPublication() throws {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("library.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: archive)
        let candidate = tempDirectory.appendingPathComponent("candidate.kromoralibrary")
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(
                at: archive, to: candidate, availableBytes: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
        let bytes = try Data(contentsOf: archive)
        try (bytes + Data([0])).write(to: archive)
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(at: archive, to: candidate))
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
    }

    func testCancellationCleansStagingAndExistingDestinationIsNeverReplaced() throws {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("library.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: archive)
        let destination = tempDirectory.appendingPathComponent("candidate.kromoralibrary")
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(
                at: archive, to: destination, isCancelled: { true }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(at: archive, to: destination))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
        XCTAssertFalse(siblings.contains { $0.hasSuffix(".staging") })
    }

    // MARK: - Hostile and failure-path archives

    private typealias Entry = PortableLibraryTransferArchive.Inventory.Entry

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hand-assembles an archive so hostile headers can be exercised without the exporter.
    private func craft(
        entries: [(path: String, data: Data)], declaredHeaderLength: Int? = nil,
        payloadOverride: Data? = nil
    ) throws -> URL {
        let inventory = PortableLibraryTransferArchive.Inventory(
            libraryID: UUID(),
            entries: entries.map {
                Entry(path: $0.path, size: UInt64($0.data.count), sha256: sha($0.data))
            })
        let header = try JSONEncoder().encode(inventory)
        var bytes = PortableLibraryTransferArchive.magic
        bytes.append(
            Data(String(format: "%08x", declaredHeaderLength ?? header.count).utf8))
        bytes.append(Data(sha(header).utf8))
        bytes.append(header)
        bytes.append(payloadOverride ?? entries.reduce(into: Data()) { $0.append($1.data) })
        let url = tempDirectory.appendingPathComponent(
            "crafted-\(UUID().uuidString).kromoratransfer")
        try bytes.write(to: url)
        return url
    }

    private func assertRejected(
        _ archive: URL, _ expected: PortableLibraryTransferArchive.Failure? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let destination = tempDirectory.appendingPathComponent("out-\(UUID().uuidString)")
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(at: archive, to: destination),
            file: file, line: line
        ) { error in
            if let expected {
                XCTAssertEqual(
                    error as? PortableLibraryTransferArchive.Failure, expected, file: file,
                    line: line)
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path), file: file, line: line)
        let siblings =
            (try? FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)) ?? []
        XCTAssertFalse(siblings.contains { $0.hasSuffix(".staging") }, file: file, line: line)
    }

    func testRejectsTraversalAbsoluteAndUnexpectedPaths() throws {
        let manifest = ("manifest.json", Data("{}".utf8))
        for path in [
            "../escape", "Assets/../../escape", "/etc/passwd", "Assets//x", "Assets/./x",
            "Assets\\x", "Derived/cache", "Other/file",
        ] {
            assertRejected(try craft(entries: [manifest, (path, Data([1]))]), .invalid)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: tempDirectory.deletingLastPathComponent().appendingPathComponent("escape")
                    .path))
    }

    func testRejectsDuplicateCollidingAndFileDirectoryConflictingEntries() throws {
        let manifest = ("manifest.json", Data("{}".utf8))
        assertRejected(
            try craft(entries: [manifest, ("Assets/a", Data([1])), ("Assets/a", Data([2]))]),
            .invalid)
        assertRejected(
            try craft(entries: [manifest, ("Assets/A", Data([1])), ("Assets/a", Data([2]))]),
            .invalid)
        assertRejected(
            try craft(entries: [manifest, ("Assets/a", Data([1])), ("Assets/a/b", Data([2]))]),
            .invalid)
        assertRejected(try craft(entries: [("Assets/a", Data([1]))]), .invalid)
        assertRejected(try craft(entries: []), .invalid)
    }

    func testRejectsMalformedHeadersAndTruncatedOrTamperedPayloads() throws {
        let manifest = ("manifest.json", Data("{}".utf8))
        // Oversize and zero declared header lengths are refused before any allocation or write.
        assertRejected(try craft(entries: [manifest], declaredHeaderLength: 0x7fff_ffff), .invalid)
        assertRejected(try craft(entries: [manifest], declaredHeaderLength: 0), .invalid)
        // The header digest binds the declared inventory.
        let good = try craft(entries: [manifest])
        var bytes = try Data(contentsOf: good)
        bytes[PortableLibraryTransferArchive.magic.count + 8 + 64 + 2] ^= 0xff
        let tamperedHeader = tempDirectory.appendingPathComponent("tampered-header")
        try bytes.write(to: tamperedHeader)
        assertRejected(tamperedHeader)
        // Bad magic.
        var magic = try Data(contentsOf: good)
        magic[0] ^= 0xff
        let badMagic = tempDirectory.appendingPathComponent("bad-magic")
        try magic.write(to: badMagic)
        assertRejected(badMagic, .invalid)
        // Truncated payload (missing content) and flipped payload byte (corrupt content).
        let full = try Data(contentsOf: good)
        let truncated = tempDirectory.appendingPathComponent("truncated")
        try full.dropLast().write(to: truncated)
        assertRejected(truncated, .integrity)
        var flipped = full
        flipped[flipped.count - 1] ^= 0xff
        let corrupt = tempDirectory.appendingPathComponent("corrupt")
        try flipped.write(to: corrupt)
        assertRejected(corrupt, .integrity)
        // An empty file and a missing file never publish anything.
        let empty = tempDirectory.appendingPathComponent("empty")
        try Data().write(to: empty)
        assertRejected(empty, .integrity)
        assertRejected(tempDirectory.appendingPathComponent("does-not-exist"))
    }

    func testRejectsEntryClaimingMoreBytesThanTheLimit() throws {
        let inventory = PortableLibraryTransferArchive.Inventory(
            libraryID: UUID(),
            entries: [
                Entry(
                    path: "manifest.json", size: UInt64.max,
                    sha256: String(repeating: "0", count: 64)),
                Entry(path: "Assets/a", size: 2, sha256: String(repeating: "0", count: 64)),
            ])
        let header = try JSONEncoder().encode(inventory)
        var bytes = PortableLibraryTransferArchive.magic
        bytes.append(Data(String(format: "%08x", header.count).utf8))
        bytes.append(Data(sha(header).utf8))
        bytes.append(header)
        let url = tempDirectory.appendingPathComponent("oversize")
        try bytes.write(to: url)
        assertRejected(url, .invalid)
    }

    func testStructurallyValidArchiveOfNonPackageContentFailsSemanticVerification() throws {
        // Hashes and paths are internally consistent, but the bytes are not a canonical package.
        let archive = try craft(entries: [
            ("manifest.json", Data("{}".utf8)), ("Assets/a", Data([1, 2, 3])),
        ])
        assertRejected(archive)
    }

    func testExportRefusesExistingDestinationAndCleansUpOnCancellation() throws {
        let source = try package()
        let destination = tempDirectory.appendingPathComponent("export.kromoratransfer")
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.export(
                snapshotAt: source.rootURL, to: destination, isCancelled: { true })
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
                .contains { $0.hasPrefix(".kromora-transfer-") })

        let sentinel = Data("keep".utf8)
        try sentinel.write(to: destination)
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: destination)
        ) { XCTAssertEqual($0 as? PortableLibraryTransferArchive.Failure, .destinationExists) }
        XCTAssertEqual(try Data(contentsOf: destination), sentinel)
    }

    func testExclusivePublicationPreservesDestinationCreatedAfterPreflight() throws {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("race-export.kromoratransfer")
        let sentinel = Data("created during publication".utf8)
        XCTAssertThrowsError(try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: archive,
            capacityProvider: { _ in UInt64.max },
            beforePublication: { try sentinel.write(to: archive) }
        )) { XCTAssertEqual($0 as? PortableLibraryTransferArchive.Failure, .destinationExists) }
        XCTAssertEqual(try Data(contentsOf: archive), sentinel)

        let normalArchive = tempDirectory.appendingPathComponent("race-import-source.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: normalArchive, capacityProvider: { _ in UInt64.max })
        let destination = tempDirectory.appendingPathComponent("race-import-destination")
        XCTAssertThrowsError(try PortableLibraryTransferArchive.importArchive(
            at: normalArchive, to: destination, capacityProvider: { _ in UInt64.max },
            beforePublication: { try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false) }
        )) { XCTAssertEqual($0 as? PortableLibraryTransferArchive.Failure, .destinationExists) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("manifest.json").path))
    }

    func testFailedExportRemovesOnlyParentDirectoriesItCreated() throws {
        let source = try package()
        let existing = tempDirectory.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let destination = existing.appendingPathComponent("new/nested/export.kromoratransfer")
        XCTAssertThrowsError(try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: destination,
            capacityProvider: { _ in UInt64.max },
            beforePublication: { throw PortableLibraryTransferArchive.Failure.invalid }
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing.appendingPathComponent("new").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.path))
    }

    func testExportRejectsIntermediateSymlinkSwappedAfterInventoryVerification() throws {
        let source = try package()
        let assetDirectory = source.rootURL.appendingPathComponent("Assets")
        let movedDirectory = tempDirectory.appendingPathComponent("Assets-original")
        let outside = tempDirectory.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let archive = tempDirectory.appendingPathComponent("swapped.kromoratransfer")
        XCTAssertThrowsError(try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: archive,
            capacityProvider: { _ in UInt64.max },
            afterInventoryVerification: {
                try FileManager.default.moveItem(at: assetDirectory, to: movedDirectory)
                try FileManager.default.createSymbolicLink(at: assetDirectory, withDestinationURL: outside)
            }
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedDirectory.path))
    }

    func testCapacityProviderRejectsInsufficientExportAndImportSpace() throws {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("capacity-source.kromoratransfer")
        XCTAssertThrowsError(try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: archive, capacityProvider: { _ in 0 }
        )) { XCTAssertEqual($0 as? PortableLibraryTransferArchive.Failure, .insufficientSpace) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))

        _ = try PortableLibraryTransferArchive.export(
            snapshotAt: source.rootURL, to: archive, capacityProvider: { _ in UInt64.max })
        let destination = tempDirectory.appendingPathComponent("capacity-import-destination")
        XCTAssertThrowsError(try PortableLibraryTransferArchive.importArchive(
            at: archive, to: destination, capacityProvider: { _ in 1 }
        )) { XCTAssertEqual($0 as? PortableLibraryTransferArchive.Failure, .insufficientSpace) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testExportRefusesSnapshotWithUnsafeLinkAndPublishesNothing() throws {
        let source = try package()
        let outside = tempDirectory.appendingPathComponent("outside.bin")
        try Data([9]).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: source.rootURL.appendingPathComponent("Assets/link"), withDestinationURL: outside)
        let destination = tempDirectory.appendingPathComponent("export.kromoratransfer")
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
                .contains { $0.hasSuffix(".staging") })
    }

    func testFailedPublicationLeavesNoStagingAndCancellationAfterVerificationDoesNotPublish() throws
    {
        let source = try package()
        let archive = tempDirectory.appendingPathComponent("library.kromoratransfer")
        _ = try PortableLibraryTransferArchive.export(snapshotAt: source.rootURL, to: archive)
        // Destination parent is a regular file, so staging cannot be created: nothing published.
        let blocker = tempDirectory.appendingPathComponent("blocker")
        try Data([1]).write(to: blocker)
        XCTAssertThrowsError(
            try PortableLibraryTransferArchive.importArchive(
                at: archive, to: blocker.appendingPathComponent("candidate")))
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
                .filter { $0.hasSuffix(".staging") }.isEmpty)
        // Cancellation requested only after N polls (mid-unpack) leaves no partial directory.
        for threshold in [2, 5, 20] {
            let polls = ManagedPollCounter()
            let destination = tempDirectory.appendingPathComponent("late-\(threshold)")
            XCTAssertThrowsError(
                try PortableLibraryTransferArchive.importArchive(
                    at: archive, to: destination, isCancelled: { polls.next() >= threshold }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
                .filter { $0.hasSuffix(".staging") }.isEmpty)
    }
}

private final class ManagedPollCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func next() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}
