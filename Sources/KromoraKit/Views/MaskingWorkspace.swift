import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// Persistent local-mask editor. The workspace is an inspector tab, so it stays beside the canvas
/// while the photographer changes masks, reopens saved recipes, or switches tools.
///
/// The panel reads top to bottom in task order: choose what a canvas drag does, choose (or add) a
/// mask, then shape it and set its adjustments. The overlay is a viewing aid: it is shown or
/// hidden from the header (or with O), and its color and style are preferences in Settings.
struct MaskingWorkspace: View {
    let viewModel: AppViewModel
    @Bindable private var maskingState: MaskInteractionState

    @State private var adjustmentsExpanded = true
    @State private var maskShapeExpanded = true

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        _maskingState = Bindable(wrappedValue: viewModel.maskInteractionState)
    }

    var body: some View {
        InspectorScrollingContent {
            VStack(alignment: .leading, spacing: InspectorStyle.contentSpacing) {
                header
                if viewModel.sourceImage == nil {
                    ContentUnavailableView(
                        "No photo", systemImage: "photo",
                        description: Text("Open a photo to edit masks."))
                } else {
                    toolPicker
                    creationPrompt
                    semanticAnalysisStatus
                    renderStatus
                    maskList
                    selectedInspector
                }
            }
            .padding(InspectorStyle.contentInset)
        }
        .onAppear { viewModel.restoreMaskSelection() }
        .onChange(of: viewModel.document.localAdjustments) { _, _ in
            viewModel.restoreMaskSelection()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Text("Masks")
                .font(InspectorStyle.panelTitle)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Toggle(isOn: $maskingState.showOverlay) {
                Image(systemName: maskingState.showOverlay ? "eye" : "eye.slash")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .help("Show or hide the mask overlay (O). Change its color in Settings.")
            .accessibilityLabel("Show overlay")
            .accessibilityValue(maskingState.showOverlay ? "On" : "Off")
            .accessibilityHint("Presentation only; does not change the saved mask or export")
            addMaskMenu
        }
    }

    private var addMaskMenu: some View {
        Menu {
            Section("Smart masks") {
                ForEach(availableSmartKinds, id: \.self) { kind in
                    Button {
                        create(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
            Section("Paint and gradients") {
                ForEach(availableCanvasKinds, id: \.self) { kind in
                    Button {
                        create(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
            Section("Range selectors") {
                ForEach(availableRangeKinds, id: \.self) { kind in
                    Button {
                        create(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .neutralMenu()
        .fixedSize()
        .accessibilityLabel("Add Mask")
        .help("Add Mask")
    }

    /// Smart masks are preflighted by the analysis provider before they enter the document; the
    /// paint and gradient kinds are created directly.
    private func create(_ kind: MaskCreationKind) {
        if kind.isSmart {
            viewModel.createSmartMask(kind)
        } else {
            viewModel.createMask(kind)
        }
    }

    private var availableSmartKinds: [MaskCreationKind] {
        MaskCreationKind.smartKinds
    }

    private var availableCanvasKinds: [MaskCreationKind] {
        MaskCreationKind.canvasKinds
    }

    private var availableRangeKinds: [MaskCreationKind] {
        MaskCreationKind.rangeKinds
    }

    private var availableAddKinds: [MaskCreationKind] {
        availableSmartKinds + availableCanvasKinds + availableRangeKinds
    }

    // MARK: Canvas tool

    /// Brush and gradient controls share the canvas overlay on every platform.
    static var availableTools: [MaskInteractionState.Tool] {
        MaskInteractionState.Tool.allCases
    }

    private var toolPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(
                "Canvas tool",
                selection: Binding(
                    get: { maskingState.activeTool },
                    set: { viewModel.setMaskTool($0) }
                )
            ) {
                ForEach(Self.availableTools, id: \.self) { tool in
                    Label(tool.title, systemImage: tool.iconName)
                        .labelStyle(.iconOnly)
                        .accessibilityLabel("Mask tool \(tool.title)")
                        .help(tool.helpText)
                        .tag(tool)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Canvas tool")
            .accessibilityValue(maskingState.activeTool.title)

            Text(toolGuidance)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if maskingState.activeTool == .brush || maskingState.activeTool == .erase {
                brushControls
                #if os(iOS)
                    Toggle(
                        "Draw with Apple Pencil only",
                        isOn: Binding(
                            get: { viewModel.settings.pencilOnlyDrawing },
                            set: { viewModel.settings.pencilOnlyDrawing = $0 }
                        )
                    )
                    .font(.caption)
                    .accessibilityHint("When enabled, fingers pan and zoom the photo")
                #endif
            }
        }
    }

    /// One sentence describing what a canvas drag will do right now, so the tool, the selected
    /// mask, and the result are never left for the photographer to infer.
    private var toolGuidance: String {
        let selected = maskingState.selectedLayerID.flatMap(inspectorLayer(id:))
        switch maskingState.activeTool {
        case .selection:
            return selected == nil
                ? "Add a mask, or pick a tool to paint or draw one on the photo."
                : "Pick a tool to paint or draw on the photo."
        case .brush:
            return selected.map { "Paint on the photo to add to \($0.name)." }
                ?? "Select a mask below, or add a Brush mask, to start painting."
        case .erase:
            return selected.map { "Paint on the photo to remove from \($0.name)." }
                ?? "Select a mask below to erase from it."
        case .linear:
            return selectedGradientKind == .linear
                ? "Drag the bars to move, resize, or rotate. Drag elsewhere to redraw."
                : "Drag across the photo to draw a new linear gradient mask."
        case .radial:
            return selectedGradientKind == .radial
                ? "Drag the handles to move, resize, or rotate. Drag elsewhere to redraw."
                : "Drag on the photo to draw a new radial gradient mask."
        }
    }

    @ViewBuilder
    private var semanticAnalysisStatus: some View {
        if let request = viewModel.maskingWorkflow.discoveryState.request,
            request.phase == .waiting
        {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Creating \(request.title) mask…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Cancel") { viewModel.cancelMaskAnalysis() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityLabel("Cancel mask analysis")
            }
            .padding(9)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Mask analysis in progress")
        }
    }

    private var selectedGradientKind: MaskInteractionState.Tool? {
        guard let id = maskingState.selectedLayerID, let layer = inspectorLayer(id: id),
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID)
        else { return nil }
        switch layer.components[index].source {
        case .linear: return .linear
        case .radial: return .radial
        case .brush, .semantic, .luminance, .color, .depth: return nil
        }
    }

    private var brushControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            brushSlider("Size", value: $maskingState.brushRadius, range: 0.001...0.5)
            brushSlider("Feather", value: $maskingState.brushFeather, range: 0...1)
            brushSlider("Flow", value: $maskingState.brushFlow, range: 0...1)
            brushSlider("Density", value: $maskingState.brushDensity, range: 0...1)
            #if os(macOS)
                Text("⌥-scroll or [ ] size · ⇧[ ] feather · Space pan")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            #endif
        }
        .padding(9)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Brush settings")
    }

    @ViewBuilder
    private var creationPrompt: some View {
        if maskingState.linearCreationPending {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.draw")
                    .foregroundStyle(KromoraTheme.primaryAccent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Create linear gradient")
                        .font(.caption.weight(.semibold))
                    Text(
                        "Drag from the zero-strength edge to the full-strength edge on the canvas."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Cancel") { viewModel.cancelMaskGesture() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityLabel("Cancel linear gradient creation")
            }
            .padding(9)
            .background(
                KromoraTheme.primaryAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8)
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Linear gradient creation pending")
            .accessibilityHint("Drag across the canvas to create the gradient, or cancel")
        }
    }

    @ViewBuilder
    private var renderStatus: some View {
        switch maskingState.resolutionState {
        case .empty:
            Label(
                maskingState.resolutionState.message ?? "Mask is empty",
                systemImage: "circle.dashed"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Selected mask is empty")
        case .idle, .loading, .ready, .unavailable, .failed:
            // Progress and analysis failures live in the status bar so the panel never reflows
            // under the pointer while a mask is being edited.
            EmptyView()
        }

        switch viewModel.previewState {
        case .failed:
            statusBanner(
                title: "Preview unavailable", message: viewModel.status.message,
                retryTitle: "Retry preview", retry: viewModel.retryPreview
            )
            .accessibilityHint("Retry without discarding the saved mask definition")
        default:
            EmptyView()
        }
    }

    private func statusBanner(
        title: String, message: String, retryTitle: String, retry: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.triangle")
                .font(.caption.weight(.semibold))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(retryTitle, action: retry)
                .buttonStyle(.borderless)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: Masks

    @ViewBuilder
    private var maskList: some View {
        let layers = visibleLayers
        VStack(alignment: .leading, spacing: 4) {
            Text("Masks")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            if layers.isEmpty {
                emptyMaskChooser
            } else {
                ForEach(Array(layers.enumerated()), id: \.element.id) {
                    index, layer in
                    MaskLayerRow(
                        viewModel: viewModel,
                        maskingState: maskingState,
                        layer: layer,
                        index: index,
                        total: layers.count,
                        isTransient: !viewModel.document.localAdjustments.contains(where: {
                            $0.id == layer.id
                        })
                    )
                    // A mask built from several parts lists them beneath it, so what the mask
                    // is made of — and what an erase stroke belongs to — is visible in place.
                    if layer.components.count > 1 {
                        ForEach(Array(layer.components.enumerated()), id: \.element.id) {
                            partIndex, component in
                            MaskPartRow(
                                viewModel: viewModel,
                                maskingState: maskingState,
                                layer: layer,
                                component: component,
                                index: partIndex
                            )
                        }
                    }
                }
            }
        }
    }

    /// With no masks yet, the choice of mask *is* the next step, so offer it directly rather than
    /// a generic create button that has to guess a kind.
    private var emptyMaskChooser: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose what to select. Each mask carries its own adjustments.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 116), spacing: 6)], alignment: .leading,
                spacing: 6
            ) {
                ForEach(availableAddKinds, id: \.self) { kind in
                    Button {
                        create(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // Choosing a kind is an ordinary action, not a selected state.
                    .neutralActionButton()
                    .accessibilityLabel("Add \(kind.title) mask")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var visibleLayers: [LocalAdjustmentLayer] {
        var layers = viewModel.document.localAdjustments
        if let draft = maskingState.draftLayer,
            !layers.contains(where: { $0.id == draft.id })
        {
            layers.append(draft)
        }
        return layers
    }

    // MARK: Selected mask

    @ViewBuilder
    private var selectedInspector: some View {
        if let id = maskingState.selectedLayerID,
            let layer = inspectorLayer(id: id)
        {
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text(layer.name)
                        .font(InspectorStyle.sectionTitle)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    ResetIconButton(
                        "Reset Mask",
                        accessibilityHint: "Restore this mask's saved controls to their defaults",
                        action: { viewModel.resetMask(id) }
                    )
                }

                InspectorDisclosure("Adjustments", isExpanded: $adjustmentsExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        maskSlider(
                            "Amount", value: layerBinding(id: id, keyPath: \.amount),
                            range: 0...1
                        )
                        .help("How strongly this mask's adjustments apply")
                        ForEach(LocalAdjustmentControl.inspectorGroups, id: \.title) { group in
                            Text(group.title)
                                .font(InspectorStyle.nestedSectionTitle)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(group.controls, id: \.self) { control in
                                localAdjustmentRow(control, layerID: id)
                            }
                        }
                    }
                    .padding(.top, 10)
                }

                InspectorDisclosure("Mask", isExpanded: $maskShapeExpanded) {
                    maskShapeSection(layer)
                        .padding(.top, 10)
                }
            }
        }
    }

    /// During a canvas gesture the draft is the source of truth for the visible controls. Reading
    /// only the committed document here made the inspector appear to lag until mouse-up.
    private func inspectorLayer(id: UUID) -> LocalAdjustmentLayer? {
        if let draft = maskingState.draftLayer, draft.id == id {
            return draft
        }
        return viewModel.document.localAdjustments.first(where: { $0.id == id })
    }

    /// Controls for the part the photographer is working on. A single-source mask shows its one
    /// source; a multi-part mask shows the part selected in the Masks list, where the parts, their
    /// combine modes, and their actions already live — so they are never listed twice.
    private func maskShapeSection(_ layer: LocalAdjustmentLayer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Invert mask", isOn: layerBinding(id: layer.id, keyPath: \.isInverted))
                .help("Apply the adjustments everywhere this mask does not select")

            if let index = selectedPartIndex(in: layer) {
                let component = layer.components[index]
                HStack(spacing: 6) {
                    Label(
                        partTitle(component, index: index), systemImage: component.source.iconName
                    )
                    .font(.caption.weight(.semibold))
                    Spacer()
                    if component.source.brushDefinition == nil {
                        ResetIconButton(
                            "Reset this shape",
                            accessibilityLabel: "Reset \(component.displayName) shape"
                        ) {
                            viewModel.resetMaskComponent(component.id, in: layer.id)
                        }
                    }
                }
                componentControls(component, layerID: layer.id)
            }

            HStack(spacing: 8) {
                refineMenu(layer, mode: .add)
                refineMenu(layer, mode: .subtract)
            }
        }
    }

    /// The part the canvas and inspector act on: the selected part when it belongs to this mask,
    /// otherwise the part a canvas gesture would target, otherwise the first.
    private func selectedPartIndex(in layer: LocalAdjustmentLayer) -> Int? {
        if let id = maskingState.selectedComponentID,
            let index = layer.components.firstIndex(where: { $0.id == id })
        {
            return index
        }
        return layer.targetComponentIndex(selected: nil) ?? (layer.components.isEmpty ? nil : 0)
    }

    private func partTitle(_ component: MaskComponent, index: Int) -> String {
        guard index > 0 else { return component.displayName }
        return "\(component.displayName) — \(component.mode.summaryWord)"
    }

    /// "Add" and "Subtract" are how photographers refine a selection: brush in more sky, take
    /// the trees back out. Intersect is available from a part's menu once the mask has parts.
    private func refineMenu(_ layer: LocalAdjustmentLayer, mode: MaskCombineMode) -> some View {
        Menu {
            Section("Paint and gradients") {
                ForEach(availableCanvasKinds, id: \.self) { kind in
                    refineButton(kind, layer: layer, mode: mode)
                }
            }
            Section("Range selectors") {
                ForEach(availableRangeKinds, id: \.self) { kind in
                    refineButton(kind, layer: layer, mode: mode)
                }
            }
            Section("Smart selections") {
                ForEach(availableSmartKinds, id: \.self) { kind in
                    refineButton(kind, layer: layer, mode: mode)
                }
            }
        } label: {
            Label(
                mode == .subtract ? "Subtract" : "Add",
                systemImage: mode == .subtract ? "minus.circle" : "plus.circle")
        }
        .neutralMenu()
        .fixedSize()
        .accessibilityLabel(mode == .subtract ? "Subtract from mask" : "Add to mask")
        .help(
            mode == .subtract
                ? "Remove an area from this mask" : "Add another area to this mask")
    }

    private func refineButton(
        _ kind: MaskCreationKind, layer: LocalAdjustmentLayer, mode: MaskCombineMode
    ) -> some View {
        Button {
            if kind == .brush {
                // Brushing is the common refinement: arm the tool and let the stroke create
                // the part, exactly as pressing B or E does.
                viewModel.selectMaskLayer(layer.id)
                viewModel.setMaskTool(mode == .subtract ? .erase : .brush)
            } else if kind.isSmart {
                viewModel.addSmartMaskComponent(to: layer.id, kind: kind, mode: mode)
            } else {
                viewModel.addMaskComponent(to: layer.id, kind: kind, mode: mode)
            }
        } label: {
            Label(kind.title, systemImage: kind.iconName)
        }
    }

    /// Controls for one part, in a photographer's terms: how soft its edge is and how strongly it
    /// selects. Geometry is edited on the photo; the canvas guides say how, so no instructions
    /// are repeated here. Inverting is done once, for the whole mask; a part's own invert lives
    /// in its menu and only surfaces here when it is on, so it can be turned back off.
    @ViewBuilder
    private func componentControls(_ component: MaskComponent, layerID: UUID) -> some View {
        if Self.allowsComponentControls(component) {
            if component.isInverted {
                Toggle(
                    "Invert this part",
                    isOn: componentBinding(component.id, layerID: layerID, keyPath: \.isInverted)
                )
            }
            switch component.source {
            case .semantic(let definition):
                maskSlider(
                    "Soften edges",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .semantic(let value) = source { return value.edgeFeather }
                            return definition.edgeFeather
                        },
                        set: { source, value in
                            if case .semantic(var current) = source {
                                current.edgeFeather = value
                                source = .semantic(current)
                            }
                        }), range: 0...1)
                maskSlider(
                    "Strength",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .semantic(let value) = source { return value.density }
                            return definition.density
                        },
                        set: { source, value in
                            if case .semantic(var current) = source {
                                current.density = value
                                source = .semantic(current)
                            }
                        }), range: 0...1)
            case .brush(let definition):
                if definition.strokes.isEmpty {
                    Text("Paint on the photo to add to this mask.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if maskingState.activeTool != .brush, maskingState.activeTool != .erase {
                    Button("Paint with Brush", systemImage: "paintbrush") {
                        viewModel.setMaskTool(.brush)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            case .linear(let definition):
                maskSlider(
                    "Angle",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .linear(let value) = source { return value.angleDegrees }
                            return definition.angleDegrees
                        },
                        set: { source, value in
                            if case .linear(var current) = source {
                                current.angleDegrees = value
                                source = .linear(current)
                            }
                        }), range: -180...180, neutral: 0, readout: .degrees)
                maskSlider(
                    "Feather",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .linear(let value) = source { return value.falloff }
                            return definition.falloff
                        },
                        set: { source, value in
                            if case .linear(var current) = source {
                                current.falloff = value
                                source = .linear(current)
                            }
                        }), range: 0...sqrt(2.0))
                maskSlider(
                    "Strength",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .linear(let value) = source { return value.density }
                            return definition.density
                        },
                        set: { source, value in
                            if case .linear(var current) = source {
                                current.density = value
                                source = .linear(current)
                            }
                        }), range: 0...1)
            case .radial(let definition):
                // Selecting outside the ellipse is what Invert does; the separate switch only
                // appears for a gradient already set that way, so it can be switched back.
                if !definition.isInside {
                    Toggle(
                        "Apply outside the shape",
                        isOn: Binding(
                            get: { !definition.isInside },
                            set: { outside in
                                viewModel.updateMaskComponent(component.id, in: layerID) {
                                    component in
                                    if case .radial(var current) = component.source {
                                        current.isInside = !outside
                                        component.source = .radial(current)
                                    }
                                }
                            })
                    )
                }
                maskSlider(
                    "Angle",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .radial(let value) = source {
                                return value.rotation * 180 / .pi
                            }
                            return definition.rotation * 180 / .pi
                        },
                        set: { source, value in
                            if case .radial(var current) = source {
                                current.rotation = value * .pi / 180
                                source = .radial(current)
                            }
                        }), range: -180...180, neutral: 0, readout: .degrees)
                maskSlider(
                    "Feather",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .radial(let value) = source { return value.feather }
                            return definition.feather
                        },
                        set: { source, value in
                            if case .radial(var current) = source {
                                current.feather = value
                                source = .radial(current)
                            }
                        }), range: 0...1)
                maskSlider(
                    "Strength",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: { source in
                            if case .radial(let value) = source { return value.density }
                            return definition.density
                        },
                        set: { source, value in
                            if case .radial(var current) = source {
                                current.density = value
                                source = .radial(current)
                            }
                        }), range: 0...1)
            case .luminance(let definition):
                LuminanceRangeHistogram(
                    data: viewModel.info.histogram,
                    lower: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .luminance(let value) = $0 { return value.lower }
                            return definition.lower
                        },
                        set: { source, number in
                            if case .luminance(var value) = source {
                                value.lower = min(number, value.upper)
                                source = .luminance(value)
                            }
                        }),
                    upper: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .luminance(let value) = $0 { return value.upper }
                            return definition.upper
                        },
                        set: { source, number in
                            if case .luminance(var value) = source {
                                value.upper = max(number, value.lower)
                                source = .luminance(value)
                            }
                        })
                )
                Text("Select tones in the source image.")
                    .font(.caption).foregroundStyle(.secondary)
                maskSlider(
                    "Shadows",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .luminance(let value) = $0 { return value.lower }
                            return definition.lower
                        },
                        set: { source, number in
                            if case .luminance(var value) = source {
                                value.lower = min(number, value.upper)
                                source = .luminance(value)
                            }
                        }), range: 0...1)
                maskSlider(
                    "Highlights",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .luminance(let value) = $0 { return value.upper }
                            return definition.upper
                        },
                        set: { source, number in
                            if case .luminance(var value) = source {
                                value.upper = max(number, value.lower)
                                source = .luminance(value)
                            }
                        }), range: 0...1)
                maskSlider(
                    "Smoothness",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .luminance(let value) = $0 { return value.smoothness }
                            return definition.smoothness
                        },
                        set: { source, number in
                            if case .luminance(var value) = source {
                                value.smoothness = number
                                source = .luminance(value)
                            }
                        }), range: 0...0.5)
            case .color(let definition):
                Text("Sample colors from the image, then refine the selection.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(definition.samples) { sample in
                    HStack {
                        ColorPicker(
                            "Sample",
                            selection: colorSampleBinding(
                                component.id, layerID: layerID, sampleID: sample.id
                            ), supportsOpacity: false)
                        if definition.samples.count > 1 {
                            Button("Remove", systemImage: "minus.circle") {
                                viewModel.updateMaskComponent(component.id, in: layerID) {
                                    component in
                                    guard case .color(var value) = component.source else { return }
                                    value.samples.removeAll { $0.id == sample.id }
                                    component.source = .color(value)
                                }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove color sample")
                        }
                    }
                }
                if definition.samples.count < 8 {
                    Button("Add color sample", systemImage: "plus.circle") {
                        viewModel.updateMaskComponent(component.id, in: layerID) { component in
                            guard case .color(var value) = component.source,
                                let sample = value.samples.last
                            else { return }
                            value.samples.append(
                                ColorRangeSample(
                                    red: sample.red, green: sample.green, blue: sample.blue
                                ))
                            component.source = .color(value)
                        }
                    }
                    .buttonStyle(.borderless)
                }
                maskSlider(
                    "Falloff",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .color(let value) = $0 { return value.falloff }
                            return definition.falloff
                        },
                        set: { source, number in
                            if case .color(var value) = source {
                                value.falloff = number
                                source = .color(value)
                            }
                        }), range: 0.01...1)
                maskSlider(
                    "Refine",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .color(let value) = $0 { return value.refinement }
                            return definition.refinement
                        },
                        set: { source, number in
                            if case .color(var value) = source {
                                value.refinement = number
                                source = .color(value)
                            }
                        }), range: 0...0.5)
            case .depth(let definition):
                Text(
                    "Depth range masks need embedded depth data. Without it, this mask cannot render."
                )
                .font(.caption).foregroundStyle(.secondary)
                maskSlider(
                    "Near",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .depth(let value) = $0 { return value.near }
                            return definition.near
                        },
                        set: { source, number in
                            if case .depth(var value) = source {
                                value.near = min(number, value.far)
                                source = .depth(value)
                            }
                        }), range: 0...1)
                maskSlider(
                    "Far",
                    value: componentValue(
                        component.id, layerID: layerID,
                        get: {
                            if case .depth(let value) = $0 { return value.far }
                            return definition.far
                        },
                        set: { source, number in
                            if case .depth(var value) = source {
                                value.far = max(number, value.near)
                                source = .depth(value)
                            }
                        }), range: 0...1)
            }
        } else {
            Text("This mask type is preserved. Its controls are available on Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func allowsComponentControls(_ component: MaskComponent) -> Bool {
        true
    }

    private func brushSlider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .frame(width: 92, alignment: .leading)
            // Brush size, feather, flow and density are amounts: nothing is applied at the
            // bottom of the track, so the left-origin fill is the honest one for all four.
            NeutralOriginSlider(
                value: value, in: range, neutral: range.lowerBound,
                accessibilityTitle: title,
                accessibilityReadout: "\(Int(value.wrappedValue * 100)) percent")
            SliderValueField(
                title: title,
                value: value,
                entry: SliderValueEntry(
                    range: range, displayScale: 100, unit: "%"
                ),
                readout: Int(value.wrappedValue * 100).description + "%",
                width: 42,
                font: .caption2.monospacedDigit()
            )
        }
    }

    private func localAdjustmentRow(
        _ control: LocalAdjustmentControl, layerID: UUID
    ) -> some View {
        return LocalAdjustmentValueRow(
            control: control,
            value: viewModel.localAdjustmentBinding(control, in: layerID),
            reset: { viewModel.resetMaskAdjustment(control, in: layerID) },
            beginInteraction: viewModel.beginPreviewInteraction,
            endInteraction: viewModel.endPreviewInteraction
        )
    }

    /// - Parameter neutral: Where the fill is anchored. `nil` means the bottom of the range,
    ///   which is right for every amount-shaped row here — a mask's Amount, a component's Density
    ///   or Feather. The signed rows (Angle, and every local adjustment) pass theirs.
    private func maskSlider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>,
        neutral: Double? = nil, trackStyle: SliderTrackStyle = .neutral,
        readout: MaskSliderReadout = .percent
    ) -> some View {
        let text = readout.text(value.wrappedValue, range: range)
        return HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .frame(width: 82, alignment: .leading)
            NeutralOriginSlider(
                value: value, in: range, neutral: neutral ?? range.lowerBound,
                trackStyle: trackStyle,
                accessibilityTitle: title,
                accessibilityReadout: text,
                onEditingChanged: { editing in
                    if editing {
                        viewModel.beginPreviewInteraction()
                    } else {
                        viewModel.endPreviewInteraction()
                    }
                })
            SliderValueField(
                title: title,
                value: value,
                entry: readout.entry(range: range),
                readout: text,
                width: 42,
                font: .caption.monospacedDigit(),
                onEditingChanged: { editing in
                    if editing {
                        viewModel.beginPreviewInteraction()
                    } else {
                        viewModel.endPreviewInteraction()
                    }
                }
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(text)
    }

    private func layerBinding<Value>(
        id: UUID, keyPath: WritableKeyPath<LocalAdjustmentLayer, Value>
    ) -> Binding<Value> {
        // SwiftUI can evaluate a binding captured by the inspector after its layer has been
        // deleted, but before the inspector subtree is removed. Keep a value snapshot for that
        // short transition instead of indexing into an array that may already be empty.
        let fallbackLayer =
            viewModel.document.localAdjustments.first(where: { $0.id == id })
            ?? LocalAdjustmentLayer()
        let fallbackValue = fallbackLayer[keyPath: keyPath]
        return Binding(
            get: {
                inspectorLayer(id: id)?[keyPath: keyPath] ?? fallbackValue
            },
            set: { value in viewModel.updateMask(id) { layer in layer[keyPath: keyPath] = value } }
        )
    }

    private func componentBinding(
        _ componentID: UUID, layerID: UUID, keyPath: WritableKeyPath<MaskComponent, Bool>
    ) -> Binding<Bool> {
        Binding(
            get: {
                inspectorLayer(id: layerID)?.components
                    .first(where: { $0.id == componentID })?[keyPath: keyPath] ?? false
            },
            set: { value in
                viewModel.updateMaskComponent(componentID, in: layerID) {
                    $0[keyPath: keyPath] = value
                }
            }
        )
    }

    private func componentValue(
        _ componentID: UUID, layerID: UUID, get: @escaping (MaskSource) -> Double,
        set: @escaping (inout MaskSource, Double) -> Void
    ) -> Binding<Double> {
        Binding(
            get: {
                guard
                    let component = inspectorLayer(id: layerID)?.components.first(where: {
                        $0.id == componentID
                    })
                else { return 0 }
                return get(component.source)
            },
            set: { value in
                viewModel.updateMaskComponent(componentID, in: layerID) { set(&$0.source, value) }
            }
        )
    }

    private func colorSampleBinding(
        _ componentID: UUID, layerID: UUID, sampleID: UUID
    ) -> Binding<Color> {
        Binding(
            get: {
                guard
                    let component = inspectorLayer(id: layerID)?.components.first(where: {
                        $0.id == componentID
                    }),
                    case .color(let value) = component.source,
                    let sample = value.samples.first(where: { $0.id == sampleID })
                else { return .white }
                return Color(
                    .sRGB, red: sample.red, green: sample.green, blue: sample.blue, opacity: 1)
            },
            set: { color in
                guard let rgb = MaskOverlayColor(color) else { return }
                viewModel.updateMaskComponent(componentID, in: layerID) { component in
                    guard case .color(var value) = component.source,
                        let index = value.samples.firstIndex(where: { $0.id == sampleID })
                    else { return }
                    value.samples[index].red = rgb.red
                    value.samples[index].green = rgb.green
                    value.samples[index].blue = rgb.blue
                    component.source = .color(value)
                }
            }
        )
    }

}

/// The current photo histogram is the range selector's backdrop; dragging either handle changes
/// the persisted source-space thresholds through the same bindings as numeric controls.
private struct LuminanceRangeHistogram: View {
    let data: HistogramData?
    @Binding var lower: Double
    @Binding var upper: Double
    @State private var draggedHandle: Handle?

    private enum Handle { case lower, upper }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geometry in
                Canvas { context, size in
                    guard let data, !data.luma.isEmpty else { return }
                    let bins = data.luma
                    let peak = max(1, bins.max() ?? 0)
                    let barWidth = size.width / CGFloat(bins.count)
                    for index in bins.indices {
                        let height = size.height * CGFloat(bins[index]) / CGFloat(peak)
                        let rect = CGRect(
                            x: CGFloat(index) * barWidth,
                            y: size.height - height,
                            width: max(1, barWidth), height: height)
                        context.fill(Path(rect), with: .color(.secondary.opacity(0.6)))
                    }
                    let selected = CGRect(
                        x: size.width * lower, y: 0,
                        width: size.width * max(0, upper - lower), height: size.height)
                    context.fill(Path(selected), with: .color(.orange.opacity(0.22)))
                    for value in [lower, upper] {
                        var line = Path()
                        line.move(to: CGPoint(x: size.width * value, y: 0))
                        line.addLine(to: CGPoint(x: size.width * value, y: size.height))
                        context.stroke(line, with: .color(.orange), lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = min(
                                1, max(0, value.location.x / max(1, geometry.size.width)))
                            if draggedHandle == nil {
                                draggedHandle =
                                    abs(fraction - lower) <= abs(fraction - upper) ? .lower : .upper
                            }
                            switch draggedHandle {
                            case .lower: lower = min(fraction, upper)
                            case .upper: upper = max(fraction, lower)
                            case nil: break
                            }
                        }
                        .onEnded { _ in draggedHandle = nil })
            }
            .frame(height: 58)
            Text(data == nil ? "Loading histogram" : "Drag handles to select tonal range")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityLabel("Luminance range histogram")
    }
}

/// How a mask slider reads out: amounts as a percentage of their range, angles in degrees.
private enum MaskSliderReadout {
    case percent
    case degrees

    /// Percent rows display position within the range (0–100), so they are typed that way and
    /// mapped back; degree rows display the stored value.
    func entry(range: ClosedRange<Double>) -> SliderValueEntry {
        switch self {
        case .degrees:
            return SliderValueEntry(range: range, unit: "°")
        case .percent:
            let span = range.upperBound - range.lowerBound
            return SliderValueEntry(
                range: range, displayScale: span > 0 ? 100 / span : 1,
                displayOrigin: range.lowerBound, unit: "%"
            )
        }
    }

    func text(_ value: Double, range: ClosedRange<Double>) -> String {
        switch self {
        case .degrees:
            return "\(Int(value.rounded()))°"
        case .percent:
            let span = range.upperBound - range.lowerBound
            let fraction = span > 0 ? (value - range.lowerBound) / span : 0
            return "\(Int((fraction * 100).rounded()))%"
        }
    }
}

/// The local-adjustment row mirrors the global value-entry contract while its binding remains
/// layer-scoped. Numeric entry and slider changes therefore share the exact persisted value, and
/// the reset action cannot accidentally clear a global stage.
private struct LocalAdjustmentValueRow: View {
    let control: LocalAdjustmentControl
    @Binding var value: Double
    let reset: () -> Void
    let beginInteraction: () -> Void
    let endInteraction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ResettableAdjustmentLabel(
                    title: control.title,
                    reset: reset
                )
                Spacer()
                SliderValueField(
                    title: control.title,
                    value: $value,
                    entry: SliderValueEntry(
                        range: control.range,
                        step: control.step,
                        fractionDigits: 2,
                        unit: control == .exposure ? "EV" : control == .temperature ? "K" : ""
                    ),
                    readout: control.readout(value),
                    width: 78,
                    onEditingChanged: { editing in
                        if editing { beginInteraction() } else { endInteraction() }
                    }
                )
                .accessibilitySortPriority(1)
            }

            Group {
                if control == .temperature {
                    TemperatureSlider(
                        value: $value,
                        in: control.range,
                        neutral: control.neutral,
                        trackStyle: control.trackStyle,
                        accessibilityTitle: control.title,
                        accessibilityReadout: control.readout(value),
                        onEditingChanged: { editing in
                            if editing { beginInteraction() } else { endInteraction() }
                        },
                        step: control.step,
                        onReset: reset
                    )
                } else {
                    NeutralOriginSlider(
                        value: $value,
                        in: control.range,
                        neutral: control.neutral,
                        step: control.step,
                        trackStyle: control.trackStyle,
                        accessibilityTitle: control.title,
                        accessibilityReadout: control.readout(value),
                        onEditingChanged: { editing in
                            if editing { beginInteraction() } else { endInteraction() }
                        },
                        onReset: reset
                    )
                }
            }
            .accessibilityLabel(control.title)
            .accessibilityValue(control.readout(value))
            .accessibilitySortPriority(0)
            .accessibilityAction(named: Text("Reset to neutral"), reset)
        }
    }
}

extension LocalAdjustmentControl {
    /// The same Light / Color / Effects grouping the global inspectors use, so a mask's controls
    /// are found where the photographer already expects them.
    static let inspectorGroups: [(title: String, controls: [LocalAdjustmentControl])] = [
        ("Light", [.exposure, .contrast, .highlights, .shadows, .whites, .blacks]),
        ("Color", [.temperature, .tint, .saturation, .vibrance]),
        ("Effects", [.texture, .clarity, .dehaze, .sharpness, .noiseReduction, .moireReduction]),
    ]
}

extension LocalAdjustmentControl {
    fileprivate var trackStyle: SliderTrackStyle {
        switch self {
        case .temperature: return .temperature
        case .tint: return .tint
        case .saturation: return .saturation
        case .vibrance: return .vibrance
        case .exposure, .contrast, .highlights, .shadows, .whites, .blacks, .texture, .clarity,
            .dehaze, .sharpness, .noiseReduction, .moireReduction:
            return .neutral
        }
    }
}

/// One mask in the list. The whole row selects the mask; the type icon, name, and summary say
/// what it selects, and the switch and menu hold the few per-mask actions.
private struct MaskLayerRow: View {
    let viewModel: AppViewModel
    let maskingState: MaskInteractionState
    let layer: LocalAdjustmentLayer
    let index: Int
    let total: Int
    let isTransient: Bool

    @State private var isHovered = false

    private var isSelected: Bool { maskingState.selectedLayerID == layer.id }

    private var previewTarget: MaskOverlayPreviewTarget {
        MaskOverlayPreviewTarget(layerID: layer.id, componentID: nil)
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: layer.components.first?.source.iconName ?? "rectangle.dashed")
                .frame(width: 16)
                .foregroundStyle(isSelected ? KromoraTheme.primaryAccent : Color.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                TextField(
                    "Mask name",
                    text: Binding(
                        get: { layer.name },
                        set: { viewModel.renameMask(layer.id, name: $0) }
                    )
                )
                .textFieldStyle(.plain)
                .font(.caption.weight(.medium))
                if layer.components.count <= 1, layer.maskingSummary != layer.name {
                    Text(layer.maskingSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if maskingState.soloLayerID == layer.id {
                Image(systemName: "eye.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Overlay shows only this mask")
                    .accessibilityLabel("Solo overlay on")
            }

            // Like a layer's eye: hides the mask's effect without deleting it. Always visible
            // while hidden, so an off mask never looks like an active one.
            Button {
                viewModel.updateMask(layer.id) { $0.isEnabled.toggle() }
            } label: {
                Image(systemName: layer.isEnabled ? "eye" : "eye.slash")
                    .foregroundStyle(layer.isEnabled ? .secondary : .tertiary)
            }
            .buttonStyle(.borderless)
            .opacity(isHovered || isSelected || !layer.isEnabled ? 1 : 0)
            .help(layer.isEnabled ? "Hide this mask's effect" : "Show this mask's effect")
            .accessibilityLabel("Enable \(layer.name)")
            .accessibilityValue(layer.isEnabled ? "On" : "Off")

            Menu {
                Button("Move up") { viewModel.moveMask(layer.id, by: -1) }
                    .disabled(isTransient || index == 0)
                Button("Move down") { viewModel.moveMask(layer.id, by: 1) }
                    .disabled(isTransient || index == total - 1)
                Divider()
                Button(
                    maskingState.soloLayerID == layer.id ? "Show All in Overlay" : "Solo in Overlay"
                ) {
                    maskingState.toggleSolo(layerID: layer.id)
                }
                .accessibilityLabel("Solo \(layer.name)")
                .accessibilityValue(maskingState.soloLayerID == layer.id ? "On" : "Off")
                Button("Duplicate") { viewModel.duplicateMask(layer.id) }
                    .disabled(isTransient)
                Button("Reset") { viewModel.resetMask(layer.id) }
                Button("Delete", role: .destructive) {
                    if isTransient {
                        viewModel.cancelMaskGesture()
                    } else {
                        viewModel.deleteMask(layer.id)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .neutralMenu()
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(isHovered || isSelected ? 1 : 0)
            .accessibilityLabel("Actions for \(layer.name)")
        }
        .opacity(layer.isEnabled ? 1 : 0.6)
        .onHover {
            isHovered = $0
            if $0 {
                maskingState.setHoveredOverlayTarget(previewTarget)
            } else {
                maskingState.clearHoveredOverlayTarget(if: previewTarget)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(
            isSelected ? KromoraTheme.primaryAccent.opacity(0.14) : .clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture { viewModel.selectMaskLayer(layer.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mask \(layer.name)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Select mask layer \(layer.name)") {
            viewModel.selectMaskLayer(layer.id)
        }
        .accessibilityAction(named: "Preview mask coverage") {
            maskingState.toggleAccessibilityOverlayPreview(previewTarget)
        }
    }
}

/// One part of a multi-part mask, indented beneath its mask. The leading glyph says how the part
/// combines with the parts above it (the first part is the starting selection); selecting a part
/// shows its controls in the Mask section and points canvas gestures at it.
private struct MaskPartRow: View {
    let viewModel: AppViewModel
    let maskingState: MaskInteractionState
    let layer: LocalAdjustmentLayer
    let component: MaskComponent
    let index: Int

    private var isSelected: Bool {
        guard maskingState.selectedLayerID == layer.id else { return false }
        if let id = maskingState.selectedComponentID,
            layer.components.contains(where: { $0.id == id })
        {
            return id == component.id
        }
        return layer.targetComponentIndex(selected: nil) == index
    }

    private var isSoloed: Bool { maskingState.soloComponentID == component.id }

    private var previewTarget: MaskOverlayPreviewTarget {
        MaskOverlayPreviewTarget(layerID: layer.id, componentID: component.id)
    }

    @State private var isHovered = false

    private var partAccessibilityLabel: String {
        let combine = index == 0 ? "" : ", \(component.mode.summaryWord),"
        return "Part \(component.displayName)\(combine) of \(layer.name)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if index == 0 {
                    Color.clear
                } else {
                    Image(systemName: component.mode.symbolName)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .help(component.mode.summaryWord)
                }
            }
            .frame(width: 12)
            .accessibilityHidden(true)

            Image(systemName: component.source.iconName)
                .font(.caption)
                .frame(width: 14)
                .foregroundStyle(isSelected ? KromoraTheme.primaryAccent : Color.secondary)
                .accessibilityHidden(true)

            TextField(
                component.source.maskingTypeTitle,
                text: Binding(
                    get: { component.displayName },
                    set: { viewModel.renameMaskComponent(component.id, in: layer.id, name: $0) }
                )
            )
            .textFieldStyle(.plain)
            .font(.caption)
            .foregroundStyle(component.isEnabled ? .primary : .tertiary)

            Spacer(minLength: 4)

            if isSoloed {
                Image(systemName: "eye.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("Overlay shows only this part")
            }
            if !component.isEnabled {
                Image(systemName: "eye.slash")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help("This part is turned off")
            }

            Menu {
                Button(component.isEnabled ? "Turn Off" : "Turn On") {
                    viewModel.updateMaskComponent(component.id, in: layer.id) {
                        $0.isEnabled.toggle()
                    }
                }
                Button(isSoloed ? "Show All in Overlay" : "Solo in Overlay") {
                    maskingState.toggleSolo(componentID: component.id, layerID: layer.id)
                }
                .accessibilityLabel("Solo \(component.displayName)")
                .accessibilityValue(isSoloed ? "On" : "Off")
                Button(component.isInverted ? "Don’t Invert" : "Invert") {
                    viewModel.updateMaskComponent(component.id, in: layer.id) {
                        $0.isInverted.toggle()
                    }
                }
                if component.source.brushDefinition == nil {
                    Button("Reset Shape") {
                        viewModel.resetMaskComponent(component.id, in: layer.id)
                    }
                }
                if index > 0 {
                    Picker(
                        "Combine",
                        selection: Binding(
                            get: { component.mode },
                            set: {
                                viewModel.setMaskComponentMode(
                                    component.id, in: layer.id, mode: $0)
                            }
                        )
                    ) {
                        ForEach([MaskCombineMode.add, .subtract, .intersect], id: \.self) {
                            Text($0.summaryWord).tag($0)
                        }
                    }
                }
                Divider()
                Button("Move Up") {
                    viewModel.moveMaskComponent(component.id, in: layer.id, by: -1)
                }
                .disabled(index == 0)
                Button("Move Down") {
                    viewModel.moveMaskComponent(component.id, in: layer.id, by: 1)
                }
                .disabled(index == layer.components.count - 1)
                Divider()
                Button("Delete", role: .destructive) {
                    viewModel.deleteMaskComponent(component.id, from: layer.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .neutralMenu()
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(isHovered || isSelected ? 1 : 0)
            .accessibilityLabel("Actions for \(component.displayName)")
        }
        .onHover {
            isHovered = $0
            if $0 {
                maskingState.setHoveredOverlayTarget(previewTarget)
            } else {
                maskingState.clearHoveredOverlayTarget(if: previewTarget)
            }
        }
        .padding(.vertical, 3)
        .padding(.leading, 22)
        .padding(.trailing, 6)
        .background(
            isSelected ? KromoraTheme.primaryAccent.opacity(0.08) : .clear,
            in: RoundedRectangle(cornerRadius: 5)
        )
        .contentShape(Rectangle())
        .onTapGesture { viewModel.selectMaskComponent(component.id, in: layer.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(partAccessibilityLabel)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Select part \(component.displayName)") {
            viewModel.selectMaskComponent(component.id, in: layer.id)
        }
        .accessibilityAction(named: "Preview part coverage") {
            maskingState.toggleAccessibilityOverlayPreview(previewTarget)
        }
    }
}

extension MaskCombineMode {
    /// Glyph for how a part combines with the parts above it.
    fileprivate var symbolName: String {
        switch self {
        case .replace, .add: return "plus"
        case .subtract: return "minus"
        case .intersect: return "multiply"
        }
    }
}

extension MaskSource {
    fileprivate var iconName: String {
        switch self {
        case .semantic(let definition):
            switch definition.target {
            case .subject, .foreground: return "person.crop.square"
            case .person: return "figure.stand"
            case .face: return "face.smiling"
            case .background: return "photo"
            }
        case .brush: return "paintbrush"
        case .linear: return "line.diagonal"
        case .radial: return "oval"
        case .luminance: return "circle.lefthalf.filled"
        case .color: return "eyedropper"
        case .depth: return "square.3.layers.3d"
        }
    }
}

extension MaskCreationKind {
    /// The kinds drawn on the canvas. Erase is not a mask of its own: it is the Erase tool, which
    /// subtracts from whichever mask is selected.
    fileprivate static let canvasKinds: [MaskCreationKind] = [.brush, .linear, .radial]

    fileprivate static let rangeKinds: [MaskCreationKind] = [.luminance, .color, .depth]
    fileprivate static let allAddable: [MaskCreationKind] = smartKinds + canvasKinds + rangeKinds

    fileprivate var iconName: String {
        switch self {
        case .subject: return "person.crop.square"
        case .person: return "figure.stand"
        case .face: return "face.smiling"
        case .foreground: return "person.crop.square"
        case .background: return "photo"
        case .brush: return "paintbrush"
        case .erase: return "eraser"
        case .linear: return "line.diagonal"
        case .radial: return "oval"
        case .luminance: return "circle.lefthalf.filled"
        case .color: return "eyedropper"
        case .depth: return "square.3.layers.3d"
        }
    }

    fileprivate var maskSource: MaskSource {
        switch self {
        case .subject: return .semantic(SemanticMaskDefinition(target: .subject))
        case .person: return .semantic(SemanticMaskDefinition(target: .person))
        case .face: return .semantic(SemanticMaskDefinition(target: .face))
        case .foreground: return .semantic(SemanticMaskDefinition(target: .foreground))
        case .background: return .semantic(SemanticMaskDefinition(target: .background))
        case .brush: return .brush(BrushMaskDefinition())
        case .erase: return .brush(BrushMaskDefinition())
        case .linear: return .linear(LinearGradientDefinition())
        case .radial: return .radial(RadialGradientDefinition())
        case .luminance: return .luminance(LuminanceRangeDefinition())
        case .color: return .color(ColorRangeDefinition())
        case .depth: return .depth(DepthRangeDefinition())
        }
    }
}

/// The brush stroke being painted (or just committed and awaiting the resolved overlay), and
/// whether it removes coverage.
private struct LiveBrushStroke: Equatable {
    let stroke: BrushStroke
    let subtracts: Bool
}

/// Lightweight, presentation-only canvas guides for the saved component definition. The renderer
/// remains responsible for mask pixels; these guides give gradient/brush authors immediate handles
/// without putting pointer-frequency geometry into AppViewModel's published document.
struct MaskCanvasOverlay: View {
    /// How close a press must land to take hold of a handle: 44 pt across under a finger or
    /// Pencil, pointer-sized on the Mac. Knobs are the rotation and radial center handles; guides
    /// are the linear bars and the radial edge handles.
    #if os(iOS)
        private static let knobHitRadius: CGFloat = 22
        private static let guideHitRadius: CGFloat = 22
    #else
        private static let knobHitRadius: CGFloat = 16
        private static let guideHitRadius: CGFloat = 14
    #endif

    let viewModel: AppViewModel
    let maskingState: MaskInteractionState
    let sourceSize: CGSize
    let crop: CropAdjustments
    let navigation: CanvasNavigation
    let backingScale: CGFloat

    @State private var isDrawing = false
    /// A pinch on the pointer surface holds a canvas interaction open until it ends.
    @State private var isMagnifying = false
    @State private var lastPanPoint: CGPoint?
    @State private var gestureStartViewportPoint: CGPoint?
    @State private var maskImage: CGImage?
    @State private var settledOverlayImage: CGImage?
    /// The stroke that just finished, held on screen until the re-resolved overlay that
    /// contains it arrives. Without it the stroke would vanish at mouse-up and reappear a frame
    /// later when the renderer catches up.
    @State private var settlingStroke: LiveBrushStroke?

    var body: some View {
        GeometryReader { geometry in
            let transform = CanvasMaskTransform(
                sourceSize: sourceSize, crop: crop, navigation: navigation,
                viewportSize: geometry.size, backingScale: backingScale
            )
            let targetSize = maskTargetSize(for: transform, viewportSize: geometry.size)
            // The cached overlay represents only completed work for brush strokes: the
            // active brush draft is drawn by the Metal presentation guide below, so a
            // 30-second stroke cannot invalidate and rerasterize the entire completed
            // history for every pointer sample. Linear/radial drafts are the opposite:
            // the single analytic definition *is* the mask, so the draft is folded into
            // the overlay layers. Without this the gradient wash never appears during a
            // drag (linear only looked alive because of its synthetic zone fills, and
            // radial showed just its ellipse tooling).
            let documentLayers = viewModel.document.localAdjustments
            let layers = overlayLayers(document: documentLayers, draft: gradientDraftForOverlay)
            let overlaySelection = MaskOverlayRenderSelection(state: maskingState)
            // The overlay always shows the selected mask's effective coverage — what its
            // adjustments will actually touch. Selecting a part (for example the eraser part a
            // stroke just created) must not swap the wash for that part in isolation: an erase
            // would then read as a new colored stroke instead of coverage being removed. Only an
            // explicit solo isolates a part. The live brush stroke is composited into the same
            // wash by `draw`, so painting adds color and erasing visibly removes it.
            let style = overlayStyle
            let presentation = MaskOverlayPresentation(
                coverageOpacity: maskingState.overlayOpacity)
            let taskID = OverlayTaskID(
                layers: layers.map(\.overlayIdentity),
                selectedLayerID: overlaySelection.layerID,
                soloLayerID: overlaySelection.soloLayerID,
                selectedComponentID: overlaySelection.componentID,
                soloComponentID: overlaySelection.soloComponentID,
                assetID: viewModel.maskingAssetID,
                sourceFingerprint: viewModel.maskingSource?.cacheFingerprint ?? "missing",
                requestRevision: viewModel.maskingSourceRevision,
                targetSize: targetSize,
                geometry: sourceGeometry,
                style: style,
                resolveEpoch: maskingState.maskResolveEpoch
            )
            ZStack {
                Canvas { context, _ in
                    draw(
                        layer: activeLayer, maskImage: maskImage, transform: transform,
                        presentation: presentation, in: &context
                    )
                }
                pointerSurface(transform: transform, viewportSize: geometry.size)
            }
            .accessibilityLabel(canvasAccessibilityLabel)
            .accessibilityValue(canvasAccessibilityValue)
            .onChange(of: maskingState.activeTool) { _, _ in
                // Choosing Linear from the menu changes the tool too. That pending gradient has
                // no gesture to drop, and `setMaskTool` already cancels drafts it replaces.
                guard !maskingState.linearCreationPending else { return }
                cancelActiveGesture()
            }
            .onDisappear { cancelActiveGesture() }
            .onChange(of: viewModel.isCropToolActive) { _, _ in
                cancelActiveGesture()
            }
            .onChange(of: viewModel.activeAssetID) { _, _ in
                cancelActiveGesture()
            }
            .onChange(of: maskingState.overlayPreviewTarget) { _, target in
                if target == nil {
                    // The ordinary overlay image is retained while a row is previewed, so
                    // leaving the row restores it synchronously instead of waiting on a render.
                    maskImage = settledOverlayImage
                }
            }
            .task(id: taskID) {
                let semanticTarget = selectedSemanticTarget(
                    in: layers,
                    selectedLayerID: overlaySelection.layerID,
                    selectedComponentID: overlaySelection.componentID,
                    soloComponentID: overlaySelection.soloComponentID
                )
                var overlayInterval = KromoraObservability.begin(.maskOverlayResolve)
                defer { overlayInterval.end() }
                if semanticTarget != nil {
                    maskingState.beginMaskResolution()
                    KromoraObservability.maskDiagnostic(.maskResolutionState, detail: "loading")
                }
                // Explicit person requests establish the provider gate signals first: cached
                // hits when warm, Vision-backed computation when cold. Without this a cold
                // store fails the gate permanently — the overlay has no analyze preflight.
                if semanticTarget == .person {
                    await viewModel.warmPersonSignals()
                }
                let resolved = await viewModel.renderMaskOverlay(
                    layers: layers,
                    selectedLayerID: overlaySelection.layerID,
                    soloLayerID: overlaySelection.soloLayerID,
                    targetSize: targetSize,
                    style: style,
                    geometry: sourceGeometry,
                    selectedComponentID: overlaySelection.componentID,
                    soloComponentID: overlaySelection.soloComponentID
                )
                guard !Task.isCancelled else {
                    KromoraObservability.maskDiagnostic(.maskResolutionState, detail: "cancelled")
                    return
                }
                maskImage = resolved
                if maskingState.overlayPreviewTarget == nil {
                    settledOverlayImage = resolved
                }
                settlingStroke = nil
                if semanticTarget != nil {
                    KromoraObservability.maskDiagnostic(
                        .maskResolutionState, detail: resolved == nil ? "unavailable" : "ready")
                    if resolved == nil {
                        maskingState.markMaskUnavailable(
                            "The selected semantic mask could not be resolved for this photo."
                        )
                    } else {
                        maskingState.markMaskResolved()
                    }
                } else {
                    maskingState.markMaskResolved()
                }
            }
            .onChange(of: maskingState.draftLayer) { previous, current in
                guard current == nil, let previous,
                    let stroke = liveStroke(in: previous),
                    strokeWasCommitted(stroke.stroke.id)
                else {
                    if current == nil { settlingStroke = nil }
                    return
                }
                settlingStroke = stroke
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mask canvas")
        .accessibilityIdentifier("mobile-mask-canvas")
        .accessibilityHint("Drag to edit the selected brush, linear, or radial mask")
        .accessibilityAction(named: "Move mask left") {
            _ = viewModel.nudgeSelectedMask(dx: -1, dy: 0)
        }
        .accessibilityAction(named: "Move mask right") {
            _ = viewModel.nudgeSelectedMask(dx: 1, dy: 0)
        }
        .accessibilityAction(named: "Move mask up") {
            _ = viewModel.nudgeSelectedMask(dx: 0, dy: -1)
        }
        .accessibilityAction(named: "Move mask down") {
            _ = viewModel.nudgeSelectedMask(dx: 0, dy: 1)
        }
    }

    /// A surface that is removed or disarmed mid-gesture reports no end, so this closes both the
    /// stroke and the pinch.
    private func cancelActiveGesture() {
        viewModel.cancelMaskGesture()
        setMagnifying(false)
        isDrawing = false
        gestureStartViewportPoint = nil
        lastPanPoint = nil
    }

    private func setMagnifying(_ magnifying: Bool) {
        guard magnifying != isMagnifying else { return }
        isMagnifying = magnifying
        if magnifying {
            viewModel.beginCanvasInteraction()
        } else {
            viewModel.endCanvasInteraction()
        }
    }

    @ViewBuilder
    private func pointerSurface(transform: CanvasMaskTransform, viewportSize: CGSize) -> some View {
        let interactive = maskingState.activeTool != .selection && !viewModel.isCropToolActive
        #if os(macOS)
            MaskPointerSurface(
                isInteractive: interactive,
                cursor: maskingState.isSpacePanning ? .openHand : .crosshair
            ) { event, modifiers in
                handleNativePointer(
                    event, modifiers: modifiers, transform: transform, viewportSize: viewportSize)
            }
        #else
            MaskPointerSurface(
                isInteractive: interactive,
                policy: viewModel.settings.pencilOnlyDrawing ? .pencilOnly : .fingerAndPencil
            ) { event, modifiers in
                handleNativePointer(
                    event, modifiers: modifiers, transform: transform, viewportSize: viewportSize)
            }
        #endif
    }

    private func handleNativePointer(
        _ event: MaskNativePointerEvent, modifiers: EventModifiers, transform: CanvasMaskTransform,
        viewportSize: CGSize
    ) {
        func updateHover(_ sample: MaskNativePointerSample) {
            maskingState.updateHoverPoint(
                transform.sourceNormalizedPoint(forViewport: sample.point))
            maskingState.updateLinearHover(
                maskingState.activeTool == .linear
                    ? linearHandle(at: sample.point, transform: transform) : nil
            )
        }
        func pan(_ sample: MaskNativePointerSample) {
            guard let lastPanPoint else {
                self.lastPanPoint = sample.point
                return
            }
            viewModel.panCanvas(
                by: CGSize(
                    width: sample.point.x - lastPanPoint.x,
                    height: sample.point.y - lastPanPoint.y),
                viewportSize: viewportSize)
            self.lastPanPoint = sample.point
        }

        func sourceDelta(for sample: MaskNativePointerSample) -> CGPoint? {
            guard let start = gestureStartViewportPoint else { return nil }
            return transform.sourceNormalizedDelta(
                forViewportDelta: CGSize(
                    width: sample.point.x - start.x,
                    height: sample.point.y - start.y
                ))
        }

        switch event {
        case .exited:
            maskingState.updateHoverPoint(nil)
            maskingState.updateLinearHover(nil)
        case .cancelled:
            if isDrawing { viewModel.cancelMaskGesture() }
            isDrawing = false
            gestureStartViewportPoint = nil
            lastPanPoint = nil
        case .scrolled(let scroll):
            guard abs(scroll.deltaY) > 0.001 else { return }
            // Mouse wheels report a line per notch; scale it to feel like a trackpad swipe.
            let steps = scroll.isPrecise ? scroll.deltaY : scroll.deltaY * 6
            let paints = maskingState.activeTool == .brush || maskingState.activeTool == .erase
            if scroll.isOptionDown, paints {
                // Same direction as scroll-zoom: the gesture that zooms in grows the brush.
                maskingState.scaleBrushRadius(by: pow(1.01, steps))
                maskingState.updateHoverPoint(
                    transform.sourceNormalizedPoint(forViewport: scroll.point))
            } else {
                viewModel.zoomCanvas(
                    by: pow(1.01, steps), at: scroll.point, viewportSize: viewportSize)
            }
        case .magnified(let magnification):
            if magnification.phase == .began { setMagnifying(true) }
            if magnification.phase != .ended, magnification.factor.isFinite,
                magnification.factor > 0
            {
                viewModel.zoomCanvas(
                    by: magnification.factor, at: magnification.point,
                    viewportSize: viewportSize)
            }
            if magnification.phase == .ended { setMagnifying(false) }
        case .translated(let translation):
            viewModel.panCanvas(by: translation.delta, viewportSize: viewportSize)
        case .moved(let samples):
            if let sample = samples.last { updateHover(sample) }
        case .began:
            let actualSamples = event.actualSamples
            guard let first = actualSamples.first else { return }
            updateHover(first)
            if maskingState.isSpacePanning {
                lastPanPoint = first.point
                return
            }
            guard let point = transform.sourceNormalizedPoint(forViewport: first.point) else {
                return
            }
            isDrawing = true
            gestureStartViewportPoint = first.point
            let handle = linearHandle(at: first.point, transform: transform) ?? .creation
            let radial = radialHandle(at: first.point, transform: transform)
            viewModel.beginMaskGesture(
                at: point, linearHandle: handle, radialHandle: radial,
                sourceSize: transform.sourceSize, pressure: first.pressure,
                modifiers: modifiers)
            for sample in actualSamples.dropFirst() {
                guard let point = transform.sourceNormalizedPoint(forViewport: sample.point) else {
                    continue
                }
                viewModel.updateMaskGesture(
                    to: point, pressure: sample.pressure, modifiers: modifiers,
                    sourceDelta: sourceDelta(for: sample))
            }
        case .dragged:
            for sample in event.actualSamples {
                updateHover(sample)
                if maskingState.isSpacePanning {
                    pan(sample)
                } else if let point = transform.sourceNormalizedPoint(forViewport: sample.point) {
                    viewModel.updateMaskGesture(
                        to: point, pressure: sample.pressure, modifiers: modifiers,
                        sourceDelta: sourceDelta(for: sample))
                }
            }
        case .ended:
            if let sample = event.actualSamples.last {
                updateHover(sample)
                if maskingState.isSpacePanning {
                    lastPanPoint = nil
                } else if let point = transform.sourceNormalizedPoint(forViewport: sample.point) {
                    viewModel.updateMaskGesture(
                        to: point, pressure: sample.pressure, modifiers: modifiers,
                        sourceDelta: sourceDelta(for: sample))
                }
            }
            if !maskingState.isSpacePanning, isDrawing {
                isDrawing = false
                gestureStartViewportPoint = nil
                viewModel.endMaskGesture()
            }
        }
    }

    private var activeLayer: LocalAdjustmentLayer? {
        guard let id = maskingState.selectedLayerID else { return nil }
        if let draft = maskingState.draftLayer, draft.id == id { return draft }
        return viewModel.document.localAdjustments.first(where: { $0.id == id })
    }

    private func selectedSemanticTarget(
        in layers: [LocalAdjustmentLayer], selectedLayerID: UUID?,
        selectedComponentID: UUID?, soloComponentID: UUID?
    ) -> SemanticTarget? {
        guard let selectedLayerID,
            let layer = layers.first(where: { $0.id == selectedLayerID })
        else { return nil }
        let componentID = soloComponentID ?? selectedComponentID
        let component =
            componentID.flatMap { id in layer.components.first(where: { $0.id == id }) }
            ?? layer.components.first
        guard let component, case .semantic(let definition) = component.source else { return nil }
        return definition.target
    }

    /// The stroke being painted right now: each brush gesture appends exactly one stroke to the
    /// draft's target brush part, so it is that part's last stroke.
    private func liveStroke(in draft: LocalAdjustmentLayer?) -> LiveBrushStroke? {
        guard let draft,
            maskingState.activeTool == .brush || maskingState.activeTool == .erase,
            let index = draft.targetComponentIndex(selected: maskingState.selectedComponentID),
            case .brush(let definition) = draft.components[index].source,
            let stroke = definition.strokes.last
        else { return nil }
        return LiveBrushStroke(
            stroke: stroke, subtracts: draft.components[index].mode == .subtract)
    }

    private func strokeWasCommitted(_ strokeID: UUID) -> Bool {
        viewModel.document.localAdjustments.contains { layer in
            layer.components.contains { component in
                guard case .brush(let definition) = component.source else { return false }
                return definition.strokes.contains { $0.id == strokeID }
            }
        }
    }

    private var overlayStyle: MaskOverlayStyle {
        let color = maskingState.overlayColorValue
        return MaskOverlayStyle(
            inspection: maskingState.overlayInspection == .grayscale ? .grayscale : .colorWash,
            red: color.red, green: color.green, blue: color.blue
        )
    }

    /// The in-progress draft, but only when it targets a gradient component. Brush drafts
    /// stay on the Metal fast path and must not join the rasterized overlay layers; gradient
    /// drafts are single analytic definitions whose wash (including feather falloff) should
    /// track the pointer live, during creation as well as handle drags and slider edits.
    private var gradientDraftForOverlay: LocalAdjustmentLayer? {
        guard let draft = maskingState.draftLayer,
            let index = draft.targetComponentIndex(
                selected: maskingState.selectedComponentID)
        else { return nil }
        switch draft.components[index].source {
        case .linear, .radial:
            return draft
        case .brush, .semantic, .luminance, .color, .depth:
            return nil
        }
    }

    private func overlayLayers(
        document: [LocalAdjustmentLayer], draft: LocalAdjustmentLayer?
    ) -> [LocalAdjustmentLayer] {
        guard let draft else { return document }
        var combined = document
        if let index = combined.firstIndex(where: { $0.id == draft.id }) {
            combined[index] = draft
        } else {
            combined.append(draft)
        }
        return combined
    }

    /// Projects source-derived mattes (Subject, Foreground, ranges) into the frame this overlay uses.
    private var sourceGeometry: MaskSourceGeometry {
        MaskSourceGeometry(
            nativeSize: viewModel.maskingSource?.nativeExtent ?? viewModel.sourceSize,
            rotation: viewModel.document.rotation, crop: crop)
    }

    private func maskTargetSize(
        for transform: CanvasMaskTransform, viewportSize: CGSize
    ) -> PixelDimensions {
        let source = transform.sourceSize
        let maximumDimension = max(
            256,
            max(viewportSize.width, viewportSize.height) * max(backingScale, 1)
        )
        let scale = min(1, maximumDimension / max(source.width, source.height))
        return PixelDimensions(
            width: max(1, Int((source.width * scale).rounded())),
            height: max(1, Int((source.height * scale).rounded()))
        )
    }

    /// The overlay shows mask coverage, which a layer's look (exposure, contrast, ...) never
    /// changes. Keying the task on the look would cancel and restart mask resolution, and flash
    /// "Analyzing mask…", on every adjustment-slider tick.
    private struct OverlayTaskID: Equatable {
        let layers: [LocalAdjustmentLayer]
        let selectedLayerID: UUID?
        let soloLayerID: UUID?
        let selectedComponentID: UUID?
        let soloComponentID: UUID?
        let assetID: PhotoAssetID?
        let sourceFingerprint: String
        let requestRevision: UInt64
        let targetSize: PixelDimensions
        let geometry: MaskSourceGeometry
        let style: MaskOverlayStyle
        let resolveEpoch: UInt64
    }

    /// Draws the inspection wash, the live brush stroke, and the tool guides.
    ///
    /// The wash and the live stroke share one transparency layer so a stroke reads as part of the
    /// mask rather than a second overlay: painting adds the same color at the same opacity, and
    /// erasing cuts coverage out of the wash (or darkens it in grayscale inspection). Guides use
    /// one neutral language — white lines with a soft shadow and round knobs — so they stay
    /// legible on any photo and never compete with the overlay color.
    private func draw(
        layer: LocalAdjustmentLayer?, maskImage: CGImage?, transform: CanvasMaskTransform,
        presentation: MaskOverlayPresentation, in context: inout GraphicsContext
    ) {
        let grayscale = maskingState.overlayInspection == .grayscale
        let live = liveStroke(in: maskingState.draftLayer) ?? settlingStroke
        if maskImage != nil || live != nil,
            let imageRect = transform.viewportRect(
                forSourceNormalized: CGRect(x: 0, y: 0, width: 1, height: 1)),
            let visibleRect = transform.viewportRect(forSourceNormalized: transform.cropRect)
        {
            var coverage = context
            coverage.opacity = presentation.coverageOpacity
            coverage.clip(to: Path(visibleRect))
            coverage.drawLayer { wash in
                if let maskImage {
                    wash.draw(
                        Image(decorative: maskImage, scale: 1, orientation: .up), in: imageRect)
                }
                if let live {
                    drawLiveStroke(live, transform: transform, grayscale: grayscale, in: &wash)
                }
            }
        }

        drawBrushCursor(live: live, transform: transform, in: &context)

        guard let layer,
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID)
        else { return }
        switch layer.components[index].source {
        case .semantic, .brush, .luminance, .color, .depth:
            // The wash already shows these; a frame or stroke outline would only add noise.
            break
        case .linear(let definition):
            guard
                let start = transform.viewportPoint(
                    forSourceNormalized: definition.zeroStrengthPoint),
                let end = transform.viewportPoint(
                    forSourceNormalized: definition.fullStrengthPoint)
            else { return }
            drawLinearGuide(start: start, end: end, transform: transform, in: &context)
        case .radial(let definition):
            drawRadialGuide(definition, transform: transform, in: &context)
        }
    }

    /// An approximation of the renderer's stroke, shown only until the resolved overlay catches
    /// up: a round-capped path at the stroke's density whose soft edge follows its feather.
    private func drawLiveStroke(
        _ live: LiveBrushStroke, transform: CanvasMaskTransform, grayscale: Bool,
        in wash: inout GraphicsContext
    ) {
        let points = live.stroke.samples.compactMap {
            transform.viewportPoint(forSourceNormalized: $0.point)
        }
        guard let first = points.first, let anchor = live.stroke.samples.first?.point else {
            return
        }
        let radius = viewportBrushRadius(live.stroke.radius, at: anchor, transform: transform)
        let feather = CGFloat(live.stroke.feather)
        var path = Path()
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        // A click is a zero-length segment; its round caps draw the dab.
        if points.count == 1 { path.addLine(to: first) }

        let paint: Color
        var strokeContext = wash
        if grayscale {
            paint = live.subtracts ? .black : .white
        } else if live.subtracts {
            paint = .black
            strokeContext.blendMode = .destinationOut
        } else {
            paint = maskingState.overlayColor
        }
        strokeContext.opacity = live.stroke.density
        strokeContext.drawLayer { stroke in
            if feather > 0 {
                stroke.addFilter(.blur(radius: radius * feather * 0.5))
            }
            stroke.stroke(
                path, with: .color(paint),
                style: StrokeStyle(
                    lineWidth: max(1, radius * 2 * (1 - feather * 0.5)),
                    lineCap: .round, lineJoin: .round))
        }
    }

    /// The brush footprint under the pointer: the outer ring is the brush size and the faint
    /// inner ring is where feathering begins. Erase uses a dashed ring so the two tools are
    /// distinguishable at a glance without a badge on the photo.
    private func drawBrushCursor(
        live: LiveBrushStroke?, transform: CanvasMaskTransform, in context: inout GraphicsContext
    ) {
        let tool = maskingState.activeTool
        guard tool == .brush || tool == .erase, !maskingState.isSpacePanning,
            let hover = maskingState.hoverPoint,
            let center = transform.viewportPoint(forSourceNormalized: hover)
        else { return }
        let painting = maskingState.hasDraft ? live : nil
        let radius = max(
            4,
            viewportBrushRadius(
                painting?.stroke.radius ?? maskingState.brushRadius, at: hover,
                transform: transform))
        let feather = CGFloat(painting?.stroke.feather ?? maskingState.brushFeather)
        let dash: [CGFloat] = tool == .erase ? [4, 3] : []
        strokeGuide(
            Path(ellipseIn: circle(center, radius)), lineWidth: 1.25, dash: dash, in: &context)
        let inner = radius * (1 - feather)
        if feather > 0.02, inner > 2 {
            strokeGuide(
                Path(ellipseIn: circle(center, inner)), lineWidth: 1, dash: dash, opacity: 0.45,
                in: &context)
        }
    }

    /// Converts a stroke radius (a fraction of the source's shorter side) to viewport points.
    private func viewportBrushRadius(
        _ radius: Double, at point: CGPoint, transform: CanvasMaskTransform
    ) -> CGFloat {
        let size = transform.sourceSize
        let normalizedX = radius * Double(min(size.width, size.height)) / max(size.width, 1)
        let step = point.x < 0.5 ? 0.001 : -0.001
        guard let center = transform.viewportPoint(forSourceNormalized: point),
            let offset = transform.viewportPoint(
                forSourceNormalized: CGPoint(x: point.x + step, y: point.y))
        else { return 1 }
        let pointsPerUnit = hypot(offset.x - center.x, offset.y - center.y) / abs(step)
        return max(1, pointsPerUnit * CGFloat(normalizedX))
    }

    private func circle(_ center: CGPoint, _ radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    private func strokeGuide(
        _ path: Path, lineWidth: CGFloat = 1.5, dash: [CGFloat] = [], opacity: Double = 1,
        in context: inout GraphicsContext
    ) {
        context.stroke(
            path, with: .color(.black.opacity(0.35 * opacity)),
            style: StrokeStyle(
                lineWidth: lineWidth + 2, lineCap: .round, lineJoin: .round, dash: dash))
        context.stroke(
            path, with: .color(.white.opacity(0.95 * opacity)),
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dash))
    }

    /// A round handle. The one being dragged or hovered takes the accent color so the
    /// photographer can see which part of the guide they have hold of.
    private func drawKnob(
        at point: CGPoint, radius: CGFloat = 5, emphasized: Bool = false, opacity: Double = 1,
        in context: inout GraphicsContext
    ) {
        let knobRadius = emphasized ? radius + 1.5 : radius
        context.fill(
            Path(ellipseIn: circle(point, knobRadius + 1.5)),
            with: .color(.black.opacity(0.3 * opacity)))
        context.fill(
            Path(ellipseIn: circle(point, knobRadius)),
            with: .color((emphasized ? KromoraTheme.primaryAccent : .white).opacity(opacity)))
        if emphasized {
            context.stroke(
                Path(ellipseIn: circle(point, knobRadius)), with: .color(.white.opacity(opacity)),
                lineWidth: 1.5)
        }
    }

    /// Linear guide: the dashed line is where the effect starts, the solid outer line where it
    /// reaches full strength, and the center line moves the whole gradient. The resolved wash
    /// already shows the falloff, so the guide adds only geometry and handles.
    private func drawLinearGuide(
        start: CGPoint, end: CGPoint, transform: CanvasMaskTransform,
        in context: inout GraphicsContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = max(hypot(dx, dy), 0.001)
        let direction = CGPoint(x: dx / length, y: dy / length)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let center = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
        let halfBarLength = min(
            max(transform.viewportSize.width, transform.viewportSize.height) * 0.12, 64)
        let rotationHandle = CGPoint(
            x: center.x + normal.x * 34, y: center.y + normal.y * 34)
        let opacity = maskingState.activeTool == .linear ? 1.0 : 0.6

        func isEmphasized(_ handle: MaskInteractionState.LinearHandle) -> Bool {
            maskingState.activeLinearHandle == handle || maskingState.hoveredLinearHandle == handle
        }
        func bar(through point: CGPoint) -> Path {
            Path { path in
                path.move(
                    to: CGPoint(
                        x: point.x - normal.x * halfBarLength, y: point.y - normal.y * halfBarLength
                    ))
                path.addLine(
                    to: CGPoint(
                        x: point.x + normal.x * halfBarLength, y: point.y + normal.y * halfBarLength
                    ))
            }
        }

        let bars: [(MaskInteractionState.LinearHandle, CGPoint, [CGFloat])] = [
            (.zeroStrength, start, [5, 4]),
            (.center, center, []),
            (.fullStrength, end, []),
        ]
        for (handle, point, dash) in bars {
            strokeGuide(
                bar(through: point), lineWidth: isEmphasized(handle) ? 2.5 : 1.5, dash: dash,
                opacity: opacity, in: &context)
        }
        strokeGuide(
            Path { path in
                path.move(to: center)
                path.addLine(to: rotationHandle)
            }, lineWidth: 1, opacity: opacity * 0.8, in: &context)
        drawKnob(at: center, emphasized: isEmphasized(.center), opacity: opacity, in: &context)
        drawKnob(
            at: rotationHandle, radius: 4.5, emphasized: isEmphasized(.rotation),
            opacity: opacity, in: &context)
    }

    /// Radial guide: the solid ellipse is the gradient's edge, the dashed inner ellipse is where
    /// feathering begins, and knobs resize (sides and corners), move (center), or rotate.
    private func drawRadialGuide(
        _ definition: RadialGradientDefinition, transform: CanvasMaskTransform,
        in context: inout GraphicsContext
    ) {
        guard let center = transform.viewportPoint(forSourceNormalized: definition.center)
        else { return }
        let opacity = maskingState.activeTool == .radial ? 1.0 : 0.6
        let active = maskingState.activeRadialHandle

        func ellipse(scale: Double) -> Path {
            let points = radialGuidePoints(
                definition: definition, scale: scale, transform: transform)
            return Path { path in
                guard let first = points.first else { return }
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                path.closeSubpath()
            }
        }

        strokeGuide(ellipse(scale: 1), opacity: opacity, in: &context)
        let innerScale = max(0, 1 - definition.feather)
        if definition.feather > 0.01 {
            strokeGuide(
                ellipse(scale: innerScale), lineWidth: 1, dash: [5, 4], opacity: opacity * 0.8,
                in: &context)
        }

        let (top, rotationHandle) = radialRotationHandle(
            definition: definition, center: center, transform: transform)
        strokeGuide(
            Path { path in
                path.move(to: top ?? center)
                path.addLine(to: rotationHandle)
            }, lineWidth: 1, opacity: opacity * 0.8, in: &context)

        let sides: [(Double, MaskInteractionState.RadialHandle)] = [
            (0, .horizontalRadius), (.pi / 2, .verticalRadius),
            (.pi, .horizontalRadius), (.pi * 1.5, .verticalRadius),
        ]
        for (parameter, handle) in sides {
            if let point = radialGuidePoint(
                definition: definition, parameter: parameter, scale: 1, transform: transform)
            {
                drawKnob(at: point, emphasized: active == handle, opacity: opacity, in: &context)
            }
        }
        for parameter in [Double.pi / 4, .pi * 3 / 4, .pi * 5 / 4, .pi * 7 / 4] {
            if let point = radialGuidePoint(
                definition: definition, parameter: parameter, scale: 1, transform: transform)
            {
                drawKnob(
                    at: point, radius: 3.5, emphasized: active == .corner, opacity: opacity,
                    in: &context)
            }
        }
        if definition.feather > 0,
            let inner = radialGuidePoint(
                definition: definition, parameter: 0, scale: innerScale, transform: transform)
        {
            drawKnob(
                at: inner, radius: 4, emphasized: active == .innerBoundary,
                opacity: opacity * 0.9, in: &context)
        }
        drawKnob(at: center, emphasized: active == .center, opacity: opacity, in: &context)
        drawKnob(
            at: rotationHandle, radius: 4.5, emphasized: active == .rotation, opacity: opacity,
            in: &context)
    }

    private var canvasAccessibilityLabel: String {
        guard let layer = activeLayer,
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID)
        else { return "Mask canvas" }
        if case .linear = layer.components[index].source {
            return "Linear gradient handles: zero-strength edge, center translation bar, "
                + "full-strength edge, and rotation handle"
        }
        if case .radial = layer.components[index].source {
            return "Radial gradient handles: center, horizontal and vertical radius, corner, "
                + "inner feather boundary, and rotation"
        }
        return "Mask canvas"
    }

    private var canvasAccessibilityValue: String {
        guard let layer = activeLayer,
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID),
            let source = Optional(layer.components[index].source)
        else { return "" }
        switch source {
        case .brush(let definition):
            return "\(definition.strokes.count) brush strokes"
        case .linear(let definition):
            let angle = Int(definition.angleDegrees.rounded())
            let falloff = definition.falloff.formatted(
                .number.precision(.fractionLength(2)))
            let active =
                maskingState.activeLinearHandle.map {
                    ", editing \($0.accessibilityTitle)"
                } ?? ""
            return "Zero-strength side to full-strength side, angle \(angle) degrees, "
                + "transition width \(falloff)\(active)"
        case .radial(let definition):
            let angle = Int((definition.rotation * 180 / .pi).rounded())
            return "Angle \(angle) degrees, horizontal radius "
                + definition.horizontalRadius.formatted(.number.precision(.fractionLength(2)))
                + ", vertical radius "
                + definition.verticalRadius.formatted(.number.precision(.fractionLength(2)))
                + ", feather \(Int((definition.feather * 100).rounded())) percent"
        default:
            return ""
        }
    }

    private func linearHandle(
        at viewportPoint: CGPoint, transform: CanvasMaskTransform
    ) -> MaskInteractionState.LinearHandle? {
        guard !maskingState.linearCreationPending else { return nil }
        guard let layer = activeLayer,
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID),
            case .linear(let definition) = layer.components[index].source,
            let zero = transform.viewportPoint(forSourceNormalized: definition.zeroStrengthPoint),
            let full = transform.viewportPoint(forSourceNormalized: definition.fullStrengthPoint)
        else { return nil }

        let center = CGPoint(x: (zero.x + full.x) * 0.5, y: (zero.y + full.y) * 0.5)
        let dx = full.x - zero.x
        let dy = full.y - zero.y
        let length = max(hypot(dx, dy), 0.001)
        let normal = CGPoint(x: -dy / length, y: dx / length)
        let halfBarLength = min(
            max(transform.viewportSize.width, transform.viewportSize.height) * 0.12, 64)
        let rotation = CGPoint(x: center.x + normal.x * 34, y: center.y + normal.y * 34)
        let bars = [
            (MaskInteractionState.LinearHandle.zeroStrength, zero),
            (.center, center),
            (.fullStrength, full),
        ]

        if distance(viewportPoint, rotation) <= Self.knobHitRadius { return .rotation }
        let hits = bars.compactMap {
            handle, bar -> (handle: MaskInteractionState.LinearHandle, distance: CGFloat)? in
            let first = CGPoint(
                x: bar.x - normal.x * halfBarLength,
                y: bar.y - normal.y * halfBarLength)
            let second = CGPoint(
                x: bar.x + normal.x * halfBarLength,
                y: bar.y + normal.y * halfBarLength)
            let distance = distanceToSegment(viewportPoint, first, second)
            return distance <= Self.guideHitRadius ? (handle, distance) : nil
        }
        return hits.min { $0.distance < $1.distance }?.handle
    }

    private func radialGuidePoints(
        definition: RadialGradientDefinition,
        scale: Double,
        transform: CanvasMaskTransform
    ) -> [CGPoint] {
        (0...64).compactMap { step in
            radialGuidePoint(
                definition: definition, parameter: Double(step) / 64 * 2 * .pi,
                scale: scale, transform: transform)
        }
    }

    private func radialGuidePoint(
        definition: RadialGradientDefinition,
        parameter: Double,
        scale: Double,
        transform: CanvasMaskTransform
    ) -> CGPoint? {
        let sourcePoint = RadialGradientMaskMath.point(
            parameter, horizontalRadius: definition.horizontalRadius * scale,
            verticalRadius: definition.verticalRadius * scale, center: definition.center,
            rotation: definition.rotation, sourceSize: transform.sourceSize)
        return transform.viewportPoint(forSourceNormalized: sourcePoint)
    }

    private func radialRotationHandle(
        definition: RadialGradientDefinition,
        center: CGPoint,
        transform: CanvasMaskTransform
    ) -> (top: CGPoint?, handle: CGPoint) {
        let top = radialGuidePoint(
            definition: definition, parameter: -.pi / 2, scale: 1, transform: transform)
        guard let top else {
            return (nil, CGPoint(x: center.x, y: center.y - 30))
        }
        let dx = top.x - center.x
        let dy = top.y - center.y
        let length = max(hypot(dx, dy), 0.001)
        let handle = CGPoint(x: top.x + dx / length * 30, y: top.y + dy / length * 30)
        return (top, handle)
    }

    private func radialHandle(
        at viewportPoint: CGPoint, transform: CanvasMaskTransform
    ) -> MaskInteractionState.RadialHandle? {
        guard !maskingState.radialCreationPending,
            let layer = activeLayer,
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID),
            case .radial(let definition) = layer.components[index].source,
            let center = transform.viewportPoint(forSourceNormalized: definition.center)
        else { return nil }

        let rotation = radialRotationHandle(
            definition: definition, center: center, transform: transform
        ).handle
        if distance(viewportPoint, rotation) <= Self.knobHitRadius { return .rotation }
        if distance(viewportPoint, center) <= Self.knobHitRadius { return .center }

        let cardinals: [(MaskInteractionState.RadialHandle, Double)] = [
            (.horizontalRadius, 0), (.verticalRadius, .pi / 2),
            (.horizontalRadius, .pi), (.verticalRadius, .pi * 1.5),
        ]
        for (handle, parameter) in cardinals {
            if let candidate = radialGuidePoint(
                definition: definition, parameter: parameter, scale: 1, transform: transform),
                distance(viewportPoint, candidate) <= Self.guideHitRadius
            {
                return handle
            }
        }

        for parameter in [
            Double.pi / 4, Double.pi * 3 / 4,
            Double.pi * 5 / 4, Double.pi * 7 / 4,
        ] {
            if let candidate = radialGuidePoint(
                definition: definition, parameter: parameter, scale: 1, transform: transform),
                distance(viewportPoint, candidate) <= Self.guideHitRadius
            {
                return .corner
            }
        }
        if definition.feather > 0,
            let inner = radialGuidePoint(
                definition: definition, parameter: 0,
                scale: max(0, 1 - definition.feather), transform: transform),
            distance(viewportPoint, inner) <= Self.guideHitRadius
        {
            return .innerBoundary
        }
        return nil
    }

    private func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y)
    }

    private func distanceToSegment(_ point: CGPoint, _ start: CGPoint, _ end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return distance(point, start) }
        let t = min(
            max(((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared, 0), 1)
        return distance(point, CGPoint(x: start.x + t * dx, y: start.y + t * dy))
    }
}

extension LocalAdjustmentLayer {
    /// Internal so regression tests can keep the mask overlay task identity contract explicit.
    /// Only what can change the overlay: membership, geometry, inversion and amount.
    var overlayIdentity: LocalAdjustmentLayer {
        var copy = self
        copy.adjustments = .neutral
        copy.name = ""
        copy.ownership = .user
        copy.autoProvenance = nil
        return copy
    }
}
