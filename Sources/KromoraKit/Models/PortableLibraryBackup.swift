import CryptoKit
import Darwin
import Foundation

/// One canonical file in a package snapshot inventory: its package-relative path, exact byte
/// count and lowercase SHA-256 hex digest. Inventories are sorted by path so their equality is
/// also the byte-level checkpoint comparison.
struct PortableLibrarySnapshotFile: Codable, Equatable, Sendable {
    let relativePath: String
    let byteCount: UInt64
    let checksum: String
}

/// The identity of one verified point-in-time snapshot: the logical library it came from and
/// the canonical checkpoint digest over its exact bytes. The checkpoint is version 1: SHA-256
/// over length-framed logical ID, then each inventoried file's path, byte count and digest in
/// path order. Transport metadata, instance identity, dates and caches are outside the digest,
/// so two copies of the same bytes checkpoint identically on any device.
struct PortableLibrarySnapshotIdentity: Codable, Equatable, Sendable {
    let libraryID: UUID
    let checkpointDigest: String
    let fileCount: Int
    let totalBytes: UInt64
}

/// How an incoming snapshot relates to one local instance. Equality and ancestry are proven by
/// verified content only; a recorded common base is the last checkpoint both sides were once
/// verified to share, never a claimed lineage.
enum PortableLibrarySnapshotRelation: Equatable, Sendable {
    /// Different logical libraries; the snapshots say nothing about each other.
    case differentLibrary
    /// Byte-identical canonical content.
    case identical
    /// Exactly one side still equals the trusted common base; the other side changed from it.
    case changedFromCommonBase
    /// Both sides differ from the trusted common base, each in its own way.
    case bothChangedFromCommonBase
    /// Content differs and no trustworthy common base is recorded. Treat as potentially
    /// divergent: keep both, never merge, replace or delete either automatically.
    case noCommonBaseline
    /// The local instance could not be verified, so no relation is claimed.
    case unverifiable

    /// Pure digest comparison. `commonBaseDigest` is the last verified common checkpoint, or
    /// nil when none is known.
    static func evaluate(
        candidateDigest: String, localDigest: String, commonBaseDigest: String?
    ) -> PortableLibrarySnapshotRelation {
        if candidateDigest == localDigest { return .identical }
        guard let commonBaseDigest else { return .noCommonBaseline }
        let candidateIsBase = candidateDigest == commonBaseDigest
        let localIsBase = localDigest == commonBaseDigest
        if candidateIsBase != localIsBase { return .changedFromCommonBase }
        // Neither side equals the base (equality with each other was handled above).
        return .bothChangedFromCommonBase
    }

    /// Full comparison of two verified snapshot identities against a recorded common base.
    static func evaluate(
        candidate: PortableLibrarySnapshotIdentity,
        local: PortableLibrarySnapshotIdentity,
        commonBaseDigest: String?
    ) -> PortableLibrarySnapshotRelation {
        guard candidate.libraryID == local.libraryID else { return .differentLibrary }
        return evaluate(
            candidateDigest: candidate.checkpointDigest,
            localDigest: local.checkpointDigest,
            commonBaseDigest: commonBaseDigest)
    }
}

/// The relation of an incoming snapshot to one registered local instance.
struct PortableLibrarySnapshotInstanceComparison: Equatable, Sendable {
    let instanceID: UUID
    let relation: PortableLibrarySnapshotRelation
}

/// Options for a verified package snapshot. `Derived/` and every other rebuildable projection
/// are always omitted; there is no option to include them.
struct PortableLibraryBackupOptions: Equatable, Sendable {
    var chunkSize: Int
    var copyMode: PortablePackageFileCopyMode
    var faultInjector: PortablePackageFaultInjector?

    init(
        chunkSize: Int = 1_048_576,
        copyMode: PortablePackageFileCopyMode = .automatic,
        faultInjector: PortablePackageFaultInjector? = nil
    ) {
        self.chunkSize = max(1, chunkSize)
        self.copyMode = copyMode
        self.faultInjector = faultInjector
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunkSize == rhs.chunkSize && lhs.copyMode == rhs.copyMode
    }
}

struct PortableLibraryBackupProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case snapshot, copying, verifying, publishing }

    let phase: Phase
    let relativePath: String?
    let completedFiles: Int
    let totalFiles: Int
    let copiedBytes: UInt64
    let totalBytes: UInt64
}

struct PortableLibraryBackupResult: Equatable, Sendable {
    let destinationURL: URL
    let sourceLibraryID: UUID
    let snapshotID: UUID
    let checkpointDigest: String
    let fileCount: Int
    let totalBytes: UInt64
    let liveAssetCount: Int
    let editRevisionCount: Int
}

enum PortableLibraryBackupError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case invalidDestination(String)
    case destinationExists(String)
    case sourceIsNotPackage
    case incompatibleSource(String)
    /// Another writer holds the package, or ownership cannot be established conclusively.
    /// A snapshot never bypasses a live writer; it refuses instead.
    case sourceBusy(String)
    /// Transaction journals or staging survived recovery, so no clean acknowledged
    /// checkpoint exists to capture.
    case dirtyStaging(String)
    case sourceChanged(path: String)
    case missingCanonicalComponent(String)
    case invalidPackage(path: String, message: String)
    /// A referenced (non-embedded) original is not package bytes and cannot travel in a
    /// portable snapshot. The snapshot fails closed rather than copying a dangling record.
    case referencedSourceUnsupported(assetID: String)
    case unsupportedEntry(String)
    case checksumMismatch(path: String, expected: String, actual: String)
    case byteCountMismatch(path: String, expected: UInt64, actual: UInt64)
    /// Owned snapshot staging at the deterministic staging path is not recognizably ours;
    /// it is never deleted or overwritten.
    case stagingConflict(String)

    var description: String {
        switch self {
        case .invalidDestination(let message): return "Invalid snapshot destination: \(message)"
        case .destinationExists(let path):
            return
                "A package already exists at '\(path)'; snapshot destinations are never overwritten"
        case .sourceIsNotPackage: return "The source is not a valid Kromora library package"
        case .incompatibleSource(let message): return message
        case .sourceBusy(let message):
            return
                "The library is being written by another session, so a consistent snapshot cannot be taken yet: \(message)"
        case .dirtyStaging(let message):
            return
                "The library has unresolved recovery state, so no consistent snapshot can be taken: \(message)"
        case .sourceChanged(let path):
            return
                "The library changed while its snapshot was being captured ('\(path)'); no snapshot was published"
        case .missingCanonicalComponent(let path):
            return "Missing canonical package component '\(path)'"
        case .invalidPackage(let path, let message):
            return "Package validation failed at '\(path)': \(message)"
        case .referencedSourceUnsupported(let assetID):
            return
                "The library contains a referenced original (\(assetID)) that is not stored in the package, so it cannot be captured in a portable snapshot"
        case .unsupportedEntry(let path):
            return
                "The package contains an unsupported entry at '\(path)' (link, hard link or special file)"
        case .checksumMismatch(let path, let expected, let actual):
            return "Checksum mismatch for '\(path)': expected \(expected), got \(actual)"
        case .byteCountMismatch(let path, let expected, let actual):
            return "Byte-count mismatch for '\(path)': expected \(expected), got \(actual)"
        case .stagingConflict(let path):
            return
                "Snapshot staging at '\(path)' belongs to another operation and was left untouched"
        }
    }

    var errorDescription: String? { description }
}

/// The result of the production semantic validation gate shared by snapshot capture and
/// restore: the package opened under admission, every live and retained-trash record graph
/// verified against its files, and no orphan canonical record or corrupt Look blob remains.
struct PortablePackageSnapshotValidation: Equatable, Sendable {
    let libraryID: UUID
    let liveAssetCount: Int
    let tombstoneCount: Int
    /// Durable revisions reachable from live and retained-trash records.
    let editRevisionCount: Int
}

/// Shared canonical-inventory, streaming-copy and semantic-validation machinery for verified
/// package snapshots (`PortableLibraryBackup`) and verified restores
/// (`PortableLibraryRestore`). The inventory is the exact canonical byte set: manifest, all
/// membership shards, asset records and embedded originals, edit revisions and XMP sidecars,
/// Look blobs, and everything under `Recovery/Quarantine/` (retained trash and diagnostic
/// packets). Disposable projections (`Derived/`, indexes, caches), the writer lock and all
/// transient recovery state (`Recovery/Transactions/`, `Recovery/Staging/`) are excluded.
enum PortablePackageSnapshotCopy {
    static let canonicalRoots = [
        "manifest.json", "Catalog/LibraryID", "Catalog/Membership", "Assets", "Looks",
        "Recovery/Quarantine",
    ]
    static let transientRoots = ["Recovery/Transactions", "Recovery/Staging"]

    // MARK: - Clean recovery state

    /// Refuses when transaction journals or staging remain. Callers run transaction recovery
    /// first; anything left afterwards is state no completed recovery produced, and a snapshot
    /// taken over it could mix checkpoints.
    static func ensureCleanRecoveryState(at root: URL) throws {
        for directory in transientRoots {
            let url = root.appendingPathComponent(directory)
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }
            guard isDirectory.boolValue else {
                throw PortableLibraryBackupError.dirtyStaging("\(directory) is not a directory")
            }
            let contents = try FileManager.default.contentsOfDirectory(
                atPath: url.path)
            if !contents.isEmpty {
                throw PortableLibraryBackupError.dirtyStaging(
                    "\(directory) is not empty after recovery")
            }
        }
    }

    // MARK: - Inventory and checkpoint

    /// Hashes every canonical regular file under `root`, in path order. Symlinks, hard links
    /// and special files anywhere in the canonical tree fail closed: a portable copy must be
    /// independent bytes, never a shared or redirected alias.
    static func inventory(
        at root: URL, chunkSize: Int,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [PortableLibrarySnapshotFile] {
        let fm = FileManager.default
        var files: [PortableLibrarySnapshotFile] = []
        func walk(_ relative: String) throws {
            let url = try safeURL(relative, under: root)
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .linkCountKey,
            ])
            if values.isSymbolicLink == true {
                throw PortableLibraryBackupError.unsupportedEntry(relative)
            }
            guard values.isRegularFile == true else {
                throw PortableLibraryBackupError.unsupportedEntry(relative)
            }
            if let linkCount = values.linkCount, linkCount > 1 {
                throw PortableLibraryBackupError.unsupportedEntry(relative)
            }
            let digest = try hashFile(at: url, chunkSize: chunkSize, isCancelled: isCancelled)
            files.append(
                PortableLibrarySnapshotFile(
                    relativePath: relative, byteCount: digest.byteCount, checksum: digest.checksum))
        }
        func descend(_ relative: String) throws {
            let url = root.appendingPathComponent(relative)
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw PortableLibraryBackupError.unsupportedEntry(relative)
            }
            for name in try fm.contentsOfDirectory(atPath: url.path) {
                let child = relative + "/" + name
                let childValues = try root.appendingPathComponent(child)
                    .resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if childValues.isSymbolicLink == true {
                    throw PortableLibraryBackupError.unsupportedEntry(child)
                }
                if childValues.isDirectory == true {
                    try descend(child)
                } else {
                    try walk(child)
                }
            }
        }
        for path in canonicalRoots {
            let url = root.appendingPathComponent(path)
            guard fm.fileExists(atPath: url.path) else { continue }
            var isDirectory = ObjCBool(false)
            _ = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                try descend(path)
            } else {
                try walk(path)
            }
        }
        files.sort { $0.relativePath < $1.relativePath }
        return files
    }

    /// The version-1 checkpoint: SHA-256 over the length-framed logical ID and each file's
    /// framed path, byte count and digest. Length framing binds every field boundary, so no
    /// concatenation of fields can alias another inventory.
    static func checkpoint(libraryID: UUID, files: [PortableLibrarySnapshotFile]) -> String {
        var hasher = SHA256()
        func frame(_ data: Data) {
            var header = UInt64(data.count).bigEndian
            hasher.update(data: Data(bytes: &header, count: MemoryLayout<UInt64>.size))
            hasher.update(data: data)
        }
        frame(Data(libraryID.uuidString.lowercased().utf8))
        for file in files {
            frame(Data(file.relativePath.utf8))
            var size = file.byteCount.bigEndian
            hasher.update(data: Data(bytes: &size, count: MemoryLayout<UInt64>.size))
            frame(Data(file.checksum.utf8))
        }
        return hasher.finalize().hexString
    }

    static func identity(
        libraryID: UUID, files: [PortableLibrarySnapshotFile]
    ) -> PortableLibrarySnapshotIdentity {
        PortableLibrarySnapshotIdentity(
            libraryID: libraryID,
            checkpointDigest: checkpoint(libraryID: libraryID, files: files),
            fileCount: files.count,
            totalBytes: files.reduce(0) { $0 + $1.byteCount })
    }

    /// The first path at which two inventories disagree, for actionable source-changed errors.
    static func firstDifference(
        between lhs: [PortableLibrarySnapshotFile], and rhs: [PortableLibrarySnapshotFile]
    ) -> String {
        for (left, right) in zip(lhs, rhs) where left != right {
            return left.relativePath
        }
        if lhs.count != rhs.count {
            return (lhs.count > rhs.count ? lhs[rhs.count] : rhs[lhs.count]).relativePath
        }
        return "manifest.json"
    }

    // MARK: - Copying

    /// Copies every inventoried file from `source` to `destination`, streaming in bounded
    /// chunks (or one APFS clone per file in `.automatic` mode), hashing the copy as it is
    /// written and comparing against the inventory entry. Each written file is synced before
    /// the next begins. A byte or hash mismatch means the source moved under the copy and is
    /// reported as `sourceChanged`; the caller owns staging cleanup.
    static func copyInventory(
        from source: URL, to destination: URL, files: [PortableLibrarySnapshotFile],
        options: PortableLibraryBackupOptions,
        isCancelled: @Sendable () -> Bool,
        progress: @Sendable (PortableLibraryBackupProgress) -> Void
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        // An empty canonical tree still carries its Assets directory in a portable package.
        try fm.createDirectory(
            at: destination.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        let totalBytes = files.reduce(UInt64(0)) { $0 + $1.byteCount }
        var copiedBytes: UInt64 = 0
        for (index, file) in files.enumerated() {
            try checkCancellation(isCancelled)
            let sourceURL = try safeURL(file.relativePath, under: source)
            let destinationURL = try safeURL(file.relativePath, under: destination)
            try fm.createDirectory(
                at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try options.faultInjector?.check(.diskFull)
            if options.copyMode == .automatic, clone(from: sourceURL, to: destinationURL) {
                do {
                    try verify(
                        file, at: destinationURL, chunkSize: options.chunkSize,
                        isCancelled: isCancelled)
                } catch PortableLibraryBackupError.byteCountMismatch(let path, _, _),
                    PortableLibraryBackupError.checksumMismatch(let path, _, _)
                {
                    // A clone is taken at one instant; disagreement with the pre-copy
                    // inventory means the source moved between inventory and clone.
                    throw PortableLibraryBackupError.sourceChanged(path: path)
                }
            } else {
                try copyFile(
                    from: sourceURL, to: destinationURL, expected: file,
                    chunkSize: options.chunkSize, isCancelled: isCancelled)
            }
            try options.faultInjector?.check(.stage)
            copiedBytes += file.byteCount
            progress(
                PortableLibraryBackupProgress(
                    phase: .copying, relativePath: file.relativePath,
                    completedFiles: index + 1, totalFiles: files.count,
                    copiedBytes: copiedBytes, totalBytes: totalBytes))
        }
    }

    private static func clone(from source: URL, to destination: URL) -> Bool {
        guard
            let sourceVolume = try? source.resourceValues(forKeys: [.volumeIdentifierKey])
                .volumeIdentifier,
            let destinationVolume = try? destination.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
            String(describing: sourceVolume) == String(describing: destinationVolume)
        else { return false }
        try? FileManager.default.removeItem(at: destination)
        return clonefile(source.path, destination.path, 0) == 0
    }

    private static func copyFile(
        from source: URL, to destination: URL, expected: PortableLibrarySnapshotFile,
        chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw PortableLibraryBackupError.invalidPackage(
                path: expected.relativePath, message: "could not create the staged copy")
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        var hasher = SHA256()
        var count: UInt64 = 0
        do {
            while true {
                try checkCancellation(isCancelled)
                let chunk = try input.read(upToCount: max(1, chunkSize)) ?? Data()
                if chunk.isEmpty { break }
                try output.write(contentsOf: chunk)
                hasher.update(data: chunk)
                count += UInt64(chunk.count)
            }
            try fullSync(output.fileDescriptor)
        } catch {
            try? input.close()
            try? output.close()
            try? fm.removeItem(at: destination)
            throw error
        }
        try input.close()
        try output.close()
        guard count == expected.byteCount, hasher.finalize().hexString == expected.checksum else {
            throw PortableLibraryBackupError.sourceChanged(path: expected.relativePath)
        }
    }

    /// Re-hashes one staged file and compares it with its inventory entry.
    static func verify(
        _ expected: PortableLibrarySnapshotFile, at url: URL, chunkSize: Int,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws {
        let digest = try hashFile(at: url, chunkSize: chunkSize, isCancelled: isCancelled)
        guard digest.byteCount == expected.byteCount else {
            throw PortableLibraryBackupError.byteCountMismatch(
                path: expected.relativePath, expected: expected.byteCount, actual: digest.byteCount)
        }
        guard digest.checksum == expected.checksum else {
            throw PortableLibraryBackupError.checksumMismatch(
                path: expected.relativePath, expected: expected.checksum, actual: digest.checksum)
        }
    }

    static func hashFile(
        at url: URL, chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws -> (byteCount: UInt64, checksum: String) {
        let input = try FileHandle(forReadingFrom: url)
        var hasher = SHA256()
        var count: UInt64 = 0
        do {
            while true {
                try checkCancellation(isCancelled)
                let data = try input.read(upToCount: max(1, chunkSize)) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
                count += UInt64(data.count)
            }
            try input.close()
        } catch {
            try? input.close()
            throw error
        }
        return (count, hasher.finalize().hexString)
    }

    static func checkCancellation(_ isCancelled: @Sendable () -> Bool) throws {
        if isCancelled() || Task.isCancelled { throw CancellationError() }
    }

    static func safeURL(_ relativePath: String, under root: URL) throws -> URL {
        do {
            return try PackagePath(relativePath).url(in: root)
        } catch {
            throw PortableLibraryBackupError.invalidPackage(
                path: relativePath, message: "unsafe package-relative path")
        }
    }

    /// Syncs every directory of a staged tree so a published rename never points at entries
    /// that only exist in cache. Directory sync runs deepest-first.
    static func syncDirectories(at root: URL) throws {
        var directories: [URL] = []
        if let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])
        {
            for case let url as URL in enumerator {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    directories.append(url)
                }
            }
        }
        for directory in directories.sorted(by: { $0.path.count > $1.path.count }) {
            try fullSyncDirectory(directory)
        }
        try fullSyncDirectory(root)
    }
}

// MARK: - Semantic validation

extension PortablePackageSnapshotCopy {
    /// The production semantic gate a snapshot source and a staged candidate must both pass
    /// before any rename publishes them. The package must open under admission with every
    /// membership shard readable; each live record's embedded original must hash to its
    /// recorded source fingerprint; every durable revision must decode with its XMP sidecar
    /// in agreement and every referenced Look blob must match its content hash; retained
    /// trash (tombstones with a quarantine record) is verified through its remapped
    /// quarantine paths, while a reclaimed tombstone legitimately has no record left to
    /// verify. Orphaned asset records and corrupt content-addressed Look names fail closed.
    /// Referenced (non-embedded) originals fail closed: their bytes are not package bytes.
    static func validateCanonicalReferences(
        at root: URL, chunkSize: Int,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> PortablePackageSnapshotValidation {
        let package: PortableLibraryPackage
        do {
            package = try PortableLibraryPackage.open(at: root)
        } catch let error as PortablePackageError {
            if case .incompatiblePackage = error {
                throw PortableLibraryBackupError.incompatibleSource(String(describing: error))
            }
            throw PortableLibraryBackupError.invalidPackage(
                path: "manifest.json", message: String(describing: error))
        }

        var seenAssetIDs = Set<PortablePhotoAssetID>()
        var referencedRecordPaths = Set<String>()
        var liveCount = 0
        var tombstoneCount = 0
        var revisionCount = 0
        for shardName in PortableLibraryPackage.allShards {
            try checkCancellation(isCancelled)
            let shard: PortablePackageMembershipShard
            do {
                shard = try package.readMembershipShard(shardName)
            } catch {
                throw PortableLibraryBackupError.invalidPackage(
                    path: "Catalog/Membership/\(shardName).json",
                    message: String(describing: error))
            }
            for entry in shard.entries {
                guard seenAssetIDs.insert(entry.assetID).inserted else {
                    throw PortableLibraryBackupError.invalidPackage(
                        path: entry.recordPath,
                        message: "asset \(entry.assetID.raw) appears more than once in membership")
                }
                if entry.isTombstone {
                    tombstoneCount += 1
                    let tombstone = try validateTombstone(
                        entry, package: package, root: root, chunkSize: chunkSize,
                        isCancelled: isCancelled)
                    revisionCount += tombstone.revisionCount
                    if tombstone.hasActiveRecord {
                        referencedRecordPaths.insert(entry.recordPath)
                    }
                } else {
                    liveCount += 1
                    referencedRecordPaths.insert(entry.recordPath)
                    revisionCount += try validateRecord(
                        entry.assetID, package: package, root: root,
                        loadRecord: { try package.readAssetRecord(for: entry.assetID) },
                        remap: { $0 }, chunkSize: chunkSize, isCancelled: isCancelled)
                }
            }
        }
        try validateNoOrphanedRecords(at: root, referenced: referencedRecordPaths)
        try validateLooks(at: root, chunkSize: chunkSize, isCancelled: isCancelled)
        return PortablePackageSnapshotValidation(
            libraryID: package.manifest.libraryID, liveAssetCount: liveCount,
            tombstoneCount: tombstoneCount, editRevisionCount: revisionCount)
    }

    /// Validates one asset record graph. `remap` translates the record's stored `Assets/...`
    /// locators; it is the identity for live records and the quarantine prefix swap for
    /// retained trash, whose stored bytes never change. Returns the revision count.
    private static func validateRecord(
        _ assetID: PortablePhotoAssetID, package: PortableLibraryPackage, root: URL,
        loadRecord: () throws -> PortablePackageAssetRecord,
        remap: @Sendable (String) -> String,
        chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws -> Int {
        let record: PortablePackageAssetRecord
        do {
            record = try loadRecord()
        } catch {
            throw PortableLibraryBackupError.invalidPackage(
                path:
                    "Assets/\(PortableLibraryPackage.shard(for: assetID))/\(assetID.raw)/asset.json",
                message: String(describing: error))
        }
        guard record.identity.assetID == assetID else {
            throw PortableLibraryBackupError.invalidPackage(
                path: "asset.json", message: "record identity does not match asset \(assetID.raw)")
        }
        guard record.source.storage == .embedded else {
            throw PortableLibraryBackupError.referencedSourceUnsupported(assetID: assetID.raw)
        }
        guard record.currentRevision == record.editHistory.currentRevision else {
            throw PortableLibraryBackupError.invalidPackage(
                path: "asset.json", message: "current revision pointers disagree for \(assetID.raw)"
            )
        }
        if let relativePath = record.source.relativePath {
            try validateHashedFile(
                at: safeURL(remap(relativePath), under: root), path: remap(relativePath),
                expectedCount: nil,
                expectedChecksum: record.identity.sourceFingerprint.contentHash,
                chunkSize: chunkSize, isCancelled: isCancelled)
        }
        var revisions = Set<UInt64>()
        for pointer in record.editHistory.edits {
            guard revisions.insert(pointer.revision).inserted else {
                throw PortableLibraryBackupError.invalidPackage(
                    path: pointer.relativePath,
                    message: "duplicate revision \(pointer.revision) for \(assetID.raw)")
            }
            let native = try validateRevision(
                pointer: pointer, assetID: assetID, package: package, root: root,
                record: record, remap: remap, chunkSize: chunkSize, isCancelled: isCancelled)
            for reference in native.lookReferences {
                try validateLookReference(
                    reference, root: root, chunkSize: chunkSize, isCancelled: isCancelled)
            }
        }
        return revisions.count
    }

    private static func validateRevision(
        pointer: PortablePackageEditPointer, assetID: PortablePhotoAssetID,
        package: PortableLibraryPackage, root: URL, record: PortablePackageAssetRecord,
        remap: @Sendable (String) -> String,
        chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws -> PortablePackageEditRevision {
        guard let xmpRelativePath = pointer.xmpRelativePath else {
            throw PortableLibraryBackupError.invalidPackage(
                path: pointer.relativePath, message: "edit revision has no XMP sidecar pointer")
        }
        if remap(pointer.relativePath) == pointer.relativePath {
            // Live record: the package readers enforce envelope admission and XMP agreement.
            do {
                let sidecar = try package.readEditSidecar(
                    for: assetID, revision: pointer.revision, record: record)
                return sidecar.native
            } catch let error as PortableLibraryBackupError {
                throw error
            } catch {
                throw PortableLibraryBackupError.invalidPackage(
                    path: pointer.relativePath, message: String(describing: error))
            }
        }
        // Quarantined record: stored locators point at the pre-trash asset directory, so the
        // same decoders run against the remapped quarantine paths and the stored bytes are
        // compared, never rewritten.
        let nativePath = remap(pointer.relativePath)
        let xmpPath = remap(xmpRelativePath)
        do {
            let native = try PackageJSONCoder.decode(
                PortablePackageEditRevision.self,
                from: Data(contentsOf: safeURL(nativePath, under: root)))
            guard native.schemaVersion >= 1,
                native.schemaVersion <= PortablePackageEditRevision.currentSchemaVersion,
                native.assetID == assetID, native.revision == pointer.revision
            else {
                throw PortableLibraryBackupError.invalidPackage(
                    path: nativePath, message: "edit revision envelope does not match its pointer")
            }
            let xmp = try PortablePackageXMPCodec.decode(
                Data(contentsOf: safeURL(xmpPath, under: root)))
            guard xmp.assetID == assetID, xmp.revision == pointer.revision,
                xmp.document == native.document
            else {
                throw PortableLibraryBackupError.invalidPackage(
                    path: xmpPath, message: "XMP sidecar does not match the native revision")
            }
            return native
        } catch let error as PortableLibraryBackupError {
            throw error
        } catch {
            throw PortableLibraryBackupError.invalidPackage(
                path: nativePath, message: String(describing: error))
        }
    }

    /// Validates a tombstone, returning its revision count and whether an active record
    /// backs it (referenced trash
    /// keeps its record at the active path); quarantined and reclaimed tombstones report no
    /// active record. A quarantine directory without its record is corruption, not reclaim.
    private static func validateTombstone(
        _ entry: PortablePackageMembershipEntry, package: PortableLibraryPackage, root: URL,
        chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws -> (revisionCount: Int, hasActiveRecord: Bool) {
        let fm = FileManager.default
        let assetID = entry.assetID
        let activeRecordURL = root.appendingPathComponent(entry.recordPath)
        if fm.fileExists(atPath: activeRecordURL.path) {
            let count = try validateRecord(
                assetID, package: package, root: root,
                loadRecord: { try package.readAssetRecord(for: assetID) },
                remap: { $0 }, chunkSize: chunkSize, isCancelled: isCancelled)
            return (count, true)
        }
        let quarantinePath = "Recovery/Quarantine/\(assetID.raw)"
        let quarantineRecordPath = "\(quarantinePath)/asset.json"
        let quarantineURL = root.appendingPathComponent(quarantinePath)
        if fm.fileExists(atPath: root.appendingPathComponent(quarantineRecordPath).path) {
            let activePrefix =
                "Assets/\(PortableLibraryPackage.shard(for: assetID))/\(assetID.raw)/"
            let count = try validateRecord(
                assetID, package: package, root: root,
                loadRecord: { try package.readAssetRecord(atRelativePath: quarantineRecordPath) },
                remap: { path in
                    path.hasPrefix(activePrefix)
                        ? quarantinePath + "/" + String(path.dropFirst(activePrefix.count))
                        : path
                },
                chunkSize: chunkSize, isCancelled: isCancelled)
            return (count, false)
        }
        if fm.fileExists(atPath: quarantineURL.path) {
            throw PortableLibraryBackupError.missingCanonicalComponent(quarantineRecordPath)
        }
        // Reclaimed: the quarantine directory was permanently removed by confirmed reclaim, so
        // only the membership tombstone remains. Its remaining bytes are inventoried exactly;
        // the (unprovable) distinction from a lost directory is reclaim's own audit problem.
        return (0, false)
    }

    private static func validateHashedFile(
        at url: URL, path: String, expectedCount: UInt64?, expectedChecksum: String,
        chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PortableLibraryBackupError.missingCanonicalComponent(path)
        }
        let digest = try hashFile(at: url, chunkSize: chunkSize, isCancelled: isCancelled)
        if let expectedCount, digest.byteCount != expectedCount {
            throw PortableLibraryBackupError.byteCountMismatch(
                path: path, expected: expectedCount, actual: digest.byteCount)
        }
        guard digest.checksum == expectedChecksum else {
            throw PortableLibraryBackupError.checksumMismatch(
                path: path, expected: expectedChecksum, actual: digest.checksum)
        }
    }

    private static func validateLookReference(
        _ reference: PortablePackageLookReference, root: URL, chunkSize: Int,
        isCancelled: @Sendable () -> Bool
    ) throws {
        guard reference.contentHash.count == 64,
            reference.contentHash.allSatisfy({ $0.isHexDigit }),
            reference.relativePath == "Looks/\(reference.contentHash).cube"
        else {
            throw PortableLibraryBackupError.invalidPackage(
                path: reference.relativePath, message: "malformed Look reference")
        }
        try validateHashedFile(
            at: safeURL(reference.relativePath, under: root), path: reference.relativePath,
            expectedCount: reference.byteCount, expectedChecksum: reference.contentHash,
            chunkSize: chunkSize, isCancelled: isCancelled)
    }

    private static func validateNoOrphanedRecords(at root: URL, referenced: Set<String>) throws {
        guard
            let enumerator = FileManager.default.enumerator(
                at: root.appendingPathComponent("Assets"),
                includingPropertiesForKeys: [.isRegularFileKey])
        else { return }
        for case let url as URL in enumerator {
            guard url.lastPathComponent == "asset.json" else { continue }
            let relative = relativePath(from: root, to: url)
            guard !referenced.contains(relative) else { continue }
            throw PortableLibraryBackupError.invalidPackage(
                path: relative, message: "asset record is not reachable from membership")
        }
    }

    /// Every file directly under `Looks/` must be a content-addressed blob whose name is the
    /// hash of its bytes; an unreferenced blob still fails when its name lies about its bytes.
    private static func validateLooks(
        at root: URL, chunkSize: Int, isCancelled: @Sendable () -> Bool
    ) throws {
        let looksURL = root.appendingPathComponent("Looks")
        guard FileManager.default.fileExists(atPath: looksURL.path) else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: looksURL.path) {
            try checkCancellation(isCancelled)
            let path = "Looks/" + name
            let stem = String(name.dropLast(5))
            guard name.hasSuffix(".cube"), stem.count == 64,
                stem.allSatisfy({ $0.isHexDigit })
            else {
                throw PortableLibraryBackupError.invalidPackage(
                    path: path, message: "unexpected file in the Looks directory")
            }
            try validateHashedFile(
                at: safeURL(path, under: root), path: path, expectedCount: nil,
                expectedChecksum: stem.lowercased(),
                chunkSize: chunkSize, isCancelled: isCancelled)
        }
    }

    static func relativePath(from root: URL, to url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return String(url.standardizedFileURL.path.dropFirst(prefix.count))
    }
}

/// Captures a consistent, verified point-in-time copy of a package's canonical bytes.
///
/// The capture runs under the package writer lease: a live session or writer is refused
/// (`sourceBusy`), never bypassed, because a mixed-checkpoint copy would look verified while
/// describing no state that ever existed. Journals are recovered under the lease, then the
/// transaction/staging area must be clean, the source graph must validate, and the canonical
/// inventory is hashed. Bytes are copied in bounded chunks into private sibling staging,
/// hash-verified per file, semantically re-validated, and the source is re-inventoried to
/// prove it did not move during capture. Only then is staging published by rename to a
/// destination that did not exist before; an interrupted capture leaves the owned staging
/// directory (marked with this operation's identity) for inspection and removes it on the
/// next capture to the same destination, but never publishes it.
struct PortableLibraryBackup {
    static let stagingMarkerName = ".kromora-snapshot-staging"

    private struct StagingMarker: Codable, Equatable, Sendable {
        let version: Int
        let sourceLibraryID: UUID
        let destinationName: String
    }

    /// Flushes pending edits through the caller's closure before the lease is taken, so the
    /// snapshot covers every acknowledged edit the caller asked to protect. The closure must
    /// throw (or the async variants' flush must fail) when acknowledged state is not durable.
    @discardableResult
    static func run(
        package: PortableLibraryPackage,
        to destinationURL: URL,
        options: PortableLibraryBackupOptions = .init(),
        flushPendingEdits: (() throws -> Void)? = nil,
        isCancelled: @Sendable () -> Bool = { false },
        progress: @Sendable (PortableLibraryBackupProgress) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> PortableLibraryBackupResult {
        try flushPendingEdits?()

        let sourceRoot = package.rootURL.standardizedFileURL
        let destination = destinationURL.standardizedFileURL
        try validateDestination(destination, sourceRoot: sourceRoot)

        let lease: PortablePackageLease
        do {
            lease = try PortablePackageLease.acquire(at: sourceRoot)
        } catch let error as PortablePackageLeaseError {
            throw PortableLibraryBackupError.sourceBusy(String(describing: error))
        }
        defer { try? lease.release() }
        // Renew at file boundaries so a large capture cannot outlive the heartbeat lease and
        // lose ownership mid-copy; a lost lease aborts the capture before publication.
        try lease.renew(now: now())

        do {
            _ = try PortablePackageTransaction.recover(at: sourceRoot)
        } catch {
            throw PortableLibraryBackupError.dirtyStaging(String(describing: error))
        }
        return try capture(
            package: package, sourceRoot: sourceRoot, destination: destination, lease: lease,
            options: options, isCancelled: isCancelled, progress: progress, now: now)
    }

    /// Snapshots a package whose writer lease the caller already owns, such as an open session,
    /// instead of acquiring a second one. Every fenced package writer takes
    /// `lease.withWriterMutationLock`, so holding it for the whole capture excludes them.
    /// Transaction recovery is deliberately not run: it would roll back a live session's own
    /// journals, so any journal or staging left is reported as `dirtyStaging` and the caller
    /// retries. Unfenced writers, for example an import in flight, are still caught by the
    /// before/after inventory comparison and fail as `sourceChanged`.
    @discardableResult
    static func run(
        package: PortableLibraryPackage,
        holding lease: PortablePackageLease,
        to destinationURL: URL,
        options: PortableLibraryBackupOptions = .init(),
        isCancelled: @Sendable () -> Bool = { false },
        progress: @Sendable (PortableLibraryBackupProgress) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> PortableLibraryBackupResult {
        let sourceRoot = package.rootURL.standardizedFileURL
        let destination = destinationURL.standardizedFileURL
        guard lease.packageRoot.standardizedFileURL == sourceRoot else {
            throw PortableLibraryBackupError.sourceBusy("the lease belongs to a different package")
        }
        try validateDestination(destination, sourceRoot: sourceRoot)
        return try lease.withWriterMutationLock {
            try lease.assertOwnership(at: now())
            return try capture(
                package: package, sourceRoot: sourceRoot, destination: destination,
                lease: lease, options: options, isCancelled: isCancelled, progress: progress,
                now: now)
        }
    }

    private static func capture(
        package: PortableLibraryPackage, sourceRoot: URL, destination: URL,
        lease: PortablePackageLease, options: PortableLibraryBackupOptions,
        isCancelled: @Sendable () -> Bool,
        progress: @Sendable (PortableLibraryBackupProgress) -> Void,
        now: @escaping @Sendable () -> Date
    ) throws -> PortableLibraryBackupResult {
        try PortablePackageSnapshotCopy.ensureCleanRecoveryState(at: sourceRoot)

        let sourcePackage: PortableLibraryPackage
        do {
            sourcePackage = try PortableLibraryPackage.open(at: sourceRoot)
        } catch let error as PortablePackageError {
            if case .incompatiblePackage = error {
                throw PortableLibraryBackupError.incompatibleSource(String(describing: error))
            }
            throw PortableLibraryBackupError.sourceIsNotPackage
        }
        let validation = try PortablePackageSnapshotCopy.validateCanonicalReferences(
            at: sourceRoot, chunkSize: options.chunkSize, isCancelled: isCancelled)

        let staging = stagingURL(for: destination)
        try prepareStaging(
            staging, sourceLibraryID: sourcePackage.manifest.libraryID, destination: destination)

        let expected = try PortablePackageSnapshotCopy.inventory(
            at: sourceRoot, chunkSize: options.chunkSize, isCancelled: isCancelled)
        progress(
            PortableLibraryBackupProgress(
                phase: .snapshot, relativePath: nil, completedFiles: 0, totalFiles: expected.count,
                copiedBytes: 0, totalBytes: expected.reduce(0) { $0 + $1.byteCount }))

        try PortablePackageSnapshotCopy.copyInventory(
            from: sourceRoot, to: staging, files: expected, options: options,
            isCancelled: isCancelled,
            progress: { update in
                try? lease.renew(now: now())
                progress(update)
            })

        progress(
            PortableLibraryBackupProgress(
                phase: .verifying, relativePath: nil, completedFiles: expected.count,
                totalFiles: expected.count, copiedBytes: expected.reduce(0) { $0 + $1.byteCount },
                totalBytes: expected.reduce(0) { $0 + $1.byteCount }))
        for (index, file) in expected.enumerated() {
            try PortablePackageSnapshotCopy.checkCancellation(isCancelled)
            try PortablePackageSnapshotCopy.verify(
                file, at: PortablePackageSnapshotCopy.safeURL(file.relativePath, under: staging),
                chunkSize: options.chunkSize, isCancelled: isCancelled)
            try options.faultInjector?.check(.checksum)
            progress(
                PortableLibraryBackupProgress(
                    phase: .verifying, relativePath: file.relativePath,
                    completedFiles: index + 1, totalFiles: expected.count,
                    copiedBytes: expected.reduce(0) { $0 + $1.byteCount },
                    totalBytes: expected.reduce(0) { $0 + $1.byteCount }))
        }
        _ = try PortablePackageSnapshotCopy.validateCanonicalReferences(
            at: staging, chunkSize: options.chunkSize, isCancelled: isCancelled)

        // The staged bytes are verified against the inventory taken before the copy; prove the
        // source still matches that inventory so the published copy is one checkpoint, not a
        // sequence of checkpoints stitched together by a lease-ignoring writer.
        let sourceAfter = try PortablePackageSnapshotCopy.inventory(
            at: sourceRoot, chunkSize: options.chunkSize, isCancelled: isCancelled)
        guard sourceAfter == expected else {
            throw PortableLibraryBackupError.sourceChanged(
                path: PortablePackageSnapshotCopy.firstDifference(
                    between: expected, and: sourceAfter))
        }

        try PortablePackageSnapshotCopy.syncDirectories(at: staging)
        try options.faultInjector?.check(.publish)
        try PortablePackageSnapshotCopy.checkCancellation(isCancelled)
        try lease.renew(now: now())
        try lease.assertOwnership(at: now())

        progress(
            PortableLibraryBackupProgress(
                phase: .publishing, relativePath: nil, completedFiles: expected.count,
                totalFiles: expected.count, copiedBytes: expected.reduce(0) { $0 + $1.byteCount },
                totalBytes: expected.reduce(0) { $0 + $1.byteCount }))
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw PortableLibraryBackupError.destinationExists(destination.path)
        }
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST || FileManager.default.fileExists(atPath: destination.path) {
                throw PortableLibraryBackupError.destinationExists(destination.path)
            }
            throw PortableLibraryBackupError.invalidDestination(
                "could not publish the verified snapshot")
        }
        try? fullSyncDirectory(destination.deletingLastPathComponent())
        try? FileManager.default.removeItem(
            at: destination.appendingPathComponent(stagingMarkerName))

        let identity = PortablePackageSnapshotCopy.identity(
            libraryID: sourcePackage.manifest.libraryID, files: expected)
        return PortableLibraryBackupResult(
            destinationURL: destination, sourceLibraryID: sourcePackage.manifest.libraryID,
            snapshotID: UUID(), checkpointDigest: identity.checkpointDigest,
            fileCount: identity.fileCount, totalBytes: identity.totalBytes,
            liveAssetCount: validation.liveAssetCount,
            editRevisionCount: validation.editRevisionCount)
    }

    @discardableResult
    static func run(
        package: PortableLibraryPackage,
        to destinationURL: URL,
        options: PortableLibraryBackupOptions = .init(),
        flushPendingEdits: @escaping @Sendable () async throws -> Void,
        isCancelled: @Sendable @escaping () -> Bool = { false },
        progress: @Sendable @escaping (PortableLibraryBackupProgress) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> PortableLibraryBackupResult {
        try await flushPendingEdits()
        return try run(
            package: package, to: destinationURL, options: options,
            isCancelled: isCancelled, progress: progress, now: now)
    }

    /// The deterministic sibling staging directory for a destination. A later capture to the
    /// same destination recognizes its own interrupted staging there by marker; nothing else
    /// is ever removed or overwritten.
    static func stagingURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(destinationURL.lastPathComponent).kromora-snapshot-staging")
    }

    /// Computes the verified identity of a package directory: semantic validation plus the
    /// canonical checkpoint over its exact bytes. Throws on any validation, dirty staging,
    /// unsupported entry or incompatible-format failure.
    static func verifiedInventory(
        at root: URL, chunkSize: Int = 1_048_576,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> (
        identity: PortableLibrarySnapshotIdentity, files: [PortableLibrarySnapshotFile],
        validation: PortablePackageSnapshotValidation
    ) {
        let standardized = root.standardizedFileURL
        try PortablePackageSnapshotCopy.ensureCleanRecoveryState(at: standardized)
        let validation = try PortablePackageSnapshotCopy.validateCanonicalReferences(
            at: standardized, chunkSize: chunkSize, isCancelled: isCancelled)
        let files = try PortablePackageSnapshotCopy.inventory(
            at: standardized, chunkSize: chunkSize, isCancelled: isCancelled)
        guard files.contains(where: { $0.relativePath == "manifest.json" }) else {
            throw PortableLibraryBackupError.missingCanonicalComponent("manifest.json")
        }
        return (
            PortablePackageSnapshotCopy.identity(libraryID: validation.libraryID, files: files),
            files, validation
        )
    }

    static func identity(
        at root: URL, chunkSize: Int = 1_048_576,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> PortableLibrarySnapshotIdentity {
        try verifiedInventory(at: root, chunkSize: chunkSize, isCancelled: isCancelled).identity
    }

    static func isVerifiedSnapshot(at root: URL) -> Bool {
        (try? identity(at: root)) != nil
    }

    /// Compares a verified incoming snapshot against every registered local instance of the
    /// same logical library. Local digests are recomputed fresh from the registered roots
    /// (never trusted from cached provenance), and each instance's recorded provenance
    /// checkpoint supplies its common-base evidence when one was recorded.
    static func comparisons(
        for snapshot: PortableLibrarySnapshotIdentity, in registry: LocalLibraryRegistry
    ) throws -> [PortableLibrarySnapshotInstanceComparison] {
        let registrySnapshot = try registry.loadSnapshot()
        var results: [PortableLibrarySnapshotInstanceComparison] = []
        for entry in registrySnapshot.entries where entry.logicalLibraryID == snapshot.libraryID {
            let relation: PortableLibrarySnapshotRelation
            do {
                let resolved = try registry.resolve(entry.instanceID)
                let local = try identity(at: resolved.url)
                relation = PortableLibrarySnapshotRelation.evaluate(
                    candidate: snapshot, local: local,
                    commonBaseDigest: entry.provenance?.checkpointDigest)
            } catch {
                relation = .unverifiable
            }
            results.append(
                PortableLibrarySnapshotInstanceComparison(
                    instanceID: entry.instanceID, relation: relation))
        }
        return results
    }

    private static func validateDestination(_ destination: URL, sourceRoot: URL) throws {
        guard destination != sourceRoot else {
            throw PortableLibraryBackupError.invalidDestination("destination is the source package")
        }
        guard !destination.path.hasPrefix(sourceRoot.path + "/") else {
            throw PortableLibraryBackupError.invalidDestination(
                "destination is inside the source package")
        }
        guard !sourceRoot.path.hasPrefix(destination.path + "/") else {
            throw PortableLibraryBackupError.invalidDestination(
                "destination contains the source package")
        }
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        {
            throw PortableLibraryBackupError.invalidDestination("destination is not a directory")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw PortableLibraryBackupError.destinationExists(destination.path)
        }
    }

    private static func prepareStaging(
        _ staging: URL, sourceLibraryID: UUID, destination: URL
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: staging.path) {
            let markerURL = staging.appendingPathComponent(stagingMarkerName)
            let marker = try? PackageJSONCoder.decode(
                StagingMarker.self, from: Data(contentsOf: markerURL))
            guard let marker, marker.version == 1,
                marker.sourceLibraryID == sourceLibraryID,
                marker.destinationName == destination.lastPathComponent
            else {
                throw PortableLibraryBackupError.stagingConflict(staging.path)
            }
            // Our own interrupted capture: unpublished staging is disposable by contract.
            try fm.removeItem(at: staging)
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let marker = StagingMarker(
            version: 1, sourceLibraryID: sourceLibraryID,
            destinationName: destination.lastPathComponent)
        try PackageJSONCoder.encode(marker).write(
            to: staging.appendingPathComponent(stagingMarkerName), options: .atomic)
    }
}

extension PortableLibraryPackage {
    @discardableResult
    func backup(
        to destinationURL: URL,
        options: PortableLibraryBackupOptions = .init(),
        flushPendingEdits: (() throws -> Void)? = nil,
        isCancelled: @Sendable () -> Bool = { false },
        progress: @Sendable (PortableLibraryBackupProgress) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> PortableLibraryBackupResult {
        try PortableLibraryBackup.run(
            package: self, to: destinationURL, options: options,
            flushPendingEdits: flushPendingEdits, isCancelled: isCancelled, progress: progress,
            now: now)
    }

    @discardableResult
    func backup(
        to destinationURL: URL,
        options: PortableLibraryBackupOptions = .init(),
        flushPendingEdits: @escaping @Sendable () async throws -> Void,
        isCancelled: @Sendable @escaping () -> Bool = { false },
        progress: @escaping @Sendable (PortableLibraryBackupProgress) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> PortableLibraryBackupResult {
        try await PortableLibraryBackup.run(
            package: self, to: destinationURL, options: options,
            flushPendingEdits: flushPendingEdits, isCancelled: isCancelled, progress: progress,
            now: now)
    }
}
