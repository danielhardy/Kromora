#if os(iOS)
    import SwiftUI

    /// Every mask and part, or one's options, over a stacked editor. A side panel shows the same in
    /// place, so this only presents while `isShown`.
    struct MobileMaskSheet: ViewModifier {
        let viewModel: AppViewModel
        let state: MaskEditorState
        let isShown: Bool

        func body(content: Content) -> some View {
            content.sheet(
                isPresented: Binding(
                    get: { isShown && state.presentation != nil },
                    // Rotating into a side panel dismisses the sheet without closing it.
                    set: { if !$0 && isShown { state.presentation = nil } })
            ) {
                sheetContent
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }

        @ViewBuilder
        private var sheetContent: some View {
            switch state.presentation {
            case .options(let target, _):
                ScrollView {
                    MaskOptionsView(
                        viewModel: viewModel, state: state, target: target, showsPencilOnly: true
                    )
                    .padding(16)
                }
            case .chooser(let target):
                ScrollView {
                    MaskChooser(viewModel: viewModel, state: state, target: target)
                        .padding(16)
                }
            case .list:
                list
            case nil:
                EmptyView()
            }
        }

        private var list: some View {
            VStack(spacing: 10) {
                HStack {
                    Text("Masks")
                        .font(.title3.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        state.presentation = nil
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .background(.primary.opacity(0.09), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close masks")
                }
                ScrollView {
                    MaskList(
                        viewModel: viewModel, state: state, showsAllParts: true, fromSheet: true,
                        didSelect: { state.presentation = nil })
                }
                Button {
                    state.showChooser(.newMask)
                } label: {
                    Text("Add Mask")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(.primary.opacity(0.09), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            // Creating or shaping happens on the photo, which the sheet covers.
            .onChange(of: viewModel.visibleMaskLayers.flatMap(\.components).map(\.id).count) {
                previous, current in
                if current > previous { state.presentation = nil }
            }
            .onChange(of: viewModel.maskInteractionState.activeTool) { _, tool in
                if tool != .selection { state.presentation = nil }
            }
            .onChange(of: viewModel.maskingWorkflow.discoveryState.request != nil) { _, isFinding in
                if isFinding { state.presentation = nil }
            }
        }
    }
#endif
