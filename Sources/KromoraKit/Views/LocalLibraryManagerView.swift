import Foundation
import SwiftUI

/// The Mac window for device-local library instances. `LibraryStorageModel` owns the work.
@MainActor
struct LocalLibraryManagerView: View {
    static let windowID = "manageLibraries"
    @State private var model: LibraryStorageModel
    @State private var name = ""
    @State private var renameText = ""
    @State private var renameID: UUID?
    @State private var deleteEntry: LocalLibraryInstanceEntry?

    init(launch: AppLaunch) {
        _model = State(initialValue: LibraryStorageModel(launch: launch))
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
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
            .task { await model.load() }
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
                "Delete this local library?",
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
                Text(
                    "Its package, originals, and edits will be permanently removed from this device."
                )
            }
            .alert("Library Manager", isPresented: errorPresented) {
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
    }

    private var transferSection: some View {
        Section("Verified transfer") {
            if let transferMessage = model.transferMessage {
                VStack(alignment: .leading, spacing: 6) {
                    Text(transferMessage)
                    if let transferError = model.transferError {
                        Text(transferError).font(.caption).foregroundStyle(.red)
                        Button("Retry") { Task { await model.retryTransfer() } }
                    }
                    if model.isTransferring {
                        ProgressView()
                        Button("Cancel transfer", role: .cancel) { model.cancelTransfer() }
                    }
                }
            }
            ForEach(model.interruptedTransfers) { job in interruptedRow(job) }
            Button("Export Active Library…", systemImage: "square.and.arrow.up") {
                Task { await model.exportActiveLibrary() }
            }
            .disabled(model.activeID == nil || model.isTransferring)
            Button("Import Verified Library…", systemImage: "square.and.arrow.down") {
                Task { await model.importLibrary() }
            }
            .disabled(model.isTransferring)
            Text("Imports create a separate local copy. Existing libraries are never replaced.")
                .font(.caption).foregroundStyle(.secondary)
            if let exportEstimateText = model.exportEstimateText {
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
                Button("Retry") { model.retryInterrupted(job) }
                    .accessibilityIdentifier("transfer-retry-interrupted")
                Button("Discard", role: .destructive) { model.discardInterrupted(job.id) }
            }
            .buttonStyle(.borderless)
            .disabled(model.isTransferring)
        }
    }

    private var librariesSection: some View {
        Section("Local libraries") {
            ForEach(model.entries, id: \.instanceID) { entry in libraryRow(entry) }
            HStack {
                TextField("New library name", text: $name)
                Button("Create") {
                    let newName = name
                    name = ""
                    Task { await model.create(named: newName) }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var storageSection: some View {
        Section {
            LabeledContent(
                "Available on this device",
                value: model.availableBytes.map(LibraryStorageModel.byteDescription)
                    ?? "Unavailable")
            LabeledContent(
                "Clean cache",
                value: LibraryStorageModel.byteDescription(model.previewCacheBytes))
            Button("Clear clean cache") { Task { await model.clearPreviewCache() } }
                .disabled(model.previewCacheBytes == 0)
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
                if model.isOpen(entry) {
                    Text("Open").font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent(
                "Library storage",
                value: LibraryStorageModel.byteDescription(model.bytes(of: entry)))
            HStack {
                Button("Open") { Task { await model.open(entry.instanceID) } }
                    .disabled(model.isOpen(entry))
                Button("Rename") { beginRename(entry) }
                Button("Delete", role: .destructive) { deleteEntry = entry }
                    .disabled(!model.canDelete(entry))
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func beginRename(_ entry: LocalLibraryInstanceEntry) {
        renameID = entry.instanceID
        renameText = entry.displayName ?? ""
    }
}
