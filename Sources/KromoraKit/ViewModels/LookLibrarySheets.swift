import Foundation
import UniformTypeIdentifiers

/// The Look browser's folder and file pickers. Choosing hands the result to the `LUTLibrary`,
/// which owns parsing, security-scoped access, and persistence.
@MainActor
final class LookLibrarySheets {
    private let fileDialog: any FileDialogProviding
    private let library: LUTLibrary

    init(fileDialog: any FileDialogProviding, library: LUTLibrary) {
        self.fileDialog = fileDialog
        self.library = library
    }

    @discardableResult
    func chooseFolder() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            let url = await self.fileDialog.chooseFolder(
                title: "Select Look Folder", prompt: "Choose a folder of Looks",
                startingAt: self.library.folderURL, canCreateDirectories: false
            )
            guard let url else { return }
            self.library.setFolder(url, access: .systemGranted(for: url))
        }
    }

    /// Import one or more external `.cube`/text-based `.look` files from ordinary Finder locations.
    @discardableResult
    func chooseFiles() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            let urls = await self.fileDialog.chooseFiles(
                title: "Import Look",
                allowedContentTypes: [
                    UTType(filenameExtension: "cube"),
                    UTType(filenameExtension: "look"),
                ].compactMap { $0 },
                allowsMultipleSelection: true,
                startingAt: self.library.folderURL
            )
            for url in urls ?? [] {
                self.library.importLUT(from: url, access: .systemGranted(for: url))
            }
        }
    }
}
