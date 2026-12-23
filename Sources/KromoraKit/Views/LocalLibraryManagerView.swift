import Foundation
import SwiftUI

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

    private var registry: LocalLibraryRegistry { launch.localLibraryRegistry }
    private var errorPresented: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    var body: some View {
        NavigationStack {
            List {
                librariesSection
                storageSection
            }
            .navigationTitle("Manage Libraries")
            .tint(KromoraTheme.primaryAccent)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await refresh() }
            .alert("Rename Library", isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
                TextField("Library name", text: $renameText)
                Button("Save") { Task { await rename() } }
                Button("Cancel", role: .cancel) { renameID = nil }
            }
            .confirmationDialog("Delete this local library?", isPresented: Binding(get: { deleteEntry != nil }, set: { if !$0 { deleteEntry = nil } }), titleVisibility: .visible) {
                Button("Delete Library", role: .destructive) { Task { await delete() } }
                Button("Cancel", role: .cancel) { deleteEntry = nil }
            } message: { Text("Its package, originals, and edits will be permanently removed from this device.") }
            .alert("Library Manager", isPresented: errorPresented) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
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
            LabeledContent("Available on this device", value: availableBytes.map(byteDescription) ?? "Unavailable")
            LabeledContent("Clean cache", value: byteDescription(cleanCacheSize))
            Button("Clear clean cache") { Task { await clearCleanCache() } }
                .disabled(cleanCacheSize == 0)
        } header: {
            Text("Storage")
        } footer: {
            Text("Library storage is durable. Clean cache can be rebuilt and does not contain originals or edits.")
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
            let packageURLs = snapshot.entries.map { ($0.instanceID, registry.packageURL(forInstanceID: $0.instanceID)) }
            let cachesURL = KromoraStorage.cachesRoot()
            let sizes = await Self.measureStorage(packages: packageURLs, caches: cachesURL)
            storageBytes = sizes.packages
            cleanCacheSize = sizes.caches
            let values = try URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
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
        guard outcome != .declined else { errorMessage = launch.replacementError ?? "Could not open this library."; return }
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
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return 0 }
        return enumerator.reduce(Int64(0)) { total, item in
            guard let url = item as? URL, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return total }
            return total + Int64(size)
        }
    }

    private func byteDescription(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
