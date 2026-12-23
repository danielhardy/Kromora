import Photos
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Confirms a Photos picker selection before import, tagging items already in the library. The
/// grid mirrors `RemovableMediaSelectorView`: tagged items start unselected, a count and a Hide
/// toggle summarize them, and a tagged item can still be chosen explicitly.
struct PhotosImportReviewView: View {
    @Bindable var review: PhotosImportReviewCoordinator

    private static let cellWidth: CGFloat = 128
    private let selectionModifiers: EventModifiers

    init(review: PhotosImportReviewCoordinator, selectionModifiers: EventModifiers = []) {
        self.review = review
        self.selectionModifiers = selectionModifiers
    }

    /// Mac reads the live modifier state at click time; touch platforms inject it.
    private var extendsRange: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.shift) || selectionModifiers.contains(.shift)
        #else
        selectionModifiers.contains(.shift)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Label("Import from Photos", systemImage: "photo.on.rectangle")
                    .font(.headline)
                Spacer()
                Text("\(review.selection.count) of \(review.items.count) selected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            Divider()
            toolbar
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: Self.cellWidth), spacing: 10)],
                    alignment: .leading, spacing: 10
                ) {
                    ForEach(review.visibleItems) { item in cell(for: item) }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { review.cancel() }
                    .neutralActionButton()
                    .keyboardShortcut(.cancelAction)
                Button("Import \(review.selection.count) Selected") { review.confirm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(review.selection.count == 0)
            }
            .padding(16)
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #else
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 420)
        #endif
        .tint(KromoraTheme.primaryAccent)
    }

    private var toolbar: some View {
        HStack {
            Button("Select All") { review.selectAll() }
                .neutralActionButton()
            Button("Select None") { review.selectNone() }
                .neutralActionButton()
            if !review.inLibrary.isEmpty {
                Text("\(review.inLibrary.count) of \(review.items.count) already in library")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Hide", isOn: $review.hidesInLibrary)
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #endif
                    .help("Hide photos that are already in the library")
                    .accessibilityLabel("Hide photos already in library")
            }
            if !review.uninspected.isEmpty {
                Label("\(review.uninspected.count) not checked", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("Too many originals to check at once. Photos already in the library or with a mismatched file type are not flagged for these items.")
            }
            if review.isChecking {
                ProgressView().controlSize(.small)
                Text("Checking library… \(review.checked)/\(review.items.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            #if os(macOS)
            Text("Shift-click to select a range.")
                .font(.caption)
                .foregroundStyle(.secondary)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func cell(for item: PhotosImportReviewCoordinator.Item) -> some View {
        let isSelected = review.selection.contains(id: item.id)
        let isInLibrary = review.inLibrary.contains(item.id)
        return Button {
            if extendsRange {
                review.selectRange(to: item)
            } else {
                review.toggle(item)
            }
        } label: {
            PhotosReviewThumbnail(localIdentifier: item.selection.localIdentifier)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isSelected ? KromoraTheme.primaryAccent : Color.black.opacity(0.35))
                        .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    if let reason = review.mismatched[item.id] {
                        Label("Not an original", systemImage: "exclamationmark.triangle")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .padding(6)
                            .help(reason)
                    } else if review.uninspected.contains(item.id) {
                        Label("Not checked", systemImage: "questionmark.circle")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .padding(6)
                            .help("Library membership and file type were not checked for this item.")
                    } else if isInLibrary {
                        Label("In library", systemImage: "checkmark.seal")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isSelected ? KromoraTheme.primaryAccent : Color.clear, lineWidth: 3)
                }
        }
        .buttonStyle(.plain)
        .help(item.name)
        .accessibilityLabel(item.name)
        .accessibilityValue(
            (isInLibrary ? "Already in library, " : "")
                + (review.uninspected.contains(item.id) ? "Not checked for duplicates, " : "")
                + (isSelected ? "Selected" : "Not selected")
        )
    }
}

private struct PhotosReviewThumbnail: View {
    let localIdentifier: String?
    @State private var model: PhotosThumbnailModel
    @State private var attempt = 0

    init(localIdentifier: String?) {
        self.localIdentifier = localIdentifier
        _model = State(initialValue: PhotosThumbnailModel(
            loader: PhotosThumbnailLoader(provider: PhotoKitThumbnailProvider())
        ))
    }

    var body: some View {
        Group {
            switch model.state {
            case .loaded(let image):
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            case .loading:
                placeholder { ProgressView().controlSize(.small) }
            case .failed(let failure):
                placeholder {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                .help(failure.helpText)
                .onTapGesture(count: 2) { retry() }
            }
        }
        .frame(width: 128, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(localIdentifier ?? "")#\(attempt)") {
            await model.load(localIdentifier)
        }
    }

    private func placeholder<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Rectangle().fill(Color.secondary.opacity(0.12)).overlay { content() }
    }

    private func retry() { attempt += 1 }
}
