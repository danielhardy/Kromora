import Foundation
import Photos
import PhotosUI
import Synchronization
import SwiftUI
import UniformTypeIdentifiers

struct PhotosImportProgress: Equatable, Sendable {
    enum Phase: String, Sendable {
        case transferring
        case inserting

        var label: String {
            switch self {
            case .transferring: return "Transferring"
            case .inserting: return "Adding"
            }
        }
    }

    let total: Int
    var processed: Int
    var imported: Int
    var duplicates: Int
    var skipped: Int
    var failed: Int
    var currentName: String?
    var phase: Phase
    /// Byte progress (0...1) of the item currently transferring, when the provider reports it,
    /// such as while an iCloud original downloads. Nil between items and for local transfers.
    var transferFraction: Double?

    var fraction: Double {
        guard total > 0 else { return 1 }
        let current = phase == .transferring ? (transferFraction ?? 0) : 0
        return min(1, (Double(processed) + current) / Double(total))
    }
}

/// A confirmed photo that the Library shows as a loading skeleton. Presentation only: it is never
/// written to the package and is not a library asset.
struct PhotosImportPendingItem: Identifiable, Equatable, Sendable {
    let ordinal: Int
    let name: String
    /// The grid asset once the package committed this photo. The skeleton stays until a window
    /// containing that commit is published, so the Library never shows a gap between the two.
    var assetID: PhotoAssetID?
    var isPublished = false

    var id: Int { ordinal }
}

/// The value that crosses the Photos picker/UI boundary. The picker item itself stays inside the
/// provider so the import workflow can be exercised with a deterministic test provider.
struct PhotosImportSelection: Equatable, Sendable {
    let ordinal: Int
    let localIdentifier: String?
    /// The resolved display name, stamped by `PhotosImportNaming.resolve` so the review sheet and
    /// the import agree. Nil until resolved.
    var name: String? = nil
}

/// The small provider boundary needed by the import workflow. Production code adapts
/// `PhotosPickerItem`; tests can provide bytes, names, failures, and cancellation behavior without
/// constructing PhotosUI objects.
@MainActor
protocol PhotosImportProviding: AnyObject {
    /// Settles PhotoKit authorization before names are resolved: the picker's private access does
    /// not authorize PhotoKit, so a lookup made before the first grant cannot see the original
    /// filename. The default does nothing.
    func prepareForNaming() async
    /// Whether Photos access is off, so originals cannot be read. Meaningful after
    /// `prepareForNaming` has asked.
    var isAccessDenied: Bool { get }
    func originalFilename(for selection: PhotosImportSelection) -> String?
    /// The asset's capture date, used to name items whose original filename is unavailable.
    func captureDate(for selection: PhotosImportSelection) -> Date?
    func transferData(for selection: PhotosImportSelection) async throws -> Data?
    /// Like `transferData(for:)`, reporting the item's transfer fraction (0...1) as it advances.
    /// Providers deliver monotonic, bounded updates on the main actor; the default reports none.
    func transferData(
        for selection: PhotosImportSelection,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> Data?
    /// Transfers the original for review inspection. A provider may keep the transferred file so
    /// the import's later `transferData` reuses it instead of fetching the original again.
    func inspectionData(for selection: PhotosImportSelection) async throws -> Data?
    func inspectionFile(for selection: PhotosImportSelection) async throws -> URL?
    /// Transfers an original to a caller-owned scratch file. Package imports use this path so
    /// neither review nor insertion materializes the original as a `Data` value.
    func transferFile(for selection: PhotosImportSelection, to file: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> Bool
    /// Drops any retained review transfers except the given ordinals. Review calls it on cancel
    /// (keeping none) and on confirm (keeping the chosen items).
    func discardRetainedTransfers(keeping ordinals: Set<Int>)
}

@MainActor
protocol FileBackedPhotosImportProviding: PhotosImportProviding {}

extension PhotosImportProviding {
    func prepareForNaming() async {}
    var isAccessDenied: Bool { false }
    func captureDate(for selection: PhotosImportSelection) -> Date? { nil }
    func transferData(
        for selection: PhotosImportSelection,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> Data? {
        try await transferData(for: selection)
    }
    func inspectionData(for selection: PhotosImportSelection) async throws -> Data? {
        try await transferData(for: selection)
    }
    func inspectionFile(for selection: PhotosImportSelection) async throws -> URL? { nil }
    func transferFile(for selection: PhotosImportSelection, to file: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> Bool {
        guard let data = try await transferData(for: selection, progress: progress) else { return false }
        try data.write(to: file, options: .atomic)
        return true
    }
    func discardRetainedTransfers(keeping ordinals: Set<Int>) {}
}

/// The PhotosUI/Photos implementation of the provider boundary. Filename lookup intentionally
/// remains here because it is provider metadata, not durable collection policy.
@MainActor
final class PhotosPickerImportProvider: FileBackedPhotosImportProviding {
    /// Review stops transferring once it holds this many bytes of originals; see
    /// `PhotosReviewTransferCache`.
    static let retainedByteLimit = PhotosReviewTransferCache.defaultByteLimit

    private let items: [PhotosPickerItem]
    private let cache = PhotosReviewTransferCache()

    init(items: [PhotosPickerItem]) {
        self.items = items
    }

    func prepareForNaming() async {
        // The picker's private access does not authorize PhotoKit, so an unauthorized fetch yields
        // no original filename. Without one, names fall back to an extensionless "Photo …" that
        // `ManagedFileAdmission` rejects as unsupported on the file route and review inspection
        // flags as mismatched. This runs only after the user chose items to import, so the prompt
        // stays scoped to the Photos import feature (KRMA-991, KRMA-1331).
        _ = await Self.photoKitStatus()
    }

    var isAccessDenied: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .denied || status == .restricted
    }

    func originalFilename(for selection: PhotosImportSelection) -> String? {
        Self.originalResource(for: selection)?.originalFilename
    }

    func captureDate(for selection: PhotosImportSelection) -> Date? {
        guard let identifier = selection.localIdentifier else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
            .firstObject?.creationDate
    }

    /// Consumes a transfer retained by review when there is one; the file is unlinked immediately
    /// and the mapping keeps it readable, so nothing outlives the import.
    func transferData(for selection: PhotosImportSelection) async throws -> Data? {
        try await transferData(for: selection, progress: { _ in })
    }

    func transferFile(for selection: PhotosImportSelection, to file: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> Bool {
        if cache.consumeFile(ordinal: selection.ordinal, to: file) { return true }
        let resource = try await Self.resolveOriginalResource(for: selection)
        try await Self.writeOriginal(resource, to: file, progress: progress)
        return true
    }

    func transferData(
        for selection: PhotosImportSelection,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> Data? {
        if let data = cache.consume(ordinal: selection.ordinal) { return data }
        let resource = try await Self.resolveOriginalResource(for: selection)
        let directory = Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("original")
        try await Self.writeOriginal(resource, to: file, progress: progress)
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    func inspectionData(for selection: PhotosImportSelection) async throws -> Data? {
        guard let file = try await inspectionFile(for: selection) else { return nil }
        return try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    func inspectionFile(for selection: PhotosImportSelection) async throws -> URL? {
        guard try await cache.inspectFile(
            ordinal: selection.ordinal,
            fileExtension: selection.name.map { ($0 as NSString).pathExtension } ?? "",
            fetch: { file in
            let resource = try await Self.resolveOriginalResource(for: selection)
            try await Self.writeOriginal(resource, to: file)
        }) else { return nil }
        return cache.fileURL(ordinal: selection.ordinal)
    }

    func discardRetainedTransfers(keeping ordinals: Set<Int>) {
        cache.discard(keeping: ordinals)
    }

    /// The camera original, never an edited rendition. A RAW+JPEG pair exposes the RAW as
    /// `.alternatePhoto` and the JPEG as `.photo`; `.fullSizePhoto` is the edited render and is
    /// deliberately never used (KRMA-1031).
    private static func originalResource(for selection: PhotosImportSelection) -> PHAssetResource? {
        guard let identifier = selection.localIdentifier,
            let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { return nil }
        return originalResource(of: asset)
    }

    private static func originalResource(of asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
            .filter { !$0.originalFilename.isEmpty }
        if let raw = resources.first(where: {
            $0.type == .alternatePhoto && UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true
        }) {
            return raw
        }
        return resources.first(where: { $0.type == .photo })
    }

    /// The current PhotoKit status, asking once when it has not been determined.
    private static func photoKitStatus() async -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .notDetermined else { return status }
        return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Looks the original up, naming the first failing boundary: PhotoKit authorization, asset
    /// lookup, or the asset having no original resource. The picker's private access does not
    /// authorize PhotoKit, so an unauthorized fetch silently returns nothing (KRMA-991).
    private static func resolveOriginalResource(
        for selection: PhotosImportSelection
    ) async throws -> PHAssetResource {
        guard selection.localIdentifier != nil else { throw PhotosOriginalError.missingIdentifier }
        let status = await photoKitStatus()
        let asset = selection.localIdentifier.flatMap {
            PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject
        }
        let resource = asset.flatMap(originalResource(of:))
        if let failure = PhotosOriginalError.lookupFailure(
            authorized: status == .authorized || status == .limited,
            limited: status == .limited,
            hasIdentifier: selection.localIdentifier != nil,
            assetFound: asset != nil, resourceFound: resource != nil
        ) { throw failure }
        return resource!
    }

    private static func scratchDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraPhotosImport-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Streams the original to `file`, allowing iCloud download.
    /// `progress` is throttled to whole-percent steps and delivered on the main actor.
    private static func writeOriginal(
        _ resource: PHAssetResource, to file: URL,
        progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = PhotosDownloadProgress.handler(deliveringTo: progress)
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
        } catch {
            throw PhotosOriginalError.unavailable(error.localizedDescription)
        }
        try Task.checkCancellation()
    }
}

/// Builds the PhotoKit download progress handler. PhotoKit calls it on its XPC queue, so it must be
/// nonisolated: declared outside any `@MainActor` type, a closure literal cannot inherit main-actor
/// isolation and trap at the runtime executor check. Percent steps are throttled to whole,
/// strictly increasing values and delivered to `deliver` on the main actor. Internal so tests can
/// invoke the production closure from a non-main queue.
enum PhotosDownloadProgress {
    static func handler(
        deliveringTo deliver: @escaping @MainActor @Sendable (Double) -> Void
    ) -> @Sendable (Double) -> Void {
        let lastPercent = Mutex(-1)
        return { fraction in
            let percent = Int((min(1, max(0, fraction)) * 100).rounded(.down))
            let advanced = lastPercent.withLock { last in
                guard percent > last else { return false }
                last = percent
                return true
            }
            guard advanced else { return }
            Task { @MainActor in deliver(Double(percent) / 100) }
        }
    }
}

/// Review's retained originals. Every item the cache transfers is kept until import consumes it
/// or review discards it, so an imported original is fetched once. The disk cost is bounded by
/// refusing to start another transfer once `byteLimit` is held: later items are not inspected
/// (they stay untagged in review) and are transferred a single time, at import. The bound can be
/// exceeded by at most the one item whose transfer crossed it.
@MainActor
final class PhotosReviewTransferCache {
    static let defaultByteLimit: Int64 = 2 << 30

    let byteLimit: Int64
    private let directory: URL
    private var entries: [Int: (url: URL, bytes: Int64)] = [:]
    private(set) var retainedBytes: Int64 = 0

    init(byteLimit: Int64 = PhotosReviewTransferCache.defaultByteLimit, directory: URL? = nil) {
        self.byteLimit = byteLimit
        self.directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraPhotosReview-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var retainedOrdinals: Set<Int> { Set(entries.keys) }

    /// The retained original for review, transferring it with `fetch` when it is not held. Nil
    /// when the budget is spent, without transferring anything.
    func fileURL(ordinal: Int) -> URL? { entries[ordinal]?.url }

    func inspectFile(
        ordinal: Int, fileExtension: String = "", fetch: (URL) async throws -> Void
    ) async throws -> Bool {
        if entries[ordinal] != nil { return true }
        guard retainedBytes < byteLimit else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = fileExtension.isEmpty ? String(ordinal) : "\(ordinal).\(fileExtension)"
        let file = directory.appendingPathComponent(filename)
        do {
            try await fetch(file)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard bytes > 0 else {
            try? FileManager.default.removeItem(at: file)
            return false
        }
        if let previous = entries.updateValue((file, bytes), forKey: ordinal) {
            retainedBytes -= previous.bytes
        }
        retainedBytes += bytes
        return true
    }

    func inspect(ordinal: Int, fetch: (URL) async throws -> Void) async throws -> Data? {
        guard try await inspectFile(ordinal: ordinal, fetch: fetch), let url = fileURL(ordinal: ordinal)
        else { return nil }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// Hands the retained original to import and unlinks it; the mapping keeps it readable.
    func consume(ordinal: Int) -> Data? {
        guard let entry = entries.removeValue(forKey: ordinal) else { return nil }
        retainedBytes -= entry.bytes
        defer { try? FileManager.default.removeItem(at: entry.url) }
        return try? Data(contentsOf: entry.url, options: .mappedIfSafe)
    }

    func consumeFile(ordinal: Int, to destination: URL) -> Bool {
        guard let entry = entries.removeValue(forKey: ordinal) else { return false }
        retainedBytes -= entry.bytes
        do {
            try FileManager.default.moveItem(at: entry.url, to: destination)
            return true
        } catch {
            try? FileManager.default.removeItem(at: entry.url)
            return false
        }
    }

    func discard(keeping ordinals: Set<Int>) {
        for (ordinal, entry) in entries where !ordinals.contains(ordinal) {
            try? FileManager.default.removeItem(at: entry.url)
            entries[ordinal] = nil
            retainedBytes -= entry.bytes
        }
        if entries.isEmpty { try? FileManager.default.removeItem(at: directory) }
    }
}

enum PhotosOriginalError: LocalizedError, Equatable {
    case accessDenied
    case missingIdentifier
    case assetNotFound(limitedAccess: Bool)
    case noOriginalResource
    case unavailable(String)

    /// The first failing lookup boundary, or nil when the original resource was found.
    static func lookupFailure(
        authorized: Bool, limited: Bool, hasIdentifier: Bool, assetFound: Bool, resourceFound: Bool
    ) -> Self? {
        guard authorized else { return .accessDenied }
        guard hasIdentifier, assetFound else { return .assetNotFound(limitedAccess: limited) }
        return resourceFound ? nil : .noOriginalResource
    }

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Kromora does not have access to Photos. Allow it in System Settings > Privacy & Security > Photos, then import again."
        case .missingIdentifier:
            return "Photos did not provide an asset identifier. Reselect this photo using the Photos library picker."
        case .assetNotFound(let limited):
            return limited
                ? "This photo is outside the set Kromora may access. Choose Full Access in System Settings > Privacy & Security > Photos, then import again."
                : "Photos could not find this item. It may have been deleted or is not available in the system photo library."
        case .noOriginalResource:
            return "Photos has no original file for this item, so it was not imported."
        case .unavailable(let detail):
            return "The original could not be retrieved from Photos or iCloud (\(detail))."
        }
    }
}

/// A provider failure is item-local: the controller records it and continues with the remaining
/// selections so successful originals are never discarded because a later transfer failed.
struct PhotosImportFailure: Equatable, Sendable {
    let ordinal: Int
    let name: String
    let reason: String
}

/// Application-side sink for the Photos import workflow. It admits durable payloads and owns the
/// source-load side effect; it does not own transfer progress or provider errors.
@MainActor
protocol PhotosImportDestination: AnyObject {
    /// Package mode hashes while staging on the package-I/O lane; the Photos payload must not be
    /// walked a second time on the main actor merely to prepare a legacy cache key.
    var packageImportDoesNotNeedDigest: Bool { get }
    func preparePhotosImport(totalCount: Int)
    func insertPhotosImport(
        _ item: ImageCollection.PhotoImportItem, ordinal: Int
    ) -> PhotosImportInsertionOutcome
    func recordPhotosImportFailureDestination(name: String, ordinal: Int?, reason: String)
    /// A photo was committed; make it visible without waiting for the batch to finish.
    func publishPhotosImportCommits()
    func finishPhotosImportDestination(summary: ImportOutcomeSummary)
}

extension PhotosImportDestination {
    var packageImportDoesNotNeedDigest: Bool { false }
    func publishPhotosImportCommits() {}
}

/// Optional asynchronous destination hook used by package mode. The compatibility destination
/// remains synchronous for the legacy managed-folder path and for small deterministic tests.
@MainActor
protocol AsyncPhotosImportDestination: AnyObject {
    func insertPhotosImportAsync(
        _ item: ImageCollection.PhotoImportItem, ordinal: Int
    ) async -> PhotosImportInsertionOutcome
    func insertPhotosImportFileAsync(name: String, fileURL: URL, localIdentifier: String?, ordinal: Int)
        async -> PhotosImportInsertionOutcome
}

enum PhotosImportInsertionOutcome: Equatable, Sendable {
    case inserted(String)
    case duplicate(String)
    case failed(String)
}

/// Coordinates Photos provider interaction and the streamed durable import boundary. The view only
/// creates selections, supplies a provider, and forwards cancellation; all asynchronous item
/// iteration, hashing, progress, and failure handling lives here.
///
/// Migrated to Observation (KRMA-521): progress publishes through this object's own boundary.
/// Views observe the coordinator directly through `@Bindable` so import progress never passes
/// through AppViewModel's former root notification fan-in.
@MainActor
@Observable
final class PhotosImportCoordinator {
    /// Admission decodes with ImageIO and `CIRAWFilter`, so it runs off the main actor.
    @concurrent private static func fileAdmissionFailure(_ file: URL) async -> String? {
        ManagedFileAdmission.failureReason(forFileAt: file)
    }

    @concurrent private static func contentDigest(of data: Data) async -> String {
        PhotoAssetID.contentDigest(data)
    }

    private(set) var progress: PhotosImportProgress?
    private(set) var failures: [PhotosImportFailure] = []
    private(set) var wasCancelled = false
    /// Confirmed photos not yet visible in the Library, in import order.
    private(set) var pendingItems: [PhotosImportPendingItem] = []
    /// Photos this import committed, whose thumbnails fade in as they arrive.
    private(set) var arrivedAssetIDs: Set<PhotoAssetID> = []

    weak var destination: (any PhotosImportDestination)?
    private var task: Task<Void, Never>?
    private var operationID = UUID()
    @ObservationIgnored private var activeTransferID: UUID?
    var onStatus: ((String) -> Void)?
    var onProgress: ((PhotosImportProgress?) -> Void)?

    init(destination: (any PhotosImportDestination)? = nil) {
        self.destination = destination
    }

    func start(
        selections: [PhotosImportSelection],
        provider: any PhotosImportProviding
    ) {
        task?.cancel()
        let currentOperationID = UUID()
        operationID = currentOperationID
        activeTransferID = nil
        failures = []
        wasCancelled = false

        let selections = PhotosImportNaming.resolve(selections, provider: provider)
        pendingItems = selections.map {
            PhotosImportPendingItem(ordinal: $0.ordinal, name: $0.name ?? "Photo \($0.ordinal + 1)")
        }
        arrivedAssetIDs = []
        begin(totalCount: selections.count)

        task = Task { @MainActor [weak self] in
            guard let self else { return }
            var wasCancelled = false

            for selection in selections {
                guard self.isCurrent(currentOperationID) else { return }
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }

                let name = selection.name ?? "Photo \(selection.ordinal + 1)"
                self.updatePhase(.transferring, name: name)

                var transferInterval = KromoraSignpostInterval(
                    .photoTransfer,
                    context: KromoraTraceContext(
                        sourceFingerprint: selection.localIdentifier ?? "ordinal:\(selection.ordinal)",
                        quality: "photosImport"
                    )
                )

                let transferID = UUID()
                self.activeTransferID = transferID
                do {
                if self.destination?.packageImportDoesNotNeedDigest == true,
                   provider is any FileBackedPhotosImportProviding {
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("KromoraPhotosItem-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let file = directory.appendingPathComponent(name)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let transferred = try await provider.transferFile(for: selection, to: file) { [weak self] fraction in
                        self?.updateTransfer(fraction, operationID: currentOperationID, transferID: transferID)
                    }
                    self.endTransfer(transferID)
                    transferInterval.end()
                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }
                    guard transferred else {
                        self.recordFailure(name: name, ordinal: selection.ordinal,
                            reason: "Photos returned no transferable original.", outcome: .skipped)
                        continue
                    }
                    if let reason = await Self.fileAdmissionFailure(file) {
                        self.recordFailure(name: name, ordinal: selection.ordinal, reason: reason, outcome: .skipped)
                        continue
                    }
                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }
                    let outcome: PhotosImportInsertionOutcome?
                    if let destination = self.destination as? any AsyncPhotosImportDestination {
                        outcome = await destination.insertPhotosImportFileAsync(
                            name: name, fileURL: file, localIdentifier: selection.localIdentifier,
                            ordinal: selection.ordinal
                        )
                    } else {
                        outcome = .failed("The import destination does not accept file-backed Photos originals.")
                    }
                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }
                    self.appendFile(outcome: outcome, name: name, ordinal: selection.ordinal)
                    continue
                }
                    let data = try await provider.transferData(for: selection) { [weak self] fraction in
                        self?.updateTransfer(
                            fraction, operationID: currentOperationID, transferID: transferID
                        )
                    }
                    self.endTransfer(transferID)
                    guard let data else {
                        transferInterval.end()
                        guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                            wasCancelled = true
                            break
                        }
                        self.recordFailure(
                            name: name, ordinal: selection.ordinal,
                            reason: "Photos returned no transferable data.", outcome: .skipped
                        )
                        continue
                    }
                    transferInterval.end()

                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }

                    if let reason = OriginalFileTypeCheck.mismatchReason(name: name, data: data) {
                        self.recordFailure(
                            name: name, ordinal: selection.ordinal, reason: reason, outcome: .skipped
                        )
                        continue
                    }

                    // Legacy folder imports share this digest with source/thumbnail identity.
                    // Package imports compute their digest in the detached package staging pass.
                    let contentDigest: String?
                    if self.destination?.packageImportDoesNotNeedDigest == true {
                        contentDigest = nil
                    } else {
                        contentDigest = await Self.contentDigest(of: data)
                    }

                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }

                    await self.appendAsync(
                        ImageCollection.PhotoImportItem(
                            name: name,
                            data: data,
                            localIdentifier: selection.localIdentifier,
                            contentDigest: contentDigest,
                            calculateContentDigest: contentDigest != nil
                        ),
                        ordinal: selection.ordinal,
                        operationID: currentOperationID
                    )
                } catch is CancellationError {
                    self.endTransfer(transferID)
                    transferInterval.end()
                    wasCancelled = true
                    break
                } catch {
                    self.endTransfer(transferID)
                    transferInterval.end()
                    guard self.isCurrent(currentOperationID), !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }
                    self.recordFailure(
                        name: name,
                        ordinal: selection.ordinal,
                        reason: error.localizedDescription
                    )
                }
            }

            provider.discardRetainedTransfers(keeping: [])
            guard self.isCurrent(currentOperationID) else { return }
            wasCancelled = wasCancelled || Task.isCancelled
            self.finish(cancelled: wasCancelled, operationID: currentOperationID)
            guard self.isCurrent(currentOperationID) else { return }
            self.wasCancelled = wasCancelled
            self.task = nil
        }
    }

    func begin(totalCount: Int) {
        destination?.preparePhotosImport(totalCount: totalCount)
        progress = PhotosImportProgress(
            total: max(0, totalCount), processed: 0, imported: 0, duplicates: 0, skipped: 0,
            failed: 0,
            currentName: nil, phase: .transferring
        )
        onProgress?(progress)
        if let progress { onStatus?("Importing Photos 0/\(progress.total)…") }
    }

    func updatePhase(_ phase: PhotosImportProgress.Phase, name: String) {
        guard var progress else { return }
        progress.phase = phase
        progress.currentName = name
        progress.transferFraction = nil
        self.progress = progress
        onProgress?(progress)
        onStatus?("\(phase.label) \(name)  \(progress.processed)/\(progress.total)…")
    }

    /// Records the current item's transfer fraction. Late or out-of-order updates (from a finished,
    /// cancelled, or superseded item) are ignored and the value never moves backwards.
    func updateTransfer(_ fraction: Double, operationID: UUID, transferID: UUID) {
        guard isCurrent(operationID), activeTransferID == transferID else { return }
        guard var progress, progress.phase == .transferring, !Task.isCancelled else { return }
        let clamped = min(1, max(0, fraction))
        guard clamped > (progress.transferFraction ?? -1) else { return }
        progress.transferFraction = clamped
        self.progress = progress
        onProgress?(progress)
        let percent = Int((clamped * 100).rounded(.down))
        onStatus?(
            "Transferring \(progress.currentName ?? "")  \(percent)%  "
                + "\(progress.processed)/\(progress.total)…"
        )
    }

    private func endTransfer(_ transferID: UUID) {
        if activeTransferID == transferID { activeTransferID = nil }
    }

    func append(_ item: ImageCollection.PhotoImportItem, ordinal: Int) {
        append(outcome: destination?.insertPhotosImport(item, ordinal: ordinal), item: item, ordinal: ordinal)
    }

    private func append(outcome: PhotosImportInsertionOutcome?, item: ImageCollection.PhotoImportItem, ordinal: Int) {
        guard var progress else { return }
        updatePhase(.inserting, name: item.name)
        let outcome = outcome ?? .failed("The import destination is no longer available.")
        progress = self.progress ?? progress
        progress.processed += 1
        settle(ordinal: ordinal, outcome: outcome)
        switch outcome {
        case .inserted:
            progress.imported += 1
        case .duplicate:
            progress.duplicates += 1
        case .failed(let reason):
            progress.failed += 1
            failures.append(.init(ordinal: ordinal, name: item.name, reason: reason))
            destination?.recordPhotosImportFailureDestination(
                name: item.name, ordinal: ordinal, reason: reason
            )
        }
        progress.currentName = item.name
        progress.phase = .transferring
        progress.transferFraction = nil
        self.progress = progress
        onProgress?(progress)
        let label: String
        switch outcome {
        case .inserted: label = "Imported"
        case .duplicate: label = "Duplicate"
        case .failed: label = "Failed"
        }
        onStatus?("\(label) \(progress.processed)/\(progress.total)  \(item.name)…")
    }

    private func appendFile(outcome: PhotosImportInsertionOutcome?, name: String, ordinal: Int) {
        guard var progress else { return }
        updatePhase(.inserting, name: name)
        progress = self.progress ?? progress
        progress.processed += 1
        let outcome = outcome ?? .failed("The import destination is no longer available.")
        settle(ordinal: ordinal, outcome: outcome)
        switch outcome {
        case .inserted: progress.imported += 1
        case .duplicate: progress.duplicates += 1
        case .failed(let reason):
            progress.failed += 1
            failures.append(.init(ordinal: ordinal, name: name, reason: reason))
            destination?.recordPhotosImportFailureDestination(name: name, ordinal: ordinal, reason: reason)
        }
        progress.currentName = name
        progress.phase = .transferring
        progress.transferFraction = nil
        self.progress = progress
        onProgress?(progress)
    }

    private func appendAsync(
        _ item: ImageCollection.PhotoImportItem, ordinal: Int, operationID: UUID
    ) async {
        let outcome: PhotosImportInsertionOutcome?
        if let destination = destination as? any AsyncPhotosImportDestination {
            outcome = await destination.insertPhotosImportAsync(item, ordinal: ordinal)
        } else {
            outcome = destination?.insertPhotosImport(item, ordinal: ordinal)
        }
        guard isCurrent(operationID), !Task.isCancelled else { return }
        append(outcome: outcome, item: item, ordinal: ordinal)
    }

    func recordFailure(
        name: String, ordinal: Int? = nil, reason: String,
        outcome: PhotosImportFailureOutcome = .failed
    ) {
        guard var progress else { return }
        if let ordinal { pendingItems.removeAll { $0.ordinal == ordinal } }
        failures.append(PhotosImportFailure(ordinal: ordinal ?? progress.processed, name: name, reason: reason))
        destination?.recordPhotosImportFailureDestination(
            name: name, ordinal: ordinal, reason: reason
        )
        progress.processed += 1
        switch outcome {
        case .skipped: progress.skipped += 1
        case .failed: progress.failed += 1
        }
        progress.currentName = name
        progress.phase = .transferring
        progress.transferFraction = nil
        self.progress = progress
        onProgress?(progress)
        onStatus?(
            "\(outcome == .skipped ? "Skipped" : "Failed") \(name)  "
                + "\(progress.processed)/\(progress.total)…"
        )
    }

    func recordSkipped(name: String, ordinal: Int? = nil, reason: String) {
        recordFailure(name: name, ordinal: ordinal, reason: reason, outcome: .skipped)
    }

    /// An inserted photo keeps its skeleton until the grid publishes it; every other outcome
    /// removes the skeleton at once.
    private func settle(ordinal: Int, outcome: PhotosImportInsertionOutcome) {
        let index = pendingItems.firstIndex { $0.ordinal == ordinal }
        guard case .inserted(let id) = outcome else {
            if let index { pendingItems.remove(at: index) }
            return
        }
        let assetID = PhotoAssetID(rawValue: id)
        if let index { pendingItems[index].assetID = assetID }
        arrivedAssetIDs.insert(assetID)
        destination?.publishPhotosImportCommits()
    }

    /// Committed photos are now queryable; the next published window shows them.
    func markCommittedPendingItemsPublished() {
        for index in pendingItems.indices where pendingItems[index].assetID != nil {
            pendingItems[index].isPublished = true
        }
    }

    /// A Library window was published: skeletons of photos it can show go away.
    func removePublishedPendingItems() {
        guard pendingItems.contains(where: \.isPublished) else { return }
        pendingItems.removeAll(where: \.isPublished)
    }

    func removeAllPendingItems() {
        pendingItems = []
    }

    func finish(cancelled: Bool, operationID: UUID? = nil) {
        if let operationID, !isCurrent(operationID) { return }
        pendingItems.removeAll { $0.assetID == nil }
        guard let progress else {
            destination?.finishPhotosImportDestination(
                summary: ImportOutcomeSummary(total: 0, cancelled: cancelled)
            )
            return
        }
        let summary = ImportOutcomeSummary(
            total: progress.total,
            imported: progress.imported,
            duplicates: progress.duplicates,
            skipped: progress.skipped,
            failed: progress.failed,
            failureReasons: failures.map { "\($0.name): \($0.reason)" },
            cancelled: cancelled
        )
        destination?.finishPhotosImportDestination(summary: summary)
        if let operationID, !isCurrent(operationID) { return }
        onStatus?(summary.status(prefix: "Photos import"))
        self.progress = nil
        onProgress?(nil)
    }

    func cancel() {
        activeTransferID = nil
        pendingItems.removeAll { $0.assetID == nil }
        task?.cancel()
    }

    func shutdown() async {
        operationID = UUID()
        let current = task
        current?.cancel()
        if let current { await current.value }
        task = nil
        destination = nil
        progress = nil
        pendingItems = []
        onProgress?(nil)
    }

    private func isCurrent(_ id: UUID) -> Bool {
        operationID == id
    }

}

enum PhotosImportFailureOutcome: Equatable {
    case skipped
    case failed
}
