import Foundation

/// Options for a verified restore into the local instance registry.
struct PortableLibraryRestoreOptions: Equatable, Sendable {
    var chunkSize: Int
    var copyMode: PortablePackageFileCopyMode
    /// The instance ID to allocate. Defaults to a fresh UUID; a deliberate retry of the same
    /// job may pass its original ID, which `run` reconciles against the pending intent and
    /// registry before doing any work.
    var instanceID: UUID
    /// The sender instance this snapshot was captured from, recorded as provenance only.
    /// Checkpoint equality always relies on verified content, never on claimed provenance.
    var sourceInstanceID: UUID?
    var displayName: String?
    var faultInjector: PortablePackageFaultInjector?

    init(
        chunkSize: Int = 1_048_576,
        copyMode: PortablePackageFileCopyMode = .automatic,
        instanceID: UUID = UUID(),
        sourceInstanceID: UUID? = nil,
        displayName: String? = nil,
        faultInjector: PortablePackageFaultInjector? = nil
    ) {
        self.chunkSize = max(1, chunkSize)
        self.copyMode = copyMode
        self.instanceID = instanceID
        self.sourceInstanceID = sourceInstanceID
        self.displayName = displayName
        self.faultInjector = faultInjector
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunkSize == rhs.chunkSize && lhs.copyMode == rhs.copyMode
            && lhs.instanceID == rhs.instanceID && lhs.sourceInstanceID == rhs.sourceInstanceID
            && lhs.displayName == rhs.displayName
    }
}

struct PortableLibraryRestoreProgress: Equatable, Sendable {
    enum Phase: String, Sendable {
        case validatingSource
        case staging
        case validatingCandidate
        case rebuildingIndex
        case publishing
        case registering
        case finished
    }

    let phase: Phase
    let relativePath: String?
    let completedFiles: Int
    let totalFiles: Int
    let copiedBytes: UInt64
    let totalBytes: UInt64
}

struct PortableLibraryRestoreResult: Equatable, Sendable {
    let instanceID: UUID
    let entry: LocalLibraryInstanceEntry
    let sourceLibraryID: UUID
    let checkpointDigest: String
    let fileCount: Int
    let totalBytes: UInt64
    let liveAssetCount: Int
    let indexEntryCount: Int
}

enum PortableLibraryRestoreError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case invalidSource(String)
    case destinationConflict(String)
    case instanceConflict(UUID)
    case candidateValidationFailed(String)
    case cannotPublish(String)
    case registrationFailed(String)

    var description: String {
        switch self {
        case .invalidSource(let message): return "Restore source is invalid: \(message)"
        case .destinationConflict(let message): return "Restore destination conflict: \(message)"
        case .instanceConflict(let instanceID):
            return
                "Local instance \(instanceID.uuidString) is already registered or restoring differently"
        case .candidateValidationFailed(let message):
            return "The restored candidate failed verification and was not published: \(message)"
        case .cannotPublish(let message):
            return "The verified candidate could not be published: \(message)"
        case .registrationFailed(let message):
            return "The published candidate could not be registered and was rolled back: \(message)"
        }
    }

    var errorDescription: String? { description }
}

/// The write-ahead record of one in-flight restore, persisted in the registry root before
/// the candidate is published. It is the sole evidence `recoverPendingRestores` needs to
/// finish or roll back an interrupted restore without guessing at foreign directories.
struct PortableLibraryRestoreIntent: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let instanceID: UUID
    let libraryID: UUID
    let checkpointDigest: String
    /// Last path component of the owned staging directory inside the Libraries root.
    let stagingName: String
    let createdAt: Date
}

/// The outcome of reconciling one pending restore intent during recovery.
struct PortableLibraryRestoreRecoveryOutcome: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The published candidate verified and was registered; the intent was consumed.
        case registered
        /// Nothing was published; owned staging and the intent were removed.
        case rolledBack
        /// The intent and any candidate bytes were preserved for a human decision because
        /// they do not agree with each other.
        case needsAttention(String)
    }

    let instanceID: UUID
    let kind: Kind
}

/// Restores a verified package snapshot as a new, distinct local instance.
///
/// Restore never replaces, renames or deletes an existing instance — including an instance
/// with the same logical ID — and never changes the active selection. The source snapshot is
/// semantically validated and inventoried, copied with per-file hash verification into owned
/// staging on the registry volume, re-validated and index-rebuilt there, then published by a
/// single exclusive rename to the new instance's canonical root. A write-ahead intent is
/// persisted before publication, so a crash around the rename or the registry receipt is
/// reconciled by `recoverPendingRestores`: a candidate that still verifies to the intent's
/// checkpoint is registered, an absent candidate is rolled back, and anything that disagrees
/// is preserved untouched for a human.
struct PortableLibraryRestore {
    static let intentsDirectoryName = "RestoreIntents"

    @discardableResult
    static func run(
        from snapshotURL: URL,
        into registry: LocalLibraryRegistry,
        options: PortableLibraryRestoreOptions = .init(),
        isCancelled: @Sendable () -> Bool = { false },
        progress: @Sendable (PortableLibraryRestoreProgress) -> Void = { _ in }
    ) throws -> PortableLibraryRestoreResult {
        let source = snapshotURL.standardizedFileURL
        let instanceID = options.instanceID
        let destination = registry.packageURL(forInstanceID: instanceID)
        let indexURL = registry.indexURL(forInstanceID: instanceID)
        let fm = FileManager.default

        let registrySnapshot = try registry.loadSnapshot()
        if registrySnapshot.entry(for: instanceID) != nil {
            throw PortableLibraryRestoreError.instanceConflict(instanceID)
        }
        let pendingIntentURL = intentURL(for: instanceID, in: registry)
        if fm.fileExists(atPath: pendingIntentURL.path) {
            // Resolve the previous attempt before writing a new intent: otherwise the new
            // staging name would orphan staging owned by the crashed attempt.
            _ = try recoverPendingRestores(in: registry, chunkSize: options.chunkSize)
            let refreshed = try registry.loadSnapshot()
            if refreshed.entry(for: instanceID) != nil {
                throw PortableLibraryRestoreError.instanceConflict(instanceID)
            }
            guard !fm.fileExists(atPath: pendingIntentURL.path) else {
                throw PortableLibraryRestoreError.destinationConflict(
                    "a pending restore for this instance needs attention")
            }
        }
        if fm.fileExists(atPath: destination.path) {
            throw PortableLibraryRestoreError.destinationConflict(
                "the instance root already exists")
        }
        progress(
            .init(
                phase: .validatingSource, relativePath: nil, completedFiles: 0, totalFiles: 0,
                copiedBytes: 0, totalBytes: 0))
        let verified:
            (
                identity: PortableLibrarySnapshotIdentity,
                files: [PortableLibrarySnapshotFile],
                validation: PortablePackageSnapshotValidation
            )
        do {
            verified = try PortableLibraryBackup.verifiedInventory(
                at: source, chunkSize: options.chunkSize, isCancelled: isCancelled)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PortableLibraryRestoreError.invalidSource(String(describing: error))
        }
        try fm.createDirectory(at: registry.librariesRootURL, withIntermediateDirectories: true)
        let expected = verified.files
        let totalBytes = verified.identity.totalBytes

        let stagingName =
            ".restore-\(instanceID.uuidString.lowercased())-\(UUID().uuidString).staging"
        let staging = registry.librariesRootURL.appendingPathComponent(stagingName)
        let intent = PortableLibraryRestoreIntent(
            version: PortableLibraryRestoreIntent.currentVersion,
            instanceID: instanceID, libraryID: verified.identity.libraryID,
            checkpointDigest: verified.identity.checkpointDigest, stagingName: stagingName,
            createdAt: Date())
        // The intent lands before any candidate bytes are published, and its directory is
        // synced, so recovery after a crash can always tell an owned restore apart from
        // foreign directories.
        try writeIntent(intent, in: registry)

        var published = false
        var registered = false
        do {
            try options.faultInjector?.check(.diskFull)
            try PortablePackageSnapshotCopy.copyInventory(
                from: source, to: staging, files: expected,
                options: PortableLibraryBackupOptions(
                    chunkSize: options.chunkSize, copyMode: options.copyMode,
                    faultInjector: options.faultInjector),
                isCancelled: isCancelled,
                progress: { update in
                    progress(
                        .init(
                            phase: .staging, relativePath: update.relativePath,
                            completedFiles: update.completedFiles, totalFiles: update.totalFiles,
                            copiedBytes: update.copiedBytes, totalBytes: update.totalBytes))
                })

            progress(
                .init(
                    phase: .validatingCandidate, relativePath: nil,
                    completedFiles: expected.count, totalFiles: expected.count,
                    copiedBytes: totalBytes, totalBytes: totalBytes))
            try PortablePackageSnapshotCopy.checkCancellation(isCancelled)
            let stagedFiles = try PortablePackageSnapshotCopy.inventory(
                at: staging, chunkSize: options.chunkSize, isCancelled: isCancelled)
            guard stagedFiles == expected else {
                throw PortableLibraryRestoreError.candidateValidationFailed(
                    "staged bytes do not match the verified source inventory at '\(PortablePackageSnapshotCopy.firstDifference(between: expected, and: stagedFiles))'"
                )
            }
            let candidateValidation: PortablePackageSnapshotValidation
            let projection: LibraryIndexProjection
            do {
                candidateValidation = try PortablePackageSnapshotCopy.validateCanonicalReferences(
                    at: staging, chunkSize: options.chunkSize, isCancelled: isCancelled)
                guard candidateValidation.libraryID == verified.identity.libraryID else {
                    throw PortableLibraryRestoreError.candidateValidationFailed(
                        "candidate logical ID does not match the source")
                }
                progress(
                    .init(
                        phase: .rebuildingIndex, relativePath: nil,
                        completedFiles: expected.count, totalFiles: expected.count,
                        copiedBytes: totalBytes, totalBytes: totalBytes))
                projection = try LibraryIndexProjection(
                    package: PortableLibraryPackage.open(at: staging))
            } catch let error as PortableLibraryRestoreError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PortableLibraryRestoreError.candidateValidationFailed(
                    String(describing: error))
            }
            try fm.createDirectory(
                at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try projection.write(to: indexURL)

            try PortablePackageSnapshotCopy.syncDirectories(at: staging)
            try options.faultInjector?.check(.publish)
            try PortablePackageSnapshotCopy.checkCancellation(isCancelled)

            progress(
                .init(
                    phase: .publishing, relativePath: nil, completedFiles: expected.count,
                    totalFiles: expected.count, copiedBytes: totalBytes, totalBytes: totalBytes))
            guard !fm.fileExists(atPath: destination.path) else {
                throw PortableLibraryRestoreError.destinationConflict(
                    "the instance root appeared during restore")
            }
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                if fm.fileExists(atPath: destination.path) {
                    throw PortableLibraryRestoreError.destinationConflict(
                        "the instance root appeared during restore")
                }
                throw PortableLibraryRestoreError.cannotPublish(
                    "could not publish the verified candidate")
            }
            published = true
            try? fullSyncDirectory(registry.librariesRootURL)

            progress(
                .init(
                    phase: .registering, relativePath: nil, completedFiles: expected.count,
                    totalFiles: expected.count, copiedBytes: totalBytes, totalBytes: totalBytes))
            let entry: LocalLibraryInstanceEntry
            do {
                entry = try registry.registerAppLocalPackage(
                    at: destination, instanceID: instanceID,
                    displayName: options.displayName,
                    expectedLogicalID: verified.identity.libraryID,
                    provenance: LocalLibraryInstanceProvenance(
                        sourceInstanceID: options.sourceInstanceID,
                        sourceInstallationID: nil,
                        checkpointDigest: verified.identity.checkpointDigest))
            } catch {
                throw PortableLibraryRestoreError.registrationFailed(String(describing: error))
            }
            registered = true
            try removeIntent(for: instanceID, in: registry)

            progress(
                .init(
                    phase: .finished, relativePath: nil, completedFiles: expected.count,
                    totalFiles: expected.count, copiedBytes: totalBytes, totalBytes: totalBytes))
            return PortableLibraryRestoreResult(
                instanceID: instanceID, entry: entry,
                sourceLibraryID: verified.identity.libraryID,
                checkpointDigest: verified.identity.checkpointDigest,
                fileCount: verified.identity.fileCount, totalBytes: totalBytes,
                liveAssetCount: candidateValidation.liveAssetCount,
                indexEntryCount: projection.entries.count)
        } catch {
            // Roll back only what this run owns: unpublished staging, a candidate this run
            // published but could not register, the index built for it, and the intent.
            // A registered instance is never rolled back.
            if !registered {
                if published {
                    try? fm.removeItem(at: destination)
                }
                try? fm.removeItem(at: staging)
                try? fm.removeItem(at: indexURL)
                try? removeIntent(for: instanceID, in: registry)
            }
            throw error
        }
    }

    /// Reconciles every pending restore intent in a registry. Idempotent: running it twice
    /// converges to the same registry and leaves no intent behind twice.
    ///
    /// - Already registered instances simply consume their intent.
    /// - A published candidate that still verifies (semantics and checkpoint) to its intent
    ///   is registered and indexed.
    /// - No candidate means publication never happened; owned staging is removed.
    /// - Anything else — a mismatched candidate, an unreadable intent, a staging path that
    ///   is not recognizably ours — is preserved byte-for-byte and reported.
    static func recoverPendingRestores(
        in registry: LocalLibraryRegistry,
        chunkSize: Int = 1_048_576
    ) throws -> [PortableLibraryRestoreRecoveryOutcome] {
        let fm = FileManager.default
        let intentsDirectory = intentsDirectoryURL(in: registry)
        guard fm.fileExists(atPath: intentsDirectory.path) else { return [] }
        let names = try fm.contentsOfDirectory(atPath: intentsDirectory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        let snapshot = try registry.loadSnapshot()
        var outcomes: [PortableLibraryRestoreRecoveryOutcome] = []
        for name in names {
            let url = intentsDirectory.appendingPathComponent(name)
            let intent: PortableLibraryRestoreIntent
            do {
                intent = try PackageJSONCoder.decode(
                    PortableLibraryRestoreIntent.self, from: Data(contentsOf: url))
                guard intent.version == PortableLibraryRestoreIntent.currentVersion else {
                    throw PortableLibraryRestoreError.invalidSource(
                        "unsupported restore intent version \(intent.version)")
                }
            } catch {
                outcomes.append(
                    .init(
                        instanceID: UUID(uuidString: String(name.dropLast(5))) ?? UUID(),
                        kind: .needsAttention("unreadable restore intent \(name)")))
                continue
            }
            let instanceID = intent.instanceID
            if let entry = snapshot.entry(for: instanceID) {
                if entry.logicalLibraryID == intent.libraryID {
                    try? fm.removeItem(at: url)
                    outcomes.append(.init(instanceID: instanceID, kind: .registered))
                } else {
                    outcomes.append(
                        .init(
                            instanceID: instanceID,
                            kind: .needsAttention("registered instance has a different logical ID"))
                    )
                }
                continue
            }
            let destination = registry.packageURL(forInstanceID: instanceID)
            guard fm.fileExists(atPath: destination.path) else {
                // Publication never happened (or its rollback removed the candidate). Only
                // staging recognizably owned by this intent may be removed.
                let staging = ownedStagingURL(for: intent, in: registry)
                if let staging {
                    try? fm.removeItem(at: staging)
                    try? fm.removeItem(at: url)
                    outcomes.append(.init(instanceID: instanceID, kind: .rolledBack))
                } else {
                    outcomes.append(
                        .init(
                            instanceID: instanceID,
                            kind: .needsAttention("restore staging path is not recognizably owned"))
                    )
                }
                continue
            }
            do {
                let recovered = try PortableLibraryBackup.verifiedInventory(
                    at: destination, chunkSize: chunkSize)
                guard recovered.identity.libraryID == intent.libraryID,
                    recovered.identity.checkpointDigest == intent.checkpointDigest
                else {
                    outcomes.append(
                        .init(
                            instanceID: instanceID,
                            kind: .needsAttention(
                                "published candidate no longer matches its restore intent")))
                    continue
                }
                _ = try registry.registerAppLocalPackage(
                    at: destination, instanceID: instanceID,
                    expectedLogicalID: intent.libraryID,
                    provenance: LocalLibraryInstanceProvenance(
                        sourceInstanceID: nil, sourceInstallationID: nil,
                        checkpointDigest: intent.checkpointDigest))
                if let package = try? PortableLibraryPackage.open(at: destination),
                    let projection = try? LibraryIndexProjection(package: package)
                {
                    let indexURL = registry.indexURL(forInstanceID: instanceID)
                    try? fm.createDirectory(
                        at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? projection.write(to: indexURL)
                }
                try? fm.removeItem(at: url)
                if let staging = ownedStagingURL(for: intent, in: registry) {
                    try? fm.removeItem(at: staging)
                }
                outcomes.append(.init(instanceID: instanceID, kind: .registered))
            } catch {
                outcomes.append(
                    .init(
                        instanceID: instanceID,
                        kind: .needsAttention("candidate verification failed: \(error)")))
            }
        }
        return outcomes
    }

    // MARK: - Intents

    static func intentsDirectoryURL(in registry: LocalLibraryRegistry) -> URL {
        registry.rootURL.appendingPathComponent(intentsDirectoryName, isDirectory: true)
    }

    static func intentURL(for instanceID: UUID, in registry: LocalLibraryRegistry) -> URL {
        intentsDirectoryURL(in: registry).appendingPathComponent(
            "\(instanceID.uuidString.lowercased()).json")
    }

    static func writeIntent(
        _ intent: PortableLibraryRestoreIntent, in registry: LocalLibraryRegistry
    ) throws {
        let directory = intentsDirectoryURL(in: registry)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PackageJSONCoder.encode(intent).write(
            to: intentURL(for: intent.instanceID, in: registry), options: .atomic)
        try? fullSyncDirectory(directory)
    }

    static func removeIntent(for instanceID: UUID, in registry: LocalLibraryRegistry) throws {
        try? FileManager.default.removeItem(at: intentURL(for: instanceID, in: registry))
    }

    /// The staging directory an intent owns, accepted only when its recorded name matches
    /// this restore's naming scheme for the same instance and nothing about it is a link.
    private static func ownedStagingURL(
        for intent: PortableLibraryRestoreIntent, in registry: LocalLibraryRegistry
    ) -> URL? {
        let expectedPrefix = ".restore-\(intent.instanceID.uuidString.lowercased())-"
        guard intent.stagingName.hasPrefix(expectedPrefix),
            intent.stagingName.hasSuffix(".staging"),
            !intent.stagingName.contains("/")
        else { return nil }
        let url = registry.librariesRootURL.appendingPathComponent(intent.stagingName)
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink != true, values?.isDirectory == true else { return nil }
        return url
    }
}
