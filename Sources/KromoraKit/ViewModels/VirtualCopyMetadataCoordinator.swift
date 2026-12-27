import Foundation
import Observation

/// What the inspector needs to know about the active photo's copy relationship.
enum VirtualCopyPresentation: Equatable, Sendable {
    /// No source, or the relationship has not been read yet. Presents nothing and disables the action.
    case unknown
    /// The package record exists; `copyOf` is the parent for a virtual copy and nil for an original.
    case available(copyOf: PortablePhotoAssetID?, spaceEstimate: VirtualCopySpaceEstimate?)
}

struct VirtualCopySpaceEstimate: Equatable, Sendable {
    let requiredBytes: UInt64
    let availableBytes: UInt64?

    /// Matches the importer's preflight. An unknown capacity does not block; the import decides.
    var hasRoom: Bool { availableBytes.map { requiredBytes <= $0 } ?? true }

    var message: String {
        let required = ByteCountFormatter.string(fromByteCount: Int64(clamping: requiredBytes), countStyle: .file)
        guard let availableBytes else { return "Requires about \(required) of free space" }
        let available = ByteCountFormatter.string(fromByteCount: Int64(clamping: availableBytes), countStyle: .file)
        guard hasRoom else {
            return "Not enough free space: a copy needs about \(required); \(available) available"
        }
        return "Requires about \(required); \(available) available"
    }
}

/// Owns the presentation snapshot behind `AppViewModel.virtualCopySourceDescription` and
/// `canCreateVirtualCopy`. The package record is read once per active-asset change, and again on
/// an explicit `refresh()`, off the main actor, so view getters stay pure in-memory reads. The snapshot is presentation only: the
/// create command still validates against package truth.
@MainActor
@Observable
final class VirtualCopyMetadataCoordinator {
    typealias Reader = @Sendable (PortablePhotoAssetID) async -> VirtualCopyPresentation

    private(set) var presentation: VirtualCopyPresentation = .unknown
    @ObservationIgnored private let reader: Reader
    @ObservationIgnored private var assetID: PortablePhotoAssetID?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isShutDown = false

    init(reader: @escaping Reader) {
        self.reader = reader
    }

    /// Reads the record off the main actor. Missing or invalid records are unavailable.
    static func packageReader(_ package: PortableLibraryPackage) -> Reader {
        { assetID in
            await readPresentation(package, assetID)
        }
    }

    @concurrent private static func readPresentation(
        _ package: PortableLibraryPackage, _ assetID: PortablePhotoAssetID
    ) async -> VirtualCopyPresentation {
        guard let record = try? package.readAssetRecord(for: assetID) else {
            return .unknown
        }
        guard let sourceURL = try? package.embeddedSourceURL(for: record),
              let fileSize = try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              fileSize >= 0 else {
            return .available(copyOf: record.copyOfAssetID, spaceEstimate: nil)
        }
        let capacity = try? package.rootURL.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
        let availableBytes = capacity.flatMap { $0 > 0 ? UInt64($0) : nil }
        return .available(
            copyOf: record.copyOfAssetID,
            spaceEstimate: .init(requiredBytes: UInt64(fileSize), availableBytes: availableBytes)
        )
    }

    var sourceDescription: String? {
        guard case .available(let parent?, _) = presentation else { return nil }
        return "Virtual copy of \(parent.raw.prefix(8))"
    }

    var spaceEstimate: VirtualCopySpaceEstimate? {
        guard case .available(_, let estimate) = presentation else { return nil }
        return estimate
    }

    var canCreate: Bool {
        if case .available = presentation { return true }
        return false
    }

    /// Call when the active package asset changes. Repeated calls for the same asset do not reread.
    func activeAssetChanged(to newID: PortablePhotoAssetID?) {
        guard !isShutDown, newID != assetID else { return }
        assetID = newID
        generation &+= 1
        task?.cancel()
        task = nil
        setPresentation(.unknown)
        guard let newID else { return }
        read(newID)
    }

    /// Free space changes without the asset changing. Keeps the current snapshot while rereading.
    func refresh() {
        guard !isShutDown, let assetID else { return }
        generation &+= 1
        task?.cancel()
        read(assetID)
    }

    private func read(_ id: PortablePhotoAssetID) {
        let expected = generation
        let reader = self.reader
        task = Task { [weak self] in
            let result = await reader(id)
            guard let self, !Task.isCancelled, self.generation == expected, !self.isShutDown
            else { return }
            self.setPresentation(result)
        }
    }

    var pendingReadForTest: Task<Void, Never>? { task }

    /// Rejects late publication and waits for an in-flight read.
    func shutdown() async {
        isShutDown = true
        generation &+= 1
        assetID = nil
        let pending = task
        task = nil
        pending?.cancel()
        setPresentation(.unknown)
        await pending?.value
    }

    private func setPresentation(_ value: VirtualCopyPresentation) {
        guard value != presentation else { return }
        presentation = value
    }
}
