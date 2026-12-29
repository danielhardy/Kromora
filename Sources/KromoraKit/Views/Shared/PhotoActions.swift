import SwiftUI

/// One action on a photo, as a hold menu or a right-click menu offers it.
struct PhotoAction: Identifiable, Equatable {
    enum Kind: Hashable {
        /// A star from one to five. Choosing the photo's rating again clears it.
        case rating(Int)
        case flag(PhotoFlag)
        case info
        case edit
        case library(LibraryContextAction)
    }

    let kind: Kind
    let title: String
    let symbol: String
    var isEnabled = true
    var isDestructive = false

    var id: Kind { kind }

    /// The photo's actions in menu order: stars, then Pick, Reject, Info and Edit, then the rest.
    static func sections(
        flag: PhotoFlag, rating: Int, state: LibraryContextMenuState, includesExport: Bool
    ) -> [[PhotoAction]] {
        let count = state.target.selectionCount
        func library(
            _ action: LibraryContextAction, _ title: String, _ symbol: String,
            isDestructive: Bool = false
        ) -> PhotoAction {
            PhotoAction(
                kind: .library(action), title: title, symbol: symbol,
                isEnabled: state.isEnabled(action), isDestructive: isDestructive)
        }
        let stars = (1...5).map { stars in
            PhotoAction(
                kind: .rating(stars), title: stars == 1 ? "1 Star" : "\(stars) Stars",
                symbol: stars <= rating ? "star.fill" : "star")
        }
        let primary = [
            PhotoAction(
                kind: .flag(flag == .pick ? .none : .pick),
                title: flag == .pick ? "Remove Pick" : "Pick", symbol: "flag"),
            PhotoAction(
                kind: .flag(flag == .reject ? .none : .reject),
                title: flag == .reject ? "Remove Reject" : "Reject", symbol: "xmark"),
            PhotoAction(kind: .info, title: "Info", symbol: "info.circle"),
            PhotoAction(kind: .edit, title: "Edit", symbol: "pencil"),
        ]
        var sharing = [
            library(.share, "Share…", "square.and.arrow.up")
        ]
        if includesExport {
            sharing.insert(
                library(
                    .export, count > 1 ? "Export \(count) Photos…" : "Export…",
                    "square.and.arrow.down"), at: 0)
        }
        return [
            stars,
            primary,
            [
                library(
                    .copyImage, count > 1 ? "Copy \(count) Images" : "Copy Image",
                    "photo.on.rectangle"),
                library(.copyEditSettings, "Copy Edits…", "doc.on.doc"),
                library(
                    .pasteEditSettings,
                    count > 1 ? "Paste Edit Settings to \(count) Photos" : "Paste Edit Settings",
                    "doc.on.clipboard"),
            ],
            [
                library(
                    .createVirtualCopy, LibraryContextMenuState.virtualCopyTitle,
                    "plus.square.on.square")
            ],
            sharing,
            [
                library(
                    .deleteFromLibrary,
                    count > 1 ? "Delete \(count) Photos from Library…" : "Delete from Library…",
                    "trash", isDestructive: true)
            ],
        ]
    }
}

/// The menu contents for `PhotoAction.sections`. Place it inside a `Menu` or `contextMenu`.
struct PhotoActionMenu: View {
    let viewModel: AppViewModel
    let photoID: PhotoAssetID
    /// Exports the selection, with this photo in it. Export is offered only where it is set.
    var onExport: (() -> Void)?
    let onEdit: () -> Void
    let onInfo: () -> Void

    var body: some View {
        let item = viewModel.collection.items.first { $0.id == photoID }
        let sections = PhotoAction.sections(
            flag: item?.asset.flag ?? .none, rating: item?.asset.rating ?? 0,
            state: viewModel.libraryContextMenuState(for: photoID),
            includesExport: onExport != nil)
        // A palette keeps the five stars on one row.
        ControlGroup {
            ForEach(sections[0]) { button($0) }
        }
        .controlGroupStyle(.palette)
        // A palette otherwise stays open after a choice.
        .menuActionDismissBehavior(.enabled)
        ForEach(Array(sections.dropFirst().enumerated()), id: \.offset) { _, section in
            Section {
                ForEach(section) { button($0) }
            }
        }
    }

    private func button(_ action: PhotoAction) -> some View {
        Button(role: action.isDestructive ? .destructive : nil) {
            run(action.kind)
        } label: {
            Label(action.title, systemImage: action.symbol)
        }
        .disabled(!action.isEnabled)
    }

    private func run(_ kind: PhotoAction.Kind) {
        switch kind {
        case .rating(let stars):
            viewModel.toggleLibraryRating(stars, on: photoID)
        case .flag(let flag):
            viewModel.performLibraryContextAction(.setFlag(flag), on: photoID)
        case .info:
            onInfo()
        case .edit:
            onEdit()
        case .library(.export):
            viewModel.retargetLibrarySelection(toContext: photoID)
            onExport?()
        case .library(let action):
            viewModel.performLibraryContextAction(action, on: photoID)
        }
    }
}
