import Foundation
import Observation

/// The device-local libraries, their storage, the preview cache and verified transfers, as one
/// model for the screens that manage them. Replacing the open library goes through `AppLaunch`, so
/// pending work is drained before the next package takes its writer lease.
@MainActor
@Observable
final class LibraryStorageModel {
    private enum TransferRetryAction {
        case export
        case importArchive
    }

    private(set) var entries: [LocalLibraryInstanceEntry] = []
    private(set) var activeID: UUID?
    private(set) var storageBytes: [UUID: Int64] = [:]
    private(set) var availableBytes: Int64?
    private(set) var previewCacheBytes: Int64 = 0
    private(set) var exportEstimateText: String?
    var errorMessage: String?
    private(set) var transferError: String?
    private var statusText: String?
    var isConfirmingRestore = false

    @ObservationIgnored private var pendingRestore:
        (LibraryTransferService.PreparedImport, UUID?, Bool)?
    @ObservationIgnored private var retryAction: TransferRetryAction = .importArchive
    @ObservationIgnored private let launch: AppLaunch
    @ObservationIgnored private let cachesRoot: URL
    @ObservationIgnored private let availableCapacity: @MainActor () -> Int64?

    init(
        launch: AppLaunch, cachesRoot: URL = KromoraStorage.cachesRoot(),
        availableCapacity: @escaping @MainActor () -> Int64? = LibraryStorageModel.deviceCapacity
    ) {
        self.launch = launch
        self.cachesRoot = cachesRoot
        self.availableCapacity = availableCapacity
    }

    private var transferService: LibraryTransferService { launch.libraryTransfers }
    private var transferTask: Task<Void, Never>? {
        get { transferService.activeTask }
        set { transferService.activeTask = newValue }
    }
    private var registry: LocalLibraryRegistry { launch.localLibraryRegistry }

    var isTransferring: Bool { transferTask != nil }
    /// A transfer outlives its screen, so a reopened one still shows it and can cancel it.
    var transferMessage: String? {
        statusText ?? (transferTask == nil ? nil : transferService.message)
    }
    var interruptedTransfers: [LedgerTransferJob] { transferService.interrupted }

    func isOpen(_ entry: LocalLibraryInstanceEntry) -> Bool { entry.instanceID == activeID }

    func canDelete(_ entry: LocalLibraryInstanceEntry) -> Bool {
        !isOpen(entry) && entry.kind == .appLocal
    }

    func bytes(of entry: LocalLibraryInstanceEntry) -> Int64 { storageBytes[entry.instanceID] ?? 0 }

    static func byteDescription(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func deviceCapacity() -> Int64? {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return values?.volumeAvailableCapacityForImportantUsage.map { Int64($0) }
    }

    /// Called when a management screen appears.
    func load() async {
        transferService.reconcileInterrupted()
        await refresh()
    }

    func refresh() async {
        do {
            let snapshot = try registry.loadSnapshot()
            entries = snapshot.entries
            activeID = snapshot.activeInstanceID
            let packageURLs = snapshot.entries.map {
                ($0.instanceID, registry.managedPackageURL(for: $0))
            }
            let sizes = await Self.measureStorage(packages: packageURLs, caches: cachesRoot)
            storageBytes = sizes.packages
            previewCacheBytes = sizes.caches
            availableBytes = availableCapacity()
            if let packageURL = launch.viewModel?.portablePackageURL,
                let estimate = try? await transferService.exportSpaceEstimate(
                    for: packageURL, destination: packageURL)
            {
                exportEstimateText =
                    "Export needs about \(Self.byteDescription(estimate.peak)) at peak (snapshot plus archive)."
            } else {
                exportEstimateText = nil
            }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Directory walks can touch tens of thousands of files, so they stay off the main actor.
    @concurrent
    private static func measureStorage(
        packages: [(UUID, URL)], caches: URL
    ) async -> (packages: [UUID: Int64], caches: Int64) {
        var sizes: [UUID: Int64] = [:]
        for (id, url) in packages { sizes[id] = directorySize(url) }
        return (sizes, directorySize(caches))
    }

    private nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard
            let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return 0 }
        return enumerator.reduce(Int64(0)) { total, item in
            guard let url = item as? URL,
                let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { return total }
            return total + Int64(size)
        }
    }

    // MARK: - Libraries

    /// Creates a library and opens it.
    func create(named name: String) async {
        do {
            let entry = try registry.createInstance(displayName: Self.normalized(name))
            await refresh()
            await open(entry.instanceID)
        } catch { errorMessage = error.localizedDescription }
    }

    func rename(_ instanceID: UUID, to name: String) async {
        do {
            _ = try registry.updateDisplayName(Self.normalized(name), forInstance: instanceID)
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func open(_ instanceID: UUID) async {
        let outcome = await launch.replaceLibrary(with: instanceID) { _ in .cancel }
        guard outcome != .declined else {
            errorMessage = launch.replacementError ?? "Could not open this library."
            return
        }
        await refresh()
    }

    /// Permanently removes a library that is not open. The screen asks before calling this.
    func delete(_ instanceID: UUID) async {
        do {
            try registry.deleteAppLocalInstance(instanceID)
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    /// Removes rebuildable caches only. Originals and edits live in the library packages.
    func clearPreviewCache() async {
        do {
            if FileManager.default.fileExists(atPath: cachesRoot.path) {
                try FileManager.default.removeItem(at: cachesRoot)
            }
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private static func normalized(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    // MARK: - Transfers

    /// A Mac panel returns a URL whose scope is already started; the iOS picker's is not.
    private static func access(to url: URL) -> SecurityScopedResourceAccess {
        #if os(macOS)
            .systemGranted(for: url)
        #else
            .startAccessing(url) ?? .systemGranted(for: url, stop: { _ in })
        #endif
    }

    func exportActiveLibrary() async {
        guard let activeID, let model = launch.viewModel, let session = model.portableLibrary else {
            errorMessage = "The active library is not ready to export."
            return
        }
        let package = session.package
        let lease = session.lease
        let destination: URL
        let accessURL: URL
        #if os(macOS)
            guard
                let chosen = await launch.fileDialog.chooseSaveFile(
                    title: "Export Verified Library",
                    suggestedName: LibraryTransferService.uniqueExportName(for: activeID),
                    allowedContentTypes: [.kromoraTransfer], startingAt: nil)
            else { return }
            destination = chosen
            accessURL = chosen
        #else
            guard
                let folder = await launch.fileDialog.chooseFolder(
                    title: "Export Verified Library", prompt: "Choose Export Folder",
                    startingAt: nil,
                    canCreateDirectories: false)
            else { return }
            destination = folder.appendingPathComponent(
                LibraryTransferService.uniqueExportName(for: activeID))
            accessURL = folder
        #endif
        let access = Self.access(to: accessURL)
        transferError = nil
        statusText = "Exporting and verifying library…"
        retryAction = .export
        transferTask = Task {
            defer { access.release() }
            do {
                _ = try await transferService.exportLibrary(
                    package: package, lease: lease, to: destination,
                    isCancelled: { Task.isCancelled })
                statusText = transferService.message
                transferError = nil
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
            await refresh()
        }
    }

    func importLibrary() async {
        guard
            let urls = await launch.fileDialog.chooseFiles(
                title: "Import Verified Library", allowedContentTypes: [.data],
                allowsMultipleSelection: false, startingAt: nil), let archive = urls.first
        else { return }
        let access = Self.access(to: archive)
        transferError = nil
        statusText = "Checking archive and available space…"
        retryAction = .importArchive
        transferTask = Task {
            defer { access.release() }
            do {
                let staged = try await transferService.prepareImport(
                    archive: archive,
                    activePackageURL: launch.viewModel?.portablePackageURL,
                    isCancelled: { Task.isCancelled })
                offerRestore(staged)
                statusText = "Verified archive ready to restore."
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
        }
    }

    /// Asks for the source or destination again after a failed transfer.
    func retryTransfer() async {
        transferError = nil
        statusText = "Choose the source or destination again to retry."
        switch retryAction {
        case .export: await exportActiveLibrary()
        case .importArchive: await importLibrary()
        }
    }

    func retryInterrupted(_ job: LedgerTransferJob) {
        let session = launch.viewModel?.portableLibrary
        transferError = nil
        statusText = "Retrying transfer…"
        transferTask = Task {
            do {
                if let staged = try await transferService.retry(
                    job.id, package: session?.package, lease: session?.lease,
                    activePackageURL: launch.viewModel?.portablePackageURL,
                    isCancelled: { Task.isCancelled })
                {
                    offerRestore(staged)
                }
                statusText = transferService.message
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
            await refresh()
        }
    }

    func discardInterrupted(_ id: LedgerTransferJob.ID) {
        transferService.discardInterrupted(id)
    }

    func cancelTransfer() { transferTask?.cancel() }

    private func offerRestore(_ staged: LibraryTransferService.PreparedImport) {
        pendingRestore = (staged, staged.matchingInstanceID, staged.isIdenticalToRegisteredCopy)
        isConfirmingRestore = true
    }

    var restoreDescription: String {
        guard let (prepared, matchingID, identical) = pendingRestore else { return "" }
        let identity = prepared.identity
        let relation: String
        if matchingID == nil {
            relation = "No local copy of this library is registered."
        } else if identical {
            relation = "This archive is identical to a registered copy."
        } else {
            relation = "This archive differs from a registered copy. Both copies will be preserved."
        }
        return
            "\(relation) The archive contains about \(Self.byteDescription(Int64(clamping: identity.totalBytes))) of verified data. Restoring makes a new library instance and does not open it automatically."
    }

    private func reportTransferFailure(_ error: Error) {
        if error is CancellationError
            || (error as? PortableLibraryTransferArchive.Failure) == .cancelled
        {
            transferError = nil
            statusText = "Transfer cancelled. Existing libraries were preserved."
        } else {
            transferError = error.localizedDescription
            statusText = "Transfer failed. You can retry."
        }
    }

    func confirmRestore() {
        guard let (prepared, sourceID, _) = pendingRestore else { return }
        transferTask = Task {
            do {
                let result = try await transferService.completeImport(
                    prepared, sourceInstanceID: sourceID, isCancelled: { Task.isCancelled })
                statusText = "Restored as a separate library (\(result.fileCount) files)."
                transferError = nil
            } catch { reportTransferFailure(error) }
            transferTask = nil
            await refresh()
        }
        pendingRestore = nil
    }

    func discardPendingRestore() {
        if let prepared = pendingRestore?.0 { transferService.cancel(prepared) }
        pendingRestore = nil
    }
}
