import SwiftUI

/// Everything the editor offers for masks, arranged for the room it has.
struct MaskEditorControls: View {
    enum Layout: Equatable {
        /// Mask and part rows over the dial, under a stacked photo.
        case stacked
        /// The full list over the dial, in a short side column.
        case column
        /// The full list over every value, in the side panel, which scrolls.
        case panel
    }

    let viewModel: AppViewModel
    let state: MaskEditorState
    var layout = Layout.stacked

    private var interaction: MaskInteractionState { viewModel.maskInteractionState }

    var body: some View {
        content
            .onAppear { viewModel.restoreMaskSelection() }
            .onChange(of: viewModel.document.localAdjustments) { _, _ in
                viewModel.restoreMaskSelection()
            }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.sourceImage == nil {
            ContentUnavailableView(
                "No photo", systemImage: "photo", description: Text("Open a photo to edit masks."))
        } else {
            switch layout {
            case .stacked: stacked
            case .column:
                ScrollView { side }
                    .scrollBounceBehavior(.basedOnSize)
            case .panel: side
            }
        }
    }

    private var stacked: some View {
        VStack(spacing: 0) {
            MaskStrip(viewModel: viewModel, state: state)
            if let layer = state.selectedLayer(in: viewModel) {
                MaskPartStrip(viewModel: viewModel, state: state, layer: layer)
            }
            ScrollView {
                VStack(spacing: 6) {
                    status
                    detail
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private var side: some View {
        if case .options(let target, _) = state.presentation {
            MaskOptionsView(
                viewModel: viewModel, state: state, target: target, actionColumns: 3)
        } else {
            VStack(spacing: 6) {
                HStack {
                    Text("Masks")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    MaskOverlayToggle(viewModel: viewModel)
                    MaskAddMenu(viewModel: viewModel) {
                        Image(systemName: "plus")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                status
                MaskList(viewModel: viewModel, state: state)
                Divider()
                if let layer = state.selectedLayer(in: viewModel) {
                    Text(sideTitle(layer))
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                detail
            }
        }
    }

    private func sideTitle(_ layer: LocalAdjustmentLayer) -> String {
        guard let part = state.focusedPart(in: viewModel) else { return layer.name }
        let name = part.component.displayName
        return part.index == 0 ? name : "\(name), \(part.component.mode.pastWord)"
    }

    /// Creation, analysis, empty and failure messages, above whatever is being edited.
    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            MaskStatusSection(viewModel: viewModel)
        }
        .padding(.horizontal, layout == .stacked ? 14 : 0)
    }

    @ViewBuilder
    private var detail: some View {
        if viewModel.visibleMaskLayers.isEmpty {
            MaskCreationChooser(viewModel: viewModel)
                .padding(.horizontal, layout == .stacked ? 14 : 0)
        } else if state.isShaping(in: viewModel) {
            shaping
                .padding(.horizontal, layout == .stacked ? 14 : 0)
        } else if let id = interaction.selectedLayerID {
            MaskAdjustmentPanel(
                viewModel: viewModel, state: state, maskID: id, showsValueList: layout == .panel)
        }
    }

    private var shaping: some View {
        VStack(alignment: .leading, spacing: 10) {
            let part = state.focusedPart(in: viewModel)
            if let part, part.index > 0 {
                MaskCombineControl(
                    viewModel: viewModel, partID: part.component.id, maskID: part.layer.id,
                    mode: part.component.mode)
            }
            MaskCanvasToolSection(viewModel: viewModel)
            if let part {
                MaskPartShapeControls(
                    viewModel: viewModel, layerID: part.layer.id, component: part.component)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension MaskCombineMode {
    fileprivate var pastWord: String {
        switch self {
        case .replace, .add: "added"
        case .subtract: "subtracted"
        case .intersect: "intersected"
        }
    }
}
