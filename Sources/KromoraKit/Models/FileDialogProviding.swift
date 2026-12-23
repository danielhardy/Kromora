import Foundation
import UniformTypeIdentifiers

/// The application-shell seam for native file dialogs. Feature views and view models can request
/// a selection without constructing an AppKit panel, which keeps cancel behavior panel-free in
/// tests. Returned URLs may carry security-scoped access the system already started (Mac panels,
/// the iOS document picker); whoever consumes a URL owns balancing that start exactly once, as
/// the shared import does through `SecurityScopedResourceAccess.systemGranted`. A nil return is
/// a cancellation.
@MainActor
public protocol FileDialogProviding {
    func chooseFiles(
        title: String,
        allowedContentTypes: [UTType],
        allowsMultipleSelection: Bool,
        startingAt directoryURL: URL?
    ) async -> [URL]?
    func chooseFolder(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?,
        canCreateDirectories: Bool
    ) async -> URL?
    /// Chooses a portable library package. Packages are opaque bundles to AppKit, so a folder-only
    /// panel shows them disabled; this panel accepts them as selectable items.
    func chooseLibraryPackage(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?
    ) async -> URL?
    func chooseSaveFile(
        title: String,
        suggestedName: String,
        allowedContentTypes: [UTType],
        startingAt directoryURL: URL?
    ) async -> URL?
    func chooseImagesResult(startingAt directoryURL: URL?) async -> ImageFileSelection
}

/// Outcome of asking the user to choose images. A failure means the picker returned items, but
/// the platform could not keep any of them accessible; it must not be presented as cancellation.
public enum ImageFileSelection: Equatable, Sendable {
    case cancelled
    case selected([URL])
    case failed(String)
}

extension FileDialogProviding {
    public func chooseSaveFile(
        title: String, suggestedName: String, allowedContentTypes: [UTType],
        startingAt directoryURL: URL?
    ) async -> URL? { nil }
    /// Keeps existing dialog providers source-compatible; AppKit uses its package-aware override.
    public func chooseLibraryPackage(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?
    ) async -> URL? {
        await chooseFolder(
            title: title,
            prompt: prompt,
            startingAt: directoryURL,
            canCreateDirectories: false
        )
    }

    public func chooseImages(startingAt directoryURL: URL?) async -> [URL]? {
        await chooseFiles(
            title: "Open Image",
            allowedContentTypes: ImageDecoder.supportedTypes,
            allowsMultipleSelection: true,
            startingAt: directoryURL
        )
    }

    /// Result-bearing form used by import UI that needs to distinguish user cancellation from
    /// provider access failure. Existing providers inherit the optional-selection behavior.
    public func chooseImagesResult(startingAt directoryURL: URL?) async -> ImageFileSelection {
        guard let urls = await chooseImages(startingAt: directoryURL) else { return .cancelled }
        return urls.isEmpty ? .cancelled : .selected(urls)
    }
}
