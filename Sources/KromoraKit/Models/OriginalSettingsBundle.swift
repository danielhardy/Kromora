import CryptoKit
import Foundation

/// Portable, read-only handoff of an original and its non-destructive Kromora settings.
enum OriginalSettingsBundle {
    static let fileExtension = "kromora-original"
    static let settingsFilename = "settings.json"
    static let manifestFilename = "manifest.json"

    struct Manifest: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let originalFilename: String
        let originalSHA256: String
        let settingsSHA256: String
        let originalsAreReadOnly: Bool
        let locationMetadataIncluded: Bool
        /// Present when the bundle carries a rendered companion encoded in the canvas target.
        let renderedFilename: String?
        let renderedSHA256: String?
    }

    /// An encoded rendering of the edit, tagged with its ICC profile by the encoder. The companion
    /// is never held in memory: `writeEncoded` streams its bytes into the staging file it is given,
    /// and the bundle hashes that file in chunks. On throw, the bundle removes the staging file.
    struct RenderedCompanion: Sendable {
        let filename: String
        let writeEncoded: @Sendable (URL) async throws -> Void
    }

    enum BundleError: Error, LocalizedError {
        case invalidSource
        case checksumMismatch(String)

        var errorDescription: String? {
            switch self {
            case .invalidSource: "The original image is no longer available."
            case .checksumMismatch(let filename): "The " + filename + " checksum does not match the bundle manifest."
            }
        }
    }

    /// `name` with the source file's extension when `name` carries none of its own.
    static func originalName(_ name: String, source: ImageSource) -> String {
        guard case .url(let url) = source.backing, !url.pathExtension.isEmpty,
            ExportFilenamePolicy.sourceStem(name: name, url: url) == name
        else { return name }
        return name + "." + url.pathExtension
    }

    static func create(
        source: ImageSource,
        sourceName: String,
        document: EditDocument,
        destination: URL,
        locationMetadataIncluded: Bool,
        rendered: RenderedCompanion? = nil
    ) async throws {
        try await createOffActor(
            source: source,
            sourceName: sourceName,
            document: document,
            destination: destination,
            locationMetadataIncluded: locationMetadataIncluded,
            rendered: rendered
        )
    }

    /// Runs the bundle write on the global executor. `@concurrent` keeps the caller's cancellation,
    /// so shutdown stops bundle creation at its next cooperative checkpoint.
    @concurrent private static func createOffActor(
        source: ImageSource,
        sourceName: String,
        document: EditDocument,
        destination: URL,
        locationMetadataIncluded: Bool,
        rendered: RenderedCompanion?
    ) async throws {
        try Task.checkCancellation()
        let original: Data
        switch source.backing {
        case .url(let url): original = try Data(contentsOf: url, options: .mappedIfSafe)
        case .data(let data): original = data
        }
        try Task.checkCancellation()
        let settings = try JSONEncoder.prettySorted.encode(document)
        let originalFilename = safeFilename(sourceName, fallbackExtension: extensionFor(source))
        let renderedFilename = rendered.map { safeFilename($0.filename, fallbackExtension: "image") }
        if let renderedFilename, renderedFilename == originalFilename
            || renderedFilename == settingsFilename || renderedFilename == manifestFilename {
            throw BundleError.checksumMismatch(renderedFilename)
        }

        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        try original.write(to: temporary.appendingPathComponent(originalFilename), options: .atomic)
        try Task.checkCancellation()
        try settings.write(to: temporary.appendingPathComponent(settingsFilename), options: .atomic)

        // The companion encodes straight into the staging directory, so its bytes are never resident.
        // The staging directory is published atomically below, so a partial file never reaches the
        // destination.
        var renderedSHA256: String?
        if let rendered, let renderedFilename {
            try Task.checkCancellation()
            let companionURL = temporary.appendingPathComponent(renderedFilename)
            try await rendered.writeEncoded(companionURL)
            try Task.checkCancellation()
            renderedSHA256 = try checksum(ofFileAt: companionURL)
        }

        let manifest = Manifest(
            schemaVersion: 1,
            originalFilename: originalFilename,
            originalSHA256: checksum(original),
            settingsSHA256: checksum(settings),
            originalsAreReadOnly: true,
            locationMetadataIncluded: locationMetadataIncluded,
            renderedFilename: renderedFilename,
            renderedSHA256: renderedSHA256
        )
        try Task.checkCancellation()
        try JSONEncoder.prettySorted.encode(manifest).write(
            to: temporary.appendingPathComponent(manifestFilename), options: .atomic
        )
        _ = try verify(at: temporary)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Validate both payloads before a bundle is imported or archived elsewhere. Each payload is
    /// hashed in bounded chunks, so verifying a bundle never holds a full companion in memory.
    static func verify(at directory: URL) throws -> Manifest {
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(
            Manifest.self, from: Data(contentsOf: directory.appendingPathComponent(manifestFilename))
        )
        guard manifest.schemaVersion == 1, manifest.originalsAreReadOnly else {
            throw BundleError.checksumMismatch(manifestFilename)
        }
        guard !manifest.originalFilename.isEmpty,
              manifest.originalFilename != ".", manifest.originalFilename != "..",
              URL(fileURLWithPath: manifest.originalFilename).lastPathComponent == manifest.originalFilename,
              !manifest.originalFilename.contains("/") else {
            throw BundleError.checksumMismatch(manifestFilename)
        }
        let originalURL = directory.appendingPathComponent(manifest.originalFilename)
        guard try checksum(ofFileAt: originalURL) == manifest.originalSHA256 else {
            throw BundleError.checksumMismatch(manifest.originalFilename)
        }
        guard try checksum(ofFileAt: directory.appendingPathComponent(settingsFilename)) == manifest.settingsSHA256 else {
            throw BundleError.checksumMismatch(settingsFilename)
        }
        if let renderedFilename = manifest.renderedFilename {
            guard let expected = manifest.renderedSHA256,
                  URL(fileURLWithPath: renderedFilename).lastPathComponent == renderedFilename,
                  renderedFilename != ".", renderedFilename != ".." else {
                throw BundleError.checksumMismatch(manifestFilename)
            }
            guard try checksum(ofFileAt: directory.appendingPathComponent(renderedFilename)) == expected else {
                throw BundleError.checksumMismatch(renderedFilename)
            }
        }
        return manifest
    }

    /// Bytes hashed per read. Bounds the resident memory of a checksum over any payload size.
    private static let checksumChunkSize = 1 << 20

    private static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).hexString
    }

    /// SHA-256 of a file, read in `checksumChunkSize` chunks.
    private static func checksum(ofFileAt url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let chunk = try file.read(upToCount: checksumChunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().hexString
    }

    private static func safeFilename(_ name: String, fallbackExtension: String) -> String {
        let trimmed = URL(fileURLWithPath: name).lastPathComponent
        let candidate = trimmed.isEmpty ? "Original.\(fallbackExtension)" : trimmed
        return candidate.replacingOccurrences(of: "/", with: "_")
    }

    private static func extensionFor(_ source: ImageSource) -> String {
        if case .url(let url) = source.backing, !url.pathExtension.isEmpty { return url.pathExtension }
        return "image"
    }
}

private extension JSONEncoder {
    static var prettySorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
