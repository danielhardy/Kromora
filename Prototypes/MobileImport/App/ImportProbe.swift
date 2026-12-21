import CoreImage
import CoreTransferable
import CryptoKit
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

enum ProbeError: Error, CustomStringConvertible {
    case inaccessible, missing, invalidImage, wrongType, decoderUnavailable, noOriginal
    case checkFailed(String)

    var description: String {
        switch self {
        case .inaccessible: "Access denied or revoked"
        case .missing: "Missing file or picker representation"
        case .invalidImage: "Damaged or unsupported image"
        case .wrongType: "Image bytes disagree with declared type"
        case .decoderUnavailable: "RAW decoder unavailable"
        case .noOriginal: "Original resource unavailable"
        case .checkFailed(let detail): detail
        }
    }
}

/// Owns a single temporary directory, including if the transfer result is discarded.
/// A FileRepresentation URL is borrowed only within its importing closure.
final class StagedFile: Sendable, Transferable {
    static let root = FileManager.default.temporaryDirectory.appending(path: "MobileImportProbe")
    let directory: URL
    let url: URL

    init(name: String) throws {
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { throw ProbeError.wrongType }
        directory = Self.root.appending(path: UUID().uuidString)
        url = directory.appending(path: leaf)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try StagedFile.copy(received.file)
        }
    }

    static func copy(_ source: URL) throws -> StagedFile {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw ProbeError.invalidImage }
        let stage = try StagedFile(name: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: stage.url)
        return stage
    }

    /// Copy while the coordinator's accessor and, for a picker URL, the scope are still alive.
    static func coordinatedCopy(_ source: URL, securityScoped: Bool) throws -> StagedFile {
        if securityScoped {
            guard source.startAccessingSecurityScopedResource() else { throw ProbeError.inaccessible }
        }
        defer { if securityScoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<StagedFile, any Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result { try copy(readable) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ProbeError.missing }
        return try result.get()
    }
}

struct Classification: Sendable, Equatable, CustomStringConvertible {
    let type: String
    let raw: Bool
    let width: Int
    let height: Int
    let orientation: Int
    let bytes: Int
    let hash: String

    var description: String {
        "\(type) RAW=\(raw) \(width)x\(height) EXIF=\(orientation) bytes=\(bytes) sha256=\(hash)"
    }

    static func digest(_ url: URL) throws -> (Int, String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var bytes = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            bytes += chunk.count
        }
        return (bytes, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func inspect(_ url: URL, expectedType: UTType? = nil) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw ProbeError.invalidImage }
        // TIFF and some RAW containers share a signature. The RAW decoder is required for RAW admission.
        // The filter initializer alone also accepts an ordinary TIFF on this SDK/runtime.
        // Conservatively require ImageIO RAW identity or DNG metadata in a TIFF container.
        let raw = type.conforms(to: .rawImage) ||
            (type.conforms(to: .tiff) && properties[kCGImagePropertyDNGDictionary] != nil)
        let declared = expectedType ?? UTType(filenameExtension: url.pathExtension)
        if let declared, declared.conforms(to: .rawImage) != raw {
            throw ProbeError.wrongType
        }
        if raw {
            if let declared, type.conforms(to: .rawImage),
               !type.conforms(to: declared) { throw ProbeError.wrongType }
            guard CIRAWFilter(imageURL: url)?.outputImage != nil else { throw ProbeError.decoderUnavailable }
        } else {
            guard [.jpeg, .png, .heic, .heif, .tiff, .bmp].contains(where: { type.conforms(to: $0) })
            else { throw ProbeError.invalidImage }
            if let declared, declared.conforms(to: .image), declared != .image,
               !type.conforms(to: declared) { throw ProbeError.wrongType }
            // A bounded decode probe, not a full-resolution corruption scan.
            guard CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 128
            ] as CFDictionary) != nil, CGImageSourceGetStatus(source) == .statusComplete
            else { throw ProbeError.invalidImage }
        }
        let (bytes, hash) = try digest(url)
        return Self(type: type.identifier, raw: raw, width: width, height: height,
                    orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                    bytes: bytes, hash: hash)
    }
}

enum OriginalResource {
    // Match existing PhotosPickerImportProvider precedence. Do not select adjustment renders.
    static func choose(_ resources: [PHAssetResource]) -> PHAssetResource? {
        let named = resources.filter { !$0.originalFilename.isEmpty }
        return named.first {
            $0.type == .alternatePhoto && UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true
        } ?? named.first { $0.type == .photo }
    }

    static func transfer(_ resource: PHAssetResource) async throws -> Classification {
        let stage = try StagedFile(name: resource.originalFilename)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: stage.url, options: options)
        try Task.checkCancellation()
        return try Classification.inspect(stage.url, expectedType: UTType(resource.uniformTypeIdentifier))
    }
}
