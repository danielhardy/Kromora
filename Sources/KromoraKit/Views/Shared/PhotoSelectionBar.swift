import SwiftUI

/// What can be done to several selected photos at once, and when.
struct PhotoSelectionActions: Equatable {
    enum Action: CaseIterable {
        case pick, reject, clearFlag, rate, export
        case copyEdits, pasteEdits, virtualCopy, copyImages, share, delete
    }

    /// Enablement shared with the hold menu.
    var menu: LibraryContextMenuState
    /// Selected photos, whether or not their rows are loaded.
    var count: Int
    /// A selected photo with a loaded row, which Copy Edits and Virtual Copy read from.
    var hasSource: Bool

    func isEnabled(_ action: Action) -> Bool {
        guard count > 0 else { return false }
        return switch action {
        case .pick, .reject: menu.isEnabled(.setFlag(.pick))
        case .clearFlag: menu.isEnabled(.setFlag(.none))
        case .rate: menu.isEnabled(.setRating(0))
        case .export: menu.isEnabled(.export)
        case .copyEdits: hasSource && menu.isEnabled(.copyEditSettings)
        case .pasteEdits: menu.isEnabled(.pasteEditSettings)
        // One copy at a time: a virtual copy stores another original.
        case .virtualCopy: count == 1 && hasSource && menu.isEnabled(.createVirtualCopy)
        case .copyImages: menu.isEnabled(.copyImage)
        case .share: menu.isEnabled(.share)
        case .delete: menu.isEnabled(.deleteFromLibrary)
        }
    }

    static func title(for count: Int) -> String {
        switch count {
        case 0: "Select Photos"
        case 1: "1 Selected"
        default: "\(count) Selected"
        }
    }
}

/// The bar of actions on the selected photos: Pick, Reject, Rate, Export and the rest.
struct PhotoSelectionBar: View {
    let viewModel: AppViewModel
    let onExport: () -> Void
    /// The height of each control; touch hosts keep at least 44.
    var controlHeight: Double = 52

    var body: some View {
        let selection = viewModel.collection.selection
        let ids = viewModel.collection.selectedAssetIDs
        let loaded = Set(viewModel.collection.items.map(\.id))
        let source =
            selection.activeID.flatMap { selection.selectedIDs.contains($0) ? $0 : nil }
            .flatMap { loaded.contains($0) ? $0 : nil }
            ?? ids.first { loaded.contains($0) }
        let actions = actions(ids: ids, source: source)

        HStack(spacing: 0) {
            button("Pick", symbol: "flag", enabled: actions.isEnabled(.pick)) {
                viewModel.setFocusedFlag(.pick)
            }
            button("Reject", symbol: "xmark", enabled: actions.isEnabled(.reject)) {
                viewModel.setFocusedFlag(.reject)
            }
            Menu {
                ForEach(1...5, id: \.self) { stars in
                    Button(stars == 1 ? "1 Star" : "\(stars) Stars") {
                        viewModel.setFocusedRating(stars)
                    }
                }
                Button("Clear Rating") { viewModel.setFocusedRating(0) }
            } label: {
                label("Rate", symbol: "star")
            }
            .tint(.primary)
            .disabled(!actions.isEnabled(.rate))
            // A tinted menu does not dim its label by itself.
            .opacity(actions.isEnabled(.rate) ? 1 : 0.35)
            .accessibilityIdentifier("library-selection-rate")
            button(
                "Export", symbol: "square.and.arrow.up", enabled: actions.isEnabled(.export),
                action: onExport
            )
            .accessibilityLabel("Export Selection")
            .accessibilityIdentifier("mobile-batch-export")
            moreMenu(actions: actions, source: source)
        }
        .padding(.horizontal, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func actions(ids: [PhotoAssetID], source: PhotoAssetID?) -> PhotoSelectionActions {
        guard let id = source ?? ids.first else {
            let target = LibraryContextTarget(
                contextID: PhotoAssetID(rawValue: ""), replacesSelection: false, selectionCount: 0)
            return PhotoSelectionActions(
                menu: LibraryContextMenuState(target: target), count: 0, hasSource: false)
        }
        return PhotoSelectionActions(
            menu: viewModel.libraryContextMenuState(for: id), count: ids.count,
            hasSource: source != nil)
    }

    private func moreMenu(actions: PhotoSelectionActions, source: PhotoAssetID?) -> some View {
        Menu {
            Button("Clear Flag", systemImage: "flag.slash") { viewModel.setFocusedFlag(.none) }
                .disabled(!actions.isEnabled(.clearFlag))
            Section {
                Button("Copy Edits…", systemImage: "doc.on.doc") {
                    guard let source else { return }
                    viewModel.performLibraryContextAction(.copyEditSettings, on: source)
                }
                .disabled(!actions.isEnabled(.copyEdits))
                Button("Paste Edit Settings", systemImage: "doc.on.clipboard") {
                    viewModel.pasteEdits()
                }
                .disabled(!actions.isEnabled(.pasteEdits))
                Button(
                    LibraryContextMenuState.virtualCopyTitle, systemImage: "plus.square.on.square"
                ) {
                    guard let source else { return }
                    viewModel.performLibraryContextAction(.createVirtualCopy, on: source)
                }
                .disabled(!actions.isEnabled(.virtualCopy))
            }
            Section {
                Button("Copy Images", systemImage: "photo.on.rectangle") {
                    viewModel.exportWorkflow.copySelectedImages()
                }
                .disabled(!actions.isEnabled(.copyImages))
                Button("Share…", systemImage: "square.and.arrow.up.on.square") {
                    viewModel.exportWorkflow.shareSelectedPhotos()
                }
                .disabled(!actions.isEnabled(.share))
            }
            Section {
                Button("Delete from Library…", systemImage: "trash", role: .destructive) {
                    viewModel.requestDeleteSelectedLibraryItems()
                }
                .disabled(!actions.isEnabled(.delete))
            }
        } label: {
            label("More", symbol: "ellipsis")
        }
        .tint(.primary)
        .accessibilityIdentifier("library-selection-more")
    }

    private func button(
        _ title: String, symbol: String, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { label(title, symbol: symbol) }
            .buttonStyle(.plain)
            .disabled(!enabled)
    }

    private func label(_ title: String, symbol: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.body)
            Text(title)
                .font(.caption)
                .lineLimit(1)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: 76, minHeight: controlHeight)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}
