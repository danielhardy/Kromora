import SwiftUI

extension AdjustmentValue {
    /// Size, Feather, Flow and Density of the brush. They shape the next stroke, so they are not
    /// part of the edit and have no undo step.
    static func brushControls(in model: AppViewModel) -> [Self] {
        let state = model.maskInteractionState
        func control(
            _ id: String, _ title: String, _ path: ReferenceWritableKeyPath<MaskInteractionState, Double>,
            stored: ClosedRange<Double>, standard: Double, unit: String = "%"
        ) -> Self {
            var value = Self(
                id: "mask.brush.\(id)", title: title,
                // From zero, so whole steps stay whole; the setter keeps the stored minimum.
                range: 0...stored.upperBound * 100, neutral: standard * 100,
                value: Binding(
                    get: { state[keyPath: path] * 100 },
                    set: {
                        state[keyPath: path] = min(
                            max($0 / 100, stored.lowerBound), stored.upperBound)
                    }),
                reset: { state[keyPath: path] = standard },
                beginInteraction: {}, endInteraction: {},
                captureRestore: {
                    let start = state[keyPath: path]
                    return { state[keyPath: path] = start }
                })
            value.unit = unit
            return value
        }
        return [
            control(
                "size", "Size", \.brushRadius, stored: 0.001...0.5,
                standard: BrushMaskMath.defaultRadius, unit: ""),
            control(
                "feather", "Feather", \.brushFeather, stored: 0...1,
                standard: BrushMaskMath.defaultFeather),
            control(
                "flow", "Flow", \.brushFlow, stored: 0...1, standard: BrushMaskMath.defaultFlow),
            control(
                "density", "Density", \.brushDensity, stored: 0...1,
                standard: BrushMaskMath.defaultDensity),
        ]
    }

    /// The saved values of a part that is not a brush, in the Mac panel's order.
    static func partControls(maskID: UUID, part: MaskComponent, in model: AppViewModel) -> [Self] {
        let partID = part.id
        func value(
            _ id: String, _ title: String, range: ClosedRange<Double>, neutral: Double,
            get: @escaping (MaskSource) -> Double?, set: @escaping (inout MaskSource, Double) -> Void
        ) -> Self {
            let read = {
                model.maskInspectorLayer(id: maskID)?.components
                    .first(where: { $0.id == partID })
                    .flatMap { get($0.source) } ?? neutral
            }
            let write = { (number: Double, debounced: Bool) in
                model.updateMask(maskID, debounced: debounced) { layer in
                    guard let index = layer.components.firstIndex(where: { $0.id == partID })
                    else { return }
                    set(&layer.components[index].source, number)
                }
            }
            return maskValue(
                id: "mask.part.\(id)", maskID: maskID, scope: "/\(partID)", title: title,
                range: range, neutral: neutral, in: model,
                value: Binding(get: { read() }, set: { write($0, true) }),
                reset: {
                    model.endUndoGrouping()
                    write(neutral, false)
                },
                restore: { original, layer in
                    guard let start = original.components.first(where: { $0.id == partID }),
                        let index = layer.components.firstIndex(where: { $0.id == partID })
                    else { return }
                    layer.components[index].source = start.source
                })
        }
        /// A stored amount shown as its position in `stored`, from 0 to 100.
        func percent(
            _ id: String, _ title: String, stored: ClosedRange<Double>, standard: Double,
            get: @escaping (MaskSource) -> Double?, set: @escaping (inout MaskSource, Double) -> Void
        ) -> Self {
            let span = stored.upperBound - stored.lowerBound
            var result = value(
                id, title, range: 0...100, neutral: (standard - stored.lowerBound) / span * 100,
                get: { source in get(source).map { ($0 - stored.lowerBound) / span * 100 } },
                set: { source, number in set(&source, stored.lowerBound + number / 100 * span) })
            result.unit = "%"
            return result
        }
        func degrees(
            standard: Double, get: @escaping (MaskSource) -> Double?,
            set: @escaping (inout MaskSource, Double) -> Void
        ) -> Self {
            var result = value(
                "angle", "Angle", range: -180...180, neutral: standard, get: get, set: set)
            result.unit = "°"
            return result
        }

        switch part.source {
        case .brush:
            return []
        case .semantic(let definition):
            let standard = SemanticMaskDefinition(target: definition.target)
            func semantic(
                _ id: String, _ title: String,
                _ path: WritableKeyPath<SemanticMaskDefinition, Double>
            ) -> Self {
                percent(
                    id, title, stored: 0...1, standard: standard[keyPath: path],
                    get: { if case .semantic(let v) = $0 { v[keyPath: path] } else { nil } },
                    set: { source, number in
                        guard case .semantic(var v) = source else { return }
                        v[keyPath: path] = number
                        source = .semantic(v)
                    })
            }
            return [
                semantic("softenEdges", "Soften Edges", \.edgeFeather),
                semantic("strength", "Strength", \.density),
            ]
        case .linear:
            let standard = LinearGradientDefinition()
            func linear(
                _ id: String, _ title: String, stored: ClosedRange<Double>,
                _ path: WritableKeyPath<LinearGradientDefinition, Double>
            ) -> Self {
                percent(
                    id, title, stored: stored, standard: standard[keyPath: path],
                    get: { if case .linear(let v) = $0 { v[keyPath: path] } else { nil } },
                    set: { source, number in
                        guard case .linear(var v) = source else { return }
                        v[keyPath: path] = number
                        source = .linear(v)
                    })
            }
            return [
                degrees(
                    standard: standard.angleDegrees,
                    get: { if case .linear(let v) = $0 { v.angleDegrees } else { nil } },
                    set: { source, number in
                        guard case .linear(var v) = source else { return }
                        v.angleDegrees = number
                        source = .linear(v)
                    }),
                linear("feather", "Feather", stored: 0...sqrt(2), \.falloff),
                linear("strength", "Strength", stored: 0...1, \.density),
            ]
        case .radial:
            let standard = RadialGradientDefinition()
            func radial(
                _ id: String, _ title: String,
                _ path: WritableKeyPath<RadialGradientDefinition, Double>
            ) -> Self {
                percent(
                    id, title, stored: 0...1, standard: standard[keyPath: path],
                    get: { if case .radial(let v) = $0 { v[keyPath: path] } else { nil } },
                    set: { source, number in
                        guard case .radial(var v) = source else { return }
                        v[keyPath: path] = number
                        source = .radial(v)
                    })
            }
            return [
                degrees(
                    standard: standard.rotation * 180 / .pi,
                    get: { if case .radial(let v) = $0 { v.rotation * 180 / .pi } else { nil } },
                    set: { source, number in
                        guard case .radial(var v) = source else { return }
                        v.rotation = number * .pi / 180
                        source = .radial(v)
                    }),
                radial("feather", "Feather", \.feather),
                radial("strength", "Strength", \.density),
            ]
        case .luminance:
            let standard = LuminanceRangeDefinition()
            func luminance(
                _ id: String, _ title: String, stored: ClosedRange<Double>, standard: Double,
                get: @escaping (LuminanceRangeDefinition) -> Double,
                set: @escaping (inout LuminanceRangeDefinition, Double) -> Void
            ) -> Self {
                percent(
                    id, title, stored: stored, standard: standard,
                    get: { if case .luminance(let v) = $0 { get(v) } else { nil } },
                    set: { source, number in
                        guard case .luminance(var v) = source else { return }
                        set(&v, number)
                        source = .luminance(v)
                    })
            }
            return [
                luminance(
                    "shadows", "Shadows", stored: 0...1, standard: standard.lower,
                    get: \.lower, set: { $0.lower = min($1, $0.upper) }),
                luminance(
                    "highlights", "Highlights", stored: 0...1, standard: standard.upper,
                    get: \.upper, set: { $0.upper = max($1, $0.lower) }),
                luminance(
                    "smoothness", "Smoothness", stored: 0...0.5, standard: standard.smoothness,
                    get: \.smoothness, set: { $0.smoothness = $1 }),
            ]
        case .color:
            let standard = ColorRangeDefinition()
            func color(
                _ id: String, _ title: String, stored: ClosedRange<Double>,
                _ path: WritableKeyPath<ColorRangeDefinition, Double>
            ) -> Self {
                percent(
                    id, title, stored: stored, standard: standard[keyPath: path],
                    get: { if case .color(let v) = $0 { v[keyPath: path] } else { nil } },
                    set: { source, number in
                        guard case .color(var v) = source else { return }
                        v[keyPath: path] = number
                        source = .color(v)
                    })
            }
            return [
                color("falloff", "Falloff", stored: 0.01...1, \.falloff),
                color("refine", "Refine", stored: 0...0.5, \.refinement),
            ]
        case .depth:
            let standard = DepthRangeDefinition()
            func depth(
                _ id: String, _ title: String, standard: Double,
                get: @escaping (DepthRangeDefinition) -> Double,
                set: @escaping (inout DepthRangeDefinition, Double) -> Void
            ) -> Self {
                percent(
                    id, title, stored: 0...1, standard: standard,
                    get: { if case .depth(let v) = $0 { get(v) } else { nil } },
                    set: { source, number in
                        guard case .depth(var v) = source else { return }
                        set(&v, number)
                        source = .depth(v)
                    })
            }
            return [
                depth(
                    "near", "Near", standard: standard.near, get: \.near,
                    set: { $0.near = min($1, $0.far) }),
                depth(
                    "far", "Far", standard: standard.far, get: \.far,
                    set: { $0.far = max($1, $0.near) }),
            ]
        }
    }
}

/// Everything that shapes the selected part, or the brush before its first stroke makes one.
struct MaskPartControls: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    var showsValueList = false
    var offersPencilOnly = false

    private var interaction: MaskInteractionState { viewModel.maskInteractionState }

    var body: some View {
        let part = state.focusedPart(in: viewModel)
        // An armed brush paints wherever the selection is, so its controls show with it.
        let isBrush = interaction.activeTool == .brush || interaction.activeTool == .erase
            || part?.component.source.brushDefinition != nil
        let controls: [AdjustmentValue] =
            if isBrush {
                AdjustmentValue.brushControls(in: viewModel)
            } else if let part {
                AdjustmentValue.partControls(
                    maskID: part.layer.id, part: part.component, in: viewModel)
            } else {
                []
            }
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if let part, part.index > 0 {
                        MaskCombineControl(
                            viewModel: viewModel, partID: part.component.id,
                            maskID: part.layer.id, mode: part.component.mode)
                    }
                    if isBrush {
                        toolChip("Paint", tool: .brush)
                        toolChip("Erase", tool: .erase)
                    } else if let part, case .luminance = part.component.source,
                        controls.count > 1 {
                        MaskRangeHistogram(
                            data: viewModel.info.histogram,
                            lower: controls[0], upper: controls[1])
                    }
                    Spacer(minLength: 0)
                }
                if let part {
                    detail(part.component, maskID: part.layer.id)
                } else if isBrush {
                    guidance("Paint on the photo to add this part.")
                }
            }
            .padding(.horizontal, showsValueList ? 0 : 14)
            // Pencil-only also stops finger drags on gradient handles, so the gradient tools say
            // so too.
            let showsPencil = offersPencilOnly && viewModel.settings.pencilOnlyDrawing
                && (isBrush || interaction.activeTool == .linear
                    || interaction.activeTool == .radial)
            if !controls.isEmpty {
                values(controls, showsPencil: showsPencil)
            } else if showsPencil {
                pencilChip
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func values(_ controls: [AdjustmentValue], showsPencil: Bool) -> some View {
        let selection = Bindable(state).partSelection
        if showsValueList {
            EditorValueList(controls: controls, selection: selection) {
                EmptyView()
            } trailing: {
                if showsPencil { pencilChip }
            }
        } else {
            EditorAdjustmentControls(controls: controls, selection: selection) {
                EmptyView()
            } trailing: {
                if showsPencil { pencilChip }
            }
        }
    }

    /// Why fingers are not drawing, and the way to let them.
    private var pencilChip: some View {
        Button {
            viewModel.settings.pencilOnlyDrawing = false
        } label: {
            EditorItemChip(title: "Pencil only", systemImage: "applepencil")
        }
        .buttonStyle(.plain)
        .accessibilityHint("Turns off drawing with Apple Pencil only")
    }

    private func toolChip(_ title: String, tool: MaskInteractionState.Tool) -> some View {
        let isSelected = interaction.activeTool == tool
        return Button {
            viewModel.setMaskTool(tool)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSelected ? Color.black.opacity(0.85) : .primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(
                    isSelected ? KromoraTheme.primaryAccent : .primary.opacity(0.09), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("mask-tool-\(tool.rawValue)")
    }

    @ViewBuilder
    private func detail(_ component: MaskComponent, maskID: UUID) -> some View {
        switch component.source {
        case .brush(let definition):
            if definition.strokes.isEmpty { guidance("Paint on the photo to add to this mask.") }
        case .linear:
            guidance("Drag the bars to move, resize or rotate. Drag elsewhere to redraw.")
        case .radial(let definition):
            guidance("Drag the handles to move, resize or rotate. Drag elsewhere to redraw.")
            // Selecting outside the ellipse is what Invert does; the switch only appears for a
            // gradient already set that way, so it can be switched back.
            if !definition.isInside {
                Toggle(
                    "Apply outside the shape",
                    isOn: Binding(
                        get: { !definition.isInside },
                        set: { outside in
                            viewModel.updateMaskComponent(component.id, in: maskID) {
                                guard case .radial(var value) = $0.source else { return }
                                value.isInside = !outside
                                $0.source = .radial(value)
                            }
                        }))
            }
        case .color(let definition):
            MaskColorSwatches(
                viewModel: viewModel, state: state, maskID: maskID, partID: component.id,
                samples: definition.samples)
        case .depth:
            guidance(
                "Depth data is unavailable for this photo. Depth range masks need an embedded "
                    + "depth map.")
        case .semantic, .luminance:
            EmptyView()
        }
    }

    private func guidance(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The photo's histogram with the selected tones shaded. Dragging moves the nearer end, through
/// the same values as the dial, so one drag is one undo step.
struct MaskRangeHistogram: View {
    let data: HistogramData?
    let lower: AdjustmentValue
    let upper: AdjustmentValue
    var height: CGFloat = 44

    @State private var drag = AdjustmentDrag()
    @State private var draggedUpper = false
    // Gesture state also resets when the system cancels a drag, which reports no end.
    @GestureState private var isDragActive = false

    /// The end a drag starting at `percent` moves: the nearer one.
    static func movesUpper(at percent: Double, lower: Double, upper: Double) -> Bool {
        abs(percent - upper) < abs(percent - lower) || percent > upper
    }

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                if let data, !data.luma.isEmpty {
                    let peak = max(1, data.luma.max() ?? 0)
                    let width = size.width / CGFloat(data.luma.count)
                    for index in data.luma.indices {
                        let bar = size.height * CGFloat(data.luma[index]) / CGFloat(peak)
                        context.fill(
                            Path(
                                CGRect(
                                    x: CGFloat(index) * width, y: size.height - bar,
                                    width: max(1, width), height: bar)),
                            with: .color(.secondary.opacity(0.6)))
                    }
                }
                let start = size.width * lower.value / 100
                let end = size.width * upper.value / 100
                let selected = CGRect(x: start, y: 0, width: max(0, end - start), height: size.height)
                context.fill(
                    Path(selected), with: .color(KromoraTheme.primaryAccent.opacity(0.25)))
                context.stroke(
                    Path(selected), with: .color(KromoraTheme.primaryAccent), lineWidth: 1.5)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .updating($isDragActive) { _, active, _ in active = true }
                    .onChanged { gesture in
                        let width = max(1, geometry.size.width)
                        if !drag.isActive {
                            draggedUpper = Self.movesUpper(
                                at: gesture.startLocation.x / width * 100,
                                lower: lower.value, upper: upper.value)
                        }
                        let percent = min(max(gesture.location.x / width * 100, 0), 100)
                        drag.move(draggedUpper ? upper : lower, to: percent)
                    }
                    .onEnded { _ in drag.end() }
            )
        }
        .frame(height: height)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        .onChange(of: isDragActive) { _, active in
            // `onEnded` has already run for a finished drag, so what is left was cancelled.
            if !active, drag.isActive { drag.cancel() }
        }
        .onDisappear { drag.cancel() }
        .accessibilityElement()
        .accessibilityLabel("Luminance range histogram")
        .accessibilityValue("\(lower.readout) to \(upper.readout)")
        .accessibilityHint("Adjust Shadows and Highlights below")
    }
}

/// A color part's samples. Tapping one removes it; tapping the photo adds another.
struct MaskColorSwatches: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let maskID: UUID
    let partID: UUID
    let samples: [ColorRangeSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Array(samples.enumerated()), id: \.element.id) { index, sample in
                        swatch(sample, number: index + 1)
                    }
                    if samples.count < 8 { addButton }
                }
            }
            .scrollIndicators(.hidden)
            if let id = state.editingSampleID, samples.contains(where: { $0.id == id }) {
                ColorPicker("Sample color", selection: color(of: id), supportsOpacity: false)
                    .frame(minHeight: 44)
            }
            Text(
                samples.count < 8
                    ? "Tap the photo to add a color. Tap a swatch to remove it."
                    : "Eight colors is the most. Tap a swatch to remove it."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func swatch(_ sample: ColorRangeSample, number: Int) -> some View {
        Button {
            state.removeColorSample(sample.id, maskID: maskID, partID: partID, in: viewModel)
        } label: {
            Circle()
                .fill(Color(.sRGB, red: sample.red, green: sample.green, blue: sample.blue))
                .overlay(Circle().stroke(.secondary.opacity(0.6), lineWidth: 1))
                .frame(width: 30, height: 30)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Adjust Color") { state.editingSampleID = sample.id }
            if samples.count > 1 {
                Button("Remove", role: .destructive) {
                    state.removeColorSample(
                        sample.id, maskID: maskID, partID: partID, in: viewModel)
                }
            }
        }
        .accessibilityLabel("Color sample \(number)")
        .accessibilityHint(samples.count > 1 ? "Removes this sample" : "The only sample")
        .accessibilityAction(named: "Adjust Color") { state.editingSampleID = sample.id }
    }

    /// For choosing a color without pointing at the photo: copies the last sample and opens it.
    private var addButton: some View {
        Button {
            guard let last = samples.last else { return }
            let copy = ColorRangeSample(red: last.red, green: last.green, blue: last.blue)
            viewModel.endUndoGrouping()
            viewModel.updateMaskComponent(partID, in: maskID) { component in
                guard case .color(var value) = component.source else { return }
                value.samples.append(copy)
                component.source = .color(value)
            }
            state.editingSampleID = copy.id
        } label: {
            Image(systemName: "plus")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add color sample")
    }

    private func color(of sampleID: UUID) -> Binding<Color> {
        Binding(
            get: {
                guard let sample = samples.first(where: { $0.id == sampleID }) else {
                    return .white
                }
                return Color(.sRGB, red: sample.red, green: sample.green, blue: sample.blue)
            },
            set: { color in
                guard let rgb = MaskOverlayColor(color) else { return }
                viewModel.updateMaskComponent(partID, in: maskID) { component in
                    guard case .color(var value) = component.source,
                        let index = value.samples.firstIndex(where: { $0.id == sampleID })
                    else { return }
                    value.samples[index].red = rgb.red
                    value.samples[index].green = rgb.green
                    value.samples[index].blue = rgb.blue
                    component.source = .color(value)
                }
            })
    }
}
