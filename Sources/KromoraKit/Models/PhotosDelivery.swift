import Foundation
import Photos
import Synchronization

/// The user-facing states relevant to adding an export to Photos.
enum PhotosAuthorizationState: String, Codable, Sendable, Equatable {
    case notDetermined
    case restricted
    case denied
    case authorized
    case limited

    #if os(macOS)
        private static let systemName = "macOS"
        private static let settingsName = "System Settings"
    #else
        private static let systemName = "iOS"
        private static let settingsName = "Settings"
    #endif

    var recoveryMessage: String? {
        switch self {
        case .authorized:
            return nil
        case .notDetermined:
            return "Allow Kromora to add photos when \(Self.systemName) asks for Photos access, then retry."
        case .denied:
            return "Photos access is denied. Enable Kromora in \(Self.settingsName) > Privacy & Security > Photos, then retry."
        case .restricted:
            return "Photos access is restricted by \(Self.systemName) or device policy and cannot be changed in Kromora."
        case .limited:
            return "Photos access is limited. Review Kromora’s Photos access in \(Self.settingsName), then retry."
        }
    }
}

/// A policy for the optional post-export Photos delivery. It carries no PhotoKit objects.
struct PhotosExportOptions: Codable, Sendable, Equatable {
    /// An empty or whitespace-only name means “add to the library without an album”.
    let albumName: String?

    init(albumName: String? = nil) {
        let trimmed = albumName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.albumName = trimmed?.isEmpty == true ? nil : trimmed
    }
}

/// Album placement is optional, so an asset can be saved even if its album cannot be updated.
struct PhotosDeliveryResult: Sendable, Equatable {
    let assetAdded: Bool
    let albumAdded: Bool
    let warning: String?

    init(assetAdded: Bool = true, albumAdded: Bool = false, warning: String? = nil) {
        self.assetAdded = assetAdded
        self.albumAdded = albumAdded
        self.warning = warning
    }
}

enum PhotosDeliveryError: LocalizedError, Sendable, Equatable {
    case authorization(PhotosAuthorizationState)
    case libraryUnavailable(String)
    case assetCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .authorization(let state):
            return state.recoveryMessage ?? "Photos access is not available."
        case .libraryUnavailable(let reason):
            return "The Photos library is unavailable: \(reason)"
        case .assetCreationFailed(let reason):
            return "Photos could not add the export: \(reason)"
        }
    }
}

/// The seam used by the export coordinator. Tests can provide a fake without Photos authorization.
@MainActor
protocol PhotosDelivering {
    /// Add the committed export at `fileURL` to Photos. The file is copied by PhotoKit, never moved
    /// or deleted, and the caller must keep any security-scope grant for `fileURL` alive until this
    /// call returns, because the transaction reads the file while it is settling.
    func deliver(
        fileURL: URL,
        filename: String,
        format: ExportFormat,
        options: PhotosExportOptions
    ) async throws -> PhotosDeliveryResult

    /// Adds a single completed export without reading the Photos library or modifying albums.
    /// Mobile export uses this path so it needs only add-only permission.
    func deliverAddOnly(
        fileURL: URL, filename: String, format: ExportFormat
    ) async throws -> PhotosDeliveryResult
}

/// Production PhotoKit adapter. It is called only after the file export has committed.
@MainActor
final class PhotoKitDelivery: PhotosDelivering {
    private let library: PHPhotoLibrary
    private let addOnlyAuthorization: (@MainActor () async -> PhotosAuthorizationState)?
    private let addOnlyTransaction: (@MainActor (URL, String, ExportFormat) async throws -> Void)?

    init(
        library: PHPhotoLibrary = .shared(),
        addOnlyAuthorization: (@MainActor () async -> PhotosAuthorizationState)? = nil,
        addOnlyTransaction: (@MainActor (URL, String, ExportFormat) async throws -> Void)? = nil
    ) {
        self.library = library
        self.addOnlyAuthorization = addOnlyAuthorization
        self.addOnlyTransaction = addOnlyTransaction
    }

    func deliver(
        fileURL: URL,
        filename: String,
        format: ExportFormat,
        options: PhotosExportOptions
    ) async throws -> PhotosDeliveryResult {
        try await deliver(resource: .file(fileURL), filename: filename, format: format, options: options)
    }

    func deliverAddOnly(
        fileURL: URL, filename: String, format: ExportFormat
    ) async throws -> PhotosDeliveryResult {
        let authorization =
            if let addOnlyAuthorization {
                await addOnlyAuthorization()
            } else {
                await authorizationState(for: .addOnly, requestIfNeeded: true)
            }
        guard authorization == .authorized else {
            throw PhotosDeliveryError.authorization(authorization)
        }
        if let reason = library.unavailabilityReason {
            throw PhotosDeliveryError.libraryUnavailable(reason.localizedDescription)
        }
        do {
            if let addOnlyTransaction {
                try await addOnlyTransaction(fileURL, filename, format)
            } else {
                // The placeholder identifier is ignored: add-only access cannot fetch the asset.
                _ = try await createAsset(
                    resource: .file(fileURL), filename: filename, format: format)
            }
        } catch let error as PhotosDeliveryError {
            throw error
        } catch {
            if error is CancellationError { throw error }
            throw PhotosDeliveryError.assetCreationFailed(error.localizedDescription)
        }
        return PhotosDeliveryResult(assetAdded: true)
    }

    /// For callers that already own the encoded bytes in memory. Exports written to disk use
    /// `deliver(fileURL:…)` instead so the bytes are never read back into the process.
    func deliver(
        data: Data,
        filename: String,
        format: ExportFormat,
        options: PhotosExportOptions
    ) async throws -> PhotosDeliveryResult {
        try await deliver(resource: .data(data), filename: filename, format: format, options: options)
    }

    private enum Resource: Sendable {
        case file(URL)
        case data(Data)
    }

    private func deliver(
        resource: Resource,
        filename: String,
        format: ExportFormat,
        options: PhotosExportOptions
    ) async throws -> PhotosDeliveryResult {
        let authorization = await authorizationState(for: .readWrite, requestIfNeeded: true)
        guard authorization == .authorized || authorization == .limited else {
            throw PhotosDeliveryError.authorization(authorization)
        }
        if let reason = library.unavailabilityReason {
            throw PhotosDeliveryError.libraryUnavailable(reason.localizedDescription)
        }

        let assetIdentifier: String
        do {
            guard
                let identifier = try await createAsset(
                    resource: resource, filename: filename, format: format), !identifier.isEmpty
            else {
                throw PhotosDeliveryError.assetCreationFailed(
                    "Photos did not return an asset identifier.")
            }
            assetIdentifier = identifier
        } catch {
            throw PhotosDeliveryError.assetCreationFailed(error.localizedDescription)
        }

        guard let albumName = options.albumName else {
            return PhotosDeliveryResult(assetAdded: true)
        }

        do {
            try await addAsset(withIdentifier: assetIdentifier, toAlbumNamed: albumName)
            return PhotosDeliveryResult(assetAdded: true, albumAdded: true)
        } catch {
            // The asset transaction has already committed. Album placement is optional and must
            // not turn a successful Photos save into a total failure.
            return PhotosDeliveryResult(
                assetAdded: true,
                warning: "Added to Photos, but album \"\(albumName)\" could not be updated: \(error.localizedDescription)"
            )
        }
    }

    private func authorizationState(
        for accessLevel: PHAccessLevel, requestIfNeeded: Bool
    ) async -> PhotosAuthorizationState {
        let current = Self.map(PHPhotoLibrary.authorizationStatus(for: accessLevel))
        guard current == .notDetermined, requestIfNeeded else { return current }
        return Self.map(
            await PHPhotoLibrary.requestAuthorization(for: accessLevel))
    }

    /// Returns the new asset's placeholder identifier, if PhotoKit supplied one.
    private func createAsset(
        resource: Resource, filename: String, format: ExportFormat
    ) async throws -> String? {
        let identifier = Mutex<String?>(nil)
        let uniformTypeIdentifier = format.utType.identifier
        // PhotoKit invokes change blocks on an arbitrary serial queue. Keep this block explicitly
        // nonisolated so it cannot inherit the adapter's MainActor isolation.
        try await library.performChanges { @Sendable in
            let request = PHAssetCreationRequest.forAsset()
            let resourceOptions = PHAssetResourceCreationOptions()
            resourceOptions.originalFilename = filename
            resourceOptions.uniformTypeIdentifier = uniformTypeIdentifier
            switch resource {
            case .file(let url):
                // The user's export stays where it is: PhotoKit copies it unless asked to move.
                resourceOptions.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: url, options: resourceOptions)
            case .data(let data):
                request.addResource(with: .photo, data: data, options: resourceOptions)
            }
            let createdIdentifier = request.placeholderForCreatedAsset?.localIdentifier
            identifier.withLock { $0 = createdIdentifier }
        }
        return identifier.withLock { $0 }
    }

    private func addAsset(withIdentifier identifier: String, toAlbumNamed name: String) async throws {
        let collections = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .albumRegular, options: nil
        )
        var existing: PHAssetCollection?
        collections.enumerateObjects { collection, _, stop in
            guard collection.localizedTitle == name else { return }
            existing = collection
            stop.pointee = true
        }
        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [identifier], options: nil
        ).firstObject else {
            throw PhotosDeliveryError.libraryUnavailable("the new asset could not be fetched")
        }

        if let existing {
            // `PHAssetCollectionChangeRequest(for:)` also requires an active change block. The
            // closure cannot throw, so report an unavailable request through a flag.
            let requestAvailable = Mutex(false)
            try await library.performChanges { @Sendable in
                guard let change = PHAssetCollectionChangeRequest(for: existing) else { return }
                change.addAssets(NSArray(object: asset))
                requestAvailable.withLock { $0 = true }
            }
            guard requestAvailable.withLock({ $0 }) else {
                throw PhotosDeliveryError.libraryUnavailable("the album cannot be edited")
            }
        } else {
            // `creationRequestForAssetCollection` must be called from within the change block
            // itself, like every other PHChangeRequest factory — calling it beforehand and only
            // mutating it inside `performChanges` violates PhotoKit's transaction contract.
            try await library.performChanges { @Sendable in
                let creation = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                    withTitle: name
                )
                creation.addAssets(NSArray(object: asset))
            }
        }
    }

    private static func map(_ status: PHAuthorizationStatus) -> PhotosAuthorizationState {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized: return .authorized
        case .limited: return .limited
        @unknown default: return .denied
        }
    }
}
