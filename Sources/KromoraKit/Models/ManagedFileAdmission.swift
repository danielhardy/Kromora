import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pre-copy admission for a file-backed managed import (KRMA-1322, P2-07): decides, from the
/// source's actual bytes and metadata, whether the file may be staged into the package.
///
/// The check is header-only for supported files: ImageIO properties for every candidate, a
/// bounded 128px thumbnail probe for standard stills (which catches truncated pixel data a
/// header parse alone would admit), and RAW identity (a RAW UTI or DNG metadata) plus a
/// decoder graph for RAW names. Nothing is decoded at full resolution and the source is never
/// modified. A non-nil return is a user-facing per-item failure reason; the import records it
/// and publishes nothing for that item.
enum ManagedFileAdmission {
    static func failureReason(forFileAt url: URL) -> String? {
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
        guard let values, values.isRegularFile == true else {
            return "\(name) is unavailable. It may have been detached or removed."
        }
        if values.isSymbolicLink == true {
            return "\(name) is a symbolic link and was skipped."
        }
        let ext = url.pathExtension.lowercased()
        guard ImageDecoder.supportedExtensions.contains(ext) else {
            return "\(name) is not a supported image file."
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return "\(name) could not be read. Access may have been revoked."
        }
        if let size = values.fileSize, size == 0 {
            return "\(name) is empty and could not be imported."
        }

        // Magic-byte mismatch first (for example a rendered JPEG saved under a RAW name). A
        // TIFF-header RAW name needs whole-file ImageIO identity below, so the head-only check
        // is skipped for it rather than reporting a false mismatch from 16 bytes.
        if let head = headBytes(of: url),
           !OriginalFileTypeCheck.needsFullData(name: name, head: head),
           let reason = OriginalFileTypeCheck.mismatchReason(name: name, data: head) {
            return reason
        }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0
        else {
            return "\(name) is damaged or is not a supported image."
        }
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }

        if ImageDecoder.rawExtensions.contains(ext) {
            // TIFF is a shared container: an ordinary TIFF under a RAW name passes the magic
            // check, so require RAW identity from ImageIO (a RAW UTI, or DNG metadata in a
            // TIFF container) and a decoder graph before admitting it as an original.
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options)
                as? [CFString: Any]
            let rawIdentity = type?.conforms(to: .rawImage) == true
                || properties?[kCGImagePropertyDNGDictionary] != nil
            guard rawIdentity else {
                return "\(name) does not contain RAW data, so it was not imported as an original."
            }
            guard CIRAWFilter(imageURL: url)?.outputImage != nil else {
                return "\(name) uses a RAW format this device cannot decode."
            }
            return nil
        }

        guard let type,
              [.jpeg, .png, .heic, .heif, .tiff, .bmp].contains(where: { type.conforms(to: $0) }),
              (try? ImageDecoder.prepareStandard(from: url)) != nil
        else {
            return "\(name) is damaged or is not a supported image."
        }
        // Bounded decode probe: a header can parse while the pixel data is truncated.
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as CFDictionary)
        guard thumbnail != nil, CGImageSourceGetStatus(source) == .statusComplete else {
            return "\(name) is damaged or is not a supported image."
        }
        return nil
    }

    private static func headBytes(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 16)
    }
}
