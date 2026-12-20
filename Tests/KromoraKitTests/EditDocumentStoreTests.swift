import Foundation
import XCTest

@testable import KromoraKit

final class EditDocumentStoreTests: TempDirectoryTestCase {
    private func makePackage(
        names: [String] = ["photo.jpg"]
    ) throws -> (PortableLibraryPackage, PortablePackageLease, [PortablePhotoAssetID]) {
        let root = tempDirectory.appendingPathComponent("Library.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: root)
        let urls = try names.map { name -> URL in
            let url = tempDirectory.appendingPathComponent(name)
            try Data("source-\(name)".utf8).write(to: url)
            return url
        }
        let lease = try PortablePackageLease.acquire(at: root)
        let result = try package.importSources(urls.map { .init(url: $0) }, lease: lease)
        return (package, lease, result.imported.map(\.assetID))
    }

    private func reference(for assetID: PortablePhotoAssetID) -> EditSourceReference {
        EditSourceReference(
            assetID: PhotoAssetID(rawValue: "portable:\(assetID.raw)"),
            portableIdentity: PortablePhotoIdentity(
                assetID: assetID,
                sourceFingerprint: .data(Data("source".utf8), decoderVersion: "test")
            )
        )
    }

    func testPackageRoundTripLeavesOriginalUntouched() async throws {
        let (package, lease, assets) = try makePackage()
        defer { try? lease.release() }
        let store = EditDocumentStore(package: package, lease: lease)
        let document = EditDocument(adjustments: [.exposure(ev: 0.4)])

        try await store.save(document, for: reference(for: assets[0]))
        let loaded = await store.load(for: reference(for: assets[0]))

        XCTAssertTrue(loaded.found)
        XCTAssertEqual(loaded.document, document)
        XCTAssertEqual(try package.readEditRevision(for: assets[0]).document, document)
    }

    func testEveryLoadReturnsThePackageRevisionForEachAsset() async throws {
        let (package, lease, assets) = try makePackage(names: ["one.jpg", "two.jpg", "three.jpg"])
        defer { try? lease.release() }
        let store = EditDocumentStore(package: package, lease: lease)

        for (index, assetID) in assets.enumerated() {
            try await store.save(
                EditDocument(adjustments: [.exposure(ev: Double(index))]),
                for: reference(for: assetID)
            )
        }

        for (index, assetID) in assets.enumerated().reversed() {
            let loaded = await store.load(for: reference(for: assetID))
            XCTAssertTrue(loaded.found)
            XCTAssertEqual(loaded.document.adjustments, [.exposure(ev: Double(index))])
        }
    }

    func testLoadAfterASuccessfulLoadStillReportsDamagedRevision() async throws {
        let (package, lease, assets) = try makePackage()
        defer { try? lease.release() }
        let store = EditDocumentStore(package: package, lease: lease)
        let document = EditDocument(adjustments: [.exposure(ev: 0.8)])
        try await store.save(document, for: reference(for: assets[0]))
        let first = await store.load(for: reference(for: assets[0]))
        XCTAssertEqual(first.document, document)

        let record = try package.readAssetRecord(for: assets[0])
        let pointer = try XCTUnwrap(record.editHistory.edits.first)
        try Data("corrupt revision".utf8).write(
            to: package.rootURL.appendingPathComponent(pointer.relativePath)
        )
        let second = await store.load(for: reference(for: assets[0]))

        XCTAssertTrue(second.document.isIdentity)
        guard case .corrupt = second.status else {
            return XCTFail("a load must validate the revision again, not return the earlier value")
        }
    }

    func testCorruptRevisionReportsCorruptWithoutInventingEdits() async throws {
        let (package, lease, assets) = try makePackage()
        defer { try? lease.release() }
        let store = EditDocumentStore(package: package, lease: lease)
        try await store.save(
            EditDocument(adjustments: [.exposure(ev: 0.8)]), for: reference(for: assets[0])
        )

        let record = try package.readAssetRecord(for: assets[0])
        let pointer = try XCTUnwrap(record.editHistory.edits.first)
        try Data("corrupt revision".utf8).write(
            to: package.rootURL.appendingPathComponent(pointer.relativePath)
        )
        let freshStore = EditDocumentStore(package: package, lease: lease)
        let result = await freshStore.load(for: reference(for: assets[0]))

        XCTAssertTrue(result.document.isIdentity)
        guard case .corrupt = result.status else {
            return XCTFail("expected a corrupt package revision status")
        }
        XCTAssertFalse(result.isUsableForPrefetch)
    }

    func testPackageFailureAfterASuccessfulLoadIsReportedNotMasked() async throws {
        let (package, lease, assets) = try makePackage()
        defer { try? lease.release() }
        let store = EditDocumentStore(package: package, lease: lease)
        let document = EditDocument(adjustments: [.exposure(ev: 0.3)])
        try await store.save(document, for: reference(for: assets[0]))
        let loaded = await store.load(for: reference(for: assets[0]))
        XCTAssertEqual(loaded.document, document)

        let recordURL = try package.assetRecordURL(for: assets[0])
        try FileManager.default.removeItem(at: recordURL)
        let result = await store.load(for: reference(for: assets[0]))

        guard case .packageFailure = result.status else {
            return XCTFail("a missing asset record must be reported as a package failure")
        }
        XCTAssertTrue(result.document.isIdentity)
    }

    func testRelaunchReadsTheDurablePackageRevision() async throws {
        let (package, lease, assets) = try makePackage()
        let document = EditDocument(adjustments: [.exposure(ev: 0.75)])
        let first = EditDocumentStore(package: package, lease: lease)
        try await first.save(document, for: reference(for: assets[0]))
        try lease.release()

        let reopenedLease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? reopenedLease.release() }
        let reopened = EditDocumentStore(package: package, lease: reopenedLease)
        let result = await reopened.load(for: reference(for: assets[0]))

        XCTAssertTrue(result.found)
        XCTAssertEqual(result.document, document)
    }

    func testRAWExposureSettingsRoundTripThroughPackageAndRouteOnce() async throws {
        let (package, lease, assets) = try makePackage()
        let reference = reference(for: assets[0])
        let document = EditDocument(
            rawDevelop: RAWDevelopSettings(exposure: 0.4),
            light: LightAdjustments(exposure: 1))
        let first = EditDocumentStore(package: package, lease: lease)
        try await first.save(document, for: reference)
        try lease.release()

        let reopenedLease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? reopenedLease.release() }
        let reopened = EditDocumentStore(package: package, lease: reopenedLease)
        let result = await reopened.load(for: reference)

        XCTAssertTrue(result.found)
        XCTAssertEqual(result.document, document)
        XCTAssertEqual(result.document.light.exposure, 1)
        XCTAssertEqual(result.document.rawDevelop.exposure, 0.4)

        let routed = result.document.routedForRendering(source: .raw)
        XCTAssertEqual(routed.light.exposure, 0)
        XCTAssertEqual(routed.rawDevelop.exposure ?? .nan, 1.15, accuracy: 1e-12)
        XCTAssertEqual(result.document, document, "render routing must not mutate the stored revision")

        // KRMA-1180: the calibration family is decoder state, never stored. A local-tone-map decoder
        // routes the same stored revision as 0.4 + 1.0 decoder stops.
        let linear = result.document.routedForRendering(
            source: .raw, decoder: RAWCapabilities(isLocalToneMapSupported: true))
        XCTAssertEqual(linear.rawDevelop.exposure ?? .nan, 1.4, accuracy: 1e-12)

        // The stored schema is unchanged: the persisted document encodes byte-for-byte as it did
        // before the save, and carries no key a default document lacks.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(result.document), try encoder.encode(document))
        func keys(_ document: EditDocument) throws -> Set<String> {
            let object = try JSONSerialization.jsonObject(with: try encoder.encode(document))
            return Set((object as? [String: Any] ?? [:]).keys)
        }
        XCTAssertEqual(try keys(result.document), try keys(EditDocument()))
    }
}
