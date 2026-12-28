import SwiftUI

/// What a mask or one of its parts offers beyond its values.
@MainActor
struct MaskOptions {
    let target: MaskTarget
    let title: String
    let name: String
    let isOn: Bool
    let isInverted: Bool
    let isSolo: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let canDuplicate: Bool
    /// A brush part has nothing to reset to short of erasing it, which is Delete.
    let showsReset: Bool
    /// How the part combines with those above it. The first part and masks have no choice.
    let combineMode: MaskCombineMode?
    let isBrushPart: Bool

    /// `nil` once the mask or part is gone.
    init?(_ target: MaskTarget, in model: AppViewModel) {
        let state = model.maskInteractionState
        let layers = model.visibleMaskLayers
        guard let maskIndex = layers.firstIndex(where: { $0.id == target.maskID }) else {
            return nil
        }
        let layer = layers[maskIndex]
        let isTransient = !model.document.localAdjustments.contains { $0.id == layer.id }
        self.target = target
        switch target {
        case .mask:
            title = "Mask"
            name = layer.name
            isOn = layer.isEnabled
            isInverted = layer.isInverted
            isSolo = state.soloLayerID == layer.id && state.soloComponentID == nil
            canMoveUp = !isTransient && maskIndex > 0
            canMoveDown = !isTransient && maskIndex < layers.count - 1
            canDuplicate = !isTransient
            showsReset = true
            combineMode = nil
            isBrushPart = false
        case .part(let id, _):
            guard let index = layer.components.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            let component = layer.components[index]
            title = "Part"
            name = component.displayName
            isOn = component.isEnabled
            isInverted = component.isInverted
            isSolo = state.soloComponentID == id
            canMoveUp = index > 0
            canMoveDown = index < layer.components.count - 1
            canDuplicate = false
            showsReset = component.source.brushDefinition == nil
            isBrushPart = component.source.brushDefinition != nil
            combineMode = index == 0 ? nil : component.mode
        }
    }

    func rename(_ newName: String, in model: AppViewModel) {
        guard newName != name else { return }
        switch target {
        case .mask(let id): model.renameMask(id, name: newName)
        case .part(let id, let maskID): model.renameMaskComponent(id, in: maskID, name: newName)
        }
    }

    func setOn(_ isOn: Bool, in model: AppViewModel) {
        guard isOn != self.isOn else { return }
        switch target {
        case .mask(let id): model.updateMask(id) { $0.isEnabled = isOn }
        case .part(let id, let maskID):
            model.updateMaskComponent(id, in: maskID) { $0.isEnabled = isOn }
        }
    }

    func setInverted(_ isInverted: Bool, in model: AppViewModel) {
        guard isInverted != self.isInverted else { return }
        switch target {
        case .mask(let id): model.updateMask(id) { $0.isInverted = isInverted }
        case .part(let id, let maskID):
            model.updateMaskComponent(id, in: maskID) { $0.isInverted = isInverted }
        }
    }

    func toggleSolo(in model: AppViewModel) {
        switch target {
        case .mask(let id): model.maskInteractionState.toggleSolo(layerID: id)
        case .part(let id, let maskID):
            model.maskInteractionState.toggleSolo(componentID: id, layerID: maskID)
        }
    }

    func move(by offset: Int, in model: AppViewModel) {
        switch target {
        case .mask(let id): model.moveMask(id, by: offset)
        case .part(let id, let maskID): model.moveMaskComponent(id, in: maskID, by: offset)
        }
    }

    func reset(in model: AppViewModel) {
        switch target {
        case .mask(let id): model.resetMask(id)
        case .part(let id, let maskID): model.resetMaskComponent(id, in: maskID)
        }
    }

    func delete(in model: AppViewModel) {
        switch target {
        case .mask(let id):
            if model.document.localAdjustments.contains(where: { $0.id == id }) {
                model.deleteMask(id)
            } else {
                model.cancelMaskGesture()
            }
        case .part(let id, let maskID): model.deleteMaskComponent(id, from: maskID)
        }
    }
}

/// Add, Subtract or Intersect for a part after the first.
struct MaskCombineControl: View {
    let viewModel: AppViewModel
    let partID: UUID
    let maskID: UUID
    let mode: MaskCombineMode

    var body: some View {
        HStack(spacing: 2) {
            ForEach([MaskCombineMode.add, .subtract, .intersect], id: \.self) { choice in
                let isSelected = mode == choice
                Button {
                    viewModel.setMaskComponentMode(partID, in: maskID, mode: choice)
                } label: {
                    Image(systemName: choice == .intersect ? "circle.circle" : choice.symbolName)
                        .frame(width: 44, height: 40)
                        .foregroundStyle(isSelected ? Color.black.opacity(0.85) : .primary)
                        .background(
                            isSelected ? KromoraTheme.primaryAccent : .clear,
                            in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.summaryWord)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("mask-combine-\(choice.summaryWord.lowercased())")
            }
        }
        .padding(2)
        .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("How this part combines")
    }
}

/// The options of one mask or part: a sheet under a stacked photo, or in place of the panel.
struct MaskOptionsView: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let target: MaskTarget
    var actionColumns = 5
    /// Offered on a brush part where there is a touch screen that a Pencil also draws on.
    var showsPencilOnly = false

    var body: some View {
        if let options = MaskOptions(target, in: viewModel) {
            content(options)
                .id(target)
        }
    }

    private func content(_ options: MaskOptions) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text(options.title)
                    .font(.title3.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    state.closeOptions()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .background(.primary.opacity(0.09), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close options")
                .accessibilityIdentifier("mask-options-close")
            }
            MaskNameField(viewModel: viewModel, options: options)
            if let mode = options.combineMode, case .part(let id, let maskID) = target {
                MaskCombineControl(
                    viewModel: viewModel, partID: id, maskID: maskID, mode: mode)
            }
            toggle("On", isOn: options.isOn) { options.setOn($0, in: viewModel) }
            toggle("Invert", isOn: options.isInverted) { options.setInverted($0, in: viewModel) }
            toggle("Show only this in the overlay", isOn: options.isSolo) { _ in
                options.toggleSolo(in: viewModel)
            }
            if showsPencilOnly && options.isBrushPart {
                toggle(
                    "Draw with Apple Pencil only", isOn: viewModel.settings.pencilOnlyDrawing
                ) { viewModel.settings.pencilOnlyDrawing = $0 }
                .accessibilityHint("When enabled, fingers pan and zoom the photo")
            }
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: actionColumns),
                spacing: 6
            ) {
                action("Move Up", "arrow.up", isEnabled: options.canMoveUp) {
                    options.move(by: -1, in: viewModel)
                }
                action("Move Down", "arrow.down", isEnabled: options.canMoveDown) {
                    options.move(by: 1, in: viewModel)
                }
                if case .mask(let id) = target {
                    action("Duplicate", "square.on.square", isEnabled: options.canDuplicate) {
                        state.duplicate(id, in: viewModel)
                        state.closeOptions()
                    }
                }
                if options.showsReset {
                    action("Reset", "arrow.counterclockwise") { options.reset(in: viewModel) }
                }
                action("Delete", "trash") {
                    options.delete(in: viewModel)
                    state.closeOptions()
                }
            }
        }
    }

    private func toggle(
        _ title: String, isOn: Bool, set: @escaping @MainActor (Bool) -> Void
    ) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: set))
            .tint(KromoraTheme.primaryAccent)
            .frame(minHeight: 44)
    }

    private func action(
        _ title: String, _ symbol: String, isEnabled: Bool = true,
        perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(title)
    }
}

/// Renames on submit, or when the options close, so typing is one edit.
private struct MaskNameField: View {
    let viewModel: AppViewModel
    let options: MaskOptions
    @State private var text = ""
    @State private var assetID: PhotoAssetID?
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("Name")
                .foregroundStyle(.secondary)
            TextField("Name", text: $text)
                .focused($isFocused)
                .submitLabel(.done)
                .onSubmit(commit)
                .accessibilityIdentifier("mask-options-name")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .onAppear {
            text = options.name
            assetID = viewModel.activeAssetID
        }
        .onChange(of: options.name) { _, name in text = name }
        .onChange(of: isFocused) { _, focused in if !focused { commit() } }
        .onDisappear(perform: commit)
    }

    private func commit() {
        // Masks pasted between photos share identifiers.
        guard assetID == viewModel.activeAssetID else { return }
        options.rename(text, in: viewModel)
    }
}
