import Foundation
import UniformTypeIdentifiers

/// How serious a confirmation is. A platform presenter maps it to its native alert style.
enum ConfirmationStyle: Sendable {
    case informational
    case warning
    case critical
}

/// A request for a place to save one file. Values only: the platform presenter decides how to ask.
struct SaveURLRequest: Sendable {
    var title: String
    var suggestedName: String?
    var directoryURL: URL?
    var allowedContentTypes: [UTType] = []
}

/// A request for existing files or folders. Values only: the platform presenter decides how to ask.
/// The defaults are those of a plain open panel: files, no folders, one item.
struct OpenURLRequest: Sendable {
    var title: String
    var message: String?
    var prompt: String?
    var canChooseFiles = true
    var canChooseDirectories = false
    var canCreateDirectories = false
    var allowsMultipleSelection = false
    var allowedContentTypes: [UTType] = []
    var directoryURL: URL?
}

/// The seam for window-attached file choices and confirmations. Coordinators describe what they
/// need as values and await the result, so tests can accept or cancel without a platform window.
///
/// A presenter that cannot show a sheet answers as a cancellation: `nil` for a choice and `false`
/// for a confirmation. Callers treat both as "nothing was chosen", so an unavailable presenter can
/// never report a success.
@MainActor
protocol SheetPresenting {
    /// The chosen save URL, or `nil` when the user cancelled.
    func chooseSaveURL(_ request: SaveURLRequest) async -> URL?
    /// The chosen URLs, or `nil` when the user cancelled.
    func chooseOpenURLs(_ request: OpenURLRequest) async -> [URL]?
    /// `true` when the user chose the first (default) button.
    func confirm(
        message: String, informativeText: String, style: ConfirmationStyle, buttons: [String]
    ) async -> Bool
}
