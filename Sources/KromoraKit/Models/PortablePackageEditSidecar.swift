import CryptoKit
import Foundation

/// The native, immutable payload for one edit revision.
///
/// A revision is intentionally a value rather than an update to an `EditDocument` in place. The
/// package can therefore recover the last known-good revision after a failed commit, and an older
/// package copy can still reproduce the exact render graph even if a user Look is later removed.
/// The edit history of one asset together with the revision selected as current, read as one value.
struct PortablePackageEditHistorySnapshot: Equatable, Sendable {
    let revisions: [PortablePackageEditRevision]
    let currentRevision: UInt64
}

struct PortablePackageEditRevision: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let assetID: PortablePhotoAssetID
    let revision: UInt64
    let createdAt: Date
    let document: EditDocument
    let lookReferences: [PortablePackageLookReference]
    /// User-authored snapshot label. Nil for ordinary edit commits.
    var snapshotName: String? = nil
    /// The durable edit operation that produced this revision (KRMA-1320), stamped in the same
    /// transaction as the revision. Nil for commits made without a persisted intent. Mirrors the
    /// history pointer's operation ID so either record can answer "was this operation applied?".
    var operationID: UUID? = nil
    /// Envelope members written by a newer producer, retained when this value is re-encoded
    /// (P2-03). Revisions are immutable on disk, so this only matters if a future copy,
    /// migration or repair re-encodes one. Excluded from equality.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        assetID: PortablePhotoAssetID,
        revision: UInt64,
        createdAt: Date = Date(),
        document: EditDocument,
        lookReferences: [PortablePackageLookReference] = [],
        snapshotName: String? = nil,
        operationID: UUID? = nil,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.assetID = assetID
        self.revision = revision
        self.createdAt = createdAt
        self.document = document
        self.lookReferences = lookReferences
        self.snapshotName = snapshotName
        self.operationID = operationID
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion && lhs.assetID == rhs.assetID
            && lhs.revision == rhs.revision && lhs.createdAt == rhs.createdAt
            && lhs.document == rhs.document && lhs.lookReferences == rhs.lookReferences
            && lhs.snapshotName == rhs.snapshotName && lhs.operationID == rhs.operationID
    }

    private enum KnownKeys {
        static let all: Set<String> = [
            "schemaVersion", "assetID", "revision", "createdAt", "document",
            "lookReferences", "snapshotName", "operationID",
        ]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        schemaVersion = try c.decode(Int.self, forKey: "schemaVersion")
        assetID = try c.decode(PortablePhotoAssetID.self, forKey: "assetID")
        revision = try c.decode(UInt64.self, forKey: "revision")
        createdAt = try c.decode(Date.self, forKey: "createdAt")
        document = try c.decode(EditDocument.self, forKey: "document")
        lookReferences = try c.decode(
            [PortablePackageLookReference].self, forKey: "lookReferences")
        snapshotName = try c.decodeIfPresent(String.self, forKey: "snapshotName")
        operationID = try c.decodeIfPresent(UUID.self, forKey: "operationID")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encode(schemaVersion, forKey: "schemaVersion")
        try c.encode(assetID, forKey: "assetID")
        try c.encode(revision, forKey: "revision")
        try c.encode(createdAt, forKey: "createdAt")
        try c.encode(document, forKey: "document")
        try c.encode(lookReferences, forKey: "lookReferences")
        try c.encodeIfPresent(snapshotName, forKey: "snapshotName")
        try c.encodeIfPresent(operationID, forKey: "operationID")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }
}

/// A content-addressed Look/LUT blob referenced by an edit revision.
///
/// The bytes are kept in `Looks/<sha256>.cube`; the revision stores only this small reference. This
/// is still embedding, not a dependency on the user-facing Look browser: the package owns the
/// blob and deleting or moving a source `.cube` cannot invalidate an edit.
struct PortablePackageLookReference: Codable, Equatable, Sendable, Hashable {
    let contentHash: String
    let relativePath: String
    let byteCount: UInt64
    /// Members written by a newer producer, retained on rewrite (P2-03). Excluded from
    /// equality and hashing: the reference identity is the content hash addressing the blob.
    var unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]

    init(
        contentHash: String, relativePath: String, byteCount: UInt64,
        unknownJSONValues: [String: PortablePackageRawJSONValue] = [:]
    ) {
        self.contentHash = contentHash
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.unknownJSONValues = unknownJSONValues
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contentHash == rhs.contentHash && lhs.relativePath == rhs.relativePath
            && lhs.byteCount == rhs.byteCount
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(contentHash)
        hasher.combine(relativePath)
        hasher.combine(byteCount)
    }

    private enum KnownKeys {
        static let all: Set<String> = ["contentHash", "relativePath", "byteCount"]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: PortablePackageDynamicKey.self)
        contentHash = try c.decode(String.self, forKey: "contentHash")
        relativePath = try c.decode(String.self, forKey: "relativePath")
        byteCount = try c.decode(UInt64.self, forKey: "byteCount")
        unknownJSONValues = try c.decodeUnknownJSONValues(excludingKnownKeys: KnownKeys.all)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: PortablePackageDynamicKey.self)
        try c.encode(contentHash, forKey: "contentHash")
        try c.encode(relativePath, forKey: "relativePath")
        try c.encode(byteCount, forKey: "byteCount")
        try c.encodeUnknownJSONValues(unknownJSONValues)
    }

    init(data: Data) {
        let hash = SHA256.hash(data: data).hexString
        self.init(
            contentHash: hash,
            relativePath: "Looks/\(hash).cube",
            byteCount: UInt64(data.count)
        )
    }
}

/// The successfully parsed interoperable half of an edit revision.
struct PortablePackageXMPRepresentation: Equatable, Sendable {
    let rawData: Data
    let assetID: PortablePhotoAssetID
    let revision: UInt64
    let document: EditDocument

    /// Packet formatting and xpacket padding are not semantic edit state. The raw bytes remain
    /// available for foreign-packet preservation/export, while value equality compares the parsed
    /// representation that must survive a round-trip.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.assetID == rhs.assetID && lhs.revision == rhs.revision && lhs.document == rhs.document
    }
}

/// Both durable representations of one immutable revision.
struct PortablePackageEditSidecar: Equatable, Sendable {
    let native: PortablePackageEditRevision
    let xmp: PortablePackageXMPRepresentation
}

enum PortablePackageXMPCodec {
    private static let namespace = "https://kromora.app/ns/1.0/"

    /// Writes a small, valid XMP packet containing the exact Kromora document as a portable
    /// base64 JSON value. Keeping the Kromora payload in a namespaced XMP property makes the packet
    /// interoperable with XMP readers while avoiding lossy mappings for RAW, masks, crop, and
    /// future edit stages. Unknown/foreign XMP remains outside this writer's fixed subset.
    static func encode(
        assetID: PortablePhotoAssetID,
        revision: UInt64,
        document: EditDocument
    ) throws -> Data {
        let documentData = try PackageJSONCoder.encode(document)
        let payload = documentData.base64EncodedString()
        let asset = escape(assetID.raw)
        let encodedRevision = escape(String(revision))
        let encodedPayload = escape(payload)
        let packet = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:kromora="\(namespace)" kromora:assetID="\(asset)" kromora:revision="\(encodedRevision)" kromora:editDocument="\(encodedPayload)"/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        return Data(packet.utf8)
    }

    /// Parses only the fixed Kromora properties. XMLParser is deliberately used with external
    /// entity resolution disabled; malformed/truncated input returns a typed error instead of a
    /// neutral edit document.
    static func decode(_ data: Data) throws -> PortablePackageXMPRepresentation {
        guard !data.isEmpty else { throw PortablePackageError.malformedXMP("packet is empty") }
        // `shouldResolveExternalEntities = false` only blocks fetching externally-referenced
        // entities; libxml2 still expands internal <!ENTITY> definitions declared in a packet's own
        // DOCTYPE, which lets a corrupt/malicious sidecar exhaust memory (a "billion laughs" bomb)
        // before a single kromora: attribute is ever read. Valid packets from `encode` never carry a
        // DOCTYPE, so rejecting one here is a detection, not a compatibility loss.
        guard !data.containsDOCTYPE else {
            throw PortablePackageError.malformedXMP("packet declares a DOCTYPE, which is not permitted")
        }
        let probe = XMPProbe()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = probe
        guard parser.parse(), let values = probe.values else {
            let detail = parser.parserError?.localizedDescription ?? "packet is not well-formed"
            throw PortablePackageError.malformedXMP(detail)
        }
        guard let assetUUID = UUID(uuidString: values.assetID) else {
            throw PortablePackageError.malformedXMP("assetID is not a UUID")
        }
        guard let documentData = Data(base64Encoded: values.document) else {
            throw PortablePackageError.malformedXMP("editDocument is not base64")
        }
        guard let revision = UInt64(values.revision) else {
            throw PortablePackageError.malformedXMP("revision is not an unsigned integer")
        }
        let document: EditDocument
        do {
            document = try PackageJSONCoder.decode(EditDocument.self, from: documentData)
        } catch {
            throw PortablePackageError.malformedXMP("editDocument JSON is invalid: \(error.localizedDescription)")
        }
        return PortablePackageXMPRepresentation(
            rawData: data,
            assetID: PortablePhotoAssetID(uuid: assetUUID),
            revision: revision,
            document: document
        )
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private final class XMPProbe: NSObject, XMLParserDelegate {
        struct Values {
            let assetID: String
            let revision: String
            let document: String
        }

        var values: Values?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard elementName == "rdf:Description" || qName == "rdf:Description" else { return }
            let asset = attributeDict["kromora:assetID"]
                ?? attributeDict.first(where: { $0.key.hasSuffix(":assetID") })?.value
            let revision = attributeDict["kromora:revision"]
                ?? attributeDict.first(where: { $0.key.hasSuffix(":revision") })?.value
            let document = attributeDict["kromora:editDocument"]
                ?? attributeDict.first(where: { $0.key.hasSuffix(":editDocument") })?.value
            guard let asset, let revision, let document else { return }
            values = Values(assetID: asset, revision: revision, document: document)
        }
    }
}

/// What one edit-revision transaction published: the immutable sidecar and, when the asset has a
/// live membership entry, the membership entry carrying the geometry committed beside it.
struct PortablePackageEditCommit: Sendable {
    let sidecar: PortablePackageEditSidecar
    let membership: PortablePackageMembershipEntry?
}

extension PortablePackageAssetSummary {
    /// The upright pixel dimensions of an original, read from its header without decoding.
    static func sourceDimensions(at url: URL) -> PhotoPixelDimensions? {
        sourceDimensions(from: ImageMetadata.read(from: url))
    }

    static func sourceDimensions(from metadata: ImageMetadata) -> PhotoPixelDimensions? {
        guard let width = metadata.pixelWidth, let height = metadata.pixelHeight,
              width > 0, height > 0 else { return nil }
        return PhotoPixelDimensions(width: width, height: height)
    }

    /// The presented ratio for `document` over this summary's source geometry. Nil when the source
    /// aspect is unknown, which leaves cells on the fallback shape until dimensions are read.
    func presentedAspectRatio(for document: EditDocument) -> Double? {
        guard let source = sourceAspectRatio else { return nil }
        return LibraryGridLayout.presentedAspectRatio(
            sourceAspectRatio: source, crop: document.crop, rotation: document.rotation
        )
    }
}

extension PortableLibraryPackage {
    /// Publish a source re-hash atomically with its denormalized membership summary. Callers
    /// compute the fingerprint at the source boundary; this transaction makes that value the
    /// record and grid identity together.
    @discardableResult
    func replaceSourceFingerprint(
        for assetID: PortablePhotoAssetID,
        with fingerprint: PortablePhotoSourceFingerprint,
        lease: PortablePackageLease,
        now: Date = Date()
    ) throws -> LibraryIndexEntry? {
        try lease.withWriterMutationLock {
            try replaceSourceFingerprintUnderWriterLock(
                for: assetID, with: fingerprint, lease: lease, now: now
            )
        }
    }

    private func replaceSourceFingerprintUnderWriterLock(
        for assetID: PortablePhotoAssetID,
        with fingerprint: PortablePhotoSourceFingerprint,
        lease: PortablePackageLease,
        now: Date
    ) throws -> LibraryIndexEntry? {
        var record = try readAssetRecord(for: assetID)
        var shard = try readMembershipShard(Self.shard(for: assetID))
        guard let index = shard.entries.firstIndex(where: { $0.assetID == assetID }) else {
            return nil
        }
        if record.identity.sourceFingerprint == fingerprint,
           shard.entries[index].summary.sourceFingerprint == fingerprint {
            return LibraryIndexEntry(from: shard.entries[index])
        }
        if record.identity.sourceFingerprint != fingerprint {
            var updatedRecord = PortablePackageAssetRecord(
                identity: PortablePhotoIdentity(assetID: assetID, sourceFingerprint: fingerprint),
                source: record.source,
                sourceChangeSignature: record.sourceChangeSignature,
                isRemoved: record.isRemoved,
                currentRevision: record.currentRevision,
                editHistory: record.editHistory,
                copyOfAssetID: record.copyOfAssetID
            )
            updatedRecord.unknownJSONFields = record.unknownJSONFields
            record = updatedRecord
        }
        shard.entries[index].summary.sourceFingerprint = fingerprint

        var transaction = try beginTransaction(lease: lease, now: now)
        do {
            try transaction.stage(
                data: try encodedAssetRecord(record),
                at: "Assets/\(Self.shard(for: assetID))/\(assetID.raw)/asset.json"
            )
            try transaction.stage(
                data: try encodedMembershipShard(shard),
                at: "Catalog/Membership/\(Self.shard(for: assetID)).json"
            )
            try transaction.commit(now: now)
            return LibraryIndexEntry(from: shard.entries[index])
        } catch {
            try? transaction.abort()
            throw error
        }
    }

    /// Fill missing membership fingerprints from their canonical asset records. Each small batch
    /// is an independent journalled transaction, so cancellation or process death leaves a valid
    /// package and the next invocation naturally resumes at the remaining nil summaries.
    @discardableResult
    func repairSourceFingerprints(
        lease: PortablePackageLease,
        batchSize: Int = 32,
        isCancelled: @Sendable () -> Bool = { false },
        onBatch: (@Sendable ([LibraryIndexEntry]) async -> Void)? = nil
    ) async throws -> [LibraryIndexEntry] {
        let batchLimit = max(1, batchSize)
        var repaired: [LibraryIndexEntry] = []

        for shardName in Self.allShards {
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }
            let shard = try readMembershipShard(shardName)
            let missingIDs = shard.entries
                .filter { !$0.isTombstone && $0.summary.sourceFingerprint == nil }
                .map(\.assetID)

            for start in stride(from: 0, to: missingIDs.count, by: batchLimit) {
                try Task.checkCancellation()
                if isCancelled() { throw CancellationError() }
                let ids = Array(missingIDs[start..<min(start + batchLimit, missingIDs.count)])
                let fingerprints = try await withThrowingTaskGroup(
                    of: (PortablePhotoAssetID, PortablePhotoSourceFingerprint).self
                ) { group in
                    var values: [(PortablePhotoAssetID, PortablePhotoSourceFingerprint)] = []
                    var next = ids.makeIterator()
                    for _ in 0..<min(2, ids.count) {
                        if let id = next.next() {
                            group.addTask {
                                try Task.checkCancellation()
                                return (id, try readAssetRecord(for: id).identity.sourceFingerprint)
                            }
                        }
                    }
                    while let value = try await group.next() {
                        values.append(value)
                        if let id = next.next() {
                            group.addTask {
                                try Task.checkCancellation()
                                return (id, try readAssetRecord(for: id).identity.sourceFingerprint)
                            }
                        }
                    }
                    return values
                }

                // Asset records may take long enough to read that membership changed after the
                // shard scan began. Merge this batch into a fresh shard snapshot so the repair
                // cannot overwrite newer ratings, flags, tombstones, or other summary edits.
                var commitShard = try readMembershipShard(shardName)
                for (assetID, fingerprint) in fingerprints {
                    guard let index = commitShard.entries.firstIndex(where: { $0.assetID == assetID }),
                          !commitShard.entries[index].isTombstone,
                          commitShard.entries[index].summary.sourceFingerprint == nil else { continue }
                    commitShard.entries[index].summary.sourceFingerprint = fingerprint
                }
                let entries = fingerprints.compactMap { assetID, _ in
                    commitShard.entries.first {
                        $0.assetID == assetID && !$0.isTombstone
                            && $0.summary.sourceFingerprint != nil
                    }
                        .map(LibraryIndexEntry.init(from:))
                }
                guard !entries.isEmpty else { continue }

                var transaction = try beginTransaction(lease: lease)
                do {
                    try transaction.stage(
                        data: try encodedMembershipShard(commitShard),
                        at: "Catalog/Membership/\(shardName).json"
                    )
                    try transaction.commit(isCancelled: isCancelled)
                } catch {
                    try? transaction.abort()
                    throw error
                }
                repaired.append(contentsOf: entries)
                await onBatch?(entries)
            }
        }
        return repaired
    }

    /// Appends one immutable edit revision and its XMP companion through the package transaction
    /// protocol. A new revision is always chosen; an existing revision path is never overwritten.
    @discardableResult
    func appendEditRevision(
        for assetID: PortablePhotoAssetID,
        document: EditDocument,
        snapshotName: String? = nil,
        lookBytes: [Data] = [],
        lease: PortablePackageLease,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false },
        faultInjector: PortablePackageFaultInjector? = nil
    ) throws -> PortablePackageEditSidecar {
        try commitEditRevision(
            for: assetID, document: document, snapshotName: snapshotName, lookBytes: lookBytes,
            lease: lease, now: now, isCancelled: isCancelled, faultInjector: faultInjector
        ).sidecar
    }

    /// The edit-revision transaction. The membership summary's `presentedAspectRatio` is staged in
    /// the same transaction as the asset record that advances the current revision, so a reader
    /// can never observe a new edit beside old geometry, or the reverse.
    ///
    /// `preservingCurrent` appends the revision to the history without moving the current-revision
    /// pointer, discarding forward edits, or touching the presented geometry. A named snapshot
    /// uses it so the captured value can never displace a newer accepted edit; the decision is
    /// made under the writer lock, against the record as it is at commit time.
    ///
    /// `carriedLookReferences` are Look references the revision keeps as they are. Nothing is
    /// staged for them, so a caller passes one whose blob it cannot verify, and the revision stays
    /// unresolved instead of being re-pointed at other bytes.
    func commitEditRevision(
        for assetID: PortablePhotoAssetID,
        document: EditDocument,
        snapshotName: String? = nil,
        preservingCurrent: Bool = false,
        lookBytes: [Data] = [],
        carriedLookReferences: [PortablePackageLookReference] = [],
        lease: PortablePackageLease,
        expectedBaseRevision: UInt64? = nil,
        operationID: UUID? = nil,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false },
        faultInjector: PortablePackageFaultInjector? = nil
    ) throws -> PortablePackageEditCommit {
        try lease.withWriterMutationLock {
            try commitEditRevisionUnderWriterLock(
                for: assetID, document: document, snapshotName: snapshotName,
                preservingCurrent: preservingCurrent,
                lookBytes: lookBytes, carriedLookReferences: carriedLookReferences,
                lease: lease, expectedBaseRevision: expectedBaseRevision,
                operationID: operationID, now: now,
                isCancelled: isCancelled, faultInjector: faultInjector
            )
        }
    }

    private func commitEditRevisionUnderWriterLock(
        for assetID: PortablePhotoAssetID,
        document: EditDocument,
        snapshotName: String? = nil,
        preservingCurrent: Bool = false,
        lookBytes: [Data] = [],
        carriedLookReferences: [PortablePackageLookReference] = [],
        lease: PortablePackageLease,
        expectedBaseRevision: UInt64? = nil,
        operationID: UUID? = nil,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false },
        faultInjector: PortablePackageFaultInjector? = nil
    ) throws -> PortablePackageEditCommit {
        var record = try readAssetRecord(for: assetID)
        // KRMA-1320 base fence: an intent-carrying commit must still sit on the revision its
        // document was derived from. Checked here, inside the writer lock and after re-reading
        // the record, so no writer can move the base between the check and the commit. A
        // mismatch refuses the commit before any file is staged; the intent stays retained.
        if let expectedBaseRevision,
           record.editHistory.currentRevision != expectedBaseRevision {
            throw PortablePackageError.conflictingEditBase(
                assetID: assetID.raw, expected: expectedBaseRevision,
                actual: record.editHistory.currentRevision)
        }
        let recordedRevision = max(
            record.currentRevision,
            record.editHistory.currentRevision,
            record.editHistory.edits.map(\.revision).max() ?? 0
        )
        // A crashed or overlapping writer can publish the sidecar files and then lose the race
        // to update this record. The next number taken only from the record then collides with
        // those files and every later save, including quit, fails forever.
        let occupiedRevision = try highestOccupiedEditRevision(for: assetID)
        var nextRevision = max(recordedRevision, occupiedRevision) + 1
        let shardName = PortableLibraryPackage.shard(for: assetID)
        let base = "Assets/\(shardName)/\(assetID.raw)"
        var nativePath = "\(base)/Edits/\(nextRevision).json"
        var xmpPath = "\(base)/Metadata/\(nextRevision).xmp"
        var collisions = 0
        while try FileManager.default.fileExists(atPath: packageURL(for: nativePath).path)
            || FileManager.default.fileExists(atPath: packageURL(for: xmpPath).path) {
            collisions += 1
            guard collisions <= 64 else {
                throw PortablePackageError.immutableRevisionExists(nativePath)
            }
            nextRevision += 1
            nativePath = "\(base)/Edits/\(nextRevision).json"
            xmpPath = "\(base)/Metadata/\(nextRevision).xmp"
        }

        var references: [PortablePackageLookReference] = []
        var seenHashes = Set<String>()
        for reference in carriedLookReferences {
            try validateLookReference(reference)
            guard seenHashes.insert(reference.contentHash).inserted else { continue }
            references.append(reference)
        }
        for bytes in lookBytes {
            let reference = PortablePackageLookReference(data: bytes)
            guard seenHashes.insert(reference.contentHash).inserted else { continue }
            let blobURL = try packageURL(for: reference.relativePath)
            if FileManager.default.fileExists(atPath: blobURL.path) {
                let existing = try Data(contentsOf: blobURL)
                let actual = SHA256.hash(data: existing).hexString
                guard existing.count == bytes.count, actual == reference.contentHash else {
                    throw PortablePackageError.lookChecksumMismatch(
                        expected: reference.contentHash, actual: actual
                    )
                }
            }
            references.append(reference)
        }

        let revision = PortablePackageEditRevision(
            assetID: assetID, revision: nextRevision, createdAt: now,
            document: document, lookReferences: references, snapshotName: snapshotName,
            operationID: operationID
        )
        // JSON's ISO-8601 representation is the durable clock precision. Return the same decoded
        // value that a later reader will observe, rather than a pre-encoding Date with sub-second
        // precision that would make an otherwise identical in-memory result compare unequal.
        let nativeData = try encodePackageJSON(revision)
        let persistedRevision = try PortablePackageEditRevision.decode(from: nativeData)
        let xmpData = try PortablePackageXMPCodec.encode(
            assetID: assetID, revision: nextRevision, document: document
        )
        let xmp = try PortablePackageXMPCodec.decode(xmpData)
        guard xmp.assetID == assetID, xmp.revision == nextRevision, xmp.document == document else {
            throw PortablePackageError.malformedXMP("writer produced a mismatched packet")
        }

        var transaction = try beginTransaction(
            lease: lease, now: now, faultInjector: faultInjector
        )
        do {
            var stagedLookHashes = Set<String>()
            for bytes in lookBytes {
                let reference = PortablePackageLookReference(data: bytes)
                guard references.contains(reference), stagedLookHashes.insert(reference.contentHash).inserted else {
                    continue
                }
                let blobURL = try packageURL(for: reference.relativePath)
                if !FileManager.default.fileExists(atPath: blobURL.path) {
                    try transaction.stage(data: bytes, at: reference.relativePath)
                }
            }
            try transaction.stage(data: nativeData, at: nativePath)
            if isCancelled() { throw CancellationError() }
            try transaction.stage(data: xmpData, at: xmpPath)
            if isCancelled() { throw CancellationError() }

            if preservingCurrent {
                record.editHistory.edits.append(
                    .init(
                        revision: nextRevision,
                        relativePath: nativePath,
                        xmpRelativePath: xmpPath,
                        isNamedSnapshot: snapshotName != nil,
                        operationID: operationID
                    )
                )
                try transaction.stage(
                    data: try encodedAssetRecord(record), at: assetRecordPath(for: assetID)
                )
                try transaction.commit(now: now, isCancelled: isCancelled)
                return PortablePackageEditCommit(
                    sidecar: PortablePackageEditSidecar(native: persistedRevision, xmp: xmp),
                    membership: nil
                )
            }

            // A new edit after history navigation starts a branch at the selected revision.
            // Keep named snapshots as durable, independently restorable states, while removing
            // ordinary forward edits from the active timeline. Immutable sidecar files remain
            // untouched for package recovery and any snapshot references.
            var retainedPointers = record.editHistory.edits.filter {
                $0.revision <= record.editHistory.currentRevision
            }
            for pointer in record.editHistory.edits where
                pointer.revision > record.editHistory.currentRevision {
                let forward = try readEditRevision(for: assetID, revision: pointer.revision)
                if forward.snapshotName != nil { retainedPointers.append(pointer) }
            }
            record.editHistory.edits = retainedPointers
            record.currentRevision = max(record.currentRevision + 1, nextRevision)
            record.editHistory.currentRevision = nextRevision
            record.editHistory.edits.append(
                .init(
                    revision: nextRevision,
                    relativePath: nativePath,
                    xmpRelativePath: xmpPath,
                    isNamedSnapshot: snapshotName != nil,
                    operationID: operationID
                )
            )
            try transaction.stage(data: try encodedAssetRecord(record), at: assetRecordPath(for: assetID))
            let membership = try stagePresentedAspectRatio(
                for: document, assetID: assetID, in: &transaction
            )
            try transaction.commit(now: now, isCancelled: isCancelled)
            return PortablePackageEditCommit(
                sidecar: PortablePackageEditSidecar(native: persistedRevision, xmp: xmp),
                membership: membership
            )
        } catch {
            try? transaction.abort()
            throw error
        }
    }

    /// Stages the membership shard with `document`'s presented geometry into `transaction`.
    /// Returns the asset's membership entry as it will read after commit, or nil when the asset
    /// has no live membership entry (nothing to denormalize into).
    private func stagePresentedAspectRatio(
        for document: EditDocument,
        assetID: PortablePhotoAssetID,
        in transaction: inout PortablePackageTransaction
    ) throws -> PortablePackageMembershipEntry? {
        let shardName = PortableLibraryPackage.shard(for: assetID)
        // A failure to read a shard is different from an asset with no live membership entry.
        // Swallowing it here would let the asset record publish a new edit revision while the
        // library keeps exposing its old geometry. Propagate the error so the whole transaction
        // aborts; only the absence of a live entry is a legitimate no-op.
        var shard = try readMembershipShard(shardName)
        guard let index = shard.entries.firstIndex(where: {
                  $0.assetID == assetID && !$0.isTombstone
              })
        else { return nil }
        let presented = shard.entries[index].summary.presentedAspectRatio(for: document)
        if shard.entries[index].summary.presentedAspectRatio != presented {
            shard.entries[index].summary.presentedAspectRatio = presented
            try transaction.stage(
                data: try encodedMembershipShard(shard),
                at: "Catalog/Membership/\(shardName).json"
            )
        }
        return shard.entries[index]
    }

    /// Recompute the missing presented geometry in bounded membership-shard transactions.
    /// Each committed shard is independently valid, and `onBatch` publishes only after its
    /// package transaction succeeds. Cancellation leaves earlier shards durable and later opens
    /// resume from the still-missing summaries.
    @discardableResult
    func repairPresentedAspectRatios(
        lease: PortablePackageLease,
        shardNames: [String] = Self.allShards,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false },
        afterWriterLockAcquired: (@Sendable () -> Void)? = nil,
        onBatch: (@Sendable ([LibraryIndexEntry]) async -> Void)? = nil
    ) async throws -> [PortablePhotoAssetID] {
        var repaired: [PortablePhotoAssetID] = []
        for shardName in shardNames {
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }
            let entries = try repairPresentedAspectRatioShard(
                shardName, lease: lease, now: now, isCancelled: isCancelled,
                afterWriterLockAcquired: afterWriterLockAcquired
            )
            guard !entries.isEmpty else { continue }
            repaired.append(contentsOf: entries.map(\.assetID))
            await onBatch?(entries)
            // The writer mutation lock is unfair: a plain yield lets this loop re-take it before
            // a waiting library-state edit is scheduled, starving that edit until every shard is
            // repaired. A short sleep hands the lock to any waiter between shard transactions.
            try await Task.sleep(for: .milliseconds(1))
        }
        return repaired
    }

    /// Reads an unedited legacy summary's upright shape from the original's header. Packages
    /// written before import recorded pixel dimensions have no source shape, so such a photo could
    /// not reserve its cell before a raster arrived. Nil when the summary already has a shape.
    func legacySourceDimensions(
        of summary: PortablePackageAssetSummary, record: PortablePackageAssetRecord?
    ) -> PhotoPixelDimensions? {
        guard summary.sourceAspectRatio == nil, let record,
              record.source.storage == .embedded, let relativePath = record.source.relativePath,
              let url = try? packageURL(for: relativePath)
        else { return nil }
        return PortablePackageAssetSummary.sourceDimensions(at: url)
    }

    private func currentEditDocument(
        record: PortablePackageAssetRecord?, assetID: PortablePhotoAssetID
    ) -> EditDocument {
        if let record, record.currentRevision > 0,
           let revision = try? readEditRevision(for: assetID) {
            return revision.document
        }
        return EditDocument()
    }

    /// The presented ratios of `entries` whose summary has none, resolved without writing. Lets the
    /// first grid page publish final geometry on the first launch after an upgrade; the durable
    /// summary is still written by `repairPresentedAspectRatios`.
    func resolvedPresentedAspectRatios(
        for entries: [LibraryIndexEntry]
    ) -> [PortablePhotoAssetID: Double] {
        var ratios: [PortablePhotoAssetID: Double] = [:]
        for entry in entries where entry.deletedRevision == nil
            && entry.summary.presentedAspectRatio == nil {
            let record = try? readAssetRecord(for: entry.assetID)
            var summary = entry.summary
            if let dimensions = legacySourceDimensions(of: summary, record: record) {
                summary.dimensions = dimensions
            }
            let document = currentEditDocument(record: record, assetID: entry.assetID)
            if let ratio = summary.presentedAspectRatio(for: document) {
                ratios[entry.assetID] = ratio
            }
        }
        return ratios
    }

    /// Repairs one shard so the scheduler can return to queued user-visible package work between
    /// transactions. The lease mutation lock covers sidecar reads through commit: if an edit is
    /// already in progress it wins first and repair reads that edit, and if repair is first the
    /// later edit publishes after it. A fresh membership read immediately before staging also
    /// preserves concurrent catalog changes such as ratings and tombstones.
    func repairPresentedAspectRatioShard(
        _ shardName: String,
        lease: PortablePackageLease,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false },
        afterWriterLockAcquired: (@Sendable () -> Void)? = nil
    ) throws -> [LibraryIndexEntry] {
        try lease.withWriterMutationLock {
            afterWriterLockAcquired?()
            guard Self.isValidShard(shardName) else {
                throw PortablePackageError.invalidShard(shardName)
            }
            if isCancelled() { throw CancellationError() }
            let scannedShard = try readMembershipShard(shardName)
            let missing = scannedShard.entries
                .filter { !$0.isTombstone && $0.summary.presentedAspectRatio == nil }
            guard !missing.isEmpty else { return [] }

            var presentedRatios: [PortablePhotoAssetID: Double] = [:]
            var resolvedDimensions: [PortablePhotoAssetID: PhotoPixelDimensions] = [:]
            presentedRatios.reserveCapacity(missing.count)
            for entry in missing {
                if isCancelled() { throw CancellationError() }
                let assetID = entry.assetID
                var summary = entry.summary
                let record = try? readAssetRecord(for: assetID)
                if let dimensions = legacySourceDimensions(of: summary, record: record) {
                    summary.dimensions = dimensions
                    resolvedDimensions[assetID] = dimensions
                }
                let document = currentEditDocument(record: record, assetID: assetID)
                if let ratio = summary.presentedAspectRatio(for: document) {
                    presentedRatios[assetID] = ratio
                }
            }

            // Do not publish the scanned shard: catalog values may have changed while the
            // sidecars were read. Merge only this repair's field into the latest membership data.
            var commitShard = try readMembershipShard(shardName)
            for index in commitShard.entries.indices {
                let entry = commitShard.entries[index]
                guard !entry.isTombstone,
                      entry.summary.presentedAspectRatio == nil,
                      let ratio = presentedRatios[entry.assetID]
                else { continue }
                commitShard.entries[index].summary.presentedAspectRatio = ratio
                if commitShard.entries[index].summary.sourceAspectRatio == nil,
                   let dimensions = resolvedDimensions[entry.assetID] {
                    commitShard.entries[index].summary.dimensions = dimensions
                }
            }
            let repairedEntries = commitShard.entries
                .filter { !$0.isTombstone && presentedRatios[$0.assetID] != nil
                    && $0.summary.presentedAspectRatio == presentedRatios[$0.assetID] }
                .map(LibraryIndexEntry.init(from:))
            guard !repairedEntries.isEmpty else { return [] }

            var transaction = try beginTransaction(lease: lease, now: now)
            do {
                try transaction.stage(
                    data: try encodedMembershipShard(commitShard),
                    at: "Catalog/Membership/\(shardName).json"
                )
                try transaction.commit(now: now, isCancelled: isCancelled)
            } catch {
                try? transaction.abort()
                throw error
            }
            return repairedEntries
        }
    }

    /// Whether a summary still lacks the metadata the Library facets read from the original.
    static func needsCaptureMetadata(_ summary: PortablePackageAssetSummary) -> Bool {
        summary.captureSettings == nil || summary.coarseLocation == nil
            || summary.captureDateISO == nil || summary.cameraModel == nil
    }

    /// Fills camera and lens names, `captureSettings`, `coarseLocation`, and `captureDateISO` from embedded originals, one membership shard
    /// per call. Originals that cannot be read stay nil, so a later open retries them. The writer
    /// mutation lock is held across the reads and the commit, and the commit merges into a fresh
    /// shard read, so concurrent ratings, flags, and tombstones are preserved. Each committed shard
    /// is independently valid, which makes the pass resumable after cancellation or process death.
    func repairCaptureMetadataShard(
        _ shardName: String,
        lease: PortablePackageLease,
        now: Date = Date(),
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [LibraryIndexEntry] {
        try lease.withWriterMutationLock {
            guard Self.isValidShard(shardName) else {
                throw PortablePackageError.invalidShard(shardName)
            }
            if isCancelled() { throw CancellationError() }
            let missing = try readMembershipShard(shardName).entries
                .filter { !$0.isTombstone && Self.needsCaptureMetadata($0.summary) }
            guard !missing.isEmpty else { return [] }

            var read: [PortablePhotoAssetID: ImageMetadata] = [:]
            for entry in missing {
                if isCancelled() { throw CancellationError() }
                guard let record = try? readAssetRecord(for: entry.assetID),
                      record.source.storage == .embedded,
                      let relativePath = record.source.relativePath,
                      let url = try? packageURL(for: relativePath),
                      FileManager.default.fileExists(atPath: url.path)
                else { continue }
                read[entry.assetID] = ImageMetadata.read(from: url)
            }
            guard !read.isEmpty else { return [] }

            var commitShard = try readMembershipShard(shardName)
            var repairedIDs: Set<PortablePhotoAssetID> = []
            for index in commitShard.entries.indices {
                let entry = commitShard.entries[index]
                guard !entry.isTombstone, Self.needsCaptureMetadata(entry.summary),
                      let metadata = read[entry.assetID] else { continue }
                if entry.summary.captureSettings == nil {
                    commitShard.entries[index].summary.captureSettings =
                        PortablePackageCaptureSettings(metadata)
                }
                if entry.summary.coarseLocation == nil {
                    commitShard.entries[index].summary.coarseLocation = metadata.coarseLocation
                }
                if entry.summary.cameraModel == nil {
                    // Empty string records "read, nothing embedded" so the repair does not retry.
                    commitShard.entries[index].summary.cameraMake = metadata.make ?? ""
                    commitShard.entries[index].summary.cameraModel = metadata.model ?? ""
                    commitShard.entries[index].summary.lens = metadata.lens ?? ""
                }
                if entry.summary.captureDateISO == nil {
                    commitShard.entries[index].summary.captureDateISO = metadata.dateTakenISO
                }
                repairedIDs.insert(entry.assetID)
            }
            guard !repairedIDs.isEmpty else { return [] }

            var transaction = try beginTransaction(lease: lease, now: now)
            do {
                try transaction.stage(
                    data: try encodedMembershipShard(commitShard),
                    at: "Catalog/Membership/\(shardName).json"
                )
                try transaction.commit(now: now, isCancelled: isCancelled)
            } catch {
                try? transaction.abort()
                throw error
            }
            return commitShard.entries
                .filter { repairedIDs.contains($0.assetID) }
                .map(LibraryIndexEntry.init(from:))
        }
    }

    /// The highest revision number already stored as an edit JSON or XMP sidecar.
    ///
    /// Missing directories mean no revisions have been published. Non-revision filenames are
    /// ignored so a stray file cannot make the scan fail.
    private func highestOccupiedEditRevision(for assetID: PortablePhotoAssetID) throws -> UInt64 {
        let shard = PortableLibraryPackage.shard(for: assetID)
        let base = "Assets/\(shard)/\(assetID.raw)"
        var highest: UInt64 = 0
        for directory in ["Edits", "Metadata"] {
            let url = try packageURL(for: "\(base)/\(directory)")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            for name in names {
                let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
                guard let revision = UInt64(stem) else { continue }
                highest = max(highest, revision)
            }
        }
        return highest
    }

    /// `record` lets a caller that already holds the asset record skip re-reading and re-decoding
    /// `asset.json`, whose size grows with the edit history.
    func readEditRevision(
        for assetID: PortablePhotoAssetID,
        revision requestedRevision: UInt64? = nil,
        record: PortablePackageAssetRecord? = nil
    ) throws -> PortablePackageEditRevision {
        let pointer = try editPointer(for: assetID, revision: requestedRevision, record: record)
        let data = try Data(contentsOf: packageURL(for: pointer.relativePath))
        let revision = try PackageJSONCoder.decode(PortablePackageEditRevision.self, from: data)
        // The envelope schema is enforced on read (P2-03, contract rule 6): a newer envelope
        // may carry members this build would misread, so it is refused typed and its bytes are
        // left untouched rather than narrowed. Older-than-current envelopes never shipped.
        guard revision.schemaVersion >= 1 else {
            throw PortablePackageError.invalidEditRevision(
                "envelope schemaVersion \(revision.schemaVersion) is not positive")
        }
        guard revision.schemaVersion <= PortablePackageEditRevision.currentSchemaVersion else {
            throw PortablePackageError.incompatiblePackage(
                .unsupportedRevisionSchemaVersion(
                    found: revision.schemaVersion,
                    supported: PortablePackageEditRevision.currentSchemaVersion))
        }
        guard revision.assetID == assetID, revision.revision == pointer.revision else {
            throw PortablePackageError.invalidEditRevision(pointer.relativePath)
        }
        for reference in revision.lookReferences { try validateLookReference(reference) }
        return revision
    }

    /// Returns durable revisions in package order, including named snapshots and branch points.
    func readEditHistory(for assetID: PortablePhotoAssetID) throws -> [PortablePackageEditRevision] {
        try readEditHistorySnapshot(for: assetID).revisions
    }

    /// Durable revisions plus the selected revision, both derived from one asset-record read so the
    /// pair always describes a single moment.
    func readEditHistorySnapshot(for assetID: PortablePhotoAssetID) throws -> PortablePackageEditHistorySnapshot {
        let record = try readAssetRecord(for: assetID)
        let revisions = try record.editHistory.edits
            .sorted { $0.revision < $1.revision }
            .map { try readEditRevision(for: assetID, revision: $0.revision, record: record) }
        return PortablePackageEditHistorySnapshot(
            revisions: revisions, currentRevision: record.editHistory.currentRevision
        )
    }

    /// The revision an acknowledged edit operation produced, when its operation ID is recorded
    /// in the asset's history pointers. This is the applied-operation ledger check behind
    /// intent replay and idempotent retry (KRMA-1320): a hit means the canonical commit landed,
    /// whatever happened to the intent file afterwards.
    func appliedRevision(forOperation operationID: UUID, assetID: PortablePhotoAssetID) throws -> UInt64? {
        let record = try readAssetRecord(for: assetID)
        if let pointer = record.editHistory.edits.first(where: { $0.operationID == operationID }) {
            return pointer.revision
        }
        // A pointer pruned by a later branch can still name the operation in its immutable
        // revision envelope; the ledger survives while the sidecar does.
        for pointer in record.editHistory.edits {
            let revision = try readEditRevision(for: assetID, revision: pointer.revision, record: record)
            if revision.operationID == operationID { return revision.revision }
        }
        return nil
    }

    /// Moves the package's current edit position without creating a new revision. Returns the
    /// membership entry carrying the geometry committed with the move, when the asset has one.
    @discardableResult
    func selectEditRevision(
        for assetID: PortablePhotoAssetID,
        revision: UInt64,
        lease: PortablePackageLease,
        now: Date = Date()
    ) throws -> PortablePackageMembershipEntry? {
        try lease.withWriterMutationLock {
            try selectEditRevisionUnderWriterLock(
                for: assetID, revision: revision, lease: lease, now: now
            )
        }
    }

    private func selectEditRevisionUnderWriterLock(
        for assetID: PortablePhotoAssetID,
        revision: UInt64,
        lease: PortablePackageLease,
        now: Date
    ) throws -> PortablePackageMembershipEntry? {
        var record = try readAssetRecord(for: assetID)
        guard record.editHistory.edits.contains(where: { $0.revision == revision }) else {
            throw PortablePackageError.invalidEditRevision("revision \(revision) is not present")
        }
        record.currentRevision = revision
        record.editHistory.currentRevision = revision
        // The selected revision's crop and rotation become the presented geometry in the same
        // transaction that moves the current-revision pointer.
        let selected = try readEditRevision(for: assetID, revision: revision)
        var transaction = try beginTransaction(lease: lease, now: now)
        do {
            try transaction.stage(
                data: try encodedAssetRecord(record), at: assetRecordPath(for: assetID)
            )
            let membership = try stagePresentedAspectRatio(
                for: selected.document, assetID: assetID, in: &transaction
            )
            try transaction.commit(now: now)
            return membership
        } catch {
            try? transaction.abort()
            throw error
        }
    }

    func readEditSidecar(
        for assetID: PortablePhotoAssetID,
        revision requestedRevision: UInt64? = nil,
        record suppliedRecord: PortablePackageAssetRecord? = nil
    ) throws -> PortablePackageEditSidecar {
        let record = try suppliedRecord ?? readAssetRecord(for: assetID)
        let native = try readEditRevision(for: assetID, revision: requestedRevision, record: record)
        let pointer = try editPointer(for: assetID, revision: native.revision, record: record)
        guard let xmpRelativePath = pointer.xmpRelativePath else {
            throw PortablePackageError.malformedXMP("revision has no XMP pointer")
        }
        let xmpData: Data
        do {
            xmpData = try Data(contentsOf: packageURL(for: xmpRelativePath))
        } catch {
            throw PortablePackageError.malformedXMP("XMP sidecar is unreadable: \(error.localizedDescription)")
        }
        let xmp = try PortablePackageXMPCodec.decode(xmpData)
        guard xmp.assetID == native.assetID, xmp.revision == native.revision,
              xmp.document == native.document else {
            throw PortablePackageError.malformedXMP("XMP does not match the native revision")
        }
        return PortablePackageEditSidecar(native: native, xmp: xmp)
    }

    /// Explicit critical-data recovery action. Reading reports malformed XMP by throwing; callers
    /// may then quarantine the packet for support/rebuild workflows without silently deleting it.
    @discardableResult
    func quarantineMalformedXMP(
        for assetID: PortablePhotoAssetID,
        revision requestedRevision: UInt64? = nil
    ) throws -> URL {
        let pointer = try editPointer(for: assetID, revision: requestedRevision)
        guard let xmpPath = pointer.xmpRelativePath else {
            throw PortablePackageError.malformedXMP("revision has no XMP pointer")
        }
        let source = try packageURL(for: xmpPath)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw PortablePackageError.malformedXMP("XMP sidecar is missing")
        }
        let quarantine = try packageURL(
            for: "Recovery/Quarantine/\(assetID.raw)-\(pointer.revision)-\(UUID().uuidString).xmp"
        )
        try FileManager.default.createDirectory(
            at: quarantine.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: source, to: quarantine)
        return quarantine
    }

    /// The validated location of a reference's blob. The bytes are not checked here; a caller that
    /// parses the file must compare the parsed content hash with `reference.contentHash`.
    func embeddedLookURL(_ reference: PortablePackageLookReference) throws -> URL {
        try validateLookReference(reference)
        let url = try packageURL(for: reference.relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PortablePackageError.missingLook(reference.contentHash)
        }
        return url
    }

    func readEmbeddedLook(_ reference: PortablePackageLookReference) throws -> Data {
        let url = try embeddedLookURL(reference)
        let data = try Data(contentsOf: url)
        let actual = SHA256.hash(data: data).hexString
        guard UInt64(data.count) == reference.byteCount, actual == reference.contentHash else {
            throw PortablePackageError.lookChecksumMismatch(
                expected: reference.contentHash, actual: actual
            )
        }
        return data
    }

    private func editPointer(
        for assetID: PortablePhotoAssetID,
        revision requestedRevision: UInt64?,
        record suppliedRecord: PortablePackageAssetRecord? = nil
    ) throws -> PortablePackageEditPointer {
        let record = try suppliedRecord ?? readAssetRecord(for: assetID)
        let revision = requestedRevision ?? record.editHistory.currentRevision
        guard revision > 0,
              let pointer = record.editHistory.edits.first(where: { $0.revision == revision }) else {
            throw PortablePackageError.invalidEditRevision("revision \(revision) is not present")
        }
        return pointer
    }

    private func validateLookReference(_ reference: PortablePackageLookReference) throws {
        guard reference.contentHash.count == 64,
              reference.contentHash.allSatisfy({ $0.isHexDigit }),
              reference.relativePath == "Looks/\(reference.contentHash).cube" else {
            throw PortablePackageError.invalidLookReference(reference.relativePath)
        }
    }

    private func assetRecordPath(for assetID: PortablePhotoAssetID) -> String {
        "Assets/\(PortableLibraryPackage.shard(for: assetID))/\(assetID.raw)/asset.json"
    }

    private func encodePackageJSON<T: Encodable>(_ value: T) throws -> Data {
        try PackageJSONCoder.encode(value)
    }
}

private extension PortablePackageEditRevision {
    static func decode(from data: Data) throws -> Self {
        try PackageJSONCoder.decode(Self.self, from: data)
    }
}
private extension Data {
    var containsDOCTYPE: Bool {
        range(of: Data("<!DOCTYPE".utf8)) != nil
    }
}
