import Foundation
import CoreGraphics
import UniformTypeIdentifiers

/// The precision requested from an export encoder.
enum ExportBitDepth: Int, Codable, CaseIterable, Sendable, Equatable {
    case eight = 8
    case sixteen = 16
}

/// Whether an export may carry transparent pixels.
enum ExportAlpha: String, Codable, CaseIterable, Sendable, Equatable {
    case opaque
    case preserve
}

/// How much of the source is written. Source extents are upright/display-oriented.
enum ExportSizing: Codable, Sendable, Equatable {
    case fullSize
    case longEdge(Int)

    var longEdge: Int? {
        guard case .longEdge(let edge) = self else { return nil }
        return edge
    }

    /// The requested output dimensions, preserving orientation and aspect ratio.
    /// A long-edge export never upscales a source.
    func outputSize(for sourceExtent: CGSize) -> CGSize {
        let unrounded = unroundedOutputSize(for: sourceExtent)
        guard unrounded != .zero else { return .zero }
        guard case .longEdge = self else { return sourceExtent }
        return CGSize(
            width: max(1, unrounded.width.rounded(.toNearestOrAwayFromZero)),
            height: max(1, unrounded.height.rounded(.toNearestOrAwayFromZero))
        )
    }

    /// The proportional dimensions before the plan rounds each axis to a pixel. The render path
    /// uses these dimensions as a proportional box so `RenderScale` recovers the one long-edge
    /// factor instead of choosing a tighter ratio created by independent pixel rounding.
    func unroundedOutputSize(for sourceExtent: CGSize) -> CGSize {
        guard sourceExtent.width.isFinite, sourceExtent.height.isFinite,
              sourceExtent.width > 0, sourceExtent.height > 0 else { return .zero }
        guard case .longEdge(let requestedEdge) = self, requestedEdge > 0 else {
            return sourceExtent
        }

        let sourceLongEdge = max(sourceExtent.width, sourceExtent.height)
        let factor = min(1, CGFloat(requestedEdge) / sourceLongEdge)
        return CGSize(width: sourceExtent.width * factor, height: sourceExtent.height * factor)
    }

}

/// What an export writes for each photo.
enum ExportContent: String, Codable, CaseIterable, Sendable, Equatable {
    /// The edit rendered into the chosen image format.
    case image
    /// The untouched original, its edit settings and a rendered companion (see
    /// `OriginalSettingsBundle`). The image format options do not apply.
    case originalBundle
}

/// The destination is represented as data so export options do not depend on an AppKit panel.
enum ExportDestination: Codable, Sendable, Equatable {
    case file(URL)
    case folder(URL)
}

/// Naming policy shared by single and batch exports: `‹prefix›‹source›[_‹Look›]‹suffix›`.
///
/// Prefix and suffix are user text, so they are sanitized on the way in (see `sanitized(_:)`) and
/// the stored values are always filesystem-safe. A policy encodes as an object; the original
/// string-enum spellings (`"sourceName"`, `"sourceNameWithLook"`) still decode.
struct ExportFilenamePolicy: Codable, Sendable, Equatable {
    let appendsLook: Bool
    let prefix: String
    let suffix: String

    init(appendsLook: Bool = true, prefix: String = "", suffix: String = "") {
        self.appendsLook = appendsLook
        self.prefix = Self.sanitized(prefix)
        self.suffix = Self.sanitized(suffix)
    }

    static let sourceName = ExportFilenamePolicy(appendsLook: false)
    static let sourceNameWithLook = ExportFilenamePolicy(appendsLook: true)

    /// Removes characters that cannot appear in a filename component (path separators, colons,
    /// control characters) and leading dots, then trims surrounding whitespace. May return "".
    static func sanitized(_ text: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        var result = text.unicodeScalars.filter { !illegal.contains($0) }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(".") { result.removeFirst() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The source's name without its file extension: `DSC001.ARW` -> `DSC001`.
    ///
    /// Only a real source extension is removed: one matching the source URL's own extension, or
    /// one that names an image type. A dotted name such as `Trip.2024 Day 1` keeps its dots.
    static func sourceStem(name: String, url: URL? = nil) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return name }
        let matchesURL = url.map { $0.pathExtension.caseInsensitiveCompare(ext) == .orderedSame } ?? false
        let isImage = UTType(filenameExtension: ext)?.conforms(to: .image) ?? false
        guard matchesURL || isImage else { return name }
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// The base name for a user-typed single-photo name: sanitized, and without a trailing
    /// extension that is just the chosen format's own (it is appended on write). Returns nil when
    /// nothing usable remains, so the caller falls back to the default name.
    static func userBaseName(_ text: String, format: ExportFormat) -> String? {
        var name = sanitized(text)
        let ext = (name as NSString).pathExtension.lowercased()
        let formatExtensions: Set<String> = format == .jpeg
            ? ["jpg", "jpeg"] : format == .tiff ? ["tif", "tiff"] : [format.fileExtension.lowercased()]
        if formatExtensions.contains(ext) { name = (name as NSString).deletingPathExtension }
        name = sanitized(name)
        return name.isEmpty ? nil : name
    }

    func baseName(source: String, look: String?) -> String {
        var name = source
        if appendsLook, let look, !look.isEmpty {
            name += "_" + look.replacingOccurrences(of: " ", with: "_")
        }
        return prefix + name + suffix
    }

    private enum CodingKeys: String, CodingKey { case appendsLook, prefix, suffix }

    init(from decoder: Decoder) throws {
        if let legacy = try? decoder.singleValueContainer().decode(String.self) {
            switch legacy {
            case "sourceName": self = .sourceName
            case "sourceNameWithLook": self = .sourceNameWithLook
            default:
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: "Unknown filename policy \(legacy)"
                ))
            }
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            appendsLook: try values.decodeIfPresent(Bool.self, forKey: .appendsLook) ?? true,
            prefix: try values.decodeIfPresent(String.self, forKey: .prefix) ?? "",
            suffix: try values.decodeIfPresent(String.self, forKey: .suffix) ?? ""
        )
    }
}

/// Metadata handling is explicit even when the source has no metadata to copy.
enum ExportMetadataPolicy: String, Codable, CaseIterable, Sendable, Equatable {
    case preserve
    case strip
}

enum OutputSharpeningMedium: String, Codable, CaseIterable, Sendable, Equatable {
    case none, screen, matte, glossy
}

enum OutputSharpeningStrength: String, Codable, CaseIterable, Sendable, Equatable {
    case low, standard, high

    var amount: Double {
        switch self { case .low: 0.25; case .standard: 0.5; case .high: 0.8 }
    }
}

struct OutputSharpening: Codable, Sendable, Equatable {
    var medium: OutputSharpeningMedium
    var strength: OutputSharpeningStrength
    static let none = OutputSharpening(medium: .none, strength: .standard)
    var isEnabled: Bool { medium != .none }
}

/// Whether precise source location data may be copied to an export.
///
/// Location is separate from camera metadata because preserving useful camera details (for
/// example, make, model, lens, and capture time) does not require sharing where a photo was taken.
/// The privacy-safe default is to exclude GPS data.
enum ExportLocationPolicy: String, Codable, CaseIterable, Sendable, Equatable {
    case exclude
    case include

    /// Compatibility spellings for callers that describe metadata handling as strip/preserve.
    static var strip: Self { .exclude }
    static var preserve: Self { .include }
}

/// The formats and encoder constraints supported by the current Core Image path.
struct ExportFormatCapabilities: Codable, Sendable, Equatable {
    let bitDepths: [ExportBitDepth]
    let colorSpaces: [WorkingSpace]
    let alphaModes: [ExportAlpha]

    var supportedBitDepths: [ExportBitDepth] { bitDepths }
    var supportedColorSpaces: [WorkingSpace] { colorSpaces }
    var supportedAlphaModes: [ExportAlpha] { alphaModes }
    var supportsAlpha: Bool { alphaModes.contains(.preserve) }

    func supports(bitDepth: ExportBitDepth, colorSpace: WorkingSpace, alpha: ExportAlpha) -> Bool {
        bitDepths.contains(bitDepth) && colorSpaces.contains(colorSpace) && alphaModes.contains(alpha)
    }
}

/// A complete, panel-independent export description.
///
/// This is intentionally value-only and Codable: a coordinator can persist or queue it without
/// carrying NSSavePanel, CIImage, or any other UI/rendering object across an actor boundary.
struct ExportOptions: Codable, Sendable, Equatable {
    let format: ExportFormat
    let quality: Double
    let sizing: ExportSizing
    let colorSpace: WorkingSpace
    let bitDepth: ExportBitDepth
    let alpha: ExportAlpha
    let filenamePolicy: ExportFilenamePolicy
    let destination: ExportDestination?
    let metadata: ExportMetadataPolicy
    /// GPS/location metadata is opt-in, even when camera metadata is preserved.
    let location: ExportLocationPolicy
    /// Optional post-export delivery. The file/folder destination is committed first.
    let photos: PhotosExportOptions?
    let outputSharpening: OutputSharpening
    let content: ExportContent

    init(
        format: ExportFormat = .jpeg,
        quality: Double = 0.95,
        sizing: ExportSizing = .fullSize,
        colorSpace: WorkingSpace = .current,
        bitDepth: ExportBitDepth? = nil,
        alpha: ExportAlpha? = nil,
        filenamePolicy: ExportFilenamePolicy = .sourceNameWithLook,
        destination: ExportDestination? = nil,
        metadata: ExportMetadataPolicy = .preserve,
        location: ExportLocationPolicy = .exclude,
        photos: PhotosExportOptions? = nil,
        outputSharpening: OutputSharpening = .none,
        content: ExportContent = .image
    ) {
        self.format = format
        self.quality = quality
        self.sizing = sizing
        self.colorSpace = colorSpace
        self.bitDepth = bitDepth ?? format.defaultBitDepth
        self.alpha = alpha ?? format.defaultAlpha
        self.filenamePolicy = filenamePolicy
        self.destination = destination
        self.metadata = metadata
        self.location = location
        self.photos = photos
        self.outputSharpening = outputSharpening
        self.content = content
    }

    static let `default` = ExportOptions()

    private enum CodingKeys: String, CodingKey {
        case format, quality, sizing, colorSpace, bitDepth, alpha, filenamePolicy, destination
        case metadata, location, photos, outputSharpening, content
    }

    /// Older queued/persisted export descriptions did not have a location field. Decoding those
    /// descriptions as the privacy-safe default keeps them from unexpectedly gaining GPS data.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.format = try values.decode(ExportFormat.self, forKey: .format)
        self.quality = try values.decode(Double.self, forKey: .quality)
        self.sizing = try values.decode(ExportSizing.self, forKey: .sizing)
        self.colorSpace = try values.decode(WorkingSpace.self, forKey: .colorSpace)
        self.bitDepth = try values.decode(ExportBitDepth.self, forKey: .bitDepth)
        self.alpha = try values.decode(ExportAlpha.self, forKey: .alpha)
        self.filenamePolicy = try values.decode(ExportFilenamePolicy.self, forKey: .filenamePolicy)
        self.destination = try values.decodeIfPresent(ExportDestination.self, forKey: .destination)
        self.metadata = try values.decode(ExportMetadataPolicy.self, forKey: .metadata)
        self.location = try values.decodeIfPresent(ExportLocationPolicy.self, forKey: .location) ?? .exclude
        self.photos = try values.decodeIfPresent(PhotosExportOptions.self, forKey: .photos)
        self.outputSharpening = try values.decodeIfPresent(OutputSharpening.self, forKey: .outputSharpening) ?? .none
        self.content = try values.decodeIfPresent(ExportContent.self, forKey: .content) ?? .image
    }

    func validate() throws {
        guard quality.isFinite, (0...1).contains(quality) else {
            throw ExportOptionsError.invalidQuality(quality)
        }
        if case .longEdge(let edge) = sizing, edge <= 0 {
            throw ExportOptionsError.invalidLongEdge(edge)
        }
        try validateFormatCombination()
        // Photos holds images, not a bundle directory.
        if content == .originalBundle, photos != nil {
            throw ExportOptionsError.originalBundleCannotGoToPhotos
        }
    }

    private func validateFormatCombination() throws {
        let capabilities = format.capabilities
        guard capabilities.bitDepths.contains(bitDepth) else {
            throw ExportOptionsError.unsupportedBitDepth(format: format, bitDepth: bitDepth)
        }
        guard capabilities.colorSpaces.contains(colorSpace) else {
            throw ExportOptionsError.unsupportedColorSpace(format: format, colorSpace: colorSpace)
        }
        guard capabilities.alphaModes.contains(alpha) else {
            throw ExportOptionsError.unsupportedAlpha(format: format, alpha: alpha)
        }
    }

    /// A bundle is named for its original alone, as on the Mac; the naming policy applies to images.
    func baseName(source: String, look: String?) -> String {
        content == .originalBundle ? source : filenamePolicy.baseName(source: source, look: look)
    }

    var fileExtension: String {
        content == .originalBundle ? OriginalSettingsBundle.fileExtension : format.fileExtension
    }

    func fileName(source: String, look: String? = nil) -> String {
        baseName(source: source, look: look) + "." + fileExtension
    }

    func outputSize(for sourceExtent: CGSize) -> CGSize {
        sizing.outputSize(for: sourceExtent)
    }
}

enum ExportOptionsError: LocalizedError, Codable, Sendable, Equatable {
    case invalidQuality(Double)
    case invalidLongEdge(Int)
    case outputRequiresEncoded(expected: ExportFormat)
    case outputFormatMismatch(expected: ExportFormat, actual: ExportFormat)
    case unsupportedBitDepth(format: ExportFormat, bitDepth: ExportBitDepth)
    case unsupportedColorSpace(format: ExportFormat, colorSpace: WorkingSpace)
    case unsupportedAlpha(format: ExportFormat, alpha: ExportAlpha)
    case originalBundleCannotGoToPhotos

    var errorDescription: String? {
        switch self {
        case .invalidQuality(let quality):
            return "Export quality must be between 0 and 1 (received \(quality))."
        case .invalidLongEdge(let edge):
            return "Export long edge must be greater than zero (received \(edge) px)."
        case .outputRequiresEncoded(let expected):
            return "Export options request \(expected.rawValue), but the render output is raster; export options require encoded output."
        case .outputFormatMismatch(let expected, let actual):
            return "Export options request \(expected.rawValue), but the render requested \(actual.rawValue)."
        case .unsupportedBitDepth(let format, let bitDepth):
            return "\(format.rawValue) does not support \(bitDepth.rawValue)-bit output."
        case .unsupportedColorSpace(let format, let colorSpace):
            return "\(format.rawValue) does not support the \(colorSpace.rawValue) color space."
        case .unsupportedAlpha(let format, let alpha):
            return "\(format.rawValue) does not support \(alpha.rawValue) alpha output."
        case .originalBundleCannotGoToPhotos:
            return "Photos cannot hold an original + settings bundle. Save or share it instead."
        }
    }
}
