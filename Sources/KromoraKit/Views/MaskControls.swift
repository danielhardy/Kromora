import SwiftUI

/// The mask controls that the Mac panel and the mobile editor both use as they are: creating masks
/// and parts, the canvas tool and brush, the status messages, and each part's own controls.

extension AppViewModel {
    /// Smart masks are preflighted by the analysis provider before they enter the document; the
    /// paint and gradient kinds are created directly.
    func createMaskOfKind(_ kind: MaskCreationKind) {
        if kind.isSmart {
            createSmartMask(kind)
        } else {
            createMask(kind)
        }
    }


    /// During a canvas gesture the draft is the source of truth for the visible controls. Reading
    /// only the committed document here made the inspector appear to lag until mouse-up.
    func maskInspectorLayer(id: UUID) -> LocalAdjustmentLayer? {
        if let draft = maskInteractionState.draftLayer, draft.id == id {
            return draft
        }
        return document.localAdjustments.first(where: { $0.id == id })
    }

    /// The masks to list, including one that is still being drawn.
    var visibleMaskLayers: [LocalAdjustmentLayer] {
        var layers = document.localAdjustments
        if let draft = maskInteractionState.draftLayer,
            !layers.contains(where: { $0.id == draft.id })
        {
            layers.append(draft)
        }
        return layers
    }
}

/// The menu of every mask kind, behind whatever label the caller draws.
struct MaskAddMenu<Label_: View>: View {
    let viewModel: AppViewModel
    @ViewBuilder var label: Label_

    var body: some View {
        Menu {
            Section("Smart masks") {
                ForEach(MaskCreationKind.smartKinds, id: \.self) { kind in
                    Button {
                        viewModel.createMaskOfKind(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
            Section("Paint and gradients") {
                ForEach(MaskCreationKind.canvasKinds, id: \.self) { kind in
                    Button {
                        viewModel.createMaskOfKind(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
            Section("Range selectors") {
                ForEach(MaskCreationKind.rangeKinds, id: \.self) { kind in
                    Button {
                        viewModel.createMaskOfKind(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.iconName)
                    }
                }
            }
        } label: {
            label
        }
        .neutralMenu()
        .fixedSize()
        .accessibilityLabel("Add Mask")
        .help("Add Mask")
    }
}

/// With no masks yet, the choice of mask *is* the next step, so offer it directly rather than
/// a generic create button that has to guess a kind.
struct MaskCreationChooser: View {
    let viewModel: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose what to select. Each mask carries its own adjustments.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 116), spacing: 6)], alignment: .leading,
                spacing: 6
            ) {
                ForEach(MaskCreationKind.allAddable, id: \.self) { kind in
                    Button {
                        viewModel.createMaskOfKind(kind)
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
}

/// "Add" and "Subtract" refine a selection: brush in more sky, take the trees back out.
struct MaskRefineMenu<Label_: View>: View {
    let viewModel: AppViewModel
    let layerID: UUID
    let mode: MaskCombineMode
    @ViewBuilder var label: Label_

    var body: some View {
        Menu {
            Section("Paint and gradients") {
                ForEach(MaskCreationKind.canvasKinds, id: \.self) { kind in
                    refineButton(kind)
                }
            }
            Section("Range selectors") {
                ForEach(MaskCreationKind.rangeKinds, id: \.self) { kind in
                    refineButton(kind)
                }
            }
            Section("Smart selections") {
                ForEach(MaskCreationKind.smartKinds, id: \.self) { kind in
                    refineButton(kind)
                }
            }
        } label: {
            label
        }
        .neutralMenu()
        .fixedSize()
        .accessibilityLabel(mode == .subtract ? "Subtract from mask" : "Add to mask")
        .help(
            mode == .subtract
                ? "Remove an area from this mask" : "Add another area to this mask")
    }

    private func refineButton(
        _ kind: MaskCreationKind
    ) -> some View {
        Button {
            if kind == .brush {
                // Brushing is the common refinement: arm the tool and let the stroke create
                // the part, exactly as pressing B or E does.
                viewModel.selectMaskLayer(layerID)
                viewModel.setMaskTool(mode == .subtract ? .erase : .brush)
            } else if kind.isSmart {
                viewModel.addSmartMaskComponent(to: layerID, kind: kind, mode: mode)
            } else {
                viewModel.addMaskComponent(to: layerID, kind: kind, mode: mode)
            }
        } label: {
            Label(kind.title, systemImage: kind.iconName)
        }
    }

}

/// Chooses what a drag on the photo does, with the brush's own controls while it is armed.
struct MaskCanvasToolSection: View {
    let viewModel: AppViewModel
    @Bindable private var maskingState: MaskInteractionState

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        _maskingState = Bindable(wrappedValue: viewModel.maskInteractionState)
    }

    var body: some View {
        toolPicker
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
                ForEach(MaskingWorkspace.availableTools, id: \.self) { tool in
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
        let selected = maskingState.selectedLayerID.flatMap(viewModel.maskInspectorLayer(id:))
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


    private var selectedGradientKind: MaskInteractionState.Tool? {
        guard let id = maskingState.selectedLayerID, let layer = viewModel.maskInspectorLayer(id: id),
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID)
        else { return nil }
        switch layer.components[index].source {
        case .linear: return .linear
        case .radial: return .radial
        case .brush, .semantic, .luminance, .color, .depth: return nil
        }
    }
}

/// The pending gradient prompt, smart mask progress, and why a mask or preview is unavailable.
struct MaskStatusSection: View {
    let viewModel: AppViewModel

    private var maskingState: MaskInteractionState { viewModel.maskInteractionState }

    @ViewBuilder
    var body: some View {
        creationPrompt
        #if os(iOS)
            semanticAnalysisStatus
        #endif
        renderStatus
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
        guard let id = maskingState.selectedLayerID, let layer = viewModel.maskInspectorLayer(id: id),
            let index = layer.targetComponentIndex(selected: maskingState.selectedComponentID)
        else { return nil }
        switch layer.components[index].source {
        case .linear: return .linear
        case .radial: return .radial
        case .brush, .semantic, .luminance, .color, .depth: return nil
        }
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
        case .unavailable(let message), .failed(let message):
            // The Mac shows analysis progress and failures in its status bar, so the panel never
            // reflows under the pointer. iOS has no status bar, so the reason belongs here.
            #if os(iOS)
                statusBanner(
                    title: "Mask analysis unavailable", message: message,
                    retryTitle: "Retry mask analysis", retry: viewModel.retryMaskAnalysis
                )
            #else
                EmptyView()
            #endif
        case .idle, .loading, .ready:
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

}

/// Controls for one part, in a photographer's terms: how soft its edge is and how strongly it
/// selects. Geometry is edited on the photo; the canvas guides say how, so no instructions
/// are repeated here. Inverting is done once, for the whole mask; a part's own invert lives
/// in its menu and only surfaces here when it is on, so it can be turned back off.
struct MaskPartShapeControls: View {
    let viewModel: AppViewModel
    let layerID: UUID
    let component: MaskComponent

    private var maskingState: MaskInteractionState { viewModel.maskInteractionState }

    /// Controls for one part, in a photographer's terms: how soft its edge is and how strongly it
    /// selects. Geometry is edited on the photo; the canvas guides say how, so no instructions
    /// are repeated here. Inverting is done once, for the whole mask; a part's own invert lives
    /// in its menu and only surfaces here when it is on, so it can be turned back off.
    @ViewBuilder
    var body: some View {
        if component.isInverted {
            Toggle(
                "Invert this part",
                isOn: componentBinding(component.id, layerID: layerID, keyPath: \.isInverted)
            )
        }
        switch component.source {
        case .semantic(let definition):
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
                "Depth data is unavailable for this photo. Depth range masks need an embedded depth map."
            )
            .font(.caption).foregroundStyle(.secondary)
            MaskSlider(viewModel: viewModel,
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
            MaskSlider(viewModel: viewModel,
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
    }
    private func componentBinding(
        _ componentID: UUID, layerID: UUID, keyPath: WritableKeyPath<MaskComponent, Bool>
    ) -> Binding<Bool> {
        Binding(
            get: {
                viewModel.maskInspectorLayer(id: layerID)?.components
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
                    let component = viewModel.maskInspectorLayer(id: layerID)?.components.first(where: {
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
                    let component = viewModel.maskInspectorLayer(id: layerID)?.components.first(where: {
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

/// A labeled slider over a mask or part value.
struct MaskSlider: View {
    let viewModel: AppViewModel
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    /// Where the fill is anchored. `nil` means the bottom of the range, which is right for every
    /// amount-shaped row, such as Amount, Density or Feather. The signed rows pass theirs.
    var neutral: Double? = nil
    var trackStyle: SliderTrackStyle = .neutral
    var readout: MaskSliderReadout = .percent

    init(
        viewModel: AppViewModel, _ title: String, value: Binding<Double>,
        range: ClosedRange<Double>, neutral: Double? = nil, trackStyle: SliderTrackStyle = .neutral,
        readout: MaskSliderReadout = .percent
    ) {
        self.viewModel = viewModel
        self.title = title
        self.value = value
        self.range = range
        self.neutral = neutral
        self.trackStyle = trackStyle
        self.readout = readout
    }

    var body: some View {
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
enum MaskSliderReadout {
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


extension MaskCombineMode {
    /// Glyph for how a part combines with the parts above it.
    var symbolName: String {
        switch self {
        case .replace, .add: return "plus"
        case .subtract: return "minus"
        case .intersect: return "multiply"
        }
    }
}
