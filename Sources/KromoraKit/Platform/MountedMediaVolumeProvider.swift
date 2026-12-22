import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The macOS adapter for removable media: discovers mounted volumes through `FileManager` and scans
/// them through the `MediaVolumeProviding` seam, so the shared selector, import plan, and coordinators
/// never name a mount point. Sandboxed macOS grants arrive as security-scoped URLs, which the shared
/// `SecurityScopedBookmark` seam resolves. A future iOS source supplies its own provider and does not
/// use this file (P1-04, KRMA-1306).

struct MountedMediaVolumeProvider: MediaVolumeProviding {
    let supportsInteractiveAccessGrant = true

    func discover() async -> [MediaVolume] {
        await Self.discoverOffActor()
    }

    func scan(_ volume: MediaVolume) async throws -> MediaVolumeScanResult {
        try await scan(volume, access: nil)
    }

    func scan(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) async throws -> MediaVolumeScanResult {
        try await Self.scanOffActor(volume, access: access)
    }

    @concurrent private static func discoverOffActor() async -> [MediaVolume] {
        discoverMountedVolumes()
    }

    @concurrent private static func scanOffActor(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) async throws -> MediaVolumeScanResult {
        try scanMountedVolume(volume, access: access)
    }

    func scanBatches(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) -> AsyncThrowingStream<MediaVolumeScanBatch, Error> {
        AsyncThrowingStream { continuation in
            // Stored and cancelled from `onTermination`, so it stays a detached task.
            let task = Task.detached(priority: .utility) {
                do {
                    _ = try Self.scanMountedVolume(volume, access: access) { batch in
                        continuation.yield(batch)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A batch is flushed after this many files or this long, whichever comes first, so a slow
    /// card shows progress and a fast one is not drowned in main-actor updates.
    static let scanBatchFileLimit = 32
    static let scanBatchInterval: Duration = .milliseconds(250)

    private static func discoverMountedVolumes() -> [MediaVolume] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]
        ) ?? []

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsRemovable == true || values.volumeIsEjectable == true else {
                return nil
            }
            // The sandbox has no removable-media entitlement on macOS, so most mounts are
            // unreadable until the user grants them. Keep the volume visible so scan() can
            // recover through the Open panel instead of hiding the device.
            let isReadable = FileManager.default.isReadableFile(atPath: url.path)
            guard !isReadable || containsSupportedFile(in: url) else { return nil }
            let name = values.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty ?? url.lastPathComponent
            return MediaVolume(
                name: name,
                url: url,
                bookmarkData: PhotoAssetSource.bookmarkData(for: url),
                requiresAccessGrant: !isReadable
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func containsSupportedFile(in url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        while let candidate = enumerator.nextObject() as? URL {
            guard let values = try? candidate.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            if supports(candidate) && FileManager.default.isReadableFile(atPath: candidate.path) {
                return true
            }
        }
        return false
    }

    private static func scanMountedVolume(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?,
        onBatch: (@Sendable (MediaVolumeScanBatch) -> Void)? = nil
    ) throws -> MediaVolumeScanResult {
        let accessURL = access?.url ?? volume.resolvedAccessURL()
        guard FileManager.default.fileExists(atPath: accessURL.path) else {
            throw MediaVolumeError.volumeRemoved(volume.name)
        }
        let hasScope = access == nil && accessURL.startAccessingSecurityScopedResource()
        guard hasScope || FileManager.default.isReadableFile(atPath: accessURL.path) else {
            throw MediaVolumeError.permissionDenied(volume.name)
        }
        defer { if hasScope { accessURL.stopAccessingSecurityScopedResource() } }
        guard let enumerator = FileManager.default.enumerator(
            at: accessURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw MediaVolumeError.unreadable(volume.name)
        }

        var files: [MediaVolumeFile] = []
        var warnings: [String] = []
        var flushedFiles = 0
        var flushedWarnings = 0
        var lastFlush = ContinuousClock.now
        func flush(force: Bool) {
            guard let onBatch else { return }
            let pending = files.count - flushedFiles + warnings.count - flushedWarnings
            guard pending > 0 else { return }
            let now = ContinuousClock.now
            guard force || files.count - flushedFiles >= scanBatchFileLimit
                || lastFlush.duration(to: now) >= scanBatchInterval else { return }
            onBatch(MediaVolumeScanBatch(
                files: Array(files[flushedFiles...]), warnings: Array(warnings[flushedWarnings...])
            ))
            flushedFiles = files.count
            flushedWarnings = warnings.count
            lastFlush = now
        }
        while let candidate = enumerator.nextObject() as? URL {
            guard !Task.isCancelled else { break }
            flush(force: false)
            guard let values = try? candidate.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  supports(candidate) else { continue }
            guard FileManager.default.isReadableFile(atPath: candidate.path) else {
                warnings.append("Skipped unreadable image “\(candidate.lastPathComponent)”.")
                continue
            }
            guard let source = CGImageSourceCreateWithURL(candidate as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else {
                warnings.append("Skipped unsupported or damaged image “\(candidate.lastPathComponent)”.")
                continue
            }
            if !ImageDecoder.rawExtensions.contains(candidate.pathExtension.lowercased()),
               (try? ImageDecoder.prepareStandard(from: candidate)) == nil {
                warnings.append("Skipped unsupported or damaged image “\(candidate.lastPathComponent)”.")
                continue
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            files.append(MediaVolumeFile(
                url: candidate,
                orientation: orientation,
                metadata: ImageMetadata.read(from: candidate),
                captureDate: captureDate(properties: properties, url: candidate)
            ))
        }
        flush(force: true)
        files.sort(by: MediaVolumeFile.displayOrder)
        return MediaVolumeScanResult(files: files, warnings: warnings)
    }

    private static func captureDate(properties: [CFString: Any]?, url: URL) -> Date? {
        if let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parser = DateFormatter()
            parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
            parser.locale = Locale(identifier: "en_US_POSIX")
            if let date = parser.date(from: raw) { return date }
        }
        return (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// The same UTI-derived admission rule is used for discovery and scan. The extension fallback
    /// is needed for RAW formats whose filesystem UTI is not registered by an inserted card.
    static func supports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ImageDecoder.supportedExtensions.contains(ext) else { return false }
        guard let type = UTType(filenameExtension: ext) else { return true }
        return ImageDecoder.supportedTypes.contains { type.conforms(to: $0) || $0.conforms(to: type) }
            || ImageDecoder.rawExtensions.contains(ext)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
