import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1319 (P2-03): format admission, unknown-member preservation through real rewrites and
/// commits, atomic manifest migration with a verified pre-migration copy, and the transaction
/// rename gap. Implements the acceptance half of the P0-10 contract
/// (`docs/research/mobile-format-compatibility.md` rules 1-8, matrix rows 4-6 and 12);
/// transfer/archive rows belong to P2-12/P2-14.
final class PortablePackageFormatMigrationTests: TempDirectoryTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let assetID = PortablePhotoAssetID(
        uuid: UUID(uuidString: "ab000000-0000-4000-8000-0000000000c1")!)

    // MARK: - Fixtures

    private func makePackage(named name: String) throws -> (PortableLibraryPackage, URL) {
        let url = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: url)
        let record = PortablePackageAssetRecord(
            identity: PortablePhotoIdentity(
                assetID: assetID,
                sourceFingerprint: PortablePhotoSourceFingerprint(
                    contentHash: "src-hash", sourceRevision: 3, decoderVersion: "t",
                    geometry: PhotoPixelDimensions(width: 4, height: 2))),
            source: .embedded(relativePath: "Assets/ab/\(assetID.raw)/Original/source.jpg"),
            sourceChangeSignature: .data(Data("src".utf8)))
        try package.writeAssetRecord(record)
        return (package, url)
    }

    private func mutateJSON(at url: URL, _ change: (inout [String: Any]) -> Void) throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&object)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    /// Relative path to bytes for every regular file under `root`, for no-mutation assertions.
    private func treeSnapshot(at root: URL) throws -> [String: Data] {
        var snapshot: [String: Data] = [:]
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            // Component-wise relativization: enumerator URLs may spell the root through a
            // symlink (/var vs /private/var), so string prefixes are not reliable.
            let components = url.pathComponents
            guard let rootIndex = components.lastIndex(of: root.lastPathComponent) else {
                XCTFail("enumerated URL \(url.path) is not under \(root.path)")
                continue
            }
            let relative = components[(rootIndex + 1)...].joined(separator: "/")
            snapshot[relative] = try Data(contentsOf: url)
        }
        return snapshot
    }

    private func manifestURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent("manifest.json")
    }

    private func lockURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent("manifest.lock")
    }

    /// Stages State/a.txt plus a replacement manifest, fails the commit at the first publish
    /// boundary (State/a.txt, rank 1, publishes before manifest.json, rank 3), and returns the
    /// interrupted transaction's journal. The manifest has not published yet.
    private func interruptTransactionBeforeManifestPublish(
        package: PortableLibraryPackage, packageURL: URL, replacementManifest: Data
    ) throws -> PortablePackageTransactionJournal {
        let stateURL = packageURL.appendingPathComponent("State/a.txt")
        try FileManager.default.createDirectory(
            at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: stateURL)
        let lease = try PortablePackageLease.acquire(at: packageURL, ownerID: UUID(), now: now)
        let injector = PortablePackageFaultInjector(hook: { boundary in
            if boundary == .publish {
                throw PortablePackageTransactionError.injectedFailure(.publish)
            }
        })
        var transaction = try PortablePackageTransaction.begin(
            package: package, lease: lease, now: now, faultInjector: injector)
        try transaction.stage(data: Data("new".utf8), at: "State/a.txt")
        try transaction.stage(data: replacementManifest, at: "manifest.json")
        XCTAssertThrowsError(try transaction.commit(now: now)) { error in
            XCTAssertEqual(
                error as? PortablePackageTransactionError, .injectedFailure(.publish))
        }
        try lease.release()
        let transactionsURL = packageURL.appendingPathComponent("Recovery/Transactions")
        let journals = try FileManager.default.contentsOfDirectory(
            at: transactionsURL, includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        XCTAssertEqual(journals.count, 1)
        return try PackageJSONCoder.decode(
            PortablePackageTransactionJournal.self,
            from: Data(contentsOf: try XCTUnwrap(journals.first)))
    }

    /// Moves the canonical manifest to its journal backup, reproducing a crash between the
    /// two publication renames. Returns the backup URL.
    private func simulateRenameGap(
        packageURL: URL, journal: PortablePackageTransactionJournal
    ) throws -> URL {
        let file = try XCTUnwrap(
            journal.files.first(where: { $0.relativePath == "manifest.json" }),
            "the staged transaction must include manifest.json")
        let backupPath = try XCTUnwrap(file.backupPath, "the manifest must have a journal backup")
        let backupURL = packageURL.appendingPathComponent(backupPath)
        try FileManager.default.createDirectory(
            at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: manifestURL(in: packageURL), to: backupURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(in: packageURL).path))
        return backupURL
    }

    // MARK: - Admission

    func testVersionComparisonIsNumericComponentWise() {
        typealias Manifest = PortablePackageManifest
        XCTAssertEqual(Manifest.versionComparison("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(Manifest.versionComparison("1.9", "1.10"), .orderedAscending)
        XCTAssertEqual(Manifest.versionComparison("1.0", "1.0.0"), .orderedSame)
        XCTAssertEqual(Manifest.versionComparison("2", "1.999"), .orderedDescending)
        XCTAssertEqual(Manifest.versionComparison("0.9", "1.0"), .orderedAscending)
        XCTAssertNil(Manifest.versionComparison("1.x", "1.0"))
        XCTAssertNil(Manifest.versionComparison("", "1.0"))
        XCTAssertNil(Manifest.versionComparison("1..2", "1.0"))
        XCTAssertNil(Manifest.versionComparison("-1.0", "1.0"))
    }

    func testAdmissionRejectsNewerFormatWithoutMutationOrLease() throws {
        let (_, url) = try makePackage(named: "FutureFormat")
        try mutateJSON(at: manifestURL(in: url)) { $0["formatVersion"] = 2 }
        let before = try treeSnapshot(at: url)

        XCTAssertThrowsError(try PortableLibraryPackage.open(at: url)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedFormatVersion(found: 2, supported: 1)))
        }
        XCTAssertThrowsError(try PortableLibrarySession.acquire(at: url, now: now)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedFormatVersion(found: 2, supported: 1)))
        }
        XCTAssertEqual(try treeSnapshot(at: url), before, "rejection must not mutate the package")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: lockURL(in: url).path),
            "admission precedes the lease, so no witness may be written")
    }

    func testAdmissionRejectsNewerMinimumReaderAndMalformedVersion() throws {
        let (_, url) = try makePackage(named: "FutureReader")
        try mutateJSON(at: manifestURL(in: url)) { $0["minimumReaderVersion"] = "1.10" }
        let before = try treeSnapshot(at: url)
        XCTAssertThrowsError(try PortableLibraryPackage.open(at: url)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.minimumReaderVersion(required: "1.10", supported: "1.0")))
        }
        XCTAssertEqual(try treeSnapshot(at: url), before)

        let (_, older) = try makePackage(named: "OlderReader")
        try mutateJSON(at: manifestURL(in: older)) { $0["minimumReaderVersion"] = "0.9" }
        XCTAssertNoThrow(try PortableLibraryPackage.open(at: older))

        let (_, malformed) = try makePackage(named: "MalformedReader")
        try mutateJSON(at: manifestURL(in: malformed)) { $0["minimumReaderVersion"] = "soon" }
        XCTAssertThrowsError(try PortableLibraryPackage.open(at: malformed)) { error in
            guard case .invalidManifest = error as? PortablePackageError else {
                return XCTFail("expected invalidManifest, got \(error)")
            }
        }
    }

    func testAdmissionIgnoresFalseFeatureFlagsButRefusesTrueOnes() throws {
        let (_, unused) = try makePackage(named: "UnusedFeature")
        try mutateJSON(at: manifestURL(in: unused)) {
            $0["featureFlags"] = ["krmaFutureStage": false]
        }
        XCTAssertNoThrow(try PortableLibraryPackage.open(at: unused))

        let (_, required) = try makePackage(named: "RequiredFeature")
        try mutateJSON(at: manifestURL(in: required)) {
            $0["featureFlags"] = ["krmaFutureStage": true]
        }
        let before = try treeSnapshot(at: required)
        XCTAssertThrowsError(try PortableLibraryPackage.open(at: required)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedRequiredFeature("krmaFutureStage")))
        }
        XCTAssertEqual(try treeSnapshot(at: required), before)
    }

    func testAdmissionRejectsNewerRecoveryFormatBeforeReplay() throws {
        let (package, url) = try makePackage(named: "FutureRecovery")
        var replacement = package.manifest
        replacement.writerVersion = "9.9"
        _ = try interruptTransactionBeforeManifestPublish(
            package: package, packageURL: url,
            replacementManifest: try package.encodedManifest(replacement))
        try mutateJSON(at: manifestURL(in: url)) { $0["recoveryFormatVersion"] = 2 }
        let before = try treeSnapshot(at: url)

        XCTAssertThrowsError(try PortablePackageTransaction.recover(at: url)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedRecoveryFormatVersion(found: 2, supported: 1)))
        }
        XCTAssertThrowsError(try PortableLibrarySession.acquire(at: url, now: now)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedRecoveryFormatVersion(found: 2, supported: 1)))
        }
        XCTAssertEqual(
            try treeSnapshot(at: url), before, "the journal and every other byte must be untouched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(in: url).path))
    }

    // MARK: - Unknown-member preservation

    func testNestedUnknownMembersSurviveShardAndRecordRewrite() throws {
        let (package, url) = try makePackage(named: "NestedUnknowns")
        let libraryID = package.manifest.libraryID

        // Membership entry, summary, capture settings, dimensions, fingerprint, geometry.
        let entry = PortablePackageMembershipEntry(
            assetID: assetID, recordPath: "Assets/ab/\(assetID.raw)/asset.json",
            summary: .init(
                captureSettings: .init(focalLength: 1.5, iso: 100, aperture: 2.8),
                dimensions: PhotoPixelDimensions(width: 4, height: 2),
                sourceFingerprint: PortablePhotoSourceFingerprint(
                    contentHash: "h", sourceRevision: 1, decoderVersion: "t",
                    geometry: PhotoPixelDimensions(width: 4, height: 2)),
                displayName: "n"))
        var shard = try package.readMembershipShard("ab")
        shard.entries = [entry]
        try package.writeMembershipShard(shard)
        let shardURL = url.appendingPathComponent("Catalog/Membership/ab.json")
        try mutateJSON(at: shardURL) { object in
            var entries = object["entries"] as! [[String: Any]]
            entries[0]["futureEntry"] = "entry"
            var summary = entries[0]["summary"] as! [String: Any]
            summary["futureSummary"] = "summary"
            var capture = summary["captureSettings"] as! [String: Any]
            capture["futureCapture"] = "capture"
            summary["captureSettings"] = capture
            var dimensions = summary["dimensions"] as! [String: Any]
            dimensions["futureDimensions"] = "dimensions"
            summary["dimensions"] = dimensions
            var fingerprint = summary["sourceFingerprint"] as! [String: Any]
            fingerprint["futureFingerprint"] = "fingerprint"
            var geometry = fingerprint["geometry"] as! [String: Any]
            geometry["futureGeometry"] = "geometry"
            fingerprint["geometry"] = geometry
            summary["sourceFingerprint"] = fingerprint
            entries[0]["summary"] = summary
            object["entries"] = entries
        }
        try package.writeMembershipShard(try package.readMembershipShard("ab"))
        let shardText = try String(contentsOf: shardURL, encoding: .utf8)
        for marker in [
            "futureEntry", "futureSummary", "futureCapture",
            "futureDimensions", "futureFingerprint", "futureGeometry",
        ] {
            XCTAssertTrue(shardText.contains(marker), "\(marker) must survive the shard rewrite")
        }

        // Asset record: identity, fingerprint, geometry, signature, source, history, pointer.
        let recordURL = url.appendingPathComponent("Assets/ab/\(assetID.raw)/asset.json")
        try mutateJSON(at: recordURL) { object in
            var identity = object["identity"] as! [String: Any]
            identity["futureIdentity"] = "identity"
            var fingerprint = identity["sourceFingerprint"] as! [String: Any]
            fingerprint["futureFingerprint"] = "fingerprint"
            var geometry = fingerprint["geometry"] as! [String: Any]
            geometry["futureGeometry"] = "geometry"
            fingerprint["geometry"] = geometry
            identity["sourceFingerprint"] = fingerprint
            object["identity"] = identity
            var signature = object["sourceChangeSignature"] as! [String: Any]
            signature["futureSignature"] = "signature"
            object["sourceChangeSignature"] = signature
            var source = object["source"] as! [String: Any]
            source["futureSource"] = "source"
            object["source"] = source
            var history = object["editHistory"] as! [String: Any]
            history["futureHistory"] = "history"
            history["currentRevision"] = 1
            history["edits"] = [
                [
                    "revision": 1, "relativePath": "Assets/ab/\(assetID.raw)/Edits/1.json",
                    "futurePointer": "pointer",
                ]
            ]
            object["editHistory"] = history
        }
        try package.writeAssetRecord(try package.readAssetRecord(for: assetID))
        let recordText = try String(contentsOf: recordURL, encoding: .utf8)
        for marker in [
            "futureIdentity", "futureFingerprint", "futureGeometry",
            "futureSignature", "futureSource", "futureHistory", "futurePointer",
        ] {
            XCTAssertTrue(recordText.contains(marker), "\(marker) must survive the record rewrite")
        }

        let reopened = try PortableLibraryPackage.open(at: url)
        XCTAssertEqual(reopened.manifest.libraryID, libraryID)
        XCTAssertEqual(try reopened.readAssetRecord(for: assetID).identity.assetID, assetID)
    }

    func testUnknownMembersSurviveAnEditCommitThroughTheTransaction() throws {
        let (package, url) = try makePackage(named: "CommitUnknowns")
        let recordURL = url.appendingPathComponent("Assets/ab/\(assetID.raw)/asset.json")
        try mutateJSON(at: recordURL) { object in
            var identity = object["identity"] as! [String: Any]
            identity["futureIdentity"] = "identity"
            object["identity"] = identity
        }
        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }
        let sidecar = try package.appendEditRevision(
            for: assetID, document: EditDocument(light: .init(exposure: 0.5)), lease: lease,
            now: now)
        XCTAssertEqual(sidecar.native.assetID, assetID)
        XCTAssertEqual(sidecar.native.revision, 1)
        XCTAssertTrue(
            try String(contentsOf: recordURL, encoding: .utf8).contains("futureIdentity"),
            "the transaction commit rewrites the record and must retain unknown members")
        let reread = try package.readEditRevision(for: assetID, revision: 1)
        XCTAssertEqual(reread.assetID, assetID)
        XCTAssertEqual(reread.revision, sidecar.native.revision)
    }

    func testNewerRevisionEnvelopeSchemaIsRejectedAndBytesUntouched() throws {
        let (package, url) = try makePackage(named: "EnvelopeSchema")
        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }
        _ = try package.appendEditRevision(
            for: assetID, document: EditDocument(), lease: lease, now: now)
        let revisionURL = url.appendingPathComponent("Assets/ab/\(assetID.raw)/Edits/1.json")
        try mutateJSON(at: revisionURL) { $0["schemaVersion"] = 99 }
        let before = try Data(contentsOf: revisionURL)
        XCTAssertThrowsError(try package.readEditRevision(for: assetID, revision: 1)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedRevisionSchemaVersion(found: 99, supported: 1)))
        }
        XCTAssertEqual(try Data(contentsOf: revisionURL), before)

        try mutateJSON(at: revisionURL) { $0["schemaVersion"] = 0 }
        XCTAssertThrowsError(try package.readEditRevision(for: assetID, revision: 1)) { error in
            guard case .invalidEditRevision = error as? PortablePackageError else {
                return XCTFail("expected invalidEditRevision, got \(error)")
            }
        }
    }

    func testXMPForeignPacketBytesAreRetainedVerbatimOnDecode() throws {
        let document = EditDocument(light: .init(exposure: 1))
        let packet = try PortablePackageXMPCodec.encode(
            assetID: assetID, revision: 3, document: document)
        var text = try XCTUnwrap(String(data: packet, encoding: .utf8))
        text = text.replacingOccurrences(
            of: "<rdf:Description",
            with: "<rdf:Description xmlns:foreign=\"https://example.invalid/ns/\"")
        text = text.replacingOccurrences(
            of: "/>", with: " foreign:note=\"keep-me\"/>")
        let foreignPacket = Data(text.utf8)
        let decoded = try PortablePackageXMPCodec.decode(foreignPacket)
        XCTAssertEqual(decoded.rawData, foreignPacket, "foreign packet bytes stay verbatim")
        XCTAssertEqual(decoded.document, document)
        XCTAssertEqual(decoded.assetID, assetID)
        XCTAssertEqual(decoded.revision, 3)
    }

    // MARK: - Migration

    func testMigrationPublishesAtomicallyWithVerifiedCopyAndPreservedIdentity() throws {
        let (package, url) = try makePackage(named: "Migrable")
        let libraryID = package.manifest.libraryID
        try mutateJSON(at: manifestURL(in: url)) { $0["futureTopLevel"] = ["note": "keep"] }
        let preMigrationBytes = try Data(contentsOf: manifestURL(in: url))

        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }
        let copyURL = try package.migrateManifest(lease: lease, now: now) { manifest in
            manifest.writerVersion = "1.1"
            manifest.featureFlags = ["krmaFutureOptional": false]
        }
        XCTAssertEqual(
            try Data(contentsOf: copyURL), preMigrationBytes,
            "the verified pre-migration copy is byte-identical")
        XCTAssertTrue(copyURL.path.contains("Recovery/PreMigration/"))

        let reopened = try PortableLibraryPackage.open(at: url)
        XCTAssertEqual(reopened.manifest.libraryID, libraryID)
        XCTAssertEqual(reopened.manifest.writerVersion, "1.1")
        XCTAssertEqual(reopened.manifest.featureFlags["krmaFutureOptional"], false)
        XCTAssertTrue(
            try String(contentsOf: manifestURL(in: url), encoding: .utf8)
                .contains("futureTopLevel"),
            "migration must not discard unknown top-level manifest members")
    }

    func testMigrationFailureAtPublishRestoresPreMigrationState() throws {
        let (package, url) = try makePackage(named: "MigrableFailure")
        let preMigrationBytes = try Data(contentsOf: manifestURL(in: url))
        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }
        let injector = PortablePackageFaultInjector(failingAt: .publish)
        XCTAssertThrowsError(
            try package.migrateManifest(lease: lease, now: now, faultInjector: injector) {
                manifest in
                manifest.writerVersion = "1.1"
            }
        ) { error in
            XCTAssertEqual(
                error as? PortablePackageTransactionError, .injectedFailure(.publish))
        }
        XCTAssertEqual(
            try Data(contentsOf: manifestURL(in: url)), preMigrationBytes,
            "an interrupted migration leaves the pre-migration manifest in place")
        let copies = try FileManager.default.contentsOfDirectory(
            atPath: url.appendingPathComponent("Recovery/PreMigration").path)
            .filter { $0.hasSuffix(".manifest.json") }
        XCTAssertEqual(copies.count, 1, "the verified copy remains as a second resort")
        XCTAssertEqual(
            try Data(contentsOf: url.appendingPathComponent("Recovery/PreMigration")
                .appendingPathComponent(try XCTUnwrap(copies.first))),
            preMigrationBytes)
        XCTAssertNoThrow(try PortableLibraryPackage.open(at: url))
        let transactions = url.appendingPathComponent("Recovery/Transactions")
        let journals =
            (try? FileManager.default.contentsOfDirectory(atPath: transactions.path)) ?? []
        XCTAssertTrue(journals.isEmpty, "abort must clean the migration journal: \(journals)")
    }

    func testMigrationRemovesCopyWhenTransactionCannotBegin() throws {
        let (package, url) = try makePackage(named: "MigrableBeginFailure")
        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        try lease.release()
        XCTAssertThrowsError(try package.migrateManifest(lease: lease, now: now) { manifest in
            manifest.writerVersion = "1.1"
        })
        let directory = url.appendingPathComponent("Recovery/PreMigration")
        let leftovers =
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "a migration that never staged must not leave a copy: \(leftovers)")
    }

    func testMigrationSucceedsWhenThePackageSiblingDirectoryIsReadOnly() throws {
        let (package, url) = try makePackage(named: "MigrableReadOnlySibling")
        let parent = url.deletingLastPathComponent()
        let originalPermissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: originalPermissions], ofItemAtPath: parent.path)
        }

        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }
        let copyURL = try package.migrateManifest(lease: lease, now: now) { manifest in
            manifest.writerVersion = "1.1"
        }
        XCTAssertTrue(copyURL.path.contains("Recovery/PreMigration/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURL.path))
    }

    func testMigrationRejectsIdentityChangeAndUnreadableTargetBeforeStaging() throws {
        let (package, url) = try makePackage(named: "MigrableRejected")
        let preMigrationBytes = try Data(contentsOf: manifestURL(in: url))
        let before = try treeSnapshot(at: url)
        let lease = try PortablePackageLease.acquire(at: url, ownerID: UUID(), now: now)
        defer { try? lease.release() }

        XCTAssertThrowsError(
            try package.migrateManifest(lease: lease, now: now) { manifest in
                manifest.libraryID = UUID()
            }
        ) { error in
            guard case .invalidManifest = error as? PortablePackageError else {
                return XCTFail("expected invalidManifest, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try package.migrateManifest(lease: lease, now: now) { manifest in
                manifest.formatVersion = 2
            }
        ) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedFormatVersion(found: 2, supported: 1)))
        }
        XCTAssertEqual(try Data(contentsOf: manifestURL(in: url)), preMigrationBytes)
        // The lease file itself is the only tolerated difference from `before`.
        var after = try treeSnapshot(at: url)
        after.removeValue(forKey: "manifest.lock")
        var expected = before
        expected.removeValue(forKey: "manifest.lock")
        XCTAssertEqual(after, expected, "rejected migrations stage and publish nothing")
        let copyDirectory = url.appendingPathComponent("Recovery/PreMigration")
        let copies =
            (try? FileManager.default.contentsOfDirectory(atPath: copyDirectory.path)) ?? []
        XCTAssertTrue(copies.isEmpty, "no copy is made for a transform refused up front: \(copies)")
    }

    // MARK: - Rename gap

    func testRenameGapRefusesForeignJournalAndBackup() throws {
        let (foreignPackage, foreignURL) = try makePackage(named: "ForeignJournal")
        var replacement = foreignPackage.manifest
        replacement.writerVersion = "9.9"
        let journal = try interruptTransactionBeforeManifestPublish(
            package: foreignPackage, packageURL: foreignURL,
            replacementManifest: try foreignPackage.encodedManifest(replacement))
        let foreignBackup = try simulateRenameGap(packageURL: foreignURL, journal: journal)

        let (destination, destinationURL) = try makePackage(named: "NoManifestDestination")
        let transactions = destinationURL.appendingPathComponent("Recovery/Transactions")
        let staging = destinationURL.appendingPathComponent(journal.stagingDirectory)
        try FileManager.default.createDirectory(at: transactions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let file = try XCTUnwrap(journal.files.first(where: { $0.relativePath == "manifest.json" }))
        let backupPath = try XCTUnwrap(file.backupPath)
        let destinationBackup = destinationURL.appendingPathComponent(backupPath)
        try FileManager.default.createDirectory(
            at: destinationBackup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: foreignBackup, to: destinationBackup)
        let journalURL = transactions.appendingPathComponent("\(journal.transactionID.uuidString).json")
        try PackageJSONCoder.encode(journal).write(to: journalURL)
        try FileManager.default.removeItem(at: manifestURL(in: destinationURL))

        XCTAssertEqual(
            PortableLibraryPackage.recordedLibraryID(at: destinationURL),
            destination.manifest.libraryID)
        XCTAssertThrowsError(try PortableLibrarySession.acquire(at: destinationURL, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL(in: destinationURL).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(in: destinationURL).path))
    }

    func testSessionOpenRecoversRenameGapToPreTransactionManifest() throws {
        let (package, url) = try makePackage(named: "RenameGap")
        let preTransactionBytes = try Data(contentsOf: manifestURL(in: url))
        var replacement = package.manifest
        replacement.writerVersion = "9.9"
        let journal = try interruptTransactionBeforeManifestPublish(
            package: package, packageURL: url,
            replacementManifest: try package.encodedManifest(replacement))
        _ = try simulateRenameGap(packageURL: url, journal: journal)

        let opened = try PortableLibrarySession.acquire(at: url, now: now)
        defer { opened.releaseUnbound() }
        XCTAssertEqual(opened.package.manifest.libraryID, package.manifest.libraryID)
        XCTAssertEqual(
            try Data(contentsOf: manifestURL(in: url)), preTransactionBytes,
            "recovery restores the pre-transaction manifest from the journal backup")
        XCTAssertEqual(
            try String(
                contentsOf: url.appendingPathComponent("State/a.txt"), encoding: .utf8),
            "old", "the published half of the interrupted transaction is rolled back too")
    }

    func testSessionOpenRefusesIncompatibleRenameGapCandidateWithoutLease() throws {
        let (package, url) = try makePackage(named: "RenameGapFuture")
        var replacement = package.manifest
        replacement.writerVersion = "9.9"
        let journal = try interruptTransactionBeforeManifestPublish(
            package: package, packageURL: url,
            replacementManifest: try package.encodedManifest(replacement))
        let backupURL = try simulateRenameGap(packageURL: url, journal: journal)
        try mutateJSON(at: backupURL) { $0["formatVersion"] = 99 }
        let backupBytes = try Data(contentsOf: backupURL)
        let before = try treeSnapshot(at: url)

        XCTAssertThrowsError(try PortableLibrarySession.acquire(at: url, now: now)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.unsupportedFormatVersion(found: 99, supported: 1)))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: lockURL(in: url).path),
            "admission of the journal candidate precedes the lease")
        XCTAssertEqual(try treeSnapshot(at: url), before)
        XCTAssertEqual(try Data(contentsOf: backupURL), backupBytes)
    }
}
