import SwiftUI

extension AdjustmentValue {
    /// The applied Look's strength, in percent. Disabled while there is no Look to scale.
    static func lookIntensity(in model: AppViewModel) -> Self {
        make(
            id: "look.intensity",
            title: model.selectedLook?.name
                ?? (model.isLookNoneSelected ? "Original" : "Look unavailable"),
            range: 0...100, neutral: 100, isEnabled: model.selectedLook != nil, in: model,
            binding: {
                Binding(
                    get: { model.lookIntensity * 100 },
                    set: { model.setLookIntensity($0 / 100) })
            },
            reset: {
                model.beginPreviewInteraction()
                model.setLookIntensity(1)
                model.endPreviewInteraction()
            },
            restore: { original, document in document.lut.intensity = original.lut.intensity }
        ).with(unit: "%")
    }

    func with(unit: String) -> Self {
        var copy = self
        copy.unit = unit
        return copy
    }
}

extension CubeLUT {
    /// Renders the photo as it is, for the "Original" tile. It is never applied to a document.
    static let originalPreview = CubeLUT(
        cube: (0..<8).map { index in
            SIMD3<Float>(Float(index & 1), Float((index >> 1) & 1), Float((index >> 2) & 1))
        },
        size: 2, name: "Original")
}

/// The Looks a picker offers after "Original": the starter Looks, so a new library shows them
/// without scrolling, then the person's own.
@MainActor
enum LookPickerContents {
    static func looks(in library: LUTLibrary) -> [CubeLUT] {
        library.starterLooks + library.myLooks
    }
}

/// The intensity dial over the Looks: a strip under a stacked photo, or a grid in a panel.
struct LookEditorControls: View {
    enum Layout: Equatable {
        case strip
        case grid(columns: Int)
    }

    let viewModel: AppViewModel
    var layout = Layout.strip
    var thumbnailSize = CGSize(width: 72, height: 64)
    /// Opens the full browser, which imports, saves, searches and organizes Looks.
    let showMore: () -> Void

    private var isStrip: Bool { layout == .strip }

    var body: some View {
        VStack(spacing: 8) {
            let intensity = AdjustmentValue.lookIntensity(in: viewModel)
            AdjustmentDial(control: intensity)
                .disabled(!intensity.isEnabled)
                .padding(.horizontal, isStrip ? 14 : 0)
            if !viewModel.isLookNoneSelected && viewModel.selectedLook == nil {
                Text(viewModel.autoLook.lutResolutionStatus ?? "This Look is still resolving.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, isStrip ? 14 : 0)
            }
            LookPicker(
                viewModel: viewModel, layout: layout, thumbnailSize: thumbnailSize,
                showMore: showMore)
        }
    }
}

private struct LookPicker: View {
    let viewModel: AppViewModel
    let layout: LookEditorControls.Layout
    let thumbnailSize: CGSize
    let showMore: () -> Void
    /// Room for one line of caption, which grows with the text.
    @ScaledMetric(relativeTo: .caption) private var captionHeight: CGFloat = 16

    private var looks: [CubeLUT] { LookPickerContents.looks(in: viewModel.library) }

    var body: some View {
        switch layout {
        case .strip:
            HStack(alignment: .top, spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 8) { tiles }
                            .padding(.horizontal, 10)
                    }
                    .scrollIndicators(.hidden)
                    .onAppear {
                        if let id = viewModel.selectedLookID { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                moreButton.padding(.trailing, 10)
            }
            .frame(height: thumbnailSize.height + captionHeight + 8)
        case .grid(let columns):
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), alignment: .top), count: columns),
                spacing: 12
            ) {
                tiles
                moreButton
            }
        }
    }

    @ViewBuilder
    private var tiles: some View {
        tile(
            look: .originalPreview, title: "Original", accessibilityLabel: "Original",
            isSelected: viewModel.isLookNoneSelected
        ) { viewModel.selectLook(nil) }
        .accessibilityIdentifier("look-tile-original")
        ForEach(looks) { look in
            tile(
                look: look, title: look.name,
                accessibilityLabel: "\(look.name), \(look.source.accessibilityDescription)",
                isSelected: viewModel.selectedLookID == look.lutID
            ) { viewModel.selectLook(id: look.lutID) }
            .contextMenu {
                if look.source != .bundled {
                    Button("Remove from My Looks", role: .destructive) {
                        viewModel.library.removeLookFromLibrary(look.lutID)
                    }
                }
            }
            .id(look.lutID)
        }
    }

    private func tile(
        look: CubeLUT, title: String, accessibilityLabel: String, isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                LookTileThumbnail(look: look, previewProvider: viewModel)
                    .frame(width: thumbnailSize.width, height: thumbnailSize.height)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(KromoraTheme.primaryAccent, lineWidth: 2)
                        }
                    }
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : .secondary)
                    .lineLimit(1)
                    .frame(width: thumbnailSize.width)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // One element: the thumbnail and caption must not repeat the name.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }

    private var moreButton: some View {
        Button(action: showMore) {
            VStack(spacing: 4) {
                Image(systemName: "ellipsis")
                    .frame(
                        width: layout == .strip ? 44 : thumbnailSize.width,
                        height: thumbnailSize.height)
                    .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                Text("More")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("More Looks")
        .accessibilityHint("Import, save, search and organize Looks")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, showMore)
        .accessibilityIdentifier("look-more")
    }
}

private struct LookTileThumbnail: View {
    let look: CubeLUT
    let previewProvider: any LookPreviewProviding
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.18)
            if let image {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFill()
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .task(id: "\(look.cacheFingerprint)-\(previewProvider.lookPreviewRevision)") {
            image = await previewProvider.lookPreview(for: look)
        }
    }
}
