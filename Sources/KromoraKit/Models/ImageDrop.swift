import Foundation

/// Platform-neutral staging for the items a library drop delivers.
///
/// A drop source redeems its items into a fresh directory under the temporary folder. The source
/// adapter supplies the redemption (macOS file promises live in `Presentation/ImageDropPasteboard`),
/// and the shared import path sees only file-backed URLs and failure text.
@MainActor
enum ImageDrop {
    struct PromiseReceiveResult: Sendable, Equatable {
        let urls: [URL]
        let failures: [String]
    }

    /// Redeems a drop's items into `directory` and reports the file-backed results. Native sources
    /// (AppKit file promises) and future mobile sources each supply one; the shared coordinator
    /// never sees the source's own objects.
    typealias ItemReceiver = @MainActor (_ directory: URL) async -> PromiseReceiveResult

    private static var dropsRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Kromora Drops", isDirectory: true)
    }

    static func makeDropDirectory() throws -> URL {
        let directory = dropsRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        return directory
    }

    /// Drop directories are transport only. Once the library has adopted the originals, remove all
    /// old directories so failed or abandoned drags cannot accumulate under the temporary folder.
    static func purgeDropDirectories(except keep: URL? = nil) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: dropsRoot, includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries where entry.standardizedFileURL != keep?.standardizedFileURL {
            try? fileManager.removeItem(at: entry)
        }
    }
}
