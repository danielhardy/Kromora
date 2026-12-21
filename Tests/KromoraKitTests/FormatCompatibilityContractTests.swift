import Foundation
import XCTest

@testable import KromoraKit

/// P0-10 (KRMA-1301) characterization of the compatibility behavior the shipped reader has today.
/// Every assertion records an *observed* property that `docs/research/mobile-format-compatibility.md`
/// cites. The "gap" tests pin behavior the contract says must change before a format or schema bump;
/// when P2-03 lands an admission gate they are expected to flip, and that flip is the review signal.
final class FormatCompatibilityContractTests: TempDirectoryTestCase {
    private let assetID = PortablePhotoAssetID(uuid: UUID(uuidString: "ab000000-0000-4000-8000-0000000000c1")!)

    private func makePackage(named name: String) throws -> (PortableLibraryPackage, URL) {
        let url = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: url)
        let record = PortablePackageAssetRecord(
            identity: PortablePhotoIdentity(
                assetID: assetID, sourceFingerprint: .data(Data("src".utf8), decoderVersion: "t")
            ),
            source: .embedded(relativePath: "Assets/ab/\(assetID.raw)/Original/source.jpg")
        )
        try package.writeAssetRecord(record)
        return (package, url)
    }

    private func mutateJSON(at url: URL, _ change: (inout [String: Any]) -> Void) throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&object)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    // MARK: Manifest admission

    /// GAP: the shipped reader admits any positive format, any minimum-reader string, unknown
    /// required feature flags and any recovery version. Old Macs cannot be gated by manifest fields.
    func testCurrentReaderAdmitsNewerFormatMinimumReaderRequiredFeatureAndRecoveryVersion() throws {
        let (_, url) = try makePackage(named: "Newer")
        try mutateJSON(at: url.appendingPathComponent("manifest.json")) {
            $0["formatVersion"] = 99
            $0["minimumReaderVersion"] = "99.0"
            $0["recoveryFormatVersion"] = 99
            $0["featureFlags"] = ["krmaRequiredFutureStage": true]
        }
        let reopened = try PortableLibraryPackage.open(at: url)
        XCTAssertEqual(reopened.manifest.formatVersion, 99)
        XCTAssertEqual(reopened.manifest.minimumReaderVersion, "99.0")
        XCTAssertEqual(reopened.manifest.recoveryFormatVersion, 99)
        XCTAssertEqual(reopened.manifest.featureFlags["krmaRequiredFutureStage"], true)
    }

    func testCurrentReaderRejectsOnlyNonPositiveFormatEmptyVersionsAndShardGeometry() throws {
        for (key, value) in [("formatVersion", 0 as Any), ("minimumReaderVersion", "" as Any),
                             ("membershipShardCount", 512 as Any)] {
            let (_, url) = try makePackage(named: "Bad-\(key)")
            try mutateJSON(at: url.appendingPathComponent("manifest.json")) { $0[key] = value }
            XCTAssertThrowsError(try PortableLibraryPackage.open(at: url), key)
        }
    }

    func testMissingManifestMembersFailClosed() throws {
        for key in ["formatVersion", "minimumReaderVersion", "featureFlags", "recoveryFormatVersion"] {
            let (_, url) = try makePackage(named: "Missing-\(key)")
            try mutateJSON(at: url.appendingPathComponent("manifest.json")) { $0.removeValue(forKey: key) }
            XCTAssertThrowsError(try PortableLibraryPackage.open(at: url), key)
        }
    }

    // MARK: Unknown-field round trips

    func testUnknownManifestShardAndRecordMembersRoundTripButNestedMembersDoNot() throws {
        let (package, url) = try makePackage(named: "Nested")
        let entry = PortablePackageMembershipEntry(
            assetID: assetID, recordPath: "Assets/ab/\(assetID.raw)/asset.json",
            summary: .init(dimensions: PhotoPixelDimensions(width: 4, height: 2), displayName: "n")
        )
        var shard = try package.readMembershipShard("ab")
        shard.entries = [entry]
        try package.writeMembershipShard(shard)

        let shardURL = url.appendingPathComponent("Catalog/Membership/ab.json")
        try mutateJSON(at: shardURL) { object in
            object["futureShard"] = "top"
            var entries = object["entries"] as! [[String: Any]]
            entries[0]["futureEntry"] = "entry-level"
            var summary = entries[0]["summary"] as! [String: Any]
            summary["futureSummary"] = "summary-level"
            entries[0]["summary"] = summary
            object["entries"] = entries
        }
        let read = try package.readMembershipShard("ab")
        try package.writeMembershipShard(read)
        let text = try String(contentsOf: shardURL, encoding: .utf8)
        XCTAssertTrue(text.contains("futureShard"), "top-level shard members round-trip")
        // GAP: nested members are dropped by the typed rewrite. A required nested field would be lost.
        XCTAssertFalse(text.contains("futureEntry"))
        XCTAssertFalse(text.contains("futureSummary"))
    }

    func testUnknownMemberInAssetEditPointerIsDroppedOnRecordRewrite() throws {
        let (package, url) = try makePackage(named: "Pointer")
        let recordURL = url.appendingPathComponent("Assets/ab/\(assetID.raw)/asset.json")
        try mutateJSON(at: recordURL) { object in
            var history = object["editHistory"] as! [String: Any]
            history["futureHistory"] = 1
            object["editHistory"] = history
        }
        try package.writeAssetRecord(try package.readAssetRecord(for: assetID))
        // GAP: only top-level record members survive.
        XCTAssertFalse(try String(contentsOf: recordURL, encoding: .utf8).contains("futureHistory"))
    }

    func testUnknownMembersInEditRevisionJSONAreNotPreservedByTypedRewrite() throws {
        let (package, url) = try makePackage(named: "Revision")
        let lease = try PortablePackageLease.acquire(at: url, deviceName: "t", processID: 1)
        defer { try? lease.release() }
        _ = try package.appendEditRevision(for: assetID, document: EditDocument(light: .init(exposure: 0.5)), lease: lease)
        let revisionURL = url.appendingPathComponent("Assets/ab/\(assetID.raw)/Edits/1.json")
        try mutateJSON(at: revisionURL) { $0["futureRevisionMember"] = true }

        let decoded = try package.readEditRevision(for: assetID, revision: 1)
        let reencoded = try PackageJSONCoder.encode(decoded)
        // GAP: revision documents have no raw-member retention, so any writer that re-serializes
        // a newer revision destroys it. Revisions are immutable today only because nothing rewrites them.
        XCTAssertFalse(String(decoding: reencoded, as: UTF8.self).contains("futureRevisionMember"))
        // The immutable on-disk bytes are still intact until some writer re-encodes them.
        XCTAssertTrue(try String(contentsOf: revisionURL, encoding: .utf8).contains("futureRevisionMember"))
    }

    // MARK: Edit schema and unsupported stages

    func testNewerEditDocumentSchemaIsRejectedNotNarrowed() throws {
        let document = EditDocument(light: .init(exposure: 1))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: PackageJSONCoder.encode(document)) as? [String: Any])
        object["version"] = EditDocument.currentVersion + 1
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try PackageJSONCoder.decode(EditDocument.self, from: data))
    }

    func testOlderEditDocumentSchemaMigratesMissingFieldsToNeutralAndStampsCurrent() throws {
        let data = Data(#"{"version":1}"#.utf8)
        let document = try PackageJSONCoder.decode(EditDocument.self, from: data)
        XCTAssertEqual(document.version, EditDocument.currentVersion)
        XCTAssertEqual(document.light, .neutral)
        XCTAssertTrue(document.adjustments.isEmpty)
    }

    /// Unknown keys inside a current-version document (additive stage without a version bump) are
    /// silently ignored on decode, so this is the case the contract forbids: any new
    /// render-affecting key MUST bump `EditDocument.currentVersion`.
    func testUnknownKeyInCurrentVersionDocumentIsSilentlyIgnored() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: PackageJSONCoder.encode(EditDocument(light: .init(exposure: 1)))) as? [String: Any])
        object["futureStage"] = ["strength": 1]
        let decoded = try PackageJSONCoder.decode(EditDocument.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, EditDocument(light: .init(exposure: 1)))
        XCTAssertFalse(String(decoding: try PackageJSONCoder.encode(decoded), as: UTF8.self).contains("futureStage"))
    }

    func testUnknownAdjustmentNodeCaseFailsDecodeInsteadOfDroppingTheStage() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: PackageJSONCoder.encode(EditDocument())) as? [String: Any])
        object["adjustments"] = [["krmaFutureNode": ["strength": 1]]]
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try PackageJSONCoder.decode(EditDocument.self, from: data))
    }

    func testNewerEditRevisionEnvelopeSchemaIsNotChecked() throws {
        let (package, url) = try makePackage(named: "Envelope")
        let lease = try PortablePackageLease.acquire(at: url, deviceName: "t", processID: 1)
        defer { try? lease.release() }
        _ = try package.appendEditRevision(for: assetID, document: EditDocument(), lease: lease)
        try mutateJSON(at: url.appendingPathComponent("Assets/ab/\(assetID.raw)/Edits/1.json")) {
            $0["schemaVersion"] = 99
        }
        // GAP: the revision envelope's own schemaVersion is written but never enforced.
        XCTAssertEqual(try package.readEditRevision(for: assetID, revision: 1).schemaVersion, 99)
    }
}
