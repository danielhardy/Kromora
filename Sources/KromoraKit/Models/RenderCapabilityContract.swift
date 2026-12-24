import Foundation
import ImageIO

/// Runtime capability checks shared by preview/export entry points.
///
/// Edit documents remain the source of truth. A missing decoder or encoder must fail the
/// requested operation before a destination is written; callers can then retain the document
/// and managed original and offer a useful retry path.
enum RenderCapabilityContract {
    static func validateOutput(_ output: RenderOutput) throws {
        // Every render passes through here; only an encode needs the Image I/O registry.
        guard case .encoded = output else { return }
        try validateOutput(
            output, destinations: CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
    }

    static func validateOutput(_ output: RenderOutput, destinations: [String]) throws {
        guard case .encoded(let format, _) = output else { return }
        guard destinations.contains(format.utType.identifier) else {
            throw RenderCapabilityError.unsupportedOutputFormat(format)
        }
    }
}

enum RenderCapabilityError: LocalizedError, Sendable, Equatable {
    case unsupportedOutputFormat(ExportFormat)

    var errorDescription: String? {
        switch self {
        case .unsupportedOutputFormat(let format):
            return
                "This device cannot encode \(format.rawValue) images. Your edits and original are unchanged; choose another export format."
        }
    }
}
