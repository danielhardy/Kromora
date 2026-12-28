import Foundation

/// One photo of a resumable export: what was admitted, and the last receipt it reached.
struct LedgerExportItem: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        /// Admitted and not yet rendered. Resume renders it.
        case pending
        /// The rendered file is committed in the job's staging directory.
        case staged
        /// Written before Photos is asked. Surviving a relaunch, it means the outcome is unknown.
        case addingToPhotos
        /// Photos may or may not have the file. Only the user can retry or skip it.
        case needsConfirmation
        case inPhotos
        case photosFailed
        case photosSkipped
        /// The render failed; the user may retry it.
        case failed
        /// The user cancelled the job before this item was rendered.
        case cancelled

        /// Whether the rendered file has to be in the staging directory.
        var keepsFile: Bool {
            switch self {
            case .staged, .addingToPhotos, .needsConfirmation, .inPhotos, .photosFailed,
                .photosSkipped:
                true
            case .pending, .failed, .cancelled:
                false
            }
        }
    }

    var name: String
    var url: URL?
    var bookmarkData: Data?
    var assetID: PhotoAssetID?
    var portableIdentity: PortablePhotoIdentity?
    /// The admitted edit, which names the Look. Nil only when it could not be resolved.
    var document: EditDocument?
    /// File name inside the job's staging directory once committed.
    var outputName: String?
    var state: State
    var reason: String?
}

struct LedgerExportJob: Codable, Sendable, Equatable, Identifiable {
    var id = UUID()
    /// The library the items belong to; the job is offered only while that library is open.
    var libraryID: UUID?
    var createdAt = Date()
    var options: ExportOptions
    /// Relative to the ledger's staging root, because app container paths change between launches.
    var directoryName: String
    var items: [LedgerExportItem]
}

/// One verified library transfer that has started and not been settled.
struct LedgerTransferJob: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case export
        case prepareImport
        /// A verified snapshot is staged and being restored as `instanceID`.
        case restore
    }

    var id = UUID()
    var kind: Kind
    var createdAt = Date()
    /// Export: the chosen folder. Import: the chosen archive.
    var accessBookmark: Data?
    var accessURL: URL
    /// Export: the archive's name inside the folder.
    var fileName: String?
    var libraryID: UUID?
    var instanceID: UUID?
    var sourceInstanceID: UUID?
    var failure: String?
}

/// The app-local record of unfinished export and transfer jobs, outside every library package.
///
/// Losing this file loses only the ability to resume: staged files without a record are removed, and
/// nothing in a library depends on it. A file written by a newer version is left untouched and the
/// ledger does nothing for that launch.
@MainActor
final class ExportJobLedger {
    nonisolated static let currentVersion = 1

    private nonisolated struct Contents: Codable {
        var version = ExportJobLedger.currentVersion
        var exports: [LedgerExportJob] = []
        var transfers: [LedgerTransferJob] = []
    }

    private nonisolated struct VersionProbe: Decodable { let version: Int }

    let fileURL: URL
    let stagingRoot: URL
    private var contents = Contents()
    private let isUnsupported: Bool
    /// Called after each durable write, so tests can capture the disk as a crash would leave it.
    var didPersist: (@MainActor () -> Void)?

    /// The app's ledger. Mobile only: the Mac writes exports straight to the chosen folder and keeps
    /// its transfer flow as it was.
    static let appDefault: ExportJobLedger? = {
        #if os(iOS)
            ExportJobLedger(
                directory: KromoraStorage.projectionRoot()
                    .appendingPathComponent("Jobs", isDirectory: true))
        #else
            nil
        #endif
    }()

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("ExportJobLedger.json", isDirectory: false)
        stagingRoot = directory.appendingPathComponent("Staging", isDirectory: true)
        var excluded = directory
        try? FileManager.default.createDirectory(
            at: stagingRoot, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        let data = try? Data(contentsOf: fileURL)
        let version = data.flatMap {
            try? JSONDecoder().decode(VersionProbe.self, from: $0).version
        }
        isUnsupported = (version ?? 0) > Self.currentVersion
        guard !isUnsupported else { return }
        if let data, let stored = try? JSONDecoder().decode(Contents.self, from: data) {
            contents = stored
            // The ledger is app-local, but a damaged or edited record must never turn recovery
            // cleanup into a filesystem operation outside the staging root.
            contents.exports.removeAll { job in
                !Self.isSafeComponent(job.directoryName)
                    || job.items.contains {
                        $0.outputName.map { !Self.isSafeComponent($0) } ?? false
                    }
            }
        }
        removeOrphanedStaging()
    }

    var exports: [LedgerExportJob] { contents.exports }
    var transfers: [LedgerTransferJob] { contents.transfers }

    func directory(for job: LedgerExportJob) -> URL {
        stagingRoot.appendingPathComponent(job.directoryName, isDirectory: true)
    }

    /// Where a transfer keeps its verified import snapshot.
    func stagingDirectory(for transfer: LedgerTransferJob) -> URL {
        stagingRoot.appendingPathComponent(
            "Transfer-\(transfer.id.uuidString)", isDirectory: true)
    }

    func export(_ id: UUID) -> LedgerExportJob? { contents.exports.first { $0.id == id } }

    func save(_ job: LedgerExportJob) throws {
        guard Self.isSafeComponent(job.directoryName),
            job.items.allSatisfy({ $0.outputName.map(Self.isSafeComponent) ?? true })
        else { throw CocoaError(.fileReadInvalidFileName) }
        var updated = contents
        if let index = updated.exports.firstIndex(where: { $0.id == job.id }) {
            updated.exports[index] = job
        } else {
            updated.exports.append(job)
        }
        try persist(updated)
    }

    /// Applies `change` to a recorded job. A job already removed is left removed.
    func update(_ id: UUID, _ change: (inout LedgerExportJob) -> Void) throws {
        guard var job = export(id) else { return }
        change(&job)
        try save(job)
    }

    /// Forgets the job. The caller removes its staging directory.
    func removeExport(_ id: UUID) {
        guard export(id) != nil else { return }
        var updated = contents
        updated.exports.removeAll { $0.id == id }
        try? persist(updated)
    }

    func save(_ transfer: LedgerTransferJob) throws {
        var updated = contents
        if let index = updated.transfers.firstIndex(where: { $0.id == transfer.id }) {
            updated.transfers[index] = transfer
        } else {
            updated.transfers.append(transfer)
        }
        try persist(updated)
    }

    func removeTransfer(_ id: UUID) {
        guard contents.transfers.contains(where: { $0.id == id }) else { return }
        var updated = contents
        updated.transfers.removeAll { $0.id == id }
        try? persist(updated)
    }

    private func persist(_ updated: Contents) throws {
        guard !isUnsupported else { throw CocoaError(.fileWriteUnknown) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(updated).write(to: fileURL, options: .atomic)
        contents = updated
        didPersist?()
    }

    private func removeOrphanedStaging() {
        let owned = Set(
            contents.exports.map(\.directoryName)
                + contents.transfers.map { stagingDirectory(for: $0).lastPathComponent })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        for name in names where !owned.contains(name) {
            try? FileManager.default.removeItem(at: stagingRoot.appendingPathComponent(name))
        }
    }

    private nonisolated static func isSafeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }
}
