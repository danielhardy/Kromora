import SwiftUI

/// The libraries on this device, the explicit export and import that move one, and the space they
/// use. `LibraryStorageModel` owns the work; this list asks before anything is deleted.
struct LibraryStorageList: View {
    let model: LibraryStorageModel
    /// "iPhone", "iPad" or "Mac".
    let deviceName: String
    var rowHeight: Double = 44

    @State private var isNaming = false
    @State private var newName = ""
    @State private var renameID: UUID?
    @State private var renameText = ""
    @State private var deleteEntry: LocalLibraryInstanceEntry?

    static func name(of entry: LocalLibraryInstanceEntry) -> String {
        entry.displayName ?? "Library"
    }

    static func deleteTitle(of entry: LocalLibraryInstanceEntry) -> String {
        "Delete “\(name(of: entry))”?"
    }

    static func deleteMessage(deviceName: String) -> String {
        "Its photos, originals and edits are permanently removed from this \(deviceName). "
            + "Export it first if you want to keep a copy."
    }

    var body: some View {
        List {
            librariesSection
            transferSection
            storageSection
        }
        .task { await model.load() }
        .alert("New Library", isPresented: $isNaming) {
            TextField("Library name", text: $newName)
            Button("Create") {
                let name = newName
                Task { await model.create(named: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Rename Library",
            isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })
        ) {
            TextField("Library name", text: $renameText)
            Button("Save") {
                guard let id = renameID else { return }
                renameID = nil
                Task { await model.rename(id, to: renameText) }
            }
            Button("Cancel", role: .cancel) { renameID = nil }
        }
        .confirmationDialog(
            deleteEntry.map(Self.deleteTitle(of:)) ?? "",
            isPresented: Binding(
                get: { deleteEntry != nil }, set: { if !$0 { deleteEntry = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Library", role: .destructive) {
                guard let id = deleteEntry?.instanceID else { return }
                deleteEntry = nil
                Task { await model.delete(id) }
            }
            Button("Cancel", role: .cancel) { deleteEntry = nil }
        } message: {
            Text(Self.deleteMessage(deviceName: deviceName))
        }
        .alert(
            "Libraries",
            isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert(
            "Verified library ready",
            isPresented: Binding(
                get: { model.isConfirmingRestore }, set: { model.isConfirmingRestore = $0 })
        ) {
            Button("Restore as New Library") { model.confirmRestore() }
            Button("Cancel", role: .cancel) { model.discardPendingRestore() }
        } message: {
            Text(model.restoreDescription)
        }
    }

    private var librariesSection: some View {
        Section {
            ForEach(model.entries, id: \.instanceID) { entry in libraryRow(entry) }
            actionRow("New library", symbol: "plus") {
                newName = ""
                isNaming = true
            }
        } header: {
            Text("On this \(deviceName)")
        } footer: {
            Text("Hold a library to rename or delete it. The open library can’t be deleted.")
        }
    }

    private func libraryRow(_ entry: LocalLibraryInstanceEntry) -> some View {
        let isOpen = model.isOpen(entry)
        let size = LibraryStorageModel.byteDescription(model.bytes(of: entry))
        return Button {
            if !isOpen { Task { await model.open(entry.instanceID) } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "books.vertical")
                    .foregroundStyle(KromoraTheme.primaryAccent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.name(of: entry)).foregroundStyle(.primary)
                    Text(isOpen ? "Open now · \(size)" : size)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isOpen {
                    Image(systemName: "checkmark")
                        .foregroundStyle(KromoraTheme.primaryAccent)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Rename", systemImage: "pencil") {
                renameText = entry.displayName ?? ""
                renameID = entry.instanceID
            }
            Button("Delete", systemImage: "trash", role: .destructive) { deleteEntry = entry }
                .disabled(!model.canDelete(entry))
        }
        .accessibilityIdentifier("library-storage-row")
    }

    private var transferSection: some View {
        Section {
            if let message = model.transferMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(message)
                    if let error = model.transferError {
                        Text(error).font(.caption).foregroundStyle(.red)
                        Button("Retry") { Task { await model.retryTransfer() } }
                    }
                    if model.isTransferring {
                        ProgressView()
                        Button("Cancel transfer", role: .cancel) { model.cancelTransfer() }
                    }
                }
                .buttonStyle(.borderless)
            }
            ForEach(model.interruptedTransfers) { job in interruptedRow(job) }
            actionRow("Export this library", symbol: "square.and.arrow.up") {
                Task { await model.exportActiveLibrary() }
            }
            .disabled(model.activeID == nil || model.isTransferring)
            actionRow("Import a library", symbol: "folder") {
                Task { await model.importLibrary() }
            }
            .disabled(model.isTransferring)
        } header: {
            Text("Move this library")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Importing adds a separate library. It never replaces one you already have.")
                if let estimate = model.exportEstimateText { Text(estimate) }
            }
        }
    }

    private func interruptedRow(_ job: LedgerTransferJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.kind == .export ? "Unfinished export" : "Unfinished import")
            Text(job.failure ?? "").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Retry") { model.retryInterrupted(job) }
                    .accessibilityIdentifier("transfer-retry-interrupted")
                Button("Discard", role: .destructive) { model.discardInterrupted(job.id) }
            }
            .buttonStyle(.borderless)
            .disabled(model.isTransferring)
        }
    }

    private var storageSection: some View {
        Section {
            LabeledContent(
                "Available on this \(deviceName)",
                value: model.availableBytes.map(LibraryStorageModel.byteDescription)
                    ?? "Unavailable")
            LabeledContent(
                "Preview cache",
                value: LibraryStorageModel.byteDescription(model.previewCacheBytes))
            Button("Clear preview cache") { Task { await model.clearPreviewCache() } }
                .tint(KromoraTheme.primaryAccent)
                .frame(minHeight: rowHeight)
                .disabled(model.previewCacheBytes == 0)
        } header: {
            Text("Storage")
        } footer: {
            Text(
                "Clearing the cache is safe. Previews are rebuilt, and your photos and edits stay.")
        }
    }

    private func actionRow(
        _ title: String, symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: symbol)
                    .foregroundStyle(KromoraTheme.primaryAccent)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
