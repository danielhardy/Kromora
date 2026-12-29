import SwiftUI

/// A photo in a library grid, shared by the Mac and touch grids.
struct LibraryGridCell: View {
    /// `captioned` is the Mac cell: rounded, with the name and badges underneath. `overlaid`
    /// is edge to edge, with the badges on the photo and nothing underneath.
    enum Style: Equatable {
        case captioned
        case overlaid
    }

    @Bindable var item: ImageCollection.Item
    let settings: KromoraSettings
    let isSelected: Bool
    let isActive: Bool
    let edge: Double
    var style = Style.captioned
    /// Set for photos that arrive during an import, whose pixels fade in over the loading cell.
    var fadesInThumbnail = false
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    /// The VoiceOver label for a touch cell: the photo's name plus the state the badges
    /// show visually, so rating and flag are spoken with the photo they belong to rather
    /// than as loose elements. Pure so the simulator tests can pin the wording.
    static func accessibilityLabel(
        displayName: String,
        rating: Int,
        flag: PhotoFlag,
        isSelected: Bool,
        isActive: Bool,
        isSelectionMode: Bool
    ) -> String {
        var parts = [displayName]
        if rating > 0 { parts.append("rated \(rating) of 5") }
        switch flag {
        case .pick: parts.append("picked")
        case .reject: parts.append("rejected")
        case .none: break
        }
        if isActive {
            parts.append("current photo")
        } else if isSelected {
            parts.append("selected")
        }
        if isSelectionMode {
            parts.append(isSelected ? "tap to deselect" : "tap to select")
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        switch style {
        case .captioned: captioned
        case .overlaid: overlaid
        }
    }

    private var captioned: some View {
        VStack(alignment: .leading, spacing: 6) {
            thumbnail
                .frame(width: CGFloat(edge), height: CGFloat(edge))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .opacity(item.asset.flag == .reject ? 0.35 : 1)
                .overlay(alignment: .topLeading) {
                    if item.asset.flag == .reject {
                        Label("Rejected", systemImage: "xmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(.red.opacity(0.9), in: Capsule())
                            .padding(7)
                    }
                }
                .overlay {
                    if isActive || isSelected {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(
                                isActive
                                    ? KromoraTheme.primaryAccent
                                    : KromoraTheme.primaryAccent.opacity(0.7),
                                lineWidth: isActive ? 3 : 2
                            )
                    }
                }

            HStack(spacing: 5) {
                if settings.showPhotoNames {
                    Text(item.displayName)
                        .font(.caption)
                        .foregroundStyle(isActive ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(item.displayName)
                }
                Spacer(minLength: 0)
                stateBadges
            }
        }
        .contentShape(Rectangle())
    }

    private var overlaid: some View {
        thumbnail
            .frame(width: CGFloat(edge), height: CGFloat(edge))
            .clipped()
            .opacity(item.asset.flag == .reject ? 0.35 : 1)
            .overlay(alignment: .bottomLeading) {
                if item.asset.rating > 0 {
                    Label("\(item.asset.rating)", systemImage: "star.fill")
                        .labelStyle(CompactBadgeLabelStyle())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .modifier(PhotoBadgeBackground())
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.asset.flag != .none {
                    Image(systemName: item.asset.flag == .pick ? "flag" : "xmark")
                        .padding(5)
                        .modifier(PhotoBadgeBackground())
                        .padding(5)
                }
            }
            .overlay {
                if isActive || isSelected {
                    Rectangle().strokeBorder(
                        KromoraTheme.primaryAccent, lineWidth: isActive ? 3 : 2)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSelected && !isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.white, KromoraTheme.primaryAccent)
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
    }

    private var thumbnail: some View {
        thumbnailContent
            .animation(
                fadesInThumbnail && !accessibilityReduceMotion ? .easeIn(duration: 0.3) : nil,
                value: item.thumbnail != nil)
    }

    @ViewBuilder
    private var thumbnailContent: some View {
        if let thumbnail = item.thumbnail {
            Image(decorative: thumbnail, scale: 1)
                .resizable()
                // Cells are uniform squares like the filmstrip's: every raster fills and clips,
                // so the arrival of original or edited pixels never changes the layout.
                .aspectRatio(contentMode: .fill)
                .frame(width: CGFloat(edge), height: CGFloat(edge))
                .clipped()
                .transition(.opacity)
        } else if item.asset.thumbnailState == .failed {
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .overlay {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .overlay {
                    if item.asset.thumbnailState == .loading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
                }
        }
    }

    private var stateBadges: some View {
        HStack(spacing: 5) {
            if item.asset.rating > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill")
                    Text("\(item.asset.rating)")
                }
                .foregroundStyle(.yellow)
                .accessibilityLabel("Rating \(item.asset.rating) of 5")
            }
            switch item.asset.flag {
            case .pick:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .reject:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
            case .none:
                EmptyView()
            }
        }
        .font(.caption2.weight(.semibold))
        .frame(minWidth: 14)
    }
}

/// The loading cell for a photo that is still importing. It is not a photo: it takes no taps,
/// selection or menu, and VoiceOver names it as importing.
struct LibraryImportSkeletonCell: View {
    let name: String
    let edge: Double
    let style: LibraryGridCell.Style

    static func accessibilityLabel(name: String) -> String { "Importing \(name)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .overlay { ProgressView().controlSize(.small) }
                .frame(width: CGFloat(edge), height: CGFloat(edge))
                .clipShape(RoundedRectangle(cornerRadius: style == .captioned ? 6 : 0))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(name: name))
    }
}

private struct PhotoBadgeBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption2.weight(.semibold))
            .foregroundStyle(KromoraTheme.primaryAccent)
            .background(.black.opacity(0.7), in: Capsule())
    }
}

private struct CompactBadgeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}
