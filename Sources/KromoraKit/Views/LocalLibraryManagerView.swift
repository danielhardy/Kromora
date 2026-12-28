import Foundation
import SwiftUI
import UniformTypeIdentifiers

private enum TransferRetryAction {
    case export
    case importArchive
}

/// Shared controls for device-local library instances. Library replacement always goes through
/// AppLaunch so pending work is drained before the next package acquires its writer lease.
@MainActor
struct LocalLibraryManagerView: View {
    static let windowID = "manageLibraries"
    let launch: AppLaunch
    @State private var entries: [LocalLibraryInstanceEntry] = []
    @State private var activeID: UUID?
    @State private var name = ""
    @State private var renameText = ""
    @State private var renameID: UUID?
    @State private var deleteEntry: LocalLibraryInstanceEntry?
    @State private var errorMessage: String?
    @State private var storageBytes: [UUID: Int64] = [:]
    @State private var availableBytes: Int64?
    @State private var cleanCacheSize: Int64 = 0
    @State private var transferMessage: String?
    @State private var transferError: String?
    @State private var pendingRestore: (LibraryTransferService.PreparedImport, UUID?, Bool)?
    @State private var restoreConfirmation = false
    @State private var retryAction: TransferRetryAction = .importArchive
    @State private var exportEstimateText: String?

    private var transferService: LibraryTransferService { launch.libraryTransfers }
    private var transferTask: Task<Void, Never>? {
        get { transferService.activeTask }
        nonmutating set { transferService.activeTask = newValue }
    }

    private var registry: LocalLibraryRegistry { launch.localLibraryRegistry }
    private var errorPresented: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    var body: some View {
        NavigationStack {
            List {
                librariesSection
                transferSection
                storageSection
            }
            .navigationTitle("Manage Libraries")
            .tint(KromoraTheme.primaryAccent)
            .task {
                transferService.reconcileInterrupted()
                await refresh()
            }
            .alert(
                "Rename Library",
                isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })
            ) {
                TextField("Library name", text: $renameText)
                Button("Save") { Task { await rename() } }
                Button("Cancel", role: .cancel) { renameID = nil }
            }
            .confirmationDialog(
                "Delete this local library?",
                isPresented: Binding(
                    get: { deleteEntry != nil }, set: { if !$0 { deleteEntry = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete Library", role: .destructive) { Task { await delete() } }
                Button("Cancel", role: .cancel) { deleteEntry = nil }
            } message: {
                Text(
                    "Its package, originals, and edits will be permanently removed from this device."
                )
            }
            .alert("Library Manager", isPresented: errorPresented) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("Verified library ready", isPresented: $restoreConfirmation) {
                Button("Restore as New Library") { confirmRestore() }
                Button("Cancel", role: .cancel) { discardPendingRestore() }
            } message: {
                Text(restoreDescription)
            }
        }
    }

    /// A Mac panel returns a URL whose scope is already started; the iOS picker's is not.
    private static func access(to url: URL) -> SecurityScopedResourceAccess {
        #if os(macOS)
            .systemGranted(for: url)
        #else
            .startAccessing(url) ?? .systemGranted(for: url, stop: { _ in })
        #endif
    }

    private var transferSection: some View {
        Section("Verified transfer") {
            // A transfer outlives this view, so a reopened one still shows it and can cancel it.
            if let transferMessage = transferMessage
                ?? (transferTask == nil ? nil : transferService.message)
            {
                VStack(alignment: .leading, spacing: 6) {
                    Text(transferMessage)
                    if let transferError {
                        Text(transferError).font(.caption).foregroundStyle(.red)
                        Button("Retry") { retryTransfer() }
                    }
                    if transferTask != nil {
                        ProgressView()
                        Button("Cancel transfer", role: .cancel) { transferTask?.cancel() }
                    }
                }
            }
            ForEach(transferService.interrupted) { job in interruptedRow(job) }
            Button("Export Active Library…", systemImage: "square.and.arrow.up") {
                Task { await chooseExportDestination() }
            }
            .disabled(activeID == nil || transferTask != nil)
            Button("Import Verified Library…", systemImage: "square.and.arrow.down") {
                Task { await chooseImportSource() }
            }
            .disabled(transferTask != nil)
            Text("Imports create a separate local copy. Existing libraries are never replaced.")
                .font(.caption).foregroundStyle(.secondary)
            if let exportEstimateText {
                Text(exportEstimateText)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func interruptedRow(_ job: LedgerTransferJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.kind == .export ? "Unfinished export" : "Unfinished import")
            Text(job.failure ?? "").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Retry") { retryInterrupted(job) }
                    .accessibilityIdentifier("transfer-retry-interrupted")
                Button("Discard", role: .destructive) { transferService.discardInterrupted(job.id) }
            }
            .buttonStyle(.borderless)
            .disabled(transferTask != nil)
        }
    }

    private func retryInterrupted(_ job: LedgerTransferJob) {
        let session = launch.viewModel?.portableLibrary
        transferError = nil
        transferMessage = "Retrying transfer…"
        transferTask = Task {
            do {
                if let staged = try await transferService.retry(
                    job.id, package: session?.package, lease: session?.lease,
                    activePackageURL: launch.viewModel?.portablePackageURL,
                    isCancelled: { Task.isCancelled })
                {
                    pendingRestore = (
                        staged, staged.matchingInstanceID, staged.isIdenticalToRegisteredCopy
                    )
                    restoreConfirmation = true
                }
                transferMessage = transferService.message
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
            await refresh()
        }
    }

    private var restoreDescription: String {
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
            "\(relation) The archive contains about \(byteDescription(Int64(clamping: identity.totalBytes))) of verified data. Restoring makes a new library instance and does not open it automatically."
    }

    private func chooseExportDestination() async {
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
        transferMessage = "Exporting and verifying library…"
        retryAction = .export
        transferTask = Task {
            defer { access.release() }
            do {
                _ = try await transferService.exportLibrary(
                    package: package, lease: lease, to: destination,
                    isCancelled: { Task.isCancelled })
                transferMessage = transferService.message
                transferError = nil
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
            await refresh()
        }
    }

    private func chooseImportSource() async {
        guard
            let urls = await launch.fileDialog.chooseFiles(
                title: "Import Verified Library", allowedContentTypes: [.data],
                allowsMultipleSelection: false, startingAt: nil), let archive = urls.first
        else { return }
        let access = Self.access(to: archive)
        transferError = nil
        transferMessage = "Checking archive and available space…"
        retryAction = .importArchive
        transferTask = Task {
            defer { access.release() }
            do {
                let staged = try await transferService.prepareImport(
                    archive: archive,
                    activePackageURL: launch.viewModel?.portablePackageURL,
                    isCancelled: { Task.isCancelled })
                pendingRestore = (
                    staged, staged.matchingInstanceID, staged.isIdenticalToRegisteredCopy
                )
                restoreConfirmation = true
                transferMessage = "Verified archive ready to restore."
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
        }
    }

    /// Runs blocking work off the main actor. A `@concurrent` function stays in the caller's task,
    /// so `Task.isCancelled` polled inside the work reflects the Cancel button.
    @concurrent private static func runCancellable<T: Sendable>(
        _ work: @Sendable () throws -> T
    ) async throws -> T {
        try work()
    }

    private func reportTransferFailure(_ error: Error) {
        if error is CancellationError
            || (error as? PortableLibraryTransferArchive.Failure) == .cancelled
        {
            transferError = nil
            transferMessage = "Transfer cancelled. Existing libraries were preserved."
        } else {
            transferError = error.localizedDescription
            transferMessage = "Transfer failed. You can retry."
        }
    }

    private func confirmRestore() {
        guard let (prepared, sourceID, _) = pendingRestore else { return }
        transferTask = Task {
            do {
                let result = try await transferService.completeImport(
                    prepared, sourceInstanceID: sourceID, isCancelled: { Task.isCancelled })
                transferMessage = "Restored as a separate library (\(result.fileCount) files)."
                transferError = nil
            } catch { reportTransferFailure(error) }
            transferTask = nil
            await refresh()
        }
        pendingRestore = nil
    }

    private func discardPendingRestore() {
        if let prepared = pendingRestore?.0 { transferService.cancel(prepared) }
        pendingRestore = nil
    }

    private func startTransfer(
        _ message: String,
        retry: TransferRetryAction = .importArchive,
        operation: @escaping @Sendable () throws -> String
    ) {
        transferError = nil
        transferMessage = message
        retryAction = retry
        transferTask = Task {
            do {
                let result = try await Self.runCancellable { try operation() }
                transferMessage = result
                transferError = nil
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
            await refresh()
        }
    }

    private func retryTransfer() {
        transferError = nil
        transferMessage = "Choose the source or destination again to retry."
        switch retryAction {
        case .export: Task { await chooseExportDestination() }
        case .importArchive: Task { await chooseImportSource() }
        }
    }

    private var librariesSection: some View {
        Section("Local libraries") {
            ForEach(entries, id: \.instanceID) { entry in libraryRow(entry) }
            HStack {
                TextField("New library name", text: $name)
                Button("Create") { Task { await create() } }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var storageSection: some View {
        Section {
            LabeledContent(
                "Available on this device",
                value: availableBytes.map(byteDescription) ?? "Unavailable")
            LabeledContent("Clean cache", value: byteDescription(cleanCacheSize))
            Button("Clear clean cache") { Task { await clearCleanCache() } }
                .disabled(cleanCacheSize == 0)
        } header: {
            Text("Storage")
        } footer: {
            Text(
                "Library storage is durable. Clean cache can be rebuilt and does not contain originals or edits."
            )
        }
    }

    private func libraryRow(_ entry: LocalLibraryInstanceEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(entry.displayName ?? "Untitled Library", systemImage: "books.vertical")
                Spacer()
                if entry.instanceID == activeID {
                    Text("Open").font(.caption).foregroundStyle(.secondary)
                }
            }
            let bytes = storageBytes[entry.instanceID] ?? 0
            LabeledContent("Library storage", value: byteDescription(bytes))
            HStack {
                Button("Open") { Task { await switchTo(entry) } }
                    .disabled(entry.instanceID == activeID)
                Button("Rename") { beginRename(entry) }
                Button("Delete", role: .destructive) { deleteEntry = entry }
                    .disabled(entry.instanceID == activeID || entry.kind != .appLocal)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func beginRename(_ entry: LocalLibraryInstanceEntry) {
        renameID = entry.instanceID
        renameText = entry.displayName ?? ""
    }

    private func refresh() async {
        do {
            let snapshot = try registry.loadSnapshot()
            entries = snapshot.entries
            activeID = snapshot.activeInstanceID
            let packageURLs = snapshot.entries.map {
                ($0.instanceID, registry.managedPackageURL(for: $0))
            }
            let cachesURL = KromoraStorage.cachesRoot()
            let sizes = await Self.measureStorage(packages: packageURLs, caches: cachesURL)
            storageBytes = sizes.packages
            cleanCacheSize = sizes.caches
            let values = try URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            availableBytes = values.volumeAvailableCapacityForImportantUsage.map { Int64($0) }
            if let packageURL = launch.viewModel?.portablePackageURL,
                let estimate = try? await transferService.exportSpaceEstimate(
                    for: packageURL, destination: packageURL)
            {
                exportEstimateText =
                    "Export needs about \(byteDescription(estimate.peak)) at peak (snapshot plus archive)."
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

    private func create() async {
        do {
            let entry = try registry.createInstance(displayName: normalizedName)
            name = ""
            await refresh()
            await switchTo(entry)
        } catch { errorMessage = error.localizedDescription }
    }

    private func rename() async {
        guard let renameID else { return }
        self.renameID = nil
        do {
            _ = try registry.updateDisplayName(normalized(renameText), forInstance: renameID)
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private func switchTo(_ entry: LocalLibraryInstanceEntry) async {
        let outcome = await launch.replaceLibrary(with: entry.instanceID) { _ in .cancel }
        guard outcome != .declined else {
            errorMessage = launch.replacementError ?? "Could not open this library."
            return
        }
        await refresh()
    }

    private func delete() async {
        guard let entry = deleteEntry else { return }
        deleteEntry = nil
        do {
            try registry.deleteAppLocalInstance(entry.instanceID)
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private var normalizedName: String? { normalized(name) }

    private func normalized(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func clearCleanCache() async {
        do {
            try FileManager.default.removeItem(at: KromoraStorage.cachesRoot())
            await refresh()
        } catch { errorMessage = error.localizedDescription }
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

    private func byteDescription(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
