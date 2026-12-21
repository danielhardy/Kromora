// Diagnostic-only fakes for scripts/ios-import-probe.sh. This file is never part of the app or the
// test target. It proves that the shared import plan and coordinators construct and run against
// fake platform services, with no AppKit panel, pasteboard, or mount discovery involved.
import Foundation
import UniformTypeIdentifiers

/// SwiftPM generates `Bundle.module`; a direct swiftc typecheck of the sources must supply it.
extension Bundle {
    static var module: Bundle { .main }
}

@MainActor
final class ProbeFileDialog: FileDialogProviding {
    var files: [URL]?
    var folder: URL?

    init(files: [URL]? = nil, folder: URL? = nil) {
        self.files = files
        self.folder = folder
    }

    func chooseFiles(
        title: String,
        allowedContentTypes: [UTType],
        allowsMultipleSelection: Bool,
        startingAt directoryURL: URL?
    ) async -> [URL]? { files }

    func chooseFolder(
        title: String,
        prompt: String,
        startingAt directoryURL: URL?,
        canCreateDirectories: Bool
    ) async -> URL? { folder }
}

struct ProbeMediaVolumeProvider: MediaVolumeProviding {
    func discover() async -> [MediaVolume] { [] }

    func scan(_ volume: MediaVolume) async throws -> MediaVolumeScanResult {
        MediaVolumeScanResult(files: [], warnings: [])
    }
}

@MainActor
final class ProbeImportDestination: PackageSourceImportDestination {
    var isShuttingDown = false
    var isPackageAvailable = true
    private(set) var outcomes: [String] = []

    func reportPackageUnavailable() { outcomes.append("unavailable") }
    func mergeCommittedImports() {}
    func reloadCollection() async throws {}

    func selectionFence() -> ImportOpenFence {
        ImportOpenFence(loadGeneration: 0, selectedIDs: [], activeID: nil)
    }

    func openAsset(_ assetID: PortablePhotoAssetID, ifUnchangedSince fence: ImportOpenFence) {}
    func presentOutcome(_ summary: ImportOutcomeSummary, prefix: String) { outcomes.append(prefix) }
    func presentStatus(_ message: String) { outcomes.append(message) }
    func presentError(_ message: String) { outcomes.append(message) }

    func openImages(
        urls: [URL],
        operationID: UUID,
        selectionFence: ImportOpenFence?,
        completion: @escaping @MainActor (ImportOutcomeSummary?) -> Void
    ) { completion(nil) }

    func finishMediaImport(_ summary: ImportOutcomeSummary, operationID: UUID) {}
    func cancelMediaImport() {}
}

/// Exercises every shared entry point with fakes. Typechecking this function proves the seams are
/// complete for iOS; it is not executed.
@MainActor
func probeSharedImportWithFakeServices() async {
    let destination = ProbeImportDestination()
    let imports = LibraryImportCoordinator(
        package: nil,
        isShuttingDown: { false },
        publishProgress: { _ in },
        publishStatus: { _ in }
    )
    let coordinator = PackageSourceImportCoordinator(imports: imports, destination: destination)
    coordinator.importDroppedItems { _ in ImageDrop.PromiseReceiveResult(urls: [], failures: []) }
    _ = coordinator.openSourceFolder(url: URL(fileURLWithPath: "/tmp/probe"))

    let workflow = LibraryMediaWorkflowCoordinator(
        provider: ProbeMediaVolumeProvider(),
        fileDialog: ProbeFileDialog(folder: URL(fileURLWithPath: "/tmp/probe"))
    )
    await workflow.chooseSourceFolder(startingAt: nil)
    coordinator.shutdown()
}
