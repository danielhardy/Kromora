import SwiftUI

/// The Library's quick filters, All, Picks and Rejected, floating over the grid, with room for
/// the host's Select button beside them.
struct LibraryFilterBar: View {
    /// `nil` where the flag filter is one the bar does not list, so nothing is highlighted.
    let selection: LibraryShellState.Collection?
    let onChoose: (LibraryShellState.Collection) -> Void
    /// Offers Select where the host has a selection mode to enter.
    var onSelectPhotos: (() -> Void)?
    /// The height of each control; touch hosts keep at least 44.
    var controlHeight: Double = 44

    static func title(for collection: LibraryShellState.Collection) -> String {
        collection == .allPhotos ? "All" : collection.title
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(LibraryShellState.Collection.allCases) { collection in
                    segment(collection)
                }
            }
            .padding(4)
            .background(.regularMaterial, in: Capsule())
            if let onSelectPhotos {
                Button(action: onSelectPhotos) {
                    Text("Select")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: controlHeight + 8)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select photos")
                .accessibilityHint("Show selection controls: tap photos to add or remove them")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func segment(_ collection: LibraryShellState.Collection) -> some View {
        let isCurrent = selection == collection
        return Button {
            onChoose(collection)
        } label: {
            Text(Self.title(for: collection))
                .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? Color(white: 0.08) : .primary)
                .lineLimit(1)
                // A sideways phone's grid column is narrow.
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minHeight: controlHeight)
                .background {
                    if isCurrent { Capsule().fill(.white.opacity(0.95)) }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("mobile-library-collection-\(collection.rawValue)")
    }
}
