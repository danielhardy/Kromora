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
    let launch: AppLaunch
    @Environment(\.dismiss) private var dismiss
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
    @State private var transferTask: Task<Void, Never>?
    @State private var transferMessage: String?
    @State private var transferError: String?
    @State private var pendingRestore: (URL, PortableLibrarySnapshotIdentity, UUID?, Bool)?
    @State private var restoreConfirmation = false
    @State private var retryAction: TransferRetryAction = .importArchive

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
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await refresh() }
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

    private var transferSection: some View {
        Section("Verified transfer") {
            if let transferMessage {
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
        }
    }

    private var restoreDescription: String {
        guard let (_, identity, matchingID, identical) = pendingRestore else { return "" }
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
        guard
            let folder = await launch.fileDialog.chooseFolder(
                title: "Export Verified Library", prompt: "Choose Export Folder", startingAt: nil,
                canCreateDirectories: false)
        else { return }
        let destination = folder.appendingPathComponent(
            "Kromora-Library-\(activeID.uuidString.prefix(8)).kromora-transfer")
        let access = SecurityScopedResourceAccess.systemGranted(for: folder)
        startTransfer("Exporting and verifying library…", retry: .export) {
            defer { access.release() }
            try PortableLibraryTransferArchive.export(
                package: package, holding: lease, to: destination
            ) {
                Task.isCancelled
            }
            return "Export complete: \(destination.lastPathComponent)"
        }
    }

    private func chooseImportSource() async {
        guard
            let urls = await launch.fileDialog.chooseFiles(
                title: "Import Verified Library", allowedContentTypes: [.data],
                allowsMultipleSelection: false, startingAt: nil), let archive = urls.first
        else { return }
        let access = SecurityScopedResourceAccess.systemGranted(for: archive)
        let registry = registry
        transferError = nil
        transferMessage = "Checking archive and available space…"
        retryAction = .importArchive
        transferTask = Task {
            defer { access.release() }
            do {
                let staged = try await Self.runCancellable {
                    try Self.stageImport(archive: archive, registry: registry)
                }
                pendingRestore = staged
                restoreConfirmation = true
                transferMessage = "Verified archive ready to restore."
            } catch {
                reportTransferFailure(error)
            }
            transferTask = nil
        }
    }

    /// Unpacks and verifies an archive into temporary staging, then compares it with registered
    /// copies of the same logical library by verified content. Staging is removed on any failure.
    private nonisolated static func stageImport(
        archive: URL, registry: LocalLibraryRegistry
    ) throws -> (URL, PortableLibrarySnapshotIdentity, UUID?, Bool) {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: archive.path)
        let archiveBytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard
            let capacity = try URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            ).volumeAvailableCapacityForImportantUsage
        else { throw PortableLibraryTransferArchive.Failure.insufficientSpace }
        guard archiveBytes >= 0, UInt64(archiveBytes) <= UInt64(capacity) / 2 else {
            throw PortableLibraryTransferArchive.Failure.insufficientSpace
        }
        let stagingRoot = fm.temporaryDirectory.appendingPathComponent(
            "KromoraTransfer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
        var staged = false
        defer { if !staged { try? fm.removeItem(at: stagingRoot) } }
        let snapshot = stagingRoot.appendingPathComponent("snapshot", isDirectory: true)
        _ = try PortableLibraryTransferArchive.importArchive(
            at: archive, to: snapshot, availableBytes: UInt64(capacity),
            isCancelled: { Task.isCancelled })
        let identity = try PortableLibraryBackup.verifiedInventory(at: snapshot).identity
        var matchingID: UUID?
        var identical = false
        for entry in try registry.loadSnapshot().entries
        where entry.logicalLibraryID == identity.libraryID {
            try Task.checkCancellation()
            if matchingID == nil { matchingID = entry.instanceID }
            // A live or damaged local copy that cannot be verified is treated as divergent.
            if let localURL = try? registry.resolve(entry.instanceID).url,
                (try? PortableLibraryBackup.verifiedInventory(at: localURL).identity
                    .checkpointDigest) == identity.checkpointDigest
            {
                matchingID = entry.instanceID
                identical = true
                break
            }
        }
        staged = true
        return (snapshot, identity, matchingID, identical)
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
        guard let (snapshot, _, sourceID, _) = pendingRestore else { return }
        let destinationRegistry = registry
        startTransfer("Restoring verified copy…") {
            defer { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) }
            let result = try PortableLibraryRestore.run(
                from: snapshot, into: destinationRegistry,
                options: .init(sourceInstanceID: sourceID, displayName: "Imported Library"),
                isCancelled: { Task.isCancelled })
            return "Restored as a separate library (\(result.fileCount) files)."
        }
        pendingRestore = nil
    }

    private func discardPendingRestore() {
        if let snapshot = pendingRestore?.0 {
            try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent())
        }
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
                ($0.instanceID, registry.packageURL(forInstanceID: $0.instanceID))
            }
            let cachesURL = KromoraStorage.cachesRoot()
            let sizes = await Self.measureStorage(packages: packageURLs, caches: cachesURL)
            storageBytes = sizes.packages
            cleanCacheSize = sizes.caches
            let values = try URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            availableBytes = values.volumeAvailableCapacityForImportantUsage.map { Int64($0) }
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
        dismiss()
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
