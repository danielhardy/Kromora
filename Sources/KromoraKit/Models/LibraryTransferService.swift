import Foundation
import Observation
import UniformTypeIdentifiers

/// Composes verified snapshot, transport and restore operations for every platform. UI owns
/// destination and confirmation choices; this service owns transfer semantics and staging.
@MainActor
@Observable
final class LibraryTransferService {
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

    init(registry: LocalLibraryRegistry) { self.registry = registry }

    func exportLibrary(
        package: PortableLibraryPackage, lease: PortablePackageLease, to destination: URL,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> PortableLibrarySnapshotIdentity {
        guard !isBusy else { throw PortableLibraryTransferError.busy }
        isBusy = true
        defer { isBusy = false }
        message = "Exporting and verifying library…"
        errorMessage = nil
        do {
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
        do {
            let prepared = try await Self.run {
                try Self.stageImport(
                    archive: archive, registry: destinationRegistry,
                    activePackageURL: activePackageURL, isCancelled: isCancelled)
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
        isCancelled: @Sendable () -> Bool
    ) throws -> PreparedImport {
        let stagingRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KromoraTransfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: stagingRoot) } }
        let snapshot = stagingRoot.appendingPathComponent("snapshot", isDirectory: true)
        _ = try PortableLibraryTransferArchive.importArchive(
            at: archive, to: snapshot, isCancelled: isCancelled)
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
}

enum PortableLibraryTransferError: Error, Equatable, LocalizedError {
    case busy
    var errorDescription: String? {
        switch self {
        case .busy: "A library transfer is already running."
        }
    }
}

extension UTType {
    static let kromoraTransfer = UTType(filenameExtension: "kromoratransfer") ?? .data
}
