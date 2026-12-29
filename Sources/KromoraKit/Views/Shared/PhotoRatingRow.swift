import SwiftUI

/// The row under a library preview: the photo's name, its stars and flags where there is room,
/// and Info, the full grid and Edit.
struct PhotoRatingRow: View {
    let name: String
    let rating: Int
    let flag: PhotoFlag
    let showsRatingControls: Bool
    let onRating: (Int) -> Void
    let onFlag: (PhotoFlag) -> Void
    let onInfo: () -> Void
    let onShowGrid: () -> Void
    let onEdit: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if showsRatingControls {
                // One line where it fits; the stars take their own line in a narrow column.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        title
                        Spacer(minLength: 8)
                        ratingControls
                        Spacer(minLength: 8)
                        buttons
                    }
                    VStack(spacing: 4) {
                        HStack(spacing: 8) {
                            title
                            Spacer(minLength: 8)
                            buttons
                        }
                        ratingControls
                    }
                }
            } else if dynamicTypeSize.isAccessibilitySize {
                // Large text gives the name its own line rather than squeezing it to a letter.
                VStack(alignment: .leading, spacing: 4) {
                    title
                    buttons.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 8)
                    buttons
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var title: some View {
        Text(name)
            .font(.title3.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityIdentifier("library-preview-name")
    }

    private var ratingControls: some View {
        HStack(spacing: 0) {
            ForEach(1...5, id: \.self) { stars in
                iconButton(
                    "\(stars) stars", symbol: stars <= rating ? "star.fill" : "star",
                    isOn: stars <= rating
                ) {
                    onRating(stars)
                }
                .accessibilityValue(stars == rating ? "Selected" : "Not selected")
            }
            Divider().frame(height: 24).padding(.horizontal, 6)
            iconButton("Pick", symbol: flag == .pick ? "flag.fill" : "flag", isOn: flag == .pick) {
                onFlag(flag == .pick ? .none : .pick)
            }
            .accessibilityValue(flag == .pick ? "On" : "Off")
            iconButton("Reject", symbol: "xmark", isOn: flag == .reject) {
                onFlag(flag == .reject ? .none : .reject)
            }
            .accessibilityValue(flag == .reject ? "On" : "Off")
        }
        .fixedSize()
    }

    private func iconButton(
        _ label: String, symbol: String, isOn: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(isOn ? KromoraTheme.primaryAccent : .secondary)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("library-preview-\(label.lowercased())")
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            circleButton("Photo information", symbol: "info.circle", action: onInfo)
            circleButton("Show Full Grid", symbol: "square.grid.2x2", action: onShowGrid)
            Button(action: onEdit) {
                Text("Edit")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color(white: 0.08))
                    .padding(.horizontal, 22)
                    .frame(minHeight: 44)
                    .background(KromoraTheme.primaryAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit Photo")
        }
        .fixedSize()
    }

    private func circleButton(
        _ label: String, symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 44, height: 44)
                .background(.quaternary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
