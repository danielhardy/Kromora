import CryptoKit
import Foundation

/// One accepted edit that has not yet been acknowledged as a durable package revision.
///
/// The coordinator persists this record before it attempts the canonical save, so a process that
/// dies after the user accepted an edit (a finished gesture, a paste, a source switch) still has a
/// recoverable intent on the next launch instead of only the previously acknowledged revision.
/// The record is local recovery state: it lives under `Recovery/EditIntents` inside the package,
/// is excluded from verified portable copies like the rest of `Recovery/`, and is deleted only
/// after the edit commits (or after replay proves the operation is already applied, or after the
/// user explicitly discards unsaved edits).
///
/// `expectedBaseRevision` is the `PortablePackageEditHistoryPointers.currentRevision` the proposed
/// document was derived from. Replay may apply the intent only while the package is still at that
/// base; any other base is a conflict that retains the intent and preserves the newer revision.
/// `operationID` is stamped into the committed revision and its history pointer in the same
/// canonical transaction, which is what lets replay distinguish "applied, then crashed before
/// deleting the intent" from "never applied".
struct EditPersistenceIntent: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let operationID: UUID
    let assetID: PortablePhotoAssetID
    /// The editor-facing asset identity at enqueue time, kept for reporting a retained conflict.
    /// The portable identity above is the package key replay validates against.
    let editorAssetID: PhotoAssetID
    let expectedBaseRevision: UInt64
    let document: EditDocument
    let createdAt: Date
    /// SHA-256 of the canonical payload encoding (every field except this checksum), so a torn
    /// or tampered intent file is detected instead of replayed.
    let checksum: String

    init(
        operationID: UUID,
        assetID: PortablePhotoAssetID,
        editorAssetID: PhotoAssetID,
        expectedBaseRevision: UInt64,
        document: EditDocument,
        createdAt: Date = Date()
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.operationID = operationID
        self.assetID = assetID
        self.editorAssetID = editorAssetID
        self.expectedBaseRevision = expectedBaseRevision
        self.document = document
        self.createdAt = createdAt
        self.checksum = Self.computeChecksum(
            schemaVersion: Self.currentSchemaVersion,
            operationID: operationID,
            assetID: assetID,
            editorAssetID: editorAssetID,
            expectedBaseRevision: expectedBaseRevision,
            document: document,
            createdAt: createdAt
        )
    }

    /// Whether the stored checksum still matches the payload fields.
    var isIntact: Bool {
        checksum
            == Self.computeChecksum(
                schemaVersion: schemaVersion,
                operationID: operationID,
                assetID: assetID,
                editorAssetID: editorAssetID,
                expectedBaseRevision: expectedBaseRevision,
                document: document,
                createdAt: createdAt
            )
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let operationID: UUID
        let assetID: PortablePhotoAssetID
        let editorAssetID: PhotoAssetID
        let expectedBaseRevision: UInt64
        let document: EditDocument
        let createdAt: Date
    }

    private static func computeChecksum(
        schemaVersion: Int,
        operationID: UUID,
        assetID: PortablePhotoAssetID,
        editorAssetID: PhotoAssetID,
        expectedBaseRevision: UInt64,
        document: EditDocument,
        createdAt: Date
    ) -> String {
        let payload = Payload(
            schemaVersion: schemaVersion,
            operationID: operationID,
            assetID: assetID,
            editorAssetID: editorAssetID,
            expectedBaseRevision: expectedBaseRevision,
            document: document,
            createdAt: createdAt
        )
        guard let data = try? intentJSONEncoder.encode(payload) else { return "" }
        return SHA256.hash(data: data).hexString
    }

    static var intentJSONEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var intentJSONDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func encoded() throws -> Data {
        try Self.intentJSONEncoder.encode(self)
    }

    static func decoded(from data: Data) throws -> EditPersistenceIntent {
        try intentJSONDecoder.decode(EditPersistenceIntent.self, from: data)
    }
}

/// Why one persisted intent was retained instead of replayed.
struct EditIntentConflict: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// The package moved past the intent's expected base (or the asset has none), so applying
        /// it would overwrite a newer acknowledged revision.
        case conflictingBase(expected: UInt64, actual: UInt64)
        /// The intent's checksum does not match its payload; the file may be torn or altered.
        case checksumMismatch
        /// The intent uses a schema this build cannot replay. Retained for a newer build.
        case unsupportedSchema(found: Int)
        /// The target asset is not in the package (removed, or the package was replaced).
        case missingAsset
        /// The file could not be decoded at all. Retained rather than silently discarded.
        case malformed(String)
        /// Replay reached the save but the save failed (disk full, lease lost, …). The intent is
        /// retained so the next launch or retry can attempt the same operation again.
        case replayFailed(String)
    }

    let operationID: UUID?
    let assetID: PortablePhotoAssetID?
    let editorAssetID: PhotoAssetID?
    let reason: Reason
}

/// The outcome of replaying every persisted edit intent found in a package.
struct EditIntentReplayReport: Equatable, Sendable {
    /// Operations replayed and acknowledged by this recovery pass.
    var replayedOperationIDs: [UUID] = []
    /// Operations whose revision was already committed before the crash; only the obsolete intent
    /// file was removed.
    var alreadyAppliedOperationIDs: [UUID] = []
    /// Intents retained for a human-visible conflict; nothing was overwritten.
    var conflicts: [EditIntentConflict] = []

    var isClean: Bool { conflicts.isEmpty }
}

/// File-backed storage for edit persistence intents, one file per asset under
/// `Recovery/EditIntents`. Writes publish through a checked-sync temporary file (the same
/// `writeDurably` primitive the transaction journal uses) so an intent is either wholly durable
/// or absent; a failure (disk full, protection denied) throws and leaves any previous intent for
/// the asset untouched.
enum EditPersistenceIntents {
    static let directoryName = "Recovery/EditIntents"
    static let conflictsDirectoryName = "Recovery/EditIntents/Conflicts"

    static func directoryURL(in packageRoot: URL) -> URL {
        packageRoot.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The intent file for one asset. The filename is the asset identity's digest so arbitrary
    /// legacy identity strings can never become a path.
    static func fileURL(for assetID: PortablePhotoAssetID, in packageRoot: URL) -> URL {
        let digest = SHA256.hash(data: Data(assetID.raw.utf8)).hexString
        return directoryURL(in: packageRoot).appendingPathComponent("\(digest).json")
    }

    static func persist(_ intent: EditPersistenceIntent, in packageRoot: URL) throws {
        let existingURL = fileURL(for: intent.assetID, in: packageRoot)
        if let existingData = try? Data(contentsOf: existingURL),
            let existing = try? EditPersistenceIntent.decoded(from: existingData),
            existing.operationID != intent.operationID
        {
            try quarantine(existing, in: packageRoot)
        }
        let directory = directoryURL(in: packageRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writeDurably(try intent.encoded(), to: existingURL)
    }

    /// Moves a retained conflict out of the per-asset slot so a later operation cannot replace it.
    static func quarantine(_ intent: EditPersistenceIntent, in packageRoot: URL) throws {
        let source = fileURL(for: intent.assetID, in: packageRoot)
        let directory = packageRoot.appendingPathComponent(conflictsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("\(intent.operationID.uuidString).json")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try FileManager.default.moveItem(at: source, to: destination)
        try fullSyncDirectory(directory)
        try fullSyncDirectory(source.deletingLastPathComponent())
    }

    /// Every decodable intent file in the package, sorted by creation time so replay order is
    /// deterministic. Undecodable files surface as malformed conflicts rather than being skipped.
    static func readAll(in packageRoot: URL) -> (
        intents: [EditPersistenceIntent], malformed: [EditIntentConflict]
    ) {
        let directory = directoryURL(in: packageRoot)
        guard
            let names = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )
        else { return ([], []) }
        var intents: [EditPersistenceIntent] = []
        var malformed: [EditIntentConflict] = []
        let conflictDirectory = packageRoot.appendingPathComponent(
            conflictsDirectoryName, isDirectory: true)
        let conflictNames = (try? FileManager.default.contentsOfDirectory(
            at: conflictDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in (names + conflictNames) where url.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: url)
                intents.append(try EditPersistenceIntent.decoded(from: data))
            } catch {
                malformed.append(
                    EditIntentConflict(
                        operationID: nil, assetID: nil, editorAssetID: nil,
                        reason: .malformed(error.localizedDescription)))
            }
        }
        intents.sort { $0.createdAt < $1.createdAt }
        return (intents, malformed)
    }

    /// Durably removes one asset's intent file (after acknowledgement, replay, or an explicit
    /// discard). Removing an absent file is a no-op; the directory sync makes the removal itself
    /// durable so a crash cannot resurrect an acknowledged intent.
    static func remove(for assetID: PortablePhotoAssetID, in packageRoot: URL) throws {
        let url = fileURL(for: assetID, in: packageRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
        try fullSyncDirectory(url.deletingLastPathComponent())
    }
}
