import SwiftUI

extension LocalAdjustmentLayer {
    var maskIconName: String { components.first?.source.iconName ?? "rectangle.dashed" }

    /// "Part Brush, Subtract, of Subject". The first part has nothing to combine with.
    func partAccessibilityLabel(at index: Int) -> String {
        let component = components[index]
        let combine = index == 0 ? "" : ", \(component.mode.summaryWord),"
        return "Part \(component.displayName)\(combine) of \(name)"
    }
}

extension MaskCombineMode {
    /// The mark that leads a part's name.
    var partSymbolName: String { self == .intersect ? "circle.circle" : symbolName }

    var refineTitle: String { self == .subtract ? "Subtract from mask" : "Add to mask" }
}

extension View {
    /// The VoiceOver stand-in for hovering a row, which shows that mask or part's coverage.
    func maskCoveragePreviewAction(_ target: MaskTarget, in model: AppViewModel) -> some View {
        let componentID: UUID? = if case .part(let id, _) = target { id } else { nil }
        return accessibilityAction(
            named: componentID == nil ? "Preview mask coverage" : "Preview part coverage"
        ) {
            model.maskInteractionState.toggleAccessibilityOverlayPreview(
                MaskOverlayPreviewTarget(layerID: target.maskID, componentID: componentID))
        }
    }
}

/// Shows or hides the coverage overlay. Presentation only.
struct MaskOverlayToggle: View {
    let viewModel: AppViewModel
    /// A pill with words over the photo, or an eye in the panel header.
    var showsTitle = false

    private var state: MaskInteractionState { viewModel.maskInteractionState }

    var body: some View {
        HStack(spacing: 8) {
            // Beside the button, so a re-resolve during a drag never moves the controls.
            if state.resolutionState == .loading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Analyzing selected mask")
            }
            Button {
                state.showOverlay.toggle()
            } label: {
                if showsTitle {
                    Text(state.showOverlay ? "Hide overlay" : "Show overlay")
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                        .contentShape(Capsule())
                } else {
                    Image(systemName: state.showOverlay ? "eye" : "eye.slash")
                        .foregroundStyle(
                            state.showOverlay ? KromoraTheme.primaryAccent : .secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show overlay")
            .accessibilityValue(state.showOverlay ? "On" : "Off")
            .accessibilityHint("Presentation only; does not change the saved mask or export")
        }
    }
}

/// Every mask, with the parts of the selected one, or of all that have several.
struct MaskList: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    /// The sheet lists all parts. The panel lists the selected mask's and counts the others'.
    var showsAllParts = false
    var fromSheet = false
    /// Called once a mask or part has been chosen, which closes the sheet.
    var didSelect: () -> Void = {}

    private var interaction: MaskInteractionState { viewModel.maskInteractionState }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(viewModel.visibleMaskLayers) { layer in
                let isSelected = interaction.selectedLayerID == layer.id
                maskRow(layer, isSelected: isSelected)
                if isSelected || (showsAllParts && layer.components.count > 1) {
                    ForEach(Array(layer.components.enumerated()), id: \.element.id) {
                        index, component in
                        partRow(layer, component: component, index: index)
                    }
                }
                if isSelected {
                    HStack(spacing: 18) {
                        refineButton(layer, mode: .add, title: "Add", symbol: "plus")
                        refineButton(layer, mode: .subtract, title: "Subtract", symbol: "minus")
                        Spacer()
                    }
                    .padding(.leading, 30)
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private func refineButton(
        _ layer: LocalAdjustmentLayer, mode: MaskCombineMode, title: String, symbol: String
    ) -> some View {
        Button {
            state.showChooser(.part(maskID: layer.id, mode: mode))
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline)
                .foregroundStyle(KromoraTheme.primaryAccent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.refineTitle)
    }

    private func maskRow(_ layer: LocalAdjustmentLayer, isSelected: Bool) -> some View {
        let isWholeMask = isSelected && state.focusedPart(in: viewModel) == nil
        return row(
            isHighlighted: isWholeMask, isEnabled: layer.isEnabled, name: layer.name,
            target: .mask(layer.id),
            select: {
                state.tapMask(layer.id, in: viewModel, fromList: fromSheet)
            },
            setEnabled: { enabled in viewModel.updateMask(layer.id) { $0.isEnabled = enabled } },
            accessibilityLabel: "Mask \(layer.name)", isSelected: isSelected
        ) {
            Image(systemName: layer.maskIconName)
                .frame(width: 20)
                .foregroundStyle(isSelected ? KromoraTheme.primaryAccent : .secondary)
            Text(layer.name)
                .font(.body.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
            if !showsAllParts, !isSelected, layer.components.count > 1 {
                Text("\(layer.components.count) parts")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func partRow(
        _ layer: LocalAdjustmentLayer, component: MaskComponent, index: Int
    ) -> some View {
        let isFocused = state.focusedPart(in: viewModel)?.component.id == component.id
        return row(
            isHighlighted: isFocused, isEnabled: component.isEnabled, name: component.displayName,
            target: .part(component.id, maskID: layer.id),
            select: {
                state.tapPart(component.id, maskID: layer.id, in: viewModel, fromList: fromSheet)
            },
            setEnabled: { enabled in
                viewModel.updateMaskComponent(component.id, in: layer.id) { $0.isEnabled = enabled }
            },
            accessibilityLabel: layer.partAccessibilityLabel(at: index), isSelected: isFocused
        ) {
            Group {
                if index == 0 {
                    Color.clear
                } else {
                    Image(systemName: component.mode.partSymbolName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(KromoraTheme.primaryAccent)
                }
            }
            .frame(width: 16, height: 16)
            .padding(.leading, 8)
            Image(systemName: component.source.iconName)
                .frame(width: 20)
                .foregroundStyle(.secondary)
            Text(component.displayName)
                .lineLimit(1)
        }
    }

    private func row<Content: View>(
        isHighlighted: Bool, isEnabled: Bool, name: String, target: MaskTarget,
        select: @escaping () -> Void, setEnabled: @escaping (Bool) -> Void,
        accessibilityLabel: String, isSelected: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 4) {
            Button {
                let opensOptions = isHighlighted
                select()
                if !opensOptions { didSelect() }
            } label: {
                HStack(spacing: 8) {
                    content()
                    Spacer(minLength: 4)
                    if MaskOptions(target, in: viewModel)?.isSolo == true {
                        Image(systemName: "circle.dashed.inset.filled")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Only this in the overlay")
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(isSelected ? "Selected" : "Not selected")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .maskCoveragePreviewAction(target, in: viewModel)
            Button {
                setEnabled(!isEnabled)
            } label: {
                Image(systemName: isEnabled ? "eye" : "eye.slash")
                    .foregroundStyle(isEnabled ? Color.secondary : KromoraTheme.primaryAccent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Enable \(name)")
            .accessibilityValue(isEnabled ? "On" : "Off")
            Button {
                state.showOptions(target, fromList: fromSheet)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actions for \(name)")
        }
        .frame(height: 44)
        .padding(.leading, 8)
        .opacity(isEnabled ? 1 : 0.6)
        .background(
            isHighlighted ? KromoraTheme.primaryAccent.opacity(0.2) : .clear,
            in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The stacked editor's mask row: all masks, one chip each, and Add Mask.
struct MaskStrip: View {
    let viewModel: AppViewModel
    let state: MaskEditorState

    var body: some View {
        let selectedID = viewModel.maskInteractionState.selectedLayerID
        let isShapingPart = state.focusedPart(in: viewModel) != nil
        HStack(spacing: 6) {
            Button {
                state.presentation = .list
            } label: {
                circle("square.3.layers.3d")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("All masks")
            .accessibilityIdentifier("mask-list-button")
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(viewModel.visibleMaskLayers) { layer in
                        let isSelected = selectedID == layer.id
                        MaskChip(
                            title: layer.name, systemImage: layer.maskIconName,
                            style: !isSelected ? .plain : isShapingPart ? .outlined : .filled,
                            isEnabled: layer.isEnabled, isRounded: true
                        ) {
                            state.tapMask(layer.id, in: viewModel)
                        }
                        .accessibilityLabel("Mask \(layer.name)")
                        .maskCoveragePreviewAction(.mask(layer.id), in: viewModel)
                        .accessibilityValue(isSelected ? "Selected" : "Not selected")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
            Button {
                state.showChooser(.newMask)
            } label: {
                circle("plus")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add Mask")
        }
        .frame(height: 50)
        .padding(.horizontal, 12)
    }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: 44, height: 44)
            .background(.primary.opacity(0.09), in: Circle())
            .contentShape(Circle())
    }
}

/// The stacked editor's part row: the selected mask's parts, then add and subtract.
struct MaskPartStrip: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let layer: LocalAdjustmentLayer

    var body: some View {
        let focusedID = state.focusedPart(in: viewModel)?.component.id
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(layer.components.enumerated()), id: \.element.id) {
                        index, component in
                        let isSelected = focusedID == component.id
                        MaskChip(
                            title: component.displayName,
                            systemImage: index == 0
                                ? component.source.iconName : component.mode.partSymbolName,
                            style: isSelected ? .filled : .bordered,
                            isEnabled: component.isEnabled
                        ) {
                            state.tapPart(component.id, maskID: layer.id, in: viewModel)
                        }
                        .accessibilityLabel(layer.partAccessibilityLabel(at: index))
                        .maskCoveragePreviewAction(
                            .part(component.id, maskID: layer.id), in: viewModel)
                        .accessibilityValue(isSelected ? "Selected" : "Not selected")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
            refine(.add, symbol: "plus")
            refine(.subtract, symbol: "minus")
        }
        .frame(height: 50)
        .padding(.horizontal, 12)
    }

    private func refine(_ mode: MaskCombineMode, symbol: String) -> some View {
        Button {
            state.showChooser(.part(maskID: layer.id, mode: mode))
        } label: {
            Image(systemName: symbol)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.refineTitle)
    }
}

private struct MaskChip: View {
    enum Style { case plain, bordered, outlined, filled }

    let title: String
    let systemImage: String
    let style: Style
    let isEnabled: Bool
    var isRounded = false
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isRounded ? 22 : 10)
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
                    .lineLimit(1)
                // Tapping the selected chip again opens its options.
                if style == .filled { Image(systemName: "ellipsis") }
            }
            .font(.subheadline.weight(style == .plain || style == .bordered ? .regular : .semibold))
            .foregroundStyle(style == .filled ? Color.black.opacity(0.85) : .primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(background, in: shape)
            .overlay {
                if style == .outlined {
                    shape.stroke(KromoraTheme.primaryAccent, lineWidth: 1)
                } else if style == .bordered {
                    shape.stroke(.secondary.opacity(0.4), lineWidth: 1)
                }
            }
            .opacity(isEnabled ? 1 : 0.55)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }

    private var background: Color {
        switch style {
        case .filled: KromoraTheme.primaryAccent
        case .plain, .outlined: .primary.opacity(0.09)
        case .bordered: .clear
        }
    }
}
