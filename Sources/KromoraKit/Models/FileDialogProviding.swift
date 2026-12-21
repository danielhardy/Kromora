import Foundation
import UniformTypeIdentifiers

/// The application-shell seam for native file dialogs. Feature views and view models can request
/// a selection without constructing an AppKit panel, which keeps cancel behavior panel-free in
/// tests.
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
}

public extension FileDialogProviding {
    /// Keeps existing dialog providers source-compatible; AppKit uses its package-aware override.
    func chooseLibraryPackage(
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

    func chooseImages(startingAt directoryURL: URL?) async -> [URL]? {
        await chooseFiles(
            title: "Open Image",
            allowedContentTypes: ImageDecoder.supportedTypes,
            allowsMultipleSelection: true,
            startingAt: directoryURL
        )
    }
}
