import Foundation

/// The platform side of the export workflow. The common coordinators decide what to export, from
/// which snapshot and under which options; an implementation decides how the user picks a
/// destination and where a finished file goes. The Mac implementation is `AppKitExportDelivery`.
/// Every method runs on the main actor, and each value crossing the seam is plain data or a
/// closure the workflow owns, so no native panel, picker, or pasteboard type leaks into the common
/// code.
@MainActor
protocol ExportDelivering: AnyObject {
    /// Shows the batch setup (settings, then a folder, with Back between them). Nil when cancelled.
    func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice?
    /// The destination for an external-editor TIFF. Nil when cancelled.
    func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL?
    /// Asks whether the bundle keeps the original's embedded metadata. True when the first button is chosen.
    func confirmOriginalBundleMetadata(
        message: String, informativeText: String, buttons: [String]
    ) async -> Bool
    /// The folder that receives an original + settings bundle. Nil when cancelled.
    func chooseOriginalBundleLocation(directory: URL?) async -> URL?
    /// Opens a finished external-editor file in its default application.
    func openInExternalEditor(_ url: URL)
    /// Presents the sharing picker for `share`. False when there is nowhere to show it, and the caller
    /// then ends the session.
    func presentShare(_ share: ExportShare) -> Bool
    /// Replaces the clipboard's contents with the encoded images. False when the clipboard refuses them.
    func writeToPasteboard(_ images: [Data]) -> Bool
}

/// The batch setup the user confirms: the items being exported and the remembered defaults that
/// the setup starts from. Values only, so it crosses from the coordinator to the presentation.
struct BatchExportSetup {
    let items: [ExportCoordinator.BatchItem]
    let defaultFolderURL: URL?
    let format: ExportFormat
    let quality: Double
    let photosAvailable: Bool
    /// Batch naming: the remembered rule and the example photo it previews. Nil for a single photo.
    let batchNaming: BatchExportNaming?
    /// The remembered name for a single photo. Nil for a batch.
    let singleName: String?
}

/// The remembered batch naming rule and the example it previews.
struct BatchExportNaming {
    let policy: ExportFilenamePolicy
    let exampleStem: String
    let exampleLook: String?
}

/// What the user confirmed: the folder and the complete options, naming included.
struct BatchExportChoice {
    let folder: URL
    let options: ExportOptions
    /// The typed base name for a single photo. Nil for a batch.
    let singleOutputName: String?
}

/// One file a sharing destination requests. `render` runs when the destination asks for the file,
/// at most once per request, and returns the file it wrote.
struct ExportShareFile: Sendable {
    let name: String
    let render: @MainActor @Sendable () async throws -> URL
}

/// A Share session the delivery presents. Its files render lazily, when the chosen service asks.
struct ExportShare: Sendable {
    /// The session's private directory, standardized. It is the session's identity.
    let directory: URL
    let files: [ExportShareFile]
    /// Copies the session's photos to the clipboard. The delivery awaits it, then calls `finish`.
    let copy: @MainActor @Sendable () async -> Void
    /// Ends the session and removes its directory. Safe to call more than once.
    let finish: @MainActor @Sendable () -> Void
}

/// One file of a library drag: the name a destination sees and the write that runs once it accepts.
struct LibraryDragFile: Sendable {
    let fileName: String
    let write: @MainActor @Sendable (URL) async throws -> Void
}
