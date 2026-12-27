import SwiftUI

/// Durable package revision history, kept separate from the editor's resident undo stack.
/// The same controls are used in the Mac inspector and the iOS photo information sheet.
struct EditHistorySection: View {
    let viewModel: AppViewModel
    /// Owned by the host, so switching inspector tabs keeps the section open and the typed name.
    @Binding var isExpanded: Bool
    @Binding var snapshotName: String
    var includesVirtualCopies = false

    var body: some View {
        InspectorDisclosure("Edit History", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer()
                    Button {
                        viewModel.refreshDurableEditHistory()
                        if includesVirtualCopies { viewModel.refreshVirtualCopyEstimate() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("Refresh edit history")
                }
                if includesVirtualCopies {
                    virtualCopyControls
                }
                HStack(spacing: 6) {
                    TextField("Snapshot name", text: $snapshotName)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        let name = snapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        viewModel.saveEditSnapshot(named: name)
                        snapshotName = ""
                    }
                    .disabled(snapshotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if viewModel.durableEditHistory.isEmpty {
                    Text("No saved edits yet").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.durableEditHistory.reversed(), id: \.revision) { entry in
                        let isCurrent = entry.revision == viewModel.durableCurrentEditRevision
                        Button {
                            viewModel.restoreEditRevision(entry.revision)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.snapshotName ?? "Edit \(entry.revision)")
                                        .lineLimit(1)
                                    Text(
                                        entry.createdAt.formatted(
                                            date: .abbreviated, time: .shortened)
                                    )
                                    .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isCurrent {
                                    Text("Current")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(
                                isCurrent ? KromoraTheme.primaryAccent.opacity(0.12) : .clear
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help(
                            isCurrent
                                ? "Current edit history position" : "Navigate to this edit state")
                    }
                }
            }
            .padding(.top, 8)
        }
        .accessibilityIdentifier("durable-edit-history")
    }

    /// The Mac leaves the action enabled and lets the import preflight explain a refusal.
    private var hasRoomForVirtualCopy: Bool {
        #if os(iOS)
        viewModel.virtualCopySpaceEstimate?.hasRoom ?? true
        #else
        true
        #endif
    }

    @ViewBuilder
    private var virtualCopyControls: some View {
        if let source = viewModel.virtualCopySourceDescription {
            Label(source, systemImage: "square.on.square")
                .font(.caption).foregroundStyle(.secondary)
        }
        #if os(iOS)
        if let estimate = viewModel.virtualCopySpaceEstimate {
            Text(estimate.message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("virtual-copy-space-estimate")
                .onAppear { viewModel.refreshVirtualCopyEstimate() }
        }
        #endif
        if viewModel.canCreateVirtualCopy {
            Button {
                viewModel.createVirtualCopy()
            } label: {
                Label(
                    viewModel.isCreatingVirtualCopy
                        ? "Creating Virtual Copy…" : "Create Virtual Copy",
                    systemImage: "plus.square.on.square"
                )
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isCreatingVirtualCopy || !hasRoomForVirtualCopy)
            .help(
                "Create an independent library copy with its own edits and history. A virtual copy stores its own full copy of the original, so the original's size is added to the library for each copy."
            )
        }
    }
}
