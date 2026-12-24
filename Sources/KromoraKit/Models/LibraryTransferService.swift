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
        }
    ) {
        self.registry = registry
        self.availableSpace = availableSpace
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
        defer { isBusy = false }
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
                    package: package, holding: lease, to: destination,
                    isCancelled: isCancelled)
            }
            message = "Export complete: \(destination.lastPathComponent)"
            return identity
        } catch {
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
        do {
            let prepared = try await Self.run {
                try Self.stageImport(
                    archive: archive, registry: destinationRegistry,
                    activePackageURL: activePackageURL, isCancelled: isCancelled,
                    availableSpace: spaceProvider)
            }
            message = "Verified archive ready to restore."
            return prepared
        } catch {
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
        defer {
            isBusy = false
            prepared.discard()
        }
        message = "Restoring verified copy…"
        errorMessage = nil
        do {
            let destinationRegistry = registry
            let result = try await Self.run {
                try PortableLibraryRestore.run(
                    from: prepared.snapshotURL, into: destinationRegistry,
                    options: .init(sourceInstanceID: sourceInstanceID, displayName: name),
                    isCancelled: isCancelled)
            }
            message = "Restored as a separate library (\(result.fileCount) files)."
            return result
        } catch {
            errorMessage = error.localizedDescription
            message = "Transfer failed."
            throw error
        }
    }

    func cancel(_ prepared: PreparedImport) { prepared.discard() }

    @concurrent private static func run<T: Sendable>(
        _ operation: @Sendable () throws -> T
    ) async throws -> T { try operation() }

    nonisolated private static func stageImport(
        archive: URL, registry: LocalLibraryRegistry, activePackageURL: URL?,
        isCancelled: @Sendable () -> Bool,
        availableSpace: AvailableSpaceProvider
    ) throws -> PreparedImport {
        let stagingParent = FileManager.default.temporaryDirectory
        let free = try availableSpace(stagingParent)
        let archiveBytes =
            (try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let (preflightRequired, preflightOverflow) = max(0, archiveBytes)
            .multipliedReportingOverflow(by: 2)
        if let free, preflightOverflow || preflightRequired > free {
            throw PortableLibraryTransferArchive.Failure.insufficientSpace
        }
        let stagingRoot = stagingParent.appendingPathComponent(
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
    var errorDescription: String? {
        switch self {
        case .busy: "A library transfer is already running."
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
