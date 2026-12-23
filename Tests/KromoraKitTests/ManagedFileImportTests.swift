import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

/// KRMA-1322 (P2-07): file-backed managed import admission. Validating entry points refuse
/// malformed, mismatched, detached or unreadable sources before any package copy, with no
/// partial publication for the refused item; duplicates and original preservation keep the
/// package importer's established contract.
final class ManagedFileImportTests: TempDirectoryTestCase {
    private var packageURL: URL!
    private var package: PortableLibraryPackage!
    private var lease: PortablePackageLease!

    func testPickedURLPolicyKeepsReadableUnscopedFileAndDropsDetachedURL() throws {
        let readable = try validJPEG(named: "unscoped.jpg")
        let detached = tempDirectory.appendingPathComponent("detached.jpg")
        let result = PickedFileURLPolicy.accessibleURLs(
            [readable, detached],
            startAccessing: { _ in false },
            isReadable: { FileManager.default.isReadableFile(atPath: $0.path) }
        )

        XCTAssertEqual(result, [readable])
        XCTAssertNil(ManagedFileAdmission.failureReason(forFileAt: readable))
        XCTAssertNotNil(ManagedFileAdmission.failureReason(forFileAt: detached))
    }

    func testPickedURLPolicyReportsAllInaccessiblePicksAsFailure() {
        let detached = tempDirectory.appendingPathComponent("detached.jpg")
        let result = PickedFileURLPolicy.selection(
            [detached], startAccessing: { _ in false }, isReadable: { _ in false })

        guard case .failed(let reason) = result else {
            return XCTFail("A returned but inaccessible pick must be a failure, not cancellation")
        }
        XCTAssertTrue(reason.contains("no longer available"))
        XCTAssertEqual(
            PickedFileURLPolicy.selection(
                [], startAccessing: { _ in false }, isReadable: { _ in false }),
            .cancelled)
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        packageURL = tempDirectory.appendingPathComponent("Managed.kromoralibrary")
        package = try PortableLibraryPackage.create(at: packageURL)
        lease = try PortablePackageLease.acquire(at: packageURL)
    }

    override func tearDownWithError() throws {
        try? lease?.release()
        lease = nil
        package = nil
        try super.tearDownWithError()
    }

    private func importValidated(
        _ sources: [PortablePackageImportSource],
        options: PortablePackageImportOptions = .init(validateFileSources: true),
        isCancelled: @Sendable () -> Bool = { false },
        faultInjector: PortablePackageFaultInjector? = nil
    ) throws -> PortablePackageImportResult {
        try package.importSources(
            sources, lease: lease, options: options,
            isCancelled: isCancelled, faultInjector: faultInjector)
    }

    private func memberCount() throws -> Int {
        var count = 0
        for shardName in PortableLibraryPackage.allShards {
            count += try package.readMembershipShard(shardName).entries
                .filter { !$0.isTombstone }.count
        }
        return count
    }

    private func validJPEG(named name: String, width: Int = 48) throws -> URL {
        try Fixtures.writeGradientJPEG(
            width: width, height: 32, orientation: 1, named: name, in: tempDirectory)
    }

    func testValidJPEGAndPNGAreAdmittedAndOriginalBytesPreserved() throws {
        let jpeg = try validJPEG(named: "photo.jpg")
        let png = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "still.png", in: tempDirectory)
        let jpegBefore = try Data(contentsOf: jpeg)
        let pngBefore = try Data(contentsOf: png)

        let result = try importValidated([.init(url: jpeg), .init(url: png)])

        XCTAssertEqual(result.imported.count, 2)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: jpeg), jpegBefore)
        XCTAssertEqual(try Data(contentsOf: png), pngBefore)
        for imported in result.imported {
            let record = try package.readAssetRecord(for: imported.assetID)
            XCTAssertEqual(record.identity.sourceFingerprint.contentHash, imported.contentHash)
            XCTAssertEqual(
                imported.contentHash,
                SHA256.hash(data: try Data(contentsOf: imported.source.url))
                    .map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(
                try Data(contentsOf: package.embeddedSourceURL(for: record)),
                try Data(contentsOf: imported.source.url))
        }
        XCTAssertEqual(try memberCount(), 2)
    }

    func testGarbageAndTruncatedSourcesFailWithoutPublication() throws {
        let garbage = tempDirectory.appendingPathComponent("garbage.jpg")
        try Data(repeating: 0xA5, count: 4096).write(to: garbage)
        let valid = try validJPEG(named: "whole.jpg")
        let truncated = tempDirectory.appendingPathComponent("truncated.jpg")
        let validData = try Data(contentsOf: valid)
        try validData.prefix(validData.count / 3).write(to: truncated)

        let result = try importValidated([
            .init(url: garbage), .init(url: truncated), .init(url: valid),
        ])

        XCTAssertEqual(result.imported.map(\.source.url), [valid])
        XCTAssertEqual(Set(result.failures.map(\.source.url)), [garbage, truncated])
        XCTAssertEqual(try memberCount(), 1)
        XCTAssertEqual(try Data(contentsOf: garbage), Data(repeating: 0xA5, count: 4096))
    }

    func testTypeMismatchedSourcesFailWithoutPublication() throws {
        let valid = try validJPEG(named: "real.jpg")
        let jpegBytes = try Data(contentsOf: valid)
        let asRAW = tempDirectory.appendingPathComponent("IMG_0001.dng")
        try jpegBytes.write(to: asRAW)
        // PNG bytes under a JPEG name are the mirror-image mismatch.
        let mismatchedPNG = tempDirectory.appendingPathComponent("wrong.jpg")
        let png = try Fixtures.writeGradientPNG(
            width: 24, height: 16, named: "real.png", in: tempDirectory)
        try Data(contentsOf: png).write(to: mismatchedPNG)

        let result = try importValidated([.init(url: asRAW), .init(url: mismatchedPNG)])

        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertTrue(result.failures[0].reason.contains("IMG_0001.dng"))
        XCTAssertTrue(result.failures[0].reason.contains("not RAW"))
        XCTAssertEqual(try memberCount(), 0)
    }

    func testOrdinaryTIFFUnderRAWNameIsRefusedButTIFFItselfIsAdmitted() throws {
        let tiff = tempDirectory.appendingPathComponent("plain.tiff")
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(
                tiff as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination, try Fixtures.makeGradientCGImage(width: 24, height: 16), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let asRAW = tempDirectory.appendingPathComponent("plain.dng")
        try FileManager.default.copyItem(at: tiff, to: asRAW)

        XCTAssertNotNil(ManagedFileAdmission.failureReason(forFileAt: asRAW))
        XCTAssertNil(ManagedFileAdmission.failureReason(forFileAt: tiff))

        let result = try importValidated([.init(url: asRAW), .init(url: tiff)])
        XCTAssertEqual(result.imported.map(\.source.url), [tiff])
        XCTAssertEqual(result.failures.map(\.source.url), [asRAW])
        XCTAssertEqual(try memberCount(), 1)
    }

    func testDetachedMissingUnreadableAndSymlinkedSourcesFailPerItem() throws {
        let valid = try validJPEG(named: "kept.jpg")
        let missing = tempDirectory.appendingPathComponent("detached.jpg")
        let unreadable = try validJPEG(named: "revoked.jpg", width: 56)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        }
        let link = tempDirectory.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)

        let result = try importValidated([
            .init(url: missing), .init(url: unreadable),
            .init(url: link), .init(url: valid),
        ])

        XCTAssertEqual(result.imported.map(\.source.url), [valid])
        XCTAssertEqual(
            Set(result.failures.map(\.source.url)), [missing, unreadable, link])
        XCTAssertEqual(try memberCount(), 1)
    }

    func testAdmissionRejectsUnsupportedEmptyAndMissingFiles() throws {
        let valid = try validJPEG(named: "real.jpg")
        let text = tempDirectory.appendingPathComponent("notes.txt")
        try Data(contentsOf: valid).write(to: text)
        let empty = tempDirectory.appendingPathComponent("empty.jpg")
        try Data().write(to: empty)

        XCTAssertTrue(
            ManagedFileAdmission.failureReason(forFileAt: text)?.contains("not a supported") == true
        )
        XCTAssertTrue(
            ManagedFileAdmission.failureReason(forFileAt: empty)?.contains("empty") == true)
        XCTAssertTrue(
            ManagedFileAdmission.failureReason(
                forFileAt: tempDirectory.appendingPathComponent("gone.jpg"))?
                .contains("unavailable") == true)
        XCTAssertNil(ManagedFileAdmission.failureReason(forFileAt: valid))
    }

    func testDuplicateContentIsReportedOnceThroughValidatedImport() throws {
        let first = try validJPEG(named: "first.jpg")
        let second = tempDirectory.appendingPathComponent("copy.jpg")
        try FileManager.default.copyItem(at: first, to: second)

        let result = try importValidated([.init(url: first), .init(url: second)])

        XCTAssertEqual(result.imported.map(\.source.url), [first])
        XCTAssertEqual(result.duplicates.map(\.source.url), [second])
        XCTAssertEqual(result.duplicates.first?.existingAssetID, result.imported.first?.assetID)
        XCTAssertEqual(try memberCount(), 1)
    }

    func testInsufficientSpaceRefusesBatchBeforeAnyPublication() throws {
        let valid = try validJPEG(named: "roomy.jpg")
        let manifestURL = packageURL.appendingPathComponent("manifest.json")
        let manifestBefore = try Data(contentsOf: manifestURL)

        let required = UInt64(try Data(contentsOf: valid).count)
        XCTAssertThrowsError(
            try importValidated(
                [.init(url: valid)],
                options: .init(
                    validateFileSources: true, availableCapacityProvider: { _ in 1 }))
        ) { error in
            XCTAssertEqual(
                error as? PortablePackageImportError,
                .insufficientSpace(requiredBytes: required, availableBytes: 1))
        }
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestBefore)
        XCTAssertEqual(try memberCount(), 0)
        XCTAssertTrue(
            try PortablePackageTransaction.recover(
                at: packageURL
            ).recoveredTransactionIDs.isEmpty)
    }

    func testDiskFullDuringStagingPublishesNothingForTheItem() throws {
        let valid = try validJPEG(named: "full.jpg")

        let result = try importValidated(
            [.init(url: valid)],
            faultInjector: PortablePackageFaultInjector(failingAt: [.diskFull, .stage]))

        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try memberCount(), 0)
        XCTAssertTrue(
            try PortablePackageTransaction.recover(
                at: packageURL
            ).recoveredTransactionIDs.isEmpty)
    }

    func testCancellationThroughValidatedImportPublishesNothing() throws {
        let valid = try validJPEG(named: "cancelled.jpg")
        let cancellation = PortablePackageImportCancellation()
        cancellation.cancel()

        let result = try importValidated(
            [.init(url: valid)],
            isCancelled: { cancellation.isCancelled })

        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try memberCount(), 0)
    }
}
