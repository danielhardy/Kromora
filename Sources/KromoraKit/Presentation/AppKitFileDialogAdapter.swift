#if os(macOS)
import AppKit
import UniformTypeIdentifiers

/// Production AppKit implementation of ``FileDialogProviding``.
@MainActor
public final class AppKitFileDialog: FileDialogProviding {
    private let sheets: any AppKitPanelPresenting

    public init() { sheets = AppKitSheetPresenter() }

    init(sheets: any AppKitPanelPresenting) { self.sheets = sheets }

    public func chooseSaveFile(
        title: String, suggestedName: String, allowedContentTypes: [UTType],
        startingAt directoryURL: URL?
    ) async -> URL? {
        await sheets.chooseSaveURL(SaveURLRequest(
            title: title, suggestedName: suggestedName, directoryURL: directoryURL,
            allowedContentTypes: allowedContentTypes))
    }

    public func chooseFiles(
        title: String,
        allowedContentTypes: [UTType],
        allowsMultipleSelection: Bool,
        startingAt directoryURL: URL?
    ) async -> [URL]? {
        await sheets.chooseOpenURLs { panel in
            panel.title = title
            panel.allowedContentTypes = allowedContentTypes
            panel.allowsMultipleSelection = allowsMultipleSelection
            panel.directoryURL = directoryURL
        }
    }

    public func chooseFolder(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?,
        canCreateDirectories: Bool
    ) async -> URL? {
        await sheets.chooseOpenURLs { panel in
            panel.title = title
            panel.prompt = prompt
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = canCreateDirectories
            panel.allowsMultipleSelection = false
            panel.directoryURL = directoryURL
        }?.first
    }

    public func chooseLibraryPackage(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?
    ) async -> URL? {
        await sheets.chooseOpenURLs { panel in
            Self.configureLibraryPackagePanel(panel, title: title, prompt: prompt, startingAt: directoryURL)
        }?.first
    }

    /// A `.kromoralibrary` package is a file-package item, not a plain directory, so the panel must
    /// allow files as well as directories. Validation of the choice stays with ``ActiveLibrarySelection``.
    static func configureLibraryPackagePanel(
        _ panel: NSOpenPanel, title: String, prompt: String, startingAt directoryURL: URL?
    ) {
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directoryURL
    }
}
#endif
