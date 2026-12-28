import Foundation
import Observation
import UniformTypeIdentifiers

/// Composes verified snapshot, transport and restore operations for every platform. UI owns
/// destination and confirmation choices; this service owns transfer semantics and staging.
@MainActor
@Observable
final class LibraryTransferService {
    typealias AvailableSpaceProvider = @Sendable (URL) throws -> Int64?
    struct PreparedImport: Sendable {
        let stagingRoot: URL
        let snapshotURL: URL
        let identity: PortableLibrarySnapshotIdentity
        let comparisons: [PortableLibrarySnapshotInstanceComparison]
        /// The resumable record of this restore, when the platform keeps one.
        var jobID: UUID? = nil

        func discard() { try? FileManager.default.removeItem(at: stagingRoot) }

        /// The registered copy of this same logical library the archive should be presented
        /// against: an identical copy when there is one, otherwise the first copy of the library.
        /// Copies of other libraries are never a match, so they cannot be reported as divergent.
        var matchingInstanceID: UUID? {
            comparisons.first { $0.relation == .identical }?.instanceID
                ?? comparisons.first { $0.relation != .differentLibrary }?.instanceID
        }

        var isIdenticalToRegisteredCopy: Bool {
            comparisons.contains { $0.relation == .identical }
        }
    }

    private(set) var isBusy = false
    private(set) var message: String?
    private(set) var errorMessage: String?
    @ObservationIgnored private let registry: LocalLibraryRegistry
    @ObservationIgnored private let availableSpace: AvailableSpaceProvider
    @ObservationIgnored private let ledger: ExportJobLedger?
    @ObservationIgnored private let accessProvider: AccessProvider
    /// The running transfer. The service, not the view that started it, owns it.
    var activeTask: Task<Void, Never>?
    /// Recorded transfers that are neither running nor finished, for the user to retry or discard.
    private(set) var interrupted: [LedgerTransferJob] = []

    /// Starts access to a recorded location, or nil when it is gone or no longer granted.
    typealias AccessProvider = @Sendable (URL) -> SecurityScopedResourceAccess?

    init(
        registry: LocalLibraryRegistry,
        availableSpace: @escaping AvailableSpaceProvider = { url in
            let existing =
                FileManager.default.fileExists(atPath: url.path)
                ? url : url.deletingLastPathComponent()
            return try existing.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            )
            .volumeAvailableCapacityForImportantUsage.map { Int64($0) }
        },
        ledger: ExportJobLedger? = nil,
        accessProvider: @escaping AccessProvider = { url in
            SecurityScopedResourceAccess.startAccessing(url)
                ?? (FileManager.default.isReadableFile(atPath: url.path)
                    ? SecurityScopedResourceAccess.systemGranted(for: url, stop: { _ in }) : nil)
        }
    ) {
        self.registry = registry
        self.availableSpace = availableSpace
        self.ledger = ledger
        self.accessProvider = accessProvider
    }

    static func uniqueExportName(for id: UUID, now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return
            "Kromora-Library-\(id.uuidString.prefix(8))-\(formatter.string(from: now)).kromoratransfer"
    }

    /// Peak bytes are the snapshot copy plus the archive written beside it. The package walk runs
    /// off the main actor.
    func exportSpaceEstimate(for packageURL: URL, destination: URL) async throws -> (
        snapshot: Int64, peak: Int64, available: Int64?
    ) {
        let spaceProvider = availableSpace
        return try await Self.run {
            let snapshot = Self.canonicalSize(of: packageURL)
            let peak = snapshot.multipliedReportingOverflow(by: 2)
            return (
                snapshot, peak.overflow ? Int64.max : peak.partialValue,
                try spaceProvider(destination)
            )
        }
    }

    func exportLibrary(
        package: PortableLibraryPackage, lease: PortablePackageLease, to destination: URL,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> PortableLibrarySnapshotIdentity {
        guard !isBusy else { throw PortableLibraryTransferError.busy }
        isBusy = true
        var job = LedgerTransferJob(
            kind: .export, accessURL: destination.deletingLastPathComponent(),
            fileName: destination.lastPathComponent)
        job.libraryID = package.manifest.libraryID
        try record(&job)
        let jobID = job.id
        defer {
            isBusy = false
            refreshInterrupted()
        }
        message = "Checking available space…"
        errorMessage = nil
        do {
            let estimate = try await exportSpaceEstimate(
                for: package.rootURL, destination: destination)
            if let available = estimate.available, estimate.peak > available {
                throw PortableLibraryTransferError.insufficientExportSpace(
                    required: estimate.peak, available: available)
            }
            message = "Exporting and verifying library…"
            let identity = try await Self.run {
                try PortableLibraryTransferArchive.export(
                    package: package, holding: lease, to: destination, transactionID: jobID,
                    isCancelled: isCancelled)
            }
            ledger?.removeTransfer(jobID)
            message = "Export complete: \(destination.lastPathComponent)"
            return identity
        } catch {
            settle(job, after: error)
            errorMessage = error.localizedDescription
            message = "Transfer failed."
            throw error
        }
    }

    func prepareImport(
        archive: URL, activePackageURL: URL? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> PreparedImport {
        guard !isBusy else { throw PortableLibraryTransferError.busy }
        isBusy = true
        defer { isBusy = false }
        message = "Checking archive and available space…"
        errorMessage = nil
        let destinationRegistry = registry
        let spaceProvider = availableSpace
        var job = LedgerTransferJob(kind: .prepareImport, accessURL: archive)
        try record(&job)
        let stagingRoot = ledger?.stagingDirectory(for: job)
        defer { refreshInterrupted() }
        do {
            var prepared = try await Self.run {
                try Self.stageImport(
                    archive: archive, registry: destinationRegistry,
                    activePackageURL: activePackageURL, stagingRoot: stagingRoot,
                    isCancelled: isCancelled, availableSpace: spaceProvider)
            }
            if ledger != nil {
                // The instance ID is fixed now, so a retried restore cannot make a second copy.
                job.kind = .restore
                job.instanceID = UUID()
                job.sourceInstanceID = prepared.matchingInstanceID
                try ledger?.save(job)
                prepared.jobID = job.id
            }
            message = "Verified archive ready to restore."
            return prepared
        } catch {
            settle(job, after: error)
            errorMessage = error.localizedDescription
            message = "Transfer failed."
            throw error
        }
    }

    func completeImport(
        _ prepared: PreparedImport, name: String? = "Imported Library",
        sourceInstanceID: UUID? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> PortableLibraryRestoreResult {
        guard !isBusy else { throw PortableLibraryTransferError.busy }
        isBusy = true
        let job = prepared.jobID.flatMap { id in ledger?.transfers.first { $0.id == id } }
        var succeeded = false
        defer {
            isBusy = false
            // A recorded restore keeps its verified snapshot so it can be retried.
            if job == nil || succeeded
                || !FileManager.default.fileExists(
                    atPath: prepared.snapshotURL.path)
            {
                prepared.discard()
            }
            refreshInterrupted()
        }
        message = "Restoring verified copy…"
        errorMessage = nil
        do {
            let destinationRegistry = registry
            let instanceID = job?.instanceID ?? UUID()
            let result = try await Self.run {
                try PortableLibraryRestore.run(
                    from: prepared.snapshotURL, into: destinationRegistry,
                    options: .init(
                        instanceID: instanceID, sourceInstanceID: sourceInstanceID,
                        displayName: name),
                    isCancelled: isCancelled)
            }
            succeeded = true
            if let job { ledger?.removeTransfer(job.id) }
            message = "Restored as a separate library (\(result.fileCount) files)."
            return result
        } catch {
            if let job {
                if error is CancellationError || Task.isCancelled {
                    succeeded = true
                    ledger?.removeTransfer(job.id)
                } else {
                    settle(job, after: error)
                }
            }
            errorMessage = error.localizedDescription
            message = "Transfer failed."
            throw error
        }
    }

    func cancel(_ prepared: PreparedImport) {
        if let jobID = prepared.jobID { ledger?.removeTransfer(jobID) }
        prepared.discard()
        refreshInterrupted()
    }

    // MARK: - Interrupted transfers

    /// Settles what an earlier launch left behind: recognizes work that had already published,
    /// removes partial output, and lists the rest as retryable.
    func reconcileInterrupted() {
        guard let ledger, !isBusy else { return }
        _ = try? PortableLibraryRestore.recoverPendingRestores(in: registry)
        for var job in ledger.transfers {
            switch job.kind {
            case .export:
                guard let access = access(to: job) else {
                    job.failure = Self.accessLost
                    try? ledger.save(job)
                    continue
                }
                defer { access.release() }
                let destination = access.url.appendingPathComponent(job.fileName ?? "")
                // Publication is one atomic rename, so an existing archive is a complete one.
                let published =
                    job.fileName != nil
                    && FileManager.default.fileExists(atPath: destination.path)
                for partial in PortableLibraryTransferArchive.partialURLs(
                    for: job.id, destination: destination)
                {
                    try? FileManager.default.removeItem(at: partial)
                }
                if published {
                    ledger.removeTransfer(job.id)
                    message = "Export complete: \(destination.lastPathComponent)"
                } else if job.failure == nil {
                    job.failure = "The export was interrupted."
                    try? ledger.save(job)
                }
            case .prepareImport:
                try? FileManager.default.removeItem(at: ledger.stagingDirectory(for: job))
                if job.failure == nil {
                    job.failure = "The import was interrupted."
                    try? ledger.save(job)
                }
            case .restore:
                let registered =
                    (try? registry.loadSnapshot())?.entries.contains {
                        $0.instanceID == job.instanceID
                    } ?? false
                if registered {
                    try? FileManager.default.removeItem(at: ledger.stagingDirectory(for: job))
                    ledger.removeTransfer(job.id)
                    message = "The interrupted restore had finished."
                } else if job.failure == nil {
                    job.failure = "The restore was not finished."
                    try? ledger.save(job)
                }
            }
        }
        refreshInterrupted()
    }

    /// Runs a recorded transfer again with access revalidated. An export needs the library it was
    /// started from to be open. A prepared import is returned for the user to confirm again.
    @discardableResult
    func retry(
        _ id: UUID, package: PortableLibraryPackage? = nil, lease: PortablePackageLease? = nil,
        activePackageURL: URL? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> PreparedImport? {
        guard !isBusy else { throw PortableLibraryTransferError.busy }
        guard let ledger, var job = ledger.transfers.first(where: { $0.id == id }) else {
            return nil
        }
        switch job.kind {
        case .export:
            guard let package, let lease, package.manifest.libraryID == job.libraryID else {
                try fail(&job, PortableLibraryTransferError.libraryNotOpen)
            }
            guard let access = access(to: job), let fileName = job.fileName else {
                try fail(&job, PortableLibraryTransferError.accessLost)
            }
            defer { access.release() }
            ledger.removeTransfer(id)
            _ = try await exportLibrary(
                package: package, lease: lease, to: access.url.appendingPathComponent(fileName),
                isCancelled: isCancelled)
            return nil
        case .prepareImport:
            guard let access = access(to: job) else {
                try fail(&job, PortableLibraryTransferError.accessLost)
            }
            defer { access.release() }
            ledger.removeTransfer(id)
            return try await prepareImport(
                archive: access.url, activePackageURL: activePackageURL, isCancelled: isCancelled)
        case .restore:
            let root = ledger.stagingDirectory(for: job)
            let snapshot = root.appendingPathComponent("snapshot", isDirectory: true)
            guard FileManager.default.fileExists(atPath: snapshot.path) else {
                // Without the snapshot, only the archive can start this again.
                job.kind = .prepareImport
                try ledger.save(job)
                return try await retry(
                    id, activePackageURL: activePackageURL, isCancelled: isCancelled)
            }
            let identity = try await Self.run {
                try PortableLibraryBackup.identity(at: snapshot, isCancelled: isCancelled)
            }
            _ = try await completeImport(
                PreparedImport(
                    stagingRoot: root, snapshotURL: snapshot, identity: identity,
                    comparisons: [], jobID: id),
                sourceInstanceID: job.sourceInstanceID, isCancelled: isCancelled)
            return nil
        }
    }

    func discardInterrupted(_ id: UUID) {
        guard let ledger, let job = ledger.transfers.first(where: { $0.id == id }) else { return }
        if job.kind == .export, let access = access(to: job), let fileName = job.fileName {
            for partial in PortableLibraryTransferArchive.partialURLs(
                for: id, destination: access.url.appendingPathComponent(fileName))
            {
                try? FileManager.default.removeItem(at: partial)
            }
            access.release()
        }
        try? FileManager.default.removeItem(at: ledger.stagingDirectory(for: job))
        ledger.removeTransfer(id)
        refreshInterrupted()
    }

    private static var accessLost: String {
        PortableLibraryTransferError.accessLost.localizedDescription
    }

    private func refreshInterrupted() {
        interrupted = ledger?.transfers.filter { $0.failure != nil } ?? []
    }

    private func record(_ job: inout LedgerTransferJob) throws {
        guard let ledger else { return }
        job.accessBookmark = try? SecurityScopedBookmark.create(for: job.accessURL)
        try ledger.save(job)
    }

    private func access(to job: LedgerTransferJob) -> SecurityScopedResourceAccess? {
        var stale = false
        let resolved = job.accessBookmark.flatMap {
            try? SecurityScopedBookmark.resolve($0, isStale: &stale)
        }
        return accessProvider(resolved ?? job.accessURL)
    }

    /// A cancelled transfer is forgotten; a failed one stays retryable.
    private func settle(_ job: LedgerTransferJob, after error: any Error) {
        guard let ledger else { return }
        if error is CancellationError
            || (error as? PortableLibraryTransferArchive.Failure) == .cancelled
        {
            try? FileManager.default.removeItem(at: ledger.stagingDirectory(for: job))
            ledger.removeTransfer(job.id)
        } else {
            var failed = job
            failed.failure = error.localizedDescription
            try? ledger.save(failed)
        }
    }

    private func fail(_ job: inout LedgerTransferJob, _ error: PortableLibraryTransferError) throws
        -> Never
    {
        job.failure = error.localizedDescription
        try? ledger?.save(job)
        refreshInterrupted()
        throw error
    }

    @concurrent private static func run<T: Sendable>(
        _ operation: @Sendable () throws -> T
    ) async throws -> T { try operation() }

    nonisolated private static func stageImport(
        archive: URL, registry: LocalLibraryRegistry, activePackageURL: URL?,
        stagingRoot recordedRoot: URL?,
        isCancelled: @Sendable () -> Bool,
        availableSpace: AvailableSpaceProvider
    ) throws -> PreparedImport {
        let stagingParent =
            recordedRoot?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
        let free = try availableSpace(stagingParent)
        let archiveBytes =
            (try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let (preflightRequired, preflightOverflow) = max(0, archiveBytes)
            .multipliedReportingOverflow(by: 2)
        if let free, preflightOverflow || preflightRequired > free {
            throw PortableLibraryTransferArchive.Failure.insufficientSpace
        }
        let stagingRoot =
            recordedRoot
            ?? stagingParent.appendingPathComponent(
                "KromoraTransfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: stagingRoot) } }
        let snapshot = stagingRoot.appendingPathComponent("snapshot", isDirectory: true)
        let availableBytes = free.map { UInt64(max(0, $0)) }
        _ = try PortableLibraryTransferArchive.importArchive(
            at: archive, to: snapshot, availableBytes: availableBytes, isCancelled: isCancelled)
        let identity = try PortableLibraryBackup.identity(at: snapshot, isCancelled: isCancelled)
        var comparisons: [PortableLibrarySnapshotInstanceComparison] = []
        var entries = try registry.loadSnapshot().entries
        if let activePackageURL {
            let active = try PortableLibraryBackup.identity(
                at: activePackageURL, isCancelled: isCancelled)
            let existing = entries.first { entry in
                (try? registry.resolve(entry.instanceID).url.standardizedFileURL)
                    == activePackageURL.standardizedFileURL
            }
            #if os(macOS)
                if existing == nil {
                    _ = try registry.registerExternalPackage(
                        at: activePackageURL, expectedLogicalID: active.libraryID,
                        provenance: .init(
                            sourceInstanceID: nil, sourceInstallationID: nil,
                            checkpointDigest: active.checkpointDigest))
                    entries = try registry.loadSnapshot().entries
                }
            #else
                _ = existing
            #endif
        }
        for entry in entries {
            try PortablePackageSnapshotCopy.checkCancellation(isCancelled)
            let relation: PortableLibrarySnapshotRelation
            if let resolved = try? registry.resolve(entry.instanceID),
                let local = try? PortableLibraryBackup.identity(
                    at: resolved.url, isCancelled: isCancelled)
            {
                relation = .evaluate(
                    candidate: identity, local: local,
                    commonBaseDigest: entry.provenance?.checkpointDigest)
            } else {
                relation = .unverifiable
            }
            comparisons.append(.init(instanceID: entry.instanceID, relation: relation))
        }
        keep = true
        return PreparedImport(
            stagingRoot: stagingRoot, snapshotURL: snapshot, identity: identity,
            comparisons: comparisons)
    }

    /// Size of the bytes a snapshot carries. Rebuildable projections such as `Derived/` are not
    /// exported, so counting them would refuse exports that fit.
    nonisolated private static func canonicalSize(of packageURL: URL) -> Int64 {
        var total: Int64 = 0
        func add(_ url: URL) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let (sum, overflow) = total.addingReportingOverflow(Int64(size))
            total = overflow ? Int64.max : sum
        }
        for path in PortablePackageSnapshotCopy.canonicalRoots {
            let root = packageURL.appendingPathComponent(path)
            // The enumerator yields nothing for a canonical root that is a single file.
            add(root)
            guard
                let enumerator = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: [.fileSizeKey])
            else { continue }
            for case let file as URL in enumerator { add(file) }
        }
        return total
    }
}

enum PortableLibraryTransferError: Error, Equatable, LocalizedError {
    case busy
    case insufficientExportSpace(required: Int64, available: Int64)
    case accessLost
    case libraryNotOpen
    var errorDescription: String? {
        switch self {
        case .busy: "A library transfer is already running."
        case .accessLost:
            "Access to the chosen location is no longer available. Choose it again."
        case .libraryNotOpen: "Open the library this export was started from, then retry."
        case .insufficientExportSpace(let required, let available):
            "Export needs about \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)); only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) is available on the destination volume."
        }
    }
}

extension PortableLibraryTransferArchive.Failure: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalid: "This file is not a valid Kromora library archive."
        case .integrity: "Verification failed. The archive may be damaged or incomplete."
        case .insufficientSpace: "There is not enough free space to complete this transfer."
        case .destinationExists: "A file already exists at the destination. Nothing was replaced."
        case .cancelled: "Transfer cancelled."
        }
    }
}

extension UTType {
    static let kromoraTransfer = UTType(filenameExtension: "kromoratransfer") ?? .data
}
