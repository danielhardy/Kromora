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
    /// True where a finger and an Apple Pencil can both draw.
    var offersPencilOnly = false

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

    private var finding: MaskDiscoveryState.Request? {
        let request = viewModel.maskingWorkflow.discoveryState.request
        return request?.phase == .waiting ? request : nil
    }

    @ViewBuilder
    private var stacked: some View {
        if let finding {
            MaskFindingView(viewModel: viewModel, state: state, request: finding)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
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
    }

    @ViewBuilder
    private var side: some View {
        if case .options(let target, _) = state.presentation {
            MaskOptionsView(
                viewModel: viewModel, state: state, target: target, actionColumns: 3,
                showsPencilOnly: offersPencilOnly)
        } else if case .chooser(let target) = state.presentation {
            MaskChooser(viewModel: viewModel, state: state, target: target, columns: 3)
        } else {
            VStack(spacing: 6) {
                HStack {
                    Text("Masks")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    MaskOverlayToggle(viewModel: viewModel)
                    Button {
                        state.showChooser(.newMask)
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add Mask")
                }
                if let finding {
                    MaskFindingView(viewModel: viewModel, state: state, request: finding)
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

    /// Gradient prompts, and why an analysis, a mask or the preview has nothing to show.
    private var status: some View {
        MaskStatusMessages(viewModel: viewModel, state: state)
            .padding(.horizontal, layout == .stacked ? 14 : 0)
    }

    @ViewBuilder
    private var detail: some View {
        if viewModel.visibleMaskLayers.isEmpty {
            // With no masks yet, the choice of mask is the next step.
            if finding == nil {
                MaskChooser(
                    viewModel: viewModel, state: state, target: .newMask,
                    columns: layout == .stacked ? 5 : 3, showsHeader: false
                )
                .padding(.horizontal, layout == .stacked ? 14 : 0)
            }
        } else if state.isShaping(in: viewModel) {
            MaskPartControls(
                viewModel: viewModel, state: state, showsValueList: layout == .panel,
                offersPencilOnly: offersPencilOnly)
        } else if let id = interaction.selectedLayerID {
            MaskAdjustmentPanel(
                viewModel: viewModel, state: state, maskID: id, showsValueList: layout == .panel)
        }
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
